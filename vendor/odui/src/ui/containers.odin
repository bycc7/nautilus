package odui_ui

// Scoped layout and overlay containers using @(require_results, deferred_in_out=...).
// Every container forwards `loc := #caller_location` (odui.md §2.2 contract A),
// auto-closes on block exit or early return, and skips pop when opening failed.

import "base:runtime"
import odui_base "odui:base"
import core "odui:core"

@(private)
resolve_size :: #force_inline proc(s: [2]Size_Spec, fallback: [2]Size_Spec) -> [2]Size_Spec {
	out := s
	if out[0].kind == .Fixed && out[0].value == 0 && out[0].min_dip == 0 && out[0].max_dip == 0 && out[0].strictness == 0 {
		out[0] = fallback[0]
	}
	if out[1].kind == .Fixed && out[1].value == 0 && out[1].min_dip == 0 && out[1].max_dip == 0 && out[1].strictness == 0 {
		out[1] = fallback[1]
	}
	return out
}

// current_box is the box being built at this point. Raw pages use it to retain
// their root and call rtl_mirror_tree once after building.
current_box :: proc(cx: ^Context) -> ^Box {
	return cx.parent_stack[cx.parent_depth]
}

@(private)
dropped_pos_in_box :: proc(cx: ^Context, b: ^Box) -> bool {
	df := &cx.win.dropped_files
	if !df.drag_pos_valid {
		return true
	}
	target := b != nil ? b : current_box(cx)
	if target == nil {
		return false
	}
	r := core.box_prev_rect(cx, target.id)
	if r[2] <= r[0] || r[3] <= r[1] {
		return false
	}
	p := df.drag_pos_px
	return p[0] >= r[0] && p[0] <= r[2] && p[1] >= r[1] && p[1] <= r[3]
}

// file_drag_over reports whether an OS file drag is currently hovering over `b`
// (defaulting to the current container box). When the platform reports pointer
// coordinates during the drag, hit-testing uses `b`'s previous-frame rect.
file_drag_over :: proc(cx: ^Context, b: ^Box = nil) -> bool {
	if cx == nil || cx.win == nil || !cx.win.dropped_files.drag_over {
		return false
	}
	return dropped_pos_in_box(cx, b)
}

// dropped_files returns the files dropped onto `b` (defaulting to the current
// container box) on this frame. Gated on !cx.input.consumed so rebuild pass 2
// never double-delivers a drop.
dropped_files :: proc(cx: ^Context, b: ^Box = nil) -> (files: []string, overflow: int, ok: bool) {
	if cx == nil || cx.win == nil || cx.input.consumed {
		return nil, 0, false
	}
	df := &cx.win.dropped_files
	if df.count == 0 && df.overflow == 0 {
		return nil, 0, false
	}
	if !dropped_pos_in_box(cx, b) {
		return nil, 0, false
	}
	return df.names[:df.count], df.overflow, true
}

// ---------------------------------------------------------------- stack (row / col)

