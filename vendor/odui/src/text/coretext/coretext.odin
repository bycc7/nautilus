#+build darwin
package coretext

// §19 (M14) / macOS native text: CoreText glyph rasterization, the macOS
// sibling of `src/text/dwrite`. Odin's core already declares the darwin
// frameworks (`core:sys/darwin/CoreText|CoreGraphics|CoreFoundation`), so this
// file binds to those instead of hand-declaring FFI, and no new framework is
// linked beyond what those packages already pull in.
//
// Scope: resolve system/fallback faces, shape one line with CTLine (ligatures
// off, 1:1 clusters), return CTFont metrics, and rasterize ONE glyph to 8-bit
// grayscale coverage at four horizontal subpixel phases. The Metal backend
// consumes the faces and rasters; `odui:text/shape` consumes the line shape.
//
// Contract shared with `src/text/dwrite` (the renderer treats both alike):
//   - `Face.size_px` is the em size in physical px.
//   - `Raster{left, top}` is the ink box relative to the baseline origin in px,
//     y measured downwards (negative above the baseline), and `Raster.w/h` the
//     coverage size: draw the bitmap at `pen + left/top`.
//   - `subpx` is 0..3: the glyph is rasterized at `subpx/4` px from the pen so
//     the atlas can cache the four phases side by side.
//   - Glyph ids are the FONT FILE's own ids, so ids shaped by stb from the same
//     file are valid here (`face_from_file` guarantees that; `face_for_name`
//     resolves to a system file, which is only safe for a face stb never
//     shaped).
//
// Threading: call from the UI thread only (faces are created and dropped there,
// matching the frame's glyph baking).
//
// Verification status: type-checks under `-target:darwin_arm64`; the CoreGraphics
// transform below follows the documented recipe (top-down bitmap = translate to
// the box's top-left, scale y by -1, draw at the phase-shifted baseline) but has
// NOT been executed on macOS in this repository. The first real run is the gate;
// if glyphs come out flipped or offset, the two lines to revisit are the
// translate/scale pair marked "orientation".

// Verification status: see above. Written for macOS only.

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"

import CF "core:sys/darwin/CoreFoundation"
import CG "core:sys/darwin/CoreGraphics"
import CT "core:sys/darwin/CoreText"

// Face is one font file at one em size; `font` owns `data`'s provider chain.
Face :: struct {
	font:       CT.FontRef,
	data:       CF.DataRef,      // kept alive with a file-backed face
	descriptor: CT.FontDescriptorRef, // kept alive for descriptor-backed faces
	size_px:    f32,
}

// Raster is the coverage bitmap plus where it goes relative to the pen.
Raster :: struct {
	pixels: []u8, // w*h coverage, allocated with the caller's allocator
	w, h:   int,
	left, top: i32, // offset from the baseline origin, in px (y down)
	advance: f32,   // this face's advance for the glyph, in px
}

// BITMAP_GRAY8: 8 bits per pixel, kCGImageAlphaNone (0), default byte order.
BITMAP_GRAY8 :: CG.BitmapInfo(0)

@(private)
cf_string :: proc(s: string) -> CF.StringRef {
	return CF.StringCreateWithBytes(nil, raw_data(s), CF.Index(len(s)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8), false)
}

// face_from_file loads a font file (ttf/ttc/otf) at `size_px`. The file's glyph
// ids survive, so ids shaped by stb for the same file are valid here too.
face_from_file :: proc(path: string, size_px: f32) -> (Face, bool) {
	bytes, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(bytes) == 0 {
		return {}, false
	}
	return face_from_bytes(bytes, size_px)
}

