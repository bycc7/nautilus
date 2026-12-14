package odui_ui

// Selectable documents: paragraphs, headings, code blocks and list items share
// one byte range and draw their part of the highlight themselves.
//
// The model is intentionally split in two:
//   * selectable_document builds the laid-out boxes. It shapes each block with
//     exactly the run and width core's wrap pass uses, then keeps the previous
//     frame's block rect so a pointer can be mapped back to a byte even though
//     build runs before layout publishes this frame's rects.
//   * the pure helpers (selectable_measure_text, selectable_hit,
//     selectable_highlight_rects, selectable_copy_plain, selectable_apply_key,
//     ...) work on Selectable_Block_Map values and need no window. Tests drive
//     them directly.
//
// A selection is a flat byte offset across all blocks. Blocks are joined by one
// virtual newline byte, so crossing a block boundary is no different from
// crossing a line break. Code blocks keep their own line breaks; prose is
// whitespace-normalized when copied and blocks are separated by one newline.
//
// Nothing here allocates outside the frame arena: the UI path allocates its
// maps, wrapped line spans and copy buffer from cx.arena, and a newline between
// blocks is a virtual byte rather than a stored one.

import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "core:mem/virtual"

import odui_base "odui:base"
import core "odui:core"
import odui_shape "odui:text/shape"

SELECTABLE_MAX_PARAGRAPHS :: 64
SELECTABLE_MAX_BLOCKS     :: 512

// Selectable_Block_Kind describes how a block is shaped, hit-tested and
// copied. Blank blocks exist so callers can keep a visible empty line between
// prose blocks without inventing a text run.
Selectable_Block_Kind :: enum u8 {
	Paragraph,
	Heading,
	Code,
	List_Item,
	Blank,
}

Selectable_Block :: struct {
	text:  string,
	parts: []Rich_Part, // optional rich runs; when non-empty, overrides `text`
	kind:  Selectable_Block_Kind,
	level: u8, // Heading: 1..6 (0 behaves as 1)
}

// Selectable_Document_State is caller-owned and survives frames. `anchor` and
// `cursor` are flat byte offsets; -1 means "no caret yet".
Selectable_Document_State :: struct {
	anchor:      int,
	cursor:      int,
	dragging:    bool,
	active:      bool,
	initialized: bool,

	// Keyboard vertical motion keeps the pointer's horizontal goal.
	preferred_x:     f32,
	preferred_valid: bool,

	// Click chaining for double/triple click. core's own click_count caps at
	// two, so the third click needs its own small state here.
	click_block: int,
	click_frame: u64,
	click_count: u8,
}

Selectable_Text_State :: Selectable_Document_State

Selectable_Document_Options :: struct {
	salt:        uintptr,
	width_dip:   f32, // 0 = fill the parent
	gap:         f32, // 0 = theme space_sm
	role:        Text_Role,
	size:        [2]Size_Spec, // zero = width_dip/fill on x, fit on y
	mono_family: string,       // code blocks; "" = body face
	code_padding_dip: [4]f32,  // zero = {8, 4, 8, 4}
	list_indent_dip:  f32,     // 0 = theme space_lg
}

Selectable_Text_Options :: struct {
	salt:      uintptr,
	width_dip: f32, // 0 = fill the parent
	gap:       f32, // 0 = 4
	size:      [2]Size_Spec,
	role:      Text_Role,
}

Selectable_Document_Result :: struct {
	has_selection: bool,
	copied:        bool,
	range_start:   int,
	range_end:     int,
}

Selectable_Text_Result :: struct {
	has_selection: bool,
	copied:        bool,
}

Selectable_Rich_Seg :: struct {
	part_index: int,
	byte_start: int, // block-local
	byte_end:   int, // block-local
	x_start:    f32, // line-local physical px
	width:      f32, // physical px
	run:        ^odui_shape.Shaped_Run,
	text:       string,
}

Selectable_Rich_Line :: struct {
	byte_start:  int, // block-local
	byte_end:    int, // block-local
	width:       f32, // physical px
	y_offset:    f32, // block-content-local physical px
	line_height: f32, // physical px
	segs:        []Selectable_Rich_Seg,
}

// Selectable_Block_Map is one block's previous-frame geometry and shaped run.
// The run and lines are read-only; the UI path allocates them from the frame
// arena (or the font system's own cache for the run).
Selectable_Block_Map :: struct {
	block:       int,
	kind:        Selectable_Block_Kind,
	text:        string,
	run:         ^odui_shape.Shaped_Run,
	lines:       []odui_shape.Line_Span,
	rich_lines:  []Selectable_Rich_Line, // non-empty when shaped per Rich_Part
	line_height: f32,
	rect:        [4]f32, // absolute physical px, previous frame
	content:     [4]f32, // rect minus padding
	flat_start:  int,    // global flat start of this block's text
	flat_end:    int,    // flat_start + len(text) (separator follows)
}

Selectable_Line_Box :: struct {
	block:       int,
	line:        int,
	first_glyph: int,
	glyph_count: int,
	byte_start:  int, // block-local
	byte_end:    int,
	rect:        [4]f32, // absolute physical px
}

// ---------------------------------------------------------------- style

@(private)
selectable_role :: proc(the: ^core.Theme, role: Text_Role) -> (size: f32, color: [4]f32) {
	size = the.metrics.font_body
	color = the.colors.fg
	switch role {
	case .Caption:
		size = the.metrics.font_caption
		color = the.colors.fg_muted
	case .Body:
	case .Muted:
		color = the.colors.fg_muted
	case .Title:
		size = the.metrics.font_title
	case .Display:
		size = the.metrics.font_display
	}
	return
}

@(private)
selectable_block_visual :: proc(
	the: ^core.Theme,
	block: Selectable_Block,
	opts: Selectable_Document_Options,
) -> (
	size: f32,
	weight: u16,
	color: [4]f32,
	family: string,
	padding: [4]f32,
	bg: [4]f32,
	radius: f32,
) {
	size, color = selectable_role(the, opts.role)
	weight = core.text_role_weight(the.metrics, opts.role)
	family = ""
	switch block.kind {
	case .Paragraph:
	case .Heading:
		size = the.metrics.font_title
		weight = the.metrics.font_weight_title
		color = the.colors.fg
	case .Code:
		size = the.metrics.font_body
		color = the.colors.fg
		family = opts.mono_family
		padding = opts.code_padding_dip
		if padding == ([4]f32{}) {
			padding = {8, 4, 8, 4}
		}
		bg = the.colors.elevated
		radius = the.metrics.radius_sm
	case .List_Item:
		indent := opts.list_indent_dip
		if indent <= 0 {
			indent = the.metrics.space_lg
		}
		padding = {indent, 0, 0, 0}
	case .Blank:
		size = the.metrics.font_body
	}
	return
}

// ---------------------------------------------------------------- flat model

// selectable_block_text_len returns the byte length of a block's plain text.
selectable_block_text_len :: proc(b: Selectable_Block) -> int {
	if len(b.parts) == 0 {
		return len(b.text)
	}
	n := 0
	for p in b.parts {
		n += len(p.text)
	}
	return n
}

// selectable_block_plain_text returns the block's plain text, concatenating
// `b.parts` into `allocator` when `len(b.parts) > 0`.
selectable_block_plain_text :: proc(b: Selectable_Block, allocator := context.temp_allocator) -> string {
	if len(b.parts) == 0 {
		return b.text
	}
	total := selectable_block_text_len(b)
	if total == 0 {
		return ""
	}
	buf := make([]u8, total, allocator)
	off := 0
	for p in b.parts {
		if len(p.text) == 0 {
			continue
		}
		copy(buf[off:], p.text)
		off += len(p.text)
	}
	return string(buf[:off])
}

// selectable_flat_starts fills `starts` with each block's flat start and
// returns the total document length. A block boundary consumes one virtual
// newline byte, so no two blocks share an offset.
selectable_flat_starts :: proc(blocks: []Selectable_Block, starts: []int) -> (total: int, count: int) {
	count = min(len(blocks), len(starts))
	for i in 0 ..< count {
		starts[i] = total
		total += selectable_block_text_len(blocks[i])
		if i + 1 < count {
			total += 1
		}
	}
	return
}

