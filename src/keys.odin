package nautilus

import rl "../vendor/skald"

// Keyboard helpers for the app-level shortcut layer.
//
// While a text field owns keyboard focus, bare-letter and navigation chords
// must not fire global actions: typing "h" flipped the image, Space toggled
// cine, arrows scrubbed it, and Delete erased under the cursor instead of
// editing the field. `handle_key` runs outside the view (no ctx), so the view
// publishes `app_typing` once per frame and the handler consults it.

// app_typing mirrors `rl.is_typing(ctx)` for the current frame.
app_typing: bool

// app_dialog_open mirrors the remote dialog's open flag for `handle_key`,
// which has no ctx. While it is set the modal owns the keyboard.
app_dialog_open: bool

// app_dialog_has_link mirrors "the link field is non-empty" for the same
// reason: Enter only loads once there is something to load.
app_dialog_has_link: bool

// dialog_shortcut maps the keys the remote dialog answers to. Handled here
// rather than inside the dialog node because `handle_key` runs before the
// view builds, so Escape and Enter work even when a pane built earlier
// would otherwise have swallowed them.
dialog_shortcut :: proc(key: rl.Key, has_link: bool) -> (kind: Msg_Kind, ok: bool) {
	#partial switch key {
	case .Escape:
		return .Remote_Close, true
	case .Enter:
		if has_link {
			return .Remote_Load, true
		}
	}
	return .Noop, false
}

// shortcuts_allowed reports whether global single-key shortcuts may fire.
// Ctrl/Alt chords still pass so app commands stay reachable.
shortcuts_allowed :: proc(typing: bool, mods: rl.Modifiers) -> bool {
	if !typing {
		return true
	}
	return .Ctrl in mods || .Alt in mods
}
