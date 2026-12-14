#+build windows
package odui_app

import win "core:sys/windows"

import odui_platform "odui:platform/win32"

// show_message opens a native task dialog (or a legacy MessageBox where task
// dialogs are unavailable), parented to the app's main window, and returns
// true for OK. An empty title falls back to the app title, as mygo's
// Dialog.Message falls back to the app name for its window caption. It is
// intended for confirmations/errors that must leave the in-window UI, not
// for normal interaction.
show_message :: proc(title, body: string, kind: Message_Kind = .None) -> bool {
	caption := title
	if caption == "" {
		caption = g_app_title
	}
	owner: win.HWND
	if g_window != nil {
		owner = g_window.hwnd
	}
	return odui_platform.show_alert(owner, caption, body, u8(kind))
}
