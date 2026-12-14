package odui_core

// §20 (M15): date and time entry — a month calendar and a wall-clock stepper.
// Both are pure Box compositions over the M8 widgets: no new primitive kinds, no
// heap allocation inside a frame, caller-owned state. The calendar owns its date
// arithmetic (Howard Hinnant's civil-days pair) so it never touches core:time or
// the OS clock and tests stay deterministic.

import "core:fmt"
import odui_base "odui:base"

// ---------------------------------------------------------------- civil dates

// calendar_days_from_civil is Hinnant's days_from_civil: the day count since
// 1970-01-01 for a proleptic Gregorian date. `month` is 1..12, `day` 1..31;
// out-of-range months are normalized by the era math, so callers pass valid
// dates only.
@(private)
calendar_days_from_civil :: proc(year, month, day: int) -> i64 {
	y := i64(year)
	m := i64(month)
	if m <= 2 {
		y -= 1
	}
	era := (y >= 0 ? y : y - 399) / 400
	yoe := y - era * 400 // [0, 399]
	doy := (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + i64(day) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

// calendar_civil_from_days is the inverse of calendar_days_from_civil. Kept
// private and pair-tested by the calendar tests through the public alignment
// they drive; embedders never need it.
@(private)
calendar_civil_from_days :: proc(days: i64) -> (year, month, day: int) {
	z := days + 719468
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097 // [0, 146096]
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y := yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d := doy - (153 * mp + 2) / 5 + 1
	m := mp + (mp < 10 ? 3 : -9)
	return int(y + (m <= 2 ? 1 : 0)), int(m), int(d)
}

// calendar_days_in_month counts the days of `month` (1..12) in `year`.
@(private)
calendar_days_in_month :: proc(year, month: int) -> int {
	switch month {
	case 1, 3, 5, 7, 8, 10, 12:
		return 31
	case 4, 6, 9, 11:
		return 30
	case 2:
		leap := year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
		return leap ? 29 : 28
	}
	return 0
}

// calendar_weekday is the week day of a date, 0 = Sunday. 1970-01-01 was a
// Thursday, which is index 4 in that ordering.
@(private)
calendar_weekday :: proc(year, month, day: int) -> int {
	w := (calendar_days_from_civil(year, month, day) + 4) % 7
	if w < 0 {
		w += 7
	}
	return int(w)
}

// ---------------------------------------------------------------- calendar

calendar_default_width :: f32(248)
calendar_flat_width :: f32(224)
calendar_default_cell_h :: f32(28)

calendar_month_names := [12]string{
	"January", "February", "March", "April", "May", "June",
	"July", "August", "September", "October", "November", "December",
}

calendar_weekdays_sun := [7]string{"Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"}
calendar_weekdays_mon := [7]string{"Mo", "Tu", "We", "Th", "Fr", "Sa", "Su"}

// Calendar_State is the caller-owned selection. `selected_day` 0 means no day
// is selected; `month` is kept in 1..12 and `year` is the Gregorian year.
Calendar_State :: struct {
	year:         int, // e.g. 2026
	month:        int, // 1..12
	selected_day: int, // 0 = none
}

// Calendar_Options configures calendar. A non-zero salt distinguishes two
// calendars under one parent; the day cells use the day number itself as their
// business-key salt.
Calendar_Options :: struct {
	width_dip:    f32, // 0 = 248 (224 when flat)
	cell_dip:     f32, // day cell height, 0 = 28
	monday_first: bool, // header order
	today_day:    int, // highlight, 0 = none
	month_names:  []string, // 12 entries; empty = English Jan..Dec
	flat:         bool, // no surface or border (mygo's calendar)
	browse:       bool, // browse months/cursor without mutating st until a day is chosen (mygo's Calendar.Browse)
	disabled:     bool,
	salt:         uintptr,
}

// Calendar_Result reports the frame's interaction. On the optional rebuild pass
// the framework marks input consumed, so latched flags are the caller's job:
// `month_changed` and `changed` are true only on the pass that mutated state.
Calendar_Result :: struct {
	clicked_day:   int, // 1..31 or -1
	month_changed: bool,
	changed:       bool, // selected_day changed
}

@(private)
calendar_take_key :: proc(cx: ^Context, id: Box_ID) -> (vk: u16, ok: bool) {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return 0, false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		switch chord.vk_code {
		case VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN, VK_PRIOR, VK_NEXT, VK_HOME, VK_END, VK_RETURN, VK_SPACE:
			for j in i + 1 ..< cx.input.key_count {
				cx.input.key_chords[j - 1] = cx.input.key_chords[j]
			}
			cx.input.key_count -= 1
			cx.input.consumed = true
			return chord.vk_code, true
		}
	}
	return 0, false
}

// calendar draws a month grid: « / » month buttons, the month and year caption,
// a weekday header, then six week rows of seven cells. Leading/trailing days
// from adjacent months render in muted ink and navigate when clicked. Month
// buttons wrap across years (January « -> December of year-1, December » ->
// January of year+1) and keep `st.month` in 1..12.
calendar :: proc(cx: ^Context, st: ^Calendar_State, opts: Calendar_Options = {}, loc := #caller_location) -> (res: Calendar_Result) {
	the := cx.theme
	res.clicked_day = -1
	if st == nil {
		return
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	default_w := opts.flat ? calendar_flat_width : calendar_default_width
	width := opts.width_dip > 0 ? opts.width_dip : default_w
	cell_h := opts.cell_dip > 0 ? opts.cell_dip : calendar_default_cell_h
	month := clamp(st.month, 1, 12)
	year := st.year
	nav_flags := Box_Flags{.Clickable, .Draw_Bg, .Draw_Border}
	cell_flags := Box_Flags{.Clickable, .Draw_Text, .Text_Optical_Center}
	outer_flags: Box_Flags
	outer_pad := [4]f32{8, 8, 8, 8}
	if opts.flat {
		outer_pad = {}
	} else {
		outer_flags += {.Draw_Bg, .Draw_Border}
	}
	if eff_disabled {
		nav_flags += {.Disabled}
		cell_flags += {.Disabled}
		outer_flags += {.Disabled}
	} else {
		outer_flags += {.Clickable, .Focusable}
	}

	outer := push_box(cx, {
		label       = "calendar",
		salt        = opts.salt,
		flags       = outer_flags,
		layout_axis = .Vertical,
		size_spec   = {size_fixed(width), size_children()},
		padding     = outer_pad,
		gap         = 2,
		style       = {
			bg_color     = opts.flat ? [4]f32{} : the.colors.bg,
			border_color = opts.flat ? [4]f32{} : the.colors.border,
			border_width = opts.flat ? 0 : 1,
			corner_radii = opts.flat ? [4]f32{} : [4]f32{the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
		},
	}, loc)
	if outer == nil {
		return
	}

	// Browse mode (matching MyGo's Calendar.Browse): keeps an independent view
	// month + keyboard cursor in box_cache so paging months or moving with arrow
	// keys does not mutate `st` or fire `changed` until a day is explicitly
	// chosen via click, Enter, or Space.
	chosen_year := st.year
	chosen_month := clamp(st.month, 1, 12)
	chosen_day := st.selected_day
	cursor_day := chosen_day
	if opts.browse && outer.state != nil {
		chosen_key := f32(calendar_days_from_civil(chosen_year, chosen_month, max(chosen_day, 1)))
		fresh := outer.state.prev_built == 0 || outer.state.prev_built < cx.win.frame_index
		if fresh || outer.state.custom_f32[1] != chosen_key || outer.state.row_cursor == 0 {
			year = chosen_year
			month = chosen_month
			dim0 := calendar_days_in_month(year, month)
			cursor_day = (chosen_day >= 1 && chosen_day <= dim0) ? chosen_day : ((opts.today_day >= 1 && opts.today_day <= dim0) ? opts.today_day : 1)
			outer.state.row_cursor = year * 12 + (month - 1)
			outer.state.custom_f32[0] = f32(cursor_day)
			outer.state.custom_f32[1] = chosen_key
		} else {
			ym := outer.state.row_cursor
			year = ym / 12
			month = (ym % 12) + 1
			if month < 1 {
				month += 12
				year -= 1
			}
			dim0 := calendar_days_in_month(year, month)
			cursor_day = clamp(int(outer.state.custom_f32[0]), 1, max(dim0, 1))
		}
	}

	sync_browse :: proc(outer: ^Box, y, m, d: int, commit_chosen: bool) {
		if outer == nil || outer.state == nil {
			return
		}
		outer.state.row_cursor = y * 12 + (m - 1)
		outer.state.custom_f32[0] = f32(d)
		if commit_chosen {
			outer.state.custom_f32[1] = f32(calendar_days_from_civil(y, m, max(d, 1)))
		}
	}

	step_month :: proc(y, m, d, delta_m: int) -> (ny, nm, nd: int) {
		ny = y
		nm = m + delta_m
		for nm < 1 {
			nm += 12
			ny -= 1
		}
		for nm > 12 {
			nm -= 12
			ny += 1
		}
		last := calendar_days_in_month(ny, nm)
		nd = d > 0 ? min(d, last) : 0
		return
	}

	// Keyboard navigation when the calendar owns focus.
	if !eff_disabled {
		if vk, got_key := calendar_take_key(cx, outer.id); got_key {
			dim0 := calendar_days_in_month(year, month)
			base_day := opts.browse ? cursor_day : st.selected_day
			if base_day < 1 || base_day > dim0 {
				base_day = (opts.today_day >= 1 && opts.today_day <= dim0) ? opts.today_day : 1
			}
			delta := 0
			month_delta := 0
			jump_day := 0
			confirm := false
			switch vk {
			case VK_LEFT:
				delta = is_rtl(cx) ? 1 : -1
			case VK_RIGHT:
				delta = is_rtl(cx) ? -1 : 1
			case VK_UP:
				delta = -7
			case VK_DOWN:
				delta = 7
			case VK_PRIOR:
				month_delta = -1
			case VK_NEXT:
				month_delta = 1
			case VK_HOME:
				jump_day = 1
			case VK_END:
				jump_day = dim0
			case VK_RETURN, VK_SPACE:
				confirm = true
			}
			if month_delta != 0 {
				ny, nm, nd := step_month(year, month, base_day, month_delta)
				year = ny
				month = nm
				if opts.browse {
					cursor_day = max(nd, 1)
					sync_browse(outer, year, month, cursor_day, false)
				} else {
					st.year = ny
					st.month = nm
					if st.selected_day > 0 {
						st.selected_day = nd
					}
				}
				res.month_changed = true
				mark_state_dirty(cx)
			} else if delta != 0 {
				ny, nm, nd := calendar_civil_from_days(calendar_days_from_civil(year, month, base_day) + i64(delta))
				if ny != year || nm != month {
					year = ny
					month = nm
					res.month_changed = true
				}
				if opts.browse {
					cursor_day = nd
					sync_browse(outer, year, month, cursor_day, false)
				} else {
					st.year = ny
					st.month = nm
					if st.selected_day != nd || res.month_changed {
						st.selected_day = nd
						res.changed = true
					}
				}
				mark_state_dirty(cx)
			} else if jump_day > 0 {
				if opts.browse {
					if cursor_day != jump_day {
						cursor_day = jump_day
						sync_browse(outer, year, month, cursor_day, false)
						mark_state_dirty(cx)
					}
				} else if st.selected_day != jump_day {
					st.selected_day = jump_day
					res.changed = true
					mark_state_dirty(cx)
				}
			} else if confirm {
				res.clicked_day = base_day
				if opts.browse {
					if st.year != year || st.month != month || st.selected_day != base_day {
						st.year = year
						st.month = month
						st.selected_day = base_day
						res.changed = true
					}
					chosen_year, chosen_month, chosen_day = year, month, base_day
					cursor_day = base_day
					sync_browse(outer, year, month, cursor_day, true)
				} else if st.selected_day != base_day {
					st.selected_day = base_day
					res.changed = true
				}
				mark_state_dirty(cx)
			}
		}
	}

	outer_clicked := !eff_disabled && was_clicked(cx, outer.id) > 0
	outer_kbd_focus := !eff_disabled && cx.win.focus_id == outer.id && cx.win.focus_via_keyboard

	// Header: previous month, caption, next month. The caption is built after
	// the previous button so a « press shows its new month on the same pass.
	if header := push_box(cx, {
		label       = "calendar-header",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(the.metrics.control_h)},
		gap         = 4,
		align       = .Center,
	}, loc); header != nil {
		nav_bg := eff_disabled ? disabled_color(the, the.colors.surface) : the.colors.surface
		prev := leaf(cx, {
			label     = "calendar-prev",
			salt      = opts.salt + 1,
			flags     = nav_flags,
			icon      = is_rtl(cx) ? .Chevron_Right : .Chevron_Left,
			size_spec = {size_fixed(28), size_fixed(28)},
			padding   = {7, 7, 7, 7},
			style     = {
				bg_color     = nav_bg,
				border_color = the.colors.border,
				border_width = 1,
				text_color   = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			},
			cursor    = eff_disabled ? .Not_Allowed : .Pointer,
		}, loc)
		if prev != nil {
			a11y_annotate(cx, .Button, tr(cx, "previous month"), "")
			if !eff_disabled && cx.win.hot_id == prev.id {
				prev_pressed := cx.win.pointer_capture == prev.id && .Left in cx.input.buttons_down
				prev.style.bg_color = prev_pressed ? pressed_color(the, the.colors.elevated) : the.colors.elevated
				prev.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.20)
			}
		}
		if prev != nil && !eff_disabled && was_clicked(cx, prev.id) > 0 {
			ny, nm, nd := step_month(year, month, opts.browse ? cursor_day : st.selected_day, -1)
			year = ny
			month = nm
			if opts.browse {
				cursor_day = max(nd, 1)
				sync_browse(outer, year, month, cursor_day, false)
			} else {
				st.year = year
				st.month = month
				if st.selected_day > 0 {
					st.selected_day = nd
				}
			}
			res.month_changed = true
			mark_state_dirty(cx)
		}
		name := tr(cx, calendar_month_names[month - 1])
		if len(opts.month_names) >= 12 {
			name = opts.month_names[month - 1]
		}
		_ = leaf(cx, {
			label       = "calendar-caption",
			flags       = {.Draw_Text, .Text_Optical_Center},
			size_spec   = {SIZE_GROW, SIZE_GROW},
			text_align  = .Center,
			text_valign = .Center,
			style       = {
				text_color    = the.colors.fg,
				font_size_dip = the.metrics.font_body,
				font_weight   = 700,
			},
			text        = fmt.tprintf("%s %d", name, year),
		}, loc)
		next := leaf(cx, {
			label     = "calendar-next",
			salt      = opts.salt + 2,
			flags     = nav_flags,
			icon      = is_rtl(cx) ? .Chevron_Left : .Chevron_Right,
			size_spec = {size_fixed(28), size_fixed(28)},
			padding   = {7, 7, 7, 7},
			style     = {
				bg_color     = nav_bg,
				border_color = the.colors.border,
				border_width = 1,
				text_color   = eff_disabled ? the.colors.fg_muted : the.colors.fg,
				corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			},
			cursor    = eff_disabled ? .Not_Allowed : .Pointer,
		}, loc)
		if next != nil {
			a11y_annotate(cx, .Button, tr(cx, "next month"), "")
			if !eff_disabled && cx.win.hot_id == next.id {
				next_pressed := cx.win.pointer_capture == next.id && .Left in cx.input.buttons_down
				next.style.bg_color = next_pressed ? pressed_color(the, the.colors.elevated) : the.colors.elevated
				next.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.20)
			}
		}
		if next != nil && !eff_disabled && was_clicked(cx, next.id) > 0 {
			ny, nm, nd := step_month(year, month, opts.browse ? cursor_day : st.selected_day, 1)
			year = ny
			month = nm
			if opts.browse {
				cursor_day = max(nd, 1)
				sync_browse(outer, year, month, cursor_day, false)
			} else {
				st.year = year
				st.month = month
				if st.selected_day > 0 {
					st.selected_day = nd
				}
			}
			res.month_changed = true
			mark_state_dirty(cx)
		}
		rtl_mirror_children(cx, header)
		pop_box(cx) // header
	}

	// The grid follows the (possibly just changed) month.
	dim := calendar_days_in_month(year, month)
	prev_month := month - 1
	prev_year := year
	if prev_month < 1 {
		prev_month = 12
		prev_year -= 1
	}
	prev_dim := calendar_days_in_month(prev_year, prev_month)
	next_month := month + 1
	next_year := year
	if next_month > 12 {
		next_month = 1
		next_year += 1
	}
	first_wd := calendar_weekday(year, month, 1)
	offset := opts.monday_first ? (first_wd + 6) % 7 : first_wd

	weekday_names := opts.monday_first ? calendar_weekdays_mon : calendar_weekdays_sun
	if row := push_box(cx, {
		label       = "calendar-weekdays",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(the.metrics.font_caption + 8)},
	}, loc); row != nil {
		for i in 0 ..< 7 {
			_ = leaf(cx, {
				label       = "calendar-weekday",
				salt        = uintptr(i),
				flags       = {.Draw_Text, .Text_Optical_Center},
				size_spec   = {SIZE_GROW, SIZE_GROW},
				text_align  = .Center,
				text_valign = .Center,
				style       = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_caption},
				text        = tr(cx, weekday_names[i]),
			}, loc)
		}
		rtl_mirror_children(cx, row)
		pop_box(cx) // weekday header
	}

	focus_day := opts.browse ? cursor_day : st.selected_day
	if focus_day < 1 || focus_day > dim {
		focus_day = (opts.today_day >= 1 && opts.today_day <= dim) ? opts.today_day : 1
	}

	for week in 0 ..< 6 {
		if row := push_box(cx, {
			label       = "calendar-week",
			salt        = uintptr(week) + opts.salt,
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_fixed(cell_h)},
		}, loc); row != nil {
			for col in 0 ..< 7 {
				day := week * 7 + col + 1 - offset
				if day < 1 || day > dim {
					adj_year, adj_month, adj_day: int
					if day < 1 {
						adj_year = prev_year
						adj_month = prev_month
						adj_day = prev_dim + day
					} else {
						adj_year = next_year
						adj_month = next_month
						adj_day = day - dim
					}
					adj_selected := opts.browse && chosen_day > 0 && adj_year == chosen_year && adj_month == chosen_month && adj_day == chosen_day
					adj_flags := Box_Flags{.Draw_Text, .Text_Optical_Center}
					adj_bg: [4]f32
					adj_fg := the.colors.fg_muted
					adj_weight: u16 = 0
					if adj_selected {
						adj_flags += {.Draw_Bg}
						adj_bg = the.colors.primary
						adj_fg = the.colors.on_primary
						adj_weight = 600
					}
					adj_text := fmt.tprintf("%d", adj_day)
					adj_cell := leaf(cx, {
						label       = "calendar-adj-day",
						salt        = uintptr(week * 7 + col + 100),
						flags       = adj_flags,
						size_spec   = {SIZE_GROW, SIZE_GROW},
						text_align  = .Center,
						text_valign = .Center,
						style       = {
							bg_color      = adj_bg,
							text_color    = adj_fg,
							font_size_dip = the.metrics.font_body,
							font_weight   = adj_weight,
							font_features = {.Tabular_Numbers},
							corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
						},
						text        = adj_text,
					}, loc)
					if adj_cell != nil && !eff_disabled && cx.input.mouse_pos_valid {
						prev_r := box_prev_rect(cx, adj_cell.id)
						if rect_contains(prev_r, cx.input.mouse_pos) {
							if cx.win.hot_id == outer.id {
								outer.cursor = .Pointer
								if !adj_selected {
									adj_cell.flags += {.Draw_Bg}
									adj_cell.style.bg_color = the.colors.elevated
								}
							}
							if outer_clicked {
								changed := st.year != adj_year || st.month != adj_month || st.selected_day != adj_day
								st.year = adj_year
								st.month = adj_month
								st.selected_day = adj_day
								res.clicked_day = adj_day
								res.month_changed = true
								res.changed = changed || !opts.browse
								if opts.browse {
									chosen_year, chosen_month, chosen_day = adj_year, adj_month, adj_day
									cursor_day = adj_day
									sync_browse(outer, adj_year, adj_month, adj_day, true)
								}
								cx.win.focus_id = outer.id
								outer_clicked = false
								mark_state_dirty(cx)
							}
						}
					}
					continue
				}
				selected := opts.browse ? (chosen_day == day && chosen_year == year && chosen_month == month) : (st.selected_day == day)
				at_cursor := opts.browse && !selected && day == cursor_day
				today := opts.today_day == day
				flags := cell_flags
				bg: [4]f32
				border_color: [4]f32
				border_width: f32 = 0
				text_color := eff_disabled ? the.colors.fg_muted : the.colors.fg
				weight: u16 = 0
				if selected {
					flags += {.Draw_Bg}
					bg = the.colors.primary
					text_color = the.colors.on_primary
					weight = 600
				} else if at_cursor {
					flags += {.Draw_Bg}
					bg = the.colors.elevated
				}
				if today && !selected {
					flags += {.Draw_Border}
					border_color = the.colors.primary
					border_width = 1
					text_color = the.colors.primary
					weight = 600
				}
				day_text := fmt.tprintf("%d", day)
				cell := leaf(cx, {
					label       = "calendar-day",
					salt        = uintptr(day),
					flags       = flags,
					size_spec   = {SIZE_GROW, SIZE_GROW},
					text_align  = .Center,
					text_valign = .Center,
					style       = {
						bg_color      = bg,
						border_color  = border_color,
						border_width  = border_width,
						text_color    = text_color,
						font_size_dip = the.metrics.font_body,
						font_weight   = weight,
						font_features = {.Tabular_Numbers},
						corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
					},
					text        = day_text,
					cursor      = eff_disabled ? .Not_Allowed : .Pointer,
				}, loc)
				if cell == nil {
					continue
				}
				if !eff_disabled {
					cell_hovered := cx.win.hot_id == cell.id
					cell_pressed := cx.win.pointer_capture == cell.id && .Left in cx.input.buttons_down
					if selected {
						if cell_pressed {
							cell.style.bg_color = pressed_color(the, the.colors.primary)
						} else if cell_hovered {
							cell.style.bg_color = hover_color(the, the.colors.primary)
						}
					} else if cell_hovered {
						cell.flags += {.Draw_Bg}
						cell.style.bg_color = cell_pressed ? pressed_color(the, the.colors.elevated) : the.colors.elevated
					}
					if outer_kbd_focus && day == focus_day {
						cell.flags += {.Draw_Border}
						cell.style.border_color = focus_ring_color(the, cell.style.bg_color)
						cell.style.border_width = max(cell.style.border_width, odui_base.dip_to_px(1.5, cx.dpi_scale))
					}
				}
				a11y_annotate(cx, .Button, day_text, selected ? tr(cx, "selected") : "")
				if eff_disabled {
					continue
				}
				if was_clicked(cx, cell.id) > 0 {
					res.clicked_day = day
					cx.win.focus_id = outer.id
					cx.win.focus_via_keyboard = false
					if opts.browse {
						if st.year != year || st.month != month || st.selected_day != day {
							st.year = year
							st.month = month
							st.selected_day = day
							res.changed = true
						}
						chosen_year, chosen_month, chosen_day = year, month, day
						cursor_day = day
						sync_browse(outer, year, month, day, true)
					} else if st.selected_day != day {
						st.selected_day = day
						res.changed = true
					}
					mark_state_dirty(cx)
				}
			}
			rtl_mirror_children(cx, row)
			pop_box(cx) // week
		}
	}

	pop_box(cx) // calendar
	return
}

