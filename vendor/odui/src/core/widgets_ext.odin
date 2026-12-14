package odui_core

// §18 (M13): extension controls — the next slice of the component gap in
// docs/ryugi/specs/2026-11-24-mygo-comparison.md (Choices, Containers,
// Navigation, Dialogs). Everything is a Box composition on top of the M8
// widgets: no new primitive kinds, no per-frame heap allocation, state owned by
// the caller. The on/off pill switch lives in the odui:ui facade (ui.toggle).

import "core:fmt"
import "core:math"
import odui_base "odui:base"

// ---------------------------------------------------------------- toggle button

// toggle_button is a button that reads as pressed while `on` is true. It is
// the reference's toolbar toggle: plain text when off, a subtle hover face on
// pointer-over, a pressed surface while active or on, and no border unless
// keyboard-focused.
toggle_button :: proc(cx: ^Context, label: string, on: bool, salt: uintptr = 0, disabled: bool = false, tip: string = "", loc := #caller_location) -> (clicked: bool) {
	the := cx.theme
	eff_disabled := disabled || is_disabled(cx)
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
	if eff_disabled {
		flags += {.Disabled}
	}
	pressed_bg := color_mix(the.colors.elevated, the.colors.fg, 0.06)
	base := on ? pressed_bg : [4]f32{}
	h := the.metrics.control_h
	b := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = flags,
		size_spec   = {size_text(), size_fixed(h)},
		padding     = {10, 0, 10, 0},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			bg_color      = base,
			corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text = label,
	}, loc)
	if b == nil {
		return false
	}
	if label != "" {
		a11y_annotate(cx, .Toggle_Button, label, on ? tr(cx, "on") : tr(cx, "off"))
	}
	if tip != "" {
		a11y_annotate_description_id(cx, b.id, tip)
	}
	if b.state != nil && !eff_disabled {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := base
		if !on {
			c = color_mix(c, the.colors.elevated, hover)
			c = color_mix(c, pressed_bg, active)
		} else {
			c = color_mix(c, color_mix(the.colors.elevated, the.colors.fg, 0.10), active)
		}
		b.style.bg_color = c
	}
	if cx.win.focus_id == b.id && cx.win.focus_via_keyboard && !eff_disabled {
		b.flags += {.Draw_Border}
		b.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
		b.style.border_color = focus_ring_color(the, base)
	}
	if !eff_disabled {
		if was_clicked(cx, b.id) > 0 {
			clicked = true
		} else if !cx.input.consumed && cx.win.focus_id == b.id &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
			cx.win.focus_via_keyboard = true
			clicked = true
		}
	}
	if clicked {
		mark_state_dirty(cx)
	}
	if tip != "" {
		box_tooltip(cx, b.id, tip, eff_disabled, loc)
	}
	pop_box(cx)
	return clicked
}

// ---------------------------------------------------------------- segmented / stepper

