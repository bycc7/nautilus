package nautilus

// Tool modes: instead of remembering a modifier chord, the toolbar arms a
// tool and the pointer honours it. The chords still work, so nothing that
// used to be possible stops working.

Tool :: enum u8 {
	None,
	Length,
	Angle,
	Erase, // click a drawing to remove it
}

// measure_press_wanted decides whether a left press starts a length drag:
// either the Length tool is armed, or the legacy Shift chord is held.
measure_press_wanted :: proc(tool: Tool, left, shift: bool) -> bool {
	if !left do return false
	return tool == .Length || shift
}

// angle_press_wanted decides whether a left press drops an angle point:
// either the Angle tool is armed, or Ctrl+Shift is held.
angle_press_wanted :: proc(tool: Tool, left, shift, ctrl: bool) -> bool {
	if !left do return false
	return tool == .Angle || (shift && ctrl)
}

// erase_press_wanted decides whether a left press deletes the drawing under
// the pointer: either the Erase tool is armed, or Delete is held with the
// pointer over a drawing (handled by the caller, which knows the hit).
erase_press_wanted :: proc(tool: Tool, left: bool) -> bool {
	return left && tool == .Erase
}

// label_drag_wanted decides whether a left press on a label starts moving
// that label. Labels are only draggable when no measurement tool owns the
// left button, so the two gestures never compete.
label_drag_wanted :: proc(tool: Tool, left, shift, ctrl: bool) -> bool {
	if !left do return false
	if tool != .None do return false
	return !shift && !ctrl
}

// tool_toggle turns a toolbar click into the next tool state: clicking the
// armed tool disarms it, clicking another swaps to it.
tool_toggle :: proc(cur: Tool, clicked: Tool) -> Tool {
	if cur == clicked do return .None
	return clicked
}

// Angle_Guide is what the painter draws for an in-progress angle: which
// rays exist, where they run, and the live degree reading. Pure so the
// preview sequence is unit-tested without a window.
Angle_Guide :: struct {
	show_first:  bool,
	first_from:  [2]f64,
	first_to:    [2]f64,
	show_second: bool,
	second_from: [2]f64,
	second_to:   [2]f64,
	show_deg:    bool,
	deg:         f64,
}

// angle_guide resolves the angle overlay for the current click count.
//
//  1 click  (A placed): the first ray runs A -> cursor.
//  2 clicks (vertex placed): the first ray is locked A -> B, the second
//           ray runs B -> cursor and the angle between them updates live.
//  3 clicks (complete): both rays are locked and the reading is final.
//
// A locked angle ignores the hover, so moving the pointer afterwards
// cannot move a finished measurement.
angle_guide :: proc(st: ^Angle_State) -> Angle_Guide {
	g: Angle_Guide
	if st.count >= 2 {
		g.show_first = true
		g.first_from = st.a
		g.first_to = st.b
	} else if st.count == 1 && st.hover_valid {
		g.show_first = true
		g.first_from = st.a
		g.first_to = st.hover
	}

	if st.count >= 3 {
		g.show_second = true
		g.second_from = st.b
		g.second_to = st.c
		g.show_deg = true
		g.deg = st.deg
	} else if st.count == 2 && st.hover_valid {
		g.show_second = true
		g.second_from = st.b
		g.second_to = st.hover
		g.show_deg = true
		g.deg = measure_angle_deg(st.a, st.b, st.hover)
	}
	return g
}
