package nautilus

// Task 6 (M1): update + the worker hand-off.
//
// update receives only Msg *values* to update, so anything bulky a
// worker or the file-dialog callback produces goes into `inflight`, a
// mutex-protected slot drained by update on the next frame. That keeps
// state a value type with no global app pointer.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import odui_core "odui:core"
import odui_platform "odui:platform/win32"

// Msg_Kind tags what update should do. Msg is a struct rather than an
// enum so list rows can carry their index (`row`) without a side channel.
Msg_Kind :: enum u8 {
	Open_Dialog,
	Load_Requested, // a path is waiting in `inflight.path`
	Load_Done, // a frame (or error) is waiting in `inflight.result`
	Start_Initial, // kick the command-line load once
	Reset_Window,
	Invert,
	Flip_H,
	Flip_V,
	Rotate,
	Zoom_Fit,
	// M2 directory mode.
	Open_Directory,
	Tree_Scanned, // a Study_Tree is waiting in `scan_slot`
	Select_Row,
	Toggle_Series, // chevron: open/close one series' frame list
	Toggle_Row,    // chevron: open/close any header row (patient/study/series)
	Page_Next,
	Page_Prev,
	Layout_Cycle,
	Next_Viewport,
	Set_Active_Vp,
	Pool_Drained,
	Toggle_Inspector,
	Toggle_Sidebar,
	Inspector_Query,
	Tag_Row_Click,
	Tag_Toggle_Row,
	Set_Inspector_Tab,
	Handle_Drop,
	Toggle_Cine,
	Cine_Tick,
	Cine_Faster,
	Cine_Slower,
	Clear_Measure,
	Set_Tool,
	Erase_Under_Cursor,
	// Remote study (Ctrl+T).
	Remote_Open,
	Remote_Close,
	Remote_Link,
	Remote_Load,
	Remote_Clear,
	Remote_Poll,
	// Remote_Download exports the loaded study to Downloads as a zip.
	Remote_Download,
	Noop,
}

Msg :: struct {
	kind: Msg_Kind,
	row:  int,
	vp:   int, // Page_*: panel to page; Set_Active_Vp: panel to activate
	// text carries a string the view produced (Remote_Link: the field's new
	// value). It points into the frame arena, which outlives `update` in the
	// same frame — the same contract `text_input`'s on_change relies on. A
	// global hand-off slot instead aliased across dialogs and leaked between
	// tests.
	text: string,
}

@(private)
Inflight :: struct {
	lock:   sync.Mutex,
	path:   string, // pending path from the dialog, owned
	has_path: bool,
	result: Load_Result,
	has_result: bool,
}

@(private)
inflight: Inflight

// ---------------------------------------------------------------------------
// lifecycle

state_init :: proc() -> App_State {
	s: App_State
	frame_cache_init(&s.cache, 256, 512 * 1024 * 1024)
	for i in 0 ..< MAX_VIEWPORTS {
		s.viewports[i].zoom = 1
		s.viewports[i].tex_name = vp_tex_names[i]
	}
	s.layout = .Single
	s.sidebar_open = true
	// -1 = no row selected; 0 would highlight the first tag on launch.
	s.inspector.selected_row = -1
	s.inspector.tag_last_row = -1
	decode_pool_init(&g_pool)
	g_pool_ready = true
	s.pool_ready = true
	return s
}

state_destroy :: proc(s: ^App_State) {
	// Tear the remote transport down first: it owns the index the tree was
	// converted from and any socket still open.
	remote_close_all(s)
	if s.remote.dialog.link != "" do delete(s.remote.dialog.link)
	// `err` is cloned by `update`, so teardown owns it. `status` is only ever
	// a string literal ("正在读取索引…") — freeing it would free constant
	// memory, which the tracker reports as a bad free.
	if s.remote.dialog.err != "" do delete(s.remote.dialog.err)
	if s.export_job != nil {
		// The worker still holds the index and writes into the cache's
		// allocator; join it before anything below frees those. `export_poll`
		// only harvests a *finished* job, so calling it twice was a guess —
		// on a slow export it returned with the job still running and the
		// frees below raced the worker.
		job := s.export_job
		thread.join(job.thread)
		thread.destroy(job.thread)
		sync.lock(&job.lock)
		finished := job.finished
		sync.unlock(&job.lock)
		if !finished {
			// It ended early (or never started work); mark it so nothing
			// waits on it again.
			export_finish(job, "")
		}
		export_poll(s)
	}
	export_release_label(s)
	if s.export.result != "" do delete(s.export.result)
	if s.export.err != "" do delete(s.export.err)
	if s.export.zip_path != "" do delete(s.export.zip_path)
	if s.path != "" do delete(s.path)
	if s.last_dir != "" do delete(s.last_dir)
	if s.err != "" do delete(s.err)
	if s.status_text != "" do delete(s.status_text)
	frame_cache_destroy(&s.cache)
	if g_pool_ready do decode_pool_shutdown(&g_pool)
	if s.has_tree {
		sidebar_destroy_rows(s.rows)
		study_tree_destroy(&s.tree)
	}
	inspector_free_rows(s)
	if s.inspector.query != "" do delete(s.inspector.query)
	for i in 0 ..< MAX_VIEWPORTS {
		annotations_destroy(&s.viewports[i].annotations)
	}
}

