package nautilus

// Nautilus — 本地 DICOM 阅片器.
//
// `--self-test <file>...` runs the real open → decode → LUT → RGBA path
// headlessly and exits; otherwise the Skald window starts.

import "core:fmt"
import "core:os"
import "core:c"
import win32 "core:sys/windows"
import "core:strings"
import rl "../vendor/skald"
import sdl3 "vendor:sdl3"
import d "../vendor/dicom"

view :: proc(s: App_State, ctx: ^rl.Ctx(Msg)) -> rl.View {
	th := ctx.theme

	// Publish focus state for `handle_key`, which runs outside the view and
	// has no ctx to ask. One frame of lag: the field registers its widget
	// kind while building, which happens after this assignment.
	app_typing          = rl.is_typing(ctx)
	app_dialog_open     = s.remote.dialog.open
	app_dialog_has_link = s.remote.dialog.link != ""

	// While the modal is up only the dialog may see input. Skald stamps the
	// modal rect during RENDER, so widgets built earlier in this frame
	// (the series list, the toolbar) still hit-test a press on the frame the
	// dialog opens — clicking the field also selected a thumbnail behind it.
	// Build every pane against a stripped snapshot instead.
	real_input := ctx.input
	modal_input := real_input^
	if s.remote.dialog.open {
		modal_input.mouse_pressed = {}
		modal_input.mouse_pressed_raw = {}
		modal_input.mouse_released = {}
		modal_input.mouse_buttons = {}
		modal_input.scroll = {}
		modal_input.keys_pressed = {}
		modal_input.keys_released = {}
		modal_input.text = ""
		ctx.input = &modal_input
	}

	// One-shot: a path from the command line loads on the first frame.
	// Done here (not in update) because update cannot start a thread
	// without a Command, and the frame that owns `start_path`.
	if start_path != "" {
		rl.send(ctx, Msg{kind = .Start_Initial})
	}

	// Run a parked picker. The modal common dialog blocks this frame, so
	// it must happen here where the window handle is reachable; the
	// result is stashed and picked up by update on the next frame.
	switch dialog_request {
	case .File:
		dialog_request = .None
		if path := modern_open_file(ctx.window.window); path != "" {
			queue_dropped(path)
			delete(path)
			// Same reason as a real drop: update only runs on a Msg, so
			// without this the parked path waits for someone else's
			// message and the picker looks like it did nothing.
			rl.send(ctx, Msg{kind = .Handle_Drop})
		}
	case .Folder:
		dialog_request = .None
		if path := modern_open_folder(ctx.window.window); path != "" {
			queue_dropped_dir(path)
			delete(path)
			rl.send(ctx, Msg{kind = .Handle_Drop})
		}
	case .None:
	}

	// Dropped files: ctx.input owns a temp slice, so copy the first path
	// out before returning.
	if len(ctx.input.dropped_files) > 0 {
		// Park the path, then wake update: without a Msg it never runs,
		// so the drop would sit in the slot forever.
		queue_dropped(ctx.input.dropped_files[0])
		rl.send(ctx, Msg{kind = .Handle_Drop})
	}

	ensure_cjk_font(ctx.renderer)
	// Derive the adaptive UI scale from the live window once, before any
	// pane is built this frame.
	apply_ui_scale(ctx.theme, ctx.window.platform.size_logical[1])

	// Each panel and each Quad row must claim its share with flex:
	// intrinsic-sized children leave the row's claimed space unused (the
	// canvases would sit at their minimum size instead of filling).
	c0 := rl.flex(1, vp_canvas(ctx, s, 0))
	grid := c0
	if s.layout == .Two {
		grid = rl.row(c0, rl.flex(1, vp_canvas(ctx, s, 1)),
			width = 0, height = 0, cross_align = .Stretch)
	} else if s.layout == .Quad {
		grid = rl.col(
			rl.flex(1, rl.row(c0, rl.flex(1, vp_canvas(ctx, s, 1)),
				width = 0, height = 0, cross_align = .Stretch)),
			rl.flex(1, rl.row(rl.flex(1, vp_canvas(ctx, s, 2)), rl.flex(1, vp_canvas(ctx, s, 3)),
				width = 0, height = 0, cross_align = .Stretch)),
			width = 0, height = 0, cross_align = .Stretch,
		)
	}

	// Pool results arrive asynchronously and do not create Msgs, so a
	// frame with a finished decode must wake `update` itself or the image
	// never lands.
	if pool_pending_count() > 0 {
		rl.send(ctx, Msg{kind = .Pool_Drained})
	}

	// The remote transport only moves when `update` runs, and its non-blocking
	// socket produces no Msg of its own. Wake update while there is work
	// left — an index in flight, queued frames, or bytes still to step — or
	// the dialog's Load and the frame stream both stall after the first
	// event (the app repaints every frame, so this is one cheap poll/frame).
	if remote_needs_poll(s) || export_running(s) {
		rl.send(ctx, Msg{kind = .Remote_Poll})
	}

	// Pointer drags are the same story: the painter records what the
	// gesture did into `pending_delta`, but a drag produces no Msg of its
	// own, and `update` is the only place that folds the delta into real
	// state. Wake it so W/L / pan / zoom land the next frame.
	if pending_delta.active || insp_drag_dirty {
		rl.send(ctx, Msg{kind = .Noop})
	}

	// Panel routing: the painters stamp which panel the pointer is over
	// (and last pressed); view owns the Msg channel. A press activates
	// that panel, and the wheel pages the hovered panel's own series.
	if vp_pressed >= 0 {
		rl.send(ctx, Msg{kind = .Set_Active_Vp, vp = vp_pressed})
		vp_pressed = -1
	}
	// Plain wheel pages the hovered pane; Ctrl+wheel zooms (the painter
	// folds that into a zoom delta), so keep the two gestures apart.
	if ctx.input.scroll.y != 0 && vp_hover >= 0 && .Ctrl not_in ctx.input.modifiers {
		dir := ctx.input.scroll.y < 0 ? Msg_Kind.Page_Next : Msg_Kind.Page_Prev
		rl.send(ctx, Msg{kind = dir, vp = vp_hover})
		rl.send(ctx, Msg{kind = .Set_Active_Vp, vp = vp_hover})
	}
	vp_hover = -1 // painters re-stamp it during this frame's draw
	vp_cursor_valid = false // likewise: only valid while the pointer is inside

	viewport := rl.flex(1, grid)

	// Root stack must span the whole window: `width`/`height` 0 means
	// "intrinsic", which collapses to the canvas's min size.
	panels: [dynamic]rl.View
	if s.sidebar_open {
		append(&panels, sidebar(ctx, s))
	}
	append(&panels, viewport)
	if s.inspector.open {
		append(&panels, inspector_divider(ctx, s))
	}
	if s.inspector.open {
		append(&panels, inspector(ctx, s))
	}
	body := rl.row(..panels[:],
		width = 0,
		height = 0,
		cross_align = .Stretch,
		// Panes sit nearly flush: the image is the subject, the chrome is
		// not. A hairline gap keeps the dark surfaces readable as panes.
		spacing = scl(3),
	)
	// The canvas only requests its resize cursor while the pointer sits
	// inside its 8 px rect; a drag necessarily leaves that rect, so the
	// cursor snapped back mid-gesture. While the divider drag is live the
	// request is re-issued here, after the panes were built, so it wins
	// the "last call in the view walk" rule.
	if insp_drag.active {
		rl.cursor_request(ctx, .EW_Resize)
	}

	toolbar_state := s // params are not addressable; topbar wants a pointer

	// The remote dialog is the root stack's last child: `dialog` renders as a
	// modal overlay, and wrapping the whole layout in another column
	// collapsed it (the outer column has no fill rule to inherit).
	top := topbar(ctx, &toolbar_state)
	mid := rl.flex(1, body)
	bot := status_bar(ctx, s)
	ctx.input = real_input

	return rl.col(
		top,
		mid,
		bot,
		remote_dialog_view(ctx, &toolbar_state,
			Msg{kind = .Remote_Load}, Msg{kind = .Remote_Clear},
			Msg{kind = .Remote_Download}),
		width = 0,
		height = 0,
		padding = 0,
		cross_align = .Stretch,
	)
}

