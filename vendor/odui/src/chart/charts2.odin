package odui_chart

// odui:chart — stacked/grouped bars, stacked areas, and scatter plots, built on
// the same box/primitive contract as chart.odin.
//
// Stacked/grouped bars and non-smooth linear stacked areas paint with `draw_rect`
// (0 floating slots for marks). Smooth/stepped stacked areas use `draw_band` +
// `draw_polyline`, and scatter plots spend one floating slot per dot (`draw_circle`).
//
// All charts paint from the box's previous-frame rect (`chart_begin`), read
// their ranges from the caller or from the data, and allocate nothing: sample
// buffers live on the stack.

import "core:fmt"
import "core:math"
import core "odui:core"

// AREA_MAX_SAMPLES is the widest stacked-area tile: a longer series is strided
// down to this many columns so the band count stays bounded.
AREA_MAX_SAMPLES :: 24

// SCATTER_MAX_DOTS caps the floating slots a scatter plot spends on dots.
SCATTER_MAX_DOTS :: 40

// Stack_Mode selects how stacked bars and stacked areas accumulate series.
Stack_Mode :: enum u8 {
	Standard,
	Normalized,
	Center,
}

// ---------------------------------------------------------------- stacked & grouped bars

// Bar_Series is one named series of per-category values.
Bar_Series :: struct {
	name:   string,
	values: []f32,
	color:  [4]f32,
}

// Stacked_Bar_Options configures stacked_bar_chart.
Stacked_Bar_Options :: struct {
	width_dip:       f32,
	height_dip:      f32,
	gap_dip:         f32,
	radius:          f32,
	grid_lines:      int,
	decimals:        int,
	y_label_suffix:  string,
	stack_mode:      Stack_Mode,
	x_labels:        []string,
	hover:           bool,
	tooltip:         bool,
	focusable:       bool,
	selected_index:  int,
	anim_time_s:     f32,
	anim_duration_s: f32,
	salt:            uintptr,
}

// Grouped_Bar_Options configures grouped_bar_chart.
Grouped_Bar_Options :: struct {
	width_dip:       f32,
	height_dip:      f32,
	gap_dip:         f32,
	inner_gap_dip:   f32,
	radius:          f32,
	grid_lines:      int,
	decimals:        int,
	y_label_suffix:  string,
	x_labels:        []string,
	hover:           bool,
	tooltip:         bool,
	focusable:       bool,
	selected_index:  int,
	anim_time_s:     f32,
	anim_duration_s: f32,
	salt:            uintptr,
}

// Stacked_Bar_Chart reports the painted stacked or grouped bar chart.
Stacked_Bar_Chart :: struct {
	plot:          [4]f32,
	min_value:     f32,
	max_value:     f32,
	categories:    int,
	bars:          int,
	hover:         Hit_Result,
	clicked_index: int,
	selected_rect: [4]f32,
	anim_progress: f32,
	key_index:     int,
	key_changed:   bool,
}

@(private)
bar_series_color :: proc(s: Bar_Series, si: int, the: ^core.Theme) -> [4]f32 {
	if s.color.a > 0 {
		return s.color
	}
	fallback := [3][4]f32{the.colors.primary, the.colors.danger, the.colors.success}
	return fallback[si % len(fallback)]
}

@(private)
bar_series_interact :: proc(
	cx: ^core.Context,
	box: ^core.Box,
	rect: [4]f32,
	y0, y1, gap: f32,
	categories: int,
	series: []Bar_Series,
	x_labels: []string,
	decimals: int,
	y_suffix: string,
	normalized: bool,
	hover, tooltip: bool,
	selected_index: int,
	salt: uintptr,
	a11y_name: string,
	res: ^Stacked_Bar_Chart,
	loc := #caller_location,
) {
	the := cx.theme
	cur_sel := selected_index > 0 && selected_index <= categories ? selected_index - 1 : -1
	key_res := chart_keyboard_select(cx, box.id, categories, cur_sel)
	res.key_index = key_res.index
	res.key_changed = key_res.changed
	active_sel := key_res.changed ? key_res.index : cur_sel
	if active_sel >= 0 && active_sel < categories {
		sr := chart_band_rect(rect, categories, active_sel)
		chart_hover_rect(cx, {sr[0] + gap * 0.5 - rect[0], y0 - rect[1], sr[2] - gap * 0.5 - rect[0], y1 - rect[1]}, the.colors.primary, loc)
		res.selected_rect = {sr[0] + gap * 0.5, y0, sr[2] - gap * 0.5, y1}
	}
	if hover || tooltip {
		res.hover = chart_hit_band(rect, categories, chart_mouse(cx))
	}
	if tooltip && (res.hover.ok || (cx.win.focus_id == box.id && active_sel >= 0)) {
		tip_idx := res.hover.ok ? res.hover.index : active_sel
		tip_at := chart_mouse(cx)
		if !res.hover.ok {
			sr := chart_band_rect(rect, categories, tip_idx)
			tip_at = {(sr[0] + sr[2]) * 0.5, y0 + (y1 - y0) * 0.25}
		}
		title := x_labels != nil && tip_idx < len(x_labels) && x_labels[tip_idx] != "" ? x_labels[tip_idx] : fmt.tprintf("#%d", tip_idx)
		col_total: f32
		if normalized {
			for s in series {
				if tip_idx < len(s.values) && !math.is_nan(s.values[tip_idx]) && s.values[tip_idx] > 0 {
					col_total += s.values[tip_idx]
				}
			}
		}
		lines: [4]string
		count := 0
		for s in series {
			if count >= 4 {
				break
			}
			v := tip_idx < len(s.values) ? s.values[tip_idx] : 0
			if math.is_nan(v) {
				v = 0
			}
			if normalized {
				pct := col_total > 0 ? max(0, v) / col_total * 100 : 0
				lines[count] = s.name != "" ? fmt.tprintf("%s: %.1f%%", s.name, pct) : fmt.tprintf("%.1f%%", pct)
			} else {
				lines[count] = s.name != "" ? fmt.tprintf("%s: %.*f%s", s.name, decimals, v, y_suffix) : fmt.tprintf("%.*f%s", decimals, v, y_suffix)
			}
			count += 1
		}
		chart_tooltip(cx, rect, tip_at, title, lines[:count], salt + 900, loc)
	}
	if core.was_clicked(cx, box.id) > 0 {
		h := chart_hit_band(rect, categories, chart_mouse(cx))
		if h.ok {
			res.clicked_index = h.index
		}
	}
	a11y_val := ""
	if active_sel >= 0 && active_sel < categories {
		lbl := x_labels != nil && active_sel < len(x_labels) && x_labels[active_sel] != "" ? x_labels[active_sel] : fmt.tprintf("#%d", active_sel)
		a11y_val = lbl
	}
	chart_a11y_update(cx, box.id, a11y_name, a11y_val, key_res.changed)
}

