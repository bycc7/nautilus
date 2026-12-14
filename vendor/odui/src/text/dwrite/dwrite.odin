#+build windows
package dwrite

// §19 (M14) / Windows native text: a hand-declared DirectWrite FFI, following
// this repo's rule of no third-party bindings (like src/platform/win32).
//
// Scope of this file: rasterize ONE glyph to 8-bit grayscale coverage with
// DirectWrite's own rasterizer (grid fitting / ClearType-aware contrast, as
// Direct2D draws text), plus the system's rendering parameters (gamma, enhanced
// contrast, ClearType level, pixel geometry). Shaping and layout stay in
// odui:text/shape; the renderer wires this in a later step.
//
// Vtable indices were verified against the Windows SDK 10.0.26100
// um/dwrite.h: IDWriteFactory has 21 methods after IUnknown, in the order
// GetSystemFontCollection … CreateGlyphRunAnalysis, so CreateFontFileReference
// is 7, CreateFontFace 9, CreateRenderingParams 10 and CreateGlyphRunAnalysis
// 23 (absolute, QueryInterface being 0).
//
// Threading: call from the UI thread only (the factory and the analyses are
// created and dropped there, matching the frame's glyph baking).

import "core:mem"
import "core:sync"
import "core:time"
import win "core:sys/windows"

foreign import dwrite_lib "system:DWrite.lib"

foreign dwrite_lib {
	DWriteCreateFactory :: proc(factory_type: u32, iid: ^win.GUID, factory: ^rawptr) -> win.HRESULT ---
}

// DWRITE_FACTORY_TYPE
FACTORY_SHARED :: u32(0)

// Absolute vtable indices (IUnknown: 0 QueryInterface, 1 AddRef, 2 Release).
FACTORY_GET_SYSTEM_FONT_COLLECTION :: 3
FACTORY_CREATE_FONT_FILE_REFERENCE :: 7
FACTORY_CREATE_FONT_FACE :: 9
FACTORY_CREATE_RENDERING_PARAMS :: 10
FACTORY_CREATE_GLYPH_RUN_ANALYSIS :: 23
FACTORY2_CREATE_GLYPH_RUN_ANALYSIS :: 30
FACTORY3_CREATE_GLYPH_RUN_ANALYSIS :: 31
PARAMS_GET_GAMMA :: 3
PARAMS_GET_ENHANCED_CONTRAST :: 4
PARAMS_GET_CLEAR_TYPE_LEVEL :: 5
PARAMS_GET_PIXEL_GEOMETRY :: 6
PARAMS_GET_RENDERING_MODE :: 7
PARAMS1_GET_GRAYSCALE_ENHANCED_CONTRAST :: 8
FACE_GET_TYPE :: 3
FACE_GET_FILES :: 4
FACE_GET_INDEX :: 5
FACE_GET_SIMULATIONS :: 6
FACE_GET_GLYPH_COUNT :: 9
FACE_GET_GLYPH_INDICES :: 11
FACE_GET_DESIGN_GLYPH_METRICS :: 10
FACE2_GET_RECOMMENDED_RENDERING_MODE :: 34
FACE3_GET_RECOMMENDED_RENDERING_MODE :: 44
// IDWriteFontCollection: 3 GetFontFamilyCount, 4 GetFontFamily,
// 5 FindFamilyName, 6 GetFontFromFontFace.
COLLECTION_GET_FONT_FAMILY :: 4
COLLECTION_FIND_FAMILY_NAME :: 5
// IDWriteFontFamily inherits IDWriteFontList (3 GetFontCollection,
// 4 GetFontCount, 5 GetFont), then GetFamilyNames 6, GetFirstMatchingFont 7.
FAMILY_GET_FIRST_MATCHING_FONT :: 7
// IDWriteFont: 3 GetFontFamily, 4 GetWeight, 5 GetStretch, 6 GetStyle,
// 7 IsSymbolFont, 8 GetFaceNames, 9 GetInformationalStrings,
// 10 GetSimulations, 11 GetMetrics, 12 HasCharacter, 13 CreateFontFace.
FONT_GET_WEIGHT :: 4
FONT_GET_STYLE :: 6
FONT_CREATE_FONT_FACE :: 13
ANALYSIS_GET_ALPHA_BOUNDS :: 3
ANALYSIS_CREATE_ALPHA_TEXTURE :: 4

// DWRITE_FONT_STRETCH / DWRITE_FONT_STYLE
FONT_STRETCH_NORMAL :: u32(5)
FONT_STYLE_NORMAL :: u32(0)
FONT_STYLE_ITALIC :: u32(2)
// DWRITE_FONT_WEIGHT_SEMI_BOLD: at and above this the UI asks for a bold face.
FONT_WEIGHT_SEMI_BOLD :: u32(600)

// DWRITE_FONT_FACE_TYPE / DWRITE_FONT_SIMULATIONS
FONT_FACE_TRUETYPE :: u32(1)
FONT_FACE_OPENTYPE_COLLECTION :: u32(2)
FONT_SIMULATIONS_NONE :: u32(0)
FONT_SIMULATIONS_BOLD :: u32(1)
FONT_SIMULATIONS_OBLIQUE :: u32(2)

