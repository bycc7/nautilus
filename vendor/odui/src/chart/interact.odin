package odui_chart

import "core:math"

import core "odui:core"

// odui:chart — interaction: hit testing, hover reporting and the tooltip.
//
// The hit tests are pure: they take the plot rectangle a chart already reports
// (`Bar_Chart.plot`, `Donut_Chart.plot`) and an absolute DIP mouse position, and
// return the item under it. Drawing is separate: `chart_tooltip` paints the
// surface box, `chart_hover_rect` the selection halo. A caller that wants
// interaction flips `hover`/`tooltip` in the chart options and owns the
// selected index; the chart reports what the pointer is over and what was
// clicked, and never stores anything itself.

// Chart_Hit_Kind says what an item is, so a caller can render the right tooltip.
TAU :: f64(math.PI * 2)

// Chart_Hit_Kind says what an item is, so a caller can render the right tooltip.
Chart_Hit_Kind :: enum u8 { None, Band, Point, Slice }

// Hit_Result is one hit test's answer; `ok` is false when nothing was hit.
Hit_Result :: struct {
	index:  int, // item index in the caller's array
	series: int, // series index for point hits, 0 otherwise
	kind:   Chart_Hit_Kind,
	ok:     bool,
}

// chart_hit_band tests a band layout (bar charts): the plot's inner width is
// split into `count` equal slots and the slot under the mouse wins.
chart_hit_band :: proc(plot: [4]f32, count: int, mouse: [2]f32) -> (h: Hit_Result) {
	h.index = -1
	if count <= 0 || plot[2] <= plot[0] || plot[3] <= plot[1] {
		return
	}
	x0 := plot[0] + CHART_PAD_LEFT
	x1 := plot[2] - CHART_PAD_RIGHT
	y0 := plot[1] + CHART_PAD_TOP
	y1 := plot[3] - CHART_PAD_BOTTOM
	if mouse[0] < x0 || mouse[0] >= x1 || mouse[1] < y0 || mouse[1] > y1 {
		return
	}
	slot := (x1 - x0) / f32(count)
	i := int((mouse[0] - x0) / slot)
	if i < 0 || i >= count {
		return
	}
	return {index = i, kind = .Band, ok = true}
}

// chart_band_rect is the rect one band covers inside the plot (its slot, full
// plot height), which is what a selection halo or a hit-test debug view wants.
chart_band_rect :: proc(plot: [4]f32, count, index: int) -> (r: [4]f32) {
	if count <= 0 || index < 0 || index >= count {
		return
	}
	x0 := plot[0] + CHART_PAD_LEFT
	x1 := plot[2] - CHART_PAD_RIGHT
	slot := (x1 - x0) / f32(count)
	r = {x0 + slot * f32(index), plot[1] + CHART_PAD_TOP, x0 + slot * f32(index + 1), plot[3] - CHART_PAD_BOTTOM}
	return
}

// chart_hit_points tests a line/scatter layout: the nearest of `points` samples
// (evenly spaced along the plot) within `radius` DIP, else nothing. `series` is
// reported back untouched so a caller with several series knows which one it
// asked about.
chart_hit_points :: proc(plot: [4]f32, points: int, mouse: [2]f32, radius: f32, series: int = 0) -> (h: Hit_Result) {
	h.index = -1
	h.series = series
	if points <= 0 || plot[2] <= plot[0] {
		return
	}
	x0 := plot[0] + CHART_PAD_LEFT
	x1 := plot[2] - CHART_PAD_RIGHT
	y0 := plot[1] + CHART_PAD_TOP
	y1 := plot[3] - CHART_PAD_BOTTOM
	if mouse[1] < y0 - radius || mouse[1] > y1 + radius {
		return
	}
	dx := points > 1 ? (x1 - x0) / f32(points - 1) : 0
	best := -1
	best_dx := radius
	for i in 0 ..< points {
		d := abs(mouse[0] - (x0 + dx * f32(i)))
		if d <= best_dx {
			best = i
			best_dx = d
		}
	}
	if best < 0 {
		return
	}
	return {index = best, series = series, kind = .Point, ok = true}
}

// chart_hit_donut tests a donut: the ring at `radius` with `thickness`, slices
// sweeping clockwise from `start_angle` (0 = 12 o'clock) in proportion to their
// values. A zero total or a pointer outside the ring misses.
chart_hit_donut :: proc(center: [2]f32, radius, thickness: f32, mouse: [2]f32, values: []f32, start_angle: f32) -> (h: Hit_Result) {
	h.index = -1
	total: f32
	for v in values {
		if v > 0 {
			total += v
		}
	}
	if total <= 0 || thickness <= 0 {
		return
	}
	dx := mouse[0] - center[0]
	dy := mouse[1] - center[1]
	dist := f32(math.sqrt(f64(dx * dx + dy * dy)))
	inner := max(0, radius - thickness * 0.5)
	outer := radius + thickness * 0.5
	if dist < inner || dist > outer {
		return
	}
	// atan2 on the y-down grid: 0 = +x, increasing clockwise.
	angle := math.atan2(f64(dy), f64(dx)) - f64(start_angle) + math.PI * 0.5 // TAU below
	for angle < 0 {
		angle += TAU
	}
	for angle >= TAU {
		angle -= TAU
	}
	acc: f64
	for v, i in values {
		if v <= 0 {
			continue
		}
		span := f64(v / total) * TAU
		if angle >= acc && angle < acc + span {
			return {index = i, kind = .Slice, ok = true}
		}
		acc += span
	}
	return
}

