package odui_ui

// Horizontal label-beside-control form layout (matching macOS / mygo ui.Form):
// right-aligned label column beside a growing control+description/error column,
// with single-line optical alignment (`.Text_Optical_Center`), label-click focus
// activation, invalid border tinting, and RTL mirroring.

import "base:runtime"
import core "odui:core"
import odui_base "odui:base"

FORM_DEFAULT_LABEL_WIDTH_DIP :: f32(72)

// Form_Label_Align controls how a form row's label lines up vertically with
// its control.
Form_Label_Align :: enum u8 {
	// Optically centered in a `control_h` (32 DIP) band so the label stays
	// aligned with single-line controls (text_input, date_input, select) even
	// when description or error text sits underneath.
	Control = 0,
	// Top-aligned with the first text line of a multiline control (text_area:
	// 1 DIP border + 6 DIP top padding = 7 DIP inset).
	First_Line,
	// Optically centered with a compact single-line control (checkbox, radio,
	// toggle).
	Compact,
	// Flush top with no inset.
	Top,
}

Form_Opts :: struct {
	salt:            uintptr,
	label_width_dip: f32,        // 0 = FORM_DEFAULT_LABEL_WIDTH_DIP (72)
	gap:             Maybe(f32), // nil = theme.metrics.space_md (12)
	col_gap:         Maybe(f32), // nil = theme.metrics.space_md (12)
	disabled:        bool,
}

Form_Scope :: struct {
	label_width_dip: f32,
	col_gap:         f32,
	row_gap:         f32,
	disabled:        bool,
}

Form_Row_Opts :: struct {
	form:            ^Form_Scope, // optional enclosing ui.form scope
	salt:            uintptr,
	label_width_dip: f32,        // 0 = inherit form or FORM_DEFAULT_LABEL_WIDTH_DIP
	col_gap:         Maybe(f32), // nil = inherit form or theme.metrics.space_md (12)
	label_align:     Form_Label_Align,
	description:     string,     // muted helper text rendered below the control
	err:             string,     // danger text below control + danger border on control
	disabled:        bool,
}

Form_Section_Opts :: struct {
	form:     ^Form_Scope, // optional enclosing ui.form scope
	salt:     uintptr,
	gap:      Maybe(f32), // nil = inherit form or theme.metrics.space_md (12)
	disabled: bool,
}

@(private="file")
form_first_control :: proc(root: ^Box) -> ^Box {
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

// form opens a vertical column of horizontally aligned form rows (`form_row`)
// and titled groups (`form_section`). Pass `&scope` to child rows/sections so
// they share one label column width, gap, and disabled state.
@(require_results, deferred_in_out=end_form)
form :: proc(cx: ^Context, opts: Form_Opts = {}, loc := #caller_location) -> (scope: Form_Scope, ok: bool) {
	the := cx.theme
	row_gap := opts.gap.? or_else the.metrics.space_md
	col_gap := opts.col_gap.? or_else the.metrics.space_md
	label_w := opts.label_width_dip > 0 ? opts.label_width_dip : FORM_DEFAULT_LABEL_WIDTH_DIP

	b := core.push_box(cx, {
		label       = "form",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		gap         = row_gap,
	}, loc)
	if b == nil {
		return {}, false
	}
	if opts.disabled {
		cx.disabled_depth += 1
	}
	scope = Form_Scope{
		label_width_dip = label_w,
		col_gap         = col_gap,
		row_gap         = row_gap,
		disabled        = opts.disabled,
	}
	return scope, true
}

end_form :: proc(cx: ^Context, opts: Form_Opts, loc: runtime.Source_Code_Location, scope: Form_Scope, opened: bool) {
	_ = loc
	_ = scope
	if !opened {
		return
	}
	if opts.disabled && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}
	core.pop_box(cx)
}

// form_section opens a titled subgroup inside a form (matching mygo's
// ui.Fieldset): a semi-bold section heading with top breathing room when it
// follows earlier rows, and a vertical column of form rows underneath.
@(require_results, deferred_in_out=end_form_section)
form_section :: proc(cx: ^Context, legend: string, opts: Form_Section_Opts = {}, loc := #caller_location) -> bool {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	gap := opts.gap.? or_else (opts.form != nil && opts.form.row_gap > 0 ? opts.form.row_gap : the.metrics.space_md)

	above := false
	if cx.parent_depth >= 0 && cx.parent_depth < core.MAX_STACK {
		if p := cx.parent_stack[cx.parent_depth]; p != nil && p.child_count > 0 {
			above = true
		}
	}

	group := core.push_box(cx, {
		label       = "form-section",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		gap         = gap,
		margin      = above ? [4]f32{0, the.metrics.space_md, 0, 0} : [4]f32{},
	}, loc)
	if group == nil {
		return false
	}
	if legend != "" {
		_ = core.leaf(cx, {
			label      = "form-section-legend",
			flags      = {.Draw_Text},
			size_spec  = {SIZE_FILL, text_size()},
			text_align = core.rtl_align(cx, .Start),
			style      = {
				text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				font_size_dip = the.metrics.font_body,
				font_weight   = 600,
			},
			text       = legend,
		}, loc)
		core.a11y_annotate_id(cx, group.id, .Other, legend, "")
	}
	if opts.disabled {
		cx.disabled_depth += 1
	}
	return true
}

end_form_section :: proc(cx: ^Context, _legend: string, opts: Form_Section_Opts, loc: runtime.Source_Code_Location, opened: bool) {
	_ = loc
	if !opened {
		return
	}
	if opts.disabled && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}
	core.pop_box(cx)
}

