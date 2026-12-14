package odui_ui

// Rich text formatting types and pure helpers exposed to pages that build a
// toolbar over core.rich_edit. The implementation lives in odui:core so the
// editor and the toolbar agree on the marker bytes.

import core "odui:core"

Rich_Format_Kind    :: core.Rich_Format_Kind
Rich_Format_Request :: core.Rich_Format_Request
Rich_Format_State   :: core.Rich_Format_State
rich_edit_apply_format :: core.rich_edit_apply_format
rich_edit_format_state :: core.rich_edit_format_state
