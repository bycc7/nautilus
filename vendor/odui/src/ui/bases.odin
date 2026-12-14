package odui_ui

// Behaviour-only controls (bases). Each one owns the pointer, keyboard, focus
// and accessibility contract and leaves the visual elements to the caller:
// a draw callback renders the tab / switch / select contents while the base
// supplies the clickable, focusable box and its configured surface. They are
// the odui equivalent of MyGo's TabsBase / SwitchBase / SelectBase composition
// examples: a caller can build a segmented control, a pill switch or a select
// with check marks without a second widget implementation.
//
// All state is caller-owned (active index, bool value, open/highlight ints and
// the Tabs_Base_State id cache), so these helpers allocate nothing per frame
// and never keep module-level state.

import core "odui:core"

// ---------------------------------------------------------------- shared keys

@(private)
Base_Nav :: enum u8 {
	None,
	Prev,
	Next,
	First,
	Last,
}

// base_take_nav consumes one unmodified arrow/Home/End chord when `id` owns
// the focus. The removed chord cannot also scroll a list or move a caret.
// When `rtl` is true, Left/Right flip logical direction while Up/Down keep
// their vertical meaning.
@(private)
base_take_nav :: proc(cx: ^Context, id: core.Box_ID, rtl: bool = false) -> Base_Nav {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return .None
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		nav: Base_Nav
		switch chord.vk_code {
		case core.VK_LEFT:
			nav = rtl ? .Next : .Prev
		case core.VK_RIGHT:
			nav = rtl ? .Prev : .Next
		case core.VK_UP:
			nav = .Prev
		case core.VK_DOWN:
			nav = .Next
		case core.VK_HOME:
			nav = .First
		case core.VK_END:
			nav = .Last
		case:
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

// base_take_open_arrow consumes an unmodified Up/Down chord when `id` owns the
// focus, opening a closed select trigger from the keyboard.
@(private)
base_take_open_arrow :: proc(cx: ^Context, id: core.Box_ID) -> bool {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} || (chord.vk_code != core.VK_UP && chord.vk_code != core.VK_DOWN) {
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

// base_take_activate consumes an unmodified Enter/Space chord when `id` owns
// the focus, the keyboard contract a button/switch exposes.
@(private)
base_take_activate :: proc(cx: ^Context, id: core.Box_ID) -> bool {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} || (chord.vk_code != core.VK_RETURN && chord.vk_code != core.VK_SPACE) {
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

@(private)
base_focus_ring :: proc(cx: ^Context, b: ^core.Box, bg: [4]f32, enabled: bool) {
	if !enabled || b == nil || cx.win.focus_id != b.id || !cx.win.focus_via_keyboard {
		return
	}
	b.flags += {.Draw_Border}
	b.style.border_color = core.focus_ring_color(cx.theme, bg)
	b.style.border_width = max(b.style.border_width, max(f32(1), cx.dpi_scale))
}

// ---------------------------------------------------------------- switch base

Switch_Base_Options :: struct {
	salt:     uintptr,
	size:     [2]Size_Spec,
	pad:      [4]f32,
	gap:      f32,
	bg:       [4]f32,
	border:   [4]f32,
	radius:   f32,
	disabled: bool,
	label:    string,
	tip:      string,
}

Switch_Base_Result :: struct {
	changed: bool,
	focused: bool,
	hovered: bool,
	pressed: bool,
}

Switch_Base_Draw :: #type proc(cx: ^Context, on: bool, data: rawptr)

// switch_base toggles `value` on a click or on Enter/Space while focused. The
// draw callback runs inside the row; the caller decides whether that is a pill,
// an icon and label, or an empty track.
switch_base :: proc(
	cx: ^Context,
	value: ^bool,
	opts: Switch_Base_Options = {},
	draw: Switch_Base_Draw = nil,
	data: rawptr = nil,
	loc := #caller_location,
) -> (res: Switch_Base_Result) {
	if cx == nil || cx.win == nil || value == nil {
		return
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	flags := core.Box_Flags{.Clickable, .Focusable}
	if opts.bg[3] > 0 {
		flags += {.Draw_Bg}
	}
	if opts.border[3] > 0 {
		flags += {.Draw_Border}
	}
	if eff_disabled {
		flags += {.Disabled}
	}
	size := opts.size
	if size[0].kind == .Fixed && size[0].value == 0 && size[1].kind == .Fixed && size[1].value == 0 {
		size = {core.size_children(), core.size_children()}
	}
	b := core.push_box(cx, {
		label       = "switch-base",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = size,
		padding     = opts.pad,
		gap         = opts.gap,
		align       = .Center,
		style       = {
			bg_color     = opts.bg,
			border_color = opts.border,
			border_width = opts.border[3] > 0 ? 1 : 0,
			corner_radii = {opts.radius, opts.radius, opts.radius, opts.radius},
			text_color   = the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		cursor = .Pointer,
	}, loc)
	if b == nil {
		return
	}
	r := core.response_of(cx, b.id, eff_disabled)
	res.focused = r.focused
	res.hovered = r.hovered
	res.pressed = r.pressed
	if !eff_disabled && (r.clicked || base_take_activate(cx, b.id)) {
		value^ = !value^
		res.changed = true
		core.mark_state_dirty(cx)
	}
	base_focus_ring(cx, b, opts.bg, !eff_disabled)
	name := opts.label
	if name == "" {
		name = "switch"
	}
	core.a11y_annotate_id(cx, b.id, .Checkbox, name, value^ ? "on" : "off")
	if opts.tip != "" && opts.label != "" {
		core.a11y_annotate_description_id(cx, b.id, opts.tip)
	}
	if draw != nil {
		draw(cx, value^, data)
	}
	if opts.tip != "" {
		core.box_tooltip(cx, b.id, opts.tip, eff_disabled, loc)
	}
	core.pop_box(cx)
	return
}

// ---------------------------------------------------------------- tabs base

Tabs_Base_Options :: struct {
	salt:            uintptr,
	size:            [2]Size_Spec,
	pad:             [4]f32,
	gap:             f32,
	bg:              [4]f32,
	border:          [4]f32,
	radius:          f32,
	tab_size:        [2]Size_Spec,
	tab_pad:         [4]f32,
	tab_gap:         f32,
	tab_radius:      f32,
	tab_bg:            [4]f32,
	tab_hover_bg:      [4]f32,
	tab_active_bg:     [4]f32,
	tab_active_shadow: f32, // DIP; > 0 adds subtle shadow on active tab
	tab_border:        [4]f32,
	tab_active_border: [4]f32,
	tab_font_size_dip: f32,
	label:             string,
	disabled:          []bool,
}

// Tabs_Base_State caches the tab Box_IDs so an arrow key can move the focus in
// the same frame it changes the active tab.
Tabs_Base_State :: struct {
	ids:   [32]core.Box_ID,
	count: int,
}

Tabs_Base_Draw :: #type proc(cx: ^Context, index: int, active, focused: bool, data: rawptr)

// tabs_base draws a focusable horizontal tab list. `active` is written by a
// click, and by Left/Right/Up/Down/Home/End while a tab owns the focus; disabled
// entries are skipped. The draw callback renders each tab's contents.
tabs_base :: proc(
	cx: ^Context,
	active: ^int,
	labels: []string,
	opts: Tabs_Base_Options = {},
	state: ^Tabs_Base_State = nil,
	draw: Tabs_Base_Draw = nil,
	data: rawptr = nil,
	loc := #caller_location,
) -> (changed: bool) {
	if cx == nil || cx.win == nil || active == nil || len(labels) == 0 {
		return false
	}
	the := cx.theme
	if active^ < 0 || active^ >= len(labels) {
		active^ = 0
	}
	flags: core.Box_Flags
	if opts.bg[3] > 0 {
		flags += {.Draw_Bg}
	}
	if opts.border[3] > 0 {
		flags += {.Draw_Border}
	}
	size := opts.size
	if size[0].kind == .Fixed && size[0].value == 0 && size[1].kind == .Fixed && size[1].value == 0 {
		size = {core.size_children(), core.size_children()}
	}
	row := core.push_box(cx, {
		label       = "tabs-base",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = size,
		padding     = opts.pad,
		gap         = opts.gap,
		align       = .Center,
		style       = {
			bg_color     = opts.bg,
			border_color = opts.border,
			border_width = opts.border[3] > 0 ? 1 : 0,
			corner_radii = {opts.radius, opts.radius, opts.radius, opts.radius},
		},
	}, loc)
	if row == nil {
		return false
	}
	if state != nil {
		state.count = min(len(labels), len(state.ids))
	}
	tab_size := opts.tab_size
	if tab_size[0].kind == .Fixed && tab_size[0].value == 0 && tab_size[1].kind == .Fixed && tab_size[1].value == 0 {
		tab_size = {core.size_children(), core.size_children()}
	}
	tab_font := opts.tab_font_size_dip > 0 ? opts.tab_font_size_dip : the.metrics.font_body

	// Roving tabindex: only the active tab (or first enabled tab if the active
	// one is disabled) receives .Focusable so Tab stops once in the tab list.
	focus_tab := active^
	if focus_tab < 0 || focus_tab >= len(labels) || (focus_tab < len(opts.disabled) && opts.disabled[focus_tab]) {
		focus_tab = -1
		for j in 0 ..< len(labels) {
			if j >= len(opts.disabled) || !opts.disabled[j] {
				focus_tab = j
				break
			}
		}
	}

	rtl := core.is_rtl(cx)
	for name, i in labels {
		disabled := i < len(opts.disabled) && opts.disabled[i]
		is_active := i == active^
		tab_flags := core.Box_Flags{.Clickable}
		if i == focus_tab && !disabled {
			tab_flags += {.Focusable}
		}
		bg := is_active ? opts.tab_active_bg : opts.tab_bg
		border := is_active ? opts.tab_active_border : opts.tab_border
		shadow: f32 = 0
		if bg[3] > 0 {
			tab_flags += {.Draw_Bg}
		}
		if border[3] > 0 {
			tab_flags += {.Draw_Border}
		}
		if is_active && opts.tab_active_shadow > 0 {
			tab_flags += {.Draw_Shadow}
			shadow = opts.tab_active_shadow
		}
		if disabled {
			tab_flags += {.Disabled}
		}
		tab := core.push_box(cx, {
			label       = "tab-base",
			salt        = opts.salt + uintptr(i) * 97 + 1,
			flags       = tab_flags,
			layout_axis = .Horizontal,
			size_spec   = tab_size,
			padding     = opts.tab_pad,
			gap         = opts.tab_gap,
			align       = .Center,
			justify     = .Center,
			style       = {
				bg_color      = bg,
				border_color  = border,
				border_width  = border[3] > 0 ? 1 : 0,
				shadow_sigma  = shadow,
				corner_radii  = {opts.tab_radius, opts.tab_radius, opts.tab_radius, opts.tab_radius},
				text_color    = is_active ? the.colors.fg : the.colors.fg_muted,
				font_size_dip = tab_font,
			},
			cursor = disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Pointer,
		}, loc)
		if tab == nil {
			continue
		}
		if state != nil && i < state.count {
			state.ids[i] = tab.id
		}
		r := core.response_of(cx, tab.id, disabled)
		if !disabled && !is_active && r.hovered {
			if opts.tab_hover_bg[3] > 0 {
				tab.flags += {.Draw_Bg}
				tab.style.bg_color = opts.tab_hover_bg
			} else if opts.tab_bg[3] > 0 {
				tab.style.bg_color = core.hover_color(the, opts.tab_bg)
			}
		}
		base_focus_ring(cx, tab, bg, !disabled)
		core.a11y_annotate_id(cx, tab.id, .Tab, name, is_active ? "selected" : "")
		if draw != nil {
			draw(cx, i, is_active, r.focused, data)
		}
		if !disabled {
			if r.clicked {
				if active^ != i {
					active^ = i
					changed = true
				}
				cx.win.focus_id = tab.id
				cx.win.focus_via_keyboard = false
				core.mark_state_dirty(cx)
			} else if r.focused {
				nav := base_take_nav(cx, tab.id, rtl)
				if nav != .None {
					target := -1
					n := len(labels)
					switch nav {
					case .Prev:
						for step in 1 ..< n {
							j := (i - step + n) % n
							if j >= len(opts.disabled) || !opts.disabled[j] {
								target = j
								break
							}
						}
					case .Next:
						for step in 1 ..< n {
							j := (i + step) % n
							if j >= len(opts.disabled) || !opts.disabled[j] {
								target = j
								break
							}
						}
					case .First:
						for j in 0 ..< n {
							if j >= len(opts.disabled) || !opts.disabled[j] {
								target = j
								break
							}
						}
					case .Last:
						for j := n - 1; j >= 0; j -= 1 {
							if j >= len(opts.disabled) || !opts.disabled[j] {
								target = j
								break
							}
						}
					case .None:
					}
					if target >= 0 && target != active^ {
						active^ = target
						changed = true
						core.mark_state_dirty(cx)
						if state != nil && target < state.count && state.ids[target] != 0 {
							cx.win.focus_id = state.ids[target]
						}
					}
				}
			}
		}
		core.pop_box(cx)
	}
	if opts.label != "" {
		core.a11y_annotate_id(cx, row.id, .List, opts.label, "")
	}
	core.rtl_mirror_children(cx, row)
	core.pop_box(cx)
	return
}

// ---------------------------------------------------------------- select base

Select_Base_Options :: struct {
	salt:      uintptr,
	width_dip: f32,
	pad:       [4]f32,
	gap:       f32,
	bg:        [4]f32,
	border:    [4]f32,
	radius:    f32,
	size:      [2]Size_Spec,
	disabled:  bool,
	label:     string,
	// Popup panel and item surfaces.
	popup_pad:        [4]f32,
	popup_gap:        f32,
	popup_bg:         [4]f32,
	popup_border:     [4]f32,
	popup_radius:     f32,
	item_pad:         [4]f32,
	item_gap:         f32,
	item_radius:      f32,
	item_bg:          [4]f32,
	item_highlight_bg: [4]f32,
	item_border:      [4]f32,
	item_font_size_dip: f32,
}

Select_Base_State :: struct {
	open:           bool,
	highlighted:    int,
	last_mouse_pos: [2]f32,
	mouse_tracked:  bool,
}

Select_Base_Trigger_Draw :: #type proc(cx: ^Context, selected: int, open, focused: bool, data: rawptr)
Select_Base_Item_Draw :: #type proc(cx: ^Context, index: int, selected, highlighted: bool, data: rawptr)

@(private)
Select_Key :: enum u8 {
	None,
	Prev,
	Next,
	First,
	Last,
	Choose,
}

@(private)
select_take_key :: proc(cx: ^Context, id: core.Box_ID) -> Select_Key {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return .None
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		key: Select_Key
		switch chord.vk_code {
		case core.VK_UP:
			key = .Prev
		case core.VK_DOWN:
			key = .Next
		case core.VK_HOME:
			key = .First
		case core.VK_END:
			key = .Last
		case core.VK_RETURN, core.VK_SPACE:
			key = .Choose
		case:
			continue
		}
		for j in i + 1 ..< cx.input.key_count {
			cx.input.key_chords[j - 1] = cx.input.key_chords[j]
		}
		cx.input.key_count -= 1
		cx.input.consumed = true
		return key
	}
	return .None
}

// select_base is a trigger + popup choosing an index. The trigger is drawn by
// draw_trigger and each popup row by draw_item; the base handles the click,
// open/close, arrow highlight, Enter choice, outside dismissal and Escape.
select_base :: proc(
	cx: ^Context,
	value: ^int,
	state: ^Select_Base_State,
	items: []string,
	opts: Select_Base_Options = {},
	draw_trigger: Select_Base_Trigger_Draw = nil,
	draw_item: Select_Base_Item_Draw = nil,
	data: rawptr = nil,
	loc := #caller_location,
) -> (changed: bool) {
	if cx == nil || cx.win == nil || value == nil || state == nil || len(items) == 0 {
		return false
	}
	the := cx.theme
	eff_disabled := opts.disabled || core.is_disabled(cx)
	if value^ < 0 || value^ >= len(items) {
		value^ = 0
	}
	size := opts.size
	if size[0].kind == .Fixed && size[0].value == 0 && size[1].kind == .Fixed && size[1].value == 0 {
		w_spec := opts.width_dip > 0 ? core.size_fixed(opts.width_dip) : core.size_children()
		size = {w_spec, core.size_fixed(the.metrics.control_h)}
	}
	flags := core.Box_Flags{.Clickable, .Focusable}
	if opts.bg[3] > 0 {
		flags += {.Draw_Bg}
	}
	if opts.border[3] > 0 {
		flags += {.Draw_Border}
	}
	if eff_disabled {
		flags += {.Disabled}
	}
	trigger := core.push_box(cx, {
		label       = "select-base",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = size,
		padding     = opts.pad,
		gap         = opts.gap,
		align       = .Center,
		style       = {
			bg_color      = opts.bg,
			border_color  = opts.border,
			border_width  = opts.border[3] > 0 ? 1 : 0,
			corner_radii  = {opts.radius, opts.radius, opts.radius, opts.radius},
			text_color    = the.colors.fg,
			font_size_dip = the.metrics.font_body,
		},
		cursor = eff_disabled ? core.Cursor_Shape.Not_Allowed : core.Cursor_Shape.Pointer,
	}, loc)
	if trigger == nil {
		return false
	}
	r := core.response_of(cx, trigger.id, eff_disabled)
	base_focus_ring(cx, trigger, opts.bg, !eff_disabled)
	selected := clamp(value^, 0, len(items) - 1)
	name := opts.label != "" ? opts.label : items[selected]
	core.a11y_annotate_id(cx, trigger.id, .Button, name, state.open ? "expanded" : "collapsed")
	if !eff_disabled && (r.clicked || base_take_activate(cx, trigger.id) || (!state.open && base_take_open_arrow(cx, trigger.id))) {
		state.open = !state.open
		if state.open {
			state.highlighted = selected
		} else {
			cx.win.focus_id = trigger.id
		}
		core.mark_state_dirty(cx)
	}
	if draw_trigger != nil {
		draw_trigger(cx, selected, state.open, r.focused, data)
	}
	anchor := core.box_prev_rect(cx, trigger.id)
	core.pop_box(cx)

	if !state.open || eff_disabled {
		return false
	}

	popup_style := core.Box_Style {
		bg_color     = opts.popup_bg[3] > 0 ? opts.popup_bg : the.colors.elevated,
		border_color = opts.popup_border[3] > 0 ? opts.popup_border : the.colors.border,
		border_width = 1,
		corner_radii = {opts.popup_radius, opts.popup_radius, opts.popup_radius, opts.popup_radius},
		shadow_sigma = 12,
		text_color   = the.colors.fg,
		font_size_dip = the.metrics.font_body,
	}
	frame := core.popup_begin(
		cx, anchor, .Rect_Below, {0, 4}, .Popup, .Transparent,
		true, true, popup_style, opts.salt + 1, loc,
	)
	if frame.id == 0 {
		state.open = false
		return false
	}
	if !frame.open {
		state.open = false
		core.popup_end(cx, frame)
		return false
	}

	if state.highlighted < 0 || state.highlighted >= len(items) {
		state.highlighted = selected
	}
	if frame.first {
		state.highlighted = selected
		state.last_mouse_pos = cx.input.mouse_pos
		state.mouse_tracked = cx.input.mouse_pos_valid
	}
	// The popup root owns focus (popup_begin moves it there on the first
	// frame), so it receives the arrows and Enter/Space before the page does.
	key := select_take_key(cx, frame.id)
	chosen := -1
	switch key {
	case .Prev:
		state.highlighted = (state.highlighted - 1 + len(items)) % len(items)
	case .Next:
		state.highlighted = (state.highlighted + 1) % len(items)
	case .First:
		state.highlighted = 0
	case .Last:
		state.highlighted = len(items) - 1
	case .Choose:
		chosen = state.highlighted
		state.open = false
	case .None:
	}

	trigger_w_dip := (anchor[2] - anchor[0]) / max(cx.dpi_scale, 0.01)
	popup_w := opts.width_dip > 0 ? opts.width_dip : max(trigger_w_dip, f32(120))
	mouse_moved := cx.input.mouse_pos_valid && (!state.mouse_tracked || cx.input.mouse_pos != state.last_mouse_pos)

	item_font := opts.item_font_size_dip > 0 ? opts.item_font_size_dip : the.metrics.font_body
	if chosen < 0 {
		if inner := core.push_box(cx, {
			label       = "select-popup-list",
			salt        = opts.salt + 2,
			layout_axis = .Vertical,
			size_spec   = {core.size_fixed(popup_w), core.size_children()},
			padding     = opts.popup_pad,
			gap         = opts.popup_gap,
		}, loc); inner != nil {
			for item, i in items {
				highlighted := i == state.highlighted
				bg := highlighted ? opts.item_highlight_bg : opts.item_bg
				item_flags := core.Box_Flags{.Clickable}
				if bg[3] > 0 {
					item_flags += {.Draw_Bg}
				}
				if opts.item_border[3] > 0 {
					item_flags += {.Draw_Border}
				}
				item_box := core.push_box(cx, {
					label       = "select-item",
					salt        = opts.salt + uintptr(i) * 53 + 3,
					flags       = item_flags,
					layout_axis = .Horizontal,
					size_spec   = {core.SIZE_GROW, core.size_children()},
					padding     = opts.item_pad,
					gap         = opts.item_gap,
					align       = .Center,
					style       = {
						bg_color      = bg,
						border_color  = opts.item_border,
						border_width  = opts.item_border[3] > 0 ? 1 : 0,
						corner_radii  = {opts.item_radius, opts.item_radius, opts.item_radius, opts.item_radius},
						text_color    = the.colors.fg,
						font_size_dip = item_font,
					},
					cursor = .Pointer,
				}, loc)
				if item_box == nil {
					continue
				}
				ir := core.response_of(cx, item_box.id)
				if key == .None && mouse_moved && ir.hovered && state.highlighted != i {
					state.highlighted = i
					highlighted = true
					if opts.item_highlight_bg[3] > 0 {
						item_box.flags += {.Draw_Bg}
						item_box.style.bg_color = opts.item_highlight_bg
					}
					core.mark_state_dirty(cx)
				}
				core.a11y_annotate_id(cx, item_box.id, .Menu_Item, item, i == selected ? "selected" : "")
				if draw_item != nil {
					draw_item(cx, i, i == selected, highlighted, data)
				}
				if ir.clicked {
					chosen = i
					state.open = false
				}
				core.pop_box(cx)
				if chosen >= 0 {
					break
				}
			}
			core.pop_box(cx)
		}
	}
	if cx.input.mouse_pos_valid {
		state.last_mouse_pos = cx.input.mouse_pos
		state.mouse_tracked = true
	}

	if chosen >= 0 {
		frame.open = false
	}
	core.popup_end(cx, frame)
	if chosen >= 0 {
		value^ = chosen
		changed = true
		cx.win.focus_id = trigger.id
		core.mark_state_dirty(cx)
	}
	return
}