// form_row opens one horizontal label-beside-control row. Build the control
// inside the `if` body; on block exit, `end_form_row` renders optional
// description and error text beneath the control, applies danger border styling
// when `opts.err != ""`, handles label-click focus/activation, annotates a11y,
// and mirrors the row under RTL.
@(require_results, deferred_in_out=end_form_row)
form_row :: proc(cx: ^Context, label_text: string, opts: Form_Row_Opts = {}, loc := #caller_location) -> bool {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)

	label_w := opts.label_width_dip
	if label_w <= 0 {
		label_w = opts.form != nil && opts.form.label_width_dip > 0 ? opts.form.label_width_dip : FORM_DEFAULT_LABEL_WIDTH_DIP
	}
	col_gap := opts.col_gap.? or_else (opts.form != nil && opts.form.col_gap > 0 ? opts.form.col_gap : the.metrics.space_md)

	has_meta := opts.description != "" || opts.err != ""
	row_align := Align.Start
	if opts.label_align == .Compact && !has_meta {
		row_align = .Center
	}

	row_box := core.push_box(cx, {
		label       = "form-row",
		salt        = opts.salt,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		gap         = col_gap,
		align       = row_align,
	}, loc)
	if row_box == nil {
		return false
	}

	lbl_flags := Box_Flags{.Draw_Text}
	if !eff_disabled {
		lbl_flags += {.Clickable}
	}
	lbl_h: Size_Spec
	lbl_valign := Align.Start
	lbl_pad: [4]f32
	switch opts.label_align {
	case .Control:
		lbl_flags += {.Text_Optical_Center}
		lbl_h = fixed(the.metrics.control_h)
		lbl_valign = .Center
	case .First_Line:
		// Matches ui.text_area first line: 1 DIP border + 6 DIP top padding.
		lbl_h = text_size()
		lbl_pad = {0, 7, 0, 0}
	case .Compact:
		lbl_flags += {.Text_Optical_Center}
		if has_meta {
			lbl_h = fixed(max(f32(20), the.metrics.font_body + 6))
			lbl_valign = .Center
		} else {
			lbl_h = text_size()
		}
	case .Top:
		lbl_h = text_size()
	}

	lbl := core.leaf(cx, {
		label       = "form-label",
		flags       = lbl_flags,
		size_spec   = {fixed(label_w), lbl_h},
		padding     = lbl_pad,
		text_align  = .End,
		text_valign = lbl_valign,
		style       = {
			text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		text        = label_text,
	}, loc)
	if lbl != nil && label_text != "" {
		core.a11y_annotate_id(cx, lbl.id, .Label, label_text, "")
	}

	content := core.push_box(cx, {
		label       = "form-content",
		layout_axis = .Vertical,
		size_spec   = {fill(1), SIZE_FIT},
		gap         = 6,
	}, loc)
	if content == nil {
		core.pop_box(cx)
		return false
	}
	if opts.disabled {
		cx.disabled_depth += 1
	}
	return true
}

end_form_row :: proc(cx: ^Context, _label_text: string, opts: Form_Row_Opts, loc: runtime.Source_Code_Location, opened: bool) {
	if !opened || cx == nil || cx.parent_depth <= 0 {
		return
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	content := cx.parent_stack[cx.parent_depth]
	row_box := content != nil ? content.parent : nil
	if row_box == nil {
		return
	}
	label_box := content.prev
	ctrl := form_first_control(content.first)

	// Label click focuses the first control and activates toggle/button controls.
	if label_box != nil && !eff_disabled && core.was_clicked(cx, label_box.id) > 0 && ctrl != nil {
		cx.win.focus_id = ctrl.id
		if .Clickable in ctrl.flags && !ctrl.text_edit {
			core.a11y_request_invoke(cx, ctrl.id)
		}
		cx.input.consumed = true
		core.mark_state_dirty(cx)
	}

	if ctrl != nil {
		lbl_str := label_box != nil ? label_box.text : ""
		if ctrl.text == "" && !core.a11y_has_name(cx, ctrl.id) && lbl_str != "" {
			core.a11y_name_box(cx, ctrl, lbl_str)
		} else if lbl_str != "" {
			core.a11y_annotate_id(cx, row_box.id, .Other, lbl_str, "")
		}
		if opts.err != "" && .Draw_Border in ctrl.flags {
			ctrl.style.border_color = the.colors.danger
			if ctrl.style.border_width <= 0 {
				ctrl.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
			}
		}
	}

	if opts.disabled && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}

	// Render description and error underneath the control inside form-content
	// (both may appear together, matching mygo Field.Description().Error()).
	meta_size := max(the.metrics.font_caption, the.metrics.font_body - 1)
	if opts.description != "" {
		_ = core.leaf(cx, {
			label      = "form-description",
			flags      = {.Draw_Text, .Wrap_Text},
			size_spec  = {SIZE_FILL, text_size()},
			text_align = core.rtl_align(cx, .Start),
			style      = {
				text_color    = the.colors.fg_muted,
				font_size_dip = meta_size,
			},
			text       = opts.description,
		}, loc)
	}
	if opts.err != "" {
		_ = core.leaf(cx, {
			label      = "form-error",
			flags      = {.Draw_Text, .Wrap_Text},
			size_spec  = {SIZE_FILL, text_size()},
			text_align = core.rtl_align(cx, .Start),
			style      = {
				text_color    = the.colors.danger,
				font_size_dip = meta_size,
			},
			text       = opts.err,
		}, loc)
	}

	core.pop_box(cx) // form-content
	core.rtl_mirror_children(cx, row_box)
	core.pop_box(cx) // form-row
}
