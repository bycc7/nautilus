package odui_core

import odui_base "odui:base"
import odui_shape "odui:text/shape"
import odui_i18n "odui:i18n"

import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

// §i18n: built-in widget literals go through tr, and horizontal compositions
// mirror when the context is right-to-left. Both helpers read the lazy
// application config (App.tr_hook/locale/rtl) with a per-Context override so a
// bare Context in a test behaves the same as a frame-built one.

// tr translates a built-in English literal. With no hook and no pseudo locale
// it returns `literal` unchanged and allocates nothing. Otherwise it writes
// into `buf` when the buffer is large enough, or into this frame's arena; four
// bytes per source byte covers the pseudo-locales' accents and padding.
tr :: proc(cx: ^Context, literal: string, buf: []u8 = nil) -> string {
	if literal == "" {
		return literal
	}
	hook: Tr_Hook
	user: rawptr
	tag: string
	if cx != nil {
		hook = cx.tr_hook
		user = cx.tr_user
		tag = cx.locale
		if cx.app != nil {
			if hook == nil {
				hook = cx.app.tr_hook
				user = cx.app.tr_user
			}
			if tag == "" {
				tag = cx.app.locale
			}
		}
	}
	loc: ^odui_i18n.Locale
	pseudo := false
	if tag != "" {
		loc = odui_i18n.locale_for(tag)
		pseudo = loc != nil && loc.pseudo != .None
	}
	if hook == nil && !pseudo {
		return literal
	}
	need := len(literal) * 4 + 64
	out := buf
	if len(out) < need {
		out = tr_scratch(cx, need)
		if out == nil {
			return literal
		}
	}
	if hook != nil {
		return hook(user, literal, out)
	}
	return odui_i18n.translate_text(loc, literal, out)
}

@(private)
tr_scratch :: proc(cx: ^Context, n: int) -> []u8 {
	if cx != nil && cx.arena != nil {
		raw, err := virtual.arena_alloc(cx.arena, uint(n), 1)
		if err == nil && len(raw) >= n {
			return raw[:n]
		}
	}
	return make([]u8, n, context.temp_allocator)
}

// in_ltr_island reports whether the box currently being built sits inside a
// subtree flagged .LTR_Island. A widget can therefore opt a whole composition
// out of RTL from its root, without every nested widget knowing.
@(private)
in_ltr_island :: proc(cx: ^Context) -> bool {
	if cx == nil || cx.parent_depth <= 0 {
		return false
	}
	for i in 0 ..= cx.parent_depth {
		b := cx.parent_stack[i]
		if b != nil && .LTR_Island in b.flags {
			return true
		}
	}
	return false
}

// is_rtl reports the effective text/layout direction for the context.
is_rtl :: proc(cx: ^Context) -> bool {
	if cx == nil {
		return false
	}
	if in_ltr_island(cx) {
		return false
	}
	if cx.rtl {
		return true
	}
	tag := cx.locale
	if cx.app != nil {
		if cx.app.rtl {
			return true
		}
		if tag == "" {
			tag = cx.app.locale
		}
	}
	if tag != "" {
		if loc := odui_i18n.locale_for(tag); loc != nil && loc.rtl {
			return true
		}
	}
	return false
}

// rtl_align maps a logical Start/End alignment to its physical side.
rtl_align :: proc(cx: ^Context, a: Align) -> Align {
	if !is_rtl(cx) {
		return a
	}
	return flip_align(a)
}

@(private)
flip_align :: #force_inline proc(a: Align) -> Align {
	switch a {
	case .Start:
		return .End
	case .End:
		return .Start
	case .Center, .Space_Between:
		return a
	}
	return a
}

@(private)
rtl_reverse_children :: proc(b: ^Box) {
	if b == nil || b.first == nil {
		return
	}
	cur := b.first
	prev: ^Box
	for cur != nil {
		next := cur.next
		cur.next = prev
		cur.prev = next
		prev = cur
		cur = next
	}
	b.first, b.last = b.last, b.first
}

// rtl_mirror_children mirrors one horizontal composition: the box's own
// left/right padding, its logical main/cross alignment and text alignment, the
// flow order of its direct children, and the text alignment of direct leaves.
// Nested containers mirror themselves from their own widget call; a box flagged
// .LTR_Island is left untouched. No-op unless is_rtl(cx).
rtl_mirror_children :: proc(cx: ^Context, b: ^Box) {
	if b == nil || !is_rtl(cx) || .LTR_Island in b.flags {
		return
	}
	b.padding[0], b.padding[2] = b.padding[2], b.padding[0]
	b.text_align = flip_align(b.text_align)
	if b.layout_axis == .Horizontal {
		b.justify = flip_align(b.justify)
		if b.wrap {
			b.reverse = !b.reverse
		} else {
			rtl_reverse_children(b)
		}
	} else {
		b.align = flip_align(b.align)
	}
	// Direct leaves have no widget of their own to mirror them.
	for c := b.first; c != nil; c = c.next {
		if c.first == nil {
			c.padding[0], c.padding[2] = c.padding[2], c.padding[0]
			c.text_align = flip_align(c.text_align)
		}
	}
	b.flags += {.RTL_Mirrored}
}

// rtl_mirror_tree applies the same mirroring recursively. It is the entry
// point for a raw push_box page: use it once at the page root. Subtrees flagged
// .LTR_Island stop the recursion (address fields, code, data grids).
rtl_mirror_tree :: proc(cx: ^Context, b: ^Box) {
	if b == nil || !is_rtl(cx) || .LTR_Island in b.flags || .RTL_Mirrored in b.flags {
		return
	}
	b.padding[0], b.padding[2] = b.padding[2], b.padding[0]
	b.text_align = flip_align(b.text_align)
	if b.layout_axis == .Horizontal {
		b.justify = flip_align(b.justify)
		if b.wrap {
			b.reverse = !b.reverse
		} else {
			rtl_reverse_children(b)
		}
	} else {
		b.align = flip_align(b.align)
	}
	for c := b.first; c != nil; c = c.next {
		rtl_mirror_tree(cx, c)
	}
}

