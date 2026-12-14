package odui_chart

// odui:chart — charts drawn with the core primitives.
//
// A chart is one clipped box whose primitives are laid out from the box's
// rectangle: bars are `draw_rect`, grid lines, axes and polyline segments are
// `draw_line`, markers `draw_circle`. Axis captions are floating label leaves.
//
// Each line/ring primitive takes one of the kernel's 256 floating slots, so a
// chart budgets them: `LINE_SLOT_BUDGET` covers the grid, the segments and the
// markers, and a series longer than `max_points` is strided down to that many
// points (the shape is preserved, the slot count is bounded).
//
// Geometry comes from the box's *previous-frame* rect (`box_prev_rect`), the
// same way the table measures its columns: a chart therefore paints from its
// second frame on, which is invisible in a running window and keeps the widget
// a single pass with no post-layout drawing.
//
// Nothing here allocates: point buffers live in the caller's arrays, label text
// goes through `fmt.tprintf` on the frame arena.

import "core:fmt"
import "core:math"
import core "odui:core"
import odui_shape "odui:text/shape"

// LINE_SLOT_BUDGET is how many floating slots (line/ring primitives) one chart
// may spend; the kernel's hard cap is MAX_FLOATING (256) for the whole frame, and
// a page can hold several charts.
LINE_SLOT_BUDGET :: 40

CHART_PAD_LEFT :: f32(52) // room for the widest y caption ("-1000") plus a 6 DIP gap
CHART_PAD_RIGHT :: f32(36) // room for the last x caption's right half
CHART_PAD_TOP :: f32(8)
CHART_PAD_BOTTOM :: f32(26)

// chart_nice_max rounds a value up to 1, 2, 2.5, 5 or 10 times a power of ten,
// so grid lines land on readable numbers.
@(private)
chart_nice_max :: proc(v: f32) -> f32 {
	if !(v > 0) || v != v {
		return 1
	}
	mag: f32 = 1
	for i in 0 ..< 32 {
		if v / mag < 10 {
			break
		}
		mag *= 10
	}
	for i in 0 ..< 32 {
		if v / mag >= 1 {
			break
		}
		mag /= 10
	}
	for f in ([]f32{1, 2, 2.5, 5, 10}) {
		if v <= f * mag + 0.0001 {
			return f * mag
		}
	}
	return 10 * mag
}

// chart_box pushes the chart's clipped container and returns its previous-frame
// rect plus whether anything can be painted yet.
@(private)
chart_begin :: proc(cx: ^core.Context, label: string, width_dip, height_dip: f32, salt: uintptr, loc := #caller_location, focusable: bool = false) -> (box: ^core.Box, rect: [4]f32, ready: bool) {
	spec: [2]core.Size_Spec
	if width_dip > 0 {
		spec = {core.size_fixed(width_dip), core.size_fixed(height_dip)}
	} else {
		spec = {core.SIZE_GROW, core.size_fixed(height_dip)}
	}
	flags := core.Box_Flags{.Clip, .Clickable}
	if focusable {
		flags += {.Focusable}
	}
	box = core.push_box(cx, {
		label     = label,
		salt      = salt,
		size_spec = spec,
		// Clickable only so the kernel caches this box's rect (stateful boxes
		// are the ones whose previous rect is published); a chart with hover
		// tooltips later reuses the same hit target.
		flags     = flags,
	}, loc)
	if box == nil {
		return
	}
	if focusable && core.was_clicked(cx, box.id) > 0 {
		cx.win.focus_id = box.id
	}
	raw := core.box_prev_rect(cx, box.id)
	dpi := max(cx.dpi_scale, 0.01)
	rect = {raw[0] / dpi, raw[1] / dpi, raw[2] / dpi, raw[3] / dpi}
	ready = rect[2] > rect[0] + CHART_PAD_LEFT + CHART_PAD_RIGHT && rect[3] > rect[1] + CHART_PAD_TOP + CHART_PAD_BOTTOM
	return
}

// chart_caption_line_h is the Caption role's shaped line height in DIP. A
// caption's own line box is taller than font_caption; a slot of any smaller
// literal height clips the glyphs at 1.5x and 2x.
@(private)
chart_caption_line_h :: proc(cx: ^core.Context) -> f32 {
	dpi := max(cx.dpi_scale, 0.01)
	the := cx.theme
	font_px := the.metrics.font_caption * dpi
	style := odui_shape.Shape_Style {
		face     = {weight = the.metrics.font_weight_caption},
		size_dip = the.metrics.font_caption,
	}
	_, line_px := odui_shape.text_metrics_styled(cx.fs, style, font_px)
	return max(12, line_px / dpi + 1)
}

// chart_y_label floats a right-aligned caption at column x (absolute DIP).
@(private)
chart_y_label :: proc(cx: ^core.Context, rect: [4]f32, x, y: f32, text: string, salt: uintptr, loc := #caller_location) {
	// The caption box must be as wide as its text: a fixed width clipped the
	// first glyphs of captions like "-1000" at the axis.
	dpi := max(cx.dpi_scale, 0.01)
	the := cx.theme
	font_px := the.metrics.font_caption * dpi
	w := odui_shape.measure_text(cx.fs, text, 0, font_px, dpi) / dpi + 2
	w = min(max(w, 12), CHART_PAD_LEFT - 4)
	h := chart_caption_line_h(cx)
	if b := core.push_box(cx, {
		label        = "chart-y-label",
		salt         = salt,
		flags        = {.Floating, .Clip},
		size_spec    = {core.size_fixed(w), core.size_fixed(h)},
		align        = .Center,
		justify      = .End,
		float_anchor = .Parent_Top_Left,
		// Right-aligned, ending 6 DIP left of the tick, so the caption sits in
		// the axis gutter instead of inside the plot.
		float_offset = {x - rect[0] - w, y - rect[1] - h * 0.5},
	}, loc); b != nil {
		_ = core.label(cx, text, .Caption)
		core.pop_box(cx)
	}
}

