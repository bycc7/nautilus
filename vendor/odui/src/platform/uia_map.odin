package odui_platform

import odui_core "odui:core"

// §21 UIA mapping: the OS-neutral half of the Windows accessibility bridge.
//
// This file is pure data and arithmetic: role -> UIA control type, the UIA
// property/pattern ids the bridge answers, runtime-id composition, and
// DIP -> physical screen rect conversion. It performs no OS calls, so the
// portable tests exercise it on every platform (tests/uia_map_test.odin).
//
// The numeric ids are the frozen UIA constants (UIAutomationClient.h). They
// are pinned here rather than imported so the mapping can be tested headless.

// ---------------------------------------------------------------- control types

UIA_BUTTON_CONTROL_TYPE       :: i32(50000)
UIA_CHECKBOX_CONTROL_TYPE     :: i32(50002)
UIA_EDIT_CONTROL_TYPE         :: i32(50004)
UIA_IMAGE_CONTROL_TYPE        :: i32(50006) // 50005 is Hyperlink
UIA_LIST_ITEM_CONTROL_TYPE    :: i32(50007)
UIA_LIST_CONTROL_TYPE         :: i32(50008)
UIA_MENU_ITEM_CONTROL_TYPE    :: i32(50011)
UIA_RADIO_BUTTON_CONTROL_TYPE :: i32(50013)
UIA_SLIDER_CONTROL_TYPE       :: i32(50015)
UIA_TAB_ITEM_CONTROL_TYPE     :: i32(50019)
UIA_TEXT_CONTROL_TYPE         :: i32(50020)
UIA_PANE_CONTROL_TYPE         :: i32(50033) // 50023 is Tree
UIA_TREE_ITEM_CONTROL_TYPE    :: i32(50024)
UIA_CUSTOM_CONTROL_TYPE       :: i32(50025)
UIA_DATA_GRID_CONTROL_TYPE    :: i32(50028)
UIA_WINDOW_CONTROL_TYPE       :: i32(50032)

// UIA_Role_Map is indexed by A11y_Role; .None stays 0 (no control type), which
// mirrors the core's "no role, not in the tree" contract.
UIA_Role_Map :: [odui_core.A11y_Role]i32

UIA_ROLE_MAP: UIA_Role_Map = {
	.None       = 0,
	.Button     = UIA_BUTTON_CONTROL_TYPE,
	.Toggle_Button = UIA_BUTTON_CONTROL_TYPE,
	.Checkbox   = UIA_CHECKBOX_CONTROL_TYPE,
	.Radio      = UIA_RADIO_BUTTON_CONTROL_TYPE,
	.Slider     = UIA_SLIDER_CONTROL_TYPE,
	.Text_Field = UIA_EDIT_CONTROL_TYPE,
	.List       = UIA_LIST_CONTROL_TYPE,
	.List_Item  = UIA_LIST_ITEM_CONTROL_TYPE,
	.Tree_Item  = UIA_TREE_ITEM_CONTROL_TYPE,
	.Menu_Item  = UIA_MENU_ITEM_CONTROL_TYPE,
	.Tab        = UIA_TAB_ITEM_CONTROL_TYPE,
	.Dialog     = UIA_WINDOW_CONTROL_TYPE,
	.Label      = UIA_TEXT_CONTROL_TYPE,
	.Image      = UIA_IMAGE_CONTROL_TYPE,
	.Scroll     = UIA_CUSTOM_CONTROL_TYPE,
	.Grid       = UIA_DATA_GRID_CONTROL_TYPE,
	.Other      = UIA_CUSTOM_CONTROL_TYPE,
}

// uia_role_control_type returns the UIA_*ControlTypeId for a core role, or 0
// for .None and any out-of-range value.
uia_role_control_type :: proc(role: odui_core.A11y_Role) -> i32 {
	i := int(role)
	if i < 0 || i >= len(UIA_ROLE_MAP) {
		return 0
	}
	return UIA_ROLE_MAP[role]
}

// uia_role_focusable reports whether UIA should advertise the element as
// keyboard-focusable. Containers that own focus (List, Tab) are focusable;
// text, images and dialogs are not.
uia_role_focusable :: proc(role: odui_core.A11y_Role) -> bool {
	switch role {
	case .Button, .Toggle_Button, .Checkbox, .Radio, .Slider, .Text_Field,
	     .List, .List_Item, .Tree_Item, .Menu_Item, .Tab, .Grid:
		return true
	case .None, .Dialog, .Label, .Image, .Scroll, .Other:
		return false
	}
	return false
}

// ---------------------------------------------------------------- property ids

