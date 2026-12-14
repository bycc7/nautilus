package odui_core

import "core:fmt"
import "core:math"
import "core:mem"
import "core:time"
import "core:mem/virtual"

import odui_base "odui:base"
import odui_shape "odui:text/shape"

// §3.1 seven layout contracts + §3.2 four linear passes.

Layout_Context :: struct {
	cx:   ^Context,
	fs:   ^odui_shape.Font_System,
	pass: int,
	// §3.2 Pass 4: set when the focused box was placed this frame; if not, the
	// context bits are stale and must be cleared (M1). A pointer because
	// place_pass receives the context by value.
	found_focus: ^bool,
}

// measure_box_height_px runs Pass 1 (measure) on a freshly built subtree and
// returns its outer height in physical px (calc size plus margins). For
// same-frame height animation (disclosure bodies): the caller still gets the
// next full layout pass later in the frame, so the only lasting effect is
// the calc sizes this writes, which that pass recomputes.
measure_box_height_px :: proc(cx: ^Context, b: ^Box) -> f32 {
	if cx == nil || b == nil {
		return 0
	}
	lc := Layout_Context{cx = cx, fs = cx.fs, pass = 1}
	measure_pass(lc, b)
	return b.calc_size[1] + margin_span(b, 1)
}

// The content box. A border is painted inside the box rect but *outside* the
// padding (CSS/Flutter semantics), so content starts at border + padding on
// each side and the content size is the box size minus 2*(border + padding).
// mygo's padX/padY and contentX/contentY are the same model. Every consumer of
// a box's content box goes through these helpers; a box that paints no border
// (zero width, or no .Draw_Border) returns exactly its padding, unchanged.
content_lo :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return border_px(b) + (axis == 0 ? b.padding[0] : b.padding[1])
}

content_hi :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return border_px(b) + (axis == 0 ? b.padding[2] : b.padding[3])
}

content_span :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return content_lo(b, axis) + content_hi(b, axis)
}

// border_px is the border band layout must reserve: a box only gets one when
// it actually paints the border. A chromeless box may keep border_width for a
// focus style it never draws, and reserving space for it would shrink content.
border_px :: #force_inline proc(b: ^Box) -> f32 {
	return .Draw_Border in b.flags ? b.style.border_width : 0
}

// measure_pass is Pass 1: bottom-up intrinsic size. Grow children contribute
// only their min_px; wrap text measures as a single unwrapped line.
measure_pass :: proc(lc: Layout_Context, b: ^Box) {
	if b == nil {
		return
	}
	for c := b.first; c != nil; c = c.next {
		measure_pass(lc, c)
	}

	pad_w := content_span(b, 0)
	pad_h := content_span(b, 1)

	// The two axes are written out rather than looped: this is the hottest
	// function in the frame and the loop overhead showed up in the profile.
	spec0 := b.size_spec[0]
	switch spec0.kind {
	case .Fixed:
		b.calc_size[0] = spec0.value // physical px from push; fractional DIPs survive (§2.5 rev)
	case .Text_Content:
		w := measure_text_width(lc, b)
		if .Wrap_Text in b.flags {
			w = math.ceil(w)
		}
		b.calc_size[0] = max(w + pad_w, spec0.min_dip)
		if spec0.max_dip > 0 {
			b.calc_size[0] = min(b.calc_size[0], spec0.max_dip)
		}
	case .Children_Sum:
		b.calc_size[0] = max((b.first == nil ? 0 : measure_children(lc, b, .Horizontal)) + pad_w, spec0.min_dip)
	case .Grow:
		b.calc_size[0] = spec0.min_dip
	}
	spec1 := b.size_spec[1]
	switch spec1.kind {
	case .Fixed:
		b.calc_size[1] = spec1.value
	case .Text_Content:
		b.calc_size[1] = measure_text_height(lc, b) + pad_h
	case .Children_Sum:
		b.calc_size[1] = max((b.first == nil ? 0 : measure_children(lc, b, .Vertical)) + pad_h, spec1.min_dip)
	case .Grow:
		b.calc_size[1] = spec1.min_dip
	}
	b.calc_size[0] = max(b.calc_size[0], pad_w)
	b.calc_size[1] = max(b.calc_size[1], pad_h)
}

@(private)
measure_text_width :: proc(lc: Layout_Context, b: ^Box) -> f32 {
	if b.text == "" {
		return 0
	}
	if lc.fs == nil {
		return f32(len(b.text)) * 7
	}
	// Text_Content needs the single-line width; shape_run is cached, so repeat
	// measurement of the same string costs one hash lookup (§5.1).
	return shape_run_box(lc.fs, b, b.text, lc.cx.dpi_scale).width
}

@(private)
measure_text_height :: proc(lc: Layout_Context, b: ^Box) -> f32 {
	if b.text == "" {
		return 0
	}
	if lc.fs == nil {
		return text_line_box(b, font_px(b), font_px(b))
	}
	// Native shaping can reject a line and fall back to stb; the box must use
	// the metrics of the run it will actually draw, not the requested backend.
	// The line box (theme rhythm) is the layout height; the shaped height only
	// floors it for faces whose own metrics are taller.
	return text_line_box(b, font_px(b), text_box_height(lc.fs, b, lc.cx.dpi_scale))
}

@(private)
font_px :: #force_inline proc(b: ^Box) -> f32 {
	size := b.style.font_size_dip
	if size <= 0 {
		// Font sizes stay push-quantized (§2.5 rev: box lengths keep their
		// fraction and quantize at the Pass 4 exit; shaping sizes round here).
		size = 14
	}
	return size
}

// Margin helpers. `margin` is physical px in left, top, right, bottom order;
// the low edge is left/top and the high edge is right/bottom for an axis.
@(private)
margin_lo :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return axis == 0 ? b.margin[0] : b.margin[1]
}

@(private)
margin_hi :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return axis == 0 ? b.margin[2] : b.margin[3]
}

@(private)
margin_span :: #force_inline proc(b: ^Box, axis: int) -> f32 {
	return margin_lo(b, axis) + margin_hi(b, axis)
}

// auto_edges reports which ends of `axis` ask for CSS margin:auto space.
@(private)
auto_edges :: #force_inline proc(b: ^Box, axis: int) -> (lo, hi: bool) {
	if axis == 0 {
		return .Left in b.auto_margin, .Right in b.auto_margin
	}
	return .Top in b.auto_margin, .Bottom in b.auto_margin
}

// measure_children computes the intrinsic children extent along `axis`:
// along b.layout_axis (main axis) it sums outer sizes (margin included) + gaps;
// along the cross axis it takes the maximum child outer extent.
@(private)
measure_children :: proc(lc: Layout_Context, b: ^Box, axis: Axis2) -> f32 {
	ax := int(axis)
	if axis == b.layout_axis {
		total: f32 = 0
		count := 0
		for c := b.first; c != nil; c = c.next {
			total += c.calc_size[ax] + margin_span(c, ax)
			count += 1
		}
		if count > 1 {
			total += b.gap * f32(count - 1)
		}
		return total
	}
	best: f32 = 0
	for c := b.first; c != nil; c = c.next {
		extent := c.calc_size[ax] + margin_span(c, ax)
		if extent > best {
			best = extent
		}
	}
	return best
}

