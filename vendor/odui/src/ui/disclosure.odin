package odui_ui

// Disclosure controls aligned with MyGo's Collapsible and Accordion:
// - `ui.collapsible`: scoped SwiftUI-style disclosure (`if _, ok := ui.collapsible(cx, &open, "Title"); ok { ... }`)
// - `ui.accordion_group` + `ui.accordion_item` (multi-open `^bool`) / `ui.accordion_section` (single-open `^int`)
// - `ui.accordion_multi`: callback-based multi-open re-export matching `ui.accordion`
//
// Visual & interaction contract:
// - Smooth hover (`theme.colors.elevated` / MyGo SurfaceHover) & active/pressed feedback (zero hardcoded RGB)
// - `.Pointer` cursor on enabled triggers (`.Not_Allowed` when disabled)
// - Keyboard focusable with Space/Enter toggle, inward 2 DIP focus ring (padding-compensated, zero shift),
//   and Up/Down/Home/End navigation across Accordion headers (skipping disabled headers)
// - Smooth chevron rotation (90 deg Right->Down on Collapsible; 180 deg Down->Up on Accordion),
//   snapping immediately under `-define:ODUI_REDUCE_MOTION=true`
// - `.Text_Optical_Center` on single-line header labels paired with chevrons (AGENTS.md §4)
// - First/last Accordion header inner corner radii clipped cleanly inside the rounded outer border
// - Full RTL mirroring and `.Button` + expanded/collapsed accessibility annotations

import "base:runtime"
import odui_base "odui:base"
import core "odui:core"

accordion_multi :: core.accordion_multi

// ---------------------------------------------------------------- collapsible

Collapsible_Opts :: struct {
	salt:       uintptr,
	disabled:   bool,
	full_width: bool,          // false = snug MyGo trigger pill (SIZE_FIT); true = SIZE_FILL header
	body_pad:   Maybe([4]f32), // nil = {22, 4, 0, 4} (indented under label; auto-mirrored in RTL)
	body_gap:   Maybe(f32),    // nil = theme.metrics.space_sm
	tip:        string,
}

