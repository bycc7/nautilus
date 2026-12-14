package odui_core

// §14 (M11): command-based undo/redo.
//
// The caller owns the stack and the data each command points at; the stack only
// stores the callbacks and the depth bookkeeping. `apply` runs on push (unless the
// caller already applied the change) and again on redo; `undo` reverses it.
// Commands live outside the frame: their `data` must outlive the stack entry
// (an application model, an arena object, or a heap allocation the caller frees
// when the stack drops the command).

Undo_Command :: struct {
	apply:  proc(ctx: rawptr, data: rawptr),
	revert: proc(ctx: rawptr, data: rawptr),
	data:   rawptr,
}

Undo_Stack :: struct {
	commands: [dynamic]Undo_Command,
	cursor:   int, // commands [0, cursor) are applied
	depth:    int, // max retained commands (0 = 64)
	ctx:      rawptr,
}

UNDO_DEFAULT_DEPTH :: 64

undo_init :: proc(st: ^Undo_Stack, ctx: rawptr = nil, depth: int = UNDO_DEFAULT_DEPTH, allocator := context.allocator) {
	if st == nil {
		return
	}
	// Re-initialising a live stack must not leak its previous array.
	if st.commands != nil {
		delete(st.commands)
	}
	st.commands = make([dynamic]Undo_Command, 0, max(depth, 1), allocator)
	st.cursor = 0
	st.depth = depth > 0 ? depth : UNDO_DEFAULT_DEPTH
	st.ctx = ctx
}

undo_destroy :: proc(st: ^Undo_Stack) {
	if st == nil {
		return
	}
	delete(st.commands)
	st.commands = nil
	st.cursor = 0
}

undo_clear :: proc(st: ^Undo_Stack) {
	if st == nil {
		return
	}
	clear(&st.commands)
	st.cursor = 0
}

// undo_push records a command, applying it first when `apply` is true. Anything
// redoable after the cursor is dropped, and the oldest command goes when the
// stack exceeds its depth.
undo_push :: proc(st: ^Undo_Stack, cmd: Undo_Command, apply := true) {
	if st == nil || cmd.apply == nil || cmd.revert == nil {
		return
	}
	if apply {
		cmd.apply(st.ctx, cmd.data)
	}
	// Drop the redo tail.
	if st.cursor < len(st.commands) {
		resize(&st.commands, st.cursor)
	}
	append(&st.commands, cmd)
	st.cursor = len(st.commands)
	if st.depth > 0 && len(st.commands) > st.depth {
		excess := len(st.commands) - st.depth
		for _ in 0 ..< excess {
			ordered_remove(&st.commands, 0)
		}
		st.cursor = max(0, st.cursor - excess)
	}
}

undo_can_undo :: #force_inline proc(st: ^Undo_Stack) -> bool {
	return st != nil && st.cursor > 0
}

undo_can_redo :: #force_inline proc(st: ^Undo_Stack) -> bool {
	return st != nil && st.cursor < len(st.commands)
}

// undo reverses the most recent applied command.
undo_apply :: proc(st: ^Undo_Stack) -> bool {
	if !undo_can_undo(st) {
		return false
	}
	st.cursor -= 1
	cmd := st.commands[st.cursor]
	if cmd.revert != nil {
		cmd.revert(st.ctx, cmd.data)
	}
	return true
}

// redo_apply re-applies the next undone command.
redo_apply :: proc(st: ^Undo_Stack) -> bool {
	if !undo_can_redo(st) {
		return false
	}
	cmd := st.commands[st.cursor]
	st.cursor += 1
	if cmd.apply != nil {
		cmd.apply(st.ctx, cmd.data)
	}
	return true
}

undo_count :: #force_inline proc(st: ^Undo_Stack) -> int {
	return st != nil ? len(st.commands) : 0
}