// vp_canvas builds one viewport panel of the layout grid. Every
// viewport shows the loaded frame with its own transform state; the
// active one is flagged so the painter can outline it.
vp_canvas :: proc(ctx: ^rl.Ctx(Msg), s: App_State, i: int) -> rl.View {
	payload := new(Viewport_Payload, context.temp_allocator)
	payload^ = Viewport_Payload{
		state = View_State{
			status = s.status,
			path = s.path,
			vp = s.viewports[i],
			frame = s.vframes[i],
			index = i,
			active = i == s.active_vp,
			has_tree = s.has_tree,
			tool = s.tool,
		},
		input = viewport_input(ctx.input^, s.remote.dialog.open),
		theme = ctx.theme,
	}
	return rl.canvas(ctx, payload, paint_viewport, min_w = 160, min_h = 120)
}

// status_bar is the bottom diagnostic line: path, geometry, W/L, probe.
status_bar :: proc(ctx: ^rl.Ctx(Msg), s: App_State) -> rl.View {
	th := ctx.theme
	snap := new(App_State, context.temp_allocator)
	snap^ = s
	text := describe_state(snap)
	if text == "" && s.status_text != "" do text = s.status_text
	// Engine readout replaces the plain description once a frame is up:
	// it carries the cache hit rate the spec's R-3 alarm watches.
	if s.status == .Ready {
		text = status_telemetry(snap)
		if status_telemetry_low_hit(snap) {
			text = fmt.tprintf("%s  ·  缓存偏低", text)
		}
	}
	// A remote study names itself in the bar while its frames stream in.
	if line := remote_status_line(snap); line != "" {
		text = line
	}
	// An export outlives the dialog that started it: the dialog closes the
	// moment the index installs, so without this the download had no visible
	// progress anywhere. It takes the bar over because it is the one thing
	// the user just asked for and may wait minutes on.
	if line := status_bar_export_line(snap); line != "" {
		text = line
	}

	// An armed tool is a mode: say so, or the next left drag silently
	// measures instead of adjusting the window.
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
	return rl.col(
		rl.text(text, th.color.fg_muted, th.font.size_sm),
		// Shallow bar: a couple of pixels of breathing room, not a band.
		padding = scl(4),
	)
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
			fmt.eprintln("usage: nautilus-viewer --self-test <file>...")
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

	g_start = state_init()
	g_start.inspector.open = true
	if len(args) >= 2 && !strings.has_prefix(args[1], "--") {
		// Deferred: the worker command must be dispatched by the runtime,
		// so the first frame issues it from init's state.
		start_path = fmt.aprintf("%s", args[1])
	}
	defer state_destroy(&g_start)

	// SDL swallows the click that activates an unfocused window unless
	// this hint is set: the first click on any toolbar button (or the
	// canvas) would otherwise only bring the window forward, which read
	// as "the buttons do nothing".
	sdl3.SetHint(sdl3.HINT_MOUSE_FOCUS_CLICKTHROUGH, "1")

	// Skald renders through Vulkan. With no device its renderer_init returns
	// false, run() returns, and the process exits — no window, no message.
	// As a GUI-subsystem binary there is no console to carry Skald's own
	// stderr line either, so the user sees a double-click that does nothing.
	// Ask first, and say why.
	if res := gpu_probe(); res != .Ok {
		when ODIN_OS == .Windows {
			windows_show_fatal("Nautilus 无法启动", gpu_failure_message(res))
		} else {
			fmt.eprintfln("%s", gpu_failure_message(res))
		}
		os.exit(1)
	}

	rl.run(rl.App(App_State, Msg){
		title         = "Nautilus",
		size          = {1280, 800},
		theme         = rl.theme_dark(),
		always_redraw = true, // the probe and W/L drag are per-frame
		init          = proc() -> App_State { return g_start },
		update        = update,
		view          = view,
		on_key        = handle_key,
		// The window icon. Skald hands over the live window before the
		// render loop starts, which is the one moment SDL_SetWindowIcon can
		// run without racing a swapchain.
		on_window_open = proc(w: ^rl.Window) {
			rgba, ok := app_icon_rgba()
			if !ok do return
			defer delete(rgba)
			surface := sdl3.CreateSurfaceFrom(
				c.int(APP_ICON_SIZE), c.int(APP_ICON_SIZE),
				.RGBA32, raw_data(rgba), c.int(APP_ICON_SIZE * 4))
			if surface == nil do return
			defer sdl3.DestroySurface(surface)
			sdl3.SetWindowIcon(w.handle, surface)
		},
	})
}