// segmented chooses one of a few views: a pill group where the active segment
// is raised. Returns true on the frame `active` changes.
segmented :: proc(cx: ^Context, active: ^int, labels: []string, salt: uintptr = 0, fill: bool = false, loc := #caller_location) -> (changed: bool) {
	the := cx.theme
	if active == nil || len(labels) == 0 {
		return false
	}
	eff_disabled := is_disabled(cx)
	is_light := luminance(the.colors.bg) >= 0.5
	inner_r := max(f32(0), the.metrics.radius_sm - 2)
	group_flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if eff_disabled {
		group_flags += {.Disabled}
	}
	group := push_box(cx, {
		label       = "segmented",
		salt        = salt,
		layout_axis = .Horizontal,
		// Content width by default: a Grow track collapses to zero inside a
		// FIT row (the Markdown controls row did exactly that). Callers that
		// want the reference's full-width track pass `fill`.
		size_spec   = {fill ? SIZE_GROW : size_children(), size_fixed(the.metrics.control_h)},
		padding     = {2, 2, 2, 2},
		gap         = 2,
		flags       = group_flags,
		style       = {
			bg_color     = the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if group == nil {
		return false
	}
	seg_ids: [64]Box_ID
	focus_target := -1
	for text, i in labels {
		is_active := i == active^
		active_bg := is_light ? the.colors.bg : the.colors.elevated
		seg_flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
		if eff_disabled {
			seg_flags += {.Disabled}
		}
		if is_active && is_light && !eff_disabled {
			seg_flags += {.Draw_Shadow}
		}
		seg := push_box(cx, {
			label       = text,
			salt        = uintptr(i),
			size_spec   = {fill ? SIZE_GROW : size_text(), SIZE_GROW},
			padding     = {12, 4, 12, 4},
			flags       = seg_flags,
			style       = {
				bg_color      = is_active ? active_bg : [4]f32{},
				text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
				corner_radii  = {inner_r, inner_r, inner_r, inner_r},
				shadow_sigma  = (is_active && is_light && !eff_disabled) ? 2 : 0,
				shadow_offset_dip = is_active && is_light && !eff_disabled ? {0, 1} : [2]f32{},
				shadow_color  = is_active && is_light && !eff_disabled ? [4]f32{0, 0, 0, 0.12} : [4]f32{},
				font_size_dip = the.metrics.font_body,
			},
			text_align  = .Center,
			text_valign = .Center,
			text        = text,
		}, loc)
		if seg == nil {
			continue
		}
		if i < len(seg_ids) {
			seg_ids[i] = seg.id
		}
		if seg.state != nil && !eff_disabled && !is_active {
			hover := clamp(seg.state.hot_t, 0, 1)
			if hover > 0.001 {
				seg.style.bg_color = color_mix([4]f32{}, the.colors.fg, 0.05 * hover)
			}
		}
		if cx.win.focus_id == seg.id && cx.win.focus_via_keyboard && !eff_disabled {
			seg.flags += {.Draw_Border}
			seg.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
			seg.style.border_color = focus_ring_color(the, is_active ? active_bg : the.colors.surface)
		}
		if !eff_disabled {
			if !is_active && was_clicked(cx, seg.id) > 0 {
				active^ = i
				cx.win.focus_id = seg.id
				mark_state_dirty(cx)
				changed = true
			} else if !cx.input.consumed && cx.win.focus_id == seg.id {
				prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
				next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
				if palette_take_key(cx, prev_vk) {
					cx.win.focus_via_keyboard = true
					next_i := i > 0 ? i - 1 : len(labels) - 1
					focus_target = next_i
					if active^ != next_i {
						active^ = next_i
						changed = true
					}
					mark_state_dirty(cx)
				} else if palette_take_key(cx, next_vk) {
					cx.win.focus_via_keyboard = true
					next_i := (i + 1) % len(labels)
					focus_target = next_i
					if active^ != next_i {
						active^ = next_i
						changed = true
					}
					mark_state_dirty(cx)
				} else if palette_take_key(cx, VK_HOME) {
					cx.win.focus_via_keyboard = true
					focus_target = 0
					if active^ != 0 {
						active^ = 0
						changed = true
					}
					mark_state_dirty(cx)
				} else if palette_take_key(cx, VK_END) {
					cx.win.focus_via_keyboard = true
					last_i := len(labels) - 1
					focus_target = last_i
					if active^ != last_i {
						active^ = last_i
						changed = true
					}
					mark_state_dirty(cx)
				} else if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) {
					cx.win.focus_via_keyboard = true
					if active^ != i {
						active^ = i
						mark_state_dirty(cx)
						changed = true
					}
				}
			}
		}
		if text != "" {
			a11y_annotate(cx, .Button, text, i == active^ ? tr(cx, "selected") : "")
		}
		pop_box(cx)
	}
	if focus_target >= 0 && focus_target < len(seg_ids) && seg_ids[focus_target] != 0 {
		cx.win.focus_id = seg_ids[focus_target]
	}
	rtl_mirror_children(cx, group)
	pop_box(cx) // group
	return changed
}

Stepper_Options :: struct {
	step:      f32, // 0 = 1
	min, max:  f32, // min == max = unbounded
	decimals:  int, // shown fraction digits (0 = integers)
	width_dip: f32, // value label width (0 = 64 in default mode; 0 = hide value in compact mode)
	disabled:  bool,
	compact:   bool, // true = compact 20x28 vertical up/down chevron buttons
}

// stepper_btn builds one zero-overflow -/+ step button of the horizontal
// stepper. The compact vertical stepper uses stepper_arrow instead.
@(private)
stepper_btn :: proc(
	cx: ^Context,
	label_key: string,
	text: string,
	w_dip, h_dip: f32,
	radii: [4]f32,
	salt: uintptr,
	disabled: bool,
	bordered: bool,
	loc := #caller_location,
) -> (id: Box_ID, clicked: bool) {
	the := cx.theme
	base := the.colors.surface
	fg := disabled ? disabled_color(the, the.colors.fg) : the.colors.fg
	if disabled {
		base = color_mix(base, the.colors.bg, 0.45)
	}
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
	if bordered {
		flags += {.Draw_Border}
	}
	if disabled {
		flags += {.Disabled}
	}
	b := push_box(cx, {
		label       = label_key,
		salt        = salt,
		flags       = flags,
		layout_axis = .Horizontal,
		align       = .Center,
		justify     = .Center,
		size_spec   = {size_fixed(w_dip), h_dip > 0 ? size_fixed(h_dip) : SIZE_GROW},
		padding     = {0, 0, 0, 0},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			bg_color      = base,
			border_color  = the.colors.border,
			border_width  = bordered ? 1 : 0,
			corner_radii  = radii,
			text_color    = fg,
			font_size_dip = the.metrics.font_body,
		},
		text = text,
	}, loc)
	if b == nil {
		return 0, false
	}
	id = b.id
	if b.state != nil && !disabled {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := color_mix(base, the.colors.elevated, hover)
		c = color_mix(c, color_mix(the.colors.elevated, the.colors.fg, 0.08), active)
		b.style.bg_color = c
	}
	if cx.win.focus_id == b.id && cx.win.focus_via_keyboard && !disabled {
		b.flags += {.Draw_Border}
		b.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
		b.style.border_color = focus_ring_color(the, base)
	}
	if !disabled {
		if was_clicked(cx, b.id) > 0 {
			clicked = true
			cx.win.focus_id = b.id
		} else if !cx.input.consumed && cx.win.focus_id == b.id &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
			cx.win.focus_via_keyboard = true
			clicked = true
		}
	}
	pop_box(cx)
	return id, clicked
}

