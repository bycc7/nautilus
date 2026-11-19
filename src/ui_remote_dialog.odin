package nautilus

// Ctrl+T: the remote-study dialog (spec §4).
//
// The dialog is chrome only — it collects a link, shows the session's state
// and hands the parsed endpoint to update. All transport work happens in the
// remote package.

import "core:fmt"
import rl "../vendor/skald"

Remote_Dialog :: struct {
	open:    bool,
	link:    string, // owned; what the user typed
	err:     string, // owned; last failure, shown inline
	busy:    bool,   // a load is in flight
	// status is the one-line progress text ("正在读取索引…").
	status: string,
}

// Explicit widget-id block. Ranges are owned per surface — the toolbar owns
// 0x7B00..0x7B0F, the inspector 0x7A00.. — and MUST NOT overlap: two widgets
// sharing a slot make Skald's kind check reset the survivor's state every
// frame. That is exactly how this dialog lost its caret: the toolbar's
// 0x7B00/0x7B01 buttons stamped the field's slot as a Click_Zone, so
// `widget_get(.Text_Input)` saw a kind mismatch and zeroed `cursor_pos`, and
// every keystroke inserted at 0 while arrows and Backspace acted on nothing.
REMOTE_DIALOG_ID :: rl.Widget_ID(0x7C00)
REMOTE_FIELD_ID :: rl.Widget_ID(0x7C01)
REMOTE_CLEAR_ID :: rl.Widget_ID(0x7C02)
REMOTE_LOAD_ID :: rl.Widget_ID(0x7C03)
REMOTE_DOWNLOAD_ID :: rl.Widget_ID(0x7C04)

// dialog_should_show_progress_only decides whether the action row is replaced
// by the "加载中…" line.
//
// `busy` describes the INDEX request, and only that: while it is in flight
// there is nothing to press, because the link is being read. An export that
// has moved on to fetching has long since received its index — keeping the
// latch up hid the buttons for the whole download (hours on a 1000-frame
// study), and the dialog still read "正在读取索引…" under the progress line.
dialog_should_show_progress_only :: proc(s: ^App_State) -> bool {
	if s.export.active do return false // fetching: buttons belong back
	return s.remote.dialog.busy
}

