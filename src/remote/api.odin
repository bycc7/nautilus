package remote

// The session is the one object the application holds (spec §3.2): it owns
// the index request, the fetch pool, and the event queue the main thread
// drains. Everything here is safe to call from the main thread; network and
// decode work happens on the pool's workers.

import "core:mem"
import "core:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Session_Error :: enum u8 {
	None,
	Bad_Endpoint,
	Thread,
}

Session :: struct {
	endpoint:  Endpoint,
	pool:      ^Fetch_Pool,
	lock:      sync.Mutex,
	cond:      sync.Cond,
	events:    [dynamic]Event,
	study:     ^Study_Index, // owned; handed to the app on Index_Ready
	index_thread: ^thread.Thread,
	stopping:  bool,
	closed:    bool,
	// prefetch bookkeeping: which images are already queued or delivered
	requested: map[string]bool,
}

session_open :: proc(ep: Endpoint, workers := 6) -> (h: ^Session, err: Session_Error) {
	if ep.host == "" || ep.study_uid == "" do return nil, .Bad_Endpoint

	h = new(Session)
	h.endpoint = ep
	h.pool = fetch_pool_create(workers)
	h.requested = make(map[string]bool)

	// The index is fetched synchronously: it is one request, and doing it
	// here keeps the handle usable the moment open returns (the app shows
	// the tree immediately instead of polling for it).
	session_fetch_index(h)
	return h, .None
}

session_fetch_index :: proc(h: ^Session) {
	path := index_path(h.endpoint)
	headers := endpoint_headers(h.endpoint)
	res, herr := http_get(h.endpoint.host, path, headers)
	defer if res.headers != nil do delete(res.headers)

	if herr != .None {
		session_push(h, Event{kind = .Failed, err = http_error_text(herr)})
		return
	}
	if res.status != 200 {
		session_push(h, Event{kind = .Failed,
			err = concat_paths("索引请求返回 HTTP ", itoa_int(res.status))})
		return
	}

	// The study outlives this worker and is freed by the main thread, so it
	// must live on the process heap — a thread-local/temp allocator would be
	// freed from another thread and corrupt the heap.
	idx, ierr := parse_index(res.body, runtime.default_allocator())
	if res.body != nil do delete(res.body)
	if ierr != .None {
		session_push(h, Event{kind = .Failed, err = index_error_text(ierr)})
		return
	}

	study := new(Study_Index)
	study^ = idx
	sync.lock(&h.lock)
	h.study = study
	sync.unlock(&h.lock)

	session_push(h, Event{kind = .Index_Ready, study = study})
}

// session_wait blocks for the next event (or the timeout). Frame_Ready
// carries bytes the caller must delete.
session_wait :: proc(h: ^Session, timeout_ms: int) -> Event {
	if h == nil do return {}

	// Poll rather than park on the condition variable: results arrive from
	// the fetch pool, which signals its own condvar, not this one. A short
	// sleep between probes keeps the main thread responsive without a busy
	// spin (the app calls this once per frame anyway).
	start := time.tick_now()
	budget := time.Duration(timeout_ms) * time.Millisecond

	for {
		session_pump_pool(h)

		sync.lock(&h.lock)
		if len(h.events) > 0 {
			ev := h.events[0]
			ordered_remove(&h.events, 0)
			sync.unlock(&h.lock)
			return ev
		}
		closed := h.closed
		sync.unlock(&h.lock)
		if closed do return {}

		elapsed := time.tick_diff(start, time.tick_now())
		if elapsed >= budget do return {}
		time.sleep(1 * time.Millisecond)
	}
}

// session_poll is the non-blocking form the app calls once per frame.
session_poll :: proc(h: ^Session) -> (Event, bool) {
	ev := session_wait(h, 0)
	return ev, ev.kind != .None
}

session_request :: proc(h: ^Session, series_uid, image_uid: string,
	priority: Fetch_Priority) -> bool {
	if h == nil do return false
	key := concat_paths(series_uid, "/", image_uid)
	sync.lock(&h.lock)
	already := h.requested[key]
	if !already do h.requested[key] = true
	sync.unlock(&h.lock)
	if already do return false
	return fetch_pool_submit(h.pool, h.endpoint, series_uid, image_uid, priority)
}

// session_prefetch queues a whole series with the visible frame first and
// its neighbours next, returning how many requests were newly queued.
session_prefetch :: proc(h: ^Session, series_uid, visible_uid: string) -> int {
	if h == nil do return 0
	sync.lock(&h.lock)
	study := h.study
	sync.unlock(&h.lock)
	if study == nil do return 0

	series := find_series(study, series_uid)
	if series == nil do return 0

	// Order: visible, then its neighbours, then the rest in series order.
	n := 0
	visible_at := -1
	for img, i in series.images {
		if img.uid == visible_uid do visible_at = i
	}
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

session_close :: proc(h: ^Session) {
	if h == nil do return
	sync.lock(&h.lock)
	if h.closed {
		sync.unlock(&h.lock)
		return
	}
	h.closed = true
	h.stopping = true
	sync.cond_broadcast(&h.cond)
	sync.unlock(&h.lock)

	fetch_pool_destroy(h.pool)

	for ev in h.events {
		if ev.bytes != nil do delete(ev.bytes)
	}
	delete(h.events)
	delete(h.requested)
	if h.study != nil do free_study(h.study)
	free(h)
}

// --- helpers ---------------------------------------------------------------

session_push :: proc(h: ^Session, ev: Event) {
	sync.lock(&h.lock)
	if !h.closed do append(&h.events, ev)
	sync.cond_broadcast(&h.cond)
	sync.unlock(&h.lock)
}

// session_pump_pool moves finished fetches into the event queue. The app
// calls this from the same place it drains the decode pool.
session_pump_pool :: proc(h: ^Session) -> int {
	if h == nil do return 0
	n := 0
	for {
		res, got := fetch_pool_try(h.pool)
		if !got do break
		ev := Event{series_uid = res.series_uid, image_uid = res.image_uid}
		if res.ok {
			ev.kind = .Frame_Ready
			ev.bytes = res.bytes
		} else {
			ev.kind = .Failed
			ev.err = http_error_text(res.err)
		}
		session_push(h, ev)
		n += 1
	}
	return n
}

find_series :: proc(study: ^Study_Index, uid: string) -> ^Remote_Series {
	for &s in study.series {
		if s.uid == uid do return &s
	}
	return nil
}

free_study :: proc(study: ^Study_Index) {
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

itoa_int :: proc(n: int, allocator := context.temp_allocator) -> string {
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
	return strings.clone(string(buf[i:]), allocator)
}
