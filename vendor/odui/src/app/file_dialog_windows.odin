#+build windows
package odui_app

import "base:runtime"

import odui_platform       "odui:platform"
import odui_platform_win32 "odui:platform/win32"

@(private = "file")
call_native_file_dialog :: proc(
	mode: odui_platform.File_Dialog_Mode,
	opts: File_Dialog_Options,
	allocator: runtime.Allocator,
) -> File_Dialog_Result {
	native_filters: []odui_platform.File_Dialog_Filter
	if len(opts.filters) > 0 {
		native_filters = make([]odui_platform.File_Dialog_Filter, len(opts.filters), context.temp_allocator)
		for f, i in opts.filters {
			native_filters[i] = {
				name       = f.name,
				extensions = f.extensions,
			}
		}
	}
	native_opts := odui_platform.File_Dialog_Native_Options{
		title                         = opts.title,
		message                       = opts.message,
		button_label                  = opts.button_label,
		default_dir                   = opts.default_dir,
		default_name                  = opts.default_name,
		filters                       = native_filters,
		multi_select                  = opts.multi_select,
		show_hidden_files             = opts.show_hidden_files,
		create_directories            = opts.create_directories,
		treat_packages_as_directories = opts.treat_packages_as_directories,
		owner                         = opts.owner,
	}
	res := odui_platform_win32.show_file_dialog(mode, native_opts, allocator)
	return {
		confirmed = res.confirmed,
		paths     = res.paths,
		allocator = res.allocator,
	}
}

// open_file_dialog presents a native modal open-file dialog on Windows.
open_file_dialog :: proc(opts: File_Dialog_Options = {}, allocator := context.allocator) -> File_Dialog_Result {
	return call_native_file_dialog(.Open_File, opts, allocator)
}

// save_file_dialog presents a native modal save-file dialog on Windows.
save_file_dialog :: proc(opts: File_Dialog_Options = {}, allocator := context.allocator) -> File_Dialog_Result {
	return call_native_file_dialog(.Save_File, opts, allocator)
}

// open_folder_dialog presents a native modal folder-picker dialog on Windows.
open_folder_dialog :: proc(opts: File_Dialog_Options = {}, allocator := context.allocator) -> File_Dialog_Result {
	return call_native_file_dialog(.Open_Folder, opts, allocator)
}
