package remote

import "core:fmt"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// The session wires the index request and the fetch pool behind one handle
// (spec §3.2). Proven against a localhost server that answers the index
// path with JSON and instance paths with fake DICOM bytes.

Route_Server :: struct {
	socket: net.TCP_Socket,
	port:   int,
	thread: ^thread.Thread,
	stop:   bool,
	lock:   sync.Mutex,
	index:  string,
	dicom:  string,
	hits:   int,
}

route_server_start :: proc(index, dicom: string, base: int) -> ^Route_Server {
	rs := new(Route_Server)
	rs.index = index
	rs.dicom = dicom

	for p in base ..< base + 20 {
		sock, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = p})
		if err == nil {
			rs.socket = sock
			rs.port = p
			break
		}
	}
	if rs.port == 0 do panic("route server: no free port")

	rs.thread = thread.create(proc(t: ^thread.Thread) {
		rs := cast(^Route_Server)t.data
		for {
			sync.lock(&rs.lock)
			stop := rs.stop
			sync.unlock(&rs.lock)
			if stop do return

			client, _, cerr := net.accept_tcp(rs.socket)
			if cerr != nil do continue

			conn := thread.create(proc(ct: ^thread.Thread) {
				ctx := cast(^Route_Conn)ct.data
				defer free(ctx)
				buf: [8192]u8
				n, _ := net.recv_tcp(ctx.client, buf[:])
				req := string(buf[:max(n, 0)])

				// The index request carries "/study/json/index"; anything
				// else is an instance download.
				body := ctx.rs.dicom
				if contains(req, "/study/json/index") do body = ctx.rs.index

				sync.lock(&ctx.rs.lock)
				ctx.rs.hits += 1
				sync.unlock(&ctx.rs.lock)

				head := fmt.aprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(body))
				_, _ = net.send_tcp(ctx.client, transmute([]u8)head)
				_, _ = net.send_tcp(ctx.client, transmute([]u8)body)
				net.close(ctx.client)
			})
			rc := new(Route_Conn)
			rc^ = Route_Conn{rs = rs, client = client}
			conn.data = rc
			thread.start(conn)
			thread.destroy(conn)
		}
	})
	rs.thread.data = rs
	thread.start(rs.thread)
	return rs
}

Route_Conn :: struct {
	rs:     ^Route_Server,
	client: net.TCP_Socket,
}

route_server_stop :: proc(rs: ^Route_Server) {
	sync.lock(&rs.lock)
	rs.stop = true
	sync.unlock(&rs.lock)
	if p, e := net.dial_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = rs.port}); e == nil {
		net.close(p)
	}
	thread.join(rs.thread)
	thread.destroy(rs.thread)
	net.close(rs.socket)
	free(rs)
}

contains :: proc(haystack, needle: string) -> bool {
	if len(needle) > len(haystack) do return false
	for i in 0 ..= len(haystack) - len(needle) {
		if haystack[i:i + len(needle)] == needle do return true
	}
	return false
}

SESSION_INDEX :: `{"code":"200","data":[{"pat":{"patientName":"P"},"std":{"studyUID":"STUDY"},
 "sers":{"S1":{"seriesUID":"S1","seriesNumber":"1","imgs":{
   "I1":{"imageUID":"I1","imageNumber":"1","width":"4","height":"4"},
   "I2":{"imageUID":"I2","imageNumber":"2","width":"4","height":"4"}}}}}]}`

@(test)
session_opens_and_reports_the_index :: proc(t: ^testing.T) {
	rs := route_server_start(SESSION_INDEX, "DICOMBYTES", 48001)
	defer route_server_stop(rs)

	h, err := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	testing.expect_value(t, err, Session_Error.None)

	// The index arrives asynchronously; wait for it before touching state.
	ev := session_wait(h, 5000)
	testing.expect_value(t, ev.kind, Event_Kind.Index_Ready)
	testing.expect(t, ev.study != nil)
	testing.expect_value(t, ev.study.study_uid, "STUDY")
	testing.expect_value(t, len(ev.study.series), 1)
	testing.expect_value(t, len(ev.study.series[0].images), 2)
	session_close(h)
}

@(test)
session_fetches_requested_frames :: proc(t: ^testing.T) {
	rs := route_server_start(SESSION_INDEX, "DICOMBYTES", 48021)
	defer route_server_stop(rs)

	h, _ := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	idx_ev := session_wait(h, 5000)
	testing.expect_value(t, idx_ev.kind, Event_Kind.Index_Ready)

	testing.expect(t, session_request(h, "S1", "I2", .Visible))
	ev := session_wait(h, 5000)
	testing.expect_value(t, ev.kind, Event_Kind.Frame_Ready)
	testing.expect_value(t, ev.image_uid, "I2")
	testing.expect_value(t, string(ev.bytes), "DICOMBYTES")
	delete(ev.bytes)
	session_close(h)
}