// g_start is the initial state; `App.init` is a bare proc so the state
// cannot be a local captured by a closure.
@(private)
g_start: App_State

// start_path is consumed once by update to kick the initial load.
@(private)
start_path: string

// handle_key maps the M1 shortcut set. Ctrl+O is the dialog; the rest are
// bare letters so they cannot collide with a modifier chord.
handle_key :: proc(ev: rl.Key_Event) -> Msg {
	if !ev.pressed do return Msg{kind = .Noop}
	if app_dialog_open {
		// Ctrl+T toggles the modal shut: the same chord that opened it
		// dismisses it (spec §4), without touching a loaded study.
		if ev.key == .T && .Ctrl in ev.mods {
			return Msg{kind = .Remote_Close}
		}
		if kind, ok := dialog_shortcut(ev.key, app_dialog_has_link); ok {
			return Msg{kind = kind}
		}
		return Msg{kind = .Noop}
	}
	// A focused text field owns the keyboard: bare letters, arrows, Space,
	// Delete and Escape must edit the field instead of driving the viewer.
	// `app_typing` is published by `view` because this handler has no ctx.
	if !shortcuts_allowed(app_typing, ev.mods) do return Msg{kind = .Noop}
	#partial switch ev.key {
	case .O: if .Ctrl in ev.mods do return Msg{kind = .Open_Dialog}
	case .I:
		if .Ctrl in ev.mods do return Msg{kind = .Toggle_Inspector}
		if ev.mods == {} do return Msg{kind = .Invert}
	case .R: if ev.mods == {} do return Msg{kind = .Rotate}
	case .H: if ev.mods == {} do return Msg{kind = .Flip_H}
	case .V: if ev.mods == {} do return Msg{kind = .Flip_V}
	case .N0: if ev.mods == {} do return Msg{kind = .Reset_Window}
	case .F: if ev.mods == {} do return Msg{kind = .Zoom_Fit}
	case .D: if .Ctrl in ev.mods do return Msg{kind = .Open_Directory}
	case .T: if .Ctrl in ev.mods do return Msg{kind = .Remote_Open}
	case .S: if .Ctrl in ev.mods do return Msg{kind = .Toggle_Sidebar}
	case .L: if .Ctrl in ev.mods do return Msg{kind = .Layout_Cycle}
	case .Tab: if ev.mods == {} do return Msg{kind = .Next_Viewport}
	case .Space: if ev.mods == {} do return Msg{kind = .Toggle_Cine}
	case .Escape: if ev.mods == {} do return Msg{kind = .Clear_Measure}
	case .Delete: if ev.mods == {} do return Msg{kind = .Erase_Under_Cursor}
	case .Up: if ev.mods == {} do return Msg{kind = .Cine_Faster}
	case .Down: if ev.mods == {} do return Msg{kind = .Cine_Slower}
	case:
	}
	return Msg{kind = .Noop}
}