// ---------------------------------------------------------------- time input

time_input_default_width :: f32(180)
time_input_seconds_width :: f32(236)
time_input_12h_width :: f32(228)
time_input_seconds_12h_width :: f32(300)

// Time_Input_Options configures time_input. The row is a unified control_h
// bordered input with hour / minute (and optional second) segments plus an
// aligned AM/PM toggle when `hour12` is set. Out-of-range values are clamped
// on entry and wrap on step (23 -> 0, 59 -> 0) without carrying into the
// neighbouring field.
//
// hour12 shows 1..12 plus an AM/PM button; `hour` still holds 0..23. The hour
// steps wrap inside 12 (12 -> 11 stays in the same meridiem); the AM/PM button
// adds or subtracts 12.
Time_Input_Options :: struct {
	width_dip: f32, // 0 = fit compact unified input
	fill:      bool, // stretch compact input to fill parent width
	seconds:   bool, // show a seconds segment
	hour12:    bool, // 1..12 plus AM/PM
	compact:   bool, // one field, no stepper buttons (mygo's TimeInput)
	disabled:  bool,
	tip:       string,
	salt:      uintptr,
}

Time_Input_Result :: struct { changed: bool }

// time_input_wrap folds `v` into 0 ..< `n` (negative steps wrap forward).
@(private)
time_input_wrap :: proc(v, n: int) -> int {
	m := v % n
	return m < 0 ? m + n : m
}

