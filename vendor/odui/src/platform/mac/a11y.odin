package mac

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:unicode/utf8"

import NS    "core:sys/darwin/Foundation"
import ObjC  "core:sys/darwin/ObjectiveC"
import NSApp "vendor:darwin/AppKit"

import odui_core     "odui:core"
import odui_platform "odui:platform"

// §21 macOS NSAccessibility bridge: AppKit mirror of src/platform/win32/uia.odin.
//
// Core publishes a flat semantic tree at frame end (Window.a11y_sync) before
// rewinding the frame arena. A11y_Bridge deep-copies each node's UTF-8 strings,
// reconstructs parent/child hierarchy via nsaccess_build_tree, and keeps one
// persistent ODUIA11yElement (NSAccessibilityElement subclass) per live Box_ID
// so VoiceOver's cursor stays anchored across repaints.
//
// Thread/lifetime safety: all ObjC element pointers are resolved through
// g_a11y_elements under g_a11y_mu. Removed or detached elements have their
// bindings deleted before release, so any element retained by AppKit past
// disappearance or a11y_detach degrades safely to nil/false without dangling
// pointer access.

A11Y_STR_CAP :: 256

A11y_Node :: struct {
	id:        odui_core.Box_ID,
	role:      odui_core.A11y_Role,
	disabled:  bool,
	focused:   bool,
	rect:      [4]f32, // DIP, top-down relative to content view
	name:      [A11Y_STR_CAP]u8,
	name_len:  int,
	value:     [A11Y_STR_CAP]u8,
	value_len: int,
	range:     odui_core.A11y_Range, // optional numeric range (sliders)
	grid:      odui_core.A11y_Grid, // optional rows x cols (grid containers)
	desc:      [A11Y_STR_CAP]u8,
	desc_len:  int,
	parent:    int, // -1 = direct child of ODUIView
	element:   ObjC.id,
}

A11y_Bridge :: struct {
	window:          ^odui_core.Window,
	state:           ^Window_State,
	view:            ^NSApp.View,
	wake_ev:         rawptr,
	allocator:       runtime.Allocator,
	nodes:           [odui_core.A11Y_ENTRY_CAP]A11y_Node,
	rects:           [odui_core.A11Y_ENTRY_CAP][4]f32,
	parents:         [odui_core.A11Y_ENTRY_CAP]int,
	count:           int,
	last_ids:        [odui_core.A11Y_ENTRY_CAP]odui_core.Box_ID,
	last_count:      int,
	last_focused_id: odui_core.Box_ID,
	elements:        map[odui_core.Box_ID]ObjC.id, // owned (+1 retain)
}

@(private = "file")
Element_Binding :: struct {
	bridge: ^A11y_Bridge,
	index:  int,
}

@(private = "file")
g_a11y_mu: sync.Mutex
@(private = "file")
g_a11y_bridges: map[rawptr]^A11y_Bridge // view rawptr -> bridge
@(private = "file")
g_a11y_elements: map[rawptr]Element_Binding // ObjC element ptr -> (bridge, slot)
@(private = "file")
g_a11y_class: ObjC.Class

@(private = "file")
g_sel_is_element: ObjC.SEL
@(private = "file")
g_sel_role: ObjC.SEL
@(private = "file")
g_sel_subrole: ObjC.SEL
@(private = "file")
g_sel_title: ObjC.SEL
@(private = "file")
g_sel_label: ObjC.SEL
@(private = "file")
g_sel_value: ObjC.SEL
@(private = "file")
g_sel_is_enabled: ObjC.SEL
@(private = "file")
g_sel_is_focused: ObjC.SEL
@(private = "file")
g_sel_set_focused: ObjC.SEL
@(private = "file")
g_sel_parent: ObjC.SEL
@(private = "file")
g_sel_children: ObjC.SEL
@(private = "file")
g_sel_frame: ObjC.SEL
@(private = "file")
g_sel_identifier: ObjC.SEL
@(private = "file")
g_sel_perform_press: ObjC.SEL
@(private = "file")
g_sel_set_value: ObjC.SEL
@(private = "file")
g_sel_min_value: ObjC.SEL
@(private = "file")
g_sel_max_value: ObjC.SEL
@(private = "file")
g_sel_row_count: ObjC.SEL
@(private = "file")
g_sel_column_count: ObjC.SEL
@(private = "file")
g_sel_help: ObjC.SEL
@(private = "file")
g_sel_perform_increment: ObjC.SEL
@(private = "file")
g_sel_perform_decrement: ObjC.SEL