// collapsible builds a disclosure trigger and, while `open^` is true, opens an
// indented body container that auto-closes on block exit or early return:
//
//	if _, ok := ui.collapsible(cx, &st.advanced, "Advanced options"); ok {
//	    _ = ui.checkbox(cx, &st.verbose, "Verbose logging")
//	}
@(require_results, deferred_in_out=end_collapsible)
collapsible :: proc(
	cx: ^Context,
	open: ^bool,
	title: string,
	opts: Collapsible_Opts = {},
	loc := #caller_location,
) -> (r: Response, opened: bool) {
	if open == nil {
		return {}, false
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)

	section := core.push_box(cx, {
		label       = "collapsible",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		gap         = 0,
	}, loc)
	if section == nil {
		return {}, false
	}

	hdr_flags := Box_Flags{.Clickable, .Draw_Bg}
	if eff_disabled {
		hdr_flags += {.Disabled}
	} else {
		hdr_flags += {.Focusable}
	}
	rad := the.metrics.radius_sm
	hdr_w := opts.full_width ? SIZE_FILL : SIZE_FIT
	header := core.push_box(cx, {
		label       = "collapsible-header",
		layout_axis = .Horizontal,
		size_spec   = {hdr_w, Size_Spec{kind = .Children_Sum, min_dip = 28, strictness = 1.0}},
		padding     = {2, 4, 8, 4},
		gap         = 4,
		align       = .Center,
		cursor      = eff_disabled ? Cursor_Shape.Not_Allowed : Cursor_Shape.Pointer,
		flags       = hdr_flags,
		style       = {
			corner_radii = {rad, rad, rad, rad},
		},
	}, loc)

	prog: f32 = open^ ? 1 : 0
	if header != nil {
		r = core.response_of(cx, header.id, eff_disabled)
		toggled := false
		if !eff_disabled {
			if r.clicked {
				cx.win.focus_id = header.id
				toggled = true
			} else if base_take_activate(cx, header.id) {
				cx.win.focus_via_keyboard = true
				toggled = true
			}
		}
		if toggled {
			open^ = !open^
			r.changed = true
			core.mark_state_dirty(cx)
		}
		core.disclosure_apply_hover_active(cx, header, eff_disabled)
		core.disclosure_apply_focus_ring(cx, header, header.style.bg_color, eff_disabled)
		prog = core.disclosure_step_progress(cx, header, open^)
		if title != "" {
			core.a11y_annotate_id(cx, header.id, .Button, title, open^ ? core.tr(cx, "expanded") : core.tr(cx, "collapsed"))
		}
		if opts.tip != "" {
			if title != "" {
				core.a11y_annotate_description_id(cx, header.id, opts.tip)
			}
			core.box_tooltip(cx, header.id, opts.tip, eff_disabled, loc)
		}
	}

	icon_color := eff_disabled ? core.disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
	text_color := eff_disabled ? core.disabled_color(the, the.colors.fg) : the.colors.fg
	core.disclosure_chevron(cx, prog, 16, icon_color, false, loc)
	_ = core.leaf(cx, {
		flags     = {.Draw_Text, .Text_Optical_Center},
		size_spec = {text_size(), text_size()},
		style     = {
			text_color    = text_color,
			font_size_dip = the.metrics.font_body,
			font_weight   = core.text_role_weight(the.metrics, .Body),
		},
		text      = title,
	}, loc)
	core.a11y_annotate(cx, .None, "", "")

	if header != nil {
		core.rtl_mirror_children(cx, header)
	}
	core.pop_box(cx) // header

	// The body stays built while the close animation runs (prog > 0); the
	// clip wrapper holds it to prog * last measured full height.
	if !(open^ || prog > 0) {
		core.pop_box(cx) // section
		return r, false
	}

	body_pad := opts.body_pad.? or_else [4]f32{22, 4, 0, 4}
	body_gap := opts.body_gap.? or_else the.metrics.space_sm
	// A fixed-height wrapper clamps the body's measured height, so the full
	// height is (re)measured on frames where the wrapper fits naturally:
	// while unknown (first open) and once fully open.
	full_h: f32 = 0
	if header != nil && header.state != nil {
		full_h = header.state.content_h
	}
	measuring := prog >= 1 || full_h <= 0
	wrap_h := SIZE_FIT
	if !measuring {
		wrap_h = fixed(prog * full_h / max(cx.dpi_scale, 0.01))
	}
	wrapper := core.push_box(cx, {
		label       = "collapsible-clip",
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, wrap_h},
		flags       = {.Clip},
	}, loc)
	if wrapper == nil {
		core.pop_box(cx) // section
		return r, false
	}
	body := core.push_box(cx, {
		label       = "collapsible-body",
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		padding     = body_pad,
		gap         = body_gap,
	}, loc)
	if body == nil {
		core.pop_box(cx) // wrapper
		core.pop_box(cx) // section
		return r, false
	}
	if header != nil && header.state != nil && body.state != nil {
		if prog >= 1 {
			if h := body.state.prev_rect[3] - body.state.prev_rect[1]; h > 0 {
				header.state.content_h = h
			}
		} else if full_h <= 0 {
			// First open: measure this frame and clamp the wrapper now, so
			// the body never paints at full height for a frame.
			if h_px := core.measure_box_height_px(cx, body); h_px > 0 {
				header.state.content_h = h_px
				wrapper.size_spec[1] = {kind = .Fixed, value = prog * h_px}
			}
		}
	}
	return r, true
}

end_collapsible :: proc(
	cx: ^Context,
	_open: ^bool,
	_title: string,
	_opts: Collapsible_Opts,
	_loc: runtime.Source_Code_Location,
	_r: Response,
	opened: bool,
) {
	if opened {
		if cx.parent_depth > 0 {
			core.rtl_mirror_children(cx, cx.parent_stack[cx.parent_depth])
		}
		core.pop_box(cx) // body
		core.pop_box(cx) // wrapper
		core.pop_box(cx) // section
	}
}

// ---------------------------------------------------------------- accordion

Accordion_Opts :: struct {
	salt:     uintptr,
	radius:   Maybe(f32), // nil = theme.metrics.radius_sm (6 DIP)
	bg:       [4]f32,     // alpha 0 = theme.colors.bg
	border:   [4]f32,     // alpha 0 = theme.colors.border
	disabled: bool,
}

