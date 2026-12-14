package odui_gpu

import "core:mem"
import "core:mem/virtual"

// §5.3 + §4.2: the glyph atlas. Four R8 slices in one Texture2DArray, shelf
// packed, LRU by last-used frame, with a flush-and-reencode path when a frame's
// text cannot fit (§5.3.4).

ATLAS_DIM :: 2048
ATLAS_INIT_DIM :: 512
ATLAS_SLICES :: 4
ATLAS_SMALL_MAX_PX :: 32 // <= 32px uses slices 0..1, larger uses 2..3

Shelf :: struct {
	y:              u16,
	height:         u16,
	x:              u16,
	last_used_frame: u64,
	clear_type:      bool, // §19: the bitmap is 3x wide subpixel coverage
}

Atlas_Slice :: struct {
	shelves:      [64]Shelf,
	shelf_count:  int,
	next_y:       u16,
	full:         bool,
}

Glyph_Key :: struct {
	font_id:   u16,
	glyph:     u32,
	size_quarter_px: u16,
	subpx_x:   u8, // 0..3 horizontal subpixel position (§5.1)
}

Glyph_Entry :: struct {
	key:       Glyph_Key,
	slice:     u8,
	x, y:      u16,
	w, h:      u16,
	last_used_frame: u64,
	clear_type:      bool, // §19: the bitmap is 3x wide subpixel coverage
	has_metrics:     bool, // §19: native rasterizer supplied exact ink metrics
	x_off, y_off:    f32,
	ink_w, ink_h:    f32,
}

Atlas :: struct {
	// Side length in px. 2048 normally; §8 Gate 3.3 shrinks it to 256 to force
	// the flush-and-reencode path with 2,000 unique glyphs on screen.
	dim:         int,
	allocator:   mem.Allocator,
	slices:      [ATLAS_SLICES]Atlas_Slice,
	// CPU shadow of the R8 pixels, allocated lazily per-slice on first blit
	// and uploaded per-slice when dirty.
	pixels:      [ATLAS_SLICES][]u8,
	dirty:       [ATLAS_SLICES]bool,
	entries:     map[Glyph_Key]Glyph_Entry,
	generation:  u32, // bumped on DPI migration or a full flush (§5.3.2/§5.3.4)
	frame:       u64,
}

atlas_init :: proc(a: ^Atlas, allocator: mem.Allocator, dim: int = ATLAS_DIM) {
	a.dim = dim
	a.allocator = allocator
	a.entries = make(map[Glyph_Key]Glyph_Entry, allocator)
	for i in 0 ..< ATLAS_SLICES {
		a.pixels[i] = nil
		a.dirty[i] = false
		a.slices[i] = {}
	}
	a.generation = 1
}

// atlas_reset clears everything (entries, shelves, pixels) and optionally
// resizes — used by the Gate 3.3 stress mode and DPI migration.
atlas_reset :: proc(a: ^Atlas, allocator: mem.Allocator, dim: int) {
	free_alloc := a.allocator.procedure != nil ? a.allocator : allocator
	if a.dim != dim {
		for i in 0 ..< ATLAS_SLICES {
			if a.pixels[i] != nil {
				delete(a.pixels[i], free_alloc)
				a.pixels[i] = nil
			}
			a.dirty[i] = false
		}
		a.dim = dim
		a.allocator = allocator
	} else {
		if a.allocator.procedure == nil {
			a.allocator = allocator
		}
		for i in 0 ..< ATLAS_SLICES {
			if a.pixels[i] != nil {
				mem.zero_slice(a.pixels[i])
				a.dirty[i] = true
			} else {
				a.dirty[i] = false
			}
		}
	}
	clear(&a.entries)
	for i in 0 ..< ATLAS_SLICES {
		a.slices[i] = {}
	}
	a.generation += 1
}

atlas_destroy :: proc(a: ^Atlas) {
	for i in 0 ..< ATLAS_SLICES {
		if a.pixels[i] != nil {
			delete(a.pixels[i], a.allocator)
		}
	}
	delete(a.entries)
	a^ = {}
}

// atlas_slice_for picks the bucket for a physical font height (§5.3.1). The
// two slices per bucket alternate so a full slice can spill into its sibling.
atlas_slice_for :: proc(a: ^Atlas, size_px: f32, glyph_w, glyph_h: int) -> int {
	base := size_px <= ATLAS_SMALL_MAX_PX ? 0 : 2
	for attempt in 0 ..< 2 {
		s := base + attempt
		if atlas_can_fit(a, &a.slices[s], glyph_w, glyph_h) {
			return s
		}
	}
	return -1
}

atlas_can_fit :: proc(a: ^Atlas, s: ^Atlas_Slice, w, h: int) -> bool {
	dim := a.dim
	if s.full || w <= 0 || h <= 0 || w > dim || h > dim {
		return false
	}
	// Current shelf has room?
	if s.shelf_count > 0 {
		cur := &s.shelves[s.shelf_count - 1]
		if int(cur.x) + w <= dim && int(cur.height) >= h {
			return true
		}
	}
	// A new shelf fits vertically?
	return int(s.next_y) + h <= dim
}

