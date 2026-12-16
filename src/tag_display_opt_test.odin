package nautilus

import "core:testing"
import d "../vendor/dicom"

// ---------------------------------------------------------------------------
// A binary value must read as a byte count, not as mojibake.
//
// `text_utf8` salvages any high bytes into valid UTF-8, so an UN element of
// random pixels came out as a line of gibberish. Binary VRs are not text:
// they must never take the text path.

@(test)
binary_vr_is_never_treated_as_text :: proc(t: ^testing.T) {
	testing.expect(t, vr_is_binary(.OB))
	testing.expect(t, vr_is_binary(.OW))
	testing.expect(t, vr_is_binary(.OF))
	testing.expect(t, vr_is_binary(.OD))
	testing.expect(t, vr_is_binary(.OL))
	testing.expect(t, vr_is_binary(.OV))
	testing.expect(t, vr_is_binary(.UN))
	// Textual and numeric VRs are not binary.
	testing.expect(t, !vr_is_binary(.LO))
	testing.expect(t, !vr_is_binary(.US))
	testing.expect(t, !vr_is_binary(.SQ))
}

// ---------------------------------------------------------------------------
// Printable heuristic: a byte run only qualifies as text when it decodes
// cleanly and holds no control characters.

@(test)
printable_bytes_reject_random_payloads :: proc(t: ^testing.T) {
	// Real text passes.
	testing.expect(t, looks_like_text("SIGNA ARCHITECT"))
	testing.expect(t, looks_like_text("UIH_CT_DOM"))
	testing.expect(t, looks_like_text("阅片-定位片1"))
	// NUL padding alone is fine (DICOM pads with NUL/space).
	testing.expect(t, looks_like_text("ABC\x00\x00"))
	// Random high bytes that happen to form valid UTF-8 still fail: they
	// carry control characters.
	testing.expect(t, !looks_like_text("\x00\x01\x02\x03"))
	testing.expect(t, !looks_like_text("AB\x01CD"))
	// An invalid UTF-8 byte sequence is not text.
	testing.expect(t, !looks_like_text("\xFF\xFE\xFD"))
}

// ---------------------------------------------------------------------------
// The keyword column must not print "UnknownTag" for every private tag:
// those are private elements and should say so.

@(test)
private_tags_are_labelled_private :: proc(t: ^testing.T) {
	// Odd group = private per PS3.5.
	testing.expect(t, tag_is_private(0x00090010))
	testing.expect(t, tag_is_private(0x0011400D))
	testing.expect(t, tag_is_private(0x00633072))
	// Even groups are standard (0008 = identifying, 0028 = image pixel).
	testing.expect(t, !tag_is_private(0x00080005))
	testing.expect(t, !tag_is_private(0x00280010))
	// Group length and the meta group are even, hence standard.
	testing.expect(t, !tag_is_private(0x00020000))
}

@(test)
keyword_falls_back_to_a_private_marker :: proc(t: ^testing.T) {
	// A private tag with no dictionary entry gets a readable marker
	// instead of the misleading "UnknownTag".
	testing.expect_value(t, tag_keyword_or_private(0x00633072), "(Private)")
	// A known standard tag still resolves.
	testing.expect(t, tag_keyword_or_private(0x00280010) == "Rows")
}

// ---------------------------------------------------------------------------
// Display helpers the row painter uses.

@(test)
empty_values_get_a_visible_placeholder :: proc(t: ^testing.T) {
	// An empty cell reads as "the app failed to parse this"; a dim dash
	// reads as "this element is empty", which is the truth.
	testing.expect_value(t, display_value(""), "—")
	testing.expect_value(t, display_value("  "), "—")
	// Real values pass through untouched.
	testing.expect_value(t, display_value("711"), "711")
	testing.expect_value(t, display_value("<2 bytes>"), "<2 bytes>")
}

@(test)
sequence_rows_are_marked_for_the_painter :: proc(t: ^testing.T) {
	// A sequence row needs a disclosure affordance; the painter asks this
	// instead of re-deriving it from the VR string.
	testing.expect(t, row_shows_disclosure(Tag_Row{is_sequence = true, vr = "SQ"}))
	testing.expect(t, !row_shows_disclosure(Tag_Row{is_sequence = false, vr = "LO"}))
}

@(test)
vr_tone_groups_vrs_by_meaning :: proc(t: ^testing.T) {
	// Colour carries meaning: numbers, text, binary, sequence.
	testing.expect_value(t, vr_tone(.US), Vr_Tone.Numeric)
	testing.expect_value(t, vr_tone(.FD), Vr_Tone.Numeric)
	testing.expect_value(t, vr_tone(.LO), Vr_Tone.Text)
	testing.expect_value(t, vr_tone(.PN), Vr_Tone.Text)
	testing.expect_value(t, vr_tone(.OB), Vr_Tone.Binary)
	testing.expect_value(t, vr_tone(.UN), Vr_Tone.Binary)
	testing.expect_value(t, vr_tone(.SQ), Vr_Tone.Sequence)
}

// ---------------------------------------------------------------------------
// The column spec both the header and the rows lay out with. Absolute
// widths computed from `inspector_w` drifted from the real layout width
// (scaled panel vs unscaled number, scrollbar gutter, body padding), and
// cells with a declared width never constrained their text — keyword text
// ran straight over the value column. Flex weights distribute the parent's
// ACTUAL width, so there is nothing left to drift.