Stack_Opts :: struct {
	salt:      uintptr,
	size:      [2]Size_Spec, // zero axis defaults to SIZE_FIT
	gap:       Maybe(f32),   // nil = theme.metrics.space_sm; 0 = explicit zero gap
	pad:       Maybe([4]f32),// nil = {0, 0, 0, 0}
	margin:    [4]f32,       // DIP
	auto_margin: Auto_Margin,
	reverse:   bool,
	wrap:      bool,         // wrap overflow children onto cross-axis lines
	translate: [2]f32,       // DIP
	transform: Mat4,         // local matrix; zero = none
	transform_origin: [2]f32,// pivot relative to the box top-left, DIP
	// §4.4 FLIP: ease this container from its previous frame rect while a
	// window-wide layout clock runs (ui.animate_layout).
	animate_layout: bool,
	align:     Align,
	justify:   Align,
	bg:        [4]f32,       // alpha > 0 enables .Draw_Bg
	bg_end:    [4]f32,       // alpha > 0 = a linear gradient from bg to this
	bg_angle:  f32,          // gradient direction, as core.Box_Style.bg_angle
	border:       [4]f32,       // alpha > 0 enables .Draw_Border (default 1 DIP)
	border_width: f32,          // DIP; 0 defaults to 1 when border[3] > 0
	shadow_sigma: f32,          // DIP; > 0 enables .Draw_Shadow
	shadow_color: [4]f32,
	shadow_offset: [2]f32,      // DIP
	radius:       Maybe(f32),   // nil = 0
	backdrop_blur:        bool,        // emit for bg as a backdrop-blur tint, under children
	backdrop_radius:      f32,         // DIP blur radius when backdrop_blur
	backdrop_progressive: f32,         // 0..1 blur strength toward the edges
	backdrop_tone:        [4]f32,      // mygo glassTone when nonzero; zero = legacy tint
	backdrop_glass_bezel: f32,         // DIP bezel width (>0 enables squircle refraction)
	backdrop_glass_rim:   f32,         // rim light strength (0.35 + 0.18*hover)
	backdrop_group_pane_w: f32,        // DIP pane width for merged glass group
	backdrop_group_gap:   f32,         // DIP gap between merged panes
	backdrop_group_merge: f32,         // DIP smin merge radius (0 = 24)
	backdrop_group_count: u8,          // >0 enables merged glass-group SDF
	clip:      bool,
	clickable: bool,
	focusable: bool,
	key_ctx:   Key_Ctx_Bits,
	cursor:    Cursor_Shape,
}

@(private)
Stack_Drag :: struct {
	draggable:   bool,
	drag_type:   u64,
	drag_data:   rawptr,
	drag_label:  string,
	drop_target: bool,
	drop_mask:   u64,
}

@(private)
push_stack_box :: proc(cx: ^Context, axis: Axis2, opts: Stack_Opts, loc: runtime.Source_Code_Location, drag: ^Stack_Drag = nil) -> ^Box {
	the := cx.theme
	flags: Box_Flags
	if opts.bg[3] > 0 {
		flags += {.Draw_Bg}
	}
	if opts.border[3] > 0 {
		flags += {.Draw_Border}
	}
	if opts.shadow_sigma > 0 {
		flags += {.Draw_Shadow}
	}
	if opts.clip {
		flags += {.Clip}
	}
	if opts.clickable {
		flags += {.Clickable}
	}
	if opts.focusable {
		flags += {.Focusable}
	}
	gap := opts.gap.? or_else the.metrics.space_sm
	pad := opts.pad.? or_else [4]f32{}
	r := opts.radius.? or_else 0
	b := core.push_box(cx, {
		label       = axis == .Horizontal ? "row" : "col",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = axis,
		size_spec   = resolve_size(opts.size, {SIZE_FIT, SIZE_FIT}),
		padding     = pad,
		margin      = opts.margin,
		auto_margin = opts.auto_margin,
		reverse     = opts.reverse,
		wrap        = opts.wrap,
		translate   = opts.translate,
		transform   = opts.transform,
		transform_origin = opts.transform_origin,
		animate_layout = opts.animate_layout,
		gap         = gap,
		align       = opts.align,
		justify     = opts.justify,
		key_ctx     = opts.key_ctx,
		cursor      = opts.cursor,
		draggable   = drag != nil && drag.draggable,
		drag_type   = drag != nil ? drag.drag_type : 0,
		drag_data   = drag != nil ? drag.drag_data : nil,
		drag_label  = drag != nil ? drag.drag_label : "",
		drop_target = drag != nil && drag.drop_target,
		drop_mask   = drag != nil ? drag.drop_mask : 0,
		style       = {
			bg_color     = opts.bg,
			bg_color_end = opts.bg_end[3] > 0 ? opts.bg_end : [4]f32{0, 0, 0, -1},
			bg_angle     = opts.bg_angle,
			border_color = opts.border,
			border_width = opts.border[3] > 0 ? (opts.border_width > 0 ? opts.border_width : 1) : 0,
			shadow_sigma = opts.shadow_sigma,
			shadow_color = opts.shadow_color,
			shadow_offset_dip = opts.shadow_offset,
			corner_radii = {r, r, r, r},
		},
		backdrop_blur         = opts.backdrop_blur,
		backdrop_radius       = opts.backdrop_radius,
		backdrop_progressive  = opts.backdrop_progressive,
		backdrop_tone         = opts.backdrop_tone,
		backdrop_glass_bezel  = opts.backdrop_glass_bezel,
		backdrop_glass_rim    = opts.backdrop_glass_rim,
		backdrop_group_pane_w = opts.backdrop_group_pane_w,
		backdrop_group_gap    = opts.backdrop_group_gap,
		backdrop_group_merge  = opts.backdrop_group_merge,
		backdrop_group_count  = opts.backdrop_group_count,
	}, loc)
	if b != nil && opts.focusable && cx.win.focus_id == b.id && cx.win.focus_via_keyboard {
		b.flags += {.Draw_Border}
		b.style.border_color = core.focus_ring_color(the, opts.bg)
		b.style.border_width = max(f32(1), cx.dpi_scale)
	}
	return b
}

