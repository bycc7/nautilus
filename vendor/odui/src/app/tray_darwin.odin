#+build darwin
package odui_app

import core "odui:core"
import odui_platform_mac "odui:platform/mac"

tray_create :: proc(win: ^core.Window, opts: Tray_Options = {}) -> Tray_Handle {
	if win == nil || win.native_handle == nil {
		return nil
	}
	return odui_platform_mac.tray_create(win.native_handle, opts)
}

tray_destroy :: proc(t: Tray_Handle) {
	odui_platform_mac.tray_destroy(t)
}

tray_set_title :: proc(t: Tray_Handle, title: string) {
	odui_platform_mac.tray_set_title(t, title)
}

tray_set_tooltip :: proc(t: Tray_Handle, tooltip: string) {
	odui_platform_mac.tray_set_tooltip(t, tooltip)
}

tray_set_icon_rgba :: proc(t: Tray_Handle, rgba: []u8, w, h: int, template := false) -> bool {
	return odui_platform_mac.tray_set_icon_rgba(t, rgba, w, h, template)
}

tray_set_menu :: proc(t: Tray_Handle, items: []Tray_Menu_Item) {
	odui_platform_mac.tray_set_menu(t, items)
}

notify_supported :: proc() -> bool {
	return odui_platform_mac.notify_supported()
}

notify_show :: proc(win: ^core.Window, opts: Notify_Options) -> bool {
	if win == nil || win.native_handle == nil {
		return false
	}
	return odui_platform_mac.notify_show(win.native_handle, opts)
}