@(private = "file")
init_a11y_selectors_locked :: proc() {
	if g_sel_perform_press != nil {
		return
	}
	g_sel_is_element    = ObjC.sel_registerName("isAccessibilityElement")
	g_sel_role          = ObjC.sel_registerName("accessibilityRole")
	g_sel_subrole       = ObjC.sel_registerName("accessibilitySubrole")
	g_sel_title         = ObjC.sel_registerName("accessibilityTitle")
	g_sel_label         = ObjC.sel_registerName("accessibilityLabel")
	g_sel_value         = ObjC.sel_registerName("accessibilityValue")
	g_sel_is_enabled    = ObjC.sel_registerName("isAccessibilityEnabled")
	g_sel_is_focused    = ObjC.sel_registerName("isAccessibilityFocused")
	g_sel_set_focused   = ObjC.sel_registerName("setAccessibilityFocused:")
	g_sel_parent        = ObjC.sel_registerName("accessibilityParent")
	g_sel_children      = ObjC.sel_registerName("accessibilityChildren")
	g_sel_frame         = ObjC.sel_registerName("accessibilityFrame")
	g_sel_identifier    = ObjC.sel_registerName("accessibilityIdentifier")
	g_sel_perform_press = ObjC.sel_registerName("accessibilityPerformPress")
	g_sel_set_value     = ObjC.sel_registerName("setAccessibilityValue:")
	g_sel_min_value     = ObjC.sel_registerName("accessibilityMinValue")
	g_sel_max_value     = ObjC.sel_registerName("accessibilityMaxValue")
	g_sel_row_count         = ObjC.sel_registerName("accessibilityRowCount")
	g_sel_column_count      = ObjC.sel_registerName("accessibilityColumnCount")
	g_sel_help              = ObjC.sel_registerName("accessibilityHelp")
	g_sel_perform_increment = ObjC.sel_registerName("accessibilityPerformIncrement")
	g_sel_perform_decrement = ObjC.sel_registerName("accessibilityPerformDecrement")
}

@(private = "file")
retain_obj :: proc(obj: ObjC.id) -> ObjC.id {
	if obj == nil {
		return nil
	}
	return ObjC.id((^NS.Object)(obj)->retain())
}

@(private = "file")
autorelease_obj :: proc(obj: ObjC.id) -> ObjC.id {
	if obj == nil {
		return nil
	}
	return ObjC.id((^NS.Object)(obj)->autorelease())
}

@(private = "file")
ns_str :: proc(s: string) -> ^NS.String {
	if len(s) == 0 {
		return nil
	}
	// Copy UTF-8 bytes into an owned NSString (initWithOdinString is NoCopy and
	// would dangle once stack buffers or node slots are reused).
	str := NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)
	if str == nil {
		return nil
	}
	return (^NS.String)((^NS.Object)(str)->autorelease())
}

// copy_utf8_trunc copies at most len(dst) bytes of valid UTF-8, never splitting
// a multi-byte rune at the end of the buffer.
@(private = "file")
copy_utf8_trunc :: proc(dst: []u8, src: string) -> int {
	if len(dst) == 0 || len(src) == 0 {
		return 0
	}
	if len(src) <= len(dst) {
		copy(dst, transmute([]u8)src)
		return len(src)
	}
	n := 0
	i := 0
	for i < len(src) {
		_, size := utf8.decode_rune_in_string(src[i:])
		if size <= 0 || n + size > len(dst) {
			break
		}
		copy(dst[n:n + size], transmute([]u8)src[i:i + size])
		n += size
		i += size
	}
	return n
}

@(private = "file")
node_name :: proc(n: ^A11y_Node) -> string {
	return string(n.name[:n.name_len])
}

@(private = "file")
node_value :: proc(n: ^A11y_Node) -> string {
	return string(n.value[:n.value_len])
}

@(private = "file")
role_uses_title :: proc(role: odui_core.A11y_Role) -> bool {
	#partial switch role {
	case .Button, .Toggle_Button, .Checkbox, .Radio, .Menu_Item, .Tab:
		return true
	}
	return false
}

@(private = "file")
role_uses_bool_value :: proc(role: odui_core.A11y_Role) -> bool {
	#partial switch role {
	case .Toggle_Button, .Checkbox, .Radio, .Tab:
		return true
	}
	return false
}

// ---------------------------------------------------------------- ObjC class