@(private)
push_stack :: proc(cx: ^Context, axis: Axis2, opts: Stack_Opts, loc: runtime.Source_Code_Location) -> bool {
	return push_stack_box(cx, axis, opts, loc) != nil
}

@(require_results, deferred_in_out=end_stack)
row :: proc(cx: ^Context, opts: Stack_Opts = {}, loc := #caller_location) -> bool {
	return push_stack(cx, .Horizontal, opts, loc)
}

@(require_results, deferred_in_out=end_stack)
col :: proc(cx: ^Context, opts: Stack_Opts = {}, loc := #caller_location) -> bool {
	return push_stack(cx, .Vertical, opts, loc)
}

end_stack :: proc(cx: ^Context, opts: Stack_Opts, loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.pop_box(cx)
	}
}

// ---------------------------------------------------------------- file_drop_zone

File_Drop_Opts :: struct {
	salt:               uintptr,
	size:               [2]Size_Spec, // zero axis defaults to SIZE_FIT
	gap:                Maybe(f32),   // nil = theme.metrics.space_sm
	pad:                Maybe([4]f32),// nil = {12, 8, 12, 8}
	align:              Align,
	justify:            Align,
	bg:                 [4]f32,       // alpha 0 defaults to theme.colors.surface
	border:             [4]f32,       // alpha 0 defaults to theme.colors.border
	border_width:       f32,          // DIP; 0 defaults to 1
	hover_border:       [4]f32,       // alpha 0 defaults to theme.colors.primary
	hover_border_width: f32,          // DIP; 0 defaults to 2
	radius:             Maybe(f32),   // nil = theme.metrics.radius_sm
	clip:               bool,
}

File_Drop_Frame :: struct {
	drag_over: bool,     // OS file drag is hovering over this zone
	dropped:   bool,     // files were dropped onto this zone on this frame
	files:     []string, // UTF-8 file paths valid for this frame
	overflow:  int,      // paths refused by the bounded window store
}

// file_drop_zone is a scoped container that accepts OS file drops, highlights
// its border while a file drag hovers over its rect, and returns dropped files
// on the drop frame without leaking `^Box.style` mutations to callers.
@(require_results, deferred_in_out=end_file_drop_zone)
file_drop_zone :: proc(
	cx: ^Context,
	opts: File_Drop_Opts = {},
	loc := #caller_location,
) -> (frame: File_Drop_Frame, ok: bool) {
	the := cx.theme
	bg := opts.bg[3] > 0 ? opts.bg : the.colors.surface
	border := opts.border[3] > 0 ? opts.border : the.colors.border
	bw := opts.border_width > 0 ? opts.border_width : f32(1)
	pad := opts.pad.? or_else [4]f32{12, 8, 12, 8}
	r := opts.radius.? or_else the.metrics.radius_sm
	b := push_stack_box(cx, .Vertical, {
		salt         = opts.salt,
		size         = opts.size,
		gap          = opts.gap,
		pad          = pad,
		align        = opts.align,
		justify      = opts.justify,
		bg           = bg,
		border       = border,
		border_width = bw,
		radius       = r,
		clip         = opts.clip,
	}, loc)
	if b == nil {
		return {}, false
	}
	frame.drag_over = file_drag_over(cx, b)
	if frame.drag_over {
		hb := opts.hover_border[3] > 0 ? opts.hover_border : the.colors.primary
		hbw := opts.hover_border_width > 0 ? opts.hover_border_width : f32(2)
		b.flags += {.Draw_Border}
		b.style.border_color = hb
		b.style.border_width = odui_base.dip_to_px(hbw, cx.dpi_scale)
	}
	frame.files, frame.overflow, frame.dropped = dropped_files(cx, b)
	return frame, true
}