// stepper_snap rounds v to lo plus a multiple of step, inside hi, as MyGo's
// snap. A bounded stepper without a step keeps its value.
@(private)
stepper_snap :: proc(v, lo, hi, step: f32) -> f32 {
	snapped := v
	if step > 0 {
		snapped = lo + f32(math.round(f64((v - lo) / step))) * step
	}
	return clamp(snapped, lo, hi)
}

// stepper_arrow builds one arrow cell of the compact stepper: MyGo's stepper
// arrow, clickable and hoverable but never disabled, so it stays in the hit
// tree and the whole column keeps a single focus stop. `can` gates stepping
// and the chevron color. A press steps at once and again as it is held, faster
// after 400 ms, at MyGo's 80 ms cadence.
@(private)
stepper_arrow :: proc(cx: ^Context, up: bool, can: bool, salt: uintptr, loc := #caller_location) -> (id: Box_ID, stepped: bool, activated: bool) {
	the := cx.theme
	base := the.colors.surface
	b := push_box(cx, {
		label       = up ? "stepper-up" : "stepper-down",
		salt        = salt,
		flags       = {.Clickable, .Draw_Bg},
		size_spec   = {size_fixed(20), size_fixed(14)},
		style       = {bg_color = base},
	}, loc)
	if b == nil {
		return 0, false, false
	}
	id = b.id
	// MyGo's arrow: a two-segment chevron, 1.5 px stroke, spanning
	// d = 0.22 of the cell height each side of centre. A bound the value
	// cannot pass leaves the chevron in TextMuted at half alpha.
	fg := the.colors.fg
	if !can {
		fg = the.colors.fg_muted
		fg[3] *= 0.5
	}
	d := f32(14) * 0.22
	cx_pt, cy_pt := f32(10), f32(7)
	hi := up ? cy_pt - d * 0.5 : cy_pt + d * 0.5
	lo := up ? cy_pt + d * 0.5 : cy_pt - d * 0.5
	_ = draw_line(cx, {cx_pt - d, lo}, {cx_pt, hi}, 1.5, fg, loc)
	_ = draw_line(cx, {cx_pt, hi}, {cx_pt + d, lo}, 1.5, fg, loc)
	if b.state != nil {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := color_mix(base, disclosure_hover_bg(the), hover)
		c = color_mix(c, pressed_color(the, base), active)
		b.style.bg_color = c
	}
	st := b.state
	if st == nil {
		pop_box(cx)
		return id, false, false
	}
	// MyGo's Pressed: the primary button is down on this arrow, wherever the
	// pointer has since gone. A press inside a single frame reads as pressed
	// here because the host keeps it down across the build (§3.3).
	pressed := .Left in cx.input.buttons_down && box_pointer_contains(cx, b, cx.input.mouse_pos)
	activated = pressed || was_clicked(cx, b.id) > 0
	if pressed && can {
		held := max(i64(0), cx.win.now_ns - st.hold_start_ns)
		if st.hold_start_ns == 0 {
			st.hold_start_ns = cx.win.now_ns
			st.hold_steps = 0
			held = 0
		}
		due := i32(1)
		if held > 400_000_000 {
			due += i32((held - 400_000_000) / 80_000_000)
		}
		for st.hold_steps < due {
			st.hold_steps += 1
			stepped = true
		}
		request_frame_in(cx, 0.080)
	} else {
		// A click that presses and releases inside one frame never ran the hold
		// branch above, so the click itself is its single step. A release in a
		// later frame finds hold_start_ns set by its press frame and must not
		// step twice.
		if can && was_clicked(cx, b.id) > 0 && st.hold_start_ns == 0 {
			stepped = true
		}
		st.hold_start_ns = 0
		st.hold_steps = 0
	}
	pop_box(cx)
	return id, stepped, activated
}

