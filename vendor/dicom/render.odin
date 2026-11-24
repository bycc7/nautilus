package dicom

import "core:encoding/endian"
import "core:math"

// T7: display transform. Decoding produces stored samples; this layer applies the DICOM
// display pipeline (bits-stored mask, sign extension, rescale, VOI window, MONOCHROME1
// inversion) so every consumer renders the same bytes.

Render_Options :: struct {
	center:       f64,
	width:        f64,
	valid_window: bool, // false -> min/max stretch over the frame
	invert:       bool,
	slope:        f64, // 0 means "no rescale"
	intercept:    f64,
}

// Reads one sample as stored (little-endian, as produced by pixel_decode).
@(private)
render_sample :: proc (src: []u8, index, bps: int) -> i64 {
	off := index * bps
	if off + bps > len(src) do return 0
	switch bps {
	case 1:
		return i64(src[off])
	case 2:
		return i64(u16(src[off]) | u16(src[off + 1]) << 8)
	case 4:
		return i64(u32(src[off]) | u32(src[off + 1]) << 8 | u32(src[off + 2]) << 16 | u32(src[off + 3]) << 24)
	}
	return 0
}

@(private)
render_normalize :: proc (raw: i64, info: Pixel_Info) -> f64 {
	v := raw
	if info.bits_stored > 0 && info.bits_stored < 64 {
		v &= i64((u64(1) << u32(info.bits_stored)) - 1)
		if info.signed {
			sign := i64(u64(1) << u32(info.bits_stored - 1))
			if v & sign != 0 do v -= i64(u64(1) << u32(info.bits_stored))
		}
	}
	return f64(v)
}

@(private)
render_map :: proc (v, center, width: f64) -> u8 {
	if width < 1 do return u8(255) if v > center else u8(0)
	y := ((v - (center - 0.5)) / (width - 1) + 0.5) * 255
	if y <= 0 do return 0
	if y >= 255 do return 255
	return u8(y + 0.5)
}

// Renders one MONOCHROME frame into 8-bit gray. `src` is a decoded frame (little-endian,
// interleaved); `dst` must hold rows*cols bytes.
render_gray8 :: proc (info: Pixel_Info, src: []u8, dst: []u8, opts: Render_Options) -> bool {
	pixels := info.rows * info.cols
	if pixels <= 0 || len(dst) < pixels do return false
	bps := info.bytes_per_sample

	// 1-bit samples stay bit-packed all the way out of the decoder (PS3.5 8.1.1, LSB first:
	// pixel i is bit (i & 7) of byte (i >> 3)). Reading them one byte per pixel used the
	// first eighth of the frame and left the rest black.
	packed1 := info.bits_allocated == 1
	sample_at :: #force_inline proc (src: []u8, i, bps: int, packed1: bool) -> i64 {
		if packed1 {
			b := i >> 3
			if b >= len(src) do return 0
			return i64((src[b] >> u32(i & 7)) & 1)
		}
		return render_sample(src, i, bps)
	}

	slope, intercept := 1.0, 0.0
	if opts.slope != 0 do slope = opts.slope
	intercept = opts.intercept

	center, width := opts.center, opts.width
	valid := opts.valid_window
	if !valid {
		lo, hi := math.INF_F64, -math.INF_F64
		for i in 0 ..< pixels {
			v := render_normalize(sample_at(src, i, bps, packed1), info) * slope + intercept
			if v < lo do lo = v
			if v > hi do hi = v
		}
		if hi <= lo {
			center, width = lo, 1
		} else {
			center, width = (lo + hi) / 2, hi - lo + 1
		}
	}

	for i in 0 ..< pixels {
		v := render_normalize(sample_at(src, i, bps, packed1), info) * slope + intercept
		y := render_map(v, center, width)
		if opts.invert do y = 255 - y
		dst[i] = y
	}
	return true
}

