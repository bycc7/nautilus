package odui_app

// Minimal cross-platform application runner (`import app "odui:app"`).
// Owns the OS window, DPI awareness, D3D11/Metal device & swapchain, font
// system, IMM32/NSTextInputClient IME caret plumbing, clipboard, cursor,
// background job wake queue, on-demand idle wait (0% idle CPU), device-loss
// recovery, and F12 Inspector toggle.

import core "odui:core"

View_Proc :: #type proc(cx: ^core.Context, data: rawptr)
Init_Proc :: #type proc(app: ^core.App, win: ^core.Window, data: rawptr)

Config :: struct {
	title:            string,      // default: "ODUI"
	width_dip:        i32,         // default: 1024
	height_dip:       i32,         // default: 720
	min_width_dip:    i32,         // 0 = no minimum content width
	min_height_dip:   i32,         // 0 = no minimum content height
	fixed_size:       bool,        // false (default) = resizable window
	csd:              bool,        // Windows custom titlebar; false = standard OS frame
	theme:            ^core.Theme, // nil = built-in dark theme
	clear_color:      [4]f32,      // zero alpha = active theme's colors.bg
	view:             View_Proc,   // required: per-frame UI builder
	data:             rawptr,      // user state pointer forwarded to callbacks
	on_init:          Init_Proc,   // optional: called once after window & GPU init
	on_shutdown:      Init_Proc,   // optional: called once before teardown
	no_f12_inspector: bool,        // false (default) = F12 toggles built-in Inspector
	// extended_gamut requests a Display-P3 CAMetalLayer on macOS. Primitive
	// colors stay in canonical linear sRGB and the Metal shader converts them
	// to linear P3 once at fragment exit, so sRGB- and P3-authored colors both
	// display correctly. Ignored on Windows: D3D11 presents sRGB-transfer sRGB only.
	extended_gamut:   bool,
	// app_menu optionally replaces the application menu. Top-level items are
	// menu groups (label + submenu); nil installs the platform default (macOS
	// App/File/Edit/View/Window/Help). Commands route to Menu_Item.command.
	app_menu:         []core.Menu_Item,
}

// run opens the window, runs the on-demand event/render loop until closed, and
// tears down all GPU/platform resources cleanly. Returns false on init failure.
run :: proc(cfg: Config) -> bool {
	return run_platform(cfg)
}
