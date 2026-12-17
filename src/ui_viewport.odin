package nautilus

// Task 6 (M1): the viewport canvas — upload, image draw, W/L drag, pan,
// zoom, and the hover probe.
//
// The old painter model kept only a raw pointer to the canvas `user` and draws later in
// the same frame, so the payload is owned (allocated in the frame arena
// and shallow-copied from state).

import "core:fmt"
import "core:math"
import d "../vendor/dicom"
import oui "odui:ui"
import odui_core "odui:core"

// Rect is a canvas-local rectangle in logical pixels (x, y = top left).
// The pure viewport math (fit, pointer mapping) works on it.
Rect :: struct {
	x, y, w, h: f32,
}

// Vp_Gesture is the caller-owned per-frame gesture state one viewport's
// odui box folds into (P4). The old painter model kept drag origins and
// probe results in file-level globals (vp_hover/vp_pressed/vp_cursor_*)
// and a whole-state `pending_delta` writeback; the odui Response model
// reads the gesture straight off the box and keeps the multi-frame
// bookkeeping here, owned by the root view. Main thread only.
//
//  - hover_vp: the pane under the pointer this frame (-1 = none), for the
//    wheel-pages-hovered-series rule.
//  - press_vp: the pane a press landed on this frame (-1 = none), folded
//    into a Set_Active_Vp Msg by the root view.
//  - cursor_image / cursor_valid: the pointer in image space of the
//    hovered pane, so keyboard Delete hit-tests without a mouse event.
//  - wl/pan latch: the gesture's origin, latched on the press frame and
//    cleared on release, so a hold frame without a press keeps dragging.
Vp_Gesture :: struct {
	hover_vp:     int,
	press_vp:     int,
	cursor_image: [2]f64,
	cursor_valid: bool,

	// W/L drag latch (window origins + pointer position at press).
	wl_dragging: bool,
	wl_vp:       int,
	wl_origin_w: f64,
	wl_origin_l: f64,
	wl_from:     [2]f32,
	// pan drag latch (camera pan + pointer position at press).
	pan_dragging: bool,
	pan_vp:       int,
	pan_base:     [2]f32,
	pan_from:     [2]f32,
	// wheel edge: zoomed carries one Ctrl+wheel zoom (zoom_vp/zoom);
	// wheel_dir != 0 pages wheel_vp's series from the root view.
	zoomed:   bool,
	zoom_vp:  int,
	zoom:     f32,
	wheel_dir: int,
	wheel_vp:  int,
}

// gesture_take_zoom consumes one zoom edge (a frame's wheel arrives once).
gesture_take_zoom :: proc(g: ^Vp_Gesture) -> (vp: int, zoom: f32, ok: bool) {
	if !g.zoomed do return
	g.zoomed = false
	return g.zoom_vp, g.zoom, true
}

// gesture_take_wheel consumes one plain-wheel paging edge.
gesture_take_wheel :: proc(g: ^Vp_Gesture) -> (vp, dir: int, ok: bool) {
	if g.wheel_dir == 0 do return
	vp, dir = g.wheel_vp, g.wheel_dir
	g.wheel_dir = 0
	return vp, dir, true
}

// gesture_reset clears the per-frame edge fields; the drag latches survive
// (a hold frame must keep dragging). Call at frame start.
gesture_reset :: proc(g: ^Vp_Gesture) {
	g.hover_vp = -1
	g.press_vp = -1
	g.cursor_valid = false
}

// gesture_end_drag clears the drag latches once both buttons are up.
gesture_end_drag :: proc(g: ^Vp_Gesture) {
	if !g.wl_dragging && !g.pan_dragging do return
	g.wl_dragging = false
	g.pan_dragging = false
}

// Viewport_Delta carries the interactive drag result the painter hands
// back: a W/L drag changes `window`, a middle-drag changes `pan`, a
// scroll changes `zoom`. The application folds these into real
// `App_State` on the next update, and caches the drag origins so a
// multi-frame gesture stays continuous. Filled by painters, consumed
// (and cleared) by update — both on the main thread.
Viewport_Delta :: struct {
	active: bool,
	vp:     int,
	// wl_drag: this delta carries a W/L drag (window + origins valid).
	wl_drag: bool,
	// wl_end: the W/L button was released; clear the latched origins.
	wl_end: bool,
	// window is the live W/L; wl_origin_* are its pre-drag values.
	window:      d.Render_Options,
	wl_origin_w: f64,
	wl_origin_l: f64,
	// drag_from is the mouse position captured on the press frame; the
	// W/L and pan deltas are measured against it.
	drag_from: [2]f32,
	// pan_drag: this delta carries a pan drag (pan + pan_base valid).
	pan_drag: bool,
	// pan_end mirrors wl_end for the pan gesture.
	pan_end: bool,
	// pan is the live position; pan_base is the camera pan at press time.
	pan:      [2]f32,
	pan_base: [2]f32,
	zoomed:   bool,
	zoom:     f32,
	// measure / angle carry the painter's overlay edits: the painter only
	// ever holds a snapshot, so a finished measurement must be folded back
	// or it vanishes on the next frame.
	measure: Measurement,
	angle:   Angle_State,
	// completed: a drawing was just committed; `annotation` holds it. The
	// app appends it to the viewport's list instead of overwriting.
	completed: bool,
	annotation: Annotation,
	// clear_in_progress: the in-progress overlays are done and should be
	// reset, so the next press starts a fresh drawing.
	clear_in_progress: bool,
	// erase_index: remove this drawing (>=0) from the viewport's list.
	erase_index:     int,
	erase_requested: bool,
	// label_index / label_offset: the dragged label's new offset, in image
	// space, so it keeps its place through zoom and pan. -1 means "no label
	// drag": the zero value 0 would silently reset the first label, since
	// every delta carries this field.
	label_index:     int,
	label_offset:    [2]f64,
	label_dragging:  bool,
	label_drag_done: bool,
}

