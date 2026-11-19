package nautilus

// Task 10 (M3): 右侧 Tag 检查器与结构化解码诊断。
//
// Tag 行提取只读文档的根元素（不展开序列），关键字来自生成的
// `tag_keywords.odin`；搜索覆盖 Tag 号、Keyword 与值文本三路。

import "core:fmt"
import "core:time"
import "core:os"
import "core:strings"
import rl "../vendor/skald"
import sdl3 "vendor:sdl3"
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
MAX_INSPECTOR_W :: 560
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

@(private)
Divider_Payload :: struct {
	input: rl.Input,
	state: App_State,
	theme: ^rl.Theme,
}

// inspector_divider is the grab handle between the viewport and the tag
// panel. Painting is a hairline; the drag is what matters.
inspector_divider :: proc(ctx: ^rl.Ctx(Msg), s: App_State) -> rl.View {
	payload := new(Divider_Payload, context.temp_allocator)
	payload^ = Divider_Payload{input = ctx.input^, state = s, theme = ctx.theme}
	// EW-resize cursor: the handle only ever moves horizontally, and the
	// shape is the standard "this divider is draggable" cue.
	return rl.canvas(ctx, payload, paint_divider,
		width = scl(8), height = 0, min_h = 0, cursor = .EW_Resize)
}

@(private)
paint_divider :: proc(payload: ^Divider_Payload, painter: rl.Canvas_Painter) {
	p := payload
	b := painter.bounds
	th := p.theme
	input := &p.input

	inside := input.mouse_pos.x >= b.x && input.mouse_pos.x < b.x + b.w &&
		input.mouse_pos.y >= b.y && input.mouse_pos.y < b.y + b.h

	if inside && input.mouse_pressed[.Left] {
		insp_drag = Inspector_Drag{
			active  = true,
			start_w = inspector_width_of(p.state),
			press_x = input.mouse_pos.x,
		}
		insp_drag_dirty = true
	}
	if insp_drag.active && input.mouse_buttons[.Left] {
		insp_drag.dx = input.mouse_pos.x - insp_drag.press_x
		insp_drag_dirty = true
	}
	if insp_drag.active && !input.mouse_buttons[.Left] {
		insp_drag.active = false
		insp_drag_dirty = true
	}

	// Hairline, brighter while hovered or dragging.
	hot := inside || insp_drag.active
	col := hot ? th.color.primary : th.color.border
	rl.draw_rect(painter.r, {b.x + b.w * 0.5 - 0.5, b.y, 1, b.h}, col)
}

