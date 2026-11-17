package remote

import "core:fmt"
import "core:net"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// The pool is proven against a real localhost listener rather than a mock:
// concurrency caps, priority and stale-drop are properties of the actual
// socket path.

Conn_Ctx :: struct {
	fs:       ^Fake_Server,
	client:   net.TCP_Socket,
	delay_ms: int,
	body:     string,
}

Fake_Server :: struct {
	socket:       net.TCP_Socket,
	port:         int,
	thread:       ^thread.Thread,
	stop:         bool,
	hits:         int,
	max_in_flight: int,
	in_flight:    int,
	lock:         sync.Mutex,
	delay_ms:     int,
	body:         string,
}

// fake_server_start binds 127.0.0.1 on the first free port from `base`.
fake_server_start :: proc(body: string, delay_ms: int, base: int) -> ^Fake_Server {
	fs := new(Fake_Server)
	fs.body = body
	fs.delay_ms = delay_ms

	bound := false
	for p in base ..< base + 20 {
		endpoint := net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = p}
		sock, err := net.listen_tcp(endpoint)
		if err == nil {
			fs.socket = sock
			fs.port = p
			bound = true
			break
		}
	}
	if !bound {
		panic("fake server: no free port")
	}

	fs.thread = thread.create(proc(t: ^thread.Thread) {
		fs := cast(^Fake_Server)t.data
		for {
			sync.lock(&fs.lock)
			stop := fs.stop
			sync.unlock(&fs.lock)
			if stop do return

			client, _, cerr := net.accept_tcp(fs.socket)
			if cerr != nil do continue

			sync.lock(&fs.lock)
			fs.hits += 1
			fs.in_flight += 1
			if fs.in_flight > fs.max_in_flight do fs.max_in_flight = fs.in_flight
			sync.unlock(&fs.lock)

			// Serve on its own thread: a single-threaded acceptor would
			// serialize the very concurrency the pool is meant to have.
			conn := thread.create(proc(ct: ^thread.Thread) {
				ctx := cast(^Conn_Ctx)ct.data
				defer free(ctx)
				buf: [4096]u8
				_, _ = net.recv_tcp(ctx.client, buf[:])
				if ctx.delay_ms > 0 do time.sleep(time.Duration(ctx.delay_ms) * time.Millisecond)
				head := fmt.aprintf("HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n", len(ctx.body))
				_, _ = net.send_tcp(ctx.client, transmute([]u8)head)
				_, _ = net.send_tcp(ctx.client, transmute([]u8)ctx.body)
				net.close(ctx.client)
				sync.lock(&ctx.fs.lock)
				ctx.fs.in_flight -= 1
				sync.unlock(&ctx.fs.lock)
			})
			cc := new(Conn_Ctx)
			cc^ = Conn_Ctx{fs = fs, client = client, delay_ms = fs.delay_ms, body = fs.body}
			conn.data = cc
			thread.start(conn)
			thread.destroy(conn)
		}
	})
	fs.thread.data = fs
	thread.start(fs.thread)
	return fs
}

fake_server_stop :: proc(fs: ^Fake_Server) {
	sync.lock(&fs.lock)
	fs.stop = true
	sync.unlock(&fs.lock)
	// A throwaway connection releases the blocked accept.
	if probe, err := net.dial_tcp(net.Endpoint{
		address = net.IP4_Address{127, 0, 0, 1}, port = fs.port}); err == nil {
		net.close(probe)
	}
	thread.join(fs.thread)
	thread.destroy(fs.thread)
	net.close(fs.socket)
	free(fs)
}

fake_host :: proc(fs: ^Fake_Server) -> string {
	return fmt.aprintf("127.0.0.1:%d", fs.port)
}

