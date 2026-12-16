package nautilus

// Task 10 (M3): 右侧 Tag 检查器与结构化解码诊断。
//
// Tag 行提取只读文档的根元素（不展开序列），关键字来自生成的
// `tag_keywords.odin`；搜索覆盖 Tag 号、Keyword 与值文本三路。

import "core:fmt"
import "core:time"
import "core:os"
import "core:strings"
import d "../vendor/dicom"

Tag_Row :: struct {
	tag:     u32,
	keyword: string,
	vr:      string,
	length:  u32,
	value:   string, // trimmed, ellipsised for display; points into doc
	// is_sequence marks an SQ row, which can be expanded to show the
	// elements of its items. `parent` is the owning row for a child, or -1
	// at the root: the list stays flat and the tree is a convention.
	is_sequence: bool,
	parent:      int,
	depth:       int,
	// vr_kind is the resolved VR, kept alongside the display string so the
	// painter can tone the column without re-parsing "US"/"LO".
	vr_kind: d.VR,
}

// max_tag_value_chars keeps long binary values from being copied into
// the inspector list; the diagnostic panel shows the byte count instead.
MAX_TAG_VALUE_CHARS :: 64

// extract_tag_rows lists the document's root elements as displayable
// rows. Text VRs are shown verbatim (ellipsised); binary VRs as
// "<N bytes>". The rows and every string they own are allocated from
// `allocator`: the document (and its mmap) dies when the caller is done.
extract_tag_rows :: proc(doc: ^d.Document, allocator := context.allocator) -> []Tag_Row {
	elems := d.document_root(doc)
	// A sequence contributes its own row plus the elements of its first
	// item, so the final count can exceed len(elems). Grow a dynamic array
	// and hand back a fixed slice at the end.
	rows := make([dynamic]Tag_Row, 0, len(elems) * 2, allocator)

	// The file-meta group (0002) lives in its own span; without walking it
	// the table starts at 0008 and TransferSyntaxUID is invisible.
	meta := d.document_elements(doc, doc.meta_span)
	all := make([dynamic]d.Element, 0, len(meta) + len(elems), allocator)
	append(&all, ..meta)
	append(&all, ..elems)
	defer delete(all)

	for e in all {
		kw := d.tag_keyword(e.tag)
		// format_element_value owns the VR dispatch: sequence, encapsulated,
		// numeric, text, then the byte count. Numeric VRs used to fall
		// straight through to "<N bytes>", which is what made US/UL/SS/SL/
		// FL/FD tags look broken in the table.
		value := format_element_value(doc, e)
		is_seq := .Sequence in e.flags
		// The document is destroyed when this proc returns, so every string
		// that points into its mmap must be cloned.
		parent := len(rows)
		append(&rows, Tag_Row{
			tag = d.tag_to_u32(e.tag),
			keyword = strings.clone(tag_keyword_or_private(d.tag_to_u32(e.tag)), allocator),
			vr = fmt.aprintf("%v", d.resolve_vr(doc, e), allocator = allocator),
			length = e.length,
			value = strings.clone(value, allocator),
			vr_kind = d.resolve_vr(doc, e),
			is_sequence = is_seq,
			parent = -1,
			depth = 0,
		})
		// A sequence's first item's elements are appended as indented
		// children so the row can be expanded.
		if is_seq {
			for it in d.document_items(doc, e) {
				for ce in d.document_elements(doc, it.span) {
					append(&rows, Tag_Row{
						tag = d.tag_to_u32(ce.tag),
						keyword = strings.clone(tag_keyword_or_private(d.tag_to_u32(ce.tag)), allocator),
						vr = fmt.aprintf("%v", d.resolve_vr(doc, ce), allocator = allocator),
						length = ce.length,
						value = strings.clone(format_element_value(doc, ce), allocator),
						vr_kind = d.resolve_vr(doc, ce),
						is_sequence = .Sequence in ce.flags,
						parent = parent,
						depth = 1,
					})
				}
				break // first item only: enough to see the shape
			}
		}
	}
	return rows[:]
}