end_file_drop_zone :: proc(
	cx: ^Context,
	opts: File_Drop_Opts,
	loc: runtime.Source_Code_Location,
	frame: File_Drop_Frame,
	opened: bool,
) {
	_ = opts
	_ = loc
	_ = frame
	if opened {
		core.pop_box(cx)
	}
}

// take_enter removes the first unmodified Enter chord when `id` owns focus.
// Callers that change route/layout must schedule a frame because consumed
// input suppresses the same-frame rebuild pass.
take_enter :: proc(cx: ^Context, id: Box_ID) -> bool {
	if id == 0 || cx.win.focus_id != id || cx.input.consumed {
		return false
	}
	for i in 0 ..< cx.input.key_count {
		chord := cx.input.key_chords[i]
		if chord.vk_code != core.VK_RETURN || chord.mods != {} {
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

// ---------------------------------------------------------------- drag & drop

Drag_Source_Options :: struct {
	using stack:   Stack_Opts,
	horizontal:   bool,
	payload_type: u64,
	data:         rawptr,
	label:        string,
}

@(require_results, deferred_in_out=end_drag_source)
drag_source :: proc(cx: ^Context, opts: Drag_Source_Options = {}, loc := #caller_location) -> bool {
	stack_opts := opts.stack
	stack_opts.clickable = true
	drag := Stack_Drag{
		draggable  = true,
		drag_type  = opts.payload_type,
		drag_data  = opts.data,
		drag_label = opts.label,
	}
	axis := opts.horizontal ? Axis2.Horizontal : Axis2.Vertical
	return push_stack_box(cx, axis, stack_opts, loc, &drag) != nil
}

end_drag_source :: proc(cx: ^Context, _opts: Drag_Source_Options, _loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.pop_box(cx)
	}
}

// fit_min sizes a container to its children with a CSS min-width / min-height
// floor (DIP). Grows beyond `min_dip` as content expands instead of clipping.
fit_min :: #force_inline proc(min_dip: f32, strictness: f32 = 0.5) -> Size_Spec {
	return Size_Spec{kind = .Children_Sum, min_dip = min_dip, strictness = strictness}
}

// drag_over_target reports whether an active drag with a compatible payload is
// currently hovering over `id` (or over any interactive descendant inside it).
drag_over_target :: proc(cx: ^Context, id: Box_ID, mask: u64 = 0) -> (Drag_Payload, bool) {
	return core.drag_over_target(cx, id, mask)
}

Drop_Target_Accept_Proc :: #type proc(payload: Drag_Payload, user_data: rawptr) -> bool

Drop_Target_Options :: struct {
	using stack:        Stack_Opts,
	horizontal:         bool,
	mask:               u64,
	hover_border:       [4]f32,                  // alpha > 0 highlights border while a compatible drag hovers over this target
	hover_border_width: f32,                     // DIP; 0 defaults to 2 when hover_border[3] > 0
	hover_accept:       Drop_Target_Accept_Proc, // optional predicate (e.g. task.done != done); nil accepts any mask match
	hover_user_data:    rawptr,
}

// drop_target returns (payload, opened). A non-zero payload.type means this
// target accepted the release; the scoped body still owns layout and cleanup.
@(require_results, deferred_in_out=end_drop_target)
drop_target :: proc(cx: ^Context, opts: Drop_Target_Options = {}, loc := #caller_location) -> (payload: Drag_Payload, opened: bool) {
	drag := Stack_Drag{drop_target = true, drop_mask = opts.mask}
	axis := opts.horizontal ? Axis2.Horizontal : Axis2.Vertical
	b := push_stack_box(cx, axis, opts.stack, loc, &drag)
	if b == nil {
		return {}, false
	}
	if opts.hover_border[3] > 0 && opts.mask != 0 {
		if over_payload, over := core.drag_over_target(cx, b.id, opts.mask); over {
			accepted := opts.hover_accept == nil || opts.hover_accept(over_payload, opts.hover_user_data)
			if accepted {
				hbw := opts.hover_border_width > 0 ? opts.hover_border_width : f32(2)
				b.flags += {.Draw_Border}
				b.style.border_color = opts.hover_border
				b.style.border_width = odui_base.dip_to_px(hbw, cx.dpi_scale)
			}
		}
	}
	received, _ := core.drop_received(cx, b)
	return received, true
}

end_drop_target :: proc(cx: ^Context, _opts: Drop_Target_Options, _loc: runtime.Source_Code_Location, _payload: Drag_Payload, opened: bool) {
	if opened {
		core.pop_box(cx)
	}
}

// flex expands only along the parent container's main axis so it never
// stretches a SIZE_FIT row vertically or a SIZE_FIT col horizontally.
flex :: proc(cx: ^Context, weight: f32 = 1, loc := #caller_location) -> ^Box {
	axis := Axis2.Horizontal
	if cx.parent_depth > 0 {
		if p := cx.parent_stack[cx.parent_depth]; p != nil {
			axis = p.layout_axis
		}
	}
	spec := axis == .Horizontal ? [2]Size_Spec{fill(weight), fixed(0)} : [2]Size_Spec{fixed(0), fill(weight)}
	return core.leaf(cx, {size_spec = spec}, loc)
}

// ---------------------------------------------------------------- panel

Panel_Opts :: struct {
	salt:      uintptr,
	axis:      Axis2,        // zero = .Vertical (see panel() below)
	horizontal: bool,        // convenience: true sets axis to .Horizontal
	size:      [2]Size_Spec, // zero axis defaults to SIZE_FIT
	pad:       Maybe([4]f32),// nil = {space_md, space_md, space_md, space_md}
	margin:    [4]f32,       // DIP: left, top, right, bottom
	auto_margin: Auto_Margin,
	reverse:   bool,
	wrap:      bool,         // wrap overflow children onto cross-axis lines
	translate: [2]f32,       // DIP
	transform: Mat4,
	transform_origin: [2]f32,
	gap:       Maybe(f32),   // nil = theme.metrics.space_sm
	radius:    Maybe(f32),   // nil = theme.metrics.radius_md
	align:     Align,
	justify:   Align,
	clickable: bool,
	clip:      bool,
}

// panel_begin/panel_end are the non-scoped pair for callers that must open a
// panel in one proc and fill it in another (a page's `card` helper). Prefer
// `panel` with `if` everywhere else: it closes on block exit.
@(require_results)
panel_begin :: proc(cx: ^Context, opts: Panel_Opts = {}, loc := #caller_location) -> bool {
	the := cx.theme
	axis := opts.horizontal ? Axis2.Horizontal : (opts.axis == .Horizontal ? Axis2.Vertical : opts.axis)
	flags := Box_Flags{.Draw_Bg, .Draw_Border}
	if opts.clickable {
		flags += {.Clickable}
	}
	if opts.clip {
		flags += {.Clip}
	}
	sm := the.metrics.space_md
	pad := opts.pad.? or_else [4]f32{sm, sm, sm, sm}
	gap := opts.gap.? or_else the.metrics.space_sm
	r := opts.radius.? or_else the.metrics.radius_md
	is_light := core.luminance(the.colors.bg) > 0.5
	// Cards use theme.colors.bg in both light and dark modes (MyGo convention)
	// so surface-colored controls inside cards always keep clear contrast.
	card_bg := the.colors.bg
	shadow: f32 = 0
	if is_light {
		flags += {.Draw_Shadow}
		shadow = 3
	}
	b := core.push_box(cx, {
		label       = "panel",
		salt        = opts.salt,
		flags       = flags,
		layout_axis = axis,
		size_spec   = resolve_size(opts.size, {SIZE_FIT, SIZE_FIT}),
		padding     = pad,
		margin      = opts.margin,
		auto_margin = opts.auto_margin,
		reverse     = opts.reverse,
		wrap        = opts.wrap,
		translate   = opts.translate,
		transform   = opts.transform,
		transform_origin = opts.transform_origin,
		gap         = gap,
		align       = opts.align,
		justify     = opts.justify,
		style       = {
			bg_color     = card_bg,
			border_color = the.colors.border,
			border_width = 1,
			shadow_sigma = shadow,
			corner_radii = {r, r, r, r},
		},
	}, loc)
	return b != nil
}

panel_end :: proc(cx: ^Context) {
	core.pop_box(cx)
}

@(require_results, deferred_in_out=end_panel)
panel :: proc(cx: ^Context, opts: Panel_Opts = {}, loc := #caller_location) -> bool {
	return panel_begin(cx, opts, loc)
}

end_panel :: proc(cx: ^Context, opts: Panel_Opts, loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.pop_box(cx)
	}
}

