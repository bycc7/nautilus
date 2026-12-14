package odui_shape

import "core:mem"
import "core:unicode"

// §5.2 CJK line breaking: a精简 UAX #14 subset. Break opportunities are
// computed once per Shaped_Run and reused by every frame's Pass 3, so drawing
// never re-breaks text.

// 行首禁则: these may never start a line.
LINE_START_FORBIDDEN :: []rune{
	'，', '。', '、', '；', '：', '？', '！', '）', '》', '」', '』', '】',
	'”', '’', '％', '℃', '）', '］', '｝', '〉', '〕', '〗', '〙', '〛',
	'.', ',', ';', ':', '?', '!', ')', ']', '}', '%',
}

// 行尾禁则: these may never end a line.
LINE_END_FORBIDDEN :: []rune{
	'（', '《', '「', '『', '【', '“', '‘', '￥', '$', '（', '［', '｛',
	'〈', '〔', '〖', '〘', '〚', '(', '[', '{',
}

is_line_start_forbidden :: proc(cp: rune) -> bool {
	for c in LINE_START_FORBIDDEN {
		if c == cp {
			return true
		}
	}
	return false
}

is_line_end_forbidden :: proc(cp: rune) -> bool {
	for c in LINE_END_FORBIDDEN {
		if c == cp {
			return true
		}
	}
	return false
}

// is_cjk reports whether `cp` participates in per-character breaking.
is_cjk :: proc(cp: rune) -> bool {
	return (cp >= 0x2E80 && cp <= 0x9FFF) ||
	       (cp >= 0xAC00 && cp <= 0xD7AF) ||
	       (cp >= 0xF900 && cp <= 0xFAFF) ||
	       (cp >= 0xFF00 && cp <= 0xFFEF) ||
	       (cp >= 0x20000 && cp <= 0x3FFFF)
}

// is_word_char: latin letters/digits/underscore bind into words (§5.2).
is_word_char :: proc(cp: rune) -> bool {
	return unicode.is_letter(cp) || unicode.is_digit(cp) || cp == '_' || cp == '-'
}

// break_opportunities fills `out` with glyph indices that may start a line,
// applying kinsoku rules: a closing punctuation never starts a line (retreat
// one unit) and an opening punctuation never ends one (advance one unit).
break_opportunities :: proc(
	codepoints: []rune,
	glyph_count: int,
	out: ^[dynamic]u32,
	allocator := context.allocator,
) {
	clear(out)
	if glyph_count == 0 || len(codepoints) == 0 {
		return
	}
	// Candidate breaks: after a space run, between CJK chars, before a CJK char
	// that follows a word, and at any transition out of a word when the next
	// unit cannot fit as part of it.
	n := min(glyph_count, len(codepoints))
	for i in 0 ..< n {
		cp := codepoints[i]
		next := codepoints[i + 1] if i + 1 < n else rune(0)

		if cp == ' ' || cp == '\t' || cp == '\n' {
			// Break after whitespace, skipping further whitespace.
			j := i
			for j + 1 < n && (codepoints[j + 1] == ' ' || codepoints[j + 1] == '\t') {
				j += 1
			}
			append(out, u32(j + 1))
			continue
		}
		if cp == '-' {
			append(out, u32(i + 1))
			continue
		}
		if next == 0 {
			continue
		}
		if is_cjk(cp) || is_cjk(next) {
			if is_cjk(cp) && is_cjk(next) {
				append(out, u32(i + 1))
			} else if is_cjk(cp) && is_word_char(next) {
				append(out, u32(i + 1))
			} else if is_word_char(cp) && is_cjk(next) {
				append(out, u32(i + 1))
			}
		}
	}
	if len(out) == 0 {
		return
	}

	// Kinsoku pass: push a break that would strand punctuation.
	// 行首禁则: if the char right after a break is forbidden, retreat the break
	// to the previous opportunity (never past 0).
	// 行尾禁则: if the char right before a break is forbidden, advance it.
	i := 0
	for i < len(out) {
		b := int(out[i])
		drop := false
		// §5.2 multi-step retreat: consecutive forbidden punctuation (e.g.
		// "」。" after a break) retreats until the line starts with a legal
		// character, walking through every earlier opportunity.
		for b > 0 && b < n && is_line_start_forbidden(codepoints[b]) {
			prev: u32 = 0
			for k in 0 ..< i {
				if out[k] < u32(b) {
					prev = out[k]
				}
			}
			if prev == 0 {
				// No earlier opportunity: bundle the punctuation with the
				// preceding character by removing this break entirely.
				drop = true
				break
			}
			b = int(prev)
			out[i] = prev
			// loop again: the retreated position may still lead with a
			// forbidden char.
		}
		// Advance while the preceding char may not end a line.
		if !drop {
			for b > 0 && b < n && is_line_end_forbidden(codepoints[b - 1]) {
				b += 1
				out[i] = u32(b)
				if b >= n {
					drop = true
					break
				}
			}
		}
		if drop {
			ordered_remove(out, i)
		} else {
			i += 1
		}
	}
	_ = allocator
}

// measure_line_width sums advances for glyphs [first, first+count).
measure_line_width :: proc(glyphs: []Shaped_Glyph, first: int, count: int) -> f32 {
	if count <= 0 {
		return 0
	}
	end := min(first + count, len(glyphs))
	if first >= end {
		return 0
	}
	edge: f32 = 0
	for i in first ..< end {
		edge = max(edge, glyphs[i].x + glyphs[i].advance)
	}
	return edge - glyphs[first].x
}

