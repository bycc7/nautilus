package odui_core

// §11 (M8): theme tokens, color math, and the two shipped presets.
// Design: docs/ryugi/specs/2026-11-23-m8-foundations-design.md §1.
//
// Colors are straight (non-premultiplied) linear RGBA in [0, 1], the same space
// the shader blends in. Hex inputs are sRGB and go through the exact piecewise
// transfer function, never a gamma approximation.

import "core:math"

Theme_Colors :: struct {
	bg, surface, elevated, border: [4]f32,
	// surface_hover is mygo's SurfaceHover, the face a neutral control takes
	// while hovered. Zero means "derive": hover_color() falls back to fg@0.08
	// for a neutral fill, or fg@0.20 for an accent fill.
	surface_hover:                  [4]f32,
	// surface_pressed is mygo's SurfacePressed, the face a control takes while
	// pressed. Zero means "derive": pressed_color() falls back to fg@0.14.
	surface_pressed:               [4]f32,
	fg, fg_muted:                  [4]f32,
	primary, on_primary:           [4]f32,
	selection:                     [4]f32, // translucent primary for text/series selection
	success, warning, danger:      [4]f32,
	shadow:                        [4]f32, // opaque black; scale the alpha per use (color_with_alpha)
	hairline:                      [4]f32, // adaptive 1px divider: white@0.07 on dark themes, black@0.10 on light
}

Theme_Metrics :: struct {
	control_h, control_h_sm:       f32, // 32 / 26 DIP
	scrollbar_w, menu_item_h:      f32, // 6 / 28 DIP
	radius_sm, radius_md, radius_lg, radius_pill: f32,
	space_xs, space_sm, space_md, space_lg:       f32,
	font_caption, font_body, font_title, font_display: f32,
	// line_height is the body line's layout box in DIP, not the face's own
	// ascent+descent+leading: content that opts in through
	// Box_Style.line_height gets size/font_body x line_height. 21 is the
	// reference's markdown rhythm (1.5 x its 14 DIP body); 0 keeps the face
	// metrics.
	line_height:                   f32,
	font_weight_caption, font_weight_body, font_weight_title, font_weight_display: u16,
	tooltip_delay_s:               f32, // seconds of hover before a tooltip shows
	anim_tau_s, scroll_tau_s, fade_tau_s: f32,
}

Theme :: struct {
	colors:  Theme_Colors,
	metrics: Theme_Metrics,
}

DEFAULT_METRICS :: Theme_Metrics{
	control_h      = 32,
	control_h_sm   = 26,
	scrollbar_w    = 6,
	menu_item_h    = 28,
	radius_sm      = 6,
	radius_md      = 8,
	radius_lg      = 12,
	radius_pill    = 9999,
	space_xs       = 4,
	space_sm       = 8,
	space_md       = 12,
	space_lg       = 16,
	font_caption   = 12,
	font_body      = 14,
	font_title     = 18,
	font_display   = 24,
	line_height    = 21,
	font_weight_caption = 400,
	font_weight_body    = 400,
	font_weight_title   = 600,
	font_weight_display = 600,
	tooltip_delay_s = 0.5,
	anim_tau_s     = 0.08,
	scroll_tau_s   = 0.10,
	fade_tau_s     = 0.25,
}

// srgb_to_linear applies the exact sRGB → linear transfer (§4.3's shader does
// the inverse on output; the two must stay consistent for preset colors).
srgb_to_linear :: proc "contextless" (c: f32) -> f32 {
	if c <= 0.04045 {
		return c / 12.92
	}
	return math.pow(f32((c + 0.055) / 1.055), f32(2.4))
}

linear_to_srgb :: proc "contextless" (c: f32) -> f32 {
	if c <= 0.0031308 {
		return c * 12.92
	}
	return 1.055 * math.pow(c, f32(1.0 / 2.4)) - 0.055
}

