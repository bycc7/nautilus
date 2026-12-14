package odui_shape

// Cluster→byte editing helpers. A run's clusters are source-ordered; each span
// names the glyphs that came from one source cluster and its byte range. Phase
// 2 keeps RTL out, so a cluster's byte range is always ordered inside a line.

cluster_for_glyph :: proc(run: ^Shaped_Run, glyph: int) -> int {
	if run == nil {
		return -1
	}
	for span, i in run.clusters {
		if glyph >= int(span.first_glyph) && glyph < int(span.first_glyph + span.glyph_count) {
			return i
		}
	}
	return -1
}

cluster_for_byte :: proc(run: ^Shaped_Run, byte: u32) -> int {
	if run == nil || len(run.clusters) == 0 {
		return -1
	}
	for span, i in run.clusters {
		if byte >= span.byte_start && byte < span.byte_end {
			return i
		}
	}
	if byte >= run.clusters[len(run.clusters) - 1].byte_end {
		return len(run.clusters) - 1
	}
	return -1
}

// cluster_right_edge is the furthest glyph advance edge in a span. CoreText can
// place an attaching mark inside its base's advance, so the last glyph is not
// necessarily the rightmost.
@(private)
cluster_right_edge :: proc(run: ^Shaped_Run, span: Cluster_Span) -> f32 {
	edge: f32 = 0
	for i in 0 ..< int(span.glyph_count) {
		g := run.glyphs[int(span.first_glyph) + i]
		edge = max(edge, g.x + g.advance)
	}
	return edge
}

run_has_complex_clusters :: proc(run: ^Shaped_Run) -> bool {
	if run == nil {
		return false
	}
	for span in run.clusters {
		if span.glyph_count != 1 || span.rune_count != 1 {
			return true
		}
	}
	return false
}

// cluster_x_for_byte returns the run-relative x of a source byte boundary. A
// byte inside a multi-byte cluster snaps to the cluster start (or its end when
// end_bias is set).
cluster_x_for_byte :: proc(run: ^Shaped_Run, byte: u32, end_bias: bool) -> f32 {
	if run == nil || len(run.clusters) == 0 || len(run.glyphs) == 0 {
		return 0
	}
	first := run.clusters[0]
	if byte <= first.byte_start {
		return run.glyphs[first.first_glyph].x
	}
	for span in run.clusters {
		if byte < span.byte_start {
			// A skipped control run between clusters maps to the next cluster.
			return run.glyphs[span.first_glyph].x
		}
		start := run.glyphs[span.first_glyph].x
		end := cluster_right_edge(run, span)
		if byte <= span.byte_end {
			if byte <= span.byte_start {
				return start
			}
			if byte >= span.byte_end {
				return end
			}
			return end_bias ? end : start
		}
	}
	last := run.clusters[len(run.clusters) - 1]
	return cluster_right_edge(run, last)
}

// cluster_byte_for_x maps a run-relative x to the nearest cluster boundary.
cluster_byte_for_x :: proc(run: ^Shaped_Run, x: f32) -> u32 {
	if run == nil || len(run.clusters) == 0 || len(run.glyphs) == 0 {
		return 0
	}
	first := run.clusters[0]
	if x <= run.glyphs[first.first_glyph].x {
		return first.byte_start
	}
	best_byte: u32 = first.byte_start
	best_distance: f32 = abs(x - run.glyphs[first.first_glyph].x)
	for span in run.clusters {
		start := run.glyphs[span.first_glyph].x
		end := cluster_right_edge(run, span)
		if x >= start && x <= end {
			if x < (start + end) * 0.5 {
				return span.byte_start
			}
			return span.byte_end
		}
		d0 := abs(x - start)
		if d0 < best_distance {
			best_byte = span.byte_start
			best_distance = d0
		}
		d1 := abs(x - end)
		if d1 < best_distance {
			best_byte = span.byte_end
			best_distance = d1
		}
	}
	return best_byte
}

// snap_caret_byte normalizes a programmatic caret inside a cluster to its end;
// click/hit callers already choose start or end from x.
snap_caret_byte :: proc(run: ^Shaped_Run, byte: u32) -> u32 {
	i := cluster_for_byte(run, byte)
	if i < 0 {
		return byte
	}
	span := run.clusters[i]
	if byte <= span.byte_start {
		return span.byte_start
	}
	return span.byte_end
}

cluster_prev_byte :: proc(run: ^Shaped_Run, byte: u32) -> u32 {
	if run == nil || len(run.clusters) == 0 {
		return 0
	}
	prev: u32
	for span in run.clusters {
		if byte <= span.byte_start {
			return prev
		}
		if byte <= span.byte_end {
			return span.byte_start
		}
		prev = span.byte_end
	}
	return prev
}

cluster_next_byte :: proc(run: ^Shaped_Run, byte: u32) -> u32 {
	if run == nil || len(run.clusters) == 0 {
		return byte
	}
	for span in run.clusters {
		if byte < span.byte_start {
			return span.byte_start
		}
		if byte < span.byte_end {
			return span.byte_end
		}
	}
	return byte
}

// snap_glyph_prefix drops a glyph prefix that ends inside a multi-glyph
// cluster. It is used before emissive ellipsis/wrap decisions.
snap_glyph_prefix :: proc(run: ^Shaped_Run, prefix: int) -> int {
	if run == nil || prefix <= 0 || prefix >= len(run.glyphs) {
		return max(prefix, 0)
	}
	last := prefix - 1
	for span in run.clusters {
		if last >= int(span.first_glyph) && last < int(span.first_glyph + span.glyph_count) {
			if last < int(span.first_glyph + span.glyph_count) - 1 {
				return int(span.first_glyph)
			}
			return prefix
		}
	}
	return prefix
}

// next_cluster_start returns the first cluster start after `glyph`, or limit.
next_cluster_start :: proc(run: ^Shaped_Run, glyph, limit: int) -> int {
	if run == nil {
		return min(glyph + 1, limit)
	}
	for span in run.clusters {
		if int(span.first_glyph) > glyph {
			return min(int(span.first_glyph), limit)
		}
	}
	return limit
}
