package odui_core

// §19 (M14): second extension batch — pure Box compositions over the M8/M13
// widgets (Actions, Choices, Containers). No new primitive kinds, no heap
// allocation inside a frame, caller-owned state. The batch closes the
// actionable part of the component gap recorded in
// docs/ryugi/specs/2026-11-26-component-gap-ledger.md:
//   link, avatar, toolbar_begin/end, split_button, rating, toggle_group,
//   checkbox_group.
//
// Conventions follow widgets_ext.odin: `loc` is forwarded to every box,
// stable per-item `salt` keeps ids distinct inside a group, and every
// state-mutating widget gates on was_clicked (which already honours
// cx.input.consumed, so the optional rebuild pass never fires twice).

import "core:fmt"
import "core:math"
import "core:strings"
import "core:unicode/utf8"

// ---------------------------------------------------------------- link

// Link_On_Click runs once per link press. `user_data` is whatever the caller
// passed to link; Odin has no closures, so this is how a link reaches its
// page state. The link also returns `clicked`, which is enough for the common
// `if link(cx, "Docs") { ... }` form.
Link_On_Click :: #type proc(user_data: rawptr)

// link draws text as a hyperlink: accent-colored, underlined while hovered or
// keyboard-focused, pointer cursor, and reporting a click once per activation.
link :: proc(
	cx: ^Context,
	text: string,
	on_click: Link_On_Click = nil,
	user_data: rawptr = nil,
	salt: uintptr = 0,
	loc := #caller_location,
) -> (clicked: bool) {
	the := cx.theme
	eff_disabled := is_disabled(cx)
	flags := Box_Flags{.Clickable, .Focusable, .Draw_Text}
	if eff_disabled {
		flags += {.Disabled}
	}
	fg := eff_disabled ? disabled_color(the, the.colors.primary) : the.colors.primary
	b := leaf(cx, {
		label     = "link",
		salt      = salt,
		flags     = flags,
		cursor    = eff_disabled ? .Default : .Pointer,
		size_spec = {size_text(), size_text()},
		style     = {
			text_color    = fg,
			font_size_dip = the.metrics.font_body,
			corner_radii  = {2, 2, 2, 2},
		},
		text = text,
	}, loc)
	if b == nil {
		return false
	}
	if text != "" {
		a11y_annotate(cx, .Button, text, tr(cx, "link"))
	}
	kb_focused := !eff_disabled && cx.win.focus_id == b.id && cx.win.focus_via_keyboard
	if !eff_disabled && (cx.win.hot_id == b.id || kb_focused) {
		b.text_underline = {0, len(text)}
		b.style.underline_color = fg
	}
	if kb_focused {
		b.flags += {.Draw_Border}
		b.style.border_width = max(f32(1), cx.dpi_scale)
		b.style.border_color = focus_ring_color(the, {})
	}
	if !eff_disabled {
		if was_clicked(cx, b.id) > 0 {
			clicked = true
		} else if !cx.input.consumed && cx.win.focus_id == b.id &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
			cx.win.focus_via_keyboard = true
			clicked = true
		}
	}
	if clicked && on_click != nil {
		on_click(user_data)
	}
	return clicked
}

// ---------------------------------------------------------------- avatar

@(private)
avatar_hsl_to_linear :: proc(h_deg, s, l: f32) -> [4]f32 {
	h := h_deg - math.floor(h_deg / 360.0) * 360.0
	c := (1 - abs(2 * l - 1)) * s
	hp := h / 60.0
	x := c * (1 - abs(math.mod(hp, 2) - 1))
	r1, g1, b1: f32
	switch int(hp) {
	case 0:
		r1, g1, b1 = c, x, 0
	case 1:
		r1, g1, b1 = x, c, 0
	case 2:
		r1, g1, b1 = 0, c, x
	case 3:
		r1, g1, b1 = 0, x, c
	case 4:
		r1, g1, b1 = x, 0, c
	case:
		r1, g1, b1 = c, 0, x
	}
	m := l - c * 0.5
	return {
		srgb_to_linear(clamp(r1 + m, 0, 1)),
		srgb_to_linear(clamp(g1 + m, 0, 1)),
		srgb_to_linear(clamp(b1 + m, 0, 1)),
		1,
	}
}

@(private)
avatar_bg_color :: proc(the: ^Theme, name: string) -> [4]f32 {
	if len(name) == 0 {
		return the.colors.primary
	}
	h: u32 = 2166136261
	for i in 0 ..< len(name) {
		h = (h ~ u32(name[i])) * 16777619
	}
	// MyGo's Avatar: hue = FNV-1a(name) % 360 at HSL(0.45, 0.55).
	return avatar_hsl_to_linear(f32(h % 360), 0.45, 0.55)
}

@(private)
avatar_upper_ascii :: proc(r: rune) -> rune {
	if r >= 'a' && r <= 'z' {
		return r - 32
	}
	return r
}

