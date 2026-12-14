#+build windows
package win32

import "base:runtime"
import "core:time"
import "core:unicode/utf8"
import "core:unicode/utf16"
import win "core:sys/windows"

import odui_core "odui:core"
import odui_platform "odui:platform"

// §21 Windows UIA (Microsoft UI Automation) server bridge.
//
// The core publishes a flat semantic tree once per frame (`a11y_collect`, build
// order = focus order). This file turns that tree into UIA providers and lets
// Windows screen readers drive the UI through Invoke and Focus.
//
// COM surface (hand-declared, no third-party bindings, like src/text/dwrite):
//   IRawElementProviderSimple       IUnknown + GetProviderOptions,
//                                   GetPatternProvider, GetPropertyValue,
//                                   get_HostRawElementProvider
//   IRawElementProviderFragment     IUnknown + Navigate, GetRuntimeId,
//                                   get_BoundingRectangle,
//                                   GetEmbeddedFragmentRoots, SetFocus,
//                                   get_FragmentRoot
//   IRawElementProviderFragmentRoot IUnknown + the fragment methods +
//                                   ElementProviderFromPoint, GetFocus
//   IInvokeProvider                 IUnknown + Invoke
//   IValueProvider                  IUnknown + SetValue, get_Value,
//                                   get_IsReadOnly (SetValue writes text fields)
//   IRangeValueProvider             IUnknown + SetValue, get_Value,
//                                   get_IsReadOnly, get_Maximum, get_Minimum,
//                                   get_LargeChange, get_SmallChange (read-only)
//   IGridProvider                   IUnknown + GetItem, get_RowCount,
//                                   get_ColumnCount
// Each interface is a separate COM face (its own vtable pointer) because
// IRawElementProviderSimple and IRawElementProviderFragment are unrelated
// IUnknown-derived interfaces; QI returns the matching face.
//
// Loading: uiautomationcore.dll and oleaut32.dll are loaded by name with
// LoadLibraryW/GetProcAddress. There is no static foreign import, so Gate 1.3's
// PE import-table whitelist is unchanged.
//
// Parent/next/previous rule (the flat list carries no depth, so geometry
// supplies it): depth(i) is the number of earlier entries whose DIP rect
// strictly contains entry i's rect (inclusive left/top, inclusive right/bottom,
// but not an identical rect). The parent is the nearest earlier entry at
// depth-1; therefore a container role (List / Dialog / Scroll) owns every
// following entry drawn inside its rect until the first entry not contained in
// it, which sits at the container's depth or lower and closes the subtree.
// Siblings are the nearest same-parent neighbours in build order. Floating
// subtrees whose rect is outside every earlier rect become window children.
//
// Lifetime: one Bridge is heap-allocated by uia_attach and freed by
// uia_detach (the app runner defers detach before window_destroy). Providers
// and faces live inside that bridge, so their addresses are stable for as long
// as UIA can hold a reference. AddRef/Release never free a face: the bridge is
// the sole owner, and detach is the single release point.

// ---------------------------------------------------------------- COM types

// Face is the common head of every COM interface we expose. The vtable pointer
// must stay first: UIA treats a pointer to Face as the interface pointer.
Face :: struct {
	vtbl:  rawptr,
	owner: ^Provider,
}

Provider :: struct {
	bridge:    ^Bridge,
	index:     i32, // -1 = window root
	simple:    Face,
	fragment:  Face,
	root_face: Face,
	invoke:      Face,
	value:       Face,
	range_value: Face,
	grid:        Face,
	toggle:      Face,
}

// Entry_Node is the bridge-owned copy of one A11y_Entry. Strings are converted
// to UTF-16 at sync time because the core's slices die with the frame arena.
UIA_NAME_CAP  :: 256 // UTF-16 code units kept per entry
UIA_VALUE_CAP :: 256
UIA_DESC_CAP  :: 128
MAX_UIA_BRIDGES :: odui_core.MAX_WINDOWS

Entry_Node :: struct {
	id:       odui_core.Box_ID,
	role:     odui_core.A11y_Role,
	disabled: bool,
	focused:  bool,
	checked:  bool,
	rect:     [4]f32, // DIP, absolute
	name:     [UIA_NAME_CAP]u16,
	name_len: int,
	value:    [UIA_VALUE_CAP]u16,
	value_len: int,
	desc:     [UIA_DESC_CAP]u16,
	desc_len: int,
	range:    odui_core.A11y_Range,
	grid:     odui_core.A11y_Grid,
	depth:    int,
	parent:   int, // -1 = child of the window root
	next:     int, // -1 = none
	prev:     int,
}

Bridge :: struct {
	window:          ^odui_core.Window,
	hwnd:            win.HWND,
	allocator:       runtime.Allocator,
	runtime_base:    i32,
	nodes:           [odui_core.A11Y_ENTRY_CAP]Entry_Node,
	providers:       [odui_core.A11Y_ENTRY_CAP]Provider,
	count:           int,
	last_ids:        [odui_core.A11Y_ENTRY_CAP]odui_core.Box_ID,
	last_count:      int,
	last_focused_id: odui_core.Box_ID,
	root:            Provider,
	// §21 MSAA: the single IAccessible object served for OBJID_CLIENT, and its
	// empty IEnumVARIANT. Both live inside the bridge. msaa_refs counts the
	// bridge's own reference (1) plus one per object oleacc marshals, so detach
	// only frees when no client still holds one.
	msaa_root:     MSAA_Obj,
	msaa_enum:     MSAA_Enum,
	msaa_refs:     i32,
}

// UiaRect is the UIA bounding rectangle, in physical screen pixels.
Uia_Rect :: struct {
	left, top, width, height: f64,
}

// VARIANT is 24 bytes on x64: 8-byte header + 16-byte union. Only the members
// UIA reads are named; `pad` fixes the size.
Variant_Value :: struct #raw_union {
	bstr:     win.BSTR,
	i4:       i32,
	bool_val: i16,
	parray:   rawptr,
	punk:     rawptr,
	pad:      [16]u8,
}

VARIANT :: struct {
	vt:          u16,
	w_reserved1: u16,
	w_reserved2: u16,
	w_reserved3: u16,
	value:       Variant_Value,
}

VT_I4    :: u16(3)
VT_R8    :: u16(5)
VT_BSTR  :: u16(8)
VT_BOOL  :: u16(11)
VT_ARRAY :: u16(0x2000)

