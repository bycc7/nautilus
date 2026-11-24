package nautilus

// Task 4 tests: the 16-bit 64K LUT must be byte-exact with
// dicom.render_gray8's per-pixel math across every combination that
// matters clinically, and must pack RGBA8 with opaque alpha.

import "core:os"
import "core:sync"
import "core:testing"
import d "../vendor/dicom"
import rl "../vendor/skald"
@(test)
lut_matches_render_gray8 :: proc(t: ^testing.T) {
	// 16-bit signed, 12 bits stored, rescale on, MONOCHROME1 invert,
	// explicit window — the nastiest common combination.
	info := d.Pixel_Info{
		rows = 4, cols = 4, samples = 1, frames = 1,
		bits_allocated = 16, bits_stored = 12, high_bit = 11,
		signed = true, bytes_per_sample = 2,
		photometric = .Monochrome1, frame_bytes = 4 * 4 * 2,
	}
	raw := make([]u8, 32)
	defer delete(raw)
	// Store biased values covering 0..3855 (masked to 12 bits by the
	// pipeline), so the signed/sign-extension and mask paths both run.
	for i in 0 ..< 16 {
		v := i * 257 + 2048
		raw[i * 2] = u8(v & 0xFF)
		raw[i * 2 + 1] = u8((v >> 8) & 0xFF)
	}
	combos := []d.Render_Options{
		{center = 40, width = 400, valid_window = true, slope = 1, intercept = -1024, invert = true},
		{center = -600, width = 1500, valid_window = true, slope = 1, intercept = -1024, invert = false},
		{center = 2048, width = 4096, valid_window = true, slope = 0, intercept = 0, invert = true}, // 8..12-bit unsigned, no rescale
		{center = 0.5, width = 0.5, valid_window = true, slope = 1, intercept = 0, invert = false},  // width<1 threshold branch
	}
	want := make([]u8, 16)
	defer delete(want)
	rgba := make([]u8, 16 * 4)
	defer delete(rgba)

	for opts in combos {
		if !d.render_gray8(info, raw, want, opts) {
			testing.fail_now(t, "render_gray8 refused opts")
		}

		lut := new(Lut64K)
		defer free(lut)
		build_lut(lut, info, opts)
		if !apply_lut_u16(lut, raw, rgba) {
			testing.fail_now(t, "apply_lut_u16 refused")
		}
		for p in 0 ..< 16 {
			testing.expectf(t, rgba[p * 4] == want[p],
				"px %d opts(center=%v width=%v inv=%v slope=%v icept=%v): LUT %v != gray8 %v",
				p, opts.center, opts.width, opts.invert, opts.slope, opts.intercept,
				rgba[p * 4], want[p])
			testing.expect_value(t, rgba[p * 4 + 1], want[p]) // G mirrors gray
			testing.expect_value(t, rgba[p * 4 + 2], want[p]) // B mirrors gray
			testing.expect_value(t, rgba[p * 4 + 3], u8(255)) // opaque alpha
		}
	}
}

@(test)
lut_auto_window_from_frame_stats :: proc(t: ^testing.T) {
	// 8-bit unsigned no-window case: auto window must equal what
	// render_gray8 computes internally (min/max stretch).
	info := d.Pixel_Info{
		rows = 4, cols = 4, samples = 1, frames = 1,
		bits_allocated = 8, bits_stored = 8, high_bit = 7,
		signed = false, bytes_per_sample = 1,
		photometric = .Monochrome2, frame_bytes = 16,
	}
	raw := []u8{10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140, 150, 200}

	auto := d.Render_Options{slope = 1}
	c, w := lut_auto_window(info, raw)
	auto.center, auto.width, auto.valid_window = c, w, true

	want := make([]u8, 16)
	defer delete(want)
	testing.expect(t, d.render_gray8(info, raw, want, auto))

	lut := new(Lut64K)
	defer free(lut)
	build_lut(lut, info, auto)
	rgba := make([]u8, 16 * 4)
	defer delete(rgba)
	testing.expect(t, apply_lut_u8(lut, raw, rgba))
	for p in 0 ..< 16 {
		testing.expectf(t, rgba[p * 4] == want[p], "auto px %d: %v != %v", p, rgba[p * 4], want[p])
	}
	// DICOM maps min to ~1 and max to ~254 (y = (i/(W-1)+0.5)*255 with
	// W = max-min+1); the LUT must reproduce that exactly, not the naive
	// 0/255 stretch.
	testing.expect_value(t, c, 105.0)
	testing.expect_value(t, w, 191.0)
	testing.expect(t, rgba[0] <= 1 && rgba[15 * 4] >= 254, "min/max near endpoints")
}

