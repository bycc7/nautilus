package odui_core

import "base:runtime"
import "core:mem/virtual"
import "core:sync"

import odui_base "odui:base"
import odui_shape "odui:text/shape"

// §2.3 frozen type definitions. This file is the single source of truth; the
// spec keeps only invariants. Anything added here must be reflected in odui.md
// §2.3 as a spec change (§9).

MAX_WINDOWS  :: 64
MAX_STACK    :: 64
// MAX_FLOATING bounds the frame's floating roots (popups, hosted views, and
// one per draw_* primitive). At the cap push_box drops the box and sets
// arena_overflowed, and nothing renders or logs the loss: size it to spare
// the busiest page (Styling needs ~426).
MAX_FLOATING :: 1024
MAX_BATCHES  :: 64

Box_ID :: odui_base.Box_ID

Axis2 :: enum u8 { Horizontal = 0, Vertical = 1 }

// §3.1.8 (M8): alignment. Start is the zero value, so every existing UI is
// unchanged; Space_Between is main-axis only (treated as Start elsewhere).
Align :: enum u8 { Start = 0, Center, End, Space_Between }

// §12 (M9): vector shapes drawn by a Box (line / ring), image fit modes, text
// overflow and cursor shapes. Every zero value means "old behaviour".
Shape_Kind :: enum u8 { None = 0, Line, Ring, Polyline, Band }
Image_Fit :: enum u8 { None = 0, Contain, Cover, Stretch }
Text_Overflow :: enum u8 { Clip = 0, Ellipsis }
Cursor_Shape :: enum u8 {
	Default = 0,
	Text,
	Pointer,
	Resize_EW,
	Resize_NS,
	Resize_All,
	Crosshair,
	Busy,
	Not_Allowed,
	Resize_Column,
	Resize_Row,
	Resize_E,
	Copy,
	Alias,
	Context_Menu,
	Vertical_Text,
	None,
}
Texture_Format :: enum u8 { RGBA8 = 0, Gray16 } // hook payload: premultiplied-linear bytes

Float_Anchor :: enum u8 {
	Parent_Top_Left,
	Parent_Top_Right,
	Parent_Bottom_Right,
	Parent_Bottom_Left,
	Window_Absolute,
	// §3.4 (M8): anchored to Box.anchor_rect (or the parent rect when unset),
	// with auto-flip and window-edge clamping.
	Rect_Below,
	Rect_Above,
	Rect_Right,
	Rect_Left,
	// Horizontally centered on the anchor, above it by float_offset[1],
	// flipping below where there is more room (MyGo's tooltip placement:
	// SideTop + Center). Unlike Rect_Above, x tracks the anchor's center, and
	// the box is sized and kept FLOATING_EDGE_MARGIN inside the window edges.
	Rect_Above_Centered,
	Window_Centered,
	// Horizontally centered on the window, its bottom edge held
	// `float_offset[1]` DIP above the window's bottom (MyGo's toast viewport).
	Window_Bottom_Centered,
}

Size_Kind :: enum u8 { Fixed, Text_Content, Children_Sum, Grow }

Size_Spec :: struct {
	kind:       Size_Kind,
	value:      f32, // Fixed: DIP; Grow: weight (default 1.0)
	min_dip:    f32,
	max_dip:    f32, // 0 = no cap
	strictness: f32, // [0..1], resistance to shrinking
}

Box_Flag :: enum u16 {
	Clickable,
	Scrollable,
	Clip,
	Draw_Bg,
	Draw_Border,
	Draw_Shadow,
	Draw_Text,
	Wrap_Text,
	Align_Baseline,
	Floating,
	Drag_Window,
	Max_Button,
	External_RGBA,
	External_Gray16,
	Focusable,
	Disabled,
	Tree_Row,
	// Marks a subtree that keeps left-to-right composition even under an
	// RTL context (an address field, a code sample, a data grid's columns).
	LTR_Island,
	// This widget already mirrored itself; a page-level tree walk stops here.
	RTL_Mirrored,
	// Set by push_box when a non-zero local transform was supplied (or by the
	// caller explicitly). Untouched boxes leave it clear, so their CPU data and
	// rendered output are unchanged from the pre-transform build.
	Transform_3D,
	// §4.4 layout (FLIP): while a window-wide layout clock runs
	// (animate_layout), this box eases from its previous frame rect to the new
	// rect. Descendants inherit the parent world, so they never animate alone.
	Layout_Animate,
	// Opt-in single-line optical vertical centering (like CSS text-box-trim:
	// cap alphabetic). Shifts a single-line box's text baseline upward by the
	// face's excess top internal leading ((ascent - cap_height - descent) * 0.5,
	// clamped >= 0), so labels paired with icons, checkboxes, radios, toggles,
	// or close buttons share the same optical vertical center across fonts,
	// sizes, and DPI scales. Ignored for multiline text and faces without
	// cap_height metrics (e.g. stb/synthetic).
	Text_Optical_Center,
	// Clicking a Keep_Focus box (e.g. a formatting toolbar button) invokes it
	// without changing win.focus_id, so an active editor keeps focus and caret.
	Keep_Focus,
	// When the focused hit entry carries Accepts_Tab, route_input leaves
	// Tab/Shift+Tab in key_chords for the widget instead of moving focus.
	Accepts_Tab,
	// Canvas content (draw_* prims, glass panes, hosted draw_from views):
	// paints interleaved in tree order and inherits the parent's clip.
	// Set only by the canvas helpers in draw.odin, never inferred from the
	// float anchor (slider thumbs, chart hover overlays and color-well
	// pieces share .Parent_Top_Left but keep the top floating pass).
	Canvas_Content,
}
Box_Flags :: distinct bit_set[Box_Flag; u32]

