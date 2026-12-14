package odui_ui

// Single-import DX re-exports for business pages (`import ui "odui:ui"`).
// Business files never need to import `odui:core` directly for common types,
// layout specs, drawing helpers, or status widgets.

import core "odui:core"

// Core types
Context          :: core.Context
App              :: core.App
Window           :: core.Window
Box              :: core.Box
Box_ID           :: core.Box_ID
Box_Flag         :: core.Box_Flag
Box_Flags        :: core.Box_Flags
Box_Style        :: core.Box_Style
Box_Options      :: core.Box_Options
Mat4             :: core.Mat4
Drag_Payload     :: core.Drag_Payload
Response         :: core.Response
Theme            :: core.Theme
Icon             :: core.Icon
Icon_Shape       :: core.Icon_Shape
Icon_Polyline    :: core.Icon_Polyline
Icon_Arc         :: core.Icon_Arc
Align            :: core.Align
Auto_Margin      :: core.Auto_Margin
Margin_Side      :: core.Margin_Side
Font_Feature     :: core.Font_Feature
Font_Features    :: core.Font_Features
Axis2            :: core.Axis2
Size_Spec        :: core.Size_Spec
Text_Role        :: core.Text_Role
Text_Span        :: core.Text_Span
Text_Overflow    :: core.Text_Overflow
Button_Variant   :: core.Button_Variant
Scrollbar_Mode   :: core.Scrollbar_Mode
Scroll_Handle    :: core.Scroll_Handle
Scroll_View      :: core.Scroll_View
VList_View       :: core.VList_View
Float_Anchor     :: core.Float_Anchor
Z_Layer          :: core.Z_Layer
Scrim_Kind       :: core.Scrim_Kind
Popup_Frame      :: core.Popup_Frame
Dialog_Frame     :: core.Dialog_Frame
Menu_Entry       :: core.Menu_Entry
Menu_Result      :: core.Menu_Result
Table_Column     :: core.Table_Column
Table_State      :: core.Table_State
Table_Cell_Proc  :: core.Table_Cell_Proc
Table_Options    :: core.Table_Options
Table_Drag_Mode  :: core.Table_Drag_Mode
Tree_State       :: core.Tree_State
Tabs_Options     :: core.Tabs_Options
Combo_State      :: core.Combo_State
Combo_Options    :: core.Combo_Options
Command          :: core.Command
Palette_State    :: core.Palette_State
Palette_Options  :: core.Palette_Options
Progress_Options :: core.Progress_Options
Toast_Options    :: core.Toast_Options
Image            :: core.Image
Image_Fit        :: core.Image_Fit
Texture_Format   :: core.Texture_Format
image_create     :: core.image_create
image_update     :: core.image_update
image_destroy    :: core.image_destroy
image_draw       :: core.image
image_premul_rgba8 :: core.image_premul_rgba8
Cursor_Shape     :: core.Cursor_Shape
Key_Ctx_Kind     :: core.Key_Ctx_Kind
Key_Ctx_Bits     :: core.Key_Ctx_Bits
Key_Mod          :: core.Key_Mod
Key_Mods         :: core.Key_Mods
Action           :: core.Action
Undo_Stack       :: core.Undo_Stack

// Size constructors & constants
SIZE_FILL :: core.SIZE_GROW
SIZE_FIT  :: core.SIZE_CHILDREN

fixed :: #force_inline proc(dip: f32) -> Size_Spec {
	return core.size_fixed(dip)
}

fill :: #force_inline proc(weight: f32 = 1, min_dip: f32 = 0, max_dip: f32 = 0) -> Size_Spec {
	return core.size_grow(weight, min_dip, max_dip)
}

fit :: #force_inline proc() -> Size_Spec {
	return core.size_children()
}

text_size :: #force_inline proc() -> Size_Spec {
	return core.size_text()
}

// Padding helpers
pad_all :: #force_inline proc(v: f32) -> [4]f32 {
	return {v, v, v, v}
}

pad_xy :: #force_inline proc(x, y: f32) -> [4]f32 {
	return {x, y, x, y}
}

