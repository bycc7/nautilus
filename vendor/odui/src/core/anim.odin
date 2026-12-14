package odui_core

// §11 (M8): animation clock and frame deadlines.
//
// Steps are exponential approaches `v += (target - v) * k` with
// `k = 1 - exp(-dt / tau)`, snapped at ANIM_EPSILON. A settled animation
// schedules no frame, so the host's pump_wait blocks indefinitely again
// (Gate 1.1). Steps happen lazily at box birth (push_box), which keeps the
// cost on the interactive boxes that were actually built this frame.

import "core:math"
import "core:time"

ANIM_EPSILON :: f32(0.01)
ANIM_FRAME_S :: f32(1.0 / 120.0)

frame_k :: proc(dt, tau: f32) -> f32 {
	if dt <= 0 || tau <= 0 {
		return 0
	}
	return 1 - f32(math.exp(f64(-dt / tau)))
}

// request_frame_in schedules a render no later than `seconds` from now,
// keeping the earliest deadline requested during the frame.
request_frame_in :: proc(cx: ^Context, seconds: f32) {
	s := max(seconds, 0)
	deadline := cx.win.now_ns + i64(f64(s) * 1e9)
	if cx.win.wake_at_ns == 0 || deadline < cx.win.wake_at_ns {
		cx.win.wake_at_ns = deadline
	}
}

// window_wake_in_ms is the host's pump timeout: -1 means "block indefinitely".
// 0 means a deadline is due now.
window_wake_in_ms :: proc(win: ^Window) -> int {
	if win.wake_at_ns == 0 {
		return -1
	}
	now := win.now_ns
	if win.using_wall_clock || now == 0 {
		now = time.now()._nsec
	}
	ns := win.wake_at_ns - now
	if ns <= 0 {
		return 0
	}
	return int((ns + 999_999) / 1_000_000)
}

// §4.4 layout (FLIP) clock. animate_layout starts (or restarts) the window-wide
// clock that eases every .Layout_Animate box from its previous frame rect to
// the rect layout produced in this frame. Call it from the view when the
// layout changed; calling it every frame restarts the clock every frame, so
// gate it on the state change that moved things. `seconds <= 0` (or a build
// with -define:ODUI_REDUCE_MOTION=true) is instant: the clock is cancelled and
// boxes snap to their new rect.
animate_layout :: proc(cx: ^Context, seconds: f32) {
	if cx == nil || cx.win == nil {
		return
	}
	win := cx.win
	dur := seconds
	when #config(ODUI_REDUCE_MOTION, false) {
		dur = 0
	}
	if dur <= 0 {
		win.layout_anim_start_ns = 0
		win.layout_anim_duration_s = 0
		// Invalidate any snapshot taken by an in-flight clock.
		win.layout_anim_gen += 1
		return
	}
	now := win.now_ns
	if now == 0 {
		now = time.now()._nsec
	}
	win.layout_anim_start_ns = now
	win.layout_anim_duration_s = dur
	win.layout_anim_gen += 1
	if win.layout_anim_gen == 0 {
		win.layout_anim_gen = 1
	}
	request_frame_in(cx, 0)
}

// layout_anim_ease is the clock's easing: cubic ease-out, so movement starts
// quickly and settles gently on the final rect.
layout_anim_ease :: proc(t: f32) -> f32 {
	inv := 1 - clamp(t, 0, 1)
	return 1 - inv * inv * inv
}

// layout_anim_progress returns the eased [0..1] progress of the layout clock.
// `active` is false when the clock is idle or has finished; callers use that
// to skip the FLIP pass and settle to the identity transform.
layout_anim_progress :: proc(win: ^Window) -> (t: f32, active: bool) {
	if win == nil || win.layout_anim_start_ns == 0 || win.layout_anim_duration_s <= 0 {
		return 1, false
	}
	now := win.now_ns
	if now == 0 {
		now = time.now()._nsec
	}
	elapsed := now - win.layout_anim_start_ns
	if elapsed <= 0 {
		return 0, true
	}
	dur_ns := i64(f64(win.layout_anim_duration_s) * 1e9)
	if dur_ns <= 0 || elapsed >= dur_ns {
		return 1, false
	}
	return layout_anim_ease(f32(f64(elapsed) / f64(dur_ns))), true
}


@(private)
step_toward :: proc(v: ^f32, target, k: f32) -> bool {
	if abs(target - v^) <= ANIM_EPSILON {
		v^ = target
		return false
	}
	v^ += (target - v^) * k
	if abs(target - v^) <= ANIM_EPSILON {
		v^ = target
		return false
	}
	return true
}

SCROLL_EPSILON :: f32(0.5)

// step_box_scroll converges a Scrollable box's offset toward target_scroll.
// The same lazy-at-birth rule as the animations keeps the cost on built boxes.
@(private)
step_box_scroll :: proc(cx: ^Context, b: ^Box) {
	st := b.state
	if st == nil {
		return
	}
	if st.scroll_axis == SCROLL_AXIS_BOTH {
		moving := false
		for ax in 0 ..< 2 {
			target := st.target_scroll[ax]
			offset := st.scroll_offset[ax]
			if b.scroll_instant || abs(target - offset) <= SCROLL_EPSILON {
				st.scroll_offset[ax] = target
				continue
			}
			st.scroll_offset[ax] += (target - offset) * cx.win.scroll_k
			if abs(target - st.scroll_offset[ax]) <= SCROLL_EPSILON {
				st.scroll_offset[ax] = target
			} else {
				moving = true
			}
		}
		if moving {
			request_frame_in(cx, ANIM_FRAME_S)
		}
		return
	}
	ax := int(st.scroll_axis)
	target := st.target_scroll[ax]
	offset := st.scroll_offset[ax]
	if b.scroll_instant || abs(target - offset) <= SCROLL_EPSILON {
		st.scroll_offset[ax] = target
		return
	}
	st.scroll_offset[ax] += (target - offset) * cx.win.scroll_k
	if abs(target - st.scroll_offset[ax]) <= SCROLL_EPSILON {
		st.scroll_offset[ax] = target
		return
	}
	request_frame_in(cx, ANIM_FRAME_S)
}

