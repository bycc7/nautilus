package remote

// The session drives one non-blocking socket at a time from the caller's
// thread. There is no worker thread and therefore no cross-thread ownership:
// every byte is allocated and freed by the thread that owns the session.
//
// This replaced a threaded design whose memory crossed thread boundaries —
// arena-allocated bodies freed elsewhere corrupted the heap, which surfaced
// as intermittent segmentation faults. A state machine is also what the app
// wants: `poll` is called once per frame and never blocks.

import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

Session_Error :: enum u8 {
	None,
	Bad_Endpoint,
}

// Conn is one in-flight HTTP request. Exactly one is active per session at
// a time, which keeps the state machine small and the ordering obvious.
Conn :: struct {
	socket:   net.TCP_Socket,
	active:   bool,
	request:  string, // owned; the bytes already written
	sent:     int,
	buf:      [dynamic]u8, // owned; response bytes accumulated so far
	// tag identifies what this request is for, so the finished body can be
	// routed: "" for the index, "series/image" for a frame.
	series_uid: string,
	image_uid:  string,
	// dedupe_released latches the release of `Session.requested`, so the
	// entry is dropped exactly once per request.
	dedupe_released: bool,
}

Session :: struct {
	endpoint: Endpoint,
	// index request state
	index_done:     bool,
	index_reported: bool,
	index_failed: bool,
	index_err:    string, // owned
	study:        ^Study_Index,
	// frame queue: what to fetch, in priority order
	queue:        [dynamic]Fetch_Job,
	requested:    map[string]bool,
	// the one active connection
	conn:         Conn,
	// finished frame results awaiting pickup
	ready:        [dynamic]Fetch_Result,
	fetched:      int,
	closed:       bool,
	// throttle: don't spin the socket faster than this
	last_pump:    time.Tick,
}

// session_open parses nothing — the caller passes an Endpoint from
// parse_link — and issues the index request immediately.
session_open :: proc(ep: Endpoint) -> (h: ^Session, err: Session_Error) {
	if ep.host == "" || ep.study_uid == "" do return nil, .Bad_Endpoint

	h = new(Session)
	h.endpoint = ep
	h.requested = make(map[string]bool)
	session_start_index(h)
	return h, .None
}

// session_start_index opens the socket and writes the request.
session_start_index :: proc(h: ^Session) {
	host := h.endpoint.host
	endpoint, ok := net.parse_endpoint(host)
	if !ok {
		h.index_done = true
		h.index_failed = true
		h.index_err = "服务器地址无效"
		return
	}
	if endpoint.port == 0 do endpoint.port = 80

	sock, cerr := net.dial_tcp(endpoint)
	if cerr != nil {
		h.index_done = true
		h.index_failed = true
		h.index_err = "无法连接服务器"
		return
	}
	// Non-blocking from here on: the main thread never waits on the wire.
	_ = net.set_blocking(sock, false)

	req := build_request(h.endpoint, index_path(h.endpoint))
	h.conn = Conn{
		socket = sock,
		active = true,
		request = req,
	}
}

// build_request renders a GET with the four hospital headers.
build_request :: proc(ep: Endpoint, path: string) -> string {
	return concat_paths("GET ", path, " HTTP/1.1\r\nHost: ", ep.host,
		"\r\nOrgCode: ", ep.org_code,
		"\r\nSystemCode: ", ep.system_code,
		"\r\nPacstype: ", ep.pacs_type,
		"\r\nToken: ", ep.token,
		"\r\nConnection: close\r\n\r\n")
}

// session_poll advances the state machine once. The caller invokes it every
// frame; it never blocks.
session_poll :: proc(h: ^Session) -> (Event, bool) {
	if h == nil || h.closed do return {}, false

	// Finished frames first: they are what the UI wants.
	if len(h.ready) > 0 {
		res := h.ready[0]
		ordered_remove(&h.ready, 0)
		ev := Event{series_uid = res.series_uid, image_uid = res.image_uid}
		if res.ok {
			ev.kind = .Frame_Ready
			ev.bytes = res.bytes
		} else {
			ev.kind = .Failed
			ev.err = http_error_text(res.err)
		}
		return ev, true
	}

	// Index completion surfaces exactly once. The study leaves the session
	// here: the caller adopts it, and the session must forget it or
	// `session_close` frees the same allocation a second time (a double free
	// that killed the app right after a remote study's thumbnails appeared).
	if h.index_done && !h.index_reported {
		h.index_reported = true
		if h.index_failed {
			return Event{kind = .Failed, err = h.index_err}, true
		}
		study := h.study
		h.study = nil
		return Event{kind = .Index_Ready, study = study}, true
	}

	// Advance the active request.
	if h.conn.active {
		session_advance_conn(h)
	}

	// Otherwise start the next queued frame.
	if !h.conn.active && len(h.queue) > 0 {
		job := h.queue[0]
		ordered_remove(&h.queue, 0)
		session_start_frame(h, job)
	}
	return {}, false
}

