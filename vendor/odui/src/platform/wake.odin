package odui_platform

import "core:sync"
import "core:thread"

// §2.3 MPSC_Wake_Queue: bounded ring, Mutex-protected, backpressure instead of
// blocking or overwriting. A full queue makes post return false and bumps
// dropped_count; the producer must retry or merge (§8 Gate 1.2).
// OS-bound wake primitives (the event pump_wait blocks on, the drag keep-alive
// timer) live in odui:platform/{win32,mac}.

WAKE_RING_CAP :: 4096

MPSC_Wake_Task :: struct {
	proc_ptr:  proc(app: rawptr, user_data: rawptr),
	user_data: rawptr,
	app:       rawptr,
}

MPSC_Wake_Queue :: struct {
	mu:            sync.Mutex,
	ring:          [WAKE_RING_CAP]MPSC_Wake_Task,
	head, tail:    u32,
	count:         u32,
	dropped_count: u64,
	wake_event:    rawptr,
	// wake_fn is injected by the platform window layer; nil in headless tests.
	wake_fn:       proc(user_data: rawptr),
	wake_data:     rawptr,
}

wake_queue_init :: proc(q: ^MPSC_Wake_Queue) {
	q^ = {}
	q.mu = {}
}

wake_queue_set_wake :: proc(q: ^MPSC_Wake_Queue, fn: proc(user_data: rawptr), data: rawptr) {
	sync.mutex_lock(&q.mu)
	q.wake_fn = fn
	q.wake_data = data
	sync.mutex_unlock(&q.mu)
}

// wake_queue_post returns false when the queue is full. Never blocks, never
// overwrites an undelivered task.
wake_queue_post :: proc(q: ^MPSC_Wake_Queue, task: MPSC_Wake_Task) -> bool {
	sync.mutex_lock(&q.mu)
	ok := q.count < WAKE_RING_CAP
	if ok {
		q.ring[q.tail] = task
		q.tail = (q.tail + 1) % WAKE_RING_CAP
		q.count += 1
	} else {
		q.dropped_count += 1
	}
	wake_fn := q.wake_fn
	wake_data := q.wake_data
	sync.mutex_unlock(&q.mu)
	if ok && wake_fn != nil {
		wake_fn(wake_data)
	}
	return ok
}

// wake_queue_drain runs every queued task in FIFO order. It is called from the
// UI thread only, outside the frame.
wake_queue_drain :: proc(q: ^MPSC_Wake_Queue) -> (ran: int) {
	for {
		sync.mutex_lock(&q.mu)
		if q.count == 0 {
			sync.mutex_unlock(&q.mu)
			return
		}
		task := q.ring[q.head]
		q.ring[q.head] = {}
		q.head = (q.head + 1) % WAKE_RING_CAP
		q.count -= 1
		sync.mutex_unlock(&q.mu)

		task.proc_ptr(task.app, task.user_data)
		ran += 1
	}
}

wake_queue_len :: proc(q: ^MPSC_Wake_Queue) -> int {
	sync.mutex_lock(&q.mu)
	n := int(q.count)
	sync.mutex_unlock(&q.mu)
	return n
}

// ---------------------------------------------------------------------------
// Multi-producer stress helper used by Gate 1.2 and its test.
// ---------------------------------------------------------------------------

Wake_Counter :: struct { n: int }

@(private)
wake_count_task :: proc(app: rawptr, user_data: rawptr) {
	c := (^Wake_Counter)(app)
	c.n += 1
}

Wake_Worker_Args :: struct {
	c: ^Wake_Counter,
	q: ^MPSC_Wake_Queue,
	n: int,
}

@(private)
wake_stress_worker :: proc(a: ^Wake_Worker_Args) {
	for _ in 0 ..< a.n {
		task := MPSC_Wake_Task{proc_ptr = wake_count_task, app = a.c}
		ok := wake_queue_post(a.q, task)
		// Backpressure: retry after draining until accepted, so nothing is lost
		// in this helper (production producers must do the same).
		for !ok {
			wake_queue_drain(a.q)
			ok = wake_queue_post(a.q, task)
		}
	}
}

wake_stress_run :: proc(q: ^MPSC_Wake_Queue, thread_count: int, per_thread: int) -> (ran: int, dropped: u64) {
	counter: Wake_Counter
	threads := make([]^thread.Thread, thread_count)
	defer delete(threads)
	args := make([]Wake_Worker_Args, thread_count)
	defer delete(args)
	for i in 0 ..< thread_count {
		args[i] = {&counter, q, per_thread}
		threads[i] = thread.create_and_start_with_data(
			&args[i],
			proc(data: rawptr) {
				wake_stress_worker((^Wake_Worker_Args)(data))
			},
		)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
	wake_queue_drain(q)
	sync.mutex_lock(&q.mu)
	dropped = q.dropped_count
	sync.mutex_unlock(&q.mu)
	return counter.n, dropped
}

// keep_alive_should_arm: dragging must keep the frame loop ticking even when
// no input arrives, so hover/animation does not stall. Pure predicate — the
// timer itself is per-OS (odui:platform/{win32,mac}).
keep_alive_should_arm :: #force_inline proc(dragging: bool) -> bool {
	return dragging
}
