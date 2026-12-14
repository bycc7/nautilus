package win32

import "base:runtime"
import "core:math"
import "core:strings"
import win "core:sys/windows"

import odui_core "odui:core"

// §5 (M8) Win32 menu backend: TrackPopupMenu for popups and
// CreateMenu/SetMenu for the application menu. Core owns the platform-neutral
// tree and the command-id callback table; HMENU strings are copied by Win32,
// so no Odin slice survives the call.
//
// On Windows 11+, popup menus are owner-drawn in WinUI / Windows 11 Fluent
// MenuFlyout style (matching MyGo's internal/windows/menudraw.go): 8px rounded
// DWM window corners, crisp 1px DWM border, 32 DIP rows, 4 DIP rounded
// antialiased hover plate, 14 DIP Segoe UI Variable Text (preserving system
// menu font on CJK locales), 12 DIP right-aligned shortcuts, and Segoe Fluent
// Icons check/radio/chevron glyphs. gdi32.dll is loaded dynamically so the
// binary's static PE import table stays strictly within §7's PE_WHITELIST.

@(private)
g_menu_hwnd: win.HWND

@(private)
g_menu_app: win.HMENU

// ---- Win11 Fluent menu constants & Win32 ABI types -------------------------

@(private = "file")
WM_INITMENUPOPUP :: 0x0117
@(private = "file")
WM_MEASUREITEM   :: 0x002C
@(private = "file")
WM_DRAWITEM      :: 0x002B
@(private = "file")
WM_NCPAINT       :: 0x0085
@(private = "file")
WM_PRINT         :: 0x0317
@(private = "file")
WM_NCDESTROY     :: 0x0082
@(private = "file")
WM_CREATE        :: 0x0001
@(private = "file")
MN_GETHMENU      :: 0x01E1

@(private = "file")
ODT_MENU         :: 1
@(private = "file")
ODS_SELECTED     :: 0x0001
@(private = "file")
ODS_GRAYED       :: 0x0002
@(private = "file")
ODS_DISABLED     :: 0x0004
@(private = "file")
ODS_CHECKED      :: 0x0008
@(private = "file")
ODS_NOACCEL      :: 0x0100

@(private = "file")
MIIM_DATA        :: 0x0000_0020
@(private = "file")
MIIM_FTYPE       :: 0x0000_0100
@(private = "file")
MFT_OWNERDRAW    :: 0x0000_0100
@(private = "file")
MFT_RADIOCHECK   :: 0x0000_0200
@(private = "file")
MFT_SEPARATOR    :: 0x0000_0800
@(private = "file")
MIM_BACKGROUND   :: 0x0000_0002

@(private = "file")
DT_CENTER        :: 0x0000_0001
@(private = "file")
DT_RIGHT         :: 0x0000_0002
@(private = "file")
DT_VCENTER       :: 0x0000_0004
@(private = "file")
DT_SINGLELINE    :: 0x0000_0020
@(private = "file")
DT_NOCLIP        :: 0x0000_0100
@(private = "file")
DT_CALCRECT      :: 0x0000_0400
@(private = "file")
DT_NOPREFIX      :: 0x0000_0800
@(private = "file")
DT_HIDEPREFIX    :: 0x0010_0000

@(private = "file")
SRCCOPY          :: 0x00CC_0020
@(private = "file")
DIB_RGB_COLORS   :: 0
@(private = "file")
BI_RGB           :: 0
@(private = "file")
TRANSPARENT_BK   :: 1
@(private = "file")
LAYOUT_RTL       :: 0x0000_0001
@(private = "file")
SPI_GETNONCLIENTMETRICS :: 0x0029
@(private = "file")
PRF_NONCLIENT    :: 0x0000_0002
@(private = "file")
WH_CALLWNDPROC   :: 4
@(private = "file")
GCL_STYLE        :: -26
@(private = "file")
GCW_ATOM         :: -32
@(private = "file")
GWLP_WNDPROC     :: -4
@(private = "file")
GWL_EXSTYLE      :: -20
@(private = "file")
MENU_CLASS_ATOM  :: 0x8000 // #32768
@(private = "file")
CS_DROPSHADOW    :: 0x0002_0000
@(private = "file")
WS_EX_LAYOUTRTL  :: 0x0040_0000
@(private = "file")
DWMWA_BORDER_COLOR :: win.DWORD(34)

// WinUI MenuFlyoutItem metrics in DIPs (matching MyGo menudraw.go).
@(private = "file")
FLUENT_ITEM_H       :: 32
@(private = "file")
FLUENT_SEP_H        :: 9
@(private = "file")
FLUENT_INSET        :: 4
@(private = "file")
FLUENT_ITEM_MARGIN  :: 2
@(private = "file")
FLUENT_EDGE         :: 2
@(private = "file")
FLUENT_PADDING      :: 11
@(private = "file")
FLUENT_RADIUS       :: 4
@(private = "file")
FLUENT_MARK_COL     :: 16 + 12
@(private = "file")
FLUENT_ACCEL_GAP    :: 24
@(private = "file")
FLUENT_CHEVRON_GAP  :: 24
@(private = "file")
FLUENT_CHEVRON_W    :: 12
@(private = "file")
FLUENT_GLYPH_SIZE   :: 12
@(private = "file")
FLUENT_LABEL_SIZE   :: 14
@(private = "file")
FLUENT_ACCEL_SIZE   :: 12

@(private = "file")
GLYPH_CHECK         :: u16(0xE73E)
@(private = "file")
GLYPH_BULLET        :: u16(0xE915)
@(private = "file")
GLYPH_CHEVRON_R     :: u16(0xE974)
@(private = "file")
GLYPH_CHEVRON_L     :: u16(0xE973)

@(private = "file")
Menu_Item_Info_W :: struct {
	cbSize:        win.UINT,
	fMask:         win.UINT,
	fType:         win.UINT,
	fState:        win.UINT,
	wID:           win.UINT,
	hSubMenu:      win.HMENU,
	hbmpChecked:   win.HBITMAP,
	hbmpUnchecked: win.HBITMAP,
	dwItemData:    win.ULONG_PTR,
	dwTypeData:    win.LPWSTR,
	cch:           win.UINT,
	hbmpItem:      win.HBITMAP,
}

@(private = "file")
Menu_Info :: struct {
	cbSize:          win.DWORD,
	fMask:           win.DWORD,
	dwStyle:         win.DWORD,
	cyMax:           win.UINT,
	hbrBack:         win.HBRUSH,
	dwContextHelpID: win.DWORD,
	dwMenuData:      win.ULONG_PTR,
}

@(private = "file")
Measure_Item_Struct :: struct {
	CtlType:    win.UINT,
	CtlID:      win.UINT,
	itemID:     win.UINT,
	itemWidth:  win.UINT,
	itemHeight: win.UINT,
	itemData:   win.ULONG_PTR,
}

