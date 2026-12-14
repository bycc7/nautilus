#+build windows
package win32

import "core:sync"
import win "core:sys/windows"

import odui_platform "odui:platform"

// Windows system tray and balloon/toast notification backend via Shell_NotifyIconW.
//
// shell32.dll is loaded dynamically via LoadLibraryW + GetProcAddress so Gate 1.3's
// static PE import-table whitelist is preserved. Icon creation uses user32.dll's
// CreateIcon (32bpp BGRA XOR + 1bpp AND mask) and taskbar theme detection uses
// advapi32.dll's RegGetValueW (both already in PE_WHITELIST).

WM_APP_TRAY          :: win.UINT(0x8003)
NIN_BALLOONTIMEOUT   :: win.UINT(0x0404) // WM_USER + 4
NIN_BALLOONUSERCLICK :: win.UINT(0x0405) // WM_USER + 5

@(private = "file")
NIIF_INFO    :: win.DWORD(0x00000001)
@(private = "file")
NIIF_WARNING :: win.DWORD(0x00000002)
@(private = "file")
NIIF_ERROR   :: win.DWORD(0x00000003)
@(private = "file")
NIIF_NOSOUND :: win.DWORD(0x00000010)

@(private = "file")
IDI_APPLICATION_ID :: uintptr(32512)

@(private = "file")
Shell_NotifyIconW_Proc :: proc "system" (dwMessage: win.DWORD, lpData: ^win.NOTIFYICONDATAW) -> win.BOOL

@(private = "file")
g_tray_api_mu: sync.Mutex
@(private = "file")
g_shell32_dll: win.HMODULE
@(private = "file")
g_shell_notify_icon_w: Shell_NotifyIconW_Proc

@(private = "file")
Tray_Key :: struct {
	hwnd: win.HWND,
	uid:  win.UINT,
}

@(private = "file")
Win_Tray :: struct {
	hwnd:             win.HWND,
	uid:              win.UINT,
	hicon:            win.HICON,
	hmenu:            win.HMENU,
	has_menu:         bool,
	menu_ids:         [dynamic]int,
	on_click:         odui_platform.Tray_Click_Proc,
	on_menu:          odui_platform.Tray_Menu_Proc,
	user_data:        rawptr,
	notify_on_click:  odui_platform.Notify_Click_Proc,
	notify_user_data: rawptr,
	temp_notify:      bool,
}

@(private = "file")
g_next_tray_uid: win.UINT = 1
@(private = "file")
g_trays: map[Tray_Key]^Win_Tray
@(private = "file")
g_live_trays: map[rawptr]^Win_Tray

@(private = "file")
ensure_tray_api :: proc() -> bool {
	sync.mutex_guard(&g_tray_api_mu)
	if g_shell_notify_icon_w != nil {
		return true
	}
	shell32 := win.LoadLibraryW("shell32.dll")
	if shell32 == nil {
		return false
	}
	fn := transmute(Shell_NotifyIconW_Proc)win.GetProcAddress(shell32, "Shell_NotifyIconW")
	if fn == nil {
		win.FreeLibrary(shell32)
		return false
	}
	g_shell32_dll = shell32
	g_shell_notify_icon_w = fn
	return true
}

@(private = "file")
taskbar_is_dark :: proc() -> bool {
	val: win.DWORD = 1
	sz := win.DWORD(size_of(val))
	status := win.RegGetValueW(
		win.HKEY_CURRENT_USER,
		"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
		"SystemUsesLightTheme",
		win.RRF_RT_REG_DWORD,
		nil,
		&val,
		&sz,
	)
	if status != 0 {
		return false
	}
	return val == 0
}

