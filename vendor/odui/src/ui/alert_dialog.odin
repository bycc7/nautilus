package odui_ui

// Scoped confirm/destructive alert on top of the existing dialog primitives.
//
//     if res := ui.alert_dialog(cx, &st.confirm_delete, "Delete note?",
//             "This removes the note on every device and cannot be undone.",
//             {danger = true, confirm_label = "Delete"}); res != .None {
//         ...
//     }
//
// Escape (and the header Close) cancels; Enter confirms. A disabled confirm
// swallows Enter so a modal cannot act before the caller allows it. The dialog
// keeps its own scrim/focus trap through `dialog_begin`, so there is no second
// modal stack to maintain.

import core "odui:core"

Alert_Result :: enum u8 {
	None = 0,
	Confirm,
	Cancel,
}

Alert_Opts :: struct {
	confirm_label:      string, // "" = "OK"
	cancel_label:       string, // "" = "Cancel"
	width_dip:          f32,    // 0 = 380
	danger:             bool,   // destructive confirm: a neutral button with danger text, as mygo draws it
	confirm_disabled:   bool,   // Enter and the confirm button do nothing while set
	dismiss_on_outside: bool,   // default false: a stray press must not confirm a deletion
}

alert_dialog :: proc(
	cx: ^Context,
	open: ^bool,
	title, message: string,
	opts: Alert_Opts = {},
	loc := #caller_location,
) -> (result: Alert_Result) {
	if open == nil || !open^ {
		return .None
	}
	width := opts.width_dip > 0 ? opts.width_dip : 380
	d := core.dialog_begin(cx, title, width, opts.dismiss_on_outside, true, loc)
	if d.popup.id == 0 {
		open^ = false
		return .None
	}

	if message != "" {
		if msg := core.label_wrap(cx, message, .Muted, 0, loc); msg != nil {
			core.a11y_annotate(cx, .Label, message, "")
		}
	}

	the := cx.theme
	row := core.push_box(cx, {
		label       = "alert-buttons",
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.size_children()},
		padding     = {0, the.metrics.space_sm, 0, 0},
		gap         = the.metrics.space_sm,
		justify     = .End,
	}, loc)
	if row != nil {
		cancel_label := opts.cancel_label != "" ? opts.cancel_label : tr(cx, "Cancel")
		confirm_label := opts.confirm_label != "" ? opts.confirm_label : tr(cx, "OK")
		if button(cx, cancel_label, {salt = 1, variant = .Secondary}, loc).clicked {
			result = .Cancel
		}
		// mygo's AlertDialog draws a Destructive button as a plain neutral one
		// (surface fill, border-colored 1 px border) with only the label in the
		// theme's Danger color; the red-bordered .Danger variant read as a red
		// outline around the action the user is about to take.
		confirm: Response
		if opts.danger {
			confirm = button(cx, confirm_label, {
				salt     = 2,
				variant  = .Secondary,
				fg_color = the.colors.danger,
				disabled = opts.confirm_disabled,
			}, loc)
		} else {
			confirm = button(cx, confirm_label, {
				salt     = 2,
				variant  = .Primary,
				disabled = opts.confirm_disabled,
			}, loc)
		}
		if confirm.clicked {
			result = .Confirm
		}
		core.pop_box(cx) // row
	}

	// dialog_begin strips Enter before the body runs; Escape/Close arrive as
	// d.close. A click wins over both.
	if result == .None && d.confirm && !opts.confirm_disabled {
		result = .Confirm
	}
	if result == .None && d.close {
		result = .Cancel
	}
	if result != .None {
		d.popup.open = false // restore the pre-dialog focus through dialog_end
		open^ = false
	}
	core.dialog_end(cx, d)
	return
}
