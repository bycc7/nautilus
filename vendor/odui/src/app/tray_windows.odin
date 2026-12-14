#+build windows
package odui_app

import win "core:sys/windows"

import core "odui:core"
import odui_platform "odui:platform"
import odui_platform_win32 "odui:platform/win32"

tray_create :: proc(cwin: ^core.Window, opts: Tray_Options = {}) -> Tray_Handle {
	if cwin == nil || cwin.native_handle == nil {
		return nil
	}
	native_opts := odui_platform.Tray_Native_Options{
		title     = opts.title,
		tooltip   = opts.tooltip,
		icon_rgba = opts.icon_rgba,
		icon_w    = opts.icon_w,
		icon_h    = opts.icon_h,
		template  = opts.template,
		on_click  = odui_platform.Tray_Click_Proc(opts.on_click),
		on_menu   = odui_platform.Tray_Menu_Proc(opts.on_menu),
		user_data = opts.user_data,
	}
	return Tray_Handle(odui_platform_win32.tray_create(win.HWND(cwin.native_handle), native_opts))
}

tray_destroy :: proc(t: Tray_Handle) {
	odui_platform_win32.tray_destroy(odui_platform.Tray_Handle(t))
}

tray_set_title :: proc(t: Tray_Handle, title: string) {
	odui_platform_win32.tray_set_title(odui_platform.Tray_Handle(t), title)
}

tray_set_tooltip :: proc(t: Tray_Handle, tooltip: string) {
	odui_platform_win32.tray_set_tooltip(odui_platform.Tray_Handle(t), tooltip)
}

tray_set_icon_rgba :: proc(t: Tray_Handle, rgba: []u8, w, h: int, template := false) -> bool {
	return odui_platform_win32.tray_set_icon_rgba(odui_platform.Tray_Handle(t), rgba, w, h, template)
}

tray_set_menu :: proc(t: Tray_Handle, items: []Tray_Menu_Item) {
	native_items: []odui_platform.Tray_Menu_Item
	if len(items) > 0 {
		native_items = make([]odui_platform.Tray_Menu_Item, len(items), context.temp_allocator)
		for item, i in items {
			native_items[i] = {
				id        = item.id,
				title     = item.title,
				enabled   = item.enabled,
				checked   = item.checked,
				separator = item.separator,
			}
		}
	}
	odui_platform_win32.tray_set_menu(odui_platform.Tray_Handle(t), native_items)
}

notify_supported :: proc() -> bool {
	return odui_platform_win32.notify_supported()
}

notify_show :: proc(cwin: ^core.Window, opts: Notify_Options) -> bool {
	if cwin == nil || cwin.native_handle == nil {
		return false
	}
	native_opts := odui_platform.Notify_Native_Options{
		title     = opts.title,
		body      = opts.body,
		kind      = odui_platform.Notify_Kind(opts.kind),
		silent    = opts.silent,
		tray      = odui_platform.Tray_Handle(opts.tray),
		on_click  = odui_platform.Notify_Click_Proc(opts.on_click),
		user_data = opts.user_data,
	}
	return odui_platform_win32.notify_show(win.HWND(cwin.native_handle), native_opts)
}
