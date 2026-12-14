package odui_core

import "base:runtime"
import "core:fmt"
import "core:strings"
import odui_shape "odui:text/shape"

// §18 (M13.6): choice inputs — an autocomplete field with a floating
// suggestion popup, and a wrapping token field of removable chips.
//
// Both take the caller's buffer (`[]u8` + `^int`) and edit in place with zero
// per-frame heap allocation (transient display strings live on the frame arena).

// AC_MAX_MATCHES caps one frame's candidate buffer; the array lives on the
// stack, so the widget never allocates.
AC_MAX_MATCHES :: 128

@(private)
VK_COMMA :: u16(0xBC) // VK_OEM_COMMA: the "," that commits a token
@(private)
VK_DELETE_CHOICE :: u16(0x2E)

// Autocomplete_State is caller-owned: `open` keeps the list visible across the
// press that lands on a row, `active` is the highlighted match (-1 = none).
Autocomplete_State :: struct {
	open:       bool,
	active:     int,
	filtering:  bool,   // true while typing filters items; false when showing all items (open_all_on_click)
	last_mouse: [2]f32, // pointer position when hover/keys last updated `active`
}

// Autocomplete_Options configures autocomplete.
Autocomplete_Options :: struct {
	width_dip:         f32, // 0 = 240, < 0 = SIZE_GROW
	fill:              bool,
	rows:              int, // visible suggestion rows, 0 = 6
	placeholder:       string,
	filled:            bool, // surface fill + 1px border (mygo's fields; always drawn)
	height_dip:        f32,  // 0 = control_h
	disabled:          bool,
	tip:               string,
	show_chevron:      bool, // draw right-side Chevron_Down inside the field (editable combobox)
	open_all_on_click: bool, // clicking field/chevron or pressing Down opens full list & selects text
}

// Autocomplete_Result reports one frame of autocomplete.
Autocomplete_Result :: struct {
	id:      Box_ID,
	query:   string, // frame-lifetime copy of the field text
	changed: bool,   // the field text changed this frame
	picked:  int,    // index into `items` committed this frame (-1 = none)
	matches: int,    // suggestions for the current query
}

// click_count_of counts this frame's primary clicks on `id` without the
// `input.consumed` gate: the text field consumes its own click while placing
// the caret, and the suggestion list must still see it.
@(private)
click_count_of :: proc(cx: ^Context, id: Box_ID) -> (count: u8) {
	if id == 0 {
		return 0
	}
	for i in 0 ..< cx.input.click_count {
		c := cx.input.clicks[i]
		if c.id == id && c.button == .Left {
			return c.click_count
		}
	}
	return 0
}

// ac_lower folds ASCII case only; bytes outside ASCII match verbatim.
@(private)
ac_lower :: proc(b: u8) -> u8 {
	return b >= 'A' && b <= 'Z' ? b + 32 : b
}

@(private)
ac_has_prefix_ci :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(hay) {
		return false
	}
	for j in 0 ..< len(needle) {
		if ac_lower(hay[j]) != ac_lower(needle[j]) {
			return false
		}
	}
	return true
}

@(private)
ac_contains_ci :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(hay) {
		return false
	}
	for i in 0 ..= len(hay) - len(needle) {
		hit := true
		for j in 0 ..< len(needle) {
			if ac_lower(hay[i + j]) != ac_lower(needle[j]) {
				hit = false
				break
			}
		}
		if hit {
			return true
		}
	}
	return false
}

