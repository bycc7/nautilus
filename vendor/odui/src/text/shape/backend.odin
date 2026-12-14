package odui_shape

import "core:os"

// S1 text-backend interface. No backend is selected by this file yet: S2 adds
// CoreText and S4 DirectWrite. The shape must keep face selection, glyph ids,
// metrics and rasterization on one backend (spec D1/D2/D3); mixing stb glyphs
// with CoreText raster is explicitly not allowed.

TEXT_BACKEND_ENV :: "ODUI_TEXT_BACKEND"

Face_Key :: struct {
	family:   string, // "" = the platform's system UI face
	weight:   u16,    // 400/500/600/700
	optical:  u16,    // 0 = by size; or an explicit optical size
	italic:   bool,
	language: string,
}

// Font_Feature mirrors odui:core's Font_Features. The shape package cannot
// import odui:core (core imports shape for Shaped_Glyph), so the enum order and
// u8 backing match core's type exactly and core converts with transmute.
Font_Feature :: enum u8 { No_Ligatures, No_Kerning, Tabular_Numbers, Slashed_Zero }
Font_Features :: distinct bit_set[Font_Feature; u8]

// Feature bit positions shared with the native backends. Those packages cannot
// import shape either, so both sides spell the same protocol.
FEATURE_BIT_NO_LIGATURES :: u8(1 << 0)
FEATURE_BIT_NO_KERNING :: u8(1 << 1)
FEATURE_BIT_TABULAR_NUMBERS :: u8(1 << 2)
FEATURE_BIT_SLASHED_ZERO :: u8(1 << 3)

// feature_bits flattens a feature set for the backend `feature_bits` argument.
feature_bits :: proc(features: Font_Features) -> u8 {
	bits: u8
	if .No_Ligatures in features {
		bits |= FEATURE_BIT_NO_LIGATURES
	}
	if .No_Kerning in features {
		bits |= FEATURE_BIT_NO_KERNING
	}
	if .Tabular_Numbers in features {
		bits |= FEATURE_BIT_TABULAR_NUMBERS
	}
	if .Slashed_Zero in features {
		bits |= FEATURE_BIT_SLASHED_ZERO
	}
	return bits
}

Shape_Style :: struct {
	face:     Face_Key,
	size_dip: f32,
	// letter_spacing is physical px added after every glyph advance. Layout,
	// measurement and emission read the adjusted advances, so they agree.
	letter_spacing: f32,
	features:       Font_Features,
}

// Face_Handle is native (CTFontRef / IDWriteFontFace*). It is opaque to layout.
Face_Handle :: distinct rawptr

Glyph_Raster :: struct {
	width, height, stride: int,
	pixels:                []u8, // 8-bit coverage
	x_off, y_off, advance: f32,
}

Shaped_Line :: struct {
	glyphs:    []Shaped_Glyph, // frame-arena lifetime
	ascent,
	descent,
	leading:   f32,
	direction: Text_Direction,
}

Text_Backend_Kind :: enum u8 { Stb, CoreText, DirectWrite }

Text_Backend :: struct {
	kind:         Text_Backend_Kind,
	face_for:     proc(style: Shape_Style) -> (Face_Handle, bool),
	// shape_line receives one line already broken by odui (spec D3); it must not
	// run a typesetter/line layout. ligatures stay off in phase 1.
	shape_line:   proc(style: Shape_Style, text: string) -> Shaped_Line,
	metrics:      proc(face: Face_Handle, size_dip: f32) -> (ascent, descent, leading: f32),
	rasterize:    proc(face: Face_Handle, glyph: u32, size_px: f32, subpx: int) -> (Glyph_Raster, bool),
	// Optional phase 2: native break opportunities. odui owns breaks in S1/S2.
	break_opportunities: proc(style: Shape_Style, text: string, out: []u32) -> int,
}

// text_backend_from_name parses the process switch. "native" maps to the
// platform's backend but does not itself enable it; S2/S4 check availability.
text_backend_from_name :: proc(name: string) -> (Text_Backend_Kind, bool) {
	switch name {
	case "":
		// Native is the default on macOS and Windows. Initialization probes
		// availability and falls back to stb when the native stack is absent.
		when ODIN_OS == .Darwin {
			return .CoreText, true
		} else when ODIN_OS == .Windows {
			return .DirectWrite, true
		} else {
			return .Stb, true
		}
	case "stb":
		return .Stb, true
	case "coretext":
		return .CoreText, true
	case "dwrite":
		return .DirectWrite, true
	case "native":
		when ODIN_OS == .Darwin {
			return .CoreText, true
		} else when ODIN_OS == .Windows {
			return .DirectWrite, true
		} else {
			return .Stb, false
		}
	}
	return .Stb, false
}

// text_backend_from_env records the process switch at font-system init. An
// unset value uses the platform default (native on macOS); the legacy
// ODUI_NATIVE_TEXT=1 still selects the native raster track.
text_backend_from_env :: proc() -> Text_Backend_Kind {
	name, found := os.lookup_env(TEXT_BACKEND_ENV, context.allocator)
	if found {
		defer delete(name)
		if kind, ok := text_backend_from_name(name); ok {
			return kind
		}
		return .Stb
	}
	legacy := os.get_env("ODUI_NATIVE_TEXT", context.temp_allocator)
	if legacy == "1" || legacy == "true" {
		when ODIN_OS == .Darwin {
			return .CoreText
		} else when ODIN_OS == .Windows {
			return .DirectWrite
		}
	}
	kind, _ := text_backend_from_name("")
	return kind
}

// Font weights use CSS-style values; 0 means the regular body weight.
DEFAULT_WEIGHT :: 400

// macOS system UI optical sizing switches from Text to Display around 20 px.
// Storing the derived value makes the choice explicit in the face key.
OPTICAL_TEXT :: 17
OPTICAL_DISPLAY :: 28

optical_size_for :: proc(size_px: f32) -> u16 {
	return size_px < 20 ? OPTICAL_TEXT : OPTICAL_DISPLAY
}

// effective_style fills the defaults a caller may omit: weight 400 and the
// size-appropriate optical size.
effective_style :: proc(style: Shape_Style, size_px: f32) -> Shape_Style {
	out := style
	if out.face.weight == 0 {
		out.face.weight = DEFAULT_WEIGHT
	}
	if out.face.optical == 0 {
		out.face.optical = optical_size_for(size_px)
	}
	return out
}

// face_key_hash is the stable part of Shape_Cache_Key for style selection.
// Strings are hashed, not stored, so a frame-arena family cannot dangle.
face_key_hash :: proc(key: Face_Key) -> u64 {
	h := u64(0xcbf29ce484222325)
	for b in transmute([]u8)key.family {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	h = (h ~ u64(key.weight)) * 0x100000001b3
	h = (h ~ u64(key.optical)) * 0x100000001b3
	h = (h ~ u64(key.italic ? 1 : 0)) * 0x100000001b3
	for b in transmute([]u8)key.language {
		h = (h ~ u64(b)) * 0x100000001b3
	}
	return h
}
