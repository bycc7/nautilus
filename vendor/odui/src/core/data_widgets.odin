package odui_core

import odui_shape "odui:text/shape"


// §13 (M10) data-density widgets: table, tree, tabs, combobox, command palette.
//
// All five compose existing primitives — push_vlist for virtualization, the M8
// popup/menu machinery for dropdowns, text_input/label/icon_leaf for content —
// and own no state: callers pass their state structs, so a widget never keeps a
// hidden global and tests can drive it frame by frame.

// ---------------------------------------------------------------- table

TABLE_MAX_COLUMNS :: 32
TABLE_ROW_H_DIP :: f32(32)   // mygo tableRow = Space(8)
TABLE_HEADER_H_DIP :: f32(32) // mygo header row = Space(8)

// TABLE_GRIP_DIP is the resize band inside a header cell's right edge: a press
// there starts a width drag instead of a click. TABLE_MIN_COL_W_DIP is the
// narrowest a dragged column may become.
TABLE_GRIP_DIP :: f32(6)
TABLE_MIN_COL_W_DIP :: f32(24)

// TABLE_MOVE_THRESHOLD_DIP is how far sideways a header must be dragged before
// a press becomes a reorder; below it the press is still a click.
TABLE_MOVE_THRESHOLD_DIP :: f32(4)

// Table_Column is one column. width_dip > 0 fixes the width; otherwise the
// column shares the remaining width by `flex` (weight 1 when zero).
Table_Column :: struct {
	title:     string,
	width_dip: f32,
	flex:      f32,
}

// Table_Drag_Mode is the header gesture a table is currently in.
Table_Drag_Mode :: enum u8 { None, Pending, Resize, Move }

// Table_State is the caller's table state. selected/sort_column are -1 when
// unset; the widget only reads them and writes interaction results back.
//
// v1.7.0 appends the multi-select and column-gesture fields; every one is
// zero-valued when unused, so a caller that only sets row_count/selected keeps
// the v1.6.2 widget byte for byte.
Table_State :: struct {
	row_count:   int,
	selected:    int,
	sort_column: int,
	sort_desc:   bool,
	// ---- v1.7.0, zero = off ----
	selection:    []bool,          // multi-select marks, caller-owned, len >= row_count
	anchor:       int,             // Shift-range anchor row
	widths:       []f32,           // per logical column width override (DIP), 0 = declared
	order:        []int,           // visual slot -> logical column; len < n = identity
	drag_mode:    Table_Drag_Mode, // current header gesture
	drag_id:      Box_ID,          // header box that owns the gesture
	drag_column:  int,             // gesture's logical column
	drag_target:  int,             // reorder landing slot (visual insert position 0..n)
	drag_start_x: f32,             // pointer x at press (DIP)
	drag_start_w: f32,             // column width at press (DIP)
	// drag_start_override is widths[drag_column] at press. A gesture that ends
	// back at drag_start_w restores it, so a press that never moves cannot pin
	// a flex column at its current width.
	drag_start_override: f32,
	drag_changed:        bool, // this gesture changed a width or the order
	// drag_frozen marks the visual columns the resize gesture pinned (bit per
	// visual slot). They go back to flexible if the gesture has no net effect.
	drag_frozen: u32,
}

// table_selection_init allocates the multi-select marks. Call outside a frame:
// the widget never allocates.
table_selection_init :: proc(st: ^Table_State, row_count: int, allocator := context.allocator) {
	if st == nil {
		return
	}
	if st.selection != nil {
		delete(st.selection, allocator)
	}
	st.selection = make([]bool, max(row_count, 0), allocator)
	// A caller restoring a remembered lead row sets selected before init; the
	// anchor follows it so Shift-click extends from that row, not from the top.
	st.anchor = clamp(st.selected, 0, max(row_count - 1, 0))
}

table_selection_destroy :: proc(st: ^Table_State, allocator := context.allocator) {
	if st == nil || st.selection == nil {
		return
	}
	delete(st.selection, allocator)
	st.selection = nil
}

table_selection_clear :: proc(st: ^Table_State) {
	if st == nil {
		return
	}
	mem_zero_bools(st.selection)
}

@(private)
mem_zero_bools :: proc(s: []bool) {
	for i in 0 ..< len(s) {
		s[i] = false
	}
}

table_selection_count :: proc(st: ^Table_State) -> int {
	if st == nil {
		return 0
	}
	n := 0
	for on in st.selection {
		if on {
			n += 1
		}
	}
	return n
}

table_selection_set :: proc(st: ^Table_State, row: int, on: bool) {
	if st == nil || row < 0 || row >= len(st.selection) {
		return
	}
	st.selection[row] = on
}

// table_selection_toggle flips `row` and returns its new state. Out of range
// rows read as unselected and change nothing.
table_selection_toggle :: proc(st: ^Table_State, row: int) -> bool {
	if st == nil || row < 0 || row >= len(st.selection) {
		return false
	}
	st.selection[row] = !st.selection[row]
	return st.selection[row]
}

// table_selection_range marks [a, b] inclusive (either order), clipped to the
// slice. Rows outside the range keep whatever they had.
table_selection_range :: proc(st: ^Table_State, a, b: int) {
	if st == nil || len(st.selection) == 0 {
		return
	}
	lo := max(min(a, b), 0)
	hi := min(max(a, b), len(st.selection) - 1)
	for i in lo ..= hi {
		st.selection[i] = true
	}
}

// table_columns_init allocates the width overrides and the identity order.
table_columns_init :: proc(st: ^Table_State, column_count: int, allocator := context.allocator) {
	if st == nil {
		return
	}
	n := max(column_count, 0)
	if st.widths != nil {
		delete(st.widths, allocator)
	}
	if st.order != nil {
		delete(st.order, allocator)
	}
	st.widths = make([]f32, n, allocator)
	st.order = make([]int, n, allocator)
	for i in 0 ..< n {
		st.order[i] = i
	}
}

table_columns_destroy :: proc(st: ^Table_State, allocator := context.allocator) {
	if st == nil {
		return
	}
	if st.widths != nil {
		delete(st.widths, allocator)
		st.widths = nil
	}
	if st.order != nil {
		delete(st.order, allocator)
		st.order = nil
	}
}

// table_columns_reset drops every width override and restores the identity
// order, keeping the allocations.
table_columns_reset :: proc(st: ^Table_State) {
	if st == nil {
		return
	}
	for i in 0 ..< len(st.widths) {
		st.widths[i] = 0
	}
	for i in 0 ..< len(st.order) {
		st.order[i] = i
	}
}

// table_order_valid reports whether st.order holds a permutation of
// [0, column_count).
@(private)
table_order_valid :: proc(st: ^Table_State, column_count: int) -> bool {
	if column_count <= 0 || column_count > TABLE_MAX_COLUMNS || len(st.order) < column_count {
		return false
	}
	seen: u32
	for i in 0 ..< column_count {
		c := st.order[i]
		if c < 0 || c >= column_count {
			return false
		}
		bit := u32(1) << uint(c)
		if seen & bit != 0 {
			return false
		}
		seen |= bit
	}
	return true
}

// table_visual_column maps a visual slot to its logical column. An invalid
// order (short, out of range, duplicated) degrades to the identity.
table_visual_column :: proc(st: ^Table_State, column_count, visual: int) -> int {
	if st == nil || visual < 0 || visual >= column_count {
		return visual
	}
	if !table_order_valid(st, column_count) {
		return visual
	}
	return st.order[visual]
}

// table_column_slot maps a logical column to the visual slot showing it, or -1
// when it is not on screen.
table_column_slot :: proc(st: ^Table_State, column_count, logical: int) -> int {
	if st == nil || logical < 0 || logical >= column_count {
		return -1
	}
	for v in 0 ..< column_count {
		if table_visual_column(st, column_count, v) == logical {
			return v
		}
	}
	return -1
}

