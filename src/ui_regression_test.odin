package nautilus

// Regression tests for the six reported issues:
//   5. wheel scroll zeroed W/L (image turned white) — a zoom-only delta
//      must not touch window or pan
//   4. 2x2 left the bottom panes empty — assign_slots must fill every
//      pane, wrapping the series list when it runs out
//   2. frame rows show the SOP Instance UID with a middle ellipsis

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"

import d "../vendor/dicom"
import "core:testing"
import odui_base "odui:base"
import odui_core "odui:core"
import odui_shape "odui:text/shape"

@(test)
zoom_only_delta_keeps_window_and_pan :: proc(t: ^testing.T) {
	// A wheel zoom carries no W/L and no pan. The old apply wrote the
	// delta's zero fields over live state, whitening the image.
	s: App_State
	s.viewports[0].window = {center = 40, width = 400, valid_window = true}
	s.viewports[0].pan = {12, -8}
	s.viewports[0].zoom = 1
	s.viewports[0].has_tex = true

	dv := Viewport_Delta{active = true, vp = 0, zoomed = true, zoom = 1.5}
	testing.expect(t, apply_viewport_delta(&s, dv))
	vp := &s.viewports[0]
	testing.expect_value(t, vp.window.center, 40.0)
	testing.expect_value(t, vp.window.width, 400.0)
	testing.expect_value(t, vp.pan, [2]f32{12, -8})
	testing.expect_value(t, vp.zoom, 1.5)
	testing.expectf(t, vp.has_tex, "a zoom-only delta must not re-map the LUT")
}

@(test)
wl_and_pan_flags_carry_their_fields :: proc(t: ^testing.T) {
	// Only a flagged drag may move window / pan; unflagged fields of the
	// same delta are ignored.
	s: App_State
	s.viewports[1].window = {center = 7, width = 70, valid_window = true}
	s.viewports[1].pan = {5, 5}

	dv := Viewport_Delta{
		active = true, vp = 1,
		wl_drag = true, window = {center = 9, width = 90, valid_window = true},
		wl_origin_w = 70, wl_origin_l = 7,
		pan_drag = true, pan = {-3, 4}, pan_base = {5, 5},
	}
	testing.expect(t, apply_viewport_delta(&s, dv))
	testing.expect_value(t, s.viewports[1].window.center, 9.0)
	testing.expect_value(t, s.viewports[1].window.width, 90.0)
	testing.expect_value(t, s.viewports[1].pan, [2]f32{-3, 4})
	testing.expectf(t, !s.viewports[1].has_tex, "window change invalidates texture")
}

@(test)
assign_slots_leaves_surplus_panes_empty :: proc(t: ^testing.T) {
	// One series in a 2x2 layout: pane 0 binds it, panes 1-3 stay empty
	// (their painter draws "No Image"). Panes never duplicate a series.
	tree := synth_tree_with_series(1, 3) // 1 series, 3 frames
	defer study_tree_destroy(&tree)

	s: App_State
	s.layout = .Quad
	s.has_tree = true
	assign_slots(&s, &tree)

	testing.expect_value(t, len(s.flips[0].frames), 3)
	for vp in 1 ..< layout_count(.Quad) {
		testing.expectf(t, len(s.flips[vp].frames) == 0,
			"pane %d must stay unbound", vp)
	}
}

@(test)
assign_slots_distinct_series_still_fill_in_order :: proc(t: ^testing.T) {
	tree := synth_tree_with_series(3, 2) // 3 series, 2 frames each
	defer study_tree_destroy(&tree)

	s: App_State
	s.layout = .Quad
	assign_slots(&s, &tree)

	// First three panes take the three series; the fourth stays empty.
	for vp in 0 ..< 3 {
		testing.expect_value(t, len(s.flips[vp].frames), 2)
	}
	testing.expect_value(t, len(s.flips[3].frames), 0)
}

@(test)
middle_ellipsis_keeps_head_and_tail :: proc(t: ^testing.T) {
	uid := "1.2.840.10008.5.1.4.1.1.7.999.123456"
	out := middle_ellipsis(uid, 21)
	testing.expect(t, len(out) <= 21)
	testing.expect(t, strings.has_prefix(out, uid[:8]))
	testing.expect(t, strings.has_suffix(out, uid[len(uid)-6:]))
	testing.expect(t, strings.contains(out, "..."))

	// Short strings pass through untouched.
	testing.expect_value(t, middle_ellipsis("short", 21), "short")
}

