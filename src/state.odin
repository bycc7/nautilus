package nautilus

// Task 6 (M1): application state for the single-file viewer.
//
// `App_State` is a plain value the runtime keeps in `run`'s loop; the
// pointers it holds (`frame`, the cache's internal storage) point at
// heap state that outlives any single copy. `view` snapshots what the
// painter needs, so the copies never alias each other's scratch.

import d "../vendor/dicom"
import odui "odui:ui"

// odui_gpu_tex aliases the odui host-texture handle so Viewport_Window can
// hold one without importing odui twice. Zero value = no texture.
odui_gpu_tex :: odui.Image

// Measurement is the length overlay: two image-space endpoints, the
// honest unit, and whether it is currently being dragged.
Measurement :: struct {
	active: bool,
	// dragging is true while the first press is still held: it tells a
	// drag-release commit from a click-click first point.
	dragging: bool,
	from:   [2]f64,
	to:     [2]f64,
	shown:  bool,
	value:  f64,
	unit:   string,
}

Viewport_Window :: struct {
	// P3 legacy texture keys. The odui path owns its texture through
	// gpu_img below; tex_name stays for P4+ to remove (state_init writes it).
	tex_name: string, // "nautilus://vp/0/full"
	tex_w:    u32,
	tex_h:    u32,
	has_tex:  bool, // a texture exists at tex_name with tex_w/tex_h

	// P3 odui GPU texture: created through odui core.image_create, updated in
	// place with image_update, destroyed with image_destroy. `gpu_is_gray`
	// pins the format the handle was created with (Gray16 or RGBA8); a frame
	// whose format class changes destroys and rebuilds the texture. Managed by
	// paint_viewport_ext in ui_viewport.odin, main thread only.
	gpu_img:     odui_gpu_tex,
	gpu_is_gray: bool,
	gpu_w:       u32,
	gpu_h:       u32,
	gpu_ok:      bool,

	img_w: int,
	img_h: int,

	window:         d.Render_Options, // live W/L (also the LUT input)
	default_window: d.Render_Options, // stored VOI or frame min/max

	zoom:   f32,
	pan:    [2]f32,
	flip_h: bool,
	flip_v: bool,
	rotate: int,

	// Pane extent and window size the HUD overlay was last sized from
	// (build reads the wrapper's previous-frame rect, so a change needs
	// one more frame before the overlay matches the pane).
	hud_w:     f32,
	hud_h:     f32,
	hud_win_w: f32,
	hud_win_h: f32,

	probe_valid: bool,
	probe_xy:    [2]int,
	probe_raw:   f64,
	probe_real:  f64,
	probe_gray:  u8,

	// Drag bookkeeping; the painter mutates the snapshot it is given.
	wl_drag_origin: [2]f32,
	wl_origin_w:    f64,
	wl_origin_l:    f64,
	pan_origin:     [2]f32,
	pan_from:       [2]f32,

	// Measurement overlay (image-space endpoints, honest units). This is
	// the drawing in progress; finished ones move to `annotations`.
	measure: Measurement,

	// Finished drawings, kept so each new one adds to the picture instead
	// of erasing the last.
	annotations: [dynamic]Annotation,

	// Three-click angle tool (Ctrl+Shift+Left).
	angle: Angle_State,
}

Load_Status :: enum {
	Idle,
	Loading,
	Ready,
	Failed,
}

