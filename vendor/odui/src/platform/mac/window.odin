package mac

import "base:runtime"
import "core:sync"

import CG  "core:sys/darwin/CoreGraphics"
import CF  "core:sys/darwin/CoreFoundation"
import NS  "vendor:darwin/AppKit"

import odui_base "odui:base"
import odui_platform "odui:platform"

// §8 T1.2/T1.3 macOS mirror of the Win32 window shell: an NSWindow whose
// content view hosts the render layer, plus the pump-based three-state event
// loop (D16). The pump only accumulates input into `pending_input`; it never
// builds UI and never touches a frame arena, so the §2.1.3 ordering rule holds
// by construction.

// Re-exports the portable contract so callers read naturally.
Window_Options :: odui_platform.Window_Options
Window_State :: odui_platform.Window_State
Pump_Result :: odui_platform.Pump_Result

// Every live window is reachable from its NSWindow through this registry: the
// delegate callbacks are plain function pointers with no closure support.
window_registry: map[rawptr]^Window_State
window_registry_mu: sync.Mutex

@(private)
g_delegate_registered: bool

@(private)
g_window_delegate: rawptr

@(private)
registry_lookup :: proc(ns_window: rawptr) -> ^Window_State {
	sync.mutex_lock(&window_registry_mu)
	st := window_registry[ns_window]
	sync.mutex_unlock(&window_registry_mu)
	return st
}

window_state_for_nswindow :: proc(ns_window: rawptr) -> ^Window_State {
	if ns_window == nil {
		return nil
	}
	return registry_lookup(ns_window)
}

// create_window makes a titled, closable, resizable NSWindow sized in DIPs
// (points), hosts the (future) render layer in its content view, wires a
// window delegate for close/resize/DPI notifications and shows it.
create_window :: proc(opts: Window_Options) -> (state: ^Window_State, err: i32) {
	if !app_init() {
		return nil, 1
	}

	style: NS.WindowStyleMask = {.Titled, .Closable, .Resizable}
	rect := NS.Rect{
		origin = {200, 200},
		size   = {f64(max(opts.width_dip, opts.min_width_dip)), f64(max(opts.height_dip, opts.min_height_dip))},
	}
	window := NS.Window.alloc()->initWithContentRect(rect, style, .Buffered, false)
	if window == nil {
		return nil, 2
	}
	if opts.title != "" {
		title := NS.String.alloc()->initWithOdinString(opts.title)
		window->setTitle(title)
		title->release()
	}

	st := new(Window_State)
	st^ = {}
	st.ns_window = rawptr(window)
	st.min_width_dip = opts.min_width_dip
	st.min_height_dip = opts.min_height_dip
	st.csd = opts.csd
	if opts.min_width_dip > 0 || opts.min_height_dip > 0 {
		window->setContentMinSize(NS.Size{
			width  = f64(max(opts.min_width_dip, 1)),
			height = f64(max(opts.min_height_dip, 1)),
		})
	}
	// §6/D5: the content view is the NSTextInputClient. AppKit routes IME
	// composition to the window's first responder, so the view must be the
	// contentView (and first responder) before any text field can be edited.
	content := window->contentView()
	view := ime_view_create(content->frame(), st)
	if view != nil {
		window->setContentView(view)
		st.ns_view = rawptr(view)
		view->release() // contentView holds it; we own only the +1 from creation
	} else {
		st.ns_view = rawptr(content)
	}
	view = (^NS.View)(st.ns_view)
	view->setWantsLayer(true)

	scale := window->backingScaleFactor()
	st.dpi_scale = f32(scale)
	st.dpi = u32(f32(scale) * 96.0 + 0.5)
	frame := view->frame()
	st.physical_size = {
		i32(f32(frame.size.width) * st.dpi_scale + 0.5),
		i32(f32(frame.size.height) * st.dpi_scale + 0.5),
	}

	sync.mutex_lock(&window_registry_mu)
	window_registry[rawptr(window)] = st
	sync.mutex_unlock(&window_registry_mu)

	// The delegate CLASS registers once; every window gets the same delegate
	// object. The old guard skipped setDelegate for every window after the
	// first, so a torn-out pane's close never fired windowWillClose and its
	// should_close stayed false (the merge never ran).
	if !g_delegate_registered {
		template: NS.WindowDelegateTemplate
		template.windowWillClose = mac_window_will_close
		template.windowDidResize = mac_window_did_resize
		template.windowDidChangeBackingProperties = mac_window_did_change_backing
		delegate := NS.window_delegate_register_and_alloc(template, "ODUIWindowDelegate", nil)
		if delegate != nil {
			g_window_delegate = rawptr(delegate)
			g_delegate_registered = true
		}
	}
	if g_window_delegate != nil {
		window->setDelegate((^NS.WindowDelegate)(g_window_delegate))
	}

	// We own the +1 from alloc/init and release it in destroy_window. AppKit's
	// default releasedWhenClosed=YES frees the window on a user close
	// (performClose), so a second release here would msgSend a zombie.
	window->setReleasedWhenClosed(false)
	window->makeKeyAndOrderFront(nil)
	NS.App->activateIgnoringOtherApps(true)
	// Input methods only activate for a first responder that accepts text
	// input; without this the IME never sees keyDown (no composition).
	_ = window->makeFirstResponder((^NS.Responder)(view))
	return st, 0
}