// INSPECTOR_INSET_X is the shared left inset of the tab strip, the tag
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
KEYWORD_COL_W :: 0.42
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
inspector :: proc(ctx: ^rl.Ctx(Msg), s: App_State) -> rl.View {
	th := ctx.theme
	if !s.inspector.open {
		return rl.col(width = 0)
	}

	snap := new(Inspector_Snapshot, context.temp_allocator)
	// Deep-enough copy: virtual_list builds rows after `view` returns, and
	// update may free the old backing arrays in the same frame.
	rows_copy := make([]Tag_Row, len(s.inspector.rows), context.temp_allocator)
	copy(rows_copy, s.inspector.rows)
	filt_copy := make([]int, len(s.inspector.filtered), context.temp_allocator)
	copy(filt_copy, s.inspector.filtered)
	snap^ = Inspector_Snapshot{
		rows = rows_copy,
		filtered = filt_copy,
		diag = s.inspector.diag,
		has_diag = s.inspector.has_diag,
		query = s.inspector.query,
		selected = s.inspector.selected_row,
		visible = visible_filtered(s.inspector.rows, s.inspector.filtered, s.inspector.expanded[:]),
		expanded = s.inspector.expanded[:],
	}

	tabs := inspector_tabs(ctx, s.inspector.active_tab, len(snap.filtered))

	body := rl.col(width = 0, height = 0, cross_align = .Stretch)
	if s.inspector.active_tab == .Tags {
		on_query :: proc(v: string) -> Msg {
			queue_inspector_query(v)
			return Msg{kind = .Inspector_Query}
		}
		search := rl.row(
			rl.spacer(scl(INSPECTOR_INSET_X)),
			rl.flex(1, rl.text_input(ctx, s.inspector.query, on_query,
				id = rl.Widget_ID(0x7A99),
				placeholder = "搜索 Tag / 关键字 / 值",
				height = scl(26),
				font_size = th.font.size_xs,
				padding = {scl(8), scl(2)},
				bg = th.color.bg,
				fg = th.color.fg,
				border = th.color.border,
				clear_button = true,
			)),
			rl.spacer(scl(INSPECTOR_INSET_X)),
			width = 0,
			height = scl(32),
			cross_align = .Center,
		)

		// Copy confirmation: a tinted chip that fades after 2 s, instead
		// of a green line that reads as another data row.
		toast_view := rl.spacer(scl(0))
		now_ms := time.tick_now()._nsec / 1_000_000
		if s.inspector.toast != "" && toast_is_fresh(now_ms, s.inspector.toast_ms) {
			chip := rl.col(
				rl.text(fmt.tprintf("✓  %s", s.inspector.toast), th.color.success, th.font.size_xs),
				width = 0, height = scl(20), padding = scl(6),
				bg = th.color.surface, radius = th.radius.sm,
			)
			toast_view = rl.row(
				rl.spacer(scl(INSPECTOR_INSET_X)),
				rl.flex(1, chip),
				rl.spacer(scl(INSPECTOR_INSET_X)),
				width = 0, height = scl(26), cross_align = .Center,
			)
		}

		// Header and rows share ONE spec: flex weights + floors. The rows
		// live inside the scroll view, which reserves a scrollbar gutter, so
		// the header carries the same spacer — after it, both distribute the
		// identical width and the columns cannot drift.
		spec, mins := tag_column_spec()
		hcell :: proc(t: ^rl.Theme, label: string) -> rl.View {
			return rl.col(rl.text(label, t.color.fg_muted, t.font.size_xs),
				width = 0, height = 0, cross_align = .Stretch)
		}
		header := rl.row(
			rl.spacer(scl(INSPECTOR_INSET_X)),
			rl.flex(spec.tag, hcell(th, "TAG"), mins.tag),
			rl.flex(spec.vr, hcell(th, "VR"), mins.vr),
			rl.flex(spec.keyword, hcell(th, "KEYWORD")),
			rl.flex(spec.value, hcell(th, "VALUE")),
			rl.spacer(TAG_SCROLLBAR_GUTTER),
			width = 0,
			height = scl(22),
			spacing = scl(TAG_CELL_GAP),
			cross_align = .Center,
		)

		list_view := rl.flex(1, rl.virtual_list(ctx, snap, len(snap.visible),
			scl(24), {300, 0},
			inspector_row_view,
			proc(st: ^Inspector_Snapshot, i: int) -> u64 { return u64(i) },
			overscan = 8,
			track_color = th.color.bg,
			thumb_color = th.color.border,
		))
		if len(snap.visible) == 0 {
			// Centred in the list area (the panel is resizable, so it is
			// centred on the live width, not on a fixed offset).
			list_view = rl.flex(1, rl.col(
				rl.flex(1, rl.spacer(0)),
				rl.row(
					rl.text("无匹配 Tag", th.color.fg_muted, th.font.size_sm),
					width = 0,
					main_align = .Center,
				),
				rl.flex(1, rl.spacer(0)),
				width = 0,
				height = 0,
				cross_align = .Stretch,
			))
		}

		body = rl.col(
			search,
			toast_view,
			header,
			list_view,
			width = 0,
			height = 0,
			cross_align = .Stretch,
		)
	} else {
		// g4-a decode-diagnostics tab: summary grid + timing + fragments.
		body = diagnostic_body(ctx, snap)
	}

	return rl.col(
		tabs,
		rl.flex(1, body),
		width = scl(inspector_width_of(s)),
		height = 0,
		// Own surface tint: the panel should read as chrome, not as
		// another piece of the black viewport.
		bg = rl.rgb(0x0E121A),
		cross_align = .Stretch,
	)
}

