package odui_shape

import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:unicode/utf8"

import odui_base "odui:base"

// shape_run produces (or returns a cached) single-line Shaped_Run. The cache key
// is §5.1's Shape_Cache_Key; the wrap width is deliberately absent.
// shape_run_styled is the S2 entry point: it resolves the Face_Key, applies
// the process backend, and caches by face (not only by font id). Native
// shaping that cannot preserve 1:1 clusters falls back to stb for that line.
shape_run_styled :: proc(fs: ^Font_System, text: string, style: Shape_Style, size_px: f32, dpi_scale: f32) -> ^Shaped_Run {
	eff := effective_style(style, size_px)
	font_id := resolve_font_id(fs, eff.face)
	if fs.backend_kind == .DirectWrite {
		// Native face records are discovered while shaping. The face hash and
		// backend already identify the style; a growing font registry must not
		// change the cache key between the first and second frame.
		font_id = 0
	}
	key := Shape_Cache_Key {
		font_id         = font_id,
		size_quarter_px = font_size_quarter(size_px),
		dpi_hundredths  = u16(min(65535, int(dpi_scale * 100 + 0.5))),
		style_flags     = u16(feature_bits(eff.features)),
		letter_spacing_64ths = i32(math.round(eff.letter_spacing * 64)),
		backend         = fs.backend_kind,
		face_fnv64      = face_key_hash(eff.face),
		font_weight     = eff.face.weight,
		font_optical    = eff.face.optical,
		text_len        = u32(len(text)),
		text_fnv64      = odui_base.fnv64a_seeded(transmute([]u8)text, 0xcbf29ce484222325),
	}
	if cached, ok := fs.cache[key]; ok {
		cached.last_used_frame = fs.frame
		fs.hits += 1
		return cached
	}
	fs.misses += 1

	if native_style_enabled(fs, eff.face) {
		when ODIN_OS == .Darwin {
			if fs.backend_kind == .CoreText {
				if run, ok := shape_run_ascii(fs, text, eff, size_px); ok {
					apply_letter_spacing(run, eff.letter_spacing)
					run.last_used_frame = fs.frame
					cache_insert_with_lru(fs, key, run)
					return run
				}
			}
		}
		if run, ok := native_shape_run(fs, text, eff, size_px); ok {
			apply_letter_spacing(run, eff.letter_spacing)
			run.last_used_frame = fs.frame
			cache_insert_with_lru(fs, key, run)
			return run
		}
	}
	return shape_run_stb(fs, text, stb_font_id_for_face(fs, eff.face), size_px, dpi_scale, key, eff.features, eff.letter_spacing)
}

// apply_letter_spacing adds tracking after every glyph in place. Both the
// per-glyph advance and every later pen position grow, so measurement
// (x + advance), wrapping and emission all see the same line. The last glyph's
// spacing is trailing width, matching how the cache key records it.
apply_letter_spacing :: proc(run: ^Shaped_Run, spacing: f32) {
	if run == nil || spacing == 0 || len(run.glyphs) == 0 {
		return
	}
	shift: f32
	for &g in run.glyphs {
		g.x += shift
		g.advance += spacing
		shift += spacing
	}
	run.width += shift
}

// shape_run keeps the pre-S2 call shape. With the native backend, the default
// (font_id 0) means the system UI face; explicit ids still resolve their face.
shape_run :: proc(fs: ^Font_System, text: string, font_id: u16, size_px: f32, dpi_scale: f32) -> ^Shaped_Run {
	return shape_run_styled(fs, text, shape_style_for_font_id(fs, font_id, size_px), size_px, dpi_scale)
}

// shape_style_for_font_id preserves the pre-S2 call shape: the native default
// (font_id 0) stays the system style; explicit ids resolve their face key.
shape_style_for_font_id :: proc(fs: ^Font_System, font_id: u16, size_px: f32) -> Shape_Style {
	style := Shape_Style{size_dip = size_px}
	if !((fs.backend_kind == .CoreText || fs.backend_kind == .DirectWrite) && font_id == 0) {
		style.face = face_key_for_font(fs, font_id)
	}
	return style
}

