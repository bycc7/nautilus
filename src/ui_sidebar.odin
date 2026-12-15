package nautilus

import "core:fmt"

// Task 9: 左侧紧凑树（设计 g2-a）。Patient → Study → Series → [Frame]
// 展平成一个行列表，交给 `virtual_list` 渲染；帧行只持有索引，标签在
// 行构建器里现拼，所以展开 690 帧不会产生 690 次堆分配。

Sidebar_Row_Kind :: enum u8 {
	Patient,
	Study,
	Series,
	Frame,
}

Sidebar_Row :: struct {
	kind: Sidebar_Row_Kind,
	// label is preformatted for the header rows (patient / study / series),
	// whose count is bounded by the scan. Frame rows leave it "" and format
	// from entries[entry] in the row builder — visible rows only. Strings
	// are owned by the caller's allocator; sidebar_destroy_rows frees them.
	label: string,
	patient: u32,
	study:  u32,
	series: u32,
	entry:  u32,
	// expanded is only meaningful for series rows (drives the chevron).
	expanded: bool,
}

MAX_VIEWPORTS :: 4

View_Layout :: enum u8 {
	Single, // 1x1
	Two, // 1x2
	Quad, // 2x2
}

layout_count :: proc(l: View_Layout) -> int {
	switch l {
	case .Single: return 1
	case .Two: return 2
	case .Quad: return 4
	}
	return 1
}

// Pane width and row heights scale with the window (see ui_scale.odin);
// the empty state, the header and the list all read the same proc so the
// pane cannot drift between them.
sidebar_w :: proc() -> f32 { return scl(196) }

// row_w is the label budget inside one row: the column width minus the
// row padding and the scrollbar gutter.
row_w :: proc() -> f32 { return sidebar_w() - scl(24) }

// Row heights. `virtual_list` measures each row in variable-height mode,
// so a frame row costs a fraction of a series card.
patient_row_h :: proc() -> f32 { return scl(24) }
study_row_h :: proc() -> f32 { return scl(26) }
series_row_h :: proc() -> f32 { return scl(48) }
frame_row_h :: proc() -> f32 { return scl(24) }

// sidebar_build_rows flattens the tree into renderable rows. Every series
// is one card (modality badge, description, geometry, cursor, slice bar);
// its frames are listed only when the series is expanded.
sidebar_build_rows :: proc(tree: ^Study_Tree, expanded: ^map[Series_Key]bool, allocator := context.allocator) -> []Sidebar_Row {
	return sidebar_build_rows_ex(tree, expanded, nil, nil, allocator)
}

// sidebar_build_rows_ex folds the patient and study levels too:
// patient_closed/study_closed mark collapsed nodes (absent = open, nil =
// everything open). Series use `expanded` as before (absent = closed).
sidebar_build_rows_ex :: proc(tree: ^Study_Tree, expanded: ^map[Series_Key]bool, patient_closed: ^map[u32]bool, study_closed: ^map[u32]bool, allocator := context.allocator) -> []Sidebar_Row {
	rows: [dynamic]Sidebar_Row
	for patient, pi in tree.patients {
		name := patient.name
		if name == "" do name = "未知患者"
		p_open := patient_closed == nil || !patient_closed[u32(pi)]
		append(&rows, Sidebar_Row{
			kind = .Patient,
			label = fmt.aprintf("%s", name, allocator = allocator),
			patient = u32(pi),
			expanded = p_open,
		})
		if !p_open do continue
		for si in patient.studies {
			study := &tree.studies[si]
			s_open := study_closed == nil || !study_closed[si]
			append(&rows, Sidebar_Row{
				kind = .Study,
				label = study_row_label(study, allocator),
				patient = u32(pi),
				study = si,
				expanded = s_open,
			})
			if !s_open do continue
			for sci in 0 ..< len(study.series) {
				ser := &study.series[sci]
				key := Series_Key{study = si, series = u32(sci)}
				open := expanded != nil && expanded[key]
				label := ser.description
				if label == "" {
					label = fmt.aprintf("序列 %d", ser.number, allocator = allocator)
				} else {
					label = fmt.aprintf("%s", label, allocator = allocator)
				}
				append(&rows, Sidebar_Row{
					kind = .Series,
					label = label,
					patient = u32(pi),
					study = si,
					series = u32(sci),
					expanded = open,
				})
				if !open do continue
				for fi in ser.frames {
					append(&rows, Sidebar_Row{
						kind = .Frame,
						patient = u32(pi),
						study = si,
						series = u32(sci),
						entry = fi,
					})
				}
			}
		}
	}
	return rows[:]
}

