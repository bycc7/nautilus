package odui_ui

// Data-density controls in odui:ui: unified results embedding `using resp: Response`.

import core "odui:core"

Table_Result :: struct {
	using resp:         Response,
	clicked_row:        int, // -1 = none
	double_clicked_row: int,
	sort_changed:       bool,
	selection_changed:  bool, // the multi-select set changed this frame
	columns_changed:    bool, // a resize or reorder gesture ended with a change
}

table :: proc(
	cx: ^Context,
	st: ^Table_State,
	columns: []Table_Column,
	cell: Table_Cell_Proc,
	data: rawptr,
	opts: Table_Options = {},
	loc := #caller_location,
) -> Table_Result {
	r := core.table(cx, st, columns, cell, data, opts, loc)
	out := Table_Result{
		resp               = core.last_response(cx),
		clicked_row        = r.clicked_row,
		double_clicked_row = r.double_clicked_row,
		sort_changed       = r.sort_changed,
		selection_changed  = r.selection_changed,
		columns_changed    = r.columns_changed,
	}
	if r.clicked_row >= 0 || r.sort_changed || r.selection_changed || r.columns_changed {
		out.resp.changed = true
		core.mark_state_dirty(cx)
	}
	return out
}

Tree_Node_Result :: struct {
	using resp: Response,
	toggled:    bool,
	expanded:   bool,
}

tree_node :: proc(
	cx: ^Context,
	st: ^Tree_State,
	key: uintptr,
	text: string,
	depth: int,
	has_children: bool,
	icon: Icon = .None,
	salt: uintptr = 0,
	loc := #caller_location,
) -> Tree_Node_Result {
	r := core.tree_node(cx, st, key, text, depth, has_children, icon, salt, loc)
	resp := core.last_response(cx)
	if r.clicked {
		resp.clicked = true
	}
	if r.toggled {
		resp.changed = true
		core.mark_state_dirty(cx)
	}
	return Tree_Node_Result{
		resp     = resp,
		toggled  = r.toggled,
		expanded = r.expanded,
	}
}

Tabs_Result :: struct {
	using resp: Response,
	clicked_tab: int, // -1 = none
	closed_tab:  int, // -1 = none
}

tabs :: proc(cx: ^Context, active: ^int, labels: []string, opts: Tabs_Options = {}, loc := #caller_location) -> Tabs_Result {
	r := core.tabs(cx, active, labels, opts, loc)
	resp := core.last_response(cx)
	if r.clicked >= 0 || r.closed >= 0 {
		resp.changed = true
		core.mark_state_dirty(cx)
	}
	return Tabs_Result{
		resp        = resp,
		clicked_tab = r.clicked,
		closed_tab  = r.closed,
	}
}

combobox :: proc(
	cx: ^Context,
	state: ^Combo_State,
	value: ^int,
	items: []string,
	opts: Combo_Options = {},
	loc := #caller_location,
) -> Response {
	o := opts
	if core.is_disabled(cx) {
		o.disabled = true
	}
	changed := core.combobox(cx, state, value, items, o, loc)
	resp := core.last_response(cx)
	if changed {
		resp.changed = true
		core.mark_state_dirty(cx)
	}
	return resp
}

command_palette :: proc(
	cx: ^Context,
	st: ^Palette_State,
	commands: []Command,
	opts: Palette_Options = {},
	loc := #caller_location,
) -> (chosen: int) {
	chosen = core.command_palette(cx, st, commands, opts, loc)
	if chosen != 0 {
		core.mark_state_dirty(cx)
	}
	return chosen
}