destroy_window :: proc(st: ^Window_State) {
	if st == nil {
		return
	}
	window := (^NS.Window)(st.ns_window)
	sync.mutex_lock(&window_registry_mu)
	delete_key(&window_registry, rawptr(window))
	sync.mutex_unlock(&window_registry_mu)

	// Drain the queue while every window it references is still alive: AppKit
	// dispatches stale events to freed NSWindows otherwise (zombie objc_msgSend).
	// Events for OTHER live windows are routed through their own registry state.
	mode := NS.AT("kCFRunLoopDefaultMode")
	for {
		ev := NS.App->nextEventMatchingMask(NS.EventMaskAny, NS.Date.distantPast(), mode, true)
		if ev == nil {
			break
		}
		// Drop everything but app-level events. The window this destroy
		// targets is already out of the registry; routing to other windows
		// here re-entered AppKit with a mix of stale/valid refs and trapped.
		if ev->window() == nil {
			NS.App->sendEvent(ev)
		}
	}
	// We own the +1 from alloc/init (releasedWhenClosed=false keeps AppKit
	// from freeing it on a user close), so release it here. Events for this
	// window were drained above while it was still alive.
	window->orderOut(nil)
	ime_view_destroy((^NS.View)(st.ns_view))
	window->release()
	st.ns_window = nil
	st.ns_view = nil
	if st.last_mouse_down != nil {
		((^NS.Event)(st.last_mouse_down))->release()
		st.last_mouse_down = nil
	}
	odui_platform.drag_out_pending_clear(&st.drag_out_pending)
	if len(st.long_text) > 0 {
		delete(st.long_text)
	}
	free(st)
}

// client_rect_px returns the content view's size in physical pixels (§2.5).
client_rect_px :: proc(st: ^Window_State) -> [2]i32 {
	if st == nil || st.ns_view == nil {
		return {0, 0}
	}
	view := (^NS.View)(st.ns_view)
	frame := view->frame()
	window := (^NS.Window)(st.ns_window)
	scale := f32(window->backingScaleFactor())
	return {
		i32(f32(frame.size.width) * scale + 0.5),
		i32(f32(frame.size.height) * scale + 0.5),
	}
}

// ---------------------------------------------------------------- pump

// pump_messages drains all pending events, translating ours into
// pending_input and forwarding everything through sendEvent so standard
// AppKit behavior (window dragging, live resize) keeps working.
pump_messages :: proc(st: ^Window_State) -> Pump_Result {
	dispatched := false
	for {
		ev := NS.App->nextEventMatchingMask(NS.EventMaskAny, NS.Date.distantPast(), NS.AT("kCFRunLoopDefaultMode"), true)
		if ev == nil {
			break
		}
		translate_event(st, ev)
		NS.App->sendEvent(ev)
		dispatched = true
	}
	synthesize_outside_release(st)
	ime_sync_pending(st)
	if st.should_close {
		return .ShouldQuit
	}
	if dispatched || st.resized || st.dpi_changed || st.keep_alive_tick {
		return .Messages
	}
	return .Idle
}

