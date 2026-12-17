package nautilus

// Nautilus — 本地 DICOM 阅片器.
//
// `--self-test <file>...` runs the real open → decode → LUT → RGBA path
// headlessly and exits; otherwise the viewer window starts.

import "core:fmt"
import "core:os"
import "core:c"
import "core:sync"
import win32 "core:sys/windows"
import "core:strings"
import "core:strconv"
import d "../vendor/dicom"
import app "odui:app"
import oui "odui:ui"
import odui_core "odui:core"
import odui_base "odui:base"
import odui_gpu "odui:gpu/d3d11"

// odui_root_view is the window: sidebar + viewport grid + status bar, built
// with odui boxes. Single-file mode shows the frame in vp0 (the active
// pane's own frame); the other panes keep their hint text. The load
// pipeline runs through odu_main_step below — the same `update` proc, driven
// once per odui frame.

// P5 layout chrome: pane-width state, in DIP (0 = the design
// default). The dividers drag them, clamped by odu_sidebar_width_of /
// odu_grid_widths.
@(private)
odu_sidebar_w_state: f32 // tree pane width
@(private)
odu_grid_h_state: f32 // 1x3 top row height in the stacked rows
@(private)
odu_split_drag: struct {
	active:  bool,
	vertical: bool, // true = sidebar divider (horizontal drag)
	start_w: f32,
	from_x:  f32,
	from_y:  f32,
}

ODU_SIDEBAR_MIN :: f32(140)
ODU_SIDEBAR_MAX :: f32(420)
ODU_SIDEBAR_DEFAULT :: f32(220)
ODU_GRID_H_MIN :: f32(120)
ODU_GRID_H_DEFAULT :: f32(300)

odu_sidebar_width_of :: proc() -> f32 {
	return odu_sidebar_w_state > 0 ? clamp(odu_sidebar_w_state, ODU_SIDEBAR_MIN, ODU_SIDEBAR_MAX) : ODU_SIDEBAR_DEFAULT
}

// odu_root_view is the P5 window: sidebar + layout grid + status bar, all
// odui boxes. The load pipeline runs through odu_main_step below — the same
// `update` proc, driven once per odui frame.
odui_root_view :: proc(cx: ^oui.Context, data: rawptr) {
	s := (^App_State)(data)
	win := cx.win

	// OS drag-drop (P6): the odui drop target publishes landed paths on the
	// window once per frame. Park the first one and wake update — without a
	// Msg the path sits unread.
	if win.dropped_files.count > 0 {
		queue_dropped(win.dropped_files.names[0])
		odu_send(s, Msg{kind = .Handle_Drop})
	}

	// Pump the app one step per frame: start_path kick, drop slot, pool
	// drain, painter deltas. Cheap when idle (one nil-check each).
	odu_main_step(s)

	// Visual capture (--capture): arms a GPU readback on the target frame.
	cap_tick(cx)

	// Caller-owned gesture state: panes fold their odui Response/input into
	// it; the fold below turns the edges into Msgs. Lives across frames so
	// drag latches survive (Vp_Gesture docs in ui_viewport.odin).
	gesture_reset(&odu_gesture)

	if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0, pad = oui.pad_all(0),
	                bg = cx.theme.colors.bg}) {
		// Instrument bar: the whole M1 command surface, plus the two panel
		// toggles. Built first so it owns the top strip.
		odu_toolbar(cx, s)
		// Body: sidebar + viewport grid + inspector.
		if oui.row(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
			if s.sidebar_open {
				odu_sidebar_view(cx, win, s)
				odu_divider(cx, s, true)
			}
			odu_layout_grid(cx, win, s)
			// One shared frame scrubber lane at the far right of the pane
			// area, outside every pane. Always reserved so switching the
			// active pane or its series never resizes the panes; draws the
			// active pane's thumb when its series has several frames.
			if oui.col(cx, {size = {odui_core.size_fixed(12), oui.fill(1)},
			                gap = 0, align = .Center}) {
				if s.active_vp >= 0 && s.active_vp < MAX_VIEWPORTS &&
				   len(s.flips[s.active_vp].frames) > 1 {
					vp_scrub_build(cx, s, s.active_vp)
				}
			}
			if s.inspector.open {
				odu_inspector_divider(cx, s)
				odu_inspector_view(cx, s)
			}
		}
		// Status bar: the same data source the old status bar read
		// (status_telemetry / describe_state), one odui label.
		odu_status_bar(cx, s)
		// Global copy-confirmation toast, independent of the inspector
		// panel so it shows even when the panel is hidden.
		if s.inspector.toast != "" && s.inspector.toast_open {
			oui.toast(cx, s.inspector.toast, &s.inspector.toast_open,
				oui.Toast_Options{top = true, success = true})
		}
	}

	// OS picker (P6): a parked Open_Dialog/Open_Directory request runs its
	// native IFileDialog here, after update handled the Msg and before the
	// layout builds — the modal must not sit inside the build walk.
	odu_drain_picker(s, win)

	// Keyboard (P6): the M1 shortcut set moved to odui shortcut_bind
	// bindings installed in odu_app_init; the frame's chord resolution
	// (key_action, before this view builds) calls odu_shortcut_handler,
	// which parks Msgs here. The remote dialog answers Enter/Escape itself
	// through dialog_begin (odu_remote_dialog below).

	// Fold the gesture edges into Msgs / state. A press activates the pane;
	// plain wheel pages the hovered
	// pane's series; Ctrl+wheel zoom already landed on the viewport via the
	// gesture (vp_ext_build writes it directly).
	if odu_gesture.press_vp >= 0 {
		odu_send(s, Msg{kind = .Set_Active_Vp, vp = odu_gesture.press_vp})
	}
	if vp, dir, ok := gesture_take_wheel(&odu_gesture); ok {
		kind := dir < 0 ? Msg_Kind.Page_Next : Msg_Kind.Page_Prev
		odu_send(s, Msg{kind = kind, vp = vp})
		odu_send(s, Msg{kind = .Set_Active_Vp, vp = vp})
	}

	// Remote dialog (P6): the odui counterpart of remote_dialog_view. Built
	// last so its modal popup sits on top of everything built this frame.
	odui_remote_dialog(cx, s)

	odu_schedule_wake(cx, s)
}