// arrange_pass is Pass 2 (and the Y redo of Pass 3): distribute available space
// among children, then recurse.
arrange_pass :: proc(lc: Layout_Context, b: ^Box, avail_w, avail_h: f32) {
	if b == nil {
		return
	}
	if b.first == nil {
		arrange_leaf(lc, b, avail_w, avail_h)
		return
	}
	// Resolve this box's own size against the slot the parent offered.
	for axis in 0 ..< 2 {
		avail := axis == 0 ? avail_w : avail_h
		spec := b.size_spec[axis]
		intrinsic := b.calc_size[axis]
		size := intrinsic
		switch spec.kind {
		case .Grow:
			// Grow expands into the offered slot, clamped to its own bounds.
			min_px := spec.min_dip
			max_px := spec.max_dip > 0 ? spec.max_dip : avail
			size = clamp(avail, min_px, max(max_px, min_px))
		case .Children_Sum, .Text_Content:
			// §3.1.3/§3.1.2: intrinsic size is a ceiling, never a floor that
			// grows; the box shrinks toward min_px when the slot is tight.
			size = min(intrinsic, max(avail, min_size_for(b, axis)))
		case .Fixed:
			size = intrinsic
		}
		b.calc_size[axis] = size
	}

	inner_w := max(0, b.calc_size[0] - content_span(b, 0))
	inner_h := max(0, b.calc_size[1] - content_span(b, 1))

	// Main-axis distribution.
	ax := int(b.layout_axis)
	main_inner := ax == 0 ? inner_w : inner_h
	cross_inner := ax == 0 ? inner_h : inner_w

	if b.wrap {
		arrange_wrapped(lc, b, ax, main_inner, cross_inner)
		return
	}

	count := 0
	sum_pref: f32 = 0
	sum_grow_weight: f32 = 0
	for c := b.first; c != nil; c = c.next {
		count += 1
		spec := c.size_spec[ax]
		if spec.kind == .Grow {
			// Reset to the minimum before redistributing so a second arrange
			// pass (Y redo, or a re-entrant solve) is idempotent (§3.2).
			c.calc_size[ax] = spec.min_dip
			sum_grow_weight += max(spec.value, 0.001)
			sum_pref += c.calc_size[ax]
		} else {
			sum_pref += c.calc_size[ax]
		}
		// Margins are fixed physical space: they participate in the flow just
		// like the child's own extent (negative values overlap neighbours).
		sum_pref += margin_span(c, ax)
	}
	gaps := count > 1 ? b.gap * f32(count - 1) : 0
	rem := main_inner - sum_pref - gaps

	if rem > 0 && sum_grow_weight > 0 {
		// §3.2 Pass 2: distribute by weight, clamp to [min,max], re-distribute
		// leftovers among unsaturated siblings. The second round only runs when a
		// sibling actually saturated its max_px in the first one.
		left := rem
		any_capped := false
		round_weight := sum_grow_weight
		for round in 0 ..< 2 {
			if left <= 0.001 || round_weight <= 0 {
				break
			}
			distributed: f32 = 0
			capped_now := false
			for c := b.first; c != nil; c = c.next {
				spec := c.size_spec[ax]
				if spec.kind != .Grow {
					continue
				}
				max_px := spec.max_dip
				w := max(spec.value, 0.001)
				add := left * (w / round_weight)
				new_size := c.calc_size[ax] + add
				if max_px > 0 && new_size >= max_px {
					new_size = max_px
					capped_now = true
				}
				distributed += new_size - c.calc_size[ax]
				c.calc_size[ax] = new_size
			}
			left -= distributed
			any_capped = any_capped || capped_now
			if !capped_now || distributed <= 0.001 {
				break
			}
			// Recompute the weight of the still-unsaturated siblings.
			round_weight = 0
			for c := b.first; c != nil; c = c.next {
				spec := c.size_spec[ax]
				if spec.kind != .Grow {
					continue
				}
				max_px := spec.max_dip
				if max_px <= 0 || c.calc_size[ax] < max_px - 0.5 {
					round_weight += max(spec.value, 0.001)
				}
			}
		}
		_ = any_capped
	} else if rem < 0 && .Scrollable not_in b.flags {
		// §3.2: shrink by (1 - strictness), stop at min_px, allow overflow.
		// §3.1.7 (M8): a Scrollable container's content keeps its intrinsic
		// size on the scroll axis; overflow is what the scrollbar exists for.
		need := -rem
		total_shrink: f32 = 0
		for c := b.first; c != nil; c = c.next {
			total_shrink += max(0, 1.0 - c.size_spec[ax].strictness)
		}
		if total_shrink > 0 {
			for c := b.first; c != nil; c = c.next {
				spec := c.size_spec[ax]
				sw := max(0, 1.0 - spec.strictness)
				if sw <= 0 {
					continue
				}
				min_px := min_size_for(c, ax)
				cut := need * (sw / total_shrink)
				c.calc_size[ax] = max(min_px, c.calc_size[ax] - cut)
			}
		}
	}

	// Cross-axis stretch (§3.1.3) and recursion share one walk: a child's slot
	// is fully known once its cross size is set.
	cax := 1 - ax
	// A both-axis scroller keeps the cross axis at intrinsic size; clamping it
	// to the viewport would make horizontal overflow impossible.
	cross_scrolls := b.state != nil && b.state.scroll_axis == SCROLL_AXIS_BOTH
	for c := b.first; c != nil; c = c.next {
		spec := c.size_spec[cax]
		cross_avail := max(0, cross_inner - margin_span(c, cax))
		switch spec.kind {
		case .Grow:
			c.calc_size[cax] = cross_avail
		case .Children_Sum, .Text_Content:
			if !cross_scrolls {
				c.calc_size[cax] = min(c.calc_size[cax], cross_avail)
			}
		case .Fixed:
		}
		arrange_pass(lc, c, c.calc_size[0], c.calc_size[1])
	}
}

// arrange_leaf resolves one leaf's size against the offered slot (§3.1) without
// entering any child loop.
@(private)
wrap_next_line :: proc(b: ^Box, start: ^Box, ax: int, main_inner: f32) -> (
	line_end: ^Box,
	line_main: f32,
	line_cross: f32,
	line_count: int,
) {
	cax := 1 - ax
	c := start
	for c != nil {
		if .Floating in c.flags {
			c = c.next
			continue
		}
		c_main := c.calc_size[ax] + margin_span(c, ax)
		add := line_count > 0 ? b.gap + c_main : c_main
		if line_count > 0 && line_main + add > main_inner + 0.5 {
			return c, line_main, line_cross, line_count
		}
		line_main += add
		c_cross := c.calc_size[cax] + margin_span(c, cax)
		if c_cross > line_cross {
			line_cross = c_cross
		}
		line_count += 1
		c = c.next
	}
	return nil, line_main, line_cross, line_count
}

@(private)
measure_wrapped_cross :: proc(b: ^Box) -> f32 {
	ax := int(b.layout_axis)
	main_inner := max(0, b.calc_size[ax] - content_span(b, ax))
	total_cross: f32 = 0
	lines := 0
	cur := b.first
	for cur != nil {
		next_line, _, line_cross, count := wrap_next_line(b, cur, ax, main_inner)
		if count == 0 {
			break
		}
		if lines > 0 {
			total_cross += b.gap
		}
		total_cross += line_cross
		lines += 1
		cur = next_line
	}
	return total_cross
}

@(private)
arrange_wrapped :: proc(lc: Layout_Context, b: ^Box, ax: int, main_inner, cross_inner: f32) {
	cax := 1 - ax
	// Reset Grow children on main axis to their minimum before line-breaking so
	// repeated arrange passes (e.g., Pass 3 Y-redo) are idempotent.
	for c := b.first; c != nil; c = c.next {
		if .Floating in c.flags {
			continue
		}
		if c.size_spec[ax].kind == .Grow {
			c.calc_size[ax] = c.size_spec[ax].min_dip
		}
	}

	cur := b.first
	for cur != nil {
		next_line, line_main, line_cross, count := wrap_next_line(b, cur, ax, main_inner)
		if count == 0 {
			break
		}

		// Single oversized item on its own line shrinks to fit main_inner.
		if count == 1 && line_main > main_inner && .Scrollable not_in b.flags {
			for c := cur; c != next_line; c = c.next {
				if .Floating in c.flags {
					continue
				}
				if c.size_spec[ax].strictness < 1.0 {
					min_px := min_size_for(c, ax)
					c.calc_size[ax] = max(min_px, main_inner - margin_span(c, ax))
				}
			}
		} else if rem := main_inner - line_main; rem > 0 {
			// Distribute remaining line space among Grow children on this line.
			round_weight: f32 = 0
			for c := cur; c != next_line; c = c.next {
				if .Floating not_in c.flags && c.size_spec[ax].kind == .Grow {
					round_weight += max(c.size_spec[ax].value, 0.001)
				}
			}
			if round_weight > 0 {
				left := rem
				for _ in 0 ..< 2 {
					if left <= 0.001 || round_weight <= 0 {
						break
					}
					distributed: f32 = 0
					capped_now := false
					for c := cur; c != next_line; c = c.next {
						if .Floating in c.flags || c.size_spec[ax].kind != .Grow {
							continue
						}
						spec := c.size_spec[ax]
						max_px := spec.max_dip
						w := max(spec.value, 0.001)
						new_size := c.calc_size[ax] + left * (w / round_weight)
						if max_px > 0 && new_size >= max_px {
							new_size = max_px
							capped_now = true
						}
						distributed += new_size - c.calc_size[ax]
						c.calc_size[ax] = new_size
					}
					left -= distributed
					if !capped_now || distributed <= 0.001 {
						break
					}
					round_weight = 0
					for c := cur; c != next_line; c = c.next {
						if .Floating in c.flags || c.size_spec[ax].kind != .Grow {
							continue
						}
						max_px := c.size_spec[ax].max_dip
						if max_px <= 0 || c.calc_size[ax] < max_px - 0.5 {
							round_weight += max(c.size_spec[ax].value, 0.001)
						}
					}
				}
			}
		}

		for c := cur; c != next_line; c = c.next {
			if .Floating in c.flags {
				continue
			}
			if c.size_spec[cax].kind == .Grow {
				c.calc_size[cax] = max(0, line_cross - margin_span(c, cax))
			}
			arrange_pass(lc, c, c.calc_size[0], c.calc_size[1])
		}
		cur = next_line
	}
	_ = cross_inner
}

