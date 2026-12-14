package win32

import "base:runtime"
import win "core:sys/windows"

import odui_base "odui:base"
import odui_platform "odui:platform"

// §8 T1.2/T1.3: Win32 per-monitor-DPI-v2 borderless CSD window shell plus the
// three-state event pump. The pump only accumulates input into
// `pending_input`; it never builds UI and never touches a frame arena, so the
// §2.1.3 ordering rule ("no platform writes before temp_begin") holds by
// construction.

// Re-exports the portable contract so the body keeps reading naturally.
Window_Options :: odui_platform.Window_Options
Window_State :: odui_platform.Window_State
Pump_Result :: odui_platform.Pump_Result
append_char :: odui_platform.append_char
utf8_encode :: odui_platform.utf8_encode




WM_INPUT :: win.UINT(0x00FF)
WM_DROPFILES :: win.UINT(0x0233)
WM_DPICHANGED :: win.UINT(0x02E0)
WM_IME_STARTCOMPOSITION :: win.UINT(0x010D)
WM_IME_ENDCOMPOSITION :: win.UINT(0x010E)
WM_IME_COMPOSITION :: win.UINT(0x010F)
WM_IME_CHAR :: win.UINT(0x0286)
WM_IME_SETCONTEXT :: win.UINT(0x0281)
WM_NCCALCSIZE :: win.UINT(0x0083)
WM_NCHITTEST :: win.UINT(0x0084)
WM_GETMINMAXINFO :: win.UINT(0x0024)
WM_SETTINGCHANGE :: win.UINT(0x001A)
WM_APP_WAKE :: win.UINT(0x8001)
WM_APP_DIRTY :: win.UINT(0x8002)

SPI_GETWHEELSCROLLLINES :: win.UINT(0x0068)
MK_SHIFT :: u32(0x0004)
WHEEL_DELTA :: f32(120.0)
WHEEL_LINE_DIP :: f32(33.0) // matches browsers & MyGo (~99 DIP/notch at default 3 lines)
WHEEL_DEFAULT_LINES :: u32(3)

WS_THICKFRAME :: win.DWORD(0x00040000)
WS_CAPTION :: win.DWORD(0x00C00000)
WS_SYSMENU :: win.DWORD(0x00080000)
WS_MINIMIZEBOX :: win.DWORD(0x00020000)
WS_MAXIMIZEBOX :: win.DWORD(0x00010000)
WS_OVERLAPPEDWINDOW :: win.DWORD(0x00CF0000)
CS_HREDRAW :: win.UINT(0x0002)
CS_VREDRAW :: win.UINT(0x0001)
CW_USEDEFAULT :: win.INT(-2147483648)

SW_SHOW :: 5
SWP_NOMOVE :: win.UINT(0x0002)
SWP_NOSIZE :: win.UINT(0x0001)
SWP_NOZORDER :: win.UINT(0x0004)
SWP_FRAMECHANGED :: win.UINT(0x0020)
SWP_NOACTIVATE :: win.UINT(0x0010)
PM_REMOVE :: win.UINT(0x0001)
QS_ALLINPUT :: win.UINT(0x04FF)

HTCLIENT :: win.LRESULT(1)
HTCAPTION :: win.LRESULT(2)
HTLEFT :: win.LRESULT(10)
HTRIGHT :: win.LRESULT(11)
HTTOP :: win.LRESULT(12)
HTTOPLEFT :: win.LRESULT(13)
HTTOPRIGHT :: win.LRESULT(14)
HTBOTTOM :: win.LRESULT(15)
HTBOTTOMLEFT :: win.LRESULT(16)
HTBOTTOMRIGHT :: win.LRESULT(17)
HTNOWHERE :: win.LRESULT(0)

// Every live window is reachable from its HWND through this registry, because
// the WndProc is a plain function pointer with no closure support in Odin.
window_registry: map[win.HWND]^Window_State
window_registry_mu: win.HANDLE // unused placeholder for future thread guards

@(private)
g_class_atom: win.ATOM