// DWRITE_RENDERING_MODE / DWRITE_RENDERING_MODE1
RENDERING_MODE_ALIASED :: u32(1)
RENDERING_MODE_GDI_CLASSIC :: u32(2)
RENDERING_MODE_GDI_NATURAL :: u32(3)
RENDERING_MODE_NATURAL :: u32(4)
RENDERING_MODE_NATURAL_SYMMETRIC :: u32(5)
RENDERING_MODE_OUTLINE :: u32(6)
RENDERING_MODE_NATURAL_SYMMETRIC_DOWNSAMPLED :: u32(7)
// DWRITE_MEASURING_MODE
MEASURING_MODE_NATURAL :: u32(0)
// DWRITE_GRID_FIT_MODE / DWRITE_TEXT_ANTIALIAS_MODE / DWRITE_OUTLINE_THRESHOLD
GRID_FIT_MODE_DEFAULT :: u32(0)
ANTIALIAS_MODE_CLEARTYPE :: u32(0)
ANTIALIAS_MODE_GRAYSCALE :: u32(1)
OUTLINE_THRESHOLD_ANTIALIASED :: u32(0)
// DWRITE_TEXTURE_TYPE (what CreateAlphaTexture writes)
TEXTURE_ALIASED_1X1 :: u32(0)
TEXTURE_CLEARTYPE_3X1 :: u32(1)
// DWRITE_PIXEL_GEOMETRY
PIXEL_GEOMETRY_FLAT :: u32(0)
PIXEL_GEOMETRY_RGB :: u32(1)
PIXEL_GEOMETRY_BGR :: u32(2)

@(private)
g_guid_factory := win.GUID{0xb859ee5a, 0xd838, 0x4b5b, {0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48}}
@(private)
g_guid_factory2 := win.GUID{0x0439fc60, 0xca44, 0x4994, {0x8d, 0xee, 0x3a, 0x9a, 0xf7, 0xb7, 0x32, 0xec}}
@(private)
g_guid_factory3 := win.GUID{0x9a1b41c3, 0xd3bb, 0x466a, {0x87, 0xfc, 0xfe, 0x67, 0x55, 0x6a, 0x3b, 0x65}}
@(private)
g_guid_font_face2 := win.GUID{0xd8b768ff, 0x64bc, 0x4e66, {0x98, 0x2b, 0xec, 0x8e, 0x87, 0xf6, 0x93, 0xf7}}
@(private)
g_guid_font_face3 := win.GUID{0xd37d7598, 0x09be, 0x4222, {0xa2, 0x36, 0x20, 0x81, 0x34, 0x1c, 0xc1, 0xf2}}
@(private)
g_guid_params1 := win.GUID{0x94413cf4, 0xa6fc, 0x4248, {0x8b, 0x50, 0x66, 0x74, 0x34, 0x8f, 0xca, 0xd3}}

// Glyph_Run mirrors DWRITE_GLYPH_RUN; only the fields DirectWrite reads for a
// one-glyph analysis are filled (advances/offsets may be nil).
Glyph_Run :: struct {
	font_face:   rawptr,
	font_em_size: f32,
	glyph_count: u32,
	glyph_indices: [^]u16,
	glyph_advances: [^]f32,
	glyph_offsets: [^]Glyph_Offset,
	is_sideways: i32,
	bidi_level:  u32,
}

Glyph_Offset :: struct {
	advance_offset:  f32,
	ascender_offset: f32,
}

Rect :: struct {
	left, top, right, bottom: i32,
}

Params :: struct {
	gamma:         f32, // system text gamma (1.8 on a default Windows 10/11)
	contrast:      f32, // enhanced contrast (ClearType)
	gray_contrast: f32, // grayscale enhanced contrast (IDWriteRenderingParams1)
	clear_level:   f32, // ClearType level (0 = grayscale)
	geometry:      u32, // DWRITE_PIXEL_GEOMETRY
}

Face :: struct {
	ptr:      rawptr, // IDWriteFontFace
	size_px:  f32,    // em size in physical px
	file:     rawptr, // IDWriteFontFile (kept alive with the face; nil for a
	                  // face from the system collection)
	upem:     u16,    // design units per em, from IDWriteFontFace::GetMetrics
	// §4.3: the system's ClearType strip order (DWRITE_PIXEL_GEOMETRY). Faces
	// are created after params() is cached, so one read covers every raster.
	bgr_panel: bool,
}

// Font_Metrics mirrors DWRITE_FONT_METRICS (12 u16/i16 fields, 24 bytes).
Font_Metrics :: struct {
	design_units_per_em: u16,
	ascent:              u16,
	descent:             u16,
	line_gap:            i16,
	cap_height:          u16,
	x_height:            u16,
	underline_position:  i16,
	underline_thickness: u16,
	strikethrough_position: i16,
	strikethrough_thickness: u16,
}

@(private)
g_factory: rawptr
@(private)
g_factory2: rawptr // IDWriteFactory2 (Windows 8.1+)
@(private)
g_factory3: rawptr // IDWriteFactory3 (Windows 10+)
@(private)
g_collection: rawptr // IDWriteFontCollection, created once from g_factory
@(private)
g_params: rawptr
@(private)
g_params_read: bool
@(private)
g_rain: Params

// com_method returns the function pointer at `index` of a COM object's vtable.
@(private)
com_method :: #force_inline proc(this: rawptr, index: int) -> rawptr {
	object := (^rawptr)(this)^ // first field: the vtable pointer
	return ([^]rawptr)(object)[index]
}

@(private)
hr_ok :: #force_inline proc(hr: win.HRESULT) -> bool {
	return i32(hr) >= 0
}

@(private)
com_query_interface :: proc(this: rawptr, iid: ^win.GUID) -> rawptr {
	if this == nil || iid == nil {
		return nil
	}
	qi := transmute(proc "system" (rawptr, ^win.GUID, ^rawptr) -> win.HRESULT)com_method(this, 0)
	out: rawptr
	if !hr_ok(qi(this, iid, &out)) {
		return nil
	}
	return out
}

com_release :: proc(this: rawptr) {
	if this == nil {
		return
	}
	fn := transmute(proc "system" (rawptr) -> u32)com_method(this, 2)
	_ = fn(this)
}

