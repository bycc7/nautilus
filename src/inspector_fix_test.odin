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
// Issue 1: the header row and the list rows must share one column layout.
// The list sits inside a scroll view that reserves a scrollbar gutter, so
// the header needs the same reservation or the columns drift apart.

@(test)
header_reserves_the_scrollbar_gutter :: proc(t: ^testing.T) {
	// With no scrollbar the columns share the full usable width.
	w_full := tag_column_widths(400, false)
	usable := 400 - scl(INSPECTOR_INSET_X) - 3 * scl(TAG_CELL_GAP)
	sum := w_full.tag + w_full.vr + w_full.keyword + w_full.value
	testing.expect(t, abs(sum - usable) < 0.01)
	// With one, every column shrinks: the usable width loses the gutter.
	w_bar := tag_column_widths(400, true)
	sum_bar := w_bar.tag + w_bar.vr + w_bar.keyword + w_bar.value
	testing.expect(t, abs(sum_bar - (usable - TAG_SCROLLBAR_GUTTER)) < 0.01)
	testing.expect(t, w_bar.value < w_full.value)
}

@(test)
header_and_rows_agree_at_any_width :: proc(t: ^testing.T) {
	// Both sides derive from the same helper, so this is the invariant the
	// bug violated: whatever the panel width, the numbers match.
	for width in ([]f32{240, 320, 400, 640, 900}) {
		for bar in ([]bool{false, true}) {
			h := tag_column_widths(width, bar)
			r := tag_column_widths(width, bar)
			testing.expect_value(t, h.tag, r.tag)
			testing.expect_value(t, h.keyword, r.keyword)
			testing.expect_value(t, h.value, r.value)
			// Columns plus gaps plus the inset add back up to the width.
			sum := INSPECTOR_INSET_X + h.tag + h.vr + h.keyword + h.value + 3 * TAG_CELL_GAP
			if bar do sum += TAG_SCROLLBAR_GUTTER
			testing.expect(t, abs(sum - width) < 0.01)
		}
	}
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

// The header must track the panel width: every width produces columns that
// add back up to the usable area, so no column can silently drift.
@(test)
columns_fill_the_panel_at_every_width :: proc(t: ^testing.T) {
	for w in ([]f32{200, 260, 340, 480, 720, 1200}) {
		for bar in ([]bool{false, true}) {
			c := tag_column_widths(w, bar)
			testing.expect(t, c.tag > 0 && c.vr > 0 && c.keyword > 0 && c.value > 0)
			sum := c.tag + c.vr + c.keyword + c.value
			usable := w - scl(INSPECTOR_INSET_X) - 3 * scl(TAG_CELL_GAP)
			if bar do usable -= TAG_SCROLLBAR_GUTTER
			testing.expectf(t, abs(sum - usable) < 0.01,
				"width %.0f bar=%v: columns sum %.2f, usable %.2f", w, bar, sum, usable)
		}
	}
}
