package odui_core

// §7 (M8) / M9: vector symbols, built-in and registered.
//
// An icon is a set of strokes on a 24x24 grid (stroke 2, round caps and
// joins): open polylines and circular arcs. It is rasterized into an R8
// coverage bitmap, coverage = clamp(0.5 + w - d, 0, 1), where w is the half
// stroke width in pixels and d the pixel-centre distance to the nearest
// stroke centreline (for an arc, to the ring, so its hole stays empty).
// Analytic AA, no third-party dependency, deterministic across platforms.
//
// The ids are stored in the glyph atlas under ICON_FONT_ID, so icons share the
// glyph LRU, the reencode protocol and the Glyph_R8 primitive (same batch, same
// tint path). Keep the ids stable: they are part of the atlas key. New
// built-ins are appended to Icon; custom icons get their id from
// icon_register at ICON_CUSTOM_BASE and go through the same key.

import "core:math"

ICON_GRID :: f32(24)
ICON_STROKE :: f32(2)
ICON_FONT_ID :: u16(0xFFF0) // far above MAX_FONTS, so it can never collide
ICON_CUSTOM_BASE :: u16(512) // id of the first icon_register slot
MAX_CUSTOM_ICONS :: 64

Icon :: enum u16 {
	None = 0,
	Check,
	Close,
	Chevron_Down,
	Chevron_Right,
	Minus,
	Plus,
	// M9: appended after the M8 ids, which are atlas keys. Never reorder.
	Chevron_Up,
	Chevron_Left,
	Arrow_Up,
	Arrow_Down,
	Arrow_Left,
	Arrow_Right,
	Search,
	Circle,
	Circle_Dot,
	Triangle_Down,
	Info,
	Warning,
	X_Circle,
	Check_Circle,
	Folder,
	File,
	Eye,
	Eye_Off,
	Lock,
	Copy,
	Refresh_Cw,
	Star,
	Dot,
	Star_Fill,
}

MAX_ICON_PTS :: 12 // per polyline; Star needs 11
MAX_ICON_POLYS :: 20 // per shape; four rounded cards need 16
MAX_ICON_ARCS :: 20 // per shape; four rounded cards need 16

// Icon_Polyline is an open polyline in grid units. `fill` closes the polygon
// and fills it (a filled Star_Fill) instead of stroking its outline.
Icon_Polyline :: struct {
	pts:   [MAX_ICON_PTS][2]f32,
	count: int, // points used; 1 draws a round dot of the stroke width
	fill:  bool,
}

// Icon_Arc is a circular arc in grid units. Angles are in radians on the
// y-down grid, increasing clockwise: 0 = right, π/2 = down, π = left,
// 3π/2 = up. The arc runs from a0 to a1; equal angles draw the full circle.
Icon_Arc :: struct {
	cx, cy, r: f32,
	a0, a1:    f32,
}

// Icon_Shape describes one symbol as plain strokes; the nearest stroke wins
// where they overlap. It owns its points, so it is a value that can be copied
// into the registry by icon_register. `stroke` overrides ICON_STROKE for the
// whole shape, in grid units (0 = ICON_STROKE).
Icon_Shape :: struct {
	polys:     [MAX_ICON_POLYS]Icon_Polyline,
	poly_count: int,
	arcs:      [MAX_ICON_ARCS]Icon_Arc,
	arc_count: int,
	stroke:    f32,
}

check_pts := [3][2]f32{{5, 12}, {10, 17}, {19, 7}}
close_a := [2][2]f32{{6, 6}, {18, 18}}
close_b := [2][2]f32{{18, 6}, {6, 18}}
chevron_down_pts := [3][2]f32{{6, 9}, {12, 15}, {18, 9}}
chevron_right_pts := [3][2]f32{{9, 6}, {15, 12}, {9, 18}}
minus_pts := [2][2]f32{{5, 12}, {19, 12}}
plus_v_pts := [2][2]f32{{12, 5}, {12, 19}}
// Five-point star, apex up, closed: MyGo's starPath fractions of the square —
// centre (12, 12 + 0.96), outer radius 11.52 (0.48 of the side), inner 4.8
// (0.2). Both the stroked Star and the filled Star_Fill use these points.
star_pts := [11][2]f32{
	{12, 1.44}, {14.821, 9.077}, {22.956, 9.4}, {16.565, 14.443}, {18.772, 22.28},
	{12, 17.76}, {5.228, 22.28}, {7.435, 14.443}, {1.044, 9.4}, {9.179, 9.077},
	{12, 1.44},
}