// ---------------------------------------------------------------- virtual list

Virtual_Range :: struct {
	first, last, count: int,
	first_y:            int, // y offset of the first visible row (variable-height)
}

// virtual_range is the equal-height O(1) visibility window (§8 T4.2).
virtual_range :: proc(row_count, row_height, viewport_height, scroll_y: int) -> Virtual_Range {
	if row_count <= 0 || viewport_height <= 0 || row_height <= 0 {
		return {}
	}
	scroll := max(scroll_y, 0)
	first := scroll / row_height
	visible := (viewport_height + row_height - 1) / row_height
	count := min(visible, row_count - first)
	if count <= 0 {
		return {}
	}
	return Virtual_Range{first = first, last = first + count - 1, count = count}
}

// ---------------------------------------------------------------- variable-height virtual list (§8 T4.2)

// Height_Index is a Fenwick tree over per-row heights: prefix sums and the
// row-at-y query both run in O(log N), so a million-row wrapped list can
// locate its visible window without scanning. Heights are ints (px, DIP).
Height_Index :: struct {
	tree:    []int, // Fenwick 1-based; tree[i] covers (i - lowbit(i), i]
	total:   int,
}

// height_index_new builds the tree in O(N log N) from per-row heights.
height_index_new :: proc(heights: []int, allocator := context.allocator) -> ^Height_Index {
	idx := new(Height_Index, allocator)
	n := len(heights)
	idx.tree = make([]int, n + 1, allocator)
	for i in 0 ..< n {
		height_index_add(idx, i, heights[i])
		idx.total += heights[i]
	}
	return idx
}

height_index_free :: proc(idx: ^Height_Index, allocator := context.allocator) {
	if idx == nil { return }
	delete(idx.tree, allocator)
	free(idx, allocator)
}

@(private)
height_index_add :: proc(idx: ^Height_Index, i, delta: int) {
	n := len(idx.tree) - 1
	for j := i + 1; j <= n; j += j & -j {
		idx.tree[j] += delta
	}
}

// height_index_prefix returns the sum of heights of rows [0, row) — the y of
// the first pixel of `row`.
height_index_prefix :: proc(idx: ^Height_Index, row: int) -> int {
	s := 0
	for i := row; i > 0; i -= i & -i {
		s += idx.tree[i]
	}
	return s
}

height_index_total :: proc(idx: ^Height_Index) -> int {
	return idx.total
}

// height_index_y_of returns the y offset where `row` starts.
height_index_y_of :: proc(idx: ^Height_Index, row: int) -> int {
	return height_index_prefix(idx, row)
}

// height_index_row_at returns the row containing pixel y (clamped to [0, N-1]).
height_index_row_at :: proc(idx: ^Height_Index, y_in: int) -> int {
	n := len(idx.tree) - 1
	if n == 0 { return 0 }
	if y_in >= idx.total { return n - 1 }
	// Fenwick "find by prefix sum": walk down from the highest power of two.
	bit := 1
	for bit << 1 <= n { bit <<= 1 }
	pos := 0
	y := y_in
	for ; bit > 0; bit >>= 1 {
		nxt := pos + bit
		if nxt <= n && idx.tree[nxt] <= y {
			pos = nxt
			y -= idx.tree[nxt]
		}
	}
	return min(pos, n - 1) // pos = number of rows strictly before the row containing y
}

// variable_virtual_range is the variable-height visibility window: the rows
// intersecting [scroll_y, scroll_y + viewport_height). first_y carries the
// scroll-anchored offset of the first visible row (may be inside the row).
variable_virtual_range :: proc(idx: ^Height_Index, viewport_height, scroll_y: int) -> Virtual_Range {
	total := height_index_total(idx)
	if total <= 0 || viewport_height <= 0 {
		return {}
	}
	scroll := max(scroll_y, 0)
	first := height_index_row_at(idx, scroll)
	first_y := height_index_y_of(idx, first)
	// Walk rows while their start is inside the viewport.
	last := first
	for last + 1 < len(idx.tree) - 1 {
		next_y := height_index_y_of(idx, last + 1)
		if next_y >= scroll + viewport_height {
			break
		}
		last += 1
	}
	return Virtual_Range{first = first, last = last, count = last - first + 1, first_y = first_y}
}

// ---------------------------------------------------------------- dock

Split_Axis :: enum u8 { Horizontal, Vertical }

Dock_Node :: struct {
	kind:   u8, // 0 = leaf pane, 1 = split
	ratio:  f32,
	axis:   Split_Axis,
	left:   ^Dock_Node,
	right:  ^Dock_Node,
	// leaf: pane index
	pane:   int,
}

Dock_State :: struct {
	root:     ^Dock_Node,
	windows:  int, // torn-out roots (the app maps each to its own OS window)
	detached: [8]^Dock_Node,
	detached_count: int,
}

dock_new :: proc(panes: int) -> Dock_State {
	return Dock_State{root = dock_layout_new(0.5, .Horizontal)}
}

dock_layout_new :: proc(ratio: f32, axis: Split_Axis) -> ^Dock_Node {
	return new_clone(Dock_Node{kind = 1, ratio = ratio, axis = axis})
}

dock_window_count :: proc(d: Dock_State) -> int {
	return d.windows
}

// dock_find_leaf returns the leaf for `pane`, or nil.
@(private)
dock_find_leaf :: proc(n: ^Dock_Node, pane: int) -> ^Dock_Node {
	if n == nil { return nil }
	if n.kind == 0 { return n.pane == pane ? n : nil }
	if l := dock_find_leaf(n.left, pane); l != nil { return l }
	return dock_find_leaf(n.right, pane)
}

// dock_parent_of finds `target`'s parent split and which side it is on
// (0 = left, 1 = right); par == nil when target is the root or absent.
@(private)
dock_parent_of :: proc(n, target: ^Dock_Node) -> (par: ^Dock_Node, side: int) {
	if n == nil || n.kind == 0 { return nil, -1 }
	if n.left == target { return n, 0 }
	if n.right == target { return n, 1 }
	if p, s := dock_parent_of(n.left, target); p != nil { return p, s }
	return dock_parent_of(n.right, target)
}

