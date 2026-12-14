package odui_markdown

// odui:markdown — a small Markdown block parser and renderer built on the core
// box primitives.
//
// API
//
//	Block_Kind :: enum u8 { Paragraph, Heading, Bullet_Item, Ordered_Item, Quote, Code, Rule, Blank, Table, Footnote_Def }
//	Block :: struct { kind: Block_Kind, text: string, level: u8, task: bool, checked: bool, indent: u8 }  // indent = list depth
//	Inline_Kind :: enum u8 { Text, Bold, Italic, Code, Strike, Link, Math, Footnote_Ref }
//	Inline_Span :: struct { kind: Inline_Kind, text: string, url: string, display: bool }
//	Inline_Options :: struct { math: bool, notes: ^Markdown_Footnote_Table }
//	View_Options :: struct { width_dip: f32, max_blocks: int, salt: uintptr, styled: bool, math: bool }
//	View_Result :: struct { blocks: int, drawn: int, spans: int, lines: int }
//
//	markdown_parse(src: string, out: []Block) -> int
//	markdown_parse_inline(src: string, out: []Inline_Span) -> int
//	markdown_parse_inline_opts(src: string, out: []Inline_Span, opts: Inline_Options) -> int
//	markdown_inline_parts(cx: ^core.Context, spans: []Inline_Span, the: ^core.Theme) -> []core.Rich_Part
//	markdown_inline_parts_opts(cx: ^core.Context, spans: []Inline_Span, the: ^core.Theme, opts: Inline_Options) -> []core.Rich_Part
//	markdown_view(cx: ^core.Context, src: string, opts: View_Options = {}, loc := #caller_location) -> View_Result
//
// Selection helpers (selection.odin, opt-in, caller-owned state):
//	Selection, Selection_State, Selection_Range, Selection_Span, Copy_Mode
//	selection_begin(st, src, block, byte), selection_extend(...), selection_end(st)
//	selection_spans(src, blocks, sel, out) -> int
//	selection_source(src, sel) -> string
//	selection_plain_text(cx, src, sel) -> string
//	selection_copy_chord(st, cx, src, mode) -> (handled, copied)
//
// `Block.text` is always a slice into `src` (a paragraph therefore keeps the
// source line breaks; the view joins its lines with single spaces at draw
// time). Task bodies slice after their `[ ]`/`[x]` marker. The parser never
// allocates, and the view allocates from the frame arena only (joined paragraph
// text, rewritten footnote text, styled wrap rows and end rows). Heading levels
// are 1..6, an ordered item's number is its `.level` (clamped to 255, 0 is
// allowed), and every other block has level 0. `.indent` is the list nest level
// (0 at the list's edge), so nested items indent by one marker column.
//
// Supported syntax (the exact list; everything else is paragraph text):
//
//   - ATX headings: 1..6 '#' at the start of a line (optional leading spaces
//     are allowed) followed by a space or tab. The rest of the line,
//     trimmed, is the title; trailing closing hashes are not stripped.
//   - Paragraphs: a run of consecutive lines that are neither blank nor the
//     start of another construct. They become one block; the view renders them
//     as one label with single spaces between the source lines.
//   - Blank lines: end a paragraph and produce Block{.kind = .Blank}. The view
//     draws no box for them, so View_Result.blocks (parsed) can exceed
//     View_Result.drawn (boxes drawn).
//   - Bullet list items: `- `, `* ` or `+ ` at the start of a line (optional
//     leading spaces); one block per item. `[ ]`, `[x]` and `[X]` immediately
//     after the bullet mark a read-only task checkbox and are stripped from text.
//   - Ordered list items: one or more digits, then `. `; the number goes into
//     Block.level (clamped to 255) and rendering prefixes "N. ".
//   - Blockquotes: `>` at the start of a line, with one optional following
//     space stripped. One block per source line; consecutive quote lines are
//     not merged. Rendering draws a left accent bar and muted text.
//   - Fenced code: a line whose first non-space bytes are ``` opens a block;
//     the optional info string names the language, shown in the block header.
//     Go (`go`/`golang`) bodies are syntax-coloured; every other language and
//     unlabeled fences render in one foreground colour. The block runs to
//     the next line whose first non-space bytes are ``` (an unclosed fence
//     runs to the end of the source). The body keeps its indentation and line
//     breaks and renders in a padded surface box at caption size (the core
//     ships no monospace face, so "monospace-ish" means smaller).
//   - Horizontal rules: a line of at least three '-' characters with optional
//     spaces or tabs between them and nothing else.
//   - Pipe tables: a header row containing '|' followed by a delimiter row
//     with the same number of cells. Each delimiter cell is an optional ':',
//     one or more '-', and an optional ':'. The block keeps the raw table
//     source; the view draws equal-width cells with header and border styles.
//   - Footnotes: `[^id]: text` definitions are collected in source order
//     (first definition wins for a duplicate id) and rendered at the document
//     end as an ordered footnote list (`N. text`) in styled text;
//     matching `[^id]` references become a raised, smaller `[n]` in link
//     color in styled text (plain text keeps `[n]`). The id is
//     non-empty and free of '['; the single-line text must be non-empty.
//     References inside code spans/fences, escaped `\[^id]`, `![^id]`,
//     `[^id](...)`, `[^id]:` lookalikes and unmatched references stay literal.
//
// Inline markup is parsed by markdown_parse_inline into a flat run list.
// The exact supported list is:
//
//   - **bold** — a doubled asterisk pair; its body may contain italic, code,
//     strike and links, but not another bold span (bold-inside-bold is not
//     supported: the first closing '**' wins and the rest stays literal).
//   - *italic* or _italic_ — a single asterisk or underscore pair. A doubled
//     asterisk inside an italic run is skipped while looking for the closer,
//     so *a **b** c* keeps the bold as a nested Bold run. A doubled
//     underscore is NOT an opener (__bold__ stays literal).
//   - `code` — a single backtick pair. The body is taken verbatim: no inline
//     markup, escapes or doubled markers are parsed inside it. Multi-backtick
//     code spans (``code``) are not supported.
//   - ~~strike~~ — a doubled tilde pair; its body may contain nested markup.
//   - [text](url) — the text and url are taken literally (no nested brackets,
//     no inline markup inside the link text and no escaped ')' in the url);
//     text may be empty and the url is kept in Inline_Span.url.
//   - A backslash escapes the next character when it is one of
//     \ * _ ` ~ [ ] ( ), emitting that one character literally. Escapes end
//     the current text run, so neighbouring text can appear as separate
//     spans (the view draws adjacent same-style parts identically). A
//     backslash before any other character is an ordinary backslash.
//
// Unsupported and therefore literal source bytes: reference links [x][id],
// images ![alt](url) ('[' after '!' is never an opener), autolinks <url>,
// raw HTML, hard line breaks, multi-backtick code spans, nested links and
// bold-inside-bold. Unmatched or overlapping markers also stay literal: an
// opener whose closer is missing is emitted as ordinary text and scanning
// continues after its first byte.
//
// Math is opt-in through Inline_Options.math / View_Options.math; the default
// keeps every '$', '\\[' and TeX command as ordinary literal text. When it is
// on, markdown_parse_inline_opts recognizes:
//
//   - `$...$` inline math when the byte after the opener is not whitespace and
//     the byte before the closer is not whitespace. A backslash escapes the
//     dollar; any other unescaped dollar in the candidate (a '$$' pair or one
//     preceded by whitespace) invalidates it, so "$5 and $10" and "$ x$" stay
//     literal.
//   - `$$...$$` display math, and `\\[...\\]` display math, with the first
//     unescaped closer winning. Display math produced from a paragraph that is
//     itself only one display expression is drawn as a centred surface row.
//
// Empty or unmatched expressions stay literal. A Math span carries the TeX
// body in .text (delimiters stripped) and .display set for the block forms.
//
// Rendering is a deterministic producer/consumer TeX subset, not a full TeX
// engine. Group arguments ({...}) and the commands below are parsed into a
// depth-bounded AST and consumed as readable text:
//
//   - nested \frac/\dfrac/\tfrac (a/b, (a+b)/c), \sqrt with an optional
//     [index] (√(...)), and \binom (C(n,k));
//   - ^/_ with grouped bodies, primes, and \sum/\prod/\int/\oint/\bigcup.../
//     \lim-style operators with their limits;
//   - Greek/uppercase-Greek, operator, relation, arrow, delimiter and misc
//     symbol tables (α, ∑, ≤, →, ⟨, ℏ, …);
//   - \text{...} (spaces kept, one-character escapes resolved), \mathrm,
//     \mathbf, \mathit and friends;
//   - matrices and aligned rows: matrix/pmatrix/bmatrix/Bmatrix/vmatrix/
//     Vmatrix/cases/rcases, aligned/align/gathered/split/eqnarray/array
//     (cells separated by spaces, rows by "; ");
//   - \left/\right/\big-style delimiter controls, spacing commands (\, \; \:
//     \! \quad \qquad \hspace), and escaped punctuation (\{ \} \% \& \_).
//
// Unknown commands keep their literal spelling and a following group still
// renders, so no source content disappears. Nesting deeper than 32 levels is
// replaced by "…"; arena/node/run exhaustion rejects the expression and the
// caller keeps the TeX source literal. Everything allocates from the frame
// arena only. Inline math makes scripts smaller on the rich row's shared
// baseline; the centred display block raises/lowers them with per-leaf
// vertical offsets. Approximations remain: fractions are not stacked, matrix
// cells are not column-aligned, and accents use combining marks.
//
// markdown_parse_inline writes at most len(out) spans and returns how many it
// wrote (0 for a nil/empty out); it never allocates and every span text/url
// is a slice into `src`. A zero Url on a Link span means the source had an
// empty url.
//
// markdown_view opts.styled chooses the rendering mode. styled = false (the
// default) keeps today's behaviour: every paragraph/bullet/ordered/quote/
// heading is one wrapped plain-text leaf. styled = true parses each of those
// texts with markdown_parse_inline and draws word-wrapped core.rich_text rows
// inside a .Clip box of the column width. Words may span inline style runs;
// overlong words split on UTF-8 boundaries, and separator spaces never inherit
// link/underline/strike hit behavior. View_Result.spans is the total number of
// inline spans parsed and View_Result.lines the number of styled rows drawn
// (both 0 otherwise). Code fences, rules and tables are unchanged in both modes.
// Footnote definitions are skipped in place and their `[n] text` rows are
// appended after the last block. opts.math additionally recognizes TeX math
// (off by default); styled mode draws the converted runs, while the unstyled
// path replaces each expression with its plain fallback.
//
// Selection is opt-in and lives in selection.odin: callers own Selection_State
// and pass it to the drag and copy helpers, while markdown_view stays pure.
// Selection anchors are source bytes, selection_spans reports block-local byte
// ranges for highlights, and copy either keeps the Markdown source or extracts
// plain text from the parsed blocks.

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"

import core "odui:core"

// MARKDOWN_MAX_BLOCKS is the view's per-frame block budget: enough for a long
// document section, small enough to live on the stack (no frame allocation).
MARKDOWN_MAX_BLOCKS :: 256
MARKDOWN_MAX_TABLE_COLUMNS :: 16
// MARKDOWN_MAX_FOOTNOTES matches the block budget so every parsed definition
// can be listed; the table lives on markdown_view's stack.
MARKDOWN_MAX_FOOTNOTES :: MARKDOWN_MAX_BLOCKS
MARKDOWN_TASK_SIZE_DIP :: 14
MARKDOWN_TASK_ICON_DIP :: 10

Block_Kind :: enum u8 {
	Paragraph,
	Heading,
	Bullet_Item,
	Ordered_Item,
	Quote,
	Code,
	Rule,
	Blank,
	Table,
	Footnote_Def,
}

Block :: struct {
	kind:    Block_Kind,
	text:    string, // frame-lifetime slice into the source
	level:   u8,     // heading level 1..6, ordered-list number, 0 otherwise
	task:    bool,   // bullet item starts with [ ], [x], or [X]
	checked: bool,   // task item is checked
	indent:  u8,     // list nesting depth (0 at the list's edge)
	lang:    string, // Code: the fence's info string ("go"); other kinds empty
}

Inline_Kind :: enum u8 { Text, Bold, Italic, Code, Strike, Link, Math, Footnote_Ref }

// Inline_Span is one run of inline markup. `text` and `url` slice the source
// passed to markdown_parse_inline; Url is only set on Link spans. A Math span
// keeps the TeX body in `text` and sets `display` for `$$...$$`/`\\[...\\]`.
Inline_Span :: struct {
	kind:    Inline_Kind,
	text:    string,
	url:     string,
	display: bool,
}

// Inline_Options opts into syntax that is deliberately off by default. `math`
// recognizes `$...$`, `$$...$$` and `\\[...\\]` and renders a deterministic
// TeX fallback; with it false every math byte stays literal. `notes`, when
// given, resolves `[^id]` references to Footnote_Ref spans.
Inline_Options :: struct {
	math:  bool,
	notes: ^Markdown_Footnote_Table,
}

View_Options :: struct {
	width_dip:  f32,     // 0 = fill the parent
	max_width:  f32,     // 0 = uncapped; mygo's Markdown box is 760 DIP
	max_blocks: int,     // 0 = 256
	salt:       uintptr,
	styled:     bool,    // true = inline runs with word wrapping
	math:       bool,    // true = recognize TeX math and draw its fallback
	wrap_code:  bool,    // true = code lines wrap instead of clipping
	// S2 face selection for code: "" keeps the default UI face. The reference
	// viewer uses the system monospace face; the gallery passes the platform's.
	code_font:  string,
}

View_Result :: struct {
	blocks: int, // blocks parsed (Blank lines included)
	drawn:  int, // block boxes drawn (Blank excluded; footnote end rows included)
	spans:  int, // inline spans parsed (styled mode only; 0 otherwise)
	lines:  int, // styled rich-text lines drawn (0 otherwise)
}

// ---------------------------------------------------------------- parsing

// markdown_line_at returns the line at `start` without its '\n' and trailing
// '\r', plus the index of the next line (len(src) once past the end). It is a
// slice-only helper: no copying.
@(private)
markdown_line_at :: proc(src: string, start: int) -> (line: string, next: int) {
	end := start
	for end < len(src) && src[end] != '\n' {
		end += 1
	}
	line = src[start:end]
	if len(line) > 0 && line[len(line)-1] == '\r' {
		line = line[:len(line)-1]
	}
	next = end < len(src) ? end + 1 : end
	return
}

// markdown_heading_level reports the ATX heading level of `lead` (a line with
// leading spaces already removed), 0 when it is not a heading.
@(private)
markdown_heading_level :: proc(lead: string) -> int {
	h := 0
	for h < len(lead) && lead[h] == '#' {
		h += 1
	}
	if h < 1 || h > 6 || h >= len(lead) {
		return 0
	}
	if lead[h] != ' ' && lead[h] != '\t' {
		return 0
	}
	return h
}

// markdown_is_rule reports a horizontal rule: three or more '-' with only
// spaces/tabs between them.
@(private)
markdown_is_rule :: proc(line: string) -> bool {
	dashes := 0
	for ch in line {
		if ch == '-' {
			dashes += 1
		} else if ch != ' ' && ch != '\t' {
			return false
		}
	}
	return dashes >= 3
}

// markdown_ordered_number parses `digits. ` and returns the number clamped to
// 255 and the item text after the marker.
@(private)
markdown_ordered_number :: proc(line: string) -> (num: u8, text: string, ok: bool) {
	j := 0
	for j < len(line) && line[j] >= '0' && line[j] <= '9' {
		j += 1
	}
	if j == 0 || j + 1 >= len(line) || line[j] != '.' {
		return 0, "", false
	}
	if line[j+1] != ' ' && line[j+1] != '\t' {
		return 0, "", false
	}
	v := 0
	for k in 0 ..< j {
		v = v*10 + int(line[k] - '0')
		if v > 255 {
			v = 255
		}
	}
	return u8(v), line[j+2:], true
}

// markdown_footnote_def parses one `[^id]: text` definition line. The id is
// non-empty and free of '['; the trimmed single-line text must be non-empty.
@(private)
markdown_footnote_def :: proc(line: string) -> (id, text: string, ok: bool) {
	row := strings.trim_space(line)
	if !strings.has_prefix(row, "[^") {
		return "", "", false
	}
	end := 2
	for end < len(row) && row[end] != ']' {
		end += 1
	}
	if end + 1 >= len(row) || row[end] != ']' || row[end + 1] != ':' || end == 2 {
		return "", "", false
	}
	id = row[2:end]
	if strings.contains(id, "[") {
		return "", "", false
	}
	text = strings.trim_space(row[end + 2:])
	if text == "" {
		return "", "", false
	}
	return id, text, true
}

// markdown_line_starts_block reports whether a line would open a new block, so
// a paragraph stops before it. Blank lines are handled by the caller.
@(private)
markdown_line_starts_block :: proc(line: string) -> bool {
	trimmed := strings.trim_space(line)
	if trimmed == "" {
		return true
	}
	lead := strings.trim_left_space(line)
	if strings.has_prefix(lead, "```") {
		return true
	}
	if markdown_heading_level(lead) > 0 || markdown_is_rule(trimmed) {
		return true
	}
	if strings.has_prefix(trimmed, "- ") ||
	   strings.has_prefix(trimmed, "* ") ||
	   strings.has_prefix(trimmed, "+ ") {
		return true
	}
	if _, _, ok := markdown_ordered_number(trimmed); ok {
		return true
	}
	if strings.has_prefix(trimmed, ">") {
		return true
	}
	if _, _, ok := markdown_footnote_def(trimmed); ok {
		return true
	}
	return false
}

