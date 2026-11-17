package nautilus

import "core:testing"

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
