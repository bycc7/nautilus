package odui_shape

import c "core:c"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import stbtt "vendor:stb/truetype"

// Thin typed wrappers around stb_truetype so the rest of the text module never
// touches c.int conversions.

Stb_Font :: struct {
	info: stbtt.fontinfo,
}

Stb_FindGlyphIndex :: #force_inline proc(f: ^Stb_Font, cp: rune) -> u32 {
	if f == nil {
		return 0
	}
	g := stbtt.FindGlyphIndex(&f.info, cp)
	if g < 0 {
		return 0
	}
	return u32(g)
}

Stb_ScaleForPixelHeight :: #force_inline proc(f: ^Stb_Font, px: f32) -> f32 {
	return stbtt.ScaleForPixelHeight(&f.info, px)
}

Stb_GetGlyphHMetrics :: proc(f: ^Stb_Font, glyph: u32) -> (advance: f32, lsb: f32) {
	aw, sb: c.int
	stbtt.GetGlyphHMetrics(&f.info, c.int(glyph), &aw, &sb)
	return f32(aw), f32(sb)
}

Stb_GetFontVMetrics :: proc(f: ^Stb_Font) -> (ascent, descent, line_gap: c.int) {
	stbtt.GetFontVMetrics(&f.info, &ascent, &descent, &line_gap)
	return
}

Stb_GetGlyphKernAdvance :: #force_inline proc(f: ^Stb_Font, g1, g2: u32) -> f32 {
	return f32(stbtt.GetGlyphKernAdvance(&f.info, c.int(g1), c.int(g2)))
}

Stb_MakeGlyphBitmap :: proc(f: ^Stb_Font, out: []u8, w, h, stride: int, scale: f32, glyph: u32) {
	stbtt.MakeGlyphBitmap(&f.info, raw_data(out), c.int(w), c.int(h), c.int(stride), scale, scale, c.int(glyph))
}

Stb_GetGlyphBitmapBox :: proc(f: ^Stb_Font, glyph: u32, scale: f32) -> (x0, y0, x1, y1: int) {
	a, b, cc, d: c.int
	stbtt.GetGlyphBitmapBox(&f.info, c.int(glyph), scale, scale, &a, &b, &cc, &d)
	return int(a), int(b), int(cc), int(d)
}

// ensure_stb_font loads and parses a lazily registered .Stb font on first use.
// Allocates exclusively from f.stb_allocator (captured from fs.allocator at
// registration) so triggering a lazy load inside a frame never touches
// context.allocator (mem.panic_allocator).
ensure_stb_font :: proc(f: ^Font) -> bool {
	if f == nil || f.kind != .Stb {
		return false
	}
	if f.info != nil {
		return true
	}
	if f.stb_failed || f.path == "" {
		return false
	}
	alloc := f.stb_allocator
	if alloc.procedure == nil {
		alloc = context.allocator
	}
	data, err := os.read_entire_file(f.path, alloc)
	if err != nil || len(data) < 12 {
		if data != nil {
			delete(data, alloc)
		}
		f.stb_failed = true
		return false
	}
	offset := stbtt.GetFontOffsetForIndex(raw_data(data), 0)
	if offset < 0 {
		delete(data, alloc)
		f.stb_failed = true
		return false
	}
	info := new(Stb_Font, alloc)
	if !stbtt.InitFont(&info.info, raw_data(data), offset) {
		free(info, alloc)
		delete(data, alloc)
		f.stb_failed = true
		return false
	}
	ascent, descent, gap := Stb_GetFontVMetrics(info)
	em := f32(ascent - descent)
	if em <= 0 {
		em = 1
	}
	f.data = data
	f.info = info
	f.ascent = f32(ascent) / em
	f.descent = f32(-descent) / em
	f.line_gap = f32(gap) / em
	return true
}

// load_system_font registers a .ttf/.ttc from disk. When a native text backend
// (DirectWrite / CoreText) is active, it only stats the file and defers the
// full file read + stb_truetype init until stb shaping/metrics actually touches
// this face. Failure is non-fatal: the caller keeps the rest of the fallback chain.
load_system_font :: proc(fs: ^Font_System, path: string, name: string) -> u16 {
	if fs.font_count >= MAX_FONTS {
		return fs.fallback_id
	}
	alloc := font_system_allocator(fs)
	if fs.backend_kind != .Stb {
		fi, stat_err := os.stat(path, context.temp_allocator)
		if stat_err != nil {
			return fs.fallback_id
		}
		defer os.file_info_delete(fi, context.temp_allocator)
		if fi.type != .Regular || fi.size < 12 {
			return fs.fallback_id
		}
		id := fs.font_count
		stored_name := strings.clone(name, alloc)
		stored_path := strings.clone(path, alloc)
		fs.fonts[id] = Font {
			name          = stored_name,
			path          = stored_path,
			kind          = .Stb,
			face_key      = {family = stored_name},
			stb_allocator = alloc,
			ascent        = 0.8,
			descent       = 0.2,
			line_gap      = 0.0,
		}
		fs.font_count += 1
		return u16(id)
	}
	data, err := os.read_entire_file(path, alloc)
	if err != nil || len(data) < 12 {
		if data != nil {
			delete(data, alloc)
		}
		return fs.fallback_id
	}
	offset := stbtt.GetFontOffsetForIndex(raw_data(data), 0)
	if offset < 0 {
		delete(data, alloc)
		return fs.fallback_id
	}
	info := new(Stb_Font, alloc)
	if !stbtt.InitFont(&info.info, raw_data(data), offset) {
		free(info, alloc)
		delete(data, alloc)
		return fs.fallback_id
	}
	ascent, descent, gap := Stb_GetFontVMetrics(info)
	em := f32(ascent - descent)
	if em <= 0 {
		em = 1
	}
	id := fs.font_count
	stored_name := strings.clone(name, alloc)
	fs.fonts[id] = Font {
		name          = stored_name,
		kind          = .Stb,
		face_key      = {family = stored_name},
		data          = data,
		info          = info,
		stb_allocator = alloc,
		ascent        = f32(ascent) / em,
		descent       = f32(-descent) / em,
		line_gap      = f32(gap) / em,
	}
	fs.font_count += 1
	return u16(id)
}
