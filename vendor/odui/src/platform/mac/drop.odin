package mac

// §2.3 file drops on macOS: ODUIView is the NSDraggingDestination for Finder
// and file-manager drags. AppKit hands us NSString paths from the pasteboard;
// they are copied immediately into Window_State.dropped_files (bounded, no
// heap), because pasteboard objects are autoreleased and die with the event.
//
// drag_over is the live hover answer; a completed drop clears it. The app
// publishes the staging store into the core Window before the next frame.

import "base:runtime"
import "core:c"

import NSF "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import NS "vendor:darwin/AppKit"

import odui_base "odui:base"
import odui_platform "odui:platform"

// NSDragOperationCopy. A file drag is copied, never moved: the app never
// deletes the source file.
DRAG_OPERATION_COPY :: c.ulong(1)

@(private)
drop_register_types :: proc(view: ^NS.View) {
	if view == nil {
		return
	}
	types := [2]NS.id{
		NS.id(NS.FilenamesPboardType),
		NS.id(NS.PasteboardTypeFileURL),
	}
	arr := NS.Array.arrayWithObjects_count(&types[0], NS.UInteger(len(types)))
	if arr != nil {
		view->registerForDraggedTypes(arr)
	}
}

@(private)
drop_add_path :: proc(st: ^odui_platform.Window_State, path: string) {
	if st == nil || len(path) == 0 {
		return
	}
	// dropped_file_add copies into window-owned storage, so the autoreleased
	// NSString backing `path` may die as soon as this returns.
	_ = odui_base.dropped_file_add(&st.dropped_files, path)
}

@(private)
drop_read_file_urls :: proc(st: ^odui_platform.Window_State, pb: ^NS.Pasteboard) {
	url_cls := ObjC.objc_getClass("NSURL")
	if url_cls == nil {
		return
	}
	classes := [1]NS.id{NS.id(url_cls)}
	vals := [1]NS.id{NS.id(NSF.Number_numberWithBool(true))}
	keys := [1]^NSF.Copying{(^NSF.Copying)(NS.PasteboardURLReadingFileURLsOnlyKey)}
	opts := NSF.Dictionary.dictionaryWithObjects_forKeys_count(&vals[0], &keys[0], 1)
	if opts == nil {
		return
	}
	arr := NS.Pasteboard_readObjectsForClasses(
		pb,
		NSF.Array.arrayWithObjects_count(&classes[0], 1),
		opts,
	)
	if arr == nil {
		return
	}
	n := int(NSF.Array_count(arr))
	for i in 0 ..< n {
		u := (^NSF.URL)(NSF.Array_objectAtIndex(arr, NSF.UInteger(i)))
		if u == nil {
			continue
		}
		file := NSF.URL_filePathURL(u)
		if file == nil {
			continue
		}
		p := NSF.URL_path(file)
		if p != nil {
			drop_add_path(st, NSF.String_odinString(p))
		}
	}
}

@(private)
drop_read_legacy_names :: proc(st: ^odui_platform.Window_State, pb: ^NS.Pasteboard) {
	// NSFilenamesPboardType is deprecated for writing but Finder still supplies
	// it; it is the fallback when the file-URL read returns nothing.
	plist := NS.Pasteboard_propertyListForType(pb, NS.FilenamesPboardType)
	if plist == nil {
		return
	}
	arr := (^NSF.Array)(plist)
	n := int(NSF.Array_count(arr))
	for i in 0 ..< n {
		obj := NSF.Array_objectAtIndex(arr, NSF.UInteger(i))
		if obj != nil {
			drop_add_path(st, NSF.String_odinString((^NSF.String)(obj)))
		}
	}
}

@(private)
drop_collect :: proc(st: ^odui_platform.Window_State, info: ^NS.DraggingInfo) -> int {
	if st == nil || info == nil {
		return 0
	}
	pb := NS.DraggingInfo_draggingPasteboard(info)
	if pb == nil {
		return 0
	}
	before := st.dropped_files.count
	drop_read_file_urls(st, pb)
	if st.dropped_files.count == before {
		drop_read_legacy_names(st, pb)
	}
	return st.dropped_files.count - before
}

// ---------------------------------------------------------------- destination

@(private)
mac_drop_entered :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) -> c.ulong {
	context = runtime.default_context()
	if info != nil && is_own_drag_source(NS.DraggingInfo_draggingSource((^NS.DraggingInfo)(info))) {
		return 0
	}
	st := _ime_state(self)
	if st == nil {
		return 0
	}
	st.dropped_files.drag_over = true
	return DRAG_OPERATION_COPY
}

@(private)
mac_drop_updated :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) -> c.ulong {
	context = runtime.default_context()
	if info != nil && is_own_drag_source(NS.DraggingInfo_draggingSource((^NS.DraggingInfo)(info))) {
		return 0
	}
	st := _ime_state(self)
	if st == nil {
		return 0
	}
	st.dropped_files.drag_over = true
	return DRAG_OPERATION_COPY
}

@(private)
mac_drop_exited :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) {
	context = runtime.default_context()
	if st := _ime_state(self); st != nil {
		st.dropped_files.drag_over = false
	}
}

@(private)
mac_drop_prepare :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) -> bool {
	context = runtime.default_context()
	return _ime_state(self) != nil
}

@(private)
mac_drop_perform :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) -> bool {
	context = runtime.default_context()
	if info != nil && is_own_drag_source(NS.DraggingInfo_draggingSource((^NS.DraggingInfo)(info))) {
		return false
	}
	st := _ime_state(self)
	if st == nil {
		return false
	}
	// A new drop replaces the previous published batch; paths that overflow
	// the cap are counted in overflow, never silently dropped.
	odui_base.dropped_files_clear(&st.dropped_files)
	n := drop_collect(st, (^NS.DraggingInfo)(info))
	st.dropped_files.drag_over = false
	return n > 0
}

@(private)
mac_drop_conclude :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) {
	context = runtime.default_context()
	if st := _ime_state(self); st != nil {
		st.dropped_files.drag_over = false
	}
}

@(private)
mac_drop_ended :: proc "c" (self: ObjC.id, cmd: ObjC.SEL, info: ObjC.id) {
	context = runtime.default_context()
	if st := _ime_state(self); st != nil {
		st.dropped_files.drag_over = false
	}
}
