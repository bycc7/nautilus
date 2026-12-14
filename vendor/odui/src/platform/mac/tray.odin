package mac

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"

import CF   "core:sys/darwin/CoreFoundation"
import CG   "core:sys/darwin/CoreGraphics"
import NSF  "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import NS   "vendor:darwin/AppKit"

import odui_platform "odui:platform"

foreign import _un_fw "system:UserNotifications.framework"
foreign import libSystem_tray "system:System"

foreign libSystem_tray {
	_NSConcreteGlobalBlock: intrinsics.objc_class
}

// ---------------------------------------------------------------------------
// Tray (NSStatusItem + ODUITrayTarget + ODUITrayMenuTarget)
// ---------------------------------------------------------------------------

Tray_Mac :: struct {
	item:        ^NS.StatusItem,
	menu:        ^NS.Menu,
	target:      ObjC.id,
	menu_target: ObjC.id,
	on_click:    odui_platform.Tray_Click_Proc,
	on_menu:     odui_platform.Tray_Menu_Proc,
	user_data:   rawptr,
}

@(private = "file")
g_tray_mu: sync.Mutex
@(private = "file")
g_tray_handles: map[odui_platform.Tray_Handle]^Tray_Mac
@(private = "file")
g_tray_targets: map[ObjC.id]^Tray_Mac
@(private = "file")
g_tray_menu_targets: map[ObjC.id]^Tray_Mac
@(private = "file")
g_tray_target_cls: ObjC.Class
@(private = "file")
g_tray_menu_target_cls: ObjC.Class

@(private = "file")
ensure_tray_target_classes_locked :: proc() -> bool {
	if g_tray_target_cls == nil {
		if existing := ObjC.objc_lookUpClass("ODUITrayTarget"); existing != nil {
			g_tray_target_cls = existing
		} else {
			super := ObjC.objc_getClass("NSObject")
			cls := ObjC.objc_allocateClassPair(super, "ODUITrayTarget", 0)
			if cls == nil {
				return false
			}
			_ = ObjC.class_addMethod(
				cls,
				ObjC.sel_registerName("trayClicked:"),
				ObjC.IMP(mac_tray_clicked),
				"v@:@",
			)
			ObjC.objc_registerClassPair(cls)
			g_tray_target_cls = cls
		}
	}

	if g_tray_menu_target_cls == nil {
		if existing := ObjC.objc_lookUpClass("ODUITrayMenuTarget"); existing != nil {
			g_tray_menu_target_cls = existing
		} else {
			super := ObjC.objc_getClass("NSObject")
			cls := ObjC.objc_allocateClassPair(super, "ODUITrayMenuTarget", 0)
			if cls == nil {
				return false
			}
			_ = ObjC.class_addMethod(
				cls,
				ObjC.sel_registerName("trayMenuAction:"),
				ObjC.IMP(mac_tray_menu_action),
				"v@:@",
			)
			ObjC.objc_registerClassPair(cls)
			g_tray_menu_target_cls = cls
		}
	}
	return true
}

@(private = "file")
alloc_objc_instance :: proc(cls: ObjC.Class) -> ObjC.id {
	if cls == nil {
		return nil
	}
	obj := ObjC.class_createInstance(cls, 0)
	if obj == nil {
		return nil
	}
	return ObjC.id((^NSF.Object)(obj)->init())
}

@(private = "file")
lookup_tray_locked :: proc(t: odui_platform.Tray_Handle) -> ^Tray_Mac {
	if t == nil || g_tray_handles.allocator.procedure == nil {
		return nil
	}
	return g_tray_handles[t]
}

@(private = "file")
mac_tray_clicked :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, sender: ObjC.id) {
	context = runtime.default_context()

	sync.mutex_lock(&g_tray_mu)
	tm := g_tray_targets[self]
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil {
		return
	}

	is_right := false
	is_left := false
	ctrl_down := false
	app := NS.Application_sharedApplication()
	if app != nil {
		ev := app->currentEvent()
		if ev != nil {
			ev_type := ev->type()
			is_right = ev_type == .RightMouseUp
			is_left = ev_type == .LeftMouseUp
			ctrl_down = .Control in ev->modifierFlags()
		}
	}

	if odui_platform.tray_is_secondary_click(is_right, is_left, ctrl_down) {
		if tm.menu != nil && tm.item != nil {
			tm.item->popUpStatusItemMenu(tm.menu)
		} else if tm.on_click != nil {
			tm.on_click(tm.user_data, true)
		}
		return
	}

	if tm.on_click != nil {
		tm.on_click(tm.user_data, false)
	}
}

