package nautilus

// Task 5: 双上限 LRU——原始解码帧缓存。键是 (file, frame)，值是一个
// 拥有 raw 字节的 Cached_Frame。淘汰发生在 put 之后，按「同容量链表
// 尾部最久未用」推进，直到同时满足帧数与字节数两个上限。
//
// 单帧超过字节上限的 put 被拒绝而不是把整表清空：一个 13.6 MP 的
// 32-bit 帧（218 MB）不该把 255 个可用帧换成 0 个。

import "core:strings"
import d "../vendor/dicom"

Frame_Key :: struct {
	file:  string, // 稳定的堆字符串（缓存克隆）
	frame: int,
}

Rescale :: struct {
	slope:     f64,
	intercept: f64,
	valid:     bool,
}
Spacing_Kind :: enum u8 {
	None,
	Pixel_Spacing,  // (0028,0030) calibrated patient-plane mm
	Imager_Spacing, // (0018,1164) detector-plane mm (Imager)
}

Cached_Frame :: struct {
	key:           Frame_Key,
	info:          d.Pixel_Info,
	raw:           []u8, // 已解码的单帧样本，由缓存拥有
	rescale:       Rescale,
	window:        d.Render_Options, // 数据集默认窗（valid_window=false 表示按帧统计）
	pixel_spacing: [2]f64,
	has_spacing:   bool,
	spacing_kind:  Spacing_Kind,
	palette_rgb:   []u8, // Palette Color 的 RGB 表，缓存拥有
	palette:       d.Palette, // LUT slices owned by the cache
	decode_ms:     f64,
	// source is the encoded DICOM this frame was decoded from, when the frame
	// did not come from a path (a remote instance arrives over HTTP). The tag
	// inspector needs the file to read its elements, and a synthetic
	// `remote://` key has nothing to open on disk — keeping the bytes is what
	// lets the panel show a remote study's tags. nil for local files, which
	// the inspector re-reads from `key.file`.
	source:        []u8,

	// LRU 链表：head = 最近使用，tail = 最久未用。侵入式，无单独分配。
	prev, next: ^Cached_Frame,
}

Frame_Cache :: struct {
	entries:     map[Frame_Key]^Cached_Frame,
	head, tail:  ^Cached_Frame,
	max_frames:  int,
	max_bytes:   int,
	bytes_used:  int,
	hits:        u64,
	misses:      u64,
	// pins counts the holders that still read an entry's samples — the
	// viewport panels. An entry with a non-zero count is never evicted: the
	// painter reads `raw` after `update` returns, so freeing it under the
	// pane is a use-after-free (it presented as the app exiting by itself
	// while a remote study streamed in).
	pins:        map[Frame_Key]int,
}

frame_key_make :: proc(file: string, frame: int) -> Frame_Key {
	return {file = file, frame = frame}
}

frame_cache_init :: proc(c: ^Frame_Cache, max_frames: int, max_bytes: int) {
	c.entries = make(map[Frame_Key]^Cached_Frame)
	c.pins = make(map[Frame_Key]int)
	c.max_frames = max_frames
	c.max_bytes = max_bytes
}

frame_cache_destroy :: proc(c: ^Frame_Cache) {
	for c.head != nil {
		n := c.head.next
		frame_cache_free_entry(c.head)
		c.head = n
	}
	delete(c.entries)
	c.entries = nil
	delete(c.pins)
	c.pins = nil
	c.head = nil
	c.tail = nil
	c.bytes_used = 0
}

// frame_release_buffers frees every buffer a Cached_Frame owns and zeroes the node, leaving
// the node itself allocated. Eviction, replacement and a frame the cache never took all go
// through here, so a buffer added to the struct has exactly one place to be freed.
frame_release_buffers :: proc(e: ^Cached_Frame) {
	if e.key.file != "" do delete(e.key.file)
	delete(e.raw)
	if e.source != nil do delete(e.source)
	if e.palette_rgb != nil do delete(e.palette_rgb)
	if e.palette.valid {
		delete(e.palette.red)
		delete(e.palette.green)
		delete(e.palette.blue)
	}
	e^ = {}
}

// heap_palette deep-copies a palette's three channel tables. A frame owns its copies: a
// direct table points into the document's mmap, which is unmapped before the frame is
// ever drawn, and a segmented table belongs to the caller that expanded it.
heap_palette :: proc(pal: d.Palette, allocator := context.allocator) -> d.Palette {
	out := pal
	out.owned = false
	out.red = make([]u8, len(pal.red), allocator)
	out.green = make([]u8, len(pal.green), allocator)
	out.blue = make([]u8, len(pal.blue), allocator)
	copy(out.red, pal.red)
	copy(out.green, pal.green)
	copy(out.blue, pal.blue)
	return out
}

@(private)
frame_cache_free_entry :: proc(e: ^Cached_Frame) {
	frame_release_buffers(e)
	free(e)
}

@(private)
frame_cache_unlink :: proc(c: ^Frame_Cache, e: ^Cached_Frame) {
	if e.prev != nil { e.prev.next = e.next } else { c.head = e.next }
	if e.next != nil { e.next.prev = e.prev } else { c.tail = e.prev }
	e.prev = nil
	e.next = nil
}

@(private)
frame_cache_push_front :: proc(c: ^Frame_Cache, e: ^Cached_Frame) {
	e.prev = nil
	e.next = c.head
	if c.head != nil do c.head.prev = e
	c.head = e
	if c.tail == nil do c.tail = e
}

@(private)
frame_cache_touch :: proc(c: ^Frame_Cache, e: ^Cached_Frame) {
	if c.head == e do return
	frame_cache_unlink(c, e)
	frame_cache_push_front(c, e)
}