// avatar_extract_initials turns "Ada Lovelace" into "AL" while preserving
// short 1-2 character codes like "AL" or "AB" verbatim with zero allocation.
@(private)
avatar_extract_initials :: proc(name: string) -> string {
	trimmed := strings.trim_space(name)
	if len(trimmed) == 0 {
		return ""
	}
	has_space := false
	for i in 0 ..< len(trimmed) {
		if trimmed[i] == ' ' || trimmed[i] == '\t' {
			has_space = true
			break
		}
	}
	if !has_space {
		if utf8.rune_count_in_string(trimmed) <= 2 {
			return trimmed
		}
		buf := make([]u8, 8, context.temp_allocator)
		n := 0
		count := 0
		for r in trimmed {
			bytes, w := utf8.encode_rune(avatar_upper_ascii(r))
			if n + w <= len(buf) {
				copy(buf[n:], bytes[:w])
				n += w
			}
			count += 1
			if count >= 2 {
				break
			}
		}
		return string(buf[:n])
	}
	// Multi-word name: first rune of first word + first rune of last word.
	first_r: rune = 0
	last_r: rune = 0
	in_word := false
	for r in trimmed {
		if r == ' ' || r == '\t' {
			in_word = false
			continue
		}
		if !in_word {
			in_word = true
			if first_r == 0 {
				first_r = avatar_upper_ascii(r)
			} else {
				last_r = avatar_upper_ascii(r)
			}
		}
	}
	buf := make([]u8, 8, context.temp_allocator)
	n := 0
	if first_r != 0 {
		b1, w1 := utf8.encode_rune(first_r)
		copy(buf[n:], b1[:w1])
		n += w1
	}
	if last_r != 0 {
		b2, w2 := utf8.encode_rune(last_r)
		if n + w2 <= len(buf) {
			copy(buf[n:], b2[:w2])
			n += w2
		}
	}
	return string(buf[:n])
}

// avatar shows a person as an image or as their initials. `size_dip` is the
// square extent (31.5 when <= 0, mygo's 2.25x body font). With an image the
// box draws the texture with .Cover; without one it is a round colored chip
// whose hue comes from the FNV-1a hash of the name, extracting initials from
// full names like "Ada Lovelace" -> "AL". `tip` is the hover tooltip (pass
// the full name when `initials` is one).
avatar :: proc(
	cx: ^Context,
	initials: string,
	image: ^Image = nil,
	size_dip: f32 = 31.5,
	salt: uintptr = 0,
	tip: string = "",
	loc := #caller_location,
) -> ^Box {
	the := cx.theme
	size := size_dip > 0 ? size_dip : 31.5
	r := size * 0.5
	if image != nil && image.srv != nil && image.width > 0 && image.height > 0 {
		flags := Box_Flags{.External_RGBA}
		params: [2]f32
		if image.format == .Gray16 {
			flags = {.External_Gray16}
			params = {1, 0.5}
		}
		b := leaf(cx, {
			label      = "avatar",
			salt       = salt,
			flags      = flags,
			size_spec  = {size_fixed(size), size_fixed(size)},
			ext_srv    = image.srv,
			ext_size   = {f32(image.width), f32(image.height)},
			ext_params = params,
			image_fit  = .Cover,
			style      = {
				corner_radii = {r, r, r, r},
			},
		}, loc)
		if b != nil && initials != "" {
			a11y_annotate(cx, .Image, initials, "")
		}
		if b != nil && tip != "" {
			box_tooltip(cx, b.id, tip, false, loc)
		}
		return b
	}
	display := avatar_extract_initials(initials)
	bg := avatar_bg_color(the, initials)
	fg := the.colors.on_primary
	b := leaf(cx, {
		label       = "avatar",
		salt        = salt,
		flags       = {.Draw_Bg, .Draw_Text},
		size_spec   = {size_fixed(size), size_fixed(size)},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			bg_color      = bg,
			text_color    = fg,
			font_size_dip = max(9, size * 0.4),
			font_weight   = 600,
			corner_radii  = {r, r, r, r},
		},
		text = display,
	}, loc)
	if b != nil && initials != "" {
		a11y_annotate(cx, .Image, initials, "")
	}
	return b
}

// ---------------------------------------------------------------- toolbar

Toolbar_Options :: struct {
	height_dip:    f32, // 0 = control_h + 2 * space_sm
	pad_x:         f32, // 0 = space_md
	pad_y:         f32, // 0 = space_sm
	gap:           f32, // 0 = space_sm
	bordered:      bool, // true = rounded bordered card toolbar with bg fill
	radius:        f32,  // 0 = radius_md (8) when bordered is true
	max_width_dip: f32,  // overflow budget; 0 = the bar's own width
	state:         ^Toolbar_State, // enables toolbar_item overflow
}

TOOLBAR_MAX_ITEMS :: 32

Toolbar_Item_Record :: struct {
	label:      string,
	salt:       uintptr,
	disabled:   bool,
	width_px:   f32, // last measured button width (0 = unmeasured)
	overflowed: bool,
}

// Toolbar_State is the caller-owned overflow model for one toolbar: item
// records, whether the overflow menu is open, and the last overflow pick.
// Widths come from the previous frame's layout, so the split settles one
// frame after items change size or the bar resizes.
Toolbar_State :: struct {
	open:     bool,
	count:    int,
	used_px:  f32, // right edge of the last drawn item, minus origin_px
	origin_px: f32, // bar content-left edge (physical px, previous frame)
	gap_px:   f32,
	avail_px: f32,
	salt:     uintptr,
	picked:   int, // item index picked from the overflow menu, -1 = none
	items:    [TOOLBAR_MAX_ITEMS]Toolbar_Item_Record,
	entries:  [TOOLBAR_MAX_ITEMS]Menu_Entry,
}

Toolbar_Item_Opts :: struct {
	salt:     uintptr,
	disabled: bool,
	on:       bool, // toggle state, passed to the draw proc (ghost items ignore it)
	tip:      string,
}

// Toolbar_Draw_Item draws one toolbar item and reports (clicked, id). The
// library owns placement and overflow; the item's look stays the caller's.
Toolbar_Draw_Item :: #type proc(cx: ^Context, label: string, salt: uintptr, disabled: bool, on: bool, tip: string) -> (clicked: bool, id: Box_ID)

