package nautilus

// Tag-table display layer.
//
// The parser is fine: dcmvalues reports US/UL/SS/SL/FL/FD correctly. What was
// missing here was a formatter, so every numeric element fell through to the
// "<N bytes>" placeholder and the table looked broken for tags like
// (0028,0010) Rows or (0028,0100) BitsAllocated.

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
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
	vr := d.resolve_vr(doc, e)
	if s := format_numeric_values(doc, e, allocator = allocator); s != "" {
		return truncate_utf8(s, max_chars, allocator)
	}
	raw := d.document_value(doc, e)
	// Binary VRs never take the text path: `text_utf8` would salvage random
	// bytes into valid UTF-8 and print mojibake where a byte count belongs.
	// Short ones show their bytes the way every dump tool does.
	if vr_is_binary(vr) {
		if hex := format_binary_hex(raw, allocator); hex != "" {
			return hex
		}
	} else if text := text_utf8(doc, e); text != "" && looks_like_text(text) {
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

// TAG_SCROLLBAR_GUTTER mirrors the scrollbar gutter (bar 6 + inset 2 +
// 2 px breathing room). Duplicated here because the value is private to the
// layout implementation.
TAG_SCROLLBAR_GUTTER :: f32(10)

Tag_Columns :: struct {
	tag:     f32,
	vr:      f32,
	keyword: f32,
	value:   f32,
}

// tag_column_spec returns the flex weights and floors the header and the
// rows BOTH lay their columns out with. Flex distributes the parent's real
// width — whatever the UI scale, whatever padding sits around the list — so
// the two cannot drift apart the way absolutely-computed widths did.
tag_column_spec :: proc() -> (w: Tag_Columns, mins: Tag_Columns) {
	return Tag_Columns{tag = TAG_COL_W, vr = VR_COL_W,
			keyword = KEYWORD_COL_W, value = VALUE_COL_W},
		Tag_Columns{tag = scl(62), vr = scl(22)}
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
		// When a child's parent sequence is also in the filtered list and
		// collapsed, keep the child hidden instead of emitting it at top level.
		p := rows[idx].parent
		if p >= 0 && keep[p] && (p >= len(expanded) || !expanded[p]) {
			continue
		}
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

// ---------------------------------------------------------------------------
// Binary vs text.
//
// `text_utf8` salvages any high bytes into valid UTF-8, which is right for a
// mis-declared charset but wrong for binary payloads: an UN element holding
// pixel data came out as a line of mojibake. Binary VRs must never take the
// text path.

// vr_is_binary reports VRs whose payload is opaque bytes.
vr_is_binary :: proc(vr: d.VR) -> bool {
	#partial switch vr {
	case .OB, .OW, .OF, .OD, .OL, .OV, .UN:
		return true
	}
	return false
}

// looks_like_text rejects byte runs that are not plausibly text: invalid
// UTF-8, or any control character other than the NUL/space DICOM uses for
// padding. This is the guard that keeps random payloads out of the table.
looks_like_text :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	if !utf8.valid_string(s) do return false
	for r in s {
		if r == 0 || r == ' ' || r == '\t' || r == '\r' || r == '\n' do continue
		if r < 0x20 || r == 0x7F do return false
	}
	return true
}

// tag_is_private reports whether a tag lives in a private group. PS3.5:
// odd group numbers are private.
tag_is_private :: proc(tag: u32) -> bool {
	return (tag >> 16) & 1 == 1
}

// tag_keyword_or_private resolves the dictionary keyword, falling back to a
// marker that distinguishes a private element from a genuinely unknown
// standard one. "UnknownTag" for every private tag read as a parser failure.
tag_keyword_or_private :: proc(tag: u32) -> string {
	// The dictionary lives in vendor/dicom (generated by odin-dcm's tools/gen_dict.py);
	// this app keeps no copy of the 5088-entry table.
	kw := d.tag_keyword(d.Tag{group = u16(tag >> 16), element = u16(tag & 0xFFFF)})
	if kw != "" do return kw
	if tag_is_private(tag) do return "(Private)"
	// pydicom's dictionary carries no gggg,0000 entries (they are retired),
	// but the rows appear in real files; DCMTK-style label beats UnknownTag.
	if tag & 0xFFFF == 0 do return "GenericGroupLength"
	return "UnknownTag"
}

// ---------------------------------------------------------------------------
// Row presentation.

// display_value substitutes a visible placeholder for an empty cell. A blank
// cell reads as a parse failure; a dash reads as "this element is empty",
// which is what it actually means.
display_value :: proc(v: string) -> string {
	for c in v {
		if c != ' ' && c != '\t' && c != 0 do return v
	}
	return "—"
}

// row_shows_disclosure reports whether the row needs a chevron.
row_shows_disclosure :: proc(r: Tag_Row) -> bool {
	return r.is_sequence
}

// Vr_Tone groups VRs for colouring: the VR column tells the reader what kind
// of data the value is before they parse the letters.
Vr_Tone :: enum u8 {
	Numeric,
	Text,
	Binary,
	Sequence,
}

vr_tone :: proc(vr: d.VR) -> Vr_Tone {
	if vr == .SQ do return .Sequence
	if vr_is_binary(vr) do return .Binary
	if numeric_vr_kind(vr) != .None do return .Numeric
	return .Text
}

// BINARY_HEX_MAX is the longest byte run shown as hex pairs. Beyond it a
// count reads better than a wall of hex in a one-line cell.
BINARY_HEX_MAX :: 8

HEX_DIGITS: string = "0123456789ABCDEF"

// format_binary_hex renders a short binary value as backslash-separated
// uppercase hex pairs, the dcmdump convention (FileMetaInformationVersion
// reads "00\01"). Returns "" past the threshold so the caller falls back
// to the byte count.
format_binary_hex :: proc(raw: []u8, allocator := context.allocator) -> string {
	n := len(raw)
	if n == 0 || n > BINARY_HEX_MAX do return ""
	// NOTE: Odin's two-variable for-in binds (value, index), not
	// (index, value) — `for i, b` here once bound the byte to `i` and the
	// INDEX to `b`, printing "00\01\02" for {0F,A5,30}.
	buf: [BINARY_HEX_MAX * 3]u8
	w := 0
	for b, i in raw {
		if i > 0 {
			buf[w] = '\\'
			w += 1
		}
		buf[w] = HEX_DIGITS[b >> 4]
		buf[w + 1] = HEX_DIGITS[b & 0xF]
		w += 2
	}
	return strings.clone(string(buf[:w]), allocator)
}
