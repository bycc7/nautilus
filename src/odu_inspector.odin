package nautilus

// odu inspector pane (P6 follow-up): the right-hand Tag inspector and the
// decode-diagnostics tab, rebuilt on odui boxes. The model layer in
// ui_inspector.odin (row extraction, filtering, diagnostics, width math) is
// unchanged and stays the single source of truth; this file only paints it.
//
// Layout per design g1-a: a two-tab strip, then for Tags a search field and
// the four-column tag table inside a virtual list; for Diagnostics the
// timing waterfall, the Pixel_Info grid and the fragment table.

import "core:fmt"
import "core:strings"
import "core:time"
import d "../vendor/dicom"
import odui_core "odui:core"
import oui "odui:ui"

// INSP_ID_BASE is the inspector's salt range. The old skald view used
// 0x7A00 for rows and 0x7A99 for the search field; both stay clear of the
// toolbar (0x7B00) and the remote dialog (0x7C00).
INSP_ID_BASE :: 0x7A00
INSP_ID_SEARCH :: 0x7A99
// Fixed disclosure gutter inside the TAG column (12 DIP glyph + 2 DIP gap) so
// chevrons hug their tag text and all four columns stay aligned across rows.
TAG_DISCLOSURE_W :: f32(12)
TAG_DISCLOSURE_GAP :: f32(2)
TAG_DISCLOSURE_TOTAL :: TAG_DISCLOSURE_W + TAG_DISCLOSURE_GAP

// Inspector_Snapshot is the frame-arena copy the deferred row builder reads.
// It is the same struct the skald view used, so the tests that build one
// still compile.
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

// odu_inspector_view paints the pane. It is called from the root view's
// body row, after the layout grid, so the panel sits on the right.
odu_inspector_view :: proc(cx: ^oui.Context, s: ^App_State) {
	if !s.inspector.open do return

	width := inspector_width_of(s^)
	panel_bg := cx.theme.colors.surface // Kami warm charcoal panel surface
	if oui.col(cx, {size = {odui_core.size_fixed(width), oui.fill(1)},
	                bg = panel_bg}) {
		odu_inspector_tabs(cx, s)
		switch s.inspector.active_tab {
		case .Tags:        odu_inspector_tags(cx, s)
		case .Diagnostics: odu_inspector_diagnostics(cx, s)
		}
	}
}

// odu_inspector_tabs is the g4-a tab strip (DICOM Tags | 解码诊断), with the
// 2 DIP active underline the skald view drew. Hand-built instead of
// tabs_base: the base draws no label text without a draw callback, and two
// tabs do not need its roving-tabindex machinery.
odu_inspector_tabs :: proc(cx: ^oui.Context, s: ^App_State) {
	labels := [2]string{
		fmt.tprintf("DICOM Tags (%d)", len(s.inspector.filtered)),
		"解码诊断",
	}
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(30)}, gap = 0}) {
		for label, i in labels {
			is_active := int(s.inspector.active_tab) == i
			opts: odui_core.Box_Options
			opts.label = "insp-tab"
			opts.salt = 0x7A10 + uintptr(i)
			opts.layout_axis = .Vertical
			opts.size_spec = {odui_core.size_grow(1, 0), odui_core.size_fixed(30)}
			opts.flags = {.Clickable}
			if is_active {
				opts.flags += {.Draw_Bg}
				opts.style.bg_color = cx.theme.colors.bg
			}
			tab := odui_core.push_box(cx, opts)
			if tab == nil do continue
			col := cx.theme.colors.fg_muted
			if is_active do col = cx.theme.colors.fg
			if oui.row(cx, {size = {oui.fill(1), oui.fill(1)},
			                align = .Center, justify = .Center}) {
				oui.text(cx, label, {role = .Caption, weight = is_active ? 500 : 400, color = col, max_lines = 1})
			}
			// 2 DIP active underline in Kami ink text blue; 1 DIP structural hairline when inactive.
			uline_opts: odui_core.Box_Options
			uline_opts.label = "insp-tab-underline"
			uline_opts.size_spec = {oui.SIZE_FILL, odui_core.size_fixed(is_active ? 2 : 1)}
			uline_opts.flags = {.Draw_Bg}
			uline_opts.style.bg_color = is_active ? kami_ink_text() : cx.theme.colors.border
			odui_core.push_box(cx, uline_opts)
			odui_core.pop_box(cx)
			resp := oui.response_of(cx, tab.id)
			odui_core.pop_box(cx)
			if resp.clicked {
				odu_send(s, Msg{kind = .Set_Inspector_Tab, row = i})
			}
		}
	}
}

