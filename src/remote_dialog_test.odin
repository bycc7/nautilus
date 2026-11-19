package nautilus

// Integration tests for the Ctrl+T dialog's link field and its load flow.
// They drive the real view *and* the real `update`, so the whole round trip
// the user exercises is covered: a keystroke reaching the field, the caret
// surviving the frame boundary, Backspace/Delete acting where the caret sits,
// the keyboard being taken from the previous owner, and the load flow.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import rl "../vendor/skald"
import d "../vendor/dicom"
import remote "remote"

// Remote_Dialog_Fixture is a headless Skald context: the view tree is only
// constructed, never rendered, so no Vulkan device is needed.
Remote_Dialog_Fixture :: struct {
	th:    rl.Theme,
	ws:    rl.Widget_Store,
	input: rl.Input,
	msgs:  [dynamic]Msg,
	ctx:   rl.Ctx(Msg),
	state: App_State,
}

remote_dialog_fixture_init :: proc(f: ^Remote_Dialog_Fixture) {
	f.th = rl.theme_dark()
	rl.widget_store_init(&f.ws)
	f.msgs = make([dynamic]Msg, 0, 8)
	f.ctx = rl.Ctx(Msg){theme = &f.th, input = &f.input, msgs = &f.msgs, widgets = &f.ws}
	rl.widget_store_frame_reset(&f.ws)
}

remote_dialog_fixture_destroy :: proc(f: ^Remote_Dialog_Fixture) {
	rl.widget_store_destroy(&f.ws)
	delete(f.msgs)
	if f.state.remote.dialog.link != "" do delete(f.state.remote.dialog.link)
	if f.state.remote.dialog.err != "" do delete(f.state.remote.dialog.err)
}

// remote_dialog_field_id is the id Skald stores the field under. Explicit ids
// are normalized into the high half by `widget_resolve_id`, so the raw
// constant addresses no slot.
remote_dialog_field_id :: proc() -> rl.Widget_ID {
	return REMOTE_FIELD_ID | rl.WIDGET_ID_EXPLICIT_BIT
}

// remote_dialog_pump_msgs runs the view's Msgs through the real update, the
// way the run loop does after every frame.
@(private)
remote_dialog_pump_msgs :: proc(f: ^Remote_Dialog_Fixture) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	for len(f.msgs) > 0 {
		batch := make([dynamic]Msg, context.temp_allocator)
		append(&batch, ..f.msgs[:])
		clear(&f.msgs)
		for m in batch {
			f.state, _ = update(f.state, m)
		}
	}
}

// remote_dialog_build_frame advances one frame, rebuilds the dialog and
// applies the resulting Msgs, so each call is one full frame of the loop.
@(private)
remote_dialog_build_frame :: proc(f: ^Remote_Dialog_Fixture) {
	rl.widget_store_frame_reset(&f.ws)
	remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})
	remote_dialog_pump_msgs(f)
}

// remote_dialog_caret is the caret the field will act from next frame.
@(private)
remote_dialog_caret :: proc(f: ^Remote_Dialog_Fixture) -> int {
	return f.ws.states[remote_dialog_field_id()].cursor_pos
}

// ---------------------------------------------------------------------------
// Widget-id hygiene.
//
// Skald keys every stateful widget by Widget_ID and resets a slot when the
// kind stored there no longer matches the caller's. Two surfaces sharing an
// id therefore don't just fight over clicks — the later builder's state is
// wiped every frame. This is what broke the link field: the toolbar's
// 0x7B00/0x7B01 buttons overwrote the field's slot with a Click_Zone, so its
// `cursor_pos` was zeroed each frame and every keystroke inserted at 0.