// toolbar_begin opens a horizontal bar with padding and gap. When `bordered`
// is false (default), it renders a flat surface bar with a 1 DIP bottom border
// leaf appended by toolbar_end. When `bordered` is true, it renders a rounded
// bordered toolbar card (`bg` + 1px border + radius).
toolbar_begin :: proc(cx: ^Context, opts: Toolbar_Options = {}, salt: uintptr = 0, loc := #caller_location) -> ^Box {
	the := cx.theme
	pad_x := opts.pad_x > 0 ? opts.pad_x : the.metrics.space_md
	pad_y := opts.pad_y > 0 ? opts.pad_y : the.metrics.space_sm
	gap := opts.gap > 0 ? opts.gap : the.metrics.space_sm
	h := opts.height_dip > 0 ? opts.height_dip : the.metrics.control_h + pad_y * 2

	outer := push_box(cx, {
		label       = "toolbar",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {SIZE_GROW, size_children()},
		gap         = 0,
	}, loc)
	if outer == nil {
		return nil
	}
	bar_flags := Box_Flags{.Draw_Bg}
	bar_style := Box_Style{bg_color = the.colors.surface}
	if opts.bordered {
		r := opts.radius > 0 ? opts.radius : the.metrics.radius_md
		bar_flags += {.Draw_Border}
		bar_style = {
			bg_color     = the.colors.bg,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {r, r, r, r},
		}
	}
	bar := push_box(cx, {
		label       = "toolbar-bar",
		layout_axis = .Horizontal,
		size_spec   = {SIZE_GROW, size_fixed(h)},
		padding     = {pad_x, pad_y, pad_x, pad_y},
		gap         = gap,
		align       = .Center,
		flags       = bar_flags,
		style       = bar_style,
	}, loc)
	if bar == nil {
		pop_box(cx) // outer
		return nil
	}
	if bar.state != nil {
		bar.state.toolbar = opts.state
	}
	if opts.state != nil {
		st := opts.state
		st.count = 0
		st.used_px = 0
		st.origin_px = 0
		st.picked = -1
		st.salt = salt
		st.gap_px = gap * max(cx.dpi_scale, 0.01)
		if opts.max_width_dip > 0 {
			st.avail_px = opts.max_width_dip * max(cx.dpi_scale, 0.01)
			if bar.state != nil && bar.state.prev_rect[2] > bar.state.prev_rect[0] {
				st.origin_px = bar.state.prev_rect[0] + pad_x * max(cx.dpi_scale, 0.01)
			}
		} else if bar.state != nil {
			if w := bar.state.prev_rect[2] - bar.state.prev_rect[0]; w > 0 {
				st.avail_px = w
				st.origin_px = bar.state.prev_rect[0] + pad_x * max(cx.dpi_scale, 0.01)
			}
		}
	}
	return bar
}

// toolbar_item_draw draws one item through `draw` in the bar opened by
// toolbar_begin with `opts.state` set, and reports its click. An item whose
// measured width no longer fits the bar's budget is not drawn in the bar; it
// joins the "»" overflow menu instead (as a plain label row), and picking it
// there surfaces through toolbar_overflow_picked after toolbar_end.
toolbar_item_draw :: proc(cx: ^Context, st: ^Toolbar_State, label: string, opts: Toolbar_Item_Opts, draw: Toolbar_Draw_Item, loc := #caller_location) -> bool {
	eff_disabled := opts.disabled || is_disabled(cx)
	if st == nil {
		clicked, _ := draw(cx, label, opts.salt, eff_disabled, opts.on, opts.tip)
		return clicked
	}
	if st.count >= TOOLBAR_MAX_ITEMS {
		clicked, _ := draw(cx, label, opts.salt, eff_disabled, opts.on, opts.tip)
		return clicked
	}
	idx := st.count
	st.count += 1
	rec := &st.items[idx]
	rec.label = label
	rec.salt = opts.salt
	rec.disabled = eff_disabled
	rec.overflowed = false
	if st.avail_px > 0 && rec.width_px > 0 {
		// Separator content drawn between items is not registered, so keep
		// a second gap of slack on top of the » button reserve.
		reserve := f32(26) * max(cx.dpi_scale, 0.01) + 2 * st.gap_px
		need := rec.width_px
		if st.used_px > 0 {
			need += st.gap_px
		}
		if st.used_px + need > st.avail_px - reserve {
			rec.overflowed = true
			return false
		}
	}
	clicked, id := draw(cx, label, opts.salt, eff_disabled, opts.on, opts.tip)
	if id != 0 {
		stb := cache_get(&cx.win.box_cache, id, cx.win.frame_index)
		if stb != nil {
			if w := stb.prev_rect[2] - stb.prev_rect[0]; w > 0 {
				rec.width_px = w
			}
			// Usage follows the actual laid-out right edge, so unregistered
			// content between items (separators) counts too.
			if right := stb.prev_rect[2] - st.origin_px; right > st.used_px {
				st.used_px = right
			}
		}
	}
	return clicked
}

@(private)
toolbar_ghost_item :: proc(cx: ^Context, label: string, salt: uintptr, disabled: bool, on: bool, tip: string) -> (bool, Box_ID) {
	_ = on
	id: Box_ID
	clicked := button(cx, label, salt, 0, .Ghost, disabled, tip, &id)
	return clicked, id
}

// toolbar_item draws one ghost button; see toolbar_item_draw.
toolbar_item :: proc(cx: ^Context, st: ^Toolbar_State, label: string, opts: Toolbar_Item_Opts = {}, loc := #caller_location) -> bool {
	return toolbar_item_draw(cx, st, label, opts, toolbar_ghost_item, loc)
}

