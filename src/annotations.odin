package nautilus

// Annotations are finished drawings. The in-progress measurement and angle
// are transient (they follow the cursor), but once the user commits one it
// must stay: each new drawing adds to the list instead of replacing the
// previous one.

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