// odu_schedule_wake asks the odui loop for the next frame when work is
// pending. The host blocks in pump_wait (0% idle CPU) until input, a
// background wake, or a requested deadline; without these requests the
// Msg queue, the cine timer and decode-pool results would only be noticed
// on the next mouse move.
odu_schedule_wake :: proc(cx: ^oui.Context, s: ^App_State) {
	sync.lock(&odu_msg_lock)
	pending_msgs := len(odu_msgs) > 0
	sync.unlock(&odu_msg_lock)
	if pending_msgs {
		odui_core.request_frame_in(cx, 0)
	}
	if s.cine.playing && s.cine.armed {
		wait_ms := max(odu_cine_next_ms - now_ms(), 0)
		odui_core.request_frame_in(cx, f32(wait_ms) / 1000.0)
	}
	// The decode pool uses raw worker threads (no odui wake event): poll
	// while work is queued or running so results land in this frame loop.
	if pool_busy() {
		odui_core.request_frame_in(cx, 1.0 / 60.0)
	}
}

// odu_divider is the draggable splitter between the sidebar and the grid.
// Drag math mirrors inspector_width_for_drag (ui_inspector.odin): the
// pointer delta, in DIP, applied to the width the drag started from.
odu_divider :: proc(cx: ^oui.Context, s: ^App_State, vertical: bool) {
	opts: odui_core.Box_Options
	opts.label = vertical ? "divider-v" : "divider-h"
	opts.salt = vertical ? 0x5D1 : 0x5D2
	// Vertical (sidebar) splitter: 4 DIP transparent hit strip so it blends
	// with the sidebar background, with no border line: the tree and the
	// pane touch directly. The horizontal grid divider keeps its 9 DIP
	// black strip with a centred line between two black panes.
	if vertical {
		opts.flags = {.Clickable}
		opts.justify = .End
	} else {
		opts.flags = {.Clickable, .Draw_Bg}
		opts.justify = .Center
		opts.style = {bg_color = {0, 0, 0, 1}}
	}
	opts.align = .Center
	if vertical {
		opts.size_spec = {odui_core.size_fixed(4), oui.SIZE_FILL}
		opts.cursor = .Resize_EW
	} else {
		opts.size_spec = {oui.SIZE_FILL, odui_core.size_fixed(9)}
		opts.cursor = .Resize_NS
	}
	b := odui_core.push_box(cx, opts)
	if b == nil do return
	defer odui_core.pop_box(cx)
	if !vertical {
		line: odui_core.Box_Options
		line.label = "divider-h-line"
		line.salt = 0x5D4
		line.flags = {.Draw_Bg}
		line.size_spec = {oui.SIZE_FILL, odui_core.size_fixed(1)}
		line.style = {bg_color = cx.theme.colors.border}
		if lb := odui_core.push_box(cx, line); lb != nil {
			odui_core.pop_box(cx)
		}
	}

	resp := oui.response_of(cx, b.id)
	if resp.hovered {
		odui_core.request_cursor(cx, vertical ? .Resize_EW : .Resize_NS)
	}
	captured := cx.win.pointer_capture == b.id
	// resp.pressed is level- (capture && Left down), not an edge: it stays
	// true every held frame. Latch the drag origin once, or the delta
	// below is recomputed from the current pointer each frame and is
	// always zero — the divider then cannot move at all.
	if resp.pressed && !odu_split_drag.active {
		odu_split_drag.active = true
		odu_split_drag.vertical = vertical
		odu_split_drag.start_w = vertical ? odu_sidebar_width_of() :
			(odu_grid_h_state > 0 ? odu_grid_h_state : ODU_GRID_H_DEFAULT)
		odu_split_drag.from_x = cx.input.mouse_pos[0]
		odu_split_drag.from_y = cx.input.mouse_pos[1]
	}
	if odu_split_drag.active && odu_split_drag.vertical == vertical && captured {
		// mouse_pos is in physical px; pane sizes are DIP.
		dpi := max(cx.dpi_scale, 0.01)
		if vertical {
			// The divider sits on the sidebar's RIGHT edge: dragging right
			// widens it.
			odu_sidebar_w_state = clamp(
				odu_split_drag.start_w + (cx.input.mouse_pos[0] - odu_split_drag.from_x) / dpi,
				ODU_SIDEBAR_MIN, ODU_SIDEBAR_MAX)
		} else {
			odu_grid_h_state = clamp(
				odu_split_drag.start_w + (cx.input.mouse_pos[1] - odu_split_drag.from_y) / dpi,
				ODU_GRID_H_MIN, 10000)
		}
	}
	if odu_split_drag.active && !(.Left in cx.input.buttons_down) {
		odu_split_drag.active = false
	}
}