// ICON_STAR_STROKE renders MyGo's 1.2 px empty-star stroke at the rating's
// 17.5 DIP star box (1.2 * grid / 17.5, in grid units).
ICON_STAR_STROKE :: f32(1.2 * ICON_GRID / 17.5)

// Eye: two arcs of radius ICON_EYE_R through the corners (4,12), (20,12) and
// the apexes (12,7) (upper, centre (12, 12+ICON_EYE_OFF)) and (12,17) (lower,
// centre (12, 12-ICON_EYE_OFF)). ICON_EYE_A is the angle of a corner seen
// from the centres, ICON_EYE_CUT_* where the 45-degree slash of Eye_Off
// crosses the upper and the lower arc; Eye_Off leaves ICON_EYE_GAP either
// side of the slash. All in radians.
ICON_EYE_R :: f32(8.9)
ICON_EYE_OFF :: f32(3.9)
ICON_EYE_A :: f32(0.4536)
ICON_EYE_CUT_UP :: f32(4.242)
ICON_EYE_CUT_LO :: f32(1.1004)
ICON_EYE_GAP :: f32(0.2)

icon_registry: [MAX_CUSTOM_ICONS]Icon_Shape
icon_registry_count: int

// icon_register copies `shape` into the package-wide registry and returns its
// Icon id, ICON_CUSTOM_BASE + slot, stable until icon_register_reset. A full
// registry returns .None. Call it on the UI thread.
icon_register :: proc(shape: Icon_Shape) -> Icon {
	if icon_registry_count >= MAX_CUSTOM_ICONS {
		return .None
	}
	slot := &icon_registry[icon_registry_count]
	slot^ = shape
	slot^.poly_count = clamp(slot^.poly_count, 0, MAX_ICON_POLYS)
	for pi in 0 ..< slot^.poly_count {
		slot^.polys[pi].count = clamp(slot^.polys[pi].count, 0, MAX_ICON_PTS)
	}
	slot^.arc_count = clamp(slot^.arc_count, 0, MAX_ICON_ARCS)
	icon_registry_count += 1
	return Icon(ICON_CUSTOM_BASE + u16(icon_registry_count - 1))
}

// icon_register_reset empties the registry, for tests.
icon_register_reset :: proc() {
	icon_registry_count = 0
}

icon_add_poly :: proc(s: ^Icon_Shape, pts: [][2]f32) {
	if s^.poly_count >= MAX_ICON_POLYS || len(pts) == 0 {
		return
	}
	p := &s^.polys[s^.poly_count]
	n := min(len(pts), MAX_ICON_PTS)
	for i in 0 ..< n {
		p.pts[i] = pts[i]
	}
	p.count = n
	s^.poly_count += 1
}

@(private)
icon_push_arc :: proc(s: ^Icon_Shape, arc: Icon_Arc) {
	if s^.arc_count >= MAX_ICON_ARCS {
		return
	}
	s^.arcs[s^.arc_count] = arc
	s^.arc_count += 1
}

// icon_add_arc appends a circular arc (centre, radius, angle span in radians;
// a 0,0 span is a full circle) to a shape being built.
icon_add_arc :: proc(s: ^Icon_Shape, cx, cy, r, a0, a1: f32) {
	icon_push_arc(s, {cx, cy, r, a0, a1})
}

// icon_add_rect appends a closed rectangle polyline to a shape being built.
icon_add_rect :: proc(s: ^Icon_Shape, x0, y0, x1, y1: f32) {
	icon_add_poly(s, [] [2]f32{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}, {x0, y0}})
}

