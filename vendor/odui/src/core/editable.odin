package odui_core

VK_F2 :: u16(0x71)

// §18 (M13.10): editable text — the rename-in-place control a list or a table
// needs: a label that turns into a text field on a double click (or on Enter
// while it is focused), commits on Enter or on a click elsewhere, and reverts on
// Escape.
//
// The caller owns the buffer, the editing flag AND the text to revert to: the
// widget never keeps a copy of a string across frames (a frame-lifetime string
// would dangle), so the caller passes `opts.original` — the label it showed
// before editing started. Everything else is the ordinary text-field contract.

// Editable_Options configures editable_text.
Editable_Options :: struct {
	width_dip:   f32, // 0 = 160
	placeholder: string,
	original:    string, // the text to restore on Escape (the pre-edit label)
	disabled:    bool,
	tip:         string,
	salt:        uintptr,
}

// Editable_Result reports one frame of editable_text.
Editable_Result :: struct {
	id:        Box_ID, // the label box or the field, whichever was built
	editing:   bool, // the state after this frame
	started:   bool, // editing began this frame
	committed: bool, // Enter (or a click outside) ended editing with the new text
	cancelled: bool, // Escape restored `opts.original`
	changed:   bool, // the field's text changed this frame
}

// editable_text draws a label that becomes a field. `editing` is the caller's
// flag; `buf`/`buf_len` hold the text in both states, so a commit needs no copy.
editable_text :: proc(
	cx: ^Context,
	buf: []u8,
	buf_len: ^int,
	editing: ^bool,
	opts: Editable_Options = {},
	loc := #caller_location,
) -> (res: Editable_Result) {
	the := cx.theme
	res.editing = editing != nil ? editing^ : false
	if buf_len == nil || editing == nil {
		return
	}
	width := opts.width_dip > 0 ? opts.width_dip : 160
	n := clamp(buf_len^, 0, len(buf))

	if !editing^ {
		text := len(buf[:n]) > 0 ? string(buf[:n]) : opts.placeholder
		role := len(buf[:n]) > 0 ? Text_Role.Body : Text_Role.Muted
		label_box := leaf(cx, {
			label     = "editable-label",
			salt      = opts.salt,
			flags     = {.Clickable, .Focusable, .Draw_Text, .Clip},
			size_spec = {size_fixed(width), size_fixed(22)},
			style     = {
				text_color    = opts.disabled ? color_mix(the.colors.fg, the.colors.surface, 0.45) : the.colors.fg,
				font_size_dip = role == .Muted ? the.metrics.font_body : the.metrics.font_body,
			},
			text = text,
		}, loc)
		if label_box == nil {
			return
		}
		a11y_annotate(cx, .Text_Field, text, "editable")
		// §21: a screen reader's write starts editing with that text. The label
		// is a .Text_Field only while the caller can act on its content, and
		// this claim is what acts on it — an unclaimed write would be dropped.
		if !opts.disabled {
			if new_text, claimed := a11y_take_value(cx, label_box.id); claimed {
				c := copy(buf, new_text)
				buf_len^ = c
				editing^ = true
				res.started = true
				res.editing = true
				res.changed = true
				cx.win.focus_id = 0 // the field takes the focus next frame
				mark_state_dirty(cx)
			}
		}
		if opts.tip != "" {
			box_tooltip(cx, label_box.id, opts.tip, opts.disabled, loc)
		}
		res.id = label_box.id
		// A double click starts editing; Enter or F2 on the focused label also
		// start it, so the control is reachable from the keyboard.
		start := false
		if !opts.disabled {
			if was_clicked(cx, label_box.id) >= 2 {
				start = true
			}
			if cx.win.focus_id == label_box.id {
				if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_F2) {
					start = true
				}
			}
		}
		if start {
			editing^ = true
			res.started = true
			res.editing = true
			cx.win.focus_id = 0 // the field takes the focus next frame
			mark_state_dirty(cx)
		}
		pop_box(cx)
		return
	}

	// ---- editing: the field owns the text and the keys
	field := text_input(cx, string(buf[:n]), "editable-field", opts.salt + 1, width, opts.placeholder, opts.disabled, opts.tip)
	res.id = field.id
	res.changed = field.changed
	if field.changed {
		c := copy(buf, field.buffer)
		buf_len^ = c
		n = c
	}
	// The field grabs the focus on its first frame; `custom_f32[1]` records that
	// so a later blur is distinguishable from the frame editing began in.
	st := cache_get(&cx.win.box_cache, field.id, cx.win.frame_index)
	first := st != nil && st.custom_f32[1] == 0
	if first && cx.build_pass == 1 {
		cx.win.focus_id = field.id
		if st != nil {
			st.custom_f32[1] = 1
		}
	}
	if cx.win.focus_id == field.id {
		if palette_take_key(cx, VK_RETURN) {
			editing^ = false
			res.editing = false
			res.committed = true
			mark_state_dirty(cx)
		} else if palette_take_key(cx, VK_ESCAPE) {
			// Escape restores the caller's pre-edit text and leaves the mode.
			c := copy(buf, opts.original)
			buf_len^ = c
			editing^ = false
			res.editing = false
			res.cancelled = true
			mark_state_dirty(cx)
		}
	} else if !first && cx.build_pass == 1 {
		// The field lost the focus (a press elsewhere, Tab): commit, the way a
		// rename field behaves.
		editing^ = false
		res.editing = false
		res.committed = true
		mark_state_dirty(cx)
	}
	return
}