// chart_x_label floats a centered caption in a slot of `w` DIP at column x.
@(private)
chart_x_label :: proc(cx: ^core.Context, rect: [4]f32, x, y, w: f32, text: string, salt: uintptr, loc := #caller_location) {
	// Keep the whole slot inside the chart box: a floating caption is not
	// clipped by the plot, so a tick at either end would otherwise spill past
	// the chart's edge and read half cut.
	span := max(0, (rect[2] - rect[0]) - w)
	fx := clamp(x - rect[0], 0, span)
	if b := core.push_box(cx, {
		label        = "chart-x-label",
		salt         = salt,
		flags        = {.Floating, .Clip},
		size_spec    = {core.size_fixed(w), core.size_fixed(chart_caption_line_h(cx))},
		align        = .Center,
		justify      = .Center,
		float_anchor = .Parent_Top_Left,
		float_offset = {fx, y - rect[1]},
	}, loc); b != nil {
		_ = core.label(cx, text, .Caption)
		core.pop_box(cx)
	}
}

// grid_line paints one horizontal grid line from `x0` to `x1` at y.
@(private)
chart_grid_line :: proc(cx: ^core.Context, origin: [2]f32, x0, x1, y: f32, color: [4]f32, loc := #caller_location) {
	_ = core.draw_line(cx, {x0 - origin[0], y - origin[1]}, {x1 - origin[0], y - origin[1]}, 1, color, loc)
}

@(private)
chart_mouse :: proc(cx: ^core.Context) -> [2]f32 {
	dpi := max(cx.dpi_scale, 0.01)
	return {cx.input.mouse_pos[0] / dpi, cx.input.mouse_pos[1] / dpi}
}

// CHART_ANIM_DURATION_S is a usable default transition length. Charts never
// advance a clock themselves: the caller owns the time and passes it in
// `anim_time_s`, then keeps requesting frames until `anim_progress` reaches 1.
CHART_ANIM_DURATION_S :: f32(0.35)

// chart_anim_progress maps the caller's elapsed time onto an eased 0..1 reveal.
// A zero or negative duration means "no animation": the progress is 1, so the
// zero-value options keep the chart's instant, fully drawn behaviour.
@(private)
chart_anim_progress :: proc(anim_time_s, anim_duration_s: f32) -> f32 {
	if !(anim_duration_s > 0) {
		return 1
	}
	t := clamp(anim_time_s / anim_duration_s, 0, 1)
	u := 1 - t
	return 1 - u * u * u // ease-out cubic
}

// ---------------------------------------------------------------- ticks
//
// The axis scheme is d3's (via third-party/mygo ui/chart/scale.go): steps of
// 1, 2 or 5 times a power of ten, the closest to span/count, aligned to
// multiples of the step. mygo's charts use it for their domain (Nice) and their
// captions (Ticks), so odui matches both the gridline count and the numbers.

TICK_MAX :: 32

chart_tick_spec :: proc(lo, hi, count: f64) -> (i1, i2, inc: f64) {
	step := (hi - lo) / max(0, count)
	if step <= 0 {
		return 0, 0, 0
	}
	power := math.floor(math.log10(step))
	e := step / math.pow(10, power)
	factor: f64 = 1
	switch {
	case e >= 7.0710678118654755:
		factor = 10
	case e >= 3.1622776601683795:
		factor = 5
	case e >= 1.4142135623730951:
		factor = 2
	}
	if power < 0 {
		inc = math.pow(10, -power) / factor
		i1 = math.round(lo * inc)
		i2 = math.round(hi * inc)
		if i1 / inc < lo {
			i1 += 1
		}
		if i2 / inc > hi {
			i2 -= 1
		}
		inc = -inc
	} else {
		inc = math.pow(10, power) * factor
		i1 = math.round(lo / inc)
		i2 = math.round(hi / inc)
		if i1 * inc < lo {
			i1 += 1
		}
		if i2 * inc > hi {
			i2 -= 1
		}
	}
	if i2 < i1 && 0.5 <= count && count < 2 {
		return chart_tick_spec(lo, hi, count * 2)
	}
	return
}

// chart_ticks fills `out` with the d3 tick values inside [lo, hi] and returns
// their count.
chart_ticks :: proc(lo, hi: f64, count: int, out: []f64) -> int {
	if count <= 0 || hi == lo || len(out) == 0 {
		return 0
	}
	l, h := lo, hi
	if h < l {
		l, h = h, l
	}
	i1, i2, inc := chart_tick_spec(l, h, f64(count))
	if !(i2 >= i1) || inc == 0 {
		return 0
	}
	n := int(i2 - i1) + 1
	n = min(n, len(out))
	for i in 0 ..< n {
		if inc < 0 {
			out[i] = (i1 + f64(i)) / -inc
		} else {
			out[i] = (i1 + f64(i)) * inc
		}
	}
	return n
}

// chart_nice extends [lo, hi] to round tick values, as d3's nice.
chart_nice :: #force_inline proc(lo, hi: f64, count: int) -> (f64, f64) {
	if hi <= lo {
		return lo, hi
	}
	l, h := lo, hi
	for _ in 0 ..< 10 {
		i1, i2, inc := chart_tick_spec(l, h, f64(count))
		if inc == 0 || (i1 == 0 && i2 == 0) {
			break
		}
		nl, nh := l, h
		if inc > 0 {
			nl = math.floor(l / inc) * inc
			nh = math.ceil(h / inc) * inc
		} else {
			nl = math.ceil(l * inc) / inc
			nh = math.floor(h * inc) / inc
		}
		if nl == l && nh == h {
			break
		}
		l, h = nl, nh
	}
	return l, h
}

// chart_tick_decimals is the number of digits a tick step needs.
chart_tick_decimals :: proc(step: f64) -> int {
	if step <= 0 || step >= 1 {
		return 0
	}
	d := max(0, int(-math.floor(math.log10(step) + 1e-9)))
	if step * math.pow(10, f64(d)) != math.round(step * math.pow(10, f64(d))) {
		d += 1
	}
	return d
}

