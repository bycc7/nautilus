#+build windows
package win32

// show_alert presents a native task dialog (comctl32 v6), the same modern face
// mygo's Dialog.Message shows on Windows: a large bold instruction, sized to
// its content, positioned over the owner window, with no severity icon unless
// one is asked for. Where task dialogs are unavailable it falls back to the
// legacy MessageBox. kind mirrors odui_app.Message_Kind: 0 none, 1 info,
// 2 warning, 3 error. owner parents the dialog (nil leaves it unparented).
// Returns true when the first button is chosen.

import win "core:sys/windows"

// Task dialog constants (commctrl.h).
TDF_ALLOW_DIALOG_CANCELLATION   :: 0x0008
TDF_POSITION_RELATIVE_TO_WINDOW :: 0x1000
TDF_SIZE_TO_CONTENT             :: 0x01000000

TD_WARNING_ICON     :: 0xFFFF
TD_ERROR_ICON       :: 0xFFFE
TD_INFORMATION_ICON :: 0xFFFD

// TASKDIALOGCONFIG and TASKDIALOG_BUTTON are packed (pshpack1.h), so both are
// laid out by hand instead of by struct definition: the button's text pointer
// is not 8-byte aligned. Offsets are for x64.
TASKDIALOGCONFIG_SIZE  :: 160
TASKDIALOG_BUTTON_SIZE :: 12

FIRST_BUTTON_ID :: 100

@(private)
Task_Dialog_Indirect :: #type proc "system" (
	cfg:     rawptr,
	pressed: ^i32,
	radio:   ^i32,
	checked: ^i32,
) -> win.HRESULT

@(private)
g_task_dialog:     Task_Dialog_Indirect
g_common_controls: bool

@(private)
nul_u16: u16

@(private)
put_u32 :: proc(buf: []byte, at: int, v: u32) {
	buf[at + 0] = u8(v)
	buf[at + 1] = u8(v >> 8)
	buf[at + 2] = u8(v >> 16)
	buf[at + 3] = u8(v >> 24)
}

@(private)
put_u64 :: proc(buf: []byte, at: int, v: u64) {
	for i in 0 ..< 8 {
		buf[at + i] = u8(v >> (8 * u64(i)))
	}
}

// activate_common_controls activates version 6 of the common controls (themed
// controls, task dialogs) for executables without a manifest asking for it:
// shell32.dll carries such a manifest as resource 124. Without it,
// TaskDialogIndirect reports E_NOTIMPL even though the export resolves.
@(private)
activate_common_controls :: proc() {
	if g_common_controls {
		return
	}
	g_common_controls = true
	dir: [win.MAX_PATH]u16
	n := int(win.GetSystemDirectoryW(&dir[0], win.MAX_PATH))
	if n == 0 || n >= win.MAX_PATH {
		return
	}
	// <sysdir>\shell32.dll, NUL-terminated, in one fixed buffer.
	source: [win.MAX_PATH + 16]u16
	copy(source[:], dir[:n])
	tail := "\\shell32.dll"
	for c, i in tail {
		source[n + i] = u16(c)
	}
	source[n + len(tail)] = 0

	ctx := win.ACTCTXW{
		Flags = win.ACTCTX_FLAG_RESOURCE_NAME_VALID | win.ACTCTX_FLAG_ASSEMBLY_DIRECTORY_VALID,
		// ResourceName as MAKEINTRESOURCE: 124, not a string pointer.
		ResourceName = win.LPCWSTR(transmute([^]u16) uintptr(124)),
	}
	ctx.Size = u32(size_of(ctx))
	ctx.Source = win.LPCWSTR(&source[0])
	ctx.AssemblyDirectory = win.LPCWSTR(&dir[0])
	h := win.CreateActCtxW(&ctx)
	if h == win.INVALID_HANDLE_VALUE {
		return
	}
	cookie: win.ULONG_PTR
	win.ActivateActCtx(h, &cookie) // stays active for the process lifetime
}

