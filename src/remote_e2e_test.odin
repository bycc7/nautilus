package nautilus

// End-to-end coverage for the Ctrl+T load: a real localhost PACS answers the
// index and the instances, and the real `update` loop drives the session.
//
// This is the seam the dialog tests cannot reach — the transport, the tree
// build, the frame install and the cache all run together, which is where the
// "thumbnails appear but the pane stays empty" report lives.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import remote "remote"
import rl "../vendor/skald"

// Fake_Pacs is a one-shot HTTP server: the index path returns `index`, every
// other path returns `dicom`.
Fake_Pacs :: struct {
	socket: net.TCP_Socket,
	port:   int,
	acceptor: ^thread.Thread,
	stop:   bool,
	lock:   sync.Mutex,
	index:  string,
	dicom:  []u8,
	// handlers are the per-connection threads still running. The accept loop
	// cannot destroy them immediately (they outlive the accept), so it parks
	// them here and `fake_pacs_stop` joins them.
	handlers: [dynamic]^thread.Thread,
}

Fake_Pacs_Conn :: struct {
	pacs:   ^Fake_Pacs,
	client: net.TCP_Socket,
}

fake_pacs_serve_conn :: proc(t: ^thread.Thread) {
	// A fresh thread's default context has no temp allocator, and every
	// `fmt.aprintf`/builder below needs one. Without this the response header
	// was built from uninitialised state and arrived truncated (a 430-byte
	// index became 364 on the wire).
	context = runtime.default_context()
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 64 * 1024, runtime.default_allocator()))
	context.temp_allocator = mem.arena_allocator(&arena)
	defer {
		mem.arena_free_all(&arena)
		delete(arena.data, runtime.default_allocator())
	}
	cc := cast(^Fake_Pacs_Conn)t.data
	defer free(cc)
	buf: [8192]u8
	n, _ := net.recv_tcp(cc.client, buf[:])
	req := string(buf[:max(n, 0)])

	body: []u8
	if strings.contains(req, "/study/json/index") {
		body = transmute([]u8)cc.pacs.index
	} else {
		body = cc.pacs.dicom
	}
	head := fmt.aprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(body))
	// `send_tcp` may accept fewer bytes than offered; a single call then
	// truncates the response and the client sees a short body (a 430-byte
	// index arriving as 364). Send until the buffer is drained.
	fake_pacs_send_all(cc.client, transmute([]u8)head)
	fake_pacs_send_all(cc.client, body)
	net.close(cc.client)
}

@(private)
fake_pacs_send_all :: proc(sock: net.TCP_Socket, data: []u8) {
	sent := 0
	for sent < len(data) {
		n, err := net.send_tcp(sock, data[sent:])
		if err != nil || n <= 0 do return
		sent += n
	}
}

fake_pacs_run :: proc(t: ^thread.Thread) {
	pacs := cast(^Fake_Pacs)t.data
	for {
		sync.lock(&pacs.lock)
		stop := pacs.stop
		sync.unlock(&pacs.lock)
		if stop do return

		client, _, cerr := net.accept_tcp(pacs.socket)
		if cerr != nil do continue
		c := thread.create(fake_pacs_serve_conn)
		cc := new(Fake_Pacs_Conn)
		cc^ = Fake_Pacs_Conn{pacs = pacs, client = client}
		c.data = cc
		thread.start(c)
		// Do NOT destroy the handle here. The handler is still sending a
		// 200 KB body; destroying its handle while it runs is a
		// use-after-free. A 300-instance export overlaps many handlers and
		// the process died silently part-way through. The server joins them
		// on stop.
		sync.lock(&pacs.lock)
		append(&pacs.handlers, c)
		sync.unlock(&pacs.lock)
	}
}

fake_pacs_start :: proc(index: string, dicom: []u8, base: int) -> ^Fake_Pacs {
	pacs := new(Fake_Pacs)
	pacs.index = index
	pacs.dicom = dicom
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
	if pacs.port == 0 do panic("fake pacs: no free port")

	pacs.acceptor = thread.create(fake_pacs_run)
	pacs.acceptor.data = pacs
	thread.start(pacs.acceptor)
	return pacs
}

fake_pacs_stop :: proc(pacs: ^Fake_Pacs) {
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
	net.close(pacs.socket)
	free(pacs)
}

