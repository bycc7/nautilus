package odui_core

// §4 (M8): the public scroll container.
//
//     v := push_scroll(cx, axis = .Vertical)
//     // … build children with ordinary push_box/leaf/widgets …
//     pop_box(cx)
//
// The viewport box carries {.Scrollable, .Clip} (+ .Focusable when focusable).
// The returned Scroll_View reports last frame's published numbers, which is what
// virtualization needs during the build pass.

import odui_base "odui:base"

Scrollbar_Mode :: enum u8 { None, Auto }

// Navigation keys used by scroll_keyboard_nav. VK_HOME/VK_END/VK_LEFT/VK_RIGHT
// already live next to the text-input constants in widgets.odin.
VK_PRIOR :: 0x21 // PageUp
VK_NEXT :: 0x22 // PageDown
VK_UP :: 0x26
VK_DOWN :: 0x28

Scroll_Handle :: struct {
	id: Box_ID,
	// Inner padding cached at push (physical px: left, top, right, bottom),
	// used to derive per-axis viewports and content coordinates. Zero on
	// hand-built handles.
	pad: [4]f32,
}

Scroll_View :: struct {
	handle:               Scroll_Handle,
	offset, target, max, viewport: f32, // physical px, along the scroll axis
}

// SCROLL_AXIS_BOTH is the cached scroll_axis value for a two-axis container.
// Axis2 only names the primary flow axis; scroll state uses 2 to mean that
// both axes are live. Pass 4 publishes it and every reader branches on it.
SCROLL_AXIS_BOTH :: u8(2)

// Scroll_Both_View reports last frame's published numbers for both axes.
// Index 0 is x, 1 is y. `viewport` is the inner extent per axis.
Scroll_Both_View :: struct {
	handle:               Scroll_Handle,
	offset, target, max: [2]f32,
	viewport:            [2]f32,
}

push_scroll :: proc(
	cx: ^Context,
	salt: uintptr = 0,
	axis: Axis2 = .Vertical,
	padding: [4]f32 = {0, 0, 0, 0}, // DIP
	size_spec: [2]Size_Spec = {SIZE_GROW, SIZE_GROW},
	smooth: bool = true,
	scrollbar: Scrollbar_Mode = .Auto,
	scrollbar_insets: [4]f32 = {}, // DIP: left, top, right, bottom
	focusable: bool = false,
	reveal_focus: bool = true,
	loc := #caller_location,
) -> Scroll_View {
	flags := Box_Flags{.Scrollable, .Clip}
	if focusable {
		flags += {.Focusable}
	}
	b := push_box(cx, {
		label            = "scroll",
		salt             = salt,
		flags            = flags,
		layout_axis      = axis,
		size_spec        = size_spec,
		padding          = padding,
		scrollbar        = scrollbar == .Auto,
		scrollbar_insets = scrollbar_insets,
		scroll_instant   = !smooth,
	}, loc)
	if b == nil {
		return {}
	}
	a11y_annotate_id(cx, b.id, .Scroll, "", "")
	view := scroll_view(cx, Scroll_Handle{id = b.id})
	if focusable && cx.win.focus_id == b.id {
		scroll_keyboard_nav(cx, b, view)
	}
	if reveal_focus {
		scroll_reveal_focus(cx, b, view)
	}
	return view
}

