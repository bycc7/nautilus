package nautilus

import "core:testing"

// A full playback loop over a 3-frame series: every tick advances exactly
// one frame and wraps, which is what the user sees as looping cine.
@(test)
cine_full_loop_visits_every_frame_in_order :: proc(t: ^testing.T) {
	frames := []u32{7, 8, 9}
	st := flip_init(frames)
	seen := [3]int{}
	for i in 0 ..< 6 {
		seen[st.cursor] += 1
		st.cursor = cine_next_cursor(&st)
	}
	// Two full passes: each frame visited exactly twice, no skips.
	for i in 0 ..< 3 {
		testing.expect_value(t, seen[i], 2)
	}
	testing.expect_value(t, st.cursor, 0) // ends where it started
}

// The timer must not fire before one interval has elapsed, so a slow
// frame cannot double-advance.
@(test)
cine_timer_never_double_advances :: proc(t: ^testing.T) {
	c: Cine_State
	cine_toggle(&c)
	cine_mark_advanced(&c, 100)
	iv := cine_interval_ms(&c)
	testing.expect(t, !cine_should_advance(&c, 100 + iv - 1))
	testing.expect(t, cine_should_advance(&c, 100 + iv))
	// A stalled frame releases one tick, not a burst of catch-up ticks.
	testing.expect(t, !cine_should_advance(&c, 100 + iv - 1))
}

// Esc must clear both overlays on the active panel and leave the others.
@(test)
clear_measure_only_touches_active_viewport :: proc(t: ^testing.T) {
	s: App_State
	s.active_vp = 1
	s.viewports[0].measure.shown = true
	s.viewports[0].angle.count = 3
	s.viewports[1].measure.shown = true
	s.viewports[1].measure.value = 12
	s.viewports[1].angle = Angle_State{count = 3, shown = true, deg = 30}

	ns, _ := update(s, Msg{kind = .Clear_Measure})

	testing.expect(t, !ns.viewports[1].measure.shown)
	testing.expect_value(t, ns.viewports[1].measure.value, 0.0)
	testing.expect_value(t, ns.viewports[1].angle.count, 0)
	// The other panel keeps its overlay.
	testing.expect(t, ns.viewports[0].measure.shown)
	testing.expect_value(t, ns.viewports[0].angle.count, 3)
}

// ---------------------------------------------------------------------------
// Tool modes: the toolbar picks a tool, and the pointer honours it without
// requiring a modifier chord (the chord path stays for muscle memory).

@(test)
tool_defaults_to_none_and_round_trips :: proc(t: ^testing.T) {
	s: App_State
	testing.expect_value(t, s.tool, Tool.None)
	ns, _ := update(s, Msg{kind = .Set_Tool, row = int(Tool.Length)})
	testing.expect_value(t, ns.tool, Tool.Length)
	ns, _ = update(ns, Msg{kind = .Set_Tool, row = int(Tool.Length)})
	testing.expect_value(t, ns.tool, Tool.None) // clicking again turns it off
	ns, _ = update(ns, Msg{kind = .Set_Tool, row = int(Tool.Angle)})
	testing.expect_value(t, ns.tool, Tool.Angle)
	ns, _ = update(ns, Msg{kind = .Set_Tool, row = int(Tool.None)})
	testing.expect_value(t, ns.tool, Tool.None)
}

// With the length tool armed, a plain left drag must measure — no Shift.
@(test)
length_tool_arms_measurement_without_shift :: proc(t: ^testing.T) {
	testing.expect(t, measure_press_wanted(.Length, true, false))
	// The tool also wins over the W/L drag that a bare left press would start.
	testing.expect(t, !wl_press_wanted(false, true, false, .Length))
	// With no tool, the old chord rules still hold.
	testing.expect(t, !measure_press_wanted(.None, true, false))
	testing.expect(t, measure_press_wanted(.None, true, true))
	testing.expect(t, wl_press_wanted(false, true, false, .None))
}