// stacked_bar_chart draws a vertical stacked bar chart with Standard,
// Normalized (0..100%), or Center stacking modes using draw_rect only.
stacked_bar_chart :: proc(cx: ^core.Context, series: []Bar_Series, opts: Stacked_Bar_Options = {}, loc := #caller_location) -> (res: Stacked_Bar_Chart) {
	res.hover.index = -1
	res.clicked_index = -1
	res.key_index = -1
	res.anim_progress = chart_anim_progress(opts.anim_time_s, opts.anim_duration_s)
	if len(series) == 0 {
		return
	}
	categories := 0
	for s in series {
		categories = max(categories, len(s.values))
	}
	if categories == 0 {
		return
	}
	res.categories = categories
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	gap := opts.gap_dip > 0 ? opts.gap_dip : 8
	radius := opts.radius
	plots := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)
	y_suffix := opts.stack_mode == .Normalized && opts.y_label_suffix == "" ? "%" : opts.y_label_suffix

	lo, hi: f32
	switch opts.stack_mode {
	case .Normalized:
		lo, hi = 0, 100
	case .Standard:
		for c in 0 ..< categories {
			pos_sum, neg_sum: f32
			for s in series {
				if c >= len(s.values) || math.is_nan(s.values[c]) {
					continue
				}
				v := s.values[c]
				if v >= 0 {
					pos_sum += v
				} else {
					neg_sum += v
				}
			}
			lo = min(lo, neg_sum)
			hi = max(hi, pos_sum)
		}
		if hi <= lo {
			hi = lo + 1
		}
		nice_lo, nice_hi := chart_nice(f64(lo), f64(hi), plots)
		lo = f32(nice_lo)
		hi = f32(nice_hi)
	case .Center:
		for c in 0 ..< categories {
			total: f32
			for s in series {
				if c < len(s.values) && !math.is_nan(s.values[c]) {
					total += s.values[c]
				}
			}
			acc := -0.5 * total
			lo = min(lo, acc)
			hi = max(hi, acc)
			for s in series {
				if c < len(s.values) && !math.is_nan(s.values[c]) {
					acc += s.values[c]
					lo = min(lo, acc)
					hi = max(hi, acc)
				}
			}
		}
		if hi <= lo {
			lo, hi = -0.5, 0.5
		}
		nice_lo, nice_hi := chart_nice(f64(lo), f64(hi), plots)
		lo = f32(nice_lo)
		hi = f32(nice_hi)
	}
	if hi <= lo {
		hi = lo + 1
	}
	res.min_value = lo
	res.max_value = hi
	anim := res.anim_progress

	box, rect, ready := chart_begin(cx, "stacked-bar-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		span := hi - lo
		grids := min(plots, LINE_SLOT_BUDGET - 1)
		tick_vals: [TICK_MAX]f64
		nt := chart_ticks(f64(lo), f64(hi), grids, tick_vals[:])
		if nt == 0 {
			tick_vals[0] = f64(lo)
			tick_vals[1] = f64(hi)
			nt = 2
		}
		for i in 0 ..< nt {
			frac := clamp((f32(tick_vals[i]) - lo) / span, 0, 1)
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, the.colors.border, loc)
			chart_y_label(cx, rect, x0 - 6, yy, fmt.tprintf("%.*f%s", opts.decimals, f32(tick_vals[i]), y_suffix), uintptr(i), loc)
		}

		slot := (x1 - x0) / f32(categories)
		bar_w := max(1, slot - gap)
		for c in 0 ..< categories {
			bx := x0 + slot * f32(c) + gap * 0.5
			col_total: f32
			if opts.stack_mode == .Normalized {
				for s in series {
					if c < len(s.values) && !math.is_nan(s.values[c]) && s.values[c] > 0 {
						col_total += s.values[c]
					}
				}
			} else if opts.stack_mode == .Center {
				for s in series {
					if c < len(s.values) && !math.is_nan(s.values[c]) {
						col_total += s.values[c]
					}
				}
			}
			pos_acc: f32
			neg_acc: f32
			center_acc := -0.5 * col_total * anim

			for s, si in series {
				v := c < len(s.values) ? s.values[c] : 0
				if math.is_nan(v) {
					continue
				}
				v0, v1: f32
				switch opts.stack_mode {
				case .Standard:
					if v >= 0 {
						v0 = pos_acc
						v1 = pos_acc + v * anim
						pos_acc = v1
					} else {
						v0 = neg_acc
						v1 = neg_acc + v * anim
						neg_acc = v1
					}
				case .Normalized:
					nv := col_total > 0 ? max(0, v) / col_total * 100 * anim : 0
					v0 = pos_acc
					v1 = pos_acc + nv
					pos_acc = v1
				case .Center:
					v0 = center_acc
					v1 = center_acc + v * anim
					center_acc = v1
				}
				py0 := y1 - clamp((v0 - lo) / span, 0, 1) * (y1 - y0)
				py1 := y1 - clamp((v1 - lo) / span, 0, 1) * (y1 - y0)
				top := min(py0, py1)
				bottom := max(py0, py1)
				if bottom - top > 0.01 {
					col := bar_series_color(s, si, the)
					if core.draw_rect(cx, {bx - rect[0], top - rect[1], bx + bar_w - rect[0], bottom - rect[1]}, col, radius, loc) != nil {
						res.bars += 1
					}
				}
			}
			if c < len(opts.x_labels) && opts.x_labels[c] != "" {
				chart_x_label(cx, rect, x0 + slot * f32(c), y1 + 6, slot, opts.x_labels[c], uintptr(c), loc)
			}
		}

		bar_series_interact(
			cx, box, rect, y0, y1, gap, categories, series, opts.x_labels,
			opts.decimals, y_suffix, opts.stack_mode == .Normalized,
			opts.hover, opts.tooltip, opts.selected_index, opts.salt,
			"Stacked bar chart", &res, loc,
		)
	}
	core.pop_box(cx)
	return
}

