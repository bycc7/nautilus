#+build windows
package win32

import "base:runtime"
import "core:sync"
import win "core:sys/windows"

import odui_core "odui:core"
import odui_platform "odui:platform"

// §21 Windows MSAA (IAccessible) compatibility bridge.
//
// Older screen readers and automation tools do not use UIA. They ask for the
// window's accessible object with WM_GETOBJECT/OBJID_CLIENT and then address
// children by CHILDID (a long), not by IDispatch. This file serves that: one
// IAccessible object for the client area, with every frame node reachable as a
// child id.
//
// IAccessible derives from IDispatch, so the vtable carries the four IDispatch
// slots (GetTypeInfoCount/GetTypeInfo/GetIDsOfNames/Invoke) between IUnknown
// and the accessibility methods. The stubs answer "no type library" and
// DISP_E_MEMBERNOTFOUND; no client is expected to invoke a named member, but
// the slot layout must be exact or every method lands four slots off.
//
// Addressing follows src/platform/msaccess_map.odin: CHILDID_SELF (0) is the
// object itself; each element's DIRECT children are numbered locally from 1 in
// build order. Clients walk the tree with accNavigate and describe a node with
// get_accName/Role/State/Value/Location/DefaultAction. Writes (put_acc*) are
// not implemented; the UIA IValueProvider carries the write path.
//
// Lifetime: oleacc's LresultFromObject takes a reference on the object, so the
// bridge allocation is reference-counted (Bridge.msaa_refs). Detach drops the
// bridge's own reference and clears window/hwnd/count; a client still holding
// the marshaled object then sees an empty tree rather than freed memory, and
// the last Release frees the bridge.
//
// The tree is the one the UIA bridge copied at frame end (Bridge.nodes), so the
// two bridges always describe the same frame. oleacc.dll is loaded by name at
// first use; there is no static foreign import.

// IDispatch error codes (winerror.h) this bridge can answer.
DISP_E_MEMBERNOTFOUND :: win.HRESULT(-2147352573) // 0x80020003
DISP_E_UNKNOWNNAME    :: win.HRESULT(-2147352570) // 0x80020006