S_OK          :: win.HRESULT(0)
E_FAIL        :: win.HRESULT(-2147467259) // 0x80004005
E_NOINTERFACE :: win.HRESULT(-2147467262) // 0x80004002
E_INVALIDARG  :: win.HRESULT(-2147024809) // 0x80070057
E_NOTIMPL     :: win.HRESULT(-2147467263) // 0x80004001
UIA_E_ELEMENTNOTENABLED :: win.HRESULT(-2147220992) // 0x80040200

// WM_GETOBJECT object ids. UIA asks with UiaRootObjectId (-25); MSAA and some
// clients ask with OBJID_CLIENT (-4), so the bridge accepts both.
UIA_ROOT_OBJECT_ID :: i32(-25)
OBJID_CLIENT :: i32(-4)

PROVIDER_OPTIONS_SERVER_SIDE :: u32(1)

STRUCTURE_CHANGE_CHILDREN_INVALIDATED :: i32(2)

UIA_AUTOMATION_FOCUS_CHANGED_EVENT_ID :: i32(20005)
UIA_LIVE_REGION_CHANGED_EVENT_ID      :: i32(20024)
NOTIFICATION_KIND_ACTION_COMPLETED    :: i32(2)
NOTIFICATION_PROCESSING_MOST_RECENT   :: i32(3)

UIA_NAVIGATE_PARENT           :: i32(0)
UIA_NAVIGATE_NEXT_SIBLING     :: i32(1)
UIA_NAVIGATE_PREVIOUS_SIBLING :: i32(2)
UIA_NAVIGATE_FIRST_CHILD      :: i32(3)
UIA_NAVIGATE_LAST_CHILD       :: i32(4)

