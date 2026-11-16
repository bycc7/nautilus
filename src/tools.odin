package nautilus

// Tool modes: instead of remembering a modifier chord, the toolbar arms a
// tool and the pointer honours it. The chords still work, so nothing that
// used to be possible stops working.

Tool :: enum u8 {
	None,
	Length,
	Angle,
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

// tool_toggle turns a toolbar click into the next tool state: clicking the
// armed tool disarms it, clicking another swaps to it.
tool_toggle :: proc(cur: Tool, clicked: Tool) -> Tool {
	if cur == clicked do return .None
	return clicked
}
