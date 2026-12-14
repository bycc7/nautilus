package odui_platform

import odui_core "odui:core"

// §21 MSAA (IAccessible) mapping: the OS-neutral half of the Windows legacy
// accessibility bridge. Like uia_map.odin this file is pure data and
// arithmetic with zero Windows imports, so the portable tests exercise it on
// every platform.
//
// Child numbering contract (shared with src/platform/win32/msaa.odin):
//   - every element exposes its DIRECT children, numbered locally from 1;
//   - 0 is CHILDID_SELF and always means the element itself;
//   - the root object represents the window's client area, and its children are
//     the top-level entries of the frame's a11y tree.

// MSAA child id 0 addresses the object itself (CHILDID_SELF).
MSAA_CHILDID_SELF :: i32(0)

// ROLE_SYSTEM_* values from oleacc.h.
MSAA_ROLE_SYSTEM_CLIENT     :: i32(0x0A)
MSAA_ROLE_SYSTEM_TEXT       :: i32(0x2A)
MSAA_ROLE_SYSTEM_STATICTEXT :: i32(0x29)
MSAA_ROLE_SYSTEM_GRAPHIC    :: i32(0x28)
MSAA_ROLE_SYSTEM_PUSHBUTTON :: i32(0x2B)
MSAA_ROLE_SYSTEM_CHECKBUTTON :: i32(0x2C)
MSAA_ROLE_SYSTEM_RADIOBUTTON :: i32(0x2D)
MSAA_ROLE_SYSTEM_SLIDER     :: i32(0x33)
MSAA_ROLE_SYSTEM_LIST       :: i32(0x21)
MSAA_ROLE_SYSTEM_LISTITEM   :: i32(0x22)
MSAA_ROLE_SYSTEM_OUTLINEITEM :: i32(0x24)
MSAA_ROLE_SYSTEM_MENUITEM   :: i32(0x0C)
MSAA_ROLE_SYSTEM_PAGETAB    :: i32(0x25)
MSAA_ROLE_SYSTEM_DIALOG     :: i32(0x12)
MSAA_ROLE_SYSTEM_TABLE      :: i32(0x18)
MSAA_ROLE_SYSTEM_PANE       :: i32(0x10)

// STATE_SYSTEM_* bits from oleacc.h.
MSAA_STATE_UNAVAILABLE :: i32(0x00000001)
MSAA_STATE_SELECTED    :: i32(0x00000002)
MSAA_STATE_FOCUSED     :: i32(0x00000004)
MSAA_STATE_CHECKED     :: i32(0x00000010)
MSAA_STATE_READONLY    :: i32(0x00000040)
MSAA_STATE_FOCUSABLE   :: i32(0x00100000)

// msaa_role maps a core role to ROLE_SYSTEM_*. Containers and unknown boxes
// fall back to PANE; .None never reaches the bridge (it is not in the tree).
msaa_role :: proc(role: odui_core.A11y_Role) -> i32 {
	switch role {
	case .Button:     return MSAA_ROLE_SYSTEM_PUSHBUTTON
	case .Toggle_Button: return MSAA_ROLE_SYSTEM_CHECKBUTTON
	case .Checkbox:   return MSAA_ROLE_SYSTEM_CHECKBUTTON
	case .Radio:      return MSAA_ROLE_SYSTEM_RADIOBUTTON
	case .Slider:     return MSAA_ROLE_SYSTEM_SLIDER
	case .Text_Field: return MSAA_ROLE_SYSTEM_TEXT
	case .List:       return MSAA_ROLE_SYSTEM_LIST
	case .List_Item:  return MSAA_ROLE_SYSTEM_LISTITEM
	case .Tree_Item:  return MSAA_ROLE_SYSTEM_OUTLINEITEM
	case .Menu_Item:  return MSAA_ROLE_SYSTEM_MENUITEM
	case .Tab:        return MSAA_ROLE_SYSTEM_PAGETAB
	case .Dialog:     return MSAA_ROLE_SYSTEM_DIALOG
	case .Label:      return MSAA_ROLE_SYSTEM_STATICTEXT
	case .Image:      return MSAA_ROLE_SYSTEM_GRAPHIC
	case .Scroll:     return MSAA_ROLE_SYSTEM_PANE
	case .Grid:       return MSAA_ROLE_SYSTEM_TABLE
	case .None, .Other:
		return MSAA_ROLE_SYSTEM_PANE
	}
	return MSAA_ROLE_SYSTEM_PANE
}

// msaa_state composes the STATE_SYSTEM bit set for one entry. `focused` is the
// bridge's live focus answer (the entry's own flag is frame-time and may be a
// frame stale). READONLY is attached to sliders only: their value is presented
// read-only this round, while text fields are reported as ordinary text and
// leave the write path to UIA's IValueProvider.
msaa_state :: proc(entry: odui_core.A11y_Entry, focused: bool) -> i32 {
	state := MSAA_STATE_FOCUSABLE
	if entry.disabled {
		state |= MSAA_STATE_UNAVAILABLE
	}
	if focused {
		state |= MSAA_STATE_FOCUSED
	}
	if entry.role == .Slider {
		state |= MSAA_STATE_READONLY
	}
	if entry.role == .Toggle_Button && nsaccess_bool_value(entry.value) {
		state |= MSAA_STATE_CHECKED
	}
	if msaa_selectable(entry.role) && nsaccess_bool_value(entry.value) {
		state |= MSAA_STATE_SELECTED
	}
	// INVISIBLE is never set: the tree only carries laid-out, visible boxes.
	return state
}

// msaa_selectable reports whether SELECTED describes this role. Static text,
// buttons and containers have no selection bit worth setting.
msaa_selectable :: proc(role: odui_core.A11y_Role) -> bool {
	switch role {
	case .Checkbox, .Radio, .Tab, .List_Item, .Tree_Item, .Menu_Item:
		return true
	case .None, .Button, .Toggle_Button, .Slider, .Text_Field, .List, .Dialog, .Label, .Image, .Scroll, .Grid, .Other:
		return false
	}
	return false
}

// msaa_actionable reports whether accDoDefaultAction has anything to do: the
// same roles that serve UIA's Invoke pattern.
msaa_actionable :: proc(role: odui_core.A11y_Role) -> bool {
	switch role {
	case .Button, .Toggle_Button, .Checkbox, .Radio, .List_Item, .Tree_Item, .Menu_Item, .Tab:
		return true
	case .None, .Slider, .Text_Field, .List, .Dialog, .Label, .Image, .Scroll, .Grid, .Other:
		return false
	}
	return false
}
