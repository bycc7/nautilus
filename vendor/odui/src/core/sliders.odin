package odui_core

import "core:fmt"
import "core:math"

// §18 (M13.5): the slider family beyond a single value — a two-knob range and
// a stepped track. Both follow the `slider` contract: the parent box holds the
// pointer capture, values are clamped to [min_v, max_v] and returned, and the
// caller assigns them back into its own state.
//
// The range track remembers which knob the press grabbed in the box cache
// (`custom_f32[1]`, 0 = none, 1 = lo, 2 = hi) and which knob was last active
// for keyboard stepping (`custom_f32[0]`, 0 = lo, 1 = hi) so a drag never jumps
// between hands when the pointer passes the other knob.
//
// Salts: a range slider's two knobs are siblings, so give each range slider in
// one parent its own non-zero salt (salt+1, salt+2 are used for the knobs).

SLIDER_TRACK_H :: f32(6)
SLIDER_ROW_H   :: f32(20)
SLIDER_TICKS_H :: f32(8)
SLIDER_THUMB_W :: f32(20)
SLIDER_THUMB_H :: f32(16)
SLIDER_MAX_TICKS :: 61

// slider_snap rounds `v` to the nearest `step` above `min_v`; step <= 0 keeps v.
@(private)
slider_snap :: proc(v, min_v, step: f32) -> f32 {
	if step <= 0 {
		return v
	}
	n := math.round((v - min_v) / step)
	return min_v + n * step
}

@(private)
slider_stop_count :: proc(span, step: f32, max_ticks: int) -> int {
	if step <= 0 || span <= 0 {
		return 0
	}
	steps := int(math.floor(span / step + 1e-6))
	if steps <= 0 {
		return 0
	}
	count := steps + 1
	if count > max_ticks {
		return 0
	}
	return count
}

@(private)
slider_take_key :: proc(cx: ^Context, vk: u16) -> bool {
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != vk || chord.mods != {} {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		return true
	}
	return false
}

// Slider_Thumb_Visual holds the resolved knob geometry and style matching
// MyGo's AppKit-inspired capsule that grows 1.35x into a translucent glass
// lens while held. Shared by ui.slider, core.step_slider, and core.range_slider.
Slider_Thumb_Visual :: struct {
	w, h:          f32,
	bg:            [4]f32,
	border:        [4]f32,
	border_width:  f32,
	shadow_sigma:  f32,
	shadow_offset: [2]f32,
	shadow_color:  [4]f32,
}

slider_thumb_visual :: proc(the: ^Theme, disabled, focused: bool, held_t: f32) -> (v: Slider_Thumb_Visual) {
	is_light := luminance(the.colors.bg) >= 0.5
	v.w = SLIDER_THUMB_W
	v.h = SLIDER_THUMB_H
	if disabled {
		v.bg = is_light ? color_mix(the.colors.bg, the.colors.surface, 0.5) : color_mix(the.colors.elevated, the.colors.surface, 0.5)
		v.border = {the.colors.border[0], the.colors.border[1], the.colors.border[2], 0.7}
		v.border_width = 1
		v.shadow_sigma = 0
		return
	}
	held := clamp(held_t, 0, 1)
	scale := 1 + 0.35 * held
	v.w = SLIDER_THUMB_W * scale
	v.h = SLIDER_THUMB_H * scale

	// Resting face matches MyGo's RGB(255,255,255) light / RGB(224,225,225) dark;
	// while held it fades all the way to clear liquid glass (alpha = 1 - held)
	// so the track shows through crisply without milky fill.
	face := is_light ? the.colors.bg : color_mix(the.colors.elevated, the.colors.fg, 0.82)
	v.bg = {face[0], face[1], face[2], 1.0 - held}

	// Resting knob uses a whisper-light translucent hairline edge (emulating
	// MyGo's tight 0.08 edge shadow without a heavy gray ring), deepening into
	// the lens rim (0.22 light / 0.70 dark) while held.
	edge := is_light ? [4]f32{the.colors.fg[0], the.colors.fg[1], the.colors.fg[2], 0.10} : [4]f32{the.colors.bg[0], the.colors.bg[1], the.colors.bg[2], 0.45}
	rim := is_light ? [4]f32{the.colors.fg[0], the.colors.fg[1], the.colors.fg[2], 0.22} : [4]f32{the.colors.bg[0], the.colors.bg[1], the.colors.bg[2], 0.70}
	v.border = color_mix(edge, rim, held)
	v.border_width = 1
	// Resting solid capsule casts a soft lift shadow; as it transitions into a
	// clear liquid-glass lens (held -> 1), fade the filled shadow out so no
	// dark shape shows through the transparent interior.
	rest_alpha := is_light ? f32(0.10) : f32(0.24)
	v.shadow_sigma = 2.0
	v.shadow_offset = {0, 1.5}
	v.shadow_color = {0, 0, 0, rest_alpha * (1.0 - held)}

	if focused {
		v.border = focus_ring_color(the, face)
		v.border_width = 2
	}
	return
}