// odu_inspector_tags paints the search field, the copy toast, the column
// header and the virtualised row list.
odu_inspector_tags :: proc(cx: ^oui.Context, s: ^App_State) {
	// The row builder runs after this proc returns, so it reads a snapshot.
	// Rows and filtered indices are copied because update may free the old
	// backing arrays in the same frame.
	snap := new(Inspector_Snapshot, context.temp_allocator)
	rows_copy := make([]Tag_Row, len(s.inspector.rows), context.temp_allocator)
	copy(rows_copy, s.inspector.rows)
	filt_copy := make([]int, len(s.inspector.filtered), context.temp_allocator)
	copy(filt_copy, s.inspector.filtered)
	snap^ = Inspector_Snapshot{
		rows     = rows_copy,
		filtered = filt_copy,
		diag     = s.inspector.diag,
		has_diag = s.inspector.has_diag,
		query    = s.inspector.query,
		selected = s.inspector.selected_row,
		visible  = visible_filtered(s.inspector.rows, s.inspector.filtered,
			s.inspector.expanded[:]),
		expanded = s.inspector.expanded[:],
	}

	// Search row: a 28 DIP field that fills the panel, with the clear (×)
	// control floating INSIDE the field's right end. odui's text_input owns
	// its own buffer; the app's query string is the model, so a change parks
	// an Inspector_Query Msg the way the skald on_query callback did. The
	// input's right padding reserves room for the icon so typed text never
	// runs under it.
	width := inspector_width_of(s^)
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(28)}, gap = 0,
	                pad = {4, 0, 4, 0}, align = .Center}) {
		search := odui_core.text_input(cx, s.inspector.query, "insp-search", INSP_ID_SEARCH,
			max(width - 8, 40), "搜索 Tag / 关键字 / 值", false, "", false, 28, false, 22)
		if search.changed {
			queue_inspector_query(search.buffer)
			odu_send(s, Msg{kind = .Inspector_Query})
		}
		if s.inspector.query != "" {
			// Parent_Bottom_Right anchors to the row's bottom-right corner;
			// the row is 28 DIP high, so a 24 DIP box with y inset 2 is
			// vertically centred. x inset 8 clears the row's 4 DIP pad and
			// the field border, so the box sits inside the field; the
			// field's trailing_dip keeps typed text out from under it.
			clr_opts: odui_core.Box_Options
			clr_opts.label = "insp-search-clear"
			clr_opts.salt = INSP_ID_SEARCH + 1
			clr_opts.flags = {.Floating, .Clickable}
			clr_opts.float_anchor = .Parent_Bottom_Right
			clr_opts.float_offset = {8, 2}
			clr_opts.size_spec = {odui_core.size_fixed(24), odui_core.size_fixed(24)}
			clr_opts.align = .Center
			clr_opts.justify = .Center
			clr_opts.cursor = .Pointer
			if clr := odui_core.push_box(cx, clr_opts); clr != nil {
				clr_resp := oui.response_of(cx, clr.id)
				col := cx.theme.colors.fg_muted
				if clr_resp.hovered do col = cx.theme.colors.fg
				oui.icon(cx, .Close, 12, col)
				if clr_resp.clicked {
					queue_inspector_query("")
					odu_send(s, Msg{kind = .Inspector_Query})
				}
				odui_core.pop_box(cx)
			}
		}
	}

	// Header and rows share one spec: flex weights plus floors. The rows sit
	// inside the virtual list, which reserves a scrollbar gutter, so the
	// header carries the same spacer and the columns cannot drift.
	spec, mins := tag_column_spec()
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(22)}, gap = TAG_CELL_GAP,
	                pad = {4, 0, 4, 0}, align = .Center}) {
		insp_col(cx, spec.tag, mins.tag + TAG_DISCLOSURE_TOTAL, "TAG", TAG_DISCLOSURE_TOTAL)
		insp_col(cx, spec.vr, mins.vr, "VR")
		insp_col(cx, spec.keyword, 0, "KEYWORD")
		insp_col(cx, spec.value, 0, "VALUE")
		insp_spacer(cx, TAG_SCROLLBAR_GUTTER)
	}

	if len(snap.visible) == 0 {
		if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, align = .Center, justify = .Center}) {
			oui.label(cx, "无匹配 Tag", .Muted)
		}
		return
	}

	// Virtualised rows: only [first, first+count) are built each frame.
	// `vlist` is @deferred_in_out, so end_vlist runs at block exit; calling
	// it by hand pops one box too many and eats the rows.
	// Right gutter so the overlay scrollbar does not cover the VALUE column
	// (matches the header's insp_spacer(TAG_SCROLLBAR_GUTTER)).
	vopts := oui.VList_Opts{overscan = 8, salt = 0x7A20, pad = {0, 0, TAG_SCROLLBAR_GUTTER, 0}}
	if view, ok := oui.vlist(cx, len(snap.visible), 24, vopts); ok {
		// A shrinking row count can leave `first` past the end for a frame.
		count := min(view.count, max(0, len(snap.visible) - view.first))
		for i in 0 ..< count {
			odu_inspector_row(cx, snap, view.first + i)
		}
	}
}