// dock_tear_out removes `pane`'s leaf from the split tree, collapsing its parent
// into the sibling, and records it as a detached root. The app is responsible
// for presenting that root in a separate OS window (§8 T4.3); core owns only the
// layout state, so it stays platform-agnostic. ok == false for an absent pane or
// a lone root leaf.
dock_tear_out :: proc(d: ^Dock_State, pane: int) -> (node: ^Dock_Node, ok: bool) {
	leaf := dock_find_leaf(d.root, pane)
	if leaf == nil { return nil, false }
	par, side := dock_parent_of(d.root, leaf)
	if par == nil { return nil, false }
	sib := side == 0 ? par.right : par.left
	gp, gside := dock_parent_of(d.root, par)
	if gp == nil {
		d.root = sib
	} else if gside == 0 {
		gp.left = sib
	} else {
		gp.right = sib
	}
	leaf.left = nil
	leaf.right = nil
	free(par)
	if d.detached_count < len(d.detached) {
		d.detached[d.detached_count] = leaf
		d.detached_count += 1
	}
	d.windows += 1
	return leaf, true
}

// dock_merge_back re-docks the most recently torn-out root beside the tree.
dock_merge_back :: proc(d: ^Dock_State) -> (node: ^Dock_Node, ok: bool) {
	if d.detached_count == 0 { return nil, false }
	d.detached_count -= 1
	node = d.detached[d.detached_count]
	wrapper := dock_layout_new(0.5, .Horizontal)
	wrapper.left = d.root
	wrapper.right = node
	d.root = wrapper
	if d.windows > 0 { d.windows -= 1 }
	return node, true
}

// dock_layout_serialize writes the tree as JSON (§8 T4.3). The saved layout is
// geometry only (ratios/axes), never Box_IDs — §2.2 forbids persisting IDs.
dock_layout_serialize :: proc(root: ^Dock_Node, allocator := context.allocator) -> string {
	buf := strings.builder_make(allocator)
	dock_layout_write(&buf, root)
	return strings.to_string(buf)
}

dock_layout_write :: proc(buf: ^strings.Builder, n: ^Dock_Node) {
	if n == nil {
		strings.write_string(buf, "null")
		return
	}
	strings.write_string(buf, "{")
	if n.kind == 1 {
		fmt.sbprintf(buf, "\"kind\":1,\"ratio\":%g,\"axis\":%d,\"left\":", n.ratio, n.axis)
		dock_layout_write(buf, n.left)
		strings.write_string(buf, ",\"right\":")
		dock_layout_write(buf, n.right)
	} else {
		fmt.sbprintf(buf, "\"kind\":0,\"pane\":%d", n.pane)
	}
	strings.write_string(buf, "}")
}

Dock_Loaded :: struct {
	ratio: f32,
	axis:  Split_Axis,
	root:  ^Dock_Node,
}

dock_layout_parse :: proc(json_str: string, allocator := context.allocator) -> (Dock_Loaded, json.Error) {
	value, err := json.parse(json_str, allocator = allocator)
	if err != nil {
		return {}, err
	}
	defer json.destroy_value(value)

	// §8 T4.3: restore the full tree recursively (kind/pane leaves, ratio/axis
	// splits), not just the top-level ratio.
	root, perr := dock_node_from_json(value, allocator)
	if perr != nil {
		return {}, perr
	}
	ratio: f32 = 0.5
	axis := Split_Axis.Horizontal
	if kv, ok := value.(json.Object); ok {
		if r, ok := kv["ratio"]; ok {
			if f, ok := r.(json.Float); ok {
				ratio = f32(f)
			}
		}
		if a, ok := kv["axis"]; ok {
			if n, ok := a.(json.Float); ok {
				axis = Split_Axis(int(n))
			}
		}
	}
	return Dock_Loaded{ratio = ratio, axis = axis, root = root}, nil
}

// dock_node_from_json rebuilds one Dock_Node (and its children) from parsed JSON.
dock_node_from_json :: proc(v: json.Value, allocator := context.allocator) -> (^Dock_Node, json.Error) {
	kv, ok := v.(json.Object)
	if !ok {
		return nil, .Unexpected_Token
	}
	n := new(Dock_Node, allocator)
	if kind, ok := kv["kind"]; ok {
		if f, ok := kind.(json.Float); ok {
			n.kind = u8(int(f))
		}
	}
	if n.kind == 1 {
		if r, ok := kv["ratio"]; ok {
			if f, ok := r.(json.Float); ok {
				n.ratio = f32(f)
			}
		}
		if a, ok := kv["axis"]; ok {
			if f, ok := a.(json.Float); ok {
				n.axis = Split_Axis(int(f))
			}
		}
		if l, ok := kv["left"]; ok {
			if _, is_null := l.(json.Null); !is_null {
				n.left, _ = dock_node_from_json(l, allocator)
			}
		}
		if r, ok := kv["right"]; ok {
			if _, is_null := r.(json.Null); !is_null {
				n.right, _ = dock_node_from_json(r, allocator)
			}
		}
	} else {
		if p, ok := kv["pane"]; ok {
			if f, ok := p.(json.Float); ok {
				n.pane = int(f)
			}
		}
	}
	return n, nil
}

// dock_save_atomic writes `content` to a temp file then MoveFileExW over the
// target (§8 T4.3). Returns the temp path (caller removes it on failure).
dock_save_atomic :: proc(path, content: string) -> (tmp_path: string, err: os.Error) {
	tmp_path = fmt.tprintf("%s.tmp.%d", path, os.get_pid())
	werr := os.write_entire_file(tmp_path, transmute([]u8)content)
	if werr != nil {
		return "", werr
	}
	// os.rename is MoveFileExW under the hood: atomic on the same volume (§8 T4.3).
	if err := os.rename(tmp_path, path); err != nil {
		return tmp_path, err
	}
	return tmp_path, nil
}

// ---------------------------------------------------------------- inspector (§8 T4.4)

