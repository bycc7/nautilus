package odui_base

// Shared low-level input types. §2.3 declares these inside core/types.odin;
// they live here because the platform pump (a lower layer) must fill
// Frame_Input_State without importing core, and a second definition would
// drift. core/types.odin re-exports them under the spec's names.

Box_ID :: distinct u64

Mouse_Button :: enum u8 { Left, Right, Middle, Forward, Back }

Key_Mod :: enum u8 { Ctrl, Shift, Alt, Super }
Key_Mods :: distinct bit_set[Key_Mod; u8]

Key_Chord :: struct {
	vk_code: u16,
	mods:    Key_Mods,
	repeat:  bool,
}

Mouse_Button_Event :: struct {
	pos:    [2]f32, // physical pixels at the time of the event
	button: Mouse_Button,
	down:   bool,
	mods:   Key_Mods,
}

Click_Result :: struct { id: Box_ID, button: Mouse_Button, click_count: u8 }

INPUT_TEXT_CAP :: 128
INPUT_MOUSE_EVENT_CAP :: 32
INPUT_CLICK_CAP :: 16
INPUT_KEY_CAP :: 16

// §2.3 file drops: a bounded, window-owned store. The platform pump appends
// paths here; the frame start copies them into the core Window before any UI
// runs, so every `names` view points at bytes that outlive the frame (never at
// a pasteboard array or a temporary UTF-16 buffer).
DROPPED_FILE_CAP :: 16
DROPPED_PATH_CAP :: 1024

Dropped_Files :: struct {
	paths:          [DROPPED_FILE_CAP][DROPPED_PATH_CAP]u8,
	lens:           [DROPPED_FILE_CAP]int,
	names:          [DROPPED_FILE_CAP]string, // views into paths; refreshed by dropped_files_publish
	count:          int,
	overflow:       int,     // paths refused this frame (count/path cap), never silent
	drag_over:      bool,    // a file drag is over the window right now
	drag_pos_px:    [2]f32,  // client physical-pixel coords of live file drag or drop
	drag_pos_valid: bool,    // true when drag_pos_px came from the platform drop target
}

// dropped_file_add copies one UTF-8 path into the bounded store. An empty,
// over-cap or overlong path is refused and counted in `overflow`; truncating a
// path would hand the app a different file, so it is never done.
dropped_file_add :: proc(d: ^Dropped_Files, path: string) -> bool {
	if len(path) == 0 || len(path) > DROPPED_PATH_CAP || d.count >= DROPPED_FILE_CAP {
		d.overflow += 1
		return false
	}
	n := len(path)
	copy(d.paths[d.count][:n], path)
	d.lens[d.count] = n
	d.names[d.count] = string(d.paths[d.count][:n])
	d.count += 1
	return true
}

// dropped_files_publish rebuilds the string views from the store's own bytes.
// Call it after copying paths in; a struct copy from another window otherwise
// leaves `names` pointing at the source store.
dropped_files_publish :: proc(d: ^Dropped_Files) {
	n := clamp(d.count, 0, DROPPED_FILE_CAP)
	d.count = n
	for i in 0 ..< n {
		path_len := clamp(d.lens[i], 0, DROPPED_PATH_CAP)
		d.lens[i] = path_len
		d.names[i] = string(d.paths[i][:path_len])
	}
}

// dropped_files_clear ends the one-frame publish of dropped paths. The drag
// flag is deliberately kept: it describes the live drag, not the drop event.
dropped_files_clear :: proc(d: ^Dropped_Files) {
	d.count = 0
	d.overflow = 0
	if !d.drag_over {
		d.drag_pos_valid = false
	}
}

// dropped_files_reset clears every field, including the live drag flag.
dropped_files_reset :: proc(d: ^Dropped_Files) {
	d^ = {}
}

Frame_Input_State :: struct {
	mouse_pos:           [2]f32,
	mouse_pos_valid:     bool, // Ruling: needed to distinguish "no motion yet" from (0,0)
	mouse_delta:         [2]f32,
	scroll_delta:        [2]f32,
	buttons_down:        bit_set[Mouse_Button; u8],
	mouse_events:        [INPUT_MOUSE_EVENT_CAP]Mouse_Button_Event,
	mouse_event_count:   int,
	mouse_event_dropped: int,
	clicks:              [INPUT_CLICK_CAP]Click_Result,
	click_count:         int,
	key_chords:          [INPUT_KEY_CAP]Key_Chord,
	key_count:           int,
	text_inline:         [INPUT_TEXT_CAP]u8,
	text_len:            int,
	text_utf8:           string,
	ime_inline:          [INPUT_TEXT_CAP]u8,
	ime_len:             int,
	ime_comp_utf8:       string,
	consumed:            bool,
}

// input_mouse_event appends a button event in arrival order. Down/up events are
// never dropped: when the ring is full the overflow counter rises and the event
// is dropped loudly (§2.3 mouse_event_dropped).
input_mouse_event :: proc(st: ^Frame_Input_State, ev: Mouse_Button_Event) {
	st.mouse_pos = ev.pos
	st.mouse_pos_valid = true
	if st.mouse_event_count >= len(st.mouse_events) {
		st.mouse_event_dropped += 1
		return
	}
	st.mouse_events[st.mouse_event_count] = ev
	st.mouse_event_count += 1
	if ev.down {
		st.buttons_down += {ev.button}
	} else {
		st.buttons_down -= {ev.button}
	}
}

// input_mouse_move merges motion: only the last position is kept (§2.3), so a
// stalled frame never floods the event array.
input_mouse_move :: proc(st: ^Frame_Input_State, pos: [2]f32) {
	if st.mouse_pos_valid {
		st.mouse_delta += pos - st.mouse_pos
	}
	st.mouse_pos = pos
	st.mouse_pos_valid = true
}

input_scroll :: proc(st: ^Frame_Input_State, delta: [2]f32) {
	st.scroll_delta += delta
}

// input_key_chord appends a chord; the array is capped at 16 per frame with
// overflow silently merged into repeats (§2.3).
input_key_chord :: proc(st: ^Frame_Input_State, chord: Key_Chord) {
	if st.key_count >= len(st.key_chords) {
		return
	}
	st.key_chords[st.key_count] = chord
	st.key_count += 1
}

// input_text appends UTF-8 text to the inline buffer, saturating loudly at the
// cap (the platform layer moves overflow into the frame arena at frame start,
// §2.1.3, so this is the last resort).
input_text :: proc(st: ^Frame_Input_State, utf8: string) {
	room := len(st.text_inline) - st.text_len
	if room <= 0 {
		return
	}
	n := min(room, len(utf8))
	copy(st.text_inline[st.text_len:], utf8[:n])
	st.text_len += n
}

// input_reset_frame clears per-frame accumulation but keeps the inline buffers
// intact so text_utf8 stays valid until the core copies it.
input_reset_frame :: proc(st: ^Frame_Input_State) {
	st.mouse_delta = {}
	st.scroll_delta = {}
	st.mouse_event_count = 0
	st.mouse_event_dropped = 0
	st.click_count = 0
	st.key_count = 0
	st.text_len = 0
	st.ime_len = 0
	st.consumed = false
}
