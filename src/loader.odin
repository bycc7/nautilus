package nautilus

// Task 6 (M1): the CPU half of "open one file and get pixels".
//
// `load_frame_cpu` is the whole path short of the GPU upload: open the
// file, extract pixel metadata + VOI/rescale/spacing, decode frame 0,
// and run it through the 64K LUT into an RGBA8 buffer. It touches no
// renderer state, which is what makes `--self-test` able to
// exercise the real code instead of a parallel implementation.

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import d "../vendor/dicom"

TAG_RESCALE_SLOPE :: d.Tag{0x0028, 0x1053}
TAG_RESCALE_INTERCEPT :: d.Tag{0x0028, 0x1052}
TAG_WINDOW_CENTER :: d.Tag{0x0028, 0x1050}
TAG_WINDOW_WIDTH :: d.Tag{0x0028, 0x1051}
TAG_PIXEL_SPACING :: d.Tag{0x0028, 0x0030}

// dataset_window reads the stored VOI + rescale from the document.
// `valid_window` is false when the dataset carries no WindowCenter /
// WindowWidth, i.e. the caller must derive one from frame statistics.
dataset_window :: proc(doc: ^d.Document, info: d.Pixel_Info) -> d.Render_Options {
	opts: d.Render_Options
	if e, ok := d.document_find(doc, TAG_RESCALE_SLOPE); ok {
		if v, vok := d.value_ds(doc, e); vok {
			opts.slope = v
			opts.valid_window = opts.valid_window // intercept supplies the rest
		}
	}
	if e, ok := d.document_find(doc, TAG_RESCALE_INTERCEPT); ok {
		if v, vok := d.value_ds(doc, e); vok {
			opts.intercept = v
		}
	}
	e_c, ok_c := d.document_find(doc, TAG_WINDOW_CENTER)
	e_w, ok_w := d.document_find(doc, TAG_WINDOW_WIDTH)
	if ok_c && ok_w {
		c, cok := d.value_ds(doc, e_c)
		w, wok := d.value_ds(doc, e_w)
		if cok && wok {
			opts.center = c
			opts.width = w
			opts.valid_window = true
		}
	}
	opts.invert = info.photometric == .Monochrome1
	return opts
}

TAG_IMAGER_PIXEL_SPACING :: d.Tag{0x0018, 0x1164}

frame_spacing :: proc(doc: ^d.Document) -> (spacing: [2]f64, kind: Spacing_Kind) {
	if e, found := d.document_find(doc, TAG_PIXEL_SPACING); found {
		r, rok := d.value_ds(doc, e, 0)
		c, cok := d.value_ds(doc, e, 1)
		if rok && cok && r > 0 && c > 0 do return {r, c}, .Pixel_Spacing
	}
	if e, found := d.document_find(doc, TAG_IMAGER_PIXEL_SPACING); found {
		r, rok := d.value_ds(doc, e, 0)
		c, cok := d.value_ds(doc, e, 1)
		if rok && cok && r > 0 && c > 0 do return {r, c}, .Imager_Spacing
	}
	return {}, .None
}

// load_frame_cpu runs the full open → decode → LUT path for one file and
// returns a heap-owned Cached_Frame. `ctx` is only used for the frame's
// stable key string. Returns nil plus a message on failure.
load_frame_cpu :: proc(file: string) -> (frame: ^Cached_Frame, err: string) {
	doc: d.Document
	d.document_init(&doc)
	defer d.document_destroy(&doc)

	// Full parse: pixel_info needs the PixelData element itself, and
	// stop_before_tag stops *before* it. odin-dcm parses a 690-file study
	// in 110 ms, so a single file's parse does not need early stopping.
	if perr := d.document_open_file(&doc, file); perr != .None {
		return nil, fmt.aprintf("open failed: %v", perr)
	}
	return frame_from_document(&doc, file)
}

// load_frame_and_scan is the single-file worker. It opens once and uses the same
// document for the displayed frame and for the sidebar's one-file tree, so the
// interactive path does not parse the file twice.
load_frame_and_scan :: proc(path: string) -> (frame: ^Cached_Frame, entry: Scan_Result, err: string) {
	doc: d.Document
	d.document_init(&doc)
	defer d.document_destroy(&doc)

	if perr := d.document_open_file(&doc, path); perr != .None {
		return nil, {}, fmt.aprintf("open failed: %v", perr)
	}
	entry = scan_fields(&doc, path)
	if !entry.ok {
		scan_result_free(&entry)
		return nil, {}, "no image geometry"
	}
	frame, err = frame_from_document(&doc, path)
	if frame == nil {
		scan_result_free(&entry)
		return nil, {}, err
	}
	return frame, entry, ""
}