// selectable_flat_range normalizes a state into a clamped [start, end) range.
selectable_flat_range :: proc(state: ^Selectable_Document_State, total: int) -> (lo, hi: int) {
	if state == nil || state.anchor < 0 || state.cursor < 0 || total <= 0 {
		return 0, 0
	}
	lo = clamp(min(state.anchor, state.cursor), 0, total)
	hi = clamp(max(state.anchor, state.cursor), 0, total)
	return
}

@(private)
selectable_utf8_prev :: proc(s: string, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	i := min(pos, len(s)) - 1
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private)
selectable_utf8_next :: proc(s: string, pos: int) -> int {
	if pos >= len(s) {
		return len(s)
	}
	i := max(pos, 0) + 1
	for i < len(s) && (s[i] & 0xC0) == 0x80 {
		i += 1
	}
	return i
}

// selectable_find_block returns the block containing `flat`. A caret exactly
// on a block end belongs to that block (the separator that follows stays
// virtual); a caret on the next block's start belongs to the next block.
selectable_find_block :: proc(maps: []Selectable_Block_Map, flat: int) -> int {
	for m, i in maps {
		if flat >= m.flat_start && flat <= m.flat_end {
			return i
		}
	}
	if len(maps) > 0 && flat > maps[len(maps) - 1].flat_end {
		return len(maps) - 1
	}
	return -1
}

// ---------------------------------------------------------------- line mapping

@(private)
selectable_cluster_end_for_glyph :: proc(run: ^odui_shape.Shaped_Run, glyph: int) -> int {
	if run == nil || glyph < 0 || glyph >= len(run.glyphs) {
		return 0
	}
	for span in run.clusters {
		if glyph >= int(span.first_glyph) && glyph < int(span.first_glyph + span.glyph_count) {
			return int(span.byte_end)
		}
	}
	return int(run.glyphs[glyph].cluster) + 1
}

selectable_line_count :: proc(m: Selectable_Block_Map) -> int {
	if len(m.rich_lines) > 0 {
		return len(m.rich_lines)
	}
	return max(len(m.lines), 1)
}

// selectable_line_bytes returns a line's block-local byte range. Soft-wrapped
// lines include their trailing whitespace; a hard newline is not part of any
// line, and a blank line maps to the newline boundary it represents.
selectable_line_bytes :: proc(m: Selectable_Block_Map, line: int) -> (start, end: int) {
	n := selectable_line_count(m)
	if n <= 0 {
		return 0, 0
	}
	li := clamp(line, 0, n - 1)
	if len(m.rich_lines) > 0 {
		rl := m.rich_lines[li]
		return rl.byte_start, rl.byte_end
	}
	if li < len(m.lines) {
		span := m.lines[li]
		if span.glyph_count > 0 && m.run != nil {
			start = int(m.run.glyphs[int(span.first_glyph)].cluster)
			end = selectable_cluster_end_for_glyph(m.run, int(span.first_glyph) + int(span.glyph_count) - 1)
			return
		}
	}

	// Blank line: locate the newline run between the neighbouring glyph lines.
	text_len := len(m.text)
	prev_end := -1
	ordinal := 0
	for j := li - 1; j >= 0; j -= 1 {
		if j < len(m.lines) && m.lines[j].glyph_count > 0 && m.run != nil {
			prev_end = selectable_cluster_end_for_glyph(m.run, int(m.lines[j].first_glyph) + int(m.lines[j].glyph_count) - 1)
			break
		}
		ordinal += 1
	}
	next_start := text_len
	for j := li + 1; j < n; j += 1 {
		if j < len(m.lines) && m.lines[j].glyph_count > 0 && m.run != nil {
			next_start = int(m.run.glyphs[int(m.lines[j].first_glyph)].cluster)
			break
		}
	}
	if prev_end < 0 {
		start = min(ordinal, next_start)
	} else {
		start = min(prev_end + 1 + ordinal, next_start)
	}
	start = clamp(start, 0, text_len)
	return start, start
}

selectable_line_box :: proc(m: Selectable_Block_Map, line: int) -> Selectable_Line_Box {
	li := clamp(line, 0, selectable_line_count(m) - 1)
	if len(m.rich_lines) > 0 {
		rl := m.rich_lines[li]
		height := rl.line_height > 0 ? rl.line_height : (m.line_height > 0 ? m.line_height : 1)
		top := m.content[1] + rl.y_offset
		return Selectable_Line_Box{
			block      = m.block,
			line       = li,
			byte_start = rl.byte_start,
			byte_end   = rl.byte_end,
			rect       = {m.content[0], top, m.content[2], top + height},
		}
	}
	height := m.line_height
	if height <= 0 {
		height = 1
	}
	top := m.content[1] + f32(li) * height
	b := Selectable_Line_Box{
		block       = m.block,
		line        = li,
		byte_start  = 0,
		byte_end    = 0,
		rect        = {m.content[0], top, m.content[2], top + height},
	}
	if li < len(m.lines) {
		span := m.lines[li]
		b.first_glyph = int(span.first_glyph)
		b.glyph_count = int(span.glyph_count)
	}
	b.byte_start, b.byte_end = selectable_line_bytes(m, li)
	return b
}

@(private)
selectable_line_width :: proc(m: Selectable_Block_Map, li: int) -> f32 {
	if len(m.rich_lines) > 0 {
		if li >= 0 && li < len(m.rich_lines) {
			return m.rich_lines[li].width
		}
		return 0
	}
	if li < len(m.lines) {
		return m.lines[li].width
	}
	return 0
}

@(private)
selectable_line_origin :: proc(m: Selectable_Block_Map, li: int) -> f32 {
	if m.run == nil || li >= len(m.lines) || m.lines[li].glyph_count == 0 {
		return 0
	}
	return m.run.glyphs[int(m.lines[li].first_glyph)].x
}

// selectable_line_x maps a block-local byte to a line-local x. `end_bias`
// chooses a cluster's right edge (selection/caret end) instead of its start.
selectable_line_x :: proc(m: Selectable_Block_Map, line: int, byte: int, end_bias := false) -> f32 {
	li := clamp(line, 0, selectable_line_count(m) - 1)
	start, end := selectable_line_bytes(m, li)
	width := selectable_line_width(m, li)
	if len(m.rich_lines) > 0 {
		rl := m.rich_lines[li]
		b := clamp(byte, start, end)
		if b <= start {
			return 0
		}
		if b >= end {
			return width
		}
		for seg in rl.segs {
			if b < seg.byte_start {
				return seg.x_start
			}
			if b <= seg.byte_end {
				if b == seg.byte_end && !end_bias {
					return seg.x_start + seg.width
				}
				if b == seg.byte_start && !end_bias {
					return seg.x_start
				}
				if seg.run == nil {
					frac := f32(b - seg.byte_start) / f32(max(seg.byte_end - seg.byte_start, 1))
					return clamp(seg.x_start + frac * seg.width, seg.x_start, seg.x_start + seg.width)
				}
				sx := odui_shape.cluster_x_for_byte(seg.run, u32(b - seg.byte_start), end_bias)
				return clamp(seg.x_start + sx, seg.x_start, seg.x_start + seg.width)
			}
		}
		return width
	}
	if m.run == nil || li >= len(m.lines) || m.lines[li].glyph_count == 0 {
		return 0
	}
	b := clamp(byte, start, end)
	if b <= start {
		return 0
	}
	if b >= end {
		return width
	}
	origin := selectable_line_origin(m, li)
	x := odui_shape.cluster_x_for_byte(m.run, u32(b), end_bias) - origin
	return clamp(x, 0, width)
}