// step_box_scrollbar fades the bar in while the pointer is over the viewport,
// while it scrolls, or while its thumb is dragged.
@(private)
step_box_scrollbar :: proc(cx: ^Context, b: ^Box) {
	st := b.state
	if st == nil || !b.scrollbar {
		return
	}
	ax := int(st.scroll_axis)
	target: f32 = 0
	hovered := cx.input.mouse_pos_valid && rect_contains(st.prev_rect, cx.input.mouse_pos)
	scrolling := false
	if ax > 1 {
		scrolling = abs(st.target_scroll[0] - st.scroll_offset[0]) > SCROLL_EPSILON ||
			abs(st.target_scroll[1] - st.scroll_offset[1]) > SCROLL_EPSILON
	} else {
		scrolling = abs(st.target_scroll[ax] - st.scroll_offset[ax]) > SCROLL_EPSILON
	}
	if hovered || scrolling || cx.win.thumb_owner == b.id {
		target = 1
	}
	if step_toward(&st.scroll_fade, target, cx.win.fade_k) {
		request_frame_in(cx, ANIM_FRAME_S)
	}
}

// step_box_animations advances the micro-state of the box just built. Called
// from push_box only while dt > 0, so the rebuild pass (dt = 0) never steps twice.
@(private)
step_box_animations :: proc(cx: ^Context, b: ^Box) {
	st := b.state
	if st == nil {
		return
	}
	animating := false
	if .Clickable in b.flags || .Focusable in b.flags {
		hot: f32 = 0
		if cx.win.hot_id == b.id {
			hot = 1
		}
		if step_toward(&st.hot_t, hot, cx.win.anim_k) {
			animating = true
		}
		active: f32 = 0
		if cx.win.press_id == b.id && .Left in cx.input.buttons_down {
			active = 1
		}
		if step_toward(&st.active_t, active, cx.win.anim_k) {
			animating = true
		}
	}
	if animating {
		request_frame_in(cx, ANIM_FRAME_S)
	}
}

// ---------------------------------------------------------------- easings, clocks, springs

Ease_Kind :: enum u8 {
	Linear,
	Ease_In,
	Ease_Out,
	Smooth, // smoothstep: gentle at both ends (mygo's EaseInOut stand-in)
}

// ease_value maps t (clamped to [0,1]) through an easing curve.
ease_value :: proc(kind: Ease_Kind, t: f32) -> f32 {
	u := clamp(t, 0, 1)
	switch kind {
	case .Linear:
		return u
	case .Ease_In:
		return u * u * u
	case .Ease_Out:
		inv := 1 - u
		return 1 - inv * inv * inv
	case .Smooth:
		return u * u * (3 - 2 * u)
	}
	return u
}

// anim_clock_t is the linear [0,1] progress of a clock started at
// `start_ns`: t counts seconds from start over `duration`; done at t >= 1.
anim_clock_t :: proc(start_ns, now_ns: i64, duration: f32) -> (t: f32, done: bool) {
	if duration <= 0 {
		return 1, true
	}
	elapsed := f32(f64(now_ns - start_ns) / 1e9)
	t = clamp(elapsed / duration, 0, 1)
	return t, t >= 1
}

// anim_elapsed_s is the seconds between `start_ns` and the frame clock.
anim_elapsed_s :: proc(cx: ^Context, start_ns: i64) -> f32 {
	return f32(f64(cx.win.now_ns - start_ns) / 1e9)
}

// spring_progress is mygo's SpringOptions.Progress: where a spring of period
// `duration_s` and `bounce` going from 0 to 1 is after `t` seconds, past 1
// where it overshoots. `settled` is true once it stays within 0.001 of 1.
spring_progress :: proc(t, duration_s, bounce: f32) -> (v: f32, settled: bool) {
	if t <= 0 {
		return 0, false
	}
	w := 2 * math.PI / duration_s
	a := (1 - bounce) * w
	f := w * math.sqrt(max(0, 1 - (1 - bounce) * (1 - bounce)))
	e := math.exp(-a * t)
	if f < 1e-4 {
		return 1 - e * (1 + a * t), e * (1 + a * t) < 0.001
	}
	r := a / f
	return 1 - e * (math.cos(f * t) + r * math.sin(f * t)), e * math.sqrt(1 + r * r) < 0.001
}

// ANIM_SPRING_SUBSTEP_S caps one spring-integration step for stability.
ANIM_SPRING_SUBSTEP_S :: f32(1.0 / 240.0)

// spring_step integrates a damped spring toward `target` (semi-implicit
// Euler, substepped). It returns true while the spring is still moving, so
// the caller can request a frame.
spring_step :: proc(pos, vel: ^f32, target, stiffness, damping, dt: f32) -> bool {
	remaining := dt
	for remaining > 0 {
		step := min(remaining, ANIM_SPRING_SUBSTEP_S)
		accel := stiffness * (target - pos^) - damping * vel^
		vel^ += accel * step
		pos^ += vel^ * step
		remaining -= step
	}
	if abs(target - pos^) <= 0.001 && abs(vel^) <= 0.01 {
		pos^ = target
		vel^ = 0
		return false
	}
	return true
}