@(private = "file")
mac_tray_menu_action :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, sender: ObjC.id) {
	context = runtime.default_context()

	sync.mutex_lock(&g_tray_mu)
	tm := g_tray_menu_targets[self]
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil || tm.on_menu == nil || sender == nil {
		return
	}

	mi := (^NS.MenuItem)(sender)
	item_id := int(mi->tag())
	tm.on_menu(tm.user_data, item_id)
}

tray_create :: proc(ns_window: rawptr, opts: odui_platform.Tray_Native_Options) -> odui_platform.Tray_Handle {
	if ns_window == nil || !NSF.Thread.isMainThreadStatic() {
		return nil
	}

	bar := NS.StatusBar.systemStatusBar()
	if bar == nil {
		return nil
	}
	item := bar->statusItemWithLength(-1) // NSVariableStatusItemLength
	if item == nil {
		return nil
	}
	item->retain()

	sync.mutex_lock(&g_tray_mu)
	cls_ok := ensure_tray_target_classes_locked()
	sync.mutex_unlock(&g_tray_mu)
	if !cls_ok {
		bar->removeStatusItem(item)
		item->release()
		return nil
	}

	target := alloc_objc_instance(g_tray_target_cls)
	menu_target := alloc_objc_instance(g_tray_menu_target_cls)
	if target == nil || menu_target == nil {
		if target != nil {
			((^NSF.Object)(target))->release()
		}
		if menu_target != nil {
			((^NSF.Object)(menu_target))->release()
		}
		bar->removeStatusItem(item)
		item->release()
		return nil
	}

	alloc := runtime.default_allocator()
	tm := new(Tray_Mac, alloc)
	tm^ = {
		item        = item,
		target      = target,
		menu_target = menu_target,
		on_click    = opts.on_click,
		on_menu     = opts.on_menu,
		user_data   = opts.user_data,
	}
	handle := odui_platform.Tray_Handle(tm)

	sync.mutex_lock(&g_tray_mu)
	if g_tray_handles.allocator.procedure == nil {
		g_tray_handles = make(map[odui_platform.Tray_Handle]^Tray_Mac, 8, alloc)
	}
	if g_tray_targets.allocator.procedure == nil {
		g_tray_targets = make(map[ObjC.id]^Tray_Mac, 8, alloc)
	}
	if g_tray_menu_targets.allocator.procedure == nil {
		g_tray_menu_targets = make(map[ObjC.id]^Tray_Mac, 8, alloc)
	}
	g_tray_handles[handle] = tm
	g_tray_targets[target] = tm
	g_tray_menu_targets[menu_target] = tm
	sync.mutex_unlock(&g_tray_mu)

	if btn := item->button(); btn != nil {
		btn->setTarget(target)
		btn->setAction(ObjC.sel_registerName("trayClicked:"))
		btn->sendActionOn(transmute(NS.EventMask)(u64((1 << 2) | (1 << 4))))
	}

	if opts.title != "" {
		tray_set_title(handle, opts.title)
	}
	if opts.tooltip != "" {
		tray_set_tooltip(handle, opts.tooltip)
	}
	if len(opts.icon_rgba) > 0 {
		_ = tray_set_icon_rgba(handle, opts.icon_rgba, opts.icon_w, opts.icon_h, opts.template)
	}
	return handle
}

tray_destroy :: proc(t: odui_platform.Tray_Handle) {
	if t == nil || !NSF.Thread.isMainThreadStatic() {
		return
	}

	sync.mutex_lock(&g_tray_mu)
	tm := lookup_tray_locked(t)
	if tm == nil {
		sync.mutex_unlock(&g_tray_mu)
		return
	}
	delete_key(&g_tray_handles, t)
	if tm.target != nil {
		delete_key(&g_tray_targets, tm.target)
	}
	if tm.menu_target != nil {
		delete_key(&g_tray_menu_targets, tm.menu_target)
	}
	sync.mutex_unlock(&g_tray_mu)

	if tm.item != nil {
		if btn := tm.item->button(); btn != nil {
			btn->setTarget(nil)
			btn->setAction(nil)
		}
		if bar := NS.StatusBar.systemStatusBar(); bar != nil {
			bar->removeStatusItem(tm.item)
		}
		tm.item->release()
		tm.item = nil
	}
	if tm.menu != nil {
		tm.menu->release()
		tm.menu = nil
	}
	if tm.target != nil {
		((^NSF.Object)(tm.target))->release()
		tm.target = nil
	}
	if tm.menu_target != nil {
		((^NSF.Object)(tm.menu_target))->release()
		tm.menu_target = nil
	}
	free(tm, runtime.default_allocator())
}