// toolbar_overflow_picked returns the registration index of the item last
// picked from the overflow menu, or -1; reading it clears it.
toolbar_overflow_picked :: proc(st: ^Toolbar_State) -> int {
	if st == nil {
		return -1
	}
	picked := st.picked
	st.picked = -1
	return picked
}

// toolbar_end closes the bar opened by toolbar_begin and appends the bottom
// border for non-bordered toolbars. Must be called only when toolbar_begin
// returned non-nil.
toolbar_end :: proc(cx: ^Context, loc := #caller_location) {
	the := cx.theme
	bordered := false
	if cx.parent_depth > 0 {
		bar := cx.parent_stack[cx.parent_depth]
		if bar != nil {
			bordered = .Draw_Border in bar.flags
			// Overflow: items that did not fit leave through a "»" menu.
			if bar.state != nil && bar.state.toolbar != nil {
				st := bar.state.toolbar
				n_over := 0
				for i in 0 ..< st.count {
					rec := st.items[i]
					if rec.overflowed && n_over < TOOLBAR_MAX_ITEMS {
						st.entries[n_over] = {label = rec.label, id = i, disabled = rec.disabled}
						n_over += 1
					}
				}
				if n_over > 0 {
					anchor_id: Box_ID
					chev := is_rtl(cx) ? "«" : "»"
					if button(cx, chev, st.salt ~ 0x4F56, 0, .Ghost, false, tr(cx, "More"), &anchor_id, loc) {
						st.open = !st.open
					}
					if st.open {
						rect: [4]f32
						if anchor_id != 0 {
							stb := cache_get(&cx.win.box_cache, anchor_id, cx.win.frame_index)
							if stb != nil {
								rect = stb.prev_rect
							}
						}
						res := menu_popup(cx, st.entries[:n_over], rect, st.salt ~ 0x4F57, .Rect_Below, {0, 4}, MENU_WIDTH_DIP, false, loc)
						if res.picked {
							st.picked = res.id
							st.open = false
						} else if res.dismissed {
							st.open = false
						}
					}
				} else {
					st.open = false
				}
			}
			rtl_mirror_children(cx, bar)
		}
	}
	pop_box(cx) // bar
	if !bordered {
		_ = leaf(cx, {
			label     = "toolbar-border",
			size_spec = {SIZE_GROW, size_fixed(1)},
			flags     = {.Draw_Bg},
			style     = {bg_color = the.colors.border},
		}, loc)
	}
	pop_box(cx) // outer
}

// ---------------------------------------------------------------- split button

