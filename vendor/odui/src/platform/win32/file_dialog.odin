#+build windows
package win32

import "base:runtime"
import "core:sync"
import win "core:sys/windows"

import odui_platform "odui:platform"

// Native Windows IFileOpenDialog / IFileSaveDialog bridge.
//
// ole32.dll and shell32.dll are loaded dynamically via LoadLibraryW +
// GetProcAddress so Gate 1.3's static PE import-table whitelist is preserved.

@(private = "file")
Co_Initialize_Ex_Proc :: proc "system" (pvReserved: win.LPVOID, dwCoInit: win.DWORD) -> win.HRESULT
@(private = "file")
Co_Uninitialize_Proc :: proc "system" ()
@(private = "file")
Co_Create_Instance_Proc :: proc "system" (
	rclsid: win.REFCLSID,
	pUnkOuter: ^win.IUnknown,
	dwClsContext: win.DWORD,
	riid: win.REFIID,
	ppv: ^rawptr,
) -> win.HRESULT
@(private = "file")
Co_Task_Mem_Free_Proc :: proc "system" (pv: win.LPVOID)
@(private = "file")
SH_Create_Item_From_Parsing_Name_Proc :: proc "system" (
	pszPath: win.LPCWSTR,
	pbc: ^win.IBindCtx,
	riid: win.REFIID,
	ppv: ^rawptr,
) -> win.HRESULT

@(private = "file")
File_Dialog_APIs :: struct {
	ole32_dll:                        win.HMODULE,
	shell32_dll:                      win.HMODULE,
	co_initialize_ex:                 Co_Initialize_Ex_Proc,
	co_uninitialize:                  Co_Uninitialize_Proc,
	co_create_instance:               Co_Create_Instance_Proc,
	co_task_mem_free:                 Co_Task_Mem_Free_Proc,
	sh_create_item_from_parsing_name: SH_Create_Item_From_Parsing_Name_Proc,
}

@(private = "file")
g_fd_mu: sync.Mutex
@(private = "file")
g_fd: File_Dialog_APIs

@(private = "file")
COINIT_APARTMENTTHREADED :: win.DWORD(win.COINIT.APARTMENTTHREADED)
@(private = "file")
COINIT_DISABLE_OLE1DDE :: win.DWORD(win.COINIT.DISABLE_OLE1DDE)
@(private = "file")
RPC_E_CHANGED_MODE :: win.HRESULT(-2147417850) // 0x80010106

@(private = "file")
ensure_file_dialog_apis :: proc() -> bool {
	sync.mutex_guard(&g_fd_mu)
	if g_fd.ole32_dll != nil && g_fd.shell32_dll != nil {
		return true
	}

	ole32 := win.LoadLibraryW("ole32.dll")
	if ole32 == nil {
		return false
	}
	co_init := transmute(Co_Initialize_Ex_Proc)win.GetProcAddress(ole32, "CoInitializeEx")
	co_uninit := transmute(Co_Uninitialize_Proc)win.GetProcAddress(ole32, "CoUninitialize")
	co_create := transmute(Co_Create_Instance_Proc)win.GetProcAddress(ole32, "CoCreateInstance")
	co_free := transmute(Co_Task_Mem_Free_Proc)win.GetProcAddress(ole32, "CoTaskMemFree")
	if co_init == nil || co_uninit == nil || co_create == nil || co_free == nil {
		win.FreeLibrary(ole32)
		return false
	}

	shell32 := win.LoadLibraryW("shell32.dll")
	if shell32 == nil {
		win.FreeLibrary(ole32)
		return false
	}
	sh_create := transmute(SH_Create_Item_From_Parsing_Name_Proc)win.GetProcAddress(shell32, "SHCreateItemFromParsingName")
	if sh_create == nil {
		win.FreeLibrary(shell32)
		win.FreeLibrary(ole32)
		return false
	}

	g_fd = {
		ole32_dll                        = ole32,
		shell32_dll                      = shell32,
		co_initialize_ex                 = co_init,
		co_uninitialize                  = co_uninit,
		co_create_instance               = co_create,
		co_task_mem_free                 = co_free,
		sh_create_item_from_parsing_name = sh_create,
	}
	return true
}

