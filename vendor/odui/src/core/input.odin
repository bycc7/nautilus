package odui_core

import "core:mem"
import "core:mem/virtual"

// §3.3: prerouted input + §3.4 hit tree. Clicks route against the PREVIOUS
// frame's hit tree (1-frame stale geometry), so a frame never reads a ^Box from
// a dead frame.

VK_TAB :: 0x09

// hit_tree_record appends one entry in draw order, keeping the highest-seq
// entries when the snapshot is full (§3.4). O(1) per entry.
@(private)
hit_tree_record :: proc(win: ^Window, id: Box_ID, rect: [4]f32, seq: u32, flags: Box_Flags, scroll_id: Box_ID, drop_id: Box_ID, kind := Hit_Kind.Box, world: Mat4 = {}, clip_rect: [4]f32 = {}, exact := false, tree_depth: u8 = 0) {
	items := &win.hit_tree.items
	hit_rect := rect
	inv: Mat4
	use_exact := false
	// Transform-aware hits: map the pointer back into layout coordinates and
	// test the real rect/clip. The AABB remains the fallback for identity,
	// singular, and synthetic (scrollbar) entries.
	if exact && !mat4_is_zero(world) && !mat4_is_identity(world) {
		if inv_ok, ok := mat4_inverse(world); ok {
			inv = inv_ok
			use_exact = true
		}
	}
	if !use_exact {
		if clip_rect != ([4]f32{}) {
			hit_rect = intersect_rect(rect, clip_rect)
		}
	} else {
		x0, y0 := f32(1e30), f32(1e30)
		x1, y1 := f32(-1e30), f32(-1e30)
		corners := [4][2]f32{{rect[0], rect[1]}, {rect[2], rect[1]}, {rect[2], rect[3]}, {rect[0], rect[3]}}
		ok := true
		for c in corners {
			p, hit_ok := mat4_transform_point(world, c)
			if !hit_ok {
				ok = false
				break
			}
			x0 = min(x0, p[0]); y0 = min(y0, p[1])
			x1 = max(x1, p[0]); y1 = max(y1, p[1])
		}
		if ok {
			hit_rect = {x0, y0, x1, y1}
		}
	}
	if len(items) < cap(items) {
		append(items, Hit_Entry{id = id, rect = rect, hit_rect = hit_rect, clip_rect = clip_rect, inv_world = inv, exact = use_exact, seq = seq, flags = flags, scroll_id = scroll_id, drop_id = drop_id, kind = kind, tree_depth = tree_depth})
		return
	}
	// Full: overwrite the oldest (lowest seq) slot as a ring.
	win.need_grow_hit_tree = true
	items[win.hit_tree.head] = Hit_Entry{id = id, rect = rect, hit_rect = hit_rect, clip_rect = clip_rect, inv_world = inv, exact = use_exact, seq = seq, flags = flags, scroll_id = scroll_id, drop_id = drop_id, kind = kind, tree_depth = tree_depth}
	win.hit_tree.head = (win.hit_tree.head + 1) % u32(cap(items))
	win.hit_tree.wrapped = true
}

// scroll_owner_of returns the box's nearest .Scrollable ancestor-or-self.
// A .Floating boundary stops the walk: a popup over a scroll area must not
// scroll the content underneath it.
@(private)
scroll_owner_of :: proc(b: ^Box) -> Box_ID {
	for n := b; n != nil; n = n.parent {
		if .Scrollable in n.flags {
			return n.id
		}
		if .Floating in n.flags {
			break
		}
	}
	return 0
}

// drop_owner_of returns the nearest `.drop_target` ancestor-or-self. Floating
// roots do not inherit a drop target from the window beneath them.
@(private)
drop_owner_of :: proc(b: ^Box) -> Box_ID {
	for n := b; n != nil; n = n.parent {
		if n.drop_target {
			return n.id
		}
		if .Floating in n.flags {
			break
		}
	}
	return 0
}

