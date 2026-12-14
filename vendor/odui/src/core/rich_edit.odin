package odui_core

// §22 (M16): rich_edit — a styled text *area* with markdown shorthand.
//
// WHAT IT IS
//
// A multiline text field over a caller-owned byte buffer plus inline and block
// formatting commands that write markdown markers into the buffer:
//
//	Ctrl+B        -> Bold   (**text**)
//	Ctrl+I        -> Italic (*text*)
//	Shift+Ctrl+X  -> Strike (~~text~~)
//	Ctrl+`        -> Code   (`text`)
//	Opt+Ctrl+1..3 -> Heading (# text); Cmd is Ctrl on macOS
//	Shift+Ctrl+7  -> Bullet list (- text)
//	Shift+Ctrl+8  -> Ordered list (1. text)
//	Shift+Ctrl+L  -> Task list (- [ ] text)
//
// The same operations are available programmatically through
// Rich_Format_Request / rich_edit_apply_format, and `Rich_Edit_Options.format`
// applies one to the field's current selection (the gallery toolbar uses this).
//
// The markers are ordinary bytes in the buffer. Nothing is parsed or shaped
// differently: the field displays the literal text, so "**hello**" reads as
// "**hello**". This is a plain-text area with an editing affordance, not a
// markdown renderer and not a layout engine.
//
// WHAT CORE PROVIDED, AND WHY THIS BUILD ITSELF
//
// Core ships only the single-line `text_input` (widgets.odin). Its box is
// hard-fixed to 22 DIP, it never sets .Wrap_Text, and it has no Enter / vertical
// navigation / undo. There is no core `text_area`; the multiline field the ui
// facade wraps (src/ui/controls.odin `text_area_buf`) is implemented *in the ui
// layer*, on top of the same primitives used here. So rich_edit composes the
// area itself from the pieces core does provide, exactly as that facade does:
//
//	push_scroll(.Vertical, fixed width x height_dip, no scrollbar)
//	    one .Wrap_Text editable box (push_box + Cached_Box_State micro-state)
//
// The viewport is sized to `height_dip`; the field fills it. The field is a
// fixed-height wrapped box, so the viewport currently only clips overflow: the
// wheel does not move the field's own content. See the missing list below.
//
// WHAT IS MISSING (deliberate)
//
//   - No inline run styling while typing: the markers stay visible bytes. A
//     real editor would hide them and paint bold/italic/code glyph runs. A
//     styled markdown preview (odui:markdown) is the supported way to show the
//     result; this field stays a literal-text editor.
//   - No markdown rendering inside the field: no headings, lists, links,
//     images, tables or code fences are painted specially. Formatting commands
//     only write the markers a renderer understands.
//   - Underline is not a markdown construct, so there is no underline command.
//     Alignment is likewise left to the renderer rather than stored here.
//   - No vertical scrolling of the field's content: the field's height is
//     fixed, so long documents are clipped at `height_dip` (the scroll viewport
//     exists for clipping and wheel ownership only).
//   - Undo is the window's 16-snapshot Field_Undo ring, one snapshot per edited
//     frame. There is no typing-run coalescing, no grouped toggles, and the ring
//     is shared with every other text field (it resets when focus moves).
//   - Unwrapping is marker-local: it recognises the exact marker immediately
//     outside (or just inside) the selection. Adjacent same-character markers
//     are not disassembled ("`*`" next to "`**`" is not treated as italic).
//   - Mouse caret placement is horizontal only, matching the ui text_area: the
//     click x maps into the buffer; y is ignored.
//   - No soft-wrap caret movement by up/down across wrapped (visual) lines;
//     up/down move by hard '\n' lines.
//
// Editing state (caret, anchor, drag latch) lives in Cached_Box_State
// (`edit_cursor` / `edit_anchor`), never in globals. The buffer is caller-owned
// and edited in place; no per-frame heap allocation occurs on the typing path
// (IME composition uses the frame temp allocator, as text_input does).
// `opts.salt` keys both the viewport and the field; two rich_edit calls under
// one parent need distinct non-zero salts, like any other loop-built widget.

import "core:strings"

import odui_shape "odui:text/shape"

Rich_Style :: enum u8 {
	Bold,
	Italic,
	Code,
	Strike,
}

// Rich_Format_Kind names a markdown formatting operation. Toggle applies an
// inline marker pair; the rest rewrite the leading marker of every line the
// selection touches.
Rich_Format_Kind :: enum u8 {
	None,
	Toggle,
	Heading,
	Bullet,
	Ordered,
	Task,
	Quote,
}

// Rich_Format_Request is one toolbar/action request. For .Toggle, `style`
// chooses the marker pair. For .Heading, `level` is 1..6; level 0 removes the
// heading marker. The block kinds ignore `style` and `level`.
Rich_Format_Request :: struct {
	kind:  Rich_Format_Kind,
	style: Rich_Style,
	level: u8,
}

// Rich_Format_State reports the markers around/at the current selection. For a
// block kind the flags mean every selected line carries that marker. A
// multi-line selection with mixed inline markers reports false.
Rich_Format_State :: struct {
	bold, italic, code, strike: bool,
	heading:                    int, // 0 = no heading, else 1..6
	bullet, ordered, task, quote: bool,
}

Rich_Edit_Options :: struct {
	width_dip:   f32, // 0 = 360
	height_dip:  f32, // 0 = 140
	placeholder: string,
	disabled:    bool,
	tip:         string,
	salt:        uintptr,
	// format is applied to the field's current selection on this frame when
	// kind != .None. The page owns the request and clears it after the result
	// reports format_applied.
	format: Rich_Format_Request,
}

Rich_Edit_Result :: struct {
	changed: bool, // the caller buffer changed this frame
	style:   Rich_Style, // meaningful only when `applied` (the zero value is Bold)
	applied: bool, // a Ctrl+B / Ctrl+I / Shift+Ctrl+X / Ctrl+` chord mutated the buffer
	format_applied: bool, // opts.format (or a block chord) mutated the buffer
	format_kind:    Rich_Format_Kind, // meaningful when format_applied
	cursor:  int, // selection end after the edit (frame value)
	anchor:  int, // selection start
	length:  int, // buffer length after the edit
}

