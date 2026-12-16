package nautilus

// Task 9 (M2): 目录模式、多视口、翻页与预取接线。

import "core:fmt"
import "core:slice"
import "core:strings"
import odui_core "odui:core"
import "core:sync"
import "base:runtime"
import d "../vendor/dicom"

// ---------------------------------------------------------------------------
// scan hand-off (dialog thread -> update -> scan worker)

@(private)
Scan_Slot :: struct {
	lock:  sync.Mutex,
	path:  string,
	ready: bool,
	tree:  Study_Tree,
	done:  bool,
}

@(private)
scan_slot: Scan_Slot

@(private)
scan_slot_set :: proc(path: string) {
	sync.lock(&scan_slot.lock)
	if scan_slot.path != "" do delete(scan_slot.path)
	// The caller frees its own copy; the slot must own its own.
	scan_slot.path = strings.clone(path)
	scan_slot.ready = true
	sync.unlock(&scan_slot.lock)
}

@(private)
scan_slot_take :: proc() -> (path: string, ok: bool) {
	sync.lock(&scan_slot.lock)
	defer sync.unlock(&scan_slot.lock)
	if !scan_slot.ready do return "", false
	path = scan_slot.path
	scan_slot.path = ""
	scan_slot.ready = false
	return path, true
}

// g_odu_app is the odui App the window loop runs under, set once by main
// before app.run. When it is live, begin_scan routes through odui jobs:
// directory work runs on odui jobs; a bare return value would be dropped by
// loop, and the tree would never arrive (the P5 bug this fixes). Headless
// headless tests leave it nil.
@(private)
g_odu_app: ^odui_core.App

odu_app_set :: proc(cx: ^odui_core.App) {
	g_odu_app = cx
}

// begin_scan runs the directory scan on an odui job thread; the tree comes
// back through the same slot (odu_begin_scan → on_odu_scan_done). A headless
// test has no odui App: the scan stays parked (nothing dispatches it).
begin_scan :: proc(s: ^App_State, root: string) {
	if root == "" do return
	set_status(s, fmt.aprintf("scanning %s ...", short_name(root)))
	if g_odu_app != nil {
		odu_begin_scan(g_odu_app, s, root)
	}
}

// ---------------------------------------------------------------------------
// odu scan path (P5): the directory scan runs on odui jobs (odu_begin_scan),
// directory scan runs through odui's own jobs (odu_begin_scan) and its
// completion lands on the UI thread through on_odu_scan_done. `gen` mirrors
// `load_gen`: a second Open_Directory while a scan is in flight bumps the
// generation, so the stale tree is dropped instead of overwriting the newer
// one.

Odu_Scan_Job :: struct {
	gen:   u64,
	root:  string, // owned by the job, freed in on_odu_scan_done
	state: ^App_State,
}

// odu_scan_gen increments per odu-path scan request; on_odu_scan_done drops
// results from an older generation.
@(private)
odu_scan_gen: u64

// odu_begin_scan starts the directory scan on an odui job thread. The job is
// heap-allocated: jobs_run only stores a rawptr, the record is freed by the
// jobs runtime, and the job itself is freed here in on_odu_scan_done.
odu_begin_scan :: proc(cx: ^odui_core.App, s: ^App_State, root: string) {
	if cx == nil || root == "" do return
	odu_scan_gen += 1
	job := new(Odu_Scan_Job, cx.allocator)
	job^ = Odu_Scan_Job{
		gen   = odu_scan_gen,
		root  = strings.clone(root, cx.allocator),
		state = g_start_ptr,
	}
	if !odui_core.jobs_run(cx, odu_scan_worker, job, on_odu_scan_done) {
		// No thread available: free the job and surface the failure in the
		// status line rather than silently doing nothing.
		delete(job.root, cx.allocator)
		free(job, cx.allocator)
		set_status(s, "目录扫描启动失败")
	}
}

