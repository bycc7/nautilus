package nautilus

// Adaptive UI scale (issue: text rendered too small both windowed and
// fullscreen). Skald works in logical pixels, so OS display scaling is
// already accounted for; what was missing is a scale that follows the
// window itself. `view` samples the live window height on its first
// frame and stretches the theme's font sizes and spacing once, plus the
// fixed pixel constants this app carries (row heights, pane widths).
//
// Only sizes computed from `scl` respond; anything already derived from
// the theme inherits the change automatically.

import rl "../vendor/skald"

@(private)
ui_scale: f32 = 1

@(private)
ui_scale_ready: bool

// scl scales one logical-pixel measurement by the adaptive factor.
scl :: proc "contextless" (px: f32) -> f32 {
	return px * ui_scale
}

// apply_ui_scale derives the factor from the live window and stretches
// the shared theme in place. Runs once per process; later resizes keep
// it (the theme is a process-wide singleton owned by `run`).
apply_ui_scale :: proc(theme: ^rl.Theme, window_h_logical: u32) {
	if ui_scale_ready do return
	ui_scale_ready = true

	// 1.2 at the default 800 px window, ~1.45 at fullscreen 1080 p,
	// capped at 1.8 for very tall windows.
	ui_scale = clamp(f32(window_h_logical) / 720.0, 1.2, 1.8)

	theme.font.size_xs = theme.font.size_xs * ui_scale
	theme.font.size_sm = theme.font.size_sm * ui_scale
	theme.font.size_md = theme.font.size_md * ui_scale
	theme.font.size_lg = theme.font.size_lg * ui_scale
	theme.font.size_xl = theme.font.size_xl * ui_scale
	theme.font.size_display = theme.font.size_display * ui_scale
	theme.spacing.xs = theme.spacing.xs * ui_scale
	theme.spacing.sm = theme.spacing.sm * ui_scale
	theme.spacing.md = theme.spacing.md * ui_scale
	theme.spacing.lg = theme.spacing.lg * ui_scale
}
