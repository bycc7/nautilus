package mac

import "base:runtime"
import "core:c"
import "core:sync"

import NSF  "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import NS   "vendor:darwin/AppKit"

import odui_platform "odui:platform"

@(private = "file")
DRAG_OP_NONE :: c.ulong(0)
@(private = "file")
DRAG_OP_COPY :: c.ulong(1)
@(private = "file")
DRAG_OP_MOVE :: c.ulong(16)

@(private = "file")
Drag_Source_Entry :: struct {
	ops:       odui_platform.Drag_Out_Ops,
	on_done:   odui_platform.Drag_Out_Done_Proc,
	user_data: rawptr,
}

@(private = "file")
g_drag_sources_mu: sync.Mutex
@(private = "file")
g_drag_sources: map[ObjC.id]Drag_Source_Entry
@(private = "file")
g_drag_source_cls: ObjC.Class

@(private = "file")
mac_drag_source_operation_mask :: proc "c" (
	self: ObjC.id,
	cmd: ObjC.SEL,
	session: ObjC.id,
	ctx: NSF.Integer,
) -> c.ulong {
	context = runtime.default_context()
	sync.mutex_lock(&g_drag_sources_mu)
	entry, ok := g_drag_sources[self]
	sync.mutex_unlock(&g_drag_sources_mu)
	if !ok {
		return DRAG_OP_COPY
	}
	mask := DRAG_OP_NONE
	if .Copy in entry.ops {
		mask |= DRAG_OP_COPY
	}
	if .Move in entry.ops {
		mask |= DRAG_OP_MOVE
	}
	if mask == DRAG_OP_NONE {
		mask = DRAG_OP_COPY
	}
	return mask
}

@(private = "file")
mac_drag_session_ended :: proc "c" (
	self: ObjC.id,
	cmd: ObjC.SEL,
	session: ObjC.id,
	screen_point: NS.Point,
	op: c.ulong,
) {
	context = runtime.default_context()
	sync.mutex_lock(&g_drag_sources_mu)
	entry, ok := g_drag_sources[self]
	if ok {
		delete_key(&g_drag_sources, self)
	}
	sync.mutex_unlock(&g_drag_sources_mu)

	// AppKit still holds `self` until this callback returns; autorelease
	// rather than release synchronously.
	if self != nil {
		((^NSF.Object)(self))->autorelease()
	}

	if !ok || entry.on_done == nil {
		return
	}
	res := odui_platform.Drag_Out_Result{
		started = true,
	}
	if (op & DRAG_OP_COPY) != 0 {
		res.ops += {.Copy}
	}
	if (op & DRAG_OP_MOVE) != 0 {
		res.ops += {.Move}
	}
	res.accepted = res.ops != {}
	entry.on_done(entry.user_data, res)
}

@(private = "file")
ensure_drag_source_class_locked :: proc() -> ObjC.Class {
	if g_drag_source_cls != nil {
		return g_drag_source_cls
	}
	if existing := ObjC.objc_lookUpClass("ODUIDragSource"); existing != nil {
		g_drag_source_cls = existing
		return existing
	}
	super := ObjC.objc_getClass("NSObject")
	cls := ObjC.objc_allocateClassPair(super, "ODUIDragSource", 0)
	if cls == nil {
		return nil
	}
	_ = ObjC.class_addMethod(
		cls,
		ObjC.sel_registerName("draggingSession:sourceOperationMaskForDraggingContext:"),
		ObjC.IMP(mac_drag_source_operation_mask),
		"Q@:@q",
	)
	_ = ObjC.class_addMethod(
		cls,
		ObjC.sel_registerName("draggingSession:endedAtPoint:operation:"),
		ObjC.IMP(mac_drag_session_ended),
		"v@:@{CGPoint=dd}Q",
	)
	ObjC.objc_registerClassPair(cls)
	g_drag_source_cls = cls
	return cls
}

@(private = "file")
drag_out_create_source :: proc(
	ops: odui_platform.Drag_Out_Ops,
	on_done: odui_platform.Drag_Out_Done_Proc,
	user_data: rawptr,
) -> ObjC.id {
	sync.mutex_lock(&g_drag_sources_mu)
	cls := ensure_drag_source_class_locked()
	sync.mutex_unlock(&g_drag_sources_mu)
	if cls == nil {
		return nil
	}
	obj := ObjC.class_createInstance(cls, 0)
	if obj == nil {
		return nil
	}
	inst := ((^NSF.Object)(obj))->init()
	if inst == nil {
		return nil
	}
	src := ObjC.id(inst)
	sync.mutex_lock(&g_drag_sources_mu)
	if g_drag_sources.allocator.procedure == nil {
		g_drag_sources = make(map[ObjC.id]Drag_Source_Entry, 16, runtime.default_allocator())
	}
	g_drag_sources[src] = Drag_Source_Entry{
		ops       = odui_platform.drag_out_normalize_ops(ops),
		on_done   = on_done,
		user_data = user_data,
	}
	sync.mutex_unlock(&g_drag_sources_mu)
	return src
}

