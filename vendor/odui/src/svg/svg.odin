package odui_svg

// odui:svg — a dependency-free SVG path parser, flattener, and CPU rasterizer.
//
// Scope: `<svg>` width/height/viewBox, `<path>` geometry + paint attributes,
// `<linearGradient>`/`<radialGradient>` paint servers, and nested `<g>`
// translate/scale transforms. The parser never owns global memory: every
// allocation comes from the allocator passed to `parse_svg`.
//
// API
//
//	parse_svg(text, allocator) -> (Document, Error)
//	rasterize(doc, width_px, height_px, allocator) -> ([]u8, bool)
//	document_bounds(doc) -> Rect
//
// Inline image support: `<image>` with an `href`/`xlink:href` data URL of the
// form `data:image/png;base64,...` or `data:image/jpeg;base64,...` (also
// `image/jpg`) is decoded with stb_image into `Document.images`. External
// files/URLs are rejected with `Unsupported_Image_Source`; malformed base64 or
// image bytes return `Invalid_Image_Data`. Images retain x/y/width/height,
// transforms, and viewBox scaling. Images composite beneath paths.
//	path_flattened(doc, index) -> []Polyline
//	path_fill_polygons(doc, index) -> []Polyline
//	path_stroke_polylines(doc, index) -> []Polyline
//	path_style(doc, index) -> (Style, bool)
//	document_destroy(doc)
//	error_kind_name(kind) -> string
//
// `rasterize` returns straight-alpha RGBA8 sRGB pixels and uses 4x4
// supersampling. The returned slice belongs to the caller (free it with the
// same allocator).
//
// Geometry is emitted in output user space: the viewBox transform (uniform
// "meet" scaling plus centering) and every enclosing group transform are
// applied. Each `Polyline.closed` records whether the source subpath ended
// with Z; fill treats every subpath as implicitly closed, stroke honors the
// flag.
//
// Supported path commands: M/m, L/l, H/h, V/v, C/c, S/s, Q/q, T/t, A/a, Z/z,
// including repeated coordinate sets, implicit command repetition, comma or
// whitespace separators, packed signs, and compact arc flags.
//
// Limitations: only `translate`, `scale`, and `matrix` transform functions are
// recognized (rotate/skew are rejected); `gradientTransform`, radial focal
// points, and spread methods other than pad are ignored; patterns and
// unresolved `url(...)` paints fall back to their fallback color (black when
// absent); `<image>` supports only inline png/jpeg data URLs (no external
// files or other codecs); image `preserveAspectRatio` is ignored and images
// render beneath paths regardless of source order; `<defs>` and
// `<clipPath>` contents are not distinguished from ordinary content; paths are
// flattened eagerly into the document's allocator.

import "core:c"
import "core:encoding/base64"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"

import stb_image "vendor:stb/image"

Vec2 :: [2]f32

Rect :: struct {
	min: Vec2,
	max: Vec2,
}

Color :: struct {
	r, g, b, a: f32,
}

Fill_Rule :: enum u8 {
	Nonzero,
	Even_Odd,
}

Gradient_Kind :: enum u8 {
	Linear,
	Radial,
}

Gradient_Units :: enum u8 {
	Object_Bounding_Box,
	User_Space_On_Use,
}

Gradient_Stop :: struct {
	offset: f32,
	color:  Color,
}

Gradient :: struct {
	kind:  Gradient_Kind,
	units: Gradient_Units,
	// Linear coordinates; radial uses cx/cy/r.
	x1, y1, x2, y2: f32,
	cx, cy, r:      f32,
	stops:          []Gradient_Stop,
}

Style :: struct {
	fill:         Color,
	stroke:       Color,
	stroke_width: f32,
	opacity:      f32,
	fill_rule:    Fill_Rule,
	has_fill:     bool,
	has_stroke:   bool,
	// Index into Document.gradients, or -1 for a solid paint.
	fill_gradient:   int,
	stroke_gradient: int,
}

Polyline :: struct {
	points: []Vec2,
	closed: bool,
}

Path :: struct {
	style:        Style,
	polylines:    []Polyline,
	bounds:       Rect,
	// Scale from source user units to flattened output units. Rasterization
	// multiplies stroke_width by this to keep strokes proportional.
	stroke_scale: f32,
}

View_Box :: struct {
	min_x, min_y, width, height: f32,
}

Affine :: struct {
	a, b, c, d, e, f: f32,
}

Image_Element :: struct {
	pixels:    []u8, // width*height*4 straight-alpha RGBA8
	width:     int,
	height:    int,
	transform: Affine, // unit square -> output space
	bounds:    Rect,
	opacity:   f32,
}

Document :: struct {
	allocator:      mem.Allocator,
	width:          f32,
	height:         f32,
	view_box:       View_Box,
	has_view_box:   bool,
	view_transform: Affine,
	paths:          []Path,
	gradients:      []Gradient,
	images:         []Image_Element,
	bounds:         Rect,
}

Error_Kind :: enum u8 {
	None,
	Unexpected_End,
	Invalid_Number,
	Unknown_Command,
	Expected_Command,
	Invalid_Arc_Flag,
	Malformed_Tag,
	Missing_Attribute,
	Invalid_Color,
	Invalid_Attribute,
	Invalid_View_Box,
	Unsupported_Transform,
	Unsupported_Element,
	Unsupported_Image_Source,
	Invalid_Image_Data,
	Nesting_Too_Deep,
}

Error :: struct {
	kind:   Error_Kind,
	pos:    int,
	line:   int,
	column: int,
}

error_kind_name :: proc(kind: Error_Kind) -> string {
	switch kind {
	case .None:                  return "none"
	case .Unexpected_End:        return "unexpected end of input"
	case .Invalid_Number:        return "invalid number"
	case .Unknown_Command:       return "unknown path command"
	case .Expected_Command:      return "expected path command"
	case .Invalid_Arc_Flag:      return "invalid arc flag"
	case .Malformed_Tag:         return "malformed tag"
	case .Missing_Attribute:     return "missing attribute"
	case .Invalid_Color:         return "invalid color"
	case .Invalid_Attribute:     return "invalid attribute"
	case .Invalid_View_Box:      return "invalid viewBox"
	case .Unsupported_Transform: return "unsupported transform"
	case .Unsupported_Element:   return "unsupported element"
	case .Unsupported_Image_Source: return "unsupported image source"
	case .Invalid_Image_Data:    return "invalid image data"
	case .Nesting_Too_Deep:      return "nesting too deep"
	}
	return "unknown error"
}

// ---------------------------------------------------------------------------
// Public accessors
// ---------------------------------------------------------------------------

document_bounds :: proc(doc: Document) -> Rect {
	return doc.bounds
}

path_flattened :: proc(doc: Document, index: int) -> []Polyline {
	if index < 0 || index >= len(doc.paths) {
		return nil
	}
	return doc.paths[index].polylines
}

// Fill semantics: every returned subpath is implicitly closed. The `closed`
// flag still tells whether the source used Z.
path_fill_polygons :: proc(doc: Document, index: int) -> []Polyline {
	return path_flattened(doc, index)
}

path_stroke_polylines :: proc(doc: Document, index: int) -> []Polyline {
	return path_flattened(doc, index)
}

path_style :: proc(doc: Document, index: int) -> (Style, bool) {
	if index < 0 || index >= len(doc.paths) {
		return {}, false
	}
	return doc.paths[index].style, true
}

document_destroy :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	alloc := doc.allocator
	for &path in doc.paths {
		for &poly in path.polylines {
			if len(poly.points) > 0 {
				mem.free(raw_data(poly.points), alloc)
			}
		}
		if len(path.polylines) > 0 {
			mem.free(raw_data(path.polylines), alloc)
		}
	}
	for &g in doc.gradients {
		if len(g.stops) > 0 {
			mem.free(raw_data(g.stops), alloc)
		}
	}
	for &img in doc.images {
		if len(img.pixels) > 0 {
			mem.free(raw_data(img.pixels), alloc)
		}
	}
	if len(doc.paths) > 0 {
		mem.free(raw_data(doc.paths), alloc)
	}
	if len(doc.gradients) > 0 {
		mem.free(raw_data(doc.gradients), alloc)
	}
	if len(doc.images) > 0 {
		mem.free(raw_data(doc.images), alloc)
	}
	doc^ = {}
}

// ---------------------------------------------------------------------------
// Small geometry helpers
// ---------------------------------------------------------------------------

AFFINE_IDENTITY :: Affine{1, 0, 0, 1, 0, 0}

affine_mul :: proc(m, n: Affine) -> Affine {
	return Affine{
		a = m.a * n.a + m.c * n.b,
		b = m.b * n.a + m.d * n.b,
		c = m.a * n.c + m.c * n.d,
		d = m.b * n.c + m.d * n.d,
		e = m.a * n.e + m.c * n.f + m.e,
		f = m.b * n.e + m.d * n.f + m.f,
	}
}

affine_translate :: proc(x, y: f32) -> Affine {
	return Affine{1, 0, 0, 1, x, y}
}

affine_scale :: proc(x, y: f32) -> Affine {
	return Affine{x, 0, 0, y, 0, 0}
}

affine_max_scale :: proc(m: Affine) -> f64 {
	sx := math.sqrt(f64(m.a) * f64(m.a) + f64(m.b) * f64(m.b))
	sy := math.sqrt(f64(m.c) * f64(m.c) + f64(m.d) * f64(m.d))
	return max(sx, sy)
}

transform_point :: proc(m: Affine, p: [2]f64) -> Vec2 {
	x := f64(m.a) * p[0] + f64(m.c) * p[1] + f64(m.e)
	y := f64(m.b) * p[0] + f64(m.d) * p[1] + f64(m.f)
	return Vec2{f32(x), f32(y)}
}

rect_from_bounds :: proc(b: Bounds) -> Rect {
	if !b.valid {
		return {}
	}
	return Rect{min = Vec2{f32(b.min[0]), f32(b.min[1])}, max = Vec2{f32(b.max[0]), f32(b.max[1])}}
}

Bounds :: struct {
	min:   [2]f64,
	max:   [2]f64,
	valid: bool,
}

