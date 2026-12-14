package odui_ui

// Block document model and inline-styled editor.
//
// This is a real block model, not a markdown text area: a block stores its
// visible text and non-overlapping inline spans (bold, italic, strike, inline
// code, link). Formatting commands toggle those spans; they never insert
// marker bytes into the text. `document_set_markdown` / `document_to_markdown`
// are the import/export door for markdown.
//
// Storage is caller-owned: `Document` and everything it points at is allocated
// with the allocator passed to `document_init`. The widget allocates only
// per-frame scratch (visual lines, rich-text parts) from the frame arena.
//
// Rendering goes through the existing rich-text path (`core.rich_text`); each
// block supplies its own font size/weight, colour, indent, generated marker and
// background. Markers such as "1.", "•" and the task checkbox are generated
// display leaves; they are not block text.

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

import core "odui:core"

DOCUMENT_MAX_BLOCKS :: 1024
DOCUMENT_MAX_SPANS  :: 8192
DOCUMENT_UNDO_DEPTH :: 32
DOCUMENT_DEFAULT_WIDTH :: 560

Document_Block_Kind :: enum u8 {
	Paragraph,
	Heading,
	Bullet_Item,
	Ordered_Item,
	Task_Item,
	Quote,
	Code,
	Rule,
}

Document_Inline :: enum u8 {
	Bold,
	Italic,
	Underline,
	Strike,
	Code,
	Link,
}

Document_Inline_Set :: distinct bit_set[Document_Inline; u8]

// Document_Span is a styled byte range inside one block. Spans are sorted,
// non-overlapping and use half-open ranges. `link_id` is 1-based into the
// block's link pool (0 = not a link); splitting or moving a span copies the
// integer, so the URL is owned once by the block.
Document_Span :: struct {
	start, end: int,
	styles:     Document_Inline_Set,
	link_id:    int,
}

@(private)
Document_Inline_Segment :: struct {
	start, end: int,
	styles:     Document_Inline_Set,
	link_id:    int,
}

Document_Block :: struct {
	kind:    Document_Block_Kind,
	level:   u8, // Heading: 1..6
	indent:  u8, // List nesting level: 0 = top level, max 8
	checked: bool, // Task_Item
	align:   core.Align, // .Start (default) / .Center / .End
	number:  int, // Ordered_Item start number (<= 0 means 1)
	text:    string, // owned by the document allocator
	spans:   [dynamic]Document_Span,
	links:   [dynamic]string, // owned URLs; link_id is index + 1
}

Document_Position :: struct {
	block: int,
	byte:  int,
}

Document_Snapshot :: struct {
	blocks: [dynamic]Document_Block,
	caret:  Document_Position,
	anchor: Document_Position,
}

Document_Formatting :: struct {
	styles:           Document_Inline_Set, // styles active across the entire selection (or at caret)
	heading:          int,                 // 0 = Body, 1..6 = Heading level
	paragraphs_mixed: bool,
	kind:             Document_Block_Kind,
	all_bullet:       bool,
	all_ordered:      bool,
	all_task:         bool,
	all_quote:        bool,
	all_code:         bool,
	align:            core.Align,
	align_mixed:      bool,
}

Document :: struct {
	blocks:            [dynamic]Document_Block,
	caret:             Document_Position,
	anchor:            Document_Position,
	pending:           Document_Inline_Set, // styles applied to the next typed text
	pending_valid:     bool, // true when pending overrides inherited span styles at caret
	allocator:         mem.Allocator,
	snaps:             [dynamic]Document_Snapshot,
	snap_cursor:       int, // snaps[0..snap_cursor] are applied; snaps[snap_cursor] is current
	revision:          u64,
	last_change_frame: u64, // latches Editor_Result.changed across a rebuild pass
	last_link_frame:   u64, // latches a clicked link across a rebuild pass
	last_link_block:   int,
	last_link_id:      int,
	dragging:          bool,
	drag_unit:         u8, // 1 = char, 2 = word, 3 = block
	drag_start_anchor: Document_Position,
	drag_start_caret:  Document_Position,
}

// Document_Editor_Options configures document_editor. A zero width/padding uses
// the defaults. `autofocus` takes focus only when no other widget is focused.
Document_Editor_Options :: struct {
	salt:       uintptr,
	width_dip:  f32, // 0 = DOCUMENT_DEFAULT_WIDTH
	padding_dip: f32, // 0 = 12
	gap_dip:    f32, // extra stack gap between blocks; 0 = none
	autofocus:  bool,
	// chromeless drops the editor's own field (background, border, focused
	// outline) so a caller can host it inside a container that already draws
	// one - a scrolling field, a dialog, a split pane. Zero keeps the field.
	chromeless: bool,
}

Document_Editor_Result :: struct {
	id:           core.Box_ID,
	focused:      bool,
	changed:      bool,
	caret_block:  int,
	caret_byte:   int,
	anchor_block: int,
	anchor_byte:  int,
	can_undo:     bool,
	can_redo:     bool,
	clicked_link: string, // URL of the link clicked this frame, if any
}

// ------------------------------------------------------------------ storage

@(private)
document_alloc_text :: proc(doc: ^Document, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	buf := make([]u8, len(s), doc.allocator)
	copy(buf, s)
	return string(buf)
}

@(private)
document_free_text :: proc(doc: ^Document, s: string) {
	if len(s) > 0 {
		delete(s, doc.allocator)
	}
}

@(private)
document_block_ensure_spans :: proc(doc: ^Document, b: ^Document_Block) {
	if b.spans == nil {
		b.spans = make([dynamic]Document_Span, 0, 4, doc.allocator)
	}
}

@(private)
document_block_ensure_links :: proc(doc: ^Document, b: ^Document_Block) {
	if b.links == nil {
		b.links = make([dynamic]string, 0, 2, doc.allocator)
	}
}

@(private)
document_block_destroy :: proc(doc: ^Document, b: ^Document_Block) {
	if b == nil {
		return
	}
	document_free_text(doc, b.text)
	for link in b.links {
		document_free_text(doc, link)
	}
	if b.spans != nil {
		delete(b.spans)
	}
	if b.links != nil {
		delete(b.links)
	}
	b^ = {}
}

@(private)
document_clear_blocks :: proc(doc: ^Document) {
	for i in 0 ..< len(doc.blocks) {
		document_block_destroy(doc, &doc.blocks[i])
	}
	clear(&doc.blocks)
}

@(private)
document_link_add :: proc(doc: ^Document, b: ^Document_Block, url: string) -> int {
	if url == "" {
		return 0
	}
	for link, i in b.links {
		if link == url {
			return i + 1
		}
	}
	document_block_ensure_links(doc, b)
	append(&b.links, document_alloc_text(doc, url))
	return len(b.links)
}

@(private)
document_link_url :: proc(b: ^Document_Block, id: int) -> string {
	if id <= 0 || id > len(b.links) {
		return ""
	}
	return b.links[id - 1]
}

@(private)
document_block_append :: proc(doc: ^Document, kind: Document_Block_Kind, level: u8 = 0) -> int {
	if len(doc.blocks) >= DOCUMENT_MAX_BLOCKS {
		return -1
	}
	b := Document_Block {
		kind   = kind,
		level  = clamp(level, 0, 6),
		number = 1,
	}
	append(&doc.blocks, b)
	return len(doc.blocks) - 1
}

@(private)
document_block_insert_at :: proc(doc: ^Document, at: int, b: Document_Block) -> int {
	if len(doc.blocks) >= DOCUMENT_MAX_BLOCKS {
		return -1
	}
	at_i := clamp(at, 0, len(doc.blocks))
	append(&doc.blocks, Document_Block{})
	for i := len(doc.blocks) - 1; i > at_i; i -= 1 {
		doc.blocks[i] = doc.blocks[i - 1]
	}
	doc.blocks[at_i] = b
	return at_i
}

@(private)
document_block_remove :: proc(doc: ^Document, at: int) {
	if at < 0 || at >= len(doc.blocks) || len(doc.blocks) == 1 {
		return
	}
	document_block_destroy(doc, &doc.blocks[at])
	for i in at ..< len(doc.blocks) - 1 {
		doc.blocks[i] = doc.blocks[i + 1]
	}
	resize(&doc.blocks, len(doc.blocks) - 1)
}

@(private)
document_block_set_text :: proc(doc: ^Document, b: ^Document_Block, s: string) {
	if s == b.text {
		return
	}
	new_text := document_alloc_text(doc, s)
	old := b.text
	b.text = new_text
	document_free_text(doc, old)
}

@(private)
document_block_copy :: proc(doc: ^Document, src: ^Document_Block) -> Document_Block {
	dst := Document_Block {
		kind    = src.kind,
		level   = src.level,
		indent  = src.indent,
		checked = src.checked,
		align   = src.align,
		number  = src.number,
		text    = document_alloc_text(doc, src.text),
	}
	if src.spans != nil {
		dst.spans = make([dynamic]Document_Span, 0, len(src.spans), doc.allocator)
		for span in src.spans {
			append(&dst.spans, span)
		}
	}
	if src.links != nil {
		dst.links = make([dynamic]string, 0, len(src.links), doc.allocator)
		for link in src.links {
			append(&dst.links, document_alloc_text(doc, link))
		}
	}
	return dst
}

// ------------------------------------------------------------------ lifecycle

// document_init prepares an empty document with one paragraph. The caller owns
// `doc` and must call document_destroy; `allocator` backs all text/spans/undo.
document_init :: proc(doc: ^Document, allocator := context.allocator) {
	doc^ = {}
	doc.allocator = allocator
	doc.blocks = make([dynamic]Document_Block, 0, 8, allocator)
	doc.snaps = make([dynamic]Document_Snapshot, 0, DOCUMENT_UNDO_DEPTH + 1, allocator)
	_ = document_block_append(doc, .Paragraph)
	doc.caret = {0, 0}
	doc.anchor = {0, 0}
	document_commit(doc)
}

// document_destroy frees every string, span array, link and undo snapshot.
document_destroy :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	document_clear_blocks(doc)
	if doc.blocks != nil {
		delete(doc.blocks)
	}
	for i in 0 ..< len(doc.snaps) {
		document_snapshot_free(doc, &doc.snaps[i])
	}
	if doc.snaps != nil {
		delete(doc.snaps)
	}
	doc^ = {}
}

@(private)
document_clamp_position :: proc(doc: ^Document, p: Document_Position) -> Document_Position {
	out := p
	if len(doc.blocks) == 0 {
		return {0, 0}
	}
	out.block = clamp(out.block, 0, len(doc.blocks) - 1)
	out.byte = clamp(out.byte, 0, len(doc.blocks[out.block].text))
	return out
}

// document_set_selection places anchor and caret. Positions are clamped; a
// negative block goes to the document start and a block past the end to the end.
document_set_selection :: proc(doc: ^Document, anchor_block, anchor_byte, caret_block, caret_byte: int) {
	if doc == nil {
		return
	}
	anchor := document_clamp_position(doc, {anchor_block, anchor_byte})
	caret := document_clamp_position(doc, {caret_block, caret_byte})
	doc.anchor = anchor
	doc.caret = caret
	doc.pending = {}
	doc.pending_valid = false
}

document_has_selection :: proc(doc: ^Document) -> bool {
	return doc != nil && (doc.anchor.block != doc.caret.block || doc.anchor.byte != doc.caret.byte)
}

@(private)
document_position_less :: proc(a, b: Document_Position) -> bool {
	return a.block < b.block || (a.block == b.block && a.byte < b.byte)
}

@(private)
document_ordered_selection :: proc(doc: ^Document) -> (start, end: Document_Position) {
	if document_position_less(doc.caret, doc.anchor) {
		return doc.caret, doc.anchor
	}
	return doc.anchor, doc.caret
}

// ------------------------------------------------------------------ undo

@(private)
document_snapshot_free :: proc(doc: ^Document, s: ^Document_Snapshot) {
	for i in 0 ..< len(s.blocks) {
		document_block_destroy(doc, &s.blocks[i])
	}
	if s.blocks != nil {
		delete(s.blocks)
	}
	s^ = {}
}

@(private)
document_snapshot_make :: proc(doc: ^Document) -> Document_Snapshot {
	s := Document_Snapshot {
		caret  = doc.caret,
		anchor = doc.anchor,
		blocks = make([dynamic]Document_Block, 0, len(doc.blocks), doc.allocator),
	}
	for i in 0 ..< len(doc.blocks) {
		append(&s.blocks, document_block_copy(doc, &doc.blocks[i]))
	}
	return s
}

@(private)
document_restore :: proc(doc: ^Document, snap: ^Document_Snapshot) {
	document_clear_blocks(doc)
	for i in 0 ..< len(snap.blocks) {
		append(&doc.blocks, document_block_copy(doc, &snap.blocks[i]))
	}
	doc.caret = snap.caret
	doc.anchor = snap.anchor
	doc.pending = {}
	doc.pending_valid = false
	doc.revision += 1
}

// document_commit records the current document as the latest undo state. Every
// public mutator calls it; the editor calls it once per edited frame.
document_commit :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	if doc.snaps == nil {
		doc.snaps = make([dynamic]Document_Snapshot, 0, DOCUMENT_UNDO_DEPTH + 1, doc.allocator)
	}
	for i := doc.snap_cursor + 1; i < len(doc.snaps); i += 1 {
		document_snapshot_free(doc, &doc.snaps[i])
	}
	if doc.snap_cursor + 1 < len(doc.snaps) {
		resize(&doc.snaps, doc.snap_cursor + 1)
	}
	append(&doc.snaps, document_snapshot_make(doc))
	doc.snap_cursor = len(doc.snaps) - 1
	for len(doc.snaps) > DOCUMENT_UNDO_DEPTH + 1 {
		document_snapshot_free(doc, &doc.snaps[0])
		ordered_remove(&doc.snaps, 0)
		doc.snap_cursor = len(doc.snaps) - 1
	}
	doc.revision += 1
}

// document_clear_history resets the undo/redo stack to the document's current
// state so initial seeded content starts with can_undo == false, can_redo == false.
document_clear_history :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	for i in 0 ..< len(doc.snaps) {
		document_snapshot_free(doc, &doc.snaps[i])
	}
	clear(&doc.snaps)
	doc.snap_cursor = 0
	document_commit(doc)
}

document_can_undo :: proc(doc: ^Document) -> bool {
	return doc != nil && doc.snap_cursor > 0
}

document_can_redo :: proc(doc: ^Document) -> bool {
	return doc != nil && doc.snap_cursor + 1 < len(doc.snaps)
}