// hit_tree_build rebuilds the snapshot from the current frame's placed boxes,
// recording each node's Scene recording sequence (§3.4).
hit_tree_build :: proc(cx: ^Context) {
	win := cx.win
	clear(&win.hit_tree.items)
	win.hit_tree.head = 0
	win.hit_tree.wrapped = false
	seq: u32 = 0
	record :: proc(win: ^Window, b: ^Box, seq: ^u32) {
		if b == nil {
			return
		}
		// Only interactive boxes enter the tree; Clip still restricts children.
		// Scrollable containers are included so wheel routing can find them
		// (§3.3): a container needs no click handler to receive scroll.
		// §14 (M11): drop targets are hit-testable too, so a release can find
		// the box under the pointer.
		if (.Clickable in b.flags || .Focusable in b.flags || .Scrollable in b.flags || b.drop_target || b.cursor != .Default) && .Disabled not_in b.flags {
			// §3.4: the clickable rect is the box intersected with its clip.
			hit_tree_record(win, b.id, b.rect, seq^, b.flags, scroll_owner_of(b), drop_owner_of(b), world = b.world, clip_rect = box_screen_clip(b), exact = true, tree_depth = b.tree_depth)
		}
		seq^ += 1
	}
	for b := cx.root_box; b != nil; b = next_in_tree(b) {
		record(win, b, &seq)
	}
	// §4 (M8): the bar's track/thumb enter the hit tree after their root's
	// content, so the thumb wins where both overlap the pointer.
	for b := cx.root_box; b != nil; b = next_in_tree(b) {
		record_scrollbar_hits(cx, win, b, &seq)
	}
	for i in 0 ..< cx.floating_count {
		f := cx.floating_roots[i]
		// §3.3.5: the modal root's own seq bounds the Tab cycle to its subtree.
		if .Modal_Dialog in f.key_ctx_bits {
			win.modal_root_seq = seq
		}
		record_floating_subtree(win, f, &seq)
		for b := f; b != nil; b = next_in_tree(b) {
			if b != f && !is_descendant_of(b, f) {
				break
			}
			record_scrollbar_hits(cx, win, b, &seq)
		}
	}
}

// hit_test_entry returns the topmost hit entry containing `p` (§3.4: highest
// seq, i.e. last drawn). hit_test is the id-only shorthand.
hit_entry_contains :: proc(e: Hit_Entry, p: [2]f32) -> bool {
	if e.exact {
		lp, ok := mat4_transform_point(e.inv_world, p)
		if !ok || !rect_contains(e.rect, lp) {
			return false
		}
		return rect_contains(e.clip_rect, p)
	}
	return rect_contains(e.hit_rect, p)
}

hit_test_entry :: proc(win: ^Window, p: [2]f32) -> (e: Hit_Entry, ok: bool) {
	best_seq: u32 = 0
	for cand in win.hit_tree.items {
		if hit_entry_contains(cand, p) {
			if !ok || cand.seq >= best_seq {
				best_seq = cand.seq
				e = cand
				ok = true
			}
		}
	}
	return
}

// hit_test returns the topmost clickable entry containing `p`.
hit_test :: proc(win: ^Window, p: [2]f32) -> (id: Box_ID, ok: bool) {
	e, found := hit_test_entry(win, p)
	return e.id, found
}

@(private)
tree_scope_ok :: proc(win: ^Window, e: Hit_Entry) -> bool {
	if .Modal_Dialog not_in win.focus_ctx_bits || win.modal_root_id == 0 {
		return true
	}
	return e.seq >= win.modal_root_seq || e.id == win.modal_root_id
}