@(private = "file")
Draw_Item_Struct :: struct {
	CtlType:    win.UINT,
	CtlID:      win.UINT,
	itemID:     win.UINT,
	itemAction: win.UINT,
	itemState:  win.UINT,
	hwndItem:   win.HWND,
	hDC:        win.HDC,
	rcItem:     win.RECT,
	itemData:   win.ULONG_PTR,
}

@(private = "file")
CWP_Struct :: struct {
	lParam:  win.LPARAM,
	wParam:  win.WPARAM,
	message: win.UINT,
	hwnd:    win.HWND,
}

@(private = "file")
Log_Font_W :: struct {
	lfHeight:         win.LONG,
	lfWidth:          win.LONG,
	lfEscapement:     win.LONG,
	lfOrientation:    win.LONG,
	lfWeight:         win.LONG,
	lfItalic:         u8,
	lfUnderline:      u8,
	lfStrikeOut:      u8,
	lfCharSet:        u8,
	lfOutPrecision:   u8,
	lfClipPrecision:  u8,
	lfQuality:        u8,
	lfPitchAndFamily: u8,
	lfFaceName:       [32]u16,
}

@(private = "file")
Non_Client_Metrics_W :: struct {
	cbSize:             win.UINT,
	iBorderWidth:       i32,
	iScrollWidth:       i32,
	iScrollHeight:      i32,
	iCaptionWidth:      i32,
	iCaptionHeight:     i32,
	lfCaptionFont:      Log_Font_W,
	iSmCaptionWidth:    i32,
	iSmCaptionHeight:   i32,
	lfSmCaptionFont:    Log_Font_W,
	iMenuWidth:         i32,
	iMenuHeight:        i32,
	lfMenuFont:         Log_Font_W,
	lfStatusFont:       Log_Font_W,
	lfMessageFont:      Log_Font_W,
	iPaddedBorderWidth: i32,
}

@(private = "file")
Text_Metric_W :: struct {
	tmHeight:           win.LONG,
	tmAscent:           win.LONG,
	tmDescent:          win.LONG,
	tmInternalLeading:  win.LONG,
	tmExternalLeading:  win.LONG,
	tmAveCharWidth:     win.LONG,
	tmMaxCharWidth:     win.LONG,
	tmWeight:           win.LONG,
	tmOverhang:         win.LONG,
	tmDigitizedAspectX: win.LONG,
	tmDigitizedAspectY: win.LONG,
	tmFirstChar:        u16,
	tmLastChar:         u16,
	tmDefaultChar:      u16,
	tmBreakChar:        u16,
	tmItalic:           u8,
	tmUnderlined:       u8,
	tmStruckOut:        u8,
	tmPitchAndFamily:   u8,
	tmCharSet:          u8,
}

@(private = "file")
Bitmap_Info_Header :: struct {
	biSize:          win.DWORD,
	biWidth:         win.LONG,
	biHeight:        win.LONG,
	biPlanes:        win.WORD,
	biBitCount:      win.WORD,
	biCompression:   win.DWORD,
	biSizeImage:     win.DWORD,
	biXPelsPerMeter: win.LONG,
	biYPelsPerMeter: win.LONG,
	biClrUsed:       win.DWORD,
	biClrImportant:  win.DWORD,
}

@(private = "file")
Bitmap_Info :: struct {
	bmiHeader: Bitmap_Info_Header,
	bmiColors: [1]win.DWORD,
}

@(private = "file")
RTL_OSVERSIONINFOW :: struct {
	dwOSVersionInfoSize: win.DWORD,
	dwMajorVersion:      win.DWORD,
	dwMinorVersion:      win.DWORD,
	dwBuildNumber:       win.DWORD,
	dwPlatformId:        win.DWORD,
	szCSDVersion:        [128]u16,
}

// ---- Dynamic user32 / gdi32 / ntdll entry points ---------------------------

@(private = "file")
Menu_Procs :: struct {
	loaded:                     bool,
	ready:                      bool,
	is_win11:                   bool,
	gdi32_mod:                  win.HMODULE,

	// user32
	SetMenuItemInfoW:           proc "system" (hmenu: win.HMENU, item: win.UINT, fByPos: win.BOOL, lpmii: ^Menu_Item_Info_W) -> win.BOOL,
	SetMenuInfo:                proc "system" (hmenu: win.HMENU, lpcmi: ^Menu_Info) -> win.BOOL,
	DrawTextW:                  proc "system" (hdc: win.HDC, lpchText: win.LPCWSTR, cchText: i32, lprc: ^win.RECT, format: win.UINT) -> i32,
	FillRect:                   proc "system" (hdc: win.HDC, lprc: ^win.RECT, hbr: win.HBRUSH) -> i32,
	GetWindowDC:                proc "system" (hwnd: win.HWND) -> win.HDC,
	SetWindowsHookExW:          proc "system" (idHook: i32, lpfn: rawptr, hmod: win.HMODULE, dwThreadId: win.DWORD) -> win.HHOOK,
	UnhookWindowsHookEx:        proc "system" (hhk: win.HHOOK) -> win.BOOL,
	CallNextHookEx:             proc "system" (hhk: win.HHOOK, nCode: i32, wParam: win.WPARAM, lParam: win.LPARAM) -> win.LRESULT,
	GetClassLongPtrW:           proc "system" (hwnd: win.HWND, nIndex: i32) -> uintptr,
	SetClassLongPtrW:           proc "system" (hwnd: win.HWND, nIndex: i32, dwNewLong: uintptr) -> uintptr,
	CallWindowProcW:            proc "system" (lpPrevWndFunc: rawptr, hwnd: win.HWND, msg: win.UINT, wParam: win.WPARAM, lParam: win.LPARAM) -> win.LRESULT,
	SystemParametersInfoForDpi: proc "system" (uiAction: win.UINT, uiParam: win.UINT, pvParam: rawptr, fWinIni: win.UINT, dpi: win.UINT) -> win.BOOL,

	// gdi32 (dynamically loaded to keep static PE imports within PE_WHITELIST)
	CreateSolidBrush:           proc "system" (color: win.DWORD) -> win.HBRUSH,
	DeleteObject:               proc "system" (ho: win.HGDIOBJ) -> win.BOOL,
	SelectObject:               proc "system" (hdc: win.HDC, h: win.HGDIOBJ) -> win.HGDIOBJ,
	CreateFontIndirectW:        proc "system" (lplf: ^Log_Font_W) -> win.HFONT,
	CreateCompatibleDC:         proc "system" (hdc: win.HDC) -> win.HDC,
	DeleteDC:                   proc "system" (hdc: win.HDC) -> win.BOOL,
	CreateDIBSection:           proc "system" (hdc: win.HDC, pbmi: ^Bitmap_Info, usage: win.UINT, ppvBits: ^rawptr, hSection: win.HANDLE, offset: win.DWORD) -> win.HBITMAP,
	BitBlt:                     proc "system" (hdc: win.HDC, x, y, cx, cy: i32, hdcSrc: win.HDC, x1, y1: i32, rop: win.DWORD) -> win.BOOL,
	GdiFlush:                   proc "system" () -> win.BOOL,
	SetBkMode:                  proc "system" (hdc: win.HDC, mode: i32) -> i32,
	SetTextColor:               proc "system" (hdc: win.HDC, color: win.DWORD) -> win.DWORD,
	GetTextMetricsW:            proc "system" (hdc: win.HDC, lptm: ^Text_Metric_W) -> win.BOOL,
	GetTextFaceW:               proc "system" (hdc: win.HDC, c: i32, lpName: [^]u16) -> i32,
	ExcludeClipRect:            proc "system" (hdc: win.HDC, left, top, right, bottom: i32) -> i32,
	SaveDC:                     proc "system" (hdc: win.HDC) -> i32,
	RestoreDC:                  proc "system" (hdc: win.HDC, nSavedDC: i32) -> win.BOOL,
	GetLayout:                  proc "system" (hdc: win.HDC) -> win.DWORD,
}