process_dpi_awareness :: proc() {
	// Per-monitor v2 before any window exists (§8 T1.2).
	win.SetProcessDpiAwarenessContext(win.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2)
}

@(private)
ensure_class :: proc(hinstance: win.HINSTANCE) -> bool {
	if g_class_atom != 0 {
		return true
	}
	name := win.utf8_to_utf16_alloc("ODUI_Window_Class", context.temp_allocator)
	wc := win.WNDCLASSEXW {
		cbSize        = size_of(win.WNDCLASSEXW),
		style         = CS_HREDRAW | CS_VREDRAW,
		lpfnWndProc   = wnd_proc,
		hInstance     = hinstance,
		hCursor       = win.LoadCursorW(nil, transmute(win.LPCWSTR)(uintptr(32512))),
		lpszClassName = cstring16(raw_data(name)),
	}
	g_class_atom = win.RegisterClassExW(&wc)
	return g_class_atom != 0
}

// §12 (M9): the cursor the core asked for, as an IDC_* resource id. The class
// cursor and WM_SETCURSOR both use it, so moving the mouse never flips a
// hovering I-beam back to an arrow between frames.
CURSOR_ID_DEFAULT :: u32(32512) // IDC_ARROW

g_cursor_id: u32 = CURSOR_ID_DEFAULT

// apply_cursor takes odui_core.Cursor_Shape as a u8 (the platform package does
// not import core): 0..8 are the original shapes; 9..16 add extended shapes.
// Copy, Alias and ContextMenu keep the plain arrow here: Windows ships no
// system cursor for them, and mygo's Windows backend falls back to the arrow
// for exactly these (its drawnCursor only covers zoom/cell). macOS applies
// the native drag/menu cursors, so both platforms match mygo.
apply_cursor :: proc(shape: u8) {
	if shape == 16 {
		g_cursor_id = 0
		win.SetCursor(nil)
		return
	}
	id := CURSOR_ID_DEFAULT
	switch shape {
	case 1, 15:
		id = 32513 // IDC_IBEAM
	case 2:
		id = 32649 // IDC_HAND
	case 3, 9, 11:
		id = 32644 // IDC_SIZEWE
	case 4, 10:
		id = 32645 // IDC_SIZENS
	case 5:
		id = 32646 // IDC_SIZEALL
	case 6:
		id = 32515 // IDC_CROSS
	case 7:
		id = 32514 // IDC_WAIT
	case 8:
		id = 32648 // IDC_NO
	}
	if id == g_cursor_id {
		return
	}
	g_cursor_id = id
	win.SetCursor(win.LoadCursorW(nil, transmute(win.LPCWSTR)(uintptr(id))))
}