// stepper steps a value with - / + buttons (or compact vertical chevrons);
// the buttons disable themselves at the bounds. Returns true on the frame it
// changes.
stepper :: proc(cx: ^Context, value: ^f32, opts: Stepper_Options = {}, salt: uintptr = 0, loc := #caller_location) -> (changed: bool) {
	the := cx.theme
	if value == nil {
		return false
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	step := opts.step != 0 ? opts.step : 1
	bounded := opts.min != opts.max
	at_min := bounded && value^ <= opts.min
	at_max := bounded && value^ >= opts.max
	r := the.metrics.radius_sm
	h := opts.compact ? f32(28) : the.metrics.control_h

	row := push_box(cx, {
		label       = "stepper",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(h)},
		gap         = 4,
		align       = .Center,
	}, loc)
	if row == nil {
		return false
	}
	text := fmt.tprintf("%.*f", max(opts.decimals, 0), value^)
	a11y_annotate(cx, .Other, tr(cx, "stepper"), text)

	dec_id, inc_id: Box_ID
	col_id: Box_ID
	if opts.compact {
		if opts.width_dip > 0 {
			_ = leaf(cx, {
				label       = "stepper-value",
				size_spec   = {size_fixed(opts.width_dip), SIZE_GROW},
				flags       = {.Draw_Bg, .Draw_Border, .Draw_Text},
				style       = {
					bg_color      = the.colors.bg,
					border_color  = the.colors.border,
					border_width  = 1,
					corner_radii  = {r, r, r, r},
					text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
					font_size_dip = the.metrics.font_body,
				},
				text_align  = .Center,
				text_valign = .Center,
				text        = text,
			}, loc)
		}
		col := push_box(cx, {
			label       = "stepper-compact",
			salt        = salt ~ 0x33,
			layout_axis = .Vertical,
			size_spec   = {size_fixed(20), size_fixed(28)},
			flags       = {.Draw_Bg, .Draw_Border, .Clip, .Focusable},
			style       = {
				bg_color     = the.colors.surface,
				border_color = the.colors.border,
				border_width = 1,
				corner_radii = {r, r, r, r},
			},
		}, loc)
		col_id = col != nil ? col.id : 0
		up_id, dn_id: Box_ID
		if col != nil {
			up_can := !eff_disabled && !at_max
			dn_can := !eff_disabled && !at_min
			up_id, up_stepped, up_activated := stepper_arrow(cx, true, up_can, salt + 2, loc)
			dn_id, dn_stepped, dn_activated := stepper_arrow(cx, false, dn_can, salt + 1, loc)
			inc_id, dec_id = up_id, dn_id
			// MyGo's arrows are not .Focusable: a press on one focuses the
			// column (flagOwnRing), so the whole stepper is a single focus stop.
			if up_activated || dn_activated {
				cx.win.focus_id = col.id
			}
			steps := i32(0)
			if up_stepped {
				steps += 1
			}
			if dn_stepped {
				steps -= 1
			}
			if steps != 0 {
				// MyGo snaps to lo plus multiples of step, then clamps.
				v := value^
				for _ in 0 ..< abs(int(steps)) {
					v += f32(int(steps) > 0 ? 1 : -1) * step
					if bounded {
						v = clamp(v, opts.min, opts.max)
					}
				}
				if v != value^ {
					value^ = bounded ? stepper_snap(v, opts.min, opts.max, step) : v
					changed = true
				}
			}
			if cx.win.focus_id == col.id && cx.win.focus_via_keyboard {
				disclosure_apply_focus_ring(cx, col, the.colors.surface, eff_disabled)
			}
			pop_box(cx) // col
		}
	} else {
		radii := [4]f32{r, r, r, r}
		minus_id, minus_clicked := stepper_btn(cx, "-", "−", h, 0, radii, salt + 1, eff_disabled || at_min, true, loc)
		dec_id = minus_id
		if minus_clicked {
			value^ = bounded ? max(value^ - step, opts.min) : value^ - step
			changed = true
		}
		_ = leaf(cx, {
			label       = "stepper-value",
			size_spec   = {size_fixed(opts.width_dip > 0 ? opts.width_dip : 64), SIZE_GROW},
			flags       = {.Draw_Bg, .Draw_Border, .Draw_Text},
			style       = {
				bg_color      = the.colors.bg,
				border_color  = the.colors.border,
				border_width  = 1,
				corner_radii  = radii,
				text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
				font_size_dip = the.metrics.font_body,
			},
			text_align  = .Center,
			text_valign = .Center,
			text        = text,
		}, loc)
		plus_id, plus_clicked := stepper_btn(cx, "+", "+", h, 0, radii, salt + 2, eff_disabled || at_max, true, loc)
		inc_id = plus_id
		if plus_clicked {
			value^ = bounded ? min(value^ + step, opts.max) : value^ + step
			changed = true
		}
	}

	// MyGo's stepper keys on the focused column: Up/Right step up, Down/Left
	// step down (Left/Right swap under RTL), Home goes to lo and End to hi.
	focused := opts.compact && col_id != 0 && cx.win.focus_id == col_id ||
		(!opts.compact && ((dec_id != 0 && cx.win.focus_id == dec_id) || (inc_id != 0 && cx.win.focus_id == inc_id)))
	if !eff_disabled && !cx.input.consumed && focused {
		rtl := is_rtl(cx)
		take_inc := palette_take_key(cx, VK_UP) || palette_take_key(cx, rtl ? VK_LEFT : VK_RIGHT)
		take_dec := palette_take_key(cx, VK_DOWN) || palette_take_key(cx, rtl ? VK_RIGHT : VK_LEFT)
		if take_inc {
			cx.win.focus_via_keyboard = true
			if !at_max {
				value^ = bounded ? min(value^ + step, opts.max) : value^ + step
				changed = true
			}
		} else if take_dec {
			cx.win.focus_via_keyboard = true
			if !at_min {
				value^ = bounded ? max(value^ - step, opts.min) : value^ - step
				changed = true
			}
		} else if bounded && palette_take_key(cx, VK_HOME) {
			cx.win.focus_via_keyboard = true
			if value^ != opts.min {
				value^ = opts.min
				changed = true
			}
		} else if bounded && palette_take_key(cx, VK_END) {
			cx.win.focus_via_keyboard = true
			if value^ != opts.max {
				value^ = opts.max
				changed = true
			}
		}
	}

	if changed {
		mark_state_dirty(cx)
	}
	rtl_mirror_children(cx, row)
	pop_box(cx) // row
	return changed
}

