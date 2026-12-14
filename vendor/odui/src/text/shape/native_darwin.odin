#+build darwin
package odui_shape

// S2 macOS shaping: one CoreText line per odui-broken segment. CTLine resolves
// fallback faces; glyph ids, positions, advances and metrics all come from the
// same native stack, so nothing is mixed with stb.

import "core:mem/virtual"
import "core:unicode/utf8"

import "core:strings"

import odui_coretext "odui:text/coretext"

@(private)
native_face_for_style :: proc(style: Shape_Style, size_px: f32) -> (^odui_coretext.Face, bool) {
	face := effective_style(style, size_px).face
	if face.family != "" {
		return odui_coretext.face_for_postscript(face.family, size_px)
	}
	return odui_coretext.face_for_system(face.weight, face.optical, face.italic, face.language, size_px)
}

native_metrics_for :: proc(style: Shape_Style, size_px: f32) -> (ascent, line_height: f32, ok: bool) {
	face, fok := native_face_for_style(style, size_px)
	if !fok {
		return 0, 0, false
	}
	a, d, l := odui_coretext.metrics(face)
	return a, a + d + max(l, 0), true
}

// native_font_for_descriptor registers one CTLine run face. The descriptor is
// taken over on success and released on duplicate/overflow.
native_font_for_descriptor :: proc(fs: ^Font_System, name: string, descriptor: rawptr, size_px: f32) -> u16 {
	if name == "" || descriptor == nil {
		if descriptor != nil {
			odui_coretext.release_descriptor(descriptor)
		}
		return 0
	}
	size_q := font_size_quarter(size_px)
	for i in 0 ..< fs.font_count {
		if fs.fonts[i].kind == .Native && fs.fonts[i].name == name && fs.fonts[i].native_size_quarter == size_q {
			odui_coretext.release_descriptor(descriptor)
			return u16(i)
		}
	}
	if fs.font_count >= MAX_FONTS {
		odui_coretext.release_descriptor(descriptor)
		return 0
	}
	id := fs.font_count
	stored := strings.clone(name, virtual.arena_allocator(&fs.arena))
	fs.fonts[id] = Font {
		name              = stored,
		kind              = .Native,
		face_key          = {family = stored},
		native_descriptor = descriptor,
		native_size_quarter = size_q,
	}
	fs.font_count += 1
	return u16(id)
}

// native_run_ids_valid rejects any run whose face did not register as native;
// returning false makes the caller keep the 1:1 stb path instead of mixing a
// CoreText glyph id with an stb raster face.
native_run_ids_valid :: proc(fs: ^Font_System, run_ids: []u16) -> bool {
	for id in run_ids {
		if int(id) >= fs.font_count || fs.fonts[id].kind != .Native {
			return false
		}
	}
	return true
}

native_backend_available :: proc(kind: Text_Backend_Kind) -> bool {
	return kind == .CoreText
}

native_font_release :: proc(f: ^Font) {
	if f != nil && f.native_descriptor != nil {
		odui_coretext.release_descriptor(f.native_descriptor)
		f.native_descriptor = nil
	}
}

native_font_covers :: proc(f: ^Font, cp: rune) -> bool {
	if f == nil || f.kind != .Native || f.native_descriptor == nil {
		return false
	}
	size_px := f32(f.native_size_quarter) * 0.25
	face, ok := odui_coretext.face_for_descriptor(f.native_descriptor, size_px)
	return ok && odui_coretext.glyph_index(face, u32(cp)) != 0
}