// time_input_split12 maps a 24-hour value to the 1..12 clock face and meridiem.
@(private)
time_input_split12 :: proc(h24: int) -> (h12: int, pm: bool) {
	h := clamp(h24, 0, 23)
	pm = h >= 12
	h12 = h % 12
	if h12 == 0 {
		h12 = 12
	}
	return
}

// time_input_join12 maps a 1..12 face value and meridiem back to 0..23.
@(private)
time_input_join12 :: proc(h12: int, pm: bool) -> int {
	return (clamp(h12, 1, 12) % 12) + (pm ? 12 : 0)
}

@(private)
time_input_take_step_key :: proc(cx: ^Context, id: Box_ID) -> (delta: int) {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return 0
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		if chord.vk_code == VK_UP {
			delta = 1
		} else if chord.vk_code == VK_DOWN {
			delta = -1
		} else {
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return delta
	}
	return 0
}

@(private)
time_input_take_activate_key :: proc(cx: ^Context, id: Box_ID) -> bool {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} || (chord.vk_code != VK_RETURN && chord.vk_code != VK_SPACE && chord.vk_code != VK_UP && chord.vk_code != VK_DOWN) {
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

// time_input_separator draws the ":" between two fields.
@(private)
time_input_separator :: proc(cx: ^Context, loc := #caller_location) {
	the := cx.theme
	_ = leaf(cx, {
		label       = "time-input-sep",
		flags       = {.Draw_Text, .Text_Optical_Center},
		size_spec   = {size_fixed(6), SIZE_GROW},
		text_align  = .Center,
		text_valign = .Center,
		style       = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body, font_weight = 600},
		text        = ":",
	}, loc)
}

