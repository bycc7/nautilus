package odui_ui

// Everyday desktop controls & layout widgets built purely on odui:core + odui:ui:
// - toggle (pill switch)
// - search_input (icon + input + clear button)
// - number_input (stepper with clamp & formatting)
// - split / split_first / split_handle / split_second (draggable 2-pane splitter)

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import core "odui:core"
import odui_shape "odui:text/shape"

// ---------------------------------------------------------------- toggle

toggle :: proc(cx: ^Context, on: ^bool, text: string = "", opts: Check_Opts = {}, loc := #caller_location) -> Response {
	if on == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	row_flags := Box_Flags{.Clickable}
	if eff_disabled {
		row_flags += {.Disabled}
	} else {
		row_flags += {.Focusable}
	}
	row_box := core.push_box(cx, {
		label       = "toggle",
		salt        = opts.salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {fit(), fixed(the.metrics.control_h_sm)},
		gap         = the.metrics.space_sm,
		align       = .Center,
	}, loc)
	if row_box == nil {
		return {}
	}
	r := core.response_of(cx, row_box.id, eff_disabled)
	if !eff_disabled && (r.clicked || base_take_activate(cx, row_box.id)) {
		on^ = !on^
		r.changed = true
		core.mark_state_dirty(cx)
	}
	core.a11y_annotate_id(cx, row_box.id, .Checkbox, text != "" ? text : tr(cx, "toggle"), on^ ? tr(cx, "on") : tr(cx, "off"))
	if opts.tip != "" && text != "" {
		core.a11y_annotate_description_id(cx, row_box.id, opts.tip)
	}

	TRACK_W :: f32(36)
	TRACK_H :: f32(20)
	KNOB_D :: f32(16)
	PAD :: f32(2)

	target: f32 = on^ ? 1 : 0
	t := target
	if row_box.state != nil {
		if row_box.state.prev_built == 0 {
			row_box.state.custom_f32[0] = target
		} else if cx.dt > 0 {
			cur := row_box.state.custom_f32[0]
			if abs(target - cur) <= core.ANIM_EPSILON {
				row_box.state.custom_f32[0] = target
			} else {
				k := cx.win.anim_k > 0 ? cx.win.anim_k : 1
				cur += (target - cur) * k
				if abs(target - cur) <= core.ANIM_EPSILON {
					row_box.state.custom_f32[0] = target
				} else {
					row_box.state.custom_f32[0] = cur
					core.request_frame_in(cx, core.ANIM_FRAME_S)
				}
			}
		} else if abs(target - row_box.state.custom_f32[0]) > core.ANIM_EPSILON {
			core.request_frame_in(cx, core.ANIM_FRAME_S)
		}
		t = clamp(row_box.state.custom_f32[0], 0, 1)
	}

	off_bg := core.color_mix(the.colors.border, the.colors.fg, 0.15)
	track_bg := core.color_mix(off_bg, the.colors.primary, t)
	knob_c := the.colors.on_primary
	if eff_disabled {
		track_bg = core.color_mix(track_bg, the.colors.surface, 0.6)
		knob_c = the.colors.fg_muted
	}
	track_flags := Box_Flags{.Draw_Bg}
	track_border: [4]f32
	track_border_w: f32 = 0
	if !eff_disabled && cx.win.focus_id == row_box.id && cx.win.focus_via_keyboard {
		track_flags += {.Draw_Border}
		track_border = core.focus_ring_color(the, track_bg)
		track_border_w = 2
	}
	track := core.push_box(cx, {
		label     = "toggle-track",
		salt      = opts.salt,
		flags     = track_flags,
		size_spec = {fixed(TRACK_W), fixed(TRACK_H)},
		style     = {
			bg_color     = track_bg,
			border_color = track_border,
			border_width = track_border_w,
			corner_radii = {TRACK_H * 0.5, TRACK_H * 0.5, TRACK_H * 0.5, TRACK_H * 0.5},
		},
	}, loc)
	if track != nil {
		travel := TRACK_W - KNOB_D - PAD * 2
		knob_t := core.is_rtl(cx) ? (1 - t) : t
		// Parent_Top_Left measures from the track's padding box (inside its
		// border), so subtract track_border_w: the authored PAD inset is from
		// the outer edge, and the knob must not jump inward when the focus
		// ring (border 2) appears or vanish when it clears.
		knob_x := PAD - track_border_w + travel * knob_t
		core.leaf(cx, {
			label        = "toggle-knob",
			salt         = opts.salt,
			flags        = {.Floating, .Draw_Bg},
			size_spec    = {fixed(KNOB_D), fixed(KNOB_D)},
			float_anchor = .Parent_Top_Left,
			float_offset = {knob_x, PAD - track_border_w},
			style        = {bg_color = knob_c, corner_radii = {KNOB_D * 0.5, KNOB_D * 0.5, KNOB_D * 0.5, KNOB_D * 0.5}},
		}, loc)
		core.pop_box(cx)
	}
	if text != "" {
		core.leaf(cx, {
			flags     = {.Draw_Text, .Text_Optical_Center},
			size_spec = {text_size(), text_size()},
			style     = {
				text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				font_size_dip = the.metrics.font_body,
			},
			text      = text,
		}, loc)
		core.a11y_annotate(cx, .None, "", "")
	}
	if opts.tip != "" {
		core.box_tooltip(cx, row_box.id, opts.tip, eff_disabled, loc)
	}
	core.rtl_mirror_children(cx, row_box)
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- search_input

Search_Opts :: struct {
	salt:        uintptr,
	width_dip:   f32,  // 0 = 220
	filled:      bool, // surface fill + 1px border (mygo's fields; border always drawn)
	height_dip:  f32,  // 0 = control_h
	placeholder: string,
	disabled:    bool,
	tip:         string,
}

// search_take_escape removes the first unmodified Escape chord so an enclosing
// popup or dialog cannot also dismiss on the same frame.
@(private)
search_take_escape :: proc(cx: ^Context) -> bool {
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != core.VK_ESCAPE || chord.mods != {} {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return true
	}
	return false
}

search_input :: proc(cx: ^Context, buf: []u8, buf_len: ^int, opts: Search_Opts = {}, loc := #caller_location) -> Response {
	if buf_len == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	w := opts.width_dip > 0 ? opts.width_dip : 220
	ph := opts.placeholder != "" ? opts.placeholder : tr(cx, "Search…")
	r: Response

	outer_flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if eff_disabled {
		outer_flags += {.Disabled}
	} else {
		outer_flags += {.Clickable}
	}
	h := opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h
	inner_h := max(f32(16), h - 2)
	outer := core.push_box(cx, {
		label       = "search-input",
		salt        = opts.salt,
		flags       = outer_flags,
		layout_axis = .Horizontal,
		size_spec   = {fixed(w), fixed(h)},
		padding     = {8, 0, 6, 0},
		gap         = 2,
		align       = .Center,
		cursor      = eff_disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Text,
		style       = {
			bg_color     = eff_disabled ? core.color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if outer == nil {
		return {}
	}
	core.a11y_annotate_id(cx, outer.id, .None, "", "")
	outer_r := core.response_of(cx, outer.id, eff_disabled)

	icon(cx, .Search, 14, the.colors.fg_muted, loc)
	clear_w := f32(buf_len^ > 0 ? 18 : 0)
	in_w := max(40, w - 34 - clear_w)
	input_was_consumed := cx.input.consumed
	r = text_input_buf(cx, buf, buf_len, {
		salt           = opts.salt ~ 0x5EA1,
		width_dip      = in_w,
		height_dip     = inner_h,
		placeholder    = ph,
		disabled       = eff_disabled,
		borderless     = true,
		optical_center = true,
		tip            = opts.tip,
	}, loc)

	if !eff_disabled && !input_was_consumed && (outer_r.clicked || outer_r.pressed) && r.id != 0 {
		cx.win.focus_id = r.id
		r.focused = true
		cx.win.needs_redraw = true
	}

	if !input_was_consumed && !eff_disabled && r.id != 0 && cx.win.focus_id == r.id && buf_len^ > 0 && search_take_escape(cx) {
		buf_len^ = 0
		r.changed = true
		core.request_frame_in(cx, 1.0 / 120.0)
	}
	if r.changed {
		core.mark_state_dirty(cx)
	}

	clr_hovered := false
	if buf_len^ > 0 && !eff_disabled {
		base_clr_bg := core.color_mix(the.colors.surface, the.colors.fg, 0.10)
		clr := core.push_box(cx, {
			label       = "search-clear",
			salt        = opts.salt,
			flags       = {.Clickable, .Draw_Bg},
			layout_axis = .Horizontal,
			size_spec   = {fixed(16), fixed(16)},
			align       = .Center,
			justify     = .Center,
			cursor      = .Pointer,
			style       = {
				bg_color     = base_clr_bg,
				corner_radii = {999, 999, 999, 999},
			},
		}, loc)
		if clr != nil {
			clr_r := core.response_of(cx, clr.id, eff_disabled)
			clr_hovered = clr_r.hovered
			hover: f32 = 0
			if clr.state != nil {
				hover = clamp(clr.state.hot_t, 0, 1)
				clr.style.bg_color = core.color_mix(base_clr_bg, core.color_mix(the.colors.surface, the.colors.fg, 0.22), hover)
			}
			core.a11y_annotate_id(cx, clr.id, .Button, tr(cx, "Clear search"), "")
			core.leaf(cx, {
				icon      = .Close,
				flags     = {.Draw_Text},
				size_spec = {fixed(10), fixed(10)},
				style     = {text_color = (clr_r.hovered || hover > 0.5) ? the.colors.fg : the.colors.fg_muted},
			}, loc)
			if clr_r.clicked {
				buf_len^ = 0
				r.changed = true
				if r.id != 0 {
					cx.win.focus_id = r.id
				}
				core.mark_state_dirty(cx)
			}
			core.pop_box(cx)
		}
	}

	if !eff_disabled {
		if r.id != 0 && cx.win.focus_id == r.id {
			outer.style.border_color = the.colors.primary
		} else if outer_r.hovered || r.hovered || clr_hovered {
			outer.style.border_color = core.color_mix(the.colors.border, the.colors.fg, 0.25)
		}
	}
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- number_input

// Number_Input_State is caller-owned. While unfocused, the widget formats the
// value into buf; while focused, buf holds the user's text. `editing` is the
// focus latch used to detect a blur commit.
Number_Input_State :: struct {
	buf:     [64]u8,
	len:     int,
	editing: bool,
}

Number_Layout :: enum u8 {
	Inline   = 0, // legacy fused [ − | value | + ] stepper
	Trailing = 1, // MyGo layout: [ value ] [ − ] [ + ] with 4 DIP gap and standalone secondary buttons
}

Number_Opts :: struct {
	salt:       uintptr,
	width_dip:  f32, // 0 = 140 (.Inline) or 80 (.Trailing input field width)
	height_dip: f32, // 0 = control_h
	decimals:   int, // 0 = integer formatting, > 0 = fixed decimals
	suffix:     string,
	disabled:   bool,
	tip:        string,
	editable:   bool,
	state:      ^Number_Input_State,
	layout:     Number_Layout,
}

@(private)
number_trim_space :: proc(s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') {
		lo += 1
	}
	for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') {
		hi -= 1
	}
	return s[lo:hi]
}

@(private)
number_text :: proc(value: f64, decimals: int) -> string {
	return decimals > 0 ? fmt.tprintf("%.*f", decimals, value) : fmt.tprintf("%.0f", value)
}

@(private)
number_sync_buffer :: proc(st: ^Number_Input_State, value: f64, decimals: int) -> bool {
	if st == nil {
		return false
	}
	text := number_text(value, decimals)
	n := min(len(text), len(st.buf))
	changed := n != st.len || string(st.buf[:n]) != text[:n]
	copy(st.buf[:n], text[:n])
	st.len = n
	return changed
}

@(private)
number_suffix_width :: proc(cx: ^Context, suffix: string) -> f32 {
	if suffix == "" {
		return 0
	}
	the := cx.theme
	dpi := max(cx.dpi_scale, 0.01)
	if cx.fs == nil {
		return f32(len(suffix)) * the.metrics.font_body * 0.6 + 6
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	px := the.metrics.font_body * dpi
	return odui_shape.measure_text(fs, suffix, 0, px, dpi) / dpi + 6
}

@(private)
number_commit_buffer :: proc(cx: ^Context, value: ^f64, st: ^Number_Input_State, min_v, max_v: f64, decimals: int) -> bool {
	st.len = clamp(st.len, 0, len(st.buf))
	parsed, ok := strconv.parse_f64(string(st.buf[:st.len]))
	changed := false
	if ok && !math.is_nan(parsed) && !math.is_inf(parsed) {
		next := clamp(parsed, min_v, max_v)
		if next != value^ {
			value^ = next
			changed = true
		}
	}
	synced := number_sync_buffer(st, value^, decimals)
	if changed || synced {
		core.mark_state_dirty(cx)
		if cx.input.consumed {
			core.request_frame_in(cx, 1.0 / 120.0)
		}
	}
	return changed
}

@(private)
number_take_arrow :: proc(cx: ^Context) -> int {
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		dir := 0
		if chord.vk_code == core.VK_UP {
			dir = 1
		} else if chord.vk_code == core.VK_DOWN {
			dir = -1
		} else {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		return dir
	}
	return 0
}

@(private)
number_step_button :: proc(
	cx: ^Context,
	ic: Icon,
	a11y_name: string,
	salt: uintptr,
	inner_h: f32,
	radii: [4]f32,
	disabled: bool,
	loc: runtime.Source_Code_Location,
) -> Response {
	the := cx.theme
	flags := Box_Flags{.Clickable, .Draw_Bg}
	if disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	b := core.push_box(cx, {
		label       = "number-step",
		salt        = salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = {fixed(26), fixed(inner_h)},
		align       = .Center,
		justify     = .Center,
		cursor      = disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Pointer,
		style       = {
			bg_color     = {},
			corner_radii = radii,
		},
	}, loc)
	if b == nil {
		return {}
	}
	core.a11y_annotate_id(cx, b.id, .Button, a11y_name, "")
	r := core.response_of(cx, b.id, disabled)
	if !disabled && b.state != nil {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := core.color_mix([4]f32{}, the.colors.elevated, hover)
		c = core.color_mix(c, core.color_mix(the.colors.elevated, the.colors.fg, 0.08), active)
		b.style.bg_color = c
	}
	base_focus_ring(cx, b, the.colors.surface, !disabled)
	icon_color := disabled ? core.color_mix(the.colors.fg_muted, the.colors.surface, 0.45) : the.colors.fg
	core.leaf(cx, {
		icon      = ic,
		flags     = {.Draw_Text},
		size_spec = {fixed(12), fixed(12)},
		style     = {text_color = icon_color},
	}, loc)
	if !disabled && base_take_activate(cx, b.id) {
		r.clicked = true
	}
	core.pop_box(cx)
	return r
}

@(private)
number_trailing_button :: proc(
	cx: ^Context,
	glyph: string,
	a11y_name: string,
	salt: uintptr,
	btn_w, btn_h: f32,
	disabled: bool,
	loc: runtime.Source_Code_Location,
) -> Response {
	the := cx.theme
	flags := Box_Flags{.Clickable, .Draw_Bg, .Draw_Border, .Draw_Text, .Text_Optical_Center}
	if disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	bg := the.colors.surface
	border := the.colors.border
	fg := the.colors.fg
	if disabled {
		// Matches MyGo's 0.5 auto-dimming on disabled buttons.
		bg = {bg[0], bg[1], bg[2], bg[3] * 0.5}
		border = {border[0], border[1], border[2], border[3] * 0.5}
		fg = {fg[0], fg[1], fg[2], fg[3] * 0.5}
	}
	b := core.push_box(cx, {
		label       = "number-step",
		salt        = salt,
		flags       = flags,
		size_spec   = {fixed(btn_w), fixed(btn_h)},
		text_align  = .Center,
		text_valign = .Center,
		cursor      = disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Pointer,
		style       = {
			bg_color      = bg,
			border_color  = border,
			border_width  = 1,
			corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color    = fg,
			font_size_dip = the.metrics.font_body,
		},
		text        = glyph,
	}, loc)
	if b == nil {
		return {}
	}
	core.a11y_annotate_id(cx, b.id, .Button, a11y_name, "")
	r := core.response_of(cx, b.id, disabled)
	if !disabled && b.state != nil {
		hover := clamp(b.state.hot_t, 0, 1)
		active := clamp(b.state.active_t, 0, 1)
		c := core.color_mix(the.colors.surface, the.colors.elevated, hover)
		c = core.color_mix(c, core.color_mix(the.colors.elevated, the.colors.fg, 0.06), active)
		b.style.bg_color = c
	}
	base_focus_ring(cx, b, the.colors.surface, !disabled)
	if !disabled && base_take_activate(cx, b.id) {
		r.clicked = true
	}
	core.pop_box(cx)
	return r
}

@(private)
number_input_trailing :: proc(
	cx: ^Context,
	value: ^f64,
	min_v, max_v, st_val: f64,
	opts: Number_Opts,
	loc: runtime.Source_Code_Location,
) -> Response {
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	input_w := opts.width_dip > 0 ? opts.width_dip : 80 // MyGo t.Space(20)
	h := opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h
	inner_h := max(f32(16), h - 2)
	btn_h := max(f32(24), h - 4) // MyGo Padding(4, 8) vs TextInput Padding(6, 10)
	btn_w := f32(28)
	r: Response

	row := core.push_box(cx, {
		label       = "number-input",
		salt        = opts.salt,
		layout_axis = .Horizontal,
		size_spec   = {fit(), fixed(h)},
		gap         = the.metrics.space_xs, // 4 DIP = MyGo t.Space(1)
		align       = .Center,
	}, loc)
	if row == nil {
		return {}
	}
	r = core.response_of(cx, row.id, eff_disabled)

	editable := opts.editable && opts.state != nil
	field_bg := eff_disabled ? core.color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface
	field := core.push_box(cx, {
		label       = "number-field",
		salt        = opts.salt ~ 0xF1ED,
		flags       = {.Draw_Bg, .Draw_Border, .Clip},
		layout_axis = .Horizontal,
		size_spec   = {fixed(input_w), fixed(h)},
		padding     = {5, 1, 5, 1},
		gap         = 0,
		align       = .Center,
		style       = {
			bg_color     = field_bg,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	input_focused := false
	input_hovered := false
	if field != nil {
		if editable {
			st := opts.state
			st.len = clamp(st.len, 0, len(st.buf))
			if eff_disabled {
				st.editing = false
			}
			if eff_disabled || !st.editing {
				number_sync_buffer(st, value^, opts.decimals)
			}
			suffix_w := number_suffix_width(cx, opts.suffix)
			input_was_consumed := cx.input.consumed
			input := text_input_buf(cx, st.buf[:], &st.len, {
				salt           = opts.salt ~ 0xA11B,
				width_dip      = max(1, input_w - 10 - suffix_w),
				height_dip     = inner_h,
				borderless     = true,
				optical_center = true,
				disabled       = eff_disabled,
			}, loc)
			focused := input.focused
			input_focused = focused
			input_hovered = input.hovered
			if !eff_disabled && input.changed {
				trimmed := number_trim_space(string(st.buf[:clamp(st.len, 0, len(st.buf))]))
				if parsed, ok := strconv.parse_f64(trimmed); ok && !math.is_nan(parsed) && !math.is_inf(parsed) && parsed >= min_v && parsed <= max_v {
					if parsed != value^ {
						value^ = parsed
						r.changed = true
						core.mark_state_dirty(cx)
					}
				}
			}
			if !eff_disabled && focused && !input_was_consumed {
				if dir := number_take_arrow(cx); dir != 0 {
					trimmed := number_trim_space(string(st.buf[:clamp(st.len, 0, len(st.buf))]))
					if parsed, ok := strconv.parse_f64(trimmed); ok && !math.is_nan(parsed) && !math.is_inf(parsed) {
						value^ = clamp(parsed, min_v, max_v)
					}
					next := clamp(value^ + f64(dir) * st_val, min_v, max_v)
					if next != value^ {
						value^ = next
						r.changed = true
					}
					_ = number_sync_buffer(st, value^, opts.decimals)
					core.mark_state_dirty(cx)
					if !input.changed && !input.submitted && cx.input.text_len == 0 && cx.input.click_count == 0 {
						cx.input.consumed = false
					} else if cx.input.consumed {
						core.request_frame_in(cx, 1.0 / 120.0)
					}
				}
			}
			if !eff_disabled && (input.submitted || (st.editing && !focused)) {
				if number_commit_buffer(cx, value, st, min_v, max_v, opts.decimals) {
					r.changed = true
				}
			}
			st.editing = focused
			if !focused {
				number_sync_buffer(st, value^, opts.decimals)
			}
			core.a11y_annotate_id(cx, input.id, .Text_Field, opts.tip != "" ? opts.tip : tr(cx, "number"), string(st.buf[:st.len]))
			if opts.suffix != "" {
				_ = core.leaf(cx, {
					label       = "number-suffix",
					salt        = opts.salt ~ 0x5A11,
					flags       = {.Draw_Text, .Text_Optical_Center},
					size_spec   = {SIZE_FIT, SIZE_FILL},
					padding     = {2, 0, 4, 0},
					text_valign = .Center,
					style       = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body},
					text        = opts.suffix,
				}, loc)
				core.a11y_annotate(cx, .None, "", "")
			}
		} else {
			txt := opts.decimals > 0 ? fmt.tprintf("%.*f%s", opts.decimals, value^, opts.suffix) : fmt.tprintf("%.0f%s", value^, opts.suffix)
			core.leaf(cx, {
				flags       = {.Draw_Text, .Text_Optical_Center},
				size_spec   = {SIZE_FILL, SIZE_FILL},
				padding     = {4, 0, 4, 0},
				text_align  = .Start,
				text_valign = .Center,
				style       = {
					text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
					font_size_dip = the.metrics.font_body,
				},
				text        = txt,
			}, loc)
			core.a11y_annotate(cx, .None, "", "")
			core.a11y_annotate_id(cx, r.id, .Other, opts.tip != "" ? opts.tip : tr(cx, "number"), txt)
		}
		if !eff_disabled {
			field_hovered := input_hovered || (cx.input.mouse_pos_valid && core.box_pointer_contains(cx, field, cx.input.mouse_pos))
			if input_focused {
				field.style.border_color = the.colors.primary
			} else if field_hovered {
				field.style.border_color = core.color_mix(the.colors.border, the.colors.fg, 0.25)
			}
		}
		core.pop_box(cx)
	}

	dec_disabled := eff_disabled || value^ <= min_v
	dec := number_trailing_button(cx, "−", "-", opts.salt ~ 0xDEC1, btn_w, btn_h, dec_disabled, loc)
	inc_disabled := eff_disabled || value^ >= max_v
	inc := number_trailing_button(cx, "+", "+", opts.salt ~ 0x1BC1, btn_w, btn_h, inc_disabled, loc)

	stepped := false
	if dec.clicked {
		next := clamp(value^ - st_val, min_v, max_v)
		if next != value^ {
			value^ = next
			r.changed = true
			core.mark_state_dirty(cx)
			stepped = true
		}
	}
	if inc.clicked {
		next := clamp(value^ + st_val, min_v, max_v)
		if next != value^ {
			value^ = next
			r.changed = true
			core.mark_state_dirty(cx)
			stepped = true
		}
	}
	if stepped && editable {
		number_sync_buffer(opts.state, value^, opts.decimals)
	}
	if opts.tip != "" {
		core.box_tooltip(cx, r.id, opts.tip, eff_disabled, loc)
	}
	core.pop_box(cx)
	return r
}

number_input :: proc(
	cx: ^Context,
	value: ^f64,
	min_v, max_v, step: f64,
	opts: Number_Opts = {},
	loc := #caller_location,
) -> Response {
	if value == nil {
		return {}
	}
	st_val := step > 0 ? step : 1
	if opts.layout == .Trailing {
		return number_input_trailing(cx, value, min_v, max_v, st_val, opts, loc)
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	w := opts.width_dip > 0 ? opts.width_dip : 140
	h := opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h
	inner_h := max(f32(16), h - 2)
	inner_r := max(f32(0), the.metrics.radius_sm - 1)
	r: Response

	outer := core.push_box(cx, {
		label       = "number-input",
		salt        = opts.salt,
		flags       = {.Draw_Bg, .Draw_Border, .Clip},
		layout_axis = .Horizontal,
		size_spec   = {fixed(w), fixed(h)},
		padding     = {1, 1, 1, 1},
		gap         = 0,
		align       = .Center,
		style       = {
			bg_color     = eff_disabled ? core.color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if outer == nil {
		return {}
	}
	r = core.response_of(cx, outer.id, eff_disabled)

	dec_disabled := eff_disabled || value^ <= min_v
	dec := number_step_button(cx, .Minus, "-", opts.salt ~ 0xDEC1, inner_h, {inner_r, 0, 0, inner_r}, dec_disabled, loc)
	div_c := core.color_mix(the.colors.border, the.colors.surface, 0.35)
	core.leaf(cx, {
		flags     = {.Draw_Bg},
		size_spec = {fixed(1), fixed(inner_h)},
		style     = {bg_color = div_c},
	}, loc)

	editable := opts.editable && opts.state != nil
	input_focused := false
	input_hovered := false
	if editable {
		st := opts.state
		st.len = clamp(st.len, 0, len(st.buf))
		if eff_disabled {
			st.editing = false
		}
		if eff_disabled || !st.editing {
			number_sync_buffer(st, value^, opts.decimals)
		}
		suffix_w := number_suffix_width(cx, opts.suffix)
		input_was_consumed := cx.input.consumed
		input := text_input_buf(cx, st.buf[:], &st.len, {
			salt           = opts.salt ~ 0xA11B,
			width_dip      = max(1, w - 56 - suffix_w),
			height_dip     = inner_h,
			borderless     = true,
			optical_center = true,
			disabled       = eff_disabled,
		}, loc)
		focused := input.focused
		input_focused = focused
		input_hovered = input.hovered
		if !eff_disabled && focused && !input_was_consumed {
			if dir := number_take_arrow(cx); dir != 0 {
				if parsed, ok := strconv.parse_f64(string(st.buf[:st.len])); ok && !math.is_nan(parsed) && !math.is_inf(parsed) {
					value^ = clamp(parsed, min_v, max_v)
				}
				next := clamp(value^ + f64(dir) * st_val, min_v, max_v)
				if next != value^ {
					value^ = next
					r.changed = true
				}
				_ = number_sync_buffer(st, value^, opts.decimals)
				core.mark_state_dirty(cx)
				// text_input_buf unconditionally marks input.consumed while focused;
				// if it made no edits of its own, allow frame.odin's same-frame rebuild
				// pass so dec/inc bounds, the field text, and earlier siblings update now.
				if !input.changed && !input.submitted && cx.input.text_len == 0 && cx.input.click_count == 0 {
					cx.input.consumed = false
				} else if cx.input.consumed {
					core.request_frame_in(cx, 1.0 / 120.0)
				}
			}
		}
		if !eff_disabled && (input.submitted || (st.editing && !focused)) {
			if number_commit_buffer(cx, value, st, min_v, max_v, opts.decimals) {
				r.changed = true
			}
		}
		st.editing = focused
		if !focused {
			number_sync_buffer(st, value^, opts.decimals)
		}
		core.a11y_annotate_id(cx, input.id, .Text_Field, opts.tip != "" ? opts.tip : tr(cx, "number"), string(st.buf[:st.len]))
		if opts.suffix != "" {
			_ = core.leaf(cx, {
				label       = "number-suffix",
				salt        = opts.salt ~ 0x5A11,
				flags       = {.Draw_Text, .Text_Optical_Center},
				size_spec   = {SIZE_FIT, SIZE_FILL},
				padding     = {2, 0, 4, 0},
				text_valign = .Center,
				style       = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body},
				text        = opts.suffix,
			}, loc)
			core.a11y_annotate(cx, .None, "", "")
		}
	} else {
		txt := opts.decimals > 0 ? fmt.tprintf("%.*f%s", opts.decimals, value^, opts.suffix) : fmt.tprintf("%.0f%s", value^, opts.suffix)
		core.leaf(cx, {
			flags       = {.Draw_Text, .Text_Optical_Center},
			size_spec   = {SIZE_FILL, SIZE_FILL},
			text_align  = .Center,
			text_valign = .Center,
			style       = {
				text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				font_size_dip = the.metrics.font_body,
			},
			text        = txt,
		}, loc)
		core.a11y_annotate(cx, .None, "", "")
		core.a11y_annotate_id(cx, r.id, .Other, opts.tip != "" ? opts.tip : tr(cx, "number"), txt)
	}

	core.leaf(cx, {
		flags     = {.Draw_Bg},
		size_spec = {fixed(1), fixed(inner_h)},
		style     = {bg_color = div_c},
	}, loc)
	inc_disabled := eff_disabled || value^ >= max_v
	inc := number_step_button(cx, .Plus, "+", opts.salt ~ 0x1BC1, inner_h, {0, inner_r, inner_r, 0}, inc_disabled, loc)
	stepped := false
	if dec.clicked {
		next := clamp(value^ - st_val, min_v, max_v)
		if next != value^ {
			value^ = next
			r.changed = true
			core.mark_state_dirty(cx)
			stepped = true
		}
	}
	if inc.clicked {
		next := clamp(value^ + st_val, min_v, max_v)
		if next != value^ {
			value^ = next
			r.changed = true
			core.mark_state_dirty(cx)
			stepped = true
		}
	}
	if stepped && editable {
		number_sync_buffer(opts.state, value^, opts.decimals)
	}
	if !eff_disabled {
		outer_hovered := dec.hovered || inc.hovered || input_hovered || (cx.input.mouse_pos_valid && core.box_pointer_contains(cx, outer, cx.input.mouse_pos))
		if input_focused {
			outer.style.border_color = the.colors.primary
		} else if outer_hovered {
			outer.style.border_color = core.color_mix(the.colors.border, the.colors.fg, 0.25)
		}
	}
	if opts.tip != "" {
		core.box_tooltip(cx, r.id, opts.tip, eff_disabled, loc)
	}
	core.pop_box(cx)
	return r
}

// ---------------------------------------------------------------- split_pane

Split_Opts :: struct {
	salt:        uintptr,
	vertical:    bool,         // false (default) = left/right; true = top/bottom
	min_first:   f32,          // DIP, default 80
	min_second:  f32,          // DIP, default 80
	handle_dip:  f32,          // DIP, default 6
	size:        [2]Size_Spec, // zero defaults to {SIZE_FILL, SIZE_FILL}
	px_mode:     bool,         // true (or ratio^ > 1.0): treat ratio^ as first pane DIP extent
	reset_value: f32,          // double-click on handle resets ratio^ to this when > 0
	border:      [4]f32,       // optional outer border (alpha > 0 enables .Draw_Border)
	radius:      Maybe(f32),   // optional outer corner radius
	// Caller-owned drag grab offset (DIP between pointer and divider). Pass a
	// `^f32` kept beside `ratio` so a drag keeps its grab offset instead of
	// snapping the divider under the pointer; 0 = not dragging.
	grab:        ^f32,
}

Split_Frame :: struct {
	axis:        Axis2,
	ratio:       ^f32,
	min_first:   f32,
	min_second:  f32,
	handle_dip:  f32,
	total_dip:   f32,
	origin_px:   f32,
	salt:        uintptr,
	px_mode:     bool,
	reset_value: f32,
	// Grab offset of the live drag, in DIP, owned by the caller's state so it
	// survives the frame: the divider keeps where it was grabbed instead of
	// snapping under the pointer. The caller passes the same state to
	// `split_handle`; a zero grab_dip means "not grabbed yet".
	grab:        ^f32,
}

@(require_results, deferred_in_out=end_split)
split :: proc(cx: ^Context, ratio: ^f32, opts: Split_Opts = {}, loc := #caller_location) -> (sp: Split_Frame, ok: bool) {
	if ratio == nil {
		return {}, false
	}
	axis := opts.vertical ? Axis2.Vertical : Axis2.Horizontal
	flags := Box_Flags{.Clip}
	if opts.border[3] > 0 {
		flags += {.Draw_Border}
	}
	rad := opts.radius.? or_else 0
	b := core.push_box(cx, {
		label       = "split",
		salt        = opts.salt,
		layout_axis = axis,
		size_spec   = resolve_size(opts.size, {SIZE_FILL, SIZE_FILL}),
		flags       = flags,
		style       = {
			border_color = opts.border,
			border_width = opts.border[3] > 0 ? 1 : 0,
			corner_radii = {rad, rad, rad, rad},
		},
	}, loc)
	if b == nil {
		return {}, false
	}
	ax := int(axis)
	prev := core.box_prev_rect(cx, b.id)
	dpi := max(cx.dpi_scale, 0.01)
	total_px := prev[ax + 2] - prev[ax]
	total_dip := total_px > 0 ? total_px / dpi : f32(cx.win.physical_size[ax]) / dpi
	is_px := opts.px_mode || ratio^ > 1.0
	sp = Split_Frame{
		axis        = axis,
		ratio       = ratio,
		min_first   = opts.min_first > 0 ? opts.min_first : 80,
		min_second  = opts.min_second > 0 ? opts.min_second : 80,
		handle_dip  = opts.handle_dip > 0 ? opts.handle_dip : 6,
		total_dip   = max(total_dip, 1),
		origin_px   = prev[ax],
		salt        = opts.salt,
		px_mode     = is_px,
		reset_value = opts.reset_value,
		grab        = opts.grab,
	}
	if is_px {
		avail := max(0, sp.total_dip - sp.handle_dip)
		lo := min(sp.min_first, avail)
		hi := max(lo, avail - sp.min_second)
		ratio^ = clamp(ratio^, lo, hi)
	} else {
		ratio^ = clamp(ratio^, 0.05, 0.95)
	}
	return sp, true
}

end_split :: proc(cx: ^Context, ratio: ^f32, opts: Split_Opts, loc: runtime.Source_Code_Location, sp: Split_Frame, ok: bool) {
	if ok {
		core.pop_box(cx)
	}
}

@(require_results, deferred_in_out=end_split_pane)
split_first :: proc(cx: ^Context, sp: Split_Frame, loc := #caller_location) -> bool {
	avail := max(0, sp.total_dip - sp.handle_dip)
	lo := min(sp.min_first, avail)
	hi := max(lo, avail - sp.min_second)
	w := sp.px_mode ? clamp(sp.ratio^, lo, hi) : clamp(avail * sp.ratio^, lo, hi)
	spec := sp.axis == .Horizontal ? [2]Size_Spec{fixed(w), SIZE_FILL} : [2]Size_Spec{SIZE_FILL, fixed(w)}
	b := core.push_box(cx, {
		label       = "split-first",
		salt        = sp.salt,
		layout_axis = .Vertical,
		size_spec   = spec,
		flags       = {.Clip},
	}, loc)
	return b != nil
}

@(require_results, deferred_in_out=end_split_pane)
split_second :: proc(cx: ^Context, sp: Split_Frame, loc := #caller_location) -> bool {
	b := core.push_box(cx, {
		label       = "split-second",
		salt        = sp.salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_FILL, SIZE_FILL},
		flags       = {.Clip},
	}, loc)
	return b != nil
}

end_split_pane :: proc(cx: ^Context, sp: Split_Frame, loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.pop_box(cx)
	}
}

split_handle :: proc(cx: ^Context, sp: Split_Frame, loc := #caller_location) -> Response {
	the := cx.theme
	eff_disabled := core.is_disabled(cx)
	// MyGo's grip is Space(1.5) = 6 DIP wide, centered on the divider and
	// overlaying both panes; the layout seam stays `handle_dip` wide. The box
	// itself is `grip` wide (so hit-testing, hover and double-click span it),
	// shifted back half the surplus so the seam stays centered on the panes'
	// edge; the hairline is drawn centered inside it.
	grip := max(sp.handle_dip, 6)
	over := -(grip - sp.handle_dip) * 0.5 // shift back so the seam stays centered
	spec := sp.axis == .Horizontal ? [2]Size_Spec{fixed(grip), SIZE_FILL} : [2]Size_Spec{SIZE_FILL, fixed(grip)}
	flags := Box_Flags{.Clickable}
	if eff_disabled {
		flags += {.Disabled}
	} else {
		flags += {.Focusable}
	}
	h := core.push_box(cx, {
		label       = "split-handle",
		salt        = sp.salt,
		flags       = flags,
		layout_axis = sp.axis == .Horizontal ? .Horizontal : .Vertical,
		size_spec   = spec,
		align       = .Center,
		justify     = .Center,
		translate   = sp.axis == .Horizontal ? {over, 0} : {0, over},
	}, loc)
	if h == nil {
		return {}
	}
	r := core.response_of(cx, h.id, eff_disabled)
	kb_focused := !eff_disabled && cx.win.focus_id == h.id && cx.win.focus_via_keyboard
	line_color := the.colors.border
	if !eff_disabled && (r.hovered || r.pressed || kb_focused) {
		if r.hovered || r.pressed {
			core.request_cursor(cx, sp.axis == .Horizontal ? .Resize_EW : .Resize_NS)
		}
		line_color = the.colors.primary
	}
	line_spec := sp.axis == .Horizontal ? [2]Size_Spec{fixed(1), SIZE_FILL} : [2]Size_Spec{SIZE_FILL, fixed(1)}
	core.leaf(cx, {
		label     = "split-hairline",
		salt      = sp.salt,
		flags     = {.Draw_Bg},
		size_spec = line_spec,
		style     = {bg_color = line_color},
	}, loc)

	avail := max(1, sp.total_dip - sp.handle_dip)
	lo := min(sp.min_first, avail)
	hi := max(lo, avail - sp.min_second)
	rtl_horiz := sp.axis == .Horizontal && core.is_rtl(cx)

	if !eff_disabled && !cx.input.consumed && r.double_clicked && sp.reset_value > 0 {
		next := sp.px_mode ? clamp(sp.reset_value, lo, hi) : clamp(sp.reset_value, 0.05, 0.95)
		if next != sp.ratio^ {
			sp.ratio^ = next
			r.changed = true
			core.mark_state_dirty(cx)
		}
	} else if !eff_disabled && !cx.input.consumed && r.pressed {
		ax := int(sp.axis)
		dpi := max(cx.dpi_scale, 0.01)
		local_dip := (cx.input.mouse_pos[ax] - sp.origin_px) / dpi
		pos_dip := rtl_horiz ? (sp.total_dip - local_dip - sp.handle_dip * 0.5) : (local_dip - sp.handle_dip * 0.5)
		// Keep the grab offset across the whole drag: the divider tracks the
		// pointer relative to where it was grabbed instead of snapping under
		// the cursor (which jittered, the handle being only `handle_dip`
		// wide). The offset lives in the caller's state; the release clears it.
		if sp.grab != nil {
			if sp.grab^ == 0 {
				g := pos_dip - (sp.px_mode ? sp.ratio^ : sp.ratio^ * avail)
				// 0 is the "not grabbed" sentinel; keep a zero offset
				// distinguishable so a press dead on the divider still drags.
				sp.grab^ = g != 0 ? g : 0.0001
			}
			pos_dip = rtl_horiz ? (pos_dip + sp.grab^) : (pos_dip - sp.grab^)
		}
		clamped := clamp(pos_dip, lo, hi)
		next := sp.px_mode ? clamped : clamp(clamped / avail, 0.05, 0.95)
		if next != sp.ratio^ {
			sp.ratio^ = next
			r.changed = true
			core.mark_state_dirty(cx)
		}
	} else {
		// A release (or any non-press frame) ends the drag.
		if sp.grab != nil && sp.grab^ != 0 {
			sp.grab^ = 0
		}
	}
	if !eff_disabled && !cx.input.consumed && cx.win.focus_id == h.id {
		for i in 0 ..< cx.input.key_count {
			chord := cx.input.key_chords[i]
			if .Ctrl in chord.mods || .Alt in chord.mods || .Super in chord.mods {
				continue
			}
			dir := 0
			if sp.axis == .Horizontal {
				if chord.vk_code == core.VK_LEFT {
					dir = rtl_horiz ? 1 : -1
				} else if chord.vk_code == core.VK_RIGHT {
					dir = rtl_horiz ? -1 : 1
				}
			} else {
				if chord.vk_code == core.VK_UP {
					dir = -1
				} else if chord.vk_code == core.VK_DOWN {
					dir = 1
				}
			}
			if dir == 0 {
				continue
			}
			for j in i + 1 ..< cx.input.key_count {
				cx.input.key_chords[j - 1] = cx.input.key_chords[j]
			}
			cx.input.key_count -= 1
			cx.input.consumed = true
			step := sp.px_mode ? (.Shift in chord.mods ? f32(40) : f32(16)) : (.Shift in chord.mods ? f32(0.10) : f32(0.05))
			next := sp.px_mode ? clamp(sp.ratio^ + f32(dir) * step, lo, hi) : clamp(sp.ratio^ + f32(dir) * step, 0.05, 0.95)
			if next != sp.ratio^ {
				sp.ratio^ = next
				r.changed = true
				core.mark_state_dirty(cx)
			}
			break
		}
	}

	val_str := sp.px_mode ? fmt.tprintf("%.0fpx", sp.ratio^) : fmt.tprintf("%.0f%%", sp.ratio^ * 100)
	core.a11y_annotate_id(cx, h.id, .Slider, tr(cx, "split-handle"), val_str)
	core.pop_box(cx)
	return r
}