// viewport_rect places the image in canvas-local pixels: contain-fit at
// zoom 1, then zoom and pan. The quarter-turn swaps the fit box.
viewport_rect :: proc(vp: ^Viewport_Window, bounds: Rect) -> (rect: Rect, scale: f32) {
	rotated := vp.rotate == 1 || vp.rotate == 3
	iw := f32(rotated ? vp.img_h : vp.img_w)
	ih := f32(rotated ? vp.img_w : vp.img_h)
	if iw <= 0 || ih <= 0 do return bounds, 1
	fit := min(bounds.w / iw, bounds.h / ih)
	scale = fit * vp.zoom
	w := iw * scale
	h := ih * scale
	cx := bounds.x + bounds.w * 0.5 + vp.pan.x
	cy := bounds.y + bounds.h * 0.5 + vp.pan.y
	return {cx - w * 0.5, cy - h * 0.5, w, h}, scale
}

// canvas_point_to_image maps a canvas-local point to image coordinates,
// undoing the on-screen rotation and flips.
canvas_point_to_image :: proc(vp: ^Viewport_Window, bounds: Rect, pt: [2]f32) -> (x, y: int, ok: bool) {
	rect, _ := viewport_rect(vp, bounds)
	if pt.x < rect.x || pt.y < rect.y || pt.x >= rect.x + rect.w || pt.y >= rect.y + rect.h {
		return 0, 0, false
	}
	u := (pt.x - rect.x) / max(rect.w, 0.0001)
	v := (pt.y - rect.y) / max(rect.h, 0.0001)

	switch vp.rotate {
	case 1: u, v = v, 1 - u
	case 2: u, v = 1 - u, 1 - v
	case 3: u, v = 1 - v, u
	}
	if vp.flip_h do u = 1 - u
	if vp.flip_v do v = 1 - v

	iw := f32(vp.img_w)
	ih := f32(vp.img_h)
	x = clamp(int(u * iw), 0, vp.img_w - 1)
	y = clamp(int(v * ih), 0, vp.img_h - 1)
	return x, y, true
}

// image_point_to_canvas is the exact forward counterpart of
// canvas_point_to_image: maps image-space (x, y) in [0..img_w, 0..img_h]
// to canvas-local logical pixels under flip, quarter-turn, zoom, and pan.
image_point_to_canvas :: proc(vp: ^Viewport_Window, bounds: Rect, img_pt: [2]f32) -> [2]f32 {
	rect, _ := viewport_rect(vp, bounds)
	u := img_pt.x / max(f32(vp.img_w), 1)
	v := img_pt.y / max(f32(vp.img_h), 1)

	if vp.flip_h do u = 1 - u
	if vp.flip_v do v = 1 - v

	switch vp.rotate {
	case 1: u, v = 1 - v, u
	case 2: u, v = 1 - u, 1 - v
	case 3: u, v = v, 1 - u
	}
	return {rect.x + u * rect.w, rect.y + v * rect.h}
}

// measure_distance computes Euclidean length between two image-pixel
// points with honest DICOM spacing semantics:
//   - .Pixel_Spacing  -> calibrated "mm"
//   - .Imager_Spacing -> detector-plane "mm (Imager)"
//   - .None           -> uncalibrated "px"
measure_distance :: proc(a, b: [2]f64, spacing: [2]f64, kind: Spacing_Kind) -> (val: f64, unit: string) {
	if (kind == .Pixel_Spacing || kind == .Imager_Spacing) && spacing[0] > 0 && spacing[1] > 0 {
		// DICOM PixelSpacing is [row_spacing_mm (dy), col_spacing_mm (dx)].
		dx := (b.x - a.x) * spacing[1]
		dy := (b.y - a.y) * spacing[0]
		return math.sqrt(dx * dx + dy * dy), (kind == .Pixel_Spacing ? "mm" : "mm (Imager)")
	}
	dx := b.x - a.x
	dy := b.y - a.y
	return math.sqrt(dx * dx + dy * dy), "px"
}

// measure_angle_deg returns the angle at `vertex` (in degrees, 0..180)
// formed by rays vertex->a and vertex->c.
measure_angle_deg :: proc(a, vertex, c: [2]f64) -> f64 {
	ux, uy := a.x - vertex.x, a.y - vertex.y
	vx, vy := c.x - vertex.x, c.y - vertex.y
	nu := math.sqrt(ux * ux + uy * uy)
	nv := math.sqrt(vx * vx + vy * vy)
	if nu <= 1e-9 || nv <= 1e-9 do return 0
	cos_t := clamp((ux * vx + uy * vy) / (nu * nv), -1.0, 1.0)
	return math.acos(cos_t) * (180.0 / math.PI)
}

// measure_label_wanted hides the length label while the measurement has
// no extent: pressing the first point used to print "0.0 mm", which reads
// as a broken tool rather than "now drag".
measure_label_wanted :: proc(value: f64, unit: string) -> bool {
	return value > 0
}

// Angle_State is the three-click angle tool: A, vertex B, C. Pure so the
// click sequence is unit-tested without a window.
Angle_State :: struct {
	count: int,
	a:     [2]f64,
	b:     [2]f64,
	c:     [2]f64,
	shown: bool,
	deg:   f64,
	// hover is the pointer in image space, kept so the in-progress rays
	// and the live angle can follow the cursor between clicks.
	hover:       [2]f64,
	hover_valid: bool,
}

angle_reset :: proc(st: ^Angle_State) {
	st^ = Angle_State{}
}

// angle_click records one point. Returns true when the third point
// completed the measurement; the fourth click starts a new one.
angle_click :: proc(st: ^Angle_State, pt: [2]f64) -> bool {
	switch st.count {
	case 0:
		st.a = pt
		st.count = 1
		st.shown = false
		st.deg = 0
	case 1:
		st.b = pt
		st.count = 2
	case 2:
		st.c = pt
		st.count = 3
		st.deg = measure_angle_deg(st.a, st.b, st.c)
		st.shown = true
		return true
	case:
		angle_reset(st)
		st.a = pt
		st.count = 1
	}
	return false
}

