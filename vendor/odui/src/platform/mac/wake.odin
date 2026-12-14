package mac

import "core:sync"

import CF "core:sys/darwin/CoreFoundation"

import odui_platform "odui:platform"

// macOS wake primitives (§2.3/§8 T1.3). The queue core is portable
// (odui:platform/wake.odin); here we provide the two OS-bound pieces:
//
//   wake_event_*   — a dispatch semaphore paired with a CFRunLoopSource on the
//                    main runloop. pump_wait blocks inside
//                    nextEventMatchingMask(distantFuture); signaling the
//                    source wakes the runloop, and the paired semaphore lets
//                    the pump distinguish a wake from a real input event.
//   keep_alive_arm — a 1 ms dispatch_source_timer whose handler (a plain C
//                    function, no ObjC blocks) sets the owning Window_State's
//                    keep_alive_tick, mirroring the Win32 WM_TIMER path.

foreign import libsys "system:CoreFoundation.framework"

// dispatch_source_type_timer / dispatch_get_main_queue are libdispatch DATA
// symbols: the APIs take their addresses. The declarations must live inside
// the foreign block — at file scope an @(link_name) declaration is a
// *definition* (nil-initialized), and dispatch_source_create(nil, ...) traps
// at 0x20 (caught by tests.test_keep_alive_timer_arms).
foreign libsys {
	@(link_name="_dispatch_main_q")
	_dispatch_main_q: CF.dispatch_queue_s

	@(link_name="_dispatch_source_type_timer")
	_dispatch_source_type_timer: CF.dispatch_source_type_s
}

dispatch_source_type_timer :: proc() -> CF.dispatch_source_type_t {
	return transmute(CF.dispatch_source_type_t)(&_dispatch_source_type_timer)
}

dispatch_get_main_queue :: proc() -> CF.dispatch_queue_t {
	return &_dispatch_main_q
}

Wake_Handle :: struct {
	sem:    CF.dispatch_semaphore_t,
	source: CF.RunLoopSourceRef,
}

wake_source_perform :: proc "c" (_: rawptr) {}

// wake_event_create makes the wake handle the UI thread blocks on in
// pump_wait, and arms the queue to signal it after every accepted post.
wake_event_create :: proc(q: ^odui_platform.MPSC_Wake_Queue) -> rawptr {
	h := new(Wake_Handle)
	h.sem = CF.dispatch_semaphore_create(0)

	ctx: CF.RunLoopSourceContext
	ctx.perform = wake_source_perform
	h.source = CF.RunLoopSourceCreate(nil, 0, &ctx)
	if h.source == nil {
		free(h)
		return nil
	}
	CF.RunLoopAddSource(CF.RunLoopGetMain(), h.source, CF.kRunLoopDefaultMode)

	sync.mutex_lock(&q.mu)
	q.wake_event = rawptr(h)
	q.wake_fn = wake_event_signal
	q.wake_data = rawptr(h)
	sync.mutex_unlock(&q.mu)
	return rawptr(h)
}

wake_event_signal :: proc(user_data: rawptr) {
	h := (^Wake_Handle)(user_data)
	if h == nil {
		return
	}
	_ = CF.dispatch_semaphore_signal(h.sem)
	CF.RunLoopSourceSignal(h.source)
	CF.RunLoopWakeUp(CF.RunLoopGetMain())
}

// wake_event_take consumes a pending wake without blocking; pump_wait uses it
// to classify why the runloop returned.
wake_event_take :: proc(user_data: rawptr) -> bool {
	h := (^Wake_Handle)(user_data)
	if h == nil {
		return false
	}
	return CF.dispatch_semaphore_wait(h.sem, CF.DISPATCH_TIME_NOW) == 0
}

wake_event_destroy :: proc(ev: rawptr) {
	h := (^Wake_Handle)(ev)
	if h == nil {
		return
	}
	if h.source != nil {
		CF.RunLoopRemoveSource(CF.RunLoopGetMain(), h.source, CF.kRunLoopDefaultMode)
		CF.Release(h.source)
	}
	free(h)
}

keep_alive_fire :: proc "c" (_: rawptr) {
	obj: CF.dispatch_object_t
	obj._ds = g_keep_alive_source
	st := (^odui_platform.Window_State)(CF.dispatch_get_context(obj))
	if st != nil {
		st.keep_alive_tick = true
	}
}

// g_keep_alive_source is the single armed timer source; keep_alive_arm
// retargets its context and resumes/suspends it. One drag can be in flight at
// a time (the frame loop is single-threaded).
g_keep_alive_source: CF.dispatch_source_t

// keep_alive_arm starts or stops the 1 ms drag keep-alive (§8 T1.3). While a
// drag is in flight the frame loop must keep ticking even when no input
// arrives; each fire sets Window_State.keep_alive_tick so the app renders one
// more frame.
keep_alive_arm :: proc(st: ^odui_platform.Window_State, on: bool) {
	if g_keep_alive_source == nil && on {
		src := CF.dispatch_source_create(dispatch_source_type_timer(), 0, 0, dispatch_get_main_queue())
		if src == nil {
			return
		}
		CF.dispatch_source_set_event_handler_f(src, keep_alive_fire)
		obj: CF.dispatch_object_t
		obj._ds = src
		CF.dispatch_set_context(obj, rawptr(st))
		// 1 ms interval, ~0.5 ms leeway: the tick only needs to beat the frame
		// loop's idle wait, not be precise.
		CF.dispatch_source_set_timer(src, CF.dispatch_time(CF.DISPATCH_TIME_NOW, 0), 1_000_000, 500_000)
		g_keep_alive_source = src
		CF.dispatch_resume(obj)
		return
	}
	if g_keep_alive_source != nil {
		obj: CF.dispatch_object_t
		obj._ds = g_keep_alive_source
		if on {
			CF.dispatch_set_context(obj, rawptr(st))
			CF.dispatch_resume(obj)
		} else {
			CF.dispatch_suspend(obj)
		}
	}
}

// wake_event_wait blocks on the same dispatch semaphore pump_wait classifies
// with, for headless Gate 1.2 runs. It returns true when a wake fired and false
// on timeout.
wake_event_wait :: proc(user_data: rawptr, timeout_ms: u32) -> bool {
	h := (^Wake_Handle)(user_data)
	if h == nil {
		return false
	}
	timeout := CF.dispatch_time(CF.DISPATCH_TIME_NOW, i64(timeout_ms) * 1_000_000)
	return CF.dispatch_semaphore_wait(h.sem, timeout) == 0
}
