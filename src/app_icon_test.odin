package nautilus

// The icon is a generated table plus a decoder. The decoder is the part that
// can be wrong — a short or over-long run list silently shifts every pixel —
// so it is proven against the table's own contract rather than eyeballed.

import "core:testing"

@(test)
icon_runs_cover_every_pixel_exactly :: proc(t: ^testing.T) {
	total := 0
	for r in APP_ICON_RUNS {
		testing.expectf(t, r[1] > 0, "a run of length 0 is meaningless")
		total += int(r[1])
	}
	testing.expectf(t, total == APP_ICON_SIZE * APP_ICON_SIZE,
		"runs cover %d pixels, the icon holds %d", total, APP_ICON_SIZE * APP_ICON_SIZE)
}

@(test)
icon_decode_produces_straight_rgba :: proc(t: ^testing.T) {
	rgba, ok := app_icon_rgba()
	defer delete(rgba)
	testing.expectf(t, ok, "decode failed")
	testing.expectf(t, len(rgba) == APP_ICON_SIZE * APP_ICON_SIZE * 4,
		"decoded %d bytes, want %d", len(rgba), APP_ICON_SIZE * APP_ICON_SIZE * 4)

	// Colour is constant, alpha varies: every pixel carries the artwork RGB.
	for i := 0; i < len(rgba); i += 4 {
		testing.expectf(t, rgba[i] == APP_ICON_RGB[0] && rgba[i + 1] == APP_ICON_RGB[1] &&
			rgba[i + 2] == APP_ICON_RGB[2],
			"pixel %d has colour %v, want %v", i / 4, rgba[i:i + 3], APP_ICON_RGB)
	}

	// The artwork is opaque in its interior and empty in its corners: a
	// decoder that shifted the run list would break this.
	corner := rgba[3]
	testing.expectf(t, corner == 0, "the top-left corner must be transparent, got %d", corner)

	opaque := 0
	for i := 3; i < len(rgba); i += 4 do if rgba[i] > 200 do opaque += 1
	testing.expectf(t, opaque > APP_ICON_SIZE * APP_ICON_SIZE / 10,
		"the glyph must cover a meaningful area, %d opaque pixels", opaque)
}