document_undo :: proc(doc: ^Document) -> bool {
	if !document_can_undo(doc) {
		return false
	}
	doc.snap_cursor -= 1
	document_restore(doc, &doc.snaps[doc.snap_cursor])
	return true
}

document_redo :: proc(doc: ^Document) -> bool {
	if !document_can_redo(doc) {
		return false
	}
	doc.snap_cursor += 1
	document_restore(doc, &doc.snaps[doc.snap_cursor])
	return true
}

// ------------------------------------------------------------------ text and spans

@(private)
document_utf8_next :: proc(s: string, i: int) -> int {
	if i >= len(s) {
		return len(s)
	}
	p := i + 1
	for p < len(s) && (s[p] & 0xC0) == 0x80 {
		p += 1
	}
	return p
}

@(private)
document_utf8_prev :: proc(s: string, i: int) -> int {
	if i <= 0 {
		return 0
	}
	p := i - 1
	for p > 0 && (s[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

@(private)
document_is_word :: proc(ch: u8) -> bool {
	return ch == '_' || (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') ||
		(ch >= 'a' && ch <= 'z') || ch >= 0x80
}

@(private)
document_word_bounds :: proc(text: string, byte: int) -> (start, end: int) {
	if len(text) == 0 {
		return 0, 0
	}
	b := clamp(byte, 0, len(text))
	at := b
	if at >= len(text) || !document_is_word(text[at]) {
		if at > 0 && document_is_word(text[at - 1]) {
			at -= 1
		} else {
			return b, b
		}
	}
	start = at
	for start > 0 && document_is_word(text[start - 1]) {
		start -= 1
	}
	end = at + 1
	for end < len(text) && document_is_word(text[end]) {
		end += 1
	}
	return start, end
}

@(private)
document_span_lookup :: proc(b: ^Document_Block, byte: int) -> (styles: Document_Inline_Set, link_id: int) {
	for span in b.spans {
		if span.start <= byte && byte < span.end {
			styles += span.styles
			if span.link_id > 0 && link_id == 0 {
				link_id = span.link_id
			}
		}
	}
	return
}

// document_style_at reports the inline styles (and link id, 0 = none) covering
// one byte of a block. Toolbars use it to show the caret's current state.
document_style_at :: proc(b: ^Document_Block, byte: int) -> (styles: Document_Inline_Set, link_id: int) {
	if b == nil || len(b.text) == 0 {
		return
	}
	return document_span_lookup(b, clamp(byte, 0, len(b.text) - 1))
}

@(private)
document_spans_sort :: proc(b: ^Document_Block) {
	// Insertion sort: span counts are small and this keeps the model allocation
	// free of a general-purpose sort dependency.
	for i in 1 ..< len(b.spans) {
		cur := b.spans[i]
		j := i
		for j > 0 && b.spans[j - 1].start > cur.start {
			b.spans[j] = b.spans[j - 1]
			j -= 1
		}
		b.spans[j] = cur
	}
}

@(private)
document_spans_split_at :: proc(doc: ^Document, b: ^Document_Block, pos: int) {
	if pos <= 0 || pos >= len(b.text) {
		return
	}
	n := len(b.spans)
	for i in 0 ..< n {
		span := b.spans[i]
		if span.start < pos && span.end > pos {
			right := span
			right.start = pos
			b.spans[i].end = pos
			document_block_ensure_spans(doc, b)
			append(&b.spans, right)
		}
	}
}

@(private)
document_spans_merge :: proc(doc: ^Document, b: ^Document_Block) {
	if len(b.spans) < 2 {
		return
	}
	document_spans_sort(b)
	out := 0
	for i in 0 ..< len(b.spans) {
		if b.spans[i].end <= b.spans[i].start {
			continue
		}
		if out > 0 {
			prev := &b.spans[out - 1]
			cur := b.spans[i]
			if prev.end >= cur.start && prev.styles == cur.styles && prev.link_id == cur.link_id {
				if cur.end > prev.end {
					prev.end = cur.end
				}
				continue
			}
		}
		b.spans[out] = b.spans[i]
		out += 1
	}
	resize(&b.spans, out)
}

@(private)
document_spans_apply :: proc(
	doc: ^Document,
	b: ^Document_Block,
	start, end: int,
	styles: Document_Inline_Set,
	add: bool,
) {
	if len(b.text) == 0 || start >= end {
		return
	}
	ss := clamp(start, 0, len(b.text))
	ee := clamp(end, ss, len(b.text))
	if styles == (Document_Inline_Set{}) {
		return
	}
	document_block_ensure_spans(doc, b)
	document_spans_split_at(doc, b, ss)
	document_spans_split_at(doc, b, ee)
	document_spans_sort(b)
	if add {
		// Merge `styles` into existing spans inside [ss, ee) and fill any
		// uncovered gaps so b.spans stays strictly non-overlapping.
		cursor := ss
		orig_n := len(b.spans)
		for i in 0 ..< orig_n {
			s := &b.spans[i]
			if s.end <= ss {
				continue
			}
			if s.start >= ee {
				break
			}
			if s.start > cursor {
				append(&b.spans, Document_Span{start = cursor, end = s.start, styles = styles})
			}
			s.styles += styles
			if s.end > cursor {
				cursor = s.end
			}
		}
		if cursor < ee {
			append(&b.spans, Document_Span{start = cursor, end = ee, styles = styles})
		}
	} else {
		for i in 0 ..< len(b.spans) {
			if b.spans[i].start >= ss && b.spans[i].end <= ee {
				b.spans[i].styles -= styles
			}
		}
	}
	document_spans_merge(doc, b)
}

@(private)
document_spans_insert :: proc(doc: ^Document, b: ^Document_Block, pos: int, n: int) {
	if n <= 0 {
		return
	}
	for i in 0 ..< len(b.spans) {
		s := &b.spans[i]
		if pos <= s.start {
			s.start += n
			s.end += n
		} else if pos < s.end || pos == s.end {
			s.end += n
		}
	}
}

@(private)
document_spans_delete :: proc(doc: ^Document, b: ^Document_Block, start, end: int) {
	if start >= end {
		return
	}
	out := 0
	for i in 0 ..< len(b.spans) {
		s := b.spans[i]
		if s.end <= start {
			b.spans[out] = s
			out += 1
			continue
		}
		if s.start >= end {
			s.start -= end - start
			s.end -= end - start
			b.spans[out] = s
			out += 1
			continue
		}
		ns := s
		ne := s.end
		if ns.start >= start {
			ns.start = start
		}
		if ne > end {
			ne -= end - start
		} else {
			ne = start
		}
		if ne > ns.start {
			ns.end = ne
			b.spans[out] = ns
			out += 1
		}
	}
	resize(&b.spans, out)
}

@(private)
document_range_has_style :: proc(b: ^Document_Block, start, end: int, style: Document_Inline) -> bool {
	if start >= end {
		return false
	}
	p := start
	for p < end {
		styles, _ := document_span_lookup(b, p)
		if style not_in styles {
			return false
		}
		p = document_utf8_next(b.text, p)
	}
	return true
}

@(private)
document_toggle_pending :: proc(doc: ^Document, style: Document_Inline) {
	if !doc.pending_valid {
		if doc.caret.block >= 0 && doc.caret.block < len(doc.blocks) {
			st, _ := document_style_at(&doc.blocks[doc.caret.block], doc.caret.byte)
			doc.pending = st - {.Link}
		} else {
			doc.pending = {}
		}
		doc.pending_valid = true
	}
	if style in doc.pending {
		doc.pending -= {style}
	} else {
		doc.pending += {style}
	}
}

// document_formatting returns the selection/caret formatting summary for toolbars.
document_formatting :: proc(doc: ^Document) -> (f: Document_Formatting) {
	if doc == nil || len(doc.blocks) == 0 {
		return
	}
	start, end := document_ordered_selection(doc)
	if !document_has_selection(doc) {
		if doc.pending_valid {
			f.styles = doc.pending
		} else if doc.caret.block >= 0 && doc.caret.block < len(doc.blocks) {
			f.styles, _ = document_style_at(&doc.blocks[doc.caret.block], doc.caret.byte)
		}
	} else {
		inline_checks := [5]Document_Inline{.Bold, .Italic, .Underline, .Strike, .Code}
		all := Document_Inline_Set{.Bold, .Italic, .Underline, .Strike, .Code}
		any_text := false
		for bi in start.block ..= end.block {
			b := &doc.blocks[bi]
			s := bi == start.block ? start.byte : 0
			e := bi == end.block ? end.byte : len(b.text)
			if s < e {
				any_text = true
				for st in inline_checks {
					if st in all && !document_range_has_style(b, s, e, st) {
						all -= {st}
					}
				}
			}
		}
		f.styles = any_text ? all : {}
	}
	first := &doc.blocks[start.block]
	f.kind = first.kind
	f.heading = first.kind == .Heading ? int(first.level) : 0
	f.align = first.align
	f.all_bullet = first.kind == .Bullet_Item
	f.all_ordered = first.kind == .Ordered_Item
	f.all_task = first.kind == .Task_Item
	f.all_quote = first.kind == .Quote
	f.all_code = first.kind == .Code
	for bi in start.block + 1 ..= end.block {
		b := &doc.blocks[bi]
		bh := b.kind == .Heading ? int(b.level) : 0
		if b.kind != first.kind || bh != f.heading {
			f.paragraphs_mixed = true
		}
		if b.align != first.align {
			f.align_mixed = true
		}
		f.all_bullet = f.all_bullet && b.kind == .Bullet_Item
		f.all_ordered = f.all_ordered && b.kind == .Ordered_Item
		f.all_task = f.all_task && b.kind == .Task_Item
		f.all_quote = f.all_quote && b.kind == .Quote
		f.all_code = f.all_code && b.kind == .Code
	}
	return
}

@(private)
document_toggle_style_impl :: proc(doc: ^Document, style: Document_Inline) -> bool {
	if doc == nil {
		return false
	}
	start, end := document_ordered_selection(doc)
	if start.block == end.block {
		s, e := start.byte, end.byte
		if s == e {
			s, e = document_word_bounds(doc.blocks[start.block].text, s)
			if s == e {
				return false
			}
		}
		b := &doc.blocks[start.block]
		active := document_range_has_style(b, s, e, style)
		document_spans_apply(doc, b, s, e, Document_Inline_Set{style}, !active)
		doc.revision += 1
		return true
	}
	// Multi-block selection: apply to every touched block.
	active := true
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		s := bi == start.block ? start.byte : 0
		e := bi == end.block ? end.byte : len(b.text)
		if s < e && !document_range_has_style(b, s, e, style) {
			active = false
			break
		}
	}
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		s := bi == start.block ? start.byte : 0
		e := bi == end.block ? end.byte : len(b.text)
		document_spans_apply(doc, b, s, e, Document_Inline_Set{style}, !active)
	}
	doc.revision += 1
	return true
}

// document_toggle_style toggles one inline style over the selection. With a
// collapsed caret it toggles the word under the caret, or the pending typing
// style when there is no word. No marker bytes are written.
document_toggle_style :: proc(doc: ^Document, style: Document_Inline) -> bool {
	if doc == nil {
		return false
	}
	if document_toggle_style_impl(doc, style) {
		document_commit(doc)
		return true
	}
	if !document_has_selection(doc) {
		ws, we := document_word_bounds(doc.blocks[doc.caret.block].text, doc.caret.byte)
		if ws == we {
			document_toggle_pending(doc, style)
			return true
		}
	}
	return false
}

// document_toggle_task flips a task item's checked state.
document_toggle_task :: proc(doc: ^Document, block: int) -> bool {
	if doc == nil || block < 0 || block >= len(doc.blocks) {
		return false
	}
	b := &doc.blocks[block]
	if b.kind != .Task_Item {
		return false
	}
	b.checked = !b.checked
	doc.revision += 1
	document_commit(doc)
	return true
}

// document_ordered_number returns the display number of an ordered item,
// counting prior items at the same nesting level while skipping deeper nested
// items (matching mygo's listNumber), starting from the run's first start number.
document_ordered_number :: proc(doc: ^Document, block: int) -> int {
	if doc == nil || block < 0 || block >= len(doc.blocks) || doc.blocks[block].kind != .Ordered_Item {
		return 0
	}
	indent := doc.blocks[block].indent
	count := 0
	run_start := block
	for q := block - 1; q >= 0; q -= 1 {
		qb := &doc.blocks[q]
		is_list := qb.kind == .Bullet_Item || qb.kind == .Ordered_Item || qb.kind == .Task_Item
		if !is_list || qb.indent < indent {
			break
		}
		if qb.indent > indent {
			continue
		}
		if qb.kind != .Ordered_Item {
			break
		}
		count += 1
		run_start = q
	}
	base := doc.blocks[run_start].number
	if base <= 0 {
		base = 1
	}
	return base + count
}

@(private)
document_roman_number :: proc(n: int) -> string {
	if n <= 0 || n >= 4000 {
		return fmt.tprintf("%d", n)
	}
	vals := [13]int{1000, 900, 500, 400, 100, 90, 50, 40, 10, 9, 5, 4, 1}
	syms := [13]string{"m", "cm", "d", "cd", "c", "xc", "l", "xl", "x", "ix", "v", "iv", "i"}
	buf: [32]u8
	out := 0
	rem := n
	for val, i in vals {
		for rem >= val {
			sym := syms[i]
			if out + len(sym) <= len(buf) {
				copy(buf[out:out + len(sym)], sym)
				out += len(sym)
			}
			rem -= val
		}
	}
	return fmt.tprintf("%s", string(buf[:out]))
}

// document_bullet_marker cycles bullet glyphs by nesting depth (•, ◦, ▪).
document_bullet_marker :: proc(indent: u8) -> string {
	markers := [3]string{"•", "◦", "▪"}
	return markers[int(indent) % 3]
}

// document_ordered_marker is the generated marker label: "1." at level 0,
// "a." at level 1, lowercase Roman "i." at level 2 (repeating mod 3).
document_ordered_marker :: proc(doc: ^Document, block: int) -> string {
	n := document_ordered_number(doc, block)
	if n <= 0 {
		n = 1
	}
	indent := u8(0)
	if doc != nil && block >= 0 && block < len(doc.blocks) {
		indent = doc.blocks[block].indent
	}
	switch indent % 3 {
	case 1:
		buf: [8]u8
		i := len(buf)
		rem := n
		for rem > 0 && i > 0 {
			rem -= 1
			i -= 1
			buf[i] = u8('a' + rem % 26)
			rem /= 26
		}
		return fmt.tprintf("%s.", string(buf[i:]))
	case 2:
		return fmt.tprintf("%s.", document_roman_number(n))
	}
	return fmt.tprintf("%d.", n)
}

// ------------------------------------------------------------------ editing

@(private)
document_replace_range :: proc(doc: ^Document, bi: int, start, end: int, ins: string) -> bool {
	b := &doc.blocks[bi]
	ss := clamp(start, 0, len(b.text))
	ee := clamp(end, ss, len(b.text))
	if ss == ee && ins == "" {
		return false
	}
	new_len := len(b.text) - (ee - ss) + len(ins)
	buf := make([]u8, new_len, doc.allocator)
	copy(buf[:ss], b.text[:ss])
	copy(buf[ss:ss + len(ins)], ins)
	copy(buf[ss + len(ins):], b.text[ee:])
	old := b.text
	b.text = string(buf)
	document_free_text(doc, old)
	if ee > ss {
		document_spans_delete(doc, b, ss, ee)
	}
	if len(ins) > 0 {
		document_spans_insert(doc, b, ss, len(ins))
	}
	return true
}

@(private)
document_insert_segment :: proc(doc: ^Document, bi: int, pos: int, ins: string) -> bool {
	if !document_replace_range(doc, bi, pos, pos, ins) {
		return false
	}
	if len(ins) > 0 {
		if doc.pending_valid {
			all_inline := Document_Inline_Set{.Bold, .Italic, .Underline, .Strike, .Code}
			off := all_inline - doc.pending
			if off != (Document_Inline_Set{}) {
				document_spans_apply(doc, &doc.blocks[bi], pos, pos + len(ins), off, false)
			}
			if doc.pending != (Document_Inline_Set{}) {
				document_spans_apply(doc, &doc.blocks[bi], pos, pos + len(ins), doc.pending, true)
			}
		} else if doc.pending != (Document_Inline_Set{}) {
			document_spans_apply(doc, &doc.blocks[bi], pos, pos + len(ins), doc.pending, true)
		}
	}
	doc.caret = {bi, pos + len(ins)}
	doc.anchor = doc.caret
	return true
}

@(private)
document_delete_selection_impl :: proc(doc: ^Document) -> bool {
	if !document_has_selection(doc) {
		return false
	}
	start, end := document_ordered_selection(doc)
	if start.block == end.block {
		bi := start.block
		if !document_replace_range(doc, bi, start.byte, end.byte, "") {
			return false
		}
		doc.caret = {bi, start.byte}
		doc.anchor = doc.caret
		return true
	}

	first := &doc.blocks[start.block]
	last := &doc.blocks[end.block]
	first_old_len := len(first.text)
	last_old_len := len(last.text)
	prefix := first.text[:start.byte]
	suffix := last.text[end.byte:last_old_len]

	// Keep the first block and its left-hand spans; move the last block's
	// right-hand spans into it, remapping link ids through the URL pool.
	document_spans_delete(doc, first, start.byte, first_old_len)
	merged_text := make([]u8, len(prefix) + len(suffix), doc.allocator)
	copy(merged_text[:len(prefix)], prefix)
	copy(merged_text[len(prefix):], suffix)
	old_first := first.text
	first.text = string(merged_text)
	document_free_text(doc, old_first)

	for span in last.spans {
		if span.end <= end.byte {
			continue
		}
		ns := span
		ns.start = max(span.start, end.byte) - end.byte + start.byte
		ns.end = span.end - end.byte + start.byte
		if ns.link_id > 0 {
			ns.link_id = document_link_add(doc, first, document_link_url(last, ns.link_id))
		}
		if ns.end > ns.start {
			document_block_ensure_spans(doc, first)
			append(&first.spans, ns)
		}
	}
	document_spans_merge(doc, first)

	for bi := end.block; bi > start.block; bi -= 1 {
		document_block_remove(doc, bi)
	}
	doc.caret = {start.block, start.byte}
	doc.anchor = doc.caret
	doc.pending = {}
	doc.pending_valid = false
	return true
}

// document_insert_text inserts `text` at the caret, replacing any selection.
// Embedded newlines split into blocks of the current block's kind.
document_insert_text :: proc(doc: ^Document, text: string) -> bool {
	if doc == nil {
		return false
	}
	changed := document_delete_selection_impl(doc)
	pos := doc.caret
	bi := pos.block
	pos_byte := pos.byte
	start := 0
	i := 0
	for i <= len(text) {
		if i == len(text) || text[i] == '\n' {
			line := text[start:i]
			if len(line) > 0 && line[len(line) - 1] == '\r' {
				line = line[:len(line) - 1]
			}
			if i < len(text) {
				// Split before the next line, then insert this one.
				if document_insert_segment(doc, bi, pos_byte, line) {
					changed = true
				}
				nc := doc.caret
				if document_split_at(doc, nc.block, nc.byte) {
					changed = true
				}
				pos = doc.caret
				bi = pos.block
				pos_byte = pos.byte
			} else {
				if document_insert_segment(doc, bi, pos_byte, line) {
					changed = true
				}
				pos = doc.caret
			}
			start = i + 1
		}
		i += 1
	}
	if changed {
		doc.revision += 1
	}
	return changed
}

// document_split_at splits `block` at `byte`. The new block inherits kind,
// heading level, task state and ordered numbering. Caret lands at the new
// block's start. Returns false for an out-of-range block or at the very start
// of an empty paragraph.
document_split_at :: proc(doc: ^Document, block: int, byte: int) -> bool {
	if doc == nil || block < 0 || block >= len(doc.blocks) {
		return false
	}
	b := &doc.blocks[block]
	pos := clamp(byte, 0, len(b.text))
	if len(doc.blocks) >= DOCUMENT_MAX_BLOCKS {
		return false
	}
	left := b.text[:pos]
	right := b.text[pos:]
	new_block := Document_Block {
		kind    = b.kind,
		level   = b.level,
		indent  = b.indent,
		checked = false,
		align   = b.align,
		number  = b.number,
	}
	if b.kind == .Heading && pos == len(b.text) {
		new_block.kind = .Paragraph
		new_block.level = 0
	}
	if b.kind == .Ordered_Item {
		new_block.number = document_ordered_number(doc, block) + 1
	}
	new_block.text = document_alloc_text(doc, right)
	if b.links != nil {
		new_block.links = make([dynamic]string, 0, len(b.links), doc.allocator)
		for link in b.links {
			append(&new_block.links, document_alloc_text(doc, link))
		}
	}
	// Partition spans at the split point.
	keep := make([dynamic]Document_Span, 0, len(b.spans), doc.allocator)
	if len(b.spans) > 0 {
		new_block.spans = make([dynamic]Document_Span, 0, len(b.spans), doc.allocator)
	}
	for span in b.spans {
		switch {
		case span.end <= pos:
			append(&keep, span)
		case span.start >= pos:
			s := span
			s.start -= pos
			s.end -= pos
			append(&new_block.spans, s)
		case:
			l := span
			l.end = pos
			if l.end > l.start {
				append(&keep, l)
			}
			r := span
			r.start = 0
			r.end = span.end - pos
			if r.end > r.start {
				append(&new_block.spans, r)
			}
		}
	}
	if b.spans != nil {
		delete(b.spans)
	}
	b.spans = keep
	document_block_set_text(doc, b, left)
	at := document_block_insert_at(doc, block + 1, new_block)
	if at < 0 {
		document_block_destroy(doc, &new_block)
		return false
	}
	doc.caret = {block + 1, 0}
	doc.anchor = doc.caret
	doc.pending = {}
	doc.pending_valid = false
	doc.revision += 1
	return true
}

@(private)
document_merge_into_previous :: proc(doc: ^Document) -> bool {
	if len(doc.blocks) == 0 {
		return false
	}
	bi := doc.caret.block
	if bi <= 0 {
		return false
	}
	prev_i := bi - 1
	if doc.blocks[prev_i].kind == .Rule {
		document_block_remove(doc, prev_i)
		doc.caret = {max(prev_i, 0), 0}
		doc.anchor = doc.caret
		doc.revision += 1
		return true
	}
	prev := &doc.blocks[prev_i]
	cur := &doc.blocks[bi]
	prev_len := len(prev.text)
	cur_len := len(cur.text)
	joined := make([]u8, prev_len + cur_len, doc.allocator)
	copy(joined[:prev_len], prev.text)
	copy(joined[prev_len:], cur.text)
	old_prev := prev.text
	prev.text = string(joined)
	document_free_text(doc, old_prev)
	document_spans_insert(doc, prev, prev_len, cur_len)
	for span in cur.spans {
		s := span
		s.start += prev_len
		s.end += prev_len
		if s.link_id > 0 {
			s.link_id = document_link_add(doc, prev, document_link_url(cur, s.link_id))
		}
		document_block_ensure_spans(doc, prev)
		append(&prev.spans, s)
	}
	document_spans_merge(doc, prev)
	document_block_remove(doc, bi)
	doc.caret = {prev_i, prev_len}
	doc.anchor = doc.caret
	doc.revision += 1
	return true
}

@(private)
document_merge_with_next :: proc(doc: ^Document) -> bool {
	bi := doc.caret.block
	if bi < 0 || bi + 1 >= len(doc.blocks) {
		return false
	}
	next_i := bi + 1
	if doc.blocks[next_i].kind == .Rule {
		document_block_remove(doc, next_i)
		doc.revision += 1
		return true
	}
	cur := &doc.blocks[bi]
	nxt := &doc.blocks[next_i]
	cur_len := len(cur.text)
	nxt_len := len(nxt.text)
	joined := make([]u8, cur_len + nxt_len, doc.allocator)
	copy(joined[:cur_len], cur.text)
	copy(joined[cur_len:], nxt.text)
	old := cur.text
	cur.text = string(joined)
	document_free_text(doc, old)
	document_spans_insert(doc, cur, cur_len, nxt_len)
	for span in nxt.spans {
		s := span
		s.start += cur_len
		s.end += cur_len
		if s.link_id > 0 {
			s.link_id = document_link_add(doc, cur, document_link_url(nxt, s.link_id))
		}
		document_block_ensure_spans(doc, cur)
		append(&cur.spans, s)
	}
	document_spans_merge(doc, cur)
	document_block_remove(doc, next_i)
	doc.caret = {bi, cur_len}
	doc.anchor = doc.caret
	doc.revision += 1
	return true
}

// document_backspace deletes the selection or the previous grapheme; at a block
// start it merges the block into the previous one.
document_backspace :: proc(doc: ^Document) -> bool {
	if doc == nil {
		return false
	}
	changed := document_delete_selection_impl(doc)
	if changed {
		doc.revision += 1
		return true
	}
	b := &doc.blocks[doc.caret.block]
	if doc.caret.byte > 0 {
		prev := document_utf8_prev(b.text, doc.caret.byte)
		if document_replace_range(doc, doc.caret.block, prev, doc.caret.byte, "") {
			doc.caret.byte = prev
			doc.anchor = doc.caret
			doc.revision += 1
			return true
		}
	}
	// At the start of a styled block (heading, list, quote, code), Backspace
	// outdents or removes the block style before merging with the block above.
	if b.kind != .Paragraph && b.kind != .Rule {
		if (b.kind == .Bullet_Item || b.kind == .Ordered_Item || b.kind == .Task_Item) && b.indent > 0 {
			b.indent -= 1
		} else {
			b.kind = .Paragraph
			b.level = 0
			b.indent = 0
			b.checked = false
			b.number = 0
		}
		doc.revision += 1
		return true
	}
	return document_merge_into_previous(doc)
}

// document_delete_forward deletes the selection or the next grapheme; at a
// block end it merges the next block into this one.
document_delete_forward :: proc(doc: ^Document) -> bool {
	if doc == nil {
		return false
	}
	changed := document_delete_selection_impl(doc)
	if changed {
		doc.revision += 1
		return true
	}
	b := &doc.blocks[doc.caret.block]
	if doc.caret.byte < len(b.text) {
		next := document_utf8_next(b.text, doc.caret.byte)
		if document_replace_range(doc, doc.caret.block, doc.caret.byte, next, "") {
			doc.anchor = doc.caret
			doc.revision += 1
			return true
		}
	}
	return document_merge_with_next(doc)
}

// document_set_block_kind changes a block's kind (used by toolbar actions).
document_set_block_kind :: proc(doc: ^Document, block: int, kind: Document_Block_Kind, level: u8 = 0) -> bool {
	if doc == nil || block < 0 || block >= len(doc.blocks) {
		return false
	}
	b := &doc.blocks[block]
	if b.kind == kind && b.level == level {
		return false
	}
	b.kind = kind
	b.level = clamp(level, 0, 6)
	if kind != .Bullet_Item && kind != .Ordered_Item && kind != .Task_Item {
		b.indent = 0
	}
	if kind == .Ordered_Item && b.number <= 0 {
		b.number = 1
	}
	if kind != .Task_Item {
		b.checked = false
	}
	doc.revision += 1
	document_commit(doc)
	return true
}

// document_set_heading sets every selected block to Body (level 0) or Heading
// level 1..6, matching mygo's Document.SetHeading.
document_set_heading :: proc(doc: ^Document, level: u8) -> bool {
	if doc == nil || len(doc.blocks) == 0 {
		return false
	}
	lvl := clamp(level, 0, 6)
	start, end := document_ordered_selection(doc)
	changed := false
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		if b.kind == .Rule {
			continue
		}
		target_kind := lvl > 0 ? Document_Block_Kind.Heading : Document_Block_Kind.Paragraph
		if b.kind != target_kind || b.level != lvl {
			b.kind = target_kind
			b.level = lvl
			b.indent = 0
			b.checked = false
			changed = true
		}
	}
	if changed {
		doc.revision += 1
		document_commit(doc)
	}
	return changed
}

// document_toggle_block_kind toggles a list/quote/code kind across the
// selection: when every selected block already has `kind`, turns them back to
// Paragraph; otherwise applies `kind` to all of them.
document_toggle_block_kind :: proc(doc: ^Document, kind: Document_Block_Kind) -> bool {
	if doc == nil || len(doc.blocks) == 0 {
		return false
	}
	start, end := document_ordered_selection(doc)
	all_on := true
	for bi in start.block ..= end.block {
		if doc.blocks[bi].kind != kind {
			all_on = false
			break
		}
	}
	target := all_on ? Document_Block_Kind.Paragraph : kind
	changed := false
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		if b.kind == .Rule {
			continue
		}
		if b.kind != target || b.level != 0 {
			b.kind = target
			b.level = 0
			if target != .Bullet_Item && target != .Ordered_Item && target != .Task_Item {
				b.indent = 0
			}
			if target == .Ordered_Item && b.number <= 0 {
				b.number = 1
			}
			if target != .Task_Item {
				b.checked = false
			}
			changed = true
		}
	}
	if changed {
		doc.revision += 1
		document_commit(doc)
	}
	return changed
}