Inspector_Snapshot :: struct {
	arena_used:  int,
	arena_peak:  int,
	build_us:    f64,
	layout_us:   f64,
	scene_us:    f64,
	prim_count:  int,
	batch_count: int,
	box_count:   int,
	// §8 T4.4: box-model probe under the pointer (computed after the last
	// layout) and the dirty region for the hover change.
	probe:       Box_Probe,
	dirty_valid: bool,
	dirty_rect:  [4]f32,
}

inspector_snapshot :: proc(win: ^Window) -> Inspector_Snapshot {
	return Inspector_Snapshot {
		arena_used  = int(odui_base.arena_frame_used(&win.frame_arena)),
		arena_peak  = int(win.frame_peak),
		build_us    = frame_profile[0],
		layout_us   = frame_profile[1],
		scene_us    = frame_profile[3],
		prim_count  = win.debug_prim_count,
		batch_count = win.scene.batch_count,
		box_count   = win.prev_box_peak,
		probe       = win.insp_probe,
		dirty_valid = win.insp_dirty_valid,
		dirty_rect  = win.insp_dirty_rect,
	}
}

// test_shrink_dynamic reallocates a dynamic array to a capacity of 8 (test
// helper for the observer-overflow regression test).
test_shrink_dynamic :: proc(d: ^[dynamic]$T) {
	new := make([dynamic]T, 0, 8)
	append(&new, ..d[:])
	d^ = new
}

// ---------------------------------------------------------------- text input (§8 T4.1)

// text_input is a single-line IME-capable text field. It owns its buffer on
// the frame arena per frame (the widget itself is transient), while the cursor
// and anchor persist in Cached_Box_State (§2.6 micro-state). The composition
// string (IME pre-edit) is drawn from cx.input.ime_comp_utf8.
Text_Input_Result :: struct {
	id:      Box_ID,
	buffer:  string, // frame-lifetime copy of the edited text
	changed: bool,
}