// Auto_Margin distributes leftover main/cross space to the named edge(s) before
// justify runs (CSS margin:auto). Per-edge margins are physical px in Box.
Margin_Side :: enum u8 { Left, Top, Right, Bottom }
Auto_Margin :: distinct bit_set[Margin_Side; u8]

// Font_Feature toggles OpenType behavior for a text run. Ligatures and kerning
// are on by default; the flags turn them off individually.
Font_Feature :: enum u8 { No_Ligatures, No_Kerning, Tabular_Numbers, Slashed_Zero }
Font_Features :: distinct bit_set[Font_Feature; u8]

// §2.3: fixed 64 focus-context slots, first 9 framework-owned.
Key_Ctx_Kind :: enum u8 {
	Workspace = 0,
	Dock_Pane,
	Sidebar,
	Text_Input,
	Code_Editor,
	Modal_Dialog,
	Image_Viewport,
	MPR_Viewport,
	Virtual_List,
	User_0, User_1, User_2, User_3, User_4, User_5, User_6, User_7,
	User_8, User_9, User_10, User_11, User_12, User_13, User_14, User_15,
	User_16, User_17, User_18, User_19, User_20, User_21, User_22, User_23,
	User_24, User_25, User_26, User_27, User_28, User_29, User_30, User_31,
	User_32, User_33, User_34, User_35, User_36, User_37, User_38, User_39,
	User_40, User_41, User_42, User_43, User_44, User_45, User_46, User_47,
	User_48, User_49, User_50, User_51, User_52, User_53, User_54,
}
Key_Ctx_Bits :: distinct bit_set[Key_Ctx_Kind; u64]
#assert(len(Key_Ctx_Kind) == 64)

Mouse_Button :: odui_base.Mouse_Button
Key_Mod :: odui_base.Key_Mod
Key_Mods :: odui_base.Key_Mods
Key_Chord :: odui_base.Key_Chord
Mouse_Button_Event :: odui_base.Mouse_Button_Event
Click_Result :: odui_base.Click_Result
Frame_Input_State :: odui_base.Frame_Input_State

// §2.3 file drops (bounded, see odui_base.Dropped_Files). Window owns the
// published copy; the platform pump only stages into its Window_State.
Dropped_Files :: odui_base.Dropped_Files
DROPPED_FILE_CAP :: odui_base.DROPPED_FILE_CAP
DROPPED_PATH_CAP :: odui_base.DROPPED_PATH_CAP

// Response is the unified per-widget interaction value returned by odui:ui
// controls and assembled on demand by response_of(). All coordinates are DIP.
Response :: struct {
	id:             Box_ID,
	rect_dip:       [4]f32, // previous frame's layout rect in DIP
	rect_quad_dip:  [4][2]f32, // TL,TR,BR,BL after the previous world matrix, DIP
	pointer_local_dip: [2]f32, // pointer mapped into the previous local box space, DIP
	pointer_valid:  bool,
	clicked:        bool,   // primary (left) click (single or double)
	double_clicked: bool,   // primary (left) double click
	right_clicked:  bool,   // secondary (right) click
	hovered:        bool,
	pressed:        bool,
	focused:        bool,
	changed:        bool,   // set by value-mutating controls on change
	submitted:      bool,   // focused single-line text input accepted Enter
}

Action :: distinct u32

Keymap_Binding :: struct {
	chord:       Key_Chord,
	req_bits:    Key_Ctx_Bits,
	forbid_bits: Key_Ctx_Bits,
	action:      Action,
}

Action_Sink :: struct {
	proc_ptr:  proc(cx: ^Context, user_data: rawptr, action: Action) -> bool,
	user_data: rawptr,
}

Box_Style :: struct {
	bg_color:      [4]f32, // straight linear RGBA
	bg_color_end:  [4]f32, // alpha < 0 = solid, no gradient
	// bg_angle is the gradient's direction in the same degrees as mygo's
	// LinearGradient.Angle: clockwise from up, so 90 runs left to right and
	// 135 runs from the top-left corner to the bottom-right. The renderer
	// samples the four corners of that true linear gradient; 0 keeps the
	// legacy corner emission, byte for byte.
	bg_angle:      f32,
	text_color:    [4]f32,
	// M6 text_input decorations (straight linear; alpha 0 disables).
	selection_color: [4]f32,
	underline_color: [4]f32,
	underline_wave: bool,
	underline_thickness_dip: f32,
	underline_offset_dip: f32,
	text_background_color: [4]f32,
	border_color:  [4]f32,
	corner_radii:  [4]f32, // DIP
	border_width:  f32,    // DIP, drawn inward
	shadow_sigma:  f32,    // DIP
	shadow_color:  [4]f32, // zero alpha = use bg_color as the shadow colour
	shadow_offset_dip: [2]f32, // DIP, applied after sigma
	shadow_spread_dip: f32, // DIP, expands the shadow primitive beyond the box
	snap_text_baseline: bool, // glyph baselines round to whole physical px
	font_id:       u16,
	font_size_dip: f32,
	// line_height is a line's layout box as a multiple of the font size, e.g.
	// Markdown's 1.5 rhythm. 0 inherits the parent box's value and, with none,
	// keeps the face's own ascent+descent+leading.
	line_height:   f32,
	// S2 face selection. font_family "" is the platform system UI; 0 weight
	// means body 400; 0 optical means by-size (Text below 20 px, Display above).
	font_family:   string,
	font_weight:   u16,
	font_optical:  u16,
	font_italic:   bool,
	letter_spacing_dip: f32,      // added after every glyph advance
	font_features:      Font_Features,
}

Handle :: struct($T: typeid) {
	index:      u32,
	generation: u32,
}

