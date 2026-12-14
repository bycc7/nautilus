package odui_core

// S2: bridge Box_Style's face selection to odui:text/shape. Every text
// measurement and emission uses these helpers so layout and drawing agree on
// weight/optical/family; a bare font_id would silently measure 400 while
// drawing 600.

import odui_shape "odui:text/shape"

shape_style_for_box :: proc(fs: ^odui_shape.Font_System, b: ^Box) -> odui_shape.Shape_Style {
	style := odui_shape.Shape_Style {
		face = {
			family  = b.style.font_family,
			weight  = b.style.font_weight,
			optical = b.style.font_optical,
			italic  = b.style.font_italic,
		},
		size_dip = font_px(b),
		// build.odin already converted letter_spacing_dip to physical px.
		letter_spacing = b.style.letter_spacing_dip,
		// Shape_Style mirrors core's Font_Features (shape cannot import core).
		features = transmute(odui_shape.Font_Features)b.style.font_features,
	}
	// A bare font_id (synthetic/test faces, explicit stb faces) still selects
	// that face; the new style fields only take over when one is set.
	if b.style.font_id != 0 && b.style.font_family == "" && b.style.font_weight == 0 &&
	   b.style.font_optical == 0 && !b.style.font_italic {
		style.face = odui_shape.shape_style_for_font_id(fs, b.style.font_id, font_px(b)).face
	}
	return style
}

shape_run_box :: proc(fs: ^odui_shape.Font_System, b: ^Box, text: string, dpi_scale: f32) -> ^odui_shape.Shaped_Run {
	return odui_shape.shape_run_styled(fs, text, shape_style_for_box(fs, b), font_px(b), dpi_scale)
}

text_metrics_box :: proc(fs: ^odui_shape.Font_System, b: ^Box) -> (ascent, line_height: f32) {
	return odui_shape.text_metrics_styled(fs, shape_style_for_box(fs, b), font_px(b))
}

measure_text_box :: proc(fs: ^odui_shape.Font_System, b: ^Box, text: string, dpi_scale: f32) -> f32 {
	return odui_shape.measure_text_styled(fs, text, shape_style_for_box(fs, b), font_px(b), dpi_scale)
}

// text_box_height is the height of the run the box will actually draw. Native
// shaping can reject a line and keep stb; using requested-backend metrics here
// would size the box for a different font.
text_box_height :: proc(fs: ^odui_shape.Font_System, b: ^Box, dpi_scale: f32) -> f32 {
	if b == nil || b.text == "" {
		return 0
	}
	return shape_run_box(fs, b, b.text, dpi_scale).line_height
}

// text_line_box is one text line's layout height in physical px. Box_Style's
// line_height multiple (inherited from the content root, e.g. Markdown's 1.5)
// sets the rhythm; a face whose own line height is taller keeps it. A zero
// multiple is the pre-line-box behaviour: the shaped metrics.
text_line_box :: proc(b: ^Box, font_px: f32, shaped_line_px: f32) -> f32 {
	multiple := b != nil ? b.style.line_height : 0
	return text_line_box_scaled(multiple, font_px, shaped_line_px)
}

// text_line_box_scaled is text_line_box for a known multiple, for callers
// that size a container before its own box exists (rich_text's row).
text_line_box_scaled :: proc(multiple, font_px: f32, shaped_line_px: f32) -> f32 {
	if multiple <= 0 {
		return shaped_line_px
	}
	return max(shaped_line_px, font_px * multiple)
}
