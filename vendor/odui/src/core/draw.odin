package odui_core

// §12 (M9) / odui.md M9: immediate-mode drawing and hosted sub-views.
//
// Everything the frame draws is a Box; these helpers build the boxes for a
// caller that has a rectangle in mind rather than a layout to run. They are
// content, not layout: the box is floating (it does not push its siblings),
// placed at an offset from the parent's top-left, and drawn at that rect.
// Coordinates are DIP relative to the current parent's padding box: (0,0) is
// the inner edge of the parent's border. A flow child at the same offset sits
// one padding further in. One call per primitive means one batch entry, so a
// canvas of lines, rings and rects merges into the frame's own batch.

// box_from pushes a floating box at `rect` (DIP, parent-relative) sized to it.
// opts.flags, style, text and the rest are kept; only placement and size are
// overridden. The box stays open, so a caller can build children inside it;
// pop_box closes it (the draw_* helpers below do that immediately).
box_from :: proc(cx: ^Context, rect: [4]f32, #by_ptr opts: Box_Options, loc := #caller_location) -> ^Box {
	o := opts
	o.flags += {.Floating, .Canvas_Content}
	o.float_anchor = .Parent_Top_Left
	o.float_offset = {rect[0], rect[1]}
	w := max(0, rect[2] - rect[0])
	h := max(0, rect[3] - rect[1])
	o.size_spec = {size_fixed(w), size_fixed(h)}
	return push_box(cx, o, loc)
}

// Draw_From_View is the body of a hosted sub-view (draw_from).
Draw_From_View :: #type proc(cx: ^Context, data: rawptr)

// draw_from hosts `body` at `rect` (DIP, parent-relative): the body's own layout
// runs inside that rect and its primitives join this frame's batch. This is the
// DrawInstance/draw_primitives equivalent: no second frame, no second batch.
draw_from :: proc(
	cx: ^Context,
	rect: [4]f32,
	opts: Box_Options,
	body: Draw_From_View,
	data: rawptr,
	loc := #caller_location,
) -> ^Box {
	b := box_from(cx, rect, opts, loc)
	if b == nil {
		return nil
	}
	body(cx, data)
	pop_box(cx)
	return b
}

// draw_rect fills `rect` (DIP, parent-relative) with `color` and an optional
// corner radius. A zero-alpha color draws nothing.
draw_rect :: proc(cx: ^Context, rect: [4]f32, color: [4]f32, radius: f32 = 0, loc := #caller_location) -> ^Box {
	if color.a <= 0 || rect[2] <= rect[0] || rect[3] <= rect[1] {
		return nil
	}
	b := box_from(cx, rect, {
		flags = {.Draw_Bg},
		style = {bg_color = color, bg_color_end = {0, 0, 0, -1}, corner_radii = {radius, radius, radius, radius}},
	}, loc)
	pop_box(cx)
	return b
}