Accordion_Item_Opts :: struct {
	salt:     uintptr,       // 0 = auto-derived from section order inside accordion_group
	disabled: bool,
	body_pad: Maybe([4]f32), // nil = {12, 0, 12, 12} (MyGo Padding(0, 12, 12))
	body_gap: Maybe(f32),    // nil = theme.metrics.space_sm
	tip:      string,
}

@(private)
Accordion_Nav :: enum u8 {
	None = 0,
	Next,
	Prev,
	Home,
	End,
}

// Accordion_Scope lives in the window's frame arena for the duration of an
// `if acc, ok := ui.accordion_group(cx); ok { ... }` block. It tracks item
// dividers, first/last rounded hover corners, and Up/Down/Home/End focus motion.
Accordion_Scope :: struct {
	box:          ^Box,
	inner_radius: f32,
	disabled:     bool,
	item_count:   int,
	last_header:  ^Box,
	last_open:    bool,
	hdr_ids:      [64]Box_ID,
	hdr_disabled: [64]bool,
	nav:          Accordion_Nav,
	nav_from:     int,
}

// accordion_group opens a bordered, rounded Accordion container whose sections
// are built inline with `ui.accordion_item` (independent `^bool`s) or
// `ui.accordion_section` (single-open `^int`).
@(require_results, deferred_in_out=end_accordion_group)
accordion_group :: proc(
	cx: ^Context,
	opts: Accordion_Opts = {},
	loc := #caller_location,
) -> (acc: ^Accordion_Scope, ok: bool) {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	rad := opts.radius.? or_else the.metrics.radius_sm
	bg := opts.bg[3] > 0 ? opts.bg : the.colors.bg
	border := opts.border[3] > 0 ? opts.border : the.colors.border
	flags := Box_Flags{.Draw_Bg, .Draw_Border, .Clip}
	if eff_disabled {
		flags += {.Disabled}
	}
	stack := core.push_box(cx, {
		label       = "accordion",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		flags       = flags,
		style       = {
			bg_color     = bg,
			border_color = border,
			border_width = 1,
			corner_radii = {rad, rad, rad, rad},
		},
	}, loc)
	if stack == nil {
		return nil, false
	}
	scope := new(Accordion_Scope, context.temp_allocator)
	scope.box = stack
	scope.inner_radius = max(f32(0), rad - 1)
	scope.disabled = eff_disabled
	return scope, true
}

end_accordion_group :: proc(
	cx: ^Context,
	_opts: Accordion_Opts,
	_loc: runtime.Source_Code_Location,
	acc: ^Accordion_Scope,
	opened: bool,
) {
	if !opened {
		return
	}
	if acc != nil {
		// Round bottom corners of the final header when its body is closed so
		// hover/pressed fills stay cleanly inside the container's rounded border.
		if acc.last_header != nil && !acc.last_open && acc.inner_radius > 0 {
			br_px := odui_base.dip_to_px(acc.inner_radius, cx.dpi_scale)
			acc.last_header.style.corner_radii[2] = br_px
			acc.last_header.style.corner_radii[3] = br_px
		}
		// Resolve Up / Down / Home / End focus movement, skipping disabled headers.
		n := min(acc.item_count, len(acc.hdr_ids))
		if acc.nav != .None && n > 0 {
			to := 0
			by := 1
			switch acc.nav {
			case .None:
			case .Next:
				to = acc.nav_from + 1
				by = 1
			case .Prev:
				to = acc.nav_from - 1
				by = -1
			case .Home:
				to = 0
				by = 1
			case .End:
				to = n - 1
				by = -1
			}
			for to >= 0 && to < n {
				if !acc.hdr_disabled[to] && acc.hdr_ids[to] != 0 {
					cx.win.focus_id = acc.hdr_ids[to]
					cx.win.focus_via_keyboard = true
					cx.win.needs_redraw = true
					break
				}
				to += by
			}
		}
	}
	core.pop_box(cx) // stack
}

@(private)
take_accordion_nav :: proc(cx: ^Context, id: Box_ID) -> Accordion_Nav {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return .None
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		nav: Accordion_Nav = .None
		switch chord.vk_code {
		case core.VK_DOWN:
			nav = .Next
		case core.VK_UP:
			nav = .Prev
		case core.VK_HOME:
			nav = .Home
		case core.VK_END:
			nav = .End
		}
		if nav == .None {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return nav
	}
	return .None
}