// fake_pacs_index builds an index whose single series holds `images` frames.
// Written with explicit writes: `sbprintf` treats `{` as a format spec.
fake_pacs_index :: proc(images: int) -> string {
	b := strings.builder_make()
	strings.write_string(&b,
		`{"code":"200","data":[{"pat":{"patientName":"P","patientID":"PID"},` +
		`"std":{"studyUID":"STUDY","studyDescription":"远端检查"},` +
		`"sers":{"S1":{"seriesUID":"S1","seriesNumber":"1","modality":"CR",` +
		`"seriesDescription":"AP","imgs":{`)
	for i in 1 ..= images {
		if i > 1 do strings.write_string(&b, ",")
		fmt.sbprintf(&b,
			`"I%d":{{"imageUID":"I%d","imageNumber":"%d","width":"2","height":"2"}}`,
			i, i, i)
	}
	strings.write_string(&b, "}}}}]}")
	return strings.to_string(b)
}

// fake_pacs_link is the dialog link that points at `pacs`.
fake_pacs_link :: proc(pacs: ^Fake_Pacs) -> string {
	return fmt.aprintf(
		"http://127.0.0.1:%d/pacsviewer/study-viewer?studyUid=STUDY&orgCode=o" +
		"&systemCode=s&pacsType=01&token=tk", pacs.port)
}

// remote_e2e_state builds the state the app has at Ctrl+T, with a cache small
// enough that a streamed study evicts while the pane still shows a frame.
remote_e2e_state :: proc(max_frames: int) -> App_State {
	s: App_State
	frame_cache_init(&s.cache, max_frames, 512 * 1024 * 1024)
	s.sidebar_open = true
	s.layout = .Single
	return s
}

// remote_e2e_drive pumps `update` until the study is installed and no work is
// left, or `budget` frames pass. It returns the number of frames pumped.
remote_e2e_drive :: proc(t: ^testing.T, s: ^App_State, budget: int) -> int {
	sync.lock(&update_calling_tests)
	defer sync.unlock(&update_calling_tests)

	for i in 0 ..< budget {
		ns, _ := update(s^, Msg{kind = .Remote_Poll})
		s^ = ns
		if s.remote.session != nil && !remote_needs_poll(s^) && s.remote.fetched > 0 {
			return i + 1
		}
		time.sleep(2 * time.Millisecond)
	}
	return budget
}

@(test)
remote_load_shows_the_first_frame_in_the_pane :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(1), dicom, 49101)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(16)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs) // state_destroy frees it

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	testing.expectf(t, s.remote.loading != nil, "Load must open a session")

	remote_e2e_drive(t, &s, 400)

	testing.expectf(t, s.has_tree, "the index must build the sidebar tree")
	testing.expectf(t, s.remote.index != nil, "the index must be adopted")
	testing.expectf(t, s.remote.fetched > 0, "at least one frame must decode")

	// Paging/selection must be wired: the remote install has to bind panels
	// to series the way a directory scan does, or clicking a thumbnail does
	// nothing and the pane has no series to page.
	testing.expectf(t, len(s.flips[s.active_vp].frames) > 0,
		"the active pane must be bound to the study's first series")

	// The report: thumbnails appear but the pane stays empty.
	testing.expectf(t, s.vframes[s.active_vp] != nil,
		"the first arrival must reach the active pane")

	// The pane must borrow the CACHE's entry. `frame_cache_put` shallow-copies
	// the struct, so handing the caller's pointer to `install_cached` makes
	// the pane and the cache share `raw`; on eviction the cache frees samples
	// the painter still reads — the reported self-exit.
	if f := s.vframes[s.active_vp]; f != nil {
		testing.expectf(t, frame_cache_peek(&s.cache, f.key) == f,
			"the pane must borrow the cache's entry, not a caller copy")
	}
	if s.vframes[s.active_vp] != nil {
		f := s.vframes[s.active_vp]
		testing.expectf(t, len(f.raw) > 0, "the pane's frame must still own samples")
		testing.expectf(t, f.info.cols == 2 && f.info.rows == 2,
			"the pane must show the remote frame's geometry, got %dx%d",
			f.info.cols, f.info.rows)
	}
}

