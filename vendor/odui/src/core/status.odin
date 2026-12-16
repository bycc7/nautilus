package odui_core

import "core:math"

import odui_base "odui:base"

// §16 (M13): status components — the smallest slice of the mygo component gap
// (docs/ryugi/specs/2026-11-24-mygo-comparison.md P1). All are pure Box
// compositions: no new primitive kinds, no per-frame allocation.

// status_cycle_phase computes a smooth [0, 1) phase for a periodic animation of
// `period_ns` nanoseconds driven by `cx.win.now_ns`, falling back to `cx.dt`
// when consecutive frames arrive faster than the wall clock ticks (e.g.
// back-to-back headless unit test frames).
@(private)
status_cycle_phase :: proc(cx: ^Context, st: ^Cached_Box_State, period_ns: i64) -> f32 {
	period_s := f32(f64(period_ns) / 1e9)
	now := cx.win.now_ns
	wall_phase: f32 = 0
	if now > 0 {
		rem := now % period_ns
		if rem < 0 {
			rem += period_ns
		}
		wall_phase = f32(f64(rem) / f64(period_ns))
	} else {
		wall_phase = f32(cx.win.frame_index % 60) / 60.0
	}
	if st == nil {
		return wall_phase
	}
	if st.prev_built == 0 {
		st.custom_f32[0] = wall_phase
		st.custom_f32[1] = wall_phase
		return wall_phase
	}
	if cx.dt <= 0 {
		return st.custom_f32[0]
	}
	if now > 0 && abs(wall_phase - st.custom_f32[1]) >= 0.0005 {
		st.custom_f32[0] = wall_phase
		st.custom_f32[1] = wall_phase
	} else {
		next := st.custom_f32[0] + cx.dt / max(period_s, 0.001)
		st.custom_f32[0] = next - math.floor(next)
		st.custom_f32[1] = wall_phase
	}
	return st.custom_f32[0]
}

// badge draws a short count/label in a pill.
badge :: proc(cx: ^Context, text: string, color: [4]f32 = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	c := color
	if c[3] == 0 {
		c = the.colors.primary
	}
	fg := luminance(c) > 0.45 ? the.colors.fg : the.colors.on_primary
	return leaf(cx, {
		label       = "badge",
		layout_axis = .Horizontal,
		size_spec   = {size_text(), size_fixed(18)},
		padding     = {7, 0, 7, 0},
		text_align  = .Center,
		text_valign = .Center,
		flags       = {.Draw_Bg, .Draw_Text},
		style       = {
			bg_color      = c,
			text_color    = fg,
			corner_radii  = {9, 9, 9, 9},
			font_size_dip = the.metrics.font_caption,
		},
		text = text,
	}, loc)
}

Progress_Options :: struct {
	width_dip:  f32, // 0 = fill the parent's width (ignored when fill == true)
	height_dip: f32, // 0 = 6
	label:      string,
	warning:    f32, // meter: fraction that turns warning, 0 = none
	critical:   f32, // meter: fraction that turns danger, 0 = none
	// salt keys this bar: two progress bars under one parent need distinct
	// salts, or their track/fill Box_IDs collide and indeterminate animation
	// state is shared.
	salt:       uintptr,
	fill:       bool, // true = fill parent width (SIZE_GROW)
}

// progress draws a determinate bar (value 0..1, clamped) or an indeterminate
// travelling band (value < 0) driven smoothly by the frame clock.
progress :: proc(cx: ^Context, value: f32, opts: Progress_Options = {}, loc := #caller_location) -> ^Box {
	return progress_colored(cx, value, opts, cx.theme.colors.primary, loc)
}

