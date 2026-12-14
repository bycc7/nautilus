#+build windows
package win32

import "base:runtime"
import "core:mem"
import "core:sync"
import win "core:sys/windows"

import odui_platform "odui:platform"

// Native Windows DoDragDrop OS drag-out bridge.
//
// ole32.dll is loaded dynamically via LoadLibraryW + GetProcAddress so
// Gate 1.3's static PE import-table whitelist is preserved.

@(private = "file")
CLIPFORMAT :: win.WORD

@(private = "file")
FORMATETC :: struct {
	cfFormat: CLIPFORMAT,
	ptd:      rawptr,
	dwAspect: win.DWORD,
	lindex:   win.LONG,
	tymed:    win.DWORD,
}

@(private = "file")
STGMEDIUM :: struct {
	tymed:          win.DWORD,
	hGlobal:        win.HGLOBAL,
	pUnkForRelease: ^win.IUnknown,
}

@(private = "file")
IEnumFORMATETC :: struct {
	using _vtable: ^IEnumFORMATETC_VTable,
}

@(private = "file")
IEnumFORMATETC_VTable :: struct {
	QueryInterface: proc "system" (this: ^IEnumFORMATETC, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT,
	AddRef:         proc "system" (this: ^IEnumFORMATETC) -> win.ULONG,
	Release:        proc "system" (this: ^IEnumFORMATETC) -> win.ULONG,
	Next:           proc "system" (this: ^IEnumFORMATETC, celt: win.ULONG, rgelt: ^FORMATETC, pceltFetched: ^win.ULONG) -> win.HRESULT,
	Skip:           proc "system" (this: ^IEnumFORMATETC, celt: win.ULONG) -> win.HRESULT,
	Reset:          proc "system" (this: ^IEnumFORMATETC) -> win.HRESULT,
	Clone:          proc "system" (this: ^IEnumFORMATETC, ppenum: ^^IEnumFORMATETC) -> win.HRESULT,
}

@(private = "file")
IDataObject :: struct {
	using _vtable: ^IDataObject_VTable,
}

@(private = "file")
IDataObject_VTable :: struct {
	QueryInterface:        proc "system" (this: ^IDataObject, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT,
	AddRef:                proc "system" (this: ^IDataObject) -> win.ULONG,
	Release:               proc "system" (this: ^IDataObject) -> win.ULONG,
	GetData:               proc "system" (this: ^IDataObject, pformatetcIn: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT,
	GetDataHere:           proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT,
	QueryGetData:          proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC) -> win.HRESULT,
	GetCanonicalFormatEtc: proc "system" (this: ^IDataObject, pformatectIn: ^FORMATETC, pformatetcOut: ^FORMATETC) -> win.HRESULT,
	SetData:               proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, pmedium: ^STGMEDIUM, fRelease: win.BOOL) -> win.HRESULT,
	EnumFormatEtc:         proc "system" (this: ^IDataObject, dwDirection: win.DWORD, ppenumFormatEtc: ^^IEnumFORMATETC) -> win.HRESULT,
	DAdvise:               proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, advf: win.DWORD, pAdvSink: rawptr, pdwConnection: ^win.DWORD) -> win.HRESULT,
	DUnadvise:             proc "system" (this: ^IDataObject, dwConnection: win.DWORD) -> win.HRESULT,
	EnumDAdvise:           proc "system" (this: ^IDataObject, ppenumAdvise: ^rawptr) -> win.HRESULT,
}

@(private = "file")
IDropSource :: struct {
	using _vtable: ^IDropSource_VTable,
}