// selectable_byte_at_line_x maps a line-local x to the nearest block-local
// byte boundary. x beyond the line's advance clamps to the line end, which is
// what makes "click past the last glyph" select the trailing whitespace.
selectable_byte_at_line_x :: proc(m: Selectable_Block_Map, line: int, x: f32) -> int {
	li := clamp(line, 0, selectable_line_count(m) - 1)
	start, end := selectable_line_bytes(m, li)
	if len(m.rich_lines) > 0 {
		rl := m.rich_lines[li]
		if x <= 0 || len(rl.segs) == 0 {
			return start
		}
		if x >= rl.width || rl.width <= 0 {
			return end
		}
		for seg in rl.segs {
			if x <= seg.x_start + seg.width {
				local_x := max(0, x - seg.x_start)
				if seg.run == nil {
					frac := local_x / max(seg.width, 1)
					return clamp(seg.byte_start + int(frac * f32(seg.byte_end - seg.byte_start) + 0.5), seg.byte_start, seg.byte_end)
				}
				lb := int(odui_shape.cluster_byte_for_x(seg.run, local_x))
				return clamp(seg.byte_start + lb, seg.byte_start, seg.byte_end)
			}
		}
		return end
	}
	if m.run == nil || li >= len(m.lines) || m.lines[li].glyph_count == 0 {
		return start
	}
	width := selectable_line_width(m, li)
	if x <= 0 {
		return start
	}
	if x >= width || width <= 0 {
		return end
	}
	origin := selectable_line_origin(m, li)
	b := int(odui_shape.cluster_byte_for_x(m.run, origin + x))
	return clamp(b, start, end)
}

@(private)
selectable_block_height :: proc(m: Selectable_Block_Map) -> f32 {
	if len(m.rich_lines) > 0 {
		last := m.rich_lines[len(m.rich_lines) - 1]
		lh := last.line_height > 0 ? last.line_height : (m.line_height > 0 ? m.line_height : 1)
		return last.y_offset + lh
	}
	n := selectable_line_count(m)
	height := m.line_height > 0 ? m.line_height : 1
	return f32(n) * height
}

@(private)
selectable_line_at_y :: proc(m: Selectable_Block_Map, y: f32) -> int {
	if len(m.rich_lines) > 0 {
		rel := y - m.content[1]
		if rel <= 0 {
			return 0
		}
		for rl, li in m.rich_lines {
			lh := rl.line_height > 0 ? rl.line_height : (m.line_height > 0 ? m.line_height : 1)
			if rel < rl.y_offset + lh {
				return li
			}
		}
		return len(m.rich_lines) - 1
	}
	n := selectable_line_count(m)
	height := m.line_height > 0 ? m.line_height : 1
	return clamp(int((y - m.content[1]) / height), 0, n - 1)
}

// selectable_block_byte maps an absolute point inside a block's previous rect
// to a block-local byte. Points above/below the block clamp to the first/last
// line, so dragging through a gap keeps extending.
selectable_block_byte :: proc(m: Selectable_Block_Map, p: [2]f32) -> int {
	li := selectable_line_at_y(m, p[1])
	x := p[0] - m.content[0]
	return selectable_byte_at_line_x(m, li, x)
}

// selectable_hit_index picks the block and line under a point. It first looks
// for a block whose content vertically contains the point, then falls back to
// the nearest line by vertical (and then horizontal) distance. A non-empty
// clip rejects points outside the visible scroll viewport.
selectable_hit_index :: proc(
	maps: []Selectable_Block_Map,
	p: [2]f32,
	clip: [4]f32 = {},
) -> (
	block: int,
	line: int,
	ok: bool,
) {
	if len(maps) == 0 {
		return -1, -1, false
	}
	if clip[2] > clip[0] && clip[3] > clip[1] {
		if p[0] < clip[0] || p[0] >= clip[2] || p[1] < clip[1] || p[1] >= clip[3] {
			return -1, -1, false
		}
	}
	best_dy := f32(1e30)
	best_dx := f32(1e30)
	block = -1
	line = -1
	// A block whose vertical extent contains the point always wins over the
	// nearest block in a gap.
	for m, mi in maps {
		bottom := m.content[1] + selectable_block_height(m)
		if p[1] >= m.content[1] && p[1] < bottom {
			li := selectable_line_at_y(m, p[1])
			dx: f32 = 0
			if p[0] < m.content[0] {
				dx = m.content[0] - p[0]
			} else if p[0] > m.content[2] {
				dx = p[0] - m.content[2]
			}
			if block < 0 || dx < best_dx {
				block = mi
				line = li
				best_dx = dx
			}
		}
	}
	if block >= 0 {
		return block, line, true
	}
	for m, mi in maps {
		bottom := m.content[1] + selectable_block_height(m)
		dy: f32
		if p[1] < m.content[1] {
			dy = m.content[1] - p[1]
		} else {
			dy = p[1] - bottom
		}
		if dy < best_dy {
			best_dy = dy
			block = mi
			line = selectable_line_at_y(m, p[1])
		}
	}
	if block < 0 {
		return -1, -1, false
	}
	return block, line, true
}

// selectable_hit maps an absolute point to a flat byte offset. It is the
// pointer half of the selection model; drag, shift-click and double-click all
// go through it.
selectable_hit :: proc(
	maps: []Selectable_Block_Map,
	p: [2]f32,
	clip: [4]f32 = {},
) -> (
	flat: int,
	ok: bool,
) {
	bi, li, hit := selectable_hit_index(maps, p, clip)
	if !hit {
		return 0, false
	}
	m := maps[bi]
	x := p[0] - m.content[0]
	return m.flat_start + selectable_byte_at_line_x(m, li, x), true
}

// ---------------------------------------------------------------- selection ops

// selectable_word_bounds expands a block-local byte to the word around it.
// Letters, digits, underscore and hyphen bind; punctuation resolves to the
// single rune under the point and whitespace to the whitespace run.
selectable_word_bounds :: proc(text: string, byte: int) -> (start, end: int) {
	if len(text) == 0 {
		return 0, 0
	}
	pos := clamp(byte, 0, len(text))
	if pos == len(text) {
		pos = selectable_utf8_prev(text, pos)
	}
	// Snap to the rune containing pos.
	start = pos
	for start > 0 && (text[start] & 0xC0) == 0x80 {
		start -= 1
	}
	cp, size := utf8.decode_rune_in_string(text[start:])
	if size <= 0 {
		return start, start
	}
	is_word := proc(cp: rune) -> bool {
		return unicode.is_letter(cp) || unicode.is_digit(cp) || cp == '_' || cp == '-'
	}
	if is_word(cp) {
		for start > 0 {
			ps := selectable_utf8_prev(text, start)
			p, pn := utf8.decode_rune_in_string(text[ps:])
			if pn <= 0 || !is_word(p) {
				break
			}
			start = ps
		}
		end = start + size
		for end < len(text) {
			c, n := utf8.decode_rune_in_string(text[end:])
			if n <= 0 || !is_word(c) {
				break
			}
			end += n
		}
		return start, end
	}
	if cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' {
		for start > 0 {
			ps := selectable_utf8_prev(text, start)
			c, n := utf8.decode_rune_in_string(text[ps:])
			if n <= 0 || (c != ' ' && c != '\t' && c != '\n' && c != '\r') {
				break
			}
			start = ps
		}
		end = start + size
		for end < len(text) {
			c, n := utf8.decode_rune_in_string(text[end:])
			if n <= 0 || (c != ' ' && c != '\t' && c != '\n' && c != '\r') {
				break
			}
			end += n
		}
		return start, end
	}
	return start, start + size
}

