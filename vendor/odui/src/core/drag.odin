package odui_core

// §14 (M11): drag and drop.
//
// A press over a `.draggable` box makes it the drag candidate; the box writes
// its payload into the window while it is rebuilt (payloads are build-time
// values, like every other Box field). Once the pointer travels past
// DRAG_THRESHOLD_DIP the drag becomes active: the source keeps the pointer
// capture, a ghost chip follows the pointer, and the release hands the payload
// to the nearest `.drop_target` ancestor of the topmost hit box whose
// `drop_mask` accepts the payload's type. Escape cancels. All state lives on
// the Window; the frame end clears it so a missed release cannot leak a drag
// into the next frame.

import "core:math"

import odui_base "odui:base"
import odui_shape "odui:text/shape"

DRAG_THRESHOLD_DIP :: f32(4)
DRAG_GHOST_OFFSET_DIP :: f32(12)
DRAG_GHOST_H_DIP :: f32(28)

Drag_Payload :: struct {
	type:  u64,
	data:  rawptr,
	label: string, // drawn in the ghost chip; may be empty
}

Drag_State :: struct {
	candidate: Box_ID, // the pressed box, before the threshold
	active:    bool,
	released:  bool, // a release happened this frame
	consumed:  bool, // a target accepted the payload
	cancelled: bool,
	hit:           Box_ID, // hit-tree box under the release point
	drop_id:       Box_ID, // nearest drop-target ancestor of hit
	hover_drop_id: Box_ID, // nearest drop-target ancestor under pointer while dragging
	start:         [2]f32,
	pos:       [2]f32,
	payload:   Drag_Payload,
	has_payload: bool,
}

// drag_update turns this frame's mouse events into drag state. Runs right after
// input routing, before build (the hit tree is the previous frame's).
@(private)
drag_update :: proc(cx: ^Context) {
	win := cx.win
	d := &win.drag
	// By reference: the Escape branch below strips the chord and sets
	// `consumed`, which must be visible to the rest of the frame.
	inp := &cx.input

	// Escape cancels an active drag and is consumed, so no popup closes.
	if d.active {
		for i in 0 ..< inp.key_count {
			chord := inp.key_chords[i]
			if chord.vk_code != VK_ESCAPE || chord.mods != {} {
				continue
			}
			for j in i + 1 ..< inp.key_count {
				inp.key_chords[j - 1] = inp.key_chords[j]
			}
			inp.key_count -= 1
			inp.consumed = true
			d.cancelled = true
			d.active = false
			d.candidate = 0
			d.hover_drop_id = 0
			d.payload = {}
			d.has_payload = false
			break
		}
	}

	for ev in inp.mouse_events[:inp.mouse_event_count] {
		if ev.button != .Left {
			continue
		}
		if ev.down {
			if id, ok := hit_test(win, ev.pos); ok {
				d.candidate = id
				d.start = ev.pos
				d.pos = ev.pos
				d.active = false
				d.released = false
				d.consumed = false
				d.cancelled = false
				d.hit = 0
				d.drop_id = 0
				d.hover_drop_id = 0
				d.payload = {}
				d.has_payload = false
			} else {
				// A press on empty space ends any stale gesture: without a hit
				// box there is nothing to drag from.
				drag_reset(d)
			}
		} else if d.candidate != 0 {
			d.released = true
			d.pos = ev.pos
			d.hit = 0
			d.drop_id = 0
			d.hover_drop_id = 0
			if e, ok := hit_test_entry(win, ev.pos); ok {
				d.hit = e.id
				d.drop_id = e.drop_id
			}
		}
	}
	// A lost release (capture stolen by alt-tab, a modal OS menu) would leave
	// the ghost following a button that is no longer down: cancel it.
	if d.active && !d.released && .Left not_in inp.buttons_down {
		drag_reset(d)
	}

	if d.candidate != 0 && d.has_payload && !d.active && !d.released && inp.mouse_pos_valid {
		threshold := odui_base.dip_to_px(DRAG_THRESHOLD_DIP, cx.dpi_scale)
		dx := inp.mouse_pos[0] - d.start[0]
		dy := inp.mouse_pos[1] - d.start[1]
		if abs(dx) >= threshold || abs(dy) >= threshold {
			d.active = true
		}
	}
	if d.active {
		if inp.mouse_pos_valid {
			d.pos = inp.mouse_pos
		}
		d.hover_drop_id = 0
		if !d.released {
			if e, ok := hit_test_entry(win, d.pos); ok {
				d.hover_drop_id = e.drop_id
			}
		}
	} else {
		d.hover_drop_id = 0
	}
}

