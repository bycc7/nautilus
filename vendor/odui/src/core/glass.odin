package odui_core

// Liquid Glass material (mygo plugins/glass paneMaterial, clarity 0):
// the Backdrop_Blur inputs for a pane of a given size. `tone` is the curve
// the shader applies to the blurred backdrop (low, high, curve, saturation);
// `bezel` is the fraction that strengthens the blur toward the rim in place
// of the shader's refraction bend.

Glass_Material :: struct {
	blur:  f32, // DIP
	tint:  [4]f32,
	tone:  [4]f32,
	bezel: f32, // DIP
}

glass_material :: proc(cx: ^Context, m: f32, clear: bool) -> Glass_Material {
	the := cx.theme
	bg := the.colors.bg
	dark := 0.2126 * bg[0] + 0.7152 * bg[1] + 0.0722 * bg[2] < 0.35
	bezel := min(36, m / 2)
	if clear {
		return {blur = 1, tint = {0, 0, 0, 0}, tone = {0.125, 1.082, 1, 1}, bezel = bezel}
	}
	blur := clamp(m * 0.035, 1, 10)
	if dark {
		return {blur = blur, tint = {0, 0, 0, 0}, tone = {0.15, 0.51, 2, 2.2}, bezel = bezel}
	}
	return {blur = blur, tint = {0, 0, 0, 0}, tone = {0.541, 1, 1.2, 1}, bezel = bezel}
}

Glass_Pane_Opts :: struct {
	radius: f32,
	clear:  bool,
	hover:  f32, // 0..1 interactive lift: brightens the tone and the rim
	grow:   f32, // 0..1 press growth (1.1 x 0.45 DIP at full press)
}

// glass_pane paints one glass pane over `rect` (parent-relative): the
// backdrop blur and tone of glass_material, grown by `grow` like interactive
// glass, rim lit by `hover`. As canvas content it paints in tree order and
// clips to its parent, so a pane straddling a scroll viewport's edge is cut
// flat there; keep panes inside their parent.
glass_pane :: proc(cx: ^Context, rect: [4]f32, opts: Glass_Pane_Opts = {}, loc := #caller_location) -> ^Box {
	r := rect
	rad := opts.radius
	if opts.grow > 0 {
		r = {r[0] - 1.1 * opts.grow, r[1] - 0.45 * opts.grow, r[2] + 1.1 * opts.grow, r[3] + 0.45 * opts.grow}
		if rad > 0 {
			rad += 0.45 * opts.grow
		}
	}
	w := r[2] - r[0]
	h := r[3] - r[1]
	mat := glass_material(cx, min(w, h), opts.clear)
	tone := mat.tone
	if opts.hover > 0 {
		tone[0] = min(tone[0] + 0.02 * opts.hover, 1)
		tone[1] = min(tone[1] + 0.02 * opts.hover, 1)
	}
	strength := min(0.35 + 0.18 * opts.hover, 1)
	return draw_backdrop_blur(cx, r, mat.blur, mat.tint, rad, 0, tone, mat.bezel, strength, loc = loc)
}