@(private)
set_status :: proc(s: ^App_State, msg: string) {
	if s.status_text != "" do delete(s.status_text)
	s.status_text = fmt.aprintf("%s", msg)
}

// begin_load records the request and starts the decode on an odui job
// thread (odu_begin_load); the result lands in `inflight` and the completion
// parks a Load_Done Msg for the next frame. A headless test has no odui App:
// the job stays parked (nothing dispatches it),
// and the caller drives install_result itself.
begin_load :: proc(s: ^App_State, path: string) {
	if path == "" {
		return
	}
	if s.status == .Ready && path == s.path {
		return
	}

	if s.path != "" do delete(s.path)
	s.path = fmt.aprintf("%s", path)
	s.status = .Loading
	s.load_gen += 1
	vp_active(s).has_tex = false
	s.frame = nil
	set_status(s, fmt.aprintf("loading %s", short_name(path)))

	job: Worker_Job
	job.gen = s.load_gen
	job.path = s.path
	if g_odu_app != nil {
		odu_begin_load(g_odu_app, s, job)
	}
}

// Odu_Load_Job carries the worker request to the odui job thread; heap
// allocated because jobs_run only stores a rawptr.
@(private)
Odu_Load_Job :: struct {
	state: ^App_State,
	job:   Worker_Job,
}

// odu_begin_load starts the frame decode on an odui job thread; the decode
// result is published into `inflight` by worker_run.
odu_begin_load :: proc(cx: ^odui_core.App, s: ^App_State, job: Worker_Job) {
	if cx == nil do return
	// NOTE: `s` here is update()'s by-value copy; its address dies when
	// update returns. The job must point at the stable g_start instead.
	odu_job := new(Odu_Load_Job, cx.allocator)
	odu_job^ = Odu_Load_Job{state = g_start_ptr, job = job}
	if !odui_core.jobs_run(cx, odu_load_worker, odu_job, on_odu_load_done) {
		free(odu_job, cx.allocator)
		set_status(s, "后台加载启动失败")
	}
}

@(private)
odu_load_worker :: proc "contextless" (p: rawptr) {
	j := (^Odu_Load_Job)(p)
	// A fresh OS thread has a default context; the decode result must be
	// owned by the process heap, which outlives this thread.
	context = runtime.default_context()
	_ = worker_run(j.job)
}

// on_odu_load_done runs on the UI thread (jobs on_done contract): wake
// update so it drains `inflight` and installs the frame.
@(private)
on_odu_load_done :: proc(cx: ^odui_core.App, p: rawptr) {
	j := (^Odu_Load_Job)(p)
	s := j.state
	free(j, cx.allocator)
	odu_send(s, Msg{kind = .Load_Done})
}

Worker_Job :: struct {
	gen:  u64,
	path: string, // heap string owned by the job
}

@(private)
worker_run :: proc(job: Worker_Job) -> Msg {
	sw := init_stopwatch()
	frame, entry, err := load_frame_and_scan(job.path)
	res := Load_Result{gen = job.gen, frame = frame, err = err, open_ms = elapsed_ms(&sw)}
	if frame != nil {
		slot := new(Scan_Result)
		slot^ = entry
		res.entry = slot
	}

	sync.lock(&inflight.lock)
	if inflight.has_result {
		if inflight.result.frame != nil do free_uncached_frame(inflight.result.frame)
		free_scan_entry(inflight.result.entry)
		inflight.result.entry = nil
	}
	inflight.result = res
	inflight.has_result = true
	sync.unlock(&inflight.lock)
	return Msg{kind = .Load_Done}
}