// stb_font_id_for_face picks a real stb face for the fallback path. Native
// fallback faces have no stb info, so prefer the first stb face in the chain.
stb_font_id_for_face :: proc(fs: ^Font_System, face: Face_Key) -> u16 {
	id := resolve_font_id(fs, face)
	if int(id) < fs.font_count && (fs.fonts[id].kind == .Stb || fs.fonts[id].kind == .Synthetic) {
		return id
	}
	for i in 0 ..< fs.font_count {
		if fs.fonts[i].kind == .Stb {
			return u16(i)
		}
	}
	return 0
}

shape_run_stb :: proc(
	fs: ^Font_System,
	text: string,
	font_id: u16,
	size_px: f32,
	dpi_scale: f32,
	key: Shape_Cache_Key,
	features: Font_Features,
	letter_spacing: f32,
) -> ^Shaped_Run {
	// Heap-allocated per entry (fs.allocator), not the shaping arena: cache
	// eviction must reclaim the memory, and an arena only grows. Arena blocks
	// are never returned, so arena-owned runs made footprint a high-water
	// mark of every run ever shaped (grid grew 130->335MB in 30s).
	run := new(Shaped_Run, fs.allocator)
	run.direction = .LTR
	glyphs := make([dynamic]Shaped_Glyph, 0, len(text), fs.allocator)
	breaks := make([dynamic]u32, 0, len(text) / 2 + 1, fs.allocator)
	codepoints := make([dynamic]rune, 0, len(text), fs.allocator)
	hard := make([dynamic]u32, 0, 4, fs.allocator)
	clusters := make([dynamic]Cluster_Span, 0, len(text), fs.allocator)

	x: f32 = 0
	prev_glyph: u32 = 0
	prev_font: u16 = 0

	font := &fs.fonts[font_id]
	scale: f32 = 1
	if font.kind == .Stb && ensure_stb_font(font) {
		scale = Stb_ScaleForPixelHeight(font.info, size_px)
	}

	// §5.1 fallback is per codepoint: a missing glyph switches font, not text.
	it := text
	for len(it) > 0 {
		start_byte := u32(len(text) - len(it))
		cp, size := utf8.decode_rune_in_string(it)
		if size == 0 {
			break
		}
		it = it[size:]
		end_byte := u32(len(text) - len(it))
		if cp == '\r' {
			// Windows line endings: CR contributes no glyph and no advance.
			continue
		}
		if cp == '\n' {
			// Explicit line break: no glyph; the next glyph starts a new line.
			// Repeated entries at the same index encode empty lines.
			append(&hard, u32(len(glyphs)))
			continue
		}
		append(&codepoints, cp)

		fid := font_id
		if !font_covers(&fs.fonts[font_id], cp) {
			fid = font_id_for(fs, cp)
		}
		f := &fs.fonts[fid]
		glyph: u32 = 0
		advance: f32 = 0
		x_off: f32 = 0
		y_off: f32 = 0
		ink_w: f32 = advance
		ink_h: f32 = size_px
		if f.kind == .Stb && ensure_stb_font(f) {
			glyph = Stb_FindGlyphIndex(f.info, cp)
			s := Stb_ScaleForPixelHeight(f.info, size_px)
			aw, _ := Stb_GetGlyphHMetrics(f.info, glyph)
			advance = aw * s
			// stb has no OpenType feature table: No_Ligatures is already true
			// (one glyph per code point), tabular/slashed have no equivalent,
			// and No_Kerning is the one flag with a real stb effect.
			if prev_glyph != 0 && prev_font == fid && .No_Kerning not_in features {
				advance += Stb_GetGlyphKernAdvance(f.info, prev_glyph, glyph) * s
			}
			// Ink box in physical px: x0 is the offset from the pen (usually
			// slightly negative), width x1-x0. Used 1:1 by the rasterizer and
			// the draw rect (§4.1 glyph crispness).
			ix0, iy0, ix1, iy1 := Stb_GetGlyphBitmapBox(f.info, glyph, s)
			x_off = f32(ix0)
			y_off = f32(iy0)
			ink_w = f32(max(1, ix1 - ix0))
			ink_h = f32(max(1, iy1 - iy0))
		} else {
			// Synthetic metrics: CJK is one em wide, everything else half an em.
			glyph = u32(cp)
			advance = size_px * (is_cjk(cp) ? 1.0 : 0.5)
		}
		first_glyph := u32(len(glyphs))
		append(&glyphs, Shaped_Glyph{font_id = fid, glyph = glyph, cluster = start_byte, x = x, y = 0, advance = advance, x_off = x_off, y_off = y_off, ink_w = ink_w, ink_h = ink_h})
		append(&clusters, Cluster_Span{first_glyph = first_glyph, glyph_count = 1, byte_start = start_byte, byte_end = end_byte, rune_count = 1})
		x += advance
		prev_glyph = glyph
		prev_font = fid
	}

	ascent_px: f32 = font.ascent * size_px
	line_height_px := (font.ascent + font.descent + font.line_gap) * size_px
	if line_height_px <= 0 {
		line_height_px = size_px
	}

	break_opportunities(codepoints[:], len(glyphs), &breaks)
	delete(codepoints)

	run.glyphs = glyphs[:]
	run.clusters = clusters[:]
	run.break_opps = breaks[:]
	run.hard_breaks = hard[:]
	run.width = x
	apply_letter_spacing(run, letter_spacing)
	run.ascent = ascent_px
	run.line_height = line_height_px
	run.last_used_frame = fs.frame
	cache_insert_with_lru(fs, key, run)
	_ = scale
	_ = dpi_scale
	return run
}

