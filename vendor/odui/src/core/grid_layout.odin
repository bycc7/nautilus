package odui_core

import odui_base "odui:base"

// A CSS-grid style layout on the flow engine: column tracks of fixed or
// flexing width, with items placed row-major that may span columns and rows.
// It is NOT virtualized — every item is built every frame — so it is for
// dashboards, toolbars and form grids of up to a few hundred items; a huge,
// uniform, scrolling set uses grid_view.
//
// The widget computes every cell rect first, then maps the grid onto the flow
// tree with no floating box and no post-layout pass:
//
//	grid  vertical; .Clickable only so its rect is cached (see below)
//	  row  horizontal, row_h high, gap = opts.gap, align = .Start
//	    item | empty leaf, one per column before the next item
//
// A row_span item is a box taller than its row that hangs down from the row's
// top. That is safe because auto-placement never lets two items share a cell:
// every row built after a spanning item leaves the cells it reserved empty, so
// nothing is drawn over a spanning item and it is drawn over nothing later.
//
// Track widths come from the grid's previous-frame rect (box_prev_rect), the
// way table and grid_view measure. The grid box carries .Clickable ONLY so
// push_box gives it cache state, which is what publishes prev_rect — the same
// trick the charts use. As with a chart, that makes it a hit target: a press
// on a non-clickable item lands on the grid and the pointer is a hand there.
// Pass width_dip when the width is known and the grid is right from frame 1.

GRID_MAX_COLUMNS :: 32 // column offsets live in one stack array (the table's bound)
GRID_ROW_H_DIP   :: f32(32)
GRID_GAP_DIP     :: f32(8)

// Grid_Track is one column. fixed_dip > 0 fixes its width; otherwise it shares
// the width the fixed tracks leave by flex (weight 1 when 0).
Grid_Track :: struct {
	fixed_dip: f32,
	flex:      f32,
}

// Grid_Item is one item's footprint.
Grid_Item :: struct {
	col_span: u8, // columns covered; 0 = 1; wider than the grid = the whole row
	row_span: u8, // rows covered; 0 = 1. The cells below the item are reserved
}

// Grid_Layout_Options configures grid_layout.
Grid_Layout_Options :: struct {
	width_dip: f32, // 0 = the grid's previous-frame width, then the window estimate
	row_h_dip: f32, // 0 = 32
	gap:       f32, // 0 = 8
	salt:      uintptr,
	size_spec: [2]Size_Spec, // zero = {grow, fit}: the parent's width, the rows' height
}

// Grid_Layout_Result reports one frame of grid_layout.
Grid_Layout_Result :: struct {
	columns:   int, // len(columns)
	rows:      int, // rows the items occupy
	placed:    int, // items built this frame
	grid_rect: [4]f32, // the grid box's previous-frame rect in window DIP; zero on the first frame
}

