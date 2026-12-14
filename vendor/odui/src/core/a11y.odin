package odui_core

// §21: accessibility tree and live region.
//
// The core never talks to a platform accessibility API. It exposes the frame's
// semantic tree (a11y_collect) and a queued live-region ring (a11y_announce), so
// a host bridge can forward both to AT-SPI / UIA / NSAccessibility without the
// kernel depending on any of them.
//
// Role derivation is best effort until widgets annotate themselves: a box with
// no annotation still gets a role from its flags, so the tree is useful for
// today's un-annotated widget set. a11y_annotate always wins, and annotating a
// box with .None removes it from the tree (an opt-out for decorative boxes).
//
// Everything here is frame-scoped and allocation-free: the collected tree lives
// in the caller's buffer (typically cx.a11y), the annotation table is a fixed
// append-only array in Context, and names are frame-lifetime string slices.

// A11Y_*_CAP size the fixed storage inside Context (types.odin).
A11Y_ENTRY_CAP      :: 512
A11Y_ANNOTATION_CAP :: 1024
A11Y_LIVE_CAP       :: 8
// A11Y_VALUE_CAP sizes the write-back buffer on Window. The queue keeps one
// byte spare so a 255-byte payload always fits with room for a terminator the
// platform bridges may want; a11y_request_value never splits a rune to get
// there.
A11Y_VALUE_CAP      :: 256
A11Y_VALUE_MAX      :: A11Y_VALUE_CAP - 1

A11y_Role :: enum u8 {
	None,
	Button,
	Toggle_Button,
	Checkbox,
	Radio,
	Slider,
	Text_Field,
	List,
	List_Item,
	Tree_Item,
	Menu_Item,
	Tab,
	Dialog,
	Label,
	Image,
	Scroll,
	Grid,
	Other,
}

// A11y_Range is an optional numeric range for a node (a slider's min/max/step).
// `set` is false for every node without one, so platforms must not advertise
// min/max; `value` is the scalar the node reports (a slider's thumb, a rating's
// stars, a range slider's lower thumb).
A11y_Range :: struct {
	min, max, step: f32,
	value:          f32,
	set:            bool,
	readonly:       bool,
}

// A11y_Grid is an optional rows x cols shape for a grid container. `set` is
// false for every node that is not a grid.
A11y_Grid :: struct {
	rows, cols: int,
	set:        bool,
}

A11y_Entry :: struct {
	id:          Box_ID,
	role:        A11y_Role,
	name:        string, // frame-lifetime slice (the box's label or the annotation)
	value:       string, // optional, e.g. a slider's text or a field's content marker
	description: string, // optional help / tooltip text when distinct from name
	disabled:    bool,
	focused:     bool,
	checked:     bool,
	checked_set: bool,
	rect:        [4]f32, // DIP, absolute (physical / dpi_scale)
	range:       A11y_Range, // optional numeric range (§21 P0)
	grid:        A11y_Grid, // optional rows x cols (§21 P0)
}

// A11y_Tree is the Context-side scratch the host normally collects into:
// a11y_collect(cx, cx.a11y.entries[:]) fills it and sets count.
A11y_Tree :: struct {
	entries: [A11Y_ENTRY_CAP]A11y_Entry,
	count:   int,
}

// A11y_Live is the queued live-region ring (oldest first, newest last).
A11y_Live :: struct {
	texts: [A11Y_LIVE_CAP]string,
	count: int,
}

// A11y_Annotation is one a11y_annotate call this build. The table is
// append-only; a rebuild pass re-annotates, and lookups take the latest match.
A11y_Annotation :: struct {
	id:          Box_ID,
	role:        A11y_Role,
	name:        string,
	value:       string,
	description: string,
	range:       A11y_Range,
	grid:        A11y_Grid,
}

// a11y_annotate_id refines the node of an explicit Box_ID. `name` and `value`
// are borrowed, so they must outlive the frame (literals, caller state, or
// frame-arena strings).
a11y_annotate_id :: proc(cx: ^Context, id: Box_ID, role: A11y_Role, name, value: string) {
	if cx == nil || id == 0 {
		return
	}
	if cx.a11y_anno_count >= A11Y_ANNOTATION_CAP {
		return
	}
	cx.a11y_annos[cx.a11y_anno_count] = A11y_Annotation {
		id    = id,
		role  = role,
		name  = name,
		value = value,
	}
	cx.a11y_anno_count += 1
}

// a11y_annotate refines the node of the box just pushed (cx.last_box_id).
// Call it right after push_box/leaf. `name` and `value` are borrowed, so they
// must outlive the frame (literals, caller state, or frame-arena strings).
a11y_annotate :: proc(cx: ^Context, role: A11y_Role, name, value: string) {
	if cx == nil {
		return
	}
	a11y_annotate_id(cx, cx.last_box_id, role, name, value)
}

