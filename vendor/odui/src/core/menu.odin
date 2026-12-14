package odui_core

import "base:runtime"

// §5 (M8): menus.
//
// menu_popup builds a popup-layer menu anchored to an owner rect: hover rows,
// keyboard navigation (Up/Down/Home/End/Left/Right/Enter/Space), separators,
// disabled, checked and radio entries, a right-aligned shortcut column and one
// level of submenus. menu_trigger wraps a button + menu.

// MyGo: MinWidth(t.Space(45)) on a 4 DIP spacing unit, Padding(t.Space(1)).
MENU_WIDTH_DIP :: f32(180)
MENU_PAD_DIP :: f32(4)
VK_RETURN :: 0x0D
VK_SPACE :: 0x20

Menu_Entry :: struct {
	label:     string,
	id:        int, // returned when picked
	disabled:  bool,
	shortcut:  string, // right-aligned, e.g. "Ctrl+O"
	checked:   bool,   // draws a Check, or a dot when radio, in the gutter
	separator: bool,   // a 1px divider; other fields ignored
	// Display-only radio mark. Exclusivity belongs to the caller: rebuild
	// entries with checked = (choice == value) whenever the menu is built.
	radio: bool,
	// One child level. nil / empty means a leaf. Slices must stay alive for
	// the duration of menu_popup. Submenus inside a child are ignored.
	submenu: []Menu_Entry,
}

Menu_Result :: struct {
	id:        int,
	picked:    bool,
	dismissed: bool,
	// Owning submenu entry id for a child pick; 0 for a top-level pick.
	parent_id: int,
}

@(private)
menu_next_enabled :: proc(entries: []Menu_Entry, start, dir: int) -> int {
	n := len(entries)
	if n == 0 {
		return -1
	}
	i := start
	for _ in 0 ..< n {
		i = (i + dir + n) % n
		if entries[i].separator || entries[i].disabled {
			continue
		}
		return i
	}
	return -1
}

@(private)
menu_has_submenu :: proc(entries: []Menu_Entry) -> bool {
	for e in entries {
		if e.separator || e.disabled {
			continue
		}
		if len(e.submenu) > 0 {
			return true
		}
	}
	return false
}

// menu_abandon_popup retires a child popup that was open on an earlier frame
// but is not rebuilt this frame. popup_end cannot be used because the child's
// boxes belong to a previous frame; this reproduces its state writes.
@(private)
menu_abandon_popup :: proc(cx: ^Context, id: Box_ID) {
	if id == 0 {
		return
	}
	st := cache_get(&cx.win.box_cache, id, cx.win.frame_index)
	if !st.popup_seen {
		return
	}
	cx.win.focus_id = st.saved_focus
	st.popup_seen = false
	st.saved_focus = 0
	st.row_cursor = -1
	st.submenu_anchor = 0
	st.submenu_popup = 0
}

menu_popup :: proc(
	cx: ^Context,
	entries: []Menu_Entry,
	anchor: [4]f32,
	salt: uintptr = 0,
	placement: Float_Anchor = .Rect_Below,
	offset: [2]f32 = {0, 4},
	width_dip: f32 = MENU_WIDTH_DIP,
	force_drawn: bool = false,
	loc := #caller_location,
) -> Menu_Result {
	// Native presentation takes precedence when the window is backed by a real
	// OS window, unless the caller explicitly requests an in-window popover
	// menu (MyGo's PopoverMenu / PopoverMenuButton).
	if !force_drawn && menu_backend_kind(cx) == .Native {
		items := menu_entries_to_items(entries)
		if len(entries) == 0 || items != nil {
			if native_res, shown := menu_native_popup(
				items, anchor, cx.dpi_scale, cx.win.native_handle,
			); shown {
				return native_res
			}
		}
	}

	return menu_popup_impl(
		cx, entries, anchor, salt, placement, offset, width_dip,
		0, false, -1, "menu", nil, loc,
	)
}