// selectable_select_at applies one press at a flat offset. `click_count` is
// the click chain depth (1, 2, 3): a plain press collapses the caret, a double
// click selects a word, and a triple click selects the whole block. Shift
// extends the existing anchor instead of replacing it.
selectable_select_at :: proc(
	state: ^Selectable_Document_State,
	maps: []Selectable_Block_Map,
	flat: int,
	click_count: int,
	shift: bool,
) -> bool {
	if state == nil || len(maps) == 0 {
		return false
	}
	bi := selectable_find_block(maps, flat)
	if bi < 0 {
		return false
	}
	m := maps[bi]
	f := clamp(flat, m.flat_start, m.flat_end)
	state.initialized = true
	state.preferred_valid = false
	if shift && state.anchor >= 0 {
		state.cursor = f
		state.active = state.cursor != state.anchor
		state.dragging = false
		return true
	}
	switch {
	case click_count >= 3:
		state.anchor = m.flat_start
		state.cursor = m.flat_end
		state.active = m.flat_end > m.flat_start
		state.dragging = false
	case click_count == 2:
		start, end := selectable_word_bounds(m.text, f - m.flat_start)
		state.anchor = m.flat_start + start
		state.cursor = m.flat_start + end
		state.active = state.cursor > state.anchor
		state.dragging = false
	case:
		state.anchor = f
		state.cursor = f
		state.active = false
		state.dragging = true
	}
	return true
}

// selectable_drag_to extends the in-progress drag to a flat offset.
selectable_drag_to :: proc(state: ^Selectable_Document_State, flat: int, total: int) -> bool {
	if state == nil || !state.dragging || state.anchor < 0 {
		return false
	}
	f := clamp(flat, 0, total)
	if f == state.cursor {
		return false
	}
	state.cursor = f
	state.active = f != state.anchor
	return true
}

// ---------------------------------------------------------------- keyboard

@(private)
selectable_line_total :: proc(maps: []Selectable_Block_Map) -> int {
	total := 0
	for m in maps {
		total += selectable_line_count(m)
	}
	return total
}

@(private)
selectable_line_for_local :: proc(m: Selectable_Block_Map, local: int) -> int {
	n := selectable_line_count(m)
	if n <= 1 {
		return 0
	}
	for li in 0 ..< n {
		s, e := selectable_line_bytes(m, li)
		if local < e {
			return li
		}
		if local == e {
			// A soft wrap's next line starts at the same byte; stay on the next
			// line so vertical motion follows the visual text. A hard newline
			// advances by one, so the caret stays on the current line.
			if li + 1 < n {
				ns, _ := selectable_line_bytes(m, li + 1)
				if ns == e {
					continue
				}
			}
			return li
		}
	}
	return n - 1
}

@(private)
selectable_caret_info :: proc(
	maps: []Selectable_Block_Map,
	flat: int,
) -> (
	global_line: int,
	x: f32,
	block: int,
	line: int,
	ok: bool,
) {
	bi := selectable_find_block(maps, flat)
	if bi < 0 {
		return 0, 0, -1, -1, false
	}
	global_line = 0
	for i in 0 ..< bi {
		global_line += selectable_line_count(maps[i])
	}
	m := maps[bi]
	local := clamp(flat - m.flat_start, 0, len(m.text))
	li := selectable_line_for_local(m, local)
	x = selectable_line_x(m, li, local, false)
	return global_line + li, x, bi, li, true
}

@(private)
selectable_flat_at_global_line :: proc(
	maps: []Selectable_Block_Map,
	total: int,
	global_line: int,
	x: f32,
) -> int {
	if global_line < 0 {
		return 0
	}
	g := 0
	for m in maps {
		n := selectable_line_count(m)
		if global_line < g + n {
			li := global_line - g
			return m.flat_start + selectable_byte_at_line_x(m, li, x)
		}
		g += n
	}
	return total
}

// selectable_apply_key handles one key chord for a focused document. It is pure
// so tests can drive it without a window. Returns true when the chord was
// consumed by the model.
selectable_apply_key :: proc(
	state: ^Selectable_Document_State,
	maps: []Selectable_Block_Map,
	total: int,
	vk: u16,
	mods: Key_Mods,
) -> bool {
	if state == nil || total < 0 {
		return false
	}
	ctrl := .Ctrl in mods
	shift := .Shift in mods
	if ctrl {
		switch vk {
		case core.VK_A:
			state.initialized = true
			state.anchor = 0
			state.cursor = total
			state.active = total > 0
			state.dragging = false
			state.preferred_valid = false
			return true
		case core.VK_HOME:
			state.initialized = true
			if !shift {
				state.anchor = 0
			}
			state.cursor = 0
			state.active = state.cursor != state.anchor
			state.preferred_valid = false
			return true
		case core.VK_END:
			state.initialized = true
			if !shift {
				state.anchor = total
			}
			state.cursor = total
			state.active = state.cursor != state.anchor
			state.preferred_valid = false
			return true
		}
		return false
	}
	if !state.initialized {
		state.anchor = 0
		state.cursor = 0
		state.initialized = true
	}
	cur := clamp(state.cursor, 0, total)
	target := cur
	vertical := false
	switch vk {
	case core.VK_LEFT:
		target = selectable_flat_prev(maps, total, cur)
		state.preferred_valid = false
	case core.VK_RIGHT:
		target = selectable_flat_next(maps, total, cur)
		state.preferred_valid = false
	case core.VK_UP, core.VK_DOWN:
		info, x, _, _, ok := selectable_caret_info(maps, cur)
		if !ok {
			return false
		}
		if !state.preferred_valid {
			state.preferred_x = x
			state.preferred_valid = true
		}
		dir := vk == core.VK_UP ? -1 : 1
		gl := info + dir
		line_total := selectable_line_total(maps)
		if gl < 0 {
			target = 0
		} else if gl >= line_total {
			target = total
		} else {
			target = selectable_flat_at_global_line(maps, total, gl, state.preferred_x)
		}
		vertical = true
	case core.VK_HOME, core.VK_END:
		bi := selectable_find_block(maps, cur)
		if bi < 0 {
			return false
		}
		m := maps[bi]
		local := clamp(cur - m.flat_start, 0, len(m.text))
		li := selectable_line_for_local(m, local)
		start, end := selectable_line_bytes(m, li)
		target = m.flat_start + (vk == core.VK_HOME ? start : end)
		state.preferred_valid = false
	case:
		return false
	}
	if !vertical {
		state.preferred_valid = false
	}
	if !shift {
		state.anchor = target
	}
	state.cursor = target
	state.active = state.anchor != state.cursor
	state.dragging = false
	return true
}

// selectable_flat_prev/next walk one UTF-8 boundary, crossing block
// separators as one virtual newline.
selectable_flat_prev :: proc(maps: []Selectable_Block_Map, total: int, flat: int) -> int {
	f := clamp(flat, 0, total)
	bi := selectable_find_block(maps, f)
	if bi < 0 {
		return 0
	}
	m := maps[bi]
	if f > m.flat_start {
		local := clamp(f - m.flat_start, 0, len(m.text))
		return m.flat_start + selectable_utf8_prev(m.text, local)
	}
	if bi > 0 {
		return maps[bi - 1].flat_end
	}
	return 0
}

selectable_flat_next :: proc(maps: []Selectable_Block_Map, total: int, flat: int) -> int {
	f := clamp(flat, 0, total)
	bi := selectable_find_block(maps, f)
	if bi < 0 {
		return total
	}
	m := maps[bi]
	if f < m.flat_end {
		local := clamp(f - m.flat_start, 0, len(m.text))
		return m.flat_start + selectable_utf8_next(m.text, local)
	}
	if bi + 1 < len(maps) {
		return maps[bi + 1].flat_start
	}
	return total
}

// ---------------------------------------------------------------- highlight

