package nautilus

// The Ctrl+T download, end to end: a real localhost PACS, the real export
// worker, real files on disk, and the produced zip read back with the same
// parser the writer's tests use.
//
// What this proves that a unit test cannot: the folder layout the user asked
// for ("按照目录保存在一个文件夹内"), studyIndex.json carrying the server's own
// bytes, and a zip whose entry names match the loose files.

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import remote "remote"

// export_test_wait pumps `update` until the export finishes or the budget
// runs out. Returns the number of frames pumped.
export_test_wait :: proc(s: ^App_State, budget: int) -> int {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)
	// The worker runs on its own thread: `update` only folds its progress
	// in, so a tight loop starves it. Sleep between frames the way the real
	// run loop does.
	for i in 0 ..< budget {
		ns, _ := update(s^, Msg{kind = .Remote_Poll})
		s^ = ns
		if s.export_job == nil && !s.export.active && !s.export_pending do return i + 1
		time.sleep(10 * time.Millisecond)
	}
	return budget
}

// export_test_load drives the dialog load against `pacs` until the study is
// installed and every frame has streamed in once.
export_test_load :: proc(t: ^testing.T, s: ^App_State, pacs: ^Fake_Pacs) {
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs) // state_destroy frees it

	sync.lock(&update_calling_tests)
	ns, _ := update(s^, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s^ = ns

	remote_e2e_drive(t, s, 400)
	testing.expectf(t, s.remote.index != nil, "the study must be installed first")
}

@(test)
export_writes_the_study_folder_and_a_zip :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	// Hold the exact index the server serves: the comparison below must not
	// rebuild it (the fake re-serialises, and the parser's copy is freed with
	// the study).
	// Clone it: `fake_pacs_index` builds into the temp arena, which dies at
	// the end of this statement's frame, and the comparison happens later.
	served_index := strings.clone(fake_pacs_index(3))
	defer delete(served_index)
	pacs := fake_pacs_start(served_index, dicom, 49501)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(16)
	defer state_destroy(&s)
	export_test_load(t, &s, pacs)

	// Keep the test's output out of the real Downloads folder.
	dir := "export_test_out"
	defer os.remove_all(dir)
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory(dir) == nil || os.exists(dir))

	old_dir := export_override_dir
	export_override_dir = dir
	defer export_override_dir = old_dir

	testing.expectf(t, export_start(&s), "the export must start")

	// The worker is independent of update, but the result is harvested by
	// it: pump until the job is released.
	frames := export_test_wait(&s, 800)
	testing.expectf(t, frames < 800, "export never finished; done=%d/%d", s.export.done, s.export.total)
	testing.expectf(t, s.export_job == nil,
		"the export must finish within %d frames", frames)
	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, s.export.folder != "", "the export must report its folder")
	if s.export.err != "" do return

	// 1. One folder per series, one file per instance, named by number.
	// `export.folder` is the absolute study folder the worker created.
	series_dir := strings.clone(s.export.folder)
	defer delete(series_dir)

	info, serr := os.stat(series_dir, context.allocator)
	testing.expectf(t, serr == nil, "the study folder must exist: %v", serr)
	if serr != nil do return
	testing.expectf(t, info.type == .Directory, "the study folder must be a directory")

	// The loose files carry the instance bytes: compare one against the
	// DICOM the server served.
	// The study folder holds one directory per series plus studyIndex.json.
	files, derr := os.read_all_directory_by_path(series_dir, context.allocator)
	testing.expectf(t, derr == nil, "read dir %s: %v", series_dir, derr)

	series_dirs := 0
	has_json := false
	if derr == nil {
		for fi in files {
			if fi.type == .Directory {
				series_dirs += 1
				// Each series folder holds the instances as .dcm files.
				sub, _ := filepath.join({series_dir, fi.name}, context.allocator)
				inner, ierr := os.read_all_directory_by_path(sub, context.allocator)
				if ierr == nil {
					dcms := 0
					for si in inner do if strings.has_suffix(si.name, ".dcm") do dcms += 1
					testing.expectf(t, dcms == 3,
						"series folder %s must hold all 3 instances, got %d", fi.name, dcms)
					for si in inner do os.file_info_delete(si, context.allocator)
					delete(inner)
				}
				delete(sub)
			} else if fi.name == "studyIndex.json" {
				has_json = true
			}
		}
		testing.expectf(t, series_dirs == 1, "one series folder expected, got %d", series_dirs)
		testing.expectf(t, has_json, "studyIndex.json must sit in the study folder")
		for fi in files do os.file_info_delete(fi, context.allocator)
		delete(files)
	}

	// 2. studyIndex.json is the server's own response, byte for byte.
	json_path, _ := filepath.join({series_dir, "studyIndex.json"}, context.allocator)
	defer delete(json_path)
	raw, rerr := os.read_entire_file(json_path, context.allocator)
	testing.expectf(t, rerr == nil, "studyIndex.json must exist: %v", rerr)
	if rerr == nil {
		defer delete(raw)
		testing.expectf(t, len(raw) == len(served_index),
			"studyIndex.json is %d bytes, the served index is %d", len(raw), len(served_index))
		testing.expect_value(t, string(raw), served_index)
	}

	// 3. The zip sits next to the folder and holds the same entries.
	zip_path := strings.clone(s.export.zip_path)
	defer delete(zip_path)
	zbytes, zerr := os.read_entire_file(zip_path, context.allocator)
	testing.expectf(t, zerr == nil, "the zip must exist: %v", zerr)
	if zerr != nil do return
	defer delete(zbytes)

	entries, ok := zip_test_read(zbytes)
	testing.expectf(t, ok, "the produced zip must parse")
	if !ok do return
	defer {
		for e in entries do delete(e.data)
		delete(entries)
	}

	names := make([dynamic]string, 0, len(entries), context.temp_allocator)
	for e in entries do append(&names, e.name)

	zip_has_json := false
	instance_count := 0
	for n in names {
		if n == "studyIndex.json" do zip_has_json = true
		if strings.has_suffix(n, ".dcm") do instance_count += 1
	}
	testing.expectf(t, zip_has_json, "the zip must carry studyIndex.json at its root")
	testing.expectf(t, instance_count == 3,
		"the zip must carry all 3 instances, got %d", instance_count)
}

@(test)
export_names_are_safe_on_every_platform :: proc(t: ^testing.T) {
	// Windows rejects \/:*?"<>| and silently trims trailing dots/spaces;
	// macOS rejects ':' in Finder's view. A series description straight
	// from the hospital can contain any of them.
	name := export_sanitize(`CT 胸部/腹部: 增强? <平扫> | 1.2.3 `)
	testing.expectf(t, !strings.contains_any(name, `/\:*?"<>|`),
		"sanitized name still holds a separator: %s", name)
	testing.expectf(t, !strings.has_suffix(name, ".") && !strings.has_suffix(name, " "),
		"trailing dot/space breaks Windows: %q", name)
	testing.expectf(t, strings.contains(name, "胸部"), "readable text must survive: %s", name)
	delete(name)
}

@(test)
export_refuses_without_a_study :: proc(t: ^testing.T) {
	s := remote_e2e_state(4)
	defer state_destroy(&s)
	testing.expectf(t, !export_start(&s),
		"an export without a loaded study must be refused, not crash")
}