// odu_layout_grid builds the 1x1 / 1x3 / 2x2 pane tree for s.layout. Panes in
// every layout touch directly with no divider strip.
odu_layout_grid :: proc(cx: ^oui.Context, win: ^oui.Window, s: ^App_State) {
	switch s.layout {
	case .Single:
		if oui.row(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
			odu_pane(cx, win, s, &odu_gesture, 0)
		}
	case .Two:
		if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
			// No divider between the stacked panes: both fill the column
			// and split the height evenly, touching directly like Quad's
			// row junction.
			odu_pane(cx, win, s, &odu_gesture, 0)
			odu_pane(cx, win, s, &odu_gesture, 1)
		}
	case .Quad:
		if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
			if oui.row(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
				odu_pane(cx, win, s, &odu_gesture, 0)
				odu_pane(cx, win, s, &odu_gesture, 1)
			}
			// 2x2: no divider strip between the rows. Panes touch and their
			// own borders meet, same as the left/right junction, so the
			// middle reads as one line instead of three.
			if oui.row(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
				odu_pane(cx, win, s, &odu_gesture, 2)
				odu_pane(cx, win, s, &odu_gesture, 3)
			}
		}
	}
}

// odu_status_bar is the bottom diagnostic line. Same text source:
// status_telemetry once a frame is up,
// describe_state otherwise, plus the armed-tool suffix.
odu_status_bar :: proc(cx: ^oui.Context, s: ^App_State) {
	snap := new(App_State, context.temp_allocator)
	snap^ = s^
	text := describe_state(snap)
	if text == "" && s.status_text != "" do text = s.status_text
	if s.status == .Ready {
		text = status_telemetry(snap)
		if status_telemetry_low_hit(snap) {
			text = fmt.tprintf("%s  ·  缓存偏低", text)
		}
	}
	if line := remote_status_line(snap); line != "" do text = line
	if line := status_bar_export_line(snap); line != "" do text = line
	if s.tool != .None {
		name := "长度"
		switch s.tool {
		case .Length: name = "长度"
		case .Angle:  name = "角度"
		case .Erase:  name = "删除"
		case .None:
		}
		text = fmt.tprintf("%s  ·  工具: %s (Esc 退出)", text, name)
	}
	mono := oui.ensure_mono_font(cx)
	if oui.col(cx, {size = {oui.fill(1), odui_core.size_fixed(25)}, gap = 0,
	                bg = cx.theme.colors.surface}) {
		// Top structural hairline separating workspace from status telemetry.
		if b := odui_core.push_box(cx, {
			label     = "status-top-rule",
			salt      = 0x5E1,
			flags     = {.Draw_Bg},
			size_spec = {oui.SIZE_FILL, odui_core.size_fixed(1)},
			style     = {bg_color = cx.theme.colors.border},
		}); b != nil {
			odui_core.pop_box(cx)
		}
		if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(24)}, gap = 8,
		                pad = {12, 3, 12, 3}, bg = cx.theme.colors.surface}) {
			// Grow cell first: max_lines = 1 only elides against a real
			// assigned width (same pattern as insp_text_cell); a bare label
			// sizes to its intrinsic text and overflows the row.
			if b := odui_core.push_box(cx, {
				label       = "status-text-cell",
				layout_axis = .Horizontal,
				size_spec   = {odui_core.size_grow(1, 0), oui.SIZE_FILL},
				align       = .Center,
			}); b != nil {
				oui.text(cx, text, {role = .Caption, font_family = mono, max_lines = 1})
				odui_core.pop_box(cx)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// odu sidebar (P5): the tree pane rebuilt on odui_core.outline_table. This
// view reuses the same row model (s.rows from sidebar_build_rows) and
// derives outline rows from it.

// odu_outline_rows maps the flat Sidebar_Row list to outline rows. The
// slice is frame-arena temp; labels borrow s.rows' storage, which lives
// until the next scan/toggle rebuilds it.
odu_outline_rows :: proc(s: ^App_State, alloc := context.temp_allocator) -> []oui.Outline_Row {
	rows := make([]oui.Outline_Row, len(s.rows), alloc)
	for r, i in s.rows {
		depth: u8 = 3
		switch r.kind {
		case .Patient: depth = 0
		case .Study:   depth = 1
		case .Series:  depth = 2
		case .Frame:
		}
		// Frame rows have no label in the flat model; label them from the
		// entry so the outline has text (visible rows only, one tprintf).
		// Instance number plus file name: the old SOP-UID label ellipsised
		// to an unreadable middle-out stub at sidebar width.
		label := r.label
		if r.kind == .Frame && r.entry < u32(len(s.tree.entries)) {
			entry := &s.tree.entries[r.entry]
			num := entry.instance
			if num <= 0 do num = entry.pos + 1
			name := base_name(entry.path)
			if name == "" do name = entry.sop_uid
			label = fmt.tprintf("%d  %s", num, middle_ellipsis(name, 26))
		}
		rows[i] = oui.Outline_Row{
			label        = label,
			depth        = depth,
			has_children = r.kind == .Patient || r.kind == .Study,
			expanded     = r.expanded,
		}
	}
	return rows
}

// odu_outline_state is the caller-owned outline state (selection).
@(private)
odu_outline_state: oui.Outline_State

odu_sidebar_view :: proc(cx: ^oui.Context, win: ^oui.Window, s: ^App_State) {
	_ = win
	if !s.has_tree {
		// Same width the tree pane keeps, so the layout does not jump
		// when a scan lands.
		if oui.col(cx, {size = {odui_core.size_fixed(odu_sidebar_width_of()), oui.fill(1)},
		                align = .Center, justify = .Center,
		                bg = cx.theme.colors.surface}) {
			oui.label(cx, "检查与序列", .Muted)
		}
		return
	}
	// Keep the outline's selected row in sync with the app's selection.
	odu_outline_state.selected = s.selected_row
	rows := odu_outline_rows(s)
	if oui.col(cx, {size = {odui_core.size_fixed(odu_sidebar_width_of()), oui.fill(1)},
	                bg = cx.theme.colors.surface}) {
		// indent_dip 8 (vendor default 16): four levels at 16 ate ~64 DIP
		// of a 220 DIP pane before any text. 8 keeps the hierarchy legible.
		res := oui.outline_table(cx, rows, []oui.Table_Column{{title = "检查与序列"}}, nil, nil,
			&odu_outline_state, {indent_dip = 8})
		// Disclosure chevron: rebuild the flat rows through the same
		// toggle path for patient, study and series headers.
		if res.toggled_row >= 0 && res.toggled_row < len(s.rows) {
			odu_send(s, Msg{kind = .Toggle_Row, row = res.toggled_row})
		}
		// Double click on a frame row flips straight to that image.
		if res.double_clicked_row >= 0 && res.double_clicked_row < len(s.rows) {
			odu_send(s, Msg{kind = .Select_Row, row = res.double_clicked_row})
		} else if res.clicked_row >= 0 && res.clicked_row < len(s.rows) {
			// Single click selects/shows every row kind, frames included
			// (select_row handles .Frame via show_entry).
			odu_send(s, Msg{kind = .Select_Row, row = res.clicked_row})
		}
	}
}

// P6 shortcut actions: one per M1 chord, carried through Keymap_Binding.
// The handler is the only place these resolve, so the numbering is private.
// Odu_Shortcut_Action is distinct u32-cast: odui's Action is `distinct u32`,
// so a cast at the use site keeps the table readable.
Odu_Shortcut_Action :: enum u32 {
	Open_File,
	Open_Directory,
	Remote_Open,
	Toggle_Sidebar,
	Layout_Cycle,
	Next_Viewport,
	Toggle_Inspector,
	Invert,
	Rotate,
	Flip_H,
	Flip_V,
	Reset_Window,
	Zoom_Fit,
	Toggle_Cine,
	Clear_Measure,
	Erase_Cursor,
	Cine_Faster,
	Cine_Slower,
}

ODU_ACT_OPEN_FILE        :: oui.Action(Odu_Shortcut_Action.Open_File)
ODU_ACT_OPEN_DIRECTORY   :: oui.Action(Odu_Shortcut_Action.Open_Directory)
ODU_ACT_REMOTE_OPEN      :: oui.Action(Odu_Shortcut_Action.Remote_Open)
ODU_ACT_TOGGLE_SIDEBAR   :: oui.Action(Odu_Shortcut_Action.Toggle_Sidebar)
ODU_ACT_LAYOUT_CYCLE     :: oui.Action(Odu_Shortcut_Action.Layout_Cycle)
ODU_ACT_NEXT_VIEWPORT    :: oui.Action(Odu_Shortcut_Action.Next_Viewport)
ODU_ACT_TOGGLE_INSPECTOR :: oui.Action(Odu_Shortcut_Action.Toggle_Inspector)
ODU_ACT_INVERT           :: oui.Action(Odu_Shortcut_Action.Invert)
ODU_ACT_ROTATE           :: oui.Action(Odu_Shortcut_Action.Rotate)
ODU_ACT_FLIP_H           :: oui.Action(Odu_Shortcut_Action.Flip_H)
ODU_ACT_FLIP_V           :: oui.Action(Odu_Shortcut_Action.Flip_V)
ODU_ACT_RESET_WINDOW     :: oui.Action(Odu_Shortcut_Action.Reset_Window)
ODU_ACT_ZOOM_FIT         :: oui.Action(Odu_Shortcut_Action.Zoom_Fit)
ODU_ACT_TOGGLE_CINE      :: oui.Action(Odu_Shortcut_Action.Toggle_Cine)
ODU_ACT_CLEAR_MEASURE    :: oui.Action(Odu_Shortcut_Action.Clear_Measure)
ODU_ACT_ERASE_CURSOR     :: oui.Action(Odu_Shortcut_Action.Erase_Cursor)
ODU_ACT_CINE_FASTER      :: oui.Action(Odu_Shortcut_Action.Cine_Faster)
ODU_ACT_CINE_SLOWER      :: oui.Action(Odu_Shortcut_Action.Cine_Slower)

// odu_shortcut_handler runs on the frame's chord resolution (key_action,
// before the view builds). It maps the bound action back to the M1 Msg the
// update loop already ships. Returns true so the chord is consumed and a
// focused text field never also types it.
odu_shortcut_handler :: proc(cx: ^oui.Context, action: oui.Action) -> bool {
	_ = cx
	m: Msg
	switch action {
	case ODU_ACT_OPEN_FILE:        m = Msg{kind = .Open_Dialog}
	case ODU_ACT_OPEN_DIRECTORY:   m = Msg{kind = .Open_Directory}
	case ODU_ACT_REMOTE_OPEN:      m = Msg{kind = .Remote_Open}
	case ODU_ACT_TOGGLE_SIDEBAR:   m = Msg{kind = .Toggle_Sidebar}
	case ODU_ACT_LAYOUT_CYCLE:     m = Msg{kind = .Layout_Cycle}
	case ODU_ACT_NEXT_VIEWPORT:    m = Msg{kind = .Next_Viewport}
	case ODU_ACT_TOGGLE_INSPECTOR: m = Msg{kind = .Toggle_Inspector}
	case ODU_ACT_INVERT:           m = Msg{kind = .Invert}
	case ODU_ACT_ROTATE:           m = Msg{kind = .Rotate}
	case ODU_ACT_FLIP_H:           m = Msg{kind = .Flip_H}
	case ODU_ACT_FLIP_V:           m = Msg{kind = .Flip_V}
	case ODU_ACT_RESET_WINDOW:     m = Msg{kind = .Reset_Window}
	case ODU_ACT_ZOOM_FIT:         m = Msg{kind = .Zoom_Fit}
	case ODU_ACT_TOGGLE_CINE:      m = Msg{kind = .Toggle_Cine}
	case ODU_ACT_CLEAR_MEASURE:    m = Msg{kind = .Clear_Measure}
	case ODU_ACT_ERASE_CURSOR:     m = Msg{kind = .Erase_Under_Cursor}
	case ODU_ACT_CINE_FASTER:      m = Msg{kind = .Cine_Faster}
	case ODU_ACT_CINE_SLOWER:      m = Msg{kind = .Cine_Slower}
	case:
		return false
	}
	odu_send(g_start_ptr, m)
	return true
}

// odu_install_shortcuts binds the M1 key set (
// odu_key_to_msg) as odui shortcut bindings. forbid_bits = .Text_Input on
// the bare keys mirrors shortcuts_allowed: while a text field owns the
// keyboard the single-key actions must not fire. Ctrl chords stay reachable
// while typing, exactly like the old rule.
odu_install_shortcuts :: proc(a: ^odui_core.App) {
	text := odui_core.Key_Ctx_Bits{.Text_Input}
	odu_bind := odui_core.shortcut_bind
	odu_bind(a, 0x4F, {.Ctrl}, ODU_ACT_OPEN_FILE)               // Ctrl+O
	odu_bind(a, 0x44, {.Ctrl}, ODU_ACT_OPEN_DIRECTORY)          // Ctrl+D
	odu_bind(a, 0x54, {.Ctrl}, ODU_ACT_REMOTE_OPEN)             // Ctrl+T
	odu_bind(a, 0x53, {.Ctrl}, ODU_ACT_TOGGLE_SIDEBAR)          // Ctrl+S
	odu_bind(a, 0x4C, {.Ctrl}, ODU_ACT_LAYOUT_CYCLE)            // Ctrl+L
	odu_bind(a, 0x49, {.Ctrl}, ODU_ACT_TOGGLE_INSPECTOR)        // Ctrl+I
	odu_bind(a, 0x09, {}, ODU_ACT_NEXT_VIEWPORT, forbid_bits = text) // Tab
	odu_bind(a, 0x49, {}, ODU_ACT_INVERT, forbid_bits = text)   // I
	odu_bind(a, 0x52, {}, ODU_ACT_ROTATE, forbid_bits = text)   // R
	odu_bind(a, 0x48, {}, ODU_ACT_FLIP_H, forbid_bits = text)   // H
	odu_bind(a, 0x56, {}, ODU_ACT_FLIP_V, forbid_bits = text)   // V
	odu_bind(a, 0x30, {}, ODU_ACT_RESET_WINDOW, forbid_bits = text) // 0
	odu_bind(a, 0x46, {}, ODU_ACT_ZOOM_FIT, forbid_bits = text) // F
	odu_bind(a, 0x20, {}, ODU_ACT_TOGGLE_CINE, forbid_bits = text)  // Space
	odu_bind(a, 0x1B, {}, ODU_ACT_CLEAR_MEASURE, forbid_bits = text) // Esc
	odu_bind(a, 0x2E, {}, ODU_ACT_ERASE_CURSOR, forbid_bits = text)  // Delete
	odu_bind(a, 0x26, {}, ODU_ACT_CINE_FASTER, forbid_bits = text)   // Up
	odu_bind(a, 0x28, {}, ODU_ACT_CINE_SLOWER, forbid_bits = text)   // Down
}

// g_start_ptr mirrors g_start's address for odu_shortcut_handler, which
// runs before the view (no data param). Set in odu_app_init alongside
// odu_app_set.
@(private)
g_start_ptr: ^App_State

// odu_gesture is the root view's gesture state (P4). Main thread only —
// odui runs the view on one thread.
@(private)
odu_gesture: Vp_Gesture

// odu_remote_dialog is the P6 remote-study modal (the odui counterpart of
// modal. odui core.dialog provides the scrim, focus trap and
// Escape dismiss; the field is core.text_input, and the buttons send the
// same Remote_* Msgs. Protocol logic untouched.
odui_remote_dialog :: proc(cx: ^oui.Context, s: ^App_State) {
	if !s.remote.dialog.open {
		// Keep Remote_Close from a stale frame out of a closed dialog.
		return
	}
	d := odui_core.dialog_begin(cx, "加载远程检查", 520)
	if d.popup.id == 0 do return

	field := odui_core.text_input(cx, s.remote.dialog.link, "link", 0x7C01,
		520, "粘贴阅片链接（http://… 或 lwbsviewer://…）")
	if field.changed {
		odu_send(s, Msg{kind = .Remote_Link, text = field.buffer})
	}

	// Status lines: busy status, export progress/outcome, link error — the
	// same three the dialog shows, in the same order.
	if dialog_should_show_progress_only(s) {
		if s.remote.dialog.busy && s.remote.dialog.status != "" {
			oui.label(cx, "加载中…", .Muted)
		}
	} else if s.export.active && s.export.label != "" {
		oui.label(cx, s.export.label, .Muted)
	} else if s.export.result != "" {
		oui.label(cx, s.export.result, .Caption)
	} else if s.export.err != "" {
		oui.label(cx, s.export.err, .Caption)
	}
	if s.remote.dialog.err != "" {
		oui.label(cx, s.remote.dialog.err, .Caption)
	}

	if oui.row(cx, {gap = 8, justify = .End}) {
		// 下载 exports the loaded study; disabled until an index is in and
		// while an export runs.
		download_disabled := s.export.active || !s.has_tree || s.remote.index == nil
		if oui.button(cx, "下载", {salt = 0x7C04, disabled = download_disabled}).clicked {
			odu_send(s, Msg{kind = .Remote_Download})
		}
		if oui.button(cx, "清空", {salt = 0x7C02, variant = .Secondary}).clicked {
			odu_send(s, Msg{kind = .Remote_Clear})
		}
		if oui.button(cx, "加载", {salt = 0x7C03}).clicked {
			odu_send(s, Msg{kind = .Remote_Load})
		}
	}

	// Enter in the dialog body confirms Load when a link is present
	// (dialog_begin strips the chord and reports it here); Escape and the
	// header Close dismiss — the same chord that opened it closes it.
	if d.confirm && s.remote.dialog.link != "" && !dialog_should_show_progress_only(s) {
		odu_send(s, Msg{kind = .Remote_Load})
	}
	if d.close {
		odu_send(s, Msg{kind = .Remote_Close})
	}
	odui_core.dialog_end(cx, d)
}

// odu_pane wraps one viewport slot: vp_ext_build draws the image box; an
// unbound pane (no frame, nothing loading) shows the startup hints instead.
odu_pane :: proc(cx: ^oui.Context, win: ^oui.Window, s: ^App_State, g: ^Vp_Gesture, i: int) {
	frame := s.vframes[i]
	has_content := frame != nil && (s.status == .Ready || s.vframes[i] != nil && i == s.active_vp)
	if has_content || s.status == .Loading || s.status == .Failed {
		if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, gap = 0}) {
			vp_ext_build(cx, win, s, g, i)
			vp_hud_build(cx, s, i)
		}
		return
	}
	serif := kami_serif_font(cx)
	mono := oui.ensure_mono_font(cx)
	if oui.col(cx, {size = {oui.fill(1), oui.fill(1)}, align = .Center, justify = .Center,
	                gap = 8, bg = {0, 0, 0, 1}}) {
		oui.text(cx, "Nautilus", {
			size           = 24,
			weight         = 500,
			font_family    = serif,
			letter_spacing = 0.6,
			color          = cx.theme.colors.fg,
		})
		oui.text(cx, "本地医学影像阅片器", {
			role  = .Caption,
			color = cx.theme.colors.fg_muted,
		})
		odui_core.leaf(cx, {size_spec = {odui_core.size_fixed(1), odui_core.size_fixed(8)}})
		oui.text(cx, "Ctrl+O 打开文件  ·  Ctrl+D 打开目录", {
			role        = .Caption,
			font_family = mono,
			color       = cx.theme.colors.fg_muted,
		})
		oui.text(cx, "或将 DICOM 文件与文件夹拖入窗口", {
			role  = .Caption,
			color = cx.theme.colors.fg_muted,
		})
	}
}