// ---------------------------------------------------------------- collapsible / accordion

// disclosure_hover_bg returns MyGo's SurfaceHover token (theme.colors.elevated),
// falling back to a tinted bg when a theme's elevated equals bg (e.g. odui_light).
disclosure_hover_bg :: proc(the: ^Theme) -> [4]f32 {
	if color_is(the.colors.elevated, the.colors.bg) {
		return hover_color(the, the.colors.bg)
	}
	return the.colors.elevated
}

// disclosure_apply_hover_active blends a disclosure header's background smoothly
// from transparent (matching hover_bg's RGB to avoid dark premul fringes) to
// SurfaceHover (`elevated`) on hover and SurfacePressed on active press.
disclosure_apply_hover_active :: proc(cx: ^Context, b: ^Box, eff_disabled: bool) {
	if b == nil || b.state == nil || eff_disabled {
		return
	}
	the := cx.theme
	hover := clamp(b.state.hot_t, 0, 1)
	active := clamp(b.state.active_t, 0, 1)
	if hover <= 0.001 && active <= 0.001 {
		return
	}
	hover_bg := disclosure_hover_bg(the)
	transparent_hover := [4]f32{hover_bg[0], hover_bg[1], hover_bg[2], 0}
	c := color_mix(transparent_hover, hover_bg, hover)
	if active > 0.001 {
		pressed_bg := color_mix(hover_bg, the.colors.fg, 0.06)
		c = color_mix(c, pressed_bg, active)
	}
	b.style.bg_color = c
}

// disclosure_apply_focus_ring paints a DPI-scaled inward 2 DIP focus ring on
// keyboard focus (matching MyGo's FocusRingWidth = 2 inside clipped containers),
// trimming box padding by the border width so text and icons never shift on focus.
disclosure_apply_focus_ring :: proc(cx: ^Context, b: ^Box, base_bg: [4]f32, eff_disabled: bool) {
	if b == nil || eff_disabled || cx.win.focus_id != b.id || !cx.win.focus_via_keyboard {
		return
	}
	bw_px := odui_base.dip_to_px(2, cx.dpi_scale)
	delta := max(f32(0), bw_px - b.style.border_width)
	b.flags += {.Draw_Border}
	b.style.border_width = bw_px
	b.style.border_color = focus_ring_color(cx.theme, base_bg)
	for i in 0 ..< 4 {
		b.padding[i] = max(f32(0), b.padding[i] - delta)
	}
}

// disclosure_step_progress eases a disclosure header's open progress [0..1]
// in `b.state.custom_f32[0]`, snapping immediately on first build or when
// `-define:ODUI_REDUCE_MOTION=true` is set.
disclosure_step_progress :: proc(cx: ^Context, b: ^Box, open: bool) -> f32 {
	target: f32 = open ? 1 : 0
	if b == nil || b.state == nil {
		return target
	}
	when #config(ODUI_REDUCE_MOTION, false) {
		b.state.custom_f32[0] = target
		return target
	}
	if b.state.prev_built == 0 {
		b.state.custom_f32[0] = target
		return target
	}
	cur := b.state.custom_f32[0]
	if cx.dt > 0 {
		if abs(target - cur) <= ANIM_EPSILON {
			b.state.custom_f32[0] = target
		} else {
			k := cx.win.anim_k > 0 ? cx.win.anim_k : 1
			cur += (target - cur) * k
			if abs(target - cur) <= ANIM_EPSILON {
				b.state.custom_f32[0] = target
			} else {
				b.state.custom_f32[0] = cur
				request_frame_in(cx, ANIM_FRAME_S)
			}
		}
	} else if abs(target - cur) > ANIM_EPSILON {
		request_frame_in(cx, ANIM_FRAME_S)
	}
	return clamp(b.state.custom_f32[0], 0, 1)
}

