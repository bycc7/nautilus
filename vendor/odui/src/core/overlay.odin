package odui_core

// §5 (M8): the popup layer.
//
// popup_begin pushes an optional scrim and then the popup root (a .Floating,
// .Focusable box anchored by Rect_* placement). The caller builds the content
// and calls popup_end. Closing (outside press, Escape) is decided here; the app
// owns the open flag and simply stops building the popup.
//
//     if ui.menu_open {
//         f := popup_begin(cx, anchor = rect, z = .Menu, scrim = .Transparent)
//         if !f.open { ui.menu_open = false }
//         // …content…
//         popup_end(cx, f)
//     }

VK_ESCAPE :: 0x1B

Z_Layer :: enum u16 {
	Base        = 0,
	Dock_Overlay = 5,
	Popup       = 100,
	Menu        = 110,
	Modal       = 150,
	Tooltip     = 200,
	Drag_Ghost  = 300,
	Inspector   = 900,
}

Scrim_Kind :: enum u8 { None, Transparent, Dim }

Popup_Frame :: struct {
	id:        Box_ID,
	open:      bool,
	first:     bool,
	has_scrim: bool,
}

// box_prev_rect is the host rect to anchor a popup to (last frame's geometry).
box_prev_rect :: proc(cx: ^Context, id: Box_ID) -> [4]f32 {
	if id == 0 {
		return {}
	}
	st := cache_get(&cx.win.box_cache, id, cx.win.frame_index)
	return st.prev_rect
}

popup_begin :: proc(
	cx: ^Context,
	anchor: [4]f32,
	placement: Float_Anchor = .Rect_Below,
	offset: [2]f32 = {0, 0}, // DIP
	z: Z_Layer = .Popup,
	scrim: Scrim_Kind = .None,
	dismiss_on_outside: bool = true,
	close_on_escape: bool = true,
	style: Box_Style = {},
	salt: uintptr = 0,
	loc := #caller_location,
) -> Popup_Frame {
	win := cx.win
	// §5: nested popups stack above everything opened earlier this frame. The
	// scrim sits directly under its own popup but above all earlier layers.
	prev_top := cx.popup_top_z
	z_eff := max(u16(z), prev_top + 2)

	if scrim != .None {
		scrim_z := max(u16(z) - 1, prev_top + 1)
		win_w_dip := f32(win.physical_size[0]) / max(cx.dpi_scale, 0.01)
		win_h_dip := f32(win.physical_size[1]) / max(cx.dpi_scale, 0.01)
		scrim_flags := Box_Flags{.Floating, .Clickable}
		scrim_style := Box_Style{}
		if scrim == .Dim {
			scrim_flags += {.Draw_Bg}
			scrim_style.bg_color = {0, 0, 0, 0.45}
		}
		push_box(cx, {
			label        = "popup-scrim",
			salt         = salt,
			flags        = scrim_flags,
			size_spec    = {size_fixed(win_w_dip), size_fixed(win_h_dip)},
			float_anchor = .Window_Absolute,
			z_layer      = scrim_z,
			style        = scrim_style,
		}, loc)
		a11y_annotate(cx, .None, "", "")
	}

	the := cx.theme
	use_default := style.bg_color[3] == 0
	popup_style := style
	if use_default {
		popup_style.bg_color = the.colors.elevated
		popup_style.border_color = the.colors.border
		popup_style.border_width = 1
		popup_style.corner_radii = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md}
		popup_style.shadow_sigma = 12
	}
	if popup_style.text_color[3] == 0 {
		popup_style.text_color = the.colors.fg
	}
	if popup_style.font_size_dip <= 0 {
		popup_style.font_size_dip = the.metrics.font_body
	}

	cx.popup_top_z = max(prev_top, z_eff)
	root := push_box(cx, {
		label        = "popup",
		salt         = salt,
		flags        = {.Floating, .Focusable, .Draw_Bg, .Draw_Border, .Draw_Shadow},
		size_spec    = {size_children(), size_children()},
		style        = popup_style,
		z_layer      = z_eff,
		float_anchor = placement,
		float_offset = offset,
		anchor_rect  = anchor,
		anchor_set   = true,
		key_ctx      = {.Modal_Dialog}, // Tab stays inside the popup
	}, loc)
	if root == nil {
		return {}
	}
	a11y_annotate(cx, .Dialog, "popup", "")

	st := root.state
	first := true
	open := true
	if st != nil {
		first = !st.popup_seen
		if first {
			st.popup_seen = true
			st.saved_focus = win.focus_id
			win.focus_id = root.id
			win.focus_via_keyboard = false
		} else {
			if dismiss_on_outside {
				for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
					if !ev.down {
						continue
					}
					// A scrim covers the owner too, so the owner's own click
					// cannot reach it: a press on the anchor is a dismissal
					// (this is how a dropdown's trigger closes its menu).
					// Without a scrim the owner handles its clicks itself.
					inside_owner := scrim == .None && rect_contains(anchor, ev.pos)
					if rect_contains(st.prev_rect, ev.pos) || inside_owner {
						continue
					}
					open = false
					break
				}
			}
			if open && close_on_escape && win.focus_id == root.id {
				for i in 0 ..< cx.input.key_count {
					chord := cx.input.key_chords[i]
					if chord.vk_code != VK_ESCAPE || chord.mods != {} {
						continue
					}
					open = false
					for j in i + 1 ..< cx.input.key_count {
						cx.input.key_chords[j - 1] = cx.input.key_chords[j]
					}
					cx.input.key_count -= 1
					break
				}
			}
		}
	}
	return Popup_Frame{id = root.id, open = open, first = first, has_scrim = scrim != .None}
}