sidebar_destroy_rows :: proc(rows: []Sidebar_Row) {
	for r in rows do if r.label != "" do delete(r.label)
	delete(rows)
}

@(private)
study_row_label :: proc(study: ^Study_Node, allocator := context.allocator) -> string {
	date := study_date_label(study.date)
	mod := modality_label(study.modality)
	switch {
	case date != "" && mod != "??":
		return fmt.aprintf("%s · %s · %d 序列", date, mod, len(study.series), allocator = allocator)
	case date != "":
		return fmt.aprintf("%s · %d 序列", date, len(study.series), allocator = allocator)
	case mod != "??":
		return fmt.aprintf("%s · %d 序列", mod, len(study.series), allocator = allocator)
	}
	return fmt.aprintf("%d 序列", len(study.series), allocator = allocator)
}

modality_label :: proc(m: string) -> string {
	return m == "" ? "??" : m
}

// study_date_label turns the raw DICOM DA value ("20260519") into the
// header's "2026-05-19". Anything that is not eight digits passes through
// untouched rather than guessing.
study_date_label :: proc(raw: string) -> string {
	if len(raw) != 8 do return raw
	for c in raw do if c < '0' || c > '9' do return raw
	return fmt.tprintf("%s-%s-%s", raw[0:4], raw[4:6], raw[6:8])
}

// series_geom_label is the card's geometry line, width first as readers
// expect ("512×512 · 16 位"): DICOM Columns is the width, Rows the height.
series_geom_label :: proc(cols, rows, bits: int) -> string {
	if rows <= 0 || cols <= 0 do return ""
	if bits <= 0 do return fmt.tprintf("%d×%d", cols, rows)
	return fmt.tprintf("%d×%d · %d 位", cols, rows, bits)
}

// series_cursor_text is "36/172" for the frame on screen; empty when the
// series has no frames.
series_cursor_text :: proc(cursor, count: int) -> string {
	if count <= 0 do return ""
	return fmt.tprintf("%d/%d", clamp(cursor + 1, 1, count), count)
}

// clipped_label renders a single-line label in a fixed-width cell.
// `Text_Overflow.Ellipsis` is only consulted when max_width == 0; passing

// middle_ellipsis shortens a long identifier by cutting its middle, so a
// DICOM UID keeps both the (identifying) root and its tail: head +
// "..." + tail, at most `max_chars` runes. Short input passes through.
middle_ellipsis :: proc(s: string, max_chars: int) -> string {
	if max_chars < 5 || len(s) <= max_chars do return s
	tail_len := (max_chars - 3) / 2
	head_len := max_chars - 3 - tail_len
	return fmt.tprintf("%s...%s", s[:head_len], s[len(s) - tail_len:])
}

// series_progress maps the 0-based cursor to [0, 1] for the slice bar:
// frame 0 is 0, the last frame is 1.
series_progress :: proc(cursor, count: int) -> f32 {
	if count <= 1 do return 0
	return clamp(f32(cursor) / f32(count - 1), 0, 1)
}

// sidebar_row_key identifies a row by what it points at, never by its
// index: expanding an earlier series shifts every later row, and widget
// state (hover/press) plus virtual_list's row scope must follow the item.
sidebar_row_key :: proc(r: Sidebar_Row) -> u64 {
	h := u64(r.kind) + 1
	h = (h ~ u64(r.patient + 1)) * 0x100000001B3
	h = (h ~ u64(r.study + 1)) * 0x100000001B3
	h = (h ~ u64(r.series + 1)) * 0x100000001B3
	h = (h ~ u64(r.entry + 1)) * 0x100000001B3
	return h
}

// Row identity for keeping the selection on the same item across a
// rebuild (expanding or collapsing a series reindexes the rows).
@(private)
Row_Ident :: struct {
	kind:    Sidebar_Row_Kind,
	patient: u32,
	study:   u32,
	series:  u32,
	entry:   u32,
}

@(private)
row_ident :: proc(r: Sidebar_Row) -> Row_Ident {
	return Row_Ident{r.kind, r.patient, r.study, r.series, r.entry}
}

@(private)
find_row :: proc(rows: []Sidebar_Row, ident: Row_Ident) -> int {
	for r, i in rows {
		if row_ident(r) == ident do return i
	}
	return -1
}