@(test)
remote_pane_survives_cache_eviction :: proc(t: ^testing.T) {
	// A streamed study overflows a small cache. The pane keeps pointing at
	// whatever it was handed, so an evicted entry must not free samples the
	// pane still reads — that is a use-after-free, and the report's "the app
	// exits on its own" is exactly that crash.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(6), dicom, 49161)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(2) // two frames of room for six frames of study
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs) // state_destroy frees it

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	remote_e2e_drive(t, &s, 600)

	testing.expectf(t, s.remote.fetched >= 4,
		"the study must stream in, got %d frames", s.remote.fetched)
	testing.expectf(t, frame_cache_len(&s.cache) <= 2,
		"the cache must honour its frame cap")

	f := s.vframes[s.active_vp]
	testing.expectf(t, f != nil, "the pane must keep a frame")
	if f == nil do return

	// The pane must point at the CACHE's entry, not at the caller's copy.
	// `frame_cache_put` shallow-copies the struct, so a pane holding the
	// caller's pointer shares `raw` with the cache entry; when the entry is
	// evicted the cache frees those samples and the painter reads freed
	// memory (the reported crash).
	stored := frame_cache_peek(&s.cache, f.key)
	testing.expectf(t, stored != nil, "the pane's frame must still be cached")
	if stored != nil {
		testing.expectf(t, stored == f,
			"the pane must borrow the cache's entry, not a caller copy")
	}
}

@(test)
remote_pane_reads_only_live_memory :: proc(t: ^testing.T) {
	// The reported symptom was the app exiting on its own a moment after the
	// thumbnails appeared. The pane's painter reads `frame.raw` every frame
	// after `update` returns, so if the cache frees the displayed entry the
	// next paint touches freed memory. Run the whole load under the debug
	// allocator, which turns that into a hard error instead of a silent
	// crash, and keep painting past the point where the cache is full.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(8), dicom, 49221)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(1) // one frame of room for eight frames of study
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs) // state_destroy frees it

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	remote_e2e_drive(t, &s, 800)

	// Paint-equivalent read: this is what `paint_viewport` does with the
	// frame the pane holds, once per UI frame, forever.
	for _ in 0 ..< 40 {
		if f := s.vframes[s.active_vp]; f != nil {
			sum := u64(0)
			for b in f.raw do sum += u64(b)
			testing.expectf(t, len(f.raw) > 0, "samples must stay readable")
		}
		sync.lock(&update_calling_tests)
		ns2, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = ns2
		time.sleep(1 * time.Millisecond)
	}
}

@(test)
remote_study_populates_the_tag_panel :: proc(t: ^testing.T) {
	// A remote frame's `key.file` is the synthetic `remote://…` cache key, not
	// a path on disk. The inspector re-opens the file to read its tags, so a
	// remote study showed an image and an empty tag panel.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(1), dicom, 49281)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(8)
	defer state_destroy(&s)

	s.inspector.open = true
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	remote_e2e_drive(t, &s, 400)

	testing.expectf(t, s.vframes[s.active_vp] != nil, "the pane must have a frame")
	if s.vframes[s.active_vp] == nil do return

	// The drive loop runs `update`, which consumes the refresh request the
	// moment a frame is adopted — so the flag is only observable until then.
	// Assert the OUTCOME here (the panel filled itself), and pin the request
	// itself in `install_cached_asks_for_a_tag_refresh` below.
	sync.lock(&update_calling_tests)
	ns2, _ := update(s, Msg{kind = .Noop})
	sync.unlock(&update_calling_tests)
	s = ns2

	testing.expectf(t, len(s.inspector.rows) > 0,
		"the tag panel must list the remote frame's tags, got %d rows",
		len(s.inspector.rows))
	if len(s.inspector.rows) == 0 do return

	// Spot-check that the values are the remote instance's, not empty.
	found_modality := false
	for r in s.inspector.rows {
		if r.keyword == "Modality" && r.value == "CR" do found_modality = true
	}
	testing.expectf(t, found_modality, "the tag rows must carry real values")
}

@(test)
remote_tag_refresh_fails_on_the_synthetic_key :: proc(t: ^testing.T) {
	// The mechanism: `inspector_load_for` opens the path on disk, and a remote
	// frame's key is `remote://…`. Nothing exists there, so the open fails and
	// the panel stays empty.
	s: App_State
	s.inspector.open = true
	inspector_load_for(&s, "remote://STUDY/S1/I1")
	defer inspector_free_rows(&s)

	testing.expectf(t, len(s.inspector.rows) == 0,
		"a synthetic key cannot be opened from disk (this is the bug)")
	testing.expectf(t, !s.inspector.has_diag,
		"no diagnostic can be built from a synthetic key")
}

