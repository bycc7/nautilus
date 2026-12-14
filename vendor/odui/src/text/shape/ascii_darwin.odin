#+build darwin
package odui_shape

import "core:math"

import odui_coretext "odui:text/coretext"

ASCII_FIRST :: u8(' ')
ASCII_LAST :: u8('~')
ASCII_COUNT :: int(ASCII_LAST - ASCII_FIRST + 1)
ASCII_MAX_LEN :: 64
ASCII_CHECKED_FIRST :: u64(32)
ASCII_CHECKED_EVERY :: u64(256)
ASCII_TOLERANCE :: f32(1e-3)

Ascii_Glyph :: struct {
	font_id: u16,
	glyph:   u32,
	advance: f32,
	known:   bool,
	usable:  bool,
}

Ascii_Pair :: struct {
	advance: f32,
	known:   bool,
	usable:  bool,
}

Ascii_Font :: struct {
	glyphs:      [ASCII_COUNT]Ascii_Glyph,
	pairs:       [ASCII_COUNT]^[ASCII_COUNT]Ascii_Pair,
	ascent:      f32,
	line_height: f32,
	lines:       u64,
	checked:     u64,
	disagreed:   bool,
}

Ascii_Key :: struct {
	ct_font:      rawptr,
	feature_bits: u8,
}

Ascii_State :: struct {
	fonts:        map[Ascii_Key]^Ascii_Font,
	last_valid:   bool,
	last_weight:  u16,
	last_optical: u16,
	last_italic:  bool,
	last_size_q:  u16,
	last_feat:    u8,
	last_face:    ^odui_coretext.Face,
	last_af:      ^Ascii_Font,
}

native_ascii_destroy :: proc(fs: ^Font_System) {
	if fs == nil || fs.ascii_cache == nil {
		return
	}
	state := (^Ascii_State)(fs.ascii_cache)
	alloc := font_system_allocator(fs)
	for _, af in state.fonts {
		if af == nil {
			continue
		}
		for row in af.pairs {
			if row != nil {
				free(row, alloc)
			}
		}
		free(af, alloc)
	}
	delete(state.fonts)
	free(state, alloc)
	fs.ascii_cache = nil
}

@(private = "file")
ascii_state :: proc(fs: ^Font_System) -> ^Ascii_State {
	if fs.ascii_cache != nil {
		return (^Ascii_State)(fs.ascii_cache)
	}
	alloc := font_system_allocator(fs)
	st := new(Ascii_State, alloc)
	st.fonts = make(map[Ascii_Key]^Ascii_Font, alloc)
	fs.ascii_cache = st
	return st
}

may_be_ascii :: proc(text: string) -> (ok: bool, has_breaks: bool) {
	n := len(text)
	if n == 0 || n > ASCII_MAX_LEN {
		return false, false
	}
	for i in 0 ..< n {
		b := text[i]
		if b < ASCII_FIRST || b > ASCII_LAST {
			return false, false
		}
		if b == ' ' || b == '-' {
			has_breaks = true
		}
	}
	return true, has_breaks
}

@(private = "file")
ascii_probe_glyph :: proc(
	fs: ^Font_System,
	af: ^Ascii_Font,
	a: u8,
	face: ^odui_coretext.Face,
	size_px: f32,
	feat_bits: u8,
) -> ^Ascii_Glyph {
	g := &af.glyphs[a]
	if g.known {
		return g
	}
	g.known = true
	ch := [1]u8{ASCII_FIRST + a}
	line, lok := odui_coretext.shape_line(
		face,
		string(ch[:]),
		context.temp_allocator,
		feat_bits,
		(feat_bits & FEATURE_BIT_NO_LIGATURES) == 0,
	)
	if !lok {
		return g
	}
	defer odui_coretext.line_destroy(&line)
	if len(line.runs) != 1 || len(line.glyphs) != 1 {
		return g
	}
	s := line.glyphs[0]
	if s.x != 0 || s.y != 0 || s.cluster_utf16 != 0 || s.run != 0 {
		return g
	}
	fid := native_font_for_descriptor(fs, line.runs[0].name, rawptr(line.runs[0].descriptor), size_px)
	line.runs[0].descriptor = nil
	if !native_run_ids_valid(fs, {fid}) {
		return g
	}
	g^ = Ascii_Glyph {
		font_id = fid,
		glyph   = s.glyph,
		advance = s.advance,
		known   = true,
		usable  = true,
	}
	return g
}