// odu_inspector_row paints one tag line: highlight, disclosure, four cells.
odu_inspector_row :: proc(cx: ^oui.Context, snap: ^Inspector_Snapshot, i: int) {
	if snap == nil || i >= len(snap.visible) do return
	idx := snap.visible[i].row
	if idx >= len(snap.rows) do return
	r := snap.rows[idx]

	row_opts := odui_core.Box_Options{
		label       = "insp-row",
		salt        = INSP_ID_BASE + uintptr(i),
		flags       = {.Clickable, .Draw_Bg},
		layout_axis = .Horizontal,
		size_spec   = {oui.SIZE_FILL, odui_core.size_fixed(24)},
		padding     = {4, 0, 4, 0},
		gap         = TAG_CELL_GAP,
		align       = .Center,
	}
	row_box := odui_core.push_box(cx, row_opts)
	if row_box == nil do return
	defer odui_core.pop_box(cx)

	resp := oui.response_of(cx, row_box.id)
	hl := tag_row_highlight(i, resp.hovered, snap.selected, idx)
	// Kami table discipline: start without striping; rely on clean spacing and
	// crisp hover/selection fills instead of alternating zebra bands.
	switch hl {
	case .Selected:
		row_box.style.bg_color = cx.theme.colors.primary
	case .Hover:
		row_box.style.bg_color = cx.theme.colors.surface_hover
	case .Zebra:
	case .None:
	}

	// Kami single-accent discipline: no multi-hue VR rainbow. Sequences take
	// the single ink-blue accent; Text/Numeric read in primary warm ivory;
	// Binary recedes to warm stone.
	ink := kami_ink_text()
	vr_color := cx.theme.colors.fg_muted
	switch vr_tone(r.vr_kind) {
	case .Numeric:  vr_color = cx.theme.colors.fg
	case .Text:     vr_color = cx.theme.colors.fg
	case .Binary:   vr_color = cx.theme.colors.fg_muted
	case .Sequence: vr_color = ink
	}

	on_sel := hl == .Selected
	tag_color := ink
	keyword_color := cx.theme.colors.fg
	value_color := cx.theme.colors.fg
	mark_color := ink
	guide_color := cx.theme.colors.border
	if on_sel {
		vr_color       = cx.theme.colors.on_primary
		tag_color      = cx.theme.colors.on_primary
		keyword_color  = cx.theme.colors.on_primary
		value_color    = cx.theme.colors.on_primary
		mark_color     = cx.theme.colors.on_primary
		guide_color    = cx.theme.colors.on_primary
	}

	spec, mins := tag_column_spec()
	tag_label := fmt.tprintf("%04X,%04X", u16(r.tag >> 16), u16(r.tag & 0xFFFF))

	// Cells stretch to their flex slot so the ellipsis has a real width to
	// elide against. max_lines = 1 is the single-line ellipsis mode.
	value_text := display_value(r.value)
	if value_text == "—" && !on_sel do value_color = cx.theme.colors.fg_muted

	mono := oui.ensure_mono_font(cx)
	chevron_clicked := false

	// TAG column carries its own disclosure slot (12 DIP + 2 DIP gap) so the
	// chevron sits right next to the tag text and VR/KEYWORD/VALUE stay aligned
	// with non-sequence rows.
	if tag_cell := odui_core.push_box(cx, {
		label       = "insp-tag-cell",
		layout_axis = .Horizontal,
		size_spec   = {odui_core.size_grow(spec.tag, mins.tag + TAG_DISCLOSURE_TOTAL), oui.SIZE_FILL},
		gap         = TAG_DISCLOSURE_GAP,
		align       = .Center,
	}); tag_cell != nil {
		if r.depth > 0 {
			insp_spacer(cx, f32(12) * f32(r.depth))
		}
		if row_shows_disclosure(r) {
			mark := (idx < len(snap.expanded) && snap.expanded[idx]) ? "▾" : "▸"
			chev_opts := odui_core.Box_Options{
				label       = "insp-chev",
				salt        = INSP_ID_BASE + 0x100000 + uintptr(i),
				flags       = {.Clickable},
				size_spec   = {odui_core.size_fixed(TAG_DISCLOSURE_W), odui_core.size_fixed(24)},
				align       = .Center,
				justify     = .Center,
				cursor      = .Pointer,
			}
			if chev := odui_core.push_box(cx, chev_opts); chev != nil {
				chev_resp := oui.response_of(cx, chev.id)
				oui.text(cx, mark, {role = .Caption, color = mark_color})
				if chev_resp.clicked {
					chevron_clicked = true
					odu_send(g_start_ptr, Msg{kind = .Tag_Toggle_Row, row = idx})
				}
				odui_core.pop_box(cx)
			}
		} else if r.depth > 0 {
			if gbox := odui_core.push_box(cx, {
				label     = "insp-guide",
				size_spec = {odui_core.size_fixed(TAG_DISCLOSURE_W), odui_core.size_fixed(24)},
				align     = .Center,
				justify   = .Center,
			}); gbox != nil {
				oui.text(cx, "└", {role = .Caption, color = guide_color})
				odui_core.pop_box(cx)
			}
		} else {
			insp_spacer(cx, TAG_DISCLOSURE_W)
		}
		if tbox := odui_core.push_box(cx, {
			label       = "insp-tag-text",
			layout_axis = .Horizontal,
			size_spec   = {odui_core.size_grow(1, 0), oui.SIZE_FILL},
			align       = .Center,
		}); tbox != nil {
			oui.text(cx, tag_label, {size = 12.5, color = tag_color, font_family = mono, max_lines = 1})
			odui_core.pop_box(cx)
		}
		odui_core.pop_box(cx)
	}

	insp_text_cell(cx, spec.vr, mins.vr, r.vr, vr_color, mono, 12.5)
	// Keyword used Caption + fg_muted (11 DIP secondary) which read thin at
	// this size; fg at body size is the clear reading.
	insp_text_cell(cx, spec.keyword, 0, r.keyword, keyword_color, "")
	insp_text_cell(cx, spec.value, 0, value_text, value_color, "")

	// Every press reaches update as a Msg; update turns two presses on the
	// same row within 500 ms into a copy.
	if resp.clicked && !chevron_clicked {
		odu_send(g_start_ptr, Msg{kind = .Tag_Row_Click, row = idx})
	}
}

