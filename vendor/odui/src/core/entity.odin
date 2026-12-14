package odui_core

import "core:mem"
import "core:mem/virtual"

// §2.3 type-erased generational entity pool with §2.4 O(K) incremental
// unsubscribe. Slot payloads live in per-type virtual arenas, so a slot's base
// address never moves even as the bucket grows.

entity_registry_init :: proc(er: ^Entity_Registry, allocator: mem.Allocator) {
	er.buckets = make(map[typeid]^Type_Bucket, allocator)
}

entity_registry_destroy :: proc(er: ^Entity_Registry) {
	for _, b in er.buckets {
		virtual.arena_destroy(&b.arena)
		free(b)
	}
	delete(er.buckets)
	er.buckets = nil
}

@(private)
entity_bucket :: proc(er: ^Entity_Registry, $T: typeid) -> ^Type_Bucket {
	if b, ok := er.buckets[T]; ok {
		return b
	}
	// §2.3: free-list links live in the payload's first 4 bytes.
	assert(size_of(T) >= 4, "entity payload must be at least 4 bytes for the free list")
	b := new(Type_Bucket)
	b.elem_type = T
	b.payload_off = mem.align_forward_int(size_of(Slot_Header), align_of(T))
	b.slot_stride = mem.align_forward_int(size_of(Slot_Header) + size_of(T), align_of(T))
	// §2.3: slot base addresses must never move, so the bucket uses a static
	// (single-block) arena. Reservation is address space only; commits grow on
	// demand up to the reserve.
	err := virtual.arena_init_static(&b.arena, 1 * mem.Gigabyte, 4 * mem.Megabyte)
	assert(err == nil, "entity bucket arena init failed")
	when !#config(ODUI_ARENA_BLOCK_USED, false) {
		b.arena.flags += {.Single_Thread}
	}
	b.slot_count = 0
	b.free_head = SLOT_NIL
	er.buckets[T] = b
	return b
}

SLOT_NIL :: 0xFFFF_FFFF

// entity_grow appends one slot to the bucket, growing the arena in place.
@(private)
entity_grow :: proc(b: ^Type_Bucket) -> (index: u32) {
	index = b.slot_count
	base, err := virtual.arena_alloc(&b.arena, uint(b.slot_stride), uint(align_of(Slot_Header)))
	assert(err == nil, "entity bucket arena exhausted")
	mem.zero_slice(base)
	b.slot_count += 1
	return
}

entity_slot :: #force_inline proc(b: ^Type_Bucket, index: u32) -> (hdr: ^Slot_Header, payload: rawptr) {
	block := b.arena.curr_block
	assert(block != nil && block.prev == nil, "entity bucket must be a single arena block")
	off := int(index) * b.slot_stride
	hdr = (^Slot_Header)(&block.base[off])
	payload = rawptr(&block.base[off + b.payload_off])
	return
}

// entity_create allocates a slot of type T and returns its generational handle.
entity_create :: proc(er: ^Entity_Registry, $T: typeid, value: T) -> Handle(T) {
	b := entity_bucket(er, T)
	index: u32
	if b.free_head != SLOT_NIL {
		index = b.free_head
		hdr, payload := entity_slot(b, index)
		b.free_head = (^u32)(payload)^
		hdr.alive = true
		hdr.observers_mask = 0
		(^T)(payload)^ = value
		return Handle(T){index = index, generation = hdr.generation}
	}
	index = entity_grow(b)
	hdr, payload := entity_slot(b, index)
	hdr.generation = 1
	hdr.alive = true
	hdr.observers_mask = 0
	(^T)(payload)^ = value
	return Handle(T){index = index, generation = 1}
}

// entity_get validates generation and liveness; returns nil when stale.
entity_get :: proc(er: ^Entity_Registry, h: Handle($T)) -> ^T {
	b, ok := er.buckets[T]
	if !ok || int(h.index) >= int(b.slot_count) {
		return nil
	}
	hdr, payload := entity_slot(b, h.index)
	if !hdr.alive || hdr.generation != h.generation {
		return nil
	}
	return (^T)(payload)
}

// entity_destroy frees the slot, bumps the generation, and marks all observers
// dirty so every window drops its cached view (§2.4).
entity_destroy :: proc(app: ^App, h: Handle($T)) -> bool {
	b, ok := app.entities.buckets[T]
	if !ok || int(h.index) >= int(b.slot_count) {
		return false
	}
	hdr, payload := entity_slot(b, h.index)
	if !hdr.alive || hdr.generation != h.generation {
		return false
	}
	hdr.alive = false
	hdr.generation += 1
	if hdr.generation == 0 {
		hdr.generation = 1
	}
	app.dirty_win_mask |= hdr.observers_mask
	hdr.observers_mask = 0
	(^u32)(payload)^ = b.free_head
	b.free_head = h.index
	return true
}

// odui.read returns the entity payload and records the window observation for
// O(K) unsubscribe next frame (§2.4). Call from build only.
entity_read :: proc(cx: ^Context, h: Handle($T)) -> ^T {
	p := entity_get(&cx.app.entities, h)
	if p == nil {
		return nil
	}
	win := cx.win
	b := cx.app.entities.buckets[T]
	hdr, _ := entity_slot(b, h.index)
	win_bit := u64(1) << uint(win.win_idx)
	if hdr.observers_mask & win_bit == 0 {
		hdr.observers_mask |= win_bit
		if len(win.observed_slots) == cap(win.observed_slots) {
			// §2.4: never drop the observation — that would leak the bit set
			// above (the window would wake forever). Overflow goes to a dynamic
			// list merged at frame end, which also triggers the growth path.
			win.need_grow_obs_list = true
			append(&win.obs_overflow, hdr)
		} else {
			append(&win.observed_slots, hdr)
		}
	}
	return p
}

// entity_update marks every observing window dirty and returns whether any
// window needs a repaint.
entity_update :: proc(app: ^App, h: Handle($T)) -> bool {
	b, ok := app.entities.buckets[T]
	if !ok || int(h.index) >= int(b.slot_count) {
		return false
	}
	hdr, _ := entity_slot(b, h.index)
	if !hdr.alive || hdr.generation != h.generation {
		return false
	}
	mask := hdr.observers_mask
	app.dirty_win_mask |= mask
	return mask != 0
}

// window_unobserve_all performs the frame-start precise clear: only the K slots
// this window actually read last frame (§2.4 step 1).
window_unobserve_all :: proc(win: ^Window) {
	win_bit := u64(1) << uint(win.win_idx)
	for hdr in win.observed_slots {
		hdr.observers_mask &~= win_bit
	}
	for hdr in win.obs_overflow {
		hdr.observers_mask &~= win_bit
	}
	clear(&win.observed_slots)
	clear(&win.obs_overflow)
}