// tree_focus_target resolves navigation against the previous frame's hit tree.
// seq is document order; the snapshot is a ring, so slice order is unreliable
// after it wraps.
@(private)
tree_focus_target :: proc(win: ^Window, current: Box_ID, vk: u16) -> (target: Box_ID, handled: bool) {
	first, last: Box_ID
	first_seq, last_seq: u32
	cur_seq: u32
	have_current := false
	present := current == 0
	for e in win.hit_tree.items {
		if e.id == current {
			present = true
		}
		if .Tree_Row not_in e.flags || .Disabled in e.flags || !tree_scope_ok(win, e) {
			continue
		}
		if first == 0 || e.seq < first_seq {
			first, first_seq = e.id, e.seq
		}
		if last == 0 || e.seq > last_seq {
			last, last_seq = e.id, e.seq
		}
		if e.id == current {
			have_current = true
			cur_seq = e.seq
		}
	}
	if current == 0 || !present {
		if first == 0 {
			return 0, false
		}
		switch vk {
		case VK_DOWN, VK_HOME:
			return first, true
		case VK_UP, VK_END:
			return last, true
		}
		return 0, false
	}
	if !have_current {
		return 0, false
	}
	prev, next: Box_ID
	prev_seq, next_seq: u32
	for e in win.hit_tree.items {
		if e.id == current || .Tree_Row not_in e.flags || .Disabled in e.flags || !tree_scope_ok(win, e) {
			continue
		}
		if e.seq < cur_seq {
			if prev == 0 || e.seq > prev_seq {
				prev, prev_seq = e.id, e.seq
			}
		} else if e.seq > cur_seq {
			if next == 0 || e.seq < next_seq {
				next, next_seq = e.id, e.seq
			}
		}
	}
	switch vk {
	case VK_UP:
		return prev, true
	case VK_DOWN:
		return next, true
	case VK_HOME:
		return first, true
	case VK_END:
		return last, true
	}
	return 0, false
}

// tree_row_neighbour walks the hit tree around the focused tree row. dir > 0
// finds the first row after it nested one level deeper (its first child);
// dir < 0 finds the last row before it nested one level shallower (its parent).
// tree_node's Right and Left use it so the recursive builder needs no row list.
tree_row_neighbour :: proc(win: ^Window, current: Box_ID, dir: int) -> Box_ID {
	if win == nil || current == 0 || dir == 0 {
		return 0
	}
	cur_seq: u32
	cur_depth: u8
	found := false
	for e in win.hit_tree.items {
		if e.id == current {
			cur_seq, cur_depth = e.seq, e.tree_depth
			found = true
			break
		}
	}
	if !found {
		return 0
	}
	best: Box_ID
	best_seq: u32
	for e in win.hit_tree.items {
		if e.id == current || .Tree_Row not_in e.flags || .Disabled in e.flags || !tree_scope_ok(win, e) {
			continue
		}
		if dir > 0 {
			if e.seq > cur_seq && e.tree_depth > cur_depth && (best == 0 || e.seq < best_seq) {
				best, best_seq = e.id, e.seq
			}
		} else if e.seq < cur_seq && e.tree_depth < cur_depth && (best == 0 || e.seq > best_seq) {
			best, best_seq = e.id, e.seq
		}
	}
	return best
}

@(private)
tree_nav_take :: proc(cx: ^Context, vk: u16) -> bool {
	if cx.input.consumed {
		return false
	}
	if vk != VK_UP && vk != VK_DOWN && vk != VK_HOME && vk != VK_END {
		return false
	}
	target, handled := tree_focus_target(cx.win, cx.win.focus_id, vk)
	if !handled {
		return false
	}
	cx.win.focus_via_keyboard = true
	if target != 0 {
		cx.win.focus_id = target
	}
	cx.input.consumed = true
	return true
}