// synth_tree_with_series builds a minimal owned tree: one study, `n_series`
// series of `n_frames` frames each.
synth_tree_with_series :: proc(n_series, n_frames: int) -> Study_Tree {
	tree: Study_Tree
	entries: [dynamic]Study_Entry
	series: [dynamic]Series_Node

	for si in 0 ..< n_series {
		frames := make([]u32, n_frames)
		for fi in 0 ..< n_frames {
			append(&entries, Study_Entry{
				study = 0, series = u32(si), instance = fi, pos = fi,
			})
			frames[fi] = u32(len(entries) - 1)
		}
		append(&series, Series_Node{
			uid = fmt.aprintf("ser-%d", si),
			number = si + 1,
			frames = frames,
		})
	}

	tree.entries = entries[:]
	studies := make([]Study_Node, 1)
	studies[0].series = series[:]
	tree.studies = studies
	return tree
}

@(test)
pane_state_priority :: proc(t: ^testing.T) {
	f := new(Cached_Frame)
	defer free(f)

	// A decoded frame on a live app beats everything.
	testing.expect_value(t, pane_state(f, .Ready, false), Pane_State.Image)
	// Live app, pane unbound (2x2 with fewer series) -> No Image, never
	// the opening hint.
	testing.expect_value(t, pane_state(nil, .Ready, true), Pane_State.No_Image)
	testing.expect_value(t, pane_state(nil, .Idle, true), Pane_State.No_Image)
	// Nothing opened yet -> the three-line hint.
	testing.expect_value(t, pane_state(nil, .Idle, false), Pane_State.Hint)
	// Transient / failure states are their own text.
	testing.expect_value(t, pane_state(nil, .Loading, false), Pane_State.Loading)
	testing.expect_value(t, pane_state(nil, .Failed, false), Pane_State.Failed)
}

@(test)
wl_gesture_matrix :: proc(t: ^testing.T) {
	// Right button is always a W/L drag.
	testing.expect(t, wl_press_wanted(true, false, false))
	testing.expect(t, wl_press_wanted(true, false, true))
	// Left button is W/L only without Shift; Shift+Left is measurement.
	testing.expect(t, wl_press_wanted(false, true, false))
	testing.expect(t, !wl_press_wanted(false, true, true))
	// Nothing pressed.
	testing.expect(t, !wl_press_wanted(false, false, false))

	testing.expect(t, wl_hold_wanted(true, false, false))
	testing.expect(t, wl_hold_wanted(false, true, false))
	testing.expect(t, !wl_hold_wanted(false, true, true))
	testing.expect(t, !wl_hold_wanted(false, false, false))
}

@(test)
sidebar_toggle_wiring :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	// The Ctrl+S shortcut folds into the toggle Msg, which flips the pane.

	s: App_State
	s.sidebar_open = true
	s2 := update(s, Msg{kind = .Toggle_Sidebar})
	testing.expect_value(t, s2.sidebar_open, false)
	s3 := update(s2, Msg{kind = .Toggle_Sidebar})
	testing.expect_value(t, s3.sidebar_open, true)
}

@(test)
picker_result_wakes_update :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	// The picker parks its path and must also send a Msg: update only
	// runs on messages, so without the wake-up the path sat unread and
	// the toolbar buttons looked dead.
	queue_dropped("D:/Odin/corpus_ext/CT_small.dcm")
	s: App_State
	s2 := update(s, Msg{kind = .Handle_Drop})
	testing.expect_value(t, s2.status, Load_Status.Loading)
	testing.expect(t, strings.has_suffix(s2.path, "CT_small.dcm"))
	if s2.path != "" do delete(s2.path)
}

// ---------------------------------------------------------------------------
// Right inspector panel: drag-to-resize with a hard maximum.

@(test)
inspector_width_defaults_and_clamps :: proc(t: ^testing.T) {
	// A fresh session uses the design width (300 logical units).
	testing.expect_value(t, inspector_width_of(App_State{}), 300.0)

	// Dragging the divider left (dx < 0) widens the panel.
	testing.expect_value(t, inspector_width_for_drag(300, -100), 400.0)
	testing.expect_value(t, inspector_width_for_drag(300, 50), 250.0)

	// Hard caps: never below the minimum, never above the maximum, no
	// matter how far the pointer travels.
	testing.expect_value(t, inspector_width_for_drag(300, 10_000), MIN_INSPECTOR_W)
	testing.expect_value(t, inspector_width_for_drag(300, -10_000), MAX_INSPECTOR_W)
	testing.expect_value(t, inspector_width_for_drag(MAX_INSPECTOR_W, -50), MAX_INSPECTOR_W)
}

