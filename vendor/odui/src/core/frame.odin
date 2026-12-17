package odui_core

import "base:runtime"
import "core:math"
import "core:mem"
import "core:time"
import "core:mem/virtual"

import odui_base "odui:base"
import odui_shape "odui:text/shape"

// §2.1 frame driver: arena temp scope, input copy, id_occ allocation, build,
// optional single rebuild pass, layout, hit-tree rebuild, scene recording.

// frame_profile is a per-stage microsecond breakdown of the last frame:
// [0] build, [1] layout, [2] hit tree, [3] scene, [4] measure, [5] arrange,
// [6] arena rewind, [7] place. Read by cmd/bench and scripts/verify.odin.
frame_profile: [8]f64

FRAME_RESERVE :: 32 * mem.Megabyte
FRAME_COMMIT :: 512 * mem.Kilobyte
PRIM_MIN_CAP :: 4096
HIT_TREE_INIT_CAP :: 4096
OBS_LIST_INIT_CAP :: 256

window_create :: proc(
	app: ^App,
	win_idx: u8,
	physical_size: [2]i32,
	dpi_scale: f32,
	root_view: proc(cx: ^Context, root_data: rawptr),
	root_data: rawptr,
	backend: ^Render_Backend,
) -> ^Window {
	assert(win_idx < MAX_WINDOWS)
	win := new(Window, app.allocator)
	win.win_idx = win_idx
	win.dpi_scale = dpi_scale
	win.physical_size = physical_size
	win.root_view = root_view
	win.root_data = root_data
	win.backend = backend

	err := virtual.arena_init_static(&win.frame_arena, FRAME_RESERVE, FRAME_COMMIT)
	assert(err == nil, "Failed to reserve/commit Window frame_arena")
	// §0.2: UI build and the render context are strictly single-threaded per window.
	odui_base.arena_set_single_thread(&win.frame_arena)

	cache_init(&win.box_cache, CACHE_DEFAULT_CAP, app.allocator)
	win.hit_tree.items = make([dynamic]Hit_Entry, 0, HIT_TREE_INIT_CAP, app.allocator)
	win.observed_slots = make([dynamic]^Slot_Header, 0, OBS_LIST_INIT_CAP, app.allocator)
	win.obs_overflow = make([dynamic]^Slot_Header, 0, 16, app.allocator)
	win.scene.primitives = nil
	win.scene.transforms = nil
	win.scene.prim_count = 0
	win.scene.batch_count = 0

	app.windows[win_idx] = win
	app.active_win_mask |= u64(1) << uint(win_idx)
	return win
}

window_destroy :: proc(app: ^App, win: ^Window) {
	if win == nil {
		return
	}
	app.active_win_mask &~= u64(1) << uint(win.win_idx)
	app.dirty_win_mask &~= u64(1) << uint(win.win_idx)
	app.windows[win.win_idx] = nil
	delete(win.hit_tree.items)
	delete(win.observed_slots)
	delete(win.obs_overflow)
	delete(win.long_text)
	delete(win.debug_prims)
	cache_destroy(&win.box_cache)
	virtual.arena_destroy(&win.frame_arena)
	free(win, app.allocator)
}

// window_publish_dropped_files copies the platform pump's bounded staging into
// the window-owned store and refreshes the string views. Copying only the
// filled paths keeps the per-frame cost proportional to the drop, not to
// DROPPED_FILE_CAP * DROPPED_PATH_CAP. The UI reads win.dropped_files after
// this call; nothing points at the platform Window_State.
window_publish_dropped_files :: proc(win: ^Window, src: ^Dropped_Files) {
	if win == nil || src == nil {
		return
	}
	dst := &win.dropped_files
	dst.count = 0
	dst.overflow = src.overflow
	dst.drag_over = src.drag_over
	dst.drag_pos_px = src.drag_pos_px
	dst.drag_pos_valid = src.drag_pos_valid
	n := clamp(src.count, 0, DROPPED_FILE_CAP)
	for i in 0 ..< n {
		path_len := clamp(src.lens[i], 0, DROPPED_PATH_CAP)
		copy(dst.paths[i][:path_len], src.paths[i][:path_len])
		dst.lens[i] = path_len
	}
	dst.count = n
	odui_base.dropped_files_publish(dst)
}