// table_order_move moves the entry at from_visual to to_visual, landing on the
// array left after the removal. Out-of-range moves change nothing.
table_order_move :: proc(order: []int, from_visual, to_visual: int) {
	n := len(order)
	if n < 2 || from_visual < 0 || from_visual >= n || to_visual < 0 || to_visual >= n {
		return
	}
	if from_visual == to_visual {
		return
	}
	moved := order[from_visual]
	if from_visual < to_visual {
		for i in from_visual ..< to_visual {
			order[i] = order[i + 1]
		}
	} else {
		for i := from_visual; i > to_visual; i -= 1 {
			order[i] = order[i - 1]
		}
	}
	order[to_visual] = moved
}

// table_widths_apply copies `columns` into `out` with the width overrides
// applied: an override above 0 turns that column fixed at that width and zeroes
// its flex. Columns past the end of `overrides` keep their declaration.
table_widths_apply :: proc(columns: []Table_Column, overrides: []f32, out: []Table_Column) -> int {
	n := min(len(columns), len(out))
	for i in 0 ..< n {
		c := columns[i]
		if i < len(overrides) && overrides[i] > 0 {
			c.width_dip = overrides[i]
			c.flex = 0
		}
		out[i] = c
	}
	return n
}

// Table_Cell_Proc draws one cell. `rect` is the cell's planned rect in DIP
// relative to the row's top-left (cells are laid out by column width before the
// content is built). The callback runs inside the cell box: push children or
// use label()/leaf().
Table_Cell_Proc :: #type proc(cx: ^Context, row: int, col: int, rect: [4]f32, data: rawptr)

Table_Options :: struct {
	width_dip: f32, // 0 = the table's previous-frame width, then the window estimate
	row_height: f32, // 0 = TABLE_ROW_H_DIP
	salt:      uintptr,
	striped:   bool,
	size_spec: [2]Size_Spec, // zero = {grow, grow}
	// ---- v1.7.0, zero = off ----
	multi_select: bool, // needs st.selection; enables Shift/Ctrl and keyboard select
	resizable:    bool, // needs len(st.widths) >= columns; drag a header's right edge
	movable:      bool, // needs len(st.order) >= columns; drag a header sideways
}

Table_Result :: struct {
	clicked_row:        int, // -1 = none
	double_clicked_row: int,
	sort_changed:       bool,
	// ---- v1.7.0 ----
	selection_changed: bool, // the multi-select set changed this frame
	columns_changed:   bool, // a resize or reorder gesture ended with a change
}

// table_column_widths writes each column's width in DIP into out (len(columns))
// and returns the number written. Fixed widths stay as given; the remaining
// space is split by flex weight. A table narrower than its fixed columns gives
// the flex columns zero width rather than negative ones.
table_column_widths :: proc(columns: []Table_Column, total_dip: f32, out: []f32) -> int {
	n := min(len(columns), len(out))
	if n <= 0 {
		return 0
	}
	fixed: f32
	weight: f32
	for i in 0 ..< n {
		if columns[i].width_dip > 0 {
			fixed += columns[i].width_dip
		} else {
			weight += max(columns[i].flex, 0.0001)
		}
	}
	for i in 0 ..< n {
		c := columns[i]
		if c.width_dip > 0 {
			out[i] = c.width_dip
		} else {
			free := max(0, total_dip - fixed)
			f := max(c.flex, 0.0001)
			out[i] = free * f / max(weight, 0.0001)
		}
	}
	return n
}

// table_select_click applies one row click in multi-select mode and reports
// whether the selection set changed. Plain click replaces the set, Shift
// extends from the anchor, Ctrl/Cmd toggles one row. `selected` follows the
// clicked row as the lead row; Shift leaves the anchor alone.
@(private)
table_select_click :: proc(st: ^Table_State, row: int, mods: Key_Mods) -> (changed: bool) {
	n := len(st.selection)
	shift := .Shift in mods
	// D12 maps ⌘ Command (mac) and Ctrl (Win) to .Ctrl; .Super is ⌃ on mac and
	// never the toggle modifier.
	ctrl := .Ctrl in mods
	if shift {
		anchor := clamp(st.anchor, 0, max(n - 1, 0))
		lo := min(anchor, row)
		hi := max(anchor, row)
		for i in lo ..= hi {
			if i >= 0 && i < n && !st.selection[i] {
				changed = true
				break
			}
		}
		table_selection_range(st, lo, hi)
	} else if ctrl {
		changed = true
		_ = table_selection_toggle(st, row)
		st.anchor = row
	} else {
		count := 0
		for on in st.selection {
			if on {
				count += 1
			}
		}
		changed = count != 1 || row >= n || !st.selection[row]
		table_selection_clear(st)
		table_selection_set(st, row, true)
		st.anchor = row
	}
	st.selected = row
	return
}

// table_keyboard_nav applies the multi-select navigation keys for a focused
// table and consumes the frame's input when it did. Up/Down move the lead row,
// Shift+Up/Down extend from the anchor, Home/End jump to the ends, Ctrl/Cmd+A
// selects everything and Escape clears. Returns whether the selection set
// changed and whether the lead row moved (the caller scrolls it into view).
@(private)
table_keyboard_nav :: proc(cx: ^Context, st: ^Table_State) -> (changed: bool, moved: bool) {
	n := min(len(st.selection), st.row_count)
	if n <= 0 {
		return
	}
	lead := st.selected
	// With no valid lead row, the first navigation key enters the list at the
	// top instead of stepping past row 0.
	had_lead := lead >= 0 && lead < n
	if !had_lead {
		lead = 0
	}
	anchor := clamp(st.anchor, 0, n - 1)
	handled := false
	for chord in cx.input.key_chords[:cx.input.key_count] {
		ctrl := .Ctrl in chord.mods
		shift := .Shift in chord.mods
		did_move := false
		if ctrl {
			if chord.vk_code == VK_A {
				before := table_selection_count(st)
				table_selection_range(st, 0, n - 1)
				if table_selection_count(st) != before {
					changed = true
				}
				handled = true
			}
			continue
		}
		if .Alt in chord.mods {
			continue
		}
		switch chord.vk_code {
		case VK_UP:
			if !had_lead {
				lead = 0
				did_move = true
			} else if lead > 0 {
				lead -= 1
				did_move = true
			}
			had_lead = true
			handled = true
		case VK_DOWN:
			if !had_lead {
				lead = 0
				did_move = true
			} else if lead < n - 1 {
				lead += 1
				did_move = true
			}
			had_lead = true
			handled = true
		case VK_HOME:
			if lead != 0 || !had_lead {
				lead = 0
				did_move = true
			}
			had_lead = true
			handled = true
		case VK_END:
			if lead != n - 1 || !had_lead {
				lead = n - 1
				did_move = true
			}
			had_lead = true
			handled = true
		case VK_ESCAPE:
			was_any := table_selection_count(st) > 0 || st.selected != -1
			table_selection_clear(st)
			lead = -1
			had_lead = false
			st.anchor = 0
			if was_any {
				changed = true
			}
			handled = true
		}
		if did_move {
			moved = true
			if shift {
				// Shift extends from the anchor without dropping rows outside
				// the range (same rule as a Shift click).
				before := table_selection_count(st)
				table_selection_range(st, anchor, lead)
				if table_selection_count(st) != before {
					changed = true
				}
			} else {
				// A bare move replaces the set with the lead row and re-anchors.
				was_only := table_selection_count(st) == 1 &&
				            lead >= 0 && lead < len(st.selection) && st.selection[lead]
				table_selection_clear(st)
				table_selection_set(st, lead, true)
				if !was_only {
					changed = true
				}
				st.anchor = lead
			}
		}
	}
	if handled {
		st.selected = lead
		cx.input.consumed = true
	}
	return
}