// grid_layout places `items` on `columns` tracks, row-major: an item takes the
// first run of col_span free columns at or after the cursor in the current row
// and wraps to the next row when that row has no such run left (the cursor
// never goes back); row_span reserves the cells below it.
//
// `cell` runs inside each item's box — an open vertical flow container of
// exactly `rect` (DIP, relative to the grid's top-left). It builds the item's
// children and must not pop the box.
grid_layout :: proc(
	cx: ^Context,
	columns: []Grid_Track,
	items: []Grid_Item,
	cell: Grid_Cell_Proc,
	data: rawptr,
	opts: Grid_Layout_Options = {},
	loc := #caller_location,
) -> (res: Grid_Layout_Result) {
	the := cx.theme
	if len(columns) == 0 || len(columns) > GRID_MAX_COLUMNS {
		return
	}
	n := len(columns)
	res.columns = n
	if len(items) == 0 {
		return
	}
	scale := max(cx.dpi_scale, 0.01)
	row_h := opts.row_h_dip > 0 ? opts.row_h_dip : GRID_ROW_H_DIP
	gap := opts.gap > 0 ? opts.gap : GRID_GAP_DIP
	row_h_px := odui_base.dip_to_px(row_h, scale)
	gap_px := odui_base.dip_to_px(gap, scale)

	spec := opts.size_spec
	if spec[0].kind == .Fixed && spec[0].value == 0 && spec[1].kind == .Fixed && spec[1].value == 0 {
		// grow: the parent's width. fit: Children_Sum measures exactly the rows
		// and their gaps, since every row is a fixed-height child.
		spec = {SIZE_GROW, SIZE_CHILDREN}
	}
	grid := push_box(cx, {
		label       = "grid-layout",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = spec,
		gap         = gap,
		flags       = {.Clickable, .Clip},
	}, loc)
	if grid == nil {
		return
	}
	a11y_annotate(cx, .List, "grid", "")

	prev := box_prev_rect(cx, grid.id)
	res.grid_rect = {prev[0] / scale, prev[1] / scale, prev[2] / scale, prev[3] / scale}
	total_px := opts.width_dip > 0 ? odui_base.dip_to_px(opts.width_dip, scale) : 0
	if total_px <= 0 {
		if prev[2] > prev[0] {
			total_px = prev[2] - prev[0]
		} else {
			total_px = f32(cx.win.physical_size[0]) - odui_base.dip_to_px(2 * the.metrics.space_md, scale)
		}
	}
	// Column start offsets in physical px; x[n] sits one gap past the last one.
	x: [GRID_MAX_COLUMNS + 1]f32
	grid_track_offsets(columns, max(0, total_px), gap_px, scale, x[:])

	// Sparse row-major placement. `blocked[c]` is the first row column c is free
	// in again, which is how a row_span item holds the cells below it.
	blocked: [GRID_MAX_COLUMNS]int
	row := 0
	cursor := 0
	row_box: ^Box
	rows_needed := 0
	for item, index in items {
		span_c := clamp(int(item.col_span), 1, n)
		span_r := max(int(item.row_span), 1)
		next_row, c := grid_place(blocked[:], n, row, cursor, span_c)
		if row_box == nil {
			// The previous item ended its row exactly; this row still needs its box.
			row_box = grid_row(cx, row, row_h, gap, loc)
		}
		// Close each row the item skipped. A row nothing starts in still gets a
		// box, or the rows below it would move up under the item that reserved them.
		for row < next_row && row_box != nil {
			pop_box(cx)
			row += 1
			cursor = 0
			row_box = grid_row(cx, row, row_h, gap, loc)
		}
		if row_box == nil {
			break // the frame arena is exhausted: stop building
		}
		// Columns before the item that no item starts in stay empty leaves, so
		// the item lands on its column. Trailing ones need none: nothing follows.
		for k in cursor ..< c {
			_ = leaf(cx, {
				label     = "grid-empty",
				size_spec = {size_fixed((x[k + 1] - gap_px - x[k]) / scale), size_fixed(row_h)},
			}, loc)
		}
		y_px := f32(row) * (row_h_px + gap_px)
		w_px := x[c + span_c] - gap_px - x[c]
		h_px := f32(span_r) * row_h_px + f32(span_r - 1) * gap_px
		rect := [4]f32{x[c] / scale, y_px / scale, (x[c] + w_px) / scale, (y_px + h_px) / scale}
		item_box := push_box(cx, {
			label       = "grid-item",
			salt        = uintptr(index) + 1,
			layout_axis = .Vertical,
			size_spec   = {size_fixed(w_px / scale), size_fixed(h_px / scale)},
			flags       = {.Clip},
		}, loc)
		if item_box != nil {
			if cell != nil {
				cell(cx, index, rect, data)
			}
			pop_box(cx)
			res.placed += 1
		}
		for k in c ..< c + span_c {
			blocked[k] = row + span_r
		}
		rows_needed = max(rows_needed, row + span_r)
		cursor = c + span_c
		if cursor >= n {
			pop_box(cx)
			row += 1
			cursor = 0
			row_box = nil
		}
	}
	if row_box != nil {
		pop_box(cx)
		row += 1 // the closed row was `row`; unbuilt rows start after it
	}
	// A row only a row_span item reserves still gets its box: without it the
	// grid would be shorter than that item and clip it.
	for ; row < rows_needed; row += 1 {
		if rb := grid_row(cx, row, row_h, gap, loc); rb != nil {
			pop_box(cx)
		} else {
			break
		}
	}
	res.rows = max(rows_needed, row)
	pop_box(cx) // grid
	return
}

// grid_row pushes one grid row: the full width, row_h high. Items are left
// aligned at the top (align = .Start), so a row_span item, whose box is taller
// than the row, hangs down from the row's top instead of being centred on it.
@(private)
grid_row :: proc(cx: ^Context, row: int, row_h, gap: f32, loc := #caller_location) -> ^Box {
	return push_box(cx, {
		label       = "grid-row",
		salt        = uintptr(row) + 1,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(row_h)},
		gap         = gap,
		align       = .Start,
	}, loc)
}

// grid_place runs the placement cursor: the first row at or after `row` that
// has `span` consecutive free columns at or after `from` (from column 0 once it
// has left `row`), and the column the run starts at.
@(private)
grid_place :: proc(blocked: []int, n, row, from, span: int) -> (at_row, col: int) {
	r := row
	f := from
	for {
		for c := f; c + span <= n; c += 1 {
			free := true
			for k in c ..< c + span {
				if blocked[k] > r {
					free = false
					break
				}
			}
			if free {
				return r, c
			}
		}
		// No run left in this row: the next row is scanned from column 0.
		r += 1
		f = 0
	}
}

// grid_track_offsets writes each column's start (physical px) into out[0 .. n)
// and out[n] one gap past the last column. Fixed tracks keep their width; the
// flex tracks share what is left by weight. Each flex track ends on a whole
// pixel (its ideal end edge, rounded), so the tracks fill the free width
// exactly and every row puts a column edge on the same pixel whatever it holds.
@(private)
grid_track_offsets :: proc(columns: []Grid_Track, total_px, gap_px, scale: f32, out: []f32) {
	n := min(len(columns), len(out) - 1)
	fixed: f32
	weight: f32
	for t in columns[:n] {
		if t.fixed_dip > 0 {
			fixed += odui_base.dip_to_px(t.fixed_dip, scale)
		} else {
			weight += t.flex > 0 ? t.flex : 1
		}
	}
	free := max(0, total_px - fixed - gap_px * f32(max(n - 1, 0)))
	share: f32 // ideal width the flex tracks up to and including this one take
	fill: f32  // snapped width already handed to the flex tracks before it
	x: f32
	for t, k in columns[:n] {
		w: f32
		if t.fixed_dip > 0 {
			w = odui_base.dip_to_px(t.fixed_dip, scale)
		} else {
			share += free * (t.flex > 0 ? t.flex : 1) / weight
			end := f32(i32(share + 0.5))
			w = max(0, end - fill)
			fill = end
		}
		out[k] = x
		x += w + gap_px
	}
	out[n] = x
}
