package odui_core

import "core:mem"

// §2.6 Box_Cache_Table: power-of-two open addressing with tombstones, swept
// incrementally outside the frame (never a full-table scan).

CACHE_DEFAULT_CAP :: 1024
STALE_FRAMES :: 300

cache_init :: proc(t: ^Box_Cache_Table, capacity: int, allocator := context.allocator) {
	cap_pow2 := 1
	for cap_pow2 < capacity {
		cap_pow2 <<= 1
	}
	t.allocator = allocator
	t.keys = make([]u64, cap_pow2, allocator)
	t.entries = make([]^Cached_Box_State, cap_pow2, allocator)
	t.mask = u64(cap_pow2 - 1)
	t.live = 0
	t.tombstones = 0
	t.sweep_cursor = 0
}

cache_destroy :: proc(t: ^Box_Cache_Table) {
	alloc := t.allocator.procedure != nil ? t.allocator : context.allocator
	for e in t.entries {
		if e != nil {
			free(e, alloc)
		}
	}
	delete(t.keys, alloc)
	delete(t.entries, alloc)
	t^ = {}
}

@(private)
cache_probe :: proc(t: ^Box_Cache_Table, key: Box_ID) -> (index: int, found: bool) {
	if len(t.keys) == 0 {
		return 0, false
	}
	k := u64(key)
	i := int(k & t.mask)
	for _ in 0 ..< len(t.keys) {
		slot := t.keys[i]
		if slot == k {
			return i, true
		}
		if slot == 0 {
			return i, false
		}
		i = (i + 1) & int(t.mask)
	}
	return 0, false
}

// cache_get returns the state for `id`, creating a fresh entry when absent.
// id must be >= 3 (contract D).
cache_get :: proc(t: ^Box_Cache_Table, id: Box_ID, frame: u64) -> ^Cached_Box_State {
	i, found := cache_probe(t, id)
	if found {
		e := t.entries[i]
		e.last_frame = frame
		return e
	}
	if !found && (u64(t.live) + u64(t.tombstones) + 1) * 10 > u64(len(t.keys)) * 7 {
		cache_rehash(t)
		i, _ = cache_probe(t, id)
	}
	// Reuse the first tombstone on the probe path if there is one, else the
	// empty slot the probe stopped at.
	// The slot's entry allocation is reset in place. No live pointer to a
	// tombstoned entry can exist (tombstoned entries are >300 frames stale
	// and unfindable), so resetting cannot alias a live Box.state.
	e := t.entries[i]
	if e == nil {
		e = new(Cached_Box_State, t.allocator.procedure != nil ? t.allocator : context.allocator)
		t.entries[i] = e
	}
	if t.keys[i] == 1 {
		t.tombstones -= 1
	}
	t.keys[i] = u64(id)
	e^ = Cached_Box_State{key = id, last_frame = frame}
	t.live += 1
	return e
}

// cache_mark_tombstones sweeps `count` slots from the rolling cursor (§2.6).
// Returns the number of entries retired this call.
cache_sweep :: proc(t: ^Box_Cache_Table, frame: u64, count: int) -> int {
	if len(t.entries) == 0 {
		return 0
	}
	retired := 0
	for _ in 0 ..< count {
		i := t.sweep_cursor
		k := t.keys[i]
		if k >= 3 {
			e := t.entries[i]
			if frame > e.last_frame && frame - e.last_frame > STALE_FRAMES {
				t.keys[i] = 1
				e.key = 1
				e.last_frame = 0
				t.live -= 1
				t.tombstones += 1
				retired += 1
			}
		}
		t.sweep_cursor = (t.sweep_cursor + 1) & int(t.mask)
	}
	return retired
}

// cache_needs_rehash reports whether live+tombstones crossed 70% of capacity.
cache_needs_rehash :: proc(t: ^Box_Cache_Table) -> bool {
	total := u64(t.live) + u64(t.tombstones)
	return total * 10 > u64(len(t.keys)) * 7
}

// cache_rehash drops tombstones and grows capacity when live entries exceed 50%.
cache_rehash :: proc(t: ^Box_Cache_Table) {
	old_keys := t.keys
	old_entries := t.entries
	live := t.live
	alloc := t.allocator.procedure != nil ? t.allocator : context.allocator
	new_cap := len(old_keys)
	if new_cap == 0 {
		new_cap = CACHE_DEFAULT_CAP
	} else if u64(live) * 10 > u64(new_cap) * 5 {
		new_cap *= 2
	}
	t.keys = make([]u64, new_cap, alloc)
	t.entries = make([]^Cached_Box_State, new_cap, alloc)
	t.mask = u64(len(t.keys) - 1)
	t.live = 0
	t.tombstones = 0
	t.sweep_cursor = 0
	for i in 0 ..< len(old_keys) {
		if old_keys[i] >= 3 {
			e := old_entries[i]
			j, _ := cache_probe(t, e.key)
			t.keys[j] = old_keys[i]
			t.entries[j] = e
			t.live += 1
		}
	}
	// Safe to free the old slot arrays immediately: user pointers address
	// the entry objects (Box.state, widget locals), never the slots.
	assert(t.live == live, "rehash lost entries")
	delete(old_keys, alloc)
	delete(old_entries, alloc)
}