// table_resize_apply moves the dragged column's right edge to the pointer, in
// DIP. A width back at the starting value restores the override the column had
// before the gesture, so a press that never moves leaves a flex column flex.
@(private)
table_resize_apply :: proc(st: ^Table_State, total_dip, x_dip: f32) {
	if st.drag_column < 0 || st.drag_column >= len(st.widths) {
		return
	}
	w := clamp(
		st.drag_start_w + (x_dip - st.drag_start_x),
		TABLE_MIN_COL_W_DIP,
		max(total_dip, TABLE_MIN_COL_W_DIP),
	)
	if w != st.drag_start_w {
		st.widths[st.drag_column] = w
		st.drag_changed = true
	} else if st.drag_changed {
		st.widths[st.drag_column] = st.drag_start_override
		st.drag_changed = false
	}
}

// table is a virtualized, sortable, single-select table. Rows build only when
// they fall in the scroll window; row ids are (salt, row index), so a filtered
// or reordered data set must change `salt` to keep ids from colliding.
table :: proc(
	cx: ^Context,
	st: ^Table_State,
	columns: []Table_Column,
	cell: Table_Cell_Proc,
	data: rawptr,
	opts: Table_Options = {},
	loc := #caller_location,
) -> Table_Result {
	the := cx.theme
	res := Table_Result{clicked_row = -1, double_clicked_row = -1}
	if st == nil || len(columns) == 0 || len(columns) > TABLE_MAX_COLUMNS {
		return res
	}
	row_h := opts.row_height > 0 ? opts.row_height : TABLE_ROW_H_DIP
	spec := opts.size_spec
	if spec[0].kind == .Fixed && spec[0].value == 0 && spec[1].kind == .Fixed && spec[1].value == 0 {
		spec = {SIZE_GROW, SIZE_GROW}
	}
	multi := opts.multi_select && len(st.selection) > 0
	// Data grids keep their column order; a page-level rtl_mirror_tree must not
	// reverse a column mapping the cell callback computed left-to-right.
	tbl_flags := Box_Flags{.Draw_Bg, .Clip, .LTR_Island}
	if multi {
		tbl_flags += {.Focusable}
	}
	tbl := push_box(cx, {
		label       = "table",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = spec,
		flags       = tbl_flags,
		style       = {bg_color = the.colors.bg},
	}, loc)
	if tbl == nil {
		return res
	}
	// Column widths come from the table's own width: last frame's geometry when
	// it exists, otherwise the caller's hint or a conservative window estimate.
	total_dip := opts.width_dip
	if total_dip <= 0 {
		prev := box_prev_rect(cx, tbl.id)
		if prev[2] > prev[0] {
			total_dip = (prev[2] - prev[0]) / max(cx.dpi_scale, 0.01)
		} else {
			total_dip = f32(cx.win.physical_size[0]) / max(cx.dpi_scale, 0.01) - 2 * the.metrics.space_md
		}
	}
	col_count := min(len(columns), TABLE_MAX_COLUMNS)
	when ODIN_DEBUG {
		// Turning a gesture on without its caller-owned array is a bug: the
		// widget has nowhere to write. A short array is tolerated (the extra
		// columns simply do not resize).
		assert(!opts.resizable || len(st.widths) > 0, "table: resizable needs st.widths", loc)
		assert(!opts.movable || len(st.order) > 0, "table: movable needs st.order", loc)
	}
	gesture_enabled := opts.resizable || opts.movable
	resize_ok := opts.resizable && len(st.widths) >= col_count
	move_ok := opts.movable && table_order_valid(st, col_count)
	inv_dpi := 1.0 / max(cx.dpi_scale, 0.01)

	// ---- header gestures (resize / reorder). The gesture lives in the caller's
	// Table_State, so it spans frames without a rebuild pass. A held gesture is
	// advanced here; a released one is committed after the header is built,
	// because the reorder drop target needs the header cell rects. The frames
	// that end a gesture suppress the click-to-sort.
	held := false
	released := false
	gesture_ended_resize := false
	gesture_ended_move := false
	if gesture_enabled && st.drag_mode != .None {
		held = cx.win.pointer_capture == st.drag_id && .Left in cx.input.buttons_down
		if held {
			switch st.drag_mode {
			case .Resize:
				if resize_ok && cx.input.mouse_pos_valid && st.drag_column >= 0 && st.drag_column < col_count {
					table_resize_apply(st, total_dip, cx.input.mouse_pos[0] * inv_dpi)
					request_cursor(cx, .Resize_EW)
				}
			case .Pending:
				// Sideways travel past the threshold turns the press into a
				// reorder; below it the release is still a click.
				if move_ok && cx.input.mouse_pos_valid {
					x := cx.input.mouse_pos[0] * inv_dpi
					if abs(x - st.drag_start_x) >= TABLE_MOVE_THRESHOLD_DIP {
						st.drag_mode = .Move
					}
				}
			case .None, .Move:
			}
		} else {
			// Release, or a capture lost outside the window: commit once and
			// clear every gesture field once the header has been built.
			released = true
			if st.drag_mode == .Resize {
				gesture_ended_resize = true
				// A fast flick can move only on the release frame; apply that
				// position before committing so the width lands where the user
				// let go instead of one frame behind.
				if resize_ok && cx.input.mouse_pos_valid && st.drag_column >= 0 && st.drag_column < col_count {
					table_resize_apply(st, total_dip, cx.input.mouse_pos[0] * inv_dpi)
				}
				if st.drag_changed {
					res.columns_changed = true
				}
			} else if st.drag_mode == .Move {
				gesture_ended_move = true
			}
		}
	}

	// Width overrides are applied to the effective columns before the widths are
	// split, so a dragged column keeps its width and the flex columns re-divide
	// the rest.
	eff: [TABLE_MAX_COLUMNS]Table_Column
	if resize_ok {
		_ = table_widths_apply(columns[:col_count], st.widths, eff[:])
	}
	widths: [TABLE_MAX_COLUMNS]f32
	n := table_column_widths(resize_ok ? eff[:col_count] : columns[:col_count], total_dip, widths[:])

	// ---- keyboard (before the header and rows, so this frame paints the new
	// state without a rebuild pass). Only the focused table with multi-select
	// on takes the keys; a focused cell text_input has its own focus id.
	kb_moved := false
	if multi && !is_disabled(cx) && cx.win.focus_id == tbl.id && !cx.input.consumed {
		kb_changed, moved := table_keyboard_nav(cx, st)
		kb_moved = moved
		if kb_changed {
			res.selection_changed = true
		}
	}

	// ---- header
	head := push_box(cx, {
		label       = "table-head",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(TABLE_HEADER_H_DIP)},
		flags       = {.Draw_Bg},
		style       = {bg_color = the.colors.bg},
	}, loc)
	_ = head
	// mygo's header sits on the card's background, with a divider under it.
	// The reorder drop target is the visual insertion slot under the pointer,
	// found from each header cell's midpoint. Seeded from the gesture so a
	// release outside the window still commits the last known slot.
	move_target := st.drag_target
	target_found := false
	head_x: f32 = 0
	for v in 0 ..< n {
		c := table_visual_column(st, col_count, v)
		col := columns[c]
		cell_box := push_box(cx, {
			label       = "table-th",
			salt        = uintptr(c),
			layout_axis = .Horizontal,
			size_spec   = {size_fixed(widths[c]), SIZE_GROW},
			// mygo's header cells: Padding(Space(1.5), Space(2.5)) = {6,10,6,10}.
			padding     = {10, 6, 10, 6},
			gap         = 4,
			align       = .Center,
			flags       = {.Clickable},
		}, loc)
		_ = cell_box
		// A sortable header hovers to SurfaceHover under the pointer, as mygo's
		// does (tableHeader sets flagHover); the rows keep no hover of their own.
		if cell_box != nil && cell_box.state != nil {
			hover := clamp(cell_box.state.hot_t, 0, 1)
			if hover > 0 {
				cell_box.style.bg_color = color_mix(the.colors.bg, the.colors.elevated, hover)
				cell_box.flags += {.Draw_Bg}
			}
		}
		// A click that lands in the resize band is a grip press, never a sort.
		// Same-frame clicks have no pointer_capture by build time, so the band is
		// tested against the release position (which equals the press one).
		grip_click := false
		if (resize_ok || move_ok) && cell_box != nil && !is_disabled(cx) {
			prev := box_prev_rect(cx, cell_box.id)
			if prev[2] > prev[0] && cx.input.mouse_pos_valid {
				px := cx.input.mouse_pos[0]
				in_band := resize_ok && px >= prev[2] - TABLE_GRIP_DIP * cx.dpi_scale && px <= prev[2] + 0.5
				if in_band {
					if cx.win.hot_id == cell_box.id {
						request_cursor(cx, .Resize_EW)
					}
					if st.drag_mode == .None && cx.win.pointer_capture == cell_box.id && .Left in cx.input.buttons_down {
						// Freeze the columns to the left: a flex column there would
						// re-divide the freed space and drag the left edge along, so
						// the handle under the pointer would lag behind it.
						st.drag_frozen = 0
						for lv in 0 ..< v {
							lc := table_visual_column(st, col_count, lv)
							if st.widths[lc] == 0 && columns[lc].width_dip <= 0 {
								st.widths[lc] = widths[lc]
								st.drag_frozen |= u32(1) << uint(lv)
							}
						}
						// Cross-frame drag: the press is still held on this cell.
						st.drag_mode = .Resize
						st.drag_id = cell_box.id
						st.drag_column = c
						st.drag_start_x = px * inv_dpi
						st.drag_start_w = widths[c]
						st.drag_start_override = st.widths[c]
						st.drag_target = 0
						st.drag_changed = false
						request_cursor(cx, .Resize_EW)
					}
					if clicks := was_clicked(cx, cell_box.id); clicks > 0 {
						grip_click = true
						if clicks >= 2 {
							// Double-click: back to the declared width.
							if st.widths[c] != 0 {
								st.widths[c] = 0
								res.columns_changed = true
							}
						}
					}
				} else if move_ok && st.drag_mode == .None && cx.win.pointer_capture == cell_box.id && .Left in cx.input.buttons_down {
					// A press anywhere else on the header may become a reorder.
					st.drag_mode = .Pending
					st.drag_id = cell_box.id
					st.drag_column = c
					st.drag_start_x = px * inv_dpi
					st.drag_start_w = widths[c]
					st.drag_start_override = st.widths[c]
					st.drag_target = v
					st.drag_changed = false
				}
				if st.drag_mode == .Move && !target_found {
					mid := prev[0] + (prev[2] - prev[0]) * 0.5
					if px < mid {
						move_target = v
						target_found = true
					}
				}
			}
		}
		sorted_here := st.sort_column == c
		// mygo's header title: coreText at the body size, FontWeight(600),
		// TextMuted; the arrow after it is muted too (sortArrow).
		color := the.colors.fg_muted
		_ = leaf(cx, {
			flags     = {.Draw_Text},
			size_spec = {size_text(), size_text()},
			style     = {text_color = color, font_size_dip = the.metrics.font_body, font_weight = 600},
			text      = col.title,
		}, loc)
		a11y_annotate(cx, .None, "", "")
		if sorted_here {
			icon_leaf(cx, st.sort_desc ? .Chevron_Down : .Chevron_Up, 10, color)
		}
		if cell_box != nil {
			// A click that ends a resize or reorder gesture is not a sort click.
			if was_clicked(cx, cell_box.id) > 0 && !grip_click && !gesture_ended_resize && !gesture_ended_move {
				// mygo's sortClicked (ui/table.go 814-832): a click on another
				// column sorts it ascending, a click on the sorted column
				// flips the direction; a header click never unsorts.
				if !sorted_here {
					st.sort_column = c
					st.sort_desc = false
				} else {
					st.sort_desc = !st.sort_desc
				}
				res.sort_changed = true
			}
			sort_dir_str := ""
			if st.sort_column == c {
				sort_dir_str = st.sort_desc ? tr(cx, "descending") : tr(cx, "ascending")
			}
			a11y_annotate_id(cx, cell_box.id, .Button, col.title, sort_dir_str)
		}
		pop_box(cx)
		head_x += widths[c]
		if v < n - 1 {
			// mygo's header shows a 1 DIP divider between columns.
			_ = draw_rect(cx, {head_x - 1, 0, head_x, TABLE_HEADER_H_DIP}, the.colors.border)
		}
	}
	_ = draw_rect(cx, {0, TABLE_HEADER_H_DIP - 1, total_dip, TABLE_HEADER_H_DIP}, the.colors.border)
	// While reordering, show where the column will land: a 2 DIP primary line
	// across the header at the insertion slot's left edge.
	if st.drag_mode == .Move {
		if cx.input.mouse_pos_valid && !target_found {
			move_target = n
		}
		st.drag_target = clamp(move_target, 0, n)
		if !gesture_ended_move {
			line_x := f32(0)
			for v in 0 ..< st.drag_target {
				line_x += widths[table_visual_column(st, col_count, v)]
			}
			_ = draw_rect(cx, {line_x, 0, line_x + 2, TABLE_HEADER_H_DIP}, the.colors.primary)
		}
	}
	pop_box(cx) // header

	// Commit a finished reorder now, so the rows below paint the new order in
	// the same frame. The header above still shows the old order for one frame.
	if released {
		if st.drag_mode == .Move && move_ok {
			from := table_column_slot(st, col_count, st.drag_column)
			// drag_target is an insertion slot in the visual array the header
			// still shows; table_order_move lands at an index in the array left
			// after the source is removed, so a rightward move loses one slot.
			to := st.drag_target
			if from < to {
				to -= 1
			}
			to = clamp(to, 0, n - 1)
			if from >= 0 && from != to {
				table_order_move(st.order, from, to)
				res.columns_changed = true
			}
		}
		if gesture_ended_resize && !st.drag_changed {
			// The gesture returned to where it started: the frozen left columns
			// go back to flex so the layout is exactly what it was before.
			for lv in 0 ..< n {
				if st.drag_frozen & (u32(1) << uint(lv)) != 0 {
					st.widths[table_visual_column(st, col_count, lv)] = 0
				}
			}
		}
		st.drag_mode = .None
		st.drag_id = 0
		st.drag_column = -1
		st.drag_target = 0
		st.drag_start_x = 0
		st.drag_start_w = 0
		st.drag_start_override = 0
		st.drag_changed = false
		st.drag_frozen = 0
	}
	// Visual -> logical mapping for the rows, resolved after the commit so the
	// release frame paints the new order.
	vis: [TABLE_MAX_COLUMNS]int
	for v in 0 ..< n {
		vis[v] = table_visual_column(st, col_count, v)
	}

	// ---- rows (virtualized; the header sits above the scroll window)
	view := push_vlist(cx, st.row_count, row_h, 2, opts.salt + 7, true, .Auto, true, false, {}, {SIZE_GROW, SIZE_GROW}, loc)
	selected := st.selected >= 0 && st.selected < st.row_count ? st.selected : -1
	// The vlist window comes from last frame's offset; a shrinking row_count can
	// leave `first` past the end for one frame, and the cell callback must never
	// see a row index outside the caller's data.
	view.count = min(view.count, max(0, st.row_count - view.first))
	for i in 0 ..< view.count {
		row := view.first + i
		row_on := multi ? (row < len(st.selection) && st.selection[row]) : row == selected
		bg := [4]f32{}
		if row_on {
			bg = the.colors.primary
		} else if opts.striped && (row & 1) == 1 {
			bg = the.colors.surface
		}
		row_box := push_box(cx, {
			label       = "table-row",
			salt        = uintptr(row),
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(row_h)},
			flags       = {.Clickable, .Draw_Bg, .Clip},
			style       = {bg_color = bg},
		}, loc)
		x: f32
		for v in 0 ..< n {
			c := vis[v]
			w := widths[c]
			_ = push_box(cx, {
				label     = "table-cell",
				salt      = uintptr(c),
				size_spec = {size_fixed(w), SIZE_GROW},
				padding   = {10, 6, 10, 6},
				align     = .Center,
				style     = {font_size_dip = the.metrics.font_body},
			}, loc)
			if cell != nil {
				cell(cx, row, c, {x, 0, x + w, row_h}, data)
			}
			pop_box(cx)
			x += w
		}
		clicks := was_clicked(cx, row_box.id)
		if clicks > 0 {
			if multi {
				if table_select_click(st, row, cx.win.press_mods) {
					res.selection_changed = true
				}
				cx.win.focus_id = tbl.id
			} else {
				st.selected = row
			}
			res.clicked_row = row
			if clicks >= 2 {
				res.double_clicked_row = row
			}
		}
		a11y_value := ""
		if multi ? row_on : row == st.selected {
			a11y_value = tr(cx, "selected")
		}
		a11y_annotate_id(cx, row_box.id, .List_Item, "", a11y_value)
		pop_box(cx) // row
	}
	pop_vlist(cx, view, loc)
	// Keyboard navigation reveals the new lead row: centre it in the viewport.
	// scroll_set clamps the offset, so the ends stay flush.
	if kb_moved && st.selected >= 0 {
		vp := view.scroll.viewport
		center := f32(st.selected) * view.row_height - max(0, vp - view.row_height) * 0.5
		scroll_set(cx, view.scroll.handle, center)
	}
	pop_box(cx) // table
	return res
}

