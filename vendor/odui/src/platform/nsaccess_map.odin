package odui_platform

import "core:strings"

import odui_core "odui:core"

// §21 NSAccessibility mapping: the OS-neutral half of the macOS accessibility
// bridge (mirrors uia_map.odin for Windows). Pure data and geometry with zero
// Darwin imports so portable unit tests exercise it on every platform.

NSAccess_Role_Info :: struct {
	role:      string,
	subrole:   string,
	pressable: bool,
	focusable: bool,
}

NSACCESS_ROLE_MAP: [odui_core.A11y_Role]NSAccess_Role_Info = {
	.None       = {"",              "",             false, false},
	.Button     = {"AXButton",      "",             true,  true},
	.Toggle_Button = {"AXCheckBox", "AXToggle",     true,  true},
	.Checkbox   = {"AXCheckBox",    "",             true,  true},
	.Radio      = {"AXRadioButton", "",             true,  true},
	.Slider     = {"AXSlider",      "",             false, true},
	.Text_Field = {"AXTextField",   "",             false, true},
	.List       = {"AXList",        "",             false, true},
	.List_Item  = {"AXRow",         "AXTableRow",   true,  true},
	.Tree_Item  = {"AXRow",         "AXOutlineRow", true,  true},
	.Menu_Item  = {"AXMenuItem",    "",             true,  true},
	.Tab        = {"AXRadioButton", "AXTabButton",  true,  true},
	.Dialog     = {"AXGroup",       "AXDialog",     false, false},
	.Label      = {"AXStaticText",  "",             false, false},
	.Image      = {"AXImage",       "",             false, false},
	.Scroll     = {"AXScrollArea",  "",             false, false},
	.Grid       = {"AXGrid",        "",             false, false},
	.Other      = {"AXGroup",       "",             false, false},
}

nsaccess_role_for :: proc(role: odui_core.A11y_Role) -> (ax_role, subrole: string) {
	i := int(role)
	if i < 0 || i >= len(NSACCESS_ROLE_MAP) {
		return "", ""
	}
	info := NSACCESS_ROLE_MAP[role]
	return info.role, info.subrole
}

nsaccess_role_pressable :: proc(role: odui_core.A11y_Role) -> bool {
	i := int(role)
	if i < 0 || i >= len(NSACCESS_ROLE_MAP) {
		return false
	}
	return NSACCESS_ROLE_MAP[role].pressable
}

nsaccess_role_focusable :: proc(role: odui_core.A11y_Role) -> bool {
	i := int(role)
	if i < 0 || i >= len(NSACCESS_ROLE_MAP) {
		return false
	}
	return NSACCESS_ROLE_MAP[role].focusable
}

// nsaccess_role_has_range reports whether AX should advertise a numeric
// min/max/value range for this role: sliders only.
nsaccess_role_has_range :: proc(role: odui_core.A11y_Role) -> bool {
	return role == .Slider
}

// nsaccess_role_writable reports whether setAccessibilityValue: may replace the
// node's content: text fields only.
nsaccess_role_writable :: proc(role: odui_core.A11y_Role) -> bool {
	return role == .Text_Field
}

// nsaccess_bool_value coerces core's string value tokens to a boolean state for
// AXCheckBox / AXRadioButton (including AXTabButton) NSNumber(0/1) values.
nsaccess_bool_value :: proc(value: string) -> bool {
	if len(value) == 0 {
		return false
	}
	return strings.equal_fold(value, "on") ||
		strings.equal_fold(value, "checked") ||
		strings.equal_fold(value, "selected") ||
		value == "1" ||
		strings.equal_fold(value, "true")
}

// nsaccess_rect_dip_to_screen converts a core top-down content DIP rect
// {left, top, right, bottom} to macOS global screen points {x, y, w, h}
// (bottom-left origin, Y growing up) given the window content rect in global
// screen points {cx, cy, cw, ch}.
nsaccess_rect_dip_to_screen :: proc(rect_dip: [4]f32, content_screen_rect: [4]f64) -> [4]f64 {
	l := f64(rect_dip[0])
	t := f64(rect_dip[1])
	r := f64(rect_dip[2])
	b := f64(rect_dip[3])
	w := max(f64(0), r - l)
	h := max(f64(0), b - t)
	x := content_screen_rect[0] + l
	y := content_screen_rect[1] + content_screen_rect[3] - b
	return {x, y, w, h}
}

// nsaccess_screen_to_dip is the inverse of nsaccess_rect_dip_to_screen:
// converts a macOS global screen point {sx, sy} to top-down content DIP {x, y}.
nsaccess_screen_to_dip :: proc(screen_pt: [2]f64, content_screen_rect: [4]f64) -> [2]f32 {
	x := f32(screen_pt[0] - content_screen_rect[0])
	y := f32((content_screen_rect[1] + content_screen_rect[3]) - screen_pt[1])
	return {x, y}
}

@(private)
nsaccess_rect_strictly_contains :: proc(outer, inner: [4]f32) -> bool {
	inside := inner[0] >= outer[0] && inner[1] >= outer[1] &&
		inner[2] <= outer[2] && inner[3] <= outer[3]
	strict := inner[0] > outer[0] || inner[1] > outer[1] ||
		inner[2] < outer[2] || inner[3] < outer[3]
	return inside && strict
}

// nsaccess_build_tree derives parent indices (-1 = root view child) from a flat
// build-order list of DIP rects using the same strict-containment rule as UIA.
nsaccess_build_tree :: proc(rects: [][4]f32, parents_out: []int) {
	n := min(len(rects), len(parents_out))
	if n == 0 {
		return
	}
	depths: [odui_core.A11Y_ENTRY_CAP]int
	cap_n := min(n, odui_core.A11Y_ENTRY_CAP)
	for i in 0 ..< cap_n {
		depth := 0
		for j in 0 ..< i {
			if nsaccess_rect_strictly_contains(rects[j], rects[i]) {
				depth += 1
			}
		}
		depths[i] = depth
	}
	for i in 0 ..< cap_n {
		parent := -1
		for j := i - 1; j >= 0; j -= 1 {
			if depths[j] == depths[i] - 1 {
				parent = j
				break
			}
		}
		parents_out[i] = parent
	}
	for i in cap_n ..< n {
		parents_out[i] = -1
	}
}

// nsaccess_hit_test returns the index of the latest (deepest/topmost) entry in
// build order containing `dip_pt`, or -1 if none contains it.
nsaccess_hit_test :: proc(rects: [][4]f32, dip_pt: [2]f32) -> int {
	best := -1
	for i in 0 ..< len(rects) {
		r := rects[i]
		if dip_pt[0] >= r[0] && dip_pt[1] >= r[1] && dip_pt[0] <= r[2] && dip_pt[1] <= r[3] {
			best = i
		}
	}
	return best
}