@(private = "file")
copy_utf8_to_utf16_buf :: proc(dst: []win.WCHAR, s: string) {
	if len(dst) == 0 {
		return
	}
	dst[0] = 0
	if s == "" {
		return
	}
	w := win.utf8_to_utf16_alloc(s, context.temp_allocator)
	if len(w) == 0 {
		return
	}
	n := len(w)
	// utf8_to_utf16_alloc includes a trailing NUL; exclude it when counting chars.
	if n > 0 && w[n - 1] == 0 {
		n -= 1
	}
	if n > len(dst) - 1 {
		n = len(dst) - 1
	}
	for i in 0 ..< n {
		dst[i] = w[i]
	}
	dst[n] = 0
}

@(private = "file")
create_hicon_from_rgba :: proc(rgba: []u8, w, h: int, template: bool) -> win.HICON {
	whiten := template && taskbar_is_dark()
	bgra, and_mask, ok := odui_platform.tray_rgba_to_bgra_and_mask(rgba, w, h, whiten, context.temp_allocator)
	if !ok {
		return nil
	}
	return win.CreateIcon(
		nil,
		win.INT(w),
		win.INT(h),
		1,
		32,
		(^win.BYTE)(raw_data(and_mask)),
		(^win.BYTE)(raw_data(bgra)),
	)
}

@(private = "file")
default_app_hicon :: proc() -> win.HICON {
	return win.LoadIconW(nil, transmute(win.LPCWSTR)(IDI_APPLICATION_ID))
}

tray_create :: proc(hwnd: win.HWND, opts: odui_platform.Tray_Native_Options) -> odui_platform.Tray_Handle {
	if hwnd == nil || !ensure_tray_api() {
		return nil
	}

	t := new(Win_Tray)
	uid := g_next_tray_uid
	g_next_tray_uid += 1

	t.hwnd = hwnd
	t.uid = uid
	t.on_click = opts.on_click
	t.on_menu = opts.on_menu
	t.user_data = opts.user_data

	if len(opts.icon_rgba) > 0 {
		t.hicon = create_hicon_from_rgba(opts.icon_rgba, opts.icon_w, opts.icon_h, opts.template)
	}

	nid := win.NOTIFYICONDATAW{
		cbSize           = size_of(win.NOTIFYICONDATAW),
		hWnd             = hwnd,
		uID              = uid,
		uFlags           = win.NIF_MESSAGE | win.NIF_ICON,
		uCallbackMessage = WM_APP_TRAY,
		hIcon            = t.hicon != nil ? t.hicon : default_app_hicon(),
	}
	if opts.tooltip != "" {
		nid.uFlags |= win.NIF_TIP
		copy_utf8_to_utf16_buf(nid.szTip[:], opts.tooltip)
	}

	if !g_shell_notify_icon_w(win.NIM_ADD, &nid) {
		if t.hicon != nil {
			win.DestroyIcon(t.hicon)
		}
		free(t)
		return nil
	}

	g_trays[Tray_Key{hwnd = hwnd, uid = uid}] = t
	g_live_trays[rawptr(t)] = t
	return odui_platform.Tray_Handle(t)
}

tray_destroy :: proc(handle: odui_platform.Tray_Handle) {
	if handle == nil {
		return
	}
	t, ok := g_live_trays[rawptr(handle)]
	if !ok || t == nil {
		return
	}
	delete_key(&g_live_trays, rawptr(handle))
	delete_key(&g_trays, Tray_Key{hwnd = t.hwnd, uid = t.uid})

	if g_shell_notify_icon_w != nil {
		nid := win.NOTIFYICONDATAW{
			cbSize = size_of(win.NOTIFYICONDATAW),
			hWnd   = t.hwnd,
			uID    = t.uid,
		}
		_ = g_shell_notify_icon_w(win.NIM_DELETE, &nid)
	}
	if t.hicon != nil {
		win.DestroyIcon(t.hicon)
	}
	if t.hmenu != nil {
		win.DestroyMenu(t.hmenu)
	}
	delete(t.menu_ids)
	free(t)
}