@(private = "file")
_a11y_element_class_locked :: proc() -> ObjC.Class {
	init_a11y_selectors_locked()
	if g_a11y_class != nil {
		return g_a11y_class
	}
	if existing := ObjC.objc_lookUpClass("ODUIA11yElement"); existing != nil {
		g_a11y_class = existing
		return existing
	}
	super := ObjC.objc_lookUpClass("NSAccessibilityElement")
	if super == nil {
		return nil
	}
	cls := ObjC.objc_allocateClassPair(super, "ODUIA11yElement", 0)
	if cls == nil {
		return nil
	}

	_ = ObjC.class_addMethod(cls, g_sel_is_element,
		auto_cast a11y_el_is_element, "B@:")
	_ = ObjC.class_addMethod(cls, g_sel_role,
		auto_cast a11y_el_role, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_subrole,
		auto_cast a11y_el_subrole, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_title,
		auto_cast a11y_el_title, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_label,
		auto_cast a11y_el_label, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_value,
		auto_cast a11y_el_value, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_is_enabled,
		auto_cast a11y_el_is_enabled, "B@:")
	_ = ObjC.class_addMethod(cls, g_sel_is_focused,
		auto_cast a11y_el_is_focused, "B@:")
	_ = ObjC.class_addMethod(cls, g_sel_set_focused,
		auto_cast a11y_el_set_focused, "v@:B")
	_ = ObjC.class_addMethod(cls, g_sel_parent,
		auto_cast a11y_el_parent, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_children,
		auto_cast a11y_el_children, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_frame,
		auto_cast a11y_el_frame, "{CGRect={CGPoint=dd}{CGSize=dd}}@:")
	_ = ObjC.class_addMethod(cls, g_sel_identifier,
		auto_cast a11y_el_identifier, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_perform_press,
		auto_cast a11y_el_perform_press, "B@:")
	_ = ObjC.class_addMethod(cls, g_sel_set_value,
		auto_cast a11y_el_set_value, "v@:@")
	_ = ObjC.class_addMethod(cls, g_sel_min_value,
		auto_cast a11y_el_min_value, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_max_value,
		auto_cast a11y_el_max_value, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_row_count,
		auto_cast a11y_el_row_count, "q@:")
	_ = ObjC.class_addMethod(cls, g_sel_column_count,
		auto_cast a11y_el_column_count, "q@:")
	_ = ObjC.class_addMethod(cls, g_sel_help,
		auto_cast a11y_el_help, "@@:")
	_ = ObjC.class_addMethod(cls, g_sel_perform_increment,
		auto_cast a11y_el_perform_increment, "B@:")
	_ = ObjC.class_addMethod(cls, g_sel_perform_decrement,
		auto_cast a11y_el_perform_decrement, "B@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilitySelectorAllowed:"),
		auto_cast a11y_el_selector_allowed, "B@::")

	ObjC.objc_registerClassPair(cls)
	g_a11y_class = cls
	return cls
}

@(private = "file")
ensure_a11y_globals_locked :: proc() {
	if g_a11y_bridges.allocator.procedure == nil {
		g_a11y_bridges = make(map[rawptr]^A11y_Bridge, 8, runtime.default_allocator())
	}
	if g_a11y_elements.allocator.procedure == nil {
		g_a11y_elements = make(map[rawptr]Element_Binding, 128, runtime.default_allocator())
	}
}

@(private = "file")
create_a11y_element_locked :: proc() -> ObjC.id {
	cls := _a11y_element_class_locked()
	if cls == nil {
		return nil
	}
	obj := ObjC.class_createInstance(cls, 0)
	if obj == nil {
		return nil
	}
	return ObjC.id((^NS.Object)(obj)->init())
}

@(private = "file")
lookup_element_locked :: proc(self: ObjC.id) -> (b: ^A11y_Bridge, n: ^A11y_Node, idx: int, ok: bool) {
	binding, exists := g_a11y_elements[rawptr(self)]
	if !exists || binding.bridge == nil {
		return nil, nil, -1, false
	}
	b = binding.bridge
	if binding.index < 0 || binding.index >= b.count {
		return nil, nil, -1, false
	}
	return b, &b.nodes[binding.index], binding.index, true
}

@(private = "file")
view_content_screen_rect :: proc(view: ^NSApp.View) -> [4]f64 {
	if view == nil {
		return {}
	}
	win := view->window()
	if win != nil {
		r := win->contentRectForFrameRect(win->frame())
		return {f64(r.origin.x), f64(r.origin.y), f64(r.size.width), f64(r.size.height)}
	}
	// Headless fallback (unit tests without NSWindow): use the view's own frame.
	r := view->frame()
	return {f64(r.origin.x), f64(r.origin.y), f64(r.size.width), f64(r.size.height)}
}

// wake_for_a11y_request wakes both the MPSC wake semaphore (when present) and
// AppKit's nextEventMatchingMask loop via an .ApplicationDefined NSEvent.
// Takes snapshotted values so callers never touch A11y_Bridge after unlocking.
@(private = "file")
wake_for_a11y_request :: proc(wake_ev: rawptr, view: ^NSApp.View) {
	if wake_ev != nil {
		wake_event_signal(wake_ev)
	}
	if view != nil && view->window() != nil {
		app := NSApp.Application.sharedApplication()
		if app != nil {
			ev := NSApp.Event.otherEventWithType(
				.ApplicationDefined, {}, {}, 0, 0, nil, 0, 0, 0,
			)
			if ev != nil {
				app->postEvent(ev, true)
			}
		}
	}
}

// ---------------------------------------------------------------- attach / detach