@(test)
inspector_drag_applies_and_clears :: proc(t: ^testing.T) {
	s: App_State
	s.inspector_w = 300
	s.inspector_w = inspector_width_for_drag(s.inspector_w, -120)
	testing.expect_value(t, s.inspector_w, 420.0)
}

// ---------------------------------------------------------------------------
// Tag inspector: copy text + query filtering.

@(test)
tag_copy_text_formats_row :: proc(t: ^testing.T) {
	r := Tag_Row{
		tag = 0x00080005,
		vr = "CS",
		keyword = "SpecificCharacterSet",
		value = "ISO_IR 192",
	}
	testing.expect_value(t, tag_copy_text(r), "(0008,0005)  CS  SpecificCharacterSet = ISO_IR 192")
}

@(test)
inspector_query_filters_rows :: proc(t: ^testing.T) {
	s: App_State
	s.inspector.open = true
	// `inspector_free_rows` deletes every string a row holds, so hand-built
	// rows must own theirs (literals here were freed by the deferred cleanup).
	s.inspector.rows = make([]Tag_Row, 2)
	s.inspector.rows[0] = Tag_Row{
		tag = 0x00080005, vr = strings.clone("CS"),
		keyword = strings.clone("SpecificCharacterSet"),
		value = strings.clone("ISO_IR 192"),
	}
	s.inspector.rows[1] = Tag_Row{
		tag = 0x00281050, vr = strings.clone("DS"),
		keyword = strings.clone("WindowCenter"), value = strings.clone("40"),
	}
	defer inspector_free_rows(&s)

	inspector_apply_query(&s, "")
	testing.expect_value(t, len(s.inspector.filtered), 2)

	inspector_apply_query(&s, "window")
	testing.expect_value(t, len(s.inspector.filtered), 1)
	testing.expect_value(t, s.inspector.rows[s.inspector.filtered[0]].keyword, "WindowCenter")

	inspector_apply_query(&s, "0008,0005")
	testing.expect_value(t, len(s.inspector.filtered), 1)
	testing.expect_value(t, s.inspector.query, "0008,0005")
}


// The odin test runner executes tests in parallel. Both tests below call
// `update`, which drains process-global slots (dropped_slot, toasts), so
// they must not interleave with each other.
@(private)
update_calling_tests: sync.Mutex

// ---------------------------------------------------------------------------
// Tag query forms and double-click timing.

@(test)
tag_query_accepts_dicom_forms :: proc(t: ^testing.T) {
	r := Tag_Row{tag = 0x00080021, vr = "DA", keyword = "SeriesDate", value = "20260830"}
	for q in ([]string{"0008", "x00080021", "00080021", "0021", "0008,0021", "X0008,0021", "(0008,0021)"}) {
		testing.expectf(t, tag_query_matches(r, q), "query %q should match tag 0008,0021", q)
	}
	// Text search still works on keyword and value.
	testing.expect(t, tag_query_matches(r, "series"))
	testing.expect(t, tag_query_matches(r, "20260830"))
	// Non-hex words and unrelated hex do not match a tag.
	testing.expect(t, !tag_query_matches(r, "window"))
	testing.expect(t, !tag_query_matches(r, "ffff"))
	testing.expect(t, !tag_query_matches(r, "0009"))
}

@(test)
tag_double_click_window :: proc(t: ^testing.T) {
	// Same row inside 500 ms = double click.
	testing.expect(t, is_double_click(7, 1000, 7, 1300))
	testing.expect(t, is_double_click(7, 1000, 7, 1400))
	// Too slow, or a different row, is a fresh single click.
	testing.expect(t, !is_double_click(7, 1000, 7, 1600))
	testing.expect(t, !is_double_click(7, 1000, 8, 1100))
	testing.expect(t, !is_double_click(-1, 0, 7, 100))
}

@(test)
tag_double_click_sets_toast_and_clipboard :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)

	s: App_State
	s.inspector.open = true
	// `inspector_free_rows` deletes every string in a row, so a row built by
	// hand must own its strings — string literals here were freed by the
	// deferred cleanup (the debug allocator flagged it as a bad free).
	s.inspector.rows = make([]Tag_Row, 1)
	s.inspector.rows[0] = Tag_Row{
		tag = 0x00080005,
		vr = strings.clone("CS"),
		keyword = strings.clone("SpecificCharacterSet"),
		value = strings.clone("ISO_IR 192"),
	}
	defer inspector_free_rows(&s)

	// One press alone is not a copy; the second one within the window is.
	s2 := update(s, Msg{kind = .Tag_Row_Click, row = 0})
	testing.expect_value(t, s2.inspector.toast, "")

	s3 := update(s2, Msg{kind = .Tag_Row_Click, row = 0})
	testing.expect_value(t, s3.inspector.toast, "已复制 SpecificCharacterSet")
}