@(private = "file")
ascii_probe_pair :: proc(
	fs: ^Font_System,
	af: ^Ascii_Font,
	a, b: u8,
	face: ^odui_coretext.Face,
	size_px: f32,
	feat_bits: u8,
) -> ^Ascii_Pair {
	row := af.pairs[a]
	if row == nil {
		row = new([ASCII_COUNT]Ascii_Pair, font_system_allocator(fs))
		af.pairs[a] = row
	}
	p := &row[b]
	if p.known {
		return p
	}
	p.known = true
	first := ascii_probe_glyph(fs, af, a, face, size_px, feat_bits)
	second := ascii_probe_glyph(fs, af, b, face, size_px, feat_bits)
	if !first.usable || !second.usable || first.font_id != second.font_id {
		return p
	}
	pair_bytes := [2]u8{ASCII_FIRST + a, ASCII_FIRST + b}
	line, lok := odui_coretext.shape_line(
		face,
		string(pair_bytes[:]),
		context.temp_allocator,
		feat_bits,
		(feat_bits & FEATURE_BIT_NO_LIGATURES) == 0,
	)
	if !lok {
		return p
	}
	defer odui_coretext.line_destroy(&line)
	if len(line.runs) != 1 || len(line.glyphs) != 2 {
		return p
	}
	if line.runs[0].name != fs.fonts[first.font_id].name {
		return p
	}
	g0 := line.glyphs[0]
	g1 := line.glyphs[1]
	if g0.glyph == first.glyph &&
	   g1.glyph == second.glyph &&
	   g0.run == 0 &&
	   g1.run == 0 &&
	   g0.x == 0 &&
	   g0.y == 0 &&
	   g1.y == 0 &&
	   g0.cluster_utf16 == 0 &&
	   g1.cluster_utf16 == 1 &&
	   math.abs(g1.x - g0.advance) <= ASCII_TOLERANCE {
		p^ = Ascii_Pair {
			advance = g0.advance,
			known   = true,
			usable  = true,
		}
	}
	return p
}

@(private = "file")
ascii_same_run :: proc(a, b: ^Shaped_Run) -> bool {
	if a == nil || b == nil || len(a.glyphs) != len(b.glyphs) || len(a.break_opps) != len(b.break_opps) {
		return false
	}
	if math.abs(a.width - b.width) > ASCII_TOLERANCE || a.ascent != b.ascent || a.line_height != b.line_height {
		return false
	}
	for i in 0 ..< len(a.break_opps) {
		if a.break_opps[i] != b.break_opps[i] {
			return false
		}
	}
	for i in 0 ..< len(a.glyphs) {
		g := &a.glyphs[i]
		h := &b.glyphs[i]
		if g.font_id != h.font_id ||
		   g.glyph != h.glyph ||
		   g.cluster != h.cluster ||
		   g.y != h.y ||
		   math.abs(g.x - h.x) > ASCII_TOLERANCE ||
		   math.abs(g.advance - h.advance) > ASCII_TOLERANCE {
			return false
		}
	}
	return true
}