@(private)
odu_scan_worker :: proc "contextless" (job: rawptr) {
	j := (^Odu_Scan_Job)(job)
	// scan_directory swaps context.allocator to its caller's allocator, so
	// the finished tree (and everything inside it) is owned by the heap
	// allocator the job carries. A fresh OS thread has a default context;
	// that is exactly what we want: `allocator = context.allocator` inside
	// scan_directory resolves to the process heap, which outlives this
	// thread and moves cleanly to install_odu_scan on the UI thread.
	context = runtime.default_context()
	tree := scan_directory(j.root)
	// Publish through the shared scan slot — one tree at a
	// time, latest wins. The slot owns its tree; a newer scan destroys an
	// older parked one here.
	sync.mutex_lock(&scan_slot.lock)
	if scan_slot.tree.entries != nil do study_tree_destroy(&scan_slot.tree)
	scan_slot.tree = tree
	scan_slot.done = true
	scan_slot.ready = false
	sync.mutex_unlock(&scan_slot.lock)
}

// on_odu_scan_done runs on the UI thread (jobs on_done contract): adopt the
// scan unless a newer request superseded it, then free the job.
@(private)
on_odu_scan_done :: proc(cx: ^odui_core.App, job: rawptr) {
	j := (^Odu_Scan_Job)(job)
	s := j.state
	stale := j.gen != odu_scan_gen
	free(j, cx.allocator)
	if stale {
		// A newer scan superseded this one; its slot publish is dropped by
		// the newer worker/on_done pair.
		return
	}
	install_odu_scan(s)
}

// install_odu_scan adopts the tree the odu scan worker parked in the slot.
// Same adoption contract as install_scan minus the slot drain (the caller
// just ran it), so the odu path can rebind panels and rows identically.
install_odu_scan :: proc(s: ^App_State) -> bool {
	sync.lock(&scan_slot.lock)
	if !scan_slot.done {
		sync.unlock(&scan_slot.lock)
		return false
	}
	tree := scan_slot.tree
	scan_slot.tree = {}
	scan_slot.done = false
	scan_slot.ready = false
	sync.unlock(&scan_slot.lock)
	return adopt_tree(s, tree)
}

// adopt_tree is the shared tail of both scan installers: swap `s.tree` in,
// rebuild rows, reset the selection and rebind the panels.
@(private)
adopt_tree :: proc(s: ^App_State, tree: Study_Tree) -> bool {
	if s.has_tree {
		sidebar_destroy_rows(s.rows)
		study_tree_destroy(&s.tree)
	}
	s.tree = tree
	s.has_tree = true
	if s.expanded == nil do s.expanded = make(map[Series_Key]bool)
	clear(&s.expanded) // indices are scan-scoped
	clear(&s.patient_closed)
	clear(&s.study_closed)
	s.rows = sidebar_build_rows_ex(&s.tree, &s.expanded, &s.patient_closed, &s.study_closed)
	s.selected_row = 0
	// Panels follow the series list order; slot 0 is the first series.
	assign_slots(s, &s.tree)
	for vp in 0 ..< layout_count(s.layout) do show_slot(s, vp)

	set_status(s, fmt.aprintf("%d files, %d studies, %d series",
		len(s.tree.entries), len(s.tree.studies), count_series(&s.tree)))
	return true
}

// install_scan adopts a finished scan. Called from update's drain.
install_scan :: proc(s: ^App_State) -> bool {
	sync.lock(&scan_slot.lock)
	if !scan_slot.done {
		sync.unlock(&scan_slot.lock)
		return false
	}
	tree := scan_slot.tree
	scan_slot.tree = {}
	scan_slot.done = false
	sync.unlock(&scan_slot.lock)
	return adopt_tree(s, tree)
}

@(private)
count_series :: proc(tree: ^Study_Tree) -> int {
	n := 0
	for st in tree.studies do n += len(st.series)
	return n
}

// ---------------------------------------------------------------------------
// selection, paging, layout

