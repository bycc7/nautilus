package nautilus

import "core:strings"
import "core:sync"
import "core:testing"
import rl "../vendor/skald"
import remote "remote"

// The bridge must produce a tree the existing sidebar/paging code already
// understands, with synthetic paths as frame keys (spec §3.3).

@(test)
remote_index_becomes_a_study_tree :: proc(t: ^testing.T) {
	idx := remote.Study_Index{
		patient_name = "阅片-CR",
		patient_id = "ABCD",
		study_uid = "STUDY",
		study_desc = "DR Long Spine Peds",
		series = []remote.Remote_Series{
			{
				uid = "S2", modality = "CR", number = 2, description = "AP AEC",
				images = []remote.Remote_Image{
					{uid = "I2", number = 2, width = 2855, height = 5697,
					 spacing_x = 0.14, spacing_y = 0.14, has_spacing = true},
					{uid = "I1", number = 1, width = 2855, height = 5697,
					 spacing_x = 0.14, spacing_y = 0.14, has_spacing = true},
				},
			},
			{
				uid = "S10", modality = "CR", number = 10, description = "LAT",
				images = []remote.Remote_Image{{uid = "I3", number = 1, width = 100, height = 200}},
			},
		},
	}

	tree := remote_tree_from_index(&idx)
	defer study_tree_destroy(&tree)

	testing.expect_value(t, len(tree.patients), 1)
	testing.expect_value(t, tree.patients[0].name, "阅片-CR")
	testing.expect_value(t, len(tree.studies), 1)
	testing.expect_value(t, tree.studies[0].uid, "STUDY")
	testing.expect_value(t, len(tree.studies[0].series), 2)
	testing.expect_value(t, tree.studies[0].series[0].number, 2)
	testing.expect_value(t, tree.studies[0].series[0].cols, 2855)
	testing.expect_value(t, tree.studies[0].series[0].rows, 5697)

	// Every frame carries a synthetic key the cache can file it under.
	testing.expect_value(t, len(tree.entries), 3)
	testing.expect_value(t, tree.entries[0].path, "remote://STUDY/S2/I2")
	testing.expect_value(t, tree.entries[0].sop_uid, "I2")
	testing.expect_value(t, tree.entries[0].pos, 0)
	testing.expect_value(t, tree.entries[1].path, "remote://STUDY/S2/I1")
	testing.expect_value(t, tree.entries[1].pos, 1)
	// Series frames point at their entries in order.
	testing.expect_value(t, len(tree.studies[0].series[0].frames), 2)
	testing.expect_value(t, tree.studies[0].series[0].frames[0], 0)
}

@(test)
remote_geometry_reads_the_index :: proc(t: ^testing.T) {
	idx := remote.Study_Index{
		series = []remote.Remote_Series{{
			uid = "S", images = []remote.Remote_Image{{
				uid = "I", width = 2855, height = 5697,
				spacing_x = 0.14, spacing_y = 0.14, has_spacing = true,
			}},
		}},
	}
	w, h, sx, sy, ok := remote_geometry(&idx, "S", "I")
	testing.expect_value(t, w, 2855)
	testing.expect_value(t, h, 5697)
	testing.expect(t, ok)
	testing.expect(t, abs(sx - 0.14) < 1e-9)
	testing.expect(t, abs(sy - 0.14) < 1e-9)

	// Unknown image: nothing reported, so the caller draws no placeholder.
	_, _, _, _, ok2 := remote_geometry(&idx, "S", "nope")
	testing.expect(t, !ok2)
}

// ---------------------------------------------------------------------------
// Dialog wiring (spec §4).

@(test)
ctrl_t_opens_the_remote_dialog :: proc(t: ^testing.T) {
	ev := rl.Key_Event{key = .T, mods = {.Ctrl}, pressed = true}
	testing.expect_value(t, handle_key(ev).kind, Msg_Kind.Remote_Open)
	// A bare T must not steal a keystroke.
	testing.expect_value(t, handle_key(rl.Key_Event{key = .T, pressed = true}).kind, Msg_Kind.Noop)
}

@(test)
remote_open_and_close_toggle_the_dialog :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	s: App_State
	ns, _ := update(s, Msg{kind = .Remote_Open})
	testing.expect(t, ns.remote.dialog.open)

	ns, _ = update(ns, Msg{kind = .Remote_Close})
	testing.expect(t, !ns.remote.dialog.open)
}

@(test)
remote_load_rejects_an_empty_or_bad_link :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	s: App_State
	s.remote.dialog.open = true
	ns, _ := update(s, Msg{kind = .Remote_Load})
	testing.expect(t, ns.remote.dialog.err != "")
	testing.expect(t, ns.remote.session == nil)

	// A link that parses but has no host must also fail in place, not crash.
	s2: App_State
	s2.remote.dialog.link = "lwbsviewer://?studyUid=x"
	ns2, _ := update(s2, Msg{kind = .Remote_Load})
	testing.expect(t, ns2.remote.dialog.err != "")
	testing.expect(t, ns2.remote.session == nil)
}

@(test)
remote_clear_empties_the_field_and_error :: proc(t: ^testing.T) {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	// `App_State` owns these strings and update frees them, so a hand-built
	// state must own them too (a literal here was freed as a bad free).
	s: App_State
	s.remote.dialog.link = strings.clone("http://x")
	s.remote.dialog.err = strings.clone("boom")
	defer if s.remote.dialog.err != "" do delete(s.remote.dialog.err)
	ns, _ := update(s, Msg{kind = .Remote_Clear})
	testing.expect_value(t, ns.remote.dialog.link, "")
	testing.expect_value(t, ns.remote.dialog.err, "")
}

// Regression: widget ids are ORed with an explicit bit on the way in, so
// focusing the raw constant targeted a slot that never existed. The field
// showed a placeholder, no caret, and keystrokes went nowhere.
@(test)
remote_field_focus_uses_the_resolved_id :: proc(t: ^testing.T) {
	// The raw id has the explicit bit clear; every widget registers with it
	// set, so a focus call must match the registered form.
	testing.expect(t, REMOTE_FIELD_ID & rl.WIDGET_ID_EXPLICIT_BIT == 0)

	resolved := REMOTE_FIELD_ID | rl.WIDGET_ID_EXPLICIT_BIT
	testing.expect(t, resolved != REMOTE_FIELD_ID)
	testing.expect(t, resolved & rl.WIDGET_ID_EXPLICIT_BIT != 0)
	// Idempotent, exactly as widget_resolve_id promises.
	testing.expect_value(t, resolved | rl.WIDGET_ID_EXPLICIT_BIT, resolved)
}
