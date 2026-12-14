package odui_core

import "core:math"

// Wide-gamut input helpers. Core primitives store straight/premultiplied
// linear sRGB, the renderer's canonical working space. macOS can present that
// working space through a Display-P3 CAMetalLayer; the GPU converts linear
// sRGB to linear P3 at the primitive/shader boundary (see gpu/metal). The
// conversions below therefore preserve out-of-gamut channels so a P3-authored
// color survives the trip through linear sRGB instead of being clipped.

// sRGB <-> Display-P3 linear-primary matrices. The pair is mutually inverse to
// well under 1e-6; the P3->sRGB direction intentionally permits negative and
// >1 channels (that is what keeps saturated P3 colors representable).
@(private = "file")
SRGB_TO_P3_LINEAR :: [3][3]f32 {
	{0.822461968714, 0.177538031286, 0.0},
	{0.033194481545, 0.966805518455, 0.0},
	{0.017082631161, 0.072397439537, 0.910519929302},
}

@(private = "file")
P3_TO_SRGB_LINEAR :: [3][3]f32 {
	{1.224940256849, -0.224940256849, 0.0},
	{-0.042057327946, 1.042057327946, 0.0},
	{-0.019637527054, -0.078636072258, 1.098273599312},
}

@(private = "file")
mat3_mul_vec3 :: #force_inline proc(m: [3][3]f32, v: [3]f32) -> [3]f32 {
	return {
		m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
		m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
		m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
	}
}

// color_oklch_unclamped converts OKLCH (L 0..1, C chroma, h degrees) to
// straight linear sRGB without clamping: wide-gamut channels survive as
// negatives or values above one (a Display-P3 layer restores them).
color_oklch_unclamped :: proc(l, chroma, hue_deg, alpha: f32) -> [4]f32 {
	h := math.to_radians(f64(hue_deg))
	a := f64(chroma) * math.cos(h)
	b := f64(chroma) * math.sin(h)
	l_ := f64(l) + 0.3963377774 * a + 0.2158037573 * b
	m_ := f64(l) - 0.1055613458 * a - 0.0638541728 * b
	s_ := f64(l) - 0.0894841775 * a - 1.2914855480 * b
	lc := l_ * l_ * l_
	mc := m_ * m_ * m_
	sc := s_ * s_ * s_
	r := 4.0767416621 * lc - 3.3077115913 * mc + 0.2309699292 * sc
	g := -1.2684380046 * lc + 2.6097574011 * mc - 0.3413193965 * sc
	bl := -0.0041960863 * lc - 0.7034186147 * mc + 1.7076147010 * sc
	return {f32(r), f32(g), f32(bl), alpha}
}

// color_oklch converts OKLCH (L 0..1, C chroma, h degrees) to straight linear
// sRGB. Out-of-gamut channels are clamped.
color_oklch :: proc(l, chroma, hue_deg, alpha: f32) -> [4]f32 {
	c := color_oklch_unclamped(l, chroma, hue_deg, alpha)
	return {clamp(c[0], 0, 1), clamp(c[1], 0, 1), clamp(c[2], 0, 1), clamp(alpha, 0, 1)}
}

// color_linear_to_oklab converts straight linear sRGB to Oklab. Negative
// channels contribute nothing; the LMS cones are floored at zero before the
// cube root.
color_linear_to_oklab :: proc(c: [4]f32) -> [3]f32 {
	r := max(c[0], 0)
	g := max(c[1], 0)
	b := max(c[2], 0)
	l := 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
	m := 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
	s := 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b
	l_ := math.pow(max(l, 0), f32(1.0 / 3.0))
	m_ := math.pow(max(m, 0), f32(1.0 / 3.0))
	s_ := math.pow(max(s, 0), f32(1.0 / 3.0))
	return {
		0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
		1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
		0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_,
	}
}

// color_oklab_to_linear converts Oklab back to straight linear sRGB, clamped
// to gamut.
color_oklab_to_linear :: proc(lab: [3]f32, alpha: f32) -> [4]f32 {
	l_ := lab[0] + 0.3963377774 * lab[1] + 0.2158037573 * lab[2]
	m_ := lab[0] - 0.1055613458 * lab[1] - 0.0638541728 * lab[2]
	s_ := lab[0] - 0.0894841775 * lab[1] - 1.2914855480 * lab[2]
	l := l_ * l_ * l_
	m := m_ * m_ * m_
	s := s_ * s_ * s_
	return {
		clamp(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, 0, 1),
		clamp(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, 0, 1),
		clamp(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s, 0, 1),
		clamp(alpha, 0, 1),
	}
}

// color_mix_oklab blends a toward b by t in Oklab space.
color_mix_oklab :: proc(a, b: [4]f32, t: f32) -> [4]f32 {
	k := clamp(t, 0, 1)
	la := color_linear_to_oklab(a)
	lb := color_linear_to_oklab(b)
	lab := [3]f32{
		la[0] + (lb[0] - la[0]) * k,
		la[1] + (lb[1] - la[1]) * k,
		la[2] + (lb[2] - la[2]) * k,
	}
	return color_oklab_to_linear(lab, a[3] + (b[3] - a[3]) * k)
}

// color_srgb_to_p3_linear converts straight linear sRGB to straight linear
// Display-P3. RGB channels are NOT clamped: the result is an intermediate for
// P3 presentation, and clipping here would destroy the wide-gamut signal.
color_srgb_to_p3_linear :: proc(r, g, b, alpha: f32) -> [4]f32 {
	c := mat3_mul_vec3(SRGB_TO_P3_LINEAR, {r, g, b})
	return {c[0], c[1], c[2], clamp(alpha, 0, 1)}
}

// color_p3_to_srgb_linear converts straight linear Display-P3 to straight
// linear sRGB. RGB channels are NOT clamped: saturated P3 colors map to
// negative/over-one sRGB components, and keeping them is what lets a later
// sRGB->P3 conversion recover the original color exactly.
color_p3_to_srgb_linear :: proc(r, g, b, alpha: f32) -> [4]f32 {
	c := mat3_mul_vec3(P3_TO_SRGB_LINEAR, {r, g, b})
	return {c[0], c[1], c[2], clamp(alpha, 0, 1)}
}

// color_p3_linear converts straight linear Display-P3 into straight linear
// sRGB (the renderer's canonical space), clamping out-of-gamut channels.
// This is the legacy sRGB-only behavior: on a Display-P3 surface use
// color_p3_to_srgb_linear so unrepresentable sRGB channels survive the round
// trip instead of being clipped.
color_p3_linear :: proc(r, g, b, alpha: f32) -> [4]f32 {
	c := color_p3_to_srgb_linear(r, g, b, alpha)
	return {clamp(c[0], 0, 1), clamp(c[1], 0, 1), clamp(c[2], 0, 1), c[3]}
}
