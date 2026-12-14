package odui_shape

import "core:mem"
import "core:mem/virtual"
import "core:strings"

// §2.3 / §5.1: shaping cache layer. A Shaped_Run is a single line and is
// independent of wrap width; wrap width only affects the per-frame Shaped_Text
// view built in Pass 3.

MAX_FONTS :: 64
FONT_NAME_CAP :: 64

Text_Direction :: enum u8 { LTR, RTL }

Shaped_Glyph :: struct {
	font_id: u16,
	glyph:   u32,
	cluster: u32, // byte offset in the source text (1:1 in phase 1)
	x, y:    f32, // relative to the text origin
	advance: f32,
	// ink box relative to the pen: x_off/y_off (y measured from the baseline,
	// usually negative) and ink_w/ink_h. The atlas bitmap is exactly the ink
	// box, so the draw rect must be [pen+x_off, pen+y_off] of size ink_w x
	// ink_h for 1:1 sampling; advance only advances the pen (§4.1).
	x_off:  f32,
	y_off:  f32,
	ink_w:  f32,
	ink_h:  f32,
	// Color glyphs (COLR/CPAL emoji) shape as one glyph per layer: the same
	// font id, the layer's glyph index, its straight linear palette color in
	// `color`, and zero advance except for `advance` on the layer that carries
	// the cluster's width. Everything else takes the box's text color.
	color:     [4]f32,
	colored:   bool,
	// §19: the atlas entry holds ClearType's three subpixel columns, so the emit
	// pass marks the primitive (flags bit 6) and the shader blends per channel.
	clear_type: bool,
	// Atlas residency cache (filled by prepare_glyphs, read by emit): avoids
	// one backend map lookup per glyph per frame. Re-written whenever prepare
	// re-rasterizes, so eviction/repack never serves stale UVs.
	uv:       [4]f32,
	slice:    u8,
	uv_valid: bool,
}

// Cluster_Span groups the glyphs that came from one source cluster. A ligature
// is one glyph spanning several bytes; combining marks can be several glyphs
// sharing one byte range. `rune_count` is the number of source code points.
Cluster_Span :: struct {
	first_glyph: u32,
	glyph_count: u32,
	byte_start:  u32,
	byte_end:    u32,
	rune_count:  u8,
}

Shaped_Run :: struct {
	glyphs:      []Shaped_Glyph,
	clusters:    []Cluster_Span, // source-ordered, one entry per cluster
	break_opps:  []u32, // glyph indices where a line may start
	hard_breaks: []u32, // glyph indices where a line MUST start (one entry per
	                    // '\n'; duplicate entries encode empty lines)
	width:       f32,   // single-line total width (physical px)
	ascent:      f32,
	line_height: f32,
	cap_height:  f32,   // physical px; 0 when unavailable (e.g. stb/synthetic)
	x_height:    f32,   // physical px; 0 when unavailable
	direction:   Text_Direction,
	// bookkeeping for cache eviction
	last_used_frame: u64,
	cache_stamp:     u64, // insertion stamp: identifies this run in the eviction ring
}

Line_Span :: struct { first_glyph, glyph_count: u32, width: f32 }

Shaped_Text :: struct {
	run:           ^Shaped_Run,
	lines:         []Line_Span,
	width:         f32,
	height:        f32,
	line_count:    u16,
	break_penalty: f32,
}

Shape_Cache_Key :: struct {
	font_id:         u16, // resolved face handle (also the atlas key)
	size_quarter_px: u16, // physical font size in 1/4 px
	dpi_hundredths:  u16, // dpi_scale * 100
	style_flags:     u16, // Font_Features bits
	letter_spacing_64ths: i32, // physical px * 64; 0 is the default
	backend:         Text_Backend_Kind,
	face_fnv64:      u64, // family + options; distinguishes weight/optical runs
	font_weight:     u16,
	font_optical:    u16,
	text_len:        u32,
	text_fnv64:      u64,
}

// Font_Kind selects how advances are produced. Synthetic fonts make headless
// tests deterministic on machines without the system fonts installed.
Font_Kind :: enum u8 {
	Stb,       // real TrueType via stb_truetype
	Synthetic, // deterministic metrics: latin 0.5em, CJK 1.0em
	Native,    // a CoreText/DirectWrite face; glyph ids belong to that face
}

Font :: struct {
	name:          string,
	path:          string,        // source .ttf/.ttc path for lazy stb load
	kind:          Font_Kind,
	face_key:      Face_Key,      // resolved native face; family shares `name` for native
	data:          []byte,
	info:          ^Stb_Font,     // nil for synthetic/native, or until lazily loaded for .Stb
	stb_allocator: mem.Allocator, // allocator owning name/path/data/info (never frame panic_allocator)
	stb_failed:    bool,          // true if a lazy stb load failed; avoids repeated disk reads
	native_descriptor: rawptr,    // owned CTFontDescriptorRef/IDWriteFontFace* on native faces
	native_size_quarter: u16,     // native run faces are size-specific
	ascent:        f32,           // em fraction
	descent:       f32,
	line_gap:      f32,
}