@(private)
choice_utf8_fit_cap :: proc(s: string, max_bytes: int) -> int {
	if len(s) <= max_bytes {
		return len(s)
	}
	if max_bytes <= 0 {
		return 0
	}
	i := max_bytes
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

@(private)
choice_buf_replace :: proc(buf: []u8, buf_len: ^int, sel_start, sel_end: int, ins: string) -> (new_cursor: int, changed: bool) {
	cur_len := clamp(buf_len^, 0, len(buf))
	s0 := clamp(sel_start, 0, cur_len)
	s1 := clamp(sel_end, s0, cur_len)
	tail_len := cur_len - s1
	avail := len(buf) - (s0 + tail_len)
	ins_len := choice_utf8_fit_cap(ins, max(avail, 0))
	new_len := s0 + ins_len + tail_len
	if s0 == s1 && ins_len == 0 {
		return s0, false
	}
	if tail_len > 0 && s0 + ins_len != s1 {
		copy(buf[s0 + ins_len : new_len], buf[s1 : cur_len])
	}
	if ins_len > 0 {
		copy(buf[s0 : s0 + ins_len], ins[:ins_len])
	}
	buf_len^ = new_len
	return s0 + ins_len, true
}

@(private)
Choice_Input_Result :: struct {
	id:      Box_ID,
	box:     ^Box,
	query:   string,
	changed: bool,
}

// choice_text_input is a zero-heap, single-line, vertically-centered text
// field shared by autocomplete (surface box with 1px border) and token_field /
// combobox (borderless transparent inline editor inside a styled field box).
@(private)
choice_text_input :: proc(
	cx: ^Context,
	buf: []u8,
	buf_len: ^int,
	label: string,
	salt: uintptr,
	width_spec: Size_Spec,
	height_dip: f32,
	placeholder: string,
	disabled: bool,
	borderless: bool,
	tip: string,
	loc: runtime.Source_Code_Location,
) -> (res: Choice_Input_Result) {
	the := cx.theme
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Text, .Clip}
	if !borderless {
		flags += {.Draw_Bg, .Draw_Border}
	}
	if disabled {
		flags += {.Disabled}
	}
	pad := borderless ? [4]f32{2, 0, 2, 0} : [4]f32{10, 0, 10, 0}
	b := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = flags,
		size_spec   = {width_spec, size_fixed(height_dip)},
		padding     = pad,
		text_valign = .Center,
		text_edit   = !disabled,
		cursor      = disabled ? .Not_Allowed : .Text,
		style       = {
			bg_color        = disabled ? color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color    = the.colors.border,
			border_width    = borderless ? 0 : 1,
			corner_radii    = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color      = disabled ? the.colors.fg_muted : the.colors.fg,
			selection_color = the.colors.selection,
			underline_color = the.colors.primary,
			font_size_dip   = the.metrics.font_body,
		},
		key_ctx     = {.Text_Input},
	}, loc)
	if b == nil {
		return {}
	}
	res.id = b.id
	res.box = b
	cur_n := clamp(buf_len^, 0, len(buf))
	buf_len^ = cur_n
	cur := string(buf[:cur_n])

	name := label != "" ? label : placeholder
	if name != "" {
		a11y_annotate(cx, .Text_Field, name, cur)
	}

	if !disabled && was_clicked(cx, b.id) > 0 {
		cx.win.focus_id = b.id
	}
	state := b.state
	if state == nil {
		pop_box(cx)
		res.query = cur
		return res
	}

	if !disabled {
		if text, claimed := a11y_take_value(cx, b.id); claimed {
			_, _ = choice_buf_replace(buf, buf_len, 0, buf_len^, text)
			cur = string(buf[:buf_len^])
			state.edit_cursor = len(cur)
			state.edit_anchor = len(cur)
			res.changed = true
			mark_state_dirty(cx)
			if name != "" {
				a11y_annotate(cx, .Text_Field, name, cur)
			}
		}
	}

	state.edit_cursor = clamp(state.edit_cursor, 0, len(cur))
	state.edit_anchor = clamp(state.edit_anchor, 0, len(cur))

	mouse_placed := false
	rect := state.prev_rect
	if rect[0] == 0 && rect[1] == 0 && rect[2] == 0 && rect[3] == 0 {
		rect = b.rect
	}
	if !disabled && !cx.input.consumed {
		for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
			if ev.button != .Left {
				continue
			}
			inside := box_pointer_contains(cx, b, ev.pos)
			if ev.down && inside {
				cx.win.focus_id = b.id
				idx := text_index_at_point(cx, b, cur, ev.pos)
				state.edit_cursor = idx
				state.edit_anchor = idx
				state.edit_dragging = true
				mouse_placed = true
				cx.win.needs_redraw = true
			} else if !ev.down {
				state.edit_dragging = false
			}
		}
		if state.edit_dragging && .Left in cx.input.buttons_down {
			state.edit_cursor = text_index_at_point(cx, b, cur, cx.input.mouse_pos)
			cx.win.needs_redraw = true
		}
	}

	sel_start := min(state.edit_anchor, state.edit_cursor)
	sel_end := max(state.edit_anchor, state.edit_cursor)

	if !disabled && cx.win.focus_id == b.id && !cx.input.consumed {
		if !mouse_placed && state.edit_cursor == 0 && state.edit_anchor == 0 && len(cur) > 0 {
			state.edit_cursor = len(cur)
			state.edit_anchor = len(cur)
			sel_start, sel_end = len(cur), len(cur)
		}
		for chord in cx.input.key_chords[:cx.input.key_count] {
			cur = string(buf[:buf_len^])
			shift := .Shift in chord.mods
			if .Ctrl in chord.mods {
				switch chord.vk_code {
				case VK_A:
					state.edit_anchor = 0
					state.edit_cursor = len(cur)
				case VK_C:
					if sel_end > sel_start && cx.win.clipboard_set != nil {
						_ = cx.win.clipboard_set(cx.win.clipboard_data, cur[sel_start:sel_end])
					}
				case VK_X:
					if sel_end > sel_start {
						if cx.win.clipboard_set != nil {
							_ = cx.win.clipboard_set(cx.win.clipboard_data, cur[sel_start:sel_end])
						}
						nc, ch := choice_buf_replace(buf, buf_len, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							res.changed = true
							cx.win.needs_redraw = true
						}
					}
				case VK_V:
					if cx.win.clipboard_get != nil {
						pasted := cx.win.clipboard_get(cx.win.clipboard_data, context.temp_allocator)
						if len(pasted) > 0 {
							nc, ch := choice_buf_replace(buf, buf_len, sel_start, sel_end, pasted)
							state.edit_cursor = nc
							state.edit_anchor = nc
							if ch {
								res.changed = true
								cx.win.needs_redraw = true
							}
						}
					}
				}
				sel_start = min(state.edit_anchor, state.edit_cursor)
				sel_end = max(state.edit_anchor, state.edit_cursor)
				continue
			}
			switch chord.vk_code {
			case VK_BACK:
				if .Ctrl not_in chord.mods && .Alt not_in chord.mods {
					if sel_end > sel_start {
						nc, ch := choice_buf_replace(buf, buf_len, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							res.changed = true
							cx.win.needs_redraw = true
						}
					} else if state.edit_cursor > 0 {
						off := text_caret_prev(cx, b, cur, state.edit_cursor)
						nc, ch := choice_buf_replace(buf, buf_len, off, state.edit_cursor, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							res.changed = true
							cx.win.needs_redraw = true
						}
					}
				}
			case VK_DELETE_CHOICE:
				if .Ctrl not_in chord.mods && .Alt not_in chord.mods {
					if sel_end > sel_start {
						nc, ch := choice_buf_replace(buf, buf_len, sel_start, sel_end, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							res.changed = true
							cx.win.needs_redraw = true
						}
					} else if state.edit_cursor < len(cur) {
						next := text_caret_next(cx, b, cur, state.edit_cursor)
						nc, ch := choice_buf_replace(buf, buf_len, state.edit_cursor, next, "")
						state.edit_cursor = nc
						state.edit_anchor = nc
						if ch {
							res.changed = true
							cx.win.needs_redraw = true
						}
					}
				}
			case VK_LEFT:
				moved := text_caret_prev(cx, b, cur, state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_RIGHT:
				moved := text_caret_next(cx, b, cur, state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_HOME:
				if !shift {
					state.edit_anchor = 0
				}
				state.edit_cursor = 0
			case VK_END:
				if !shift {
					state.edit_anchor = len(cur)
				}
				state.edit_cursor = len(cur)
			}
			sel_start = min(state.edit_anchor, state.edit_cursor)
			sel_end = max(state.edit_anchor, state.edit_cursor)
		}
		if cx.input.text_len > 0 {
			raw_ins := cx.input.text_utf8[:cx.input.text_len]
			clean := make([]u8, len(raw_ins), context.temp_allocator)
			clen := 0
			for i in 0 ..< len(raw_ins) {
				ch := raw_ins[i]
				if ch < 0x20 || ch == 0x7F {
					continue
				}
				clean[clen] = ch
				clen += 1
			}
			if clen > 0 {
				nc, ch := choice_buf_replace(buf, buf_len, sel_start, sel_end, string(clean[:clen]))
				state.edit_cursor = nc
				state.edit_anchor = nc
				sel_start, sel_end = nc, nc
				if ch {
					res.changed = true
					cx.win.needs_redraw = true
				}
			}
		}
		cx.input.consumed = true
	}

	cur = string(buf[:buf_len^])
	sel_start = clamp(sel_start, 0, len(cur))
	sel_end = clamp(sel_end, sel_start, len(cur))
	comp := cx.input.ime_comp_utf8
	display := cur
	if cx.win.focus_id == b.id && len(comp) > 0 {
		display = strings.concatenate([]string{cur[:sel_start], comp, cur[sel_end:]}, context.temp_allocator)
	}
	if disabled {
		b.style.text_color = the.colors.fg_muted
	} else if len(cur) == 0 && cx.win.focus_id != b.id && placeholder != "" {
		display = placeholder
		b.style.text_color = the.colors.fg_muted
	} else {
		b.style.text_color = the.colors.fg
	}
	if !borderless && !disabled {
		if cx.win.focus_id == b.id {
			b.style.border_color = the.colors.primary
		} else if cx.win.hot_id == b.id {
			b.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25)
		}
	}
	b.text = display
	if cx.win.focus_id == b.id {
		if len(comp) > 0 {
			b.text_underline = {sel_start, sel_start + len(comp)}
			b.text_sel = {}
		} else if sel_end > sel_start {
			b.text_sel = {sel_start, sel_end}
			b.text_underline = {}
		} else {
			b.text_sel = {}
			b.text_underline = {}
		}
		b.text_caret_valid = true
		b.text_caret = min(len(comp) > 0 ? sel_start + len(comp) : state.edit_cursor, len(display))
		pen_x := rect[0] + content_lo(b, 0) + text_prefix_width(cx, cur, sel_start, b)
		if len(comp) > 0 && cx.fs != nil {
			fs := (^odui_shape.Font_System)(cx.fs)
			pen_x += measure_text_box(fs, b, comp, cx.dpi_scale)
		}
		pen_y := rect[1] + content_lo(b, 1)
		screen_caret := box_local_to_screen(cx, b, {pen_x, pen_y})
		publish_ime_caret(cx, screen_caret[0], screen_caret[1])
	} else {
		b.text_sel = {}
		b.text_underline = {}
		b.text_caret_valid = false
	}
	if tip != "" {
		box_tooltip(cx, b.id, tip, disabled, loc)
	}
	pop_box(cx)
	res.query = cur
	return res
}

