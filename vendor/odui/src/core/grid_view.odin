package odui_core

import "core:fmt"

// §18 (M13.9): the grid view — a virtualized grid of equal cells (thumbnail
// grids: series, documents, photos).
//
// Only the rows inside the scroll window are built, and inside each row only
// the cells the row's width holds. Cells are painted by the caller's callback,
// which receives the cell index and its rect (DIP, relative to the row's
// top-left) and pushes whatever it likes — an `image_leaf`, a `label`, a
// selection tint.
//
// The column count follows the view's width (previous frame, then the caller's
// `width_dip`, then the window estimate), so resizing reflows without the caller
// computing anything.

Grid_Cell_Proc :: #type proc(cx: ^Context, index: int, rect: [4]f32, data: rawptr)

// Grid_Label_Proc returns the name of cell `index` (mygo's GridState.Label):
// the text assistive technology reads, and what the caller's type-ahead
// searches.
Grid_Label_Proc :: #type proc(index: int) -> string

// Grid_Options configures grid_view.
Grid_Options :: struct {
	width_dip:   f32, // 0 = the grid's previous-frame width, then the window estimate
	cell_w:      f32, // 0 = 116
	cell_h:      f32, // 0 = cell_w + 30 (thumbnail + caption)
	gap:         f32, // 0 = 8
	padding_dip: f32, // 0 = 8, on all four sides
	salt:        uintptr,
	size_spec:   [2]Size_Spec, // zero = {grow, grow}
	label:       Grid_Label_Proc, // nil = each cell is named "item N"
	// scroll_to_cell reveals that cell's row as little as shows it (mygo's
	// GridState.ScrollIntoView), 1-based so zero means none. The window the
	// frame builds is not the revealed one; the request repaints, so the
	// reveal lands on the next frame.
	scroll_to_cell: int,
}

// Grid_Result reports one frame of grid_view.
Grid_Result :: struct {
	clicked:        int, // -1
	double_clicked: int, // -1
	columns:        int, // columns the current width holds
	rows:           int, // ceil(count / columns)
	built:          int, // cells built this frame (the visible slice)
}

// grid_view draws a virtualized grid of `count` equal cells with `selected`
// highlighted (-1 = none).
grid_view :: proc(
	cx: ^Context,
	count: int,
	selected: int,
	cell: Grid_Cell_Proc,
	data: rawptr,
	opts: Grid_Options = {},
	loc := #caller_location,
) -> (res: Grid_Result) {
	the := cx.theme
	res.clicked = -1
	res.double_clicked = -1
	if count <= 0 {
		return
	}
	cell_w := opts.cell_w > 0 ? opts.cell_w : 116
	cell_h := opts.cell_h > 0 ? opts.cell_h : cell_w + 30
	gap := opts.gap > 0 ? opts.gap : 8
	pad := opts.padding_dip > 0 ? opts.padding_dip : 8
	spec := opts.size_spec
	if spec[0].kind == .Fixed && spec[0].value == 0 && spec[1].kind == .Fixed && spec[1].value == 0 {
		spec = {SIZE_GROW, SIZE_GROW}
	}
	grid := push_box(cx, {
		label       = "grid-view",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = spec,
		flags       = {.Draw_Bg, .Clip},
		style       = {bg_color = the.colors.bg},
	}, loc)
	if grid == nil {
		return
	}
	a11y_annotate(cx, .Grid, "grid", "")
	total_dip := opts.width_dip
	if total_dip <= 0 {
		prev := box_prev_rect(cx, grid.id)
		if prev[2] > prev[0] {
			total_dip = (prev[2] - prev[0]) / max(cx.dpi_scale, 0.01)
		} else {
			total_dip = f32(cx.win.physical_size[0]) / max(cx.dpi_scale, 0.01) - 2 * the.metrics.space_md
		}
	}
	inner := max(cell_w, total_dip)
	// mygo's GridView: the columns that fit (width+gap)/(minWidth+gap), the
	// cells sharing the width, and a gap/2 padding above and below each row.
	cols := max(1, int((inner + gap) / (cell_w + gap)))
	res.columns = cols
	res.rows = (count + cols - 1) / cols
	a11y_annotate_grid(cx, res.rows, cols)

	view := push_vlist(cx, res.rows, cell_h + gap, 1, opts.salt + 3, true, .Auto, true, false, {0, gap * 0.5, 0, gap * 0.5}, {SIZE_GROW, SIZE_GROW}, loc)
	if opts.scroll_to_cell > 0 && opts.scroll_to_cell <= count {
		vlist_scroll_to_row(cx, view, (opts.scroll_to_cell - 1) / cols)
	}
	view.count = min(view.count, max(0, res.rows - view.first))
	for i in 0 ..< view.count {
		row := view.first + i
		row_box := push_box(cx, {
			label       = "grid-row",
			salt        = uintptr(row),
			layout_axis = .Horizontal,
			// The row reserves the gap under it, as the virtual extent does;
			// the cells themselves stay cell_h tall (mygo's GridView pitch).
			size_spec   = {SIZE_GROW, size_fixed(cell_h + gap)},
			gap         = gap,
			align       = .Start,
			flags       = {.Clip},
		}, loc)
		if row_box == nil {
			continue
		}
		for c in 0 ..< cols {
			index := row * cols + c
			if index >= count {
				break
			}
			item := push_box(cx, {
				label       = "grid-cell",
				salt        = uintptr(index),
				layout_axis = .Vertical,
				size_spec   = {SIZE_GROW, size_fixed(cell_h)},
				flags       = {.Clickable, .Draw_Bg, .Clip},
				style       = {
					bg_color     = index == selected ? the.colors.selection : [4]f32{},
					corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
				},
			}, loc)
			if item == nil {
				continue
			}
			if opts.label != nil {
				a11y_annotate(cx, .Image, opts.label(index), "")
			} else {
				a11y_annotate(cx, .Image, fmt.tprintf("item %d", index + 1), "")
			}
			if index != selected {
				// The pointer's hot id is the innermost hit box, so a cell that
				// pushes a clickable child (a drag source, a button) never holds
				// it: while a child owns the pointer the cell still counts as
				// hovered, as mygo's ancestor Hovered() does.
				hover := item.state != nil ? clamp(item.state.hot_t, 0, 1) : 0
				if cx.win.hot_id != item.id && cx.input.mouse_pos_valid && box_pointer_contains(cx, item, cx.input.mouse_pos) {
					hover = 1
				}
				if hover > 0 {
					item.style.bg_color = color_mix(the.colors.surface, the.colors.elevated, hover)
				}
			}
			if cell != nil {
				cell_x := f32(c) * (cell_w + gap)
				cell(cx, index, {cell_x, 0, cell_x + cell_w, cell_h}, data)
			}
			clicks := was_clicked(cx, item.id)
			if clicks > 0 {
				res.clicked = index
				if clicks >= 2 {
					res.double_clicked = index
				}
			}
			res.built += 1
			pop_box(cx) // cell
		}
		pop_box(cx) // row
	}
	pop_vlist(cx, view, loc)
	pop_box(cx) // grid
	return
}
