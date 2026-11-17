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