@(test)
pool_fetches_and_reports_results :: proc(t: ^testing.T) {
	fs := fake_server_start("DICM-OK", 0, 47901)
	defer fake_server_stop(fs)

	pool := fetch_pool_create(4)
	defer fetch_pool_destroy(pool)

	testing.expect(t, fetch_pool_submit(pool, Endpoint{host = fake_host(fs)},
		"series-1", "image-1", .Visible))

	res := fetch_pool_wait(pool, 5000)
	testing.expect(t, res.ok)
	testing.expect_value(t, string(res.bytes), "DICM-OK")
	testing.expect_value(t, res.image_uid, "image-1")
}

@(test)
pool_caps_concurrency :: proc(t: ^testing.T) {
	fs := fake_server_start("X", 120, 47921)
	defer fake_server_stop(fs)

	pool := fetch_pool_create(3)
	defer fetch_pool_destroy(pool)

	for i in 0 ..< 9 {
		testing.expect(t, fetch_pool_submit(pool, Endpoint{host = fake_host(fs)},
			"s", fmt.aprintf("img-%d", i), .Rest))
	}
	for _ in 0 ..< 9 {
		res := fetch_pool_wait(pool, 5000)
		testing.expect(t, res.ok)
	}

	testing.expectf(t, pool.peak_in_flight <= 3, "pool ran %d requests at once, cap was 3", pool.peak_in_flight)
	testing.expectf(t, pool.peak_in_flight >= 2, "pool never ran in parallel (peak %d)", pool.peak_in_flight)
}

@(test)
pool_runs_high_priority_first :: proc(t: ^testing.T) {
	fs := fake_server_start("P", 60, 47941)
	defer fake_server_stop(fs)

	pool := fetch_pool_create(1)
	defer fetch_pool_destroy(pool)

	ep := Endpoint{host = fake_host(fs)}
	// Fill the queue with low priority work...
	for i in 0 ..< 3 {
		fetch_pool_submit(pool, ep, "s", fmt.aprintf("low-%d", i), .Rest)
	}
	// ...then ask for the frame the user is looking at.
	fetch_pool_submit(pool, ep, "s", "visible", .Visible)

	order: [dynamic]string
	defer delete(order)
	for _ in 0 ..< 4 {
		res := fetch_pool_wait(pool, 5000)
		if res.ok do append(&order, res.image_uid)
	}
	// One low item may already be in flight; "visible" must beat the rest.
	visible_at := -1
	for s, i in order do if s == "visible" do visible_at = i
	testing.expect(t, visible_at >= 0)
	testing.expectf(t, visible_at <= 1, "visible frame waited behind %d items", visible_at)
}

@(test)
pool_drops_stale_generation :: proc(t: ^testing.T) {
	fs := fake_server_start("S", 100, 47961)
	defer fake_server_stop(fs)

	pool := fetch_pool_create(1)
	defer fetch_pool_destroy(pool)

	ep := Endpoint{host = fake_host(fs)}
	fetch_pool_submit(pool, ep, "s", "old-1", .Visible)
	fetch_pool_submit(pool, ep, "s", "old-2", .Visible)
	// The user paged on: everything still queued for the old generation dies.
	fetch_pool_bump_generation(pool)
	fetch_pool_submit(pool, ep, "s", "new", .Visible)

	seen: [dynamic]string
	defer delete(seen)
	for _ in 0 ..< 3 {
		res := fetch_pool_wait(pool, 3000)
		if res.ok do append(&seen, res.image_uid)
	}
	// At most the in-flight one may survive; the queued stale item must not.
	for s in seen {
		testing.expectf(t, s != "old-2", "queued stale request %q was fetched", s)
	}
	found_new := false
	for s in seen do if s == "new" do found_new = true
	testing.expect(t, found_new)
}

@(test)
pool_reports_connect_failure :: proc(t: ^testing.T) {
	// Nothing listens on this port: the pool must report, not hang.
	pool := fetch_pool_create(2)
	defer fetch_pool_destroy(pool)

	testing.expect(t, fetch_pool_submit(pool, Endpoint{host = "127.0.0.1:1"}, "s", "img", .Visible))
	res := fetch_pool_wait(pool, 5000)
	testing.expect(t, !res.ok)
	testing.expect_value(t, res.image_uid, "img")
}