IID_IUNKNOWN                  := win.GUID{0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_RAW_SIMPLE                := win.GUID{0xD6DD68D1, 0x86FD, 0x4332, {0x86, 0x66, 0x9A, 0xBE, 0xDE, 0xA2, 0xD2, 0x4C}}
IID_RAW_FRAGMENT              := win.GUID{0xF7063DA8, 0x8359, 0x439C, {0x92, 0x97, 0xBB, 0xC5, 0x29, 0x9A, 0x7D, 0x87}}
IID_RAW_FRAGMENT_ROOT         := win.GUID{0x620E691C, 0xEA96, 0x4710, {0xA8, 0x50, 0x75, 0x4B, 0x24, 0xCE, 0x24, 0x17}}
IID_INVOKE_PROVIDER           := win.GUID{0x54FCB389, 0xB0AE, 0x4E63, {0x85, 0xED, 0xAF, 0x5B, 0x1C, 0x2B, 0x4F, 0x7E}}
IID_VALUE_PROVIDER            := win.GUID{0xA94CD8B1, 0x0844, 0x4CD6, {0x9D, 0x2D, 0x64, 0x05, 0x37, 0xAB, 0x39, 0xE9}}
IID_RANGE_VALUE_PROVIDER      := win.GUID{0x36DC7AEF, 0x33E6, 0x4691, {0xAF, 0xE1, 0x2B, 0xE7, 0x27, 0x4B, 0x3D, 0x33}}
IID_GRID_PROVIDER             := win.GUID{0xB17D6187, 0x0907, 0x464B, {0xA1, 0x68, 0x0E, 0xF1, 0x7A, 0x15, 0x72, 0xB1}}
IID_TOGGLE_PROVIDER           := win.GUID{0x36965E14, 0xAD99, 0x4479, {0x8E, 0x4C, 0x3F, 0xBA, 0x7C, 0x4A, 0x4D, 0x5F}}

// ---------------------------------------------------------------- dynamic API

Uia_Return_Raw_Element_Provider :: proc "system" (hwnd: win.HWND, wparam: win.WPARAM, lparam: win.LPARAM, provider: rawptr) -> win.LRESULT
Uia_Raise_Structure_Changed     :: proc "system" (provider: rawptr, change: i32, runtime_id: ^i32, runtime_id_len: i32) -> win.HRESULT
Uia_Raise_Automation_Event      :: proc "system" (provider: rawptr, event_id: i32) -> win.HRESULT
Uia_Raise_Notification_Event    :: proc "system" (provider: rawptr, notification_kind: i32, notification_processing: i32, display_string: win.BSTR, activity_id: win.BSTR) -> win.HRESULT
Uia_Clients_Are_Listening       :: proc "system" () -> win.BOOL
Uia_Host_Provider_From_Hwnd     :: proc "system" (hwnd: win.HWND, out: ^rawptr) -> win.HRESULT

Uia_Functions :: struct {
	return_raw:         Uia_Return_Raw_Element_Provider,
	raise_structure:    Uia_Raise_Structure_Changed,
	raise_event:        Uia_Raise_Automation_Event,
	raise_notification: Uia_Raise_Notification_Event,
	clients_listening:  Uia_Clients_Are_Listening,
	host_provider:      Uia_Host_Provider_From_Hwnd,
}

Ole_Functions :: struct {
	sys_alloc_string_len:     proc "system" (str: [^]u16, len: u32) -> win.BSTR,
	sys_free_string:          proc "system" (bstr: win.BSTR),
	safe_array_create_vector: proc "system" (vt: u16, lbound: i32, count: u32) -> rawptr,
	safe_array_destroy:       proc "system" (psa: rawptr) -> win.HRESULT,
	safe_array_access_data:   proc "system" (psa: rawptr, ppv: ^rawptr) -> win.HRESULT,
	safe_array_unaccess_data: proc "system" (psa: rawptr) -> win.HRESULT,
}

@(private)
g_uia: Uia_Functions
@(private)
g_ole: Ole_Functions
@(private)
g_uia_dll: win.HMODULE
@(private)
g_ole_dll: win.HMODULE
@(private)
g_bridges: [MAX_UIA_BRIDGES]^Bridge
@(private)
g_next_runtime_base: i32 = 1

// uia_functions exposes the resolved table so tests can assert lazy loading.
uia_functions :: proc() -> ^Uia_Functions {
	return &g_uia
}

// uia_load loads uiautomationcore.dll + oleaut32.dll and resolves every entry
// point. Idempotent; returns false (leaving the table nil) if any is missing.
uia_load :: proc() -> bool {
	if g_uia_dll != nil {
		return g_uia.return_raw != nil
	}
	uia_dll := win.LoadLibraryW("uiautomationcore.dll")
	if uia_dll == nil {
		return false
	}
	g_uia_dll = uia_dll
	g_uia = {
		return_raw         = transmute(Uia_Return_Raw_Element_Provider)win.GetProcAddress(uia_dll, "UiaReturnRawElementProvider"),
		raise_structure    = transmute(Uia_Raise_Structure_Changed)win.GetProcAddress(uia_dll, "UiaRaiseStructureChangedEvent"),
		raise_event        = transmute(Uia_Raise_Automation_Event)win.GetProcAddress(uia_dll, "UiaRaiseAutomationEvent"),
		raise_notification = transmute(Uia_Raise_Notification_Event)win.GetProcAddress(uia_dll, "UiaRaiseNotificationEvent"),
		clients_listening  = transmute(Uia_Clients_Are_Listening)win.GetProcAddress(uia_dll, "UiaClientsAreListening"),
		host_provider      = transmute(Uia_Host_Provider_From_Hwnd)win.GetProcAddress(uia_dll, "UiaHostProviderFromHwnd"),
	}
	if g_uia.return_raw == nil || g_uia.raise_structure == nil ||
	   g_uia.clients_listening == nil || g_uia.host_provider == nil {
		uia_unload()
		return false
	}

	ole_dll := win.LoadLibraryW("oleaut32.dll")
	if ole_dll == nil {
		uia_unload()
		return false
	}
	g_ole_dll = ole_dll
	g_ole = {
		sys_alloc_string_len     = transmute(proc "system" ([^]u16, u32) -> win.BSTR)win.GetProcAddress(ole_dll, "SysAllocStringLen"),
		sys_free_string          = transmute(proc "system" (win.BSTR))win.GetProcAddress(ole_dll, "SysFreeString"),
		safe_array_create_vector = transmute(proc "system" (u16, i32, u32) -> rawptr)win.GetProcAddress(ole_dll, "SafeArrayCreateVector"),
		safe_array_destroy       = transmute(proc "system" (rawptr) -> win.HRESULT)win.GetProcAddress(ole_dll, "SafeArrayDestroy"),
		safe_array_access_data   = transmute(proc "system" (rawptr, ^rawptr) -> win.HRESULT)win.GetProcAddress(ole_dll, "SafeArrayAccessData"),
		safe_array_unaccess_data = transmute(proc "system" (rawptr) -> win.HRESULT)win.GetProcAddress(ole_dll, "SafeArrayUnaccessData"),
	}
	if g_ole.sys_alloc_string_len == nil || g_ole.safe_array_create_vector == nil ||
	   g_ole.safe_array_access_data == nil || g_ole.safe_array_destroy == nil {
		uia_unload()
		return false
	}
	return true
}

// uia_unload releases both DLLs. Only valid when no bridge is attached (the
// tests use it to prove the function pointers start nil); live bridges keep
// their vtable entry points, so unloading under them would be a crash.
uia_unload :: proc() {
	for b in g_bridges {
		if b != nil {
			return
		}
	}
	if g_ole_dll != nil {
		win.FreeLibrary(g_ole_dll)
		g_ole_dll = nil
	}
	if g_uia_dll != nil {
		win.FreeLibrary(g_uia_dll)
		g_uia_dll = nil
	}
	g_uia = {}
	g_ole = {}
}

// ---------------------------------------------------------------- attach

// uia_attach installs the bridge on a core window. The app runner calls it
// once after the clipboard bridge; it is a no-op when the DLLs are absent.
uia_attach :: proc(win_core: ^odui_core.Window, state: ^Window_State) {
	if win_core == nil || state == nil {
		return
	}
	if !uia_load() {
		return
	}
	b := new(Bridge, context.allocator)
	if b == nil {
		return
	}
	b^ = {}
	b.window = win_core
	b.hwnd = state.hwnd
	b.allocator = context.allocator
	b.runtime_base = g_next_runtime_base
	g_next_runtime_base += 1
	b.msaa_refs = 1 // the bridge's own reference; detach drops it

	b.root.bridge = b
	b.root.index = -1
	b.root.simple = Face{vtbl = rawptr(&SIMPLE_VTABLE), owner = &b.root}
	b.root.fragment = Face{vtbl = rawptr(&FRAGMENT_VTABLE), owner = &b.root}
	b.root.root_face = Face{vtbl = rawptr(&ROOT_VTABLE), owner = &b.root}
	b.root.invoke = Face{vtbl = rawptr(&INVOKE_VTABLE), owner = &b.root}
	b.root.value = Face{vtbl = rawptr(&VALUE_VTABLE), owner = &b.root}
	b.root.range_value = Face{vtbl = rawptr(&RANGE_VALUE_VTABLE), owner = &b.root}
	b.root.grid = Face{vtbl = rawptr(&GRID_VTABLE), owner = &b.root}
	b.root.toggle = Face{vtbl = rawptr(&TOGGLE_VTABLE), owner = &b.root}

	registered := false
	for &slot in g_bridges {
		if slot == nil {
			slot = b
			registered = true
			break
		}
	}
	if !registered {
		free(b, b.allocator)
		return
	}

	win_core.a11y_bridge = b
	win_core.a11y_sync = uia_bridge_sync
}

// uia_detach removes the hook and frees the bridge. UIA faces become invalid,
// so the runner must detach before the HWND is destroyed.
uia_detach :: proc(win_core: ^odui_core.Window) {
	if win_core == nil {
		return
	}
	b := (^Bridge)(win_core.a11y_bridge)
	win_core.a11y_bridge = nil
	win_core.a11y_sync = nil
	win_core.a11y_invoke_req = 0
	win_core.a11y_focus_req = 0
	if b == nil {
		return
	}
	for &slot in g_bridges {
		if slot == b {
			slot = nil
			break
		}
	}
	// A screen reader may still hold the marshaled IAccessible/IVARIANT enum.
	// Clear what the objects read (window, hwnd, tree) and drop the bridge's own
	// reference; the last client Release frees the allocation (§21 MSAA).
	b.window = nil
	b.hwnd = nil
	b.count = 0
	msaa_bridge_release(b)
}

// uia_wm_getobject answers WM_GETOBJECT for UiaRootObjectId (UIA's request).
// OBJID_CLIENT belongs to the MSAA bridge (msaa_wm_getobject) and is not
// answered here. The tree served is
// the one published by the last completed frame: the core's ^Box and the
// entry name/value slices die at frame end, so the refresh (a11y_sync) happens
// there, before the arena rewind, not inside this handler.
uia_wm_getobject :: proc(hwnd: win.HWND, wparam: win.WPARAM, lparam: win.LPARAM) -> (res: win.LRESULT, handled: bool) {
	obj_id := i32(lparam)
	if obj_id != UIA_ROOT_OBJECT_ID {
		return 0, false
	}
	b := bridge_for_hwnd(hwnd)
	if b == nil || g_uia.return_raw == nil {
		return 0, false
	}
	return g_uia.return_raw(hwnd, wparam, lparam, rawptr(&b.root.simple)), true
}

@(private)
bridge_for_hwnd :: proc(hwnd: win.HWND) -> ^Bridge {
	for b in g_bridges {
		if b != nil && b.hwnd == hwnd {
			return b
		}
	}
	return nil
}

// ---------------------------------------------------------------- frame sync

// uia_bridge_sync is the core hook (Window.a11y_sync), called at frame end.
// It copies the tree, recomputes parent/sibling links, and raises one
// StructureChanged event when the id sequence changed.
@(private)
uia_bridge_sync :: proc(cx: ^odui_core.Context) {
	if cx == nil || cx.win == nil {
		return
	}
	b := (^Bridge)(cx.win.a11y_bridge)
	if b == nil {
		return
	}

	entries: [odui_core.A11Y_ENTRY_CAP]odui_core.A11y_Entry
	n := odui_core.a11y_collect(cx, entries[:])

	changed := n != b.last_count
	if !changed {
		for i in 0 ..< n {
			if entries[i].id != b.last_ids[i] {
				changed = true
				break
			}
		}
	}

	focused_idx := -1
	focused_id := odui_core.Box_ID(0)
	for i in 0 ..< n {
		node := &b.nodes[i]
		e := entries[i]
		node.id = e.id
		node.role = e.role
		node.disabled = e.disabled
		node.focused = e.focused
		node.checked = e.checked
		node.rect = e.rect
		node.name_len = utf8_to_utf16(node.name[:], e.name)
		node.value_len = utf8_to_utf16(node.value[:], e.value)
		node.desc_len = utf8_to_utf16(node.desc[:], e.description)
		node.range = e.range
		node.grid = e.grid

		if e.focused {
			focused_idx = i
			focused_id = e.id
		}

		p := &b.providers[i]
		if p.bridge == nil {
			provider_init(b, i)
		}
	}
	b.count = n
	build_tree(b.nodes[:n])

	for i in 0 ..< n {
		b.last_ids[i] = entries[i].id
	}
	b.last_count = n

	listening := g_uia.clients_listening != nil && g_uia.clients_listening() != win.BOOL(false)
	if changed && listening {
		_ = g_uia.raise_structure(rawptr(&b.root.simple), STRUCTURE_CHANGE_CHILDREN_INVALIDATED, nil, 0)
	}
	if listening {
		if focused_idx >= 0 && focused_id != b.last_focused_id && g_uia.raise_event != nil {
			_ = g_uia.raise_event(rawptr(&b.providers[focused_idx].simple), UIA_AUTOMATION_FOCUS_CHANGED_EVENT_ID)
		}
		if cx.a11y_live.count > 0 {
			if g_uia.raise_notification != nil {
				for txt in cx.a11y_live.texts[:cx.a11y_live.count] {
					buf: [256]u16
					n_units := utf8_to_utf16(buf[:], txt)
					bstr := bstr_from_units(buf[:n_units])
					if bstr != nil {
						_ = g_uia.raise_notification(
							rawptr(&b.root.simple),
							NOTIFICATION_KIND_ACTION_COMPLETED,
							NOTIFICATION_PROCESSING_MOST_RECENT,
							bstr,
							nil,
						)
						if g_ole.sys_free_string != nil {
							g_ole.sys_free_string(bstr)
						}
					}
				}
			} else if g_uia.raise_event != nil {
				_ = g_uia.raise_event(rawptr(&b.root.simple), UIA_LIVE_REGION_CHANGED_EVENT_ID)
			}
		}
	}
	b.last_focused_id = focused_id
}

// provider_init points one provider slot at the bridge and installs its COM
// faces.
@(private)
provider_init :: proc(b: ^Bridge, index: int) -> ^Provider {
	p := &b.providers[index]
	p.bridge = b
	p.index = i32(index)
	p.simple = Face{vtbl = rawptr(&SIMPLE_VTABLE), owner = p}
	p.fragment = Face{vtbl = rawptr(&FRAGMENT_VTABLE), owner = p}
	p.root_face = Face{vtbl = rawptr(&FRAGMENT_VTABLE), owner = p}
	p.invoke = Face{vtbl = rawptr(&INVOKE_VTABLE), owner = p}
	p.value = Face{vtbl = rawptr(&VALUE_VTABLE), owner = p}
	p.range_value = Face{vtbl = rawptr(&RANGE_VALUE_VTABLE), owner = p}
	p.grid = Face{vtbl = rawptr(&GRID_VTABLE), owner = p}
	p.toggle = Face{vtbl = rawptr(&TOGGLE_VTABLE), owner = p}
	return p
}

// uia_test_provider builds a one-node bridge and returns (bridge, provider) for
// tests/win32, which drives the COM pattern faces without a window. heap
// allocation, test-only: production providers live inside uia_attach's bridge.
uia_test_provider :: proc(
	window: ^odui_core.Window,
	id: odui_core.Box_ID,
	role: odui_core.A11y_Role,
	disabled: bool,
	range: odui_core.A11y_Range,
	grid: odui_core.A11y_Grid,
) -> (b: ^Bridge, p: ^Provider) {
	b = new(Bridge)
	b.window = window
	b.count = 1
	b.nodes[0].id = id
	b.nodes[0].role = role
	b.nodes[0].disabled = disabled
	b.nodes[0].range = range
	b.nodes[0].grid = grid
	return b, provider_init(b, 0)
}

// uia_test_free releases a bridge from uia_test_provider.
uia_test_free :: proc(b: ^Bridge) {
	if b != nil {
		free(b)
	}
}

// build_tree derives depth, parent and sibling links from the flat preorder
// list. See the file header for the exact containment rule.
@(private)
build_tree :: proc(nodes: []Entry_Node) {
	for i in 0 ..< len(nodes) {
		depth := 0
		for j in 0 ..< i {
			if rect_contains(nodes[j].rect, nodes[i].rect) {
				depth += 1
			}
		}
		nodes[i].depth = depth
	}
	for i in 0 ..< len(nodes) {
		parent := -1
		for j := i - 1; j >= 0; j -= 1 {
			if nodes[j].depth == nodes[i].depth - 1 {
				parent = j
				break
			}
		}
		nodes[i].parent = parent
		nodes[i].next = -1
		nodes[i].prev = -1
	}
	for i in 0 ..< len(nodes) {
		for j := i + 1; j < len(nodes); j += 1 {
			if nodes[j].parent == nodes[i].parent {
				nodes[i].next = j
				break
			}
		}
		for j := i - 1; j >= 0; j -= 1 {
			if nodes[j].parent == nodes[i].parent {
				nodes[i].prev = j
				break
			}
		}
	}
}

// rect_contains is strict: identical rects do not nest (two sibling rows often
// share the parent's full width).
@(private)
rect_contains :: proc(outer, inner: [4]f32) -> bool {
	inside := inner[0] >= outer[0] && inner[1] >= outer[1] &&
	          inner[2] <= outer[2] && inner[3] <= outer[3]
	strict := inner[0] > outer[0] || inner[1] > outer[1] ||
	          inner[2] < outer[2] || inner[3] < outer[3]
	return inside && strict
}

// utf8_to_utf16 writes at most len(dst) UTF-16 units, never splitting a
// surrogate pair, and returns the unit count written. Longer names are
// truncated at a rune boundary.
@(private)
utf8_to_utf16 :: proc(dst: []u16, s: string) -> int {
	n := 0
	i := 0
	for i < len(s) {
		r, size := utf8.decode_rune_in_string(s[i:])
		if size <= 0 {
			break
		}
		if r == utf8.RUNE_ERROR && size == 1 {
			r = 0xFFFD
		}
		if r >= 0x10000 {
			if n + 2 > len(dst) {
				break
			}
			hi, lo := utf16.encode_surrogate_pair(r)
			dst[n] = u16(hi)
			dst[n + 1] = u16(lo)
			n += 2
		} else {
			if n + 1 > len(dst) {
				break
			}
			if r >= 0xD800 && r <= 0xDFFF {
				r = 0xFFFD
			}
			dst[n] = u16(r)
			n += 1
		}
		i += size
	}
	return n
}

// ---------------------------------------------------------------- helpers

@(private)
face_owner :: #force_inline proc(this: rawptr) -> ^Provider {
	face := (^Face)(this)
	return face.owner
}