// selectable_highlight_rects writes one rectangle per wrapped line touched by
// [lo, hi). The UI draws highlights through Box.text_sel (core emits the same
// per-line rectangles behind the glyphs); this helper exposes the geometry for
// tests and for callers that paint their own overlay.
selectable_highlight_rects :: proc(
	maps: []Selectable_Block_Map,
	lo, hi: int,
	out: [][4]f32,
) -> int {
	if len(out) == 0 || hi <= lo {
		return 0
	}
	n := 0
	for m in maps {
		if hi <= m.flat_start || lo > m.flat_end {
			continue
		}
		a := clamp(lo - m.flat_start, 0, len(m.text))
		b := clamp(hi - m.flat_start, 0, len(m.text))
		if b <= a {
			continue
		}
		for li in 0 ..< selectable_line_count(m) {
			start, end := selectable_line_bytes(m, li)
			if end <= start || b <= start || a >= end {
				continue
			}
			if n >= len(out) {
				return n
			}
			width := selectable_line_width(m, li)
			x0 := a <= start ? 0 : selectable_line_x(m, li, a, false)
			x1 := b >= end ? width : selectable_line_x(m, li, b, true)
			if x1 <= x0 {
				continue
			}
			lb := selectable_line_box(m, li)
			out[n] = {lb.rect[0] + x0, lb.rect[1], lb.rect[0] + x1, lb.rect[3]}
			n += 1
		}
	}
	return n
}

// ---------------------------------------------------------------- copy

@(private)
selectable_buffer_byte :: proc(out: []u8, n: ^int, ch: u8) -> bool {
	if n^ >= len(out) {
		return false
	}
	out[n^] = ch
	n^ += 1
	return true
}

@(private)
selectable_buffer_raw :: proc(out: []u8, n: ^int, s: string) -> bool {
	if n^ + len(s) > len(out) {
		return false
	}
	copy(out[n^:], s)
	n^ += len(s)
	return true
}

@(private)
selectable_buffer_prose_frag :: proc(out: []u8, n: ^int, s: string, pending: ^bool) -> bool {
	for i in 0 ..< len(s) {
		switch s[i] {
		case ' ', '\t', '\n', '\r':
			pending^ = true
		case:
			if pending^ && n^ > 0 && out[n^ - 1] != ' ' && out[n^ - 1] != '\n' {
				if !selectable_buffer_byte(out, n, ' ') {
					return false
				}
			}
			pending^ = false
			if !selectable_buffer_byte(out, n, s[i]) {
				return false
			}
		}
	}
	return true
}

@(private)
selectable_buffer_prose :: proc(out: []u8, n: ^int, s: string) -> bool {
	pending := false
	return selectable_buffer_prose_frag(out, n, s, &pending)
}

@(private)
selectable_trim_spaces :: proc(out: []u8, n: ^int) {
	for n^ > 0 {
		switch out[n^ - 1] {
		case ' ', '\t':
			n^ -= 1
		case:
			return
		}
	}
}

@(private)
selectable_emit_break :: proc(out: []u8, n: ^int) {
	selectable_trim_spaces(out, n)
	if n^ > 0 && out[n^ - 1] != '\n' {
		_ = selectable_buffer_byte(out, n, '\n')
	}
}

// selectable_copy_plain writes the normalized text for [lo, hi) and returns its
// length. Prose collapses whitespace; code keeps exact bytes and line breaks;
// adjacent blocks get exactly one newline, never the selected separator plus a
// duplicated break already present in code. Blocks are clamped independently,
// so a range that touches a boundary cannot emit a byte twice.
selectable_copy_plain :: proc(
	out: []u8,
	blocks: []Selectable_Block,
	starts: []int,
	lo, hi: int,
) -> int {
	count := min(len(blocks), len(starts))
	if count == 0 || hi <= lo {
		return 0
	}
	n := 0
	wrote := false
	for i in 0 ..< count {
		b := blocks[i]
		if b.kind == .Blank {
			continue
		}
		base := starts[i]
		text_len := selectable_block_text_len(b)
		a := clamp(lo - base, 0, text_len)
		z := clamp(hi - base, 0, text_len)
		if z <= a {
			continue
		}
		before := n
		if wrote {
			selectable_emit_break(out, &n)
		}
		if len(b.parts) > 0 {
			pending := false
			off := 0
			for p in b.parts {
				plen := len(p.text)
				if plen == 0 {
					continue
				}
				pa := max(0, a - off)
				pz := min(plen, z - off)
				off += plen
				if pz <= pa {
					continue
				}
				frag := p.text[pa:pz]
				switch b.kind {
				case .Code:
					if !selectable_buffer_raw(out, &n, frag) {
						return n
					}
				case .Paragraph, .Heading, .List_Item:
					if !selectable_buffer_prose_frag(out, &n, frag, &pending) {
						return n
					}
				case .Blank:
				}
			}
		} else {
			frag := b.text[a:z]
			switch b.kind {
			case .Code:
				if !selectable_buffer_raw(out, &n, frag) {
					return n
				}
			case .Paragraph, .Heading, .List_Item:
				if !selectable_buffer_prose(out, &n, frag) {
					return n
				}
			case .Blank:
			}
		}
		if n == before {
			n = before
			continue
		}
		wrote = true
	}
	// Trim leading line breaks and all trailing whitespace so a copied
	// selection never ends with a dangling separator. Leading code indentation
	// stays.
	start := 0
	for start < n && (out[start] == '\n' || out[start] == '\r') {
		start += 1
	}
	for n > start {
		switch out[n - 1] {
		case ' ', '\t', '\n', '\r':
			n -= 1
		case:
			break
		}
		if n > start && (out[n - 1] != ' ' && out[n - 1] != '\t' && out[n - 1] != '\n' && out[n - 1] != '\r') {
			break
		}
	}
	if start > 0 && start < n {
		copy(out[:n - start], out[start:n])
		n -= start
	} else if start >= n {
		n = 0
	}
	return n
}

// ---------------------------------------------------------------- measuring

@(private)
selectable_make_map :: proc(
	block: int,
	kind: Selectable_Block_Kind,
	text: string,
	run: ^odui_shape.Shaped_Run,
	lines: []odui_shape.Line_Span,
	rect: [4]f32,
	padding: [4]f32,
	flat_start: int,
	line_height: f32,
	allocator := context.allocator,
) -> Selectable_Block_Map {
	m := Selectable_Block_Map{
		block       = block,
		kind        = kind,
		text        = text,
		run         = run,
		lines       = lines,
		line_height = line_height,
		rect        = rect,
		content     = {
			rect[0] + padding[0],
			rect[1] + padding[1],
			rect[2] - padding[2],
			rect[3] - padding[3],
		},
		flat_start = flat_start,
		flat_end   = flat_start + len(text),
	}
	if m.content[2] < m.content[0] {
		m.content[2] = m.content[0]
	}
	if m.content[3] < m.content[1] {
		m.content[3] = m.content[1]
	}
	if m.line_height <= 0 {
		m.line_height = 1
	}
	if len(m.lines) == 0 {
		// An empty block still owns one line, so a click doesn't fall through
		// to a neighbour.
		m.lines = make([]odui_shape.Line_Span, 1, allocator)
		m.lines[0] = {}
	}
	return m
}

// selectable_measure_text shapes and wraps one block without a window. This is
// the bridge tests (and custom renderers) use to obtain a Selectable_Block_Map
// whose geometry matches what core's .Wrap_Text pass produces.
selectable_measure_text :: proc(
	fs: ^odui_shape.Font_System,
	text: string,
	style: odui_shape.Shape_Style,
	size_px: f32,
	width_px: f32,
	dpi_scale: f32,
	rect: [4]f32,
	padding: [4]f32,
	flat_start: int,
	allocator := context.allocator,
	block := 0,
	kind := Selectable_Block_Kind.Paragraph,
) -> Selectable_Block_Map {
	run: ^odui_shape.Shaped_Run
	var_lines: []odui_shape.Line_Span
	height: f32
	if fs != nil && text != "" {
		run = odui_shape.shape_run_styled(fs, text, style, size_px, dpi_scale)
		max_w := max(0, width_px - padding[0] - padding[2])
		lines, _, _ := odui_shape.wrap_run(run, max_w, allocator)
		var_lines = lines
		height = run.line_height
	} else if fs != nil {
		// Empty block: ask the font system for the face's line height.
		run = odui_shape.shape_run_styled(fs, "", style, size_px, dpi_scale)
		var_lines = make([]odui_shape.Line_Span, 1, allocator)
		height = run.line_height
	} else {
		var_lines = make([]odui_shape.Line_Span, 1, allocator)
		height = size_px
	}
	if height <= 0 {
		height = size_px > 0 ? size_px : 1
	}
	return selectable_make_map(block, kind, text, run, var_lines, rect, padding, flat_start, height, allocator)
}