// split_button is a label joined to an arrow, as "Save" and "Save As…".
// It draws both halves inside one shared rounded border with a 1px inner
// separator: `clicked` is the main action, `arrow_clicked` asks the caller to
// open its menu anchored to `id_out`.
split_button :: proc(
	cx: ^Context,
	label: string,
	salt: uintptr = 0,
	disabled: bool = false,
	id_out: ^Box_ID = nil,
	height_dip: f32 = 0,
	flat: bool = false,
	loc := #caller_location,
) -> (clicked, arrow_clicked: bool) {
	the := cx.theme
	if id_out != nil {
		id_out^ = 0
	}
	eff_disabled := disabled || is_disabled(cx)
	rtl := is_rtl(cx)
	base := the.colors.surface
	border := the.colors.border
	if flat {
		base = {}
		border = {}
	}
	text := the.colors.fg
	if eff_disabled {
		base = color_mix(base, the.colors.bg, 0.45)
		text = disabled_color(the, the.colors.fg)
	}
	r := the.metrics.radius_sm
	r_in := flat ? r : max(f32(0), r - 1)
	hover_bg := the.colors.elevated
	if color_is(hover_bg, the.colors.surface, 0.005) {
		hover_bg = hover_color(the, the.colors.surface)
	}
	press_bg := pressed_color(the, the.colors.surface)
	seg_hover_bg := flat ? color_mix(hover_bg, press_bg, 0.5) : hover_bg

	row := push_box(cx, {
		label       = "split-button",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(height_dip > 0 ? height_dip : the.metrics.control_h)},
		padding     = flat ? [4]f32{0, 0, 0, 0} : [4]f32{1, 1, 1, 1},
		gap         = 0,
		flags       = flat ? Box_Flags{.Draw_Bg, .Clip} : Box_Flags{.Draw_Bg, .Draw_Border, .Clip},
		style       = {
			bg_color     = base,
			border_color = border,
			border_width = flat ? 0 : 1,
			corner_radii = {r, r, r, r},
		},
	}, loc)
	if row == nil {
		return false, false
	}
	main_flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Text, .Text_Optical_Center}
	arrow_flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg}
	if eff_disabled {
		main_flags += {.Disabled}
		arrow_flags += {.Disabled}
	}
	main_radii := rtl ? [4]f32{0, r_in, r_in, 0} : [4]f32{r_in, 0, 0, r_in}
	main := push_box(cx, {
		label       = label,
		salt        = 1,
		flags       = main_flags,
		size_spec   = {size_text(), SIZE_GROW},
		// MyGo's buttons: 14 DIP side padding in a page, 10 in a toolbar
		// (styleButton's toolbarButtons branch).
		padding     = flat ? [4]f32{10, 0, 10, 0} : [4]f32{14, 0, 14, 0},
		text_align  = .Center,
		text_valign = .Center,
		style       = {
			bg_color      = {},
			corner_radii  = main_radii,
			text_color    = text,
			font_size_dip = the.metrics.font_body,
		},
		text = label,
	}, loc)
	if main == nil {
		pop_box(cx) // row
		return false, false
	}
	if label != "" {
		a11y_annotate(cx, .Button, label, tr(cx, "split button"))
	}
	if id_out != nil {
		id_out^ = main.id
	}
	main_hover: f32 = 0
	main_active: f32 = 0
	if !eff_disabled {
		if main.state != nil {
			main_hover = clamp(main.state.hot_t, 0, 1)
			main_active = clamp(main.state.active_t, 0, 1)
		}
		if cx.win.hot_id == main.id {
			main_hover = 1
		}
		if cx.win.pointer_capture == main.id && .Left in cx.input.buttons_down {
			main_active = 1
		}
		if main_hover > 0.001 || main_active > 0.001 {
			c := color_mix([4]f32{}, seg_hover_bg, main_hover)
			c = color_mix(c, press_bg, main_active)
			main.style.bg_color = c
		}
	}
	if !eff_disabled {
		if was_clicked(cx, main.id) > 0 {
			clicked = true
		} else if !cx.input.consumed && cx.win.focus_id == main.id &&
		          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
			cx.win.focus_via_keyboard = true
			clicked = true
		}
	}
	pop_box(cx) // main

	// The arrow half: a separator on the seam side + MyGo's chevron (a 10 DIP
	// box with an 8x4 two-segment stroke of 1.5, in the muted text color). In
	// a flat (toolbar) split the whole group lights up on hover of either half
	// and reveals the seam separator, with the hovered half a shade deeper
	// (matching MyGo's styleSplitGroup + styleSplitLine).
	arrow_radii := rtl ? [4]f32{r_in, 0, 0, r_in} : [4]f32{0, r_in, r_in, 0}
	arrow := push_box(cx, {
		label       = "split-button-arrow",
		salt        = 2,
		flags       = arrow_flags,
		layout_axis = .Horizontal,
		size_spec   = {size_fixed(27), SIZE_GROW},
		align       = .Center,
		style       = {
			bg_color     = {},
			corner_radii = arrow_radii,
		},
	}, loc)
	arrow_hover: f32 = 0
	arrow_active: f32 = 0
	sep_box: ^Box
	if arrow != nil {
		if id_out != nil {
			// Anchor the dropdown menu below the arrow segment, matching MyGo's
			// share.Arrow.Menu / create.Arrow.PopoverMenuButton.
			id_out^ = arrow.id
		}
		if !eff_disabled {
			if arrow.state != nil {
				arrow_hover = clamp(arrow.state.hot_t, 0, 1)
				arrow_active = clamp(arrow.state.active_t, 0, 1)
			}
			if cx.win.hot_id == arrow.id {
				arrow_hover = 1
			}
			if cx.win.pointer_capture == arrow.id && .Left in cx.input.buttons_down {
				arrow_active = 1
			}
			if arrow_hover > 0.001 || arrow_active > 0.001 {
				c := color_mix([4]f32{}, seg_hover_bg, arrow_hover)
				c = color_mix(c, press_bg, arrow_active)
				arrow.style.bg_color = c
			}
		}
		// 1px inner vertical separator on the seam side (mirrored automatically in RTL).
		sep_box = leaf(cx, {
			label     = "split-button-sep",
			size_spec = {size_fixed(1), SIZE_GROW},
			flags     = flat ? Box_Flags{} : {.Draw_Bg},
			style     = {bg_color = the.colors.border},
		}, loc)
		icon_wrap := push_box(cx, {
			label       = "split-button-icon",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, SIZE_GROW},
			align       = .Center,
			justify     = .Center,
		}, loc)
		if icon_wrap != nil {
			chev_col := eff_disabled ? disabled_color(the, the.colors.fg_muted) : the.colors.fg_muted
			chev := push_box(cx, {
				label     = "split-button-chevron",
				size_spec = {size_fixed(10), size_fixed(10)},
				align     = .Center,
				justify   = .Center,
			}, loc)
			if chev != nil {
				_ = draw_line(cx, {1, 3}, {5, 7}, 1.5, chev_col, loc)
				_ = draw_line(cx, {5, 7}, {9, 3}, 1.5, chev_col, loc)
				pop_box(cx)
			}
			pop_box(cx)
		}
		if !eff_disabled {
			if was_clicked(cx, arrow.id) > 0 {
				arrow_clicked = true
			} else if !cx.input.consumed && cx.win.focus_id == arrow.id &&
			          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) || palette_take_key(cx, VK_DOWN)) {
				cx.win.focus_via_keyboard = true
				arrow_clicked = true
			}
		}
		rtl_mirror_children(cx, arrow)
		pop_box(cx) // arrow
	}
	if flat && !eff_disabled {
		group_hover := max(main_hover, arrow_hover, main_active, arrow_active)
		if group_hover > 0.001 {
			row.style.bg_color = color_mix([4]f32{}, hover_bg, group_hover)
			if sep_box != nil {
				sep_box.flags += {.Draw_Bg}
				sep_box.style.bg_color = color_mix([4]f32{}, the.colors.border, group_hover)
			}
		}
	}
	// One face, one ring: keyboard focus anywhere on the split draws a
	// single focus border around the whole row, never per-half borders.
	if !eff_disabled && cx.win.focus_via_keyboard &&
	   (cx.win.focus_id == main.id || (arrow != nil && cx.win.focus_id == arrow.id)) {
		row.flags += {.Draw_Border}
		row.style.border_width = max(f32(1), cx.dpi_scale)
		row.style.border_color = focus_ring_color(the, base)
	}
	rtl_mirror_children(cx, row)
	pop_box(cx) // row
	return clicked, arrow_clicked
}

// ---------------------------------------------------------------- rating