@(private)
node_of :: proc(p: ^Provider) -> ^Entry_Node {
	if p == nil || p.index < 0 || int(p.index) >= p.bridge.count {
		return nil
	}
	return &p.bridge.nodes[p.index]
}

@(private)
provider_at :: proc(b: ^Bridge, index: int) -> ^Provider {
	if index < 0 || index >= b.count {
		return nil
	}
	return &b.providers[index]
}

@(private)
guid_eq :: #force_inline proc(a, b: ^win.GUID) -> bool {
	return a^ == b^
}

@(private)
client_origin :: proc(hwnd: win.HWND) -> [2]f32 {
	pt := win.POINT{}
	if win.ClientToScreen(hwnd, &pt) != win.BOOL(false) {
		return {f32(pt.x), f32(pt.y)}
	}
	return {0, 0}
}

@(private)
dpi_scale_of :: proc(p: ^Provider) -> f32 {
	if p.bridge.window != nil && p.bridge.window.dpi_scale > 0 {
		return p.bridge.window.dpi_scale
	}
	return 1
}

@(private)
node_screen_rect :: proc(p: ^Provider, node: ^Entry_Node) -> [4]f32 {
	return odui_platform.uia_rect_dip_to_screen(node.rect, client_origin(p.bridge.hwnd), dpi_scale_of(p))
}