text_input :: proc(
	cx: ^Context,
	value: string,
	label: string = "",
	salt: uintptr = 0,
	width_dip: f32 = 220,
	placeholder: string = "",
	disabled: bool = false,
	tip: string = "",
	flat: bool = false,
	height_dip: f32 = 0,
	transparent: bool = false,
	// Nautilus patch: extra right padding (DIP) so an icon drawn inside
	// the field's right end never covers typed text.
	trailing_dip: f32 = 0,
	loc := #caller_location,
) -> Text_Input_Result {
	the := cx.theme
	box_flags := Box_Flags{.Clickable, .Focusable, .Draw_Text, .Text_Optical_Center, .Clip}
	if !transparent {
		box_flags += {.Draw_Bg, .Draw_Border}
	}
	if disabled {
		box_flags += {.Disabled}
	}
	h := height_dip > 0 ? height_dip : 22
	b := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = box_flags,
		// A single-line field keeps its 20dip height even when empty; size_text()
		// would collapse to zero and make the field unclickable before the
		// first keystroke.
		size_spec   = {Size_Spec{kind = .Fixed, value = width_dip, min_dip = width_dip, max_dip = width_dip}, size_fixed(h)},
		padding     = {8, 0, 8 + trailing_dip, 0},
		text_valign = .Center,
		style       = {
			bg_color        = transparent ? [4]f32{} : (flat ? the.colors.surface : the.colors.bg),
			border_color    = the.colors.border,
			border_width    = transparent ? 0 : 1,
			corner_radii    = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color      = the.colors.fg,
			selection_color = the.colors.selection,
			underline_color = the.colors.fg,
			font_size_dip   = the.metrics.font_body,
		},
		key_ctx     = {.Text_Input},
		text_edit   = true,
	}, loc)
	if b == nil {
		pop_box(cx)
		return {}
	}
	name := label != "" ? label : placeholder
	if name != "" {
		a11y_annotate(cx, .Text_Field, name, value)
	}

	// Focus management: clicking the field takes focus; the focused field
	// consumes the frame's text/keys.
	if was_clicked(cx, b.id) > 0 {
		cx.win.focus_id = b.id
	}

	state := b.state
	if state == nil {
		pop_box(cx)
		return {}
	}
	// Reset the cached buffer pointer each frame: the buffer lives on the
	// frame arena, so a stale pointer from last frame is dangling.
	state.custom_f32[0] = f32(len(value))

	// Editing: only the focused field edits. edit_anchor is the selection
	// anchor, edit_cursor the moving end; both are byte offsets.
	buffer := value
	// §21: a screen reader's SetValue replaces the whole field, the same way a
	// paste does. The claim happens once — the rebuild pass sees the caller's
	// updated buffer instead of taking the value again. A disabled field does
	// not claim, so the request is dropped at frame end.
	external_replace := false
	if !disabled {
		if text, claimed := a11y_take_value(cx, b.id); claimed {
			buffer = text
			external_replace = true
			state.edit_cursor = len(buffer)
			state.edit_anchor = len(buffer)
			mark_state_dirty(cx)
			// Keep the published value in step with the replacement; the
			// screen reader should read back what it just wrote.
			if name != "" {
				a11y_annotate(cx, .Text_Field, name, buffer)
			}
		}
	}
	// The value can shrink from outside (a programmatic clear, a new filter): a
	// stale cursor would then slice past the buffer end. Clamp before use.
	state.edit_cursor = clamp(state.edit_cursor, 0, len(buffer))
	state.edit_anchor = clamp(state.edit_anchor, 0, len(buffer))
	sel_start, sel_end := state.edit_anchor, state.edit_cursor
	if sel_start > sel_end {
		sel_start, sel_end = sel_end, sel_start
	}
	if sel_start < 0 {
		sel_start = 0
	}
	if sel_start > len(buffer) {
		sel_start = len(buffer)
	}
	if sel_end < sel_start {
		sel_end = sel_start
	}
	if sel_end > len(buffer) {
		sel_end = len(buffer)
	}

	// Mouse: a press inside the previous frame's field places the caret and
	// starts a drag; motion while held extends the selection.
	mouse_placed := false
	r := state.prev_rect
	if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
		r = b.rect
	}
	for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
		if ev.button != .Left {
			continue
		}
		hit_id, hit_ok := hit_test(cx.win, ev.pos)
		inside := box_pointer_contains(cx, b, ev.pos) && (!hit_ok || hit_id == b.id)
		if ev.down && inside {
			cx.win.focus_id = b.id
			idx := text_index_at_point(cx, b, buffer, ev.pos)
			state.edit_cursor = idx
			state.edit_anchor = idx
			state.edit_dragging = true
			mouse_placed = true
			cx.win.needs_redraw = true
		} else if !ev.down {
			state.edit_dragging = false
		}
	}
	if state.edit_dragging && .Left in cx.input.buttons_down {
		idx := text_index_at_point(cx, b, buffer, cx.input.mouse_pos)
		state.edit_cursor = idx
		cx.win.needs_redraw = true
	}
	sel_start, sel_end = state.edit_anchor, state.edit_cursor
	if sel_start > sel_end {
		sel_start, sel_end = sel_end, sel_start
	}

	when #config(ODUI_TI_DEBUG, false) {
		fmt.printfln("TI value=%q buf_before_edit=%q cursor=%d anchor=%d focus=%v", value, buffer, state.edit_cursor, state.edit_anchor, cx.win.focus_id == b.id)
	}
	if !disabled && cx.win.focus_id == b.id && !cx.input.consumed {
		// A freshly focused field starts with the cursor at the end of the
		// existing value (the cache entry is new, so cursor 0 is ambiguous).
		if !mouse_placed && state.edit_cursor == 0 && state.edit_anchor == 0 && len(value) > 0 {
			state.edit_cursor = len(value)
			state.edit_anchor = len(value)
			sel_start, sel_end = len(value), len(value)
		}
		// Keys: selection movement and deletion. Shift keeps the anchor.
		if len(cx.input.key_chords) > 0 {
			for chord in cx.input.key_chords[:cx.input.key_count] {
				shift := .Shift in chord.mods
				if .Ctrl in chord.mods {
					switch chord.vk_code {
					case VK_A:
						state.edit_anchor = 0
						state.edit_cursor = len(buffer)
					case VK_C:
						if sel_end > sel_start && cx.win.clipboard_set != nil {
							_ = cx.win.clipboard_set(cx.win.clipboard_data, string(buffer[sel_start:sel_end]))
						}
					case VK_X:
						if sel_end > sel_start {
							if cx.win.clipboard_set != nil {
								_ = cx.win.clipboard_set(cx.win.clipboard_data, string(buffer[sel_start:sel_end]))
							}
							buffer = strings.concatenate([]string{buffer[:sel_start], buffer[sel_end:]})
							state.edit_cursor = sel_start
							state.edit_anchor = sel_start
							cx.win.needs_redraw = true
						}
					case VK_V:
						if cx.win.clipboard_get != nil {
							pasted := cx.win.clipboard_get(cx.win.clipboard_data, context.allocator)
							if len(pasted) > 0 {
								buffer = strings.concatenate([]string{buffer[:sel_start], pasted, buffer[sel_end:]})
								state.edit_cursor = sel_start + len(pasted)
								state.edit_anchor = state.edit_cursor
								cx.win.needs_redraw = true
								delete(pasted)
							}
						}
					}
					sel_start, sel_end = state.edit_anchor, state.edit_cursor
					if sel_start > sel_end {
						sel_start, sel_end = sel_end, sel_start
					}
					continue
				}
				switch chord.vk_code {
				case VK_BACK:
					if .Ctrl not_in chord.mods && .Alt not_in chord.mods {
						if sel_end > sel_start {
							buffer = strings.concatenate([]string{buffer[:sel_start], buffer[sel_end:]})
							state.edit_cursor = sel_start
							state.edit_anchor = sel_start
							cx.win.needs_redraw = true
						} else if state.edit_cursor > 0 {
							off := text_caret_prev(cx, b, buffer, state.edit_cursor)
							buffer = strings.concatenate([]string{buffer[:off], buffer[state.edit_cursor:]})
							state.edit_cursor = off
							state.edit_anchor = off
							cx.win.needs_redraw = true
						}
					}
				case VK_LEFT:
					moved := text_caret_prev(cx, b, buffer, state.edit_cursor)
					if !shift {
						state.edit_anchor = moved
					}
					state.edit_cursor = moved
				case VK_RIGHT:
					moved := text_caret_next(cx, b, buffer, state.edit_cursor)
					if !shift {
						state.edit_anchor = moved
					}
					state.edit_cursor = moved
				case VK_HOME:
					if !shift {
						state.edit_anchor = 0
					}
					state.edit_cursor = 0
				case VK_END:
					if !shift {
						state.edit_anchor = len(buffer)
					}
					state.edit_cursor = len(buffer)
				}
				sel_start, sel_end = state.edit_anchor, state.edit_cursor
				if sel_start > sel_end {
					sel_start, sel_end = sel_end, sel_start
				}
			}
		}
		// Typed text or an IME commit replaces the selected range.
		if cx.input.text_len > 0 {
			ins := cx.input.text_utf8[:cx.input.text_len]
			buffer = strings.concatenate([]string{buffer[:sel_start], ins, buffer[sel_end:]})
			state.edit_cursor = sel_start + len(ins)
			state.edit_anchor = state.edit_cursor
			sel_start, sel_end = state.edit_cursor, state.edit_cursor
			cx.win.needs_redraw = true
		}
		// Only mark input consumed when keys/text were actually delivered, so
		// mouse clicks on overlapping or subsequent controls (e.g. an inline
		// clear button) are not swallowed while the field holds focus.
		if cx.input.key_count > 0 || cx.input.text_len > 0 {
			cx.input.consumed = true
		}
	}

	// Display: the committed buffer plus the transient IME pre-edit. When a
	// selection exists the composition replaces it on screen (and on commit).
	// The composition is never folded into `buffer` (§6).
	comp := cx.input.ime_comp_utf8
	display := buffer
	if cx.win.focus_id == b.id && len(comp) > 0 {
		display = strings.concatenate([]string{buffer[:sel_start], comp, buffer[sel_end:]}, context.temp_allocator)
	}
	if disabled {
		b.style.text_color = the.colors.fg_muted
	} else if len(buffer) == 0 && cx.win.focus_id != b.id && placeholder != "" {
		display = placeholder
		b.style.text_color = the.colors.fg_muted
	} else {
		b.style.text_color = the.colors.fg
	}
	if !transparent && !disabled {
		if cx.win.focus_id == b.id {
			b.style.border_color = the.colors.primary
		} else if b.state != nil && b.state.hot_t > 0 {
			b.style.border_color = color_mix(b.style.border_color, the.colors.fg, 0.25 * clamp(b.state.hot_t, 0, 1))
		}
	}
	b.text = display
	if cx.win.focus_id == b.id {
		if len(comp) > 0 {
			b.text_underline = {sel_start, sel_start + len(comp)}
			b.text_sel = {}
		} else if sel_end > sel_start {
			b.text_sel = {sel_start, sel_end}
			b.text_underline = {}
		} else {
			b.text_sel = {}
			b.text_underline = {}
		}
	} else {
		b.text_sel = {}
		b.text_underline = {}
	}
	if cx.win.focus_id == b.id {
		b.text_caret_valid = true
		b.text_caret = len(comp) > 0 ? sel_start + len(comp) : state.edit_cursor
		if b.text_caret > len(display) {
			b.text_caret = len(display)
		}
	} else {
		b.text_caret_valid = false
	}
	// Publish the caret for the platform's IME composition window (§6). The
	// previous frame's laid-out rect is the one the user sees while typing;
	// b.rect is not laid out yet during the build pass.
	if cx.win.focus_id == b.id {
		r := state.prev_rect
		if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
			r = b.rect
		}
		pen_x := r[0] + content_lo(b, 0) + text_prefix_width(cx, buffer, sel_start, b)
		if len(cx.input.ime_comp_utf8) > 0 && cx.fs != nil {
			fs := (^odui_shape.Font_System)(cx.fs)
			pen_x += measure_text_box(fs, b, cx.input.ime_comp_utf8, cx.dpi_scale)
		}
		pen_y := r[1] + content_lo(b, 1)
		screen_caret := box_local_to_screen(cx, b, {pen_x, pen_y})
		publish_ime_caret(cx, screen_caret[0], screen_caret[1])
	}

	if tip != "" {
		box_tooltip(cx, b.id, tip, disabled, loc)
	}
	pop_box(cx)
	return Text_Input_Result{id = b.id, buffer = buffer, changed = external_replace || state.custom_f32[0] != f32(len(buffer))}
}