@(private)
menu_popup_impl :: proc(
	cx: ^Context,
	entries: []Menu_Entry,
	anchor: [4]f32,
	salt: uintptr,
	placement: Float_Anchor,
	offset: [2]f32,
	width_dip: f32,
	depth: int,
	reset_cursor: bool,
	initial_cursor: int,
	dialog_name: string,
	popup_id_out: ^Box_ID = nil,
	loc := #caller_location,
) -> Menu_Result {
	the := cx.theme
	rtl := is_rtl(cx)
	has_subs := depth == 0 && menu_has_submenu(entries)
	panel_r := the.metrics.radius_sm + 2

	f := popup_begin(
		cx,
		anchor,
		placement,
		offset,
		.Menu,
		depth == 0 ? Scrim_Kind.Transparent : Scrim_Kind.None,
		depth == 0 ? !has_subs : true,
		true,
		{
			bg_color         = the.colors.bg,
			border_color     = the.colors.border,
			border_width     = 1,
			corner_radii     = {panel_r, panel_r, panel_r, panel_r},
			shadow_sigma     = 10, // MyGo Shadow(0, 6, 20, 0, 0.18): blur 20 -> sigma 10
			shadow_offset_dip = {0, 6},
			shadow_color     = {0, 0, 0, 0.18},
		},
		salt,
		loc,
	)
	if f.id == 0 {
		return Menu_Result{dismissed = true}
	}
	if popup_id_out != nil {
		popup_id_out^ = f.id
	}
	a11y_annotate(cx, .Dialog, dialog_name, "")
	res := Menu_Result{dismissed = !f.open}

	st := cache_get(&cx.win.box_cache, f.id, cx.win.frame_index)
	if f.first {
		st.row_cursor = -1
		st.submenu_anchor = 0
		st.submenu_popup = 0
	}
	if reset_cursor {
		st.row_cursor = initial_cursor
	}
	child_was_open := st.submenu_popup != 0

	// A parent with submenus cannot let popup_begin dismiss on every press
	// outside its own rect: a child press is outside that rect by design.
	if depth == 0 && has_subs && !f.first && f.open {
		for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
			if !ev.down {
				continue
			}
			if rect_contains(st.prev_rect, ev.pos) {
				continue
			}
			if st.submenu_popup != 0 &&
			   rect_contains(box_prev_rect(cx, st.submenu_popup), ev.pos) {
				continue
			}
			f.open = false
			res.dismissed = true
			break
		}
	}

	key_handled := false
	keyboard_opened := false
	close_self := false
	if f.open && cx.win.focus_id == f.id && !cx.input.consumed {
		for chord in cx.input.key_chords[:cx.input.key_count] {
			if chord.mods != {} {
				continue
			}
			switch chord.vk_code {
			case VK_DOWN:
				st.row_cursor = menu_next_enabled(entries, st.row_cursor, 1)
				key_handled = true
			case VK_UP:
				st.row_cursor = menu_next_enabled(entries, st.row_cursor, -1)
				key_handled = true
			case VK_HOME:
				st.row_cursor = menu_next_enabled(entries, -1, 1)
				key_handled = true
			case VK_END:
				st.row_cursor = menu_next_enabled(entries, 0, -1)
				key_handled = true
			case VK_RIGHT, VK_LEFT:
				open_sub := rtl ? (chord.vk_code == VK_LEFT) : (chord.vk_code == VK_RIGHT)
				if open_sub {
					if st.row_cursor >= 0 && st.row_cursor < len(entries) {
						e := entries[st.row_cursor]
						if depth == 0 && !e.separator && !e.disabled && len(e.submenu) > 0 {
							st.submenu_anchor = 0
							keyboard_opened = true
						}
					}
				} else if depth > 0 {
					close_self = true
				}
				key_handled = true
			case VK_RETURN, VK_SPACE:
				if st.row_cursor >= 0 && st.row_cursor < len(entries) {
					e := entries[st.row_cursor]
					if !e.separator && !e.disabled {
						if depth == 0 && len(e.submenu) > 0 {
							st.submenu_anchor = 0
							keyboard_opened = true
						} else {
							res.id = e.id
							res.picked = true
						}
					}
				}
				key_handled = true
			}
			if res.picked || keyboard_opened || close_self {
				break
			}
		}
		if key_handled {
			cx.input.consumed = true
		}
	}
	if close_self {
		f.open = false
		res.dismissed = true
	}

	pointer_moved := cx.input.mouse_delta[0] != 0 || cx.input.mouse_delta[1] != 0
	submenu_requested := keyboard_opened
	close_submenu := false
	any_row_hot := false
	// MyGo shows a mark gutter only when the menu holds a check box or a radio
	// item; a mark is a 16 DIP box (t.Space(4)).
	has_marks := false
	for e in entries {
		if !e.separator && (e.radio || e.checked) {
			has_marks = true
			break
		}
	}
	_ = push_box(cx, {
		label       = "menu",
		layout_axis = .Vertical,
		size_spec   = {size_fixed(width_dip), size_children()},
		padding     = {MENU_PAD_DIP, MENU_PAD_DIP, MENU_PAD_DIP, MENU_PAD_DIP},
	}, loc)

	for entry, i in entries {
		if entry.separator {
			// MyGo: Height(1).Margin(t.Space(1), t.Space(2)).
			leaf(cx, {
				label     = "menu-sep",
				salt      = uintptr(i),
				size_spec = {SIZE_GROW, size_fixed(1)},
				margin    = {8, 4, 8, 4},
				flags     = {.Draw_Bg},
				style     = {bg_color = the.colors.border},
			}, loc)
			continue
		}
		has_sub := depth == 0 && len(entry.submenu) > 0
		row_flags := Box_Flags{.Draw_Bg}
		if !entry.disabled {
			row_flags += {.Clickable}
		}
		// MyGo: Row().AlignItems(Center).Gap(t.Space(2)).Padding(t.Space(1.5),
		// t.Space(2)).Radius(t.Radius).Shrink(0) — intrinsic height, 6/8 padding.
		row := push_box(cx, {
			label       = "menu-item",
			salt        = uintptr(i),
			flags       = row_flags,
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_children()},
			padding     = {8, 6, 8, 6},
			gap         = 8,
			align       = .Center,
			style       = {corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm}},
		}, loc)
		if row != nil {
			row_hot := f.open && !entry.disabled && cx.win.hot_id == row.id
			if row_hot {
				any_row_hot = true
			}
			row_clicked := f.open && !res.picked && !entry.disabled &&
			               was_clicked(cx, row.id) > 0

			if !key_handled && f.open && !res.picked {
				if row_hot && has_sub {
					if !child_was_open || (pointer_moved && st.row_cursor != i) {
						st.row_cursor = i
						st.submenu_anchor = row.id
						submenu_requested = true
						close_submenu = false
					}
				} else if row_hot && !has_sub && pointer_moved {
					if child_was_open && st.row_cursor != i {
						close_submenu = true
					}
					if st.row_cursor != i {
						old_cursor := st.row_cursor
						st.row_cursor = i
						if old_cursor >= 0 && old_cursor < i {
							mark_state_dirty(cx)
						}
					}
				}
			}
			if row_clicked {
				if has_sub {
					if !child_was_open || st.row_cursor != i {
						st.row_cursor = i
						st.submenu_anchor = row.id
						submenu_requested = true
						close_submenu = false
					}
				} else {
					res.id = entry.id
					res.picked = true
				}
			}
			if st.row_cursor == i && (child_was_open || submenu_requested) {
				st.submenu_anchor = row.id
			}
			if entry.label != "" || entry.shortcut != "" {
				a11y_annotate(cx, .Menu_Item, entry.label, entry.shortcut)
			}
			// MyGo's row faces: the accent with accent text for the row the
			// pointer or keys are on, SurfaceHover for the way into an open
			// submenu, and SurfaceHover under a disabled row. No fade.
			highlighted := !entry.disabled && (st.row_cursor == i || row_hot)
			expanded := has_sub && st.submenu_popup != 0 && st.row_cursor == i
			text_col := entry.disabled ? the.colors.fg_muted : the.colors.fg
			muted_col := the.colors.fg_muted
			if highlighted {
				if expanded {
					row.style.bg_color = the.colors.elevated
				} else {
					row.style.bg_color = the.colors.primary
					text_col = the.colors.on_primary
					muted_col = the.colors.on_primary
				}
			}
			if has_marks {
				mark := push_box(cx, {
					salt      = uintptr(i),
					size_spec = {size_fixed(16), size_fixed(16)},
					align     = .Center,
					justify   = .Center,
				}, loc)
				if mark != nil {
					if entry.checked {
						if entry.radio {
							// MyGo: d := r.W/4 (4 DIP), filled at radius d/2.
							_ = draw_circle(cx, {8, 8}, 2, text_col, loc)
						} else {
							// MyGo checkPath: 0.22/0.52 -> 0.42/0.71 -> 0.78/0.31.
							_ = draw_line(cx, {3.52, 8.32}, {6.72, 11.36}, 1.5, text_col, loc)
							_ = draw_line(cx, {6.72, 11.36}, {12.48, 4.96}, 1.5, text_col, loc)
						}
					}
					pop_box(cx)
				}
			}
			// The label takes the room left, down to none, so a long one ends
			// with an ellipsis rather than widening the menu.
			leaf(cx, {
				flags         = {.Draw_Text, .Text_Optical_Center},
				size_spec     = {size_grow(1), size_text()},
				text_overflow = .Ellipsis,
				style         = {
					text_color    = text_col,
					font_size_dip = the.metrics.font_body,
				},
				text          = entry.label,
			}, loc)
			if entry.shortcut != "" {
				leaf(cx, {
					flags     = {.Draw_Text, .Text_Optical_Center},
					size_spec = {size_text(), size_text()},
					margin    = rtl ? {0, 0, 16, 0} : {16, 0, 0, 0},
					style     = {text_color = muted_col, font_size_dip = the.metrics.font_body},
					text      = entry.shortcut,
				}, loc)
			}
			if has_sub {
				// MyGo: a t.Space(4) box with disclosurePath stroked at 1.5.
				chev := push_box(cx, {
					salt      = uintptr(i),
					size_spec = {size_fixed(16), size_fixed(16)},
					align     = .Center,
					justify   = .Center,
				}, loc)
				if chev != nil {
					if rtl {
						_ = draw_line(cx, {10, 4}, {6, 8}, 1.5, muted_col, loc)
						_ = draw_line(cx, {6, 8}, {10, 12}, 1.5, muted_col, loc)
					} else {
						_ = draw_line(cx, {6, 4}, {10, 8}, 1.5, muted_col, loc)
						_ = draw_line(cx, {10, 8}, {6, 12}, 1.5, muted_col, loc)
					}
					pop_box(cx)
				}
			}
			rtl_mirror_children(cx, row)
			pop_box(cx)
		}
	}
	pop_box(cx) // content

	if !key_handled && pointer_moved && !any_row_hot && !child_was_open && st.row_cursor != -1 {
		st.row_cursor = -1
		mark_state_dirty(cx)
	}

	if close_submenu {
		submenu_requested = false
	}
	open_index := st.row_cursor
	sub_valid := false
	if submenu_requested || child_was_open {
		if open_index >= 0 && open_index < len(entries) {
			e := entries[open_index]
			sub_valid = !e.separator && !e.disabled && len(e.submenu) > 0
		}
	}
	want_child := f.open && sub_valid && !res.picked && !close_submenu

	if child_was_open && !want_child {
		menu_abandon_popup(cx, st.submenu_popup)
		st.submenu_anchor = 0
		st.submenu_popup = 0
	} else if want_child {
		sub_entry := entries[open_index]
		child_anchor := box_prev_rect(cx, st.submenu_anchor)
		if child_anchor[2] <= child_anchor[0] || child_anchor[3] <= child_anchor[1] {
			child_anchor = box_prev_rect(cx, f.id)
		}
		if child_anchor[2] <= child_anchor[0] || child_anchor[3] <= child_anchor[1] {
			child_anchor = anchor
		}
		old_child := st.submenu_popup
		if child_was_open && submenu_requested {
			menu_abandon_popup(cx, old_child)
		}
		st.submenu_popup = 0
		child_initial := -1
		if keyboard_opened {
			child_initial = menu_next_enabled(sub_entry.submenu, -1, 1)
		}
		child_res := menu_popup_impl(
			cx,
			sub_entry.submenu,
			child_anchor,
			(salt ~ uintptr(0x9E3779B1)) | 1,
			rtl ? .Rect_Left : .Rect_Right,
			// MyGo: panel.Margin(-t.Space(1)-1, 0, 0, 0), i.e. 5 DIP above the
			// parent panel's top edge.
			{0, -5},
			width_dip,
			depth + 1,
			submenu_requested,
			child_initial,
			sub_entry.label != "" ? sub_entry.label : "menu",
			&st.submenu_popup,
			loc,
		)
		if child_res.picked {
			res = child_res
			res.parent_id = sub_entry.id
			f.open = false
			st.submenu_anchor = 0
			st.submenu_popup = 0
		} else if child_res.dismissed {
			if st.submenu_popup == 0 {
				menu_abandon_popup(cx, old_child)
			}
			st.submenu_anchor = 0
			st.submenu_popup = 0
		}
	}

	if res.picked {
		f.open = false
	}
	popup_end(cx, f)
	return res
}

