package win32

import "base:runtime"
import win "core:sys/windows"

// M7: Win32 clipboard bridge for text_input copy/cut/paste. The core owns the
// contract: get allocates with the caller's allocator (core deletes), set
// copies synchronously.

clipboard_get :: proc(user_data: rawptr, allocator: runtime.Allocator) -> string {
	if !win.OpenClipboard(nil) {
		return ""
	}
	defer win.CloseClipboard()
	h := win.GetClipboardData(win.CF_UNICODETEXT)
	if h == nil {
		return ""
	}
	p := win.GlobalLock(win.HGLOBAL(h))
	if p == nil {
		return ""
	}
	defer win.GlobalUnlock(win.HGLOBAL(h))
	bytes := win.GlobalSize(win.LPVOID(h))
	n := int(bytes / size_of(u16))
	if n <= 0 {
		return ""
	}
	src := ([^]u16)(p)[:n]
	out, _ := win.utf16_to_utf8_alloc(src, allocator)
	return out
}

clipboard_set :: proc(user_data: rawptr, text: string) -> bool {
	if !win.OpenClipboard(nil) {
		return false
	}
	defer win.CloseClipboard()
	_ = win.EmptyClipboard()
	if len(text) == 0 {
		return true
	}
	data := win.utf8_to_utf16_alloc(text, context.temp_allocator)
	if data == nil {
		return false
	}
	bytes := len(data) * size_of(u16)
	mem := win.GlobalAlloc(win.GMEM_MOVEABLE, uint(bytes))
	if mem == nil {
		return false
	}
	dst := win.GlobalLock(win.HGLOBAL(mem))
	if dst == nil {
		_ = win.GlobalFree(mem)
		return false
	}
	copy(([^]u16)(dst)[:len(data)], data)
	_ = win.GlobalUnlock(win.HGLOBAL(mem))
	if win.SetClipboardData(win.CF_UNICODETEXT, win.HANDLE(mem)) == nil {
		_ = win.GlobalFree(mem)
		return false
	}
	return true
}