@(private)
bstr_from_units :: proc(units: []u16) -> win.BSTR {
	if len(units) == 0 || g_ole.sys_alloc_string_len == nil {
		return nil
	}
	return g_ole.sys_alloc_string_len(raw_data(units), u32(len(units)))
}

@(private)
safe_array_i4 :: proc(values: []i32) -> rawptr {
	if len(values) == 0 || g_ole.safe_array_create_vector == nil {
		return nil
	}
	sa := g_ole.safe_array_create_vector(VT_I4, 0, u32(len(values)))
	if sa == nil {
		return nil
	}
	data: rawptr
	if g_ole.safe_array_access_data(sa, &data) < 0 || data == nil {
		_ = g_ole.safe_array_destroy(sa)
		return nil
	}
	dst := ([^]i32)(data)
	for v, i in values {
		dst[i] = v
	}
	_ = g_ole.safe_array_unaccess_data(sa)
	return sa
}

@(private)
safe_array_f64 :: proc(values: []f64) -> rawptr {
	if len(values) == 0 || g_ole.safe_array_create_vector == nil {
		return nil
	}
	sa := g_ole.safe_array_create_vector(VT_R8, 0, u32(len(values)))
	if sa == nil {
		return nil
	}
	data: rawptr
	if g_ole.safe_array_access_data(sa, &data) < 0 || data == nil {
		_ = g_ole.safe_array_destroy(sa)
		return nil
	}
	dst := ([^]f64)(data)
	for v, i in values {
		dst[i] = v
	}
	_ = g_ole.safe_array_unaccess_data(sa)
	return sa
}

@(private)
pattern_of :: proc(node: ^Entry_Node) -> odui_platform.UIA_Pattern {
	return odui_platform.uia_pattern_for(node.role, node.range.set, node.grid.set)
}

@(private)
wake_for_request :: proc(b: ^Bridge) {
	if b.window != nil {
		b.window.wake_at_ns = time.now()._nsec
	}
	_ = win.PostMessageW(b.hwnd, WM_APP_WAKE, 0, 0)
}

// ---------------------------------------------------------------- property fill