tray_set_title :: proc(handle: odui_platform.Tray_Handle, title: string) {
	// Windows notification area icons do not display a separate text title.
	_ = handle
	_ = title
}

tray_set_tooltip :: proc(handle: odui_platform.Tray_Handle, tooltip: string) {
	if handle == nil || g_shell_notify_icon_w == nil {
		return
	}
	t, ok := g_live_trays[rawptr(handle)]
	if !ok || t == nil {
		return
	}
	nid := win.NOTIFYICONDATAW{
		cbSize = size_of(win.NOTIFYICONDATAW),
		hWnd   = t.hwnd,
		uID    = t.uid,
		uFlags = win.NIF_TIP,
	}
	copy_utf8_to_utf16_buf(nid.szTip[:], tooltip)
	_ = g_shell_notify_icon_w(win.NIM_MODIFY, &nid)
}

tray_set_icon_rgba :: proc(handle: odui_platform.Tray_Handle, rgba: []u8, w, h: int, template := false) -> bool {
	if handle == nil || g_shell_notify_icon_w == nil {
		return false
	}
	t, ok := g_live_trays[rawptr(handle)]
	if !ok || t == nil {
		return false
	}
	hicon := create_hicon_from_rgba(rgba, w, h, template)
	if hicon == nil {
		return false
	}
	nid := win.NOTIFYICONDATAW{
		cbSize = size_of(win.NOTIFYICONDATAW),
		hWnd   = t.hwnd,
		uID    = t.uid,
		uFlags = win.NIF_ICON,
		hIcon  = hicon,
	}
	if !g_shell_notify_icon_w(win.NIM_MODIFY, &nid) {
		win.DestroyIcon(hicon)
		return false
	}
	if t.hicon != nil {
		win.DestroyIcon(t.hicon)
	}
	t.hicon = hicon
	return true
}

tray_set_menu :: proc(handle: odui_platform.Tray_Handle, items: []odui_platform.Tray_Menu_Item) {
	if handle == nil {
		return
	}
	t, ok := g_live_trays[rawptr(handle)]
	if !ok || t == nil {
		return
	}
	if t.hmenu != nil {
		win.DestroyMenu(t.hmenu)
		t.hmenu = nil
		t.has_menu = false
	}
	clear(&t.menu_ids)

	if len(items) == 0 {
		return
	}
	menu := win.CreatePopupMenu()
	if menu == nil {
		return
	}

	for item in items {
		if item.separator {
			win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
			continue
		}
		flags := win.UINT(win.MF_STRING)
		if !item.enabled {
			flags |= win.MF_GRAYED
		}
		if item.checked {
			flags |= win.MF_CHECKED
		}
		append(&t.menu_ids, item.id)
		cmd_id := win.UINT_PTR(len(t.menu_ids))
		win.AppendMenuW(menu, flags, cmd_id, win.utf8_to_wstring(item.title, context.temp_allocator))
	}

	t.hmenu = menu
	t.has_menu = true
}

notify_supported :: proc() -> bool {
	return true
}

