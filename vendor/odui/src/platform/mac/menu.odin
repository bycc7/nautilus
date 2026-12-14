package mac

import "base:runtime"
import "core:fmt"

import CG   "core:sys/darwin/CoreGraphics"
import ObjC "core:sys/darwin/ObjectiveC"
import NS   "vendor:darwin/AppKit"

import odui_core "odui:core"

// §5 (M8) macOS menu backend: NSMenu popups at the pointer/anchor and an
// NSApplication main menu. Core owns the platform-neutral tree and the
// command-id callback table; this file only builds AppKit objects.
//
// Lifetime: every popup menu is built per presentation and released after
// NSMenu finishes tracking (submenus/items are released with their parent).
// The app menu is retained by NSApplication; SetMainMenu replaces and releases
// the previous root. The ODUIMenuTarget is a single process-wide object whose
// action reads the sender's tag, so item objects never outlive their menu.
// App menu callbacks are looked up in core by id; no Odin string or slice is
// referenced after install returns.

@(private)
g_menu_target_class: ObjC.Class

@(private)
g_menu_target: ObjC.id

@(private)
g_sel_menu_action: ObjC.SEL

// Popup action results. AppKit tracks menus on the main thread and invokes the
// target action synchronously, so these need no lock.
@(private)
g_menu_last_id: int

@(private)
g_menu_in_popup: bool

@(private)
menu_sel :: proc(name: cstring) -> ObjC.SEL {
	return ObjC.sel_registerName(name)
}

@(private)
menu_ns_string :: proc(s: string) -> ^NS.String {
	return NS.String.alloc()->initWithOdinString(s)
}

// menu_target_get ensures the single action target exists. The class is
// registered once; the instance lives for the process (one object, not one per
// menu), because AppKit may deliver a queued action after a menu is released.
@(private)
menu_target_get :: proc() -> ObjC.id {
	if g_menu_target != nil {
		return g_menu_target
	}
	if g_menu_target_class == nil {
		super := ObjC.objc_lookUpClass("NSObject")
		if super == nil {
			return nil
		}
		cls := ObjC.objc_allocateClassPair(super, "ODUIMenuTarget", 0)
		if cls == nil {
			return nil
		}
		g_sel_menu_action = menu_sel("oduiMenuAction:")
		_ = ObjC.class_addMethod(cls, g_sel_menu_action,
			auto_cast menu_action, "v@:@")
		ObjC.objc_registerClassPair(cls)
		g_menu_target_class = cls
	}
	obj := ObjC.class_createInstance(g_menu_target_class, 0)
	if obj == nil {
		return nil
	}
	obj = ObjC.id((^NS.Object)(obj)->init())
	g_menu_target = obj
	return obj
}

@(private)
menu_action :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, sender: ObjC.id) {
	context = runtime.default_context()
	item := (^NS.MenuItem)(sender)
	if item == nil {
		return
	}
	id := int(NS.MenuItem_tag(item))
	if g_menu_in_popup {
		g_menu_last_id = id
		return
	}
	// Menu-bar commands are asynchronous: route straight into core's installed
	// app-menu table. Unknown ids (standard responder selectors are handled by
	// AppKit itself) are ignored.
	if id != 0 {
		_ = odui_core.menu_command_invoke(id)
	}
}

@(private)
menu_ascii_lower :: proc(c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c + ('a' - 'A')
	}
	return c
}

@(private)
menu_token_eq :: proc(a: string, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if menu_ascii_lower(a[i]) != menu_ascii_lower(b[i]) {
			return false
		}
	}
	return true
}

@(private)
menu_key_special :: proc(tok: string, name: string, c: byte, out: ^[8]u8) -> int {
	if menu_token_eq(tok, name) {
		out[0] = c
		return 1
	}
	return 0
}