// init creates the shared factory once. Safe to call every frame.
init :: proc() -> bool {
	if g_factory != nil {
		return true
	}
	hr := DWriteCreateFactory(FACTORY_SHARED, &g_guid_factory, &g_factory)
	if !hr_ok(hr) || g_factory == nil {
		g_factory = nil
		return false
	}
	g_factory2 = com_query_interface(g_factory, &g_guid_factory2)
	g_factory3 = com_query_interface(g_factory, &g_guid_factory3)
	_ = params()
	return true
}

shutdown :: proc() {
	sync.mutex_lock(&g_named_mu)
	defer sync.mutex_unlock(&g_named_mu)
	for i in 0 ..< g_named_count {
		if g_named[i].loaded {
			face_destroy(&g_named[i].face)
		}
		g_named[i] = {}
	}
	g_named_count = 0
	if g_text_analyzer != nil {
		com_release(g_text_analyzer)
		g_text_analyzer = nil
	}
	if g_collection != nil {
		com_release(g_collection)
		g_collection = nil
	}
	if g_params != nil {
		com_release(g_params)
		g_params = nil
		g_params_read = false
	}
	// §19: the shared factory (and its cached rendering params) live for the
	// process. Releasing them here and re-creating them made the second init in a
	// process occasionally fail to produce rendering params, so a test that
	// rasterized twice saw zeros; the factory is a process-wide singleton in
	// DirectWrite's own model, so keeping it is also what the API intends.
	// Faces are still released above, which is where the per-face memory lives.
}

// debug_params exposes the system's rendering parameters for diagnostics
// (parity tools); production code keeps using the cached `params`.
debug_params :: proc() -> Params {
	return params()
}

// params reads the system's text rendering parameters once (gamma, enhanced
// contrast, ClearType level, pixel geometry).
params :: proc() -> Params {
	if g_params_read {
		return g_rain
	}
	if g_factory == nil {
		return g_rain
	}
	// §19: right after the factory is created DirectWrite's rendering params can
	// still be unavailable (the adapter state settles asynchronously); a read at
	// that instant comes back all zeros and, worse, an analysis built then reports
	// an empty alpha box. Retry briefly, and never cache a failed read so a later
	// frame still gets ClearType.
	for attempt in 0 ..< 4 {
		if read_params() {
			g_params_read = true
			return g_rain
		}
		if attempt < 3 {
			time.sleep(1 * time.Millisecond)
		}
	}
	return g_rain
}

read_params :: proc() -> bool {
	if g_params != nil {
		com_release(g_params)
		g_params = nil
	}
	fn := transmute(proc "system" (rawptr, ^rawptr) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_RENDERING_PARAMS)
	if !hr_ok(fn(g_factory, &g_params)) || g_params == nil {
		g_params = nil
		return false
	}
	get_f := transmute(proc "system" (rawptr) -> f32)com_method(g_params, PARAMS_GET_GAMMA)
	get_c := transmute(proc "system" (rawptr) -> f32)com_method(g_params, PARAMS_GET_ENHANCED_CONTRAST)
	get_l := transmute(proc "system" (rawptr) -> f32)com_method(g_params, PARAMS_GET_CLEAR_TYPE_LEVEL)
	get_g := transmute(proc "system" (rawptr) -> u32)com_method(g_params, PARAMS_GET_PIXEL_GEOMETRY)
	contrast := get_c(g_params)
	gray_contrast := contrast
	if p1 := com_query_interface(g_params, &g_guid_params1); p1 != nil {
		get_gc := transmute(proc "system" (rawptr) -> f32)com_method(p1, PARAMS1_GET_GRAYSCALE_ENHANCED_CONTRAST)
		gray_contrast = get_gc(p1)
		com_release(p1)
	}
	g_rain = Params{
		gamma         = get_f(g_params),
		contrast      = contrast,
		gray_contrast = gray_contrast,
		clear_level   = get_l(g_params),
		geometry      = get_g(g_params),
	}
	// A readable config always has a positive gamma.
	return g_rain.gamma > 0
}

// face_from_file opens a .ttf/.ttc at `path` (UTF-8) as a DirectWrite face.
// `size_px` is the em size the face rasterizes at.
face_from_file :: proc(path: string, size_px: f32, simulations: u32 = FONT_SIMULATIONS_NONE) -> (Face, bool) {
	if !init() || path == "" || size_px <= 0 {
		return {}, false
	}
	wpath := win.utf8_to_utf16(path, context.temp_allocator)
	if len(wpath) == 0 {
		return {}, false
	}
	file: rawptr
	cf := transmute(proc "system" (rawptr, ^u16, ^win.FILETIME, ^rawptr) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_FONT_FILE_REFERENCE)
	if !hr_ok(cf(g_factory, raw_data(wpath), nil, &file)) || file == nil {
		return {}, false
	}
	// A .ttc holds several faces; the caller's size does not decide the index.
	face_type := FONT_FACE_TRUETYPE
	if len(path) >= 4 && (path[len(path) - 4:] == ".ttc" || path[len(path) - 4:] == ".TTC") {
		face_type = FONT_FACE_OPENTYPE_COLLECTION
	}
	ff := transmute(proc "system" (rawptr, u32, u32, ^rawptr, u32, u32, ^rawptr) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_FONT_FACE)
	face: rawptr
	files := [1]rawptr{file}
	if !hr_ok(ff(g_factory, face_type, 1, &files[0], 0, simulations, &face)) || face == nil {
		com_release(file)
		return {}, false
	}
	upem: u16 = 2048
	m := Font_Metrics{}
	gm := transmute(proc "system" (rawptr, ^Font_Metrics))com_method(face, 8) // GetMetrics
	gm(face, &m)
	if m.design_units_per_em > 0 {
		upem = m.design_units_per_em
	}
	p := params()
	return Face{
		ptr = face, size_px = size_px, file = file, upem = upem,
		bgr_panel = p.geometry == PIXEL_GEOMETRY_BGR,
	}, true
}

