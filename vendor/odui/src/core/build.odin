package odui_core

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

import odui_base "odui:base"
import odui_shape "odui:text/shape"

// §3.1 semantic layout model + §3.2 four-pass solver + §3.4 draw order.
// Everything here runs inside a frame; allocations come from the window's
// frame arena and die with it.

Box_Options :: struct {
	label:        string,
	salt:         uintptr,
	flags:        Box_Flags,
	size_spec:    [2]Size_Spec,
	padding:      [4]f32, // DIP: left, top, right, bottom
	margin:       [4]f32, // DIP: left, top, right, bottom
	auto_margin:  Auto_Margin,
	reverse:      bool,
	wrap:         bool,
	translate:    [2]f32, // DIP
	// §4.4 layout (FLIP): mark this box to ease from its previous frame rect
	// while a window-wide layout clock runs (animate_layout).
	animate_layout: bool,
	gap:          f32,    // DIP
	layout_axis:  Axis2,
	scrollbar:    bool,   // .Scrollable only: overlay scrollbar (§4)
	scrollbar_insets: [4]f32, // .Scrollable only: {L, T, R, B} DIP insets for scrollbar track
	scroll_instant: bool, // .Scrollable: jump instead of easing
	icon:         Icon,   // §7 (M8): built-in symbol, centred in the inner rect
	// §12 (M9): coordinates in DIP (quantized once in push_box), angles in radians.
	shape:        Shape_Kind,
	shape_a:      [2]f32,
	shape_b:      [2]f32,
	shape_c:      [2]f32,
	shape_r:      f32,
	shape_t:      [2]f32,
	shape_pts:    [][2]f32,
	shape_pts2:   [][2]f32, // Band: the lower edge
	uv_rect:      [4]f32,
	image_fit:    Image_Fit,
	text_overflow: Text_Overflow,
	max_lines:     int,
	justify:      Align, // §3.1.8 (M8)
	align:        Align,
	text_align:   Align,
	text_valign:  Align,
	style:        Box_Style,
	// Backdrop_Blur on this (non-floating) box: emit in tree order under the
	// box's children, unlike draw_backdrop_blur's floating prim. Radius DIP.
	backdrop_blur:         bool,
	backdrop_radius:       f32,
	backdrop_progressive:  f32,
	backdrop_tone:         [4]f32,
	backdrop_glass_bezel:  f32,    // DIP; >0 enables squircle lens refraction
	backdrop_glass_rim:    f32,    // rim light strength
	backdrop_mask_y:       [2]f32, // {start, end} in [0, 1]
	backdrop_hard_edge:    bool,
	backdrop_group_pane_w: f32,    // DIP
	backdrop_group_gap:    f32,    // DIP
	backdrop_group_merge:  f32,    // DIP (0 = 24)
	backdrop_group_count:  u8,
	text:         string,
	text_edit:    bool,   // an editable text field: hover requests the I-beam cursor
	cursor:       Cursor_Shape, // hover-only override; Default uses widget semantics
	text_spans:   []Text_Span,
	key_ctx:      Key_Ctx_Bits,
	action_sink:  Action_Sink,
	ext_srv:      rawptr,
	ext_params:   [2]f32,
	ext_size:     [2]f32, // external texture pixel size (image fit math)
	z_layer:      u16,
	float_anchor: Float_Anchor,
	float_offset: [2]f32, // DIP
	anchor_rect:  [4]f32, // §3.4 (M8): Rect_* base, physical px
	anchor_set:   bool,
	// §14 (M11): drag source / drop target (zero = neither).
	draggable:    bool,
	drag_type:    u64,    // payload type tag the source hands out
	drag_data:    rawptr, // caller-owned payload pointer
	drag_label:   string, // ghost chip text
	drop_target:  bool,
	drop_mask:    u64,    // accepted payload types (bit mask)
	// §4.4 (transforms): local affine/3D transform, DIP translation, plus the
	// pivot (DIP offset from the box's top-left) rotation/scale turn around.
	// Zero matrix = no transform (the pre-transform behaviour).
	transform:        Mat4,
	transform_origin: [2]f32,
}