// color_with_alpha returns `c` with its alpha replaced (RGB untouched).
color_with_alpha :: proc(c: [4]f32, a: f32) -> [4]f32 {
	return {c[0], c[1], c[2], a}
}

// rgb converts 0xRRGGBB to a straight linear color with alpha 1.
rgb :: proc "contextless" (hex: u32) -> [4]f32 {
	return [4]f32{
		srgb_to_linear(f32((hex >> 16) & 0xFF) / 255),
		srgb_to_linear(f32((hex >> 8) & 0xFF) / 255),
		srgb_to_linear(f32(hex & 0xFF) / 255),
		1,
	}
}

// rgba converts 0xRRGGBBAA; alpha is a plain [0, 1] value, not sRGB-encoded.
rgba :: proc "contextless" (hex: u32) -> [4]f32 {
	return [4]f32{
		srgb_to_linear(f32((hex >> 24) & 0xFF) / 255),
		srgb_to_linear(f32((hex >> 16) & 0xFF) / 255),
		srgb_to_linear(f32((hex >> 8) & 0xFF) / 255),
		f32(hex & 0xFF) / 255,
	}
}

// color_mix blends a toward b by t in linear space (alpha included), which is
// the same result the shader produces when compositing a translucent fill.
color_mix :: proc(a, b: [4]f32, t: f32) -> [4]f32 {
	k := clamp(t, 0, 1)
	return [4]f32{
		a[0] + (b[0] - a[0]) * k,
		a[1] + (b[1] - a[1]) * k,
		a[2] + (b[2] - a[2]) * k,
		a[3] + (b[3] - a[3]) * k,
	}
}

// color_mix_srgb blends a toward b by t in sRGB-encoded space, as an 8-bit
// alpha blend paints. mygo's Color.Alpha is such a blend, so reference washes
// use this instead of the linear color_mix.
color_mix_srgb :: proc(a, b: [4]f32, t: f32) -> [4]f32 {
	k := clamp(t, 0, 1)
	return [4]f32{
		color_mix_srgb_channel(a[0], b[0], k),
		color_mix_srgb_channel(a[1], b[1], k),
		color_mix_srgb_channel(a[2], b[2], k),
		a[3] + (b[3] - a[3]) * k,
	}
}

@(private)
color_mix_srgb_channel :: proc "contextless" (a, b, t: f32) -> f32 {
	ea := linear_to_srgb(a)
	eb := linear_to_srgb(b)
	return srgb_to_linear(ea + (eb - ea) * t)
}

// color_tint moves away from the color's dominant end of the luminance range:
// bright colors get darker, dark ones lighter, so a tint stays visible under
// both themes (a white surface tinted brighter is a no-op).
color_tint :: proc(c: [4]f32, t: f32) -> [4]f32 {
	target := luminance(c) >= 0.5 ? [4]f32{0, 0, 0, c[3]} : [4]f32{1, 1, 1, c[3]}
	return color_mix(c, target, t)
}

// Fill_Kind says what a control's resting fill is, which decides how its hover
// and pressed faces are derived.
@(private)
Fill_Kind :: enum u8 {
	Neutral,     // an opaque theme face: bg, surface, elevated, or a blend of them
	Accent,      // an opaque saturated color: primary, success, warning, danger
	Translucent, // a tint over whatever is under it (a ghost fill, a selection)
}

// fill_kind classifies `base`. The presets' neutrals spread 0.002-0.009 across
// their linear channels, the accent slots 0.6-0.8, so a 0.04 spread separates
// them with room for blended faces.
@(private)
fill_kind :: proc(base: [4]f32) -> Fill_Kind {
	if base[3] < 0.999 {
		return .Translucent
	}
	hi := max(base[0], max(base[1], base[2]))
	lo := min(base[0], min(base[1], base[2]))
	return hi - lo > 0.04 ? .Accent : .Neutral
}

