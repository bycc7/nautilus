package odui_ui

// High-level declarative text leaf (`ui.text`) so business pages never need to
// mutate `^Box.style` fields after push (which would also bypass DIP scaling).

import core "odui:core"

Text_Opts :: struct {
	salt:        uintptr,
	role:        Maybe(Text_Role),     // nil = .Body
	size:        f32,                  // DIP; 0 = role default
	weight:      u16,                  // 0 = role default (e.g. 600, 700)
	italic:      bool,
	mono:        bool,                 // true = "monospace" when font_family == ""
	font_family: string,               // "" = system UI
	color:       [4]f32,               // alpha > 0 overrides role color
	line_height: f32,                  // multiple of font size; 0 = inherit/default
	letter_spacing: f32,               // DIP; 0 = none
	align:       Align,                // horizontal text alignment per line
	width:       f32,                  // fixed width in DIP; 0 = intrinsic/max_width
	max_width:   f32,                  // max width in DIP; enables wrap unless max_lines == 1
	wrap:        bool,                 // explicit soft wrap (fills width if width/max_width are 0)
	max_lines:      int,                  // 0 = unlimited; 1 = single line + ellipsis; >1 = wrap cap
	overflow:       Maybe(Text_Overflow), // nil = .Ellipsis when max_lines == 1, else .Clip
	optical_center: bool,                 // true = cap-height optical vertical centering for icon+label rows
}

// text pushes a styled text leaf forwarding `loc` and converting every DIP
// metric once at push time. Zero-value opts renders plain .Body text.
text :: proc(cx: ^Context, value: string, opts: Text_Opts = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	role := opts.role.? or_else Text_Role.Body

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
	if opts.size > 0 {
		size = opts.size
	}
	if opts.color[3] > 0 {
		color = opts.color
	}
	weight := opts.weight > 0 ? opts.weight : core.text_role_weight(the.metrics, role)
	family := opts.font_family
	if family == "" && opts.mono {
		family = "monospace"
	}

	wants_wrap := opts.max_lines != 1 && (opts.wrap || opts.max_width > 0 || opts.max_lines > 1)
	flags := Box_Flags{.Draw_Text}
	if wants_wrap {
		flags += {.Wrap_Text}
	}
	if opts.optical_center && !wants_wrap {
		flags += {.Text_Optical_Center}
	}

	overflow := opts.overflow.? or_else (opts.max_lines == 1 ? Text_Overflow.Ellipsis : Text_Overflow.Clip)

	spec_x: Size_Spec
	if opts.width > 0 {
		spec_x = core.size_fixed(opts.width)
	} else if opts.max_width > 0 {
		spec_x = Size_Spec{kind = .Text_Content, max_dip = opts.max_width, strictness = 0.5}
	} else if wants_wrap {
		spec_x = core.SIZE_GROW
	} else {
		spec_x = core.size_text()
	}

	return core.leaf(cx, {
		salt          = opts.salt,
		flags         = flags,
		size_spec     = {spec_x, core.size_text()},
		text_overflow = overflow,
		max_lines     = opts.max_lines,
		text_align    = opts.align,
		style         = {
			text_color    = color,
			font_size_dip = size,
			font_weight   = weight,
			font_italic   = opts.italic,
			font_family   = family,
			line_height   = opts.line_height,
			letter_spacing_dip = opts.letter_spacing,
		},
		text          = value,
	}, loc)
}