@(private)
MARKDOWN_TABLE_CELLS :: [MARKDOWN_MAX_TABLE_COLUMNS]string

// markdown_table_split splits a pipe row into trimmed source slices. Escaped
// pipes stay inside the cell; outer pipes are ignored.
@(private)
markdown_table_split :: proc(line: string, cells: ^MARKDOWN_TABLE_CELLS) -> int {
	row := strings.trim_space(line)
	if len(row) > 0 && row[0] == '|' {
		row = row[1:]
	}
	if len(row) > 0 && row[len(row)-1] == '|' {
		escapes := 0
		for k := len(row) - 2; k >= 0 && row[k] == '\\'; k -= 1 {
			escapes += 1
		}
		if escapes % 2 == 0 {
			row = row[:len(row)-1]
		}
	}
	n := 0
	start := 0
	escaped := false
	for i := 0; i <= len(row); i += 1 {
		if i == len(row) || (row[i] == '|' && !escaped) {
			if n < len(cells^) {
				cells[n] = strings.trim_space(row[start:i])
			}
			n += 1
			start = i + 1
		}
		if i < len(row) {
			if row[i] == '\\' && !escaped {
				escaped = true
			} else {
				escaped = false
			}
		}
	}
	return n
}

@(private)
markdown_table_delimiter :: proc(line: string, aligns: ^[MARKDOWN_MAX_TABLE_COLUMNS]core.Align) -> (n: int, ok: bool) {
	cells: MARKDOWN_TABLE_CELLS
	n = markdown_table_split(line, &cells)
	if n == 0 || n > MARKDOWN_MAX_TABLE_COLUMNS {
		return 0, false
	}
	for i in 0 ..< n {
		cell := cells[i]
		left := len(cell) > 0 && cell[0] == ':'
		right := len(cell) > 0 && cell[len(cell)-1] == ':'
		start := 0
		if left {
			start = 1
		}
		end := len(cell)
		if right {
			end -= 1
		}
		if end - start < 1 {
			return 0, false
		}
		for ch in cell[start:end] {
			if ch != '-' {
				return 0, false
			}
		}
		aligns[i] = left && right ? .Center : (right ? .End : .Start)
	}
	return n, true
}

// markdown_table_start validates a header row against the following delimiter
// row. It returns the column count without allocating.
@(private)
markdown_table_start :: proc(src: string, line: string, next: int) -> (columns: int, ok: bool) {
	if !strings.contains(line, "|") || next >= len(src) {
		return 0, false
	}
	cells: MARKDOWN_TABLE_CELLS
	columns = markdown_table_split(line, &cells)
	if columns == 0 || columns > MARKDOWN_MAX_TABLE_COLUMNS {
		return 0, false
	}
	delim, _ := markdown_line_at(src, next)
	aligns: [MARKDOWN_MAX_TABLE_COLUMNS]core.Align
	delim_columns, valid := markdown_table_delimiter(delim, &aligns)
	return columns, valid && delim_columns == columns
}

// markdown_parse splits `src` into blocks without allocating. It writes at
// most len(out) blocks and returns the count written (0 for an empty out).
markdown_parse :: proc(src: string, out: []Block) -> int {
	n := 0
	i := 0
	// The content column (line indent + marker width) of each open list item.
	// A nested item is at the depth of the enclosing markers whose content
	// column it reaches, not at its raw space count.
	list_columns: [32]int
	list_open := 0
	for i < len(src) && n < len(out) {
		line_start := i
		line, next := markdown_line_at(src, i)
		i = next

		trimmed := strings.trim_space(line)
		if trimmed == "" {
			out[n] = Block{kind = .Blank}
			n += 1
			continue
		}

		lead := strings.trim_left_space(line)
		line_indent := len(line) - len(lead)
		// A block at the edge of the list closes it; an indented paragraph
		// inside an item keeps the stack.
		if line_indent == 0 && !strings.has_prefix(trimmed, "- ") &&
		   !strings.has_prefix(trimmed, "* ") && !strings.has_prefix(trimmed, "+ ") {
			if _, _, ordered := markdown_ordered_number(trimmed); !ordered {
				list_open = 0
			}
		}
		if strings.has_prefix(lead, "```") {
			// Fenced code: keep the raw body slice (indentation and breaks).
			body_start := i
			body_end := i
			for i < len(src) {
				s := i
				l, nx := markdown_line_at(src, i)
				i = nx
				if strings.has_prefix(strings.trim_left_space(l), "```") {
					break
				}
				body_end = s + len(l)
			}
			text := ""
			if body_end > body_start {
				text = src[body_start:body_end]
			}
			// The fence's info string names the language ("```go").
			info := strings.trim_space(lead[3:])
			if sp := strings.index_byte(info, ' '); sp > 0 {
				info = info[:sp]
			}
			out[n] = Block{kind = .Code, text = text, lang = info}
			n += 1
			continue
		}

		if h := markdown_heading_level(lead); h > 0 {
			rest := strings.trim_left_space(lead[h:])
			out[n] = Block{kind = .Heading, text = strings.trim_space(rest), level = u8(h)}
			n += 1
			continue
		}

		if markdown_is_rule(trimmed) {
			out[n] = Block{kind = .Rule}
			n += 1
			continue
		}

	if strings.has_prefix(trimmed, "- ") ||
	   strings.has_prefix(trimmed, "* ") ||
	   strings.has_prefix(trimmed, "+ ") {
		text := strings.trim_space(trimmed[2:])
		task := false
		checked := false
		if len(text) >= 3 && text[0] == '[' && text[2] == ']' &&
		   (text[1] == ' ' || text[1] == 'x' || text[1] == 'X') &&
		   (len(text) == 3 || text[3] == ' ' || text[3] == '\t') {
			task = true
			checked = text[1] != ' '
			text = strings.trim_space(text[3:])
		}
		for list_open > 0 && line_indent < list_columns[list_open - 1] {
			list_open -= 1
		}
		depth := list_open
		if list_open < len(list_columns) {
			list_columns[list_open] = line_indent + 2
			list_open += 1
		}
		out[n] = Block{kind = .Bullet_Item, text = text, task = task, checked = checked, indent = u8(clamp(depth, 0, 255))}
		n += 1
		continue
	}

		if num, rest, ok := markdown_ordered_number(trimmed); ok {
			digits := 0
			for digits < len(trimmed) && trimmed[digits] >= '0' && trimmed[digits] <= '9' {
				digits += 1
			}
			for list_open > 0 && line_indent < list_columns[list_open - 1] {
				list_open -= 1
			}
			depth := list_open
			if list_open < len(list_columns) {
				list_columns[list_open] = line_indent + digits + 2
				list_open += 1
			}
			out[n] = Block{kind = .Ordered_Item, text = strings.trim_space(rest), level = num, indent = u8(clamp(depth, 0, 255))}
			n += 1
			continue
		}

		if strings.has_prefix(trimmed, ">") {
			rest := trimmed[1:]
			if len(rest) > 0 && (rest[0] == ' ' || rest[0] == '\t') {
				rest = rest[1:]
			}
			out[n] = Block{kind = .Quote, text = strings.trim_space(rest)}
			n += 1
			continue
		}

		if _, _, ok := markdown_footnote_def(trimmed); ok {
			out[n] = Block{kind = .Footnote_Def, text = trimmed}
			n += 1
			continue
		}

		if _, ok := markdown_table_start(src, line, i); ok {
			delim_start := i
			delim, after_delim := markdown_line_at(src, i)
			i = after_delim
			end := delim_start + len(delim)
			for i < len(src) {
				s := i
				l, nx := markdown_line_at(src, i)
				if markdown_line_starts_block(l) {
					break
				}
				i = nx
				end = s + len(l)
			}
			out[n] = Block{kind = .Table, text = strings.trim_space(src[line_start:end])}
			n += 1
			continue
		}

		// Paragraph: absorb following non-blank, non-block lines. The text stays
		// the raw source span; the view normalizes its breaks into spaces.
		start := line_start
		end := line_start + len(line)
		for i < len(src) {
			s := i
			l, nx := markdown_line_at(src, i)
			_, table_ok := markdown_table_start(src, l, nx)
			if markdown_line_starts_block(l) || table_ok {
				break
			}
			i = nx
			end = s + len(l)
		}
		out[n] = Block{kind = .Paragraph, text = strings.trim_space(src[start:end])}
		n += 1
	}
	return n
}

// ---------------------------------------------------------------- inline parsing

// markdown_inline_escapable reports whether a backslash before `ch` is a
// markup escape (as opposed to an ordinary backslash).
@(private)
markdown_inline_escapable :: proc(ch: u8) -> bool {
	switch ch {
	case '\\', '*', '_', '`', '~', '[', ']', '(', ')':
		return true
	}
	return false
}

// markdown_inline_find looks for `marker` in src[from:end], skipping escaped
// bytes and (for non-code markers) complete backtick spans, so markup inside a
// code span never closes an outer marker. For a single '*' it also skips a
// '**' pair, which lets italic contain bold. Returns -1 when there is no
// closer in the range.
@(private)
markdown_inline_find :: proc(src: string, from, end: int, marker: string) -> int {
	i := from
	for i < end {
		c := src[i]
		if c == '\\' && i + 1 < end && markdown_inline_escapable(src[i+1]) {
			i += 2
			continue
		}
		if marker == "`" {
			if c == '`' {
				return i
			}
			i += 1
			continue
		}
		if c == '`' {
			j := i + 1
			for j < end && src[j] != '`' {
				j += 1
			}
			// Skip the whole span when it is closed; an unmatched backtick is
			// just one more content byte.
			i = j < end ? j + 1 : i + 1
			continue
		}
		if len(marker) == 2 {
			if i + 1 < end && c == marker[0] && src[i+1] == marker[1] {
				return i
			}
		} else if c == marker[0] {
			if marker == "*" && i + 1 < end && src[i+1] == '*' {
				i += 2
				continue
			}
			return i
		}
		i += 1
	}
	return -1
}

@(private)
markdown_inline_depth_limit :: 16

// markdown_inline_emit appends a span when there is room and it carries
// something. Empty plain runs are dropped; an empty link text still keeps its
// url.
@(private)
markdown_inline_emit :: proc(out: []Inline_Span, n: ^int, kind: Inline_Kind, text, url: string, display := false) {
	if n^ >= len(out) {
		return
	}
	if text == "" && url == "" {
		return
	}
	out[n^] = Inline_Span{kind = kind, text = text, url = url, display = display}
	n^ += 1
}

// ---------------------------------------------------------------- math parsing

// markdown_math_space reports the bytes that delimit an inline math run: a '$'
// after one of them is not a closer, and a '$' before one is not an opener.
@(private)
markdown_math_space :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
}

// markdown_math_find_dollar_inline returns the index of the closing '$' for an
// inline run starting at `from`, or -1. Escaped dollars are skipped, and a
// closer must not be preceded by whitespace. Any other unescaped '$' (a `$$`
// pair or a space-preceded dollar) cannot live inside inline math, so it
// invalidates the whole candidate instead of being skipped; that is what keeps
// prose like "$5 and $10" literal.
@(private)
markdown_math_find_dollar_inline :: proc(src: string, from, end: int) -> int {
	i := from
	for i < end {
		c := src[i]
		if c == '\\' {
			i += 2
			continue
		}
		if c == '$' {
			if i > from && !markdown_math_space(src[i-1]) && !(i + 1 < end && src[i+1] == '$') {
				return i
			}
			return -1
		}
		i += 1
	}
	return -1
}

// markdown_math_find_dollar_display returns the index of the closing '$$' for
// a display run starting at `from`, or -1.
@(private)
markdown_math_find_dollar_display :: proc(src: string, from, end: int) -> int {
	i := from
	for i + 1 < end {
		if src[i] == '\\' {
			i += 2
			continue
		}
		if src[i] == '$' && src[i+1] == '$' {
			return i
		}
		i += 1
	}
	return -1
}

// markdown_math_find_bracket returns the index of the closing '\]' for a
// `\[` display run starting at `from`, or -1. Doubled backslashes are skipped.
@(private)
markdown_math_find_bracket :: proc(src: string, from, end: int) -> int {
	i := from
	for i < end {
		if src[i] == '\\' {
			if i + 1 < end && src[i+1] == ']' {
				return i
			}
			i += 2
			continue
		}
		i += 1
	}
	return -1
}

// markdown_inline_range parses src[start:end] emitting spans of `base` kind
// for ordinary text. Nested constructs recurse with their own base kind; the
// ranges shrink strictly, and `depth` (bounded) only guards pathological
// input. `math` enables the TeX delimiters; the default parser leaves them out.
@(private)
markdown_inline_range :: proc(src: string, start, end: int, base: Inline_Kind, out: []Inline_Span, n: ^int, depth: int, math: bool, notes: ^Markdown_Footnote_Table) {
	if start >= end {
		return
	}
	run := start
	i := start
	for i < end {
		c := src[i]

		if math {
			if c == '\\' && i + 1 < end && src[i+1] == '[' {
				if close := markdown_math_find_bracket(src, i + 2, end); close >= 0 && strings.trim_space(src[i+2:close]) != "" {
					if i > run {
						markdown_inline_emit(out, n, base, src[run:i], "")
					}
					markdown_inline_emit(out, n, .Math, src[i+2:close], "", true)
					i = close + 2
					run = i
					continue
				}
				// An unmatched \[ keeps both bytes literal instead of acting as
				// the ordinary '[' escape.
				i += 2
				continue
			}
			if c == '$' {
				display := i + 1 < end && src[i+1] == '$'
				if display {
					if close := markdown_math_find_dollar_display(src, i + 2, end); close >= 0 && strings.trim_space(src[i+2:close]) != "" {
						if i > run {
							markdown_inline_emit(out, n, base, src[run:i], "")
						}
						markdown_inline_emit(out, n, .Math, src[i+2:close], "", true)
						i = close + 2
						run = i
						continue
					}
					// Leave the unmatched '$$' source bytes in the current run
					// and do not reinterpret its second '$' as an opener.
					i += 2
					continue
				}
				if i + 1 < end && !markdown_math_space(src[i+1]) {
					if close := markdown_math_find_dollar_inline(src, i + 1, end); close >= 0 {
						if i > run {
							markdown_inline_emit(out, n, base, src[run:i], "")
						}
						markdown_inline_emit(out, n, .Math, src[i+1:close], "")
						i = close + 1
						run = i
						continue
					}
				}
				i += 1
				continue
			}
			if c == '\\' && i + 1 < end && src[i+1] == '$' {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_emit(out, n, base, "$", "")
				i += 2
				run = i
				continue
			}
		}

		if c == '\\' && i + 1 < end && markdown_inline_escapable(src[i+1]) {
			if i > run {
				markdown_inline_emit(out, n, base, src[run:i], "")
			}
			markdown_inline_emit(out, n, base, src[i+1:i+2], "")
			i += 2
			run = i
			continue
		}

		if c == '`' {
			if close := markdown_inline_find(src, i + 1, end, "`"); close >= 0 {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_emit(out, n, .Code, src[i+1:close], "")
				i = close + 1
				run = i
				continue
			}
			i += 1
			continue
		}

		if c == '[' && notes != nil {
			if close, idx := markdown_footnote_ref(src, i, notes); close >= 0 && close < end {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_emit(out, n, .Footnote_Ref, src[i+2:close], "")
				i = close + 1
				run = i
				continue
			}
		}

		if c == '[' {
			// '[' right after '!' is an image, which is not supported: keep the
			// bracket literal so the whole image source stays text.
			is_image := i > 0 && src[i-1] == '!'
			if !is_image {
				if close := markdown_inline_find(src, i + 1, end, "]"); close >= 0 && close + 1 < end && src[close+1] == '(' {
					if url_end := markdown_inline_find(src, close + 2, end, ")"); url_end >= 0 {
						if i > run {
							markdown_inline_emit(out, n, base, src[run:i], "")
						}
						markdown_inline_emit(out, n, .Link, src[i+1:close], src[close+2:url_end])
						i = url_end + 1
						run = i
						continue
					}
				}
			}
			i += 1
			continue
		}

		if c == '*' && i + 1 < end && src[i+1] == '*' {
			close := -1
			if depth < markdown_inline_depth_limit {
				close = markdown_inline_find(src, i + 2, end, "**")
			}
			if close >= 0 {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_range(src, i + 2, close, .Bold, out, n, depth + 1, math, notes)
				i = close + 2
				run = i
				continue
			}
			i += 1
			continue
		}

		if c == '*' {
			close := markdown_inline_find(src, i + 1, end, "*")
			if close >= 0 && depth < markdown_inline_depth_limit {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_range(src, i + 1, close, .Italic, out, n, depth + 1, math, notes)
				i = close + 1
				run = i
				continue
			}
			i += 1
			continue
		}

		if c == '_' {
			// A lone underscore is italic; '__' is not an opener, and neither
			// is an underscore that sits next to another one.
			if i + 1 < end && src[i+1] != '_' && !(i > 0 && src[i-1] == '_') {
				if close := markdown_inline_find(src, i + 1, end, "_"); close >= 0 && depth < markdown_inline_depth_limit {
					if i > run {
						markdown_inline_emit(out, n, base, src[run:i], "")
					}
					markdown_inline_range(src, i + 1, close, .Italic, out, n, depth + 1, math, notes)
					i = close + 1
					run = i
					continue
				}
			}
			i += 1
			continue
		}

		if c == '~' && i + 1 < end && src[i+1] == '~' {
			close := -1
			if depth < markdown_inline_depth_limit {
				close = markdown_inline_find(src, i + 2, end, "~~")
			}
			if close >= 0 {
				if i > run {
					markdown_inline_emit(out, n, base, src[run:i], "")
				}
				markdown_inline_range(src, i + 2, close, .Strike, out, n, depth + 1, math, notes)
				i = close + 2
				run = i
				continue
			}
			i += 1
			continue
		}

		i += 1
	}
	if end > run {
		markdown_inline_emit(out, n, base, src[run:end], "")
	}
}