// session_advance_conn performs one non-blocking read/write step.
session_advance_conn :: proc(h: ^Session) {
	c := &h.conn

	// Write whatever is still unsent.
	for c.sent < len(c.request) {
		n, err := net.send_tcp(c.socket, transmute([]u8)c.request[c.sent:])
		if err != nil {
			if err == .Would_Block do return
			session_finish_conn(h, false, .Send)
			return
		}
		if n <= 0 do return
		c.sent += n
	}

	// Read. A non-blocking socket reports "nothing yet" in several ways
	// (Would_Block, Interrupted, even None with n == 0); only a closed
	// connection or a hard error ends the request.
	chunk: [64 * 1024]u8
	for {
		n, rerr := net.recv_tcp(c.socket, chunk[:])
		if n > 0 {
			append(&c.buf, ..chunk[:n])
			continue
		}
		#partial switch rerr {
		case .Connection_Closed:
			session_finish_conn(h, true, .None)
			return
		case .Would_Block, .Interrupted, .None:
			// The body may already be complete even though the peer has not
			// closed: a Content-Length response is finished the moment the
			// announced bytes are in hand.
			if response_complete(c.buf[:]) {
				session_finish_conn(h, true, .None)
			}
			return
		case:
			session_finish_conn(h, false, .Recv)
			return
		}
	}
}

// index_message_from_body pulls the server's "message" field out of an
// error body, so the dialog shows the real reason instead of a status code.
index_message_from_body :: proc(body: []u8) -> string {
	if len(body) == 0 do return ""
	v, perr := json_parse_message(body)
	if perr != .None do return ""
	return v
}

// response_complete reports whether the buffered bytes hold a whole
// response: headers plus the announced body length.
response_complete :: proc(raw: []u8) -> bool {
	head_end := find_double_crlf(raw)
	if head_end < 0 do return false
	res, err := parse_response(raw)
	if err != .None do return false
	// parse_response already rejects short Content-Length bodies.
	if res.body == nil do return false
	cl := header_value(res.headers, "content-length")
	if cl != "" do return true
	// No length: the real hospital server answers with
	// Transfer-Encoding: chunked and Connection: keep-alive, so EOF never
	// comes. A chunked body is complete at its terminating zero chunk.
	if strings.contains(header_value(res.headers, "transfer-encoding"), "chunked") {
		return chunked_complete(raw)
	}
	return false
}

// session_finish_conn closes the socket and routes the body.
session_finish_conn :: proc(h: ^Session, complete: bool, err: Http_Error) {
	c := &h.conn
	net.close(c.socket)
	c.active = false

	is_index := c.series_uid == ""

	// The dedupe entry belongs to the request, not to the session: keeping it
	// after the request finished meant a frame could be fetched at most once
	// ever. Paging back to a frame the cache had evicted then asked for it
	// again, got `false` from `session_request`, and the pane stayed on the
	// previous image while the sidebar cursor kept moving.
	if !is_index && !c.dedupe_released {
		c.dedupe_released = true
		delete_key(&h.requested, concat_paths(c.series_uid, "/", c.image_uid))
	}
	if !complete {
		if is_index {
			h.index_done = true
			h.index_failed = true
			h.index_err = http_error_text(err)
		} else {
			append(&h.ready, Fetch_Result{series_uid = c.series_uid,
				image_uid = c.image_uid, err = err})
		}
		session_reset_conn(c)
		return
	}

	res, perr := parse_response(c.buf[:])
	if perr != .None {
		if is_index {
			h.index_done = true
			h.index_failed = true
			h.index_err = http_error_text(perr)
		} else {
			append(&h.ready, Fetch_Result{series_uid = c.series_uid,
				image_uid = c.image_uid, err = perr})
		}
		session_reset_conn(c)
		return
	}

	if is_index {
		h.index_done = true
		if res.status != 200 {
			h.index_failed = true
			// A 401 body carries the server's own reason; prefer it over a
			// bare status code so the dialog can say "token expired".
			msg := index_message_from_body(res.body)
			h.index_err = msg != "" ? msg : concat_paths("索引请求返回 HTTP ", itoa_int(res.status))
			session_reset_conn(c)
			return
		}
		idx, ierr := parse_index(res.body)
		if ierr != .None {
			h.index_failed = true
			msg := index_error_text(ierr)
			h.index_err = msg != "" ? msg : "索引读取失败"
			session_reset_conn(c)
			return
		}
		study := new(Study_Index)
		study^ = idx
		h.study = study
		session_reset_conn(c)
		return
	}

	// A frame body: hand the bytes over as-is. `res.body` is a slice of
	// `c.buf`, and `session_reset_conn` frees `c.buf` on the way out — so the
	// bytes must be moved off it first. Handing over the alias meant the UI
	// read (and freed) memory the connection had already released, which is
	// the double free behind "the app exits by itself" right after a remote
	// study's thumbnails appeared.
	if res.status == 200 {
		body := res.body
		if len(body) > 0 {
			detached := make([]u8, len(body))
			copy(detached, body)
			body = detached
		}
		append(&h.ready, Fetch_Result{
			ok = true,
			series_uid = c.series_uid,
			image_uid = c.image_uid,
			bytes = body,
		})
	} else {
		append(&h.ready, Fetch_Result{
			series_uid = c.series_uid,
			image_uid = c.image_uid,
			err = .Recv,
		})
	}
	h.fetched += 1
	session_reset_conn(c)
}

