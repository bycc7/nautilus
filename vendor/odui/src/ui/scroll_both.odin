package odui_ui

// Two-axis scroll container. One viewport scrolls both ways: the primary axis
// flows its children and the cross axis keeps their intrinsic extent, so wide
// content overflows sideways instead of being squeezed. Use this instead of
// nesting a horizontal scroll inside a vertical one.

import "base:runtime"
import core "odui:core"

Scroll_Both_View :: core.Scroll_Both_View

// Two-axis counterparts of scroll_set / scroll_to_end / scroll_reveal.
scroll_both_set    :: core.scroll_both_set
scroll_both_to_end :: core.scroll_both_to_end
scroll_both_reveal :: core.scroll_both_reveal

Scroll_Both_Opts :: struct {
	salt:         uintptr,
	pad:          [4]f32,
	size:         [2]Size_Spec, // zero axis defaults to SIZE_FILL
	instant:      bool,         // true disables smooth scroll easing
	no_scrollbar: bool,
	focusable:    bool,
	no_reveal:    bool,
}

// scroll_both opens a container that scrolls on both axes. Children flow
// vertically; overflow on either axis gets its own scrollbar.
@(require_results, deferred_in_out=end_scroll_both)
scroll_both :: proc(cx: ^Context, opts: Scroll_Both_Opts = {}, loc := #caller_location) -> (view: Scroll_Both_View, ok: bool) {
	sb := opts.no_scrollbar ? core.Scrollbar_Mode.None : core.Scrollbar_Mode.Auto
	view = core.push_scroll_both(
		cx,
		salt         = opts.salt,
		axis         = .Vertical,
		padding      = opts.pad,
		size_spec    = resolve_size(opts.size, {SIZE_FILL, SIZE_FILL}),
		smooth       = !opts.instant,
		scrollbar    = sb,
		focusable    = opts.focusable,
		reveal_focus = !opts.no_reveal,
		loc          = loc,
	)
	return view, view.handle.id != 0
}

end_scroll_both :: proc(cx: ^Context, opts: Scroll_Both_Opts, loc: runtime.Source_Code_Location, view: Scroll_Both_View, ok: bool) {
	if ok {
		core.pop_box(cx)
	}
}