@(private)
menu_key_token :: proc(tok: string, out: ^[8]u8) -> int {
	if len(tok) == 0 {
		return 0
	}
	// Named keys first; single printable keys fall through to the token itself.
	if n := menu_key_special(tok, "enter", '\r', out); n > 0 { return n }
	if n := menu_key_special(tok, "return", '\r', out); n > 0 { return n }
	if n := menu_key_special(tok, "escape", 0x1B, out); n > 0 { return n }
	if n := menu_key_special(tok, "esc", 0x1B, out); n > 0 { return n }
	if n := menu_key_special(tok, "tab", '\t', out); n > 0 { return n }
	if n := menu_key_special(tok, "space", ' ', out); n > 0 { return n }
	if n := menu_key_special(tok, "backspace", 0x08, out); n > 0 { return n }
	if n := menu_key_special(tok, "delete", 0x7F, out); n > 0 { return n }
	if n := menu_key_special(tok, "del", 0x7F, out); n > 0 { return n }
	if len(tok) <= len(out) {
		for i in 0 ..< len(tok) {
			out[i] = menu_ascii_lower(tok[i])
		}
		return len(tok)
	}
	return 0
}

Menu_Shortcut :: struct {
	key:  [8]u8,
	len:  int,
	mods: NS.EventModifierFlags,
}

// menu_parse_shortcut converts "Cmd+Shift+Z"-style text into an AppKit key
// equivalent and modifier mask. Unknown tokens are treated as the key.
@(private)
menu_parse_shortcut :: proc(s: string) -> Menu_Shortcut {
	out: Menu_Shortcut
	if s == "" {
		return out
	}
	pos := 0
	for pos <= len(s) {
		end := pos
		for end < len(s) && s[end] != '+' && s[end] != '-' {
			end += 1
		}
		tok := s[pos:end]
		switch {
		case menu_token_eq(tok, "cmd"), menu_token_eq(tok, "command"), menu_token_eq(tok, "meta"):
			out.mods += {.Command}
		case menu_token_eq(tok, "ctrl"), menu_token_eq(tok, "control"):
			out.mods += {.Control}
		case menu_token_eq(tok, "shift"):
			out.mods += {.Shift}
		case menu_token_eq(tok, "alt"), menu_token_eq(tok, "opt"), menu_token_eq(tok, "option"):
			out.mods += {.Option}
		case:
			if len(tok) > 0 {
				out.len = menu_key_token(tok, &out.key)
			}
		}
		pos = end + 1
	}
	return out
}

@(private)
menu_standard_selector :: proc(std: odui_core.Menu_Standard) -> ObjC.SEL {
	switch std {
	case .About:             return menu_sel("orderFrontStandardAboutPanel:")
	case .Hide:              return menu_sel("hide:")
	case .Hide_Others:       return menu_sel("hideOtherApplications:")
	case .Show_All:          return menu_sel("unhideAllApplications:")
	case .Quit:              return menu_sel("terminate:")
	case .Undo:              return menu_sel("undo:")
	case .Redo:              return menu_sel("redo:")
	case .Cut:               return menu_sel("cut:")
	case .Copy:              return menu_sel("copy:")
	case .Paste:             return menu_sel("paste:")
	case .Select_All:        return menu_sel("selectAll:")
	case .Minimize:          return menu_sel("performMiniaturize:")
	case .Zoom:              return menu_sel("performZoom:")
	case .Close_Window:      return menu_sel("performClose:")
	case .Toggle_Full_Screen: return menu_sel("toggleFullScreen:")
	case .Help:              return menu_sel("showHelp:")
	case .Arrange_In_Front:  return menu_sel("arrangeInFront:")
	case .None:
	}
	return nil
}

@(private)
menu_apply_item :: proc(mi: ^NS.MenuItem, item: odui_core.Menu_Item) {
	mi->setEnabled(!item.disabled)
	if item.checked {
		mi->setState(NS.ControlStateValueOn)
	} else {
		mi->setState(NS.ControlStateValueOff)
	}
	sc := menu_parse_shortcut(item.shortcut)
	if sc.len > 0 {
		key := menu_ns_string(string(sc.key[:sc.len]))
		mi->setKeyEquivalent(key)
		key->release()
		mi->setKeyEquivalentModifierMask(sc.mods)
	}
	if item.command.id != 0 {
		mi->setTag(NS.Integer(item.command.id))
		target := menu_target_get()
		if target != nil {
			mi->setTarget(target)
			mi->setAction(g_sel_menu_action)
		}
	} else if item.standard != .None {
		sel := menu_standard_selector(item.standard)
		if sel != nil {
			// nil target = first responder chain (standard edit/window actions).
			mi->setAction(sel)
		} else {
			mi->setEnabled(false)
		}
	}
}

