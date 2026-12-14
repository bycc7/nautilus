#+build windows

package odui_app

import "core:fmt"
import "core:time"
import win "core:sys/windows"

import odui_base "odui:base"
import core "odui:core"
import odui_gpu "odui:gpu/d3d11"
import odui_platform "odui:platform/win32"
import odui_shape "odui:text/shape"

@(private)
VK_F12 :: u16(0x7B)

@(private)
g_jobs_queue: ^odui_platform.MPSC_Wake_Queue

// The main window's state and title, for the native-dialog bridges that
// parent to the window and caption it (show_message).
@(private)
g_window:    ^odui_platform.Window_State
g_app_title: string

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
app_fatal :: proc(hwnd: win.HWND, msg: string) {
	fmt.eprintln(msg)
	text := win.utf8_to_utf16_alloc(msg, context.temp_allocator)
	caption := win.utf8_to_utf16_alloc("ODUI", context.temp_allocator)
	win.MessageBoxW(hwnd, cstring16(raw_data(text)), cstring16(raw_data(caption)), 0x10)
}

@(private)
run_platform :: proc(cfg: Config) -> bool {
	if cfg.view == nil {
		fmt.eprintln("odui:app: Config.view must not be nil")
		return false
	}

	odui_platform.process_dpi_awareness()

	title := cfg.title != "" ? cfg.title : "ODUI"
	w_dip := cfg.width_dip > 0 ? cfg.width_dip : 1024
	h_dip := cfg.height_dip > 0 ? cfg.height_dip : 720

	st, werr := odui_platform.create_window({
		title      = title,
		width_dip  = w_dip,
		height_dip = h_dip,
		resizable  = !cfg.fixed_size,
		min_width_dip  = cfg.min_width_dip,
		min_height_dip = cfg.min_height_dip,
		csd        = cfg.csd,
	})
	if st == nil {
		app_fatal(nil, fmt.tprintf("create_window failed: %v", werr))
		return false
	}
	defer odui_platform.destroy_window(st)
	g_window = st
	g_app_title = title
	defer g_window = nil

	gpu: odui_gpu.Device
	if !odui_gpu.gpu_init(&gpu) {
		app_fatal(win.HWND(st.hwnd), "gpu_init failed (D3D11 + WARP unavailable)")
		return false
	}
	defer odui_gpu.gpu_shutdown(&gpu)

	client := odui_platform.client_rect_px(st)
	gw, gok := odui_gpu.gpu_create_swapchain(&gpu, win.HWND(st.hwnd), u32(max(client[0], 1)), u32(max(client[1], 1)))
	if !gok {
		app_fatal(win.HWND(st.hwnd), "swapchain creation failed")
		return false
	}
	defer odui_gpu.gpu_destroy_swapchain(&gpu, gw)

	fs := new(odui_shape.Font_System, context.allocator)
	if !odui_shape.font_system_init(fs, context.allocator) {
		free(fs)
		app_fatal(win.HWND(st.hwnd), "font_system_init failed")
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

	odui_gpu.set_font_system(fs)

	backend := core.Render_Backend{
		user_data       = &gpu,
		flush_batches   = proc(u: rawptr, w: ^core.Window) { odui_gpu.gpu_flush_batches(u, w) },
		prepare_glyphs  = proc(u: rawptr, r: ^odui_shape.Shaped_Run, s: u16) -> bool { return odui_gpu.gpu_prepare_glyphs(u, r, s) },
		glyph_uv        = proc(u: rawptr, f: u16, gl: u32, s: u16) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_gpu.glyph_uv_for(u, f, gl, s) },
		glyph_snap      = proc(u: rawptr) -> bool { return odui_gpu.gpu_glyph_snap(u) },
		prepare_icon    = proc(u: rawptr, icon: core.Icon, size_px: f32) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_gpu.gpu_prepare_icon(u, icon, size_px) },
		create_texture  = proc(u: rawptr, w, h: int, pixels: []u8, format: core.Texture_Format) -> rawptr { return odui_gpu.gpu_create_texture(u, w, h, pixels, format) },
		update_texture  = proc(u, tex: rawptr, w, h: int, pixels: []u8, format: core.Texture_Format) -> bool { return odui_gpu.gpu_update_texture(u, tex, w, h, pixels, format) },
		destroy_texture = proc(u: rawptr, tex: rawptr) { odui_gpu.release_srv(tex) },
		backdrop_blur_supported = proc(u: rawptr) -> bool {
			return odui_gpu.gpu_backdrop_blur_supported((^odui_gpu.Device)(u))
		},
		exact_clip_supported = proc(u: rawptr) -> bool {
			return odui_gpu.gpu_exact_clip_supported((^odui_gpu.Device)(u))
		},
	}

	cwin := core.window_create(&app, 0, client, f32(st.dpi) / 96.0, cfg.view, cfg.data, &backend)
	defer core.window_destroy(&app, cwin)
	cwin.gpu_win = gw
	cwin.native_handle = rawptr(st.hwnd)
	cwin.clipboard_get = odui_platform.clipboard_get
	cwin.clipboard_set = odui_platform.clipboard_set

	if len(cfg.app_menu) > 0 {
		_ = core.menu_install_app_menu(cfg.app_menu)
	}
	odui_platform.uia_attach(cwin, st)
	defer odui_platform.uia_detach(cwin)

	wq: odui_platform.MPSC_Wake_Queue
	odui_platform.wake_queue_init(&wq)
	g_jobs_queue = &wq
	defer g_jobs_queue = nil
	core.jobs_set_post_hook(app_jobs_post)
	wake_ev := odui_platform.wake_event_create(&wq)
	defer odui_platform.wake_event_destroy(wake_ev)

	if cfg.on_init != nil {
		cfg.on_init(&app, cwin, cfg.data)
	}
	defer if cfg.on_shutdown != nil {
		cfg.on_shutdown(&app, cwin, cfg.data)
	}

	frames := 0
	last := time.tick_now()
	inspector := false

	for {
		if odui_platform.pump_messages(st) == .ShouldQuit {
			break
		}
		_ = odui_platform.wake_queue_drain(&wq)
		_ = core.jobs_pump(&app)

		pin := &st.pending_input
		has_input := pin.mouse_event_count > 0 ||
			pin.key_count > 0 ||
			pin.text_len > 0 ||
			pin.ime_len > 0 ||
			pin.mouse_delta != [2]f32{0, 0} ||
			pin.scroll_delta != [2]f32{0, 0} ||
			st.dropped_files.count > 0 ||
			st.dropped_files.drag_over != cwin.dropped_files.drag_over ||
			(st.dropped_files.drag_over && st.dropped_files.drag_pos_px != cwin.dropped_files.drag_pos_px)

		wake_ms := core.window_wake_in_ms(cwin)
		want := frames == 0 || has_input || st.resized || st.dpi_changed || st.keep_alive_tick || wake_ms == 0
		if !want {
			timeout := wake_ms > 0 ? u32(wake_ms) : u32(0xFFFFFFFF)
			r := odui_platform.pump_wait(st, win.HANDLE(wake_ev), timeout)
			if r != .Wake {
				continue
			}
			_ = odui_platform.wake_queue_drain(&wq)
		}

		now := time.tick_now()
		dt := f32(time.duration_seconds(time.tick_diff(last, now)))
		last = now

		if st.resized {
			c := odui_platform.client_rect_px(st)
			if c[0] > 0 && c[1] > 0 {
				odui_gpu.gpu_resize(&gpu, gw, u32(c[0]), u32(c[1]), nil)
				cwin.physical_size = c
			}
			st.resized = false
		}
		if st.dpi_changed {
			cwin.dpi_scale = st.dpi_scale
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
		odui_gpu.gpu_begin_frame(&gpu, gw, clear)
		core.render_window_frame(&app, cwin, dt)
		st.ime_caret = cwin.ime_caret_valid ? cwin.ime_caret_px : [2]i32{}
		if st.drag_out_pending.active {
			cwin.pointer_capture = 0
			cwin.press_id = 0
			cwin.drag = {}
			st.dragging = false
			st.pending_input.buttons_down -= {.Left}
			odui_platform.drag_out_pump(st)
		}

		_, lost := odui_gpu.gpu_present(&gpu, gw, cwin.keep_vsync)
		odui_platform.apply_cursor(u8(cwin.cursor))
		if lost {
			c := odui_platform.client_rect_px(st)
			if odui_gpu.gpu_recover(&gpu, &gw, win.HWND(st.hwnd), u32(max(c[0], 1)), u32(max(c[1], 1))) {
				cwin.gpu_win = gw
				cwin.physical_size = c
				odui_gpu.set_font_system(fs)
				continue
			}
			app_fatal(win.HWND(st.hwnd), "D3D11 device lost (recovery failed)")
			break
		}

		odui_base.input_reset_frame(&st.pending_input)
		odui_base.dropped_files_clear(&st.dropped_files)
		cwin.pending_input = {}
		st.keep_alive_tick = false
		frames += 1
	}

	app_jobs_settle(&app, &wq)
	return true
}
