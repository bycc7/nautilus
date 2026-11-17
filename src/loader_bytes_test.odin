package nautilus

import "core:os"
import "core:testing"

// A remote frame must be indistinguishable from a local one: same bytes in
// must give the same decoded samples and window out (spec §3.3).

@(test)
load_frame_bytes_matches_load_frame_cpu :: proc(t: ^testing.T) {
	path := "D:/Odin/odin-dcm/Dcm/1.2.826.0.1.3680043.2.461.14685153.448864854.dcm"
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		return // corpus not present on this machine
	}
	defer delete(data)

	from_file, ferr := load_frame_cpu(path)
	testing.expectf(t, from_file != nil, "load_frame_cpu failed: %s", ferr)
	if from_file == nil do return
	defer free_uncached_frame(from_file)

	from_bytes, berr := load_frame_bytes(data, "remote://test")
	testing.expectf(t, from_bytes != nil, "load_frame_bytes failed: %s", berr)
	if from_bytes == nil do return
	defer free_uncached_frame(from_bytes)

	// Geometry and windowing agree.
	testing.expect_value(t, from_bytes.info.rows, from_file.info.rows)
	testing.expect_value(t, from_bytes.info.cols, from_file.info.cols)
	testing.expect_value(t, from_bytes.info.bits_stored, from_file.info.bits_stored)
	testing.expect_value(t, from_bytes.window.center, from_file.window.center)
	testing.expect_value(t, from_bytes.window.width, from_file.window.width)

	// And the decoded samples are byte-identical.
	testing.expect_value(t, len(from_bytes.raw), len(from_file.raw))
	same := len(from_bytes.raw) == len(from_file.raw)
	if same {
		for i in 0 ..< len(from_bytes.raw) {
			if from_bytes.raw[i] != from_file.raw[i] {
				same = false
				break
			}
		}
	}
	testing.expect(t, same)
	// The cache key is whatever the caller passed.
	testing.expect_value(t, from_bytes.key.file, "remote://test")
}
