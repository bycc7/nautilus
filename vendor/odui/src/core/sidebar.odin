package odui_core

// The sectioned sidebar (a source list): captioned sections of icon + label
// rows with a single selection, where a section may collapse onto its header.
//
// Like the table, the caller owns everything that has meaning — the sections
// and their items, the selected id, the collapsed flags — and the widget
// reports what was clicked. It is not virtualized (a source list has tens of
// rows, not thousands); the rows scroll inside the bar when they outgrow it.
// The bar fills its parent's height, so give it a parent with a definite
// height.
//
// Row ids are (salt, item id): ids are the rows' business key and must be
// unique within the sidebar, like any salt.

SIDEBAR_HEADER_H_DIP :: f32(24)
SIDEBAR_ICON_DIP     :: f32(16)
SIDEBAR_CHEVRON_DIP  :: f32(12)
SIDEBAR_PAD_X_DIP    :: f32(8)

// Sidebar_Item is one row. `id` is the caller's key: it is what `selected`
// holds and what a click reports.
Sidebar_Item :: struct {
	label: string,
	icon:  Icon,
	id:    int,
}

// Sidebar_Section is one caption with its rows. Only the first
// len(Sidebar_State.collapsed) collapsible sections can collapse.
Sidebar_Section :: struct {
	title:       string,
	items:       []Sidebar_Item,
	collapsible: bool,
}

// Sidebar_State is the caller's sidebar state.
Sidebar_State :: struct {
	selected:  int, // the selected item's id; -1 = none
	collapsed: [16]bool, // per section index
}

// Sidebar_Options configures sidebar.
Sidebar_Options :: struct {
	width_dip: f32, // 0 = the parent's width
	row_h_dip: f32, // 0 = the theme's menu_item_h
	salt:      uintptr,
}

// Sidebar_Result reports one frame of sidebar.
Sidebar_Result :: struct {
	clicked:         int, // id of the row clicked this frame; -1 = none
	toggled_section: int, // index of the section whose header was clicked; -1 = none
	changed:         bool, // the selection or a section's collapse state changed
}