// render_window_frame is the whole per-window frame (§2.1.3 ordering is
// mandatory: temp_begin -> input copy -> id_occ -> root_view).
render_window_frame :: proc(app: ^App, win: ^Window, dt: f32) {
	fs := (^odui_shape.Font_System)(app.font_system)

	// Invariant (§2.1): inside a frame, context.temp_allocator is the window's
	// frame arena (rewound + zeroed at frame end). The platform/host thread's
	// default temp allocator is a heap-backed arena that is never wound back;
	// left in place, every per-frame temp allocation (native shaping lines,
	// text layout scratch, ...) accumulates for the life of the process.
	// Save/restore around the frame; also rewind any temp the caller leaked
	// between frames via a temp scope on the saved allocator.
	saved_temp_allocator := context.temp_allocator
	// Capture a temp scope on the caller's allocator BEFORE swapping: if it is
	// the runtime default arena, temp_end rewinds everything allocated from it
	// during this frame (allocations made between frames by the host loop stay
	// below the mark). For foreign allocators the scope is empty and ending
	// it is a no-op.
	temp_scope := runtime.default_temp_allocator_temp_begin()
	context.temp_allocator = virtual.arena_allocator(&win.frame_arena)
	defer {
		context.temp_allocator = saved_temp_allocator
		runtime.default_temp_allocator_temp_end(temp_scope)
	}

	// §11: frame clock and a fresh deadline. Widgets accumulate requests during
	// the frame; the host reads the earliest one through window_wake_in_ms().
	now := app.now_ns
	win.using_wall_clock = now == 0
	if now == 0 {
		now = time.now()._nsec
	}
	win.now_ns = now
	win.wake_at_ns = 0
	win.cursor = .Default // §12 (M9): widgets re-request each frame
	win.root_opaque_bg = false // §4.3: recomputed during the place pass

	// 1. arena rewind
	outer := odui_base.guard_begin(&win.frame_arena, &win.frame_guard)

	// 2. input copy (must happen after temp_begin, §2.1.3)
	cx: Context
	cx.app = app
	cx.win = win
	cx.dt = clamp(dt, 0.0001, 0.05)
	cx.dpi_scale = win.dpi_scale
	cx.arena = &win.frame_arena
	cx.fs = fs
	cx.theme = app.theme != nil ? app.theme : &DEFAULT_DARK
	m := cx.theme.metrics
	win.anim_k = frame_k(cx.dt, m.anim_tau_s)
	win.scroll_k = frame_k(cx.dt, m.scroll_tau_s)
	win.fade_k = frame_k(cx.dt, m.fade_tau_s)
	// Ruling (Task 5): physical_size is the window's authoritative size, set by
	// the platform layer (WM_SIZE) or the headless test harness. Do not clobber.
	cx.input = win.pending_input
	// §2.3: refresh drop views against this window's own bytes, even when a
	// headless harness populated dropped_files directly instead of using the
	// platform publish helper.
	odui_base.dropped_files_publish(&win.dropped_files)
	// §6: only this frame's focused field may publish a caret; a lost focus
	// must not leave the IME candidate window at a stale position.
	win.ime_caret_valid = false
	if win.caret_blink_ns == 0 || cx.input.key_count > 0 || cx.input.text_len > 0 || cx.input.mouse_event_count > 0 {
		win.caret_blink_ns = win.now_ns
	}
	// §2.1.3: a commit that overflowed the platform's inline buffer was staged
	// in win.long_text (the full string, not just the tail). Copy it into the
	// frame arena, then release the staging buffer; the platform transferred
	// ownership of that buffer at frame start.
	if len(win.long_text) > 0 {
		n := len(win.long_text)
		bytes, err := virtual.arena_alloc(&win.frame_arena, uint(n), 8)
		if err == nil {
			copy(bytes, win.long_text[:])
			cx.input.text_utf8 = string(bytes)
			cx.input.text_len = n
		} else {
			cx.input.text_utf8 = ""
			cx.input.text_len = 0
		}
		delete(win.long_text)
		win.long_text = {}
	} else {
		if cx.input.text_len > len(cx.input.text_inline) {
			cx.input.text_len = len(cx.input.text_inline)
		}
		// Re-point inline string views at the copied struct (§2.1.3).
		cx.input.text_utf8 = string(cx.input.text_inline[:cx.input.text_len])
	}
	cx.input.ime_comp_utf8 = string(cx.input.ime_inline[:cx.input.ime_len])

	// 3. id_occ from the arena; free space is zero, so no explicit clear.
	occ_cap := id_occ_capacity(win.prev_box_peak)
	occ_bytes, occ_err := virtual.arena_alloc(
		&win.frame_arena, uint(occ_cap * (size_of(u64) + size_of(u32))), 8,
	)
	if occ_err != nil {
		win.arena_overflowed = true
		odui_base.guard_end(&win.frame_arena, &win.frame_guard, outer)
		return
	}
	occ_keys := mem.slice_ptr((^u64)(raw_data(occ_bytes)), occ_cap)
	occ_counts := mem.slice_ptr((^u32)(raw_data(occ_bytes[occ_cap * 8:])), occ_cap)
	cx.id_occ = Id_Occ_Table{keys = occ_keys, counts = occ_counts}

	// The primitive buffer also lives in this frame's arena, so the pointer from
	// the previous frame is dangling the moment id_occ was allocated above.
	// §2.1.5 re-allocates it at frame start; reset here so ensure_prim_buffer
	// cannot reuse a range that now belongs to id_occ.
	win.scene.primitives = nil
	win.scene.transforms = nil

	// §2.1.5 / §3.4: grow the hit snapshot outside the frame once it overflows.
	if win.need_grow_hit_tree {
		reserve(&win.hit_tree.items, cap(win.hit_tree.items) * 2)
		win.need_grow_hit_tree = false
	}

	// §2.4: grow the observer list outside the frame when it overflowed, and
	// fold the overflowed slots into the main list so next frame's unsubscribe
	// covers them all.
	if win.need_grow_obs_list {
		reserve(&win.observed_slots, cap(win.observed_slots) * 2)
		append(&win.observed_slots, ..win.obs_overflow[:])
		win.need_grow_obs_list = false
	}

	// Frame-start bookkeeping: precise O(K) unsubscribe (§2.4), cache sweep,
	// prerouted clicks against last frame's hit tree (§3.3).
	window_unobserve_all(win)
	_ = cache_sweep(&win.box_cache, win.frame_index, max(1, len(win.box_cache.entries) / 64))
	if cache_needs_rehash(&win.box_cache) {
		cache_rehash(&win.box_cache)
	}
	route_input(&cx)
	// §21: consume queued AT invoke/focus requests. route_input already zeroed
	// the prerouted click list, so the synthetic click is this frame's only one.
	a11y_apply_requests(&cx)
	// §14 (M11): shortcuts resolve before build. Focus contexts are the
	// previous frame's (§3.5), so a binding never depends on this frame's tree.
	_ = key_action(&cx)
	drag_update(&cx)

	// 4. build. The rebuild pass rewinds to just after the input copy.
	rebuild_mark := odui_base.guard_begin(&win.frame_arena, &win.frame_guard)
	cx.id_seed_stack[0] = u64(win.win_idx) + 1
	cx.parent_stack[0] = nil
	cx.clip_stack[0] = [4]f32{0, 0, f32(win.physical_size[0]), f32(win.physical_size[1])}
	cx.bg_lum_stack[0] = 0
	cx.parent_depth = 0
	cx.scope_count = 0
	cx.prim_world = MAT4_IDENTITY
	cx.prim_clip = {}
	cx.build_pass = 1
	cx.state_dirty = false
	win.arena_overflowed = false
	win.tree_has_wrap = false
	cx.id_memo = {}
	// §21: per-frame a11y scratch. Annotations are append-only for this build
	// (a rebuild pass appends again and the latest match wins), live messages
	// last exactly one frame, and the collected tree starts empty.
	cx.a11y_anno_count = 0
	cx.a11y_live.count = 0
	cx.a11y.count = 0

	tb0 := time.tick_now()
	if win.root_view != nil {
		win.root_view(&cx, win.root_data)
	}
	frame_profile[0] = time.duration_microseconds(time.tick_diff(tb0, time.tick_now()))

	// §3.3 step 1: at most one rebuild when state changed during build pass 1.
	// Do not gate on !cx.input.consumed: focused widgets (text_input, text_area,
	// form_row label click, calendar, etc.) legitimately set cx.input.consumed
	// during pass 1 before calling mark_state_dirty so later siblings ignore the
	// same input, yet still need pass 2 so earlier siblings reflect the mutation
	// on the same frame. Pass 2 itself sets cx.input.consumed = true and runs at
	// most once.
	if cx.state_dirty {
		// Rewind the box tree and re-zero the occurrence table (it lives before
		// the rebuild mark, so temp_end does not clear it).
		odui_base.guard_end(&win.frame_arena, &win.frame_guard, rebuild_mark)
		mem.zero_slice(cx.id_occ.keys)
		mem.zero_slice(cx.id_occ.counts)
		cx.id_occ_overflow = 0
		cx.root_box = nil
		cx.floating_count = 0
		cx.popup_top_z = 0
		cx.id_memo.valid = false
		cx.parent_depth = 0
		cx.scope_count = 0
		cx.disabled_depth = 0
		cx.last_box_id = 0
		cx.a11y_anno_count = 0
		cx.build_pass = 2
		cx.state_dirty = false
		cx.input.consumed = true
		cx.dt = 0
		rebuild_mark = odui_base.guard_begin(&win.frame_arena, &win.frame_guard)
		if win.root_view != nil {
			win.root_view(&cx, win.root_data)
		}
	}

	// 5. layout + hit tree + scene.
	t0 := time.tick_now()
	layout_solve(&cx)
	t1 := time.tick_now()
	// Publish this frame's rect to stateful boxes' cached state so widgets that
	// need their own geometry during build (slider drag, hover math) can read
	// last frame's rect. Done outside the layout timing window.
	for b := cx.root_box; b != nil; b = next_in_tree(b) {
		if b.state != nil {
			b.state.prev_rect = b.rect
			box_publish_world(b)
		}
	}
	// Floating roots are structurally outside the flow chain (§3.1.6), so the
	// walk above never reaches them; publish their subtrees too, or a stateful
	// floating box (the demo's dock overlay panes) reads an all-zero prev_rect
	// forever and any geometry it drives (drag hit-tests) can never engage.
	for i in 0 ..< cx.floating_count {
		for b := cx.floating_roots[i]; b != nil; b = next_in_tree(b) {
			if b.state != nil {
				b.state.prev_rect = b.rect
				box_publish_world(b)
			}
		}
	}
	// §8 T4.4: probe the box under the persistent pointer after layout (build
	// has no rects yet), so the inspector panel shows last frame's box model.
	if win.inspector_enabled {
		if cx.input.mouse_pos_valid {
			win.insp_mouse_pos = cx.input.mouse_pos
		}
		p := probe_box(cx.root_box, win.insp_mouse_pos)
		win.insp_probe = p
		win.insp_dirty_valid = false
		if p.found {
			d := p.rect
			if win.insp_hover_valid {
				d = {
					min(d[0], win.insp_hover_rect[0]),
					min(d[1], win.insp_hover_rect[1]),
					max(d[2], win.insp_hover_rect[2]),
					max(d[3], win.insp_hover_rect[3]),
				}
				win.insp_dirty_valid = d[2] > d[0] && d[3] > d[1]
			}
			win.insp_hover_rect = p.rect
			win.insp_hover_valid = true
			win.insp_dirty_rect = d
		} else {
			win.insp_hover_valid = false
		}
	}
	hit_tree_build(&cx)
	t2 := time.tick_now()
	record_scene(&cx)
	// §14 (M11): the ghost sits above the app's floating layers.
	emit_drag_ghost(&cx)
	drag_frame_end(&cx)
	t3 := time.tick_now()
	frame_profile[1] = time.duration_microseconds(time.tick_diff(t0, t1))
	frame_profile[2] = time.duration_microseconds(time.tick_diff(t1, t2))
	frame_profile[3] = time.duration_microseconds(time.tick_diff(t2, t3))

	// §4.4: submit the recorded scene BEFORE the arena rewind. The primitives
	// live in the frame arena, so a flush after frame_end would upload zeros.
	if win.backend != nil && win.backend.flush_batches != nil {
		win.backend.flush_batches(win.backend.user_data, win)
	}

	win.prev_box_peak = max(win.prev_box_peak, count_boxes(cx.root_box))
	// Inspector snapshot: copy before the arena rewind invalidates the buffer.
	if len(win.debug_prims) < win.scene.prim_count {
		resize(&win.debug_prims, win.scene.prim_count)
	}
	copy(win.debug_prims[:win.scene.prim_count], win.scene.primitives[:win.scene.prim_count])
	win.debug_prim_count = win.scene.prim_count
	win.prev_prim_peak = max(win.prev_prim_peak, win.scene.prim_count)

	// §21: publish this frame's semantic tree to the host accessibility bridge.
	// It must run before the arena rewind: a11y entry names/values are
	// frame-lifetime slices, and the bridge copies what it keeps.
	if win.a11y_sync != nil {
		win.a11y_sync(&cx)
	}
	// §21: a write nobody claimed this frame targets a node that is gone (a
	// closed popup, a switched page, a virtualized row). Drop it silently rather
	// than carry it into the next frame and write into an unrelated field.
	win.a11y_value_req = 0
	win.a11y_value_len = 0
	win.a11y_range_req = 0
	win.a11y_range_val = 0

	// §2.3: a dropped-file batch is published for exactly one build. The
	// paths stay in window storage for the next drop to overwrite, but count
	// zeroes so a frame without a drop cannot re-report yesterday's files.
	// drag_over is live state and survives until the platform clears it.
	odui_base.dropped_files_clear(&win.dropped_files)

	// 6. frame end: rewind, poison in debug, then pre-touch outside the frame.
	// Peak is read BEFORE ending the build scope, or it would only measure the
	// pre-build allocations.
	used := odui_base.arena_frame_used(&win.frame_arena)
	te := time.tick_now()
	odui_base.guard_end(&win.frame_arena, &win.frame_guard, rebuild_mark)
	odui_base.guard_end(&win.frame_arena, &win.frame_guard, outer)
	frame_profile[6] = time.duration_microseconds(time.tick_diff(te, time.tick_now()))
	win.frame_peak = max(win.frame_peak, used)
	win.frame_index += 1

	// §5.1: the shaping cache is frame-external; advance its clock and evict
	// runs untouched for STALE_CACHE_FRAMES. Aggressive eviction (60 frames ~1s @60hz)
	// keeps memory bounded under heavy shape generation workloads (e.g. dynamic text).
	if fs != nil {
		fs.frame += 1
		if fs.frame % 60 == 0 {
			odui_shape.cache_evict(fs, 60)
		}
	}

	// §2.1.4: pre-touch commit outside the frame when usage approaches the
	// committed size.
	block := win.frame_arena.curr_block
	if block != nil && used * 10 > block.committed * 8 {
		odui_base.arena_pretouch(&win.frame_arena, max(block.committed * 2, FRAME_COMMIT))
	}

	win.pending_input = {}
	win.pending_input.text_utf8 = ""
	win.pending_input.ime_comp_utf8 = ""
	win.needs_redraw = false
}

