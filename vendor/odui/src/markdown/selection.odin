package odui_markdown

// Opt-in selection over Markdown blocks. markdown_view stays pure: callers own
// Selection_State and drive these helpers from their own input handling.
//
// A Selection stores byte anchors into the same source string passed to
// markdown_parse/markdown_view, so ranges normalize on demand and dragging
// backwards works everywhere. Callers turn a block-relative byte into a source
// anchor with selection_begin/selection_extend and draw highlights from
// selection_spans (which reports byte ranges inside each Block.text).
//
// Copy has two modes. Markdown keeps the exact source bytes. Plain_Text strips
// block and inline syntax, collapses prose whitespace, keeps code line breaks,
// and turns a block boundary into a line break; a Blank or Rule block between
// two selected blocks becomes a blank line. Plain text allocates from the frame
// arena only, and falls back to the Markdown slice when there is no arena.

import "core:mem/virtual"
import "core:strings"

import core "odui:core"

// Selection_Byte is a byte offset into the Markdown source. Offsets may sit on
// any byte; callers placing them from shaped text should use UTF-8 boundaries.
Selection_Byte :: int

Copy_Mode :: enum u8 { Markdown, Plain_Text }

Selection :: struct {
	active: bool,
	anchor: Selection_Byte, // source byte where the drag started
	cursor: Selection_Byte, // source byte under the pointer/caret
}

Selection_Range :: struct {
	start: int, // normalized, inclusive
	end:   int, // exclusive
}

// Selection_Span is one block's highlighted range: [start, end) inside that
// block's Block.text, not inside the whole source. Textless blocks are skipped.
Selection_Span :: struct {
	block: int, // index into the Block slice given to selection_spans
	start: int,
	end:   int,
}

// Selection_State is caller-owned state for drag and Ctrl/Cmd+C. The helpers
// below are the only writers; markdown_view never reads it.
Selection_State :: struct {
	sel:       Selection,
	dragging:  bool,
	copied:    bool,   // last selection_copy_chord saw the chord and copied text
	last_copy: string, // last copied text (frame-arena lifetime for Plain_Text)
}

selection_init :: proc(anchor, cursor: int) -> Selection {
	return Selection{active = true, anchor = anchor, cursor = cursor}
}

selection_clear :: proc(sel: ^Selection) {
	if sel != nil {
		sel^ = {}
	}
}

selection_state_clear :: proc(st: ^Selection_State) {
	if st != nil {
		st^ = {}
	}
}

// selection_range clamps both anchors to the source and orders them.
selection_range :: proc(sel: Selection, src_len: int) -> Selection_Range {
	if !sel.active || src_len <= 0 {
		return Selection_Range{}
	}
	lo := clamp(sel.anchor, 0, src_len)
	hi := clamp(sel.cursor, 0, src_len)
	if lo > hi {
		lo, hi = hi, lo
	}
	return Selection_Range{start = lo, end = hi}
}

selection_is_empty :: proc(sel: Selection, src_len: int) -> bool {
	r := selection_range(sel, src_len)
	return r.start >= r.end
}

// selection_source returns the exact Markdown source bytes selected. It never
// allocates and returns "" for an inactive or empty selection.
selection_source :: proc(src: string, sel: Selection) -> string {
	r := selection_range(sel, len(src))
	if r.start >= r.end {
		return ""
	}
	return src[r.start:r.end]
}

// selection_block_span recovers the source byte span of a block's visible
// Block.text. The block must come from markdown_parse(src): the span is derived
// from the text slice and verified against src, so a fabricated block reports
// ok = false instead of yielding a bogus anchor.
selection_block_span :: proc(src: string, b: Block) -> (start, end: int, ok: bool) {
	if len(src) == 0 || len(b.text) == 0 {
		return 0, 0, false
	}
	base := uintptr(raw_data(src))
	ptr := uintptr(raw_data(b.text))
	if ptr < base {
		return 0, 0, false
	}
	start = int(ptr - base)
	end = start + len(b.text)
	if start < 0 || end > len(src) {
		return 0, 0, false
	}
	// The offset comes from the text slice, so this check catches a slice from
	// another buffer whose address happens to land inside src.
	if src[start:end] != b.text {
		return 0, 0, false
	}
	return start, end, true
}