popup_end :: proc(cx: ^Context, f: Popup_Frame) {
	if f.id == 0 {
		return
	}
	if !f.open {
		st := cache_get(&cx.win.box_cache, f.id, cx.win.frame_index)
		cx.win.focus_id = st.saved_focus
		st.popup_seen = false // the next opening is a first frame again
	}
	pop_box(cx) // the popup root
	if f.has_scrim {
		pop_box(cx) // the scrim pushed before it
	}
}

// ---- tooltip (§5 M8) ----

// box_tooltip shows a bubble for `host` after the theme's hover delay. Called
// while the host is being built; the bubble is a floating child centered above
// the host rect (flipped below where there is no room) at the Tooltip layer.
//
// `forced` uses the host's rect instead of hot_id, for disabled controls (they
// are not hit-tested, so they can never become hot).
box_tooltip :: proc(cx: ^Context, host: Box_ID, text: string, forced := false, loc := #caller_location) {
	win := cx.win
	if host == 0 || text == "" {
		return
	}
	st := cache_get(&win.box_cache, host, win.frame_index)
	hovered := win.hot_id == host
	if forced {
		hovered = cx.input.mouse_pos_valid && rect_contains(st.prev_rect, cx.input.mouse_pos)
	}
	if !hovered {
		st.hover_since_ns = 0
		return
	}
	// A press, an active hold/drag, or the wheel dismisses and restarts the delay.
	press := false
	for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
		if ev.down {
			press = true
			break
		}
	}
	if press || cx.input.buttons_down != {} || win.pointer_capture != 0 || win.input_scrolled {
		st.hover_since_ns = 0
		return
	}
	now := win.now_ns
	if st.hover_since_ns == 0 {
		st.hover_since_ns = now
	}
	delay_ns := i64(f64(cx.theme.metrics.tooltip_delay_s) * 1e9)
	elapsed := now - st.hover_since_ns
	if elapsed < delay_ns {
		request_frame_in(cx, f32(f64(delay_ns - elapsed) / 1e9))
		return
	}

	the := cx.theme
	anchor := st.prev_rect
	if anchor[2] <= anchor[0] || anchor[3] <= anchor[1] {
		return // host not placed yet (first frame)
	}
	// Mirrors mygo's tip look (ui/tooltip.go show): MaxWidth 320, Padding(4, 8),
	// Radius 5, Shadow(0, 2, blur 8, black 20%) with blur 8 -> sigma 4, font at
	// the platform interface size minus one. mygo reads its theme FontSize-1,
	// whose default is the platform size; ODUI reads platform_font_size-1
	// directly so a theme that scales font_body does not drag the tip along.
	// Placement mirrors mygo (SideTop + Center, offset 6): centered above the
	// anchor, flipping below only where there is no room above.
	tip_font := max(f32(11), platform_font_size() - 1)
	push_box(cx, {
		label        = "tooltip",
		flags        = {.Floating, .Draw_Bg, .Draw_Shadow, .Draw_Text, .Wrap_Text},
		size_spec    = {Size_Spec{kind = .Text_Content, max_dip = 320}, size_text()},
		padding      = {8, 4, 8, 4},
		text_align   = rtl_align(cx, .Start),
		style        = {
			bg_color          = the.colors.fg,
			text_color        = the.colors.bg,
			corner_radii      = {5, 5, 5, 5},
			font_size_dip     = tip_font,
			shadow_sigma      = 4,
			shadow_offset_dip = {0, 2},
			shadow_color      = {0, 0, 0, 0.20},
		},
		text         = text,
		z_layer      = u16(Z_Layer.Tooltip),
		float_anchor = .Rect_Above_Centered,
		float_offset = {0, 6},
		anchor_rect  = anchor,
		anchor_set   = true,
	}, loc)
	pop_box(cx)
	win.tooltip_visible = true
}

// tooltip targets the current parent box: call it inside the widget being built.
tooltip :: proc(cx: ^Context, text: string, loc := #caller_location) {
	if cx.parent_depth <= 0 {
		return
	}
	host := cx.parent_stack[cx.parent_depth]
	if host == nil {
		return
	}
	box_tooltip(cx, host.id, text, false, loc)
}