@(test)
reset_restores_default_viewport_state :: proc(t: ^testing.T) {
	// “重置” means back to the frame's initial display state — the same
	// defaults install_result lays down. It must undo rotate / flips /
	// zoom / pan as well as any window/level drag, not just the window.
	s: App_State
	s.status = .Ready
	s.viewports[0] = Viewport_Window{
		flip_h = true, flip_v = true, rotate = 2,
		zoom = 3, pan = {10, 20}, has_tex = true,
		window = {center = 500, width = 50, valid_window = true},
		default_window = {center = 40, width = 400, valid_window = true},
	}
	s.active_vp = 0
	window_apply_preset(&s, .Reset)
	vp := &s.viewports[0]
	testing.expect(t, !vp.flip_h && !vp.flip_v, "flips restored")
	testing.expect_value(t, vp.rotate, 0)
	testing.expect_value(t, vp.zoom, 1)
	testing.expect_value(t, vp.pan, [2]f32{0, 0})
	testing.expect_value(t, vp.window.center, 40.0)
	testing.expect_value(t, vp.window.width, 400.0)
	testing.expect_value(t, vp.has_tex, false)
}

@(test)
inspector_tab_switch_updates_active_tab :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	// g4-a: the right pane's tab strip must actually switch which
	// substrip is shown. Set_Inspector_Tab drives Inspector_State.active
	// via update; a bogus index is rejected.
	s: App_State
	s.inspector.open = true
	s.inspector.active_tab = .Tags

	s2, _ := update(s, Msg{kind = .Set_Inspector_Tab, row = int(Inspector_Tab.Diagnostics)})
	testing.expect_value(t, s2.inspector.active_tab, Inspector_Tab.Diagnostics)

	s3, _ := update(s2, Msg{kind = .Set_Inspector_Tab, row = int(Inspector_Tab.Tags)})
	testing.expect_value(t, s3.inspector.active_tab, Inspector_Tab.Tags)

	// Out-of-range must not clobber the active tab.
	s4, _ := update(s3, Msg{kind = .Set_Inspector_Tab, row = 99})
	testing.expect_value(t, s4.inspector.active_tab, Inspector_Tab.Tags)
}

@(test)
orient_rgba_agrees_with_pointer_mapping :: proc(t: ^testing.T) {
	// The painter uploads an oriented texture; canvas_point_to_image is
	// the contract the probe and measurement math already assumes. Every
	// displayed pixel of orient_rgba's output must be the source pixel
	// the pointer map reports at that position, across all 16
	// orientation combinations, on a non-square image so a silent
	// transpose error cannot pass.
	w, h := 4, 3
	src := make([]u8, w * h * 4)
	defer delete(src)
	for i in 0 ..< w * h {
		src[i * 4] = u8(i) // unique gray per source pixel
		src[i * 4 + 3] = 255
	}

	bools := []bool{false, true}
	for rotate in 0 ..< 4 {
		for fh in bools {
			for fv in bools {
				out, ow, oh := orient_rgba(src, w, h, rotate, fh, fv, context.temp_allocator)
				testing.expectf(t, ow == (rotate % 2 == 1 ? h : w) && oh == (rotate % 2 == 1 ? w : h),
					"rotate %d fh %v fv %v: got %dx%d", rotate, fh, fv, ow, oh)

				vp := Viewport_Window{img_w = w, img_h = h, rotate = rotate, flip_h = fh, flip_v = fv, zoom = 1}
				// Exact-aspect bounds: the contain fit is the identity.
				bounds := rl.Rect{x = 0, y = 0, w = f32(ow) * 10, h = f32(oh) * 10}
				for dy in 0 ..< oh {
					for dx in 0 ..< ow {
						pt := [2]f32{(f32(dx) + 0.5) * 10, (f32(dy) + 0.5) * 10}
						ix, iy, ok := canvas_point_to_image(&vp, bounds, pt)
						testing.expectf(t, ok, "rotate %d fh %v fv %v: (%d,%d) outside", rotate, fh, fv, dx, dy)
						if !ok do continue
						want := src[(iy * w + ix) * 4]
						got := out[(dy * ow + dx) * 4]
						testing.expectf(t, got == want,
							"rotate %d fh %v fv %v: displayed (%d,%d) is %v, pointer map says src (%d,%d) = %v",
							rotate, fh, fv, dx, dy, got, ix, iy, want)
						testing.expectf(t, out[(dy * ow + dx) * 4 + 3] == 255,
							"rotate %d fh %v fv %v: alpha lost at (%d,%d)", rotate, fh, fv, dx, dy)
					}
				}
			}
		}
	}
}