// probe_pixel fills the probe fields from the cached frame's raw bytes.
probe_pixel :: proc(vp: ^Viewport_Window, frame: ^Cached_Frame, x, y: int) {
	info := frame.info
	vp.probe_xy = {x, y}
	// The sample offset is pixel index times samples per pixel. Indexing
	// `raw` by the pixel number alone is right only for a single-sample
	// frame; on a colour image it read the green channel of an earlier
	// pixel, so a dark pixel reported chroma (128) instead of its own value.
	samples := max(info.samples, 1)
	idx := (y * info.cols + x) * samples
	raw: i64
	switch info.bytes_per_sample {
	case 1:
		if idx < len(frame.raw) do raw = i64(frame.raw[idx])
	case 2:
		off := idx * 2
		if off + 1 < len(frame.raw) do raw = i64(u16(frame.raw[off]) | u16(frame.raw[off + 1]) << 8)
	case:
		return
	}
	real := lut_normalize(raw, info)
	vp.probe_raw = real
	if vp.window.slope != 0 do real = real * vp.window.slope + vp.window.intercept
	vp.probe_real = real
	g := lut_map(real, vp.window.center, vp.window.width)
	if vp.window.invert do g = 255 - g
	vp.probe_gray = g
}

// wl_press_wanted / wl_hold_wanted decide whether a pointer gesture is a
// window/level drag: right button always, left button only when no
// measurement tool is armed and Shift is not held (Shift+Left, and the
// toolbar tools, own the left button). Pure, so the button/modifier/tool
// matrix is unit-tested.
wl_press_wanted :: proc(right_pressed, left_pressed, shift: bool, tool: Tool = .None) -> bool {
	if right_pressed do return true
	return left_pressed && !shift && tool == .None
}

wl_hold_wanted :: proc(right_down, left_down, shift: bool, tool: Tool = .None) -> bool {
	if right_down do return true
	return left_down && !shift && tool == .None
}
// Pane_State is what one viewport panel should show. Pure so the
// priority order (image > No Image > status text) is unit-tested.
Pane_State :: enum u8 {
	Image,
	No_Image, // layout slot with no series bound
	Loading,
	Failed,
	Hint, // nothing opened yet
}

pane_state :: proc(frame: ^Cached_Frame, status: Load_Status, has_tree: bool) -> Pane_State {
	if frame != nil && status == .Ready do return .Image
	switch status {
	case .Loading: return .Loading
	case .Failed:  return .Failed
	case .Ready:   return .No_Image // live app, this pane has no series
	case .Idle:
	}
	return has_tree ? .No_Image : .Hint
}

// odui render path: the live window builds one vp_ext_build per pane, which
// pushes an odui box carrying the GPU texture and folds the pointer gestures
// itself.

// ext_scratch holds each viewport's upload staging: the oriented Gray16 (or
// RGBA8) bytes handed to image_create/image_update. Process-owned because the
// GPU upload is asynchronous from the CPU's view; the buffer must outlive the
// frame. Per-viewport so panes never alias.
@(private)
ext_scratch: [MAX_VIEWPORTS][]u8

// vp_ext_destroy releases one viewport's GPU texture and scratch. Called from
// state_destroy.
vp_ext_destroy :: proc(i: int) {
	if ext_scratch[i] != nil {
		delete(ext_scratch[i])
		ext_scratch[i] = nil
	}
}

// ext_params_gray converts the live W/L (stored-value domain) into the
// normalized [0,1] pair the External_Gray16 shader expects: the sample value
// range is u16, so width/65535 and center/65535 on the 0..1 sample scale.
// The centre mirrors when invert is set — but only together with the
// sample-level negation in gray16_effective_negate. Mirroring alone (the
// old handling) merely shifts the window along a still-positive-slope ramp
// on the un-flipped M2 samples; mirrored centre PLUS negated samples is an
// exact inversion: map(65535-v, 65535-c) == 1 - map(v, c) in the shader's
// interval form. The plain {w,c} alternative was capture-tested and blows
// MONOCHROME1 defaults to white (pre-flipped samples saturate a window
// centred in the stored domain), so the mirror stays, paired with the flip.
ext_params_gray :: proc(vp: ^Viewport_Window) -> [2]f32 {
	w := clamp(max(vp.window.width, 1.0) / 65535.0, 0.0, 1.0)
	c := clamp(vp.window.center / 65535.0, 0.0, 1.0)
	if vp.window.invert do c = 1.0 - c
	return {f32(w), f32(c)}
}

// gray16_effective_negate is whether the uploaded Gray16 samples must be
// negated (65535-v) relative to what frame_bytes_gray16 produced. That copy
// already negates MONOCHROME1 samples (the photometric inversion), and the
// window's invert flag starts set for MONOCHROME1, so the defaults need no
// further flip; toggling invert away from the photometric default is exactly
// the case that needs one more negation:
//   M1 invert=on  (default): effective=false — pre-flipped samples, plain window
//   M1 invert=off (toggled): effective=true  — flip back to the stored ramp
//   M2 invert=off (default): effective=false — stored ramp, plain window
//   M2 invert=on  (toggled): effective=true  — true negative of the ramp
gray16_effective_negate :: proc(vp: ^Viewport_Window, frame: ^Cached_Frame) -> bool {
	return vp.window.invert != (frame.info.photometric == .Monochrome1)
}

// gray16_probe_display maps a stored sample to the display byte the ext path
// shows, in reference (build_lut) semantics: window the stored sample, then
// flip the byte when invert is set. That equals the GPU result under the
// upload scheme above in both photometrics: the uploaded sample is
// negated exactly when needed so that, with ext_params_gray's mirrored
// centre on invert, map(65535-v, 65535-c) == 1 - map(v, c). Used by the
// hover probe so its readout matches what the GPU draws.
gray16_probe_display :: proc(vp: ^Viewport_Window, stored: i64) -> u8 {
	y := lut_map(f64(u16(stored)), vp.window.center, vp.window.width)
	if vp.window.invert do y = 255 - y
	return y
}