// icon_add_round_rect appends a rounded rectangle (four straight edges plus
// four quarter arcs) to a shape being built.
icon_add_round_rect :: proc(s: ^Icon_Shape, x0, y0, x1, y1, r: f32) {
	icon_add_poly(s, [] [2]f32{{x0 + r, y0}, {x1 - r, y0}})
	icon_add_poly(s, [] [2]f32{{x1, y0 + r}, {x1, y1 - r}})
	icon_add_poly(s, [] [2]f32{{x1 - r, y1}, {x0 + r, y1}})
	icon_add_poly(s, [] [2]f32{{x0, y1 - r}, {x0, y0 + r}})
	icon_add_arc(s, x0 + r, y0 + r, r, math.PI, math.PI * 1.5)
	icon_add_arc(s, x1 - r, y0 + r, r, math.PI * 1.5, math.PI * 2)
	icon_add_arc(s, x1 - r, y1 - r, r, 0, math.PI * 0.5)
	icon_add_arc(s, x0 + r, y1 - r, r, math.PI * 0.5, math.PI)
}

@(private)
icon_shape :: proc(icon: Icon) -> Icon_Shape {
	if u16(icon) >= ICON_CUSTOM_BASE {
		slot := int(u16(icon)) - int(ICON_CUSTOM_BASE)
		if slot < icon_registry_count {
			return icon_registry[slot]
		}
		return {}
	}
	s: Icon_Shape
	switch icon {
	case .Check:
		icon_add_poly(&s, check_pts[:])
	case .Close:
		icon_add_poly(&s, close_a[:])
		icon_add_poly(&s, close_b[:])
	case .Chevron_Down:
		icon_add_poly(&s, chevron_down_pts[:])
	case .Chevron_Right:
		icon_add_poly(&s, chevron_right_pts[:])
	case .Minus:
		icon_add_poly(&s, minus_pts[:])
	case .Plus:
		icon_add_poly(&s, minus_pts[:])
		icon_add_poly(&s, plus_v_pts[:])
	case .Chevron_Up:
		icon_add_poly(&s, {{6, 15}, {12, 9}, {18, 15}})
	case .Chevron_Left:
		icon_add_poly(&s, {{15, 18}, {9, 12}, {15, 6}})
	case .Arrow_Up:
		icon_add_poly(&s, {{12, 19}, {12, 5}})
		icon_add_poly(&s, {{5, 12}, {12, 5}, {19, 12}})
	case .Arrow_Down:
		icon_add_poly(&s, {{12, 5}, {12, 19}})
		icon_add_poly(&s, {{5, 12}, {12, 19}, {19, 12}})
	case .Arrow_Left:
		icon_add_poly(&s, {{19, 12}, {5, 12}})
		icon_add_poly(&s, {{12, 5}, {5, 12}, {12, 19}})
	case .Arrow_Right:
		icon_add_poly(&s, {{5, 12}, {19, 12}})
		icon_add_poly(&s, {{12, 5}, {19, 12}, {12, 19}})
	case .Search:
		icon_push_arc(&s, {11, 11, 6.5, 0, 0})
		icon_add_poly(&s, {{15.5, 15.5}, {19, 19}})
	case .Circle:
		icon_push_arc(&s, {12, 12, 8, 0, 0})
	case .Circle_Dot:
		icon_push_arc(&s, {12, 12, 8, 0, 0})
		icon_push_arc(&s, {12, 12, 1, 0, 0})
	case .Triangle_Down:
		icon_add_poly(&s, {{4, 5}, {20, 5}, {12, 19}, {4, 5}})
	case .Info:
		icon_push_arc(&s, {12, 12, 8, 0, 0})
		icon_add_poly(&s, {{12, 16}, {12, 11.5}})
		icon_add_poly(&s, {{12, 8}})
	case .Warning:
		icon_add_poly(&s, {{12, 5}, {20, 19}, {4, 19}, {12, 5}})
		icon_add_poly(&s, {{12, 9}, {12, 13}})
		icon_add_poly(&s, {{12, 16}})
	case .X_Circle:
		icon_push_arc(&s, {12, 12, 8, 0, 0})
		icon_add_poly(&s, {{15, 9}, {9, 15}})
		icon_add_poly(&s, {{9, 9}, {15, 15}})
	case .Check_Circle:
		icon_push_arc(&s, {12, 12, 8, 0, 0})
		icon_add_poly(&s, {{9, 12}, {11, 14}, {15, 10}})
	case .Folder:
		icon_add_poly(&s, {{20, 19}, {4, 19}, {4, 5}, {8.5, 5}, {10.5, 7}, {20, 7}, {20, 19}})
	case .File:
		icon_add_poly(&s, {{14.5, 4}, {5, 4}, {5, 20}, {19, 20}, {19, 9}, {14.5, 4}})
		icon_add_poly(&s, {{13.5, 4}, {13.5, 8}, {19, 8}})
	case .Eye:
		icon_push_arc(&s, {12, 12 + ICON_EYE_OFF, ICON_EYE_R, math.PI + ICON_EYE_A, math.TAU - ICON_EYE_A})
		icon_push_arc(&s, {12, 12 - ICON_EYE_OFF, ICON_EYE_R, ICON_EYE_A, math.PI - ICON_EYE_A})
		icon_push_arc(&s, {12, 12, 2.5, 0, 0})
	case .Eye_Off:
		icon_add_poly(&s, {{4, 4}, {20, 20}})
		icon_push_arc(&s, {12, 12 + ICON_EYE_OFF, ICON_EYE_R, math.PI + ICON_EYE_A, ICON_EYE_CUT_UP - ICON_EYE_GAP})
		icon_push_arc(&s, {12, 12 + ICON_EYE_OFF, ICON_EYE_R, ICON_EYE_CUT_UP + ICON_EYE_GAP, math.TAU - ICON_EYE_A})
		icon_push_arc(&s, {12, 12 - ICON_EYE_OFF, ICON_EYE_R, ICON_EYE_A, ICON_EYE_CUT_LO - ICON_EYE_GAP})
		icon_push_arc(&s, {12, 12 - ICON_EYE_OFF, ICON_EYE_R, ICON_EYE_CUT_LO + ICON_EYE_GAP, math.PI - ICON_EYE_A})
		// The half of the pupil the slash leaves visible.
		icon_push_arc(&s, {12, 12, 2.5, math.PI * 0.25, math.PI * 1.25})
	case .Lock:
		icon_add_poly(&s, {{4, 11}, {4, 20}, {20, 20}, {20, 11}, {4, 11}})
		icon_add_poly(&s, {{8, 11}, {8, 8}})
		icon_push_arc(&s, {12, 8, 4, math.PI, math.TAU})
		icon_add_poly(&s, {{16, 8}, {16, 11}})
	case .Copy:
		icon_add_poly(&s, {{5, 16}, {5, 5}, {16, 5}})
		icon_add_poly(&s, {{9, 9}, {20, 9}, {20, 20}, {9, 20}, {9, 9}})
	case .Refresh_Cw:
		icon_push_arc(&s, {12, 12, 6, math.PI, math.PI * 1.75})
		icon_add_poly(&s, {{16.24, 4.26}, {16.24, 7.76}, {12.74, 7.76}})
		icon_push_arc(&s, {12, 12, 6, 0, math.PI * 1.25})
		icon_add_poly(&s, {{7.76, 19.74}, {7.76, 16.24}, {11.26, 16.24}})
	case .Star:
		icon_add_poly(&s, star_pts[:])
		s.stroke = ICON_STAR_STROKE
	case .Star_Fill:
		icon_add_poly(&s, star_pts[:])
		s.polys[0].fill = true
		s.stroke = ICON_STAR_STROKE
	case .Dot:
		// Radius 1 under a 2-unit stroke: a filled dot of radius 2.
		icon_push_arc(&s, {12, 12, 1, 0, 0})
	case .None:
	}
	return s
}

