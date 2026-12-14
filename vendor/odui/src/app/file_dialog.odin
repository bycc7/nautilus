package odui_app

import "base:runtime"

// File_Filter describes a named group of allowed file extensions.
// Extensions should be lowercase without leading dots (e.g. {"png", "jpg"});
// "*" or an empty slice allows all files.
File_Filter :: struct {
	name:       string,
	extensions: []string,
}

// File_Dialog_Options configures open_file_dialog, save_file_dialog, and open_folder_dialog.
File_Dialog_Options :: struct {
	title:                         string,
	message:                       string,
	button_label:                  string,
	default_dir:                   string,
	default_name:                  string,
	filters:                       []File_Filter,
	multi_select:                  bool,
	show_hidden_files:             bool,
	create_directories:            bool,
	treat_packages_as_directories: bool,
	owner:                         rawptr,
}

// File_Dialog_Result holds the user's selection. Release with file_dialog_result_destroy.
File_Dialog_Result :: struct {
	confirmed: bool,
	paths:     []string,
	allocator: runtime.Allocator,
}

// file_dialog_result_destroy frees all path strings and the paths slice owned by res.
// Safe to call on nil, zero-initialized values, or multiple times on the same result.
file_dialog_result_destroy :: proc(res: ^File_Dialog_Result) {
	if res == nil {
		return
	}
	if res.paths != nil {
		alloc := res.allocator.procedure != nil ? res.allocator : context.allocator
		for p in res.paths {
			if p != "" {
				delete(p, alloc)
			}
		}
		delete(res.paths, alloc)
	}
	res.paths = nil
	res.confirmed = false
	res.allocator = {}
}