// a11y_name_box names a control without replacing an explicit role annotation.
a11y_name_box :: proc(cx: ^Context, b: ^Box, name: string) {
	if cx == nil || b == nil || name == "" {
		return
	}
	if a, ok := a11y_annotation_latest(cx, b.id); ok {
		a.name = name
		return
	}
	role := a11y_derive_role(b)
	if role != .None {
		a11y_annotate_id(cx, b.id, role, name, "")
	}
}

a11y_has_name :: proc(cx: ^Context, id: Box_ID) -> bool {
	if cx == nil || id == 0 {
		return false
	}
	a, ok := a11y_annotation_for(cx, id)
	return ok && a.name != ""
}

// a11y_annotate_range_id attaches a numeric range to the latest annotation of
// `id`. It patches the existing annotation instead of appending a new one, so
// the 72 existing a11y_annotate call sites stay untouched. An id with no
// annotation is a silent no-op: there is no node to describe.
a11y_annotate_range_id :: proc(
	cx: ^Context,
	id: Box_ID,
	min_v, max_v, step, value: f32,
	readonly := false,
) {
	if cx == nil || id == 0 {
		return
	}
	if a, ok := a11y_annotation_latest(cx, id); ok {
		a.range = A11y_Range {
			min      = min_v,
			max      = max_v,
			step     = step,
			value    = value,
			set      = true,
			readonly = readonly,
		}
	}
}

// a11y_annotate_range attaches a numeric range to the box just pushed (the box
// the preceding a11y_annotate described).
a11y_annotate_range :: proc(cx: ^Context, min_v, max_v, step, value: f32, readonly := false) {
	if cx == nil {
		return
	}
	a11y_annotate_range_id(cx, cx.last_box_id, min_v, max_v, step, value, readonly)
}

// a11y_annotate_description_id attaches help/description text to the latest
// annotation of `id`.
a11y_annotate_description_id :: proc(cx: ^Context, id: Box_ID, desc: string) {
	if cx == nil || id == 0 || desc == "" {
		return
	}
	if a, ok := a11y_annotation_latest(cx, id); ok {
		a.description = desc
	}
}

// a11y_annotate_description attaches help/description text to the box just
// pushed.
a11y_annotate_description :: proc(cx: ^Context, desc: string) {
	if cx == nil {
		return
	}
	a11y_annotate_description_id(cx, cx.last_box_id, desc)
}

// a11y_annotate_grid_id attaches rows x cols to the latest annotation of `id`.
a11y_annotate_grid_id :: proc(cx: ^Context, id: Box_ID, rows, cols: int) {
	if cx == nil || id == 0 {
		return
	}
	if a, ok := a11y_annotation_latest(cx, id); ok {
		a.grid = A11y_Grid{rows = rows, cols = cols, set = true}
	}
}

// a11y_annotate_grid attaches rows x cols to the box just pushed.
a11y_annotate_grid :: proc(cx: ^Context, rows, cols: int) {
	if cx == nil {
		return
	}
	a11y_annotate_grid_id(cx, cx.last_box_id, rows, cols)
}

// a11y_announce queues a live-region message for the platform bridge. The ring
// keeps the newest A11Y_LIVE_CAP messages; the oldest is dropped when full.
a11y_announce :: proc(cx: ^Context, text: string) {
	if cx == nil || len(text) == 0 {
		return
	}
	live := &cx.a11y_live
	if live.count < A11Y_LIVE_CAP {
		live.texts[live.count] = text
		live.count += 1
		return
	}
	// Full: drop the oldest (index 0) and append at the tail. A manual loop
	// avoids relying on overlapping copy semantics.
	for i in 0 ..< A11Y_LIVE_CAP - 1 {
		live.texts[i] = live.texts[i + 1]
	}
	live.texts[A11Y_LIVE_CAP - 1] = text
}

// a11y_role_name is the stable machine name of a role: what a bridge maps to
// its own control type, and what tests and inspectors print.
a11y_role_name :: proc(role: A11y_Role) -> string {
	switch role {
	case .Button:        return "button"
	case .Toggle_Button: return "toggle-button"
	case .Checkbox:   return "checkbox"
	case .Radio:      return "radio"
	case .Slider:     return "slider"
	case .Text_Field: return "text-field"
	case .List:       return "list"
	case .List_Item:  return "list-item"
	case .Tree_Item:  return "tree-item"
	case .Menu_Item:  return "menu-item"
	case .Tab:        return "tab"
	case .Dialog:     return "dialog"
	case .Label:      return "label"
	case .Image:      return "image"
	case .Scroll:     return "scroll-area"
	case .Grid:       return "grid"
	case .Other:      return "control"
	case .None:       return ""
	}
	return ""

}