// selection_point converts a byte inside Block.text into a source byte. `byte`
// is clamped to the text length; ok is false when the block does not slice src.
selection_point :: proc(src: string, b: Block, byte: int) -> (offset: int, ok: bool) {
	start, end, good := selection_block_span(src, b)
	if !good {
		return 0, false
	}
	return start + clamp(byte, 0, end - start), true
}

// selection_begin starts a fresh drag anchored at `byte` inside `b`.
selection_begin :: proc(st: ^Selection_State, src: string, b: Block, byte: int) -> bool {
	if st == nil {
		return false
	}
	offset, ok := selection_point(src, b, byte)
	if !ok {
		return false
	}
	st.sel = Selection{active = true, anchor = offset, cursor = offset}
	st.dragging = true
	return true
}

// selection_extend moves the drag's cursor, keeping the original anchor. It
// does nothing unless a drag is in progress.
selection_extend :: proc(st: ^Selection_State, src: string, b: Block, byte: int) -> bool {
	if st == nil || !st.dragging {
		return false
	}
	offset, ok := selection_point(src, b, byte)
	if !ok {
		return false
	}
	st.sel.cursor = offset
	return true
}

// selection_end finishes the drag and returns the selection.
selection_end :: proc(st: ^Selection_State) -> Selection {
	if st == nil {
		return Selection{}
	}
	st.dragging = false
	return st.sel
}

// selection_spans writes one span per block whose visible text intersects the
// selection, in block order. `out` caps the write; the return value is the
// number written. Inactive, empty, textless and fabricated blocks contribute
// nothing.
selection_spans :: proc(
	src: string,
	blocks: []Block,
	sel: Selection,
	out: []Selection_Span,
) -> int {
	r := selection_range(sel, len(src))
	if r.start >= r.end || len(blocks) == 0 || len(out) == 0 {
		return 0
	}
	n := 0
	for b, i in blocks {
		if n >= len(out) {
			break
		}
		start, end, ok := selection_block_span(src, b)
		if !ok {
			continue
		}
		lo := max(r.start, start)
		hi := min(r.end, end)
		if lo >= hi {
			continue
		}
		out[n] = Selection_Span{block = i, start = lo - start, end = hi - start}
		n += 1
	}
	return n
}

// selection_text returns the selected bytes for `mode`. Markdown is a source
// slice; Plain_Text allocates from cx's frame arena.
selection_text :: proc(
	cx: ^core.Context,
	src: string,
	sel: Selection,
	mode := Copy_Mode.Markdown,
) -> string {
	switch mode {
	case .Markdown:
		return selection_source(src, sel)
	case .Plain_Text:
		return selection_plain_text(cx, src, sel)
	}
	return ""
}

@(private)
SELECTION_VK_C :: u16(0x43)

// selection_copy_chord handles Ctrl/Cmd+C for this frame without consuming
// input. macOS maps Command to .Ctrl at the platform boundary, so one check
// covers both; Ctrl+Alt+C is left alone. The first matching chord wins, and an
// already-consumed frame (a rebuild pass or a focused editor that handled the
// chord) is left alone. `copied` is true only when the selection was non-empty:
// the extracted text is stored in st.last_copy and written to the window
// clipboard when one exists.
selection_copy_chord :: proc(
	st: ^Selection_State,
	cx: ^core.Context,
	src: string,
	mode := Copy_Mode.Markdown,
) -> (handled: bool, copied: bool) {
	handled = false
	copied = false
	if st == nil {
		return false, false
	}
	if cx == nil || cx.input.consumed {
		return false, false
	}
	st.copied = false
	for chord in cx.input.key_chords[:cx.input.key_count] {
		if chord.vk_code != SELECTION_VK_C || .Ctrl not_in chord.mods || .Alt in chord.mods {
			continue
		}
		handled = true
		if selection_is_empty(st.sel, len(src)) {
			break
		}
		text := selection_text(cx, src, st.sel, mode)
		if len(text) == 0 {
			break
		}
		st.last_copy = text
		st.copied = true
		copied = true
		if cx.win.clipboard_set != nil {
			_ = cx.win.clipboard_set(cx.win.clipboard_data, text)
		}
		break
	}
	return
}

// ---------------------------------------------------------------- plain text

@(private)
Selection_Buffer :: struct {
	dst:           []u8,
	n:             int,
	pending_space: bool,
	ok:            bool,
}

