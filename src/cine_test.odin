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