Slot_Header :: struct {
	generation:     u32,
	alive:          bool,
	observers_mask: u64,
}

Type_Bucket :: struct {
	elem_type:   typeid,
	slot_stride: int,
	payload_off: int,
	arena:       virtual.Arena,
	slot_count:  u32,
	free_head:   u32,
}

Entity_Registry :: struct {
	buckets: map[typeid]^Type_Bucket,
}

Cached_Box_State :: struct {
	key:           Box_ID, // 0 = empty, 1 = tombstone, >= 3 valid
	last_frame:    u64,
	// §2.6/§21: `previous build frame + 1` (0 = never built), snapshotted by
	// push_box before cache_get refreshes `last_frame`, so a widget can tell a
	// fresh birth from a rebuild or a continuing presence (toast announce-once)
	// even though every box now touches the cache at push.
	prev_built:    u64,
	prev_rect:     [4]f32,
	scroll_offset: [2]f32,
	target_scroll: [2]f32,
	// §4 (M8): published by Pass 4 for the scroll axis; the wheel clamps
	// against it, so a container can never be left overscrolled.
	scroll_max:    [2]f32,
	scroll_axis:   u8,
	scroll_fade:   f32, // scrollbar visibility 0..1
	scroll_viewport: f32, // inner extent on the scroll axis (Pass 4)
	reveal_ack:    Box_ID, // focus already revealed by this container
	popup_seen:    bool,   // §5 (M8): popup opened in an earlier frame
	saved_focus:   Box_ID, // focus to restore when the popup closes
	hover_since_ns: i64,   // §5: tooltip hover latch (0 = not hovered)
	row_cursor:    int,    // §5: highlighted menu/list row (-1 = none)
	submenu_anchor: Box_ID, // §5: child menu row anchor (0 = none)
	submenu_popup:  Box_ID, // §5: currently open child popup (0 = none)
	scrollbar_track: [4]f32, // physical px, published by Pass 4
	scrollbar_grab:  [4]f32,
	hot_t:         f32,
	active_t:      f32,
	// Press-and-hold repeat latch (compact stepper arrows): the frame clock at
	// which the current hold began (0 = not held) and the steps already
	// emitted, so a hold steps once at press and repeats on MyGo's cadence.
	hold_start_ns: i64,
	hold_steps:    i32,
	custom_f32:    [2]f32,
	content_h:     f32, // px: last natural height of a disclosure body
	toolbar:       ^Toolbar_State, // toolbar state bound at toolbar_begin
	// Toast life (status.odin): the frame clock at which the toast closes, the
	// message hash that deadline belongs to (a changed message re-shows the
	// toast), and the frame clock of the last adjustment, which is how the
	// pointer resting on the card freezes the deadline.
	toast_until_ns:  i64,
	toast_msg_hash:  u64,
	toast_last_ns:   i64,
	edit_cursor:   int,
	edit_anchor:   int,
	edit_dragging: bool, // M7: pointer is extending the text selection
	// §4.4 layout (FLIP): the rect frozen when the current window-wide layout
	// clock began, and the clock generation it belongs to. A newer generation
	// (or an idle clock) ignores the snapshot.
	flip_rect:     [4]f32,
	flip_gen:      u32,
	// Previous frame's composed transform and its inverse, for hit/caret
	// mapping during the current build. Identity leaves valid=false.
	prev_world:       Mat4,
	prev_inv_world:   Mat4,
	prev_world_valid: bool,
}

Box_Cache_Table :: struct {
	// Split arrays: probes touch only `keys` (8 B/slot), so a random lookup
	// costs one cache line instead of dragging the 100 B state entry along.
	keys:         []u64,
	// Heap-stable per-slot allocations. State pointers are handed out as
	// Box.state and widget locals and stay live across rehashes, so entries
	// must never move: rehash copies pointers only. Probes still touch only
	// `keys` (8 B/slot); following the pointer happens once per cache_get,
	// the same shape every caller already has through b.state.
	entries:      []^Cached_Box_State,
	mask:         u64,
	live:         u32,
	tombstones:   u32,
	// incremental sweep cursor (§2.6)
	sweep_cursor: int,
	allocator:    runtime.Allocator,
}

Hit_Kind :: enum u8 {
	Box = 0,      // a real box
	Scroll_Thumb, // synthetic: the scrollbar thumb of `scroll_id`
	Scroll_Track, // synthetic: the scrollbar track of `scroll_id`
}

Hit_Entry :: struct {
	id:    Box_ID,
	rect:  [4]f32, // unclipped layout rect
	hit_rect: [4]f32, // screen AABB (identity/untransformed fast path)
	clip_rect: [4]f32, // layout-space ancestor clip
	inv_world: Mat4, // screen -> layout, zero for identity
	exact: bool, // true = use inverse/clip; false = use hit_rect
	seq:   u32,    // Scene recording order; highest seq wins
	flags: Box_Flags,
	// §3.3 (M8): nearest .Scrollable ancestor-or-self (the box itself when it
	// scrolls). Floating roots do not inherit from their underlay.
	scroll_id: Box_ID,
	// §14 (M11): nearest drop-target ancestor-or-self. A clickable child can
	// win the hit test while the release still belongs to its target container.
	drop_id:   Box_ID,
	kind:      Hit_Kind,
	// Nesting level of a .Tree_Row (0 at the top), so key routing can find the
	// parent of the focused row.
	tree_depth: u8,
}

Hit_Tree_Snapshot :: struct {
	items: [dynamic]Hit_Entry,
	// §3.4 overflow: entries arrive in increasing seq (draw order), so keeping
	// the last `cap` of them keeps the highest seq without a per-insert scan.
	head:    u32,
	wrapped: bool,
}