create_window :: proc(opts: Window_Options) -> (state: ^Window_State, err: win.LRESULT) {
	hinstance := win.HINSTANCE(win.GetModuleHandleW(nil))
	if !ensure_class(hinstance) {
		return nil, -1
	}
	name := win.utf8_to_utf16_alloc("ODUI_Window_Class", context.temp_allocator)
	title := win.utf8_to_utf16_alloc(opts.title, context.temp_allocator)

	style := WS_OVERLAPPEDWINDOW
	ex_style := win.DWORD(0)
	if !opts.resizable {
		style &~= WS_THICKFRAME | WS_MAXIMIZEBOX
	}
	if opts.csd {
		// Borderless CSD keeps WS_THICKFRAME so Win11 Snap Layouts still work;
		// WM_NCCALCSIZE removes the visible frame.
		style = WS_OVERLAPPEDWINDOW
	}

	rect := win.RECT{0, 0, max(opts.width_dip, opts.min_width_dip), max(opts.height_dip, opts.min_height_dip)}
	win.AdjustWindowRectExForDpi(&rect, style, false, ex_style, 96)

	st := new(Window_State)
	st.hinstance = hinstance
	st.dpi = 96
	st.dpi_scale = 1.0
	st.min_width_dip = opts.min_width_dip
	st.min_height_dip = opts.min_height_dip
	st.csd = opts.csd
	st.physical_size = {rect.right - rect.left, rect.bottom - rect.top}

	hwnd := win.CreateWindowExW(
		ex_style,
		cstring16(raw_data(name)),
		cstring16(raw_data(title)),
		style,
		CW_USEDEFAULT, CW_USEDEFAULT,
		rect.right - rect.left, rect.bottom - rect.top,
		nil, nil, hinstance, nil,
	)
	if hwnd == nil {
		free(st)
		return nil, -2
	}
	st.hwnd = hwnd
	// §2.3: Prefer OLE IDropTarget so file drags report live drag_over hover
	// and client pixel coordinates; fall back to WM_DROPFILES if OLE fails.
	if !drop_target_attach(st) {
		win.DragAcceptFiles(hwnd, true)
	}
	win.SetWindowLongPtrW(hwnd, win.GWLP_USERDATA, win.LONG_PTR(uintptr(st)))
	menu_window_attach(hwnd)
	if window_registry == nil {
		window_registry = make(map[win.HWND]^Window_State)
	}
	window_registry[hwnd] = st

	st.dpi = u32(GetDpiForWindow(hwnd))
	st.dpi_scale = f32(st.dpi) / 96.0

	// CSD: let DWM round the corners on Win11; harmless no-op on Win10.
	if opts.csd {
		pref := i32(DWMWCP_ROUND)
		DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &pref, size_of(pref))
		margins := win.MARGINS{1, 1, 1, 1}
		DwmExtendFrameIntoClientArea(hwnd, &margins)
		win.SetWindowPos(hwnd, nil, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED | SWP_NOACTIVATE)
	}

	win.ShowWindow(hwnd, SW_SHOW)
	win.SetForegroundWindow(hwnd)
	return st, 0
}

destroy_window :: proc(st: ^Window_State) {
	if st == nil {
		return
	}
	if st.hwnd != nil {
		drop_target_detach(st)
		menu_window_detach(st.hwnd)
		tray_cleanup_hwnd(st.hwnd)
		delete_key(&window_registry, st.hwnd)
		win.DestroyWindow(st.hwnd)
	}
	delete(st.long_text)
	free(st)
}

// client_rect_px returns the client area in physical pixels (§2.5).
client_rect_px :: proc(st: ^Window_State) -> [2]i32 {
	r: win.RECT
	win.GetClientRect(st.hwnd, &r)
	return {r.right - r.left, r.bottom - r.top}
}

// ---------------------------------------------------------------- pump



// pump_messages drains all pending messages, then returns. Callers decide
// whether to render. This is the "three-state" contract: idle (no work),
// message (input arrived), wake (background task posted).
pump_messages :: proc(st: ^Window_State) -> Pump_Result {
	msg: win.MSG
	dispatched := false
	for {
		// PeekMessage first: a blocking wait here would swallow the wake event.
		if win.PeekMessageW(&msg, nil, 0, 0, PM_REMOVE) == false {
			break
		}
		if msg.message == win.WM_QUIT {
			return .ShouldQuit
		}
		win.TranslateMessage(&msg)
		win.DispatchMessageW(&msg)
		dispatched = true
	}
	if st.should_close {
		return .ShouldQuit
	}
	if dispatched {
		return .Messages
	}
	return .Idle
}

// pump_wait blocks until input, a wake event, or `timeout_ms` elapses. This is
// the idle path (§8 Gate 1.1: idle must cost ~0 CPU).
pump_wait :: proc(st: ^Window_State, wake_event: win.HANDLE, timeout_ms: u32) -> Pump_Result {
	handles: [1]win.HANDLE
	n := win.DWORD(0)
	if wake_event != nil {
		handles[0] = wake_event
		n = 1
	}
	// §8 Gate 1.1: exclude QS_TIMER (caret/system timers) and QS_PAINT from the
	// wake mask. A D3D flip-model app redraws on input, not WM_PAINT, so these
	// must not wake an idle wait — otherwise every spurious wake risks a 15.6ms
	// CPU-accounting tick and the idle gate reads false positives.
	mask := win.QS_ALLINPUT &~ (win.QS_TIMER | win.QS_PAINT)
	idx := MsgWaitForMultipleObjectsEx(n, &handles[0], timeout_ms, mask, MWMO_INPUTAVAILABLE)
	if idx == 0 && wake_event != nil {
		return .Wake
	}
	if idx == 1 {
		return .Messages
	}
	if idx == 0xFFFFFFFF { // WAIT_FAILED
		return .Idle
	}
	return .Idle
}

