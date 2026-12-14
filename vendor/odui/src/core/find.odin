package odui_core

import "core:fmt"
import "core:strings"
import odui_base "odui:base"

// §18 (M13.7): the find bar — a search field with a match counter and
// previous / next / close buttons, the shape every editor's find strip has.
//
// The bar owns no search: the caller does the matching, passes `match`/`total`
// for the counter and reacts to `prev`/`next`/`closed`. The query text lives in
// the caller's buffer, like every other text field in odui.

@(private="file")
FIND_VK_F3 :: u16(0x72)

Find_Bar_Options :: struct {
	width_dip:   f32,  // 0 = 320 (ignored when fill == true)
	fill:        bool, // true = grow to fill parent width
	match:       int,  // 1-based current match, 0 = none
	total:       int,  // matches in the document
	placeholder: string,
	disabled:    bool,
	tip:         string,
	auto_focus:  bool, // true = focus the query field on this frame
	radius_dip:  f32,  // 0 = theme.metrics.radius_sm
}

Find_Bar_Result :: struct {
	id:      Box_ID, // the query field (anchor for scroll_reveal / popups)
	query:   string, // frame-lifetime copy of the field text
	changed: bool,   // the query text changed this frame
	prev:    bool,
	next:    bool,
	closed:  bool,
}

@(private="file")
Find_Bar_Key :: enum u8 {
	None,
	Prev,
	Next,
	Close,
}