MPSC_Wake_Task :: struct {
	proc_ptr:  proc(app: ^App, user_data: rawptr),
	user_data: rawptr,
}

// §2.3 uses a fixed 4096-entry ring under a mutex; the platform layer owns the
// concrete implementation, so core only needs the shape for its field.
MPSC_Wake_Queue :: struct {
	mu:            sync.Mutex,
	ring:          [4096]MPSC_Wake_Task,
	head, tail:    u32,
	count:         u32,
	dropped_count: u64,
	wake_event:    rawptr,
}

Prim_Kind :: enum u16 {
	Solid_Or_Gradient = 0,
	Shadow            = 1,
	Glyph_R8          = 2,
	Atlas_RGBA        = 3,
	External_RGBA     = 4,
	External_Gray16   = 5,
	Line              = 6, // §12 (M9): capsule, endpoints in uv_rect (local px)
	Ring              = 7, // ring/arc: centre uv.xy, radius param1, angles radii.xy
	// §4 Backdrop_Blur: blurred previous presented frame under a rounded tint.
	// param0 = blur radius (physical px), param1 = progressive-edge strength
	// (0..1); the tint lives in color_tl/tr/br/bl and corner_radii in radii.
	Backdrop_Blur     = 8,
}

// UI_Primitive.flags bits when kind == .Backdrop_Blur (zero = legacy tint).
BACKDROP_FLAG_GLASS_LENS :: u16(1 << 0) // border_width = bezel_px, shadow_sigma = rim_strength
BACKDROP_FLAG_GROUP      :: u16(1 << 1) // border_color = {pane_w_px, gap_px, merge_px, count}
BACKDROP_FLAG_MASK_Y     :: u16(1 << 2) // uv_rect = {start_y, end_y, 0, 0}
BACKDROP_FLAG_HARD_EDGE  :: u16(1 << 3) // sRGB content saturation 1.25 + offset 0.03

// §4.1: 128-byte primitive, 64-byte aligned.
UI_Primitive :: struct #align(64) {
	rect:          [4]f32,
	clip_rect:     [4]f32,
	uv_rect:       [4]f32,
	corner_radii:  [4]f32,
	color_tl:      [4]f16,
	color_tr:      [4]f16,
	color_br:      [4]f16,
	color_bl:      [4]f16,
	border_color:  [4]f16,
	border_width:  f32,
	shadow_sigma:  f32,
	kind:          Prim_Kind,
	texture_slot:  u16,
	flags:         u16,
	_pad:          u16,
	param0:        f32,
	param1:        f32,
}
#assert(size_of(UI_Primitive) == 128)
#assert(align_of(UI_Primitive) == 64)

Draw_Batch :: struct {
	instance_offset: u32,
	instance_count:  u32,
	external_srvs:   [6]rawptr,
	ext_srv_count:   u16,
}

// §3.2/§4.4 exact clipping: the most edges a convex clip region may have.
// Sixteen half-planes cover a chain of up to sixteen nested rotated clips (a
// 16-gon is the runtime-representable worst case); a wider intersection falls
// back to its conservative screen AABB.
MAX_CLIP_PLANES :: 16

// Clip_Poly is one primitive's exact screen-space clip region as a convex
// intersection of half-planes, parallel to Scene.primitives. `count` of 0
// means "no exact data": the fragment stage uses the legacy
// UI_Primitive.clip_rect test, which is byte-identical to the pre-exact-clip
// build for identity scenes and the conservative path on backends without
// exact-clip support. Each active plane keeps pixel p when
//
//	planes[i].x * p.x + planes[i].y * p.y + planes[i].z >= 0
//
// The 16-byte header (count + pad) followed by one 16-byte row per plane is
// the frozen GPU layout: 16 + 16 * MAX_CLIP_PLANES = 272 B.
Clip_Poly :: struct #align(16) {
	count:  u32,
	_pad:   [3]f32,
	planes: [MAX_CLIP_PLANES][4]f32,
}
#assert(size_of(Clip_Poly) == 272)
#assert(align_of(Clip_Poly) == 16)

Scene :: struct {
	primitives:  []UI_Primitive,
	prim_count:  int,
	// transforms is parallel to primitives: entry i is the world matrix for
	// primitive i. It is allocated from the same frame arena, one Mat4 per
	// primitive (including glyphs, lines, rings and backdrops). Entry 0/identity
	// means the primitive is untouched. The GPU reads 16 floats per instance
	// from a second per-frame buffer.
	transforms:  []Mat4,
	// clip_polys is parallel to primitives as well: entry i is the exact
	// screen-space clip built from every .Clip ancestor-or-self of the box that
	// emitted primitive i (plus a .Cover image's pre-fit viewport). count == 0
	// keeps the legacy clip_rect path. The GPU reads 272 bytes per instance
	// from a third per-frame buffer (Metal).
	// Only non-legacy entries are written by push_prim; the arena hands out
	// zeroed space and `clip_written` is the high-water mark re-zeroed on a
	// mid-scene flush, so an identity scene pays no per-primitive copy.
	clip_polys:   []Clip_Poly,
	clip_written: int,
	batches:     [MAX_BATCHES]Draw_Batch,
	batch_count: int,
}

