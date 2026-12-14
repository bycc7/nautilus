package odui_ui

// Unified Response-returning interactive controls.
// Rules:
// - Every control forwards `loc := #caller_location` (odui.md §2.2 contract A).
// - Every control uses a fixed internal `opts.label` so dynamic display text
//   never changes Box_ID or drops focus/hover animation.
// - Every control respects both `opts.disabled` and `core.is_disabled(cx)`.
// - Value-mutating controls take a pointer, guard mutation on `!cx.input.consumed`
//   (rebuild-pass idempotency), set `r.changed = true`, and call `mark_state_dirty`.

import "base:runtime"
import "core:fmt"
import "core:strings"
import core "odui:core"
import odui_shape "odui:text/shape"

// ---------------------------------------------------------------- button

Button_Opts :: struct {
	salt:          uintptr,
	width_dip:     f32,
	min_width_dip: f32,
	// fill_width stretches the button across its parent's content box, as a
	// plain button in a stretching column does (mygo's default: a button with
	// no width of its own takes the column's). False sizes it to its label.
	fill_width: bool,
	height_dip:     f32, // 0 = control_h
	pad_x_dip:      Maybe(f32), // nil = 14
	pad:            Maybe([4]f32), // overrides pad_x_dip when set
	variant:        Button_Variant,
	disabled:       bool,
	keep_focus:     bool, // true keeps win.focus_id on the active editor
	optical_center: bool, // true enables single-line cap-height optical centering
	tip:            string,
	// bg_color overrides the variant's fill (e.g. an accent tint for a
	// toggle's on state); the border and text color stay the variant's.
	bg_color:      Maybe([4]f32),
	// fg_color overrides the variant's text color (e.g. a destructive alert's
	// confirm, which mygo draws as a plain neutral button with danger text);
	// fill and border stay the variant's.
	fg_color:      Maybe([4]f32),
}

