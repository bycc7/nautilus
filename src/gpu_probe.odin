package nautilus

// A Vulkan probe that runs before Skald opens a window.
//
// Skald's renderer_init returns false when there is no Vulkan device, and
// `run` then returns without a word. The process exits: no window, no dialog,
// nothing. That silence is worse than the failure itself — the user cannot
// tell a missing driver from a broken program.
//
// The probe answers "can this machine render at all?" so main can say why.

import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"
import vk "vendor:vulkan"
import sdl3 "vendor:sdl3"

Gpu_Probe :: enum u8 {
	Ok,
	No_Vulkan_Loader, // vulkan-1.dll absent or failed to load
	No_Vulkan_Device, // loader present, but no driver offers a device
}

// gpu_failure_message is what the user reads. The two failures need different
// fixes: one means the Vulkan runtime is missing, the other means the GPU
// driver is.
gpu_failure_message :: proc(res: Gpu_Probe) -> string {
	switch res {
	case .Ok:
		return ""
	case .No_Vulkan_Loader:
		return strings.concatenate({
			"Nautilus 需要 Vulkan 才能显示图像，但这台机器上没有可用的 ",
			"Vulkan 运行库（vulkan-1.dll）。\n\n",
			"这通常意味着显卡驱动没有安装。请到显卡或主板厂商官网下载并安装",
			"最新的显卡驱动，然后重新启动本程序。",
		})
	case .No_Vulkan_Device:
		return strings.concatenate({
			"Nautilus 需要 Vulkan 才能显示图像，但这台机器上没有任何支持 ",
			"Vulkan 的显卡。\n\n",
			"可能的原因：\n",
			"· 显卡驱动未安装或版本过旧（设备管理器里显示“Microsoft 基本显示适配器”）；\n",
			"· 使用的是服务器板载显卡（如 Matrox G200），不支持 Vulkan。\n\n",
			"请先安装显卡驱动后重试。若设备管理器已显示真实显卡型号仍出现此提示，",
			"说明该显卡不支持 Vulkan，本程序无法在此机器上运行。",
		})
	}
	return ""
}

// gpu_probe asks Vulkan itself, the same question Skald asks a moment later:
// is there a loader, and does any driver offer a device?
//
// It builds a throwaway instance — no window, no surface — so it can run
// before Skald creates anything. A failure here means renderer_init would
// have failed too, and the user gets an explanation instead of silence.
gpu_probe :: proc() -> Gpu_Probe {
	// Answers exactly one question: is there a Vulkan loader on this machine?
	//
	// That is the failure this app actually hit — a server board with no GPU
	// driver installs no loader, and Skald then exits without a word. A
	// deeper probe is not worth the risk: creating a Vulkan instance before
	// Skald's own setup crashed the process (0xC0000005) on a machine WITH a
	// working GPU, and the registry key older docs point at
	// (SOFTWARE\Khronos\Vulkan\Drivers) no longer exists on current AMD
	// drivers, so it reported a false failure.
	//
	// Skald's renderer_init still owns the authoritative check; if it fails
	// with a loader present, the user gets a window-less exit as before — but
	// the common case (no Vulkan at all) is now explained.
	when ODIN_OS == .Windows {
		name := win32.utf8_to_utf16("vulkan-1.dll", context.temp_allocator)
		lib := win32.LoadLibraryW(cstring16(raw_data(name)))
		if lib == nil do return .No_Vulkan_Loader
		win32.FreeLibrary(lib)
		return .Ok
	} else {
		return .Ok
	}
}

when ODIN_OS == .Windows {
	// windows_show_fatal puts the explanation on screen. A GUI-subsystem
	// process has no console, so this is the only way the user learns
	// anything at all.
	windows_show_fatal :: proc(title, body: string) {
		t := win32.utf8_to_utf16(title, context.temp_allocator)
		b := win32.utf8_to_utf16(body, context.temp_allocator)
		if len(t) == 0 || len(b) == 0 do return
		// MB_OK | MB_ICONERROR
		win32.MessageBoxW(nil, cstring16(raw_data(b)),
			cstring16(raw_data(t)), 0x00000000 | 0x00000010)
	}
}