// menu_build recursively builds one NSMenu (+1). The caller releases the root;
// addItem/setSubmenu retain children, and each child's local +1 is released
// here.
@(private)
menu_build :: proc(items: []odui_core.Menu_Item, title: string) -> ^NS.Menu {
	title_s := menu_ns_string(title)
	menu := NS.Menu.alloc()->initWithTitle(title_s)
	title_s->release()
	if menu == nil {
		return nil
	}
	menu->setAutoenablesItems(false)

	for i in 0 ..< len(items) {
		item := items[i]
		if item.separator {
			menu->addItem(NS.MenuItem.separatorItem())
			continue
		}
		label_s := menu_ns_string(item.label)
		empty_s := menu_ns_string("")
		mi := NS.MenuItem.alloc()->initWithTitle(label_s, nil, empty_s)
		label_s->release()
		empty_s->release()
		if mi == nil {
			continue
		}
		menu_apply_item(mi, item)
		if len(item.submenu) > 0 {
			sub := menu_build(item.submenu, item.label)
			if sub != nil {
				mi->setSubmenu(sub)
				sub->release()
			}
		}
		menu->addItem(mi)
		mi->release()
	}
	return menu
}

@(private)
menu_add_group :: proc(root: ^NS.Menu, title: string, sub: ^NS.Menu) {
	if root == nil {
		if sub != nil { sub->release() }
		return
	}
	if sub == nil {
		return
	}
	title_s := menu_ns_string(title)
	empty_s := menu_ns_string("")
	item := NS.MenuItem.alloc()->initWithTitle(title_s, nil, empty_s)
	title_s->release()
	empty_s->release()
	if item == nil {
		sub->release()
		return
	}
	item->setSubmenu(sub)
	sub->release()
	root->addItem(item)
	item->release()
}

@(private)
menu_popup_backend :: proc(
	items: []odui_core.Menu_Item,
	anchor: [4]f32,
	dpi_scale: f32,
	native_window: rawptr,
) -> odui_core.Menu_Pick {
	NS.scoped_autoreleasepool()

	window := (^NS.Window)(native_window)
	if window == nil {
		app := NS.Application.sharedApplication()
		if app != nil {
			window = app->keyWindow()
			if window == nil {
				window = app->mainWindow()
			}
		}
	}
	view: ^NS.View
	if window != nil {
		view = window->contentView()
	}
	if view == nil {
		return {dismissed = true}
	}

	menu := menu_build(items, "")
	if menu == nil {
		return {dismissed = true}
	}

	scale := dpi_scale > 0 ? dpi_scale : 1
	frame := view->frame()
	loc: CG.Point
	if anchor[2] > anchor[0] && anchor[3] > anchor[1] {
		// Core anchors are top-left physical pixels in the content view; AppKit
		// view coordinates are bottom-left points.
		loc = {
			f64(anchor[0] / scale),
			f64(frame.size.height) - f64(anchor[1] / scale),
		}
	} else {
		// No rect: pop at the pointer, the context-menu convention.
		loc = window->mouseLocationOutsideOfEventStream()
	}

	g_menu_last_id = 0
	g_menu_in_popup = true
	picked := menu->popUpMenuPositioningItem(nil, loc, view)
	g_menu_in_popup = false
	menu->release()

	id := g_menu_last_id
	g_menu_last_id = 0
	return {
		id        = id,
		picked    = picked && id != 0,
		dismissed = !picked,
	}
}