@(private)
slider_draw_ticks :: proc(cx: ^Context, stop_count: int, salt: uintptr, loc := #caller_location) {
	if stop_count < 2 {
		return
	}
	the := cx.theme
	// Matches MyGo's t.TextMuted.Alpha(0.6).
	tick_color := [4]f32{the.colors.fg_muted[0], the.colors.fg_muted[1], the.colors.fg_muted[2], 0.6}
	// Inset by half-thumb minus half-tick (9.5 DIP) so the first and last
	// 1-DIP ticks center directly under the knob centers at 0 and 1.
	pad_x := SLIDER_THUMB_W * 0.5 - 0.5
	row := push_box(cx, {
		label       = "slider-ticks",
		salt        = salt ~ 0x5A,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(SLIDER_TICKS_H)},
		padding     = {pad_x, 2, pad_x, 0},
		justify     = .Space_Between,
		align       = .Start,
	}, loc)
	if row == nil {
		return
	}
	for i in 0 ..< stop_count {
		leaf(cx, {
			salt      = salt + uintptr(i) + 100,
			flags     = {.Draw_Bg},
			size_spec = {size_fixed(1), size_fixed(4)},
			style     = {bg_color = tick_color},
		}, loc)
	}
	pop_box(cx)
}

// Range_Slider_Options configures range_slider.
Range_Slider_Options :: struct {
	width_dip: f32, // 0 = 200 (ignored when fill == true)
	step:      f32, // 0 = continuous
	max_ticks: int, // 0 = 61; a denser track draws no ticks
	disabled:  bool,
	tip:       string,
	fill:      bool, // true = SIZE_GROW horizontally (min 100 DIP)
	salt:      uintptr,
}