// inspector_tabs is the g4-a tab strip (DICOM Tags | 解码诊断). Each tab
// is clickable and emits Set_Inspector_Tab; the active tab is in fight
// primary text.
inspector_tabs :: proc(ctx: ^rl.Ctx(Msg), active: Inspector_Tab, row_count: int) -> rl.View {
	tab := proc(ctx: ^rl.Ctx(Msg), label: string, idx: int, is_active: bool) -> rl.View {
		th := ctx.theme
		c := is_active ? th.color.fg : th.color.fg_muted
		cell := rl.col(
			rl.flex(1, rl.row(
				rl.text(label, c, th.font.size_xs),
				width = 0, main_align = .Center, cross_align = .Center,
			)),
			// 2 px active underline, as in g4-a.
			rl.col(width = 0, height = scl(2), bg = is_active ? th.color.primary : rl.Color{}),
			width = 0,
			height = scl(30),
			bg = is_active ? th.color.surface : rl.Color{},
			cross_align = .Stretch,
		)
		return rl.clickable(ctx, cell, Msg{kind = .Set_Inspector_Tab, row = idx})
	}
	return rl.row(
		rl.flex(1, tab(ctx, fmt.tprintf("DICOM Tags (%d)", row_count),
			int(Inspector_Tab.Tags), active == .Tags)),
		rl.flex(1, tab(ctx, "解码诊断", int(Inspector_Tab.Diagnostics), active == .Diagnostics)),
		width = 0,
		height = scl(30),
		cross_align = .Stretch,
	)
}

// Waterfall_Stage is one row of the timing waterfall: a label, its share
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

// diagnostic_body renders the g4-a 解码诊断 tab: the summary grid, then
// the timing waterfall and encoding / fragment breakdown.
diagnostic_body :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot) -> rl.View {
	th := ctx.theme
	if !st.has_diag {
		return rl.col(
			rl.flex(1, rl.spacer(0)),
			rl.row(rl.text("尚未加载帧", th.color.fg_muted, th.font.size_sm),
				width = 0, main_align = .Center),
			rl.flex(1, rl.spacer(0)),
			width = 0, height = 0, cross_align = .Stretch,
		)
	}
	d := st.diag

	card :: proc(ctx: ^rl.Ctx(Msg), children: ..rl.View) -> rl.View {
		th2 := ctx.theme
		return rl.col(..children,
			width = 0,
			padding = scl(8),
			spacing = scl(6),
			bg = th2.color.bg,
			radius = th2.radius.sm,
			cross_align = .Stretch,
		)
	}
	card_title :: proc(ctx: ^rl.Ctx(Msg), left, right: string) -> rl.View {
		th2 := ctx.theme
		return rl.row(
			rl.text(left, th2.color.fg_muted, th2.font.size_xs),
			rl.flex(1, rl.spacer(0)),
			rl.text(right, th2.color.primary, th2.font.size_xs),
			width = 0, cross_align = .Center,
		)
	}

	// 1. Timing waterfall: one bar per stage, width proportional to its
	// share of the frame total.
	stages := waterfall_stages(d)
	wf: [dynamic]rl.View
	append(&wf, card_title(ctx, "单帧管线耗时",
		fmt.tprintf("%.1f ms", d.open_ms + d.decode_ms + d.lut_ms)))
	for stage in stages {
		bar_col := th.color.success
		if stage.frac > 0.5 do bar_col = th.color.warning
		append(&wf, rl.row(
			rl.col(rl.text(stage.label, th.color.fg_muted, th.font.size_xs),
				width = scl(84), cross_align = .Stretch),
			rl.flex(max(stage.frac, 0.01),
				rl.col(width = 0, height = scl(6), bg = bar_col, radius = scl(3))),
			rl.col(rl.text(fmt.tprintf("%.2f ms", stage.ms), th.color.fg, th.font.size_xs),
				width = scl(68), cross_align = .End),
			width = 0, height = scl(16), spacing = scl(6), cross_align = .Center,
		))
	}

	// 2. Pixel_Info / encoding grid.
	kv :: proc(ctx: ^rl.Ctx(Msg), k, v: string) -> rl.View {
		th2 := ctx.theme
		return rl.col(
			rl.text(k, th2.color.fg_muted, th2.font.size_xs),
			rl.text(v, th2.color.fg, th2.font.size_xs, 0, 0, .Ellipsis),
			width = 0, spacing = 1,
		)
	}
	info := d.info
	card_info := card(ctx,
		card_title(ctx, "Pixel_Info & 编码", d.transfer_syntax),
		rl.row(
			kv(ctx, "尺寸 (C × R × F)",
				fmt.tprintf("%d × %d × %d", info.cols, info.rows, info.frames)),
			kv(ctx, "光度解释", fmt.tprintf("%v", info.photometric)),
			width = 0, spacing = scl(10), cross_align = .Start,
		),
		rl.row(
			kv(ctx, "位深 (分配/存储/高位)",
				fmt.tprintf("%d / %d / %d", info.bits_allocated, info.bits_stored, info.high_bit)),
			kv(ctx, "像素表示", info.signed ? "有符号" : "无符号"),
			width = 0, spacing = scl(10), cross_align = .Start,
		),
		rl.row(
			kv(ctx, "帧字节", fmt.tprintf("%s B", group_digits(u32(d.frame_bytes)))),
			kv(ctx, "文件大小", fmt.tprintf("%s B", group_digits(u32(d.filesize)))),
			width = 0, spacing = scl(10), cross_align = .Start,
		),
	)

	// 3. Fragment table (capped at 8 rows plus an elision marker).
	frag_rows := fragment_rows(d.frag_list, 8)
	frags: [dynamic]rl.View
	append(&frags, card_title(ctx, "封装码流分片", fmt.tprintf("%d 个", d.fragments)))
	append(&frags, rl.row(
		rl.col(rl.text("#", th.color.fg_muted, th.font.size_xs), width = scl(26)),
		rl.col(rl.text("OFFSET", th.color.fg_muted, th.font.size_xs), width = scl(68)),
		rl.col(rl.text("LENGTH", th.color.fg_muted, th.font.size_xs), width = scl(76)),
		rl.flex(1, rl.text("ROLE", th.color.fg_muted, th.font.size_xs)),
		width = 0, height = scl(16), spacing = scl(6), cross_align = .Center,
	))
	for fr in frag_rows {
		role_col := th.color.fg_muted
		if strings.contains(fr.role, "省略") do role_col = th.color.warning
		append(&frags, rl.row(
			rl.col(rl.text(fr.index, th.color.fg_muted, th.font.size_xs), width = scl(26)),
			rl.col(rl.text(fr.offset, th.color.primary, th.font.size_xs), width = scl(68)),
			rl.col(rl.text(fr.length, th.color.fg, th.font.size_xs), width = scl(76)),
			rl.flex(1, rl.text(fr.role, role_col, th.font.size_xs, 0, 0, .Ellipsis)),
			width = 0, height = scl(16), spacing = scl(6), cross_align = .Center,
		))
	}

	return rl.col(
		rl.spacer(scl(4)),
		card(ctx, ..wf[:]),
		card_info,
		card(ctx, ..frags[:]),
		rl.flex(1, rl.spacer(0)),
		width = 0,
		height = 0,
		padding = scl(6),
		spacing = scl(6),
		cross_align = .Stretch,
	)
}