// Table_Rows is the ready-made data for text-only tables.
Table_Row :: struct {
	cells: []string,
}
Table_Rows :: struct {
	rows:   []Table_Row,
	aligns: []Align, // per column; empty = start
}

// table_cells is a Table_Cell_Proc for Table_Rows: one ellipsis-truncated label
// per cell, aligned per the column.
table_cells :: proc(cx: ^Context, row, col: int, rect: [4]f32, data: rawptr) {
	rows := (^Table_Rows)(data)
	if rows == nil || row < 0 || row >= len(rows.rows) {
		return
	}
	cells := rows.rows[row].cells
	if col < 0 || col >= len(cells) {
		return
	}
	the := cx.theme
	align := col < len(rows.aligns) ? rows.aligns[col] : Align.Start
	_ = push_box(cx, {
		label         = "cell-text",
		size_spec     = {SIZE_GROW, SIZE_GROW},
		flags         = {.Draw_Text, .Clip},
		text_align    = align,
		style         = {text_color = the.colors.fg, font_size_dip = the.metrics.font_body},
		text          = cells[col],
		text_overflow = .Ellipsis,
	})
	pop_box(cx)
}

// ---------------------------------------------------------------- tree

// Tree_State is the caller's expand/collapse state, keyed by the business key
// the caller passes for each node. Selected holds the last clicked node.
Tree_State :: struct {
	expanded: map[uintptr]bool,
	selected: uintptr,
}

