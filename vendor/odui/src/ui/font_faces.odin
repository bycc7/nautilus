package odui_ui

// Optional extra faces for pages that demonstrate text styles. The core font
// chain is the platform UI face plus CJK/Latin fallbacks; a monospace face is
// not part of it. This loader adds one the first time a page asks, so a box can
// select it through the ordinary Box_Style.font_family field. It runs once per
// process (a caller-owned demo affordance, not a per-frame allocation) and
// returns "" when the host has no such file, letting the page say so instead of
// silently drawing a proportional face as "monospace".

import odui_shape "odui:text/shape"

@(private)
mono_attempted: bool
@(private)
mono_family: string

// ensure_mono_font registers the platform monospace face in the frame's font
// system and returns the family name to assign to Box_Style.font_family.
ensure_mono_font :: proc(cx: ^Context) -> string {
	if mono_attempted {
		return mono_family
	}
	mono_attempted = true
	if cx == nil || cx.fs == nil {
		return ""
	}
	fs := (^odui_shape.Font_System)(cx.fs)
	path, name: string
	when ODIN_OS == .Windows {
		// Prefer Cascadia Mono (Windows 11 / MyGo default) and fall back to Consolas.
		candidates := [2]struct{ path, name: string }{
			{"C:/Windows/Fonts/CascadiaMono.ttf", "Cascadia Mono"},
			{"C:/Windows/Fonts/consola.ttf", "Consolas"},
		}
		for c in candidates {
			id := odui_shape.load_system_font(fs, c.path, c.name)
			if int(id) < fs.font_count && fs.fonts[id].name == c.name {
				mono_family = c.name
				return mono_family
			}
		}
		return mono_family
	} else when ODIN_OS == .Darwin {
		path = "/System/Library/Fonts/Menlo.ttc"
		name = "Menlo"
	} else {
		path = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"
		name = "DejaVu Sans Mono"
	}
	id := odui_shape.load_system_font(fs, path, name)
	if int(id) < fs.font_count && fs.fonts[id].name == name {
		mono_family = name
	}
	return mono_family
}