// markdown_parse_inline splits `src` into inline spans without allocating. It
// writes at most len(out) spans and returns the count written (0 for an empty
// out). See the module header for the exact supported syntax.
markdown_parse_inline :: proc(src: string, out: []Inline_Span) -> int {
	return markdown_parse_inline_opts(src, out, Inline_Options{})
}

// markdown_parse_inline_opts is markdown_parse_inline with explicit options;
// Inline_Options.math opts into the TeX delimiters and Math spans.
markdown_parse_inline_opts :: proc(src: string, out: []Inline_Span, opts: Inline_Options) -> int {
	if len(out) == 0 || src == "" {
		return 0
	}
	n := 0
	markdown_inline_range(src, 0, len(src), .Text, out, &n, 0, opts.math, opts.notes)
	return n
}


// ---------------------------------------------------------------- math fallback

// Math_Run_Kind separates ordinary math text from the smaller script runs.
// Inline math scripts are smaller raised/lowered rich parts (Rich_Part.y_off_dip);
// the display block draws each run as its own leaf and offsets Super/Sub
// vertically by translate.
@(private)
Math_Run_Kind :: enum u8 { Normal, Super, Sub }

// Math_Text_Style is the face a run asks for: ordinary math stays upright,
// \mathbf requests bold, \mathit italic. \mathrm and \text stay upright.
@(private)
Math_Text_Style :: enum u8 { Roman, Bold, Italic }

@(private)
Math_Run :: struct {
	text:  string,
	kind:  Math_Run_Kind,
	style: Math_Text_Style,
	start: int,
}

// Math_Out builds runs into one arena buffer. `start` is the run's offset in
// the buffer, which lets adjacent same-kind emits extend one run instead of
// growing the part count.
@(private)
Math_Out :: struct {
	runs:     []Math_Run,
	buf:      []u8,
	n:        int,
	w:        int,
	overflow: bool,
}

@(private)
math_emit :: proc(o: ^Math_Out, text: string, kind: Math_Run_Kind, style: Math_Text_Style) {
	if text == "" || o.overflow {
		return
	}
	if o.w + len(text) > len(o.buf) || o.n >= len(o.runs) {
		o.overflow = true
		return
	}
	start := o.w
	copy(o.buf[o.w:], text)
	o.w += len(text)
	if o.n > 0 {
		prev := &o.runs[o.n-1]
		if prev.kind == kind && prev.style == style && prev.start + len(prev.text) == start {
			prev.text = string(o.buf[prev.start:o.w])
			return
		}
	}
	o.runs[o.n] = Math_Run{text = string(o.buf[start:o.w]), kind = kind, style = style, start = start}
	o.n += 1
}

@(private)
math_ascii_letter :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

// math_close_brace returns the matching '}' for the group opened just before
// `from`, or -1. Backslash pairs are skipped.
@(private)
math_close_brace :: proc(tex: string, from, end: int) -> int {
	depth := 1
	i := from
	for i < end {
		if tex[i] == '\\' {
			i += 2
			continue
		}
		if tex[i] == '{' {
			depth += 1
		} else if tex[i] == '}' {
			depth -= 1
			if depth == 0 {
				return i
			}
		}
		i += 1
	}
	return -1
}

@(private)
math_symbol :: proc(name: string) -> (string, bool) {
	switch name {
	case "alpha":
		return "α", true
	case "beta":
		return "β", true
	case "gamma":
		return "γ", true
	case "delta":
		return "δ", true
	case "epsilon", "varepsilon":
		return "ε", true
	case "zeta":
		return "ζ", true
	case "eta":
		return "η", true
	case "theta", "vartheta":
		return "θ", true
	case "iota":
		return "ι", true
	case "kappa":
		return "κ", true
	case "lambda":
		return "λ", true
	case "mu":
		return "μ", true
	case "nu":
		return "ν", true
	case "xi":
		return "ξ", true
	case "pi":
		return "π", true
	case "rho":
		return "ρ", true
	case "sigma":
		return "σ", true
	case "tau":
		return "τ", true
	case "upsilon":
		return "υ", true
	case "phi", "varphi":
		return "φ", true
	case "chi":
		return "χ", true
	case "psi":
		return "ψ", true
	case "omega":
		return "ω", true
	case "Gamma":
		return "Γ", true
	case "Delta":
		return "Δ", true
	case "Theta":
		return "Θ", true
	case "Lambda":
		return "Λ", true
	case "Xi":
		return "Ξ", true
	case "Pi":
		return "Π", true
	case "Sigma":
		return "Σ", true
	case "Phi":
		return "Φ", true
	case "Psi":
		return "Ψ", true
	case "Omega":
		return "Ω", true
	case "sum":
		return "∑", true
	case "prod":
		return "∏", true
	case "int":
		return "∫", true
	case "oint":
		return "∮", true
	case "partial":
		return "∂", true
	case "nabla":
		return "∇", true
	case "infty":
		return "∞", true
	case "pm":
		return "±", true
	case "mp":
		return "∓", true
	case "times":
		return "×", true
	case "div":
		return "÷", true
	case "cdot":
		return "·", true
	case "ast":
		return "∗", true
	case "star":
		return "⋆", true
	case "circ":
		return "∘", true
	case "bullet":
		return "•", true
	case "le", "leq":
		return "≤", true
	case "ge", "geq":
		return "≥", true
	case "ne", "neq":
		return "≠", true
	case "approx":
		return "≈", true
	case "equiv":
		return "≡", true
	case "sim":
		return "∼", true
	case "propto":
		return "∝", true
	case "to", "rightarrow":
		return "→", true
	case "leftarrow":
		return "←", true
	case "leftrightarrow":
		return "↔", true
	case "Rightarrow", "implies":
		return "⇒", true
	case "Leftarrow":
		return "⇐", true
	case "Leftrightarrow", "iff":
		return "⇔", true
	case "mapsto":
		return "↦", true
	case "in":
		return "∈", true
	case "notin":
		return "∉", true
	case "ni":
		return "∋", true
	case "subset":
		return "⊂", true
	case "supset":
		return "⊃", true
	case "subseteq":
		return "⊆", true
	case "supseteq":
		return "⊇", true
	case "cup":
		return "∪", true
	case "cap":
		return "∩", true
	case "emptyset":
		return "∅", true
	case "forall":
		return "∀", true
	case "exists":
		return "∃", true
	case "neg":
		return "¬", true
	case "land":
		return "∧", true
	case "lor":
		return "∨", true
	case "therefore":
		return "∴", true
	case "angle":
		return "∠", true
	case "perp":
		return "⊥", true
	case "parallel":
		return "∥", true
	case "degree":
		return "°", true
	case "prime":
		return "′", true
	case "ldots", "dots":
		return "…", true
	case "cdots":
		return "⋯", true
	case "vdots":
		return "⋮", true
	case "ddots":
		return "⋱", true
	case "omicron":
		return "ο", true
	case "varkappa":
		return "ϰ", true
	case "varpi":
		return "ϖ", true
	case "varrho":
		return "ϱ", true
	case "varsigma":
		return "ς", true
	case "Upsilon":
		return "Υ", true
	case "Alpha":
		return "Α", true
	case "Beta":
		return "Β", true
	case "Epsilon":
		return "Ε", true
	case "Zeta":
		return "Ζ", true
	case "Eta":
		return "Η", true
	case "Iota":
		return "Ι", true
	case "Kappa":
		return "Κ", true
	case "Mu":
		return "Μ", true
	case "Nu":
		return "Ν", true
	case "Omicron":
		return "Ο", true
	case "Rho":
		return "Ρ", true
	case "Tau":
		return "Τ", true
	case "Chi":
		return "Χ", true
	case "aleph":
		return "ℵ", true
	case "beth":
		return "ℶ", true
	case "gimel":
		return "ℷ", true
	case "daleth":
		return "ℸ", true
	case "hbar":
		return "ℏ", true
	case "ell":
		return "ℓ", true
	case "Re":
		return "ℜ", true
	case "Im":
		return "ℑ", true
	case "wp":
		return "℘", true
	case "varnothing":
		return "∅", true
	case "oplus":
		return "⊕", true
	case "ominus":
		return "⊖", true
	case "otimes":
		return "⊗", true
	case "oslash":
		return "⊘", true
	case "odot":
		return "⊙", true
	case "sqcup":
		return "⊔", true
	case "sqcap":
		return "⊓", true
	case "uplus":
		return "⊎", true
	case "wedge":
		return "∧", true
	case "vee":
		return "∨", true
	case "setminus":
		return "∖", true
	case "backslash":
		return "∖", true
	case "wr":
		return "≀", true
	case "diamond":
		return "⋄", true
	case "triangle":
		return "△", true
	case "bigtriangleup":
		return "△", true
	case "bigtriangledown":
		return "▽", true
	case "simeq":
		return "≃", true
	case "cong":
		return "≅", true
	case "ll":
		return "≪", true
	case "gg":
		return "≫", true
	case "prec":
		return "≺", true
	case "succ":
		return "≻", true
	case "preceq":
		return "⪯", true
	case "succeq":
		return "⪰", true
	case "sqsubset":
		return "⊏", true
	case "sqsupset":
		return "⊐", true
	case "sqsubseteq":
		return "⊑", true
	case "sqsupseteq":
		return "⊒", true
	case "owns":
		return "∋", true
	case "mid":
		return "∣", true
	case "nmid":
		return "∤", true
	case "nparallel":
		return "∦", true
	case "models":
		return "⊨", true
	case "vdash":
		return "⊢", true
	case "dashv":
		return "⊣", true
	case "asymp":
		return "≍", true
	case "doteq":
		return "≐", true
	case "bowtie":
		return "⋈", true
	case "smile":
		return "⌣", true
	case "frown":
		return "⌢", true
	case "longleftarrow":
		return "⟵", true
	case "longrightarrow":
		return "⟶", true
	case "longleftrightarrow":
		return "⟷", true
	case "Longleftarrow":
		return "⟸", true
	case "Longrightarrow":
		return "⟹", true
	case "Longleftrightarrow":
		return "⟺", true
	case "uparrow":
		return "↑", true
	case "downarrow":
		return "↓", true
	case "updownarrow":
		return "↕", true
	case "Uparrow":
		return "⇑", true
	case "Downarrow":
		return "⇓", true
	case "Updownarrow":
		return "⇕", true
	case "nearrow":
		return "↗", true
	case "searrow":
		return "↘", true
	case "swarrow":
		return "↙", true
	case "nwarrow":
		return "↖", true
	case "hookrightarrow":
		return "↪", true
	case "hookleftarrow":
		return "↩", true
	case "twoheadrightarrow":
		return "↠", true
	case "rightleftharpoons":
		return "⇌", true
	case "rightharpoonup":
		return "⇀", true
	case "rightharpoondown":
		return "⇁", true
	case "leftharpoonup":
		return "↼", true
	case "leftharpoondown":
		return "↽", true
	case "nexists":
		return "∄", true
	case "lnot":
		return "¬", true
	case "because":
		return "∵", true
	case "top":
		return "⊤", true
	case "bot":
		return "⊥", true
	case "measuredangle":
		return "∡", true
	case "square":
		return "□", true
	case "blacksquare":
		return "■", true
	case "clubsuit":
		return "♣", true
	case "diamondsuit":
		return "♦", true
	case "heartsuit":
		return "♥", true
	case "spadesuit":
		return "♠", true
	case "flat":
		return "♭", true
	case "natural":
		return "♮", true
	case "sharp":
		return "♯", true
	case "backprime":
		return "‵", true
	case "dotsb", "dotsi":
		return "⋯", true
	case "dotsc", "dotso":
		return "…", true
	case "colon":
		return ":", true
	case "checkmark":
		return "✓", true
	case "dag":
		return "†", true
	case "ddag":
		return "‡", true
	case "S":
		return "§", true
	case "P":
		return "¶", true
	case "copyright":
		return "©", true
	case "pounds":
		return "£", true
	case "euro":
		return "€", true
	case "cent":
		return "¢", true
	case "yen":
		return "¥", true
	case "textregistered":
		return "®", true
	case "trademark":
		return "™", true
	case "coprod":
		return "∐", true
	case "iint":
		return "∬", true
	case "iiint":
		return "∭", true
	case "oiint":
		return "∯", true
	case "bigcup":
		return "⋃", true
	case "bigcap":
		return "⋂", true
	case "bigsqcup":
		return "⨆", true
	case "bigvee":
		return "⋁", true
	case "bigwedge":
		return "⋀", true
	case "bigoplus":
		return "⨁", true
	case "bigotimes":
		return "⨂", true
	case "bigodot":
		return "⨀", true
	case "biguplus":
		return "⨄", true
	case "langle":
		return "⟨", true
	case "rangle":
		return "⟩", true
	case "lceil":
		return "⌈", true
	case "rceil":
		return "⌉", true
	case "lfloor":
		return "⌊", true
	case "rfloor":
		return "⌋", true
	case "lbrace":
		return "{", true
	case "rbrace":
		return "}", true
	case "lbrack":
		return "[", true
	case "rbrack":
		return "]", true
	case "lvert", "rvert", "vert":
		return "|", true
	case "lVert", "rVert", "Vert":
		return "‖", true
	case "backepsilon":
		return "϶", true
	case "quad":
		return "  ", true
	case "qquad":
		return "    ", true
	case "enspace", "thinspace", "medspace", "thickspace", "space", "nobreakspace":
		return " ", true
	case "negthinspace":
		return "", true
	case "log", "ln", "lg", "exp", "sin", "cos", "tan", "cot", "sec", "csc",
	     "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "coth", "det",
	     "dim", "ker", "hom", "arg", "deg", "gcd", "Pr", "mod", "bmod", "max",
	     "min", "sup", "inf", "lim", "liminf", "limsup", "injlim", "projlim":
		return name, true
	}
	return "", false
}

// ---------------------------------------------------------------- math parser
//
// The TeX fallback is a deterministic producer/consumer pair: mp_parse_row
// builds a compact AST from the source bytes, then math_render_node walks it
// into Math_Run parts. Every node, run and byte lives in the frame arena; an
// unknown command is kept as literal text, and every recursion is bounded by
// MP_MAX_DEPTH so hostile input cannot exhaust the stack.

@(private)
MP_MAX_DEPTH :: 32

@(private)
Math_Node_Kind :: enum u8 {
	Row,
	Text,
	Space,
	Fraction,
	Root,
	Binom,
	Script,
	Matrix,
	Styled,
	Accent,
}

// Math_Node is one AST node. Child nodes form a singly linked list through
// `first`/`last`/`next`; `a`, `b`, `c` hold construct operands. -1 means none.
@(private)
Math_Node :: struct {
	kind:    Math_Node_Kind,
	style:   Math_Text_Style,
	display: bool,
	space:   u8,
	text:    string,
	first:   int,
	last:    int,
	next:    int,
	a:       int,
	b:       int,
	c:       int,
}

@(private)
Math_Stop :: enum u8 { Top, Brace, Cell }

@(private)
Math_Parser :: struct {
	src:      string,
	pos:      int,
	end:      int,
	nodes:    []Math_Node,
	n:        int,
	overflow: bool,
}

@(private)
mp_new :: proc(p: ^Math_Parser, kind: Math_Node_Kind) -> int {
	if p.overflow || p.n >= len(p.nodes) {
		p.overflow = true
		return -1
	}
	i := p.n
	p.n += 1
	p.nodes[i] = Math_Node{
		kind  = kind,
		first = -1,
		last  = -1,
		next  = -1,
		a     = -1,
		b     = -1,
		c     = -1,
	}
	return i
}

@(private)
mp_empty_row :: proc(p: ^Math_Parser) -> int {
	return mp_new(p, .Row)
}

@(private)
mp_text :: proc(p: ^Math_Parser, text: string, style: Math_Text_Style) -> int {
	i := mp_new(p, .Text)
	if i >= 0 {
		p.nodes[i].text = text
		p.nodes[i].style = style
	}
	return i
}

@(private)
mp_space :: proc(p: ^Math_Parser, count: u8) -> int {
	i := mp_new(p, .Space)
	if i >= 0 {
		p.nodes[i].space = count
	}
	return i
}

@(private)
mp_add_child :: proc(p: ^Math_Parser, row, child: int) {
	if row < 0 || child < 0 {
		return
	}
	r := &p.nodes[row]
	if r.first < 0 {
		r.first = child
	} else {
		p.nodes[r.last].next = child
	}
	r.last = child
}

// math_special_char ends an ordinary math text run; those bytes start a
// command, group, script or alignment cell.
@(private)
math_special_char :: proc(ch: u8) -> bool {
	switch ch {
	case '\\', '{', '}', '^', '_', '\'', '&', '%', '$', '#', '~':
		return true
	}
	return false
}