// frame_cache_get returns the entry and marks it most-recently-used.
frame_cache_get :: proc(c: ^Frame_Cache, key: Frame_Key) -> ^Cached_Frame {
	e, ok := c.entries[key]
	if !ok || e == nil {
		c.misses += 1
		return nil
	}
	c.hits += 1
	frame_cache_touch(c, e)
	return e
}

// frame_cache_peek looks up without disturbing LRU order; used by the
// prefetcher to skip already-resident frames.
frame_cache_peek :: proc(c: ^Frame_Cache, key: Frame_Key) -> ^Cached_Frame {
	e, ok := c.entries[key]
	if !ok do return nil
	return e
}

// frame_cache_put takes ownership of `entry` and everything it points at: the
// raw samples, the palette, and the path (cloned). The caller must not free
// them afterwards — use the returned pointer.
//
// The stored entry is a distinct allocation from `entry`, so returning it is
// the only safe way for a caller to keep showing a frame: installing the
// caller's copy instead makes the pane and the cache share `raw`, and the
// next eviction frees samples the painter still reads.
//
// A frame larger than max_bytes is rejected and nothing is stored; ownership
// then stays with the caller.
frame_cache_put :: proc(c: ^Frame_Cache, entry: ^Cached_Frame) -> (stored: ^Cached_Frame, ok: bool) {
	if entry == nil do return nil, false
	size := len(entry.raw) + len(entry.palette_rgb)
	if size > c.max_bytes do return nil, false

	// The cache owns the entry allocation and a clone of the file path so
	// both outlive the caller (whose literal may sit on a stack frame and
	// whose string is often temp-allocated). Clone before the replaced
	// entry is freed: a re-put may hand back the cache's own clone of
	// the path, which must survive the copy.
	own := new(Cached_Frame)
	own^ = entry^
	if own.key.file != "" do own.key.file = strings.clone(own.key.file)
	own.prev = nil
	own.next = nil

	if old, had := c.entries[entry.key]; had {
		frame_cache_unlink(c, old)
		c.bytes_used -= len(old.raw) + len(old.palette_rgb)
		delete_key(&c.entries, entry.key)
		// A pinned entry is still on screen: hand the new samples to the
		// same allocation so the pane's pointer stays valid, instead of
		// freeing memory the painter is about to read.
		if c.pins[old.key] > 0 {
			frame_release_buffers(old)
			old^ = own^
			free(own)
			own = old
		} else {
			frame_release_buffers(old)
			free(old)
		}
	}

	c.entries[own.key] = own
	c.bytes_used += size
	frame_cache_push_front(c, own)

	// Evict from the tail, skipping anything a panel is still displaying.
	// A pinned entry cannot be freed: the painter reads its samples after
	// `update` returns, so reclaiming it under the pane is a use-after-free.
	//
	// `own` is skipped too. When every other entry is pinned the walk climbs
	// all the way to the head — which is `own` — and freeing it here would
	// hand back `ok = false` for memory that was already freed, so the caller
	// would free the same samples again. That double free is what crashed the
	// app a moment after a remote study's thumbnails appeared.
	for c.head != nil && (frame_cache_len(c) > c.max_frames || c.bytes_used > c.max_bytes) {
		victim := c.tail
		for victim != nil && (victim == own || c.pins[victim.key] > 0) {
			victim = victim.prev
		}
		if victim == nil do break // everything left is in use
		frame_cache_unlink(c, victim)
		delete_key(&c.entries, victim.key)
		c.bytes_used -= len(victim.raw) + len(victim.palette_rgb)
		frame_cache_free_entry(victim)
	}

	// The cache may sit above its caps when every entry is in use; it
	// reclaims the next time something becomes evictable.
	return own, true
}

// frame_cache_pin marks `key` as in use by a panel, so eviction skips it.
// Pair every call with `frame_cache_unpin`; a pinned entry survives both the
// LRU sweep and a re-put of the same key.
frame_cache_pin :: proc(c: ^Frame_Cache, key: Frame_Key) {
	if _, ok := c.entries[key]; !ok do return
	c.pins[key] += 1
}

// frame_cache_unpin releases one holder. The entry becomes evictable again
// (but is not freed here — the next put's sweep reclaims it).
frame_cache_unpin :: proc(c: ^Frame_Cache, key: Frame_Key) {
	n := c.pins[key]
	if n <= 1 {
		delete_key(&c.pins, key)
		return
	}
	c.pins[key] = n - 1
}

// frame_cache_pinned reports whether `key` is currently held by a panel.
frame_cache_pinned :: proc(c: ^Frame_Cache, key: Frame_Key) -> bool {
	return c.pins[key] > 0
}

frame_cache_len :: proc(c: ^Frame_Cache) -> int {
	return len(c.entries)
}

frame_cache_bytes :: proc(c: ^Frame_Cache) -> int {
	return c.bytes_used
}

// frame_cache_hit_rate returns hits/(hits+misses); 1.0 before any lookup.
frame_cache_hit_rate :: proc(c: ^Frame_Cache) -> f64 {
	total := c.hits + c.misses
	if total == 0 do return 1
	return f64(c.hits) / f64(total)
}

// frame_cache_evict_all drops every entry (window/patient switch).
frame_cache_evict_all :: proc(c: ^Frame_Cache) {
	for c.head != nil {
		n := c.head.next
		frame_cache_free_entry(c.head)
		c.head = n
	}
	clear(&c.entries)
	c.tail = nil
	c.bytes_used = 0
}