// face_from_bytes is the same face from memory: the shaper only has the font
// record's bytes, not the path it came from. Handles both single-face files
// (.ttf/.otf) and collections (.ttc, picking face 0 to match stbtt).
face_from_bytes :: proc(bytes: []u8, size_px: f32) -> (Face, bool) {
	if len(bytes) == 0 || size_px <= 0 {
		return {}, false
	}
	data := CF.DataCreate(nil, raw_data(bytes), CF.Index(len(bytes)))
	if data == nil {
		return {}, false
	}
	if descs := CT.FontManagerCreateFontDescriptorsFromData(data); descs != nil {
		defer CF.Release(CF.TypeRef(descs))
		if CF.ArrayGetCount(descs) > 0 {
			desc := CT.FontDescriptorRef(CF.ArrayGetValueAtIndex(descs, 0))
			if desc != nil {
				if font := CT.FontCreateWithFontDescriptor(desc, CG.Float(size_px), nil); font != nil {
					return Face{font = font, data = data, size_px = size_px}, true
				}
			}
		}
	}
	provider := CG.DataProviderCreateWithCFData(data)
	if provider == nil {
		CF.Release(CF.TypeRef(data))
		return {}, false
	}
	cg_font := CG.FontCreateWithDataProvider(provider)
	CG.DataProviderRelease(provider)
	if cg_font == nil {
		CF.Release(CF.TypeRef(data))
		return {}, false
	}
	font := CT.FontCreateWithGraphicsFont(cg_font, CG.Float(size_px), nil, nil)
	CG.FontRelease(cg_font)
	if font == nil {
		CF.Release(CF.TypeRef(data))
		return {}, false
	}
	return Face{font = font, data = data, size_px = size_px}, true
}

face_destroy :: proc(f: ^Face) {
	if f == nil {
		return
	}
	if f.font != nil {
		CF.Release(CF.TypeRef(f.font))
		f.font = nil
	}
	if f.data != nil {
		CF.Release(CF.TypeRef(f.data))
		f.data = nil
	}
	if f.descriptor != nil {
		CF.Release(CF.TypeRef(f.descriptor))
		f.descriptor = nil
	}
}

// glyph_index maps a code point to this face's glyph id through CoreText.
glyph_index :: proc(f: ^Face, codepoint: u32) -> u16 {
	if f == nil || f.font == nil || codepoint > 0xFFFF {
		return 0
	}
	ch := [1]CF.UniChar{CF.UniChar(codepoint)}
	g := [1]CG.Glyph{0}
	if !CT.FontGetGlyphsForCharacters(f.font, &ch[0], &g[0], 1) {
		return 0
	}
	return u16(g[0])
}