hover_color :: proc(th: ^Theme, base: [4]f32) -> [4]f32 {
	kind := fill_kind(base)
	// mygo's SurfaceHover is a token of its own (#e9e9ec light, #323236 dark)
	// and describes a *neutral* face; presets that leave it zero keep the fg
	// tint. Applying it to an accent fill would paint the neutral hover face
	// over the accent, so an accent always derives its hover from its fill.
	if kind == .Neutral && th.colors.surface_hover[3] > 0 {
		return th.colors.surface_hover
	}
	// 8% toward fg moves a near-white or near-black neutral face by ~18/255 in
	// sRGB but a saturated mid-tone accent by ~1/255, which reads as no hover at
	// all, so an accent takes 20%. Both move toward fg: a light theme darkens the
	// fill, a dark theme lightens it.
	return color_mix(base, th.colors.fg, kind == .Accent ? 0.20 : 0.08)
}

pressed_color :: proc(th: ^Theme, base: [4]f32) -> [4]f32 {
	// mygo's SurfacePressed is a token of its own (#dddde1 light, #3c3c41 dark)
	// and describes a *neutral* face; presets that leave it zero keep the fg
	// tint. Applying it to an accent fill (a pressed primary button, a selected
	// day cell) painted the gray token over the accent, so the fill vanished
	// while the button was held.
	kind := fill_kind(base)
	if kind == .Neutral && th.colors.surface_pressed[3] > 0 {
		return th.colors.surface_pressed
	}
	return color_mix(base, th.colors.fg, kind == .Accent ? 0.30 : 0.14)
}

disabled_color :: proc(th: ^Theme, base: [4]f32) -> [4]f32 {
	return color_mix(base, th.colors.surface, 0.6)
}

@(private)
color_is :: proc(a, b: [4]f32, tol: f32 = 0.02) -> bool {
	return abs(a[0] - b[0]) <= tol && abs(a[1] - b[1]) <= tol && abs(a[2] - b[2]) <= tol
}

// focus_ring_color keeps the ring visible when the fill is itself an accent
// slot: blue-on-blue would disappear, so those fills get on_primary instead.
focus_ring_color :: proc(th: ^Theme, bg: [4]f32) -> [4]f32 {
	c := th.colors
	if color_is(bg, c.primary) || color_is(bg, c.success) || color_is(bg, c.warning) || color_is(bg, c.danger) {
		return c.on_primary
	}
	return c.primary
}