// filter_tag_rows returns the indices whose tag hex, keyword, or value
// contains `query` (case-insensitive). An empty query matches all.
// tag_hex_query normalizes a tag search like "x00080021", "0008,0021",
// "(0008,0021)" or just a group/element fragment into contiguous lowercase
// hex. `ok` is false for anything that is not a pure hex expression (so a
// keyword like "window" never accidentally matches hex digits).
@(private)
tag_hex_query :: proc(query: string) -> (hex: string, ok: bool) {
	buf: [dynamic]u8
	runes := 0
	for c in query {
		switch c {
		case 'x', 'X', '(', ')', ',', ' ', '\t':
			// separators / conventional prefix
		case '0'..='9', 'a'..='f', 'A'..='F':
			append(&buf, u8(c))
			runes += 1
		case:
			return "", false
		}
	}
	if runes < 2 do return "", false
	return strings.to_lower(string(buf[:]), context.temp_allocator), true
}

// tag_query_matches covers the DICOM tag spellings readers actually type:
// a group ("0008"), an element ("0021"), the concatenated form
// ("00080021"), an x-prefixed form ("x00080021"), the comma form
// ("0008,0021"), plus the usual keyword/value substring search.
tag_query_matches :: proc(r: Tag_Row, query: string) -> bool {
	q := strings.to_lower(query, context.temp_allocator)
	if q == "" do return true

	hex_q, hex_ok := tag_hex_query(query)
	if hex_ok {
		// 8 contiguous hex digits: contains() also matches a group
		// ("0008") or element ("0021") anywhere in it.
		tag_hex := strings.to_lower(
			fmt.tprintf("%04X%04X", u16(r.tag >> 16), u16(r.tag & 0xFFFF)),
			context.temp_allocator)
		if strings.contains(tag_hex, hex_q) do return true
	}

	return strings.contains(strings.to_lower(r.keyword, context.temp_allocator), q) ||
		strings.contains(strings.to_lower(r.value, context.temp_allocator), q)
}

// is_double_click is pure so the timing window is unit-tested; update
// feeds it millisecond timestamps from the frame clock.
is_double_click :: proc(last_row, last_ms, row, now_ms: i64) -> bool {
	return last_row == row && row >= 0 && now_ms - last_ms < 500
}

filter_tag_rows :: proc(rows: []Tag_Row, query: string, allocator := context.allocator) -> []int {
	out := make([]int, len(rows), allocator)
	n := 0
	for r, i in rows {
		if tag_query_matches(r, query) {
			out[n] = i
			n += 1
		}
	}
	return out[:n]
}

// ---------------------------------------------------------------------------
// structured decode diagnostics

Diagnostic :: struct {
	path:       string,
	open_err:   d.Parse_Error,
	pixel_err:  d.Pixel_Error,
	decode_ok:  bool,
	has_preamble: bool,
	filesize:   i64,
	open_ms:    f64,
	decode_ms:  f64,
	lut_ms:     f64,
	frag_list:  []d.Fragment, // owned copy of the fragment table
	info:       d.Pixel_Info,
	fragments:  int,
	transfer_syntax: string,
	frame_bytes: int,
	note:       string,
}

// inspect_file_diagnostic opens one file and records everything the
// diagnostic panel shows. It never decodes more than frame 0 and never
// fails: every error is reported in the struct.
inspect_file_diagnostic :: proc(path: string, allocator := context.allocator) -> (diag: Diagnostic) {
	return inspect_diagnostic(path, nil, allocator)
}