// a11y_attach attaches a macOS NSAccessibility bridge to `win_core` and its
// content `ODUIView`. Must be paired with a11y_detach before window_destroy.
a11y_attach :: proc(win_core: ^odui_core.Window, st: ^Window_State, wake_ev: rawptr = nil) {
	if win_core == nil || st == nil || st.ns_view == nil {
		return
	}
	if win_core.a11y_bridge != nil {
		return
	}
	alloc := runtime.default_allocator()
	b := new(A11y_Bridge, alloc)
	b^ = A11y_Bridge{
		window    = win_core,
		state     = st,
		view      = (^NSApp.View)(st.ns_view),
		wake_ev   = wake_ev,
		allocator = alloc,
		elements  = make(map[odui_core.Box_ID]ObjC.id, 64, alloc),
	}

	sync.mutex_lock(&g_a11y_mu)
	ensure_a11y_globals_locked()
	_ = _a11y_element_class_locked()
	g_a11y_bridges[st.ns_view] = b
	sync.mutex_unlock(&g_a11y_mu)

	win_core.a11y_bridge = b
	win_core.a11y_sync = a11y_bridge_sync
}

// a11y_detach unregisters the bridge, clears all element bindings before
// releasing ObjC objects (so AppKit-retained elements never dereference freed
// memory), and frees the bridge.
a11y_detach :: proc(win_core: ^odui_core.Window) {
	if win_core == nil {
		return
	}
	b := (^A11y_Bridge)(win_core.a11y_bridge)
	win_core.a11y_bridge = nil
	win_core.a11y_sync = nil
	win_core.a11y_invoke_req = 0
	win_core.a11y_focus_req = 0
	if b == nil {
		return
	}

	sync.mutex_lock(&g_a11y_mu)
	if b.view != nil {
		if cur, ok := g_a11y_bridges[rawptr(b.view)]; ok && cur == b {
			delete_key(&g_a11y_bridges, rawptr(b.view))
		}
	}
	for _, el in b.elements {
		if el != nil {
			delete_key(&g_a11y_elements, rawptr(el))
		}
	}
	sync.mutex_unlock(&g_a11y_mu)

	for _, el in b.elements {
		if el != nil {
			(^NS.Object)(el)->release()
		}
	}
	delete(b.elements)
	free(b, b.allocator)
}

// ---------------------------------------------------------------- frame sync

// a11y_bridge_sync is the core hook (Window.a11y_sync), called at frame end
// before the frame arena rewinds. Deep-copies node strings, updates the Box_ID
// element pool, and posts AppKit notifications when state changed.
@(private = "file")
a11y_bridge_sync :: proc(cx: ^odui_core.Context) {
	if cx == nil || cx.win == nil {
		return
	}
	b := (^A11y_Bridge)(cx.win.a11y_bridge)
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

	for i in 0 ..< n {
		b.rects[i] = entries[i].rect
	}
	odui_platform.nsaccess_build_tree(b.rects[:n], b.parents[:n])

	// Track live Box_IDs so vanished elements can be unbound and released.
	live_ids := make(map[odui_core.Box_ID]bool, max(16, n), b.allocator)
	defer delete(live_ids)
	stale_objs := make([dynamic]ObjC.id, 0, 16, b.allocator)
	defer delete(stale_objs)

	focused_id: odui_core.Box_ID = 0
	focused_el: ObjC.id = nil

	sync.mutex_lock(&g_a11y_mu)
	for i in 0 ..< n {
		e := entries[i]
		node := &b.nodes[i]
		node.id = e.id
		node.role = e.role
		node.disabled = e.disabled
		node.focused = e.focused
		node.rect = e.rect
		node.name_len = copy_utf8_trunc(node.name[:], e.name)
		node.value_len = copy_utf8_trunc(node.value[:], e.value)
		node.range = e.range
		node.grid = e.grid
		node.desc_len = copy_utf8_trunc(node.desc[:], e.description)
		node.parent = b.parents[i]

		live_ids[e.id] = true
		el, exists := b.elements[e.id]
		if !exists || el == nil {
			el = create_a11y_element_locked()
			if el != nil {
				b.elements[e.id] = el
			}
		}
		node.element = el
		if el != nil {
			g_a11y_elements[rawptr(el)] = Element_Binding{bridge = b, index = i}
		}
		if e.focused {
			focused_id = e.id
			focused_el = el
		}
	}
	b.count = n

	// Prune elements whose Box_ID is no longer present this frame.
	dead_keys := make([dynamic]odui_core.Box_ID, 0, 16, b.allocator)
	defer delete(dead_keys)
	for id, el in b.elements {
		if !live_ids[id] {
			append(&dead_keys, id)
			if el != nil {
				delete_key(&g_a11y_elements, rawptr(el))
				append(&stale_objs, el)
			}
		}
	}
	for id in dead_keys {
		delete_key(&b.elements, id)
	}
	sync.mutex_unlock(&g_a11y_mu)

	for el in stale_objs {
		(^NS.Object)(el)->release()
	}

	for i in 0 ..< n {
		b.last_ids[i] = entries[i].id
	}
	b.last_count = n

	prev_focused := b.last_focused_id
	b.last_focused_id = focused_id

	// Notifications only fire when hosted in a real NSWindow (headless unit
	// tests without NSWindow stay quiet and deterministic).
	if b.view == nil || b.view->window() == nil {
		return
	}

	NSApp.scoped_autoreleasepool()
	if changed {
		NSApp.AccessibilityPostNotification(
			ObjC.id(b.view),
			NSApp.AccessibilityNotificationName(NSApp.AccessibilityLayoutChangedNotification),
		)
	}
	if focused_id != prev_focused && focused_el != nil {
		NSApp.AccessibilityPostNotification(
			focused_el,
			NSApp.AccessibilityNotificationName(NSApp.AccessibilityFocusedUIElementChangedNotification),
		)
	}
	if cx.a11y_live.count > 0 {
		app := NSApp.Application.sharedApplication()
		if app != nil {
			prio := NS.Number.numberWithI32(50) // NSAccessibilityPriorityMedium
			for i in 0 ..< cx.a11y_live.count {
				msg := ns_str(cx.a11y_live.texts[i])
				if msg == nil {
					continue
				}
				vals := [2]NS.id{NS.id(msg), NS.id(prio)}
				keys := [2]^NS.Copying{
					(^NS.Copying)(NSApp.AccessibilityAnnouncementKey),
					(^NS.Copying)(NSApp.AccessibilityPriorityKey),
				}
				info := NS.Dictionary.dictionaryWithObjects_forKeys_count(&vals[0], &keys[0], 2)
				if info != nil {
					NSApp.AccessibilityPostNotificationWithUserInfo(
						ObjC.id(app),
						NSApp.AccessibilityNotificationName(NSApp.AccessibilityAnnouncementRequestedNotification),
						info,
					)
				}
			}
		}
	}
}

