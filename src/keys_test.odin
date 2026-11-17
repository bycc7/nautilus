package nautilus

import "core:mem"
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
link_field_edits_where_the_caret_is :: proc(t: ^testing.T) {
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 4096))
	alloc := mem.arena_allocator(&arena)

	// Typing appends at the caret and leaves it at the end. The widget this
	// replaced reset the caret to 0 every frame, so the next character landed
	// in front of the previous one.
	e := Link_Edit{text = "", caret = 0, focused = true}
	link_key_edit(&e, rl.Input{text = "abc"}, alloc)
	testing.expect_value(t, e.text, "abc")
	testing.expect_value(t, e.caret, 3)

	// Left, then Backspace: deletes the character before the caret. This is
	// the exact report — arrows moved but snapped back, Backspace did nothing.
	link_key_edit(&e, rl.Input{keys_pressed = {.Left}}, alloc)
	testing.expect_value(t, e.caret, 2)
	link_key_edit(&e, rl.Input{keys_pressed = {.Backspace}}, alloc)
	testing.expect_value(t, e.text, "ac")
	// The caret stays where the deleted character was: between 'a' and 'c'.
	testing.expect_value(t, e.caret, 1)

	// Backspace at the start is a no-op rather than an error.
	link_key_edit(&e, rl.Input{keys_pressed = {.Home}}, alloc)
	link_key_edit(&e, rl.Input{keys_pressed = {.Backspace}}, alloc)
	testing.expect_value(t, e.text, "ac")
	testing.expect_value(t, e.caret, 0)

	// Delete removes forward.
	link_key_edit(&e, rl.Input{keys_pressed = {.Delete}}, alloc)
	testing.expect_value(t, e.text, "c")

	mem.arena_free_all(&arena)
}

@(test)
link_field_moves_by_rune_not_byte :: proc(t: ^testing.T) {
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 4096))
	alloc := mem.arena_allocator(&arena)

	e := Link_Edit{text = "中文", caret = len("中文"), focused = true}
	link_key_edit(&e, rl.Input{keys_pressed = {.Left}}, alloc)
	testing.expect_value(t, e.caret, len("中"))
	link_key_edit(&e, rl.Input{keys_pressed = {.Backspace}}, alloc)
	testing.expect_value(t, e.text, "文")
	testing.expect_value(t, e.caret, 0)

	// A held Ctrl must not insert the letter as text (Ctrl+V is paste).
	e2 := Link_Edit{focused = true}
	link_key_edit(&e2, rl.Input{text = "v", modifiers = {.Ctrl}}, alloc)
	testing.expect_value(t, e2.text, "")

	mem.arena_free_all(&arena)
}
