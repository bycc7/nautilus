package odui_ui

import "base:runtime"
import core "odui:core"

@(require_results, deferred_in_out=end_field)
field :: proc(cx: ^Context, label_text: string, opts: Field_Options = {}, loc := #caller_location) -> bool {
	return core.field_begin(cx, label_text, opts, loc) != nil
}

end_field :: proc(cx: ^Context, _label_text: string, opts: Field_Options, loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.field_end(cx, opts, loc)
	}
}

@(require_results, deferred_in_out=end_fieldset)
fieldset :: proc(cx: ^Context, legend: string, opts: Fieldset_Options = {}, loc := #caller_location) -> bool {
	return core.fieldset_begin(cx, legend, opts, loc) != nil
}

end_fieldset :: proc(cx: ^Context, _legend: string, opts: Fieldset_Options, loc: runtime.Source_Code_Location, opened: bool) {
	if opened {
		core.fieldset_end(cx, opts, loc)
	}
}
