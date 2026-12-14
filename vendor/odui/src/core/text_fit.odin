package odui_core

// M9 G5 / E6: single-line ellipsis truncation. text_fit_ellipsis is a pure
// fitter: given the shaped run and the width of the ellipsis it says how many
// leading glyphs survive, and the caller (emit_text_primitive) draws that
// prefix followed by ellipsis_run. Layout is untouched: the box keeps the
// width of the full text and the parent clamps it (E6).

import "core:unicode/utf8"

import odui_shape "odui:text/shape"

// TEXT_ELLIPSIS is what ellipsis_run shapes: U+2026 HORIZONTAL ELLIPSIS.
TEXT_ELLIPSIS :: "…"

// text_fit_ellipsis returns how many leading glyphs of `run` fit in max_w once
// an ellipsis of width ellipsis_w is appended. truncated is false when the whole
// run fits (then prefix_glyphs == len(run.glyphs)); otherwise prefix_glyphs is
// the largest count whose width + ellipsis_w <= max_w (0 when not even the
// ellipsis fits) and truncated is true. The width of n glyphs is
// glyphs[n-1].x + advance - glyphs[0].x, the same measure text_line_x lays the
// line out with.
text_fit_ellipsis :: proc(run: ^Shaped_Run, ellipsis_w: f32, max_w: f32) -> (prefix_glyphs: int, truncated: bool) {
	n := 0
	if run != nil {
		n = len(run.glyphs)
	}
	if n == 0 {
		// Nothing to draw: that fits whenever the box has a width.
		return 0, max_w < 0
	}
	x0 := run.glyphs[0].x
	edge: f32 = 0
	for g in run.glyphs {
		edge = max(edge, g.x + g.advance)
	}
	full := max(run.width, edge - x0)
	if full <= max_w {
		return n, false
	}
	// Advances never shrink the line, so the first glyph that overflows ends
	// the largest prefix that fits.
	best := 0
	fit_edge: f32 = 0
	for i in 0 ..< n {
		g := &run.glyphs[i]
		fit_edge = max(fit_edge, g.x + g.advance)
		if fit_edge - x0 + ellipsis_w > max_w {
			break
		}
		best = i + 1
	}
	return best, true
}

// ellipsis_run shapes the "…" (U+2026) with the same font/size so the caller can
// emit it. It is a shape_run like any other text: cached per (font, size, dpi),
// so after the first call it is a hit that allocates nothing. Its single glyph
// sits at x = 0; the caller places the pen after the fitted prefix and must
// still make the glyph resident (prepare_glyphs) before emitting it.
ellipsis_run :: proc(fs: ^odui_shape.Font_System, font_id: u16, size_px: f32, dpi: f32) -> ^Shaped_Run {
	if fs == nil {
		return nil
	}
	return ellipsis_run_styled(fs, odui_shape.shape_style_for_font_id(fs, font_id, size_px), size_px, dpi)
}

ellipsis_run_styled :: proc(fs: ^odui_shape.Font_System, style: odui_shape.Shape_Style, size_px: f32, dpi: f32) -> ^Shaped_Run {
	if fs == nil {
		return nil
	}
	return odui_shape.shape_run_styled(fs, TEXT_ELLIPSIS, style, size_px, dpi)
}

ellipsis_run_box :: proc(fs: ^odui_shape.Font_System, b: ^Box, dpi: f32) -> ^Shaped_Run {
	if fs == nil || b == nil {
		return nil
	}
	return ellipsis_run_styled(fs, shape_style_for_box(fs, b), font_px(b), dpi)
}

// text_fit_prefix_bytes maps a glyph count back to a byte offset in `text`:
// text[:offset] is the substring that produced the first `prefix_glyphs` glyphs
// of `run`. Control runes make no glyph (§5.1: CR is ignored, LF is a hard
// break) and are passed over the way emit_text_primitive does, so the cut never
// lands inside a multi-byte rune. prefix_glyphs is clamped to the glyph count.
text_fit_prefix_bytes :: proc(text: string, run: ^Shaped_Run, prefix_glyphs: int) -> int {
	if run == nil || prefix_glyphs <= 0 {
		return 0
	}
	n := min(prefix_glyphs, len(run.glyphs))
	if len(run.clusters) > 0 {
		if n >= len(run.glyphs) {
			return len(text)
		}
		last := n - 1
		for span in run.clusters {
			if last >= int(span.first_glyph) && last < int(span.first_glyph + span.glyph_count) {
				// A prefix that stops inside a multi-glyph cluster drops it.
				if last < int(span.first_glyph + span.glyph_count) - 1 {
					return int(span.byte_start)
				}
				return int(span.byte_end)
			}
		}
		return len(text)
	}
	bo := 0
	it := text
	for gi := 0; gi < n && len(it) > 0; gi += 1 {
		for {
			cp, sz := utf8.decode_rune_in_string(it)
			it = it[sz:]
			bo += sz
			if cp != '\r' && cp != '\n' || len(it) == 0 {
				break
			}
		}
	}
	return bo
}