// Theme presets (default = mygo Tailwind Zinc + Blue; original ODUI aliases preserved)
theme_dark       :: core.theme_dark
theme_light      :: core.theme_light
theme_mygo_dark  :: core.theme_mygo_dark
theme_mygo_light :: core.theme_mygo_light
theme_odui_dark  :: core.theme_odui_dark
theme_odui_light :: core.theme_odui_light
color_mix               :: core.color_mix
color_mix_srgb          :: core.color_mix_srgb
color_with_alpha        :: core.color_with_alpha
srgb_to_linear          :: core.srgb_to_linear
linear_to_srgb          :: core.linear_to_srgb
color_oklch             :: core.color_oklch
color_oklch_unclamped   :: core.color_oklch_unclamped
color_linear_to_oklab   :: core.color_linear_to_oklab
color_oklab_to_linear   :: core.color_oklab_to_linear
color_mix_oklab         :: core.color_mix_oklab
color_p3_linear         :: core.color_p3_linear
color_srgb_to_p3_linear :: core.color_srgb_to_p3_linear
color_p3_to_srgb_linear :: core.color_p3_to_srgb_linear
rgb              :: core.rgb
rgba             :: core.rgba

// Core interaction & state helpers
response_of      :: core.response_of
box_pointer_local :: core.box_pointer_local
box_local_to_screen :: core.box_local_to_screen
box_pointer_contains :: core.box_pointer_contains
last_response    :: core.last_response
is_disabled      :: core.is_disabled
mark_state_dirty :: core.mark_state_dirty
request_cursor   :: core.request_cursor
request_frame_in :: core.request_frame_in
Ease_Kind          :: core.Ease_Kind
ease_value         :: core.ease_value
anim_clock_t       :: core.anim_clock_t
anim_elapsed_s     :: core.anim_elapsed_s
spring_progress    :: core.spring_progress
spring_step        :: core.spring_step
measure_box_height_px :: core.measure_box_height_px
shortcut_bind    :: core.shortcut_bind

// Localization and text direction.
Tr_Hook             :: core.Tr_Hook
tr                  :: core.tr
is_rtl              :: core.is_rtl
rtl_align           :: core.rtl_align
rtl_mirror_children :: core.rtl_mirror_children
rtl_mirror_tree     :: core.rtl_mirror_tree

// Non-container leaf widgets & helpers (all forward loc)
label          :: core.label
label_wrap     :: core.label_wrap
divider        :: core.divider
spacer         :: core.spacer
icon           :: core.icon_leaf
icon_register  :: core.icon_register
icon_add_poly        :: core.icon_add_poly
icon_add_arc         :: core.icon_add_arc
icon_add_rect        :: core.icon_add_rect
icon_add_round_rect  :: core.icon_add_round_rect
badge          :: core.badge
progress       :: core.progress
meter          :: core.meter
spinner        :: core.spinner
toast          :: core.toast
tooltip        :: core.tooltip
box_tooltip    :: core.box_tooltip
rich_text      :: core.rich_text
image          :: core.image
dialog_buttons :: core.dialog_buttons
scroll_set     :: core.scroll_set
scroll_to_end  :: core.scroll_to_end
scroll_reveal  :: core.scroll_reveal
vlist_scroll_to_row :: core.vlist_scroll_to_row
tree_expanded  :: core.tree_expanded
table_cells    :: core.table_cells

// Table multi-select, column width and column order helpers (caller-owned
// state, so they run outside a frame too).
table_selection_init    :: core.table_selection_init
table_selection_destroy :: core.table_selection_destroy
table_selection_clear   :: core.table_selection_clear
table_selection_count   :: core.table_selection_count
table_selection_set     :: core.table_selection_set
table_selection_toggle  :: core.table_selection_toggle
table_selection_range   :: core.table_selection_range
table_columns_init      :: core.table_columns_init
table_columns_destroy   :: core.table_columns_destroy
table_columns_reset     :: core.table_columns_reset
table_visual_column     :: core.table_visual_column
table_column_slot       :: core.table_column_slot
table_order_move        :: core.table_order_move
table_widths_apply      :: core.table_widths_apply
table_column_widths     :: core.table_column_widths

// Table sizing defaults.
TABLE_MAX_COLUMNS        :: core.TABLE_MAX_COLUMNS
TABLE_ROW_H_DIP          :: core.TABLE_ROW_H_DIP
TABLE_HEADER_H_DIP       :: core.TABLE_HEADER_H_DIP
TABLE_GRIP_DIP           :: core.TABLE_GRIP_DIP
TABLE_MIN_COL_W_DIP      :: core.TABLE_MIN_COL_W_DIP
TABLE_MOVE_THRESHOLD_DIP :: core.TABLE_MOVE_THRESHOLD_DIP

