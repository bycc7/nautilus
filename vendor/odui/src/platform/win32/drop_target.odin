package win32

import "base:runtime"
import win "core:sys/windows"

import odui_base "odui:base"

// §2.3: Windows OLE IDropTarget for live file-drag hover feedback (drag_over +
// client physical-pixel coordinates) and file drop delivery.
//
// ole32.dll is resolved dynamically via LoadLibraryW / GetProcAddress so the
// static PE import table stays within the §7 whitelist. If OLE initialization
// or RegisterDragDrop fails, create_window falls back to DragAcceptFiles +
// WM_DROPFILES automatically.

@(private)
CF_HDROP :: u16(15)
@(private)
DVASPECT_CONTENT :: u32(1)
@(private)
TYMED_HGLOBAL :: u32(1)
@(private)
DROPEFFECT_NONE :: win.DWORD(0)
@(private)
DROPEFFECT_COPY :: win.DWORD(1)
@(private)
DROPEFFECT_MOVE :: win.DWORD(2)
@(private)
DROPEFFECT_LINK :: win.DWORD(4)

@(private)
FORMATETC :: struct {
	cfFormat: u16,
	ptd:      rawptr,
	dwAspect: u32,
	lindex:   i32,
	tymed:    u32,
}

@(private)
STGMEDIUM :: struct {
	tymed:          u32,
	hGlobal:        rawptr,
	pUnkForRelease: rawptr,
}

