package nautilus

// Adaptive UI scale. The odui theme owns text/spacing sizes; the fixed
// pixel constants this app carries (row heights, pane widths) go through
// `scl`, which every measurement site calls.
//
// Only sizes computed from `scl` respond.

@(private)
ui_scale: f32 = 1

// scl scales one logical-pixel measurement by the adaptive factor.
scl :: proc "contextless" (px: f32) -> f32 {
	return px * ui_scale
}