// §4.4 per-primitive 3D/affine transforms. A box opts in with
// Box_Options.transform / transform_origin; the scope below applies to a whole
// subtree built between begin and end. Matrices are column-major (m[col*4+row])
// and their translation column is DIP in the Box/Options and scope APIs.
MAT4_IDENTITY       :: core.MAT4_IDENTITY
mat4_identity       :: core.mat4_identity
mat4_translate      :: core.mat4_translate
mat4_scale          :: core.mat4_scale
mat4_rotate_x       :: core.mat4_rotate_x
mat4_rotate_y       :: core.mat4_rotate_y
mat4_rotate_z       :: core.mat4_rotate_z
mat4_perspective    :: core.mat4_perspective
mat4_perspective_ui :: core.mat4_perspective_ui
mat4_compose        :: core.mat4_compose
mat4_about          :: core.mat4_about
mat4_transform_point :: core.mat4_transform_point
mat4_inverse_affine :: core.mat4_inverse_affine
mat4_inverse        :: core.mat4_inverse
transform_begin     :: core.transform_begin
transform_end       :: core.transform_end
transform_identity  :: core.transform_identity

// animate_layout starts the window-wide §4.4 layout (FLIP) clock: every box
// built with `animate_layout = true` (Box_Options or Stack_Opts) eases from
// its previous frame rect to the new one over `seconds`. Zero seconds or
// -define:ODUI_REDUCE_MOTION=true snaps instantly. Call it on the state change
// that moved the layout; calling it every frame restarts the clock.
animate_layout      :: core.animate_layout

// with_transform applies `m` about `origin` (absolute DIP) to every box built
// inside the block, after its parent's world. Nested scopes compose in build
// order. Use it as a scoped statement:
//
//	if ui.with_transform(cx, ui.mat4_rotate_z(0.25), {400, 300}) {
//	    ui.col(cx, {}) { ... }
//	}
@(require_results, deferred_in_out=end_transform)
with_transform :: proc(cx: ^Context, m: Mat4, origin: [2]f32 = {}) -> bool {
	core.transform_begin(cx, m, origin)
	return true
}

end_transform :: proc(cx: ^Context, _m: Mat4, _origin: [2]f32, entered: bool) {
	if entered {
		core.transform_end(cx)
	}
}

// Vector HUD & hosted sub-view helpers
draw_rect          :: core.draw_rect
draw_backdrop_blur :: core.draw_backdrop_blur
Glass_Material     :: core.Glass_Material
Glass_Pane_Opts    :: core.Glass_Pane_Opts
glass_material     :: core.glass_material
glass_pane         :: core.glass_pane
draw_line          :: core.draw_line
draw_polyline      :: core.draw_polyline
draw_circle        :: core.draw_circle
draw_ring          :: core.draw_ring
draw_arc           :: core.draw_arc
draw_from          :: core.draw_from

// Status + extension widgets (core builds them; business pages get them here).

toggle_button     :: core.toggle_button
segmented         :: core.segmented
Stepper_Options   :: core.Stepper_Options
stepper           :: core.stepper
collapsible_begin :: core.collapsible_begin
collapsible_end   :: core.collapsible_end
accordion         :: core.accordion
breadcrumbs       :: core.breadcrumbs
Field_Options    :: core.Field_Options
Fieldset_Options :: core.Fieldset_Options
alert             :: core.alert

Link_On_Click    :: core.Link_On_Click
link             :: core.link
avatar           :: core.avatar
Toolbar_Options  :: core.Toolbar_Options
toolbar_begin      :: core.toolbar_begin
toolbar_end        :: core.toolbar_end
Toolbar_State      :: core.Toolbar_State
Toolbar_Item_Opts  :: core.Toolbar_Item_Opts
toolbar_item       :: core.toolbar_item
Toolbar_Draw_Item  :: core.Toolbar_Draw_Item
toolbar_item_draw  :: core.toolbar_item_draw
toolbar_overflow_picked :: core.toolbar_overflow_picked
split_button     :: core.split_button
Rating_Options   :: core.Rating_Options
rating           :: core.rating
toggle_group     :: core.toggle_group
// Menus (one-call dropdown + the anchored popup it uses).
menu_trigger :: core.menu_trigger
menu_popup   :: core.menu_popup

// Slider family beyond one value.
Range_Slider_Options :: core.Range_Slider_Options
range_slider        :: core.range_slider
Step_Slider_Options :: core.Step_Slider_Options
step_slider         :: core.step_slider