@(private = "file")
g_mp: Menu_Procs

@(private = "file")
fluent_procs_init :: proc() -> bool {
	if g_mp.loaded {
		return g_mp.ready
	}
	g_mp.loaded = true

	// Check Windows 11 (build >= 22000) via ntdll!RtlGetVersion.
	if ntdll := win.GetModuleHandleW("ntdll.dll"); ntdll != nil {
		Rtl_Get_Version :: proc "system" (info: ^RTL_OSVERSIONINFOW) -> i32
		if fn := transmute(Rtl_Get_Version)win.GetProcAddress(ntdll, "RtlGetVersion"); fn != nil {
			ver: RTL_OSVERSIONINFOW
			ver.dwOSVersionInfoSize = size_of(ver)
			if fn(&ver) == 0 {
				g_mp.is_win11 = ver.dwMajorVersion > 10 || (ver.dwMajorVersion == 10 && ver.dwBuildNumber >= 22000)
			}
		}
	}
	if !g_mp.is_win11 {
		return false
	}

	u32 := win.GetModuleHandleW("user32.dll")
	if u32 == nil {
		return false
	}
	g32 := win.LoadLibraryW("gdi32.dll")
	if g32 == nil {
		return false
	}
	g_mp.gdi32_mod = g32

	g_mp.SetMenuItemInfoW           = auto_cast win.GetProcAddress(u32, "SetMenuItemInfoW")
	g_mp.SetMenuInfo                = auto_cast win.GetProcAddress(u32, "SetMenuInfo")
	g_mp.DrawTextW                  = auto_cast win.GetProcAddress(u32, "DrawTextW")
	g_mp.FillRect                   = auto_cast win.GetProcAddress(u32, "FillRect")
	g_mp.GetWindowDC                = auto_cast win.GetProcAddress(u32, "GetWindowDC")
	g_mp.SetWindowsHookExW          = auto_cast win.GetProcAddress(u32, "SetWindowsHookExW")
	g_mp.UnhookWindowsHookEx        = auto_cast win.GetProcAddress(u32, "UnhookWindowsHookEx")
	g_mp.CallNextHookEx             = auto_cast win.GetProcAddress(u32, "CallNextHookEx")
	g_mp.GetClassLongPtrW           = auto_cast win.GetProcAddress(u32, "GetClassLongPtrW")
	g_mp.SetClassLongPtrW           = auto_cast win.GetProcAddress(u32, "SetClassLongPtrW")
	g_mp.CallWindowProcW            = auto_cast win.GetProcAddress(u32, "CallWindowProcW")
	g_mp.SystemParametersInfoForDpi = auto_cast win.GetProcAddress(u32, "SystemParametersInfoForDpi")

	g_mp.CreateSolidBrush           = auto_cast win.GetProcAddress(g32, "CreateSolidBrush")
	g_mp.DeleteObject               = auto_cast win.GetProcAddress(g32, "DeleteObject")
	g_mp.SelectObject               = auto_cast win.GetProcAddress(g32, "SelectObject")
	g_mp.CreateFontIndirectW        = auto_cast win.GetProcAddress(g32, "CreateFontIndirectW")
	g_mp.CreateCompatibleDC         = auto_cast win.GetProcAddress(g32, "CreateCompatibleDC")
	g_mp.DeleteDC                   = auto_cast win.GetProcAddress(g32, "DeleteDC")
	g_mp.CreateDIBSection           = auto_cast win.GetProcAddress(g32, "CreateDIBSection")
	g_mp.BitBlt                     = auto_cast win.GetProcAddress(g32, "BitBlt")
	g_mp.GdiFlush                   = auto_cast win.GetProcAddress(g32, "GdiFlush")
	g_mp.SetBkMode                  = auto_cast win.GetProcAddress(g32, "SetBkMode")
	g_mp.SetTextColor               = auto_cast win.GetProcAddress(g32, "SetTextColor")
	g_mp.GetTextMetricsW            = auto_cast win.GetProcAddress(g32, "GetTextMetricsW")
	g_mp.GetTextFaceW               = auto_cast win.GetProcAddress(g32, "GetTextFaceW")
	g_mp.ExcludeClipRect            = auto_cast win.GetProcAddress(g32, "ExcludeClipRect")
	g_mp.SaveDC                     = auto_cast win.GetProcAddress(g32, "SaveDC")
	g_mp.RestoreDC                  = auto_cast win.GetProcAddress(g32, "RestoreDC")
	g_mp.GetLayout                  = auto_cast win.GetProcAddress(g32, "GetLayout")

	g_mp.ready =
		g_mp.SetMenuItemInfoW != nil &&
		g_mp.SetMenuInfo != nil &&
		g_mp.DrawTextW != nil &&
		g_mp.FillRect != nil &&
		g_mp.GetWindowDC != nil &&
		g_mp.SetWindowsHookExW != nil &&
		g_mp.UnhookWindowsHookEx != nil &&
		g_mp.CallNextHookEx != nil &&
		g_mp.GetClassLongPtrW != nil &&
		g_mp.SetClassLongPtrW != nil &&
		g_mp.CallWindowProcW != nil &&
		g_mp.CreateSolidBrush != nil &&
		g_mp.DeleteObject != nil &&
		g_mp.SelectObject != nil &&
		g_mp.CreateFontIndirectW != nil &&
		g_mp.CreateCompatibleDC != nil &&
		g_mp.DeleteDC != nil &&
		g_mp.CreateDIBSection != nil &&
		g_mp.BitBlt != nil &&
		g_mp.GdiFlush != nil &&
		g_mp.SetBkMode != nil &&
		g_mp.SetTextColor != nil &&
		g_mp.GetTextMetricsW != nil &&
		g_mp.GetTextFaceW != nil &&
		g_mp.ExcludeClipRect != nil &&
		g_mp.SaveDC != nil &&
		g_mp.RestoreDC != nil &&
		g_mp.GetLayout != nil
	return g_mp.ready
}

// ---- Win11 Fluent popup state (UI thread only during TrackPopupMenu) -------