// nchittest_for_client classifies a client-space point for WM_NCHITTEST.
// Standard OS-framed windows (csd == false) defer to DefWindowProcW so the OS
// frame owns titlebar dragging and the entire client area (including top
// toolbars) stays HTCLIENT. Borderless CSD windows claim resize edges and the
// top 32 DIP caption strip.
nchittest_for_client :: proc(st: ^Window_State, pt: win.POINT, r: win.RECT) -> (hit: win.LRESULT, handled: bool) {
	if st == nil || !st.csd {
		return 0, false
	}
	border: i32 = 6
	left := pt.x < border
	right := pt.x >= r.right - border
	top := pt.y < border
	bottom := pt.y >= r.bottom - border
	if top && left { return HTTOPLEFT, true }
	if top && right { return HTTOPRIGHT, true }
	if bottom && left { return HTBOTTOMLEFT, true }
	if bottom && right { return HTBOTTOMRIGHT, true }
	if left { return HTLEFT, true }
	if right { return HTRIGHT, true }
	if top { return HTTOP, true }
	if bottom { return HTBOTTOM, true }
	caption_h := i32(f32(32) * st.dpi_scale)
	if pt.y < caption_h {
		return HTCAPTION, true
	}
	return HTCLIENT, true
}

// translate_key converts WM_KEYDOWN/WM_SYSKEYDOWN into a chord with modifiers.
translate_key :: proc(wparam: win.WPARAM, lparam: win.LPARAM) -> odui_base.Key_Chord {
	mods: odui_base.Key_Mods
	if u16(win.GetKeyState(win.VK_CONTROL)) & 0x8000 != 0 {
		mods += {.Ctrl}
	}
	if u16(win.GetKeyState(win.VK_SHIFT)) & 0x8000 != 0 {
		mods += {.Shift}
	}
	if u16(win.GetKeyState(win.VK_MENU)) & 0x8000 != 0 {
		mods += {.Alt}
	}
	if u16(win.GetKeyState(win.VK_LWIN)) & 0x8000 != 0 || u16(win.GetKeyState(win.VK_RWIN)) & 0x8000 != 0 {
		mods += {.Super}
	}
	repeat := (u32(lparam) & (1 << 30)) != 0
	return odui_base.Key_Chord{vk_code = u16(wparam), mods = mods, repeat = repeat}
}

@(private)
g_wheel_scroll_lines: u32 = WHEEL_DEFAULT_LINES
@(private)
g_wheel_scroll_lines_queried: bool

// wheel_scroll_lines queries the user's Windows "lines to scroll" setting
// (SPI_GETWHEELSCROLLLINES), falling back to 3 on failure or WHEEL_PAGESCROLL.
wheel_scroll_lines :: proc() -> u32 {
	if !g_wheel_scroll_lines_queried {
		g_wheel_scroll_lines_queried = true
		n: win.UINT
		if SystemParametersInfoW(SPI_GETWHEELSCROLLLINES, 0, &n, 0) && n > 0 && n < 100 {
			g_wheel_scroll_lines = u32(n)
		} else {
			g_wheel_scroll_lines = WHEEL_DEFAULT_LINES
		}
	}
	return g_wheel_scroll_lines
}