// grouped_bar_chart draws side-by-side series bars per category using draw_rect only.
grouped_bar_chart :: proc(cx: ^core.Context, series: []Bar_Series, opts: Grouped_Bar_Options = {}, loc := #caller_location) -> (res: Stacked_Bar_Chart) {
	res.hover.index = -1
	res.clicked_index = -1
	res.key_index = -1
	res.anim_progress = chart_anim_progress(opts.anim_time_s, opts.anim_duration_s)
	if len(series) == 0 {
		return
	}
	categories := 0
	for s in series {
		categories = max(categories, len(s.values))
	}
	if categories == 0 {
		return
	}
	res.categories = categories
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	gap := opts.gap_dip > 0 ? opts.gap_dip : 8
	inner_gap := opts.inner_gap_dip > 0 ? opts.inner_gap_dip : 2
	radius := opts.radius > 0 ? opts.radius : 2
	plots := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)

	lo, hi: f32
	for s in series {
		for v in s.values {
			if math.is_nan(v) {
				continue
			}
			lo = min(lo, v)
			hi = max(hi, v)
		}
	}
	if hi <= lo {
		hi = lo + 1
	}
	nice_lo, nice_hi := chart_nice(f64(lo), f64(hi), plots)
	lo = f32(nice_lo)
	hi = f32(nice_hi)
	if hi <= lo {
		hi = lo + 1
	}
	res.min_value = lo
	res.max_value = hi
	anim := res.anim_progress

	box, rect, ready := chart_begin(cx, "grouped-bar-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		span := hi - lo
		grids := min(plots, LINE_SLOT_BUDGET - 1)
		tick_vals: [TICK_MAX]f64
		nt := chart_ticks(f64(lo), f64(hi), grids, tick_vals[:])
		if nt == 0 {
			tick_vals[0] = f64(lo)
			tick_vals[1] = f64(hi)
			nt = 2
		}
		for i in 0 ..< nt {
			frac := clamp((f32(tick_vals[i]) - lo) / span, 0, 1)
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, the.colors.border, loc)
			chart_y_label(cx, rect, x0 - 6, yy, fmt.tprintf("%.*f%s", opts.decimals, f32(tick_vals[i]), opts.y_label_suffix), uintptr(i), loc)
		}

		slot := (x1 - x0) / f32(categories)
		group_w := max(1, slot - gap)
		n_series := len(series)
		total_inner := f32(max(0, n_series - 1)) * inner_gap
		bar_w := max(1, (group_w - total_inner) / f32(n_series))
		base_y := y1 - clamp((0 - lo) / span, 0, 1) * (y1 - y0)

		for c in 0 ..< categories {
			gx := x0 + slot * f32(c) + gap * 0.5
			for s, si in series {
				v := c < len(s.values) ? s.values[c] : 0
				if math.is_nan(v) {
					continue
				}
				vy := y1 - clamp((v * anim - lo) / span, 0, 1) * (y1 - y0)
				top := min(base_y, vy)
				bottom := max(base_y, vy)
				if bottom - top > 0.01 {
					bx := gx + f32(si) * (bar_w + inner_gap)
					col := bar_series_color(s, si, the)
					if core.draw_rect(cx, {bx - rect[0], top - rect[1], bx + bar_w - rect[0], bottom - rect[1]}, col, radius, loc) != nil {
						res.bars += 1
					}
				}
			}
			if c < len(opts.x_labels) && opts.x_labels[c] != "" {
				chart_x_label(cx, rect, x0 + slot * f32(c), y1 + 6, slot, opts.x_labels[c], uintptr(c), loc)
			}
		}

		bar_series_interact(
			cx, box, rect, y0, y1, gap, categories, series, opts.x_labels,
			opts.decimals, opts.y_label_suffix, false,
			opts.hover, opts.tooltip, opts.selected_index, opts.salt,
			"Grouped bar chart", &res, loc,
		)
	}
	core.pop_box(cx)
	return
}

// ---------------------------------------------------------------- stacked area

// Area_Series is one band: its values share the x positions and stack on top of
// the previous series.
Area_Series :: struct {
	label:  string,
	values: []f32,
}

// Area_Options configures stacked_area_chart.
Area_Options :: struct {
	width_dip:       f32, // 0 = fill the parent
	height_dip:      f32, // 0 = 180
	grid_lines:      int, // 0 = 4
	y_min:           f32, // 0 here and in y_max = the stacked totals
	y_max:           f32,
	decimals:        int, // digits in the y captions
	y_label_suffix:  string, // appended to every y caption ("%")
	// smooth fills each series as a monotone band between its stacked edges
	// (one polyline stroke on the top edge) instead of per-sample columns.
	smooth:          bool,
	curve:           Line_Curve, // overrides smooth when non-.Linear; .Linear + smooth -> .Smooth
	stack_mode:      Stack_Mode,
	colors:          [][4]f32, // per series; missing/zero entries fall back to the theme
	x_labels:        []string, // optional caption per source sample
	hover:           bool,     // report the sample nearest the pointer in the result
	tooltip:         bool,     // paint the hover card for that sample (implies hover)
	crosshair:       bool,     // draw a vertical crosshair line at hovered or selected sample
	focusable:       bool,     // allow keyboard focus and Left/Right/Home/End/Escape selection
	selected_index:  int,      // 1-based sample index; 0 = none
	anim_time_s:     f32,      // caller-owned elapsed time of the reveal
	anim_duration_s: f32,      // reveal length in seconds; 0 = no animation
	salt:            uintptr,
}