// disclosure_chevron renders the 16x16 disclosure chevron matching MyGo:
// - collapsible (`accordion_mode == false`): Right (Left in RTL) -> Down (90 deg)
// - accordion   (`accordion_mode == true`):  Down -> Up (180 deg)
// At rest (0 or 1) it emits the crisp axis-aligned atlas glyph; in flight it
// smoothly rotates around its center.
disclosure_chevron :: proc(
	cx: ^Context,
	progress: f32,
	size_dip: f32,
	color: [4]f32,
	accordion_mode: bool,
	loc := #caller_location,
) -> ^Box {
	t := clamp(progress, 0, 1)
	icon: Icon
	xform: Mat4
	origin: [2]f32
	if accordion_mode {
		if t <= 0.001 {
			icon = .Chevron_Down
		} else if t >= 0.999 {
			icon = .Chevron_Up
		} else {
			icon = .Chevron_Down
			xform = mat4_rotate_z(math.PI * t)
			origin = {size_dip * 0.5, size_dip * 0.5}
		}
	} else {
		rtl := is_rtl(cx)
		closed_icon: Icon = rtl ? .Chevron_Left : .Chevron_Right
		if t <= 0.001 {
			icon = closed_icon
		} else if t >= 0.999 {
			icon = .Chevron_Down
		} else {
			icon = closed_icon
			dir: f32 = rtl ? -1 : 1
			xform = mat4_rotate_z(dir * (math.PI * 0.5) * t)
			origin = {size_dip * 0.5, size_dip * 0.5}
		}
	}
	return leaf(cx, {
		icon             = icon,
		flags            = {.Draw_Text},
		size_spec        = {size_fixed(size_dip), size_fixed(size_dip)},
		transform        = xform,
		transform_origin = origin,
		style            = {text_color = color},
	}, loc)
}

// collapsible_begin draws a header that toggles `open`; when open it leaves
// an indented body container on the stack so the caller builds the content,
// then calls collapsible_end. Returns false (with nothing left open) when the
// section is collapsed.
collapsible_begin :: proc(cx: ^Context, open: ^bool, title: string, salt: uintptr = 0, loc := #caller_location) -> bool {
	the := cx.theme
	if open == nil {
		return false
	}
	eff_disabled := is_disabled(cx)
	section := push_box(cx, {
		label       = "collapsible",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = 0,
	}, loc)
	if section == nil {
		return false
	}
	hdr_flags := Box_Flags{.Clickable, .Draw_Bg}
	if eff_disabled {
		hdr_flags += {.Disabled}
	} else {
		hdr_flags += {.Focusable}
	}
	r := the.metrics.radius_sm
	header := push_box(cx, {
		label       = "collapsible-header",
		layout_axis = .Horizontal,
		size_spec   = {size_children(), Size_Spec{kind = .Children_Sum, min_dip = 28, strictness = 1.0}},
		padding     = {2, 4, 8, 4},
		gap         = 4,
		align       = .Center,
		cursor      = eff_disabled ? .Not_Allowed : .Pointer,
		flags       = hdr_flags,
		style       = {
			corner_radii = {r, r, r, r},
		},
	}, loc)
	prog: f32 = open^ ? 1 : 0
	if header != nil {
		if !eff_disabled {
			toggled := false
			if was_clicked(cx, header.id) > 0 {
				toggled = true
				cx.win.focus_id = header.id
			} else if !cx.input.consumed && cx.win.focus_id == header.id &&
			          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
				cx.win.focus_via_keyboard = true
				toggled = true
			}
			if toggled {
				open^ = !open^
				mark_state_dirty(cx)
			}
		}
		disclosure_apply_hover_active(cx, header, eff_disabled)
		disclosure_apply_focus_ring(cx, header, header.style.bg_color, eff_disabled)
		prog = disclosure_step_progress(cx, header, open^)
		if title != "" {
			a11y_annotate_id(cx, header.id, .Button, title, open^ ? tr(cx, "expanded") : tr(cx, "collapsed"))
		}
	}
	icon_color := eff_disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
	text_color := eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg
	disclosure_chevron(cx, prog, 16, icon_color, false, loc)
	_ = leaf(cx, {
		flags     = {.Draw_Text, .Text_Optical_Center},
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = text_color,
			font_size_dip = the.metrics.font_body,
			font_weight   = text_role_weight(the.metrics, .Body),
		},
		text      = title,
	}, loc)
	a11y_annotate(cx, .None, "", "")
	if header != nil {
		rtl_mirror_children(cx, header)
	}
	pop_box(cx) // header
	if !open^ {
		pop_box(cx) // section
		return false
	}
	// Logical LTR padding; collapsible_end calls rtl_mirror_children(cx, body)
	// which mirrors padding[0] <-> padding[2] once in RTL.
	body := push_box(cx, {
		label       = "collapsible-body",
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		padding     = {22, 4, 0, 4},
		gap         = the.metrics.space_sm,
	}, loc)
	if body == nil {
		pop_box(cx) // section
		return false
	}
	return true
}

collapsible_end :: proc(cx: ^Context) {
	if cx.parent_depth > 0 {
		rtl_mirror_children(cx, cx.parent_stack[cx.parent_depth])
	}
	pop_box(cx) // body
	pop_box(cx) // section
}