@(private)
arrange_leaf :: proc(lc: Layout_Context, b: ^Box, avail_w, avail_h: f32) {
	spec0 := b.size_spec[0]
	switch spec0.kind {
	case .Grow:
		min_px := spec0.min_dip
		max_px := spec0.max_dip > 0 ? spec0.max_dip : avail_w
		b.calc_size[0] = clamp(avail_w, min_px, max(max_px, min_px))
	case .Children_Sum, .Text_Content:
		b.calc_size[0] = min(b.calc_size[0], max(avail_w, min_size_for(b, 0)))
	case .Fixed:
	}
	spec1 := b.size_spec[1]
	switch spec1.kind {
	case .Grow:
		min_px := spec1.min_dip
		max_px := spec1.max_dip > 0 ? spec1.max_dip : avail_h
		b.calc_size[1] = clamp(avail_h, min_px, max(max_px, min_px))
	case .Children_Sum, .Text_Content:
		b.calc_size[1] = min(b.calc_size[1], max(avail_h, min_size_for(b, 1)))
	case .Fixed:
	}
}

@(private)
min_size_for :: proc(b: ^Box, axis: int) -> f32 {
	spec := b.size_spec[axis]
	pad := content_span(b, axis)
	switch spec.kind {
	case .Fixed:
		return spec.value
	case .Grow, .Children_Sum:
		return max(spec.min_dip, pad)
	case .Text_Content:
		return max(pad, spec.min_dip)
	}
	return pad
}

// wrap_pass is Pass 3: with X finalized, wrap text and recompute heights.
// Returns true when any box actually changed height, which is the only case
// that needs the Y-axis redo (§3.2).
wrap_pass :: proc(lc: Layout_Context, b: ^Box) -> bool {
	if b == nil {
		return false
	}
	changed := false
	for c := b.first; c != nil; c = c.next {
		if wrap_pass(lc, c) {
			changed = true
		}
	}
	// Wrapping changed a descendant's height, so this box's own intrinsic
	// height (its content fit) is stale: Pass 1 measured the unwrapped line.
	// Recompute it here, bottom-up, or the Y redo below hands this box's old
	// slot to it and the wrapped text steals height from its siblings.
	if b.wrap && b.first != nil {
		cax := 1 - int(b.layout_axis)
		if b.size_spec[cax].kind == .Children_Sum {
			new_cross := measure_wrapped_cross(b) + content_span(b, cax)
			if new_cross != b.calc_size[cax] {
				b.calc_size[cax] = new_cross
				changed = true
			}
		}
	} else if changed && b.first != nil && b.size_spec[1].kind == .Children_Sum {
		new_h := measure_children(lc, b, .Vertical) + content_span(b, 1)
		if new_h != b.calc_size[1] {
			b.calc_size[1] = new_h
		}
	}
	if .Wrap_Text not_in b.flags || b.text == "" || lc.fs == nil {
		return changed
	}
	max_w := b.calc_size[0] - content_span(b, 0)
	if max_w <= 0 {
		return changed
	}
	// When a wrapping Text_Content box fit inside its max_dip on one line,
	// add a tiny slack so float rounding in glyph sums never triggers a
	// spurious wrap on the last word.
	wrap_w := max_w
	if b.size_spec[0].kind == .Text_Content && (b.size_spec[0].max_dip <= 0 || b.calc_size[0] < b.size_spec[0].max_dip - 0.5) {
		wrap_w += 0.5
	}
	alloc := virtual.arena_allocator(lc.cx.arena)
	st := odui_shape.shape_text_styled(
		lc.fs, b.text, shape_style_for_box(lc.fs, b), font_px(b), lc.cx.dpi_scale,
		true, wrap_w, alloc,
	)
	if b.max_lines > 0 && int(st.line_count) > b.max_lines {
		st.line_count = u16(b.max_lines)
		st.lines = st.lines[:b.max_lines]
	}
	b.shaped = st
	// Shrink-wrap a capped Text_Content box (such as a wrapped tooltip) to its
	// longest wrapped line so padding stays balanced on both sides.
	if b.size_spec[0].kind == .Text_Content && b.size_spec[0].max_dip > 0 && st.line_count > 1 {
		longest: f32 = 0
		for ln in st.lines {
			longest = max(longest, ln.width)
		}
		if longest > 0 {
			b.calc_size[0] = min(b.calc_size[0], math.ceil(longest) + content_span(b, 0))
		}
	}
	// Respect explicit Fixed heights (e.g. multiline text_area): only grow/shrink
	// boxes whose vertical sizing tracks content.
	if b.size_spec[1].kind != .Fixed {
		line_h := text_line_box(b, font_px(b), st.run.line_height)
		new_h := f32(st.line_count) * line_h + content_span(b, 1)
		if new_h != b.calc_size[1] {
			b.calc_size[1] = new_h
			changed = true
		}
	}
	return changed
}