@(private)
ac_select_all :: proc(field: Choice_Input_Result) {
	if field.box == nil || field.box.state == nil {
		return
	}
	n := len(field.query)
	field.box.state.edit_anchor = 0
	field.box.state.edit_cursor = n
	if n > 0 {
		field.box.text_sel = {0, n}
	} else {
		field.box.text_sel = {}
	}
	field.box.text_caret = n
}

// autocomplete is a text field with a floating filtered suggestion popup.
// Prefix matches rank ahead of substring matches; clicking a row, or Enter
// over the active row, writes that item into `buf` and reports its index.
// Up/Down move the active row while the field has focus; Escape or clicking
// outside closes the popup without touching the text.
autocomplete :: proc(
	cx: ^Context,
	buf: []u8,
	buf_len: ^int,
	items: []string,
	st: ^Autocomplete_State,
	opts: Autocomplete_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (res: Autocomplete_Result) {
	the := cx.theme
	res.picked = -1
	if st == nil || buf_len == nil {
		return
	}
	fill := opts.fill || opts.width_dip < 0
	fixed_w := opts.width_dip > 0 ? opts.width_dip : 240
	w_spec := fill ? SIZE_GROW : size_fixed(fixed_w)
	rows := opts.rows > 0 ? opts.rows : 6
	h := opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h
	was_open := st.open

	col := push_box(cx, {
		label       = "autocomplete",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {w_spec, size_children()},
		gap         = 0,
	}, loc)
	if col == nil {
		return
	}

	input_was_consumed := cx.input.consumed
	field: Choice_Input_Result
	anchor_id: Box_ID
	chev_id: Box_ID

	if opts.show_chevron {
		box_flags := Box_Flags{.Draw_Bg, .Draw_Border, .Clip}
		if opts.disabled {
			box_flags += {.Disabled}
		}
		inner_h := max(f32(16), h - 2)
		field_box := push_box(cx, {
			label       = "autocomplete-box",
			salt        = salt + 4,
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(h)},
			padding     = {8, 0, 6, 0},
			gap         = 2,
			align       = .Center,
			flags       = box_flags,
			style       = {
				bg_color     = opts.disabled ? color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
				border_color = the.colors.border,
				border_width = 1,
				corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			},
		}, loc)
		if field_box != nil {
			a11y_annotate_id(cx, field_box.id, .None, "", "")
			field = choice_text_input(
				cx, buf, buf_len, "autocomplete-field", salt + 1,
				SIZE_GROW, inner_h,
				opts.placeholder, opts.disabled, true, opts.tip, loc,
			)
			chev_flags := opts.disabled ? Box_Flags{.Disabled} : Box_Flags{.Clickable}
			chev := push_box(cx, {
				label       = "autocomplete-chevron",
				salt        = salt + 5,
				layout_axis = .Horizontal,
				size_spec   = {size_fixed(20), size_fixed(inner_h)},
				align       = .Center,
				justify     = .Center,
				flags       = chev_flags,
				cursor      = opts.disabled ? .Not_Allowed : .Pointer,
			}, loc)
			if chev != nil {
				chev_id = chev.id
				a11y_annotate(cx, .None, "", "")
				_ = icon_leaf(cx, .Chevron_Down, 12, opts.disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted, loc)
				if !opts.disabled && !input_was_consumed && field.id != 0 {
					for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
						if ev.button == .Left && ev.down && box_pointer_contains(cx, chev, ev.pos) {
							cx.win.focus_id = field.id
							cx.win.needs_redraw = true
							break
						}
					}
				}
				pop_box(cx) // chev
			}
			if !opts.disabled {
				if field.id != 0 && cx.win.focus_id == field.id {
					field_box.style.border_color = the.colors.primary
				} else if cx.win.hot_id == field.id || (chev_id != 0 && cx.win.hot_id == chev_id) || (cx.input.mouse_pos_valid && box_pointer_contains(cx, field_box, cx.input.mouse_pos)) {
					field_box.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25)
				}
			}
			anchor_id = field_box.id
			rtl_mirror_children(cx, field_box)
			pop_box(cx) // field_box
		}
	} else {
		field = choice_text_input(
			cx, buf, buf_len, "autocomplete-field", salt + 1,
			SIZE_GROW, h,
			opts.placeholder, opts.disabled, false, opts.tip, loc,
		)
		anchor_id = field.id
	}

	// Re-annotate the input under a friendlier name; the value must be the
	// field's text so the write path reads back what it wrote.
	a11y_annotate_id(cx, field.id, .Text_Field, opts.placeholder != "" ? opts.placeholder : tr(cx, "autocomplete"), field.query)
	res.id = field.id
	res.query = field.query
	res.changed = field.changed

	field_clicked := click_count_of(cx, field.id) > 0
	chev_clicked := chev_id != 0 && click_count_of(cx, chev_id) > 0
	if !opts.disabled {
		if field.changed {
			if len(res.query) > 0 || opts.open_all_on_click {
				st.open = true
				st.filtering = true
				if opts.open_all_on_click {
					st.active = 0
				}
				st.last_mouse = cx.input.mouse_pos
			} else {
				st.open = false
				st.active = -1
				st.filtering = false
			}
		} else if chev_clicked {
			if field.id != 0 {
				cx.win.focus_id = field.id
			}
			if was_open {
				st.open = false
				st.active = -1
				st.filtering = false
			} else {
				st.open = true
				st.filtering = !opts.open_all_on_click && len(res.query) > 0
				st.active = -1
				st.last_mouse = cx.input.mouse_pos
				if opts.open_all_on_click {
					ac_select_all(field)
				}
			}
			cx.win.needs_redraw = true
		} else if field_clicked {
			if opts.open_all_on_click {
				if !was_open {
					st.open = true
					st.filtering = false
					st.active = -1
					st.last_mouse = cx.input.mouse_pos
					if field.box != nil && field.box.state != nil && field.box.state.edit_anchor == field.box.state.edit_cursor {
						ac_select_all(field)
					}
					cx.win.needs_redraw = true
				}
			} else if len(res.query) > 0 {
				st.open = true
				st.filtering = true
				st.last_mouse = cx.input.mouse_pos
			}
		} else if cx.win.focus_id == field.id && !input_was_consumed && !st.open {
			if opts.open_all_on_click || len(res.query) > 0 {
				if palette_take_key(cx, VK_DOWN_ARROW) {
					st.open = true
					st.filtering = !opts.open_all_on_click
					st.active = 0
					st.last_mouse = cx.input.mouse_pos
					cx.win.needs_redraw = true
				} else if palette_take_key(cx, VK_UP_ARROW) {
					st.open = true
					st.filtering = !opts.open_all_on_click
					st.active = -2 // sentinel for last visible item
					st.last_mouse = cx.input.mouse_pos
					cx.win.needs_redraw = true
				}
			}
		}
	}

	// Candidates follow the typed text (prefix matches first, then substrings),
	// or show all items when opened via click/chevron/Down with open_all_on_click.
	matches: [AC_MAX_MATCHES]int
	count := 0
	show_all := opts.open_all_on_click && !st.filtering
	if show_all {
		for _, i in items {
			if count >= AC_MAX_MATCHES {
				break
			}
			matches[count] = i
			count += 1
		}
	} else {
		for item, i in items {
			if count >= AC_MAX_MATCHES {
				break
			}
			if ac_has_prefix_ci(item, res.query) {
				matches[count] = i
				count += 1
			}
		}
		if len(res.query) > 0 {
			for item, i in items {
				if count >= AC_MAX_MATCHES {
					break
				}
				if !ac_has_prefix_ci(item, res.query) && ac_contains_ci(item, res.query) {
					matches[count] = i
					count += 1
				}
			}
		}
	}
	res.matches = count

	anchor := box_prev_rect(cx, anchor_id)
	pop_box(cx) // column

	if count == 0 || opts.disabled {
		st.open = false
		st.active = -1
		st.filtering = false
		return
	}
	if !st.open {
		return
	}
	// Close on blur (Tab moved focus away or user focused another control).
	// A press on a popup row clears focus_id to 0 without focus_via_keyboard,
	// so keep open while focus_id == 0 and let popup_begin's outside-click
	// check dismiss clicks outside both the input and the popup.
	if cx.win.focus_id != field.id && (cx.win.focus_id != 0 || cx.win.focus_via_keyboard) {
		st.open = false
		st.active = -1
		st.filtering = false
		return
	}

	visible := min(count, rows)
	if st.active == -2 {
		st.active = visible - 1
	}
	st.active = clamp(st.active, -1, visible - 1)

	// Keyboard acts only while the field owns the focus; the chords are taken
	// so the page around the field does not also react to them.
	if cx.win.focus_id == field.id && !input_was_consumed {
		if palette_take_key(cx, VK_DOWN_ARROW) {
			st.active = (st.active + 1) % visible
			st.last_mouse = cx.input.mouse_pos
			cx.win.needs_redraw = true
		}
		if palette_take_key(cx, VK_UP_ARROW) {
			if st.active < 0 {
				st.active = visible - 1
			} else {
				st.active = (st.active - 1 + visible) % visible
			}
			st.last_mouse = cx.input.mouse_pos
			cx.win.needs_redraw = true
		}
		if palette_take_key(cx, VK_ESCAPE) {
			st.open = false
			st.active = -1
			st.filtering = false
			cx.win.needs_redraw = true
			request_frame_in(cx, ANIM_FRAME_S)
			return
		} else if palette_take_key(cx, VK_RETURN) && st.active >= 0 {
			res.picked = matches[st.active]
		}
	}

	clicked := -1
	if res.picked < 0 {
		dpi := max(cx.dpi_scale, 0.01)
		popup_w := (anchor[2] - anchor[0]) > 1 ? (anchor[2] - anchor[0]) / dpi : fixed_w
		popup_style := Box_Style{
			bg_color      = the.colors.bg,
			border_color  = the.colors.border,
			border_width  = 1,
			corner_radii  = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
			shadow_sigma  = 8,
			text_color    = the.colors.fg,
			font_size_dip = the.metrics.font_body,
		}
		cur_focus := cx.win.focus_id
		frame := popup_begin(
			cx, anchor, .Rect_Below, {0, 4}, .Popup, .None,
			true, false, popup_style, salt + 2, loc,
		)
		if frame.id != 0 {
			popup_root := cx.parent_stack[cx.parent_depth]
			if popup_root != nil {
				// Keep focus on the input field and omit popup root from the
				// hit tree so suggestion rows stay directly hittable.
				popup_root.flags -= {.Focusable}
				popup_root.key_ctx_bits = {}
			}
			if frame.first {
				cx.win.focus_id = cur_focus
			}
			if !frame.open {
				st.open = false
				st.active = -1
				st.filtering = false
				if popup_root != nil && popup_root.state != nil {
					popup_root.state.saved_focus = cur_focus
				}
				popup_end(cx, frame)
				return
			}
			list := push_box(cx, {
				label       = "autocomplete-list",
				salt        = salt + 3,
				layout_axis = .Vertical,
				size_spec   = {size_fixed(popup_w), size_children()},
				padding     = {4, 4, 4, 4},
				gap         = 2,
			}, loc)
			if list != nil {
				a11y_annotate(cx, .List, tr(cx, "suggestions"), "")
				row_h := max(f32(26), the.metrics.menu_item_h)
				for k in 0 ..< visible {
					row := push_box(cx, {
						label       = "autocomplete-row",
						salt        = uintptr(matches[k]) + 1,
						layout_axis = .Horizontal,
						size_spec   = {SIZE_GROW, size_fixed(row_h)},
						padding     = {10, 0, 10, 0},
						align       = .Center,
						flags       = {.Clickable, .Draw_Bg},
						cursor      = .Pointer,
						style       = {
							corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
						},
					}, loc)
					if row == nil {
						continue
					}
					if items[matches[k]] != "" {
						a11y_annotate(cx, .List_Item, items[matches[k]], "")
					}
					if cx.input.mouse_pos_valid && cx.win.hot_id == row.id && cx.input.mouse_pos != st.last_mouse {
						st.last_mouse = cx.input.mouse_pos
						if st.active != k {
							st.active = k
							cx.win.needs_redraw = true
						}
					}
					is_active := st.active == k
					bg: [4]f32
					fg := the.colors.fg
					if is_active {
						bg = the.colors.primary
						fg = the.colors.on_primary
					} else if row.state != nil {
						hover := clamp(row.state.hot_t, 0, 1)
						if hover > 0.001 {
							bg = color_mix(the.colors.bg, the.colors.fg, 0.06 * hover)
						}
					}
					row.style.bg_color = bg
					_ = leaf(cx, {
						flags     = {.Draw_Text},
						size_spec = {size_text(), size_text()},
						style     = {
							text_color    = fg,
							font_size_dip = the.metrics.font_body,
						},
						text      = items[matches[k]],
					}, loc)
					a11y_annotate(cx, .None, "", "")
					if was_clicked(cx, row.id) > 0 {
						clicked = k
					}
					rtl_mirror_children(cx, row)
					pop_box(cx)
				}
				pop_box(cx) // list
			}
			if clicked >= 0 {
				res.picked = matches[clicked]
				frame.open = false
				if popup_root != nil && popup_root.state != nil {
					popup_root.state.saved_focus = field.id
				}
			}
			popup_end(cx, frame)
		}
	}

	if res.picked < 0 {
		return
	}
	st.open = false
	st.active = -1
	st.filtering = false
	c := copy(buf, items[res.picked])
	buf_len^ = c
	res.query = string(buf[:c])
	if field.box != nil && field.box.state != nil {
		field.box.state.edit_cursor = c
		field.box.state.edit_anchor = c
	}
	cx.input.consumed = true
	mark_state_dirty(cx)
	request_frame_in(cx, ANIM_FRAME_S)
	return
}