@(private)
time_input_take_nav_key :: proc(cx: ^Context, id: Box_ID) -> (vk: u16, ok: bool) {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return 0, false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		switch chord.vk_code {
		case VK_UP, VK_DOWN, VK_LEFT, VK_RIGHT:
			for j in i + 1 ..< cx.input.key_count {
				cx.input.key_chords[j - 1] = cx.input.key_chords[j]
			}
			cx.input.key_count -= 1
			cx.input.consumed = true
			return chord.vk_code, true
		}
	}
	return 0, false
}

// time_input_compact draws MyGo's segmented compact time field: one bordered
// surface with independently focusable hour, minute, optional second, and
// optional AM/PM segments. Up/Down steps the focused segment, Left/Right moves
// between segments, digits type directly into numeric segments (auto-advancing
// from hour to minute), and A/P selects the meridiem. Always LTR (like MyGo).
@(private)
time_input_compact :: proc(
	cx: ^Context,
	hour, minute, second: ^int,
	opts: Time_Input_Options,
	eff_disabled: bool,
	loc := #caller_location,
) -> (changed: bool) {
	the := cx.theme
	show_seconds := opts.seconds && second != nil

	// Clamp caller values on entry.
	if ch := clamp(hour^, 0, 23); ch != hour^ {
		hour^ = ch
		changed = true
	}
	if cm := clamp(minute^, 0, 59); cm != minute^ {
		minute^ = cm
		changed = true
	}
	if show_seconds {
		if cs := clamp(second^, 0, 59); cs != second^ {
			second^ = cs
			changed = true
		}
	}

	row_flags := Box_Flags{.Draw_Bg, .Draw_Border, .LTR_Island}
	if eff_disabled {
		row_flags += {.Disabled}
	} else {
		row_flags += {.Clickable}
	}
	row_w := opts.fill ? SIZE_GROW : (opts.width_dip > 0 ? size_fixed(opts.width_dip) : size_children())
	row := push_box(cx, {
		label       = "time-input",
		salt        = opts.salt,
		layout_axis = .Horizontal,
		size_spec   = {row_w, size_fixed(the.metrics.control_h)},
		padding     = {8, 4, 8, 4},
		gap         = 0,
		align       = .Center,
		justify     = .Center,
		flags       = row_flags,
		style       = {
			bg_color      = eff_disabled ? disabled_color(the, the.colors.surface) : the.colors.surface,
			border_color  = the.colors.border,
			border_width  = 1,
			corner_radii  = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		cursor      = eff_disabled ? .Not_Allowed : .Pointer,
	}, loc)
	if row == nil {
		return
	}

	Seg_Kind :: enum u8 { Hour, Minute, Second, Meridiem }
	kinds: [4]Seg_Kind
	seg_count := 0
	kinds[seg_count] = .Hour; seg_count += 1
	kinds[seg_count] = .Minute; seg_count += 1
	if show_seconds {
		kinds[seg_count] = .Second; seg_count += 1
	}
	if opts.hour12 {
		kinds[seg_count] = .Meridiem; seg_count += 1
	}

	seg_flags := Box_Flags{.Draw_Text, .Text_Optical_Center}
	if eff_disabled {
		seg_flags += {.Disabled}
	} else {
		seg_flags += {.Clickable, .Focusable}
	}

	format_seg :: proc(cx: ^Context, kind: Seg_Kind, h, m, s: int, hour12: bool) -> string {
		switch kind {
		case .Hour:
			if hour12 {
				h12, _ := time_input_split12(h)
				return fmt.tprintf("%d", h12)
			}
			return fmt.tprintf("%02d", h)
		case .Minute:
			return fmt.tprintf("%02d", m)
		case .Second:
			return fmt.tprintf("%02d", s)
		case .Meridiem:
			return h >= 12 ? tr(cx, "PM") : tr(cx, "AM")
		}
		return ""
	}

	a11y_seg_name :: proc(cx: ^Context, kind: Seg_Kind) -> string {
		switch kind {
		case .Hour:     return tr(cx, "hour")
		case .Minute:   return tr(cx, "minute")
		case .Second:   return tr(cx, "second")
		case .Meridiem: return tr(cx, "AM/PM")
		}
		return ""
	}

	segs: [4]^Box
	seg_r := min(f32(4), the.metrics.radius_sm)
	s_val := show_seconds ? second^ : 0

	for idx in 0 ..< seg_count {
		k := kinds[idx]
		if k == .Minute || k == .Second {
			_ = leaf(cx, {
				label       = "time-input-sep",
				salt        = opts.salt + uintptr(10 + idx),
				flags       = {.Draw_Text, .Text_Optical_Center},
				size_spec   = {size_text(), SIZE_GROW},
				padding     = {1, 0, 1, 0},
				text_align  = .Center,
				text_valign = .Center,
				style       = {
					text_color    = the.colors.fg_muted,
					font_size_dip = the.metrics.font_body,
					font_features = {.Tabular_Numbers},
				},
				text        = ":",
			}, loc)
		} else if k == .Meridiem {
			_ = leaf(cx, {
				label     = "time-input-mer-gap",
				salt      = opts.salt + 19,
				size_spec = {size_fixed(4), size_fixed(1)},
			}, loc)
		}
		seg_text := format_seg(cx, k, hour^, minute^, s_val, opts.hour12)
		seg := leaf(cx, {
			label       = "time-input-seg",
			salt        = opts.salt + uintptr(idx + 1),
			flags       = seg_flags,
			size_spec   = {size_text(), SIZE_GROW},
			padding     = {3, 0, 3, 0},
			text_align  = .Center,
			text_valign = .Center,
			style       = {
				text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
				font_size_dip = the.metrics.font_body,
				font_features = {.Tabular_Numbers},
				corner_radii  = {seg_r, seg_r, seg_r, seg_r},
			},
			text        = seg_text,
			cursor      = eff_disabled ? .Not_Allowed : .Pointer,
		}, loc)
		segs[idx] = seg
	}

	// Process click & keyboard interaction across all segments so Left/Right can
	// move focus directly between sibling segments on the same pass.
	any_seg_clicked := false
	if !eff_disabled {
		for idx in 0 ..< seg_count {
			seg := segs[idx]
			if seg == nil {
				continue
			}
			if was_clicked(cx, seg.id) > 0 {
				any_seg_clicked = true
				cx.win.focus_id = seg.id
				cx.win.focus_via_keyboard = false
				if seg.state != nil {
					seg.state.custom_f32[0] = 0
				}
				mark_state_dirty(cx)
			}
		}
		if !any_seg_clicked && was_clicked(cx, row.id) > 0 && segs[0] != nil {
			cx.win.focus_id = segs[0].id
			cx.win.focus_via_keyboard = false
			if segs[0].state != nil {
				segs[0].state.custom_f32[0] = 0
			}
			mark_state_dirty(cx)
		}

		for idx in 0 ..< seg_count {
			seg := segs[idx]
			if seg == nil || cx.win.focus_id != seg.id {
				if seg != nil && seg.state != nil {
					seg.state.custom_f32[0] = 0
				}
				continue
			}
			k := kinds[idx]
			if vk, got_nav := time_input_take_nav_key(cx, seg.id); got_nav {
				switch vk {
				case VK_LEFT:
					if idx > 0 && segs[idx - 1] != nil {
						cx.win.focus_id = segs[idx - 1].id
						cx.win.focus_via_keyboard = true
						if seg.state != nil {
							seg.state.custom_f32[0] = 0
						}
						if segs[idx - 1].state != nil {
							segs[idx - 1].state.custom_f32[0] = 0
						}
						mark_state_dirty(cx)
					}
				case VK_RIGHT:
					if idx + 1 < seg_count && segs[idx + 1] != nil {
						cx.win.focus_id = segs[idx + 1].id
						cx.win.focus_via_keyboard = true
						if seg.state != nil {
							seg.state.custom_f32[0] = 0
						}
						if segs[idx + 1].state != nil {
							segs[idx + 1].state.custom_f32[0] = 0
						}
						mark_state_dirty(cx)
					}
				case VK_UP, VK_DOWN:
					step := vk == VK_UP ? 1 : -1
					if seg.state != nil {
						seg.state.custom_f32[0] = 0
					}
					switch k {
					case .Hour:
						if opts.hour12 {
							h12, pm := time_input_split12(hour^)
							hv := time_input_wrap(h12 - 1 + step, 12) + 1
							hour^ = time_input_join12(hv, pm)
						} else {
							hour^ = time_input_wrap(hour^ + step, 24)
						}
					case .Minute:
						minute^ = time_input_wrap(minute^ + step, 60)
					case .Second:
						if show_seconds {
							second^ = time_input_wrap(second^ + step, 60)
							s_val = second^
						}
					case .Meridiem:
						hour^ = (hour^ + 12) % 24
					}
					changed = true
					mark_state_dirty(cx)
				}
				break
			}

			// Direct keyboard digit / AM-PM typing.
			if !cx.input.consumed && cx.input.text_len > 0 {
				ins := cx.input.text_utf8[:cx.input.text_len]
				handled_text := false
				if k == .Meridiem {
					for bi in 0 ..< len(ins) {
						ch := ins[bi]
						if ch == 'a' || ch == 'A' {
							if hour^ >= 12 {
								hour^ -= 12
								changed = true
							}
							handled_text = true
						} else if ch == 'p' || ch == 'P' {
							if hour^ < 12 {
								hour^ += 12
								changed = true
							}
							handled_text = true
						}
					}
				} else {
					top := k == .Hour ? (opts.hour12 ? 13 : 24) : 60
					pending := seg.state != nil ? int(seg.state.custom_f32[0]) - 1 : -1
					for bi in 0 ..< len(ins) {
						ch := ins[bi]
						if ch < '0' || ch > '9' {
							continue
						}
						d := int(ch - '0')
						handled_text = true
						val := d
						two_digits := false
						if pending >= 0 && pending * 10 + d < top {
							val = pending * 10 + d
							pending = -1
							two_digits = true
						} else if d * 10 < top {
							pending = d
						} else {
							pending = -1
							two_digits = true
						}
						switch k {
						case .Hour:
							if opts.hour12 {
								if val >= 1 && val <= 12 {
									_, pm := time_input_split12(hour^)
									hour^ = time_input_join12(val, pm)
									changed = true
								}
							} else {
								hour^ = val
								changed = true
							}
							if two_digits && idx + 1 < seg_count && segs[idx + 1] != nil {
								cx.win.focus_id = segs[idx + 1].id
								cx.win.focus_via_keyboard = true
								if segs[idx + 1].state != nil {
									segs[idx + 1].state.custom_f32[0] = 0
								}
							}
						case .Minute:
							minute^ = val
							changed = true
						case .Second:
							if show_seconds {
								second^ = val
								s_val = second^
								changed = true
							}
						case .Meridiem:
						}
					}
					if seg.state != nil {
						seg.state.custom_f32[0] = pending >= 0 ? f32(pending + 1) : 0
					}
				}
				if handled_text {
					cx.input.consumed = true
					mark_state_dirty(cx)
				}
				break
			}
		}
	}

	// Refresh visual styles & labels after input so the active pass shows the
	// new value and focus highlight immediately.
	s_val = show_seconds ? second^ : 0
	any_focused := false
	any_hovered := !eff_disabled && cx.win.hot_id == row.id
	for idx in 0 ..< seg_count {
		seg := segs[idx]
		if seg == nil {
			continue
		}
		k := kinds[idx]
		seg.text = format_seg(cx, k, hour^, minute^, s_val, opts.hour12)
		a11y_annotate_id(cx, seg.id, .Other, a11y_seg_name(cx, k), seg.text)
		if !eff_disabled {
			focused := cx.win.focus_id == seg.id
			hovered := cx.win.hot_id == seg.id
			if focused {
				any_focused = true
				seg.flags += {.Draw_Bg}
				seg.style.bg_color = the.colors.primary
				seg.style.text_color = the.colors.on_primary
			} else if hovered {
				any_hovered = true
				seg.flags += {.Draw_Bg}
				seg.style.bg_color = the.colors.elevated
			}
		}
	}

	if !eff_disabled {
		if any_focused {
			row.style.border_color = the.colors.primary
		} else if any_hovered {
			row.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25)
		}
	}

	if changed {
		mark_state_dirty(cx)
	}
	if opts.tip != "" {
		box_tooltip(cx, row.id, opts.tip, eff_disabled, loc)
	}
	h12, pm := time_input_split12(hour^)
	summary := opts.hour12 ? fmt.tprintf("%d:%02d %s", h12, minute^, pm ? tr(cx, "PM") : tr(cx, "AM")) : fmt.tprintf("%02d:%02d", hour^, minute^)
	a11y_annotate_id(cx, row.id, .Other, tr(cx, "Time"), summary)
	pop_box(cx)
	return
}

