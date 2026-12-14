// P1 performance probe for the skald -> odui migration decision gate.
// Throwaway: quality does not matter, numbers do.
//
// Scene A (verdict): one window, four .External_Gray16 boxes, each fed a
// ~13.5 MP synthetic Gray16 slice, ext_params re-written every frame (drag
// simulation), present-to-present frame durations.
// Scene B (upload): same 4-viewport scene, plus a full-texture image_update
// (27 MB) every UPLOAD_EVERY frames (slice scroll simulation), per-call timing.
// Scene C (baseline): identical loop at 512x512 to expose fixed overhead.
//
// Modes:
//   default   = uncapped (Present(0), no throttling)
//   -vsync    = Present(1)  (second opinion)
//   -scene=B  = upload timing on top of scene A
//   -scene=C  = 512x512 baseline
//
// Run: odin run . -collection:odui=D:/Odin/ui/src -o:speed -- -scene=A

package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:sort"
import "core:strings"
import "core:time"
import win "core:sys/windows"

import d3d11 "vendor:directx/d3d11"

import odui_base "odui:base"
import odui_core "odui:core"
import odui_gpu "odui:gpu/d3d11"
import odui_platform "odui:platform/win32"
import odui_shape "odui:text/shape"

// ---- scene parameters -------------------------------------------------------

W :: 4096
H :: 3300 // ~13.5 MP, 2 bytes/px = 27,033,600 B
SMALL_W :: 512
SMALL_H :: 512
UPLOAD_EVERY :: 5 // scene B: one image_update every 5 frames
CAPTURE :: 420 // frames sampled (>= 300 required)
WARMUP :: 40 // frames discarded after texture creation

Mode :: enum u8 { A, B, C }

State :: struct {
	img:      odui_core.Image,
	small:    odui_core.Image,
	pixels:   []u8, // full-size Gray16 pixels (27 MB), reused as upload source
	mode:     Mode,
	vsync:    bool,
	ready:    bool,
	wl_phase: f32,
	b:        [CAPTURE]f64, // present-to-present ms
	bn:       int,
	up:       [CAPTURE]f64, // image_update us
	upn:      int,
}

state: State

// swapchain size captured at creation for the report
g_gw_w, g_gw_h: u32

// ---- frame content ----------------------------------------------------------

root_view :: proc(cx: ^odui_core.Context, data: rawptr) {
	_ = data
	if !state.ready {
		state.ready = true
	}
	if state.mode == .C {
		build_scene(cx, state.small.srv, SMALL_W, SMALL_H)
	} else {
		build_scene(cx, state.img.srv, W, H)
	}
}

// build_scene lays out 2x2 External_Gray16 viewports and rewrites ext_params
// every frame (the drag-window simulation driving the shader path).
build_scene :: proc(cx: ^odui_core.Context, srv: rawptr, w, h: int) {
	state.wl_phase += 0.04
	ww := 37500.0 + 27500.0 * math.cos(state.wl_phase) // 10k..65k
	wl := 32768.0 + 20000.0 * math.cos(state.wl_phase + 1.1)
	ww_norm := max(ww, 1.0) / 65535.0
	wl_norm := clamp(wl / 65535.0, 0.0, 1.0)

	grid := odui_core.push_box(cx, {
		label       = "probe-grid",
		layout_axis = .Horizontal,
		size_spec   = {odui_core.size_grow(1), odui_core.size_grow(1)},
		gap         = 4,
	})
	_ = grid
	for col in 0 ..< 2 {
		ccol := odui_core.push_box(cx, {
			label       = "probe-col",
			salt        = uintptr(col),
			layout_axis = .Vertical,
			size_spec   = {odui_core.size_grow(1), odui_core.size_grow(1)},
			gap         = 4,
		})
		_ = ccol
		for row in 0 ..< 2 {
			b := odui_core.push_box(cx, {
				label      = "probe-viewport",
				salt       = uintptr(row * 16 + col),
				size_spec  = {odui_core.size_grow(1), odui_core.size_grow(1)},
				flags      = {.Clip, .Draw_Bg, .External_Gray16},
				style      = {bg_color = {0.01, 0.01, 0.015, 1}},
				ext_srv    = srv,
				ext_size   = {f32(w), f32(h)},
				ext_params = {ww_norm, wl_norm},
				image_fit  = .Contain,
			})
			_ = b
		}
		odui_core.pop_box(cx)
	}
	odui_core.pop_box(cx)
}

// ---- data generation ---------------------------------------------------------