Inspector_Snapshot :: struct {
	rows:     []Tag_Row,
	filtered: []int,
	diag:     Diagnostic,
	has_diag: bool,
	query:    string,
	selected: int,
	// visible is the flattened list the virtual list renders: filtered rows
	// with the children of expanded sequences inlined.
	visible: []Tag_Vis_Row,
	// expanded mirrors Inspector_State.expanded so the painter can pick the
	// chevron direction.
	expanded: []bool,
}

@(private)
inspector_row_view :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot, i: int) -> rl.View {
	th := ctx.theme
	if st == nil || i >= len(st.visible) do return rl.spacer(22)
	idx := st.visible[i].row
	if idx >= len(st.rows) do return rl.spacer(22)
	r := st.rows[idx]

	row_id := rl.Widget_ID(0x7A00 + u64(i))
	hl := tag_row_highlight(i, rl.widget_hovered(ctx, row_id), st.selected, idx)
	bg := rl.Color{}
	switch hl {
	case .Selected:
		bg = th.color.selection
		bg.a *= 0.8
	case .Hover:
		bg = th.color.elevated
	case .Zebra:
		bg = th.color.surface
		bg.a *= 0.35
	case .None:
	}

	// Fixed-width cells with ellipsis: keyword and value can no longer
	// push each other out of the pane or collide with the scrollbar.
	// A cell must hand its assigned width DOWN to the text: `Ellipsis` is
	// resolved against the width the text is laid out at, and a .Start /
	// .Center parent gives the child its intrinsic width instead — which is
	// why long values spilled into the neighbouring column.
	// max_width is a WRAP width, not a clip width: passing the column width
	// there made long strings wrap one glyph per line. Elision is resolved
	// against the width the parent ASSIGNS, so the column must be .Stretch
	// and max_width must stay 0.
	cell :: proc(t: ^rl.Theme, label: string, color: rl.Color, w: f32) -> rl.View {
		// `w` is unused now: the enclosing flex slot sets the width. The
		// col is .Stretch so the text is laid out at that width and the
		// ellipsis has something to bite on.
		_ = w
		return rl.col(
			rl.text(label, color, t.font.size_xs, 0, 0, .Ellipsis),
			width = 0, height = 0, cross_align = .Stretch,
		)
	}
	// Same spec as the header. Flex assigns each cell its slot width, so
	// the ellipsis finally has a real width to elide against — a declared
	// col width never constrained the text, which is why keywords ran over
	// the value column.
	spec, mins := tag_column_spec()
	indent := scl(14) * f32(r.depth)

	// The VR column carries meaning through colour: numeric, text, binary,
	// sequence. Reading the letters is then optional.
	vr_color := th.color.fg_muted
	switch vr_tone(r.vr_kind) {
	case .Numeric:  vr_color = th.color.warning
	case .Text:     vr_color = th.color.fg
	case .Binary:   vr_color = th.color.border
	case .Sequence: vr_color = th.color.primary
	}

	// A sequence row gets a chevron; children get a guide line so the tree
	// shape is legible without relying on indentation alone.
	lead := rl.spacer(scl(0))
	if row_shows_disclosure(r) {
		mark := (idx < len(st.expanded) && st.expanded[idx]) ? "▾" : "▸"
		lead = rl.text(mark, th.color.primary, th.font.size_xs)
	} else if r.depth > 0 {
		lead = rl.text("└", th.color.border, th.font.size_xs)
	}

	// Empty cells show a dim dash rather than nothing.
	value_text := display_value(r.value)
	value_color := th.color.fg
	if value_text == "—" do value_color = th.color.border

	row := rl.row(
		rl.spacer(scl(INSPECTOR_INSET_X)),
		rl.flex(spec.tag, rl.col(
			rl.row(rl.spacer(indent), lead, rl.spacer(scl(4)),
				cell(th, fmt.tprintf("%04X,%04X", u16(r.tag >> 16),
					u16(r.tag & 0xFFFF)), th.color.primary, 0),
				width = 0, height = 0, cross_align = .Center),
			width = 0, height = 0, cross_align = .Stretch), mins.tag),
		rl.flex(spec.vr, rl.col(cell(th, r.vr, vr_color, 0),
			width = 0, height = 0, cross_align = .Stretch), mins.vr),
		rl.flex(spec.keyword, rl.col(cell(th, r.keyword, th.color.fg_muted, 0),
			width = 0, height = 0, cross_align = .Stretch)),
		rl.flex(spec.value, rl.col(cell(th, value_text, value_color, 0),
			width = 0, height = 0, cross_align = .Stretch)),
		width = 0,
		height = scl(24),
		spacing = scl(TAG_CELL_GAP),
		bg = bg,
		cross_align = .Center,
	)

	// Every press reaches update as a Msg (deferred row builders cannot
	// reliably read the input's click-count snapshot); update turns two
	// presses on the same row within 500 ms into a copy.
	return rl.clickable(ctx, row, Msg{kind = .Tag_Row_Click, row = idx},
		id = row_id, focusable = false)
}