// place_pass is Pass 4: absolute coordinates, scroll offset, clipping, floating
// anchors, baseline alignment, and focus path collection.
place_pass :: proc(lc: Layout_Context, b: ^Box, origin_x, origin_y: f32, clip: [4]f32, parent_lum: f32 = 0) {
	if b == nil {
		return
	}
	// Only a .Cover image fit below revalidates this; clearing every pass keeps
	// a box whose fit changed back to non-Cover from clipping to a stale rect.
	b.cover_clip_valid = false
	// §3.2 Pass 4: the box's own rect spans its full extent; padding offsets the
	// *content* (children), never the box itself. `origin` is the outer slot the
	// parent reserved (margin box); the physical margin shifts the box inside it,
	// and translate is a post-layout visual offset applied to the whole subtree.
	vis_x := origin_x + b.margin[0] + b.translate[0]
	vis_y := origin_y + b.margin[1] + b.translate[1]
	b.rect = [4]f32{
		vis_x, vis_y,
		vis_x + b.calc_size[0], vis_y + b.calc_size[1],
	}
	x0 := vis_x + content_lo(b, 0)
	y0 := vis_y + content_lo(b, 1)

	// Clip rect intersects with ancestors that declare .Clip.
	b.clip_rect = clip
	if .Clip in b.flags {
		b.clip_rect = intersect_rect(clip, b.rect)
	}

	// §3.2 Pass 4 / §4 (M8): publish the scroll extent and clamp. The wheel
	// writes target_scroll; Pass 4 is the one place that knows the true content
	// size, so it clamps both values and pins the cross axis at 0.
	if .Scrollable in b.flags {
		sax := int(b.layout_axis)
		if st := b.state; st != nil && st.scroll_axis == SCROLL_AXIS_BOTH {
			// Two-axis: the primary axis sums children and gaps like a flow,
			// the cross axis takes the widest child. Both axes clamp on their
			// own, so a wide row and a tall column scroll independently.
			cax := 1 - sax
			extent: [2]f32
			n := 0
			for c := b.first; c != nil; c = c.next {
				extent[sax] += c.calc_size[sax] + margin_span(c, sax)
				extent[cax] = max(extent[cax], c.calc_size[cax] + margin_span(c, cax))
				n += 1
			}
			if n > 1 {
				extent[sax] += b.gap * f32(n - 1)
			}
			pad := [2]f32{
				content_span(b, 0),
				content_span(b, 1),
			}
			viewport := [2]f32{
				max(0, b.calc_size[0] - pad[0]),
				max(0, b.calc_size[1] - pad[1]),
			}
			for axis in 0 ..< 2 {
				max_scroll := max(0, extent[axis] - viewport[axis])
				st.scroll_max[axis] = max_scroll
				st.scroll_offset[axis] = clamp(st.scroll_offset[axis], 0, max_scroll)
				st.target_scroll[axis] = clamp(st.target_scroll[axis], 0, max_scroll)
			}
			st.scroll_viewport = viewport[sax]
			if b.scrollbar {
				scrollbar_publish_both(lc.cx.win, b, &lc.cx.input, lc.cx.dpi_scale, box_is_rtl(lc.cx, b))
			}
		} else {
			extent: f32 = 0
			n := 0
			for c := b.first; c != nil; c = c.next {
				extent += c.calc_size[sax] + margin_span(c, sax)
				n += 1
			}
			if n > 1 {
				extent += b.gap * f32(n - 1)
			}
			pad := content_span(b, sax)
			max_scroll := max(0, extent - max(0, b.calc_size[sax] - pad))
			if st := b.state; st != nil {
				st.scroll_axis = u8(sax)
				st.scroll_max[sax] = max_scroll
				st.scroll_max[1 - sax] = 0
				st.scroll_viewport = max(0, b.calc_size[sax] - pad)
				st.scroll_offset[sax] = clamp(st.scroll_offset[sax], 0, max_scroll)
				st.scroll_offset[1 - sax] = 0
				st.target_scroll[sax] = clamp(st.target_scroll[sax], 0, max_scroll)
				st.target_scroll[1 - sax] = 0
				if b.scrollbar {
					g, visible := scrollbar_geometry(
						intersect_rect(b.rect, b.clip_rect),
						Axis2(sax),
						st.scroll_offset[sax],
						max_scroll,
						SCROLLBAR_W,
						lc.cx.dpi_scale,
						box_is_rtl(lc.cx, b),
						b.scrollbar_insets,
					)
					if visible {
						st.scrollbar_track = g.track
						st.scrollbar_grab = g.grab
					}
				}
			}
		}
	}

	// §12 (M9): image fit adjusts the drawn rect after placement; the layout
	// size is unchanged. ext_params = (image_w, image_h).
	if (.External_RGBA in b.flags || .External_Gray16 in b.flags) && b.image_fit != .None &&
	   b.ext_size[0] > 0 && b.ext_size[1] > 0 {
		bw := b.rect[2] - b.rect[0]
		bh := b.rect[3] - b.rect[1]
		iw := b.ext_size[0]
		ih := b.ext_size[1]
		scale: f32 = 0
		if b.image_fit == .Contain {
			scale = min(bw / iw, bh / ih)
		} else if b.image_fit == .Cover {
			scale = max(bw / iw, bh / ih)
			// The pre-fit rect is the image's viewport. Keep it for exact clip
			// (Cover has no .Clip flag) before expanding b.rect below.
			b.cover_clip_rect = b.rect
			b.cover_clip_valid = true
			b.clip_rect = intersect_rect(b.clip_rect, b.rect)
		}
		if scale > 0 {
			dw := iw * scale
			dh := ih * scale
			b.rect = [4]f32{
				b.rect[0] + (bw - dw) * 0.5, b.rect[1] + (bh - dh) * 0.5,
				b.rect[0] + (bw + dw) * 0.5, b.rect[1] + (bh + dh) * 0.5,
			}
		}
	}

	// §3.2 Pass 4: bg_luminance from the nearest opaque ancestor background.
	// Carried down the recursion: the build-time depth is not the place depth.
	b.bg_luminance = parent_lum
	child_lum := parent_lum
	if .Draw_Bg in b.flags && b.style.bg_color[3] >= 0.999 {
		child_lum = luminance(b.style.bg_color)
		b.bg_luminance = child_lum
	}

	ax := int(b.layout_axis)
	cax := 1 - ax
	cursor_main := ax == 0 ? x0 : y0
	cross_pos := ax == 0 ? y0 : x0
	inner_main := max(0, b.calc_size[ax] - content_span(b, ax))
	inner_cross := max(0, b.calc_size[cax] - content_span(b, cax))

	if b.wrap {
		place_wrapped_children(lc, b, ax, cax, x0, y0, inner_main, child_lum)
		// Focus path: when the focused box is on this path, union its context bits.
		if b.id == lc.cx.win.focus_id {
			bits: Key_Ctx_Bits
			for n := b; n != nil; n = n.parent {
				bits += n.key_ctx_bits
			}
			lc.cx.win.focus_ctx_bits = bits
			lc.found_focus^ = true
		}
		return
	}

	// Main-axis free space is measured on outer (margin) boxes. CSS margin:auto
	// takes that free space first; justify then distributes whatever is left.
	main_offset: f32 = 0
	extra_gap: f32 = 0
	main_auto_share: f32 = 0
	child_count := 0
	sum_main: f32 = 0
	main_auto_count := 0
	for c := b.first; c != nil; c = c.next {
		if .Floating in c.flags {
			continue
		}
		child_count += 1
		sum_main += c.calc_size[ax] + margin_span(c, ax)
		auto_lo, auto_hi := auto_edges(c, ax)
		if auto_lo {
			main_auto_count += 1
		}
		if auto_hi {
			main_auto_count += 1
		}
	}
	gap_total := child_count > 1 ? b.gap * f32(child_count - 1) : 0
	free := inner_main - sum_main - gap_total
	if free > 0 {
		if main_auto_count > 0 {
			main_auto_share = free / f32(main_auto_count)
			free -= main_auto_share * f32(main_auto_count)
		}
		if free > 0 {
			switch b.justify {
			case .Center:
				main_offset = free * 0.5
			case .End:
				main_offset = free
			case .Space_Between:
				if child_count > 1 {
					extra_gap = free / f32(child_count - 1)
				}
			case .Start:
			}
		}
	}
	cursor_main += main_offset

	// Baseline alignment (§3.2/§3.1.7): row children share the max ascent.
	baseline_shift: f32 = 0
	if ax == 0 {
		max_ascent: f32 = 0
		for c := b.first; c != nil; c = c.next {
			if .Floating in c.flags || .Align_Baseline not_in c.flags {
				continue
			}
			a := ascent_of(lc, c)
			max_ascent = max(max_ascent, a)
		}
		if max_ascent > 0 {
			baseline_shift = max_ascent
		}
	}

	// reverse walks the flow chain last-to-first; ids and the parent cursor are
	// untouched, only the order in which children claim main-axis space changes.
	c := b.first
	if b.reverse {
		c = b.last
	}
	for c != nil {
		next_c := b.reverse ? c.prev : c.next
		if .Floating in c.flags {
			c = next_c
			continue
		}
		m_lo := margin_lo(c, ax)
		m_hi := margin_hi(c, ax)
		auto_lo, auto_hi := auto_edges(c, ax)
		auto_lo_px := auto_lo ? main_auto_share : 0
		auto_hi_px := auto_hi ? main_auto_share : 0

		// Cross-axis auto margins consume that child's leftover cross space;
		// otherwise align places the outer (margin) box in the cross extent.
		cross_lo_auto, cross_hi_auto := auto_edges(c, cax)
		cross_off: f32 = 0
		if .Align_Baseline not_in c.flags {
			cross_auto_count := (cross_lo_auto ? 1 : 0) + (cross_hi_auto ? 1 : 0)
			if cross_auto_count > 0 {
				cross_free := inner_cross - (c.calc_size[cax] + margin_span(c, cax))
				if cross_free > 0 && cross_lo_auto {
					cross_off = cross_free / f32(cross_auto_count)
				}
			} else if b.align != .Start {
				cross_free := inner_cross - (c.calc_size[cax] + margin_span(c, cax))
				if cross_free > 0 {
					switch b.align {
					case .Center:
						cross_off = cross_free * 0.5
					case .End:
						cross_off = cross_free
					case .Start, .Space_Between:
					}
				}
			}
		}

		cx_pos := cross_pos + cross_off
		cy_pos := cursor_main + auto_lo_px
		if ax == 0 {
			cy_pos = cross_pos + cross_off
			cx_pos = cursor_main + auto_lo_px
		}
		// Scrollable containers offset their children (§3.1.7 / §3.2 Pass 4).
		if .Scrollable in b.flags && b.state != nil {
			cx_pos -= b.state.scroll_offset[0]
			cy_pos -= b.state.scroll_offset[1]
		}
		if ax == 0 && baseline_shift > 0 && .Align_Baseline in c.flags {
			cy_pos += baseline_shift - ascent_of(lc, c)
		}
		place_pass(lc, c, cx_pos, cy_pos, b.clip_rect, child_lum)
		cursor_main += c.calc_size[ax] + m_lo + m_hi + auto_lo_px + auto_hi_px + b.gap + extra_gap
		c = next_c
	}

	// Focus path: when the focused box is on this path, union its context bits.
	if b.id == lc.cx.win.focus_id {
		bits: Key_Ctx_Bits
		for n := b; n != nil; n = n.parent {
			bits += n.key_ctx_bits
		}
		lc.cx.win.focus_ctx_bits = bits
		lc.found_focus^ = true
	}
}

