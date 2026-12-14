package mac

import "base:intrinsics"
import "base:runtime"
import "core:sync"

import NS   "vendor:darwin/AppKit"
import ObjC "core:sys/darwin/ObjectiveC"

import odui_platform "odui:platform"

// §6/D5: NSTextInputClient on the content view. AppKit activates the input
// method for the first responder; the IME calls setMarkedText while composing
// and insertText with the final string. Both land in the same Frame_Input_State
// fields the Win32 IMM32 path fills, so core is platform-agnostic.
//
// No ARC: the class is registered once, the view is owned by its window's
// contentView (create_window releases the +1 after setContentView).

@(private)
g_ime_class: ObjC.Class

// IME callbacks are plain C functions; they recover their Window_State from
// this registry, populated when the view is created. The window registry alone
// is not enough: a view can be exercised (tests) before it has a window.
g_ime_states: map[rawptr]^odui_platform.Window_State
g_ime_states_mu: sync.Mutex

// Selector type encodings (arm64). NSRange is two unsigned longs; CGRect is
// two CGPoints of doubles. AppKit checks these before calling out.
@(private)
_RANGE_ENC :: "{_NSRange=QQ}"

@(private)
_ime_class :: proc() -> ObjC.Class {
	if g_ime_class != nil {
		return g_ime_class
	}
	super := ObjC.objc_lookUpClass("NSView")
	if super == nil {
		return nil
	}
	cls := ObjC.objc_allocateClassPair(super, "ODUIView", 0)
	if cls == nil {
		return nil
	}
	proto := ObjC.objc_getProtocol("NSTextInputClient")
	if proto != nil {
		_ = ObjC.class_addProtocol(cls, proto)
	}

	// Responder surface. acceptsFirstResponder/becomeFirstResponder gate IME
	// activation; keyDown feeds interpretKeyEvents, which routes composition
	// and commits back through the NSTextInputClient selectors below.
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("acceptsFirstResponder"),
		auto_cast ime_view_accepts_first_responder, "B@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("becomeFirstResponder"),
		auto_cast ime_view_become_first_responder, "B@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("keyDown:"),
		auto_cast ime_view_key_down, "v@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("doCommandBySelector:"),
		auto_cast ime_view_do_command, "v@::")

	// NSTextInputClient required surface.
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("insertText:replacementRange:"),
		auto_cast ime_view_insert_text, "v@:@{" + _RANGE_ENC + "}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("setMarkedText:selectedRange:replacementRange:"),
		auto_cast ime_view_set_marked_text, "v@:@{" + _RANGE_ENC + "}{" + _RANGE_ENC + "}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("unmarkText"),
		auto_cast ime_view_unmark_text, "v@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("hasMarkedText"),
		auto_cast ime_view_has_marked_text, "B@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("markedRange"),
		auto_cast ime_view_marked_range, _RANGE_ENC + "@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("selectedRange"),
		auto_cast ime_view_selected_range, _RANGE_ENC + "@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("firstRectForCharacterRange:actualRange:"),
		auto_cast ime_view_first_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:{" + _RANGE_ENC + "}^{" + _RANGE_ENC + "}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("attributedSubstringForProposedRange:actualRange:"),
		auto_cast ime_view_attributed_substring, "@@:{" + _RANGE_ENC + "}^{" + _RANGE_ENC + "}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("validAttributesForMarkedText"),
		auto_cast ime_view_valid_attributes, "@@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("characterIndexForPoint:"),
		auto_cast ime_view_character_index, "Q@:{CGPoint=dd}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("attributedString"),
		auto_cast ime_view_attributed_string, "@@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("fractionOfDistanceThroughGlyphForPoint:"),
		auto_cast ime_view_fraction, "d@:{CGPoint=dd}")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("baselineDeltaForCharacterAtIndex:"),
		auto_cast ime_view_baseline_delta, "d@:Q")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("drawsVerticallyForCharacterAtIndex:"),
		auto_cast ime_view_draws_vertically, "B@:Q")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("windowLevel"),
		auto_cast ime_view_window_level, "q@:")

	// Legacy responder variants some input managers still call.
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("insertText:"),
		auto_cast ime_view_insert_text_plain, "v@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("setMarkedText:selectedRange:"),
		auto_cast ime_view_set_marked_text_plain, "v@:@{" + _RANGE_ENC + "}")

	// §21 NSAccessibility container surface on ODUIView (see a11y.odin).
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("isAccessibilityElement"),
		auto_cast a11y_view_is_element, "B@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityRole"),
		auto_cast a11y_view_role, "@@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityChildren"),
		auto_cast a11y_view_children, "@@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityFocusedUIElement"),
		auto_cast a11y_view_focused, "@@:")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("accessibilityHitTest:"),
		auto_cast a11y_view_hit_test, "@@:{CGPoint=dd}")

	// §2.3 file drops: the content view is the window's NSDraggingDestination
	// (drop.odin). AppKit only delivers a drag to a view registered for the
	// pasteboard types (see ime_view_create).
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingEntered:"),
		auto_cast mac_drop_entered, "Q@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingUpdated:"),
		auto_cast mac_drop_updated, "Q@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingExited:"),
		auto_cast mac_drop_exited, "v@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("prepareForDragOperation:"),
		auto_cast mac_drop_prepare, "B@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("performDragOperation:"),
		auto_cast mac_drop_perform, "B@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("concludeDragOperation:"),
		auto_cast mac_drop_conclude, "v@:@")
	_ = ObjC.class_addMethod(cls, ObjC.sel_registerName("draggingEnded:"),
		auto_cast mac_drop_ended, "v@:@")

	ObjC.objc_registerClassPair(cls)
	g_ime_class = cls
	return cls
}