// ---------------------------------------------------------------- disabled scope

// disabled enters a disabled scope when `cond` is true. Always returns true so
// the block renders normally when `cond` is false; end_disabled restores depth.
@(require_results, deferred_in_out=end_disabled)
disabled :: proc(cx: ^Context, cond: bool = true) -> bool {
	if cond {
		cx.disabled_depth += 1
	}
	return true
}

end_disabled :: proc(cx: ^Context, cond: bool, _entered: bool) {
	if cond && cx.disabled_depth > 0 {
		cx.disabled_depth -= 1
	}
}

// ---------------------------------------------------------------- scroll

Scroll_Opts :: struct {
	salt:             uintptr,
	horizontal:       bool,
	pad:              [4]f32,
	scrollbar_insets: [4]f32, // DIP: left, top, right, bottom
	size:             [2]Size_Spec, // zero axis defaults to SIZE_FILL
	instant:          bool,         // true disables smooth scroll easing
	no_scrollbar:     bool,
	focusable:        bool,
	no_reveal:        bool,
}

@(require_results, deferred_in_out=end_scroll)
scroll :: proc(cx: ^Context, opts: Scroll_Opts = {}, loc := #caller_location) -> (view: Scroll_View, ok: bool) {
	axis := opts.horizontal ? Axis2.Horizontal : Axis2.Vertical
	sb := opts.no_scrollbar ? Scrollbar_Mode.None : Scrollbar_Mode.Auto
	view = core.push_scroll(
		cx,
		salt             = opts.salt,
		axis             = axis,
		padding          = opts.pad,
		size_spec        = resolve_size(opts.size, {SIZE_FILL, SIZE_FILL}),
		smooth           = !opts.instant,
		scrollbar        = sb,
		scrollbar_insets = opts.scrollbar_insets,
		focusable        = opts.focusable,
		reveal_focus     = !opts.no_reveal,
		loc              = loc,
	)
	return view, view.handle.id != 0
}

