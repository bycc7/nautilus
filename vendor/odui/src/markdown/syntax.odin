package odui_markdown

// Fenced-code syntax colouring. The parser keeps a fenced body as one slice;
// the view splits it into lines and, for languages it knows, turns each line
// into a handful of core.Rich_Part runs. Everything here is allocation-free:
// the caller provides the part slice and every run slices the source line.
//
// Only Go is covered. An unlabeled fence or any other language keeps the old
// plain-fg leaf path, so nothing changes for them.

import "base:runtime"
import "core:mem/virtual"

import core "odui:core"

// markdown_code_lang_is_go reports whether a fence's info string names Go.
// The parser already cut the info string at the first space, so this is "go"
// or "golang", case-insensitively.
@(private)
markdown_code_lang_is_go :: proc(lang: string) -> bool {
	switch len(lang) {
	case 2:
		return (lang[0] | 0x20) == 'g' && (lang[1] | 0x20) == 'o'
	case 6:
		return (lang[0] | 0x20) == 'g' &&
		       (lang[1] | 0x20) == 'o' &&
		       (lang[2] | 0x20) == 'l' &&
		       (lang[3] | 0x20) == 'a' &&
		       (lang[4] | 0x20) == 'n' &&
		       (lang[5] | 0x20) == 'g'
	}
	return false
}

@(private)
markdown_code_is_digit :: #force_inline proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
markdown_code_is_letter :: #force_inline proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Bytes >= 0x80 start a UTF-8 sequence. Treating them as identifier bytes
// keeps the tokenizer from splitting a multi-byte rune across parts.
@(private)
markdown_code_is_ident_start :: #force_inline proc(c: u8) -> bool {
	return c == '_' || markdown_code_is_letter(c) || c >= 0x80
}

@(private)
markdown_code_is_ident_cont :: #force_inline proc(c: u8) -> bool {
	return markdown_code_is_ident_start(c) || markdown_code_is_digit(c)
}

// Operators take the keyword colour, as the reference highlighter does.
@(private)
markdown_code_is_operator :: #force_inline proc(c: u8) -> bool {
	switch c {
	case '+', '-', '*', '/', '%', '&', '|', '^', '!', '<', '>', '=', '~', ':':
		return true
	}
	return false
}

@(private)
markdown_code_find :: proc(s: string, start: int, needle: string) -> int {
	if len(needle) == 0 || start >= len(s) {
		return -1
	}
	for i := start; i + len(needle) <= len(s); i += 1 {
		match := true
		for k in 0 ..< len(needle) {
			if s[i + k] != needle[k] {
				match = false
				break
			}
		}
		if match {
			return i
		}
	}
	return -1
}

@(private)
markdown_code_push :: #force_inline proc(parts: []core.Rich_Part, n: ^int, text: string, color: [4]f32, size: f32) {
	if len(text) == 0 || n^ >= len(parts) {
		return
	}
	parts[n^] = core.Rich_Part{text = text, color = color, size_dip = size}
	n^ += 1
}

// markdown_code_scan_quoted returns the end (exclusive) of a "..." or '...'
// literal starting at `start`; an unterminated one ends with the line.
@(private)
markdown_code_scan_quoted :: proc(line: string, start: int, quote: u8) -> int {
	i := start + 1
	for i < len(line) {
		switch line[i] {
		case '\\':
			i += 2
		case quote:
			return i + 1
		case:
			i += 1
		}
	}
	return len(line)
}

// markdown_code_scan_number consumes a numeric literal: decimal, hex, binary,
// octal and float forms, with '_' separators and an exponent sign.
@(private)
markdown_code_scan_number :: proc(line: string, start: int) -> int {
	i := start
	if line[i] == '.' {
		i += 1
	}
	for i < len(line) {
		c := line[i]
		if markdown_code_is_digit(c) || c == '_' || c == '.' || markdown_code_is_letter(c) {
			if (c == 'e' || c == 'E' || c == 'p' || c == 'P') &&
			   i + 1 < len(line) && (line[i + 1] == '+' || line[i + 1] == '-') {
				i += 2
				continue
			}
			i += 1
			continue
		}
		break
	}
	return i
}

@(private)
markdown_code_keyword :: #force_inline proc(word: string) -> bool {
	switch word {
	case "break", "case", "chan", "const", "continue", "default", "defer",
	     "else", "fallthrough", "for", "func", "go", "goto", "if", "import",
	     "interface", "map", "package", "range", "return", "select", "struct",
	     "switch", "type", "var":
		return true
	}
	return false
}

@(private)
markdown_code_builtin :: #force_inline proc(word: string) -> bool {
	switch word {
	case "bool", "byte", "complex64", "complex128", "error", "float32",
	     "float64", "int", "int8", "int16", "int32", "int64", "rune", "string",
	     "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any",
	     "comparable":
		return true
	}
	return false
}