// ---------------------------------------------------------------- ODUIView hooks

// collect_children_retained_locked snapshots direct child ObjC pointers and
// retains each one while holding g_a11y_mu; caller builds NSArray and releases
// the temporary retains after unlocking so zero Foundation calls run under lock.
@(private = "file")
collect_children_retained_locked :: proc(b: ^A11y_Bridge, parent_idx: int, out: []NS.id) -> int {
	if b == nil || b.count == 0 {
		return 0
	}
	k := 0
	for i in 0 ..< b.count {
		if k >= len(out) {
			break
		}
		if b.nodes[i].parent == parent_idx && b.nodes[i].element != nil {
			out[k] = NS.id(retain_obj(b.nodes[i].element))
			k += 1
		}
	}
	return k
}

@(private = "file")
make_array_releasing :: proc(objs: []NS.id) -> ^NS.Array {
	defer {
		for o in objs {
			if o != nil {
				(^NS.Object)(o)->release()
			}
		}
	}
	if len(objs) == 0 {
		return NS.Array.array()
	}
	return NS.Array.arrayWithObjects_count(&objs[0], NS.UInteger(len(objs)))
}

a11y_view_is_element :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	return true
}

a11y_view_role :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	return ObjC.id(ns_str("AXGroup"))
}

a11y_view_children :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	objs: [odui_core.A11Y_ENTRY_CAP]NS.id
	sync.mutex_lock(&g_a11y_mu)
	b := g_a11y_bridges[rawptr(self)]
	k := collect_children_retained_locked(b, -1, objs[:])
	sync.mutex_unlock(&g_a11y_mu)
	return ObjC.id(make_array_releasing(objs[:k]))
}

a11y_view_focused :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	out: ObjC.id = nil
	sync.mutex_lock(&g_a11y_mu)
	b := g_a11y_bridges[rawptr(self)]
	if b != nil {
		for i in 0 ..< b.count {
			if b.nodes[i].focused && b.nodes[i].element != nil {
				out = retain_obj(b.nodes[i].element)
				break
			}
		}
	}
	sync.mutex_unlock(&g_a11y_mu)
	if out != nil {
		return autorelease_obj(out)
	}
	return self
}

a11y_view_hit_test :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, pt: NS.Point) -> ObjC.id {
	context = runtime.default_context()
	// Snapshot view bounds outside g_a11y_mu so AppKit window/view queries
	// never re-enter under lock.
	view := (^NSApp.View)(self)
	content := view_content_screen_rect(view)
	dip_pt := odui_platform.nsaccess_screen_to_dip({f64(pt.x), f64(pt.y)}, content)
	if dip_pt[0] < 0 || dip_pt[1] < 0 || dip_pt[0] > f32(content[2]) || dip_pt[1] > f32(content[3]) {
		return nil
	}

	out: ObjC.id = nil
	sync.mutex_lock(&g_a11y_mu)
	b := g_a11y_bridges[rawptr(self)]
	if b != nil && b.count > 0 {
		idx := odui_platform.nsaccess_hit_test(b.rects[:b.count], dip_pt)
		if idx >= 0 && idx < b.count && b.nodes[idx].element != nil {
			out = retain_obj(b.nodes[idx].element)
		}
	}
	sync.mutex_unlock(&g_a11y_mu)
	if out != nil {
		return autorelease_obj(out)
	}
	return self
}