@(test)
lut_auto_window_includes_the_rescale :: proc(t: ^testing.T) {
	// A Secondary Capture commonly carries RescaleSlope/Intercept and NO
	// WindowCenter/Width. The auto window must run over the RESCALED values,
	// exactly as render_gray8 does. Taking the raw range put the window on
	// stored numbers the intercept had shifted thousands of units away, so
	// every sample mapped to the same byte — the reported black SC series.
	info := d.Pixel_Info{
		rows = 4, cols = 4, samples = 1, frames = 1,
		bits_allocated = 16, bits_stored = 16, high_bit = 15,
		signed = false, bytes_per_sample = 2,
		photometric = .Monochrome2, frame_bytes = 4 * 4 * 2,
	}
	raw := make([]u8, 32)
	defer delete(raw)
	for i in 0 ..< 16 {
		v := u16(i * 47) // raw 0..705
		raw[i * 2] = u8(v & 0xFF)
		raw[i * 2 + 1] = u8(v >> 8)
	}

	// The intercept moves the data far from zero: raw 0..705 -> -4000..-3295.
	c, w := lut_auto_window(info, raw, 1, -4000)
	testing.expectf(t, w > 1, "the auto window must span the rescaled range, width %v", w)
	testing.expectf(t, c < -3000 && c > -4100,
		"the auto window must be centred on the rescaled values, centre %v", c)

	auto := d.Render_Options{slope = 1, intercept = -4000, center = c, width = w,
		valid_window = true, invert = false}

	want := make([]u8, 16)
	defer delete(want)
	testing.expect(t, d.render_gray8(info, raw, want, auto))

	lut := new(Lut64K)
	defer free(lut)
	build_lut(lut, info, auto)
	rgba := make([]u8, 16 * 4)
	defer delete(rgba)
	testing.expect(t, apply_lut_u16(lut, raw, rgba))

	lo, hi := u8(255), u8(0)
	for p in 0 ..< 16 {
		testing.expectf(t, rgba[p * 4] == want[p],
			"pixel %d: LUT %d != reference %d", p, rgba[p * 4], want[p])
		if rgba[p * 4] < lo do lo = rgba[p * 4]
		if rgba[p * 4] > hi do hi = rgba[p * 4]
	}
	// The whole point: the frame must not collapse to one value.
	testing.expectf(t, int(hi) - int(lo) >= 8,
		"the rescaled auto window must not render flat, range %d..%d", lo, hi)
}

