package odui_core

// §4 (M8): scrollbar geometry, drawing and hit entries.
//
// The bar is an overlay: it takes no space from the content, fades in while the
// pointer is over the viewport (or while scrolling / dragging) and is painted
// after the container's own subtree, so it sits on top of the content but below
// any floating layer.

import odui_base "odui:base"

SCROLLBAR_W :: f32(6)         // DIP
SCROLLBAR_INSET :: f32(2)     // DIP
SCROLLBAR_MIN_THUMB :: f32(16) // DIP
SCROLLBAR_GRAB :: f32(12)     // DIP

Scrollbar_Geometry :: struct {
	track: [4]f32, // visible track (physical px)
	thumb: [4]f32,
	grab:  [4]f32, // wider hit band flush to the viewport edge
}

// scrollbar_geometry is pure: viewport is already clipped to what the user can
// see. visible is false when the content fits (no bar is drawn or hit-tested).
scrollbar_geometry :: proc(
	viewport: [4]f32,
	axis: Axis2,
	offset, max_scroll: f32,
	width_dip: f32 = SCROLLBAR_W,
	dpi: f32 = 1,
	rtl: bool = false,
	insets: [4]f32 = {},
) -> (g: Scrollbar_Geometry, visible: bool) {
	vw := viewport[2] - viewport[0]
	vh := viewport[3] - viewport[1]
	if max_scroll <= 0.5 || vw <= 0 || vh <= 0 {
		return {}, false
	}
	w := odui_base.dip_to_px(width_dip, dpi)
	inset := odui_base.dip_to_px(SCROLLBAR_INSET, dpi)
	min_thumb := odui_base.dip_to_px(SCROLLBAR_MIN_THUMB, dpi)
	grab_w := odui_base.dip_to_px(SCROLLBAR_GRAB, dpi)
	off := clamp(offset, 0, max_scroll)

	switch axis {
	case .Vertical:
		x0 := rtl ? (viewport[0] + inset + insets[0]) : (viewport[2] - inset - insets[2] - w)
		x1 := rtl ? (viewport[0] + inset + insets[0] + w) : (viewport[2] - inset - insets[2])
		y0 := viewport[1] + inset + insets[1]
		y1 := max(y0, viewport[3] - inset - insets[3])
		g.track = [4]f32{x0, y0, x1, y1}
		track_len := max(0, g.track[3] - g.track[1])
		thumb_len := clamp(track_len * (vh / (vh + max_scroll)), min_thumb, track_len)
		t := off / max_scroll
		y := g.track[1] + (track_len - thumb_len) * t
		g.thumb = [4]f32{g.track[0], y, g.track[2], y + thumb_len}
		gx0 := rtl ? (viewport[0] + insets[0]) : (viewport[2] - insets[2] - grab_w)
		gx1 := rtl ? (viewport[0] + insets[0] + grab_w) : (viewport[2] - insets[2])
		g.grab = [4]f32{gx0, y, gx1, y + thumb_len}
	case .Horizontal:
		x0 := viewport[0] + inset + insets[0]
		x1 := max(x0, viewport[2] - inset - insets[2])
		y1 := viewport[3] - inset - insets[3]
		g.track = [4]f32{x0, y1 - w, x1, y1}
		track_len := max(0, g.track[2] - g.track[0])
		thumb_len := clamp(track_len * (vw / (vw + max_scroll)), min_thumb, track_len)
		t := off / max_scroll
		x := g.track[0] + (track_len - thumb_len) * t
		g.thumb = [4]f32{x, g.track[1], x + thumb_len, g.track[3]}
		g.grab = [4]f32{x, viewport[3] - insets[3] - grab_w, x + thumb_len, viewport[3] - insets[3]}
	}
	return g, true
}