// range_slider is two knobs over one track. `lo` and `hi` are returned clamped
// to [min_v, max_v] and to each other (lo <= hi); the segment between them is
// filled. Dragging starts with the knob nearer the press.
range_slider :: proc(
	cx: ^Context,
	lo, hi: f32,
	min_v, max_v: f32,
	opts: Range_Slider_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (next_lo, next_hi: f32) {
	the := cx.theme
	span := max_v - min_v
	if span == 0 {
		span = 1
	}
	eff_salt := salt != 0 ? salt : opts.salt
	eff_disabled := opts.disabled || is_disabled(cx)
	width_dip := opts.width_dip > 0 ? opts.width_dip : 200
	max_ticks := opts.max_ticks > 0 ? opts.max_ticks : SLIDER_MAX_TICKS
	stop_count := slider_stop_count(span, opts.step, max_ticks)
	total_h := stop_count >= 2 ? (SLIDER_ROW_H + SLIDER_TICKS_H) : SLIDER_ROW_H
	next_lo = clamp(lo, min_v, max_v)
	next_hi = clamp(hi, min_v, max_v)
	if next_lo > next_hi {
		next_lo = next_hi
	}
	orig_lo, orig_hi := next_lo, next_hi

	flags := Box_Flags{.Clickable}
	if eff_disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	parent := push_box(cx, {
		label       = "range-slider",
		salt        = eff_salt,
		flags       = flags,
		size_spec   = {opts.fill ? size_grow(1, 100) : size_fixed(width_dip), size_fixed(total_h)},
		layout_axis = .Vertical,
		cursor      = eff_disabled ? Cursor_Shape.Not_Allowed : Cursor_Shape.Pointer,
	}, loc)
	if parent == nil {
		return
	}
	state := parent.state
	hot := -1
	if state != nil {
		r := state.prev_rect
		w := r[2] - r[0]
		hot = int(state.custom_f32[1]) - 1
		if !eff_disabled && !cx.input.consumed && cx.win.pointer_capture == parent.id && .Left in cx.input.buttons_down && w > 1 {
			cx.win.focus_id = parent.id
			frac := clamp((cx.input.mouse_pos[0] - r[0]) / w, 0, 1)
			if is_rtl(cx) {
				frac = 1 - frac
			}
			v := clamp(slider_snap(min_v + frac * span, min_v, opts.step), min_v, max_v)
			if hot < 0 {
				if abs(next_hi - next_lo) <= 1e-5 {
					if v > next_hi {
						hot = 1
					} else if v < next_lo {
						hot = 0
					}
				} else {
					hot = abs(v - next_lo) <= abs(v - next_hi) ? 0 : 1
				}
			}
			if hot == 0 {
				next_lo = clamp(min(v, next_hi), min_v, max_v)
				state.custom_f32[0] = 0
			} else if hot == 1 {
				next_hi = clamp(max(v, next_lo), min_v, max_v)
				state.custom_f32[0] = 1
			}
			state.custom_f32[1] = f32(hot + 1)
		} else if cx.win.pointer_capture != parent.id {
			state.custom_f32[1] = 0
			hot = -1
		}

		// Keyboard stepping when focused.
		if !eff_disabled && !cx.input.consumed && cx.win.focus_id == parent.id {
			inc := opts.step > 0 ? opts.step : span / 20
			big_inc := max(inc, span * 0.1)
			prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
			next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
			active_thumb := int(state.custom_f32[0])
			if slider_take_key(cx, prev_vk) || slider_take_key(cx, VK_DOWN) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = clamp(slider_snap(next_hi - inc, min_v, opts.step), next_lo, max_v)
				} else {
					next_lo = clamp(slider_snap(next_lo - inc, min_v, opts.step), min_v, next_hi)
				}
			} else if slider_take_key(cx, next_vk) || slider_take_key(cx, VK_UP) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = clamp(slider_snap(next_hi + inc, min_v, opts.step), next_lo, max_v)
				} else {
					next_lo = clamp(slider_snap(next_lo + inc, min_v, opts.step), min_v, next_hi)
				}
			} else if slider_take_key(cx, VK_NEXT) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = clamp(slider_snap(next_hi - big_inc, min_v, opts.step), next_lo, max_v)
				} else {
					next_lo = clamp(slider_snap(next_lo - big_inc, min_v, opts.step), min_v, next_hi)
				}
			} else if slider_take_key(cx, VK_PRIOR) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = clamp(slider_snap(next_hi + big_inc, min_v, opts.step), next_lo, max_v)
				} else {
					next_lo = clamp(slider_snap(next_lo + big_inc, min_v, opts.step), min_v, next_hi)
				}
			} else if slider_take_key(cx, VK_HOME) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = next_lo
				} else {
					next_lo = min_v
				}
			} else if slider_take_key(cx, VK_END) {
				cx.win.focus_via_keyboard = true
				if active_thumb == 1 {
					next_hi = max_v
				} else {
					next_lo = next_hi
				}
			} else if slider_take_key(cx, VK_SPACE) {
				cx.win.focus_via_keyboard = true
				state.custom_f32[0] = active_thumb == 0 ? 1 : 0
				mark_state_dirty(cx)
			}
		}

		if next_lo != orig_lo || next_hi != orig_hi {
			mark_state_dirty(cx)
		}
	}

	a11y_annotate(cx, .Slider, opts.tip != "" ? opts.tip : "range", fmt.tprintf("%g-%g", next_lo, next_hi))
	// A two-thumb slider has no single scalar: report the lower thumb as readonly.
	a11y_annotate_range(cx, min_v, max_v, opts.step, next_lo, readonly = true)

	if state != nil {
		dpi := max(cx.dpi_scale, 0.01)
		w_dip := width_dip
		if opts.fill {
			if state.prev_rect[2] > state.prev_rect[0] {
				w_dip = (state.prev_rect[2] - state.prev_rect[0]) / dpi
			} else {
				request_frame_in(cx, 1.0 / 120.0)
			}
		}
		lo_frac := clamp((next_lo - min_v) / span, 0, 1)
		hi_frac := clamp((next_hi - min_v) / span, 0, 1)
		travel := max(0, w_dip - SLIDER_THUMB_W)
		fill_color := eff_disabled ? color_mix(the.colors.primary, the.colors.surface, 0.6) : the.colors.primary
		track_color := the.colors.border

		band := push_box(cx, {
			label       = "range-slider-band",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(SLIDER_ROW_H)},
			align       = .Center,
		}, loc)
		if band != nil {
			track := push_box(cx, {
				label       = "range-slider-track",
				layout_axis = .Horizontal,
				size_spec   = {SIZE_GROW, size_fixed(SLIDER_TRACK_H)},
				flags       = {.Draw_Bg, .Clip},
				style       = {
					bg_color     = track_color,
					corner_radii = {SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5},
				},
			}, loc)
			if track != nil {
				// Pure layout placement: fixed half-thumb caps + grow weights summing
				// to 1.0, so the filled span aligns with both thumb centers on frame 1
				// at any width without relying on prev_rect.
				leaf(cx, {size_spec = {size_fixed(SLIDER_THUMB_W * 0.5), SIZE_GROW}}, loc)
				if lo_frac > 0.0001 {
					leaf(cx, {size_spec = {size_grow(lo_frac), SIZE_GROW}}, loc)
				}
				if span_frac := hi_frac - lo_frac; span_frac > 0.0001 {
					leaf(cx, {
						size_spec = {size_grow(span_frac), SIZE_GROW},
						flags     = {.Draw_Bg},
						style     = {
							bg_color     = fill_color,
							corner_radii = {SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5},
						},
					}, loc)
				}
				if rest_frac := 1 - hi_frac; rest_frac > 0.0001 {
					leaf(cx, {size_spec = {size_grow(rest_frac), SIZE_GROW}}, loc)
				}
				leaf(cx, {size_spec = {size_fixed(SLIDER_THUMB_W * 0.5), SIZE_GROW}}, loc)
				rtl_mirror_children(cx, track)
				pop_box(cx)
			}
			pop_box(cx)
		}

		if stop_count >= 2 {
			slider_draw_ticks(cx, stop_count, eff_salt, loc)
		}

		kb_focus := cx.win.focus_id == parent.id && cx.win.focus_via_keyboard && !eff_disabled
		active_thumb := int(state.custom_f32[0])
		held_all := eff_disabled ? f32(0) : clamp(state.active_t, 0, 1)
		for i in 0 ..< 2 {
			frac := i == 0 ? lo_frac : hi_frac
			visual_frac := is_rtl(cx) ? (1 - frac) : frac
			thumb_held := (hot == i || (hot < 0 && active_thumb == i)) ? held_all : f32(0)
			if hot == i && thumb_held <= 0 {
				thumb_held = 0.01
			}
			tv := slider_thumb_visual(the, eff_disabled, kb_focus && active_thumb == i, thumb_held)
			thumb_flags := Box_Flags{.Floating, .Draw_Bg, .Draw_Border}
			if !eff_disabled && tv.shadow_color[3] > 0.005 {
				thumb_flags += {.Draw_Shadow}
			}
			cx_dip := SLIDER_THUMB_W * 0.5 + travel * visual_frac
			cy_dip := SLIDER_ROW_H * 0.5
			leaf(cx, {
				label        = i == 0 ? "range-knob-lo" : "range-knob-hi",
				salt         = eff_salt + uintptr(i) + 1,
				flags        = thumb_flags,
				size_spec    = {size_fixed(tv.w), size_fixed(tv.h)},
				float_anchor = .Parent_Top_Left,
				float_offset = {cx_dip - tv.w * 0.5, cy_dip - tv.h * 0.5},
				style        = {
					bg_color          = tv.bg,
					border_color      = tv.border,
					border_width      = tv.border_width,
					shadow_sigma      = tv.shadow_sigma,
					shadow_offset_dip = tv.shadow_offset,
					shadow_color      = tv.shadow_color,
					corner_radii      = {tv.h * 0.5, tv.h * 0.5, tv.h * 0.5, tv.h * 0.5},
				},
			}, loc)
		}
	}
	if opts.tip != "" {
		box_tooltip(cx, parent.id, opts.tip, eff_disabled, loc)
	}
	rtl_mirror_children(cx, parent)
	pop_box(cx)
	return
}