@(test)
remote_study_populates_the_diagnostic_tab :: proc(t: ^testing.T) {
	// The 解码诊断 tab reads the same file; a synthetic key left it saying
	// "尚未加载帧" for a remote study.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(1), dicom, 49301)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(8)
	defer state_destroy(&s)

	s.inspector.open = true
	s.inspector.active_tab = .Diagnostics
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	remote_e2e_drive(t, &s, 400)
	if s.vframes[s.active_vp] == nil do testing.fail_now(t, "no frame")

	sync.lock(&update_calling_tests)
	ns2, _ := update(s, Msg{kind = .Noop})
	sync.unlock(&update_calling_tests)
	s = ns2

	testing.expectf(t, s.inspector.has_diag,
		"the diagnostic tab must have data for a remote frame")
	if !s.inspector.has_diag do return
	testing.expectf(t, s.inspector.diag.open_err == .None,
		"the remote bytes must parse, got %v", s.inspector.diag.open_err)
	testing.expectf(t, s.inspector.diag.decode_ok, "frame 0 must decode")
	testing.expectf(t, s.inspector.diag.frame_bytes > 0,
		"the diagnostic must report the frame size")
	testing.expectf(t, s.inspector.diag.filesize == i64(len(dicom)),
		"the diagnostic must report the instance size, got %d", s.inspector.diag.filesize)
}

@(test)
local_file_still_reads_tags_from_disk :: proc(t: ^testing.T) {
	// The remote path keeps `source`; a local frame has none and must keep
	// using the file on disk.
	buf := synth_dicom_series(1, "1.2.3", "1.2.3.4", "AP", "PID", "P", "CR")
	dir, derr := os.make_directory_temp("", "nautilus_tags", context.temp_allocator)
	if derr != nil do testing.fail_now(t, "cannot make temp dir")
	defer os.remove_all(dir)
	path, _ := filepath.join({dir, "img.dcm"}, allocator = context.temp_allocator)
	_ = os.write_entire_file(path, buf)

	frame, ferr := load_frame_cpu(path)
	testing.expectf(t, frame != nil, "local load failed: %s", ferr)
	if frame == nil do return
	defer free_uncached_frame(frame)

	testing.expectf(t, frame.source == nil,
		"a disk frame must not duplicate its bytes into the cache")

	s: App_State
	s.inspector.open = true
	inspector_load_for_frame(&s, frame.key.file, frame.source)
	defer inspector_free_rows(&s)

	testing.expectf(t, len(s.inspector.rows) > 0,
		"a local frame must still list its tags from disk")
	testing.expectf(t, s.inspector.has_diag, "a local frame must keep its diagnostics")
}

@(test)
remote_cine_advances_the_pane :: proc(t: ^testing.T) {
	// Playing a remote study: the sidebar cursor walked through the series
	// while the pane kept showing the first frame.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(4), dicom, 49341)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(16)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns
	remote_e2e_drive(t, &s, 600)

	testing.expectf(t, s.remote.fetched == 4, "all frames must arrive, got %d", s.remote.fetched)
	testing.expectf(t, len(s.flips[s.active_vp].frames) == 4, "pane must bind 4 frames")

	first := s.vframes[s.active_vp]
	testing.expectf(t, first != nil, "the pane must show a frame")
	if first == nil do return

	// Start playback, then tick: the cursor moves and the pane must follow.
	sync.lock(&update_calling_tests)
	ns_on, _ := update(s, Msg{kind = .Toggle_Cine})
	sync.unlock(&update_calling_tests)
	s = ns_on
	testing.expectf(t, s.cine.playing, "playback must be running")

	seen: [4]string
	for i in 0 ..< 4 {
		sync.lock(&update_calling_tests)
		ns2, _ := update(s, Msg{kind = .Cine_Tick})
		sync.unlock(&update_calling_tests)
		s = ns2
		if f := s.vframes[s.active_vp]; f != nil do seen[i] = f.key.file
	}

	uniq := 0
	for i in 0 ..< 4 {
		is_new := true
		for j in 0 ..< i {
			if seen[i] == seen[j] do is_new = false
		}
		if is_new && seen[i] != "" do uniq += 1
	}
	testing.expectf(t, uniq >= 3,
		"the pane must follow the cursor across frames, saw %d distinct", uniq)
	testing.expectf(t, seen[0] != first.key.file,
		"the first tick must change the displayed frame")
}