// ---------------------------------------------------------------- native backend
//
// The drawn popup above is the fallback. A platform layer that owns a real
// window installs a Menu_Native_Backend once (macOS NSMenu, Win32
// TrackPopupMenu); menu_popup then presents the OS menu when the window has a
// native handle and falls back to the drawn path when headless or unsupported.
//
// Menu_Item is the platform-neutral tree the native backends consume. It has
// the same command id contract as Menu_Entry plus an optional callback and an
// arbitrary nesting depth. Slices stay owned by the caller; backends copy what
// they keep (NSMenu strings/items, HMENU strings), so no menu object may point
// back into a frame arena after the call returns.

// Menu_Standard names commands with an OS meaning. Native backends map them to
// their built-in action (NSMenuItem action selectors, standard Win32 ids); an
// item with command.id != 0 uses that id instead.
Menu_Standard :: enum u8 {
	None,
	About,
	Hide,
	Hide_Others,
	Show_All,
	Quit,
	Undo,
	Redo,
	Cut,
	Copy,
	Paste,
	Select_All,
	Minimize,
	Zoom,
	Close_Window,
	Toggle_Full_Screen,
	Help,
	Arrange_In_Front,
}

Menu_Command :: struct {
	id:        int,
	callback:  proc(user_data: rawptr),
	user_data: rawptr,
}