rich_edit_default_width :: f32(360)
rich_edit_default_height :: f32(140)

RICH_MARK_BOLD :: "**"
RICH_MARK_ITALIC :: "*"
RICH_MARK_CODE :: "`"
RICH_MARK_STRIKE :: "~~"

@(private)
RICH_VK_B :: u16(0x42)
@(private)
RICH_VK_I :: u16(0x49)
@(private)
RICH_VK_BACKTICK :: u16(0xC0) // VK_OEM_3 on Windows, mapped to 0xC0 on macOS
@(private)
RICH_VK_Z :: u16(0x5A)
@(private)
RICH_VK_Y :: u16(0x59)
@(private)
RICH_VK_DELETE :: u16(0x2E)
@(private)
RICH_VK_E :: u16(0x45)
@(private)
RICH_VK_L :: u16(0x4C)
@(private)
RICH_VK_7 :: u16(0x37)
@(private)
RICH_VK_8 :: u16(0x38)
@(private)
RICH_VK_1 :: u16(0x31)
@(private)
RICH_VK_2 :: u16(0x32)
@(private)
RICH_VK_3 :: u16(0x33)

// RICH_INPUT_CAP bounds the typed-text scratch buffer; Frame_Input_State already
// caps one frame's text at INPUT_TEXT_CAP (128) bytes.
@(private)
RICH_INPUT_CAP :: 128

// ---------------------------------------------------------------- markers

@(private)
rich_marker :: #force_inline proc(style: Rich_Style) -> string {
	switch style {
	case .Bold:
		return RICH_MARK_BOLD
	case .Italic:
		return RICH_MARK_ITALIC
	case .Code:
		return RICH_MARK_CODE
	case .Strike:
		return RICH_MARK_STRIKE
	}
	return ""
}

// rich_marker_before reports whether `marker` sits immediately before `pos`.
// For the star markers an extra run check keeps "*" from matching inside "**"
// (and "**" from matching a longer star run), so wrapping with one style is not
// mistaken for the other.
@(private)
rich_marker_before :: proc(buf: []u8, pos, buf_len: int, marker: string) -> bool {
	m := len(marker)
	if m == 0 || pos < m || pos > buf_len {
		return false
	}
	if string(buf[pos - m:pos]) != marker {
		return false
	}
	if (marker == RICH_MARK_ITALIC || marker == RICH_MARK_BOLD) &&
	   pos - m - 1 >= 0 && buf[pos - m - 1] == '*' {
		return false
	}
	return true
}

// rich_marker_after is rich_marker_before's mirror: the marker starts at `pos`.
@(private)
rich_marker_after :: proc(buf: []u8, pos, buf_len: int, marker: string) -> bool {
	m := len(marker)
	if m == 0 || pos < 0 || pos + m > buf_len {
		return false
	}
	if string(buf[pos:pos + m]) != marker {
		return false
	}
	if (marker == RICH_MARK_ITALIC || marker == RICH_MARK_BOLD) &&
	   pos + m < buf_len && buf[pos + m] == '*' {
		return false
	}
	return true
}

// rich_shift_right moves buf[from:buf_len] right by `by` bytes (backwards copy,
// so the ranges may overlap). The caller has checked capacity.
@(private)
rich_shift_right :: proc(buf: []u8, from, buf_len, by: int) {
	for i := buf_len - 1; i >= from; i -= 1 {
		buf[i + by] = buf[i]
	}
}

// rich_shift_left moves buf[from:buf_len] left by `by` bytes (forwards copy).
// The bytes in [from-by, from) are overwritten.
@(private)
rich_shift_left :: proc(buf: []u8, from, buf_len, by: int) {
	for i := from; i < buf_len; i += 1 {
		buf[i - by] = buf[i]
	}
}

// rich_edit_toggle wraps or unwraps [sel_start, sel_end) with the style's
// markers. Both offsets may be in any order; the returned cursor/anchor are
// ordered and shifted by the inserted/removed marker length:
//
//   - empty selection: inserts the marker pair and puts the caret between the
//     two halves ("****" with the caret after the first "**" for Bold).
//   - selection already wrapped: the marker immediately outside (or just
//     inside) the selection is removed and the selection contracts by one
//     marker length.
//   - otherwise: the selection is wrapped.
//
// If `buf` has no room for the inserted markers, nothing changes and the
// normalized input offsets are returned. `len` is the logical buffer length and
// may be smaller than len(buf).
rich_edit_toggle :: proc(
	buf: []u8,
	buf_len: int,
	sel_start, sel_end: int,
	style: Rich_Style,
) -> (new_len, cursor, anchor: int) {
	// The second argument is the logical length; len(buf) is the write ceiling.
	n := clamp(buf_len, 0, len(buf))
	s := clamp(min(sel_start, sel_end), 0, n)
	e := clamp(max(sel_start, sel_end), 0, n)
	marker := rich_marker(style)
	m := len(marker)
	new_len = n
	cursor = e
	anchor = s
	if m == 0 {
		return
	}

	// Empty selection: insert the pair, caret in the middle.
	if s == e {
		if n + 2 * m > len(buf) {
			cursor = s
			anchor = s
			return
		}
		rich_shift_right(buf, s, n, 2 * m)
		copy(buf[s:s + m], marker)
		copy(buf[s + m:s + 2 * m], marker)
		new_len = n + 2 * m
		cursor = s + m
		anchor = cursor
		return
	}

	// Unwrap when the markers sit immediately outside the selection.
	if rich_marker_before(buf, s, n, marker) && rich_marker_after(buf, e, n, marker) {
		rich_shift_left(buf, s, n, m)
		n1 := n - m
		rich_shift_left(buf, e, n1, m)
		new_len = n1 - m
		cursor = e - m
		anchor = s - m
		return
	}

	// Unwrap when the selection itself includes the markers.
	if e - s >= 2 * m && string(buf[s:s + m]) == marker && string(buf[e - m:e]) == marker {
		rich_shift_left(buf, s + m, n, m)
		n1 := n - m
		rich_shift_left(buf, e, n1, m)
		new_len = n1 - m
		cursor = e - 2 * m
		anchor = s
		return
	}

	// Wrap.
	if n + 2 * m > len(buf) {
		return
	}
	rich_shift_right(buf, e, n, 2 * m)
	rich_shift_right(buf, s, e, m)
	copy(buf[s:s + m], marker)
	copy(buf[e + m:e + 2 * m], marker)
	new_len = n + 2 * m
	cursor = e + m
	anchor = s + m
	return
}