// Renders a colour frame. 8-bit samples pass through; wider samples are reduced by the same
// VOI window, applied per channel.
//
// YBR: PS3.5 lets a colour instance be stored as YCbCr. The JPEG family of
// transfer syntaxes always is (libjpeg's output colour space is YCbCr, and
// this decoder keeps it that way), and a native YBR_FULL / YBR_FULL_422
// instance says so in (0028,0004). The conversion belongs HERE, not in the
// decoder: one place, applied to every source of YCbCr.
//
// Skipping it is not a colour cast — the chroma bytes (0x80 near neutral)
// land in green and blue, so a dark image renders as a bright cyan-green
// frame with a collapsed red channel.
render_rgb8 :: proc (info: Pixel_Info, src: []u8, dst: []u8, opts: Render_Options) -> bool {
	pixels := info.rows * info.cols
	bps := info.bytes_per_sample
	if pixels <= 0 || len(dst) < pixels * 3 do return false

	// Only YBR_FULL / YBR_FULL_422 leave the decoder still in YCbCr. YBR_RCT and YBR_ICT
	// describe the JPEG 2000 codestream: the inverse multi-component transform (RCT for 5/3,
	// ICT for 9/7) is part of decoding, so those samples arrive as RGB. Converting them again
	// mapped a near-black RGB triple to (0, 135, 0) -- every J2K colour file in the clinical
	// corpus rendered with a green cast.
	ybr := info.photometric == .YBR_FULL_422 || info.photometric == .YBR_FULL

	// Native YBR_FULL_422 packs one CbCr pair per two pixels (two bytes per
	// pixel). Expand it first so the rest of the path sees one triple per
	// pixel.
	if ybr && info.subsampled_422 && bps == 1 {
		return render_expand_ybr422(src, dst, pixels, opts)
	}

	if bps == 1 && !opts.valid_window && opts.slope == 0 {
		if !ybr {
			copy(dst[:pixels * 3], src[:pixels * 3])
			return true
		}
		// YCbCr: convert without touching the window.
		for p in 0 ..< pixels {
			render_ybr_to_rgb(
				f64(src[p * 3 + 0]), f64(src[p * 3 + 1]), f64(src[p * 3 + 2]),
				&dst[p * 3 + 0], &dst[p * 3 + 1], &dst[p * 3 + 2])
		}
		return true
	}

	if ybr {
		// The VOI window is a LUMA window (PS3.3 C.11.2.1.2): it maps Y, and
		// the chroma passes through untouched. Applying it per channel — the
		// grey path below — rescales Cb/Cr toward the middle of the byte
		// range, so the matrix then produces saturated wrong colours from
		// what was a near-neutral frame.
		for p in 0 ..< pixels {
			y := render_window_luma(render_normalize(render_sample(src, p * 3 + 0, bps), info), opts)
			cb := render_normalize(render_sample(src, p * 3 + 1, bps), info)
			cr := render_normalize(render_sample(src, p * 3 + 2, bps), info)
			render_ybr_to_rgb(y, cb, cr,
				&dst[p * 3 + 0], &dst[p * 3 + 1], &dst[p * 3 + 2])
		}
		return true
	}

	for i in 0 ..< pixels * 3 {
		v := render_normalize(render_sample(src, i, bps), info)
		dst[i] = render_map(v, opts.center, opts.width) if opts.valid_window else u8(clamp(v, 0, 255))
	}
	return true
}

// render_ybr_to_rgb is the full-range BT.601 matrix DICOM specifies for
// YBR_FULL / YBR_FULL_422 (PS3.3 C.7.6.3.1.2), matching pydicom.
@(private)
render_ybr_to_rgb :: proc (y, cb_in, cr_in: f64, r, g, b: ^u8) {
	cb := cb_in - 128
	cr := cr_in - 128
	r^ = u8(clamp(y + 1.402 * cr + 0.5, 0, 255))
	g^ = u8(clamp(y - 0.344136 * cb - 0.714136 * cr + 0.5, 0, 255))
	b^ = u8(clamp(y + 1.772 * cb + 0.5, 0, 255))
}

