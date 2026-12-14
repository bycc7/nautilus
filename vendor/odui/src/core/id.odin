package odui_core

import "core:hash"
import "core:mem"
import "core:strings"

import odui_base "odui:base"

// §2.2 ID generation: contracts A (loc forwarding), B (seed stack), C (salt
// rules), D (frozen hash), E (occurrence disambiguation).

// id_occurrence_next returns how many times `base` already appeared this frame
// and increments it (§2.2 contract E). Bounded linear probe, zero allocation.
id_occurrence_next :: #force_inline proc(cx: ^Context, base: u64) -> u32 {
	t := &cx.id_occ
	if len(t.keys) == 0 {
		cx.id_occ_overflow += 1
		return 0
	}
	k := max(base, 1) // 0 = empty slot
	mask := u64(len(t.keys) - 1)
	i := k & mask
	for _ in 0 ..< 32 {
		if t.keys[i] == 0 {
			t.keys[i] = k
			t.counts[i] = 1
			return 0
		}
		if t.keys[i] == k {
			n := t.counts[i]
			t.counts[i] = n + 1
			return n
		}
		i = (i + 1) & mask
	}
	cx.id_occ_overflow += 1
	return 0
}

// gen_box_id_checked is the real implementation; it reports whether the base
// hash repeated within this parent (a duplicate-salt bug in debug, contract C).
gen_box_id_checked :: #force_inline proc(
	cx: ^Context,
	label: string = "",
	salt: uintptr = 0,
	loc := #caller_location,
) -> (id: Box_ID, duplicate_salt: bool) {
	seed := cx.id_seed_stack[cx.parent_depth]
	file_ptr := u64(uintptr(raw_data(loc.file_path)))
	line_col := (u64(u32(loc.line)) << 32) | u64(u32(loc.column))

	h: u64
	memo := &cx.id_memo
	// Memo hit: identical (seed, loc, salt, label bytes) -> identical base hash.
	// Byte-exact comparison, so this never changes what the frozen hash yields.
	usable := len(label) <= ID_MEMO_LABEL_CAP
	if usable && memo.valid && memo.seed == seed && memo.file_ptr == file_ptr &&
	   memo.line_col == line_col && memo.salt == salt && memo.label_len == len(label) &&
	   (len(label) == 0 || mem.compare(memo.label[:len(label)], transmute([]u8)label) == 0) {
		h = memo.base
	} else {
		h = odui_base.hash_mix64(seed ~ file_ptr)
		h = odui_base.hash_mix64(h ~ line_col)
		if salt != 0 {
			h = odui_base.hash_mix64(h ~ u64(salt))
		} else if len(label) > 0 {
			h = odui_base.hash_mix64(hash.fnv64a(transmute([]u8)label, h))
		}
		if usable {
			memo.valid = true
			memo.seed = seed
			memo.file_ptr = file_ptr
			memo.line_col = line_col
			memo.salt = salt
			memo.label_len = len(label)
			if len(label) > 0 {
				copy(memo.label[:], transmute([]u8)label)
			}
			memo.base = h
		}
	}
	n := id_occurrence_next(cx, h)
	if n > 0 {
		duplicate_salt = salt != 0
		h = odui_base.hash_mix64(h ~ (u64(n) * 0xD6E8FEB86659FD93))
	}
	if h < 3 {
		h += 3
	}
	return Box_ID(h), duplicate_salt
}

gen_box_id :: #force_inline proc(
	cx: ^Context,
	label: string = "",
	salt: uintptr = 0,
	loc := #caller_location,
) -> Box_ID {
	id, duplicate_salt := gen_box_id_checked(cx, label, salt, loc)
	when ODIN_DEBUG {
		assert(!duplicate_salt, "duplicate salt within the same parent", loc)
	}
	return id
}

// id_occ_capacity returns the next power of two >= max(4096, prev_peak*2).
id_occ_capacity :: proc(prev_box_peak: int) -> int {
	want := max(4096, prev_box_peak * 2)
	n := 1
	for n < want {
		n <<= 1
	}
	return n
}

// test_id_occ builds an occurrence table for tests and embedders that drive the
// build API outside render_window_frame. Two parallel arrays, as in the frame
// driver (§2.2 contract E).
test_id_occ :: proc(cap: int) -> Id_Occ_Table {
	keys := make([]u64, cap)
	counts := make([]u32, cap)
	return Id_Occ_Table{keys = keys, counts = counts}
}