// vp_ext_upload_gray uploads one Gray16 frame for viewport `vp` (slot `i`):
// extract samples, orient, create or update the GPU texture. The texture only
// refreshes when the pixels change (new frame / orientation); ext_params
// carries every W/L change for free.
vp_ext_upload_gray :: proc(win: ^oui.Window, vp: ^Viewport_Window, frame: ^Cached_Frame, i: int) -> bool {
	n := frame.info.cols * frame.info.rows
	if n <= 0 do return false
	if len(ext_scratch[i]) < n * 2 {
		delete(ext_scratch[i])
		ext_scratch[i] = make([]u8, n * 2)
	}
	w, h, ok := frame_bytes_gray16(frame, vp, ext_scratch[i])
	if !ok {
		return false
	}
	src, ow, oh := orient_gray16(ext_scratch[i][:w*h*2], w, h,
		vp.rotate, vp.flip_h, vp.flip_v, gray16_effective_negate(vp, frame),
		context.temp_allocator)
	uw, uh := u32(ow), u32(oh)

	if vp.gpu_ok && vp.gpu_is_gray && vp.gpu_w == uw && vp.gpu_h == uh {
		return odui_core.image_update(win, &vp.gpu_img, src)
	}
	// New texture: release any previous handle first (also covers a format
	// switch — Gray16 and RGBA never share an image).
	odui_core.image_destroy(win, &vp.gpu_img)
	if len(ext_scratch[i]) < int(uw) * int(uh) * 2 {
		delete(ext_scratch[i])
		ext_scratch[i] = make([]u8, int(uw) * int(uh) * 2)
	}
	copy(ext_scratch[i], src)
	img := odui_core.image_create(win, int(uw), int(uh), .Gray16, ext_scratch[i])
	if img.srv == nil do return false
	vp.gpu_img = img
	vp.gpu_is_gray = true
	vp.gpu_w = uw
	vp.gpu_h = uh
	vp.gpu_ok = true
	return true
}

// vp_ext_upload_rgba uploads the CPU-LUT RGBA8 path for non-Gray16 frames.
vp_ext_upload_rgba :: proc(win: ^oui.Window, vp: ^Viewport_Window, frame: ^Cached_Frame, i: int) -> bool {
	n := frame.info.cols * frame.info.rows
	if n <= 0 do return false
	rgba := make([]u8, n * 4, context.temp_allocator)
	if !frame_to_rgba(frame, vp.window, rgba) do return false
	tex, ow, oh := orient_rgba(rgba, frame.info.cols, frame.info.rows,
		vp.rotate, vp.flip_h, vp.flip_v, context.temp_allocator)
	uw, uh := u32(ow), u32(oh)

	if vp.gpu_ok && !vp.gpu_is_gray && vp.gpu_w == uw && vp.gpu_h == uh {
		pre := make([]u8, len(tex), context.temp_allocator)
		odui_core.image_premul_rgba8(pre, tex)
		return odui_core.image_update(win, &vp.gpu_img, pre)
	}
	odui_core.image_destroy(win, &vp.gpu_img)
	if len(ext_scratch[i]) < int(uw) * int(uh) * 4 {
		delete(ext_scratch[i])
		ext_scratch[i] = make([]u8, int(uw) * int(uh) * 4)
	}
	copy(ext_scratch[i], tex)
	odui_core.image_premul_rgba8(ext_scratch[i][:len(tex)], ext_scratch[i][:len(tex)])
	img := odui_core.image_create(win, int(uw), int(uh), .RGBA8, ext_scratch[i])
	if img.srv == nil do return false
	vp.gpu_img = img
	vp.gpu_is_gray = false
	vp.gpu_w = uw
	vp.gpu_h = uh
	vp.gpu_ok = true
	return true
}