Menu_Item :: struct {
	label:     string,
	command:   Menu_Command, // id 0 = no callback command (group/standard item)
	disabled:  bool,
	checked:   bool,
	radio:     bool,
	separator: bool,
	shortcut:  string, // e.g. "Cmd+O"; native backends parse key equivalents
	standard:  Menu_Standard,
	// Any nesting depth. Empty means a leaf. Slices must stay alive for the
	// duration of the native call; the backend copies labels and structure.
	submenu:   []Menu_Item,
}

// Menu_Pick is the backend's synchronous popup result. parent_id is the
// owning submenu item's command id (0 for a top-level pick).
Menu_Pick :: struct {
	id:        int,
	picked:    bool,
	dismissed: bool,
	parent_id: int,
}

Menu_Native_Backend :: struct {
	// available is optional; nil with an installed backend means available.
	available:        proc() -> bool,
	popup:            proc(
		items: []Menu_Item,
		anchor: [4]f32,
		dpi_scale: f32,
		native_window: rawptr,
	) -> Menu_Pick,
	install_app_menu: proc(items: []Menu_Item) -> bool,
}

Menu_Backend_Kind :: enum u8 {
	Drawn,
	Native,
}

// Menu_Item_Ref points at one item of a flattened tree. depth is the submenu
// nesting level (0 for top-level) and parent_id is the nearest ancestor
// group's command id (0 when the parent has none).
Menu_Item_Ref :: struct {
	item:      ^Menu_Item,
	depth:     int,
	parent_id: int,
}