drag_out_create_source_for_test :: proc(
	ops: odui_platform.Drag_Out_Ops,
	on_done: odui_platform.Drag_Out_Done_Proc,
	user_data: rawptr,
) -> ObjC.id {
	return drag_out_create_source(ops, on_done, user_data)
}

is_own_drag_source :: proc(src: ObjC.id) -> bool {
	if src == nil {
		return false
	}
	sync.mutex_lock(&g_drag_sources_mu)
	found := src in g_drag_sources
	sync.mutex_unlock(&g_drag_sources_mu)
	return found
}

drag_out_queue :: proc(st: ^Window_State, req: odui_platform.Drag_Out_Native_Request) -> bool {
	if st == nil {
		return false
	}
	return odui_platform.drag_out_pending_queue(&st.drag_out_pending, req)
}

drag_out_pump :: proc(st: ^Window_State) {
	if st == nil || !st.drag_out_pending.active {
		return
	}
	pending := st.drag_out_pending
	st.drag_out_pending = {}
	defer odui_platform.drag_out_pending_clear(&pending)

	if st.ns_view == nil || st.last_mouse_down == nil {
		if pending.on_done != nil {
			pending.on_done(pending.user_data, {started = false})
		}
		return
	}

	NS.scoped_autoreleasepool()

	view := (^NS.View)(st.ns_view)
	ev := (^NS.Event)(st.last_mouse_down)
	pt := ev->locationInWindow()

	cap := max(len(pending.paths), 1)
	items := NSF.MutableArray.alloc()->initWithCapacity(NSF.UInteger(cap))
	if items == nil {
		if pending.on_done != nil {
			pending.on_done(pending.user_data, {started = false})
		}
		return
	}
	defer items->release()

	fallback_img := NS.Image.imageNamed(NS.AT("NSMultipleDocuments"))

	if len(pending.paths) > 0 {
		ws := NS.Workspace.sharedWorkspace()
		for p, i in pending.paths {
			p_ns := NSF.String.alloc()->initWithOdinString(p)
			if p_ns == nil {
				continue
			}
			defer p_ns->release()

			url := NSF.URL.fileURLWithPath(p_ns)
			if url == nil {
				continue
			}
			item := NS.DraggingItem.alloc()->initWithPasteboardWriter((^NS.PasteboardWriting)(url))
			if item == nil {
				continue
			}
			defer item->release()

			img: ^NS.Image
			if ws != nil {
				img = ws->iconForFile(p_ns)
			}
			if img == nil {
				img = fallback_img
			}
			frame := NS.Rect{
				origin = {pt.x - 16 + f64(i)*4, pt.y - 16 - f64(i)*4},
				size   = {32, 32},
			}
			item->setDraggingFrame(frame, NS.id(img))
			items->addObject(NSF.id(item))
		}
	} else if pending.text != "" {
		txt_ns := NSF.String.alloc()->initWithOdinString(pending.text)
		if txt_ns != nil {
			defer txt_ns->release()
			item := NS.DraggingItem.alloc()->initWithPasteboardWriter((^NS.PasteboardWriting)(txt_ns))
			if item != nil {
				defer item->release()
				frame := NS.Rect{
					origin = {pt.x - 16, pt.y - 16},
					size   = {32, 32},
				}
				item->setDraggingFrame(frame, NS.id(fallback_img))
				items->addObject(NSF.id(item))
			}
		}
	}

	if items->count() == 0 {
		if pending.on_done != nil {
			pending.on_done(pending.user_data, {started = false})
		}
		return
	}

	src := drag_out_create_source(pending.ops, pending.on_done, pending.user_data)
	if src == nil {
		if pending.on_done != nil {
			pending.on_done(pending.user_data, {started = false})
		}
		return
	}

	session := view->beginDraggingSessionWithItems(
		(^NSF.Array)(items),
		ev,
		(^NS.DraggingSource)(src),
	)
	if session == nil {
		sync.mutex_lock(&g_drag_sources_mu)
		delete_key(&g_drag_sources, src)
		sync.mutex_unlock(&g_drag_sources_mu)
		((^NSF.Object)(src))->release()
		if pending.on_done != nil {
			pending.on_done(pending.user_data, {started = false})
		}
		return
	}
	session->setAnimatesToStartingPositionsOnCancelOrFail(true)
}