// document_set_align sets text alignment on every selected block.
document_set_align :: proc(doc: ^Document, align: core.Align) -> bool {
	if doc == nil || len(doc.blocks) == 0 {
		return false
	}
	start, end := document_ordered_selection(doc)
	changed := false
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		if b.kind == .Rule {
			continue
		}
		if b.align != align {
			b.align = align
			changed = true
		}
	}
	if changed {
		doc.revision += 1
		document_commit(doc)
	}
	return changed
}

// document_indent adjusts list nesting depth by `delta` (+1 indent / -1 outdent)
// across all selected list blocks, clamped to 0..8.
document_indent :: proc(doc: ^Document, delta: int) -> bool {
	if doc == nil || len(doc.blocks) == 0 || delta == 0 {
		return false
	}
	start, end := document_ordered_selection(doc)
	changed := false
	for bi in start.block ..= end.block {
		b := &doc.blocks[bi]
		if b.kind != .Bullet_Item && b.kind != .Ordered_Item && b.kind != .Task_Item {
			continue
		}
		next := u8(clamp(int(b.indent) + delta, 0, 8))
		if next != b.indent {
			b.indent = next
			if b.kind == .Ordered_Item {
				b.number = 1
			}
			changed = true
		}
	}
	if changed {
		doc.revision += 1
		document_commit(doc)
	}
	return changed
}