@(test)
remote_dialog_ids_do_not_collide_with_the_toolbar :: proc(t: ^testing.T) {
	ids := []rl.Widget_ID{REMOTE_DIALOG_ID, REMOTE_FIELD_ID,
		REMOTE_CLEAR_ID, REMOTE_LOAD_ID}

	for id, i in ids {
		testing.expectf(t, id & rl.WIDGET_ID_EXPLICIT_BIT == 0,
			"id 0x%X must be a raw constant, not a resolved id", u64(id))
		for j in i + 1 ..< len(ids) {
			testing.expectf(t, id != ids[j],
				"dialog ids 0x%X and 0x%X are the same slot", u64(id), u64(ids[j]))
		}
		// The toolbar owns TB_ID_BASE..+15; a dialog id inside that block is
		// the collision that ate the caret.
		testing.expectf(t, u64(id) < TB_ID_BASE || u64(id) >= TB_ID_BASE + 16,
			"dialog id 0x%X sits in the toolbar's 0x%X..0x%X block",
			u64(id), TB_ID_BASE, TB_ID_BASE + 15)
	}
}

@(test)
remote_dialog_typing_reaches_the_field :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true
	f.input.text = "http://host/path?studyUid=1"
	remote_dialog_build_frame(&f)

	// The typed bytes must reach app state. `on_link` hands over a
	// frame-arena string, so update has to own a copy; storing the slice
	// itself left `dialog.link` pointing at freed memory and Load then sent
	// an empty link.
	testing.expect_value(t, f.state.remote.dialog.link, f.input.text)

	// The field is a real `text_input`, so it asks Skald to switch SDL text
	// input on. Without that request SDL never emits SDL_EVENT_TEXT_INPUT:
	// `input.text` stays empty and the field cannot be typed into at all.
	testing.expectf(t, f.ctx.widgets.wants_text_input,
		"the open link field must request SDL text input")
}

@(test)
remote_dialog_closed_keeps_text_input_off :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	remote_dialog_build_frame(&f) // dialog closed

	testing.expectf(t, !f.ctx.widgets.wants_text_input,
		"a closed dialog must not keep SDL text input on")
}

@(test)
remote_dialog_takes_the_keyboard_from_the_previous_owner :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	// A tag-search field was focused when Ctrl+T was pressed.
	previous := rl.hash_id("tag-search")
	f.ws.focused_id = previous

	f.state.remote.dialog.open = true
	remote_dialog_build_frame(&f)

	testing.expectf(t, f.ws.focused_id == remote_dialog_field_id(),
		"the dialog's field must own the keyboard")
	testing.expectf(t, f.ws.focus_return_id == previous,
		"the previous owner must be remembered for the close transition")
}

@(test)
remote_dialog_field_edits_across_frames :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true

	// Frame 1: type. The caret sits at the end.
	f.input = rl.Input{text = "abc"}
	remote_dialog_build_frame(&f)
	testing.expect_value(t, f.state.remote.dialog.link, "abc")
	testing.expect_value(t, remote_dialog_caret(&f), 3)

	// Frame 2: left arrow. The next frame must act from the moved caret —
	// the widget this replaced clamped the caret back to 0 every frame, so
	// arrows snapped to the front and Backspace had nothing to delete.
	f.input = rl.Input{keys_pressed = {.Left}}
	remote_dialog_build_frame(&f)
	testing.expect_value(t, remote_dialog_caret(&f), 2)

	// Frame 3: Backspace deletes at the caret, not at the end.
	f.input = rl.Input{keys_pressed = {.Backspace}}
	remote_dialog_build_frame(&f)
	testing.expect_value(t, f.state.remote.dialog.link, "ac")
	testing.expect_value(t, remote_dialog_caret(&f), 1)

	// Frame 4: Delete removes forward. This is the reported "cannot delete".
	f.input = rl.Input{keys_pressed = {.Delete}}
	remote_dialog_build_frame(&f)
	testing.expect_value(t, f.state.remote.dialog.link, "a")
}

