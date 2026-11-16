package nautilus

// Tag-table display layer.
//
// The parser is fine: dcmvalues reports US/UL/SS/SL/FL/FD correctly. What was
// missing here was a formatter, so every numeric element fell through to the
// "<N bytes>" placeholder and the table looked broken for tags like
// (0028,0010) Rows or (0028,0100) BitsAllocated.

import "core:fmt"
import d "../vendor/dicom"

// Numeric_Kind classifies a VR for display. Textual VRs stay on the text
// path; None means "not numeric, let the caller try text then bytes".
Numeric_Kind :: enum u8 {
	None,
	Unsigned,
	Signed,
	Float,
}

// numeric_vr_kind maps a concrete VR to its display class.
//
// Polymorphic dictionary VRs (US_SS, US_OW) are deliberately None: their
// real type depends on the transfer syntax, and guessing here would print
// garbage for one of the two cases. Callers resolve first.
numeric_vr_kind :: proc(vr: d.VR) -> Numeric_Kind {
	#partial switch vr {
	case .US, .UL, .UV:
		return .Unsigned
	case .SS, .SL, .SV:
		return .Signed
	case .FL, .FD:
		return .Float
	}
	return .None
}

// format_numeric_values renders up to `max` values of a numeric element,
// separated by a backslash the way DICOM multi-values read. Returns "" when
// the element is not numeric or holds nothing.
format_numeric_values :: proc(doc: ^d.Document, e: d.Element, max := 8,
	allocator := context.allocator) -> string {
	vr := d.resolve_vr(doc, e)
	kind := numeric_vr_kind(vr)
	if kind == .None do return ""

	// Each value's width in bytes, so the count comes from the length
	// rather than from probing until failure.
	width := 2
	#partial switch vr {
	case .UL, .SL, .FL: width = 4
	case .UV, .SV, .FD: width = 8
	}
	if e.length == 0 do return ""
	count := int(e.length) / width
	if count <= 0 do return ""

	n := min(count, max)
	out := ""
	for i in 0 ..< n {
		if i > 0 do out = fmt.aprintf("%s\\", out, allocator = allocator)
		#partial switch kind {
		case .Unsigned:
			u, ok := d.value_u64(doc, e, i)
			if !ok do return ""
			out = fmt.aprintf("%s%d", out, u, allocator = allocator)
		case .Signed:
			s, ok := d.value_i64(doc, e, i)
			if !ok do return ""
			out = fmt.aprintf("%s%d", out, s, allocator = allocator)
		case .Float:
			f, ok := d.value_f64(doc, e, i)
			if !ok do return ""
			out = fmt.aprintf("%s%v", out, f, allocator = allocator)
		}
	}
	if count > n {
		out = fmt.aprintf("%s\\…(%d)", out, count, allocator = allocator)
	}
	return out
}

// format_element_value is the single entry point the tag table uses: it
// tries sequence, encapsulated, numeric and text, in that order, and only
// falls back to the byte count when nothing else applies.
format_element_value :: proc(doc: ^d.Document, e: d.Element,
	max_chars := MAX_TAG_VALUE_CHARS, allocator := context.allocator) -> string {
	if .Sequence in e.flags do return "<sequence>"
	if .Encapsulated in e.flags {
		return fmt.aprintf("<%d bytes, encapsulated>", e.length, allocator = allocator)
	}
	if s := format_numeric_values(doc, e, allocator = allocator); s != "" {
		return truncate_utf8(s, max_chars, allocator)
	}
	raw := d.document_value(doc, e)
	if text := text_utf8(doc, e); text != "" {
		return truncate_utf8(text, max_chars, allocator)
	}
	if len(raw) == 0 do return ""
	return fmt.aprintf("<%d bytes>", len(raw), allocator = allocator)
}

// truncate_utf8 cuts to at most `max` bytes without splitting a rune, and
// marks the cut so a truncated value is not mistaken for a complete one.
truncate_utf8 :: proc(s: string, max: int, allocator := context.allocator) -> string {
	if len(s) <= max do return s
	cut := max
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return fmt.aprintf("%s…", s[:cut], allocator = allocator)
}