bounds_add :: proc(b: ^Bounds, p: Vec2) {
	x := f64(p[0])
	y := f64(p[1])
	if !b.valid {
		b.min = {x, y}
		b.max = {x, y}
		b.valid = true
		return
	}
	b.min[0] = min(b.min[0], x)
	b.min[1] = min(b.min[1], y)
	b.max[0] = max(b.max[0], x)
	b.max[1] = max(b.max[1], y)
}

bounds_union :: proc(a: Bounds, b: Bounds) -> Bounds {
	if !a.valid {
		return b
	}
	if !b.valid {
		return a
	}
	return Bounds{
		min = {min(a.min[0], b.min[0]), min(a.min[1], b.min[1])},
		max = {max(a.max[0], b.max[0]), max(a.max[1], b.max[1])},
		valid = true,
	}
}

polyline_bounds :: proc(polys: []Polyline) -> Bounds {
	b: Bounds
	for poly in polys {
		for pt in poly.points {
			bounds_add(&b, pt)
		}
	}
	return b
}

// ---------------------------------------------------------------------------
// Lexical helpers
// ---------------------------------------------------------------------------

is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

is_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

is_name_char :: proc(c: u8) -> bool {
	return is_alpha(c) || is_digit(c) || c == '_' || c == '-' || c == ':' || c == '.'
}

skip_sep :: proc(s: string, i: ^int) {
	for i^ < len(s) {
		c := s[i^]
		if is_space(c) || c == ',' {
			i^ += 1
		} else {
			break
		}
	}
}

// lex_number scans one SVG number into v. It accepts signs, leading/trailing
// decimal points, and exponents. On failure i is left untouched.
lex_number :: proc(s: string, i: ^int) -> (v: f64, ok: bool) {
	j := i^
	start := j
	if j < len(s) && (s[j] == '+' || s[j] == '-') {
		j += 1
	}
	digits := 0
	for j < len(s) && is_digit(s[j]) {
		j += 1
		digits += 1
	}
	if j < len(s) && s[j] == '.' {
		j += 1
		for j < len(s) && is_digit(s[j]) {
			j += 1
			digits += 1
		}
	}
	if digits == 0 {
		return 0, false
	}
	if j < len(s) && (s[j] == 'e' || s[j] == 'E') {
		k := j + 1
		if k < len(s) && (s[k] == '+' || s[k] == '-') {
			k += 1
		}
		exp_digits := 0
		for k < len(s) && is_digit(s[k]) {
			k += 1
			exp_digits += 1
		}
		if exp_digits == 0 {
			return 0, false
		}
		j = k
	}
	parsed, parse_ok := strconv.parse_f64(s[start:j])
	if !parse_ok {
		return 0, false
	}
	i^ = j
	return parsed, true
}

make_error :: proc(text: string, pos_in: int, kind: Error_Kind) -> Error {
	pos := pos_in
	if pos < 0 {
		pos = 0
	}
	if pos > len(text) {
		pos = len(text)
	}
	line := 1
	column := 1
	for i in 0 ..< pos {
		if text[i] == '\n' {
			line += 1
			column = 1
		} else {
			column += 1
		}
	}
	return Error{kind = kind, pos = pos, line = line, column = column}
}

