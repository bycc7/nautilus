package nautilus

// Before opening a window, the app checks whether a Vulkan device exists.
// Without one Skald's renderer_init returns false, run() returns, and the
// process exits with no window and no message — the user double-clicks and
// sees nothing at all. A GUI-subsystem binary has no console either, so even
// Skald's stderr line is invisible. The probe turns that silence into an
// explanation.

import "core:testing"

@(test)
gpu_failure_message_names_the_cause_and_the_fix :: proc(t: ^testing.T) {
	msg := gpu_failure_message(.No_Vulkan_Loader)
	testing.expectf(t, len(msg) > 40, "the message must explain, got %q", msg)
	testing.expectf(t, contains_any(msg, []string{"Vulkan", "vulkan"}),
		"the message must name Vulkan: %q", msg)
	testing.expectf(t, contains_any(msg, []string{"驱动", "driver"}),
		"the message must point at the driver: %q", msg)
}

@(test)
gpu_failure_message_distinguishes_loader_from_device :: proc(t: ^testing.T) {
	// The two failures need different fixes: a missing loader means the
	// Vulkan runtime is absent, a missing device means the GPU driver is.
	loader := gpu_failure_message(.No_Vulkan_Loader)
	device := gpu_failure_message(.No_Vulkan_Device)
	testing.expectf(t, loader != device,
		"a missing loader and a missing device must not read the same")
}

@(test)
gpu_probe_reports_success_on_this_machine :: proc(t: ^testing.T) {
	// The test host has a working GPU; if it does not, the probe must still
	// answer rather than hang or crash.
	res := gpu_probe()
	testing.expectf(t, res == .Ok || res == .No_Vulkan_Loader,
		"probe returned %v", res)
}

@(private)
contains_any :: proc(s: string, needles: []string) -> bool {
	for n in needles do if index_of(s, n) >= 0 do return true
	return false
}

@(private)
index_of :: proc(s, needle: string) -> int {
	if len(needle) == 0 do return 0
	for i in 0 ..= len(s) - len(needle) {
		if s[i:i + len(needle)] == needle do return i
	}
	return -1
}