@(private)
free_uncached_frame :: proc(f: ^Cached_Frame) {
	frame_release_buffers(f)
	free(f)
}

// take_result drains the worker slot.
@(private)
take_result :: proc() -> (res: Load_Result, ok: bool) {
	sync.lock(&inflight.lock)
	defer sync.unlock(&inflight.lock)
	if !inflight.has_result do return {}, false
	res = inflight.result
	inflight.result = {}
	inflight.has_result = false
	return res, true
}

@(private="package")
install_result :: proc(s: ^App_State, res: Load_Result) {
	if res.gen != s.load_gen {
		if res.frame != nil do free_uncached_frame(res.frame)
		free_scan_entry(res.entry)
		return
	}
	if res.err != "" || res.frame == nil {
		free_scan_entry(res.entry)
		s.status = .Failed
		if s.err != "" do delete(s.err)
		s.err = fmt.aprintf("%s", res.err)
		set_status(s, fmt.aprintf("load failed: %s", res.err))
		return
	}
	f := res.frame
	s.frame = f
	s.info = f.info
	// The painter reads per-pane frames; a single-file load must land in
	// the active pane too, or the pane would draw "No Image".
	s.vframes[s.active_vp] = f

	// A single file is still a study: build the one-file tree so the left pane
	// shows where the image came from, exactly as a directory scan does.
	if res.entry != nil {
		entry := res.entry^
		free(res.entry)
		if s.has_tree {
			sidebar_destroy_rows(s.rows)
			study_tree_destroy(&s.tree)
		}
		study_tree_from_single(&s.tree, entry)
		scan_result_free(&entry)
		s.has_tree = true
		if s.expanded == nil do s.expanded = make(map[Series_Key]bool)
		clear(&s.expanded) // indices are tree-scoped
		clear(&s.patient_closed)
		clear(&s.study_closed)
		s.rows = sidebar_build_rows_ex(&s.tree, &s.expanded, &s.patient_closed, &s.study_closed)
		// patient, study, series: highlight the series card.
		s.selected_row = 0
		if len(s.rows) > 0 do s.selected_row = min(2, len(s.rows) - 1)
		if len(s.tree.entries) > 0 do mark_cursor(&s.tree, 0)
		// Single-file mode carries the same one-series flip state a directory
		// pane gets, so the pane HUD has a real 1/1 and wheel paging stays
		// within the one frame instead of seeing an empty list.
		if len(s.tree.studies) > 0 && len(s.tree.studies[0].series) > 0 {
			s.flips[s.active_vp] = flip_init(s.tree.studies[0].series[0].frames)
		}
	}

	if s.last_dir != "" do delete(s.last_dir)
	s.last_dir = strings.clone(filepath.dir(s.path) if s.path != "" else "")

	s.status = .Ready
	if s.err != "" do delete(s.err)
	window_reset(vp_active(s), f)
	// DICOM Rows is the height and Columns the width; the raw frame is
	// row-major with stride = Columns.
	vp := vp_active(s)
	vp.img_w = f.info.cols
	vp.img_h = f.info.rows
	vp.zoom = 1
	vp.pan = {0, 0}
	vp.flip_h = false
	vp.flip_v = false
	vp.rotate = 0
	vp.tex_w = u32(f.info.cols)
	vp.tex_h = u32(f.info.rows)
	vp.has_tex = false // next draw uploads a fresh texture

	// Same reason as install_cached: the panel re-opens the file, so refresh
	// once per shown frame, not on every UI frame.
	s.inspector_needs_refresh = true

	set_status(s, fmt.aprintf("%s  %dx%d  %d frame(s)  W %.0f / L %.0f  (%.0f ms)",
		short_name(s.path), f.info.rows, f.info.cols, f.info.frames,
		f.window.width, f.window.center, res.open_ms))
}

// window_reset restores the frame's stored VOI (or its auto window)
// into viewport `vp`.
window_reset :: proc(vp: ^Viewport_Window, f: ^Cached_Frame) {
	w := f.window
	if !w.valid_window {
		c, width := lut_auto_window(f.info, f.raw, w.slope, w.intercept)
		w.center, w.width, w.valid_window = c, width, true
	}
	w.invert = f.info.photometric == .Monochrome1
	vp.window = w
	vp.default_window = w
	f.window = w
}