tray_set_title :: proc(t: odui_platform.Tray_Handle, title: string) {
	if t == nil || !NSF.Thread.isMainThreadStatic() {
		return
	}
	sync.mutex_lock(&g_tray_mu)
	tm := lookup_tray_locked(t)
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil || tm.item == nil {
		return
	}
	btn := tm.item->button()
	if btn == nil {
		return
	}
	s := NSF.String.alloc()->initWithOdinString(title)
	if s != nil {
		btn->setTitle(s)
		s->release()
	}
}

tray_set_tooltip :: proc(t: odui_platform.Tray_Handle, tooltip: string) {
	if t == nil || !NSF.Thread.isMainThreadStatic() {
		return
	}
	sync.mutex_lock(&g_tray_mu)
	tm := lookup_tray_locked(t)
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil || tm.item == nil {
		return
	}
	btn := tm.item->button()
	if btn == nil {
		return
	}
	s := NSF.String.alloc()->initWithOdinString(tooltip)
	if s != nil {
		btn->setToolTip(s)
		s->release()
	}
}

tray_set_icon_rgba :: proc(t: odui_platform.Tray_Handle, rgba: []u8, w, h: int, template := false) -> bool {
	if t == nil || !NSF.Thread.isMainThreadStatic() {
		return false
	}
	if !odui_platform.tray_rgba_valid(rgba, w, h) {
		return false
	}

	sync.mutex_lock(&g_tray_mu)
	tm := lookup_tray_locked(t)
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil || tm.item == nil {
		return false
	}
	btn := tm.item->button()
	if btn == nil {
		return false
	}

	byte_len := w * h * 4
	cf_data := CF.DataCreate(nil, raw_data(rgba), CF.Index(byte_len))
	if cf_data == nil {
		return false
	}
	defer CF.Release(cf_data)

	provider := CG.DataProviderCreateWithCFData(cf_data)
	if provider == nil {
		return false
	}
	defer CG.DataProviderRelease(provider)

	cs := CG.ColorSpaceCreateWithName(CG.ColorSpaceSRGB)
	if cs == nil {
		cs = CG.ColorSpaceCreateDeviceRGB()
	}
	if cs == nil {
		return false
	}
	defer CG.ColorSpaceRelease(cs)

	bitmap_info := CG.BitmapInfo(u32(CG.BitmapInfo.ByteOrder32Big) | u32(CG.ImageAlphaInfo.Last))
	cg_img := CG.ImageCreate(
		c.size_t(w),
		c.size_t(h),
		8,
		32,
		c.size_t(w * 4),
		cs,
		bitmap_info,
		provider,
		nil,
		true,
		.Default,
	)
	if cg_img == nil {
		return false
	}
	defer CG.ImageRelease(cg_img)

	target_h := 18.0
	target_w := target_h * f64(w) / f64(h)
	ns_img := NS.Image.alloc()->initWithCGImage(cg_img, NSF.Size{width = target_w, height = target_h})
	if ns_img == nil {
		return false
	}
	defer ns_img->release()

	ns_img->setTemplate(template)
	btn->setImage(ns_img)
	return true
}

tray_set_menu :: proc(t: odui_platform.Tray_Handle, items: []odui_platform.Tray_Menu_Item) {
	if t == nil || !NSF.Thread.isMainThreadStatic() {
		return
	}
	sync.mutex_lock(&g_tray_mu)
	tm := lookup_tray_locked(t)
	sync.mutex_unlock(&g_tray_mu)
	if tm == nil {
		return
	}

	if tm.menu != nil {
		tm.menu->release()
		tm.menu = nil
	}
	if len(items) == 0 {
		return
	}

	menu := NS.Menu.alloc()->init()
	if menu == nil {
		return
	}
	menu->setAutoenablesItems(false)

	action_sel := ObjC.sel_registerName("trayMenuAction:")
	empty_key := NSF.String.alloc()->init()
	defer if empty_key != nil {
		empty_key->release()
	}

	for it in items {
		if it.separator {
			sep := NS.MenuItem.separatorItem()
			if sep != nil {
				menu->addItem(sep)
			}
			continue
		}
		title := NSF.String.alloc()->initWithOdinString(it.title)
		mi := NS.MenuItem.alloc()->initWithTitle(title, action_sel, empty_key)
		if title != nil {
			title->release()
		}
		if mi == nil {
			continue
		}
		mi->setTarget(tm.menu_target)
		mi->setTag(NSF.Integer(it.id))
		mi->setEnabled(it.enabled)
		mi->setState(it.checked ? NS.ControlStateValueOn : NS.ControlStateValueOff)
		menu->addItem(mi)
		mi->release()
	}

	// Intentionally do NOT call tm.item->setMenu(menu) so left-click triggers
	// trayClicked: -> on_click, while right-click / Control+left pops up tm.menu.
	tm.menu = menu
}

