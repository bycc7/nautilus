package odui_core

// §18 (M13.8): the outline table — a table whose first column is a tree.
//
// Like `table`, the caller owns everything that has meaning: the **flattened,
// visible** row list (only expanded nodes appear), each row's depth and
// disclosure state. The widget draws indentation and the chevron, virtualizes
// with `push_vlist`, and reports which row was picked and which disclosure was
// pressed; expanding or collapsing is the caller's edit to its own tree.
//
// Row ids are (salt, row index) like the table, so a filtered or re-sorted
// outline must change `salt` to keep ids from colliding.

Outline_State :: struct {
	selected: int, // -1 = none
	// Nautilus patch: programmatic selections (e.g. clicking a viewport pane
	// selects its series) can land outside the virtualised window. Track the
	// last selection revealed and the previous frame's list view so
	// vlist_scroll_to_row can move the list to it (the view is needed before
	// push_vlist to reveal it in the same frame).
	revealed:  int,
	prev_view: VList_View,
}

// Outline_Row is one visible row of the tree.
Outline_Row :: struct {
	label:        string,
	depth:        u8, // 0 = root; indents by Outline_Options.indent_dip each level
	has_children: bool,
	expanded:     bool, // draws the open/closed chevron; the caller flips it
}

// Outline_Sort is how the outline's rows are sorted: by the column whose
// index is Column, ascending unless Descending. The caller owns it and
// re-generates `rows` in that order; outline_table only reports the header
// clicks (mygo's ListState.Sort on an OutlineTable).
Outline_Sort :: struct {
	column:     int,  // -1 = the caller's own order
	descending: bool,
}

// Outline_Options configures outline_table.
Outline_Options :: struct {
	width_dip:  f32, // 0 = the outline's previous-frame width, then the window estimate
	row_height: f32, // 0 = TABLE_ROW_H_DIP
	indent_dip: f32, // 0 = 16
	salt:       uintptr,
	striped:    bool,
	header:     bool, // column titles above the rows
	size_spec:  [2]Size_Spec, // zero = {grow, grow}
	sort:       ^Outline_Sort, // non-nil makes column 0's header sort on click
}

// Outline_Result reports one frame of outline_table.
Outline_Result :: struct {
	clicked_row:      int, // -1
	double_clicked_row: int, // -1
	toggled_row:      int, // -1: that row's disclosure chevron was pressed
	selected:         int,
	open_row:       int,  // -1: Right on the focused row opens it
	close_row:      int,  // -1: Left on the focused row closes it
	move_row:       int,  // -1: Right/Left entered a child or left to a parent
	all_inside:     bool, // the open/close key carried Alt: every row inside
}

