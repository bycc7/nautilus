package nautilus

// The two update-side verbs: start a load from the dialog, and drain the
// session each frame. Everything here runs on the main thread; the network
// work is inside the `remote` package.

import "core:fmt"
import "core:strings"
import remote "remote"

// remote_begin_load parses the pasted link and starts the index request.
//
// It never waits: the non-blocking socket is advanced a little by
// `remote_pump` on every frame, so the window keeps painting while the
// hospital answers. The old code called `session_wait(15000)` here, which
// froze the whole UI (up to 15 s) with no "loading" feedback — it read as
// "Load does nothing".
remote_begin_load :: proc(s: ^App_State) {
	dlg := &s.remote.dialog
	if dlg.busy do return
	dlg.err = ""

	if strings.trim_space(dlg.link) == "" {
		dlg.err = "请先粘贴链接"
		return
	}

	ep, lerr := remote.parse_link(dlg.link)
	if lerr != .None {
		dlg.err = remote.link_error_text(lerr)
		return
	}

	h, serr := remote.session_open(ep)
	if serr != .None {
		dlg.err = "无法建立会话"
		return
	}

	// The study already on screen stays up until the new index is ready:
	// a failed load leaves the viewer exactly as it was.
	if s.remote.loading != nil {
		remote.session_close(s.remote.loading)
	}
	s.remote.loading = h
	s.remote.endpoint = ep
	dlg.busy = true
	dlg.status = "正在读取索引…"
}

// remote_install_index promotes the loading session, replaces the sidebar
// with the freshly indexed study, and queues every frame with the first one
// visible (spec §2.5).
remote_install_index :: proc(s: ^App_State, study: ^remote.Study_Index) {
	// Drop the previous study's session and index only now, when there is a
	// replacement in hand.
	remote_close_session(s)
	s.remote.session = s.remote.loading
	s.remote.loading = nil
	s.remote.index = study

	if s.has_tree {
		sidebar_destroy_rows(s.rows)
		study_tree_destroy(&s.tree)
		s.has_tree = false
	}
	s.tree = remote_tree_from_index(study)
	s.has_tree = true
	if s.expanded == nil do s.expanded = make(map[Series_Key]bool)
	clear(&s.expanded) // indices are tree-scoped
	clear(&s.patient_closed)
	clear(&s.study_closed)
	s.rows = sidebar_build_rows_ex(&s.tree, &s.expanded, &s.patient_closed, &s.study_closed)
	s.selected_row = -1
	s.remote.total = len(s.tree.entries)
	s.remote.fetched = 0
	if s.remote.arrived != nil do delete(s.remote.arrived)
	s.remote.arrived = make(map[string]bool)

	// Drop the previous study's panes and release their pins: the entries
	// they held belong to the old study and must become evictable again.
	for &f in s.vframes {
		if f != nil do frame_cache_unpin(&s.cache, f.key)
	}
	s.frame = nil
	s.vframes = {}

	// Bind the panels to the series the way a directory scan does. Without
	// this a remote study has no `flips` state: the thumbnails render from
	// the tree, but clicking one has no series to page and the pane stays
	// empty until the first frame happens to arrive.
	assign_slots(s, &s.tree)
	for vp in 0 ..< layout_count(s.layout) do show_slot(s, vp)

	remote_queue_all(s, true)

	dlg := &s.remote.dialog
	dlg.busy = false
	dlg.status = ""
	dlg.open = false
	set_status(s, fmt.aprintf("远端检查：%s · %d 帧", study.study_desc, s.remote.total))
}

// remote_adopt_for_export takes the index and promotes the session WITHOUT
// touching the viewer: no tree, no rows, no pane binding, no frame queue, and
// the dialog stays open so its progress line stays visible.
//
// 下载 used to route through `remote_install_index`, so exporting a link the
// user had not opened silently replaced whatever was on screen with the
// downloaded study and closed the dialog under them.
remote_adopt_for_export :: proc(s: ^App_State, study: ^remote.Study_Index) {
	remote_close_session(s)
	s.remote.session = s.remote.loading
	s.remote.loading = nil
	s.remote.index = study

	// The export walks the index, not the tree; these counters belong to
	// streaming, which is not happening here.
	s.remote.total = 0
	for rs in study.series do s.remote.total += len(rs.images)
	s.remote.fetched = 0

	export_pending_after_install(s)
}

// remote_queue_all enqueues every frame, with the first series' first frame
// marked visible so it lands first.
remote_queue_all :: proc(s: ^App_State, visible_first: bool) {
	if s.remote.session == nil do return
	first := true
	for &ser in s.tree.studies[0].series {
		for frame_idx in ser.frames {
			entry := s.tree.entries[frame_idx]
			prio := remote.Fetch_Priority.Rest
			if visible_first && first {
				prio = .Visible
				first = false
			}
			remote.session_request(s.remote.session, ser.uid, entry.sop_uid, prio)
		}
	}
}