// ---------------------------------------------------------------------------
// Tag inspector style state (pure decisions).

@(test)
toast_freshness_window :: proc(t: ^testing.T) {
	testing.expect(t, toast_is_fresh(1000, 1000))
	testing.expect(t, toast_is_fresh(2999, 1000))
	testing.expect(t, !toast_is_fresh(3000, 1000))
	testing.expect(t, !toast_is_fresh(500, 1000)) // clock went backwards
}

@(test)
tag_row_highlight_priority :: proc(t: ^testing.T) {
	// Selected beats hover, hover beats zebra, zebra only on odd rows.
	testing.expect_value(t, tag_row_highlight(3, true, 7, 7), Tag_Row_Highlight.Selected)
	testing.expect_value(t, tag_row_highlight(3, true, 7, 8), Tag_Row_Highlight.Hover)
	testing.expect_value(t, tag_row_highlight(3, false, -1, 8), Tag_Row_Highlight.Zebra)
	testing.expect_value(t, tag_row_highlight(2, false, -1, 8), Tag_Row_Highlight.None)
}

@(test)
layout_cycle_needs_content :: proc(t: ^testing.T) {
	// Nothing loaded yet: cycling the layout would only rearrange empty
	// panes, so the click is a no-op.
	s: App_State
	cycle_layout(&s)
	testing.expect_value(t, s.layout, View_Layout.Single)

	// With a tree open the cycle advances.
	s2: App_State
	s2.has_tree = true
	cycle_layout(&s2)
	testing.expect_value(t, s2.layout, View_Layout.Two)
}

// ---------------------------------------------------------------------------
// Angle tool: three clicks define A, vertex B, C.

@(test)
angle_click_three_points_complete :: proc(t: ^testing.T) {
	st: Angle_State
	testing.expect(t, !angle_click(&st, {10, 0}))
	testing.expect_value(t, st.count, 1)
	testing.expect(t, !angle_click(&st, {0, 0}))
	testing.expect_value(t, st.count, 2)
	testing.expect(t, angle_click(&st, {0, 10})) // completes
	testing.expect(t, st.shown)
	testing.expect(t, math.abs(st.deg - 90.0) < 1e-6)

	// A fourth click starts a fresh sequence instead of extending.
	testing.expect(t, !angle_click(&st, {5, 5}))
	testing.expect_value(t, st.count, 1)
	testing.expect(t, !st.shown)
}

@(test)
angle_state_reset :: proc(t: ^testing.T) {
	st := Angle_State{count = 2, shown = true, deg = 45}
	angle_reset(&st)
	testing.expect_value(t, st.count, 0)
	testing.expect(t, !st.shown)
}

// ---------------------------------------------------------------------------
// Status bar telemetry.

@(test)
status_telemetry_reports_cache_and_perf :: proc(t: ^testing.T) {
	s: App_State
	frame_cache_init(&s.cache, 8, 1 << 20)
	defer frame_cache_destroy(&s.cache)
	s.cache.hits = 9
	s.cache.misses = 1
	s.last_decode_ms = 12.5
	s.status = .Ready
	s.path = "study/ct_small.dcm"
	s.info.rows = 512
	s.info.cols = 512
	s.viewports[0].window = {center = 40, width = 400, valid_window = true}
	s.viewports[0].zoom = 1.5

	text := status_telemetry(&s)
	// The cache figure is labelled as the cache; the series position (when
	// there is one) comes first. A bare "N 帧" read as a frame counter.
	for want in ([]string{"ct_small.dcm", "512x512", "W 400 / L 40", "1.50x",
		"缓存 0 帧 · 90% 命中", "解码 12.5 ms"}) {
		testing.expectf(t, strings.contains(text, want), "status %q should mention %q", text, want)
	}
	testing.expect(t, !status_telemetry_low_hit(&s), "90% is above the warning line")

	s.cache.hits = 1
	s.cache.misses = 9
	testing.expect(t, status_telemetry_low_hit(&s), "10% must warn")
}

// The bottom bar's frame number must be the POSITION in the series, not the
// cache size. The cache figure climbs from 0 to the cap while a study loads,
// and presented bare as "N 帧" it read as a frame counter running away.
@(test)
status_bar_leads_with_the_series_position :: proc(t: ^testing.T) {
	s: App_State
	frame_cache_init(&s.cache, 8, 1 << 20)
	defer frame_cache_destroy(&s.cache)

	s.status = .Ready
	s.info.rows = 512
	s.info.cols = 512
	s.flips[0] = flip_init([]u32{0, 1, 2, 3, 4})
	s.flips[0].cursor = 2

	text := status_telemetry(&s)
	testing.expectf(t, strings.contains(text, "第 3/5 帧"),
		"the bar must lead with the position in the series: %q", text)
	testing.expectf(t, strings.contains(text, "缓存 0 帧"),
		"the cache figure must be labelled as the cache: %q", text)
}