Render_Backend :: struct {
	user_data:      rawptr,
	flush_batches:  proc(user_data: rawptr, win: ^Window),
	prepare_glyphs: proc(user_data: rawptr, run: ^odui_shape.Shaped_Run, size_q: u16) -> bool,
	// glyph_snap reports how the renderer wants a glyph's pen to be snapped:
	// false (or nil) = whole pixels, the boxy stb path the goldens froze; true =
	// quarter pixels, which pairs with a subpixel-phase atlas (§19, native text).
	// Read once per text pass, never per glyph.
	glyph_snap:     proc(user_data: rawptr) -> bool,
	// glyph_uv returns the atlas UV rect and slice for one shaped glyph; called
	// after prepare_glyphs guaranteed residency (§5.3 step 3).
	glyph_uv:       proc(user_data: rawptr, font_id: u16, glyph: u32, size_q: u16) -> (uv: [4]f32, slice: u8, ok: bool),
	// prepare_icon makes one built-in symbol resident in the same atlas (§7 M8);
	// nil on headless backends, which then skip icons.
	prepare_icon:   proc(user_data: rawptr, icon: Icon, size_px: f32) -> (uv: [4]f32, slice: u8, ok: bool),
	// §12 (M9): host textures for Image handles (premultiplied-linear RGBA8 or
	// Gray16); nil on headless backends, where image_create then returns none.
	create_texture:  proc(user_data: rawptr, w, h: int, pixels: []u8, format: Texture_Format) -> rawptr,
	update_texture:  proc(user_data: rawptr, tex: rawptr, w, h: int, pixels: []u8, format: Texture_Format) -> bool,
	destroy_texture: proc(user_data: rawptr, tex: rawptr),
	// backdrop_blur_supported reports whether draw_backdrop_blur gets a real
	// blurred backdrop. nil/false makes it fall back to a translucent tint, so
	// an unsupported backend never paints an opaque or black surface.
	backdrop_blur_supported: proc(user_data: rawptr) -> bool,
	// exact_clip_supported reports whether the backend's fragment stage can
	// apply Scene.clip_polys half-planes. nil/false keeps every transformed
	// clip chain on the legacy conservative screen AABB, so a backend whose
	// shader predates exact clipping never silently changes behavior.
	exact_clip_supported: proc(user_data: rawptr) -> bool,
}

Shaped_Glyph :: odui_shape.Shaped_Glyph
Shaped_Run :: odui_shape.Shaped_Run
Line_Span :: odui_shape.Line_Span
Shaped_Text :: odui_shape.Shaped_Text

// Text_Span colors a byte range of a text leaf (§4.1). `offset` is a byte
// offset into the box's text; spans must be sorted and non-overlapping.
Text_Span :: struct {
	offset: int,
	len:    int,
	color:  [4]f32,
}

