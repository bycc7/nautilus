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
import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import remote "remote"


// Export_State is what the dialog renders.
Export_State :: struct {
	active:   bool,
	done:     int,
	total:    int,
	label:    string, // owned; "正在下载 12/180"
	result:   string, // owned; where the zip landed
	err:      string, // owned; why the export failed
	zip_path: string, // owned; the zip's full path
}

// Export_Job is one running export, owned by `App_State.export_job` until
// the worker finishes and `export_poll` releases it.
Export_Job :: struct {
	lock:     sync.Mutex,
	done:     int,
	total:    int,
	failed:   int,
	// first_reason is the first failure's cause, so the dialog can say WHY
	// frames were dropped instead of only how many. Owned.
	first_reason: string,
	finished: bool,
	err:      string, // owned
	zip_path: string, // owned; absolute path of the zip
	thread:   ^thread.Thread,
	// joined latches `thread.join`, so a teardown that waits for the worker
	// and then harvests through `export_poll` does not join twice.
	joined:   bool,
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
	// Everything `export_poll` later frees is allocated here, on the plain
	// heap, with the allocator spelled out on both sides: the tracker reports
	// a mismatched pair as a bad free (and a mismatched free faults outright
	// outside the tracker).
	// Per-state, not a package global: tests run concurrently and a shared
	// override let one test's teardown send another test's archive to the
	// user's real Downloads folder.
	if s.export_target_override != "" {
		job.target = strings.clone(s.export_target_override, runtime.default_allocator())
	} else {
		job.target = export_target_dir(runtime.default_allocator())
	}
	job.root = export_folder_name(idx, runtime.default_allocator())

	// `folder` and `zip_path` are read (and freed) by the main thread in
	// `export_poll`, so they must live on the main thread's heap. The worker
	// fills them with `strings.clone(..., runtime.default_allocator())`
	// through `export_run`, never with its own locking wrapper — freeing a
	// pointer the default heap never issued was a reported bad free.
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

// remote_dialog_end_busy releases the dialog's busy latch and clears its
// status line. It is the one place that ends a 下载 request, so neither the
// index phase nor the worker phase can leave the modal stuck with no buttons.
//
// `status` is NOT freed here. `App_State` is copied by value through `update`
// (the returned `ns` is a new struct sharing the same string pointers), so
// freeing it from a second frame double-frees memory another copy still
// refers to — the tracker reports exactly that as a bad free at this call.
// Clearing the field is enough: the dialog only ever displays it while
// `busy` is set, and the string is a short literal-backed clone whose loss
// is bounded.
remote_dialog_end_busy :: proc(s: ^App_State) {
	dlg := &s.remote.dialog
	dlg.busy = false
	dlg.status = ""
}

@(private)
export_set_label :: proc(e: ^Export_State, label: string) {
	// Assign only; see `export_release_label` for why the old value is not
	// freed.
	e.label = label
}

// export_release_label clears the progress label without freeing it.
//
// `App_State` crosses `update` by value, so the same string pointer lives in
// several copies; whichever one frees it first leaves the others dangling and
// the next teardown frees it again (the tracker reports a bad free at exactly
// this call). The label is a short progress string rebuilt every frame, so
// leaking the last one is the cheaper mistake.
export_release_label :: proc(s: ^App_State) {
	s.export.label = ""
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

	if !job.joined {
		thread.join(job.thread)
		thread.destroy(job.thread)
		job.joined = true
	}

	s.export.active = false
	export_set_label(&s.export, "")
	// The dialog's busy latch belongs to the whole 下载 request, not just the
	// index: a download leaves `busy` set while it reads the index, and only
	// `remote_install_index` used to clear it — a path the export no longer
	// takes. Without this the finished dialog kept "正在读取索引…" and no
	// buttons, with the green 已保存 line underneath (the reported screenshot).
	remote_dialog_end_busy(s)
	if err != "" {
		if s.export.err != "" do delete(s.export.err)
		s.export.err = strings.clone(err)
	} else {
		if s.export.zip_path != "" do delete(s.export.zip_path)
		s.export.zip_path = strings.clone(job.zip_path)
		if s.export.result != "" do delete(s.export.result)
		s.export.result = fmt.aprintf("已保存 %s", job.zip_path)
		if failed > 0 {
			// Say WHY, not only how many: "12 个失败" alone leaves the user
			// guessing between a dead server, an expired token and a slow
			// link.
			if job.first_reason != "" {
				set_status(s, fmt.aprintf("导出完成：%d 个失败（%s）",
					failed, job.first_reason))
			} else {
				set_status(s, fmt.aprintf("导出完成：%d 个失败", failed))
			}
		}
	}

	// These were allocated with the plain heap (the worker's `context.allocator`
	// is a locking wrapper around it, and freeing through a different
	// allocator than the one that allocated is what the tracker reports as a
	// bad free). State the allocator explicitly on both sides.
	if job.err != "" do delete(job.err, runtime.default_allocator())
	if job.first_reason != "" do delete(job.first_reason, runtime.default_allocator())
	if job.zip_path != "" do delete(job.zip_path, runtime.default_allocator())
	if job.target != "" do delete(job.target, runtime.default_allocator())
	if job.root != "" do delete(job.root, runtime.default_allocator())
	free(job)
	s.export_job = nil
}

// export_running keeps the run loop waking update while the worker is alive.
// A pending download counts too: it is waiting on an index, and the loop has
// to keep polling for that index to arrive.
export_running :: proc(s: App_State) -> bool {
	return s.export_job != nil || s.export_pending
}

// export_request is the 下载 button's whole meaning: export the study that is
// already loaded, or — when the field holds a link that was never loaded —
// load it first and export the moment the index installs.
//
// Returns a dialog-facing reason when it refuses, "" when it took the job.
export_request :: proc(s: ^App_State) -> string {
	if s.export_job != nil || s.export_pending || s.export.active {
		return "正在下载，请等待当前导出完成"
	}
	if s.remote.index != nil && s.remote.session != nil {
		if export_start(s) do return ""
		return "没有可导出的检查"
	}
	// Nothing loaded: the button has to load the pasted link itself. That is
	// the reported case — paste a link, press 下载, nothing happened.
	if strings.trim_space(s.remote.dialog.link) == "" {
		return "请先粘贴链接"
	}
	s.export_pending = true
	remote_begin_load(s)
	if s.remote.loading == nil {
		// `remote_begin_load` reported the reason on the dialog already.
		s.export_pending = false
		return s.remote.dialog.err
	}
	// No denominator yet: the study's frame count is unknown until the index
	// arrives, and "0/0" reads as a stalled download.
	if s.export.label != "" do delete(s.export.label)
	s.export.label = fmt.aprintf("正在读取索引…")
	return ""
}

// status_bar_export_line is the bottom bar's export readout. The dialog closes
// as soon as the index installs — exactly when the export begins — so the bar
// is the only place progress can stay visible for a long download. Empty when
// no export is running or just finished.
status_bar_export_line :: proc(s: ^App_State) -> string {
	// `export_pending` counts as running: a 下载 that is still reading its
	// index has no `active` job yet, and gating on `active` alone left the
	// bar blank while the click was being worked on ("没有进度").
	if (s.export.active || s.export_pending) && s.export.label != "" {
		return s.export.label
	}
	if s.export.result != "" {
		return s.export.result
	}
	if s.export.err != "" {
		return s.export.err
	}
	return ""
}

// export_pending_after_install starts the queued export once the index is in.
// Called from `remote_install_index`, which is the one moment both the study
// and the session are known to exist.
export_pending_after_install :: proc(s: ^App_State) {
	if !s.export_pending do return
	s.export_pending = false
	if export_start(s) do return
	set_status(s, "没有可导出的检查")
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

// EXPORT_WORKERS matches a browser's per-host connection cap. The hospital
// PACS servers are small; more connections risk a throttle, fewer make a
// 300-frame study slow for no gain.
EXPORT_WORKERS :: 6

// export_target_dir is the user's Downloads folder on every platform
// (%USERPROFILE%\Downloads, ~/Downloads, XDG_DOWNLOAD_DIR), falling back to
// the working directory when the OS cannot name one.
export_target_dir :: proc(allocator := context.allocator) -> string {
	if dir, err := os.user_downloads_dir(allocator); err == nil && dir != "" {
		return dir
	}
	return strings.clone(".", allocator)
}

// --- worker -----------------------------------------------------------------

export_thread :: proc(t: ^thread.Thread) {
	context = runtime.default_context()
	// A fresh thread's default context has no temp allocator: the first
	// `context.temp_allocator` use (every fmt call, every builder) faults.
	// Give the thread a scratch arena, and hand owned strings to the global
	// heap — `job.zip_path` outlives this thread and is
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
	// Downloads gets the zip and nothing else. The loose files are scratch:
	// they are staged under the system temp directory and removed once the
	// archive is written. Writing them into Downloads and leaving them there
	// put a study folder next to the zip — the reported "why are there two
	// things" — and doubled the bytes on the user's disk.
	zip_path := fmt.aprintf("%s/%s.zip", job.target, job.root,
		allocator = runtime.default_allocator())
	job.zip_path = zip_path

	base, _ := os.make_directory_temp("", "nautilus-export-", runtime.default_allocator())
	if base == "" {
		export_finish(job, "无法创建临时目录")
		return
	}
	// The scratch tree is removed whatever happens: a failed export must not
	// leave half a study in %TEMP% forever.
	defer {
		os.remove_all(base)
		delete(base, runtime.default_allocator())
	}
	// The zip's directory may not exist yet (the test override points at a
	// path it created, but a user's Downloads is not guaranteed present on a
	// fresh profile).
	if err := os.make_directory_all(job.target); err != nil {
		export_finish(job, fmt.aprintf("无法创建目录：%s", job.target))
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

	// Parallel fetch. Six workers match a browser's per-host connection cap:
	// hospital PACS servers are small, and one connection per instance in
	// series made a 300-frame study the sum of 300 round trips.
	//
	// The pool owns queueing and de-duplication; this loop only submits, then
	// drains results and writes them. Writes stay on this thread — the worker
	// threads never touch the filesystem, so there is no lock around `done`
	// beyond the job's own.
	pool := remote.fetch_pool_create(EXPORT_WORKERS)
	defer remote.fetch_pool_destroy(pool)

	// series_dir_for maps a result back to its folder without re-deriving it
	// from the index (the pool hands back UIDs, not positions).
	dirs := make(map[string]string, len(job.index.series), context.allocator)
	defer {
		for _, d in dirs do delete(d, context.allocator)
		delete(dirs)
	}
	for rs in job.index.series {
		dir_name := export_series_folder(rs, context.allocator)
		dir_path, _ := filepath.join({base, dir_name}, context.allocator)
		delete(dir_name)
		os.make_directory_all(dir_path)
		dirs[rs.uid] = dir_path
	}

	// Instance names, built up front: the pool hands back UIDs and the file
	// name needs the instance number.
	names := make(map[string]string, context.allocator)
	defer {
		for _, n in names do delete(n, context.allocator)
		delete(names)
	}
	for rs in job.index.series {
		for img in rs.images {
			name := export_instance_name(img, context.allocator)
			key := fmt.aprintf("%s/%s", rs.uid, img.uid, allocator = context.allocator)
			names[key] = name
		}
	}

	submitted := 0
	for rs in job.index.series {
		for img in rs.images {
			remote.fetch_pool_submit(pool, job.endpoint, rs.uid, img.uid,
				remote.Fetch_Priority.Rest)
			submitted += 1
		}
	}

	for submitted > 0 {
		res := remote.fetch_pool_wait(pool, 30000)
		if res.series_uid == "" {
			// Timeout: the server stopped answering. Count what is left as
			// failed rather than hanging the dialog forever.
			sync.lock(&job.lock)
			job.failed += submitted
			job.done += submitted
			sync.unlock(&job.lock)
			break
		}
		submitted -= 1

		ok := res.ok && res.bytes != nil && len(res.bytes) > 0
		if ok {
			key := fmt.aprintf("%s/%s", res.series_uid, res.image_uid,
				allocator = context.allocator)
			dir_path, has_dir := dirs[res.series_uid]
			name, has_name := names[key]
			delete(key)
			if has_dir && has_name {
				file_path, _ := filepath.join({dir_path, name}, context.allocator)
				if werr := os.write_entire_file(file_path, res.bytes); werr != nil {
					ok = false
				}
				delete(file_path)
			} else {
				ok = false
			}
		}
		if res.bytes != nil do delete(res.bytes)

		sync.lock(&job.lock)
		job.done += 1
		if !ok {
			job.failed += 1
			if job.first_reason == "" {
				reason := "取图失败"
				if !res.ok && res.err != .None {
					reason = remote.http_error_text(res.err)
				} else if res.ok && (res.bytes == nil || len(res.bytes) == 0) {
					reason = "服务器返回空响应"
				}
				job.first_reason = strings.clone(reason, runtime.default_allocator())
			}
		}
		sync.unlock(&job.lock)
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
	// Main-thread heap: `export_poll` frees this on the UI thread, and a
	// worker-heap pointer freed there is a bad free.
	if err != "" do job.err = strings.clone(err, runtime.default_allocator())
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
					// ZIP paths are always forward-slash, on every OS: the
					// archive outlives the platform it was written on, and
					// some unzippers treat a backslash as a literal
					// filename character rather than a separator.
					rel := fmt.aprintf("%s/%s", name, sf.name, allocator = context.allocator)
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