@(private)
markdown_code_constant :: #force_inline proc(word: string) -> bool {
	switch word {
	case "true", "false", "iota", "nil":
		return true
	}
	return false
}

// markdown_code_go_parts splits one line into coloured runs. `block_comment`
// and `raw_string` carry a construct that runs past the end of the previous
// line. Returns the number of parts written (0 only for an empty line).
@(private)
markdown_code_go_parts :: proc(
	the: ^core.Theme,
	line: string,
	block_comment: ^bool,
	raw_string: ^bool,
	parts: []core.Rich_Part,
) -> int {
	if len(parts) == 0 {
		return 0
	}
	colors := the.colors
	keyword_color := colors.danger
	operator_color := colors.danger
	string_color := colors.success
	number_color := colors.primary
	comment_color := colors.fg_muted
	type_color := colors.warning
	// There is no purple token in the theme; mixing the accent toward danger
	// gives the reference highlighter's function/method hue from theme colors.
	function_color := core.color_mix(colors.primary, colors.danger, 0.3)
	exported_color := colors.primary
	plain_color := colors.fg
	size := the.metrics.font_body * 0.875

	n := 0
	i := 0
	for i < len(line) {
		if block_comment^ {
			start := i
			end := markdown_code_find(line, i, "*/")
			if end < 0 {
				markdown_code_push(parts, &n, line[start:], comment_color, size)
				i = len(line)
			} else {
				markdown_code_push(parts, &n, line[start:end + 2], comment_color, size)
				block_comment^ = false
				i = end + 2
			}
			continue
		}
		if raw_string^ {
			start := i
			end := markdown_code_find(line, i, "`")
			if end < 0 {
				markdown_code_push(parts, &n, line[start:], string_color, size)
				i = len(line)
			} else {
				markdown_code_push(parts, &n, line[start:end + 1], string_color, size)
				raw_string^ = false
				i = end + 1
			}
			continue
		}

		c := line[i]
		if c == '/' && i + 1 < len(line) {
			if line[i + 1] == '/' {
				markdown_code_push(parts, &n, line[i:], comment_color, size)
				i = len(line)
				continue
			}
			if line[i + 1] == '*' {
				start := i
				end := markdown_code_find(line, i + 2, "*/")
				if end < 0 {
					markdown_code_push(parts, &n, line[start:], comment_color, size)
					block_comment^ = true
					i = len(line)
				} else {
					markdown_code_push(parts, &n, line[start:end + 2], comment_color, size)
					i = end + 2
				}
				continue
			}
		}
		if c == '"' || c == '\'' {
			end := markdown_code_scan_quoted(line, i, c)
			markdown_code_push(parts, &n, line[i:end], string_color, size)
			i = end
			continue
		}
		if c == '`' {
			end := markdown_code_find(line, i + 1, "`")
			if end < 0 {
				markdown_code_push(parts, &n, line[i:], string_color, size)
				raw_string^ = true
				i = len(line)
			} else {
				markdown_code_push(parts, &n, line[i:end + 1], string_color, size)
				i = end + 1
			}
			continue
		}
		if markdown_code_is_ident_start(c) {
			j := i + 1
			for j < len(line) && markdown_code_is_ident_cont(line[j]) {
				j += 1
			}
			word := line[i:j]
			color := plain_color
			switch {
			case markdown_code_keyword(word):
				color = keyword_color
			case markdown_code_constant(word):
				color = exported_color
			case markdown_code_builtin(word):
				color = type_color
			case i > 0 && line[i - 1] == '*':
				// `*T` and `*pkg.T` name a type in a signature; the reference
				// highlighter takes that cue too.
				color = type_color
			case j < len(line) && line[j] == '(':
				color = function_color
			case c >= 'A' && c <= 'Z':
				color = exported_color
			}
			markdown_code_push(parts, &n, word, color, size)
			i = j
			continue
		}
		if markdown_code_is_digit(c) || (c == '.' && i + 1 < len(line) && markdown_code_is_digit(line[i + 1])) {
			end := markdown_code_scan_number(line, i)
			markdown_code_push(parts, &n, line[i:end], number_color, size)
			i = end
			continue
		}
		if markdown_code_is_operator(c) {
			j := i + 1
			for j < len(line) && markdown_code_is_operator(line[j]) {
				if line[j] == '/' && j + 1 < len(line) && (line[j + 1] == '/' || line[j + 1] == '*') {
					break
				}
				j += 1
			}
			markdown_code_push(parts, &n, line[i:j], operator_color, size)
			i = j
			continue
		}
		// Punctuation, spaces and anything else stay in the plain fg colour.
		j := i + 1
		for j < len(line) {
			c2 := line[j]
			if markdown_code_is_ident_start(c2) || markdown_code_is_digit(c2) ||
			   markdown_code_is_operator(c2) ||
			   c2 == '"' || c2 == '\'' || c2 == '`' {
				break
			}
			j += 1
		}
		markdown_code_push(parts, &n, line[i:j], plain_color, size)
		i = j
	}
	return n
}