Box :: struct {
	first, last, next, prev, parent: ^Box,
	id:            Box_ID,
	flags:         Box_Flags,
	size_spec:     [2]Size_Spec,
	padding:       [4]f32, // physical px, quantized
	margin:        [4]f32, // physical px: left, top, right, bottom
	auto_margin:   Auto_Margin, // edges that absorb free space
	reverse:       bool, // main axis lays children last-to-first
	wrap:          bool, // main axis wraps overflow children onto cross-axis lines
	translate:     [2]f32, // physical px post-layout visual offset
	gap:           f32,
	layout_axis:   Axis2,
	scrollbar:        bool, // .Scrollable only: overlay scrollbar (§4)
	scrollbar_insets: [4]f32, // physical px: left, top, right, bottom
	scroll_instant:   bool, // .Scrollable: jump instead of easing (smooth = false)
	icon:          Icon, // §7 (M8): a built-in symbol, centred in the inner rect
	// §12 (M9): vector shape (px, local to the box), image sub-rect, fit, overflow.
	shape:         Shape_Kind,
	shape_a:       [2]f32, // Line: start; Ring: centre
	shape_b:       [2]f32, // Line: end
	shape_c:       [2]f32, // Ring: [0] = radius
	shape_r:       f32,       // half stroke width
	shape_t:       [2]f32,    // Ring: start/end angle (rad); equal = full circle
	shape_pts:     [][2]f32,  // Polyline: frame-arena slice of box-local px points
	shape_pts2:    [][2]f32,  // Band: the lower edge, paired index by index with shape_pts
	uv_rect:       [4]f32, // image sub-rect (0,0,0,0 = whole texture)
	image_fit:     Image_Fit,
	text_overflow: Text_Overflow,
	max_lines:     int,   // 0 = unlimited; >0 caps wrapped line count
	justify:       Align, // main-axis distribution of children
	align:         Align, // cross-axis placement of children
	text_align:    Align, // this box's own text, per line
	text_valign:   Align, // this box's own text block
	style:         Box_Style,
	text:          string,
	text_spans:    []Text_Span, // sorted, non-overlapping byte ranges
	// M6 text_input decorations, byte ranges into `text`; an empty range has
	// end <= start. Selection draws behind glyphs, underline under the baseline,
	// and strike through the glyphs.
	text_sel:       [2]int,
	text_underline: [2]int,
	text_strike:    [2]int,
	text_caret:       int,  // byte offset into text
	text_caret_valid: bool,
	text_edit:       bool, // an editable text field (hover asks for the I-beam)
	cursor:         Cursor_Shape, // hover-only override; Default uses widget semantics
	shaped:        ^Shaped_Text,
	key_ctx_bits:  Key_Ctx_Bits,
	action_sink:   Action_Sink,
	ext_srv:       rawptr,
	ext_params:    [2]f32, // shader params: Gray16 window width/centre (§4.1)
	ext_size:      [2]f32, // external texture pixel size (image fit math)
	// §12 (M9)/§3.2: a .Cover image draws larger than its box and relies on
	// clip_rect to crop back to the viewport. Cover leaves `.Clip` unset, so
	// exact clipping must carry that viewport separately: place_pass stores the
	// pre-fit box rect here and box_clip_poly intersects it as an extra quad
	// transformed by this box's world. cover_clip_valid resets every layout
	// pass and is false for every other box, so identity scenes are untouched.
	cover_clip_rect:  [4]f32,
	cover_clip_valid: bool,

	// Backdrop_Blur (zero on every other box): sample the previously presented
	// frame under this box, blur it by `backdrop_radius` physical px and apply
	// the tint in background. `backdrop_progressive` (0..1) strengthens the
	// blur toward the box's edges. `backdrop_blur` is the kind marker because a
	// zero radius is a legal unblurred backdrop.
	backdrop_blur:        bool,
	backdrop_radius:      f32,
	backdrop_progressive: f32,
	// mygo glassTone parameters (low, high, curve, saturation). All zero
	// keeps the legacy tint-over composite; any nonzero switches the
	// Backdrop_Blur shader to the tone curve.
	backdrop_tone:        [4]f32,
	// Liquid Glass extensions (zero = legacy Backdrop_Blur):
	backdrop_glass_bezel:  f32,    // physical px; >0 enables squircle refraction
	backdrop_glass_rim:    f32,    // rim light strength (e.g. 0.35 + 0.18*hover)
	backdrop_mask_y:       [2]f32, // {start, end} vertical progressive blur mask
	backdrop_hard_edge:    bool,   // MyGo ScrollEdge{Hard: true} saturation+offset
	backdrop_group_pane_w: f32,    // physical px width of each uniform pane
	backdrop_group_gap:    f32,    // physical px gap between panes
	backdrop_group_merge:  f32,    // physical px smin merge radius
	backdrop_group_count:  u8,     // >0 enables merged glass-group SDF

	z_layer:       u16,
	float_anchor:  Float_Anchor,
	float_offset:  [2]f32,
	anchor_rect:   [4]f32, // §3.4 (M8): Rect_* placement base, physical px
	anchor_set:    bool,
	// Inline floating children (Parent_* anchors: draw_* canvases) linked in
	// push order per parent; record_scene emits them at the parent's tree
	// position instead of in the top floating pass.
	float_first:   ^Box,
	float_last:    ^Box,
	float_next:    ^Box,
	seq:           u32, // build push order within the frame (emit interleave)

	// §14 (M11): drag source / drop target.
	draggable:     bool,
	drag_type:     u64,
	drag_data:     rawptr,
	drag_label:    string,
	drop_target:   bool,
	drop_mask:     u64,

	calc_size:     [2]f32,
	rect:          [4]f32,
	clip_rect:     [4]f32,
	bg_luminance:  f32,
	state:         ^Cached_Box_State,

	// build-time bookkeeping
	child_count:   int, // sibling count, used by Children_Sum and gap math

	// tree_depth is the nesting level a tree_node row was built at (0 at the
	// top). Key routing reads it to enter a branch's first child and to return
	// to the parent without the caller handing the widget its row list.
	tree_depth:    u8,

	// §8 T4.4: the #caller_location that created this box (source-line inspect).
	loc:           runtime.Source_Code_Location,

	// Per-box 3D/affine transform. `transform` is local to this box and lives in
	// physical px (its translation column was converted from DIP in push_box);
	// `transform_origin` is the pivot offset from the box's top-left, also
	// physical px. `world` is the composed parent * local matrix filled by
	// layout; every primitive emitted by this box records it. A zero matrix
	// means unset/identity. `scope_delta` is the composition of with_transform
	// scopes opened since this box's parent was pushed (zero = none).
	transform:        Mat4,
	transform_origin: [2]f32,
	world:            Mat4,
	world_transformed: bool, // cached !mat4_is_identity(world) for hot emit paths
	// scope_delta is composed at push time from the with_transform scopes
	// opened since the parent box was pushed; scope_marker is the id of the
	// innermost active scope when this box was pushed (0 = none).
	scope_delta:      Mat4,
	scope_marker:     u32,
}

// is_canvas_content reports whether a floating box is canvas content
// (draw_* prims, glass panes): it paints interleaved in tree order and
// inherits the parent's clip. Every other floating root is an overlay and
// paints in the top pass.
is_canvas_content :: proc(b: ^Box) -> bool {
	return b != nil && .Canvas_Content in b.flags
}

// Box_Probe is the §8 T4.4 inspector's box-model snapshot of the box under the
// pointer (computed after layout, read by the next frame's inspector panel).
Box_Probe :: struct {
	found:     bool,
	id:        Box_ID,
	rect:      [4]f32,
	calc_size: [2]f32,
	padding:   [4]f32,
	gap:       f32,
	size_kind: [2]Size_Kind,
	loc_file:  string,
	loc_line:  int,
}