@(private)
selectable_part_style :: proc(
	fs: ^odui_shape.Font_System,
	part: Rich_Part,
	base_size_dip: f32,
	base_weight: u16,
	base_family: string,
	dpi_scale: f32,
) -> (
	style: odui_shape.Shape_Style,
	size_px: f32,
	size_dip: f32,
) {
	size_dip = part.size_dip > 0 ? part.size_dip : base_size_dip
	size_px = odui_base.dip_to_px(size_dip, dpi_scale)
	if fs != nil {
		style = odui_shape.shape_style_for_font_id(fs, part.font_id, size_px)
	}
	if part.font_family != "" {
		style.face.family = part.font_family
	} else if base_family != "" {
		style.face.family = base_family
	}
	if part.font_weight != 0 {
		style.face.weight = part.font_weight
	} else if base_weight != 0 {
		style.face.weight = base_weight
	}
	if part.font_optical != 0 {
		style.face.optical = part.font_optical
	}
	style.face.italic = part.font_italic
	return
}

// selectable_measure_parts shapes and wraps a rich-part block per Rich_Part
// using each part's font weight, italic, size, and family.
selectable_measure_parts :: proc(
	fs: ^odui_shape.Font_System,
	parts: []Rich_Part,
	base_size_dip: f32,
	base_weight: u16,
	base_color: [4]f32,
	base_family: string,
	dpi_scale: f32,
	width_px: f32,
	rect: [4]f32,
	padding: [4]f32,
	flat_start: int,
	allocator := context.allocator,
	block := 0,
	kind := Selectable_Block_Kind.Paragraph,
) -> Selectable_Block_Map {
	_ = base_color
	plain := selectable_block_plain_text({parts = parts, kind = kind}, allocator)
	max_w := max(0, width_px - padding[0] - padding[2])
	base_px := odui_base.dip_to_px(base_size_dip, dpi_scale)
	base_line_h := base_px > 0 ? base_px : 1
	if fs != nil {
		base_style := odui_shape.shape_style_for_font_id(fs, 0, base_px)
		if base_family != "" {
			base_style.face.family = base_family
		}
		if base_weight != 0 {
			base_style.face.weight = base_weight
		}
		_, lh := odui_shape.text_metrics_styled(fs, base_style, base_px)
		if lh > 0 {
			base_line_h = lh
		}
	}

	lines := make([dynamic]Selectable_Rich_Line, 0, 8, allocator)
	cur_segs := make([dynamic]Selectable_Rich_Seg, 0, max(len(parts), 4), allocator)
	cur_line_start := 0
	cur_line_end := 0
	cur_x: f32 = 0
	cur_line_h: f32 = 0
	y_off: f32 = 0

	flush_line := proc(
		lines: ^[dynamic]Selectable_Rich_Line,
		cur_segs: ^[dynamic]Selectable_Rich_Seg,
		cur_line_start: ^int,
		cur_line_end: ^int,
		cur_x: ^f32,
		cur_line_h: ^f32,
		y_off: ^f32,
		base_line_h: f32,
		allocator: runtime.Allocator,
	) {
		lh := cur_line_h^ > 0 ? cur_line_h^ : base_line_h
		if lh <= 0 {
			lh = 1
		}
		segs_slice: []Selectable_Rich_Seg
		if len(cur_segs^) > 0 {
			segs_slice = make([]Selectable_Rich_Seg, len(cur_segs^), allocator)
			copy(segs_slice, cur_segs^[:])
		}
		append(lines, Selectable_Rich_Line{
			byte_start  = cur_line_start^,
			byte_end    = cur_line_end^,
			width       = cur_x^,
			y_offset    = y_off^,
			line_height = lh,
			segs        = segs_slice,
		})
		y_off^ += lh
		clear(cur_segs)
		cur_x^ = 0
		cur_line_h^ = 0
		cur_line_start^ = cur_line_end^
	}

	block_off := 0
	for part, pi in parts {
		if len(part.text) == 0 {
			continue
		}
		style, size_px, _ := selectable_part_style(fs, part, base_size_dip, base_weight, base_family, dpi_scale)
		part_line_h := size_px > 0 ? size_px : base_line_h
		if fs != nil {
			_, lh := odui_shape.text_metrics_styled(fs, style, size_px)
			if lh > 0 {
				part_line_h = lh
			}
		}

		rem := part.text
		for len(rem) > 0 {
			nl := -1
			for bi in 0 ..< len(rem) {
				if rem[bi] == '\n' {
					nl = bi
					break
				}
			}
			seg_text := nl >= 0 ? rem[:nl] : rem
			has_nl := nl >= 0

			for len(seg_text) > 0 {
				avail := max_w > 0 ? max(0, max_w - cur_x) : f32(1e30)
				if fs != nil {
					seg_run := odui_shape.shape_run_styled(fs, seg_text, style, size_px, dpi_scale)
					if seg_run.line_height > 0 {
						part_line_h = max(part_line_h, seg_run.line_height)
					}
					if max_w <= 0 || seg_run.width <= avail + 0.01 {
						append(&cur_segs, Selectable_Rich_Seg{
							part_index = pi,
							byte_start = block_off,
							byte_end   = block_off + len(seg_text),
							x_start    = cur_x,
							width      = seg_run.width,
							run        = seg_run,
							text       = seg_text,
						})
						cur_x += seg_run.width
						cur_line_h = max(cur_line_h, part_line_h)
						block_off += len(seg_text)
						cur_line_end = block_off
						seg_text = ""
					} else {
						wrapped, _, _ := odui_shape.wrap_run(seg_run, avail, allocator)
						if len(wrapped) > 0 && cur_x > 0 && wrapped[0].width > avail + 0.01 {
							flush_line(&lines, &cur_segs, &cur_line_start, &cur_line_end, &cur_x, &cur_line_h, &y_off, base_line_h, allocator)
							continue
						}
						b_end := 0
						if len(wrapped) > 0 && wrapped[0].glyph_count > 0 {
							last_g := int(wrapped[0].first_glyph) + int(wrapped[0].glyph_count) - 1
							b_end = selectable_cluster_end_for_glyph(seg_run, last_g)
						}
						if b_end <= 0 {
							b_end = selectable_utf8_next(seg_text, 0)
						}
						b_end = min(b_end, len(seg_text))
						piece := seg_text[:b_end]
						piece_run := b_end == len(seg_text) ? seg_run : odui_shape.shape_run_styled(fs, piece, style, size_px, dpi_scale)
						append(&cur_segs, Selectable_Rich_Seg{
							part_index = pi,
							byte_start = block_off,
							byte_end   = block_off + b_end,
							x_start    = cur_x,
							width      = piece_run.width,
							run        = piece_run,
							text       = piece,
						})
						cur_x += piece_run.width
						cur_line_h = max(cur_line_h, part_line_h)
						block_off += b_end
						cur_line_end = block_off
						seg_text = seg_text[b_end:]
						if len(seg_text) > 0 {
							flush_line(&lines, &cur_segs, &cur_line_start, &cur_line_end, &cur_x, &cur_line_h, &y_off, base_line_h, allocator)
						}
					}
				} else {
					w := f32(len(seg_text)) * size_px * 0.5
					append(&cur_segs, Selectable_Rich_Seg{
						part_index = pi,
						byte_start = block_off,
						byte_end   = block_off + len(seg_text),
						x_start    = cur_x,
						width      = w,
						run        = nil,
						text       = seg_text,
					})
					cur_x += w
					cur_line_h = max(cur_line_h, part_line_h)
					block_off += len(seg_text)
					cur_line_end = block_off
					seg_text = ""
				}
			}

			if has_nl {
				flush_line(&lines, &cur_segs, &cur_line_start, &cur_line_end, &cur_x, &cur_line_h, &y_off, base_line_h, allocator)
				block_off += 1
				cur_line_start = block_off
				cur_line_end = block_off
				rem = rem[nl + 1:]
			} else {
				rem = ""
			}
		}
	}

	if len(cur_segs) > 0 || len(lines) == 0 {
		flush_line(&lines, &cur_segs, &cur_line_start, &cur_line_end, &cur_x, &cur_line_h, &y_off, base_line_h, allocator)
	}

	m := selectable_make_map(block, kind, plain, nil, nil, rect, padding, flat_start, base_line_h, allocator)
	m.rich_lines = lines[:]
	return m
}

