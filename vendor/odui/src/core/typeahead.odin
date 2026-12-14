package odui_core

// Type-ahead selection: typing letters while a list-like widget holds the
// focus accumulates a short prefix; the caller selects the first row whose
// label starts with it. The prefix expires after TYPEAHEAD_TIMEOUT_NS of
// quiet so the next burst starts fresh, as mygo's list type-ahead does.

// TYPEAHEAD_TIMEOUT_NS is the quiet period after which the prefix resets.
TYPEAHEAD_TIMEOUT_NS :: i64(1_000_000_000)

Typeahead_State :: struct {
	prefix:   [16]u8,
	len:      int,
	start_ns: i64,
}

typeahead_expire :: proc(cx: ^Context, st: ^Typeahead_State) {
	if cx == nil || st == nil {
		return
	}
	if st.len > 0 && cx.win.now_ns - st.start_ns > TYPEAHEAD_TIMEOUT_NS {
		st.len = 0
	}
}

// typeahead_feed offers one typed rune. ASCII letters and digits append to
// the prefix (after expiry); anything else is ignored. The return says
// whether the rune was accepted and gives the live prefix.
typeahead_feed :: proc(cx: ^Context, st: ^Typeahead_State, ch: rune) -> (typed: bool, prefix: string) {
	if cx == nil || st == nil {
		return false, ""
	}
	typeahead_expire(cx, st)
	accept := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')
	if !accept {
		return false, string(st.prefix[:st.len])
	}
	if st.len < len(st.prefix) {
		st.prefix[st.len] = u8(ch)
		st.len += 1
	}
	st.start_ns = cx.win.now_ns
	return true, string(st.prefix[:st.len])
}

// typeahead_prefix returns the live prefix, expiring it first.
typeahead_prefix :: proc(cx: ^Context, st: ^Typeahead_State) -> string {
	if st == nil {
		return ""
	}
	typeahead_expire(cx, st)
	return string(st.prefix[:st.len])
}

typeahead_reset :: proc(st: ^Typeahead_State) {
	if st != nil {
		st.len = 0
	}
}

@(private)
typeahead_ascii_lower :: proc(c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c + ('a' - 'A')
	}
	return c
}

// typeahead_matches reports whether `label` starts with `prefix`, ignoring
// ASCII case.
typeahead_matches :: proc(label, prefix: string) -> bool {
	if len(prefix) == 0 || len(label) < len(prefix) {
		return false
	}
	for i in 0 ..< len(prefix) {
		if typeahead_ascii_lower(label[i]) != typeahead_ascii_lower(prefix[i]) {
			return false
		}
	}
	return true
}
