package odui_core

// §21 (M16): date input — a padded YYYY-MM-DD (or locale-formatted) field with
// a trailing calendar glyph that opens an anchored calendar popup.
//
// Pressing the field (or Enter/Space while focused) toggles the caller-owned
// `open` flag. While open, a *popup*-layer calendar (popup_begin / popup_end,
// the §20 `calendar` widget) is anchored under the field, so the page never
// reflows and Escape or an outside press dismisses it. Day cells and month
// chevrons come from `calendar`: a picked day is written into the state (and
// closes the panel), and the chevrons are copied back into `st.year`/`st.month`
// so the field's text follows the visible month.
//
// The state is normalized on entry (month 1..12, day within that month) like
// `time_input` clamps its fields; nothing allocates per frame.

import "core:fmt"
import "core:strings"
import odui_base "odui:base"
import odui_i18n "odui:i18n"

date_input_default_width :: f32(180)

// Date_Input_Format chooses how the date field formats the selected date.
// .ISO is the zero default ("2026-03-05"); .Locale formats a numeric short
// date matching the context's locale (e.g. "12/10/1815" for en-US).
Date_Input_Format :: enum u8 {
	ISO = 0,
	Locale,
}

// Date_Input_State is the caller-owned date and open flag. `month` is 1..12,
// `day` is 1..31 (clamped to the month's length on entry).
Date_Input_State :: struct {
	year, month, day: int,
	open:             bool,
}

// Date_Input_Options configures date_input. `salt` distinguishes two fields
// under one parent.
Date_Input_Options :: struct {
	width_dip: f32,               // 0 = 180 (ignored when fill == true)
	fill:      bool,              // true = grow to fill parent width
	format:    Date_Input_Format, // .ISO (default "YYYY-MM-DD") or .Locale ("12/10/1815")
	disabled:  bool,
	tip:       string,
	salt:      uintptr,
}

// Date_Input_Result reports one frame: `changed` on a day pick that moved the
// day, `opened` on the frame the calendar opens, `clicked_day` as the picked
// day (-1 = none).
Date_Input_Result :: struct {
	changed:     bool,
	opened:      bool,
	clicked_day: int,
}

@(private)
date_input_format_text :: proc(cx: ^Context, format: Date_Input_Format, year, month, day: int) -> string {
	if format == .Locale {
		tag := ""
		if cx != nil {
			tag = cx.locale
			if tag == "" && cx.app != nil {
				tag = cx.app.locale
			}
		}
		loc := odui_i18n.locale_for(tag)
		pat := loc != nil ? loc.date_short_pattern : ""
		switch {
		case strings.has_prefix(pat, "{Y}"):
			return fmt.tprintf("%04d/%d/%d", year, month, day)
		case strings.has_prefix(pat, "{Do}."):
			return fmt.tprintf("%d.%d.%04d", day, month, year)
		case strings.has_prefix(pat, "{Do}/"):
			return fmt.tprintf("%d/%d/%04d", day, month, year)
		case:
			return fmt.tprintf("%d/%d/%04d", month, day, year)
		}
	}
	return fmt.tprintf("%04d-%02d-%02d", year, month, day)
}

