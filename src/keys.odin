package nautilus

import "core:mem"
import "core:strings"
import "core:os"
import "core:fmt"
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

// Link_Edit is the whole state of the remote dialog's single-line field.
// The caret index lives here, in app state, instead of inside Skald's
// text-input widget: that widget's `cursor_pos` was reset to 0 on every
// frame, so arrows snapped back to the front and Backspace had nothing to
// remove.
Link_Edit :: struct {
	text:    string,
	caret:   int,
	focused: bool,
}

// link_key_edit applies this frame's typing and editing keys to `e`.
// Pure: same inputs, same outputs, no ctx — the regression test drives it
// directly with synthetic Input snapshots.
link_key_edit :: proc(e: ^Link_Edit, in_: rl.Input, alloc: mem.Allocator) {
	if e.caret < 0 { e.caret = 0 }
	if e.caret > len(e.text) { e.caret = len(e.text) }

	ctrl := .Ctrl in in_.modifiers
	alt := .Alt in in_.modifiers

	if ctrl && .V in in_.keys_pressed {
		paste := rl.clipboard_get()
		if len(paste) > 0 {
			e.text = strings.concatenate({e.text[:e.caret], paste, e.text[e.caret:]}, alloc)
			e.caret += len(paste)
		}
		return
	}

	if !ctrl && !alt && len(in_.text) > 0 {
		e.text = strings.concatenate({e.text[:e.caret], in_.text, e.text[e.caret:]}, alloc)
		e.caret += len(in_.text)
	}

	if .Backspace in in_.keys_pressed && e.caret > 0 {
		lo := rune_prev(e.text, e.caret)
		e.text = strings.concatenate({e.text[:lo], e.text[e.caret:]}, alloc)
		e.caret = lo
	}
	if .Delete in in_.keys_pressed && e.caret < len(e.text) {
		hi := rune_next(e.text, e.caret)
		e.text = strings.concatenate({e.text[:e.caret], e.text[hi:]}, alloc)
	}
	if .Left in in_.keys_pressed && e.caret > 0 {
		e.caret = rune_prev(e.text, e.caret)
	}
	if .Right in in_.keys_pressed && e.caret < len(e.text) {
		e.caret = rune_next(e.text, e.caret)
	}
	if .Home in in_.keys_pressed { e.caret = 0 }
	if .End in in_.keys_pressed  { e.caret = len(e.text) }
}

// rune_prev/next walk UTF-8 continuation bytes, so one keypress moves the
// caret one character even mid-CJK text.
rune_prev :: proc(s: string, i: int) -> int {
	j := i - 1
	for j > 0 && (s[j] & 0xC0) == 0x80 { j -= 1 }
	return clamp(j, 0, len(s))
}

rune_next :: proc(s: string, i: int) -> int {
	if i >= len(s) { return len(s) }
	j := i + 1
	for j < len(s) && (s[j] & 0xC0) == 0x80 { j += 1 }
	return j
}