@(private)
place_wrapped_children :: proc(
	lc: Layout_Context,
	b: ^Box,
	ax, cax: int,
	x0, y0: f32,
	inner_main: f32,
	child_lum: f32,
) {
	main_start := ax == 0 ? x0 : y0
	line_cross_pos := ax == 0 ? y0 : x0

	cur := b.first
	for cur != nil {
		next_line, line_main, line_cross, line_count := wrap_next_line(b, cur, ax, inner_main)
		if line_count == 0 {
			break
		}

		main_offset: f32 = 0
		extra_gap: f32 = 0
		free := inner_main - line_main
		if free > 0 {
			switch b.justify {
			case .Center:
				main_offset = free * 0.5
			case .End:
				main_offset = free
			case .Space_Between:
				if line_count > 1 {
					extra_gap = free / f32(line_count - 1)
				}
			case .Start:
			}
		}

		line_cursor := main_start + main_offset
		stop := b.reverse ? cur.prev : next_line
		c := b.reverse ? (next_line != nil ? next_line.prev : b.last) : cur
		for c != stop && c != nil {
			next_c := b.reverse ? c.prev : c.next
			if .Floating in c.flags {
				c = next_c
				continue
			}
			cross_off: f32 = 0
			if b.align != .Start {
				cross_free := line_cross - (c.calc_size[cax] + margin_span(c, cax))
				if cross_free > 0 {
					switch b.align {
					case .Center:
						cross_off = cross_free * 0.5
					case .End:
						cross_off = cross_free
					case .Start, .Space_Between:
					}
				}
			}

			cx_pos := line_cross_pos + cross_off
			cy_pos := line_cursor
			if ax == 0 {
				cx_pos = line_cursor
				cy_pos = line_cross_pos + cross_off
			}
			if .Scrollable in b.flags && b.state != nil {
				cx_pos -= b.state.scroll_offset[0]
				cy_pos -= b.state.scroll_offset[1]
			}
			place_pass(lc, c, cx_pos, cy_pos, b.clip_rect, child_lum)
			line_cursor += c.calc_size[ax] + margin_span(c, ax) + b.gap + extra_gap
			c = next_c
		}

		line_cross_pos += line_cross + b.gap
		cur = next_line
	}
}

@(private)
ascent_of :: proc(lc: Layout_Context, b: ^Box) -> f32 {
	// The emitter centres the shaped line in its line box and puts the baseline
	// at line_off + run.ascent, so baseline rows must align that same offset:
	// raw ascent alone would misalign runs of different sizes.
	if b.shaped != nil && b.shaped.run != nil {
		run := b.shaped.run
		line_h := text_line_box(b, b.style.font_size_dip, run.line_height)
		return (line_h - run.line_height) * 0.5 + run.ascent
	}
	if lc.fs != nil {
		if b.text != "" {
			run := shape_run_box(lc.fs, b, b.text, lc.cx.dpi_scale)
			line_h := text_line_box(b, b.style.font_size_dip, run.line_height)
			return (line_h - run.line_height) * 0.5 + run.ascent
		}
		a, lh := text_metrics_box(lc.fs, b)
		line_h := text_line_box(b, b.style.font_size_dip, lh)
		return (line_h - lh) * 0.5 + a
	}
	// Fallback: approximate with the font size so baseline rows still line up.
	size := b.style.font_size_dip > 0 ? b.style.font_size_dip : 14
	line_h := text_line_box(b, size, size)
	return (line_h - size) * 0.5 + size * 0.8
}

intersect_rect :: #force_inline proc(a, b: [4]f32) -> [4]f32 {
	return [4]f32{
		max(a[0], b[0]), max(a[1], b[1]),
		min(a[2], b[2]), min(a[3], b[3]),
	}
}

luminance :: #force_inline proc(c: [4]f32) -> f32 {
	return c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722
}

rect_contains :: #force_inline proc(r: [4]f32, p: [2]f32) -> bool {
	return p[0] >= r[0] && p[0] < r[2] && p[1] >= r[1] && p[1] < r[3]
}

// layout_solve runs the full four-pass pipeline for the current frame.
layout_solve :: proc(cx: ^Context) {
	root := cx.root_box
	if root == nil {
		return
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	found_focus := false
	lc := Layout_Context{cx = cx, fs = fs, found_focus = &found_focus}

	when #config(ODUI_TRACE_LAYOUT, false) {
		fmt.printf("layout: root spec=%v children=%v win=%v\n", root.size_spec, root.first != nil, cx.win.physical_size)
	}
	// Pass 1
	t := time.tick_now()
	measure_pass(lc, root)
	frame_profile[4] = time.duration_microseconds(time.tick_diff(t, time.tick_now()))

	// Pass 2 with the window as the available box.
	win_w := f32(cx.win.physical_size[0])
	win_h := f32(cx.win.physical_size[1])
	if win_w <= 0 {
		win_w = 800
	}
	if win_h <= 0 {
		win_h = 600
	}
	// The window is the root's container: it offers the full client area, and
	// the root's own spec decides how much of it to take (§3.1).
	t = time.tick_now()
	arrange_pass(lc, root, win_w, win_h)
	frame_profile[5] = time.duration_microseconds(time.tick_diff(t, time.tick_now()))

	// Pass 3: wrap, then the Y-axis redo only if wrapping changed a height.
	// A tree with no .Wrap_Text box skips the traversal entirely.
	if cx.win.tree_has_wrap && wrap_pass(lc, root) {
		arrange_pass(lc, root, win_w, win_h)
	}

	// Floating subtrees lay out against the window, then anchor in Pass 4.
	for i in 0 ..< cx.floating_count {
		f := cx.floating_roots[i]
		// A Rect_Above_Centered subtree is measured as mygo measures an
		// anchored layer: against the window less its edge margins on both
		// sides (ui/layer.go maxW), with any height.
		avail_w := win_w
		if f.float_anchor == .Rect_Above_Centered {
			avail_w = max(win_w - 2 * floating_edge_margin_px(cx), 0)
		}
		measure_pass(lc, f)
		arrange_pass(lc, f, avail_w, win_h)
		if wrap_pass(lc, f) {
			arrange_pass(lc, f, avail_w, win_h)
		}
	}

	// Pass 4. Modal ids are per frame: place_floating republishes the root id,
	// hit_tree_build the root seq.
	cx.win.modal_root_id = 0
	cx.win.modal_root_seq = 0
	win_clip := [4]f32{0, 0, win_w, win_h}
	t = time.tick_now()
	place_pass(lc, root, 0, 0, win_clip, 0)
	frame_profile[7] = time.duration_microseconds(time.tick_diff(t, time.tick_now()))
	// §4.3 ClearType opaque gate: the root box painting a fully opaque bg and
	// covering the whole window puts every glyph on a known background (the
	// reference painter's root rule: `bg.A == 255` over the full frame).
	cx.win.root_opaque_bg = root.first != nil &&
		.Draw_Bg in root.flags && root.style.bg_color[3] >= 0.999 &&
		root.rect[0] <= 0.5 && root.rect[1] <= 0.5 &&
		root.rect[2] >= win_w - 0.5 && root.rect[3] >= win_h - 0.5
	place_floating(lc, win_w, win_h)

	// §3.2/§3.5: the focused box vanished this frame -> clear its context bits
	// so stale scoped shortcuts stop firing.
	if !found_focus {
		cx.win.focus_ctx_bits = {}
	}

	// §2.5 (rev): edges stay fractional to the raster. Primitives, hit-testing,
	// box_screen_clip and caret mapping all read the fractional rects, and the
	// GPU backends blend a fractional edge with the shader's SDF AA exactly as
	// the reference does (its toolbar sits at 38.6 DIP, card borders at 103.2).
	// There is no edge quantization pass: quantizing here would snap every
	// near-.5 edge a pixel away from where the reference blends it and cost
	// ~0.95 MAE points across the parity board (measured 34.00 -> 33.05 with
	// fractions kept).

	// §4.4 layout (FLIP): freeze each flagged box's previous rect once per clock
	// generation, then compose the eased FLIP matrix with the world pass. An
	// idle/finished clock settles here: clearing the start makes the next frame
	// byte-identical to the pre-animation build.
	flip_t, flip_active := layout_anim_progress(cx.win)
	if !flip_active {
		cx.win.layout_anim_start_ns = 0
		cx.win.layout_anim_duration_s = 0
	} else {
		layout_flip_capture(cx, root)
		for i in 0 ..< cx.floating_count {
			layout_flip_capture(cx, cx.floating_roots[i])
		}
		// Keep the host pumping while the clock runs.
		request_frame_in(cx, ANIM_FRAME_S)
	}

	// §4.4 (transforms): every box's world matrix after rects are final. Plain
	// trees just write identity into world; a transformed box composes
	// parent * scope_delta * local, so nested transforms multiply correctly.
	compute_box_worlds(cx, flip_t, flip_active)
}