select_row :: proc(s: ^App_State, row: int) {
	if !s.has_tree || row < 0 || row >= len(s.rows) do return
	s.selected_row = row
	r := s.rows[row]

	switch r.kind {
	case .Frame:
		// A frame row can belong to a series other than the one currently
		// bound to this panel; rebind so the wheel continues in that series.
		entry := s.tree.entries[r.entry]
		ser := &s.tree.studies[entry.study].series[entry.series]
		s.flips[s.active_vp] = flip_init(ser.frames)
		s.flips[s.active_vp].cursor = entry.pos
		show_entry(s, r.entry)
	case .Series:
		// Select and show the series at its own cursor. Expansion belongs
		// to the chevron (toggle_series): a click must not destroy the
		// frame list the user is reading, nor force a decode on collapse.
		series := &s.tree.studies[r.study].series[r.series]
		if len(series.frames) == 0 do return
		pos := clamp(series.cursor, 0, len(series.frames) - 1)
		s.flips[s.active_vp] = flip_init(series.frames)
		s.flips[s.active_vp].cursor = pos
		show_entry(s, series.frames[pos])
	case .Study:
		study := &s.tree.studies[r.study]
		if len(study.series) == 0 || len(study.series[0].frames) == 0 do return
		ser := &study.series[0]
		pos := clamp(ser.cursor, 0, len(ser.frames) - 1)
		s.flips[s.active_vp] = flip_init(ser.frames)
		s.flips[s.active_vp].cursor = pos
		show_entry(s, ser.frames[pos])
	case .Patient:
		patient := &s.tree.patients[r.patient]
		if len(patient.studies) == 0 do return
		study := &s.tree.studies[patient.studies[0]]
		if len(study.series) == 0 || len(study.series[0].frames) == 0 do return
		ser := &study.series[0]
		pos := clamp(ser.cursor, 0, len(ser.frames) - 1)
		s.flips[s.active_vp] = flip_init(ser.frames)
		s.flips[s.active_vp].cursor = pos
		show_entry(s, ser.frames[pos])
	}
}

// select_tree_for_pane highlights in the sidebar the row that belongs to the
// frame shown on pane `vp`: the frame row when that series is expanded,
// otherwise its series card. Collapsed patient/study ancestors are opened so
// the row exists. Used when a pane click switches the active pane.
select_tree_for_pane :: proc(s: ^App_State, vp: int) {
	if !s.has_tree || s.vframes[vp] == nil do return
	path := s.vframes[vp].key.file
	entry_idx := -1
	for e, i in s.tree.entries {
		if e.path == path {
			entry_idx = i
			break
		}
	}
	if entry_idx < 0 do return
	e := s.tree.entries[entry_idx]
	// Open collapsed ancestors so the target row is in s.rows.
	rebuild := false
	if s.patient_closed != nil {
		pid := s.tree.studies[e.study].patient
		if s.patient_closed[pid] {
			delete_key(&s.patient_closed, pid)
			rebuild = true
		}
	}
	if s.study_closed != nil && s.study_closed[e.study] {
		delete_key(&s.study_closed, e.study)
		rebuild = true
	}
	if rebuild {
		sidebar_destroy_rows(s.rows)
		s.rows = sidebar_build_rows_ex(&s.tree, &s.expanded, &s.patient_closed, &s.study_closed)
	}
	frame_row, series_row := -1, -1
	for r, i in s.rows {
		switch r.kind {
		case .Frame:
			if int(r.entry) == entry_idx do frame_row = i
		case .Series:
			if int(r.study) == int(e.study) && int(r.series) == int(e.series) do series_row = i
		case .Patient, .Study:
		}
	}
	if frame_row >= 0 {
		s.selected_row = frame_row
	} else if series_row >= 0 {
		s.selected_row = series_row
	}
}

// toggle_series opens or closes one series card without changing the
// displayed frame or the panel bindings.
toggle_series :: proc(s: ^App_State, row: int) {
	toggle_tree_row(s, row)
}

// toggle_tree_row opens or closes one header row (patient, study or
// series) without changing the selection's identity.
toggle_tree_row :: proc(s: ^App_State, row: int) {
	if !s.has_tree || row < 0 || row >= len(s.rows) do return
	r := s.rows[row]
	switch r.kind {
	case .Patient:
		if s.patient_closed == nil do s.patient_closed = make(map[u32]bool)
		s.patient_closed[r.patient] = !s.patient_closed[r.patient]
	case .Study:
		if s.study_closed == nil do s.study_closed = make(map[u32]bool)
		s.study_closed[r.study] = !s.study_closed[r.study]
	case .Series:
		if s.expanded == nil do s.expanded = make(map[Series_Key]bool)
		key := Series_Key{study = r.study, series = r.series}
		s.expanded[key] = !s.expanded[key]
	case .Frame:
		return
	}

	// Inserting or removing a child block reindexes every later row, so
	// re-find the selected item by identity instead of keeping the index.
	ident := row_ident(s.rows[clamp(s.selected_row, 0, len(s.rows) - 1)])
	sidebar_destroy_rows(s.rows)
	s.rows = sidebar_build_rows_ex(&s.tree, &s.expanded, &s.patient_closed, &s.study_closed)
	next := find_row(s.rows, ident)
	if next < 0 do next = min(row, len(s.rows) - 1)
	s.selected_row = next
}