// ---------------------------------------------------------------- block formats

@(private)
Rich_Block_Kind :: enum u8 {
	None,
	Heading,
	Bullet,
	Ordered,
	Task,
	Quote,
}

// rich_scan_block_prefix recognises the markdown block markers this editor
// writes. `width` includes the marker and its trailing space, so stripping it
// leaves the line content.
@(private)
rich_scan_block_prefix :: proc(line: string) -> (kind: Rich_Block_Kind, level: u8, width: int) {
	if len(line) == 0 {
		return
	}
	// ATX heading: 1..6 '#' followed by whitespace.
	n := 0
	for n < len(line) && n < 6 && line[n] == '#' {
		n += 1
	}
	if n > 0 && n < len(line) && (line[n] == ' ' || line[n] == '\t') {
		return .Heading, u8(n), n + 1
	}
	// Task item: "- [ ] ", "- [x] " or "- [X] " (the renderer also accepts * +).
	if len(line) >= 6 && (line[0] == '-' || line[0] == '*' || line[0] == '+') &&
	   line[1] == ' ' && line[2] == '[' && (line[3] == ' ' || line[3] == 'x' || line[3] == 'X') &&
	   line[4] == ']' && line[5] == ' ' {
		return .Task, 0, 6
	}
	// Bullet item.
	if len(line) >= 2 && (line[0] == '-' || line[0] == '*' || line[0] == '+') && line[1] == ' ' {
		return .Bullet, 0, 2
	}
	// Ordered item: digits followed by ". ".
	i := 0
	for i < len(line) && line[i] >= '0' && line[i] <= '9' {
		i += 1
	}
	if i > 0 && i + 1 < len(line) && line[i] == '.' && line[i + 1] == ' ' {
		return .Ordered, 0, i + 2
	}
	// Block quote.
	if len(line) >= 2 && line[0] == '>' && line[1] == ' ' {
		return .Quote, 0, 2
	}
	if len(line) == 1 && line[0] == '>' {
		return .Quote, 0, 1
	}
	return
}

@(private)
rich_prefix_matches :: proc(kind: Rich_Block_Kind, level: u8, req: Rich_Format_Request) -> bool {
	switch req.kind {
	case .Heading:
		return kind == .Heading && int(level) == int(req.level)
	case .Bullet:
		return kind == .Bullet
	case .Ordered:
		return kind == .Ordered
	case .Task:
		return kind == .Task
	case .Quote:
		return kind == .Quote
	case .Toggle, .None:
	}
	return false
}

// rich_write_ordered_prefix writes "N. " for a 1-based line ordinal.
@(private)
rich_write_ordered_prefix :: proc(out: []u8, ordinal: int) -> string {
	n := max(ordinal, 1)
	digits: [12]u8
	i := len(digits)
	for n > 0 && i > 0 {
		i -= 1
		digits[i] = u8('0' + n % 10)
		n /= 10
	}
	count := len(digits) - i
	if count == 0 {
		digits[0] = '0'
		i = len(digits) - 1
		count = 1
	}
	if count + 2 > len(out) {
		return ""
	}
	copy(out[:count], digits[i:])
	out[count] = '.'
	out[count + 1] = ' '
	return string(out[:count + 2])
}

// rich_requested_prefix returns the marker a block request writes, in scratch.
@(private)
rich_requested_prefix :: proc(req: Rich_Format_Request, ordinal: int, scratch: []u8) -> string {
	switch req.kind {
	case .Heading:
		level := clamp(int(req.level), 1, 6)
		if level + 1 > len(scratch) {
			return ""
		}
		for i in 0 ..< level {
			scratch[i] = '#'
		}
		scratch[level] = ' '
		return string(scratch[:level + 1])
	case .Bullet:
		if len(scratch) < 2 {
			return ""
		}
		scratch[0] = '-'
		scratch[1] = ' '
		return string(scratch[:2])
	case .Task:
		if len(scratch) < 6 {
			return ""
		}
		copy(scratch[:6], "- [ ] ")
		return string(scratch[:6])
	case .Quote:
		if len(scratch) < 2 {
			return ""
		}
		scratch[0] = '>'
		scratch[1] = ' '
		return string(scratch[:2])
	case .Ordered:
		return rich_write_ordered_prefix(scratch, ordinal)
	case .Toggle, .None:
	}
	return ""
}

@(private)
Rich_Line_Map :: struct {
	old_start: int,
	new_start: int,
	removed:   int,
	added:     int,
}

@(private)
rich_map_offset :: proc(pos: int, m: Rich_Line_Map) -> int {
	local := pos - m.old_start
	if local <= 0 {
		return m.new_start
	}
	if local < m.removed {
		return m.new_start
	}
	return m.new_start + m.added + (local - m.removed)
}

// ---------------------------------------------------------------- format actions