// fixed/children/grow/text shortcuts keep widget code terse.
size_fixed :: #force_inline proc(dip: f32) -> Size_Spec {
	return Size_Spec{kind = .Fixed, value = dip, min_dip = dip, max_dip = dip, strictness = 1}
}

size_text :: #force_inline proc() -> Size_Spec {
	return Size_Spec{kind = .Text_Content, strictness = 0.5}
}

size_children :: #force_inline proc() -> Size_Spec {
	return Size_Spec{kind = .Children_Sum, strictness = 0.5}
}

size_grow :: #force_inline proc(weight: f32 = 1, min_dip: f32 = 0, max_dip: f32 = 0) -> Size_Spec {
	return Size_Spec{kind = .Grow, value = weight, min_dip = min_dip, max_dip = max_dip, strictness = 0.5}
}

// Constant forms for named default parameters (Odin requires constants there).
SIZE_GROW :: Size_Spec{kind = .Grow, value = 1, strictness = 0.5}
SIZE_CHILDREN :: Size_Spec{kind = .Children_Sum, strictness = 0.5}

// push_box allocates a Box in the frame arena, links it into the tree, applies
// the §2.5 (rev) DIP conversion — fixed sizes keep their fraction, the rest
// quantizes at push — and performs the §2.2 contract B seed write. `loc` must
// be forwarded by every intermediate helper (contract A).