@(private)
mp_skip_ws :: proc(p: ^Math_Parser) {
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			p.pos += 1
		} else {
			break
		}
	}
}

@(private)
mp_at_end_env :: proc(p: ^Math_Parser) -> bool {
	if p.pos + 4 > p.end {
		return false
	}
	if !(p.src[p.pos] == '\\' && p.src[p.pos+1] == 'e' && p.src[p.pos+2] == 'n' && p.src[p.pos+3] == 'd') {
		return false
	}
	return p.pos + 4 < p.end && p.src[p.pos+4] == '{'
}

@(private)
mp_skip_command :: proc(p: ^Math_Parser) {
	p.pos += 1
	if p.pos >= p.end {
		return
	}
	if math_ascii_letter(p.src[p.pos]) {
		for p.pos < p.end && math_ascii_letter(p.src[p.pos]) {
			p.pos += 1
		}
	} else {
		p.pos += 1
	}
}

@(private)
mp_parse_slice :: proc(p: ^Math_Parser, start, stop, depth: int) -> int {
	if depth > MP_MAX_DEPTH {
		return mp_text(p, "…", .Roman)
	}
	save_pos, save_end := p.pos, p.end
	p.pos, p.end = start, stop
	row := mp_parse_row(p, depth, .Top)
	p.pos, p.end = save_pos, save_end
	return row
}

@(private)
mp_parse_group :: proc(p: ^Math_Parser, depth: int) -> int {
	if p.pos >= p.end || p.src[p.pos] != '{' {
		return mp_empty_row(p)
	}
	if depth > MP_MAX_DEPTH {
		close := math_close_brace(p.src, p.pos + 1, p.end)
		p.pos = close < 0 ? p.end : close + 1
		return mp_text(p, "…", .Roman)
	}
	p.pos += 1
	row := mp_parse_row(p, depth, .Brace)
	if p.pos < p.end && p.src[p.pos] == '}' {
		p.pos += 1
	}
	return row
}

// mp_parse_arg reads one TeX argument: a {...} group, one command, or one
// rune. Leading spaces are skipped. At the depth limit the argument is skipped
// without recursion and replaced by a visible ellipsis.
@(private)
mp_parse_arg :: proc(p: ^Math_Parser, depth: int) -> int {
	mp_skip_ws(p)
	if p.pos >= p.end {
		return mp_empty_row(p)
	}
	c := p.src[p.pos]
	if c == '{' {
		return mp_parse_group(p, depth)
	}
	if depth > MP_MAX_DEPTH {
		if c == '\\' {
			mp_skip_command(p)
		} else {
			p.pos += 1
			for p.pos < p.end && (p.src[p.pos] & 0xC0) == 0x80 {
				p.pos += 1
			}
		}
		return mp_text(p, "…", .Roman)
	}
	if c == '\\' {
		return mp_parse_command(p, depth)
	}
	if c == '}' || c == '&' || c == '^' || c == '_' {
		return mp_empty_row(p)
	}
	j := p.pos + 1
	for j < p.end && (p.src[j] & 0xC0) == 0x80 {
		j += 1
	}
	text := p.src[p.pos:j]
	p.pos = j
	return mp_text(p, text, .Roman)
}

@(private)
mp_parse_atom :: proc(p: ^Math_Parser, depth: int, stop: Math_Stop) -> int {
	if p.pos >= p.end {
		return -1
	}
	c := p.src[p.pos]
	if c == '{' {
		return mp_parse_group(p, depth + 1)
	}
	if c == '\\' {
		return mp_parse_command(p, depth)
	}
	if c == '~' {
		p.pos += 1
		return mp_space(p, 1)
	}
	if c == '$' || c == '#' {
		p.pos += 1
		return mp_text(p, p.src[p.pos-1:p.pos], .Roman)
	}
	if c == '}' {
		if stop != .Top {
			return -1
		}
		p.pos += 1
		return mp_text(p, "}", .Roman)
	}
	if c == '&' {
		p.pos += 1
		return mp_text(p, "&", .Roman)
	}
	start := p.pos
	for p.pos < p.end {
		ch := p.src[p.pos]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' {
			break
		}
		if math_special_char(ch) {
			break
		}
		p.pos += 1
	}
	if p.pos == start {
		p.pos += 1
	}
	return mp_text(p, p.src[start:p.pos], .Roman)
}

@(private)
mp_attach_script :: proc(p: ^Math_Parser, base: int, is_super: bool, arg: int) -> int {
	b := base
	if b < 0 {
		b = mp_empty_row(p)
	}
	if b >= 0 && p.nodes[b].kind == .Script {
		if is_super && p.nodes[b].b < 0 {
			p.nodes[b].b = arg
			return b
		}
		if !is_super && p.nodes[b].c < 0 {
			p.nodes[b].c = arg
			return b
		}
	}
	s := mp_new(p, .Script)
	if s < 0 {
		return b
	}
	p.nodes[s].a = b
	if is_super {
		p.nodes[s].b = arg
	} else {
		p.nodes[s].c = arg
	}
	return s
}

@(private)
mp_script_slot_taken :: proc(p: ^Math_Parser, idx: int, is_super: bool) -> bool {
	if idx < 0 || idx >= p.n || p.nodes[idx].kind != .Script {
		return false
	}
	return is_super ? p.nodes[idx].b >= 0 : p.nodes[idx].c >= 0
}

// mp_attach_prime turns one or more consecutive primes into a single super
// run, upgrading ′ → ″ → ‴ → ⁗ instead of growing the AST without bound.
@(private)
mp_attach_prime :: proc(p: ^Math_Parser, base: int) -> int {
	if base >= 0 && p.nodes[base].kind == .Script && p.nodes[base].b >= 0 {
		b := &p.nodes[p.nodes[base].b]
		if b.kind == .Text {
			switch b.text {
			case "′":
				b.text = "″"
				return base
			case "″":
				b.text = "‴"
				return base
			case "‴":
				b.text = "⁗"
				return base
			}
		}
		return base
	}
	return mp_attach_script(p, base, true, mp_text(p, "′", .Roman))
}

@(private)
mp_parse_scripts :: proc(p: ^Math_Parser, depth: int, base: int) -> int {
	cur := base
	for {
		save := p.pos
		mp_skip_ws(p)
		if p.pos >= p.end {
			p.pos = save
			break
		}
		c := p.src[p.pos]
		if c == '\'' {
			if mp_script_slot_taken(p, cur, true) {
				p.pos = save
				break
			}
			p.pos += 1
			cur = mp_attach_prime(p, cur)
		} else if c == '^' || c == '_' {
			if mp_script_slot_taken(p, cur, c == '^') {
				p.pos = save
				break
			}
			p.pos += 1
			arg := mp_parse_arg(p, depth + 1)
			cur = mp_attach_script(p, cur, c == '^', arg)
		} else {
			p.pos = save
			break
		}
	}
	return cur
}

@(private)
mp_parse_row :: proc(p: ^Math_Parser, depth: int, stop: Math_Stop) -> int {
	row := mp_new(p, .Row)
	if depth > MP_MAX_DEPTH {
		for p.pos < p.end {
			c := p.src[p.pos]
			if stop == .Brace && c == '}' {
				break
			}
			if stop == .Cell {
				if c == '&' || mp_at_end_env(p) {
					break
				}
				if c == '\\' && p.pos + 1 < p.end && p.src[p.pos+1] == '\\' {
					break
				}
			}
			p.pos += 1
		}
		mp_add_child(p, row, mp_text(p, "…", .Roman))
		return row
	}
	last := -1
	for p.pos < p.end {
		c := p.src[p.pos]
		if c == '}' && stop != .Top {
			break
		}
		if stop == .Cell {
			if c == '&' {
				break
			}
			if c == '\\' && p.pos + 1 < p.end && p.src[p.pos+1] == '\\' {
				break
			}
			if mp_at_end_env(p) {
				break
			}
		}
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			save := p.pos
			mp_skip_ws(p)
			if p.pos >= p.end {
				p.pos = save
				break
			}
			nc := p.src[p.pos]
			if nc == '^' || nc == '_' || nc == '\'' {
				continue
			}
			if stop == .Brace && nc == '}' {
				p.pos = save
				break
			}
			if stop == .Cell {
				if nc == '&' || mp_at_end_env(p) {
					p.pos = save
					break
				}
				if nc == '\\' && p.pos + 1 < p.end && p.src[p.pos+1] == '\\' {
					p.pos = save
					break
				}
			}
			if p.nodes[row].first >= 0 {
				last = mp_space(p, 1)
				mp_add_child(p, row, last)
			}
			continue
		}
		if c == '%' {
			for p.pos < p.end && p.src[p.pos] != '\n' {
				p.pos += 1
			}
			continue
		}
		if c == '\'' {
			p.pos += 1
			if mp_script_slot_taken(p, last, true) {
				last = mp_text(p, "'", .Roman)
				mp_add_child(p, row, last)
			} else {
				last = mp_attach_prime(p, last)
			}
			continue
		}
		if c == '^' || c == '_' {
			p.pos += 1
			if mp_script_slot_taken(p, last, c == '^') {
				// A repeated script marker is malformed TeX: keep the marker
				// visible and let its argument parse as ordinary math.
				last = mp_text(p, p.src[p.pos-1:p.pos], .Roman)
				mp_add_child(p, row, last)
				continue
			}
			arg := mp_parse_arg(p, depth + 1)
			last = mp_attach_script(p, last, c == '^', arg)
			continue
		}
		atom := mp_parse_atom(p, depth, stop)
		if atom < 0 {
			break
		}
		next := mp_parse_scripts(p, depth, atom)
		// Zero-output controls (\limits, \displaystyle, \left) produce an
		// empty row; keeping `last` on the preceding atom lets a following
		// limit attach to the operator.
		if p.nodes[next].kind == .Row && p.nodes[next].first < 0 {
			continue
		}
		last = next
		mp_add_child(p, row, last)
	}
	return row
}

@(private)
mp_parse_styled :: proc(p: ^Math_Parser, depth: int, style: Math_Text_Style) -> int {
	arg := mp_parse_arg(p, depth + 1)
	n := mp_new(p, .Styled)
	if n >= 0 {
		p.nodes[n].a = arg
		p.nodes[n].style = style
	}
	return n
}

// mp_parse_text_mode copies the braces' interior literally (spaces kept),
// resolving TeX's one-character escapes so \text{a \{b\}} keeps its spaces and
// punctuation. Unknown commands inside text stay visible.
@(private)
mp_parse_text_mode :: proc(p: ^Math_Parser) -> int {
	mp_skip_ws(p)
	if p.pos >= p.end || p.src[p.pos] != '{' {
		return mp_empty_row(p)
	}
	close := math_close_brace(p.src, p.pos + 1, p.end)
	if close < 0 {
		close = p.end
	}
	row := mp_new(p, .Row)
	i := p.pos + 1
	for i < close {
		if p.src[i] == '\\' && i + 1 < close {
			next := p.src[i+1]
			switch next {
			case '{', '}', '%', '$', '#', '&', '_':
				mp_add_child(p, row, mp_text(p, p.src[i+1:i+2], .Roman))
				i += 2
			case '\\':
				mp_add_child(p, row, mp_space(p, 1))
				i += 2
			case ',', ' ', ';', ':':
				mp_add_child(p, row, mp_space(p, 1))
				i += 2
			case '!':
				i += 2
			case:
				if math_ascii_letter(next) {
					j := i + 1
					for j < close && math_ascii_letter(p.src[j]) {
						j += 1
					}
					mp_add_child(p, row, mp_text(p, p.src[i:j], .Roman))
					i = j
				} else {
					mp_add_child(p, row, mp_text(p, p.src[i+1:i+2], .Roman))
					i += 2
				}
			}
		} else {
			j := i + 1
			for j < close && p.src[j] != '\\' {
				j += 1
			}
			mp_add_child(p, row, mp_text(p, p.src[i:j], .Roman))
			i = j
		}
	}
	p.pos = close < p.end ? close + 1 : p.end
	return row
}

@(private)
math_accent_mark :: proc(name: string) -> string {
	switch name {
	case "overline":
		return "\u0305"
	case "underline":
		return "\u0332"
	case "hat", "widehat":
		return "\u0302"
	case "bar":
		return "\u0304"
	case "vec":
		return "\u20d7"
	case "tilde", "widetilde":
		return "\u0303"
	case "dot":
		return "\u0307"
	case "ddot":
		return "\u0308"
	case "check":
		return "\u030C"
	case "breve":
		return "\u0306"
	case "acute":
		return "\u0301"
	case "grave":
		return "\u0300"
	}
	return ""
}

@(private)
math_env_known :: proc(env: string) -> bool {
	switch env {
	case "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix",
	     "smallmatrix", "cases", "rcases", "aligned", "align", "align*",
	     "gathered", "gather", "gather*", "split", "eqnarray", "eqnarray*",
	     "alignedat", "alignat", "alignat*", "array", "subarray":
		return true
	}
	return false
}

@(private)
mp_parse_environment :: proc(p: ^Math_Parser, depth: int) -> int {
	mp_skip_ws(p)
	if p.pos >= p.end || p.src[p.pos] != '{' {
		return mp_text(p, "\\begin", .Roman)
	}
	close := math_close_brace(p.src, p.pos + 1, p.end)
	if close < 0 {
		return mp_text(p, "\\begin", .Roman)
	}
	env := strings.trim_space(p.src[p.pos+1:close])
	p.pos = close + 1
	if !math_env_known(env) {
		// Unknown environment: the command stays literal, the body still parses
		// as ordinary math, and the matching \end remains literal.
		row := mp_new(p, .Row)
		mp_add_child(p, row, mp_text(p, "\\begin{", .Roman))
		mp_add_child(p, row, mp_text(p, env, .Roman))
		mp_add_child(p, row, mp_text(p, "}", .Roman))
		return row
	}
	if env == "array" || env == "alignedat" || env == "alignat" || env == "alignat*" {
		// Skip the column specification group.
		mp_skip_ws(p)
		if p.pos < p.end && p.src[p.pos] == '{' {
			if c2 := math_close_brace(p.src, p.pos + 1, p.end); c2 >= 0 {
				p.pos = c2 + 1
			}
		}
	}
	n := mp_new(p, .Matrix)
	if n < 0 {
		return -1
	}
	p.nodes[n].text = env
	row_index := 0
	for p.pos < p.end {
		cell := mp_parse_row(p, depth + 1, .Cell)
		if cell >= 0 && p.nodes[cell].first >= 0 {
			p.nodes[cell].a = row_index
			mp_add_child(p, n, cell)
		}
		if p.pos >= p.end {
			break
		}
		c := p.src[p.pos]
		if c == '&' {
			p.pos += 1
			continue
		}
		if c == '\\' && p.pos + 1 < p.end && p.src[p.pos+1] == '\\' {
			p.pos += 2
			row_index += 1
			continue
		}
		if mp_at_end_env(p) {
			p.pos += 4
			mp_skip_ws(p)
			if p.pos < p.end && p.src[p.pos] == '{' {
				if c2 := math_close_brace(p.src, p.pos + 1, p.end); c2 >= 0 {
					p.pos = c2 + 1
				}
			}
			break
		}
		// Malformed separator: advance so the environment loop terminates.
		p.pos += 1
	}
	return n
}