// document_set_link_selection links the current single-block selection to `url`.
document_set_link_selection :: proc(doc: ^Document, url: string) -> bool {
	if doc == nil || !document_has_selection(doc) || url == "" {
		return false
	}
	start, end := document_ordered_selection(doc)
	if start.block != end.block || start.byte >= end.byte {
		return false
	}
	b := &doc.blocks[start.block]
	lid := document_link_add(doc, b, url)
	if lid <= 0 {
		return false
	}
	document_block_ensure_spans(doc, b)
	document_spans_split_at(doc, b, start.byte)
	document_spans_split_at(doc, b, end.byte)
	append(&b.spans, Document_Span{start = start.byte, end = end.byte, styles = {.Link}, link_id = lid})
	document_spans_merge(doc, b)
	doc.revision += 1
	document_commit(doc)
	return true
}

// ------------------------------------------------------------------ markdown import

@(private)
document_find :: proc(s: string, pat: string, from: int) -> int {
	start := max(from, 0)
	if len(pat) == 0 || start >= len(s) {
		return -1
	}
	for i := start; i + len(pat) <= len(s); i += 1 {
		if s[i:i + len(pat)] == pat {
			return i
		}
	}
	return -1
}

@(private)
document_is_space :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\r'
}

@(private)
document_trim_left :: proc(s: string) -> string {
	i := 0
	for i < len(s) && document_is_space(s[i]) {
		i += 1
	}
	return s[i:]
}

@(private)
document_trim_right :: proc(s: string) -> string {
	j := len(s)
	for j > 0 && document_is_space(s[j - 1]) {
		j -= 1
	}
	return s[:j]
}

@(private)
document_trim :: proc(s: string) -> string {
	return document_trim_right(document_trim_left(s))
}

@(private)
document_line_at :: proc(s: string, pos: int) -> (line: string, next: int) {
	i := pos
	for i < len(s) && s[i] != '\n' {
		i += 1
	}
	line = s[pos:i]
	if len(line) > 0 && line[len(line) - 1] == '\r' {
		line = line[:len(line) - 1]
	}
	next = i < len(s) ? i + 1 : len(s)
	return
}

@(private)
document_is_fence :: proc(line: string) -> bool {
	t := document_trim_left(line)
	return len(t) >= 3 && t[0] == '`' && t[1] == '`' && t[2] == '`'
}

@(private)
document_inline_segment_add :: proc(
	segs: ^[dynamic]Document_Inline_Segment,
	start, end: int,
	styles: Document_Inline_Set,
	link_id: int,
) {
	if end <= start {
		return
	}
	if styles == (Document_Inline_Set{}) && link_id == 0 {
		return
	}
	append(segs, Document_Inline_Segment{start = start, end = end, styles = styles, link_id = link_id})
}

@(private)
document_inline_parse_into :: proc(
	doc: ^Document,
	b: ^Document_Block,
	plain: ^[dynamic]u8,
	segs: ^[dynamic]Document_Inline_Segment,
	src: string,
	inherited: Document_Inline_Set,
	link_id: int,
) {
	i := 0
	for i < len(src) {
		ch := src[i]
		if ch == '\\' && i + 1 < len(src) {
			start := len(plain^)
			append(plain, src[i + 1])
			document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
			i += 2
			continue
		}
		if ch == '`' {
			close := document_find(src, "`", i + 1)
			if close < 0 {
				start := len(plain^)
				append(plain, ch)
				document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
				i += 1
				continue
			}
			inner := src[i + 1:close]
			start := len(plain^)
			for j in 0 ..< len(inner) {
				append(plain, inner[j])
			}
			style := inherited
			style += {.Code}
			document_inline_segment_add(segs, start, len(plain^), style, link_id)
			i = close + 1
			continue
		}
		if ch == '*' || ch == '_' || ch == '~' {
			double := i + 1 < len(src) && src[i + 1] == ch
			style: Document_Inline
			marker_len := 1
			if double && (ch == '*' || ch == '_' || ch == '~') {
				style = ch == '~' ? .Strike : .Bold
				marker_len = 2
			} else {
				if ch == '~' {
					// A single tilde is literal.
					start := len(plain^)
					append(plain, ch)
					document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
					i += 1
					continue
				}
				style = .Italic
			}
			marker := src[i:i + marker_len]
			close := document_find(src, marker, i + marker_len)
			if close < 0 {
				start := len(plain^)
				for j := i; j < i + marker_len; j += 1 {
					append(plain, src[j])
				}
				document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
				i += marker_len
				continue
			}
			inner_style := inherited
			inner_style += {style}
			document_inline_parse_into(doc, b, plain, segs, src[i + marker_len:close], inner_style, link_id)
			i = close + marker_len
			continue
		}
		if ch == '[' {
			label_close := document_find(src, "](", i + 1)
			if label_close >= 0 {
				url_close := document_find(src, ")", label_close + 2)
				if url_close >= 0 {
					label := src[i + 1:label_close]
					url := src[label_close + 2:url_close]
					lid := link_id
					if url != "" {
						lid = document_link_add(doc, b, url)
					}
					inner_style := inherited
					inner_style += {.Link}
					document_inline_parse_into(doc, b, plain, segs, label, inner_style, lid)
					i = url_close + 1
					continue
				}
			}
			start := len(plain^)
			append(plain, ch)
			document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
			i += 1
			continue
		}
		if ch == '<' && i + 3 <= len(src) && src[i:i + 3] == "<u>" {
			close := document_find(src, "</u>", i + 3)
			if close >= 0 {
				inner_style := inherited
				inner_style += {.Underline}
				document_inline_parse_into(doc, b, plain, segs, src[i + 3:close], inner_style, link_id)
				i = close + 4
				continue
			}
			start := len(plain^)
			append(plain, ch)
			document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
			i += 1
			continue
		}
		// Ordinary run up to the next special byte.
		start := len(plain^)
		for i < len(src) {
			c := src[i]
			if c == '\\' || c == '`' || c == '*' || c == '_' || c == '~' || c == '[' || c == '<' {
				break
			}
			append(plain, c)
			i += 1
		}
		document_inline_segment_add(segs, start, len(plain^), inherited, link_id)
	}
}

@(private)
document_inline_flatten :: proc(doc: ^Document, b: ^Document_Block, segs: []Document_Inline_Segment) {
	if len(segs) == 0 {
		return
	}
	bounds := make([dynamic]int, 0, len(segs) * 2 + 2, doc.allocator)
	append(&bounds, 0)
	append(&bounds, len(b.text))
	for seg in segs {
		append(&bounds, clamp(seg.start, 0, len(b.text)))
		append(&bounds, clamp(seg.end, 0, len(b.text)))
	}
	for i in 1 ..< len(bounds) {
		cur := bounds[i]
		j := i
		for j > 0 && bounds[j - 1] > cur {
			bounds[j] = bounds[j - 1]
			j -= 1
		}
		bounds[j] = cur
	}
	// unique
	out := 0
	for i in 0 ..< len(bounds) {
		if out == 0 || bounds[i] != bounds[out - 1] {
			bounds[out] = bounds[i]
			out += 1
		}
	}
	resize(&bounds, out)
	document_block_ensure_spans(doc, b)
	for i in 0 ..< len(bounds) - 1 {
		a := bounds[i]
		zz := bounds[i + 1]
		if a >= zz {
			continue
		}
		styles: Document_Inline_Set
		lid := 0
		for seg in segs {
			if seg.start <= a && zz <= seg.end {
				styles += seg.styles
				if lid == 0 && seg.link_id > 0 {
					lid = seg.link_id
				}
			}
		}
		if styles != (Document_Inline_Set{}) || lid > 0 {
			append(&b.spans, Document_Span{start = a, end = zz, styles = styles, link_id = lid})
		}
	}
	delete(bounds)
	document_spans_merge(doc, b)
}

@(private)
document_block_set_inline :: proc(doc: ^Document, b: ^Document_Block, src: string) {
	if b.spans != nil {
		resize(&b.spans, 0)
	}
	for link in b.links {
		document_free_text(doc, link)
	}
	if b.links != nil {
		resize(&b.links, 0)
	}
	plain := make([dynamic]u8, 0, len(src), doc.allocator)
	segs := make([dynamic]Document_Inline_Segment, 0, 8, doc.allocator)
	document_inline_parse_into(doc, b, &plain, &segs, src, Document_Inline_Set{}, 0)
	text := document_alloc_text(doc, string(plain[:]))
	old := b.text
	b.text = text
	document_free_text(doc, old)
	document_inline_flatten(doc, b, segs[:])
	delete(plain)
	delete(segs)
}

@(private)
document_parse_ordered :: proc(line: string) -> (ok: bool, number: int, rest: string) {
	i := 0
	for i < len(line) && line[i] >= '0' && line[i] <= '9' {
		i += 1
	}
	if i == 0 || i + 1 >= len(line) {
		return false, 0, line
	}
	if (line[i] == '.' || line[i] == ')') && line[i + 1] == ' ' {
		n := 0
		for j in 0 ..< i {
			n = n * 10 + int(line[j] - '0')
		}
		return true, n, line[i + 2:]
	}
	return false, 0, line
}

@(private)
document_parse_markdown_into :: proc(doc: ^Document, md: string) {
	document_clear_blocks(doc)
	pos := 0
	added := false
	for pos < len(md) {
		line, next := document_line_at(md, pos)
		trimmed := document_trim(line)
		if document_is_fence(trimmed) {
			code := make([dynamic]u8, 0, 64, doc.allocator)
			pos = next
			first := true
			for pos < len(md) {
				cl, cn := document_line_at(md, pos)
				if document_is_fence(document_trim(cl)) {
					pos = cn
					break
				}
				if !first {
					append(&code, '\n')
				}
				for j in 0 ..< len(cl) {
					append(&code, cl[j])
				}
				first = false
				pos = cn
			}
			bi := document_block_append(doc, .Code)
			if bi < 0 {
				delete(code)
				break
			}
			b := &doc.blocks[bi]
			b.text = document_alloc_text(doc, string(code[:]))
			delete(code)
			added = true
			continue
		}
		if len(trimmed) == 0 {
			pos = next
			continue
		}

		kind := Document_Block_Kind.Paragraph
		level: u8
		indent: u8
		checked: bool
		number := 1
		rest := line

		// Leading spaces: three columns before a list marker is one nesting
		// level (mygo's markdown renderer indents list rows the same way).
		lead := 0
		for lead < len(line) && line[lead] == ' ' {
			lead += 1
		}

		// Heading: 1..6 '#' followed by a space or the end of line.
		if line[0] == '#' {
			h := 0
			for h < len(line) && h < 6 && line[h] == '#' {
				h += 1
			}
			if h > 0 && (h == len(line) || line[h] == ' ') {
				level = u8(h)
				kind = .Heading
				rest = h < len(line) ? line[h + 1:] : ""
			}
		}
		if kind == .Paragraph {
			t := line[lead:]
			if len(t) >= 5 && (t[0] == '-' || t[0] == '*' || t[0] == '+') && t[1] == ' ' &&
			   t[2] == '[' && t[4] == ']' && (t[3] == ' ' || t[3] == 'x' || t[3] == 'X') {
				kind = .Task_Item
				checked = t[3] == 'x' || t[3] == 'X'
				rest = t[5:]
				if len(rest) > 0 && rest[0] == ' ' {
					rest = rest[1:]
				}
				indent = u8(min(lead / 3, 2))
			} else if len(t) >= 2 && (t[0] == '-' || t[0] == '*' || t[0] == '+') && t[1] == ' ' {
				kind = .Bullet_Item
				rest = t[2:]
				indent = u8(min(lead / 3, 2))
			} else if ok, n, r := document_parse_ordered(t); ok {
				kind = .Ordered_Item
				number = n
				rest = r
				indent = u8(min(lead / 3, 2))
			} else if len(t) > 0 && t[0] == '>' {
				kind = .Quote
				rest = len(t) > 1 && t[1] == ' ' ? t[2:] : t[1:]
			} else {
				// Rule: three or more of one marker character.
				rule_char: u8
				rule_ok := len(trimmed) >= 3
				if rule_ok {
					rule_char = trimmed[0]
					if rule_char != '-' && rule_char != '*' && rule_char != '_' {
						rule_ok = false
					}
				}
				if rule_ok {
					for j in 1 ..< len(trimmed) {
						if trimmed[j] != rule_char {
							rule_ok = false
							break
						}
					}
				}
				if rule_ok {
					kind = .Rule
					rest = ""
				}
			}
		}

		bi := document_block_append(doc, kind, level)
		if bi < 0 {
			break
		}
		b := &doc.blocks[bi]
		b.checked = checked
		b.number = number
		b.indent = indent
		document_block_set_inline(doc, b, rest)
		added = true
		pos = next
	}
	if !added {
		_ = document_block_append(doc, .Paragraph)
	}
	doc.caret = {0, 0}
	doc.anchor = {0, 0}
	doc.pending = {}
	doc.revision += 1
}