end_scroll :: proc(cx: ^Context, opts: Scroll_Opts, loc: runtime.Source_Code_Location, view: Scroll_View, ok: bool) {
	if ok {
		core.pop_box(cx)
	}
}

// ---------------------------------------------------------------- virtual list

VList_Opts :: struct {
	salt:         uintptr,
	overscan:     int,          // 0 defaults to 2
	pad:          [4]f32,
	size:         [2]Size_Spec, // zero axis defaults to SIZE_FILL
	instant:      bool,
	no_scrollbar: bool,
	focusable:    bool,
	no_reveal:    bool,
}

@(require_results, deferred_in_out=end_vlist)
vlist :: proc(cx: ^Context, row_count: int, row_height: f32, opts: VList_Opts = {}, loc := #caller_location) -> (view: VList_View, ok: bool) {
	overscan := opts.overscan > 0 ? opts.overscan : 2
	sb := opts.no_scrollbar ? Scrollbar_Mode.None : Scrollbar_Mode.Auto
	view = core.push_vlist(
		cx,
		row_count    = row_count,
		row_height   = row_height,
		overscan     = overscan,
		salt         = opts.salt,
		smooth       = !opts.instant,
		scrollbar    = sb,
		focusable    = opts.focusable,
		reveal_focus = !opts.no_reveal,
		padding      = opts.pad,
		size_spec    = resolve_size(opts.size, {SIZE_FILL, SIZE_FILL}),
		loc          = loc,
	)
	return view, view.scroll.handle.id != 0
}