// odu_inspector_diagnostics paints the g4-a decode tab: the timing
// waterfall, the Pixel_Info grid and the fragment table.
odu_inspector_diagnostics :: proc(cx: ^oui.Context, s: ^App_State) {
	if !s.inspector.has_diag {
		if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, align = .Center, justify = .Center}) {
			oui.label(cx, "尚未加载帧", .Muted)
		}
		return
	}
	dg := s.inspector.diag

	mono := oui.ensure_mono_font(cx)
	ink := kami_ink_text()

	if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 8,
	                pad = {10, 10, 10, 10}}) {

	// 1. Timing waterfall: Kami Section 9 single-accent progress bar (vary
	// brightness/weight instead of multi-hue green/yellow bars).
	total := dg.open_ms + dg.decode_ms + dg.lut_ms
	odu_inspector_card_title(cx, "单帧管线耗时", fmt.tprintf("%.1f ms", total))
	stages := waterfall_stages(dg)
	for stage in stages {
		bar := stage.frac > 0.5 ? ink : cx.theme.colors.primary
		if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(18)}, gap = 6,
		                align = .Center}) {
			if oui.col(cx, {size = {odui_core.size_fixed(84), oui.SIZE_FILL}}) {
				oui.text(cx, stage.label, {role = .Caption})
			}
			bar_box := oui.flex(cx, max(stage.frac, 0.01))
			if bar_box != nil {
				bar_box.flags += {.Draw_Bg}
				bar_box.style.bg_color = bar
				bar_box.style.corner_radii = {2, 2, 2, 2}
			}
			if oui.col(cx, {size = {odui_core.size_fixed(68), oui.SIZE_FILL},
			                align = .End}) {
				oui.text(cx, fmt.tprintf("%.2f ms", stage.ms), {role = .Caption, font_family = mono, color = cx.theme.colors.fg})
			}
		}
	}

	// 2. Pixel_Info / encoding grid.
	odui_core.leaf(cx, {size_spec = {odui_core.size_fixed(1), odui_core.size_fixed(6)}})
	info := dg.info
	odu_inspector_card_title(cx, "Pixel_Info & 编码", dg.transfer_syntax)
	odu_inspector_kv_row(cx,
		"尺寸 (C × R × F)", fmt.tprintf("%d × %d × %d", info.cols, info.rows, info.frames),
		"光度解释", fmt.tprintf("%v", info.photometric))
	odu_inspector_kv_row(cx,
		"位深 (分配/存储/高位)",
		fmt.tprintf("%d / %d / %d", info.bits_allocated, info.bits_stored, info.high_bit),
		"像素表示", info.signed ? "有符号" : "无符号")
	odu_inspector_kv_row(cx,
		"帧字节", fmt.tprintf("%s B", group_digits(u32(dg.frame_bytes))),
		"文件大小", fmt.tprintf("%s B", group_digits(u32(dg.filesize))))

	// 3. Fragment table, capped at 8 rows plus an elision marker.
	odui_core.leaf(cx, {size_spec = {odui_core.size_fixed(1), odui_core.size_fixed(6)}})
	odu_inspector_card_title(cx, "封装码流分片", fmt.tprintf("%d 个", dg.fragments))
	frag_rows := fragment_rows(dg.frag_list, 8)
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(18)}, gap = 6,
	                align = .Center}) {
		if oui.col(cx, {size = {odui_core.size_fixed(26), oui.SIZE_FILL}}) {
			oui.text(cx, "#", {role = .Caption})
		}
		if oui.col(cx, {size = {odui_core.size_fixed(68), oui.SIZE_FILL}}) {
			oui.text(cx, "OFFSET", {role = .Caption})
		}
		if oui.col(cx, {size = {odui_core.size_fixed(76), oui.SIZE_FILL}}) {
			oui.text(cx, "LENGTH", {role = .Caption})
		}
		if oui.flex(cx, 1) != nil {
			oui.text(cx, "ROLE", {role = .Caption})
		}
	}
	for fr in frag_rows {
		role_color := cx.theme.colors.fg_muted
		if strings.contains(fr.role, "省略") do role_color = ink
		if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(18)}, gap = 6,
		                align = .Center}) {
			if oui.col(cx, {size = {odui_core.size_fixed(26), oui.SIZE_FILL}}) {
				oui.text(cx, fr.index, {role = .Caption, font_family = mono})
			}
			if oui.col(cx, {size = {odui_core.size_fixed(68), oui.SIZE_FILL}}) {
				oui.text(cx, fr.offset, {role = .Caption, font_family = mono, color = ink})
			}
			if oui.col(cx, {size = {odui_core.size_fixed(76), oui.SIZE_FILL}}) {
				oui.text(cx, fr.length, {role = .Caption, font_family = mono, color = cx.theme.colors.fg})
			}
			if oui.flex(cx, 1) != nil {
				oui.text(cx, fr.role, {role = .Caption, color = role_color, max_lines = 1})
			}
		}
	}
	}
}