IID_IDISPATCH := win.GUID{0x00020400, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

// ---------------------------------------------------------------- oleacc

Lresult_From_Object :: proc "system" (riid: ^win.GUID, wparam: win.WPARAM, punk: rawptr) -> win.LRESULT

Msaa_Functions :: struct {
	lresult_from_object: Lresult_From_Object,
}

@(private)
g_msaa: Msaa_Functions
@(private)
g_oleacc: win.HMODULE
@(private)
g_msaa_loaded: bool

@(private)
msaa_load :: proc() -> bool {
	if g_msaa_loaded {
		return g_msaa.lresult_from_object != nil
	}
	g_msaa_loaded = true
	dll := win.LoadLibraryW("oleacc.dll")
	if dll == nil {
		return false
	}
	g_oleacc = dll
	g_msaa.lresult_from_object = transmute(Lresult_From_Object)win.GetProcAddress(dll, "LresultFromObject")
	return g_msaa.lresult_from_object != nil
}

// msaa_functions exposes the resolved table so tests can assert lazy loading.
msaa_functions :: proc() -> ^Msaa_Functions {
	return &g_msaa
}

IID_IAccessible   := win.GUID{0x618736E0, 0x3C3D, 0x11CF, {0x81, 0x0C, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}}
IID_IENUMVARIANT  := win.GUID{0x00020404, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

S_FALSE :: win.HRESULT(1)

// NAVDIR_* from oleacc.h.
NAVDIR_UP         :: i32(0x1)
NAVDIR_DOWN       :: i32(0x2)
NAVDIR_LEFT       :: i32(0x3)
NAVDIR_RIGHT      :: i32(0x4)
NAVDIR_NEXT       :: i32(0x5)
NAVDIR_PREVIOUS   :: i32(0x6)
NAVDIR_FIRSTCHILD :: i32(0x7)
NAVDIR_LASTCHILD  :: i32(0x8)

SELFLAG_TAKEFOCUS :: i32(0x1)

VT_EMPTY   :: u16(0)
VT_UNKNOWN :: u16(13)

// ---------------------------------------------------------------- objects

// MSAA_Obj is the IAccessible face served by LresultFromObject. Only the root
// object exists: clients address descendants by child id on it, so the pool is
// one object per window.
MSAA_Obj :: struct {
	vtbl:   rawptr,
	bridge: ^Bridge,
}

// MSAA_Enum is the empty IEnumVARIANT get_accSelection returns.
MSAA_Enum :: struct {
	vtbl:   rawptr,
	bridge: ^Bridge,
}

// msaa_root_object initializes the window's single IAccessible object.
msaa_root_object :: proc(b: ^Bridge) -> ^MSAA_Obj {
	if b == nil {
		return nil
	}
	b.msaa_root = MSAA_Obj{vtbl = rawptr(&MSAA_VTABLE), bridge = b}
	b.msaa_enum = MSAA_Enum{vtbl = rawptr(&ENUM_VARIANT_VTABLE), bridge = b}
	return &b.msaa_root
}

// ---------------------------------------------------------------- child ids

// msaa_children counts `index`'s direct children (-1 = the window root).
@(private)
msaa_children :: proc(b: ^Bridge, index: int) -> int {
	n := 0
	for i in 0 ..< b.count {
		if b.nodes[i].parent == index {
			n += 1
		}
	}
	return n
}

// msaa_child_index resolves a 1-based child id to a node index (-1 = none).
@(private)
msaa_child_index :: proc(b: ^Bridge, index: int, child_id: i32) -> int {
	if child_id <= 0 {
		return -1
	}
	seen := i32(0)
	for i in 0 ..< b.count {
		if b.nodes[i].parent == index {
			seen += 1
			if seen == child_id {
				return i
			}
		}
	}
	return -1
}

// msaa_child_id is the inverse of msaa_child_index: the local id of `node`
// under `index`, 0 when it is not a direct child (-1 when it IS `index`).
@(private)
msaa_child_id :: proc(b: ^Bridge, index: int, node: int) -> i32 {
	if node == index {
		return -1
	}
	seen := i32(0)
	for i in 0 ..< b.count {
		if b.nodes[i].parent == index {
			seen += 1
			if i == node {
				return seen
			}
		}
	}
	return 0
}

// msaa_target resolves the VARIANT child argument to a node index: -1 = the
// object itself (the root client area), -2 = an id with no such child, >= 0 =
// a node index.
@(private)
msaa_target :: proc(obj: ^MSAA_Obj, var: VARIANT) -> int {
	if var.vt != VT_I4 {
		return -1
	}
	if var.value.i4 <= odui_platform.MSAA_CHILDID_SELF {
		return -1
	}
	return msaa_child_index(obj.bridge, -1, var.value.i4)
}

// msaa_node returns the addressed node, or nil for the root/self.
@(private)
msaa_node :: proc(obj: ^MSAA_Obj, var: VARIANT) -> ^Entry_Node {
	index := msaa_target(obj, var)
	if index < 0 || index >= obj.bridge.count {
		return nil
	}
	return &obj.bridge.nodes[index]
}

@(private)
msaa_set_child_variant :: proc(out: ^VARIANT, child_id: i32) {
	out^ = {}
	out.vt = VT_I4
	out.value.i4 = child_id
}

@(private)
msaa_set_empty_variant :: proc(out: ^VARIANT) {
	out^ = {}
	out.vt = VT_EMPTY
}

@(private)
msaa_rect_screen :: proc(b: ^Bridge, rect_dip: [4]f32) -> [4]f32 {
	scale := f32(1)
	if b.window != nil && b.window.dpi_scale > 0 {
		scale = b.window.dpi_scale
	}
	return odui_platform.uia_rect_dip_to_screen(rect_dip, client_origin(b.hwnd), scale)
}

// ---------------------------------------------------------------- IAccessible

@(private)
msaa_query_interface :: proc "system" (this: rawptr, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || riid == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if guid_eq(riid, &IID_IUNKNOWN) || guid_eq(riid, &IID_IDISPATCH) || guid_eq(riid, &IID_IAccessible) {
		out^ = this
		return S_OK
	}
	return E_NOINTERFACE
}

@(private)
msaa_add_ref :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || obj.bridge == nil {
		return 0
	}
	// sync.atomic_add hands back the value before the add; COM wants the new one.
	return u32(sync.atomic_add(&obj.bridge.msaa_refs, 1) + 1)
}

@(private)
msaa_release :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || obj.bridge == nil {
		return 0
	}
	return msaa_bridge_release(obj.bridge)
}