tree_state_init :: proc(st: ^Tree_State, allocator := context.allocator) {
	if st == nil {
		return
	}
	st.expanded = make(map[uintptr]bool, 16, allocator)
}

tree_state_destroy :: proc(st: ^Tree_State) {
	if st == nil {
		return
	}
	delete(st.expanded)
	st.expanded = nil
}

Tree_Node_Result :: struct {
	clicked:  bool,
	toggled:  bool,
	expanded: bool,
}

TREE_INDENT_DIP :: f32(16)
TREE_ROW_H_DIP :: f32(28)   // mygo TreeItem = Space(7)

// tree_node draws one row of a tree at `depth`. The caller recurses right after
// the call when the node is expanded and has children, so children follow their
// parent in flow order; nothing is built for a collapsed subtree. Clicking the
// row or its chevron chooses the node; only the chevron opens or closes it, and
// Enter and Space choose like a click (mygo's TreeItem: Clicked is the choice,
// the arrow is the disclosure).
tree_node :: proc(
	cx: ^Context,
	st: ^Tree_State,
	key: uintptr,
	text: string,
	depth: int,
	has_children: bool,
	icon: Icon = .None,
	salt: uintptr = 0,
	loc := #caller_location,
) -> Tree_Node_Result {
	the := cx.theme
	res := Tree_Node_Result{}
	expanded := has_children && st != nil && key in st.expanded && st.expanded[key]
	res.expanded = expanded

	row := push_box(cx, {
		label       = "tree-node",
		salt        = key ~ (salt << 8),
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(TREE_ROW_H_DIP)},
		// mygo's TreeItem: Padding(0, Space(2)) vertical 0 and horizontal 8,
		// then PaddingStart(Space(1 + 4*depth)) = 4 + 16*depth.
		padding     = {4 + f32(max(depth, 0)) * TREE_INDENT_DIP, 0, 8, 0},
		gap         = 2,
		align       = .Center,
		flags       = {.Clickable, .Draw_Bg, .Clip, .Focusable, .Tree_Row},
		// mygo's tree items round their chosen and hovered face
		// (ui/tree.go 305, item.Radius(t.Radius)).
		style       = {
			bg_color = st != nil && st.selected == key ? the.colors.primary : [4]f32{},
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if row == nil {
		return res
	}
	row.tree_depth = u8(clamp(depth, 0, 255))
	if st != nil && cx.win.focus_id == row.id {
		st.selected = key
	}
	if cx.win.focus_id == row.id && cx.win.focus_via_keyboard {
		row.flags += {.Draw_Border}
		row.style.border_color = focus_ring_color(the, row.style.bg_color)
		row.style.border_width = max(f32(1), cx.dpi_scale)
	}
	// mygo paints the chosen tree item in the accent with AccentText on it,
	// arrows included (ui/outline.go arrowColor, ui/list.go Selected).
	sel := st != nil && st.selected == key
	// mygo's tree items take SurfaceHover under the pointer unless chosen
	// (ui/tree.go 299-303); the arrow's own click keeps the row hovered.
	if !sel && cx.input.mouse_pos_valid && box_pointer_contains(cx, row, cx.input.mouse_pos) {
		row.style.bg_color = disclosure_hover_bg(the)
	}
	muted := sel ? the.colors.on_primary : the.colors.fg_muted
	// Traversal (Up/Down/Home/End) is prerouted in route_input. Right and Left
	// need the item's open state, so they run here: Right opens a closed branch
	// or enters its first child, Left closes an open one or returns to the
	// parent (mygo treeItem). Activation stays here because it mutates caller
	// state; only the row that truly owns focus takes Enter/Space, and they
	// choose without toggling, like a click on the row.
	if st != nil && cx.win.focus_id == row.id && !cx.input.consumed {
		forth: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
		back: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
		if palette_take_key(cx, forth) {
			cx.win.focus_via_keyboard = true
			if has_children && !expanded {
				st.expanded[key] = true
				res.toggled = true
				res.expanded = true
			} else if has_children {
				if target := tree_row_neighbour(cx.win, row.id, 1); target != 0 {
					cx.win.focus_id = target
				}
			}
		} else if palette_take_key(cx, back) {
			cx.win.focus_via_keyboard = true
			if has_children && expanded {
				st.expanded[key] = false
				res.toggled = true
				res.expanded = false
			} else if target := tree_row_neighbour(cx.win, row.id, -1); target != 0 {
				cx.win.focus_id = target
			}
		} else if palette_take_key(cx, VK_RETURN) {
			cx.win.focus_via_keyboard = true
			res.clicked = true
		} else if palette_take_key(cx, 0x20) {
			cx.win.focus_via_keyboard = true
			res.clicked = true
		}
	}
	if res.clicked && cx.input.consumed {
		request_frame_in(cx, 1.0 / 120.0)
	}
	chev_id: Box_ID
	if has_children {
		// mygo's arrow box is Space(4) square (16), and the stroke is visible
		// at 12 DIP; the icon keeps the theme's chevron glyph.
		chev := push_box(cx, {
			label     = "tree-chevron",
			salt      = key,
			size_spec = {size_fixed(16), SIZE_GROW},
			align     = .Center,
			justify   = .Center,
			flags     = {.Clickable},
		}, loc)
		if chev != nil {
			a11y_annotate_id(cx, chev.id, .None, "", "")
			chev_id = chev.id
		}
		closed_icon: Icon = is_rtl(cx) ? .Chevron_Left : .Chevron_Right
		icon_leaf(cx, res.expanded ? .Chevron_Down : closed_icon, 12, muted)
		pop_box(cx)
	} else {
		spacer(cx, 16, 0)
	}
	if icon != .None {
		icon_leaf(cx, icon, 14, muted)
	}
	caption := push_box(cx, {
		label         = "tree-label",
		size_spec     = {SIZE_GROW, SIZE_GROW},
		flags         = {.Draw_Text, .Clip, .Text_Optical_Center},
		text_valign   = .Center,
		style         = {text_color = sel ? the.colors.on_primary : the.colors.fg, font_size_dip = the.metrics.font_body},
		text          = text,
		text_overflow = .Ellipsis,
	}, loc)
	if caption != nil {
		a11y_annotate_id(cx, caption.id, .None, "", "")
	}
	pop_box(cx) // caption

	row_clicks := was_clicked(cx, row.id)
	// mygo: the arrow opens and closes; a click on the row itself chooses it
	// and leaves the open state alone (coreTreeItem).
	chev_clicks := has_children ? was_clicked(cx, chev_id) : 0
	if row_clicks > 0 || chev_clicks > 0 {
		res.clicked = true
		cx.win.focus_id = row.id
		if st != nil {
			st.selected = key
		}
		if chev_clicks > 0 && has_children && st != nil {
			st.expanded[key] = !expanded
			res.toggled = true
			res.expanded = !expanded
		}
	}
	a11y_annotate_id(cx, row.id, .Tree_Item, text, has_children ? (res.expanded ? tr(cx, "expanded") : tr(cx, "collapsed")) : "")
	rtl_mirror_children(cx, row)
	pop_box(cx) // row
	return res
}

// tree_expanded reports whether a key is expanded (for callers that recurse).
tree_expanded :: #force_inline proc(st: ^Tree_State, key: uintptr) -> bool {
	return st != nil && key in st.expanded && st.expanded[key]
}

// ---------------------------------------------------------------- tabs

Tabs_Options :: struct {
	closeable: bool,
	fill:      bool,
	salt:      uintptr,
}

Tabs_Result :: struct {
	clicked: int, // -1 = none
	closed:  int, // -1 = none
}

TABS_H_DIP :: f32(36) // mygo: label line 20 + 2×8 tab padding

// tabs_label_width is the tab's DIP width: the label at the theme body size
// plus MyGo's (8, 12) tab padding — 24 DIP — plus close-button room only when
// `closeable` is true.
@(private)
tabs_label_width :: proc(cx: ^Context, text: string, closeable: bool) -> f32 {
	the := cx.theme
	fs := (^odui_shape.Font_System)(cx.fs)
	pad: f32 = closeable ? (12 + 8) : 24
	extra: f32 = closeable ? 26 : 0 // 26 = gap 6 + close icon 14 + slack
	if fs == nil {
		return f32(8 * len(text)) + pad + (closeable ? 20 : 0)
	}
	px := the.metrics.font_body * max(cx.dpi_scale, 0.01)
	w := odui_shape.measure_text(fs, text, 0, px, cx.dpi_scale) / max(cx.dpi_scale, 0.01)
	return w + pad + extra
}

// tabs draws a clean underline tab strip. `active` is read and written; a
// clicked tab becomes active, a close button reports its index without
// changing `active`.
tabs :: proc(cx: ^Context, active: ^int, labels: []string, opts: Tabs_Options = {}, loc := #caller_location) -> Tabs_Result {
	the := cx.theme
	res := Tabs_Result{clicked = -1, closed = -1}
	if active == nil || len(labels) == 0 {
		return res
	}
	eff_disabled := is_disabled(cx)
	n := len(labels)
	strip := push_box(cx, {
		label       = "tabs",
		salt        = opts.salt,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(TABS_H_DIP)},
		gap         = 4, // mygo TabsBase list: Gap(Space(1))
		flags       = {.Clip},
	}, loc)
	if strip == nil {
		return res
	}
	tab_ids: [64]Box_ID
	focus_target := -1
	for text, i in labels {
		is_active := i == active^
		tab_flags := Box_Flags{.Clickable, .Focusable}
		if eff_disabled {
			tab_flags += {.Disabled}
		}
		tab := push_box(cx, {
			label       = "tab",
			salt        = uintptr(i),
			layout_axis = .Vertical,
			size_spec   = {opts.fill ? SIZE_GROW : size_fixed(tabs_label_width(cx, text, opts.closeable)), SIZE_GROW},
			flags       = tab_flags,
			style       = {corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, 0, 0}},
		}, loc)
		if tab == nil {
			continue
		}
		if i < len(tab_ids) {
			tab_ids[i] = tab.id
		}
		hover: f32 = 0
		if tab.state != nil && !eff_disabled {
			hover = clamp(tab.state.hot_t, 0, 1)
		}
		if cx.win.focus_id == tab.id && cx.win.focus_via_keyboard && !eff_disabled {
			tab.flags += {.Draw_Border}
			tab.style.border_width = max(f32(1), cx.dpi_scale)
			tab.style.border_color = focus_ring_color(the, {})
		}
		mid := push_box(cx, {
			label       = "tab-label-row",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, SIZE_GROW},
			// MyGo's tab: (8, 12) padding around the label; the underline
			// row below keeps its own 2.
			padding     = opts.closeable ? [4]f32{12, 8, 8, 6} : [4]f32{12, 8, 12, 6},
			gap         = 6,
			align       = .Center,
			justify     = opts.closeable ? .Start : .Start,
		}, loc)
		if mid != nil {
			text_col := is_active ? the.colors.fg : color_mix(the.colors.fg_muted, the.colors.fg, hover)
			if eff_disabled {
				text_col = disabled_color(the, the.colors.fg)
			}
			_ = leaf(cx, {
				flags     = opts.closeable ? Box_Flags{.Draw_Text, .Text_Optical_Center} : Box_Flags{.Draw_Text},
				size_spec = {size_text(), size_text()},
				style     = {
					text_color    = text_col,
					font_size_dip = the.metrics.font_body,
					font_weight   = is_active ? 600 : 400,
				},
				text = text,
			}, loc)
			a11y_annotate(cx, .None, "", "")
			if opts.closeable {
				flex(cx)
			}
			close_id: Box_ID
			if opts.closeable {
				close_flags := Box_Flags{.Clickable}
				if eff_disabled {
					close_flags += {.Disabled}
				}
				close := push_box(cx, {
					label     = "tab-close",
					salt      = uintptr(i),
					size_spec = {size_fixed(14), size_fixed(14)},
					flags     = close_flags,
					align     = .Center,
					justify   = .Center,
				}, loc)
				if close != nil {
					a11y_annotate_id(cx, close.id, .Button, tr(cx, "Close tab"), "")
					close_id = close.id
				}
				icon_leaf(cx, .Close, 10, the.colors.fg_muted, loc)
				pop_box(cx)
			}
			rtl_mirror_children(cx, mid)
			pop_box(cx) // label row

			under_wrap := push_box(cx, {
				label       = "tab-underline-wrap",
				layout_axis = .Vertical,
				size_spec   = {SIZE_GROW, size_fixed(2)},
				// MyGo draws the active underline inset 6 DIP from the tab's
				// sides, on the tab's bottom edge; inactive tabs get no rule.
				padding     = is_active ? [4]f32{6, 0, 6, 0} : [4]f32{},
				justify     = .End,
			}, loc)
			if under_wrap != nil {
				if is_active {
					_ = leaf(cx, {
						label     = "tab-underline",
						size_spec = {SIZE_GROW, size_fixed(2)},
						flags     = {.Draw_Bg},
						style     = {
							bg_color     = the.colors.primary,
							corner_radii = {1, 1, 1, 1},
						},
					}, loc)
				}
				pop_box(cx)
			}

			if !eff_disabled {
				clicked := was_clicked(cx, tab.id) > 0
				closed := opts.closeable && was_clicked(cx, close_id) > 0
				if closed {
					res.closed = i
				} else if clicked {
					active^ = i
					cx.win.focus_id = tab.id
					res.clicked = i
				} else if !cx.input.consumed && cx.win.focus_id == tab.id {
					prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
					next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
					if palette_take_key(cx, prev_vk) {
						cx.win.focus_via_keyboard = true
						next_i := i > 0 ? i - 1 : n - 1
						focus_target = next_i
						active^ = next_i
						res.clicked = next_i
						mark_state_dirty(cx)
					} else if palette_take_key(cx, next_vk) {
						cx.win.focus_via_keyboard = true
						next_i := (i + 1) % n
						focus_target = next_i
						active^ = next_i
						res.clicked = next_i
						mark_state_dirty(cx)
					} else if palette_take_key(cx, VK_HOME) {
						cx.win.focus_via_keyboard = true
						focus_target = 0
						active^ = 0
						res.clicked = 0
						mark_state_dirty(cx)
					} else if palette_take_key(cx, VK_END) {
						cx.win.focus_via_keyboard = true
						last_i := n - 1
						focus_target = last_i
						active^ = last_i
						res.clicked = last_i
						mark_state_dirty(cx)
					} else if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) {
						cx.win.focus_via_keyboard = true
						active^ = i
						res.clicked = i
						mark_state_dirty(cx)
					}
				}
			}
		}
		a11y_annotate_id(cx, tab.id, .Tab, text, i == active^ ? tr(cx, "selected") : "")
		pop_box(cx) // tab
	}
	// MyGo draws no rule after the last tab: only the active tab's underline
	// exists, so the un-highlighted trail line stays off.
	if focus_target >= 0 && focus_target < len(tab_ids) && tab_ids[focus_target] != 0 {
		cx.win.focus_id = tab_ids[focus_target]
	}
	rtl_mirror_children(cx, strip)
	pop_box(cx) // strip
	return res
}

