package nautilus

// `--load-self-test <link>`: the Ctrl+T load as the app performs it, without
// a window. It drives the real `update` loop — session, index install, pane
// binding, streaming fetch, frame cache — and then keeps polling the way the
// run loop does, so an ownership bug in that path fails here instead of
// closing the user's window a second after the thumbnails appear.
//
// Unlike `--remote-self-test` (which talks to the `remote` package directly),
// this exercises the app's own install/paint contract.

import "core:fmt"
import "core:time"
import remote "remote"
import "core:strings"

load_self_test :: proc(link: string) -> int {
	s := state_init()
	defer state_destroy(&s)
	// Shrink the cache so playback must re-fetch evicted frames — the case
	// where the status bar's frame tally used to climb without bound.
	frame_cache_destroy(&s.cache)
	frame_cache_init(&s.cache, 2, 512 * 1024 * 1024)

	// The tag panel is part of "did the study load", so the self-test drives
	// it too: a remote frame is keyed by `remote://…`, and an inspector that
	// can only open paths leaves the panel empty next to a rendered image.
	s.inspector.open = true

	s.remote.dialog.open = true
	s.remote.dialog.link = fmt.aprintf("%s", link)

	s, _ = update(s, Msg{kind = .Remote_Load})
	if s.remote.loading == nil {
		fmt.eprintfln("FAIL  会话未建立: %s", s.remote.dialog.err)
		return 1
	}
	fmt.println("load   索引请求已发出")

	// Phase 1: wait for the index to install. The run loop wakes update once
	// per frame while the transport has work; do the same here.
	deadline := time.tick_now()
	for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 20000 {
		s, _ = update(s, Msg{kind = .Remote_Poll})
		if s.has_tree do break
		if s.remote.dialog.err != "" {
			fmt.eprintfln("FAIL  索引: %s", s.remote.dialog.err)
			return 1
		}
		time.sleep(2 * time.Millisecond)
	}
	if !s.has_tree {
		fmt.eprintfln("FAIL  索引超时")
		return 1
	}
	fmt.printfln("index  %s · %d 序列 · %d 帧",
		s.remote.index.study_desc, len(s.remote.index.series), s.remote.total)

	if len(s.flips[s.active_vp].frames) == 0 {
		fmt.eprintfln("FAIL  窗格未绑定序列（点击缩略图将无反应）")
		return 1
	}
	fmt.printfln("bind   窗格 0 → %d 帧", len(s.flips[s.active_vp].frames))

	// Phase 2: stream the frames. Read the pane's samples every iteration —
	// that is exactly what the painter does after `update` returns.
	checks := 0
	deadline = time.tick_now()
	for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 20000 {
		s, _ = update(s, Msg{kind = .Remote_Poll})

		if f := s.vframes[s.active_vp]; f != nil {
			if len(f.raw) == 0 {
				fmt.eprintfln("FAIL  窗格帧没有样本")
				return 1
			}
			sum := u64(0)
			for b in f.raw do sum += u64(b)
			checks += 1
			_ = sum
		}
		if !remote_needs_poll(s) && s.remote.fetched > 0 do break
		time.sleep(2 * time.Millisecond)
	}

	f := s.vframes[s.active_vp]
	if f == nil {
		fmt.eprintfln("FAIL  窗格无数据（缩略图出现但窗格为空）")
		return 1
	}
	fmt.printfln("pane   %dx%d  %d 样本  %d 次读取",
		f.info.cols, f.info.rows, len(f.raw), checks)
	fmt.printfln("fetch  %d/%d 帧 · 缓存 %d 帧",
		s.remote.fetched, s.remote.total, frame_cache_len(&s.cache))

	if checks == 0 {
		fmt.eprintfln("FAIL  窗格从未被绘制")
		return 1
	}

	// The tag refresh runs from update once a frame is adopted.
	s, _ = update(s, Msg{kind = .Noop})
	if len(s.inspector.rows) == 0 {
		fmt.eprintfln("FAIL  标签面板为空（图像已显示）")
		return 1
	}
	if !s.inspector.has_diag {
		fmt.eprintfln("FAIL  解码诊断没有数据")
		return 1
	}
	if s.inspector.diag.open_err != .None {
		fmt.eprintfln("FAIL  诊断解析失败: %v", s.inspector.diag.open_err)
		return 1
	}
	modality := ""
	for r in s.inspector.rows {
		if r.keyword == "Modality" do modality = r.value
	}
	if modality == "" {
		fmt.eprintfln("FAIL  标签里没有 Modality")
		return 1
	}
	fmt.printfln("tags   %d 行 · Modality=%s · 诊断 %s",
		len(s.inspector.rows), modality, s.inspector.diag.transfer_syntax)

	// Playback: the sidebar cursor and the pane must move together. A pane
	// that keeps its first frame while the cursor walks is the reported bug.
	if s.remote.total < 2 {
		fmt.println("cine   单帧检查，跳过播放")
		fmt.println("LOAD SELF-TEST OK")
		return 0
	}
	s, _ = update(s, Msg{kind = .Toggle_Cine})
	shown := make(map[string]bool)
	for step in 0 ..< min(s.remote.total * 2, 24) {
		s, _ = update(s, Msg{kind = .Cine_Tick})
		want := s.tree.entries[s.flips[s.active_vp].frames[s.flips[s.active_vp].cursor]].path
		deadline = time.tick_now()
		for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 5000 {
			s, _ = update(s, Msg{kind = .Remote_Poll})
			if f := s.vframes[s.active_vp]; f != nil && f.key.file == want {
				shown[want] = true
				break
			}
			time.sleep(2 * time.Millisecond)
		}
		if !shown[want] {
			fmt.eprintfln("FAIL  播放第 %d 步窗格没有跟上游标（%s）", step, want)
			return 1
		}
	}
	if len(shown) < 3 {
		fmt.eprintfln("FAIL  播放只显示了 %d 个不同帧", len(shown))
		return 1
	}
	fmt.printfln("cine   %d 步 · %d 个不同帧", min(s.remote.total, 6), len(shown))

	// The status bar must keep reporting the study's shape while playback
	// loops: a frame that left the cache is re-fetched, and counting those
	// re-fetches made the bar climb past the study size (4/4 → 5/4 → 6/4).
	if s.remote.fetched > s.remote.total {
		fmt.eprintfln("FAIL  状态栏帧数超过检查总帧数：%d/%d",
			s.remote.fetched, s.remote.total)
		return 1
	}
	if line := remote_status_line(&s); line != "" {
		fmt.printfln("status %s", line)
	}

	// Click a second series while the first is still streaming — the
	// reported flow: series 1 is playing, the user clicks a later series,
	// the pane keeps series 1's image. Do this BEFORE the study drains, or
	// the cache already holds S2 and the click proves nothing.
	if len(s.tree.studies) > 0 && len(s.tree.studies[0].series) > 1 {
		row := -1
		for r, i in s.rows {
			if r.kind == .Series && r.series == 1 do row = i
		}
		if row >= 0 {
			before := s.remote.fetched
			s, _ = update(s, Msg{kind = .Select_Row, row = row})
			// No playback: the click alone must switch the image.
			switched := false
			deadline = time.tick_now()
			for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 8000 {
				s, _ = update(s, Msg{kind = .Remote_Poll})
				if f := s.vframes[s.active_vp]; f != nil &&
				   strings.contains(f.key.file, "/S2/") {
					switched = true
					break
				}
				time.sleep(2 * time.Millisecond)
			}
			if !switched {
				fmt.eprintfln("FAIL  点击未加载完的序列后窗格没有切换（仍是 %s）",
					s.vframes[s.active_vp] != nil ? s.vframes[s.active_vp].key.file : "<nil>")
				return 1
			}
			fmt.printfln("click  点击切换到 %s（点击前已取 %d/%d）",
				s.vframes[s.active_vp].key.file, before, s.remote.total)

			// Playback on the new series must keep it moving. It may already
			// be running from the phase above; only start it when it is off,
			// or the toggle would STOP it.
			if !s.cine.playing do s, _ = update(s, Msg{kind = .Toggle_Cine})
			seen := make(map[string]bool)
			deadline = time.tick_now()
			for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 8000 {
				s, _ = update(s, Msg{kind = .Cine_Tick})
				s, _ = update(s, Msg{kind = .Remote_Poll})
				if f := s.vframes[s.active_vp]; f != nil do seen[f.key.file] = true
				if len(seen) >= 3 do break
				time.sleep(2 * time.Millisecond)
			}
			if len(seen) < 3 {
				fmt.eprintfln("FAIL  切换到新序列后播放不动（只显示了 %d 个不同帧）", len(seen))
				return 1
			}
			fmt.printfln("play   新序列播放 %d 个不同帧", len(seen))
		}
	}

	// Drain the rest so the counters are final.
	deadline = time.tick_now()
	for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 20000 {
		s, _ = update(s, Msg{kind = .Remote_Poll})
		if !remote_needs_poll(s) do break
		time.sleep(2 * time.Millisecond)
	}

	fmt.println("LOAD SELF-TEST OK")
	return 0
}
