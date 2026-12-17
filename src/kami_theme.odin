package nautilus

// Kami warm-charcoal dark theme for Nautilus.
//
// Translates Kami's restraint principles to a darkroom medical imaging viewer:
//   - Warm charcoal neutrals only (R >= G > B), zero cool blue-grays:
//     #141413 canvas (--deep-dark), #1e1d1b panel surface (char), #30302e elevated (--dark-surface).
//   - Single chromatic accent: Kami ink-blue #2D5A8A for solid fills & icon
//     (matching APP_ICON_RGB), paired with #84aad6 for legible ink text on dark ground.
//   - Two-weight typographic discipline (400 regular / 500 medium, never 700 bold).
//   - Sans-serif for UI chrome, monospace for clinical/DICOM data, serif for brand & empty states.

import "core:fmt"
import "core:os"
import odui_core "odui:core"
import odui_shape "odui:text/shape"
import oui "odui:ui"

// KAMI_INK_TEXT (#84aad6) is Kami's dark-surface soft ink blue (Section 11
// dark code surface). It preserves the single ink-blue hue while reaching
// >7.5:1 contrast on #141413 and #1e1d1b.
KAMI_INK_TEXT_HEX :: u32(0x84aad6)

// KAMI_ANGLE_HEX (#d4c4a0) is Kami's warm sand accent from the `char` paper
// (Section 13), used only to distinguish angle overlays from length overlays
// inside the black clinical viewport without introducing a saturated second hue.
KAMI_ANGLE_HEX :: u32(0xd4c4a0)

// KAMI_PANE_BORDER_IDLE_HEX (#2c2b27) is the warm hairline around inactive panes.
KAMI_PANE_BORDER_IDLE_HEX :: u32(0x2c2b27)

kami_ink_text :: proc "contextless" () -> [4]f32 {
	return odui_core.rgb(KAMI_INK_TEXT_HEX)
}

kami_angle_color :: proc "contextless" () -> [4]f32 {
	return odui_core.rgb(KAMI_ANGLE_HEX)
}

kami_pane_border_idle :: proc "contextless" () -> [4]f32 {
	return odui_core.rgb(KAMI_PANE_BORDER_IDLE_HEX)
}

// theme_odui_dark builds Nautilus's Kami warm-charcoal theme.
// The proc name is kept so existing theme regression tests stay green.
theme_odui_dark :: proc "contextless" () -> odui_core.Theme {
	t := odui_core.theme_odui_dark()

	// Single accent locked to the app icon (#2D5A8A, Kami --brand-light).
	icon_hex := (u32(APP_ICON_RGB[0]) << 16) | (u32(APP_ICON_RGB[1]) << 8) | u32(APP_ICON_RGB[2])
	primary := odui_core.rgb(icon_hex)

	// Warm charcoal surface ladder (zero cool blue-grays).
	t.colors.bg              = odui_core.rgb(0x141413) // Kami --deep-dark
	t.colors.surface         = odui_core.rgb(0x1e1d1b) // Kami char panel
	t.colors.elevated        = odui_core.rgb(0x30302e) // Kami --dark-surface
	t.colors.surface_hover   = odui_core.rgb(0x2b2a27) // warm charcoal hover
	t.colors.surface_pressed = odui_core.rgb(0x363531) // warm charcoal press

	// Warm ivory & stone text ladder.
	t.colors.fg              = odui_core.rgb(0xeae8df) // warm ivory text
	t.colors.fg_muted        = odui_core.rgb(0x96938a) // warm stone secondary
	t.colors.on_primary      = odui_core.rgb(0xfaf9f5) // Kami --ivory on ink-blue

	// Structural warm hairlines only.
	t.colors.border          = odui_core.rgb(0x2c2b27)
	t.colors.hairline        = odui_core.rgb(0x242320)

	// Single chromatic accent + translucent selection.
	t.colors.primary         = primary
	t.colors.selection       = [4]f32{primary[0], primary[1], primary[2], 0.35}

	// Muted warm semantic fallbacks (used sparingly, e.g. toast / threshold).
	t.colors.success         = odui_core.rgb(0x8cbb91) // Kami dark muted green
	t.colors.warning         = odui_core.rgb(0xcbab86) // Kami dark sand
	t.colors.danger          = odui_core.rgb(0xc88a7a) // muted warm clay

	// Kami typographic & geometry discipline: weights locked at 400/500,
	// restrained corner radii, quiet flat rhythm.
	t.metrics.font_weight_caption = 400
	t.metrics.font_weight_body    = 400
	t.metrics.font_weight_title   = 500
	t.metrics.font_weight_display = 500
	t.metrics.radius_sm           = 4
	t.metrics.radius_md           = 6
	t.metrics.radius_lg           = 8

	return t
}

@(private)
kami_serif_attempted: bool
@(private)
kami_serif_family: string

// kami_serif_font registers a platform serif face once per process for the
// Nautilus brand mark and calm empty-state titles (Kami Principle 4).
kami_serif_font :: proc(cx: ^oui.Context) -> string {
	if kami_serif_attempted {
		return kami_serif_family
	}
	kami_serif_attempted = true
	if cx == nil || cx.fs == nil {
		return ""
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	when ODIN_OS == .Windows {
		win_dir := os.get_env("WINDIR", context.temp_allocator)
		if win_dir == "" do win_dir = "C:/Windows"
		candidates := [2]struct{ file, name: string }{
			{"georgia.ttf", "Georgia"},
			{"cambria.ttc", "Cambria"},
		}
		for c in candidates {
			path := fmt.tprintf("%s/Fonts/%s", win_dir, c.file)
			id := odui_shape.load_system_font(fs, path, c.name)
			if int(id) < fs.font_count && fs.fonts[id].name == c.name {
				kami_serif_family = c.name
				return kami_serif_family
			}
		}
	} else when ODIN_OS == .Darwin {
		candidates := [2]struct{ path, name: string }{
			{"/System/Library/Fonts/Supplemental/Georgia.ttf", "Georgia"},
			{"/System/Library/Fonts/Supplemental/Charter.ttc", "Charter"},
		}
		for c in candidates {
			id := odui_shape.load_system_font(fs, c.path, c.name)
			if int(id) < fs.font_count && fs.fonts[id].name == c.name {
				kami_serif_family = c.name
				return kami_serif_family
			}
		}
	}
	return kami_serif_family
}