// inspect_diagnostic is the same report for a frame whose bytes are in hand.
// `source` nil means "read it from `path`"; otherwise the buffer is parsed and
// `path` is only a label (a remote frame's synthetic key).
inspect_diagnostic :: proc(path: string, source: []u8,
	allocator := context.allocator) -> (diag: Diagnostic) {
	diag.path = path
	if source != nil {
		diag.filesize = i64(len(source))
	} else if stat, serr := os.stat(path, allocator); serr == nil {
		diag.filesize = stat.size
	}

	doc: d.Document
	d.document_init(&doc, allocator)
	defer d.document_destroy(&doc)

	open :: proc(doc: ^d.Document, path: string, source: []u8) -> d.Parse_Error {
		if source != nil do return d.document_parse_buffer(doc, source)
		return d.document_open_file_opts(doc, path, d.TAG_PIXEL_DATA)
	}

	sw := init_stopwatch()
	diag.open_err = open(&doc, path, source)
	diag.open_ms = elapsed_ms(&sw)
	if diag.open_err != .None {
		diag.note = fmt.aprintf("open: %v", diag.open_err, allocator = allocator)
		return
	}
	// doc.ts.uid is a slice borrowed from the parse buffer, and the
	// buffer is released by document_reset below — clone it so the
	// diagnostic outlives the document.
	diag.transfer_syntax = strings.clone(doc.ts.uid, allocator)
	diag.has_preamble = doc.meta.has_preamble

	// The early stop leaves PixelData itself unparsed; reparse fully for
	// the diagnostic picture (these runs are offline, not interactive).
	d.document_reset(&doc)
	if source != nil {
		if err := d.document_parse_buffer(&doc, source); err != .None {
			diag.note = fmt.aprintf("full parse: %v", err, allocator = allocator)
			return
		}
	} else if err := d.document_open_file(&doc, path); err != .None {
		diag.note = fmt.aprintf("full parse: %v", err, allocator = allocator)
		return
	}
	if e, ok := d.document_find(&doc, d.TAG_PIXEL_DATA); ok {
		frags := d.document_fragments(&doc, e)
		diag.fragments = len(frags)
		diag.frag_list = make([]d.Fragment, len(frags), allocator)
		copy(diag.frag_list, frags)
	}

	info, perr := d.pixel_info(&doc)
	diag.info = info
	diag.pixel_err = perr
	if perr != .None {
		diag.note = fmt.aprintf("pixel_info: %v", perr, allocator = allocator)
		return
	}
	diag.frame_bytes = info.frame_bytes

	raw := make([]u8, info.frame_bytes, context.temp_allocator)
	sw2 := init_stopwatch()
	written, derr := d.pixel_decode_frame(&doc, 0, raw)
	diag.decode_ms = elapsed_ms(&sw2)
	if derr != .None || written == 0 {
		diag.pixel_err = derr
		diag.note = fmt.aprintf("decode: %v", derr, allocator = allocator)
		return
	}
	diag.decode_ok = true

	// LUT cost, measured with the same pipeline the viewport runs.
	w := dataset_window(&doc, info)
	if !w.valid_window {
		c, width := lut_auto_window(info, raw, w.slope, w.intercept)
		w.center, w.width, w.valid_window = c, width, true
	}
	lut_sw := init_stopwatch()
	lut := new(Lut64K)
	defer free(lut)
	build_lut(lut, info, w)
	rgba := make([]u8, info.rows * info.cols * 4, context.temp_allocator)
	_ = apply_lut(lut, info, raw, rgba)
	diag.lut_ms = elapsed_ms(&lut_sw)
	return
}

// ---------------------------------------------------------------------------
// panel state + view

// Inspector_Tab picks which substrip of the right panel is shown: the
// four-column DICOM tag table or the structured decode diagnostics.
Inspector_Tab :: enum u8 {
	Tags,
	Diagnostics,
}

Inspector_State :: struct {
	open:    bool,
	active_tab: Inspector_Tab, // g4-a: DICOM Tags | 解码诊断
	query:   string, // owned
	rows:    []Tag_Row, // owned by App_State.inspector_rows
	filtered: []int,
	scroll:   int,
	diag:     Diagnostic,
	has_diag: bool,
	// toast is the "已复制 ..." confirmation from a tag-row double click.
	toast:      string, // owned
	toast_open: bool,   // owned by oui.toast; true while the global toast shows
	tag_last_row: int,  // last clicked row index, for double-click timing
	tag_last_ms:  i64,
	selected_row: int,  // row highlighted after a click / copy
	toast_ms:     i64,  // when the confirmation was set
	// expanded marks sequence rows whose children are shown, indexed by
	// row. Reset whenever the row list is rebuilt for another frame.
	expanded: [dynamic]bool,
}