// load_frame_bytes is the same pipeline for data that never touched the
// disk: the remote viewer receives a .dcm over HTTP and decodes it from
// the buffer. `key` is the synthetic Frame_Key path the caller wants the
// cache to file it under.
load_frame_bytes :: proc(data: []u8, key: string) -> (frame: ^Cached_Frame, err: string) {
	doc: d.Document
	d.document_init(&doc)
	defer d.document_destroy(&doc)

	if perr := d.document_parse_buffer(&doc, data); perr != .None {
		return nil, fmt.aprintf("parse failed: %v", perr)
	}
	f, ferr := frame_from_document(&doc, key)
	if f == nil do return nil, ferr
	// The bytes are the only way back to this instance's elements: the key is
	// synthetic, so the tag inspector cannot re-open it from disk. Keep a copy
	// (the caller frees its buffer as soon as this returns).
	f.source = make([]u8, len(data))
	copy(f.source, data)
	return f, ferr
}

// frame_from_document is the shared tail: pixel info → decode → 1-bit
// unpack → window → palette → spacing. Both entry points end here, which is
// what makes a remote frame indistinguishable from a local one downstream.
frame_from_document :: proc(doc: ^d.Document, key: string) -> (frame: ^Cached_Frame, err: string) {
	info, ierr := d.pixel_info(doc)
	if ierr != .None {
		return nil, fmt.aprintf("pixel_info failed: %v", ierr)
	}
	if info.frame_bytes <= 0 || info.frames <= 0 {
		return nil, fmt.aprintf("no decodable frame")
	}

	sw_decode := init_stopwatch()
	raw := make([]u8, info.frame_bytes)
	written, derr := d.pixel_decode_frame(doc, 0, raw)
	if derr != .None || written != info.frame_bytes {
		delete(raw)
		return nil, fmt.aprintf("decode failed: %v (%d/%d bytes)", derr, written, info.frame_bytes)
	}

	// 1-bit native data stays packed (PS3.5 8.1.1). Expand it to one byte per pixel here,
	// so the LUT path and the inspector's probe both see ordinary 8-bit samples. The
	// reference renderers unpack a packed frame themselves.
	if info.bits_allocated == 1 {
		unpacked := make([]u8, info.rows * info.cols)
		unpack_bits_1(unpacked, raw)
		delete(raw)
		raw = unpacked
		info.bits_allocated = 8
		info.bits_stored = 1
		info.bytes_per_sample = 1
		info.frame_bytes = len(unpacked)
	}

	opts := dataset_window(doc, info)
	if !opts.valid_window {
		// The auto window must see the rescaled values, or an SC carrying
		// RescaleSlope/Intercept but no VOI windows against raw stored
		// numbers and renders flat.
		c, w := lut_auto_window(info, raw, opts.slope, opts.intercept)
		opts.center, opts.width = c, w
		opts.valid_window = true
	}

	f := new(Cached_Frame)
	f.key = Frame_Key{file = strings.clone(key), frame = 0}
	f.info = info
	f.raw = raw
	f.rescale = Rescale{slope = opts.slope, intercept = opts.intercept, valid = opts.slope != 0}
	f.window = opts
	f.decode_ms = elapsed_ms(&sw_decode)
	// A palette's direct tables point into the document's mmap, which document_destroy
	// unmaps, and a segmented palette is allocated by palette_lut itself. Either way the
	// frame owns a heap copy, and the cache frees it.
	if info.photometric == .Palette_Color {
		pal := d.palette_lut(doc)
		if pal.valid {
			defer d.palette_destroy(&pal)
			f.palette = heap_palette(pal)
		}
	}

	if sp, skind := frame_spacing(doc); skind != .None {
		f.pixel_spacing = sp
		f.has_spacing = true
		f.spacing_kind = skind
	}
	return f, ""
}

