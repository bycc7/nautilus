package nautilus

// Task 10 (M3): 右侧 Tag 检查器与结构化解码诊断。
//
// Tag 行提取只读文档的根元素（不展开序列），关键字来自生成的
// `tag_keywords.odin`；搜索覆盖 Tag 号、Keyword 与值文本三路。

import "core:fmt"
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
	rows := make([]Tag_Row, len(elems), allocator)
	n := 0
	defer if n != len(rows) {
		// Unreachable in practice; keeps the slice fully described.
	}

	for e in elems {
		kw := tag_keyword(e.tag)
		value := ""
		if .Sequence in e.flags {
			value = fmt.tprintf("<sequence>")
		} else if .Encapsulated in e.flags {
			value = fmt.tprintf("<%d bytes, encapsulated>", e.length)
		} else {
			raw := d.document_value(doc, e)
			// Charset-aware: GB18030 names must arrive as UTF-8, and the
			// truncation below must not split a rune (both produced
			// mojibake in the tag table).
			text := text_utf8(doc, e)
			if text != "" {
				value = text
				if len(value) > MAX_TAG_VALUE_CHARS {
					cut := MAX_TAG_VALUE_CHARS
					for cut > 0 && (value[cut] & 0xC0) == 0x80 do cut -= 1
					value = fmt.tprintf("%s…", value[:cut])
				}
			} else {
				value = fmt.tprintf("<%d bytes>", len(raw))
			}
		}
		// The document is destroyed when this proc returns, so every string
		// that points into its mmap must be cloned.
		rows[n] = Tag_Row{
			tag = d.tag_to_u32(e.tag),
			keyword = strings.clone(kw, allocator),
			vr = fmt.aprintf("%v", e.vr, allocator = allocator),
			length = e.length,
			value = strings.clone(value, allocator),
		}
		n += 1
	}
	return rows[:n]
}

// filter_tag_rows returns the indices whose tag hex, keyword, or value
// contains `query` (case-insensitive). An empty query matches all.
filter_tag_rows :: proc(rows: []Tag_Row, query: string, allocator := context.allocator) -> []int {
	out := make([]int, len(rows), allocator)
	n := 0
	q := strings.to_lower(query, context.temp_allocator)
	if q == "" {
		for i in 0 ..< len(rows) {
			out[n] = i
			n += 1
		}
		return out[:n]
	}
	for r, i in rows {
		tag_hex := fmt.tprintf("%04X,%04X", u16(r.tag >> 16), u16(r.tag & 0xFFFF))
		if strings.contains(strings.to_lower(tag_hex, context.temp_allocator), q) ||
		   strings.contains(strings.to_lower(r.keyword, context.temp_allocator), q) ||
		   strings.contains(strings.to_lower(r.value, context.temp_allocator), q) {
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
	diag.path = path
	if stat, serr := os.stat(path, allocator); serr == nil {
		diag.filesize = stat.size
	}

	doc: d.Document
	d.document_init(&doc, allocator)
	defer d.document_destroy(&doc)

	sw := init_stopwatch()
	diag.open_err = d.document_open_file_opts(&doc, path, d.TAG_PIXEL_DATA)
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
	if err := d.document_open_file(&doc, path); err != .None {
		diag.note = fmt.aprintf("full parse: %v", err, allocator = allocator)
		return
	}
	if e, ok := d.document_find(&doc, d.TAG_PIXEL_DATA); ok {
		diag.fragments = len(d.document_fragments(&doc, e))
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
	if path == "" do return
	doc: d.Document
	d.document_init(&doc)
	defer d.document_destroy(&doc)
	if err := d.document_open_file(&doc, path); err != .None do return

	inspector_free_rows(s)
	s.inspector.rows = extract_tag_rows(&doc)
	s.inspector.filtered = filter_tag_rows(s.inspector.rows, s.inspector.query)
	s.inspector.diag = inspect_file_diagnostic(path)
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
	return clamp(start_w - dx, MIN_INSPECTOR_W, MAX_INSPECTOR_W)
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
INSPECTOR_INSET_X :: 10

// tag_copy_text is what a copied tag row looks like on the clipboard.
tag_copy_text :: proc(r: Tag_Row) -> string {
	return fmt.tprintf("(%04X,%04X)  %s  %s = %s",
		u16(r.tag >> 16), u16(r.tag & 0xFFFF), r.vr, r.keyword, r.value)
}

// copy_tag_row puts one row on the system clipboard. Called from the row
// builder, which cannot reach state, so the toast text is parked for
// update to pick up.
copy_tag_row :: proc(r: Tag_Row) {
	text := tag_copy_text(r)
	c := strings.clone_to_cstring(text, context.temp_allocator)
	_ = sdl3.SetClipboardText(c)
	if pending_toast != "" do delete(pending_toast)
	pending_toast = strings.clone(fmt.tprintf("已复制 %s", r.keyword))
}

@(private)
pending_toast: string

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
	}

	tabs := inspector_tabs(ctx, s.inspector.active_tab)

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
				height = scl(24),
				font_size = th.font.size_xs,
				padding = {scl(6), scl(2)},
				bg = th.color.surface,
				fg = th.color.fg,
				border = th.color.border,
				clear_button = true,
			)),
			width = 0,
			height = scl(30),
			cross_align = .Center,
			spacing = scl(6),
		)
		body = rl.col(
			search,
			rl.flex(1, rl.virtual_list(ctx, snap, len(snap.filtered), scl(24), {300, 0},
				inspector_row_view,
				proc(st: ^Inspector_Snapshot, i: int) -> u64 { return u64(i) },
				overscan = 8,
			)),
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
		cross_align = .Stretch,
	)
}