// push_box takes the ~264-byte option block by pointer (#by_ptr), so callers
// passing a compound literal never copy it and `leaf` forwards it for free.
push_box :: proc(cx: ^Context, #by_ptr opts: Box_Options, loc := #caller_location) -> ^Box {
	win := cx.win
	if cx.arena == nil {
		return nil
	}
	raw, err := virtual.arena_alloc(cx.arena, size_of(Box), align_of(Box))
	if err != nil || raw == nil {
		// §2.1.5: 32MB exhaustion aborts the subtree instead of dereferencing nil.
		win.arena_overflowed = true
		return nil
	}
	b := (^Box)(raw_data(raw))
	b.loc = loc
	// No zeroing here: §2.1's arena invariant guarantees the frame arena's free
	// space is already zero (temp_end zeroes the used range), so a fresh
	// allocation is born zeroed. Zeroing again would cost a full 368 B per box.
	b.id = gen_box_id(cx, opts.label, opts.salt, loc)
	b.flags = opts.flags
	if opts.animate_layout {
		b.flags += {.Layout_Animate}
	}
	if cx.disabled_depth > 0 {
		b.flags += {.Disabled}
	}
	cx.last_box_id = b.id
	// §2.5 (rev): fixed sizes, min and max keep their DIP fraction through the
	// passes and to the raster — the reference lays out at 38.6 DIP and blends
	// that edge with AA. dip_to_px here would round 38.6 to 39 at push and
	// flip every edge near a .5 boundary a pixel away from where the reference
	// blends it; integer DIPs still produce integer px. Grow's `value` is a
	// weight and is left untouched; spacing, fonts and radii below stay
	// push-quantized (§2.5).
	for axis in 0 ..< 2 {
		spec := opts.size_spec[axis]
		if spec.kind == .Fixed {
			spec.value = odui_base.dip_to_px_frac(spec.value, cx.dpi_scale)
		}
		spec.min_dip = odui_base.dip_to_px_frac(spec.min_dip, cx.dpi_scale)
		if spec.max_dip > 0 {
			spec.max_dip = odui_base.dip_to_px_frac(spec.max_dip, cx.dpi_scale)
		}
		b.size_spec[axis] = spec
	}
	if opts.padding != ([4]f32{}) {
		b.padding = [4]f32{
			odui_base.dip_to_px(opts.padding[0], cx.dpi_scale),
			odui_base.dip_to_px(opts.padding[1], cx.dpi_scale),
			odui_base.dip_to_px(opts.padding[2], cx.dpi_scale),
			odui_base.dip_to_px(opts.padding[3], cx.dpi_scale),
		}
	}
	if opts.gap != 0 {
		b.gap = odui_base.dip_to_px(opts.gap, cx.dpi_scale)
	}
	if opts.margin != ([4]f32{}) {
		for i in 0 ..< 4 {
			b.margin[i] = odui_base.dip_to_px(opts.margin[i], cx.dpi_scale)
		}
	}
	if opts.translate != ([2]f32{}) {
		b.translate = {
			odui_base.dip_to_px(opts.translate[0], cx.dpi_scale),
			odui_base.dip_to_px(opts.translate[1], cx.dpi_scale),
		}
	}
	b.auto_margin = opts.auto_margin
	b.reverse = opts.reverse
	b.wrap = opts.wrap
	b.layout_axis = opts.layout_axis
	b.scrollbar = opts.scrollbar
	if opts.scrollbar_insets != {} {
		b.scrollbar_insets = {
			odui_base.dip_to_px(opts.scrollbar_insets[0], cx.dpi_scale),
			odui_base.dip_to_px(opts.scrollbar_insets[1], cx.dpi_scale),
			odui_base.dip_to_px(opts.scrollbar_insets[2], cx.dpi_scale),
			odui_base.dip_to_px(opts.scrollbar_insets[3], cx.dpi_scale),
		}
	}
	b.scroll_instant = opts.scroll_instant
	b.icon = opts.icon
	b.shape = opts.shape
	b.shape_a = {odui_base.dip_to_px(opts.shape_a[0], cx.dpi_scale), odui_base.dip_to_px(opts.shape_a[1], cx.dpi_scale)}
	b.shape_b = {odui_base.dip_to_px(opts.shape_b[0], cx.dpi_scale), odui_base.dip_to_px(opts.shape_b[1], cx.dpi_scale)}
	// §2.5 quantizes *edges*; a radius and a half width are lengths, so they keep
	// their sub-pixel value (a 1 px line at 100% DPI needs a 0.5 px half width).
	b.shape_c = {opts.shape_c[0], odui_base.dip_to_px(opts.shape_c[1], cx.dpi_scale)}
	b.shape_r = opts.shape_r
	b.shape_t = opts.shape_t
	b.shape_pts = opts.shape_pts
	b.shape_pts2 = opts.shape_pts2
	b.uv_rect = opts.uv_rect
	b.image_fit = opts.image_fit
	b.text_overflow = opts.text_overflow
	b.max_lines = opts.max_lines
	b.justify = opts.justify
	b.align = opts.align
	b.text_align = opts.text_align
	b.text_valign = opts.text_valign
	b.style = opts.style
	b.style.border_width = odui_base.dip_to_px(opts.style.border_width, cx.dpi_scale)
	b.style.shadow_sigma = odui_base.dip_to_px(opts.style.shadow_sigma, cx.dpi_scale)
	b.style.shadow_offset_dip = {
		odui_base.dip_to_px(opts.style.shadow_offset_dip[0], cx.dpi_scale),
		odui_base.dip_to_px(opts.style.shadow_offset_dip[1], cx.dpi_scale),
	}
	b.style.shadow_spread_dip = odui_base.dip_to_px(opts.style.shadow_spread_dip, cx.dpi_scale)
	// §2.5: font size is quantized once, here; passes and shaping use physical px.
	if opts.style.font_size_dip > 0 {
		b.style.font_size_dip = odui_base.dip_to_px(opts.style.font_size_dip, cx.dpi_scale)
	}
	if opts.style.letter_spacing_dip != 0 {
		b.style.letter_spacing_dip = odui_base.dip_to_px(opts.style.letter_spacing_dip, cx.dpi_scale)
	}
	for i in 0 ..< 4 {
		b.style.corner_radii[i] = odui_base.dip_to_px(opts.style.corner_radii[i], cx.dpi_scale)
	}
	scale := max(cx.dpi_scale, 0.01)
	b.backdrop_blur = opts.backdrop_blur
	b.backdrop_radius = opts.backdrop_radius * scale
	b.backdrop_progressive = clamp(opts.backdrop_progressive, 0, 1)
	b.backdrop_tone = opts.backdrop_tone
	b.backdrop_glass_bezel = max(opts.backdrop_glass_bezel, 0) * scale
	b.backdrop_glass_rim = max(opts.backdrop_glass_rim, 0)
	b.backdrop_mask_y = opts.backdrop_mask_y
	b.backdrop_hard_edge = opts.backdrop_hard_edge
	b.backdrop_group_pane_w = max(opts.backdrop_group_pane_w, 0) * scale
	b.backdrop_group_gap = max(opts.backdrop_group_gap, 0) * scale
	merge_dip := opts.backdrop_group_merge > 0 ? opts.backdrop_group_merge : f32(24)
	b.backdrop_group_merge = merge_dip * scale
	b.backdrop_group_count = opts.backdrop_group_count
	b.text = opts.text
	b.text_edit = opts.text_edit
	b.cursor = opts.cursor
	b.text_spans = opts.text_spans
	b.key_ctx_bits = opts.key_ctx
	b.action_sink = opts.action_sink
	b.ext_srv = opts.ext_srv
	b.ext_size = opts.ext_size
	b.ext_params = opts.ext_params
	// §14 (M11): drag source/target fields, and hand the payload to the
	// in-flight drag when this box is its candidate.
	b.draggable = opts.draggable
	b.drag_type = opts.drag_type
	b.drag_data = opts.drag_data
	b.drag_label = opts.drag_label
	b.drop_target = opts.drop_target
	b.drop_mask = opts.drop_mask
	drag_attach(cx, b)
	b.z_layer = opts.z_layer
	b.float_anchor = opts.float_anchor
	b.anchor_rect = opts.anchor_rect
	b.anchor_set = opts.anchor_set
	b.float_offset = [2]f32{
		odui_base.dip_to_px(opts.float_offset[0], cx.dpi_scale),
		odui_base.dip_to_px(opts.float_offset[1], cx.dpi_scale),
	}
	// §4.4 (transforms): keep the zero default untouched. A non-zero local
	// matrix marks the box and gets its DIP translation converted once, like
	// every other DIP length in this function.
	if !mat4_is_zero(opts.transform) {
		b.transform = mat4_dip_translation(opts.transform, cx.dpi_scale)
		b.flags += {.Transform_3D}
	}
	if opts.transform_origin != ([2]f32{}) {
		b.transform_origin = {
			odui_base.dip_to_px(opts.transform_origin[0], cx.dpi_scale),
			odui_base.dip_to_px(opts.transform_origin[1], cx.dpi_scale),
		}
	}

	// §2.6 micro-state lookup happens at birth so every pass can read it.
	// Every box carries a cache entry: the §4.5 publish walk writes prev_rect
	// through b.state, so a decorative box without one would answer
	// last_response with a zero rect forever — and every geometry read inside
	// a scoped container (fill bars, header rules, dashed outlines) falls back
	// to its hard-coded width. The probe is one O(1) hash step; the cap
	// (16,384 entries) covers the largest trees (§2.6). The animation/scroll
	// stepping below still only runs for boxes that animate.
	// Snapshot the previous build frame before cache_get refreshes liveness:
	// widgets that distinguish a fresh birth from a continuing presence (the
	// toast's announce-once) read b.state.prev_built.
	prev_built: u64
	if i, seen := cache_probe(&win.box_cache, b.id); seen {
		prev_built = win.box_cache.entries[i].last_frame + 1
	} else {
		prev_built = 0
	}
	b.seq = cx.next_seq
	cx.next_seq += 1
	b.state = cache_get(&win.box_cache, b.id, win.frame_index)
	b.state.prev_built = prev_built
	if cx.dt > 0 {
		if .Clickable in b.flags || .Scrollable in b.flags || .Focusable in b.flags ||
		   .Layout_Animate in b.flags || opts.drop_target {
			step_box_animations(cx, b)
			if .Scrollable in b.flags {
				step_box_scroll(cx, b)
				step_box_scrollbar(cx, b)
			}
		}
	}

	// §3.1.6: floating boxes keep their `parent` (anchors need it) but never
	// join the flow chain, so Children_Sum, gaps and the preorder walk skip them
	// structurally instead of filtering on every step.
	is_floating := .Floating in b.flags
	if cx.parent_depth < MAX_STACK {
		parent := cx.parent_stack[cx.parent_depth]
		b.parent = parent
		// A line-height override (e.g. Markdown's 1.5 rhythm) is a property of
		// the content, so descendants inherit it like the rest of the text
		// style; no per-leaf plumbing is needed.
		if b.style.line_height == 0 && parent != nil {
			b.style.line_height = parent.style.line_height
		}
		// §4.4 (transforms): record which with_transform scopes were opened
		// after this box's parent. Those deltas apply between the parent's world
		// and this box's own local matrix; scopes already open when the parent
		// was pushed are already baked into parent.world.
		parent_marker := parent != nil ? parent.scope_marker : u32(0)
		new_from := 0
		if parent_marker != 0 {
			found := -1
			for i in 0 ..< cx.scope_count {
				if cx.scope_ids[i] == parent_marker {
					found = i
					break
				}
			}
			new_from = found + 1 // -1 -> 0: the parent's scope already closed
		}
		if new_from < cx.scope_count {
			delta := MAT4_IDENTITY
			for i in new_from ..< cx.scope_count {
				delta = mat4_compose(delta, cx.scope_mats[i])
			}
			b.scope_delta = delta
		}
		if cx.scope_count > 0 {
			b.scope_marker = cx.scope_ids[cx.scope_count - 1]
		}
		if parent != nil && !is_floating {
			if parent.last == nil {
				parent.first = b
			} else {
				parent.last.next = b
				b.prev = parent.last
			}
			parent.last = b
			parent.child_count += 1
		}
	}

	if .Wrap_Text in b.flags || b.wrap {
		win.tree_has_wrap = true
	}

	// §2.2 contract B: write the seed at the box's own depth slot immediately.
	cx.id_seed_stack[min(cx.parent_depth + 1, MAX_STACK - 1)] = u64(b.id)

	// §3.4: floating roots are collected at push time, not at draw time.
	if is_floating {
		if cx.floating_count < MAX_FLOATING {
			cx.floating_roots[cx.floating_count] = b
			cx.floating_count += 1
		} else {
			cx.win.arena_overflowed = true // same loud failure class
		}
		if b.parent != nil {
			if b.parent.float_last != nil {
				b.parent.float_last.float_next = b
			} else {
				b.parent.float_first = b
			}
			b.parent.float_last = b
		}
	}

	if cx.root_box == nil {
		cx.root_box = b
	}

	// Enter the box: subsequent siblings/children build inside it.
	if cx.parent_depth + 1 < MAX_STACK {
		cx.parent_depth += 1
		cx.parent_stack[cx.parent_depth] = b
		cx.clip_stack[cx.parent_depth] = cx.clip_stack[cx.parent_depth - 1]
		cx.bg_lum_stack[cx.parent_depth] = cx.bg_lum_stack[cx.parent_depth - 1]
	} else {
		// §2.1.6: clamp and warn at depth 63.
		when ODIN_DEBUG {
			assert(cx.parent_depth < MAX_STACK, "box nesting exceeded MAX_STACK")
		}
	}
	return b
}