face_destroy :: proc(f: ^Face) {
	if f == nil {
		return
	}
	if f.ptr != nil {
		com_release(f.ptr)
	}
	if f.file != nil {
		com_release(f.file)
	}
	f^ = {}
}

// simulations reports a face's algorithmic style flags (0 for a real face), so
// callers and tests can tell a native bold face from a synthesized one.
simulations :: proc(f: ^Face) -> u32 {
	if f == nil || f.ptr == nil {
		return 0
	}
	get := transmute(proc "system" (rawptr) -> u32)com_method(f.ptr, FACE_GET_SIMULATIONS)
	return get(f.ptr)
}

// glyph_index maps a Unicode code point to the font's glyph index (zero when
// the face has no glyph for it).
glyph_index :: proc(f: ^Face, codepoint: u32) -> u16 {
	if f == nil || f.ptr == nil {
		return 0
	}
	// GetGlyphIndices takes UINT32 code points and writes UINT16 glyph indices.
	cp := [1]u32{clamp(codepoint, 0, 0x10FFFF)}
	out: [1]u16
	gi := transmute(proc "system" (rawptr, ^u32, u32, ^u16) -> win.HRESULT)com_method(f.ptr, FACE_GET_GLYPH_INDICES)
	hr := gi(f.ptr, &cp[0], 1, &out[0])
	if !hr_ok(hr) {
		return 0
	}
	if out[0] == 0 {
	}
	return out[0]
}

// color_layer is one layer of a color glyph: the layer's glyph index and the
// straight (non-premultiplied) sRGB color the font's palette assigns it, with
// DWRITE_NO_PALETTE_INDEX meaning "use the foreground color".
Color_Layer :: struct {
	glyph:         u16,
	color:         [4]f32,
	foreground:    bool,
	baseline_dx:   f32,
	baseline_dy:   f32,
}

// FACTORY2_TRANSLATE_COLOR_GLYPH_RUN is IDWriteFactory2's vtable slot
// (IUnknown 0..2 + IDWriteFactory 3..27 + GetSystemFontFallback 27? see
// dwrite_2.h: the only method declared before TranslateColorGlyphRun on
// IDWriteFactory2 itself is GetSystemFontFallback (3 in its own interface, 26
// absolute), so TranslateColorGlyphRun is 28 absolute — the index mygo's Go
// binding uses as factory2TranslateColorGlyphRun.
FACTORY2_TRANSLATE_COLOR_GLYPH_RUN :: 28
COLOR_RUNS_MOVE_NEXT :: 3
COLOR_RUNS_GET_CURRENT :: 4
DWRITE_NO_PALETTE_INDEX :: 0xFFFF

@(private)
Color_Glyph_Run :: struct {
	run:              Glyph_Run,
	description:      rawptr,
	baseline_origin_x: f32,
	baseline_origin_y: f32,
	run_color:        [4]f32,
	palette_index:    u16,
}

// color_layers returns the ordered back-to-front layers of a color glyph (a
// COLR/CPAL emoji), or false when the face has no color information for it.
// Colors are straight sRGB in 0..1; `foreground` marks the layer that takes the
// current text color (DWRITE_NO_PALETTE_INDEX).
color_layers :: proc(f: ^Face, glyph: u16, out: []Color_Layer, size_px: f32 = 0) -> (n: int, ok: bool) {
	if f == nil || f.ptr == nil || g_factory2 == nil {
		return 0, false
	}
	em := size_px > 0 ? size_px : f.size_px
	if em <= 0 {
		return 0, false
	}
	indices := [1]u16{glyph}
	advances := [1]f32{em}
	run := Glyph_Run {
		font_face      = f.ptr,
		font_em_size   = em,
		glyph_count    = 1,
		glyph_indices  = &indices[0],
		glyph_advances = &advances[0],
	}
	layers: rawptr
	translate := transmute(proc "system" (rawptr, f32, f32, ^Glyph_Run, rawptr, u32, rawptr, u32, ^rawptr) -> win.HRESULT)com_method(g_factory2, FACTORY2_TRANSLATE_COLOR_GLYPH_RUN)
	hr := translate(g_factory2, 0, 0, &run, nil, MEASURING_MODE_NATURAL, nil, 0, &layers)
	if !hr_ok(hr) || layers == nil {
		return 0, false
	}
	defer com_release(layers)
	move_next := transmute(proc "system" (rawptr, ^win.BOOL) -> win.HRESULT)com_method(layers, COLOR_RUNS_MOVE_NEXT)
	get_current := transmute(proc "system" (rawptr, ^^Color_Glyph_Run) -> win.HRESULT)com_method(layers, COLOR_RUNS_GET_CURRENT)
	for n < len(out) {
		more: win.BOOL
		if !hr_ok(move_next(layers, &more)) || !bool(more) {
			break
		}
		cr: ^Color_Glyph_Run
		if !hr_ok(get_current(layers, &cr)) || cr == nil || cr.run.glyph_count == 0 || cr.run.glyph_indices == nil {
			break
		}
		layer := Color_Layer {
			glyph       = cr.run.glyph_indices[0],
			color       = cr.run_color,
			foreground  = cr.palette_index == DWRITE_NO_PALETTE_INDEX,
			baseline_dx = cr.baseline_origin_x,
			baseline_dy = cr.baseline_origin_y,
		}
		out[n] = layer
		n += 1
	}
	return n, n > 0
}