// ---------------------------------------------------------------------------
// Diagnostics tab: waterfall stage model + fragment rows.

@(test)
waterfall_stages_scale_to_total :: proc(t: ^testing.T) {
	d := Diagnostic{open_ms = 1, decode_ms = 98, lut_ms = 1}
	st := waterfall_stages(d)
	testing.expect_value(t, len(st), 3)
	testing.expect_value(t, st[0].label, "打开 / 解析")
	testing.expect_value(t, st[1].label, "解码")
	testing.expect_value(t, st[2].label, "LUT 映射")
	// Fractions are of the total and sum to ~1.
	sum := f32(0)
	for s in st do sum += s.frac
	testing.expect(t, math.abs(f64(sum) - 1.0) < 1e-4)
	testing.expect(t, st[1].frac > 0.9)
}

@(test)
waterfall_stages_handle_zero_total :: proc(t: ^testing.T) {
	st := waterfall_stages(Diagnostic{})
	for s in st do testing.expect_value(t, s.frac, f32(0))
}

@(test)
fragment_rows_report_offsets_and_roles :: proc(t: ^testing.T) {
	frags := []d.Fragment{
		{offset = 0x9C4, length = 0},
		{offset = 0x9CC, length = 184312},
		{offset = 0x2D000, length = 1200},
		{offset = 0x2D4B0, length = 900},
		{offset = 0x2D838, length = 700},
		{offset = 0x2DB00, length = 500},
	}
	rows := fragment_rows(frags, 4)
	testing.expect_value(t, len(rows), 5) // 4 shown + 1 elision marker
	testing.expect_value(t, rows[0].role, "基本偏移表 (空)")
	testing.expect_value(t, rows[1].role, "码流分片")
	testing.expect(t, strings.contains(rows[1].length, "184,312"))
	testing.expect_value(t, rows[4].role, "… 省略 2 个分片")
}

// ---------------------------------------------------------------------------
// Cine playback state machine.

@(test)
cine_starts_stops_and_advances :: proc(t: ^testing.T) {
	c: Cine_State
	testing.expect(t, !cine_playing(&c))
	cine_toggle(&c)
	testing.expect(t, cine_playing(&c))
	testing.expect_value(t, c.fps, DEFAULT_CINE_FPS)

	// One interval advances one frame; before the interval nothing moves.
	testing.expect(t, !cine_should_advance(&c, 10))
	cine_mark_advanced(&c, 10)
	iv := cine_interval_ms(&c)
	testing.expect(t, !cine_should_advance(&c, 10 + iv - 1))
	testing.expect(t, cine_should_advance(&c, 10 + iv))
	cine_mark_advanced(&c, 10 + iv)

	cine_toggle(&c)
	testing.expect(t, !cine_playing(&c))
}

@(test)
cine_fps_clamped_and_interval :: proc(t: ^testing.T) {
	c: Cine_State
	cine_toggle(&c)
	cine_set_fps(&c, 1000)
	testing.expect_value(t, c.fps, MAX_CINE_FPS)
	cine_set_fps(&c, 0)
	testing.expect_value(t, c.fps, MIN_CINE_FPS)
	cine_set_fps(&c, 12)
	testing.expect_value(t, cine_interval_ms(&c), 83) // 1000/12 rounded
}

@(test)
cine_step_wraps_at_series_end :: proc(t: ^testing.T) {
	frames := []u32{10, 11, 12}
	st := flip_init(frames)
	st.cursor = 2
	testing.expect_value(t, cine_next_cursor(&st), 0) // wraps to the first
	st.cursor = 0
	testing.expect_value(t, cine_next_cursor(&st), 1)
	// An empty series has nowhere to go.
	empty := flip_init(nil)
	testing.expect_value(t, cine_next_cursor(&empty), 0)
}

// ---------------------------------------------------------------------------
// Measurements must survive the frame (the painter only owns a snapshot).

