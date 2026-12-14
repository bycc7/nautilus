package odui_core

// Inline cell editing: one editor at a time replaces a cell's text. The
// caller owns the cell values; the editing state (which cell, the draft
// text, whether the field has held focus yet) lives here. Enter (the field's
// submitted response) or losing focus commits; Escape cancels.

Inline_Edit_State :: struct {
	active: bool,
	cell:   int, // editing cell id, meaningful only while active
	live:   bool, // the editor field has held the focus at least once
	buf:    [64]u8,
	len:    int,
}

Inline_Edit_Step :: enum u8 {
	None,
	Committed, // focus was lost after the field held it; cell/text carry the draft
	Cancelled, // Escape
}

inline_edit_editing :: proc(st: ^Inline_Edit_State) -> bool {
	return st != nil && st.active
}

inline_edit_active :: proc(st: ^Inline_Edit_State, cell: int) -> bool {
	return st != nil && st.active && st.cell == cell
}

inline_edit_begin :: proc(st: ^Inline_Edit_State, cell: int, initial: string) {
	if st == nil {
		return
	}
	n := min(len(initial), len(st.buf))
	copy(st.buf[:n], initial[:n])
	st.len = n
	st.cell = cell
	st.active = true
	st.live = false
}

inline_edit_cancel :: proc(st: ^Inline_Edit_State) {
	if st == nil {
		return
	}
	st.active = false
	st.live = false
	st.len = 0
}

// inline_edit_commit ends the edit, returning the cell and its draft text.
inline_edit_commit :: proc(st: ^Inline_Edit_State) -> (cell: int, text: string, ok: bool) {
	if st == nil || !st.active {
		return -1, "", false
	}
	cell = st.cell
	text = string(st.buf[:clamp(st.len, 0, len(st.buf))])
	inline_edit_cancel(st)
	return cell, text, true
}

// inline_edit_step applies the focus lifecycle for this frame: it marks the
// edit live once the field holds the focus, commits when the focus is lost
// after that, and cancels on an unmodified Escape while the field is
// focused. Enter is the caller's, via the field's submitted response plus
// inline_edit_commit.
inline_edit_step :: proc(cx: ^Context, st: ^Inline_Edit_State, field_id: Box_ID) -> (outcome: Inline_Edit_Step, cell: int, text: string) {
	if cx == nil || st == nil || !st.active {
		return .None, -1, ""
	}
	focused := field_id != 0 && cx.win.focus_id == field_id
	if focused {
		st.live = true
	} else if st.live {
		cell, text, _ = inline_edit_commit(st)
		return .Committed, cell, text
	}
	if focused && !cx.input.consumed && palette_take_key(cx, VK_ESCAPE) {
		inline_edit_cancel(st)
		return .Cancelled, -1, ""
	}
	return .None, -1, ""
}
