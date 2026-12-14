package odui_base

import "core:hash"
import "core:mem"
import "core:mem/virtual"

// §2.2 contract D: splitmix64 finalizer. FROZEN — replacing it invalidates the
// golden ID tests and golden image baselines.
hash_mix64 :: #force_inline proc(x: u64) -> u64 {
	y := x + 0x9E3779B97F4A7C15
	y = (y ~ (y >> 30)) * 0xBF58476D1CE4E5B9
	y = (y ~ (y >> 27)) * 0x94D049BB133111EB
	return y ~ (y >> 31)
}

// fnv64a over a byte slice with an explicit seed, used for label hashing in
// gen_box_id. Wraps core:hash so callers do not depend on its exact signature.
fnv64a_seeded :: #force_inline proc(data: []byte, seed: u64) -> u64 {
	return hash.fnv64a(data, seed)
}

// §2.5: quantizing DIP -> physical conversion for domains that must stay
// integral (font sizes, scrollbar metrics, scroll/grid step math, and the OS
// rect publishing in quant_rect). Box layout lengths do not round here: they
// use dip_to_px_frac and keep their fraction all the way to the raster.
dip_to_px :: #force_inline proc(dip: f32, dpi_scale: f32) -> f32 {
	v := dip * dpi_scale
	if v >= 0 {
		return f32(i32(v + 0.5))
	}
	return f32(i32(v - 0.5))
}

// §2.5 (rev): DIP -> physical px by pure scaling; the fraction survives.
// push_box converts fixed sizes, min and max with this, so a 38.6 DIP toolbar
// measures 38.6 through all four passes and the GPU blends that edge exactly
// where the reference does. Integer DIPs still produce integer px.
dip_to_px_frac :: #force_inline proc(dip: f32, dpi_scale: f32) -> f32 {
	return dip * dpi_scale
}

// Quantizes a (x0, y0, x1, y1) rect at one DPI scale and guarantees integer
// edges. x1/y1 are clamped to be >= x0/y0 so degenerate boxes never invert.
quant_rect :: #force_inline proc(r: [4]f32, dpi_scale: f32) -> [4]f32 {
	out: [4]f32
	out[0] = dip_to_px(r[0], dpi_scale)
	out[1] = dip_to_px(r[1], dpi_scale)
	out[2] = max(dip_to_px(r[2], dpi_scale), out[0])
	out[3] = max(dip_to_px(r[3], dpi_scale), out[1])
	return out
}

// ---------------------------------------------------------------------------
// §2.1 frame arena guard: temp scope + debug poisoning + pre-touch commit.
// ---------------------------------------------------------------------------

FRAME_POISON :: u8(0xCD)

// Frame_Guard carries the debug poison bookkeeping for one arena. It is
// separate from the arena so a Window can hold a plain virtual.Arena (§2.3)
// while still getting poisoning in debug builds.
Frame_Guard :: struct {
	poison:   bool, // debug: fill [0, used) with 0xCD after the frame ends
	poisoned: uint, // bytes currently poisoned (re-zeroed by the next begin)
	peak:     uint, // high-water mark of used bytes across frames
}

Frame_Arena :: struct {
	arena: virtual.Arena,
	guard: Frame_Guard,
}

arena_set_single_thread :: proc(a: ^virtual.Arena) {
	when !#config(ODUI_ARENA_BLOCK_USED, false) {
		a.flags += {.Single_Thread}
	}
}

frame_arena_init :: proc(fa: ^Frame_Arena, reserve: uint, commit: uint) -> mem.Allocator_Error {
	fa.guard.poison = ODIN_DEBUG
	err := virtual.arena_init_static(&fa.arena, reserve, commit)
	if err == nil {
		arena_set_single_thread(&fa.arena)
	}
	return err
}

frame_arena_destroy :: proc(fa: ^Frame_Arena) {
	virtual.arena_destroy(&fa.arena)
	fa^ = {}
}

// frame_begin starts a frame (or a nested rebuild scope). It re-zeros the
// poison left by the previous frame_end so the arena's "free space is zero"
// invariant holds before any user allocation.
guard_begin :: proc(a: ^virtual.Arena, g: ^Frame_Guard) -> virtual.Arena_Temp {
	block := a.curr_block
	if g.poisoned > 0 && block != nil {
		mem.zero_slice(block.base[:min(g.poisoned, block.committed)])
		g.poisoned = 0
	}
	return virtual.arena_temp_begin(a)
}

frame_begin :: proc(fa: ^Frame_Arena) -> virtual.Arena_Temp {
	return guard_begin(&fa.arena, &fa.guard)
}

// frame_used returns the live used byte count (§2.1.2). The two nightlies in
// play disagree about where that number lives: on `dev-2026-11-nightly:9a69916`
// (the mac port's pinned toolchain) `curr_block.used` is live and
// `virtual.arena_total_used` does not exist, while on
// `dev-2026-11-nightly:dfa934c` (the Windows workstation) the block fields are
// only refreshed when a block changes (`total_used` reads 0 mid-frame) and
// `arena_total_used` is the live value. The live counter is therefore the
// default; the mac toolchain opts into the block walk with
// `-define:ODUI_ARENA_BLOCK_USED=true`, which scripts/verify forwards to every
// subprocess it spawns.
arena_frame_used :: proc(a: ^virtual.Arena) -> uint {
	when #config(ODUI_ARENA_BLOCK_USED, false) {
		used: uint = 0
		for b := a.curr_block; b != nil; b = b.prev {
			used += b.used
		}
		return used
	} else {
		return virtual.arena_total_used(a)
	}
}

frame_used :: proc(fa: ^Frame_Arena) -> uint {
	return arena_frame_used(&fa.arena)
}

// frame_end rewinds to the scope and applies debug poisoning over the range
// the frame actually used (§2.1.2).
guard_end :: proc(a: ^virtual.Arena, g: ^Frame_Guard, scope: virtual.Arena_Temp) {
	used := arena_frame_used(a)
	if used > g.peak {
		g.peak = used
	}
	virtual.arena_temp_end(scope)
	block := a.curr_block
	if g.poison && block != nil && used > 0 {
		mem.set(raw_data(block.base[:used]), FRAME_POISON, int(used))
		g.poisoned = used
	}
}

frame_end :: proc(fa: ^Frame_Arena, scope: virtual.Arena_Temp) {
	guard_end(&fa.arena, &fa.guard, scope)
}

// frame_pretouch forces the arena to commit at least `target` bytes outside the
// frame (§2.1.4). Must be called with no active temp scope.
arena_pretouch :: proc(a: ^virtual.Arena, target: uint) {
	if target == 0 {
		return
	}
	block := a.curr_block
	if block == nil || block.committed >= target {
		return
	}
	scope := virtual.arena_temp_begin(a)
	_, _ = virtual.arena_alloc(a, target, 16)
	virtual.arena_temp_end(scope)
}

frame_pretouch :: proc(fa: ^Frame_Arena, target: uint) {
	arena_pretouch(&fa.arena, target)
}