// rich_edit_apply_format applies one formatting request to buf[0:buf_len] over
// [sel_start, sel_end) and returns the new length, cursor and anchor. It is the
// pure core of the toolbar request and of the block key chords; the buffer must
// be large enough for the inserted markers (an insertion that does not fit is
// ignored and the original offsets are returned).
rich_edit_apply_format :: proc(
	buf: []u8,
	buf_len: int,
	sel_start, sel_end: int,
	req: Rich_Format_Request,
) -> (new_len, cursor, anchor: int) {
	n := clamp(buf_len, 0, len(buf))
	s := clamp(min(sel_start, sel_end), 0, n)
	e := clamp(max(sel_start, sel_end), 0, n)
	new_len = n
	cursor = e
	anchor = s
	if req.kind == .None {
		return
	}
	if req.kind == .Toggle {
		ts, te := s, e
		if ts == te {
			ws, we := rich_word_bounds(buf, n, ts)
			if ws != we {
				ts, te = ws, we
			}
		}
		nl, nc, na := rich_edit_toggle(buf, n, ts, te, req.style)
		if nl != n {
			return nl, nc, na
		}
		return n, s, e
	}

	src := string(buf[:n])
	first_ls, _ := rich_line_bounds(src, s)
	last_line_pos := e > s ? e - 1 : e
	last_ls, last_le := rich_line_bounds(src, last_line_pos)
	_, block_end := rich_line_bounds(src, max(last_ls, min(last_le, n)))

	remove_heading_only := req.kind == .Heading && req.level == 0

	// Pre-scan the selected lines: whether every one already carries the
	// requested marker decides between adding and toggling it off.
	line_count := 0
	all_have := true
	for p := first_ls; p <= block_end; {
		_, le := rich_line_bounds(src, p)
		k, lvl, _ := rich_scan_block_prefix(src[p:le])
		if remove_heading_only {
			// Body removes headings only; it has nothing to add.
		} else if !rich_prefix_matches(k, lvl, req) {
			all_have = false
		}
		line_count += 1
		if le >= n {
			break
		}
		p = le + 1
	}
	if remove_heading_only {
		all_have = false // always strip, never add
	}

	// The rebuilt block can grow by at most 16 bytes per line. Refuse up front
	// when that ceiling does not fit, so a partial rewrite is impossible.
	growth := (all_have || remove_heading_only) ? 0 : line_count * 16
	need := n + growth
	if need > len(buf) {
		return n, s, e
	}
	tmp := make([]u8, need, context.temp_allocator)
	defer delete(tmp, context.temp_allocator)
	limit := need

	out_n := 0
	copy(tmp[out_n:], buf[:first_ls])
	out_n += first_ls

	first_map: Rich_Line_Map
	last_map: Rich_Line_Map
	line_index := 0
	p := first_ls
	for p <= block_end {
		_, le := rich_line_bounds(src, p)
		k, _, prefix_w := rich_scan_block_prefix(src[p:le])
		new_start := out_n

		removed := 0
		added := 0
		if remove_heading_only {
			if k == .Heading {
				removed = prefix_w
			}
		} else if all_have {
			// Every selected line already has the requested marker: toggle it
			// off. Task lines are the same family as bullets for this purpose.
			removed = prefix_w
		} else if req.kind == .Heading {
			if k != .None {
				removed = prefix_w
			}
			scratch: [16]u8
			pre := rich_requested_prefix(req, line_index + 1, scratch[:])
			if out_n + len(pre) + (le - p - removed) + 1 <= limit {
				copy(tmp[out_n:], pre)
				out_n += len(pre)
				added = len(pre)
			}
		} else {
			if k != .None {
				removed = prefix_w
			}
			scratch: [16]u8
			pre := rich_requested_prefix(req, line_index + 1, scratch[:])
			if out_n + len(pre) + (le - p - removed) + 1 <= limit {
				copy(tmp[out_n:], pre)
				out_n += len(pre)
				added = len(pre)
			}
		}

		body_len := max(le - p - removed, 0)
		if out_n + body_len + 1 <= limit {
			copy(tmp[out_n:], buf[p + removed:le])
			out_n += body_len
		}

		m := Rich_Line_Map{old_start = p, new_start = new_start, removed = removed, added = added}
		if p == first_ls {
			first_map = m
		}
		if p == last_ls {
			last_map = m
		}

		if le < n && src[le] == '\n' && out_n < len(tmp) {
			tmp[out_n] = '\n'
			out_n += 1
		}
		line_index += 1
		if le >= n {
			break
		}
		p = le + 1
	}

	rest := block_end
	if rest < n && src[rest] == '\n' {
		rest += 1
	}
	if rest < n {
		if out_n + (n - rest) > limit {
			return n, s, e
		}
		copy(tmp[out_n:], buf[rest:n])
		out_n += n - rest
	}
	if out_n > len(buf) {
		return n, s, e
	}

	// Map the caller's offsets through the rewritten block. An empty selection
	// lands after the inserted marker so the next typed character starts the
	// content, not the marker.
	if s == e {
		pos := rich_map_offset(s, last_map)
		if pos == last_map.new_start && last_map.added > 0 {
			pos += last_map.added
		}
		anchor = pos
		cursor = pos
	} else {
		anchor = rich_map_offset(s, first_map)
		cursor = rich_map_offset(e, last_map)
	}
	copy(buf[:out_n], tmp[:out_n])
	return out_n, cursor, anchor
}

// rich_edit_format_state reports the markers at/around [sel_start, sel_end).
// Inline state is checked immediately outside (or inside) the selection, or
// around the word under an empty caret; block state is the common marker of
// every selected line.
rich_edit_format_state :: proc(buf: []u8, buf_len: int, sel_start, sel_end: int) -> (st: Rich_Format_State) {
	n := clamp(buf_len, 0, len(buf))
	s := clamp(min(sel_start, sel_end), 0, n)
	e := clamp(max(sel_start, sel_end), 0, n)
	ts, te := s, e
	if s == e {
		ts, te = rich_word_bounds(buf, n, s)
	}
	markers := [4]struct {
		style: Rich_Style,
		flag:  ^bool,
	}{
		{.Bold, &st.bold},
		{.Italic, &st.italic},
		{.Code, &st.code},
		{.Strike, &st.strike},
	}
	for m in markers {
		marker := rich_marker(m.style)
		// "inside" means the selection includes the markers themselves. The
		// adjacency checks in rich_marker_before/after keep the single "*" of
		// an italic marker from matching at the edge of a "**" bold marker.
		inside := rich_marker_after(buf, ts, n, marker) && rich_marker_before(buf, te, n, marker)
		outside := rich_marker_before(buf, ts, n, marker) && rich_marker_after(buf, te, n, marker)
		m.flag^ = inside || outside
	}

	src := string(buf[:n])
	first_ls, _ := rich_line_bounds(src, s)
	last_pos := e > s ? e - 1 : e
	_, block_end := rich_line_bounds(src, last_pos)
	have_heading := false
	mixed_heading := false
	heading := 0
	bullet, ordered, task, quote := true, true, true, true
	for p := first_ls; p <= block_end; {
		_, le := rich_line_bounds(src, p)
		k, lvl, _ := rich_scan_block_prefix(src[p:le])
		if k == .Heading {
			if !have_heading {
				have_heading = true
				heading = int(lvl)
			} else if heading != int(lvl) {
				mixed_heading = true
			}
		} else {
			mixed_heading = true
		}
		bullet = bullet && k == .Bullet
		ordered = ordered && k == .Ordered
		task = task && k == .Task
		quote = quote && k == .Quote
		if le >= n || le >= block_end {
			break
		}
		p = le + 1
	}
	st.heading = mixed_heading ? 0 : heading
	st.bullet = bullet
	st.ordered = ordered
	st.task = task
	st.quote = quote
	return
}

