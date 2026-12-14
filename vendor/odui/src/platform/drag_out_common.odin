package odui_platform

import "base:runtime"
import "core:strings"
import "core:unicode/utf16"

Drag_Out_Op :: enum u8 {
	Copy,
	Move,
}

Drag_Out_Ops :: bit_set[Drag_Out_Op; u8]

Drag_Out_Result :: struct {
	started:  bool,
	accepted: bool,
	ops:      Drag_Out_Ops,
}

Drag_Out_Done_Proc :: #type proc(user_data: rawptr, res: Drag_Out_Result)

Drag_Out_Native_Request :: struct {
	paths:     []string,
	text:      string,
	ops:       Drag_Out_Ops,
	on_done:   Drag_Out_Done_Proc,
	user_data: rawptr,
}

Drag_Out_Pending :: struct {
	active:    bool,
	paths:     [dynamic]string, // cloned with runtime.default_allocator()
	text:      string,          // cloned with runtime.default_allocator()
	ops:       Drag_Out_Ops,
	on_done:   Drag_Out_Done_Proc,
	user_data: rawptr,
}

drag_out_normalize_ops :: proc(ops: Drag_Out_Ops) -> Drag_Out_Ops {
	if ops == {} {
		return {.Copy}
	}
	return ops
}

drag_out_pending_queue :: proc(p: ^Drag_Out_Pending, req: Drag_Out_Native_Request) -> bool {
	if p == nil {
		return false
	}
	if p.active {
		return true
	}

	non_empty := 0
	for path in req.paths {
		if path != "" {
			non_empty += 1
		}
	}

	alloc := runtime.default_allocator()
	if non_empty > 0 {
		p.paths = make([dynamic]string, 0, non_empty, alloc)
		for path in req.paths {
			if path != "" {
				append(&p.paths, strings.clone(path, alloc))
			}
		}
	} else if req.text != "" {
		p.text = strings.clone(req.text, alloc)
	} else {
		return false
	}

	p.ops = drag_out_normalize_ops(req.ops)
	p.on_done = req.on_done
	p.user_data = req.user_data
	p.active = true
	return true
}

drag_out_pending_clear :: proc(p: ^Drag_Out_Pending) {
	if p == nil {
		return
	}
	alloc := runtime.default_allocator()
	for s in p.paths {
		if s != "" {
			delete(s, alloc)
		}
	}
	delete(p.paths)
	if p.text != "" {
		delete(p.text, alloc)
	}
	p^ = {}
}

@(private = "file")
append_u16_le :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v & 0xFF), u8((v >> 8) & 0xFF))
}

@(private = "file")
append_utf8_as_utf16le :: proc(buf: ^[dynamic]u8, s: string) {
	if s == "" {
		return
	}
	tmp := make([]u16, len(s), context.temp_allocator)
	n := utf16.encode_string(tmp, s)
	for i in 0 ..< n {
		append_u16_le(buf, tmp[i])
	}
}

drag_out_build_dropfiles_utf16 :: proc(paths: []string, allocator := context.allocator) -> []u8 {
	non_empty := 0
	total_bytes := 20 + 2 // 20-byte DROPFILES header + final NUL
	for path in paths {
		if path != "" {
			non_empty += 1
			total_bytes += len(path)*2 + 2
		}
	}
	if non_empty == 0 {
		return nil
	}

	buf := make([dynamic]u8, 20, total_bytes, allocator)
	// DROPFILES: pFiles = 20 (u32 LE at [0:4]), fWide = 1 (u32 LE at [16:20])
	buf[0] = 20
	buf[16] = 1

	for path in paths {
		if path == "" {
			continue
		}
		append_utf8_as_utf16le(&buf, path)
		append_u16_le(&buf, 0)
	}
	append_u16_le(&buf, 0)
	return buf[:]
}

drag_out_normalize_crlf_utf16 :: proc(text: string, allocator := context.allocator) -> []u8 {
	norm := make([dynamic]u8, 0, len(text) + 16, context.temp_allocator)
	for i := 0; i < len(text); i += 1 {
		b := text[i]
		if b == '\r' {
			append(&norm, '\r', '\n')
			if i+1 < len(text) && text[i+1] == '\n' {
				i += 1
			}
		} else if b == '\n' {
			append(&norm, '\r', '\n')
		} else {
			append(&norm, b)
		}
	}

	buf := make([dynamic]u8, 0, len(norm)*2 + 2, allocator)
	append_utf8_as_utf16le(&buf, string(norm[:]))
	append_u16_le(&buf, 0)
	return buf[:]
}