@(private = "file")
Fluent_Palette :: struct {
	back:       u32, // COLORREF 0x00BBGGRR
	plate:      u32,
	text:       u32,
	plate_text: u32,
	secondary:  u32,
	disabled:   u32,
	line:       u32,
	border:     u32,
}

@(private = "file")
Fluent_Look :: struct {
	label:      string,
	accel:      string,
	separator:  bool,
	submenu:    bool,
	radio:      bool,
	has_marks:  bool,
	first:      bool,
	last:       bool,
	menu:       win.HMENU,
	req_width:  i32,
	dpi:        i32,
}

@(private = "file")
Fluent_Subclassed :: struct {
	hwnd:     win.HWND,
	old_proc: rawptr,
	border:   win.HBRUSH,
}

@(private = "file")
Fluent_Session :: struct {
	active:       bool,
	dpi:          i32,
	palette:      Fluent_Palette,
	back_brush:   win.HBRUSH,
	font_text:    win.HFONT,
	font_accel:   win.HFONT,
	font_glyphs:  win.HFONT,
	looks:        [dynamic]Fluent_Look,
	hook:         win.HHOOK,
	subclasses:   [dynamic]Fluent_Subclassed,
	// Learned extra width Windows appends past WM_MEASUREITEM's requested width,
	// cached across popups at the same DPI (matches MyGo learnMenuExtra).
	extra_dpi:    i32,
	extra_width:  i32,
	has_extra:    bool,
}

@(private = "file")
g_fluent: Fluent_Session