// Raster is one glyph's 8-bit coverage bitmap (DirectWrite renders grayscale:
// ClearType's three subpixels are averaged, as Direct2D does when it draws text
// without per-channel blending).
Raster :: struct {
	pixels: []u8, // coverage, allocated with the caller's allocator
	w, h:   int,
	left, top: i32, // offset from the baseline origin, in px
	advance: f32,   // this face's advance for the glyph, in px
	// clear_type: `pixels` holds 3*w*h bytes, three subpixel columns per logical
	// pixel in RGB strip order (BGR panels were flipped at raster time). The
	// renderer keeps the quad `w` wide and blends per channel (§4.3); a
	// grayscale raster (false) is w*h bytes.
	clear_type: bool,
}

// recommended_mode queries DirectWrite's recommended rendering mode and grid
// fitting for `f` at its physical em size (IDWriteFontFace3 on Windows 10+,
// falling back to IDWriteFontFace2). Matches Direct2D / MyGo's selection so
// Segoe UI uses NATURAL_SYMMETRIC (symmetric X+Y antialiasing) instead of
// horizontal-only NATURAL.
recommended_mode :: proc(f: ^Face) -> (mode: u32, grid_fit: u32) {
	mode = RENDERING_MODE_NATURAL_SYMMETRIC
	grid_fit = GRID_FIT_MODE_DEFAULT
	if f == nil || f.ptr == nil {
		return
	}
	_ = params()
	face_iface: rawptr
	vtable_idx: int
	if g_factory3 != nil {
		face_iface = com_query_interface(f.ptr, &g_guid_font_face3)
		vtable_idx = FACE3_GET_RECOMMENDED_RENDERING_MODE
	}
	if face_iface == nil {
		face_iface = com_query_interface(f.ptr, &g_guid_font_face2)
		vtable_idx = FACE2_GET_RECOMMENDED_RENDERING_MODE
	}
	if face_iface == nil {
		return
	}
	defer com_release(face_iface)
	get_mode := transmute(proc "system" (
		rawptr, f32, f32, f32, rawptr, i32, u32, u32, rawptr, ^u32, ^u32,
	) -> win.HRESULT)com_method(face_iface, vtable_idx)
	m, g: u32
	hr := get_mode(
		face_iface, f.size_px, 96.0, 96.0, nil, 0,
		OUTLINE_THRESHOLD_ANTIALIASED, MEASURING_MODE_NATURAL, g_params, &m, &g,
	)
	if !hr_ok(hr) || m == 0 {
		return
	}
	// Glyph run analyses cannot rasterize outline mode; large glyphs fall back
	// to natural symmetric coverage.
	if m == RENDERING_MODE_OUTLINE {
		m = RENDERING_MODE_NATURAL_SYMMETRIC
	}
	return m, g
}

// rasterize draws one glyph at (subpx/4, 0) from the baseline, using
// DirectWrite's recommended rendering mode and grid fitting, and returns its
// coverage rectangle. `subpx` is 0..3: the fractional horizontal position the
// glyph is rasterized at.
rasterize :: proc(f: ^Face, glyph: u16, subpx: int = 0, allocator := context.allocator) -> (Raster, bool) {
	if f == nil || f.ptr == nil || glyph == 0 {
		return {}, false
	}
	phase := f32(clamp(subpx, 0, 3)) / 4
	indices := [1]u16{glyph}
	advances := [1]f32{f.size_px * 0.5}
	run := Glyph_Run {
		font_face = f.ptr,
		font_em_size = f.size_px,
		glyph_count = 1,
		glyph_indices = &indices[0],
		glyph_advances = &advances[0],
	}
	p := params()
	mode, grid_fit := recommended_mode(f)
	clear_type := mode != RENDERING_MODE_ALIASED && p.clear_level > 0.5 && p.geometry != PIXEL_GEOMETRY_FLAT
	analysis: rawptr
	r: Rect
	if clear_type {
		analysis, r = glyph_analysis(&run, mode, grid_fit, true, TEXTURE_CLEARTYPE_3X1, phase)
		if analysis != nil && (r.right - r.left) > 0 && (r.bottom - r.top) > 0 {
			defer com_release(analysis)
			return rasterize_bounds(analysis, r, 3, f, glyph, p.clear_level, allocator)
		}
		if analysis != nil {
			com_release(analysis)
		}
		clear_type = false
	}
	// Grayscale path: IDWriteFactory2/3 produces true 8-bit grayscale coverage
	// with ANTIALIAS_MODE_GRAYSCALE + TEXTURE_ALIASED_1X1; v1 factory only
	// produces 3x1 ClearType textures unless aliased.
	gray_tex := (g_factory2 != nil || g_factory3 != nil || mode == RENDERING_MODE_ALIASED) ? TEXTURE_ALIASED_1X1 : TEXTURE_CLEARTYPE_3X1
	analysis, r = glyph_analysis(&run, mode, grid_fit, false, gray_tex, phase)
	if analysis == nil {
		return {}, false
	}
	defer com_release(analysis)
	return rasterize_bounds(analysis, r, 1, f, glyph, p.clear_level, allocator, gray_tex)
}