@(private)
accordion_item_open :: proc(
	cx: ^Context,
	acc: ^Accordion_Scope,
	is_open_in: bool,
	title: string,
	opts: Accordion_Item_Opts,
	loc: runtime.Source_Code_Location,
) -> (r: Response, toggled: bool, body_opened: bool) {
	the := cx.theme
	idx := acc != nil ? acc.item_count : 0
	if acc != nil {
		acc.item_count += 1
	}
	item_salt := opts.salt != 0 ? opts.salt : uintptr(idx + 1)
	sep_salt := (item_salt << 2) | 1
	hdr_salt := (item_salt << 2) | 2
	body_salt := (item_salt << 2) | 3
	eff_disabled := opts.disabled || (acc != nil && acc.disabled) || core.is_disabled(cx)

	if idx > 0 {
		_ = core.leaf(cx, {
			label     = "accordion-sep",
			salt      = sep_salt,
			size_spec = {SIZE_FILL, fixed(1)},
			flags     = {.Draw_Bg},
			style     = {bg_color = the.colors.border},
		}, loc)
	}

	hdr_flags := Box_Flags{.Clickable, .Draw_Bg}
	if eff_disabled {
		hdr_flags += {.Disabled}
	} else {
		hdr_flags += {.Focusable}
	}
	top_r := (idx == 0 && acc != nil) ? acc.inner_radius : 0
	header := core.push_box(cx, {
		label       = "accordion-header",
		salt        = hdr_salt,
		layout_axis = .Horizontal,
		size_spec   = {SIZE_FILL, Size_Spec{kind = .Children_Sum, min_dip = 40, strictness = 1.0}},
		padding     = {12, 10, 12, 10},
		gap         = 8,
		align       = .Center,
		cursor      = eff_disabled ? Cursor_Shape.Not_Allowed : Cursor_Shape.Pointer,
		flags       = hdr_flags,
		style       = {
			bg_color     = [4]f32{},
			corner_radii = {top_r, top_r, 0, 0},
		},
	}, loc)

	is_open := is_open_in
	prog: f32 = is_open ? 1 : 0
	if header != nil {
		if acc != nil && idx < len(acc.hdr_ids) {
			acc.hdr_ids[idx] = header.id
			acc.hdr_disabled[idx] = eff_disabled
		}
		r = core.response_of(cx, header.id, eff_disabled)
		if !eff_disabled {
			if r.clicked {
				cx.win.focus_id = header.id
				toggled = true
			} else if base_take_activate(cx, header.id) {
				cx.win.focus_via_keyboard = true
				toggled = true
			} else if acc != nil {
				if nav := take_accordion_nav(cx, header.id); nav != .None {
					acc.nav = nav
					acc.nav_from = idx
				}
			}
		}
		if toggled {
			is_open = !is_open
			r.changed = true
			core.mark_state_dirty(cx)
		}
		if acc != nil {
			acc.last_header = header
			acc.last_open = is_open
		}
		core.disclosure_apply_hover_active(cx, header, eff_disabled)
		core.disclosure_apply_focus_ring(cx, header, the.colors.bg, eff_disabled)
		prog = core.disclosure_step_progress(cx, header, is_open)

		_ = core.leaf(cx, {
			flags     = {.Draw_Text, .Text_Optical_Center},
			size_spec = {text_size(), text_size()},
			style     = {
				text_color    = eff_disabled ? core.disabled_color(the, the.colors.fg) : the.colors.fg,
				font_size_dip = the.metrics.font_body,
				font_weight   = 500,
			},
			text = title,
		}, loc)
		core.a11y_annotate(cx, .None, "", "")
		flex(cx)
		icon_color := eff_disabled ? core.disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
		core.disclosure_chevron(cx, prog, 16, icon_color, true, loc)
		if title != "" {
			core.a11y_annotate_id(cx, header.id, .Button, title, is_open ? core.tr(cx, "expanded") : core.tr(cx, "collapsed"))
		}
		if opts.tip != "" {
			if title != "" {
				core.a11y_annotate_description_id(cx, header.id, opts.tip)
			}
			core.box_tooltip(cx, header.id, opts.tip, eff_disabled, loc)
		}
		core.rtl_mirror_children(cx, header)
		core.pop_box(cx) // header
	}

	if !(is_open || prog > 0) {
		return r, toggled, false
	}

	body_pad := opts.body_pad.? or_else [4]f32{12, 0, 12, 12}
	body_gap := opts.body_gap.? or_else the.metrics.space_sm
	full_h: f32 = 0
	if header != nil && header.state != nil {
		full_h = header.state.content_h
	}
	measuring := prog >= 1 || full_h <= 0
	wrap_h := SIZE_FIT
	if !measuring {
		wrap_h = fixed(prog * full_h / max(cx.dpi_scale, 0.01))
	}
	wrapper := core.push_box(cx, {
		label       = "accordion-clip",
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, wrap_h},
		flags       = {.Clip},
	}, loc)
	if wrapper == nil {
		return r, toggled, false
	}
	body := core.push_box(cx, {
		label       = "accordion-body",
		salt        = body_salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FIT},
		padding     = body_pad,
		gap         = body_gap,
	}, loc)
	if body == nil {
		core.pop_box(cx) // wrapper
		return r, toggled, false
	}
	if header != nil && header.state != nil && body.state != nil {
		if prog >= 1 {
			if h := body.state.prev_rect[3] - body.state.prev_rect[1]; h > 0 {
				header.state.content_h = h
			}
		} else if full_h <= 0 {
			if h_px := core.measure_box_height_px(cx, body); h_px > 0 {
				header.state.content_h = h_px
				wrapper.size_spec[1] = {kind = .Fixed, value = prog * h_px}
			}
		}
	}
	return r, toggled, true
}