// odu_send parks a Msg in the slot odu_main_step drains next frame: the odui
// loop has no Msg channel, so the view side writes here and the step side
// folds them into update.
@(private)
odu_msg_lock: sync.Mutex
@(private)
odu_msgs: [dynamic]Msg

odu_send :: proc(s: ^App_State, m: Msg) {
	_ = s
	sync.lock(&odu_msg_lock)
	append(&odu_msgs, m)
	sync.unlock(&odu_msg_lock)
}

// odu_cine_next_ms is the wall clock the armed Cine_Tick fires at (odu
// replacement for the old delay timer).
@(private)
odu_cine_next_ms: i64

// odu_main_step drives one update pass: the one-shot start_path kick, queued
// view msgs, plus the nudge tail the old command loop carried (pool results,
// inspector drag, the cine timer). It calls the same `update` proc, so every
// Msg handler stays the shipped code.
odu_main_step :: proc(s: ^App_State) {
	// First frame: kick the command-line load.
	if start_path != "" {
		sync.lock(&odu_msg_lock)
		append(&odu_msgs, Msg{kind = .Start_Initial})
		sync.unlock(&odu_msg_lock)
	}

	// Cine: keep exactly one tick in flight while playing. Arming here (not
	// at each entry point) means every way playback can start - Space, the
	// shortcut, auto-start after a scan - gets a timer, and none doubles up.
	// The tick fires on the first frame at or after the interval elapses.
	now := now_ms()
	if s.cine.playing && !s.cine.armed {
		s.cine.armed = true
		odu_cine_next_ms = now + i64(cine_interval_s(&s.cine) * 1000)
	}
	if s.cine.armed && now >= odu_cine_next_ms {
		sync.lock(&odu_msg_lock)
		append(&odu_msgs, Msg{kind = .Cine_Tick})
		sync.unlock(&odu_msg_lock)
	}

	// Pool decodes produce no Msg of their own; wake update so the finished
	// frame lands. (Painter deltas are gone: P4 gestures write the viewport
	// directly from the root view.)
	wake := pool_pending_count() > 0 || insp_drag_dirty
	sync.lock(&odu_msg_lock)
	if wake do append(&odu_msgs, Msg{kind = .Noop})
	msgs := odu_msgs
	odu_msgs = {}
	sync.unlock(&odu_msg_lock)

	for m in msgs {
		ns := update(s^, m)
		s^ = ns
	}

	// A tick consumed during the update pass cleared `armed`; re-arm now so
	// the caller always has a valid next deadline to wake the loop for.
	if s.cine.playing && !s.cine.armed {
		s.cine.armed = true
		odu_cine_next_ms = now_ms() + cine_interval_ms(&s.cine)
	}
}