// fill_gray16 writes a gradient + structured noise pattern. Never all-zero:
// a zero texture could let a driver skip work the real load pays for.
fill_gray16 :: proc(pix: []u8, gray: []u16, w, h: int) {
	seed := u32(0x9E37_79B9)
	for y in 0 ..< h {
		ramp := u32((y * 65535) / h)
		for x in 0 ..< w {
			seed = seed ~ bit_shift_left(seed, 13)
			seed = seed ~ bit_shift_right(seed, 17)
			seed = seed ~ bit_shift_left(seed, 5)
			noise := seed & 0x7FF // 0..2047
			base := u32(x * 14)
			v := clamp(ramp / 2 + base / 2 + noise, 0, 65535)
			i := y * w + x
			gray[i] = u16(v)
			pix[i * 2 + 0] = u8(v & 0xFF)
			pix[i * 2 + 1] = u8(v >> 8)
		}
	}
}

// ---- main ---------------------------------------------------------------------

main :: proc() {
	mode := Mode.A
	vsync := false
	for arg in os.args[1:] {
		if arg == "-scene=B" || arg == "-B" {
			mode = .B
		}
		if arg == "-scene=C" || arg == "-C" {
			mode = .C
		}
		if arg == "-vsync" {
			vsync = true
		}
	}
	state.mode = mode
	state.vsync = vsync

	odui_platform.process_dpi_awareness()
	st, werr := odui_platform.create_window({
		title      = "odui P1 perf probe",
		width_dip  = 1600,
		height_dip = 900,
		resizable  = true,
		csd        = true,
	})
	if st == nil {
		fmt.eprintf("create_window failed: %v\n", werr)
		return
	}
	defer odui_platform.destroy_window(st)

	gpu: odui_gpu.Device
	if !odui_gpu.gpu_init(&gpu) {
		fmt.eprintln("gpu_init failed")
		return
	}
	defer odui_gpu.gpu_shutdown(&gpu)

	client := odui_platform.client_rect_px(st)
	gw, gok := odui_gpu.gpu_create_swapchain(&gpu, win.HWND(st.hwnd), u32(client[0]), u32(client[1]))
	if !gok {
		fmt.eprintln("swapchain failed")
		return
	}
	g_gw_w, g_gw_h = gw.width, gw.height
	defer odui_gpu.gpu_destroy_swapchain(&gpu, gw)

	fs := new(odui_shape.Font_System)
	if !odui_shape.font_system_init(fs, context.allocator) {
		fmt.eprintln("font init failed")
		return
	}
	defer {
		odui_shape.font_system_destroy(fs)
		free(fs)
	}

	app: odui_core.App
	app.allocator = context.allocator
	app.font_system = fs
	odui_core.entity_registry_init(&app.entities, context.allocator)
	defer odui_core.entity_registry_destroy(&app.entities)
	app.keymaps = make([dynamic]odui_core.Keymap_Binding, 0, 8, context.allocator)
	defer delete(app.keymaps)
	odui_gpu.set_font_system(fs)

	backend := odui_core.Render_Backend{
		user_data       = &gpu,
		flush_batches   = proc(u: rawptr, w: ^odui_core.Window) { odui_gpu.gpu_flush_batches(u, w) },
		prepare_glyphs  = proc(u: rawptr, r: ^odui_shape.Shaped_Run, s: u16) -> bool { return odui_gpu.gpu_prepare_glyphs(u, r, s) },
		glyph_uv        = proc(u: rawptr, f: u16, g: u32, s: u16) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_gpu.glyph_uv_for(u, f, g, s) },
		glyph_snap      = proc(u: rawptr) -> bool { return odui_gpu.gpu_glyph_snap(u) },
		prepare_icon    = proc(u: rawptr, i: odui_core.Icon, sz: f32) -> (uv: [4]f32, sl: u8, ok: bool) { return odui_gpu.gpu_prepare_icon(u, i, sz) },
		create_texture  = proc(u: rawptr, w, h: int, pixels: []u8, f: odui_core.Texture_Format) -> rawptr { return odui_gpu.gpu_create_texture(u, w, h, pixels, f) },
		update_texture  = proc(u, t: rawptr, w, h: int, pixels: []u8, f: odui_core.Texture_Format) -> bool { return odui_gpu.gpu_update_texture(u, t, w, h, pixels, f) },
		destroy_texture = proc(u: rawptr, t: rawptr) { odui_gpu.release_srv(t) },
	}

	cwin := odui_core.window_create(&app, 0, client, f32(st.dpi) / 96.0, root_view, nil, &backend)
	defer odui_core.window_destroy(&app, cwin)
	cwin.gpu_win = gw
	cwin.clipboard_get = odui_platform.clipboard_get
	cwin.clipboard_set = odui_platform.clipboard_set

	// scene data: 27 MB buffer always built (upload source for B); C gets the
	// small texture. image_create uploads once — creation cost, not measured.
	gray_full := make([]u16, W * H)
	state.pixels = make([]u8, W * H * 2)
	fill_gray16(state.pixels, gray_full, W, H)
	gray_small := make([]u16, SMALL_W * SMALL_H)
	pix_small := make([]u8, SMALL_W * SMALL_H * 2)
	fill_gray16(pix_small, gray_small, SMALL_W, SMALL_H)

	if mode == .C {
		state.small = odui_core.image_create(cwin, SMALL_W, SMALL_H, .Gray16, pix_small)
	} else {
		state.img = odui_core.image_create(cwin, W, H, .Gray16, state.pixels)
	}

	frames := 0
	last_present := time.tick_now()

	for frames < CAPTURE {
		if odui_platform.pump_messages(st) == .ShouldQuit {
			fmt.eprintln("window closed early")
			break
		}

		odui_gpu.gpu_begin_frame(&gpu, gw, {0.05, 0.05, 0.06, 1})

		// scene B: periodic full-texture image_update (slice scroll simulation)
		if mode == .B && frames % UPLOAD_EVERY == 0 {
			t_up := time.tick_now()
			_ = odui_core.image_update(cwin, &state.img, state.pixels)
			up_us := f64(time.duration_microseconds(time.tick_diff(t_up, time.tick_now())))
			if state.upn < CAPTURE {
				state.up[state.upn] = up_us
				state.upn += 1
			}
		}

		odui_core.render_window_frame(&app, cwin, 0.016)
		_, lost := odui_gpu.gpu_present(&gpu, gw, vsync)
		if lost {
			fmt.eprintln("device lost")
			return
		}

		now := time.tick_now()
		dt_ms := f64(time.duration_nanoseconds(time.tick_diff(last_present, now))) / 1e6
		last_present = now
		if frames >= WARMUP && state.bn < CAPTURE {
			state.b[state.bn] = dt_ms
			state.bn += 1
		}
		frames += 1
	}

	// GPU-side cost of one frame's draw work (timestamps, no Present throttling)
	gpu_ms_avg := measure_gpu_frame_ms(&gpu, gw, &app, cwin)

	report(mode, vsync, gpu_ms_avg, gw, gpu.warp)
	write_json(mode, vsync, gpu_ms_avg)
	odui_base.input_reset_frame(&st.pending_input)
}