// msaa_bridge_release drops one reference on the bridge allocation. oleacc
// holds one per marshaled IAccessible and the bridge holds its own until
// detach, so the last release frees it. Package-visible: uia_detach drops the
// bridge's own reference through it.
msaa_bridge_release :: proc(b: ^Bridge) -> u32 {
	// atomic_sub returns the count before the drop, so the remaining count is
	// that minus one; keying the free on the pre-value frees on a double release
	// and never frees the last reference.
	previous := sync.atomic_sub(&b.msaa_refs, 1)
	remaining := i32(previous) - 1
	if remaining == 0 {
		alloc := b.allocator
		free(b, alloc)
		return 0
	}
	return u32(max(remaining, 0))
}

// ---------------------------------------------------------------- IDispatch
//
// IAccessible inherits IDispatch. These four slots exist only so the vtable
// layout matches; the object serves no type information and no named members,
// which is what oleacc requires of a child-id-addressed accessible object.

@(private)
msaa_get_type_info_count :: proc "system" (this: rawptr, out: ^u32) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = 0
	}
	return S_OK
}

@(private)
msaa_get_type_info :: proc "system" (this: rawptr, type_info: u32, lcid: u32, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	return E_NOTIMPL
}

@(private)
msaa_get_ids_of_names :: proc "system" (
	this: rawptr,
	riid: ^win.GUID,
	names: ^[^]u16,
	name_count: u32,
	lcid: u32,
	disp_ids: ^i32,
) -> win.HRESULT {
	context = runtime.default_context()
	return DISP_E_UNKNOWNNAME
}

@(private)
msaa_invoke :: proc "system" (
	this: rawptr,
	member: i32,
	riid: ^win.GUID,
	lcid: u32,
	flags: u16,
	params: rawptr,
	result: ^VARIANT,
	excep: rawptr,
	arg_err: ^u32,
) -> win.HRESULT {
	context = runtime.default_context()
	return DISP_E_MEMBERNOTFOUND
}

@(private)
msaa_get_acc_parent :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	// Parent objects are not exposed as IDispatch; clients navigate by child id.
	return S_FALSE
}

@(private)
msaa_get_acc_child_count :: proc "system" (this: rawptr, out: ^i32) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = i32(msaa_children(obj.bridge, -1))
	return S_OK
}

@(private)
msaa_get_acc_child :: proc "system" (this: rawptr, var: VARIANT, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	// Descendants are addressed by child id, not by IDispatch.
	return S_FALSE
}

@(private)
msaa_get_acc_name :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if var.vt == VT_I4 && var.value.i4 > odui_platform.MSAA_CHILDID_SELF &&
	   msaa_target(obj, var) < 0 {
		return E_INVALIDARG
	}
	node := msaa_node(obj, var)
	if node == nil {
		out^ = bstr_from_units(ROOT_NAME[:])
		return S_OK
	}
	out^ = bstr_from_units(node.name[:node.name_len])
	return S_OK
}

@(private)
msaa_get_acc_value :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	node := msaa_node(obj, var)
	if node == nil {
		return S_FALSE
	}
	out^ = bstr_from_units(node.value[:node.value_len])
	return S_OK
}

@(private)
msaa_get_acc_description :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	node := msaa_node(obj, var)
	if node != nil && node.desc_len > 0 {
		out^ = bstr_from_units(node.desc[:node.desc_len])
		return S_OK
	}
	return S_FALSE
}

@(private)
msaa_get_acc_role :: proc "system" (this: rawptr, var: VARIANT, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	role := odui_platform.MSAA_ROLE_SYSTEM_CLIENT
	if node := msaa_node(obj, var); node != nil {
		role = odui_platform.msaa_role(node.role)
	}
	out^ = {}
	out.vt = VT_I4
	out.value.i4 = role
	return S_OK
}

