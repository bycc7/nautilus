package nautilus

// The one seam between the remote transport and the viewer.
//
// A remote study is built into the SAME Study_Tree the directory scanner
// produces, with `Entry.path` carrying the synthetic cache key
// `remote://<study>/<series>/<image>`. Everything downstream — sidebar rows,
// paging, the frame cache, the display pipeline — then works unchanged
// (spec §3.3).

import "core:fmt"
import "core:strings"
import r "../vendor/dicom"
import remote "remote"

// remote_key builds the synthetic path used as Frame_Key.file and as the
// sidebar entry's path.
remote_key :: proc(study, series, image: string, allocator := context.allocator) -> string {
	return fmt.aprintf("remote://%s/%s/%s", study, series, image, allocator = allocator)
}

// remote_tree_from_index converts a parsed index into the viewer's own tree.
// Study-level metadata comes from the index; per-image rows carry the
// geometry the index already reports, so the sidebar can show sizes before
// a single byte is downloaded.
remote_tree_from_index :: proc(idx: ^remote.Study_Index, allocator := context.allocator) -> Study_Tree {
	tree: Study_Tree

	patient := Patient_Node{
		id = strings.clone(idx.patient_id, allocator),
		name = strings.clone(idx.patient_name, allocator),
	}
	patient.studies = make([]u32, 1, allocator)
	patient.studies[0] = 0

	study := Study_Node{
		uid = strings.clone(idx.study_uid, allocator),
		date = strings.clone(idx.study_date, allocator),
		patient = 0,
	}
	study.series = make([]Series_Node, len(idx.series), allocator)

	entries := make([dynamic]Study_Entry, 0, 64, allocator)
	for rs, si in idx.series {
		node := Series_Node{
			uid = strings.clone(rs.uid, allocator),
			description = strings.clone(rs.description, allocator),
			modality = strings.clone(rs.modality, allocator),
			number = rs.number,
		}
		if len(rs.images) > 0 {
			node.rows = rs.images[0].height
			node.cols = rs.images[0].width
		}
		frames := make([]u32, len(rs.images), allocator)
		for img, ii in rs.images {
			frames[ii] = u32(len(entries))
			append(&entries, Study_Entry{
				path = remote_key(idx.study_uid, rs.uid, img.uid, allocator),
				study = 0,
				series = u32(si),
				instance = img.number,
				sop_uid = strings.clone(img.uid, allocator),
				pos = ii,
			})
		}
		node.frames = frames
		study.series[si] = node
	}

	study.count = len(entries)
	tree.patients = make([]Patient_Node, 1, allocator)
	tree.patients[0] = patient
	tree.studies = make([]Study_Node, 1, allocator)
	tree.studies[0] = study
	tree.entries = entries[:]
	return tree
}

// remote_geometry looks up the index-reported size/spacing for one frame,
// so a placeholder can be drawn at the right aspect ratio before the image
// arrives.
remote_geometry :: proc(idx: ^remote.Study_Index, series_uid, image_uid: string) -> (
	width, height: int, spacing_x, spacing_y: f64, has_spacing: bool) {
	for s in idx.series {
		if s.uid != series_uid do continue
		for img in s.images {
			if img.uid == image_uid {
				return img.width, img.height, img.spacing_x, img.spacing_y, img.has_spacing
			}
		}
	}
	return 0, 0, 0, 0, false
}

// remote_frame_from_bytes decodes a downloaded instance into a cache frame
// keyed by the synthetic path. The decode itself is the shared pipeline.
remote_frame_from_bytes :: proc(data: []u8, study, series, image: string) -> (^Cached_Frame, string) {
	key := remote_key(study, series, image, context.temp_allocator)
	return load_frame_bytes(data, key)
}

// remote_is_remote_key reports whether `path` is a synthetic remote cache key
// rather than a file on disk. Everything that would otherwise re-open the
// frame must branch on this: a `remote://` key has no bytes behind it, so a
// disk decode fails and the pane silently keeps its previous frame.
REMOTE_KEY_PREFIX :: "remote://"

remote_is_remote_key :: proc(path: string) -> bool {
	return strings.has_prefix(path, REMOTE_KEY_PREFIX)
}

// remote_pane_wants reports whether the active pane's cursor is on the given
// instance. The pump uses it to decide whether an arriving frame is the one
// to show: installing only the first arrival ever left the pane stuck on
// frame 1 while the sidebar cursor walked the series.
remote_pane_wants :: proc(s: ^App_State, series_uid, image_uid: string) -> bool {
	if !s.has_tree do return false
	e, ok := flip_current(&s.flips[s.active_vp])
	if !ok || e >= u32(len(s.tree.entries)) do return false
	entry := s.tree.entries[e]
	if entry.sop_uid != image_uid do return false
	if entry.study >= u32(len(s.tree.studies)) do return false
	st := &s.tree.studies[entry.study]
	if entry.series >= u32(len(st.series)) do return false
	return st.series[entry.series].uid == series_uid
}

// remote_request_for asks the transport for one frame. It is the remote
// counterpart of a disk decode: paging to a frame the cache no longer holds
// must fetch it again instead of trying to open the synthetic key.
//
// `priority` is the pane's urgency: `.Visible` for the frame on screen (a
// click or a playback step must produce that image next), `.Near` for the
// neighbours the prefetcher warms.
remote_request_for :: proc(s: ^App_State, entry: u32,
	priority := remote.Fetch_Priority.Visible) {
	if s.remote.session == nil do return
	if !s.has_tree || entry >= u32(len(s.tree.entries)) do return
	e := s.tree.entries[entry]
	if e.study >= u32(len(s.tree.studies)) do return
	st := &s.tree.studies[e.study]
	if e.series >= u32(len(st.series)) do return
	ser := &st.series[e.series]
	remote.session_request(s.remote.session, ser.uid, e.sop_uid, priority)
}