// ---------------------------------------------------------------------------
// Notifications (UNUserNotificationCenter + ODUINotificationDelegate)
// ---------------------------------------------------------------------------

@(private = "file")
Notify_Block_Literal :: struct {
	isa:        ^intrinsics.objc_class,
	flags:      u32,
	reserved:   u32,
	invoke:     rawptr,
	descriptor: ^Notify_Block_Descriptor,
}

@(private = "file")
Notify_Block_Descriptor :: struct {
	reserved: uint,
	size:     uint,
}

@(private = "file")
Notify_Callback_Entry :: struct {
	on_click:  odui_platform.Notify_Click_Proc,
	user_data: rawptr,
}

@(private = "file")
Notify_Waiting_Item :: struct {
	title:     string,
	body:      string,
	kind:      odui_platform.Notify_Kind,
	silent:    bool,
	on_click:  odui_platform.Notify_Click_Proc,
	user_data: rawptr,
}

@(private = "file")
g_notify_mu: sync.Mutex
@(private = "file")
g_notify_delegate_cls: ObjC.Class
@(private = "file")
g_notify_delegate: ObjC.id
@(private = "file")
g_notify_auth_answered: bool
@(private = "file")
g_notify_waiting: [dynamic]Notify_Waiting_Item
@(private = "file")
g_notify_callbacks: map[string]Notify_Callback_Entry
@(private = "file")
g_notify_seq: u64

@(private = "file")
g_notify_block_desc := Notify_Block_Descriptor{
	reserved = 0,
	size     = size_of(Notify_Block_Literal),
}

@(private = "file")
g_notify_auth_block: Notify_Block_Literal

@(private = "file")
invoke_objc_block_void :: proc(blk_ptr: rawptr) {
	if blk_ptr == nil {
		return
	}
	bl := (^Notify_Block_Literal)(blk_ptr)
	if bl.invoke != nil {
		fn := (proc "c" (rawptr))(bl.invoke)
		fn(blk_ptr)
	}
}

@(private = "file")
invoke_objc_block_ulong :: proc(blk_ptr: rawptr, arg: c.ulong) {
	if blk_ptr == nil {
		return
	}
	bl := (^Notify_Block_Literal)(blk_ptr)
	if bl.invoke != nil {
		fn := (proc "c" (rawptr, c.ulong))(bl.invoke)
		fn(blk_ptr, arg)
	}
}

@(private = "file")
mac_notify_will_present :: proc "c" (
	self: ObjC.id,
	cmd: ObjC.SEL,
	center: ObjC.id,
	notification: ObjC.id,
	handler: rawptr,
) {
	// UNNotificationPresentationOptionSound (1<<1) | List (1<<3) | Banner (1<<4)
	context = runtime.default_context()
	invoke_objc_block_ulong(handler, c.ulong((1 << 1) | (1 << 3) | (1 << 4)))
}

@(private = "file")
mac_notify_dispatch_click_main :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	entry := (^Notify_Callback_Entry)(ctx)
	if entry == nil {
		return
	}
	if entry.on_click != nil {
		entry.on_click(entry.user_data)
	}
	free(entry, runtime.default_allocator())
}