// scrollbar_geometry_both computes both overlay bars with the far corner cut
// away, so the vertical and horizontal tracks never overlap. Each axis keeps
// its own thumb ratio and offset; the corner notch only shortens the track.
@(private)
scrollbar_geometry_both :: proc(
	viewport: [4]f32,
	off_x, max_x, off_y, max_y: f32,
	dpi: f32,
	rtl: bool = false,
) -> (v: Scrollbar_Geometry, v_visible: bool, h: Scrollbar_Geometry, h_visible: bool) {
	vw := viewport[2] - viewport[0]
	vh := viewport[3] - viewport[1]
	if vw <= 0 || vh <= 0 {
		return
	}
	w := odui_base.dip_to_px(SCROLLBAR_W, dpi)
	inset := odui_base.dip_to_px(SCROLLBAR_INSET, dpi)
	min_thumb := odui_base.dip_to_px(SCROLLBAR_MIN_THUMB, dpi)
	grab_w := odui_base.dip_to_px(SCROLLBAR_GRAB, dpi)
	v_visible = max_y > 0.5
	h_visible = max_x > 0.5
	if v_visible {
		y0 := viewport[1] + inset
		y1 := viewport[3] - inset
		if h_visible {
			y1 -= w
		}
		track_len := max(0, y1 - y0)
		thumb_len := clamp(track_len * (vh / (vh + max_y)), min_thumb, track_len)
		t := clamp(off_y, 0, max_y) / max_y
		y := y0 + (track_len - thumb_len) * t
		vx0 := rtl ? (viewport[0] + inset) : (viewport[2] - inset - w)
		vx1 := rtl ? (viewport[0] + inset + w) : (viewport[2] - inset)
		v.track = [4]f32{vx0, y0, vx1, y1}
		v.thumb = [4]f32{v.track[0], y, v.track[2], y + thumb_len}
		gx0 := rtl ? viewport[0] : (viewport[2] - grab_w)
		gx1 := rtl ? (viewport[0] + grab_w) : viewport[2]
		v.grab = [4]f32{gx0, y, gx1, y + thumb_len}
	}
	if h_visible {
		x0 := viewport[0] + inset
		x1 := viewport[2] - inset
		if v_visible {
			if rtl {
				x0 += w
			} else {
				x1 -= w
			}
		}
		track_len := max(0, x1 - x0)
		thumb_len := clamp(track_len * (vw / (vw + max_x)), min_thumb, track_len)
		t := clamp(off_x, 0, max_x) / max_x
		x := x0 + (track_len - thumb_len) * t
		h.track = [4]f32{x0, viewport[3] - inset - w, x1, viewport[3] - inset}
		h.thumb = [4]f32{x, h.track[1], x + thumb_len, h.track[3]}
		h.grab = [4]f32{x, viewport[3] - grab_w, x + thumb_len, viewport[3]}
	}
	return
}

// scrollbar_part_id derives the synthetic hit ids for a bar's track/thumb.
// They are process-local (never persisted) and cannot collide with a real
// gen_box_id output in practice. The axis is part of the id so a two-axis
// container can tell which bar a drag started on.
@(private)
scrollbar_part_id :: proc(owner: Box_ID, kind: Hit_Kind, axis: Axis2 = .Vertical) -> Box_ID {
	tag := u64(0xC2B2AE3D27D4EB4F)
	if kind == .Scroll_Thumb {
		tag = 0x9E3779B97F4A7C15
	}
	if axis == .Horizontal {
		tag = tag ~ 0xA24BAED4963EE407
	}
	return Box_ID(odui_base.hash_mix64(u64(owner) ~ tag))
}

// scrollbar_part_axis maps a synthetic bar id back to its axis.
@(private)
scrollbar_part_axis :: proc(owner, part: Box_ID) -> (axis: Axis2, ok: bool) {
	if part == scrollbar_part_id(owner, .Scroll_Track) || part == scrollbar_part_id(owner, .Scroll_Thumb) {
		return .Vertical, true
	}
	if part == scrollbar_part_id(owner, .Scroll_Track, .Horizontal) ||
	   part == scrollbar_part_id(owner, .Scroll_Thumb, .Horizontal) {
		return .Horizontal, true
	}
	return .Vertical, false
}

// scrollbar_publish_both caches the geometry of the bar the pointer is on (or
// dragging) in the single cached track/grab pair. Input's press and drag math
// reads that pair, and the axis comes from the synthetic id, so no per-axis
// geometry cache is needed.
@(private)
box_is_rtl :: proc(cx: ^Context, b: ^Box) -> bool {
	if !is_rtl(cx) {
		return false
	}
	for n := b; n != nil; n = n.parent {
		if .LTR_Island in n.flags {
			return false
		}
	}
	return true
}

@(private)
scrollbar_publish_both :: proc(win: ^Window, b: ^Box, inp: ^Frame_Input_State, dpi: f32, rtl: bool = false) {
	st := b.state
	if st == nil {
		return
	}
	v, v_visible, h, h_visible := scrollbar_geometry_both(
		intersect_rect(b.rect, b.clip_rect),
		st.scroll_offset[0],
		st.scroll_max[0],
		st.scroll_offset[1],
		st.scroll_max[1],
		dpi,
		rtl,
	)
	axis := Axis2.Vertical
	if !v_visible && h_visible {
		axis = .Horizontal
	}
	if win.thumb_owner == b.id {
		if a, ok := scrollbar_part_axis(b.id, win.pointer_capture); ok {
			axis = a
		}
	} else if inp.mouse_pos_valid {
		pos := inp.mouse_pos
		if h_visible && rect_contains(h.grab, pos) {
			axis = .Horizontal
		} else if v_visible && rect_contains(v.grab, pos) {
			axis = .Vertical
		} else if h_visible && rect_contains(h.track, pos) {
			axis = .Horizontal
		}
	}
	g: Scrollbar_Geometry
	visible := false
	if axis == .Horizontal {
		g = h
		visible = h_visible
	} else {
		g = v
		visible = v_visible
	}
	if visible {
		st.scrollbar_track = g.track
		st.scrollbar_grab = g.grab
	} else {
		st.scrollbar_track = {}
		st.scrollbar_grab = {}
	}
}