// Area_Chart reports the painted area.
Area_Chart :: struct {
	plot:          [4]f32, // the chart box's rect (zero on the first frame)
	min_value:     f32,
	max_value:     f32,
	series:        int, // series painted this frame
	bands:         int, // column rects or band spans painted this frame
	hover:         Hit_Result, // the sample nearest the pointer (see interact.odin)
	clicked_index: int,
	selected_rect: [4]f32,
	anim_progress: f32, // eased 0..1 reveal this frame; 1 when not animating
	key_index:     int,
	key_changed:   bool,
}

@(private)
area_build_step_pts :: proc(pts: [][2]f32, rect: [4]f32, curve: Line_Curve, out: [][2]f32) -> int {
	sn := len(pts)
	if sn < 2 || len(out) == 0 {
		return 0
	}
	step_n := 1
	out[0] = {pts[0][0] - rect[0], pts[0][1] - rect[1]}
	for k in 0 ..< sn - 1 {
		p0 := [2]f32{pts[k][0] - rect[0], pts[k][1] - rect[1]}
		p1 := [2]f32{pts[k + 1][0] - rect[0], pts[k + 1][1] - rect[1]}
		switch curve {
		case .Step_After:
			if step_n + 2 <= len(out) {
				out[step_n] = {p1[0], p0[1]}
				out[step_n + 1] = p1
				step_n += 2
			}
		case .Step_Before:
			if step_n + 2 <= len(out) {
				out[step_n] = {p0[0], p1[1]}
				out[step_n + 1] = p1
				step_n += 2
			}
		case .Step:
			if step_n + 3 <= len(out) {
				mx := (p0[0] + p1[0]) * 0.5
				out[step_n] = {mx, p0[1]}
				out[step_n + 1] = {mx, p1[1]}
				out[step_n + 2] = p1
				step_n += 3
			}
		case .Linear, .Smooth:
		}
	}
	return step_n
}