// chart_hover_rect paints the selection halo behind one item: a translucent
// accent rectangle, no floating slot, so a chart can hold it plus its marks.
chart_hover_rect :: proc(cx: ^core.Context, rect: [4]f32, color: [4]f32, loc := #caller_location) {
	_ = core.draw_rect(cx, rect, {color[0], color[1], color[2], min(color[3], 0.22)}, 3, loc)
}

// chart_tooltip paints the hover card: a surface panel with a title and up to
// four caption lines, anchored above `at` and pulled inside `chart_rect` so it
// never leaves the chart. Boxes only, no floating slot.
chart_tooltip :: proc(
	cx: ^core.Context,
	chart_rect: [4]f32,
	at: [2]f32,
	title: string,
	lines: []string,
	salt: uintptr = 0,
	loc := #caller_location,
) {
	the := cx.theme
	if title == "" && len(lines) == 0 {
		return
	}
	w: f32 = 128
	h: f32 = 12 + 16 + f32(min(len(lines), 4)) * 14
	x := at[0] - w * 0.5
	y := at[1] - h - 8
	// Keep the card inside the chart: pull it in from either edge.
	x = clamp(x, chart_rect[0] + 4, max(chart_rect[0] + 4, chart_rect[2] - w - 4))
	if y < chart_rect[1] + 4 {
		y = min(at[1] + 12, chart_rect[3] - h - 4) // below the pointer instead
	}
	if b := core.push_box(cx, {
		label        = "chart-tooltip",
		salt         = salt,
		flags        = {.Floating, .Draw_Bg, .Draw_Border, .Clip},
		layout_axis  = .Vertical,
		size_spec    = {core.size_fixed(w), core.SIZE_CHILDREN},
		padding      = {8, 6, 8, 6},
		gap          = 2,
		float_anchor = .Parent_Top_Left,
		float_offset = {x - chart_rect[0], y - chart_rect[1]},
		style        = {
			bg_color     = the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc); b != nil {
		_ = core.label(cx, title, .Body)
		for line, i in lines {
			if i >= 4 {
				break
			}
			_ = core.label(cx, line, .Caption)
		}
		core.pop_box(cx)
	}
}

// Keyboard_Select_Result reports the updated 0-based selection (-1 = none) and
// whether keyboard input changed it this frame.
Keyboard_Select_Result :: struct {
	index:   int,
	changed: bool,
}

// chart_keyboard_select handles Left/Right/Home/End/Escape for a focused chart
// box, removing only the consumed key chords without setting cx.input.consumed.
chart_keyboard_select :: proc(
	cx: ^core.Context,
	box_id: core.Box_ID,
	count: int,
	current_index: int,
) -> Keyboard_Select_Result {
	if cx == nil || cx.win == nil || box_id == 0 || cx.win.focus_id != box_id || cx.input.consumed || count <= 0 {
		return {index = current_index, changed = false}
	}
	idx := current_index
	i := 0
	for i < cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			i += 1
			continue
		}
		consume := false
		switch chord.vk_code {
		case core.VK_LEFT:
			idx = idx < 0 ? count - 1 : max(0, idx - 1)
			consume = true
		case core.VK_RIGHT:
			idx = idx < 0 ? 0 : min(count - 1, idx + 1)
			consume = true
		case core.VK_HOME:
			idx = 0
			consume = true
		case core.VK_END:
			idx = count - 1
			consume = true
		case core.VK_ESCAPE:
			if idx >= 0 {
				idx = -1
				consume = true
			}
		}
		if consume {
			for j in i + 1 ..< cx.input.key_count {
				cx.input.key_chords[j - 1] = cx.input.key_chords[j]
			}
			cx.input.key_count -= 1
		} else {
			i += 1
		}
	}
	changed := idx != current_index
	if changed {
		cx.win.needs_redraw = true
	}
	return {index = idx, changed = changed}
}

// chart_a11y_update annotates a chart box as an Image node with its current
// value text and queues a live-region announcement when requested.
chart_a11y_update :: proc(
	cx: ^core.Context,
	box_id: core.Box_ID,
	name: string,
	value_text: string,
	announce: bool,
) {
	core.a11y_annotate_id(cx, box_id, .Image, name, value_text)
	if announce && value_text != "" {
		core.a11y_announce(cx, value_text)
	}
}