// glyph_analysis builds one glyph's analysis and asks for its alpha bounds; the
// caller releases the analysis. A nil analysis means the request failed.
glyph_analysis :: proc(run: ^Glyph_Run, mode: u32, grid_fit: u32, clear_type: bool, texture: u32, phase: f32) -> (analysis: rawptr, r: Rect) {
	hr: win.HRESULT
	if g_factory3 != nil || g_factory2 != nil {
		fac := g_factory3 != nil ? g_factory3 : g_factory2
		idx := g_factory3 != nil ? FACTORY3_CREATE_GLYPH_RUN_ANALYSIS : FACTORY2_CREATE_GLYPH_RUN_ANALYSIS
		aa := clear_type ? ANTIALIAS_MODE_CLEARTYPE : ANTIALIAS_MODE_GRAYSCALE
		ca := transmute(proc "system" (
			rawptr, ^Glyph_Run, rawptr, u32, u32, u32, u32, f32, f32, ^rawptr,
		) -> win.HRESULT)com_method(fac, idx)
		hr = ca(fac, run, nil, mode, MEASURING_MODE_NATURAL, grid_fit, aa, phase, 0, &analysis)
	} else {
		ca := transmute(proc "system" (
			rawptr, ^Glyph_Run, f32, rawptr, u32, u32, f32, f32, ^rawptr,
		) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_GLYPH_RUN_ANALYSIS)
		hr = ca(g_factory, run, 1.0, nil, mode, MEASURING_MODE_NATURAL, phase, 0, &analysis)
	}
	if !hr_ok(hr) || analysis == nil {
		return nil, {}
	}
	gb := transmute(proc "system" (rawptr, u32, ^Rect) -> win.HRESULT)com_method(analysis, ANALYSIS_GET_ALPHA_BOUNDS)
	if !hr_ok(gb(analysis, texture, &r)) {
		return analysis, {}
	}
	return analysis, r
}

// rasterize_bounds fills the coverage for a resolved alpha box. `columns` is 1
// for grayscale (w*h bytes) or 3 for ClearType (3*w*h bytes, r/g/b per pixel).
// A blank glyph (space: an empty alpha box) is a success with no coverage and
// the face's advance - it must not fail the run it sits in, which is what
// dropped whole paragraphs of native text.
rasterize_bounds :: proc(
	analysis: rawptr,
	box: Rect,
	columns: int,
	f: ^Face,
	glyph: u16,
	clear_level: f32,
	allocator: mem.Allocator,
	gray_tex: u32 = TEXTURE_ALIASED_1X1,
) -> (Raster, bool) {
	r := box
	clear_type := columns == 3
	w := int(r.right - r.left)
	h := int(r.bottom - r.top)
	if w <= 0 || h <= 0 {
		advance: f32
		if m, ok := advance_of(f, glyph); ok {
			advance = m
		}
		return Raster{advance = advance}, true
	}
	if w > 512 || h > 512 {
		return {}, false
	}
	// §19: ClearType keeps its three subpixel columns so the renderer can blend
	// per channel; the grayscale path stays w*h. Reorder BGR panels to RGB strip
	// order and blend channels toward their mean according to clear_level.
	coverage := make([]u8, clear_type ? 3 * w * h : w * h, allocator)
	ct := transmute(proc "system" (rawptr, u32, ^Rect, ^u8, u32) -> win.HRESULT)com_method(analysis, ANALYSIS_CREATE_ALPHA_TEXTURE)
	if clear_type {
		if !hr_ok(ct(analysis, TEXTURE_CLEARTYPE_3X1, &r, raw_data(coverage), u32(len(coverage)))) {
			delete(coverage, allocator)
			return {}, false
		}
		level := clamp(clear_level, 0.0, 1.0)
		if f.bgr_panel {
			for i in 0 ..< w * h {
				c := coverage[3 * i : 3 * i + 3]
				c[0], c[2] = c[2], c[0]
			}
		}
		if level < 0.999 {
			for i in 0 ..< w * h {
				c := coverage[3 * i : 3 * i + 3]
				mean := (f32(c[0]) + f32(c[1]) + f32(c[2])) / 3.0
				c[0] = u8(clamp(mean + (f32(c[0]) - mean) * level + 0.5, 0, 255))
				c[1] = u8(clamp(mean + (f32(c[1]) - mean) * level + 0.5, 0, 255))
				c[2] = u8(clamp(mean + (f32(c[2]) - mean) * level + 0.5, 0, 255))
			}
		}
	} else if gray_tex == TEXTURE_CLEARTYPE_3X1 {
		tmp := make([]u8, 3 * w * h, context.temp_allocator)
		defer delete(tmp, context.temp_allocator)
		if !hr_ok(ct(analysis, TEXTURE_CLEARTYPE_3X1, &r, raw_data(tmp), u32(len(tmp)))) {
			delete(coverage, allocator)
			return {}, false
		}
		for i in 0 ..< w * h {
			coverage[i] = u8((u16(tmp[3 * i]) + u16(tmp[3 * i + 1]) + u16(tmp[3 * i + 2]) + 1) / 3)
		}
	} else {
		if !hr_ok(ct(analysis, TEXTURE_ALIASED_1X1, &r, raw_data(coverage), u32(len(coverage)))) {
			delete(coverage, allocator)
			return {}, false
		}
	}
	// The face's advance for this glyph (design units scaled to px) gives the
	// caller DirectWrite's width, which the layout may compare with stb's.
	advance: f32
	if m, ok := advance_of(f, glyph); ok {
		advance = m
	}
	return Raster{
		pixels = coverage, w = w, h = h, left = r.left, top = r.top,
		advance = advance, clear_type = clear_type,
	}, true
}

// advance_of returns the glyph's advance in physical px: the face's design
// advance (in design units) scaled by size_px / unitsPerEm.
advance_of :: proc(f: ^Face, glyph: u16) -> (f32, bool) {
	if f == nil || f.ptr == nil || f.upem == 0 {
		return 0, false
	}
	Design_Metrics :: struct {
		left_side_bearing:   i32,
		advance_width:       u32,
		right_side_bearing:  i32,
		top_side_bearing:    i32,
		advance_height:      u32,
		bottom_side_bearing: i32,
		vertical_origin_y:   i32,
	}
	g := glyph
	metrics: [1]Design_Metrics
	fn := transmute(proc "system" (rawptr, ^u16, u32, ^Design_Metrics, i32) -> win.HRESULT)com_method(f.ptr, FACE_GET_DESIGN_GLYPH_METRICS)
	if !hr_ok(fn(f.ptr, &g, 1, &metrics[0], 0)) {
		return 0, false
	}
	return f32(metrics[0].advance_width) * f.size_px / f32(f.upem), true
}