// vp_ext_build draws viewport `i` as one odui box with the GPU texture and
// folds every viewport gesture the odui way (P4): the W/L drag, the
// middle-button pan, the Ctrl-wheel zoom and the hover probe read
// `cx.input` + the box's Response directly and write through the caller
// -owned `g` (Vp_Gesture), so no painter delta round-trip and no
// file-level mutable viewport state. `update`'s fold
// (apply_viewport_delta) stays the single write path for W/L/pan/zoom.
vp_ext_build :: proc(cx: ^oui.Context, win: ^oui.Window, s: ^App_State, g: ^Vp_Gesture, i: int, loc := #caller_location) {
	vp := &s.viewports[i]
	frame := s.vframes[i]
	st := pane_state(frame, s.status, s.has_tree)

	is_active := i == s.active_vp
	// Pane background: black image well, warm hairline when idle, Kami ink-blue when active.
	bg := [4]f32{0, 0, 0, 1}
	bd := kami_pane_border_idle()
	if is_active do bd = kami_ink_text()

	gray_ok := frame != nil && gray16_eligible(frame)
	flags := oui.Box_Flags{.Clickable, .Clip, .Draw_Bg, .Draw_Border}
	params := [2]f32{1, 0.5}
	if st == .Image && win != nil {
		if gray_ok {
			flags += {.External_Gray16}
			if vp_ext_upload_gray(win, vp, frame, i) {
				params = ext_params_gray(vp)
			}
		} else {
			flags += {.External_RGBA}
			if vp_ext_upload_rgba(win, vp, frame, i) {
				params = {1, 1}
			}
		}
	}

	// var would be `opts: odui_core.Box_Options` in older Odin; assign directly.
	opts: odui_core.Box_Options
	opts.label = "vp"
	opts.salt = uintptr(700 + i)
	opts.flags = flags
	opts.size_spec = {oui.SIZE_FILL, oui.SIZE_FILL}
	// The pane-level border is drawn by the overlay below (on top of the
	// image prim), so nothing is emitted under the image here.
	opts.style = {bg_color = bg, border_color = bd, border_width = f32(0)}
	opts.ext_srv = vp.gpu_ok ? vp.gpu_img.srv : nil
	opts.ext_size = {f32(vp.gpu_w), f32(vp.gpu_h)}
	opts.ext_params = params
	opts.image_fit = .Contain
	if !vp.gpu_ok do opts.flags -= {.External_Gray16, .External_RGBA}

	box := odui_core.push_box(cx, opts, loc)
	if box == nil do return
	defer odui_core.pop_box(cx)

	resp := oui.response_of(cx, box.id)
	dpi := max(cx.dpi_scale, 0.01)
	rect := resp.rect_dip
	rw := max(rect[2] - rect[0], 1.0)
	rh := max(rect[3] - rect[1], 1.0)
	mx := cx.input.mouse_pos[0] / dpi
	my := cx.input.mouse_pos[1] / dpi

	if resp.hovered {
		g.hover_vp = i
		// Probe: map the pointer into image space through the same
		// orientation math the uploaded texture used.
		if frame != nil && vp.gpu_ok {
			u := clamp((mx - rect[0]) / rw, 0, 1)
			v := clamp((my - rect[1]) / rh, 0, 1)
			// Contain-fit letterboxing: the drawn quad is centred.
			iw := f32(vp.rotate % 2 == 1 ? vp.gpu_h : vp.gpu_w)
			ih := f32(vp.rotate % 2 == 1 ? vp.gpu_w : vp.gpu_h)
			scale := min(rw / iw, rh / ih)
			dw, dh := iw * scale, ih * scale
			if mx - rect[0] >= (rw - dw) * 0.5 && my - rect[1] >= (rh - dh) * 0.5 &&
			   mx - rect[0] <= (rw + dw) * 0.5 && my - rect[1] <= (rh + dh) * 0.5 {
				du := clamp(((mx - rect[0]) - (rw - dw) * 0.5) / max(dw, 0.001), 0, 1)
				dv := clamp(((my - rect[1]) - (rh - dh) * 0.5) / max(dh, 0.001), 0, 1)
				// Undo orientation on the normalized coords.
				switch vp.rotate {
				case 1: du, dv = dv, 1 - du
				case 2: du, dv = 1 - du, 1 - dv
				case 3: du, dv = 1 - dv, du
				case:
				}
				if vp.flip_h do du = 1 - du
				if vp.flip_v do dv = 1 - dv
				ix := clamp(int(du * f32(vp.img_w)), 0, vp.img_w - 1)
				iy := clamp(int(dv * f32(vp.img_h)), 0, vp.img_h - 1)
				vp.probe_valid = true
				probe_pixel(vp, frame, ix, iy)
				if gray_ok {
					vp.probe_gray = gray16_probe_display(vp, i64(vp.probe_raw))
				}
			} else {
				vp.probe_valid = false
			}
		} else {
			vp.probe_valid = false
		}
	} else {
		vp.probe_valid = false
	}

	// Activation: a press selects the pane, the way the old painter's
	// vp_pressed fold did.
	if resp.pressed {
		g.press_vp = i
	}

	// Pointer capture: once this pane's press owns the drag the capture
	// keeps the gesture alive while the button is down even outside the
	// rect, which is what a W/L drag needs mid-frame.
	captured := cx.win.pointer_capture == box.id

	// Release: no pointer button left down ends every drag.
	if (g.wl_dragging || g.pan_dragging) &&
	   !(.Left in cx.input.buttons_down) && !(.Right in cx.input.buttons_down) &&
	   !(.Middle in cx.input.buttons_down) {
		gesture_end_drag(g)
	}

	// Wheel: Ctrl+wheel zooms with the old painter's 1.1^notch curve and
	// 0.05..64 clamp; plain wheel pages the hovered pane (the root view
	// turns g.wheel_dir into the Page Msg). odui would otherwise hand the
	// raw delta to a scroller beneath the viewport, so it is cleared here.
	if (resp.hovered || captured) && cx.input.scroll_delta[1] != 0 {
		if .Ctrl in cx.win.press_mods {
			notches := cx.input.scroll_delta[1] / -33.0
			g.zoomed = true
			g.zoom_vp = i
			g.zoom = clamp(vp.zoom * math.pow(f32(1.1), notches), 0.05, 64)
		} else {
			g.wheel_dir = cx.input.scroll_delta[1] < 0 ? 1 : -1
			g.wheel_vp = i
		}
		cx.input.scroll_delta = {0, 0}
	}

	// W/L drag: right button anywhere on the pane, or a bare left press
	// when no measurement tool is armed (wl_press_wanted keeps the
	// button/modifier/tool matrix from the old painter, still unit-tested).
	// The origins latch on `g` (caller-owned): a hold frame has no press
	// edge, so the gesture must survive across frames without any delta
	// round-trip. Writing the viewport directly is safe because the root
	// view runs on the main thread with the same state `update` folds.
	in_box := resp.hovered || captured
	any_down := .Left in cx.input.buttons_down || .Right in cx.input.buttons_down

	if in_box && !g.wl_dragging && !g.pan_dragging &&
	   wl_press_wanted(.Right in cx.input.buttons_down, resp.pressed,
		.Shift in cx.win.press_mods, s.tool) {
		g.wl_dragging = true
		g.wl_vp = i
		g.wl_origin_w = vp.window.width
		g.wl_origin_l = vp.window.center
		g.wl_from = {mx, my}
	}
	if g.wl_dragging && g.wl_vp == i && any_down {
		dx := mx - g.wl_from.x
		dy := my - g.wl_from.y
		w := max(g.wl_origin_w * math.pow(f64(2), f64(dx) / 256.0), 1)
		l := g.wl_origin_l + f64(dy) * g.wl_origin_w / 512.0
		if vp.window.width != w || vp.window.center != l {
			vp.window.width = w
			vp.window.center = l
		}
	}

	// Middle-button pan. pan_base/pan_from latch at press; the camera pan
	// writes the viewport directly — same math as the old painter (the
	// pointer delta since press added to the press-time pan).
	if in_box && !g.wl_dragging && !g.pan_dragging {
		for k in 0 ..< cx.input.mouse_event_count {
			ev := &cx.input.mouse_events[k]
			if ev.button == .Middle && ev.down {
				g.pan_dragging = true
				g.pan_vp = i
				g.pan_base = vp.pan
				g.pan_from = {mx, my}
				break
			}
		}
	}
	if g.pan_dragging && g.pan_vp == i && .Middle in cx.input.buttons_down {
		vp.pan.x = g.pan_base.x + (mx - g.pan_from.x)
		vp.pan.y = g.pan_base.y + (my - g.pan_from.y)
	}

	// Measurement tools (ported from the old painter's click handling):
	// the toolbar arms s.tool, Shift+Left is the legacy length chord and
	// Ctrl+Shift+Left the legacy angle chord. Length completes on the
	// second click (click-click) or on release after a drag (the old
	// drag; a plain click's release at the first point has zero extent
	// and simply stays armed for the second click). Angle takes three
	// clicks via angle_click. Committed drawings join vp.annotations,
	// which the overlay below draws. wl_press_wanted already refuses to
	// start a W/L drag while a tool is armed, so the left button is
	// solely the tool's here.
	if frame != nil {
		tool_bounds := Rect{rect[0], rect[1], rw, rh}
		tool_pt, tool_ok := [2]f64{0, 0}, false
		if in_box {
			if ix, iy, ok := canvas_point_to_image(vp, tool_bounds, {mx, my}); ok {
				tool_pt = {f64(ix) + 0.5, f64(iy) + 0.5}
				tool_ok = true
				vp.angle.hover = tool_pt
				vp.angle.hover_valid = true
				g.cursor_image = tool_pt
				g.cursor_valid = true
			} else {
				vp.angle.hover_valid = false
			}
		} else {
			vp.angle.hover_valid = false
		}

		shift := .Shift in cx.win.press_mods
		ctrl := .Ctrl in cx.win.press_mods
		// resp.pressed is level-triggered (pressed && capture), not an
		// edge — a held button would re-fire every frame and spend all
		// three angle clicks (or both length clicks) on one press. Take
		// the true press edge from the raw mouse events, like pan does.
		left_edge := false
		for k in 0 ..< cx.input.mouse_event_count {
			ev := &cx.input.mouse_events[k]
			if ev.button == .Left && ev.down {
				left_edge = true
				break
			}
		}
		// Erase tool: a left click removes the drawing under the pointer
		// (port of erase_press_wanted / annotations_delete_at; the model
		// and tolerance proc existed but no gesture consumed them).
		if tool_ok && erase_press_wanted(s.tool, left_edge) {
			annotations_delete_at(&vp.annotations, tool_pt, erase_tolerance(vp))
		}
		if tool_ok && angle_press_wanted(s.tool, left_edge, shift, ctrl) {
			if angle_click(&vp.angle, tool_pt) {
				annotations_add(&vp.annotations, Annotation{
					kind = .Angle,
					a = vp.angle.a,
					b = vp.angle.b,
					c = vp.angle.c,
					deg = vp.angle.deg,
				})
				angle_reset(&vp.angle)
			}
		} else if tool_ok && measure_press_wanted(s.tool, left_edge, shift && !ctrl) {
			if vp.measure.active {
				// Second click: the length is fixed at
				// this point.
				vp.measure.to = tool_pt
				vp.measure.value, vp.measure.unit = measure_distance(
					vp.measure.from, vp.measure.to, frame.pixel_spacing, frame.spacing_kind)
				if measure_label_wanted(vp.measure.value, vp.measure.unit) {
					annotations_add(&vp.annotations, Annotation{
						kind = .Length,
						value = vp.measure.value,
						unit = vp.measure.unit,
						from = vp.measure.from,
						to = vp.measure.to,
					})
				}
				vp.measure = Measurement{}
			} else {
				// First press: a pending length. `dragging` marks the held
				// button so the release path below can tell a drag from a
				// click-click first point.
				vp.measure = Measurement{
					active = true,
					dragging = true,
					from = tool_pt,
					to = tool_pt,
				}
			}
		}
		// Length rubber band: while a measurement is pending, the endpoint
		// follows the pointer every frame, button held or not, so the line
		// draws after the first click (click-click) as well as during a drag.
		if vp.measure.active && tool_ok {
			vp.measure.to = tool_pt
			vp.measure.shown = true
			vp.measure.value, vp.measure.unit = measure_distance(
				vp.measure.from, vp.measure.to, frame.pixel_spacing, frame.spacing_kind)
		}
		// Release commit: only after a real drag (the button went down at the
		// first point) with non-zero extent. A plain click has zero extent
		// and stays pending for the second click (above).
		if vp.measure.active && vp.measure.dragging && !(.Left in cx.input.buttons_down) {
			vp.measure.dragging = false
			if measure_label_wanted(vp.measure.value, vp.measure.unit) {
				annotations_add(&vp.annotations, Annotation{
					kind = .Length,
					value = vp.measure.value,
					unit = vp.measure.unit,
					from = vp.measure.from,
					to = vp.measure.to,
				})
				vp.measure = Measurement{}
			}
		}
	}

	// Measurement vectors (P5): the length / angle overlay, drawn the same
	// way paint_viewport drew it but in odui vector boxes. The odui box is
	// in DIP and the viewport's zoom/pan live on `vp` (P4 wrote them
	// directly), so image_point_to_canvas / viewport_rect apply with the
	// box's own rect as bounds. Coordinates are parent-relative; the
	// floating boxes anchor to this pane box.
	if frame != nil {
		bounds := Rect{rect[0], rect[1], rw, rh}
		to_canvas :: proc(vp: ^Viewport_Window, b: Rect, pt: [2]f64) -> [2]f32 {
			p := image_point_to_canvas(vp, b, {f32(pt[0]) - 0.5, f32(pt[1]) - 0.5})
			// draw_line / floating leaves take PARENT-relative DIP, but
			// image_point_to_canvas returns bounds-absolute coords (bounds
			// origin = the pane's own rect origin); subtract it back so
			// overlays land on this pane instead of a pane-offset too far.
			return {p.x - b.x, p.y - b.y}
		}
		primary := kami_ink_text()
		warning := kami_angle_color()

		// In-progress length.
		if vp.measure.shown {
			a := to_canvas(vp, bounds, vp.measure.from)
			c := to_canvas(vp, bounds, vp.measure.to)
			odui_core.draw_line(cx, a, c, 1.5, primary)
			if measure_label_wanted(vp.measure.value, vp.measure.unit) {
				odu_measure_label(cx, fmt.tprintf("%.1f %s", vp.measure.value, vp.measure.unit),
					{(a.x + c.x) * 0.5 + 6, (a.y + c.y) * 0.5 - 6}, primary)
			}
		}
		// Committed drawings.
		for ann in vp.annotations {
			switch ann.kind {
			case .Length:
				a := to_canvas(vp, bounds, ann.from)
				c := to_canvas(vp, bounds, ann.to)
				odui_core.draw_line(cx, a, c, 1.5, primary)
				if measure_label_wanted(ann.value, ann.unit) {
					anchor := annotation_label_anchor(ann)
					la := to_canvas(vp, bounds, anchor)
					odu_measure_label(cx, fmt.tprintf("%.1f %s", ann.value, ann.unit),
						{la.x + label_pad_x, la.y - label_pad_y}, primary)
				}
			case .Angle:
				pa := to_canvas(vp, bounds, ann.a)
				pb := to_canvas(vp, bounds, ann.b)
				pc := to_canvas(vp, bounds, ann.c)
				odui_core.draw_line(cx, pa, pb, 1.5, warning)
				odui_core.draw_line(cx, pb, pc, 1.5, warning)
				anchor := annotation_label_anchor(ann)
				la := to_canvas(vp, bounds, anchor)
				odu_measure_label(cx, fmt.tprintf("%.1f\u00b0", ann.deg),
					{la.x + label_pad_x, la.y - label_pad_y}, warning)
			}
		}
		// In-progress angle rays (angle_guide is the pure per-click state).
		if g := angle_guide(&vp.angle); g.show_first || g.show_second {
			vertex := g.show_second ? to_canvas(vp, bounds, g.second_from) : to_canvas(vp, bounds, g.first_to)
			if g.show_first {
				odui_core.draw_line(cx, to_canvas(vp, bounds, g.first_from),
					to_canvas(vp, bounds, g.first_to), 1.5, warning)
			}
			if g.show_second {
				odui_core.draw_line(cx, to_canvas(vp, bounds, g.second_from),
					to_canvas(vp, bounds, g.second_to), 1.5, warning)
			}
			text := g.show_deg ? fmt.tprintf("%.1f°", g.deg) : "选第 2 点"
			odu_measure_label(cx, text, {vertex.x + 8, vertex.y - 8}, warning)
		}
	}

	// Pane highlight: a child box with Draw_Border, emitted after this box's
	// ext image (children emit after their parent, so it sits on top) and
	// laid out in the CURRENT frame. The old draw_line overlay used
	// response_of's previous-frame pane rect, which lagged one frame behind
	// the layout and made the border jitter and drift while a splitter or the
	// window edge was being dragged. Active 3 DIP primary, inactive 1 DIP grey.
	if frame != nil && vp.gpu_ok {
		bw: f32 = is_active ? 2 : 1
		hl: odui_core.Box_Options
		hl.label = "vp-border"
		hl.salt = uintptr(800 + i)
		hl.flags = {.Draw_Border}
		hl.size_spec = {oui.SIZE_FILL, oui.SIZE_FILL}
		hl.style = {border_color = bd, border_width = bw}
		if ov := odui_core.push_box(cx, hl); ov != nil {
			odui_core.pop_box(cx)
		}
	}

}