@(private = "file")
apps_use_dark_theme :: proc() -> bool {
	val: win.DWORD = 1
	sz := win.DWORD(size_of(val))
	status := win.RegGetValueW(
		win.HKEY_CURRENT_USER,
		"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
		"AppsUseLightTheme",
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
fluent_palette :: proc(dark: bool) -> Fluent_Palette {
	if dark {
		return Fluent_Palette{
			back       = 0x002C2C2C,
			plate      = 0x00383838,
			text       = 0x00FFFFFF,
			plate_text = 0x00FFFFFF,
			secondary  = 0x00CFCFCF,
			disabled   = 0x00787878,
			line       = 0x003D3D3D,
			border     = 0x00414141,
		}
	}
	return Fluent_Palette{
		back       = 0x00F9F9F9,
		plate      = 0x00F0F0F0,
		text       = 0x001A1A1A,
		plate_text = 0x001A1A1A,
		secondary  = 0x005F5F5F,
		disabled   = 0x009F9F9F,
		line       = 0x00EAEAEA,
		border     = 0x00E0E0E0,
	}
}

@(private = "file")
fluent_to_px :: proc(dip, dpi: i32) -> i32 {
	return i32(math.round(f64(dip) * f64(dpi) / 96.0))
}

@(private = "file")
dib_color :: proc(c: u32) -> u32 {
	// COLORREF 0x00BBGGRR -> DIB 0x00RRGGBB
	return ((c & 0xFF) << 16) | (c & 0xFF00) | ((c >> 16) & 0xFF)
}

@(private = "file")
dib_blend :: proc(fg, bg: u32, t: f64) -> u32 {
	k := clamp(t, 0.0, 1.0)
	mix_ch :: proc(a, b: u32, shift: uint, k: f64) -> u32 {
		x := f64((a >> shift) & 0xFF)
		y := f64((b >> shift) & 0xFF)
		return u32(math.round(y + (x - y) * k)) << shift
	}
	return mix_ch(fg, bg, 16, k) | mix_ch(fg, bg, 8, k) | mix_ch(fg, bg, 0, k)
}

@(private = "file")
rounded_coverage :: proc(x, y: f64, r: win.RECT, radius: f64) -> f64 {
	cx := min(max(x, f64(r.left) + radius), f64(r.right) - radius)
	cy := min(max(y, f64(r.top) + radius), f64(r.bottom) - radius)
	dx := x - cx
	dy := y - cy
	d := math.sqrt(dx * dx + dy * dy)
	return min(max(radius - d + 0.5, 0.0), 1.0)
}

@(private = "file")
copy_utf16_face :: proc(dst: []u16, name: string) {
	for i in 0 ..< len(dst) {
		dst[i] = 0
	}
	w := win.utf8_to_utf16_alloc(name, context.temp_allocator)
	n := min(len(w), len(dst) - 1)
	for i in 0 ..< n {
		dst[i] = w[i]
	}
}

@(private = "file")
font_face_matches :: proc(font: win.HFONT, expected: string) -> bool {
	if font == nil {
		return false
	}
	dc := win.GetDC(nil)
	if dc == nil {
		return false
	}
	defer win.ReleaseDC(nil, dc)
	old := g_mp.SelectObject(dc, win.HGDIOBJ(font))
	defer g_mp.SelectObject(dc, old)
	buf: [64]u16
	n := g_mp.GetTextFaceW(dc, i32(len(buf)), &buf[0])
	if n <= 0 {
		return false
	}
	// Strip trailing null if returned in count.
	cnt := int(n)
	for cnt > 0 && buf[cnt - 1] == 0 {
		cnt -= 1
	}
	actual, err := win.utf16_to_utf8_alloc(buf[:cnt], context.temp_allocator)
	if err != nil {
		return false
	}
	return strings.equal_fold(actual, expected)
}

@(private = "file")
fluent_create_fonts :: proc(dpi: i32) {
	lf := Log_Font_W{
		lfHeight = -fluent_to_px(12, dpi),
		lfWeight = 400,
	}
	copy_utf16_face(lf.lfFaceName[:], "Segoe UI")

	ncm: Non_Client_Metrics_W
	ncm.cbSize = size_of(ncm)
	got_ncm := false
	if g_mp.SystemParametersInfoForDpi != nil {
		if g_mp.SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, ncm.cbSize, &ncm, 0, win.UINT(dpi)) {
			lf = ncm.lfMenuFont
			got_ncm = true
		}
	}
	if !got_ncm {
		if SystemParametersInfoW(SPI_GETNONCLIENTMETRICS, ncm.cbSize, &ncm, 0) {
			lf = ncm.lfMenuFont
		}
	}

	// Detect whether the system menu font is Segoe UI (English/Latin locales) or
	// another family such as Microsoft YaHei UI (CJK Windows): preserve CJK face
	// for labels while using Segoe UI Variable Small for shortcuts (MyGo parity).
	face_len := 0
	for face_len < len(lf.lfFaceName) && lf.lfFaceName[face_len] != 0 {
		face_len += 1
	}
	menu_face_name, _ := win.utf16_to_utf8_alloc(lf.lfFaceName[:face_len], context.temp_allocator)
	is_segoe := strings.equal_fold(menu_face_name, "Segoe UI")

	make_font :: proc(base_lf: Log_Font_W, size_dip: f64, variable_face: string, try_winui: bool) -> win.HFONT {
		v := base_lf
		v.lfHeight = i32(math.round(f64(base_lf.lfHeight) * size_dip / 12.0))
		if try_winui {
			copy_utf16_face(v.lfFaceName[:], variable_face)
			f := g_mp.CreateFontIndirectW(&v)
			if f != nil && font_face_matches(f, variable_face) {
				return f
			}
			if f != nil {
				g_mp.DeleteObject(win.HGDIOBJ(f))
			}
			v.lfFaceName = base_lf.lfFaceName
		}
		return g_mp.CreateFontIndirectW(&v)
	}

	g_fluent.font_text = make_font(lf, FLUENT_LABEL_SIZE, "Segoe UI Variable Text", is_segoe)
	g_fluent.font_accel = make_font(lf, FLUENT_ACCEL_SIZE, "Segoe UI Variable Small", true)

	glyph_lf := Log_Font_W{
		lfHeight = -fluent_to_px(FLUENT_GLYPH_SIZE, dpi),
		lfWeight = 400,
	}
	copy_utf16_face(glyph_lf.lfFaceName[:], "Segoe Fluent Icons")
	gf := g_mp.CreateFontIndirectW(&glyph_lf)
	if gf == nil || !font_face_matches(gf, "Segoe Fluent Icons") {
		if gf != nil {
			g_mp.DeleteObject(win.HGDIOBJ(gf))
		}
		copy_utf16_face(glyph_lf.lfFaceName[:], "Segoe MDL2 Assets")
		gf = g_mp.CreateFontIndirectW(&glyph_lf)
	}
	g_fluent.font_glyphs = gf
}

@(private = "file")
fluent_destroy_resources :: proc() {
	if g_fluent.hook != nil {
		g_mp.UnhookWindowsHookEx(g_fluent.hook)
		g_fluent.hook = nil
	}
	for sc in g_fluent.subclasses {
		if sc.hwnd != nil && sc.old_proc != nil {
			win.SetWindowLongPtrW(sc.hwnd, GWLP_WNDPROC, int(uintptr(sc.old_proc)))
		}
	}
	clear(&g_fluent.subclasses)
	clear(&g_fluent.looks)
	if g_fluent.back_brush != nil {
		g_mp.DeleteObject(win.HGDIOBJ(g_fluent.back_brush))
		g_fluent.back_brush = nil
	}
	if g_fluent.font_text != nil {
		g_mp.DeleteObject(win.HGDIOBJ(g_fluent.font_text))
		g_fluent.font_text = nil
	}
	if g_fluent.font_accel != nil {
		g_mp.DeleteObject(win.HGDIOBJ(g_fluent.font_accel))
		g_fluent.font_accel = nil
	}
	if g_fluent.font_glyphs != nil {
		g_mp.DeleteObject(win.HGDIOBJ(g_fluent.font_glyphs))
		g_fluent.font_glyphs = nil
	}
	g_fluent.active = false
}

@(private = "file")
fluent_text_width :: proc(dc: win.HDC, font: win.HFONT, text: string) -> i32 {
	if text == "" || font == nil {
		return 0
	}
	old := g_mp.SelectObject(dc, win.HGDIOBJ(font))
	defer g_mp.SelectObject(dc, old)
	rc: win.RECT
	ws := win.utf8_to_wstring(text)
	g_mp.DrawTextW(dc, ws, -1, &rc, DT_CALCRECT | DT_SINGLELINE)
	return rc.right - rc.left
}

@(private = "file")
fluent_padding :: proc(l: ^Fluent_Look, dpi: i32) -> (top, bottom: i32) {
	if l.first {
		top = fluent_to_px(FLUENT_EDGE, dpi)
	}
	if l.last {
		bottom = fluent_to_px(FLUENT_EDGE, dpi)
	}
	return
}

@(private = "file")
fluent_item_width :: proc(l: ^Fluent_Look, dpi: i32) -> i32 {
	dc := win.GetDC(nil)
	if dc == nil {
		return fluent_to_px(140, dpi)
	}
	defer win.ReleaseDC(nil, dc)
	w := fluent_to_px(FLUENT_INSET + FLUENT_PADDING, dpi) * 2 + fluent_text_width(dc, g_fluent.font_text, l.label)
	if l.has_marks {
		w += fluent_to_px(FLUENT_MARK_COL, dpi)
	}
	if l.accel != "" {
		w += fluent_to_px(FLUENT_ACCEL_GAP, dpi) + fluent_text_width(dc, g_fluent.font_accel, l.accel)
	}
	if l.submenu {
		w += fluent_to_px(FLUENT_CHEVRON_GAP + FLUENT_CHEVRON_W, dpi)
	}
	return w
}

@(private = "file")
fluent_learn_extra :: proc(l: ^Fluent_Look, dpi, drawn_w: i32) {
	widest: i32 = 0
	for &o in g_fluent.looks {
		if o.menu != l.menu {
			continue
		}
		if o.dpi != dpi {
			return
		}
		if o.req_width > widest {
			widest = o.req_width
		}
	}
	extra := drawn_w - widest
	if extra < 0 {
		return
	}
	if g_fluent.has_extra && g_fluent.extra_dpi == dpi && g_fluent.extra_width <= extra {
		return
	}
	g_fluent.extra_dpi = dpi
	g_fluent.extra_width = extra
	g_fluent.has_extra = true
}

@(private = "file")
fluent_measure_item :: proc(l: ^Fluent_Look, mis: ^Measure_Item_Struct) {
	dpi := g_fluent.dpi
	top, bottom := fluent_padding(l, dpi)
	l.dpi = dpi
	if l.separator {
		l.req_width = 0
		mis.itemWidth = 0
		mis.itemHeight = win.UINT(fluent_to_px(FLUENT_SEP_H, dpi) + top + bottom)
		return
	}
	w := fluent_item_width(l, dpi)
	if g_fluent.has_extra && g_fluent.extra_dpi == dpi {
		w = max(w - g_fluent.extra_width, 0)
	}
	l.req_width = w
	mis.itemWidth = win.UINT(w)
	mis.itemHeight = win.UINT(fluent_to_px(FLUENT_ITEM_H, dpi) + top + bottom)
}

@(private = "file")
fluent_draw_item :: proc(l: ^Fluent_Look, d: ^Draw_Item_Struct) {
	dpi := g_fluent.dpi
	p := g_fluent.palette
	r := d.rcItem
	w := r.right - r.left
	h := r.bottom - r.top
	if w <= 0 || h <= 0 {
		return
	}
	fluent_learn_extra(l, dpi, w)

	state := d.itemState
	selected := (state & ODS_SELECTED) != 0 && !l.separator
	disabled := (state & (ODS_GRAYED | ODS_DISABLED)) != 0
	checked := (state & ODS_CHECKED) != 0
	inset := fluent_to_px(FLUENT_INSET, dpi)
	top, bottom := fluent_padding(l, dpi)
	margin := fluent_to_px(FLUENT_ITEM_MARGIN, dpi)
	radius := f64(fluent_to_px(FLUENT_RADIUS, dpi))

	// Offscreen 32-bit top-down DIB for crisp antialiased rounded hover plate + ClearType text.
	mem_dc := g_mp.CreateCompatibleDC(d.hDC)
	if mem_dc == nil {
		return
	}
	defer g_mp.DeleteDC(mem_dc)

	bi := Bitmap_Info{
		bmiHeader = Bitmap_Info_Header{
			biSize        = size_of(Bitmap_Info_Header),
			biWidth       = w,
			biHeight      = -h, // top-down
			biPlanes      = 1,
			biBitCount    = 32,
			biCompression = BI_RGB,
		},
	}
	bits_ptr: rawptr
	hbmp := g_mp.CreateDIBSection(mem_dc, &bi, DIB_RGB_COLORS, &bits_ptr, nil, 0)
	if hbmp == nil || bits_ptr == nil {
		return
	}
	defer g_mp.DeleteObject(win.HGDIOBJ(hbmp))
	old_bmp := g_mp.SelectObject(mem_dc, win.HGDIOBJ(hbmp))
	defer g_mp.SelectObject(mem_dc, old_bmp)

	px := ([^]u32)(bits_ptr)[:int(w * h)]
	bg_dib := dib_color(p.back)
	for i in 0 ..< len(px) {
		px[i] = bg_dib
	}

	if selected {
		plate := win.RECT{inset, top + margin, w - inset, h - bottom - margin}
		fg_dib := dib_color(p.plate)
		y0 := max(plate.top, 0)
		y1 := min(plate.bottom, h)
		x0 := max(plate.left, 0)
		x1 := min(plate.right, w)
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				cov := rounded_coverage(f64(x) + 0.5, f64(y) + 0.5, plate, radius)
				if cov > 0 {
					px[int(y) * int(w) + int(x)] = dib_blend(fg_dib, bg_dib, cov)
				}
			}
		}
	}

	g_mp.GdiFlush()

	inner := win.RECT{0, top, w, h - bottom}
	if l.separator {
		thick := max(fluent_to_px(1, dpi), 1)
		y := inner.top + (inner.bottom - inner.top - thick) / 2
		line_rc := win.RECT{inner.left + inset, y, inner.right - inset, y + thick}
		line_br := g_mp.CreateSolidBrush(p.line)
		if line_br != nil {
			g_mp.FillRect(mem_dc, &line_rc, line_br)
			g_mp.DeleteObject(win.HGDIOBJ(line_br))
		}
	} else {
		fore := selected ? p.plate_text : p.text
		secondary := p.secondary
		if disabled {
			fore = p.disabled
			secondary = p.disabled
		}
		g_mp.SetBkMode(mem_dc, TRANSPARENT_BK)

		x := inner.left + fluent_to_px(FLUENT_INSET + FLUENT_PADDING, dpi)
		right := inner.right - fluent_to_px(FLUENT_INSET + FLUENT_PADDING, dpi)

		draw_glyph :: proc(dc: win.HDC, glyph: u16, box: win.RECT, color: u32) {
			if g_fluent.font_glyphs == nil {
				return
			}
			old_f := g_mp.SelectObject(dc, win.HGDIOBJ(g_fluent.font_glyphs))
			g_mp.SetTextColor(dc, color)
			ch := [2]u16{glyph, 0}
			b := box
			g_mp.DrawTextW(dc, cstring16(&ch[0]), 1, &b, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX)
			g_mp.SelectObject(dc, old_f)
		}

		if l.has_marks {
			if checked {
				g := l.radio ? GLYPH_BULLET : GLYPH_CHECK
				draw_glyph(mem_dc, g, win.RECT{x, inner.top, x + fluent_to_px(16, dpi), inner.bottom}, fore)
			}
			x += fluent_to_px(FLUENT_MARK_COL, dpi)
		}

		if l.submenu {
			rtl_dc := (g_mp.GetLayout(d.hDC) & LAYOUT_RTL) != 0
			g := rtl_dc ? GLYPH_CHEVRON_L : GLYPH_CHEVRON_R
			draw_glyph(mem_dc, g, win.RECT{right - fluent_to_px(FLUENT_CHEVRON_W, dpi), inner.top, right, inner.bottom}, fore)
		}

		old_font := g_mp.SelectObject(mem_dc, win.HGDIOBJ(g_fluent.font_text))
		defer g_mp.SelectObject(mem_dc, old_font)

		flags := win.UINT(DT_SINGLELINE | DT_NOCLIP)
		if (state & ODS_NOACCEL) != 0 {
			flags |= DT_HIDEPREFIX
		}
		g_mp.SetTextColor(mem_dc, fore)

		label_tm: Text_Metric_W
		g_mp.GetTextMetricsW(mem_dc, &label_tm)
		y := inner.top + (inner.bottom - inner.top - label_tm.tmHeight) / 2
		text_rc := win.RECT{x, y, right, y + label_tm.tmHeight}
		ws := win.utf8_to_wstring(l.label)
		g_mp.DrawTextW(mem_dc, ws, -1, &text_rc, flags)

		if l.accel != "" && g_fluent.font_accel != nil {
			g_mp.SelectObject(mem_dc, win.HGDIOBJ(g_fluent.font_accel))
			accel_tm: Text_Metric_W
			g_mp.GetTextMetricsW(mem_dc, &accel_tm)
			ay := y + label_tm.tmAscent - accel_tm.tmAscent
			accel_rc := win.RECT{x, ay, right, ay + accel_tm.tmHeight}
			g_mp.SetTextColor(mem_dc, secondary)
			aws := win.utf8_to_wstring(l.accel)
			g_mp.DrawTextW(mem_dc, aws, -1, &accel_rc, DT_SINGLELINE | DT_RIGHT | DT_NOPREFIX | DT_NOCLIP)
		}
	}

	g_mp.GdiFlush()
	g_mp.BitBlt(d.hDC, r.left, r.top, w, h, mem_dc, 0, 0, SRCCOPY)
	// Suppress Win32's default submenu arrow painted after WM_DRAWITEM.
	g_mp.ExcludeClipRect(d.hDC, r.left, r.top, r.right, r.bottom)
}