// metrics_ex returns DirectWrite's vertical design metrics scaled to physical pixels.
metrics_ex :: proc(f: ^Face) -> (ascent, descent, leading, cap_height, x_height: f32, ok: bool) {
	if f == nil || f.ptr == nil || f.upem == 0 {
		return 0, 0, 0, 0, 0, false
	}
	m := Font_Metrics{}
	gm := transmute(proc "system" (rawptr, ^Font_Metrics))com_method(f.ptr, 8) // GetMetrics
	gm(f.ptr, &m)
	if m.design_units_per_em == 0 {
		return 0, 0, 0, 0, 0, false
	}
	scale := f.size_px / f32(m.design_units_per_em)
	return f32(m.ascent) * scale, f32(m.descent) * scale, f32(m.line_gap) * scale, f32(m.cap_height) * scale, f32(m.x_height) * scale, true
}

// metrics returns DirectWrite's design metrics scaled to physical pixels.
metrics :: proc(f: ^Face) -> (ascent, descent, leading: f32, ok: bool) {
	a, d, l, _, _, mok := metrics_ex(f)
	return a, d, l, mok
}

// rasterize_codepoint is the convenience path used by tests: code point -> face
// glyph index -> bitmap.
rasterize_codepoint :: proc(f: ^Face, codepoint: u32, subpx: int = 0, allocator := context.allocator) -> (Raster, bool) {
	g := glyph_index(f, codepoint)
	if g == 0 {
		return {}, false
	}
	return rasterize(f, g, subpx, allocator)
}

// ---------------------------------------------------------------- named faces

// system_collection returns the process-wide IDWriteFontCollection, creating it
// on first use. The caller holds g_named_mu, which also covers shutdown.
@(private)
system_collection :: proc() -> rawptr {
	if g_collection != nil {
		return g_collection
	}
	if g_factory == nil {
		return nil
	}
	get := transmute(proc "system" (rawptr, ^rawptr, win.BOOL) -> win.HRESULT)com_method(g_factory, FACTORY_GET_SYSTEM_FONT_COLLECTION)
	coll: rawptr
	if !hr_ok(get(g_factory, &coll, win.BOOL(false))) || coll == nil {
		return nil
	}
	g_collection = coll
	return g_collection
}

// face_with_simulations re-creates `ptr` with `simulations` ORed into its face
// flags, so a real bold face can still be obliqued without losing its weight.
// The original face is returned unchanged on any failure.
@(private)
face_with_simulations :: proc(ptr: rawptr, simulations: u32) -> rawptr {
	if ptr == nil || simulations == FONT_SIMULATIONS_NONE || g_factory == nil {
		return ptr
	}
	get_type := transmute(proc "system" (rawptr) -> u32)com_method(ptr, FACE_GET_TYPE)
	get_files := transmute(proc "system" (rawptr, ^u32, [^]rawptr) -> win.HRESULT)com_method(ptr, FACE_GET_FILES)
	get_index := transmute(proc "system" (rawptr) -> u32)com_method(ptr, FACE_GET_INDEX)
	count: u32
	if !hr_ok(get_files(ptr, &count, nil)) || count == 0 || count > 16 {
		return ptr
	}
	files: [16]rawptr
	if !hr_ok(get_files(ptr, &count, &files[0])) {
		return ptr
	}
	defer for i in 0 ..< int(count) {
		com_release(files[i])
	}
	recreated: rawptr
	cf := transmute(proc "system" (rawptr, u32, u32, ^rawptr, u32, u32, ^rawptr) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_FONT_FACE)
	if !hr_ok(cf(g_factory, get_type(ptr), count, &files[0], get_index(ptr), simulations, &recreated)) || recreated == nil {
		return ptr
	}
	com_release(ptr)
	return recreated
}