@(private)
msaa_get_acc_state :: proc "system" (this: rawptr, var: VARIANT, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	state := i32(0)
	if node := msaa_node(obj, var); node != nil {
		value_buf: [odui_core.A11Y_VALUE_CAP * 3]u8 // 3 bytes per UTF-16 unit at most
		state = odui_platform.msaa_state(entry_of(node, value_buf[:]), node.focused)
	}
	out^ = {}
	out.vt = VT_I4
	out.value.i4 = state
	return S_OK
}

// entry_of adapts a bridge node back to the core shape the portable map takes.
// `value_buf` receives the node's UTF-8 value; the map reads it to decide
// STATE_SYSTEM_SELECTED, so the caller keeps it alive for the call.
@(private)
entry_of :: proc(node: ^Entry_Node, value_buf: []u8) -> odui_core.A11y_Entry {
	vlen := 0
	if node.value_len > 0 && len(value_buf) > 0 {
		vlen = int(win.WideCharToMultiByte(
			win.CP_UTF8,
			0,
			win.LPCWSTR(raw_data(node.value[:])),
			i32(node.value_len),
			win.LPSTR(raw_data(value_buf)),
			i32(len(value_buf)),
			nil,
			nil,
		))
		if vlen < 0 {
			vlen = 0
		}
	}
	return {
		id       = node.id,
		role     = node.role,
		value    = string(value_buf[:vlen]),
		disabled = node.disabled,
		focused  = node.focused,
		rect     = node.rect,
	}
}

@(private)
msaa_get_acc_help :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	return S_FALSE
}

@(private)
msaa_get_acc_help_topic :: proc "system" (this: rawptr, file: ^win.BSTR, var: VARIANT, topic: ^i32) -> win.HRESULT {
	context = runtime.default_context()
	return S_FALSE
}

@(private)
msaa_get_acc_keyboard_shortcut :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	return S_FALSE
}

@(private)
msaa_get_acc_focus :: proc "system" (this: rawptr, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	msaa_set_empty_variant(out)
	for i in 0 ..< obj.bridge.count {
		if !obj.bridge.nodes[i].focused {
			continue
		}
		id := msaa_child_id(obj.bridge, -1, i)
		switch {
		case id == -1:
			msaa_set_child_variant(out, odui_platform.MSAA_CHILDID_SELF)
		case id > 0:
			msaa_set_child_variant(out, id)
		case:
			// Focused node is outside this object's direct children: report the
			// top-level ancestor instead. Index 0 is a real parent too, so the
			// climb stops at -1, not at 0.
			root_index := i
			for obj.bridge.nodes[root_index].parent >= 0 {
				root_index = obj.bridge.nodes[root_index].parent
			}
			if top_id := msaa_child_id(obj.bridge, -1, root_index); top_id > 0 {
				msaa_set_child_variant(out, top_id)
			} else {
				return S_FALSE
			}
		}
		return S_OK
	}
	return S_FALSE
}

@(private)
msaa_get_acc_selection :: proc "system" (this: rawptr, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	// No pooled selection support this round: an empty enumerator, never a
	// null pointer.
	out^ = {}
	out.vt = VT_UNKNOWN
	out.value.punk = rawptr(&obj.bridge.msaa_enum)
	return S_OK
}

@(private)
msaa_get_acc_default_action :: proc "system" (this: rawptr, var: VARIANT, out: ^win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	node := msaa_node(obj, var)
	if node == nil || !odui_platform.msaa_actionable(node.role) {
		return S_FALSE
	}
	action := [6]u16{'P', 'r', 'e', 's', 's', 0}
	out^ = bstr_from_units(action[:5])
	return S_OK
}

@(private)
msaa_acc_select :: proc "system" (this: rawptr, flags: i32, var: VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil {
		return E_INVALIDARG
	}
	// TAKEFOCUS is supported; selection changes are out of scope.
	if flags & SELFLAG_TAKEFOCUS == 0 {
		return S_FALSE
	}
	node := msaa_node(obj, var)
	if node == nil || node.disabled {
		return S_FALSE
	}
	if obj.bridge.window != nil {
		obj.bridge.window.a11y_focus_req = node.id
		wake_for_request(obj.bridge)
	}
	return S_OK
}