// selectable_measure_box builds the same map for a laid-out box: the run uses
// the box's face and the wrap width matches core's pass 3.
@(private)
selectable_measure_box :: proc(
	cx: ^Context,
	b: ^core.Box,
	rect: [4]f32,
	flat_start: int,
	allocator: runtime.Allocator,
) -> Selectable_Block_Map {
	fs := (^odui_shape.Font_System)(cx.fs)
	w := max(0, rect[2] - rect[0] - core.content_span(b, 0))
	run: ^odui_shape.Shaped_Run
	lines: []odui_shape.Line_Span
	height: f32
	if fs != nil {
		run = core.shape_run_box(fs, b, b.text, cx.dpi_scale)
		if b.text != "" && w > 0 {
			lines, _, _ = odui_shape.wrap_run(run, w, allocator)
		}
		height = run.line_height
	}
	insets := [4]f32{core.content_lo(b, 0), core.content_lo(b, 1), core.content_hi(b, 0), core.content_hi(b, 1)}
	return selectable_make_map(0, .Paragraph, b.text, run, lines, rect, insets, flat_start, height, allocator)
}

// ---------------------------------------------------------------- drawing / UI

@(private)
selectable_take_copy :: proc(cx: ^Context, column_id: core.Box_ID) -> bool {
	if cx.input.consumed || .Text_Input in cx.win.focus_ctx_bits || cx.win.focus_id != column_id {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != core.VK_C || .Ctrl not_in chord.mods {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return true
	}
	return false
}

@(private)
selectable_update_text_sel :: proc(
	blocks: []Selectable_Block,
	maps: []Selectable_Block_Map,
	boxes: []^core.Box,
	lo, hi: int,
) {
	count := min(min(len(blocks), len(maps)), len(boxes))
	for i in 0 ..< count {
		if boxes[i] == nil {
			continue
		}
		m := maps[i]
		text_len := len(m.text)
		a := clamp(lo - m.flat_start, 0, text_len)
		b := clamp(hi - m.flat_start, 0, text_len)
		has_sel := hi > m.flat_start && lo < m.flat_end && b > a
		if len(m.rich_lines) > 0 {
			row := boxes[i].first
			for rl in m.rich_lines {
				if row == nil {
					break
				}
				leaf := row.first
				for seg in rl.segs {
					if leaf == nil {
						break
					}
					if has_sel && b > seg.byte_start && a < seg.byte_end {
						sa := clamp(a - seg.byte_start, 0, len(seg.text))
						sb := clamp(b - seg.byte_start, 0, len(seg.text))
						leaf.text_sel = sb > sa ? [2]int{sa, sb} : [2]int{}
					} else {
						leaf.text_sel = {}
					}
					leaf = leaf.next
				}
				row = row.next
			}
			continue
		}
		if has_sel {
			boxes[i].text_sel = {a, b}
		} else {
			boxes[i].text_sel = {}
		}
	}
}

@(private)
selectable_click_count :: proc(state: ^Selectable_Document_State, block: int, frame: u64) -> int {
	if state.click_block == block && frame >= state.click_frame && frame - state.click_frame <= core.DOUBLE_CLICK_FRAMES {
		state.click_count = state.click_count >= 3 ? 1 : state.click_count + 1
	} else {
		state.click_count = 1
	}
	state.click_block = block
	state.click_frame = frame
	return int(state.click_count)
}

@(private)
selectable_document_clip :: proc(cx: ^Context, column: ^core.Box) -> [4]f32 {
	win := [4]f32{0, 0, f32(cx.win.physical_size[0]), f32(cx.win.physical_size[1])}
	// The nearest scrollable ancestor's previous rect is the visible viewport;
	// its children's rects already include the scroll offset.
	for p := column.parent; p != nil; p = p.parent {
		if .Scrollable in p.flags {
			r := core.box_prev_rect(cx, p.id)
			if r[2] > r[0] && r[3] > r[1] {
				x0 := max(win[0], r[0] + core.content_lo(p, 0))
				y0 := max(win[1], r[1] + core.content_lo(p, 1))
				x1 := min(win[2], r[2] - core.content_hi(p, 0))
				y1 := min(win[3], r[3] - core.content_hi(p, 1))
				return {x0, y0, x1, y1}
			}
			break
		}
	}
	return win
}

// selectable_document builds a multi-block selectable document. The caller
// owns `state`; pass `salt` when the call sits in a loop. Selection is drawn by
// each block's own wrapped text pass (Box.text_sel), so the highlight sits
// behind the glyphs and uses one rectangle per visual line.
selectable_document :: proc(
	cx: ^Context,
	state: ^Selectable_Document_State,
	blocks: []Selectable_Block,
	opts: Selectable_Document_Options = {},
	loc := #caller_location,
) -> (res: Selectable_Document_Result) {
	if cx == nil || cx.win == nil || state == nil || len(blocks) == 0 {
		return
	}
	if !state.initialized {
		state.anchor = -1
		state.cursor = -1
		state.initialized = true
	}
	count := min(len(blocks), SELECTABLE_MAX_BLOCKS)
	if count <= 0 {
		return
	}
	the := cx.theme
	gap := opts.gap > 0 ? opts.gap : the.metrics.space_sm
	width := opts.width_dip
	alloc := virtual.arena_allocator(cx.arena)

	starts := make([]int, count, alloc)
	total, _ := selectable_flat_starts(blocks[:count], starts)
	maps := make([]Selectable_Block_Map, count, alloc)
	boxes := make([]^core.Box, count, alloc)

	column_spec := opts.size
	if column_spec[0].kind == .Fixed && column_spec[0].value == 0 && column_spec[1].kind == .Fixed && column_spec[1].value == 0 {
		column_spec = {width > 0 ? fixed(width) : SIZE_FILL, SIZE_FIT}
	}
	column := core.push_box(cx, {
		label       = "selectable-document",
		salt        = opts.salt,
		flags       = {.Focusable},
		layout_axis = .Vertical,
		size_spec   = column_spec,
		gap         = gap,
	}, loc)
	if column == nil {
		return
	}
	column_id := column.id
	clip := selectable_document_clip(cx, column)

	lo, hi := selectable_flat_range(state, total)

	for block, i in blocks {
		if i >= count {
			break
		}
		size, weight, color, family, padding, bg, radius := selectable_block_visual(the, block, opts)
		bw := width > 0 ? fixed(width) : SIZE_FILL
		if len(block.parts) > 0 {
			flags := core.Box_Flags{.Clickable}
			if block.kind == .Code {
				flags += {.Draw_Bg}
			}
			b := core.push_box(cx, {
				label       = "selectable-rich-block",
				salt        = opts.salt + uintptr(i) * 131 + 1,
				flags       = flags,
				layout_axis = .Vertical,
				size_spec   = {bw, SIZE_FIT},
				padding     = padding,
				gap         = 0,
				style       = {
					bg_color     = bg,
					corner_radii = {radius, radius, radius, radius},
				},
				cursor = .Text,
			}, loc)
			if b == nil {
				continue
			}
			boxes[i] = b
			prev := core.box_prev_rect(cx, b.id)
			wrap_w := prev[2] - prev[0]
			if wrap_w <= 0 {
				if width > 0 {
					wrap_w = odui_base.dip_to_px(width, cx.dpi_scale)
				} else {
					wrap_w = f32(cx.win.physical_size[0])
				}
			}
			fs := (^odui_shape.Font_System)(cx.fs)
			m := selectable_measure_parts(fs, block.parts, size, weight, color, family, cx.dpi_scale, wrap_w, prev, padding, starts[i], alloc, i, block.kind)
			maps[i] = m
			dpi := cx.dpi_scale > 0 ? cx.dpi_scale : 1
			for rl, li in m.rich_lines {
				line_dip := f32(i32(rl.line_height + 0.5)) / dpi
				row := core.push_box(cx, {
					label       = "selectable-rich-line",
					salt        = uintptr(li),
					layout_axis = .Horizontal,
					size_spec   = {core.size_children(), fixed(line_dip)},
					gap         = 0,
				}, loc)
				if row == nil {
					continue
				}
				for seg, si in rl.segs {
					part := block.parts[seg.part_index]
					p_color := part.color
					if p_color == ([4]f32{}) {
						p_color = color
					}
					p_size := part.size_dip > 0 ? part.size_dip : size
					p_weight := part.font_weight != 0 ? part.font_weight : weight
					p_family := part.font_family != "" ? part.font_family : family
					leaf := core.leaf(cx, {
						label     = "selectable-rich-part",
						salt      = uintptr(si),
						flags     = {.Draw_Text, .Align_Baseline},
						size_spec = {core.size_text(), core.size_text()},
						style     = {
							text_color              = p_color,
							font_size_dip           = p_size,
							font_id                 = part.font_id,
							font_family             = p_family,
							font_weight             = p_weight,
							font_italic             = part.font_italic,
							underline_wave          = part.underline_wave,
							underline_thickness_dip = part.underline_thickness_dip,
							underline_offset_dip    = part.underline_offset_dip,
							text_background_color   = part.background_color,
							selection_color         = the.colors.selection,
						},
						text = seg.text,
					}, loc)
					if leaf != nil {
						if part.underline || part.strike {
							leaf.style.underline_color = p_color
						}
						if part.underline {
							leaf.text_underline = {0, len(seg.text)}
						}
						if part.strike {
							leaf.text_strike = {0, len(seg.text)}
						}
					}
				}
				core.pop_box(cx)
			}
			core.pop_box(cx)
			continue
		}
		height_spec := block.kind == .Blank ? fixed(size * 1.4) : text_size()
		// Clickable is not for a click Response: it gives the block Cached_Box
		// state, which is where box_prev_rect (the pointer mapping's geometry)
		// is published after layout.
		flags := core.Box_Flags{.Draw_Text, .Wrap_Text, .Clickable}
		if block.kind == .Code {
			flags += {.Draw_Bg}
		}
		b := core.push_box(cx, {
			label       = "selectable-block",
			salt        = opts.salt + uintptr(i) * 131 + 1,
			flags       = flags,
			size_spec   = {bw, height_spec},
			padding     = padding,
			style       = {
				text_color      = color,
				bg_color        = bg,
				corner_radii    = {radius, radius, radius, radius},
				font_size_dip   = size,
				font_weight     = weight,
				font_family     = family,
				selection_color = the.colors.selection,
			},
			text   = block.text,
			cursor = .Text,
		}, loc)
		if b == nil {
			continue
		}
		boxes[i] = b
		prev := core.box_prev_rect(cx, b.id)
		m := selectable_measure_box(cx, b, prev, starts[i], alloc)
		m.block = i
		m.kind = block.kind
		// selectable_measure_box records an empty text as Paragraph; keep the
		// caller's kind for copy and tests.
		maps[i] = m
		a := clamp(lo - m.flat_start, 0, len(block.text))
		z := clamp(hi - m.flat_start, 0, len(block.text))
		if hi > m.flat_start && lo < m.flat_end && z > a {
			b.text_sel = {a, z}
		}
		core.pop_box(cx)
	}

	// Pointer: a press starts a drag (or word/block selection on a repeated
	// click), a held left button extends it, release ends it. Events are used
	// rather than the release-only Response so a drag begins under the cursor.
	changed := false
	if !cx.input.consumed {
		for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
			if ev.button != .Left {
				continue
			}
			if !ev.down {
				if state.dragging {
					state.dragging = false
					changed = true
				}
				continue
			}
			bi, _, ok := selectable_hit_index(maps, ev.pos, clip)
			if !ok || bi < 0 {
				continue
			}
			// Only the topmost box may start a selection; an overlay in front
			// of the document must keep the press.
			if cx.win.pointer_capture != 0 && boxes[bi] != nil && cx.win.pointer_capture != boxes[bi].id && cx.win.pointer_capture != column_id {
				continue
			}
			flat, hit := selectable_hit(maps, ev.pos, clip)
			if !hit {
				continue
			}
			cnt := selectable_click_count(state, bi, cx.win.frame_index)
			if selectable_select_at(state, maps, flat, cnt, .Shift in ev.mods) {
				cx.win.focus_id = column_id
				cx.win.needs_redraw = true
				changed = true
			}
		}
		if state.dragging && .Left in cx.input.buttons_down && cx.input.mouse_pos_valid {
			if flat, ok := selectable_hit(maps, cx.input.mouse_pos, clip); ok {
				if selectable_drag_to(state, flat, total) {
					changed = true
				}
			}
		}
		if state.dragging && .Left not_in cx.input.buttons_down {
			state.dragging = false
			changed = true
		}

		// Keyboard extends the selection while the document owns focus.
		if cx.win.focus_id == column_id {
			for i in 0 ..< cx.input.key_count {
				chord := cx.input.key_chords[i]
				if chord.vk_code == core.VK_C && .Ctrl in chord.mods {
					continue // copy is handled below
				}
				if selectable_apply_key(state, maps, total, chord.vk_code, chord.mods) {
					cx.input.consumed = true
					cx.win.needs_redraw = true
					changed = true
					break
				}
			}
		}
	}

	lo, hi = selectable_flat_range(state, total)
	state.active = hi > lo
	res.range_start = lo
	res.range_end = hi
	res.has_selection = hi > lo
	selectable_update_text_sel(blocks, maps, boxes, lo, hi)

	if res.has_selection && selectable_take_copy(cx, column_id) {
		buf := make([]u8, total + count + 2, alloc)
		n := selectable_copy_plain(buf, blocks, starts, lo, hi)
		if n > 0 && cx.win.clipboard_set != nil {
			_ = cx.win.clipboard_set(cx.win.clipboard_data, string(buf[:n]))
			res.copied = true
		}
	}
	if changed {
		cx.win.needs_redraw = true
	}
	core.pop_box(cx)
	return
}

