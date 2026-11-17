package nautilus

import "core:testing"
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