run_width_at :: proc(run: ^Shaped_Run, first, upto: int) -> f32 {
	if upto <= first {
		return 0
	}
	edge: f32 = 0
	end := min(upto, len(run.glyphs))
	for i in first ..< end {
		edge = max(edge, run.glyphs[i].x + run.glyphs[i].advance)
	}
	return edge - run.glyphs[first].x
}

// The wrap loop asks for the width of [line_start, i) many times per line.
// prefix[k] holds max(0, glyph.x+advance) over [line_start, k), so a query is
// O(1) and building the table costs one pass per line instead of rescanning
// the range on every probe (the old run_width_at was O(n) per call).
fill_width_prefix :: proc(run: ^Shaped_Run, prefix: []f32, from, to: int) {
	for k in from ..< to {
		g := run.glyphs[k]
		prefix[k + 1] = max(prefix[k], g.x + g.advance)
	}
}

prefix_width :: proc(run: ^Shaped_Run, prefix: []f32, first, upto: int) -> f32 {
	if upto <= first {
		return 0
	}
	return prefix[upto] - run.glyphs[first].x // prefix[first] is 0 at each line start
}

// wrap_run splits a Shaped_Run into lines that fit `max_width`. Returns the
// spans (allocated with `allocator`) and total height.
wrap_run :: proc(
	run: ^Shaped_Run,
	max_width: f32,
	allocator: mem.Allocator,
) -> (lines: []Line_Span, height: f32, penalty: f32) {
	lines_dyn := make([dynamic]Line_Span, 0, 8, allocator)
	if run == nil || len(run.glyphs) == 0 {
		return lines_dyn[:], 0, 0
	}
	if max_width <= 0 {
		append(&lines_dyn, Line_Span {
			first_glyph = 0, glyph_count = u32(len(run.glyphs)), width = run.width,
		})
		return lines_dyn[:], run.line_height, 0
	}
	prefix := make([]f32, len(run.glyphs) + 1, allocator)

	// Soft-wrap the glyph range [seg_start, seg_end), honoring break_opps.
	wrap_segment := proc(run: ^Shaped_Run, seg_start, seg_end: int, max_width: f32,
	                     prefix: []f32, lines_dyn: ^[dynamic]Line_Span, penalty: ^f32) {
		if seg_end <= seg_start {
			// An empty segment still occupies one line (blank line).
			append(lines_dyn, Line_Span{first_glyph = u32(seg_start), glyph_count = 0, width = 0})
			return
		}
		line_start := seg_start
		i := seg_start
		prefix[line_start] = 0
		filled := line_start
		for i < seg_end {
			// Advance while it fits, extending the prefix table as we go.
			for i < seg_end {
				edge := max(prefix[i], run.glyphs[i].x + run.glyphs[i].advance)
				if edge - run.glyphs[line_start].x > max_width {
					break
				}
				prefix[i + 1] = edge
				filled = i + 1
				i += 1
			}
			if i == line_start {
				// Even one cluster overflows: keep its glyphs together.
				i = next_cluster_start(run, i, seg_end)
				if i == line_start {
					i = min(line_start + 1, seg_end)
				}
				penalty^ += 1
			} else if i < seg_end {
				// Prefer the last legal break point at or before i.
				best := -1
				for opp in run.break_opps {
					o := int(opp)
					if o > line_start && o <= i {
						if best < 0 || o > best {
							best = o
						}
					}
				}
				if best > line_start && prefix_width(run, prefix, line_start, best) <= max_width {
					i = best
				} else if prefix_width(run, prefix, line_start, i) > max_width {
					// Trim back to fit. Earlier prefix entries stay valid.
					for i > line_start + 1 && prefix_width(run, prefix, line_start, i) > max_width {
						i -= 1
					}
				}
			}
			snapped := snap_glyph_prefix(run, i)
			if snapped > line_start {
				i = snapped
			} else if snapped == line_start && i > line_start {
				i = next_cluster_start(run, line_start, seg_end)
				if i == line_start {
					i = min(line_start + 1, seg_end)
				}
			}
			// §5.2: a break that lands inside a word (no legal opportunity there)
			// is a forced character break; report it for diagnostics.
			if i < seg_end && i > line_start {
				legal := false
				for opp in run.break_opps {
					if int(opp) == i {
						legal = true
						break
					}
				}
				if !legal {
					penalty^ += 1
				}
			}
			if i > filled {
				fill_width_prefix(run, prefix, filled, i)
				filled = i
			}
			append(lines_dyn, Line_Span{
				first_glyph = u32(line_start),
				glyph_count = u32(i - line_start),
				width       = prefix_width(run, prefix, line_start, i),
			})
			line_start = i
			prefix[line_start] = 0
			filled = line_start
		}
	}

	// Split the run at hard breaks ('\n'); each segment is then soft-wrapped.
	seg_start := 0
	hb := 0
	for {
		seg_end := len(run.glyphs)
		if hb < len(run.hard_breaks) {
			seg_end = int(run.hard_breaks[hb])
		}
		wrap_segment(run, seg_start, seg_end, max_width, prefix, &lines_dyn, &penalty)
		if hb >= len(run.hard_breaks) {
			break
		}
		// Repeated hard breaks at the same glyph index encode blank lines:
		// the first entry is the segment boundary, each extra one is a blank.
		pos := run.hard_breaks[hb]
		run_count := 0
		for hb < len(run.hard_breaks) && run.hard_breaks[hb] == pos {
			run_count += 1
			hb += 1
		}
		for k in 1 ..< run_count {
			append(&lines_dyn, Line_Span{first_glyph = pos, glyph_count = 0, width = 0})
		}
		seg_start = int(pos)
	}
	height = f32(len(lines_dyn)) * run.line_height
	return lines_dyn[:], height, penalty
}
