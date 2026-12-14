#+build !darwin
#+build !windows
package odui_shape

// Platforms without a native text backend always fall back to stb.
native_backend_available :: proc(kind: Text_Backend_Kind) -> bool {
	return false
}
native_shape_run :: proc(fs: ^Font_System, text: string, style: Shape_Style, size_px: f32) -> (^Shaped_Run, bool) {
	return nil, false
}

native_metrics_for :: proc(style: Shape_Style, size_px: f32) -> (ascent, line_height: f32, ok: bool) {
	return 0, 0, false
}

native_font_for_descriptor :: proc(fs: ^Font_System, name: string, descriptor: rawptr, size_px: f32) -> u16 {
	return 0
}

native_font_covers :: proc(f: ^Font, cp: rune) -> bool {
	return false
}

native_font_release :: proc(f: ^Font) {
}

native_ascii_destroy :: proc(fs: ^Font_System) {
}
