#+build darwin
package odui_app

import odui_platform_mac "odui:platform/mac"

// show_message opens a native NSAlert and returns true when its first button is
// chosen. It is intended for confirmations/errors that must leave the in-window
// UI, not for normal interaction.
show_message :: proc(title, body: string, kind: Message_Kind = .Info) -> bool {
	return odui_platform_mac.show_alert(title, body, "OK", u8(kind))
}