// The backend belongs to the UI thread: AppKit and Win32 menus are created and
// tracked there, and unit-test threads must not observe each other's presenter.
@(thread_local)
g_menu_native: Menu_Native_Backend

// g_menu_commands owns only the installed app menu's id -> callback table. It
// is rebuilt by menu_install_app_menu and holds no borrowed strings or menu
// objects, so replacing the app menu cannot leave a dangling native action.
@(thread_local)
g_menu_commands: [dynamic]Menu_Command

// menu_items_flatten appends `items` in pre-order, skipping separators. Group
// items are included so callers can rebuild the hierarchy; leaves carry the
// command ids. The caller owns `out` and decides when to delete it.
menu_items_flatten :: proc(items: []Menu_Item, out: ^[dynamic]Menu_Item_Ref) {
	menu_items_flatten_at(items, 0, 0, out)
}

@(private)
menu_items_flatten_at :: proc(items: []Menu_Item, depth, parent_id: int, out: ^[dynamic]Menu_Item_Ref) {
	for i in 0 ..< len(items) {
		item := &items[i]
		if item.separator {
			continue
		}
		append(out, Menu_Item_Ref{item = item, depth = depth, parent_id = parent_id})
		if len(item.submenu) > 0 {
			menu_items_flatten_at(item.submenu, depth + 1, item.command.id, out)
		}
	}
}

@(private)
menu_find_command :: proc(items: []Menu_Item, id: int) -> (Menu_Command, bool) {
	for i in 0 ..< len(items) {
		item := &items[i]
		if item.separator {
			continue
		}
		if item.command.id == id && item.command.callback != nil {
			return item.command, true
		}
		if len(item.submenu) > 0 {
			if cmd, ok := menu_find_command(item.submenu, id); ok {
				return cmd, true
			}
		}
	}
	return {}, false
}