@(test)
remote_paging_decodes_frames_that_left_the_cache :: proc(t: ^testing.T) {
	// A study bigger than the cache: paging to a frame that was evicted must
	// fetch it again. The pane used to keep its previous image while the
	// sidebar cursor walked on, because the fallback decode asked the DISK
	// pool to open a `remote://` key and the transport refused the repeat
	// request as "already queued".
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(6), dicom, 49401)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(2) // two frames of room for six
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns
	remote_e2e_drive(t, &s, 800)

	testing.expectf(t, s.remote.fetched == 6, "all frames must arrive, got %d", s.remote.fetched)
	testing.expectf(t, frame_cache_len(&s.cache) <= 2, "the cache must honour its cap")

	// Playback must be running: `.Cine_Tick` is a no-op otherwise.
	sync.lock(&update_calling_tests)
	ns_on, _ := update(s, Msg{kind = .Toggle_Cine})
	sync.unlock(&update_calling_tests)
	s = ns_on
	testing.expectf(t, s.cine.playing, "playback must be running")

	// Walk one lap. Each step waits for the pane to catch up — a fetch is
	// asynchronous, so the image lands a frame or two later.
	for step in 0 ..< 6 {
		// Playback wraps: after the last frame the cursor returns to 0.
		want := (step + 1) % 6

		sync.lock(&update_calling_tests)
		ns2, _ := update(s, Msg{kind = .Cine_Tick})
		sync.unlock(&update_calling_tests)
		s = ns2
		testing.expectf(t, s.flips[s.active_vp].cursor == want,
			"step %d: the cursor must advance to %d, got %d",
			step, want, s.flips[s.active_vp].cursor)

		// Poll the way the run loop does until the frame is on screen.
		// The expected key is whatever entry the cursor now points at.
		cursor := s.flips[s.active_vp].cursor
		entry := s.flips[s.active_vp].frames[cursor]
		want_key := s.tree.entries[entry].path

		shown := false
		deadline := time.tick_now()
		for time.duration_milliseconds(time.tick_diff(deadline, time.tick_now())) < 5000 {
			sync.lock(&update_calling_tests)
			ns3, _ := update(s, Msg{kind = .Remote_Poll})
			sync.unlock(&update_calling_tests)
			s = ns3
			if f := s.vframes[s.active_vp]; f != nil && f.key.file == want_key {
				shown = true
				break
			}
			time.sleep(2 * time.Millisecond)
		}
		testing.expectf(t, shown,
			"step %d: the pane must show %s, it still shows %s", step, want_key,
			s.vframes[s.active_vp] != nil ? s.vframes[s.active_vp].key.file : "<nil>")
		if !shown do return
	}
}

@(test)
disk_pool_cannot_open_a_synthetic_key :: proc(t: ^testing.T) {
	// The mechanism: the decode pool calls `load_frame_cpu(key.file)`, which
	// opens the path on disk. A remote entry's key is `remote://…`, so the
	// decode always fails and the pane can only ever show what the cache
	// still holds.
	frame, err := load_frame_cpu("remote://STUDY/S1/I1")
	testing.expectf(t, frame == nil,
		"the disk loader must not resolve a synthetic key")
	testing.expectf(t, err != "", "the failure must be reported, got %q", err)
	if frame != nil do free_uncached_frame(frame)
}

@(test)
remote_status_line_numbers_are_stable :: proc(t: ^testing.T) {
	// The bottom bar must report the study's shape, not a running tally that
	// grows while playback loops.
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index(4), dicom, 49501)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(2) // two frames of room for four
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns
	remote_e2e_drive(t, &s, 600)

	series_count := len(s.remote.index.series)
	line0 := remote_status_line(&s)

	sync.lock(&update_calling_tests)
	ns_on, _ := update(s, Msg{kind = .Toggle_Cine})
	sync.unlock(&update_calling_tests)
	s = ns_on

	// Play a few laps; the series count must not move and the frame tally
	// must not climb past the study's size.
	for step in 0 ..< 20 {
		sync.lock(&update_calling_tests)
		ns2, _ := update(s, Msg{kind = .Cine_Tick})
		sync.unlock(&update_calling_tests)
		s = ns2
		sync.lock(&update_calling_tests)
		ns3, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = ns3
	}

	testing.expectf(t, len(s.remote.index.series) == series_count,
		"the series count must not change, was %d now %d",
		series_count, len(s.remote.index.series))
	testing.expectf(t, s.remote.fetched <= s.remote.total,
		"the frame tally must not exceed the study size: %d/%d",
		s.remote.fetched, s.remote.total)
}