// stacked_area_chart draws stacked bands over shared x positions.
stacked_area_chart :: proc(cx: ^core.Context, series: []Area_Series, opts: Area_Options = {}, loc := #caller_location) -> (res: Area_Chart) {
	res.hover.index = -1
	res.clicked_index = -1
	res.key_index = -1
	res.anim_progress = chart_anim_progress(opts.anim_time_s, opts.anim_duration_s)
	if len(series) == 0 {
		return
	}
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	// The longest series defines the x samples; every other series is aligned by
	// its own index, repeating its last value past its end.
	src := 0
	for s in series {
		src = max(src, len(s.values))
	}
	if src == 0 {
		return
	}
	n := min(src, AREA_MAX_SAMPLES)
	idx: [AREA_MAX_SAMPLES]int
	for i in 0 ..< n {
		idx[i] = n > 1 ? i * (src - 1) / (n - 1) : 0
	}
	totals: [AREA_MAX_SAMPLES]f32
	for s in series {
		if len(s.values) == 0 {
			continue
		}
		for i in 0 ..< n {
			v := s.values[min(idx[i], len(s.values) - 1)]
			if math.is_nan(v) {
				continue
			}
			if opts.stack_mode == .Normalized {
				if v > 0 {
					totals[i] += v
				}
			} else {
				totals[i] += v
			}
		}
	}
	grids_opt := max(1, opts.grid_lines > 0 ? opts.grid_lines : 4)
	y_suffix := opts.stack_mode == .Normalized && opts.y_label_suffix == "" ? "%" : opts.y_label_suffix
	lo, hi := opts.y_min, opts.y_max
	if opts.stack_mode == .Normalized {
		lo, hi = 0, 100
	} else if hi <= lo {
		if opts.stack_mode == .Center {
			peak: f32
			for i in 0 ..< n {
				peak = max(peak, abs(totals[i]))
			}
			lo = -0.5 * peak
			hi = 0.5 * peak
			if hi <= lo {
				lo, hi = -0.5, 0.5
			}
			nice_lo, nice_hi := chart_nice(f64(lo), f64(hi), grids_opt)
			lo = f32(nice_lo)
			hi = f32(nice_hi)
		} else {
			peak: f32
			for i in 0 ..< n {
				peak = max(peak, totals[i])
			}
			// mygo: NewLinear(0, stack peak).Nice(4) - round the top, not *1.1.
			lo, hi = 0, f32(peak)
			if hi <= lo {
				hi = 1
			}
			_, nice_hi := chart_nice(f64(lo), f64(hi), grids_opt)
			hi = f32(nice_hi)
		}
	}
	if hi <= lo {
		hi = lo + 1
	}
	res.min_value = lo
	res.max_value = hi
	anim := res.anim_progress

	effective_curve := opts.curve != .Linear ? opts.curve : (opts.smooth ? Line_Curve.Smooth : Line_Curve.Linear)

	box, rect, ready := chart_begin(cx, "area-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		span := hi - lo
		grids := min(max(1, opts.grid_lines > 0 ? opts.grid_lines : 4), LINE_SLOT_BUDGET - 1)
		grid_color := the.colors.border
		tick_vals: [TICK_MAX]f64
		nt := chart_ticks(f64(lo), f64(hi), grids, tick_vals[:])
		if nt == 0 {
			tick_vals[0] = f64(lo)
			tick_vals[1] = f64(hi)
			nt = 2
		}
		for i in 0 ..< nt {
			frac := clamp((f32(tick_vals[i]) - lo) / span, 0, 1)
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
			chart_y_label(cx, rect, x0 - 6, yy, fmt.tprintf("%.*f%s", opts.decimals, f32(tick_vals[i]), y_suffix), uintptr(i), loc)
		}
		xcs: [AREA_MAX_SAMPLES]f32
		for i in 0 ..< n {
			xcs[i] = n > 1 ? x0 + f32(i) / f32(n - 1) * (x1 - x0) : (x0 + x1) * 0.5
		}
		fallback := [3][4]f32{the.colors.primary, the.colors.danger, the.colors.success}
		prev, cur: [AREA_MAX_SAMPLES]f32
		if opts.stack_mode == .Center {
			for i in 0 ..< n {
				prev[i] = -0.5 * totals[i] * anim
			}
		}
		for s, si in series {
			if len(s.values) == 0 {
				continue
			}
			color := fallback[si % len(fallback)]
			if si < len(opts.colors) && opts.colors[si].a > 0 {
				color = opts.colors[si]
			}
			valid: [AREA_MAX_SAMPLES]bool
			for i in 0 ..< n {
				raw := s.values[min(idx[i], len(s.values) - 1)]
				if math.is_nan(raw) {
					valid[i] = false
					cur[i] = prev[i]
				} else {
					valid[i] = true
					v := raw * anim
					if opts.stack_mode == .Normalized {
						v = totals[i] > 0 ? max(0, raw) / totals[i] * 100 * anim : 0
					}
					cur[i] = prev[i] + v
				}
			}
			if effective_curve == .Linear {
				for i in 0 ..< n {
					if !valid[i] {
						continue
					}
					top := y1 - clamp((prev[i] - lo) / span, 0, 1) * (y1 - y0)
					bottom := y1 - clamp((cur[i] - lo) / span, 0, 1) * (y1 - y0)
					if top > bottom {
						top, bottom = bottom, top
					}
					left := i > 0 ? (xcs[i - 1] + xcs[i]) * 0.5 : x0
					right := i < n - 1 ? (xcs[i] + xcs[i + 1]) * 0.5 : x1
					if core.draw_rect(cx, {left - rect[0], top - rect[1], right - rect[0], bottom - rect[1]}, color, 0, loc) != nil {
						res.bands += 1
					}
				}
			} else {
				lo_pts: [LINE_MAX_POINTS][2]f32
				hi_pts: [LINE_MAX_POINTS][2]f32
				for i in 0 ..< n {
					lo_pts[i] = {xcs[i], y1 - clamp((prev[i] - lo) / span, 0, 1) * (y1 - y0)}
					hi_pts[i] = {xcs[i], y1 - clamp((cur[i] - lo) / span, 0, 1) * (y1 - y0)}
				}
				fill_color := color
				fill_color[3] = color[3] * 0.75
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
					if sn >= 2 {
						if effective_curve == .Smooth {
							d_lo: [LINE_MAX_DENSE][2]f32
							d_hi: [LINE_MAX_DENSE][2]f32
							n_lo := chart_monotone(lo_pts[span_start:span_end], d_lo[:], 2)
							n_hi := chart_monotone(hi_pts[span_start:span_end], d_hi[:], 2)
							dn := min(n_lo, n_hi)
							if dn >= 2 {
								l_band: [LINE_MAX_DENSE][2]f32
								h_band: [LINE_MAX_DENSE][2]f32
								for i in 0 ..< dn {
									l_band[i] = {d_lo[i][0] - rect[0], d_lo[i][1] - rect[1]}
									h_band[i] = {d_hi[i][0] - rect[0], d_hi[i][1] - rect[1]}
								}
								_ = core.draw_band(cx, h_band[:dn], l_band[:dn], fill_color, loc)
								_ = core.draw_polyline(cx, h_band[:dn], 1.5, color, false, loc)
								res.bands += 1
							}
						} else {
							l_step: [AREA_MAX_SAMPLES * 3][2]f32
							h_step: [AREA_MAX_SAMPLES * 3][2]f32
							n_lo := area_build_step_pts(lo_pts[span_start:span_end], rect, effective_curve, l_step[:])
							n_hi := area_build_step_pts(hi_pts[span_start:span_end], rect, effective_curve, h_step[:])
							dn := min(n_lo, n_hi)
							if dn >= 2 {
								_ = core.draw_band(cx, h_step[:dn], l_step[:dn], fill_color, loc)
								_ = core.draw_polyline(cx, h_step[:dn], 1.5, color, false, loc)
								res.bands += 1
							}
						}
					}
					span_start = span_end
				}
			}
			prev = cur
			res.series += 1
			if s.label != "" {
				chart_x_label(cx, rect, x1 - 70, y0 + f32(si) * 15, 70, s.label, uintptr(si) + 200, loc)
			}
		}
		// X captions sit under the plot, one slot per painted sample. Labels
		// index the caller's source samples, so a strided series still reads
		// its own caption.
		if opts.x_labels != nil {
			slot := n > 1 ? (x1 - x0) / f32(n - 1) : (x1 - x0)
			w := min(slot, 90)
			for i in 0 ..< n {
				li := idx[i]
				if li >= len(opts.x_labels) || opts.x_labels[li] == "" {
					continue
				}
				chart_x_label(cx, rect, xcs[i] - w * 0.5, y1 + 6, w, opts.x_labels[li], uintptr(i) + 300, loc)
			}
		}
		// Interaction: keyboard selection, nearest-sample hover, crosshair, click, tooltip, a11y.
		cur_sel := opts.selected_index > 0 && opts.selected_index <= src ? opts.selected_index - 1 : -1
		key_res := chart_keyboard_select(cx, box.id, src, cur_sel)
		res.key_index = key_res.index
		res.key_changed = key_res.changed
		active_sel := key_res.changed ? key_res.index : cur_sel
		sel_x := src > 1 ? x0 + f32(max(0, active_sel)) / f32(src - 1) * (x1 - x0) : (x0 + x1) * 0.5
		if active_sel >= 0 && active_sel < src {
			res.selected_rect = {sel_x - 4, y0, sel_x + 4, y1}
			chart_hover_rect(cx, {res.selected_rect[0] - rect[0], y0 - rect[1], res.selected_rect[2] - rect[0], y1 - rect[1]}, fallback[0], loc)
		}

		mouse := chart_mouse(cx)
		nearest_idx := proc(mouse: [2]f32, x0, x1, y0, y1: f32, xcs: []f32, idx: []int) -> int {
			if mouse[0] < x0 || mouse[0] > x1 || mouse[1] < y0 || mouse[1] > y1 || len(xcs) == 0 {
				return -1
			}
			best := 0
			best_dx := abs(mouse[0] - xcs[0])
			for i in 1 ..< len(xcs) {
				d := abs(mouse[0] - xcs[i])
				if d < best_dx {
					best_dx = d
					best = i
				}
			}
			return idx[best]
		}
		if opts.hover || opts.tooltip {
			if best := nearest_idx(mouse, x0, x1, y0, y1, xcs[:n], idx[:n]); best >= 0 {
				res.hover = {index = best, kind = .Point, ok = true}
			}
		}
		ch_idx := res.hover.ok ? res.hover.index : active_sel
		if opts.crosshair && ch_idx >= 0 {
			ch_x := src > 1 ? x0 + f32(ch_idx) / f32(src - 1) * (x1 - x0) : (x0 + x1) * 0.5
			_ = core.draw_line(cx, {ch_x - rect[0], y0 - rect[1]}, {ch_x - rect[0], y1 - rect[1]}, 1, the.colors.border, loc)
		}
		if opts.tooltip && (res.hover.ok || (cx.win.focus_id == box.id && active_sel >= 0)) {
			li := res.hover.ok ? res.hover.index : active_sel
			tip_at := res.hover.ok ? mouse : [2]f32{sel_x, y0 + (y1 - y0) * 0.25}
			title := opts.x_labels != nil && li < len(opts.x_labels) && opts.x_labels[li] != "" ? opts.x_labels[li] : fmt.tprintf("#%d", li)
			col_total: f32
			if opts.stack_mode == .Normalized {
				for s in series {
					if len(s.values) == 0 {
						continue
					}
					v := s.values[min(li, len(s.values) - 1)]
					if !math.is_nan(v) && v > 0 {
						col_total += v
					}
				}
			}
			lines: [4]string
			count := 0
			for s in series {
				if count >= 4 || len(s.values) == 0 {
					continue
				}
				v := s.values[min(li, len(s.values) - 1)]
				if math.is_nan(v) {
					lines[count] = s.label != "" ? fmt.tprintf("%s: --", s.label) : "--"
				} else if opts.stack_mode == .Normalized {
					pct := col_total > 0 ? max(0, v) / col_total * 100 : 0
					lines[count] = s.label != "" ? fmt.tprintf("%s: %.1f%%", s.label, pct) : fmt.tprintf("%.1f%%", pct)
				} else {
					lines[count] = s.label != "" ? fmt.tprintf("%s: %.*f", s.label, opts.decimals, v) : fmt.tprintf("%.*f", opts.decimals, v)
				}
				count += 1
			}
			chart_tooltip(cx, rect, tip_at, title, lines[:count], opts.salt + 900, loc)
		}
		if core.was_clicked(cx, box.id) > 0 {
			if best := nearest_idx(mouse, x0, x1, y0, y1, xcs[:n], idx[:n]); best >= 0 {
				res.clicked_index = best
			}
		}
		a11y_val := ""
		if active_sel >= 0 && active_sel < src {
			lbl := opts.x_labels != nil && active_sel < len(opts.x_labels) && opts.x_labels[active_sel] != "" ? opts.x_labels[active_sel] : fmt.tprintf("#%d", active_sel)
			a11y_val = lbl
		}
		chart_a11y_update(cx, box.id, "Stacked area chart", a11y_val, key_res.changed)
	}
	core.pop_box(cx)
	return
}