@(test)
remote_dialog_typing_does_not_drive_the_viewer :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true
	remote_dialog_build_frame(&f) // field is focused from here on

	// The app-level shortcut layer must stay out of the way while the field
	// owns the keyboard: otherwise typing "h" flips the image and Delete
	// erases under the cursor instead of editing the link.
	app_typing = rl.is_typing(&f.ctx)
	app_dialog_open = f.state.remote.dialog.open
	defer {
		app_typing = false
		app_dialog_open = false
	}
	testing.expectf(t, app_typing, "a focused link field is typing")
	for k in ([]rl.Key{.H, .Space, .Delete, .Left, .Right, .R}) {
		testing.expect_value(t,
			handle_key(rl.Key_Event{key = k, pressed = true}).kind,
			Msg_Kind.Noop)
	}
}

@(test)
remote_load_without_a_link_explains_itself :: proc(t: ^testing.T) {
	s: App_State
	remote_begin_load(&s)
	testing.expectf(t, !s.remote.dialog.busy, "an empty link must not start a load")
	testing.expectf(t, s.remote.loading == nil, "an empty link must open no session")
	testing.expectf(t, s.remote.dialog.err != "", "the dialog must say what is missing")
}

@(test)
remote_load_rejects_a_broken_link_without_networking :: proc(t: ^testing.T) {
	s: App_State
	s.remote.dialog.link = strings.clone("https://host/?studyUid=1")
	defer delete(s.remote.dialog.link)
	remote_begin_load(&s)
	testing.expectf(t, !s.remote.dialog.busy, "a rejected link must not stay busy")
	testing.expectf(t, s.remote.loading == nil, "a rejected link must open no session")
	testing.expectf(t, s.remote.dialog.err != "", "the dialog must explain the bad link")
}

@(test)
remote_index_failure_ends_the_busy_state :: proc(t: ^testing.T) {
	// A session whose index already failed, without a socket: exactly the
	// state the pump sees one frame after the server answers 401.
	h := new(remote.Session)
	h.index_done = true
	h.index_failed = true
	h.index_err = "token 已过期"

	s: App_State
	s.remote.loading = h
	s.remote.dialog.open = true
	s.remote.dialog.busy = true
	s.remote.dialog.status = "正在读取索引…"

	testing.expectf(t, remote_needs_poll(s), "a loading session needs polling")

	remote_pump(&s)
	defer if s.remote.dialog.err != "" do delete(s.remote.dialog.err)

	testing.expectf(t, !s.remote.dialog.busy, "a failed index must clear the busy flag")
	testing.expectf(t, s.remote.loading == nil, "a failed index must close the session")
	testing.expectf(t, strings.contains(s.remote.dialog.err, "token"),
		"the dialog must show the server's reason")
}

@(test)
remote_index_ready_installs_the_sidebar :: proc(t: ^testing.T) {
	study := new(remote.Study_Index)
	// free_study owns every string, so the fake index must own its bytes.
	study.patient_name = strings.clone("患者")
	study.study_desc = strings.clone("胸部 CT")
	study.study_uid = strings.clone("1.2.3")
	study.series = make([]remote.Remote_Series, 0)

	h := new(remote.Session)
	h.index_done = true
	h.study = study

	s: App_State
	s.remote.loading = h
	s.remote.dialog.open = true
	s.remote.dialog.busy = true
	s.remote.dialog.status = "正在读取索引…"

	remote_pump(&s)
	defer {
		remote_close_all(&s)
		if s.status_text != "" do delete(s.status_text)
		if s.has_tree {
			sidebar_destroy_rows(s.rows)
			study_tree_destroy(&s.tree)
		}
	}

	testing.expectf(t, s.remote.session == h, "the loading session must be promoted")
	testing.expectf(t, s.remote.loading == nil, "the loading slot must be cleared")
	testing.expectf(t, s.remote.index == study, "the index must be adopted")
	testing.expectf(t, s.has_tree, "the sidebar tree must be built")
	testing.expectf(t, !s.remote.dialog.busy, "a ready index ends the busy state")
	testing.expectf(t, !s.remote.dialog.open,
		"a ready index closes the dialog (spec §4)")
	testing.expectf(t, !remote_needs_poll(s),
		"a study with no series left to fetch needs no polling")
}