Rating_Options :: struct {
	size_dip:    f32,    // star extent (0 = 20)
	gap_dip:     f32,    // 0 = 2
	disabled:    bool,
	allow_clear: bool,   // true = clicking the selected star resets value to 0
	color:       [4]f32, // 0 alpha = theme primary (pass theme.colors.warning for amber)
}

// rating is a row of click-to-set stars over [0, max_stars]. Clicking star
// `i` sets `value^` to i + 1 (or resets to 0 when `opts.allow_clear` is set
// and `value^ == i + 1`). Hovering previews 0..=i. Returns true on the frame
// `value^` actually changes.
rating :: proc(
	cx: ^Context,
	value: ^f32,
	max_stars: int = 5,
	opts: Rating_Options = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> (changed: bool) {
	the := cx.theme
	if value == nil || max_stars <= 0 {
		return false
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	star := opts.size_dip > 0 ? opts.size_dip : 20
	gap := opts.gap_dip > 0 ? opts.gap_dip : 2
	row := push_box(cx, {
		label       = "rating",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(star)},
		gap         = gap,
		align       = .Center,
	}, loc)
	if row == nil {
		return false
	}
	if !eff_disabled {
		if rv, claimed := a11y_take_range_value(cx, row.id); claimed {
			rounded := math.round(clamp(rv, 0, f32(max_stars)))
			if value^ != rounded {
				value^ = rounded
				mark_state_dirty(cx)
				changed = true
			}
		}
	}
	a11y_annotate(cx, .Slider, tr(cx, "rating"), fmt.tprintf("%g", value^))
	a11y_annotate_range(cx, 0, f32(max_stars), 1, value^)
	filled := opts.color[3] > 0 ? opts.color : the.colors.primary
	if eff_disabled {
		filled = color_mix(filled, the.colors.surface, 0.5)
	}
	// MyGo strokes the empty stars in the theme's muted text color.
	empty := the.colors.fg_muted
	hover_color := filled
	hover_color[3] *= 0.6
	hover_idx := -1
	star_ids: [32]Box_ID
	focus_target := -1
	for i in 0 ..< max_stars {
		flags := Box_Flags{.Clickable, .Focusable, .Draw_Text}
		if eff_disabled {
			flags += {.Disabled}
		}
		is_filled := f32(i) < value^
		b := push_box(cx, {
			label     = "rating-star",
			salt      = uintptr(i),
			flags     = flags,
			icon      = is_filled ? .Star_Fill : .Star,
			size_spec = {size_fixed(star), size_fixed(star)},
			style     = {
				text_color   = is_filled ? filled : empty,
				corner_radii = {4, 4, 4, 4},
			},
		}, loc)
		if b == nil {
			continue
		}
		if i < len(star_ids) {
			star_ids[i] = b.id
		}
		if !eff_disabled && cx.win.hot_id == b.id {
			hover_idx = i
		}
		if cx.win.focus_id == b.id && cx.win.focus_via_keyboard && !eff_disabled {
			b.flags += {.Draw_Border}
			b.style.border_width = max(f32(1), cx.dpi_scale)
			b.style.border_color = focus_ring_color(the, {})
		}
		if !eff_disabled {
			if was_clicked(cx, b.id) > 0 {
				cx.win.focus_id = b.id
				next := f32(i + 1)
				if opts.allow_clear && abs(value^ - next) <= 1e-4 {
					next = 0
				}
				if value^ != next {
					value^ = next
					mark_state_dirty(cx)
					changed = true
				}
			} else if !cx.input.consumed && cx.win.focus_id == b.id {
				prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
				next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
				if palette_take_key(cx, prev_vk) {
					cx.win.focus_via_keyboard = true
					next := max(f32(0), value^ - 1)
					if value^ != next {
						value^ = next
						mark_state_dirty(cx)
						changed = true
					}
					focus_target = max(0, i - 1)
				} else if palette_take_key(cx, next_vk) {
					cx.win.focus_via_keyboard = true
					next := min(f32(max_stars), value^ + 1)
					if value^ != next {
						value^ = next
						mark_state_dirty(cx)
						changed = true
					}
					focus_target = min(max_stars - 1, i + 1)
				} else if palette_take_key(cx, VK_HOME) {
					cx.win.focus_via_keyboard = true
					if value^ != 0 {
						value^ = 0
						mark_state_dirty(cx)
						changed = true
					}
					focus_target = 0
				} else if palette_take_key(cx, VK_END) {
					cx.win.focus_via_keyboard = true
					next := f32(max_stars)
					if value^ != next {
						value^ = next
						mark_state_dirty(cx)
						changed = true
					}
					focus_target = max_stars - 1
				} else if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) {
					cx.win.focus_via_keyboard = true
					next := f32(i + 1)
					if opts.allow_clear && abs(value^ - next) <= 1e-4 {
						next = 0
					}
					if value^ != next {
						value^ = next
						mark_state_dirty(cx)
						changed = true
					}
				}
			}
		}
		pop_box(cx) // star
	}
	if focus_target >= 0 && focus_target < len(star_ids) && star_ids[focus_target] != 0 {
		cx.win.focus_id = star_ids[focus_target]
	}
	// Apply hover preview (0..=hover_idx) or updated value across the stars:
	// the filled stars take the warning tint at 0.6 alpha while the pointer
	// rests on them, as MyGo's rating does.
	idx := 0
	for s := row.first; s != nil; s = s.next {
		if hover_idx >= 0 {
			on := idx <= hover_idx
			s.style.text_color = on ? hover_color : empty
			s.icon = on ? .Star_Fill : .Star
		} else {
			on := f32(idx) < value^
			s.style.text_color = on ? filled : empty
			s.icon = on ? .Star_Fill : .Star
		}
		idx += 1
	}
	a11y_annotate_id(cx, row.id, .Slider, tr(cx, "rating"), fmt.tprintf("%g", value^))
	a11y_annotate_range_id(cx, row.id, 0, f32(max_stars), 1, value^)
	rtl_mirror_children(cx, row)
	pop_box(cx) // row
	return changed
}