@(private)
progress_colored :: proc(cx: ^Context, value: f32, opts: Progress_Options, color: [4]f32, loc := #caller_location) -> ^Box {
	the := cx.theme
	h := opts.height_dip > 0 ? opts.height_dip : 6
	w_spec := (opts.fill || opts.width_dip <= 0) ? SIZE_GROW : size_fixed(opts.width_dip)
	outer := push_box(cx, {
		label       = "progress",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {w_spec, size_children()},
		gap         = 2,
	}, loc)
	if outer == nil {
		return nil
	}
	if opts.label != "" {
		_ = label(cx, opts.label, .Caption)
	}
	track := push_box(cx, {
		label       = "progress-track",
		salt        = opts.salt ~ 0x51,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(h)},
		flags       = {.Draw_Bg, .Clip},
		style       = {bg_color = the.colors.border, corner_radii = {h / 2, h / 2, h / 2, h / 2}},
	}, loc)
	if track == nil {
		pop_box(cx) // outer
		return outer
	}
	rtl := is_rtl(cx)
	if value < 0 {
		track_w := opts.fill ? f32(0) : opts.width_dip
		if track_w <= 0 {
			prev := box_prev_rect(cx, track.id)
			dpi := max(cx.dpi_scale, 0.01)
			track_w = prev[2] > prev[0] ? (prev[2] - prev[0]) / dpi : 200
		}
		bar_w := 0.3 * track_w
		phase := status_cycle_phase(cx, track.state, 1_400_000_000)
		x := rtl ? (track_w - phase * (track_w + bar_w)) : (-bar_w + phase * (track_w + bar_w))
		request_frame_in(cx, 1.0 / 60.0)
		if bar_w > 0 {
			_ = leaf(cx, {
				label     = "progress-fill",
				salt      = opts.salt ~ 0x52,
				flags     = {.Draw_Bg},
				size_spec = {size_fixed(bar_w), SIZE_GROW},
				translate = {x, 0},
				style     = {bg_color = color, corner_radii = {h / 2, h / 2, h / 2, h / 2}},
			}, loc)
		}
	} else {
		frac := clamp(value, 0, 1)
		if frac > 0.0001 {
			_ = leaf(cx, {
				label     = "progress-fill",
				salt      = opts.salt ~ 0x52,
				flags     = {.Draw_Bg},
				size_spec = {frac >= 0.9999 ? SIZE_GROW : size_grow(frac), SIZE_GROW},
				style     = {bg_color = color, corner_radii = {h / 2, h / 2, h / 2, h / 2}},
			}, loc)
		}
		if frac < 0.9999 {
			_ = leaf(cx, {
				size_spec = {frac <= 0.0001 ? SIZE_GROW : size_grow(1 - frac), SIZE_GROW},
			}, loc)
		}
		rtl_mirror_children(cx, track)
	}
	pop_box(cx) // track
	pop_box(cx) // outer
	return outer
}

Meter_Options :: struct {
	width_dip:  f32, // 0 = fill the parent's width
	height_dip: f32, // 0 = 7 DIP (pass 8 for exact 8 DIP)
	label:      string,
	salt:       uintptr,
	fill:       bool, // true = fill parent width (SIZE_GROW)
	warning:    f32,  // normalized 0..1 threshold when has_levels is true
	critical:   f32,  // normalized 0..1 threshold when has_levels is true
	has_levels: bool, // supports both high-is-bad (critical >= warning) and low-is-bad (critical < warning)
}

// meter is a progress bar colored by level (success -> warning -> danger).
meter :: proc(cx: ^Context, value: f32, opts: Meter_Options = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	v := clamp(value, 0, 1)
	c := the.colors.success
	if opts.has_levels || opts.warning > 0 || opts.critical > 0 {
		low := opts.critical > 0 && opts.critical < opts.warning
		if low {
			if opts.critical > 0 && v <= opts.critical {
				c = the.colors.danger
			} else if opts.warning > 0 && v <= opts.warning {
				c = the.colors.warning
			}
		} else {
			if opts.critical > 0 && v >= opts.critical {
				c = the.colors.danger
			} else if opts.warning > 0 && v >= opts.warning {
				c = the.colors.warning
			}
		}
	} else if v > 0.75 {
		c = the.colors.danger
	} else if v > 0.5 {
		c = the.colors.warning
	}
	p_opts := Progress_Options{
		width_dip  = opts.fill ? 0 : opts.width_dip,
		height_dip = opts.height_dip > 0 ? opts.height_dip : 7,
		label      = opts.label,
		salt       = opts.salt,
		fill       = opts.fill,
	}
	return progress_colored(cx, v, p_opts, c, loc)
}

// spinner draws MyGo's 12-spoke work indicator inside a non-floating layout
// box so it occupies real layout space in rows: a spoke a twelfth of a turn on
// every twelfth of 0.9 s, fading behind the leading spoke, 1.25x the 14 DIP
// body font wide by default, in the theme's muted text color unless a color is
// given.
spinner :: proc(cx: ^Context, size_dip: f32 = 17.5, color: [4]f32 = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	s := size_dip > 0 ? size_dip : 17.5
	c := color
	if c[3] == 0 {
		c = the.colors.fg_muted
	}
	wrap := push_box(cx, {
		label     = "spinner",
		size_spec = {size_fixed(s), size_fixed(s)},
	}, loc)
	if wrap == nil {
		return nil
	}
	phase := status_cycle_phase(cx, wrap.state, 900_000_000)
	request_frame_in(cx, 1.0 / 60.0)
	SPOKES :: 12
	TURN_MS :: f32(900)
	ms := phase * TURN_MS
	lead := int(ms * SPOKES / TURN_MS) % SPOKES
	in_r, out_r, w := s * 0.22, s * 0.46, s * 0.09
	cx_pt, cy_pt := s * 0.5, s * 0.5
	for i in 0 ..< SPOKES {
		// Fading behind the spoke leading: the lead is at full strength, the
		// spokes it passed fade out.
		age := f32((lead - i + SPOKES) % SPOKES)
		a := 1 - age / SPOKES * 0.85
		angle := f32(i) * (math.TAU / SPOKES)
		sin, cos := math.sin(angle), math.cos(angle)
		p0 := [2]f32{cx_pt + in_r * sin, cy_pt - in_r * cos}
		p1 := [2]f32{cx_pt + out_r * sin, cy_pt - out_r * cos}
		cc := c
		cc[3] *= a
		_ = draw_line(cx, p0, p1, w, cc, loc)
	}
	pop_box(cx)
	return wrap
}