// ime_view_create makes the NSView subclass instance bound to `st`; the caller
// sets it as the window's contentView and releases its +1 (the window retains
// it). Binding at creation keeps the IME callbacks independent of window
// attach order.
ime_view_create :: proc(frame: NS.Rect, st: ^odui_platform.Window_State) -> ^NS.View {
	sync.mutex_lock(&g_ime_states_mu)
	if g_ime_states.allocator.procedure == nil {
		g_ime_states = make(map[rawptr]^odui_platform.Window_State, 8, runtime.default_allocator())
	}
	cls := _ime_class()
	sync.mutex_unlock(&g_ime_states_mu)
	if cls == nil {
		return nil
	}
	view := (^NS.View)(ObjC.class_createInstance(cls, 0))
	if view == nil {
		return nil
	}
	view = view->initWithFrame(frame)
	if view == nil {
		return nil
	}
	// §2.3: accept Finder/file-manager drags. The registration is on the view,
	// so it survives window re-parenting and covers the whole content area.
	drop_register_types(view)
	sync.mutex_lock(&g_ime_states_mu)
	g_ime_states[rawptr(view)] = st
	sync.mutex_unlock(&g_ime_states_mu)
	return view
}

// ime_view_destroy clears the binding before the view is released.
ime_view_destroy :: proc(view: ^NS.View) {
	if view == nil {
		return
	}
	sync.mutex_lock(&g_ime_states_mu)
	delete_key(&g_ime_states, rawptr(view))
	sync.mutex_unlock(&g_ime_states_mu)
}

@(private)
_ime_state :: proc(self: ObjC.id) -> ^odui_platform.Window_State {
	sync.mutex_lock(&g_ime_states_mu)
	st := g_ime_states[rawptr(self)]
	sync.mutex_unlock(&g_ime_states_mu)
	if st != nil {
		return st
	}
	view := (^NS.View)(self)
	window := view->window()
	if window == nil {
		return nil
	}
	return registry_lookup(rawptr(window))
}

@(private)
_ime_is_attributed :: proc(obj: ObjC.id) -> bool {
	// NSAttributedString is a class cluster: instances are NSConcreteAttributed
	// String, so identity against the public class never matches. Walk the
	// superclass chain instead.
	want := ObjC.objc_lookUpClass("NSAttributedString")
	for cls := ObjC.object_getClass(obj); cls != nil; cls = ObjC.class_getSuperclass(cls) {
		if cls == want {
			return true
		}
	}
	return false
}

// _ime_utf8 returns the object's UTF-8 bytes. AppKit hands NSString to
// insertText and NSAttributedString to setMarkedText; some input managers mix
// them, so both are accepted.
@(private)
_ime_utf8 :: proc(obj: ObjC.id) -> string {
	if obj == nil {
		return ""
	}
	if _ime_is_attributed(obj) {
		return (^NS.AttributedString)(obj)->string()->odinString()
	}
	return (^NS.String)(obj)->odinString()
}

@(private)
_ime_utf16_len :: proc(obj: ObjC.id) -> int {
	if obj == nil {
		return 0
	}
	if _ime_is_attributed(obj) {
		return int((^NS.AttributedString)(obj)->string()->length())
	}
	return int((^NS.String)(obj)->length())
}

// ---------------------------------------------------------------- responder

@(private)
ime_view_accepts_first_responder :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	return true
}

@(private)
ime_view_become_first_responder :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	return true
}

@(private)
ime_view_key_down :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, ev: ObjC.id) {
	context = runtime.default_context()
	arr := NS.Array.arrayWithObject(ev)
	NS.Responder_interpretKeyEvents((^NS.Responder)(self), arr)
}