// apply_viewport_delta folds a painter drag result back into real
// state. Returns false when the target panel is out of range, so a
// stale delta from a layout change is dropped instead of corrupting
// state. When the window changed, the texture is invalidated so the
// next draw re-maps with the new W/L.
apply_viewport_delta :: proc(s: ^App_State, d: Viewport_Delta) -> bool {
	if !d.active || d.vp < 0 || d.vp >= MAX_VIEWPORTS do return false
	vp := &s.viewports[d.vp]
	// Each field applies only when its gesture carried it: a zoom-only
	// delta (plain wheel) leaves window and pan alone. Writing the zero
	// fields unconditionally is what whitened the image with W/L 0.
	if d.wl_drag {
		window_changed := vp.window.width != d.window.width || vp.window.center != d.window.center
		if window_changed {
			vp.has_tex = false
		}
		vp.window = d.window
		// Latch the drag origin on the viewport: the painter reads it from
		// its per-frame snapshot, and `pending_delta` is cleared after
		// every fold, so the delta alone cannot carry a gesture.
		vp.wl_origin_w = d.wl_origin_w
		vp.wl_origin_l = d.wl_origin_l
		vp.wl_drag_origin = d.drag_from
	}
	if d.wl_end {
		vp.wl_origin_w = 0
		vp.wl_origin_l = 0
	}
	if d.pan_drag {
		vp.pan = d.pan
		vp.pan_from = d.pan_base
		vp.pan_origin = d.drag_from
	}
	if d.pan_end {
		vp.pan_origin = {0, 0}
	}
	if d.zoomed {
		vp.zoom = d.zoom
	}
	// A committed drawing joins the viewport's list; it must not replace
	// the previous one. This is what makes several measurements coexist.
	if d.completed {
		annotations_add(&vp.annotations, d.annotation)
	}
	if d.erase_requested {
		annotations_remove(&vp.annotations, d.erase_index)
	}
	// Only a delta that actually carries a label drag may move a label.
	// `label_index` defaults to 0, so testing it alone would reset the
	// first label on every unrelated drag.
	if d.label_dragging && d.label_index >= 0 && d.label_index < len(vp.annotations) {
		vp.annotations[d.label_index].label_offset = d.label_offset
	}
	// Measurement/angle overlays live on the viewport: the painter works on
	// a per-frame copy and folds its edits here.
	if d.clear_in_progress {
		vp.measure = {}
		vp.angle = {}
	} else {
		vp.measure = d.measure
		vp.angle = d.angle
	}
	return true
}

// ---------------------------------------------------------------------------
// update