// a11y_value_checked parses the state tokens widgets use for checked roles.
@(private)
a11y_value_checked :: proc(value: string) -> bool {
	return value == "on" || value == "checked" || value == "selected" ||
		value == "1" || value == "true"
}

// a11y_request_invoke queues one synthetic primary click on `id` for the next
// frame. The core injects it at input init, after route_input zeroed the
// prerouted click list, so was_clicked sees exactly one click and widgets
// mutate exactly once (no heap, no second frame).
a11y_request_invoke :: proc(cx: ^Context, id: Box_ID) {
	if cx == nil || cx.win == nil || id == 0 {
		return
	}
	cx.win.a11y_invoke_req = id
}

// a11y_request_focus queues keyboard focus for `id` at the next frame's input
// init (what a screen reader's SetFocus does). The focus ring is shown because
// AT focus is keyboard-like, not a mouse press.
a11y_request_focus :: proc(cx: ^Context, id: Box_ID) {
	if cx == nil || cx.win == nil || id == 0 {
		return
	}
	cx.win.a11y_focus_req = id
}

// a11y_request_value queues `text` as the next value of the text field `id`
// (what a screen reader's SetValue does). The text is copied into the window's
// fixed buffer, truncated to A11Y_VALUE_MAX bytes on a UTF-8 rune boundary —
// controls receive an ordinary string and copy it into their own buffer, the
// same path typing and paste take. No allocation, ever.
a11y_request_value :: proc(cx: ^Context, id: Box_ID, text: string) {
	if cx == nil || cx.win == nil || id == 0 {
		return
	}
	win := cx.win
	n := len(text)
	if n > A11Y_VALUE_MAX {
		n = A11Y_VALUE_MAX
		// Back off continuation bytes so a multi-byte rune is never split.
		for n > 0 && (text[n] & 0xC0) == 0x80 {
			n -= 1
		}
	}
	copy(win.a11y_value_buf[:], text[:n])
	win.a11y_value_len = n
	win.a11y_value_req = id
}

// a11y_take_value claims the queued write for `id`. The first matching caller
// gets the text (a slice into the window buffer, valid until the next
// a11y_request_value) and clears the queue; everyone after gets false. Nothing
// is consumed for a different id.
a11y_take_value :: proc(cx: ^Context, id: Box_ID) -> (text: string, ok: bool) {
	if cx == nil || cx.win == nil || id == 0 {
		return "", false
	}
	win := cx.win
	if win.a11y_value_req == 0 || win.a11y_value_req != id {
		return "", false
	}
	text = string(win.a11y_value_buf[:win.a11y_value_len])
	win.a11y_value_req = 0
	win.a11y_value_len = 0
	return text, true
}

// a11y_request_range_value queues `value` as the next numeric value of the
// slider/rating `id` (what a screen reader's SetValue/Increment/Decrement does).
a11y_request_range_value :: proc(cx: ^Context, id: Box_ID, value: f32) {
	if cx == nil || cx.win == nil || id == 0 {
		return
	}
	cx.win.a11y_range_req = id
	cx.win.a11y_range_val = value
}

// a11y_take_range_value claims the queued numeric write for `id`. The first
// matching caller gets the value and clears the queue; everyone after gets
// false.
a11y_take_range_value :: proc(cx: ^Context, id: Box_ID) -> (value: f32, ok: bool) {
	if cx == nil || cx.win == nil || id == 0 {
		return 0, false
	}
	win := cx.win
	if win.a11y_range_req == 0 || win.a11y_range_req != id {
		return 0, false
	}
	value = win.a11y_range_val
	win.a11y_range_req = 0
	win.a11y_range_val = 0
	return value, true
}

// a11y_apply_requests consumes the previous frame's queued AT requests. Called
// from render_window_frame right after route_input, which resets click_count
// to zero; the synthetic click is therefore the frame's only one.
a11y_apply_requests :: proc(cx: ^Context) {
	win := cx.win
	if win == nil {
		return
	}
	if win.a11y_focus_req != 0 {
		win.focus_id = win.a11y_focus_req
		win.focus_via_keyboard = true
		win.a11y_focus_req = 0
	}
	if win.a11y_invoke_req != 0 {
		if cx.input.click_count < len(cx.input.clicks) {
			cx.input.clicks[cx.input.click_count] = Click_Result {
				id          = win.a11y_invoke_req,
				button      = .Left,
				click_count = 1,
			}
			cx.input.click_count += 1
		}
		win.a11y_invoke_req = 0
	}
}