// odu_picker_open is the P6 native picker slot: Open_Dialog /
// Open_Directory park a request here, and the root view drains it after
// update ran (the synchronous IFileDialog must not run inside a Msg
// handler's state copy; it also needs the window handle from the frame).
@(private)
odu_picker: Dialog_Request

// odu_drain_picker runs the odui native file dialog synchronously and
// parks the picked path: queue_dropped for
// a file, scan_slot for a folder, each with the Handle_Drop / scan wake.
// Called once per frame from the root view, after odu_main_step.
odu_drain_picker :: proc(s: ^App_State, win: ^oui.Window) {
	kind := odu_picker
	if kind == .None {
		return
	}
	odu_picker = .None
	owner := win.native_handle
	dicom_exts := []string{"dcm", "dic", "ima", "dicom"}
	all_exts := []string{"*"}
	filters := []app.File_Filter{
		{name = "DICOM files", extensions = dicom_exts},
		{name = "All files", extensions = all_exts},
	}
	switch kind {
	case .File:
		res := app.open_file_dialog({title = "打开 DICOM 文件", filters = filters, owner = owner})
		defer app.file_dialog_result_destroy(&res)
		if res.confirmed && len(res.paths) > 0 {
			queue_dropped(res.paths[0])
			odu_send(s, Msg{kind = .Handle_Drop})
		}
	case .Folder:
		res := app.open_folder_dialog({title = "打开 DICOM 目录", owner = owner})
		defer app.file_dialog_result_destroy(&res)
		if res.confirmed && len(res.paths) > 0 {
			queue_dropped_dir(res.paths[0])
			odu_send(s, Msg{kind = .Handle_Drop})
		}
	case .None:
	}
}