// inspector_tabs is the g4-a tab strip (DICOM Tags | 解码诊断). Each tab
// is clickable and emits Set_Inspector_Tab; the active tab is in fight
// primary text.
inspector_tabs :: proc(ctx: ^rl.Ctx(Msg), active: Inspector_Tab) -> rl.View {
	th := ctx.theme
	tab := proc(ctx: ^rl.Ctx(Msg), label: string, idx: int, active: bool) -> rl.View {
		t := ctx.theme
		c := active ? t.color.primary : t.color.fg
		// Active tab is a filled pill — no stacked child rects, which
		// clipped the CJK glyphs. The fill and label share one cell so
		// the Chinese renders at natural baseline.
		cell := rl.col(
			rl.text(label, c, t.font.size_xs),
			width = 0,
			height = 24,
			padding = 8,
			bg = active ? t.color.surface : t.color.bg,
			cross_align = .Center,
		)
		return rl.clickable(ctx, cell, Msg{kind = .Set_Inspector_Tab, row = idx})
	}
	return rl.row(
		// Same inset as the tag rows, so "DICOM Tags" sits over the
		// tag-id column instead of drifting right of it.
		rl.spacer(scl(INSPECTOR_INSET_X)),
		tab(ctx, "DICOM Tags", int(Inspector_Tab.Tags), active == .Tags),
		tab(ctx, "解码诊断", int(Inspector_Tab.Diagnostics), active == .Diagnostics),
		rl.flex(1, rl.spacer(0)),
		width = 0,
		height = scl(28),
		spacing = th.spacing.sm,
		cross_align = .Center,
	)
}

// diagnostic_body renders the g4-a 解码诊断 tab: the summary grid, then
// the timing waterfall and encoding / fragment breakdown.
diagnostic_body :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot) -> rl.View {
	th := ctx.theme
	grid := diagnostic_summary(ctx, st)
	meta := diagnostic_meta(ctx, st)
	return rl.col(
		grid,
		meta,
		rl.flex(1, rl.spacer(0)),
		width = 0,
		height = 0,
		cross_align = .Stretch,
	)
}

// diagnostic_meta is a placeholder for the deeper diagnostic breakdown
// (timing waterfall + fragment table, emitted fully once odin-dcm reports
// the per-stage numbers). Kept simple for now to keep the tab switchable.
diagnostic_meta :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot) -> rl.View {
	th := ctx.theme
	if !st.has_diag {
		return rl.col(width = 0, height = 0)
	}
	row := rl.row(
		rl.text("TS:", th.color.fg_muted, th.font.size_xs),
		rl.text(st.diag.transfer_syntax, th.color.fg, th.font.size_xs),
		rl.text("   frags:", th.color.fg_muted, th.font.size_xs),
		rl.text(fmt.tprintf("%d", st.diag.fragments), th.color.fg, th.font.size_xs),
		width = 0,
		cross_align = .Center,
	)
	return rl.col(row, width = 0, padding = th.spacing.sm, cross_align = .Stretch)
}

Inspector_Snapshot :: struct {
	rows:     []Tag_Row,
	filtered: []int,
	diag:     Diagnostic,
	has_diag: bool,
	query:    string,
}

@(private)
inspector_row_view :: proc(ctx: ^rl.Ctx(Msg), st: ^Inspector_Snapshot, i: int) -> rl.View {
	th := ctx.theme
	if st == nil || i >= len(st.filtered) do return rl.spacer(22)
	idx := st.filtered[i]
	if idx >= len(st.rows) do return rl.spacer(22)
	r := st.rows[idx]

	row_id := rl.Widget_ID(0x7A00 + u64(i))
	row := rl.row(
		rl.spacer(scl(INSPECTOR_INSET_X)),
		rl.text(fmt.tprintf("%04X,%04X", u16(r.tag >> 16), u16(r.tag & 0xFFFF)),
			th.color.primary, th.font.size_xs),
		rl.text(r.vr, th.color.warning, th.font.size_xs),
		rl.text(r.keyword, th.color.fg_muted, th.font.size_xs),
		rl.flex(1, rl.text(r.value, th.color.fg, th.font.size_xs)),
		width = 0,
		height = scl(24),
		spacing = scl(14),
		cross_align = .Center,
	)

	// Double-click copies the row as text. The clickable registers the
	// hover rect single clicks need but does nothing itself (Noop only
	// wakes update, which is where the parked toast is shown).
	if rl.widget_hovered(ctx, row_id) && ctx.input.mouse_pressed[.Left] &&
	   ctx.input.mouse_click_count[.Left] >= 2 {
		copy_tag_row(r)
	}
	return rl.clickable(ctx, row, Msg{kind = .Noop}, id = row_id, focusable = false)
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