Toast_Options :: struct {
	action:    string, // empty = no button
	width_dip: f32,    // 0 = intrinsic (MyGo: MaxWidth c.w - 48)
	duration_s: f32,   // 0 = 4 s, or 8 s with an action (MyGo's toastTime)
	// Nautilus patches: top anchors the card at the window's top edge
	// (window-absolute centred, 24 DIP inset) instead of the bottom; success
	// paints the success tone (green fill, on_primary text).
	top:       bool,
	success:   bool,
}

// MyGo's toast geometry and timing (ui/toast.go): padding Space(2.5)/Space(4),
// row gap Space(4), radius Space(2), a 24 DIP bottom inset in the viewport, a
// 200 ms fade, and 4 s / 8 s lives. Space(n) is n × 4 DIP and Radius is 6.
TOAST_FADE_S :: f32(0.2)
TOAST_LIFE_S :: f32(4)
TOAST_ACTION_LIFE_S :: f32(8)

// toast shows a short message near the bottom of the window as MyGo's inverse
// chip: the foreground fill with the background as text, a soft drop shadow,
// and an optional action. `open` is owned by the caller; the caller also owns
// the message, so the card's life timer (MyGo's 4 s, 8 s with an action)
// restarts whenever the message changes. The action reports its click and
// clears `open`.
toast :: proc(cx: ^Context, message: string, open: ^bool, opts: Toast_Options = {}, loc := #caller_location) -> (action_clicked: bool) {
	if open == nil || !open^ {
		return false
	}
	the := cx.theme
	dpi := max(cx.dpi_scale, 0.01)
	win_w := f32(cx.win.physical_size[0]) / dpi
	life_s := opts.duration_s > 0 ? opts.duration_s : (opts.action != "" ? TOAST_ACTION_LIFE_S : TOAST_LIFE_S)
	has_action := opts.action != ""

	// The message leaf is hand-built rather than `label` so its face weight and
	// colour are known before the card's intrinsic width is measured.
	face := Box_Style {
		// Nautilus patch: a success toast is success-coloured text on a
		// translucent card, not an opaque green fill with on-primary ink.
		text_color    = opts.success ? the.colors.success : the.colors.bg,
		font_size_dip = the.metrics.font_body,
	}
	msg_w: f32 = 0
	if cx.fs != nil && message != "" {
		probe := Box{style = {font_size_dip = the.metrics.font_body * dpi}}
		msg_w = measure_text_box(cx.fs, &probe, message, cx.dpi_scale) / dpi
	} else {
		msg_w = f32(len(message)) * 7
	}
	// MyGo's action is hand-rolled (a ButtonBase) and sits at the theme's body
	// size, weight 600, padded (10, 4).
	action_w: f32 = 0
	if has_action {
		if cx.fs != nil {
			probe := Box{style = {font_size_dip = the.metrics.font_body * dpi, font_weight = 600}}
			action_w = measure_text_box(cx.fs, &probe, opts.action, cx.dpi_scale) / dpi
		} else {
			action_w = f32(len(opts.action)) * 7
		}
		action_w += 20
	}
	pad_x, pad_y: f32 = 16, 10
	gap := f32(16)
	cap := max(0, win_w - 48)
	content_w := msg_w + (has_action ? gap + action_w : 0)
	inner_cap := max(0, cap - pad_x * 2)
	width := min(content_w, inner_cap) + pad_x * 2
	if opts.width_dip > 0 {
		width = min(opts.width_dip, cap)
	}
	msg_cap := max(0, width - pad_x * 2 - (has_action ? gap + action_w : 0))

	card := push_box(cx, {
		label        = "toast",
		flags        = {.Floating, .Draw_Bg, .Draw_Shadow},
		// top uses a window-absolute anchor with the computed centred x:
		// Float_Anchor has no Window_Top_Centered variant.
		float_anchor = opts.top ? .Window_Absolute : .Window_Bottom_Centered,
		float_offset = opts.top ? [2]f32{(win_w - width) * 0.5, 24} : [2]f32{0, 24},
		z_layer      = u16(Z_Layer.Popup),
		size_spec    = {size_fixed(width), size_children()},
		layout_axis  = .Horizontal,
		padding      = {pad_x, pad_y, pad_x, pad_y},
		gap          = gap,
		align        = .Center,
		style       = {
			bg_color          = opts.success ? [4]f32{the.colors.bg[0], the.colors.bg[1], the.colors.bg[2], 0.78} : the.colors.fg,
			shadow_sigma      = 10, // MyGo Shadow(0, 6, 20, 0, 0.25)
			shadow_offset_dip = {0, 6},
			shadow_color      = {0, 0, 0, 0.25},
			corner_radii      = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
		},
	}, loc)
	if card == nil {
		return false
	}
	now := cx.win.now_ns
	st := card.state
	// Announce a fresh opening, and restart the life timer whenever the message
	// differs from the one the card last showed (MyGo re-shows a toast added
	// under the same ID). The message is compared by hash, not pointer.
	first := st == nil || st.prev_built == 0 || st.prev_built < cx.win.frame_index
	if st != nil {
		msg_hash := odui_base.fnv64a_seeded(transmute([]u8)message, 0)
		if first || st.toast_msg_hash != msg_hash || st.toast_until_ns == 0 {
			st.toast_until_ns = now + i64(f64(life_s) * 1e9)
			st.toast_msg_hash = msg_hash
			st.toast_last_ns = now
		} else {
			// The card is pointer-transparent (MyGo's PassThrough viewport), so
			// its hover comes from last frame's published rect, not the hit tree.
			hovered := cx.input.mouse_pos_valid && st.prev_rect != ([4]f32{}) && rect_contains(st.prev_rect, cx.input.mouse_pos)
			if hovered {
				// MyGo pauses the life while the pointer rests on the toasts.
				st.toast_until_ns += now - st.toast_last_ns
			}
			st.toast_last_ns = now
		}
	}
	if first {
		a11y_announce(cx, message)
	}
	// Fade-out over the last TOAST_FADE_S, like MyGo's p.left < fade. Opacity is
	// applied per channel: ODUI boxes have no compositor opacity, so fill, text,
	// shadow and the action's hover wash all scale their alpha together, which
	// is what the reference's Opacity(opacity) does to the card's paint. The
	// fade-in is omitted: a card born at opacity 0 would draw nothing on its
	// first frame, and the card only appears when the caller has something to
	// say, so the reveal is instantaneous.
	alpha: f32 = 1
	if st != nil {
		left := f32(f64(st.toast_until_ns-now) / 1e9)
		if left <= 0 {
			// The life ran out: close through the caller's flag and leave the
			// (already pushed, empty) card unpainted this frame.
			open^ = false
			card.flags = {}
			pop_box(cx)
			return false
		}
		if left < TOAST_FADE_S {
			alpha = clamp(left / TOAST_FADE_S, 0, 1)
			request_frame_in(cx, ANIM_FRAME_S)
		} else {
			// Wake at the start of the fade, MyGo's After(p.left - fade).
			request_frame_in(cx, left - TOAST_FADE_S)
		}
		card.style.bg_color[3] *= alpha
		card.style.shadow_color[3] *= alpha
	}
	style := face
	style.text_color[3] *= alpha
	msg := push_box(cx, {
		label         = "toast-message",
		flags         = {.Draw_Text, .Clip, .Wrap_Text},
		size_spec     = {{kind = .Text_Content, max_dip = msg_cap, strictness = 0.5}, size_text()},
		style         = style,
		text          = message,
	}, loc)
	if msg != nil && message != "" {
		a11y_annotate(cx, .Label, message, "")
	}
	if msg != nil {
		pop_box(cx)
	}
	if has_action {
		act := push_box(cx, {
			label        = "toast-action",
			flags        = {.Clickable, .Draw_Bg, .Draw_Text},
			size_spec    = {size_text(), size_text()},
			padding      = {10, 4, 10, 4},
			text_align   = .Center,
			text_valign  = .Center,
			style        = {
				text_color    = color_mix(the.colors.primary, the.colors.bg, 0.35),
				font_size_dip = the.metrics.font_body,
				font_weight   = 600,
				corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			},
			text         = opts.action,
		}, loc)
		if act != nil {
			a11y_annotate(cx, .Button, opts.action, "")
			act.style.text_color[3] *= alpha
			if ast := act.state; ast != nil && ast.hot_t > 0 {
				// MyGo's action hover is text.Alpha(0.12) behind the label.
				act.style.bg_color = [4]f32{the.colors.bg[0], the.colors.bg[1], the.colors.bg[2], 0.12 * ast.hot_t * alpha}
			}
			if was_clicked(cx, act.id) > 0 {
				action_clicked = true
				open^ = false
			}
			pop_box(cx)
		}
	}
	pop_box(cx)
	return action_clicked
}