// ---------------------------------------------------------------------------
// Download button.
//
// The dialog is the only place the export is reachable, so the button and the
// Msg it produces are the seam that decides whether the feature exists at all.

// remote_dialog_click presses and releases one of the dialog's buttons and
// returns the Msgs the click produced.
@(private)
remote_dialog_click :: proc(f: ^Remote_Dialog_Fixture, raw_id: rl.Widget_ID) -> []Msg {
	id := raw_id | rl.WIDGET_ID_EXPLICIT_BIT
	area := rl.Rect{0, 0, 60, 26}

	f.ws.states[id] = rl.Widget_State{
		kind = .Click_Zone, last_rect = area, last_frame = f.ws.frame,
	}
	f.input = rl.Input{}
	f.input.mouse_pos = {30, 13}
	f.input.mouse_pressed[.Left] = true
	f.input.mouse_buttons[.Left] = true
	f.input.mouse_click_count[.Left] = 1

	rl.widget_store_frame_reset(&f.ws)
	f.ws.states[id] = rl.Widget_State{
		kind = .Click_Zone, last_rect = area, last_frame = f.ws.frame,
	}
	clear(&f.msgs)
	remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})

	rl.widget_store_frame_reset(&f.ws)
	f.input = rl.Input{}
	f.input.mouse_pos = {30, 13}
	f.input.mouse_released[.Left] = true
	remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})

	// Default heap: the callers free this with `delete(msgs)` outside the
	// frame, where the temp arena is already gone.
	out := make([]Msg, len(f.msgs))
	copy(out, f.msgs[:])
	clear(&f.msgs)
	return out
}

@(test)
remote_dialog_download_button_starts_the_export :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	// A study is loaded, so the download button has something to export.
	f.state.remote.dialog.open = true
	f.state.has_tree = true
	f.state.remote.total = 3

	msgs := remote_dialog_click(&f, REMOTE_DOWNLOAD_ID)
	defer delete(msgs)

	found := false
	for m in msgs do if m.kind == .Remote_Download do found = true
	testing.expectf(t, found, "the download button must send Remote_Download")
}

@(test)
remote_dialog_download_button_is_hidden_while_busy :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true
	f.state.remote.dialog.busy = true
	f.state.has_tree = true

	msgs := remote_dialog_click(&f, REMOTE_DOWNLOAD_ID)
	defer delete(msgs)

	for m in msgs {
		testing.expectf(t, m.kind != .Remote_Download,
			"a busy dialog must not start a second export")
	}
}

// ---------------------------------------------------------------------------
// The status lines must not spill the dialog.
//
// A real export produced
// "已保存 C:\Users\Bryce\Downloads\11现场缺陷_03_腰椎间盘（成人）_A9DF45199CE3.zip",
// which ran past the modal's edge and out over the image behind it: the line
// is one unwrapped `text` node, so it draws its full width no matter what the
// column assigned it.

// remote_dialog_find_text walks the built tree for the first text node whose
// string starts with `prefix`.
@(private)
remote_dialog_find_text :: proc(v: rl.View, prefix: string) -> (rl.View_Text, bool) {
	#partial switch n in v {
	case rl.View_Text:
		if strings.has_prefix(n.str, prefix) do return n, true
	case rl.View_Stack:
		for c in n.children {
			if found, ok := remote_dialog_find_text(c, prefix); ok do return found, true
		}
	case rl.View_Dialog:
		if n.child != nil {
			if found, ok := remote_dialog_find_text(n.child^, prefix); ok do return found, true
		}
		if n.measure != nil {
			if found, ok := remote_dialog_find_text(n.measure^, prefix); ok do return found, true
		}
	}
	return {}, false
}