// rasterize draws one glyph at (subpx/4, 0) from the baseline and returns its
// coverage. `subpx` is 0..3, the four horizontal phases the atlas caches.
rasterize :: proc(f: ^Face, glyph: u16, subpx: int = 0, allocator := context.allocator) -> (Raster, bool) {
	if f == nil || f.font == nil || glyph == 0 {
		return {}, false
	}
	phase := CG.Float(f32(clamp(f32(subpx), 0, 3)) * 0.25)

	g := [1]CG.Glyph{CG.Glyph(glyph)}
	rects: [1]CG.Rect
	_ = CT.FontGetBoundingRectsForGlyphs(f.font, .Default, &g[0], &rects[0], 1)
	r := rects[0]

	adv: [1]CG.Size
	_ = CT.FontGetAdvancesForGlyphs(f.font, .Default, &g[0], &adv[0], 1)

	// One pixel of padding keeps antialiased edges inside the bitmap; the ink
	// box is reported back so the quad lands exactly.
	pad: i32 = 1
	x0 := i32(math.floor(f64(r.origin.x + phase))) - pad
	x1 := i32(math.ceil(f64(r.origin.x + phase + r.size.width))) + pad
	// CoreGraphics y grows up: the ink box spans [y, y + height], so in a
	// top-down bitmap its first row is -(y + height).
	y_top := i32(math.floor(f64(-(r.origin.y + r.size.height)))) - pad
	y_bot := i32(math.ceil(f64(-r.origin.y))) + pad
	w := x1 - x0
	h := y_bot - y_top
	// A blank glyph (space) has an empty ink box: success with no coverage and
	// the face's advance. Failing here dropped the whole run it sat in, the
	// same way DirectWrite's path did on Windows.
	if w <= 0 || h <= 0 {
		adv, aok := advance_of(f, glyph)
		_ = aok
		return Raster{advance = adv}, true
	}
	if w > 512 || h > 512 {
		return {}, false
	}

	coverage := make([]u8, w * h, allocator)
	if coverage == nil {
		return {}, false
	}
	space := CG.ColorSpaceCreateDeviceGray()
	if space == nil {
		delete(coverage, allocator)
		return {}, false
	}
	ctx := CG.BitmapContextCreate(raw_data(coverage), c.size_t(w), c.size_t(h), 8, c.size_t(w), space, BITMAP_GRAY8)
	if ctx == nil {
		CG.ColorSpaceRelease(space)
		delete(coverage, allocator)
		return {}, false
	}
	CG.ColorSpaceRelease(space)
	defer CG.ContextRelease(ctx)

	// Clear to transparent black, then paint the glyph white: the gray channel
	// becomes the coverage the shader samples. Enable subpixel positioning and
	// disable subpixel quantization so our 4 explicit phases (0, 0.25, 0.5, 0.75)
	// land distinctly in the bitmap.
	CG.ContextClearRect(ctx, CG.Rect{origin = {0, 0}, size = {CG.Float(w), CG.Float(h)}})
	CG.ContextSetAllowsAntialiasing(ctx, true)
	CG.ContextSetShouldAntialias(ctx, true)
	CG.ContextSetAllowsFontSmoothing(ctx, true)
	CG.ContextSetShouldSmoothFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelPositioning(ctx, true)
	CG.ContextSetShouldSubpixelPositionFonts(ctx, true)
	CG.ContextSetAllowsFontSubpixelQuantization(ctx, false)
	CG.ContextSetGrayFillColor(ctx, 1.0, 1.0)

	// orientation: CGBitmapContext row 0 (top of the top-down memory buffer)
	// is at CoreGraphics y = h and row h-1 (bottom) is at y = 0, which matches
	// CoreText's y-up glyph coordinates directly without flipping the CTM.
	// Since y_top <= 0 <= y_bot and h = y_bot - y_top, placing the baseline at
	// y = y_bot puts the glyph's ink [r.origin.y, r.origin.y + height] inside
	// [pad, h - pad] upright, and x = phase - x0 puts its left edge at +pad.
	pos := [1]CG.Point{{x = phase - CG.Float(x0), y = CG.Float(y_bot)}}
	CT.FontDrawGlyphs(f.font, &g[0], &pos[0], 1, ctx)

	return Raster{
		pixels = coverage,
		w = int(w), h = int(h),
		left = x0, top = y_top,
		advance = f32(adv[0].width),
	}, true
}

advance_of :: proc(f: ^Face, glyph: u16) -> (f32, bool) {
	if f == nil || f.font == nil || glyph == 0 {
		return 0, false
	}
	g := [1]CG.Glyph{CG.Glyph(glyph)}
	adv: [1]CG.Size
	_ = CT.FontGetAdvancesForGlyphs(f.font, .Default, &g[0], &adv[0], 1)
	return f32(adv[0].width), true
}

// rasterize_codepoint is the convenience path used by tests and by callers that
// only have text: code point -> glyph id -> bitmap.
rasterize_codepoint :: proc(f: ^Face, codepoint: u32, subpx: int = 0, allocator := context.allocator) -> (Raster, bool) {
	g := glyph_index(f, codepoint)
	if g == 0 {
		return {}, false
	}
	return rasterize(f, g, subpx, allocator)
}

// ---------------------------------------------------------------- named faces

// System faces by the names odui's font stack uses. The macOS side takes the
// file so glyph ids match what stb shaped from the same file; a name-only
// CTFont would have its own ids.
SYSTEM_FACE_PATHS :: [4]struct{ name: string, path: string }{
	{"PingFang SC", "/System/Library/Fonts/PingFang.ttc"},
	{"Hiragino Sans GB", "/System/Library/Fonts/Hiragino Sans GB.ttc"},
	{"Helvetica Neue", "/System/Library/Fonts/Helvetica.ttc"},
	{"Menlo", "/System/Library/Fonts/Menlo.ttc"},
}

@(private)
Named_Face :: struct {
	name:     string,
	data_ptr: rawptr,
	data_len: int,
	size_q:   u16, // quarter pixels, so 14.5 px and 14.75 px share a face
	face:     Face,
	loaded:   bool,
	failed:   bool,
}

@(private)
g_mutex: sync.Mutex