@(private = "file")
fluent_paint_menu_border :: proc(hwnd: win.HWND, dc: win.HDC, brush: win.HBRUSH) {
	if dc == nil || brush == nil {
		return
	}
	wrc, crc: win.RECT
	win.GetWindowRect(hwnd, &wrc)
	win.GetClientRect(hwnd, &crc)
	origin: win.POINT
	win.ClientToScreen(hwnd, &origin)
	x := origin.x - wrc.left
	y := origin.y - wrc.top
	if (win.DWORD(win.GetWindowLongPtrW(hwnd, GWL_EXSTYLE)) & WS_EX_LAYOUTRTL) != 0 {
		x = wrc.right - origin.x
	}
	saved := g_mp.SaveDC(dc)
	g_mp.ExcludeClipRect(dc, x, y, x + crc.right, y + crc.bottom)
	all := win.RECT{0, 0, wrc.right - wrc.left, wrc.bottom - wrc.top}
	g_mp.FillRect(dc, &all, brush)
	g_mp.RestoreDC(dc, saved)
}

@(private = "file")
fluent_menu_subclass_proc :: proc "system" (hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	idx := -1
	for sc, i in g_fluent.subclasses {
		if sc.hwnd == hwnd {
			idx = i
			break
		}
	}
	if idx < 0 {
		return win.DefWindowProcW(hwnd, msg, wparam, lparam)
	}
	old_proc := g_fluent.subclasses[idx].old_proc
	border_br := g_fluent.subclasses[idx].border

	switch msg {
	case WM_NCPAINT:
		if border_br != nil {
			dc := g_mp.GetWindowDC(hwnd)
			fluent_paint_menu_border(hwnd, dc, border_br)
			win.ReleaseDC(hwnd, dc)
			return 0
		}
	case WM_PRINT:
		res := g_mp.CallWindowProcW(old_proc, hwnd, msg, wparam, lparam)
		if border_br != nil && (uintptr(lparam) & PRF_NONCLIENT) != 0 {
			fluent_paint_menu_border(hwnd, win.HDC(uintptr(wparam)), border_br)
		}
		return res
	case WM_NCDESTROY:
		win.SetWindowLongPtrW(hwnd, GWLP_WNDPROC, int(uintptr(old_proc)))
		unordered_remove(&g_fluent.subclasses, idx)
	}
	return g_mp.CallWindowProcW(old_proc, hwnd, msg, wparam, lparam)
}

