#+build windows
package odui_shape

// S4 Windows native text: DirectWrite owns face selection, glyph ids,
// advances, metrics, and rasterization. odui still owns line breaking.

import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"
import win "core:sys/windows"

import odui_dwrite "odui:text/dwrite"

DEFAULT_WINDOWS_FACE :: "Segoe UI"

Native_Codepoint :: struct {
	cp:         rune,
	byte_start: u32,
	byte_end:   u32,
	utf16:      u32,
	units:      u32,
	kind:       u8, // 0 visible, 1 CR, 2 LF
}

Native_Segment :: struct {
	first_cp: int,
	end_cp:   int,
	face:     ^odui_dwrite.Face,
	name:     string,
	key:      Face_Key,
}

@(private = "file")
native_face_for_style :: proc(style: Shape_Style, size_px: f32) -> (^odui_dwrite.Face, string, bool) {
	eff := effective_style(style, size_px)
	name := eff.face.family
	if name == "" {
		name = DEFAULT_WINDOWS_FACE
	}
	face, ok := odui_dwrite.face_for_style(name, size_px, eff.face.weight, eff.face.italic)
	return face, name, ok
}

native_backend_available :: proc(kind: Text_Backend_Kind) -> bool {
	return kind == .DirectWrite && odui_dwrite.init()
}

native_ascii_destroy :: proc(fs: ^Font_System) {
}

native_metrics_for :: proc(style: Shape_Style, size_px: f32) -> (ascent, line_height: f32, ok: bool) {
	face, _, fok := native_face_for_style(style, size_px)
	if !fok {
		return 0, 0, false
	}
	a, d, l, mok := odui_dwrite.metrics(face)
	if !mok {
		return 0, 0, false
	}
	return a, a + d + max(l, 0), true
}

@(private = "file")
native_font_for_face :: proc(fs: ^Font_System, key: Face_Key, name: string, face: ^odui_dwrite.Face, size_px: f32) -> u16 {
	if face == nil || name == "" {
		return 0
	}
	size_q := font_size_quarter(size_px)
	for i in 0 ..< fs.font_count {
		f := &fs.fonts[i]
		k := f.face_key
		if f.kind == .Native && f.native_descriptor == rawptr(face) &&
		   f.native_size_quarter == size_q && k.family == key.family &&
		   k.weight == key.weight && k.optical == key.optical &&
		   k.italic == key.italic && k.language == key.language {
			return u16(i)
		}
	}
	if fs.font_count >= MAX_FONTS {
		return 0
	}
	id := fs.font_count
	stored_name := strings.clone(name, virtual.arena_allocator(&fs.arena))
	stored_family := strings.clone(key.family, virtual.arena_allocator(&fs.arena))
	stored_language := strings.clone(key.language, virtual.arena_allocator(&fs.arena))
	fs.fonts[id] = Font {
		name = stored_name,
		kind = .Native,
		face_key = {
			family = stored_family,
			weight = key.weight,
			optical = key.optical,
			italic = key.italic,
			language = stored_language,
		},
		native_descriptor = rawptr(face),
		native_size_quarter = size_q,
	}
	fs.font_count += 1
	return u16(id)
}

native_font_for_descriptor :: proc(fs: ^Font_System, name: string, descriptor: rawptr, size_px: f32) -> u16 {
	if descriptor == nil {
		return 0
	}
	return native_font_for_face(fs, Face_Key{family = name}, name, (^odui_dwrite.Face)(descriptor), size_px)
}

native_font_covers :: proc(f: ^Font, cp: rune) -> bool {
	if f == nil || f.kind != .Native || f.native_descriptor == nil {
		return false
	}
	face := (^odui_dwrite.Face)(f.native_descriptor)
	return odui_dwrite.glyph_index(face, u32(cp)) != 0
}

native_font_release :: proc(f: ^Font) {
	// DirectWrite named faces are owned by dwrite's process-wide cache.
}

