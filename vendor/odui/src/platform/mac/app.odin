package mac

import NS "vendor:darwin/AppKit"

// NSApplication bootstrap without a nib: create the shared application, give
// it a Regular policy (dock icon, menu bar) and bring it to front. The demo's
// pump-based loop owns the main thread; NSApp.run is never called (D16).

app_init :: proc() -> bool {
	app := NS.Application.sharedApplication()
	if app == nil {
		return false
	}
	app->setActivationPolicy(.Regular)
	app->activateIgnoringOtherApps(true)
	menu_backend_register()
	return true
}

app_shutdown :: proc() {
	menu_backend_unregister()
	if NS.App != nil {
		NS.App->stop(nil)
	}
}