@(private)
task_dialog_ensure :: proc() {
	if g_task_dialog != nil {
		return
	}
	h := win.LoadLibraryExW(win.L("comctl32.dll"), nil, {.LOAD_LIBRARY_SEARCH_SYSTEM32})
	if h == nil {
		return
	}
	p := win.GetProcAddress(h, "TaskDialogIndirect")
	if p != nil {
		g_task_dialog = cast(Task_Dialog_Indirect)p
	}
}

// wide converts to a NUL-terminated UTF-16 string in the temp allocator, and
// keeps the empty string representable, which utf8_to_utf16_alloc does not.
@(private)
wide :: proc(s: string) -> ^u16 {
	if w := win.utf8_to_utf16_alloc(s, context.temp_allocator); w != nil {
		return raw_data(w)
	}
	return &nul_u16
}

@(private)
show_task_dialog :: proc(owner: win.HWND, title, body: string, kind: u8) -> bool {
	icon: u64
	switch kind {
	case 2:
		icon = TD_WARNING_ICON
	case 3:
		icon = TD_ERROR_ICON
	case 1:
		icon = TD_INFORMATION_ICON
	case: // 0 none: the reference shows no severity icon
	}

	flags := u32(TDF_ALLOW_DIALOG_CANCELLATION | TDF_SIZE_TO_CONTENT)
	if owner != nil {
		flags |= TDF_POSITION_RELATIVE_TO_WINDOW
	}

	// TASKDIALOG_BUTTON[1]: id u32, then the text pointer at +4.
	btn: [TASKDIALOG_BUTTON_SIZE]byte
	put_u32(btn[:], 0, FIRST_BUTTON_ID)
	put_u64(btn[:], 4, u64(uintptr(wide("OK"))))

	cfg: [TASKDIALOGCONFIG_SIZE]byte
	put_u32(cfg[:], 0, TASKDIALOGCONFIG_SIZE)                    // cbSize
	put_u64(cfg[:], 4, u64(uintptr(owner)))                      // hwndParent
	put_u64(cfg[:], 12, u64(uintptr(win.GetModuleHandleW(nil)))) // hInstance
	put_u32(cfg[:], 20, flags)                                   // dwFlags
	put_u32(cfg[:], 24, 0)                                       // dwCommonButtons
	put_u64(cfg[:], 28, u64(uintptr(wide(title))))               // pszWindowTitle
	put_u64(cfg[:], 36, icon)                                    // pszMainIcon
	put_u64(cfg[:], 44, u64(uintptr(wide(body))))                // pszMainInstruction
	put_u64(cfg[:], 52, 0)                                       // pszContent: no detail
	put_u32(cfg[:], 60, 1)                                       // cButtons
	put_u64(cfg[:], 64, u64(uintptr(&btn[0])))                   // pButtons
	put_u32(cfg[:], 72, FIRST_BUTTON_ID)                         // nDefaultButton

	pressed, radio, checked: i32
	r := g_task_dialog(&cfg[0], &pressed, &radio, &checked)
	// S_OK is 0; a failed call is any negative HRESULT, as mygo's failed().
	return r >= 0 && pressed == FIRST_BUTTON_ID
}

@(private)
show_legacy_message_box :: proc(owner: win.HWND, title, body: string, kind: u8) -> bool {
	icon: win.UINT
	switch kind {
	case 2:
		icon = 0x30 // MB_ICONWARNING
	case 3:
		icon = 0x10 // MB_ICONERROR
	case 1:
		icon = 0x40 // MB_ICONINFORMATION
	case:
	}
	return win.MessageBoxW(owner, cstring16(wide(body)), cstring16(wide(title)), icon) == 1
}

show_alert :: proc(owner: win.HWND, title, body: string, kind: u8) -> bool {
	activate_common_controls()
	task_dialog_ensure()
	if g_task_dialog != nil {
		return show_task_dialog(owner, title, body, kind)
	}
	return show_legacy_message_box(owner, title, body, kind)
}