@(private = "file")
native_face_for_codepoint :: proc(
	primary: ^odui_dwrite.Face,
	primary_name: string,
	key: Face_Key,
	cp: rune,
	size_px: f32,
) -> (^odui_dwrite.Face, string, Face_Key, bool) {
	if primary != nil && odui_dwrite.glyph_index(primary, u32(cp)) != 0 {
		return primary, primary_name, key, true
	}
	eff := effective_style(Shape_Style{face = key}, size_px)
	// Emoji first, but only for a glyph the face paints in color (COLR/CPAL):
	// a monochrome symbol stays with the UI face, as DirectWrite's fallback
	// leaves it.
	if face, ok := odui_dwrite.face_for_style("Segoe UI Emoji", size_px, eff.face.weight, eff.face.italic); ok {
		if gi := odui_dwrite.glyph_index(face, u32(cp)); gi != 0 {
			layers: [2]odui_dwrite.Color_Layer
			if n, has := odui_dwrite.color_layers(face, gi, layers[:]); has && n > 0 {
				fallback := key
				fallback.family = "Segoe UI Emoji"
				return face, "Segoe UI Emoji", fallback, true
			}
		}
	}
	names := [4]string{primary_name, "Segoe UI Symbol", "Microsoft YaHei UI", "SimSun"}
	for name in names {
		if name == "" || name == primary_name {
			continue
		}
		face, ok := odui_dwrite.face_for_style(name, size_px, eff.face.weight, eff.face.italic)
		if ok && odui_dwrite.glyph_index(face, u32(cp)) != 0 {
			fallback := key
			fallback.family = name
			return face, name, fallback, true
		}
	}
	return nil, "", {}, false
}