App_State :: struct {
	path:   string,
	status: Load_Status,
	// Cine playback (Space / toolbar). Lives on the app so the timer
	// outlives frames; the series it drives is the active viewport's flip.
	cine: Cine_State,
	// Armed measurement tool (toolbar). None means only the modifier
	// chords measure, which is the pre-toolbar behaviour.
	tool: Tool,

	// Remote study session (Ctrl+T). `session` is nil until a link loads;
	// `index` mirrors what the bridge turned into `tree`.
	remote: Remote_Session_State,
	// export is the Ctrl+T download's progress and result; export_job is the
	// running worker (nil when idle).
	export:     Export_State,
	export_job: ^Export_Job,
	// export_pending arms a download that must load its link first: the index
	// installs a few frames later, and the pump starts the export the moment
	// it does. Without it, pressing 下载 on a link that was never loaded did
	// nothing at all.
	export_pending: bool,
	// export_target_override sends the archive somewhere other than the
	// user's Downloads folder. Tests set it on their own state; the app
	// leaves it empty. It lives here rather than in a package global because
	// tests run concurrently — a shared value let one test's teardown
	// redirect another test's export into the real Downloads folder.
	export_target_override: string,
	err:        string,
	// last_dir is the directory of the most recent successful open; the
	// file dialog starts there instead of the home directory, which
	// usually holds no DICOM at all.
	last_dir: string,

	frame: ^Cached_Frame, // borrowed from `cache`
	info:  d.Pixel_Info,


	status_text: string,
	vframes: [MAX_VIEWPORTS]^Cached_Frame, // per-panel display frame (borrowed from cache)

	// cache owns every decoded frame for the session.
	cache: Frame_Cache,
	// load_gen increments per load request; a worker result from an older
	// generation is discarded (the user opened something else meanwhile).
	load_gen: u64,

	// Directory mode. `tree` owns the scan result; `rows` is the flat
	// list the sidebar renders (study / series headers and frames).
	tree: Study_Tree,
	has_tree: bool,
	rows: []Sidebar_Row,
	selected_row: int,
	// sidebar_open drives the tree pane; Ctrl+S and the strip button
	// toggle it.
	sidebar_open: bool,
	// expanded holds the series cards whose frame list is open in the tree.
	// Keyed by scan-scoped indices and cleared on every new scan.
	expanded: map[Series_Key]bool,
	// patient_closed / study_closed mark collapsed tree levels above the
	// series (absent = open). Scan-scoped indices, cleared with `expanded`.
	patient_closed: map[u32]bool,
	study_closed:   map[u32]bool,

	// Multi-viewport layout and the per-viewport paging state.
	layout: View_Layout,
	viewports: [MAX_VIEWPORTS]Viewport_Window,
	flips: [MAX_VIEWPORTS]Flip_State,
	active_vp: int,

	// M3 measurement: drag with Shift+Left to draw a length; the result
	// stays until the next drag. Points are image pixels.
	measure_active: bool,
	measure_from:   [2]f64,
	measure_to:     [2]f64,
	measure_shown:  bool,
	measure_value:  f64,
	measure_unit:   string,

	// last_decode_ms is the most recent frame's decode wall time, shown in
	// the status telemetry.
	last_decode_ms: f64,

	// M3 inspector: Tag list + decode diagnostics for the shown frame.
	inspector: Inspector_State,
	// inspector_w is the tag panel's width in unscaled units (0 = the
	// design default). The divider drags it, clamped in ui_inspector.odin.
	inspector_w: f32,
	// inspector_frame is the frame the tag list was built from.
	inspector_needs_refresh: bool,

	// decode_pool owns the workers; `ext_seq` tracks the generation of
	// the frame the active viewport asked for.
	pool: Decode_Pool,
	pool_ready: bool,
}

// vp_active returns the window/transform state the toolbar, keyboard,
// and pointer act on: the active viewport of the current layout.
vp_active :: proc(s: ^App_State) -> ^Viewport_Window {
	return &s.viewports[s.active_vp]
}

// vp_tex_names are the fixed GPU texture keys, one per viewport slot.
vp_tex_names := [MAX_VIEWPORTS]string{
	"nautilus://vp/0/full", "nautilus://vp/1/full",
	"nautilus://vp/2/full", "nautilus://vp/3/full",
}

Load_Result :: struct {
	gen:     u64,
	vp:      int,
	frame:   ^Cached_Frame,
	// A single-file load also carries the header fields the sidebar groups on.
	// It is a pointer on purpose: App_State embeds a [1024]Load_Result queue, so
	// every byte here costs a kilobyte of state and the state is copied onto
	// the worker. Owned by the result; release with free_scan_entry.
	entry:   ^Scan_Result,
	err:     string,
	open_ms: f64,
}
