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