// route_input performs the frame-start preroute (§3.3 step 3). It runs before
// build, using only the previous frame's hit tree, and never touches ^Box.
route_input :: proc(cx: ^Context) {
	win := cx.win
	inp := &cx.input
	inp.click_count = 0
	win.input_scrolled = inp.scroll_delta != {0, 0}
	win.tooltip_visible = false

	// §3.3 (M8): Tab/Shift+Tab are framework-reserved unless the focused widget
	// explicitly opts in via .Accepts_Tab (e.g. list indent inside a rich text
	// editor). Move focus and strip the chord otherwise.
	if inp.key_count > 0 {
		focused_accepts_tab := false
		if win.focus_id != 0 {
			for e in win.hit_tree.items {
				if e.id == win.focus_id {
					focused_accepts_tab = .Accepts_Tab in e.flags
					break
				}
			}
		}
		k := 0
		for i in 0 ..< inp.key_count {
			chord := inp.key_chords[i]
			if !focused_accepts_tab && chord.vk_code == VK_TAB &&
			   .Ctrl not_in chord.mods && .Alt not_in chord.mods && .Super not_in chord.mods {
				focus_next(cx, .Shift in chord.mods)
				win.focus_via_keyboard = true
				continue
			}
			if chord.mods == {} && tree_nav_take(cx, chord.vk_code) {
				continue
			}
			inp.key_chords[k] = chord
			k += 1
		}
		inp.key_count = k
	}

	// §3.3: the press target lives on the Window so a release arriving in a
	// later frame still matches. press_id is set here and consumed by the
	// release branch of a subsequent frame.
	for i in 0 ..< inp.mouse_event_count {
		ev := inp.mouse_events[i]
		if ev.down {
			if win.pointer_capture == 0 {
				if e, ok := hit_test_entry(win, ev.pos); ok {
					win.pointer_capture = e.id
					win.press_id = e.id
					win.press_button = ev.button
					win.press_mods = ev.mods
					// §3.3 (M8): pressing focusable content focuses it; pressing
					// anything else (a button, a scrollbar, empty space) drops the
					// previous focus so typing never goes to a field behind.
					// .Keep_Focus (formatting toolbars) preserves win.focus_id.
					if .Keep_Focus in e.flags {
						// Preserve existing focus.
					} else if .Focusable in e.flags {
						win.focus_id = e.id
						win.focus_via_keyboard = false
					} else if .Modal_Dialog not_in win.focus_ctx_bits {
						// Inside a modal, pressing a non-focusable widget (a
						// checkbox, a menu row, the scrim) must not drop the
						// popup's focus: Escape and the Tab trap depend on it.
						win.focus_id = 0
					}
					// §4 (M8): synthetic scrollbar parts. The thumb latches a
					// drag; the track pages toward the click.
					switch e.kind {
					case .Scroll_Thumb:
						win.thumb_owner = e.scroll_id
						win.thumb_anchor = {ev.pos[0] - e.rect[0], ev.pos[1] - e.rect[1]}
					case .Scroll_Track:
						scrollbar_track_page(cx, win, e, ev.pos)
					case .Box:
					}
				} else if .Modal_Dialog not_in win.focus_ctx_bits {
					win.focus_id = 0
					win.focus_via_keyboard = false
				}
			}
		} else {
			if win.pointer_capture != 0 {
				if id, ok := hit_test(win, ev.pos); ok && id == win.pointer_capture && id == win.press_id {
					count: u8 = 1
					now := win.frame_index
					if now - win.last_click_frame <= DOUBLE_CLICK_FRAMES && win.last_click_id == id {
						count = min(2, win.last_click_count + 1)
					}
					win.last_click_id = id
					win.last_click_frame = now
					win.last_click_count = count
					if inp.click_count < len(inp.clicks) {
						inp.clicks[inp.click_count] = Click_Result{id = id, button = ev.button, click_count = count}
						inp.click_count += 1
					}
				}
				win.pointer_capture = 0
				win.press_id = 0
			}
		}
	}

	// §4 (M8): thumb drag. The capture stays on the synthetic thumb id while
	// held, so the mapping runs every frame even without new mouse events.
	if win.thumb_owner != 0 {
		if .Left in inp.buttons_down {
			st := cache_get(&win.box_cache, win.thumb_owner, win.frame_index)
			ax := int(st.scroll_axis)
			if ax > 1 {
				// Two-axis container: the synthetic thumb id names the bar the
				// drag started on; otherwise fall back to the primary axis.
				ax = 1
				if a, ok := scrollbar_part_axis(win.thumb_owner, win.pointer_capture); ok {
					ax = int(a)
				}
			}
			track_len := ax == 0 ? st.scrollbar_track[2] - st.scrollbar_track[0] : st.scrollbar_track[3] - st.scrollbar_track[1]
			grab_len := ax == 0 ? st.scrollbar_grab[2] - st.scrollbar_grab[0] : st.scrollbar_grab[3] - st.scrollbar_grab[1]
			travel := track_len - grab_len
			if travel > 0.5 {
				pos := inp.mouse_pos[ax] - win.thumb_anchor[ax] - st.scrollbar_track[ax]
				st.target_scroll[ax] = clamp(pos / travel, 0, 1) * st.scroll_max[ax]
				st.scroll_offset[ax] = st.target_scroll[ax]
			}
		} else {
			win.thumb_owner = 0
		}
	}

	// §3.3: hot id is the capture target while captured, else what is under the
	// last mouse position.
	if win.pointer_capture != 0 {
		win.hot_id = win.pointer_capture
	} else if id, ok := hit_test(win, inp.mouse_pos); ok {
		win.hot_id = id
	} else {
		win.hot_id = 0
	}

	// §3.3 (M8): the wheel goes to the nearest scrollable of the topmost entry
	// under the pointer (the capture target while dragging), so a popup over a
	// scroller swallows the wheel instead of leaking it to the content below.
	// The delta lands on target_scroll; scroll_offset converges in push_box.
	if inp.scroll_delta != {0, 0} {
		target: Hit_Entry
		found := false
		if win.pointer_capture != 0 {
			for e in win.hit_tree.items {
				if e.id == win.pointer_capture {
					target = e
					found = true
					break
				}
			}
		} else {
			target, found = hit_test_entry(win, inp.mouse_pos)
		}
		if found && target.scroll_id != 0 {
			st := cache_get(&win.box_cache, target.scroll_id, win.frame_index)
			if st.scroll_axis == SCROLL_AXIS_BOTH {
				// Each wheel component lands on its own axis; the nearest
				// scroller still swallows the whole delta, as on one axis.
				moved := false
				for ax in 0 ..< 2 {
					d := inp.scroll_delta[ax]
					before := st.target_scroll[ax]
					st.target_scroll[ax] = clamp(before + d, 0, st.scroll_max[ax])
					if st.target_scroll[ax] != before {
						moved = true
					}
				}
				if moved {
					request_frame_in(cx, 1.0 / 120.0)
				}
				inp.scroll_delta = {0, 0}
			} else {
				ax := int(st.scroll_axis)
				before := st.target_scroll[ax]
				st.target_scroll[ax] = clamp(before + inp.scroll_delta[ax], 0, st.scroll_max[ax])
				if st.target_scroll[ax] != before {
					request_frame_in(cx, 1.0 / 120.0)
				}
				inp.scroll_delta = {0, 0}
			}
		}
	}
}