// pop_box leaves the current box. Sibling seeds are overwritten, never restored
// (§2.2 contract B).
pop_box :: proc(cx: ^Context) {
	if cx.parent_depth > 0 {
		cx.parent_depth -= 1
	}
}

// transform_begin opens a build-scope transform. Boxes pushed while it is
// active get `matrix` applied about `origin` (absolute DIP; zero = window
// origin) on top of their parent's world, composed in build order:
//
//	A(box) = A(parent) * scope_delta * local(box)
//
// Scopes nest naturally: a scope opened after the parent box was pushed is
// applied after A(parent); scopes that were already open when the parent was
// pushed are inherited through A(parent). `matrix` translation is DIP and is
// converted to physical px here, matching Box_Options.transform.
transform_begin :: proc(cx: ^Context, m: Mat4, origin: [2]f32 = {}) {
	if cx == nil || cx.scope_count >= MAX_STACK {
		return
	}
	mm := mat4_dip_translation(m, cx.dpi_scale)
	if origin != ([2]f32{}) {
		mm = mat4_about({origin[0] * cx.dpi_scale, origin[1] * cx.dpi_scale}, mm)
	}
	cx.next_scope_id += 1
	if cx.next_scope_id == 0 {
		cx.next_scope_id = 1
	}
	cx.scope_ids[cx.scope_count] = cx.next_scope_id
	cx.scope_mats[cx.scope_count] = mm
	cx.scope_count += 1
}

