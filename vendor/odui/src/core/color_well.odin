package odui_core

// §21 (M16): colour well — a swatch that opens a palette.
//
// The swatch is a rounded, filled box; pressing it toggles the caller-owned
// `open` flag. The palette is a 4-column grid inside a *popup* layer anchored
// to the swatch (popup_begin / popup_end), not an inline panel: the grid floats
// above the caller's layout, an outside press or Escape dismisses it without
// reflowing the page, and a pick closes it. `popup_end` restores the focus that
// was saved when the popup opened.
//
// No heap allocation inside a frame: the default palette is a stack array of
// theme tokens and the grid walks the caller's slice in place. The palette
// swatches use their index as the business-key salt.

import "core:fmt"
import "core:math"
import "core:strings"
import odui_base "odui:base"

color_well_default_width :: f32(44)
color_well_default_height :: f32(28)
color_well_default_size :: f32(28)
color_well_cell_size :: f32(24)
color_well_panel_pad :: f32(8)
color_well_grid_gap :: f32(6)
color_well_columns :: 4 // 4-column swatch grid
color_well_picker_width :: f32(240)
color_well_picker_sv_h :: f32(160)
color_well_picker_bar_h :: f32(16)
color_well_picker_knob :: f32(14)

// Color_Well_State is the caller-owned open flag plus optional HSV/hex scratch
// retained across frames when `opts.picker` is enabled (zero-initialized).
Color_Well_State :: struct {
	open:      bool,
	hsv_init:  bool,
	h, s, v:   f32, // h in [0, 360), s and v in [0, 1]
	last_rgba: [4]f32,
	hex_buf:   [16]u8,
	hex_len:   int,
}

// Color_Well_Options configures color_well. `colors` empty selects the eight
// theme tokens (primary, danger, success, warning, fg, fg_muted, elevated,
// border) by default, the 12-swatch preset palette when `use_presets` is true,
// or MyGo's full interactive ColorPicker (SV square, hue & opacity bars,
// editable hex input, and 12 swatches) when `picker` is true.
Color_Well_Options :: struct {
	size_dip:    f32, // 0 = 44x28 outer trigger (36x20 inner swatch)
	fill:        bool, // stretch outer button to fill parent width, keeping 36x20 inner swatch centered (mygo Form)
	colors:      [][4]f32, // custom palette; empty = default theme tokens (or 12 presets if use_presets/picker)
	use_presets: bool, // when true and `colors` is empty, show 12 preset swatches
	picker:      bool, // when true, open MyGo's full ColorPicker popover (SV + hue + opacity + hex + swatches)
	disabled:    bool,
	tip:         string,
	salt:        uintptr,
}

// Color_Well_Result reports one frame: `opened` on the frame the panel opens,
// `picked` as the palette index a click chose (-1 = none), `changed` when the
// pick actually rewrote `value`.
Color_Well_Result :: struct {
	opened:  bool,
	picked:  int,
	changed: bool,
}

// color_well_presets returns 12 well-chosen preset swatches matching MyGo's
// palette (Tailwind 500 spectrum + neutral zinc).
color_well_presets :: proc "contextless" () -> [12][4]f32 {
	return {
		rgb(0xef4444), // red
		rgb(0xf97316), // orange
		rgb(0xf59e0b), // amber
		rgb(0x22c55e), // green
		rgb(0x10b981), // emerald
		rgb(0x14b8a6), // teal
		rgb(0x06b6d4), // cyan
		rgb(0x3b82f6), // blue
		rgb(0x6366f1), // indigo
		rgb(0x8b5cf6), // violet
		rgb(0xec4899), // pink
		rgb(0x71717a), // zinc
	}
}

@(private)
color_well_mygo_swatches :: proc "contextless" () -> [12][4]f32 {
	return {
		rgb(0xef4444), // red
		rgb(0xf97316), // orange
		rgb(0xeab308), // yellow
		rgb(0x22c55e), // green
		rgb(0x14b8a6), // teal
		rgb(0x3b82f6), // blue
		rgb(0x6366f1), // indigo
		rgb(0xa855f7), // purple
		rgb(0xec4899), // pink
		rgb(0x92400e), // brown
		rgb(0x71717a), // gray
		rgb(0x000000), // black
	}
}

@(private)
color_well_same :: #force_inline proc(a, b: [4]f32) -> bool {
	return abs(a[0] - b[0]) <= 0.002 && abs(a[1] - b[1]) <= 0.002 && abs(a[2] - b[2]) <= 0.002 && abs(a[3] - b[3]) <= 0.002
}