// document_set_markdown replaces the document from markdown. Headings, lists,
// tasks, quotes, rules and fenced code become blocks; inline spans are parsed
// from **bold**, *italic*/_italic_, ~~strike~~, `code` and [label](url).
document_set_markdown :: proc(doc: ^Document, md: string) -> bool {
	if doc == nil {
		return false
	}
	document_parse_markdown_into(doc, md)
	document_commit(doc)
	return true
}

// ------------------------------------------------------------------ markdown export

@(private)
document_write_transition :: proc(
	sb: ^strings.Builder,
	b: ^Document_Block,
	prev: Document_Inline_Set,
	prev_link: int,
	next: Document_Inline_Set,
	next_link: int,
) {
	if prev == next && prev_link == next_link {
		return
	}
	if .Code in prev && .Code not_in next {
		strings.write_byte(sb, '`')
	}
	if .Underline in prev && .Underline not_in next {
		strings.write_string(sb, "</u>")
	}
	if .Strike in prev && .Strike not_in next {
		strings.write_string(sb, "~~")
	}
	if .Italic in prev && .Italic not_in next {
		strings.write_byte(sb, '*')
	}
	if .Bold in prev && .Bold not_in next {
		strings.write_string(sb, "**")
	}
	if prev_link != next_link && prev_link > 0 {
		strings.write_string(sb, "](")
		strings.write_string(sb, document_link_url(b, prev_link))
		strings.write_byte(sb, ')')
	}
	if prev_link != next_link && next_link > 0 {
		strings.write_byte(sb, '[')
	}
	if .Bold in next && .Bold not_in prev {
		strings.write_string(sb, "**")
	}
	if .Italic in next && .Italic not_in prev {
		strings.write_byte(sb, '*')
	}
	if .Strike in next && .Strike not_in prev {
		strings.write_string(sb, "~~")
	}
	if .Underline in next && .Underline not_in prev {
		strings.write_string(sb, "<u>")
	}
	if .Code in next && .Code not_in prev {
		strings.write_byte(sb, '`')
	}
}

@(private)
document_export_inline :: proc(doc: ^Document, b: ^Document_Block, sb: ^strings.Builder, allocator: mem.Allocator) {
	if len(b.text) == 0 {
		return
	}
	if len(b.spans) == 0 {
		strings.write_string(sb, b.text)
		return
	}
	bounds := make([dynamic]int, 0, len(b.spans) * 2 + 2, allocator)
	defer delete(bounds)
	append(&bounds, 0)
	append(&bounds, len(b.text))
	for span in b.spans {
		append(&bounds, clamp(span.start, 0, len(b.text)))
		append(&bounds, clamp(span.end, 0, len(b.text)))
	}
	for i in 1 ..< len(bounds) {
		cur := bounds[i]
		j := i
		for j > 0 && bounds[j - 1] > cur {
			bounds[j] = bounds[j - 1]
			j -= 1
		}
		bounds[j] = cur
	}
	out := 0
	for i in 0 ..< len(bounds) {
		if out == 0 || bounds[i] != bounds[out - 1] {
			bounds[out] = bounds[i]
			out += 1
		}
	}
	resize(&bounds, out)

	prev: Document_Inline_Set
	prev_link := 0
	for i in 0 ..< len(bounds) - 1 {
		a := bounds[i]
		zz := bounds[i + 1]
		if a >= zz {
			continue
		}
		styles := Document_Inline_Set{}
		link := 0
		for span in b.spans {
			if span.start <= a && zz <= span.end {
				styles += span.styles
				if link == 0 && span.link_id > 0 {
					link = span.link_id
				}
			}
		}
		document_write_transition(sb, b, prev, prev_link, styles, link)
		prev = styles
		prev_link = link
		strings.write_string(sb, b.text[a:zz])
	}
	document_write_transition(sb, b, prev, prev_link, Document_Inline_Set{}, 0)
}

// document_export_indent writes the leading spaces that document_set_markdown
// reads back as the same nesting level.
@(private)
document_export_indent :: proc(sb: ^strings.Builder, indent: u8) {
	for _ in 0 ..< int(indent) * 3 {
		strings.write_byte(sb, ' ')
	}
}

// document_to_markdown exports the document as markdown. The result is owned by
// `allocator` (the caller deletes it). Marker bytes appear only here and in
// document_set_markdown, never in block text.
document_to_markdown :: proc(doc: ^Document, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	if doc == nil {
		return strings.to_string(sb)
	}
	first := true
	write_sep :: proc(sb: ^strings.Builder, first: ^bool) {
		if !first^ {
			strings.write_byte(sb, '\n')
		}
		first^ = false
	}
	for i in 0 ..< len(doc.blocks) {
		b := &doc.blocks[i]
		switch b.kind {
		case .Paragraph:
			write_sep(&sb, &first)
			document_export_inline(doc, b, &sb, allocator)
		case .Heading:
			write_sep(&sb, &first)
			level := clamp(int(b.level), 1, 6)
			for _ in 0 ..< level {
				strings.write_byte(&sb, '#')
			}
			if level > 0 {
				strings.write_byte(&sb, ' ')
			}
			document_export_inline(doc, b, &sb, allocator)
		case .Bullet_Item:
			write_sep(&sb, &first)
			document_export_indent(&sb, b.indent)
			strings.write_string(&sb, "- ")
			document_export_inline(doc, b, &sb, allocator)
		case .Ordered_Item:
			write_sep(&sb, &first)
			document_export_indent(&sb, b.indent)
			buf: [24]u8
			n := document_ordered_number(doc, i)
			strings.write_string(&sb, fmt.bprintf(buf[:], "%d.", n))
			strings.write_byte(&sb, ' ')
			document_export_inline(doc, b, &sb, allocator)
		case .Task_Item:
			write_sep(&sb, &first)
			document_export_indent(&sb, b.indent)
			strings.write_string(&sb, b.checked ? "- [x] " : "- [ ] ")
			document_export_inline(doc, b, &sb, allocator)
		case .Quote:
			write_sep(&sb, &first)
			strings.write_string(&sb, "> ")
			document_export_inline(doc, b, &sb, allocator)
		case .Code:
			write_sep(&sb, &first)
			strings.write_string(&sb, "```")
			if len(b.text) == 0 {
				strings.write_byte(&sb, '\n')
				strings.write_string(&sb, "```")
			} else {
				strings.write_byte(&sb, '\n')
				strings.write_string(&sb, b.text)
				if b.text[len(b.text) - 1] != '\n' {
					strings.write_byte(&sb, '\n')
				}
				strings.write_string(&sb, "```")
			}
		case .Rule:
			write_sep(&sb, &first)
			strings.write_string(&sb, "---")
		}
	}
	return strings.to_string(sb)
}

// document_selection_plain_text returns the selected block text joined with
// newlines: block boundaries survive, generated markers do not.
document_selection_plain_text :: proc(doc: ^Document, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	if doc == nil || !document_has_selection(doc) {
		return strings.to_string(sb)
	}
	start, end := document_ordered_selection(doc)
	for bi in start.block ..= end.block {
		if bi > start.block {
			strings.write_byte(&sb, '\n')
		}
		b := &doc.blocks[bi]
		s := bi == start.block ? start.byte : 0
		e := bi == end.block ? end.byte : len(b.text)
		strings.write_string(&sb, b.text[s:e])
	}
	return strings.to_string(sb)
}

// ------------------------------------------------------------------ layout and rendering

@(private)
DOC_VK_TAB      :: u16(0x09)
@(private)
DOC_VK_RETURN   :: u16(0x0D)
@(private)
DOC_VK_BACK     :: u16(0x08)
@(private)
DOC_VK_DELETE   :: u16(0x2E)
@(private)
DOC_VK_LEFT     :: u16(0x25)
@(private)
DOC_VK_UP       :: u16(0x26)
@(private)
DOC_VK_RIGHT    :: u16(0x27)
@(private)
DOC_VK_DOWN     :: u16(0x28)
@(private)
DOC_VK_HOME     :: u16(0x24)
@(private)
DOC_VK_END      :: u16(0x23)
@(private)
DOC_VK_0        :: u16(0x30)
@(private)
DOC_VK_6        :: u16(0x36)
@(private)
DOC_VK_7        :: u16(0x37)
@(private)
DOC_VK_8        :: u16(0x38)
@(private)
DOC_VK_A        :: u16(0x41)
@(private)
DOC_VK_B        :: u16(0x42)
@(private)
DOC_VK_C        :: u16(0x43)
@(private)
DOC_VK_E        :: u16(0x45)
@(private)
DOC_VK_I        :: u16(0x49)
@(private)
DOC_VK_K        :: u16(0x4B)
@(private)
DOC_VK_L        :: u16(0x4C)
@(private)
DOC_VK_R        :: u16(0x52)
@(private)
DOC_VK_U        :: u16(0x55)
@(private)
DOC_VK_V        :: u16(0x56)
@(private)
DOC_VK_X        :: u16(0x58)
@(private)
DOC_VK_Y        :: u16(0x59)
@(private)
DOC_VK_Z        :: u16(0x5A)
@(private)
DOC_VK_BACKTICK :: u16(0xC0)
@(private)
DOC_VK_LBRACKET :: u16(0xDB)
@(private)
DOC_VK_RBRACKET :: u16(0xDD)

@(private)
Document_Visual_Line :: struct {
	start, end: int,
}

@(private)
document_opts_width :: proc(opts: Document_Editor_Options) -> f32 {
	return opts.width_dip > 0 ? opts.width_dip : DOCUMENT_DEFAULT_WIDTH
}

@(private)
document_opts_padding :: proc(opts: Document_Editor_Options) -> f32 {
	return opts.padding_dip > 0 ? opts.padding_dip : 12
}

@(private)
document_opts_gap :: proc(opts: Document_Editor_Options) -> f32 {
	return max(opts.gap_dip, 0)
}

@(private)
document_block_base_size :: proc(the: ^core.Theme, b: ^Document_Block) -> f32 {
	body := the.metrics.font_body
	if body <= 0 {
		body = 14
	}
	#partial switch b.kind {
	case .Heading:
		// Matches mygo richtext headingSizes = {1.8, 1.45, 1.2, 1.1, 1.0, 0.9}.
		scales := [6]f32{1.8, 1.45, 1.2, 1.1, 1.0, 0.9}
		return body * scales[clamp(int(b.level), 1, 6) - 1]
	case .Code:
		return body * 0.92
	}
	return body
}

@(private)
document_block_weight :: proc(b: ^Document_Block) -> u16 {
	return b.kind == .Heading ? u16(700) : u16(0)
}

@(private)
document_line_height :: proc(base_size: f32, kind: Document_Block_Kind = .Paragraph, level: u8 = 0) -> f32 {
	if kind == .Heading {
		return max(base_size * 1.2, 16)
	}
	return max(base_size * 1.35, 16)
}

@(private)
document_marker_width :: proc(b: ^Document_Block) -> f32 {
	#partial switch b.kind {
	case .Bullet_Item, .Ordered_Item:
		return 22
	case .Task_Item:
		return 20
	case .Quote:
		return 8
	}
	return 0
}

@(private)
document_content_width_px :: proc(cx: ^core.Context, doc: ^Document, bi: int, opts: Document_Editor_Options) -> f32 {
	block := &doc.blocks[bi]
	w := document_opts_width(opts) - 2 * document_opts_padding(opts) - document_marker_width(block)
	w -= f32(block.indent) * cx.theme.metrics.space_md
	if block.kind == .Code {
		w -= 16
	}
	return max(w, 40) * max(cx.dpi_scale, 0.01)
}

@(private)
document_measure_part :: proc(cx: ^core.Context, b: ^Document_Block, at: int, text: string, base: f32) -> core.Rich_Part {
	styles: Document_Inline_Set
	if len(b.text) > 0 {
		styles, _ = document_span_lookup(b, clamp(at, 0, len(b.text) - 1))
	}
	size := base
	family := b.kind == .Code ? "monospace" : ""
	if .Code in styles {
		size = base * 0.92
		family = "monospace"
	}
	weight := document_block_weight(b)
	if .Bold in styles {
		weight = 700
	}
	return core.Rich_Part {
		text        = text,
		size_dip    = size,
		font_family = family,
		font_weight = weight,
		font_italic = .Italic in styles,
		underline   = .Underline in styles,
		strike      = .Strike in styles || (b.kind == .Task_Item && b.checked),
	}
}

@(private)
document_measure_range :: proc(cx: ^core.Context, b: ^Document_Block, start, end: int, base: f32) -> f32 {
	if start >= end || start < 0 || end > len(b.text) {
		return 0
	}
	part := document_measure_part(cx, b, start, b.text[start:end], base)
	return core.rich_text_measure_part(cx, part, part.text)
}

// document_wrap_block computes visual lines (explicit newlines plus soft wrap)
// in the frame arena. It is the single source of truth for rendering, vertical
// navigation, Home/End and click-to-caret mapping.
@(private)
document_wrap_block :: proc(cx: ^core.Context, doc: ^Document, bi: int, max_width_px: f32) -> []Document_Visual_Line {
	if cx == nil || cx.arena == nil || bi < 0 || bi >= len(doc.blocks) {
		return nil
	}
	b := &doc.blocks[bi]
	cap := len(b.text) + 2
	raw, err := virtual.arena_alloc(
		cx.arena,
		uint(cap) * uint(size_of(Document_Visual_Line)),
		uint(align_of(Document_Visual_Line)),
	)
	if err != nil || raw == nil {
		return nil
	}
	lines := ([^]Document_Visual_Line)(raw_data(raw))
	count := 0
	text := b.text
	if len(text) == 0 {
		lines[0] = {0, 0}
		return lines[:1]
	}
	base := document_block_base_size(cx.theme, b)
	start := 0
	pos := 0
	width: f32
	for pos < len(text) {
		if text[pos] == '\n' {
			if count < cap {
				lines[count] = {start, pos}
				count += 1
			}
			pos += 1
			start = pos
			width = 0
			continue
		}
		next := document_utf8_next(text, pos)
		w := document_measure_range(cx, b, pos, next, base)
		if max_width_px > 0 && width + w > max_width_px && pos > start {
			brk := -1
			for j := pos; j > start; j -= 1 {
				if text[j - 1] == ' ' || text[j - 1] == '\t' {
					brk = j
					break
				}
			}
			if brk > start {
				line_end := brk
				for line_end > start && (text[line_end - 1] == ' ' || text[line_end - 1] == '\t') {
					line_end -= 1
				}
				if line_end == start {
					line_end = brk
				}
				if count < cap {
					lines[count] = {start, line_end}
					count += 1
				}
				start = brk
				for start < len(text) && (text[start] == ' ' || text[start] == '\t') {
					start += 1
				}
			} else {
				if count < cap {
					lines[count] = {start, pos}
					count += 1
				}
				start = pos
			}
			width = start < pos ? document_measure_range(cx, b, start, pos, base) : 0
			continue
		}
		width += w
		pos = next
	}
	if count < cap {
		lines[count] = {start, len(text)}
		count += 1
	}
	return lines[:count]
}