@(private)
selection_buf_byte :: proc(b: ^Selection_Buffer, ch: u8) -> bool {
	if !b.ok {
		return false
	}
	if b.n >= len(b.dst) {
		b.ok = false
		return false
	}
	b.dst[b.n] = ch
	b.n += 1
	return true
}

// selection_buf_raw appends bytes unchanged. Callers clear pending_space first
// when the raw run starts a new line.
@(private)
selection_buf_raw :: proc(b: ^Selection_Buffer, s: string) -> bool {
	if !b.ok {
		return false
	}
	if b.n + len(s) > len(b.dst) {
		b.ok = false
		return false
	}
	copy(b.dst[b.n:], s)
	b.n += len(s)
	return true
}

// selection_buf_collapse appends prose, turning any whitespace run into one
// space and holding a trailing space until the next visible byte.
@(private)
selection_buf_collapse :: proc(b: ^Selection_Buffer, s: string) -> bool {
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case ' ', '\t', '\n', '\r':
			b.pending_space = true
		case:
			if b.pending_space && b.n > 0 {
				if !selection_buf_byte(b, ' ') {
					return false
				}
			}
			b.pending_space = false
			if !selection_buf_byte(b, ch) {
				return false
			}
		}
	}
	return b.ok
}

// selection_buf_flush_space materializes a pending prose space before a raw
// run so the run itself keeps its bytes unchanged.
@(private)
selection_buf_flush_space :: proc(b: ^Selection_Buffer) -> bool {
	if b.pending_space && b.n > 0 {
		b.pending_space = false
		return selection_buf_byte(b, ' ')
	}
	b.pending_space = false
	return true
}

@(private)
selection_buf_break :: proc(b: ^Selection_Buffer, blank: bool) -> bool {
	b.pending_space = false
	if blank {
		return selection_buf_raw(b, "\n\n")
	}
	return selection_buf_raw(b, "\n")
}

// selection_put_inline_plain writes a block fragment with inline markup
// removed. The span buffer is sized from the fragment length (one span consumes
// at least one source byte), so the parse never truncates.
@(private)
selection_put_inline_plain :: proc(cx: ^core.Context, b: ^Selection_Buffer, text: string) -> bool {
	if len(text) == 0 {
		return true
	}
	spans := markdown_inline_alloc_spans(cx, len(text))
	if spans == nil {
		// The arena could not hold the parse; fail so the caller can fall back
		// to the exact Markdown slice instead of silently keeping markers.
		return false
	}
	n := markdown_parse_inline(text, spans)
	if n <= 0 {
		return selection_buf_collapse(b, text)
	}
	for span in spans[:n] {
		#partial switch span.kind {
		case .Code:
			// Code span bodies keep their exact bytes, including runs of
			// spaces; only the prose space before them is normalized.
			if !selection_buf_flush_space(b) {
				return false
			}
			if !selection_buf_raw(b, span.text) {
				return false
			}
		case:
			if !selection_buf_collapse(b, span.text) {
				return false
			}
		}
	}
	return true
}

@(private)
selection_table_delimiter_row :: proc(line: string) -> bool {
	has_dash := false
	for i in 0 ..< len(line) {
		switch line[i] {
		case '-':
			has_dash = true
		case '|', ':', ' ', '\t', '\r':
		case:
			return false
		}
	}
	return has_dash
}

// selection_put_table_plain writes table rows as space-separated cell text and
// drops the delimiter row, so copied tables read as plain lines.
@(private)
selection_put_table_plain :: proc(cx: ^core.Context, b: ^Selection_Buffer, text: string) -> bool {
	start := 0
	first_row := true
	for start <= len(text) {
		end := start
		for end < len(text) && text[end] != '\n' {
			end += 1
		}
		line := strings.trim_space(text[start:end])
		if len(line) > 0 && !selection_table_delimiter_row(line) {
			inner := line
			if inner[0] == '|' {
				inner = inner[1:]
			}
			if len(inner) > 0 && inner[len(inner)-1] == '|' {
				inner = inner[:len(inner)-1]
			}
			if !first_row && !selection_buf_break(b, false) {
				return false
			}
			first_row = false
			cell_start := 0
			cell_index := 0
			for cell_end in 0 ..= len(inner) {
				if cell_end < len(inner) && inner[cell_end] != '|' {
					continue
				}
				cell := strings.trim_space(inner[cell_start:cell_end])
				if cell_index > 0 {
					b.pending_space = true
				}
				if !selection_put_inline_plain(cx, b, cell) {
					return false
				}
				cell_start = cell_end + 1
				cell_index += 1
			}
		}
		if end >= len(text) {
			break
		}
		start = end + 1
	}
	return b.ok
}