// native_shape_run builds a Shaped_Run from CTLine output. It returns false for
// any line whose glyph count differs from its code-point count (complex
// scripts, combining marks), so the caller can keep the stb path.
native_shape_run :: proc(fs: ^Font_System, text: string, style: Shape_Style, size_px: f32) -> (^Shaped_Run, bool) {
	eff := effective_style(style, size_px)
	face, fok := native_face_for_style(eff, size_px)
	if !fok {
		return nil, false
	}
	ascent, descent, leading := odui_coretext.metrics(face)
	line_height := ascent + descent + max(leading, 0)
	if line_height <= 0 {
		line_height = size_px
	}

	glyphs := make([dynamic]Shaped_Glyph, 0, len(text), context.temp_allocator)
	breaks := make([dynamic]u32, 0, len(text) / 2 + 1, context.temp_allocator)
	hard := make([dynamic]u32, 0, 4, context.temp_allocator)
	codepoints := make([dynamic]rune, 0, len(text), context.temp_allocator)
	cp_bytes := make([dynamic]u32, 0, len(text), context.temp_allocator)
	clusters := make([dynamic]Cluster_Span, 0, len(text), context.temp_allocator)

	x_base: f32 = 0
	line_start := 0
	i := 0
	for i <= len(text) {
		if i < len(text) && text[i] != '\n' {
			i += 1
			continue
		}
		line_end := i
		if line_end > line_start && text[line_end - 1] == '\r' {
			line_end -= 1
		}
		line_text := text[line_start:line_end]
		if len(line_text) > 0 {
			line, lok := odui_coretext.shape_line(
				face,
				line_text,
				context.temp_allocator,
				feature_bits(eff.features),
				.No_Ligatures not_in eff.features,
			)
			if !lok {
				return nil, false
			}
			// UTF-16 string index -> UTF-8 byte offset for source clusters.
			byte_map := make([dynamic]u32, 0, len(line_text) + 1, context.temp_allocator)
			it := line_text
			off: u32 = 0
			it = line_text
			for len(it) > 0 {
				cp, sz := utf8.decode_rune_in_string(it)
				if sz <= 0 {
					break
				}
				append(&byte_map, off)
				if cp > 0xFFFF {
					append(&byte_map, off) // surrogate pair: both units start here
				}
				it = it[sz:]
				off += u32(sz)
			}
			run_ids := make([]u16, len(line.runs), context.temp_allocator)
			for r, ri in line.runs {
				run_ids[ri] = native_font_for_descriptor(fs, r.name, rawptr(r.descriptor), size_px)
				line.runs[ri].descriptor = nil
			}
			if !native_run_ids_valid(fs, run_ids) {
				odui_coretext.line_destroy(&line)
				return nil, false
			}
			line_first_glyph := len(glyphs)
			for g in line.glyphs {
				idx := int(g.cluster_utf16)
				if idx < 0 || idx >= len(byte_map) || int(g.run) >= len(line.runs) {
					odui_coretext.line_destroy(&line)
					return nil, false
				}
				font_id := run_ids[g.run]
				append(&glyphs, Shaped_Glyph {
					font_id = font_id,
					glyph = g.glyph,
					cluster = u32(line_start) + byte_map[idx],
					x = x_base + g.x,
					y = g.y,
					advance = g.advance,
				})
			}
			// Group glyphs that share one source cluster. CoreText gives the
			// source UTF-16 index; the next distinct index (or the line end) is
			// the cluster's byte end.
			gi := 0
			for gi < len(line.glyphs) {
				start16 := line.glyphs[gi].cluster_utf16
				gj := gi + 1
				for gj < len(line.glyphs) && line.glyphs[gj].cluster_utf16 == start16 {
					gj += 1
				}
				start_byte := u32(line_start) + byte_map[int(start16)]
				end_byte := u32(line_start + len(line_text))
				if gj < len(line.glyphs) {
					end_byte = u32(line_start) + byte_map[int(line.glyphs[gj].cluster_utf16)]
				}
				runes := 0
				it2 := text[int(start_byte):int(end_byte)]
				for len(it2) > 0 {
					_, sz := utf8.decode_rune_in_string(it2)
					if sz <= 0 {
						break
					}
					it2 = it2[sz:]
					runes += 1
				}
				append(&clusters, Cluster_Span{
					first_glyph = u32(line_first_glyph + gi),
					glyph_count = u32(gj - gi),
					byte_start = start_byte,
					byte_end = end_byte,
					rune_count = u8(min(runes, 255)),
				})
				gi = gj
			}
			x_base += line.width
			odui_coretext.line_destroy(&line)
			it = line_text
			cp_off: u32 = 0
			for len(it) > 0 {
				cp, sz := utf8.decode_rune_in_string(it)
				if sz <= 0 {
					break
				}
				append(&codepoints, cp)
				append(&cp_bytes, u32(line_start) + cp_off)
				it = it[sz:]
				cp_off += u32(sz)
			}
		}
		if i < len(text) {
			append(&hard, u32(len(glyphs)))
			i += 1
			line_start = i
		} else {
			break
		}
	}

	if len(glyphs) == 0 {
		return nil, false
	}
	run := new(Shaped_Run, fs.allocator)
	run.glyphs = make([]Shaped_Glyph, len(glyphs), fs.allocator)
	copy(run.glyphs, glyphs[:])
	run.clusters = make([]Cluster_Span, len(clusters), fs.allocator)
	copy(run.clusters, clusters[:])
	run.break_opps = make([]u32, len(breaks), fs.allocator)
	copy(run.break_opps, breaks[:])
	run.hard_breaks = make([]u32, len(hard), fs.allocator)
	copy(run.hard_breaks, hard[:])
	if len(codepoints) > 0 {
		br := make([dynamic]u32, 0, len(codepoints), context.temp_allocator)
		break_opportunities(codepoints[:], len(codepoints), &br)
		mapped := make([dynamic]u32, 0, len(br), context.temp_allocator)
		for b in br {
			target := b < u32(len(cp_bytes)) ? cp_bytes[int(b)] : u32(len(text))
			glyph_index := len(glyphs)
			for span in clusters {
				if span.byte_start >= target {
					glyph_index = int(span.first_glyph)
					break
				}
			}
			append(&mapped, u32(glyph_index))
		}
		new_breaks := make([]u32, len(mapped), fs.allocator)
		copy(new_breaks, mapped[:])
		delete(run.break_opps, fs.allocator)
		run.break_opps = new_breaks
	}
	run.width = x_base
	run.ascent = ascent
	run.line_height = line_height
	run.direction = .LTR
	return run, true
}
