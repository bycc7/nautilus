package odui_core


// Field and Fieldset compose a label, caller-built control, description/error,
// and an optional disabled group. The control remains caller-owned.

Field_Options :: struct {
	description: string,
	err:         string,
	disabled:    bool,
	salt:        uintptr,
}

Fieldset_Options :: struct {
	disabled: bool,
	salt:     uintptr,
}

@(private)
field_first_control :: proc(root: ^Box) -> ^Box {
	fallback: ^Box
	b := root
	for b != nil {
		if .Disabled not_in b.flags {
			if .Focusable in b.flags {
				return b
			}
			if fallback == nil && .Clickable in b.flags {
				fallback = b
			}
		}
		if b.first != nil {
			b = b.first
			continue
		}
		for b != nil && b != root && b.next == nil {
			b = b.parent
		}
		if b == nil || b == root {
			break
		}
		b = b.next
	}
	return fallback
}

// field_begin pushes the field, label, and control container. Build the control
// inside the block, then close it with field_end (or use the scoped ui.field).
field_begin :: proc(cx: ^Context, label_text: string, opts: Field_Options = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	field := push_box(cx, {
		label       = "field",
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = 4,
		salt        = opts.salt,
	}, loc)
	if field == nil {
		return nil
	}
	label_flags := Box_Flags{.Draw_Text}
	if !opts.disabled {
		label_flags += {.Clickable}
	}
	if is_rtl(cx) {
		label_flags += {.RTL_Mirrored}
	}
	lbl := push_box(cx, {
		label      = "field-label",
		text       = label_text,
		flags      = label_flags,
		size_spec  = {size_text(), size_text()},
		text_align = rtl_align(cx, .Start),
		style      = {text_color = the.colors.fg, font_size_dip = the.metrics.font_body},
	}, loc)
	if lbl != nil && label_text != "" {
		a11y_annotate(cx, .Label, label_text, "")
	}
	if lbl != nil {
		pop_box(cx) // label
	}
	control := push_box(cx, {
		label       = "field-control",
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = 0,
	}, loc)
	if control == nil {
		pop_box(cx)
		return nil
	}
	if opts.disabled {
		cx.disabled_depth += 1
	}
	return field
}

// field_end closes the control container and field. A label click focuses the
// first focusable control; clickable controls also receive one queued invoke.
field_end :: proc(cx: ^Context, opts: Field_Options = {}, loc := #caller_location) {
	if cx == nil || cx.parent_depth <= 0 {
		return
	}
	control := cx.parent_stack[cx.parent_depth]
	field := control.parent
	if field == nil {
		return
	}
	label_box := control.prev
	ctrl := field_first_control(control.first)
	label_clicked := label_box != nil && !opts.disabled && was_clicked(cx, label_box.id) > 0
	if label_clicked && ctrl != nil {
		cx.win.focus_id = ctrl.id
		if .Clickable in ctrl.flags {
			a11y_request_invoke(cx, ctrl.id)
		}
		cx.input.consumed = true
	}
	if ctrl != nil {
		if ctrl.text == "" && !a11y_has_name(cx, ctrl.id) {
			a11y_name_box(cx, ctrl, label_box != nil ? label_box.text : "")
		} else {
			a11y_annotate_id(cx, field.id, .Other, label_box != nil ? label_box.text : "", "")
		}
		if opts.err != "" && .Draw_Border in ctrl.flags {
			ctrl.style.border_color = cx.theme.colors.danger
			if ctrl.style.border_width <= 0 {
				ctrl.style.border_width = max(f32(1), cx.dpi_scale)
			}
		}
	}
	if opts.disabled && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}
	pop_box(cx) // control
	the := cx.theme
	if opts.err != "" {
		if n := label(cx, opts.err, .Muted, loc); n != nil {
			n.style.text_color = the.colors.danger
		}
	} else if opts.description != "" {
		_ = label(cx, opts.description, .Caption, loc)
	}
	pop_box(cx) // field
}

// fieldset_begin pushes a named group and legend. Fields built inside inherit
// its disabled scope. Close with fieldset_end or use the scoped ui.fieldset.
fieldset_begin :: proc(cx: ^Context, legend: string, opts: Fieldset_Options = {}, loc := #caller_location) -> ^Box {
	the := cx.theme
	group := push_box(cx, {
		label       = "fieldset",
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = 6,
		salt        = opts.salt,
	}, loc)
	if group == nil {
		return nil
	}
	if legend != "" {
		if lbl := label(cx, legend, .Body, loc); lbl != nil {
			lbl.style.font_weight = 600
		}
		a11y_annotate_id(cx, group.id, .Other, legend, "")
	}
	if opts.disabled {
		cx.disabled_depth += 1
	}
	return group
}

fieldset_end :: proc(cx: ^Context, opts: Fieldset_Options = {}, loc := #caller_location) {
	if cx == nil || cx.parent_depth <= 0 {
		return
	}
	if opts.disabled && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}
	pop_box(cx)
}