@(private)
Icon_Arc_Px :: struct {
	cx, cy, r: f32, // centre and radius, pixels
	x0, y0:    f32, // start point, pixels
	x1, y1:    f32, // end point, pixels
	a0:        f32, // start angle, radians
	sweep:     f32, // clockwise span in [0, 2π); 0 = full circle
}

// wrap_angle maps x into [0, 2π).
@(private)
wrap_angle :: #force_inline proc(x: f32) -> f32 {
	r := x - f32(math.TAU) * math.floor(x / f32(math.TAU))
	return r < 0 ? r + f32(math.TAU) : r
}

@(private)
icon_dist_point :: proc(px, py, qx, qy: f32) -> f32 {
	dx := px - qx
	dy := py - qy
	return math.sqrt_f32(dx * dx + dy * dy)
}

@(private)
dist_point_segment :: proc(px, py, ax, ay, bx, by: f32) -> f32 {
	abx := bx - ax
	aby := by - ay
	apx := px - ax
	apy := py - ay
	den := abx * abx + aby * aby
	t: f32 = 0
	if den > 0 {
		t = clamp((apx * abx + apy * aby) / den, 0, 1)
	}
	qx := ax + abx * t
	qy := ay + aby * t
	dx := px - qx
	dy := py - qy
	return math.sqrt_f32(dx * dx + dy * dy)
}