// assign_slots binds panel N to the N-th series in sidebar (tree) order;
// panels beyond the series count stay empty (their painter draws a
// centred "No Image"). `tree` outlives the flips — the frame lists are
// borrowed, not copied.
assign_slots :: proc(s: ^App_State, tree: ^Study_Tree) {
	n := 0
	total := layout_count(s.layout)
	outer: for si in 0 ..< len(tree.studies) {
		for ni in 0 ..< len(tree.studies[si].series) {
			if n >= total do break outer
			ser := &tree.studies[si].series[ni]
			s.flips[n] = flip_init(ser.frames)
			if len(ser.frames) > 0 {
				s.flips[n].cursor = clamp(ser.cursor, 0, len(ser.frames) - 1)
			}
			n += 1
		}
	}
	for i in n ..< MAX_VIEWPORTS {
		s.flips[i] = Flip_State{}
	}
}

// show_slot kicks the current frame of a filled slot onto its panel;
// an empty slot clears the panel.
show_slot :: proc(s: ^App_State, vp: int) {
	if e, ok := flip_current(&s.flips[vp]); ok {
		show_entry_in(s, e, vp)
	} else if old := s.vframes[vp]; old != nil {
		// Release the pin before dropping the pane's pointer, or the entry
		// stays un-evictable for the rest of the session.
		frame_cache_unpin(&s.cache, old.key)
		s.vframes[vp] = nil
	}
}

// show_entry_in displays `entry` on viewport `vp` immediately on cache
// hit, or dispatches a .Current decode plus directional .Prefetch
// requests through the pool. show_entry targets the active viewport.
show_entry :: proc(s: ^App_State, entry: u32) {
	show_entry_in(s, entry, s.active_vp)
}

show_entry_in :: proc(s: ^App_State, entry: u32, vp: int) {
	if !s.has_tree || entry >= u32(len(s.tree.entries)) do return
	// Record where this series is now, so its card can show "36/172".
	mark_cursor(&s.tree, entry)
	path := s.tree.entries[entry].path

	f := &s.flips[vp]
	// Every display request gets a fresh generation, and the flip state
	// records it: a result from an older request must not evict a newer
	// frame. (Bumping only for the request used to strand the very first
	// frame — seq 1 was submitted against request_seq 0 and rejected.)
	f.request_seq += 1
	seq := f.request_seq

	key := Frame_Key{file = path, frame = 0}
	if cached := frame_cache_get(&s.cache, key); cached != nil {
		install_cached(s, cached, vp)
	} else if remote_is_remote_key(path) {
		// A remote frame has no bytes on disk: the disk pool would try to open
		// `remote://…` and fail, leaving the pane on whatever it already
		// showed. Ask the transport for the instance instead; it lands through
		// `remote_pump`, which installs it when it is the active pane's frame.
		remote_request_for(s, entry)
		set_status(s, fmt.aprintf("%s  (取图中)", short_name(path)))
	} else if s.pool_ready {
		_ = decode_pool_submit(pool_ref(), {key = key, priority = .Current, generation = seq, viewport = vp})
		set_status(s, fmt.aprintf("%s  (seq %d)", short_name(path), seq))
	} else {
		begin_load(s, path)
	}

	if s.pool_ready && len(f.frames) > 1 {
		pre: [PREFETCH_RADIUS * 2]u32
		n := flip_prefetch(f, pre[:])
		for i in 0 ..< n {
			pe := pre[i]
			if pe >= u32(len(s.tree.entries)) do continue
			pk := Frame_Key{file = s.tree.entries[pe].path, frame = 0}
			if frame_cache_peek(&s.cache, pk) != nil do continue
			// A remote neighbour is fetched from the transport, not the disk
			// pool: its key has no file behind it.
			if remote_is_remote_key(pk.file) {
				// Neighbours warm behind the frame on screen: promoting them
				// to .Visible would let the prefetcher compete with the pane.
				remote_request_for(s, pe, .Near)
				continue
			}
			// Prefetch carries generation 0 so a drain never mistakes
			// it for the frame a viewport asked for.
			_ = decode_pool_submit(pool_ref(), {key = pk, priority = .Prefetch, generation = 0, viewport = vp})
		}
	}
}

