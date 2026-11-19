package nautilus

// Every pane gets a hairline so adjacent panes read as separate pictures; the
// active one keeps the 2 px highlight it already had. The geometry is pure so
// the "both are drawn, in the right order and thickness" contract is provable
// without a renderer.

import "core:testing"
import rl "../vendor/skald"

@(test)
pane_border_marks_every_pane :: proc(t: ^testing.T) {
	rect := rl.Rect{10, 20, 400, 300}
	edges := pane_border_edges(rect, false, 1)
	testing.expectf(t, len(edges) == 4, "an inactive pane needs 4 edges, got %d", len(edges))
	for e in edges {
		testing.expectf(t, e.w > 0 && e.h > 0, "edge must have area: %v", e)
		testing.expectf(t, e.thickness == 1,
			"an inactive pane uses a hairline, got %d", e.thickness)
	}
}

@(test)
pane_border_highlights_the_active_pane :: proc(t: ^testing.T) {
	rect := rl.Rect{10, 20, 400, 300}
	edges := pane_border_edges(rect, true, 2)
	testing.expectf(t, len(edges) == 4, "an active pane needs 4 edges, got %d", len(edges))
	for e in edges {
		testing.expectf(t, e.thickness == 2,
			"the active pane keeps its 2 px highlight, got %d", e.thickness)
	}
}

@(test)
pane_border_edges_hug_the_rect :: proc(t: ^testing.T) {
	rect := rl.Rect{10, 20, 400, 300}
	for active in ([]bool{false, true}) {
		for e in pane_border_edges(rect, active, 2) {
			testing.expectf(t, e.x >= rect.x && e.y >= rect.y,
				"edge escapes the rect: %v vs %v", e, rect)
			testing.expectf(t, e.x + e.w <= rect.x + rect.w,
				"edge is wider than the rect: %v vs %v", e, rect)
			testing.expectf(t, e.y + e.h <= rect.y + rect.h,
				"edge is taller than the rect: %v vs %v", e, rect)
		}
	}
}

// A 1 px rect cannot hold a 2 px border; the thickness must clamp rather than
// paint outside the pane.
@(test)
pane_border_clamps_on_a_tiny_pane :: proc(t: ^testing.T) {
	rect := rl.Rect{0, 0, 1, 1}
	for e in pane_border_edges(rect, true, 2) {
		testing.expectf(t, e.w <= rect.w && e.h <= rect.h,
			"a 1 px pane cannot hold a 2 px edge: %v", e)
	}
}

// The pane frame must be brighter than the theme's own border token: at
// #2e323a against a #0f1115 background the seam between two panes was
// technically drawn but read as absent. `elevated` (#21242b) is DARKER than
// `border`, so it cannot be the answer — the frame uses a dedicated token one
// step up the grey ramp instead.
@(test)
pane_border_is_brighter_than_the_theme_border :: proc(t: ^testing.T) {
	th := rl.theme_dark()
	frame := pane_border_color(th, false)

	lum :: proc(c: rl.Color) -> f32 {
		return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
	}
	testing.expectf(t, lum(frame) > lum(th.color.border),
		"the pane frame (%.3f) must be brighter than border (%.3f)",
		lum(frame), lum(th.color.border))
	// ...and still darker than body text, or it becomes a highlight.
	testing.expectf(t, lum(frame) < lum(th.color.fg_muted),
		"the pane frame (%.3f) must stay below fg_muted (%.3f)",
		lum(frame), lum(th.color.fg_muted))
}

@(test)
pane_border_keeps_the_active_highlight :: proc(t: ^testing.T) {
	th := rl.theme_dark()
	testing.expectf(t, pane_border_color(th, true) == th.color.primary,
		"the active pane must keep the primary highlight")
}