// menu_install_app_items replaces NSApplication.mainMenu with `items`. Every
// top-level item is a menu group (label + submenu). If a top-level item has no
// submenu it becomes a one-item menu.
menu_install_app_items :: proc(items: []odui_core.Menu_Item) -> bool {
	NS.scoped_autoreleasepool()
	app := NS.Application.sharedApplication()
	if app == nil {
		return false
	}
	root_title := menu_ns_string("")
	root := NS.Menu.alloc()->initWithTitle(root_title)
	root_title->release()
	if root == nil {
		return false
	}
	root->setAutoenablesItems(false)

	for i in 0 ..< len(items) {
		group := items[i]
		if group.separator {
			continue
		}
		if len(group.submenu) > 0 {
			sub := menu_build(group.submenu, group.label)
			menu_add_group(root, group.label, sub)
			continue
		}
		one := [1]odui_core.Menu_Item{group}
		sub := menu_build(one[:], group.label)
		menu_add_group(root, group.label, sub)
	}

	app->setMainMenu(root)
	root->release()
	return true
}

// app_menu_install_default builds the conventional App/File/Edit/View/Window/
// Help bar. Standard items use responder-chain selectors, so they work even
// when the app has no custom command table.
app_menu_install_default :: proc(app_name: string) -> bool {
	NS.scoped_autoreleasepool()
	app := NS.Application.sharedApplication()
	if app == nil {
		return false
	}
	name := app_name != "" ? app_name : "ODUI"

	root_title := menu_ns_string("")
	root := NS.Menu.alloc()->initWithTitle(root_title)
	root_title->release()
	if root == nil {
		return false
	}
	root->setAutoenablesItems(false)

	app_items := [8]odui_core.Menu_Item{
		{label = fmt.tprintf("About %s", name), standard = .About},
		{separator = true},
		{label = fmt.tprintf("Hide %s", name), standard = .Hide, shortcut = "Cmd+H"},
		{label = "Hide Others", standard = .Hide_Others, shortcut = "Cmd+Alt+H"},
		{label = "Show All", standard = .Show_All},
		{separator = true},
		{label = fmt.tprintf("Quit %s", name), standard = .Quit, shortcut = "Cmd+Q"},
		{},
	}
	file_items := [1]odui_core.Menu_Item{
		{label = "Close Window", standard = .Close_Window, shortcut = "Cmd+W"},
	}
	edit_items := [7]odui_core.Menu_Item{
		{label = "Undo", standard = .Undo, shortcut = "Cmd+Z"},
		{label = "Redo", standard = .Redo, shortcut = "Cmd+Shift+Z"},
		{separator = true},
		{label = "Cut", standard = .Cut, shortcut = "Cmd+X"},
		{label = "Copy", standard = .Copy, shortcut = "Cmd+C"},
		{label = "Paste", standard = .Paste, shortcut = "Cmd+V"},
		{label = "Select All", standard = .Select_All, shortcut = "Cmd+A"},
	}
	view_items := [1]odui_core.Menu_Item{
		{label = "Toggle Full Screen", standard = .Toggle_Full_Screen, shortcut = "Ctrl+Cmd+F"},
	}
	window_items := [4]odui_core.Menu_Item{
		{label = "Minimize", standard = .Minimize, shortcut = "Cmd+M"},
		{label = "Zoom", standard = .Zoom},
		{separator = true},
		{label = "Bring All to Front", standard = .Arrange_In_Front},
	}
	help_items := [1]odui_core.Menu_Item{
		{label = fmt.tprintf("%s Help", name), standard = .Help, shortcut = "Cmd+?"},
	}

	menu_add_group(root, name, menu_build(app_items[:7], name))
	menu_add_group(root, "File", menu_build(file_items[:], "File"))
	menu_add_group(root, "Edit", menu_build(edit_items[:], "Edit"))
	menu_add_group(root, "View", menu_build(view_items[:], "View"))
	menu_add_group(root, "Window", menu_build(window_items[:], "Window"))
	menu_add_group(root, "Help", menu_build(help_items[:], "Help"))

	app->setMainMenu(root)
	root->release()
	return true
}

@(private)
menu_available :: proc() -> bool {
	return true
}

// menu_backend_register installs the macOS presenter in core. Idempotent: the
// platform app calls it from app_init for every window.
menu_backend_register :: proc() {
	odui_core.menu_native_install(odui_core.Menu_Native_Backend{
		available        = menu_available,
		popup            = menu_popup_backend,
		install_app_menu = menu_install_app_items,
	})
}

menu_backend_unregister :: proc() {
	odui_core.menu_native_uninstall()
}