@(private = "file")
fluent_menu_cwp_hook :: proc "system" (code: i32, wparam: win.WPARAM, lparam: win.LPARAM) -> win.LRESULT {
	context = runtime.default_context()
	if code >= 0 && g_fluent.active {
		cwp := (^CWP_Struct)(uintptr(lparam))
		if cwp != nil && cwp.message == WM_CREATE {
			if g_mp.GetClassLongPtrW(cwp.hwnd, GCW_ATOM) == MENU_CLASS_ATOM {
				// Round to Win11 OverlayCornerRadius (8px), set subtle 1px DWM
				// border, and strip legacy CS_DROPSHADOW.
				pref := i32(DWMWCP_ROUND)
				DwmSetWindowAttribute(cwp.hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &pref, size_of(pref))
				border := g_fluent.palette.border
				DwmSetWindowAttribute(cwp.hwnd, DWMWA_BORDER_COLOR, &border, size_of(border))
				style := g_mp.GetClassLongPtrW(cwp.hwnd, GCL_STYLE)
				if (style & CS_DROPSHADOW) != 0 {
					g_mp.SetClassLongPtrW(cwp.hwnd, GCL_STYLE, style & ~uintptr(CS_DROPSHADOW))
				}
				// Subclass once to paint out the classic GDI non-client frame.
				already := false
				for sc in g_fluent.subclasses {
					if sc.hwnd == cwp.hwnd {
						already = true
						break
					}
				}
				if !already {
					old := win.SetWindowLongPtrW(cwp.hwnd, GWLP_WNDPROC, int(uintptr(rawptr(fluent_menu_subclass_proc))))
					if old != 0 {
						append(&g_fluent.subclasses, Fluent_Subclassed{
							hwnd     = cwp.hwnd,
							old_proc = rawptr(uintptr(old)),
							border   = g_fluent.back_brush,
						})
					}
				}
			}
		}
	}
	return g_mp.CallNextHookEx(nil, code, wparam, lparam)
}

// ---- Backend registration & menu construction ------------------------------

@(private)
menu_register :: proc() {
	odui_core.menu_native_install(odui_core.Menu_Native_Backend{
		popup            = menu_popup_backend,
		install_app_menu = menu_install_app_items,
	})
}

// menu_window_attach is called by create_window after the HWND exists. It
// registers the process-wide presenter and records the menu-bar window.
menu_window_attach :: proc(hwnd: win.HWND) {
	g_menu_hwnd = hwnd
	menu_register()
}

// menu_window_detach removes the app menu and the presenter before the window
// is destroyed, so a stale HWND can never be targeted by a popup.
menu_window_detach :: proc(hwnd: win.HWND) {
	if hwnd != g_menu_hwnd {
		return
	}
	if g_menu_app != nil {
		win.SetMenu(hwnd, nil)
		win.DestroyMenu(g_menu_app)
		g_menu_app = nil
	}
	g_menu_hwnd = nil
	odui_core.menu_native_uninstall()
}

@(private)
menu_flags :: proc(item: odui_core.Menu_Item) -> win.UINT {
	flags := win.UINT(win.MF_STRING)
	if item.disabled {
		flags |= win.MF_GRAYED
	}
	if item.checked {
		flags |= win.MF_CHECKED
	}
	return flags
}

@(private = "file")
menu_set_owner_draw :: proc(menu: win.HMENU, pos: int, l: Fluent_Look) -> int {
	append(&g_fluent.looks, l)
	idx := len(g_fluent.looks) // 1-based ItemData key (0 means unset)
	ftype := win.UINT(MFT_OWNERDRAW)
	if l.separator {
		ftype |= MFT_SEPARATOR
	} else if l.radio {
		ftype |= MFT_RADIOCHECK
	}
	mii := Menu_Item_Info_W{
		cbSize     = size_of(Menu_Item_Info_W),
		fMask      = MIIM_FTYPE | MIIM_DATA,
		fType      = ftype,
		dwItemData = win.ULONG_PTR(idx),
	}
	g_mp.SetMenuItemInfoW(menu, win.UINT(pos), true, &mii)
	return idx - 1
}

@(private)
menu_fill :: proc(menu: win.HMENU, items: []odui_core.Menu_Item, owner_draw: bool = false) {
	if menu == nil {
		return
	}
	has_marks := false
	for item in items {
		if !item.separator && (item.checked || item.radio) {
			has_marks = true
			break
		}
	}
	first_look := -1
	last_look := -1
	pos := 0
	for i in 0 ..< len(items) {
		item := items[i]
		if item.separator {
			win.AppendMenuW(menu, win.MF_SEPARATOR, 0, nil)
			if owner_draw {
				li := menu_set_owner_draw(menu, pos, Fluent_Look{
					separator = true,
					has_marks = has_marks,
					menu      = menu,
				})
				if first_look < 0 {
					first_look = li
				}
				last_look = li
			}
			pos += 1
			continue
		}
		flags := menu_flags(item)
		if len(item.submenu) > 0 {
			sub := win.CreatePopupMenu()
			if sub != nil {
				menu_fill(sub, item.submenu, owner_draw)
				win.AppendMenuW(
					menu,
					flags | win.MF_POPUP,
					win.UINT_PTR(uintptr(sub)),
					win.utf8_to_wstring(item.label),
				)
				if owner_draw {
					li := menu_set_owner_draw(menu, pos, Fluent_Look{
						label     = item.label,
						submenu   = true,
						has_marks = has_marks,
						menu      = menu,
					})
					if first_look < 0 {
						first_look = li
					}
					last_look = li
				}
				pos += 1
				continue
			}
		}
		id := win.UINT_PTR(0)
		if item.command.id > 0 {
			id = win.UINT_PTR(item.command.id)
		}
		display := item.label
		if item.shortcut != "" {
			display = strings.concatenate({item.label, "\t", item.shortcut}, context.temp_allocator)
		}
		win.AppendMenuW(menu, flags, id, win.utf8_to_wstring(display))
		if owner_draw {
			li := menu_set_owner_draw(menu, pos, Fluent_Look{
				label     = item.label,
				accel     = item.shortcut,
				radio     = item.radio,
				has_marks = has_marks,
				menu      = menu,
			})
			if first_look < 0 {
				first_look = li
			}
			last_look = li
		}
		pos += 1
	}
	if owner_draw && first_look >= 0 && last_look >= 0 {
		g_fluent.looks[first_look].first = true
		g_fluent.looks[last_look].last = true
	}
}