@(private = "file")
first_non_wildcard_extension :: proc(filters: []odui_platform.File_Dialog_Filter) -> string {
	for f in filters {
		for ext in f.extensions {
			norm := odui_platform.normalize_extension(ext)
			if norm != "" && norm != "*" && norm != "*.*" {
				return norm
			}
		}
	}
	return ""
}

@(private = "file")
shell_item_path :: proc(item: ^win.IShellItem, allocator: runtime.Allocator) -> (string, bool) {
	if item == nil {
		return "", false
	}
	name_w: win.LPWSTR
	if win.FAILED(item->GetDisplayName(win.SIGDN.FILESYSPATH, &name_w)) || name_w == nil {
		return "", false
	}
	defer g_fd.co_task_mem_free(name_w)
	path, err := win.wstring_to_utf8_alloc(win.wstring(name_w), -1, allocator)
	if err != nil || path == "" {
		if path != "" {
			delete(path, allocator)
		}
		return "", false
	}
	return path, true
}

// show_file_dialog presents a modal Windows Common Item Dialog (IFileOpenDialog
// or IFileSaveDialog) and returns owned UTF-8 paths allocated with allocator.
show_file_dialog :: proc(
	mode: odui_platform.File_Dialog_Mode,
	opts: odui_platform.File_Dialog_Native_Options,
	allocator := context.allocator,
) -> odui_platform.File_Dialog_Native_Result {
	if !ensure_file_dialog_apis() {
		return {}
	}

	hr_init := g_fd.co_initialize_ex(nil, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE)
	need_uninit := false
	if hr_init == win.S_OK || hr_init == win.S_FALSE {
		need_uninit = true
	} else if hr_init != RPC_E_CHANGED_MODE && win.FAILED(hr_init) {
		return {}
	}
	defer if need_uninit {
		g_fd.co_uninitialize()
	}

	raw_dlg: rawptr
	dlg: ^win.IFileDialog
	open_dlg: ^win.IFileOpenDialog

	switch mode {
	case .Open_File, .Open_Folder:
		hr := g_fd.co_create_instance(
			win.CLSID_FileOpenDialog,
			nil,
			win.CLSCTX_INPROC_SERVER,
			win.IID_IFileOpenDialog,
			&raw_dlg,
		)
		if win.FAILED(hr) || raw_dlg == nil {
			return {}
		}
		open_dlg = (^win.IFileOpenDialog)(raw_dlg)
		dlg = (^win.IFileDialog)(open_dlg)
	case .Save_File:
		hr := g_fd.co_create_instance(
			win.CLSID_FileSaveDialog,
			nil,
			win.CLSCTX_INPROC_SERVER,
			win.IID_IFileSaveDialog,
			&raw_dlg,
		)
		if win.FAILED(hr) || raw_dlg == nil {
			return {}
		}
		dlg = (^win.IFileDialog)(raw_dlg)
	}
	defer dlg->Release()

	fos: win.FILEOPENDIALOGOPTIONS
	if win.FAILED(dlg->GetOptions(&fos)) {
		fos = 0
	}
	switch mode {
	case .Open_File:
		fos |= win.FOS_FORCEFILESYSTEM | win.FOS_PATHMUSTEXIST | win.FOS_FILEMUSTEXIST
		if opts.multi_select {
			fos |= win.FOS_ALLOWMULTISELECT
		}
	case .Open_Folder:
		// Omit FOS_FORCEFILESYSTEM to avoid 25s+ freezes on WSL shares; non-filesystem
		// virtual items are filtered out when reading SIGDN.FILESYSPATH.
		fos &= ~win.FILEOPENDIALOGOPTIONS(win.FOS_FORCEFILESYSTEM)
		fos |= win.FOS_PICKFOLDERS | win.FOS_PATHMUSTEXIST
		if opts.multi_select {
			fos |= win.FOS_ALLOWMULTISELECT
		}
	case .Save_File:
		fos |= win.FOS_OVERWRITEPROMPT | win.FOS_FORCEFILESYSTEM | win.FOS_PATHMUSTEXIST
	}
	if opts.show_hidden_files {
		fos |= win.FOS_FORCESHOWHIDDEN
	}
	_ = dlg->SetOptions(fos)

	if opts.title != "" {
		if w := win.utf8_to_wstring(opts.title, context.temp_allocator); w != nil {
			_ = dlg->SetTitle(w)
		}
	}
	if opts.button_label != "" {
		if w := win.utf8_to_wstring(opts.button_label, context.temp_allocator); w != nil {
			_ = dlg->SetOkButtonLabel(w)
		}
	}
	if opts.default_dir != "" {
		if dir_w := win.utf8_to_wstring(opts.default_dir, context.temp_allocator); dir_w != nil {
			raw_folder: rawptr
			if win.SUCCEEDED(g_fd.sh_create_item_from_parsing_name(dir_w, nil, win.IID_IShellItem, &raw_folder)) && raw_folder != nil {
				folder := (^win.IShellItem)(raw_folder)
				_ = dlg->SetFolder(folder)
				folder->Release()
			}
		}
	}
	if mode == .Save_File && opts.default_name != "" {
		if w := win.utf8_to_wstring(opts.default_name, context.temp_allocator); w != nil {
			_ = dlg->SetFileName(w)
		}
	}

	if mode != .Open_Folder && len(opts.filters) > 0 {
		specs := make([]win.COMDLG_FILTERSPEC, len(opts.filters), context.temp_allocator)
		for f, i in opts.filters {
			pattern := odui_platform.format_win32_filter_pattern(f, context.temp_allocator)
			name := f.name != "" ? f.name : pattern
			specs[i] = {
				pszName = win.utf8_to_wstring(name, context.temp_allocator),
				pszSpec = win.utf8_to_wstring(pattern, context.temp_allocator),
			}
		}
		_ = dlg->SetFileTypes(win.UINT(len(specs)), raw_data(specs))

		if mode == .Save_File {
			if def_ext := first_non_wildcard_extension(opts.filters); def_ext != "" {
				if w := win.utf8_to_wstring(def_ext, context.temp_allocator); w != nil {
					_ = dlg->SetDefaultExtension(w)
				}
			}
		}
	}

	if dlg->Show(win.HWND(opts.owner)) != win.S_OK {
		return {}
	}

	switch mode {
	case .Open_File, .Open_Folder:
		items: ^win.IShellItemArray
		if win.FAILED(open_dlg->GetResults(&items)) || items == nil {
			return {}
		}
		defer items->Release()

		count: win.DWORD
		if win.FAILED(items->GetCount(&count)) || count == 0 {
			return {}
		}

		paths := make([dynamic]string, 0, int(count), allocator)
		for i in 0 ..< count {
			item: ^win.IShellItem
			if win.SUCCEEDED(items->GetItemAt(i, &item)) && item != nil {
				if path, ok := shell_item_path(item, allocator); ok {
					append(&paths, path)
				}
				item->Release()
			}
		}
		if len(paths) == 0 {
			delete(paths)
			return {}
		}
		return {
			confirmed = true,
			paths     = paths[:],
			allocator = allocator,
		}

	case .Save_File:
		item: ^win.IShellItem
		if win.FAILED(dlg->GetResult(&item)) || item == nil {
			return {}
		}
		defer item->Release()

		path, ok := shell_item_path(item, allocator)
		if !ok {
			return {}
		}
		out := make([]string, 1, allocator)
		out[0] = path
		return {
			confirmed = true,
			paths     = out,
			allocator = allocator,
		}
	}

	return {}
}