// vp_scrub_build is the frame scrubber for the active pane's multi-frame
// series. odu_root_view calls it from the single shared 12 DIP lane at the
// far right of the pane area, outside every pane; that lane is always
// reserved so switching the active pane never resizes anything.
vp_scrub_build :: proc(cx: ^oui.Context, s: ^App_State, i: int) {
	total := len(s.flips[i].frames)
	if total <= 1 || s.vframes[i] == nil do return
	my := cx.input.mouse_pos[1] / max(cx.dpi_scale, 0.01)
	track_opts: odui_core.Box_Options
	track_opts.label = "vp-scrub-track"
	track_opts.salt = uintptr(900 + i)
	track_opts.flags = {.Clickable, .Draw_Bg}
	track_opts.layout_axis = .Vertical
	track_opts.size_spec = {odui_core.size_fixed(8), oui.SIZE_FILL}
	track_opts.style = {
		bg_color = odui_core.color_with_alpha(cx.theme.colors.fg, 0.20),
		corner_radii = {3, 3, 3, 3},
	}
	if track := odui_core.push_box(cx, track_opts); track != nil {
		// Drag/click scrub: pointer capture on the track lands before build,
		// so the press frame maps too. The pointer's DIP y against the track's
		// previous-frame rect selects the frame; show_entry_in installs it and
		// marks the sidebar.
		if cx.win.pointer_capture == track.id && .Left in cx.input.buttons_down {
			tr := oui.response_of(cx, track.id).rect_dip
			th := tr[3] - tr[1]
			if th > 0.5 {
				frac := clamp((my - tr[1]) / th, 0, 1)
				idx := clamp(int(math.round(f64(frac) * f64(total - 1))), 0, total - 1)
				if idx != s.flips[i].cursor {
					s.flips[i].cursor = idx
					show_entry_in(s, s.flips[i].frames[idx], i)
				}
			}
		}
		cur := clamp(s.flips[i].cursor, 0, total - 1)
		if cur > 0 {
			odui_core.leaf(cx, {
				size_spec = {oui.SIZE_FILL, oui.fill(f32(cur))},
			})
		}
		odui_core.leaf(cx, {
			flags = {.Draw_Bg},
			size_spec = {oui.SIZE_FILL, odui_core.size_fixed(20)},
			style = {bg_color = cx.theme.colors.primary, corner_radii = {3, 3, 3, 3}},
		})
		if total - 1 - cur > 0 {
			odui_core.leaf(cx, {
				size_spec = {oui.SIZE_FILL, oui.fill(f32(total - 1 - cur))},
			})
		}
		odui_core.pop_box(cx)
	}
}