@(test)
measurement_state_persists_across_frames :: proc(t: ^testing.T) {
	s: App_State
	s.viewports[0].measure.from = {1, 2}
	s.viewports[0].measure.to = {3, 4}
	s.viewports[0].measure.shown = true
	s.viewports[0].measure.value = 5
	s.viewports[0].measure.unit = "mm"
	s.viewports[0].angle = Angle_State{count = 3, shown = true, deg = 42}

	// The painter folds its snapshot back; nothing is lost.
	dv := Viewport_Delta{active = true, vp = 0, measure = s.viewports[0].measure,
		angle = s.viewports[0].angle}
	testing.expect(t, apply_viewport_delta(&s, dv))
	testing.expect(t, s.viewports[0].measure.shown)
	testing.expect_value(t, s.viewports[0].measure.value, 5.0)
	testing.expect_value(t, s.viewports[0].measure.unit, "mm")
	testing.expect_value(t, s.viewports[0].angle.count, 3)
	testing.expect_value(t, s.viewports[0].angle.deg, 42.0)
}

// P4: the ext path's probe readout must agree with the CPU LUT the legacy
// path showed. gray16_probe_display works on the stored u16 scale (with the
// sample-level MONOCHROME1 inversion); lut_map works on the real-value
// scale. The two agree when the stored value is mapped through the same
// window on both scales, checked at 5 spread sample points per window.
@(test)
gray16_probe_display_matches_lut_map :: proc(t: ^testing.T) {
	windows := [5][2]f64{
		{40, 400},     // CT soft tissue
		{-600, 1500},  // lung
		{300, 2000},   // bone
		{128, 1},      // degenerate width
		{0, 65535},    // full range
	}
	samples := [5]i64{0, 4096, 32768, 49152, 65535}
	for wd in windows {
		c, w := wd[0], wd[1]
		for invert in 0 ..< 2 {
			invert := invert == 1
			vp: Viewport_Window
			vp.window = {center = c, width = w, invert = invert, valid_window = true}
			for stored in samples {
				got := gray16_probe_display(&vp, stored)
				// Reference (build_lut) semantics: window the stored
				// sample, then flip the byte when invert is set. The GPU
				// path reaches the same byte via negated samples plus a
				// mirrored centre: map(65535-v, 65535-c) == 1 - map(v, c).
				// (The old expectation flipped the sample into a plain
				// window, which is a window shift, not an inversion.)
				want := lut_map(f64(stored), c, w)
				if invert do want = 255 - want
				testing.expectf(t, got == want,
					"stored %d, c %.0f w %.0f invert %v: ext %d != lut %d",
					stored, c, w, invert, got, want)
			}
		}
	}
}

@(test)
success_toast_uses_67c23a_on_e1f3d8 :: proc(t: ^testing.T) {
	app: odui_core.App
	app.allocator = context.allocator
	odui_core.entity_registry_init(&app.entities, context.allocator)
	defer odui_core.entity_registry_destroy(&app.entities)

	fs: odui_shape.Font_System
	ok_fs := odui_shape.font_system_init(&fs, context.allocator)
	testing.expect(t, ok_fs)
	defer odui_shape.font_system_destroy(&fs)

	backend := odui_core.Render_Backend{
		glyph_uv = proc(_: rawptr, _: u16, _: u32, _: u16) -> ([4]f32, u8, bool) {
			return {0, 0, 1, 1}, 0, true
		},
	}

	open := true
	win := odui_core.window_create(&app, 0, {640, 480}, 1.0, proc(cx: ^odui_core.Context, data: rawptr) {
		flag := (^bool)(data)
		_ = odui_core.push_box(cx, {size_spec = {odui_core.size_fixed(640), odui_core.size_fixed(480)}})
		_ = odui_core.toast(cx, "Copied", flag, {top = true, success = true})
		odui_core.pop_box(cx)
	}, &open, &backend)
	defer odui_core.window_destroy(&app, win)
	app.font_system = &fs
	odui_core.render_window_frame(&app, win, 0.016)

	want_bg := odui_core.rgb(0xe1f3d8)
	want_fg := odui_core.rgb(0x67c23a)
	found_bg := false
	found_fg := false
	for i in 0 ..< win.debug_prim_count {
		p := win.debug_prims[i]
		if p.kind == .Solid_Or_Gradient {
			if abs(f32(p.color_tl[0]) - want_bg[0]) < 0.01 &&
			   abs(f32(p.color_tl[1]) - want_bg[1]) < 0.01 &&
			   abs(f32(p.color_tl[2]) - want_bg[2]) < 0.01 &&
			   abs(f32(p.color_tl[3]) - 1.0) < 0.01 {
				found_bg = true
			}
		}
		if p.kind == .Glyph_R8 {
			if abs(f32(p.color_tl[0]) - want_fg[0]) < 0.01 &&
			   abs(f32(p.color_tl[1]) - want_fg[1]) < 0.01 &&
			   abs(f32(p.color_tl[2]) - want_fg[2]) < 0.01 {
				found_fg = true
			}
		}
	}
	testing.expect(t, found_bg, "success toast background must be #e1f3d8")
	testing.expect(t, found_fg, "success toast text must be #67c23a")
}

