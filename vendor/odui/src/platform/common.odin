package odui_platform

import odui_base "odui:base"

// OS-neutral text input helpers shared by every platform backend.

// append_char routes a typed codepoint into the inline buffer or the staging
// overflow, exactly like the IME result path (§6: no silent truncation).
append_char :: proc(st: ^Window_State, s: string) {
	if st.pending_input.text_len + len(s) <= len(st.pending_input.text_inline) {
		copy(st.pending_input.text_inline[st.pending_input.text_len:], s)
		st.pending_input.text_len += len(s)
		return
	}
	if len(st.long_text) == 0 {
		append(&st.long_text, ..st.pending_input.text_inline[:st.pending_input.text_len])
	}
	append(&st.long_text, ..transmute([]u8)s)
	st.pending_input.text_len = len(st.long_text)
}

// utf8_encode writes `cp` as UTF-8 and returns the byte count (1..4).
utf8_encode :: proc(cp: rune, dst: []u8) -> int {
	c := u32(cp)
	switch {
	case c < 0x80:
		dst[0] = u8(c)
		return 1
	case c < 0x800:
		dst[0] = u8(0xC0 | (c >> 6))
		dst[1] = u8(0x80 | (c & 0x3F))
		return 2
	case c < 0x10000:
		dst[0] = u8(0xE0 | (c >> 12))
		dst[1] = u8(0x80 | ((c >> 6) & 0x3F))
		dst[2] = u8(0x80 | (c & 0x3F))
		return 3
	case:
		dst[0] = u8(0xF0 | (c >> 18))
		dst[1] = u8(0x80 | ((c >> 12) & 0x3F))
		dst[2] = u8(0x80 | ((c >> 6) & 0x3F))
		dst[3] = u8(0x80 | (c & 0x3F))
		return 4
	}
}