// transform_end closes the innermost transform_begin scope. Extra calls are
// ignored, so a balanced defer is always safe.
transform_end :: proc(cx: ^Context) {
	if cx != nil && cx.scope_count > 0 {
		cx.scope_count -= 1
	}
}

// transform_identity returns the identity matrix (the zero-default fast path).
transform_identity :: #force_inline proc() -> Mat4 {
	return MAT4_IDENTITY
}

// leaf adds a child box and immediately pops it.
leaf :: proc(cx: ^Context, #by_ptr opts: Box_Options, loc := #caller_location) -> ^Box {
	b := push_box(cx, opts, loc)
	if b != nil {
		pop_box(cx)
	}
	return b
}

// is_disabled reports whether the builder is currently inside a disabled scope.
is_disabled :: #force_inline proc(cx: ^Context) -> bool {
	return cx.disabled_depth > 0
}

// was_clicked scans the ≤16 prerouted clicks (§3.3) for primary (left) clicks.
was_clicked :: proc(cx: ^Context, id: Box_ID) -> (count: u8) {
	if cx.input.consumed || id == 0 {
		return 0
	}
	for i in 0 ..< cx.input.click_count {
		c := cx.input.clicks[i]
		if c.id == id && c.button == .Left {
			return c.click_count
		}
	}
	return 0
}