// time_input_segment renders one unified [ - | DD | + ] time field whose
// caption is clickable/focusable with Up/Down arrow stepping and whose -/+
// buttons stay aligned at full inner control_h height.
@(private)
time_input_segment :: proc(
	cx: ^Context,
	display_val: int,
	a11y_name: string,
	disabled: bool,
	salt: uintptr,
	loc := #caller_location,
) -> (delta: int, caption: ^Box) {
	the := cx.theme
	btn_r := max(the.metrics.radius_sm - 2, f32(2))
	field_row := push_box(cx, {
		label       = "time-input-field",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), SIZE_GROW},
		align       = .Center,
		gap         = 0,
	}, loc)
	if field_row == nil {
		return 0, nil
	}

	btn_flags := Box_Flags{.Draw_Text, .Text_Optical_Center}
	cap_flags := Box_Flags{.Draw_Text, .Text_Optical_Center}
	if disabled {
		btn_flags += {.Disabled}
		cap_flags += {.Disabled}
	} else {
		btn_flags += {.Clickable}
		cap_flags += {.Clickable, .Focusable}
	}

	minus := leaf(cx, {
		label       = "time-input-dec",
		salt        = salt + 1,
		flags       = btn_flags,
		size_spec   = {size_fixed(20), SIZE_GROW},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			text_color    = disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted,
			font_size_dip = the.metrics.font_body,
			corner_radii  = {btn_r, btn_r, btn_r, btn_r},
		},
		text        = "-",
		cursor      = disabled ? .Not_Allowed : .Pointer,
	}, loc)
	if minus != nil && !disabled {
		if cx.win.hot_id == minus.id {
			minus.flags += {.Draw_Bg}
			minus.style.bg_color = the.colors.elevated
			minus.style.text_color = the.colors.fg
		}
		if was_clicked(cx, minus.id) > 0 {
			delta = -1
		}
	}

	val_text := fmt.tprintf("%02d", display_val)
	caption = leaf(cx, {
		label       = "time-input-val",
		salt        = salt + 2,
		flags       = cap_flags,
		size_spec   = {size_fixed(32), SIZE_GROW},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			text_color    = disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
			font_size_dip = the.metrics.font_body,
			font_weight   = 500,
			font_features = {.Tabular_Numbers},
			corner_radii  = {btn_r, btn_r, btn_r, btn_r},
		},
		text        = val_text,
		cursor      = disabled ? .Not_Allowed : .Pointer,
	}, loc)
	if caption != nil {
		a11y_annotate(cx, .Other, tr(cx, a11y_name), val_text)
		if !disabled {
			focused := cx.win.focus_id == caption.id
			hovered := cx.win.hot_id == caption.id
			if focused {
				caption.flags += {.Draw_Bg}
				caption.style.bg_color = the.colors.selection
				if cx.win.focus_via_keyboard {
					caption.flags += {.Draw_Border}
					caption.style.border_color = focus_ring_color(the, the.colors.surface)
					caption.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
				}
				if kdelta := time_input_take_step_key(cx, caption.id); kdelta != 0 {
					delta = kdelta
				}
			} else if hovered {
				caption.flags += {.Draw_Bg}
				caption.style.bg_color = the.colors.elevated
			}
		}
	}

	plus := leaf(cx, {
		label       = "time-input-inc",
		salt        = salt + 3,
		flags       = btn_flags,
		size_spec   = {size_fixed(20), SIZE_GROW},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			text_color    = disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted,
			font_size_dip = the.metrics.font_body,
			corner_radii  = {btn_r, btn_r, btn_r, btn_r},
		},
		text        = "+",
		cursor      = disabled ? .Not_Allowed : .Pointer,
	}, loc)
	if plus != nil && !disabled {
		if cx.win.hot_id == plus.id {
			plus.flags += {.Draw_Bg}
			plus.style.bg_color = the.colors.elevated
			plus.style.text_color = the.colors.fg
		}
		if was_clicked(cx, plus.id) > 0 {
			delta = 1
		}
	}

	rtl_mirror_children(cx, field_row)
	pop_box(cx) // field_row
	return
}