// chart_time_caption formats a wall-clock tick the way d3's multi-scale time
// format does: the finest unit the stamp is not round in. A stamp mid-minute
// reads ":15"; a minute boundary reads "09:41". Labels that are not HH:MM:SS
// are returned unchanged.
@(private)
chart_time_caption :: proc(label: string) -> string {
	if len(label) != 8 || label[2] != ':' || label[5] != ':' {
		return label
	}
	num := proc(a, b: u8) -> (int, bool) {
		return int(a - '0') * 10 + int(b - '0'), a >= '0' && a <= '9' && b >= '0' && b <= '9'
	}
	h, ok0 := num(label[0], label[1])
	m, ok1 := num(label[3], label[4])
	s, ok2 := num(label[6], label[7])
	if !ok0 || !ok1 || !ok2 || h > 23 || m > 59 || s > 59 {
		return label
	}
	switch {
	case s != 0:
		return fmt.tprintf(":%02d", s)
	case m != 0:
		return fmt.tprintf("%02d:%02d", h, m)
	case h != 0:
		return fmt.tprintf("%02d:00", h)
	}
	return label
}

// ---------------------------------------------------------------- bar chart

// Bar_Item is one bar: a caption under the bar and its value.
Bar_Item :: struct {
	label: string,
	value: f32,
}

// Bar_Options configures bar_chart.
Bar_Options :: struct {
	width_dip:    f32, // 0 = fill the parent
	height_dip:   f32, // 0 = 180
	gap_dip:      f32, // between bars, 0 = 8
	radius:       f32, // bar corner radius, 0 = 3
	grid_lines:   int, // horizontal grid lines, 0 = 4
	value_labels: bool, // value above each bar
	decimals:     int, // digits in the y captions and value labels
	// y_label_prefix / y_label_suffix wrap every y caption ("$", "k").
	y_label_prefix: string,
	y_label_suffix: string,
	max_value:    f32, // 0 = a round number above the data
	color:        [4]f32, // zero = the theme's primary
	hover:        bool, // report the bar under the pointer in the result
	tooltip:      bool, // paint the hover card for that bar (implies hover)
	focusable:    bool, // allow keyboard focus and Left/Right/Home/End/Escape selection
	selected_index: int, // item index + 1; 0 (the zero value) draws no halo
	anim_time_s:   f32, // caller-owned elapsed time of the growth transition
	anim_duration_s: f32, // growth length in seconds; 0 = no animation
	salt:         uintptr,
}

// Bar_Chart reports the painted area.
Bar_Chart :: struct {
	plot:      [4]f32, // the chart box's rect (zero on the first frame)
	max_value: f32,
	bars:      int, // bars painted this frame
	hover:     Hit_Result, // the bar under the pointer (see interact.odin)
	clicked_index: int, // a click on the chart reported this bar, -1 otherwise
	key_index: int, // 0-based keyboard selection index (-1 when none)
	key_changed: bool, // true on the frame keyboard input changed selection
	selected_rect: [4]f32, // the halo of item selected_index - 1; zero when none
	anim_progress: f32, // eased 0..1 growth this frame; 1 when not animating
}

// bar_chart draws a vertical bar chart with a value axis.
bar_chart :: proc(cx: ^core.Context, items: []Bar_Item, opts: Bar_Options = {}, loc := #caller_location) -> (res: Bar_Chart) {
	res.anim_progress = chart_anim_progress(opts.anim_time_s, opts.anim_duration_s)
	res.clicked_index = -1
	res.hover.index = -1
	res.key_index = -1
	if len(items) == 0 {
		return
	}
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	gap := opts.gap_dip > 0 ? opts.gap_dip : 8
	radius := opts.radius > 0 ? opts.radius : 3
	color := opts.color
	if color.a <= 0 {
		color = the.colors.primary
	}
	anim := res.anim_progress
	peak: f32
	for item in items {
		peak = max(peak, item.value)
	}
	// mygo: NewLinear(0, peak).Nice(grid ticks) then Ticks on the domain.
	plots := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)
	max_v := opts.max_value
	if max_v <= 0 {
		_, nice_hi := chart_nice(0, f64(peak), plots)
		max_v = f32(nice_hi)
		if max_v <= peak {
			max_v = chart_nice_max(peak)
		}
	}
	res.max_value = max_v

	box, rect, ready := chart_begin(cx, "bar-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		grid_color := the.colors.border
		tick_vals: [TICK_MAX]f64
		nt := chart_ticks(0, f64(max_v), plots, tick_vals[:])
		if nt == 0 {
			tick_vals[0] = 0
			tick_vals[1] = f64(max_v)
			nt = 2
		}
		for i in 0 ..< nt {
			frac := max_v > 0 ? f32(tick_vals[i]) / max_v : 0
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
			// mygo's "$…k" axis omits the unit suffix on zero: "$0", not "$0k".
			caption: string
			if tick_vals[i] == 0 {
				caption = fmt.tprintf("%s%.*f", opts.y_label_prefix, opts.decimals, f32(tick_vals[i]))
			} else {
				caption = fmt.tprintf("%s%.*f%s", opts.y_label_prefix, opts.decimals, f32(tick_vals[i]), opts.y_label_suffix)
			}
			chart_y_label(cx, rect, x0 - 6, yy, caption, uintptr(i), loc)
		}
		slot := (x1 - x0) / f32(len(items))
		bar_w := max(1, slot - gap)
		for item, i in items {
			bx := x0 + slot * f32(i) + gap * 0.5
			h := max_v > 0 ? clamp(item.value / max_v, 0, 1) * (y1 - y0) * anim : 0
			if h > 0 {
				_ = core.draw_rect(cx, {bx - rect[0], y1 - h - rect[1], bx + bar_w - rect[0], y1 - rect[1]}, color, radius, loc)
				res.bars += 1
			}
			if opts.value_labels && h > 0 {
				chart_x_label(cx, rect, bx, y1 - h - 15, bar_w, fmt.tprintf("%.*f", opts.decimals, item.value), uintptr(i) + 100, loc)
			}
			if item.label != "" {
				chart_x_label(cx, rect, x0 + slot * f32(i), y1 + 6, slot, item.label, uintptr(i), loc)
			}
		}
		// Interaction: keyboard selection, hit test the pointer, report the click, paint the halo.
		cur_sel := opts.selected_index > 0 && opts.selected_index <= len(items) ? opts.selected_index - 1 : -1
		key_res := chart_keyboard_select(cx, box.id, len(items), cur_sel)
		res.key_index = key_res.index
		res.key_changed = key_res.changed
		active_sel := key_res.changed ? key_res.index : cur_sel
		if active_sel >= 0 && active_sel < len(items) {
			sr := chart_band_rect(rect, len(items), active_sel)
			chart_hover_rect(cx, {sr[0] + gap * 0.5 - rect[0], y0 - rect[1], sr[2] - gap * 0.5 - rect[0], y1 - rect[1]}, color, loc)
			res.selected_rect = {sr[0] + gap * 0.5, y0, sr[2] - gap * 0.5, y1}
		}
		if opts.hover || opts.tooltip {
			res.hover = chart_hit_band(rect, len(items), chart_mouse(cx))
		}
		if opts.tooltip && (res.hover.ok || (cx.win.focus_id == box.id && active_sel >= 0)) {
			tip_idx := res.hover.ok ? res.hover.index : active_sel
			tip_at := chart_mouse(cx)
			if !res.hover.ok {
				sr := chart_band_rect(rect, len(items), tip_idx)
				tip_at = {(sr[0] + sr[2]) * 0.5, y0 + (y1 - y0) * 0.25}
			}
			item := items[tip_idx]
			lines := []string{fmt.tprintf("%.*f", opts.decimals, item.value)}
			chart_tooltip(cx, rect, tip_at, item.label, lines, opts.salt + 900, loc)
		}
		if core.was_clicked(cx, box.id) > 0 {
			h := chart_hit_band(rect, len(items), chart_mouse(cx))
			if h.ok {
				res.clicked_index = h.index
			}
		}
		a11y_val := ""
		if active_sel >= 0 && active_sel < len(items) {
			item := items[active_sel]
			a11y_val = item.label != "" ? fmt.tprintf("%s: %.*f", item.label, opts.decimals, item.value) : fmt.tprintf("%.*f", opts.decimals, item.value)
		}
		chart_a11y_update(cx, box.id, "Bar chart", a11y_val, key_res.changed)
	}
	core.pop_box(cx)
	return
}

