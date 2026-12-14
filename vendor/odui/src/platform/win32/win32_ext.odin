package win32

import win "core:sys/windows"

// §6: core:sys/windows lacks IMM types and MsgWaitForMultipleObjectsEx, so this
// file declares them itself. HIMC must be self-declared.

foreign import user32 "system:User32.lib"
foreign import imm32  "system:Imm32.lib"
foreign import dwmapi "system:Dwmapi.lib"
foreign import kernel32 "system:Kernel32.lib"

HIMC :: distinct rawptr // core:sys/windows does not define it

MWMO_ALERTABLE      :: 0x0002
MWMO_INPUTAVAILABLE :: 0x0004

CFS_POINT           :: 0x0002
GCS_COMPSTR         :: 0x0008
GCS_RESULTSTR       :: 0x0800
GCS_CURSORPOS       :: 0x0080

COMPOSITIONFORM :: struct {
	dwStyle:      win.DWORD,
	ptCurrentPos: win.POINT,
	rcArea:       win.RECT,
}

@(default_calling_convention = "system")
foreign user32 {
	MsgWaitForMultipleObjectsEx :: proc(
		nCount:         win.DWORD,
		pHandles:       ^win.HANDLE,
		dwMilliseconds: win.DWORD,
		dwWakeMask:     win.DWORD,
		dwFlags:        win.DWORD,
	) -> win.DWORD ---

	// CSD helpers: core:sys/windows declares these, but re-declaring the few the
	// window shell needs keeps the platform layer independent of binding churn.
	GetDpiForWindow :: proc(hwnd: win.HWND) -> win.UINT ---
	AdjustWindowRectExForDpi :: proc(
		lpRect:      ^win.RECT,
		dwStyle:     win.DWORD,
		bMenu:       win.BOOL,
		dwExStyle:   win.DWORD,
		dpi:         win.UINT,
	) -> win.BOOL ---
	SystemParametersInfoW :: proc(
		uiAction: win.UINT,
		uiParam:  win.UINT,
		pvParam:  rawptr,
		fWinIni:  win.UINT,
	) -> win.BOOL ---
}

@(default_calling_convention = "system")
foreign imm32 {
	ImmGetContext            :: proc(hWnd: win.HWND) -> HIMC ---
	ImmReleaseContext        :: proc(hWnd: win.HWND, hIMC: HIMC) -> win.BOOL ---
	ImmSetCompositionWindow  :: proc(hIMC: HIMC, lpCompForm: ^COMPOSITIONFORM) -> win.BOOL ---
	ImmGetCompositionStringW :: proc(hIMC: HIMC, dwIndex: win.DWORD, lpBuf: rawptr, dwBufLen: win.DWORD) -> win.LONG ---
}

@(default_calling_convention = "system")
foreign dwmapi {
	DwmExtendFrameIntoClientArea :: proc(hwnd: win.HWND, pMarInset: ^win.MARGINS) -> win.HRESULT ---
	DwmSetWindowAttribute       :: proc(hwnd: win.HWND, dwAttribute: win.DWORD, pvAttribute: rawptr, cbAttribute: win.DWORD) -> win.HRESULT ---
}

// §7 whitelist excludes psapi.dll, so the Working Set query uses kernel32's
// K32GetProcessMemoryInfo (identical to GetProcessMemoryInfo, exported from
// kernel32.dll since Windows 7).
@(default_calling_convention = "system")
foreign kernel32 {
	K32GetProcessMemoryInfo :: proc(
		hProcess:       win.HANDLE,
		ppsmemCounters: ^win.PROCESS_MEMORY_COUNTERS,
		cb:             win.DWORD,
	) -> win.BOOL ---
}

// DWM attribute ids used by the CSD shell (DWMWA_*), spelled here because the
// Odin bindings do not cover all of them.
DWMWA_WINDOW_CORNER_PREFERENCE :: win.DWORD(33)
DWMWCP_ROUND                   :: 2

// IME composition read: returns the UTF-8 conversion of GCS_COMPSTR into buf.
// ok == false when no IME context exists (headless or no IME installed).
ime_read_composition :: proc(hwnd: win.HWND, buf: []u8) -> (n: int, ok: bool) {
	h := ImmGetContext(hwnd)
	if h == nil {
		return 0, false
	}
	defer ImmReleaseContext(hwnd, h)

	// UTF-16 length in bytes; negative means error.
	wlen := ImmGetCompositionStringW(h, GCS_COMPSTR, nil, 0)
	if wlen <= 0 {
		return 0, true
	}
	wbuf: [128]u16
	count := int(wlen) / 2
	if count > len(wbuf) {
		count = len(wbuf)
	}
	ImmGetCompositionStringW(h, GCS_COMPSTR, raw_data(wbuf[:]), win.DWORD(count * 2))

	res := win.utf16_to_utf8_buf(buf, wbuf[:count])
	return len(res), true
}

// ime_read_result reads a committed (GCS_RESULTSTR) string. The caller is
// responsible for suppressing the WM_IME_CHAR/WM_CHAR that follow (§6).
ime_read_result :: proc(hwnd: win.HWND, buf: []u8) -> (n: int, ok: bool) {
	h := ImmGetContext(hwnd)
	if h == nil {
		return 0, false
	}
	defer ImmReleaseContext(hwnd, h)

	wlen := ImmGetCompositionStringW(h, GCS_RESULTSTR, nil, 0)
	if wlen <= 0 {
		return 0, true
	}
	wbuf: [128]u16
	count := int(wlen) / 2
	if count > len(wbuf) {
		count = len(wbuf)
	}
	ImmGetCompositionStringW(h, GCS_RESULTSTR, raw_data(wbuf[:]), win.DWORD(count * 2))
	res := win.utf16_to_utf8_buf(buf, wbuf[:count])
	return len(res), true
}

// ime_follow_cursor moves the composition window to the caret (§6 CFS_POINT).
ime_follow_cursor :: proc(hwnd: win.HWND, x, y: i32) {
	h := ImmGetContext(hwnd)
	if h == nil {
		return
	}
	defer ImmReleaseContext(hwnd, h)
	form := COMPOSITIONFORM {
		dwStyle      = CFS_POINT,
		ptCurrentPos = win.POINT{x, y},
	}
	ImmSetCompositionWindow(h, &form)
}

// win_utf16_to_utf8 is a thin wrapper so the conversion helper is unit-testable
// without a window.
win_utf16_to_utf8 :: proc(src: []u16, dst: []u8) -> int {
	return len(win.utf16_to_utf8_buf(dst, src))
}
