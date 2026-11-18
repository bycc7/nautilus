package nautilus

// The Ctrl+T download: write every frame of the loaded remote study to disk
// as `<study folder>/<series folder>/<instance>.dcm`, drop the index response
// beside the series folders as `studyIndex.json`, and zip the whole study
// folder into the user's Downloads directory.
//
// The worker owns its copies of everything it reads. It never touches
// `App_State`: the UI publishes progress through a mutex-guarded job record,
// and `export_poll` folds that into the dialog.

import "core:fmt"
import "core:os"
import "core:mem"
import "core:path/filepath"
import "core:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import remote "remote"

// export_override_dir sends the output somewhere other than the user's
// Downloads folder. Tests set it; the app leaves it empty.
export_override_dir: string

// Export_State is what the dialog renders.
Export_State :: struct {
	active:   bool,
	done:     int,
	total:    int,
	label:    string, // owned; "正在下载 12/180"
	result:   string, // owned; where the zip landed
	err:      string, // owned; why the export failed
	folder:   string, // owned; the study folder's name
	zip_path: string, // owned; the zip's name
}

// Export_Job is one running export, owned by `App_State.export_job` until
// the worker finishes and `export_poll` releases it.
Export_Job :: struct {
	lock:     sync.Mutex,
	done:     int,
	total:    int,
	failed:   int,
	finished: bool,
	err:      string, // owned
	folder:   string, // owned; absolute path of the study folder
	zip_path: string, // owned; absolute path of the zip
	thread:   ^thread.Thread,
	// heap is the mutex-guarded process allocator. A worker's
	// `runtime.default_allocator()` shares the main thread's heap without
	// its lock, so a `delete` here raced the UI's allocations and faulted.
	// Everything the worker allocates or frees goes through this.
	heap_lock: sync.Mutex,
	heap:      runtime.Allocator,

	// Inputs, copied so the worker never reads App_State.
	endpoint: remote.Endpoint,
	index:    ^remote.Study_Index, // borrowed; the study cannot change mid-export
	target:   string,              // owned; where the zip goes
	root:     string,              // owned; the study folder name
}

// export_start launches the worker. Returns false when there is nothing to
// export or one is already running.
export_start :: proc(s: ^App_State) -> bool {
	if s.export_job != nil || s.remote.index == nil || s.remote.session == nil {
		return false
	}
	idx := s.remote.index
	total := 0
	for rs in idx.series do total += len(rs.images)
	if total == 0 do return false

	job := new(Export_Job)
	job.total = total
	job.index = idx
	job.endpoint = s.remote.endpoint
	if export_override_dir != "" {
		job.target = strings.clone(export_override_dir)
	} else {
		job.target = export_target_dir()
	}
	job.root = export_folder_name(idx)

	job.heap = locking_allocator(&job.heap_lock, runtime.default_allocator())
	job.thread = thread.create(export_thread)
	job.thread.data = job
	thread.start(job.thread)

	s.export_job = job
	s.export.active = true
	s.export.done = 0
	s.export.total = total
	if s.export.err != "" { delete(s.export.err); s.export.err = "" }
	if s.export.result != "" { delete(s.export.result); s.export.result = "" }
	export_set_label(&s.export, fmt.aprintf("正在下载 0/%d", total))
	return true
}

@(private)
export_set_label :: proc(e: ^Export_State, label: string) {
	if e.label != "" do delete(e.label)
	e.label = label
}

// export_poll folds the worker's progress into the dialog. Called once per
// frame while an export is active; joins and releases the job when it ends.
export_poll :: proc(s: ^App_State) {
	job := s.export_job
	if job == nil do return

	sync.lock(&job.lock)
	done, failed, finished, err := job.done, job.failed, job.finished, job.err
	sync.unlock(&job.lock)

	s.export.done = done
	if !finished {
		if failed > 0 {
			export_set_label(&s.export, fmt.aprintf("正在下载 %d/%d（%d 个失败）",
				done, job.total, failed))
		} else {
			export_set_label(&s.export, fmt.aprintf("正在下载 %d/%d", done, job.total))
		}
		return
	}

	thread.join(job.thread)
	thread.destroy(job.thread)

	s.export.active = false
	export_set_label(&s.export, "")
	if err != "" {
		if s.export.err != "" do delete(s.export.err)
		s.export.err = strings.clone(err)
	} else {
		if s.export.folder != "" do delete(s.export.folder)
		s.export.folder = strings.clone(job.folder)
		if s.export.zip_path != "" do delete(s.export.zip_path)
		s.export.zip_path = strings.clone(job.zip_path)
		if s.export.result != "" do delete(s.export.result)
		s.export.result = fmt.aprintf("已保存 %s", job.zip_path)
		if failed > 0 {
			set_status(s, fmt.aprintf("导出完成：%d 个失败", failed))
		}
	}

	if job.err != "" do delete(job.err)
	if job.folder != "" do delete(job.folder)
	if job.zip_path != "" do delete(job.zip_path)
	if job.target != "" do delete(job.target)
	if job.root != "" do delete(job.root)
	free(job)
	s.export_job = nil
}