session_reset_conn :: proc(c: ^Conn) {
	if c.request != "" do delete(c.request)
	if c.buf != nil do delete(c.buf)
	c^ = Conn{}
}

// session_start_frame opens the next instance request.
session_start_frame :: proc(h: ^Session, job: Fetch_Job) {
	host := h.endpoint.host
	endpoint, ok := net.parse_endpoint(host)
	if !ok do return
	if endpoint.port == 0 do endpoint.port = 80

	sock, cerr := net.dial_tcp(endpoint)
	if cerr != nil {
		append(&h.ready, Fetch_Result{series_uid = job.series_uid,
			image_uid = job.image_uid, err = .Connect})
		return
	}
	_ = net.set_blocking(sock, false)

	// `instance_path` allocates; `build_request` copies it into the request
	// string, so the path must be freed here. Passing it inline leaked one
	// URL per fetched instance — the largest single source of the suite's
	// leak report.
	path := instance_path(h.endpoint, job.series_uid, job.image_uid)
	request := build_request(h.endpoint, path)
	delete(path)

	h.conn = Conn{
		socket = sock,
		active = true,
		request = request,
		series_uid = job.series_uid,
		image_uid = job.image_uid,
	}
}

// session_request queues one frame. Returns false when it is already queued.
//
// A frame that is already queued but not yet in flight is PROMOTED when the
// caller asks for it sooner: `remote_queue_all` asks for every frame of a
// study at `.Rest`, in series order, so a series at the bottom of the sidebar
// sits behind everything above it. When the user clicks that series, the pane
// needs its first frame now — dropping the request as "already queued" left
// the pane showing the previous series while the transport worked through the
// backlog. Promoting in place (never demoting) moves it to the front of its
// requested_has answers "is this instance already queued or in flight?"
// without building the map key. The key is "series/image"; both halves are
// matched against the entries' own strings, so nothing is allocated on the
// common (already-requested) path.
@(private)
requested_has :: proc(h: ^Session, series_uid, image_uid: string) -> bool {
	want := len(series_uid) + 1 + len(image_uid)
	for k in h.requested {
		if len(k) != want do continue
		if !strings.has_prefix(k, series_uid) do continue
		if k[len(series_uid)] != '/' do continue
		if k[len(series_uid) + 1:] == image_uid do return true
	}
	return false
}

// new priority class instead.
session_request :: proc(h: ^Session, series_uid, image_uid: string,
	priority: Fetch_Priority) -> bool {
	if h == nil do return false
	// Probe before building the key: `concat_paths` allocates, and the
	// early-return paths (already queued, already in flight) discarded that
	// allocation — one small leak per redundant request, and paging plus
	// prefetching generate those by the thousand.
	if requested_has(h, series_uid, image_uid) {
		for &job in h.queue {
			if job.series_uid != series_uid || job.image_uid != image_uid do continue
			if u8(priority) < u8(job.priority) {
				job.priority = priority
				insertion_sort_jobs(h.queue[:])
				return true
			}
			return false // already queued at least this urgently
		}
		return false // in flight or finished; it will arrive
	}
	key := concat_paths(series_uid, "/", image_uid)
	h.requested[key] = true

	append(&h.queue, Fetch_Job{
		endpoint = h.endpoint,
		series_uid = series_uid,
		image_uid = image_uid,
		priority = priority,
	})
	insertion_sort_jobs(h.queue[:])
	return true
}