@(test)
remote_dialog_result_line_elides_instead_of_spilling :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true
	f.state.has_tree = true
	// The path that was actually produced, long enough to overflow.
	f.state.export.result = strings.clone(
		`已保存 C:\Users\Bryce\Downloads\11现场缺陷_03_腰椎间盘（成人）_A9DF45199CE3.zip`)

	rl.widget_store_frame_reset(&f.ws)
	root := remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})

	line, ok := remote_dialog_find_text(root, "已保存")
	testing.expectf(t, ok, "the export result must be rendered")
	if !ok do return

	// `.Ellipsis` elides only when the node is single-line (max_width 0) and
	// the parent constrains the width. Setting max_width would wrap it into a
	// multi-line paragraph instead, which is the bug `clipped_label` fixed.
	testing.expectf(t, line.overflow == rl.Text_Overflow.Ellipsis,
		"a long save path must elide, not spill (overflow=%v)", line.overflow)
	testing.expectf(t, line.max_width == 0,
		"max_width would wrap the path into a paragraph (max_width=%v)", line.max_width)
}

@(test)
remote_dialog_export_progress_elides :: proc(t: ^testing.T) {
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)

	f.state.remote.dialog.open = true
	f.state.has_tree = true
	f.state.export.active = true
	f.state.export.label = strings.clone(
		"正在下载 1180/1200（12 个失败，正在重试第 3 个实例，网络较慢请稍候）")

	rl.widget_store_frame_reset(&f.ws)
	root := remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})

	line, ok := remote_dialog_find_text(root, "正在下载")
	testing.expectf(t, ok, "the export progress must be rendered")
	if !ok do return
	testing.expectf(t, line.overflow == rl.Text_Overflow.Ellipsis,
		"progress text must elide (overflow=%v)", line.overflow)
}

// ---------------------------------------------------------------------------
// The four things the export flow got wrong.
//
// Reported against a real hospital server: a link that was never loaded could
// not be downloaded, the progress line vanished the moment the dialog closed,
// 清空 left the "已保存 …" line behind, and a running export could still be
// cleared.

// download_dialog_state builds the state a finished export leaves behind.
@(private)
download_dialog_state :: proc(s: ^App_State, zip: string) {
	s.export.zip_path = strings.clone(zip)
	s.export.result = strings.clone(fmt.aprintf("已保存 %s", zip))
}

@(test)
download_without_a_loaded_link_uses_the_typed_one :: proc(t: ^testing.T) {
	// The report: paste a link, press 下载, nothing happens. The button must
	// mean "load this link, then export it", not "export whatever is
	// already open".
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	// A real localhost PACS: the point is that 下载 loads the pasted link,
	// so the link has to be loadable.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49901)
	defer fake_pacs_stop(pacs)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, s.export_pending,
		"下载 must queue the export and start the load for the pasted link")
	testing.expectf(t, s.remote.loading != nil,
		"the pasted link must start loading (err=%q busy=%v pending=%v)",
		s.remote.dialog.err, s.remote.dialog.busy, s.export_pending)

	// Pump the load to completion: the queued export must start by itself,
	// and it must NOT install the study — 下载 fetches, 加载 displays.
	export_test_wait(&s, 600)
	testing.expectf(t, !s.has_tree,
		"下载 must not install the study it is only exporting")
	testing.expectf(t, s.export_pending == false,
		"the queued export must be released once the index arrives")
	testing.expectf(t, s.export_job != nil || s.export.result != "" || s.export.done > 0,
		"the export must start after the index (done=%d err=%q)", s.export.done, s.export.err)
}

@(test)
download_keeps_showing_progress_after_the_dialog_closes :: proc(t: ^testing.T) {
	// The dialog closes when the index installs, which is exactly when the
	// export begins — so the progress had nowhere to appear.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.export.active = true
	s.export.done = 3
	s.export.total = 40
	s.export.label = strings.clone("正在下载 3/40")

	line := status_bar_export_line(&s)
	testing.expectf(t, strings.contains(line, "3/40"),
		"the status bar must keep showing export progress: %q", line)
}

@(test)
clear_removes_the_finished_export_line :: proc(t: ^testing.T) {
	// The report: 清空 empties the field but "已保存 …" stays.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	download_dialog_state(&s, `C:\Users\Bryce\Downloads\study.zip`)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Clear})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, s.export.result == "",
		"清空 must clear the saved-path line too: %q", s.export.result)
	testing.expectf(t, s.remote.dialog.link == "", "清空 must empty the field")
}