VK_BACK :: 0x08
VK_HOME :: 0x24
VK_END :: 0x23
VK_LEFT :: 0x25
VK_RIGHT :: 0x27
VK_A :: 0x41
VK_C :: 0x43
VK_V :: 0x56
VK_X :: 0x58

@(private)
utf8_prev_boundary :: proc(s: string, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	i := pos - 1
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private)
utf8_next_boundary :: proc(s: string, pos: int) -> int {
	if pos >= len(s) {
		return len(s)
	}
	i := pos + 1
	for i < len(s) && (s[i] & 0xC0) == 0x80 {
		i += 1
	}
	return i
}

@(private)
text_caret_prev :: proc(cx: ^Context, b: ^Box, s: string, byte: int) -> int {
	if cx.fs == nil || byte <= 0 {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		return int(odui_shape.cluster_prev_byte(run, u32(byte)))
	}
	return utf8_prev_boundary(s, byte)
}

@(private)
text_caret_next :: proc(cx: ^Context, b: ^Box, s: string, byte: int) -> int {
	if cx.fs == nil || byte >= len(s) {
		return len(s)
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		next := min(int(odui_shape.cluster_next_byte(run, u32(byte))), len(s))
		return next > byte ? next : len(s)
	}
	return utf8_next_boundary(s, byte)
}

@(private)
text_index_at_x :: proc(cx: ^Context, b: ^Box, s: string, x: f32) -> int {
	r := b.state.prev_rect
	if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
		r = b.rect
	}
	return text_index_at_local_x(cx, b, s, box_pointer_local(cx, b, {x, r[1]})[0])
}

text_index_at_point :: proc(cx: ^Context, b: ^Box, s: string, screen: [2]f32) -> int {
	return text_index_at_local_x(cx, b, s, box_pointer_local(cx, b, screen)[0])
}

@(private)
text_index_at_local_x :: proc(cx: ^Context, b: ^Box, s: string, x_local: f32) -> int {
	if cx.fs == nil {
		return 0
	}
	r := b.state.prev_rect
	if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
		r = b.rect
	}
	target := x_local - (r[0] + content_lo(b, 0))
	if target <= 0 {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		return min(int(odui_shape.cluster_byte_for_x(run, target + run.glyphs[0].x)), len(s))
	}
	best := 0
	best_d := target
	pos := 0
	for pos < len(s) {
		pos = utf8_next_boundary(s, pos)
		w := measure_text_box(fs, b, s[:pos], cx.dpi_scale)
		d := w - target
		if d < 0 {
			d = -d
		}
		if d < best_d {
			best = pos
			best_d = d
		}
		if w > target {
			break
		}
	}
	return best
}