// odu_inspector_card_title is the left label / right accent value line that
// opens each diagnostics card.
odu_inspector_card_title :: proc(cx: ^oui.Context, left, right: string) {
	mono := oui.ensure_mono_font(cx)
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(20)}, gap = 6,
	                align = .Center}) {
		oui.text(cx, left, {role = .Caption, weight = 500, color = cx.theme.colors.fg})
		oui.flex(cx, 1)
		oui.text(cx, right, {role = .Caption, font_family = mono, color = kami_ink_text()})
	}
}

// odu_inspector_kv_row is one two-pair row of the Pixel_Info grid.
odu_inspector_kv_row :: proc(cx: ^oui.Context, k1, v1, k2, v2: string) {
	mono := oui.ensure_mono_font(cx)
	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(32)}, gap = 10,
	                align = .Start}) {
		if oui.col(cx, {size = {oui.fill(1), oui.SIZE_FILL}, gap = 2}) {
			oui.text(cx, k1, {role = .Caption, color = cx.theme.colors.fg_muted})
			oui.text(cx, v1, {role = .Caption, font_family = mono, color = cx.theme.colors.fg, max_lines = 1})
		}
		if oui.col(cx, {size = {oui.fill(1), oui.SIZE_FILL}, gap = 2}) {
			oui.text(cx, k2, {role = .Caption, color = cx.theme.colors.fg_muted})
			oui.text(cx, v2, {role = .Caption, font_family = mono, color = cx.theme.colors.fg, max_lines = 1})
		}
	}
}