@(private)
g_named: [64]Named_Face
@(private)
g_named_count: int

// System_Face is one synthesized macOS system-UI face. The cache is keyed by
// everything that can change the resolved PostScript face; optical=0 means the
// system's automatic optical size for `size_q`.
@(private)
System_Face :: struct {
	weight:   u16,
	optical:  u16,
	italic:   bool,
	language: string,
	size_q:   u16,
	face:     Face,
	loaded:   bool,
	failed:   bool,
}

@(private)
g_system: [64]System_Face
@(private)
g_system_count: int

// Postscript_Face is one face resolved by a CoreText run's PostScript name.
// Native shaping registers fallback runs by name; rasterization re-resolves
// the same name here, keeping glyph ids on the run's actual face.
@(private)
Postscript_Face :: struct {
	name:   string,
	size_q: u16,
	face:   Face,
	loaded: bool,
	failed: bool,
}

@(private)
g_postscript: [64]Postscript_Face
@(private)
g_postscript_count: int

// Descriptor_Face caches a sized face created from a run's descriptor. Hidden
// system UI names (".SFNS-Regular", ".PingFangUITextSC-Regular") cannot be
// re-created by name, but their descriptors preserve the exact face.
@(private)
Descriptor_Face :: struct {
	descriptor: CT.FontDescriptorRef,
	size_q:     u16,
	face:       Face,
	loaded:     bool,
	failed:     bool,
}

@(private)
g_descriptor: [64]Descriptor_Face
@(private)
g_descriptor_count: int

// face_for_bytes returns (and caches) a CoreText face built directly from the
// in-memory font bytes that stb shaped from, guaranteeing identical glyph ids.
face_for_bytes :: proc(bytes: []u8, size_px: f32) -> (^Face, bool) {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	if len(bytes) == 0 || size_px <= 0 {
		return nil, false
	}
	ptr := rawptr(raw_data(bytes))
	blen := len(bytes)
	size_q := u16(clamp(int(size_px * 4 + 0.5), 1, 0xFFFF))
	for i in 0 ..< g_named_count {
		n := &g_named[i]
		if n.data_ptr == ptr && n.data_len == blen && n.size_q == size_q {
			return n.loaded ? &n.face : nil, n.loaded
		}
	}
	if g_named_count >= len(g_named) {
		return nil, false
	}
	n := &g_named[g_named_count]
	g_named_count += 1
	n.data_ptr = ptr
	n.data_len = blen
	n.size_q = size_q
	face, ok := face_from_bytes(bytes, f32(size_q) / 4)
	if !ok {
		n.failed = true
		return nil, false
	}
	n.face = face
	n.loaded = true
	return &n.face, true
}