// ---------------------------------------------------------------- ODUIA11yElement selectors

@(private = "file")
a11y_el_is_element :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, _, _, ok := lookup_element_locked(self)
	sync.mutex_unlock(&g_a11y_mu)
	return ObjC.BOOL(ok)
}

@(private = "file")
a11y_el_role :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	role := ok ? n.role : odui_core.A11y_Role.None
	sync.mutex_unlock(&g_a11y_mu)
	if !ok {
		return nil
	}
	ax_role, _ := odui_platform.nsaccess_role_for(role)
	return ObjC.id(ns_str(ax_role))
}

@(private = "file")
a11y_el_subrole :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	role := ok ? n.role : odui_core.A11y_Role.None
	sync.mutex_unlock(&g_a11y_mu)
	if !ok {
		return nil
	}
	_, sub := odui_platform.nsaccess_role_for(role)
	return ObjC.id(ns_str(sub))
}

@(private = "file")
a11y_el_title :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	buf: [A11Y_STR_CAP]u8
	blen := 0
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && role_uses_title(n.role) && n.name_len > 0 {
		blen = n.name_len
		copy(buf[:blen], n.name[:blen])
	}
	sync.mutex_unlock(&g_a11y_mu)
	if blen == 0 {
		return nil
	}
	return ObjC.id(ns_str(string(buf[:blen])))
}

@(private = "file")
a11y_el_label :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	buf: [A11Y_STR_CAP]u8
	blen := 0
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && !role_uses_title(n.role) && n.role != .Label && n.name_len > 0 {
		blen = n.name_len
		copy(buf[:blen], n.name[:blen])
	}
	sync.mutex_unlock(&g_a11y_mu)
	if blen == 0 {
		return nil
	}
	return ObjC.id(ns_str(string(buf[:blen])))
}

@(private = "file")
a11y_el_value :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	role: odui_core.A11y_Role
	range: odui_core.A11y_Range
	buf: [A11Y_STR_CAP]u8
	blen := 0
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok {
		role = n.role
		range = n.range
		if role == .Label && n.value_len == 0 {
			blen = n.name_len
			copy(buf[:blen], n.name[:blen])
		} else if n.value_len > 0 {
			blen = n.value_len
			copy(buf[:blen], n.value[:blen])
		}
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok {
		return nil
	}
	// A slider with a numeric range reports the thumb as a number (VoiceOver
	// then announces "50", not the display string "50%").
	if role == .Slider && range.set {
		return ObjC.id(NS.Number.numberWithF64(f64(range.value)))
	}
	s := string(buf[:blen])
	if role_uses_bool_value(role) {
		v := odui_platform.nsaccess_bool_value(s)
		return ObjC.id(NS.Number.numberWithI32(v ? 1 : 0))
	}
	if role == .Button || role == .Menu_Item {
		return nil
	}
	if blen == 0 {
		return nil
	}
	return ObjC.id(ns_str(s))
}

@(private = "file")
a11y_el_is_enabled :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	enabled := ok && !n.disabled
	sync.mutex_unlock(&g_a11y_mu)
	return ObjC.BOOL(enabled)
}

@(private = "file")
a11y_el_is_focused :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	focused := ok && n.focused
	sync.mutex_unlock(&g_a11y_mu)
	return ObjC.BOOL(focused)
}

@(private = "file")
a11y_el_set_focused :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, focused: ObjC.BOOL) {
	context = runtime.default_context()
	if !bool(focused) {
		// Unfocus is a no-op (odui:core treats a11y_focus_req == 0 as "none").
		return
	}
	wake_ev: rawptr
	view_obj: ObjC.id
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if !ok || n.disabled || !odui_platform.nsaccess_role_focusable(n.role) || b.window == nil {
		sync.mutex_unlock(&g_a11y_mu)
		return
	}
	b.window.a11y_focus_req = n.id
	wake_ev = b.wake_ev
	view_obj = retain_obj(ObjC.id(b.view))
	sync.mutex_unlock(&g_a11y_mu)
	defer if view_obj != nil { (^NS.Object)(view_obj)->release() }
	wake_for_a11y_request(wake_ev, (^NSApp.View)(view_obj))
}

@(private = "file")
a11y_el_parent :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	out: ObjC.id = nil
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if ok {
		if n.parent >= 0 && n.parent < b.count && b.nodes[n.parent].element != nil {
			out = retain_obj(b.nodes[n.parent].element)
		} else {
			out = retain_obj(ObjC.id(b.view))
		}
	}
	sync.mutex_unlock(&g_a11y_mu)
	return autorelease_obj(out)
}