session_prefetch :: proc(h: ^Session, series_uid, visible_uid: string) -> int {
	if h == nil || h.study == nil do return 0
	series := find_series(h.study, series_uid)
	if series == nil do return 0

	n := 0
	visible_at := -1
	for img, i in series.images do if img.uid == visible_uid do visible_at = i
	if visible_at >= 0 {
		if session_request(h, series_uid, series.images[visible_at].uid, .Visible) do n += 1
		for d in ([]int{-1, 1}) {
			j := visible_at + d
			if j >= 0 && j < len(series.images) {
				if session_request(h, series_uid, series.images[j].uid, .Near) do n += 1
			}
		}
	}
	for img in series.images {
		if session_request(h, series_uid, img.uid, .Rest) do n += 1
	}
	return n
}

// session_pending reports whether the session still has work that only a
// `session_poll` call can advance: the index request in flight, a connection
// mid-transfer, queued frames, or finished results waiting to be picked up.
// The UI polls once per frame while this is true and can idle otherwise.
session_pending :: proc(h: ^Session) -> bool {
	if h == nil || h.closed do return false
	return !h.index_done || h.conn.active || len(h.queue) > 0 || len(h.ready) > 0
}

// session_wait spins the state machine until an event or the timeout.
// Used by tests and the CLI; the UI calls `session_poll` instead.
session_wait :: proc(h: ^Session, timeout_ms: int) -> Event {
	if h == nil do return {}
	start := time.tick_now()
	budget := time.Duration(timeout_ms) * time.Millisecond
	for {
		if ev, ok := session_poll(h); ok do return ev
		if time.tick_diff(start, time.tick_now()) >= budget do return {}
		time.sleep(1 * time.Millisecond)
	}
}

session_close :: proc(h: ^Session) {
	if h == nil || h.closed do return
	h.closed = true
	if h.conn.active {
		net.close(h.conn.socket)
		session_reset_conn(&h.conn)
	}
	for r in h.ready do if r.bytes != nil do delete(r.bytes)
	delete(h.ready)
	delete(h.queue)
	delete(h.requested)
	if h.study != nil do free_study(h.study)
	free(h)
}

// --- helpers ---------------------------------------------------------------

find_series :: proc(study: ^Study_Index, uid: string) -> ^Remote_Series {
	for &s in study.series do if s.uid == uid do return &s
	return nil
}

free_study :: proc(study: ^Study_Index) {
	if study.raw != nil do delete(study.raw)
	for &s in study.series {
		delete(s.uid)
		delete(s.modality)
		delete(s.description)
		delete(s.body_part)
		for &img in s.images {
			delete(img.uid)
			delete(img.photometric)
		}
		delete(s.images)
	}
	delete(study.series)
	delete(study.patient_name)
	delete(study.patient_id)
	delete(study.patient_sex)
	delete(study.patient_age)
	delete(study.study_uid)
	delete(study.study_desc)
	delete(study.study_date)
	delete(study.accession)
	free(study)
}

http_error_text :: proc(e: Http_Error) -> string {
	switch e {
	case .None:            return ""
	case .Bad_Status_Line: return "服务器响应格式错误"
	case .Bad_Headers:     return "服务器响应头错误"
	case .Truncated:       return "响应被截断"
	case .Connect:         return "无法连接服务器"
	case .Send:            return "请求发送失败"
	case .Recv:            return "接收响应失败"
	case .Timeout:         return "请求超时"
	case .Bad_Url:         return "服务器地址无效"
	}
	return "网络错误"
}

itoa_int :: proc(n: int) -> string {
	buf: [16]u8
	i := len(buf)
	v := n
	if v == 0 {
		i -= 1
		buf[i] = '0'
	}
	for v > 0 {
		i -= 1
		buf[i] = u8('0' + v % 10)
		v /= 10
	}
	return strings.clone(string(buf[i:]))
}

// chunked_complete looks for the terminating zero-length chunk in the
// buffered body.
chunked_complete :: proc(raw: []u8) -> bool {
	head_end := find_double_crlf(raw)
	if head_end < 0 do return false
	body := raw[head_end + 4:]
	i := 0
	for i < len(body) {
		line_end := find_crlf(body, i)
		if line_end < 0 do return false
		size_str := string(body[i:line_end])
		if semi := strings.index_byte(size_str, ';'); semi >= 0 do size_str = size_str[:semi]
		size, ok := strconv.parse_int(strings.trim_space(size_str), 16)
		if !ok || size < 0 do return false
		i = line_end + 2
		if size == 0 do return true
		i += size
		if i + 1 < len(body) && body[i] == '\r' && body[i + 1] == '\n' do i += 2
	}
	return false
}
