package mac

import "base:runtime"
import "core:strings"

import NS "vendor:darwin/AppKit"

// M7: NSPasteboard bridge for text_input copy/cut/paste. The core owns the
// clipboard contract: get allocates with the caller's allocator (core deletes),
// set copies synchronously.

clipboard_get :: proc(user_data: rawptr, allocator: runtime.Allocator) -> string {
	pb := NS.Pasteboard.generalPasteboard()
	if pb == nil {
		return ""
	}
	s := pb->stringForType(NS.PasteboardTypeString)
	if s == nil {
		return ""
	}
	return strings.clone(s->odinString(), allocator)
}

clipboard_set :: proc(user_data: rawptr, text: string) -> bool {
	pb := NS.Pasteboard.generalPasteboard()
	if pb == nil {
		return false
	}
	pb->clearContents()
	str := NS.String.alloc()->initWithOdinString(text)
	defer str->release()
	return pb->setString(str, NS.PasteboardTypeString)
}