// face_from_system resolves `name` through DirectWrite's system font collection
// and returns the family's real face at the requested weight/italic. Only the
// styles the family cannot supply are synthesized (a family with no bold face
// gets FONT_SIMULATIONS_BOLD); DirectWrite itself picks the closest real
// weight, so 600 -> Segoe UI Semibold and 700 -> Segoe UI Bold rather than one
// emboldened regular face.
@(private)
face_from_system :: proc(name: string, size_px: f32, weight: u16, italic: bool) -> (Face, bool) {
	if name == "" || size_px <= 0 {
		return {}, false
	}
	coll := system_collection()
	if coll == nil {
		return {}, false
	}
	wname := win.utf8_to_utf16(name, context.temp_allocator)
	if len(wname) == 0 {
		return {}, false
	}
	index: u32
	exists: win.BOOL
	find := transmute(proc "system" (rawptr, ^u16, ^u32, ^win.BOOL) -> win.HRESULT)com_method(coll, COLLECTION_FIND_FAMILY_NAME)
	if !hr_ok(find(coll, raw_data(wname), &index, &exists)) || !exists {
		return {}, false
	}
	family: rawptr
	get_family := transmute(proc "system" (rawptr, u32, ^rawptr) -> win.HRESULT)com_method(coll, COLLECTION_GET_FONT_FAMILY)
	if !hr_ok(get_family(coll, index, &family)) || family == nil {
		return {}, false
	}
	defer com_release(family)
	want_weight := clamp(u32(weight), 1, 999)
	want_style := italic ? FONT_STYLE_ITALIC : FONT_STYLE_NORMAL
	font: rawptr
	match := transmute(proc "system" (rawptr, u32, u32, u32, ^rawptr) -> win.HRESULT)com_method(family, FAMILY_GET_FIRST_MATCHING_FONT)
	if !hr_ok(match(family, want_weight, FONT_STRETCH_NORMAL, want_style, &font)) || font == nil {
		return {}, false
	}
	defer com_release(font)
	create := transmute(proc "system" (rawptr, ^rawptr) -> win.HRESULT)com_method(font, FONT_CREATE_FONT_FACE)
	ptr: rawptr
	if !hr_ok(create(font, &ptr)) || ptr == nil {
		return {}, false
	}
	simulations: u32 = FONT_SIMULATIONS_NONE
	if want_weight >= FONT_WEIGHT_SEMI_BOLD {
		get_weight := transmute(proc "system" (rawptr) -> u32)com_method(font, FONT_GET_WEIGHT)
		if get_weight(font) < FONT_WEIGHT_SEMI_BOLD {
			simulations += FONT_SIMULATIONS_BOLD
		}
	}
	if italic {
		get_style := transmute(proc "system" (rawptr) -> u32)com_method(font, FONT_GET_STYLE)
		if get_style(font) == FONT_STYLE_NORMAL {
			simulations += FONT_SIMULATIONS_OBLIQUE
		}
	}
	if simulations != FONT_SIMULATIONS_NONE {
		ptr = face_with_simulations(ptr, simulations)
	}
	upem: u16 = 2048
	m := Font_Metrics{}
	gm := transmute(proc "system" (rawptr, ^Font_Metrics))com_method(ptr, 8) // GetMetrics
	gm(ptr, &m)
	if m.design_units_per_em > 0 {
		upem = m.design_units_per_em
	}
	p := params()
	return Face{ptr = ptr, size_px = size_px, upem = upem, bgr_panel = p.geometry == PIXEL_GEOMETRY_BGR}, true
}

// File fallback for the names odui's font stack uses (src/text/shape/types.odin).
// The system collection resolves these families; this table is only used when a
// name is not in the collection, so the historical rendering still exists.
SYSTEM_FACE_PATHS :: [3]struct{ name: string, path: string }{
	{"Microsoft YaHei UI", "C:/Windows/Fonts/msyh.ttc"},
	{"Segoe UI", "C:/Windows/Fonts/segoeui.ttf"},
	{"SimSun", "C:/Windows/Fonts/simsun.ttc"},
}

// system_face_path is the file-table fallback used only when the system font
// collection does not know the family (DirectWrite owns the real selection).
@(private)
system_face_path :: proc(name: string) -> (string, bool) {
	for e in SYSTEM_FACE_PATHS {
		if e.name == name {
			return e.path, true
		}
	}
	return "", false
}

@(private)
Named_Face :: struct {
	name:    string,
	size_q:  u16, // quarter pixels, so 14.5 px and 14.75 px share a face
	weight:  u16,
	italic:  bool,
	face:    Face,
	loaded:  bool,
	failed:  bool,
}

@(private)
g_named: [64]Named_Face
@(private)
g_named_count: int
// g_named_mu guards the table: reshaping on several threads (the test suite runs
// test procedures concurrently, and a host may drive more than one UI thread)
// otherwise hands one caller another's face.
@(private)
g_named_mu: sync.Mutex

// face_for_style returns a cached system face at the requested weight/italic.
// The system font collection supplies the family's real face (Segoe UI
// Semibold at 600, Segoe UI Bold at 700); simulation is applied only for a
// weight or style the family genuinely lacks. The hardcoded file table remains
// the fallback for a family DirectWrite does not know, and unknown families
// still fail so the caller can use the stb chain. Optical size remains part of
// the shape cache key; DirectWrite exposes no separate optical-size axis.
face_for_style :: proc(name: string, size_px: f32, weight: u16 = 400, italic: bool = false) -> (^Face, bool) {
	if name == "" || size_px <= 0 || !init() {
		return nil, false
	}
	sync.mutex_lock(&g_named_mu)
	defer sync.mutex_unlock(&g_named_mu)
	effective_weight := weight
	if effective_weight == 0 {
		effective_weight = 400
	}
	size_q := u16(clamp(i32(size_px * 4 + 0.5), 1, 65535))
	for i in 0 ..< g_named_count {
		n := &g_named[i]
		if n.name == name && n.size_q == size_q && n.weight == effective_weight && n.italic == italic {
			return n.loaded ? &n.face : nil, n.loaded
		}
	}
	if g_named_count >= len(g_named) {
		return nil, false
	}
	n := &g_named[g_named_count]
	g_named_count += 1
	n.name = name
	n.size_q = size_q
	n.weight = effective_weight
	n.italic = italic
	want_px := f32(size_q) / 4
	if face, ok := face_from_system(name, want_px, effective_weight, italic); ok {
		n.face = face
		n.loaded = true
		return &n.face, true
	}
	path, found := system_face_path(name)
	if !found {
		n.failed = true
		return nil, false
	}
	simulations: u32 = FONT_SIMULATIONS_NONE
	if effective_weight >= 600 {
		simulations += FONT_SIMULATIONS_BOLD
	}
	if italic {
		simulations += FONT_SIMULATIONS_OBLIQUE
	}
	face, ok := face_from_file(path, want_px, simulations)
	if !ok {
		n.failed = true
		return nil, false
	}
	n.face = face
	n.loaded = true
	return &n.face, true
}

// face_for_name keeps the original regular-face API used by raster tests.
face_for_name :: proc(name: string, size_px: f32) -> (^Face, bool) {
	return face_for_style(name, size_px, 400, false)
}