notify_show :: proc(hwnd: win.HWND, opts: odui_platform.Notify_Native_Options) -> bool {
	if hwnd == nil || !ensure_tray_api() {
		return false
	}

	t: ^Win_Tray
	if opts.tray != nil {
		existing, ok := g_live_trays[rawptr(opts.tray)]
		if !ok || existing == nil {
			return false
		}
		t = existing
	} else {
		tmp := new(Win_Tray)
		uid := g_next_tray_uid
		g_next_tray_uid += 1
		tmp.hwnd = hwnd
		tmp.uid = uid
		tmp.temp_notify = true

		add_nid := win.NOTIFYICONDATAW{
			cbSize           = size_of(win.NOTIFYICONDATAW),
			hWnd             = hwnd,
			uID              = uid,
			uFlags           = win.NIF_MESSAGE | win.NIF_ICON,
			uCallbackMessage = WM_APP_TRAY,
			hIcon            = default_app_hicon(),
		}
		if !g_shell_notify_icon_w(win.NIM_ADD, &add_nid) {
			free(tmp)
			return false
		}
		g_trays[Tray_Key{hwnd = hwnd, uid = uid}] = tmp
		g_live_trays[rawptr(tmp)] = tmp
		t = tmp
	}

	t.notify_on_click = opts.on_click
	t.notify_user_data = opts.user_data

	info_flags := NIIF_INFO
	switch opts.kind {
	case .Info:
		info_flags = NIIF_INFO
	case .Warning:
		info_flags = NIIF_WARNING
	case .Error:
		info_flags = NIIF_ERROR
	}
	if opts.silent {
		info_flags |= NIIF_NOSOUND
	}

	nid := win.NOTIFYICONDATAW{
		cbSize      = size_of(win.NOTIFYICONDATAW),
		hWnd        = t.hwnd,
		uID         = t.uid,
		uFlags      = win.NIF_INFO,
		dwInfoFlags = info_flags,
	}
	copy_utf8_to_utf16_buf(nid.szInfoTitle[:], opts.title)
	copy_utf8_to_utf16_buf(nid.szInfo[:], opts.body)

	if !g_shell_notify_icon_w(win.NIM_MODIFY, &nid) {
		if t.temp_notify {
			tray_destroy(odui_platform.Tray_Handle(t))
		}
		return false
	}
	return true
}

tray_handle_message :: proc(hwnd: win.HWND, wparam: win.WPARAM, lparam: win.LPARAM) -> bool {
	uid := win.UINT(uintptr(wparam))
	t, ok := g_trays[Tray_Key{hwnd = hwnd, uid = uid}]
	if !ok || t == nil {
		return false
	}

	msg := win.UINT(uintptr(lparam) & 0xFFFF)
	switch msg {
	case win.WM_LBUTTONUP:
		if t.on_click != nil {
			t.on_click(t.user_data, false)
		}
		return true

	case win.WM_RBUTTONUP:
		if t.has_menu && t.hmenu != nil {
			pt: win.POINT
			win.GetCursorPos(&pt)
			win.SetForegroundWindow(hwnd)
			cmd := win.TrackPopupMenu(
				t.hmenu,
				win.UINT(win.TPM_RETURNCMD | win.TPM_RIGHTBUTTON),
				pt.x,
				pt.y,
				0,
				hwnd,
				nil,
			)
			win.PostMessageW(hwnd, win.WM_NULL, 0, 0)
			if cmd > 0 && t.on_menu != nil {
				idx := int(cmd) - 1
				if idx >= 0 && idx < len(t.menu_ids) {
					t.on_menu(t.user_data, t.menu_ids[idx])
				}
			}
		} else if t.on_click != nil {
			t.on_click(t.user_data, true)
		}
		return true

	case NIN_BALLOONUSERCLICK:
		cb := t.notify_on_click
		ud := t.notify_user_data
		t.notify_on_click = nil
		t.notify_user_data = nil
		if t.temp_notify {
			tray_destroy(odui_platform.Tray_Handle(t))
		}
		if cb != nil {
			cb(ud)
		}
		return true

	case NIN_BALLOONTIMEOUT:
		t.notify_on_click = nil
		t.notify_user_data = nil
		if t.temp_notify {
			tray_destroy(odui_platform.Tray_Handle(t))
		}
		return true
	}

	return false
}

tray_cleanup_hwnd :: proc(hwnd: win.HWND) {
	if hwnd == nil || len(g_trays) == 0 {
		return
	}
	to_destroy := make([dynamic]odui_platform.Tray_Handle, 0, 4, context.temp_allocator)
	for key, t in g_trays {
		if key.hwnd == hwnd && t != nil {
			append(&to_destroy, odui_platform.Tray_Handle(t))
		}
	}
	for handle in to_destroy {
		tray_destroy(handle)
	}
}