@(private)
text_prefix_width :: proc(cx: ^Context, s: string, bytes: int, b: ^Box) -> f32 {
	if bytes <= 0 || cx.fs == nil {
		return 0
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	run := shape_run_box(fs, b, s, cx.dpi_scale)
	if odui_shape.run_has_complex_clusters(run) {
		x := odui_shape.cluster_x_for_byte(run, u32(min(bytes, len(s))), true)
		return x - run.glyphs[0].x
	}
	prefix := s[:bytes]
	return measure_text_box(fs, b, prefix, cx.dpi_scale)
}

@(private)
publish_ime_caret :: proc(cx: ^Context, x, y: f32) {
	// The platform IME layer reads this after the frame: IMM32 uses it for
	// ImmSetCompositionWindow, NSTextInputClient for firstRectForCharacterRange.
	cx.win.ime_caret_px = {i32(x + 0.5), i32(y + 0.5)}
	cx.win.ime_caret_valid = true
}

// ---------------------------------------------------------------- controls (§8 T4.1)
// Reusable, loc-forwarding statement widgets. Each returns its new state; the
// caller owns persistence. They use only push_box/leaf so a UI can compose them
// with plain boxes. Hover/press feedback is left to the caller's style (the
// cached state's hot_t/active_t are available on b.state).

// button draws a labelled surface and reports a click exactly once per press.
Button_Variant :: enum u8 { Secondary = 0, Primary, Ghost, Danger }

// button draws a themed button; hover/press follow the animated micro-state, so
// the tint fades instead of snapping. `tip` is forwarded to the tooltip layer.
button :: proc(
	cx: ^Context,
	label: string,
	salt: uintptr = 0,
	width_dip: f32 = 0,
	variant: Button_Variant = .Secondary,
	disabled: bool = false,
	tip: string = "",
	id_out: ^Box_ID = nil,
	loc := #caller_location,
) -> (clicked: bool) {
	the := cx.theme
	base: [4]f32
	border: [4]f32
	text := the.colors.fg
	flags := Box_Flags{.Clickable, .Draw_Bg, .Draw_Border, .Draw_Text}
	border_width: f32 = 1
	switch variant {
	case .Primary:
		base = the.colors.primary
		border = {}
		border_width = 0
		text = the.colors.on_primary
		flags = {.Clickable, .Draw_Bg, .Draw_Text}
	case .Secondary:
		base = the.colors.surface
		border = the.colors.border
	case .Ghost:
		base = {}
		border = {}
		border_width = 0
		flags = {.Clickable, .Draw_Bg, .Draw_Text}
	case .Danger:
		base = {}
		border = color_mix(the.colors.surface, the.colors.danger, 0.55)
		text = the.colors.danger
	}
	if disabled {
		flags += {.Disabled}
		text = color_mix(the.colors.fg, the.colors.surface, 0.45)
		base = color_mix(base, the.colors.surface, 0.6)
	}
	b := push_box(cx, {
		label         = label,
		salt          = salt,
		flags         = flags,
		size_spec     = {width_dip > 0 ? size_fixed(width_dip) : size_text(), size_fixed(the.metrics.control_h)},
		padding       = {14, 0, 14, 0},
		text_align    = .Center,
		text_valign   = .Center,
		style         = {
			bg_color      = base,
			border_color  = border,
			border_width  = border_width,
			corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color    = text,
			font_size_dip = the.metrics.font_body,
		},
		text          = label,
	}, loc)
	if b == nil {
		return false
	}
	if label != "" {
		a11y_annotate(cx, .Button, label, "")
	}
	if id_out != nil {
		id_out^ = b.id
	}
	if b.state != nil && !disabled {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := base
		switch variant {
		case .Secondary:
			c = color_mix(base, the.colors.elevated, hover)
			c = color_mix(c, color_mix(the.colors.elevated, the.colors.fg, 0.06), active)
		case .Ghost, .Danger:
			c = color_mix(base, color_mix(the.colors.elevated, the.colors.fg, 0.10), hover)
			c = color_mix(c, color_mix(the.colors.elevated, the.colors.fg, 0.16), active)
		case .Primary:
			c = color_mix(base, hover_color(the, base), hover)
			c = color_mix(c, pressed_color(the, base), active)
		}
		b.style.bg_color = c
	}
	if cx.win.focus_id == b.id && cx.win.focus_via_keyboard && !disabled {
		b.style.border_color = focus_ring_color(the, base)
	}
	clicked = !disabled && was_clicked(cx, b.id) > 0
	if tip != "" {
		box_tooltip(cx, b.id, tip, disabled, loc)
	}
	pop_box(cx)
	return clicked
}

// checkbox toggles on click and returns the new checked state. The box is a
// real 18 DIP control with a Check icon; the label is part of the hit target.
checkbox :: proc(
	cx: ^Context,
	checked: bool,
	label: string,
	salt: uintptr = 0,
	disabled: bool = false,
	tip: string = "",
	loc := #caller_location,
) -> (next: bool) {
	the := cx.theme
	row_flags := Box_Flags{.Clickable, .Draw_Bg}
	if disabled {
		row_flags += {.Disabled}
	}
	row := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(the.metrics.control_h_sm)},
		padding     = {4, 0, 4, 0},
		gap         = the.metrics.space_sm,
		align       = .Center,
	}, loc)
	if row == nil {
		return checked
	}
	// The click is decided before the children are built, so the annotation
	// reads the state the user will see after this frame's press.
	clicked := !disabled && was_clicked(cx, row.id) > 0
	next = clicked ? !checked : checked
	if label != "" {
		a11y_annotate(cx, .Checkbox, label, next ? tr(cx, "on") : tr(cx, "off"))
	}
	if row.state != nil && !disabled {
		hover := clamp(row.state.hot_t, 0, 1)
		if hover > 0.001 {
			row.style.bg_color = color_mix(the.colors.bg, the.colors.fg, 0.05 * hover)
		}
	}
	box_bg := the.colors.bg
	box_border := the.colors.border
	icon_color := the.colors.on_primary
	if checked {
		box_bg = the.colors.primary
		box_border = the.colors.primary
	}
	if disabled {
		box_bg = color_mix(the.colors.bg, the.colors.surface, 0.7)
		icon_color = the.colors.fg_muted
	}
	box := push_box(cx, {
		salt      = salt,
		flags     = {.Draw_Bg, .Draw_Border},
		size_spec = {size_fixed(18), size_fixed(18)},
		padding   = {3, 3, 3, 3},
		style     = {
			bg_color     = box_bg,
			border_color = box_border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if box != nil {
		if checked {
			leaf(cx, {
				salt      = salt,
				icon      = .Check,
				flags     = {.Draw_Text},
				size_spec = {SIZE_GROW, SIZE_GROW},
				style     = {text_color = icon_color},
			}, loc)
		}
		pop_box(cx)
	}
	leaf(cx, {
		flags     = {.Draw_Text},
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text      = label,
	}, loc)
	a11y_annotate(cx, .None, "", "")
	if tip != "" {
		box_tooltip(cx, row.id, tip, disabled, loc)
	}
	rtl_mirror_children(cx, row)
	pop_box(cx)
	return next
}

// slider is a themed track with a filled portion and a knob. Dragging follows
// the pointer while the box holds the capture.
slider :: proc(
	cx: ^Context,
	value: f32,
	min_v, max_v: f32,
	salt: uintptr = 0,
	width_dip: f32 = 160,
	disabled: bool = false,
	tip: string = "",
	loc := #caller_location,
) -> (next: f32) {
	the := cx.theme
	span := max_v - min_v
	if span == 0 {
		span = 1
	}
	TRACK_H :: f32(18)
	PAD :: f32(2)
	BORDER_W :: f32(1)
	parent_flags := Box_Flags{.Clickable, .Draw_Bg, .Draw_Border}
	if disabled {
		parent_flags += {.Disabled}
	}
	parent := push_box(cx, {
		label       = "slider",
		salt        = salt,
		flags       = parent_flags,
		size_spec   = {size_fixed(width_dip), size_fixed(TRACK_H)},
		padding     = {PAD, PAD, PAD, PAD},
		layout_axis = .Horizontal,
		style       = {
			bg_color     = the.colors.bg,
			border_color = the.colors.border,
			border_width = BORDER_W,
			corner_radii = {9, 9, 9, 9},
		},
	}, loc)
	if parent == nil {
		return value
	}
	next = value
	if !disabled {
		if rv, claimed := a11y_take_range_value(cx, parent.id); claimed {
			clamped := clamp(rv, min_v, max_v)
			if clamped != next {
				next = clamped
				mark_state_dirty(cx)
			}
		}
	}
	name := tip != "" ? tip : tr(cx, "slider")
	a11y_annotate(cx, .Slider, name, fmt.tprintf("%g", next))
	a11y_annotate_range(cx, min_v, max_v, 0, next)
	state := parent.state
	if state != nil {
		r := state.prev_rect
		w := r[2] - r[0]
		if !disabled && cx.win.pointer_capture == parent.id && .Left in cx.input.buttons_down && w > 1 {
			frac := clamp((cx.input.mouse_pos[0] - r[0]) / w, 0, 1)
			next = min_v + frac * span
		}
		frac_v := clamp((value - min_v) / span, 0, 1)
		inner := max(0, width_dip - PAD * 2)
		fill := the.colors.primary
		knob_color := the.colors.fg
		if disabled {
			fill = color_mix(the.colors.primary, the.colors.surface, 0.6)
			knob_color = the.colors.fg_muted
		}
		leaf(cx, {
			size_spec = {size_fixed(inner * frac_v), size_grow(1)},
			flags     = {.Draw_Bg},
			style     = {bg_color = fill, corner_radii = {7, 7, 7, 7}},
		}, loc)
		leaf(cx, {size_spec = {size_grow(1), size_grow(1)}}, loc)
		knob_d: f32 = 12
		if state.active_t > 0.5 {
			knob_d = 14
		}
		knob_x := PAD + inner * frac_v - knob_d * 0.5
		if is_rtl(cx) {
			knob_x = PAD + inner * (1 - frac_v) - knob_d * 0.5
		}
		// Parent_Top_Left measures from the parent's padding box (inside its
		// border), so subtract BORDER_W to land where the border-box offset
		// knob_x was authored: PAD inside the outer edge, level with the
		// flow track (which the border band pushes PAD+BORDER_W in).
		leaf(cx, {
			label        = "slider-knob",
			salt         = salt,
			flags        = {.Floating, .Draw_Bg},
			size_spec    = {size_fixed(knob_d), size_fixed(knob_d)},
			float_anchor = .Parent_Top_Left,
			float_offset = {knob_x - BORDER_W, (TRACK_H - knob_d) * 0.5 - BORDER_W},
			style        = {bg_color = knob_color, corner_radii = {knob_d * 0.5, knob_d * 0.5, knob_d * 0.5, knob_d * 0.5}},
		}, loc)
	}
	if tip != "" {
		box_tooltip(cx, parent.id, tip, disabled, loc)
	}
	rtl_mirror_children(cx, parent)
	pop_box(cx)
	return next
}

// ---------------------------------------------------------------- dock drag (T1.3/T4.3)
// Pure drag state machine, shared by the interactive mouse gesture and the
// programmatic `-drag` harness. It owns no OS handles: the app arms the 1ms
// keep-alive timer while dragging and performs the actual tear on `.Tear`.

Dock_Drag :: struct {
	active: bool,
	pane:   int,
	start:  [2]f32,
	pos:    [2]f32,
}

Dock_Drop :: enum u8 { None, Tear }

dock_drag_begin :: proc(drag: ^Dock_Drag, pane: int, pos: [2]f32) {
	drag^ = Dock_Drag{active = true, pane = pane, start = pos, pos = pos}
}

dock_drag_move :: proc(drag: ^Dock_Drag, pos: [2]f32) {
	if drag.active {
		drag.pos = pos
	}
}

// dock_drag_end finishes the drag and decides whether the drop tears the pane
// out: a release outside `main_rect` (the main window's client area) tears.
dock_drag_end :: proc(drag: ^Dock_Drag, pos: [2]f32, main_rect: [4]f32) -> Dock_Drop {
	if !drag.active {
		return .None
	}
	drag.active = false
	drag.pos = pos
	inside := pos[0] >= main_rect[0] && pos[0] < main_rect[2] &&
		pos[1] >= main_rect[1] && pos[1] < main_rect[3]
	return inside ? .None : .Tear
}

// dock_drag_keep_alive reports whether the app must arm the 1ms timer.
dock_drag_keep_alive :: proc(drag: ^Dock_Drag) -> bool {
	return drag.active
}
