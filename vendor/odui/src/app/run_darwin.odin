#+build darwin

package odui_app

import "core:fmt"
import "core:time"

import "vendor:darwin/AppKit"
import odui_base "odui:base"
import core "odui:core"
import odui_metal "odui:gpu/metal"
import odui_platform "odui:platform"
import odui_platform_mac "odui:platform/mac"
import odui_shape "odui:text/shape"

@(private)
VK_F12 :: u16(0x7B)

@(private)
g_jobs_queue: ^odui_platform.MPSC_Wake_Queue

@(private)
app_jobs_post :: proc(q: ^core.MPSC_Wake_Queue, task: core.MPSC_Wake_Task) -> bool {
	if g_jobs_queue == nil {
		return false
	}
	return odui_platform.wake_queue_post(g_jobs_queue, {
		proc_ptr  = core.jobs_wake_bridge,
		user_data = task.user_data,
	})
}

@(private)
app_jobs_settle :: proc(app: ^core.App, q: ^odui_platform.MPSC_Wake_Queue) {
	for i := 0; i < 5000 && core.jobs_pending(app) > 0; i += 1 {
		_ = odui_platform.wake_queue_drain(q)
		_ = core.jobs_pump(app)
		time.sleep(5 * time.Millisecond)
	}
}

@(private)
run_platform :: proc(cfg: Config) -> bool {
	if cfg.view == nil {
		fmt.eprintln("odui:app: Config.view must not be nil")
		return false
	}

	title := cfg.title != "" ? cfg.title : "ODUI"
	w_dip := cfg.width_dip > 0 ? cfg.width_dip : 1024
	h_dip := cfg.height_dip > 0 ? cfg.height_dip : 720

	st, werr := odui_platform_mac.create_window({
		title      = title,
		width_dip  = w_dip,
		height_dip = h_dip,
		min_width_dip  = cfg.min_width_dip,
		min_height_dip = cfg.min_height_dip,
		resizable  = !cfg.fixed_size,
	})
	if st == nil {
		fmt.eprintf("create_window failed: %v\n", werr)
		return false
	}
	defer odui_platform_mac.destroy_window(st)

	gpu: odui_metal.Device
	if !odui_metal.gpu_init(&gpu, extended_gamut = cfg.extended_gamut) {
		fmt.eprintln("metal gpu_init failed")
		return false
	}
	defer odui_metal.gpu_shutdown(&gpu)

	client := odui_platform_mac.client_rect_px(st)
	view := (^AppKit.View)(st.ns_view)
	layer := odui_metal.metal_attach_layer(view, &gpu, u32(max(client[0], 1)), u32(max(client[1], 1)))
	if layer == nil {
		fmt.eprintln("CAMetalLayer attach failed")
		return false
	}
	gw, gok := odui_metal.gpu_create_swapchain(&gpu, layer, u32(max(client[0], 1)), u32(max(client[1], 1)))
	if !gok {
		fmt.eprintln("metal swapchain creation failed")
		return false
	}
	defer odui_metal.gpu_destroy_swapchain(&gpu, gw)

	fs := new(odui_shape.Font_System, context.allocator)
	if !odui_shape.font_system_init(fs, context.allocator) {
		free(fs)
		fmt.eprintln("font_system_init failed")
		return false
	}
	defer {
		odui_shape.font_system_destroy(fs)
		free(fs)
	}

	app: core.App
	app.allocator = context.allocator
	app.theme = cfg.theme
	app.font_system = fs
	core.entity_registry_init(&app.entities, context.allocator)
	defer core.entity_registry_destroy(&app.entities)
	app.keymaps = make([dynamic]core.Keymap_Binding, 0, 8, context.allocator)
	defer delete(app.keymaps)

	odui_metal.set_font_system(fs)

	backend := core.Render_Backend{
		user_data       = &gpu,
		flush_batches   = proc(u: rawptr, w: ^core.Window) { odui_metal.gpu_flush_batches(u, w) },
		prepare_glyphs  = proc(u: rawptr, r: ^odui_shape.Shaped_Run, s: u16) -> bool { return odui_metal.gpu_prepare_glyphs(u, r, s) },
		glyph_uv        = proc(u: rawptr, f: u16, gl: u32, s: u16) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_metal.glyph_uv_for(u, f, gl, s) },
		glyph_snap      = proc(u: rawptr) -> bool { return odui_metal.gpu_glyph_snap(u) },
		prepare_icon    = proc(u: rawptr, icon: core.Icon, size_px: f32) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_metal.gpu_prepare_icon(u, icon, size_px) },
		create_texture  = proc(u: rawptr, w, h: int, pixels: []u8, format: core.Texture_Format) -> rawptr { return odui_metal.gpu_create_texture(u, w, h, pixels, format) },
		update_texture  = proc(u, tex: rawptr, w, h: int, pixels: []u8, format: core.Texture_Format) -> bool { return odui_metal.gpu_update_texture(u, tex, w, h, pixels, format) },
		destroy_texture = proc(u: rawptr, tex: rawptr) { odui_metal.release_srv(tex) },
		backdrop_blur_supported = proc(u: rawptr) -> bool {
			return odui_metal.gpu_backdrop_blur_supported((^odui_metal.Device)(u))
		},
		exact_clip_supported = proc(u: rawptr) -> bool {
			return odui_metal.gpu_exact_clip_supported((^odui_metal.Device)(u))
		},
	}

	cwin := core.window_create(&app, 0, client, f32(st.dpi) / 96.0, cfg.view, cfg.data, &backend)
	defer core.window_destroy(&app, cwin)
	cwin.gpu_win = gw
	cwin.native_handle = rawptr(st.ns_window)
	cwin.clipboard_get = odui_platform_mac.clipboard_get
	cwin.clipboard_set = odui_platform_mac.clipboard_set

	if len(cfg.app_menu) > 0 {
		if !core.menu_install_app_menu(cfg.app_menu) {
			_ = odui_platform_mac.app_menu_install_default(title)
		}
	} else {
		_ = odui_platform_mac.app_menu_install_default(title)
	}

	wq: odui_platform.MPSC_Wake_Queue
	odui_platform.wake_queue_init(&wq)
	wake_ev := odui_platform_mac.wake_event_create(&wq)
	defer odui_platform_mac.wake_event_destroy(wake_ev)
	odui_platform_mac.a11y_attach(cwin, st, wake_ev)
	defer odui_platform_mac.a11y_detach(cwin)
	g_jobs_queue = &wq
	defer g_jobs_queue = nil
	core.jobs_set_post_hook(app_jobs_post)

	if cfg.on_init != nil {
		cfg.on_init(&app, cwin, cfg.data)
	}
	defer if cfg.on_shutdown != nil {
		cfg.on_shutdown(&app, cwin, cfg.data)
	}

	last := time.tick_now()
	inspector := false

	for {
		AppKit.scoped_autoreleasepool()

		wake_ms := core.window_wake_in_ms(cwin)
		timeout_ms: u32 = 0
		if wake_ms >= 0 {
			timeout_ms = u32(max(1, wake_ms))
		}
		_ = odui_platform_mac.pump_wait(st, wake_ev, timeout_ms)
		if st.should_close {
			break
		}
		_ = odui_platform.wake_queue_drain(&wq)
		_ = core.jobs_pump(&app)

		if st.resized || st.dpi_changed {
			c := odui_platform_mac.client_rect_px(st)
			if c[0] > 0 && c[1] > 0 {
				_ = odui_metal.gpu_resize(&gpu, gw, u32(c[0]), u32(c[1]))
				cwin.physical_size = c
			}
			if st.dpi_changed {
				cwin.dpi_scale = st.dpi_scale
			}
			st.resized = false
			st.dpi_changed = false
		}

		if !cfg.no_f12_inspector {
			for i in 0 ..< st.pending_input.key_count {
				ch := st.pending_input.key_chords[i]
				if ch.vk_code == VK_F12 && ch.mods == {} {
					inspector = !inspector
				}
			}
		}

		now := time.tick_now()
		dt := f32(time.duration_seconds(time.tick_diff(last, now)))
		last = now

		cwin.pending_input = st.pending_input
		cwin.inspector_enabled = inspector
		core.window_publish_dropped_files(cwin, &st.dropped_files)
		if len(st.long_text) > 0 {
			cwin.long_text = st.long_text
			st.long_text = {}
		}

		clear := cfg.clear_color
		if clear[3] == 0 {
			the := app.theme != nil ? app.theme : &core.DEFAULT_DARK
			clear = the.colors.bg
		}
		odui_metal.gpu_begin_frame(&gpu, gw, clear)
		core.render_window_frame(&app, cwin, dt)
		if st.drag_out_pending.active {
			cwin.pointer_capture = 0
			cwin.press_id = 0
			cwin.drag = {}
			st.dragging = false
			st.pending_input.buttons_down -= {.Left}
			odui_platform_mac.drag_out_pump(st)
		}
		st.ime_caret = cwin.ime_caret_valid ? cwin.ime_caret_px : [2]i32{}
		_, _ = odui_metal.gpu_present(&gpu, gw, true)
		odui_platform_mac.apply_cursor(u8(cwin.cursor))

		odui_base.input_reset_frame(&st.pending_input)
		odui_base.dropped_files_clear(&st.dropped_files)
		cwin.pending_input = {}
		st.keep_alive_tick = false
	}

	app_jobs_settle(&app, &wq)
	return true
}
