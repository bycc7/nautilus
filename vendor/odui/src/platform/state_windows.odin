package odui_platform

import win "core:sys/windows"

import odui_base "odui:base"

// OS-neutral platform contract (§8 T1.2/T1.3), Windows flavour: the window
// options/state the app loop drives, and the three-state pump result. The
// portable fields are duplicated verbatim in state_darwin.odin — keep the two
// in sync (field semantics are part of the frozen platform contract).

Window_Options :: struct {
	title:         string,
	width_dip:     i32,
	height_dip:    i32,
	min_width_dip: i32,
	min_height_dip: i32,
	resizable:     bool,
	csd:           bool, // client-side decoration (no OS caption, Snap Layouts kept)
}

Window_State :: struct {
	hwnd:             win.HWND,
	hinstance:        win.HINSTANCE,
	dpi:              u32,
	dpi_scale:        f32,
	physical_size:    [2]i32,
	min_width_dip:  i32,
	min_height_dip: i32,
	csd:            bool,
	pending_input:    odui_base.Frame_Input_State,
	should_close:     bool,
	resized:          bool,
	dpi_changed:      bool,
	keep_alive_tick:  bool, // §8 T1.3: a 1ms keep-alive timer fired this pump
	// IME: composition caret in physical client pixels.
	ime_caret:        [2]i32,
	ime_active:       bool,
	// §2.1.3/§6: staging for text that overflows the 128-byte inline buffer.
	// The frame start copies it into the frame arena (never silently truncated).
	long_text:        [dynamic]u8,
	// §2.3: bounded file-drop staging owned by this window. The app copies it
	// into the core Window before render, then clears count (drag_over lives
	// until Win32 drag messages say otherwise) so a drop is published exactly
	// one frame. WM_DROPFILES reports a complete drop, not a hover.
	dropped_files:    odui_base.Dropped_Files,
	// suppress the WM_CHAR that follows a committed IME result (§6).
	suppress_char:    bool,
	last_mouse:       [2]f32,
	dragging:         bool,
	high_surrogate:   u16, // pending UTF-16 high surrogate from WM_CHAR
	drag_out_pending: Drag_Out_Pending,
}

// ---------------------------------------------------------------- pump

Pump_Result :: enum u8 {
	Idle,      // no messages, nothing pending
	Messages,  // at least one message dispatched
	Wake,      // a wake-queue event fired
	ShouldQuit,
}
