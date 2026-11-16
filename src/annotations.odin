package nautilus

import "core:math"
import rl "../vendor/skald"

// Annotations are finished drawings. The in-progress measurement and angle
// are transient (they follow the cursor), but once the user commits one it
// must stay: each new drawing adds to the list instead of replacing the
// previous one.

// Label placement constants: the text sits this far right/up from its
// anchor, and the hit box is a fixed width so a press on either side of the
// digits still grabs it.
label_pad_x :: f32(6)
label_pad_y :: f32(6)
label_box_w :: f32(76)

Annotation_Kind :: enum u8 {
	Length,
	Angle,
}

// Annotation is one committed drawing in image space, so it survives zoom,
// pan, flip and rotation. `unit` is a static string ("mm", "px"), never
// owned, so a plain copy is safe.
Annotation :: struct {
	kind:  Annotation_Kind,
	value: f64, // Length: distance. Angle: unused.
	unit:  string, // Length only.
	from:  [2]f64, // Length: first endpoint.
	to:    [2]f64, // Length: second endpoint.
	a:     [2]f64, // Angle: first ray end.
	b:     [2]f64, // Angle: vertex.
	c:     [2]f64, // Angle: second ray end.
	deg:   f64, // Angle: the reading.
	// label_offset shifts the text away from its default anchor, in image
	// space so the placement survives zoom and pan. Zero keeps the text at
	// the drawing's own anchor.
	label_offset: [2]f64,
}

// annotations_add appends one finished drawing. Returns false only when the
// drawing carries nothing to show, so a stray zero-length commit cannot
// litter the overlay.
annotations_add :: proc(list: ^[dynamic]Annotation, a: Annotation) -> bool {
	switch a.kind {
	case .Length:
		if a.value <= 0 do return false
	case .Angle:
		if a.deg <= 0 && a.a == a.b && a.b == a.c do return false
	}
	append(list, a)
	return true
}

annotations_destroy :: proc(list: ^[dynamic]Annotation) {
	delete(list^)
	list^ = nil
}

// annotations_remove drops one drawing by index, keeping the rest in order.
annotations_remove :: proc(list: ^[dynamic]Annotation, index: int) -> bool {
	if index < 0 || index >= len(list^) do return false
	ordered_remove(list, index)
	return true
}

// annotation_label_anchor is where the text sits before any drag: the
// midpoint of a length, the vertex of an angle.
annotation_label_anchor :: proc(a: Annotation) -> [2]f64 {
	base: [2]f64
	switch a.kind {
	case .Length: base = {(a.from.x + a.to.x) * 0.5, (a.from.y + a.to.y) * 0.5}
	case .Angle:  base = a.b
	}
	return {base.x + a.label_offset.x, base.y + a.label_offset.y}
}

// label_offset_after_drag resolves the new offset after the pointer moved
// from `drag_from` to `cursor`, both in image space. Starting from the
// existing offset makes successive drags accumulate.
label_offset_after_drag :: proc(current, drag_from, cursor: [2]f64) -> [2]f64 {
	return {current.x + (cursor.x - drag_from.x), current.y + (cursor.y - drag_from.y)}
}

// annotation_hit reports whether `pt` (image space) lies within `tol`
// image pixels of the drawing, so a click can select it.
annotation_hit :: proc(a: Annotation, pt: [2]f64, tol: f64) -> bool {
	switch a.kind {
	case .Length:
		return point_segment_distance(pt, a.from, a.to) <= tol
	case .Angle:
		return point_segment_distance(pt, a.b, a.a) <= tol ||
		       point_segment_distance(pt, a.b, a.c) <= tol
	}
	return false
}

// point_segment_distance is the distance from `p` to the segment ab.
point_segment_distance :: proc(p, a, b: [2]f64) -> f64 {
	abx, aby := b.x - a.x, b.y - a.y
	len2 := abx * abx + aby * aby
	t: f64
	if len2 > 1e-12 {
		t = ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2
		t = clamp(t, 0, 1)
	}
	dx := p.x - (a.x + abx * t)
	dy := p.y - (a.y + aby * t)
	return math.sqrt(dx * dx + dy * dy)
}

// annotations_delete_at removes the drawing under `pt`, if any. The
// topmost (most recently added) match wins, matching what the user sees
// painted last.
annotations_delete_at :: proc(list: ^[dynamic]Annotation, pt: [2]f64, tol: f64) -> bool {
	for i := len(list^) - 1; i >= 0; i -= 1 {
		if annotation_hit(list[i], pt, tol) {
			return annotations_remove(list, i)
		}
	}
	return false
}

// erase_tolerance is how far (image pixels) a click may land from a
// drawing and still remove it. It scales with the zoom so the target stays
// about 10 screen pixels at any magnification: 6 proved too tight to hit a
// thin line comfortably.
erase_tolerance :: proc(vp: ^Viewport_Window) -> f64 {
	z := f64(vp.zoom)
	if z <= 0 do z = 1
	return 10 / z
}

// label_hit_rect is the screen-space box the label text occupies, used to
// decide whether a press landed on it.
label_hit_rect :: proc(vp: ^Viewport_Window, bounds: rl.Rect, a: Annotation,
	font_size: f32) -> rl.Rect {
	anchor := annotation_label_anchor(a)
	canvas := image_point_to_canvas(vp, bounds, {f32(anchor.x) - 0.5, f32(anchor.y) - 0.5})
	// Mirrors the paint call exactly: draw_text places the text baseline at
	// (canvas + pad, canvas - pad), so the box must extend UP from there by
	// one line height. Getting this wrong put the box a line below the
	// digits, which is why a press on the visible text missed.
	x := canvas.x + label_pad_x
	y := canvas.y - label_pad_y - font_size
	return {x, y, label_box_w, font_size}
}

// annotation_label_hit reports whether `pt` (image space) is on the label.
annotation_label_hit :: proc(vp: ^Viewport_Window, bounds: rl.Rect, a: Annotation,
	pt: [2]f64, font_size: f32) -> bool {
	box := label_hit_rect(vp, bounds, a, font_size)
	c := image_point_to_canvas(vp, bounds, {f32(pt.x) - 0.5, f32(pt.y) - 0.5})
	return c.x >= box.x && c.x <= box.x + box.w && c.y >= box.y && c.y <= box.y + box.h
}