@(private)
document_line_for_byte :: proc(b: ^Document_Block, lines: []Document_Visual_Line, byte: int) -> int {
	if len(lines) == 0 {
		return 0
	}
	for li in 0 ..< len(lines) {
		line := lines[li]
		if byte >= line.start && byte < line.end {
			return li
		}
		if byte == line.end {
			if li + 1 >= len(lines) || lines[li + 1].start > byte {
				return li
			}
		}
	}
	return len(lines) - 1
}

@(private)
document_line_x :: proc(cx: ^core.Context, b: ^Document_Block, line: Document_Visual_Line, byte: int, base: f32) -> f32 {
	p := line.start
	x: f32
	target := clamp(byte, line.start, line.end)
	for p < target {
		next := min(document_utf8_next(b.text, p), target)
		x += document_measure_range(cx, b, p, next, base)
		p = next
	}
	return x
}

@(private)
document_line_byte_at_x :: proc(cx: ^core.Context, b: ^Document_Block, line: Document_Visual_Line, x: f32, base: f32) -> int {
	if line.start == line.end || x <= 0 {
		return line.start
	}
	p := line.start
	acc: f32
	best := line.start
	best_d := x
	for p < line.end {
		next := document_utf8_next(b.text, p)
		acc += document_measure_range(cx, b, p, next, base)
		d := acc - x
		if d < 0 {
			d = -d
		}
		if d < best_d {
			best_d = d
			best = next
		}
		p = next
	}
	return best
}

@(private)
document_boundary_add :: proc(bounds: []int, n: ^int, v, lo, hi: int) {
	if v < lo || v > hi {
		return
	}
	for i in 0 ..< n^ {
		if bounds[i] == v {
			return
		}
	}
	if n^ < len(bounds) {
		bounds[n^] = v
		n^ += 1
	}
}

@(private)
document_line_parts :: proc(
	cx: ^core.Context,
	doc: ^Document,
	bi: int,
	start, end: int,
	sel_start, sel_end: int,
	base: f32,
) -> []core.Rich_Part {
	if cx == nil || cx.arena == nil || bi < 0 || bi >= len(doc.blocks) {
		return nil
	}
	b := &doc.blocks[bi]
	lstart := clamp(start, 0, len(b.text))
	lend := clamp(end, lstart, len(b.text))
	if lstart >= lend {
		return nil
	}
	cap := len(b.spans) * 2 + 8
	raw_b, err := virtual.arena_alloc(cx.arena, uint(cap) * uint(size_of(int)), uint(align_of(int)))
	if err != nil || raw_b == nil {
		return nil
	}
	bounds := ([^]int)(raw_data(raw_b))
	n := 0
	document_boundary_add(bounds[:cap], &n, lstart, lstart, lend)
	document_boundary_add(bounds[:cap], &n, lend, lstart, lend)
	if sel_end > sel_start {
		document_boundary_add(bounds[:cap], &n, clamp(sel_start, lstart, lend), lstart, lend)
		document_boundary_add(bounds[:cap], &n, clamp(sel_end, lstart, lend), lstart, lend)
	}
	for span in b.spans {
		document_boundary_add(bounds[:cap], &n, span.start, lstart, lend)
		document_boundary_add(bounds[:cap], &n, span.end, lstart, lend)
	}
	for i in 1 ..< n {
		cur := bounds[i]
		j := i
		for j > 0 && bounds[j - 1] > cur {
			bounds[j] = bounds[j - 1]
			j -= 1
		}
		bounds[j] = cur
	}
	parts_cap := max(n - 1, 1)
	raw_p, perr := virtual.arena_alloc(cx.arena, uint(parts_cap) * uint(size_of(core.Rich_Part)), uint(align_of(core.Rich_Part)))
	if perr != nil || raw_p == nil {
		return nil
	}
	parts := ([^]core.Rich_Part)(raw_data(raw_p))
	out := 0
	the := cx.theme
	for i in 0 ..< n - 1 {
		a := bounds[i]
		zz := bounds[i + 1]
		if a >= zz {
			continue
		}
		styles: Document_Inline_Set
		link_id := 0
		for span in b.spans {
			if span.start <= a && zz <= span.end {
				styles += span.styles
				if span.link_id > 0 && link_id == 0 {
					link_id = span.link_id
				}
			}
		}
		size := base
		family := b.kind == .Code ? "monospace" : ""
		weight := document_block_weight(b)
		if .Bold in styles {
			weight = 700
		}
		checked_task := b.kind == .Task_Item && b.checked
		color := the.colors.fg
		if b.kind == .Quote || checked_task {
			color = the.colors.fg_muted
		}
		if .Code in styles {
			size = base * 0.92
			family = "monospace"
		}
		if .Link in styles || link_id > 0 {
			color = the.colors.primary
		}
		bg: [4]f32
		bg_rad: f32
		pad_x: f32
		selected := sel_end > sel_start && a >= sel_start && zz <= sel_end
		if .Code in styles {
			bg = [4]f32{the.colors.fg[0], the.colors.fg[1], the.colors.fg[2], 0.07}
			bg_rad = max(f32(3), size * 0.25)
			pad_x = 2.5
		}
		if selected {
			bg = the.colors.selection
			bg_rad = 0
		}
		parts[out] = core.Rich_Part {
			text                  = b.text[a:zz],
			color                 = color,
			size_dip              = size,
			font_family           = family,
			font_weight           = weight,
			font_italic           = .Italic in styles,
			underline             = .Underline in styles || .Link in styles || link_id > 0,
			strike                = .Strike in styles || checked_task,
			link                  = link_id,
			background_color      = bg,
			background_radius_dip = bg_rad,
			pad_x_dip             = pad_x,
		}
		out += 1
	}
	return parts[:out]
}

@(private)
document_click_mods_shift :: proc(cx: ^core.Context) -> bool {
	for i in 0 ..< cx.input.mouse_event_count {
		ev := cx.input.mouse_events[i]
		if ev.button == .Left && ev.down && .Shift in ev.mods {
			return true
		}
	}
	return false
}

@(private)
document_emit_line_parts :: proc(
	cx: ^core.Context,
	doc: ^Document,
	bi: int,
	start, end: int,
	sel_start, sel_end: int,
	base: f32,
	salt: uintptr,
	loc := #caller_location,
	result: ^Document_Editor_Result,
) {
	if start >= end {
		return
	}
	parts := document_line_parts(cx, doc, bi, start, end, sel_start, sel_end, base)
	if len(parts) == 0 {
		return
	}
	rr := core.rich_text(cx, parts, 0, salt, loc)
	if rr.clicked_link > 0 {
		url := document_link_url(&doc.blocks[bi], rr.clicked_link)
		if url != "" {
			result.clicked_link = url
			doc.last_link_frame = cx.win.frame_index
			doc.last_link_block = bi
			doc.last_link_id = rr.clicked_link
		}
	}
}

@(private)
document_render_line :: proc(
	cx: ^core.Context,
	doc: ^Document,
	bi: int,
	line: Document_Visual_Line,
	line_index: int,
	caret_line: int,
	sel_start, sel_end: int,
	base: f32,
	root_id: core.Box_ID,
	focused: bool,
	salt: uintptr,
	result: ^Document_Editor_Result,
	loc := #caller_location,
) -> bool {
	b := &doc.blocks[bi]
	line_h := document_line_height(base, b.kind, b.level)
	if line.start < 0 || line.start > len(b.text) {
		return false
	}
	row := core.push_box(cx, {
		label       = "document-line",
		salt        = salt + uintptr(line_index),
		flags       = {.Clickable},
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.size_fixed(line_h)},
		align       = .Center,
		justify     = b.align,
	}, loc)
	if row == nil {
		return false
	}
	line_x_for_local :: proc(cx: ^core.Context, b: ^Document_Block, line: Document_Visual_Line, base: f32, r: [4]f32, local_x: f32) -> f32 {
		x := local_x - r[0]
		if b.align != .Start {
			line_w := document_line_x(cx, b, line, line.end, base)
			row_w := r[2] - r[0]
			if b.align == .Center {
				x -= max(0, (row_w - line_w) * 0.5)
			} else if b.align == .End {
				x -= max(0, row_w - line_w)
			}
		}
		return x
	}
	if cx.build_pass == 1 && !cx.input.consumed && row.state != nil {
		r := row.state.prev_rect
		if r[2] > r[0] {
			// Mouse down starts drag/selection (double-click selects word,
			// triple-click selects block) and focuses the editor.
			for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
				if ev.button == .Left && ev.down && core.box_pointer_contains(cx, row, ev.pos) {
					cx.win.focus_id = root_id
					lp := core.box_pointer_local(cx, row, ev.pos)
					pos := document_line_byte_at_x(cx, b, line, line_x_for_local(cx, b, line, base, r, lp[0]), base)
					if .Shift in ev.mods {
						doc.caret = {bi, pos}
						doc.drag_unit = 1
					} else {
						doc.anchor = {bi, pos}
						doc.caret = {bi, pos}
						doc.drag_unit = 1
					}
					doc.dragging = true
					doc.drag_start_anchor = doc.anchor
					doc.drag_start_caret = doc.caret
					doc.pending = {}
					doc.pending_valid = false
					core.mark_state_dirty(cx)
				}
			}
			// Double / triple click selection on release.
			if clicks := core.was_clicked(cx, row.id); clicks > 0 {
				cx.win.focus_id = root_id
				lp := core.box_pointer_local(cx, row, cx.input.mouse_pos)
				pos := document_line_byte_at_x(cx, b, line, line_x_for_local(cx, b, line, base, r, lp[0]), base)
				if clicks >= 3 {
					doc.anchor = {bi, 0}
					doc.caret = {bi, len(b.text)}
				} else if clicks == 2 {
					ws, we := document_word_bounds(b.text, pos)
					doc.anchor = {bi, ws}
					doc.caret = {bi, we}
				} else {
					shift := document_click_mods_shift(cx)
					if !shift && !doc.dragging {
						doc.anchor = {bi, pos}
					}
					doc.caret = {bi, pos}
				}
				doc.pending = {}
				doc.pending_valid = false
				core.mark_state_dirty(cx)
			}
			// Active pointer drag extends selection across lines and blocks.
			if doc.dragging && .Left in cx.input.buttons_down {
				lp := core.box_pointer_local(cx, row, cx.input.mouse_pos)
				if lp[1] >= r[1] && lp[1] < r[3] {
					pos := document_line_byte_at_x(cx, b, line, line_x_for_local(cx, b, line, base, r, lp[0]), base)
					if doc.caret.block != bi || doc.caret.byte != pos {
						doc.caret = {bi, pos}
						doc.pending = {}
						doc.pending_valid = false
						core.mark_state_dirty(cx)
					}
				}
			}
		}
	}
	caret_here := focused && doc.caret.block == bi && caret_line == line_index
	if caret_here {
		cpos := clamp(doc.caret.byte, line.start, line.end)
		document_emit_line_parts(cx, doc, bi, line.start, cpos, sel_start, sel_end, base, salt ~ 0x11, loc, result)
		core.leaf(cx, {
			label     = "document-caret",
			flags     = {.Draw_Bg},
			size_spec = {core.size_fixed(1.5), core.size_fixed(line_h)},
			style     = {
				bg_color     = cx.theme.colors.primary,
				corner_radii = {1, 1, 1, 1},
			},
		}, loc)
		document_emit_line_parts(cx, doc, bi, cpos, line.end, sel_start, sel_end, base, salt ~ 0x22, loc, result)
	} else {
		document_emit_line_parts(cx, doc, bi, line.start, line.end, sel_start, sel_end, base, salt, loc, result)
	}
	core.pop_box(cx)
	return true
}

// document_block_margins returns (top, bottom) DIP margins around block `bi`,
// matching mygo's richtext Theme (headings: 0.6*size above when bi>0 and
// 0.25*body below; code blocks: 0.35*body around contiguous runs).
@(private)
document_block_margins :: proc(
	doc: ^Document,
	bi: int,
	the: ^core.Theme,
) -> (top, bottom: f32) {
	body := the.metrics.font_body > 0 ? the.metrics.font_body : f32(14)
	b := &doc.blocks[bi]
	#partial switch b.kind {
	case .Heading:
		if bi > 0 {
			top = document_block_base_size(the, b) * 0.6
		}
		bottom = body * 0.25
	case .Code:
		if bi == 0 || doc.blocks[bi - 1].kind != .Code {
			top = body * 0.35
		}
		if bi + 1 >= len(doc.blocks) || doc.blocks[bi + 1].kind != .Code {
			bottom = body * 0.35
		}
	}
	return
}