@(test)
clear_is_refused_while_downloading :: proc(t: ^testing.T) {
	// 清空 during an export would wipe the link that says which study is
	// being written; the dialog must say so instead of obeying.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = strings.clone("http://host/path?studyUid=S")
	s.export.active = true
	s.export.label = strings.clone("正在下载 1/10")

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Clear})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, s.remote.dialog.link != "",
		"清空 must not empty the field during a download")
	testing.expectf(t, strings.contains(s.remote.dialog.err, "下载"),
		"the dialog must explain why 清空 was refused: %q", s.remote.dialog.err)
}

@(test)
download_is_refused_while_exporting :: proc(t: ^testing.T) {
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.export.active = true
	s.export.label = strings.clone("正在下载 1/10")

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, s.export_pending == false,
		"a second download must not queue another export")
	testing.expectf(t, strings.contains(s.remote.dialog.err, "下载"),
		"the dialog must explain the refusal: %q", s.remote.dialog.err)
}

@(test)
a_failed_load_releases_the_pending_download :: proc(t: ^testing.T) {
	// The reported screenshot: the very first 下载 says "正在下载，请等待
	// 当前导出完成". The load it armed failed (unreachable host, expired
	// token), and the failure branch cleared `busy` but not `export_pending`
	// — so every later click believed an export was running.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.export_pending = true

	// The state the pump sees one frame after the server refuses: the index
	// is done, failed, and carries the reason.
	h := new(remote.Session)
	h.index_done = true
	h.index_failed = true
	h.index_err = strings.clone("无法连接服务器")
	s.remote.loading = h
	s.remote.dialog.busy = true

	remote_pump(&s)

	testing.expectf(t, s.export_pending == false,
		"a failed load must release the queued download")
	testing.expectf(t, s.remote.loading == nil, "the failed session must be closed")
	testing.expectf(t, strings.contains(s.remote.dialog.err, "无法连接"),
		"the dialog must show the load failure: %q", s.remote.dialog.err)
}

@(test)
a_failed_load_lets_the_next_download_try_again :: proc(t: ^testing.T) {
	// The user's second attempt must reach the load, not the refusal.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	// A reachable PACS: the retry must actually start a load, so the link has
	// to parse and dial.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49941)
	defer fake_pacs_stop(pacs)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	h := new(remote.Session)
	h.index_done = true
	h.index_failed = true
	h.index_err = strings.clone("无法连接服务器")
	s.remote.loading = h
	s.export_pending = true
	remote_pump(&s)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, !strings.contains(s.remote.dialog.err, "正在下载"),
		"a retry must not be refused as already-downloading: %q", s.remote.dialog.err)
	testing.expectf(t, s.export_pending || s.remote.loading != nil,
		"the retry must arm the download and start its load again (pending=%v loading=%v err=%q)",
		s.export_pending, s.remote.loading != nil, s.remote.dialog.err)
}

@(test)
a_pending_download_shows_its_progress :: proc(t: ^testing.T) {
	// The reported "没有进度": while a 下载 waits for its index, `active` is
	// still false, so both the dialog line and the status bar rendered
	// nothing at all — the click looked ignored until the download began.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.export_pending = true
	s.export.label = strings.clone("正在读取索引… 0/40")

	line := status_bar_export_line(&s)
	testing.expectf(t, line != "", "the bar must show the pending download")
	testing.expectf(t, strings.contains(line, "索引"),
		"the bar must say the index is being read: %q", line)

	// The dialog's own line has the same gate.
	f: Remote_Dialog_Fixture
	remote_dialog_fixture_init(&f)
	defer remote_dialog_fixture_destroy(&f)
	f.state.remote.dialog.open = true
	f.state.export_pending = true
	f.state.export.label = strings.clone("正在读取索引… 0/40")
	defer delete(f.state.export.label)

	rl.widget_store_frame_reset(&f.ws)
	root := remote_dialog_view(&f.ctx, &f.state,
		Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear})

	shown, ok := remote_dialog_find_text(root, "正在读取索引")
	testing.expectf(t, ok, "the dialog must show the pending download too")
	_ = shown
}