// ---- report --------------------------------------------------------------------

bit_shift_left :: proc(v: u32, s: int) -> u32 {
	return u32(uintptr(v) << u8(s))
}
bit_shift_right :: proc(v: u32, s: int) -> u32 {
	return u32(uintptr(v) >> u8(s))
}
Stats :: struct {
	n:    int,
	p50:  f64,
	p95:  f64,
	p99:  f64,
	mean: f64,
}

stats_of :: proc(values: []f64) -> Stats {
	s := Stats{n = len(values)}
	if len(values) == 0 {
		return s
	}
	q := make([]f64, len(values))
	copy(q, values)
	sort.sort(sort.slice_interface(&q))
	pick :: proc(q: []f64, frac: f64) -> f64 {
		i := int(frac * f64(len(q)))
		if i >= len(q) {
			i = len(q) - 1
		}
		return q[i]
	}
	s.p50 = pick(q, 0.50)
	s.p95 = pick(q, 0.95)
	s.p99 = pick(q, 0.99)
	for v in q {
		s.mean += v
	}
	s.mean /= f64(len(q))
	return s
}

report :: proc(mode: Mode, vsync: bool, gpu_ms_avg: f64, gw: ^odui_gpu.GPU_Window, warp: bool) {
	fmt.printf("\n==== scene %v (vsync=%v) ====\n", mode, vsync)
	fs := stats_of(state.b[:state.bn])
	fmt.printf("present-to-present: n=%d p50=%.3f p95=%.3f p99=%.3f mean=%.3f ms\n",
		fs.n, fs.p50, fs.p95, fs.p99, fs.mean)
	if state.upn > 0 {
		us := stats_of(state.up[:state.upn])
		fmt.printf("image_update (%d bytes, every %d frames): n=%d p50=%.3f p95=%.3f p99=%.3f mean=%.3f ms (CPU call time)\n",
			W * H * 2, UPLOAD_EVERY, us.n, us.p50, us.p95, us.p99, us.mean)
	}
	if gpu_ms_avg >= 0 {
		fmt.printf("gpu_draw_avg=%.3f ms/frame (D3D11 timestamp over 60 frames, no Present)\n", gpu_ms_avg)
	} else {
		fmt.printf("gpu_draw_avg=unavailable (%s)\n", warp ? "WARP timestamps" : "query timeout")
	}
	fmt.printf("device: %s; swapchain %v x %v FLIP_DISCARD, 2 buffers, SetMaximumFrameLatency(1)\n",
		warp ? "WARP" : "hardware", gw.width, gw.height)
}