// wheel_scroll_delta converts a Win32 WM_MOUSEWHEEL or WM_MOUSEHWHEEL message
// into a odui_core physical-pixel scroll delta ({dx, dy}).
//
// Sign convention (odui_core adds scroll_delta directly to target_scroll):
//   +dy scrolls viewport DOWN  (WM_MOUSEWHEEL delta < 0, rotated toward user)
//   -dy scrolls viewport UP    (WM_MOUSEWHEEL delta > 0, rotated away from user)
//   +dx scrolls viewport RIGHT (WM_MOUSEHWHEEL delta > 0, tilted right)
//   -dx scrolls viewport LEFT  (WM_MOUSEHWHEEL delta < 0, tilted left)
//
// Holding Shift (MK_SHIFT in LOWORD(wparam)) on WM_MOUSEWHEEL maps vertical
// wheel motion onto the horizontal axis (down -> right, up -> left).
wheel_scroll_delta :: proc(
	msg: win.UINT,
	wparam: win.WPARAM,
	dpi_scale: f32 = 1.0,
	scroll_lines: u32 = WHEEL_DEFAULT_LINES,
) -> [2]f32 {
	raw := f32(i16(u32(wparam >> 16)))
	if raw == 0 {
		return {0, 0}
	}
	scale := dpi_scale > 0 ? dpi_scale : 1.0
	lines := scroll_lines > 0 && scroll_lines < 100 ? scroll_lines : WHEEL_DEFAULT_LINES
	dist := (raw / WHEEL_DELTA) * f32(lines) * WHEEL_LINE_DIP * scale
	if msg == win.WM_MOUSEWHEEL {
		dy := -dist
		if (u32(wparam) & MK_SHIFT) != 0 {
			return {dy, 0}
		}
		return {0, dy}
	}
	if msg == win.WM_MOUSEHWHEEL {
		return {dist, 0}
	}
	return {0, 0}
}

@(private)
window_of :: proc(hwnd: win.HWND) -> ^Window_State {
	return window_registry[hwnd]
}