// ---------------------------------------------------------------------------
// 下载 must not behave like 加载.
//
// Reported: pressing 下载 on a fresh link closed the dialog and put the study
// on screen. A download only needs the index and a session to fetch through —
// building the sidebar, binding the panes and queueing frames is what 加载 is
// for, and doing it as a side effect of exporting hijacked the viewer.

@(test)
download_of_a_fresh_link_leaves_the_viewer_alone :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49951)
	defer fake_pacs_stop(pacs)

	// Keep the archive out of the real Downloads folder.
	dir := "dl_test_a"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory(dir) == nil || os.exists(dir))
	defer os.remove_all(dir)

	s := remote_e2e_state(8)
	s.export_target_override = dir
	defer state_destroy(&s)

	// Nothing is open yet: no tree, no pane, dialog up.
	testing.expectf(t, !s.has_tree, "precondition: no study on screen")
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	export_test_wait(&s, 900)

	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, s.export.zip_path != "", "the export must produce a zip")
	testing.expectf(t, !s.has_tree,
		"下载 must not build the sidebar tree (that is 加载's job)")
	testing.expectf(t, s.vframes[s.active_vp] == nil,
		"下载 must not put a frame in the pane")
	testing.expectf(t, s.remote.dialog.open,
		"下载 must leave the dialog open so its progress stays visible")
}

@(test)
download_does_not_disturb_a_study_already_on_screen :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49971)
	defer fake_pacs_stop(pacs)

	// Keep the archive out of the real Downloads folder.
	dir := "dl_test_b"
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory(dir) == nil || os.exists(dir))
	defer os.remove_all(dir)

	s := remote_e2e_state(8)
	s.export_target_override = dir
	defer state_destroy(&s)
	export_test_load(t, &s, pacs) // 加载: tree + pane exist

	// Re-open the dialog on the same link and export.
	s.remote.dialog.open = true
	before_rows := len(s.rows)
	before_total := s.remote.total

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns
	export_test_wait(&s, 900)

	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, s.has_tree, "the study on screen must stay")
	testing.expectf(t, len(s.rows) == before_rows,
		"the sidebar must not be rebuilt: %d rows before, %d after", before_rows, len(s.rows))
	testing.expectf(t, s.remote.total == before_total,
		"the frame count must not change: %d before, %d after", before_total, s.remote.total)
	testing.expectf(t, s.remote.dialog.open,
		"下载 must leave the dialog open")
}

@(test)
a_finished_download_clears_the_busy_state :: proc(t: ^testing.T) {
	// The reported screenshot: 下载 finished (the green 已保存 line is up) but
	// the dialog still showed "正在读取索引…" and had no buttons. Only
	// `remote_install_index` cleared `busy`, and the download path no longer
	// goes through it.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49981)
	defer fake_pacs_stop(pacs)

	dir := "dl_test_c"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)

	s := remote_e2e_state(8)
	s.export_target_override = dir
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	export_test_wait(&s, 900)

	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, !s.remote.dialog.busy,
		"a finished download must clear the busy state (status=%q)", s.remote.dialog.status)
	testing.expectf(t, s.remote.dialog.status == "",
		"the stale '正在读取索引…' must go: %q", s.remote.dialog.status)
	testing.expectf(t, s.remote.loading == nil, "the loading slot must be released")
}