// vp_hud_build draws the 4-corner clinical HUD as floating leaves anchored to
// the per-pane wrapper column odu_pane pushes around vp_ext_build. Running
// while that wrapper is the current box lets the leaves anchor to the pane
// cell in the CURRENT frame instead of the vp box's post-fit image rect plus
// previous-frame pane offsets, which drifted and jittered while a sidebar
// splitter or the window edge was dragged.
vp_hud_build :: proc(cx: ^oui.Context, s: ^App_State, i: int) {
	frame := s.vframes[i]
	if frame == nil do return
	vp := &s.viewports[i]
	pad := f32(12)
	pad_y := f32(8)
	fg := cx.theme.colors.fg
	muted := cx.theme.colors.fg_muted
	// Directory mode leaves s.path empty (only CLI file loads set it);
	// fall back to the frame's own file so the corner label still names
	// the slice on screen.
	name_src := s.path
	if name_src == "" do name_src = frame.key.file

	// One pane-sized overlay holds a top and a bottom row, each with a
	// left and a right label. The rows clamp their labels (the left one
	// grows and ellipsizes, the right one caps at the inner width), so a
	// narrow pane can never push an annotation past the pane edge. The
	// overlay's extent is the wrapper's last published rect (current_box
	// is the pane wrapper here); a floating box sizes against the window,
	// not its parent, so fill(1) would not work.
	wrap := oui.current_box(cx)
	if wrap == nil do return
	pr := oui.response_of(cx, wrap.id).rect_dip
	pw := pr[2] - pr[0]
	ph := pr[3] - pr[1]
	// The wrapper rect is last frame's (build runs before layout), so a
	// layout change shows up here one frame late. The app idles when no
	// frame is due, so the last rendered frame would keep the old extent
	// until the next input. Ask for one settle frame whenever this frame
	// consumed input, the window size changed, or the rect moved.
	win_px := cx.win.physical_size
	if vp.hud_w != pw || vp.hud_h != ph ||
	   vp.hud_win_w != f32(win_px[0]) || vp.hud_win_h != f32(win_px[1]) ||
	   cx.input.mouse_event_count > 0 || cx.input.click_count > 0 || cx.input.key_count > 0 {
		vp.hud_w = pw
		vp.hud_h = ph
		vp.hud_win_w = f32(win_px[0])
		vp.hud_win_h = f32(win_px[1])
		odui_core.request_frame_in(cx, 0)
	}
	// Below ~64 DIP there is no room for two corner labels; a cell clamped
	// to zero width would skip the vendor ellipsis and spill its text.
	if pw <= 2 * pad + 40 || ph <= 2 * pad_y + 40 do return
	inner_w := pw - 2 * pad
	// The right label may take up to 60% of the inner width; the left one
	// grows into what is left, so neither can starve the other to zero.
	right_w := inner_w * 0.6

	ov_opts: odui_core.Box_Options
	ov_opts.label = "vp-hud"
	ov_opts.salt = uintptr(i)
	ov_opts.flags = {.Floating}
	ov_opts.float_anchor = .Parent_Top_Left
	ov_opts.float_offset = {0, 0}
	ov_opts.size_spec = {odui_core.size_fixed(pw), odui_core.size_fixed(ph)}
	ov_opts.padding = {pad, pad_y, pad, pad_y}
	ov_opts.layout_axis = .Vertical
	ov_opts.justify = .Space_Between
	if ov := odui_core.push_box(cx, ov_opts); ov != nil {
		defer odui_core.pop_box(cx)

		tr := fmt.tprintf("%dx%d  %d-bit %v", frame.info.cols, frame.info.rows,
			frame.info.bits_stored, frame.info.photometric)
		if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(18)}, gap = 8}) {
			vp_hud_cell(cx, short_name(name_src), true, inner_w, fg, 13, uintptr(i) * 8)
			vp_hud_cell(cx, tr, false, right_w, muted, 12, uintptr(i) * 8 + 1)
		}

		hud := fmt.tprintf("W %.0f / L %.0f   %.2fx", vp.window.width, vp.window.center, vp.zoom)
		if total := len(s.flips[i].frames); total > 0 {
			hud = fmt.tprintf("%d/%d   %s", s.flips[i].cursor + 1, total, hud)
		}
		if vp.probe_valid {
			hud = fmt.tprintf("%s   (%d, %d) %.0f", hud, vp.probe_xy.x, vp.probe_xy.y, vp.probe_real)
		}
		_, unit := measure_distance({0, 0}, {100, 0}, frame.pixel_spacing, frame.spacing_kind)
		scale_v := 100.0
		if frame.spacing_kind != .None && frame.pixel_spacing[1] > 0 {
			scale_v = 100.0 * frame.pixel_spacing[1]
		}
		if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(18)}, gap = 8}) {
			vp_hud_cell(cx, hud, true, inner_w, muted, 12, uintptr(i) * 8 + 2)
			vp_hud_cell(cx, fmt.tprintf("100 px = %.1f %s", scale_v, unit), false, right_w, muted, 12, uintptr(i) * 8 + 3)
		}
	}
}