@(private)
color_well_hex :: proc(c: [4]f32) -> string {
	r := int(clamp(linear_to_srgb(clamp(c[0], 0, 1)) * 255 + 0.5, 0, 255))
	g := int(clamp(linear_to_srgb(clamp(c[1], 0, 1)) * 255 + 0.5, 0, 255))
	b := int(clamp(linear_to_srgb(clamp(c[2], 0, 1)) * 255 + 0.5, 0, 255))
	return fmt.tprintf("#%02X%02X%02X", r, g, b)
}

@(private)
color_well_hex_lower :: proc(c: [4]f32) -> string {
	r := int(clamp(linear_to_srgb(clamp(c[0], 0, 1)) * 255 + 0.5, 0, 255))
	g := int(clamp(linear_to_srgb(clamp(c[1], 0, 1)) * 255 + 0.5, 0, 255))
	b := int(clamp(linear_to_srgb(clamp(c[2], 0, 1)) * 255 + 0.5, 0, 255))
	a := int(clamp(clamp(c[3], 0, 1) * 255 + 0.5, 0, 255))
	if a >= 255 {
		return fmt.tprintf("#%02x%02x%02x", r, g, b)
	}
	return fmt.tprintf("#%02x%02x%02x%02x", r, g, b, a)
}

@(private)
color_well_hex_nibble :: proc(ch: u8) -> (v: u32, ok: bool) {
	switch ch {
	case '0' ..= '9':
		return u32(ch - '0'), true
	case 'a' ..= 'f':
		return u32(ch - 'a' + 10), true
	case 'A' ..= 'F':
		return u32(ch - 'A' + 10), true
	}
	return 0, false
}

@(private)
color_well_parse_hex :: proc(raw: string) -> (c: [4]f32, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) > 0 && s[0] == '#' {
		s = s[1:]
	}
	r, g, b: u32
	a: u32 = 255
	switch len(s) {
	case 3:
		r0, ok0 := color_well_hex_nibble(s[0])
		g0, ok1 := color_well_hex_nibble(s[1])
		b0, ok2 := color_well_hex_nibble(s[2])
		if !(ok0 && ok1 && ok2) {
			return {}, false
		}
		r, g, b = r0 * 17, g0 * 17, b0 * 17
	case 6, 8:
		vals: [8]u32
		for i in 0 ..< len(s) {
			v, vok := color_well_hex_nibble(s[i])
			if !vok {
				return {}, false
			}
			vals[i] = v
		}
		r = (vals[0] << 4) | vals[1]
		g = (vals[2] << 4) | vals[3]
		b = (vals[4] << 4) | vals[5]
		if len(s) == 8 {
			a = (vals[6] << 4) | vals[7]
		}
	case:
		return {}, false
	}
	return {
		srgb_to_linear(f32(r) / 255.0),
		srgb_to_linear(f32(g) / 255.0),
		srgb_to_linear(f32(b) / 255.0),
		f32(a) / 255.0,
	}, true
}

@(private)
color_well_linear_to_hsv :: proc(c: [4]f32) -> (h, s, v: f32) {
	r := linear_to_srgb(clamp(c[0], 0, 1))
	g := linear_to_srgb(clamp(c[1], 0, 1))
	b := linear_to_srgb(clamp(c[2], 0, 1))
	hi := max(r, max(g, b))
	lo := min(r, min(g, b))
	d := hi - lo
	if d > 1e-6 {
		if hi == r {
			h = 60.0 * math.mod((g - b) / d, 6.0)
		} else if hi == g {
			h = 60.0 * ((b - r) / d + 2.0)
		} else {
			h = 60.0 * ((r - g) / d + 4.0)
		}
		if h < 0 {
			h += 360.0
		}
	}
	if hi > 1e-6 {
		s = d / hi
	}
	v = hi
	return
}

@(private)
color_well_hsv_to_linear :: proc(h, s, v, a: f32) -> [4]f32 {
	sc := clamp(s, 0, 1)
	vc := clamp(v, 0, 1)
	hh := math.mod(h, 360.0)
	if hh < 0 {
		hh += 360.0
	}
	c := vc * sc
	sector := hh / 60.0
	x := c * (1.0 - abs(math.mod(sector, 2.0) - 1.0))
	r, g, b: f32
	switch {
	case sector < 1:
		r, g = c, x
	case sector < 2:
		r, g = x, c
	case sector < 3:
		g, b = c, x
	case sector < 4:
		g, b = x, c
	case sector < 5:
		r, b = x, c
	case:
		r, b = c, x
	}
	m := vc - c
	return {
		srgb_to_linear(clamp(r + m, 0, 1)),
		srgb_to_linear(clamp(g + m, 0, 1)),
		srgb_to_linear(clamp(b + m, 0, 1)),
		clamp(a, 0, 1),
	}
}