@(test)
a_failed_export_clears_the_busy_state :: proc(t: ^testing.T) {
	// The same latch on the failure path. A real failing export: the target
	// directory is a path that cannot be created, so the worker reports
	// "无法创建目录" and the dialog must hand the buttons back.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(strings.clone(fake_pacs_index(2)), dicom, 49991)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(8)
	// A file where the directory should be: make_directory_all fails.
	blocker := "dl_test_blocker"
	_ = os.remove_all(blocker)
	_ = os.write_entire_file(blocker, []u8{'x'})
	defer os.remove_all(blocker)
	s.export_target_override = blocker
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns

	export_test_wait(&s, 900)

	testing.expectf(t, s.export.err != "", "the export must report its failure")
	testing.expectf(t, !s.remote.dialog.busy,
		"a failed download must release the busy latch (err=%q)", s.export.err)
	testing.expectf(t, s.remote.dialog.status == "",
		"the stale status must go: %q", s.remote.dialog.status)
}

// ---------------------------------------------------------------------------
// Teardown must own the dialog's strings.
//
// `state_destroy` freed `dialog.link` but not `dialog.err` or `dialog.status`,
// so every session that reported a failure leaked both. The tests were
// masking it by freeing them by hand.

@(test)
state_destroy_frees_the_dialog_strings :: proc(t: ^testing.T) {
	// Leak-checked by the runner: the assertion is that teardown runs without
	// the caller touching these fields.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	s.remote.dialog.link = strings.clone("http://host/x?studyUid=S")
	s.remote.dialog.err = strings.clone("无法连接服务器")
	s.remote.dialog.status = "正在读取索引…" // literal, never freed
	state_destroy(&s)
	testing.expect(t, true)
}

// ---------------------------------------------------------------------------
// The probe reads the displayed pixel, not the raw byte at that index.
//
// `probe_pixel` indexed `frame.raw` as `y*cols + x`, which is the sample
// offset only for a single-sample frame. On a 3-sample colour image it read
// the green channel of an earlier pixel, and the readout showed chroma (128)
// for a dark pixel.

@(test)
probe_reads_the_colour_pixel_at_the_cursor :: proc(t: ^testing.T) {
	frame := Cached_Frame{}
	frame.info.rows = 2
	frame.info.cols = 2
	frame.info.samples = 3
	frame.info.bytes_per_sample = 1
	frame.info.photometric = .RGB
	// Two pixels: (10,20,30) and (40,50,60).
	frame.raw = []u8{10, 20, 30, 40, 50, 60}
	frame.window = d.Render_Options{center = 128, width = 256, valid_window = true}

	vp: Viewport_Window
	probe_pixel(&vp, &frame, 1, 0) // the second pixel
	testing.expectf(t, vp.probe_xy.x == 1 && vp.probe_xy.y == 0,
		"probe position, got %v", vp.probe_xy)
	// The readout must be that pixel's R (40), not byte 1 of the buffer (20).
	testing.expectf(t, vp.probe_real == 40,
		"the probe must read the pixel under the cursor, got %.0f (want 40)", vp.probe_real)
}

// The reported screenshot: the dialog showed "正在下载 480/1085（12 个失败）"
// but had no buttons and still read "正在读取索引…" underneath. Two separate
// faults, both about the busy latch outliving the phase it described.

@(test)
download_progress_does_not_keep_the_buttons_hidden :: proc(t: ^testing.T) {
	// `busy` means "the index request is in flight". Once the export is
	// actually fetching, the index is long since here, so leaving `busy` set
	// hides the buttons for the whole download — hours on a 1000-frame study.
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.busy = true
	s.remote.dialog.status = "正在读取索引…"
	s.export.active = true
	s.export.done = 480
	s.export.total = 1085
	s.export.label = strings.clone("正在下载 480/1085（12 个失败）")
	defer delete(s.export.label)

	// The frame that draws the dialog must see buttons: the export is running,
	// the index is not.
	testing.expectf(t, !dialog_should_show_progress_only(&s),
		"an export in progress is not an index read: the buttons must come back")
}

@(test)
index_phase_still_hides_the_buttons :: proc(t: ^testing.T) {
	s: App_State
	frame_cache_init(&s.cache, 4, 1 << 20)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.busy = true
	s.remote.dialog.status = "正在读取索引…"
	s.export_pending = true

	testing.expectf(t, dialog_should_show_progress_only(&s),
		"while the index is being read there is nothing to press")
}