// atlas_alloc reserves a rect for one glyph, returning (slice, x, y).
atlas_alloc :: proc(a: ^Atlas, size_px: f32, w, h: int) -> (slice: int, x, y: u16, ok: bool) {
	slice = atlas_slice_for(a, size_px, w, h)
	if slice < 0 {
		return -1, 0, 0, false
	}
	s := &a.slices[slice]
	// Reuse the current shelf when it has horizontal room and enough height.
	if s.shelf_count > 0 {
		cur := &s.shelves[s.shelf_count - 1]
		if int(cur.x) + w <= a.dim && int(cur.height) >= h {
			x = cur.x
			y = cur.y
			cur.x = u16(int(cur.x) + w)
			cur.last_used_frame = a.frame
			return slice, x, y, true
		}
	}
	// New shelf.
	if s.shelf_count >= len(s.shelves) {
		s.full = true
		return -1, 0, 0, false
	}
	if int(s.next_y) + h > a.dim {
		s.full = true
		return -1, 0, 0, false
	}
	s.shelves[s.shelf_count] = Shelf {
		y = s.next_y, height = u16(h), x = u16(w), last_used_frame = a.frame,
	}
	x = 0
	y = s.next_y
	s.shelf_count += 1
	s.next_y = u16(int(s.next_y) + h)
	return slice, x, y, true
}

// atlas_blit writes a coverage bitmap into the CPU shadow (§5.3).
atlas_blit :: proc(a: ^Atlas, slice: int, x, y: u16, w, h: int, bitmap: []u8) {
	if slice < 0 || slice >= ATLAS_SLICES {
		return
	}
	if a.pixels[slice] == nil {
		a.pixels[slice] = make([]u8, a.dim * a.dim, a.allocator)
	}
	for row in 0 ..< h {
		dst_off := (int(y) + row) * a.dim + int(x)
		src_off := row * w
		copy(a.pixels[slice][dst_off:], bitmap[src_off:src_off + w])
	}
	a.dirty[slice] = true
}

// atlas_uv returns normalized UVs for a glyph entry.
atlas_uv :: proc(a: ^Atlas, e: ^Glyph_Entry) -> [4]f32 {
	d := f32(a.dim)
	return [4]f32 {
		f32(e.x) / d,
		f32(e.y) / d,
		f32(int(e.x) + int(e.w)) / d,
		f32(int(e.y) + int(e.h)) / d,
	}
}

// atlas_evict_stale frees shelves untouched for `stale_frames`, but only those
// from frames before the current one (§5.3.4 step 3: never evict what this
// frame still references).
atlas_evict_stale :: proc(a: ^Atlas, stale_frames: u64) -> int {
	freed := 0
	for i in 0 ..< ATLAS_SLICES {
		s := &a.slices[i]
		// Simple policy: when a slice is full, clear the whole slice if none of
		// its shelves were used this frame; a live slice is left alone.
		if !s.full {
			continue
		}
		live := false
		for k in 0 ..< s.shelf_count {
			if s.shelves[k].last_used_frame >= a.frame {
				live = true
				break
			}
		}
		if live {
			continue
		}
		s.shelf_count = 0
		s.next_y = 0
		s.full = false
		if a.pixels[i] != nil {
			mem.zero_slice(a.pixels[i])
			a.dirty[i] = true
		}
		freed += 1
	}
	if freed > 0 {
		// Cached UVs in that slice are gone: force a re-raster of the next use.
		dead := make([dynamic]Glyph_Key, 0, 16, context.temp_allocator)
		for k, e in a.entries {
			append(&dead, k)
		}
		for k in dead {
			delete_key(&a.entries, k)
		}
		a.generation += 1
	}
	return freed
}

// atlas_mark_full_flush is §5.3.4's protocol hook: the renderer has already
// flushed recorded primitives, and the atlas may now recycle rows that this
// frame has not touched.
// atlas_flush_reencode evicts shelves not used by the current frame and
// compacts the survivors to the slice top (§5.3.4). Entries whose glyph no
// longer sits under a live shelf are deleted — a stale entry would serve a
// dangling UV and corrupt the frame. Returns how many entries were evicted.
atlas_flush_reencode :: proc(a: ^Atlas) -> int {
	for i in 0 ..< ATLAS_SLICES {
		s := &a.slices[i]
		kept := 0
		new_y: u16 = 0
		for k in 0 ..< s.shelf_count {
			sh := s.shelves[k]
			if sh.last_used_frame >= a.frame {
				sh.y = new_y
				new_y = u16(int(new_y) + int(sh.height))
				s.shelves[kept] = sh
				kept += 1
			}
		}
		s.shelf_count = kept
		s.next_y = new_y
		s.full = false
	}
	// Collect then delete: mutating a map while iterating it is not allowed.
	dead_keys := make([dynamic]Glyph_Key, 0, 64, context.temp_allocator)
	for k, e in a.entries {
		live := false
		s := &a.slices[e.slice]
		for i in 0 ..< s.shelf_count {
			sh := &s.shelves[i]
			if int(e.y) >= int(sh.y) && int(e.y) < int(sh.y) + int(sh.height) {
				live = true
				break
			}
		}
		if !live {
			append(&dead_keys, k)
		}
	}
	for k in dead_keys {
		delete_key(&a.entries, k)
	}
	evicted := len(dead_keys)
	delete(dead_keys)
	a.generation += 1
	return evicted
}

// atlas_entry_count exposes the live glyph count (diagnostics for §8 Gate 3.3).
atlas_entry_count :: proc(a: ^Atlas) -> int {
	return len(a.entries)
}

// atlas_flush_reencode_force drops EVERYTHING, including this frame's glyphs.
// Safe only from the retry path of §5.3.4, after the already-recorded
// primitives were submitted (the immediate-context ordering means those draws
// consumed the texture as it was); the re-rasterize then rebuilds from scratch.
atlas_flush_reencode_force :: proc(a: ^Atlas) -> int {
	n := len(a.entries)
	clear(&a.entries)
	for i in 0 ..< ATLAS_SLICES {
		a.slices[i] = {}
	}
	a.generation += 1
	return n
}