@(private)
mp_parse_command :: proc(p: ^Math_Parser, depth: int) -> int {
	start := p.pos
	p.pos += 1
	if p.pos >= p.end {
		return mp_text(p, p.src[start:p.pos], .Roman)
	}
	if !math_ascii_letter(p.src[p.pos]) {
		ch := p.src[p.pos]
		p.pos += 1
		switch ch {
		case '\\', ' ', '\t', ',', ':', ';', '>', '~':
			return mp_space(p, 1)
		case '!':
			return mp_new(p, .Row)
		case '{', '}', '%', '$', '#', '&', '_', '[', ']', '*', '|':
			return mp_text(p, p.src[p.pos-1:p.pos], .Roman)
		case:
			return mp_text(p, p.src[p.pos-1:p.pos], .Roman)
		}
	}
	name_start := p.pos
	for p.pos < p.end && math_ascii_letter(p.src[p.pos]) {
		p.pos += 1
	}
	name := p.src[name_start:p.pos]
	if name == "operatorname" && p.pos < p.end && p.src[p.pos] == '*' {
		p.pos += 1
	}
	switch name {
	case "frac", "dfrac", "cfrac", "tfrac":
		a := mp_parse_arg(p, depth + 1)
		b := mp_parse_arg(p, depth + 1)
		n := mp_new(p, .Fraction)
		if n >= 0 {
			p.nodes[n].a = a
			p.nodes[n].b = b
			p.nodes[n].display = name != "tfrac"
		}
		return n
	case "sqrt":
		index := -1
		mp_skip_ws(p)
		if p.pos < p.end && p.src[p.pos] == '[' {
			k := p.pos + 1
			brace := 0
			for k < p.end {
				if p.src[k] == '\\' {
					k += 2
					continue
				}
				if p.src[k] == '{' {
					brace += 1
				} else if p.src[k] == '}' && brace > 0 {
					brace -= 1
				} else if p.src[k] == ']' && brace == 0 {
					break
				}
				k += 1
			}
			if k < p.end {
				index = mp_parse_slice(p, p.pos + 1, k, depth + 1)
				p.pos = k + 1
			}
		}
		body := mp_parse_arg(p, depth + 1)
		n := mp_new(p, .Root)
		if n >= 0 {
			p.nodes[n].a = body
			p.nodes[n].b = index
		}
		return n
	case "binom", "dbinom", "tbinom", "choose":
		a := mp_parse_arg(p, depth + 1)
		b := mp_parse_arg(p, depth + 1)
		n := mp_new(p, .Binom)
		if n >= 0 {
			p.nodes[n].a = a
			p.nodes[n].b = b
		}
		return n
	case "text", "mbox", "textnormal", "textrm", "textsf", "texttt", "textup",
	     "textmd", "operatorname":
		return mp_parse_text_mode(p)
	case "mathrm", "mathsf", "mathtt", "mathcal", "mathbb", "mathfrak", "mathscr",
	     "mathnormal":
		return mp_parse_styled(p, depth, .Roman)
	case "mathbf", "textbf", "bm", "boldsymbol":
		return mp_parse_styled(p, depth, .Bold)
	case "mathit", "textit", "emph":
		return mp_parse_styled(p, depth, .Italic)
	case "overline", "underline", "hat", "widehat", "bar", "vec", "tilde",
	     "widetilde", "dot", "ddot", "check", "breve", "acute", "grave":
		arg := mp_parse_arg(p, depth + 1)
		n := mp_new(p, .Accent)
		if n >= 0 {
			p.nodes[n].a = arg
			p.nodes[n].text = math_accent_mark(name)
		}
		return n
	case "left", "right", "middle", "big", "Big", "bigg", "Bigg", "bigl", "bigr",
	     "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr", "bigm", "Bigm":
		mp_skip_ws(p)
		if p.pos < p.end && p.src[p.pos] == '.' {
			p.pos += 1
		}
		return mp_new(p, .Row)
	case "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle", "limits",
	     "nolimits", "nonumber", "notag", "allowbreak", "relax", "hfill":
		return mp_new(p, .Row)
	case "begin":
		return mp_parse_environment(p, depth)
	case "end":
		env_start := p.pos
		mp_skip_ws(p)
		if p.pos < p.end && p.src[p.pos] == '{' {
			if close := math_close_brace(p.src, p.pos + 1, p.end); close >= 0 {
				p.pos = close + 1
				return mp_text(p, p.src[start:p.pos], .Roman)
			}
		}
		p.pos = env_start
		return mp_text(p, p.src[start:p.pos], .Roman)
	case "hspace", "vspace", "kern", "mkern", "mskip", "hskip":
		if p.pos < p.end && p.src[p.pos] == '*' {
			p.pos += 1
		}
		_ = mp_parse_arg(p, depth + 1)
		return mp_space(p, 1)
	case "pmod":
		arg := mp_parse_arg(p, depth + 1)
		row := mp_new(p, .Row)
		mp_add_child(p, row, mp_space(p, 1))
		mp_add_child(p, row, mp_text(p, "mod", .Roman))
		mp_add_child(p, row, mp_space(p, 1))
		mp_add_child(p, row, arg)
		return row
	case:
		if text, ok := math_symbol(name); ok {
			return mp_text(p, text, .Roman)
		}
		// Unknown command stays visible; a following group scans normally so
		// no source content is dropped.
		return mp_text(p, p.src[start:p.pos], .Roman)
	}
}

// ---------------------------------------------------------------- math render

@(private)
math_node_is_atom :: proc(nodes: []Math_Node, idx: int) -> bool {
	if idx < 0 || idx >= len(nodes) {
		return false
	}
	n := nodes[idx]
	#partial switch n.kind {
	case .Row:
		if n.first >= 0 && nodes[n.first].next < 0 {
			return math_node_is_atom(nodes, n.first)
		}
		return false
	case .Text:
		text := strings.trim_space(n.text)
		if text == "" {
			return false
		}
		j := 1
		for j < len(text) && (text[j] & 0xC0) == 0x80 {
			j += 1
		}
		return j == len(text)
	case .Script:
		return math_node_is_atom(nodes, n.a)
	}
	return false
}

@(private)
math_matrix_delims :: proc(env: string) -> (left, right: string) {
	switch env {
	case "pmatrix":
		return "(", ")"
	case "bmatrix":
		return "[", "]"
	case "Bmatrix":
		return "{", "}"
	case "vmatrix":
		return "|", "|"
	case "Vmatrix":
		return "‖", "‖"
	case "cases":
		return "{", ""
	case "rcases":
		return "", "}"
	}
	return "", ""
}

@(private)
math_render_node :: proc(o: ^Math_Out, nodes: []Math_Node, idx: int, kind: Math_Run_Kind, style: Math_Text_Style) {
	if idx < 0 || idx >= len(nodes) || o.overflow {
		return
	}
	n := nodes[idx]
	switch n.kind {
	case .Row:
		for c := n.first; c >= 0; c = nodes[c].next {
			math_render_node(o, nodes, c, kind, style)
		}
	case .Text:
		math_emit(o, n.text, kind, style)
	case .Space:
		switch n.space {
		case 0, 1:
			math_emit(o, " ", kind, style)
		case 2:
			math_emit(o, "  ", kind, style)
		case:
			math_emit(o, "    ", kind, style)
		}
	case .Fraction:
		num_atom := math_node_is_atom(nodes, n.a)
		if !num_atom {
			math_emit(o, "(", kind, style)
		}
		math_render_node(o, nodes, n.a, kind, style)
		if !num_atom {
			math_emit(o, ")", kind, style)
		}
		math_emit(o, "/", kind, style)
		den_atom := math_node_is_atom(nodes, n.b)
		if !den_atom {
			math_emit(o, "(", kind, style)
		}
		math_render_node(o, nodes, n.b, kind, style)
		if !den_atom {
			math_emit(o, ")", kind, style)
		}
	case .Root:
		if n.b >= 0 {
			math_render_node(o, nodes, n.b, .Super, style)
		}
		math_emit(o, "√(", kind, style)
		math_render_node(o, nodes, n.a, kind, style)
		math_emit(o, ")", kind, style)
	case .Binom:
		math_emit(o, "C(", kind, style)
		math_render_node(o, nodes, n.a, kind, style)
		math_emit(o, ",", kind, style)
		math_render_node(o, nodes, n.b, kind, style)
		math_emit(o, ")", kind, style)
	case .Script:
		math_render_node(o, nodes, n.a, kind, style)
		if n.c >= 0 {
			math_render_node(o, nodes, n.c, .Sub, style)
		}
		if n.b >= 0 {
			math_render_node(o, nodes, n.b, .Super, style)
		}
	case .Matrix:
		left, right := math_matrix_delims(n.text)
		if left != "" {
			math_emit(o, left, kind, style)
		}
		prev_row := -1
		first_cell := true
		for c := n.first; c >= 0; c = nodes[c].next {
			cell := nodes[c]
			if !first_cell {
				if cell.a != prev_row {
					math_emit(o, "; ", kind, style)
				} else {
					math_emit(o, "  ", kind, style)
				}
			}
			math_render_node(o, nodes, c, kind, style)
			prev_row = cell.a
			first_cell = false
		}
		if right != "" {
			math_emit(o, right, kind, style)
		}
	case .Styled:
		math_render_node(o, nodes, n.a, kind, n.style)
	case .Accent:
		math_render_node(o, nodes, n.a, kind, style)
		if n.text != "" {
			math_emit(o, n.text, kind, style)
		}
	}
}

// math_build parses a TeX body into an AST and renders it into runs, all from
// the frame arena. Exhausting the arena or the node/run caps rejects the whole
// expression (the caller then keeps the TeX source literal) instead of
// drawing a partial formula.
@(private)
math_build :: proc(cx: ^core.Context, tex: string) -> Math_Out {
	o: Math_Out
	if cx == nil || cx.arena == nil || tex == "" {
		return o
	}
	node_cap := len(tex) * 2 + 32
	if node_cap > 32768 {
		node_cap = 32768
	}
	nraw, nerr := virtual.arena_alloc(cx.arena, uint(node_cap) * uint(size_of(Math_Node)), uint(align_of(Math_Node)))
	if nerr != nil || nraw == nil {
		return o
	}
	p: Math_Parser
	p.src = tex
	p.end = len(tex)
	p.nodes = ([^]Math_Node)(raw_data(nraw))[:node_cap]
	root := mp_parse_row(&p, 0, .Top)
	if p.overflow {
		return Math_Out{}
	}
	used := p.nodes[:p.n]
	run_cap := len(tex) * 2 + 64
	if run_cap > 65536 {
		run_cap = 65536
	}
	raw, err := virtual.arena_alloc(cx.arena, uint(run_cap) * uint(size_of(Math_Run)), uint(align_of(Math_Run)))
	if err != nil || raw == nil {
		return o
	}
	o.runs = ([^]Math_Run)(raw_data(raw))[:run_cap]
	buf_cap := len(tex) * 2 + 64
	braw, berr := virtual.arena_alloc(cx.arena, uint(buf_cap), 1)
	if berr != nil || braw == nil {
		return Math_Out{}
	}
	o.buf = ([^]u8)(raw_data(braw))[:buf_cap]
	math_render_node(&o, used, root, .Normal, .Roman)
	if o.overflow {
		return Math_Out{}
	}
	return o
}

// markdown_math_plain joins converted runs into readable plain text for the
// unstyled path. Scripts keep `^`/`_` markers because the plain leaf cannot
// change size.
@(private)
markdown_math_plain :: proc(cx: ^core.Context, tex: string) -> string {
	o := math_build(cx, tex)
	if o.n == 0 {
		return tex
	}
	need := o.w + o.n * 4 + 8
	raw, err := virtual.arena_alloc(cx.arena, uint(need), 1)
	if err != nil || raw == nil {
		return tex
	}
	dst := ([^]u8)(raw_data(raw))[:need]
	w := 0
	for run in o.runs[:o.n] {
		if run.kind == .Super || run.kind == .Sub {
			if w + 2 > len(dst) {
				return tex
			}
			dst[w] = run.kind == .Super ? '^' : '_'
			dst[w+1] = '('
			w += 2
			if w + len(run.text) + 1 > len(dst) {
				return tex
			}
			w += copy(dst[w:], run.text)
			dst[w] = ')'
			w += 1
		} else {
			if w + len(run.text) > len(dst) {
				return tex
			}
			w += copy(dst[w:], run.text)
		}
	}
	return string(dst[:w])
}

// markdown_math_plain_scan rewrites source text for the unstyled path: it
// removes math delimiters, converts their bodies, and copies every other byte
// (including Markdown markers) unchanged. Code spans are left alone.
@(private)
markdown_math_plain_scan :: proc(cx: ^core.Context, text: string) -> string {
	if cx == nil || cx.arena == nil {
		return text
	}
	if !strings.contains(text, "$") && !strings.contains(text, "\\[") {
		return text
	}
	need := len(text) * 2 + 64
	raw, err := virtual.arena_alloc(cx.arena, uint(need), 1)
	if err != nil || raw == nil {
		return text
	}
	dst := ([^]u8)(raw_data(raw))[:need]
	w := 0
	i := 0
	for i < len(text) {
		c := text[i]
		if c == '`' {
			j := i + 1
			for j < len(text) && text[j] != '`' {
				j += 1
			}
			next := j < len(text) ? j + 1 : i + 1
			if w + (next - i) > len(dst) {
				return text
			}
			w += copy(dst[w:], text[i:next])
			i = next
			continue
		}
		if c == '\\' && i + 1 < len(text) {
			if text[i+1] == '[' {
				if close := markdown_math_find_bracket(text, i + 2, len(text)); close >= 0 && strings.trim_space(text[i+2:close]) != "" {
					approx := markdown_math_plain(cx, text[i+2:close])
					if w + len(approx) > len(dst) {
						return text
					}
					w += copy(dst[w:], approx)
					i = close + 2
					continue
				}
				if w + 2 > len(dst) {
					return text
				}
				dst[w] = '\\'
				dst[w+1] = '['
				w += 2
				i += 2
				continue
			}
			if text[i+1] == '$' {
				if w + 1 > len(dst) {
					return text
				}
				dst[w] = '$'
				w += 1
				i += 2
				continue
			}
			if w + 2 > len(dst) {
				return text
			}
			dst[w] = '\\'
			dst[w+1] = text[i+1]
			w += 2
			i += 2
			continue
		}
		if c == '$' {
			display := i + 1 < len(text) && text[i+1] == '$'
			open := display ? 2 : 1
			close := -1
			if display {
				close = markdown_math_find_dollar_display(text, i + 2, len(text))
			} else if i + 1 < len(text) && !markdown_math_space(text[i+1]) {
				close = markdown_math_find_dollar_inline(text, i + 1, len(text))
			}
			if close >= 0 && strings.trim_space(text[i+open:close]) != "" {
				approx := markdown_math_plain(cx, text[i+open:close])
				if w + len(approx) > len(dst) {
					return text
				}
				w += copy(dst[w:], approx)
				i = close + open
				continue
			}
			if w + open > len(dst) {
				return text
			}
			if display {
				dst[w] = '$'
				dst[w+1] = '$'
			} else {
				dst[w] = '$'
			}
			w += open
			i += open
			continue
		}
		j := i + 1
		for j < len(text) && (text[j] & 0xC0) == 0x80 {
			j += 1
		}
		if w + (j - i) > len(dst) {
			return text
		}
		w += copy(dst[w:], text[i:j])
		i = j
	}
	return string(dst[:w])
}


// ---------------------------------------------------------------- rendering

// markdown_join_paragraph replaces the source line breaks (and their
// indentation) with single spaces, into one frame-arena buffer. The result is
// never longer than the source span, so one pass suffices; it falls back to
// the raw span (hard line breaks) if the arena is exhausted.
@(private)
markdown_join_paragraph :: proc(cx: ^core.Context, text: string) -> string {
	if !strings.contains(text, "\n") {
		return text
	}
	raw, err := virtual.arena_alloc(cx.arena, uint(len(text)), 1)
	if err != nil || raw == nil {
		return text
	}
	n := 0
	first := true
	start := 0
	for {
		end := start
		for end < len(text) && text[end] != '\n' {
			end += 1
		}
		line := strings.trim_space(text[start:end])
		if len(line) > 0 {
			if !first && n < len(raw) {
				raw[n] = ' '
				n += 1
			}
			n += copy(raw[n:], line)
			first = false
		}
		if end >= len(text) {
			break
		}
		start = end + 1
	}
	return string(raw[:n])
}

// markdown_text_leaf is the wrapped body-text box used by paragraphs, bullets
// and ordered items: grow across the column, height from the shaped text.
@(private)
markdown_text_leaf :: proc(cx: ^core.Context, the: ^core.Theme, label, text: string, salt: uintptr, loc := #caller_location) -> ^core.Box {
	return core.leaf(cx, {
		label     = label,
		salt      = salt,
		flags     = {.Draw_Text, .Wrap_Text},
		size_spec = {core.SIZE_GROW, core.size_text()},
		style     = {text_color = the.colors.fg, font_size_dip = the.metrics.font_body},
		text      = text,
	}, loc)
}

// markdown_inline_alloc_spans reserves a span buffer from the frame arena for
// one block's inline parse. `n` = the source text length is a safe upper bound
// (a span never consumes zero source bytes), so the parse can never truncate.
@(private)
markdown_inline_alloc_spans :: proc(cx: ^core.Context, n: int) -> []Inline_Span {
	if cx == nil || cx.arena == nil || n <= 0 {
		return nil
	}
	raw, err := virtual.arena_alloc(cx.arena, uint(n) * uint(size_of(Inline_Span)), uint(align_of(Inline_Span)))
	if err != nil || raw == nil {
		return nil
	}
	return ([^]Inline_Span)(raw_data(raw))[:n]
}

// markdown_math_parts_append converts one TeX body into Rich_Part runs. The
// body is parsed once into the arena; scripts become smaller runs because the
// inline rich row has one shared baseline. Returns the part count written.
@(private)
markdown_math_parts_append :: proc(
	cx: ^core.Context,
	tex: string,
	the: ^core.Theme,
	quote: bool,
	size_scale: f32,
	dst: []core.Rich_Part,
) -> int {
	o := math_build(cx, tex)
	if o.n == 0 {
		return 0
	}
	base := the.metrics.font_body
	if base <= 0 {
		base = 14
	}
	if size_scale > 0 && size_scale != 1 {
		base *= size_scale
	}
	quote_base := the.colors.fg_muted
	n := 0
	for run in o.runs[:o.n] {
		if n >= len(dst) {
			break
		}
		color := quote ? quote_base : the.colors.fg
		size := base
		y_off: f32
		weight: u16 = 0
		italic := false
		switch run.kind {
		case .Normal:
		case .Super:
			size = base * 0.72
			y_off = base * 0.36
		case .Sub:
			size = base * 0.72
			y_off = -base * 0.16
		}
		switch run.style {
		case .Roman:
		case .Bold:
			weight = 700
		case .Italic:
			italic = true
		}
		dst[n] = core.Rich_Part{
			text        = run.text,
			color       = color,
			size_dip    = size,
			y_off_dip   = y_off,
			font_weight = weight,
			font_italic = italic,
		}
		n += 1
	}
	return n
}

// Footnote references ride Rich_Part.link above this base; the value above it
// is the zero-based footnote index, distinct from ordinary span links.
MARKDOWN_FOOTNOTE_LINK_BASE :: 1_000_000