// page steps the series bound to viewport `vp`.
page :: proc(s: ^App_State, dir: Flip_Direction, vp: int) {
	f := &s.flips[vp]
	if len(f.frames) == 0 do return
	entry, ok, changed := flip_step(f, dir)
	if !ok do return
	if changed {
		show_entry_in(s, entry, vp)
	}
}

cycle_layout :: proc(s: ^App_State) {
	// No content yet: splitting empty panes is pure chrome churn, so the
	// toolbar button / Ctrl+L does nothing until something is open.
	if !s.has_tree && s.frame == nil do return
	switch s.layout {
	case .Single: s.layout = .Two
	case .Two: s.layout = .Quad
	case .Quad: s.layout = .Single
	}
	s.active_vp = min(s.active_vp, layout_count(s.layout) - 1)
	// Panels follow the series list, so a new layout re-binds them.
	if s.has_tree {
		assign_slots(s, &s.tree)
		for vp in 0 ..< layout_count(s.layout) do show_slot(s, vp)
	}
}

// drain_pool moves finished decodes into the cache, and shows one only
// on the viewport that asked, when its generation is still the newest.
drain_pool :: proc(s: ^App_State) {
	if !s.pool_ready do return
	results := decode_pool_drain(pool_ref())
	defer delete(results)

	for r in results {
		if r.frame == nil {
			if r.err != "" do set_status(s, fmt.aprintf("decode failed: %s", r.err))
			continue
		}
		frame := r.frame
		// The cache takes ownership and returns the entry it stored. Install
		// THAT pointer: the caller's copy shares `raw` with it, so showing the
		// copy leaves the pane reading samples the next eviction frees.
		stored, ok := frame_cache_put(&s.cache, frame)
		if !ok {
			free_uncached_frame(frame)
			continue
		}
		// Only the newest request may reach its panel; stale results
		// stay cached for the next visit.
		vp := clamp(r.vp, 0, MAX_VIEWPORTS - 1)
		if r.gen != 0 && flip_accept(&s.flips[vp], r.gen) {
			install_cached(s, stored, vp)
		}
	}

	// A cached result can still miss its panel above: the pool dedupes by
	// key, so a Current request for a frame already queued as a gen-0
	// Prefetch (or queued under an older generation before a layout
	// re-bind reset the flip seq) returns the OLD generation, which the
	// gate rejects even though the frame the pane now wants is in cache.
	// Re-show any viewport whose current entry is cached but not yet on
	// its pane, so assigned panes display without waiting for a click.
	if s.has_tree {
		for vp in 0 ..< layout_count(s.layout) {
			entry, ok := flip_current(&s.flips[vp])
			if !ok || entry >= u32(len(s.tree.entries)) do continue
			key := Frame_Key{file = s.tree.entries[entry].path, frame = 0}
			if cur := s.vframes[vp]; cur != nil && cur.key == key do continue
			if cached := frame_cache_peek(&s.cache, key); cached != nil {
				install_cached(s, cached, vp)
			}
		}
	}
}

// install_cached points viewport `vp` at a frame already in the cache.
// The cache keeps ownership; panels borrow the pointer.
install_cached :: proc(s: ^App_State, f: ^Cached_Frame, vp: int) {
	// Release the panel's previous frame, then pin the new one: the painter
	// reads its samples after `update` returns, so the cache must not evict
	// it out from under the pane.
	if old := s.vframes[vp]; old != nil && old != f {
		frame_cache_unpin(&s.cache, old.key)
	}
	s.vframes[vp] = f
	frame_cache_pin(&s.cache, f.key)
	vw := &s.viewports[vp]
	vw.img_w = f.info.cols
	vw.img_h = f.info.rows
	vw.tex_w = u32(f.info.cols)
	vw.tex_h = u32(f.info.rows)
	vw.has_tex = false
	window_reset(vw, f)
	s.last_decode_ms = f.decode_ms
	if vp != s.active_vp do return
	s.frame = f
	s.info = f.info
	s.status = .Ready
	// Refresh tags once per shown frame, not per UI frame: the refresh
	// re-opens the file, which is far too expensive for the hot path.
	// Defer the tag refresh: this runs inside the pool drain, and opening
	// the document here races the decode workers.
	s.inspector_needs_refresh = true
	set_status(s, fmt.aprintf("%s  %dx%d  W %.0f / L %.0f",
		short_name(f.key.file), f.info.cols, f.info.rows,
		vw.window.width, vw.window.center))
}