// was_clicked_button is was_clicked narrowed to one button (context menus).
was_clicked_button :: proc(cx: ^Context, id: Box_ID, button: Mouse_Button) -> bool {
	if cx.input.consumed || id == 0 {
		return false
	}
	for i in 0 ..< cx.input.click_count {
		c := cx.input.clicks[i]
		if c.id == id && c.button == button {
			return true
		}
	}
	return false
}

// box_pointer_local maps a screen point into the box's previous-frame local
// coordinate space. Identity/untransformed boxes return `p` unchanged.
box_pointer_local :: proc(cx: ^Context, b: ^Box, p: [2]f32) -> [2]f32 {
	if b == nil || b.state == nil || !b.state.prev_world_valid {
		return p
	}
	q, ok := mat4_transform_point(b.state.prev_inv_world, p)
	return ok ? q : p
}

// box_local_to_screen maps a previous-frame local point (e.g. an IME caret)
// into screen space through the cached world matrix.
box_local_to_screen :: proc(cx: ^Context, b: ^Box, p: [2]f32) -> [2]f32 {
	_ = cx
	if b == nil || b.state == nil || !b.state.prev_world_valid {
		return p
	}
	q, ok := mat4_transform_point(b.state.prev_world, p)
	return ok ? q : p
}

// box_pointer_contains is the transform-aware equivalent of a rect hit against
// the previous frame's box geometry.
box_pointer_contains :: proc(cx: ^Context, b: ^Box, p: [2]f32) -> bool {
	if b == nil {
		return false
	}
	r := b.rect
	if b.state != nil && b.state.prev_rect != ([4]f32{}) {
		r = b.state.prev_rect
	}
	return rect_contains(r, box_pointer_local(cx, b, p))
}