// a11y_collect fills `out` with the frame's tree in build order (which is also
// focus order) and returns the number of entries written. It walks the box tree
// the same way the frame publishes prev_rect: normal flow preorder first, then
// each floating root's subtree. Boxes with no role (and no annotation) are
// skipped; the walk stops at len(out).
a11y_collect :: proc(cx: ^Context, out: []A11y_Entry) -> int {
	if cx == nil || len(out) == 0 {
		return 0
	}
	n := 0
	a11y_walk(cx, cx.root_box, out, &n)
	for i := 0; i < cx.floating_count && n < len(out); i += 1 {
		a11y_walk(cx, cx.floating_roots[i], out, &n)
	}
	// Convenience for the common call a11y_collect(cx, cx.a11y.entries[:]).
	if len(out) == A11Y_ENTRY_CAP && &out[0] == &cx.a11y.entries[0] {
		cx.a11y.count = n
	}
	return n
}

// a11y_walk appends every role-bearing box of ONE subtree in preorder. The walk
// is bounded by `root`: a floating root (a slider knob, a popup) has a parent in
// the flow tree, and an unbounded next_in_tree would climb out of the subtree and
// report the following siblings a second time.
@(private)
a11y_walk :: proc(cx: ^Context, root: ^Box, out: []A11y_Entry, n: ^int) {
	if root == nil {
		return
	}
	b := root
	for b != nil {
		if n^ >= len(out) {
			return
		}
		if entry, ok := a11y_entry_for(cx, b); ok {
			out[n^] = entry
			n^ += 1
		}
		// Preorder: descend, else take the next sibling inside the subtree, else
		// climb until a sibling exists (stopping at the root).
		if b.first != nil {
			b = b.first
			continue
		}
		for b != nil && b != root && b.next == nil {
			b = b.parent
		}
		if b == nil || b == root {
			return
		}
		b = b.next
	}
}

// a11y_entry_for resolves one box's node: annotation first, derived role
// second, skip when neither yields a role.
@(private)
a11y_entry_for :: proc(cx: ^Context, b: ^Box) -> (entry: A11y_Entry, ok: bool) {
	role := a11y_derive_role(b)
	name := b.text
	value: string
	description: string
	range: A11y_Range
	grid: A11y_Grid

	if a, annotated := a11y_annotation_for(cx, b.id); annotated {
		role = a.role
		value = a.value
		description = a.description
		range = a.range
		grid = a.grid
		if len(a.name) > 0 {
			name = a.name
		}
	}
	if role == .None {
		return {}, false
	}

	scale := cx.dpi_scale
	if !(scale > 0) {
		scale = 1
	}
	checked_set := role == .Checkbox || role == .Radio || role == .Toggle_Button
	checked := checked_set && a11y_value_checked(value)
	return A11y_Entry {
		id          = b.id,
		role        = role,
		name        = name,
		value       = value,
		description = description,
		disabled    = .Disabled in b.flags,
		focused     = cx.win != nil && cx.win.focus_id == b.id,
		checked     = checked,
		checked_set = checked_set,
		rect        = [4]f32{b.rect[0] / scale, b.rect[1] / scale, b.rect[2] / scale, b.rect[3] / scale},
		range       = range,
		grid        = grid,
	}, true
}

// a11y_annotation_latest returns a pointer to the latest annotation for `id`.
// Callers patch it in place; a rebuild pass appends a second copy for the same
// boxes, so last wins.
@(private)
a11y_annotation_latest :: proc(cx: ^Context, id: Box_ID) -> (^A11y_Annotation, bool) {
	for i := cx.a11y_anno_count - 1; i >= 0; i -= 1 {
		if cx.a11y_annos[i].id == id {
			return &cx.a11y_annos[i], true
		}
	}
	return nil, false
}

// a11y_annotation_for returns the latest annotation for `id` (a rebuild pass
// appends a second copy for the same boxes; last wins).
@(private)
a11y_annotation_for :: proc(cx: ^Context, id: Box_ID) -> (A11y_Annotation, bool) {
	for i := cx.a11y_anno_count - 1; i >= 0; i -= 1 {
		if cx.a11y_annos[i].id == id {
			return cx.a11y_annos[i], true
		}
	}
	return {}, false
}

// a11y_derive_role is the best-effort heuristic for boxes nobody annotated.
// Order matters: a focusable clipped text box is a field before it is a label,
// a clickable text box is a button, and a clickable non-text box is "Other".
@(private)
a11y_derive_role :: proc(b: ^Box) -> A11y_Role {
	field_flags := Box_Flags{.Focusable, .Clip, .Draw_Text}
	switch {
	case (b.flags & field_flags) == field_flags:
		return .Text_Field
	case .Clickable in b.flags && .Draw_Text in b.flags:
		return .Button
	case .Scrollable in b.flags:
		return .List
	case .Clickable in b.flags:
		return .Other
	case .Draw_Text in b.flags && len(b.text) > 0:
		return .Label
	}
	return .None
}