// count_boxes counts the live tree size for id_occ sizing next frame.
// probe_box returns the deepest box containing pos whose clip also contains it
// (preorder; later boxes are drawn on top, so the last match wins).
@(private)
probe_box :: proc(root: ^Box, pos: [2]f32) -> Box_Probe {
	res: Box_Probe
	for b := root; b != nil; b = next_in_tree(b) {
		if pos[0] < b.rect[0] || pos[0] >= b.rect[2] || pos[1] < b.rect[1] || pos[1] >= b.rect[3] {
			continue
		}
		if pos[0] < b.clip_rect[0] || pos[0] >= b.clip_rect[2] || pos[1] < b.clip_rect[1] || pos[1] >= b.clip_rect[3] {
			continue
		}
		res.found = true
		res.id = b.id
		res.rect = b.rect
		res.calc_size = b.calc_size
		res.padding = b.padding
		res.gap = b.gap
		res.size_kind = {b.size_spec[0].kind, b.size_spec[1].kind}
		res.loc_file = b.loc.file_path
		res.loc_line = int(b.loc.line)
	}
	return res
}

count_boxes :: proc(root: ^Box) -> int {
	n := 0
	for b := root; b != nil; b = next_in_tree(b) {
		n += 1
	}
	return n
}

// box_publish_world snapshots the composed transform for next frame's input
// mapping. Identity boxes keep valid=false and avoid an inverse.
@(private)
box_publish_world :: proc(b: ^Box) {
	st := b.state
	if st == nil {
		return
	}
	if !b.world_transformed {
		st.prev_world_valid = false
		st.prev_inv_world = {}
		return
	}
	inv, ok := mat4_inverse(b.world)
	if !ok {
		st.prev_world_valid = false
		return
	}
	st.prev_world = b.world
	st.prev_inv_world = inv
	st.prev_world_valid = true
}

// box_screen_clip maps the layout-space clip rect through the box's world
// matrix. Untransformed boxes return b.clip_rect byte-for-byte (goldens).
// Transformed geometry uses the enclosing screen AABB because the fragment
// clip is axis-aligned; translation/scale are exact, rotation/perspective use
// the conservative AABB.
@(private)
box_screen_clip :: proc(b: ^Box) -> [4]f32 {
	if b == nil || !b.world_transformed {
		return b == nil ? [4]f32{} : b.clip_rect
	}
	r := b.clip_rect
	x0, y0 := f32(1e30), f32(1e30)
	x1, y1 := f32(-1e30), f32(-1e30)
	for c in ([4][2]f32{{r[0], r[1]}, {r[2], r[1]}, {r[2], r[3]}, {r[0], r[3]}}) {
		p, ok := mat4_transform_point(b.world, c)
		if !ok {
			return r
		}
		x0 = min(x0, p[0]); y0 = min(y0, p[1])
		x1 = max(x1, p[0]); y1 = max(y1, p[1])
	}
	return {x0, y0, x1, y1}
}

// box_clip_poly composes the exact screen-space clip for a box from every
// .Clip ancestor-or-self, each rect transformed by that box's own world, plus
// the pre-fit viewport of any .Cover image in the chain (Cover draws larger
// than its box but carries no .Clip flag). It returns the zero value (count 0
// = legacy clip_rect) when the chain is untransformed (the AABB is then exact
// and the goldens stay byte-identical), when the backend's fragment stage
// cannot consume half-planes, when the chain is deeper than MAX_CLIP_LAYERS,
// or when a quad is unusable (corner at/behind the eye, non-finite): the
// legacy conservative AABB is the safe fallback.
@(private)
box_clip_poly :: proc(cx: ^Context, b: ^Box) -> Clip_Poly {
	if b == nil || !b.world_transformed {
		return {}
	}
	win := cx.win
	if win.backend == nil {
		return {}
	}
	if hook := win.backend.exact_clip_supported; hook == nil || !hook(win.backend.user_data) {
		return {}
	}
	if win.physical_size[0] <= 0 || win.physical_size[1] <= 0 {
		return {}
	}
	quads: [MAX_CLIP_LAYERS][4][2]f32
	n := 0
	for a := b; a != nil; a = a.parent {
		clip_rect := a.rect
		has_cover := a.cover_clip_valid
		if has_cover {
			// The original viewport, not the expanded Cover draw rect.
			clip_rect = a.cover_clip_rect
		}
		if .Clip in a.flags || has_cover {
			if n >= MAX_CLIP_LAYERS {
				return {}
			}
			q, ok := clip_rect_world_quad(clip_rect, a.world)
			if !ok {
				return {}
			}
			quads[n] = q
			n += 1
		}
		// A floating root owns its frame: layout ancestors above it neither
		// transform nor clip it (compute_world_rec starts from identity).
		if .Floating in a.flags {
			break
		}
	}
	if n == 0 {
		return {}
	}
	bounds := [4]f32{0, 0, f32(win.physical_size[0]), f32(win.physical_size[1])}
	return clip_poly_chain(bounds, quads[:n])
}

// record_scene emits §4.1 primitives in draw order: normal flow preorder first,
// then the sorted floating roots (§3.4). Recording order IS compositing order.
record_scene :: proc(cx: ^Context) {
	win := cx.win
	win.scene.prim_count = 0
	win.scene.batch_count = 0
	win.scene.clip_written = 0
	win.debug_prim_flushed = 0
	cx.prim_world = MAT4_IDENTITY
	cx.prim_clip = {}

	ensure_prim_buffer :: proc(cx: ^Context) {
		win := cx.win
		// §2.1.5: allocate from the frame arena once per frame, sized to the
		// previous peak (x1.25 headroom). The arena temp_end zeroes it at frame
		// end, so reusing a stale pointer across frames is a use-after-free:
		// this must re-allocate every frame, not once at first use.
		// Double on growth (not 1.25x): a scene that overflowed last frame
		// must fit whole within ONE warm-up frame (§8 Gate 3.1 samples after
		// 3), so the headroom must outpace a 25%-per-frame creep.
		cap := max(PRIM_MIN_CAP, win.prev_prim_peak * 2)
		buf, err := virtual.arena_alloc(
			cx.arena, uint(cap * size_of(UI_Primitive)), align_of(UI_Primitive),
		)
		if err != nil {
			win.arena_overflowed = true
			return
		}
		win.scene.primitives = mem.slice_ptr((^UI_Primitive)(raw_data(buf)), cap)
		// Parallel transform buffer: exactly one Mat4 per primitive. The arena
		// zeroes free space, so an untouched scene would read zeros; the world
		// pass writes identity, and push_prim always copies the current box's
		// world (identity for everything that never opted in).
		xbuf, xerr := virtual.arena_alloc(
			cx.arena, uint(cap * size_of(Mat4)), align_of(Mat4),
		)
		if xerr != nil {
			win.arena_overflowed = true
			win.scene.transforms = nil
			return
		}
		win.scene.transforms = mem.slice_ptr((^Mat4)(raw_data(xbuf)), cap)
		// Parallel exact-clip buffer: one Clip_Poly per primitive. A flat tree
		// never needs it, so skip the allocation and upload entirely. When a
		// transform is present but the backend cannot consume half-planes, the
		// slice stays nil and every primitive keeps the legacy clip_rect.
		win.scene.clip_polys = nil
		if win.scene_has_transforms && win.backend != nil && win.backend.exact_clip_supported != nil &&
		   win.backend.exact_clip_supported(win.backend.user_data) {
			cbuf, cerr := virtual.arena_alloc(
				cx.arena, uint(cap * size_of(Clip_Poly)), align_of(Clip_Poly),
			)
			if cerr != nil {
				win.arena_overflowed = true
				win.scene.clip_polys = nil
				return
			}
			win.scene.clip_polys = mem.slice_ptr((^Clip_Poly)(raw_data(cbuf)), cap)
		}
	}

	ensure_prim_buffer(cx)

	emit :: proc(cx: ^Context, b: ^Box) {
		win := cx.win
		emit_box_primitive(cx, b)
	}

	// Canvas subtrees emit interleaved with flow children
	// by build push order, at their parent's tree position; overlay roots
	// keep the sorted top pass below.
	emit_tree :: proc(cx: ^Context, b: ^Box) {
		if b == nil {
			return
		}
		emit(cx, b)
		c := b.first
		f := b.float_first
		for c != nil || f != nil {
			for f != nil && !is_canvas_content(f) {
				f = f.float_next
			}
			if f != nil && (c == nil || f.seq < c.seq) {
				next_f := f.float_next
				emit_tree(cx, f)
				f = next_f
			} else if c != nil {
				next_c := c.next
				emit_tree(cx, c)
				c = next_c
			}
		}
	}
	emit_tree(cx, cx.root_box)
	// §4 (M8): scrollbars are painted after their root's content, so they sit
	// above the rows/glyphs and below any floating layer.
	for b := cx.root_box; b != nil; b = next_in_tree(b) {
		emit_scrollbar(cx, b)
	}
	for i in 0 ..< cx.floating_count {
		f := cx.floating_roots[i]
		// Canvas roots already emitted at their parent's tree position (a
		// parentless one still falls through to this pass).
		if is_canvas_content(f) && f.parent != nil {
			continue
		}
		// Record exactly this floating subtree; nested overlay floating
		// children are handled at their own sorted position.
		emit_tree(cx, f)
		for b := f; b != nil; b = next_in_tree(b) {
			if b != f && !is_descendant_of(b, f) {
				break
			}
			emit_scrollbar(cx, b)
		}
	}
}