// ---------------------------------------------------------------- scatter

// Scatter_Point is one dot in data space.
Scatter_Point :: struct {
	x, y:  f32,
	class: int, // index into Scatter_Options.colors, 0 otherwise
	label: string, // tooltip title, empty for none
}

// Scatter_Options configures scatter_chart.
Scatter_Options :: struct {
	width_dip:       f32, // 0 = fill the parent
	height_dip:      f32, // 0 = 180
	grid_lines:      int, // 0 = 4
	x_min:           f32, // 0 ranges (max <= min) = from the data
	x_max:           f32,
	y_min:           f32,
	y_max:           f32,
	decimals:        int, // digits in the captions when the per-axis ones are 0
	// Per-axis caption scales, digits and suffixes: the tick value is
	// multiplied by the scale first ("t" for kilograms: x_scale = 0.001).
	x_scale:         f32, // 0 = 1
	y_scale:         f32, // 0 = 1
	x_decimals:      int,
	y_decimals:      int,
	x_label_suffix:  string,
	y_label_suffix:  string,
	radius:          f32, // 0 = 3
	dot_alpha:       f32, // 0 = 1: fill opacity of each dot
	dot_border:      f32, // border width around each dot in DIP; 0 = none
	color:           [4]f32, // zero = the theme's primary
	colors:          [][4]f32, // per-class fills; a point's class indexes this
	trendline:       bool, // draw least-squares linear regression line
	trendline_color: [4]f32, // zero = theme text_muted
	hover:           bool, // report the dot under the pointer in the result
	tooltip:         bool, // paint the hover card for that dot (implies hover)
	crosshair:       bool, // draw vertical + horizontal crosshair at hovered or selected dot
	focusable:       bool, // allow keyboard focus and Left/Right/Home/End/Escape selection
	selected_index:  int, // 1-based point index; 0 = none
	salt:            uintptr,
}

// Scatter_Chart reports the painted area.
Scatter_Chart :: struct {
	plot:            [4]f32,
	inner:           [4]f32, // the data area inside the axis padding (x0, y0, x1, y1)
	x_min:           f32,
	x_max:           f32,
	y_min:           f32,
	y_max:           f32,
	drawn:           int, // dots painted this frame
	hover:           Hit_Result, // the dot under the pointer (see interact.odin)
	clicked_index:   int,
	selected_rect:   [4]f32,
	trend_slope:     f32,
	trend_intercept: f32,
	trend_valid:     bool,
	key_index:       int,
	key_changed:     bool,
}

@(private)
scatter_point_color :: proc(p: Scatter_Point, base: [4]f32, palette: [][4]f32) -> [4]f32 {
	if p.class >= 0 && p.class < len(palette) {
		if c := palette[p.class]; c.a > 0 {
			return c
		}
	}
	return base
}