// Applies the VOI window to one luma sample. The window is a luma window (PS3.3
// C.11.2.1.2), so the chroma channels never see it.
@(private)
render_window_luma :: proc (y: f64, opts: Render_Options) -> f64 {
	if opts.valid_window do return f64(render_map(y, opts.center, opts.width))
	return clamp(y, 0, 255)
}

// Expands native YBR_FULL_422 (two bytes per pixel: Y0 Y1 Cb Cr) to interleaved RGB using
// the full-range BT.601 matrix, matching what pydicom shows for the same file. `opts` carries
// the luma window: this layout used to skip it entirely, so `--window` was silently ignored
// for native 4:2:2 frames.
render_expand_ybr422 :: proc (src: []u8, dst: []u8, pixels: int, opts: Render_Options) -> bool {
	if pixels <= 0 || len(src) < pixels * 2 || len(dst) < pixels * 3 do return false
	i := 0
	for p := 0; p < pixels; p += 2 {
		y0 := f64(src[i])
		y1 := f64(src[i + 1])
		cb := f64(src[i + 2]) - 128
		cr := f64(src[i + 3]) - 128
		i += 4
		r := 1.402 * cr
		g := -0.344136 * cb - 0.714136 * cr
		b := 1.772 * cb
		for k in 0 ..< 2 {
			y := render_window_luma(y0 if k == 0 else y1, opts)
			dst[(p + k) * 3 + 0] = u8(clamp(y + r + 0.5, 0, 255))
			dst[(p + k) * 3 + 1] = u8(clamp(y + g + 0.5, 0, 255))
			dst[(p + k) * 3 + 2] = u8(clamp(y + b + 0.5, 0, 255))
		}
	}
	return true
}

// Palette lookup tables for PALETTE COLOR images, as slices into the document.
Palette :: struct {
	red, green, blue: []u8,
	entries:          int, // descriptor value 0
	first:            int, // descriptor value 1: first mapped pixel value
	entry_bytes:      int, // 1, 2 or 4 (16- and 32-bit LUTs are reduced to 8 bits)
	valid:            bool,
	owned:            bool, // channel tables were expanded onto the heap; call palette_destroy
	order:            endian.Byte_Order, // byte order of the entry tables and segment words
}

@(private)
palette_entry :: proc (data: []u8, index, entry_bytes: int, order: endian.Byte_Order) -> u8 {
	off := index * entry_bytes
	if off < 0 || off + entry_bytes > len(data) do return 0
	switch entry_bytes {
	case 1:
		return data[off]
	case 2:
		// The 8-bit display value is the high byte, so the byte order matters.
		v, _ := endian.get_u16(data[off:][:2], order)
		return u8(v >> 8)
	case 4:
		v, _ := endian.get_u32(data[off:][:4], order)
		return u8(v >> 24)
	}
	return 0
}

// PS3.3 C.7.6.3.1.6 segmented LUT: a stream of 16-bit words.
//   opcode 0 (discrete): `length`, then `length` values
//   opcode 1 (linear)  : `length`, then one end value; interpolate from the previous entry
//   opcode 2 (indirect): `length`, then a 32-bit element offset to another segment stream
// Interpolation rounds half-to-even, matching the reference implementation we verify against.
@(private)
round_half_even :: proc "contextless" (x: f64) -> f64 {
	f := math.floor(x)
	frac := x - f
	if frac > 0.5 do return f + 1
	if frac < 0.5 do return f
	return f if i64(f) % 2 == 0 else f + 1
}

