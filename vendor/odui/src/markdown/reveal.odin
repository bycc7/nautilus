package odui_markdown

import core "odui:core"

// Caller-owned streaming reveal. markdown_view stays pure: callers pass the
// returned source prefix and keep Reveal_State in app-owned memory.

Reveal_Unit :: enum u8 { By_Word, By_Line, At_Once, By_Character, By_Sentence, By_Paragraph }

Reveal_Options :: struct {
	unit:       Reveal_Unit,
	catch_up_s: f32, // 0 = 0.25 seconds
}

Reveal_State :: struct {
	shown:     int,
	src_len:   int,
	started:   bool,
	last_ns:   i64,
	carry:     f32,
	revealing: bool,
}

Reveal_Result :: struct {
	src:      string,
	shown:    int,
	revealed: bool,
}

reveal_reset :: proc(state: ^Reveal_State) {
	if state != nil {
		state^ = {}
	}
}

@(private)
reveal_is_space :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

@(private)
reveal_snap_word :: proc(src: string, start, target: int) -> int {
	offset := start
	if offset <= 0 {
		return 0
	}
	for offset < target && (src[offset] & 0xC0) == 0x80 {
		offset += 1
	}
	if offset >= target {
		return target
	}
	if reveal_is_space(src[offset]) {
		for offset < target && reveal_is_space(src[offset]) {
			offset += 1
		}
		return offset
	}
	for offset < target && !reveal_is_space(src[offset]) {
		offset += 1
	}
	for offset < target && reveal_is_space(src[offset]) {
		offset += 1
	}
	return offset
}

// reveal_snap_sentence reveals through the next sentence end (". ", "! ",
// "? ") or the end of the line, whichever comes first.
@(private)
reveal_snap_sentence :: proc(src: string, start, target: int) -> int {
	offset := start
	for offset < target {
		ch := src[offset]
		if ch == '\n' {
			return offset + 1
		}
		if ch == '.' || ch == '!' || ch == '?' {
			next := offset + 1
			for next < len(src) && (src[next] == '"' || src[next] == '\'') {
				next += 1
			}
			if next >= len(src) || src[next] == ' ' || src[next] == '\n' {
				for next < target && reveal_is_space(src[next]) {
					next += 1
				}
				return min(next, target)
			}
		}
		offset += 1
	}
	return target
}

// reveal_snap_paragraph reveals through the next blank line.
@(private)
reveal_snap_paragraph :: proc(src: string, start, target: int) -> int {
	offset := start
	for offset < target {
		if src[offset] == '\n' && offset + 1 < len(src) && src[offset + 1] == '\n' {
			next := offset + 2
			for next < target && reveal_is_space(src[next]) {
				next += 1
			}
			return min(next, target)
		}
		offset += 1
	}
	return target
}

@(private)
reveal_snap_line :: proc(src: string, start, target: int) -> int {
	offset := start
	for offset < target {
		if src[offset] == '\n' {
			return offset + 1
		}
		offset += 1
	}
	return target
}

// reveal_step advances at most one pacing step for the current frame. Rebuild
// passes have dt == 0 and therefore cannot double-reveal. ByLine holds an
// incomplete final line and does not request a frame while waiting for source.
reveal_step :: proc(
	state: ^Reveal_State,
	cx: ^core.Context,
	src: string,
	streaming: bool,
	opts: Reveal_Options = {},
) -> Reveal_Result {
	if state == nil || cx == nil {
		return Reveal_Result{src = src, shown = len(src), revealed = true}
	}
	if len(src) < state.src_len || state.shown > len(src) {
		reveal_reset(state)
	}
	if !streaming && !state.revealing {
		state.shown = len(src)
		state.src_len = len(src)
		return Reveal_Result{src = src, shown = len(src), revealed = true}
	}
	if opts.unit == .At_Once {
		state.shown = len(src)
		state.started = true
		state.src_len = len(src)
		state.revealing = false
		return Reveal_Result{src = src, shown = len(src), revealed = true}
	}
	if streaming && !state.started {
		state.started = true
		state.shown = 0
		state.last_ns = 0
		state.carry = 0
		state.revealing = true
	}
	state.src_len = len(src)
	now := cx.win.now_ns
	dt: f32 = 0.016
	if state.last_ns != 0 {
		dt = clamp(f32(now-state.last_ns) / 1_000_000_000, 0, 0.05)
	}
	state.last_ns = now

	target := len(src)
	if streaming && opts.unit == .By_Line {
		target = 0
		for i in 0 ..< len(src) {
			if src[i] == '\n' {
				target = i + 1
			}
		}
	}
	if target <= state.shown {
		if !streaming {
			target = len(src)
		} else {
			state.revealing = state.shown < len(src)
			return Reveal_Result{src = src[:state.shown], shown = state.shown, revealed = state.shown >= len(src)}
		}
	}

	backlog := target - state.shown
	catch_up := opts.catch_up_s
	if catch_up <= 0 {
		catch_up = 0.25
	}
	rate := max(f32(backlog) / catch_up, 240)
	state.carry += rate * dt
	advance := int(state.carry)
	if advance > 0 {
		state.carry -= f32(advance)
		state.shown = clamp(state.shown + advance, 0, target)
		switch opts.unit {
		case .By_Word:
			state.shown = reveal_snap_word(src, state.shown, target)
		case .By_Line:
			state.shown = reveal_snap_line(src, state.shown, target)
		case .By_Character:
			// One character at a time: never split a UTF-8 sequence.
			for state.shown < target && (src[state.shown] & 0xC0) == 0x80 {
				state.shown += 1
			}
		case .By_Sentence:
			state.shown = reveal_snap_sentence(src, state.shown, target)
		case .By_Paragraph:
			state.shown = reveal_snap_paragraph(src, state.shown, target)
		case .At_Once:
			state.shown = target
		}
	}
	if state.shown < target {
		core.request_frame_in(cx, core.ANIM_FRAME_S)
	}
	state.revealing = state.shown < len(src)
	return Reveal_Result{src = src[:state.shown], shown = state.shown, revealed = state.shown >= len(src)}
}