// push_prim appends one primitive, flushing at capacity (§2.1.5 / §4.4).
push_prim :: proc(cx: ^Context) -> (^UI_Primitive, bool) {
	win := cx.win
	if win.scene.prim_count >= len(win.scene.primitives) {
		// §4.4: flush and reuse the CPU buffer; GPU offsets keep advancing.
		// Count the flushed segment toward the peak so the NEXT frame's buffer
		// grows to cover the whole scene (a fixed 4096 cap would otherwise
		// split every large scene into several draw calls, violating Gate 3.1).
		win.prev_prim_peak = max(win.prev_prim_peak, win.scene.prim_count)
		if win.backend != nil && win.backend.flush_batches != nil {
			win.backend.flush_batches(win.backend.user_data, win)
		}
		// The flushed segment's exact clips are done; restore the zeroed-space
		// invariant for the buffer's reuse. Untouched identity entries were
		// never written, so the high-water mark keeps this O(non-legacy).
		if win.scene.clip_written > 0 {
			z := min(win.scene.clip_written, len(win.scene.clip_polys))
			mem.zero_slice(win.scene.clip_polys[:z])
			win.scene.clip_written = 0
		}
		win.scene.prim_count = 0
		win.scene.batch_count = 0
		if len(win.scene.primitives) == 0 {
			return nil, false
		}
	}
	p := &win.scene.primitives[win.scene.prim_count]
	if win.scene.prim_count < len(win.scene.transforms) {
		win.scene.transforms[win.scene.prim_count] = cx.prim_world
	}
	// Legacy (count 0) entries stay zero from the arena: copying 272 B for
	// every identity primitive showed up in Gate 3.1's record budget.
	if cx.prim_clip.count != 0 && win.scene.prim_count < len(win.scene.clip_polys) {
		win.scene.clip_polys[win.scene.prim_count] = cx.prim_clip
		win.scene.clip_written = win.scene.prim_count + 1
	}
	win.scene.prim_count += 1
	// No `p^ = {}` wipe: the frame arena's invariant is "free space is always
	// zero" (§2.1), and every emit path assigns the fields it uses; unset
	// per-kind params must read 0 (§4.1), which the invariant guarantees.
	return p, true
}

// to_f16_color converts straight linear RGBA to premultiplied f16.
premul_f16 :: #force_inline proc(c: [4]f32) -> [4]f16 {
	a := clamp(c[3], 0, 1)
	return [4]f16{f16(c[0] * a), f16(c[1] * a), f16(c[2] * a), f16(a)}
}

straight_f16 :: #force_inline proc(c: [4]f32) -> [4]f16 {
	return [4]f16{f16(c[0]), f16(c[1]), f16(c[2]), f16(c[3])}
}

// premul_encoded_f16 converts straight linear RGBA to premultiplied
// sRGB-ENCODED f16: the rgb channels are premultiplied in linear space and
// then transfer-encoded; alpha stays linear (sRGB formats store alpha
// linearly). Gradient ramps are emitted this way (§4.5.3): the GPU mixes the
// four corner colours, so the ramp's mix happens on encoded values — skia's
// gradient blending — and ps_main skips its exit encode for such primitives
// (marked by param0 == 1 on Solid_Or_Gradient).
premul_encoded_f16 :: #force_inline proc(c: [4]f32) -> [4]f16 {
	a := clamp(c[3], 0, 1)
	return [4]f16{
		f16(linear_to_srgb(clamp(c[0] * a, 0, 1))),
		f16(linear_to_srgb(clamp(c[1] * a, 0, 1))),
		f16(linear_to_srgb(clamp(c[2] * a, 0, 1))),
		f16(a),
	}
}

// encode_then_premul_f16 converts straight linear RGBA to premultiplied
// sRGB-encoded f16 the way a translucent fill over an opaque background must
// be blended: transfer-encode the straight colour FIRST, then multiply by
// alpha. `premul_encoded_f16` (encode AFTER the linear premultiply) is right
// for gradient ramps whose corners the GPU interpolates, but wrong for a flat
// translucent band: encode(c*a) is much brighter than encode(c)*a in the
// mid-tones, which turned a blue 12% fill into a near-white cyan (232,255,255)
// instead of mygo's (228,236,253). Band primitives set param0 == 1 so
// ps_main skips its exit encode and the hardware does dst*(1-a) + src*a on
// these already-encoded values (§4.5.3).
encode_then_premul_f16 :: #force_inline proc(c: [4]f32) -> [4]f16 {
	a := clamp(c[3], 0, 1)
	return [4]f16{
		f16(linear_to_srgb(clamp(c[0], 0, 1)) * a),
		f16(linear_to_srgb(clamp(c[1], 0, 1)) * a),
		f16(linear_to_srgb(clamp(c[2], 0, 1)) * a),
		f16(a),
	}
}

// gradient_corner_f16 is the premultiplied colour at corner (u, v) in {0,1}²
// of a w×h box sampled from a linear gradient whose unit axis is (dx, dy) on
// the y-down grid. `span` is the box's extent along that axis, |w dx|+|h dy|,
// so the two extreme corners land exactly on pa and pb. The corners are mixed
// premultiplied: the GPU bilinearly interpolates the emitted f16 corners, and
// a linear gradient is exactly representable by four such corners. pa and pb
// must live in ONE colour space — the ramps the shader treats as final use
// premul_encoded_f16 endpoints so the mix happens in sRGB-encoded space.
gradient_corner_f16 :: proc(pa, pb: [4]f16, w, h, dx, dy, span, u, v: f32) -> [4]f16 {
	t := clamp(0.5 + ((u - 0.5) * w * dx + (v - 0.5) * h * dy) / span, 0, 1)
	return [4]f16{
		f16(f32(pa[0]) + (f32(pb[0]) - f32(pa[0])) * t),
		f16(f32(pa[1]) + (f32(pb[1]) - f32(pa[1])) * t),
		f16(f32(pa[2]) + (f32(pb[2]) - f32(pa[2])) * t),
		f16(f32(pa[3]) + (f32(pb[3]) - f32(pa[3])) * t),
	}
}