// write_json lands the raw percentiles next to the exe (results/results.json).
write_json :: proc(mode: Mode, vsync: bool, gpu_ms_avg: f64) {
	fs := stats_of(state.b[:state.bn])
	us: Stats
	has_up := state.upn > 0
	if has_up {
		us = stats_of(state.up[:state.upn])
	}
	json := fmt.tprintf(
		"{{\n"+
		"  \"toolchain\": \"odin dev-2026-12-nightly:709b1cf\",\n"+
		"  \"date\": \"2026-12-14\",\n"+
		"  \"scene\": \"%v\",\n"+
		"  \"vsync\": %v,\n"+
		"  \"window\": \"1600x900 dip client 1616x939 px\",\n"+
		"  \"texture\": \"%dx%d Gray16 (%d bytes), gradient+noise\",\n"+
		"  \"viewports\": 4,\n"+
		"  \"present_to_present_ms\": {{\"n\": %d, \"p50\": %.3f, \"p95\": %.3f, \"p99\": %.3f, \"mean\": %.3f}},\n"+
		"  \"image_update_ms\": {{\"present\": %v, \"bytes\": %d, \"every\": %d, \"n\": %d, \"p50\": %.3f, \"p95\": %.3f, \"p99\": %.3f, \"mean\": %.3f}},\n"+
		"  \"gpu_draw_avg_ms\": %.3f,\n"+
		"  \"limits\": \"SetMaximumFrameLatency(1) via odui gpu_init; FLIP_DISCARD 2-buffer swapchain; Present(0) uncapped or Present(1) per run\"\n"+
		"}}\n",
		mode, vsync, W, H, W * H * 2,
		fs.n, fs.p50, fs.p95, fs.p99, fs.mean,
		has_up, W * H * 2, UPLOAD_EVERY, us.n, us.p50, us.p95, us.p99, us.mean,
		gpu_ms_avg,
	)
	_ = os.write_entire_file_from_string("results.json", json)
	_ = os.write_entire_file_from_string(fmt.tprintf("results_%v_%s.json", mode, vsync ? "vsync" : "uncapped"), json)
}

// measure_gpu_frame_ms brackets 60 rebuilds of the current scene with D3D11
// timestamp queries, isolating the GPU-side draw cost from Present/vsync.
measure_gpu_frame_ms :: proc(d: ^odui_gpu.Device, gw: ^odui_gpu.GPU_Window, app: ^odui_core.App, cwin: ^odui_core.Window) -> f64 {
	if d.warp {
		return -1
	}
	desc := d3d11.QUERY_DESC{Query = .TIMESTAMP_DISJOINT}
	q_disjoint: ^d3d11.IQuery
	if d.device->CreateQuery(&desc, &q_disjoint) < 0 || q_disjoint == nil {
		return -1
	}
	defer q_disjoint->Release()
	desc_t := d3d11.QUERY_DESC{Query = .TIMESTAMP}
	q0: ^d3d11.IQuery
	q1: ^d3d11.IQuery
	if d.device->CreateQuery(&desc_t, &q0) < 0 || q0 == nil {
		return -1
	}
	if d.device->CreateQuery(&desc_t, &q1) < 0 || q1 == nil {
		q0->Release()
		return -1
	}
	defer q0->Release()
	defer q1->Release()

	d.ctx->Flush()
	d.ctx->Begin(q_disjoint)
	d.ctx->End(q0)
	N :: 60
	for i in 0 ..< N {
		odui_gpu.gpu_begin_frame(d, gw, {0.05, 0.05, 0.06, 1})
		odui_core.render_window_frame(app, cwin, 0.016)
	}
	d.ctx->End(q1)
	d.ctx->End(q_disjoint)
	d.ctx->Flush()

	td: d3d11.QUERY_DATA_TIMESTAMP_DISJOINT
	t0: u64
	t1: u64
	start := time.tick_now()
	dl: [3]bool
	for {
		el := time.tick_diff(start, time.tick_now())
		if time.duration_milliseconds(el) > 500 {
			break
		}
		if !dl[0] && d.ctx->GetData(q_disjoint, &td, size_of(td), 0) == 0 {
			dl[0] = true
		}
		if !dl[1] && d.ctx->GetData(q0, &t0, size_of(t0), 0) == 0 {
			dl[1] = true
		}
		if !dl[2] && d.ctx->GetData(q1, &t1, size_of(t1), 0) == 0 {
			dl[2] = true
		}
		if dl[0] && dl[1] && dl[2] {
			break
		}
	}
	_ = dl
	if td.Disjoint == false && td.Frequency > 0 && t1 > t0 {
		return f64(t1 - t0) / f64(td.Frequency) * 1000.0 / f64(N)
	}
	return -1
}