@(private)
fill_property :: proc(p: ^Provider, property_id: i32, out: ^VARIANT) -> win.HRESULT {
	node := node_of(p)

	switch property_id {
	case odui_platform.UIA_NAME_PROPERTY_ID:
		out.vt = VT_BSTR
		if node != nil {
			out.value.bstr = bstr_from_units(node.name[:node.name_len])
		} else {
			out.value.bstr = bstr_from_units(ROOT_NAME[:])
		}
	case odui_platform.UIA_CONTROL_TYPE_PROPERTY_ID:
		out.vt = VT_I4
		out.value.i4 = node != nil ? odui_platform.uia_role_control_type(node.role) : odui_platform.UIA_WINDOW_CONTROL_TYPE
	case odui_platform.UIA_IS_ENABLED_PROPERTY_ID:
		out.vt = VT_BOOL
		out.value.bool_val = node == nil || !node.disabled ? i16(-1) : 0
	case odui_platform.UIA_HAS_KEYBOARD_FOCUS_PROPERTY_ID:
		out.vt = VT_BOOL
		out.value.bool_val = node != nil && node.focused ? i16(-1) : 0
	case odui_platform.UIA_IS_KEYBOARD_FOCUSABLE_PROPERTY_ID:
		out.vt = VT_BOOL
		out.value.bool_val = node != nil && odui_platform.uia_role_focusable(node.role) ? i16(-1) : 0
	case odui_platform.UIA_HELP_TEXT_PROPERTY_ID:
		if node != nil && node.desc_len > 0 {
			out.vt = VT_BSTR
			out.value.bstr = bstr_from_units(node.desc[:node.desc_len])
		} else {
			out.vt = VT_EMPTY
		}
	case odui_platform.UIA_BOUNDING_RECTANGLE_PROPERTY_ID:
		rect := node != nil ? node_screen_rect(p, node) : root_screen_rect(p)
		arr := safe_array_f64({f64(rect[0]), f64(rect[1]), f64(rect[2] - rect[0]), f64(rect[3] - rect[1])})
		if arr == nil {
			return E_FAIL
		}
		out.vt = VT_ARRAY | VT_R8
		out.value.parray = arr
	case odui_platform.UIA_RUNTIME_ID_PROPERTY_ID:
		full: [3]i32
		arr: rawptr
		if node != nil {
			full = odui_platform.uia_runtime_id_full(p.bridge.runtime_base, p.index)
			arr = safe_array_i4(full[:])
		} else {
			root_id := [2]i32{odui_platform.UIA_APPEND_RUNTIME_ID, p.bridge.runtime_base}
			arr = safe_array_i4(root_id[:])
		}
		if arr == nil {
			return E_FAIL
		}
		out.vt = VT_ARRAY | VT_I4
		out.value.parray = arr
	case odui_platform.UIA_NATIVE_WINDOW_HANDLE_PROPERTY_ID:
		out.vt = VT_I4
		out.value.i4 = i32(u32(uintptr(p.bridge.hwnd)))
	case odui_platform.UIA_PROCESS_ID_PROPERTY_ID:
		out.vt = VT_I4
		out.value.i4 = i32(win.GetCurrentProcessId())
	}
	return S_OK
}

@(private)
root_screen_rect :: proc(p: ^Provider) -> [4]f32 {
	origin := client_origin(p.bridge.hwnd)
	r: win.RECT
	w, h: f32
	if win.GetClientRect(p.bridge.hwnd, &r) != win.BOOL(false) {
		w = f32(r.right - r.left)
		h = f32(r.bottom - r.top)
	}
	return {origin[0], origin[1], origin[0] + w, origin[1] + h}
}

// ---------------------------------------------------------------- IUnknown

@(private)
com_query_interface :: proc "system" (this: rawptr, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || riid == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	switch {
	case guid_eq(riid, &IID_IUNKNOWN):
		out^ = this
	case guid_eq(riid, &IID_RAW_SIMPLE):
		out^ = rawptr(&p.simple)
	case guid_eq(riid, &IID_RAW_FRAGMENT):
		out^ = rawptr(&p.fragment)
	case guid_eq(riid, &IID_RAW_FRAGMENT_ROOT) && p.index < 0:
		out^ = rawptr(&p.root_face)
	case guid_eq(riid, &IID_INVOKE_PROVIDER):
		node := node_of(p)
		if node == nil || pattern_of(node) != .Invoke {
			return E_NOINTERFACE
		}
		out^ = rawptr(&p.invoke)
	case guid_eq(riid, &IID_VALUE_PROVIDER):
		node := node_of(p)
		if node == nil || pattern_of(node) != .Value {
			return E_NOINTERFACE
		}
		out^ = rawptr(&p.value)
	case guid_eq(riid, &IID_RANGE_VALUE_PROVIDER):
		node := node_of(p)
		if node == nil || pattern_of(node) != .Range_Value {
			return E_NOINTERFACE
		}
		out^ = rawptr(&p.range_value)
	case guid_eq(riid, &IID_GRID_PROVIDER):
		node := node_of(p)
		if node == nil || pattern_of(node) != .Grid {
			return E_NOINTERFACE
		}
		out^ = rawptr(&p.grid)
	case guid_eq(riid, &IID_TOGGLE_PROVIDER):
		node := node_of(p)
		if node == nil || pattern_of(node) != .Toggle {
			return E_NOINTERFACE
		}
		out^ = rawptr(&p.toggle)
	case:
		return E_NOINTERFACE
	}
	return S_OK
}

@(private)
com_add_ref :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return 1
}

@(private)
com_release :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	// The bridge owns every face; detach is the only release point.
	return 0
}

// ---------------------------------------------------------------- IRawElementProviderSimple

@(private)
simple_get_provider_options :: proc "system" (this: rawptr, out: ^u32) -> win.HRESULT {
	context = runtime.default_context()
	if out == nil {
		return E_INVALIDARG
	}
	// Server-side only: UIA marshals calls to the UI thread, matching the
	// core's single-threaded frame contract.
	out^ = PROVIDER_OPTIONS_SERVER_SIDE
	return S_OK
}

@(private)
simple_get_pattern_provider :: proc "system" (this: rawptr, pattern_id: i32, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	node := node_of(p)
	if node == nil {
		return S_OK
	}
	served := pattern_of(node)
	if served != .None && odui_platform.uia_pattern_id(served) == pattern_id {
		switch served {
		case .Invoke:      out^ = rawptr(&p.invoke)
		case .Value:       out^ = rawptr(&p.value)
		case .Range_Value: out^ = rawptr(&p.range_value)
		case .Grid:        out^ = rawptr(&p.grid)
		case .Toggle:      out^ = rawptr(&p.toggle)
		case .None:
		}
	}
	return S_OK
}

@(private)
simple_get_property_value :: proc "system" (this: rawptr, property_id: i32, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = {}
	return fill_property(p, property_id, out)
}

@(private)
simple_get_host_raw_element_provider :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if p.index >= 0 {
		// Only the fragment root exposes the window's own provider.
		return S_OK
	}
	if g_uia.host_provider == nil {
		return E_FAIL
	}
	return g_uia.host_provider(p.bridge.hwnd, out)
}

// ---------------------------------------------------------------- IRawElementProviderFragment