// markdown_inline_parts_impl maps spans to core.Rich_Part runs in one
// frame-arena slice. `quote` keeps the quote block's muted-but-one-step-lighter
// text colour (mixed toward fg once); `size_scale` scales every part for a
// heading's role size. `math` expands Math spans through the TeX fallback.
//
// Approximations: the core ships no monospace face, so Code uses the muted
// colour at caption size. Bold uses the rich-text weight axis (700). Link parts
// get link = span index + 1 (0 means "not a link", so a 0-based index would make
// a leading link unclickable).
@(private)
markdown_inline_parts_impl :: proc(
	cx: ^core.Context,
	spans: []Inline_Span,
	the: ^core.Theme,
	quote: bool,
	size_scale: f32,
	math: bool,
	base_weight: u16 = 0,
	base_color: [4]f32 = {0, 0, 0, 0},
	notes: ^Markdown_Footnote_Table = nil,
) -> []core.Rich_Part {
	if cx == nil || cx.arena == nil || the == nil || len(spans) == 0 {
		return nil
	}
	part_cap := len(spans)
	has_math := false
	if math {
		for span in spans {
			if span.kind == .Math {
				has_math = true
				break
			}
		}
	}
	if has_math {
		for span in spans {
			if span.kind == .Math {
				// math_build bounds its run count by 2*source bytes + 64.
				part_cap += len(span.text) * 2 + 64
			}
		}
	}
	raw, err := virtual.arena_alloc(cx.arena, uint(part_cap) * uint(size_of(core.Rich_Part)), uint(align_of(core.Rich_Part)))
	if err != nil || raw == nil {
		return nil
	}
	parts := ([^]core.Rich_Part)(raw_data(raw))[:part_cap]
	quote_base := the.colors.fg_muted
	out := 0

	for span, i in spans {
		if math && span.kind == .Math {
			if n := markdown_math_parts_append(cx, span.text, the, quote, size_scale, parts[out:]); n > 0 {
				out += n
				continue
			}
			// Arena exhaustion: fall back to the TeX body as plain text.
		}
		color := base_color[3] > 0 ? base_color : the.colors.fg
		size := the.metrics.font_body
		weight: u16 = base_weight
		italic := false
		underline := false
		strike := false
		link := 0
		link_no_underline := false
		background: [4]f32
		switch span.kind {
		case .Text:
			color = quote ? quote_base : color
		case .Bold:
			color = color
			weight = 700
		case .Italic:
			color = quote ? quote_base : color
			italic = true
		case .Code:
			// mygo: default text color on a 7%-alpha text tint, at 0.875em.
			color = quote ? quote_base : the.colors.fg
			size = the.metrics.font_body * 0.875
			background = [4]f32{the.colors.fg[0], the.colors.fg[1], the.colors.fg[2], 0.07}
		case .Strike:
			color = quote ? quote_base : color
			strike = true
		case .Link:
			color = the.colors.primary
			underline = true
			link = i + 1
		case .Math:
			color = quote ? quote_base : color
		case .Footnote_Ref:
			color = the.colors.primary
			size = the.metrics.font_body * 0.75
		}
		if size_scale > 0 && size_scale != 1 {
			size *= size_scale
		}
		part_text := span.text
		y_off: f32
		if span.kind == .Footnote_Ref {
			y_off = size * 0.42
			if notes != nil {
				if idx := markdown_footnote_index(notes, span.text); idx >= 0 {
					part_text = markdown_footnote_bracket(cx, idx + 1)
					link = MARKDOWN_FOOTNOTE_LINK_BASE + idx
					link_no_underline = true
				}
			}
			if part_text == span.text {
				part_text = fmt.tprintf("[^%s]", span.text)
			}
		}
		parts[out] = core.Rich_Part{
			text         = part_text,
			color        = color,
			size_dip     = size,
			y_off_dip    = y_off,
			font_weight  = weight,
			font_italic  = italic,
			underline    = underline,
			strike       = strike,
			link         = link,
			link_no_underline = link_no_underline,
			background_color = background,
		}
		out += 1
	}
	return parts[:out]
}

// markdown_inline_parts is the view's span-to-rich-part helper: one part per
// span, built in the frame arena in the theme's body/emphasis colours.
markdown_inline_parts :: proc(cx: ^core.Context, spans: []Inline_Span, the: ^core.Theme) -> []core.Rich_Part {
	return markdown_inline_parts_impl(cx, spans, the, false, 1, false)
}

// markdown_inline_parts_opts is markdown_inline_parts with explicit options;
// math expands Math spans through the TeX fallback.
markdown_inline_parts_opts :: proc(cx: ^core.Context, spans: []Inline_Span, the: ^core.Theme, opts: Inline_Options) -> []core.Rich_Part {
	return markdown_inline_parts_impl(cx, spans, the, false, 1, opts.math, 0, {}, opts.notes)
}

@(private)
markdown_emit_rich_line :: proc(cx: ^core.Context, line: []core.Rich_Part, salt: uintptr, lines: ^int, clicked: ^int, loc: runtime.Source_Code_Location) {
	res := core.rich_text(cx, line, 0, salt ~ uintptr(lines^ + 1), loc)
	if clicked != nil && res.clicked_link >= MARKDOWN_FOOTNOTE_LINK_BASE {
		clicked^ = res.clicked_link - MARKDOWN_FOOTNOTE_LINK_BASE
	}
	lines^ += 1
}

@(private)
markdown_flush_word :: proc(
	cx: ^core.Context,
	line: ^[dynamic]core.Rich_Part,
	words: ^[dynamic]core.Rich_Part,
	line_width: ^f32,
	pending_space: ^bool,
	max_width_px: f32,
	salt: uintptr,
	lines: ^int,
	clicked: ^int,
	loc: runtime.Source_Code_Location,
) {
	if len(words) == 0 {
		return
	}
	space_part := words[0]
	space_part.text = " "
	space_part.link = 0
	space_part.underline = false
	space_part.strike = false
	space_width: f32
	if len(line) > 0 && pending_space^ {
		space_width = core.rich_text_measure_part(cx, space_part, " ")
	}
	word_width: f32
	for part in words {
		word_width += core.rich_text_measure_part(cx, part, part.text)
	}
	if len(line) > 0 && pending_space^ && line_width^ + space_width + word_width > max_width_px {
		markdown_emit_rich_line(cx, line[:], salt, lines, clicked, loc)
		clear(line)
		line_width^ = 0
		pending_space^ = false
		space_width = 0
	}
	if len(line) > 0 && pending_space^ {
		append(line, space_part)
		line_width^ += space_width
	}
	if word_width <= max_width_px || len(line) > 0 {
		for part in words {
			append(line, part)
		}
		line_width^ += word_width
	} else {
		for part, part_index in words {
			rest := part.text
			for len(rest) > 0 {
				available := max_width_px - line_width^
				if available <= 0 {
					markdown_emit_rich_line(cx, line[:], salt, lines, clicked, loc)
					clear(line)
					line_width^ = 0
					continue
				}
				if core.rich_text_measure_part(cx, part, rest) <= available {
					piece := part
					piece.text = rest
					append(line, piece)
					line_width^ += core.rich_text_measure_part(cx, piece, rest)
					break
				}
				// A word that runs across styled spans breaks at the span boundary
				// before it breaks inside a span: one part of `**bo**ld` moves to
				// the next line whole rather than splitting the bold run by width.
				if part_index > 0 && len(line) > 0 {
					markdown_emit_rich_line(cx, line[:], salt, lines, clicked, loc)
					clear(line)
					line_width^ = 0
					continue
				}
				end := 1
				for end < len(rest) && (rest[end] & 0xC0) == 0x80 {
					end += 1
				}
				for end < len(rest) {
					next := end + 1
					for next < len(rest) && (rest[next] & 0xC0) == 0x80 {
						next += 1
					}
					if core.rich_text_measure_part(cx, part, rest[:next]) > available {
						break
					}
					end = next
				}
				piece := part
				piece.text = rest[:end]
				piece_width := core.rich_text_measure_part(cx, piece, piece.text)
				if piece_width > available && len(line) > 0 {
					markdown_emit_rich_line(cx, line[:], salt, lines, clicked, loc)
					clear(line)
					line_width^ = 0
					continue
				}
				append(line, piece)
				line_width^ += piece_width
				rest = rest[end:]
				if len(rest) > 0 {
					markdown_emit_rich_line(cx, line[:], salt, lines, clicked, loc)
					clear(line)
					line_width^ = 0
				}
			}
		}
	}
	clear(words)
	pending_space^ = false
}

// markdown_styled_text parses `text` and draws word-wrapped rich rows. Returns
// the span count, drawn line count, and whether the styled path was used; the
// caller falls back to a wrapped plain leaf when no width is available or the
// frame arena is exhausted. `math` opts into Math spans.
@(private)
markdown_styled_text :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	text: string,
	width_dip: f32,
	salt: uintptr,
	quote: bool,
	size_scale: f32,
	math: bool,
	base_weight: u16 = 0,
	align: core.Align = .Start,
	notes: ^Markdown_Footnote_Table = nil,
	clicked_out: ^int = nil,
	loc := #caller_location,
) -> (spans: int, lines: int, ok: bool) {
	if text == "" || width_dip <= 0 {
		return 0, 0, false
	}
	buf := markdown_inline_alloc_spans(cx, len(text))
	if buf == nil {
		return 0, 0, false
	}
	spans = markdown_parse_inline_opts(text, buf, {math = math, notes = notes})
	parts := markdown_inline_parts_impl(cx, buf[:spans], the, quote, size_scale, math, base_weight, {}, notes)
	if parts == nil {
		return spans, 0, false
	}
	line_cap := len(text)
	line := make([dynamic]core.Rich_Part, 0, line_cap, virtual.arena_allocator(cx.arena))
	defer delete(line)
	words := make([dynamic]core.Rich_Part, 0, len(parts), virtual.arena_allocator(cx.arena))
	defer delete(words)
	if cap(line) < line_cap || cap(words) < len(parts) {
		return spans, 0, false
	}
	clip := core.push_box(cx, {
		label       = "markdown-rich",
		salt        = salt,
		flags       = {.Clip},
		layout_axis = .Vertical,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		align       = align,
	}, loc)
	if clip == nil {
		return spans, 0, false
	}
	max_width_px := width_dip * max(cx.dpi_scale, 0.01)
	line_width: f32
	pending_space := false
	clicked_note := -1
	for part in parts {
		i := 0
		for i < len(part.text) {
			for i < len(part.text) && (part.text[i] == ' ' || part.text[i] == '\t' || part.text[i] == '\n' || part.text[i] == '\r') {
				markdown_flush_word(cx, &line, &words, &line_width, &pending_space, max_width_px, salt, &lines, &clicked_note, loc)
				pending_space = true
				i += 1
			}
			if i >= len(part.text) {
				break
			}
			start := i
			for i < len(part.text) && part.text[i] != ' ' && part.text[i] != '\t' && part.text[i] != '\n' && part.text[i] != '\r' {
				i += 1
			}
			word_part := part
			word_part.text = part.text[start:i]
			append(&words, word_part)
		}
	}
	markdown_flush_word(cx, &line, &words, &line_width, &pending_space, max_width_px, salt, &lines, &clicked_note, loc)
	if len(line) > 0 {
		markdown_emit_rich_line(cx, line[:], salt, &lines, &clicked_note, loc)
	}
	core.pop_box(cx)
	if clicked_out != nil && clicked_note >= 0 {
		clicked_out^ = clicked_note
	}
	return spans, lines, true
}

// markdown_list_marker_w is mygo's list marker column: ListIndent 1.6em, the
// markers in that room (1.1em centered for bullets, 1.2em right-aligned with a
// 0.4em gap for numbers). The item text starts after the whole column, so a
// wrapped line aligns under the text instead of under the marker.
markdown_list_marker_w :: proc(the: ^core.Theme) -> f32 {
	return 1.6 * the.metrics.font_body
}

// markdown_list_item draws one list item: the muted marker in its column, then
// the text. Returns marks or text that only the plain path draws when `styled`
// is false.
@(private)
markdown_list_item :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	marker: string,
	marker_align: core.Align,
	text: string,
	indent_space, width_dip: f32,
	salt: uintptr,
	styled, math: bool,
	notes: ^Markdown_Footnote_Table = nil,
	clicked_out: ^int = nil,
	loc := #caller_location,
) -> (spans, lines: int, ok: bool) {
	row := core.push_box(cx, {
		label       = "markdown-list-item",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		padding     = {indent_space, 0, 0, 0},
		align       = .Start,
	}, loc)
	if row == nil {
		return 0, 0, false
	}
	defer core.pop_box(cx)
	mw := markdown_list_marker_w(the)
	inner_w := marker_align == .End ? mw - 0.4 * the.metrics.font_body : mw - 0.5 * the.metrics.font_body
	if col := core.push_box(cx, {
		label       = "markdown-list-marker",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {core.size_fixed(mw), core.SIZE_CHILDREN},
	}, loc); col != nil {
		_ = core.leaf(cx, {
			label       = "markdown-list-marker-text",
			flags       = {.Draw_Text},
			size_spec   = {core.size_fixed(inner_w), core.size_text()},
			text_align  = marker_align,
			style       = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body},
			text        = marker,
		}, loc)
		core.pop_box(cx)
	}
	text_width := width_dip
	if text_width > 0 {
		text_width = max(1, text_width - indent_space - mw)
	}
	if styled && text_width > 0 {
		if n, nlines, kok := markdown_styled_text(cx, the, text, text_width, salt, false, 1, math, 0, notes = notes, clicked_out = clicked_out, loc = loc); kok {
			return n, lines + nlines, true
		}
	}
	return 0, 0, false
}

// markdown_block_gap is the space above `b` given the block before it, in DIP.
// Values follow the reference markdown theme's em rules on a 14 DIP body:
// block spacing 0.75em, item spacing 0.25em, and the previous heading's
// Bottom 0.55em replaces block spacing right after a heading.
@(private)
markdown_block_gap :: proc(prev: Block_Kind, b: Block) -> f32 {
	list := b.kind == .Bullet_Item || b.kind == .Ordered_Item
	prev_list := prev == .Bullet_Item || prev == .Ordered_Item
	prev_heading := prev == .Heading
	#partial switch b.kind {
	case .Code, .Table, .Rule, .Quote:
		return 10.5
	}
	if list {
		return prev_list ? 3.5 : 10.5
	}
	return prev_heading ? 7.7 : 10.5
}

// markdown_heading_size_scale is mygo's markdown theme type scale, relative to
// the body size: 1.6 / 1.35 / 1.15 / 1 / 0.95 / 0.9.
@(private)
markdown_heading_size_scale :: proc(the: ^core.Theme, level: u8) -> f32 {
	if the.metrics.font_body <= 0 {
		return 1
	}
	switch level {
	case 1:
		return 1.6
	case 2:
		return 1.35
	case 3:
		return 1.15
	case 4:
		return 1.0
	case 5:
		return 0.95
	}
	return 0.9
}

// markdown_heading_weight mirrors the reference's heading weights:
// 700 / 650 / 600 / 600 / 600 / 600 by level.
@(private)
markdown_heading_weight :: proc(level: u8) -> u16 {
	switch level {
	case 1:
		return 700
	case 2:
		return 650
	}
	return 600
}

@(private)
markdown_table_cell_text :: proc(cx: ^core.Context, text: string) -> string {
	if !strings.contains(text, "\\|") {
		return text
	}
	buf, err := virtual.arena_alloc(cx.arena, uint(len(text)), 1)
	if err != nil || buf == nil {
		return text
	}
	dst := ([^]u8)(raw_data(buf))
	w := 0
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\\' && i + 1 < len(text) && text[i+1] == '|' {
			continue
		}
		dst[w] = text[i]
		w += 1
	}
	return string(dst[:w])
}

// markdown_table_measure_row widens each column to its widest cell, capped
// before the cell starts wrapping.
@(private)
markdown_table_measure_row :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	line: string,
	header: bool,
	columns: int,
	widths: ^[MARKDOWN_MAX_TABLE_COLUMNS]f32,
	cap_content, pad_x, border: f32,
	notes: ^Markdown_Footnote_Table,
) {
	cells: MARKDOWN_TABLE_CELLS
	n := markdown_table_split(line, &cells)
	for col in 0 ..< min(n, columns) {
		text := markdown_table_cell_text(cx, cells[col])
		if text == "" {
			continue
		}
		w := min(markdown_table_cell_width(cx, the, text, header ? 600 : 0, notes), cap_content) + 2 * pad_x + border
		widths[col] = max(widths[col], w)
	}
}

// markdown_table_cell_width measures a cell's inline content in DIP, with the
// cell's own spans (bold, code, links) at the header's weight.
@(private)
markdown_table_cell_width :: proc(cx: ^core.Context, the: ^core.Theme, text: string, weight: u16, notes: ^Markdown_Footnote_Table = nil) -> f32 {
	if text == "" {
		return 0
	}
	buf := markdown_inline_alloc_spans(cx, len(text))
	if buf == nil {
		return 0
	}
	n := markdown_parse_inline_opts(text, buf, {notes = notes})
	parts := markdown_inline_parts_impl(cx, buf[:n], the, false, 1, false, weight, {}, notes)
	w: f32
	for p in parts {
		if p.text != "" {
			w += core.rich_text_measure_part(cx, p, p.text)
		}
	}
	return w / max(cx.dpi_scale, 0.01)
}