button :: proc(cx: ^Context, text: string, opts: Button_Opts = {}, loc := #caller_location) -> Response {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	base: [4]f32
	border: [4]f32
	fg := the.colors.fg
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Border, .Draw_Text}
	border_width: f32 = 1
	switch opts.variant {
	case .Primary:
		base = the.colors.primary
		border = {}
		border_width = 0
		fg = the.colors.on_primary
		flags = {.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
	case .Secondary:
		base = the.colors.surface
		border = the.colors.border
	case .Ghost:
		base = {}
		border = {}
		border_width = 0
		flags = {.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
	case .Danger:
		base = {}
		border = core.color_mix(the.colors.surface, the.colors.danger, 0.55)
		fg = the.colors.danger
	}
	if c, has := opts.bg_color.?; has {
		base = c
	}
	if c, has := opts.fg_color.?; has {
		fg = c
	}
	if opts.keep_focus {
		flags -= {.Focusable}
		flags += {.Keep_Focus}
	}
	if opts.optical_center {
		flags += {.Text_Optical_Center}
	}
	if eff_disabled {
		flags += {.Disabled}
		fg = core.color_mix(the.colors.fg, the.colors.surface, 0.45)
		base = core.color_mix(base, the.colors.surface, 0.6)
	}
	pad_x := opts.pad_x_dip.? or_else f32(14)
	pad := opts.pad.? or_else [4]f32{pad_x, 0, pad_x, 0}
	w_spec := opts.width_dip > 0 ? fixed(opts.width_dip) : (opts.fill_width ? SIZE_FILL : Size_Spec{kind = .Text_Content, min_dip = opts.min_width_dip})
	b := core.push_box(cx, {
		label       = "button", // fixed so dynamic `text` keeps Box_ID & focus stable
		salt        = opts.salt,
		flags       = flags,
		size_spec   = {w_spec, fixed(opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h)},
		padding     = pad,
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			bg_color      = base,
			border_color  = border,
			border_width  = border_width,
			corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color    = fg,
			font_size_dip = the.metrics.font_body,
		},
		text        = text,
	}, loc)
	if b == nil {
		return {}
	}
	core.a11y_annotate_id(cx, b.id, .Button, len(text) > 0 ? text : opts.tip, "")
	if opts.tip != "" && len(text) > 0 {
		core.a11y_annotate_description_id(cx, b.id, opts.tip)
	}
	if b.state != nil && !eff_disabled {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := base
		switch opts.variant {
		case .Secondary:
			c = core.color_mix(base, the.colors.elevated, hover)
			c = core.color_mix(c, core.color_mix(the.colors.elevated, the.colors.fg, 0.06), active)
		case .Ghost, .Danger:
			c = core.color_mix(base, core.color_mix(the.colors.elevated, the.colors.fg, 0.10), hover)
			c = core.color_mix(c, core.color_mix(the.colors.elevated, the.colors.fg, 0.16), active)
		case .Primary:
			c = core.color_mix(base, core.hover_color(the, base), hover)
			c = core.color_mix(c, core.pressed_color(the, base), active)
		}
		b.style.bg_color = c
	}
	base_focus_ring(cx, b, base, !eff_disabled)
	r := core.response_of(cx, b.id, eff_disabled)
	if !eff_disabled && base_take_activate(cx, b.id) {
		r.clicked = true
	}
	if opts.tip != "" {
		core.box_tooltip(cx, b.id, opts.tip, eff_disabled, loc)
	}
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- checkbox

Check_Opts :: struct {
	salt:          uintptr,
	disabled:      bool,
	tip:           string,
	row_h:         f32, // 0 = control_h_sm
	indeterminate: bool,
}

Checkbox_Opts :: Check_Opts

checkbox :: proc(cx: ^Context, checked: ^bool, text: string, opts: Check_Opts = {}, loc := #caller_location) -> Response {
	if checked == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	row_flags := Box_Flags{.Clickable}
	if eff_disabled {
		row_flags += {.Disabled}
	} else {
		row_flags += {.Focusable}
	}
	row_h_spec := opts.row_h > 0 ? fixed(opts.row_h) : Size_Spec{kind = .Children_Sum, min_dip = 16, strictness = 1.0}
	row_box := core.push_box(cx, {
		label       = "checkbox",
		salt        = opts.salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {fit(), row_h_spec},
		gap         = max(the.metrics.space_sm, the.metrics.space_xs * 2),
		align       = .Center,
	}, loc)
	if row_box == nil {
		return {}
	}
	r := core.response_of(cx, row_box.id, eff_disabled)
	if !eff_disabled && (r.clicked || base_take_activate(cx, row_box.id)) {
		checked^ = !checked^
		r.changed = true
		core.mark_state_dirty(cx)
	}
	a11y_val := opts.indeterminate ? "mixed" : (checked^ ? "on" : "off")
	core.a11y_annotate_id(cx, row_box.id, .Checkbox, text, a11y_val)
	if opts.tip != "" && text != "" {
		core.a11y_annotate_description_id(cx, row_box.id, opts.tip)
	}
	active_box := checked^ || opts.indeterminate
	box_bg := the.colors.bg
	box_border := core.color_mix(the.colors.border, the.colors.fg, 0.25)
	box_border_w: f32 = 1
	icon_color := the.colors.on_primary
	if active_box {
		box_bg = the.colors.primary
		box_border = the.colors.primary
	}
	if !eff_disabled && row_box.state != nil {
		hover := clamp(row_box.state.hot_t, 0, 1)
		if hover > 0.001 && !active_box {
			box_border = core.color_mix(box_border, the.colors.primary, hover)
		}
	}
	if !eff_disabled && cx.win.focus_id == row_box.id && cx.win.focus_via_keyboard {
		box_border = core.focus_ring_color(the, box_bg)
		box_border_w = 2
	}
	if eff_disabled {
		box_bg = active_box ? core.color_mix(the.colors.primary, the.colors.surface, 0.6) : core.color_mix(the.colors.bg, the.colors.surface, 0.7)
		box_border = the.colors.border
		icon_color = the.colors.fg_muted
	}
	box := core.push_box(cx, {
		salt      = opts.salt,
		flags     = {.Draw_Bg, .Draw_Border},
		size_spec = {fixed(16), fixed(16)},
		align     = .Center,
		justify   = .Center,
		style     = {
			bg_color     = box_bg,
			border_color = box_border,
			border_width = box_border_w,
			corner_radii = {4, 4, 4, 4},
		},
	}, loc)
	if box != nil {
		if opts.indeterminate {
			core.leaf(cx, {
				salt      = opts.salt,
				flags     = {.Draw_Bg},
				size_spec = {fixed(10), fixed(2)},
				style     = {
					bg_color     = icon_color,
					corner_radii = {1, 1, 1, 1},
				},
			}, loc)
		} else if checked^ {
			core.leaf(cx, {
				salt      = opts.salt,
				icon      = .Check,
				flags     = {.Draw_Text},
				size_spec = {fixed(10), fixed(10)},
				style     = {text_color = icon_color},
			}, loc)
		}
		core.pop_box(cx)
	}
	core.leaf(cx, {
		flags     = {.Draw_Text, .Text_Optical_Center},
		size_spec = {text_size(), text_size()},
		style     = {
			text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text      = text,
	}, loc)
	core.a11y_annotate(cx, .None, "", "")
	if opts.tip != "" {
		core.box_tooltip(cx, row_box.id, opts.tip, eff_disabled, loc)
	}
	core.rtl_mirror_children(cx, row_box)
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- checkbox group

// checkbox_group is a vertical multi-select column. When `title` is non-empty,
// it prepends a tri-state header row (unchecked / indeterminate / checked)
// that toggles every value and indents the children by 19 DIP. Rows use the
// compact 16 DIP mygo geometry. `values` is mutated in place; the return is
// the index changed this frame (0 for the header), or -1.
checkbox_group :: proc(
	cx: ^Context,
	values: []bool,
	labels: []string,
	salt: uintptr = 0,
	disabled: bool = false,
	title: string = "",
	loc := #caller_location,
) -> (changed: int) {
	the := cx.theme
	changed = -1
	n := min(len(values), len(labels))
	if n <= 0 {
		return -1
	}
	eff_disabled := disabled || core.is_disabled(cx)
	group := core.push_box(cx, {
		label       = "checkbox-group",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {fit(), fit()},
		gap         = 0,
	}, loc)
	if group == nil {
		return -1
	}
	child_pad: f32 = 0
	if title != "" {
		checked_count := 0
		for i in 0 ..< n {
			if values[i] {
				checked_count += 1
			}
		}
		all_on := checked_count == n
		some_on := checked_count > 0 && !all_on
		row_flags := Box_Flags{.Clickable, .Draw_Bg}
		if eff_disabled {
			row_flags += {.Disabled}
		} else {
			row_flags += {.Focusable}
		}
		header := core.push_box(cx, {
			label       = title,
			salt        = salt ~ 0x7A,
			flags       = row_flags,
			layout_axis = .Horizontal,
			size_spec   = {fit(), fixed(18)},
			gap         = the.metrics.space_sm,
			align       = .Center,
		}, loc)
		if header != nil {
			r := core.response_of(cx, header.id, eff_disabled)
			toggled := false
			if !eff_disabled {
				if r.clicked {
					cx.win.focus_id = header.id
					toggled = true
				} else if base_take_activate(cx, header.id) {
					cx.win.focus_via_keyboard = true
					toggled = true
				}
			}
			if toggled {
				target := !all_on
				for i in 0 ..< n {
					values[i] = target
				}
				all_on = target
				some_on = false
				changed = 0
				core.mark_state_dirty(cx)
			}
			core.a11y_annotate_id(cx, header.id, .Checkbox, title, all_on ? "on" : (some_on ? "mixed" : "off"))
			base_focus_ring(cx, header, the.colors.bg, !eff_disabled)
			box_bg := the.colors.bg
			box_border := core.color_mix(the.colors.border, the.colors.fg, 0.25)
			icon_color := the.colors.on_primary
			if all_on || some_on {
				box_bg = the.colors.primary
				box_border = the.colors.primary
			}
			if eff_disabled {
				box_bg = (all_on || some_on) ? core.color_mix(the.colors.primary, the.colors.surface, 0.6) : core.color_mix(the.colors.bg, the.colors.surface, 0.7)
				box_border = the.colors.border
				icon_color = the.colors.fg_muted
			}
			box := core.push_box(cx, {
				salt      = salt ~ 0x7B,
				flags     = {.Draw_Bg, .Draw_Border},
				size_spec = {fixed(16), fixed(16)},
				align     = .Center,
				justify   = .Center,
				style     = {
					bg_color     = box_bg,
					border_color = box_border,
					border_width = 1,
					corner_radii = {4, 4, 4, 4},
				},
			}, loc)
			if box != nil {
				if all_on {
					core.leaf(cx, {
						salt      = salt ~ 0x7C,
						icon      = .Check,
						flags     = {.Draw_Text},
						size_spec = {fixed(10), fixed(10)},
						style     = {text_color = icon_color},
					}, loc)
				} else if some_on {
					core.leaf(cx, {
						salt      = salt ~ 0x7C,
						flags     = {.Draw_Bg},
						size_spec = {fixed(10), fixed(2)},
						style     = {
							bg_color     = icon_color,
							corner_radii = {1, 1, 1, 1},
						},
					}, loc)
				}
				core.pop_box(cx)
			}
			core.leaf(cx, {
				flags     = {.Draw_Text, .Text_Optical_Center},
				size_spec = {text_size(), text_size()},
				style     = {
					text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
					font_size_dip = the.metrics.font_body,
				},
				text = title,
			}, loc)
			core.a11y_annotate(cx, .None, "", "")
			core.rtl_mirror_children(cx, header)
			core.pop_box(cx) // header
		}
		child_pad = 19
	}
	children := core.push_box(cx, {
		label       = "checkbox-group-items",
		salt        = salt ~ 0x7D,
		layout_axis = .Vertical,
		size_spec   = {fit(), fit()},
		padding     = {child_pad, 0, 0, 0},
		gap         = 6,
	}, loc)
	if children != nil {
		for i in 0 ..< n {
			r := checkbox(cx, &values[i], labels[i], {salt = salt + uintptr(i) + 1, disabled = eff_disabled, row_h = 16}, loc)
			if r.changed {
				changed = i
			}
		}
		core.rtl_mirror_children(cx, children)
		core.pop_box(cx) // children
	}
	core.rtl_mirror_children(cx, group)
	core.pop_box(cx)
	return changed
}

// ---------------------------------------------------------------- radio (generic)

radio :: proc(cx: ^Context, current: ^$T, value: T, text: string, opts: Check_Opts = {}, loc := #caller_location) -> Response {
	if current == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	row_flags := Box_Flags{.Clickable}
	if eff_disabled {
		row_flags += {.Disabled}
	} else {
		row_flags += {.Focusable}
	}
	row_h_spec := opts.row_h > 0 ? fixed(opts.row_h) : Size_Spec{kind = .Children_Sum, min_dip = 16, strictness = 1.0}
	row_box := core.push_box(cx, {
		label       = "radio",
		salt        = opts.salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {fit(), row_h_spec},
		gap         = max(the.metrics.space_sm, the.metrics.space_xs * 2),
		align       = .Center,
	}, loc)
	if row_box == nil {
		return {}
	}
	r := core.response_of(cx, row_box.id, eff_disabled)
	if !eff_disabled && (r.clicked || base_take_activate(cx, row_box.id)) && current^ != value {
		current^ = value
		r.changed = true
		core.mark_state_dirty(cx)
	}
	selected := current^ == value
	core.a11y_annotate_id(cx, row_box.id, .Radio, text, selected ? "selected" : "")
	if opts.tip != "" && text != "" {
		core.a11y_annotate_description_id(cx, row_box.id, opts.tip)
	}
	dot_bg := selected ? the.colors.primary : the.colors.bg
	dot_border := selected ? the.colors.primary : core.color_mix(the.colors.border, the.colors.fg, 0.25)
	dot_border_w: f32 = 1
	inner_c := the.colors.on_primary
	if !eff_disabled && row_box.state != nil {
		hover := clamp(row_box.state.hot_t, 0, 1)
		if hover > 0.001 && !selected {
			dot_border = core.color_mix(dot_border, the.colors.primary, hover)
		}
	}
	if !eff_disabled && cx.win.focus_id == row_box.id && cx.win.focus_via_keyboard {
		dot_border = core.focus_ring_color(the, dot_bg)
		dot_border_w = 2
	}
	if eff_disabled {
		dot_bg = selected ? core.color_mix(the.colors.primary, the.colors.surface, 0.6) : core.color_mix(the.colors.bg, the.colors.surface, 0.7)
		dot_border = the.colors.border
		inner_c = the.colors.fg_muted
	}
	dot := core.push_box(cx, {
		salt      = opts.salt,
		flags     = {.Draw_Bg, .Draw_Border},
		size_spec = {fixed(16), fixed(16)},
		align     = .Center,
		justify   = .Center,
		style     = {
			bg_color     = dot_bg,
			border_color = dot_border,
			border_width = dot_border_w,
			corner_radii = {8, 8, 8, 8},
		},
	}, loc)
	if dot != nil {
		if selected {
			core.leaf(cx, {
				flags     = {.Draw_Bg},
				size_spec = {fixed(6), fixed(6)},
				style     = {
					bg_color     = inner_c,
					corner_radii = {3, 3, 3, 3},
				},
			}, loc)
		}
		core.pop_box(cx)
	}
	core.leaf(cx, {
		flags     = {.Draw_Text, .Text_Optical_Center},
		size_spec = {text_size(), text_size()},
		style     = {
			text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text      = text,
	}, loc)
	core.a11y_annotate(cx, .None, "", "")
	if opts.tip != "" {
		core.box_tooltip(cx, row_box.id, opts.tip, eff_disabled, loc)
	}
	core.rtl_mirror_children(cx, row_box)
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- slider

Slider_Opts :: struct {
	salt:      uintptr,
	width_dip: f32, // 0 = 160 (ignored when fill == true)
	fill:      bool,
	disabled:  bool,
	tip:       string,
}

slider :: proc(cx: ^Context, value: ^f32, min_v, max_v: f32, opts: Slider_Opts = {}, loc := #caller_location) -> Response {
	if value == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	width_dip := opts.width_dip > 0 ? opts.width_dip : 160
	w_spec := opts.fill ? fill(1, 80) : fixed(width_dip)
	span := max_v - min_v
	if span == 0 {
		span = 1
	}
	rtl := core.is_rtl(cx)
	HIT_H :: f32(20)
	TRACK_H :: f32(6)
	THUMB_W :: f32(20)
	THUMB_H :: f32(16)

	parent_flags := Box_Flags{.Clickable}
	if eff_disabled {
		parent_flags += {.Disabled}
	} else {
		parent_flags += {.Focusable}
	}
	if rtl {
		parent_flags += {.RTL_Mirrored}
	}
	parent := core.push_box(cx, {
		label       = "slider",
		salt        = opts.salt,
		flags       = parent_flags,
		size_spec   = {w_spec, fixed(HIT_H)},
		layout_axis = .Horizontal,
		align       = .Center,
		cursor      = eff_disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Pointer,
	}, loc)
	if parent == nil {
		return {}
	}
	r := core.response_of(cx, parent.id, eff_disabled)
	state := parent.state
	if state != nil {
		dpi := max(cx.dpi_scale, 0.01)
		rect := state.prev_rect
		w_px := rect[2] - rect[0]
		thumb_w_px := THUMB_W * dpi
		if !eff_disabled && !cx.input.consumed && cx.win.pointer_capture == parent.id && .Left in cx.input.buttons_down && w_px > 1 {
			cx.win.focus_id = parent.id
			usable := w_px - thumb_w_px
			frac: f32
			if usable > 1 {
				frac = clamp((cx.input.mouse_pos[0] - (rect[0] + thumb_w_px * 0.5)) / usable, 0, 1)
			} else {
				frac = clamp((cx.input.mouse_pos[0] - rect[0]) / w_px, 0, 1)
			}
			if rtl {
				frac = 1 - frac
			}
			next := min_v + frac * span
			if next != value^ {
				value^ = next
				r.changed = true
				core.mark_state_dirty(cx)
			}
		}
		if !eff_disabled {
			if rv, claimed := core.a11y_take_range_value(cx, parent.id); claimed {
				next := clamp(rv, min_v, max_v)
				if next != value^ {
					value^ = next
					r.changed = true
					core.mark_state_dirty(cx)
				}
			}
		}
		if !eff_disabled && !cx.input.consumed && cx.win.focus_id == parent.id {
			for i in 0 ..< cx.input.key_count {
				chord := cx.input.key_chords[i]
				if .Ctrl in chord.mods || .Alt in chord.mods || .Super in chord.mods {
					continue
				}
				step := (.Shift in chord.mods ? f32(0.10) : f32(0.01)) * span
				big_step := f32(0.10) * span
				next := value^
				handled := true
				switch chord.vk_code {
				case core.VK_LEFT:
					next = value^ + (rtl ? step : -step)
				case core.VK_RIGHT:
					next = value^ + (rtl ? -step : step)
				case core.VK_DOWN:
					next = value^ - step
				case core.VK_UP:
					next = value^ + step
				case core.VK_NEXT:
					next = value^ - big_step
				case core.VK_PRIOR:
					next = value^ + big_step
				case core.VK_HOME:
					next = min_v
				case core.VK_END:
					next = max_v
				case:
					handled = false
				}
				if !handled {
					continue
				}
				for j in i + 1 ..< cx.input.key_count {
					cx.input.key_chords[j - 1] = cx.input.key_chords[j]
				}
				cx.input.key_count -= 1
				cx.win.focus_via_keyboard = true
				lo := min(min_v, max_v)
				hi := max(min_v, max_v)
				next = clamp(next, lo, hi)
				if next != value^ {
					value^ = next
					r.changed = true
					core.mark_state_dirty(cx)
				}
				break
			}
		}

		if opts.fill && w_px <= 1 {
			core.request_frame_in(cx, 1.0 / 120.0)
		}
		w_dip := w_px > 1 ? w_px / dpi : width_dip
		travel := max(0, w_dip - THUMB_W)
		frac_v := clamp((value^ - min_v) / span, 0, 1)
		fill_c := eff_disabled ? core.color_mix(the.colors.primary, the.colors.surface, 0.6) : the.colors.primary
		track_bg := the.colors.border
		if track := core.push_box(cx, {
			label       = "slider-track",
			salt        = opts.salt,
			flags       = {.Draw_Bg, .Clip},
			layout_axis = .Horizontal,
			size_spec   = {fill(), fixed(TRACK_H)},
			style       = {
				bg_color     = track_bg,
				corner_radii = {3, 3, 3, 3},
			},
		}, loc); track != nil {
			if !opts.fill || w_px > 1 {
				fill_w := frac_v > 0.0001 ? clamp(THUMB_W * 0.5 + travel * frac_v, 0, w_dip) : 0
				if rtl {
					core.leaf(cx, {size_spec = {fill(), fill()}}, loc)
					if fill_w > 0 {
						core.leaf(cx, {
							size_spec = {fixed(fill_w), fill()},
							flags     = {.Draw_Bg},
							style     = {bg_color = fill_c, corner_radii = {3, 3, 3, 3}},
						}, loc)
					}
				} else {
					if fill_w > 0 {
						core.leaf(cx, {
							size_spec = {fixed(fill_w), fill()},
							flags     = {.Draw_Bg},
							style     = {bg_color = fill_c, corner_radii = {3, 3, 3, 3}},
						}, loc)
					}
					core.leaf(cx, {size_spec = {fill(), fill()}}, loc)
				}
			} else if rtl {
				if frac_v < 0.9999 {
					core.leaf(cx, {size_spec = {frac_v <= 0.0001 ? fill() : fill(1 - frac_v), fill()}}, loc)
				}
				if frac_v > 0.0001 {
					core.leaf(cx, {
						size_spec = {frac_v >= 0.9999 ? fill() : fill(frac_v), fill()},
						flags     = {.Draw_Bg},
						style     = {bg_color = fill_c, corner_radii = {3, 3, 3, 3}},
					}, loc)
				}
			} else {
				if frac_v > 0.0001 {
					core.leaf(cx, {
						size_spec = {frac_v >= 0.9999 ? fill() : fill(frac_v), fill()},
						flags     = {.Draw_Bg},
						style     = {bg_color = fill_c, corner_radii = {3, 3, 3, 3}},
					}, loc)
				}
				if frac_v < 0.9999 {
					core.leaf(cx, {size_spec = {frac_v <= 0.0001 ? fill() : fill(1 - frac_v), fill()}}, loc)
				}
			}
			core.pop_box(cx)
		}

		visual_frac := rtl ? (1 - frac_v) : frac_v
		kb_focus := cx.win.focus_id == parent.id && cx.win.focus_via_keyboard && !eff_disabled
		held := eff_disabled ? f32(0) : clamp(state.active_t, 0, 1)
		if r.pressed && held <= 0 {
			held = 0.01
		}
		tv := core.slider_thumb_visual(the, eff_disabled, kb_focus, held)
		thumb_flags := Box_Flags{.Floating, .Draw_Bg, .Draw_Border}
		if !eff_disabled && tv.shadow_color[3] > 0.005 {
			thumb_flags += {.Draw_Shadow}
		}
		cx_dip := THUMB_W * 0.5 + travel * visual_frac
		cy_dip := HIT_H * 0.5
		core.leaf(cx, {
			label        = "slider-knob",
			salt         = opts.salt,
			flags        = thumb_flags,
			size_spec    = {fixed(tv.w), fixed(tv.h)},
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
		core.box_tooltip(cx, parent.id, opts.tip, eff_disabled, loc)
	}
	core.a11y_annotate_id(cx, parent.id, .Slider, opts.tip != "" ? opts.tip : "slider", fmt.tprintf("%g", value^))
	core.a11y_annotate_range_id(cx, parent.id, min_v, max_v, 0, value^)
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- text_input & text_area (buf + builder overload + field undo)

Text_Input_Opts :: struct {
	salt:           uintptr,
	width_dip:      f32, // 0 = 200
	height_dip:     f32, // 0 = control_h
	placeholder:    string,
	disabled:       bool,
	borderless:     bool, // true omits Draw_Bg/Draw_Border and uses compact padding
	optical_center: bool, // true enables single-line cap-height optical centering
	tip:            string,
}

Text_Area_Opts :: struct {
	salt:        uintptr,
	width_dip:   f32, // 0 = 320
	height_dip:  f32, // 0 = 120
	placeholder: string,
	disabled:    bool,
	tip:         string,
}

text_input :: proc{text_input_buf, text_input_builder}
text_area  :: proc{text_area_buf, text_area_builder}

@(private)
VK_Z :: u16(0x5A)
@(private)
VK_Y :: u16(0x59)

@(private)
field_undo_sync :: proc(u: ^core.Field_Undo, id: Box_ID, cur: string, cursor, anchor: int) {
	if u.owner == id && u.count > 0 {
		return
	}
	u.owner = id
	u.count = 0
	u.cursor = -1
	if len(cur) <= core.FIELD_UNDO_CAP {
		s := &u.snaps[0]
		copy(s.data[:len(cur)], cur)
		s.len = len(cur)
		s.cursor = cursor
		s.anchor = anchor
		u.count = 1
		u.cursor = 0
	}
}

@(private)
field_undo_push :: proc(u: ^core.Field_Undo, cur: string, cursor, anchor: int) {
	if len(cur) > core.FIELD_UNDO_CAP {
		return
	}
	// Avoid pushing a duplicate snapshot.
	if u.cursor >= 0 && u.cursor < u.count {
		prev := &u.snaps[u.cursor]
		if prev.len == len(cur) && string(prev.data[:prev.len]) == cur {
			prev.cursor = cursor
			prev.anchor = anchor
			return
		}
	}
	// Discard redo tail.
	next := u.cursor + 1
	if next >= core.FIELD_UNDO_DEPTH {
		// Shift ring left by 1.
		for i in 1 ..< core.FIELD_UNDO_DEPTH {
			u.snaps[i - 1] = u.snaps[i]
		}
		next = core.FIELD_UNDO_DEPTH - 1
	}
	s := &u.snaps[next]
	copy(s.data[:len(cur)], cur)
	s.len = len(cur)
	s.cursor = cursor
	s.anchor = anchor
	u.cursor = next
	u.count = next + 1
}

@(private)
ti_line_bounds :: proc(s: string, pos: int) -> (line_start, line_end: int) {
	p := clamp(pos, 0, len(s))
	ls := p
	for ls > 0 && s[ls - 1] != '\n' {
		ls -= 1
	}
	le := p
	for le < len(s) && s[le] != '\n' {
		le += 1
	}
	return ls, le
}

@(private)
ti_move_vertical :: proc(cx: ^Context, b: ^Box, s: string, pos: int, dir: int) -> int {
	ls, le := ti_line_bounds(s, pos)
	col := pos - ls
	target := pos
	if dir < 0 {
		if ls == 0 {
			return 0
		}
		prev_end := ls - 1
		prev_start, _ := ti_line_bounds(s, prev_end)
		target = min(prev_start + col, prev_end)
	} else {
		if le >= len(s) {
			return len(s)
		}
		next_start := le + 1
		_, next_end := ti_line_bounds(s, next_start)
		target = min(next_start + col, next_end)
	}
	if cx.fs != nil {
		fs := (^odui_shape.Font_System)(cx.fs)
		run := core.shape_run_box(fs, b, s, cx.dpi_scale)
		if len(run.clusters) > 0 {
			return min(int(odui_shape.snap_caret_byte(run, u32(target))), len(s))
		}
	}
	return utf8_fit_cap(s[:target], target)
}

@(private)
utf8_prev :: proc(s: string, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	i := pos - 1
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private)
utf8_next :: proc(s: string, pos: int) -> int {
	if pos >= len(s) {
		return len(s)
	}
	i := pos + 1
	for i < len(s) && (s[i] & 0xC0) == 0x80 {
		i += 1
	}
	return i
}

@(private)
utf8_fit_cap :: proc(s: string, max_bytes: int) -> int {
	if len(s) <= max_bytes {
		return len(s)
	}
	if max_bytes <= 0 {
		return 0
	}
	i := max_bytes
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private)
ti_caret_prev :: proc(cx: ^Context, b: ^Box, s: string, byte: int) -> int {
	if cx.fs == nil || byte <= 0 {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := core.shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		return int(odui_shape.cluster_prev_byte(run, u32(byte)))
	}
	return utf8_prev(s, byte)
}

@(private)
ti_caret_next :: proc(cx: ^Context, b: ^Box, s: string, byte: int) -> int {
	if cx.fs == nil || byte >= len(s) {
		return len(s)
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := core.shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		next := min(int(odui_shape.cluster_next_byte(run, u32(byte))), len(s))
		return next > byte ? next : len(s)
	}
	return utf8_next(s, byte)
}

@(private)
ti_index_at_x :: proc(cx: ^Context, b: ^Box, s: string, x: f32) -> int {
	r := b.state.prev_rect
	if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
		r = b.rect
	}
	return ti_index_at_local_x(cx, b, s, core.box_pointer_local(cx, b, {x, r[1]})[0])
}

ti_index_at_point :: proc(cx: ^Context, b: ^Box, s: string, screen: [2]f32) -> int {
	return ti_index_at_local_x(cx, b, s, core.box_pointer_local(cx, b, screen)[0])
}

@(private)
ti_index_at_local_x :: proc(cx: ^Context, b: ^Box, s: string, x_local: f32) -> int {
	if cx.fs == nil {
		return 0
	}
	r := b.state.prev_rect
	if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
		r = b.rect
	}
	target := x_local - (r[0] + core.content_lo(b, 0))
	if target <= 0 {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := core.shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		return min(int(odui_shape.cluster_byte_for_x(run, target + run.glyphs[0].x)), len(s))
	}
	best := 0
	best_d := target
	pos := 0
	for pos < len(s) {
		pos = utf8_next(s, pos)
		w := core.measure_text_box(fs, b, s[:pos], cx.dpi_scale)
		d := w - target
		if d < 0 {
			d = -d
		}
		if d < best_d {
			best = pos
			best_d = d
		}
		if w > target {
			break
		}
	}
	return best
}

@(private)
ti_prefix_width :: proc(cx: ^Context, s: string, bytes: int, b: ^Box) -> f32 {
	if bytes <= 0 || cx.fs == nil {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := core.shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		x := odui_shape.cluster_x_for_byte(run, u32(min(bytes, len(s))), true)
		return x - run.glyphs[0].x
	}
	return core.measure_text_box(fs, b, s[:bytes], cx.dpi_scale)
}

@(private)
ti_replace_buf :: proc(buf: []u8, buf_len: ^int, sel_start, sel_end: int, ins: string) -> (new_cursor: int, changed: bool) {
	cur_len := clamp(buf_len^, 0, len(buf))
	s0 := clamp(sel_start, 0, cur_len)
	s1 := clamp(sel_end, s0, cur_len)
	tail_len := cur_len - s1
	avail := len(buf) - (s0 + tail_len)
	ins_len := utf8_fit_cap(ins, max(avail, 0))
	new_len := s0 + ins_len + tail_len
	if s0 == s1 && ins_len == 0 {
		return s0, false
	}
	if tail_len > 0 && s0 + ins_len != s1 {
		copy(buf[s0 + ins_len : new_len], buf[s1 : cur_len])
	}
	if ins_len > 0 {
		copy(buf[s0 : s0 + ins_len], ins[:ins_len])
	}
	buf_len^ = new_len
	return s0 + ins_len, true
}

@(private)
ti_replace_builder :: proc(b: ^strings.Builder, sel_start, sel_end: int, ins: string) -> (new_cursor: int, changed: bool) {
	cur_len := len(b.buf)
	s0 := clamp(sel_start, 0, cur_len)
	s1 := clamp(sel_end, s0, cur_len)
	if s0 == s1 && len(ins) == 0 {
		return s0, false
	}
	tail_len := cur_len - s1
	new_len := s0 + len(ins) + tail_len
	if new_len > cur_len {
		resize(&b.buf, new_len)
	}
	if tail_len > 0 && s0 + len(ins) != s1 {
		copy(b.buf[s0 + len(ins) : new_len], b.buf[s1 : cur_len])
	}
	if len(ins) > 0 {
		copy(b.buf[s0 : s0 + len(ins)], ins)
	}
	if new_len < len(b.buf) {
		resize(&b.buf, new_len)
	}
	return s0 + len(ins), true
}

@(private)
TI_Target :: struct {
	buf:     []u8,
	buf_len: ^int,
	builder: ^strings.Builder,
}

@(private)
ti_str :: proc(t: TI_Target) -> string {
	if t.builder != nil {
		return strings.to_string(t.builder^)
	}
	n := clamp(t.buf_len^, 0, len(t.buf))
	return string(t.buf[:n])
}

@(private)
ti_replace :: proc(t: TI_Target, sel_start, sel_end: int, ins: string) -> (int, bool) {
	if t.builder != nil {
		return ti_replace_builder(t.builder, sel_start, sel_end, ins)
	}
	return ti_replace_buf(t.buf, t.buf_len, sel_start, sel_end, ins)
}

@(private)
text_input_impl :: proc(
	cx: ^Context,
	target: TI_Target,
	opts: Text_Input_Opts,
	multiline: bool,
	height_dip: f32,
	loc: runtime.Source_Code_Location,
) -> Response {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	width_dip := opts.width_dip > 0 ? opts.width_dip : (multiline ? 320 : 200)
	h_dip := multiline ? (height_dip > 0 ? height_dip : 120) : (height_dip > 0 ? height_dip : the.metrics.control_h)
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Text, .Clip}
	if !opts.borderless {
		flags += {.Draw_Bg, .Draw_Border}
	}
	if multiline {
		flags += {.Wrap_Text}
	} else if opts.optical_center {
		flags += {.Text_Optical_Center}
	}
	if eff_disabled {
		flags += {.Disabled}
	}
	pad := multiline ? [4]f32{8, 6, 8, 6} : [4]f32{opts.borderless ? 4 : 8, 0, opts.borderless ? 4 : 8, 0}
	b := core.push_box(cx, {
		label       = multiline ? "text-area" : "text-input",
		salt        = opts.salt,
		flags       = flags,
		size_spec   = {fixed(width_dip), fixed(h_dip)},
		padding     = pad,
		text_valign = multiline ? .Start : .Center,
		text_edit   = !eff_disabled,
		style       = {
			// mygo (skia) fills a field with the surface tint; the outline
			// alone read as a much lighter, boxier control.
			bg_color        = eff_disabled ? core.color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color    = the.colors.border,
			border_width    = 1,
			corner_radii    = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color      = eff_disabled ? the.colors.fg_muted : the.colors.fg,
			selection_color = the.colors.selection,
			underline_color = the.colors.primary,
			font_size_dip   = the.metrics.font_body,
		},
		key_ctx     = {.Text_Input},
	}, loc)
	if b == nil {
		return {}
	}
	state := b.state
	r := core.response_of(cx, b.id, eff_disabled)
	if state == nil {
		core.pop_box(cx)
		return r
	}

	if !eff_disabled && r.hovered {
		core.request_cursor(cx, .Text)
	}

	cur := ti_str(target)
	if !eff_disabled && r.clicked {
		cx.win.focus_id = b.id
		r.focused = true
	}
	state.edit_cursor = clamp(state.edit_cursor, 0, len(cur))
	state.edit_anchor = clamp(state.edit_anchor, 0, len(cur))

	// §21: a screen reader's SetValue replaces the whole field through the same
	// path paste takes. buf/len and builder targets both go through ti_replace;
	// the claim happens once, so a rebuild pass starts from the new text.
	if !eff_disabled {
		if text, claimed := core.a11y_take_value(cx, b.id); claimed {
			_, _ = ti_replace(target, 0, len(cur), text)
			cur = ti_str(target)
			state.edit_cursor = len(cur)
			state.edit_anchor = len(cur)
			r.changed = true
			cx.win.needs_redraw = true
		}
	}

	mouse_placed := false
	rect := state.prev_rect
	if rect[0] == 0 && rect[1] == 0 && rect[2] == 0 && rect[3] == 0 {
		rect = b.rect
	}
	if !eff_disabled && !cx.input.consumed {
		for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
			if ev.button != .Left {
				continue
			}
			inside := core.box_pointer_contains(cx, b, ev.pos)
			if ev.down && inside {
				cx.win.focus_id = b.id
				r.focused = true
				idx := ti_index_at_point(cx, b, cur, ev.pos)
				state.edit_cursor = idx
				state.edit_anchor = idx
				state.edit_dragging = true
				mouse_placed = true
				cx.win.needs_redraw = true
			} else if !ev.down {
				state.edit_dragging = false
			}
		}
		if state.edit_dragging && .Left in cx.input.buttons_down {
			state.edit_cursor = ti_index_at_point(cx, b, cur, cx.input.mouse_pos)
			cx.win.needs_redraw = true
		}
	}

	sel_start := min(state.edit_anchor, state.edit_cursor)
	sel_end := max(state.edit_anchor, state.edit_cursor)

	if !eff_disabled && cx.win.focus_id == b.id && !cx.input.consumed {
		undo := &cx.win.field_undo
		newly_focused := undo.owner != b.id
		if newly_focused && !mouse_placed && state.edit_cursor == 0 && state.edit_anchor == 0 && len(cur) > 0 {
			state.edit_cursor = len(cur)
			state.edit_anchor = len(cur)
			sel_start, sel_end = len(cur), len(cur)
		}
		field_undo_sync(undo, b.id, cur, state.edit_cursor, state.edit_anchor)
		edited := false
		for chord in cx.input.key_chords[:cx.input.key_count] {
			cur = ti_str(target)
			shift := .Shift in chord.mods
			if .Ctrl in chord.mods {
				switch chord.vk_code {
				case VK_Z:
					if shift {
						// Ctrl+Shift+Z -> redo
						if undo.cursor + 1 < undo.count {
							undo.cursor += 1
							s := &undo.snaps[undo.cursor]
							_, _ = ti_replace(target, 0, len(cur), string(s.data[:s.len]))
							state.edit_cursor = clamp(s.cursor, 0, s.len)
							state.edit_anchor = clamp(s.anchor, 0, s.len)
							r.changed = true
							cx.win.needs_redraw = true
						}
					} else {
						// Ctrl+Z -> undo
						if undo.cursor > 0 {
							undo.cursor -= 1
							s := &undo.snaps[undo.cursor]
							_, _ = ti_replace(target, 0, len(cur), string(s.data[:s.len]))
							state.edit_cursor = clamp(s.cursor, 0, s.len)
							state.edit_anchor = clamp(s.anchor, 0, s.len)
							r.changed = true
							cx.win.needs_redraw = true
						}
					}
				case VK_Y:
					if undo.cursor + 1 < undo.count {
						undo.cursor += 1
						s := &undo.snaps[undo.cursor]
						_, _ = ti_replace(target, 0, len(cur), string(s.data[:s.len]))
						state.edit_cursor = clamp(s.cursor, 0, s.len)
						state.edit_anchor = clamp(s.anchor, 0, s.len)
						r.changed = true
						cx.win.needs_redraw = true
					}
				case core.VK_A:
					state.edit_anchor = 0
					state.edit_cursor = len(cur)
				case core.VK_C:
					if sel_end > sel_start && cx.win.clipboard_set != nil {
						_ = cx.win.clipboard_set(cx.win.clipboard_data, cur[sel_start:sel_end])
					}
				case core.VK_X:
					if sel_end > sel_start {
						if cx.win.clipboard_set != nil {
							_ = cx.win.clipboard_set(cx.win.clipboard_data, cur[sel_start:sel_end])
						}
						nc, ch := ti_replace(target, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							r.changed = true
							edited = true
							cx.win.needs_redraw = true
						}
					}
				case core.VK_V:
					if cx.win.clipboard_get != nil {
						pasted := cx.win.clipboard_get(cx.win.clipboard_data, context.temp_allocator)
						if len(pasted) > 0 {
							nc, ch := ti_replace(target, sel_start, sel_end, pasted)
							state.edit_cursor = nc
							state.edit_anchor = nc
							if ch {
								r.changed = true
								edited = true
								cx.win.needs_redraw = true
							}
						}
					}
				}
				sel_start = min(state.edit_anchor, state.edit_cursor)
				sel_end = max(state.edit_anchor, state.edit_cursor)
				continue
			}
			switch chord.vk_code {
			case core.VK_RETURN:
				if multiline && .Alt not_in chord.mods {
					nc, ch := ti_replace(target, sel_start, sel_end, "\n")
					state.edit_cursor = nc
					state.edit_anchor = nc
					if ch {
						r.changed = true
						edited = true
						cx.win.needs_redraw = true
					}
				}
			case core.VK_UP:
				if multiline {
					moved := ti_move_vertical(cx, b, cur, state.edit_cursor, -1)
					if !shift {
						state.edit_anchor = moved
					}
					state.edit_cursor = moved
				}
			case core.VK_DOWN:
				if multiline {
					moved := ti_move_vertical(cx, b, cur, state.edit_cursor, 1)
					if !shift {
						state.edit_anchor = moved
					}
					state.edit_cursor = moved
				}
			case core.VK_BACK:
				if .Ctrl not_in chord.mods && .Alt not_in chord.mods {
					if sel_end > sel_start {
						nc, ch := ti_replace(target, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							r.changed = true
							edited = true
							cx.win.needs_redraw = true
						}
					} else if state.edit_cursor > 0 {
						off := ti_caret_prev(cx, b, cur, state.edit_cursor)
						nc, ch := ti_replace(target, off, state.edit_cursor, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							r.changed = true
							edited = true
							cx.win.needs_redraw = true
						}
					}
				}
			case 0x2E: // VK_DELETE
				if .Ctrl not_in chord.mods && .Alt not_in chord.mods {
					if sel_end > sel_start {
						nc, ch := ti_replace(target, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							r.changed = true
							edited = true
							cx.win.needs_redraw = true
						}
					} else if state.edit_cursor < len(cur) {
						next := ti_caret_next(cx, b, cur, state.edit_cursor)
						nc, ch := ti_replace(target, state.edit_cursor, next, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							r.changed = true
							edited = true
							cx.win.needs_redraw = true
						}
					}
				}
			case core.VK_LEFT:
				moved := ti_caret_prev(cx, b, cur, state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case core.VK_RIGHT:
				moved := ti_caret_next(cx, b, cur, state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case core.VK_HOME:
				moved := 0
				if multiline {
					moved, _ = ti_line_bounds(cur, state.edit_cursor)
				}
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case core.VK_END:
				moved := len(cur)
				if multiline {
					_, moved = ti_line_bounds(cur, state.edit_cursor)
				}
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			}
			sel_start = min(state.edit_anchor, state.edit_cursor)
			sel_end = max(state.edit_anchor, state.edit_cursor)
		}
		if !multiline && take_enter(cx, b.id) {
			r.submitted = true
		}
		if cx.input.text_len > 0 {
			raw_ins := cx.input.text_utf8[:cx.input.text_len]
			// Defensively strip ASCII control bytes (<0x20, 0x7F); preserve '\n' in multiline.
			clean := make([]u8, len(raw_ins), context.temp_allocator)
			clen := 0
			for i in 0 ..< len(raw_ins) {
				ch := raw_ins[i]
				if (ch < 0x20 && !(multiline && ch == '\n')) || ch == 0x7F {
					continue
				}
				clean[clen] = ch
				clen += 1
			}
			if clen > 0 {
				nc, ch := ti_replace(target, sel_start, sel_end, string(clean[:clen]))
				state.edit_cursor = nc
				state.edit_anchor = nc
				sel_start, sel_end = nc, nc
				if ch {
					r.changed = true
					edited = true
					cx.win.needs_redraw = true
				}
			}
		}
		if edited {
			field_undo_push(undo, ti_str(target), state.edit_cursor, state.edit_anchor)
		}
		cx.input.consumed = true
	}

	if r.changed {
		core.mark_state_dirty(cx)
	}

	cur = ti_str(target)
	sel_start = clamp(sel_start, 0, len(cur))
	sel_end = clamp(sel_end, sel_start, len(cur))
	comp := cx.input.ime_comp_utf8
	display := cur
	if cx.win.focus_id == b.id && len(comp) > 0 {
		// Always allocate transient pre-edit display in the frame arena (temp_allocator).
		display = strings.concatenate([]string{cur[:sel_start], comp, cur[sel_end:]}, context.temp_allocator)
	}
	if eff_disabled {
		b.style.text_color = the.colors.fg_muted
	} else if len(cur) == 0 && cx.win.focus_id != b.id && opts.placeholder != "" {
		display = opts.placeholder
		b.style.text_color = the.colors.fg_muted
	} else {
		b.style.text_color = the.colors.fg
	}
	if cx.win.focus_id == b.id && !eff_disabled {
		b.style.border_color = the.colors.primary
	}
	b.text = display
	if cx.win.focus_id == b.id {
		if len(comp) > 0 {
			b.text_underline = {sel_start, sel_start + len(comp)}
			b.text_sel = {}
		} else if sel_end > sel_start {
			b.text_sel = {sel_start, sel_end}
			b.text_underline = {}
		} else {
			b.text_sel = {}
			b.text_underline = {}
		}
		b.text_caret_valid = true
		b.text_caret = min(len(comp) > 0 ? sel_start + len(comp) : state.edit_cursor, len(display))
		pen_x := rect[0] + core.content_lo(b, 0) + ti_prefix_width(cx, cur, sel_start, b)
		if len(comp) > 0 && cx.fs != nil {
			fs := (^odui_shape.Font_System)(cx.fs)
			pen_x += core.measure_text_box(fs, b, comp, cx.dpi_scale)
		}
		pen_y := rect[1] + core.content_lo(b, 1)
		cx.win.ime_caret_px = {i32(pen_x + 0.5), i32(pen_y + 0.5)}
		cx.win.ime_caret_valid = true
	} else {
		b.text_sel = {}
		b.text_underline = {}
		b.text_caret_valid = false
	}

	a11y_name := opts.placeholder != "" ? opts.placeholder : (opts.tip != "" ? opts.tip : (multiline ? "text-area" : "text-input"))
	core.a11y_annotate_id(cx, b.id, .Text_Field, a11y_name, cur)
	if opts.tip != "" && opts.placeholder != "" {
		core.a11y_annotate_description_id(cx, b.id, opts.tip)
	}

	if opts.tip != "" {
		core.box_tooltip(cx, b.id, opts.tip, eff_disabled, loc)
	}
	core.pop_box(cx)
	return r
}

text_input_buf :: proc(cx: ^Context, buf: []u8, buf_len: ^int, opts: Text_Input_Opts = {}, loc := #caller_location) -> Response {
	if buf_len == nil {
		return {}
	}
	return text_input_impl(cx, TI_Target{buf = buf, buf_len = buf_len}, opts, false, opts.height_dip, loc)
}

text_input_builder :: proc(cx: ^Context, b: ^strings.Builder, opts: Text_Input_Opts = {}, loc := #caller_location) -> Response {
	if b == nil {
		return {}
	}
	return text_input_impl(cx, TI_Target{builder = b}, opts, false, opts.height_dip, loc)
}

text_area_buf :: proc(cx: ^Context, buf: []u8, buf_len: ^int, opts: Text_Area_Opts = {}, loc := #caller_location) -> Response {
	if buf_len == nil {
		return {}
	}
	ti := Text_Input_Opts{
		salt        = opts.salt,
		width_dip   = opts.width_dip,
		placeholder = opts.placeholder,
		disabled    = opts.disabled,
		tip         = opts.tip,
	}
	return text_input_impl(cx, TI_Target{buf = buf, buf_len = buf_len}, ti, true, opts.height_dip, loc)
}

text_area_builder :: proc(cx: ^Context, b: ^strings.Builder, opts: Text_Area_Opts = {}, loc := #caller_location) -> Response {
	if b == nil {
		return {}
	}
	ti := Text_Input_Opts{
		salt        = opts.salt,
		width_dip   = opts.width_dip,
		placeholder = opts.placeholder,
		disabled    = opts.disabled,
		tip         = opts.tip,
	}
	return text_input_impl(cx, TI_Target{builder = b}, ti, true, opts.height_dip, loc)
}