// remote_needs_poll reports whether the transport still has work only
// `remote_pump` can advance. `view` uses it to wake `update` once per frame;
// the socket produces no Msg of its own, so without this wake-up the index
// (and every frame after it) would sit in the buffer until some unrelated
// click happened to trigger an update.
remote_needs_poll :: proc(s: App_State) -> bool {
	if s.remote.loading != nil do return true
	return remote.session_pending(s.remote.session)
}

// remote_pump drains both phases: an index in flight, then finished
// downloads. Non-blocking; safe to call several times a frame.
remote_pump :: proc(s: ^App_State) {
	// Phase 1: the dialog is open and the index request is in flight.
	if h := s.remote.loading; h != nil {
		for {
			ev, got := remote.session_poll(h)
			if !got do break
			#partial switch ev.kind {
			case .Index_Ready:
				if s.remote.loading == h {
					// 下载 and 加载 share the index request but not the
					// outcome. 加载 replaces what is on screen; 下载 only
					// needs the index plus a session to fetch through, and
					// must leave the sidebar, the panes and the dialog
					// exactly as they were.
					if s.export_pending {
						remote_adopt_for_export(s, ev.study)
					} else {
						remote_install_index(s, ev.study)
					}
				} else if ev.study != nil {
					remote.free_study(ev.study)
				}
				return
			case .Failed:
				dlg := &s.remote.dialog
				dlg.busy = false
				dlg.status = ""
				dlg.err = strings.clone(ev.err)
				remote.session_close(h)
				s.remote.loading = nil
				// A 下载 that armed itself on this load must not stay armed:
				// with `export_pending` left true, every later click was
				// refused as "正在下载，请等待当前导出完成" even though nothing
				// was downloading — the reported first-click refusal.
				s.export_pending = false
				return
			case:
			}
		}
	}

	if s.remote.session == nil do return

	// Phase 2: downloads.
	for {
		ev, got := remote.session_poll(s.remote.session)
		if !got do break
		#partial switch ev.kind {
		case .Frame_Ready:
			if s.remote.index == nil {
				delete(ev.bytes)
				continue
			}
			// Count DISTINCT instances: a frame that left the cache is
			// re-fetched while paging, and a plain counter made the status
			// bar report more frames than the study holds. The key is
			// series AND image: two series can number their instances the
			// same (I1, I2, …), and image alone then under-counts the study.
			arrived_key := fmt.aprintf("%s/%s", ev.series_uid, ev.image_uid)
			if !s.remote.arrived[arrived_key] {
				s.remote.arrived[arrived_key] = true
				s.remote.fetched += 1
			}
			frame, ferr := remote_frame_from_bytes(ev.bytes,
				s.remote.index.study_uid, ev.series_uid, ev.image_uid)
			delete(ev.bytes)
			if frame == nil {
				set_status(s, fmt.aprintf("解码失败：%s", ferr))
				continue
			}
			// Install the cache's entry, not the caller's copy: the copy
			// shares `raw` with it, so showing it leaves the pane reading
			// samples a later eviction frees (the reported self-exit).
			stored, ok := frame_cache_put(&s.cache, frame)
			if !ok {
				free_uncached_frame(frame)
				continue
			}
			// Show the arrival that the pane is waiting for: the first one
			// (so the viewport is never blank while the rest stream in) and
			// every later one the cursor has paged onto. Installing only the
			// first arrival left the pane frozen on frame 1 while the sidebar
			// cursor walked the series.
			if s.vframes[s.active_vp] == nil ||
			   remote_pane_wants(s, ev.series_uid, ev.image_uid) {
				install_cached(s, stored, s.active_vp)
			}
		case .Failed:
			set_status(s, fmt.aprintf("取图失败：%s", ev.err))
		case .Index_Ready:
			// Only the loading phase reports this; free a duplicate so the
			// parsed study cannot leak.
			if ev.study != nil do remote.free_study(ev.study)
		case:
		}
	}
}

// remote_close_session tears down the transport (not the tree). The counters
// are cleared even when no session is open: `state_destroy` and a failed load
// both land here, and leaving `arrived` behind would leak it.
remote_close_session :: proc(s: ^App_State) {
	if s.remote.session != nil {
		remote.session_close(s.remote.session)
		s.remote.session = nil
	}
	if s.remote.index != nil {
		remote.free_study(s.remote.index)
		s.remote.index = nil
	}
	if s.remote.arrived != nil {
		delete(s.remote.arrived)
		s.remote.arrived = nil
	}
	s.remote.fetched = 0
	s.remote.total = 0
}

// remote_close_all closes both the live session and an index still loading.
remote_close_all :: proc(s: ^App_State) {
	if s.remote.loading != nil {
		remote.session_close(s.remote.loading)
		s.remote.loading = nil
	}
	remote_close_session(s)
}

// remote_close_loading cancels an index request that is still in flight and
// clears the dialog's busy state. The installed study (if any) is untouched.
remote_close_loading :: proc(s: ^App_State) {
	if s.remote.loading == nil do return
	remote.session_close(s.remote.loading)
	s.remote.loading = nil
	s.remote.dialog.busy = false
	s.remote.dialog.status = ""
}
