package odui_core

// M9 E9: background jobs. jobs_run gives a job its own OS thread; when the
// worker returns, on_done(app, job) runs on the UI thread, outside any frame.
//
// The worker publishes the completion as MPSC_Wake_Task{jobs_done_thunk, record}
// one of two ways:
//
//   post hook set       jobs_post_hook(&app.wake_queue, task) from the worker
//                       thread. The host wires the hook to its platform queue's
//                       wake_queue_post (jobs_set_post_hook), which also wakes an
//                       idle pump; the platform drain then runs jobs_done_thunk
//                       on the UI thread.
//   no hook, or the
//   hook returns false   the worker parks the record on the job's slot (a full
//   (queue full)         queue must not drop it) and jobs_pump delivers it on the
//                       UI thread.
//
// Slots live in one process-wide ring of JOBS_RING_CAP. A job holds its slot
// until jobs_pump reaps it: worker exited, on_done returned, thread joined.
// jobs_pending counts those slots, so a host waits for 0 before it destroys an
// App (a live worker still reads its record).
//
// jobs_run, jobs_pump, jobs_pending and jobs_set_post_hook are UI-thread only.
// A worker runs with a default thread context, which is why it is
// `proc "contextless"`: it may only touch what `job` points at.

import "core:sync"
import "core:thread"

JOBS_RING_CAP :: 256

@(private)
Jobs_Record :: struct {
	app:     ^App,
	worker:  proc "contextless" (job: rawptr),
	job:     rawptr,
	on_done: proc(app: ^App, job: rawptr),
	slot:    ^Jobs_Slot,
}

@(private)
Jobs_Slot :: struct {
	// Written by the UI thread only; nil = free.
	app:    ^App,
	thread: ^thread.Thread,
	// Record the worker could not post (nil = none); guarded by jobs_lock.
	parked: ^Jobs_Record,
	// Set once on_done returned; written by the UI thread.
	delivered: bool,
}

@(private)
jobs_slots: [JOBS_RING_CAP]Jobs_Slot

@(private)
jobs_lock: sync.Mutex // guards jobs_post_hook and Jobs_Slot.parked

@(private)
jobs_post_hook: proc(q: ^MPSC_Wake_Queue, task: MPSC_Wake_Task) -> bool

// jobs_set_post_hook routes job completions through the host's wake queue: each
// worker calls hook(&app.wake_queue, {proc_ptr = jobs_done_thunk, user_data =
// record}) from its own thread, with a default thread context. false means the
// queue is full and the completion is parked for jobs_pump instead. The task
// always carries jobs_done_thunk, so a host whose platform task takes rawptrs
// posts {proc_ptr = jobs_wake_bridge, user_data = task.user_data} to its own
// platform queue; core's `q` is never initialized by the platform and must not
// be cast to the platform queue type. Install it once at startup, before the
// first job; nil restores the jobs_pump path.
jobs_set_post_hook :: proc(hook: proc(q: ^MPSC_Wake_Queue, task: MPSC_Wake_Task) -> bool) {
	sync.mutex_lock(&jobs_lock)
	jobs_post_hook = hook
	sync.mutex_unlock(&jobs_lock)
}

// jobs_run starts worker(job) on a new thread and schedules on_done(app, job)
// for the UI thread. Returns false, running nothing, when an argument is nil,
// JOBS_RING_CAP jobs are outstanding, or the record or the thread could not be
// created.
jobs_run :: proc(app: ^App, worker: proc "contextless" (job: rawptr), job: rawptr, on_done: proc(app: ^App, job: rawptr)) -> (ok: bool) {
	if app == nil || worker == nil || on_done == nil {
		return false
	}
	slot: ^Jobs_Slot
	for i in 0 ..< JOBS_RING_CAP {
		if jobs_slots[i].app == nil {
			slot = &jobs_slots[i]
			break
		}
	}
	if slot == nil {
		return false
	}
	rec := new(Jobs_Record, app.allocator)
	t: ^thread.Thread
	if rec != nil {
		rec^ = {app = app, worker = worker, job = job, on_done = on_done, slot = slot}
		t = thread.create(jobs_thread_main)
	}
	if rec == nil || t == nil {
		if rec != nil {
			free(rec, app.allocator)
		}
		return false
	}
	slot^ = {app = app, thread = t}
	t.data = rawptr(rec)
	thread.start(t) // publishes the slot and the record to the worker
	return true
}

// jobs_pending is the number of jobs started for app that jobs_pump has not
// reaped yet. 0 means every worker has exited and every on_done has returned.
jobs_pending :: proc(app: ^App) -> int {
	n := 0
	for i in 0 ..< JOBS_RING_CAP {
		if jobs_slots[i].app == app {
			n += 1
		}
	}
	return n
}

// jobs_pump delivers the completions workers parked (no hook, or a full queue)
// and reaps the jobs of app whose on_done returned and whose thread exited. It
// returns the number reaped. Call it every UI loop iteration, outside any frame;
// with a hook installed the platform drain runs the posted completions.
jobs_pump :: proc(app: ^App) -> (reaped: int) {
	for i in 0 ..< JOBS_RING_CAP {
		slot := &jobs_slots[i]
		if slot.app != app {
			continue
		}
		sync.mutex_lock(&jobs_lock)
		rec := slot.parked
		slot.parked = nil
		sync.mutex_unlock(&jobs_lock)
		if rec != nil {
			jobs_done_thunk(app, rawptr(rec))
		}
	}
	for i in 0 ..< JOBS_RING_CAP {
		slot := &jobs_slots[i]
		if slot.app != app || !slot.delivered || !thread.is_done(slot.thread) {
			continue
		}
		t := slot.thread
		slot^ = {}
		reaped += 1
		thread.destroy(t) // joins the exited thread and frees the handle
	}
	return reaped
}

// jobs_done_thunk is the body of a job's wake task: UI thread only. It calls
// on_done, frees the record with app.allocator, and marks the slot delivered
// last so jobs_pump cannot reap the slot while on_done is still running.
jobs_done_thunk :: proc(app: ^App, user_data: rawptr) {
	rec := (^Jobs_Record)(user_data)
	slot := rec.slot
	rec.on_done(app, rec.job)
	free(rec, app.allocator)
	slot.delivered = true
}

// jobs_wake_bridge is the platform-facing entry of jobs_done_thunk: same work,
// but for platform wake tasks shaped {proc_ptr: proc(app, user_data: rawptr),
// app, user_data}. It takes the app from the record, so the host posts
// {jobs_wake_bridge, nil, task.user_data}.
jobs_wake_bridge :: proc(_: rawptr, user_data: rawptr) {
	jobs_done_thunk((^Jobs_Record)(user_data).app, user_data)
}

@(private)
jobs_thread_main :: proc(t: ^thread.Thread) {
	rec := (^Jobs_Record)(t.data)
	rec.worker(rec.job)

	// Publish the completion: through the host's queue when it takes it, else
	// park it for jobs_pump. The hook is called outside jobs_lock.
	sync.mutex_lock(&jobs_lock)
	hook := jobs_post_hook
	sync.mutex_unlock(&jobs_lock)
	posted := hook != nil && hook(&rec.app.wake_queue, {proc_ptr = jobs_done_thunk, user_data = rawptr(rec)})
	if !posted {
		sync.mutex_lock(&jobs_lock)
		rec.slot.parked = rec
		sync.mutex_unlock(&jobs_lock)
	}
}