Window :: struct {
	win_idx:            u8,
	native_handle:      rawptr,
	gpu_win:            rawptr,
	backend:            ^Render_Backend,
	dpi_scale:          f32,
	physical_size:      [2]i32,
	frame_index:        u64,
	now_ns:             i64,  // frame-start wall clock (or App.now_ns)
	wake_at_ns:         i64,  // 0 = none; earliest requested render (§11)
	caret_blink_ns:     i64, // last key/click reset for caret blink phase
	using_wall_clock:   bool, // true when App.now_ns == 0; wake checks live wall clock
	anim_k:             f32,
	scroll_k:           f32,
	fade_k:             f32,
	// §4.4 layout (FLIP) clock. layout_anim_start_ns == 0 means idle; a
	// non-zero start with layout_anim_duration_s > 0 runs the window-wide
	// layout animation. layout_anim_gen invalidates per-box rect snapshots
	// whenever a new clock starts (or motion is cancelled).
	layout_anim_start_ns: i64,
	layout_anim_duration_s: f32,
	layout_anim_gen:     u32,
	// §4.3 ClearType: the root box painted a fully opaque background this
	// frame, so every glyph sits on a known background (the reference painter's
	// root `covered()` rule). Reset each frame before the build pass.
	root_opaque_bg:     bool,
	frame_arena:        virtual.Arena,
	frame_guard:        odui_base.Frame_Guard,
	arena_overflowed:   bool,
	prev_prim_peak:     int,
	prev_box_peak:      int,
	need_grow_hit_tree: bool,
	need_grow_obs_list: bool,
	obs_overflow:       [dynamic]^Slot_Header, // slots observed while the main list was full
	observed_slots:     [dynamic]^Slot_Header,
	pending_input:      Frame_Input_State,
	box_cache:          Box_Cache_Table,
	hit_tree:           Hit_Tree_Snapshot,
	scene:              Scene,
	// scene_has_transforms lets record_scene skip the parallel exact-clip
	// allocation/copy entirely for a flat tree (the common golden path).
	scene_has_transforms: bool,
	hot_id:             Box_ID,
	pointer_capture:    Box_ID,
	// §14 (M11): the drag gesture (see drag.odin).
	drag:               Drag_State,
	// §8 T4.4 inspector state (probe runs after layout; panel reads next frame).
	inspector_enabled:  bool,
	insp_probe:         Box_Probe,
	insp_mouse_pos:     [2]f32,
	insp_hover_rect:    [4]f32,
	insp_hover_valid:   bool,
	insp_dirty_valid:   bool,
	insp_dirty_rect:    [4]f32,
	focus_id:           Box_ID,
	focus_via_keyboard: bool, // Tab moved focus (focus ring shows; mouse clicks do not)
	cursor:            Cursor_Shape, // §12 (M9): requested this frame, applied by the host
	focus_ctx_bits:     Key_Ctx_Bits,
	// M7: optional OS clipboard bridge set by the platform demo. `get` must
	// allocate with the supplied allocator (the core deletes the result); `set`
	// must copy synchronously because the slice may live in the frame arena.
	clipboard_get:      proc(user_data: rawptr, allocator: runtime.Allocator) -> string,
	clipboard_set:      proc(user_data: rawptr, text: string) -> bool,
	clipboard_data:     rawptr,
	// §6: the focused text field's caret in physical client pixels, published
	// during the build and consumed by the platform IME layer after the frame.
	ime_caret_px:       [2]i32,
	ime_caret_valid:    bool,
	tooltip_visible:    bool, // §5 (M8): a tooltip bubble was shown this frame
	input_scrolled:     bool, // wheel arrived this frame (tooltips hide on it)
	keep_vsync:         bool,
	root_data:          rawptr,
	root_view:          proc(cx: ^Context, root_data: rawptr),

	// bookkeeping not in §2.3's sketch but required by §2.1/§2.6/§3.3
	frame_peak:         uint,
	pending_resize:     bool,
	last_frame_start:   i64,
	press_id:           Box_ID, // press target, persists across frames (§3.3)
	modal_root_id:      Box_ID, // §3.3.5: floating modal root this frame
	modal_root_seq:     u32,
	press_button:       Mouse_Button,
	press_mods:         Key_Mods,
	thumb_owner:        Box_ID, // §4: scrollable whose thumb is being dragged
	thumb_anchor:       [2]f32, // pointer offset inside the thumb at press
	last_click_id:      Box_ID,
	last_click_frame:   u64,
	last_click_count:   u8,
	needs_redraw:       bool,
	tree_has_wrap:      bool, // any .Wrap_Text box this frame -> Pass 3 must run
	// §2.1.3: staging for input text that overflowed the platform inline buffer.
	// The platform layer appends here; render_window_frame spills it into the
	// frame arena at frame start (step 2), then clears it.
	long_text:        [dynamic]u8,

	// §2.3 file drops. The platform host publishes each frame's drop with
	// window_publish_dropped_files before render (paths copied into this
	// window-owned store); count is zero on frames without a drop, while
	// drag_over stays live for the duration of a drag. names always point at
	// paths here, never at platform/pasteboard memory.
	dropped_files:    Dropped_Files,

	// §8 T4.4 inspector: a copy of the last frame's primitives, owned by the
	// window (not the arena) so it survives the frame rewind.
	debug_prims:        [dynamic]UI_Primitive,
	debug_prim_count:   int,
	debug_prim_flushed: int, // prims submitted by mid-frame flushes this frame (§5.3.4)

	// Focused text field undo/redo ring (zero heap, thread-isolated per Window).
	field_undo:         Field_Undo,

	// §21 accessibility bridge. The platform host owns these:
	//   a11y_sync   is called once per frame at frame end, before the arena
	//               rewind (entry names/values are frame-lifetime slices);
	//   a11y_bridge is the host's opaque state, never touched by the core;
	//   a11y_invoke_req / a11y_focus_req are queued by a11y_request_invoke /
	//               a11y_request_focus and consumed at the next frame's input
	//               init, so an AT request always lands on a complete frame.
	a11y_sync:        proc(cx: ^Context),
	a11y_bridge:      rawptr,
	a11y_invoke_req:  Box_ID,
	a11y_focus_req:   Box_ID,
	// a11y_value_req is a screen reader's write into a text field, queued by
	// a11y_request_value and claimed once by the field during its build. A
	// request nobody claims is dropped at frame end (the target may be gone).
	a11y_value_req:   Box_ID,
	a11y_value_buf:   [A11Y_VALUE_CAP]u8,
	a11y_value_len:   int, // valid UTF-8, never splits a rune
	// a11y_range_req is a screen reader's numeric SetValue/Increment/Decrement
	// into a slider or rating, claimed once during the widget's build and
	// dropped at frame end if unclaimed.
	a11y_range_req:   Box_ID,
	a11y_range_val:   f32,
}