shape_run_ascii :: proc(fs: ^Font_System, text: string, eff: Shape_Style, size_px: f32) -> (^Shaped_Run, bool) {
	ascii_ok, has_breaks := may_be_ascii(text)
	if !ascii_ok {
		return nil, false
	}
	feat_bits := feature_bits(eff.features)
	st := ascii_state(fs)
	alloc := font_system_allocator(fs)
	size_q := font_size_quarter(size_px)
	face: ^odui_coretext.Face
	af: ^Ascii_Font
	if st.last_valid &&
	   eff.face.family == "" &&
	   eff.face.language == "" &&
	   eff.face.weight == st.last_weight &&
	   eff.face.optical == st.last_optical &&
	   eff.face.italic == st.last_italic &&
	   size_q == st.last_size_q &&
	   feat_bits == st.last_feat {
		face = st.last_face
		af = st.last_af
	} else {
		fok: bool
		face, fok = native_face_for_style(eff, size_px)
		if !fok || face.font == nil {
			return nil, false
		}
		key := Ascii_Key{ct_font = rawptr(face.font), feature_bits = feat_bits}
		af = st.fonts[key]
		if af == nil {
			af = new(Ascii_Font, alloc)
			ascent, descent, leading := odui_coretext.metrics(face)
			lh := ascent + descent + max(leading, 0)
			if lh <= 0 {
				lh = size_px
			}
			af.ascent = ascent
			af.line_height = lh
			st.fonts[key] = af
		}
		if eff.face.family == "" && eff.face.language == "" {
			st.last_valid = true
			st.last_weight = eff.face.weight
			st.last_optical = eff.face.optical
			st.last_italic = eff.face.italic
			st.last_size_q = size_q
			st.last_feat = feat_bits
			st.last_face = face
			st.last_af = af
		}
	}
	if af.disagreed {
		return nil, false
	}

	n := len(text)
	font_id: u16
	for i in 0 ..< n {
		a := text[i] - ASCII_FIRST
		g := ascii_probe_glyph(fs, af, a, face, size_px, feat_bits)
		if !g.usable {
			return nil, false
		}
		if i == 0 {
			font_id = g.font_id
		} else if g.font_id != font_id {
			return nil, false
		}
		if i + 1 < n {
			p := ascii_probe_pair(fs, af, a, text[i + 1] - ASCII_FIRST, face, size_px, feat_bits)
			if !p.usable {
				return nil, false
			}
		}
	}

	run := new(Shaped_Run, alloc)
	glyphs := make([]Shaped_Glyph, n, alloc)
	clusters := make([]Cluster_Span, n, alloc)
	pen: f64 = 0
	edge: f32 = 0
	for i in 0 ..< n {
		a := text[i] - ASCII_FIRST
		g := &af.glyphs[a]
		adv := g.advance
		if i + 1 < n {
			adv = af.pairs[a][text[i + 1] - ASCII_FIRST].advance
		}
		x := f32(pen)
		glyphs[i] = Shaped_Glyph {
			font_id = g.font_id,
			glyph   = g.glyph,
			cluster = u32(i),
			x       = x,
			advance = adv,
		}
		clusters[i] = Cluster_Span {
			first_glyph = u32(i),
			glyph_count = 1,
			byte_start  = u32(i),
			byte_end    = u32(i + 1),
			rune_count  = 1,
		}
		edge = max(edge, x + adv)
		pen += f64(adv)
	}

	if has_breaks {
		cps: [ASCII_MAX_LEN]rune
		for i in 0 ..< n {
			cps[i] = rune(text[i])
		}
		br := make([dynamic]u32, 0, n, context.temp_allocator)
		break_opportunities(cps[:n], n, &br)
		if len(br) > 0 {
			run.break_opps = make([]u32, len(br), alloc)
			copy(run.break_opps, br[:])
		}
	}

	run.glyphs = glyphs
	run.clusters = clusters
	run.width = edge
	run.ascent = af.ascent
	run.line_height = af.line_height
	run.direction = .LTR

	af.lines += 1
	if af.checked < ASCII_CHECKED_FIRST || af.lines % ASCII_CHECKED_EVERY == 0 {
		if sys_run, sok := native_shape_run(fs, text, eff, size_px); sok {
			if !ascii_same_run(run, sys_run) {
				af.disagreed = true
				shaped_run_free(fs, run)
				return sys_run, true
			}
			shaped_run_free(fs, sys_run)
			af.checked += 1
		} else {
			af.disagreed = true
			shaped_run_free(fs, run)
			return nil, false
		}
	}
	return run, true
}

ascii_fast_stats :: proc(fs: ^Font_System) -> (lines, checked, disagreed_fonts: u64) {
	if fs == nil || fs.ascii_cache == nil {
		return 0, 0, 0
	}
	st := (^Ascii_State)(fs.ascii_cache)
	for _, af in st.fonts {
		if af == nil {
			continue
		}
		lines += af.lines
		checked += af.checked
		if af.disagreed {
			disagreed_fonts += 1
		}
	}
	return
}