// export_running keeps the run loop waking update while the worker is alive.
export_running :: proc(s: App_State) -> bool {
	return s.export_job != nil
}

// --- naming -----------------------------------------------------------------

// export_folder_name is the study folder: patient and description, which is
// what a radiologist recognises, plus a UID tail so two same-named studies
// never collide.
export_folder_name :: proc(idx: ^remote.Study_Index, allocator := context.allocator) -> string {
	name := idx.patient_name
	if name == "" do name = "study"
	if idx.study_desc != "" do name = fmt.aprintf("%s_%s", name, idx.study_desc, allocator = allocator)
	tail := idx.study_uid
	if len(tail) > 12 do tail = tail[len(tail) - 12:]
	if tail != "" do name = fmt.aprintf("%s_%s", name, tail, allocator = allocator)
	return export_sanitize(name, allocator)
}

// export_series_folder is one series directory: numeric prefix for a stable
// sort in Finder/Explorer, then modality and description.
export_series_folder :: proc(rs: remote.Remote_Series, allocator := context.allocator) -> string {
	name := fmt.aprintf("%02d_%s", rs.number, rs.modality, allocator = allocator)
	if rs.description != "" do name = fmt.aprintf("%s_%s", name, rs.description, allocator = allocator)
	return export_sanitize(name, allocator)
}

// export_instance_name is one instance inside its series folder. The UID is
// what makes it unique; the numeric prefix keeps the series in acquisition
// order.
export_instance_name :: proc(img: remote.Remote_Image, allocator := context.allocator) -> string {
	uid := export_sanitize(img.uid, allocator)
	defer delete(uid, allocator)
	return fmt.aprintf("IM%04d_%s.dcm", img.number, uid, allocator = allocator)
}

// export_sanitize makes a string safe for a file name on every platform we
// support: no path separators, none of Windows' reserved characters, no
// trailing dot or space (Windows drops those silently, which desynchronises
// the folder from the zip's entry names), and a byte cap that leaves room for
// the deepest series path.
export_sanitize :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	last_sep := false
	for r in s {
		ok := r >= 0x20 && r != '/' && r != '\\' && r != ':' && r != '*' &&
		      r != '?' && r != '"' && r != '<' && r != '>' && r != '|'
		if !ok do continue
		if r == ' ' || r == '_' || r == '-' {
			if last_sep do continue
			last_sep = true
		} else {
			last_sep = false
		}
		strings.write_rune(&b, r)
	}
	out := strings.trim_space(strings.to_string(b))
	out = strings.trim(out, "._-")

	// Byte-wise truncation can split a UTF-8 rune; back off to a boundary.
	if len(out) > 96 {
		cut := 96
		for cut > 0 && (out[cut] & 0xC0) == 0x80 do cut -= 1
		out = out[:cut]
	}
	return strings.clone(out, allocator)
}

// export_target_dir is the user's Downloads folder on every platform
// (%USERPROFILE%\Downloads, ~/Downloads, XDG_DOWNLOAD_DIR), falling back to
// the working directory when the OS cannot name one.
export_target_dir :: proc() -> string {
	if dir, err := os.user_downloads_dir(context.allocator); err == nil && dir != "" {
		return dir
	}
	return strings.clone(".")
}

// --- worker -----------------------------------------------------------------

export_thread :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	// A fresh thread's default context has no temp allocator: the first
	// `context.temp_allocator` use (every fmt call, every builder) faults.
	// Give the thread a scratch arena, and hand owned strings to the global
	// heap — `job.folder` and `job.zip_path` outlive this thread and are
	// read by `export_poll` on the main thread.
	job := cast(^Export_Job)t.data
	context.allocator = job.heap
	arena: mem.Arena
	mem.arena_init(&arena, make([]byte, 1 << 20, runtime.default_allocator()))
	context.temp_allocator = mem.arena_allocator(&arena)
	defer {
		mem.arena_free_all(&arena)
		delete(arena.data, runtime.default_allocator())
	}
	export_run(job)
}