@(private)
diagnostic_summary :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot) -> rl.View {
	th := ctx.theme
	if !st.has_diag {
		return rl.col(width = 0, height = 0)
	}
	d := st.diag
	cell :: proc(ctx: ^rl.Ctx(Msg), label, value: string, accent: bool) -> rl.View {
		th2 := ctx.theme
		return rl.col(
			rl.text(label, th2.color.fg_muted, th2.font.size_xs),
			rl.text(value, accent ? th2.color.success : th2.color.fg, th2.font.size_xs),
			width = 0,
			spacing = 1,
		)
	}
	status := d.decode_ok ? "已解码" : "失败"
	return rl.col(
		rl.row(
			cell(ctx, "状态", status, d.decode_ok),
			cell(ctx, "打开", fmt.tprintf("%.1f ms", d.open_ms), false),
			width = 0, spacing = th.spacing.md,
		),
		rl.row(
			cell(ctx, "解码", fmt.tprintf("%.1f ms", d.decode_ms), false),
			cell(ctx, "帧字节", fmt.tprintf("%d B", d.frame_bytes), false),
			width = 0, spacing = th.spacing.md,
		),
		rl.row(
			cell(ctx, "分片", fmt.tprintf("%d", d.fragments), false),
			cell(ctx, "头", d.has_preamble ? "有 Preamble" : "无 Preamble", false),
			width = 0, spacing = th.spacing.md,
		),
		width = 0,
		padding = th.spacing.sm,
		spacing = th.spacing.xs,
		bg = th.color.surface,
		radius = th.radius.sm,
	)
}