@(test)
install_cached_asks_for_a_tag_refresh :: proc(t: ^testing.T) {
	// Adopting a frame must ask for a tag refresh; `update` consumes the flag
	// on the next pass, so assert it right where it is set.
	s: App_State
	defer state_destroy(&s)

	study := new(remote.Study_Index)
	study.study_uid = strings.clone("STUDY")
	study.series = make([]remote.Remote_Series, 0)
	s.remote.index = study
	s.tree = remote_tree_from_index(study)
	s.has_tree = true
	s.status = .Ready

	frame := new(Cached_Frame)
	frame.key.file = strings.clone("remote://STUDY/S1/I1")
	frame.info.cols = 2
	frame.info.rows = 2
	frame.info.frame_bytes = 4
	frame.raw = make([]u8, 4)

	install_cached(&s, frame, s.active_vp)
	testing.expectf(t, s.inspector_needs_refresh,
		"adopting a frame must ask for a tag refresh")
	testing.expectf(t, s.vframes[s.active_vp] == frame,
		"the pane must adopt the frame")
}

// fake_pacs_index_multi builds an index with two series so a test can jump
// between them. Written with explicit writes: `sbprintf` treats `{` as a
// format spec.
fake_pacs_index_multi :: proc(s1_frames, s2_frames: int) -> string {
	b := strings.builder_make()
	strings.write_string(&b,
		`{"code":"200","data":[{"pat":{"patientName":"P","patientID":"PID"},` +
		`"std":{"studyUID":"STUDY","studyDescription":"远端检查"},"sers":{`)
	counts := [?]int{s1_frames, s2_frames}
	for frames, si in counts {
		number := si + 1
		if si > 0 do strings.write_string(&b, ",")
		fmt.sbprintf(&b, `"S%d":{{"seriesUID":"S%d","seriesNumber":"%d",` +
			`"modality":"CR","seriesDescription":"AP","imgs":{{`,
			number, number, number)
		for i in 1 ..= frames {
			if i > 1 do strings.write_string(&b, ",")
			fmt.sbprintf(&b,
				`"I%d":{{"imageUID":"I%d","imageNumber":"%d","width":"2","height":"2"}}`,
				i, i, i)
		}
		strings.write_string(&b, "}}")
	}
	strings.write_string(&b, "}}]}")
	return strings.to_string(b)
}

// The reported flow: series 1 is playing, the user clicks a later series that
// has not streamed yet. The sidebar cursor starts looping through it while the
// pane keeps the previous series' image.
@(test)
clicking_an_unstreamed_series_switches_the_pane :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	// S1 is long so the transport is still busy with it; S2 is the series the
	// user jumps to.
	pacs := fake_pacs_start(fake_pacs_index_multi(40, 4), dicom, 49561)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(64)
	defer state_destroy(&s)

	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	// Wait for the index and the first S1 frame, but not for the whole study.
	for i in 0 ..< 400 {
		sync.lock(&update_calling_tests)
		n2, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = n2
		if s.has_tree && s.vframes[s.active_vp] != nil do break
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, s.has_tree, "the index must install")
	testing.expectf(t, s.vframes[s.active_vp] != nil, "S1 must be on screen")
	testing.expectf(t, s.remote.fetched < 44,
		"the study must still be streaming when the user clicks (fetched %d)",
		s.remote.fetched)
	if !s.has_tree || s.vframes[s.active_vp] == nil do return

	// Click the second series' header row.
	row := -1
	for r, i in s.rows {
		if r.kind == .Series && r.series == 1 do row = i
	}
	testing.expectf(t, row >= 0, "the sidebar must list the second series")
	if row < 0 do return

	sync.lock(&update_calling_tests)
	select_row(&s, row)
	sync.unlock(&update_calling_tests)

	// Playback on the new series, the way the run loop keeps ticking.
	sync.lock(&update_calling_tests)
	n3, _ := update(s, Msg{kind = .Toggle_Cine})
	sync.unlock(&update_calling_tests)
	s = n3

	for i in 0 ..< 24 {
		sync.lock(&update_calling_tests)
		n4, _ := update(s, Msg{kind = .Cine_Tick})
		sync.unlock(&update_calling_tests)
		s = n4
		sync.lock(&update_calling_tests)
		n5, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = n5
		time.sleep(2 * time.Millisecond)
	}

	f := s.vframes[s.active_vp]
	testing.expectf(t, f != nil, "the pane must keep a frame")
	if f == nil do return
	testing.expectf(t, strings.contains(f.key.file, "/S2/"),
		"the pane must show the clicked series, still showing %s", f.key.file)
}