@(private)
markdown_table_row :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	line: string,
	aligns: ^[MARKDOWN_MAX_TABLE_COLUMNS]core.Align,
	columns: int,
	header: bool,
	salt: uintptr,
	widths: ^[MARKDOWN_MAX_TABLE_COLUMNS]f32,
	notes: ^Markdown_Footnote_Table,
	clicked_out: ^int = nil,
	loc: runtime.Source_Code_Location,
) {
	cells: MARKDOWN_TABLE_CELLS
	cell_count := markdown_table_split(line, &cells)
	flags: core.Box_Flags
	if header {
		flags += {.Draw_Bg}
	}
	row := core.push_box(cx, {
		label       = "markdown-table-row",
		salt        = salt,
		flags       = flags,
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		padding     = {6, 0, 6, 0},
		style       = {
			bg_color = header ? the.colors.surface : [4]f32{},
		},
	}, loc)
	if row == nil {
		return
	}
	for col in 0 ..< columns {
		cell_w := widths[col]
		if col > 0 {
			// One shared vertical separator, not a border on each neighbor:
			// per-cell borders doubled every interior line.
			_ = core.leaf(cx, {
				label     = "markdown-table-separator",
				salt      = uintptr(col + 1),
				flags     = {.Draw_Bg},
				size_spec = {core.size_fixed(1), core.SIZE_GROW},
				style     = {bg_color = the.colors.border},
			}, loc)
			cell_w -= 1
		}
		text := ""
		if col < cell_count {
			text = markdown_table_cell_text(cx, cells[col])
		}
		// mygo's cells: padding and the cell's inline spans (bold, code,
		// links, strikethrough) wrapping at the column's width with the
		// column's alignment; the outer box owns the frame border.
		if cell := core.push_box(cx, {
			label     = "markdown-table-cell",
			salt      = uintptr(col + 1),
			flags     = {.Clip},
			size_spec = {core.size_fixed(cell_w), core.SIZE_CHILDREN},
			padding   = {6, 4, 6, 4},
			align     = aligns[col],
		}, loc); cell != nil {
			inner := max(8, cell_w - 12)
			ok := false
			if text != "" {
				_, _, ok = markdown_styled_text(cx, the, text, inner, salt, false, 1, false, header ? 600 : 0, aligns[col], notes = notes, clicked_out = clicked_out, loc = loc)
			}
			if !ok {
				if notes != nil {
					text = markdown_replace_footnotes(cx, text, notes)
				}
				text = text == "" ? " " : text
				_ = core.leaf(cx, {
					label       = "markdown-table-cell-text",
					flags       = {.Draw_Text, .Wrap_Text},
					size_spec   = {core.SIZE_GROW, core.size_text()},
					text        = text,
					text_align  = aligns[col],
					style       = {
						text_color    = the.colors.fg,
						font_size_dip = the.metrics.font_body,
					},
				}, loc)
			}
			core.pop_box(cx)
		}
	}
	core.pop_box(cx)
}

@(private)
markdown_draw_table :: proc(cx: ^core.Context, the: ^core.Theme, b: Block, salt: uintptr, notes: ^Markdown_Footnote_Table, clicked_out: ^int = nil, loc: runtime.Source_Code_Location) {
	header, next := markdown_line_at(b.text, 0)
	delim, body := markdown_line_at(b.text, next)
	aligns: [MARKDOWN_MAX_TABLE_COLUMNS]core.Align
	columns, ok := markdown_table_delimiter(delim, &aligns)
	if !ok || columns == 0 {
		return
	}
	// mygo's table: columns as wide as their widest cell (up to 24 em, then the
	// cell wraps), and the table scrolls sideways when wider than the view.
	PAD_X :: f32(6)
	BORDER :: f32(1)
	widths: [MARKDOWN_MAX_TABLE_COLUMNS]f32
	for col in 0 ..< columns {
		widths[col] = 28
	}
	cap_content := 24 * the.metrics.font_body
	markdown_table_measure_row(cx, the, header, true, columns, &widths, cap_content, PAD_X, BORDER, notes)
	{
		line := body
		for line < len(b.text) {
			row_line, next := markdown_line_at(b.text, line)
			if markdown_line_starts_block(row_line) {
				break
			}
			markdown_table_measure_row(cx, the, row_line, false, columns, &widths, cap_content, PAD_X, BORDER, notes)
			line = next
		}
	}
	table_w: f32 = 2 * PAD_X + 2 * BORDER
	for col in 0 ..< columns {
		table_w += widths[col]
	}
	_ = core.push_scroll(cx, salt ~ 0x7A11, .Horizontal, {}, {core.SIZE_GROW, core.SIZE_CHILDREN}, smooth = false, scrollbar = .Auto)
	outer := core.push_box(cx, {
		label       = "markdown-table",
		salt        = salt,
		flags       = {.Draw_Border, .Clip},
		layout_axis = .Vertical,
		size_spec   = {core.size_fixed(table_w), core.SIZE_CHILDREN},
		style       = {
			border_color = the.colors.border,
			border_width = 1,
			corner_radii = {4, 4, 4, 4},
		},
	}, loc)
	if outer == nil {
		return
	}
	markdown_table_row(cx, the, header, &aligns, columns, true, salt ~ 1, &widths, notes, clicked_out, loc)
	row_index := 0
	for body < len(b.text) {
		line, next := markdown_line_at(b.text, body)
		if markdown_line_starts_block(line) {
			break
		}
		_ = core.leaf(cx, {
			label     = "markdown-table-separator",
			salt      = uintptr(0xA00 + row_index + 1),
			flags     = {.Draw_Bg},
			size_spec = {core.SIZE_GROW, core.size_fixed(1)},
			style     = {bg_color = the.colors.border},
		}, loc)
		markdown_table_row(cx, the, line, &aligns, columns, false, salt ~ uintptr(0x100 + row_index + 1), &widths, notes, clicked_out, loc)
		row_index += 1
		body = next
	}
	core.pop_box(cx) // table
	core.pop_box(cx) // horizontal scroller
}

// markdown_math_display_runs parses a paragraph that is exactly one display
// expression (`$$...$$` or `\[...\]`) and returns its TeX runs.
@(private)
markdown_math_display_runs :: proc(cx: ^core.Context, text: string) -> (Math_Out, bool) {
	if text == "" {
		return {}, false
	}
	buf := markdown_inline_alloc_spans(cx, len(text))
	if buf == nil {
		return {}, false
	}
	n := markdown_parse_inline_opts(text, buf, {math = true})
	if n != 1 || buf[0].kind != .Math || !buf[0].display {
		return {}, false
	}
	o := math_build(cx, buf[0].text)
	if o.n == 0 {
		return {}, false
	}
	return o, true
}

// markdown_math_display_draw lays the display runs out as one horizontal row of
// text leaves. Unlike the inline rich row, each leaf can carry a vertical
// translate, so super/subscripts are genuinely raised/lowered as well as
// smaller; baseline alignment keeps the ordinary runs on one line.
@(private)
markdown_math_display_draw :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	o: Math_Out,
	salt: uintptr,
	loc: runtime.Source_Code_Location,
) {
	base := the.metrics.font_body
	if base <= 0 {
		base = 14
	}
	base *= 1.15
	row := core.push_box(cx, {
		label       = "markdown-math-block",
		salt        = salt,
		flags       = {.Draw_Bg, .Clip},
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		justify     = .Center,
		padding     = {8, 8, 8, 8},
		style       = {
			bg_color     = the.colors.surface,
			corner_radii = {the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm, the.metrics.radius_sm},
		},
	}, loc)
	if row == nil {
		return
	}
	for run in o.runs[:o.n] {
		if run.text == "" {
			continue
		}
		size := base
		rise: f32 = 0
		weight: u16 = 0
		italic := false
		switch run.kind {
		case .Normal:
		case .Super:
			size = base * 0.72
			rise = -base * 0.36
		case .Sub:
			size = base * 0.72
			rise = base * 0.16
		}
		switch run.style {
		case .Roman:
		case .Bold:
			weight = 700
		case .Italic:
			italic = true
		}
		leaf := core.leaf(cx, {
			label     = "markdown-math-run",
			flags     = {.Draw_Text, .Align_Baseline},
			size_spec = {core.size_text(), core.size_text()},
			style     = {
				text_color   = the.colors.fg,
				font_size_dip = size,
				font_weight  = weight,
				font_italic  = italic,
			},
			text      = run.text,
		}, loc)
		if leaf != nil {
			leaf.translate[1] = rise
		}
	}
	core.pop_box(cx)
}

// markdown_plain_with_notes is the unstyled fallback text: TeX delimiters are
// consumed through the plain scan and footnote references become `[n]`.
@(private)
markdown_plain_with_notes :: proc(cx: ^core.Context, text: string, math: bool, notes: ^Markdown_Footnote_Table) -> string {
	plain := math ? markdown_math_plain_scan(cx, text) : text
	if notes != nil {
		plain = markdown_replace_footnotes(cx, plain, notes)
	}
	return plain
}

@(private)
markdown_draw_block :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	b: Block,
	salt: uintptr,
	styled: bool,
	width_dip: f32,
	math: bool,
	wrap_code: bool,
	code_font: string,
	lines_out: ^int,
	notes: ^Markdown_Footnote_Table = nil,
	clicked_out: ^int = nil,
	loc := #caller_location,
) -> (spans: int) {
	#partial switch b.kind {
	case .Blank:
		return

	case .Heading:
		if styled {
			if n, nlines, ok := markdown_styled_text(cx, the, b.text, width_dip, salt, false, markdown_heading_size_scale(the, b.level), math, markdown_heading_weight(b.level), notes = notes, clicked_out = clicked_out, loc = loc); ok {
				lines_out^ += nlines
				return n
			} else {
				spans = n
			}
		}
		plain := markdown_plain_with_notes(cx, b.text, math, notes)
		role := b.level <= 2 ? core.Text_Role.Title : core.Text_Role.Body
		_ = core.label(cx, plain, role, loc)
		return

	case .Paragraph:
		text := markdown_join_paragraph(cx, b.text)
		display_hint := len(text) >= 4 &&
			((strings.has_prefix(text, "$$") && text[len(text)-2:] == "$$") ||
			 (strings.has_prefix(text, "\\[") && text[len(text)-2:] == "\\]"))
		if math && styled && display_hint {
			if runs, ok := markdown_math_display_runs(cx, text); ok {
				markdown_math_display_draw(cx, the, runs, salt, loc)
				lines_out^ += 1
				return 1
			}
		}
		if styled {
			if n, nlines, ok := markdown_styled_text(cx, the, text, width_dip, salt, false, 1, math, 0, notes = notes, clicked_out = clicked_out, loc = loc); ok {
				lines_out^ += nlines
				return n
			} else {
				spans = n
			}
		}
		plain := markdown_plain_with_notes(cx, text, math, notes)
		_ = markdown_text_leaf(cx, the, "markdown-p", plain, salt, loc)
		return

	case .Bullet_Item:
		if b.task {
			indent_space := f32(b.indent) * markdown_list_marker_w(the)
			row := core.push_box(cx, {
				label       = "markdown-task",
				salt        = salt,
				layout_axis = .Horizontal,
				size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
				padding     = {indent_space, 0, 0, 0},
				gap         = the.metrics.space_sm,
				align       = .Start,
			}, loc)
			if row == nil {
				return
			}
			marker_flags := core.Box_Flags{.Draw_Border}
			marker_bg := [4]f32{}
			if b.checked {
				marker_flags += {.Draw_Bg}
				marker_bg = the.colors.primary
			}
			// mygo's check box: 0.95em square, radius max(3, size/5), a 1.5 DIP
			// muted border while empty, a solid accent fill while checked.
			task_r := f32(max(3, MARKDOWN_TASK_SIZE_DIP / 5))
			marker := core.push_box(cx, {
				label     = "markdown-task-box",
				flags     = marker_flags,
				size_spec = {core.size_fixed(MARKDOWN_TASK_SIZE_DIP), core.size_fixed(MARKDOWN_TASK_SIZE_DIP)},
				justify   = .Center,
				align     = .Center,
				style     = {
					bg_color      = marker_bg,
					border_color  = b.checked ? the.colors.primary : the.colors.fg_muted,
					border_width  = b.checked ? 0 : 1.5,
					corner_radii = {task_r, task_r, task_r, task_r},
				},
			}, loc)
			if marker != nil {
				core.a11y_annotate_id(cx, marker.id, .Checkbox, b.text, b.checked ? "on" : "off")
				if b.checked {
					_ = core.icon_leaf(cx, .Check, MARKDOWN_TASK_ICON_DIP, the.colors.on_primary, loc)
				}
				core.pop_box(cx)
			}
			text_width := width_dip
			if text_width > 0 {
				text_width = max(1, text_width - indent_space - MARKDOWN_TASK_SIZE_DIP - the.metrics.space_sm)
			}
			styled_drawn := false
			if styled {
				if n, nlines, ok := markdown_styled_text(cx, the, b.text, text_width, salt, false, 1, math, 0, notes = notes, clicked_out = clicked_out, loc = loc); ok {
					lines_out^ += nlines
					spans = n
					styled_drawn = true
				} else {
					spans = n
				}
			}
			if !styled_drawn {
				plain := markdown_plain_with_notes(cx, b.text, math, notes)
				_ = core.leaf(cx, {
					label     = "markdown-task-text",
					flags     = {.Draw_Text, .Wrap_Text},
					size_spec = {core.SIZE_GROW, core.size_text()},
					style     = {text_color = the.colors.fg, font_size_dip = the.metrics.font_body},
					text      = plain,
				}, loc)
			}
			core.pop_box(cx)
			return
		}
		bullets := [3]string{"•", "◦", "▪"}
		n, nlines, ok := markdown_list_item(cx, the, bullets[min(int(b.indent), 2)], .Center, b.text, f32(b.indent) * markdown_list_marker_w(the), width_dip, salt, styled, math, notes = notes, clicked_out = clicked_out, loc = loc)
		lines_out^ += nlines
		spans = n
		if !ok && !styled {
			plain := markdown_plain_with_notes(cx, b.text, math, notes)
			_ = markdown_text_leaf(cx, the, "markdown-li", plain, salt, loc)
		}
		return

	case .Ordered_Item:
		// The reference renders the number in the muted color, right-aligned in
		// the same marker column the bullets use; the item text keeps the body
		// color.
		number := fmt.tprintf("%d.", b.level)
		n, nlines, ok := markdown_list_item(cx, the, number, .End, b.text, f32(b.indent) * markdown_list_marker_w(the), width_dip, salt, styled, math, notes = notes, clicked_out = clicked_out, loc = loc)
		lines_out^ += nlines
		spans = n
		if !ok && !styled {
			plain := markdown_plain_with_notes(cx, b.text, math, notes)
			_ = markdown_text_leaf(cx, the, "markdown-oli", plain, salt, loc)
		}
		return

	case .Quote:
		row := core.push_box(cx, {
			label       = "markdown-quote",
			salt        = salt,
			layout_axis = .Horizontal,
			size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
			gap         = the.metrics.space_sm,
		}, loc)
		if row == nil {
			return
		}
		_ = core.leaf(cx, {
			label     = "markdown-quote-bar",
			flags     = {.Draw_Bg},
			size_spec = {core.size_fixed(3), core.SIZE_GROW},
			style     = {
				bg_color     = the.colors.border,
			},
		}, loc)
		text_width := width_dip
		if text_width > 0 {
			text_width = max(1, text_width - 3 - the.metrics.space_sm)
		}
		drawn := false
		if styled {
			if n, nlines, ok := markdown_styled_text(cx, the, b.text, text_width, salt, true, 1, math, 0, notes = notes, clicked_out = clicked_out, loc = loc); ok {
				lines_out^ += nlines
				spans = n
				drawn = true
			} else {
				spans = n
			}
		}
		if !drawn {
			plain := markdown_plain_with_notes(cx, b.text, math, notes)
			_ = core.leaf(cx, {
				label     = "markdown-quote-text",
				flags     = {.Draw_Text, .Wrap_Text},
				size_spec = {core.SIZE_GROW, core.size_text()},
				style     = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body},
				text      = plain,
			}, loc)
		}
		core.pop_box(cx)
		return

	case .Code:
		box := core.push_box(cx, {
			label       = "markdown-code",
			salt        = salt,
			flags       = {.Draw_Bg, .Draw_Border, .Clip},
			layout_axis = .Vertical,
			size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
			// mygo theme: CodeBlockPadding 0.85em on the sides/bottom, and the
			// header row carries its own 0.35em top padding.
			padding     = {12, 4, 12, 12},
			gap         = 2,
			style       = {
				bg_color     = the.colors.surface,
				border_color = the.colors.border,
				border_width = 1,
				corner_radii = {the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md, the.metrics.radius_md},
			},
		}, loc)
		if box == nil {
			return
		}
		// mygo: a header strip with the fence's language on the left and a
		// Copy control on the right.
		if b.text != "" || len(b.lang) > 0 {
			if head := core.push_box(cx, {
				label       = "markdown-code-head",
				salt        = salt,
				layout_axis = .Horizontal,
				size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
				gap         = the.metrics.space_sm,
				align       = .Center,
			}, loc); head != nil {
				if len(b.lang) > 0 {
					_ = core.leaf(cx, {
						label     = "markdown-code-lang",
						salt      = salt + 1,
						flags     = {.Draw_Text},
						size_spec = {core.size_text(), core.size_text()},
						style     = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_caption},
						text      = b.lang,
					}, loc)
				}
				_ = core.leaf(cx, {
					label     = "markdown-code-head-fill",
					size_spec = {core.SIZE_GROW, core.size_fixed(1)},
				}, loc)
				copy_row := core.push_box(cx, {
					label       = "markdown-code-copy",
					salt        = salt + 2,
					layout_axis = .Horizontal,
					flags       = {.Clickable},
					size_spec   = {core.size_children(), core.size_children()},
					padding     = {4, 2, 4, 2},
					gap         = 4,
					align       = .Center,
					style       = {
						corner_radii = {5, 5, 5, 5},
					},
				}, loc)
				if copy_row != nil {
					// mygo's copy control: "Copy", then "Copied" with a check for
					// two seconds. The deadline rides in the box cache so it
					// outlives the frame.
					now_s := f32(f64(cx.win.now_ns) / 1e9)
					copied := false
					if copy_row.state != nil {
						start := copy_row.state.custom_f32[0]
						if start > 0 && now_s >= start && now_s - start < 2 {
							copied = true
							core.request_frame_in(cx, 0.25)
						}
						if copy_row.state.hot_t > 0.01 {
							bg := the.colors.fg
							bg[3] = 0.08 * clamp(copy_row.state.hot_t, 0, 1)
							copy_row.style.bg_color = bg
							copy_row.flags += {.Draw_Bg}
						}
					}
					_ = core.icon_leaf(cx, copied ? .Check : .Copy, 11, the.colors.fg_muted, loc)
					_ = core.leaf(cx, {
						label     = "markdown-code-copy-text",
						flags     = {.Draw_Text},
						size_spec = {core.size_text(), core.size_text()},
						style     = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_caption},
						text      = copied ? "Copied" : "Copy",
					}, loc)
					if !core.is_disabled(cx) && core.was_clicked(cx, copy_row.id) > 0 {
						if cx.win.clipboard_set != nil {
							_ = cx.win.clipboard_set(cx.win.clipboard_data, b.text)
						}
						if copy_row.state != nil {
							copy_row.state.custom_f32[0] = now_s
						}
						core.request_frame_in(cx, 0.25)
					}
					core.pop_box(cx)
				}
				core.pop_box(cx)
			}
		}
		if b.text != "" {
			// Split the body into lines without allocating: the slice is source
			// memory and each line stays a slice into it. Go fences additionally
			// go through the tokenizer and draw as coloured rich runs.
			go_syntax := markdown_code_lang_is_go(b.lang)
			in_block_comment := false
			in_raw_string := false
			code_rows := 0
			start := 0
			line_idx := 0
			for {
				end := start
				for end < len(b.text) && b.text[end] != '\n' {
					end += 1
				}
				line := b.text[start:end]
				if len(line) > 0 && line[len(line)-1] == '\r' {
					line = line[:len(line)-1]
				}
				if line == "" {
					line = " " // keep the empty code line's height
				}
				if go_syntax && markdown_code_draw_line(cx, the, line, width_dip, wrap_code, salt, code_font,
					&in_block_comment, &in_raw_string, &code_rows, loc) {
					line_idx += 1
					if end >= len(b.text) {
						break
					}
					start = end + 1
					continue
				}
				line_flags := core.Box_Flags{.Draw_Text}
				if wrap_code {
					line_flags += {.Wrap_Text}
				}
				_ = core.leaf(cx, {
					label     = "markdown-code-line",
					salt      = uintptr(line_idx + 1),
					flags     = line_flags,
					size_spec = {core.SIZE_GROW, core.size_text()},
					style     = {text_color = the.colors.fg, font_size_dip = the.metrics.font_body * 0.875, font_family = code_font},
					text      = line,
				}, loc)
				line_idx += 1
				if end >= len(b.text) {
					break
				}
				start = end + 1
			}
		}
		core.pop_box(cx)
		return

	case .Rule:
		_ = core.leaf(cx, {
			label     = "markdown-rule",
			salt      = salt,
			flags     = {.Draw_Bg},
			size_spec = {core.SIZE_GROW, core.size_fixed(1)},
			style     = {bg_color = the.colors.border},
		}, loc)
		return

	case .Table:
		markdown_draw_table(cx, the, b, salt, notes, clicked_out, loc)
		return
	}
	return
}

