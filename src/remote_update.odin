package nautilus

// The two update-side verbs: start a load from the dialog, and drain the
// session each frame. Everything here runs on the main thread; the network
// work is inside the `remote` package.

import "core:fmt"
import "core:strings"
import remote "remote"

// remote_begin_load parses the pasted link, opens the session (the index
// request is synchronous), builds the sidebar tree, and queues every frame
// with the first one visible.
remote_begin_load :: proc(s: ^App_State) {
	dlg := &s.remote.dialog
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

	dlg.busy = true
	dlg.status = "正在读取索引…"

	h, serr := remote.session_open(ep)
	if serr != .None {
		dlg.busy = false
		dlg.err = "无法建立会话"
		return
	}

	// The session fetched the index synchronously; its first event carries
	// either the study or the server's error.
	ev := remote.session_wait(h, 15000)
	#partial switch ev.kind {
	case .Index_Ready:
	case .Failed:
		dlg.busy = false
		dlg.err = ev.err
		remote.session_close(h)
		return
	case:
		dlg.busy = false
		dlg.err = "索引读取超时"
		remote.session_close(h)
		return
	}

	// Replace whatever was open: a remote study is a different study.
	remote_close_session(s)
	s.remote.session = h
	s.remote.endpoint = ep
	s.remote.index = ev.study

	if s.has_tree {
		sidebar_destroy_rows(s.rows)
		study_tree_destroy(&s.tree)
		s.has_tree = false
	}
	s.tree = remote_tree_from_index(ev.study)
	s.has_tree = true
	s.rows = sidebar_build_rows(&s.tree, &s.expanded)
	s.selected_row = -1
	s.remote.total = len(s.tree.entries)
	s.remote.fetched = 0

	// Queue the whole study with the first frame visible (spec §2.5).
	dlg.status = fmt.aprintf("已载入 %d 个序列，开始拉取图像…", len(ev.study.series))
	remote_queue_all(s, true)

	dlg.busy = false
	dlg.open = false
	dlg.status = ""
	set_status(s, fmt.aprintf("远端检查：%s · %d 帧", ev.study.study_desc, s.remote.total))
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

// remote_pump drains finished downloads: each becomes a cache frame, and the
// first one is shown so the user sees an image without clicking.
remote_pump :: proc(s: ^App_State) {
	if s.remote.session == nil do return
	if n := remote.session_pump_pool(s.remote.session); n == 0 do return

	for {
		ev, got := remote.session_poll(s.remote.session)
		if !got do break
		#partial switch ev.kind {
		case .Frame_Ready:
			s.remote.fetched += 1
			frame, ferr := remote_frame_from_bytes(ev.bytes,
				s.remote.index.study_uid, ev.series_uid, ev.image_uid)
			delete(ev.bytes)
			if frame == nil {
				set_status(s, fmt.aprintf("解码失败：%s", ferr))
				continue
			}
			if !frame_cache_put(&s.cache, frame) {
				free_uncached_frame(frame)
				continue
			}
			// Show the first arrival so the viewport is never blank while
			// the rest stream in.
			if s.frame == nil {
				install_cached(s, frame, s.active_vp)
			}
		case .Failed:
			set_status(s, fmt.aprintf("取图失败：%s", ev.err))
		case:
		}
	}
}

// remote_close_session tears down the transport (not the tree).
remote_close_session :: proc(s: ^App_State) {
	if s.remote.session == nil do return
	remote.session_close(s.remote.session)
	s.remote.session = nil
	if s.remote.index != nil {
		remote.free_study(s.remote.index)
		s.remote.index = nil
	}
}
