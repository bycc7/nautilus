#+build windows
package odui_app

import win "core:sys/windows"

import core "odui:core"
import odui_platform "odui:platform"
import odui_platform_win32 "odui:platform/win32"

// request_drag_out queues an OS-level drag-out session for the current frame.
// Safe to call inside root_view; the actual DoDragDrop session is pumped after
// render_window_frame completes.
request_drag_out :: proc(cwin: ^core.Window, req: Drag_Out_Request) -> bool {
	if cwin == nil || cwin.native_handle == nil {
		return false
	}
	st := odui_platform_win32.window_state_for_hwnd(win.HWND(cwin.native_handle))
	if st == nil {
		return false
	}
	native_req := odui_platform.Drag_Out_Native_Request{
		paths     = req.paths,
		text      = req.text,
		ops       = req.ops,
		on_done   = req.on_done,
		user_data = req.user_data,
	}
	return odui_platform_win32.drag_out_queue(st, native_req)
}
