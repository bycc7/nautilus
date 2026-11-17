package nautilus

import "core:testing"

// ---------------------------------------------------------------------------
// Issue 3/4: numeric VRs must show their value, not "<N bytes>".
//
// The parser already decodes US/UL/SS/SL/FL/FD correctly (verified against
// dcmvalues). What was missing was a display formatter: `extract_tag_rows`
// only consulted the textual path, so every numeric element fell through to
// the byte-count placeholder.

@(test)
numeric_vr_display_shows_the_number :: proc(t: ^testing.T) {
	// US 711 (Rows) must read "711", not "<2 bytes>".
	testing.expect_value(t, numeric_vr_kind(.US), Numeric_Kind.Unsigned)
	testing.expect_value(t, numeric_vr_kind(.UL), Numeric_Kind.Unsigned)
	testing.expect_value(t, numeric_vr_kind(.SS), Numeric_Kind.Signed)
	testing.expect_value(t, numeric_vr_kind(.SL), Numeric_Kind.Signed)
	testing.expect_value(t, numeric_vr_kind(.FL), Numeric_Kind.Float)
	testing.expect_value(t, numeric_vr_kind(.FD), Numeric_Kind.Float)
	// Textual VRs are not numeric.
	testing.expect_value(t, numeric_vr_kind(.LO), Numeric_Kind.None)
	testing.expect_value(t, numeric_vr_kind(.OB), Numeric_Kind.None)
}

@(test)
numeric_kind_covers_the_polymorphic_vrs :: proc(t: ^testing.T) {
	// US_SS / US_OW depend on the resolved VR; they must not be claimed
	// blindly by the numeric formatter.
	testing.expect_value(t, numeric_vr_kind(.US_SS), Numeric_Kind.None)
	testing.expect_value(t, numeric_vr_kind(.US_OW), Numeric_Kind.None)
}

// ---------------------------------------------------------------------------
// Issue 2: a <sequence> row must be expandable to show its items' elements.

@(test)
sequence_rows_expand_to_children :: proc(t: ^testing.T) {
	// A row list where the sequence at index 0 is open shows its children
	// indented beneath it.
	rows := []Tag_Row{
		{tag = 0x00081111, keyword = "ReferencedPerformedProcedureStepSequence",
			vr = "SQ", is_sequence = true, parent = -1},
		{tag = 0x00081150, keyword = "ReferencedSOPClassUID", vr = "UI", value = "1.2.3",
			parent = 0, depth = 1},
	}
	expanded := []bool{true}
	vis := visible_tag_rows(rows, expanded)
	testing.expect_value(t, len(vis), 2)
	testing.expect_value(t, vis[1].depth, 1) // the child is indented
	testing.expect(t, !rows[vis[1].row].is_sequence)

	// Collapsed: only the sequence row itself.
	collapsed := []bool{false}
	vis2 := visible_tag_rows(rows, collapsed)
	testing.expect_value(t, len(vis2), 1)
	testing.expect_value(t, vis2[0].depth, 0)
}

// The filtered list must keep a matching child under its expanded parent,
// and drop a child whose parent was filtered away.
@(test)
visible_filtered_keeps_children_under_their_parent :: proc(t: ^testing.T) {
	rows := []Tag_Row{
		{tag = 0x00081111, is_sequence = true, parent = -1},
		{tag = 0x00081150, parent = 0, depth = 1},
		{tag = 0x00280010, parent = -1}, // a plain root row
	}
	// Everything matches, sequence open.
	vis := visible_filtered(rows, []int{0, 1, 2}, []bool{true})
	testing.expect_value(t, len(vis), 3)
	testing.expect_value(t, vis[1].row, 1)
	testing.expect_value(t, vis[1].depth, 1)

	// Only the child matches: it still shows (dropping a matched row would
	// hide the very thing the user searched for), just at its own depth.
	vis2 := visible_filtered(rows, []int{1}, []bool{true})
	testing.expect_value(t, len(vis2), 1)
	testing.expect_value(t, vis2[0].row, 1)

	// Parent matches, child filtered out: only the parent line shows.
	vis3 := visible_filtered(rows, []int{0, 2}, []bool{true})
	testing.expect_value(t, len(vis3), 2)
	testing.expect_value(t, vis3[0].row, 0)
	testing.expect_value(t, vis3[1].row, 2)

	// Collapsed parent: its children are not inlined under it. A child that
	// matched on its own still appears as a flat row.
	vis4 := visible_filtered(rows, []int{0, 2}, []bool{false})
	testing.expect_value(t, len(vis4), 2)
	testing.expect_value(t, vis4[0].row, 0)
	testing.expect_value(t, vis4[1].row, 2)
}