@(private)
accordion_render :: proc(
	cx: ^Context,
	single_open: ^int,
	multi_open: []bool,
	titles: []string,
	build: proc(cx: ^Context, section: int, data: rawptr),
	data: rawptr,
	salt: uintptr,
	loc := #caller_location,
) {
	the := cx.theme
	n := len(titles)
	if n == 0 {
		return
	}
	eff_disabled := is_disabled(cx)
	r := the.metrics.radius_sm
	r_in := max(f32(0), r - 1)
	stack_flags := Box_Flags{.Draw_Bg, .Draw_Border, .Clip}
	if eff_disabled {
		stack_flags += {.Disabled}
	}
	stack := push_box(cx, {
		label       = "accordion",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		flags       = stack_flags,
		style       = {
			bg_color     = the.colors.bg,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {r, r, r, r},
		},
	}, loc)
	if stack == nil {
		return
	}
	hdr_ids: [64]Box_ID
	focus_target := -1
	for title, i in titles {
		sec_salt := uintptr(i + 1)
		if i > 0 {
			_ = leaf(cx, {
				label     = "accordion-sep",
				salt      = (sec_salt << 2) | 1,
				size_spec = {SIZE_GROW, size_fixed(1)},
				flags     = {.Draw_Bg},
				style     = {bg_color = the.colors.border},
			}, loc)
		}
		is_open := single_open != nil ? (i == single_open^) : (i < len(multi_open) && multi_open[i])
		hdr_flags := Box_Flags{.Clickable, .Draw_Bg}
		if eff_disabled {
			hdr_flags += {.Disabled}
		} else {
			hdr_flags += {.Focusable}
		}
		top_r := i == 0 ? r_in : 0
		bot_r := (i == n - 1 && !is_open) ? r_in : 0
		header := push_box(cx, {
			label       = "accordion-header",
			salt        = (sec_salt << 2) | 2,
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, Size_Spec{kind = .Children_Sum, min_dip = 40, strictness = 1.0}},
			padding     = {12, 10, 12, 10},
			gap         = 8,
			align       = .Center,
			cursor      = eff_disabled ? .Not_Allowed : .Pointer,
			flags       = hdr_flags,
			style       = {
				bg_color     = [4]f32{},
				corner_radii = {top_r, top_r, bot_r, bot_r},
			},
		}, loc)
		if header != nil {
			if i < len(hdr_ids) {
				hdr_ids[i] = header.id
			}
			toggled := false
			if !eff_disabled {
				if was_clicked(cx, header.id) > 0 {
					cx.win.focus_id = header.id
					toggled = true
				} else if !cx.input.consumed && cx.win.focus_id == header.id {
					if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) {
						cx.win.focus_via_keyboard = true
						toggled = true
					} else if palette_take_key(cx, VK_DOWN) {
						cx.win.focus_via_keyboard = true
						focus_target = min(i + 1, n - 1)
					} else if palette_take_key(cx, VK_UP) {
						cx.win.focus_via_keyboard = true
						focus_target = max(i - 1, 0)
					} else if palette_take_key(cx, VK_HOME) {
						cx.win.focus_via_keyboard = true
						focus_target = 0
					} else if palette_take_key(cx, VK_END) {
						cx.win.focus_via_keyboard = true
						focus_target = n - 1
					}
				}
			}
			if toggled {
				if single_open != nil {
					single_open^ = is_open ? -1 : i
				} else if i < len(multi_open) {
					multi_open[i] = !is_open
				}
				mark_state_dirty(cx)
				is_open = !is_open
				if i == n - 1 {
					br_px := is_open ? f32(0) : odui_base.dip_to_px(r_in, cx.dpi_scale)
					header.style.corner_radii[2] = br_px
					header.style.corner_radii[3] = br_px
				}
			}
			disclosure_apply_hover_active(cx, header, eff_disabled)
			disclosure_apply_focus_ring(cx, header, the.colors.bg, eff_disabled)
			prog := disclosure_step_progress(cx, header, is_open)
			_ = leaf(cx, {
				flags     = {.Draw_Text, .Text_Optical_Center},
				size_spec = {size_text(), size_text()},
				style     = {
					text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
					font_size_dip = the.metrics.font_body,
					font_weight   = 500,
				},
				text = title,
			}, loc)
			a11y_annotate(cx, .None, "", "")
			flex(cx)
			icon_color := eff_disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
			disclosure_chevron(cx, prog, 16, icon_color, true, loc)
			if title != "" {
				a11y_annotate_id(cx, header.id, .Button, title, is_open ? tr(cx, "expanded") : tr(cx, "collapsed"))
			}
			rtl_mirror_children(cx, header)
			pop_box(cx) // header
		}
		if is_open && build != nil {
			body := push_box(cx, {
				label       = "accordion-body",
				salt        = (sec_salt << 2) | 3,
				layout_axis = .Vertical,
				size_spec   = {SIZE_GROW, size_children()},
				padding     = {12, 0, 12, 12},
				gap         = the.metrics.space_sm,
			}, loc)
			if body != nil {
				build(cx, i, data)
				rtl_mirror_children(cx, body)
				pop_box(cx) // body
			}
		}
	}
	if focus_target >= 0 && focus_target < len(hdr_ids) && hdr_ids[focus_target] != 0 {
		cx.win.focus_id = hdr_ids[focus_target]
		cx.win.needs_redraw = true
	}
	pop_box(cx) // stack
}

