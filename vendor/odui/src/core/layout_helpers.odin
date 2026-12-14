package odui_core

// §8 (M8): layout helpers and typography roles.
// These wrap push_box/leaf so a page reads like a page instead of option
// structs; every helper forwards `loc` (contract A) and takes `salt` where it
// can appear in a loop (contract E).

Text_Role :: enum u8 {
	Caption = 0, // small muted metadata
	Body,        // default body text
	Muted,       // body size, secondary color
	Title,       // section/dialog title
	Display,     // page title
}

// text_role_weight is the theme's weight token for a typography role.
text_role_weight :: proc(metrics: Theme_Metrics, role: Text_Role) -> u16 {
	switch role {
	case .Caption:
		return metrics.font_weight_caption
	case .Body, .Muted:
		return metrics.font_weight_body
	case .Title:
		return metrics.font_weight_title
	case .Display:
		return metrics.font_weight_display
	}
	return metrics.font_weight_body
}

label :: proc(cx: ^Context, text: string, role: Text_Role = .Body, loc := #caller_location) -> ^Box {
	the := cx.theme
	size := the.metrics.font_body
	color := the.colors.fg
	switch role {
	case .Caption:
		size = the.metrics.font_caption
		color = the.colors.fg_muted
	case .Body:
	case .Muted:
		color = the.colors.fg_muted
	case .Title:
		size = the.metrics.font_title
	case .Display:
		size = the.metrics.font_display
	}
	return leaf(cx, {
		flags     = {.Draw_Text},
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = color,
			font_size_dip = size,
			font_weight   = text_role_weight(the.metrics, role),
		},
		text      = text,
	}, loc)
}

panel_begin :: proc(
	cx: ^Context,
	salt: uintptr = 0,
	padding: [4]f32 = {12, 12, 12, 12},
	gap: f32 = 8,
	axis: Axis2 = .Vertical,
	clickable: bool = false,
	size_spec: [2]Size_Spec = {SIZE_CHILDREN, SIZE_CHILDREN},
	loc := #caller_location,
) -> ^Box {
	the := cx.theme
	flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if clickable {
		flags += {.Clickable}
	}
	return push_box(cx, {
		label       = "panel",
		salt        = salt,
		flags       = flags,
		layout_axis = axis,
		size_spec   = size_spec,
		padding     = padding,
		gap         = gap,
		style       = {
			bg_color     = the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
		},
	}, loc)
}

// label_wrap is a wrapped text leaf. The .Wrap_Text flag must be present when
// the box is pushed: Pass 3 only runs when a wrapped box was recorded this
// frame, so setting it on a label after the fact leaves the text unwrapped.
label_wrap :: proc(cx: ^Context, text: string, role: Text_Role = .Body, width_dip: f32 = 0, loc := #caller_location) -> ^Box {
	the := cx.theme
	size := the.metrics.font_body
	color := the.colors.fg
	switch role {
	case .Caption:
		size = the.metrics.font_caption
		color = the.colors.fg_muted
	case .Body:
	case .Muted:
		color = the.colors.fg_muted
	case .Title:
		size = the.metrics.font_title
	case .Display:
		size = the.metrics.font_display
	}
	return leaf(cx, {
		flags     = {.Draw_Text, .Wrap_Text},
		size_spec = {width_dip > 0 ? size_fixed(width_dip) : SIZE_GROW, size_text()},
		style     = {
			text_color    = color,
			font_size_dip = size,
			font_weight   = text_role_weight(the.metrics, role),
		},
		text      = text,
	}, loc)
}

// divider runs across the parent's cross axis: horizontal in a column, vertical
// in a row.
divider :: proc(cx: ^Context, loc := #caller_location) -> ^Box {
	the := cx.theme
	axis := Axis2.Vertical
	if cx.parent_depth > 0 {
		if p := cx.parent_stack[cx.parent_depth]; p != nil {
			axis = p.layout_axis
		}
	}
	spec: [2]Size_Spec
	if axis == .Vertical {
		spec = {SIZE_GROW, size_fixed(1)}
	} else {
		spec = {size_fixed(1), SIZE_GROW}
	}
	return leaf(cx, {
		flags     = {.Draw_Bg},
		size_spec = spec,
		style     = {bg_color = the.colors.border},
	}, loc)
}

