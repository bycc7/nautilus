package remote

// The fetch pool: a bounded set of worker threads pulling instance URLs,
// ordered so the frame the user is looking at is fetched first (spec §2.5).
//
// Two properties matter more than throughput:
//   * the concurrency cap is never exceeded (hospital servers are small);
//   * a request queued for a generation the user has paged past is dropped
//     before it costs bandwidth.

import "core:mem"
import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

Fetch_Priority :: enum u8 {
	Visible = 0, // the frame on screen
	Near    = 1, // ±1 frame
	Rest    = 5, // everything else in the study
}

Fetch_Job :: struct {
	endpoint:  Endpoint,
	series_uid: string,
	image_uid: string,
	priority:  Fetch_Priority,
	generation: u64,
}

Fetch_Result :: struct {
	ok:        bool,
	series_uid: string,
	image_uid: string,
	bytes:     []u8, // owned by the caller once handed over
	err:       Http_Error,
}

Fetch_Pool :: struct {
	lock:       sync.Mutex,
	cond:       sync.Cond,
	queue:      [dynamic]Fetch_Job,
	results:    [dynamic]Fetch_Result,
	threads:    [dynamic]^thread.Thread,
	stopping:   bool,
	generation: u64,
	max_in_flight: int,
	// Diagnostics: how many fetches ran at once, and the high-water mark.
	active_fetches:  int,
	peak_in_flight:  int,
}

// fetch_pool_create starts `workers` threads (the spec caps this at 6).
fetch_pool_create :: proc(workers: int) -> ^Fetch_Pool {
	pool := new(Fetch_Pool)
	pool.max_in_flight = workers
	for _ in 0 ..< workers {
		t := thread.create(fetch_pool_thread)
		t.data = pool
		thread.start(t)
		append(&pool.threads, t)
	}
	return pool
}

fetch_pool_destroy :: proc(pool: ^Fetch_Pool) {
	sync.lock(&pool.lock)
	pool.stopping = true
	sync.cond_broadcast(&pool.cond)
	sync.unlock(&pool.lock)

	for t in pool.threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(pool.threads)
	delete(pool.queue)
	for r in pool.results do if r.bytes != nil do delete(r.bytes)
	delete(pool.results)
	free(pool)
}

// fetch_pool_submit queues one instance. Returns false when the same image
// is already queued — the caller can then ignore it.
fetch_pool_submit :: proc(pool: ^Fetch_Pool, ep: Endpoint, series_uid, image_uid: string,
	priority: Fetch_Priority) -> bool {
	sync.lock(&pool.lock)
	defer sync.unlock(&pool.lock)

	for job in pool.queue {
		if job.image_uid == image_uid && job.series_uid == series_uid do return false
	}

	append(&pool.queue, Fetch_Job{
		endpoint = ep,
		series_uid = series_uid,
		image_uid = image_uid,
		priority = priority,
		generation = pool.generation,
	})
	// Keep the queue ordered: lowest priority value first, FIFO within a
	// priority so a series still streams in order.
	insertion_sort_jobs(pool.queue[:])

	sync.cond_broadcast(&pool.cond)
	return true
}

// fetch_pool_bump_generation invalidates everything still queued: the user
// paged on, so those frames are no longer worth fetching.
fetch_pool_bump_generation :: proc(pool: ^Fetch_Pool) {
	sync.lock(&pool.lock)
	pool.generation += 1
	// Drop queued work outright rather than letting workers skip it one by
	// one: the queue is where the wasted bandwidth lives.
	clear(&pool.queue)
	sync.unlock(&pool.lock)
}

// fetch_pool_try takes a finished result without blocking.
fetch_pool_try :: proc(pool: ^Fetch_Pool) -> (Fetch_Result, bool) {
	sync.lock(&pool.lock)
	defer sync.unlock(&pool.lock)
	if len(pool.results) == 0 do return {}, false
	res := pool.results[0]
	ordered_remove(&pool.results, 0)
	return res, true
}

// fetch_pool_wait blocks until one result is available (or the timeout
// expires). The caller owns `bytes` on success.
fetch_pool_wait :: proc(pool: ^Fetch_Pool, timeout_ms: int) -> Fetch_Result {
	start := time.tick_now()

	if timeout_ms <= 0 {
		res, ok := fetch_pool_try(pool)
		if ok do return res
		return {}
	}

	sync.lock(&pool.lock)
	defer sync.unlock(&pool.lock)

	for {
		if len(pool.results) > 0 {
			res := pool.results[0]
			ordered_remove(&pool.results, 0)
			return res
		}
		elapsed := time.tick_diff(start, time.tick_now())
		budget := time.Duration(timeout_ms) * time.Millisecond
		if elapsed >= budget do return Fetch_Result{}
		sync.cond_wait_with_timeout(&pool.cond, &pool.lock, budget - elapsed)
	}
}