name_is :: proc(name, want: string) -> bool {
	if len(name) != len(want) {
		return false
	}
	for i in 0 ..< len(name) {
		a := name[i]
		b := want[i]
		if a >= 'A' && a <= 'Z' {
			a += 'a' - 'A'
		}
		if b >= 'A' && b <= 'Z' {
			b += 'a' - 'A'
		}
		if a != b {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// Attribute and transform parsing
// ---------------------------------------------------------------------------

MAX_ATTRS :: 64

Attribute :: struct {
	name:      string,
	value:     string,
	value_pos: int,
}

Tag :: struct {
	name:         string,
	attrs:        [MAX_ATTRS]Attribute,
	attr_count:   int,
	start:        int,
	self_closing: bool,
}

scan_tag :: proc(text: string, start: int) -> (tag: Tag, next: int, err: Error) {
	tag.start = start
	i := start + 1
	name_start := i
	for i < len(text) && is_name_char(text[i]) {
		i += 1
	}
	tag.name = text[name_start:i]
	if len(tag.name) == 0 {
		return tag, start, make_error(text, start, .Malformed_Tag)
	}
	for {
		for i < len(text) && is_space(text[i]) {
			i += 1
		}
		if i >= len(text) {
			return tag, i, make_error(text, start, .Unexpected_End)
		}
		c := text[i]
		if c == '>' {
			return tag, i + 1, {}
		}
		if c == '/' {
			if i + 1 < len(text) && text[i + 1] == '>' {
				tag.self_closing = true
				return tag, i + 2, {}
			}
			return tag, i, make_error(text, i, .Malformed_Tag)
		}
		if tag.attr_count >= MAX_ATTRS {
			return tag, i, make_error(text, i, .Malformed_Tag)
		}
		attr_name_start := i
		for i < len(text) && !is_space(text[i]) && text[i] != '=' && text[i] != '>' && text[i] != '/' {
			i += 1
		}
		attr_name := text[attr_name_start:i]
		if len(attr_name) == 0 {
			return tag, i, make_error(text, i, .Malformed_Tag)
		}
		for i < len(text) && is_space(text[i]) {
			i += 1
		}
		if i >= len(text) || text[i] != '=' {
			return tag, i, make_error(text, attr_name_start, .Malformed_Tag)
		}
		i += 1
		for i < len(text) && is_space(text[i]) {
			i += 1
		}
		if i >= len(text) || (text[i] != '"' && text[i] != '\'') {
			return tag, i, make_error(text, i, .Malformed_Tag)
		}
		quote := text[i]
		i += 1
		value_start := i
		for i < len(text) && text[i] != quote {
			i += 1
		}
		if i >= len(text) {
			return tag, i, make_error(text, value_start, .Unexpected_End)
		}
		tag.attrs[tag.attr_count] = Attribute{
			name      = attr_name,
			value     = text[value_start:i],
			value_pos = value_start,
		}
		tag.attr_count += 1
		i += 1
	}
}

find_attr :: proc(tag: ^Tag, name: string) -> ^Attribute {
	for i in 0 ..< tag.attr_count {
		if name_is(tag.attrs[i].name, name) {
			return &tag.attrs[i]
		}
	}
	return nil
}

parse_transform :: proc(value: string, base: int, text: string) -> (m: Affine, err: Error) {
	m = AFFINE_IDENTITY
	i := 0
	for {
		skip_sep(value, &i)
		if i >= len(value) {
			return m, {}
		}
		fn_start := i
		for i < len(value) && is_alpha(value[i]) {
			i += 1
		}
		fn := value[fn_start:i]
		if len(fn) == 0 {
			return m, make_error(text, base + i, .Malformed_Tag)
		}
		for i < len(value) && is_space(value[i]) {
			i += 1
		}
		if i >= len(value) || value[i] != '(' {
			return m, make_error(text, base + i, .Malformed_Tag)
		}
		i += 1
		args: [6]f64
		argc := 0
		for {
			skip_sep(value, &i)
			if i >= len(value) || value[i] == ')' {
				break
			}
			if argc >= len(args) {
				return m, make_error(text, base + i, .Malformed_Tag)
			}
			v, ok := lex_number(value, &i)
			if !ok {
				return m, make_error(text, base + i, .Invalid_Number)
			}
			args[argc] = v
			argc += 1
		}
		if i >= len(value) || value[i] != ')' {
			return m, make_error(text, base + i, .Unexpected_End)
		}
		i += 1

		local := AFFINE_IDENTITY
		switch {
		case name_is(fn, "translate"):
			if argc != 1 && argc != 2 {
				return m, make_error(text, base + fn_start, .Invalid_Attribute)
			}
			local = affine_translate(f32(args[0]), f32(argc == 2 ? args[1] : 0))
		case name_is(fn, "scale"):
			if argc != 1 && argc != 2 {
				return m, make_error(text, base + fn_start, .Invalid_Attribute)
			}
			if argc == 1 {
				local = affine_scale(f32(args[0]), f32(args[0]))
			} else {
				local = affine_scale(f32(args[0]), f32(args[1]))
			}
		case name_is(fn, "matrix"):
			if argc != 6 {
				return m, make_error(text, base + fn_start, .Invalid_Attribute)
			}
			local = Affine{f32(args[0]), f32(args[1]), f32(args[2]), f32(args[3]), f32(args[4]), f32(args[5])}
		case:
			return m, make_error(text, base + fn_start, .Unsupported_Transform)
		}
		m = affine_mul(m, local)
	}
}

parse_view_box :: proc(value: string, base: int, text: string) -> (vb: View_Box, err: Error) {
	i := 0
	vals: [4]f64
	for k in 0 ..< 4 {
		skip_sep(value, &i)
		v, ok := lex_number(value, &i)
		if !ok {
			return vb, make_error(text, base + i, .Invalid_Number)
		}
		vals[k] = v
	}
	if vals[2] <= 0 || vals[3] <= 0 {
		return vb, make_error(text, base, .Invalid_View_Box)
	}
	return View_Box{
		min_x = f32(vals[0]),
		min_y = f32(vals[1]),
		width = f32(vals[2]),
		height = f32(vals[3]),
	}, {}
}

parse_length :: proc(value: string) -> (v: f32, is_percent: bool, ok: bool) {
	i := 0
	skip_sep(value, &i)
	n, num_ok := lex_number(value, &i)
	if !num_ok || n < 0 {
		return 0, false, false
	}
	if i < len(value) && value[i] == '%' {
		return f32(n), true, true
	}
	return f32(n), false, true
}

// parse_paint parses fill/stroke. `none` reports has=false; `url(...)` falls
// back to opaque black because paint servers are outside this module.
parse_paint :: proc(value: string) -> (color: Color, has: bool, ok: bool) {
	s := strings.trim_space(value)
	if name_is(s, "none") {
		return {}, false, true
	}
	if len(s) > 4 && name_is(s[0:4], "url(") {
		return Color{0, 0, 0, 1}, true, true
	}
	if len(s) > 0 && s[0] == '#' {
		n := len(s) - 1
		if n == 3 {
			r, ok1 := hex_digit(s[1])
			g, ok2 := hex_digit(s[2])
			b, ok3 := hex_digit(s[3])
			if !ok1 || !ok2 || !ok3 {
				return {}, false, false
			}
			return Color{f32(r) / 15, f32(g) / 15, f32(b) / 15, 1}, true, true
		}
		if n == 6 {
			r, ok1 := hex_byte(s[1], s[2])
			g, ok2 := hex_byte(s[3], s[4])
			b, ok3 := hex_byte(s[5], s[6])
			if !ok1 || !ok2 || !ok3 {
				return {}, false, false
			}
			return Color{f32(r) / 255, f32(g) / 255, f32(b) / 255, 1}, true, true
		}
		return {}, false, false
	}
	if name_is(s, "black") { return Color{0, 0, 0, 1}, true, true }
	if name_is(s, "white") { return Color{1, 1, 1, 1}, true, true }
	if name_is(s, "red") { return Color{1, 0, 0, 1}, true, true }
	if name_is(s, "green") { return Color{0, 0.502, 0, 1}, true, true }
	if name_is(s, "lime") { return Color{0, 1, 0, 1}, true, true }
	if name_is(s, "blue") { return Color{0, 0, 1, 1}, true, true }
	if name_is(s, "yellow") { return Color{1, 1, 0, 1}, true, true }
	if name_is(s, "orange") { return Color{1, 0.647, 0, 1}, true, true }
	if name_is(s, "purple") { return Color{0.502, 0, 0.502, 1}, true, true }
	if name_is(s, "gray") || name_is(s, "grey") { return Color{0.502, 0.502, 0.502, 1}, true, true }
	if name_is(s, "silver") { return Color{0.753, 0.753, 0.753, 1}, true, true }
	if name_is(s, "maroon") { return Color{0.502, 0, 0, 1}, true, true }
	if name_is(s, "navy") { return Color{0, 0, 0.502, 1}, true, true }
	if name_is(s, "teal") { return Color{0, 0.502, 0.502, 1}, true, true }
	if name_is(s, "olive") { return Color{0.502, 0.502, 0, 1}, true, true }
	if name_is(s, "transparent") { return Color{0, 0, 0, 0}, true, true }
	if name_is(s, "currentcolor") { return Color{0, 0, 0, 1}, true, true }
	return {}, false, false
}

Paint_Ref :: struct {
	color:       Color,
	has:         bool,
	gradient_id: string,
	has_gradient: bool,
}

// parse_paint_ref adds `url(#id)` references on top of parse_paint. The
// fallback color after the reference is used when the id cannot be resolved.
parse_paint_ref :: proc(value: string) -> (ref: Paint_Ref, ok: bool) {
	s := strings.trim_space(value)
	if name_is(s, "none") {
		return Paint_Ref{}, true
	}
	if strings.has_prefix(s, "url(") {
		close := strings.index(s, ")")
		if close < 0 {
			return ref, false
		}
		inside := strings.trim_space(s[4:close])
		if len(inside) < 2 || inside[0] != '#' {
			return ref, false
		}
		id := strings.trim_space(inside[1:])
		if len(id) == 0 {
			return ref, false
		}
		fallback := Color{0, 0, 0, 1}
		has_fallback := true
		rest := strings.trim_space(s[close + 1:])
		if len(rest) > 0 {
			c, has, c_ok := parse_paint(rest)
			if !c_ok {
				return ref, false
			}
			fallback = c
			has_fallback = has
		}
		return Paint_Ref{color = fallback, has = has_fallback, gradient_id = id, has_gradient = true}, true
	}
	c, has, c_ok := parse_paint(s)
	if !c_ok {
		return ref, false
	}
	return Paint_Ref{color = c, has = has}, true
}

hex_digit :: proc(c: u8) -> (u8, bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}

hex_byte :: proc(a, b: u8) -> (u8, bool) {
	hi, ok1 := hex_digit(a)
	lo, ok2 := hex_digit(b)
	if !ok1 || !ok2 {
		return 0, false
	}
	return hi * 16 + lo, true
}

default_style :: proc() -> Style {
	return Style{
		fill = Color{0, 0, 0, 1},
		stroke = Color{0, 0, 0, 1},
		stroke_width = 1,
		opacity = 1,
		fill_rule = .Nonzero,
		has_fill = true,
		fill_gradient = -1,
		stroke_gradient = -1,
	}
}

apply_style :: proc(b: ^Builder, base: Style, tag: ^Tag, text: string) -> (style: Style, err: Error) {
	style = base
	for i in 0 ..< tag.attr_count {
		attr := &tag.attrs[i]
		switch {
		case name_is(attr.name, "fill"):
			ref, ok := parse_paint_ref(attr.value)
			if !ok {
				return style, make_error(text, attr.value_pos, .Invalid_Color)
			}
			style.fill = ref.color
			style.has_fill = ref.has
			style.fill_gradient = -1
			if ref.has_gradient {
				if idx, found := find_gradient(b, ref.gradient_id); found {
					style.fill_gradient = idx
					style.has_fill = true
				}
			}
		case name_is(attr.name, "stroke"):
			ref, ok := parse_paint_ref(attr.value)
			if !ok {
				return style, make_error(text, attr.value_pos, .Invalid_Color)
			}
			style.stroke = ref.color
			style.has_stroke = ref.has
			style.stroke_gradient = -1
			if ref.has_gradient {
				if idx, found := find_gradient(b, ref.gradient_id); found {
					style.stroke_gradient = idx
					style.has_stroke = true
				}
			}
		case name_is(attr.name, "stroke-width"):
			v, pct, ok := parse_length(attr.value)
			if !ok {
				return style, make_error(text, attr.value_pos, .Invalid_Number)
			}
			if pct {
				return style, make_error(text, attr.value_pos, .Invalid_Attribute)
			}
			style.stroke_width = max(v, 0)
		case name_is(attr.name, "opacity"):
			v, pct, ok := parse_length(attr.value)
			if !ok || pct {
				return style, make_error(text, attr.value_pos, .Invalid_Number)
			}
			style.opacity = clamp(base.opacity * clamp(v, 0, 1), 0, 1)
		case name_is(attr.name, "fill-rule"):
			v := strings.trim_space(attr.value)
			if name_is(v, "nonzero") {
				style.fill_rule = .Nonzero
			} else if name_is(v, "evenodd") || name_is(v, "even-odd") {
				style.fill_rule = .Even_Odd
			} else {
				return style, make_error(text, attr.value_pos, .Invalid_Attribute)
			}
		case name_is(attr.name, "fill-opacity"):
			v, pct, ok := parse_length(attr.value)
			if !ok || pct {
				return style, make_error(text, attr.value_pos, .Invalid_Number)
			}
			style.fill.a = clamp(v, 0, 1)
		case name_is(attr.name, "stroke-opacity"):
			v, pct, ok := parse_length(attr.value)
			if !ok || pct {
				return style, make_error(text, attr.value_pos, .Invalid_Number)
			}
			style.stroke.a = clamp(v, 0, 1)
		}
	}
	return style, {}
}

// ---------------------------------------------------------------------------
// Path data flattening
// ---------------------------------------------------------------------------

MAX_FLATTEN_DEPTH :: 18
FLATTEN_TOLERANCE :: 0.2

Path_State :: struct {
	s:             string,
	base:          int,
	text:          string,
	i:             int,
	tf:            Affine,
	tol:           f64,
	alloc:         mem.Allocator,
	polys:         [dynamic]Polyline,
	cur:           [dynamic]Vec2,
	cur_pt:        [2]f64,
	start_pt:      [2]f64,
	cur_start_tf:  Vec2,
	err:           Error,
}

path_error :: proc(p: ^Path_State, kind: Error_Kind, pos: int) -> Error {
	return make_error(p.text, p.base + pos, kind)
}

emit_point :: proc(p: ^Path_State, local: [2]f64) {
	append(&p.cur, transform_point(p.tf, local))
}

ensure_current :: proc(p: ^Path_State) {
	if len(p.cur) == 0 {
		emit_point(p, p.cur_pt)
	}
}

finalize_subpath :: proc(p: ^Path_State, closed: bool) {
	if len(p.cur) >= 2 {
		pts := make([]Vec2, len(p.cur), p.alloc)
		copy(pts, p.cur[:])
		append(&p.polys, Polyline{points = pts, closed = closed})
	}
	clear(&p.cur)
}

free_polyline_list :: proc(polys: ^[dynamic]Polyline, alloc: mem.Allocator) {
	for &poly in polys {
		if len(poly.points) > 0 {
			mem.free(raw_data(poly.points), alloc)
		}
	}
	delete(polys^)
}

expect_number :: proc(p: ^Path_State) -> (v: f64, ok: bool) {
	skip_sep(p.s, &p.i)
	start := p.i
	if start >= len(p.s) {
		p.err = path_error(p, .Unexpected_End, start)
		return 0, false
	}
	value, num_ok := lex_number(p.s, &p.i)
	if !num_ok {
		p.err = path_error(p, .Invalid_Number, start)
		return 0, false
	}
	return value, true
}

expect_flag :: proc(p: ^Path_State) -> (v: int, ok: bool) {
	skip_sep(p.s, &p.i)
	start := p.i
	if start >= len(p.s) {
		p.err = path_error(p, .Unexpected_End, start)
		return 0, false
	}
	c := p.s[p.i]
	if c == '0' {
		p.i += 1
		return 0, true
	}
	if c == '1' {
		p.i += 1
		return 1, true
	}
	p.err = path_error(p, .Invalid_Arc_Flag, start)
	return 0, false
}

distance_to_segment :: proc(p, a, b: [2]f64) -> f64 {
	dx := b[0] - a[0]
	dy := b[1] - a[1]
	len2 := dx * dx + dy * dy
	if len2 < 1e-18 {
		ex := p[0] - a[0]
		ey := p[1] - a[1]
		return math.sqrt(ex * ex + ey * ey)
	}
	cross := abs((p[0] - a[0]) * dy - (p[1] - a[1]) * dx)
	return cross / math.sqrt(len2)
}

cubic_flat_enough :: proc(p0, p1, p2, p3: [2]f64, tol: f64) -> bool {
	d1 := distance_to_segment(p1, p0, p3)
	d2 := distance_to_segment(p2, p0, p3)
	return max(d1, d2) <= tol
}

flatten_cubic :: proc(p: ^Path_State, p0, p1, p2, p3: [2]f64, depth: int) {
	if depth >= MAX_FLATTEN_DEPTH || cubic_flat_enough(p0, p1, p2, p3, p.tol) {
		emit_point(p, p3)
		return
	}
	p01 := [2]f64{(p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5}
	p12 := [2]f64{(p1[0] + p2[0]) * 0.5, (p1[1] + p2[1]) * 0.5}
	p23 := [2]f64{(p2[0] + p3[0]) * 0.5, (p2[1] + p3[1]) * 0.5}
	p012 := [2]f64{(p01[0] + p12[0]) * 0.5, (p01[1] + p12[1]) * 0.5}
	p123 := [2]f64{(p12[0] + p23[0]) * 0.5, (p12[1] + p23[1]) * 0.5}
	mid := [2]f64{(p012[0] + p123[0]) * 0.5, (p012[1] + p123[1]) * 0.5}
	flatten_cubic(p, p0, p01, p012, mid, depth + 1)
	flatten_cubic(p, mid, p123, p23, p3, depth + 1)
}

quad_flat_enough :: proc(p0, p1, p2: [2]f64, tol: f64) -> bool {
	return distance_to_segment(p1, p0, p2) <= tol
}

flatten_quad :: proc(p: ^Path_State, p0, p1, p2: [2]f64, depth: int) {
	if depth >= MAX_FLATTEN_DEPTH || quad_flat_enough(p0, p1, p2, p.tol) {
		emit_point(p, p2)
		return
	}
	p01 := [2]f64{(p0[0] + p1[0]) * 0.5, (p0[1] + p1[1]) * 0.5}
	p12 := [2]f64{(p1[0] + p2[0]) * 0.5, (p1[1] + p2[1]) * 0.5}
	mid := [2]f64{(p01[0] + p12[0]) * 0.5, (p01[1] + p12[1]) * 0.5}
	flatten_quad(p, p0, p01, mid, depth + 1)
	flatten_quad(p, mid, p12, p2, depth + 1)
}

flatten_arc :: proc(
	p: ^Path_State,
	p0, p1: [2]f64,
	rx_in, ry_in, rotation_deg: f64,
	large_arc: bool,
	sweep: bool,
) {
	if p0[0] == p1[0] && p0[1] == p1[1] {
		return
	}
	rx := abs(rx_in)
	ry := abs(ry_in)
	if rx < 1e-12 || ry < 1e-12 {
		emit_point(p, p1)
		return
	}

	phi := rotation_deg * math.PI / 180
	cos_phi := math.cos(phi)
	sin_phi := math.sin(phi)

	dx := (p0[0] - p1[0]) * 0.5
	dy := (p0[1] - p1[1]) * 0.5
	x1p := cos_phi * dx + sin_phi * dy
	y1p := -sin_phi * dx + cos_phi * dy

	lambda := (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
	if lambda > 1 {
		s := math.sqrt(lambda)
		rx *= s
		ry *= s
	}

	rx2 := rx * rx
	ry2 := ry * ry
	x1p2 := x1p * x1p
	y1p2 := y1p * y1p
	denom := rx2 * y1p2 + ry2 * x1p2
	num := rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2
	arc_coef := f64(0)
	if denom > 1e-18 {
		arc_coef = math.sqrt(max(num / denom, 0))
		if large_arc == sweep {
			arc_coef = -arc_coef
		}
	}
	cxp := arc_coef * (rx * y1p / ry)
	cyp := arc_coef * (-ry * x1p / rx)
	cx := cos_phi * cxp - sin_phi * cyp + (p0[0] + p1[0]) * 0.5
	cy := sin_phi * cxp + cos_phi * cyp + (p0[1] + p1[1]) * 0.5

	theta1 := math.atan2((y1p - cyp) / ry, (x1p - cxp) / rx)
	theta2 := math.atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx)
	delta := theta2 - theta1
	if !sweep && delta > 0 {
		delta -= 2 * math.PI
	} else if sweep && delta < 0 {
		delta += 2 * math.PI
	}

	r := max(rx, ry)
	step := 2 * math.acos(clamp(1 - p.tol / r, -1, 1))
	if step < 0.01 {
		step = 0.01
	}
	segments := int(math.ceil(abs(delta) / step))
	segments = clamp(segments, 1, 512)

	for k in 1 ..= segments {
		theta := theta1 + delta * f64(k) / f64(segments)
		ct := math.cos(theta)
		st := math.sin(theta)
		x := cx + rx * ct * cos_phi - ry * st * sin_phi
		y := cy + rx * ct * sin_phi + ry * st * cos_phi
		if k == segments {
			emit_point(p, p1)
		} else {
			emit_point(p, [2]f64{x, y})
		}
	}
}

run_path :: proc(p: ^Path_State) -> Error {
	cmd := u8(0)
	last_cmd := u8(0)
	has_cubic_ctrl := false
	has_quad_ctrl := false
	last_cubic_ctrl: [2]f64
	last_quad_ctrl: [2]f64

	for {
		skip_sep(p.s, &p.i)
		if p.i >= len(p.s) {
			break
		}
		c := p.s[p.i]
		if is_alpha(c) {
			p.i += 1
			switch c {
			case 'M', 'm', 'L', 'l', 'H', 'h', 'V', 'v', 'C', 'c', 'S', 's', 'Q', 'q', 'T', 't', 'A', 'a', 'Z', 'z':
				cmd = c
			case:
				return path_error(p, .Unknown_Command, p.i - 1)
			}
		} else if cmd == 0 {
			return path_error(p, .Expected_Command, p.i)
		}

		switch cmd {
		case 'M', 'm':
			x, ok := expect_number(p)
			if !ok { return p.err }
			y, ok2 := expect_number(p)
			if !ok2 { return p.err }
			if cmd == 'm' {
				x += p.cur_pt[0]
				y += p.cur_pt[1]
			}
			finalize_subpath(p, false)
			p.cur_pt = {x, y}
			p.start_pt = p.cur_pt
			emit_point(p, p.cur_pt)
			p.cur_start_tf = transform_point(p.tf, p.cur_pt)
			cmd = cmd == 'M' ? 'L' : 'l'
			last_cmd = 'M'
			has_cubic_ctrl = false
			has_quad_ctrl = false

		case 'L', 'l':
			x, ok := expect_number(p)
			if !ok { return p.err }
			y, ok2 := expect_number(p)
			if !ok2 { return p.err }
			if cmd == 'l' {
				x += p.cur_pt[0]
				y += p.cur_pt[1]
			}
			ensure_current(p)
			p.cur_pt = {x, y}
			emit_point(p, p.cur_pt)
			last_cmd = cmd
			has_cubic_ctrl = false
			has_quad_ctrl = false

		case 'H', 'h':
			x, ok := expect_number(p)
			if !ok { return p.err }
			if cmd == 'h' {
				x += p.cur_pt[0]
			}
			ensure_current(p)
			p.cur_pt[0] = x
			emit_point(p, p.cur_pt)
			last_cmd = cmd
			has_cubic_ctrl = false
			has_quad_ctrl = false

		case 'V', 'v':
			y, ok := expect_number(p)
			if !ok { return p.err }
			if cmd == 'v' {
				y += p.cur_pt[1]
			}
			ensure_current(p)
			p.cur_pt[1] = y
			emit_point(p, p.cur_pt)
			last_cmd = cmd
			has_cubic_ctrl = false
			has_quad_ctrl = false

		case 'C', 'c':
			x1, ok1 := expect_number(p)
			if !ok1 { return p.err }
			y1, ok2 := expect_number(p)
			if !ok2 { return p.err }
			x2, ok3 := expect_number(p)
			if !ok3 { return p.err }
			y2, ok4 := expect_number(p)
			if !ok4 { return p.err }
			x, ok5 := expect_number(p)
			if !ok5 { return p.err }
			y, ok6 := expect_number(p)
			if !ok6 { return p.err }
			if cmd == 'c' {
				x1 += p.cur_pt[0]; y1 += p.cur_pt[1]
				x2 += p.cur_pt[0]; y2 += p.cur_pt[1]
				x += p.cur_pt[0]; y += p.cur_pt[1]
			}
			ensure_current(p)
			p0 := p.cur_pt
			flatten_cubic(p, p0, {x1, y1}, {x2, y2}, {x, y}, 0)
			p.cur_pt = {x, y}
			last_cubic_ctrl = {x2, y2}
			has_cubic_ctrl = true
			has_quad_ctrl = false
			last_cmd = cmd

		case 'S', 's':
			x2, ok3 := expect_number(p)
			if !ok3 { return p.err }
			y2, ok4 := expect_number(p)
			if !ok4 { return p.err }
			x, ok5 := expect_number(p)
			if !ok5 { return p.err }
			y, ok6 := expect_number(p)
			if !ok6 { return p.err }
			if cmd == 's' {
				x2 += p.cur_pt[0]; y2 += p.cur_pt[1]
				x += p.cur_pt[0]; y += p.cur_pt[1]
			}
			c1 := p.cur_pt
			if has_cubic_ctrl && (last_cmd == 'C' || last_cmd == 'c' || last_cmd == 'S' || last_cmd == 's') {
				c1 = [2]f64{2 * p.cur_pt[0] - last_cubic_ctrl[0], 2 * p.cur_pt[1] - last_cubic_ctrl[1]}
			}
			ensure_current(p)
			p0 := p.cur_pt
			flatten_cubic(p, p0, c1, {x2, y2}, {x, y}, 0)
			p.cur_pt = {x, y}
			last_cubic_ctrl = {x2, y2}
			has_cubic_ctrl = true
			has_quad_ctrl = false
			last_cmd = cmd

		case 'Q', 'q':
			x1, ok1 := expect_number(p)
			if !ok1 { return p.err }
			y1, ok2 := expect_number(p)
			if !ok2 { return p.err }
			x, ok3 := expect_number(p)
			if !ok3 { return p.err }
			y, ok4 := expect_number(p)
			if !ok4 { return p.err }
			if cmd == 'q' {
				x1 += p.cur_pt[0]; y1 += p.cur_pt[1]
				x += p.cur_pt[0]; y += p.cur_pt[1]
			}
			ensure_current(p)
			p0 := p.cur_pt
			flatten_quad(p, p0, {x1, y1}, {x, y}, 0)
			p.cur_pt = {x, y}
			last_quad_ctrl = {x1, y1}
			has_quad_ctrl = true
			has_cubic_ctrl = false
			last_cmd = cmd

		case 'T', 't':
			x, ok1 := expect_number(p)
			if !ok1 { return p.err }
			y, ok2 := expect_number(p)
			if !ok2 { return p.err }
			if cmd == 't' {
				x += p.cur_pt[0]
				y += p.cur_pt[1]
			}
			c1 := p.cur_pt
			if has_quad_ctrl && (last_cmd == 'Q' || last_cmd == 'q' || last_cmd == 'T' || last_cmd == 't') {
				c1 = [2]f64{2 * p.cur_pt[0] - last_quad_ctrl[0], 2 * p.cur_pt[1] - last_quad_ctrl[1]}
			}
			ensure_current(p)
			p0 := p.cur_pt
			flatten_quad(p, p0, c1, {x, y}, 0)
			p.cur_pt = {x, y}
			last_quad_ctrl = c1
			has_quad_ctrl = true
			has_cubic_ctrl = false
			last_cmd = cmd

		case 'A', 'a':
			rx, ok1 := expect_number(p)
			if !ok1 { return p.err }
			ry, ok2 := expect_number(p)
			if !ok2 { return p.err }
			rot, ok3 := expect_number(p)
			if !ok3 { return p.err }
			large, ok4 := expect_flag(p)
			if !ok4 { return p.err }
			sweep, ok5 := expect_flag(p)
			if !ok5 { return p.err }
			x, ok6 := expect_number(p)
			if !ok6 { return p.err }
			y, ok7 := expect_number(p)
			if !ok7 { return p.err }
			if cmd == 'a' {
				x += p.cur_pt[0]
				y += p.cur_pt[1]
			}
			ensure_current(p)
			p0 := p.cur_pt
			flatten_arc(p, p0, {x, y}, rx, ry, rot, large == 1, sweep == 1)
			p.cur_pt = {x, y}
			has_cubic_ctrl = false
			has_quad_ctrl = false
			last_cmd = cmd

		case 'Z', 'z':
			if len(p.cur) > 0 {
				last := p.cur[len(p.cur) - 1]
				if last[0] != p.cur_start_tf[0] || last[1] != p.cur_start_tf[1] {
					append(&p.cur, p.cur_start_tf)
				}
				finalize_subpath(p, true)
			}
			p.cur_pt = p.start_pt
			has_cubic_ctrl = false
			has_quad_ctrl = false
			last_cmd = 'Z'
			cmd = 0

		case:
			return path_error(p, .Unknown_Command, p.i)
		}
	}
	finalize_subpath(p, false)
	return {}
}

flatten_path_data :: proc(
	d: string,
	base: int,
	tf: Affine,
	alloc: mem.Allocator,
	text: string,
) -> (polys: []Polyline, err: Error) {
	scale := affine_max_scale(tf)
	if scale < 1e-6 {
		scale = 1e-6
	}
	tol := clamp(FLATTEN_TOLERANCE / scale, 0.001, 8)
	p := Path_State{
		s = d,
		base = base,
		text = text,
		tf = tf,
		tol = tol,
		alloc = alloc,
		polys = make([dynamic]Polyline, 0, 4, alloc),
		cur = make([dynamic]Vec2, 0, 32, alloc),
	}
	run_err := run_path(&p)
	if run_err.kind != .None {
		free_polyline_list(&p.polys, alloc)
		delete(p.cur)
		return nil, run_err
	}
	out := make([]Polyline, len(p.polys), alloc)
	copy(out, p.polys[:])
	delete(p.polys)
	delete(p.cur)
	return out, {}
}

// ---------------------------------------------------------------------------
// Gradient collection
// ---------------------------------------------------------------------------

Gradient_Coord :: struct {
	value:   f32,
	percent: bool,
}

Gradient_Def :: struct {
	id:     string,
	kind:   Gradient_Kind,
	units:  Gradient_Units,
	x1, y1, x2, y2: Gradient_Coord,
	cx, cy, r:      Gradient_Coord,
	stops:  [dynamic]Gradient_Stop,
}

find_gradient :: proc(b: ^Builder, id: string) -> (index: int, found: bool) {
	for &def, i in b.gradients {
		if def.id == id {
			return i, true
		}
	}
	return -1, false
}

parse_gradient_coord :: proc(
	value: string,
	base: int,
	text: string,
	has_default: bool,
	default_value: f32,
	default_percent: bool,
) -> (coord: Gradient_Coord, err: Error) {
	if !has_default {
		return Gradient_Coord{value = default_value, percent = default_percent}, {}
	}
	i := 0
	skip_sep(value, &i)
	v, ok := lex_number(value, &i)
	if !ok {
		return coord, make_error(text, base + i, .Invalid_Number)
	}
	percent := false
	if i < len(value) && value[i] == '%' {
		percent = true
	}
	return Gradient_Coord{value = f32(v), percent = percent}, {}
}

attr_gradient_coord :: proc(
	tag: ^Tag,
	name: string,
	default_value: f32,
	default_percent: bool,
	text: string,
) -> (Gradient_Coord, Error) {
	attr := find_attr(tag, name)
	if attr == nil {
		return Gradient_Coord{value = default_value, percent = default_percent}, {}
	}
	return parse_gradient_coord(attr.value, attr.value_pos, text, true, default_value, default_percent)
}

make_gradient_def :: proc(tag: ^Tag, text: string, alloc: mem.Allocator) -> (def: Gradient_Def, err: Error) {
	def.kind = name_is(tag.name, "radialGradient") ? .Radial : .Linear
	def.units = .Object_Bounding_Box
	if attr := find_attr(tag, "id"); attr != nil {
		def.id = strings.trim_space(attr.value)
	}
	if attr := find_attr(tag, "gradientUnits"); attr != nil {
		v := strings.trim_space(attr.value)
		if name_is(v, "userSpaceOnUse") {
			def.units = .User_Space_On_Use
		} else if name_is(v, "objectBoundingBox") {
			def.units = .Object_Bounding_Box
		} else {
			return def, make_error(text, attr.value_pos, .Invalid_Attribute)
		}
	}
	def.x1, err = attr_gradient_coord(tag, "x1", 0, true, text)
	if err.kind != .None { return def, err }
	def.y1, err = attr_gradient_coord(tag, "y1", 0, true, text)
	if err.kind != .None { return def, err }
	def.x2, err = attr_gradient_coord(tag, "x2", 100, true, text)
	if err.kind != .None { return def, err }
	def.y2, err = attr_gradient_coord(tag, "y2", 0, true, text)
	if err.kind != .None { return def, err }
	def.cx, err = attr_gradient_coord(tag, "cx", 50, true, text)
	if err.kind != .None { return def, err }
	def.cy, err = attr_gradient_coord(tag, "cy", 50, true, text)
	if err.kind != .None { return def, err }
	def.r, err = attr_gradient_coord(tag, "r", 50, true, text)
	if err.kind != .None { return def, err }
	def.stops = make([dynamic]Gradient_Stop, 0, 4, alloc)
	return def, {}
}

parse_stop_offset :: proc(attr: ^Attribute, text: string) -> (value: f32, err: Error) {
	if attr == nil {
		return 0, {}
	}
	i := 0
	skip_sep(attr.value, &i)
	v, ok := lex_number(attr.value, &i)
	if !ok {
		return 0, make_error(text, attr.value_pos + i, .Invalid_Number)
	}
	if i < len(attr.value) && attr.value[i] == '%' {
		v /= 100
	}
	return clamp(f32(v), 0, 1), {}
}

append_gradient_stop :: proc(def: ^Gradient_Def, tag: ^Tag, text: string) -> Error {
	offset_attr := find_attr(tag, "offset")
	offset, off_err := parse_stop_offset(offset_attr, text)
	if off_err.kind != .None {
		return off_err
	}
	color := Color{0, 0, 0, 1}
	if attr := find_attr(tag, "stop-color"); attr != nil {
		c, has, ok := parse_paint(attr.value)
		if !ok {
			return make_error(text, attr.value_pos, .Invalid_Color)
		}
		color = c
		if !has {
			color = Color{0, 0, 0, 0}
		}
	}
	if attr := find_attr(tag, "stop-opacity"); attr != nil {
		i := 0
		skip_sep(attr.value, &i)
		v, ok := lex_number(attr.value, &i)
		if !ok {
			return make_error(text, attr.value_pos + i, .Invalid_Number)
		}
		color.a = clamp(f32(v), 0, 1)
	}
	append(&def.stops, Gradient_Stop{offset = offset, color = color})
	return {}
}

collect_gradients :: proc(b: ^Builder, text: string) -> Error {
	i := 0
	active := -1
	for i < len(text) {
		if text[i] != '<' {
			i += 1
			continue
		}
		rest := text[i:]
		if strings.has_prefix(rest, "<!--") {
			if end := strings.index(rest, "-->"); end >= 0 {
				i += end + 3
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "<![CDATA[") || strings.has_prefix(rest, "<?") || strings.has_prefix(rest, "<!") {
			closer := strings.has_prefix(rest, "<![CDATA[") ? "]]>" : strings.has_prefix(rest, "<?") ? "?>" : ">"
			if end := strings.index(rest, closer); end >= 0 {
				i += end + len(closer)
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "</") {
			j := i + 2
			name_start := j
			for j < len(text) && is_name_char(text[j]) {
				j += 1
			}
			name := text[name_start:j]
			for j < len(text) && text[j] != '>' {
				j += 1
			}
			if j >= len(text) {
				return make_error(text, i, .Unexpected_End)
			}
			if name_is(name, "linearGradient") || name_is(name, "radialGradient") {
				active = -1
			}
			i = j + 1
			continue
		}
		tag, next, tag_err := scan_tag(text, i)
		if tag_err.kind != .None {
			return tag_err
		}
		switch {
		case name_is(tag.name, "linearGradient") || name_is(tag.name, "radialGradient"):
			def, def_err := make_gradient_def(&tag, text, b.alloc)
			if def_err.kind != .None {
				return def_err
			}
			append(&b.gradients, def)
			active = len(b.gradients) - 1
			if tag.self_closing {
				active = -1
			}
		case name_is(tag.name, "stop"):
			if active >= 0 {
				if err := append_gradient_stop(&b.gradients[active], &tag, text); err.kind != .None {
					return err
				}
			}
		}
		i = next
	}
	return {}
}

free_gradient_defs :: proc(b: ^Builder) {
	for &def in b.gradients {
		delete(def.stops)
	}
	delete(b.gradients)
}

resolve_gradient_coord :: proc(
	c: Gradient_Coord,
	units: Gradient_Units,
	axis: int,
	vw, vh, view_scale: f32,
) -> f32 {
	if units == .Object_Bounding_Box {
		return c.percent ? c.value / 100 : c.value
	}
	if !c.percent {
		return c.value * view_scale
	}
	dim := f32(1)
	switch axis {
	case 0: dim = vw
	case 1: dim = vh
	case:  dim = f32(math.sqrt(f64(vw) * f64(vw) + f64(vh) * f64(vh)) / math.sqrt(f64(2)))
	}
	return c.value / 100 * dim
}

finalize_gradients :: proc(b: ^Builder, vw, vh: f32, alloc: mem.Allocator) -> []Gradient {
	out := make([]Gradient, len(b.gradients), alloc)
	view_scale := f32(affine_max_scale(b.view_transform))
	if view_scale <= 0 {
		view_scale = 1
	}
	for &def, i in b.gradients {
		g := Gradient{
			kind = def.kind,
			units = def.units,
			x1 = resolve_gradient_coord(def.x1, def.units, 0, vw, vh, view_scale),
			y1 = resolve_gradient_coord(def.y1, def.units, 1, vw, vh, view_scale),
			x2 = resolve_gradient_coord(def.x2, def.units, 0, vw, vh, view_scale),
			y2 = resolve_gradient_coord(def.y2, def.units, 1, vw, vh, view_scale),
			cx = resolve_gradient_coord(def.cx, def.units, 0, vw, vh, view_scale),
			cy = resolve_gradient_coord(def.cy, def.units, 1, vw, vh, view_scale),
			r = resolve_gradient_coord(def.r, def.units, 2, vw, vh, view_scale),
		}
		g.stops = make([]Gradient_Stop, len(def.stops), alloc)
		copy(g.stops, def.stops[:])
		for k in 1 ..< len(g.stops) {
			j := k
			for j > 0 && g.stops[j - 1].offset > g.stops[j].offset {
				g.stops[j - 1], g.stops[j] = g.stops[j], g.stops[j - 1]
				j -= 1
			}
		}
		out[i] = g
		delete(def.stops)
	}
	delete(b.gradients)
	return out
}

// ---------------------------------------------------------------------------
// SVG document scanning
// ---------------------------------------------------------------------------

MAX_GROUP_DEPTH :: 64

Group_Frame :: struct {
	tf:    Affine,
	style: Style,
}

Builder :: struct {
	alloc:          mem.Allocator,
	paths:          [dynamic]Path,
	gradients:      [dynamic]Gradient_Def,
	images:         [dynamic]Image_Element,
	tf:             Affine,
	style:          Style,
	stack:          [MAX_GROUP_DEPTH]Group_Frame,
	depth:          int,
	width:          f32,
	height:         f32,
	has_width:      bool,
	has_height:     bool,
	view_box:       View_Box,
	has_view_box:   bool,
	view_transform: Affine,
	svg_seen:       bool,
}

free_builder :: proc(b: ^Builder) {
	free_builder_paths(b)
	free_gradient_defs(b)
	free_builder_images(b)
}

free_builder_images :: proc(b: ^Builder) {
	for &img in b.images {
		if len(img.pixels) > 0 {
			mem.free(raw_data(img.pixels), b.alloc)
		}
	}
	delete(b.images)
}

free_builder_paths :: proc(b: ^Builder) {
	for &path in b.paths {
		for &poly in path.polylines {
			if len(poly.points) > 0 {
				mem.free(raw_data(poly.points), b.alloc)
			}
		}
		if len(path.polylines) > 0 {
			mem.free(raw_data(path.polylines), b.alloc)
		}
	}
	delete(b.paths)
}

compute_view_transform :: proc(
	vb: View_Box,
	has_width: bool,
	width: f32,
	has_height: bool,
	height: f32,
) -> (m: Affine, out_w: f32, out_h: f32) {
	vbw := f64(vb.width)
	vbh := f64(vb.height)
	if vbw <= 0 || vbh <= 0 {
		return AFFINE_IDENTITY, vb.width, vb.height
	}
	w := f64(width)
	h := f64(height)
	have_w := has_width && w > 0
	have_h := has_height && h > 0
	s := f64(1)
	ox := f64(0)
	oy := f64(0)

	if have_w && have_h {
		s = min(w / vbw, h / vbh)
		ox = (w - vbw * s) * 0.5
		oy = (h - vbh * s) * 0.5
	} else if have_w {
		s = w / vbw
	} else if have_h {
		s = h / vbh
	}

	m = affine_translate(f32(ox), f32(oy))
	m = affine_mul(m, affine_scale(f32(s), f32(s)))
	m = affine_mul(m, affine_translate(-vb.min_x, -vb.min_y))
	return m, f32(vbw * s), f32(vbh * s)
}

append_path :: proc(b: ^Builder, tag: ^Tag, text: string) -> Error {
	d_attr := find_attr(tag, "d")
	if d_attr == nil {
		return make_error(text, tag.start, .Missing_Attribute)
	}
	style, style_err := apply_style(b, b.style, tag, text)
	if style_err.kind != .None {
		return style_err
	}
	tf := b.tf
	if t_attr := find_attr(tag, "transform"); t_attr != nil {
		local, t_err := parse_transform(t_attr.value, t_attr.value_pos, text)
		if t_err.kind != .None {
			return t_err
		}
		tf = affine_mul(tf, local)
	}
	polys, err := flatten_path_data(d_attr.value, d_attr.value_pos, tf, b.alloc, text)
	if err.kind != .None {
		return err
	}
	bounds := polyline_bounds(polys)
	scale := f32(affine_max_scale(tf))
	if scale <= 0 {
		scale = 1
	}
	append(&b.paths, Path{
		style = style,
		polylines = polys,
		bounds = rect_from_bounds(bounds),
		stroke_scale = scale,
	})
	return {}
}

MAX_IMAGE_PIXELS :: 16 * 1024 * 1024

parse_image_length :: proc(
	tag: ^Tag,
	name: string,
	default_value: f32,
	reference: f32,
	text: string,
) -> (value: f32, err: Error) {
	attr := find_attr(tag, name)
	if attr == nil {
		return default_value, {}
	}
	v, pct, ok := parse_length(attr.value)
	if !ok {
		return 0, make_error(text, attr.value_pos, .Invalid_Number)
	}
	if pct {
		v = v / 100 * reference
	}
	return v, {}
}

decode_inline_image :: proc(
	href: string,
	base: int,
	text: string,
	b: ^Builder,
) -> (pixels: []u8, width, height: int, err: Error) {
	if !strings.has_prefix(href, "data:") {
		return nil, 0, 0, make_error(text, base, .Unsupported_Image_Source)
	}
	comma := strings.index(href, ",")
	if comma < 0 {
		return nil, 0, 0, make_error(text, base, .Invalid_Image_Data)
	}
	meta := href[5:comma]
	if !strings.has_suffix(meta, ";base64") {
		return nil, 0, 0, make_error(text, base, .Unsupported_Image_Source)
	}
	mime := meta[:len(meta) - 7]
	if !name_is(mime, "image/png") && !name_is(mime, "image/jpeg") && !name_is(mime, "image/jpg") {
		return nil, 0, 0, make_error(text, base, .Unsupported_Image_Source)
	}
	decoded, decode_err := base64.decode(href[comma + 1:], allocator = b.alloc)
	if decode_err != nil || len(decoded) == 0 {
		return nil, 0, 0, make_error(text, base, .Invalid_Image_Data)
	}
	defer delete(decoded, b.alloc)

	iw, ih, channels: c.int
	loaded := stb_image.load_from_memory(raw_data(decoded), c.int(len(decoded)), &iw, &ih, &channels, 4)
	if loaded == nil || iw <= 0 || ih <= 0 {
		return nil, 0, 0, make_error(text, base, .Invalid_Image_Data)
	}
	defer stb_image.image_free(rawptr(loaded))

	count := i64(iw) * i64(ih)
	if count <= 0 || count > MAX_IMAGE_PIXELS {
		return nil, 0, 0, make_error(text, base, .Invalid_Image_Data)
	}
	byte_count := int(count) * 4
	out := make([]u8, byte_count, b.alloc)
	copy(out, loaded[:byte_count])
	return out, int(iw), int(ih), {}
}

transform_unit_bounds :: proc(m: Affine) -> Rect {
	b: Bounds
	bounds_add(&b, transform_point(m, {0, 0}))
	bounds_add(&b, transform_point(m, {1, 0}))
	bounds_add(&b, transform_point(m, {0, 1}))
	bounds_add(&b, transform_point(m, {1, 1}))
	return rect_from_bounds(b)
}

append_image :: proc(b: ^Builder, tag: ^Tag, text: string) -> Error {
	href_attr := find_attr(tag, "href")
	if href_attr == nil {
		href_attr = find_attr(tag, "xlink:href")
	}
	if href_attr == nil {
		return make_error(text, tag.start, .Missing_Attribute)
	}
	user_w := b.has_view_box ? b.view_box.width : b.width
	user_h := b.has_view_box ? b.view_box.height : b.height
	x, x_err := parse_image_length(tag, "x", 0, user_w, text)
	if x_err.kind != .None {
		return x_err
	}
	y, y_err := parse_image_length(tag, "y", 0, user_h, text)
	if y_err.kind != .None {
		return y_err
	}
	w, w_err := parse_image_length(tag, "width", 0, user_w, text)
	if w_err.kind != .None {
		return w_err
	}
	h, h_err := parse_image_length(tag, "height", 0, user_h, text)
	if h_err.kind != .None {
		return h_err
	}
	opacity := f32(1)
	if attr := find_attr(tag, "opacity"); attr != nil {
		v, pct, ok := parse_length(attr.value)
		if !ok || pct {
			return make_error(text, attr.value_pos, .Invalid_Number)
		}
		opacity = clamp(v, 0, 1)
	}
	tf := b.tf
	if attr := find_attr(tag, "transform"); attr != nil {
		local, t_err := parse_transform(attr.value, attr.value_pos, text)
		if t_err.kind != .None {
			return t_err
		}
		tf = affine_mul(tf, local)
	}

	pixels, iw, ih, img_err := decode_inline_image(href_attr.value, href_attr.value_pos, text, b)
	if img_err.kind != .None {
		return img_err
	}
	width_present := find_attr(tag, "width") != nil
	height_present := find_attr(tag, "height") != nil
	if w <= 0 && !width_present {
		w = f32(iw)
	}
	if h <= 0 && !height_present {
		h = f32(ih)
	}
	if w <= 0 || h <= 0 {
		mem.free(raw_data(pixels), b.alloc)
		return {}
	}

	place := affine_mul(affine_translate(x, y), affine_scale(w, h))
	transform := affine_mul(tf, place)
	append(&b.images, Image_Element{
		pixels = pixels,
		width = iw,
		height = ih,
		transform = transform,
		bounds = transform_unit_bounds(transform),
		opacity = opacity,
	})
	return {}
}

handle_svg :: proc(b: ^Builder, tag: ^Tag, text: string) -> Error {
	if b.svg_seen {
		return {}
	}
	b.svg_seen = true
	if a := find_attr(tag, "width"); a != nil {
		v, pct, ok := parse_length(a.value)
		if !ok {
			return make_error(text, a.value_pos, .Invalid_Number)
		}
		if !pct {
			b.width = v
			b.has_width = v > 0
		}
	}
	if a := find_attr(tag, "height"); a != nil {
		v, pct, ok := parse_length(a.value)
		if !ok {
			return make_error(text, a.value_pos, .Invalid_Number)
		}
		if !pct {
			b.height = v
			b.has_height = v > 0
		}
	}
	if a := find_attr(tag, "viewBox"); a != nil {
		vb, vb_err := parse_view_box(a.value, a.value_pos, text)
		if vb_err.kind != .None {
			return vb_err
		}
		b.view_box = vb
		b.has_view_box = true
	}

	style, style_err := apply_style(b, b.style, tag, text)
	if style_err.kind != .None {
		return style_err
	}
	b.style = style

	if b.has_view_box {
		view, out_w, out_h := compute_view_transform(b.view_box, b.has_width, b.width, b.has_height, b.height)
		if !b.has_width {
			b.width = out_w
		}
		if !b.has_height {
			b.height = out_h
		}
		b.view_transform = view
		b.tf = affine_mul(b.tf, view)
	}
	if a := find_attr(tag, "transform"); a != nil {
		local, t_err := parse_transform(a.value, a.value_pos, text)
		if t_err.kind != .None {
			return t_err
		}
		b.tf = affine_mul(b.tf, local)
	}
	return {}
}

handle_group :: proc(b: ^Builder, tag: ^Tag, text: string, closing: bool) -> Error {
	if closing {
		if b.depth > 0 {
			b.depth -= 1
			b.tf = b.stack[b.depth].tf
			b.style = b.stack[b.depth].style
		}
		return {}
	}
	if b.depth >= MAX_GROUP_DEPTH {
		return make_error(text, tag.start, .Nesting_Too_Deep)
	}
	next_tf := b.tf
	if a := find_attr(tag, "transform"); a != nil {
		local, t_err := parse_transform(a.value, a.value_pos, text)
		if t_err.kind != .None {
			return t_err
		}
		next_tf = affine_mul(next_tf, local)
	}
	next_style, s_err := apply_style(b, b.style, tag, text)
	if s_err.kind != .None {
		return s_err
	}
	b.stack[b.depth] = Group_Frame{tf = b.tf, style = b.style}
	b.depth += 1
	b.tf = next_tf
	b.style = next_style
	return {}
}

scan_svg :: proc(b: ^Builder, text: string) -> Error {
	i := 0
	for i < len(text) {
		if text[i] != '<' {
			i += 1
			continue
		}
		rest := text[i:]
		if strings.has_prefix(rest, "<!--") {
			if end := strings.index(rest, "-->"); end >= 0 {
				i += end + 3
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "<![CDATA[") {
			if end := strings.index(rest, "]]>"); end >= 0 {
				i += end + 3
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "<?") {
			if end := strings.index(rest, "?>"); end >= 0 {
				i += end + 2
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "<!") {
			if end := strings.index(rest, ">"); end >= 0 {
				i += end + 1
			} else {
				return make_error(text, i, .Unexpected_End)
			}
			continue
		}
		if strings.has_prefix(rest, "</") {
			j := i + 2
			name_start := j
			for j < len(text) && is_name_char(text[j]) {
				j += 1
			}
			name := text[name_start:j]
			for j < len(text) && text[j] != '>' {
				j += 1
			}
			if j >= len(text) {
				return make_error(text, i, .Unexpected_End)
			}
			if name_is(name, "g") {
				if err := handle_group(b, nil, text, true); err.kind != .None {
					return err
				}
			}
			i = j + 1
			continue
		}

		tag, next, tag_err := scan_tag(text, i)
		if tag_err.kind != .None {
			return tag_err
		}
		switch {
		case name_is(tag.name, "svg"):
			if err := handle_svg(b, &tag, text); err.kind != .None {
				return err
			}
		case name_is(tag.name, "g"):
			if !tag.self_closing {
				if err := handle_group(b, &tag, text, false); err.kind != .None {
					return err
				}
			}
		case name_is(tag.name, "path"):
			if err := append_path(b, &tag, text); err.kind != .None {
				return err
			}
		case name_is(tag.name, "image"):
			if err := append_image(b, &tag, text); err.kind != .None {
				return err
			}
		}
		i = next
	}
	return {}
}

// parse_svg parses an SVG fragment or document. Every allocation for the
// returned Document comes from `allocator`; use document_destroy to release it.
parse_svg :: proc(text: string, allocator := context.allocator) -> (Document, Error) {
	b := Builder{
		alloc = allocator,
		paths = make([dynamic]Path, 0, 8, allocator),
		gradients = make([dynamic]Gradient_Def, 0, 4, allocator),
		images = make([dynamic]Image_Element, 0, 4, allocator),
		tf = AFFINE_IDENTITY,
		style = default_style(),
		view_transform = AFFINE_IDENTITY,
	}
	if err := collect_gradients(&b, text); err.kind != .None {
		free_builder(&b)
		return {}, err
	}
	if err := scan_svg(&b, text); err.kind != .None {
		free_builder(&b)
		return {}, err
	}

	doc_bounds: Bounds
	for &path in b.paths {
		path_bounds := polyline_bounds(path.polylines)
		path.bounds = rect_from_bounds(path_bounds)
		doc_bounds = bounds_union(doc_bounds, path_bounds)
	}
	doc_bounds_rect := rect_from_bounds(doc_bounds)

	width := b.width
	height := b.height
	if !b.has_view_box {
		if !b.has_width {
			width = doc_bounds.valid ? f32(doc_bounds.max[0]) : 0
		}
		if !b.has_height {
			height = doc_bounds.valid ? f32(doc_bounds.max[1]) : 0
		}
	}

	gradients := finalize_gradients(&b, width, height, allocator)

	paths := make([]Path, len(b.paths), allocator)
	copy(paths, b.paths[:])
	delete(b.paths)

	images := make([]Image_Element, len(b.images), allocator)
	copy(images, b.images[:])
	delete(b.images)

	return Document{
		allocator = allocator,
		width = width,
		height = height,
		view_box = b.view_box,
		has_view_box = b.has_view_box,
		view_transform = b.view_transform,
		paths = paths,
		gradients = gradients,
		images = images,
		bounds = doc_bounds_rect,
	}, {}
}

// ---------------------------------------------------------------------------
// CPU rasterizer
// ---------------------------------------------------------------------------

MAX_RASTER_DIM :: 2048
MAX_RASTER_PIXELS :: 1024 * 1024
RASTER_SS :: 4

color_lerp :: proc(a, b: Color, t: f32) -> Color {
	return Color{
		r = a.r + (b.r - a.r) * t,
		g = a.g + (b.g - a.g) * t,
		b = a.b + (b.b - a.b) * t,
		a = a.a + (b.a - a.a) * t,
	}
}

gradient_color :: proc(stops: []Gradient_Stop, t: f32) -> Color {
	if len(stops) == 0 {
		return Color{0, 0, 0, 1}
	}
	if t <= stops[0].offset {
		return stops[0].color
	}
	for i in 1 ..< len(stops) {
		if t <= stops[i].offset {
			prev := stops[i - 1]
			next := stops[i]
			span := next.offset - prev.offset
			f := span > 0 ? (t - prev.offset) / span : 0
			return color_lerp(prev.color, next.color, f)
		}
	}
	return stops[len(stops) - 1].color
}

sample_gradient :: proc(g: ^Gradient, b: Rect, x, y: f32) -> Color {
	bw := b.max[0] - b.min[0]
	bh := b.max[1] - b.min[1]
	use_bbox := g.units == .Object_Bounding_Box && bw > 0 && bh > 0

	t := f32(0)
	switch g.kind {
	case .Linear:
		if use_bbox {
			nx := (x - b.min[0]) / bw
			ny := (y - b.min[1]) / bh
			dx := g.x2 - g.x1
			dy := g.y2 - g.y1
			den := dx * dx + dy * dy
			if den > 0 {
				t = ((nx - g.x1) * dx + (ny - g.y1) * dy) / den
			}
		} else {
			dx := g.x2 - g.x1
			dy := g.y2 - g.y1
			den := dx * dx + dy * dy
			if den > 0 {
				t = ((x - g.x1) * dx + (y - g.y1) * dy) / den
			}
		}
	case .Radial:
		if use_bbox {
			nx := (x - b.min[0]) / bw
			ny := (y - b.min[1]) / bh
			if g.r > 0 {
				dx := (nx - g.cx) / g.r
				dy := (ny - g.cy) / g.r
				t = math.sqrt(dx * dx + dy * dy)
			}
		} else {
			if g.r > 0 {
				dx := x - g.cx
				dy := y - g.cy
				t = math.sqrt(dx * dx + dy * dy) / g.r
			}
		}
	}
	return gradient_color(g.stops, clamp(t, 0, 1))
}

point_in_path :: proc(path: ^Path, x, y: f32) -> bool {
	winding := 0
	crossings := 0
	for poly in path.polylines {
		n := len(poly.points)
		if n < 2 {
			continue
		}
		for i in 0 ..< n {
			a := poly.points[i]
			b := poly.points[(i + 1) % n]
			if a[1] <= y {
				if b[1] > y {
					cross := (b[0] - a[0]) * (y - a[1]) - (x - a[0]) * (b[1] - a[1])
					if cross > 0 {
						winding += 1
						crossings += 1
					}
				}
			} else {
				if b[1] <= y {
					cross := (b[0] - a[0]) * (y - a[1]) - (x - a[0]) * (b[1] - a[1])
					if cross < 0 {
						winding -= 1
						crossings += 1
					}
				}
			}
		}
	}
	if path.style.fill_rule == .Even_Odd {
		return (crossings & 1) == 1
	}
	return winding != 0
}

dist_sq_point_segment :: proc(px, py, ax, ay, bx, by: f64) -> f64 {
	dx := bx - ax
	dy := by - ay
	len2 := dx * dx + dy * dy
	if len2 <= 1e-30 {
		ex := px - ax
		ey := py - ay
		return ex * ex + ey * ey
	}
	t := clamp(((px - ax) * dx + (py - ay) * dy) / len2, 0, 1)
	ex := px - (ax + dx * t)
	ey := py - (ay + dy * t)
	return ex * ex + ey * ey
}

stroke_hit :: proc(path: ^Path, x, y, half_width: f32) -> bool {
	if half_width <= 0 {
		return false
	}
	limit := f64(half_width) * f64(half_width)
	px := f64(x)
	py := f64(y)
	for poly in path.polylines {
		n := len(poly.points)
		if n == 0 {
			continue
		}
		if n == 1 {
			a := poly.points[0]
			dx := px - f64(a[0])
			dy := py - f64(a[1])
			if dx * dx + dy * dy <= limit {
				return true
			}
			continue
		}
		edges := poly.closed ? n : n - 1
		for i in 0 ..< edges {
			a := poly.points[i]
			b := poly.points[(i + 1) % n]
			if dist_sq_point_segment(px, py, f64(a[0]), f64(a[1]), f64(b[0]), f64(b[1])) <= limit {
				return true
			}
		}
	}
	return false
}

eval_paint :: proc(doc: ^Document, path: ^Path, fill: bool, x, y: f32) -> Color {
	style := path.style
	idx := fill ? style.fill_gradient : style.stroke_gradient
	if idx >= 0 && idx < len(doc.gradients) {
		c := sample_gradient(&doc.gradients[idx], path.bounds, x, y)
		tint := fill ? style.fill.a : style.stroke.a
		c.a *= tint
		return c
	}
	return fill ? style.fill : style.stroke
}

affine_inverse :: proc(m: Affine) -> (inv: Affine, ok: bool) {
	det := f64(m.a) * f64(m.d) - f64(m.b) * f64(m.c)
	if abs(det) < 1e-12 {
		return inv, false
	}
	inv.a = f32(f64(m.d) / det)
	inv.b = f32(-f64(m.b) / det)
	inv.c = f32(-f64(m.c) / det)
	inv.d = f32(f64(m.a) / det)
	inv.e = -(inv.a * m.e + inv.c * m.f)
	inv.f = -(inv.b * m.e + inv.d * m.f)
	return inv, true
}

image_texel_premul :: proc(img: ^Image_Element, x, y: int) -> [4]f32 {
	cx := clamp(x, 0, img.width - 1)
	cy := clamp(y, 0, img.height - 1)
	i := (cy * img.width + cx) * 4
	a := f32(img.pixels[i + 3]) / 255
	return {
		f32(img.pixels[i + 0]) / 255 * a,
		f32(img.pixels[i + 1]) / 255 * a,
		f32(img.pixels[i + 2]) / 255 * a,
		a,
	}
}

sample_image :: proc(img: ^Image_Element, u, v: f32) -> Color {
	fx := clamp(u, 0, 1) * f32(img.width) - 0.5
	fy := clamp(v, 0, 1) * f32(img.height) - 0.5
	x0 := int(math.floor(f64(fx)))
	y0 := int(math.floor(f64(fy)))
	tx := fx - f32(x0)
	ty := fy - f32(y0)
	x1 := x0 + 1
	y1 := y0 + 1

	c00 := image_texel_premul(img, x0, y0)
	c10 := image_texel_premul(img, x1, y0)
	c01 := image_texel_premul(img, x0, y1)
	c11 := image_texel_premul(img, x1, y1)

	out: [4]f32
	for k in 0 ..< 4 {
		top := c00[k] + (c10[k] - c00[k]) * tx
		bottom := c01[k] + (c11[k] - c01[k]) * tx
		out[k] = top + (bottom - top) * ty
	}
	if out[3] <= 0 {
		return Color{0, 0, 0, 0}
	}
	return Color{
		r = out[0] / out[3],
		g = out[1] / out[3],
		b = out[2] / out[3],
		a = out[3],
	}
}

composite_sample :: proc(doc: ^Document, x, y: f32) -> [4]f32 {
	dst := [4]f32{0, 0, 0, 0}
	for i in 0 ..< len(doc.images) {
		img := &doc.images[i]
		if x < img.bounds.min[0] || x > img.bounds.max[0] ||
		   y < img.bounds.min[1] || y > img.bounds.max[1] {
			continue
		}
		inv, invertible := affine_inverse(img.transform)
		if !invertible {
			continue
		}
		u := inv.a * x + inv.c * y + inv.e
		v := inv.b * x + inv.d * y + inv.f
		if u < 0 || u > 1 || v < 0 || v > 1 {
			continue
		}
		c := sample_image(img, u, v)
		a := clamp(c.a * img.opacity, 0, 1)
		if a > 0 {
			src_r := c.r * a
			src_g := c.g * a
			src_b := c.b * a
			keep := 1 - a
			dst[0] = src_r + dst[0] * keep
			dst[1] = src_g + dst[1] * keep
			dst[2] = src_b + dst[2] * keep
			dst[3] = a + dst[3] * keep
		}
	}
	for i in 0 ..< len(doc.paths) {
		path := &doc.paths[i]
		if len(path.polylines) == 0 {
			continue
		}
		style := path.style
		stroke_width := style.stroke_width * path.stroke_scale
		halo := style.has_stroke && stroke_width > 0 ? stroke_width * 0.5 : 0
		if x < path.bounds.min[0] - halo || x > path.bounds.max[0] + halo ||
		   y < path.bounds.min[1] - halo || y > path.bounds.max[1] + halo {
			continue
		}
		if style.has_fill {
			c := eval_paint(doc, path, true, x, y)
			a := clamp(c.a * style.opacity, 0, 1)
			if a > 0 && point_in_path(path, x, y) {
				src_r := c.r * a
				src_g := c.g * a
				src_b := c.b * a
				keep := 1 - a
				dst[0] = src_r + dst[0] * keep
				dst[1] = src_g + dst[1] * keep
				dst[2] = src_b + dst[2] * keep
				dst[3] = a + dst[3] * keep
			}
		}
		if style.has_stroke && stroke_width > 0 {
			c := eval_paint(doc, path, false, x, y)
			a := clamp(c.a * style.opacity, 0, 1)
			if a > 0 && stroke_hit(path, x, y, stroke_width * 0.5) {
				src_r := c.r * a
				src_g := c.g * a
				src_b := c.b * a
				keep := 1 - a
				dst[0] = src_r + dst[0] * keep
				dst[1] = src_g + dst[1] * keep
				dst[2] = src_b + dst[2] * keep
				dst[3] = a + dst[3] * keep
			}
		}
	}
	return dst
}

// rasterize renders the document into a straight-alpha RGBA8 sRGB buffer of
// width_px * height_px. Sampling is 4x4 supersampled. `ok` is false only for
// non-positive or pathologically large dimensions; an empty document produces
// a transparent buffer. Free the returned slice with the same allocator.
rasterize :: proc(
	doc: Document,
	width_px, height_px: int,
	allocator := context.allocator,
) -> (pixels: []u8, ok: bool) {
	if width_px <= 0 || height_px <= 0 {
		return nil, false
	}
	if width_px > MAX_RASTER_DIM || height_px > MAX_RASTER_DIM {
		return nil, false
	}
	pixel_count := width_px * height_px
	if pixel_count > MAX_RASTER_PIXELS {
		return nil, false
	}
	pixels = make([]u8, pixel_count * 4, allocator)
	doc_ref := doc
	if len(doc.paths) == 0 && len(doc.images) == 0 {
		return pixels, true
	}

	dw := doc.width
	dh := doc.height
	if dw <= 0 {
		dw = doc.bounds.max[0]
	}
	if dh <= 0 {
		dh = doc.bounds.max[1]
	}
	if dw <= 0 || dh <= 0 {
		return pixels, true
	}
	sx := f32(width_px) / dw
	sy := f32(height_px) / dh

	acc := make([]f32, pixel_count * 4, allocator)
	inv_ss := f32(1) / f32(RASTER_SS)
	inv_samples := f32(1) / f32(RASTER_SS * RASTER_SS)

	for py in 0 ..< height_px {
		for px in 0 ..< width_px {
			base := (py * width_px + px) * 4
			for sub_y in 0 ..< RASTER_SS {
				y := (f32(py) + (f32(sub_y) + 0.5) * inv_ss) / sy
				for sub_x in 0 ..< RASTER_SS {
					x := (f32(px) + (f32(sub_x) + 0.5) * inv_ss) / sx
					sample := composite_sample(&doc_ref, x, y)
					acc[base + 0] += sample[0]
					acc[base + 1] += sample[1]
					acc[base + 2] += sample[2]
					acc[base + 3] += sample[3]
				}
			}
			a := clamp(acc[base + 3] * inv_samples, 0, 1)
			out := base
			if a > 0 {
				r := clamp(acc[base + 0] * inv_samples / a, 0, 1)
				g := clamp(acc[base + 1] * inv_samples / a, 0, 1)
				b := clamp(acc[base + 2] * inv_samples / a, 0, 1)
				pixels[out + 0] = u8(r * 255 + 0.5)
				pixels[out + 1] = u8(g * 255 + 0.5)
				pixels[out + 2] = u8(b * 255 + 0.5)
				pixels[out + 3] = u8(a * 255 + 0.5)
			}
		}
	}

	mem.free(raw_data(acc), allocator)
	return pixels, true
}