// ---------------------------------------------------------------- helpers
//
// odui's `flex` returns a bare leaf box with a Grow size and takes no
// minimum, so a column that needs a floor or a label inside it is a plain
// push_box with size_grow(weight, min_dip). These three keep the table and
// the row builder readable.

@(private)
insp_spacer :: proc(cx: ^oui.Context, w: f32) {
	odui_core.push_box(cx, {
		label     = "insp-spacer",
		size_spec = {odui_core.size_fixed(w), oui.SIZE_FILL},
	})
	odui_core.pop_box(cx)
}

@(private)
insp_col :: proc(cx: ^oui.Context, weight, floor: f32, label: string, pad_left: f32 = 0) {
	if b := odui_core.push_box(cx, {
		label       = "insp-head",
		layout_axis = .Horizontal,
		size_spec   = {odui_core.size_grow(weight, floor), oui.SIZE_FILL},
		padding     = {pad_left, 0, 0, 0},
		align       = .Center,
	}); b != nil {
		oui.text(cx, label, {role = .Caption, max_lines = 1})
		odui_core.pop_box(cx)
	}
}

// insp_text_cell is one stretched table cell: the Grow spec gives the text a
// real assigned width, which is what lets max_lines = 1 elide.
@(private)
insp_text_cell :: proc(cx: ^oui.Context, weight, floor: f32, label: string, color: [4]f32, family := "", size: f32 = 0) {
	if b := odui_core.push_box(cx, {
		label       = "insp-cell",
		layout_axis = .Horizontal,
		size_spec   = {odui_core.size_grow(weight, floor), oui.SIZE_FILL},
		align       = .Center,
	}); b != nil {
		oui.text(cx, label, {role = .Body, size = size, color = color, font_family = family, max_lines = 1})
		odui_core.pop_box(cx)
	}
}

// odu_inspector_divider is the draggable splitter on the inspector's LEFT
// edge. Same shape as odu_divider, but the panel hangs off the right edge:
// inspector_width_for_drag already subtracts its delta, so the raw mouse
// dx (negative when moving left) widens the panel — negating it here
// made the divider run opposite the pointer. Width math stays in
// ui_inspector.odin so the tested model is the only place the clamp lives.
@(private)
odu_insp_drag: struct {
	active:  bool,
	start_w: f32,
	from_x:  f32,
}

odu_inspector_divider :: proc(cx: ^oui.Context, s: ^App_State) {
	opts: odui_core.Box_Options
	opts.label = "inspector-divider"
	opts.salt = 0x7A30
	opts.flags = {.Clickable, .Draw_Bg}
	// 9 DIP hit box filled with the panel surface, so the strip reads as
	// part of the inspector panel instead of showing the body background
	// on its left half. The visible 1 DIP line sits at the left edge,
	// against the black pane.
	opts.size_spec = {odui_core.size_fixed(9), oui.SIZE_FILL}
	opts.cursor = .Resize_EW
	opts.style = {bg_color = cx.theme.colors.surface}
	b := odui_core.push_box(cx, opts)
	if b == nil do return
	defer odui_core.pop_box(cx)

	resp := oui.response_of(cx, b.id)
	if oui.col(cx, {size = {odui_core.size_fixed(1), oui.fill(1)},
	                align = .Center, bg = cx.theme.colors.border}) {
	}
	if resp.hovered do odui_core.request_cursor(cx, .Resize_EW)
	// resp.pressed is level-triggered (true every held frame), so latch
	// the origin once; re-latching each frame makes dx always zero.
	if resp.pressed && !odu_insp_drag.active {
		odu_insp_drag.active = true
		odu_insp_drag.start_w = inspector_width_of(s^)
		odu_insp_drag.from_x = cx.input.mouse_pos[0]
	}
	if odu_insp_drag.active && cx.win.pointer_capture == b.id {
		dx := cx.input.mouse_pos[0] - odu_insp_drag.from_x
		ns := s^
		ns.inspector_w = inspector_width_for_drag(odu_insp_drag.start_w, dx)
		s.inspector_w = ns.inspector_w
	}
	if odu_insp_drag.active && !(.Left in cx.input.buttons_down) {
		odu_insp_drag.active = false
	}
}