// rich_apply_format_to_state applies a request to the field's cached selection.
@(private)
rich_apply_format_to_state :: proc(
	buf: []u8,
	n: ^int,
	state: ^Cached_Box_State,
	req: Rich_Format_Request,
) -> bool {
	if req.kind == .None || state == nil {
		return false
	}
	nl, nc, na := rich_edit_apply_format(buf, n^, state.edit_anchor, state.edit_cursor, req)
	if nl == n^ {
		return false
	}
	n^ = nl
	state.edit_cursor = clamp(nc, 0, nl)
	state.edit_anchor = clamp(na, 0, nl)
	return true
}

// ---------------------------------------------------------------- word/line helpers

@(private)
rich_is_word_byte :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80
}

// rich_word_bounds is the word under (or immediately before) the caret.
// Both offsets are equal when there is no word (e.g. on whitespace or markers).
@(private)
rich_word_bounds :: proc(buf: []u8, buf_len: int, pos: int) -> (start, end: int) {
	p := clamp(pos, 0, buf_len)
	start = p
	end = p
	for start > 0 && rich_is_word_byte(buf[start - 1]) {
		start -= 1
	}
	for end < buf_len && rich_is_word_byte(buf[end]) {
		end += 1
	}
	return
}

// rich_line_bounds returns the hard-line span containing `pos`. '\n' itself is
// not part of either end.
@(private)
rich_line_bounds :: proc(s: string, pos: int) -> (line_start, line_end: int) {
	p := clamp(pos, 0, len(s))
	line_start = p
	for line_start > 0 && s[line_start - 1] != '\n' {
		line_start -= 1
	}
	line_end = p
	for line_end < len(s) && s[line_end] != '\n' {
		line_end += 1
	}
	return
}