// draw_backdrop_blur paints a rounded "glass" surface: the renderer blurs the
// previously presented frame under `rect` (DIP, parent-relative) by `radius`
// DIP, then composites `tint` over it. `progressive` (0..1) strengthens the
// blur toward the rect's edges. `radius` 0 shows the backdrop unblurred.
// Backends without a backdrop filter fall back to the same translucent tint
// draw_rect would paint, so a caller never gets a black or missing surface.
// Consumes one floating slot.
draw_backdrop_blur :: proc(
	cx: ^Context,
	rect: [4]f32,
	radius: f32,
	tint: [4]f32,
	corner_radius: f32 = 0,
	progressive: f32 = 0,
	tone: [4]f32 = {},
	bezel_dip: f32 = 0,
	rim_strength: f32 = 0,
	mask_y: [2]f32 = {},
	hard_edge: bool = false,
	corner_radii: [4]f32 = {},
	loc := #caller_location,
) -> ^Box {
	if cx == nil || rect[2] <= rect[0] || rect[3] <= rect[1] || radius < 0 {
		return nil
	}
	has_tone := tone != ([4]f32{})
	has_mask := mask_y[1] > mask_y[0]
	if tint.a <= 0 && !has_tone && !has_mask && bezel_dip <= 0 && rim_strength <= 0 {
		return nil
	}
	supported := false
	if cx.win != nil && cx.win.backend != nil {
		if hook := cx.win.backend.backdrop_blur_supported; hook != nil {
			supported = hook(cx.win.backend.user_data)
		}
	}
	if !supported {
		if has_tone {
			// No backdrop filter: approximate the tone lift with a plain
			// white wash at the curve's low end.
			return draw_rect(cx, rect, {1, 1, 1, clamp(tone.x, 0, 1)}, corner_radius, loc)
		}
		if has_mask && tint.a <= 0 {
			return nil
		}
		return draw_rect(cx, rect, tint, corner_radius, loc)
	}
	radii := corner_radii != ([4]f32{}) ? corner_radii : [4]f32{corner_radius, corner_radius, corner_radius, corner_radius}
	b := box_from(cx, rect, {
		style = {
			bg_color     = tint,
			corner_radii = radii,
		},
	}, loc)
	if b != nil {
		// push_box quantizes every other length into physical px; the shader's
		// radius is physical px too, so convert it once here.
		scale := max(cx.dpi_scale, 0.01)
		b.backdrop_blur = true
		b.backdrop_radius = radius * scale
		b.backdrop_progressive = clamp(progressive, 0, 1)
		b.backdrop_tone = tone
		b.backdrop_glass_bezel = max(bezel_dip, 0) * scale
		b.backdrop_glass_rim = max(rim_strength, 0)
		b.backdrop_mask_y = mask_y
		b.backdrop_hard_edge = hard_edge
	}
	pop_box(cx)
	return b
}