@(private = "file")
mac_notify_did_receive_response :: proc "c" (
	self: ObjC.id,
	cmd: ObjC.SEL,
	center: ObjC.id,
	response: ObjC.id,
	handler: rawptr,
) {
	context = runtime.default_context()
	defer invoke_objc_block_void(handler)

	if response == nil {
		return
	}
	notif := intrinsics.objc_send(ObjC.id, (^NSF.Object)(response), "notification")
	if notif == nil {
		return
	}
	req := intrinsics.objc_send(ObjC.id, (^NSF.Object)(notif), "request")
	if req == nil {
		return
	}
	ident_ns := intrinsics.objc_send(^NSF.String, (^NSF.Object)(req), "identifier")
	if ident_ns == nil {
		return
	}
	cstr := ident_ns->UTF8String()
	if cstr == nil {
		return
	}
	ident := string(cstr)

	sync.mutex_lock(&g_notify_mu)
	entry, ok := g_notify_callbacks[ident]
	if ok {
		for k in g_notify_callbacks {
			if k == ident {
				delete_key(&g_notify_callbacks, k)
				delete(k, runtime.default_allocator())
				break
			}
		}
	}
	sync.mutex_unlock(&g_notify_mu)

	if !ok || entry.on_click == nil {
		return
	}
	if NSF.Thread.isMainThreadStatic() {
		entry.on_click(entry.user_data)
		return
	}
	heap_entry := new(Notify_Callback_Entry, runtime.default_allocator())
	heap_entry^ = entry
	CF.dispatch_async_f(dispatch_get_main_queue(), rawptr(heap_entry), mac_notify_dispatch_click_main)
}

@(private = "file")
ensure_notification_delegate_locked :: proc() -> ObjC.id {
	if g_notify_delegate != nil {
		return g_notify_delegate
	}
	if g_notify_delegate_cls == nil {
		if existing := ObjC.objc_lookUpClass("ODUINotificationDelegate"); existing != nil {
			g_notify_delegate_cls = existing
		} else {
			super := ObjC.objc_getClass("NSObject")
			cls := ObjC.objc_allocateClassPair(super, "ODUINotificationDelegate", 0)
			if cls == nil {
				return nil
			}
			_ = ObjC.class_addMethod(
				cls,
				ObjC.sel_registerName("userNotificationCenter:willPresentNotification:withCompletionHandler:"),
				ObjC.IMP(mac_notify_will_present),
				"v@:@@?",
			)
			_ = ObjC.class_addMethod(
				cls,
				ObjC.sel_registerName("userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:"),
				ObjC.IMP(mac_notify_did_receive_response),
				"v@:@@?",
			)
			ObjC.objc_registerClassPair(cls)
			g_notify_delegate_cls = cls
		}
	}
	g_notify_delegate = alloc_objc_instance(g_notify_delegate_cls)
	return g_notify_delegate
}

@(private = "file")
notify_center :: proc() -> ObjC.id {
	cls := ObjC.objc_lookUpClass("UNUserNotificationCenter")
	if cls == nil {
		return nil
	}
	return intrinsics.objc_send(ObjC.id, (^NSF.Object)(cls), "currentNotificationCenter")
}

@(private = "file")
notify_add_request :: proc(
	title, body: string,
	silent: bool,
	on_click: odui_platform.Notify_Click_Proc,
	user_data: rawptr,
) {
	center := notify_center()
	content_cls := ObjC.objc_lookUpClass("UNMutableNotificationContent")
	req_cls := ObjC.objc_lookUpClass("UNNotificationRequest")
	if center == nil || content_cls == nil || req_cls == nil {
		return
	}

	content := alloc_objc_instance(content_cls)
	if content == nil {
		return
	}
	defer ((^NSF.Object)(content))->release()

	ns_title := NSF.String.alloc()->initWithOdinString(title)
	if ns_title != nil {
		_ = intrinsics.objc_send(rawptr, (^NSF.Object)(content), "setTitle:", ns_title)
		ns_title->release()
	}
	ns_body := NSF.String.alloc()->initWithOdinString(body)
	if ns_body != nil {
		_ = intrinsics.objc_send(rawptr, (^NSF.Object)(content), "setBody:", ns_body)
		ns_body->release()
	}
	if !silent {
		if sound_cls := ObjC.objc_lookUpClass("UNNotificationSound"); sound_cls != nil {
			snd := intrinsics.objc_send(ObjC.id, (^NSF.Object)(sound_cls), "defaultSound")
			if snd != nil {
				_ = intrinsics.objc_send(rawptr, (^NSF.Object)(content), "setSound:", snd)
			}
		}
	}

	alloc := runtime.default_allocator()
	sync.mutex_lock(&g_notify_mu)
	g_notify_seq += 1
	seq := g_notify_seq
	sync.mutex_unlock(&g_notify_mu)

	ident_buf: [48]u8
	ident := fmt.bprintf(ident_buf[:], "odui-notify-%d", seq)

	if on_click != nil {
		sync.mutex_lock(&g_notify_mu)
		if g_notify_callbacks.allocator.procedure == nil {
			g_notify_callbacks = make(map[string]Notify_Callback_Entry, 16, alloc)
		}
		g_notify_callbacks[strings.clone(ident, alloc)] = Notify_Callback_Entry{
			on_click  = on_click,
			user_data = user_data,
		}
		sync.mutex_unlock(&g_notify_mu)
	}

	ns_ident := NSF.String.alloc()->initWithOdinString(ident)
	if ns_ident == nil {
		return
	}
	defer ns_ident->release()

	req := intrinsics.objc_send(
		ObjC.id,
		(^NSF.Object)(req_cls),
		"requestWithIdentifier:content:trigger:",
		ns_ident,
		content,
		ObjC.id(nil),
	)
	if req == nil {
		return
	}
	_ = intrinsics.objc_send(rawptr, (^NSF.Object)(center), "addNotificationRequest:withCompletionHandler:", req, rawptr(nil))
}

