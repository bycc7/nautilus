package nautilus

// A single opened file must feed both side panes the way a directory scan
// does: the left tree gets a one-file patient/study/series, and the tag
// panel is told to reload. Both were missing from the single-file path.

import "core:os"
import "core:testing"

@(test)
single_file_open_fills_the_sidebar_and_reloads_tags :: proc(t: ^testing.T) {
	path := "D:/Odin/corpus_ext/CT_small.dcm"
	if !os.exists(path) do return // sample corpus is not part of the repo

	s := state_init()
	defer {
		// The single-file path keeps its frame outside the cache; release it
		// here so the test does not report it as a leak.
		if s.frame != nil {
			s.vframes[s.active_vp] = nil
			frame_release_buffers(s.frame)
			free(s.frame)
			s.frame = nil
		}
		state_destroy(&s)
	}
	s.inspector.open = true
	s.load_gen = 7

	frame, entry, err := load_frame_and_scan(path)
	if frame == nil {
		testing.expectf(t, false, "load failed: %s", err)
		return
	}
	slot := new(Scan_Result)
	slot^ = entry
	install_result(&s, Load_Result{gen = 7, frame = frame, entry = slot, open_ms = 1})

	testing.expect_value(t, s.status, .Ready)
	testing.expect_value(t, len(s.tree.entries), 1)
	testing.expect(t, s.has_tree, "a single file must still build a tree")
	testing.expectf(t, len(s.rows) >= 3, "expected patient/study/series rows, got %d", len(s.rows))
	testing.expect(t, s.inspector_needs_refresh, "the tag panel must be told to reload")

	// The flag is what `update` consumes; drive the loader directly here so the
	// test does not need the global decode pool or a window.
	inspector_load_for_frame(&s, s.frame.key.file, nil)
	testing.expectf(t, len(s.inspector.rows) > 0, "tag panel rows: %d", len(s.inspector.rows))
}