// export_run fetches every instance, writes the loose files, then zips them.
//
// A failed instance is counted and skipped: one dead frame out of 300 must
// not throw away the other 299, and the dialog reports the count.
export_run :: proc(job: ^Export_Job) {
	base, _ := filepath.join({job.target, job.root}, context.allocator)
	job.folder = strings.clone(base)
	zip_path := fmt.aprintf("%s.zip", base)
	job.zip_path = zip_path

	if err := os.make_directory_all(base); err != nil {
		export_finish(job, fmt.aprintf("无法创建目录：%s", base))
		return
	}

	headers := remote.endpoint_headers(job.endpoint)
	defer delete(headers)

	// studyIndex.json first: if the network dies halfway, the folder still
	// says which study it is.
	if job.index.raw != nil {
		json_path, _ := filepath.join({base, "studyIndex.json"}, context.allocator)
		defer delete(json_path)
		werr := os.write_entire_file(json_path, job.index.raw)
		if werr != nil {
			export_finish(job, fmt.aprintf("无法写入 studyIndex.json：%v", werr))
			return
		}
	}

	for rs in job.index.series {
		dir_name := export_series_folder(rs, context.allocator)
		defer delete(dir_name)
		dir_path, _ := filepath.join({base, dir_name}, context.allocator)
		os.make_directory_all(dir_path)
		defer delete(dir_path)

		for img in rs.images {
			path := remote.instance_path(job.endpoint, rs.uid, img.uid)
			res, herr := remote.http_get(job.endpoint.host, path, headers)
			defer delete(path)

			ok := herr == .None && res.status == 200 && len(res.body) > 0
			if ok {
				name := export_instance_name(img, context.allocator)
				defer delete(name)
				file_path, _ := filepath.join({dir_path, name}, context.allocator)
				if werr := os.write_entire_file(file_path, res.body); werr != nil {
					ok = false
				}
				delete(file_path)
			}
			if res.body != nil do delete(res.body)
			if res.headers != nil do delete(res.headers)

			sync.lock(&job.lock)
			job.done += 1
			if !ok do job.failed += 1
			sync.unlock(&job.lock)
		}
	}

	// Zip what landed, walking the folder so the archive always matches the
	// disk (no second bookkeeping list to drift).
	zerr := export_zip_folder(base, zip_path)
	if err := zerr; err != "" {
		export_finish(job, err)
		return
	}
	export_finish(job, "")
}

@(private)
export_finish :: proc(job: ^Export_Job, err: string) {
	sync.lock(&job.lock)
	job.finished = true
	if err != "" do job.err = strings.clone(err)
	sync.unlock(&job.lock)
}

// export_zip_folder writes every file under `base` into `zip_path`, with
// paths relative to `base` so the archive opens as one study folder's
// contents.
export_zip_folder :: proc(base, zip_path: string) -> string {
	z, zerr := zip_file_create(zip_path)
	if zerr != nil do return fmt.aprintf("无法创建压缩包：%s", zip_path)

	names: [dynamic]string
	defer {
		for n in names do delete(n)
		delete(names)
	}

	// Two levels: series folders hold the instances, the root holds the
	// index. A recursive walk is unnecessary and would also pick up stray
	// directories a user dropped in.
	root_files, rerr := os.read_all_directory_by_path(base, context.allocator)
	if rerr != nil {
		zip_file_close(&z)
		return fmt.aprintf("无法读取目录：%s", base)
	}
	for fi in root_files {
		// `File_Info.name` is a slice of `fullpath`, not its own allocation:
		// freeing it frees the middle of another allocation. Release
		// `fullpath` only, once, after the entry is used.
		name := fi.name
		if fi.type == .Directory {
			sub, _ := filepath.join({base, name}, context.allocator)
			sub_files, serr := os.read_all_directory_by_path(sub, context.allocator)
			if serr == nil {
				for sf in sub_files {
					if sf.type == .Directory do continue
					rel, _ := filepath.join({name, sf.name}, context.allocator)
					export_zip_add(&z, sub, sf.name, rel, &names)
					delete(rel)
				}
				delete(sub_files)
			}
			delete(sub)
		} else {
			export_zip_add(&z, base, name, name, &names)
		}
	}
	for fi in root_files do os.file_info_delete(fi, context.allocator)
	delete(root_files)

	if cerr := zip_file_close(&z); cerr != nil {
		return fmt.aprintf("无法完成压缩包：%s", zip_path)
	}
	return ""
}

@(private)
export_zip_add :: proc(z: ^Zip_File, dir, file, entry_name: string,
	names: ^[dynamic]string) {
	full, _ := filepath.join({dir, file}, context.allocator)
	defer delete(full)
	data, err := os.read_entire_file(full, context.allocator)
	if err != nil do return
	defer delete(data)

	// The writer borrows the name until close, so it must outlive the call.
	owned := strings.clone(entry_name)
	append(names, owned)
	zerr := zip_file_add(z, owned, data)
}