wnd_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	st := window_of(hwnd)
	if st == nil {
		// WM_NCCREATE arrives before we stored the pointer; fall through.
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}
	if menu_res, menu_handled := menu_handle_message(hwnd, msg, wparam, lparam); menu_handled {
		return menu_res
	}
	switch msg {
	case win.WM_COMMAND:
		if menu_handle_command(wparam) {
			return 0
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case WM_GETMINMAXINFO:
		if st.min_width_dip > 0 || st.min_height_dip > 0 {
			info := (^win.MINMAXINFO)(uintptr(lparam))
			min_w := i32(max(st.min_width_dip, 1))
			min_h := i32(max(st.min_height_dip, 1))
			if st.csd {
				info.ptMinTrackSize = {min_w, min_h}
			} else {
				style := win.DWORD(win.GetWindowLongPtrW(hwnd, win.GWL_STYLE))
				ex_style := win.DWORD(win.GetWindowLongPtrW(hwnd, win.GWL_EXSTYLE))
				min_rect := win.RECT{0, 0, min_w, min_h}
				win.AdjustWindowRectExForDpi(&min_rect, style, false, ex_style, st.dpi)
				info.ptMinTrackSize = {min_rect.right - min_rect.left, min_rect.bottom - min_rect.top}
			}
			return 0
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_SETCURSOR:
		if (u32(lparam) & 0xFFFF) != u32(HTCLIENT) {
			return win.DefWindowProcW(hwnd, msg, wparam, lparam)
		}
		if g_cursor_id == 0 {
			win.SetCursor(nil)
		} else {
			win.SetCursor(win.LoadCursorW(nil, transmute(win.LPCWSTR)(uintptr(g_cursor_id))))
		}
		return 1

	case win.WM_CLOSE:
		st.should_close = true
		return 0

	case win.WM_DESTROY:
		win.PostQuitMessage(0)
		return 0

	case WM_NCCALCSIZE:
		if st.csd && wparam != 0 {
			// CSD: keep the client area == window area, drop the OS frame.
			return 0
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case WM_NCHITTEST:
		x := i32(i16(u32(lparam) & 0xFFFF))
		y := i32(i16(u32(lparam >> 16) & 0xFFFF))
		pt := win.POINT{x, y}
		win.ScreenToClient(hwnd, &pt)
		r: win.RECT
		win.GetClientRect(hwnd, &r)
		if hit, handled := nchittest_for_client(st, pt, r); handled {
			return hit
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_GETOBJECT:
		// OBJID_CLIENT is MSAA's request; UiaRootObjectId is UIA's. Each bridge
		// ignores the other's id.
		if r, ok := msaa_wm_getobject(hwnd, wparam, lparam); ok { return r }
		if r, ok := uia_wm_getobject(hwnd, wparam, lparam); ok { return r }

	case win.WM_TIMER:
		if wparam == DRAG_TIMER_ID {
			st.keep_alive_tick = true
			return 0
		}
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_SIZE:
		w := i32(u32(lparam) & 0xFFFF)
		h := i32(u32(lparam >> 16) & 0xFFFF)
		if w > 0 && h > 0 {
			st.physical_size = {w, h}
			st.resized = true
		}
		return 0

	case WM_DPICHANGED:
		new_dpi := u32(u32(wparam) & 0xFFFF)
		st.dpi = new_dpi
		st.dpi_scale = f32(new_dpi) / 96.0
		st.dpi_changed = true
		// Apply the suggested rect so the window does not jump across monitors.
		if lparam != 0 {
			r := (^win.RECT)(uintptr(lparam))
			win.SetWindowPos(
				hwnd, nil,
				r.left, r.top, r.right - r.left, r.bottom - r.top,
				SWP_NOZORDER | SWP_NOACTIVATE,
			)
		}
		return 0

	case win.WM_MOUSEMOVE:
		pos := [2]f32{f32(i16(u32(lparam) & 0xFFFF)), f32(i16(u32(lparam >> 16) & 0xFFFF))}
		odui_base.input_mouse_move(&st.pending_input, pos)
		st.last_mouse = pos
		return 0

	case win.WM_LBUTTONDOWN, win.WM_RBUTTONDOWN, win.WM_MBUTTONDOWN,
	     win.WM_XBUTTONDOWN, win.WM_LBUTTONUP, win.WM_RBUTTONUP,
	     win.WM_MBUTTONUP, win.WM_XBUTTONUP:
		button: odui_base.Mouse_Button
		down: bool
		switch msg {
		case win.WM_LBUTTONDOWN: button, down = .Left, true
		case win.WM_LBUTTONUP:   button, down = .Left, false
		case win.WM_RBUTTONDOWN: button, down = .Right, true
		case win.WM_RBUTTONUP:   button, down = .Right, false
		case win.WM_MBUTTONDOWN: button, down = .Middle, true
		case win.WM_MBUTTONUP:   button, down = .Middle, false
		case win.WM_XBUTTONDOWN:
			button = u32(wparam >> 16) == 1 ? .Forward : .Back
			down = true
		case win.WM_XBUTTONUP:
			button = u32(wparam >> 16) == 1 ? .Forward : .Back
			down = false
		}
		pos := [2]f32{f32(i16(u32(lparam) & 0xFFFF)), f32(i16(u32(lparam >> 16) & 0xFFFF))}
		odui_base.input_mouse_event(&st.pending_input, {
			pos = pos, button = button, down = down,
			mods = key_mods_now(),
		})
		st.dragging = down && button == .Left
		if st.dragging {
			win.SetCapture(hwnd)
		} else {
			win.ReleaseCapture()
		}
		return 0

	case WM_SETTINGCHANGE:
		g_wheel_scroll_lines_queried = false
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)

	case win.WM_MOUSEWHEEL, win.WM_MOUSEHWHEEL:
		odui_base.input_scroll(&st.pending_input, wheel_scroll_delta(msg, wparam, st.dpi_scale, wheel_scroll_lines()))
		return 0

	case win.WM_KEYDOWN, win.WM_SYSKEYDOWN:
		odui_base.input_key_chord(&st.pending_input, translate_key(wparam, lparam))
		return 0

	case win.WM_CHAR:
		if st.suppress_char {
			st.suppress_char = false
			return 0
		}
		ch := u32(wparam)
		// Filter ASCII control characters (Backspace 0x08, Tab 0x09, Enter 0x0D,
		// Esc 0x1B, Ctrl+letter, DEL 0x7F); those are handled via WM_KEYDOWN.
		if ch < 0x20 || ch == 0x7F {
			return 0
		}
		// Surrogate pairs arrive as two WM_CHARs; reassemble before encoding.
		if ch >= 0xD800 && ch <= 0xDBFF {
			st.high_surrogate = u16(ch)
			return 0
		}
		if ch >= 0xDC00 && ch <= 0xDFFF {
			if st.high_surrogate == 0 {
				return 0
			}
			cp := rune(0x10000 + (u32(st.high_surrogate) - 0xD800) * 0x400 + (ch - 0xDC00))
			st.high_surrogate = 0
			buf: [4]u8
			n := utf8_encode(cp, buf[:])
			append_char(st, string(buf[:n]))
			return 0
		}
		buf: [4]u8
		n := utf8_encode(rune(ch), buf[:])
		append_char(st, string(buf[:n]))
		return 0

	case WM_DROPFILES:
		// §2.3: WM_DROPFILES fallback (used only when OLE RegisterDragDrop was
		// unavailable). Copy every path into bounded storage before DragFinish.
		hdrop := win.HDROP(uintptr(wparam))
		extract_hdrop_files(st, hdrop)
		pt: win.POINT
		if win.GetCursorPos(&pt) {
			win.ScreenToClient(hwnd, &pt)
			st.dropped_files.drag_pos_px = {f32(pt.x), f32(pt.y)}
			st.dropped_files.drag_pos_valid = true
		}
		win.DragFinish(hdrop)
		return 0

	case WM_IME_STARTCOMPOSITION:
		st.ime_active = true
		return 0

	case WM_IME_ENDCOMPOSITION:
		st.ime_active = false
		st.pending_input.ime_len = 0
		return 0

	case WM_IME_COMPOSITION:
		if u32(lparam) & GCS_COMPSTR != 0 {
			n, ok := ime_read_composition(hwnd, st.pending_input.ime_inline[:])
			if ok {
				st.pending_input.ime_len = n
			}
		}
		if u32(lparam) & GCS_RESULTSTR != 0 {
			n, ok := ime_read_result(hwnd, st.pending_input.text_inline[st.pending_input.text_len:])
			if ok && n > 0 {
				st.pending_input.text_len += n
				if st.pending_input.text_len >= len(st.pending_input.text_inline) {
					// §6: overflow spills into the growable staging buffer; the
					// frame start merges it into the frame arena.
					if len(st.long_text) == 0 {
						append(&st.long_text, ..st.pending_input.text_inline[:])
					}
					append(&st.long_text, ..st.pending_input.text_inline[:n])
					st.pending_input.text_len = len(st.long_text)
				}
				st.suppress_char = true // §6: drop the derived WM_IME_CHAR/WM_CHAR
			}
			st.pending_input.ime_len = 0
		}
		ime_follow_cursor(hwnd, st.ime_caret.x, st.ime_caret.y)
		return 0

	case WM_IME_CHAR:
		// Already handled via GCS_RESULTSTR; swallowing avoids duplicate input.
		return 0

	case win.WM_PAINT:
		// Nothing to paint here: the GPU swapchain owns the client area.
		win.ValidateRect(hwnd, nil)
		return 0

	case WM_APP_WAKE:
		return 0

	case WM_APP_TRAY:
		if tray_handle_message(hwnd, wparam, lparam) {
			return 0
		}
	}
	return win.DefWindowProcW(hwnd, msg, wparam, lparam)
}

@(private)
key_mods_now :: proc() -> odui_base.Key_Mods {
	mods: odui_base.Key_Mods
	if u16(win.GetKeyState(win.VK_CONTROL)) & 0x8000 != 0 { mods += {.Ctrl} }
	if u16(win.GetKeyState(win.VK_SHIFT)) & 0x8000 != 0 { mods += {.Shift} }
	if u16(win.GetKeyState(win.VK_MENU)) & 0x8000 != 0 { mods += {.Alt} }
	return mods
}