// response_of assembles the unified Response for `id` from prerouted input and
// cached previous-frame geometry. Event flags are gated on `!cx.input.consumed`
// so they never fire twice during the optional rebuild pass.
response_of :: proc(cx: ^Context, id: Box_ID, disabled: bool = false) -> (r: Response) {
	r.id = id
	if id == 0 {
		return r
	}
	inv_dpi := 1.0 / max(cx.dpi_scale, 0.01)
	st := cache_get(&cx.win.box_cache, id, cx.win.frame_index)
	px := st.prev_rect
	r.rect_dip = {px[0] * inv_dpi, px[1] * inv_dpi, px[2] * inv_dpi, px[3] * inv_dpi}
	r.rect_quad_dip = {
		{px[0] * inv_dpi, px[1] * inv_dpi},
		{px[2] * inv_dpi, px[1] * inv_dpi},
		{px[2] * inv_dpi, px[3] * inv_dpi},
		{px[0] * inv_dpi, px[3] * inv_dpi},
	}
	if st.prev_world_valid {
		for c, i in ([4][2]f32{{px[0], px[1]}, {px[2], px[1]}, {px[2], px[3]}, {px[0], px[3]}}) {
			if q, ok := mat4_transform_point(st.prev_world, c); ok {
				r.rect_quad_dip[i] = {q[0] * inv_dpi, q[1] * inv_dpi}
			}
		}
	}
	r.pointer_valid = cx.input.mouse_pos_valid
	if r.pointer_valid {
		p := cx.input.mouse_pos
		if st.prev_world_valid {
			if q, ok := mat4_transform_point(st.prev_inv_world, p); ok {
				p = q
			}
		}
		r.pointer_local_dip = {p[0] * inv_dpi, p[1] * inv_dpi}
	}
	if disabled || cx.disabled_depth > 0 {
		return r
	}
	r.hovered = cx.win.hot_id == id
	r.pressed = cx.win.pointer_capture == id && .Left in cx.input.buttons_down
	r.focused = cx.win.focus_id == id
	if !cx.input.consumed {
		for i in 0 ..< cx.input.click_count {
			c := cx.input.clicks[i]
			if c.id != id {
				continue
			}
			#partial switch c.button {
			case .Left:
				r.clicked = true
				if c.click_count >= 2 {
					r.double_clicked = true
				}
			case .Right:
				r.right_clicked = true
			}
		}
	}
	return r
}

// last_response returns the Response for the most recently pushed box.
last_response :: proc(cx: ^Context) -> Response {
	return response_of(cx, cx.last_box_id)
}

// mark_state_dirty requests the single rebuild pass (§3.3 step 1).
mark_state_dirty :: proc(cx: ^Context) {
	cx.state_dirty = true
}

// dispatch_action bubbles an action outward from the focused box (§3.5).
dispatch_action :: proc(cx: ^Context, action: Action) -> bool {
	b := cx.parent_stack[cx.parent_depth]
	for b != nil {
		if b.action_sink.proc_ptr != nil {
			if b.action_sink.proc_ptr(cx, b.action_sink.user_data, action) {
				return true
			}
		}
		b = b.parent
	}
	return false
}