@(private)
inspector_free_rows :: proc(s: ^App_State) {
	for r in s.inspector.rows {
		if r.keyword != "" do delete(r.keyword)
		if r.value != "" do delete(r.value)
		if r.vr != "" do delete(r.vr)
	}
	if s.inspector.rows != nil do delete(s.inspector.rows)
	if s.inspector.filtered != nil do delete(s.inspector.filtered)
	if s.inspector.has_diag {
		if s.inspector.diag.transfer_syntax != "" do delete(s.inspector.diag.transfer_syntax)
		s.inspector.diag = {}
	}
	s.inspector.rows = nil
	s.inspector.filtered = nil
	s.inspector.has_diag = false
}

// inspector_load_for rebuilds the tag list for `path`. Called when the
// viewport adopts a frame, never per UI frame: the refresh re-opens the
// file, which is far too expensive for the hot path.
inspector_load_for :: proc(s: ^App_State, path: string) {
	inspector_load_for_frame(s, path, nil)
}

// inspector_load_for_frame rebuilds the panel for one displayed frame.
//
// `source` is the encoded DICOM when the frame did not come from disk. A
// remote instance is keyed by the synthetic `remote://…` path, so opening
// `path` fails and the panel used to stay empty while the image rendered
// fine. Passing the bytes keeps local files on the cheap re-open path and
// gives remote frames the same table.
inspector_load_for_frame :: proc(s: ^App_State, path: string, source: []u8) {
	if path == "" && source == nil do return

	doc: d.Document
	d.document_init(&doc)
	defer d.document_destroy(&doc)

	if source != nil {
			if err := d.document_parse_buffer(&doc, source); err != .None do return
	} else {
		if err := d.document_open_file(&doc, path); err != .None do return
	}

	inspector_free_rows(s)
	s.inspector.rows = extract_tag_rows(&doc)
	s.inspector.filtered = filter_tag_rows(s.inspector.rows, s.inspector.query)
	s.inspector.diag = inspect_diagnostic(path, source)
	s.inspector.has_diag = true
}

// Inspector panel width, in unscaled units. The divider drags it within
// [MIN, MAX]; the design default applies until the first drag.
MIN_INSPECTOR_W :: 200
MAX_INSPECTOR_W :: 900
DEFAULT_INSPECTOR_W :: 300

inspector_width_of :: proc(s: App_State) -> f32 {
	return s.inspector_w > 0 ? s.inspector_w : DEFAULT_INSPECTOR_W
}

// inspector_width_for_drag applies a horizontal drag: the divider sits on
// the panel's LEFT edge, so moving the pointer left (dx < 0) widens it.
// Clamped hard at both ends.
inspector_width_for_drag :: proc(start_w: f32, dx: f32) -> f32 {
	return inspector_width_for_drag_scaled(start_w, dx, ui_scale)
}

// inspector_width_for_drag_scaled converts the pointer delta (scaled
// screen px) into the panel's unscaled units before applying it, so the
// divider tracks the cursor 1:1 instead of running ahead by the scale.
inspector_width_for_drag_scaled :: proc(start_w, dx, scale: f32) -> f32 {
	s := scale > 0 ? scale : 1
	return clamp(start_w - dx / s, MIN_INSPECTOR_W, MAX_INSPECTOR_W)
}

// Inspector_Drag is the divider gesture, written by the painter and
// folded into state by update (the painter only ever sees a snapshot).
Inspector_Drag :: struct {
	active:  bool,
	start_w: f32,
	press_x: f32,
	dx:      f32,
}

@(private)
insp_drag: Inspector_Drag

// insp_drag_dirty tells `view` to wake `update` while a drag is in flight.
insp_drag_dirty: bool
// rows and the search box, so their first columns line up.
INSPECTOR_INSET_X :: 4

// Fixed column widths (scaled with the window). A grid, not intrinsic
// widths: long keywords used to shove the value column out of the pane.
// Proportional column weights: the panel is user-resizable, so fixed
// pixel widths pushed VALUE out of a narrow panel. flex() distributes
// the row's width by weight at any panel size.
// Weights tuned against the real table: "0008,0005" needs ~62 px at the
// default 300 px panel, so TAG gets a floor; VR is always two letters.
TAG_COL_W :: 0.30
VR_COL_W :: 0.10
KEYWORD_COL_W :: 0.55
VALUE_COL_W :: 1.0
TAG_CELL_GAP :: 8