@(private)
menu_popup_backend :: proc(
	items: []odui_core.Menu_Item,
	anchor: [4]f32,
	dpi_scale: f32,
	native_window: rawptr,
) -> odui_core.Menu_Pick {
	hwnd := win.HWND(uintptr(native_window))
	if hwnd == nil {
		hwnd = g_menu_hwnd
	}
	if hwnd == nil {
		return {dismissed = true}
	}
	menu := win.CreatePopupMenu()
	if menu == nil {
		return {dismissed = true}
	}
	defer win.DestroyMenu(menu)

	use_fluent := fluent_procs_init()
	if use_fluent {
		dpi := i32(GetDpiForWindow(hwnd))
		if dpi <= 0 {
			dpi = i32(math.round(96.0 * max(dpi_scale, 1.0)))
		}
		g_fluent.dpi = dpi
		g_fluent.palette = fluent_palette(apps_use_dark_theme())
		g_fluent.back_brush = g_mp.CreateSolidBrush(g_fluent.palette.back)
		fluent_create_fonts(dpi)
		clear(&g_fluent.looks)
		clear(&g_fluent.subclasses)
		g_fluent.active = true
		g_fluent.hook = g_mp.SetWindowsHookExW(
			WH_CALLWNDPROC,
			rawptr(fluent_menu_cwp_hook),
			nil,
			win.GetCurrentThreadId(),
		)
	}
	defer if use_fluent {
		fluent_destroy_resources()
	}

	menu_fill(menu, items, use_fluent)

	pt: win.POINT
	if anchor[2] > anchor[0] && anchor[3] > anchor[1] {
		// Windows screen coordinates are physical pixels, y down. Anchor below
		// the owner rect with the same 4 DIP gap as drawn popover menus.
		gap_px := i32(math.round(4.0 * max(dpi_scale, 1.0)))
		pt = {i32(anchor[0]), i32(anchor[3]) + gap_px}
		win.ClientToScreen(hwnd, &pt)
	} else {
		win.GetCursorPos(&pt)
	}

	cmd := win.TrackPopupMenu(
		menu,
		win.UINT(win.TPM_RETURNCMD | win.TPM_RIGHTBUTTON),
		pt.x, pt.y, 0, hwnd, nil,
	)
	if cmd == 0 {
		return {dismissed = true}
	}
	return {id = int(cmd), picked = true}
}

// menu_handle_message handles Win11 Fluent owner-draw messages sent to the
// owner window while TrackPopupMenu is tracking. Returns handled = true when
// wnd_proc should return `res` directly.
menu_handle_message :: proc(hwnd: win.HWND, msg: win.UINT, wparam: win.WPARAM, lparam: win.LPARAM) -> (res: win.LRESULT, handled: bool) {
	if !g_fluent.active {
		return 0, false
	}
	switch msg {
	case WM_INITMENUPOPUP:
		if ((uintptr(lparam) >> 16) & 0xFFFF) == 0 && g_fluent.back_brush != nil {
			mi := Menu_Info{
				cbSize  = size_of(Menu_Info),
				fMask   = MIM_BACKGROUND,
				hbrBack = g_fluent.back_brush,
			}
			g_mp.SetMenuInfo(win.HMENU(uintptr(wparam)), &mi)
		}
		return 0, false

	case WM_MEASUREITEM:
		mis := (^Measure_Item_Struct)(uintptr(lparam))
		if mis == nil || mis.CtlType != ODT_MENU {
			return 0, false
		}
		idx := int(mis.itemData) - 1
		if idx < 0 || idx >= len(g_fluent.looks) {
			return 0, false
		}
		fluent_measure_item(&g_fluent.looks[idx], mis)
		return 1, true

	case WM_DRAWITEM:
		dis := (^Draw_Item_Struct)(uintptr(lparam))
		if dis == nil || dis.CtlType != ODT_MENU {
			return 0, false
		}
		idx := int(dis.itemData) - 1
		if idx < 0 || idx >= len(g_fluent.looks) {
			return 0, false
		}
		fluent_draw_item(&g_fluent.looks[idx], dis)
		return 1, true
	}
	return 0, false
}

// menu_install_app_items builds and installs the window's menu bar. Top-level
// items with a submenu become drop-downs; a top-level leaf is a direct command.
menu_install_app_items :: proc(items: []odui_core.Menu_Item) -> bool {
	hwnd := g_menu_hwnd
	if hwnd == nil {
		return false
	}
	main := win.CreateMenu()
	if main == nil {
		return false
	}
	for i in 0 ..< len(items) {
		item := items[i]
		if item.separator {
			win.AppendMenuW(main, win.MF_SEPARATOR, 0, nil)
			continue
		}
		flags := menu_flags(item)
		if len(item.submenu) > 0 {
			sub := win.CreatePopupMenu()
			if sub == nil {
				continue
			}
			menu_fill(sub, item.submenu, false)
			win.AppendMenuW(
				main,
				flags | win.MF_POPUP,
				win.UINT_PTR(uintptr(sub)),
				win.utf8_to_wstring(item.label),
			)
			continue
		}
		id := win.UINT_PTR(0)
		if item.command.id > 0 {
			id = win.UINT_PTR(item.command.id)
		}
		win.AppendMenuW(main, flags, id, win.utf8_to_wstring(item.label))
	}

	old := g_menu_app
	if !win.SetMenu(hwnd, main) {
		win.DestroyMenu(main)
		return false
	}
	// SetMenu does not destroy the replaced menu; it is ours to release.
	if old != nil {
		win.DestroyMenu(old)
	}
	g_menu_app = main
	return true
}

// menu_handle_command routes a WM_COMMAND menu id (HIWORD(wParam) == 0) into
// the installed app-menu callbacks. Returns true when consumed.
menu_handle_command :: proc(wparam: win.WPARAM) -> bool {
	raw := u32(uintptr(wparam))
	if (raw >> 16) & 0xFFFF != 0 {
		return false
	}
	return odui_core.menu_command_invoke(int(raw & 0xFFFF))
}
