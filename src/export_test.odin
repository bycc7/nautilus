package nautilus

// The Ctrl+T download, end to end: a real localhost PACS, the real export
// worker, real files on disk, and the produced zip read back with the same
// parser the writer's tests use.
//
// What this proves that a unit test cannot: the folder layout the user asked
// for ("按照目录保存在一个文件夹内"), studyIndex.json carrying the server's own
// bytes, and a zip whose entry names match the loose files.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:thread"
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

	s.export_target_override = dir

	testing.expectf(t, export_start(&s), "the export must start")

	// The worker is independent of update, but the result is harvested by
	// it: pump until the job is released.
	frames := export_test_wait(&s, 800)
	testing.expectf(t, frames < 800, "export never finished; done=%d/%d", s.export.done, s.export.total)
	testing.expectf(t, s.export_job == nil,
		"the export must finish within %d frames", frames)
	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	if s.export.err != "" do return

	// 1. Downloads gets ONE artefact: the zip. The loose folder is scratch —
	// it exists only while the archive is being written, then goes away.
	// Leaving it behind is the reported "Downloads has both a folder and a
	// zip" — the user asked for the zip, and a study folder beside it is
	// duplicate bytes and a second thing to clean up.
	entries_root, rerr2 := os.read_all_directory_by_path(dir, context.allocator)
	testing.expectf(t, rerr2 == nil, "read output dir: %v", rerr2)
	if rerr2 == nil {
		folders := 0
		zips := 0
		for fi in entries_root {
			if fi.type == .Directory do folders += 1
			if strings.has_suffix(fi.name, ".zip") do zips += 1
		}
		testing.expectf(t, folders == 0,
			"the output dir must hold no study folder, found %d", folders)
		testing.expectf(t, zips == 1, "exactly one zip expected, got %d", zips)
		for fi in entries_root do os.file_info_delete(fi, context.allocator)
		delete(entries_root)
	}

	// 2. The zip holds the study folder's contents: studyIndex.json at its
	// root, one directory per series, the instances as .dcm files.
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
	series_dirs := 0
	for n in names {
		if n == "studyIndex.json" do zip_has_json = true
		if strings.has_suffix(n, ".dcm") do instance_count += 1
		if strings.contains(n, "/") && !strings.has_suffix(n, ".dcm") do series_dirs += 1
	}
	testing.expectf(t, zip_has_json, "the zip must carry studyIndex.json at its root")
	testing.expectf(t, instance_count == 3,
		"the zip must carry all 3 instances, got %d", instance_count)
	// The instances keep their series folder inside the archive: a flat
	// dump would collide two series' "IM0001_<uid>.dcm" and lose the
	// grouping the folder layout was for.
	for n in names {
		if strings.has_suffix(n, ".dcm") {
			testing.expectf(t, strings.contains(n, "/"),
				"instance %q must sit inside its series folder", n)
		}
	}

	// studyIndex.json is the server's own bytes, not a re-serialisation.
	for e in entries {
		if e.name != "studyIndex.json" do continue
		testing.expectf(t, len(e.data) == len(served_index),
			"studyIndex.json is %d bytes, the served index is %d",
			len(e.data), len(served_index))
		testing.expect_value(t, string(e.data), served_index)
	}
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


// ---------------------------------------------------------------------------
// The export fetches in parallel.
//
// `export_run` called `http_get` once per instance, in series. A real study is
// 300+ instances and every call opens a new TCP connection, so the wall time
// was the sum of every round trip. The repository already carries a
// `Fetch_Pool`; the export now drives it.

// export_delay_pacs answers each instance after `delay_ms`, so a serial export
// costs N*delay and a 6-way one costs about N/6*delay.
Export_Delay_Pacs :: struct {
	socket:  net.TCP_Socket,
	port:    int,
	acceptor: ^thread.Thread,
	stop:    bool,
	lock:    sync.Mutex,
	index:   string,
	dicom:   []u8,
	delay_ms: int,
	peak_in_flight: int,
	in_flight:      int,
	handlers: [dynamic]^thread.Thread,
}