// scroll_view reads one container's cached scroll numbers. Safe before the
// container is built this frame: it only touches the cross-frame cache.
scroll_view :: proc(cx: ^Context, h: Scroll_Handle) -> Scroll_View {
	if h.id == 0 {
		return {}
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	ax := int(st.scroll_axis)
	if ax > 1 {
		// A two-axis container has no single view; report its primary (y) axis.
		ax = 1
	}
	return Scroll_View{
		handle   = h,
		offset   = st.scroll_offset[ax],
		target   = st.target_scroll[ax],
		max      = st.scroll_max[ax],
		viewport = st.scroll_viewport,
	}
}

// scroll_set jumps a container to `offset` (clamped). It also lands the offset
// immediately, so callers that compute geometry right after see the new place.
scroll_set :: proc(cx: ^Context, h: Scroll_Handle, offset: f32) {
	if h.id == 0 {
		return
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	ax := int(st.scroll_axis)
	if ax > 1 {
		ax = 1 // scroll_set is a one-axis call; two-axis callers use scroll_both_set
	}
	target := clamp(offset, 0, st.scroll_max[ax])
	st.target_scroll[ax] = target
	st.scroll_offset[ax] = target
	request_frame_in(cx, 1.0 / 120.0)
}

scroll_to_end :: proc(cx: ^Context, h: Scroll_Handle) {
	scroll_set(cx, h, f32(1e9))
}

// scroll_reveal brings a child of the container into view with an 8 DIP margin,
// moving as little as possible.
scroll_reveal :: proc(cx: ^Context, h: Scroll_Handle, child: Box_ID) {
	if h.id == 0 || child == 0 || child == h.id {
		return
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	ch := cache_get(&cx.win.box_cache, child, cx.win.frame_index)
	ax := int(st.scroll_axis)
	if ax > 1 {
		ax = 1 // primary axis; two-axis callers use scroll_both_reveal
	}
	margin := odui_base.dip_to_px(8, cx.dpi_scale)
	content_top := ch.prev_rect[ax] - st.prev_rect[ax] + st.scroll_offset[ax]
	content_end := content_top + (ch.prev_rect[ax + 2] - ch.prev_rect[ax])
	off := st.scroll_offset[ax]
	if content_end + margin > off + st.scroll_viewport {
		off = content_end + margin - st.scroll_viewport
	}
	if content_top - margin < off {
		off = content_top - margin
	}
	scroll_set(cx, h, off)
}

// push_scroll_both opens one container that scrolls on both axes. Children
// flow along `axis` (the primary axis); the cross axis keeps each child's
// intrinsic extent, so a wide row overflows sideways instead of being clamped
// to the viewport. Each axis is clamped independently in Pass 4.
push_scroll_both :: proc(
	cx: ^Context,
	salt: uintptr = 0,
	axis: Axis2 = .Vertical,
	padding: [4]f32 = {0, 0, 0, 0}, // DIP
	size_spec: [2]Size_Spec = {SIZE_GROW, SIZE_GROW},
	smooth: bool = true,
	scrollbar: Scrollbar_Mode = .Auto,
	focusable: bool = false,
	reveal_focus: bool = true,
	loc := #caller_location,
) -> Scroll_Both_View {
	flags := Box_Flags{.Scrollable, .Clip}
	if focusable {
		flags += {.Focusable}
	}
	b := push_box(cx, {
		label          = "scroll-both",
		salt           = salt,
		flags          = flags,
		layout_axis    = axis,
		size_spec      = size_spec,
		padding        = padding,
		scrollbar      = scrollbar == .Auto,
		scroll_instant = !smooth,
	}, loc)
	if b == nil {
		return {}
	}
	// Pass 4 normally derives scroll_axis from layout_axis. Publishing the
	// two-axis marker here makes the first frame both-axis, and keeps the
	// animations that already ran at push time on the same mode next frame.
	if st := b.state; st != nil {
		st.scroll_axis = SCROLL_AXIS_BOTH
	}
	a11y_annotate_id(cx, b.id, .Scroll, "", "")
	h := Scroll_Handle{
		id  = b.id,
		pad = {content_lo(b, 0), content_lo(b, 1), content_hi(b, 0), content_hi(b, 1)},
	}
	view := scroll_both_view(cx, h)
	if focusable && cx.win.focus_id == b.id {
		scroll_both_keyboard_nav(cx, b, view)
	}
	if reveal_focus {
		scroll_both_reveal_focus(cx, b, h)
	}
	return view
}

// scroll_both_view reads a two-axis container's cached numbers. Like
// scroll_view it reports last frame's published values, so it is safe to call
// before the container is built this frame.
scroll_both_view :: proc(cx: ^Context, h: Scroll_Handle) -> Scroll_Both_View {
	if h.id == 0 {
		return {}
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	view := Scroll_Both_View{handle = h}
	for ax in 0 ..< 2 {
		view.offset[ax] = st.scroll_offset[ax]
		view.target[ax] = st.target_scroll[ax]
		view.max[ax] = st.scroll_max[ax]
	}
	view.viewport = [2]f32{
		max(0, (st.prev_rect[2] - st.prev_rect[0]) - h.pad[0] - h.pad[2]),
		max(0, (st.prev_rect[3] - st.prev_rect[1]) - h.pad[1] - h.pad[3]),
	}
	return view
}

// scroll_both_set jumps both axes to `offset` (each clamped independently) and
// lands them immediately, matching scroll_set.
scroll_both_set :: proc(cx: ^Context, h: Scroll_Handle, offset: [2]f32) {
	if h.id == 0 {
		return
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	for ax in 0 ..< 2 {
		target := clamp(offset[ax], 0, st.scroll_max[ax])
		st.target_scroll[ax] = target
		st.scroll_offset[ax] = target
	}
	request_frame_in(cx, 1.0 / 120.0)
}

scroll_both_to_end :: proc(cx: ^Context, h: Scroll_Handle) {
	scroll_both_set(cx, h, {f32(1e9), f32(1e9)})
}

// scroll_both_reveal brings a child into view with an 8 DIP margin on both
// axes, moving each axis as little as possible.
scroll_both_reveal :: proc(cx: ^Context, h: Scroll_Handle, child: Box_ID) {
	if h.id == 0 || child == 0 || child == h.id {
		return
	}
	st := cache_get(&cx.win.box_cache, h.id, cx.win.frame_index)
	if st.scroll_axis != SCROLL_AXIS_BOTH {
		scroll_reveal(cx, h, child)
		return
	}
	ch := cache_get(&cx.win.box_cache, child, cx.win.frame_index)
	margin := odui_base.dip_to_px(8, cx.dpi_scale)
	viewport := [2]f32{
		max(0, (st.prev_rect[2] - st.prev_rect[0]) - h.pad[0] - h.pad[2]),
		max(0, (st.prev_rect[3] - st.prev_rect[1]) - h.pad[1] - h.pad[3]),
	}
	moved := false
	for ax in 0 ..< 2 {
		if viewport[ax] <= 0 {
			continue
		}
		pad_start := h.pad[ax]
		content_top := ch.prev_rect[ax] - st.prev_rect[ax] + st.scroll_offset[ax] - pad_start
		content_end := content_top + (ch.prev_rect[ax + 2] - ch.prev_rect[ax])
		off := st.scroll_offset[ax]
		if content_end + margin > off + viewport[ax] {
			off = content_end + margin - viewport[ax]
		}
		if content_top - margin < off {
			off = content_top - margin
		}
		off = clamp(off, 0, st.scroll_max[ax])
		if off != st.target_scroll[ax] {
			moved = true
		}
		st.target_scroll[ax] = off
		st.scroll_offset[ax] = off
	}
	if moved {
		request_frame_in(cx, 1.0 / 120.0)
	}
}

// VList_View is the visible window of an equal-height virtual list. `first_y`
// is the content-space y of the first built row; `total_h` is the full content
// height the spacers reconstruct, so the scrollbar math stays exact.
VList_View :: struct {
	scroll:              Scroll_View,
	first, count:        int,
	first_y, row_height, total_h: f32, // physical px
}

// push_vlist renders only the visible slice of a huge equal-height list. Build
// the rows for [first, first+count) with ordinary calls (pass `salt = row` or a
// business key so IDs stay stable while the window slides), then call pop_vlist.
push_vlist :: proc(
	cx: ^Context,
	row_count: int,
	row_height: f32, // DIP
	overscan: int = 4,
	salt: uintptr = 0,
	smooth: bool = true,
	scrollbar: Scrollbar_Mode = .Auto,
	focusable: bool = false,
	reveal_focus: bool = false,
	padding: [4]f32 = {0, 0, 0, 0},
	size_spec: [2]Size_Spec = {SIZE_GROW, SIZE_GROW},
	loc := #caller_location,
) -> VList_View {
	row_h := odui_base.dip_to_px(row_height, cx.dpi_scale)
	sc := push_scroll(
		cx,
		salt         = salt,
		axis         = .Vertical,
		padding      = padding,
		size_spec    = size_spec,
		smooth       = smooth,
		scrollbar    = scrollbar,
		focusable    = focusable,
		reveal_focus = reveal_focus,
		loc          = loc,
	)
	view := VList_View{
		scroll     = sc,
		row_height = row_h,
		total_h    = f32(max(row_count, 0)) * row_h,
	}
	a11y_annotate_id(cx, view.scroll.handle.id, .List, "", "")
	if row_count <= 0 || row_h <= 0 {
		return view
	}
	offset := sc.offset
	vp := sc.viewport
	if vp <= 0 && size_spec[1].kind == .Fixed && size_spec[1].value > 0 {
		vp = odui_base.dip_to_px(size_spec[1].value, cx.dpi_scale)
	}
	first := max(0, int(offset / row_h) - max(overscan, 0))
	visible_end := int((offset + vp + row_h - 1) / row_h)
	if vp <= 0 {
		visible_end = first + 1
	}
	last := min(row_count - 1, visible_end - 1 + max(overscan, 0))
	if last < first {
		last = first
	}
	view.first = first
	view.count = last - first + 1
	view.first_y = f32(first) * row_h
	dpi := max(cx.dpi_scale, 0.01)
	if view.first_y > 0 {
		leaf(cx, {
			label     = "vlist-lead",
			salt      = salt,
			size_spec = {SIZE_GROW, size_fixed(view.first_y / dpi)},
		}, loc)
	}
	return view
}

// pop_vlist appends the trailing spacer (total_h − built rows) and closes the
// scroll container opened by push_vlist.
pop_vlist :: proc(cx: ^Context, v: VList_View, loc := #caller_location) {
	tail := v.total_h - v.first_y - f32(v.count) * v.row_height
	dpi := max(cx.dpi_scale, 0.01)
	if tail > 0 {
		leaf(cx, {
			label     = "vlist-tail",
			size_spec = {SIZE_GROW, size_fixed(tail / dpi)},
		}, loc)
	}
	pop_box(cx)
}

// vlist_scroll_to_row moves as little as possible to make an equal-height row
// fully visible. All geometry is physical px, matching VList_View. Pass the
// previous frame's view before push_vlist to build the revealed window in the
// same frame; a view returned after push_vlist changes the window next frame.
vlist_scroll_to_row :: proc(cx: ^Context, view: VList_View, row: int) {
	if cx == nil || view.scroll.handle.id == 0 || view.row_height <= 0 || view.total_h <= 0 {
		return
	}
	row_count := int(view.total_h / view.row_height + 0.5)
	if row_count <= 0 {
		return
	}
	target_row := clamp(row, 0, row_count - 1)
	top := f32(target_row) * view.row_height
	bottom := top + view.row_height
	offset := view.scroll.target
	if view.scroll.viewport <= 0 {
		offset = top
	} else if top < offset {
		offset = top
	} else if bottom > offset + view.scroll.viewport {
		offset = bottom - view.scroll.viewport
	}
	scroll_set(cx, view.scroll.handle, offset)
}

// ================================================================ variable-height virtual list (§8 T4.2)

// Variable_List_Fetch renders one visible row. `row_salt` is `salt + row` and
// must be used for the row box so ids survive the window sliding. `height_dip`
// is the row extent the Height_Index currently predicts. Return the row's true
// height in DIP (0 = keep the prediction); a differing height is committed to
// the index after this frame's spacers were computed, so it lands next frame.
Variable_List_Fetch :: #type proc(
	cx: ^Context,
	row: int,
	row_salt: uintptr,
	height_dip: f32,
	data: rawptr,
) -> f32

// Variable_List_View is the visible window of a variable-height virtual list.
// `first_y` is the content-space y of `range.first` (gaps included); `lead_h`
// and `tail_h` are the spacers push_variable_list already/next emits, so with
// no row gap lead_h + visible heights + tail_h reconstructs `total_h`.
Variable_List_View :: struct {
	scroll:      Scroll_View,
	idx:         ^Height_Index,
	box:         Box_ID, // scroll container
	content:     Box_ID, // inner column that carries the rows and spacers
	range:       Virtual_Range,
	first, last: int,
	count:       int,
	first_y:     f32, // physical px, range.first content y (includes gaps)
	total_h:     f32, // physical px, this frame's full content extent
	lead_h:      f32, // physical px
	tail_h:      f32, // physical px, emitted by pop_variable_list
	row_gap:     f32, // physical px
	salt:        uintptr,
}

@(private)
variable_list_count :: #force_inline proc(idx: ^Height_Index) -> int {
	if idx == nil || len(idx.tree) == 0 {
		return 0
	}
	return len(idx.tree) - 1
}

@(private)
variable_list_row_h :: #force_inline proc(idx: ^Height_Index, row: int) -> int {
	return height_index_prefix(idx, row + 1) - height_index_prefix(idx, row)
}

@(private)
variable_list_row_y :: #force_inline proc(idx: ^Height_Index, row: int, gap_px: f32) -> f32 {
	return f32(height_index_y_of(idx, row)) + gap_px * f32(row)
}

@(private)
variable_list_content_total :: proc(idx: ^Height_Index, gap_px: f32) -> f32 {
	n := variable_list_count(idx)
	if n <= 0 {
		return 0
	}
	return f32(height_index_total(idx)) + gap_px * f32(n - 1)
}

// variable_list_row_at_y returns the row whose top is at or above y. With a
// gap, y may fall between rows; anchoring then keeps the preceding row's top
// fixed, which is stable across rebuilds.
@(private)
variable_list_row_at_y :: proc(idx: ^Height_Index, y: int, gap_px: f32) -> int {
	n := variable_list_count(idx)
	if n <= 0 {
		return 0
	}
	if gap_px <= 0 {
		return height_index_row_at(idx, y)
	}
	lo, hi := 0, n - 1
	row := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		if variable_list_row_y(idx, mid, gap_px) <= f32(y) {
			row = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return row
}

// variable_list_window is variable_virtual_range with optional inter-row gaps.
// Gaps make the content y of row i = prefix(i) + gap*i; when gap is zero the
// O(log N) Fenwick path is used unchanged.
@(private)
variable_list_window :: proc(idx: ^Height_Index, viewport_height, scroll_y: int, gap_px: f32) -> Virtual_Range {
	n := variable_list_count(idx)
	if n <= 0 || viewport_height <= 0 || height_index_total(idx) <= 0 {
		return {}
	}
	if gap_px <= 0 {
		return variable_virtual_range(idx, viewport_height, scroll_y)
	}
	content := variable_list_content_total(idx, gap_px)
	if content <= 0 {
		return {}
	}
	scroll := clamp(f32(scroll_y), 0, content)
	// First row whose bottom is past the viewport top (rows fully in a gap are
	// skipped, so the build window starts at the next row).
	lo, hi := 0, n - 1
	first := n - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		if variable_list_row_y(idx, mid, gap_px) + f32(variable_list_row_h(idx, mid)) <= scroll {
			lo = mid + 1
		} else {
			first = mid
			hi = mid - 1
		}
	}
	end_y := scroll + f32(viewport_height)
	lo, hi = first, n - 1
	last := first
	for lo <= hi {
		mid := (lo + hi) / 2
		if variable_list_row_y(idx, mid, gap_px) < end_y {
			last = mid
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return Virtual_Range{
		first = first,
		last = last,
		count = last - first + 1,
		first_y = int(variable_list_row_y(idx, first, gap_px)),
	}
}

// variable_list_set_row_height_px updates one row's extent and the cached
// total. Heights are physical px, matching Height_Index. Returns true when the
// value changed; safe to call during the build (spacers for the current frame
// are already computed, the new extent applies next frame).
variable_list_set_row_height_px :: proc(idx: ^Height_Index, row, height_px: int) -> bool {
	if idx == nil || height_px < 0 {
		return false
	}
	n := variable_list_count(idx)
	if row < 0 || row >= n {
		return false
	}
	old := variable_list_row_h(idx, row)
	if old == height_px {
		return false
	}
	delta := height_px - old
	height_index_add(idx, row, delta)
	idx.total += delta
	return true
}

// variable_list_commit_row records a row's true built height (DIP) for the next
// frame. Manual row loops call this when their rendered height differs from the
// index; fetch callbacks can just return the height instead.
variable_list_commit_row :: proc(cx: ^Context, view: Variable_List_View, row: int, height_dip: f32) {
	if cx == nil || view.idx == nil || height_dip <= 0 {
		return
	}
	height_px := int(odui_base.dip_to_px(height_dip, cx.dpi_scale))
	_ = variable_list_set_row_height_px(view.idx, row, height_px)
}

// set_variable_list_heights rebuilds `idx` in place from per-row heights (px)
// with the caller's allocator. It is the outside-the-frame refresh path.
//
// The returned value is the content-space shift of `anchor_row`'s top: add it
// to the scroll offset captured for that row to keep it visually fixed. Pass
// `prepend_count` rows inserted before old row 0 to follow the same row across
// a prepend, and `gap_px` when the list uses inter-row gaps. This is the
// anchors-across-prepend path; the in-frame anchoring in push_variable_list
// handles pure height changes (same row count).
set_variable_list_heights :: proc(
	idx: ^Height_Index,
	heights: []int,
	allocator := context.allocator,
	anchor_row: int = 0,
	prepend_count: int = 0,
	gap_px: f32 = 0,
) -> f32 {
	if idx == nil {
		return 0
	}
	old_n := variable_list_count(idx)
	old_anchor := clamp(anchor_row, 0, old_n)
	old_prefix := height_index_prefix(idx, old_anchor)
	old_shift := f32(old_prefix) + gap_px * f32(old_anchor)

	n := len(heights)
	if len(idx.tree) > 0 {
		delete(idx.tree, allocator)
	}
	idx.tree = make([]int, n + 1, allocator)
	total := 0
	for h, i in heights {
		v := max(h, 0)
		idx.tree[i + 1] = v
		total += v
	}
	// Linear Fenwick build: tree[i] covers its lowbit range.
	for i in 1 ..= n {
		j := i + (i & -i)
		if j <= n {
			idx.tree[j] += idx.tree[i]
		}
	}
	idx.total = total
	new_anchor := clamp(anchor_row + max(prepend_count, 0), 0, n)
	new_prefix := height_index_prefix(idx, new_anchor)
	new_shift := f32(new_prefix) + gap_px * f32(new_anchor)
	return new_shift - old_shift
}

variable_list_row_salt :: #force_inline proc(salt: uintptr, row: int) -> uintptr {
	return salt + uintptr(row)
}

@(private)
variable_list_settle_offset :: proc(cx: ^Context, st: ^Cached_Box_State, offset: f32) {
	if st == nil {
		return
	}
	if st.scroll_offset[1] == offset && st.target_scroll[1] == offset {
		return
	}
	st.scroll_axis = 1
	st.scroll_offset[1] = offset
	st.target_scroll[1] = offset
	request_frame_in(cx, 1.0 / 120.0)
}

// push_variable_list opens a scroll container whose rows have per-row heights
// from `idx`. Only the visible window is offered to `fetch` (or built by the
// caller after it returns); a lead spacer of range.first_y and, in
// pop_variable_list, a tail spacer reconstruct the full height_index_total, so
// the scrollbar sees the true extent.
//
// Cross-frame anchoring: if the same row count is presented with different
// heights, the first visible row keeps its screen position. A changed row
// count (prepend/removal) is treated as a structural edit; use
// set_variable_list_heights' return to shift the offset for prepends.
push_variable_list :: proc(
	cx: ^Context,
	idx: ^Height_Index,
	width_spec: Size_Spec = SIZE_GROW,
	height_spec: Size_Spec = SIZE_GROW,
	gap: f32 = 0, // DIP between rows
	scrollbar: Scrollbar_Mode = .Auto,
	salt: uintptr = 0,
	fetch: Variable_List_Fetch = nil,
	fetch_data: rawptr = nil,
	smooth: bool = true,
	focusable: bool = false,
	reveal_focus: bool = false,
	loc := #caller_location,
) -> Variable_List_View {
	dpi := max(cx.dpi_scale, 0.01)
	gap_px := odui_base.dip_to_px(gap, dpi)
	sc := push_scroll(
		cx,
		salt         = salt,
		axis         = .Vertical,
		size_spec    = {width_spec, height_spec},
		smooth       = smooth,
		scrollbar    = scrollbar,
		focusable    = focusable,
		reveal_focus = reveal_focus,
		loc          = loc,
	)
	if sc.handle.id == 0 {
		return {}
	}
	a11y_annotate_id(cx, sc.handle.id, .List, "", "")
	view := Variable_List_View{
		scroll  = sc,
		idx     = idx,
		box     = sc.handle.id,
		row_gap = gap_px,
		salt    = salt,
	}
	n := variable_list_count(idx)
	content_total := variable_list_content_total(idx, gap_px)

	// The content column carries the row gap itself. The scroll container sees
	// one child whose height is exactly the reconstructed content extent.
	content := push_box(cx, {
		label       = "varlist-content",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, SIZE_CHILDREN},
		gap         = gap,
	}, loc)
	if content == nil {
		view.content = 0
	} else {
		view.content = content.id
	}

	// Viewport: last frame's published number, then a fixed height on the very
	// first frame. Without either, one pixel still builds the first row.
	viewport := sc.viewport
	if viewport <= 0 && height_spec.kind == .Fixed && height_spec.value > 0 {
		viewport = odui_base.dip_to_px(height_spec.value, dpi)
	}
	if viewport <= 0 {
		viewport = 1
	}
	max_off := max(0, content_total - viewport)

	st := cache_get(&cx.win.box_cache, sc.handle.id, cx.win.frame_index)
	has_prev := st != nil && st.custom_f32[1] >= 1 && st.edit_cursor > 0
	prev_n := has_prev ? st.edit_cursor - 1 : -1
	offset := st != nil ? st.scroll_offset[1] : 0

	// Apply height changes made outside the frame. Same row count only: a
	// changed count is a structural edit whose anchor mapping is ambiguous
	// (set_variable_list_heights returns that shift instead).
	if has_prev && prev_n == n && n > 0 && st.row_cursor >= 0 && st.row_cursor < n {
		anchor := st.row_cursor
		new_y := variable_list_row_y(idx, anchor, gap_px)
		delta := new_y - f32(st.edit_anchor)
		if delta != 0 {
			offset += delta
		}
	}
	offset = clamp(offset, 0, max_off)
	if st != nil && (offset != st.scroll_offset[1] || offset != st.target_scroll[1]) {
		variable_list_settle_offset(cx, st, offset)
		view.scroll.offset = offset
		view.scroll.target = offset
	}

	r := variable_list_window(idx, int(viewport), int(offset), gap_px)
	view.range = r
	view.first = r.first
	view.last = r.last
	view.count = r.count
	view.total_h = content_total
	if r.count > 0 {
		view.first_y = variable_list_row_y(idx, r.first, gap_px)
	}

	// Lead spacer: with a gap the first built row must start after one gap, so
	// its spacer is the row-top minus that gap. first == 0 means no spacer.
	if r.count > 0 && r.first > 0 {
		lead := max(0, view.first_y - gap_px)
		view.lead_h = lead
		leaf(cx, {
			label     = "varlist-lead",
			size_spec = {SIZE_GROW, size_fixed(lead / dpi)},
		}, loc)
	}

	// Tail spacer: content after the last built row, minus the gap immediately
	// before the tail (the column inserts it). The last row needs no tail.
	if r.count > 0 && r.last < n - 1 {
		last_end := variable_list_row_y(idx, r.last, gap_px) + f32(variable_list_row_h(idx, r.last))
		view.tail_h = max(0, content_total - last_end - gap_px)
	} else if r.count == 0 {
		view.tail_h = content_total
	}

	// Anchor snapshot before fetch callbacks can rewrite heights.
	anchor_row := n > 0 ? variable_list_row_at_y(idx, int(offset), gap_px) : 0
	anchor_y := n > 0 ? variable_list_row_y(idx, anchor_row, gap_px) : 0

	if fetch != nil && r.count > 0 {
		for row in r.first ..= r.last {
			h_px := variable_list_row_h(idx, row)
			h_dip := f32(h_px) / dpi
			got := fetch(cx, row, variable_list_row_salt(salt, row), h_dip, fetch_data)
			if got > 0 {
				got_px := int(odui_base.dip_to_px(got, dpi))
				if got_px != h_px {
					_ = variable_list_set_row_height_px(idx, row, got_px)
				}
			}
		}
	}

	// Fetched heights land next frame (the spacers above already describe this
	// frame's extent). Keep the pre-commit anchor: the next push sees the new
	// index, compares its anchor y with the stored value and shifts the offset,
	// which preserves the visible row even when rows above grew or shrank.
	if st != nil {
		st.row_cursor = n > 0 ? anchor_row : 0
		st.edit_anchor = int(anchor_y)
		st.edit_cursor = n + 1 // prior row count + 1; 0 = never pushed
		st.custom_f32[1] = 1 // anchor metadata valid
	}
	return view
}

// pop_variable_list appends the tail spacer and closes the content column and
// scroll container opened by push_variable_list.
pop_variable_list :: proc(cx: ^Context, v: Variable_List_View, loc := #caller_location) {
	if cx == nil || v.box == 0 {
		return
	}
	dpi := max(cx.dpi_scale, 0.01)
	if v.content != 0 {
		if v.tail_h > 0 {
			leaf(cx, {
				label     = "varlist-tail",
				size_spec = {SIZE_GROW, size_fixed(v.tail_h / dpi)},
			}, loc)
		}
		pop_box(cx) // content column
	}
	pop_box(cx) // scroll container
}

// variable_list_scroll_to_row moves as little as possible to reveal `row`.
// Pass the previous frame's view before push_variable_list to build the
// revealed window in the same frame.
variable_list_scroll_to_row :: proc(cx: ^Context, view: Variable_List_View, row: int) {
	if cx == nil || view.scroll.handle.id == 0 || view.idx == nil {
		return
	}
	n := variable_list_count(view.idx)
	if n <= 0 {
		return
	}
	target_row := clamp(row, 0, n - 1)
	top := variable_list_row_y(view.idx, target_row, view.row_gap)
	height := f32(variable_list_row_h(view.idx, target_row))
	max_off := max(0, variable_list_content_total(view.idx, view.row_gap) - view.scroll.viewport)
	offset := view.scroll.target
	if view.scroll.viewport <= 0 {
		offset = top
	} else if top < offset {
		offset = top
	} else if top + height > offset + view.scroll.viewport {
		offset = top + height - view.scroll.viewport
	}
	offset = clamp(offset, 0, max_off)
	st := cache_get(&cx.win.box_cache, view.scroll.handle.id, cx.win.frame_index)
	variable_list_settle_offset(cx, st, offset)
}

// scroll_keyboard_nav drives a focused container: PageUp/PageDown by one
// viewport, Home/End to the ends, arrows by 40 DIP. A handled frame consumes
// the keys so nothing built later acts on them twice.
@(private)
scroll_keyboard_nav :: proc(cx: ^Context, b: ^Box, view: Scroll_View) {
	inp := &cx.input
		if cx.win.focus_id != b.id || inp.consumed {
		return
	}
	ax := int(b.layout_axis)
	step := odui_base.dip_to_px(40, cx.dpi_scale)
	off := view.target
	handled := false
	for chord in inp.key_chords[:inp.key_count] {
		if .Ctrl in chord.mods || .Alt in chord.mods || .Super in chord.mods {
			continue
		}
		switch chord.vk_code {
		case VK_PRIOR:
			off -= view.viewport
			handled = true
		case VK_NEXT:
			off += view.viewport
			handled = true
		case VK_HOME:
			off = 0
			handled = true
		case VK_END:
			off = view.max
			handled = true
		case VK_UP, VK_LEFT:
			off -= step
			handled = true
		case VK_DOWN, VK_RIGHT:
			off += step
			handled = true
		}
	}
	if !handled {
		return
	}
	st := b.state
	if st != nil {
		st.target_scroll[ax] = clamp(off, 0, view.max)
	}
	inp.consumed = true
	request_frame_in(cx, 1.0 / 120.0)
}

// scroll_reveal_focus keeps a keyboard-focused descendant visible, but only when
// focus changed: a steady focus must not fight the user's wheel or the thumb.
@(private)
scroll_reveal_focus :: proc(cx: ^Context, b: ^Box, view: Scroll_View) {
	st := b.state
	if st == nil {
		return
	}
	fid := cx.win.focus_id
	if fid == 0 || fid == st.reveal_ack {
		return
	}
	// Ownership comes from last frame's hit tree: focusable entries carry the
	// nearest scrollable, so nested scrolls only reveal their own children.
	owned := false
	for e in cx.win.hit_tree.items {
		if e.id == fid && e.id != b.id && e.scroll_id == b.id {
			owned = true
			break
		}
	}
	if !owned {
		return
	}
	st.reveal_ack = fid
	ax := int(st.scroll_axis)
	if ax > 1 {
		ax = 1 // two-axis containers use scroll_both_reveal
	}
	margin := odui_base.dip_to_px(8, cx.dpi_scale)
	ch := cache_get(&cx.win.box_cache, fid, cx.win.frame_index)
	content_top := ch.prev_rect[ax] - st.prev_rect[ax] + st.scroll_offset[ax]
	content_end := content_top + (ch.prev_rect[ax + 2] - ch.prev_rect[ax])
	off := st.scroll_offset[ax]
	if content_end + margin > off + st.scroll_viewport {
		off = content_end + margin - st.scroll_viewport
	}
	if content_top - margin < off {
		off = content_top - margin
	}
	off = clamp(off, 0, st.scroll_max[ax])
	st.target_scroll[ax] = off
	st.scroll_offset[ax] = off
	request_frame_in(cx, 1.0 / 120.0)
}

// scroll_both_keyboard_nav drives a focused two-axis container: PageUp/PageDown
// move y by one viewport, Home/End jump to the y ends, Up/Down nudge y and
// Left/Right nudge x. A handled frame consumes the keys so nothing built later
// acts on them twice.
@(private)
scroll_both_keyboard_nav :: proc(cx: ^Context, b: ^Box, view: Scroll_Both_View) {
	inp := &cx.input
	if cx.win.focus_id != b.id || inp.consumed {
		return
	}
	step := odui_base.dip_to_px(40, cx.dpi_scale)
	off := view.target
	pax := int(b.layout_axis) // Page/Home/End follow the flow axis
	handled := false
	for chord in inp.key_chords[:inp.key_count] {
		if .Ctrl in chord.mods || .Alt in chord.mods || .Super in chord.mods {
			continue
		}
		switch chord.vk_code {
		case VK_PRIOR:
			off[pax] -= view.viewport[pax]
			handled = true
		case VK_NEXT:
			off[pax] += view.viewport[pax]
			handled = true
		case VK_HOME:
			off[pax] = 0
			handled = true
		case VK_END:
			off[pax] = view.max[pax]
			handled = true
		case VK_UP:
			off[1] -= step
			handled = true
		case VK_DOWN:
			off[1] += step
			handled = true
		case VK_LEFT:
			off[0] -= step
			handled = true
		case VK_RIGHT:
			off[0] += step
			handled = true
		}
	}
	if !handled {
		return
	}
	if st := b.state; st != nil {
		for ax in 0 ..< 2 {
			st.target_scroll[ax] = clamp(off[ax], 0, view.max[ax])
		}
	}
	inp.consumed = true
	request_frame_in(cx, 1.0 / 120.0)
}

// scroll_both_reveal_focus keeps a keyboard-focused descendant visible on both
// axes, only when focus changed.
@(private)
scroll_both_reveal_focus :: proc(cx: ^Context, b: ^Box, h: Scroll_Handle) {
	st := b.state
	if st == nil {
		return
	}
	fid := cx.win.focus_id
	if fid == 0 || fid == st.reveal_ack {
		return
	}
	owned := false
	for e in cx.win.hit_tree.items {
		if e.id == fid && e.id != b.id && e.scroll_id == b.id {
			owned = true
			break
		}
	}
	if !owned {
		return
	}
	st.reveal_ack = fid
	scroll_both_reveal(cx, h, fid)
}