// drag_attach is called by push_box while a drag candidate is being rebuilt: the
// box hands its payload to the drag state.
@(private)
drag_attach :: proc(cx: ^Context, b: ^Box) {
	if b == nil || !b.draggable {
		return
	}
	d := &cx.win.drag
	if d.candidate != b.id {
		return
	}
	d.payload = {type = b.drag_type, data = b.drag_data, label = b.drag_label}
	d.has_payload = true
}

// drag_active reports whether a drag is in progress (the source keeps its
// capture; a list can hide or dim the row being dragged).
drag_active :: #force_inline proc(cx: ^Context) -> bool {
	return cx.win.drag.active
}

// drag_payload returns the payload a source attached this frame.
drag_payload :: proc(cx: ^Context) -> (Drag_Payload, bool) {
	d := &cx.win.drag
	return d.payload, d.has_payload && (d.active || d.released)
}

// drag_source_active reports whether `id` is the box being dragged.
drag_source_active :: #force_inline proc(cx: ^Context, id: Box_ID) -> bool {
	d := &cx.win.drag
	return d.candidate == id && (d.active || d.released)
}

// drag_over_target reports whether an active drag with a compatible payload
// is currently hovering over `target_id`.
drag_over_target :: proc(cx: ^Context, target_id: Box_ID, mask: u64 = 0) -> (Drag_Payload, bool) {
	if cx == nil || cx.win == nil || target_id == 0 {
		return {}, false
	}
	d := &cx.win.drag
	if !d.active || d.released || d.cancelled || !d.has_payload || d.hover_drop_id != target_id {
		return {}, false
	}
	if mask != 0 && (d.payload.type & mask) == 0 {
		return {}, false
	}
	return d.payload, true
}

// drop_received is called by a `.drop_target` box while it is built. It answers
// true once for the target that owns the release hit, including releases over
// clickable descendants; the release must also be inside the target's own
// last-frame rect (a drop should not land on a clipped-away part).
drop_received :: proc(cx: ^Context, b: ^Box) -> (payload: Drag_Payload, ok: bool) {
	d := &cx.win.drag
	if b == nil || !b.drop_target || !d.released || d.consumed || d.cancelled || !d.has_payload {
		return {}, false
	}
	if d.drop_id != b.id {
		return {}, false
	}
	if b.drop_mask & d.payload.type == 0 {
		return {}, false
	}
	r := box_prev_rect(cx, b.id)
	if r[2] <= r[0] || r[3] <= r[1] {
		r = b.rect
	}
	if r[2] <= r[0] || r[3] <= r[1] {
		return {}, false
	}
	p := d.pos
	if p[0] < r[0] || p[0] >= r[2] || p[1] < r[1] || p[1] >= r[3] {
		return {}, false
	}
	d.consumed = true
	return d.payload, true
}

// drag_reset clears the whole gesture (cancel, lost release, empty press).
@(private)
drag_reset :: proc(d: ^Drag_State) {
	d.candidate = 0
	d.active = false
	d.released = false
	d.consumed = false
	d.cancelled = false
	d.hit = 0
	d.drop_id = 0
	d.hover_drop_id = 0
	d.payload = {}
	d.has_payload = false
}

drag_frame_end :: proc(cx: ^Context) {
	d := &cx.win.drag
	if d.released || d.cancelled {
		drag_reset(d)
	}
}

