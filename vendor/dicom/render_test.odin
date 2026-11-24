package dicom

import "core:testing"

@(private)
render_info :: proc (rows, cols, samples, bits: int) -> Pixel_Info {
	return Pixel_Info{rows = rows, cols = cols, samples = samples, frames = 1,
		bits_allocated = bits, bits_stored = bits, high_bit = bits - 1,
		bytes_per_sample = bits / 8, frame_bytes = rows * cols * samples * (bits / 8), native = true}
}

@(test)
test_render_gray8_window :: proc (t: ^testing.T) {
	values := [4]u16{0, 33, 66, 100}
	src: [8]u8
	for v, i in values {
		src[i * 2] = u8(v)
		src[i * 2 + 1] = u8(v >> 8)
	}
	dst: [4]u8
	ok := render_gray8(render_info(1, 4, 1, 16), src[:], dst[:], Render_Options{center = 50, width = 100, valid_window = true})
	testing.expect(t, ok)
	testing.expect(t, dst == [4]u8{0, 85, 170, 255})
}

@(test)
test_render_gray8_minmax_stretch :: proc (t: ^testing.T) {
	values := [4]u16{0, 33, 66, 100}
	src: [8]u8
	for v, i in values {
		src[i * 2] = u8(v)
		src[i * 2 + 1] = u8(v >> 8)
	}
	dst: [4]u8
	ok := render_gray8(render_info(1, 4, 1, 16), src[:], dst[:], Render_Options{})
	testing.expect(t, ok)
	testing.expect(t, dst == [4]u8{1, 85, 170, 255})
}

@(test)
test_render_gray8_bits_stored_sign_and_invert :: proc (t: ^testing.T) {
	// 12 bits stored in 16: 0x0FFF is -1 as a signed 12-bit sample.
	src := [2]u8{0xFF, 0x0F}
	dst: [1]u8
	info := render_info(1, 1, 1, 16)
	info.bits_stored = 12
	info.high_bit = 11
	info.signed = true
	opts := Render_Options{center = 0, width = 4096, valid_window = true}
	testing.expect(t, render_gray8(info, src[:], dst[:], opts))
	testing.expect_value(t, dst[0], u8(127))

	opts.invert = true
	testing.expect(t, render_gray8(info, src[:], dst[:], opts))
	testing.expect_value(t, dst[0], u8(128))
}

@(test)
test_render_gray8_rescale :: proc (t: ^testing.T) {
	// Stored 0..3, slope 2, intercept -4 -> -4..2, window C=-1 W=6.
	values := [4]u16{0, 1, 2, 3}
	src: [8]u8
	for v, i in values {
		src[i * 2] = u8(v)
		src[i * 2 + 1] = u8(v >> 8)
	}
	dst: [4]u8
	ok := render_gray8(render_info(1, 4, 1, 16), src[:], dst[:],
		Render_Options{center = -1, width = 6, valid_window = true, slope = 2, intercept = -4})
	testing.expect(t, ok)
	// v: -4,-2,0,2 -> y: 0 ; 0.4*255=102 ; 0.8*255=204 ; clamped 255
	testing.expect(t, dst == [4]u8{0, 102, 204, 255})
}

@(test)
test_render_rgb8_passthrough :: proc (t: ^testing.T) {
	src := [6]u8{1, 2, 3, 4, 5, 6}
	dst: [6]u8
	testing.expect(t, render_rgb8(render_info(1, 2, 3, 8), src[:], dst[:], Render_Options{}))
	testing.expect(t, dst == src)
}

@(test)
test_render_ybr422_expand_neutral_chroma :: proc (t: ^testing.T) {
	// Y0=100 Y1=100, Cb=Cr=128 -> both pixels are (100,100,100).
	src := [4]u8{100, 100, 128, 128}
	dst: [6]u8
	testing.expect(t, render_expand_ybr422(src[:], dst[:], 2, Render_Options{}))
	testing.expect(t, dst == [6]u8{100, 100, 100, 100, 100, 100})
}

@(test)
test_render_palette_lut :: proc (t: ^testing.T) {
	buf := init_dicom_preamble("1.2.840.10008.1.2.1")
	defer delete(buf)
	desc: [6]u8 // US, 3 values: 4 entries, first mapped value 0, 8 bits per entry
	desc[0] = 4 // entries
	desc[4] = 8 // bits per entry
	add_binary_elem(&buf, Tag{0x0028, 0x1101}, "US", desc[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1102}, "US", desc[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1103}, "US", desc[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1201}, "OW", []u8{10, 20, 30, 40}, .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1202}, "OW", []u8{11, 21, 31, 41}, .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1203}, "OW", []u8{12, 22, 32, 42}, .Little)

	doc: Document
	document_init(&doc)
	defer document_destroy(&doc)
	testing.expect_value(t, document_parse_buffer(&doc, buf[:]), Parse_Error.None)

	p := palette_lut(&doc)
	testing.expect(t, p.valid)
	testing.expect_value(t, p.entries, 4)
	testing.expect_value(t, p.entry_bytes, 1)
	testing.expect_value(t, len(p.red), 4)

	dst: [6]u8
	testing.expect(t, render_palette8(p, []u8{2, 0}, dst[:], 2, 1))
	testing.expect(t, dst == [6]u8{30, 31, 32, 10, 11, 12})
}

