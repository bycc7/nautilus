package odui_chart

// odui:chart — the log-scale bar chart: latency-style data that spans orders of
// magnitude, where a linear axis would flatten everything below the peak.
//
// Heights are linear in log10(value), the axis is made of decades (10^k grid
// lines), and non-positive values cannot be placed on a log scale, so they are
// skipped and reported. Same contract as the other charts: caller-owned data,
// geometry from the box's previous-frame rect, zero allocation.

import "core:fmt"
import "core:math"

import core "odui:core"

CHART_LN10 :: f32(2.302585092994046)
LOG_MAX_DECADES :: 8

@(private)
chart_log10 :: proc(v: f32) -> f32 {
	return f32(math.ln(f64(max(v, 0.0000001)))) / CHART_LN10
}

// Log_Bar_Options configures log_bar_chart.
Log_Bar_Options :: struct {
	width_dip:       f32, // 0 = fill the parent
	height_dip:      f32, // 0 = 180
	gap_dip:         f32, // between bars, 0 = 8
	radius:          f32, // 0 = 3
	decimals:        int, // digits in the decade captions
	color:           [4]f32, // zero = the theme's primary
	hover:           bool, // report the hovered bar in `res.hover`
	tooltip:         bool, // paint a hover card (implies `hover`)
	focusable:       bool, // allow keyboard focus & selection
	selected_index:  int, // 1-based externally controlled selection; 0 = none
	anim_time_s:     f32, // caller-owned elapsed time of the growth
	anim_duration_s: f32, // growth length in seconds; 0 = no animation
	salt:            uintptr,
}

// Log_Chart reports the painted area; `decades` counts the grid lines the axis
// could hold (a range wider than LOG_MAX_DECADES is labelled at its ends only).
Log_Chart :: struct {
	plot:          [4]f32,
	floor:         f32, // 10^k at the axis bottom
	ceiling:       f32, // 10^k at the axis top
	bars:          int, // bars painted (non-positive values are skipped)
	decades:       int,
	skipped:       int,
	hover:         Hit_Result,
	clicked_index: int, // 0-based bar clicked this frame, or -1
	selected_rect: [4]f32, // the halo of item selected_index - 1; zero when none
	anim_progress: f32, // eased 0..1 growth this frame; 1 when not animating
	key_index:     int, // updated 0-based selection from keyboard navigation (-1 = none)
	key_changed:   bool, // true when keyboard navigation changed selection this frame
}

// log_bar_chart draws vertical bars on a base-10 logarithmic value axis. Values
// must be positive; zero and negative ones are skipped and counted in `skipped`.
log_bar_chart :: proc(cx: ^core.Context, items: []Bar_Item, opts: Log_Bar_Options = {}, loc := #caller_location) -> (res: Log_Chart) {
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
	lo := max(f32)
	hi: f32
	for item in items {
		if !(item.value > 0) {
			res.skipped += 1
			continue
		}
		lo = min(lo, item.value)
		hi = max(hi, item.value)
	}
	if hi <= 0 {
		return
	}
	// Decades: floor down from the smallest, up from the largest.
	exp_lo := int(math.floor(f64(chart_log10(lo))))
	exp_hi := int(math.ceil(f64(chart_log10(hi))))
	if exp_hi <= exp_lo {
		exp_hi = exp_lo + 1
	}
	res.floor = f32(math.pow(f64(10), f64(exp_lo)))
	res.ceiling = f32(math.pow(f64(10), f64(exp_hi)))
	res.decades = exp_hi - exp_lo
	span := chart_log10(res.ceiling) - chart_log10(res.floor)

	box, rect, ready := chart_begin(cx, "log-bar-chart", opts.width_dip, height, opts.salt, loc, opts.hover || opts.tooltip || opts.focusable)
	if box == nil {
		return
	}
	res.plot = rect
	if ready && span > 0 {
		x0 := rect[0] + CHART_PAD_LEFT
		x1 := rect[2] - CHART_PAD_RIGHT
		y0 := rect[1] + CHART_PAD_TOP
		y1 := rect[3] - CHART_PAD_BOTTOM
		grid_color := the.colors.border
		// One grid line per decade; a range wider than the cap labels the ends only.
		for d in 0 ..= res.decades {
			if res.decades > LOG_MAX_DECADES && d != 0 && d != res.decades {
				continue
			}
			yy := y1 - (y1 - y0) * f32(d) / f32(res.decades)
			chart_grid_line(cx, {rect[0], rect[1]}, x0, x1, yy, grid_color, loc)
			value := f32(math.pow(f64(10), f64(exp_lo + d)))
			chart_y_label(cx, rect, x0 - 6, yy, fmt_decade(value, opts.decimals), uintptr(d), loc)
		}
		anim := res.anim_progress
		slot := (x1 - x0) / f32(len(items))
		bar_w := max(1, slot - gap)
		for item, i in items {
			bx := x0 + slot * f32(i) + gap * 0.5
			if !(item.value > 0) {
				if item.label != "" {
					chart_x_label(cx, rect, x0 + slot * f32(i), y1 + 4, slot, item.label, uintptr(i), loc)
				}
				continue
			}
			frac := clamp((chart_log10(item.value) - chart_log10(res.floor)) / span, 0, 1)
			h := frac * (y1 - y0) * anim
			if h > 0 {
				_ = core.draw_rect(cx, {bx - rect[0], y1 - h - rect[1], bx + bar_w - rect[0], y1 - rect[1]}, color, radius, loc)
				res.bars += 1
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
		chart_a11y_update(cx, box.id, "Log bar chart", a11y_val, key_res.changed)
	}
	core.pop_box(cx)
	return
}

// fmt_decade prints a power-of-ten axis caption: 1, 10, 100, then 1e4 and up.
@(private)
fmt_decade :: proc(v: f32, decimals: int) -> string {
	if v < 10000 {
		return decimals > 0 ? fmt.tprintf("%.*f", decimals, v) : fmt.tprintf("%d", int(v))
	}
	return fmt.tprintf("1e%d", int(math.round(f64(chart_log10(v)))))
}