// ---------------------------------------------------------------- line chart

// Line_Curve selects how line_chart connects adjacent samples.
Line_Curve :: enum u8 {
	Linear,
	Smooth,
	Step_After,
	Step_Before,
	Step,
}

// Line_Series is one polyline: its values share the x positions.
Line_Series :: struct {
	label:  string,
	values: []f32,
}

// Line_Y_Scale is how a line chart maps values onto its vertical axis.
Line_Y_Scale :: enum u8 {
	Linear = 0,
	Log,    // base 10; values and y_min must be positive
	SymLog, // symmetric log around zero, sym_log_c wide at the linear region
}

// Line_Options configures line_chart.
Line_Options :: struct {
	width_dip:  f32, // 0 = fill the parent
	height_dip: f32, // 0 = 180
	grid_lines: int, // 0 = 4
	y_min:      f32, // 0 = the data minimum (padded)
	y_max:      f32, // 0 = the data maximum (padded)
	// x_values is an optional data-space x per source sample (seconds for a
	// live time scale); empty keeps the samples evenly spaced by their index.
	// The chart maps the caller's unit onto the plot, so uneven wall-clock
	// gaps survive. A shorter slice falls back to the sample index.
	x_values:   []f32,
	x_min:      f32, // 0 together with x_max = take the range from x_values/index
	x_max:      f32,
	x_labels:   []string, // one per source sample; drawn when long enough
	x_ticks:    int, // > 0 = at most this many evenly spaced captions (time ticks)
	decimals:   int, // digits in the y captions
	y_label_suffix: string, // appended to every y caption ("%", " L")
	// y_scale maps values onto the vertical axis; the domain stays y_min..y_max
	// in data space. SymLog reads sym_log_c as its linear-region constant.
	y_scale:    Line_Y_Scale,
	sym_log_c:  f32,
	// y_tick_values are the grid lines and captions, in data space; empty keeps
	// the linear tick generator. y_tick_labels, when long enough, replaces the
	// decimals+suffix caption of each tick.
	y_tick_values: []f32,
	y_tick_labels: []string,
	// smooth strokes a monotone curve through the samples as ONE polyline
	// instead of straight segments; fill > 0 paints the area under it with that
	// alpha. Both spend a single floating slot per series.
	smooth:     bool,
	curve:      Line_Curve, // overrides smooth when non-.Linear; .Linear + smooth -> .Smooth
	fill:       f32,
	dots:       bool, // a marker per point (at most 12 points, budget permitting)
	dot_radius: f32, // 0 = 2.5 DIP
	max_points: int, // points per series after striding, 0 = 24 (or 128 for minmax_downsample)
	minmax_downsample: bool, // bucket-based (min, max) downsampling preserving spikes
	colors:     [][4]f32, // per series; missing entries fall back to the theme
	hover:      bool, // report the sample nearest the pointer in the result
	tooltip:    bool, // paint the hover card for that sample (implies hover)
	crosshair:  bool, // draw a vertical crosshair line at hovered or selected sample
	focusable:  bool, // allow keyboard focus and Left/Right/Home/End/Escape selection
	selected_index: int, // sample index + 1; 0 (the zero value) draws no halo
	salt:       uintptr,
}

// Line_Chart reports the painted area and the sample under the pointer.
Line_Chart :: struct {
	plot:         [4]f32,
	min_value:    f32,
	max_value:    f32,
	series:       int,
	points_total: int,
	hover:        Hit_Result, // sample nearest the pointer, by source index
	clicked_index: int, // a click on the plot reported this sample, -1 otherwise
	key_index:    int, // 0-based keyboard selection index (-1 when none)
	key_changed:  bool, // true on the frame keyboard input changed selection
	selected_rect: [4]f32, // the halo of sample selected_index - 1; zero when none
}