@(private)
scatter_fit_trendline :: proc(points: []Scatter_Point) -> (slope, intercept: f32, valid: bool) {
	sum_x, sum_y: f64
	n_valid := 0
	for p in points {
		if math.is_nan(p.x) || math.is_inf(p.x, 0) || math.is_nan(p.y) || math.is_inf(p.y, 0) {
			continue
		}
		sum_x += f64(p.x)
		sum_y += f64(p.y)
		n_valid += 1
	}
	if n_valid < 2 {
		return 0, 0, false
	}
	mean_x := sum_x / f64(n_valid)
	mean_y := sum_y / f64(n_valid)
	sxx, sxy: f64
	for p in points {
		if math.is_nan(p.x) || math.is_inf(p.x, 0) || math.is_nan(p.y) || math.is_inf(p.y, 0) {
			continue
		}
		dx := f64(p.x) - mean_x
		dy := f64(p.y) - mean_y
		sxx += dx * dx
		sxy += dx * dy
	}
	if sxx <= 1e-12 {
		return 0, 0, false
	}
	m := sxy / sxx
	b := mean_y - m * mean_x
	return f32(m), f32(b), true
}

// scatter_chart draws a dot per point; the dot axes map the extremes onto the
// plot's edges.
scatter_chart :: proc(cx: ^core.Context, points: []Scatter_Point, opts: Scatter_Options = {}, loc := #caller_location) -> (res: Scatter_Chart) {
	res.hover.index = -1
	res.clicked_index = -1
	res.key_index = -1
	if len(points) == 0 {
		return
	}
	the := cx.theme
	height := opts.height_dip > 0 ? opts.height_dip : 180
	radius := opts.radius > 0 ? opts.radius : 3
	color := opts.color
	if color.a <= 0 {
		color = the.colors.primary
	}
	lo_x, hi_x := opts.x_min, opts.x_max
	if hi_x <= lo_x {
		lo_x, hi_x = points[0].x, points[0].x
		for p in points[1:] {
			lo_x = min(lo_x, p.x)
			hi_x = max(hi_x, p.x)
		}
		if hi_x == lo_x {
			hi_x = lo_x + 1
		}
	}
	lo_y, hi_y := opts.y_min, opts.y_max
	if hi_y <= lo_y {
		lo_y, hi_y = points[0].y, points[0].y
		for p in points[1:] {
			lo_y = min(lo_y, p.y)
			hi_y = max(hi_y, p.y)
		}
		if hi_y == lo_y {
			hi_y = lo_y + 1
		}
	}
	res.x_min = lo_x
	res.x_max = hi_x
	res.y_min = lo_y
	res.y_max = hi_y
	res.trend_slope, res.trend_intercept, res.trend_valid = scatter_fit_trendline(points)

	box, rect, ready := chart_begin(cx, "scatter-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		res.inner = {x0, y0, x1, y1}
		span_x := max(hi_x - lo_x, 0.0001)
		span_y := max(hi_y - lo_y, 0.0001)
		// Grid lines come out of the line budget; the dots spend the rest.
		grids := min(max(1, opts.grid_lines > 0 ? opts.grid_lines : 4), 20)
		grid_color := the.colors.border
		yd := opts.y_decimals > 0 ? opts.y_decimals : opts.decimals
		xd := opts.x_decimals > 0 ? opts.x_decimals : opts.decimals
		ys_scale := opts.y_scale > 0 ? opts.y_scale : 1
		xs_scale := opts.x_scale > 0 ? opts.x_scale : 1
		y_tv: [TICK_MAX]f64
		ny := chart_ticks(f64(lo_y), f64(hi_y), grids, y_tv[:])
		for i in 0 ..< ny {
			frac := clamp((f32(y_tv[i]) - lo_y) / span_y, 0, 1)
			yy := y1 - (y1 - y0) * frac
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
			chart_y_label(cx, rect, x0 - 6, yy, fmt.tprintf("%.*f%s", yd, f32(y_tv[i]) * ys_scale, opts.y_label_suffix), uintptr(i), loc)
		}
		x_tv: [TICK_MAX]f64
		nx := chart_ticks(f64(lo_x), f64(hi_x), grids, x_tv[:])
		for i in 0 ..< nx {
			frac := clamp((f32(x_tv[i]) - lo_x) / span_x, 0, 1)
			xx := x0 + (x1 - x0) * frac
			slot := (x1 - x0) / f32(max(grids, 1))
			chart_x_label(cx, rect, xx - slot * 0.5, y1 + 6, slot, fmt.tprintf("%.*f%s", xd, f32(x_tv[i]) * xs_scale, opts.x_label_suffix), uintptr(i) + 300, loc)
		}

		// Trendline clipped to [lo_x, hi_x] x [lo_y, hi_y]
		if opts.trendline && res.trend_valid {
			tx_dx := f64(hi_x - lo_x)
			ty_start := f64(res.trend_slope) * f64(lo_x) + f64(res.trend_intercept)
			ty_dy := f64(res.trend_slope) * tx_dx
			t0, t1 := f64(0), f64(1)
			clip_y := true
			if abs(ty_dy) < 1e-12 {
				if ty_start < f64(lo_y) || ty_start > f64(hi_y) {
					clip_y = false
				}
			} else {
				ta := (f64(lo_y) - ty_start) / ty_dy
				tb := (f64(hi_y) - ty_start) / ty_dy
				if ta > tb {
					ta, tb = tb, ta
				}
				t0 = max(t0, ta)
				t1 = min(t1, tb)
				if t0 > t1 {
					clip_y = false
				}
			}
			if clip_y {
				cx0 := f32(f64(lo_x) + t0 * tx_dx)
				cy0 := f32(ty_start + t0 * ty_dy)
				cx1 := f32(f64(lo_x) + t1 * tx_dx)
				cy1 := f32(ty_start + t1 * ty_dy)
				px0 := x0 + clamp((cx0 - lo_x) / span_x, 0, 1) * (x1 - x0)
				py0 := y1 - clamp((cy0 - lo_y) / span_y, 0, 1) * (y1 - y0)
				px1 := x0 + clamp((cx1 - lo_x) / span_x, 0, 1) * (x1 - x0)
				py1 := y1 - clamp((cy1 - lo_y) / span_y, 0, 1) * (y1 - y0)
				tcolor := opts.trendline_color.a > 0 ? opts.trendline_color : the.colors.fg_muted
				_ = core.draw_line(cx, {px0 - rect[0], py0 - rect[1]}, {px1 - rect[0], py1 - rect[1]}, 1.5, tcolor, loc)
			}
		}

		cur_sel := opts.selected_index > 0 && opts.selected_index <= len(points) ? opts.selected_index - 1 : -1
		key_res := chart_keyboard_select(cx, box.id, len(points), cur_sel)
		res.key_index = key_res.index
		res.key_changed = key_res.changed
		active_sel := key_res.changed ? key_res.index : cur_sel

		count := min(len(points), SCATTER_MAX_DOTS)
		hover_on := opts.hover || opts.tooltip
		mouse := chart_mouse(cx)
		hit_radius := radius + 6
		best_dist := f32(1e30)
		sel_drawn := false
		for i in 0 ..< count {
			// Integer stride keeps the last point (the highest index) selected.
			at := count > 1 ? i * (len(points) - 1) / (count - 1) : 0
			if at == active_sel {
				sel_drawn = true
			}
			p := points[at]
			px := x0 + clamp((p.x - lo_x) / span_x, 0, 1) * (x1 - x0)
			py := y1 - clamp((p.y - lo_y) / span_y, 0, 1) * (y1 - y0)
			dot_color := scatter_point_color(p, color, opts.colors)
			fill := dot_color
			if opts.dot_alpha > 0 {
				fill[3] = dot_color[3] * opts.dot_alpha
			}
			if core.draw_circle(cx, {px - rect[0], py - rect[1]}, radius, fill, loc) != nil {
				res.drawn += 1
			}
			if opts.dot_border > 0 {
				_ = core.draw_ring(cx, {px - rect[0], py - rect[1]}, radius, opts.dot_border, dot_color, loc)
			}
			if hover_on {
				dx := mouse[0] - px
				dy := mouse[1] - py
				d := dx * dx + dy * dy
				if d <= hit_radius * hit_radius && d < best_dist {
					best_dist = d
					res.hover = {index = at, kind = .Point, ok = true}
				}
			}
		}

		if active_sel >= 0 && active_sel < len(points) {
			sp := points[active_sel]
			sx := x0 + clamp((sp.x - lo_x) / span_x, 0, 1) * (x1 - x0)
			sy := y1 - clamp((sp.y - lo_y) / span_y, 0, 1) * (y1 - y0)
			pad := radius + 4
			res.selected_rect = {sx - pad, sy - pad, sx + pad, sy + pad}
			chart_hover_rect(cx, {sx - pad - rect[0], sy - pad - rect[1], sx + pad - rect[0], sy + pad - rect[1]}, color, loc)
			if !sel_drawn {
				dot_color := scatter_point_color(sp, color, opts.colors)
				_ = core.draw_circle(cx, {sx - rect[0], sy - rect[1]}, radius + 1.5, dot_color, loc)
			}
		}

		ch_idx := res.hover.ok ? res.hover.index : active_sel
		if opts.crosshair && ch_idx >= 0 && ch_idx < len(points) {
			cp := points[ch_idx]
			cx_px := x0 + clamp((cp.x - lo_x) / span_x, 0, 1) * (x1 - x0)
			cy_px := y1 - clamp((cp.y - lo_y) / span_y, 0, 1) * (y1 - y0)
			_ = core.draw_line(cx, {cx_px - rect[0], y0 - rect[1]}, {cx_px - rect[0], y1 - rect[1]}, 1, grid_color, loc)
			_ = core.draw_line(cx, {x0 - rect[0], cy_px - rect[1]}, {x1 - rect[0], cy_px - rect[1]}, 1, grid_color, loc)
		}

		if opts.tooltip && (res.hover.ok || (cx.win.focus_id == box.id && active_sel >= 0)) {
			tip_idx := res.hover.ok ? res.hover.index : active_sel
			p := points[tip_idx]
			tip_at := mouse
			if !res.hover.ok {
				sx := x0 + clamp((p.x - lo_x) / span_x, 0, 1) * (x1 - x0)
				sy := y1 - clamp((p.y - lo_y) / span_y, 0, 1) * (y1 - y0)
				tip_at = {sx, sy}
			}
			lines := []string{
				fmt.tprintf("x: %.*f", opts.decimals, p.x),
				fmt.tprintf("y: %.*f", opts.decimals, p.y),
			}
			chart_tooltip(cx, rect, tip_at, p.label, lines, opts.salt + 900, loc)
		}

		if core.was_clicked(cx, box.id) > 0 {
			best_click := -1
			best_cd := f32(1e30)
			for i in 0 ..< count {
				at := count > 1 ? i * (len(points) - 1) / (count - 1) : 0
				p := points[at]
				px := x0 + clamp((p.x - lo_x) / span_x, 0, 1) * (x1 - x0)
				py := y1 - clamp((p.y - lo_y) / span_y, 0, 1) * (y1 - y0)
				dx := mouse[0] - px
				dy := mouse[1] - py
				d := dx * dx + dy * dy
				if d <= hit_radius * hit_radius && d < best_cd {
					best_cd = d
					best_click = at
				}
			}
			if best_click >= 0 {
				res.clicked_index = best_click
			}
		}

		a11y_val := ""
		if active_sel >= 0 && active_sel < len(points) {
			p := points[active_sel]
			a11y_val = p.label != "" ? fmt.tprintf("%s: (%.*f, %.*f)", p.label, opts.decimals, p.x, opts.decimals, p.y) : fmt.tprintf("(%.*f, %.*f)", opts.decimals, p.x, opts.decimals, p.y)
		}
		chart_a11y_update(cx, box.id, "Scatter chart", a11y_val, key_res.changed)
	}
	core.pop_box(cx)
	return
}
