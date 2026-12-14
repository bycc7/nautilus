package mac

import odui_base "odui:base"
import odui_platform "odui:platform"

// §6/D5: platform-neutral IME state transitions for the NSTextInputClient
// callbacks. AppKit owns the timing (setMarkedText/insertText/unmarkText);
// these helpers own the data contract, so they can be tested without a
// window or an input method.

// ime_apply_marked replaces the composition buffer. The inline buffer is the
// same 128-byte fixed cap as IMM32 (§2.3): a longer pre-edit is truncated
// loudly at the cap, never silently written past it.
ime_apply_marked :: proc(st: ^odui_platform.Window_State, utf8: string, utf16_len: int) {
	if st == nil {
		return
	}
	n := min(len(utf8), len(st.ime_marked))
	copy(st.ime_marked[:], utf8[:n])
	st.ime_marked_len = n
	// The pump clears pending_input every frame; publish this composition for
	// the current frame and keep the bytes for the next ime_sync_pending.
	copy(st.pending_input.ime_inline[:], st.ime_marked[:n])
	st.pending_input.ime_len = n
	st.ime_marked_utf16 = max(utf16_len, 0)
	st.ime_active = n > 0
}

// ime_apply_unmark ends the composition without committing anything.
ime_apply_unmark :: proc(st: ^odui_platform.Window_State) {
	if st == nil {
		return
	}
	st.pending_input.ime_len = 0
	st.ime_marked_len = 0
	st.ime_marked_utf16 = 0
	st.ime_active = false
}

// ime_apply_commit routes the result string through the same append_char path
// as WM_IME_RESULT (§6): inline buffer first, then the growable staging
// overflow. The composition ends with the commit.
ime_apply_commit :: proc(st: ^odui_platform.Window_State, utf8: string) {
	if st == nil {
		return
	}
	if len(utf8) > 0 {
		odui_platform.append_char(st, utf8)
	}
	ime_apply_unmark(st)
}

// ime_caret_point converts a caret in top-left physical pixels (the core's
// layout space) to AppKit's bottom-left points. `client_h_px` is the content
// height in physical pixels and `scale` the backing scale factor.
ime_caret_point :: proc(caret_px: [2]i32, client_h_px: i32, scale: f32) -> [2]f64 {
	s := f64(scale)
	if s <= 0 {
		s = 1
	}
	return {f64(caret_px[0]) / s, f64(client_h_px - caret_px[1]) / s}
}

// ime_sync_pending re-publishes the persistent composition after the demo
// clears pending_input at the end of a frame (or after an event that did not
// touch the composition). Without it the inline pre-edit disappears and
// hasMarkedText contradicts markedRange.
ime_sync_pending :: proc(st: ^odui_platform.Window_State) {
	if st == nil {
		return
	}
	n := st.ime_marked_len
	if n > 0 {
		copy(st.pending_input.ime_inline[:], st.ime_marked[:n])
	}
	st.pending_input.ime_len = n
}

// ime_chord_passthrough decides whether a key chord still belongs to the app
// while an input method owns the keyboard. Editing keys (Backspace, arrows,
// Return, text keys) must not reach core a second time; F12 and Escape are app
// shortcuts and stay live.
ime_chord_passthrough :: proc(st: ^odui_platform.Window_State, chord: odui_base.Key_Chord) -> bool {
	if st == nil || !st.ime_active {
		return true
	}
	return chord.vk_code == 0x7B || chord.vk_code == 0x1B
}
