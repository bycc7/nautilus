package odui_core

// §5 (M8): modal dialogs.
//
//     d := dialog_begin(cx, "Preferences", 420)
//     // …body…
//     picked, ok := dialog_buttons(cx, d, {"Cancel", "Save"}, 1, 0)
//     dialog_end(cx, d)
//
// dialog_begin leaves the body container open; dialog_end closes it and the
// popup. Escape and the header's Close both report close=true; Enter reports
// confirm=true before any body widget consumes it.

DIALOG_BUTTON_H :: f32(30)

Dialog_Frame :: struct {
	popup:   Popup_Frame,
	close:   bool,
	confirm: bool,
}

dialog_begin :: proc(
	cx: ^Context,
	title: string,
	width_dip: f32 = 440,
	dismiss_on_outside: bool = false,
	dismiss_on_escape: bool = true,
	loc := #caller_location,
) -> Dialog_Frame {
	the := cx.theme
	win_w_dip := f32(cx.win.physical_size[0]) / max(cx.dpi_scale, 0.01)
	win_h_dip := f32(cx.win.physical_size[1]) / max(cx.dpi_scale, 0.01)
	f := popup_begin(
		cx,
		anchor = {0, 0, win_w_dip * cx.dpi_scale, win_h_dip * cx.dpi_scale},
		placement = .Window_Centered,
		offset = {0, 0},
		z = .Modal,
		scrim = .Dim,
		dismiss_on_outside = dismiss_on_outside,
		close_on_escape = dismiss_on_escape,
		loc = loc,
	)
	d := Dialog_Frame{popup = f, close = !f.open}
	if f.id == 0 {
		return d
	}
	a11y_annotate(cx, .Dialog, title, "")

	// Enter belongs to the dialog, not to a focused field: record it here, at
	// the start of the frame, and strip the chord.
	confirm := false
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != VK_RETURN || chord.mods != {} {
			continue
		}
		confirm = true
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		break
	}
	d.confirm = confirm

	content := push_box(cx, {
		label       = "dialog",
		layout_axis = .Vertical,
		size_spec   = {size_fixed(width_dip), size_children()},
		padding     = {the.metrics.space_md, the.metrics.space_md, the.metrics.space_md, the.metrics.space_md},
		gap         = the.metrics.space_sm,
	}, loc)

	// Header: title + a Close symbol that means cancel.
	header := push_box(cx, {
		label       = "dialog-header",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_children()},
		align       = .Center,
		gap         = the.metrics.space_sm,
	}, loc)
	_ = header
	leaf(cx, {
		flags     = {.Draw_Text},
		size_spec = {size_grow(1), size_text()},
		style     = {text_color = the.colors.fg, font_size_dip = the.metrics.font_title},
		text      = title,
	}, loc)
	close := leaf(cx, {
		label     = "dialog-close",
		icon      = .Close,
		flags     = {.Clickable, .Draw_Bg},
		size_spec = {size_fixed(22), size_fixed(22)},
		padding   = {3, 3, 3, 3},
		style     = {bg_color = {0, 0, 0, 0}, text_color = the.colors.fg_muted},
	}, loc)
	if close != nil {
		a11y_annotate_id(cx, close.id, .Button, tr(cx, "Close"), "")
	}
	if close != nil && close.state != nil {
		// Hover feedback without a widget: read the cached hot state.
		hover := clamp(close.state.hot_t, 0, 1)
		if hover > 0.001 {
			close.style.bg_color = color_mix(the.colors.elevated, the.colors.fg, 0.10 * hover)
		}
	}
	pop_box(cx) // header
	if close != nil && was_clicked(cx, close.id) > 0 {
		d.close = true
	}
	_ = content
	return d
}

// dialog_buttons renders a right-aligned button row. Priority: a clicked button,
// then Enter → default_index, then Escape/Close → cancel_index.
dialog_buttons :: proc(
	cx: ^Context,
	d: Dialog_Frame,
	labels: []string,
	default_index: int = 0,
	cancel_index: int = -1,
	loc := #caller_location,
) -> (picked: int, ok: bool) {
	the := cx.theme
	row := push_box(cx, {
		label       = "dialog-buttons",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_children()},
		padding     = {0, the.metrics.space_sm, 0, 0},
		gap         = the.metrics.space_sm,
		justify     = .End,
	}, loc)
	_ = row
	clicked := -1
	for label, i in labels {
		if button(cx, label, uintptr(i), 0, .Secondary, false, "", nil, loc) {
			clicked = i
		}
	}
	pop_box(cx)

	switch {
	case clicked >= 0:
		return clicked, true
	case d.confirm && default_index >= 0 && default_index < len(labels):
		return default_index, true
	case d.close && cancel_index >= 0 && cancel_index < len(labels):
		return cancel_index, true
	}
	return -1, false
}

dialog_end :: proc(cx: ^Context, d: Dialog_Frame) {
	if d.popup.id == 0 {
		return
	}
	pop_box(cx) // content container from dialog_begin
	popup_end(cx, d.popup)
}
