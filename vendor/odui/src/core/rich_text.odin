package odui_core

// M9 G4 / E5: single-line inline rich text. One horizontal row of Text_Content
// leaves flagged .Align_Baseline, so parts mix color, size, font and underline
// on a shared line; a part with `link != 0` is a clickable link. Nothing is
// copied: the parts reference the caller's strings for the length of the frame.
// Wrapping is the caller's job (split the parts). Baselines are placed from the
// row's max ascent; like every layout rect they are quantized to whole physical
// px, so parts can sit up to half a pixel off the shared line.

import odui_base "odui:base"
import odui_shape "odui:text/shape"

// Rich_Part is one run of a rich text line. A zero color is the theme fg, a
// zero size_dip the theme body size, font_id 0 the default font. `link != 0`
// makes the part a link: accent colored, underlined and clickable, its value
// returned as Rich_Result.clicked_link by the frame that sees the click.
Rich_Part :: struct {
	text:      string,
	color:     [4]f32, // straight linear RGBA
	size_dip:  f32,
	font_id:   u16,
	font_weight:  u16, // 0 = theme body weight (400)
	// S2 face selection: an explicit family wins over font_id and is carried
	// through to the leaf like a Box_Style.font_family. Empty = default face.
	font_family:  string,
	font_optical: u16, // 0 = by size
	font_italic:  bool,
	underline: bool,
	underline_wave: bool,
	underline_thickness_dip: f32,
	underline_offset_dip: f32,
	background_color: [4]f32,
	// Optional rounded pill background (e.g. inline code spans): when > 0 with
	// non-zero background_color alpha, paints via .Draw_Bg with corner_radii
	// and horizontal padding `pad_x_dip`.
	background_radius_dip: f32,
	pad_x_dip:             f32,
	strike: bool,
	link: int,
	link_no_underline: bool, // clickable link without the usual underline
	y_off_dip: f32, // positive raises the part above the shared baseline
}

Rich_Result :: struct {
	clicked_link: int, // link of the clicked part; 0 when none was
}

// rich_text builds one line of parts separated by gap_dip. `salt` keys the row
// (pass it when the call sits in a loop); a part is keyed by its index, and a
// part with empty text is skipped without giving up its index.
rich_text :: proc(cx: ^Context, parts: []Rich_Part, gap_dip: f32 = 0, salt: uintptr = 0, loc := #caller_location) -> Rich_Result {
	the := cx.theme
	fs := (^odui_shape.Font_System)(cx.fs)
	// The row inherits its parent's line-height override before it exists; the
	// parts use it to size their shared line box.
	line_multiple: f32
	if cx.parent_depth >= 0 && cx.parent_depth < MAX_STACK {
		if parent := cx.parent_stack[cx.parent_depth]; parent != nil {
			line_multiple = parent.style.line_height
		}
	}

	// The row is one line box tall: the tallest of the theme line boxes the
	// parts need, floored by each face's own metrics. Pass 4 puts every part
	// on the shared baseline at that box's centre.
	max_line_h: f32
	for part in parts {
		if part.text == "" {
			continue
		}
		size_px := odui_base.dip_to_px(rich_size_dip(the, part.size_dip), cx.dpi_scale)
		_, line_h := rich_metrics(fs, part, size_px)
		max_line_h = max(max_line_h, text_line_box_scaled(line_multiple, size_px, line_h))
	}

	row := push_box(cx, {
		label       = "rich_text",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed_px(max_line_h, cx.dpi_scale)},
		gap         = gap_dip,
	}, loc)
	if row == nil {
		return {}
	}

	result: Rich_Result
	for part, i in parts {
		if part.text == "" {
			continue
		}
		is_link := part.link != 0
		color := part.color
		if is_link {
			color = the.colors.primary
		} else if color == ([4]f32{}) {
			color = the.colors.fg
		}
		flags := Box_Flags{.Draw_Text, .Align_Baseline}
		if is_link {
			flags += {.Clickable}
		}
		use_pill := part.background_radius_dip > 0 && part.background_color[3] > 0
		if use_pill {
			flags += {.Draw_Bg}
		}
		pill_r := use_pill ? part.background_radius_dip : 0
		pad_x := part.pad_x_dip > 0 ? part.pad_x_dip : 0
		b := leaf(cx, {
			label       = "rich_part",
			salt        = uintptr(i),
			flags       = flags,
			translate     = {0, -part.y_off_dip},
			size_spec   = {size_text(), size_text()},
			padding     = pad_x > 0 ? [4]f32{pad_x, 0, pad_x, 0} : {},
			style       = {
				bg_color                = use_pill ? part.background_color : {},
				corner_radii            = use_pill ? [4]f32{pill_r, pill_r, pill_r, pill_r} : {},
				text_color              = color,
				font_size_dip           = rich_size_dip(the, part.size_dip),
				font_id                 = part.font_id,
				font_family             = part.font_family,
				font_weight             = part.font_weight,
				font_italic             = part.font_italic,
				underline_wave          = part.underline_wave,
				underline_thickness_dip = part.underline_thickness_dip,
				underline_offset_dip    = part.underline_offset_dip,
				text_background_color   = use_pill ? {} : part.background_color,
			},
			text        = part.text,
		}, loc)
		if b == nil {
			continue
		}
		if part.underline || part.strike || is_link {
			b.style.underline_color = color
		}
		if part.underline || (is_link && !part.link_no_underline) {
			b.text_underline = {0, len(part.text)}
		}
		if part.strike {
			b.text_strike = {0, len(part.text)}
		}
		if is_link && was_clicked(cx, b.id) > 0 {
			result.clicked_link = part.link
		}
	}
	pop_box(cx)
	return result
}