update :: proc(s: App_State, m: Msg) -> App_State {
	ns := s
	// Adopt a finished scan before anything can return early: several
	// branches below return their own Command, which would otherwise
	// strand the tree in the slot forever.
	install_scan(&ns)

	switch m.kind {
	case .Open_Dialog:
		// Park the request for the root view's synchronous odui native
		// picker (odu_drain_picker, called after update ran this frame).
		odu_picker = .File

	case .Load_Requested:
		sync.lock(&inflight.lock)
		path := inflight.path
		inflight.path = ""
		inflight.has_path = false
		sync.unlock(&inflight.lock)
		begin_load(&ns, path)
		delete(path)

	case .Load_Done:
		if res, ok := take_result(); ok {
			install_result(&ns, res)
		}

	case .Start_Initial:
		if start_path != "" {
			p := start_path
			start_path = ""
			if os.is_dir(p) {
				begin_scan(&ns, p)
			} else {
				begin_load(&ns, p)
			}
			delete(p)
		}

	case .Reset_Window:
		window_apply_preset(&ns, .Reset)
	case .Invert:
		window_apply_preset(&ns, .Invert)
	case .Zoom_Fit:
		window_apply_preset(&ns, .Fit)
	case .Flip_H:
		vp := vp_active(&ns)
		vp.flip_h = !vp.flip_h
		vp.has_tex = false // the texture is baked at upload; re-orient it
	case .Flip_V:
		vp := vp_active(&ns)
		vp.flip_v = !vp.flip_v
		vp.has_tex = false
	case .Rotate:
		vp := vp_active(&ns)
		vp.rotate = (vp.rotate + 1) % 4
		vp.has_tex = false

	case .Open_Directory:
		odu_picker = .Folder

	case .Tree_Scanned:
		if path, ok := scan_slot_take(); ok {
			begin_scan(&ns, path)
			delete(path)
		}


	case .Select_Row:
		select_row(&ns, m.row)

	case .Toggle_Series, .Toggle_Row:
		toggle_tree_row(&ns, m.row)

	case .Page_Next:
		page(&ns, .Forward, m.vp)
	case .Page_Prev:
		page(&ns, .Backward, m.vp)

	case .Layout_Cycle:
		cycle_layout(&ns)

	case .Next_Viewport:
		ns.active_vp = (ns.active_vp + 1) % layout_count(ns.layout)

	case .Set_Active_Vp:
		if m.vp >= 0 && m.vp < layout_count(ns.layout) {
			ns.active_vp = m.vp
			// The active pane drives the inspector, the HUD/status telemetry
			// and the sidebar selection: sync all three to what this pane
			// shows, or clicking a pane leaves the old pane's tags on screen
			// and the tree highlight on the old series.
			if f := ns.vframes[m.vp]; f != nil {
				ns.frame = f
				ns.info = f.info
				ns.status = .Ready
				ns.inspector_needs_refresh = true
				select_tree_for_pane(&ns, m.vp)
			}
		}

	case .Pool_Drained:
		drain_pool(&ns)



	case .Tag_Row_Click:
		// A row press is a Msg, so double-click detection lives here where
		// the state and the clock are both available. Deferred row builders
		// cannot trust the input's click-count snapshot.
		now_ms := time.tick_now()._nsec / 1_000_000
		if m.row >= 0 && m.row < len(ns.inspector.rows) {
			if is_double_click(i64(ns.inspector.tag_last_row), ns.inspector.tag_last_ms,
				i64(m.row), now_ms) {
				r := ns.inspector.rows[m.row]
				c := strings.clone_to_cstring(tag_copy_text(r), context.temp_allocator)
				_ = clipboard_copy_text(c)
				if ns.inspector.toast != "" do delete(ns.inspector.toast)
				ns.inspector.toast = fmt.aprintf("已复制 %s", r.keyword)
				ns.inspector.toast_open = true
				ns.inspector.tag_last_row = -1
				ns.inspector.toast_ms = now_ms
				ns.inspector.selected_row = m.row
			} else {
				// A single click on a sequence row opens or closes its
				// children; other rows just select.
				r := ns.inspector.rows[m.row]
				if r.is_sequence {
					if len(ns.inspector.expanded) <= m.row {
						resize(&ns.inspector.expanded, m.row + 1)
					}
					if m.row < len(ns.inspector.expanded) {
						ns.inspector.expanded[m.row] = !ns.inspector.expanded[m.row]
					}
				}
				ns.inspector.tag_last_row = m.row
				ns.inspector.selected_row = m.row
				if ns.inspector.toast != "" {
					delete(ns.inspector.toast)
					ns.inspector.toast = ""
				}
				ns.inspector.toast_open = false
			}
			ns.inspector.tag_last_ms = now_ms
		}

	case .Tag_Toggle_Row:
		// Direct chevron click toggles a sequence row immediately without
		// triggering double-click copy on rapid expand/collapse clicks.
		if m.row >= 0 && m.row < len(ns.inspector.rows) {
			r := ns.inspector.rows[m.row]
			if r.is_sequence {
				if len(ns.inspector.expanded) <= m.row {
					resize(&ns.inspector.expanded, m.row + 1)
				}
				if m.row < len(ns.inspector.expanded) {
					ns.inspector.expanded[m.row] = !ns.inspector.expanded[m.row]
				}
			}
			ns.inspector.selected_row = m.row
			ns.inspector.tag_last_row = -1
		}

	case .Inspector_Query:
		if queued_query != "" || s.inspector.query != "" {
			q := queued_query
			queued_query = ""
			inspector_apply_query(&ns, q)
			delete(q)
		}

	case .Toggle_Sidebar:
		ns.sidebar_open = !ns.sidebar_open

	case .Toggle_Inspector:
		ns.inspector.open = !ns.inspector.open

	case .Set_Inspector_Tab:
		// `row` carries the tab index, matching the tag list's row
		// convention (see inspector_tab_view).
		tab := Inspector_Tab(m.row)
		if tab == Inspector_Tab.Tags || tab == Inspector_Tab.Diagnostics {
			ns.inspector.active_tab = tab
		}

	case .Toggle_Cine:
		cine_toggle(&ns.cine)
		if ns.cine.playing do cine_mark_advanced(&ns.cine, now_ms())

	case .Set_Tool:
		// `row` carries the clicked Tool. Clicking the armed tool disarms.
		ns.tool = tool_toggle(ns.tool, Tool(clamp(m.row, 0, int(Tool.Erase))))
		if ns.tool != .None {
			// Arm on the active panel: the tool applies to whichever pane
			// the pointer is over, but the outline shows the target.
			ns.active_vp = clamp(ns.active_vp, 0, layout_count(ns.layout) - 1)
		}

	case .Erase_Under_Cursor:
		// Delete removes whatever drawing sits under the pointer, without
		// arming a tool first. The pointer image position lives in the
		// root view's gesture state (P4), written by vp_ext_build's probe.
		if vp := vp_active(&ns); vp != nil {
			if odu_gesture.cursor_valid && len(vp.annotations) > 0 {
				annotations_delete_at(&vp.annotations, odu_gesture.cursor_image, erase_tolerance(vp))
			}
		}

	case .Clear_Measure:
		// Esc: leave the tool mode and drop this viewport's overlays.
		// Measurements are per-panel, so the active one is the target.
		ns.tool = .None
		if vp := vp_active(&ns); vp != nil {
			vp.measure = {}
			vp.angle = {}
			// Esc wipes every accumulated drawing, not only the newest.
			clear(&vp.annotations)
		}

	case .Cine_Faster:
		cine_set_fps(&ns.cine, ns.cine.fps + 2)

	case .Cine_Slower:
		cine_set_fps(&ns.cine, ns.cine.fps - 2)

	case .Cine_Tick:
		ns.cine.armed = false
		if !ns.cine.playing do break
		// Playback loops: unlike the wheel (which clamps at the ends), cine
		// wraps to the first frame so a short series keeps rolling. The
		// decode is issued the same way paging does it.
		if st := cine_target(&ns); st != nil {
			next := cine_next_cursor(st)
			if next != st.cursor {
				st.cursor = next
				st.dir = .Forward
				st.request_seq += 1
				show_entry_in(&ns, st.frames[next], ns.active_vp)
			}
		}

	case .Remote_Open:
		ns.remote.dialog.open = true
		ns.remote.dialog.err = ""
		// Reopening shows the link that is still in app state: the field is
		// bound to `dialog.link`, so what the user sees and what Enter would
		// load stay the same string.

	case .Remote_Close:
		ns.remote.dialog.open = false
		// Esc while the index is still in flight cancels that load; an
		// already-installed study is left alone (spec §4).
		if ns.remote.loading != nil {
			remote_close_loading(&ns)
		}

	case .Remote_Link:
		// The text input hands over a frame-arena string; own the bytes
		// here, before the arena dies.
		if ns.remote.dialog.link != "" do delete(ns.remote.dialog.link)
		ns.remote.dialog.link = strings.clone(m.text)
		// Editing after a failure clears the red line: it described the
		// link that was just replaced.
		ns.remote.dialog.err = ""

	case .Remote_Clear:
		// A running export names its study through this link; wiping it
		// mid-download leaves the dialog describing nothing. Refuse and say
		// why instead of silently emptying the field.
		if ns.export_job != nil || ns.export_pending || ns.export.active {
			if ns.remote.dialog.err != "" do delete(ns.remote.dialog.err)
			ns.remote.dialog.err = strings.clone("正在下载，请等待当前导出完成")
			break
		}
		if ns.remote.dialog.link != "" do delete(ns.remote.dialog.link)
		ns.remote.dialog.link = ""
		ns.remote.dialog.err = ""
		// The "已保存 …" line describes the previous export; clearing the
		// dialog must take it with it (the reported leftover).
		if ns.export.result != "" { delete(ns.export.result); ns.export.result = "" }
		if ns.export.err != "" { delete(ns.export.err); ns.export.err = "" }
		if ns.export.zip_path != "" { delete(ns.export.zip_path); ns.export.zip_path = "" }

	case .Remote_Load:
		remote_begin_load(&ns)

	case .Remote_Poll:
		remote_pump(&ns)
		export_poll(&ns)

	case .Remote_Download:
		if reason := export_request(&ns); reason != "" {
			if ns.remote.dialog.err != "" do delete(ns.remote.dialog.err)
			ns.remote.dialog.err = strings.clone(reason)
		} else if ns.export_pending {
			// Assign only. `App_State` crosses `update` by value, so two
			// copies can hold this pointer; freeing it here (or when the
			// request ends) is a double free.
			ns.remote.dialog.status = "正在读取索引…"
			ns.remote.dialog.busy = true
		}

	case .Handle_Drop:
		// The path itself is already parked in `dropped_slot`.
	case .Noop:
	}

	drain_pool(&ns)

	// Dropped files arrive through ctx.input; view turns them into a
	// pending path before calling this.
	if pending_scan {
		pending_scan = false
		if path, ok := scan_slot_take(); ok {
			begin_scan(&ns, path)
			delete(path)
		}
	}
	if ns.inspector_needs_refresh && ns.inspector.open && ns.frame != nil {
		ns.inspector_needs_refresh = false
		// A remote frame is keyed by a synthetic `remote://` path, so it must
		// be parsed from the bytes it was decoded from; a local file is
		// re-read from disk, which keeps the hot path allocation-free.
		inspector_load_for_frame(&ns, ns.frame.key.file, ns.frame.source)
	}

	if p, ok := take_dropped(); ok {
		if os.is_dir(p) {
			begin_scan(&ns, p)
		} else {
			begin_load(&ns, p)
		}
		delete(p)
	}
	// P4: viewport gestures write the viewport directly (vp_ext_build), so
	// there is no painter delta left to fold. apply_viewport_delta stays
	// for the finished-measurement / annotation / zoom Msg paths in tests.
	// Divider drag: the painter records the gesture, this folds it in.
	if insp_drag_dirty {
		insp_drag_dirty = false
		if insp_drag.active {
			ns.inspector_w = inspector_width_for_drag(insp_drag.start_w, insp_drag.dx)
		}
	}
	// Remote study: move finished downloads into the cache. Cheap when no
	// session is open (one nil check).
	remote_pump(&ns)

	return ns
}