// A JPEG Baseline colour instance stores YCbCr, not RGB. The decoder
// deliberately leaves it in YCbCr (libjpeg's output colour space), so the
// render layer owes the BT.601 conversion. Without it the picture is not
// merely off-colour — the chroma bytes land in the red channel and the image
// reads as a dark, wrong-coloured frame.
//
// Reference values are pydicom's `pixel_array` for the same file (frame 0,
// top-left 2x2 = [3,0,5], [15,9,19]).
@(test)
jpeg_ybr_frame_renders_as_rgb :: proc(t: ^testing.T) {
	path := "D:/Odin/corpus_ext/examples_ybr_color.dcm"
	if !os.exists(path) do return // sample corpus is not part of the repo

	frame, err := load_frame_cpu(path)
	if frame == nil {
		testing.expectf(t, false, "load failed: %s", err)
		return
	}
	defer free_uncached_frame(frame)

	testing.expect_value(t, frame.info.photometric, d.Photometric.YBR_FULL_422)

	pixels := frame.info.rows * frame.info.cols
	rgba := make([]u8, pixels * 4, context.allocator)
	defer delete(rgba)
	testing.expectf(t, frame_to_rgba(frame, frame.window, rgba), "render failed")

	// Top-left pixel: pydicom says (3, 0, 5).
	testing.expectf(t, abs(int(rgba[0]) - 3) <= 8,
		"R of the first pixel must follow the YCbCr matrix, got %d (want ~3)", rgba[0])
	testing.expectf(t, abs(int(rgba[1]) - 0) <= 8,
		"G of the first pixel, got %d (want ~0)", rgba[1])
	testing.expectf(t, abs(int(rgba[2]) - 5) <= 8,
		"B of the first pixel, got %d (want ~5)", rgba[2])

	// The frame is dark and nearly neutral; treating YCbCr as RGB left the
	// green/blue channels around 170 while red collapsed.
	sum_r, sum_g, sum_b: u64
	for i in 0 ..< pixels {
		sum_r += u64(rgba[i * 4 + 0])
		sum_g += u64(rgba[i * 4 + 1])
		sum_b += u64(rgba[i * 4 + 2])
	}
	mr := f64(sum_r) / f64(pixels)
	mg := f64(sum_g) / f64(pixels)
	mb := f64(sum_b) / f64(pixels)
	testing.expectf(t, mr < 60 && mg < 60 && mb < 60,
		"a dark frame must stay dark: mean RGB = %.0f/%.0f/%.0f", mr, mg, mb)
	testing.expectf(t, abs(mr - mg) < 30 && abs(mg - mb) < 30,
		"channels must stay close on a near-neutral frame: %.0f/%.0f/%.0f", mr, mg, mb)

	// The auto window for a colour frame must come from LUMA alone. Scanning
	// every byte mixes the chroma (0x80-ish) into the range and pulls the
	// window toward the middle of the byte range, which brightens a dark
	// frame into a grey wash.
	testing.expectf(t, frame.window.center < 128,
		"the auto window must follow luma, not the chroma bytes: C=%.0f W=%.0f",
		frame.window.center, frame.window.width)
}

// The texture upload demands exactly w*h*4 bytes. `frame_to_rgba` is handed
// a buffer sized from the RAW byte count, which for a 3-sample frame is three
// times the pixel count — so the identity orientation must trim to the image
// size. Returning the caller's slice whole failed Skald's size check with
// "size mismatch (w=100 h=100, 120000 bytes given)" and the frame never
// reached the GPU: a black colour image over a correct CPU render.
@(test)
orient_identity_returns_exactly_the_image :: proc(t: ^testing.T) {
	// A 3-sample frame's render buffer: 3x the pixels, as the viewport
	// allocates it.
	w, h := 4, 3
	big := make([]u8, w * h * 3 * 4, context.allocator)
	defer delete(big)
	for i in 0 ..< len(big) do big[i] = u8(i & 0xFF)

	tex, ow, oh := orient_rgba(big, w, h, 0, false, false, context.temp_allocator)
	testing.expect_value(t, ow, w)
	testing.expect_value(t, oh, h)
	testing.expectf(t, len(tex) == w * h * 4,
		"the upload buffer must be exactly w*h*4, got %d for %dx%d", len(tex), w, h)

	// A rotated orientation allocates its own buffer; it must be exact too.
	tex2, ow2, oh2 := orient_rgba(big, w, h, 1, false, false, context.temp_allocator)
	testing.expect_value(t, ow2, h)
	testing.expect_value(t, oh2, w)
	testing.expectf(t, len(tex2) == ow2 * oh2 * 4,
		"a rotated buffer must be exactly w*h*4, got %d for %dx%d", len(tex2), ow2, oh2)
}

// 1-bit samples are packed LSB-first (PS3.5 8.1.1): pixel i is bit (i & 7) of byte (i >> 3).
// Reading them MSB-first mirrors every run of eight pixels, which no flat area reveals.
@(test)
unpack_bits_1_reads_lsb_first :: proc(t: ^testing.T) {
	dst: [17]u8
	n := unpack_bits_1(dst[:], []u8{0x01, 0x80, 0xFF})
	testing.expect_value(t, n, 17)
	testing.expect_value(t, dst[0], 1) // bit 0 of 0x01
	testing.expect_value(t, dst[7], 0)
	testing.expect_value(t, dst[8], 0) // bit 0 of 0x80
	testing.expect_value(t, dst[15], 1) // bit 7 of 0x80
	testing.expect_value(t, dst[16], 1) // bit 0 of 0xFF

	// A frame stops at its own pixel count: 510x510 ends four bits into its last byte.
	short: [12]u8
	n2 := unpack_bits_1(short[:], []u8{0xF0, 0xFF})
	testing.expect_value(t, n2, 12)
	testing.expect_value(t, short[3], 0)
	testing.expect_value(t, short[4], 1)
	testing.expect_value(t, short[11], 1)
}