@(private)
accordion_item_close :: proc(cx: ^Context, opened: bool) {
	if opened {
		if cx.parent_depth > 0 {
			core.rtl_mirror_children(cx, cx.parent_stack[cx.parent_depth])
		}
		core.pop_box(cx) // body
		core.pop_box(cx) // wrapper
	}
}

// accordion_item creates an independently toggleable section (`^bool`) inside
// an `accordion_group`, matching MyGo's `ui.AccordionItem`:
//
//	if acc, ok := ui.accordion_group(cx); ok {
//	    if _, open := ui.accordion_item(cx, acc, &st.general, "General"); open {
//	        ui.label(cx, "Startup, appearance and updates.", .Muted)
//	    }
//	}
@(require_results, deferred_in_out=end_accordion_item)
accordion_item :: proc(
	cx: ^Context,
	acc: ^Accordion_Scope,
	open: ^bool,
	title: string,
	opts: Accordion_Item_Opts = {},
	loc := #caller_location,
) -> (r: Response, opened: bool) {
	if open == nil {
		return {}, false
	}
	toggled: bool
	r, toggled, opened = accordion_item_open(cx, acc, open^, title, opts, loc)
	if toggled {
		open^ = !open^
	}
	return r, opened
}

end_accordion_item :: proc(
	cx: ^Context,
	_acc: ^Accordion_Scope,
	_open: ^bool,
	_title: string,
	_opts: Accordion_Item_Opts,
	_loc: runtime.Source_Code_Location,
	_r: Response,
	opened: bool,
) {
	accordion_item_close(cx, opened)
}

// accordion_section creates a mutually exclusive (single-open) section bound
// to `active: ^int` (`-1` = none open) inside an `accordion_group`:
//
//	if acc, ok := ui.accordion_group(cx); ok {
//	    for title, i in titles {
//	        if _, open := ui.accordion_section(cx, acc, &st.acc_open, i, title); open {
//	            accordion_body(cx, i, st)
//	        }
//	    }
//	}
@(require_results, deferred_in_out=end_accordion_section)
accordion_section :: proc(
	cx: ^Context,
	acc: ^Accordion_Scope,
	active: ^int,
	index: int,
	title: string,
	opts: Accordion_Item_Opts = {},
	loc := #caller_location,
) -> (r: Response, opened: bool) {
	if active == nil {
		return {}, false
	}
	was_open := active^ == index
	toggled: bool
	r, toggled, opened = accordion_item_open(cx, acc, was_open, title, opts, loc)
	if toggled {
		active^ = was_open ? -1 : index
	}
	return r, opened
}

end_accordion_section :: proc(
	cx: ^Context,
	_acc: ^Accordion_Scope,
	_active: ^int,
	_index: int,
	_title: string,
	_opts: Accordion_Item_Opts,
	_loc: runtime.Source_Code_Location,
	_r: Response,
	opened: bool,
) {
	accordion_item_close(cx, opened)
}
