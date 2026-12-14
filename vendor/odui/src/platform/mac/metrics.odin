package mac

import darwin "core:sys/darwin"
import "core:sys/posix"

// §8 Gate 4.3 / spec metrics clause: resident (physically mapped) memory in
// bytes via proc_pid_rusage(RUSAGE_INFO_V0). The Windows gate reads the
// Working Set through PSAPI; this is the macOS equivalent (ri_resident_size),
// kept as a single-machine reference — the two never compare across hosts.
resident_bytes :: proc() -> u64 {
	info: darwin.rusage_info_v0
	if darwin.proc_pid_rusage(posix.getpid(), darwin.Pid_Rusage_Flavor.V0, &info) != 0 {
		return 0
	}
	return info.ri_resident_size
}

// process_cpu_us returns cumulative user+system CPU microseconds for this
// process (getrusage RUSAGE_SELF). §8 Gate 1.1 divides a window's delta by the
// wall clock; getrusage is microsecond-granular on macOS, so a single 5s
// window is enough (no scheduler-tick quantisation like Windows).
process_cpu_us :: proc() -> u64 {
	ru: posix.rusage
	if posix.getrusage(.SELF, &ru) == .FAIL {
		return 0
	}
	sec := u64(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec)
	usec := u64(i64(ru.ru_utime.tv_usec) + i64(ru.ru_stime.tv_usec))
	return sec * 1_000_000 + usec
}

// --- Main-thread CPU (Gate 1.1) -------------------------------------------
// AppKit runs an NSEventThread and Metal driver threads inside the process.
// Their wakeups are platform overhead, not UI work, so the idle gate measures
// the thread that runs pump_wait: user+system time of the calling thread.

foreign import mach "system:System"

foreign mach {
	@(link_name="mach_thread_self")
	mach_thread_self :: proc() -> u32 ---
}

THREAD_BASIC_INFO :: 4
THREAD_BASIC_INFO_COUNT :: 10

Thread_Time_Value :: struct {
	seconds:      i32,
	microseconds: i32,
}

Thread_Basic_Info :: struct {
	user_time:     Thread_Time_Value,
	system_time:   Thread_Time_Value,
	cpu_usage:     i32,
	policy:        i32,
	run_state:     i32,
	flags:         i32,
	suspend_count: i32,
	sleep_time:    i32,
}

thread_cpu_us :: proc() -> u64 {
	thread := mach_thread_self()
	defer darwin.mach_port_deallocate(darwin.mach_task_self(), thread)
	info: Thread_Basic_Info
	count := u32(THREAD_BASIC_INFO_COUNT)
	if darwin.thread_info(
		darwin.thread_act_t(thread),
		THREAD_BASIC_INFO,
		cast(^darwin.thread_identifier_info)(&info),
		&count,
	) != .Success {
		return 0
	}
	sec := u64(i64(info.user_time.seconds) + i64(info.system_time.seconds))
	usec := u64(i64(info.user_time.microseconds) + i64(info.system_time.microseconds))
	return sec * 1_000_000 + usec
}