@(test)
session_prefetch_queues_a_whole_series :: proc(t: ^testing.T) {
	rs := route_server_start(SESSION_INDEX, "D", 48041)
	defer route_server_stop(rs)

	h, _ := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	_ = session_wait(h, 5000)

	// The visible frame is I2; prefetch puts it first and its neighbour next.
	queued := session_prefetch(h, "S1", "I2")
	testing.expect_value(t, queued, 2)

	// Both frames come back; with 6 workers the completion order is not
	// guaranteed, only that the visible frame was queued first.
	got := make(map[string]bool)
	for _ in 0 ..< 2 {
		ev := session_wait(h, 5000)
		testing.expect_value(t, ev.kind, Event_Kind.Frame_Ready)
		got[ev.image_uid] = true
		delete(ev.bytes)
	}
	testing.expect(t, got["I2"])
	testing.expect(t, got["I1"])
	session_close(h)
}

@(test)
session_reports_index_failure :: proc(t: ^testing.T) {
	rs := route_server_start(`{"code":"401","message":"token expired","data":[]}`, "D", 48061)
	defer route_server_stop(rs)

	h, err := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	testing.expect_value(t, err, Session_Error.None)

	// The index arrives asynchronously; wait for it before touching state.
	ev := session_wait(h, 5000)
	testing.expect_value(t, ev.kind, Event_Kind.Failed)
	testing.expect(t, len(ev.err) > 0)
	session_close(h)
}

@(test)
session_close_is_safe_and_silences_events :: proc(t: ^testing.T) {
	rs := route_server_start(SESSION_INDEX, "D", 48081)
	defer route_server_stop(rs)

	h, _ := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	_ = session_wait(h, 5000)
	session_close(h)

	// After close there is nothing to poll, and no crash from a late worker.
	ev := session_wait(h, 50)
	testing.expect_value(t, ev.kind, Event_Kind.None)
	time.sleep(80 * time.Millisecond)
}

@(test)
session_pending_tracks_work_left :: proc(t: ^testing.T) {
	// The UI polls while this is true. A session with its index still in
	// flight, an active connection, queued frames, or results waiting to be
	// picked up must all keep the pump alive; an idle one must let it stop.
	h: Session
	testing.expect(t, session_pending(&h))

	h.index_done = true
	testing.expectf(t, !session_pending(&h), "a finished, idle session needs no poll")

	h.queue = make([dynamic]Fetch_Job)
	append(&h.queue, Fetch_Job{series_uid = "S", image_uid = "I"})
	testing.expect(t, session_pending(&h))
	clear(&h.queue)

	h.ready = make([dynamic]Fetch_Result)
	append(&h.ready, Fetch_Result{series_uid = "S", image_uid = "I", err = .Recv})
	testing.expect(t, session_pending(&h))
	clear(&h.ready)

	testing.expectf(t, !session_pending(nil), "nil is idle")
}

@(test)
session_request_promotes_a_queued_frame :: proc(t: ^testing.T) {
	// The bulk queue asks for every frame at .Rest in series order. A later
	// .Visible request for one of them must move it to the front — clicking
	// a series that has not streamed yet depends on it.
	rs := route_server_start(SESSION_INDEX, "D", 48101)
	defer route_server_stop(rs)

	h, _ := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	defer session_close(h)
	_ = session_wait(h, 5000) // index

	testing.expect(t, session_request(h, "S1", "I1", .Rest))
	testing.expect(t, session_request(h, "S1", "I2", .Rest))
	testing.expect(t, session_request(h, "S1", "I1", .Visible),
		"an already-queued frame must be promotable")
	testing.expect(t, len(h.queue) == 2, "promotion must not duplicate the job")

	// The promoted job is now first.
	testing.expectf(t, h.queue[0].image_uid == "I1" && h.queue[0].priority == .Visible,
		"the promoted job must lead the queue, got %s/%v",
		h.queue[0].image_uid, h.queue[0].priority)

	// A lower-urgency request must not demote it.
	testing.expect(t, !session_request(h, "S1", "I1", .Near),
		"a weaker request must not demote")
	testing.expect_value(t, h.queue[0].priority, Fetch_Priority.Visible)
}