@(private = "file")
notify_flush_waiting_main :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	alloc := runtime.default_allocator()

	sync.mutex_lock(&g_notify_mu)
	g_notify_auth_answered = true
	waiting := g_notify_waiting
	g_notify_waiting = {}
	sync.mutex_unlock(&g_notify_mu)

	for w in waiting {
		notify_add_request(w.title, w.body, w.silent, w.on_click, w.user_data)
		if w.title != "" {
			delete(w.title, alloc)
		}
		if w.body != "" {
			delete(w.body, alloc)
		}
	}
	delete(waiting)
}

@(private = "file")
notify_auth_completion_block :: proc "c" (blk: rawptr, granted: bool, err: ObjC.id) {
	context = runtime.default_context()
	CF.dispatch_async_f(dispatch_get_main_queue(), nil, notify_flush_waiting_main)
}

notify_supported :: proc() -> bool {
	bundle := NSF.Bundle.mainBundle()
	if bundle == nil {
		return false
	}
	if bundle->bundleIdentifier() == nil {
		return false
	}
	return ObjC.objc_lookUpClass("UNUserNotificationCenter") != nil
}

notify_show :: proc(ns_window: rawptr, opts: odui_platform.Notify_Native_Options) -> bool {
	if ns_window == nil || !notify_supported() {
		return false
	}
	center := notify_center()
	if center == nil {
		return false
	}

	sync.mutex_lock(&g_notify_mu)
	del := ensure_notification_delegate_locked()
	answered := g_notify_auth_answered
	sync.mutex_unlock(&g_notify_mu)

	if del != nil {
		_ = intrinsics.objc_send(rawptr, (^NSF.Object)(center), "setDelegate:", del)
	}

	if answered {
		notify_add_request(opts.title, opts.body, opts.silent, opts.on_click, opts.user_data)
		return true
	}

	alloc := runtime.default_allocator()
	sync.mutex_lock(&g_notify_mu)
	if g_notify_waiting.allocator.procedure == nil {
		g_notify_waiting = make([dynamic]Notify_Waiting_Item, 0, 4, alloc)
	}
	append(&g_notify_waiting, Notify_Waiting_Item{
		title     = opts.title != "" ? strings.clone(opts.title, alloc) : "",
		body      = opts.body != "" ? strings.clone(opts.body, alloc) : "",
		kind      = opts.kind,
		silent    = opts.silent,
		on_click  = opts.on_click,
		user_data = opts.user_data,
	})
	first := len(g_notify_waiting) == 1
	if first {
		g_notify_auth_block = Notify_Block_Literal{
			isa        = &_NSConcreteGlobalBlock,
			flags      = 1 << 28, // BLOCK_IS_GLOBAL
			invoke     = rawptr(notify_auth_completion_block),
			descriptor = &g_notify_block_desc,
		}
	}
	sync.mutex_unlock(&g_notify_mu)

	if first {
		// UNAuthorizationOptionBadge (1<<0) | Sound (1<<1) | Alert (1<<2)
		_ = intrinsics.objc_send(
			rawptr,
			(^NSF.Object)(center),
			"requestAuthorizationWithOptions:completionHandler:",
			c.ulong((1 << 0) | (1 << 1) | (1 << 2)),
			rawptr(&g_notify_auth_block),
		)
	}
	return true
}