@(private)
msaa_acc_location :: proc "system" (this: rawptr, left: ^i32, top: ^i32, width: ^i32, height: ^i32, var: VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || left == nil || top == nil || width == nil || height == nil {
		return E_INVALIDARG
	}
	left^ = 0
	top^ = 0
	width^ = 0
	height^ = 0
	node := msaa_node(obj, var)
	if node == nil {
		// The object itself is the window client area.
		origin := client_origin(obj.bridge.hwnd)
		scale := f32(1)
		size := [2]i32{0, 0}
		if obj.bridge.window != nil {
			if obj.bridge.window.dpi_scale > 0 {
				scale = obj.bridge.window.dpi_scale
			}
			size = obj.bridge.window.physical_size
		}
		left^ = i32(origin[0])
		top^ = i32(origin[1])
		width^ = size[0]
		height^ = size[1]
		return S_OK
	}
	r := msaa_rect_screen(obj.bridge, node.rect)
	left^ = i32(r[0])
	top^ = i32(r[1])
	width^ = i32(r[2] - r[0])
	height^ = i32(r[3] - r[1])
	return S_OK
}

@(private)
msaa_acc_navigate :: proc "system" (this: rawptr, nav_dir: i32, start: VARIANT, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	msaa_set_empty_variant(out)
	b := obj.bridge
	index := msaa_target(obj, start)

	switch nav_dir {
	case NAVDIR_FIRSTCHILD, NAVDIR_LASTCHILD:
		// A child's own children have no root-relative id, so an element object
		// cannot answer with one (same rule as NAVDIR_DOWN).
		if index >= 0 {
			return S_FALSE
		}
		count := msaa_children(b, index)
		if count <= 0 {
			return S_FALSE
		}
		msaa_set_child_variant(out, i32(nav_dir == NAVDIR_FIRSTCHILD ? 1 : count))
		return S_OK
	case NAVDIR_NEXT, NAVDIR_PREVIOUS:
		// Answers are child ids of the object this call was made on (the root),
		// so siblings only exist among the root's direct children.
		if index < 0 || b.nodes[index].parent >= 0 {
			return S_FALSE
		}
		id := msaa_child_id(b, -1, index)
		if id <= 0 {
			return S_FALSE
		}
		target := id + (nav_dir == NAVDIR_NEXT ? 1 : -1)
		if target <= 0 || int(target) > msaa_children(b, -1) {
			return S_FALSE
		}
		msaa_set_child_variant(out, target)
		return S_OK
	case NAVDIR_UP:
		if index < 0 {
			return S_FALSE
		}
		parent := b.nodes[index].parent
		if parent < 0 {
			msaa_set_child_variant(out, odui_platform.MSAA_CHILDID_SELF)
		} else if id := msaa_child_id(b, -1, parent); id > 0 {
			msaa_set_child_variant(out, id)
		} else {
			return S_FALSE
		}
		return S_OK
	case NAVDIR_DOWN:
		// Only the root's own children are addressable ids; a grandchild has no
		// id the root object can answer with.
		if index < 0 && msaa_children(b, -1) > 0 {
			msaa_set_child_variant(out, 1)
			return S_OK
		}
		return S_FALSE
	}
	return S_FALSE
}

@(private)
msaa_acc_hit_test :: proc "system" (this: rawptr, x: i32, y: i32, out: ^VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil || out == nil {
		return E_INVALIDARG
	}
	msaa_set_empty_variant(out)
	b := obj.bridge
	// Deepest node whose screen rect contains the point; ties go to the later
	// entry, which is the one painted on top (same rule as the UIA hit test).
	best := -1
	for i in 0 ..< b.count {
		r := msaa_rect_screen(b, b.nodes[i].rect)
		if f32(x) >= r[0] && f32(x) <= r[2] && f32(y) >= r[1] && f32(y) <= r[3] {
			best = i
		}
	}
	if best < 0 {
		return S_FALSE
	}
	// Report the direct child of the root that contains the hit. Index 0 is a
	// valid parent, so the climb ends at -1.
	root_index := best
	for b.nodes[root_index].parent >= 0 {
		root_index = b.nodes[root_index].parent
	}
	if id := msaa_child_id(b, -1, root_index); id > 0 {
		msaa_set_child_variant(out, id)
		return S_OK
	}
	return S_FALSE
}