@(private = "file")
IDropSource_VTable :: struct {
	QueryInterface:    proc "system" (this: ^IDropSource, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT,
	AddRef:            proc "system" (this: ^IDropSource) -> win.ULONG,
	Release:           proc "system" (this: ^IDropSource) -> win.ULONG,
	QueryContinueDrag: proc "system" (this: ^IDropSource, fEscapePressed: win.BOOL, grfKeyState: win.DWORD) -> win.HRESULT,
	GiveFeedback:      proc "system" (this: ^IDropSource, dwEffect: win.DWORD) -> win.HRESULT,
}

@(private = "file")
Co_Initialize_Ex_Proc :: proc "system" (pvReserved: win.LPVOID, dwCoInit: win.DWORD) -> win.HRESULT
@(private = "file")
Co_Uninitialize_Proc :: proc "system" ()
@(private = "file")
Do_Drag_Drop_Proc :: proc "system" (
	pDataObj: ^IDataObject,
	pDropSource: ^IDropSource,
	dwOKEffects: win.DWORD,
	pdwEffect: ^win.DWORD,
) -> win.HRESULT
@(private = "file")
Release_Stg_Medium_Proc :: proc "system" (pmedium: ^STGMEDIUM)

@(private = "file")
Drag_Out_APIs :: struct {
	ole32_dll:          win.HMODULE,
	co_initialize_ex:   Co_Initialize_Ex_Proc,
	co_uninitialize:    Co_Uninitialize_Proc,
	do_drag_drop:       Do_Drag_Drop_Proc,
	release_stg_medium: Release_Stg_Medium_Proc,
}

@(private = "file")
g_drag_out_mu: sync.Mutex
@(private = "file")
g_drag_out: Drag_Out_APIs

@(private = "file")
COINIT_APARTMENTTHREADED :: win.DWORD(win.COINIT.APARTMENTTHREADED)
@(private = "file")
COINIT_DISABLE_OLE1DDE :: win.DWORD(win.COINIT.DISABLE_OLE1DDE)
@(private = "file")
RPC_E_CHANGED_MODE :: win.HRESULT(-2147417850) // 0x80010106

@(private = "file")
DVASPECT_CONTENT :: win.DWORD(1)
@(private = "file")
TYMED_HGLOBAL :: win.DWORD(1)
@(private = "file")
DATADIR_GET :: win.DWORD(1)

@(private = "file")
DROPEFFECT_NONE :: win.DWORD(0)
@(private = "file")
DROPEFFECT_COPY :: win.DWORD(1)
@(private = "file")
DROPEFFECT_MOVE :: win.DWORD(2)

@(private = "file")
DRAGDROP_S_DROP :: win.HRESULT(0x00040100)
@(private = "file")
DRAGDROP_S_CANCEL :: win.HRESULT(0x00040101)
@(private = "file")
DRAGDROP_S_USEDEFAULTCURSORS :: win.HRESULT(0x00040102)
@(private = "file")
DATA_S_SAMEFORMATETC :: win.HRESULT(0x00040130)

@(private = "file")
DV_E_FORMATETC :: win.HRESULT(-2147221404) // 0x80040064
@(private = "file")
OLE_E_ADVISENOTSUPPORTED :: win.HRESULT(-2147221501) // 0x80040003
@(private = "file")
E_NOTIMPL :: win.HRESULT(-2147467263) // 0x80004001
@(private = "file")
E_NOINTERFACE :: win.HRESULT(-2147467262) // 0x80004002
@(private = "file")
E_OUTOFMEMORY :: win.HRESULT(-2147024882) // 0x8007000E
@(private = "file")
E_INVALIDARG :: win.HRESULT(-2147024809) // 0x80070057

@(private = "file")
IID_IDataObject := win.IID{0x0000010e, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IDropSource := win.IID{0x00000121, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IEnumFORMATETC := win.IID{0x00000103, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

@(private = "file")
ensure_drag_out_apis :: proc() -> bool {
	sync.mutex_guard(&g_drag_out_mu)
	if g_drag_out.ole32_dll != nil {
		return true
	}

	ole32 := win.LoadLibraryW("ole32.dll")
	if ole32 == nil {
		return false
	}
	co_init := transmute(Co_Initialize_Ex_Proc)win.GetProcAddress(ole32, "CoInitializeEx")
	co_uninit := transmute(Co_Uninitialize_Proc)win.GetProcAddress(ole32, "CoUninitialize")
	do_drag := transmute(Do_Drag_Drop_Proc)win.GetProcAddress(ole32, "DoDragDrop")
	rel_stg := transmute(Release_Stg_Medium_Proc)win.GetProcAddress(ole32, "ReleaseStgMedium")
	if co_init == nil || co_uninit == nil || do_drag == nil || rel_stg == nil {
		win.FreeLibrary(ole32)
		return false
	}

	g_drag_out = {
		ole32_dll          = ole32,
		co_initialize_ex   = co_init,
		co_uninitialize    = co_uninit,
		do_drag_drop       = do_drag,
		release_stg_medium = rel_stg,
	}
	return true
}

@(private = "file")
iid_equal :: proc "contextless" (a: win.REFIID, b: win.REFIID) -> bool {
	if a == nil || b == nil {
		return false
	}
	return a^ == b^
}

// ---------------------------------------------------------------- IEnumFORMATETC

@(private = "file")
Drag_Format_Enum :: struct {
	iface:  IEnumFORMATETC,
	refs:   i32,
	format: FORMATETC,
	index:  int,
}

@(private = "file")
g_format_enum_vtable := IEnumFORMATETC_VTable{
	QueryInterface = enum_query_interface,
	AddRef         = enum_add_ref,
	Release        = enum_release,
	Next           = enum_next,
	Skip           = enum_skip,
	Reset          = enum_reset,
	Clone          = enum_clone,
}

@(private = "file")
new_drag_format_enum :: proc(format: FORMATETC, index: int) -> ^Drag_Format_Enum {
	e := new(Drag_Format_Enum, runtime.default_allocator())
	e.iface._vtable = &g_format_enum_vtable
	e.refs = 1
	e.format = format
	e.index = index
	return e
}

@(private = "file")
enum_query_interface :: proc "system" (this: ^IEnumFORMATETC, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT {
	if ppvObject == nil {
		return E_INVALIDARG
	}
	ppvObject^ = nil
	if this == nil {
		return E_INVALIDARG
	}
	if iid_equal(riid, win.IUnknown_UUID) || iid_equal(riid, &IID_IEnumFORMATETC) {
		ppvObject^ = this
		_ = enum_add_ref(this)
		return win.S_OK
	}
	return E_NOINTERFACE
}

@(private = "file")
enum_add_ref :: proc "system" (this: ^IEnumFORMATETC) -> win.ULONG {
	if this == nil {
		return 0
	}
	e := (^Drag_Format_Enum)(this)
	return win.ULONG(sync.atomic_add(&e.refs, 1) + 1)
}

@(private = "file")
enum_release :: proc "system" (this: ^IEnumFORMATETC) -> win.ULONG {
	if this == nil {
		return 0
	}
	context = runtime.default_context()
	e := (^Drag_Format_Enum)(this)
	rem := sync.atomic_sub(&e.refs, 1) - 1
	if rem <= 0 {
		free(e, runtime.default_allocator())
		return 0
	}
	return win.ULONG(rem)
}

@(private = "file")
enum_next :: proc "system" (this: ^IEnumFORMATETC, celt: win.ULONG, rgelt: ^FORMATETC, pceltFetched: ^win.ULONG) -> win.HRESULT {
	if this == nil {
		return E_INVALIDARG
	}
	if celt == 0 {
		if pceltFetched != nil {
			pceltFetched^ = 0
		}
		return win.S_OK
	}
	if rgelt == nil || (celt > 1 && pceltFetched == nil) {
		return E_INVALIDARG
	}
	e := (^Drag_Format_Enum)(this)
	if e.index < 1 {
		rgelt^ = e.format
		e.index = 1
		if pceltFetched != nil {
			pceltFetched^ = 1
		}
		return celt == 1 ? win.S_OK : win.S_FALSE
	}
	if pceltFetched != nil {
		pceltFetched^ = 0
	}
	return win.S_FALSE
}

@(private = "file")
enum_skip :: proc "system" (this: ^IEnumFORMATETC, celt: win.ULONG) -> win.HRESULT {
	if this == nil {
		return E_INVALIDARG
	}
	if celt == 0 {
		return win.S_OK
	}
	e := (^Drag_Format_Enum)(this)
	remaining := win.ULONG(max(0, 1 - e.index))
	if celt <= remaining {
		e.index += int(celt)
		return win.S_OK
	}
	e.index = 1
	return win.S_FALSE
}

@(private = "file")
enum_reset :: proc "system" (this: ^IEnumFORMATETC) -> win.HRESULT {
	if this == nil {
		return E_INVALIDARG
	}
	e := (^Drag_Format_Enum)(this)
	e.index = 0
	return win.S_OK
}

@(private = "file")
enum_clone :: proc "system" (this: ^IEnumFORMATETC, ppenum: ^^IEnumFORMATETC) -> win.HRESULT {
	if this == nil || ppenum == nil {
		return E_INVALIDARG
	}
	context = runtime.default_context()
	e := (^Drag_Format_Enum)(this)
	c := new_drag_format_enum(e.format, e.index)
	ppenum^ = &c.iface
	return win.S_OK
}

// ---------------------------------------------------------------- IDataObject

@(private = "file")
Drag_Data_Object :: struct {
	iface:     IDataObject,
	refs:      i32,
	cf_format: CLIPFORMAT,
	payload:   []u8,
}

@(private = "file")
g_data_object_vtable := IDataObject_VTable{
	QueryInterface        = data_query_interface,
	AddRef                = data_add_ref,
	Release               = data_release,
	GetData               = data_get_data,
	GetDataHere           = data_get_data_here,
	QueryGetData          = data_query_get_data,
	GetCanonicalFormatEtc = data_get_canonical_format_etc,
	SetData               = data_set_data,
	EnumFormatEtc         = data_enum_format_etc,
	DAdvise               = data_dadvise,
	DUnadvise             = data_dunadvise,
	EnumDAdvise           = data_enum_dadvise,
}

@(private = "file")
new_drag_data_object :: proc(cf_format: CLIPFORMAT, payload: []u8) -> ^Drag_Data_Object {
	d := new(Drag_Data_Object, runtime.default_allocator())
	d.iface._vtable = &g_data_object_vtable
	d.refs = 1
	d.cf_format = cf_format
	d.payload = payload
	return d
}

@(private = "file")
data_format_matches :: proc "contextless" (d: ^Drag_Data_Object, f: ^FORMATETC) -> bool {
	if d == nil || f == nil {
		return false
	}
	if f.cfFormat != d.cf_format {
		return false
	}
	if f.dwAspect != DVASPECT_CONTENT {
		return false
	}
	if f.lindex != -1 && f.lindex != 0 {
		return false
	}
	if (f.tymed & TYMED_HGLOBAL) == 0 {
		return false
	}
	return true
}

@(private = "file")
data_query_interface :: proc "system" (this: ^IDataObject, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT {
	if ppvObject == nil {
		return E_INVALIDARG
	}
	ppvObject^ = nil
	if this == nil {
		return E_INVALIDARG
	}
	if iid_equal(riid, win.IUnknown_UUID) || iid_equal(riid, &IID_IDataObject) {
		ppvObject^ = this
		_ = data_add_ref(this)
		return win.S_OK
	}
	return E_NOINTERFACE
}

@(private = "file")
data_add_ref :: proc "system" (this: ^IDataObject) -> win.ULONG {
	if this == nil {
		return 0
	}
	d := (^Drag_Data_Object)(this)
	return win.ULONG(sync.atomic_add(&d.refs, 1) + 1)
}

@(private = "file")
data_release :: proc "system" (this: ^IDataObject) -> win.ULONG {
	if this == nil {
		return 0
	}
	context = runtime.default_context()
	d := (^Drag_Data_Object)(this)
	rem := sync.atomic_sub(&d.refs, 1) - 1
	if rem <= 0 {
		delete(d.payload, runtime.default_allocator())
		free(d, runtime.default_allocator())
		return 0
	}
	return win.ULONG(rem)
}

@(private = "file")
data_get_data :: proc "system" (this: ^IDataObject, pformatetcIn: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT {
	if pmedium == nil || pformatetcIn == nil || this == nil {
		return E_INVALIDARG
	}
	pmedium^ = {}
	d := (^Drag_Data_Object)(this)
	if !data_format_matches(d, pformatetcIn) {
		return DV_E_FORMATETC
	}
	if len(d.payload) == 0 {
		return E_OUTOFMEMORY
	}
	hmem := win.GlobalAlloc(win.GMEM_MOVEABLE | win.GMEM_ZEROINIT, uint(len(d.payload)))
	if hmem == nil {
		return E_OUTOFMEMORY
	}
	dst := win.GlobalLock(win.HGLOBAL(hmem))
	if dst == nil {
		win.GlobalFree(hmem)
		return E_OUTOFMEMORY
	}
	mem.copy(dst, raw_data(d.payload), len(d.payload))
	win.GlobalUnlock(win.HGLOBAL(hmem))

	pmedium^ = STGMEDIUM{
		tymed   = TYMED_HGLOBAL,
		hGlobal = win.HGLOBAL(hmem),
	}
	return win.S_OK
}

@(private = "file")
data_get_data_here :: proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, pmedium: ^STGMEDIUM) -> win.HRESULT {
	return E_NOTIMPL
}

@(private = "file")
data_query_get_data :: proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC) -> win.HRESULT {
	if this == nil || pformatetc == nil {
		return E_INVALIDARG
	}
	d := (^Drag_Data_Object)(this)
	if data_format_matches(d, pformatetc) {
		return win.S_OK
	}
	return DV_E_FORMATETC
}

@(private = "file")
data_get_canonical_format_etc :: proc "system" (this: ^IDataObject, pformatectIn: ^FORMATETC, pformatetcOut: ^FORMATETC) -> win.HRESULT {
	if pformatetcOut == nil {
		return E_INVALIDARG
	}
	if pformatectIn != nil {
		pformatetcOut^ = pformatectIn^
		pformatetcOut.ptd = nil
	} else {
		pformatetcOut^ = {}
	}
	return DATA_S_SAMEFORMATETC
}

@(private = "file")
data_set_data :: proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, pmedium: ^STGMEDIUM, fRelease: win.BOOL) -> win.HRESULT {
	return E_NOTIMPL
}

@(private = "file")
data_enum_format_etc :: proc "system" (this: ^IDataObject, dwDirection: win.DWORD, ppenumFormatEtc: ^^IEnumFORMATETC) -> win.HRESULT {
	if ppenumFormatEtc == nil {
		return E_INVALIDARG
	}
	ppenumFormatEtc^ = nil
	if this == nil {
		return E_INVALIDARG
	}
	if dwDirection != DATADIR_GET {
		return E_NOTIMPL
	}
	context = runtime.default_context()
	d := (^Drag_Data_Object)(this)
	fmt := FORMATETC{
		cfFormat = d.cf_format,
		ptd      = nil,
		dwAspect = DVASPECT_CONTENT,
		lindex   = -1,
		tymed    = TYMED_HGLOBAL,
	}
	fmt_enum := new_drag_format_enum(fmt, 0)
	ppenumFormatEtc^ = &fmt_enum.iface
	return win.S_OK
}

@(private = "file")
data_dadvise :: proc "system" (this: ^IDataObject, pformatetc: ^FORMATETC, advf: win.DWORD, pAdvSink: rawptr, pdwConnection: ^win.DWORD) -> win.HRESULT {
	return OLE_E_ADVISENOTSUPPORTED
}

@(private = "file")
data_dunadvise :: proc "system" (this: ^IDataObject, dwConnection: win.DWORD) -> win.HRESULT {
	return OLE_E_ADVISENOTSUPPORTED
}

@(private = "file")
data_enum_dadvise :: proc "system" (this: ^IDataObject, ppenumAdvise: ^rawptr) -> win.HRESULT {
	return OLE_E_ADVISENOTSUPPORTED
}

// ---------------------------------------------------------------- IDropSource

@(private = "file")
Drag_Drop_Source :: struct {
	iface: IDropSource,
	refs:  i32,
}

@(private = "file")
g_drop_source_vtable := IDropSource_VTable{
	QueryInterface    = source_query_interface,
	AddRef            = source_add_ref,
	Release           = source_release,
	QueryContinueDrag = source_query_continue_drag,
	GiveFeedback      = source_give_feedback,
}

@(private = "file")
new_drag_drop_source :: proc() -> ^Drag_Drop_Source {
	s := new(Drag_Drop_Source, runtime.default_allocator())
	s.iface._vtable = &g_drop_source_vtable
	s.refs = 1
	return s
}

@(private = "file")
source_query_interface :: proc "system" (this: ^IDropSource, riid: win.REFIID, ppvObject: ^rawptr) -> win.HRESULT {
	if ppvObject == nil {
		return E_INVALIDARG
	}
	ppvObject^ = nil
	if this == nil {
		return E_INVALIDARG
	}
	if iid_equal(riid, win.IUnknown_UUID) || iid_equal(riid, &IID_IDropSource) {
		ppvObject^ = this
		_ = source_add_ref(this)
		return win.S_OK
	}
	return E_NOINTERFACE
}

@(private = "file")
source_add_ref :: proc "system" (this: ^IDropSource) -> win.ULONG {
	if this == nil {
		return 0
	}
	s := (^Drag_Drop_Source)(this)
	return win.ULONG(sync.atomic_add(&s.refs, 1) + 1)
}

@(private = "file")
source_release :: proc "system" (this: ^IDropSource) -> win.ULONG {
	if this == nil {
		return 0
	}
	context = runtime.default_context()
	s := (^Drag_Drop_Source)(this)
	rem := sync.atomic_sub(&s.refs, 1) - 1
	if rem <= 0 {
		free(s, runtime.default_allocator())
		return 0
	}
	return win.ULONG(rem)
}

@(private = "file")
source_query_continue_drag :: proc "system" (this: ^IDropSource, fEscapePressed: win.BOOL, grfKeyState: win.DWORD) -> win.HRESULT {
	if bool(fEscapePressed) {
		return DRAGDROP_S_CANCEL
	}
	if (grfKeyState & win.MK_LBUTTON) == 0 {
		return DRAGDROP_S_DROP
	}
	return win.S_OK
}

@(private = "file")
source_give_feedback :: proc "system" (this: ^IDropSource, dwEffect: win.DWORD) -> win.HRESULT {
	return DRAGDROP_S_USEDEFAULTCURSORS
}

// ---------------------------------------------------------------- Public API

window_state_for_hwnd :: proc(hwnd: win.HWND) -> ^Window_State {
	if hwnd == nil {
		return nil
	}
	return window_of(hwnd)
}

drag_out_queue :: proc(st: ^Window_State, req: odui_platform.Drag_Out_Native_Request) -> bool {
	if st == nil {
		return false
	}
	return odui_platform.drag_out_pending_queue(&st.drag_out_pending, req)
}

drag_out_pump :: proc(st: ^Window_State) {
	if st == nil || !st.drag_out_pending.active {
		return
	}

	on_done := st.drag_out_pending.on_done
	user_data := st.drag_out_pending.user_data
	ops := odui_platform.drag_out_normalize_ops(st.drag_out_pending.ops)

	cf_format: CLIPFORMAT
	payload: []u8
	if len(st.drag_out_pending.paths) > 0 {
		cf_format = win.CF_HDROP
		payload = odui_platform.drag_out_build_dropfiles_utf16(
			st.drag_out_pending.paths[:],
			runtime.default_allocator(),
		)
	} else if st.drag_out_pending.text != "" {
		cf_format = win.CF_UNICODETEXT
		payload = odui_platform.drag_out_normalize_crlf_utf16(
			st.drag_out_pending.text,
			runtime.default_allocator(),
		)
	}
	odui_platform.drag_out_pending_clear(&st.drag_out_pending)

	if len(payload) == 0 || !ensure_drag_out_apis() {
		delete(payload, runtime.default_allocator())
		if on_done != nil {
			on_done(user_data, {})
		}
		return
	}

	co_hr := g_drag_out.co_initialize_ex(nil, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)
	co_needs_uninit := co_hr == win.S_OK || co_hr == win.S_FALSE
	if co_hr != win.S_OK && co_hr != win.S_FALSE && co_hr != RPC_E_CHANGED_MODE {
		delete(payload, runtime.default_allocator())
		if on_done != nil {
			on_done(user_data, {})
		}
		return
	}
	defer if co_needs_uninit {
		g_drag_out.co_uninitialize()
	}

	data_obj := new_drag_data_object(cf_format, payload)
	drop_src := new_drag_drop_source()

	allowed := DROPEFFECT_NONE
	if .Copy in ops {
		allowed |= DROPEFFECT_COPY
	}
	if .Move in ops {
		allowed |= DROPEFFECT_MOVE
	}
	if allowed == DROPEFFECT_NONE {
		allowed = DROPEFFECT_COPY
	}

	win.ReleaseCapture()

	effect: win.DWORD = 0
	hr := g_drag_out.do_drag_drop(&data_obj.iface, &drop_src.iface, allowed, &effect)

	data_obj.iface.Release(&data_obj.iface)
	drop_src.iface.Release(&drop_src.iface)

	started := hr == DRAGDROP_S_DROP || hr == DRAGDROP_S_CANCEL
	accepted := hr == DRAGDROP_S_DROP && (effect & (DROPEFFECT_COPY | DROPEFFECT_MOVE)) != 0
	res_ops: odui_platform.Drag_Out_Ops
	if accepted {
		if (effect & DROPEFFECT_COPY) != 0 {
			res_ops += {.Copy}
		}
		if (effect & DROPEFFECT_MOVE) != 0 {
			res_ops += {.Move}
		}
	}

	if on_done != nil {
		on_done(user_data, {
			started  = started,
			accepted = accepted,
			ops      = res_ops,
		})
	}
}
