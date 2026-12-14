package odui_platform

import "base:runtime"
import "core:strings"

// File_Dialog_Mode selects which native file dialog variant to present.
File_Dialog_Mode :: enum u8 {
	Open_File,
	Save_File,
	Open_Folder,
}

// File_Dialog_Filter describes a named group of file extensions (e.g. {"Images", {"png", "jpg"}}).
File_Dialog_Filter :: struct {
	name:       string,
	extensions: []string,
}

// File_Dialog_Native_Options carries OS-neutral options into the platform file dialog backend.
File_Dialog_Native_Options :: struct {
	title:                         string,
	message:                       string,
	button_label:                  string,
	default_dir:                   string,
	default_name:                  string,
	filters:                       []File_Dialog_Filter,
	multi_select:                  bool,
	show_hidden_files:             bool,
	create_directories:            bool,
	treat_packages_as_directories: bool,
	owner:                         rawptr,
}

// File_Dialog_Native_Result holds the outcome and owned UTF-8 path strings from a native dialog.
File_Dialog_Native_Result :: struct {
	confirmed: bool,
	paths:     []string,
	allocator: runtime.Allocator,
}

// normalize_extension strips any leading '.' characters, preserves "*" and "*.*",
// and returns "" for empty or dot-only strings.
normalize_extension :: proc(ext: string) -> string {
	s := ext
	for len(s) > 0 && s[0] == '.' {
		s = s[1:]
	}
	return s
}

// filter_has_wildcard reports whether f accepts all file types (empty extensions
// or any normalized extension equal to "*" or "*.*").
filter_has_wildcard :: proc(f: File_Dialog_Filter) -> bool {
	if len(f.extensions) == 0 {
		return true
	}
	for ext in f.extensions {
		norm := normalize_extension(ext)
		if norm == "*" || norm == "*.*" {
			return true
		}
	}
	return false
}

// format_win32_filter_pattern builds a semicolon-delimited Win32 filter pattern
// (e.g. "*.png;*.jpg"), or "*.*" when the filter is empty or contains a wildcard.
format_win32_filter_pattern :: proc(f: File_Dialog_Filter, allocator := context.allocator) -> string {
	if filter_has_wildcard(f) {
		return strings.clone("*.*", allocator)
	}
	b := strings.builder_make(allocator)
	count := 0
	for ext in f.extensions {
		norm := normalize_extension(ext)
		if norm == "" {
			continue
		}
		if count > 0 {
			strings.write_byte(&b, ';')
		}
		strings.write_string(&b, "*.")
		strings.write_string(&b, norm)
		count += 1
	}
	if count == 0 {
		strings.builder_destroy(&b)
		return strings.clone("*.*", allocator)
	}
	return strings.to_string(b)
}

// collect_mac_extensions flattens and deduplicates cleaned extensions across all filters.
// If filters is empty or any filter has a wildcard, it returns (nil, true).
collect_mac_extensions :: proc(filters: []File_Dialog_Filter, allocator := context.allocator) -> (exts: []string, allow_all: bool) {
	if len(filters) == 0 {
		return nil, true
	}
	for f in filters {
		if filter_has_wildcard(f) {
			return nil, true
		}
	}
	out := make([dynamic]string, allocator)
	for f in filters {
		for ext in f.extensions {
			norm := normalize_extension(ext)
			if norm == "" {
				continue
			}
			dup := false
			for existing in out {
				if existing == norm {
					dup = true
					break
				}
			}
			if !dup {
				append(&out, norm)
			}
		}
	}
	if len(out) == 0 {
		delete(out)
		return nil, true
	}
	return out[:], false
}

// file_dialog_result_free releases all paths and the slice owned by res idempotently.
file_dialog_result_free :: proc(res: ^File_Dialog_Native_Result) {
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