// frame_to_rgba renders a cached frame into RGBA8 `dst` (rows*cols*4).
//
// MONOCHROME 8/16-bit takes the 64K LUT fast path. Everything else —
// RGB, YBR, palette, 32-bit — falls back to odin-dcm's reference
// renderers per spec §4.3, so a colour file still displays.
frame_to_rgba :: proc(f: ^Cached_Frame, opts: d.Render_Options, dst: []u8) -> bool {
	info := f.info
	pixels := info.rows * info.cols
	if pixels <= 0 || len(dst) < pixels * 4 do return false

	#partial switch info.photometric {
	case .Monochrome1, .Monochrome2:
		if info.samples == 1 && info.bytes_per_sample <= 2 {
			lut := new(Lut64K)
			defer free(lut)
			build_lut(lut, info, opts)
			return apply_lut(lut, info, f.raw, dst)
		}
	}

	// Reference path: render into a 3-byte RGB buffer, then expand.
	rgb := make([]u8, pixels * 3, context.temp_allocator)
	ok := false
	#partial switch info.photometric {
	case .Palette_Color:
		// render_palette8 reads each index at the frame's own width, 8 or 16 bits.
		ok = d.render_palette8(f.palette, f.raw, rgb, pixels, info.bytes_per_sample)
	case:
		if info.samples >= 3 {
			ok = d.render_rgb8(info, f.raw, rgb, opts)
		} else {
			// 32-bit monochrome: render_gray8 handles the width.
			ok = d.render_gray8(info, f.raw, rgb[:pixels], opts)
		}
	}
	if !ok do return false

	for i in 0 ..< pixels {
		dst[i * 4 + 0] = rgb[i * 3 + 0]
		dst[i * 4 + 1] = rgb[i * 3 + 1]
		dst[i * 4 + 2] = rgb[i * 3 + 2]
		dst[i * 4 + 3] = 255
	}
	return true
}

// frame_bytes_gray16 copies a cached frame's raw 16-bit monochrome samples
// into `dst` for the odui `.External_Gray16` upload path. Accepted only for
// the format the shader windowing understands natively: photometric
// Monochrome1/2, one sample per pixel, 16 bits allocated AND stored, 2 bytes
// per sample. MONOCHROME1 is inverted per sample while copying (u16 bitwise
// NOT), which is the data-plane pre-inversion the GPU path needs instead of a
// shader invert bit. Little-endian byte pairs are kept as-is. Rotation and
// flips stay out of this proc: orient_gray16 applies them on the upload
// buffer, exactly like orient_rgba does for the CPU-LUT path. Any other
// format returns ok=false and the caller falls back to the RGBA path.
frame_bytes_gray16 :: proc(f: ^Cached_Frame, vp: ^Viewport_Window, dst: []u8) -> (w, h: int, ok: bool) {
	info := f.info
	w, ok = info.cols, false
	h = info.rows
	if info.samples != 1 || info.bytes_per_sample != 2 do return
	if info.bits_allocated != 16 || info.bits_stored != 16 do return
	if info.photometric != .Monochrome1 && info.photometric != .Monochrome2 do return
	n := w * h
	if n <= 0 || len(dst) < n * 2 do return

	invert := info.photometric == .Monochrome1
	src := ([^]u16)(raw_data(f.raw))
	out := ([^]u16)(raw_data(dst))
	if invert {
		for i in 0 ..< n do out[i] = ~src[i]
	} else {
		for i in 0 ..< n do out[i] = src[i]
	}
	return w, h, true
}

// orient_gray16 is orient_rgba's 16-bit sample counterpart: produces the
// displayed (rotated + flipped) version of a mapped Gray16 frame for the
// texture upload, matching canvas_point_to_image exactly (the same transform
// matrix, applied at sample granularity). `negate` bit-inverts every sample
// (65535-v) — the data-plane negation the invert toggle needs, since the
// Gray16 shader's ext params are only [width, center] with no invert bit:
// negating the samples is a true ramp reversal, where mirroring only the
// window centre would merely shift the window. Identity orientation without
// negation returns `src` itself — no copy, no allocation; negation always
// copies, even at identity orientation.
orient_gray16 :: proc(
	src:    []u8,
	w, h:   int,
	rotate: int,
	flip_h, flip_v: bool,
	negate := false,
	allocator := context.allocator,
) -> (out: []u8, ow: int, oh: int) {
	rotated := rotate == 1 || rotate == 3
	ow = rotated ? h : w
	oh = rotated ? w : h
	need := ow * oh * 2
	if rotate == 0 && !flip_h && !flip_v && !negate {
		return src[:min(len(src), need)], w, h
	}
	out = make([]u8, need, allocator)
	s := ([^]u16)(raw_data(src))
	o := ([^]u16)(raw_data(out))
	for dy in 0 ..< oh {
		dv := (f32(dy) + 0.5) / f32(oh)
		for dx in 0 ..< ow {
			u, v := (f32(dx) + 0.5) / f32(ow), dv
			switch rotate {
			case 1: u, v = v, 1 - u
			case 2: u, v = 1 - u, 1 - v
			case 3: u, v = 1 - v, u
			case:
			}
			if flip_h do u = 1 - u
			if flip_v do v = 1 - v
			ix := clamp(int(u * f32(w)), 0, w - 1)
			iy := clamp(int(v * f32(h)), 0, h - 1)
			sv := s[iy * w + ix]
			o[dy * ow + dx] = negate ? ~sv : sv
		}
	}
	return out, ow, oh
}