// Field_Undo is a zero-heap per-window snapshot ring for the currently focused
// text field (text_input / text_area). Resets automatically when focus changes.
FIELD_UNDO_DEPTH :: 16
FIELD_UNDO_CAP   :: 1024

Field_Undo_Snap :: struct {
	data:   [FIELD_UNDO_CAP]u8,
	len:    int,
	cursor: int,
	anchor: int,
}

Field_Undo :: struct {
	owner:  Box_ID,
	snaps:  [FIELD_UNDO_DEPTH]Field_Undo_Snap,
	count:  int,
	cursor: int,
}

// Tr_Hook is the optional application translator. odui passes the English
// literal it would have displayed, a caller-owned scratch buffer, and the
// application pointer; the hook writes its translation into buf and returns
// that slice. Returning `text` unchanged keeps English.
Tr_Hook :: #type proc(user: rawptr, text: string, buf: []u8) -> string

App :: struct {
	allocator:       runtime.Allocator,
	entities:        Entity_Registry,
	windows:         [MAX_WINDOWS]^Window,
	active_win_mask: u64,
	dirty_win_mask:  u64,
	backend:         Render_Backend,
	font_system:     rawptr,
	theme:           ^Theme,           // nil = DEFAULT_DARK (§11)
	now_ns:          i64,              // 0 = wall clock; tests inject time (§11)
	// Localization (§i18n): a nil hook keeps every built-in literal in English.
	// `locale` is a BCP-47 tag; "en-XA"/"ar-XB" select the pseudo transforms,
	// and any RTL locale turns the layout right-to-left.
	tr_hook:         Tr_Hook,
	tr_user:         rawptr,
	locale:          string,
	rtl:             bool,
	drawn_menus:     bool, // true forces in-window drawn menus instead of native OS popups
	keymaps:         [dynamic]Keymap_Binding,
	// §14 (M11): resolved shortcut actions go here; bindings are inert while it
	// is nil (the resolution runs before build, so action bubbling from the
	// focused chain — §3.5 — is not reachable from here).
	shortcut_handler: proc(cx: ^Context, action: Action) -> bool,
	wake_queue:      MPSC_Wake_Queue,
	running:         bool,
}

Id_Occ_Entry :: struct { key: u64, count: u32 }

// Id_Occ_Table is the §2.2 contract E occurrence counter, split so probing only
// touches the key array. `counts` is parallel to `keys`.
Id_Occ_Table :: struct {
	keys:   []u64,
	counts: []u32,
}

// Id_Base_Memo memoizes the last base hash of gen_box_id. A loop of N children
// calls gen_box_id N times with the same (seed, loc, label/salt); without this
// every iteration would redo four frozen hash_mix64 steps (§2.2 contract D).
// The label bytes are compared in full, so a hit is exactly the same input.
ID_MEMO_LABEL_CAP :: 40
Id_Base_Memo :: struct {
	valid:    bool,
	seed:     u64,
	file_ptr: u64,
	line_col: u64,
	salt:     uintptr,
	label_len: int,
	label:    [ID_MEMO_LABEL_CAP]u8,
	base:     u64,
}

Context :: struct {
	app:            ^App,
	win:            ^Window,
	dt:             f32,
	dpi_scale:      f32,
	root_box:       ^Box,
	floating_roots: [MAX_FLOATING]^Box,
	floating_count: int,
	next_seq:       u32,
	parent_stack:   [MAX_STACK]^Box,
	clip_stack:     [MAX_STACK][4]f32,
	id_seed_stack:  [MAX_STACK]u64,
	bg_lum_stack:   [MAX_STACK]f32,
	parent_depth:   int,
	input:          Frame_Input_State,
	id_occ:         Id_Occ_Table,
	id_memo:        Id_Base_Memo,
	id_occ_overflow: int,
	build_pass:     u8,
	state_dirty:    bool,
	popup_top_z:    u16, // §5 (M8): highest popup z opened this frame
	disabled_depth: int, // >0 inside a disabled scope; push_box adds .Disabled
	last_box_id:    Box_ID,

	// frame plumbing
	arena:          ^virtual.Arena,
	fs:             ^odui_shape.Font_System,
	theme:          ^Theme, // resolved at frame start; never nil (§11)
	prim_limit:     int,
	prim_overflow:  bool,

	// §21 accessibility: the collected tree scratch (filled by a11y_collect),
	// the per-frame annotation table (append-only, latest match wins), and the
	// live-region ring forwarded to the platform bridge.
	a11y:            A11y_Tree,
	a11y_live:       A11y_Live,
	a11y_annos:      [A11Y_ANNOTATION_CAP]A11y_Annotation,
	a11y_anno_count: int,

	// Localization/direction overrides. Empty/zero falls back to App, so a
	// host setting App.locale/App.rtl reaches every frame without frame.odin
	// copying them (and tests may set these directly).
	tr_hook: Tr_Hook,
	tr_user: rawptr,
	locale:      string,
	rtl:         bool,
	drawn_menus: bool, // true forces in-window drawn menus instead of native OS popups

	// Transform plumbing. `scope_mats` is the with_transform stack (user
	// matrices already converted to physical px); `scope_count` is its depth.
	// `prim_world` is the matrix push_prim copies for the primitive it appends,
	// set once per emitting box (identity for the drag ghost / no box).
	scope_mats:    [MAX_STACK]Mat4,
	scope_ids:     [MAX_STACK]u32,
	scope_count:   int,
	next_scope_id: u32,
	prim_world:    Mat4,
	// `prim_clip` is the exact screen-space clip push_prim copies alongside
	// prim_world, computed once per emitting box. The zero value keeps the
	// legacy clip_rect path (count 0).
	prim_clip:     Clip_Poly,
}