// emit_box_primitive writes the box's own visuals (§4.1): shadow first, then
// background/border, then text glyphs. One box may emit several primitives and
// they all stay in the same instance batch.
emit_box_primitive :: proc(cx: ^Context, b: ^Box) {
	win := cx.win
	// Every primitive this box emits records the same world matrix and exact
	// clip region (parallel to win.scene.primitives; see push_prim).
	cx.prim_world = b.world
	cx.prim_clip = b.world_transformed ? box_clip_poly(cx, b) : {}
	// Off-screen boxes emit nothing (cheap clip rejection, no visual change).
	if b.rect[2] <= b.clip_rect[0] || b.rect[0] >= b.clip_rect[2] ||
	   b.rect[3] <= b.clip_rect[1] || b.rect[1] >= b.clip_rect[3] {
		return
	}

	// §12 (M9): the hovered widget requests its cursor; widgets may also ask
	// explicitly (scrollbars, splitters) and the last request of the frame wins.
	if win.hot_id == b.id && win.cursor == .Default {
		// Disabled controls leave the hit tree (§8 Gate 5.2), so they are not
		// hover targets and the cursor falls through to what is beneath.
		if b.cursor != .Default {
			request_cursor(cx, b.cursor)
		} else {
			switch {
			case b.text_edit:
				request_cursor(cx, .Text)
			case .Clickable in b.flags:
				request_cursor(cx, .Pointer)
			}
		}
	}

	// §4 Backdrop_Blur: one primitive samples the previous presented frame
	// behind this box's rounded rect (param0 radius px, param1 progressive),
	// then composites the box's background tint over it. The box draws no other
	// background primitive.
	if b.backdrop_blur {
		if p, ok := push_prim(cx); ok {
			p.kind = .Backdrop_Blur
			p.rect = b.rect
			p.clip_rect = box_screen_clip(b)
			p.corner_radii = b.style.corner_radii
			col := premul_f16(b.style.bg_color)
			p.color_tl = col
			p.color_tr = col
			p.color_br = col
			p.color_bl = col
			p.param0 = b.backdrop_radius
			p.param1 = clamp(b.backdrop_progressive, 0, 1)
			p.uv_rect = b.backdrop_tone
			p.texture_slot = 0
			if b.backdrop_glass_bezel > 0 || b.backdrop_glass_rim > 0 {
				p.flags |= BACKDROP_FLAG_GLASS_LENS
				p.border_width = b.backdrop_glass_bezel
				p.shadow_sigma = b.backdrop_glass_rim
			}
			if b.backdrop_group_count > 0 && b.backdrop_group_pane_w > 0 {
				p.flags |= BACKDROP_FLAG_GROUP | BACKDROP_FLAG_GLASS_LENS
				p.border_width = b.backdrop_glass_bezel
				p.shadow_sigma = b.backdrop_glass_rim
				p.border_color = {
					f16(b.backdrop_group_pane_w),
					f16(b.backdrop_group_gap),
					f16(b.backdrop_group_merge),
					f16(b.backdrop_group_count),
				}
			}
			if b.backdrop_mask_y[1] > b.backdrop_mask_y[0] {
				p.flags |= BACKDROP_FLAG_MASK_Y
				p.uv_rect = {b.backdrop_mask_y[0], b.backdrop_mask_y[1], 0, 0}
			}
			if b.backdrop_hard_edge {
				p.flags |= BACKDROP_FLAG_HARD_EDGE
			}
			add_to_batch(win, p, nil)
		}
		return
	}

	// §12 (M9): a vector shape box carries exactly one Line/Ring primitive.
	// The shader reads only non-interpolated channels (uv is lerped across the
	// quad): Line = radii.xy->radii.zw + half width param0; Ring = centre
	// radii.xy, radius radii.z, half width radii.w, angles param0/param1.
	if b.shape != .None {
		if b.shape == .Band {
			// A filled band: one solid column per sample pair, each column as wide
			// as the sampling step so neighbouring columns meet without a seam.
			// A flat translucent band blends in encoded sRGB space (§4.5.3):
			// param0 == 1 makes ps_main skip its exit encode.
			col := encode_then_premul_f16(b.style.text_color)
			ox, oy := b.rect[0], b.rect[1]
			n := min(len(b.shape_pts), len(b.shape_pts2))
			step := f32(1)
			if n > 1 {
				step = max((b.shape_pts[n - 1][0] - b.shape_pts[0][0]) / f32(n - 1), 0.25)
			}
			for i in 0 ..< n {
				x := b.shape_pts[i][0]
				top := min(b.shape_pts[i][1], b.shape_pts2[i][1])
				bot := max(b.shape_pts[i][1], b.shape_pts2[i][1])
				if bot - top < 0.25 {
					continue
				}
				// Tile the band on whole pixels: overlapping columns double-blend
				// the translucent fill into a hatch, and fractional edges leave
				// antialiased seams; integer edges do neither.
				xa := f32(math.floor(x))
				xb := i + 1 < n ? f32(math.floor(b.shape_pts[i + 1][0])) : xa + max(step, 1)
				if xb <= xa {
					xb = xa + 1
				}
				if p, ok := push_prim(cx); ok {
					p.kind = .Solid_Or_Gradient
					p.rect = {ox + xa, oy + top, ox + xb, oy + bot}
					p.clip_rect = box_screen_clip(b)
					p.color_tl = col
					p.color_tr = col
					p.color_br = col
					p.color_bl = col
					p.texture_slot = 0
					p.param0 = 1 // §4.5.3: CPU emitted encoded premultiplied colour
					add_to_batch(win, p, nil)
				}
			}
			return
		}
		if b.shape == .Polyline {
			col := premul_f16(b.style.text_color)
			hw := b.shape_r
			ox, oy := b.rect[0], b.rect[1]
			for i in 0 ..< len(b.shape_pts) - 1 {
				a := b.shape_pts[i]
				c := b.shape_pts[i + 1]
				smin_x := min(a[0], c[0]) - hw
				smin_y := min(a[1], c[1]) - hw
				smax_x := max(a[0], c[0]) + hw
				smax_y := max(a[1], c[1]) + hw
				if p, ok := push_prim(cx); ok {
					p.kind = .Line
					p.rect = {ox + smin_x, oy + smin_y, ox + smax_x, oy + smax_y}
					p.clip_rect = box_screen_clip(b)
					ax := a[0] - smin_x
					ay := a[1] - smin_y
					cx0 := c[0] - smin_x
					cy0 := c[1] - smin_y
					p.uv_rect = {ax, ay, cx0, cy0}
					p.corner_radii = {ax, ay, cx0, cy0}
					p.param0 = hw
					p.param1 = 0
					p.color_tl = col
					p.color_tr = col
					p.color_br = col
					p.color_bl = col
					p.texture_slot = 0
					add_to_batch(win, p, nil)
				}
			}
			return
		}
		if p, ok := push_prim(cx); ok {
			p.kind = b.shape == .Line ? .Line : .Ring
			p.rect = b.rect
			p.clip_rect = box_screen_clip(b)
			if b.shape == .Line {
				p.uv_rect = {b.shape_a[0], b.shape_a[1], b.shape_b[0], b.shape_b[1]}
				p.corner_radii = {b.shape_a[0], b.shape_a[1], b.shape_b[0], b.shape_b[1]}
				p.param0 = b.shape_r
				p.param1 = 0
			} else {
				p.uv_rect = {b.shape_a[0], b.shape_a[1], b.shape_c[0], b.shape_r}
				p.corner_radii = {b.shape_a[0], b.shape_a[1], b.shape_c[0], b.shape_r}
				p.param0 = b.shape_t[0]
				p.param1 = b.shape_t[1]
			}
			p.color_tl = premul_f16(b.style.text_color)
			p.color_tr = p.color_tl
			p.color_br = p.color_tl
			p.color_bl = p.color_tl
			p.texture_slot = 0
			add_to_batch(win, p, nil)
		}
		return
	}

	if .Draw_Shadow in b.flags && b.style.shadow_sigma > 0 {
		if p, ok := push_prim(cx); ok {
			p.kind = .Shadow
			p.clip_rect = box_screen_clip(b)
			p.corner_radii = b.style.corner_radii
			if b.style.shadow_spread_dip > 0 || b.style.shadow_color[3] > 0 {
				// Style-driven shadow: explicit offset/spread/colour win over the
				// built-in looks (tooltips and popovers set these directly).
				// When shadow_spread_dip == 0, still pad the quad by 3*sigma+1 so
				// ui.hlsl takes the smooth analytical shadow_box path instead of
				// clipping a hard rectangle at b.rect.
				off := b.style.shadow_offset_dip
				sigma := b.style.shadow_sigma
				pad := b.style.shadow_spread_dip > 0 ? b.style.shadow_spread_dip : (math.ceil(sigma * 3.0) + 1)
				p.rect = {
					b.rect[0] - pad + off[0], b.rect[1] - pad + off[1],
					b.rect[2] + pad + off[0], b.rect[3] + pad + off[1],
				}
				r := b.style.corner_radii
				if b.style.shadow_spread_dip > 0 {
					p.corner_radii = {r[0] + pad, r[1] + pad, r[2] + pad, r[3] + pad}
				}
				shadow := b.style.shadow_color[3] > 0 ? b.style.shadow_color : b.style.bg_color
				p.color_tl = premul_f16(shadow)
				p.shadow_sigma = sigma
				p.param0 = pad
			} else if .Floating in b.flags {
				// Soft outward drop shadow for tooltips/popups/menus/dialogs.
				sigma := b.style.shadow_sigma
				pad := math.ceil(sigma * 3.0) + 1
				dy := odui_base.dip_to_px(2, cx.dpi_scale)
				p.rect = {
					b.rect[0] - pad,
					b.rect[1] - pad + dy,
					b.rect[2] + pad,
					b.rect[3] + pad + dy,
				}
				p.shadow_sigma = sigma
				p.param0 = pad
				p.color_tl = premul_f16({0, 0, 0, 0.20})
			} else {
				// Subtle card drop shadow matching MyGo's Shadow(0, 1, blur, 0, RGBA(0,0,0,0.06)).
				sigma := max(b.style.shadow_sigma * 0.5, 0.5)
				pad := math.ceil(sigma * 3.0) + 1
				dy := odui_base.dip_to_px(1, cx.dpi_scale)
				p.rect = {
					b.rect[0] - pad,
					b.rect[1] - pad + dy,
					b.rect[2] + pad,
					b.rect[3] + pad + dy,
				}
				p.shadow_sigma = sigma
				p.param0 = pad
				p.color_tl = premul_f16({0, 0, 0, 0.06})
			}
			p.color_tr = p.color_tl
			p.color_br = p.color_tl
			p.color_bl = p.color_tl
			p.texture_slot = 0
			add_to_batch(win, p, nil)
		}
	}

	if .Draw_Bg in b.flags || .Draw_Border in b.flags {
		if p, ok := push_prim(cx); ok {
			p.kind = .Solid_Or_Gradient
			r := b.rect
			// An inward stroke on a fractional edge cannot cover a whole pixel
			// row: the SDF spreads it over two rows at partial alpha, which
			// reads as a gap beside crisp edges. mygo rounds every fill's edges
			// to device pixels (Painter.snap); do the same for every fill so
			// fractional-DPI edges (e.g. a 1 DIP border at 125% = 1.25 px, or a
			// borderless rounded button at a fractional x) land on whole
			// pixels uniformly instead of alternating crisp/partial edges
			// from box to box. The layout, hit, clip and caret paths still
			// see the fractional b.rect; only this primitive snaps.
			if !b.world_transformed {
				x0 := math.round(r[0])
				y0 := math.round(r[1])
				x1 := math.round(r[2])
				y1 := math.round(r[3])
				if x1 > x0 && y1 > y0 {
					r = {x0, y0, x1, y1}
				}
			}
			p.rect = r
			p.clip_rect = box_screen_clip(b)
			p.corner_radii = b.style.corner_radii
			bg := b.style.bg_color
			// §4.1: negative alpha on bg_color_end is the solid sentinel. A
			// zero-initialized struct has alpha 0, which must also mean solid —
			// a gradient to fully transparent black is never a background.
			if b.style.bg_color_end[3] <= 0 {
				p.color_tl = premul_f16(bg)
				p.color_tr = p.color_tl
				p.color_br = p.color_tl
				p.color_bl = p.color_tl
			} else {
				end := b.style.bg_color_end
				w := b.rect[2] - b.rect[0]
				h := b.rect[3] - b.rect[1]
				// bg_angle: degrees clockwise from up (mygo's Angle), so 90
				// runs left to right and 135 top-left to bottom-right. A
				// true linear gradient is exactly four corner colours; the
				// span normalisation puts 0 and 1 on the extreme corners.
				// 0 (or a degenerate box) keeps the legacy emission.
				dx, dy, span := f32(0), f32(0), f32(0)
				angled := b.style.bg_angle != 0
				if angled {
					a := b.style.bg_angle * (math.PI / 180)
					dx = math.sin(a)
					dy = -math.cos(a)
					span = abs(w * dx) + abs(h * dy)
					angled = span > 0
				}
				if angled {
					// §4.5.3 gradient mixing space (skia): the ramp's four
					// corners carry premultiplied sRGB-ENCODED colours, so the
					// GPU's bilinear mix happens in encoded space and ps_main
					// skips its exit encode (param0 == 1 marks this primitive).
					pa := premul_encoded_f16(bg)
					pb := premul_encoded_f16(end)
					p.color_tl = gradient_corner_f16(pa, pb, w, h, dx, dy, span, 0, 0)
					p.color_tr = gradient_corner_f16(pa, pb, w, h, dx, dy, span, 1, 0)
					p.color_br = gradient_corner_f16(pa, pb, w, h, dx, dy, span, 1, 1)
					p.color_bl = gradient_corner_f16(pa, pb, w, h, dx, dy, span, 0, 1)
					p.param0 = 1
				} else {
					p.color_tl = premul_f16(bg)
					p.color_tr = premul_f16([4]f32{end[0], bg[1], bg[2], bg[3]})
					p.color_br = premul_f16(end)
					p.color_bl = premul_f16([4]f32{bg[0], end[1], end[2], end[3]})
				}
			}
			if .Draw_Border in b.flags {
				// §4.5.3: on an encoded ramp (param0 == 1) the border lives in
				// the same premultiplied sRGB-encoded space as the corners it
				// is coverage-lerped against in ps_main; solid paths keep the
				// premultiplied linear colour and the exit encode.
				p.border_color = p.param0 == 1 ? premul_encoded_f16(b.style.border_color) : premul_f16(b.style.border_color)
				p.border_width = b.style.border_width
			}
			p.texture_slot = 0
			add_to_batch(win, p, nil)
		}
	}


	if .Draw_Text in b.flags && (b.text != "" || b.text_caret_valid) && cx.fs != nil {
		emit_text_primitive(cx, b)
	}

	// §7 (M8): a built-in symbol, centred in the inner rect and tinted by
	// text_color. Shares the glyph path (Glyph_R8, atlas slice in flags).
	if b.icon != .None && win.backend != nil && win.backend.prepare_icon != nil {
		inner_w := max(0, b.rect[2] - b.rect[0] - content_span(b, 0))
		inner_h := max(0, b.rect[3] - b.rect[1] - content_span(b, 1))
		size := min(inner_w, inner_h)
		if size >= 1 {
			uv, slice, ok := win.backend.prepare_icon(win.backend.user_data, b.icon, size)
			if ok {
				x0 := math.round(b.rect[0] + content_lo(b, 0) + (inner_w - size) * 0.5)
				y0 := math.round(b.rect[1] + content_lo(b, 1) + (inner_h - size) * 0.5)
				if p, pushed := push_prim(cx); pushed {
					p.kind = .Glyph_R8
					p.rect = {x0, y0, x0 + size, y0 + size}
					p.clip_rect = box_screen_clip(b)
					p.uv_rect = uv
					p.color_tl = straight_f16(b.style.text_color)
					p.color_tr = p.color_tl
					p.color_br = p.color_tl
					p.color_bl = p.color_tl
					p.param0 = b.bg_luminance
					p.texture_slot = 0
					p.flags = u16(slice & 0x0F)
					add_to_batch(win, p, nil)
				}
			}
		}
	}

	// External texture viewport (§4.1 External_RGBA / External_Gray16).
	if .External_RGBA in b.flags || .External_Gray16 in b.flags {
		if b.ext_srv != nil {
			if p, ok := push_prim(cx); ok {
				gray := .External_Gray16 in b.flags
				p.kind = gray ? .External_Gray16 : .External_RGBA
				p.rect = b.rect
				p.clip_rect = box_screen_clip(b)
				p.uv_rect = b.uv_rect[2] > b.uv_rect[0] ? b.uv_rect : [4]f32{0, 0, 1, 1}
				p.color_tl = premul_f16({1, 1, 1, 1})
				p.color_tr = p.color_tl
				p.color_br = p.color_tl
				p.color_bl = p.color_tl
				// §4.1: window width/level for Gray16.
				p.param0 = b.ext_params[0]
				p.param1 = b.ext_params[1]
				// add_to_batch sets texture_slot to the SRV's slot inside this
				// batch (0..5 -> t2..t7); a fixed 2 here would desync the batch
				// key from the actual binding.
				p.texture_slot = 0
				add_to_batch(win, p, b.ext_srv)
			}
		}
	}
}