@(private)
export_delay_conn :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 64 * 1024, runtime.default_allocator()))
	context.temp_allocator = mem.arena_allocator(&arena)
	defer {
		mem.arena_free_all(&arena)
		delete(arena.data, runtime.default_allocator())
	}

	cc := cast(^Fake_Pacs_Conn)t.data
	pacs := cast(^Export_Delay_Pacs)cc.pacs
	defer net.close(cc.client)

	buf: [8192]u8
	n, _ := net.recv_tcp(cc.client, buf[:])
	req := string(buf[:max(n, 0)])

	sync.lock(&pacs.lock)
	pacs.in_flight += 1
	if pacs.in_flight > pacs.peak_in_flight do pacs.peak_in_flight = pacs.in_flight
	sync.unlock(&pacs.lock)

	if pacs.delay_ms > 0 do time.sleep(time.Duration(pacs.delay_ms) * time.Millisecond)

	body: []u8 = pacs.dicom
	if strings.contains(req, "/study/json/index") do body = transmute([]u8)pacs.index
	head := fmt.aprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(body))
	_, _ = net.send_tcp(cc.client, transmute([]u8)head)
	_, _ = net.send_tcp(cc.client, body)

	sync.lock(&pacs.lock)
	pacs.in_flight -= 1
	sync.unlock(&pacs.lock)
}

@(private)
export_delay_run :: proc(t: ^thread.Thread) {
	pacs := cast(^Export_Delay_Pacs)t.data
	for {
		sync.lock(&pacs.lock)
		stop := pacs.stop
		sync.unlock(&pacs.lock)
		if stop do return

		client, _, cerr := net.accept_tcp(pacs.socket)
		if cerr != nil do continue
		c := thread.create(export_delay_conn)
		cc := new(Fake_Pacs_Conn)
		cc^ = Fake_Pacs_Conn{pacs = cast(^Fake_Pacs)pacs, client = client}
		c.data = cc
		thread.start(c)
		// Do NOT destroy here: the handler sleeps for `delay_ms`, and
		// destroying the handle under a running thread is a use-after-free
		// (it surfaced as every request looking serial — the handlers were
		// killed before they could overlap). The thread frees itself.
		append(&pacs.handlers, c)
	}
}

@(private)
export_delay_start :: proc(index: string, dicom: []u8, base, delay_ms: int) -> ^Export_Delay_Pacs {
	pacs := new(Export_Delay_Pacs)
	pacs.index = strings.clone(index)
	pacs.dicom = dicom
	pacs.delay_ms = delay_ms
	for p in base ..< base + 40 {
		sock, err := net.listen_tcp(net.Endpoint{
			address = net.IP4_Address{127, 0, 0, 1}, port = p,
		})
		if err == nil {
			pacs.socket = sock
			pacs.port = p
			break
		}
	}
	if pacs.port == 0 do panic("export delay pacs: no free port")
	pacs.acceptor = thread.create(export_delay_run)
	pacs.acceptor.data = pacs
	thread.start(pacs.acceptor)
	return pacs
}

@(private)
export_delay_stop :: proc(pacs: ^Export_Delay_Pacs) {
	sync.lock(&pacs.lock)
	pacs.stop = true
	sync.unlock(&pacs.lock)
	if p, e := net.dial_tcp(net.Endpoint{
		address = net.IP4_Address{127, 0, 0, 1}, port = pacs.port,
	}); e == nil {
		net.close(p)
	}
	thread.join(pacs.acceptor)
	thread.destroy(pacs.acceptor)
	for c in pacs.handlers {
		thread.join(c)
		thread.destroy(c)
	}
	delete(pacs.handlers)
	net.close(pacs.socket)
	delete(pacs.index)
	free(pacs)
}