// LINE_MAX_POINTS is the per-series point buffer a chart keeps on the stack.
LINE_MAX_POINTS :: 256
// LINE_MAX_DENSE is the buffer a smooth curve samples into: one point per two
// physical px of plot width fits any window the gallery uses.
LINE_MAX_DENSE :: 512

// chart_monotone samples a monotone cubic Hermite curve (Fritsch-Carlson
// tangents) through `pts` into `out`, about `step_px` apart in x. It returns
// how many points were written: the caller strokes the result as one polyline
// and fills it with one band, which is what mygo's CurveMonotone does.
chart_monotone :: proc(pts: [] [2]f32, out: [] [2]f32, step_px: f32) -> int {
	n := len(pts)
	if n == 0 || len(out) == 0 {
		return 0
	}
	if n == 1 {
		out[0] = pts[0]
		return 1
	}
	m: [LINE_MAX_POINTS]f32
	t: [LINE_MAX_POINTS]f32
	dx: [LINE_MAX_POINTS]f32
	for i in 0 ..< n - 1 {
		d := max(pts[i + 1][0] - pts[i][0], 0.0001)
		dx[i] = d
		m[i] = (pts[i + 1][1] - pts[i][1]) / d
	}
	t[0] = m[0]
	t[n - 1] = m[n - 2]
	for i in 1 ..< n - 1 {
		if m[i - 1] * m[i] <= 0 {
			t[i] = 0
		} else {
			a := (m[i - 1] + m[i]) * 0.5
			lim := 3 * min(abs(m[i - 1]), abs(m[i]))
			t[i] = clamp(a, -lim, lim)
		}
	}
	step := max(step_px, 0.5)
	written := 0
	out[written] = pts[0]
	written += 1
	for i in 0 ..< n - 1 {
		x0 := pts[i][0]
		x1 := pts[i + 1][0]
		span := x1 - x0
		if span <= 0 {
			continue
		}
		cnt := max(1, int(span / step))
		for k in 1 ..= cnt {
			u := f32(k) / f32(cnt)
			x := x0 + span * u
			u2 := u * u
			u3 := u2 * u
			h00 := 2 * u3 - 3 * u2 + 1
			h10 := u3 - 2 * u2 + u
			h01 := -2 * u3 + 3 * u2
			h11 := u3 - u2
			y := h00 * pts[i][1] + h10 * t[i] * span + h01 * pts[i + 1][1] + h11 * t[i + 1] * span
			if written >= len(out) {
				return written
			}
			out[written] = {x, y}
			written += 1
		}
	}
	return written
}

// line_x_data is one sample's data-space x: the caller's value when supplied,
// its index otherwise. A slice shorter than the series keeps index positions
// past its end instead of reading out of bounds.
@(private)
line_x_data :: proc(index: int, xs: []f32) -> f32 {
	if len(xs) > 0 {
		return xs[min(index, len(xs) - 1)]
	}
	return f32(index)
}

@(private)
line_x_at :: proc(index, count: int, xs: []f32, x_lo, x_hi, x0, x1: f32) -> f32 {
	span := x_hi - x_lo
	if !(span > 0) || count <= 1 {
		return x0
	}
	frac := clamp((line_x_data(index, xs) - x_lo) / span, 0, 1)
	return x0 + frac * (x1 - x0)
}

// line_y_norm maps a data value onto the vertical axis, 0 at the bottom and 1
// at the top: linear by default, logarithmic or symmetric-log by opts.
@(private)
line_y_norm :: proc(opts: Line_Options, v, lo, hi: f32) -> f32 {
	switch opts.y_scale {
	case .Log:
		llo, lhi := chart_log10(lo), chart_log10(hi)
		if !(lhi > llo) {
			return 0
		}
		return clamp((chart_log10(v) - llo) / (lhi - llo), 0, 1)
	case .SymLog:
		c := opts.sym_log_c > 0 ? opts.sym_log_c : 1
		peak := max(abs(lo), abs(hi))
		if !(peak > 0) {
			return 0.5
		}
		scale := f32(math.log1p(f64(peak / c)))
		if !(scale > 0) {
			return 0.5
		}
		return clamp(0.5 + 0.5*math.sign(v)*f32(math.log1p(f64(abs(v)) / f64(c)))/scale, 0, 1)
	case .Linear:
	}
	return clamp((v - lo) / max(hi - lo, 0.0001), 0, 1)
}

// line_x_range takes explicit bounds when the caller supplied both, else the
// spread of the x values (or the sample indices).
@(private)
line_x_range :: proc(count: int, xs: []f32, x_min, x_max: f32) -> (lo, hi: f32) {
	lo, hi = x_min, x_max
	if hi > lo {
		return
	}
	if len(xs) > 0 {
		lo = line_x_data(0, xs)
		hi = lo
		for i in 1 ..< count {
			v := line_x_data(i, xs)
			lo = min(lo, v)
			hi = max(hi, v)
		}
	} else {
		lo, hi = 0, count > 1 ? f32(count - 1) : 1
	}
	if hi <= lo {
		hi = lo + 1
	}
	return
}

// line_nearest_sample maps the pointer to the source sample closest along x.
// A pointer outside the plot hits nothing, which matches the bar and area
// charts' hover model.
@(private)
line_nearest_sample :: proc(
	mouse: [2]f32,
	count: int,
	xs: []f32,
	x_lo, x_hi, x0, x1, y0, y1: f32,
) -> int {
	if count <= 0 || mouse[0] < x0 || mouse[0] > x1 || mouse[1] < y0 || mouse[1] > y1 {
		return -1
	}
	best := 0
	best_d := abs(mouse[0] - line_x_at(0, count, xs, x_lo, x_hi, x0, x1))
	for i in 1 ..< count {
		d := abs(mouse[0] - line_x_at(i, count, xs, x_lo, x_hi, x0, x1))
		if d < best_d {
			best_d = d
			best = i
		}
	}
	return best
}