// ---------------------------------------------------------------------------
// --capture <png> [frames] [file]
//
// Visual verification: run the real window for `frames` frames, read the
// rendered frame back off the GPU, write it as PNG and exit. The readback
// path (odui_gpu.begin_readback) skips the swapchain for the captured frame,
// so the pixels are the ones the frame's draw produced, not a screen grab.
// Screen grabs fail on DWM/D3D11 windows and on locked sessions; this does
// not.

@(private)
cap_path: string
@(private)
cap_after := 60
@(private)
cap_frame: int
@(private)
cap_rt: odui_gpu.Readback_Target

// cap_tick runs once per frame from the root view. It arms the readback on
// the target frame and writes the PNG as soon as the flush reports done.
cap_tick :: proc(cx: ^oui.Context) {
	if cap_path == "" do return
	// The loop blocks when nothing animates, so a capture run must ask for the
	// next frame explicitly or it would stall after frame 0.
	odui_core.request_frame_in(cx, 1.0 / 60.0)
	cap_frame += 1
	if cap_frame < cap_after do return
	if cap_rt.done {
		if len(cap_rt.pixels) > 0 {
			if err := odui_base.write_png(cap_path, cap_rt.pixels,
				int(cap_rt.width), int(cap_rt.height)); err == nil {
				fmt.printf("captured %s (%dx%d) after %d frames\n",
					cap_path, cap_rt.width, cap_rt.height, cap_frame)
			} else {
				fmt.eprintfln("capture write failed: %v", err)
			}
		}
		os.exit(0)
	}
	if !cap_rt.done && len(cap_rt.pixels) == 0 {
		if gw := (^odui_gpu.GPU_Window)(cx.win.gpu_win); gw != nil {
			cap_rt.width = gw.width
			cap_rt.height = gw.height
			odui_gpu.begin_readback(&cap_rt)
		}
	}
}