// layout_flip_capture freezes the rect a .Layout_Animate box had when the
// current clock generation began. prev_rect still holds last frame's rect at
// this point (frame.odin publishes the new rect after layout), so capturing it
// once per generation keeps the FLIP source stable while the animation runs.
@(private)
layout_flip_capture :: proc(cx: ^Context, b: ^Box) {
	if b == nil {
		return
	}
	if .Layout_Animate in b.flags {
		if st := b.state; st != nil && st.flip_gen != cx.win.layout_anim_gen {
			st.flip_rect = st.prev_rect
			st.flip_gen = cx.win.layout_anim_gen
		}
	}
	for c := b.first; c != nil; c = c.next {
		layout_flip_capture(cx, c)
	}
}

// layout_flip_matrix is the box's eased FLIP delta: at t = 0 the current rect
// maps exactly onto the previous rect; at t = 1 it is the identity. Scale and
// translation both pivot on the *current* rect centre, so the box grows/shrinks
// and slides into place without a jump. Returns identity for boxes that never
// opted in, have no snapshot, or have degenerate geometry (a brand-new box
// snaps in rather than animating from (0,0,0,0)).
@(private)
layout_flip_matrix :: proc(cx: ^Context, b: ^Box, t: f32) -> Mat4 {
	if .Layout_Animate not_in b.flags {
		return MAT4_IDENTITY
	}
	st := b.state
	if st == nil || st.flip_gen != cx.win.layout_anim_gen {
		return MAT4_IDENTITY
	}
	prev := st.flip_rect
	cur := b.rect
	pw := prev[2] - prev[0]
	ph := prev[3] - prev[1]
	cw := cur[2] - cur[0]
	ch := cur[3] - cur[1]
	if pw <= 0 || ph <= 0 || cw <= 0 || ch <= 0 {
		return MAT4_IDENTITY
	}
	rem := 1 - clamp(t, 0, 1)
	if rem <= 0 {
		return MAT4_IDENTITY
	}
	pcx := (prev[0] + prev[2]) * 0.5
	pcy := (prev[1] + prev[3]) * 0.5
	ccx := (cur[0] + cur[2]) * 0.5
	ccy := (cur[1] + cur[3]) * 0.5
	sx := 1 + (pw / cw - 1) * rem
	sy := 1 + (ph / ch - 1) * rem
	dx := (pcx - ccx) * rem
	dy := (pcy - ccy) * rem
	// T(centre + d) * S(s) * T(-centre).
	return mat4_compose(
		mat4_translate(ccx + dx, ccy + dy),
		mat4_compose(mat4_scale(sx, sy), mat4_translate(-ccx, -ccy)),
	)
}

// box_local_matrix is the box's own transform about its pivot:
// T(pivot) * transform * T(-pivot), with pivot = rect top-left + origin.
// Identity for every box that never opted in (the zero-default path).
@(private)
box_local_matrix :: proc(b: ^Box) -> Mat4 {
	if .Transform_3D not_in b.flags && mat4_is_zero(b.transform) {
		return MAT4_IDENTITY
	}
	if mat4_is_zero(b.transform) {
		return MAT4_IDENTITY
	}
	pivot := [2]f32{b.rect[0] + b.transform_origin[0], b.rect[1] + b.transform_origin[1]}
	return mat4_about(pivot, b.transform)
}

@(private)
compute_world_rec :: proc(cx: ^Context, b: ^Box, parent_world: Mat4, flip_t: f32, flip_active: bool) {
	if b == nil {
		return
	}
	w := parent_world
	if !mat4_is_zero(b.scope_delta) {
		w = mat4_compose(w, b.scope_delta)
	}
	// §4.4 layout (FLIP): applied between the inherited world and the box's own
	// local matrix, so descendants inherit it and never animate separately.
	if flip_active {
		flip := layout_flip_matrix(cx, b, flip_t)
		if !mat4_is_identity(flip) {
			w = mat4_compose(w, flip)
		}
	}
	local := box_local_matrix(b)
	if !mat4_is_identity(local) {
		w = mat4_compose(w, local)
	}
	b.world = w
	b.world_transformed = !mat4_is_identity(w)
	if b.world_transformed {
		cx.win.scene_has_transforms = true
	}
	for c := b.first; c != nil; c = c.next {
		compute_world_rec(cx, c, w, flip_t, flip_active)
	}
}

// compute_box_worlds fills Box.world for the flow tree and every floating
// subtree. A floating root starts from identity: overlays/popups own their
// frame and must not be swept by an ancestor's 3D transform.
@(private)
compute_box_worlds :: proc(cx: ^Context, flip_t: f32, flip_active: bool) {
	cx.win.scene_has_transforms = false
	compute_world_rec(cx, cx.root_box, MAT4_IDENTITY, flip_t, flip_active)
	for i in 0 ..< cx.floating_count {
		compute_world_rec(cx, cx.floating_roots[i], MAT4_IDENTITY, flip_t, flip_active)
	}
}


// ---------------------------------------------------------------- exact clip
//
// §3.2/§4.4: a rotated or perspective .Clip chain cannot be represented by an
// axis-aligned screen rect. The CPU intersects the chain's convex screen quads
// with Sutherland-Hodgman and hands the fragment stage a fixed half-plane set
// (Clip_Poly). Everything here is stack-bounded and allocation-free, so
// record_scene never touches the heap for clipping.

// MAX_CLIP_LAYERS bounds the ancestor walk. Deeper chains keep the legacy
// conservative AABB instead of growing per-box work without a bound.
MAX_CLIP_LAYERS :: 16

// CLIP_CHAIN_CAP is the scratch vertex budget: every quad adds at most four
// vertices, so the full chain can never exceed 4 + 4 * MAX_CLIP_LAYERS.
CLIP_CHAIN_CAP :: 4 + MAX_CLIP_LAYERS * 4