// ---------------------------------------------------------------------------
// Column layout.
//
// The tag list lives inside a scroll view that reserves a gutter for the
// scrollbar, so the rows lay out at `width - gutter`. The header sat OUTSIDE
// the scroll and used the full width: the two split the same flex weights
// over different totals, so every column drifted — and the drift changed
// with the panel width, which is why resizing made it worse.

// TAG_SCROLLBAR_GUTTER mirrors Skald's SCROLLBAR_GUTTER (bar 6 + inset 2 +
// 2 px breathing room). Duplicated here because the value is private to the
// layout implementation.
TAG_SCROLLBAR_GUTTER :: f32(10)

Tag_Columns :: struct {
	tag:     f32,
	vr:      f32,
	keyword: f32,
	value:   f32,
}

// tag_column_widths resolves the four column widths for a given panel
// width. Header and rows both call this, so they cannot disagree.
tag_column_widths :: proc(width: f32, scrollbar: bool) -> Tag_Columns {
	usable := width - scl(INSPECTOR_INSET_X) - 3 * scl(TAG_CELL_GAP)
	if scrollbar do usable -= TAG_SCROLLBAR_GUTTER
	if usable < 0 do usable = 0
	total := f32(TAG_COL_W + VR_COL_W + KEYWORD_COL_W + VALUE_COL_W)
	return Tag_Columns{
		tag = usable * f32(TAG_COL_W) / total,
		vr = usable * f32(VR_COL_W) / total,
		keyword = usable * f32(KEYWORD_COL_W) / total,
		value = usable * f32(VALUE_COL_W) / total,
	}
}

// ---------------------------------------------------------------------------
// Sequence expansion.
//
// <sequence> rows used to be opaque: the extractor only walked the document
// root. A row that carries children can now be expanded, and its children
// render indented beneath it.

// Tag_Vis_Row is one rendered line: a row plus its indentation depth.
Tag_Vis_Row :: struct {
	row:   int,
	depth: int,
}

// visible_tag_rows flattens the row list, inserting the children of every
// expanded sequence. `expanded` is indexed by row; a missing entry means
// collapsed. Children are addressed by `parent` on Tag_Row, so the input
// stays a flat list.
visible_tag_rows :: proc(rows: []Tag_Row, expanded: []bool) -> []Tag_Vis_Row {
	out := make([dynamic]Tag_Vis_Row, 0, len(rows), context.temp_allocator)
	i := 0
	for i < len(rows) {
		append(&out, Tag_Vis_Row{row = i, depth = rows[i].depth})
		// Children follow their parent contiguously. Expanded: emit them
		// here and skip the outer walk past them. Collapsed: skip them
		// entirely, so the tree reads as one line.
		child := i + 1
		has_children := false
		for child < len(rows) && rows[child].parent == i {
			has_children = true
			if i < len(expanded) && expanded[i] {
				append(&out, Tag_Vis_Row{row = child, depth = rows[child].depth})
			}
			child += 1
		}
		i = has_children ? child : i + 1
	}
	return out[:]
}

// visible_filtered flattens the *filtered* rows, keeping sequence children
// under their parent when it is expanded. Filtering runs first: a child that
// matches the query but whose parent does not would otherwise have nowhere
// to hang.
visible_filtered :: proc(rows: []Tag_Row, filtered: []int, expanded: []bool) -> []Tag_Vis_Row {
	out := make([dynamic]Tag_Vis_Row, 0, len(filtered), context.temp_allocator)
	keep := make(map[int]bool, len(filtered), context.temp_allocator)
	defer delete(keep)
	for idx in filtered do keep[idx] = true

	// A child that matched the filter is emitted under its parent, so the
	// outer walk must not emit it a second time.
	emitted := make(map[int]bool, len(filtered), context.temp_allocator)
	defer delete(emitted)

	for idx in filtered {
		if idx >= len(rows) do continue
		if emitted[idx] do continue
		append(&out, Tag_Vis_Row{row = idx, depth = rows[idx].depth})
		emitted[idx] = true
		if !rows[idx].is_sequence do continue
		if idx >= len(expanded) || !expanded[idx] do continue
		for j := idx + 1; j < len(rows) && rows[j].parent == idx; j += 1 {
			if !keep[j] || emitted[j] do continue
			append(&out, Tag_Vis_Row{row = j, depth = rows[j].depth})
			emitted[j] = true
		}
	}
	return out[:]
}