@(private)
msaa_acc_do_default_action :: proc "system" (this: rawptr, var: VARIANT) -> win.HRESULT {
	context = runtime.default_context()
	obj := (^MSAA_Obj)(this)
	if obj == nil {
		return E_INVALIDARG
	}
	node := msaa_node(obj, var)
	if node == nil || node.disabled || !odui_platform.msaa_actionable(node.role) {
		return S_FALSE
	}
	if obj.bridge.window != nil {
		obj.bridge.window.a11y_invoke_req = node.id
		wake_for_request(obj.bridge)
	}
	return S_OK
}

@(private)
msaa_put_acc_name :: proc "system" (this: rawptr, var: VARIANT, name: win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	return E_NOTIMPL
}

@(private)
msaa_put_acc_value :: proc "system" (this: rawptr, var: VARIANT, value: win.BSTR) -> win.HRESULT {
	context = runtime.default_context()
	return E_NOTIMPL
}

// ---------------------------------------------------------------- IEnumVARIANT

@(private)
enum_query_interface :: proc "system" (this: rawptr, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || riid == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if guid_eq(riid, &IID_IUNKNOWN) || guid_eq(riid, &IID_IENUMVARIANT) {
		out^ = this
		return S_OK
	}
	return E_NOINTERFACE
}

@(private)
enum_add_ref :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	e := (^MSAA_Enum)(this)
	if e == nil || e.bridge == nil {
		return 0
	}
	return u32(sync.atomic_add(&e.bridge.msaa_refs, 1) + 1)
}

@(private)
enum_release :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	e := (^MSAA_Enum)(this)
	if e == nil || e.bridge == nil {
		return 0
	}
	return msaa_bridge_release(e.bridge)
}

@(private)
enum_next :: proc "system" (this: rawptr, count: u32, vars: ^VARIANT, fetched: ^u32) -> win.HRESULT {
	context = runtime.default_context()
	if fetched != nil {
		fetched^ = 0
	}
	return S_FALSE
}

@(private)
enum_skip :: proc "system" (this: rawptr, count: u32) -> win.HRESULT {
	context = runtime.default_context()
	return S_FALSE
}

@(private)
enum_reset :: proc "system" (this: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	return S_OK
}

@(private)
enum_clone :: proc "system" (this: rawptr, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if out != nil {
		out^ = this
	}
	return S_OK
}

// ---------------------------------------------------------------- vtables

// MSAA_VTABLE is the IAccessible vtable: IUnknown (3) + IDispatch (4) + the
// 21 accessibility methods, 28 slots total. The IDispatch block is mandatory —
// IAccessible derives from IDispatch, and a table without it shifts every
// method four slots and corrupts the client's stack on the first call.
@(private)
MSAA_VTABLE := [28]rawptr{
	rawptr(msaa_query_interface),
	rawptr(msaa_add_ref),
	rawptr(msaa_release),
	rawptr(msaa_get_type_info_count),
	rawptr(msaa_get_type_info),
	rawptr(msaa_get_ids_of_names),
	rawptr(msaa_invoke),
	rawptr(msaa_get_acc_parent),
	rawptr(msaa_get_acc_child_count),
	rawptr(msaa_get_acc_child),
	rawptr(msaa_get_acc_name),
	rawptr(msaa_get_acc_value),
	rawptr(msaa_get_acc_description),
	rawptr(msaa_get_acc_role),
	rawptr(msaa_get_acc_state),
	rawptr(msaa_get_acc_help),
	rawptr(msaa_get_acc_help_topic),
	rawptr(msaa_get_acc_keyboard_shortcut),
	rawptr(msaa_get_acc_focus),
	rawptr(msaa_get_acc_selection),
	rawptr(msaa_get_acc_default_action),
	rawptr(msaa_acc_select),
	rawptr(msaa_acc_location),
	rawptr(msaa_acc_navigate),
	rawptr(msaa_acc_hit_test),
	rawptr(msaa_acc_do_default_action),
	rawptr(msaa_put_acc_name),
	rawptr(msaa_put_acc_value),
}