// selectable_text keeps the original paragraph API. It now wraps, because the
// document model underneath does; callers that need code/heading blocks use
// selectable_document directly.
selectable_text :: proc(
	cx: ^Context,
	state: ^Selectable_Text_State,
	paragraphs: []string,
	opts: Selectable_Text_Options = {},
	loc := #caller_location,
) -> (res: Selectable_Text_Result) {
	if cx == nil || cx.win == nil || state == nil || len(paragraphs) == 0 {
		return
	}
	blocks: [SELECTABLE_MAX_PARAGRAPHS]Selectable_Block
	count := min(len(paragraphs), SELECTABLE_MAX_PARAGRAPHS)
	for i in 0 ..< count {
		blocks[i] = {text = paragraphs[i], kind = .Paragraph}
	}
	dopts := Selectable_Document_Options{
		salt        = opts.salt,
		width_dip   = opts.width_dip,
		gap         = opts.gap > 0 ? opts.gap : 4,
		role        = opts.role,
		size        = opts.size,
		mono_family = "",
	}
	dr := selectable_document(cx, state, blocks[:count], dopts, loc)
	res.has_selection = dr.has_selection
	res.copied = dr.copied
	return
}

// selectable_text_clear drops the current range, for a page's Clear action.
selectable_text_clear :: proc(state: ^Selectable_Text_State) {
	if state == nil {
		return
	}
	state.anchor = -1
	state.cursor = -1
	state.dragging = false
	state.active = false
	state.preferred_valid = false
}