// clipboard_copy_text puts text on the OS clipboard through odui's platform
// bridge (the tag row double-click copy).
clipboard_copy_text :: proc(text: cstring) -> bool {
	when ODIN_OS == .Windows {
		return odui_platform.clipboard_set(nil, string(text))
	} else {
		return false
	}
}

// Dialog_Request tags which native picker the root view must run. Only one
// can be up at a time, so a single slot is enough.
Dialog_Request :: enum u8 {
	None,
	File,
	Folder,
}

// queue_dropped_dir marks the picked path as a directory to scan.
queue_dropped_dir :: proc(path: string) {
	scan_slot_set(path)
	pending_scan = true
}

@(private)
pending_scan: bool

// dropped_slot carries a path from view (which sees input) to update.
@(private)
dropped_slot: Inflight
@(private)
has_dropped: bool

@(private)
take_dropped :: proc() -> (string, bool) {
	sync.lock(&dropped_slot.lock)
	defer sync.unlock(&dropped_slot.lock)
	if !has_dropped do return "", false
	has_dropped = false
	p := dropped_slot.path
	dropped_slot.path = ""
	return p, true
}

// queue_dropped is called from view when input.dropped_files is non-empty.
queue_dropped :: proc(path: string) {
	sync.lock(&dropped_slot.lock)
	if has_dropped do delete(dropped_slot.path)
	dropped_slot.path = fmt.aprintf("%s", path)
	has_dropped = true
	sync.unlock(&dropped_slot.lock)
}