@(test)
text_input_trailing_dip_clips_long_text :: proc(t: ^testing.T) {
	app: odui_core.App
	app.allocator = context.allocator
	odui_core.entity_registry_init(&app.entities, context.allocator)
	defer odui_core.entity_registry_destroy(&app.entities)

	fs: odui_shape.Font_System
	ok_fs := odui_shape.font_system_init(&fs, context.allocator)
	testing.expect(t, ok_fs)
	defer odui_shape.font_system_destroy(&fs)

	backend := odui_core.Render_Backend{
		glyph_uv = proc(_: rawptr, _: u16, _: u32, _: u16) -> ([4]f32, u8, bool) {
			return {0, 0, 1, 1}, 0, true
		},
	}

	win := odui_core.window_create(&app, 0, {400, 100}, 1.0, proc(cx: ^odui_core.Context, _: rawptr) {
		_ = odui_core.push_box(cx, {size_spec = {odui_core.size_fixed(400), odui_core.size_fixed(100)}})
		_ = odui_core.text_input(cx, "VeryLongQueryTextThatMustNeverRunUnderTheClearIcon", "q", 1, 160, "", false, "", false, 28, false, 22)
		odui_core.pop_box(cx)
	}, nil, &backend)
	defer odui_core.window_destroy(&app, win)
	app.font_system = &fs
	odui_core.render_window_frame(&app, win, 0.016)

	// Input rect is [0, 0, 160, 28]; right padding is 8 + 22 = 30 -> clip_rect[2] must be <= 130.
	glyph_count := 0
	for i in 0 ..< win.debug_prim_count {
		p := win.debug_prims[i]
		if p.kind == .Glyph_R8 {
			glyph_count += 1
			testing.expectf(t, p.clip_rect[2] <= 130.01, "glyph clip right = %v, want <= 130 (width 160 - pad 8 - trailing 22)", p.clip_rect[2])
		}
	}
	testing.expect(t, glyph_count > 0, "expected glyphs from text_input")
}

@(test)
theme_primary_matches_app_icon_rgb :: proc(t: ^testing.T) {
	th := theme_odui_dark()
	icon_hex := (u32(APP_ICON_RGB[0]) << 16) | (u32(APP_ICON_RGB[1]) << 8) | u32(APP_ICON_RGB[2])
	want := odui_core.rgb(icon_hex)
	testing.expect_value(t, th.colors.primary, want)
	testing.expect_value(t, th.colors.selection[0], want[0])
	testing.expect_value(t, th.colors.selection[1], want[1])
	testing.expect_value(t, th.colors.selection[2], want[2])
}

@(test)
visible_filtered_hides_children_when_parent_collapsed :: proc(t: ^testing.T) {
	rows := []Tag_Row{
		{tag = 0x00081111, vr = "SQ", is_sequence = true, parent = -1, depth = 0},
		{tag = 0x00081150, vr = "UI", is_sequence = false, parent = 0, depth = 1},
		{tag = 0x00100010, vr = "PN", is_sequence = false, parent = -1, depth = 0},
	}
	// Unfiltered view (all rows present): collapsed sequence hides its children.
	vis_collapsed := visible_filtered(rows, []int{0, 1, 2}, []bool{false})
	testing.expect_value(t, len(vis_collapsed), 2)
	if len(vis_collapsed) == 2 {
		testing.expect_value(t, vis_collapsed[0].row, 0)
		testing.expect_value(t, vis_collapsed[1].row, 2)
	}
	// Expanded sequence shows its children directly under it.
	vis_expanded := visible_filtered(rows, []int{0, 1, 2}, []bool{true})
	testing.expect_value(t, len(vis_expanded), 3)
	if len(vis_expanded) == 3 {
		testing.expect_value(t, vis_expanded[0].row, 0)
		testing.expect_value(t, vis_expanded[1].row, 1)
		testing.expect_value(t, vis_expanded[2].row, 2)
	}
	// Search matching only the child still surfaces it even if parent is collapsed.
	vis_orphan := visible_filtered(rows, []int{1}, []bool{false})
	testing.expect_value(t, len(vis_orphan), 1)
	if len(vis_orphan) == 1 {
		testing.expect_value(t, vis_orphan[0].row, 1)
	}
	// Rapid Tag_Toggle_Row messages expand then collapse without double-click copy.
	s: App_State
	s.inspector.rows = make([]Tag_Row, len(rows))
	for r, i in rows {
		s.inspector.rows[i] = Tag_Row{
			tag = r.tag, vr = strings.clone(r.vr),
			keyword = strings.clone("Seq"), value = strings.clone(""),
			is_sequence = r.is_sequence, parent = r.parent, depth = r.depth,
		}
	}
	defer inspector_free_rows(&s)
	s = update(s, Msg{kind = .Tag_Toggle_Row, row = 0})
	testing.expect(t, len(s.inspector.expanded) > 0 && s.inspector.expanded[0], "first chevron click expands")
	s = update(s, Msg{kind = .Tag_Toggle_Row, row = 0})
	testing.expect(t, len(s.inspector.expanded) > 0 && !s.inspector.expanded[0], "second rapid chevron click collapses")
	delete(s.inspector.expanded)
	s.inspector.expanded = nil
}