// clip_poly_reject is a region no pixel satisfies (0x + 0y - 1 < 0).
clip_poly_reject :: proc() -> Clip_Poly {
	out: Clip_Poly
	out.count = 1
	out.planes[0] = {0, 0, -1, 0}
	return out
}

// clip_poly_from_aabb expresses an axis-aligned rect as four half-planes.
// Used for the conservative overflow fallback and for empty intersections.
clip_poly_from_aabb :: proc(r: [4]f32) -> Clip_Poly {
	if !(r[2] > r[0] && r[3] > r[1]) {
		return clip_poly_reject()
	}
	out: Clip_Poly
	out.count = 4
	out.planes[0] = {1, 0, -r[0], 0}
	out.planes[1] = {-1, 0, r[2], 0}
	out.planes[2] = {0, 1, -r[1], 0}
	out.planes[3] = {0, -1, r[3], 0}
	return out
}

// clip_poly_contains answers the fragment-stage test on the CPU (tests and
// debugging). A count of 0 is the legacy path and deliberately returns false.
clip_poly_contains :: proc(poly: Clip_Poly, p: [2]f32) -> bool {
	if poly.count == 0 || poly.count > MAX_CLIP_PLANES {
		return false
	}
	for i in 0 ..< int(poly.count) {
		pl := poly.planes[i]
		if pl[0] * p[0] + pl[1] * p[1] + pl[2] < 0 {
			return false
		}
	}
	return true
}

// clip_poly_aabb reconstructs the polygon's screen bounds from its planes by
// intersecting every plane pair. Only the valid vertices count, so this also
// reports the conservative fallback rect. Returns false for the legacy region
// (count 0) and for a region with no area.
clip_poly_aabb :: proc(poly: Clip_Poly) -> (r: [4]f32, ok: bool) {
	if poly.count < 3 || poly.count > MAX_CLIP_PLANES {
		return {}, false
	}
	x0, y0 := f32(1e30), f32(1e30)
	x1, y1 := f32(-1e30), f32(-1e30)
	for i in 0 ..< int(poly.count) {
		for j in i + 1 ..< int(poly.count) {
			p, hit := clip_plane_intersect(poly.planes[i], poly.planes[j])
			if hit && clip_poly_contains(poly, p) {
				x0 = min(x0, p[0]); y0 = min(y0, p[1])
				x1 = max(x1, p[0]); y1 = max(y1, p[1])
			}
		}
	}
	if !(x1 > x0 && y1 > y0) {
		return {}, false
	}
	return {x0, y0, x1, y1}, true
}

@(private)
clip_plane_intersect :: proc(a, b: [4]f32) -> (p: [2]f32, ok: bool) {
	det := a[0] * b[1] - a[1] * b[0]
	if abs(det) < 1e-9 {
		return {}, false
	}
	// [a.x a.y; b.x b.y] * p = [-a.z; -b.z]
	p = {
		(-a[2] * b[1] + a[1] * b[2]) / det,
		(-a[0] * b[2] + a[2] * b[0]) / det,
	}
	return p, true
}

@(private)
clip_finite :: #force_inline proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v) && abs(v) < 1e7
}

// clip_rect_world_quad maps a layout rect's four corners through a world
// matrix into one screen-space convex quad. Perspective is allowed; a corner
// at or behind the eye would wrap the quad, so the chain then keeps the
// conservative legacy AABB instead.
clip_rect_world_quad :: proc(rect: [4]f32, world: Mat4) -> (q: [4][2]f32, ok: bool) {
	corners := [4][2]f32{
		{rect[0], rect[1]}, {rect[2], rect[1]},
		{rect[2], rect[3]}, {rect[0], rect[3]},
	}
	for c, i in corners {
		v := mat4_transform_vec4(world, {c[0], c[1], 0, 1})
		// Matches the vertex stage: (ndc*w, w) and hardware division require
		// w > 0, so a non-positive corner is not a usable screen point.
		if v[3] <= 1e-6 {
			return {}, false
		}
		p := [2]f32{v[0] / v[3], v[1] / v[3]}
		if !clip_finite(p[0]) || !clip_finite(p[1]) {
			return {}, false
		}
		q[i] = p
	}
	return q, true
}

@(private)
clip_points_area :: proc(pts: [][2]f32) -> f32 {
	s: f32
	for i in 0 ..< len(pts) {
		a := pts[i]
		b := pts[(i + 1) % len(pts)]
		s += a[0] * b[1] - b[0] * a[1]
	}
	return s * 0.5
}

@(private)
clip_quad_area :: proc(q: [4][2]f32) -> f32 {
	s: f32
	for i in 0 ..< 4 {
		a := q[i]
		b := q[(i + 1) % 4]
		s += a[0] * b[1] - b[0] * a[1]
	}
	return s * 0.5
}

@(private)
clip_points_aabb :: proc(pts: [][2]f32, n: int) -> [4]f32 {
	if n <= 0 {
		return {}
	}
	x0, y0 := pts[0][0], pts[0][1]
	x1, y1 := x0, y0
	for i in 1 ..< n {
		x0 = min(x0, pts[i][0]); y0 = min(y0, pts[i][1])
		x1 = max(x1, pts[i][0]); y1 = max(y1, pts[i][1])
	}
	return {x0, y0, x1, y1}
}

// clip_poly_from_points converts a convex polygon (any consistent winding)
// to half-planes. More than MAX_CLIP_PLANES edges fall back to the polygon's
// screen AABB, which contains the exact region (conservative, never over-cuts).
// A degenerate polygon rejects every pixel.
clip_poly_from_points :: proc(points: [][2]f32) -> Clip_Poly {
	if len(points) < 3 {
		return clip_poly_reject()
	}
	bounds := clip_points_aabb(points, len(points))
	if !(bounds[2] > bounds[0] && bounds[3] > bounds[1]) {
		return clip_poly_reject()
	}
	area := clip_points_area(points)
	if abs(area) <= 1e-6 {
		return clip_poly_reject()
	}
	ccw := area > 0
	out: Clip_Poly
	for i in 0 ..< len(points) {
		p := points[i]
		q := points[(i + 1) % len(points)]
		dx := q[0] - p[0]
		dy := q[1] - p[1]
		if dx * dx + dy * dy <= 1e-12 {
			continue
		}
		if out.count >= MAX_CLIP_PLANES {
			return clip_poly_from_aabb(bounds)
		}
		nx, ny: f32
		if ccw {
			// Inside is to the left: cross(d, p - a) >= 0, i.e. n = (-dy, dx).
			nx = -dy; ny = dx
		} else {
			nx = dy; ny = -dx
		}
		out.planes[out.count] = {nx, ny, -(nx * p[0] + ny * p[1]), 0}
		out.count += 1
	}
	if out.count < 3 {
		return clip_poly_reject()
	}
	return out
}

// clip_poly_chain intersects `bounds` (the window rect, in screen px) with the
// given screen-space quads, in order. Each quad is a convex .Clip shape
// transformed by its own box's world. Over-wide results become their AABB.
clip_poly_chain :: proc(bounds: [4]f32, quads: [][4][2]f32) -> Clip_Poly {
	if !(bounds[2] > bounds[0] && bounds[3] > bounds[1]) {
		return clip_poly_reject()
	}
	if len(quads) > MAX_CLIP_LAYERS {
		return clip_poly_from_aabb(bounds)
	}
	a, b: [CLIP_CHAIN_CAP][2]f32
	a[0] = {bounds[0], bounds[1]}
	a[1] = {bounds[2], bounds[1]}
	a[2] = {bounds[2], bounds[3]}
	a[3] = {bounds[0], bounds[3]}
	n := 4
	src := &a
	dst := &b
	for quad in quads {
		area := clip_quad_area(quad)
		if abs(area) <= 1e-6 {
			// Zero-area clip: nothing survives it.
			return clip_poly_reject()
		}
		ccw := area > 0
		for j in 0 ..< 4 {
			e0 := quad[j]
			e1 := quad[(j + 1) % 4]
			dx := e1[0] - e0[0]
			dy := e1[1] - e0[1]
			if dx * dx + dy * dy <= 1e-12 {
				continue
			}
			m := 0
			for i in 0 ..< n {
				p := src[i]
				q := src[(i + 1) % n]
				// Signed line function: cross(edge_dir, point - e0).
				fp := dx * (p[1] - e0[1]) - dy * (p[0] - e0[0])
				fq := dx * (q[1] - e0[1]) - dy * (q[0] - e0[0])
				pin := ccw ? fp >= 0 : fp <= 0
				qin := ccw ? fq >= 0 : fq <= 0
				if pin != qin {
					den := fp - fq
					if abs(den) > 1e-12 {
						if m >= CLIP_CHAIN_CAP {
							return clip_poly_from_aabb(clip_points_aabb(src[:], n))
						}
						t := fp / den
						dst[m] = {p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t}
						m += 1
					}
				}
				if qin {
					if m >= CLIP_CHAIN_CAP {
						return clip_poly_from_aabb(clip_points_aabb(src[:], n))
					}
					dst[m] = q
					m += 1
				}
			}
			n = m
			if n == 0 {
				return clip_poly_reject()
			}
			src, dst = dst, src
		}
	}
	return clip_poly_from_points(src[:n])
}