// PS3.3 C.7.6.3.1.6: segmented LUTs are expanded from an opcode stream. Stream for each
// channel: discrete segment of 2 entries (0x6400, 0x6F00), then a linear segment of 2 entries
// ending at 0x7D00 -> 0x7600, 0x7D00. The 8-bit display value is the high byte.
@(test)
test_render_palette_segmented :: proc (t: ^testing.T) {
	buf := init_dicom_preamble("1.2.840.10008.1.2.1")
	defer delete(buf)
	desc: [6]u8 // US: 4 entries, first mapped value 0, 16 bits per entry
	desc[0] = 4
	desc[4] = 16
	add_binary_elem(&buf, Tag{0x0028, 0x1101}, "US", desc[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1102}, "US", desc[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1103}, "US", desc[:], .Little)

	words := [7]u16{0, 2, 0x6400, 0x6F00, 1, 2, 0x7D00}
	stream: [14]u8
	for w, i in words {
		stream[i * 2 + 0] = u8(w)
		stream[i * 2 + 1] = u8(w >> 8)
	}
	add_binary_elem(&buf, Tag{0x0028, 0x1221}, "OW", stream[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1222}, "OW", stream[:], .Little)
	add_binary_elem(&buf, Tag{0x0028, 0x1223}, "OW", stream[:], .Little)

	doc: Document
	document_init(&doc)
	defer document_destroy(&doc)
	testing.expect_value(t, document_parse_buffer(&doc, buf[:]), Parse_Error.None)

	p := palette_lut(&doc)
	defer palette_destroy(&p)
	testing.expect(t, p.valid)
	testing.expect_value(t, p.entries, 4)
	testing.expect_value(t, p.entry_bytes, 2)

	dst: [12]u8
	testing.expect(t, render_palette8(p, []u8{0, 1, 2, 3}, dst[:], 4, 1))
	testing.expectf(t, dst[0] == 100 && dst[3] == 111 && dst[6] == 118 && dst[9] == 125,
		"interpolated high bytes must be 100,111,118,125, got %v", dst)
}

// Bits Allocated 16 means a two-byte palette index (a 65536-entry LUT is legal).
@(test)
test_render_palette_16bit_index :: proc (t: ^testing.T) {
	p := Palette{
		red   = []u8{10, 20, 30},
		green = []u8{11, 21, 31},
		blue  = []u8{12, 22, 32},
		entries = 3,
		first = 0,
		entry_bytes = 1,
		valid = true,
	}
	dst: [6]u8
	// Little-endian indices: 1 then 0.
	testing.expect(t, render_palette8(p, []u8{1, 0, 0, 0}, dst[:], 2, 2))
	testing.expect(t, dst == [6]u8{20, 21, 22, 10, 11, 12})
}

@(test)
test_render_dataset_window :: proc (t: ^testing.T) {
	buf := init_dicom_preamble("1.2.840.10008.1.2.1")
	defer delete(buf)
	add_text_elem(&buf, Tag{0x0028, 0x1050}, "DS", "50 ", .Little)
	add_text_elem(&buf, Tag{0x0028, 0x1051}, "DS", "100 ", .Little)

	doc: Document
	document_init(&doc)
	defer document_destroy(&doc)
	testing.expect_value(t, document_parse_buffer(&doc, buf[:]), Parse_Error.None)
	c, w, ok := dataset_window(&doc)
	testing.expect(t, ok)
	testing.expect_value(t, c, f64(50))
	testing.expect_value(t, w, f64(100))
}