UIA_RUNTIME_ID_PROPERTY_ID            :: i32(30000)
UIA_BOUNDING_RECTANGLE_PROPERTY_ID    :: i32(30001)
UIA_PROCESS_ID_PROPERTY_ID            :: i32(30002)
UIA_CONTROL_TYPE_PROPERTY_ID          :: i32(30003)
UIA_NAME_PROPERTY_ID                  :: i32(30005)
UIA_HAS_KEYBOARD_FOCUS_PROPERTY_ID    :: i32(30008)
UIA_IS_KEYBOARD_FOCUSABLE_PROPERTY_ID :: i32(30009)
UIA_IS_ENABLED_PROPERTY_ID            :: i32(30010)
UIA_HELP_TEXT_PROPERTY_ID             :: i32(30013)
UIA_NATIVE_WINDOW_HANDLE_PROPERTY_ID  :: i32(30020)

// ---------------------------------------------------------------- pattern ids

UIA_INVOKE_PATTERN_ID      :: i32(10000)
UIA_VALUE_PATTERN_ID       :: i32(10002)
UIA_RANGE_VALUE_PATTERN_ID :: i32(10003)
UIA_TOGGLE_PATTERN_ID      :: i32(10015)
UIA_GRID_PATTERN_ID        :: i32(10006)

// ---------------------------------------------------------------- patterns

// UIA_Pattern is the single pattern a node's role can serve. At most one of
// Invoke / Value / Range_Value / Grid applies, which keeps GetPatternProvider
// and QueryInterface answering the same thing.
UIA_Pattern :: enum u8 {
	None,
	Invoke,
	Value,
	Range_Value,
	Grid,
	Toggle,
}

// uia_pattern_for decides the served pattern from the role and the optional
// range/grid payloads: a slider with a range is RangeValue (read-only), one
// without stays Value; a grid container with dimensions is Grid; a grid
// without them serves nothing.
uia_pattern_for :: proc(role: odui_core.A11y_Role, has_range, has_grid: bool) -> UIA_Pattern {
	switch role {
	case .Button, .Checkbox, .Radio, .List_Item, .Tree_Item, .Menu_Item, .Tab:
		return .Invoke
	case .Toggle_Button:
		return .Toggle
	case .Slider:
		return has_range ? .Range_Value : .Value
	case .Text_Field:
		return .Value
	case .Grid:
		return has_grid ? .Grid : .None
	case .None, .List, .Dialog, .Label, .Image, .Scroll, .Other:
		return .None
	}
	return .None
}

// uia_pattern_id is the UIA pattern id a pattern is served under (0 for None).
uia_pattern_id :: proc(pattern: UIA_Pattern) -> i32 {
	switch pattern {
	case .Invoke:      return UIA_INVOKE_PATTERN_ID
	case .Value:       return UIA_VALUE_PATTERN_ID
	case .Range_Value: return UIA_RANGE_VALUE_PATTERN_ID
	case .Grid:        return UIA_GRID_PATTERN_ID
	case .Toggle:      return UIA_TOGGLE_PATTERN_ID
	case .None:        return 0
	}
	return 0
}

// uia_value_editable reports whether IValueProvider::SetValue may write: only
// text fields. Every other Value pattern is read-only.
uia_value_editable :: proc(role: odui_core.A11y_Role) -> bool {
	return role == .Text_Field
}

// ---------------------------------------------------------------- runtime ids

// UIA requires every runtime id to start with UiaAppendRuntimeId (3); UIA then
// appends its host-side identity. The remaining components are the window's
// runtime base and the entry index within that window.
UIA_APPEND_RUNTIME_ID :: i32(3)

// uia_runtime_id returns the provider-owned tail {base, index}. It is the pair
// uia_runtime_id_full inserts after UiaAppendRuntimeId.
uia_runtime_id :: proc(base, index: i32) -> [2]i32 {
	return {base, index}
}

// uia_runtime_id_full composes the complete UIA runtime id
// [UiaAppendRuntimeId, base, index].
uia_runtime_id_full :: proc(base, index: i32) -> [3]i32 {
	tail := uia_runtime_id(base, index)
	return {UIA_APPEND_RUNTIME_ID, tail[0], tail[1]}
}

// ---------------------------------------------------------------- geometry

// uia_rect_dip_to_screen converts a core DIP rect {left, top, right, bottom}
// to UIA's physical screen rect, given the client origin in physical screen
// pixels and the window's DPI scale (physical px per DIP).
uia_rect_dip_to_screen :: proc(rect: [4]f32, origin: [2]f32, scale: f32) -> [4]f32 {
	s := scale > 0 ? scale : 1
	return {
		origin[0] + rect[0] * s,
		origin[1] + rect[1] * s,
		origin[0] + rect[2] * s,
		origin[1] + rect[3] * s,
	}
}