main :: proc() {
	args := os.args
	defer delete(args)

	// The exe is a Windows GUI-subsystem binary so double-clicking it does not
	// open a console beside the window. A GUI process starts with no console
	// at all, so the CLI modes must attach to the parent's before printing —
	// otherwise `--self-test` would write into nothing and look like a hang.
	when ODIN_OS == .Windows {
		if cli_mode(args) do windows_attach_parent_console()
	}

	// --self-test --dir <root>: scan a directory and report the tree.
	if len(args) >= 4 && args[1] == "--self-test" && args[2] == "--dir" {
		os.exit(self_test_dir(args[3]))
	}

	if len(args) >= 2 && args[1] == "--self-test" {
		if len(args) < 3 {
			fmt.eprintln("usage: naut-viewer --self-test <file>...")
			os.exit(2)
		}
		os.exit(self_test(args[2:]))
	}

	// --load-self-test <link>: the Ctrl+T load through the app's own update
	// loop (install, pane binding, streaming, cache), no window.
	if len(args) >= 3 && args[1] == "--load-self-test" {
		os.exit(load_self_test(args[2]))
	}

	// --remote-self-test <link>: index → fetch → decode, no window.
	if len(args) >= 3 && args[1] == "--remote-self-test" {
		os.exit(remote_self_test(args[2]))
	}

	// --dump-tags <file>: print the tag table exactly as the inspector
	// shows it, so display bugs can be diffed against dcmvalues.
	if len(args) >= 3 && args[1] == "--dump-tags" {
		os.exit(dump_tags(args[2]))
	}

	// --dump-rgba <file> <out> writes the rendered RGBA8 buffer, so the
	// pixel pipeline can be diffed against pydicom frame by frame.
	if len(args) >= 4 && args[1] == "--dump-rgba" {
		os.exit(dump_rgba(args[2], args[3]))
	}

	// --capture <png> [frames] [file]: windowed visual capture, then exit.
	capture_arg := ""
	if len(args) >= 3 && args[1] == "--capture" {
		capture_arg = args[2]
		if len(args) >= 4 {
			if n, ok := strconv.parse_int(args[3]); ok do cap_after = n
		}
	}

	g_start = state_init()
	if len(args) >= 2 && !strings.has_prefix(args[1], "--") {
		// Deferred: the worker command must be dispatched by the runtime,
		// so the first frame issues it from init's state.
		start_path = fmt.aprintf("%s", args[1])
	} else if capture_arg != "" && len(args) >= 5 {
		// --capture <png> <frames> <file>: the file to load comes last.
		start_path = fmt.aprintf("%s", args[4])
	}
	cap_path = capture_arg
	defer state_destroy(&g_start)

	// P3: the odui loop owns the window now. g_start is the app state
	// (caller-owned, as odui expects); odui_root_view pumps `update` once per
	// frame through odu_main_step, so the whole Msg/update pipeline runs
	// unchanged.

	// Kami warm-charcoal theme (see kami_theme.odin).
	odu_theme := theme_odui_dark()
	app.run({
		title      = "Nautilus",
		width_dip  = 1280,
		height_dip = 800,
		theme      = &odu_theme,
		view       = odui_root_view,
		data       = &g_start,
		on_init    = odu_app_init,
	})
}