@(private)
segmented_lut_expand :: proc(
	data: []u16,
	out: []u16,
	nr_segments: int,
	last_value: u16,
	has_last: bool,
) -> (
	n: int,
	ok: bool,
) {
	offset := 0
	segments_read := 0
	// `offset + 1` tolerates a trailing null word.
	for offset + 1 < len(data) {
		opcode := data[offset]
		length := int(data[offset + 1])
		offset += 2
		switch opcode {
		case 0:
			if offset + length > len(data) || n + length > len(out) do return n, false
			for k in 0 ..< length do out[n + k] = data[offset + k]
			n += length
			offset += length
		case 1:
			y0: f64
			if n > 0 {
				y0 = f64(out[n - 1])
			} else if has_last {
				y0 = f64(last_value)
			} else {
				return n, false // the first segment cannot be linear
			}
			if offset >= len(data) || n + length > len(out) do return n, false
			y1 := f64(data[offset])
			offset += 1
			if y0 == y1 {
				for k in 0 ..< length do out[n + k] = u16(y1)
			} else {
				step := (y1 - y0) / f64(length)
				for k in 0 ..< length {
					out[n + k] = u16(round_half_even(y0 + step * f64(k + 1)))
				}
			}
			n += length
		case 2:
			// `length` is a segment budget here, not an entry count, and the first segment
			// cannot be indirect.
			if n == 0 || offset + 1 >= len(data) do return n, false
			off := int(data[offset + 1]) << 16 | int(data[offset])
			offset += 2
			if off <= 0 || off >= len(data) do return n, false
			m, sok := segmented_lut_expand(data[off:], out[n:], length, out[n - 1], true)
			if !sok do return n, false
			n += m
		case:
			return n, false
		}
		segments_read += 1
		if nr_segments > 0 && segments_read == nr_segments do return n, true
	}
	return n, true
}

// Expands one channel of a segmented LUT into `entries` 16-bit values on the heap.
@(private)
segmented_channel :: proc(raw: []u8, entries: int, order: endian.Byte_Order) -> (bytes: []u8, ok: bool) {
	words := make([]u16, len(raw) / 2)
	defer delete(words)
	for i in 0 ..< len(words) {
		w, _ := endian.get_u16(raw[i * 2:][:2], order)
		words[i] = w
	}

	vals := make([]u16, entries)
	defer delete(vals)
	n, sok := segmented_lut_expand(words, vals, 0, 0, false)
	if !sok do return nil, false

	bytes = make([]u8, entries * 2)
	for i in 0 ..< entries {
		v := vals[i] if i < n else u16(0)
		endian.put_u16(bytes[i * 2:][:2], order, v)
	}
	return bytes, true
}

// Releases the channel tables when `palette_lut` had to expand them.
palette_destroy :: proc(p: ^Palette) {
	if !p.owned do return
	delete(p.red)
	delete(p.green)
	delete(p.blue)
	p^ = {}
}