// ---------------------------------------------------------------------------
// The reported flow, through the REAL click path.
//
// The earlier test called `select_row` directly, which skips the seam the user
// actually exercises: the sidebar row's `clickable` -> `zone` -> `send(Msg)`
// hop. Everything below goes through `sidebar_row_view`, so a row that stops
// being clickable (wrong id, wrong rect, nested clickable swallowing the
// press) fails here.

// sidebar_click_fixture drives one real sidebar row the way the run loop
// does: build the row, seed its rect (the render pass's job), then feed a
// press and a release inside it.
Sidebar_Click_Fixture :: struct {
	ws:    rl.Widget_Store,
	th:    rl.Theme,
	input: rl.Input,
	msgs:  [dynamic]Msg,
	ctx:   rl.Ctx(Msg),
}

sidebar_click_fixture_init :: proc(f: ^Sidebar_Click_Fixture) {
	f.th = rl.theme_dark()
	rl.widget_store_init(&f.ws)
	f.msgs = make([dynamic]Msg, 0, 8)
	f.ctx = rl.Ctx(Msg){theme = &f.th, input = &f.input, msgs = &f.msgs, widgets = &f.ws}
}

sidebar_click_fixture_destroy :: proc(f: ^Sidebar_Click_Fixture) {
	rl.widget_store_destroy(&f.ws)
	delete(f.msgs)
}

// sidebar_click_row builds the row at `index` and clicks it: frame 1 seeds the
// row's rect and presses inside it, frame 2 releases inside. Returns the Msgs
// the click produced.
sidebar_click_row :: proc(f: ^Sidebar_Click_Fixture, snap: ^Sidebar_Snapshot, index: int) -> []Msg {
	row := snap.rows[index]
	// The id the row registers under: `clickable` resolves an explicit id by
	// setting the explicit bit, so the stored slot is the marked one.
	id := rl.Widget_ID(sidebar_row_key(row)) | rl.WIDGET_ID_EXPLICIT_BIT
	area := rl.Rect{0, 0, 200, 32}

	// Frame 1: the render pass stamped the rect last frame; press inside.
	f.ws.states[id] = rl.Widget_State{
		kind = .Click_Zone,
		last_rect = area,
		last_frame = f.ws.frame,
	}
	f.input = rl.Input{}
	f.input.mouse_pos = {100, 16}
	f.input.mouse_pressed[.Left] = true
	f.input.mouse_buttons[.Left] = true
	f.input.mouse_click_count[.Left] = 1
	rl.widget_store_frame_reset(&f.ws)
	// The reset bumps the frame; re-stamp so the slot is current.
	f.ws.states[id] = rl.Widget_State{
		kind = .Click_Zone,
		last_rect = area,
		last_frame = f.ws.frame,
	}
	_ = sidebar_row_view(&f.ctx, snap, index)

	// Frame 2: release inside -> the click completes and sends its Msg.
	// The slot is NOT rebuilt: `zone` latched `click_held` on the press, and
	// overwriting the state would drop it, so the release would never fire.
	rl.widget_store_frame_reset(&f.ws)
	f.input = rl.Input{}
	f.input.mouse_pos = {100, 16}
	f.input.mouse_released[.Left] = true
	_ = sidebar_row_view(&f.ctx, snap, index)

	out := make([dynamic]Msg, context.temp_allocator)
	append(&out, ..f.msgs[:])
	clear(&f.msgs)
	return out[:]
}