@(private)
emit_round_rect :: proc(cx: ^Context, clip: [4]f32, rect: [4]f32, color: [4]f32, radius: f32) {
	if p, ok := push_prim(cx); ok {
		p.kind = .Solid_Or_Gradient
		p.rect = rect
		p.clip_rect = clip
		p.corner_radii = {radius, radius, radius, radius}
		p.color_tl = premul_f16(color)
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		p.texture_slot = 0
		add_to_batch(cx.win, p, nil)
	}
}

// emit_scrollbar paints one container's bar. Called after that container's
// root subtree is recorded (frame.odin's record_scene).
@(private)
emit_scrollbar :: proc(cx: ^Context, b: ^Box) {
	st := b.state
	if st == nil || !b.scrollbar {
		return
	}
	// The bar belongs to its container's transformed frame and clip chain.
	cx.prim_world = b.world
	cx.prim_clip = b.world_transformed ? box_clip_poly(cx, b) : {}
	fade := clamp(st.scroll_fade, 0, 1)
	if fade <= 0.001 {
		return
	}
	k := fade
	track := color_mix(cx.theme.colors.fg, cx.theme.colors.surface, 0.92)
	thumb := color_mix(cx.theme.colors.surface, cx.theme.colors.fg_muted, 0.6)
	track[3] *= k
	thumb[3] *= k
	rtl := box_is_rtl(cx, b)
	if st.scroll_axis == SCROLL_AXIS_BOTH {
		v, v_visible, h, h_visible := scrollbar_geometry_both(
			intersect_rect(b.rect, b.clip_rect),
			st.scroll_offset[0],
			st.scroll_max[0],
			st.scroll_offset[1],
			st.scroll_max[1],
			cx.dpi_scale,
			rtl,
		)
		if v_visible {
			radius := max(1, (v.track[2] - v.track[0]) * 0.5)
			emit_round_rect(cx, b.clip_rect, v.track, track, radius)
			emit_round_rect(cx, b.clip_rect, v.thumb, thumb, radius)
		}
		if h_visible {
			radius := max(1, (h.track[3] - h.track[1]) * 0.5)
			emit_round_rect(cx, b.clip_rect, h.track, track, radius)
			emit_round_rect(cx, b.clip_rect, h.thumb, thumb, radius)
		}
		return
	}
	ax := int(st.scroll_axis)
	g, visible := scrollbar_geometry(
		intersect_rect(b.rect, b.clip_rect),
		Axis2(ax),
		st.scroll_offset[ax],
		st.scroll_max[ax],
		SCROLLBAR_W,
		cx.dpi_scale,
		rtl,
		b.scrollbar_insets,
	)
	if !visible {
		return
	}
	radius := max(1, (g.track[2] - g.track[0]) * 0.5)
	emit_round_rect(cx, b.clip_rect, g.track, track, radius)
	emit_round_rect(cx, b.clip_rect, g.thumb, thumb, radius)
}

// record_scrollbar_hits appends the track and thumb entries after a root's
// content entries: the thumb is recorded last so it wins the hit test.
@(private)
record_scrollbar_hits :: proc(cx: ^Context, win: ^Window, b: ^Box, seq: ^u32) {
	st := b.state
	if st == nil || !b.scrollbar {
		return
	}
	rtl := box_is_rtl(cx, b)
	if st.scroll_axis == SCROLL_AXIS_BOTH {
		v, v_visible, h, h_visible := scrollbar_geometry_both(
			intersect_rect(b.rect, b.clip_rect),
			st.scroll_offset[0],
			st.scroll_max[0],
			st.scroll_offset[1],
			st.scroll_max[1],
			win.dpi_scale,
			rtl,
		)
		if v_visible {
			hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Track), v.track, seq^, {}, b.id, drop_owner_of(b), .Scroll_Track)
			seq^ += 1
		}
		if h_visible {
			hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Track, .Horizontal), h.track, seq^, {}, b.id, drop_owner_of(b), .Scroll_Track)
			seq^ += 1
		}
		// Thumbs last: they must win the hit test over their own tracks.
		if v_visible {
			hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Thumb), v.grab, seq^, {}, b.id, drop_owner_of(b), .Scroll_Thumb)
			seq^ += 1
		}
		if h_visible {
			hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Thumb, .Horizontal), h.grab, seq^, {}, b.id, drop_owner_of(b), .Scroll_Thumb)
			seq^ += 1
		}
		return
	}
	ax := int(st.scroll_axis)
	g, visible := scrollbar_geometry(
		intersect_rect(b.rect, b.clip_rect),
		Axis2(ax),
		st.scroll_offset[ax],
		st.scroll_max[ax],
		SCROLLBAR_W,
		win.dpi_scale,
		rtl,
		b.scrollbar_insets,
	)
	if !visible {
		return
	}
	hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Track, Axis2(ax)), g.track, seq^, {}, b.id, drop_owner_of(b), .Scroll_Track)
	seq^ += 1
	hit_tree_record(win, scrollbar_part_id(b.id, .Scroll_Thumb, Axis2(ax)), g.grab, seq^, {}, b.id, drop_owner_of(b), .Scroll_Thumb)
	seq^ += 1
}