fetch_worker :: proc(pool: ^Fetch_Pool) {
	for {
		sync.lock(&pool.lock)
		for len(pool.queue) == 0 && !pool.stopping {
			sync.cond_wait(&pool.cond, &pool.lock)
		}
		if pool.stopping {
			sync.unlock(&pool.lock)
			return
		}
		job := pool.queue[0]
		ordered_remove(&pool.queue, 0)
		sync.unlock(&pool.lock)

		// Concurrency is observable: the status bar reports peak_in_flight so
		// a server-side throttle shows up as a number, not a mystery.
		sync.lock(&pool.lock)
		pool.active_fetches += 1
		if pool.active_fetches > pool.peak_in_flight do pool.peak_in_flight = pool.active_fetches
		sync.unlock(&pool.lock)
		path := instance_path(job.endpoint, job.series_uid, job.image_uid)
		headers := endpoint_headers(job.endpoint)
		res, herr := http_get(job.endpoint.host, path, headers)
		// Both allocate per fetch: the URL and the four-header slice. Left
		// behind, they are one leak per instance downloaded.
		delete(path)
		delete(headers)

		out := Fetch_Result{
			series_uid = job.series_uid,
			image_uid = job.image_uid,
			err = herr,
		}
		if herr == .None && res.status == 200 {
			out.ok = true
			// The bytes cross threads (worker -> main) and are freed there,
			// so they must not live on this thread's arena.
			out.bytes = make([]u8, len(res.body), runtime.default_allocator())
			copy(out.bytes, res.body)
			if res.body != nil do delete(res.body)
		} else {
			if herr == .None do out.err = .Recv // non-200 surfaced as a failed fetch
			if res.body != nil do delete(res.body)
		}
		headers_free(res.headers)

		sync.lock(&pool.lock)
		pool.active_fetches -= 1
		append(&pool.results, out)
		sync.cond_broadcast(&pool.cond)
		sync.unlock(&pool.lock)
	}
}

// insertion_sort_jobs keeps the queue ordered by (priority, arrival). The
// queue is short (one study's worth), so an insertion sort is the right
// tool: stable, in place, no allocation.
insertion_sort_jobs :: proc(jobs: []Fetch_Job) {
	for i in 1 ..< len(jobs) {
		key := jobs[i]
		j := i - 1
		for j >= 0 && u8(jobs[j].priority) > u8(key.priority) {
			jobs[j + 1] = jobs[j]
			j -= 1
		}
		jobs[j + 1] = key
	}
}

// instance_path builds the per-instance DICOM URL from spec §2.4.
instance_path :: proc(ep: Endpoint, series_uid, image_uid: string) -> string {
	return concat_paths("/api/pacs-pic-storage-mgt/api/v1/dicom/studies/", ep.study_uid,
		"/series/", series_uid, "/instances/", image_uid, "/",
		ep.org_code, "/", ep.pacs_type, "/", ep.system_code, "/")
}

index_path :: proc(ep: Endpoint) -> string {
	return concat_paths("/api/pacs-pic-storage-mgt/api/v1/study/json/index?studyUid=", ep.study_uid,
		"&orgCode=", ep.org_code, "&systemCode=", ep.system_code, "&pacsType=", ep.pacs_type)
}

// endpoint_headers is the four-header set the hospital API expects.
endpoint_headers :: proc(ep: Endpoint) -> []Header {
	hs := make([]Header, 4)
	hs[0] = Header{"OrgCode", ep.org_code}
	hs[1] = Header{"SystemCode", ep.system_code}
	hs[2] = Header{"Pacstype", ep.pacs_type}
	hs[3] = Header{"Token", ep.token}
	return hs
}

// concat_paths joins strings without allocation per argument.
concat_paths :: proc(parts: ..string) -> string {
	n := 0
	for p in parts do n += len(p)
	out := make([]u8, n)
	at := 0
	for p in parts {
		copy(out[at:], p)
		at += len(p)
	}
	return string(out)
}

// fetch_pool_thread is file-level for the same reason as the session's:
// thread entry points must not be per-call closures.
fetch_pool_thread :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	// The worker allocates the response body, and a real instance is 200 KB+
	// — far more than any fixed arena. A 256 KB arena used to back
	// `context.allocator`, so a single hospital-sized fetch exhausted it,
	// the allocator returned nil, and the process died part-way through the
	// export (300 instances, silent exit around the 50th).
	//
	// The heap is the right owner for the body: it crosses threads and the
	// main side frees it. The arena stays as `temp_allocator` only, where a
	// fixed budget is fine and the per-request scratch is small.
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 64 * 1024, runtime.default_allocator()))
	context.temp_allocator = mem.arena_allocator(&arena)
	defer {
		mem.arena_free_all(&arena)
		delete(arena.data, runtime.default_allocator())
	}
	fetch_worker(cast(^Fetch_Pool)t.data)
}