@(private)
color_well_sync_hex :: proc(st: ^Color_Well_State, c: [4]f32) {
	hs := color_well_hex_lower(c)
	n := min(len(hs), len(st.hex_buf))
	copy(st.hex_buf[:n], hs[:n])
	st.hex_len = n
}

@(private)
color_well_take_escape :: proc(cx: ^Context) -> bool {
	if cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != VK_ESCAPE || chord.mods != {} {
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
color_well_take_arrow :: proc(cx: ^Context, id: Box_ID) -> (vk: u16, ok: bool) {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return 0, false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.mods != {} {
			continue
		}
		switch chord.vk_code {
		case VK_LEFT, VK_RIGHT, VK_UP, VK_DOWN:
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

@(private)
color_well_take_activate :: proc(cx: ^Context, id: Box_ID) -> bool {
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

// color_well draws the swatch trigger for `value` and, while `st.open`, the
// palette popup with a live #RRGGBB caption. A pick writes `value^`, reports
// the index and closes the panel; Escape or an outside press closes it without
// a pick.
color_well :: proc(
	cx: ^Context,
	value: ^[4]f32,
	st: ^Color_Well_State,
	opts: Color_Well_Options = {},
	loc := #caller_location,
) -> (res: Color_Well_Result) {
	the := cx.theme
	res.picked = -1
	if value == nil || st == nil {
		return
	}
	eff_disabled := opts.disabled || is_disabled(cx)
	w := opts.size_dip > 0 ? opts.size_dip : color_well_default_width
	h := opts.size_dip > 0 ? opts.size_dip : color_well_default_height
	outer_r := the.metrics.radius_sm
	inner_r := max(outer_r - 2, f32(2))
	pad := min(f32(4), min(w, h) * 0.25)
	idle_bg := the.colors.surface

	flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if eff_disabled {
		flags += {.Disabled}
	} else {
		flags += {.Clickable, .Focusable}
	}
	swatch_w := opts.fill ? SIZE_GROW : size_fixed(w)
	swatch := push_box(cx, {
		label       = "color-well-swatch",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = {swatch_w, size_fixed(h)},
		padding     = {pad, pad, pad, pad},
		align       = .Center,
		justify     = .Center,
		style       = {
			bg_color     = eff_disabled ? disabled_color(the, idle_bg) : idle_bg,
			border_color = st.open ? the.colors.primary : the.colors.border,
			border_width = 1,
			corner_radii = {outer_r, outer_r, outer_r, outer_r},
		},
		cursor      = eff_disabled ? .Not_Allowed : .Pointer,
	}, loc)
	if swatch != nil {
		fill_w := opts.fill ? size_fixed(36) : SIZE_GROW
		fill_h := opts.fill ? size_fixed(20) : SIZE_GROW
		_ = leaf(cx, {
			label     = "color-well-fill",
			flags     = {.Draw_Bg},
			size_spec = {fill_w, fill_h},
			style     = {
				bg_color     = value^,
				corner_radii = {inner_r, inner_r, inner_r, inner_r},
			},
		}, loc)
		a11y_annotate_id(cx, swatch.id, .Button, tr(cx, "Color"), color_well_hex(value^))
		if !eff_disabled {
			hovered := cx.win.hot_id == swatch.id
			pressed := cx.win.pointer_capture == swatch.id && .Left in cx.input.buttons_down
			if pressed {
				swatch.style.bg_color = pressed_color(the, the.colors.elevated)
				if !st.open {
					swatch.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.35)
				}
			} else if hovered {
				swatch.style.bg_color = the.colors.elevated
				if !st.open {
					swatch.style.border_color = color_mix(the.colors.border, the.colors.fg, 0.25)
				}
			}
			if cx.win.focus_id == swatch.id && cx.win.focus_via_keyboard {
				swatch.style.border_color = focus_ring_color(the, swatch.style.bg_color)
				swatch.style.border_width = odui_base.dip_to_px(1.5, cx.dpi_scale)
			}
		}
		pop_box(cx) // swatch
	}

	// A second press (or Space/Enter) on the swatch closes the panel. The
	// closing frame still builds one popup pass so popup_end restores focus.
	closing := false
	if swatch != nil && !eff_disabled && (was_clicked(cx, swatch.id) > 0 || color_well_take_activate(cx, swatch.id)) {
		if st.open {
			st.open = false
			closing = true
		} else {
			st.open = true
			res.opened = true
		}
		mark_state_dirty(cx)
	}
	if swatch != nil && opts.tip != "" {
		box_tooltip(cx, swatch.id, opts.tip, eff_disabled, loc)
	}

	if st.open || closing {
		anchor := box_prev_rect(cx, swatch != nil ? swatch.id : 0)
		popup_style := Box_Style{
			bg_color          = the.colors.bg,
			border_color      = the.colors.border,
			border_width      = 1,
			corner_radii      = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
			shadow_sigma      = 10,
			shadow_offset_dip = {0, 6},
			shadow_color      = {0, 0, 0, 0.18},
		}
		f := popup_begin(cx, anchor, .Rect_Below, {0, 4}, .Popup, .None, true, true, popup_style, opts.salt, loc)
		if f.id == 0 {
			st.open = false
			return
		}
		if closing {
			f.open = false
		}
		if !f.open {
			st.open = false // dismissed by Escape or an outside press
			mark_state_dirty(cx)
		}

		if opts.picker {
			if !st.hsv_init || !color_well_same(value^, st.last_rgba) {
				st.h, st.s, st.v = color_well_linear_to_hsv(value^)
				st.last_rgba = value^
				st.hsv_init = true
				color_well_sync_hex(st, value^)
			}
			apply_hsv :: proc(cx: ^Context, value: ^[4]f32, st: ^Color_Well_State, h, s, v, a: f32, res: ^Color_Well_Result) {
				st.h = math.mod(h, 360.0)
				if st.h < 0 {
					st.h += 360.0
				}
				st.s = clamp(s, 0, 1)
				st.v = clamp(v, 0, 1)
				next := color_well_hsv_to_linear(st.h, st.s, st.v, clamp(a, 0, 1))
				if !color_well_same(next, value^) {
					value^ = next
					res.changed = true
				}
				st.last_rgba = value^
				color_well_sync_hex(st, value^)
				mark_state_dirty(cx)
			}

			picker_w := color_well_picker_width
			knob_d := color_well_picker_knob
			knob_r := knob_d * 0.5
			knob_z := cx.popup_top_z + 1
			sq_id, hue_id, alpha_id, hex_id: Box_ID

			panel := push_box(cx, {
				label       = "color-well-panel",
				layout_axis = .Vertical,
				size_spec   = {size_children(), size_children()},
				padding     = {12, 12, 12, 12},
				gap         = 10,
			}, loc)
			if panel != nil {
				// 1. Saturation / Value square (240 x 160).
				hue_col := color_well_hsv_to_linear(st.h, 1, 1, 1)
				sq := push_box(cx, {
					label       = "color-well-sv",
					salt        = opts.salt + 71,
					flags       = {.Clickable, .Focusable, .Draw_Bg, .Clip, .LTR_Island},
					layout_axis = .Vertical,
					size_spec   = {size_fixed(picker_w), size_fixed(color_well_picker_sv_h)},
					style       = {
						bg_color     = {1, 1, 1, 1},
						bg_color_end = hue_col,
						bg_angle     = 90,
						corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
					},
					cursor      = .Crosshair,
				}, loc)
				if sq != nil {
					sq_id = sq.id
					a11y_annotate_id(cx, sq.id, .Slider, tr(cx, "Saturation"), color_well_hex_lower(value^))
					if sq.state != nil {
						r := sq.state.prev_rect
						sw := r[2] - r[0]
						sh := r[3] - r[1]
						if !cx.input.consumed && cx.win.pointer_capture == sq.id && .Left in cx.input.buttons_down && sw > 1 && sh > 1 {
							cx.win.focus_id = sq.id
							ns := clamp((cx.input.mouse_pos[0] - r[0]) / sw, 0, 1)
							nv := clamp(1.0 - (cx.input.mouse_pos[1] - r[1]) / sh, 0, 1)
							apply_hsv(cx, value, st, st.h, ns, nv, value[3], &res)
						}
					}
					if vk, got_k := color_well_take_arrow(cx, sq.id); got_k {
						switch vk {
						case VK_LEFT:  apply_hsv(cx, value, st, st.h, st.s - 0.02, st.v, value[3], &res)
						case VK_RIGHT: apply_hsv(cx, value, st, st.h, st.s + 0.02, st.v, value[3], &res)
						case VK_UP:    apply_hsv(cx, value, st, st.h, st.s, st.v + 0.02, value[3], &res)
						case VK_DOWN:  apply_hsv(cx, value, st, st.h, st.s, st.v - 0.02, value[3], &res)
						}
					}
					// Top-to-bottom transparent -> black shade gradient.
					_ = leaf(cx, {
						label     = "color-well-sv-shade",
						flags     = {.Draw_Bg},
						size_spec = {SIZE_GROW, SIZE_GROW},
						style     = {
							bg_color     = {0, 0, 0, 0},
							bg_color_end = {0, 0, 0, 1},
							bg_angle     = 180,
							corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
						},
					}, loc)
					// Selection reticle: crisp concentric dark halo + white ring
					// (matching MyGo colorpicker.go:159-160; no filled shadow behind a hollow ring).
					outer_d := knob_d + 2
					outer_r_k := outer_d * 0.5
					cx_k := clamp(st.s * picker_w, outer_r_k, picker_w - outer_r_k)
					cy_k := clamp((1.0 - st.v) * color_well_picker_sv_h, outer_r_k, color_well_picker_sv_h - outer_r_k)
					_ = leaf(cx, {
						label        = "color-well-sv-halo",
						salt         = opts.salt + 70,
						flags        = {.Floating, .Draw_Border},
						z_layer      = knob_z,
						float_anchor = .Parent_Top_Left,
						float_offset = {cx_k - outer_r_k, cy_k - outer_r_k},
						size_spec    = {size_fixed(outer_d), size_fixed(outer_d)},
						style        = {
							border_color = {0, 0, 0, 0.30},
							border_width = 1,
							corner_radii = {outer_r_k, outer_r_k, outer_r_k, outer_r_k},
						},
					}, loc)
					_ = leaf(cx, {
						label        = "color-well-sv-knob",
						salt         = opts.salt + 72,
						flags        = {.Floating, .Draw_Border},
						z_layer      = knob_z,
						float_anchor = .Parent_Top_Left,
						float_offset = {cx_k - knob_r, cy_k - knob_r},
						size_spec    = {size_fixed(knob_d), size_fixed(knob_d)},
						style        = {
							border_color = {1, 1, 1, 1},
							border_width = 2,
							corner_radii = {knob_r, knob_r, knob_r, knob_r},
						},
					}, loc)
					pop_box(cx) // sq
				}

				// 2. Hue rainbow slider (240 x 16).
				hue_row := push_box(cx, {
					label       = "color-well-hue",
					salt        = opts.salt + 73,
					flags       = {.Clickable, .Focusable, .LTR_Island},
					layout_axis = .Horizontal,
					size_spec   = {size_fixed(picker_w), size_fixed(color_well_picker_bar_h)},
					align       = .Center,
					cursor      = .Pointer,
				}, loc)
				if hue_row != nil {
					hue_id = hue_row.id
					a11y_annotate_id(cx, hue_row.id, .Slider, tr(cx, "Hue"), fmt.tprintf("%.0f", st.h))
					if hue_row.state != nil {
						r := hue_row.state.prev_rect
						hw := r[2] - r[0]
						if !cx.input.consumed && cx.win.pointer_capture == hue_row.id && .Left in cx.input.buttons_down && hw > 1 {
							cx.win.focus_id = hue_row.id
							frac := clamp((cx.input.mouse_pos[0] - r[0]) / hw, 0, 1)
							apply_hsv(cx, value, st, frac * 359.9, st.s, st.v, value[3], &res)
						}
					}
					if vk, got_k := color_well_take_arrow(cx, hue_row.id); got_k {
						if vk == VK_LEFT || vk == VK_DOWN {
							apply_hsv(cx, value, st, st.h - 3.0, st.s, st.v, value[3], &res)
						} else if vk == VK_RIGHT || vk == VK_UP {
							apply_hsv(cx, value, st, st.h + 3.0, st.s, st.v, value[3], &res)
						}
					}
					if track := push_box(cx, {
						label       = "color-well-hue-track",
						flags       = {.Clip},
						layout_axis = .Horizontal,
						size_spec   = {SIZE_GROW, size_fixed(10)},
						style       = {corner_radii = {5, 5, 5, 5}},
					}, loc); track != nil {
						stops := [7][4]f32{
							rgb(0xff0000), rgb(0xffff00), rgb(0x00ff00),
							rgb(0x00ffff), rgb(0x0000ff), rgb(0xff00ff), rgb(0xff0000),
						}
						for si in 0 ..< 6 {
							_ = leaf(cx, {
								label     = "color-well-hue-seg",
								salt      = opts.salt + uintptr(80 + si),
								flags     = {.Draw_Bg},
								size_spec = {SIZE_GROW, SIZE_GROW},
								style     = {
									bg_color     = stops[si],
									bg_color_end = stops[si + 1],
									bg_angle     = 90,
								},
							}, loc)
						}
						pop_box(cx)
					}
					hx := clamp((st.h / 360.0) * (picker_w - knob_d), 0, picker_w - knob_d)
					_ = leaf(cx, {
						label        = "color-well-hue-knob",
						salt         = opts.salt + 74,
						flags        = {.Floating, .Draw_Bg, .Draw_Border, .Draw_Shadow},
						z_layer      = knob_z,
						float_anchor = .Parent_Top_Left,
						float_offset = {hx, (color_well_picker_bar_h - knob_d) * 0.5},
						size_spec    = {size_fixed(knob_d), size_fixed(knob_d)},
						style        = {
							bg_color     = {1, 1, 1, 1},
							border_color = the.colors.border,
							border_width = 1,
							shadow_sigma = 2.5,
							shadow_color = {0, 0, 0, 0.25},
							corner_radii = {knob_r, knob_r, knob_r, knob_r},
						},
					}, loc)
					pop_box(cx) // hue_row
				}

				// 3. Opacity slider (240 x 16).
				alpha_row := push_box(cx, {
					label       = "color-well-alpha",
					salt        = opts.salt + 75,
					flags       = {.Clickable, .Focusable, .LTR_Island},
					layout_axis = .Horizontal,
					size_spec   = {size_fixed(picker_w), size_fixed(color_well_picker_bar_h)},
					align       = .Center,
					cursor      = .Pointer,
				}, loc)
				if alpha_row != nil {
					alpha_id = alpha_row.id
					a11y_annotate_id(cx, alpha_row.id, .Slider, tr(cx, "Opacity"), fmt.tprintf("%.0f%%", clamp(value[3], 0, 1) * 100))
					if alpha_row.state != nil {
						r := alpha_row.state.prev_rect
						aw := r[2] - r[0]
						if !cx.input.consumed && cx.win.pointer_capture == alpha_row.id && .Left in cx.input.buttons_down && aw > 1 {
							cx.win.focus_id = alpha_row.id
							frac := clamp((cx.input.mouse_pos[0] - r[0]) / aw, 0, 1)
							apply_hsv(cx, value, st, st.h, st.s, st.v, frac, &res)
						}
					}
					if vk, got_k := color_well_take_arrow(cx, alpha_row.id); got_k {
						if vk == VK_LEFT || vk == VK_DOWN {
							apply_hsv(cx, value, st, st.h, st.s, st.v, value[3] - 0.05, &res)
						} else if vk == VK_RIGHT || vk == VK_UP {
							apply_hsv(cx, value, st, st.h, st.s, st.v, value[3] + 0.05, &res)
						}
					}
					opaque := color_well_hsv_to_linear(st.h, st.s, st.v, 1)
					if track := push_box(cx, {
						label       = "color-well-alpha-track",
						flags       = {.Draw_Bg, .Draw_Border, .Clip},
						layout_axis = .Horizontal,
						size_spec   = {SIZE_GROW, size_fixed(10)},
						style       = {
							bg_color     = the.colors.surface,
							border_color = the.colors.border,
							border_width = 1,
							corner_radii = {5, 5, 5, 5},
						},
					}, loc); track != nil {
						_ = leaf(cx, {
							label     = "color-well-alpha-grad",
							flags     = {.Draw_Bg},
							size_spec = {SIZE_GROW, SIZE_GROW},
							style     = {
								bg_color     = {opaque[0], opaque[1], opaque[2], 0},
								bg_color_end = opaque,
								bg_angle     = 90,
							},
						}, loc)
						pop_box(cx)
					}
					ax := clamp(clamp(value[3], 0, 1) * (picker_w - knob_d), 0, picker_w - knob_d)
					_ = leaf(cx, {
						label        = "color-well-alpha-knob",
						salt         = opts.salt + 76,
						flags        = {.Floating, .Draw_Bg, .Draw_Border, .Draw_Shadow},
						z_layer      = knob_z,
						float_anchor = .Parent_Top_Left,
						float_offset = {ax, (color_well_picker_bar_h - knob_d) * 0.5},
						size_spec    = {size_fixed(knob_d), size_fixed(knob_d)},
						style        = {
							bg_color     = {1, 1, 1, 1},
							border_color = the.colors.border,
							border_width = 1,
							shadow_sigma = 2.5,
							shadow_color = {0, 0, 0, 0.25},
							corner_radii = {knob_r, knob_r, knob_r, knob_r},
						},
					}, loc)
					pop_box(cx) // alpha_row
				}

				// 4. Live swatch preview + editable #rrggbb hex input.
				if hex_row := push_box(cx, {
					label       = "color-well-hex-row",
					layout_axis = .Horizontal,
					size_spec   = {size_fixed(picker_w), size_fixed(28)},
					gap         = 8,
					align       = .Center,
				}, loc); hex_row != nil {
					_ = leaf(cx, {
						label     = "color-well-preview",
						flags     = {.Draw_Bg, .Draw_Border},
						size_spec = {size_fixed(28), size_fixed(28)},
						style     = {
							bg_color     = value^,
							border_color = the.colors.border,
							border_width = 1,
							corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
						},
					}, loc)
					cur_hex := string(st.hex_buf[:clamp(st.hex_len, 0, len(st.hex_buf))])
					hex_res := text_input(cx, cur_hex, "color-well-hex-input", opts.salt + 90, picker_w - 36, "#000000", false, "", true, 28, false, 0, loc)
					hex_id = cx.last_box_id
					if hex_res.changed {
						n := min(len(hex_res.buffer), len(st.hex_buf))
						copy(st.hex_buf[:n], hex_res.buffer[:n])
						st.hex_len = n
						if parsed, valid := color_well_parse_hex(hex_res.buffer); valid {
							if !color_well_same(parsed, value^) {
								value^ = parsed
								res.changed = true
							}
							st.h, st.s, st.v = color_well_linear_to_hsv(value^)
							st.last_rgba = value^
							mark_state_dirty(cx)
						}
					} else if cx.win.focus_id != hex_id {
						canon := color_well_hex_lower(value^)
						if cur_hex != canon {
							color_well_sync_hex(st, value^)
						}
					}
					pop_box(cx) // hex_row
				}

				// 5. Swatches (6 columns x 2 rows, matching MyGo's 12 swatches).
				picker_palette := opts.colors
				mygo12: [12][4]f32
				if len(picker_palette) == 0 {
					mygo12 = color_well_mygo_swatches()
					picker_palette = mygo12[:]
				}
				sw_cols := 6
				si := 0
				for si < len(picker_palette) {
					srow := push_box(cx, {
						label       = "color-well-swatch-row",
						salt        = uintptr(si / sw_cols),
						layout_axis = .Horizontal,
						size_spec   = {size_fixed(picker_w), size_fixed(20)},
						gap         = color_well_grid_gap,
					}, loc)
					if srow == nil {
						break
					}
					for _ in 0 ..< sw_cols {
						if si >= len(picker_palette) {
							break
						}
						selected := color_well_same(value^, picker_palette[si])
						cell_border := the.colors.border
						cell_bw: f32 = 1
						if selected {
							cell_border = color_is(picker_palette[si], the.colors.fg, 0.12) ? the.colors.primary : the.colors.fg
							cell_bw = 2
						}
						cell := leaf(cx, {
							label     = "color-well-cell",
							salt      = uintptr(si),
							flags     = {.Draw_Bg, .Draw_Border, .Clickable},
							size_spec = {SIZE_GROW, SIZE_GROW},
							style     = {
								bg_color     = picker_palette[si],
								border_color = cell_border,
								border_width = cell_bw,
								corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
							},
							cursor    = .Pointer,
						}, loc)
						if cell != nil {
							a11y_annotate_id(cx, cell.id, .Button, color_well_hex_lower(picker_palette[si]), selected ? tr(cx, "selected") : "")
							if !selected && cx.win.hot_id == cell.id {
								cell.style.border_color = color_is(picker_palette[si], the.colors.fg, 0.12) ? the.colors.primary : the.colors.fg
								cell.style.border_width = odui_base.dip_to_px(1.5, cx.dpi_scale)
							}
							if res.picked < 0 && was_clicked(cx, cell.id) > 0 {
								res.picked = si
								if !color_well_same(value^, picker_palette[si]) {
									value^ = picker_palette[si]
									res.changed = true
								}
								st.h, st.s, st.v = color_well_linear_to_hsv(value^)
								st.last_rgba = value^
								color_well_sync_hex(st, value^)
								mark_state_dirty(cx)
							}
						}
						si += 1
					}
					pop_box(cx) // srow
				}
				pop_box(cx) // panel
			}
			// popup_begin only checks Escape when focus_id == popup root; close
			// cleanly when Escape is pressed while a picker child owns focus too.
			if f.open && !f.first && (cx.win.focus_id == sq_id || cx.win.focus_id == hue_id || cx.win.focus_id == alpha_id || cx.win.focus_id == hex_id) {
				if color_well_take_escape(cx) {
					f.open = false
					st.open = false
					mark_state_dirty(cx)
				}
			}
			popup_end(cx, f)
			return
		}

		palette := opts.colors
		fallback8: [8][4]f32
		fallback12: [12][4]f32
		if len(palette) == 0 {
			if opts.use_presets {
				fallback12 = color_well_presets()
				palette = fallback12[:]
			} else {
				fallback8 = {
					the.colors.primary,
					the.colors.danger,
					the.colors.success,
					the.colors.warning,
					the.colors.fg,
					the.colors.fg_muted,
					the.colors.elevated,
					the.colors.border,
				}
				palette = fallback8[:]
			}
		}

		panel := push_box(cx, {
			label       = "color-well-panel",
			layout_axis = .Vertical,
			size_spec   = {size_children(), size_children()},
			padding     = {color_well_panel_pad, color_well_panel_pad, color_well_panel_pad, color_well_panel_pad},
			gap         = color_well_grid_gap,
		}, loc)
		if panel != nil {
			i := 0
			for i < len(palette) {
				row := push_box(cx, {
					label       = "color-well-row",
					salt        = uintptr(i / color_well_columns),
					layout_axis = .Horizontal,
					size_spec   = {size_children(), size_fixed(color_well_cell_size)},
					gap         = color_well_grid_gap,
				}, loc)
				if row == nil {
					break
				}
				for _ in 0 ..< color_well_columns {
					if i >= len(palette) {
						break
					}
					selected := color_well_same(value^, palette[i])
					cell_border := the.colors.border
					cell_bw: f32 = 1
					if selected {
						cell_border = color_is(palette[i], the.colors.fg, 0.12) ? the.colors.primary : the.colors.fg
						cell_bw = 2
					}
					cell := leaf(cx, {
						label     = "color-well-cell",
						salt      = uintptr(i),
						flags     = {.Draw_Bg, .Draw_Border, .Clickable},
						size_spec = {size_fixed(color_well_cell_size), size_fixed(color_well_cell_size)},
						style     = {
							bg_color     = palette[i],
							border_color = cell_border,
							border_width = cell_bw,
							corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
						},
						cursor    = .Pointer,
					}, loc)
					if cell != nil {
						a11y_annotate_id(cx, cell.id, .Button, color_well_hex(palette[i]), selected ? tr(cx, "selected") : "")
						if !selected && cx.win.hot_id == cell.id {
							cell.style.border_color = color_is(palette[i], the.colors.fg, 0.12) ? the.colors.primary : the.colors.fg
							cell.style.border_width = odui_base.dip_to_px(1.5, cx.dpi_scale)
						}
						if res.picked < 0 && was_clicked(cx, cell.id) > 0 {
							res.picked = i
							if !color_well_same(value^, palette[i]) {
								value^ = palette[i]
								res.changed = true
							}
							mark_state_dirty(cx)
						}
					}
					i += 1
				}
				pop_box(cx) // row
			}

			// Live #RRGGBB readout footer.
			_ = leaf(cx, {
				label       = "color-well-hex",
				flags       = {.Draw_Bg, .Draw_Text, .Text_Optical_Center},
				size_spec   = {SIZE_GROW, size_fixed(22)},
				text_align  = .Center,
				text_valign = .Center,
				style       = {
					bg_color      = the.colors.surface,
					text_color    = the.colors.fg_muted,
					font_size_dip = the.metrics.font_caption,
					font_features = {.Tabular_Numbers},
					corner_radii  = {4, 4, 4, 4},
				},
				text        = color_well_hex(value^),
			}, loc)
			pop_box(cx) // panel
		}

		if res.picked >= 0 {
			// A pick is not a dismissal for the caller, but it closes the panel.
			f.open = false
			st.open = false
		}
		popup_end(cx, f)
	}
	return
}