DOUBLE_CLICK_FRAMES :: u64(30)

// scrollbar_track_page moves the target one viewport toward the click.
@(private)
scrollbar_track_page :: proc(cx: ^Context, win: ^Window, e: Hit_Entry, pos: [2]f32) {
	if e.scroll_id == 0 {
		return
	}
	st := cache_get(&win.box_cache, e.scroll_id, win.frame_index)
	ax := int(st.scroll_axis)
	if ax > 1 {
		// Two-axis container: page the bar that was clicked.
		ax = 1
		if a, ok := scrollbar_part_axis(e.scroll_id, e.id); ok {
			ax = int(a)
		}
	}
	page := max(0, (ax == 0 ? st.prev_rect[2] - st.prev_rect[0] : st.prev_rect[3] - st.prev_rect[1]))
	if page <= 0 {
		return
	}
	dir: f32 = 1
	if pos[ax] < st.scrollbar_grab[ax] {
		dir = -1
	}
	before := st.target_scroll[ax]
	st.target_scroll[ax] = clamp(before + dir * page, 0, st.scroll_max[ax])
	if st.target_scroll[ax] != before {
		request_frame_in(cx, 1.0 / 120.0)
	}
}

// record_floating_subtree walks exactly one floating root's subtree, honouring
// nested floating children (which are recorded at their own sorted position).
record_floating_subtree :: proc(win: ^Window, f: ^Box, seq: ^u32) {
	for b := f; b != nil; b = next_in_tree(b) {
		if b != f && b.parent == nil {
			break
		}
		if b != f && !is_descendant_of(b, f) {
			break
		}
		if (.Clickable in b.flags || .Focusable in b.flags || b.drop_target) && .Disabled not_in b.flags {
			hit_tree_record(win, b.id, b.rect, seq^, b.flags, scroll_owner_of(b), drop_owner_of(b), world = b.world, clip_rect = box_screen_clip(b), exact = true, tree_depth = b.tree_depth)
		}
		seq^ += 1
	}
}