// selection_put_block_plain writes one block's selected fragment. Textless
// blocks never reach here because the caller skips blocks without a span.
@(private)
selection_put_block_plain :: proc(
	cx: ^core.Context,
	b: ^Selection_Buffer,
	block: Block,
	fragment: string,
) -> bool {
	switch block.kind {
	case .Code:
		return selection_buf_raw(b, fragment)
	case .Table:
		return selection_put_table_plain(cx, b, fragment)
	case .Footnote_Def:
		body := fragment
		if strings.has_prefix(body, "[^") {
			if close := strings.index(body, "]:"); close >= 0 {
				body = strings.trim_left_space(body[close + 2:])
			}
		}
		return selection_put_inline_plain(cx, b, body)
	case .Paragraph, .Heading, .Bullet_Item, .Ordered_Item, .Quote, .Rule, .Blank:
		return selection_put_inline_plain(cx, b, fragment)
	}
	return false
}

// selection_plain_text renders the selected blocks as plain text. Prose loses
// its inline markers and collapses whitespace; code keeps its bytes and line
// breaks; adjacent blocks are separated by one line break and a Blank or Rule
// between them by a blank line. The result allocates from the frame arena.
// Without an arena it degrades to the exact Markdown slice rather than lying.
selection_plain_text :: proc(cx: ^core.Context, src: string, sel: Selection) -> string {
	r := selection_range(sel, len(src))
	if r.start >= r.end {
		return ""
	}
	if cx == nil || cx.arena == nil {
		return src[r.start:r.end]
	}

	// One block per source line is a safe upper bound (blank lines are blocks).
	line_cap := 1
	for i in 0 ..< len(src) {
		if src[i] == '\n' {
			line_cap += 1
		}
	}
	raw, err := virtual.arena_alloc(cx.arena, uint(line_cap) * uint(size_of(Block)), uint(align_of(Block)))
	if err != nil || raw == nil {
		return src[r.start:r.end]
	}
	blocks := ([^]Block)(raw_data(raw))[:line_cap]
	nblocks := markdown_parse(src, blocks)
	if nblocks <= 0 {
		return src[r.start:r.end]
	}

	// Plain text never grows past the selected source plus separators.
	need := len(src) + 2 * nblocks + 64
	out_raw, out_err := virtual.arena_alloc(cx.arena, uint(need), 1)
	if out_err != nil || out_raw == nil {
		return src[r.start:r.end]
	}
	buf := Selection_Buffer{dst = ([^]u8)(raw_data(out_raw))[:need], ok = true}

	wrote := false
	pending_blank := false
	for i in 0 ..< nblocks {
		b := blocks[i]
		if b.kind == .Blank || b.kind == .Rule {
			if wrote {
				pending_blank = true
			}
			continue
		}
		start, end, ok := selection_block_span(src, b)
		if !ok {
			continue
		}
		lo := max(r.start, start)
		hi := min(r.end, end)
		if lo >= hi {
			continue
		}
		before_n := buf.n
		before_space := buf.pending_space
		if wrote && !selection_buf_break(&buf, pending_blank) {
			return src[r.start:r.end]
		}
		if !selection_put_block_plain(cx, &buf, b, b.text[lo - start:hi - start]) {
			return src[r.start:r.end]
		}
		if buf.n == before_n {
			// The fragment carried only markup/whitespace; drop its separator.
			buf.n = before_n
			buf.pending_space = before_space
			continue
		}
		wrote = true
		pending_blank = false
	}
	if !buf.ok {
		return src[r.start:r.end]
	}

	// Trim outer line breaks only at the start (leading code indentation stays)
	// and all trailing whitespace so copied prose never ends in a stray run.
	lo := 0
	hi := buf.n
	for lo < hi && (buf.dst[lo] == '\n' || buf.dst[lo] == '\r') {
		lo += 1
	}
	for hi > lo && (buf.dst[hi - 1] == '\n' || buf.dst[hi - 1] == '\r' || buf.dst[hi - 1] == ' ' || buf.dst[hi - 1] == '\t') {
		hi -= 1
	}
	return string(buf.dst[lo:hi])
}
