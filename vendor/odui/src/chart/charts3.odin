package odui_chart

// odui:chart — donut and signed-bar charts.
//
// The donut is one `draw_arc` per slice (one floating slot each, capped at 24);
// 0 = 12 o'clock, clockwise as the angle grows. The signed bars share a zero
// line: positive values grow up, negative values hang down, and both are scaled
// by the rounded absolute peak.
//
// Both build on the same conventions as charts2/chart.odin: the chart is a
// clipped clickable box painted from its previous-frame rect, captions are
// floating label leaves, and text goes through `fmt.tprintf`.

import "core:fmt"
import "core:math"
import core "odui:core"

// DONUT_MAX_SLICES caps the ring primitives one donut may spend; the kernel has
// MAX_FLOATING (256) slots per frame.
DONUT_MAX_SLICES :: 24

// Slice is one donut segment: its name and its share of the ring.
Slice :: struct {
	label: string,
	value: f32,
}

// Donut_Options configures donut_chart.
Donut_Options :: struct {
	size_dip:        f32,    // 0 = 160
	thickness:       f32,    // ring stroke, 0 = size * 0.18
	start_angle:     f32,    // radians, 0 = 12 o'clock, clockwise = increasing
	pad_angle:       f32,    // gap in radians between slices (>= 2 positive slices)
	colors:          [][4]f32, // per slice; missing entries fall back to primary / danger / success / warning
	center_text:     string, // caption inside the hole; hovered/selected slice replaces it
	hover:           bool,   // report the slice under the pointer
	tooltip:         bool,   // paint a hover card (implies hover)
	focusable:       bool,   // allow keyboard focus & selection
	selected_index:  int,    // 1-based externally controlled selection; 0 = none
	expand_dip:      f32,    // hovered/selected slice push-out, 0 = 4
	anim_time_s:     f32,    // caller-owned elapsed time of the reveal
	anim_duration_s: f32,    // reveal length in seconds; 0 = no animation
	salt:            uintptr,
}

// Donut_Chart reports the painted area and the data it normalised.
Donut_Chart :: struct {
	plot:          [4]f32, // the chart box's rect (zero on the first frame)
	total:         f32,    // sum of the painted slices' values
	slices:        int,    // arcs painted this frame
	hover:         Hit_Result,
	clicked_index: int,    // 0-based slice clicked this frame, or -1
	anim_progress: f32,    // eased 0..1 sweep this frame; 1 when not animating
	key_index:     int,    // updated 0-based selection from keyboard navigation (-1 = none)
	key_changed:   bool,   // true when keyboard navigation changed selection this frame
}