// vp_hud_cell is one corner label inside the HUD overlay: a grow cell whose
// text ellipsizes against the row's remaining width, or a text cell capped
// at the overlay's inner width. The label is the cell's OWN text, not a
// child leaf: a Text_Content box measures its own text, so a cell that
// only wraps a child measures 0 and the row reserves no width for it.
@(private)
vp_hud_cell :: proc(cx: ^oui.Context, label: string, grow: bool, max_w: f32, color: [4]f32, size: f32, salt: uintptr) {
	spec := odui_core.size_text()
	if grow {
		spec = odui_core.size_grow(1, 0)
	}
	if max_w > 0 {
		spec.max_dip = max_w
	}
	mono := oui.ensure_mono_font(cx)
	odui_core.leaf(cx, {
		label         = "vp-hud-cell",
		salt          = salt,
		flags         = {.Draw_Text},
		size_spec     = {spec, odui_core.size_fixed(18)},
		text_valign   = .Center,
		text_overflow = .Ellipsis,
		style         = {text_color = color, font_size_dip = size, font_family = mono},
		text          = label,
	})
}

// odu_measure_label floats one overlay text at `at` (parent-relative DIP),
// the same floating-leaf pattern vp_hud_build uses.
@(private)
odu_measure_label :: proc(cx: ^oui.Context, text: string, at: [2]f32, color: [4]f32) {
	mono := oui.ensure_mono_font(cx)
	odui_core.leaf(cx, {
		label = "vp-measure-label",
		flags = {.Floating, .Draw_Text},
		size_spec = {odui_core.size_text(), odui_core.size_text()},
		float_anchor = .Parent_Top_Left,
		float_offset = at,
		style = {text_color = color, font_size_dip = f32(12), font_family = mono},
		text = text,
	})
}

// gray16_eligible mirrors frame_bytes_gray16's format gate without the copy,
// so the build step can pick the ext box kind before uploading.
gray16_eligible :: proc(f: ^Cached_Frame) -> bool {
	info := f.info
	if info.samples != 1 || info.bytes_per_sample != 2 do return false
	if info.bits_allocated != 16 || info.bits_stored != 16 do return false
	return info.photometric == .Monochrome1 || info.photometric == .Monochrome2
}