@(private)
ENUM_VARIANT_VTABLE := [7]rawptr{
	rawptr(enum_query_interface),
	rawptr(enum_add_ref),
	rawptr(enum_release),
	rawptr(enum_next),
	rawptr(enum_skip),
	rawptr(enum_reset),
	rawptr(enum_clone),
}

// ---------------------------------------------------------------- WM_GETOBJECT

// msaa_wm_getobject answers WM_GETOBJECT/OBJID_CLIENT with the IAccessible
// object. UIA's own WM_GETOBJECT (UiaRootObjectId) is handled by uia.odin.
msaa_wm_getobject :: proc(hwnd: win.HWND, wparam: win.WPARAM, lparam: win.LPARAM) -> (res: win.LRESULT, handled: bool) {
	if i32(lparam) != OBJID_CLIENT {
		return 0, false
	}
	b := bridge_for_hwnd(hwnd)
	if b == nil || !msaa_load() || g_msaa.lresult_from_object == nil {
		return 0, false
	}
	obj := msaa_root_object(b)
	if obj == nil {
		return 0, false
	}
	return g_msaa.lresult_from_object(&IID_IAccessible, wparam, rawptr(obj)), true
}

// ---------------------------------------------------------------- test seam

// MSAA_Test_Node describes one node of a hand-built bridge for tests/win32.
MSAA_Test_Node :: struct {
	id:          odui_core.Box_ID,
	role:        odui_core.A11y_Role,
	name:        string,
	value:       string,
	description: string,
	disabled:    bool,
	focused:     bool,
	rect:        [4]f32,
	parent:      int, // -1 = top level
}

// msaa_test_build builds a bridge with `nodes` and returns it with the root
// IAccessible object. Test-only: production bridges come from uia_attach.
msaa_test_build :: proc(window: ^odui_core.Window, hwnd: win.HWND, nodes: []MSAA_Test_Node) -> (^Bridge, ^MSAA_Obj) {
	b := new(Bridge)
	b.window = window
	b.hwnd = hwnd
	b.msaa_refs = 1
	b.count = len(nodes)
	for node, i in nodes {
		b.nodes[i].id = node.id
		b.nodes[i].role = node.role
		b.nodes[i].disabled = node.disabled
		b.nodes[i].focused = node.focused
		b.nodes[i].rect = node.rect
		b.nodes[i].parent = node.parent
		b.nodes[i].name_len = utf8_to_utf16(b.nodes[i].name[:], node.name)
		b.nodes[i].value_len = utf8_to_utf16(b.nodes[i].value[:], node.value)
		b.nodes[i].desc_len = utf8_to_utf16(b.nodes[i].desc[:], node.description)
	}
	return b, msaa_root_object(b)
}

// msaa_test_free releases a bridge from msaa_test_build the way uia_detach
// does: clear what the objects read, drop the bridge's own reference, and let
// the last client Release free the allocation.
msaa_test_free :: proc(b: ^Bridge) {
	if b != nil {
		b.window = nil
		b.hwnd = nil
		b.count = 0
		_ = msaa_bridge_release(b)
	}
}

// msaa_test_vtable returns the IAccessible vtable (test seam).
msaa_test_vtable :: proc(obj: ^MSAA_Obj) -> [^]rawptr {
	if obj == nil {
		return nil
	}
	return transmute([^]rawptr)obj.vtbl
}

// msaa_child_variant and msaa_variant_i4 let tests build and read the VARIANTs
// the COM methods exchange without touching the private union fields.
msaa_child_variant :: proc(child_id: i32) -> VARIANT {
	v: VARIANT
	v.vt = VT_I4
	v.value.i4 = child_id
	return v
}

msaa_variant_i4 :: proc(v: VARIANT) -> i32 {
	if v.vt != VT_I4 {
		return 0
	}
	return v.value.i4
}

msaa_variant_is_empty :: proc(v: VARIANT) -> bool {
	return v.vt == VT_EMPTY
}