// shape_text builds the per-frame Shaped_Text view for a given wrap width.
// lines are allocated from `allocator` (the window frame arena in production).
shape_text :: proc(
	fs: ^Font_System,
	text: string,
	font_id: u16,
	size_px: f32,
	dpi_scale: f32,
	wrap: bool,
	max_width: f32,
	allocator: mem.Allocator,
) -> ^Shaped_Text {
	return shape_text_styled(fs, text, shape_style_for_font_id(fs, font_id, size_px), size_px, dpi_scale, wrap, max_width, allocator)
}

shape_text_styled :: proc(
	fs: ^Font_System,
	text: string,
	style: Shape_Style,
	size_px: f32,
	dpi_scale: f32,
	wrap: bool,
	max_width: f32,
	allocator: mem.Allocator,
) -> ^Shaped_Text {
	run := shape_run_styled(fs, text, style, size_px, dpi_scale)
	st := new(Shaped_Text, allocator)
	st.run = run
	st.width = run.width
	st.height = run.line_height
	st.line_count = 1
	if wrap {
		lines, height, penalty := wrap_run(run, max_width, allocator)
		st.lines = lines
		st.height = height
		st.line_count = u16(len(lines))
		st.break_penalty = penalty
	}
	return st
}

// measure_text returns the single-line width without building a Shaped_Text.
measure_text :: proc(fs: ^Font_System, text: string, font_id: u16, size_px: f32, dpi_scale: f32) -> f32 {
	return measure_text_styled(fs, text, shape_style_for_font_id(fs, font_id, size_px), size_px, dpi_scale)
}

measure_text_styled :: proc(fs: ^Font_System, text: string, style: Shape_Style, size_px: f32, dpi_scale: f32) -> f32 {
	return shape_run_styled(fs, text, style, size_px, dpi_scale).width
}

// text_metrics returns ascent and line height for layout Pass 1. With the
// native backend the default face (font_id 0) uses CTFont metrics; explicit
// stb faces keep their em-fraction metrics.
text_metrics :: proc(fs: ^Font_System, font_id: u16, size_px: f32) -> (ascent, line_height: f32) {
	if (fs.backend_kind == .CoreText || fs.backend_kind == .DirectWrite) && font_id == 0 {
		return text_metrics_styled(fs, Shape_Style{}, size_px)
	}
	return text_metrics_stb(fs, font_id, size_px)
}

@(private = "file")
text_metrics_stb :: proc(fs: ^Font_System, font_id: u16, size_px: f32) -> (ascent, line_height: f32) {
	f := &fs.fonts[font_id]
	if f.kind == .Stb {
		ensure_stb_font(f)
	}
	return f.ascent * size_px, (f.ascent + f.descent + f.line_gap) * size_px
}

// native_style_enabled keeps explicit stb/synthetic faces on their own path.
// A system style (family "") is native; a registered native fallback is native;
// anything resolving to stb/synthetic is not.
native_style_enabled :: proc(fs: ^Font_System, face: Face_Key) -> bool {
	if fs.backend_kind == .DirectWrite {
		// Unknown families fail native_face_for_style and fall back to stb;
		// this keeps explicit system families on the native path.
		return true
	}
	if fs.backend_kind != .CoreText {
		return false
	}
	if face.family == "" {
		return true
	}
	id := resolve_font_id(fs, face)
	return int(id) < fs.font_count && fs.fonts[id].kind == .Native
}