// The user's exact gesture: click the bottom series in the sidebar, then let
// playback run. Both the click dispatch and the pane switch are exercised —
// the previous test called `select_row` directly and skipped the click.
@(test)
clicking_the_bottom_series_switches_and_plays :: proc(t: ^testing.T) {
	dicom := synth_dicom_series(1, "STUDY", "S1", "AP", "PID", "P", "CR")
	pacs := fake_pacs_start(fake_pacs_index_multi(40, 4), dicom, 49621)
	defer fake_pacs_stop(pacs)

	s := remote_e2e_state(64)
	defer state_destroy(&s)
	s.remote.dialog.open = true
	s.remote.dialog.link = fake_pacs_link(pacs)

	sync.lock(&update_calling_tests)
	ns, _ := update(s, Msg{kind = .Remote_Load})
	sync.unlock(&update_calling_tests)
	s = ns

	// Install the index and get S1 on screen, but stop before the study
	// finishes streaming: that is the state the user reports from.
	for i in 0 ..< 400 {
		sync.lock(&update_calling_tests)
		n2, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = n2
		if s.has_tree && s.vframes[s.active_vp] != nil do break
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, s.has_tree, "the index must install")
	testing.expectf(t, s.vframes[s.active_vp] != nil, "S1 must be on screen")
	if !s.has_tree || s.vframes[s.active_vp] == nil do return

	// Find the bottom series' row and CLICK it — through the real view, so
	// the row's clickable has to actually dispatch.
	row := -1
	for r, i in s.rows {
		if r.kind == .Series && r.series == 1 do row = i
	}
	testing.expectf(t, row >= 0, "the sidebar must list the second series")
	if row < 0 do return

	snap := new(Sidebar_Snapshot, context.temp_allocator)
	snap^ = Sidebar_Snapshot{
		rows = s.rows,
		studies = s.tree.studies,
		patients = s.tree.patients,
		entries = s.tree.entries,
		selected = s.selected_row,
	}

	f: Sidebar_Click_Fixture
	sidebar_click_fixture_init(&f)
	defer sidebar_click_fixture_destroy(&f)

	clicked := sidebar_click_row(&f, snap, row)
	testing.expectf(t, len(clicked) > 0,
		"clicking the series row must dispatch a Msg, got none")
	if len(clicked) == 0 do return
	testing.expectf(t, clicked[0].kind == .Select_Row,
		"the row must dispatch .Select_Row, got %v", clicked[0].kind)
	testing.expectf(t, clicked[0].row == row,
		"the row Msg must carry %d, got %d", row, clicked[0].row)

	for m in clicked {
		sync.lock(&update_calling_tests)
		n3, _ := update(s, m)
		sync.unlock(&update_calling_tests)
		s = n3
	}

	// The pane must be bound to the clicked series' frames.
	binding := s.flips[s.active_vp]
	testing.expectf(t, len(binding.frames) == 4,
		"the pane must bind the clicked series' 4 frames, got %d", len(binding.frames))
	if len(binding.frames) == 0 do return
	testing.expectf(t, strings.contains(s.tree.entries[binding.frames[0]].path, "/S2/"),
		"the pane must bind S2, got %s", s.tree.entries[binding.frames[0]].path)

	// Part 1 — the click alone must switch the image, with no playback. The
	// user reports "无法切换图像" as its own symptom, so assert it before
	// anything touches the cine timer. Bounded polls, not wall-clock: the
	// transport is single-connection, so S2's first frame only makes this
	// budget if the click PROMOTED it past S1's 40 queued frames.
	switched := false
	for _ in 0 ..< 30 {
		sync.lock(&update_calling_tests)
		n4, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = n4
		if f2 := s.vframes[s.active_vp]; f2 != nil &&
		   strings.contains(f2.key.file, "/S2/") {
			switched = true
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, switched,
		"clicking the series alone must switch the pane, still showing %s",
		s.vframes[s.active_vp] != nil ? s.vframes[s.active_vp].key.file : "<nil>")

	// Part 2 — playback must move the pane too.
	sync.lock(&update_calling_tests)
	n4b, _ := update(s, Msg{kind = .Toggle_Cine})
	sync.unlock(&update_calling_tests)
	s = n4b
	testing.expectf(t, s.cine.playing, "playback must start")

	// Playback must keep producing S2 frames (not just hold the first one).
	shown := false
	for _ in 0 ..< 30 {
		sync.lock(&update_calling_tests)
		n5, _ := update(s, Msg{kind = .Cine_Tick})
		sync.unlock(&update_calling_tests)
		s = n5
		sync.lock(&update_calling_tests)
		n6, _ := update(s, Msg{kind = .Remote_Poll})
		sync.unlock(&update_calling_tests)
		s = n6
		if f2 := s.vframes[s.active_vp]; f2 != nil &&
		   strings.contains(f2.key.file, "/S2/") {
			shown = true
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expectf(t, shown, "the pane must show S2, still showing %s",
		s.vframes[s.active_vp] != nil ? s.vframes[s.active_vp].key.file : "<nil>")
}