// cjk_ttf holds the system CJK font bytes. Skald's bundled Inter has no
// Han glyphs, so Chinese labels (面板标题, 帧) render as tofu without a
// fallback. The bytes must outlive the renderer, so they are kept here
// rather than in a frame arena.
@(private)
cjk_ttf: []byte
@(private)
cjk_ready: bool

ensure_cjk_font :: proc(renderer: ^rl.Renderer) {
	if cjk_ready || renderer == nil do return
	cjk_ready = true

	// simhei.ttf first: msyh.ttc is a collection whose face 0 has no Han
	// glyphs, and AddFontMem cannot select a face index. The same rule
	// orders the macOS candidates: single-face Arial Unicode before the
	// .ttc system fonts (Hiragino Sans GB / STHeiti), whose face 0 also
	// cannot be selected.
	for path in ([]string{
		"C:/Windows/Fonts/simhei.ttf",
		"C:/Windows/Fonts/msyh.ttc",
		"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
		"/System/Library/Fonts/Hiragino Sans GB.ttc",
		"/System/Library/Fonts/STHeiti Light.ttc",
	}) {
		data, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil do continue
		cjk_ttf = data
		font := rl.font_load(renderer, "cjk", data)
		if font == 0 do continue
		rl.font_add_fallback(renderer, rl.font_default(renderer), font)
		fmt.eprintfln("cjk: loaded %s", path)
		return
	}
}

// cli_mode reports whether the invocation is one of the console modes: a run
// that prints a result and exits, rather than opening the viewer.
cli_mode :: proc(args: []string) -> bool {
	if len(args) < 2 do return false
	switch args[1] {
	case "--self-test", "--load-self-test", "--remote-self-test",
	     "--dump-tags", "--dump-rgba":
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
