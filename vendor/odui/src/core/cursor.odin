package odui_core

// §12 (M9): cursor requests. A hot widget calls request_cursor each frame; the
// last request wins and the host applies win.cursor after the frame. The window
// resets to .Default at frame start, so nothing has to "release" a cursor.

request_cursor :: proc(cx: ^Context, shape: Cursor_Shape) {
	cx.win.cursor = shape
}