@(private)
icon_arc_px :: proc(arc: Icon_Arc, scale: f32) -> Icon_Arc_Px {
	return {
		cx    = arc.cx * scale,
		cy    = arc.cy * scale,
		r     = arc.r * scale,
		x0    = (arc.cx + arc.r * math.cos(arc.a0)) * scale,
		y0    = (arc.cy + arc.r * math.sin(arc.a0)) * scale,
		x1    = (arc.cx + arc.r * math.cos(arc.a1)) * scale,
		y1    = (arc.cy + arc.r * math.sin(arc.a1)) * scale,
		a0    = arc.a0,
		sweep = wrap_angle(arc.a1 - arc.a0),
	}
}

@(private)
icon_arc_in_span :: proc(a: Icon_Arc_Px, angle: f32) -> bool {
	return a.sweep == 0 || wrap_angle(angle - a.a0) <= a.sweep
}

// Distance from a pixel centre to the arc's centreline, as the rasterizer
// wants it: the ring distance inside the span, otherwise the distance to the
// nearer end point. `radius` is the half stroke width in pixels; a ring wide
// enough to close over its centre is measured as a filled disc instead.
@(private)
icon_arc_dist :: proc(px, py: f32, a: Icon_Arc_Px, radius: f32) -> f32 {
	vx := px - a.cx
	vy := py - a.cy
	if a.sweep != 0 && !icon_arc_in_span(a, math.atan2(vy, vx)) {
		return min(
			icon_dist_point(px, py, a.x0, a.y0),
			icon_dist_point(px, py, a.x1, a.y1),
		)
	}
	d := math.sqrt_f32(vx * vx + vy * vy) - a.r
	if d < 0 && a.r > radius {
		d = -d // a true ring: its hole is as far from the stroke as its outside
	}
	return d
}

@(private)
icon_arc_bounds :: proc(a: Icon_Arc_Px) -> (min_x, min_y, max_x, max_y: f32) {
	min_x, max_x = min(a.x0, a.x1), max(a.x0, a.x1)
	min_y, max_y = min(a.y0, a.y1), max(a.y0, a.y1)
	// Plus whichever of the ring's four extremes the span passes.
	if icon_arc_in_span(a, 0) {
		max_x = max(max_x, a.cx + a.r)
	}
	if icon_arc_in_span(a, math.PI * 0.5) {
		max_y = max(max_y, a.cy + a.r)
	}
	if icon_arc_in_span(a, math.PI) {
		min_x = min(min_x, a.cx - a.r)
	}
	if icon_arc_in_span(a, math.PI * 1.5) {
		min_y = min(min_y, a.cy - a.r)
	}
	return
}