// next_in_tree is the O(1) preorder successor over the normal flow. Floating
// boxes are not in the flow chain at all (§3.1.6), so this never visits them;
// §3.4 records them separately after the flow.
next_in_tree :: proc(b: ^Box) -> ^Box {
	if b == nil {
		return nil
	}
	if b.first != nil {
		return b.first
	}
	for n := b; n != nil; n = n.parent {
		if n.next != nil {
			return n.next
		}
	}
	return nil
}

// FLOATING_EDGE_MARGIN keeps a Rect_Above_Centered floating box this many
// DIP inside the window edges, as mygo keeps its anchored layers off theirs
// (ui/layer.go layerMargin). The other Rect_* anchors clamp flush to 0.
FLOATING_EDGE_MARGIN :: f32(4)

@(private)
floating_edge_margin_px :: proc(cx: ^Context) -> f32 {
	return odui_base.dip_to_px_frac(FLOATING_EDGE_MARGIN, cx.dpi_scale)
}

@(private)
place_floating :: proc(lc: Layout_Context, win_w, win_h: f32) {
	cx := lc.cx
	// §3.4: stable sort by (z_layer, push order).
	for i in 1 ..< cx.floating_count {
		f := cx.floating_roots[i]
		j := i - 1
		for j >= 0 {
			prev := cx.floating_roots[j]
			if prev.z_layer > f.z_layer {
				cx.floating_roots[j + 1] = prev
				j -= 1
			} else {
				break
			}
		}
		cx.floating_roots[j + 1] = f
	}
	for i in 0 ..< cx.floating_count {
		f := cx.floating_roots[i]
		if .Modal_Dialog in f.key_ctx_bits {
			cx.win.modal_root_id = f.id
		}
		parent := f.parent
		w := f.calc_size[0] + margin_span(f, 0)
		h := f.calc_size[1] + margin_span(f, 1)
		base: [4]f32 = {0, 0, win_w, win_h}
		switch f.float_anchor {
		case .Parent_Top_Left, .Parent_Top_Right, .Parent_Bottom_Left, .Parent_Bottom_Right:
			if parent != nil {
				// Inside the parent's border, as CSS places absolute children in
				// the padding box: layout reserves the border band, so an offset
				// of (0,0) starts where the border ends.
				bw := border_px(parent)
				base = {parent.rect[0] + bw, parent.rect[1] + bw, parent.rect[2] - bw, parent.rect[3] - bw}
			}
		case .Window_Absolute, .Window_Centered, .Window_Bottom_Centered:
			// window rect
		case .Rect_Below, .Rect_Above, .Rect_Right, .Rect_Left, .Rect_Above_Centered:
			if f.anchor_set {
				base = f.anchor_rect
			} else if parent != nil {
				base = parent.rect
			}
		}
		x0, y0: f32
		switch f.float_anchor {
		case .Parent_Top_Left, .Window_Absolute:
			x0 = base[0] + f.float_offset[0]
			y0 = base[1] + f.float_offset[1]
		case .Parent_Top_Right:
			x0 = base[2] - w - f.float_offset[0]
			y0 = base[1] + f.float_offset[1]
		case .Parent_Bottom_Left:
			x0 = base[0] + f.float_offset[0]
			y0 = base[3] - h - f.float_offset[1]
		case .Parent_Bottom_Right:
			x0 = base[2] - w - f.float_offset[0]
			y0 = base[3] - h - f.float_offset[1]
		case .Rect_Below:
			x0 = base[0] + f.float_offset[0]
			y0 = base[3] + f.float_offset[1]
			// Flip above when the bottom would overflow and there is room.
			if y0 + h > win_h && base[1] - h >= 0 {
				y0 = base[1] - h - f.float_offset[1]
			}
			x0 = clamp(x0, 0, max(0, win_w - w))
			y0 = clamp(y0, 0, max(0, win_h - h))
		case .Rect_Above:
			x0 = base[0] + f.float_offset[0]
			y0 = base[1] - h - f.float_offset[1]
			if y0 < 0 && base[3] + h <= win_h {
				y0 = base[3] + f.float_offset[1]
			}
			x0 = clamp(x0, 0, max(0, win_w - w))
			y0 = clamp(y0, 0, max(0, win_h - h))
		case .Rect_Above_Centered:
			// Centered on the anchor; above first, below where it does not fit
			// above and that side has more room (mygo SideTop: both rooms are
			// measured to the edge margins). x and y clamp
			// FLOATING_EDGE_MARGIN inside the window edges. Where neither
			// side fits the measured height, the box takes the roomier
			// side's room as its height, flush to that side, and its excess
			// content clips to the box (mygo layer.go SideTop/SideBottom:
			// h = min(h, room)) instead of sliding over the anchor.
			m := floating_edge_margin_px(cx)
			gap := f.float_offset[1]
			x0 = (base[0] + base[2] - w) * 0.5 + f.float_offset[0]
			y0 = base[1] - h - gap
			above := base[1] - gap - m
			below := win_h - m - (base[3] + gap)
			flipped := h > above && below > above
			room := flipped ? below : above
			if clamped_h := min(h, max(room, 0)); clamped_h < h {
				f.calc_size[1] = max(0, clamped_h - margin_span(f, 1))
				h = clamped_h
				// place_pass clips the box (and its text glyphs, via
				// box_screen_clip) to the clamped rect.
				f.flags += {.Clip}
			}
			if flipped {
				y0 = base[3] + gap
			}
			x0 = clamp(x0, m, max(m, win_w - w - m))
			y0 = clamp(y0, m, max(m, win_h - h - m))
		case .Rect_Right:
			x0 = base[2] + f.float_offset[0]
			y0 = base[1] + f.float_offset[1]
			if x0 + w > win_w && base[0] - w >= 0 {
				x0 = base[0] - w - f.float_offset[0]
			}
			x0 = clamp(x0, 0, max(0, win_w - w))
			y0 = clamp(y0, 0, max(0, win_h - h))
		case .Rect_Left:
			x0 = base[0] - w - f.float_offset[0]
			y0 = base[1] + f.float_offset[1]
			if x0 < 0 && base[2] + w <= win_w {
				x0 = base[2] + f.float_offset[0]
			}
			x0 = clamp(x0, 0, max(0, win_w - w))
			y0 = clamp(y0, 0, max(0, win_h - h))
		case .Window_Centered:
			x0 = (win_w - w) * 0.5
			y0 = (win_h - h) * 0.5
		case .Window_Bottom_Centered:
			x0 = (win_w - w) * 0.5
			y0 = win_h - h - f.float_offset[1]
		}
		clip0 := [4]f32{0, 0, win_w, win_h}
		if parent != nil && (is_canvas_content(f) || f.shape != .None) {
			// §12 (M9): vector shapes are content, so they inherit the parent's
			// clip, scroll viewports included; canvas prims (draw_*, glass
			// panes) do too. Popups keep escaping scroll containers.
			clip0 = intersect_rect(clip0, parent.clip_rect)
		}
		place_pass(lc, f, x0, y0, clip0, 0)
	}
}