// sidebar draws `sections` under their captions. A collapsible section's
// header toggles st.collapsed[section] and reports toggled_section; clicking a
// row makes its id the selection and reports clicked. Both also set `changed`
// and rebuild the frame once, so the new state is what the user sees.
sidebar :: proc(
	cx: ^Context,
	sections: []Sidebar_Section,
	st: ^Sidebar_State,
	opts: Sidebar_Options = {},
	loc := #caller_location,
) -> (res: Sidebar_Result) {
	the := cx.theme
	res.clicked = -1
	res.toggled_section = -1
	if st == nil || len(sections) == 0 {
		return
	}
	row_h := opts.row_h_dip > 0 ? opts.row_h_dip : the.metrics.menu_item_h
	width := opts.width_dip > 0 ? size_fixed(opts.width_dip) : SIZE_GROW
	bar := push_box(cx, {
		label       = "sidebar",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {width, SIZE_GROW},
		flags       = {.Draw_Bg, .Clip},
		style       = {bg_color = the.colors.bg},
	}, loc)
	if bar == nil {
		return
	}
	a11y_annotate(cx, .List, "sidebar", "")
	// The rows scroll inside the bar. The scroll box is transport, not a node:
	// the List above owns the rows.
	view := push_scroll(cx, salt = opts.salt, axis = .Vertical, loc = loc)
	if view.handle.id == 0 {
		pop_box(cx)
		return
	}
	a11y_annotate(cx, .None, "", "")

	radius := the.metrics.radius_sm
	for sec, i in sections {
		section := push_box(cx, {
			label       = "sidebar-section",
			salt        = uintptr(i) + 1,
			layout_axis = .Vertical,
			size_spec   = {SIZE_GROW, SIZE_CHILDREN},
		}, loc)
		if section == nil {
			break
		}
		collapsible := sec.collapsible && i < len(st.collapsed)
		collapsed := collapsible && st.collapsed[i]
		if sec.title != "" || collapsible {
			header_flags := Box_Flags{}
			if collapsible {
				header_flags = {.Clickable, .Draw_Bg}
			}
			header := push_box(cx, {
				label       = "sidebar-header",
				layout_axis = .Horizontal,
				size_spec   = {SIZE_GROW, size_fixed(SIDEBAR_HEADER_H_DIP)},
				padding     = {SIDEBAR_PAD_X_DIP, 0, SIDEBAR_PAD_X_DIP, 0},
				gap         = the.metrics.space_xs,
				align       = .Center,
				flags       = header_flags,
				style       = {corner_radii = {radius, radius, radius, radius}},
			}, loc)
			if header != nil {
				// The toggle is decided before the node is annotated, so the
				// header reports the state this press produces.
				if collapsible && was_clicked(cx, header.id) > 0 {
					st.collapsed[i] = !st.collapsed[i]
					collapsed = st.collapsed[i]
					res.toggled_section = i
					res.changed = true
				}
				if collapsible {
					a11y_annotate(cx, .Button, sec.title, collapsed ? "collapsed" : "expanded")
					header.style.bg_color = sidebar_hover_bg(the, header.state)
				}
				if sec.title != "" {
					_ = sidebar_text(cx, sec.title, the.metrics.font_caption, the.colors.fg_muted, loc)
					if collapsible {
						// The header's Button node already names the section.
						a11y_annotate(cx, .None, "", "")
					}
				}
				if collapsible {
					sidebar_symbol(cx, collapsed ? .Chevron_Right : .Chevron_Down, SIDEBAR_CHEVRON_DIP, the.colors.fg_muted, loc)
				}
				pop_box(cx)
			}
		}
		if !collapsed {
			for item in sec.items {
				row := push_box(cx, {
					label       = "sidebar-row",
					salt        = uintptr(uint(item.id)) + 1,
					layout_axis = .Horizontal,
					size_spec   = {SIZE_GROW, size_fixed(row_h)},
					padding     = {SIDEBAR_PAD_X_DIP, 0, SIDEBAR_PAD_X_DIP, 0},
					gap         = the.metrics.space_sm,
					align       = .Center,
					flags       = {.Clickable, .Draw_Bg, .Clip},
					style       = {corner_radii = {radius, radius, radius, radius}},
				}, loc)
				if row == nil {
					break
				}
				// As with the header: decide first, so the row is painted and
				// announced with the state this press produces.
				selected := st.selected == item.id
				if was_clicked(cx, row.id) > 0 {
					res.clicked = item.id
					selected = true
					if st.selected != item.id {
						st.selected = item.id
						res.changed = true
					}
				}
				a11y_annotate(cx, .List_Item, item.label, selected ? "selected" : "")
				if selected {
					row.style.bg_color = the.colors.selection
				} else {
					row.style.bg_color = sidebar_hover_bg(the, row.state)
				}
				sidebar_symbol(cx, item.icon, SIDEBAR_ICON_DIP, the.colors.fg_muted, loc)
				if item.label != "" {
					_ = sidebar_text(cx, item.label, the.metrics.font_body, the.colors.fg, loc)
					// The row's List_Item node already carries the label.
					a11y_annotate(cx, .None, "", "")
				}
				pop_box(cx)
			}
		}
		pop_box(cx) // section
	}
	pop_box(cx) // scroll
	pop_box(cx) // sidebar
	if res.changed {
		mark_state_dirty(cx)
	}
	return
}

// sidebar_hover_bg is the background of a row or collapsible header under the
// pointer: the bar's own color lifted toward the foreground by the box's hover
// amount, so nothing snaps when the pointer arrives (hot_t eases in from 0).
// Returns transparent for a box that is not being hovered.
@(private)
sidebar_hover_bg :: proc(the: ^Theme, state: ^Cached_Box_State) -> [4]f32 {
	if state == nil {
		return {}
	}
	hover := clamp(state.hot_t, 0, 1)
	if hover <= 0.001 {
		return {}
	}
	return color_mix(the.colors.bg, the.colors.fg, 0.06 * hover)
}

// sidebar_text is one line that ellipsizes instead of overflowing the row.
@(private)
sidebar_text :: proc(cx: ^Context, text: string, size_dip: f32, color: [4]f32, loc := #caller_location) -> ^Box {
	return leaf(cx, {
		flags         = {.Draw_Text},
		size_spec     = {size_text(), size_text()},
		text_overflow = .Ellipsis,
		style         = {text_color = color, font_size_dip = size_dip},
		text          = text,
	}, loc)
}

// sidebar_symbol draws a built-in symbol. Unlike icon_leaf it does not set
// .Draw_Text: a symbol is not text, so the leaf derives no accessibility Label
// and the row's List_Item (or the header's Button) stays the row's only node.
@(private)
sidebar_symbol :: proc(cx: ^Context, icon: Icon, size_dip: f32, color: [4]f32, loc := #caller_location) {
	_ = leaf(cx, {
		icon      = icon,
		size_spec = {size_fixed(size_dip), size_fixed(size_dip)},
		style     = {text_color = color},
	}, loc)
}
