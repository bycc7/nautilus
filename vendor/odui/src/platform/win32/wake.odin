package win32

import "core:sync"
import win "core:sys/windows"

import odui_platform "odui:platform"

// Win32 wake primitives: the auto-reset event pump_wait blocks on, and the 1ms
// drag keep-alive timer (§8 T1.3). Queue core is portable (odui:platform).

// Re-exports the portable queue core so Windows callers keep one import.
MPSC_Wake_Queue :: odui_platform.MPSC_Wake_Queue
MPSC_Wake_Task  :: odui_platform.MPSC_Wake_Task
wake_queue_init :: odui_platform.wake_queue_init
wake_queue_post :: odui_platform.wake_queue_post
wake_queue_drain :: odui_platform.wake_queue_drain
wake_stress_run :: odui_platform.wake_stress_run

DRAG_TIMER_ID :: uintptr(0xD0A1)
DRAG_TIMER_MS :: 1

// wake_event_create makes the auto-reset Win32 event the UI thread waits on in
// pump_wait, and arms the queue to signal it after every accepted post.
wake_event_create :: proc(q: ^MPSC_Wake_Queue) -> rawptr {
	ev := win.CreateEventW(nil, false, false, nil)
	if ev == nil {
		return nil
	}
	sync.mutex_lock(&q.mu)
	q.wake_event = rawptr(ev)
	q.wake_fn = wake_event_signal
	q.wake_data = rawptr(ev)
	sync.mutex_unlock(&q.mu)
	return rawptr(ev)
}

wake_event_signal :: proc(user_data: rawptr) {
	win.SetEvent(win.HANDLE(user_data))
}

wake_event_destroy :: proc(ev: rawptr) {
	if ev != nil {
		win.CloseHandle(win.HANDLE(ev))
	}
}

// keep_alive_arm starts or stops the 1ms drag keep-alive timer (§8 T1.3). While
// a drag is in flight the frame loop must keep ticking even when no input
// arrives; each WM_TIMER sets Window_State.keep_alive_tick so the app renders
// one more frame.
keep_alive_arm :: proc(hwnd: win.HWND, on: bool) {
	if hwnd == nil {
		return
	}
	if on {
		_ = win.SetTimer(hwnd, DRAG_TIMER_ID, DRAG_TIMER_MS, nil)
	} else {
		_ = win.KillTimer(hwnd, DRAG_TIMER_ID)
	}
}