Font_System :: struct {
	fonts:        [MAX_FONTS]Font,
	font_count:   int,
	allocator:    mem.Allocator,
	cache:        map[Shape_Cache_Key]^Shaped_Run,
	arena:        virtual.Arena, // owns Shaped_Run glyph arrays (frame-external)
	misses:       u64,
	hits:         u64,
	frame:        u64,
	fallback_id:  u16,
	// Process-level backend recorded from ODUI_TEXT_BACKEND at init. S1 only
	// records it; S2/S4 switch the actual shape/metrics/raster path.
	backend_kind: Text_Backend_Kind,
	// Cache size bounds: inserts evict the oldest ring slot once len(cache) is
	// at the cap (O(1) amortized, see cache_insert_with_lru). Set to 0 to
	// disable. Default ~8k entries ≈ 50MB.
	max_cache_entries: int,
	cache_order:       []Shape_Cache_Key, // FIFO ring of insertion order (lazy)
	cache_order_stamp: []u64,
	cache_head:        int,
	cache_count:       int,
	cache_stamp:       u64,
	ascii_cache:       rawptr,
}

font_system_allocator :: proc(fs: ^Font_System) -> mem.Allocator {
	if fs != nil && fs.allocator.procedure != nil {
		return fs.allocator
	}
	return context.allocator
}

// Font_Source is one entry of the §5.1 fallback chain: a system font file and
// the name the UI reports for it.
Font_Source :: struct {
	path: string,
	name: string,
}

// system_font_sources is the per-OS fallback chain in preference order (§5.1,
// D10). Missing files are skipped by font_system_init; the synthetic face is
// the last resort. Later faces only fill codepoints earlier faces lack.
@(private = "file")
windows_font_sources := [5]Font_Source{
	{path = "C:/Windows/Fonts/msyh.ttc", name = "Microsoft YaHei UI"},
	{path = "C:/Windows/Fonts/segoeui.ttf", name = "Segoe UI"},
	{path = "C:/Windows/Fonts/Nirmala.ttf", name = "Nirmala UI"},
	{path = "C:/Windows/Fonts/seguisym.ttf", name = "Segoe UI Symbol"},
	{path = "C:/Windows/Fonts/simsun.ttc", name = "SimSun"},
}

@(private = "file")
mac_font_sources := [6]Font_Source{
	{path = "/System/Library/Fonts/PingFang.ttc", name = "PingFang SC"},
	{path = "/System/Library/Fonts/Hiragino Sans GB.ttc", name = "Hiragino Sans GB"},
	{path = "/System/Library/Fonts/GeezaPro.ttc", name = "Geeza Pro"},
	{path = "/System/Library/Fonts/Supplemental/Devanagari Sangam MN.ttc", name = "Devanagari Sangam MN"},
	{path = "/System/Library/Fonts/Supplemental/Arial Unicode.ttf", name = "Arial Unicode MS"},
	// Latin-1 accents (ç/é/ä/û) are not in the two CJK faces. Keep this last:
	// it only takes glyphs the CJK faces lack, so existing Latin/CJK text and
	// its font ids stay unchanged.
	{path = "/System/Library/Fonts/Helvetica.ttc", name = "Helvetica"},
}

system_font_sources :: proc() -> []Font_Source {
	when ODIN_OS == .Windows {
		return windows_font_sources[:]
	} else when ODIN_OS == .Darwin {
		return mac_font_sources[:]
	} else {
		return nil
	}
}

font_system_init :: proc(fs: ^Font_System, allocator: mem.Allocator) -> bool {
	return font_system_init_sources(fs, system_font_sources(), allocator)
}

// font_system_init_sources is the explicit-chain entry point: tests and the
// golden tool load pinned fonts instead of whatever the host has installed.
// Missing files are skipped; with none loaded, a synthetic face keeps headless
// shaping deterministic.
font_system_init_sources :: proc(fs: ^Font_System, sources: []Font_Source, allocator: mem.Allocator) -> bool {
	kind := text_backend_from_env()
	if kind != .Stb && !native_backend_available(kind) {
		kind = .Stb
	}
	fs.backend_kind = kind
	fs.allocator = allocator
	fs.cache = make(map[Shape_Cache_Key]^Shaped_Run, allocator)
	// Limit shape cache to ~8000 entries (~50MB per typical workload).
	// LRU eviction kicks in when exceeded. Can be overridden per-app.
	fs.max_cache_entries = 8000
	err := virtual.arena_init_growing(&fs.arena, 1 * mem.Megabyte)
	if err != nil {
		return false
	}
	when !#config(ODUI_ARENA_BLOCK_USED, false) {
		fs.arena.flags += {.Single_Thread}
	}
	for src in sources {
		load_system_font(fs, src.path, src.name)
	}
	if fs.font_count == 0 {
		add_synthetic_font(fs, "Synthetic Fallback")
	}
	fs.fallback_id = u16(fs.font_count - 1)
	return true
}