// donut_chart draws a stroked ring split into slices.
donut_chart :: proc(cx: ^core.Context, slices: []Slice, opts: Donut_Options = {}, loc := #caller_location) -> (res: Donut_Chart) {
	res.anim_progress = chart_anim_progress(opts.anim_time_s, opts.anim_duration_s)
	res.clicked_index = -1
	res.hover.index = -1
	res.key_index = -1
	if len(slices) == 0 {
		return
	}
	size := opts.size_dip > 0 ? opts.size_dip : 160
	thickness := opts.thickness > 0 ? opts.thickness : size * 0.18

	// The cap bounds both the arcs and the normalisation: slices past the
	// budget are ignored, so the painted ring still closes.
	painted := 0
	total: f32
	for s in slices {
		if !(s.value > 0) {
			continue
		}
		if painted >= DONUT_MAX_SLICES {
			break
		}
		total += s.value
		painted += 1
	}
	if painted == 0 {
		return
	}

	box, rect, ready := chart_begin(cx, "donut-chart", size, size, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	defer core.pop_box(cx)
	res.plot = rect
	res.total = total
	res.slices = painted
	if !ready {
		return
	}

	the := cx.theme
	w := rect[2] - rect[0]
	h := rect[3] - rect[1]
	radius := min(w, h) * 0.5 - thickness * 0.5 - 1
	if radius <= 0 {
		return
	}
	center := [2]f32{w * 0.5, h * 0.5}
	fallback := [4][4]f32{the.colors.primary, the.colors.danger, the.colors.success, the.colors.warning}

	n := min(len(slices), DONUT_MAX_SLICES)
	cur_sel := opts.selected_index > 0 && opts.selected_index <= n ? opts.selected_index - 1 : -1
	key_res := chart_keyboard_select(cx, box.id, n, cur_sel)
	res.key_index = key_res.index
	res.key_changed = key_res.changed
	active_sel := key_res.changed ? key_res.index : cur_sel

	hover: Hit_Result
	hover.index = -1
	want_click := core.was_clicked(cx, box.id) > 0
	if opts.hover || opts.tooltip || want_click {
		values: [DONUT_MAX_SLICES]f32
		for i in 0 ..< n {
			values[i] = slices[i].value
		}
		hit := chart_hit_donut({rect[0] + center[0], rect[1] + center[1]}, radius, thickness, chart_mouse(cx), values[:n], opts.start_angle)
		if opts.hover || opts.tooltip {
			hover = hit
		}
		if want_click && hit.ok {
			res.clicked_index = hit.index
		}
	}
	res.hover = hover

	angle := opts.start_angle - math.PI * 0.5 // draw_arc's 0 is 3 o'clock
	// The reveal sweeps the ring clockwise from its first slice; an arc ends
	// where the growing limit cuts it. Skipping zero-width arcs also keeps
	// draw_arc's "equal angles = full circle" rule from flashing at t = 0.
	limit := angle + f32(2 * math.PI) * res.anim_progress
	drawn := 0
	slice_mids: [DONUT_MAX_SLICES]f32
	for s, i in slices {
		if !(s.value > 0) {
			continue
		}
		if drawn >= painted {
			break
		}
		full_sweep := s.value / total * 2 * math.PI
		gap := painted >= 2 && opts.pad_angle > 0 ? min(opts.pad_angle, full_sweep * 0.5) : 0
		arc_start := angle + gap * 0.5
		arc_end := angle + full_sweep - gap * 0.5
		mid := angle + full_sweep * 0.5
		slice_mids[i] = mid

		color := fallback[i % len(fallback)]
		if i < len(opts.colors) && opts.colors[i].a > 0 {
			color = opts.colors[i]
		}
		draw_center := center
		if (hover.ok && hover.index == i) || active_sel == i {
			expand := opts.expand_dip > 0 ? opts.expand_dip : 4
			draw_center += {math.cos(mid) * expand, math.sin(mid) * expand}
		}
		stop := min(arc_end, limit)
		if stop - arc_start > 0.0001 {
			_ = core.draw_arc(cx, draw_center, radius, arc_start, stop, thickness, color, loc)
		}
		angle += full_sweep
		drawn += 1
	}

	caption := opts.center_text
	cap_idx := hover.ok ? hover.index : active_sel
	if cap_idx >= 0 && cap_idx < len(slices) && slices[cap_idx].value > 0 {
		caption = fmt.tprintf("%s %.0f%%", slices[cap_idx].label, slices[cap_idx].value / total * 100)
	}
	if caption != "" {
		lw := max((radius - thickness * 0.5) * 2, 40)
		chart_x_label(cx, rect, rect[0] + center[0] - lw * 0.5, rect[1] + center[1] - 7, lw, caption, opts.salt + 101, loc)
	}
	if opts.tooltip && (res.hover.ok || (cx.win.focus_id == box.id && active_sel >= 0)) {
		tip_idx := res.hover.ok ? res.hover.index : active_sel
		if tip_idx >= 0 && tip_idx < len(slices) && slices[tip_idx].value > 0 {
			tip_at := chart_mouse(cx)
			if !res.hover.ok {
				mid := slice_mids[tip_idx]
				tip_at = {rect[0] + center[0] + math.cos(mid) * radius, rect[1] + center[1] + math.sin(mid) * radius}
			}
			slice := slices[tip_idx]
			lines := [2]string{
				fmt.tprintf("%.0f%%", slice.value / total * 100),
				fmt.tprintf("%.0f", slice.value),
			}
			chart_tooltip(cx, rect, tip_at, slice.label, lines[:], opts.salt + 202, loc)
		}
	}
	a11y_val := ""
	if active_sel >= 0 && active_sel < len(slices) && slices[active_sel].value > 0 {
		s := slices[active_sel]
		pct := s.value / total * 100
		a11y_val = s.label != "" ? fmt.tprintf("%s: %.0f%%", s.label, pct) : fmt.tprintf("%.0f%%", pct)
	}
	chart_a11y_update(cx, box.id, "Donut chart", a11y_val, key_res.changed)
	return
}

// ---------------------------------------------------------------- signed bars

// Signed_Bar_Options configures signed_bar_chart.
Signed_Bar_Options :: struct {
	width_dip:       f32, // 0 = fill the parent
	height_dip:      f32, // 0 = 180
	gap_dip:         f32, // between bars, 0 = 8
	radius:          f32, // bar corner radius, 0 = 3
	grid_lines:      int, // horizontal grid lines, 0 = 4
	decimals:        int, // digits in the y captions
	positive_color:  [4]f32, // zero = the theme's success
	negative_color:  [4]f32, // zero = the theme's danger
	hover:           bool, // report the hovered bar in `res.hover`
	tooltip:         bool, // paint a hover card (implies `hover`)
	focusable:       bool, // allow keyboard focus & selection
	selected_index:  int, // 1-based externally controlled selection; 0 = none
	anim_time_s:     f32, // caller-owned elapsed time of the growth
	anim_duration_s: f32, // growth length in seconds; 0 = no animation
	salt:            uintptr,
	sym_log_c:       f32, // > 0 enables sign(x) * log1p(abs(x) / c)
}

// Bars_Chart reports the painted signed-bar area.
Bars_Chart :: struct {
	plot:          [4]f32, // the chart box's rect (zero on the first frame)
	max_abs:       f32,    // the rounded absolute peak both directions scale by
	bars:          int,    // bars painted this frame
	hover:         Hit_Result,
	clicked_index: int,    // 0-based bar clicked this frame, or -1
	selected_rect: [4]f32, // the halo of item selected_index - 1; zero when none
	anim_progress: f32,    // eased 0..1 growth this frame; 1 when not animating
	key_index:     int,    // updated 0-based selection from keyboard navigation (-1 = none)
	key_changed:   bool,   // true when keyboard navigation changed selection this frame
}

@(private)
signed_symlog_frac :: proc(value, c, scale: f32) -> f32 {
	if !(scale > 0) {
		return 0
	}
	if !(c > 0) {
		return clamp(value / scale, -1, 1)
	}
	transformed := math.sign(value) * f32(math.log1p(f64(abs(value)) / f64(c)))
	return clamp(transformed / scale, -1, 1)
}

// signed_bar_chart draws bars around a zero line: positives up, negatives down.
signed_bar_chart :: proc(cx: ^core.Context, items: []Bar_Item, opts: Signed_Bar_Options = {}, loc := #caller_location) -> (res: Bars_Chart) {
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
	pos_color := opts.positive_color
	if pos_color.a <= 0 {
		pos_color = the.colors.success
	}
	neg_color := opts.negative_color
	if neg_color.a <= 0 {
		neg_color = the.colors.danger
	}
	peak: f32
	for item in items {
		peak = max(peak, abs(item.value))
	}
	max_abs := chart_nice_max(peak)
	scale_max := f32(0)
	if opts.sym_log_c > 0 {
		scale_max = math.sign(max_abs) * f32(math.log1p(f64(max_abs) / f64(opts.sym_log_c)))
	} else {
		scale_max = max_abs
	}
	res.max_abs = max_abs

	box, rect, ready := chart_begin(cx, "signed-bar-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	defer core.pop_box(cx)
	res.plot = rect
	if !ready {
		return
	}

	x0 := rect[0] + CHART_PAD_LEFT
	x1 := rect[2] - CHART_PAD_RIGHT
	y0 := rect[1] + CHART_PAD_TOP
	y1 := rect[3] - CHART_PAD_BOTTOM
	yz := (y0 + y1) * 0.5
	half := (y1 - y0) * 0.5
	plots := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)
	grid_color := the.colors.border
	for i in 0 ..= plots {
		v := max_abs * (2 * f32(i) / f32(plots) - 1)
		yy := yz - signed_symlog_frac(v, opts.sym_log_c, scale_max) * half
		chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
		chart_y_label(cx, rect, x0 - 6, yy, fmt.tprintf("%.*f", opts.decimals, v), uintptr(i), loc)
	}
	// The zero line sits at the middle and splits the two directions.
	zero_color := core.color_mix(the.colors.fg_muted, the.colors.border, 0.5)
	_ = core.draw_line(cx, {x0 - rect[0], yz - rect[1]}, {x1 - rect[0], yz - rect[1]}, 1, zero_color, loc)

	anim := res.anim_progress
	slot := (x1 - x0) / f32(len(items))
	bar_w := max(1, slot - gap)
	for item, i in items {
		bx := x0 + slot * f32(i) + gap * 0.5
		h := abs(signed_symlog_frac(item.value, opts.sym_log_c, scale_max)) * half * anim
		if item.value >= 0 {
			if h > 0 {
				_ = core.draw_rect(cx, {bx - rect[0], yz - h - rect[1], bx + bar_w - rect[0], yz - rect[1]}, pos_color, radius, loc)
				res.bars += 1
			}
		} else {
			if h > 0 {
				_ = core.draw_rect(cx, {bx - rect[0], yz - rect[1], bx + bar_w - rect[0], yz + h - rect[1]}, neg_color, radius, loc)
				res.bars += 1
			}
		}
		if item.label != "" {
			chart_x_label(cx, rect, x0 + slot * f32(i), y1 + 4, slot, item.label, uintptr(i), loc)
		}
	}

	cur_sel := opts.selected_index > 0 && opts.selected_index <= len(items) ? opts.selected_index - 1 : -1
	key_res := chart_keyboard_select(cx, box.id, len(items), cur_sel)
	res.key_index = key_res.index
	res.key_changed = key_res.changed
	active_sel := key_res.changed ? key_res.index : cur_sel
	if active_sel >= 0 && active_sel < len(items) {
		sr := chart_band_rect(rect, len(items), active_sel)
		sel_color := items[active_sel].value >= 0 ? pos_color : neg_color
		chart_hover_rect(cx, {sr[0] + gap * 0.5 - rect[0], y0 - rect[1], sr[2] - gap * 0.5 - rect[0], y1 - rect[1]}, sel_color, loc)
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
	chart_a11y_update(cx, box.id, "Signed bar chart", a11y_val, key_res.changed)
	return
}