// ---------------------------------------------------------------- combobox

// Combo_State is the dropdown's open flag, owned by the caller so two combos
// on one screen never share a popup.
Combo_State :: struct {
	open: bool,
}

Combo_Options :: struct {
	width_dip:     f32, // 0 = 180 (or auto-fit >= min_width_dip when min_width_dip > 0)
	filled:        bool, // surface fill, no border (mygo's fields)
	height_dip:    f32, // 0 = control_h
	placeholder:   string,
	disabled:      bool,
	salt:          uintptr,
	min_width_dip: f32, // when > 0 and width_dip <= 0, auto-fits items with this minimum width
}

@(private)
combobox_auto_width :: proc(cx: ^Context, items: []string, placeholder: string, min_w: f32) -> f32 {
	the := cx.theme
	fs := (^odui_shape.Font_System)(cx.fs)
	dpi := max(cx.dpi_scale, 0.01)
	px := the.metrics.font_body * dpi
	max_text: f32 = 0
	measure :: proc(fs: ^odui_shape.Font_System, s: string, px, dpi: f32) -> f32 {
		if len(s) == 0 {
			return 0
		}
		if fs == nil {
			return f32(len(s)) * 8
		}
		return odui_shape.measure_text(fs, s, 0, px, dpi) / dpi
	}
	max_text = max(max_text, measure(fs, placeholder, px, dpi))
	for item in items {
		max_text = max(max_text, measure(fs, item, px, dpi))
	}
	// padding (10 + 8) + gap (6) + chevron (12) + slack (4) = 40
	return max(min_w, max_text + 40)
}