@(test)
tag_column_spec_is_sane :: proc(t: ^testing.T) {
	w, mins := tag_column_spec()

	testing.expect(t, w.tag > 0 && w.vr > 0 && w.keyword > 0 && w.value > 0)
	// VR is a two-letter code and the tag string is fixed-width hex: both
	// need floors so a narrow panel cannot crush them to nothing.
	testing.expect(t, mins.tag >= scl(62))
	testing.expect(t, mins.vr >= scl(22))
	// The two flexible columns have no floor: they ellipsize instead.
	testing.expect_value(t, mins.keyword, 0.0)
	testing.expect_value(t, mins.value, 0.0)
	// VALUE carries the long strings, so it must outweigh KEYWORD.
	testing.expect(t, w.value > w.keyword)
}

@(test)
divider_drag_works_in_scaled_pixels :: proc(t: ^testing.T) {
	// The drag delta arrives in scaled screen pixels; the stored width is
	// in unscaled units. Dividing by the scale keeps the divider under the
	// cursor instead of running 1.2x ahead of it.
	testing.expect_value(t,
		inspector_width_for_drag_scaled(300, -120, 1.2), 400.0)
	testing.expect_value(t,
		inspector_width_for_drag_scaled(300, 120, 1.2), 200.0)
	// Clamping still applies on both ends.
	testing.expect_value(t,
		inspector_width_for_drag_scaled(800, -600, 1.2), f32(MAX_INSPECTOR_W))
	testing.expect_value(t,
		inspector_width_for_drag_scaled(240, 240, 1.2), 200.0)
}

// ---------------------------------------------------------------------------
// Repeating-group keywords. Overlay (60xx) and curve (50xx) tags live in
// the dictionary under masked group keys, not exact ones: the keyword table
// was generated from the exact dictionary only, so every overlay tag read
// "UnknownTag" even though the parser resolved its VR fine.

@(test)
overlay_tags_resolve_their_keywords :: proc(t: ^testing.T) {
	// Group 6000 itself.
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x6000, element = 0x0010}), "OverlayRows")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x6000, element = 0x0011}), "OverlayColumns")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x6000, element = 0x0100}), "OverlayBitsAllocated")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x6000, element = 0x3000}), "OverlayData")
	// The overlay group repeats across 6000..601E; all planes share the
	// keyword set.
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x6002, element = 0x0010}), "OverlayRows")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x601E, element = 0x0010}), "OverlayRows")
}

@(test)
other_repeating_groups_resolve_too :: proc(t: ^testing.T) {
	// Curve group 5000-50FF.
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x5000, element = 0x3000}), "CurveData")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x5004, element = 0x0010}), "NumberOfPoints")
	// Element-level mask 0020,31xx.
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x0020, element = 0x3100}), "SourceImageIDs")
	// Digit mask 0028,04x0 (nth-order coefficients).
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x0028, element = 0x0410}), "RowsForNthOrderCoefficients")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x0028, element = 0x0822}), "NumberOfTables")
}

@(test)
exact_tags_still_resolve_first :: proc(t: ^testing.T) {
	// Standard tags keep coming from the exact table.
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x0028, element = 0x0010}), "Rows")
	testing.expect_value(t, d.tag_keyword(d.Tag{group = 0x7FE0, element = 0x0010}), "PixelData")
	// A tag no repeater covers and the exact table lacks stays unknown.
	testing.expect(t, d.tag_keyword(d.Tag{group = 0x0063, element = 0x3072}) != "OverlayData")
}

// ---------------------------------------------------------------------------
// The file-meta group (0002) must appear in the table. The parser keeps it
// in a separate span (`meta_span`), which extract_tag_rows never walked —
// so TransferSyntaxUID and friends were not "UnknownTag", they were absent.

@(test)
group_length_tags_get_a_real_label :: proc(t: ^testing.T) {
	// pydicom's dictionary has no gggg,0000 entries; without a fallback the
	// seven group-length rows in the corpus read "UnknownTag".
	testing.expect_value(t, tag_keyword_or_private(0x00080000), "GenericGroupLength")
	testing.expect_value(t, tag_keyword_or_private(0x7FE00000), "GenericGroupLength")
	// A dictionary tag still wins over the fallback.
	testing.expect(t, tag_keyword_or_private(0x00280010) == "Rows")
}

@(test)
meta_elements_resolve_keywords :: proc(t: ^testing.T) {
	// The meta keywords live in the exact table already; the fix is that
	// they must be reachable from the row extractor. Pin the lookups the
	// extractor will rely on.
	testing.expect_value(t, tag_keyword_or_private(0x00020010), "TransferSyntaxUID")
	testing.expect_value(t, tag_keyword_or_private(0x00020002), "MediaStorageSOPClassUID")
}

// ---------------------------------------------------------------------------
// Short binary values show their bytes, not a byte count.
//
// (0002,0001) OB FileMetaInformationVersion holds 00 01 — every DICOM dump
// tool prints "00\01" for it. The mojibake fix made ALL binary VRs read
// "<N bytes>", which is right for a 29 KB overlay and useless here.

@(test)
short_binary_values_render_as_hex_pairs :: proc(t: ^testing.T) {
	// The canonical file-meta version marker.
	testing.expect_value(t, format_binary_hex([]u8{0x00, 0x01}), "00\\01")
	// Uppercase hex, backslash separated, in file order.
	testing.expect_value(t, format_binary_hex([]u8{0x0F, 0xA5, 0x30}), "0F\\A5\\30")
	// Longer than the threshold stays a byte count (handled by the caller).
	testing.expect_value(t, format_binary_hex(make([]u8, 9)), "")
	// Empty renders nothing.
	testing.expect_value(t, format_binary_hex(nil), "")
}