@(private)
menu_parent_id :: proc(items: []Menu_Item, id, parent: int) -> (int, bool) {
	for i in 0 ..< len(items) {
		item := &items[i]
		if item.separator {
			continue
		}
		if item.command.id == id {
			return parent, true
		}
		if len(item.submenu) > 0 {
			if pid, ok := menu_parent_id(item.submenu, id, item.command.id); ok {
				return pid, true
			}
		}
	}
	return 0, false
}

// menu_native_install registers the process-wide native backend. The platform
// app layer calls it once at startup; tests install a recording backend.
menu_native_install :: proc(backend: Menu_Native_Backend) {
	if backend.popup == nil {
		menu_native_uninstall()
		return
	}
	g_menu_native = backend
}

menu_native_uninstall :: proc() {
	g_menu_native = {}
	clear(&g_menu_commands)
}

menu_native_available :: proc() -> bool {
	if g_menu_native.popup == nil {
		return false
	}
	if g_menu_native.available != nil {
		return g_menu_native.available()
	}
	return true
}

// menu_backend_kind reports which presenter menu_popup will use for `cx`.
// Headless windows (nil, or no native_handle) and callers opting into
// `drawn_menus` always draw in-window, so unit tests stay deterministic and
// apps can switch between native OS menus and themed popover menus at runtime.
menu_backend_kind :: proc(cx: ^Context) -> Menu_Backend_Kind {
	if cx == nil || cx.win == nil || cx.win.native_handle == nil {
		return .Drawn
	}
	if cx.drawn_menus || (cx.app != nil && cx.app.drawn_menus) {
		return .Drawn
	}
	return menu_native_available() ? .Native : .Drawn
}

// menu_native_popup presents an OS popup for `items` and routes the picked
// command's callback. shown=false means no native backend is installed; the
// caller should draw instead. On success the backend has consumed the call
// synchronously (NSMenu tracking / TrackPopupMenu).
menu_native_popup :: proc(
	items: []Menu_Item,
	anchor: [4]f32,
	dpi_scale: f32 = 1,
	native_window: rawptr = nil,
) -> (res: Menu_Result, shown: bool) {
	if !menu_native_available() {
		return {}, false
	}
	pick := g_menu_native.popup(items, anchor, dpi_scale, native_window)
	if pick.picked {
		if cmd, ok := menu_find_command(items, pick.id); ok {
			cmd.callback(cmd.user_data)
		}
		if pick.parent_id == 0 {
			if pid, ok := menu_parent_id(items, pick.id, 0); ok {
				pick.parent_id = pid
			}
		}
	}
	return Menu_Result{
		id        = pick.id,
		picked    = pick.picked,
		dismissed = pick.dismissed,
		parent_id = pick.parent_id,
	}, true
}

// menu_install_app_menu replaces the application menu. The backend builds its
// native objects immediately, so `items` may be transient. Callback commands
// are recorded by id for menu_command_invoke (WM_COMMAND / NSMenu action).
menu_install_app_menu :: proc(items: []Menu_Item) -> bool {
	if !menu_native_available() || g_menu_native.install_app_menu == nil {
		return false
	}
	if g_menu_commands.allocator.procedure == nil {
		g_menu_commands = make([dynamic]Menu_Command, 0, 16, runtime.default_allocator())
	}
	clear(&g_menu_commands)

	refs := make([dynamic]Menu_Item_Ref, 0, 16, runtime.default_allocator())
	defer delete(refs)
	menu_items_flatten(items, &refs)
	for r in refs {
		if r.item == nil || r.item.command.id == 0 {
			continue
		}
		append(&g_menu_commands, r.item.command)
	}

	ok := g_menu_native.install_app_menu(items)
	if !ok {
		clear(&g_menu_commands)
	}
	return ok
}

// menu_command_invoke delivers an app-menu command by id. Platform window
// procs and NSMenu action targets call it. Returns false when the id is not an
// installed app-menu command.
menu_command_invoke :: proc(id: int) -> bool {
	if id == 0 {
		return false
	}
	for cmd in g_menu_commands {
		if cmd.id != id {
			continue
		}
		if cmd.callback != nil {
			cmd.callback(cmd.user_data)
		}
		return true
	}
	return false
}

