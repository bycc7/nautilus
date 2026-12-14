package nautilus

// Application-side state for one remote study session. The transport lives
// in the `remote` package; this holds only what the UI needs.

import "core:fmt"
import remote "remote"

// Remote_Dialog is the modal's chrome state: it collects a link, shows the
// session's state and hands the parsed endpoint to update.
Remote_Dialog :: struct {
	open:    bool,
	link:    string, // owned; what the user typed
	err:     string, // owned; last failure, shown inline
	busy:    bool,   // a load is in flight
	// status is the one-line progress text ("正在读取索引…").
	status: string,
}

// dialog_should_show_progress_only decides whether the action row is replaced
// by the "加载中…" line.
//
// `busy` describes the INDEX request, and only that: while it is in flight
// there is nothing to press, because the link is being read. An export that
// has moved on to fetching has long since received its index — keeping the
// latch up hid the buttons for the whole download (hours on a 1000-frame
// study), and the dialog still read "正在读取索引…" under the progress line.
dialog_should_show_progress_only :: proc(s: ^App_State) -> bool {
	if s.export.active do return false // fetching: buttons belong back
	return s.remote.dialog.busy
}

// remote_status_line is what the status bar shows while a remote study
// streams in.
remote_status_line :: proc(s: ^App_State) -> string {
	if s.remote.index == nil do return ""
	idx := s.remote.index
	return fmt.aprintf("%s · %s · %d 序列 · %d/%d 帧",
		idx.patient_name, idx.study_desc, len(idx.series),
		s.remote.fetched, s.remote.total)
}

Remote_Session_State :: struct {
	dialog: Remote_Dialog,

	session: ^remote.Session,
	// loading is the session whose index request is still in flight. It is
	// promoted to `session` when the index arrives, so the study already on
	// screen keeps working until the new one is ready.
	loading: ^remote.Session,
	endpoint: remote.Endpoint,
	index:   ^remote.Study_Index, // owned; mirrored into `tree`
	// total is how many frames the study holds; fetched counts how many of
	// them have arrived at least once.
	//
	// `fetched` must count DISTINCT instances, not downloads. Playback pages
	// past the cache, so an evicted frame is re-fetched every lap; counting
	// requests made the status bar's "N/M 帧" climb without bound (4/4 → 5/4
	// → 6/4 …) while the study never grew. `arrived` is the set that keeps it
	// honest.
	total:   int,
	fetched: int,
	arrived: map[string]bool,
	// pending_bytes holds a downloaded instance until update installs it.
	pending_bytes: []u8,
	pending_series: string,
	pending_image: string,
}