@(private)
IDataObject_Vtbl :: struct {
	QueryInterface: proc "system" (this: ^IDataObject, riid: ^win.GUID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:         proc "system" (this: ^IDataObject) -> win.ULONG,
	Release:        proc "system" (this: ^IDataObject) -> win.ULONG,
	GetData:        proc "system" (this: ^IDataObject, pformatetcIn: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT,
	GetDataHere:    proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT,
	QueryGetData:   proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC) -> win.HRESULT,
}

@(private)
IDataObject :: struct {
	vtbl: ^IDataObject_Vtbl,
}

@(private)
IDropTarget_Vtbl :: struct {
	QueryInterface: proc "system" (this: ^Win32_Drop_Target, riid: ^win.GUID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:         proc "system" (this: ^Win32_Drop_Target) -> win.ULONG,
	Release:        proc "system" (this: ^Win32_Drop_Target) -> win.ULONG,
	DragEnter:      proc "system" (this: ^Win32_Drop_Target, pDataObj: ^IDataObject, grfKeyState: win.DWORD, pt: win.POINT, pdwEffect: ^win.DWORD) -> win.HRESULT,
	DragOver:       proc "system" (this: ^Win32_Drop_Target, grfKeyState: win.DWORD, pt: win.POINT, pdwEffect: ^win.DWORD) -> win.HRESULT,
	DragLeave:      proc "system" (this: ^Win32_Drop_Target) -> win.HRESULT,
	Drop:           proc "system" (this: ^Win32_Drop_Target, pDataObj: ^IDataObject, grfKeyState: win.DWORD, pt: win.POINT, pdwEffect: ^win.DWORD) -> win.HRESULT,
}

@(private)
Win32_Drop_Target :: struct {
	vtbl:      ^IDropTarget_Vtbl,
	refs:      i32,
	hwnd:      win.HWND,
	st:        ^Window_State,
	has_files: bool,
}

@(private)
IID_IUnknown_Drop := win.GUID{0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private)
IID_IDropTarget := win.GUID{0x00000122, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

@(private)
HDROP_FORMAT := FORMATETC{
	cfFormat = CF_HDROP,
	dwAspect = DVASPECT_CONTENT,
	lindex   = -1,
	tymed    = TYMED_HGLOBAL,
}

@(private)
OleInitialize_Proc :: proc "system" (pvReserved: rawptr) -> win.HRESULT
@(private)
RegisterDragDrop_Proc :: proc "system" (hwnd: win.HWND, pDropTarget: rawptr) -> win.HRESULT
@(private)
RevokeDragDrop_Proc :: proc "system" (hwnd: win.HWND) -> win.HRESULT
@(private)
ReleaseStgMedium_Proc :: proc "system" (pmedium: ^STGMEDIUM)

@(private)
g_ole_loaded: bool
@(private)
g_ole_ok: bool
@(private)
p_ole_initialize: OleInitialize_Proc
@(private)
p_register_drag_drop: RegisterDragDrop_Proc
@(private)
p_revoke_drag_drop: RevokeDragDrop_Proc
@(private)
p_release_stg_medium: ReleaseStgMedium_Proc
@(private)
g_drop_targets: map[win.HWND]^Win32_Drop_Target

@(private)
g_drop_target_vtbl := IDropTarget_Vtbl{
	QueryInterface = drop_target_query_interface,
	AddRef         = drop_target_add_ref,
	Release        = drop_target_release,
	DragEnter      = drop_target_drag_enter,
	DragOver       = drop_target_drag_over,
	DragLeave      = drop_target_drag_leave,
	Drop           = drop_target_drop,
}

@(private)
ensure_ole_drop_procs :: proc() -> bool {
	if g_ole_loaded {
		return g_ole_ok
	}
	g_ole_loaded = true
	mod := win.LoadLibraryW(win.L("ole32.dll"))
	if mod == nil {
		return false
	}
	p_ole_initialize = auto_cast win.GetProcAddress(mod, "OleInitialize")
	p_register_drag_drop = auto_cast win.GetProcAddress(mod, "RegisterDragDrop")
	p_revoke_drag_drop = auto_cast win.GetProcAddress(mod, "RevokeDragDrop")
	p_release_stg_medium = auto_cast win.GetProcAddress(mod, "ReleaseStgMedium")
	if p_ole_initialize == nil || p_register_drag_drop == nil || p_revoke_drag_drop == nil || p_release_stg_medium == nil {
		return false
	}
	hr := p_ole_initialize(nil)
	// S_OK (0) or S_FALSE (1, already initialized) both allow RegisterDragDrop.
	g_ole_ok = hr == 0 || hr == 1
	return g_ole_ok
}

@(private)
extract_hdrop_files :: proc(st: ^Window_State, hdrop: win.HDROP) {
	odui_base.dropped_files_clear(&st.dropped_files)
	total := int(win.DragQueryFileW(hdrop, win.UINT(0xFFFFFFFF), nil, 0))
	for i in 0 ..< total {
		wbuf: [odui_base.DROPPED_PATH_CAP + 1]u16
		got := win.DragQueryFileW(hdrop, win.UINT(i), raw_data(wbuf[:]), win.UINT(len(wbuf)))
		if got == 0 || int(got) >= len(wbuf) {
			st.dropped_files.overflow += 1
			continue
		}
		buf: [odui_base.DROPPED_PATH_CAP * 4]u8
		path := win.utf16_to_utf8_buf(buf[:], wbuf[:int(got)])
		_ = odui_base.dropped_file_add(&st.dropped_files, path)
	}
}

@(private)
drop_effect_for :: proc(allowed: win.DWORD) -> win.DWORD {
	if (allowed & DROPEFFECT_COPY) != 0 {
		return DROPEFFECT_COPY
	}
	if (allowed & DROPEFFECT_LINK) != 0 {
		return DROPEFFECT_LINK
	}
	if (allowed & DROPEFFECT_MOVE) != 0 {
		return DROPEFFECT_MOVE
	}
	return DROPEFFECT_COPY
}

@(private)
drop_target_query_interface :: proc "system" (this: ^Win32_Drop_Target, riid: ^win.GUID, ppv: ^rawptr) -> win.HRESULT {
	if ppv == nil {
		return E_NOINTERFACE
	}
	if riid != nil && (riid^ == IID_IUnknown_Drop || riid^ == IID_IDropTarget) {
		ppv^ = this
		this.refs += 1
		return S_OK
	}
	ppv^ = nil
	return E_NOINTERFACE
}

@(private)
drop_target_add_ref :: proc "system" (this: ^Win32_Drop_Target) -> win.ULONG {
	this.refs += 1
	return win.ULONG(this.refs)
}

@(private)
drop_target_release :: proc "system" (this: ^Win32_Drop_Target) -> win.ULONG {
	context = runtime.default_context()
	this.refs -= 1
	r := this.refs
	if r <= 0 {
		free(this)
		return 0
	}
	return win.ULONG(r)
}

@(private)
drop_target_drag_enter :: proc "system" (
	this: ^Win32_Drop_Target,
	pDataObj: ^IDataObject,
	grfKeyState: win.DWORD,
	pt: win.POINT,
	pdwEffect: ^win.DWORD,
) -> win.HRESULT {
	context = runtime.default_context()
	this.has_files = false
	if pDataObj != nil && pDataObj.vtbl != nil && pDataObj.vtbl.QueryGetData != nil {
		fmt_etc := HDROP_FORMAT
		this.has_files = pDataObj.vtbl.QueryGetData(pDataObj, &fmt_etc) == S_OK
	}
	if this.st != nil && this.has_files {
		cpt := pt
		win.ScreenToClient(this.hwnd, &cpt)
		this.st.dropped_files.drag_over = true
		this.st.dropped_files.drag_pos_px = {f32(cpt.x), f32(cpt.y)}
		this.st.dropped_files.drag_pos_valid = true
	}
	if pdwEffect != nil {
		pdwEffect^ = this.has_files ? drop_effect_for(pdwEffect^) : DROPEFFECT_NONE
	}
	return S_OK
}

@(private)
drop_target_drag_over :: proc "system" (
	this: ^Win32_Drop_Target,
	grfKeyState: win.DWORD,
	pt: win.POINT,
	pdwEffect: ^win.DWORD,
) -> win.HRESULT {
	context = runtime.default_context()
	if this.st != nil && this.has_files {
		cpt := pt
		win.ScreenToClient(this.hwnd, &cpt)
		this.st.dropped_files.drag_over = true
		this.st.dropped_files.drag_pos_px = {f32(cpt.x), f32(cpt.y)}
		this.st.dropped_files.drag_pos_valid = true
	}
	if pdwEffect != nil {
		pdwEffect^ = this.has_files ? drop_effect_for(pdwEffect^) : DROPEFFECT_NONE
	}
	return S_OK
}

@(private)
drop_target_drag_leave :: proc "system" (this: ^Win32_Drop_Target) -> win.HRESULT {
	context = runtime.default_context()
	this.has_files = false
	if this.st != nil {
		this.st.dropped_files.drag_over = false
		this.st.dropped_files.drag_pos_valid = false
	}
	return S_OK
}

@(private)
drop_target_drop :: proc "system" (
	this: ^Win32_Drop_Target,
	pDataObj: ^IDataObject,
	grfKeyState: win.DWORD,
	pt: win.POINT,
	pdwEffect: ^win.DWORD,
) -> win.HRESULT {
	context = runtime.default_context()
	dropped := false
	if this.st != nil {
		this.st.dropped_files.drag_over = false
		cpt := pt
		win.ScreenToClient(this.hwnd, &cpt)
		this.st.dropped_files.drag_pos_px = {f32(cpt.x), f32(cpt.y)}
		this.st.dropped_files.drag_pos_valid = true
		if pDataObj != nil && pDataObj.vtbl != nil && pDataObj.vtbl.GetData != nil {
			fmt_etc := HDROP_FORMAT
			medium: STGMEDIUM
			if pDataObj.vtbl.GetData(pDataObj, &fmt_etc, &medium) == S_OK {
				if medium.tymed == TYMED_HGLOBAL && medium.hGlobal != nil {
					extract_hdrop_files(this.st, win.HDROP(medium.hGlobal))
					dropped = this.st.dropped_files.count > 0 || this.st.dropped_files.overflow > 0
				}
				p_release_stg_medium(&medium)
			}
		}
	}
	this.has_files = false
	if pdwEffect != nil {
		pdwEffect^ = dropped ? drop_effect_for(pdwEffect^) : DROPEFFECT_NONE
	}
	return S_OK
}

@(private)
drop_target_attach :: proc(st: ^Window_State) -> bool {
	if st == nil || st.hwnd == nil || !ensure_ole_drop_procs() {
		return false
	}
	t := new(Win32_Drop_Target)
	t.vtbl = &g_drop_target_vtbl
	t.refs = 1
	t.hwnd = st.hwnd
	t.st = st
	if p_register_drag_drop(st.hwnd, t) != S_OK {
		free(t)
		return false
	}
	if g_drop_targets == nil {
		g_drop_targets = make(map[win.HWND]^Win32_Drop_Target)
	}
	g_drop_targets[st.hwnd] = t
	return true
}

@(private)
drop_target_detach :: proc(st: ^Window_State) {
	if st == nil || st.hwnd == nil {
		return
	}
	if t, ok := g_drop_targets[st.hwnd]; ok {
		delete_key(&g_drop_targets, st.hwnd)
		t.st = nil
		if p_revoke_drag_drop != nil {
			p_revoke_drag_drop(st.hwnd)
		}
		// Release our initial reference (OLE already released its own during RevokeDragDrop).
		drop_target_release(t)
		return
	}
	win.DragAcceptFiles(st.hwnd, false)
}
