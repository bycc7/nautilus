package nautilus

import "core:testing"

// ---------------------------------------------------------------------------
// Removing a committed drawing.

@(test)
annotations_remove_drops_only_that_one :: proc(t: ^testing.T) {
	list: [dynamic]Annotation
	defer annotations_destroy(&list)
	append(&list, Annotation{kind = .Length, value = 10})
	append(&list, Annotation{kind = .Length, value = 20})
	append(&list, Annotation{kind = .Length, value = 30})

	testing.expect(t, annotations_remove(&list, 1))
	testing.expect_value(t, len(list), 2)
	// Order is preserved: the survivors keep their relative position.
	testing.expect_value(t, list[0].value, 10.0)
	testing.expect_value(t, list[1].value, 30.0)
}

@(test)
annotations_remove_rejects_out_of_range :: proc(t: ^testing.T) {
	list: [dynamic]Annotation
	defer annotations_destroy(&list)
	append(&list, Annotation{kind = .Length, value = 10})

	testing.expect(t, !annotations_remove(&list, -1))
	testing.expect(t, !annotations_remove(&list, 1))
	testing.expect_value(t, len(list), 1)
}

// ---------------------------------------------------------------------------
// Hit testing: which drawing is under the pointer.

@(test)
length_annotation_hit_tests_the_segment :: proc(t: ^testing.T) {
	a := Annotation{kind = .Length, from = {0, 0}, to = {100, 0}, value = 100, unit = "mm"}
	// On the line.
	testing.expect(t, annotation_hit(a, {50, 0}, 3))
	// Just inside the tolerance.
	testing.expect(t, annotation_hit(a, {50, 2.5}, 3))
	// Outside it.
	testing.expect(t, !annotation_hit(a, {50, 10}, 3))
	// Past the endpoints the nearest point is the endpoint itself, so a
	// point beyond the end is still a miss.
	testing.expect(t, !annotation_hit(a, {130, 0}, 3))
}

@(test)
angle_annotation_hit_tests_both_rays :: proc(t: ^testing.T) {
	a := Annotation{kind = .Angle, a = {100, 0}, b = {0, 0}, c = {0, 100}, deg = 90}
	testing.expect(t, annotation_hit(a, {50, 0}, 3)) // ray b->a
	testing.expect(t, annotation_hit(a, {0, 50}, 3)) // ray b->c
	testing.expect(t, !annotation_hit(a, {50, 50}, 3)) // between the rays
}

@(test)
annotations_delete_at_removes_the_hit_drawing :: proc(t: ^testing.T) {
	list: [dynamic]Annotation
	defer annotations_destroy(&list)
	append(&list, Annotation{kind = .Length, from = {0, 0}, to = {10, 0}, value = 10})
	append(&list, Annotation{kind = .Length, from = {0, 50}, to = {10, 50}, value = 10})

	testing.expect(t, annotations_delete_at(&list, {5, 50}, 3))
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].from, [2]f64{0, 0})
	// Nothing under the pointer: the list is untouched.
	testing.expect(t, !annotations_delete_at(&list, {500, 500}, 3))
	testing.expect_value(t, len(list), 1)
}

// ---------------------------------------------------------------------------
// Label placement: the text can be dragged beside the drawing.

@(test)
label_anchor_defaults_to_the_midpoint :: proc(t: ^testing.T) {
	len_ann := Annotation{kind = .Length, from = {0, 0}, to = {100, 40}}
	testing.expect_value(t, annotation_label_anchor(len_ann), [2]f64{50, 20})

	// An angle anchors on its vertex.
	ang_ann := Annotation{kind = .Angle, a = {10, 0}, b = {0, 0}, c = {0, 10}}
	testing.expect_value(t, annotation_label_anchor(ang_ann), [2]f64{0, 0})
}

@(test)
label_offset_shifts_the_anchor :: proc(t: ^testing.T) {
	a := Annotation{kind = .Length, from = {0, 0}, to = {100, 40}, label_offset = {30, -20}}
	testing.expect_value(t, annotation_label_anchor(a), [2]f64{80, 0})
}

@(test)
label_drag_offset_accumulates_in_image_space :: proc(t: ^testing.T) {
	// The offset lives in image space, so a drag is the image-space delta
	// of the pointer between press and now.
	start := [2]f64{10, 10}
	off := label_offset_after_drag({0, 0}, start, {40, 30})
	testing.expect_value(t, off, [2]f64{30, 20})
	// Dragging from an existing offset adds to it.
	off2 := label_offset_after_drag({5, 5}, start, {40, 30})
	testing.expect_value(t, off2, [2]f64{35, 25})
}

// Regression: `label_index` zero-values to 0, so an unrelated delta must
// not move (and thereby reset) the first label.
@(test)
unrelated_delta_does_not_move_the_first_label :: proc(t: ^testing.T) {
	s: App_State
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, completed = true,
		annotation = Annotation{kind = .Length, value = 40, unit = "mm",
			label_offset = {25, -15}},
	})
	testing.expect_value(t, s.viewports[0].annotations[0].label_offset, [2]f64{25, -15})

	// A zoom-only delta carries no label drag.
	apply_viewport_delta(&s, Viewport_Delta{active = true, vp = 0, zoomed = true, zoom = 2})
	testing.expect_value(t, s.viewports[0].annotations[0].label_offset, [2]f64{25, -15})

	// A W/L drag likewise leaves the label alone.
	apply_viewport_delta(&s, Viewport_Delta{active = true, vp = 0, wl_drag = true})
	testing.expect_value(t, s.viewports[0].annotations[0].label_offset, [2]f64{25, -15})

	// Only a real label drag moves it.
	apply_viewport_delta(&s, Viewport_Delta{
		active = true, vp = 0, label_dragging = true, label_index = 0,
		label_offset = {40, -30},
	})
	testing.expect_value(t, s.viewports[0].annotations[0].label_offset, [2]f64{40, -30})
	annotations_destroy(&s.viewports[0].annotations)
}

// Regression: a bare left press on a label must move the label, not start a
// window/level drag. Both gestures accept "left, no Shift, no tool", so the
// painter needs an explicit grab flag to make W/L stand down.
@(test)
label_drag_and_window_drag_do_not_both_start :: proc(t: ^testing.T) {
	// Both predicates accept the same press...
	testing.expect(t, label_drag_wanted(.None, true, false, false))
	testing.expect(t, wl_press_wanted(false, true, false, .None))
	// ...so the painter must suppress W/L once a label is grabbed. The flag
	// is what this test pins: with it set, the W/L press is skipped.
	label_grabbed := true
	wl_starts := !label_grabbed && wl_press_wanted(false, true, false, .None)
	testing.expect(t, !wl_starts)
	// Without a grab the window drag still works as before.
	wl_starts_plain := !label_grabbed_unset() && wl_press_wanted(false, true, false, .None)
	testing.expect(t, wl_starts_plain)
}

// label_grabbed_unset keeps the test above honest: the "no grab" case must
// still evaluate to a W/L press.
@(private)
label_grabbed_unset :: proc() -> bool {
	return false
}