// §3.1.8 (M8): text alignment helpers. Every consumer of a line's pen origin
// (glyphs, selection, underline, caret) goes through text_line_x so alignment
// can never desync decorations from the glyphs.
text_line_x :: proc(b: ^Box, run: ^odui_shape.Shaped_Run, first, count: int) -> f32 {
	base := b.rect[0] + content_lo(b, 0)
	if b.text_align == .Start || count <= 0 || run == nil || len(run.glyphs) == 0 {
		return base
	}
	f := clamp(first, 0, len(run.glyphs) - 1)
	last := clamp(f + count - 1, f, len(run.glyphs) - 1)
	line_origin := run.glyphs[f].x
	line_w := run.glyphs[last].x + run.glyphs[last].advance - line_origin
	inner_w := max(0, b.rect[2] - b.rect[0] - content_span(b, 0))
	switch b.text_align {
	case .Center:
		return base + (inner_w - line_w) * 0.5
	case .End:
		return base + inner_w - line_w
	case .Start, .Space_Between:
	}
	return base
}

// text_line_top returns the top of the text block after text_valign.
text_line_top :: proc(b: ^Box, run: ^odui_shape.Shaped_Run, line_count: int) -> f32 {
	top := b.rect[1] + content_lo(b, 1)
	if b.text_valign == .Start || line_count <= 0 || run == nil {
		return top
	}
	inner_h := max(0, b.rect[3] - b.rect[1] - content_span(b, 1))
	line_h := text_line_box(b, b.style.font_size_dip, run.line_height)
	free := inner_h - f32(line_count) * line_h
	if free <= 0 {
		return top
	}
	switch b.text_valign {
	case .Center:
		return top + free * 0.5
	case .End:
		return top + free
	case .Start, .Space_Between:
	}
	return top
}

// text_optical_offset_px returns the upward shift (physical px) that centers a
// single line's cap-height optically in its line box. Faces whose ascent
// includes excess top internal leading (e.g. DirectWrite Segoe UI) return > 0;
// symmetric faces and stb/synthetic runs (cap_height == 0) return 0.
text_optical_offset_px :: proc(run: ^odui_shape.Shaped_Run) -> f32 {
	if run == nil || run.cap_height <= 0 || run.line_height <= 0 {
		return 0
	}
	cap_center := run.ascent - run.cap_height * 0.5
	box_center := run.line_height * 0.5
	return max(f32(0), cap_center - box_center)
}

@(private)
snap_baseline_y :: #force_inline proc(b: ^Box, y: f32) -> f32 {
	return b.style.snap_text_baseline ? f32(int(y + 0.5)) : y
}

@(private)
emit_text_primitive :: proc(cx: ^Context, b: ^Box) {
	fs := (^odui_shape.Font_System)(cx.fs)
	win := cx.win
	size_px := b.style.font_size_dip
	run := shape_run_box(fs, b, b.text, cx.dpi_scale)

	// §5.3 step 3: ensure glyphs are resident before emitting. A miss means
	// the atlas is full (§5.3.4): submit what is already recorded, reset the
	// CPU-side counters (the GPU ring keeps advancing, §4.4) and retry — the
	// backend's reencode evicted stale shelves during the failed prepare.
	size_q := odui_shape.font_size_quarter(size_px)
	// §19: a native-phase atlas wants the pen's fraction preserved (quarter-pixel
	// snapping); stb keeps the whole-pixel grid its goldens froze.
	snap := win.backend != nil && win.backend.glyph_snap != nil && win.backend.glyph_snap(win.backend.user_data)
	if win.backend != nil && win.backend.prepare_glyphs != nil {
		if !win.backend.prepare_glyphs(win.backend.user_data, run, size_q) {
			if win.backend.flush_batches != nil {
				win.backend.flush_batches(win.backend.user_data, win)
			}
			win.debug_prim_flushed += win.scene.prim_count
			win.scene.prim_count = 0
			win.scene.batch_count = 0
			if !win.backend.prepare_glyphs(win.backend.user_data, run, size_q) {
				// Still no room even after eviction: drop the run rather than
				// emit glyphs with stale UVs.
				return
			}
		}
	}

	line_count := b.shaped != nil ? int(b.shaped.line_count) : 1
	line_top := text_line_top(b, run, line_count)
	if .Text_Optical_Center in b.flags && line_count <= 1 {
		line_top -= text_optical_offset_px(run)
	}
	// One text line occupies the theme's line box; the glyphs sit centred in
	// it, the same rhythm the reference lays out (its line baseline is
	// line_top + (line box - ascent - descent)/2 + ascent).
	line_box := text_line_box(b, size_px, run.line_height)
	line_off := (line_box - run.line_height) * 0.5

	// §4.1 syntax highlighting/decoration: each glyph's source cluster start.
	// Cluster spans already skipped CR/LF and carry combining/ligature bytes.
	byte_offsets: []u32
	has_decoration := b.text_sel[1] > b.text_sel[0] || b.text_underline[1] > b.text_underline[0] || b.text_strike[1] > b.text_strike[0] || b.style.text_background_color[3] > 0
	if len(b.text_spans) > 0 || has_decoration {
		offs := make([]u32, len(run.glyphs), virtual.arena_allocator(cx.arena))
		for gi in 0 ..< len(run.glyphs) {
			offs[gi] = run.glyphs[gi].cluster
		}
		byte_offsets = offs
	}

	// §12 (M9) G5/E6: single-line ellipsis truncation. Layout is untouched (the
	// parent clamped the box); only emission cuts: the largest prefix that
	// leaves room for "…", then the ellipsis. Multiline boxes never truncate.
	if b.text_overflow == .Ellipsis && line_count <= 1 && run != nil && len(run.glyphs) > 0 {
		inner_w := max(0, b.rect[2] - b.rect[0] - content_span(b, 0))
		if inner_w > 0 && run.width > inner_w {
			ell := ellipsis_run_box(fs, b, cx.dpi_scale)
			if ell != nil && len(ell.glyphs) > 0 {
				prefix, truncated := text_fit_ellipsis(run, ell.width, inner_w)
				if truncated {
					// Never emit a partial multi-glyph cluster before the ellipsis.
					prefix = odui_shape.snap_glyph_prefix(run, prefix)
					ell_ok := true
					if win.backend != nil && win.backend.prepare_glyphs != nil {
						if !win.backend.prepare_glyphs(win.backend.user_data, ell, size_q) {
							if win.backend.flush_batches != nil {
								win.backend.flush_batches(win.backend.user_data, win)
							}
							win.debug_prim_flushed += win.scene.prim_count
							win.scene.prim_count = 0
							win.scene.batch_count = 0
							ell_ok = win.backend.prepare_glyphs(win.backend.user_data, ell, size_q)
						}
					}
					pen_y := snap_baseline_y(b, line_top + line_off + run.ascent)
					prefix_w := odui_shape.run_width_at(run, 0, prefix)
					// Align prefix+"…" as one line: shrink the inner width by the
					// ellipsis while the prefix is placed, so Center/End keep the
					// pair inside the box instead of hanging the "…" past the edge.
					saved_r2 := b.rect[2]
					if b.text_align != .Start {
						inner := max(0, b.rect[2] - b.rect[0] - content_span(b, 0))
						b.rect[2] = b.rect[0] + content_span(b, 0) + max(0, inner - ell.width)
					}
					prefix_x := text_line_x(b, run, 0, prefix)
					if prefix > 0 {
						emit_glyph_span(cx, b, run, size_q, 0, u32(prefix), pen_y, snap, byte_offsets)
					}
					b.rect[2] = saved_r2
					if ell_ok {
						emit_ellipsis_glyph(cx, b, ell, size_q, prefix_x + prefix_w, pen_y, snap)
					}
					return
				}
			}
		}
	}

	// §3.2 Pass 3/§5.2: when the box wrapped, emit line by line from the
	// per-frame Shaped_Text view; otherwise a single line from the run.
	if b.shaped != nil && b.shaped.line_count > 1 {
		lines := b.shaped.lines
		caret_line := int(b.shaped.line_count) - 1
		caret_line_y := line_top + f32(caret_line) * line_box
		caret_x := text_line_x(b, run, int(lines[caret_line].first_glyph), int(lines[caret_line].glyph_count))
		caret_found := false
		for li in 0 ..< int(b.shaped.line_count) {
			span := lines[li]
			line_y := line_top + f32(li) * line_box
			pen_y := snap_baseline_y(b, line_y + line_off + run.ascent)
			emit_text_decorations(cx, b, run, span.first_glyph, span.glyph_count, line_y, pen_y, line_box, byte_offsets)
			emit_glyph_span(cx, b, run, size_q, span.first_glyph, span.glyph_count, pen_y, snap, byte_offsets)
			if b.text_caret_valid && !caret_found {
				first := int(span.first_glyph)
				end := min(first + int(span.glyph_count), len(byte_offsets))
				line_x0 := text_line_x(b, run, first, int(span.glyph_count))
				base_gx := first < len(run.glyphs) ? run.glyphs[first].x : 0
				for gi in first ..< end {
					if int(byte_offsets[gi]) >= b.text_caret {
						caret_x = line_x0 + (run.glyphs[gi].x - base_gx)
						caret_line_y = line_y
						caret_found = true
						break
					}
				}
				if !caret_found && li == int(b.shaped.line_count) - 1 {
					caret_x = line_x0 + span.width
					caret_line_y = line_y
					caret_found = true
				}
			}
		}
		if b.text_caret_valid {
			emit_caret_rect(cx, b, run, caret_x, caret_line_y, line_box)
		}
	} else if b.shaped != nil && b.shaped.line_count == 1 {
		span := b.shaped.lines[0]
		pen_y := snap_baseline_y(b, line_top + line_off + run.ascent)
		emit_text_decorations(cx, b, run, span.first_glyph, span.glyph_count, line_top, pen_y, line_box, byte_offsets)
		emit_glyph_span(cx, b, run, size_q, span.first_glyph, span.glyph_count, pen_y, snap, byte_offsets)
		emit_text_caret(cx, b, run, line_top, line_box)
	} else {
		pen_y := snap_baseline_y(b, line_top + line_off + run.ascent)
		emit_text_decorations(cx, b, run, 0, u32(len(run.glyphs)), line_top, pen_y, line_box, byte_offsets)
		emit_glyph_span(cx, b, run, size_q, 0, u32(len(run.glyphs)), pen_y, snap, byte_offsets)
		emit_text_caret(cx, b, run, line_top, line_box)
	}
}

