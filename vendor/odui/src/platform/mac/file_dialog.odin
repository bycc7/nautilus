package mac

import "base:intrinsics"
import "core:strings"

import NSF  "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import NS   "vendor:darwin/AppKit"

import odui_platform "odui:platform"

@(private = "file")
make_ns_string :: proc(s: string) -> ^NSF.String {
	str := NSF.String.alloc()->initWithBytes(raw_data(s), NSF.UInteger(len(s)), NSF.UTF8StringEncoding)
	if str == nil {
		return nil
	}
	return str->autorelease()
}

@(private = "file")
apply_panel_filters :: proc(panel: ^NS.SavePanel, filters: []odui_platform.File_Dialog_Filter) {
	exts, allow_all := odui_platform.collect_mac_extensions(filters)
	defer delete(exts)
	if allow_all || len(exts) == 0 {
		return
	}

	if ut_cls := ObjC.objc_lookUpClass("UTType"); ut_cls != nil {
		types := make([dynamic]NSF.id, 0, len(exts))
		defer delete(types)
		for ext in exts {
			ext_s := make_ns_string(ext)
			if ext_s == nil {
				continue
			}
			ut := intrinsics.objc_send(NSF.id, (^NSF.Object)(ut_cls), "typeWithFilenameExtension:", ext_s)
			if ut != nil {
				append(&types, ut)
			}
		}
		if len(types) > 0 {
			arr := NSF.Array.arrayWithObjects_count(&types[0], NSF.UInteger(len(types)))
			panel->setAllowedContentTypes(arr)
		}
		return
	}

	names := make([dynamic]NSF.id, 0, len(exts))
	defer delete(names)
	for ext in exts {
		if s := make_ns_string(ext); s != nil {
			append(&names, NSF.id(s))
		}
	}
	if len(names) > 0 {
		arr := NSF.Array.arrayWithObjects_count(&names[0], NSF.UInteger(len(names)))
		panel->setAllowedFileTypes(arr)
	}
}

// create_file_panel constructs and configures an NSOpenPanel or NSSavePanel
// without running a modal loop. Caller must have an active autorelease pool.
create_file_panel :: proc(mode: odui_platform.File_Dialog_Mode, opts: odui_platform.File_Dialog_Native_Options) -> ^NS.SavePanel {
	panel: ^NS.SavePanel
	switch mode {
	case .Open_File:
		open_p := NS.OpenPanel.openPanel()
		if open_p == nil {
			return nil
		}
		open_p->setCanChooseFiles(true)
		open_p->setCanChooseDirectories(false)
		open_p->setAllowsMultipleSelection(opts.multi_select)
		panel = (^NS.SavePanel)(open_p)
		panel->setCanCreateDirectories(opts.create_directories)
	case .Open_Folder:
		open_p := NS.OpenPanel.openPanel()
		if open_p == nil {
			return nil
		}
		open_p->setCanChooseFiles(false)
		open_p->setCanChooseDirectories(true)
		open_p->setAllowsMultipleSelection(opts.multi_select)
		panel = (^NS.SavePanel)(open_p)
		panel->setCanCreateDirectories(opts.create_directories)
	case .Save_File:
		save_p := NS.SavePanel.savePanel()
		if save_p == nil {
			return nil
		}
		panel = save_p
		panel->setCanCreateDirectories(true)
		if opts.default_name != "" {
			if name_s := make_ns_string(opts.default_name); name_s != nil {
				panel->setNameFieldStringValue(name_s)
			}
		}
	}

	if opts.title != "" {
		if s := make_ns_string(opts.title); s != nil {
			panel->setTitle(s)
		}
	}
	if opts.message != "" {
		if s := make_ns_string(opts.message); s != nil {
			panel->setMessage(s)
		}
	}
	if opts.button_label != "" {
		if s := make_ns_string(opts.button_label); s != nil {
			panel->setPrompt(s)
		}
	}

	panel->setShowsHiddenFiles(opts.show_hidden_files)
	panel->setTreatsFilePackagesAsDirectories(opts.treat_packages_as_directories)

	if opts.default_dir != "" {
		if dir_s := make_ns_string(opts.default_dir); dir_s != nil {
			if dir_url := NSF.URL.fileURLWithPath(dir_s, true); dir_url != nil {
				panel->setDirectoryURL(dir_url)
			}
		}
	}

	if mode != .Open_Folder && len(opts.filters) > 0 {
		apply_panel_filters(panel, opts.filters)
	}

	return panel
}

// show_file_dialog presents a modal NSOpenPanel or NSSavePanel on the main thread
// and clones any selected UTF-8 paths into allocator before returning.
show_file_dialog :: proc(
	mode: odui_platform.File_Dialog_Mode,
	opts: odui_platform.File_Dialog_Native_Options,
	allocator := context.allocator,
) -> odui_platform.File_Dialog_Native_Result {
	NS.scoped_autoreleasepool()

	panel := create_file_panel(mode, opts)
	if panel == nil {
		return {}
	}

	if app := NS.Application.sharedApplication(); app != nil {
		app->activateIgnoringOtherApps(true)
	}

	if panel->runModal() != NS.ModalResponseOK {
		return {}
	}

	if mode == .Save_File {
		u := panel->URL()
		if u == nil {
			return {}
		}
		p := u->path()
		if p == nil {
			return {}
		}
		paths := make([]string, 1, allocator)
		paths[0] = strings.clone(p->odinString(), allocator)
		return {
			confirmed = true,
			paths     = paths,
			allocator = allocator,
		}
	}

	open_p := (^NS.OpenPanel)(panel)
	urls := open_p->URLs()
	if urls == nil {
		return {}
	}
	n := int(urls->count())
	if n == 0 {
		return {}
	}
	paths := make([dynamic]string, 0, n, allocator)
	for i in 0 ..< n {
		u := (^NSF.URL)(urls->objectAtIndex(NSF.UInteger(i)))
		if u == nil {
			continue
		}
		p := u->path()
		if p == nil {
			continue
		}
		append(&paths, strings.clone(p->odinString(), allocator))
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
}