// Choice inputs and the find bar.
Autocomplete_State   :: core.Autocomplete_State
Autocomplete_Options :: core.Autocomplete_Options
Autocomplete_Result  :: core.Autocomplete_Result
autocomplete         :: core.autocomplete
Token_Field_Options  :: core.Token_Field_Options
Token_Field_Result   :: core.Token_Field_Result
token_field          :: core.token_field
Find_Bar_Options     :: core.Find_Bar_Options
Find_Bar_Result      :: core.Find_Bar_Result
find_bar             :: core.find_bar
Icon_Button_Opts     :: core.Icon_Button_Opts
icon_button          :: core.icon_button
Find_Span            :: core.Find_Span
Find_State           :: core.Find_State
find_collect_matches :: core.find_collect_matches
find_state_begin     :: core.find_state_begin
find_state_close     :: core.find_state_close
find_state_refresh   :: core.find_state_refresh
find_state_next      :: core.find_state_next
find_state_prev      :: core.find_state_prev
Typeahead_State      :: core.Typeahead_State
typeahead_feed       :: core.typeahead_feed
typeahead_prefix     :: core.typeahead_prefix
typeahead_reset      :: core.typeahead_reset
typeahead_matches    :: core.typeahead_matches
Inline_Edit_State    :: core.Inline_Edit_State
Inline_Edit_Step     :: core.Inline_Edit_Step
inline_edit_editing  :: core.inline_edit_editing
inline_edit_active   :: core.inline_edit_active
inline_edit_begin    :: core.inline_edit_begin
inline_edit_cancel   :: core.inline_edit_cancel
inline_edit_commit   :: core.inline_edit_commit
inline_edit_step     :: core.inline_edit_step

// Tree table and thumbnail grid.
Outline_State   :: core.Outline_State
Outline_Row     :: core.Outline_Row
Outline_Options :: core.Outline_Options
Outline_Result  :: core.Outline_Result
Outline_Sort    :: core.Outline_Sort
outline_table   :: core.outline_table
Grid_Cell_Proc  :: core.Grid_Cell_Proc
Grid_Label_Proc :: core.Grid_Label_Proc
Grid_Options    :: core.Grid_Options
Grid_Result     :: core.Grid_Result
grid_view       :: core.grid_view

// Calendar and the time field.
Calendar_State    :: core.Calendar_State
Calendar_Options  :: core.Calendar_Options
Calendar_Result   :: core.Calendar_Result
calendar          :: core.calendar
Time_Input_Options :: core.Time_Input_Options
Time_Input_Result  :: core.Time_Input_Result
time_input         :: core.time_input

// Colour well and date field.
Color_Well_State   :: core.Color_Well_State
Color_Well_Options :: core.Color_Well_Options
Color_Well_Result  :: core.Color_Well_Result
color_well         :: core.color_well
Date_Input_State   :: core.Date_Input_State
Date_Input_Options :: core.Date_Input_Options
Date_Input_Result  :: core.Date_Input_Result
date_input         :: core.date_input

// Styled text area with markdown shorthand.
Rich_Style            :: core.Rich_Style
Rich_Edit_Options     :: core.Rich_Edit_Options
Rich_Edit_Result      :: core.Rich_Edit_Result
rich_edit             :: core.rich_edit
rich_edit_toggle      :: core.rich_edit_toggle

// Accessibility inspection.
A11y_Role      :: core.A11y_Role
A11y_Entry     :: core.A11y_Entry
A11y_Tree      :: core.A11y_Tree
a11y_collect     :: core.a11y_collect
a11y_annotate    :: core.a11y_annotate
a11y_annotate_id :: core.a11y_annotate_id
a11y_annotate_range       :: core.a11y_annotate_range
a11y_annotate_range_id    :: core.a11y_annotate_range_id
a11y_annotate_description    :: core.a11y_annotate_description
a11y_annotate_description_id :: core.a11y_annotate_description_id
a11y_request_range_value     :: core.a11y_request_range_value
a11y_take_range_value        :: core.a11y_take_range_value
a11y_annotate_grid        :: core.a11y_annotate_grid
a11y_annotate_grid_id  :: core.a11y_annotate_grid_id
a11y_announce    :: core.a11y_announce
a11y_role_name   :: core.a11y_role_name

// Grid layout and the sectioned sidebar.
Grid_Track           :: core.Grid_Track
Grid_Item            :: core.Grid_Item
Grid_Layout_Options  :: core.Grid_Layout_Options
Grid_Layout_Result   :: core.Grid_Layout_Result
grid_layout          :: core.grid_layout
Sidebar_Item         :: core.Sidebar_Item
Sidebar_Section      :: core.Sidebar_Section
Sidebar_State        :: core.Sidebar_State
Sidebar_Options      :: core.Sidebar_Options
Sidebar_Result       :: core.Sidebar_Result
sidebar              :: core.sidebar

// Rename-in-place text.
Editable_Options :: core.Editable_Options
Editable_Result  :: core.Editable_Result
editable_text    :: core.editable_text

// Rich text parts, measurement, and common key codes.
Rich_Part              :: core.Rich_Part
rich_text_measure_part :: core.rich_text_measure_part
VK_RETURN              :: core.VK_RETURN
VK_ESCAPE              :: core.VK_ESCAPE