@(private = "file")
a11y_el_children :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	objs: [odui_core.A11Y_ENTRY_CAP]NS.id
	sync.mutex_lock(&g_a11y_mu)
	b, _, idx, ok := lookup_element_locked(self)
	k := ok ? collect_children_retained_locked(b, idx, objs[:]) : 0
	sync.mutex_unlock(&g_a11y_mu)
	return ObjC.id(make_array_releasing(objs[:k]))
}

@(private = "file")
a11y_el_frame :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.Rect {
	context = runtime.default_context()
	rect_dip: [4]f32
	view_obj: ObjC.id
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if ok {
		rect_dip = n.rect
		view_obj = retain_obj(ObjC.id(b.view))
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok {
		return {}
	}
	defer if view_obj != nil { (^NS.Object)(view_obj)->release() }

	content := view_content_screen_rect((^NSApp.View)(view_obj))
	r := odui_platform.nsaccess_rect_dip_to_screen(rect_dip, content)
	return NS.Rect{
		origin = {NS.Float(r[0]), NS.Float(r[1])},
		size   = {NS.Float(r[2]), NS.Float(r[3])},
	}
}

@(private = "file")
a11y_el_identifier :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	id := ok ? n.id : 0
	sync.mutex_unlock(&g_a11y_mu)
	if !ok {
		return nil
	}
	buf: [32]u8
	s := fmt.bprintf(buf[:], "odui-%x", u64(id))
	return ObjC.id(ns_str(s))
}

@(private = "file")
a11y_el_perform_press :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	wake_ev: rawptr
	view_obj: ObjC.id
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if !ok || n.disabled || !odui_platform.nsaccess_role_pressable(n.role) || b.window == nil {
		sync.mutex_unlock(&g_a11y_mu)
		return false
	}
	b.window.a11y_invoke_req = n.id
	wake_ev = b.wake_ev
	view_obj = retain_obj(ObjC.id(b.view))
	sync.mutex_unlock(&g_a11y_mu)
	defer if view_obj != nil { (^NS.Object)(view_obj)->release() }
	wake_for_a11y_request(wake_ev, (^NSApp.View)(view_obj))
	return true
}

@(private = "file")
a11y_el_min_value :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	range: odui_core.A11y_Range
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && odui_platform.nsaccess_role_has_range(n.role) {
		range = n.range
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok || !range.set {
		return nil
	}
	return ObjC.id(NS.Number.numberWithF64(f64(range.min)))
}

@(private = "file")
a11y_el_max_value :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	range: odui_core.A11y_Range
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && odui_platform.nsaccess_role_has_range(n.role) {
		range = n.range
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok || !range.set {
		return nil
	}
	return ObjC.id(NS.Number.numberWithF64(f64(range.max)))
}

@(private = "file")
a11y_el_row_count :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.Integer {
	context = runtime.default_context()
	grid: odui_core.A11y_Grid
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && n.role == .Grid {
		grid = n.grid
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok || !grid.set {
		return 0
	}
	return NS.Integer(grid.rows)
}

@(private = "file")
a11y_el_column_count :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.Integer {
	context = runtime.default_context()
	grid: odui_core.A11y_Grid
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && n.role == .Grid {
		grid = n.grid
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok || !grid.set {
		return 0
	}
	return NS.Integer(grid.cols)
}

@(private = "file")
a11y_el_help :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.id {
	context = runtime.default_context()
	buf: [A11Y_STR_CAP]u8
	blen := 0
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if ok && n.desc_len > 0 {
		blen = n.desc_len
		copy(buf[:blen], n.desc[:blen])
	}
	sync.mutex_unlock(&g_a11y_mu)
	if !ok || blen == 0 {
		return nil
	}
	return ObjC.id(ns_str(string(buf[:blen])))
}

@(private = "file")
a11y_el_step_range :: proc(self: ObjC.id, dir: f32) -> ObjC.BOOL {
	context = runtime.default_context()
	wake_ev: rawptr
	view_obj: ObjC.id
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if !ok || n.role != .Slider || !n.range.set || n.range.readonly || n.disabled || b.window == nil {
		sync.mutex_unlock(&g_a11y_mu)
		return false
	}
	step := n.range.step > 0 ? n.range.step : (n.range.max - n.range.min) * 0.05
	new_val := clamp(n.range.value + step * dir, n.range.min, n.range.max)
	b.window.a11y_range_req = n.id
	b.window.a11y_range_val = new_val
	wake_ev = b.wake_ev
	view_obj = retain_obj(ObjC.id(b.view))
	sync.mutex_unlock(&g_a11y_mu)
	defer if view_obj != nil { (^NS.Object)(view_obj)->release() }
	wake_for_a11y_request(wake_ev, (^NSApp.View)(view_obj))
	return true
}

@(private = "file")
a11y_el_perform_increment :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	return a11y_el_step_range(self, 1)
}

@(private = "file")
a11y_el_perform_decrement :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	return a11y_el_step_range(self, -1)
}