// A colour frame whose samples are YCbCr must come out as RGB. The decoder
// deliberately leaves YCbCr alone (libjpeg's output colour space), so
// `render_rgb8` owes the BT.601 conversion for every YBR photometric value.
//
// Skipping it is not a colour cast: the chroma bytes sit near 0x80, so a
// near-neutral dark frame renders as a bright cyan-green image with a
// collapsed red channel.
@(test)
test_render_rgb8_converts_ybr_to_rgb :: proc (t: ^testing.T) {
	// Y=0, Cb=Cr=128 (neutral, black). BT.601: R=G=B=0.
	src := [3]u8{0, 128, 128}
	dst: [3]u8
	info := render_info(1, 1, 3, 8)
	info.photometric = .YBR_FULL_422
	testing.expect(t, render_rgb8(info, src[:], dst[:], Render_Options{}))
	testing.expectf(t, dst == [3]u8{0, 0, 0},
		"neutral chroma at Y=0 must be black, got %v", dst)

	// A pure red pixel: Y=76, Cb=85, Cr=255 -> (255, 0, 0) +- rounding.
	src2 := [3]u8{76, 85, 255}
	dst2: [3]u8
	testing.expect(t, render_rgb8(info, src2[:], dst2[:], Render_Options{}))
	testing.expectf(t, dst2[0] > 240 && dst2[1] < 20 && dst2[2] < 20,
		"Y=76 Cb=85 Cr=255 must be red, got %v", dst2)

	// RGB is untouched: no matrix for a frame that says RGB.
	src3 := [3]u8{1, 2, 3}
	dst3: [3]u8
	info_rgb := render_info(1, 1, 3, 8)
	info_rgb.photometric = .RGB
	testing.expect(t, render_rgb8(info_rgb, src3[:], dst3[:], Render_Options{}))
	testing.expect(t, dst3 == src3)
}

// YBR_RCT / YBR_ICT name the JPEG 2000 codestream, not the decoded samples: the inverse
// multi-component transform runs inside decoding, so those arrive as RGB. A second YBR->RGB
// pass mapped the near-black RGB triple (0, 0, 0) to (0, 135, 0) -- every J2K colour file in
// the clinical corpus rendered with a green cast before this was fixed.
@(test)
test_render_rgb8_j2k_colour_is_already_rgb :: proc (t: ^testing.T) {
	for pi in ([]Photometric{.YBR_ICT, .YBR_RCT}) {
		info := render_info(1, 1, 3, 8)
		info.photometric = pi

		// Black must stay black. Interpreted as YCbCr, Cb=Cr=0 is a strong blue shift and the
		// matrix produces a bright green.
		src := [3]u8{0, 0, 0}
		dst: [3]u8
		testing.expect(t, render_rgb8(info, src[:], dst[:], Render_Options{}))
		testing.expectf(t, dst == [3]u8{0, 0, 0}, "%v black must stay black, got %v", pi, dst)

		// Arbitrary RGB passes through untouched.
		src2 := [3]u8{200, 101, 53}
		dst2: [3]u8
		testing.expect(t, render_rgb8(info, src2[:], dst2[:], Render_Options{}))
		testing.expectf(t, dst2 == src2, "%v RGB must pass through, got %v != %v", pi, dst2, src2)
	}
}

// The VOI window is a LUMA window (PS3.3 C.11.2.1.2). Applying it to Cb/Cr
// rescales the chroma toward mid-range, so the matrix then invents colour
// that was never in the frame.
@(test)
test_render_rgb8_ybr_window_touches_only_luma :: proc (t: ^testing.T) {
	// Two neutral pixels, Y=0 and Y=100, chroma neutral.
	src := [6]u8{0, 128, 128, 100, 128, 128}
	dst: [6]u8
	info := render_info(1, 2, 3, 8)
	info.photometric = .YBR_FULL

	// A window that maps Y=0..100 onto 0..255.
	opts := Render_Options{center = 50, width = 101, valid_window = true}
	testing.expect(t, render_rgb8(info, src[:], dst[:], opts))

	// Neutral chroma must stay neutral: R == G == B for both pixels.
	for p in 0 ..< 2 {
		r, g, b := dst[p * 3 + 0], dst[p * 3 + 1], dst[p * 3 + 2]
		testing.expectf(t, r == g && g == b,
			"neutral chroma must stay grey after windowing, pixel %d = %d/%d/%d", p, r, g, b)
	}
	testing.expectf(t, dst[0] < 10, "Y=0 must map dark, got %d", dst[0])
	testing.expectf(t, dst[3] > 245, "Y=100 must map bright, got %d", dst[3])
}

// Native YBR_FULL_422 packs one CbCr pair per two pixels. Expanding it must
// produce one RGB triple per pixel, not treat the packed bytes as triples.
@(test)
test_render_rgb8_native_422_expands :: proc (t: ^testing.T) {
	src := [4]u8{100, 100, 128, 128} // two neutral pixels at Y=100
	dst: [6]u8
	info := render_info(1, 2, 3, 8)
	info.photometric = .YBR_FULL_422
	info.subsampled_422 = true
	info.frame_bytes = 4

	testing.expect(t, render_rgb8(info, src[:], dst[:], Render_Options{}))
	testing.expectf(t, dst == [6]u8{100, 100, 100, 100, 100, 100},
		"neutral 4:2:2 must expand to grey, got %v", dst)
}