// ---------------------------------------------------------------------------
// helpers used by the UI

// status_telemetry is the bottom bar's engine readout: what is on screen,
// the cache hit rate and the last decode cost. Pure so it is unit-tested.
status_telemetry :: proc(s: ^App_State) -> string {
	vp := &s.viewports[s.active_vp]
	parts: [dynamic]string
	defer delete(parts)
	if s.path != "" do append(&parts, short_name(s.path))
	if s.info.rows > 0 && s.info.cols > 0 {
		append(&parts, fmt.tprintf("%dx%d", s.info.cols, s.info.rows))
	}
	if vp.window.width > 0 {
		append(&parts, fmt.tprintf("W %.0f / L %.0f", vp.window.width, vp.window.center))
	}
	append(&parts, fmt.tprintf("%.2fx", vp.zoom))

	// Position first, cache second. The bare "N 帧" used to be the CACHE
	// SIZE, which climbs from 0 to the cap while a study streams in and reads
	// as "the frame count keeps increasing". What a viewer wants is where it
	// is in the series; the cache figure stays, but labelled as such.
	if st := &s.flips[s.active_vp]; len(st.frames) > 0 {
		cursor := clamp(st.cursor, 0, len(st.frames) - 1)
		append(&parts, fmt.tprintf("第 %d/%d 帧", cursor + 1, len(st.frames)))
	}
	append(&parts, fmt.tprintf("缓存 %d 帧 · %.0f%% 命中",
		frame_cache_len(&s.cache), frame_cache_hit_rate(&s.cache) * 100))
	if s.last_decode_ms > 0 {
		append(&parts, fmt.tprintf("解码 %.1f ms", s.last_decode_ms))
	}
	sb: [dynamic]u8
	defer delete(sb)
	for p, i in parts {
		if i > 0 do append(&sb, ..transmute([]u8)string("  ·  "))
		append(&sb, ..transmute([]u8)p)
	}
	return strings.clone(string(sb[:]), context.temp_allocator)
}

