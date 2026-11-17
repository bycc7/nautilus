package nautilus

// Ctrl+T: the remote-study dialog (spec §4).
//
// The dialog is chrome only — it collects a link, shows the session's state
// and hands the parsed endpoint to update. All transport work happens in the
// remote package.

import "core:fmt"
import "core:os"
import "core:strings"
import rl "../vendor/skald"

Remote_Dialog :: struct {
	open:    bool,
	link:    string, // owned; what the user typed
	err:     string, // owned; last failure, shown inline
	busy:    bool,   // a load is in flight
	// status is the one-line progress text ("正在读取索引…").
	status: string,
}

REMOTE_DIALOG_ID :: rl.Widget_ID(0x7B00)

// remote_link_buffer parks the field's text for update to own: the input
// callback only sees a frame-arena string.
remote_link_buffer: string

// remote_link_live is the field's text as of its own last edit. The app
// state reaches the view one frame late (`on_link` only queues the value and
// `update` owns it next frame), so feeding `s.remote.dialog.link` straight
// back made the widget see a shorter string every frame: it clamped the
// caret to 0, arrows snapped back and Backspace had nothing to delete. Bind
// the field to this instead — it is updated inside the same build, so the
// value the widget reads always matches what it produced.
remote_link_live: string
remote_link_live_valid: bool

// link_edit is the dialog's field state (text is `remote_link_live`).
link_edit: Link_Edit

remote_link_live_set :: proc(v: string) {
	if remote_link_live != "" do delete(remote_link_live)
	remote_link_live = strings.clone(v)
	remote_link_live_valid = true
}

remote_link_live_reset :: proc() {
	if remote_link_live != "" do delete(remote_link_live)
	remote_link_live = ""
	remote_link_live_valid = false
	link_edit = Link_Edit{text = "", caret = 0, focused = false}
}

// `v` is a frame-arena string: the text input builds its result in the
// frame allotment, which dies when this frame ends. `update` runs on the
// next frame, so storing the slice left it dangling — the app state then
// read freed memory (usually zeros), which is why the field's value never
// advanced: the caret clamped back to 0 every frame, Backspace had nothing
// to delete, and Load sent an empty link. Own the bytes here instead.
remote_queue_link :: proc(v: string) {
	remote_link_live_set(v)
	if remote_link_buffer != "" do delete(remote_link_buffer)
	remote_link_buffer = strings.clone(v)
}
REMOTE_FIELD_ID :: rl.Widget_ID(0x7B01)

// remote_dialog_view builds the modal. `on_link` receives every edit,
// `on_load` fires on the button or Enter, `on_clear` empties the field.
remote_dialog_view :: proc(ctx: ^rl.Ctx(Msg), s: ^App_State,
	on_link: proc(v: string) -> Msg, on_load: Msg, on_clear: Msg) -> rl.View {
	th := ctx.theme
	// NOTE: no early return here. `dialog` must be BUILT every frame even
	// when closed — it is the node that stamps the modal rect the input
	// layer uses to swallow clicks. Returning a spacer instead let every
	// click fall through to the viewport underneath.

	link_edit.text = remote_link_live
	before_edit := link_edit.text
	if s.remote.dialog.open {
		link_key_edit(&link_edit, ctx.input^, context.temp_allocator)
	}
	if link_edit.text != before_edit {
		// Own the bytes before the frame allotment dies, then keep the field
		// reading that stable string so the caret index stays valid.
		remote_queue_link(link_edit.text)
		link_edit.text = remote_link_live
		rl.send(ctx, Msg{kind = .Remote_Link})
	}

	field := link_field(ctx, th, link_edit)
	if s.remote.dialog.open && !link_edit.focused {
		link_edit.focused = true
	}

	// Busy replaces the buttons with a status line: the dialog stays open
	// so a failure can be reported in place.
	actions := rl.row(
		rl.spacer(scl(8)),
		rl.text("清空", th.color.fg_muted, th.font.size_xs),
		width = 0, height = scl(24), cross_align = .Center,
	)
	if !s.remote.dialog.busy {
		actions = rl.row(
			rl.flex(1, rl.spacer(0)),
			rl.clickable(ctx, rl.row(
				rl.text("清空", th.color.fg_muted, th.font.size_xs),
				height = scl(26), padding = th.spacing.sm,
				bg = th.color.surface, radius = th.radius.sm, cross_align = .Center,
			), on_clear, id = rl.Widget_ID(0x7B02)),
			rl.clickable(ctx, rl.row(
				rl.text("加载", th.color.primary, th.font.size_xs),
				height = scl(26), padding = th.spacing.sm,
				bg = th.color.elevated, radius = th.radius.sm, cross_align = .Center,
			), on_load, id = rl.Widget_ID(0x7B03)),
			width = 0, height = scl(32), spacing = th.spacing.sm, cross_align = .Center,
		)
	}

	status := rl.spacer(0)
	if s.remote.dialog.busy && s.remote.dialog.status != "" {
		status = rl.text(s.remote.dialog.status, th.color.fg_muted, th.font.size_xs)
	}
	err_line := rl.spacer(0)
	if s.remote.dialog.err != "" {
		err_line = rl.text(s.remote.dialog.err, th.color.danger, th.font.size_xs)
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
		err_line,
		rl.spacer(scl(4)),
		actions,
		width = scl(520),
		height = 0,
		padding = th.spacing.md,
		cross_align = .Stretch,
	)

	return rl.dialog(ctx, s.remote.dialog.open, body,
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

// link_field renders the remote link input. App-owned: the caret index, the
// text and the focus flag all live in `Link_Edit`, so no widget state can
// reset them between frames.
link_field :: proc(ctx: ^rl.Ctx(Msg), th: ^rl.Theme, e: Link_Edit) -> rl.View {
	fs := th.font.size_sm
	caret := clamp(e.caret, 0, len(e.text))

	caret_bar := rl.rect([2]f32{scl(1), fs}, th.color.fg, 0)

	content: rl.View
	if len(e.text) == 0 {
		content = rl.row(
			caret_bar,
			rl.text("粘贴阅片链接（http://… 或 lwbsviewer://…）", th.color.fg_muted, fs),
			height = fs + scl(4), cross_align = .Center,
		)
	} else {
		content = rl.row(
			rl.text(e.text[:caret], th.color.fg, fs),
			caret_bar,
			rl.text(e.text[caret:], th.color.fg, fs),
			height = fs + scl(4), cross_align = .Center,
		)
	}

	return rl.row(
		content,
		width = scl(520),
		height = scl(30),
		padding = scl(6),
		bg = th.color.bg,
		radius = th.radius.sm,
		cross_align = .Center,
	)
}
