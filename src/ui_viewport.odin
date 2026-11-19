package nautilus

// Task 6 (M1): the viewport canvas — upload, image draw, W/L drag, pan,
// zoom, and the hover probe.
//
// Skald keeps only a raw pointer to the canvas `user` and draws later in
// the same frame, so the payload is owned (allocated in the frame arena
// and shallow-copied from state).

import "core:fmt"
import "core:math"
import rl "../vendor/skald"
import d "../vendor/dicom"

Viewport_Payload :: struct {
	state: View_State,
	input: rl.Input,
	theme: ^rl.Theme,
}

// View_State is the read-only slice of App_State the painter needs.
View_State :: struct {
	status: Load_Status,
	path:   string,
	vp:     Viewport_Window,
	frame:  ^Cached_Frame,
	index:  int, // viewport slot this panel renders
	active: bool, // this panel receives keyboard / toolbar actions
	// has_tree: a directory is open, so an unbound pane is a layout slot
	// rather than the app's initial state.
	has_tree: bool,
	// tool is the armed measurement tool; the pointer honours it so the
	// user does not have to hold a modifier chord.
	tool: Tool,
}

// vp_hover / vp_pressed carry the panel the pointer is over (and last
// pressed) from the painters — which know their bounds — back to the
// next frame's `view`, which owns the Msg channel. Main thread only.
@(private)
vp_hover: int = -1
@(private)
vp_pressed: int = -1

// vp_cursor_image is the pointer in image space for the hovered panel, so
// keyboard actions (Delete) can hit-test without a mouse event of their own.
@(private)
vp_cursor_image: [2]f64
@(private)
vp_cursor_valid: bool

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

@(private)
pending_delta: Viewport_Delta

// Label drag bookkeeping. Main thread only, like `pending_delta`: the
// painter latches the grab here because a multi-frame gesture outlives the
// per-frame delta.
@(private)
label_drag_index: int = -1
@(private)
label_drag_from: [2]f64
@(private)
label_drag_start: [2]f64