native_shape_run :: proc(fs: ^Font_System, text: string, style: Shape_Style, size_px: f32) -> (^Shaped_Run, bool) {
	if text == "" {
		return nil, false
	}
	eff := effective_style(style, size_px)
	primary, primary_name, fok := native_face_for_style(eff, size_px)
	if !fok {
		return nil, false
	}
	ascent, descent, leading, cap_height, x_height, mok := odui_dwrite.metrics_ex(primary)
	if !mok {
		return nil, false
	}
	line_height := ascent + descent + max(leading, 0)
	if line_height <= 0 {
		return nil, false
	}

	utf16 := win.utf8_to_utf16(text, context.temp_allocator)
	if len(utf16) == 0 {
		return nil, false
	}
	locale := win.utf8_to_utf16(eff.face.language, context.temp_allocator)
	records := make([dynamic]Native_Codepoint, 0, len(text), context.temp_allocator)
	codepoints := make([dynamic]rune, 0, len(text), context.temp_allocator)
	it := text
	byte_offset: u32 = 0
	utf16_offset: u32 = 0
	for len(it) > 0 {
		cp, size := utf8.decode_rune_in_string(it)
		if size <= 0 {
			return nil, false
		}
		units: u32 = 1
		if cp > 0xFFFF {
			units = 2
		}
		kind: u8 = 0
		if cp == '\r' {
			kind = 1
		} else if cp == '\n' {
			kind = 2
		} else {
			append(&codepoints, cp)
		}
		append(&records, Native_Codepoint{
			cp = cp,
			byte_start = byte_offset,
			byte_end = byte_offset + u32(size),
			utf16 = utf16_offset,
			units = units,
			kind = kind,
		})
		it = it[size:]
		byte_offset += u32(size)
		utf16_offset += units
	}

	segments := make([dynamic]Native_Segment, 0, 4, context.temp_allocator)
	hard_at_cp := make([dynamic]u32, 0, 4, context.temp_allocator)
	current := -1
	visible_count := 0
	for rec, ci in records {
		if rec.kind == 1 {
			current = -1
			continue
		}
		if rec.kind == 2 {
			current = -1
			append(&hard_at_cp, u32(visible_count))
			continue
		}
		face, name, key, ok := native_face_for_codepoint(primary, primary_name, eff.face, rec.cp, size_px)
		if !ok {
			return nil, false
		}
		if current < 0 || segments[current].face != face || segments[current].name != name {
			append(&segments, Native_Segment{first_cp = ci, end_cp = ci + 1, face = face, name = name, key = key})
			current = len(segments) - 1
		} else {
			segments[current].end_cp = ci + 1
		}
		visible_count += 1
	}
	if visible_count == 0 {
		return nil, false
	}

	glyphs := make([dynamic]Shaped_Glyph, 0, visible_count, context.temp_allocator)
	clusters := make([dynamic]Cluster_Span, 0, visible_count, context.temp_allocator)
	x: f32 = 0
	for segment in segments {
		start16 := records[segment.first_cp].utf16
		last := records[segment.end_cp - 1]
		end16 := last.utf16 + last.units
		shaped, sok := odui_dwrite.shape_text(
			segment.face,
			utf16[start16:end16],
			locale,
			context.temp_allocator,
			feature_bits(eff.features),
			.No_Ligatures not_in eff.features,
		)
		if !sok {
			delete(shaped.glyphs, context.temp_allocator)
			delete(shaped.script_runs, context.temp_allocator)
			return nil, false
		}
		if len(shaped.glyphs) != segment.end_cp - segment.first_cp {
			delete(shaped.glyphs, context.temp_allocator)
			delete(shaped.script_runs, context.temp_allocator)
			return nil, false
		}
		font_id := native_font_for_face(fs, segment.key, segment.name, segment.face, size_px)
		if font_id == 0 {
			delete(shaped.glyphs, context.temp_allocator)
			delete(shaped.script_runs, context.temp_allocator)
			return nil, false
		}
		for g, i in shaped.glyphs {
			rec := records[segment.first_cp + i]
			if int(g.cluster) != int(rec.utf16 - start16) {
				delete(shaped.glyphs, context.temp_allocator)
				delete(shaped.script_runs, context.temp_allocator)
				return nil, false
			}
			first_glyph := u32(len(glyphs))
			// A COLR/CPAL emoji shapes as one glyph per layer, drawn back to
			// front; only the first layer carries the advance. Everything else
			// appends one plain glyph.
			layer_colors: [32]odui_dwrite.Color_Layer
			layer_n, has_color := odui_dwrite.color_layers(segment.face, u16(g.glyph), layer_colors[:])
			if has_color {
				for li in 0 ..< layer_n {
					c := layer_colors[li]
					_ = c
					append(&glyphs, Shaped_Glyph{
						font_id = font_id,
						glyph   = u32(c.glyph),
						cluster = rec.byte_start,
						x       = x + g.advance_offset,
						y       = g.ascender_offset,
						advance = li == 0 ? g.advance : 0,
						color   = c.color,
						colored = true,
					})
					append(&clusters, Cluster_Span{
						first_glyph = first_glyph + u32(li),
						glyph_count = 1,
						byte_start = rec.byte_start,
						byte_end = rec.byte_end,
						rune_count = 1,
					})
				}
				x += g.advance
				continue
			}
			append(&glyphs, Shaped_Glyph{
				font_id = font_id,
				glyph = u32(g.glyph),
				cluster = rec.byte_start,
				x = x + g.advance_offset,
				y = g.ascender_offset,
				advance = g.advance,
			})
			append(&clusters, Cluster_Span{
				first_glyph = first_glyph,
				glyph_count = 1,
				byte_start = rec.byte_start,
				byte_end = rec.byte_end,
				rune_count = 1,
			})
			x += g.advance
		}
		delete(shaped.glyphs, context.temp_allocator)
		delete(shaped.script_runs, context.temp_allocator)
	}

	breaks := make([dynamic]u32, 0, visible_count, context.temp_allocator)
	break_opportunities(codepoints[:], len(glyphs), &breaks)
	run := new(Shaped_Run, fs.allocator)
	run.glyphs = make([]Shaped_Glyph, len(glyphs), fs.allocator)
	copy(run.glyphs, glyphs[:])
	run.clusters = make([]Cluster_Span, len(clusters), fs.allocator)
	copy(run.clusters, clusters[:])
	run.break_opps = make([]u32, len(breaks), fs.allocator)
	copy(run.break_opps, breaks[:])
	run.hard_breaks = make([]u32, len(hard_at_cp), fs.allocator)
	copy(run.hard_breaks, hard_at_cp[:])
	run.width = x
	run.ascent = ascent
	run.line_height = line_height
	run.cap_height = cap_height
	run.x_height = x_height
	run.direction = .LTR
	return run, true
}