@(private="file")
find_bar_take_key :: proc(cx: ^Context, field_focused: bool) -> Find_Bar_Key {
	for i := 0; i < cx.input.key_count; i += 1 {
		chord := cx.input.key_chords[i]
		act: Find_Bar_Key
		if field_focused && chord.vk_code == VK_RETURN && .Ctrl not_in chord.mods && .Alt not_in chord.mods && .Super not_in chord.mods {
			act = (.Shift in chord.mods) ? .Prev : .Next
		} else if field_focused && chord.vk_code == VK_ESCAPE && chord.mods == {} {
			act = .Close
		} else if chord.vk_code == FIND_VK_F3 && .Ctrl not_in chord.mods && .Alt not_in chord.mods && .Super not_in chord.mods {
			act = (.Shift in chord.mods) ? .Prev : .Next
		} else {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return act
	}
	return .None
}

Icon_Button_Opts :: struct {
	size_dip:  f32, // hit square; 0 = 26
	glyph_dip: f32, // glyph extent; 0 = 60% of the hit square
	tip:       string,
	disabled:  bool,
	active:    bool, // toggled-on look
	salt:      uintptr,
}

// icon_button is a square icon button that reports a click. `tip` is both
// the tooltip and the accessibility name.
icon_button :: proc(cx: ^Context, icon: Icon, opts: Icon_Button_Opts = {}, loc := #caller_location) -> bool {
	the := cx.theme
	size := opts.size_dip > 0 ? opts.size_dip : 26
	glyph := opts.glyph_dip > 0 ? opts.glyph_dip : size * 0.6
	flags := Box_Flags{.Clickable, .Draw_Bg}
	if opts.disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	b := push_box(cx, {
		label       = "icon-button",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		align       = .Center,
		justify     = .Center,
		size_spec   = {size_fixed(size), size_fixed(size)},
		cursor      = opts.disabled ? .Not_Allowed : .Pointer,
		style       = {
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if b == nil {
		return false
	}
	if opts.tip != "" {
		a11y_annotate(cx, .Button, opts.tip, "")
	}
	if b.state != nil && !opts.disabled {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		bg := color_mix({}, color_mix(the.colors.elevated, the.colors.fg, 0.10), hover)
		bg = color_mix(bg, color_mix(the.colors.elevated, the.colors.fg, 0.16), active)
		if opts.active {
			bg = color_mix(bg, color_mix(the.colors.elevated, the.colors.fg, 0.16), 0.6)
		}
		b.style.bg_color = bg
	}
	icon_color := opts.disabled ? color_mix(the.colors.fg_muted, the.colors.surface, 0.45) : the.colors.fg
	_ = icon_leaf(cx, icon, glyph, icon_color, loc)
	clicked := !opts.disabled && was_clicked(cx, b.id) > 0
	if opts.tip != "" {
		box_tooltip(cx, b.id, opts.tip, opts.disabled, loc)
	}
	pop_box(cx)
	return clicked
}

@(private)
find_icon_button :: proc(cx: ^Context, icon: Icon, salt: uintptr, size_dip: f32, tip: string, disabled: bool, loc := #caller_location) -> bool {
	return icon_button(cx, icon, {size_dip = size_dip, tip = tip, disabled = disabled, salt = salt}, loc)
}

// ---------------------------------------------------------------- find state

Find_Span :: struct {
	start: int,
	end:   int,
}

// Find_State is the caller-owned find model: the query buffer the find bar
// edits, the current match index, and whether the bar is open. Match spans
// are derived with find_collect_matches; rendering them is the caller's.
Find_State :: struct {
	buf:           [64]u8,
	len:           int,
	at:            int, // 0-based current match
	count:         int, // matches in the text at the last refresh
	open:          bool,
	focus_pending: bool,
}

// find_state_begin opens the strip and asks for the field to take focus.
find_state_begin :: proc(st: ^Find_State) {
	if st == nil {
		return
	}
	st.open = true
	st.focus_pending = true
}

// find_state_close hides the strip.
find_state_close :: proc(st: ^Find_State) {
	if st == nil {
		return
	}
	st.open = false
}

// find_collect_matches counts the non-overlapping occurrences of `query` in
// `text` (case-insensitive on the whole strings, so a query whose lowercase
// form changes byte length matches nothing) and records up to len(out) spans.
// The return is the full count, which may exceed len(out).
find_collect_matches :: proc(text, query: string, out: []Find_Span) -> int {
	if query == "" {
		return 0
	}
	lower_text := strings.to_lower(text, context.temp_allocator)
	lower_q := strings.to_lower(query, context.temp_allocator)
	if len(lower_text) != len(text) || len(lower_q) == 0 {
		return 0
	}
	count := 0
	pos := 0
	for pos <= len(lower_text) - len(lower_q) {
		idx := strings.index(lower_text[pos:], lower_q)
		if idx < 0 {
			break
		}
		s := pos + idx
		e := s + len(lower_q)
		if count < len(out) {
			out[count] = {start = s, end = e}
		}
		count += 1
		pos = e
	}
	return count
}

// find_state_refresh recounts the matches of the state's query in `text`,
// stores the count, and keeps `at` inside it (resetting to the first match
// when it falls out of range). Returns the count.
find_state_refresh :: proc(st: ^Find_State, text: string, spans: []Find_Span) -> int {
	if st == nil {
		return 0
	}
	st.count = find_collect_matches(text, string(st.buf[:st.len]), spans)
	if st.count == 0 || st.at < 0 || st.at >= st.count {
		st.at = 0
	}
	return st.count
}

// find_state_next / find_state_prev step the current match with wrap-around.
find_state_next :: proc(st: ^Find_State) {
	if st != nil && st.count > 0 {
		st.at = (st.at + 1) % st.count
	}
}

find_state_prev :: proc(st: ^Find_State) {
	if st != nil && st.count > 0 {
		st.at = (st.at - 1 + st.count) % st.count
	}
}

// find_bar draws the strip: search glyph, growing query field, optional "n of m"
// / "No results" counter, and prev / next / close buttons. When focused, Enter
// steps next, Shift+Enter steps previous, and Escape closes; F3 / Shift+F3 step
// while the bar is visible.
find_bar :: proc(
	cx: ^Context,
	buf: []u8,
	buf_len: ^int,
	opts: Find_Bar_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (res: Find_Bar_Result) {
	the := cx.theme
	if buf_len == nil {
		return
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	width := opts.width_dip > 0 ? opts.width_dip : 320
	radius := opts.radius_dip > 0 ? opts.radius_dip : the.metrics.radius_sm
	button_dip: f32 = 22

	bar := push_box(cx, {
		label       = "find-bar",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {opts.fill ? SIZE_GROW : size_fixed(width), size_fixed(the.metrics.control_h)},
		padding     = {8, 0, 4, 0},
		gap         = 6,
		align       = .Center,
		flags       = {.Draw_Bg, .Draw_Border},
		style       = {
			bg_color     = eff_disabled ? color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {radius, radius, radius, radius},
		},
	}, loc)
	if bar == nil {
		return
	}

	_ = icon_leaf(cx, .Search, 14, the.colors.fg_muted, loc)

	was_consumed := cx.input.consumed
	field := choice_text_input(
		cx,
		buf,
		buf_len,
		"find-query",
		salt + 1,
		Size_Spec{
			kind       = .Grow,
			value      = 1,
			min_dip    = 60,
			strictness = 0,
		},
		max(f32(20), the.metrics.control_h - 2),
		opts.placeholder,
		eff_disabled,
		true,
		opts.tip,
		loc,
	)
	if field.box != nil {
		field.box.padding = {
			odui_base.dip_to_px(2, cx.dpi_scale),
			0,
			odui_base.dip_to_px(4, cx.dpi_scale),
			0,
		}
		field.box.text_valign = .Center
		field.box.flags += {.Text_Optical_Center}
	}
	res.id = field.id
	res.query = field.query
	res.changed = field.changed
	if field.changed {
		mark_state_dirty(cx)
	}
	if field.id != 0 {
		a11y_annotate_id(cx, field.id, .Text_Field, opts.placeholder != "" ? opts.placeholder : tr(cx, "find"), res.query)
	}

	if opts.auto_focus && !eff_disabled && field.id != 0 && cx.win.focus_id != field.id {
		cx.win.focus_id = field.id
		mark_state_dirty(cx)
	}

	if !eff_disabled {
		if field.id != 0 && cx.win.focus_id == field.id {
			bar.style.border_color = the.colors.primary
		} else if bar.state != nil && bar.state.hot_t > 0 {
			bar.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25 * clamp(bar.state.hot_t, 0, 1))
		}
	}

	if !eff_disabled && !was_consumed {
		switch find_bar_take_key(cx, field.id != 0 && cx.win.focus_id == field.id) {
		case .Prev:
			if opts.total > 0 {
				res.prev = true
			}
		case .Next:
			if opts.total > 0 {
				res.next = true
			}
		case .Close:
			res.closed = true
		case .None:
		}
	}

	if buf_len^ > 0 || opts.total > 0 {
		counter := opts.total == 0 ? tr(cx, "No results") : fmt.tprintf("%d of %d", opts.match, opts.total)
		_ = leaf(cx, {
			label     = "find-counter",
			flags     = {.Draw_Text, .Text_Optical_Center},
			size_spec = {size_text(), size_text()},
			style     = {
				text_color    = the.colors.fg_muted,
				font_size_dip = the.metrics.font_caption,
				font_features = {.Tabular_Numbers},
			},
			text      = counter,
		}, loc)
	}

	if find_icon_button(cx, .Chevron_Up, salt + 2, button_dip, tr(cx, "Previous match"), eff_disabled || opts.total == 0, loc) {
		res.prev = true
	}
	if find_icon_button(cx, .Chevron_Down, salt + 3, button_dip, tr(cx, "Next match"), eff_disabled || opts.total == 0, loc) {
		res.next = true
	}
	if find_icon_button(cx, .Close, salt + 4, button_dip, tr(cx, "Close find"), false, loc) {
		res.closed = true
	}

	rtl_mirror_children(cx, bar)
	pop_box(cx)
	return
}