@(private)
document_render_block :: proc(
	cx: ^core.Context,
	doc: ^Document,
	bi: int,
	opts: Document_Editor_Options,
	sel_start, sel_end: int,
	focused: bool,
	root_id: core.Box_ID,
	result: ^Document_Editor_Result,
	loc := #caller_location,
) {
	b := &doc.blocks[bi]
	the := cx.theme
	body := the.metrics.font_body > 0 ? the.metrics.font_body : f32(14)
	if b.kind == .Rule {
		core.leaf(cx, {
			label     = "document-rule",
			salt      = uintptr(bi + 1),
			flags     = {.Draw_Bg},
			size_spec = {core.SIZE_GROW, core.size_fixed(1)},
			margin    = {0, 5, 0, 5},
			style     = {bg_color = the.colors.border},
		}, loc)
		return
	}
	base := document_block_base_size(the, b)
	width_px := document_content_width_px(cx, doc, bi, opts)
	lines := document_wrap_block(cx, doc, bi, width_px)
	if lines == nil {
		lines = []Document_Visual_Line{{0, len(b.text)}}
	}
	caret_li := -1
	if focused && doc.caret.block == bi {
		caret_li = document_line_for_byte(b, lines, doc.caret.byte)
	}

	outer_flags: core.Box_Flags
	outer_style: core.Box_Style
	pad: [4]f32
	gap: f32 = 6
	#partial switch b.kind {
	case .Code:
		outer_flags += {.Draw_Bg}
		code_rad := body * 0.3
		outer_style = {
			bg_color     = [4]f32{the.colors.fg[0], the.colors.fg[1], the.colors.fg[2], 0.07},
			corner_radii = {code_rad, code_rad, code_rad, code_rad},
		}
		pad = {body * 0.7, body * 0.5, body * 0.7, body * 0.5}
	case .Quote:
		// mygo draws a quote as a 3 DIP rounded left rule beside muted text.
		pad = {10, 0, 8, 0}
	}
	// Nested list rows shift by one theme step per level; the content width
	// above already reserved the same amount.
	pad[0] += f32(b.indent) * the.metrics.space_md

	top_m, bot_m := document_block_margins(doc, bi, the)
	margin := [4]f32{0, top_m, 0, bot_m}
	outer := core.push_box(cx, {
		label       = "document-block",
		salt        = uintptr(bi + 1),
		flags       = outer_flags,
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		padding     = pad,
		margin      = margin,
		gap         = gap,
		style       = outer_style,
	}, loc)
	if outer == nil {
		return
	}

	line_h := document_line_height(base, b.kind, b.level)
	#partial switch b.kind {
	case .Bullet_Item:
		core.leaf(cx, {
			label       = "document-marker",
			salt        = uintptr(bi + 1),
			flags       = {.Draw_Text},
			size_spec   = {core.size_fixed(22), core.size_fixed(line_h)},
			text        = document_bullet_marker(b.indent),
			text_align  = .End,
			text_valign = .Center,
			style       = {text_color = the.colors.fg, font_size_dip = base},
		}, loc)
	case .Ordered_Item:
		// The leaf keeps the string until the frame's flush, so it must not
		// point at a stack buffer: the next ordered block's marker would
		// overwrite it and every marker would read the same number.
		marker := document_ordered_marker(doc, bi)
		core.leaf(cx, {
			label       = "document-marker",
			salt        = uintptr(bi + 1),
			flags       = {.Draw_Text},
			size_spec   = {core.size_fixed(22), core.size_fixed(line_h)},
			text        = marker,
			text_align  = .End,
			text_valign = .Center,
			style       = {text_color = the.colors.fg, font_size_dip = base},
		}, loc)
	case .Task_Item:
		box_sz := f32(int(base * 0.95 + 0.5))
		box_rad := box_sz * 0.25
		cb_wrap := core.push_box(cx, {
			label       = "document-task-wrap",
			salt        = uintptr(bi + 1),
			layout_axis = .Horizontal,
			size_spec   = {core.size_fixed(20), core.size_fixed(line_h)},
			align       = .Center,
			justify     = .Center,
		}, loc)
		if cb_wrap != nil {
			cb_flags := b.checked ? core.Box_Flags{.Clickable, .Draw_Bg, .Draw_Text} : core.Box_Flags{.Clickable, .Draw_Border}
			cb := core.leaf(cx, {
				label     = "document-task",
				salt      = uintptr(bi + 1),
				flags     = cb_flags,
				size_spec = {core.size_fixed(box_sz), core.size_fixed(box_sz)},
				icon      = b.checked ? core.Icon.Check : core.Icon.None,
				style     = {
					bg_color     = b.checked ? the.colors.primary : {},
					border_color = the.colors.fg_muted,
					border_width = b.checked ? 0 : 1.25,
					corner_radii = {box_rad, box_rad, box_rad, box_rad},
					text_color   = b.checked ? the.colors.on_primary : the.colors.fg,
				},
			}, loc)
			if cx.build_pass == 1 && cb != nil && core.was_clicked(cx, cb.id) > 0 {
				cx.win.focus_id = root_id
				if document_toggle_task(doc, bi) {
					result.changed = true
					doc.last_change_frame = cx.win.frame_index
					core.mark_state_dirty(cx)
				}
			}
			core.pop_box(cx)
		}
	case .Quote:
		core.leaf(cx, {
			label     = "document-quote-bar",
			salt      = uintptr(bi + 1),
			flags     = {.Draw_Bg},
			size_spec = {core.size_fixed(3), core.SIZE_GROW},
			style     = {
				bg_color     = the.colors.border,
				corner_radii = {1.5, 1.5, 1.5, 1.5},
			},
		}, loc)
	}

	content := core.push_box(cx, {
		label       = "document-content",
		salt        = uintptr(bi + 1),
		layout_axis = .Vertical,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		gap         = 0,
	}, loc)
	if content != nil {
		for line, li in lines {
			_ = document_render_line(cx, doc, bi, line, li, caret_li, sel_start, sel_end, base, root_id, focused, uintptr(bi + 1) * 0x1000 + uintptr(li + 1), result, loc)
		}
		core.pop_box(cx)
	}
	core.pop_box(cx)
}

@(private)
document_selection_for_block :: proc(doc: ^Document, bi: int) -> (s, e: int) {
	if !document_has_selection(doc) {
		return 0, 0
	}
	start, end := document_ordered_selection(doc)
	if bi < start.block || bi > end.block {
		return 0, 0
	}
	b := &doc.blocks[bi]
	s = bi == start.block ? start.byte : 0
	e = bi == end.block ? end.byte : len(b.text)
	return
}

// ------------------------------------------------------------------ navigation

@(private)
document_prev_editable :: proc(doc: ^Document, bi: int) -> int {
	for i := bi - 1; i >= 0; i -= 1 {
		if doc.blocks[i].kind != .Rule {
			return i
		}
	}
	return -1
}

@(private)
document_next_editable :: proc(doc: ^Document, bi: int) -> int {
	for i := bi + 1; i < len(doc.blocks); i += 1 {
		if doc.blocks[i].kind != .Rule {
			return i
		}
	}
	return -1
}

@(private)
document_move_to :: proc(doc: ^Document, pos: Document_Position, extend: bool) {
	if !extend {
		doc.anchor = pos
	}
	doc.caret = pos
	doc.pending = {}
	doc.pending_valid = false
}

@(private)
document_move_horizontal :: proc(doc: ^Document, dir: int, extend: bool) -> bool {
	if doc == nil {
		return false
	}
	if document_has_selection(doc) && !extend {
		start, end := document_ordered_selection(doc)
		pos := dir < 0 ? start : end
		document_move_to(doc, pos, false)
		return true
	}
	b := &doc.blocks[doc.caret.block]
	if dir < 0 {
		if doc.caret.byte > 0 {
			document_move_to(doc, {doc.caret.block, document_utf8_prev(b.text, doc.caret.byte)}, extend)
			return true
		}
		pi := document_prev_editable(doc, doc.caret.block)
		if pi < 0 {
			return false
		}
		document_move_to(doc, {pi, len(doc.blocks[pi].text)}, extend)
		return true
	}
	if doc.caret.byte < len(b.text) {
		document_move_to(doc, {doc.caret.block, document_utf8_next(b.text, doc.caret.byte)}, extend)
		return true
	}
	ni := document_next_editable(doc, doc.caret.block)
	if ni < 0 {
		return false
	}
	document_move_to(doc, {ni, 0}, extend)
	return true
}

@(private)
document_move_vertical :: proc(cx: ^core.Context, doc: ^Document, opts: Document_Editor_Options, dir: int, extend: bool) -> bool {
	if doc == nil {
		return false
	}
	bi := doc.caret.block
	b := &doc.blocks[bi]
	base := document_block_base_size(cx.theme, b)
	lines := document_wrap_block(cx, doc, bi, document_content_width_px(cx, doc, bi, opts))
	if lines == nil {
		return false
	}
	li := document_line_for_byte(b, lines, doc.caret.byte)
	x := document_line_x(cx, b, lines[li], doc.caret.byte, base)
	target_li := li + dir
	target_bi := bi
	varies := false
	if target_li < 0 {
		target_bi = document_prev_editable(doc, bi)
		if target_bi < 0 {
			return false
		}
		tb := &doc.blocks[target_bi]
		tbase := document_block_base_size(cx.theme, tb)
		tlines := document_wrap_block(cx, doc, target_bi, document_content_width_px(cx, doc, target_bi, opts))
		if tlines == nil {
			return false
		}
		target_li = len(tlines) - 1
		target := document_line_byte_at_x(cx, tb, tlines[target_li], x, tbase)
		document_move_to(doc, {target_bi, target}, extend)
		varies = true
	} else if target_li >= len(lines) {
		target_bi = document_next_editable(doc, bi)
		if target_bi < 0 {
			return false
		}
		tb := &doc.blocks[target_bi]
		tbase := document_block_base_size(cx.theme, tb)
		tlines := document_wrap_block(cx, doc, target_bi, document_content_width_px(cx, doc, target_bi, opts))
		if tlines == nil {
			return false
		}
		target_li = 0
		target := document_line_byte_at_x(cx, tb, tlines[target_li], x, tbase)
		document_move_to(doc, {target_bi, target}, extend)
		varies = true
	}
	if !varies {
		target := document_line_byte_at_x(cx, b, lines[target_li], x, base)
		document_move_to(doc, {bi, target}, extend)
	}
	return true
}

@(private)
document_move_home_end :: proc(cx: ^core.Context, doc: ^Document, opts: Document_Editor_Options, to_end: bool, extend: bool) -> bool {
	if doc == nil {
		return false
	}
	bi := doc.caret.block
	b := &doc.blocks[bi]
	lines := document_wrap_block(cx, doc, bi, document_content_width_px(cx, doc, bi, opts))
	if lines == nil {
		return false
	}
	li := document_line_for_byte(b, lines, doc.caret.byte)
	target := to_end ? lines[li].end : lines[li].start
	document_move_to(doc, {bi, target}, extend)
	return true
}

@(private)
document_looks_like_url :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] == ' ' || s[i] == '\n' || s[i] == '\t' {
			return false
		}
	}
	return strings.has_prefix(s, "http://") ||
	       strings.has_prefix(s, "https://") ||
	       strings.has_prefix(s, "mailto:") ||
	       strings.has_prefix(s, "www.")
}

@(private)
document_apply_block_shortcut :: proc(doc: ^Document, bi: int, end_byte: int) -> bool {
	b := &doc.blocks[bi]
	if end_byte <= 0 || end_byte > len(b.text) || b.text[end_byte - 1] != ' ' {
		return false
	}
	prefix := b.text[:end_byte - 1]
	if len(prefix) == 0 {
		return false
	}
	new_kind: Document_Block_Kind
	new_level: u8
	new_checked: bool
	new_number := 1
	matched := false

	// Headings: "#" .. "######"
	all_hash := len(prefix) <= 6
	for i in 0 ..< len(prefix) {
		if prefix[i] != '#' {
			all_hash = false
			break
		}
	}
	if all_hash {
		new_kind = .Heading
		new_level = u8(len(prefix))
		matched = true
	} else if prefix == "-" || prefix == "*" || prefix == "+" {
		new_kind = .Bullet_Item
		matched = true
	} else if prefix == "[]" || prefix == "[ ]" || prefix == "- [ ]" || prefix == "-[ ]" {
		new_kind = .Task_Item
		new_checked = false
		matched = true
	} else if prefix == "[x]" || prefix == "[X]" || prefix == "- [x]" || prefix == "- [X]" {
		new_kind = .Task_Item
		new_checked = true
		matched = true
	} else if prefix == ">" {
		new_kind = .Quote
		matched = true
	} else if len(prefix) >= 2 && (prefix[len(prefix) - 1] == '.' || prefix[len(prefix) - 1] == ')') {
		all_digits := true
		num := 0
		for i in 0 ..< len(prefix) - 1 {
			c := prefix[i]
			if c < '0' || c > '9' {
				all_digits = false
				break
			}
			num = num * 10 + int(c - '0')
		}
		if all_digits {
			new_kind = .Ordered_Item
			new_number = num > 0 ? num : 1
			matched = true
		}
	}
	if !matched {
		return false
	}
	_ = document_replace_range(doc, bi, 0, end_byte, "")
	b.kind = new_kind
	b.level = new_level
	b.checked = new_checked
	if new_kind == .Ordered_Item {
		b.number = new_number
	}
	if new_kind != .Bullet_Item && new_kind != .Ordered_Item && new_kind != .Task_Item {
		b.indent = 0
	}
	doc.caret = {bi, 0}
	doc.anchor = doc.caret
	doc.pending = {}
	doc.pending_valid = false
	doc.revision += 1
	return true
}

@(private)
document_apply_inline_shortcut :: proc(doc: ^Document, bi: int, caret_byte: int) -> bool {
	b := &doc.blocks[bi]
	if caret_byte <= 0 || caret_byte > len(b.text) {
		return false
	}
	before := b.text[:caret_byte]
	n := len(before)
	last := before[n - 1]
	if last != '*' && last != '_' && last != '`' && last != '~' {
		return false
	}
	mark_len := 1
	if (last == '*' || last == '_' || last == '~') && n >= 2 && before[n - 2] == last {
		mark_len = 2
	}
	if last == '~' && mark_len == 1 {
		return false
	}
	close_at := n - mark_len
	if close_at <= 0 || document_is_space(before[close_at - 1]) {
		return false
	}
	mark := before[close_at:n]
	open := -1
	for i := close_at - 1; i >= 0; i -= 1 {
		if i + mark_len < close_at && before[i:i + mark_len] == mark {
			if (i > 0 && before[i - 1] == last) || before[i + mark_len] == last || document_is_space(before[i + mark_len]) {
				continue
			}
			if last == '_' && i > 0 && document_is_word(before[i - 1]) {
				continue
			}
			open = i
			break
		}
	}
	if open < 0 {
		return false
	}
	style: Document_Inline
	if mark == "**" || mark == "__" {
		style = .Bold
	} else if mark == "*" || mark == "_" {
		style = .Italic
	} else if mark == "`" {
		style = .Code
	} else {
		style = .Strike
	}
	// Remember plain typing style from before the opening marker so text typed
	// right after the closing marker exits the newly applied inline format.
	plain: Document_Inline_Set
	if open > 0 {
		st, _ := document_style_at(b, open)
		plain = st - {.Link}
	}
	document_spans_apply(doc, b, open + mark_len, close_at, Document_Inline_Set{style}, true)
	_ = document_replace_range(doc, bi, close_at, close_at + mark_len, "")
	_ = document_replace_range(doc, bi, open, open + mark_len, "")
	new_pos := close_at - mark_len
	doc.caret = {bi, new_pos}
	doc.anchor = doc.caret
	doc.pending = plain
	doc.pending_valid = true
	doc.revision += 1
	return true
}