// accordion is a stack of sections where at most one is open (open == -1:
// none). `build` is called for the open section, inside its box.
accordion :: proc(
	cx: ^Context,
	open: ^int,
	titles: []string,
	build: proc(cx: ^Context, section: int, data: rawptr),
	data: rawptr,
	salt: uintptr = 0,
	loc := #caller_location,
) {
	if open == nil || len(titles) == 0 {
		return
	}
	accordion_render(cx, open, nil, titles, build, data, salt, loc)
}

// accordion_multi is an accordion where each section toggles independently.
accordion_multi :: proc(
	cx: ^Context,
	open: []bool,
	titles: []string,
	build: proc(cx: ^Context, section: int, data: rawptr),
	data: rawptr,
	salt: uintptr = 0,
	loc := #caller_location,
) {
	if len(open) == 0 || len(titles) == 0 {
		return
	}
	accordion_render(cx, nil, open, titles, build, data, salt, loc)
}

// ---------------------------------------------------------------- breadcrumbs / form / alert

// breadcrumbs draws a path; returns the index of a clicked part (-1 = none).
// The last part is not clickable: it is the current location.
breadcrumbs :: proc(cx: ^Context, parts: []string, salt: uintptr = 0, loc := #caller_location) -> (clicked: int) {
	the := cx.theme
	clicked = -1
	eff_disabled := is_disabled(cx)
	row := push_box(cx, {
		label       = "breadcrumbs",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(26)},
		gap         = 2,
		align       = .Center,
	}, loc)
	if row == nil {
		return -1
	}
	for text, i in parts {
		last := i == len(parts) - 1
		part_flags := Box_Flags{.Draw_Text}
		if !last {
			part_flags += {.Clickable, .Focusable, .Draw_Bg}
			if eff_disabled {
				part_flags += {.Disabled}
			}
		}
		part := leaf(cx, {
			label       = text,
			salt        = uintptr(i),
			flags       = part_flags,
			size_spec   = {size_text(), SIZE_GROW},
			padding     = {6, 2, 6, 2},
			text_valign = .Center,
			style       = {
				bg_color      = [4]f32{},
				corner_radii  = {6, 6, 6, 6},
				text_color    = last ? the.colors.fg : the.colors.fg_muted,
				font_size_dip = the.metrics.font_body,
				font_weight   = last ? 500 : 0,
			},
			text = text,
		}, loc)
		if part != nil {
			if !last {
				if text != "" {
					a11y_annotate_id(cx, part.id, .Button, text, "")
				}
				if part.state != nil && !eff_disabled {
					hover := clamp(part.state.hot_t, 0, 1)
					if hover > 0.001 {
						part.style.bg_color = color_mix([4]f32{}, the.colors.fg, 0.06 * hover)
						part.style.text_color = color_mix(the.colors.fg_muted, the.colors.fg, hover)
					}
				}
				if cx.win.focus_id == part.id && cx.win.focus_via_keyboard && !eff_disabled {
					part.flags += {.Draw_Border}
					part.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
					part.style.border_color = focus_ring_color(the, {})
				}
				if !eff_disabled {
					if was_clicked(cx, part.id) > 0 {
						clicked = i
						request_frame_in(cx, 0)
					} else if !cx.input.consumed && cx.win.focus_id == part.id &&
					          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
						cx.win.focus_via_keyboard = true
						clicked = i
						mark_state_dirty(cx)
					}
				}
			}
		}
		if !last {
			icon_leaf(cx, is_rtl(cx) ? .Chevron_Left : .Chevron_Right, 10, the.colors.fg_muted, loc)
		}
	}
	rtl_mirror_children(cx, row)
	pop_box(cx) // row
	return clicked
}


// alert is a modal question with buttons: `picked` is the button index on the
// frame it is chosen (Enter picks `default_index`, Escape and the close button
// return `cancel_index`), and `open` is cleared then.
alert :: proc(
	cx: ^Context,
	open: ^bool,
	title, message: string,
	buttons: []string,
	default_index: int = 0,
	cancel_index: int = -1,
	width_dip: f32 = 380,
	loc := #caller_location,
) -> (picked: int) {
	picked = -1
	if open == nil || !open^ || len(buttons) == 0 {
		return -1
	}
	d := dialog_begin(cx, title, width_dip, true, true, loc)
	if d.popup.id == 0 {
		open^ = false
		return -1
	}
	msg := leaf(cx, {
		label     = "alert-message",
		flags     = {.Draw_Text, .Wrap_Text},
		size_spec = {SIZE_GROW, size_text()},
		style     = {text_color = cx.theme.colors.fg, font_size_dip = cx.theme.metrics.font_body},
		text      = message,
	}, loc)
	if msg != nil && message != "" {
		a11y_annotate(cx, .Label, message, "")
	}
	p, ok := dialog_buttons(cx, d, buttons, default_index, cancel_index, loc)
	if ok {
		picked = p
	} else if d.close {
		picked = cancel_index
	}
	if picked >= 0 || d.close {
		d.popup.open = false
		open^ = false
	}
	dialog_end(cx, d)
	return picked
}