@(test)
focused_text_input_does_not_swallow_clear_button_click :: proc(t: ^testing.T) {
	app: odui_core.App
	app.allocator = context.allocator
	odui_core.entity_registry_init(&app.entities, context.allocator)
	defer odui_core.entity_registry_destroy(&app.entities)

	State :: struct {
		query:         string,
		clear_clicked: bool,
		clear_rect:    [4]f32,
	}
	st := State{query = "abc"}
	view :: proc(cx: ^odui_core.Context, data: rawptr) {
		s := (^State)(data)
		row := odui_core.push_box(cx, {
			layout_axis = .Horizontal,
			size_spec   = {odui_core.size_fixed(200), odui_core.size_fixed(28)},
			padding     = {4, 0, 4, 0},
			align       = .Center,
		})
		if row != nil {
			_ = odui_core.text_input(cx, s.query, "insp-search", 1, 192, "", false, "", false, 28, false, 22)
			if s.query != "" {
				clr := odui_core.push_box(cx, {
					label        = "insp-search-clear",
					salt         = 2,
					flags        = {.Floating, .Clickable},
					float_anchor = .Parent_Bottom_Right,
					float_offset = {8, 2},
					size_spec    = {odui_core.size_fixed(24), odui_core.size_fixed(24)},
				})
				if clr != nil {
					r := odui_core.response_of(cx, clr.id)
					s.clear_rect = r.rect_dip
					if r.clicked {
						s.clear_clicked = true
						s.query = ""
					}
					odui_core.pop_box(cx)
				}
			}
			odui_core.pop_box(cx)
		}
	}

	win := odui_core.window_create(&app, 0, {200, 28}, 1.0, view, &st, nil)
	defer odui_core.window_destroy(&app, win)

	// Frame 1: build hit tree.
	odui_core.render_window_frame(&app, win, 0.016)
	// Click inside the text_input left side to give it focus.
	down1: odui_base.Frame_Input_State
	odui_base.input_mouse_move(&down1, {20, 14})
	odui_base.input_mouse_event(&down1, {button = .Left, down = true, pos = {20, 14}})
	win.pending_input = down1
	odui_core.render_window_frame(&app, win, 0.016)
	up1: odui_base.Frame_Input_State
	odui_base.input_mouse_move(&up1, {20, 14})
	odui_base.input_mouse_event(&up1, {button = .Left, down = false, pos = {20, 14}})
	win.pending_input = up1
	odui_core.render_window_frame(&app, win, 0.016)
	testing.expect(t, win.focus_id != 0, "text_input should hold focus before clear click")

	// Click the center of the floating clear button while text_input is focused.
	cx_pt := (st.clear_rect[0] + st.clear_rect[2]) * 0.5
	cy_pt := (st.clear_rect[1] + st.clear_rect[3]) * 0.5
	down2: odui_base.Frame_Input_State
	odui_base.input_mouse_move(&down2, {cx_pt, cy_pt})
	odui_base.input_mouse_event(&down2, {button = .Left, down = true, pos = {cx_pt, cy_pt}})
	win.pending_input = down2
	odui_core.render_window_frame(&app, win, 0.016)
	up2: odui_base.Frame_Input_State
	odui_base.input_mouse_move(&up2, {cx_pt, cy_pt})
	odui_base.input_mouse_event(&up2, {button = .Left, down = false, pos = {cx_pt, cy_pt}})
	win.pending_input = up2
	odui_core.render_window_frame(&app, win, 0.016)

	testing.expect(t, st.clear_clicked, "clear button click must fire even while text_input is focused")
	testing.expect_value(t, st.query, "")
}