// markdown_code_flush_row emits the pending rich row of a wrapped code line.
@(private)
markdown_code_flush_row :: proc(
	cx: ^core.Context,
	row: []core.Rich_Part,
	n: ^int,
	width: ^f32,
	salt: uintptr,
	rows: ^int,
	loc: runtime.Source_Code_Location,
) {
	if n^ > 0 {
		_ = core.rich_text(cx, row[:n^], 0, salt ~ uintptr(rows^ + 1), loc)
		rows^ += 1
		n^ = 0
		width^ = 0
	}
}

// markdown_code_draw_wrapped lays out the parts of one source line over as
// many rich rows as the content width needs. Breaks fall on any character
// boundary, as a clipped code editor would wrap long tokens too.
@(private)
markdown_code_draw_wrapped :: proc(
	cx: ^core.Context,
	parts: []core.Rich_Part,
	width_dip: f32,
	salt: uintptr,
	rows: ^int,
	loc: runtime.Source_Code_Location,
) {
	max_width_px := width_dip * max(cx.dpi_scale, 0.01)
	row_cap := len(parts) + 1
	raw, err := virtual.arena_alloc(cx.arena, uint(row_cap) * uint(size_of(core.Rich_Part)), uint(align_of(core.Rich_Part)))
	if err != nil || raw == nil {
		_ = core.rich_text(cx, parts, 0, salt ~ uintptr(rows^ + 1), loc)
		rows^ += 1
		return
	}
	row := ([^]core.Rich_Part)(raw_data(raw))[:row_cap]
	n := 0
	width: f32
	for part in parts {
		rest := part.text
		for len(rest) > 0 {
			available := max_width_px - width
			if core.rich_text_measure_part(cx, part, rest) <= available {
				piece := part
				piece.text = rest
				row[n] = piece
				n += 1
				width += core.rich_text_measure_part(cx, part, rest)
				rest = ""
				break
			}
			// Longest UTF-8 prefix that fits what is left of this row.
			end := 0
			for idx := 0; idx < len(rest); {
				next := idx + 1
				for next < len(rest) && (rest[next] & 0xC0) == 0x80 {
					next += 1
				}
				if core.rich_text_measure_part(cx, part, rest[:next]) > available {
					break
				}
				end = next
				idx = next
			}
			if end == 0 {
				if n > 0 {
					markdown_code_flush_row(cx, row, &n, &width, salt, rows, loc)
					continue
				}
				// One character wider than the row: let it exceed by itself.
				end = 1
				for end < len(rest) && (rest[end] & 0xC0) == 0x80 {
					end += 1
				}
			}
			piece := part
			piece.text = rest[:end]
			row[n] = piece
			n += 1
			rest = rest[end:]
			markdown_code_flush_row(cx, row, &n, &width, salt, rows, loc)
		}
	}
	markdown_code_flush_row(cx, row, &n, &width, salt, rows, loc)
}

// markdown_code_draw_line tokenizes one Go line and draws it as rich runs.
// Returns false when the caller must fall back to the plain leaf (arena
// exhaustion, or wrap mode without a usable content width).
@(private)
markdown_code_draw_line :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	line: string,
	width_dip: f32,
	wrap: bool,
	salt: uintptr,
	code_font: string,
	block_comment: ^bool,
	raw_string: ^bool,
	rows: ^int,
	loc := #caller_location,
) -> bool {
	if cx == nil || cx.arena == nil || the == nil || len(line) == 0 {
		return false
	}
	// Wrapping needs the content width, which is the block width minus the
	// code box's 8 DIP side padding. Without one, keep the old leaf.
	if wrap && width_dip <= 16 {
		return false
	}
	part_cap := len(line)
	raw, err := virtual.arena_alloc(cx.arena, uint(part_cap) * uint(size_of(core.Rich_Part)), uint(align_of(core.Rich_Part)))
	if err != nil || raw == nil {
		return false
	}
	parts := ([^]core.Rich_Part)(raw_data(raw))[:part_cap]
	n := markdown_code_go_parts(the, line, block_comment, raw_string, parts)
	if n <= 0 {
		return false
	}
	parts = parts[:n]
	if code_font != "" {
		for i := 0; i < n; i += 1 {
			parts[i].font_family = code_font
		}
	}
	if wrap {
		markdown_code_draw_wrapped(cx, parts, width_dip - 16, salt, rows, loc)
	} else {
		_ = core.rich_text(cx, parts, 0, salt ~ uintptr(rows^ + 1), loc)
		rows^ += 1
	}
	return true
}