// ---------------------------------------------------------------- toggle group

// toggle_group is the multi-select sibling of segmented: one pill group where
// every segment toggles independently, so a toolbar can hold Bold/Italic/
// Underline. `values` is mutated in place; `labels` supplies the text.
// Returns the index toggled this frame, or -1 when nothing changed.
toggle_group :: proc(
	cx: ^Context,
	values: []bool,
	labels: []string,
	salt: uintptr = 0,
	disabled: bool = false,
	loc := #caller_location,
) -> (changed: int) {
	the := cx.theme
	changed = -1
	n := min(len(values), len(labels))
	if n <= 0 {
		return -1
	}
	eff_disabled := disabled || is_disabled(cx)
	is_light := luminance(the.colors.bg) >= 0.5
	inner_r := max(f32(0), the.metrics.radius_sm - 2)
	group_flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if eff_disabled {
		group_flags += {.Disabled}
	}
	group := push_box(cx, {
		label       = "toggle-group",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {size_children(), size_fixed(the.metrics.control_h)},
		padding     = {2, 2, 2, 2},
		gap         = 2,
		flags       = group_flags,
		style       = {
			bg_color     = the.colors.surface,
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if group == nil {
		return -1
	}
	seg_ids: [64]Box_ID
	focus_target := -1
	for i in 0 ..< n {
		on := values[i]
		active_bg := is_light ? the.colors.bg : the.colors.elevated
		seg_flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Text}
		if eff_disabled {
			seg_flags += {.Disabled}
		}
		if on && is_light && !eff_disabled {
			seg_flags += {.Draw_Shadow}
		}
		seg := push_box(cx, {
			label       = labels[i],
			salt        = uintptr(i),
			flags       = seg_flags,
			size_spec   = {size_text(), SIZE_GROW},
			padding     = {12, 4, 12, 4},
			text_align  = .Center,
			text_valign = .Center,
			style       = {
				bg_color      = on ? active_bg : [4]f32{},
				text_color    = eff_disabled ? disabled_color(the, the.colors.fg) : the.colors.fg,
				corner_radii  = {inner_r, inner_r, inner_r, inner_r},
				shadow_sigma  = (on && is_light && !eff_disabled) ? 2 : 0,
				shadow_offset_dip = on && is_light && !eff_disabled ? {0, 1} : [2]f32{},
				shadow_color  = on && is_light && !eff_disabled ? [4]f32{0, 0, 0, 0.12} : [4]f32{},
				font_size_dip = the.metrics.font_body,
			},
			text = labels[i],
		}, loc)
		if seg == nil {
			continue
		}
		if i < len(seg_ids) {
			seg_ids[i] = seg.id
		}
		if seg.state != nil && !eff_disabled && !on {
			hover := clamp(seg.state.hot_t, 0, 1)
			if hover > 0.001 {
				seg.style.bg_color = color_mix([4]f32{}, the.colors.fg, 0.05 * hover)
			}
		}
		if cx.win.focus_id == seg.id && cx.win.focus_via_keyboard && !eff_disabled {
			seg.flags += {.Draw_Border}
			seg.style.border_width = max(f32(1), cx.dpi_scale)
			seg.style.border_color = focus_ring_color(the, on ? active_bg : the.colors.surface)
		}
		if !eff_disabled {
			if was_clicked(cx, seg.id) > 0 {
				values[i] = !values[i]
				cx.win.focus_id = seg.id
				changed = i
				mark_state_dirty(cx)
			} else if !cx.input.consumed && cx.win.focus_id == seg.id {
				prev_vk: u16 = is_rtl(cx) ? VK_RIGHT : VK_LEFT
				next_vk: u16 = is_rtl(cx) ? VK_LEFT : VK_RIGHT
				if palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE) {
					cx.win.focus_via_keyboard = true
					values[i] = !values[i]
					changed = i
					mark_state_dirty(cx)
				} else if palette_take_key(cx, prev_vk) {
					cx.win.focus_via_keyboard = true
					focus_target = i > 0 ? i - 1 : n - 1
				} else if palette_take_key(cx, next_vk) {
					cx.win.focus_via_keyboard = true
					focus_target = (i + 1) % n
				}
			}
		}
		if labels[i] != "" {
			a11y_annotate(cx, .Button, labels[i], values[i] ? tr(cx, "checked") : "")
		}
		pop_box(cx) // segment
	}
	if focus_target >= 0 && focus_target < len(seg_ids) && seg_ids[focus_target] != 0 {
		cx.win.focus_id = seg_ids[focus_target]
		cx.win.needs_redraw = true
	}
	rtl_mirror_children(cx, group)
	pop_box(cx) // group
	return changed
}

// ---------------------------------------------------------------- checkbox group

// checkbox_group is a vertical multi-select column. When `title` is non-empty,
// it prepends a tri-state parent checkbox (unchecked / indeterminate / checked)
// that toggles all items and indents the child items by 24 DIP. `values` is
// mutated in place; the return value is the index toggled this frame, or -1.
checkbox_group :: proc(
	cx: ^Context,
	values: []bool,
	labels: []string,
	salt: uintptr = 0,
	disabled: bool = false,
	title: string = "",
	loc := #caller_location,
) -> (changed: int) {
	the := cx.theme
	changed = -1
	n := min(len(values), len(labels))
	if n <= 0 {
		return -1
	}
	eff_disabled := disabled || is_disabled(cx)
	group := push_box(cx, {
		label       = "checkbox-group",
		salt        = salt,
		layout_axis = .Vertical,
		size_spec   = {size_children(), size_children()},
		gap         = 8,
	}, loc)
	if group == nil {
		return -1
	}

	if title != "" {
		checked_count := 0
		for i in 0 ..< n {
			if values[i] {
				checked_count += 1
			}
		}
		all_on := checked_count == n
		some_on := checked_count > 0 && checked_count < n

		row_flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg}
		if eff_disabled {
			row_flags += {.Disabled}
		}
		parent_row := push_box(cx, {
			label       = title,
			salt        = salt ~ 0x7A,
			flags       = row_flags,
			layout_axis = .Horizontal,
			size_spec   = {size_children(), size_fixed(the.metrics.control_h_sm)},
			padding     = {4, 0, 4, 0},
			gap         = the.metrics.space_sm,
			align       = .Center,
			style       = {corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm}},
		}, loc)
		if parent_row != nil {
			toggled := false
			if !eff_disabled {
				if was_clicked(cx, parent_row.id) > 0 {
					toggled = true
					cx.win.focus_id = parent_row.id
				} else if !cx.input.consumed && cx.win.focus_id == parent_row.id &&
				          (palette_take_key(cx, VK_RETURN) || palette_take_key(cx, VK_SPACE)) {
					cx.win.focus_via_keyboard = true
					toggled = true
				}
			}
			if toggled {
				target := !all_on
				for i in 0 ..< n {
					values[i] = target
				}
				all_on = target
				some_on = false
				changed = 0
				mark_state_dirty(cx)
			}
			a11y_val := all_on ? tr(cx, "on") : (some_on ? tr(cx, "mixed") : tr(cx, "off"))
			a11y_annotate(cx, .Checkbox, title, a11y_val)
			if parent_row.state != nil && !eff_disabled {
				hover := clamp(parent_row.state.hot_t, 0, 1)
				if hover > 0.001 {
					parent_row.style.bg_color = color_mix(the.colors.bg, the.colors.fg, 0.05 * hover)
				}
			}
			if cx.win.focus_id == parent_row.id && cx.win.focus_via_keyboard && !eff_disabled {
				parent_row.flags += {.Draw_Border}
				parent_row.style.border_width = max(f32(1), cx.dpi_scale)
				parent_row.style.border_color = focus_ring_color(the, {})
			}
			box_bg := the.colors.bg
			box_border := the.colors.border
			icon_color := the.colors.on_primary
			if all_on || some_on {
				box_bg = the.colors.primary
				box_border = the.colors.primary
			}
			if eff_disabled {
				box_bg = color_mix(the.colors.bg, the.colors.surface, 0.7)
				icon_color = the.colors.fg_muted
			}
			cbox := push_box(cx, {
				salt      = salt ~ 0x7B,
				flags     = {.Draw_Bg, .Draw_Border},
				size_spec = {size_fixed(18), size_fixed(18)},
				padding   = {3, 3, 3, 3},
				style     = {
					bg_color     = box_bg,
					border_color = box_border,
					border_width = 1,
					corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
				},
			}, loc)
			if cbox != nil {
				if all_on || some_on {
					leaf(cx, {
						salt      = salt ~ 0x7C,
						icon      = all_on ? .Check : .Minus,
						flags     = {.Draw_Text},
						size_spec = {SIZE_GROW, SIZE_GROW},
						style     = {text_color = icon_color},
					}, loc)
				}
				pop_box(cx)
			}
			leaf(cx, {
				flags     = {.Draw_Text},
				size_spec = {size_text(), size_text()},
				style     = {
					text_color    = eff_disabled ? the.colors.fg_muted : the.colors.fg,
					font_size_dip = the.metrics.font_body,
					font_weight   = 500,
				},
				text = title,
			}, loc)
			a11y_annotate(cx, .None, "", "")
			rtl_mirror_children(cx, parent_row)
			pop_box(cx) // parent_row
		}

		children := push_box(cx, {
			label       = "checkbox-group-items",
			salt        = salt ~ 0x7D,
			layout_axis = .Vertical,
			size_spec   = {size_children(), size_children()},
			padding     = {24, 0, 0, 0},
			gap         = 8,
		}, loc)
		if children != nil {
			for i in 0 ..< n {
				next := checkbox(cx, values[i], labels[i], salt + uintptr(i) + 1, eff_disabled, "", loc)
				if next != values[i] {
					values[i] = next
					changed = i
					mark_state_dirty(cx)
				}
			}
			rtl_mirror_children(cx, children)
			pop_box(cx) // children
		}
	} else {
		for i in 0 ..< n {
			next := checkbox(cx, values[i], labels[i], salt + uintptr(i) + 1, eff_disabled, "", loc)
			if next != values[i] {
				values[i] = next
				changed = i
				mark_state_dirty(cx)
			}
		}
	}
	rtl_mirror_children(cx, group)
	pop_box(cx)
	return changed
}

// checkbox_group_tri is a convenience wrapper for checkbox_group with a
// tri-state parent checkbox and 24 DIP indented child items.
checkbox_group_tri :: proc(
	cx: ^Context,
	title: string,
	values: []bool,
	labels: []string,
	salt: uintptr = 0,
	disabled: bool = false,
	loc := #caller_location,
) -> (changed: bool) {
	return checkbox_group(cx, values, labels, salt, disabled, title, loc) >= 0
}
