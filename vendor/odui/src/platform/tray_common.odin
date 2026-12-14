package odui_platform

Tray_Handle :: distinct rawptr
Tray_Click_Proc :: #type proc(user_data: rawptr, right_click: bool)
Tray_Menu_Proc :: #type proc(user_data: rawptr, item_id: int)
Notify_Click_Proc :: #type proc(user_data: rawptr)

Tray_Menu_Item :: struct {
	id:        int,
	title:     string,
	enabled:   bool,
	checked:   bool,
	separator: bool,
}

Tray_Native_Options :: struct {
	title:     string,
	tooltip:   string,
	icon_rgba: []u8,
	icon_w:    int,
	icon_h:    int,
	template:  bool,
	on_click:  Tray_Click_Proc,
	on_menu:   Tray_Menu_Proc,
	user_data: rawptr,
}

Notify_Kind :: enum u8 {
	Info,
	Warning,
	Error,
}

Notify_Native_Options :: struct {
	title:     string,
	body:      string,
	kind:      Notify_Kind,
	silent:    bool,
	tray:      Tray_Handle,
	on_click:  Notify_Click_Proc,
	user_data: rawptr,
}

// tray_rgba_valid checks that w, h > 0 and len(rgba) >= w * h * 4 without overflow.
tray_rgba_valid :: proc(rgba: []u8, w, h: int) -> bool {
	if w <= 0 || h <= 0 {
		return false
	}
	if w > max(int)/4/h {
		return false
	}
	return len(rgba) >= w*h*4
}

// tray_rgba_to_bgra_and_mask converts straight-alpha RGBA8 pixels to Win32
// 32bpp BGRA xor bits and a DWORD-aligned 1bpp AND mask (bit=1 when alpha==0).
// When whiten is true, RGB channels are forced to 255 while keeping alpha.
tray_rgba_to_bgra_and_mask :: proc(
	rgba: []u8,
	w, h: int,
	whiten: bool,
	allocator := context.allocator,
) -> (bgra: []u8, and_mask: []u8, ok: bool) {
	if !tray_rgba_valid(rgba, w, h) {
		return nil, nil, false
	}

	pixel_bytes := w * h * 4
	row_stride := ((w + 31) / 32) * 4
	mask_bytes := row_stride * h

	bgra = make([]u8, pixel_bytes, allocator)
	and_mask = make([]u8, mask_bytes, allocator)

	for y in 0 ..< h {
		row_mask_off := y * row_stride
		for x in 0 ..< w {
			idx := (y*w + x) * 4
			r := rgba[idx + 0]
			g := rgba[idx + 1]
			b := rgba[idx + 2]
			a := rgba[idx + 3]
			if whiten {
				r = 255
				g = 255
				b = 255
			}
			bgra[idx + 0] = b
			bgra[idx + 1] = g
			bgra[idx + 2] = r
			bgra[idx + 3] = a
			if a == 0 {
				and_mask[row_mask_off + (x >> 3)] |= u8(1 << u32(7 - (x & 7)))
			}
		}
	}
	return bgra, and_mask, true
}

// tray_is_secondary_click returns true for right-click or Control+left-click.
tray_is_secondary_click :: proc(is_right_up, is_left_up, ctrl_down: bool) -> bool {
	return is_right_up || (is_left_up && ctrl_down)
}