Tag_Row_Highlight :: enum u8 { None, Zebra, Hover, Selected }

// tag_row_highlight resolves the priority: selected > hover > zebra.
tag_row_highlight :: proc(i: int, hovered: bool, selected, idx: int) -> Tag_Row_Highlight {
	if selected >= 0 && idx == selected do return .Selected
	if hovered do return .Hover
	if i % 2 == 1 do return .Zebra
	return .None
}

// toast_is_fresh keeps the copy confirmation on screen for 2 seconds.
toast_is_fresh :: proc(now_ms, set_ms: i64) -> bool {
	return now_ms >= set_ms && now_ms - set_ms < 2000
}

// tag_copy_text is what a copied tag row looks like on the clipboard.
tag_copy_text :: proc(r: Tag_Row) -> string {
	return fmt.tprintf("(%04X,%04X)  %s  %s = %s",
		u16(r.tag >> 16), u16(r.tag & 0xFFFF), r.vr, r.keyword, r.value)
}

// inspector_apply_query stores the search text (owned) and rebuilds the
// filtered index over the current rows.
inspector_apply_query :: proc(s: ^App_State, q: string) {
	if s.inspector.query != "" do delete(s.inspector.query)
	s.inspector.query = strings.clone(q)
	if s.inspector.filtered != nil do delete(s.inspector.filtered)
	s.inspector.filtered = filter_tag_rows(s.inspector.rows, s.inspector.query)
}

// queue_inspector_query parks the search text from the input callback
// (which only hands over a frame-arena string) for update to adopt.
@(private)
queued_query: string

queue_inspector_query :: proc(v: string) {
	if queued_query != "" do delete(queued_query)
	queued_query = strings.clone(v)
}

// inspector renders the right-hand pane per design g1-a: a tab strip,
// a decode-diagnostic summary grid, then the four-column tag table.
// of the total, and the millisecond value. Pure, so the split is tested.
Waterfall_Stage :: struct {
	label: string,
	frac:  f32,
	ms:    f64,
}

// Returns a fixed-size array by value: a slice literal would point at the
// callee's stack frame.
waterfall_stages :: proc(d: Diagnostic) -> [3]Waterfall_Stage {
	stages := [3]Waterfall_Stage{
		{label = "打开 / 解析", ms = d.open_ms},
		{label = "解码", ms = d.decode_ms},
		{label = "LUT 映射", ms = d.lut_ms},
	}
	total := d.open_ms + d.decode_ms + d.lut_ms
	if total <= 0 do return stages
	for &s in stages do s.frac = f32(s.ms / total)
	return stages
}

// Frag_Row is one line of the fragment table; `role` also carries the
// "elided" marker row.
Frag_Row :: struct {
	index:  string,
	offset: string,
	length: string,
	role:   string,
}

// group_digits writes 184312 as "184,312" so long byte counts stay
// readable in a narrow column.
group_digits :: proc(v: u32) -> string {
	digits := fmt.tprintf("%d", v)
	n := len(digits)
	if n <= 3 do return digits
	b: [dynamic]u8
	for c, i in digits {
		if i > 0 && (n - i) % 3 == 0 do append(&b, ',')
		append(&b, u8(c))
	}
	return fmt.tprintf("%s", string(b[:]))
}

// fragment_rows formats up to `limit` fragments (0 = all) and appends an
// elision marker when the table was truncated.
fragment_rows :: proc(frags: []d.Fragment, limit: int) -> []Frag_Row {
	rows: [dynamic]Frag_Row
	shown := len(frags)
	if limit > 0 && shown > limit do shown = limit
	for f, i in frags[:shown] {
		role := "码流分片"
		if i == 0 && f.length == 0 do role = "基本偏移表 (空)"
		append(&rows, Frag_Row{
			index  = fmt.tprintf("F%d", i),
			offset = fmt.tprintf("0x%06X", f.offset),
			length = group_digits(f.length),
			role   = role,
		})
	}
	if shown < len(frags) {
		append(&rows, Frag_Row{
			index = "…", offset = "", length = "",
			role = fmt.tprintf("… 省略 %d 个分片", len(frags) - shown),
		})
	}
	return rows[:]
}