@(private)
date_input_take_activate :: proc(cx: ^Context, id: Box_ID) -> bool {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} || (chord.vk_code != VK_RETURN && chord.vk_code != VK_SPACE) {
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

// date_input draws the field (formatted date + trailing calendar glyph) and its
// calendar popup. Clicking or pressing Enter/Space toggles the calendar;
// picking a day writes `st.day` and closes the panel; « / » move
// `st.year`/`st.month` and keep the panel open; Escape closes without a pick.
date_input :: proc(
	cx: ^Context,
	st: ^Date_Input_State,
	opts: Date_Input_Options = {},
	loc := #caller_location,
) -> (res: Date_Input_Result) {
	the := cx.theme
	res.clicked_day = -1
	if st == nil {
		return
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	width := opts.width_dip > 0 ? opts.width_dip : date_input_default_width
	year := st.year
	month := clamp(st.month, 1, 12)
	day := clamp(st.day, 1, calendar_days_in_month(year, month))
	st.month = month
	st.day = day

	date_text := date_input_format_text(cx, opts.format, year, month, day)

	flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if eff_disabled {
		flags += {.Disabled}
	} else {
		flags += {.Clickable, .Focusable}
	}

	field := push_box(cx, {
		label       = "date-input-field",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = {opts.fill ? SIZE_GROW : size_fixed(width), size_fixed(the.metrics.control_h)},
		padding     = {8, 0, 8, 0},
		gap         = 8,
		align       = .Center,
		justify     = .Space_Between,
		cursor      = eff_disabled ? .Not_Allowed : .Pointer,
		style       = {
			bg_color     = eff_disabled ? color_mix(the.colors.bg, the.colors.surface, 0.5) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)

	field_id := field != nil ? field.id : 0
	if field != nil {
		// Single-line date text optically centered alongside the trailing calendar icon.
		_ = leaf(cx, {
			label       = "date-input-text",
			flags       = {.Draw_Text, .Text_Optical_Center},
			size_spec   = {SIZE_GROW, size_text()},
			text_align  = .Start,
			text_valign = .Center,
			style       = {
				text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				font_size_dip = the.metrics.font_body,
				font_features = {.Tabular_Numbers},
			},
			text        = date_text,
		}, loc)
		a11y_annotate(cx, .None, "", "")

		// Trailing calendar page icon (pure box strokes: zero glyph primitives,
		// zero floating slots, crisp across DPI scales).
		icon_color := eff_disabled ? color_mix(the.colors.fg_muted, the.colors.surface, 0.45) : the.colors.fg_muted
		if icon_wrap := push_box(cx, {
			label       = "date-input-icon",
			layout_axis = .Vertical,
			size_spec   = {size_fixed(14), size_fixed(14)},
			padding     = {1, 2, 1, 1},
		}, loc); icon_wrap != nil {
			if page := push_box(cx, {
				label       = "date-input-icon-page",
				layout_axis = .Vertical,
				flags       = {.Draw_Border},
				size_spec   = {SIZE_GROW, SIZE_GROW},
				padding     = {0, 2, 0, 0},
				style       = {
					border_color = icon_color,
					border_width = 1.2,
					corner_radii = {2, 2, 2, 2},
				},
			}, loc); page != nil {
				_ = leaf(cx, {
					flags     = {.Draw_Bg},
					size_spec = {SIZE_GROW, size_fixed(1.2)},
					style     = {bg_color = icon_color},
				}, loc)
				pop_box(cx)
			}
			pop_box(cx)
		}

		rtl_mirror_children(cx, field)
		a11y_annotate_id(cx, field.id, .Button, opts.tip, date_text)
	}

	// A second press (or Enter/Space when focused) closes the panel; the closing
	// frame still builds one popup pass so popup_end restores the saved focus.
	closing := false
	activated := field != nil && !eff_disabled && (was_clicked(cx, field.id) > 0 || date_input_take_activate(cx, field.id))
	if activated {
		cx.win.focus_id = field.id
		if st.open {
			st.open = false
			closing = true
		} else {
			st.open = true
			res.opened = true
		}
		mark_state_dirty(cx)
	}

	if field != nil {
		if !eff_disabled {
			bg := the.colors.surface
			border := the.colors.border
			border_w: f32 = 1
			if field.state != nil {
				hover := clamp(field.state.hot_t, 0, 1)
				active := clamp(field.state.active_t, 0, 1)
				if hover > 0 {
					bg = color_mix(bg, the.colors.elevated, hover)
					border = color_mix(border, the.colors.fg, 0.25 * hover)
				}
				if active > 0 {
					bg = color_mix(bg, color_mix(the.colors.elevated, the.colors.fg, 0.06), active)
				}
			}
			if st.open || cx.win.focus_id == field.id {
				border = the.colors.primary
				if cx.win.focus_id == field.id && cx.win.focus_via_keyboard {
					border = focus_ring_color(the, bg)
					border_w = 2
				}
			}
			field.style.bg_color = bg
			field.style.border_color = border
			field.style.border_width = odui_base.dip_to_px(border_w, cx.dpi_scale)
		}
		if opts.tip != "" {
			box_tooltip(cx, field.id, opts.tip, eff_disabled, loc)
		}
		pop_box(cx)
	}

	if st.open || closing {
		anchor := box_prev_rect(cx, field_id)
		f := popup_begin(cx, anchor, .Rect_Below, {0, 4}, .Popup, .None, true, true, {}, opts.salt, loc)
		if f.id == 0 {
			st.open = false
			return
		}
		if closing {
			f.open = false
		}
		if !f.open {
			st.open = false // dismissed by Escape or an outside press
		}

		cal := Calendar_State{year = st.year, month = st.month, selected_day = st.day}
		cres := calendar(cx, &cal, {salt = opts.salt}, loc)
		// The chevrons write the visible month; a pick would too, but it closes
		// the panel right after.
		st.year = cal.year
		st.month = cal.month
		if cres.clicked_day >= 0 {
			res.clicked_day = cres.clicked_day
			if st.day != cres.clicked_day {
				st.day = cres.clicked_day
				res.changed = true
			}
			f.open = false
			st.open = false
			mark_state_dirty(cx)
		}
		popup_end(cx, f)
	}
	return
}