// combobox draws a select-style trigger with a popup list. It returns true on
// the frame the value changed; `value` is the selected item index (-1 = none).
// The popup is the M8 menu: arrows/Enter/Escape, scrim and focus restore come
// with it.
combobox :: proc(
	cx: ^Context,
	state: ^Combo_State,
	value: ^int,
	items: []string,
	opts: Combo_Options = {},
	loc := #caller_location,
) -> (changed: bool) {
	the := cx.theme
	if state == nil || value == nil {
		return false
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	selected := value^ >= 0 && value^ < len(items) ? items[value^] : ""
	placeholder := opts.placeholder != "" ? opts.placeholder : tr(cx, "Select…")
	text := selected != "" ? selected : placeholder
	width: f32
	if opts.width_dip > 0 {
		width = opts.width_dip
	} else if opts.min_width_dip > 0 {
		width = combobox_auto_width(cx, items, placeholder, opts.min_width_dip)
	} else {
		width = 180
	}
	base_bg := eff_disabled ? color_mix(the.colors.surface, the.colors.bg, 0.45) : the.colors.surface
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg}
	if !opts.filled {
		flags += {.Draw_Border}
	}
	if eff_disabled {
		flags += {.Disabled}
	}
	trigger := push_box(cx, {
		label       = "combobox",
		salt        = opts.salt,
		layout_axis = .Horizontal,
		size_spec   = {size_fixed(width), size_fixed(opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h)},
		padding     = {10, 0, 8, 0},
		gap         = 6,
		align       = .Center,
		flags       = flags,
		style       = {
			bg_color     = opts.filled ? the.colors.surface : base_bg,
			border_color = the.colors.border,
			border_width = opts.filled ? 0 : 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if trigger == nil {
		return false
	}
	if trigger.state != nil && !eff_disabled {
		hover := clamp(trigger.state.hot_t, 0, 1)
		active := clamp(trigger.state.active_t, 0, 1)
		c := color_mix(base_bg, the.colors.elevated, hover)
		c = color_mix(c, color_mix(the.colors.elevated, the.colors.fg, 0.06), active)
		trigger.style.bg_color = c
	}
	if cx.win.focus_id == trigger.id && cx.win.focus_via_keyboard && !eff_disabled {
		trigger.style.border_color = focus_ring_color(the, base_bg)
	}
	muted := selected == ""
	text_col := eff_disabled ? disabled_color(the, the.colors.fg) : (muted ? the.colors.fg_muted : the.colors.fg)
	body := push_box(cx, {
		label         = "combobox-value",
		size_spec     = {SIZE_GROW, SIZE_GROW},
		padding       = {0, 0, 0, 0},
		flags         = {.Draw_Text, .Clip},
		text_valign   = .Center,
		text_overflow = .Ellipsis,
		style         = {text_color = text_col, font_size_dip = the.metrics.font_body},
		text          = text,
	}, loc)
	if body != nil {
		a11y_annotate_id(cx, body.id, .None, "", "")
	}
	pop_box(cx) // value text
	icon_leaf(cx, .Chevron_Down, 12, eff_disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted, loc)
	if !eff_disabled {
		if was_clicked(cx, trigger.id) > 0 {
			state.open = !state.open
			cx.win.focus_id = trigger.id
		} else if !cx.input.consumed && cx.win.focus_id == trigger.id && !state.open &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) || palette_take_key(cx, VK_DOWN)) {
			cx.win.focus_via_keyboard = true
			state.open = true
		}
	}
	anchor := box_prev_rect(cx, trigger.id)
	rtl_mirror_children(cx, trigger)
	pop_box(cx) // trigger

	if state.open && !eff_disabled {
		if len(items) == 0 {
			state.open = false
		} else {
			entries := make([]Menu_Entry, len(items), context.temp_allocator)
			for text_item, i in items {
				entries[i] = Menu_Entry{label = text_item, id = i + 1, checked = i == value^}
			}
			res := menu_popup(cx, entries, anchor, opts.salt + 1, .Rect_Below, {0, 4}, width, false, loc)
			if res.picked {
				value^ = res.id - 1
				changed = true
				state.open = false
				mark_state_dirty(cx)
			}
			if res.dismissed {
				state.open = false
			}
		}
	}
	cur_sel := value^ >= 0 && value^ < len(items) ? items[value^] : ""
	cur_text := cur_sel != "" ? cur_sel : placeholder
	a11y_annotate_id(cx, trigger.id, .Button, cur_text, state.open ? tr(cx, "expanded") : tr(cx, "collapsed"))
	return changed
}

// ---------------------------------------------------------------- command palette

PALETTE_FILTER_CAP :: 64
PALETTE_MAX_MATCHES :: 256

Command :: struct {
	id:    int,
	title: string,
	hint:  string,
}

Palette_State :: struct {
	open:       bool,
	selected:   int,
	filter:     [PALETTE_FILTER_CAP]u8,
	filter_len: int,
}

Palette_Options :: struct {
	width_dip: f32,
	max_rows:  int,
	salt:      uintptr,
}

// palette_match is a case-insensitive (ASCII) substring test.
palette_match :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(haystack) {
		return false
	}
	for i in 0 ..= len(haystack) - len(needle) {
		ok := true
		for j in 0 ..< len(needle) {
			a := haystack[i + j]
			b := needle[j]
			if a >= 'A' && a <= 'Z' {
				a += 32
			}
			if b >= 'A' && b <= 'Z' {
				b += 32
			}
			if a != b {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

// palette_take_key removes the first unmodified chord with `vk` and reports it,
// so the palette consumes Enter/Escape/arrows before the dialog machinery does.
@(private)
palette_take_key :: proc(cx: ^Context, vk: u16) -> bool {
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != vk || chord.mods != {} {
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

VK_UP_ARROW :: u16(0x26)
VK_DOWN_ARROW :: u16(0x28)

// command_palette is a modal command launcher: filter input, arrow selection,
// Enter to run, Escape to close. Returns the chosen command id on the frame it
// is picked, 0 otherwise. The caller sets st.open to show it.
command_palette :: proc(
	cx: ^Context,
	st: ^Palette_State,
	commands: []Command,
	opts: Palette_Options = {},
	loc := #caller_location,
) -> (chosen: int) {
	the := cx.theme
	if st == nil || !st.open {
		return 0
	}
	width := opts.width_dip > 0 ? opts.width_dip : 520
	max_rows := opts.max_rows > 0 ? opts.max_rows : 8

	// Filter first: keyboard actions and the list both need the matches.
	matches: [PALETTE_MAX_MATCHES]int
	match_count := 0
	query := string(st.filter[:clamp(st.filter_len, 0, PALETTE_FILTER_CAP)])
	for command, i in commands {
		if match_count >= PALETTE_MAX_MATCHES {
			break
		}
		if palette_match(command.title, query) {
			matches[match_count] = i
			match_count += 1
		}
	}
	if match_count > 0 {
		st.selected = clamp(st.selected, 0, match_count - 1)
	} else {
		st.selected = 0
	}

	close := false
	up := palette_take_key(cx, VK_UP_ARROW)
	down := palette_take_key(cx, VK_DOWN_ARROW)
	enter := palette_take_key(cx, VK_RETURN)
	escape := palette_take_key(cx, VK_ESCAPE)
	if up {
		st.selected = (st.selected - 1 + match_count) % max(match_count, 1)
	}
	if down {
		st.selected = (st.selected + 1) % max(match_count, 1)
	}
	if enter && match_count > 0 {
		chosen = commands[matches[st.selected]].id
		close = true
	}
	if escape || (enter && match_count == 0) {
		close = true
	}

	d := dialog_begin(cx, "", width, true, false, loc)
	if d.popup.id == 0 {
		return chosen
	}
	a11y_annotate_id(cx, d.popup.id, .Dialog, tr(cx, "Command Palette"), "")
	if d.close {
		close = true
	}
	// The dialog card is sized by its children: a grow height contributes zero,
	// so the palette stack must be children-sum (input + list) to be visible.
	boxed := push_box(cx, {
		label       = "palette",
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = the.metrics.space_sm,
		padding     = {the.metrics.space_md, the.metrics.space_md, the.metrics.space_md, the.metrics.space_md},
	}, loc)
	_ = boxed
	res := text_input(cx, string(st.filter[:clamp(st.filter_len, 0, PALETTE_FILTER_CAP)]), "palette-query", opts.salt,
		width - 4 * the.metrics.space_md, tr(cx, "Type a command…"), false, "", false, 0, false, 0, loc)
	// Focus the field when the palette opens (and whenever the popup root still
	// owns focus): the popup grabs focus for itself, so nothing else would.
	if res.id != 0 && (d.popup.first || cx.win.focus_id == d.popup.id) {
		cx.win.focus_id = res.id
	}
	// Track the field every frame: a field can be edited without `changed`
	// firing (same-length replacement), and the stale filter would then be
	// written back on the next frame.
	if len(res.buffer) != st.filter_len {
		st.filter_len = min(len(res.buffer), PALETTE_FILTER_CAP)
		if st.filter_len > 0 {
			copy(st.filter[:st.filter_len], res.buffer[:st.filter_len])
		}
		st.selected = 0
	}
	rows := min(match_count, max_rows)
	if match_count > 0 {
		PALETTE_ROW_H :: f32(28)
		view := push_vlist(cx, match_count, PALETTE_ROW_H, 2, opts.salt + 3, false, .None, false, false, {}, {SIZE_GROW, size_fixed(f32(rows) * PALETTE_ROW_H)}, loc)
		// Keep the highlighted row inside the visible window: the list is a
		// fixed-height viewport and the selection can walk past its edge.
		sel := clamp(st.selected, 0, match_count - 1)
		if sel < view.first {
			scroll_set(cx, view.scroll.handle, f32(sel) * view.row_height)
		} else if sel >= view.first + rows {
			scroll_set(cx, view.scroll.handle, f32(sel - rows + 1) * view.row_height)
		}
		// The window comes from last frame's offset; a shrinking match count can
		// leave `first` past the end for one frame.
		view.count = min(view.count, max(0, match_count - view.first))
		for i in 0 ..< view.count {
			row := view.first + i
			command := commands[matches[row]]
			row_box := push_box(cx, {
				label       = "palette-row",
				salt        = uintptr(row),
				layout_axis = .Horizontal,
				size_spec   = {SIZE_GROW, size_fixed(PALETTE_ROW_H)},
				padding     = {8, 0, 8, 0},
				align       = .Center,
				flags       = {.Clickable, .Draw_Bg, .Clip},
				style       = {bg_color = row == st.selected ? the.colors.selection : [4]f32{}},
			}, loc)
			_ = row_box
			_ = label(cx, command.title, .Body)
			a11y_annotate(cx, .None, "", "")
			leaf(cx, {size_spec = {size_grow(1), size_fixed(0)}}, loc)
			if command.hint != "" {
				_ = label(cx, command.hint, .Caption)
			}
			if was_clicked(cx, row_box.id) > 0 {
				st.selected = row
				chosen = command.id
				close = true
			}
			a11y_annotate_id(cx, row_box.id, .List_Item, command.title, row == st.selected ? tr(cx, "selected") : "")
			rtl_mirror_children(cx, row_box)
			pop_box(cx) // row
		}
		pop_vlist(cx, view, loc)
	} else {
		_ = label(cx, tr(cx, "No matching commands"), .Muted)
	}
	pop_box(cx) // palette
	// Mark the popup closed before popup_end so it restores focus and resets
	// popup_seen; otherwise focus stays on the dead popup id.
	if close {
		d.popup.open = false
	}
	dialog_end(cx, d)
	if close {
		st.open = false
		st.selected = 0
	}
	return chosen
}

// ---------------------------------------------------------------- misc helpers

// Palette filter editing helper for hosts that pre-fill the query.
palette_set_query :: proc(st: ^Palette_State, text: string) {
	if st == nil {
		return
	}
	st.filter_len = min(len(text), PALETTE_FILTER_CAP)
	if st.filter_len > 0 {
		copy(st.filter[:st.filter_len], text[:st.filter_len])
	}
	st.selected = 0
}