end_vlist :: proc(cx: ^Context, row_count: int, row_height: f32, opts: VList_Opts, loc: runtime.Source_Code_Location, view: VList_View, ok: bool) {
	if ok {
		core.pop_vlist(cx, view, loc)
	}
}

// ---------------------------------------------------------------- variable-height virtual list

Height_Index :: core.Height_Index
height_index_new :: core.height_index_new
height_index_free :: core.height_index_free
Virtual_Range :: core.Virtual_Range
Variable_List_View :: core.Variable_List_View
Variable_List_Fetch :: core.Variable_List_Fetch

Variable_List_Opts :: struct {
	salt:    uintptr,
	gap:     f32,          // DIP between rows
	size:    [2]Size_Spec, // zero axis defaults to SIZE_FILL
	instant: bool,
	no_scrollbar: bool,
	focusable:    bool,
	no_reveal:    bool,
	fetch:      core.Variable_List_Fetch,
	fetch_data: rawptr,
}

// variable_list is the scoped variable-height virtual list: rows [view.first,
// view.last] are visible (fetch may render them), lead/tail spacers keep the
// scroll extent equal to the Height_Index total. Same shape as vlist.
@(require_results, deferred_in_out=end_variable_list)
variable_list :: proc(cx: ^Context, idx: ^core.Height_Index, opts: Variable_List_Opts = {}, loc := #caller_location) -> (view: core.Variable_List_View, ok: bool) {
	sb := opts.no_scrollbar ? Scrollbar_Mode.None : Scrollbar_Mode.Auto
	spec := resolve_size(opts.size, {SIZE_FILL, SIZE_FILL})
	view = core.push_variable_list(
		cx,
		idx,
		width_spec   = spec[0],
		height_spec  = spec[1],
		gap          = opts.gap,
		scrollbar    = sb,
		salt         = opts.salt,
		fetch        = opts.fetch,
		fetch_data   = opts.fetch_data,
		smooth       = !opts.instant,
		focusable    = opts.focusable,
		reveal_focus = !opts.no_reveal,
		loc          = loc,
	)
	return view, view.box != 0
}

end_variable_list :: proc(cx: ^Context, idx: ^core.Height_Index, opts: Variable_List_Opts, loc: runtime.Source_Code_Location, view: core.Variable_List_View, ok: bool) {
	if ok {
		core.pop_variable_list(cx, view, loc)
	}
}

variable_list_scroll_to_row :: core.variable_list_scroll_to_row
variable_list_commit_row :: core.variable_list_commit_row
variable_list_row_salt :: core.variable_list_row_salt
set_variable_list_heights :: core.set_variable_list_heights

// ---------------------------------------------------------------- popup & context_menu

Popup_Opts :: struct {
	placement:       Float_Anchor, // zero = .Rect_Below (resolved in popup())
	has_placement:   bool,
	offset:          [2]f32,       // DIP
	z:               Z_Layer,      // zero = .Popup
	scrim:           Scrim_Kind,
	keep_on_outside: bool,         // false (default) dismisses on outside click
	keep_on_escape:  bool,         // false (default) closes on Escape
	salt:            uintptr,
}