@(private)
export_delay_link :: proc(pacs: ^Export_Delay_Pacs) -> string {
	return fmt.aprintf(
		"http://127.0.0.1:%d/pacsviewer/study-viewer?studyUid=STUDY&orgCode=o" +
		"&systemCode=s&pacsType=01&token=tk", pacs.port)
}

@(test)
export_fetches_instances_in_parallel :: proc(t: ^testing.T) {
	N :: 24
	DELAY_MS :: 60

	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := export_delay_start(fake_pacs_index(N), dicom, 50141, DELAY_MS)
	defer export_delay_stop(pacs)

	dir := "dl_par_out"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)

	s := remote_e2e_state(8)
	s.export_target_override = dir
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = export_delay_link(pacs)

	sw := time.tick_now()
	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Download})
	sync.unlock(&update_calling_tests)
	s = ns
	export_test_wait(&s, 2000)
	elapsed := time.duration_milliseconds(time.tick_since(sw))

	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, s.export.zip_path != "", "the export must produce a zip")

	sync.lock(&pacs.lock)
	peak := pacs.peak_in_flight
	sync.unlock(&pacs.lock)

	// Six workers: the server must have seen several requests at once.
	testing.expectf(t, peak >= 3,
		"the export must fetch concurrently, peak in flight was %d", peak)
	// Serial would be N*DELAY = 1440 ms; 6-way is ~240 ms. A generous bound
	// keeps the test stable on a loaded machine while still failing outright
	// for a serial implementation.
	testing.expectf(t, elapsed < f64(N) * DELAY_MS / 2.0,
		"%d instances at %d ms took %.0f ms — that is serial, not 6-way",
		N, DELAY_MS, elapsed)
}

// A hospital instance is 200 KB+, not the 200-byte stub the other fixtures
// use. The fetch pool's worker ran on a fixed 256 KB arena as its
// `context.allocator`; a real-sized body has to come from the heap, which is
// also the allocator the export thread frees it with.
@(test)
export_survives_real_sized_instances :: proc(t: ^testing.T) {
	real, rerr := os.read_entire_file(
		"D:/Odin/corpus_ext/examples_ybr_color.dcm", context.allocator)
	if rerr != nil do return // sample corpus is not part of the repo
	defer delete(real)
	testing.expectf(t, len(real) > 100_000, "the sample must be hospital-sized, got %d",
		len(real))

	pacs := fake_pacs_start(strings.clone(fake_pacs_index(12)), real, 50701)
	defer fake_pacs_stop(pacs)

	dir := "dl_real_out"
	_ = os.remove_all(dir)
	defer os.remove_all(dir)

	s := remote_e2e_state(8)
	s.export_target_override = dir
	defer state_destroy(&s)
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	export_test_load(t, &s, pacs)
	testing.expectf(t, s.remote.index != nil, "index must load")

	testing.expectf(t, export_start(&s), "export must start")
	export_test_wait(&s, 2000)

	testing.expectf(t, s.export.err == "", "export failed: %s", s.export.err)
	testing.expectf(t, s.export.zip_path != "", "the export must produce a zip")
	testing.expectf(t, s.export.done == 12, "done=%d", s.export.done)

	// The archive must hold the real bytes, not truncated ones.
	zbytes, zerr := os.read_entire_file(s.export.zip_path, context.allocator)
	if zerr != nil {
		testing.expectf(t, false, "read zip: %v", zerr)
		return
	}
	defer delete(zbytes)
	entries, ok := zip_test_read(zbytes)
	testing.expectf(t, ok, "the produced zip must parse")
	defer {
		for e in entries do delete(e.data)
		delete(entries)
	}
	for e in entries {
		if strings.has_suffix(e.name, ".dcm") {
			testing.expectf(t, len(e.data) == len(real),
				"%s is %d bytes, the served instance is %d", e.name, len(e.data), len(real))
		}
	}
}