// a11y_el_set_value is what VoiceOver calls to type a value into a text field
// or scrub a ranged slider. Text fields go through a11y_request_value; sliders
// queue a11y_range_req/a11y_range_val from an NSNumber payload.
@(private = "file")
a11y_el_set_value :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, value: ObjC.id) {
	context = runtime.default_context()
	win: ^odui_core.Window
	target: odui_core.Box_ID
	wake_ev: rawptr
	view_obj: ObjC.id
	is_text := false
	is_slider := false
	sync.mutex_lock(&g_a11y_mu)
	b, n, _, ok := lookup_element_locked(self)
	if ok && !n.disabled && b.window != nil {
		if odui_platform.nsaccess_role_writable(n.role) {
			is_text = true
		} else if n.role == .Slider && n.range.set && !n.range.readonly {
			is_slider = true
		}
	}
	if !is_text && !is_slider {
		sync.mutex_unlock(&g_a11y_mu)
		return
	}
	win = b.window
	target = n.id
	wake_ev = b.wake_ev
	view_obj = retain_obj(ObjC.id(b.view))
	sync.mutex_unlock(&g_a11y_mu)
	defer if view_obj != nil { (^NS.Object)(view_obj)->release() }

	if is_slider {
		num_cls := ObjC.objc_getClass("NSNumber")
		if value == nil || num_cls == nil || !(^NS.ObjectProtocol)(value)->isKindOfClass(num_cls) {
			return
		}
		v := (^NS.Number)(value)->doubleValue()
		sync.mutex_lock(&g_a11y_mu)
		b2, n2, _, ok2 := lookup_element_locked(self)
		if ok2 && n2.role == .Slider && n2.range.set && !n2.range.readonly && !n2.disabled && b2.window != nil {
			b2.window.a11y_range_req = n2.id
			b2.window.a11y_range_val = f32(v)
		} else {
			ok2 = false
		}
		sync.mutex_unlock(&g_a11y_mu)
		if ok2 {
			wake_for_a11y_request(wake_ev, (^NSApp.View)(view_obj))
		}
		return
	}

	text := ""
	if value != nil {
		// An NSNumber or any other non-string payload is not a text write.
		str_cls := ObjC.objc_getClass("NSString")
		if str_cls == nil || !(^NS.ObjectProtocol)(value)->isKindOfClass(str_cls) {
			return
		}
		// UTF8String refers to the NSString's own storage; a11y_request_value
		// copies (and rune-truncates) before this method returns.
		text = (^NS.String)(value)->odinString()
	}
	cx: odui_core.Context
	cx.win = win
	odui_core.a11y_request_value(&cx, target, text)
	wake_for_a11y_request(wake_ev, (^NSApp.View)(view_obj))
}

@(private = "file")
a11y_el_selector_allowed :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, sel: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	sync.mutex_lock(&g_a11y_mu)
	_, n, _, ok := lookup_element_locked(self)
	if !ok {
		sync.mutex_unlock(&g_a11y_mu)
		return false
	}
	role := n.role
	disabled := n.disabled
	range_set := n.range.set
	range_readonly := n.range.readonly
	grid_set := n.grid.set
	has_desc := n.desc_len > 0
	sync.mutex_unlock(&g_a11y_mu)

	switch sel {
	case g_sel_is_element, g_sel_role, g_sel_parent, g_sel_children,
	     g_sel_frame, g_sel_identifier, g_sel_is_enabled, g_sel_is_focused:
		return true
	case g_sel_subrole:
		_, sub := odui_platform.nsaccess_role_for(role)
		return ObjC.BOOL(len(sub) > 0)
	case g_sel_title:
		return ObjC.BOOL(role_uses_title(role))
	case g_sel_label:
		return ObjC.BOOL(!role_uses_title(role) && role != .Label)
	case g_sel_value:
		return ObjC.BOOL(role != .Button && role != .Menu_Item)
	case g_sel_help:
		return ObjC.BOOL(has_desc)
	case g_sel_perform_press:
		return ObjC.BOOL(!disabled && odui_platform.nsaccess_role_pressable(role))
	case g_sel_set_focused:
		return ObjC.BOOL(!disabled && odui_platform.nsaccess_role_focusable(role))
	case g_sel_set_value:
		return ObjC.BOOL(!disabled && (odui_platform.nsaccess_role_writable(role) ||
			(role == .Slider && range_set && !range_readonly)))
	case g_sel_perform_increment, g_sel_perform_decrement:
		return ObjC.BOOL(!disabled && role == .Slider && range_set && !range_readonly)
	case g_sel_min_value, g_sel_max_value:
		return ObjC.BOOL(odui_platform.nsaccess_role_has_range(role) && range_set)
	case g_sel_row_count, g_sel_column_count:
		return ObjC.BOOL(!disabled && role == .Grid && grid_set)
	}
	// Deny inherited NSAccessibilityElement setters (setAccessibilityValue:,
	// setAccessibilityTitle:, etc.) and unimplemented actions so read-only
	// controls are never advertised as writable.
	return false
}