// face_for_name returns (and caches) a face for one of SYSTEM_FACE_PATHS at
// `size_px`. Unknown names fall back to the Helvetica Neue file.
face_for_name :: proc(name: string, size_px: f32) -> (^Face, bool) {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	size_q := u16(clamp(int(size_px * 4 + 0.5), 1, 0xFFFF))
	for i in 0 ..< g_named_count {
		n := &g_named[i]
		if n.data_ptr == nil && n.name == name && n.size_q == size_q {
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
	path := SYSTEM_FACE_PATHS[2].path
	for e in SYSTEM_FACE_PATHS {
		if e.name == name {
			path = e.path
			break
		}
	}
	face, ok := face_from_file(path, f32(size_q) / 4)
	if !ok {
		n.failed = true
		return nil, false
	}
	n.face = face
	n.loaded = true
	return &n.face, true
}

// weight_trait maps CSS-style weights to CoreText's normalized weight trait.
// The values match Apple's NSFont weight mapping; 400 is the system regular.
@(private = "file")
weight_trait :: proc(weight: u16) -> f32 {
	switch {
	case weight <= 100: return -0.80
	case weight <= 200: return -0.60
	case weight <= 300: return -0.40
	case weight <= 400: return 0.00
	case weight <= 500: return 0.23
	case weight <= 600: return 0.30
	case weight <= 700: return 0.40
	case weight <= 800: return 0.56
	case:               return 0.62
	}
}

// safe_release releases a CF object when it exists.
@(private = "file")
safe_release :: proc(ref: CF.TypeRef) {
	if ref != nil {
		CF.Release(ref)
	}
}

// face_for_system resolves (and caches) the macOS system UI face at one size.
// Weight is a CSS-style 400/600/700 value; optical 0 lets CoreText pick the
// Text/Display optical size for this em; a non-zero value is passed through.
face_for_system :: proc(weight: u16, optical: u16, italic: bool, language: string, size_px: f32) -> (^Face, bool) {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	if size_px <= 0 {
		return nil, false
	}
	size_q := u16(clamp(int(size_px * 4 + 0.5), 1, 0xFFFF))
	for i in 0 ..< g_system_count {
		n := &g_system[i]
		if n.weight == weight && n.optical == optical && n.italic == italic && n.language == language && n.size_q == size_q {
			return n.loaded ? &n.face : nil, n.loaded
		}
	}
	if g_system_count >= len(g_system) {
		return nil, false
	}
	n := &g_system[g_system_count]
	g_system_count += 1
	n.weight = weight
	n.optical = optical
	n.italic = italic
	n.language = strings.clone(language)
	n.size_q = size_q

	attrs := CF.DictionaryCreateMutable(nil, 3, nil, nil)
	if attrs == nil {
		n.failed = true
		return nil, false
	}
	defer safe_release(CF.TypeRef(attrs))
	family := cf_string(".AppleSystemUIFont")
	if family != nil {
		CF.DictionarySetValue(attrs, rawptr(CT.kFontFamilyNameAttribute), rawptr(family))
	}
	defer safe_release(CF.TypeRef(family))

	traits := CF.DictionaryCreateMutable(nil, 3, nil, nil)
	wn: CF.NumberRef
	sn: CF.NumberRef
	if traits != nil {
		w := weight_trait(weight)
		wn = CF.NumberCreate(nil, .Float32Type, &w)
		if wn != nil {
			CF.DictionarySetValue(traits, rawptr(CT.kFontWeightTrait), rawptr(wn))
		}
		if italic {
			slant: f32 = 0.20
			sn = CF.NumberCreate(nil, .Float32Type, &slant)
			if sn != nil {
				CF.DictionarySetValue(traits, rawptr(CT.kFontSlantTrait), rawptr(sn))
			}
		}
		CF.DictionarySetValue(attrs, rawptr(CT.kFontTraitsAttribute), rawptr(traits))
	}
	defer safe_release(CF.TypeRef(wn))
	defer safe_release(CF.TypeRef(sn))
	defer safe_release(CF.TypeRef(traits))

	on: CF.NumberRef
	if optical > 0 {
		o := f32(optical)
		on = CF.NumberCreate(nil, .Float32Type, &o)
		if on != nil {
			CF.DictionarySetValue(attrs, rawptr(CT.kFontOpticalSizeAttribute), rawptr(on))
		}
	}
	defer safe_release(CF.TypeRef(on))

	desc := CT.FontDescriptorCreateWithAttributes(attrs)
	if desc == nil {
		n.failed = true
		return nil, false
	}
	defer safe_release(CF.TypeRef(desc))
	font := CT.FontCreateWithFontDescriptor(desc, CG.Float(size_q) / 4, nil)
	if font == nil {
		n.failed = true
		return nil, false
	}
	n.face = Face{font = font, size_px = f32(size_q) / 4}
	n.loaded = true
	return &n.face, true
}

// metrics returns this face's ascent/descent/leading in px. The line height in
// odui is ascent + descent + max(leading, 0); 13 px SF UI gives 15.311.
metrics :: proc(f: ^Face) -> (ascent, descent, leading: f32) {
	if f == nil || f.font == nil {
		return 0, 0, 0
	}
	return f32(CT.FontGetAscent(f.font)), f32(CT.FontGetDescent(f.font)), f32(CT.FontGetLeading(f.font))
}

// cf_string_copy copies a CFString into Odin memory. PostScript names are
// short; a fixed stack buffer keeps this allocation-free apart from the copy.
@(private = "file")
cf_string_copy :: proc(s: CF.StringRef, allocator := context.allocator) -> string {
	if s == nil {
		return ""
	}
	buf: [256]u8
	if !CF.StringGetCString(s, cstring(&buf[0]), CF.Index(len(buf)), CF.StringEncoding(CF.StringBuiltInEncodings.UTF8)) {
		return ""
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	return strings.clone(string(buf[:n]), allocator)
}

// postscript_name returns a caller-owned copy of the resolved face's
// PostScript name, for deterministic face-key and diagnostic assertions.
postscript_name :: proc(f: ^Face, allocator := context.allocator) -> string {
	if f == nil || f.font == nil {
		return ""
	}
	name := CT.FontCopyPostScriptName(f.font)
	if name == nil {
		return ""
	}
	defer CF.Release(CF.TypeRef(name))
	return cf_string_copy(name, allocator)
}

// face_for_postscript resolves (and caches) a face by CoreText PostScript name,
// which is how a CTLine run identifies its fallback face.
face_for_postscript :: proc(name: string, size_px: f32) -> (^Face, bool) {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	if name == "" || size_px <= 0 {
		return nil, false
	}
	size_q := u16(clamp(int(size_px * 4 + 0.5), 1, 0xFFFF))
	for i in 0 ..< g_postscript_count {
		n := &g_postscript[i]
		if n.name == name && n.size_q == size_q {
			return n.loaded ? &n.face : nil, n.loaded
		}
	}
	if g_postscript_count >= len(g_postscript) {
		return nil, false
	}
	n := &g_postscript[g_postscript_count]
	g_postscript_count += 1
	n.name = strings.clone(name)
	n.size_q = size_q
	cs := cf_string(name)
	if cs == nil {
		n.failed = true
		return nil, false
	}
	defer CF.Release(CF.TypeRef(cs))
	font := CT.FontCreateWithName(cs, CG.Float(size_q) / 4, nil)
	if font == nil {
		n.failed = true
		return nil, false
	}
	n.face = Face{font = font, size_px = f32(size_q) / 4}
	n.loaded = true
	return &n.face, true
}

// face_for_descriptor resolves (and caches) a face from a CoreText descriptor.
// The descriptor is retained by the cache; callers keep ownership of `descriptor`.
face_for_descriptor :: proc(descriptor: rawptr, size_px: f32) -> (^Face, bool) {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	d := CT.FontDescriptorRef(descriptor)
	if d == nil || size_px <= 0 {
		return nil, false
	}
	size_q := u16(clamp(int(size_px * 4 + 0.5), 1, 0xFFFF))
	for i in 0 ..< g_descriptor_count {
		n := &g_descriptor[i]
		if n.descriptor == d && n.size_q == size_q {
			return n.loaded ? &n.face : nil, n.loaded
		}
	}
	if g_descriptor_count >= len(g_descriptor) {
		return nil, false
	}
	n := &g_descriptor[g_descriptor_count]
	g_descriptor_count += 1
	n.descriptor = d
	n.size_q = size_q
	font := CT.FontCreateWithFontDescriptor(d, CG.Float(size_q) / 4, nil)
	if font == nil {
		n.descriptor = nil
		n.failed = true
		return nil, false
	}
	// The Face owns one retention; the cache keeps the raw key only.
	CF.Retain(CF.TypeRef(d))
	n.face = Face{font = font, descriptor = d, size_px = f32(size_q) / 4}
	n.loaded = true
	return &n.face, true
}

// shutdown releases every cached face. Safe to call twice.
shutdown :: proc() {
	sync.mutex_lock(&g_mutex)
	defer sync.mutex_unlock(&g_mutex)
	for i in 0 ..< g_named_count {
		if g_named[i].loaded {
			face_destroy(&g_named[i].face)
			g_named[i].loaded = false
		}
	}
	g_named_count = 0
	for i in 0 ..< g_system_count {
		if g_system[i].loaded {
			face_destroy(&g_system[i].face)
			g_system[i].loaded = false
		}
		if g_system[i].language != "" {
			delete(g_system[i].language)
			g_system[i].language = ""
		}
	}
	g_system_count = 0
	for i in 0 ..< g_postscript_count {
		if g_postscript[i].loaded {
			face_destroy(&g_postscript[i].face)
			g_postscript[i].loaded = false
		}
		if g_postscript[i].name != "" {
			delete(g_postscript[i].name)
			g_postscript[i].name = ""
		}
	}
	g_postscript_count = 0
	for i in 0 ..< g_descriptor_count {
		if g_descriptor[i].loaded {
			face_destroy(&g_descriptor[i].face)
			g_descriptor[i].loaded = false
		}
	}
	g_descriptor_count = 0
}

// describe is the debugging aid the Windows backend exposes too: one line per
// cached face, so a capture run can prove which files were loaded.
describe :: proc() -> string {
	return fmt.tprintf("coretext: %d file, %d system, %d postscript faces cached", g_named_count, g_system_count, g_postscript_count)
}

// ---------------------------------------------------------------- shaping
//

// ---------------------------------------------------------------- line shaping

// Line_Glyph is one glyph from a CoreText line. `cluster_utf16` is the
// CTLine string index; the shape layer converts it to a UTF-8 byte offset.
Line_Glyph :: struct {
	glyph:         u32,
	cluster_utf16: u32,
	x, y:          f32,
	advance:       f32,
	run:           u16,
}

// Line_Run names the run's resolved face and owns its descriptor. `first_glyph`
// is an index into Line.glyphs; the run's glyphs are contiguous.
Line_Run :: struct {
	name:        string, // caller-owned copy
	descriptor:  CT.FontDescriptorRef, // owned by Line_Shape
	first_glyph: u32,
	glyph_count: u32,
}

Line_Shape :: struct {
	glyphs:  []Line_Glyph,
	runs:    []Line_Run,
	width:   f32,
	ascent,
	descent,
	leading: f32,
}

// Feature bit positions shared with odui:text/shape. Neither package can
// import the other, so both spell this protocol explicitly.
FEATURE_NO_LIGATURES :: u8(1 << 0)
FEATURE_NO_KERNING :: u8(1 << 1)
FEATURE_TABULAR_NUMBERS :: u8(1 << 2)
FEATURE_SLASHED_ZERO :: u8(1 << 3)

// shape_line shapes one line odui already broke. `feature_bits` carries the
// requested OpenType toggles; CoreText applies ligatures through
// kCTLigatureAttributeName. Positions are run-relative baseline positions;
// advances are CoreText's.
shape_line :: proc(
	face: ^Face,
	text: string,
	allocator := context.allocator,
	feature_bits: u8 = 0,
	enable_ligatures: bool = true,
) -> (out: Line_Shape, ok: bool) {
	if face == nil || face.font == nil || text == "" {
		return {}, false
	}
	cs := cf_string(text)
	if cs == nil {
		return {}, false
	}
	defer CF.Release(CF.TypeRef(cs))

	// CoreText exposes ligatures through kCTLigatureAttributeName, which is the
	// one feature with a stable whole-line effect here. The other flags are
	// accepted by Shape_Style and the cache key but have no safe per-line
	// equivalent in this backend, so they leave shaping unchanged.
	font := face.font

	attrs := CF.DictionaryCreateMutable(nil, 3, nil, nil)
	if attrs == nil {
		return {}, false
	}
	defer safe_release(CF.TypeRef(attrs))
	CF.DictionarySetValue(attrs, rawptr(CT.kFontAttributeName), rawptr(font))
	// Ligature processing stays on unless the caller disables it; the shape
	// layer maps multi-byte clusters back to source bytes.
	ligatures: i32 = enable_ligatures && (feature_bits & FEATURE_NO_LIGATURES) == 0 ? 1 : 0
	lig := CF.NumberCreate(nil, .SInt32Type, &ligatures)
	if lig == nil {
		return {}, false
	}
	CF.DictionarySetValue(attrs, rawptr(CT.kLigatureAttributeName), rawptr(lig))
	defer safe_release(CF.TypeRef(lig))

	attr := CF.AttributedStringCreate(nil, cs, attrs)
	if attr == nil {
		return {}, false
	}
	defer CF.Release(CF.TypeRef(attr))
	line := CT.LineCreateWithAttributedString(attr)
	if line == nil {
		return {}, false
	}
	defer CF.Release(CF.TypeRef(line))

	glyphs := make([dynamic]Line_Glyph, 0, len(text), allocator)
	runs := make([dynamic]Line_Run, 0, 8, allocator)
	run_refs := CT.LineGetGlyphRuns(line)
	if run_refs == nil {
		return {}, false
	}
	width: f32 = 0
	for ri in 0 ..< int(CF.ArrayGetCount(run_refs)) {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(run_refs, CF.Index(ri)))
		if run == nil {
			continue
		}
		status := CT.RunGetStatus(run)
		if .RightToLeft in status || .NonMonotonic in status {
			// Phase 1 keeps visual order == source order; bidi/RTL lines use stb.
			line_destroy_impl(runs[:])
			return {}, false
		}
		count := int(CT.RunGetGlyphCount(run))
		if count <= 0 {
			continue
		}
		rglyphs := make([]CG.Glyph, count, context.temp_allocator)
		positions := make([]CG.Point, count, context.temp_allocator)
		advances := make([]CG.Size, count, context.temp_allocator)
		indices := make([]CF.Index, count, context.temp_allocator)
		rng := CF.Range{location = 0, length = CF.Index(count)}
		CT.RunGetGlyphs(run, rng, &rglyphs[0])
		CT.RunGetPositions(run, rng, &positions[0])
		CT.RunGetAdvances(run, rng, &advances[0])
		CT.RunGetStringIndices(run, rng, &indices[0])

		name := ""
		descriptor: CT.FontDescriptorRef
		run_attrs := CT.RunGetAttributes(run)
		if run_attrs != nil {
			rf := CT.FontRef(CF.DictionaryGetValue(run_attrs, rawptr(CT.kFontAttributeName)))
			if rf != nil {
				ps := CT.FontCopyPostScriptName(rf)
				if ps != nil {
					name = cf_string_copy(ps, allocator)
					CF.Release(CF.TypeRef(ps))
				}
				descriptor = CT.FontCopyFontDescriptor(rf)
			}
		}
		if name == "" {
			name = postscript_name(face, allocator)
		}
		if descriptor == nil && face.font != nil {
			descriptor = CT.FontCopyFontDescriptor(face.font)
		}
		run_index := u16(len(runs))
		append(&runs, Line_Run{name = name, descriptor = descriptor, first_glyph = u32(len(glyphs)), glyph_count = u32(count)})
		for i in 0 ..< count {
			append(&glyphs, Line_Glyph{
				glyph = u32(rglyphs[i]),
				cluster_utf16 = u32(indices[i]),
				x = f32(positions[i].x),
				y = f32(positions[i].y),
				advance = f32(advances[i].width),
				run = run_index,
			})
			width = max(width, f32(positions[i].x) + f32(advances[i].width))
		}
	}
	if len(glyphs) == 0 {
		line_destroy_impl(runs[:])
		return {}, false
	}
	// Cluster order must match source order; a RTL run can otherwise slip
	// through when glyph count happens to equal code-point count.
	prev_cluster: u32
	for g, i in glyphs {
		if i > 0 && g.cluster_utf16 < prev_cluster {
			line_destroy_impl(runs[:])
			return {}, false
		}
		prev_cluster = g.cluster_utf16
	}
	ascent, descent, leading := metrics(face)
	return Line_Shape{
		glyphs = glyphs[:],
		runs = runs[:],
		width = width,
		ascent = ascent,
		descent = descent,
		leading = leading,
	}, true
}

// release_descriptor releases one descriptor the shape layer took ownership of.
release_descriptor :: proc(descriptor: rawptr) {
	if descriptor != nil {
		CF.Release(CF.TypeRef(CT.FontDescriptorRef(descriptor)))
	}
}

// line_destroy releases the descriptors owned by a Line_Shape. The glyph and
// run arrays themselves belong to the caller's allocator.
line_destroy :: proc(line: ^Line_Shape) {
	line_destroy_impl(line.runs)
}

@(private = "file")
line_destroy_impl :: proc(runs: []Line_Run) {
	for &r in runs {
		if r.descriptor != nil {
			CF.Release(CF.TypeRef(r.descriptor))
			r.descriptor = nil
		}
	}
}