// time_input draws a unified control_h bordered input with colon-separated
// hour / minute / second segments (and aligned AM/PM toggle in hour12 mode)
// over caller ints. Every field is clamped into range on entry, each step
// wraps inside its own field, and `changed` reports the pass on which any
// field moved.
time_input :: proc(
	cx: ^Context,
	hour: ^int,
	minute: ^int,
	second: ^int,
	opts: Time_Input_Options = {},
	loc := #caller_location,
) -> (res: Time_Input_Result) {
	the := cx.theme
	if hour == nil || minute == nil {
		return
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	if opts.compact {
		return {changed = time_input_compact(cx, hour, minute, second, opts, eff_disabled, loc)}
	}
	show_seconds := opts.seconds && second != nil

	row_flags := Box_Flags{.Draw_Bg, .Draw_Border, .LTR_Island}
	if eff_disabled {
		row_flags += {.Disabled}
	}
	row_w := opts.fill ? SIZE_GROW : (opts.width_dip > 0 ? size_fixed(opts.width_dip) : size_children())
	row := push_box(cx, {
		label       = "time-input",
		salt        = opts.salt,
		flags       = row_flags,
		layout_axis = .Horizontal,
		size_spec   = {row_w, size_fixed(the.metrics.control_h)},
		padding     = {4, 2, 4, 2},
		gap         = 2,
		align       = .Center,
		justify     = .Center,
		style       = {
			bg_color     = eff_disabled ? disabled_color(the, the.colors.surface) : the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if row == nil {
		return
	}
	any_focused := false

	// hour
	if opts.hour12 {
		clamped := clamp(hour^, 0, 23)
		if hour^ != clamped {
			hour^ = clamped
			res.changed = true
		}
		h12, pm := time_input_split12(clamped)
		delta, cap_box := time_input_segment(cx, h12, "hour", eff_disabled, opts.salt + 1, loc)
		if cap_box != nil && cx.win.focus_id == cap_box.id {
			any_focused = true
		}
		if delta != 0 {
			hv := time_input_wrap(h12 - 1 + delta, 12) + 1
			next_h24 := time_input_join12(hv, pm)
			hour^ = next_h24
			if cap_box != nil {
				cap_box.text = fmt.tprintf("%02d", hv)
			}
			res.changed = true
			mark_state_dirty(cx)
		}
	} else {
		clamped := clamp(hour^, 0, 23)
		if hour^ != clamped {
			hour^ = clamped
			res.changed = true
		}
		delta, cap_box := time_input_segment(cx, clamped, "hour", eff_disabled, opts.salt + 1, loc)
		if cap_box != nil && cx.win.focus_id == cap_box.id {
			any_focused = true
		}
		if delta != 0 {
			hv := time_input_wrap(clamped + delta, 24)
			hour^ = hv
			if cap_box != nil {
				cap_box.text = fmt.tprintf("%02d", hv)
			}
			res.changed = true
			mark_state_dirty(cx)
		}
	}

	time_input_separator(cx, loc)

	// minute
	{
		clamped := clamp(minute^, 0, 59)
		if minute^ != clamped {
			minute^ = clamped
			res.changed = true
		}
		delta, cap_box := time_input_segment(cx, clamped, "minute", eff_disabled, opts.salt + 11, loc)
		if cap_box != nil && cx.win.focus_id == cap_box.id {
			any_focused = true
		}
		if delta != 0 {
			mv := time_input_wrap(clamped + delta, 60)
			minute^ = mv
			if cap_box != nil {
				cap_box.text = fmt.tprintf("%02d", mv)
			}
			res.changed = true
			mark_state_dirty(cx)
		}
	}

	if show_seconds {
		time_input_separator(cx, loc)
		clamped := clamp(second^, 0, 59)
		if second^ != clamped {
			second^ = clamped
			res.changed = true
		}
		delta, cap_box := time_input_segment(cx, clamped, "second", eff_disabled, opts.salt + 21, loc)
		if cap_box != nil && cx.win.focus_id == cap_box.id {
			any_focused = true
		}
		if delta != 0 {
			sv := time_input_wrap(clamped + delta, 60)
			second^ = sv
			if cap_box != nil {
				cap_box.text = fmt.tprintf("%02d", sv)
			}
			res.changed = true
			mark_state_dirty(cx)
		}
	}

	if opts.hour12 {
		pm := clamp(hour^, 0, 23) >= 12
		mer_r := max(the.metrics.radius_sm - 2, f32(2))
		mer_flags := Box_Flags{.Draw_Bg, .Draw_Text, .Text_Optical_Center}
		if eff_disabled {
			mer_flags += {.Disabled}
		} else {
			mer_flags += {.Clickable, .Focusable}
		}
		mer_text := pm ? tr(cx, "PM") : tr(cx, "AM")
		mer := leaf(cx, {
			label       = "time-input-meridiem",
			salt        = opts.salt + 31,
			flags       = mer_flags,
			size_spec   = {size_fixed(40), SIZE_GROW},
			margin      = {2, 0, 0, 0},
			text_align  = .Center,
			text_valign = .Center,
			style       = {
				bg_color      = eff_disabled ? disabled_color(the, the.colors.elevated) : the.colors.elevated,
				text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
				font_size_dip = the.metrics.font_caption,
				font_weight   = 600,
				corner_radii  = {mer_r, mer_r, mer_r, mer_r},
			},
			text        = mer_text,
			cursor      = eff_disabled ? .Not_Allowed : .Pointer,
		}, loc)
		if mer != nil {
			a11y_annotate(cx, .Button, mer_text, "")
			if !eff_disabled {
				if cx.win.focus_id == mer.id {
					any_focused = true
				}
				if cx.win.hot_id == mer.id {
					mer.style.bg_color = hover_color(the, the.colors.elevated)
				}
				if cx.win.focus_id == mer.id && cx.win.focus_via_keyboard {
					mer.flags += {.Draw_Border}
					mer.style.border_color = focus_ring_color(the, the.colors.elevated)
					mer.style.border_width = odui_base.dip_to_px(1, cx.dpi_scale)
				}
				if was_clicked(cx, mer.id) > 0 || time_input_take_activate_key(cx, mer.id) {
					hour^ = (clamp(hour^, 0, 23) + 12) % 24
					mer.text = hour^ >= 12 ? tr(cx, "PM") : tr(cx, "AM")
					res.changed = true
					mark_state_dirty(cx)
				}
			}
		}
	}

	if !eff_disabled && any_focused {
		row.style.border_color = the.colors.primary
	}

	if opts.tip != "" {
		box_tooltip(cx, row.id, opts.tip, eff_disabled, loc)
	}
	pop_box(cx) // time input
	return
}