// The angle tool consumes clicks one at a time (A, vertex, C).
@(test)
angle_tool_takes_clicks_without_chord :: proc(t: ^testing.T) {
	testing.expect(t, angle_press_wanted(.Angle, true, false, false))
	testing.expect(t, angle_press_wanted(.None, true, true, true))
	testing.expect(t, !angle_press_wanted(.None, true, true, false))
	// A click with the tool armed must not also start a W/L drag.
	testing.expect(t, !wl_press_wanted(false, true, false, .Angle))
}

// Esc leaves the tool mode, so the next left drag adjusts the window again.
@(test)
escape_disarms_the_tool :: proc(t: ^testing.T) {
	s: App_State
	s.tool = .Length
	ns, _ := update(s, Msg{kind = .Clear_Measure})
	testing.expect_value(t, ns.tool, Tool.None)
}

// ---------------------------------------------------------------------------
// Length: pressing the first point must not print "0.0 mm".

@(test)
measure_label_hidden_at_zero_distance :: proc(t: ^testing.T) {
	// Pressing without moving is a zero-length measurement; a label there
	// reads as "0.0 mm" and looks like a broken tool.
	testing.expect(t, !measure_label_wanted(0, "mm"))
	testing.expect(t, !measure_label_wanted(0, "px"))
	// Any real extent shows, including sub-millimetre.
	testing.expect(t, measure_label_wanted(0.1, "mm"))
	testing.expect(t, measure_label_wanted(120, "mm"))
}

// ---------------------------------------------------------------------------
// Angle: live preview. Point 1 -> ray follows the cursor; point 2 (vertex)
// -> second ray and the live angle follow; point 3 locks it.

@(test)
angle_guide_first_point_follows_cursor :: proc(t: ^testing.T) {
	st := Angle_State{count = 1, a = {10, 10}, hover = {40, 10}, hover_valid = true}
	g := angle_guide(&st)
	testing.expect(t, g.show_first)
	testing.expect_value(t, g.first_from, [2]f64{10, 10})
	testing.expect_value(t, g.first_to, [2]f64{40, 10})
	// No second ray and no degree until the vertex is placed.
	testing.expect(t, !g.show_second)
	testing.expect(t, !g.show_deg)
}

@(test)
angle_guide_two_points_shows_live_angle :: proc(t: ^testing.T) {
	// A is right of the vertex, the cursor is above it: 90 degrees.
	st := Angle_State{count = 2, a = {10, 0}, b = {0, 0}, hover = {0, 10}, hover_valid = true}
	g := angle_guide(&st)
	testing.expect(t, g.show_first)
	testing.expect_value(t, g.first_from, [2]f64{10, 0})
	testing.expect_value(t, g.first_to, [2]f64{0, 0})
	testing.expect(t, g.show_second)
	testing.expect_value(t, g.second_from, [2]f64{0, 0})
	testing.expect_value(t, g.second_to, [2]f64{0, 10})
	testing.expect(t, g.show_deg)
	testing.expect_value(t, g.deg, 90.0)
}

@(test)
angle_guide_three_points_locks_the_result :: proc(t: ^testing.T) {
	st := Angle_State{
		count = 3,
		a = {10, 0}, b = {0, 0}, c = {0, 10},
		deg = 90, shown = true,
		// A stale hover must not override the locked third point.
		hover = {50, 50}, hover_valid = true,
	}
	g := angle_guide(&st)
	testing.expect(t, g.show_second)
	testing.expect_value(t, g.second_to, [2]f64{0, 10})
	testing.expect(t, g.show_deg)
	testing.expect_value(t, g.deg, 90.0)
}

@(test)
angle_guide_without_hover_draws_only_placed_rays :: proc(t: ^testing.T) {
	st := Angle_State{count = 1, a = {5, 5}}
	g := angle_guide(&st)
	testing.expect(t, !g.show_first)
	testing.expect(t, !g.show_second)
	testing.expect(t, !g.show_deg)
}