is_descendant_of :: proc(b, ancestor: ^Box) -> bool {
	for n := b.parent; n != nil; n = n.parent {
		if n == ancestor {
			return true
		}
	}
	return false
}

// focus_next implements Tab/Shift+Tab traversal over the previous frame's hit
// tree in document order (§3.3 step 5), restricted to Modal_Dialog when the
// focused path declares it.
focus_next :: proc(cx: ^Context, backwards: bool) {
	win := cx.win
	n := len(win.hit_tree.items)
	if n == 0 {
		win.focus_id = 0
		return
	}
	// Sort-free scan: entries are appended in draw order, which is document
	// order for the non-floating tree.
	current := -1
	for i in 0 ..< n {
		if win.hit_tree.items[i].id == win.focus_id {
			current = i
			break
		}
	}
	modal := .Modal_Dialog in win.focus_ctx_bits
	step := backwards ? -1 : 1
	idx := current
	for _ in 0 ..< n {
		idx += step
		if idx < 0 {
			idx = n - 1
		}
		if idx >= n {
			idx = 0
		}
		e := win.hit_tree.items[idx]
		if .Focusable not_in e.flags || .Disabled in e.flags {
			continue
		}
		// §3.3.5: under a modal, focus stays inside the modal subtree. The
		// current frame's focused path carries Modal_Dialog, so fall back to
		// the entry that was drawn after the modal root (floating roots are
		// recorded last; a modal is a floating root by convention).
		if modal && win.modal_root_id != 0 {
			// Entries after the modal root's own entry belong to the modal
			// subtree (floating roots are recorded after the flow). Skip
			// entries before the modal root unless the modal is the entry.
			if e.seq < win.modal_root_seq && e.id != win.modal_root_id {
				continue
			}
		}
		win.focus_id = e.id
		return
	}
	win.focus_id = 0
}

// key_action resolves the first matching binding for this frame's chords
// (§3.5) and dispatches it. A chord a binding handled is removed from the
// frame's input, so a focused text field never also inserts it (a plain-key
// shortcut would otherwise type its letter).
key_action :: proc(cx: ^Context) -> bool {
	win := cx.win
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		handled := false
		for bind in cx.app.keymaps {
			if bind.chord.vk_code != chord.vk_code {
				continue
			}
			if bind.chord.mods != chord.mods {
				continue
			}
			if win.focus_ctx_bits & bind.req_bits != bind.req_bits {
				continue
			}
			if win.focus_ctx_bits & bind.forbid_bits != {} {
				continue
			}
			if cx.app.shortcut_handler != nil {
				handled = cx.app.shortcut_handler(cx, bind.action)
			}
			if handled {
				break
			}
		}
		if handled {
			for j in i + 1 ..< cx.input.key_count {
				cx.input.key_chords[j - 1] = cx.input.key_chords[j]
			}
			cx.input.key_count -= 1
			return true
		}
	}
	return false
}