@(private)
document_apply_live_markdown :: proc(doc: ^Document, inserted: string) -> bool {
	if doc == nil || len(inserted) != 1 || document_has_selection(doc) {
		return false
	}
	bi := doc.caret.block
	if bi < 0 || bi >= len(doc.blocks) || doc.blocks[bi].kind == .Code {
		return false
	}
	ch := inserted[0]
	if ch == ' ' {
		return document_apply_block_shortcut(doc, bi, doc.caret.byte)
	}
	if ch == '*' || ch == '_' || ch == '`' || ch == '~' {
		return document_apply_inline_shortcut(doc, bi, doc.caret.byte)
	}
	return false
}

@(private)
document_enter_impl :: proc(doc: ^Document) -> bool {
	if doc == nil {
		return false
	}
	b := &doc.blocks[doc.caret.block]
	if b.kind == .Code {
		if document_has_selection(doc) {
			_ = document_delete_selection_impl(doc)
		}
		return document_insert_segment(doc, doc.caret.block, doc.caret.byte, "\n")
	}
	// Typing "```" and pressing Enter converts the paragraph into a Code block.
	if !document_has_selection(doc) && doc.caret.byte == len(b.text) && strings.has_prefix(b.text, "```") {
		tail := b.text[3:]
		if !strings.contains(tail, "`") {
			_ = document_replace_range(doc, doc.caret.block, 0, len(b.text), "")
			b.kind = .Code
			b.level = 0
			b.indent = 0
			b.checked = false
			b.number = 0
			doc.caret = {doc.caret.block, 0}
			doc.anchor = doc.caret
			doc.pending = {}
			doc.pending_valid = false
			doc.revision += 1
			return true
		}
	}
	if (b.kind == .Bullet_Item || b.kind == .Ordered_Item || b.kind == .Task_Item || b.kind == .Quote) &&
	   len(b.text) == 0 {
		if (b.kind == .Bullet_Item || b.kind == .Ordered_Item || b.kind == .Task_Item) && b.indent > 0 {
			b.indent -= 1
		} else {
			b.kind = .Paragraph
			b.level = 0
			b.number = 0
			b.checked = false
		}
		doc.caret = {doc.caret.block, 0}
		doc.anchor = doc.caret
		doc.revision += 1
		return true
	}
	if document_has_selection(doc) {
		_ = document_delete_selection_impl(doc)
	}
	pos := doc.caret
	return document_split_at(doc, pos.block, pos.byte)
}

// ------------------------------------------------------------------ input

@(private)
document_copy_selection :: proc(cx: ^core.Context, doc: ^Document) -> bool {
	if !document_has_selection(doc) || cx.win.clipboard_set == nil {
		return false
	}
	text := document_selection_plain_text(doc, context.temp_allocator)
	if text == "" {
		return false
	}
	return cx.win.clipboard_set(cx.win.clipboard_data, text)
}

@(private)
document_handle_input :: proc(
	cx: ^core.Context,
	doc: ^Document,
	opts: Document_Editor_Options,
	root_id: core.Box_ID,
	result: ^Document_Editor_Result,
) -> (changed: bool) {
	if cx.input.consumed {
		return false
	}
	mutated := false
	handled := false
	for ki in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[ki]
		handled = true
		shift := .Shift in chord.mods
		alt := .Alt in chord.mods
		cmd := (.Ctrl in chord.mods) || (.Super in chord.mods)
		if cmd {
			toggle_inline :: proc(doc: ^Document, style: Document_Inline, mutated: ^bool, changed: ^bool) {
				apply := document_has_selection(doc)
				if !apply {
					ws, we := document_word_bounds(doc.blocks[doc.caret.block].text, doc.caret.byte)
					apply = ws != we
				}
				if apply {
					if document_toggle_style_impl(doc, style) {
						mutated^ = true
						changed^ = true
					}
				} else {
					document_toggle_pending(doc, style)
					changed^ = true
				}
			}
			if alt && !shift && chord.vk_code >= DOC_VK_0 && chord.vk_code <= DOC_VK_6 {
				if document_set_heading(doc, u8(chord.vk_code - DOC_VK_0)) {
					changed = true
				}
				continue
			}
			switch chord.vk_code {
			case DOC_VK_A:
				doc.anchor = {0, 0}
				doc.caret = {len(doc.blocks) - 1, len(doc.blocks[len(doc.blocks) - 1].text)}
				doc.pending = {}
				doc.pending_valid = false
				changed = true
			case DOC_VK_C:
				_ = document_copy_selection(cx, doc)
			case DOC_VK_X:
				if shift {
					toggle_inline(doc, .Strike, &mutated, &changed)
				} else if document_copy_selection(cx, doc) {
					if document_delete_selection_impl(doc) {
						mutated = true
						changed = true
					}
				}
			case DOC_VK_V:
				if cx.win.clipboard_get != nil {
					pasted := cx.win.clipboard_get(cx.win.clipboard_data, context.temp_allocator)
					if len(pasted) > 0 {
						if document_insert_text(doc, pasted) {
							mutated = true
							changed = true
						}
					}
				}
			case DOC_VK_B:
				toggle_inline(doc, .Bold, &mutated, &changed)
			case DOC_VK_I:
				toggle_inline(doc, .Italic, &mutated, &changed)
			case DOC_VK_U:
				toggle_inline(doc, .Underline, &mutated, &changed)
			case DOC_VK_BACKTICK:
				toggle_inline(doc, .Code, &mutated, &changed)
			case DOC_VK_E:
				if shift {
					toggle_inline(doc, .Code, &mutated, &changed)
				} else if !alt {
					if document_set_align(doc, .Center) {
						changed = true
					}
				}
			case DOC_VK_L:
				if shift {
					if document_toggle_block_kind(doc, .Task_Item) {
						changed = true
					}
				} else if !alt {
					if document_set_align(doc, .Start) {
						changed = true
					}
				}
			case DOC_VK_R:
				if !shift && !alt {
					if document_set_align(doc, .End) {
						changed = true
					}
				}
			case DOC_VK_7:
				if shift && !alt {
					if document_toggle_block_kind(doc, .Ordered_Item) {
						changed = true
					}
				}
			case DOC_VK_8:
				if shift && !alt {
					if document_toggle_block_kind(doc, .Bullet_Item) {
						changed = true
					}
				}
			case DOC_VK_RBRACKET:
				if !alt {
					if document_indent(doc, 1) {
						changed = true
					}
				}
			case DOC_VK_LBRACKET:
				if !alt {
					if document_indent(doc, -1) {
						changed = true
					}
				}
			case DOC_VK_K:
				if !shift && !alt && document_has_selection(doc) {
					sel_txt := strings.trim_space(document_selection_plain_text(doc, context.temp_allocator))
					if document_looks_like_url(sel_txt) {
						if document_set_link_selection(doc, sel_txt) {
							changed = true
						}
					}
				}
			case DOC_VK_Z:
				if mutated {
					document_commit(doc)
					mutated = false
				}
				if shift {
					if document_redo(doc) {
						changed = true
					}
				} else if document_undo(doc) {
					changed = true
				}
			case DOC_VK_Y:
				if mutated {
					document_commit(doc)
					mutated = false
				}
				if document_redo(doc) {
					changed = true
				}
			}
			continue
		}
		switch chord.vk_code {
		case DOC_VK_TAB:
			cur_b := &doc.blocks[doc.caret.block]
			if cur_b.kind == .Bullet_Item || cur_b.kind == .Ordered_Item || cur_b.kind == .Task_Item {
				if document_indent(doc, shift ? -1 : 1) {
					changed = true
				}
			} else if cur_b.kind == .Code && !shift {
				if document_insert_text(doc, "\t") {
					mutated = true
					changed = true
				}
			}
		case DOC_VK_RETURN:
			if document_enter_impl(doc) {
				mutated = true
				changed = true
			}
		case DOC_VK_BACK:
			if document_backspace(doc) {
				mutated = true
				changed = true
			}
		case DOC_VK_DELETE:
			if document_delete_forward(doc) {
				mutated = true
				changed = true
			}
		case DOC_VK_LEFT:
			if document_move_horizontal(doc, -1, shift) {
				changed = true
			}
		case DOC_VK_RIGHT:
			if document_move_horizontal(doc, 1, shift) {
				changed = true
			}
		case DOC_VK_UP:
			if document_move_vertical(cx, doc, opts, -1, shift) {
				changed = true
			}
		case DOC_VK_DOWN:
			if document_move_vertical(cx, doc, opts, 1, shift) {
				changed = true
			}
		case DOC_VK_HOME:
			if document_move_home_end(cx, doc, opts, false, shift) {
				changed = true
			}
		case DOC_VK_END:
			if document_move_home_end(cx, doc, opts, true, shift) {
				changed = true
			}
		}
	}

	if cx.input.text_len > 0 {
		handled = true
		raw := cx.input.text_utf8[:cx.input.text_len]
		clean := make([dynamic]u8, 0, len(raw), context.temp_allocator)
		defer delete(clean)
		for i in 0 ..< len(raw) {
			ch := raw[i]
			if ch == '\r' {
				continue
			}
			if ch < 0x20 && ch != '\n' {
				continue
			}
			if ch == 0x7F {
				continue
			}
			append(&clean, ch)
		}
		if len(clean) > 0 {
			ins_s := string(clean[:])
			if document_insert_text(doc, ins_s) {
				_ = document_apply_live_markdown(doc, ins_s)
				mutated = true
				changed = true
			}
		}
	}

	if mutated {
		document_commit(doc)
	}
	if changed {
		doc.last_change_frame = cx.win.frame_index
	}
	if handled {
		cx.input.consumed = true
	}
	return changed
}

// ------------------------------------------------------------------ widget

// document_editor renders and edits `doc`. It is caller-owned: state lives in
// `doc`, not in globals. Cmd/Ctrl+B/I/` toggle inline styles, Cmd/Ctrl+Shift+X
// strikes, Enter splits, Backspace merges, arrows cross visual lines and blocks,
// and Cmd/Ctrl+Z/Y undo/redo.
document_editor :: proc(
	cx: ^core.Context,
	doc: ^Document,
	opts: Document_Editor_Options = {},
	loc := #caller_location,
) -> (result: Document_Editor_Result) {
	if cx == nil || doc == nil || len(doc.blocks) == 0 {
		return
	}
	width := document_opts_width(opts)
	pad := document_opts_padding(opts)
	gap := document_opts_gap(opts)

	root_flags := core.Box_Flags{.Clickable, .Focusable, .Clip}
	cur_bi := clamp(doc.caret.block, 0, len(doc.blocks) - 1)
	cur_kind := doc.blocks[cur_bi].kind
	if cur_kind == .Bullet_Item || cur_kind == .Ordered_Item || cur_kind == .Task_Item || cur_kind == .Code {
		root_flags += {.Accepts_Tab}
	}
	root := core.push_box(cx, {
		label       = "document-editor",
		salt        = opts.salt,
		flags       = root_flags,
		layout_axis = .Vertical,
		size_spec   = {core.size_fixed(width), core.size_children()},
		padding     = {pad, pad, pad, pad},
		gap         = gap,
		text_edit   = true,
		key_ctx     = {.Text_Input},
		style       = {
			// mygo's editor is a tinted field (surface) inside the page, like
			// its text inputs, not a second white surface.
			bg_color     = cx.theme.colors.surface,
			border_color = cx.theme.colors.border,
			border_width = 1,
			corner_radii = {cx.theme.metrics.radius_md, cx.theme.metrics.radius_md, cx.theme.metrics.radius_md, cx.theme.metrics.radius_md},
		},
	}, loc)
	if root == nil {
		return
	}
	if !opts.chromeless {
		root.flags += {.Draw_Bg, .Draw_Border}
	}
	result.id = root.id

	if doc.dragging && .Left not_in cx.input.buttons_down {
		doc.dragging = false
	}
	if opts.autofocus && cx.win.focus_id == 0 {
		cx.win.focus_id = root.id
	}
	if cx.build_pass == 1 && core.was_clicked(cx, root.id) > 0 {
		cx.win.focus_id = root.id
		core.mark_state_dirty(cx)
	}
	focused := cx.win.focus_id == root.id
	if focused && cx.win.hot_id == root.id {
		core.request_cursor(cx, .Text)
	}
	if focused {
		if document_handle_input(cx, doc, opts, root.id, &result) {
			core.mark_state_dirty(cx)
		}
	}
	// Update Accepts_Tab after input so turning a paragraph into a list takes
	// effect for Tab on the next keystroke without waiting an extra frame.
	doc.caret = document_clamp_position(doc, doc.caret)
	doc.anchor = document_clamp_position(doc, doc.anchor)
	next_kind := doc.blocks[doc.caret.block].kind
	if next_kind == .Bullet_Item || next_kind == .Ordered_Item || next_kind == .Task_Item || next_kind == .Code {
		root.flags += {.Accepts_Tab}
	} else {
		root.flags -= {.Accepts_Tab}
	}
	result.changed = result.changed || doc.last_change_frame == cx.win.frame_index
	if focused && !opts.chromeless {
		root.style.border_color = cx.theme.colors.primary
	}

	for bi in 0 ..< len(doc.blocks) {
		sel_s, sel_e := document_selection_for_block(doc, bi)
		document_render_block(cx, doc, bi, opts, sel_s, sel_e, focused, root.id, &result, loc)
	}

	// Caret line is resolved inside document_render_block; recompute here for the
	// next frame is unnecessary. The helper above receives -1 and derives it from
	// doc.caret per block.

	if doc.last_link_frame == cx.win.frame_index && doc.last_link_block >= 0 &&
	   doc.last_link_block < len(doc.blocks) {
		result.clicked_link = document_link_url(&doc.blocks[doc.last_link_block], doc.last_link_id)
	}
	result.focused = focused
	result.caret_block = doc.caret.block
	result.caret_byte = doc.caret.byte
	result.anchor_block = doc.anchor.block
	result.anchor_byte = doc.anchor.byte
	result.can_undo = document_can_undo(doc)
	result.can_redo = document_can_redo(doc)
	core.pop_box(cx)
	return
}