// ---------------------------------------------------------------- token field

// Token_Field_Options configures token_field.
Token_Field_Options :: struct {
	width_dip:   f32, // 0 = 320, < 0 = SIZE_GROW
	fill:        bool,
	input_dip:   f32, // 0 = 80 min grow width
	placeholder: string,
	filled:      bool, // surface fill + 1px border (mygo's fields; always drawn)
	disabled:    bool,
	tip:         string,
	suggestions: []string,
	rows:        int,
	a11y_label:  string,
}

@(private)
token_has_exact :: proc(tokens: []string, s: string) -> bool {
	for t in tokens {
		if t == s {
			return true
		}
	}
	return false
}

// Token_Field_Result reports one frame of token_field.
Token_Field_Result :: struct {
	id:        Box_ID, // the text field
	query:     string, // frame-lifetime copy
	changed:   bool,
	removed:   int, // token index whose × was pressed or removed via Backspace (-1 = none)
	submitted: bool, // Enter or comma with a non-empty query
}

// token_field is a wrapping row of removable chips followed by a borderless
// inline text field inside a single unified surface container.
token_field :: proc(
	cx: ^Context,
	tokens: []string,
	buf: []u8,
	buf_len: ^int,
	opts: Token_Field_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (res: Token_Field_Result) {
	the := cx.theme
	res.removed = -1
	if buf_len == nil {
		return
	}
	fill := opts.fill || opts.width_dip < 0
	fixed_w := opts.width_dip > 0 ? opts.width_dip : 320
	w_spec := fill ? SIZE_GROW : size_fixed(fixed_w)
	min_input := opts.input_dip > 0 ? opts.input_dip : 80

	bar := push_box(cx, {
		label       = "token-field",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {w_spec, Size_Spec{kind = .Children_Sum, min_dip = the.metrics.control_h}},
		padding     = {6, 3, 6, 3},
		gap         = 6,
		align       = .Center,
		wrap        = true,
		flags       = {.Draw_Bg, .Draw_Border, .Clip},
		style       = {
			bg_color     = opts.disabled ? color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if bar == nil {
		return
	}
	// The bar is a composite group; only its inner text input is an editable
	// text field (and the consumer of screen-reader writes).
	bar_a11y := opts.a11y_label != "" ? opts.a11y_label : (opts.placeholder != "" ? opts.placeholder : tr(cx, "token field"))
	a11y_annotate(cx, .Other, bar_a11y, "")
	chip_bg := color_mix(the.colors.surface, the.colors.border, 0.65)
	for token, i in tokens {
		chip := push_box(cx, {
			label       = "token-chip",
			salt        = uintptr(i) + 1,
			layout_axis = .Horizontal,
			size_spec   = {size_children(), size_fixed(24)},
			padding     = {8, 0, 4, 0},
			gap         = 4,
			align       = .Center,
			flags       = {.Draw_Bg},
			style       = {
				bg_color     = chip_bg,
				corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			},
		}, loc)
		if chip == nil {
			continue
		}
		if token != "" {
			a11y_annotate(cx, .Button, token, "")
		}
		_ = leaf(cx, {
			flags       = {.Draw_Text, .Text_Optical_Center},
			size_spec   = {size_text(), size_text()},
			text_valign = .Center,
			style       = {
				text_color    = opts.disabled ? the.colors.fg_muted : the.colors.fg,
				font_size_dip = the.metrics.font_body,
			},
			text        = token,
		}, loc)
		close_flags := Box_Flags{.Clickable, .Draw_Bg}
		if opts.disabled {
			close_flags += {.Disabled}
		}
		close := push_box(cx, {
			label       = "token-remove",
			salt        = uintptr(i) + 1,
			layout_axis = .Horizontal,
			size_spec   = {size_fixed(16), size_fixed(16)},
			// Keep the 16x16 hover pill symmetric in the 24 DIP chip while
			// nudging the small 10 DIP cross down 1 DIP toward lowercase tag
			// x-height optical mid.
			padding     = {0, 2, 0, 0},
			align       = .Center,
			justify     = .Center,
			flags       = close_flags,
			cursor      = .Pointer,
			style       = {
				corner_radii = {4, 4, 4, 4},
			},
		}, loc)
		if close == nil {
			pop_box(cx) // chip
			continue
		}
		a11y_annotate(cx, .Button, fmt.tprintf(tr(cx, "Remove %s"), token), "remove")
		hover: f32 = 0
		if close.state != nil && !opts.disabled {
			hover = clamp(close.state.hot_t, 0, 1)
			if hover > 0.001 {
				close.style.bg_color = color_mix(chip_bg, the.colors.fg, 0.14 * hover)
			}
		}
		icon_c := hover > 0.5 ? the.colors.fg : the.colors.fg_muted
		_ = icon_leaf(cx, .Close, 10, icon_c, loc)
		if !opts.disabled && was_clicked(cx, close.id) > 0 {
			res.removed = i
			cx.input.consumed = true
			mark_state_dirty(cx)
			request_frame_in(cx, ANIM_FRAME_S)
		}
		pop_box(cx) // close
		rtl_mirror_children(cx, chip)
		pop_box(cx) // chip
	}

	n := clamp(buf_len^, 0, len(buf))
	prev_focus := bar.state != nil ? bar.state.saved_focus : Box_ID(0)
	if n == 0 && len(tokens) > 0 && !opts.disabled && prev_focus != 0 && cx.win.focus_id == prev_focus {
		if palette_take_key(cx, VK_BACK) {
			res.removed = len(tokens) - 1
			mark_state_dirty(cx)
			request_frame_in(cx, ANIM_FRAME_S)
		}
	}
	field := choice_text_input(
		cx, buf, buf_len, "token-input", salt + 1000,
		Size_Spec{kind = .Grow, value = 1, min_dip = min_input}, 24,
		opts.placeholder, opts.disabled, true, opts.tip, loc,
	)
	res.id = field.id
	res.query = field.query
	res.changed = field.changed

	if !opts.disabled {
		if cx.win.focus_id == field.id {
			bar.style.border_color = the.colors.primary
		} else if cx.win.hot_id == field.id || (cx.input.mouse_pos_valid && box_pointer_contains(cx, bar, cx.input.mouse_pos)) {
			bar.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25)
		}
	}
	if bar.state != nil {
		bar.state.saved_focus = field.id
	}

	sugg_matches: [AC_MAX_MATCHES]int
	sugg_count := 0
	sugg_visible := 0
	if len(opts.suggestions) > 0 && !opts.disabled {
		// Prefix matches first, then substring matches; omit already-present tokens.
		for s, i in opts.suggestions {
			if sugg_count >= AC_MAX_MATCHES {
				break
			}
			if !token_has_exact(tokens, s) && ac_has_prefix_ci(s, res.query) {
				sugg_matches[sugg_count] = i
				sugg_count += 1
			}
		}
		if len(res.query) > 0 {
			for s, i in opts.suggestions {
				if sugg_count >= AC_MAX_MATCHES {
					break
				}
				if !token_has_exact(tokens, s) && !ac_has_prefix_ci(s, res.query) && ac_contains_ci(s, res.query) {
					sugg_matches[sugg_count] = i
					sugg_count += 1
				}
			}
		}
		rows := opts.rows > 0 ? opts.rows : 6
		sugg_visible = min(sugg_count, rows)
		if bar.state != nil {
			just_focused := cx.win.focus_id == field.id && prev_focus != field.id
			if cx.win.focus_id == field.id && (field.changed || click_count_of(cx, field.id) > 0 || just_focused) {
				if !bar.state.popup_seen {
					bar.state.row_cursor = -1
					bar.state.custom_f32[0] = cx.input.mouse_pos[0]
					bar.state.custom_f32[1] = cx.input.mouse_pos[1]
				}
				bar.state.popup_seen = true
			}
			if sugg_count == 0 {
				bar.state.popup_seen = false
				bar.state.row_cursor = -1
			} else {
				bar.state.row_cursor = clamp(bar.state.row_cursor, -1, sugg_visible - 1)
			}
		}
	} else if bar.state != nil {
		bar.state.popup_seen = false
		bar.state.row_cursor = -1
	}

	if cx.win.focus_id == field.id {
		if bar.state != nil && sugg_visible > 0 {
			if bar.state.popup_seen {
				if palette_take_key(cx, VK_DOWN_ARROW) {
					bar.state.row_cursor = (bar.state.row_cursor + 1) % sugg_visible
					bar.state.custom_f32[0] = cx.input.mouse_pos[0]
					bar.state.custom_f32[1] = cx.input.mouse_pos[1]
					cx.win.needs_redraw = true
				}
				if palette_take_key(cx, VK_UP_ARROW) {
					if bar.state.row_cursor < 0 {
						bar.state.row_cursor = sugg_visible - 1
					} else {
						bar.state.row_cursor = (bar.state.row_cursor - 1 + sugg_visible) % sugg_visible
					}
					bar.state.custom_f32[0] = cx.input.mouse_pos[0]
					bar.state.custom_f32[1] = cx.input.mouse_pos[1]
					cx.win.needs_redraw = true
				}
				if palette_take_key(cx, VK_ESCAPE) {
					bar.state.popup_seen = false
					bar.state.row_cursor = -1
				}
			} else if palette_take_key(cx, VK_DOWN_ARROW) {
				bar.state.popup_seen = true
				bar.state.row_cursor = 0
				bar.state.custom_f32[0] = cx.input.mouse_pos[0]
				bar.state.custom_f32[1] = cx.input.mouse_pos[1]
				cx.win.needs_redraw = true
			}
		}
		enter := palette_take_key(cx, VK_RETURN)
		comma := palette_take_key(cx, VK_COMMA)
		comma_idx := strings.index_byte(res.query, ',')
		if enter && bar.state != nil && bar.state.popup_seen && bar.state.row_cursor >= 0 && bar.state.row_cursor < sugg_visible {
			res.query = opts.suggestions[sugg_matches[bar.state.row_cursor]]
			res.submitted = true
			buf_len^ = 0
			bar.state.row_cursor = -1
			bar.state.popup_seen = false
			mark_state_dirty(cx)
			request_frame_in(cx, ANIM_FRAME_S)
		} else if comma_idx >= 0 {
			prefix := strings.trim_space(res.query[:comma_idx])
			rem := res.query[comma_idx + 1:]
			if len(prefix) > 0 {
				res.query = strings.clone(prefix, context.temp_allocator)
				res.submitted = true
			}
			rem_n := copy(buf, rem)
			buf_len^ = rem_n
			if field.box != nil && field.box.state != nil {
				field.box.state.edit_cursor = rem_n
				field.box.state.edit_anchor = rem_n
			}
			if bar.state != nil {
				bar.state.row_cursor = -1
			}
			mark_state_dirty(cx)
			request_frame_in(cx, ANIM_FRAME_S)
		} else if (enter || comma) && len(res.query) > 0 {
			res.submitted = true
			buf_len^ = 0
			if field.box != nil && field.box.state != nil {
				field.box.state.edit_cursor = 0
				field.box.state.edit_anchor = 0
			}
			if bar.state != nil {
				bar.state.row_cursor = -1
			}
			mark_state_dirty(cx)
			request_frame_in(cx, ANIM_FRAME_S)
		}
	}
	anchor := box_prev_rect(cx, bar.id)
	rtl_mirror_children(cx, bar)
	pop_box(cx) // bar

	if len(opts.suggestions) > 0 && !opts.disabled && bar.state != nil && bar.state.popup_seen && sugg_visible > 0 {
		dpi := max(cx.dpi_scale, 0.01)
		popup_w := (anchor[2] - anchor[0]) > 1 ? (anchor[2] - anchor[0]) / dpi : fixed_w
		popup := push_box(cx, {
			label        = "token-suggestions",
			salt         = salt + 2000,
			layout_axis  = .Vertical,
			size_spec    = {size_fixed(popup_w), size_children()},
			padding      = {4, 4, 4, 4},
			gap          = 2,
			flags        = {.Floating, .Draw_Bg, .Draw_Border, .Draw_Shadow, .Clip},
			float_anchor = .Rect_Below,
			float_offset = {0, 4},
			anchor_rect  = anchor,
			anchor_set   = true,
			z_layer      = u16(Z_Layer.Popup),
			style        = {
				bg_color     = the.colors.bg,
				border_color = the.colors.border,
				border_width = 1,
				corner_radii = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
				shadow_sigma = 8,
			},
		}, loc)
		if popup != nil {
			a11y_annotate(cx, .List, tr(cx, "suggestions"), "")
			clicked_sugg := -1
			pressed_sugg := false
			row_h := max(f32(26), the.metrics.menu_item_h)
			for k in 0 ..< sugg_visible {
				sugg_text := opts.suggestions[sugg_matches[k]]
				row := push_box(cx, {
					label       = "token-suggestion-row",
					salt        = uintptr(sugg_matches[k]) + 1,
					layout_axis = .Horizontal,
					size_spec   = {SIZE_GROW, size_fixed(row_h)},
					padding     = {10, 0, 10, 0},
					align       = .Center,
					flags       = {.Clickable, .Draw_Bg},
					cursor      = .Pointer,
					style       = {
						corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
					},
				}, loc)
				if row == nil {
					continue
				}
				if sugg_text != "" {
					a11y_annotate(cx, .List_Item, sugg_text, "")
				}
				if cx.input.mouse_pos_valid && cx.win.hot_id == row.id &&
				   (cx.input.mouse_pos[0] != bar.state.custom_f32[0] || cx.input.mouse_pos[1] != bar.state.custom_f32[1]) {
					bar.state.custom_f32[0] = cx.input.mouse_pos[0]
					bar.state.custom_f32[1] = cx.input.mouse_pos[1]
					if bar.state.row_cursor != k {
						bar.state.row_cursor = k
						cx.win.needs_redraw = true
					}
				}
				is_active := bar.state.row_cursor == k
				bg: [4]f32
				fg := the.colors.fg
				if is_active {
					bg = the.colors.primary
					fg = the.colors.on_primary
				} else if row.state != nil {
					hover := clamp(row.state.hot_t, 0, 1)
					if hover > 0.001 {
						bg = color_mix(the.colors.bg, the.colors.fg, 0.06 * hover)
					}
				}
				row.style.bg_color = bg
				_ = leaf(cx, {
					flags     = {.Draw_Text},
					size_spec = {size_text(), size_text()},
					style     = {
						text_color    = fg,
						font_size_dip = the.metrics.font_body,
					},
					text      = sugg_text,
				}, loc)
				a11y_annotate(cx, .None, "", "")
				if was_clicked(cx, row.id) > 0 {
					clicked_sugg = k
				}
				if cx.win.press_id == row.id {
					pressed_sugg = true
				}
				rtl_mirror_children(cx, row)
				pop_box(cx)
			}
			pop_box(cx) // popup
			if clicked_sugg >= 0 {
				res.query = opts.suggestions[sugg_matches[clicked_sugg]]
				res.submitted = true
				buf_len^ = 0
				if field.box != nil && field.box.state != nil {
					field.box.state.edit_cursor = 0
					field.box.state.edit_anchor = 0
				}
				bar.state.row_cursor = -1
				bar.state.popup_seen = false
				cx.input.consumed = true
				mark_state_dirty(cx)
				request_frame_in(cx, ANIM_FRAME_S)
			} else if cx.win.focus_id != field.id && !pressed_sugg {
				bar.state.popup_seen = false
				bar.state.row_cursor = -1
			}
		}
	}
	return
}
