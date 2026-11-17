package nautilus

import "core:testing"
import rl "../vendor/skald"

@(test)
shortcuts_are_blocked_while_typing :: proc(t: ^testing.T) {
	// Nothing focused: the viewer keeps its single-key shortcuts.
	testing.expect(t, shortcuts_allowed(false, {}))

	// A focused field owns bare keys — letters, Space, arrows, Delete.
	testing.expect(t, !shortcuts_allowed(true, {}))
	testing.expect(t, !shortcuts_allowed(true, {.Shift}))

	// Chords stay reachable so app commands still work from the field.
	testing.expect(t, shortcuts_allowed(true, {.Ctrl}))
	testing.expect(t, shortcuts_allowed(true, {.Alt}))
}

@(test)
dialog_answers_escape_and_enter :: proc(t: ^testing.T) {
	kind, ok := dialog_shortcut(.Escape, false)
	testing.expect(t, ok)
	testing.expect_value(t, kind, Msg_Kind.Remote_Close)

	// Enter loads only when there is a link to load.
	_, ok = dialog_shortcut(.Enter, false)
	testing.expect(t, !ok)

	kind, ok = dialog_shortcut(.Enter, true)
	testing.expect(t, ok)
	testing.expect_value(t, kind, Msg_Kind.Remote_Load)

	// Every other key belongs to the field, not the viewer.
	for k in ([]rl.Key{.H, .Space, .Delete, .Left, .Right, .Tab}) {
		_, ok = dialog_shortcut(k, true)
		testing.expect(t, !ok)
	}
}

@(test)
dialog_key_bindings_toggle_load_and_dismiss :: proc(t: ^testing.T) {
	// `handle_key` is the app-level layer that runs before every view; it has
	// to route the dialog's chords even though the field is app-owned.
	app_dialog_open = true
	app_dialog_has_link = true
	defer {
		app_dialog_open = false
		app_dialog_has_link = false
	}

	// Ctrl+T toggles the modal shut (spec §4).
	testing.expect_value(t,
		handle_key(rl.Key_Event{key = .T, mods = {.Ctrl}, pressed = true}).kind,
		Msg_Kind.Remote_Close)
	// Enter is Load; Esc is Close.
	testing.expect_value(t,
		handle_key(rl.Key_Event{key = .Enter, pressed = true}).kind,
		Msg_Kind.Remote_Load)
	testing.expect_value(t,
		handle_key(rl.Key_Event{key = .Escape, pressed = true}).kind,
		Msg_Kind.Remote_Close)
	// Viewer shortcuts must stay dead while the modal owns the keyboard.
	for k in ([]rl.Key{.H, .Space, .Delete, .Left, .Right, .R}) {
		testing.expect_value(t,
			handle_key(rl.Key_Event{key = k, pressed = true}).kind,
			Msg_Kind.Noop)
	}
}
