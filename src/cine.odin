package nautilus

// Cine playback: a timer-driven flip through the series bound to a
// viewport. The state is pure so the timing and wrap rules are
// unit-tested; `update` owns the tick and re-arms itself with cmd_after.

import "core:time"

DEFAULT_CINE_FPS :: 8
MIN_CINE_FPS :: 1
MAX_CINE_FPS :: 30

Cine_State :: struct {
	playing: bool,
	fps:     int,
	last_ms: i64, // monotonic ms of the last advance
	// armed says a Cine_Tick is already in flight. update re-arms whenever
	// playback is on but nothing is scheduled, so every entry point (space,
	// toolbar, auto-start) gets a timer without duplicating it.
	armed: bool,
}

cine_playing :: proc(c: ^Cine_State) -> bool {
	return c.playing
}

cine_interval_ms :: proc(c: ^Cine_State) -> i64 {
	fps := c.fps > 0 ? c.fps : DEFAULT_CINE_FPS
	return i64(1000 + fps / 2) / i64(fps) // rounded
}

cine_set_fps :: proc(c: ^Cine_State, fps: int) {
	c.fps = clamp(fps, MIN_CINE_FPS, MAX_CINE_FPS)
}

// cine_toggle starts playback (seeding fps on first use) or stops it.
cine_toggle :: proc(c: ^Cine_State) {
	if c.fps <= 0 do c.fps = DEFAULT_CINE_FPS
	c.playing = !c.playing
	c.last_ms = 0
	if !c.playing do c.armed = false
}

// cine_should_advance reports whether an interval has elapsed since the
// last advance. A zero last_ms means "just started" and never fires.
cine_should_advance :: proc(c: ^Cine_State, now_ms: i64) -> bool {
	if !c.playing do return false
	if c.last_ms <= 0 do return false
	return now_ms - c.last_ms >= cine_interval_ms(c)
}

cine_mark_advanced :: proc(c: ^Cine_State, now_ms: i64) {
	c.last_ms = now_ms > 0 ? now_ms : 1
}

// cine_next_cursor returns the cursor after the current one, wrapping to
// the first frame at the end so playback loops.
cine_next_cursor :: proc(st: ^Flip_State) -> int {
	if len(st.frames) == 0 do return 0
	return (st.cursor + 1) % len(st.frames)
}

// now_ms is the monotonic clock the cine timer compares against.
now_ms :: proc "contextless" () -> i64 {
	return time.tick_now()._nsec / 1_000_000
}

// cine_interval_s is the same interval in the seconds cmd_delay wants.
cine_interval_s :: proc(c: ^Cine_State) -> f32 {
	return f32(cine_interval_ms(c)) / 1000.0
}

// cine_target is the flip state cine drives: the active viewport's series.
cine_target :: proc(s: ^App_State) -> ^Flip_State {
	if s.active_vp < 0 || s.active_vp >= MAX_VIEWPORTS do return nil
	st := &s.flips[s.active_vp]
	if len(st.frames) == 0 do return nil
	return st
}