// rich_snap_pos folds `pos` down to a UTF-8 lead byte so a vertical move never
// lands inside a rune.
@(private)
rich_snap_pos :: proc(s: string, pos: int) -> int {
	p := clamp(pos, 0, len(s))
	for p > 0 && p < len(s) && (s[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

// rich_move_vertical keeps the byte column and moves one hard line up/down.
@(private)
rich_move_vertical :: proc(cx: ^Context, b: ^Box, s: string, pos, dir: int) -> int {
	ls, le := rich_line_bounds(s, pos)
	col := pos - ls
	target := pos
	if dir < 0 {
		if ls == 0 {
			return 0
		}
		prev_end := ls - 1
		prev_start, _ := rich_line_bounds(s, prev_end)
		target = min(prev_start + col, prev_end)
	} else {
		if le >= len(s) {
			return len(s)
		}
		next_start := le + 1
		_, next_end := rich_line_bounds(s, next_start)
		target = min(next_start + col, next_end)
	}
	if cx != nil && cx.fs != nil {
		fs := (^odui_shape.Font_System)(cx.fs)
		run := shape_run_box(fs, b, s, cx.dpi_scale)
		if len(run.clusters) > 0 {
			return min(int(odui_shape.snap_caret_byte(run, u32(target))), len(s))
		}
	}
	return rich_snap_pos(s, target)
}

// ---------------------------------------------------------------- undo ring

@(private)
rich_undo_sync :: proc(u: ^Field_Undo, id: Box_ID, cur: string, cursor, anchor: int) {
	if u.owner == id && u.count > 0 {
		return
	}
	u.owner = id
	u.count = 0
	u.cursor = -1
	if len(cur) <= FIELD_UNDO_CAP {
		s := &u.snaps[0]
		copy(s.data[:len(cur)], cur)
		s.len = len(cur)
		s.cursor = cursor
		s.anchor = anchor
		u.count = 1
		u.cursor = 0
	}
}

@(private)
rich_undo_push :: proc(u: ^Field_Undo, cur: string, cursor, anchor: int) {
	if len(cur) > FIELD_UNDO_CAP {
		return
	}
	if u.cursor >= 0 && u.cursor < u.count {
		prev := &u.snaps[u.cursor]
		if prev.len == len(cur) && string(prev.data[:prev.len]) == cur {
			prev.cursor = cursor
			prev.anchor = anchor
			return
		}
	}
	next := u.cursor + 1
	if next >= FIELD_UNDO_DEPTH {
		for i in 1 ..< FIELD_UNDO_DEPTH {
			u.snaps[i - 1] = u.snaps[i]
		}
		next = FIELD_UNDO_DEPTH - 1
	}
	s := &u.snaps[next]
	copy(s.data[:len(cur)], cur)
	s.len = len(cur)
	s.cursor = cursor
	s.anchor = anchor
	u.cursor = next
	u.count = next + 1
}

// rich_undo_apply restores a snapshot into the caller buffer. Returns the new
// length, cursor and anchor, or `false` when the snapshot cannot fit.
@(private)
rich_undo_apply :: proc(buf: []u8, s: ^Field_Undo_Snap) -> (new_len, cursor, anchor: int, ok: bool) {
	if s.len > len(buf) {
		return 0, 0, 0, false
	}
	copy(buf[:s.len], s.data[:s.len])
	return s.len, clamp(s.cursor, 0, s.len), clamp(s.anchor, 0, s.len), true
}

// ---------------------------------------------------------------- buffer edit

// rich_utf8_fit_cap returns how many leading bytes of `s` fit in `max_bytes`
// without splitting a rune.
@(private)
rich_utf8_fit_cap :: proc(s: string, max_bytes: int) -> int {
	if len(s) <= max_bytes {
		return len(s)
	}
	if max_bytes <= 0 {
		return 0
	}
	i := max_bytes
	for i > 0 && (s[i] & 0xC0) == 0x80 {
		i -= 1
	}
	return i
}

// rich_replace splices `ins` over [sel_start, sel_end) in place. Returns the new
// caret (end of the insertion) and whether anything changed. It never grows the
// buffer past len(buf); an insertion that does not fit is truncated at a rune
// boundary.
@(private)
rich_replace :: proc(
	buf: []u8,
	buf_len: ^int,
	sel_start, sel_end: int,
	ins: string,
) -> (new_cursor: int, changed: bool) {
	cur_len := clamp(buf_len^, 0, len(buf))
	s0 := clamp(sel_start, 0, cur_len)
	s1 := clamp(sel_end, s0, cur_len)
	tail_len := cur_len - s1
	avail := len(buf) - (s0 + tail_len)
	ins_len := rich_utf8_fit_cap(ins, max(avail, 0))
	new_len := s0 + ins_len + tail_len
	if s0 == s1 && ins_len == 0 {
		return s0, false
	}
	if tail_len > 0 && s0 + ins_len != s1 {
		copy(buf[s0 + ins_len:new_len], buf[s1:cur_len])
	}
	if ins_len > 0 {
		copy(buf[s0:s0 + ins_len], ins[:ins_len])
	}
	buf_len^ = new_len
	return s0 + ins_len, true
}

// ---------------------------------------------------------------- rich_edit

// rich_edit draws and edits a multiline styled text area over `buf`.
//
// Caller owns `buf` and `buf_len`; `buf_len` is the logical length and is
// updated in place. The selection/caret live in the field's Cached_Box_State.
// Ctrl+B/I/` wrap the selection (or the word under the caret, or an empty pair
// at the caret) and are reported through `applied`/`style`.
rich_edit :: proc(
	cx: ^Context,
	buf: []u8,
	buf_len: ^int,
	opts: Rich_Edit_Options = {},
	loc := #caller_location,
) -> (res: Rich_Edit_Result) {
	if cx == nil || cx.win == nil || buf_len == nil || len(buf) == 0 {
		return
	}
	the := cx.theme
	width := opts.width_dip > 0 ? opts.width_dip : rich_edit_default_width
	height := opts.height_dip > 0 ? opts.height_dip : rich_edit_default_height

	n := clamp(buf_len^, 0, len(buf))
	buf_len^ = n
	start_len := n
	changed := false

	// The viewport clips the field and owns the wheel. It is not focusable: the
	// field inside takes focus and the I-beam.
	_ = push_scroll(
		cx,
		salt = opts.salt,
		axis = .Vertical,
		size_spec = {size_fixed(width), size_fixed(height)},
		smooth = false,
		scrollbar = .None,
		focusable = false,
		reveal_focus = false,
		loc = loc,
	)

	flags := Box_Flags{.Clickable, .Focusable, .Draw_Bg, .Draw_Border, .Draw_Text, .Clip, .Wrap_Text}
	if opts.disabled {
		flags += {.Disabled}
	}
	b := push_box(cx, {
		label       = "rich-edit",
		salt        = opts.salt,
		flags       = flags,
		size_spec   = {size_fixed(width), size_fixed(height)},
		padding     = {8, 6, 8, 6},
		text_valign = .Start,
		text_edit   = !opts.disabled,
		style       = {
			bg_color        = the.colors.bg,
			border_color    = the.colors.border,
			border_width    = 1,
			corner_radii    = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
			text_color      = the.colors.fg,
			selection_color = the.colors.selection,
			underline_color = the.colors.primary,
			font_size_dip   = the.metrics.font_body,
		},
		key_ctx     = {.Text_Input},
	}, loc)
	if b == nil {
		pop_box(cx)
		pop_box(cx)
		return
	}
	state := b.state
	if state == nil {
		pop_box(cx)
		pop_box(cx)
		return
	}
	if !opts.disabled && cx.win.hot_id == b.id {
		request_cursor(cx, .Text)
	}

	// Focus: a press inside the field takes focus; the focused field consumes
	// the frame's text and keys.
	if !opts.disabled && was_clicked(cx, b.id) > 0 {
		cx.win.focus_id = b.id
	}

	// Clamp a stale cursor: the caller may shrink the buffer between frames.
	state.edit_cursor = clamp(state.edit_cursor, 0, n)
	state.edit_anchor = clamp(state.edit_anchor, 0, n)

	// §21: a screen reader's SetValue replaces the whole document, the same way
	// a paste does. Claimed once, in pass 1; the rebuild pass sees the caller's
	// updated buffer.
	if !opts.disabled {
		if text, claimed := a11y_take_value(cx, b.id); claimed {
			n = copy(buf, text)
			buf_len^ = n
			state.edit_cursor = n
			state.edit_anchor = n
			changed = true
			mark_state_dirty(cx)
			cx.win.needs_redraw = true
		}
	}

	// Mouse: place the caret on press, extend while dragging.
	mouse_placed := false
	rect := state.prev_rect
	if rect[0] == 0 && rect[1] == 0 && rect[2] == 0 && rect[3] == 0 {
		rect = b.rect
	}
	if !opts.disabled && !cx.input.consumed {
		for ev in cx.input.mouse_events[:cx.input.mouse_event_count] {
			if ev.button != .Left {
				continue
			}
			inside := box_pointer_contains(cx, b, ev.pos)
			if ev.down && inside {
				cx.win.focus_id = b.id
				idx := text_index_at_point(cx, b, string(buf[:n]), ev.pos)
				state.edit_cursor = idx
				state.edit_anchor = idx
				state.edit_dragging = true
				mouse_placed = true
				cx.win.needs_redraw = true
			} else if !ev.down {
				state.edit_dragging = false
			}
		}
		if state.edit_dragging && .Left in cx.input.buttons_down {
			idx := text_index_at_point(cx, b, string(buf[:n]), cx.input.mouse_pos)
			state.edit_cursor = idx
			cx.win.needs_redraw = true
		}
	}

	sel_start := min(state.edit_anchor, state.edit_cursor)
	sel_end := max(state.edit_anchor, state.edit_cursor)

	if !opts.disabled && cx.win.focus_id == b.id && !cx.input.consumed {
		undo := &cx.win.field_undo
		newly_focused := undo.owner != b.id
		if newly_focused && !mouse_placed && state.edit_cursor == 0 && state.edit_anchor == 0 && n > 0 {
			state.edit_cursor = n
			state.edit_anchor = n
			sel_start, sel_end = n, n
		}
		rich_undo_sync(undo, b.id, string(buf[:n]), state.edit_cursor, state.edit_anchor)
		edited := false

		for ki in 0 ..< cx.input.key_count {
			chord := cx.input.key_chords[ki]
			n = clamp(buf_len^, 0, len(buf))
			sel_start = min(state.edit_anchor, state.edit_cursor)
			sel_end = max(state.edit_anchor, state.edit_cursor)
			sel_start = clamp(sel_start, 0, n)
			sel_end = clamp(sel_end, sel_start, n)
			shift := .Shift in chord.mods

			if .Ctrl in chord.mods {
				switch chord.vk_code {
				case VK_A:
					state.edit_anchor = 0
					state.edit_cursor = n
				case VK_C:
					if sel_end > sel_start && cx.win.clipboard_set != nil {
						_ = cx.win.clipboard_set(cx.win.clipboard_data, string(buf[sel_start:sel_end]))
					}
				case VK_X:
					if shift {
						// Shift+Ctrl/Cmd+X strikes the selection (or the word
						// under the caret); plain Ctrl+X still cuts.
						ts, te := sel_start, sel_end
						if ts == te {
							ws, we := rich_word_bounds(buf, n, ts)
							if ws != we {
								ts, te = ws, we
							}
						}
						nl, nc, na := rich_edit_toggle(buf, n, ts, te, .Strike)
						if nl != n {
							n = nl
							state.edit_cursor = clamp(nc, 0, n)
							state.edit_anchor = clamp(na, 0, n)
							res.applied = true
							res.style = .Strike
							edited = true
							changed = true
							cx.win.needs_redraw = true
						}
					} else if sel_end > sel_start {
						if cx.win.clipboard_set != nil {
							_ = cx.win.clipboard_set(cx.win.clipboard_data, string(buf[sel_start:sel_end]))
						}
						nc, did := rich_replace(buf, &n, sel_start, sel_end, "")
						if did {
							state.edit_cursor = nc
							state.edit_anchor = nc
							edited = true
							changed = true
							cx.win.needs_redraw = true
						}
					}
				case VK_V:
					if cx.win.clipboard_get != nil {
						pasted := cx.win.clipboard_get(cx.win.clipboard_data, context.allocator)
						if len(pasted) > 0 {
							nc, did := rich_replace(buf, &n, sel_start, sel_end, pasted)
							if did {
								state.edit_cursor = nc
								state.edit_anchor = nc
								edited = true
								changed = true
								cx.win.needs_redraw = true
							}
						}
						delete(pasted)
					}
				case RICH_VK_Z:
					if shift {
						if undo.cursor + 1 < undo.count {
							undo.cursor += 1
							s := &undo.snaps[undo.cursor]
							if nl, nc, na, ok := rich_undo_apply(buf, s); ok {
								n = nl
								state.edit_cursor = nc
								state.edit_anchor = na
								changed = true
								cx.win.needs_redraw = true
							}
						}
					} else if undo.cursor > 0 {
						undo.cursor -= 1
						s := &undo.snaps[undo.cursor]
						if nl, nc, na, ok := rich_undo_apply(buf, s); ok {
							n = nl
							state.edit_cursor = nc
							state.edit_anchor = na
							changed = true
							cx.win.needs_redraw = true
						}
					}
				case RICH_VK_Y:
					if undo.cursor + 1 < undo.count {
						undo.cursor += 1
						s := &undo.snaps[undo.cursor]
						if nl, nc, na, ok := rich_undo_apply(buf, s); ok {
							n = nl
							state.edit_cursor = nc
							state.edit_anchor = na
							changed = true
							cx.win.needs_redraw = true
						}
					}
				case RICH_VK_1, RICH_VK_2, RICH_VK_3:
					// Opt/Cmd+1..3 sets a heading.
					if .Alt in chord.mods {
						req := Rich_Format_Request{
							kind  = .Heading,
							level = u8(chord.vk_code - RICH_VK_1 + 1),
						}
						if rich_apply_format_to_state(buf, &n, state, req) {
							res.format_applied = true
							res.format_kind = req.kind
							edited = true
							changed = true
							cx.win.needs_redraw = true
						}
					}
				case RICH_VK_7, RICH_VK_8, RICH_VK_L:
					req: Rich_Format_Request
					switch chord.vk_code {
					case RICH_VK_7:
						req = {kind = .Bullet}
					case RICH_VK_8:
						req = {kind = .Ordered}
					case:
						req = {kind = .Task}
					}
					if shift && rich_apply_format_to_state(buf, &n, state, req) {
						res.format_applied = true
						res.format_kind = req.kind
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				case RICH_VK_B, RICH_VK_I, RICH_VK_BACKTICK:
					style: Rich_Style
					switch chord.vk_code {
					case RICH_VK_B:
						style = .Bold
					case RICH_VK_I:
						style = .Italic
					case:
						style = .Code
					}
					ts, te := sel_start, sel_end
					if ts == te {
						ws, we := rich_word_bounds(buf, n, ts)
						if ws != we {
							ts, te = ws, we
						}
					}
					nl, nc, na := rich_edit_toggle(buf, n, ts, te, style)
					if nl != n {
						n = nl
						state.edit_cursor = clamp(nc, 0, n)
						state.edit_anchor = clamp(na, 0, n)
						res.applied = true
						res.style = style
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				}
				buf_len^ = n
				continue
			}

			switch chord.vk_code {
			case VK_RETURN:
				nc, did := rich_replace(buf, &n, sel_start, sel_end, "\n")
				if did {
					state.edit_cursor = nc
					state.edit_anchor = nc
					edited = true
					changed = true
					cx.win.needs_redraw = true
				}
			case RICH_VK_DELETE:
				if sel_end > sel_start {
					nc, did := rich_replace(buf, &n, sel_start, sel_end, "")
					if did {
						state.edit_cursor = nc
						state.edit_anchor = nc
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				} else if state.edit_cursor < n {
					next := text_caret_next(cx, b, string(buf[:n]), state.edit_cursor)
					nc, did := rich_replace(buf, &n, state.edit_cursor, next, "")
					if did {
						state.edit_cursor = nc
						state.edit_anchor = nc
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				}
			case VK_BACK:
				if sel_end > sel_start {
					nc, did := rich_replace(buf, &n, sel_start, sel_end, "")
					if did {
						state.edit_cursor = nc
						state.edit_anchor = nc
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				} else if state.edit_cursor > 0 {
					off := text_caret_prev(cx, b, string(buf[:n]), state.edit_cursor)
					nc, did := rich_replace(buf, &n, off, state.edit_cursor, "")
					if did {
						state.edit_cursor = nc
						state.edit_anchor = nc
						edited = true
						changed = true
						cx.win.needs_redraw = true
					}
				}
			case VK_UP:
				moved := rich_move_vertical(cx, b, string(buf[:n]), state.edit_cursor, -1)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_DOWN:
				moved := rich_move_vertical(cx, b, string(buf[:n]), state.edit_cursor, 1)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_LEFT:
				moved := text_caret_prev(cx, b, string(buf[:n]), state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_RIGHT:
				moved := text_caret_next(cx, b, string(buf[:n]), state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_HOME:
				moved, _ := rich_line_bounds(string(buf[:n]), state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			case VK_END:
				_, moved := rich_line_bounds(string(buf[:n]), state.edit_cursor)
				if !shift {
					state.edit_anchor = moved
				}
				state.edit_cursor = moved
			}
			buf_len^ = n
		}

		// Typed text (or an IME commit) replaces the selected range. It arrives
		// out-of-band from the key chords, so it is applied last.
		if cx.input.text_len > 0 {
			raw := cx.input.text_utf8[:cx.input.text_len]
			clean: [RICH_INPUT_CAP]u8
			clen := 0
			for i in 0 ..< len(raw) {
				ch := raw[i]
				if (ch < 0x20 && ch != '\n') || ch == 0x7F {
					continue
				}
				if clen < len(clean) {
					clean[clen] = ch
					clen += 1
				}
			}
			if clen > 0 {
				sel_start = min(state.edit_anchor, state.edit_cursor)
				sel_end = max(state.edit_anchor, state.edit_cursor)
				nc, did := rich_replace(buf, &n, sel_start, sel_end, string(clean[:clen]))
				if did {
					state.edit_cursor = nc
					state.edit_anchor = nc
					edited = true
					changed = true
					cx.win.needs_redraw = true
				}
			}
		}

		buf_len^ = n
		if edited {
			rich_undo_push(undo, string(buf[:n]), state.edit_cursor, state.edit_anchor)
		}
		cx.input.consumed = true
	}

	// A toolbar request applies to the selection saved in the field state even
	// when the click moved focus to the button. The page owns the request and
	// clears it after seeing format_applied, so a rebuild cannot apply twice.
	if !opts.disabled && opts.format.kind != .None {
		if rich_apply_format_to_state(buf, &n, state, opts.format) {
			buf_len^ = n
			res.format_applied = true
			res.format_kind = opts.format.kind
			changed = true
			cx.input.consumed = true
			cx.win.focus_id = b.id
			cx.win.needs_redraw = true
			if cx.win.field_undo.owner == b.id {
				rich_undo_push(&cx.win.field_undo, string(buf[:n]), state.edit_cursor, state.edit_anchor)
			}
		}
	}

	if changed {
		mark_state_dirty(cx)
	}

	// Display: the committed buffer, plus the transient IME pre-edit while
	// composing. The pre-edit is drawn over the selection but never folded into
	// the caller buffer until commit.
	n = clamp(buf_len^, 0, len(buf))
	state.edit_cursor = clamp(state.edit_cursor, 0, n)
	state.edit_anchor = clamp(state.edit_anchor, 0, n)
	sel_start = min(state.edit_anchor, state.edit_cursor)
	sel_end = max(state.edit_anchor, state.edit_cursor)

	comp := cx.input.ime_comp_utf8
	display := string(buf[:n])
	if cx.win.focus_id == b.id && len(comp) > 0 {
		display = strings.concatenate(
			[]string{display[:sel_start], comp, display[sel_end:]},
			context.temp_allocator,
		)
	}
	if opts.disabled {
		b.style.text_color = the.colors.fg_muted
	} else if n == 0 && cx.win.focus_id != b.id && opts.placeholder != "" {
		display = opts.placeholder
		b.style.text_color = the.colors.fg_muted
	} else {
		b.style.text_color = the.colors.fg
	}
	if cx.win.focus_id == b.id && !opts.disabled {
		b.style.border_color = the.colors.primary
	}
	b.text = display
	if cx.win.focus_id == b.id {
		if len(comp) > 0 {
			b.text_underline = {sel_start, sel_start + len(comp)}
			b.text_sel = {}
		} else if sel_end > sel_start {
			b.text_sel = {sel_start, sel_end}
			b.text_underline = {}
		} else {
			b.text_sel = {}
			b.text_underline = {}
		}
		b.text_caret_valid = true
		b.text_caret = min(len(comp) > 0 ? sel_start + len(comp) : state.edit_cursor, len(display))
	} else {
		b.text_sel = {}
		b.text_underline = {}
		b.text_caret_valid = false
	}

	// Publish the IME candidate position from the previous frame's rect; b.rect
	// is not laid out yet during the build pass.
	if cx.win.focus_id == b.id {
		r := state.prev_rect
		if r[0] == 0 && r[1] == 0 && r[2] == 0 && r[3] == 0 {
			r = b.rect
		}
		pen_x := r[0] + content_lo(b, 0) + text_prefix_width(cx, string(buf[:n]), sel_start, b)
		if len(comp) > 0 && cx.fs != nil {
			fs := (^odui_shape.Font_System)(cx.fs)
			pen_x += measure_text_box(fs, b, comp, cx.dpi_scale)
		}
		pen_y := r[1] + content_lo(b, 1)
		publish_ime_caret(cx, pen_x, pen_y)
	}

	if opts.tip != "" {
		box_tooltip(cx, b.id, opts.tip, opts.disabled, loc)
	}

	res.changed = changed || n != start_len
	res.cursor = state.edit_cursor
	res.anchor = state.edit_anchor
	res.length = n

	pop_box(cx)
	pop_box(cx)
	return
}