@(private)
fragment_navigate :: proc "system" (this: rawptr, direction: i32, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	b := p.bridge

	if p.index < 0 {
		switch direction {
		case UIA_NAVIGATE_FIRST_CHILD:
			for i in 0 ..< b.count {
				if b.nodes[i].parent < 0 {
					out^ = rawptr(&b.providers[i].fragment)
					break
				}
			}
		case UIA_NAVIGATE_LAST_CHILD:
			for i := b.count - 1; i >= 0; i -= 1 {
				if b.nodes[i].parent < 0 {
					out^ = rawptr(&b.providers[i].fragment)
					break
				}
			}
		case UIA_NAVIGATE_PARENT, UIA_NAVIGATE_NEXT_SIBLING, UIA_NAVIGATE_PREVIOUS_SIBLING:
			// The window root has none.
		}
		return S_OK
	}

	node := &b.nodes[p.index]
	switch direction {
	case UIA_NAVIGATE_PARENT:
		if node.parent >= 0 {
			out^ = rawptr(&b.providers[node.parent].fragment)
		} else {
			out^ = rawptr(&b.root.root_face)
		}
	case UIA_NAVIGATE_NEXT_SIBLING:
		if node.next >= 0 {
			out^ = rawptr(&b.providers[node.next].fragment)
		}
	case UIA_NAVIGATE_PREVIOUS_SIBLING:
		if node.prev >= 0 {
			out^ = rawptr(&b.providers[node.prev].fragment)
		}
	case UIA_NAVIGATE_FIRST_CHILD:
		for i := int(p.index) + 1; i < b.count; i += 1 {
			if b.nodes[i].parent == int(p.index) {
				out^ = rawptr(&b.providers[i].fragment)
				break
			}
		}
	case UIA_NAVIGATE_LAST_CHILD:
		for i := b.count - 1; i > int(p.index); i -= 1 {
			if b.nodes[i].parent == int(p.index) {
				out^ = rawptr(&b.providers[i].fragment)
				break
			}
		}
	}
	return S_OK
}

@(private)
fragment_get_runtime_id :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	arr: rawptr
	if p.index < 0 {
		root_id := [2]i32{odui_platform.UIA_APPEND_RUNTIME_ID, p.bridge.runtime_base}
		arr = safe_array_i4(root_id[:])
	} else {
		full := odui_platform.uia_runtime_id_full(p.bridge.runtime_base, p.index)
		arr = safe_array_i4(full[:])
	}
	if arr == nil {
		return E_FAIL
	}
	out^ = arr
	return S_OK
}

@(private)
fragment_get_bounding_rectangle :: proc "system" (this: rawptr, out: ^Uia_Rect) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	if p.index < 0 {
		rect := root_screen_rect(p)
		out^ = Uia_Rect {
			left   = f64(rect[0]),
			top    = f64(rect[1]),
			width  = f64(rect[2] - rect[0]),
			height = f64(rect[3] - rect[1]),
		}
		return S_OK
	}
	node := &p.bridge.nodes[p.index]
	rect := node_screen_rect(p, node)
	out^ = Uia_Rect {
		left   = f64(rect[0]),
		top    = f64(rect[1]),
		width  = f64(rect[2] - rect[0]),
		height = f64(rect[3] - rect[1]),
	}
	return S_OK
}

@(private)
fragment_get_embedded_fragment_roots :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	return S_OK
}

@(private)
fragment_set_focus :: proc "system" (this: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil {
		return S_OK
	}
	node := node_of(p)
	if node == nil {
		return S_OK
	}
	if p.bridge.window != nil {
		p.bridge.window.a11y_focus_req = node.id
		wake_for_request(p.bridge)
	}
	return S_OK
}

@(private)
fragment_get_fragment_root :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = rawptr(&p.bridge.root.root_face)
	return S_OK
}

// ---------------------------------------------------------------- fragment root extras

@(private)
root_element_provider_from_point :: proc "system" (this: rawptr, x: f64, y: f64, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	b := p.bridge
	px := f32(x)
	py := f32(y)
	best := -1
	for i in 0 ..< b.count {
		rect := node_screen_rect(p, &b.nodes[i])
		// Build order is focus order, so the latest containing entry is the
		// visually topmost/deepest one.
		if px >= rect[0] && py >= rect[1] && px <= rect[2] && py <= rect[3] {
			best = i
		}
	}
	out^ = best >= 0 ? rawptr(&b.providers[best].fragment) : rawptr(&b.root.root_face)
	return S_OK
}

@(private)
root_get_focus :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = rawptr(&p.bridge.root.root_face)
	for i in 0 ..< p.bridge.count {
		if p.bridge.nodes[i].focused {
			out^ = rawptr(&p.bridge.providers[i].fragment)
			break
		}
	}
	return S_OK
}

// ---------------------------------------------------------------- IInvokeProvider

@(private)
invoke_pattern_invoke :: proc "system" (this: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil {
		return S_OK
	}
	node := node_of(p)
	if node == nil || node.disabled {
		return S_OK
	}
	if p.bridge.window != nil {
		p.bridge.window.a11y_invoke_req = node.id
		wake_for_request(p.bridge)
	}
	return S_OK
}

// ---------------------------------------------------------------- IToggleProvider

@(private)
toggle_pattern_get_state :: proc "system" (this: rawptr, out: ^i32) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	node := node_of(p)
	if node == nil {
		return E_FAIL
	}
	out^ = node.checked ? 1 : 0 // ToggleState_On / ToggleState_Off
	return S_OK
}

@(private)
toggle_pattern_toggle :: proc "system" (this: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil {
		return S_OK
	}
	node := node_of(p)
	if node == nil || node.disabled {
		return S_OK
	}
	if p.bridge.window != nil {
		p.bridge.window.a11y_invoke_req = node.id
		wake_for_request(p.bridge)
	}
	return S_OK
}

// ---------------------------------------------------------------- IValueProvider

// BSTR_UNIT_CAP bounds how many UTF-16 units SetValue reads from the client's
// BSTR: the core queue keeps 255 UTF-8 bytes, and 256 units encode to at most
// 768 bytes. BSTR_UTF8_CAP is that worst case, so the conversion can never
// fail with ERROR_INSUFFICIENT_BUFFER.
BSTR_UNIT_CAP :: 256
BSTR_UTF8_CAP :: BSTR_UNIT_CAP * 3

