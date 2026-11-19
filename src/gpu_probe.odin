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
	// SDL owns loader discovery: Vulkan_LoadLibrary(nil) finds vulkan-1.dll
	// the same way it will for the real window, and gives a clean yes/no
	// instead of a nil procedure pointer.
	if !sdl3.Vulkan_LoadLibrary(nil) do return .No_Vulkan_Loader
	defer sdl3.Vulkan_UnloadLibrary()

	// The loader is up; bind the global entry points through it. Passing the
	// pointer SDL resolved is what Skald does too — `load_proc_addresses_global`
	// dereferences it, so nil is not an option.
	gp := sdl3.Vulkan_GetVkGetInstanceProcAddr()
	if gp == nil do return .No_Vulkan_Loader
	vk.load_proc_addresses_global(rawptr(gp))
	if vk.CreateInstance == nil do return .No_Vulkan_Loader

	app_info := vk.ApplicationInfo{
		sType              = .APPLICATION_INFO,
		pApplicationName   = "Nautilus",
		applicationVersion = vk.MAKE_VERSION(0, 1, 0),
		pEngineName        = "Nautilus",
		engineVersion      = vk.MAKE_VERSION(0, 1, 0),
		apiVersion         = vk.MAKE_API_VERSION(0, 1, 0, 0),
	}
	create := vk.InstanceCreateInfo{
		sType            = .INSTANCE_CREATE_INFO,
		pApplicationInfo = &app_info,
	}
	instance: vk.Instance
	if vk.CreateInstance(&create, nil, &instance) != .SUCCESS {
		// The loader is there but will not give us an instance: from the
		// user's point of view the runtime is unusable.
		return .No_Vulkan_Loader
	}
	defer vk.DestroyInstance(instance, nil)

	count: u32
	if vk.EnumeratePhysicalDevices(instance, &count, nil) != .SUCCESS do return .No_Vulkan_Device
	if count == 0 do return .No_Vulkan_Device
	return .Ok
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