// pump_wait blocks until input, a wake event, or `timeout_ms` elapses. The
// block happens inside nextEventMatchingMask on the main runloop: input
// events and the wake CFRunLoopSource both wake it (§8 Gate 1.1: idle must
// cost ~0 CPU — nothing polls here).
pump_wait :: proc(st: ^Window_State, wake_event: rawptr, timeout_ms: u32) -> Pump_Result {
	NS.scoped_autoreleasepool()
	date: ^NS.Date
	if timeout_ms > 0 {
		date = NS.Date.dateWithTimeIntervalSinceNow(NS.TimeInterval(f64(timeout_ms) / 1000.0))
	} else {
		date = NS.Date.distantFuture()
	}
	// inMode must be a real NSString: passing nil traps in CFEqual.
	ev := NS.App->nextEventMatchingMask(NS.EventMaskAny, date, NS.AT("kCFRunLoopDefaultMode"), true)
	synthesize_outside_release(st)
	ime_sync_pending(st)
	woken := wake_event_take(wake_event)
	if woken {
		return .Wake
	}
	if ev != nil {
		translate_event(st, ev)
		NS.App->sendEvent(ev)
	}
	if st.should_close {
		return .ShouldQuit
	}
	return .Messages
}

// synthesize_outside_release is macOS' SetCapture equivalent (§8 T1.3): with no
// capture, a LeftMouseUp outside the window never arrives as an event. While
// st.dragging, the pump polls the physical button state; when Left is really
// up, it injects the release at the global cursor position so the drag gesture
// (dock tear) completes exactly like the Win32 captured path.
outside_release_pos :: proc(loc, frame_origin: CG.Point, scale: f32, view_height_pt: f32) -> [2]f32 {
	return mouse_pos_px(loc.x - frame_origin.x, loc.y - frame_origin.y, scale, view_height_pt)
}

synthesize_outside_release :: proc(st: ^Window_State) {
	if st == nil || !st.dragging || st.ns_window == nil {
		return
	}
	if NS.Event.pressedMouseButtons() & 1 != 0 {
		return // Left is still physically held.
	}
	window := (^NS.Window)(st.ns_window)
	loc := NS.Event.mouseLocation()
	frame := window->frame()
	scale := f32(window->backingScaleFactor())
	view_height_pt := f32(st.physical_size[1]) / scale
	pos := outside_release_pos(loc, frame.origin, scale, view_height_pt)
	odui_base.input_mouse_event(&st.pending_input, {pos = pos, button = .Left, down = false})
	st.dragging = false
}

// ---------------------------------------------------------------- events

// D12: ⌘ Command maps to .Ctrl (app shortcuts feel native), ⌃ Control maps to
// .Super, ⌥ Option to .Alt. Mouse events carry the same mapping as key chords.
translate_mods :: proc(flags: NS.EventModifierFlags) -> odui_base.Key_Mods {
	mods: odui_base.Key_Mods
	if .Command in flags { mods += {.Ctrl} }
	if .Shift   in flags { mods += {.Shift} }
	if .Option  in flags { mods += {.Alt} }
	if .Control in flags { mods += {.Super} }
	return mods
}

translate_key :: proc(ev: ^NS.Event) -> odui_base.Key_Chord {
	chord: odui_base.Key_Chord
	chord.vk_code = carbon_vk_code(u16(ev->keyCode()))
	chord.repeat = ev->isARepeat()
	chord.mods = translate_mods(ev->modifierFlags())
	return chord
}