@(require_results, deferred_in_out=end_popup)
popup :: proc(cx: ^Context, open: ^bool, anchor_id: Box_ID, opts: Popup_Opts = {}, loc := #caller_location) -> (frame: Popup_Frame, ok: bool) {
	if open == nil || !open^ {
		return {}, false
	}
	anchor_px := core.box_prev_rect(cx, anchor_id)
	placement := opts.has_placement ? opts.placement : Float_Anchor.Rect_Below
	z := opts.z != .Base ? opts.z : Z_Layer.Popup
	frame = core.popup_begin(
		cx,
		anchor             = anchor_px,
		placement          = placement,
		offset             = opts.offset,
		z                  = z,
		scrim              = opts.scrim,
		dismiss_on_outside = !opts.keep_on_outside,
		close_on_escape    = !opts.keep_on_escape,
		salt               = opts.salt,
		loc                = loc,
	)
	if frame.id == 0 {
		return {}, false
	}
	if !frame.open {
		open^ = false
	}
	return frame, true
}

end_popup :: proc(cx: ^Context, open: ^bool, anchor_id: Box_ID, opts: Popup_Opts, loc: runtime.Source_Code_Location, frame: Popup_Frame, ok: bool) {
	if ok {
		core.popup_end(cx, frame)
	}
}

context_menu :: proc(
	cx: ^Context,
	open: ^bool,
	anchor_id: Box_ID,
	entries: []Menu_Entry,
	salt: uintptr = 0,
	loc := #caller_location,
) -> Menu_Result {
	if open == nil || !open^ {
		return {}
	}
	anchor_px := core.box_prev_rect(cx, anchor_id)
	res := core.menu_popup(cx, entries, anchor_px, salt, .Rect_Below, {0, 4}, core.MENU_WIDTH_DIP, false, loc)
	if res.picked || res.dismissed {
		open^ = false
	}
	return res
}

// popover_menu always presents an in-window themed popover menu regardless of
// whether native OS menus are active (mirroring MyGo's PopoverMenu /
// PopoverMenuButton).
popover_menu :: proc(
	cx: ^Context,
	open: ^bool,
	anchor_id: Box_ID,
	entries: []Menu_Entry,
	salt: uintptr = 0,
	loc := #caller_location,
) -> Menu_Result {
	if open == nil || !open^ {
		return {}
	}
	anchor_px := core.box_prev_rect(cx, anchor_id)
	res := core.menu_popup(cx, entries, anchor_px, salt, .Rect_Below, {0, 4}, core.MENU_WIDTH_DIP, true, loc)
	if res.picked || res.dismissed {
		open^ = false
	}
	return res
}

// ---------------------------------------------------------------- dialog

Dialog_Opts :: struct {
	width_dip:          f32, // 0 = 440
	dismiss_on_outside: bool,
	keep_on_escape:     bool,
}

@(require_results, deferred_in_out=end_dialog)
dialog :: proc(cx: ^Context, open: ^bool, title: string, opts: Dialog_Opts = {}, loc := #caller_location) -> (frame: Dialog_Frame, ok: bool) {
	if open == nil || !open^ {
		return {}, false
	}
	w := opts.width_dip > 0 ? opts.width_dip : 440
	frame = core.dialog_begin(
		cx,
		title              = title,
		width_dip          = w,
		dismiss_on_outside = opts.dismiss_on_outside,
		dismiss_on_escape  = !opts.keep_on_escape,
		loc                = loc,
	)
	if frame.popup.id == 0 {
		return {}, false
	}
	if frame.close {
		open^ = false
	}
	return frame, true
}

end_dialog :: proc(cx: ^Context, open: ^bool, title: string, opts: Dialog_Opts, loc: runtime.Source_Code_Location, frame: Dialog_Frame, ok: bool) {
	if ok {
		core.dialog_end(cx, frame)
	}
}