@(private)
value_pattern_set_value :: proc "system" (this: rawptr, value: win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || p.bridge == nil || p.bridge.window == nil {
		return E_FAIL
	}
	node := node_of(p)
	if node == nil {
		return E_FAIL
	}
	if node.disabled {
		return UIA_E_ELEMENTNOTENABLED
	}
	// Only text fields accept a write; the other Value patterns (a slider
	// without a range) stay read-only even if a client calls anyway.
	if !odui_platform.uia_value_editable(node.role) {
		return E_FAIL
	}
	// A BSTR is a NUL-terminated UTF-16 buffer; measure it, then convert once
	// into a stack buffer. The result goes through the core's fixed queue, so
	// nothing here allocates. A NULL or empty BSTR still queues an empty write
	// (the "clear field" action); the queue supports a zero-length value.
	units := 0
	if value != nil {
		units_ptr := ([^]u16)(value)
		for units_ptr[units] != 0 {
			units += 1
			if units >= BSTR_UNIT_CAP {
				break
			}
		}
	}
	buf: [BSTR_UTF8_CAP]u8
	n := 0
	if units > 0 {
		converted := win.WideCharToMultiByte(
			win.CP_UTF8,
			0,
			win.LPCWSTR(value),
			i32(units),
			win.LPSTR(raw_data(buf[:])),
			i32(len(buf)),
			nil,
			nil,
		)
		if converted <= 0 {
			return E_FAIL
		}
		n = int(converted)
	}
	cx := odui_core.Context{win = p.bridge.window}
	odui_core.a11y_request_value(&cx, node.id, string(buf[:n]))
	wake_for_request(p.bridge)
	return S_OK
}

@(private)
value_pattern_get_value :: proc "system" (this: rawptr, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	node := node_of(p)
	if node == nil {
		return S_OK
	}
	out^ = bstr_from_units(node.value[:node.value_len])
	return S_OK
}

@(private)
value_pattern_get_is_read_only :: proc "system" (this: rawptr, out: ^win.BOOL) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	node := node_of(p)
	out^ = win.BOOL(!(node != nil && odui_platform.uia_value_editable(node.role)))
	return S_OK
}

// ---------------------------------------------------------------- IRangeValueProvider

@(private)
range_value_set_value :: proc "system" (this: rawptr, value: f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil {
		return E_INVALIDARG
	}
	node := node_of(p)
	if node == nil || node.role != .Slider || node.disabled || !node.range.set || node.range.readonly {
		return E_FAIL
	}
	if value < f64(node.range.min) || value > f64(node.range.max) {
		return E_INVALIDARG
	}
	b := p.bridge
	if b == nil || b.window == nil {
		return E_FAIL
	}
	b.window.a11y_range_req = node.id
	b.window.a11y_range_val = f32(value)
	wake_for_request(b)
	return S_OK
}

@(private)
range_value_get_value :: proc "system" (this: rawptr, out: ^f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = f64(node.range.value)
	}
	return S_OK
}

@(private)
range_value_get_is_read_only :: proc "system" (this: rawptr, out: ^win.BOOL) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	node := node_of(p)
	out^ = win.BOOL(!(node != nil && node.role == .Slider && !node.disabled && node.range.set && !node.range.readonly))
	return S_OK
}

@(private)
range_value_get_maximum :: proc "system" (this: rawptr, out: ^f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = f64(node.range.max)
	}
	return S_OK
}

@(private)
range_value_get_minimum :: proc "system" (this: rawptr, out: ^f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = f64(node.range.min)
	}
	return S_OK
}

@(private)
range_value_get_large_change :: proc "system" (this: rawptr, out: ^f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil && node.range.set {
		out^ = node.range.step > 0 ? f64(node.range.step) * 5 : f64(node.range.max - node.range.min) * 0.1
	}
	return S_OK
}

@(private)
range_value_get_small_change :: proc "system" (this: rawptr, out: ^f64) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = f64(node.range.step)
	}
	return S_OK
}

// ---------------------------------------------------------------- IGridProvider

@(private)
grid_get_item :: proc "system" (this: rawptr, row: i32, column: i32, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	// Cell navigation is out of scope this round: the grid advertises its
	// shape, not its children.
	if out != nil {
		out^ = nil
	}
	return E_FAIL
}

@(private)
grid_get_row_count :: proc "system" (this: rawptr, out: ^i32) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = i32(node.grid.rows)
	}
	return S_OK
}

@(private)
grid_get_column_count :: proc "system" (this: rawptr, out: ^i32) -> win.HRESULT {
	context = runtime.default_context()
	p := face_owner(this)
	if p == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = 0
	if node := node_of(p); node != nil {
		out^ = i32(node.grid.cols)
	}
	return S_OK
}

// ---------------------------------------------------------------- vtables

// Absolute slot indices follow IUnknown (0 QueryInterface, 1 AddRef,
// 2 Release) then the interface's declared method order.

@(private)
SIMPLE_VTABLE := [7]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(simple_get_provider_options),
	rawptr(simple_get_pattern_provider),
	rawptr(simple_get_property_value),
	rawptr(simple_get_host_raw_element_provider),
}

@(private)
FRAGMENT_VTABLE := [9]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(fragment_navigate),
	rawptr(fragment_get_runtime_id),
	rawptr(fragment_get_bounding_rectangle),
	rawptr(fragment_get_embedded_fragment_roots),
	rawptr(fragment_set_focus),
	rawptr(fragment_get_fragment_root),
}

@(private)
ROOT_VTABLE := [11]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(fragment_navigate),
	rawptr(fragment_get_runtime_id),
	rawptr(fragment_get_bounding_rectangle),
	rawptr(fragment_get_embedded_fragment_roots),
	rawptr(fragment_set_focus),
	rawptr(fragment_get_fragment_root),
	rawptr(root_element_provider_from_point),
	rawptr(root_get_focus),
}

@(private)
INVOKE_VTABLE := [4]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(invoke_pattern_invoke),
}

@(private)
TOGGLE_VTABLE := [5]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(toggle_pattern_get_state),
	rawptr(toggle_pattern_toggle),
}

@(private)
VALUE_VTABLE := [6]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(value_pattern_set_value),
	rawptr(value_pattern_get_value),
	rawptr(value_pattern_get_is_read_only),
}

// IRangeValueProvider: MIDL declares SetValue first, then the properties.
@(private)
RANGE_VALUE_VTABLE := [10]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(range_value_set_value),
	rawptr(range_value_get_value),
	rawptr(range_value_get_is_read_only),
	rawptr(range_value_get_maximum),
	rawptr(range_value_get_minimum),
	rawptr(range_value_get_large_change),
	rawptr(range_value_get_small_change),
}

// IGridProvider: GetItem, get_RowCount, get_ColumnCount.
@(private)
GRID_VTABLE := [6]rawptr{
	rawptr(com_query_interface),
	rawptr(com_add_ref),
	rawptr(com_release),
	rawptr(grid_get_item),
	rawptr(grid_get_row_count),
	rawptr(grid_get_column_count),
}

@(private)
ROOT_NAME := [6]u16{'W', 'i', 'n', 'd', 'o', 'w'}