// odu_app_init latches the odui App so begin_load/begin_scan can route
// directory scans and frame decodes through odui jobs, and
// installs the P6 shortcut bindings.
odu_app_init :: proc(cx: ^odui_core.App, win: ^oui.Window, data: rawptr) {
	odu_set_window_icon(win)
	odu_app_set(cx)
	g_start_ptr = (^App_State)(data)
	odu_install_shortcuts(cx)
	cx.shortcut_handler = odu_shortcut_handler
}

// odu_set_window_icon gives the title bar (ICON_SMALL) and Alt+Tab / taskbar
// button (ICON_BIG) the exe's icon resource. odui registers its window class
// with no hIcon and never sends WM_SETICON, so without this Windows draws the
// generic default window icon even though Explorer reads the exe resource.
// Resource id 1 is assets/nautilus.rc: `1 ICON "nautilus.ico"`.
odu_set_window_icon :: proc(win: ^oui.Window) {
	hwnd := win32.HWND(win.native_handle)
	if hwnd == nil {
		return
	}
	hinst := win32.HINSTANCE(win32.GetModuleHandleW(nil))
	res := transmute(win32.LPCWSTR)(uintptr(1))
	big := win32.LoadImageW(hinst, res, win32.IMAGE_ICON,
		win32.GetSystemMetrics(win32.SM_CXICON), win32.GetSystemMetrics(win32.SM_CYICON),
		win32.LR_SHARED)
	small := win32.LoadImageW(hinst, res, win32.IMAGE_ICON,
		win32.GetSystemMetrics(win32.SM_CXSMICON), win32.GetSystemMetrics(win32.SM_CYSMICON),
		win32.LR_SHARED)
	if uintptr(big) != 0 {
		win32.SendMessageW(hwnd, win32.WM_SETICON, win32.WPARAM(1), win32.LPARAM(uintptr(big)))
	}
	if uintptr(small) != 0 {
		win32.SendMessageW(hwnd, win32.WM_SETICON, win32.WPARAM(0), win32.LPARAM(uintptr(small)))
	}
}

// g_start is the initial state; `App.init` is a bare proc so the state
// cannot be a local captured by a closure.
@(private)
g_start: App_State

// start_path is consumed once by update to kick the initial load.
@(private)
start_path: string
// that prints a result and exits, rather than opening the viewer.
cli_mode :: proc(args: []string) -> bool {
	if len(args) < 2 do return false
	switch args[1] {
	case "--self-test", "--load-self-test", "--remote-self-test",
	     "--dump-tags", "--dump-rgba", "--capture":
		return true
	}
	return false
}

when ODIN_OS == .Windows {
	// windows_attach_parent_console gives a GUI-subsystem process a stdout.
	// ATTACH_PARENT_PROCESS (DWORD -1) borrows the console of whatever
	// launched us (cmd, PowerShell, an IDE); if there is none — Explorer, a
	// shortcut — there is nothing to attach to and the call fails harmlessly.
	windows_attach_parent_console :: proc() {
		win32.AttachConsole(transmute(win32.DWORD)u32(0xFFFFFFFF))
	}
}
