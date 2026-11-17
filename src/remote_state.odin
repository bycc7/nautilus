package nautilus

// Application-side state for one remote study session. The transport lives
// in the `remote` package; this holds only what the UI needs.

import remote "remote"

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
