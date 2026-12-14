package odui_core

// §14 (M11): shortcut bindings, conflict detection and the help card.
//
// The binding table is the M8 `App.keymaps` array: `shortcut_bind` is a typed
// wrapper that also reports conflicts. `render_window_frame` resolves the
// frame's chords through `key_action`, which prefers the app's
// `shortcut_handler` and otherwise bubbles an action from the focused chain
// (the M8 path).

Shortcut_Help_Entry :: struct {
	chord: string, // the app spells it ("Ctrl+K"); the core does not guess
	label: string,
}

// shortcut_bind appends one binding. `added` is false only for a nil app;
// `conflict` reports an earlier binding with the same chord whose context
// requirements overlap (both would fire for the same chord).
shortcut_bind :: proc(
	app: ^App,
	vk: u16,
	mods: Key_Mods,
	action: Action,
	req_bits: Key_Ctx_Bits = {},
	forbid_bits: Key_Ctx_Bits = {},
) -> (added: bool, conflict: bool) {
	if app == nil {
		return false, false
	}
	bind := Keymap_Binding{
		chord       = {vk_code = vk, mods = mods},
		req_bits    = req_bits,
		forbid_bits = forbid_bits,
		action      = action,
	}
	conflict = shortcut_conflicts_with(app, bind)
	append(&app.keymaps, bind)
	return true, conflict
}

// shortcut_conflicts_with reports whether an equivalent binding already exists.
shortcut_conflicts_with :: proc(app: ^App, bind: Keymap_Binding) -> bool {
	if app == nil {
		return false
	}
	for other in app.keymaps {
		if other.chord.vk_code != bind.chord.vk_code || other.chord.mods != bind.chord.mods {
			continue
		}
		// Overlap: neither forbids the other's requirement. Context bits can
		// hold together (a text field inside a virtual list has both), so any
		// surviving pair is a conflict even when the requirements are disjoint.
		if other.req_bits & bind.forbid_bits != {} || bind.req_bits & other.forbid_bits != {} {
			continue
		}
		return true
	}
	return false
}

// shortcut_conflicts counts bindings made redundant by an earlier one.
shortcut_conflicts :: proc(app: ^App) -> int {
	if app == nil {
		return 0
	}
	n := 0
	for i in 0 ..< len(app.keymaps) {
		for j in 0 ..< i {
			a := app.keymaps[j]
			b := app.keymaps[i]
			if a.chord.vk_code != b.chord.vk_code || a.chord.mods != b.chord.mods {
				continue
			}
			if a.req_bits & b.forbid_bits != {} || b.req_bits & a.forbid_bits != {} {
				continue
			}
			n += 1
			break
		}
	}
	return n
}

// shortcut_help shows the app's binding list in a centred popup card while
// `open^` is true. Escape or a press outside closes it and clears `open^`.
shortcut_help :: proc(cx: ^Context, entries: []Shortcut_Help_Entry, open: ^bool, loc := #caller_location) {
	if open == nil || !open^ || len(entries) == 0 {
		return
	}
	the := cx.theme
	f := popup_begin(
		cx,
		anchor = {},
		placement = .Window_Centered,
		offset = {0, 0},
		z = .Popup,
		scrim = .Transparent,
		dismiss_on_outside = true,
		close_on_escape = true,
		loc = loc,
	)
	if f.id == 0 {
		open^ = false
		return
	}
	card := push_box(cx, {
		label       = "shortcut-help",
		layout_axis = .Vertical,
		size_spec   = {size_fixed(380), size_children()},
		padding     = {the.metrics.space_md, the.metrics.space_md, the.metrics.space_md, the.metrics.space_md},
		gap         = the.metrics.space_xs,
	}, loc)
	_ = card
	_ = label(cx, "Keyboard shortcuts", .Title)
	for e in entries {
		row := push_box(cx, {
			label       = "shortcut-row",
			layout_axis = .Horizontal,
			size_spec   = {SIZE_GROW, size_children()},
			gap         = the.metrics.space_sm,
			align       = .Center,
		}, loc)
		_ = row
		key := push_box(cx, {
			label       = "shortcut-chord",
			layout_axis = .Horizontal,
			size_spec   = {size_fixed(120), size_children()},
		}, loc)
		_ = key
		_ = label(cx, e.chord, .Muted)
		pop_box(cx)
		_ = label(cx, e.label, .Body)
		pop_box(cx)
	}
	pop_box(cx) // card
	popup_end(cx, f)
	if !f.open {
		open^ = false
	}
}