// emit_text_caret paints the focused field's caret after the glyphs. The caret
// byte offset is in b.text (committed value or the pre-edit display string).
@(private)
emit_text_caret :: proc(cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run, line_top, line_box: f32) {
	if !b.text_caret_valid || cx.fs == nil || b.text_caret < 0 || b.text_caret > len(b.text) {
		return
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	x := text_line_x(b, run, 0, len(run.glyphs))
	if odui_shape.run_has_complex_clusters(run) {
		x += odui_shape.cluster_x_for_byte(run, u32(b.text_caret), true)
	} else {
		x += measure_text_box(fs, b, b.text[:b.text_caret], cx.dpi_scale)
	}
	emit_caret_rect(cx, b, run, x, line_top, line_box)
}

@(private)
emit_caret_rect :: proc(cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run, x, line_top, line_box: f32) {
	BLINK_HALF_NS :: i64(530_000_000)
	elapsed := max(i64(0), cx.win.now_ns - cx.win.caret_blink_ns)
	phase := elapsed % (2 * BLINK_HALF_NS)
	remain_ns := BLINK_HALF_NS - (elapsed % BLINK_HALF_NS)
	request_frame_in(cx, f32(f64(remain_ns) / 1e9))
	if phase >= BLINK_HALF_NS {
		return
	}
	w := max(f32(1), cx.dpi_scale)
	// Match the glyph height, not the whole line box: a full-height bar reads
	// like a table border rather than a caret.
	caret_h := min(run.line_height - 2, b.style.font_size_dip * cx.dpi_scale)
	if caret_h < 2 {
		caret_h = max(run.line_height - 2, 2)
	}
	y0 := line_top + (line_box - caret_h) * 0.5
	y1 := y0 + caret_h
	inner_bottom := b.rect[3] - content_hi(b, 1) - 1
	if y1 > inner_bottom {
		y1 = inner_bottom
	}
	if y1 <= y0 {
		return
	}
	if p, ok := push_prim(cx); ok {
		p.kind = .Solid_Or_Gradient
		p.rect = {x, y0, x + w, y1}
		p.clip_rect = text_content_clip(b)
		p.color_tl = premul_f16(b.style.text_color)
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		p.texture_slot = 0
		add_to_batch(cx.win, p, nil)
	}
}

// emit_text_decorations paints the text_input selection behind the glyphs and
// the IME pre-edit underline below the baseline. Ranges are byte offsets into
// b.text; glyph positions come from the same run the glyph pass uses.
@(private)
emit_text_decorations :: proc(
	cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run,
	first, count: u32, line_top, pen_y, line_box: f32, byte_offsets: []u32,
) {
	if count == 0 || byte_offsets == nil {
		return
	}
	if b.style.text_background_color[3] > 0 {
		emit_range_rect(cx, b, run, first, count, line_top, line_top + line_box, {0, len(b.text)}, b.style.text_background_color, byte_offsets)
	}
	if b.text_sel[1] > b.text_sel[0] && b.style.selection_color[3] > 0 {
		emit_range_rect(cx, b, run, first, count, line_top, line_top + line_box, b.text_sel, b.style.selection_color, byte_offsets)
	}
	if b.text_underline[1] > b.text_underline[0] && b.style.underline_color[3] > 0 {
		thickness := max(1, b.style.underline_thickness_dip * cx.dpi_scale)
		y0 := pen_y + 2 + b.style.underline_offset_dip * cx.dpi_scale
		if b.style.underline_wave {
			emit_range_wave(cx, b, run, first, count, y0 + thickness * 0.5, thickness, b.text_underline, b.style.underline_color, byte_offsets)
		} else {
			emit_range_rect(cx, b, run, first, count, y0, y0 + thickness, b.text_underline, b.style.underline_color, byte_offsets)
		}
	}
	if b.text_strike[1] > b.text_strike[0] && b.style.underline_color[3] > 0 {
		strike_center := pen_y - run.ascent * 0.32
		strike_thickness := max(1, run.line_height * 0.07)
		emit_range_rect(cx, b, run, first, count, strike_center - strike_thickness * 0.5, strike_center + strike_thickness * 0.5, b.text_strike, b.style.underline_color, byte_offsets)
	}
}

@(private)
text_range_bounds :: proc(b: ^Box, run: ^odui_shape.Shaped_Run, first, count: u32, byte_range: [2]int, byte_offsets: []u32) -> (x0, x1: f32) {
	line_origin := run.glyphs[int(first)].x
	base_x := text_line_x(b, run, int(first), int(count)) - line_origin
	x0 = f32(1e30)
	x1 = f32(-1e30)
	for gi in 0 ..< count {
		idx := int(first) + int(gi)
		off := int(byte_offsets[idx])
		if off < byte_range[0] || off >= byte_range[1] {
			continue
		}
		g := run.glyphs[idx]
		if g.advance <= 0 {
			continue
		}
		x0 = min(x0, base_x + g.x)
		x1 = max(x1, base_x + g.x + g.advance)
	}
	return
}

emit_range_rect :: proc(
	cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run, first, count: u32,
	y0, y1: f32, byte_range: [2]int, color: [4]f32, byte_offsets: []u32,
) {
	x0, x1 := text_range_bounds(b, run, first, count, byte_range, byte_offsets)
	if x1 <= x0 {
		return
	}
	if p, ok := push_prim(cx); ok {
		p.kind = .Solid_Or_Gradient
		p.rect = {x0, y0, x1, y1}
		p.clip_rect = text_content_clip(b)
		p.color_tl = premul_f16(color)
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		p.texture_slot = 0
		add_to_batch(cx.win, p, nil)
	}
}

@(private)
emit_range_wave :: proc(
	cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run, first, count: u32,
	center_y, thickness: f32, byte_range: [2]int, color: [4]f32, byte_offsets: []u32,
) {
	x0, x1 := text_range_bounds(b, run, first, count, byte_range, byte_offsets)
	if x1 <= x0 {
		return
	}
	segments := int(min(128, max(4, (x1-x0)/max(2, thickness*2))))
	step := (x1 - x0) / f32(segments)
	amplitude := max(1, thickness)
	half := thickness * 0.5
	col := premul_f16(color)
	for i in 0 ..< segments {
		ax := x0 + f32(i) * step
		bx := ax + step
		ay := center_y + (i % 2 == 0 ? -amplitude : amplitude)
		by := center_y + (i % 2 == 0 ? amplitude : -amplitude)
		smin_x := min(ax, bx) - half
		smin_y := min(ay, by) - half
		smax_x := max(ax, bx) + half
		smax_y := max(ay, by) + half
		if p, ok := push_prim(cx); ok {
			p.kind = .Line
			p.rect = {smin_x, smin_y, smax_x, smax_y}
			p.clip_rect = text_content_clip(b)
			p.uv_rect = {ax - smin_x, ay - smin_y, bx - smin_x, by - smin_y}
			p.param0 = half
			p.color_tl = col
			p.color_tr = col
			p.color_br = col
			p.color_bl = col
			p.texture_slot = 0
			add_to_batch(cx.win, p, nil)
		}
	}
}

// text_content_clip returns box_screen_clip(b), inset by b's horizontal/vertical
// padding for single-line text_edit boxes so typed text, selection, and caret
// never paint over trailing icons inside the field's right padding.
@(private)
text_content_clip :: proc(b: ^Box) -> [4]f32 {
	clip := box_screen_clip(b)
	if b != nil && b.text_edit && .Clip in b.flags && !b.world_transformed {
		inner := [4]f32{
			b.rect[0] + content_lo(b, 0),
			b.rect[1] + content_lo(b, 1),
			b.rect[2] - content_hi(b, 0),
			b.rect[3] - content_hi(b, 1),
		}
		clip = intersect_rect(clip, inner)
	}
	return clip
}

// emit_glyph_span pushes one line's glyphs (§4.1 Glyph_R8).
@(private)
emit_glyph_span :: proc(cx: ^Context, b: ^Box, run: ^odui_shape.Shaped_Run, size_q: u16, first, count: u32, pen_y: f32, snap: bool, byte_offsets: []u32 = nil) {
	win := cx.win
	// Blank lines (hard break with no glyphs) occupy vertical space only.
	if count == 0 {
		return
	}
	// §4.1 bugfix: glyph x is run-absolute (§5.1), so a wrapped line must start
	// at its own first glyph's x, not at the run's origin. Without this, line 2+
	// of a wrapped paragraph is drawn offset by the previous line's width and
	// clipped away at the panel edge.
	line_origin := run.glyphs[int(first)].x
	base_x := text_line_x(b, run, int(first), int(count)) - line_origin
	// §19: native prepare_glyphs bakes each glyph's subpixel phase from its
	// run-relative g.x assuming an integer line base. Keep base_x integer so
	// centered text, fractional layout boxes, and wrapped line 2+ (whose
	// line_origin is fractional) land every glyph quad on an exact integer pixel
	// with matching baked phase — preventing 3x-wide R8 ClearType cross-bleed.
	if snap {
		base_x = math.round(base_x)
	}
	// §4.1 syntax highlighting: span color for this line's glyphs.
	span_color := b.style.text_color
	for gi in 0 ..< count {
		g := run.glyphs[int(first) + int(gi)]
		// A COLR layer beyond the first carries no advance but must still draw.
		if g.advance == 0 && !g.colored {
			continue
		}
		// Resolve the owning color span once per glyph. Spans may overlap (a
		// default span plus keyword/string spans); pick the SMALLEST span that
		// covers this byte, so precise tokens win over the catch-all default.
		if len(b.text_spans) > 0 && byte_offsets != nil {
			off := int(byte_offsets[int(first) + int(gi)])
			best := -1
			best_len := int(1 << 30)
			for si in 0 ..< len(b.text_spans) {
				sp := &b.text_spans[si]
				if off >= sp.offset && off < sp.offset + sp.len && sp.len < best_len {
					best = si
					best_len = sp.len
				}
			}
			if best >= 0 {
				span_color = b.text_spans[best].color
			} else {
				span_color = b.style.text_color
			}
		}
		// §5.3 step 3: prepare_glyphs resolved and published this glyph's UV
		// into the run (hit or fresh blit), so the record pass reads it directly
		// instead of a second backend call + atlas lookup per glyph. Backends
		// without prepare (headless tests) fall back to glyph_uv on demand.
		uv := g.uv
		slice := g.slice
		uv_ok := g.uv_valid
		if !uv_ok && win.backend != nil && win.backend.glyph_uv != nil {
			uv, slice, uv_ok = win.backend.glyph_uv(win.backend.user_data, g.font_id, g.glyph, size_q)
		}
		if !uv_ok {
			continue
		}
		if p, ok := push_prim(cx); ok {
			p.kind = .Glyph_R8
			glyph_color := span_color
			if g.colored {
				// A COLR layer: straight linear palette color, never the span.
				glyph_color = g.color
			}
			// §4.1 glyph crispness: the atlas bitmap is the glyph's ink box, so
			// the draw rect must be the same box [pen+x_off, pen+y_off] of size
			// ink_w x ink_h. Drawing [pen, pen+advance] x the full line box
			// stretched the ink (Latin ~1.15x wide, CJK ~1.3x tall) and sampled
			// blurry. Width 0 (space) skips via advance==0 above.
			pen := base_x + g.x
			gx: f32
			if snap {
				// §19: quarter-pixel grid - the atlas baked this exact phase and
				// DirectWrite's ink offset already carries the subpixel shift.
				gx = math.floor(pen * 4.0 + 0.5) / 4.0 + g.x_off
				if g.clear_type {
					gx = math.round(gx)
				}
			} else {
				// The stb path (and its goldens): whole-pixel pens.
				gx = math.round(pen + g.x_off)
			}
			gy := math.round(pen_y + g.y_off)
			p.rect = [4]f32{
				gx,
				gy,
				gx + g.ink_w,
				gy + g.ink_h,
			}
			p.clip_rect = text_content_clip(b)
			p.uv_rect = uv
			// Glyph_R8 stores straight linear color (§4.1). Syntax-highlighted
			// glyphs carry their span's color, COLR layers their palette color.
			p.color_tl = straight_f16(glyph_color)
			p.color_tr = p.color_tl
			p.color_br = p.color_tl
			p.color_bl = p.color_tl
			// §4.3: param0 = bg_luminance, NEGATIVE when the glyph does not sit
			// on a fully opaque background. The shader's TextCoverage and
			// subpixel paths only take param0 >= 0; the opaque gate is
			// bg_luminance > 0 (a real opaque ancestor) or the root box having
			// painted a full-window opaque bg (the reference painter's root rule).
			if b.bg_luminance > 0 || win.root_opaque_bg {
				p.param0 = b.bg_luminance
			} else {
				p.param0 = -1
			}
			p.texture_slot = 0
			// §4.1: flags bits 0..3 = atlas slice (0..15). The shader reads the
			// slice from here, not from texture_slot (which stays 0 for t0).
			// §19: bit 4 marks native (1x DirectWrite) coverage so the shader skips
			// the stb gamma exponent - the TextCoverage path; bit 6 marks ClearType
			// (three subpixel columns in the atlas row) so the shader samples three
			// taps and blends per channel.
			p.flags = u16(slice & 0x0F) | (snap ? 0x0010 : 0) | (g.clear_type ? 0x0040 : 0)
			add_to_batch(win, p, nil)
		}
	}
}

// emit_ellipsis_glyph draws the single pre-shaped ellipsis glyph at `x` (the
// pen position of the first cut glyph) on the same baseline as the prefix.
@(private)
emit_ellipsis_glyph :: proc(cx: ^Context, b: ^Box, ell: ^odui_shape.Shaped_Run, size_q: u16, x, pen_y: f32, snap: bool) {
	win := cx.win
	g := ell.glyphs[0]
	if g.advance == 0 {
		return
	}
	uv := g.uv
	slice := g.slice
	uv_ok := g.uv_valid
	if !uv_ok && win.backend != nil && win.backend.glyph_uv != nil {
		uv, slice, uv_ok = win.backend.glyph_uv(win.backend.user_data, g.font_id, g.glyph, size_q)
	}
	if !uv_ok {
		return
	}
	if p, ok := push_prim(cx); ok {
		p.kind = .Glyph_R8
		gx := math.round(x + g.x + g.x_off)
		gy := math.round(pen_y + g.y_off)
		p.rect = [4]f32{
			gx,
			gy,
			gx + g.ink_w,
			gy + g.ink_h,
		}
		p.clip_rect = box_screen_clip(b)
		p.uv_rect = uv
		p.color_tl = straight_f16(b.style.text_color)
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		if b.bg_luminance > 0 || win.root_opaque_bg {
			p.param0 = b.bg_luminance
		} else {
			p.param0 = -1
		}
		p.texture_slot = 0
		p.flags = u16(slice & 0x0F) | (snap ? 0x0010 : 0) | (g.clear_type ? 0x0040 : 0)
		add_to_batch(win, p, nil)
	}
}

// add_to_batch appends the primitive to the current batch, closing the batch
// when the external SRV set changes or slots are exhausted (§4.2).
add_to_batch :: proc(win: ^Window, p: ^UI_Primitive, srv: rawptr) {
	if win.scene.batch_count == 0 {
		win.scene.batches[0] = Draw_Batch{}
		win.scene.batch_count = 1
	}
	b := &win.scene.batches[win.scene.batch_count - 1]
	if srv != nil {
		found := false
		for i in 0 ..< int(b.ext_srv_count) {
			if b.external_srvs[i] == srv {
				p.texture_slot = u16(2 + i)
				found = true
				break
			}
		}
		if !found {
			if b.ext_srv_count < 6 {
				p.texture_slot = u16(2 + b.ext_srv_count)
				b.external_srvs[b.ext_srv_count] = srv
				b.ext_srv_count += 1
			} else {
				// 7th distinct texture closes the batch (§4.2).
				if win.scene.batch_count < MAX_BATCHES {
					win.scene.batches[win.scene.batch_count] = Draw_Batch{}
					win.scene.batch_count += 1
					b = &win.scene.batches[win.scene.batch_count - 1]
					b.external_srvs[0] = srv
					b.ext_srv_count = 1
					p.texture_slot = 2
				} else if win.backend != nil && win.backend.flush_batches != nil {
					win.backend.flush_batches(win.backend.user_data, win)
					win.scene.prim_count = 0
					win.scene.batch_count = 1
					win.scene.batches[0] = Draw_Batch{}
					win.scene.batches[0].external_srvs[0] = srv
					win.scene.batches[0].ext_srv_count = 1
					p.texture_slot = 2
				}
			}
		}
	}
	b.instance_count += 1
}