// translate_event accumulates one NSEvent into pending_input with the same
// semantics as the Win32 wnd_proc path.
translate_event :: proc(st: ^Window_State, ev: ^NS.Event) {
	window := (^NS.Window)(st.ns_window)
	scale := f32(window->backingScaleFactor())
	loc := ev->locationInWindow()
	// §3.3 hit geometry is top-down physical px; AppKit hands us bottom-up
	// points. Flip Y through the content view's height or every click lands
	// mirrored (no drag, no tear, no hit-testing).
	view_height_pt := f32(st.physical_size[1]) / scale
	pos := mouse_pos_px(loc.x, loc.y, scale, view_height_pt)


	#partial switch ev->type() {
	case .MouseMoved, .LeftMouseDragged, .RightMouseDragged, .OtherMouseDragged:
		odui_base.input_mouse_move(&st.pending_input, pos)
		st.last_mouse = pos
	case .LeftMouseDown, .LeftMouseUp:
		odui_base.input_mouse_event(&st.pending_input, {
			pos    = pos,
			button = .Left,
			down   = ev->type() == .LeftMouseDown,
			mods   = translate_mods(ev->modifierFlags()),
		})
		if ev->type() == .LeftMouseDown {
			st.dragging = true
			if st.last_mouse_down != nil {
				((^NS.Event)(st.last_mouse_down))->release()
			}
			ev->retain()
			st.last_mouse_down = rawptr(ev)
		} else {
			st.dragging = false
		}
	case .RightMouseDown, .RightMouseUp:
		odui_base.input_mouse_event(&st.pending_input, {
			pos    = pos,
			button = .Right,
			down   = ev->type() == .RightMouseDown,
			mods   = translate_mods(ev->modifierFlags()),
		})
	case .OtherMouseDown, .OtherMouseUp:
		odui_base.input_mouse_event(&st.pending_input, {
			pos    = pos,
			button = .Middle,
			down   = ev->type() == .OtherMouseDown,
			mods   = translate_mods(ev->modifierFlags()),
		})
	case .ScrollWheel:
		// Win32 ratio: one notch = ±40 units (§3.3). macOS deltas are
		// line/notch-ish, so scale to match.
		dx := f32(ev->scrollingDeltaX()) * 40.0
		dy := f32(ev->scrollingDeltaY()) * 40.0
		odui_base.input_scroll(&st.pending_input, {dx, dy})
	case .KeyDown:
		// Text and IME composition arrive exclusively through the
		// NSTextInputClient callbacks during sendEvent below. While a
		// composition is live the input method also owns editing keys; feeding
		// Backspace/arrows to core as well would re-apply the edit (Backspace
		// would delete committed text). F12/Escape still pass through.
		chord := translate_key(ev)
		if ime_chord_passthrough(st, chord) {
			odui_base.input_key_chord(&st.pending_input, chord)
		}
	case .FlagsChanged, .KeyUp:
		// Modifier changes need no chord; keyup is not a Win32 chord either.
		_ = ev
	case:
		// AppKitDefined/SystemDefined (window moves, resize live-tracking,
		// menu) are already forwarded through sendEvent above.
		_ = ev
	}
}

// ---------------------------------------------------------------- delegate

@(private)
mac_window_will_close :: proc(notification: ^NS.Notification) {
	st := registry_lookup(rawptr(notification->object()))
	if st != nil {
		st.should_close = true
	}
}

@(private)
mac_window_did_resize :: proc(notification: ^NS.Notification) {
	st := registry_lookup(rawptr(notification->object()))
	if st != nil {
		st.resized = true
		st.physical_size = client_rect_px(st)
	}
}

@(private)
mac_window_did_change_backing :: proc(notification: ^NS.Notification) {
	st := registry_lookup(rawptr(notification->object()))
	if st != nil {
		window := (^NS.Window)(st.ns_window)
		scale := f32(window->backingScaleFactor())
		st.dpi = u32(scale * 96.0 + 0.5)
		st.dpi_scale = scale
		st.dpi_changed = true
		st.physical_size = client_rect_px(st)
	}
}

// §12 (M9): apply_cursor takes odui_core.Cursor_Shape as a u8. Values 0..8
// are the original shapes; 9..16 add column/row/e resize, copy, alias,
// contextual menu, vertical text and hidden cursor.
apply_cursor :: proc(shape: u8) {
	if shape == 16 {
		NS.Cursor.hide()
		return
	}
	NS.Cursor.unhide()
	cur: ^NS.Cursor
	switch shape {
	case 1, 15:
		cur = NS.Cursor.IBeamCursor()
	case 2:
		cur = NS.Cursor.pointingHandCursor()
	case 12:
		cur = NS.Cursor.dragCopyCursor()
	case 13:
		cur = NS.Cursor.dragLinkCursor()
	case 14:
		cur = NS.Cursor.contextualMenuCursor()
	case 3, 9, 11:
		cur = NS.Cursor.resizeLeftRightCursor()
	case 4, 10:
		cur = NS.Cursor.resizeUpDownCursor()
	case 5, 6:
		cur = NS.Cursor.crosshairCursor()
	case 7, 8:
		cur = NS.Cursor.operationNotAllowedCursor()
	case:
		cur = NS.Cursor.arrowCursor()
	}
	if cur != nil {
		cur->set()
	}
}