// rich_size_dip is a part's font size in DIP: the theme body size when zero
// (a zero Box_Style.font_size_dip would fall back to a fixed 14 px instead).
@(private)
rich_size_dip :: #force_inline proc(the: ^Theme, size_dip: f32) -> f32 {
	return size_dip > 0 ? size_dip : the.metrics.font_body
}

// rich_metrics is (ascent, line height) in physical px, the numbers a
// Text_Content leaf is measured with. Without a font system they are layout's
// own fallbacks (the font size, 0.8 of it as the ascent).
@(private)
rich_part_style :: proc(fs: ^odui_shape.Font_System, part: Rich_Part, size_px: f32) -> odui_shape.Shape_Style {
	style := odui_shape.shape_style_for_font_id(fs, part.font_id, size_px)
	if part.font_family != "" {
		style.face.family = part.font_family
	}
	if part.font_weight != 0 {
		style.face.weight = part.font_weight
	}
	if part.font_optical != 0 {
		style.face.optical = part.font_optical
	}
	style.face.italic = part.font_italic
	return style
}

// rich_metrics is (ascent, line height) in physical px, the numbers a
// Text_Content leaf is measured with. Without a font system it uses layout's
// own fallbacks (the font size, 0.8 of it as the ascent).
@(private)
rich_metrics :: proc(fs: ^odui_shape.Font_System, part: Rich_Part, size_px: f32) -> (ascent, line_h: f32) {
	if fs != nil {
		return odui_shape.text_metrics_styled(fs, rich_part_style(fs, part, size_px), size_px)
	}
	return size_px * 0.8, size_px
}

// rich_text_measure_part returns the physical-pixel width of one styled run.
rich_text_measure_part :: proc(cx: ^Context, part: Rich_Part, text: string) -> f32 {
	size_dip := rich_size_dip(cx.theme, part.size_dip)
	size_px := odui_base.dip_to_px(size_dip, cx.dpi_scale)
	fs := (^odui_shape.Font_System)(cx.fs)
	if fs != nil {
		return odui_shape.measure_text_styled(fs, text, rich_part_style(fs, part, size_px), size_px, cx.dpi_scale)
	}
	return f32(len(text)) * size_px * 0.5
}

// size_fixed_px is size_fixed for a length already measured in physical px.
// push_box re-quantizes a Fixed value through DIP, so round to whole pixels
// here and pre-divide by the scale: the product is that same integer.
@(private)
size_fixed_px :: #force_inline proc(px: f32, dpi_scale: f32) -> Size_Spec {
	return size_fixed(f32(i32(px + 0.5)) / (dpi_scale > 0 ? dpi_scale : 1))
}