// outline_table draws a virtualized tree table. `rows` is the visible slice of
// the caller's tree (flattened); `cell` may draw columns 1..n (column 0 is the
// tree: indent, chevron, label), and may be nil.
outline_table :: proc(
	cx: ^Context,
	rows: []Outline_Row,
	columns: []Table_Column,
	cell: Table_Cell_Proc,
	data: rawptr,
	st: ^Outline_State,
	opts: Outline_Options = {},
	loc := #caller_location,
) -> (res: Outline_Result) {
	the := cx.theme
	res.clicked_row = -1
	res.double_clicked_row = -1
	res.toggled_row = -1
	res.selected = -1
	res.open_row = -1
	res.close_row = -1
	res.move_row = -1
	if st == nil || len(columns) == 0 || len(columns) > TABLE_MAX_COLUMNS {
		return
	}
	row_h := opts.row_height > 0 ? opts.row_height : TABLE_ROW_H_DIP
	indent := opts.indent_dip > 0 ? opts.indent_dip : 16
	spec := opts.size_spec
	if spec[0].kind == .Fixed && spec[0].value == 0 && spec[1].kind == .Fixed && spec[1].value == 0 {
		spec = {SIZE_GROW, SIZE_GROW}
	}
	outline := push_box(cx, {
		label       = "outline",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = spec,
		flags       = {.Draw_Bg, .Clip},
		style       = {bg_color = the.colors.bg},
	}, loc)
	if outline == nil {
		return
	}
	a11y_annotate(cx, .List, "outline", "")
	total_dip := opts.width_dip
	if total_dip <= 0 {
		prev := box_prev_rect(cx, outline.id)
		if prev[2] > prev[0] {
			total_dip = (prev[2] - prev[0]) / max(cx.dpi_scale, 0.01)
		} else {
			total_dip = f32(cx.win.physical_size[0]) / max(cx.dpi_scale, 0.01) - 2 * the.metrics.space_md
		}
	}
	// Nautilus patch: reserve a right gutter for the overlay scrollbar so it
	// stops covering row content (labels and the hover/selection fill). The
	// column widths subtract the same gutter so the tree cell matches the
	// padded content width instead of overflowing under the bar.
	// Track occupies [right - INSET - W, right - INSET]: W + INSET is the
	// exact reserve (the earlier 2*INSET added 2 DIP of dead space).
	scroll_gutter := SCROLLBAR_W + SCROLLBAR_INSET
	content_dip := max(total_dip - scroll_gutter, 0)
	widths: [TABLE_MAX_COLUMNS]f32
	n := table_column_widths(columns[:min(len(columns), TABLE_MAX_COLUMNS)], content_dip, widths[:])

	if opts.header {
		head := push_box(cx, {
			label       = "outline-head",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(TABLE_HEADER_H_DIP)},
			flags       = {.Draw_Bg},
			style       = {bg_color = the.colors.bg},
		}, loc)
		_ = head
		head_x: f32 = 0
		for c in 0 ..< n {
			clickable := opts.sort != nil && c == 0
			hc := push_box(cx, {
				label     = "outline-th",
				salt      = uintptr(c),
				layout_axis = .Horizontal,
				size_spec = {size_fixed(widths[c]), SIZE_GROW},
				padding   = {10, 6, 10, 6},
				gap       = 4,
				align     = .Center,
				flags     = clickable ? {.Clickable} : {},
			}, loc)
			// A sortable header hovers like mygo's, which paints SurfaceHover on
			// the pointer.
			if hc != nil && clickable && hc.state != nil {
				hover := clamp(hc.state.hot_t, 0, 1)
				if hover > 0 {
					hc.style.bg_color = color_mix(the.colors.bg, the.colors.elevated, hover)
					hc.flags += {.Draw_Bg}
				}
			}
			sorted_here := opts.sort != nil && c == 0 && opts.sort.column == 0
			_ = leaf(cx, {
				flags     = {.Draw_Text},
				size_spec = {size_text(), size_text()},
				style     = {
					text_color    = the.colors.fg_muted,
					font_size_dip = the.metrics.font_body,
					font_weight   = 600,
				},
				text      = columns[c].title,
			}, loc)
			if sorted_here {
				icon_leaf(cx, opts.sort.descending ? .Chevron_Down : .Chevron_Up, 10, the.colors.fg_muted)
			}
			if hc != nil && clickable {
				a11y_annotate_id(cx, hc.id, .Button, columns[c].title, sorted_here ? (opts.sort.descending ? tr(cx, "descending") : tr(cx, "ascending")) : "")
				if was_clicked(cx, hc.id) > 0 {
					// mygo's sortClicked: another column starts ascending,
					// the sorted one flips; a header never unsorts.
					if !sorted_here {
						opts.sort.column = 0
						opts.sort.descending = false
					} else {
						opts.sort.descending = !opts.sort.descending
					}
				}
			}
			pop_box(cx)
			head_x += widths[c]
			if c < n - 1 {
				_ = draw_rect(cx, {head_x - 1, 0, head_x, TABLE_HEADER_H_DIP}, the.colors.border)
			}
		}
		// mygo's header has a divider under it.
		_ = draw_rect(cx, {0, TABLE_HEADER_H_DIP - 1, total_dip, TABLE_HEADER_H_DIP}, the.colors.border)
		pop_box(cx)
	}

	selected := st.selected >= 0 && st.selected < len(rows) ? st.selected : -1
	if selected >= 0 && st.revealed != selected && st.prev_view.scroll.handle.id != 0 {
		vlist_scroll_to_row(cx, st.prev_view, selected)
		st.revealed = selected
	}
	view := push_vlist(cx, len(rows), row_h, 2, opts.salt + 7, true, .Auto, true, false, {0, 0, scroll_gutter, 0}, {SIZE_GROW, SIZE_GROW}, loc)
	st.prev_view = view
	view.count = min(view.count, max(0, len(rows) - view.first))
	for i in 0 ..< view.count {
		row := view.first + i
		row_data := rows[row]
		bg: [4]f32
		if row == selected {
			bg = the.colors.primary
		} else if opts.striped && (row & 1) == 1 {
			bg = the.colors.surface
		}
	sel := row == selected
		row_box := push_box(cx, {
			label       = "outline-row",
			salt        = uintptr(row),
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(row_h)},
			flags       = {.Clickable, .Draw_Bg, .Clip, .Focusable},
			style       = {bg_color = bg},
		}, loc)
		if row_box == nil {
			continue
		}
		// mygo's list rows take SurfaceHover under the pointer while they are
		// not chosen (ui/list.go 894-898). The hot id is the innermost hit box,
		// so the chevron a row holds would keep it: hover is the pointer inside
		// the row.
		if !sel && cx.input.mouse_pos_valid && box_pointer_contains(cx, row_box, cx.input.mouse_pos) {
			row_box.style.bg_color = disclosure_hover_bg(the)
		}
		if row_data.label != "" || row_data.has_children {
			a11y_annotate(cx, .Tree_Item, row_data.label, row_data.has_children ? (row_data.expanded ? "expanded" : "collapsed") : "")
		}
		x: f32
		// ---- column 0: indent, disclosure, label
		_ = push_box(cx, {
			label       = "outline-tree-cell",
			salt        = 0,
			layout_axis = .Horizontal,
			size_spec   = {size_fixed(widths[0]), SIZE_GROW},
			// Nautilus patch: left padding 10 -> 4 DIP - the depth-0 patient
			// row started too far right (10 + 24 chevron); hierarchy still
			// comes from indent_dip*depth, indent/chevron size unchanged.
			// Vertical padding 6 -> 4 DIP: the chevron box is 24 DIP, taller
			// than the old 20 DIP content height (32 - 6 - 6), so it was
			// placed at the content top with its centre +2 DIP low - the
			// (correctly centred) label then read as sitting high beside
			// it. Content height is now exactly the chevron height, so both
			// centre on the row.
			padding     = {4, 4, 10, 4},
			gap         = 0,
			align       = .Center,
			flags       = {.Clip},
		}, loc)
		if row_data.depth > 0 {
			_ = leaf(cx, {
				label     = "outline-indent",
				size_spec = {size_fixed(f32(row_data.depth) * indent), SIZE_GROW},
			}, loc)
		}
		if row_data.has_children {
			chev := push_box(cx, {
				label     = "outline-chevron",
				salt      = uintptr(row),
				// Nautilus patch: 20 x 24 DIP hit area (was 16x16, then
				// 24x24). The 24 DIP width left 5 DIP of dead space between
				// the 14 DIP glyph and the label; 20 keeps a usable hit
				// area while trimming the arrow-to-text gap (cell gap 4->0).
				size_spec = {size_fixed(20), size_fixed(24)},
				align     = .Center,
				justify   = .Center,
				flags     = {.Clickable},
			}, loc)
			if chev != nil {
				_ = icon_leaf(cx, row_data.expanded ? .Chevron_Down : .Chevron_Right, 14, sel ? the.colors.on_primary : the.colors.fg_muted)
				if was_clicked(cx, chev.id) > 0 {
					res.toggled_row = row
				}
			}
			pop_box(cx)
		} else {
			_ = leaf(cx, {label = "outline-chevron-pad", size_spec = {size_fixed(20), size_fixed(20)}}, loc)
		}
		t := label(cx, row_data.label, .Body)
		if t != nil {
			// Single line beside the disclosure chevron: cap-height centring
			// keeps the arrow and the label on one optical line (§4). Fill
			// the cell's cross axis and centre via text_valign (the
			// tree_node caption pattern) instead of relying on the label's
			// text-height leaf being centred by the parent's align: the
			// line box is then centred in the full row height directly.
			t.flags += {.Text_Optical_Center}
			t.size_spec[1] = SIZE_GROW
			t.text_valign = .Center
		}
		if sel {
			t.style.text_color = the.colors.on_primary
		}
		pop_box(cx) // tree cell
		x += widths[0]
		// ---- columns 1..n via the callback
		for c in 1 ..< n {
			_ = push_box(cx, {
				label     = "outline-cell",
				salt      = uintptr(c),
				size_spec = {size_fixed(widths[c]), SIZE_GROW},
				padding   = {10, 6, 10, 6},
				align     = .Center,
			}, loc)
			if cell != nil {
				cell(cx, row, c, {x, 0, x + widths[c], row_h}, data)
			}
			pop_box(cx)
			x += widths[c]
		}
		clicks := was_clicked(cx, row_box.id)
		if clicks > 0 {
			st.selected = row
			res.clicked_row = row
			if clicks >= 2 {
				res.double_clicked_row = row
			}
		}
		if clicks > 0 {
			cx.win.focus_id = row_box.id
		}
		// mygo's outline keys (ui/outline.go 330-357): while a row holds the
		// focus, Right opens the chosen item or enters its first child and
		// Left closes it or leaves to its parent; Alt does it for all inside.
		if cx.win.focus_id == row_box.id && !cx.input.consumed {
			for i2 in 0 ..< cx.input.key_count {
				chord := cx.input.key_chords[i2]
				alt := chord.mods == {.Alt}
				if chord.mods != {} && !alt {
					continue
				}
				dir := 0
				if chord.vk_code == VK_RIGHT {
					dir = 1
				} else if chord.vk_code == VK_LEFT {
					dir = -1
				} else {
					continue
				}
				for j in i2 + 1 ..< cx.input.key_count {
					cx.input.key_chords[j - 1] = cx.input.key_chords[j]
				}
				cx.input.key_count -= 1
				cx.input.consumed = true
				if dir > 0 {
					if row_data.has_children && !row_data.expanded {
						res.open_row, res.all_inside = row, alt
					} else if row_data.has_children && row + 1 < len(rows) && rows[row + 1].depth > row_data.depth {
						res.move_row = row + 1
					}
				} else {
					if row_data.has_children && row_data.expanded {
						res.close_row, res.all_inside = row, alt
					} else if row_data.depth > 0 {
						for p := row - 1; p >= 0; p -= 1 {
							if rows[p].depth < row_data.depth {
								res.move_row = p
								break
							}
						}
					}
				}
				break
			}
		}
		pop_box(cx) // row
	}
	pop_vlist(cx, view, loc)
	pop_box(cx) // outline
	res.selected = st.selected
	return
}
