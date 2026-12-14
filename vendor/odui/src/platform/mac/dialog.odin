package mac

import NS "vendor:darwin/AppKit"

// show_alert presents a native NSAlert. kind mirrors odui_app.Message_Kind:
// 0 none, 1 info, 2 warning, 3 error. Returns true when the default button is
// chosen.
show_alert :: proc(title, body, button: string, kind: u8) -> bool {
	title_s := NS.String.alloc()->initWithOdinString(title)
	body_s := NS.String.alloc()->initWithOdinString(body)
	button_s := NS.String.alloc()->initWithOdinString(button != "" ? button : "OK")
	defer {
		title_s->release()
		body_s->release()
		button_s->release()
	}
	alert := NS.Alert.alertWithMessageText(title_s, button_s, nil, nil, nil)
	if alert == nil {
		return false
	}
	alert->setInformativeText(body_s)
	switch kind {
	case 2:
		alert->setAlertStyle(.Warning)
	case 3:
		alert->setAlertStyle(.Critical)
	case:
		alert->setAlertStyle(.Informational)
	}
	return alert->runModal() == NS.AlertFirstButtonReturn
}
