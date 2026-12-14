package odui_gpu

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"

// §4.1: the 128-byte primitive is defined in core (types.odin) as the single
// source of truth; this package re-exports it so GPU code reads naturally.
import odui_core "odui:core"

UI_Primitive :: odui_core.UI_Primitive
Prim_Kind :: odui_core.Prim_Kind
Draw_Batch :: odui_core.Draw_Batch
Scene :: odui_core.Scene
Window :: odui_core.Window
Render_Backend :: odui_core.Render_Backend

// §4.2: deterministic batching keys. The 6-slot external SRV window is part of
// the batch key; the atlas slice is not (a slice change costs a UV change, not
// a new draw) — but a *page* swap inside the atlas does close the batch, which
// the atlas reports through `atlas_generation`.
MAX_EXTERNAL_SRV :: 6

Batch_Key :: struct {
	external_srvs: [MAX_EXTERNAL_SRV]rawptr,
	count:         u16,
	atlas_generation: u32,
}

// batch_key_of derives the batching key of a primitive stream prefix.
batch_key_of :: proc(b: ^Draw_Batch, atlas_generation: u32) -> Batch_Key {
	k := Batch_Key{atlas_generation = atlas_generation}
	k.count = b.ext_srv_count
	for i in 0 ..< int(b.ext_srv_count) {
		k.external_srvs[i] = b.external_srvs[i]
	}
	return k
}

// srv_slot_in returns the t2..t7 slot for `srv` in `b`, or -1 when absent and
// the window is full (§4.2: a 7th distinct texture closes the batch).
srv_slot_in :: proc(b: ^Draw_Batch, srv: rawptr) -> int {
	for i in 0 ..< int(b.ext_srv_count) {
		if b.external_srvs[i] == srv {
			return i
		}
	}
	if b.ext_srv_count < MAX_EXTERNAL_SRV {
		b.external_srvs[b.ext_srv_count] = srv
		b.ext_srv_count += 1
		return int(b.ext_srv_count - 1)
	}
	return -1
}

// §4.1 per-kind extension params. Pure functions so the mapping is testable
// without a device.
gray16_window_map :: proc(value: f32, window_width, window_center: f32, invert: bool) -> f32 {
	lo := window_center - window_width * 0.5
	hi := window_center + window_width * 0.5
	v := clamp((value - lo) / max(hi - lo, 1e-6), 0, 1)
	return invert ? 1 - v : v
}

// srgb_encode/decode are the exact sRGB transfer functions; the Gray16 path
// maps to a display value and the shader decodes it before writing (§4.1).
srgb_decode :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

srgb_encode :: proc(c: f32) -> f32 {
	return c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1.0 / 2.4) - 0.055
}

// glyph_gamma_exp is §4.3's contrast-dependent exponent. Frozen constants:
// 1.45 for light-on-dark, 0.74 for dark-on-light.
glyph_gamma_exp :: proc(fg_lum, bg_lum: f32) -> f32 {
	contrast := fg_lum - clamp(bg_lum, 0, 1)
	if contrast >= 0 {
		return 1.0 + 0.45 * contrast
	}
	return 1.0 - 0.26 * -contrast
}