// icon_bitmap renders `icon`, built-in or registered, into a square size_px
// R8 coverage bitmap.
icon_bitmap :: proc(icon: Icon, size_px: int, allocator := context.allocator) -> (bitmap: []u8, size: int) {
	size = max(1, size_px)
	bitmap = make([]u8, size * size, allocator)
	shape := icon_shape(icon)
	if shape.poly_count == 0 && shape.arc_count == 0 {
		return
	}
	scale := f32(size) / ICON_GRID
	stroke_grid := shape.stroke > 0 ? shape.stroke : ICON_STROKE
	radius := max(f32(0.5), stroke_grid * scale * 0.5)

	// Arcs are resolved to pixels once; the dirty rect bounds every stroke.
	arcs: [MAX_ICON_ARCS]Icon_Arc_Px

	min_x, min_y := f32(1e9), f32(1e9)
	max_x, max_y := f32(-1e9), f32(-1e9)
	for pi in 0 ..< shape.poly_count {
		poly := &shape.polys[pi]
		if poly^.count <= 0 {
			continue
		}
		for p in poly^.pts[:poly^.count] {
			px := p[0] * scale
			py := p[1] * scale
			min_x = min(min_x, px)
			min_y = min(min_y, py)
			max_x = max(max_x, px)
			max_y = max(max_y, py)
		}
	}
	for ai in 0 ..< shape.arc_count {
		arcs[ai] = icon_arc_px(shape.arcs[ai], scale)
		bx0, by0, bx1, by1 := icon_arc_bounds(arcs[ai])
		min_x = min(min_x, bx0)
		min_y = min(min_y, by0)
		max_x = max(max_x, bx1)
		max_y = max(max_y, by1)
	}
	x0 := clamp(int(min_x - radius - 1), 0, size)
	x1 := clamp(int(max_x + radius + 1) + 1, 0, size)
	y0 := clamp(int(min_y - radius - 1), 0, size)
	y1 := clamp(int(max_y + radius + 1) + 1, 0, size)

	// Filled polylines contribute a filled coverage: inside from an even-odd
	// crossing test over their edges, antialiased across the boundary.
	fill_pts: [MAX_ICON_POLYS][][2]f32 // per filled poly, its points
	fill_count := 0
	for pi in 0 ..< shape.poly_count {
		if shape.polys[pi].count > 1 && shape.polys[pi].fill {
			fill_pts[fill_count] = shape.polys[pi].pts[:shape.polys[pi].count]
			fill_count += 1
		}
	}

	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			px := f32(x) + 0.5
			py := f32(y) + 0.5
			best := f32(1e9)
			for pi in 0 ..< shape.poly_count {
				poly := &shape.polys[pi]
				n := poly^.count
				if n <= 0 || poly^.fill {
					continue
				}
				if n == 1 {
					// A lone point: the round cap alone, a dot.
					best = min(best, icon_dist_point(px, py, poly^.pts[0][0] * scale, poly^.pts[0][1] * scale))
					continue
				}
				for si in 0 ..< n - 1 {
					a := poly^.pts[si]
					b := poly^.pts[si + 1]
					d := dist_point_segment(
						px, py,
						a[0] * scale, a[1] * scale,
						b[0] * scale, b[1] * scale,
					)
					best = min(best, d)
				}
			}
			for ai in 0 ..< shape.arc_count {
				best = min(best, icon_arc_dist(px, py, arcs[ai], radius))
			}
			cov := clamp(f32(0.5) + radius - best, 0, 1)
			if fill_count > 0 {
				fill_best := f32(1e9)
				inside := false
				for fi in 0 ..< fill_count {
					pts := fill_pts[fi]
					j := len(pts) - 1
					for i in 0 ..< len(pts) {
						ax := pts[i][0] * scale
						ay := pts[i][1] * scale
						bx := pts[j][0] * scale
						by := pts[j][1] * scale
						if (ay > py) != (by > py) {
							// A closed poly repeats its first point at the end,
							// so segment j->i walks every edge once.
							cross := (bx - ax) * (py - ay) / (by - ay) + ax
							if px < cross {
								inside = !inside
							}
						}
						fill_best = min(fill_best, dist_point_segment(px, py, ax, ay, bx, by))
						j = i
					}
				}
				sd := inside ? -fill_best : fill_best
				cov = max(cov, clamp(f32(0.5) - sd, 0, 1))
			}
			bitmap[y * size + x] = u8(cov * 255 + 0.5)
		}
	}
	return
}