// line_chart draws one or more polylines over shared x positions.
line_chart :: proc(cx: ^core.Context, series: []Line_Series, opts: Line_Options = {}, loc := #caller_location) -> (res: Line_Chart) {
	res.hover.index = -1
	res.clicked_index = -1
	res.key_index = -1
	if len(series) == 0 {
		return
	}
	effective_curve := opts.curve
	if effective_curve == .Linear && opts.smooth {
		effective_curve = .Smooth
	}
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	lo, hi := opts.y_min, opts.y_max
	points := 0
	for s in series {
		points = max(points, len(s.values))
	}
	if points == 0 {
		return
	}
	if hi <= lo {
		seeded := false
		for s in series {
			for v in s.values {
				if math.is_nan(v) {
					continue
				}
				if !seeded {
					lo, hi = v, v
					seeded = true
				} else {
					lo = min(lo, v)
					hi = max(hi, v)
				}
			}
		}
		if !seeded {
			lo, hi = 0, 1
		}
		if hi == lo {
			hi = lo + 1
		}
		pad := (hi - lo) * 0.1
		lo -= pad
		hi += pad
	}
	res.min_value = lo
	res.max_value = hi
	res.points_total = points
	x_lo, x_hi := line_x_range(points, opts.x_values, opts.x_min, opts.x_max)

	box, rect, ready := chart_begin(cx, "line-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		grids := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)
		grid_color := the.colors.border
		tick_vals: [TICK_MAX]f64
		nt := 0
		if len(opts.y_tick_values) > 0 {
			nt = min(len(opts.y_tick_values), TICK_MAX)
			for i in 0 ..< nt {
				tick_vals[i] = f64(opts.y_tick_values[i])
			}
		} else {
			nt = chart_ticks(f64(lo), f64(hi), grids, tick_vals[:])
			if nt == 0 {
				tick_vals[0] = f64(lo)
				tick_vals[1] = f64(hi)
				nt = 2
			}
		}
		for i in 0 ..< nt {
			frac := line_y_norm(opts, f32(tick_vals[i]), lo, hi)
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
			caption := i < len(opts.y_tick_labels) ? opts.y_tick_labels[i] : fmt.tprintf("%.*f%s", opts.decimals, f32(tick_vals[i]), opts.y_label_suffix)
			chart_y_label(cx, rect, x0 - 6, yy, caption, uintptr(i), loc)
		}
		cur_sel := opts.selected_index > 0 && opts.selected_index <= points ? opts.selected_index - 1 : -1
		key_res := chart_keyboard_select(cx, box.id, points, cur_sel)
		res.key_index = key_res.index
		res.key_changed = key_res.changed
		sel := key_res.changed ? key_res.index : cur_sel
		sel_x := sel >= 0 ? line_x_at(sel, points, opts.x_values, x_lo, x_hi, x0, x1) : 0
		if sel >= 0 {
			// Half a sample slot, clamped so a dense line still shows a band.
			half := clamp((x1 - x0) / f32(max(points - 1, 1)) * 0.5, 4, 10)
			sr := [4]f32{sel_x - half, y0, sel_x + half, y1}
			chart_hover_rect(cx, {sr[0] - rect[0], sr[1] - rect[1], sr[2] - rect[0], sr[3] - rect[1]}, the.colors.primary, loc)
			res.selected_rect = sr
		}
		fallback := [3][4]f32{the.colors.primary, the.colors.danger, the.colors.success}
		for s, si in series {
			color := fallback[si % len(fallback)]
			if si < len(opts.colors) && opts.colors[si].a > 0 {
				color = opts.colors[si]
			}
			pts: [LINE_MAX_POINTS][2]f32
			valid: [LINE_MAX_POINTS]bool
			src := len(s.values)
			n := 0
			if opts.minmax_downsample {
				cap := opts.max_points > 0 ? min(opts.max_points, LINE_MAX_POINTS) : 128
				if src <= cap {
					n = src
					for i in 0 ..< n {
						v := s.values[i]
						px := line_x_at(i, points, opts.x_values, x_lo, x_hi, x0, x1)
						if math.is_nan(v) {
							pts[i] = {px, y1}
							valid[i] = false
						} else {
							frac := line_y_norm(opts, v, lo, hi)
							pts[i] = {px, y1 - frac * (y1 - y0)}
							valid[i] = true
						}
					}
				} else {
					buckets := max(1, cap / 2)
					for b in 0 ..< buckets {
						b_start := b * src / buckets
						b_end := (b + 1) * src / buckets
						min_idx := -1
						max_idx := -1
						for idx in b_start ..< b_end {
							v := s.values[idx]
							if math.is_nan(v) {
								continue
							}
							if min_idx < 0 || v < s.values[min_idx] {
								min_idx = idx
							}
							if max_idx < 0 || v > s.values[max_idx] {
								max_idx = idx
							}
						}
						if min_idx < 0 {
							if n < LINE_MAX_POINTS {
								pts[n] = {line_x_at(b_start, points, opts.x_values, x_lo, x_hi, x0, x1), y1}
								valid[n] = false
								n += 1
							}
						} else {
							first_idx := min(min_idx, max_idx)
							second_idx := max(min_idx, max_idx)
							v1 := s.values[first_idx]
							pts[n] = {line_x_at(first_idx, points, opts.x_values, x_lo, x_hi, x0, x1), y1 - line_y_norm(opts, v1, lo, hi) * (y1 - y0)}
							valid[n] = true
							n += 1
							if second_idx != first_idx && n < LINE_MAX_POINTS {
								v2 := s.values[second_idx]
								pts[n] = {line_x_at(second_idx, points, opts.x_values, x_lo, x_hi, x0, x1), y1 - line_y_norm(opts, v2, lo, hi) * (y1 - y0)}
								valid[n] = true
								n += 1
							}
						}
					}
				}
			} else {
				max_pts := opts.max_points > 0 ? min(opts.max_points, LINE_MAX_POINTS) : 24
				n = min(src, max_pts)
				// Stride long series so the shape survives while the segment count
				// stays inside the slot budget.
				step := src > 0 && n > 0 ? f32(src - 1) / f32(max(n - 1, 1)) : 0
				for i in 0 ..< n {
					idx := min(int(f32(i) * step), src - 1)
					v := s.values[idx]
					px := line_x_at(idx, points, opts.x_values, x_lo, x_hi, x0, x1)
					if math.is_nan(v) {
						pts[i] = {px, y1}
						valid[i] = false
					} else {
						frac := line_y_norm(opts, v, lo, hi)
						pts[i] = {px, y1 - frac * (y1 - y0)}
						valid[i] = true
					}
				}
			}
			valid_n := 0
			for i in 0 ..< n {
				if valid[i] {
					valid_n += 1
				}
			}
			// The grid above already spent grids+1 slots; segments and dots share
			// what is left of the budget.
			avail := max(0, LINE_SLOT_BUDGET - (grids + 1))
			dots := opts.dots && n <= 12 && valid_n < avail
			draw_slots := dots ? avail - valid_n : avail
			drew_series := false
			span_start := 0
			for span_start < n {
				for span_start < n && !valid[span_start] {
					span_start += 1
				}
				span_end := span_start
				for span_end < n && valid[span_end] {
					span_end += 1
				}
				sn := span_end - span_start
				if sn >= 2 && draw_slots > 0 {
					switch effective_curve {
					case .Smooth:
						dense: [LINE_MAX_DENSE][2]f32
						dn := chart_monotone(pts[span_start:span_end], dense[:], 2)
						if dn >= 2 {
							if opts.fill > 0 && draw_slots > 1 {
								lo_band: [LINE_MAX_DENSE][2]f32
								hi_band: [LINE_MAX_DENSE][2]f32
								for i in 0 ..< dn {
									lo_band[i] = {dense[i][0] - rect[0], y1 - rect[1]}
									hi_band[i] = {dense[i][0] - rect[0], dense[i][1] - rect[1]}
								}
								fill_color := color
								fill_color[3] = color[3] * opts.fill
								_ = core.draw_band(cx, hi_band[:dn], lo_band[:dn], fill_color, loc)
								draw_slots -= 1
							}
							if draw_slots > 0 {
								stroke: [LINE_MAX_DENSE][2]f32
								for i in 0 ..< dn {
									stroke[i] = {dense[i][0] - rect[0], dense[i][1] - rect[1]}
								}
								_ = core.draw_polyline(cx, stroke[:dn], 2, color, false, loc)
								draw_slots -= 1
								drew_series = true
							}
						}
					case .Step_After, .Step_Before, .Step:
						step_pts: [LINE_MAX_POINTS * 3][2]f32
						step_n := 0
						step_pts[0] = {pts[span_start][0] - rect[0], pts[span_start][1] - rect[1]}
						step_n = 1
						for k in span_start ..< span_end - 1 {
							p0 := [2]f32{pts[k][0] - rect[0], pts[k][1] - rect[1]}
							p1 := [2]f32{pts[k + 1][0] - rect[0], pts[k + 1][1] - rect[1]}
							switch effective_curve {
							case .Step_After:
								if step_n + 2 <= len(step_pts) {
									step_pts[step_n] = {p1[0], p0[1]}
									step_pts[step_n + 1] = p1
									step_n += 2
								}
							case .Step_Before:
								if step_n + 2 <= len(step_pts) {
									step_pts[step_n] = {p0[0], p1[1]}
									step_pts[step_n + 1] = p1
									step_n += 2
								}
							case .Step:
								if step_n + 3 <= len(step_pts) {
									mx := (p0[0] + p1[0]) * 0.5
									step_pts[step_n] = {mx, p0[1]}
									step_pts[step_n + 1] = {mx, p1[1]}
									step_pts[step_n + 2] = p1
									step_n += 3
								}
							case .Linear, .Smooth:
							}
						}
						if step_n >= 2 {
							if opts.fill > 0 && draw_slots > 1 {
								lo_band: [LINE_MAX_POINTS * 3][2]f32
								for i in 0 ..< step_n {
									lo_band[i] = {step_pts[i][0], y1 - rect[1]}
								}
								fill_color := color
								fill_color[3] = color[3] * opts.fill
								_ = core.draw_band(cx, step_pts[:step_n], lo_band[:step_n], fill_color, loc)
								draw_slots -= 1
							}
							if draw_slots > 0 {
								_ = core.draw_polyline(cx, step_pts[:step_n], 2, color, false, loc)
								draw_slots -= 1
								drew_series = true
							}
						}
					case .Linear:
						for k in span_start ..< span_end - 1 {
							if draw_slots <= 0 {
								break
							}
							_ = core.draw_line(cx, {pts[k][0] - rect[0], pts[k][1] - rect[1]}, {pts[k + 1][0] - rect[0], pts[k + 1][1] - rect[1]}, 2, color, loc)
							draw_slots -= 1
							drew_series = true
						}
					}
				}
				span_start = span_end
			}
			if drew_series {
				res.series += 1
			}
			if dots {
				dot_r := opts.dot_radius > 0 ? opts.dot_radius : 2.5
				for i in 0 ..< n {
					if !valid[i] {
						continue
					}
					_ = core.draw_circle(cx, {pts[i][0] - rect[0], pts[i][1] - rect[1]}, dot_r, color, loc)
				}
			}
			// The selection is a sample index shared by every series: mark each
			// series' value there while the slot budget can afford the ring.
			if sel >= 0 && sel < src && !math.is_nan(s.values[sel]) && draw_slots > 0 {
				v := s.values[sel]
				py := y1 - line_y_norm(opts, v, lo, hi) * (y1 - y0)
				_ = core.draw_circle(cx, {sel_x - rect[0], py - rect[1]}, 3.5, color, loc)
			}
			// Series captions sit at the right end of the polyline's row.
			if s.label != "" {
				chart_x_label(cx, rect, x1 - 70, y0 + f32(si) * 15, 70, s.label, uintptr(si) + 200, loc)
			}
		}
		if len(opts.x_labels) > 0 {
			if opts.x_ticks > 0 {
				// Round-boundary ticks: when the captions read HH:MM:SS, the
				// chosen samples are the ones whose seconds divide the tick
				// interval (mygo's time scale ticks on :15/:30/:45/:00), not
				// merely evenly spaced indices.
				ticks := min(opts.x_ticks, points)
				w := min((x1 - x0) / f32(max(ticks, 1)), 90)
				chosen: [32]int
				count := 0
				if ticks > 1 {
					sec_of := proc(label: string) -> (int, bool) {
						if len(label) != 8 || label[2] != ':' || label[5] != ':' {
							return 0, false
						}
						h := int(label[0] - '0') * 10 + int(label[1] - '0')
						m := int(label[3] - '0') * 10 + int(label[4] - '0')
						sec := int(label[6] - '0') * 10 + int(label[7] - '0')
						return h * 3600 + m * 60 + sec, true
					}
					first, ok1 := sec_of(opts.x_labels[0])
					last, ok2 := sec_of(opts.x_labels[points - 1])
					if ok1 && ok2 && last > first {
						// A wall-clock step: 1/2/5/10/15/30/60 s..., the largest
						// that still yields `ticks` captions (mygo's time scale
						// lands on :15/:30/:45/:00 for a one-minute window).
						raw := (last - first) / max(ticks - 1, 1)
						candidates := [12]int{1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600}
						step := 1
						for c in candidates {
							if c <= raw {
								step = c
							}
						}
						want := first + ((step - first % step) % step)
						if want <= first {
							want += step
						}
						for want <= last && count < len(chosen) {
							idx := (want - first) / max(1, (last - first) / max(points - 1, 1))
							idx = clamp(idx, 0, points - 1)
							// Nudge to the sample that actually carries this stamp.
							for k in 0 ..< points {
								if s2, ok3 := sec_of(opts.x_labels[k]); ok3 && s2 == want {
									idx = k
									break
								}
							}
							chosen[count] = idx
							count += 1
							want += step
						}
					}
				}
				if count == 0 {
					for ti in 0 ..< ticks {
						chosen[count] = ticks > 1 ? ti * (points - 1) / (ticks - 1) : 0
						count += 1
					}
				}
				for ti in 0 ..< count {
					idx := chosen[ti]
					if idx >= len(opts.x_labels) || opts.x_labels[idx] == "" {
						continue
					}
					x := line_x_at(idx, points, opts.x_values, x_lo, x_hi, x0, x1)
					// The caption centers on its tick (as mygo's axis slots
					// do); only the left edge is held inside the chart, so a
					// tick at the right end still reads "09:41" instead of
					// sliding left over its neighbour.
					lx := max(rect[0] + 2, x - w * 0.5)
					chart_x_label(cx, rect, lx, y1 + 4, w, chart_time_caption(opts.x_labels[idx]), uintptr(idx) + 300, loc)
				}
			} else {
				for label, i in opts.x_labels {
					if i >= points {
						break
					}
					chart_x_label(cx, rect, line_x_at(i, points, opts.x_values, x_lo, x_hi, x0, x1) - 24, y1 + 4, 48, label, uintptr(i), loc)
				}
			}
		}
		mouse := chart_mouse(cx)
		if opts.hover || opts.tooltip {
			if best := line_nearest_sample(mouse, points, opts.x_values, x_lo, x_hi, x0, x1, y0, y1); best >= 0 {
				res.hover = {index = best, kind = .Point, ok = true}
			}
		}
		ch_idx := res.hover.ok ? res.hover.index : sel
		if opts.crosshair && ch_idx >= 0 {
			ch_x := line_x_at(ch_idx, points, opts.x_values, x_lo, x_hi, x0, x1)
			_ = core.draw_line(cx, {ch_x - rect[0], y0 - rect[1]}, {ch_x - rect[0], y1 - rect[1]}, 1, the.colors.border, loc)
		}
		if opts.tooltip && (res.hover.ok || (cx.win.focus_id == box.id && sel >= 0)) {
			li := res.hover.ok ? res.hover.index : sel
			tip_at := res.hover.ok ? mouse : [2]f32{line_x_at(li, points, opts.x_values, x_lo, x_hi, x0, x1), y0 + (y1 - y0) * 0.25}
			title := opts.x_labels != nil && li < len(opts.x_labels) && opts.x_labels[li] != "" ? opts.x_labels[li] : fmt.tprintf("#%d", li)
			lines: [4]string
			count := 0
			for s in series {
				if count >= 4 || len(s.values) == 0 {
					continue
				}
				v := s.values[min(li, len(s.values) - 1)]
				if math.is_nan(v) {
					lines[count] = s.label != "" ? fmt.tprintf("%s: --", s.label) : "--"
				} else {
					lines[count] = s.label != "" ? fmt.tprintf("%s: %.*f", s.label, opts.decimals, v) : fmt.tprintf("%.*f", opts.decimals, v)
				}
				count += 1
			}
			chart_tooltip(cx, rect, tip_at, title, lines[:count], opts.salt + 900, loc)
		}
		if core.was_clicked(cx, box.id) > 0 {
			if best := line_nearest_sample(mouse, points, opts.x_values, x_lo, x_hi, x0, x1, y0, y1); best >= 0 {
				res.clicked_index = best
			}
		}
		a11y_val := ""
		if sel >= 0 && sel < points {
			lbl := opts.x_labels != nil && sel < len(opts.x_labels) && opts.x_labels[sel] != "" ? opts.x_labels[sel] : fmt.tprintf("#%d", sel)
			v := series[0].values[min(sel, len(series[0].values) - 1)]
			a11y_val = math.is_nan(v) ? fmt.tprintf("%s: --", lbl) : fmt.tprintf("%s: %.*f", lbl, opts.decimals, v)
		}
		chart_a11y_update(cx, box.id, "Line chart", a11y_val, key_res.changed)
	}
	core.pop_box(cx)
	return
}