font_system_destroy :: proc(fs: ^Font_System) {
	fs_alloc := font_system_allocator(fs)
	for i in 0 ..< fs.font_count {
		alloc := fs.fonts[i].stb_allocator
		if alloc.procedure == nil {
			alloc = fs_alloc
		}
		if fs.fonts[i].data != nil {
			delete(fs.fonts[i].data, alloc)
		}
		if fs.fonts[i].info != nil {
			free(fs.fonts[i].info, alloc)
		}
		native_font_release(&fs.fonts[i])
		// Native fallback faces are discovered during a frame, so their names
		// live in fs.arena rather than on the heap (AGENTS.md §2.1).
		if fs.fonts[i].kind != .Native {
			if fs.fonts[i].name != "" {
				delete(fs.fonts[i].name, alloc)
			}
			if fs.fonts[i].path != "" {
				delete(fs.fonts[i].path, alloc)
			}
		}
	}
	for _, run in fs.cache {
		shaped_run_free(fs, run)
	}
	delete(fs.cache)
	if fs.cache_order != nil {
		delete(fs.cache_order, fs_alloc)
	}
	if fs.cache_order_stamp != nil {
		delete(fs.cache_order_stamp, fs_alloc)
	}
	native_ascii_destroy(fs)
	virtual.arena_destroy(&fs.arena)
	fs^ = {}
}

// add_synthetic_font registers a deterministic metrics-only font.
add_synthetic_font :: proc(fs: ^Font_System, name: string) -> u16 {
	if fs.font_count >= MAX_FONTS {
		return fs.fallback_id
	}
	id := fs.font_count
	alloc := font_system_allocator(fs)
	stored_name := strings.clone(name, alloc)
	fs.fonts[id] = Font {
		name          = stored_name,
		kind          = .Synthetic,
		face_key      = {family = stored_name},
		stb_allocator = alloc,
		ascent        = 0.8,
		descent       = 0.2,
		line_gap      = 0.0,
	}
	fs.font_count += 1
	return u16(id)
}

// font_size_quarter quantizes a physical font size to 1/4 px (§5.1 key).
font_size_quarter :: #force_inline proc(size_px: f32) -> u16 {
	return u16(max(1, int(size_px * 4 + 0.5)))
}

// font_id_for picks the first stb/synthetic font that covers `cp`. Native
// records are excluded so a failed native line can never mix backend glyph ids.
font_id_for :: proc(fs: ^Font_System, cp: rune) -> u16 {
	for i in 0 ..< fs.font_count {
		f := &fs.fonts[i]
		if (f.kind == .Stb || f.kind == .Synthetic) && font_covers(f, cp) {
			return u16(i)
		}
	}
	return fs.fallback_id
}

font_covers :: proc(f: ^Font, cp: rune) -> bool {
	if f.kind == .Synthetic {
		return true
	}
	if f.kind == .Native {
		return native_font_covers(f, cp)
	}
	if !ensure_stb_font(f) {
		return false
	}
	return Stb_FindGlyphIndex(f.info, cp) != 0
}

// face_key_for_font returns a native-resolvable key for an existing face.
// stb fonts carry their display name; native faces carry the exact key.
face_key_for_font :: proc(fs: ^Font_System, font_id: u16) -> Face_Key {
	if int(font_id) >= fs.font_count {
		return {}
	}
	return fs.fonts[font_id].face_key
}

// font_id_for_face finds the registered face with this exact key, or 0.
font_id_for_face :: proc(fs: ^Font_System, key: Face_Key) -> u16 {
	for i in 0 ..< fs.font_count {
		k := fs.fonts[i].face_key
		if k.family == key.family && k.weight == key.weight && k.optical == key.optical && k.italic == key.italic && k.language == key.language {
			return u16(i)
		}
	}
	return 0
}

// resolve_font_id is the stb/synthetic-friendly lookup: an exact Face_Key
// match first, then the font's display name. Weight/optical defaults must not
// turn an explicit synthetic/test face into the first system font.
resolve_font_id :: proc(fs: ^Font_System, key: Face_Key) -> u16 {
	for i in 0 ..< fs.font_count {
		k := fs.fonts[i].face_key
		if k.family == key.family && k.weight == key.weight && k.optical == key.optical && k.italic == key.italic && k.language == key.language {
			return u16(i)
		}
	}
	if key.family != "" {
		for i in 0 ..< fs.font_count {
			if fs.fonts[i].name == key.family {
				return u16(i)
			}
		}
	}
	return 0
}