palette_lut :: proc(doc: ^Document) -> (p: Palette) {
	descriptors: [3][3]int
	for tag, k in ([3]Tag{{0x0028, 0x1101}, {0x0028, 0x1102}, {0x0028, 0x1103}}) {
		de, ok := document_find(doc, tag)
		if !ok do return
		for j in 0 ..< 3 {
			u, uok := value_u64(doc, de, j)
			if !uok do return
			descriptors[k][j] = int(u)
		}
	}
	// (NumberOfEntries, FirstMappedPixelValue, BitsPerEntry); 0 is a legacy spelling of 16.
	// PS3.3 C.7.6.3.1.5: a NumberOfEntries of 0 spells 2^16, which is how a 16-bit LUT is
	// written. Normalise every descriptor before the consistency check below, otherwise the
	// normalised value disagrees with its own siblings.
	for k in 0 ..< 3 {
		if descriptors[k][0] == 0 && (descriptors[k][2] == 16 || descriptors[k][2] == 0) {
			descriptors[k][0] = 1 << 16
		}
	}
	entries := descriptors[0][0]
	first := descriptors[0][1]
	bits := descriptors[0][2]
	for k in 1 ..< 3 {
		if descriptors[k][0] != entries || descriptors[k][1] != first || descriptors[k][2] != bits do return
	}
	entry_bytes := 0
	switch bits {
	case 8:
		entry_bytes = 1
	case 16, 0:
		entry_bytes = 2
	case 32:
		entry_bytes = 4
	case:
		return
	}
	if entries <= 0 do return

	// Direct tables first (0028,1201..1203): they point into the document, no copy.
	direct := true
	for tag in ([3]Tag{{0x0028, 0x1201}, {0x0028, 0x1202}, {0x0028, 0x1203}}) {
		if _, ok := document_find(doc, tag); !ok {
			direct = false
			break
		}
	}
	if direct {
		for tag, k in ([3]Tag{{0x0028, 0x1201}, {0x0028, 0x1202}, {0x0028, 0x1203}}) {
			e, ok := document_find(doc, tag)
			if !ok do return
			v := document_value(doc, e)
			if len(v) < entries * entry_bytes do return
			switch k {
			case 0:
				p.red = v
			case 1:
				p.green = v
			case 2:
				p.blue = v
			}
		}
		p.entries, p.first, p.entry_bytes = entries, first, entry_bytes
		p.order = doc.ts.order
		p.valid = true
		return
	}

	// Segmented tables (0028,1221..1223) have to be expanded; the caller owns the result.
	chans: [3][]u8
	ok_all := true
	for tag, k in ([3]Tag{{0x0028, 0x1221}, {0x0028, 0x1222}, {0x0028, 0x1223}}) {
		e, found := document_find(doc, tag)
		if !found {
			ok_all = false
			break
		}
		chans[k], ok_all = segmented_channel(document_value(doc, e), entries, doc.ts.order)
		if !ok_all do break
	}
	if !ok_all {
		for c in chans do if c != nil do delete(c)
		return
	}
	p.red, p.green, p.blue = chans[0], chans[1], chans[2]
	p.entries, p.first, p.entry_bytes, p.owned, p.valid, p.order = entries, first, 2, true, true, doc.ts.order
	return
}

// Maps 8-bit palette indices to RGB. `dst` must hold pixels*3 bytes.
// `index_bytes` is the width of one palette index in the decoded frame: 1 for Bits Allocated 8,
// 2 for 16 (a LUT Descriptor of [0, 0, 16] means 65536 entries, which needs a 16-bit index).
// The decoded frame is little-endian by the time it gets here.
render_palette8 :: proc (p: Palette, src: []u8, dst: []u8, pixels: int, index_bytes: int) -> bool {
	if index_bytes != 1 && index_bytes != 2 do return false
	if !p.valid || len(src) < pixels * index_bytes || len(dst) < pixels * 3 do return false
	for i in 0 ..< pixels {
		raw := int(src[i]) if index_bytes == 1 else int(src[i * 2]) | int(src[i * 2 + 1]) << 8
		idx := raw - p.first
		if idx < 0 || idx >= p.entries {
			dst[i * 3 + 0] = 0
			dst[i * 3 + 1] = 0
			dst[i * 3 + 2] = 0
			continue
		}
		dst[i * 3 + 0] = palette_entry(p.red, idx, p.entry_bytes, p.order)
		dst[i * 3 + 1] = palette_entry(p.green, idx, p.entry_bytes, p.order)
		dst[i * 3 + 2] = palette_entry(p.blue, idx, p.entry_bytes, p.order)
	}
	return true
}

// Reads (0028,1050)/(0028,1051) when present; first value wins for multi-valued attributes.
dataset_window :: proc (doc: ^Document) -> (center, width: f64, ok: bool) {
	ce, cok := document_find(doc, Tag{0x0028, 0x1050})
	we, wok := document_find(doc, Tag{0x0028, 0x1051})
	if !cok || !wok do return 0, 0, false
	c, cparse := value_ds(doc, ce, 0)
	w, wparse := value_ds(doc, we, 0)
	if !cparse || !wparse do return 0, 0, false
	return c, w, true
}