// status_telemetry_low_hit is the spec's R-3 alarm line: below 80% the
// cache is thrashing and the UI should say so.
status_telemetry_low_hit :: proc(s: ^App_State) -> bool {
	return frame_cache_hit_rate(&s.cache) < 0.8
}

describe_state :: proc(s: ^App_State) -> string {
	switch s.status {
	case .Failed:
		return fmt.tprintf("load failed: %s", s.err)
	case .Loading:
		return fmt.tprintf("loading %s ...", short_name(s.path))
	case .Ready:
		return describe_frame(s)
	case .Idle:
	}
	// The viewport already carries the open-a-file hint; the status bar
	// stays quiet until there is something to report.
	return ""
}

describe_frame :: proc(s: ^App_State) -> string {
	if s.frame == nil do return ""
	vp := vp_active(s)
	text := fmt.tprintf("%s  %dx%d  W %.0f / L %.0f  zoom %.2fx",
		short_name(s.path), s.info.rows, s.info.cols,
		vp.window.width, vp.window.center, vp.zoom)
	if vp.probe_valid {
		text = fmt.tprintf("%s  |  (%d,%d) %.0f", text,
			vp.probe_xy.x, vp.probe_xy.y, vp.probe_real)
	}
	return text
}

window_apply_preset :: proc(s: ^App_State, which: enum { Reset, Invert, Fit }) {
	if s.status != .Ready do return
	vp := vp_active(s)
	switch which {
	case .Reset:
		// Restore the full initial display state and convert max, not
		// just the window: undo any rotate / flips / pan / zoom too (see
		// install_result for the defaults). Writes back to the shared
		// frame so a multi-viewport invert can't leave it toggled.
		vp.window = vp.default_window
		vp.flip_h = false
		vp.flip_v = false
		vp.rotate = 0
		vp.zoom = 1
		vp.pan = {0, 0}
		vp.has_tex = false // the texture is baked at upload; re-map it
		if s.frame != nil do s.frame.window = vp.window
	case .Invert:
		vp.window.invert = !vp.window.invert
		if s.frame != nil do s.frame.window = vp.window
		vp.has_tex = false
	case .Fit:
		vp.zoom = 1
		vp.pan = {0, 0}
	}
}


// g_pool is the session's decode pool. It lives at package scope because
// `App_State` is copied by value into `view` and `update`, and workers
// produce no Msg of their own: `view` must be able to poll for finished
// work through a stable address.
@(private)
g_pool: Decode_Pool
@(private)
g_pool_ready: bool

pool_pending_count :: proc() -> int {
	if !g_pool_ready do return 0
	return decode_pool_pending(&g_pool)
}

// pool_busy is true while any decode is queued, running, or undrained.
pool_busy :: proc() -> bool {
	if !g_pool_ready do return false
	return decode_pool_busy(&g_pool)
}

pool_ref :: proc() -> ^Decode_Pool {
	return &g_pool
}