// spacer is fixed on an axis, or flexible when that axis is 0 (skald's spacer).
spacer :: proc(cx: ^Context, w_dip: f32 = 0, h_dip: f32 = 0, loc := #caller_location) -> ^Box {
	spec: [2]Size_Spec
	spec[0] = w_dip > 0 ? size_fixed(w_dip) : SIZE_GROW
	spec[1] = h_dip > 0 ? size_fixed(h_dip) : SIZE_GROW
	return leaf(cx, {size_spec = spec}, loc)
}

// flex takes the remaining space on both axes (weighted).
flex :: proc(cx: ^Context, weight: f32 = 1, loc := #caller_location) -> ^Box {
	return leaf(cx, {size_spec = {size_grow(weight), size_grow(weight)}}, loc)
}

push_row :: proc(cx: ^Context, #by_ptr opts: Box_Options, loc := #caller_location) -> ^Box {
	o := opts
	o.layout_axis = .Horizontal
	return push_box(cx, o, loc)
}

push_col :: proc(cx: ^Context, #by_ptr opts: Box_Options, loc := #caller_location) -> ^Box {
	o := opts
	o.layout_axis = .Vertical
	return push_box(cx, o, loc)
}

icon_leaf :: proc(cx: ^Context, icon: Icon, size_dip: f32, color: [4]f32, loc := #caller_location) -> ^Box {
	return leaf(cx, {
		icon      = icon,
		flags     = {.Draw_Text},
		size_spec = {size_fixed(size_dip), size_fixed(size_dip)},
		style     = {text_color = color},
	}, loc)
}

// radio is the round sibling of checkbox: a pill outline with an inner dot.
radio :: proc(
	cx: ^Context,
	selected: bool,
	label: string,
	salt: uintptr = 0,
	disabled: bool = false,
	tip: string = "",
	loc := #caller_location,
) -> (next: bool) {
	the := cx.theme
	row_flags := Box_Flags{.Clickable, .Draw_Bg}
	if disabled {
		row_flags += {.Disabled}
	}
	row := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(the.metrics.control_h_sm)},
		padding     = {4, 0, 4, 0},
		gap         = the.metrics.space_sm,
		align       = .Center,
	}, loc)
	if row == nil {
		return selected
	}
	if row.state != nil && !disabled {
		hover := clamp(row.state.hot_t, 0, 1)
		if hover > 0.001 {
			row.style.bg_color = color_mix(the.colors.bg, the.colors.fg, 0.05 * hover)
		}
	}
	dot := push_box(cx, {
		salt      = salt,
		flags     = {.Draw_Bg, .Draw_Border},
		size_spec = {size_fixed(18), size_fixed(18)},
		style     = {
			bg_color     = the.colors.bg,
			border_color = selected ? the.colors.primary : the.colors.border,
			border_width = 1,
			corner_radii = {9, 9, 9, 9},
		},
	}, loc)
	if dot != nil {
		if selected {
			pill: f32 = 9
			leaf(cx, {
				flags     = {.Draw_Bg},
				size_spec = {size_fixed(8), size_fixed(8)},
				style     = {
					bg_color     = disabled ? the.colors.fg_muted : the.colors.primary,
					corner_radii = {4, 4, 4, 4},
				},
			}, loc)
		}
		pop_box(cx)
	}
	leaf(cx, {
		flags     = {.Draw_Text},
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text      = label,
	}, loc)
	clicked := !disabled && was_clicked(cx, row.id) > 0
	if tip != "" {
		box_tooltip(cx, row.id, tip, disabled, loc)
	}
	pop_box(cx)
	next = clicked ? true : selected
	return next
}