// remote_dialog_view builds the modal. `on_load` fires on the button or
// Enter, `on_clear` empties the field.
remote_dialog_view :: proc(ctx: ^rl.Ctx(Msg), s: ^App_State,
	on_load: Msg, on_clear: Msg, on_download := Msg{kind = .Remote_Download}) -> rl.View {
	th := ctx.theme
	// NOTE: no early return here. `dialog` must be BUILT every frame even
	// when closed — it is the node that stamps the modal rect the input
	// layer uses to swallow clicks. Returning a spacer instead let every
	// click fall through to the viewport underneath.
	field_id := REMOTE_FIELD_ID | rl.WIDGET_ID_EXPLICIT_BIT
	open := s.remote.dialog.open

	// The field owns the keyboard while the dialog is up. Skald's `dialog`
	// seeds focus only on its open transition, and the field is built before
	// that call, so the seed landed a frame late — the first keystrokes went
	// to whatever was focused before Ctrl+T (the tag search, a picker) and
	// the caret never appeared. Assert it here, before the widget builds, and
	// park the previous owner so closing hands it back. The field is the
	// modal's only focusable widget, so this can't fight Tab.
	if open && ctx.widgets.focused_id != field_id {
		if ctx.widgets.focus_return_id == 0 {
			ctx.widgets.focus_return_id = ctx.widgets.focused_id
		}
		rl.widget_focus(ctx, field_id)
	}

	on_link :: proc(v: string) -> Msg {
		return Msg{kind = .Remote_Link, text = v}
	}

	// A real `text_input`: it owns the caret, selection, Backspace/Delete,
	// clipboard, IME and click-to-place, and it sets `wants_text_input` so
	// the run loop turns SDL text input on. The app-owned copy this replaced
	// had to re-implement all of that, and got it wrong — no SDL text-input
	// request (so nothing could be typed), a caret clamped to 0 every frame
	// (so arrows snapped back and Backspace had nothing to delete), and a
	// sticky global focus latch that leaked across dialogs.
	//
	// The one-frame lag between `on_link` and `update` is the framework's
	// normal contract: the widget keeps its own `cursor_pos`, and the value
	// only ever grows because update stores the clone it was handed.
	//
	// `disabled` while closed keeps the invisible field out of the Tab ring
	// and stops it claiming SDL text input behind a closed modal.
	field := rl.text_input(ctx, s.remote.dialog.link, on_link,
		id          = REMOTE_FIELD_ID,
		placeholder = "粘贴阅片链接（http://… 或 lwbsviewer://…）",
		height      = scl(30),
		font_size   = th.font.size_sm,
		padding     = {scl(6), scl(4)},
		bg          = th.color.bg,
		fg          = th.color.fg,
		border      = th.color.border,
		disabled    = !open,
		escape_clears = false,
		invalid     = s.remote.dialog.err != "",
	)

	// Busy replaces the buttons with a status line: the dialog stays open
	// so a failure can be reported in place.
	actions := rl.row(
		rl.spacer(scl(8)),
		rl.text("加载中…", th.color.fg_muted, th.font.size_xs),
		width = 0, height = scl(24), cross_align = .Center,
	)
	if !dialog_should_show_progress_only(s) {
		// 下载 exports the study that is already loaded: every frame as a
		// .dcm under one folder per series, the index response as
		// studyIndex.json, zipped into the user's Downloads folder. Disabled
		// while an export runs so a second worker cannot fight the first
		// over the same folder.
		download_color := th.color.fg_muted
		if s.has_tree && s.remote.index != nil && !s.export.active {
			download_color = th.color.fg
		}
		actions = rl.row(
			rl.flex(1, rl.spacer(0)),
			rl.clickable(ctx, rl.row(
				rl.text("下载", download_color, th.font.size_xs),
				height = scl(26), padding = th.spacing.sm,
				bg = th.color.surface, radius = th.radius.sm, cross_align = .Center,
			), on_download, id = REMOTE_DOWNLOAD_ID, focusable = false,
			   disabled = s.export.active),
			rl.clickable(ctx, rl.row(
				rl.text("清空", th.color.fg_muted, th.font.size_xs),
				height = scl(26), padding = th.spacing.sm,
				bg = th.color.surface, radius = th.radius.sm, cross_align = .Center,
			), on_clear, id = REMOTE_CLEAR_ID, focusable = false),
			rl.clickable(ctx, rl.row(
				rl.text("加载", th.color.primary, th.font.size_xs),
				height = scl(26), padding = th.spacing.sm,
				bg = th.color.elevated, radius = th.radius.sm, cross_align = .Center,
			), on_load, id = REMOTE_LOAD_ID, focusable = false),
			width = 0, height = scl(32), spacing = th.spacing.sm, cross_align = .Center,
		)
	}

	status := rl.spacer(0)
	// The index status describes the index request only. Once the export is
	// fetching, showing "正在读取索引…" under the progress line is stale text
	// from a phase that ended minutes ago.
	if s.remote.dialog.busy && s.remote.dialog.status != "" && !s.export.active {
		status = rl.text(s.remote.dialog.status, th.color.fg_muted, th.font.size_xs)
	}
	// Export progress and outcome share the status line: one dialog, one
	// "what is happening now".
	//
	// `.Ellipsis` with max_width 0: a save path is routinely longer than the
	// 520-px modal (the real one read
	// "已保存 C:\Users\Bryce\Downloads\11现场缺陷_03_腰椎间盘（成人）_A9DF45199CE3.zip"),
	// and an unwrapped text node draws its full width straight out over the
	// image behind the dialog. Setting max_width instead would wrap the path
	// into a paragraph, which is worse — this line must stay one line.
	export_line := rl.spacer(0)
	if (s.export.active || s.export_pending) && s.export.label != "" {
		export_line = rl.text(s.export.label, th.color.fg_muted, th.font.size_xs,
			0, 0, .Ellipsis)
	} else if s.export.result != "" {
		export_line = rl.text(s.export.result, th.color.success, th.font.size_xs,
			0, 0, .Ellipsis)
	} else if s.export.err != "" {
		export_line = rl.text(s.export.err, th.color.danger, th.font.size_xs,
			0, 0, .Ellipsis)
	}
	// The same overflow applies to a link error ("无法连接服务器：…") and to
	// the busy status, which quotes the server's own message.
	err_line := rl.spacer(0)
	if s.remote.dialog.err != "" {
		err_line = rl.text(s.remote.dialog.err, th.color.danger, th.font.size_xs,
			0, 0, .Ellipsis)
	}

	body := rl.col(
		rl.text("加载远程检查", th.color.fg, th.font.size_md),
		rl.spacer(scl(2)),
		rl.text("粘贴院方的阅片链接，自动读取序列并后台拉取图像。",
			th.color.fg_muted, th.font.size_xs),
		rl.spacer(scl(8)),
		field,
		rl.spacer(scl(4)),
		status,
		export_line,
		err_line,
		rl.spacer(scl(4)),
		actions,
		width = scl(520),
		height = 0,
		padding = th.spacing.md,
		cross_align = .Stretch,
	)

	return rl.dialog(ctx, open, body,
		on_dismiss = proc() -> Msg { return Msg{kind = .Remote_Close} },
		id = REMOTE_DIALOG_ID,
		width = scl(520),
		padding = th.spacing.md,
		bg = th.color.elevated,
		border = th.color.border,
	)
}

// remote_status_line is what the status bar shows while a remote study is
// open: patient/study identity plus the fetch progress.
remote_status_line :: proc(s: ^App_State) -> string {
	if s.remote.index == nil do return ""
	idx := s.remote.index
	return fmt.aprintf("%s · %s · %d 序列 · %d/%d 帧",
		idx.patient_name, idx.study_desc, len(idx.series),
		s.remote.fetched, s.remote.total)
}

// viewport_input strips pointer state while the remote dialog is up.
//
// Skald's dialog stamps its modal rect during RENDER, so the first frame a
// dialog is visible its rect is still empty and a click in that frame falls
// through to the canvas (which then re-windows the image). Gating here makes
// the modal behave from the very first frame.
viewport_input :: proc(in_: rl.Input, modal_open: bool) -> rl.Input {
	if !modal_open do return in_
	out := in_
	out.mouse_pressed = {}
	out.mouse_released = {}
	out.mouse_buttons = {}
	out.scroll = {}
	return out
}