// contrast_ratio is WCAG 2.x, computed from linear luminances (luminance()
// already takes linear channels).
contrast_ratio :: proc(a, b: [4]f32) -> f32 {
	la := luminance(a)
	lb := luminance(b)
	return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

// ---- presets ---------------------------------------------------------------
// Default themes match egoist/mygo (Tailwind Zinc + Blue, radius 6 DIP).
// The original high-contrast ODUI/skald presets remain available as
// theme_odui_dark() / theme_odui_light().

theme_mygo_dark :: proc "contextless" () -> Theme {
	primary := rgb(0x3b82f6)
	return Theme{
		colors = Theme_Colors{
			bg         = rgb(0x18181b),
			surface    = rgb(0x27272a),
			surface_hover = rgb(0x323236),
			surface_pressed = rgb(0x3c3c41),
			elevated   = rgb(0x323236),
			border     = rgb(0x3f3f46),
			fg         = rgb(0xf4f4f5),
			fg_muted   = rgb(0xa1a1aa),
			primary    = primary,
			on_primary = rgb(0xffffff),
			selection  = [4]f32{primary[0], primary[1], primary[2], 0.40},
			success    = rgb(0x22c55e),
			warning    = rgb(0xf59e0b),
			danger     = rgb(0xef4444),
			shadow     = rgb(0x000000),
			hairline   = {1, 1, 1, 0.07},
		},
		metrics = DEFAULT_METRICS,
	}
}

theme_mygo_light :: proc "contextless" () -> Theme {
	primary := rgb(0x2563eb)
	return Theme{
		colors = Theme_Colors{
			bg         = rgb(0xffffff),
			surface    = rgb(0xf4f4f5),
			surface_hover = rgb(0xe9e9ec),
			surface_pressed = rgb(0xdddde1),
			elevated   = rgb(0xe9e9ec),
			border     = rgb(0xd9d9de),
			fg         = rgb(0x18181b),
			fg_muted   = rgb(0x71717a),
			primary    = primary,
			on_primary = rgb(0xffffff),
			selection  = [4]f32{primary[0], primary[1], primary[2], 0.25},
			success    = rgb(0x16a34a),
			warning    = rgb(0xd97706),
			danger     = rgb(0xdc2626),
			shadow     = rgb(0x000000),
			hairline   = {0, 0, 0, 0.10},
		},
		metrics = DEFAULT_METRICS,
	}
}

// Original ODUI / skald high-contrast presets (candidate A, WCAG 4.5/7.0).
theme_odui_dark :: proc "contextless" () -> Theme {
	primary := rgb(0x1f6feb)
	m := DEFAULT_METRICS
	m.radius_sm = 4
	return Theme{
		colors = Theme_Colors{
			bg         = rgb(0x0f1115),
			surface    = rgb(0x17191e),
			elevated   = rgb(0x21242b),
			border     = rgb(0x2e323a),
			fg         = rgb(0xe6edf3),
			fg_muted   = rgb(0x8b95a3),
			primary    = primary,
			on_primary = rgb(0xffffff),
			selection  = [4]f32{primary[0], primary[1], primary[2], 0.35},
			success    = rgb(0x2ea043),
			warning    = rgb(0xd29922),
			danger     = rgb(0xf05a5a),
			shadow     = rgb(0x000000),
			hairline   = {1, 1, 1, 0.07},
		},
		metrics = m,
	}
}

theme_odui_light :: proc "contextless" () -> Theme {
	primary := rgb(0x0969da)
	m := DEFAULT_METRICS
	m.radius_sm = 4
	return Theme{
		colors = Theme_Colors{
			bg         = rgb(0xffffff),
			surface    = rgb(0xf6f8fa),
			elevated   = rgb(0xffffff),
			border     = rgb(0xd0d7de),
			fg         = rgb(0x1f2328),
			fg_muted   = rgb(0x59636e),
			primary    = primary,
			on_primary = rgb(0xffffff),
			selection  = [4]f32{primary[0], primary[1], primary[2], 0.35},
			success    = rgb(0x1a7f37),
			warning    = rgb(0x9a6700),
			danger     = rgb(0xcf222e),
			shadow     = rgb(0x000000),
			hairline   = {0, 0, 0, 0.10},
		},
		metrics = m,
	}
}

// platform_font_size is the size of the system's interface text, mirroring
// mygo's defaultFontSize (ui/theme.go): 13 DIP on macOS, 14 elsewhere
// (Windows, Linux). The tooltip reads it directly, so the tip stays at
// platform size minus one whatever the theme sets font_body to.
platform_font_size :: proc "contextless" () -> f32 {
	when ODIN_OS == .Darwin {
		return 13
	} else {
		return 14
	}
}

// Default theme entry points resolve to the mygo-aligned palette.
theme_dark :: proc "contextless" () -> Theme {
	return theme_mygo_dark()
}

theme_light :: proc "contextless" () -> Theme {
	return theme_mygo_light()
}

// DEFAULT_DARK/LIGHT are the fallback when App.theme is nil. They are package
// variables (not constants) because a constant's address cannot be taken; the
// @(init) fills them once and nothing writes them afterwards.
DEFAULT_DARK: Theme
DEFAULT_LIGHT: Theme

@(init)
theme_defaults_init :: proc "contextless" () {
	DEFAULT_DARK = theme_dark()
	DEFAULT_LIGHT = theme_light()
}