// ---------------------------------------------------------------------------
// Annotations accumulate: a finished drawing stays on screen when the next
// one starts, instead of being overwritten.

@(test)
length_annotations_accumulate :: proc(t: ^testing.T) {
	s: App_State
	// First drawing completes.
	d1 := Viewport_Delta{
		active = true, vp = 0,
		completed = true,
		annotation = Annotation{
			kind = .Length,
			from = {10, 10}, to = {60, 10},
			value = 50, unit = "mm",
		},
	}
	testing.expect(t, apply_viewport_delta(&s, d1))
	// Second drawing completes; the first must survive.
	d2 := Viewport_Delta{
		active = true, vp = 0,
		completed = true,
		annotation = Annotation{
			kind = .Length,
			from = {0, 0}, to = {0, 30},
			value = 30, unit = "mm",
		},
	}
	testing.expect(t, apply_viewport_delta(&s, d2))

	testing.expect_value(t, len(s.viewports[0].annotations), 2)
	testing.expect_value(t, s.viewports[0].annotations[0].value, 50.0)
	testing.expect_value(t, s.viewports[0].annotations[1].value, 30.0)
	testing.expect_value(t, s.viewports[0].annotations[0].from, [2]f64{10, 10})
	annotations_destroy(&s.viewports[0].annotations)
}

@(test)
length_and_angle_annotations_coexist :: proc(t: ^testing.T) {
	s: App_State
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Length, value = 12, unit = "mm"},
	})
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{
			kind = .Angle, a = {10, 0}, b = {0, 0}, c = {0, 10}, deg = 90,
		},
	})
	testing.expect_value(t, len(s.viewports[0].annotations), 2)
	testing.expect_value(t, s.viewports[0].annotations[0].kind, Annotation_Kind.Length)
	testing.expect_value(t, s.viewports[0].annotations[1].kind, Annotation_Kind.Angle)
	testing.expect_value(t, s.viewports[0].annotations[1].deg, 90.0)
	annotations_destroy(&s.viewports[0].annotations)
}

// Finishing a drawing must reset the in-progress tool so the next press
// starts fresh instead of extending the previous one.
@(test)
completed_annotation_clears_in_progress :: proc(t: ^testing.T) {
	s: App_State
	s.viewports[0].measure = Measurement{
		from = {1, 1}, to = {9, 9}, shown = true, value = 8, unit = "mm",
	}
	s.viewports[0].angle = Angle_State{count = 3, deg = 45, shown = true}

	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Length, value = 8, unit = "mm"},
		clear_in_progress = true,
	})
	testing.expect(t, !s.viewports[0].measure.shown)
	testing.expect_value(t, s.viewports[0].angle.count, 0)
	testing.expect_value(t, len(s.viewports[0].annotations), 1)
	annotations_destroy(&s.viewports[0].annotations)
}

// Esc wipes every accumulated annotation, not just the newest.
@(test)
escape_clears_all_annotations :: proc(t: ^testing.T) {
	s: App_State
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Length, value = 5, unit = "mm"},
	})
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Angle, deg = 30},
	})
	testing.expect_value(t, len(s.viewports[0].annotations), 2)

	ns, _ := update(s, Msg{kind = .Clear_Measure})
	testing.expect_value(t, len(ns.viewports[0].annotations), 0)
	testing.expect_value(t, ns.tool, Tool.None)
}

// Annotations are per viewport: a 2x2 layout must not share one list.
@(test)
annotations_are_per_viewport :: proc(t: ^testing.T) {
	s: App_State
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Length, value = 5, unit = "mm"},
	})
	testing.expect_value(t, len(s.viewports[0].annotations), 1)
	testing.expect_value(t, len(s.viewports[1].annotations), 0)
	annotations_destroy(&s.viewports[0].annotations)
}