// text_metrics_styled is the S2 metric entry point. Native measures with
// CTFont ascent/descent/leading; stb keeps its em-fraction metrics.
text_metrics_styled :: proc(fs: ^Font_System, style: Shape_Style, size_px: f32) -> (ascent, line_height: f32) {
	eff := effective_style(style, size_px)
	if native_style_enabled(fs, eff.face) {
		if a, lh, ok := native_metrics_for(eff, size_px); ok {
			return a, lh
		}
	}
	return text_metrics_stb(fs, stb_font_id_for_face(fs, eff.face), size_px)
}

// shaped_run_free releases a heap-owned cached run and every slice it owns.
// Only valid for runs allocated with fs.allocator (all three shaping paths);
// never call on arena-owned runs from before this change within a process.
@(private)
shaped_run_free :: proc(fs: ^Font_System, run: ^Shaped_Run) {
	if run == nil {
		return
	}
	alloc := fs.allocator
	if alloc.procedure == nil {
		alloc = context.allocator
	}
	if run.glyphs != nil {
		delete(run.glyphs, alloc)
	}
	if run.clusters != nil {
		delete(run.clusters, alloc)
	}
	if run.break_opps != nil {
		delete(run.break_opps, alloc)
	}
	if run.hard_breaks != nil {
		delete(run.hard_breaks, alloc)
	}
	free(run, alloc)
}

// cache_insert_with_lru inserts a shaped run and keeps len(cache) within
// max_cache_entries. The eviction ring records insertion order, so the cost
// per insert is O(1) amortized. A full-map LRU scan here cost a full sweep
// per miss once the cache filled, which dominated every frame.
cache_insert_with_lru :: proc(fs: ^Font_System, key: Shape_Cache_Key, run: ^Shaped_Run) {
	if old, ok := fs.cache[key]; ok {
		// Re-shaping a live key supersedes its old run; the old ring slot is
		// left behind and skipped later by its stamp.
		shaped_run_free(fs, old)
	}
	if fs.max_cache_entries <= 0 {
		fs.cache[key] = run
		return
	}
	alloc := fs.allocator
	if alloc.procedure == nil {
		alloc = context.allocator
	}
	limit := fs.max_cache_entries
	if fs.cache_order == nil {
		fs.cache_order = make([]Shape_Cache_Key, limit, alloc)
		fs.cache_order_stamp = make([]u64, limit, alloc)
	}
	// Each insert appends one ring slot and every deletion consumes one, so
	// while the map is full the ring is non-empty and each pop either frees a
	// live entry or consumes a slot whose entry cache_evict already dropped.
	for len(fs.cache) >= limit {
		slot := fs.cache_head
		evict_key := fs.cache_order[slot]
		evict_stamp := fs.cache_order_stamp[slot]
		fs.cache_head = (fs.cache_head + 1) % limit
		fs.cache_count -= 1
		if victim, live := fs.cache[evict_key]; live && victim.cache_stamp == evict_stamp {
			shaped_run_free(fs, victim)
			delete_key(&fs.cache, evict_key)
		}
	}
	fs.cache_stamp += 1
	run.cache_stamp = fs.cache_stamp
	tail := (fs.cache_head + fs.cache_count) % limit
	fs.cache_order[tail] = key
	fs.cache_order_stamp[tail] = fs.cache_stamp
	fs.cache_count += 1
	fs.cache[key] = run
}

// cache_evict drops runs not touched for `stale_frames` frames. Called outside
// the frame, never while a frame holds ^Shaped_Run pointers (§5.1).
cache_evict :: proc(fs: ^Font_System, stale_frames: u64) -> int {
	if fs.frame < stale_frames {
		return 0
	}
	cutoff := fs.frame - stale_frames
	dead := make([dynamic]Shape_Cache_Key, 0, 16, context.temp_allocator)
	for k, v in fs.cache {
		if v.last_used_frame < cutoff {
			append(&dead, k)
		}
	}
	for k in dead {
		if victim, ok := fs.cache[k]; ok {
			shaped_run_free(fs, victim)
		}
		delete_key(&fs.cache, k)
	}
	return len(dead)
}