// Step_Slider_Options configures step_slider.
Step_Slider_Options :: struct {
	width_dip: f32, // 0 = 200 (ignored when fill == true)
	max_ticks: int, // 0 = 61; a denser track draws no ticks
	disabled:  bool,
	tip:       string,
	fill:      bool, // true = SIZE_GROW horizontally (min 80 DIP)
	salt:      uintptr,
}

// step_slider is `slider` with discrete steps: the value snaps to
// min_v + n*step while dragging (nearest step, no rounding drift), and the
// track draws a tick per step below the track while they fit (`max_ticks`).
step_slider :: proc(
	cx: ^Context,
	value: f32,
	min_v, max_v, step: f32,
	opts: Step_Slider_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (next: f32) {
	the := cx.theme
	span := max_v - min_v
	if span == 0 {
		span = 1
	}
	eff_salt := salt != 0 ? salt : opts.salt
	eff_disabled := opts.disabled || is_disabled(cx)
	width_dip := opts.width_dip > 0 ? opts.width_dip : 200
	max_ticks := opts.max_ticks > 0 ? opts.max_ticks : SLIDER_MAX_TICKS
	stop_count := slider_stop_count(span, step, max_ticks)
	total_h := stop_count >= 2 ? (SLIDER_ROW_H + SLIDER_TICKS_H) : SLIDER_ROW_H

	next = clamp(value, min_v, max_v)
	orig := next

	flags := Box_Flags{.Clickable}
	if eff_disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	parent := push_box(cx, {
		label       = "step-slider",
		salt        = eff_salt,
		flags       = flags,
		size_spec   = {opts.fill ? size_grow(1, 80) : size_fixed(width_dip), size_fixed(total_h)},
		layout_axis = .Vertical,
		cursor      = eff_disabled ? Cursor_Shape.Not_Allowed : Cursor_Shape.Pointer,
	}, loc)
	if parent == nil {
		return
	}
	parent_r := response_of(cx, parent.id, eff_disabled)
	if !eff_disabled {
		if rv, claimed := a11y_take_range_value(cx, parent.id); claimed {
			snapped := clamp(slider_snap(clamp(rv, min_v, max_v), min_v, step), min_v, max_v)
			if snapped != next {
				next = snapped
				mark_state_dirty(cx)
			}
		}
	}
	if state := parent.state; state != nil {
		r := state.prev_rect
		w := r[2] - r[0]
		if !eff_disabled && !cx.input.consumed && cx.win.pointer_capture == parent.id && .Left in cx.input.buttons_down && w > 1 {
			cx.win.focus_id = parent.id
			frac := clamp((cx.input.mouse_pos[0] - r[0]) / w, 0, 1)
			if is_rtl(cx) {
				frac = 1 - frac
			}
			next = clamp(slider_snap(min_v + frac * span, min_v, step), min_v, max_v)
		}

		if !eff_disabled && !cx.input.consumed && cx.win.focus_id == parent.id {
			inc := step > 0 ? step : span / 20
			big_inc := max(inc, span * 0.1)
			prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
			next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
			if slider_take_key(cx, prev_vk) || slider_take_key(cx, VK_DOWN) {
				cx.win.focus_via_keyboard = true
				next = clamp(slider_snap(next - inc, min_v, step), min_v, max_v)
			} else if slider_take_key(cx, next_vk) || slider_take_key(cx, VK_UP) {
				cx.win.focus_via_keyboard = true
				next = clamp(slider_snap(next + inc, min_v, step), min_v, max_v)
			} else if slider_take_key(cx, VK_NEXT) {
				cx.win.focus_via_keyboard = true
				next = clamp(slider_snap(next - big_inc, min_v, step), min_v, max_v)
			} else if slider_take_key(cx, VK_PRIOR) {
				cx.win.focus_via_keyboard = true
				next = clamp(slider_snap(next + big_inc, min_v, step), min_v, max_v)
			} else if slider_take_key(cx, VK_HOME) {
				cx.win.focus_via_keyboard = true
				next = min_v
			} else if slider_take_key(cx, VK_END) {
				cx.win.focus_via_keyboard = true
				next = max_v
			}
		}

		if next != orig {
			mark_state_dirty(cx)
		}
	}

	a11y_annotate(cx, .Slider, opts.tip != "" ? opts.tip : "step slider", fmt.tprintf("%g", next))
	a11y_annotate_range(cx, min_v, max_v, step, next)

	if state := parent.state; state != nil {
		dpi := max(cx.dpi_scale, 0.01)
		has_layout_w := state.prev_rect[2] > state.prev_rect[0]
		w_dip := width_dip
		if opts.fill {
			if has_layout_w {
				w_dip = (state.prev_rect[2] - state.prev_rect[0]) / dpi
			} else {
				request_frame_in(cx, 1.0 / 120.0)
			}
		}
		frac_v := clamp((next - min_v) / span, 0, 1)
		travel := max(0, w_dip - SLIDER_THUMB_W)
		fill_color := eff_disabled ? color_mix(the.colors.primary, the.colors.surface, 0.6) : the.colors.primary
		track_color := the.colors.border

		band := push_box(cx, {
			label       = "step-slider-band",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(SLIDER_ROW_H)},
			align       = .Center,
		}, loc)
		if band != nil {
			track := push_box(cx, {
				label       = "step-slider-track",
				layout_axis = .Horizontal,
				size_spec   = {SIZE_GROW, size_fixed(SLIDER_TRACK_H)},
				flags       = {.Draw_Bg, .Clip},
				style       = {
					bg_color     = track_color,
					corner_radii = {SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5},
				},
			}, loc)
			if track != nil {
				if !opts.fill || has_layout_w {
					fill_w := frac_v > 0.0001 ? clamp(SLIDER_THUMB_W * 0.5 + travel * frac_v, 0, w_dip) : 0
					if fill_w > 0 {
						leaf(cx, {
							size_spec = {size_fixed(fill_w), SIZE_GROW},
							flags     = {.Draw_Bg},
							style     = {
								bg_color     = fill_color,
								corner_radii = {SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5},
							},
						}, loc)
					}
					leaf(cx, {size_spec = {SIZE_GROW, SIZE_GROW}}, loc)
				} else {
					if frac_v > 0.0001 {
						leaf(cx, {
							size_spec = {frac_v >= 0.9999 ? SIZE_GROW : size_grow(frac_v), SIZE_GROW},
							flags     = {.Draw_Bg},
							style     = {
								bg_color     = fill_color,
								corner_radii = {SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5, SLIDER_TRACK_H * 0.5},
							},
						}, loc)
					}
					if frac_v < 0.9999 {
						leaf(cx, {size_spec = {frac_v <= 0.0001 ? SIZE_GROW : size_grow(1 - frac_v), SIZE_GROW}}, loc)
					}
				}
				rtl_mirror_children(cx, track)
				pop_box(cx)
			}
			pop_box(cx)
		}

		if stop_count >= 2 {
			slider_draw_ticks(cx, stop_count, eff_salt, loc)
		}

		kb_focus := cx.win.focus_id == parent.id && cx.win.focus_via_keyboard && !eff_disabled
		held := eff_disabled ? f32(0) : clamp(state.active_t, 0, 1)
		if parent_r.pressed && held <= 0 {
			held = 0.01
		}
		tv := slider_thumb_visual(the, eff_disabled, kb_focus, held)
		thumb_flags := Box_Flags{.Floating, .Draw_Bg, .Draw_Border}
		if !eff_disabled && tv.shadow_color[3] > 0.005 {
			thumb_flags += {.Draw_Shadow}
		}
		visual_frac := is_rtl(cx) ? (1 - frac_v) : frac_v
		cx_dip := SLIDER_THUMB_W * 0.5 + travel * visual_frac
		cy_dip := SLIDER_ROW_H * 0.5
		leaf(cx, {
			label        = "step-slider-knob",
			salt         = eff_salt,
			flags        = thumb_flags,
			size_spec    = {size_fixed(tv.w), size_fixed(tv.h)},
			float_anchor = .Parent_Top_Left,
			float_offset = {cx_dip - tv.w * 0.5, cy_dip - tv.h * 0.5},
			style        = {
				bg_color          = tv.bg,
				border_color      = tv.border,
				border_width      = tv.border_width,
				shadow_sigma      = tv.shadow_sigma,
				shadow_offset_dip = tv.shadow_offset,
				shadow_color      = tv.shadow_color,
				corner_radii      = {tv.h * 0.5, tv.h * 0.5, tv.h * 0.5, tv.h * 0.5},
			},
		}, loc)
	}
	if opts.tip != "" {
		box_tooltip(cx, parent.id, opts.tip, eff_disabled, loc)
	}
	rtl_mirror_children(cx, parent)
	pop_box(cx)
	return
}