// emit_drag_ghost paints the chip that follows the pointer: a rounded, slightly
// translucent card with the payload label, right under the floating layers.
@(private)
emit_drag_ghost :: proc(cx: ^Context) {
	win := cx.win
	d := &win.drag
	if !d.active || !d.has_payload {
		return
	}
	// The ghost follows the pointer in window space, never a box's transform.
	cx.prim_world = MAT4_IDENTITY
	cx.prim_clip = {}
	the := cx.theme
	dpi := max(cx.dpi_scale, 0.01)
	pad_x := 10 * dpi
	label := d.payload.label
	fs := (^odui_shape.Font_System)(cx.fs)
	size_px := the.metrics.font_body * dpi
	run: ^odui_shape.Shaped_Run
	w := 28 * dpi
	if fs != nil && label != "" {
		run = odui_shape.shape_run(fs, label, 0, size_px, dpi)
		if run != nil {
			w = run.width + 2 * pad_x
		}
	}
	h := DRAG_GHOST_H_DIP * dpi
	if run != nil {
		h = max(h, run.line_height + 12 * dpi)
	}
	x0 := d.pos[0] + DRAG_GHOST_OFFSET_DIP * dpi
	y0 := d.pos[1] + DRAG_GHOST_OFFSET_DIP * dpi
	win_w := f32(win.physical_size[0])
	win_h := f32(win.physical_size[1])
	if x0 + w > win_w {
		x0 = win_w - w
	}
	if y0 + h > win_h {
		y0 = win_h - h
	}
	x0 = max(f32(0), x0)
	y0 = max(f32(0), y0)
	clip := [4]f32{0, 0, win_w, win_h}
	radius := 6 * dpi
	ghost_alpha :: f32(0.85)
	if p, ok := push_prim(cx); ok {
		sigma := odui_base.dip_to_px(4, cx.dpi_scale)
		shadow_pad := math.ceil(sigma * 3.0) + 1
		shadow_dy := odui_base.dip_to_px(2, cx.dpi_scale)
		shadow_tint := luminance(the.colors.bg) > 0.5 ? the.colors.fg : the.colors.bg
		p.kind = .Shadow
		p.rect = {
			x0 - shadow_pad,
			y0 - shadow_pad + shadow_dy,
			x0 + w + shadow_pad,
			y0 + h + shadow_pad + shadow_dy,
		}
		p.clip_rect = clip
		p.corner_radii = {radius, radius, radius, radius}
		p.shadow_sigma = sigma
		p.param0 = shadow_pad
		p.color_tl = premul_f16({shadow_tint[0], shadow_tint[1], shadow_tint[2], 0.18})
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		p.texture_slot = 0
		add_to_batch(win, p, nil)
	}
	if p, ok := push_prim(cx); ok {
		p.kind = .Solid_Or_Gradient
		p.rect = {x0, y0, x0 + w, y0 + h}
		p.clip_rect = clip
		p.corner_radii = {radius, radius, radius, radius}
		c := the.colors.bg
		p.color_tl = premul_f16({c[0], c[1], c[2], ghost_alpha})
		p.color_tr = p.color_tl
		p.color_br = p.color_tl
		p.color_bl = p.color_tl
		bc := color_mix(the.colors.border, the.colors.primary, 0.45)
		p.border_color = premul_f16({bc[0], bc[1], bc[2], 0.90})
		p.border_width = dpi
		p.texture_slot = 0
		add_to_batch(win, p, nil)
	}
	if run == nil || len(run.glyphs) == 0 {
		return
	}
	size_q := odui_shape.font_size_quarter(size_px)
	if win.backend != nil && win.backend.prepare_glyphs != nil {
		if !win.backend.prepare_glyphs(win.backend.user_data, run, size_q) {
			if win.backend.flush_batches != nil {
				win.backend.flush_batches(win.backend.user_data, win)
			}
			win.debug_prim_flushed += win.scene.prim_count
			win.scene.prim_count = 0
			win.scene.batch_count = 0
			if !win.backend.prepare_glyphs(win.backend.user_data, run, size_q) {
				return
			}
		}
	}
	pen_x := x0 + pad_x
	pen_y := y0 + (h - run.line_height) * 0.5 + run.ascent
	fg := the.colors.fg
	fg_col := straight_f16({fg[0], fg[1], fg[2], ghost_alpha})
	for g in run.glyphs {
		if g.advance == 0 {
			continue
		}
		uv := g.uv
		slice := g.slice
		uv_ok := g.uv_valid
		if !uv_ok && win.backend != nil && win.backend.glyph_uv != nil {
			uv, slice, uv_ok = win.backend.glyph_uv(win.backend.user_data, g.font_id, g.glyph, size_q)
		}
		if !uv_ok {
			continue
		}
		if p, ok := push_prim(cx); ok {
			p.kind = .Glyph_R8
			p.rect = {
				pen_x + g.x + g.x_off,
				pen_y + g.y_off,
				pen_x + g.x + g.x_off + g.ink_w,
				pen_y + g.y_off + g.ink_h,
			}
			p.clip_rect = clip
			p.uv_rect = uv
			p.color_tl = fg_col
			p.color_tr = p.color_tl
			p.color_br = p.color_tl
			p.color_bl = p.color_tl
			p.param0 = 0
			p.texture_slot = 0
			p.flags = u16(slice & 0x0F)
			add_to_batch(win, p, nil)
		}
	}
}