@(private)
render_frame_0 :: proc(t: ^testing.T, path: string) -> (rgba: []u8, info: d.Pixel_Info, ok: bool) {
	frame, err := load_frame_cpu(path)
	if frame == nil {
		testing.expectf(t, false, "load failed: %s", err)
		return nil, {}, false
	}
	defer free_uncached_frame(frame)
	rgba = make([]u8, frame.info.rows * frame.info.cols * 4, context.allocator)
	if !frame_to_rgba(frame, frame.window, rgba) {
		testing.expectf(t, false, "render refused")
		delete(rgba)
		return nil, {}, false
	}
	return rgba, frame.info, true
}

@(private)
palette_expect :: proc(t: ^testing.T, rgba: []u8, first: [3]u8, sums: [3]u64) {
	for c in 0 ..< 3 {
		testing.expectf(t, rgba[c] == first[c],
			"channel %d of the first pixel: got %d, want %d", c, rgba[c], first[c])
	}
	total: [3]u64
	for i in 0 ..< len(rgba) / 4 {
		for c in 0 ..< 3 do total[c] += u64(rgba[i * 4 + c])
	}
	for c in 0 ..< 3 {
		testing.expectf(t, total[c] == sums[c],
			"sum of channel %d over the frame: got %d, want %d", c, total[c], sums[c])
	}
}

// Reference values are pydicom's `pixel_array` for the same file: 36,233 set bits, whose
// column indices sum to 7,187,611 and whose row indices sum to 8,657,351. A mirrored unpack
// keeps the count and moves the bits, so the sums are what catch it.
@(test)
one_bit_frame_matches_pydicom :: proc(t: ^testing.T) {
	path := "D:/Odin/corpus_ext/liver_1frame.dcm"
	if !os.exists(path) do return // sample corpus is not part of the repo

	rgba, info, ok := render_frame_0(t, path)
	if !ok do return
	defer delete(rgba)

	count: int
	sum_cols, sum_rows: u64
	for i in 0 ..< info.rows * info.cols {
		if rgba[i * 4] == 255 {
			count += 1
			sum_cols += u64(i % info.cols)
			sum_rows += u64(i / info.cols)
		}
	}
	testing.expect_value(t, count, 36233)
	testing.expect_value(t, sum_cols, u64(7187611))
	testing.expect_value(t, sum_rows, u64(8657351))
}

// Reference values are pydicom's `apply_color_lut` for the same file, high byte of each
// 16-bit entry: the first pixel is (37, 62, 94) and the channel sums are 4,695,020 /
// 5,866,509 / 7,356,886. An 8-bit index into a 256-entry direct table.
@(test)
eight_bit_palette_matches_pydicom :: proc(t: ^testing.T) {
	path := "D:/Odin/corpus_ext/OBXXXX1A.dcm"
	if !os.exists(path) do return // sample corpus is not part of the repo

	rgba, _, ok := render_frame_0(t, path)
	if !ok do return
	defer delete(rgba)
	palette_expect(t, rgba, {37, 62, 94}, {4695020, 5866509, 7356886})
}

// Same reference. This one is a 16-bit index into a segmented palette whose descriptor reads
// [0, 0, 16]; the high-byte shortcut that stood in for the index width matched 16.5% of
// the pixels. First pixel (40, 45, 65), channel sums 8,740,802 / 9,080,272 / 9,581,902.
@(test)
sixteen_bit_segmented_palette_matches_pydicom :: proc(t: ^testing.T) {
	path := "D:/Odin/corpus_ext/gdcm-US-ALOKA-16.dcm"
	if !os.exists(path) do return // sample corpus is not part of the repo

	rgba, _, ok := render_frame_0(t, path)
	if !ok do return
	defer delete(rgba)
	palette_expect(t, rgba, {40, 45, 65}, {8740802, 9080272, 9581902})
}