@(private)
ime_view_do_command :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, sel: ObjC.SEL) {
	context = runtime.default_context()
	// App shortcuts (F12, Tab traversal, Backspace editing) are recorded as key
	// chords by the pump before sendEvent; swallowing the command here keeps
	// AppKit from beeping while never duplicating the edit.
}

// ---------------------------------------------------------------- text input

@(private)
ime_view_insert_text :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, text: ObjC.id, replacement: NS._NSRange,
) {
	context = runtime.default_context()
	st := _ime_state(self)
	if st == nil {
		return
	}
	ime_apply_commit(st, _ime_utf8(text))
}

@(private)
ime_view_set_marked_text :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, text: ObjC.id,
	selected: NS._NSRange, replacement: NS._NSRange,
) {
	context = runtime.default_context()
	st := _ime_state(self)
	if st == nil {
		return
	}
	ime_apply_marked(st, _ime_utf8(text), _ime_utf16_len(text))
}

@(private)
ime_view_insert_text_plain :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, text: ObjC.id) {
	context = runtime.default_context()
	st := _ime_state(self)
	if st == nil {
		return
	}
	ime_apply_commit(st, _ime_utf8(text))
}

@(private)
ime_view_set_marked_text_plain :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, text: ObjC.id, selected: NS._NSRange,
) {
	context = runtime.default_context()
	st := _ime_state(self)
	if st == nil {
		return
	}
	ime_apply_marked(st, _ime_utf8(text), _ime_utf16_len(text))
}

@(private)
ime_view_unmark_text :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) {
	context = runtime.default_context()
	st := _ime_state(self)
	if st != nil {
		ime_apply_unmark(st)
	}
}

@(private)
ime_view_has_marked_text :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ObjC.BOOL {
	context = runtime.default_context()
	st := _ime_state(self)
	return st != nil && st.ime_active && st.ime_marked_len > 0
}

@(private)
ime_view_marked_range :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS._NSRange {
	context = runtime.default_context()
	st := _ime_state(self)
	if st == nil || st.ime_marked_len == 0 {
		return {NS.UInteger(NS.NotFound), 0}
	}
	return {0, NS.UInteger(max(st.ime_marked_utf16, 0))}
}

@(private)
ime_view_selected_range :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS._NSRange {
	context = runtime.default_context()
	return {NS.UInteger(NS.NotFound), 0}
}

// _ime_caret_rect places the candidate window at the caret the core published
// this frame. The core's caret is top-left physical pixels; convert through
// ime_caret_point and hand AppKit screen coordinates.
@(private)
_ime_caret_rect :: proc(st: ^odui_platform.Window_State) -> NS.Rect {
	window := (^NS.Window)(st.ns_window)
	if window == nil {
		return {}
	}
	h := f64(18)
	p := ime_caret_point(st.ime_caret, st.physical_size[1], st.dpi_scale)
	rect := NS.Rect{origin = {p[0], p[1] - h}, size = {1, h}}
	return window->convertRectToScreen(rect)
}

@(private)
ime_view_first_rect :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, range: NS._NSRange, actual: ^NS._NSRange,
) -> NS.Rect {
	context = runtime.default_context()
	st := _ime_state(self)
	if actual != nil {
		actual^ = {0, 0}
	}
	if st == nil {
		return {}
	}
	if actual != nil {
		actual^ = {0, NS.UInteger(max(st.ime_marked_utf16, 0))}
	}
	return _ime_caret_rect(st)
}

@(private)
ime_view_attributed_substring :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, range: NS._NSRange, actual: ^NS._NSRange,
) -> ^NS.AttributedString {
	context = runtime.default_context()
	return nil
}

@(private)
ime_view_valid_attributes :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ^NS.Array {
	context = runtime.default_context()
	return NS.Array.array()
}

@(private)
ime_view_character_index :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, point: NS.Point,
) -> NS.UInteger {
	context = runtime.default_context()
	return NS.UInteger(NS.NotFound)
}

@(private)
ime_view_attributed_string :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> ^NS.AttributedString {
	context = runtime.default_context()
	return nil
}

@(private)
ime_view_fraction :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, point: NS.Point,
) -> f64 {
	context = runtime.default_context()
	return 0
}

@(private)
ime_view_baseline_delta :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, index: NS.UInteger,
) -> f64 {
	context = runtime.default_context()
	return 0
}

@(private)
ime_view_draws_vertically :: proc "c" (
	self: ObjC.id, cmd: ObjC.SEL, index: NS.UInteger,
) -> ObjC.BOOL {
	context = runtime.default_context()
	return false
}

@(private)
ime_view_window_level :: proc "c" (self: ObjC.id, cmd: ObjC.SEL) -> NS.Integer {
	context = runtime.default_context()
	return 0
}