@(private)
Markdown_Footnote_Table :: struct {
	ids:   [MARKDOWN_MAX_FOOTNOTES]string,
	texts: [MARKDOWN_MAX_FOOTNOTES]string,
	count: int,
}

@(private)
markdown_footnote_index :: proc(table: ^Markdown_Footnote_Table, id: string) -> int {
	for i in 0 ..< table.count {
		if table.ids[i] == id {
			return i
		}
	}
	return -1
}

@(private)
markdown_footnote_digits :: proc(n: int) -> int {
	d := 1
	v := n
	for v >= 10 {
		v /= 10
		d += 1
	}
	return d
}

@(private)
markdown_footnote_ref :: proc(text: string, i: int, table: ^Markdown_Footnote_Table) -> (end: int, index: int) {
	if i + 2 >= len(text) || text[i] != '[' || text[i+1] != '^' {
		return -1, -1
	}
	if i > 0 && text[i-1] == '!' {
		return -1, -1
	}
	j := i + 2
	for j < len(text) && text[j] != ']' {
		ch := text[j]
		if ch == '[' || ch == '\r' || ch == '\n' {
			return -1, -1
		}
		j += 1
	}
	if j == i + 2 || j >= len(text) {
		return -1, -1
	}
	if j + 1 < len(text) && (text[j+1] == '(' || text[j+1] == ':') {
		return -1, -1
	}
	idx := markdown_footnote_index(table, text[i+2:j])
	if idx < 0 {
		return -1, -1
	}
	return j, idx
}

// markdown_footnote_write copies text to dst when non-nil, replacing bare
// references with [N]. A nil dst is the sizing pass. Escapes and complete
// backtick spans are copied verbatim.
@(private)
markdown_footnote_write :: proc(text: string, table: ^Markdown_Footnote_Table, dst: []u8) -> (written: int, refs: int) {
	i := 0
	for i < len(text) {
		c := text[i]
		if c == '\\' && i + 1 < len(text) && markdown_inline_escapable(text[i+1]) {
			if dst != nil {
				dst[written] = c
				dst[written+1] = text[i+1]
			}
			written += 2
			i += 2
			continue
		}
		if c == '`' {
			j := i + 1
			for j < len(text) {
				if text[j] == '\\' && j + 1 < len(text) && markdown_inline_escapable(text[j+1]) {
					j += 2
					continue
				}
				if text[j] == '`' {
					break
				}
				j += 1
			}
			end := j < len(text) ? j + 1 : i + 1
			if dst != nil {
				copy(dst[written:], text[i:end])
			}
			written += end - i
			i = end
			continue
		}
		if c == '[' {
			if close, idx := markdown_footnote_ref(text, i, table); close >= 0 {
				digits := markdown_footnote_digits(idx + 1)
				if dst != nil {
					dst[written] = '['
					v := idx + 1
					for k := digits; k >= 1; k -= 1 {
						dst[written+k] = u8('0' + v % 10)
						v /= 10
					}
					dst[written+digits+1] = ']'
				}
				written += digits + 2
				refs += 1
				i = close + 1
				continue
			}
		}
		if dst != nil {
			dst[written] = c
		}
		written += 1
		i += 1
	}
	return
}

@(private)
markdown_replace_footnotes :: proc(cx: ^core.Context, text: string, table: ^Markdown_Footnote_Table) -> string {
	if table.count == 0 || !strings.contains(text, "[^") {
		return text
	}
	need, refs := markdown_footnote_write(text, table, nil)
	if refs == 0 {
		return text
	}
	buf, err := virtual.arena_alloc(cx.arena, uint(need), 1)
	if err != nil || buf == nil {
		return text
	}
	dst := ([^]u8)(raw_data(buf))
	_, _ = markdown_footnote_write(text, table, dst[:need])
	return string(dst[:need])
}

@(private)
markdown_collect_footnotes :: proc(blocks: []Block, table: ^Markdown_Footnote_Table) {
	table^ = Markdown_Footnote_Table{}
	for b in blocks {
		if b.kind != .Footnote_Def || table.count >= len(table.ids) {
			continue
		}
		id, text, ok := markdown_footnote_def(b.text)
		if !ok || markdown_footnote_index(table, id) >= 0 {
			continue
		}
		table.ids[table.count] = id
		table.texts[table.count] = text
		table.count += 1
	}
}

// markdown_footnote_bracket formats the inline reference label (`[n]`) into
// the frame arena.
@(private)
markdown_footnote_bracket :: proc(cx: ^core.Context, number: int) -> string {
	digits := markdown_footnote_digits(number)
	buf, err := virtual.arena_alloc(cx.arena, uint(digits + 2), 1)
	if err != nil || buf == nil {
		return "[?]"
	}
	dst := ([^]u8)(raw_data(buf))
	dst[0] = '['
	v := number
	for k := digits; k >= 1; k -= 1 {
		dst[k] = u8('0' + v % 10)
		v /= 10
	}
	dst[digits+1] = ']'
	return string(dst[:digits+2])
}

@(private)
markdown_footnote_line :: proc(cx: ^core.Context, number: int, text: string) -> string {
	digits := markdown_footnote_digits(number)
	need := digits + 3 + len(text)
	buf, err := virtual.arena_alloc(cx.arena, uint(need), 1)
	if err != nil || buf == nil {
		return text
	}
	dst := ([^]u8)(raw_data(buf))
	dst[0] = '['
	v := number
	for k := digits; k >= 1; k -= 1 {
		dst[k] = u8('0' + v % 10)
		v /= 10
	}
	dst[digits+1] = ']'
	dst[digits+2] = ' '
	copy(dst[digits+3:need], text)
	return string(dst[:need])
}
// markdown_scroll_owner_handle finds the nearest Scrollable ancestor (stopping
// at a Floating boundary, matching core's hit routing) and returns its handle.
@(private)
markdown_scroll_owner_handle :: proc(b: ^core.Box) -> core.Scroll_Handle {
	for n := b; n != nil; n = n.parent {
		if .Scrollable in n.flags {
			return {id = n.id, pad = n.padding}
		}
		if .Floating in n.flags {
			break
		}
	}
	return {}
}

// markdown_footnote_row draws one definition as mygo's footnote view does: a
// muted number in a 1.6em column, then the definition muted at 0.875em.
@(private)
markdown_footnote_row :: proc(
	cx: ^core.Context,
	the: ^core.Theme,
	number: int,
	text: string,
	width_dip: f32,
	salt: uintptr,
	math: bool,
	notes: ^Markdown_Footnote_Table,
	clicked_out: ^int = nil,
	loc := #caller_location,
) -> (spans, lines: int, ok: bool, row_id: core.Box_ID, owner: core.Scroll_Handle) {
	row := core.push_box(cx, {
		label       = "markdown-footnote-row",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
		padding     = {0, the.metrics.font_body * 0.25, 0, 0},
		align       = .Start,
	}, loc)
	if row == nil {
		return
	}
	defer core.pop_box(cx)
	row_id = row.id
	owner = markdown_scroll_owner_handle(row)
	marker_w := 1.6 * the.metrics.font_body
	if col := core.push_box(cx, {
		label       = "markdown-footnote-marker",
		salt        = salt,
		layout_axis = .Horizontal,
		size_spec   = {core.size_fixed(marker_w), core.SIZE_CHILDREN},
	}, loc); col != nil {
		_ = core.leaf(cx, {
			label     = "markdown-footnote-marker-text",
			flags     = {.Draw_Text},
			size_spec = {core.size_fixed(marker_w), core.size_text()},
			style     = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body * 0.875},
			text      = fmt.tprintf("%d.", number),
		}, loc)
		core.pop_box(cx)
	}
	text_width := width_dip
	if text_width > 0 {
		text_width = max(1, text_width - marker_w)
	}
	if n, nlines, kok := markdown_styled_text(cx, the, text, text_width, salt, true, 0.875, math, 0, notes = notes, clicked_out = clicked_out, loc = loc); kok {
		return n, nlines, true, row_id, owner
	}
	_ = core.leaf(cx, {
		label     = "markdown-footnote-text",
		flags     = {.Draw_Text, .Wrap_Text},
		size_spec = {core.SIZE_GROW, core.size_text()},
		style     = {text_color = the.colors.fg_muted, font_size_dip = the.metrics.font_body * 0.875},
		text      = markdown_plain_with_notes(cx, text, math, notes),
	}, loc)
	return 0, 1, true, row_id, owner
}


// markdown_line_height is the line-height multiple the blocks inherit. The
// reference viewer lays Markdown out at 1.5 x its body (21 DIP on a 14 DIP
// body); Theme_Metrics.line_height carries that body line box in DIP, so a
// theme whose body token is smaller still gets the same physical rhythm.
@(private)
markdown_line_height :: proc(the: ^core.Theme) -> f32 {
	if the == nil || the.metrics.font_body <= 0 || the.metrics.line_height <= 0 {
		return 0
	}
	return the.metrics.line_height / the.metrics.font_body
}

// markdown_view parses `src` and draws the blocks as a vertical column of the
// given width. Blank lines are parsed but not drawn; footnote definitions are
// drawn as end rows instead of in place; every other block is its own box.
markdown_view :: proc(cx: ^core.Context, src: string, opts: View_Options = {}, loc := #caller_location) -> (res: View_Result) {
	if cx == nil || cx.arena == nil {
		return
	}
	the := cx.theme
	if the == nil {
		the = &core.DEFAULT_DARK
	}

	blocks: [MARKDOWN_MAX_BLOCKS]Block
	budget := MARKDOWN_MAX_BLOCKS
	if opts.max_blocks > 0 && opts.max_blocks < budget {
		budget = opts.max_blocks
	}
	res.blocks = markdown_parse(src, blocks[:budget])
	footnotes: Markdown_Footnote_Table
	markdown_collect_footnotes(blocks[:res.blocks], &footnotes)

	width_spec := opts.width_dip > 0 ? core.size_fixed(opts.width_dip) : core.SIZE_GROW
	draw_width := opts.width_dip
	if draw_width <= 0 {
		draw_width = 760
	}
	if opts.max_width > 0 {
		draw_width = min(draw_width, opts.max_width)
	}
	root := core.push_box(cx, {
		label       = "markdown",
		salt        = opts.salt,
		layout_axis = .Vertical,
		size_spec   = {width_spec, core.SIZE_CHILDREN},
		style       = {line_height = markdown_line_height(the)},
	}, loc)
	if root == nil {
		return
	}
	pending_note := -1
	note_rows: [MARKDOWN_MAX_FOOTNOTES]core.Box_ID
	note_owners: [MARKDOWN_MAX_FOOTNOTES]core.Scroll_Handle
	prev_kind := Block_Kind.Blank
	for i in 0 ..< res.blocks {
		b := blocks[i]
		if b.kind == .Blank || b.kind == .Footnote_Def {
			continue
		}
		if b.kind != .Code && b.text != "" && !opts.styled {
			b.text = markdown_replace_footnotes(cx, b.text, &footnotes)
		}
		// mygo's margins: headings open a section, a run of list items stays
		// tight, and every plain block breathes. The first drawn block gets no
		// top margin (the reference's `first := true` rule).
		gap := prev_kind == .Blank ? 0 : markdown_block_gap(prev_kind, b)
		wrapped := gap > 0
		if wrapped {
			row := core.push_box(cx, {
				label       = "markdown-block",
				salt        = uintptr(i) + 1,
				layout_axis = .Vertical,
				size_spec   = {core.SIZE_GROW, core.SIZE_CHILDREN},
				margin      = {0, gap, 0, 0},
			}, loc)
			if row == nil {
				wrapped = false
			}
		}
		clicked_note := -1
		res.spans += markdown_draw_block(cx, the, b, uintptr(i)+1, opts.styled, draw_width, opts.math, opts.wrap_code, opts.code_font, &res.lines, &footnotes, clicked_out = &clicked_note, loc = loc)
		if clicked_note >= 0 {
			pending_note = clicked_note
		}
		res.drawn += 1
		if wrapped {
			core.pop_box(cx)
		}
		prev_kind = b.kind
	}
	for i in 0 ..< footnotes.count {
	 clicked_note := -1
		if opts.styled {
			n, nlines, ok, row_id, owner := markdown_footnote_row(cx, the, i + 1, footnotes.texts[i], draw_width, opts.salt ~ uintptr(0x900 + i + 1), opts.math, &footnotes, clicked_out = &clicked_note, loc = loc)
			res.spans += n
			res.lines += nlines
			note_rows[i] = row_id
			note_owners[i] = owner
			if !ok {
				text := markdown_footnote_line(cx, i + 1, footnotes.texts[i])
				if leaf := markdown_text_leaf(cx, the, "markdown-footnote", text, opts.salt ~ uintptr(0x800 + i + 1), loc); leaf != nil {
					note_rows[i] = leaf.id
					note_owners[i] = markdown_scroll_owner_handle(leaf)
				}
			}
		} else {
			text := markdown_footnote_line(cx, i + 1, footnotes.texts[i])
			if leaf := markdown_text_leaf(cx, the, "markdown-footnote", text, opts.salt ~ uintptr(0x800 + i + 1), loc); leaf != nil {
				note_rows[i] = leaf.id
				note_owners[i] = markdown_scroll_owner_handle(leaf)
			}
		}
		if clicked_note >= 0 {
			pending_note = clicked_note
		}
		res.drawn += 1
	}
	if pending_note >= 0 && pending_note < footnotes.count && note_rows[pending_note] != 0 && note_owners[pending_note].id != 0 {
		core.scroll_both_reveal(cx, note_owners[pending_note], note_rows[pending_note])
	}
	core.pop_box(cx)
	return
}