// draw_line strokes the capsule from `a` to `b` (DIP, parent-relative) with
// `width` and round caps.
draw_line :: proc(cx: ^Context, a: [2]f32, b: [2]f32, width: f32, color: [4]f32, loc := #caller_location) -> ^Box {
	if color.a <= 0 || width <= 0 {
		return nil
	}
	hw := width * 0.5
	pmin := [2]f32{min(a[0], b[0]) - hw, min(a[1], b[1]) - hw}
	pmax := [2]f32{max(a[0], b[0]) + hw, max(a[1], b[1]) + hw}
	b := box_from(cx, {pmin[0], pmin[1], pmax[0], pmax[1]}, {
		flags = {},
		shape = .Line,
		// shape coordinates are the box's local px, written by push_box in DIP.
		shape_a = {a[0] - pmin[0], a[1] - pmin[1]},
		shape_b = {b[0] - pmin[0], b[1] - pmin[1]},
		shape_r = hw,
		style = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}

// draw_circle fills the disc centred at `center` with `radius`.
draw_circle :: proc(cx: ^Context, center: [2]f32, radius: f32, color: [4]f32, loc := #caller_location) -> ^Box {
	if color.a <= 0 || radius <= 0 {
		return nil
	}
	// A ring of centre radius 0 and half width `radius` is the disc.
	b := box_from(cx, {center[0] - radius, center[1] - radius, center[0] + radius, center[1] + radius}, {
		flags = {},
		shape = .Ring,
		shape_a = {radius, radius},
		shape_c = {0, 0},
		shape_r = radius,
		shape_t = {0, 0},
		style = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}

// draw_ring strokes the circle of radius `radius` with width `width`.
draw_ring :: proc(cx: ^Context, center: [2]f32, radius: f32, width: f32, color: [4]f32, loc := #caller_location) -> ^Box {
	if color.a <= 0 || width <= 0 {
		return nil
	}
	hw := width * 0.5
	outer := radius + hw
	b := box_from(cx, {center[0] - outer, center[1] - outer, center[0] + outer, center[1] + outer}, {
		flags = {},
		shape = .Ring,
		shape_a = {outer, outer},
		shape_c = {radius, 0},
		shape_r = hw,
		style = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}

// draw_arc strokes the arc of `radius` from `start` to `end` radians (0 = right,
// clockwise on the y-down grid) with `width`. Equal angles draw the full circle.
draw_arc :: proc(
	cx: ^Context,
	center: [2]f32,
	radius: f32,
	start, end: f32,
	width: f32,
	color: [4]f32,
	loc := #caller_location,
) -> ^Box {
	if color.a <= 0 || width <= 0 {
		return nil
	}
	hw := width * 0.5
	outer := radius + hw
	b := box_from(cx, {center[0] - outer, center[1] - outer, center[0] + outer, center[1] + outer}, {
		flags = {},
		shape = .Ring,
		shape_a = {outer, outer},
		shape_c = {radius, 0},
		shape_r = hw,
		shape_t = {start, end},
		style = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}

// draw_band fills the area between two polylines of equal length (DIP,
// parent-relative). Like draw_polyline it spends ONE floating slot for the
// whole band: the box expands into one solid column primitive per sample pair,
// which is what area charts and stacked series need inside the 40-slot budget.
draw_band :: proc(
	cx: ^Context,
	hi: [][2]f32,
	lo: [][2]f32,
	color: [4]f32,
	loc := #caller_location,
) -> ^Box {
	n := min(len(hi), len(lo))
	if color.a <= 0 || n < 2 {
		return nil
	}
	pmin := hi[0]
	pmax := hi[0]
	for i in 0 ..< n {
		for p in ([] [2]f32{hi[i], lo[i]}) {
			pmin[0] = min(pmin[0], p[0])
			pmin[1] = min(pmin[1], p[1])
			pmax[0] = max(pmax[0], p[0])
			pmax[1] = max(pmax[1], p[1])
		}
	}
	dpi := max(cx.dpi_scale, 0.01)
	hs := make([][2]f32, n, context.temp_allocator)
	ls := make([][2]f32, n, context.temp_allocator)
	for i in 0 ..< n {
		hs[i] = {(hi[i][0] - pmin[0]) * dpi, (hi[i][1] - pmin[1]) * dpi}
		ls[i] = {(lo[i][0] - pmin[0]) * dpi, (lo[i][1] - pmin[1]) * dpi}
	}
	b := box_from(cx, {pmin[0], pmin[1], pmax[0], pmax[1]}, {
		flags      = {},
		shape      = .Band,
		shape_pts  = hs,
		shape_pts2 = ls,
		style      = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}

// draw_polyline strokes a multi-segment polyline (DIP, parent-relative) using
// a single floating Box that emits N-1 Line primitives directly into the Scene.
// Unlike calling draw_line in a loop, this consumes only 1 floating slot even
// for thousands of points (histograms, waveforms, charts).
draw_polyline :: proc(
	cx: ^Context,
	pts: [][2]f32,
	width: f32,
	color: [4]f32,
	closed: bool = false,
	loc := #caller_location,
) -> ^Box {
	if color.a <= 0 || width <= 0 || len(pts) < 2 {
		return nil
	}
	hw := width * 0.5
	pmin := pts[0]
	pmax := pts[0]
	for p in pts[1:] {
		pmin[0] = min(pmin[0], p[0])
		pmin[1] = min(pmin[1], p[1])
		pmax[0] = max(pmax[0], p[0])
		pmax[1] = max(pmax[1], p[1])
	}
	pmin = {pmin[0] - hw, pmin[1] - hw}
	pmax = {pmax[0] + hw, pmax[1] + hw}
	count := len(pts) + (closed ? 1 : 0)
	local := make([][2]f32, count, context.temp_allocator)
	dpi := max(cx.dpi_scale, 0.01)
	for p, i in pts {
		local[i] = {(p[0] - pmin[0]) * dpi, (p[1] - pmin[1]) * dpi}
	}
	if closed {
		local[len(pts)] = local[0]
	}
	b := box_from(cx, {pmin[0], pmin[1], pmax[0], pmax[1]}, {
		flags     = {},
		shape     = .Polyline,
		shape_r   = hw * dpi,
		shape_pts = local,
		style     = {text_color = color},
	}, loc)
	pop_box(cx)
	return b
}