// viewport_rect places the image in canvas-local pixels: contain-fit at
// zoom 1, then zoom and pan. The quarter-turn swaps the fit box.
viewport_rect :: proc(vp: ^Viewport_Window, bounds: rl.Rect) -> (rect: rl.Rect, scale: f32) {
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
canvas_point_to_image :: proc(vp: ^Viewport_Window, bounds: rl.Rect, pt: [2]f32) -> (x, y: int, ok: bool) {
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
image_point_to_canvas :: proc(vp: ^Viewport_Window, bounds: rl.Rect, img_pt: [2]f32) -> [2]f32 {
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

// Pane_Edge is one side of a pane's frame: a filled bar `thickness` thick
// along one edge of the pane rect. Pure data so the geometry is testable.
Pane_Edge :: struct {
	x, y, w, h: f32,
	thickness:  int,
}

// PANE_FRAME_DARK is the inactive pane's frame in the dark theme.
//
// One step up the grey ramp from `theme_dark.border` (#2e323a): at that value
// the seam between two panes was drawn but unreadable against the #0f1115
// background. `elevated` (#21242b) is DARKER than `border`, so it cannot
// serve here; this sits between `border` and `fg_muted` (#8b95a3) — visible as
// a boundary, still clearly not a highlight.
PANE_FRAME_DARK :: u32(0x454b57)

// pane_border_color picks a pane's frame colour: the theme's primary for the
// active pane, a readable grey otherwise. Light themes already have a strong
// border (#d0d7de), so they keep their own token.
pane_border_color :: proc(th: rl.Theme, active: bool) -> rl.Color {
	if active do return th.color.primary
	// A light theme's border is already high-contrast; only the dark theme
	// needed a brighter frame.
	if th.color.bg.r > 0.5 do return th.color.border
	return rl.rgb(PANE_FRAME_DARK)
}

// pane_border_edges returns the four edges of a pane's frame.
//
// Every pane gets a frame — without one, a 2x2 layout reads as one picture
// cut into quarters, and the boundary between two similar images is
// invisible. The active pane keeps the highlight it already had; the others
// get a hairline in the theme's border colour.
//
// `thickness` clamps to the rect: a 1 px pane cannot hold a 2 px edge, and
// painting outside the pane would bleed into its neighbour.
pane_border_edges :: proc(r: rl.Rect, active: bool, active_thickness: int) -> [4]Pane_Edge {
	t := active ? active_thickness : 1
	if t < 1 do t = 1
	tf := f32(t)
	if tf > r.w do tf = r.w
	if tf > r.h do tf = r.h
	ti := int(tf)
	if ti < 1 do ti = 1
	return {
		{x = r.x, y = r.y, w = r.w, h = tf, thickness = ti},                    // top
		{x = r.x, y = r.y + r.h - tf, w = r.w, h = tf, thickness = ti},         // bottom
		{x = r.x, y = r.y, w = tf, h = r.h, thickness = ti},                    // left
		{x = r.x + r.w - tf, y = r.y, w = tf, h = r.h, thickness = ti},         // right
	}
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

// paint_viewport is the canvas draw callback. The GPU upload happens
// here because this is the only place with a renderer in scope.
paint_viewport :: proc(payload: ^Viewport_Payload, painter: rl.Canvas_Painter) {
	p := payload
	b := painter.bounds
	th := p.theme
	vp := &p.state.vp
	// The snapshot is a copy; keep the incoming values so the fold below
	// can tell whether this frame changed anything.
	prev_measure := vp.measure
	prev_angle := vp.angle
	frame := p.state.frame

	rl.draw_rect(painter.r, b, rl.rgb(0x000000))

	st := pane_state(frame, p.state.status, p.state.has_tree)
	switch st {
	case .Image:
		// fall through to the image path
	case .No_Image:
		label := "No Image"
		size := th.font.size_md
		dim := th.color.fg_muted
		dim.a *= 0.6
		w, _ := rl.measure_text(painter.r, label, size)
		rl.draw_text(painter.r, label, b.x + (b.w - w) * 0.5, b.y + b.h * 0.5 + size * 0.35,
			dim, size)
		return
	case .Loading, .Failed, .Hint:
		// Three hint lines, each centred horizontally in the pane and the
		// block centred vertically.
		lines := []string{
			"Ctrl+O 打开文件",
			"Ctrl+D 打开目录",
			"将文件或文件夹拖到此处",
		}
		#partial switch st {
		case .Loading:
			lines = []string{"正在加载 ..."}
		case .Failed:
			lines = []string{"无法打开文件"}
		}
		size := th.font.size_md
		lh := size * 1.7
		// Dimmer than muted text: the hint is chrome, not content.
		dim := th.color.fg_muted
		dim.a *= 0.6
		y := b.y + b.h * 0.5 - f32(len(lines)) * lh * 0.5
		for line in lines {
			w, _ := rl.measure_text(painter.r, line, size)
			rl.draw_text(painter.r, line, b.x + (b.w - w) * 0.5, y + lh * 0.75, dim, size)
			y += lh
		}
		return
	}

	// Upload-on-demand: a fresh frame (or a W/L change) invalidates the
	// texture. Build the RGBA buffer here, then push it to the GPU.
	if !vp.has_tex {
		rgba := make([]u8, len(frame.raw) / max(frame.info.bytes_per_sample, 1) * 4,
			context.temp_allocator)
		if frame_to_rgba(frame, vp.window, rgba) {
			// The GPU quad is axis-aligned, so rotation and flips are
			// baked into the uploaded pixels (orient_rgba mirrors
			// canvas_point_to_image exactly).
			tex, ow, oh := orient_rgba(rgba, frame.info.cols, frame.info.rows,
				vp.rotate, vp.flip_h, vp.flip_v, context.temp_allocator)

			uw, uh := u32(ow), u32(oh)
			ok := false
			if vp.tex_w == uw && vp.tex_h == uh {
				ok = rl.image_update_pixels(painter.r, vp.tex_name, uw, uh, tex)
			}
			if !ok {
				ok = rl.image_load_pixels_opts(painter.r, vp.tex_name, uw, uh, tex, false)
			}
			if ok {
				vp.tex_w = uw
				vp.tex_h = uh
				vp.has_tex = true
			}
		}
	}

	if vp.has_tex {
		rect, _ := viewport_rect(vp, b)
		if !rl.draw_image(painter.r, vp.tex_name, rect, .Fill) {
			rl.draw_rect(painter.r, rect, rl.rgb(0x331111))
		}
	}

	// Frame every pane: a hairline in the theme's border colour so adjacent
	// panes read as separate pictures, and the 2 px highlight on the one that
	// keyboard and toolbar actions target.
	frame_color := pane_border_color(th^, p.state.active)
	for e in pane_border_edges(b, p.state.active, int(scl(2))) {
		rl.draw_rect(painter.r, {e.x, e.y, e.w, e.h}, frame_color)
	}

	// Hover probe.
	inside := p.input.mouse_pos.x >= b.x && p.input.mouse_pos.y >= b.y &&
		p.input.mouse_pos.x < b.x + b.w && p.input.mouse_pos.y < b.y + b.h
	if inside {
		vp_hover = p.state.index
		if p.input.mouse_pressed[.Left] { vp_pressed = p.state.index }
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			vp.probe_valid = true
			vp.probe_xy = {ix, iy}
			probe_pixel(vp, frame, ix, iy)
		} else {
			vp.probe_valid = false
		}
	} else {
		vp.probe_valid = false
	}

	// Track the pointer in image space so the in-progress angle rays and
	// the live reading follow the cursor between clicks.
	if inside && frame != nil {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			vp.angle.hover = {f64(ix) + 0.5, f64(iy) + 0.5}
			vp.angle.hover_valid = true
			vp_cursor_image = vp.angle.hover
			vp_cursor_valid = true
		} else {
			vp.angle.hover_valid = false
		}
	} else {
		vp.angle.hover_valid = false
	}

	// Angle: three clicks (A, vertex B, C). Armed by the toolbar's angle
	// tool, or by the legacy Ctrl+Shift chord.
	if inside && frame != nil &&
	   angle_press_wanted(p.state.tool, p.input.mouse_pressed[.Left],
		.Shift in p.input.modifiers, .Ctrl in p.input.modifiers) {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			if angle_click(&vp.angle, {f64(ix) + 0.5, f64(iy) + 0.5}) {
				// Third point: the angle is final, so commit it.
				pending_delta.active = true
				pending_delta.vp = p.state.index
				pending_delta.completed = true
				pending_delta.annotation = Annotation{
					kind = .Angle,
					a = vp.angle.a,
					b = vp.angle.b,
					c = vp.angle.c,
					deg = vp.angle.deg,
				}
				pending_delta.clear_in_progress = true
			}
		}
	}

	// Length: drag to measure. Armed by the toolbar's length tool, or by
	// the legacy Shift chord (without Ctrl, which belongs to the angle).
	if inside && frame != nil &&
	   measure_press_wanted(p.state.tool, p.input.mouse_pressed[.Left],
		.Shift in p.input.modifiers && .Ctrl not_in p.input.modifiers) {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			vp.measure.active = true
			vp.measure.shown = false
			vp.measure.from = {f64(ix) + 0.5, f64(iy) + 0.5}
			vp.measure.to = vp.measure.from
		}
	}
	if vp.measure.active && !p.input.mouse_buttons[.Left] {
		vp.measure.active = false
		if frame != nil {
			vp.measure.value, vp.measure.unit = measure_distance(
				vp.measure.from, vp.measure.to, frame.pixel_spacing, frame.spacing_kind)
			vp.measure.shown = true
			// Commit: the drawing joins the list and the in-progress state
			// resets, so the next drag starts a new one.
			if measure_label_wanted(vp.measure.value, vp.measure.unit) {
				pending_delta.active = true
				pending_delta.vp = p.state.index
				pending_delta.completed = true
				pending_delta.annotation = Annotation{
					kind = .Length,
					value = vp.measure.value,
					unit = vp.measure.unit,
					from = vp.measure.from,
					to = vp.measure.to,
				}
				pending_delta.clear_in_progress = true
			}
		}
	}
	if vp.measure.active {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			vp.measure.to = {f64(ix) + 0.5, f64(iy) + 0.5}
			vp.measure.shown = true
			vp.measure.value, vp.measure.unit = measure_distance(
				vp.measure.from, vp.measure.to, frame.pixel_spacing, frame.spacing_kind)
		}
	}

	// Erase tool: a click removes the drawing under the pointer. Delete key
	// works too, via the same hit test (handled in update, which owns keys).
	if inside && frame != nil && erase_press_wanted(p.state.tool, p.input.mouse_pressed[.Left]) {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			pt := [2]f64{f64(ix) + 0.5, f64(iy) + 0.5}
			for i := len(vp.annotations) - 1; i >= 0; i -= 1 {
				if annotation_hit(vp.annotations[i], pt, erase_tolerance(vp)) {
					pending_delta.active = true
					pending_delta.vp = p.state.index
					pending_delta.erase_requested = true
					pending_delta.erase_index = i
					break
				}
			}
		}
	}

	// Label drag: with no tool armed, pressing on a label moves it. The
	// offset is kept in image space so the text stays beside the drawing.
	// `label_grabbed` makes the W/L gesture stand down this frame: a bare
	// left press otherwise starts a window drag at the same moment, which
	// is what made a label drag change the window instead.
	label_grabbed := false
	if inside && frame != nil &&
	   label_drag_wanted(p.state.tool, p.input.mouse_pressed[.Left],
		.Shift in p.input.modifiers, .Ctrl in p.input.modifiers) {
		if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
			pt := [2]f64{f64(ix) + 0.5, f64(iy) + 0.5}
			for i := len(vp.annotations) - 1; i >= 0; i -= 1 {
				if annotation_label_hit(vp, b, vp.annotations[i], pt, th.font.size_sm) {
					label_drag_index = i
					label_drag_from = pt
					label_drag_start = vp.annotations[i].label_offset
					label_grabbed = true
					break
				}
			}
		}
	}
	if label_drag_index >= 0 && label_drag_index < len(vp.annotations) {
		label_grabbed = true
		if p.input.mouse_buttons[.Left] {
			if ix, iy, ok := canvas_point_to_image(vp, b, p.input.mouse_pos); ok {
				off := label_offset_after_drag(label_drag_start, label_drag_from,
					{f64(ix) + 0.5, f64(iy) + 0.5})
				vp.annotations[label_drag_index].label_offset = off
				pending_delta.active = true
				pending_delta.vp = p.state.index
				pending_delta.label_dragging = true
				pending_delta.label_index = label_drag_index
				pending_delta.label_offset = off
			}
		} else {
			label_drag_index = -1
			pending_delta.active = true
			pending_delta.vp = p.state.index
			pending_delta.label_drag_done = true
		}
	}

	// Measurement/angle edits are produced by the painter, which only holds
	// a per-frame copy; fold them back or they vanish next frame. `active`
	// must be set: update only applies the delta when it is, which is why
	// a measurement used to be computed and then silently dropped.
	if vp.measure != prev_measure || vp.angle != prev_angle {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.measure = vp.measure
		pending_delta.angle = vp.angle
	}

	// W/L and pan drags fold into pending_delta (this `vp` is a per-frame
	// copy — mutating it would be thrown away); update applies the result
	// to the real viewport next frame.
	// W/L drag: right button anywhere, or left without Shift (Shift+Left
	// is the measurement tool, so the two never start together).
	//
	// The drag ORIGIN lives on the viewport (vp.wl_origin_*, latched by
	// apply_viewport_delta), not only in `pending_delta`: update clears
	// the delta after every fold, so a hold frame that consulted only the
	// delta saw a zeroed origin and dropped the gesture — the reason right
	// -drag W/L never moved either.
	if !label_grabbed &&
	   wl_press_wanted(p.input.mouse_pressed[.Right], p.input.mouse_pressed[.Left],
		.Shift in p.input.modifiers, p.state.tool) && inside {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.wl_drag = true
		pending_delta.window = vp.window
		pending_delta.wl_origin_w = vp.window.width
		pending_delta.wl_origin_l = vp.window.center
		pending_delta.drag_from = p.input.mouse_pos
	}
	if !label_grabbed &&
	   wl_hold_wanted(p.input.mouse_buttons[.Right], p.input.mouse_buttons[.Left],
		.Shift in p.input.modifiers, p.state.tool) && vp.wl_origin_w != 0 {
		dx := p.input.mouse_pos.x - vp.wl_drag_origin.x
		dy := p.input.mouse_pos.y - vp.wl_drag_origin.y
		w := max(vp.wl_origin_w * math.pow(f64(2), f64(dx) / 256.0), 1)
		l := vp.wl_origin_l + f64(dy) * vp.wl_origin_w / 512.0
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.wl_drag = true
		pending_delta.window = vp.window
		pending_delta.window.width = w
		pending_delta.window.center = l
		pending_delta.wl_origin_w = vp.wl_origin_w
		pending_delta.wl_origin_l = vp.wl_origin_l
		pending_delta.drag_from = vp.wl_drag_origin
	}
	if (p.input.mouse_released[.Right] || p.input.mouse_released[.Left]) && vp.wl_origin_w != 0 {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.wl_end = true
	}
	if p.input.mouse_pressed[.Middle] && inside {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.pan_drag = true
		pending_delta.pan = vp.pan
		pending_delta.pan_base = vp.pan
		pending_delta.drag_from = p.input.mouse_pos
	}
	if p.input.mouse_buttons[.Middle] && vp.pan_origin != {0, 0} {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.pan_drag = true
		pending_delta.pan = vp.pan_from + (p.input.mouse_pos - vp.pan_origin)
		pending_delta.pan_base = vp.pan_from
		pending_delta.drag_from = vp.pan_origin
	}
	if p.input.mouse_released[.Middle] && vp.pan_origin != {0, 0} {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.pan_end = true
	}

	// Ctrl+wheel zooms; a plain wheel pages the hovered series (view
	// sends that Msg), and must not leak a window/pan write.
	if inside && p.input.scroll.y != 0 && .Ctrl in p.input.modifiers {
		pending_delta.active = true
		pending_delta.vp = p.state.index
		pending_delta.zoomed = true
		pending_delta.zoom = clamp(vp.zoom * math.pow(f32(1.1), p.input.scroll.y), 0.05, 64)
	}

	// Measurement overlay: line + value at its midpoint.
	to_canvas :: proc(vp: ^Viewport_Window, b: rl.Rect, pt: [2]f64) -> [2]f32 {
		return image_point_to_canvas(vp, b, {f32(pt[0]) - 0.5, f32(pt[1]) - 0.5})
	}

	// Length overlay: line + value. The label is suppressed at zero extent
	// so pressing the first point does not read "0.0 mm".
	if vp.measure.shown {
		a := to_canvas(vp, b, vp.measure.from)
		c := to_canvas(vp, b, vp.measure.to)
		rl.draw_line(painter.r, a, c, 1.5, th.color.primary, true)
		if measure_label_wanted(vp.measure.value, vp.measure.unit) {
			label := fmt.tprintf("%.1f %s", vp.measure.value, vp.measure.unit)
			rl.draw_text(painter.r, label, (a.x + c.x) * 0.5 + 6, (a.y + c.y) * 0.5 - 6,
				th.color.primary, th.font.size_sm)
		}
	}

	// Committed drawings stay on screen; each new one adds to them.
	for ann in vp.annotations {
		switch ann.kind {
		case .Length:
			a := to_canvas(vp, b, ann.from)
			c := to_canvas(vp, b, ann.to)
			rl.draw_line(painter.r, a, c, 1.5, th.color.primary, true)
			if measure_label_wanted(ann.value, ann.unit) {
				label := fmt.tprintf("%.1f %s", ann.value, ann.unit)
				anchor := annotation_label_anchor(ann)
				la := to_canvas(vp, b, anchor)
				rl.draw_text(painter.r, label, la.x + label_pad_x, la.y - label_pad_y,
					th.color.primary, th.font.size_sm)
			}
		case .Angle:
			pa := to_canvas(vp, b, ann.a)
			pb := to_canvas(vp, b, ann.b)
			pc := to_canvas(vp, b, ann.c)
			rl.draw_line(painter.r, pa, pb, 1.5, th.color.warning, true)
			rl.draw_line(painter.r, pb, pc, 1.5, th.color.warning, true)
			label := fmt.tprintf("%.1f\u00b0", ann.deg)
			anchor := annotation_label_anchor(ann)
			la := to_canvas(vp, b, anchor)
			rl.draw_text(painter.r, label, la.x + label_pad_x, la.y - label_pad_y,
				th.color.warning, th.font.size_sm)
		}
	}

	// Angle overlay: the rays follow the cursor until the third point
	// locks the reading (see angle_guide for the per-click rules).
	if g := angle_guide(&vp.angle); g.show_first || g.show_second {
		vertex := g.show_second ? to_canvas(vp, b, g.second_from) : to_canvas(vp, b, g.first_to)
		if g.show_first {
			rl.draw_line(painter.r, to_canvas(vp, b, g.first_from),
				to_canvas(vp, b, g.first_to), 1.5, th.color.warning, true)
		}
		if g.show_second {
			rl.draw_line(painter.r, to_canvas(vp, b, g.second_from),
				to_canvas(vp, b, g.second_to), 1.5, th.color.warning, true)
		}
		if g.show_deg {
			label := fmt.tprintf("%.1f°", g.deg)
			rl.draw_text(painter.r, label, vertex.x + 8, vertex.y - 8, th.color.warning, th.font.size_sm)
		} else {
			rl.draw_text(painter.r, "选第 2 点", vertex.x + 8, vertex.y - 8,
				th.color.warning, th.font.size_sm)
		}
	}

	// 4-corner clinical HUD (g3-a) + bottom-right scale bar. Right-side
	// texts are measured and anchored to the pane's right edge so they
	// hug the corner at any pane size (2x2 panes are narrow).
	pad := scl(12)
	tl := short_name(p.state.path)
	rl.draw_text(painter.r, tl, b.x + pad, b.y + scl(20), th.color.fg, th.font.size_sm)
	tr := fmt.tprintf("%dx%d  %d-bit %v", frame.info.cols, frame.info.rows,
		frame.info.bits_stored, frame.info.photometric)
	trw, _ := rl.measure_text(painter.r, tr, th.font.size_sm)
	rl.draw_text(painter.r, tr, b.x + b.w - trw - pad, b.y + scl(20), th.color.fg_muted, th.font.size_sm)

	bl := fmt.tprintf("W %.0f / L %.0f   %.2fx", vp.window.width, vp.window.center, vp.zoom)
	if vp.probe_valid {
		bl = fmt.tprintf("%s   (%d, %d) %.0f", bl, vp.probe_xy.x, vp.probe_xy.y, vp.probe_real)
	}
	rl.draw_text(painter.r, bl, b.x + pad, b.y + b.h - scl(14), th.color.fg_muted, th.font.size_sm)

	_, unit := measure_distance({0, 0}, {100, 0}, frame.pixel_spacing, frame.spacing_kind)
	br := fmt.tprintf("100 px = %.1f %s",
		(frame.spacing_kind != .None && frame.pixel_spacing[1] > 0) ? 100.0 * frame.pixel_spacing[1] : 100.0,
		unit)
	brw, _ := rl.measure_text(painter.r, br, th.font.size_sm)
	rl.draw_text(painter.r, br, b.x + b.w - brw - pad, b.y + b.h - scl(14), th.color.fg_muted, th.font.size_sm)
}