// menu_entries_to_items converts the drawn model for native presentation.
// Temporary storage is used because native popups track synchronously and
// return before the frame arena is rewound.
@(private)
menu_entries_to_items :: proc(entries: []Menu_Entry) -> []Menu_Item {
	if len(entries) == 0 {
		return nil
	}
	items := make([]Menu_Item, len(entries), context.temp_allocator)
	if items == nil {
		return nil
	}
	for entry, i in entries {
		items[i] = Menu_Item{
			label     = entry.label,
			command   = Menu_Command{id = entry.id},
			disabled  = entry.disabled,
			checked   = entry.checked,
			radio     = entry.radio,
			separator = entry.separator,
			shortcut  = entry.shortcut,
		}
		if len(entry.submenu) > 0 {
			items[i].submenu = menu_entries_to_items(entry.submenu)
		}
	}
	return items
}

// menu_trigger is the one-call dropdown button: it draws a secondary button
// with a right-side Chevron_Down indicator, toggles `open^` on click or
// Space/Enter/Down when focused, anchors the menu under itself and reports the
// picked entry.
menu_trigger :: proc(
	cx: ^Context,
	label: string,
	entries: []Menu_Entry,
	open: ^bool,
	salt: uintptr = 0,
	loc := #caller_location,
) -> Menu_Result {
	if open == nil {
		return {}
	}
	the := cx.theme
	eff_disabled := is_disabled(cx)
	base := eff_disabled ? color_mix(the.colors.surface, the.colors.bg, 0.45) : the.colors.surface
	fg := eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg
	chev_col := eff_disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Border}
	if eff_disabled {
		flags += {.Disabled}
	}
	r := the.metrics.radius_sm
	btn_box := push_box(cx, {
		label       = label,
		salt        = salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(the.metrics.control_h)},
		padding     = {14, 0, 14, 0},
		gap         = 6,
		align       = .Center,
		style       = {
			bg_color     = base,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {r, r, r, r},
		},
	}, loc)
	if btn_box == nil {
		return {}
	}
	btn := btn_box.id
	if btn_box.state != nil && !eff_disabled {
		hover := clamp(btn_box.state.hot_t, 0, 1)
		active := clamp(btn_box.state.active_t, 0, 1)
		// MyGo's button faces: Surface -> SurfaceHover -> SurfacePressed.
		c := color_mix(base, hover_color(the, base), hover)
		c = color_mix(c, pressed_color(the, base), active)
		btn_box.style.bg_color = c
	}
	if cx.win.focus_id == btn && cx.win.focus_via_keyboard && !eff_disabled {
		btn_box.style.border_color = focus_ring_color(the, base)
	}
	_ = leaf(cx, {
		flags     = {.Draw_Text},
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = fg,
			font_size_dip = the.metrics.font_body,
		},
		text = label,
	}, loc)
	a11y_annotate(cx, .None, "", "")
	// MyGo's menu-button chevron: a 10 DIP box with an 8x4 two-segment
	// stroke of 1.5, in the muted text color.
	chev := push_box(cx, {
		label     = "menu-trigger-chevron",
		size_spec = {size_fixed(10), size_fixed(10)},
		align     = .Center,
		justify   = .Center,
	}, loc)
	if chev != nil {
		_ = draw_line(cx, {1, 3}, {5, 7}, 1.5, chev_col, loc)
		_ = draw_line(cx, {5, 7}, {9, 3}, 1.5, chev_col, loc)
		pop_box(cx)
	}
	if !eff_disabled {
		if was_clicked(cx, btn) > 0 {
			open^ = !open^
			cx.win.focus_id = btn
		} else if !cx.input.consumed && cx.win.focus_id == btn && !open^ &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) || palette_take_key(cx, VK_DOWN)) {
			cx.win.focus_via_keyboard = true
			open^ = true
		}
	}
	if label != "" {
		a11y_annotate_id(cx, btn, .Button, label, open^ ? tr(cx, "expanded") : tr(cx, "collapsed"))
	}
	rtl_mirror_children(cx, btn_box)
	pop_box(cx)

	if !open^ || eff_disabled {
		return {}
	}
	anchor := box_prev_rect(cx, btn)
	res := menu_popup(cx, entries, anchor, salt, .Rect_Below, {0, 4}, MENU_WIDTH_DIP, false, loc)
	if res.picked {
		open^ = false
		mark_state_dirty(cx)
	} else if res.dismissed {
		open^ = false
	}
	return res
}
