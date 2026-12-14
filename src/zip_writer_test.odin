package nautilus

// The export ships a study as one .zip, so the writer is proven by reading
// its own output back: parse the central directory, then inflate each entry
// and compare bytes. A CRC/size/offset mistake survives a "file exists"
// check and dies here.

import "core:compress/deflate"
import "core:hash"
import "core:os"
import "core:strings"
import "core:testing"

Zip_Test_Entry :: struct {
	name:   string,
	data:   []u8,
	method: u16,
	crc:    u32,
}

@(private)
zt_u16 :: proc(b: []u8, at: int) -> u16 {
	return u16(b[at]) | u16(b[at + 1]) << 8
}

@(private)
zt_u32 :: proc(b: []u8, at: int) -> u32 {
	return u32(b[at]) | u32(b[at + 1]) << 8 | u32(b[at + 2]) << 16 | u32(b[at + 3]) << 24
}

// zip_test_read decodes a whole archive: EOCD -> central directory -> local
// headers -> entry bytes.
zip_test_read :: proc(zip: []u8, allocator := context.allocator) -> ([]Zip_Test_Entry, bool) {
	if len(zip) < 22 do return nil, false

	eocd := -1
	for i := len(zip) - 22; i >= 0; i -= 1 {
		if zt_u32(zip, i) == 0x06054b50 {
			eocd = i
			break
		}
	}
	if eocd < 0 do return nil, false

	count := int(zt_u16(zip, eocd + 10))
	at := int(zt_u32(zip, eocd + 16))

	out := make([dynamic]Zip_Test_Entry, 0, count, allocator)
	for _ in 0 ..< count {
		if zt_u32(zip, at) != 0x02014b50 do return nil, false
		method := zt_u16(zip, at + 10)
		crc := zt_u32(zip, at + 16)
		comp_size := int(zt_u32(zip, at + 20))
		uncomp_size := int(zt_u32(zip, at + 24))
		name_len := int(zt_u16(zip, at + 28))
		extra_len := int(zt_u16(zip, at + 30))
		comment_len := int(zt_u16(zip, at + 32))
		local := int(zt_u32(zip, at + 42))
		name := string(zip[at + 46:at + 46 + name_len])
		at += 46 + name_len + extra_len + comment_len

		if zt_u32(zip, local) != 0x04034b50 do return nil, false
		lname_len := int(zt_u16(zip, local + 26))
		lextra_len := int(zt_u16(zip, local + 28))
		body := zip[local + 30 + lname_len + lextra_len:]
		body = body[:comp_size]

		data: []u8
		if method == 0 {
			data = make([]u8, len(body), allocator)
			copy(data, body)
		} else {
			dyn := make([dynamic]u8, 0, uncomp_size, allocator)
			if deflate.decompress_raw(&dyn, body, uncomp_size, allocator = allocator) != nil {
				return nil, false
			}
			data = dyn[:]
		}
		if len(data) != uncomp_size do return nil, false
		if hash.crc32(data) != crc do return nil, false

		append(&out, Zip_Test_Entry{name = name, data = data, method = method, crc = crc})
	}
	return out[:], true
}

@(test)
zip_round_trips_entry_bytes :: proc(t: ^testing.T) {
	path := "zip_test_roundtrip.zip"
	defer os.remove(path)

	z, err := zip_file_create(path)
	testing.expectf(t, err == nil, "create: %v", err)
	if err != nil do return

	// One entry compresses well, one is incompressible (random-looking), so
	// both storage paths run.
	text := transmute([]u8)strings.repeat("A", 4096)
	// Incompressible on purpose: xorshift64 output has no repeated
	// structure for deflate to exploit, so the writer must store it. (A
	// hand-made "random" ramp or crc chain collapses to a handful of byte
	// values and compresses anyway.)
	noise := make([]u8, 512)
	state := u64(0x2545F4914F6CDD1D)
	for i in 0 ..< len(noise) {
		state ~= state << 13
		state ~= state >> 7
		state ~= state << 17
		noise[i] = u8(state >> 32)
	}

	testing.expect(t, zip_file_add(&z, "series1/I1.dcm", text) == nil)
	testing.expect(t, zip_file_add(&z, "series1/I2.dcm", noise) == nil)
	testing.expect(t, zip_file_close(&z) == nil)

	raw, rerr := os.read_entire_file(path, context.allocator)
	testing.expectf(t, rerr == nil, "read back: %v", rerr)
	defer delete(raw)

	entries, ok := zip_test_read(raw)
	testing.expectf(t, ok, "the archive must parse")
	if !ok do return
	defer {
		for e in entries do delete(e.data)
		delete(entries)
	}

	testing.expect_value(t, len(entries), 2)
	testing.expect_value(t, entries[0].name, "series1/I1.dcm")
	testing.expect_value(t, len(entries[0].data), len(text))
	testing.expect_value(t, string(entries[0].data), string(text))
	testing.expect_value(t, entries[1].name, "series1/I2.dcm")
	testing.expect_value(t, string(entries[1].data), string(noise))

	// Deflate must be used where it pays and skipped where it doesn't:
	// storing 4 KiB of 'A' costs bandwidth for nothing.
	testing.expect_value(t, entries[0].method, u16(8))
	testing.expect_value(t, entries[1].method, u16(0))
}

@(test)
zip_marks_utf8_names :: proc(t: ^testing.T) {
	// Series descriptions are Chinese; a CP437 archive mangles them into
	// unreadable names on macOS and half the Windows unzippers.
	path := "zip_test_utf8.zip"
	defer os.remove(path)

	z, err := zip_file_create(path)
	testing.expectf(t, err == nil, "create: %v", err)
	if err != nil do return

	name := "序列-3/IM 0001.dcm"
	testing.expect(t, zip_file_add(&z, name, []u8{'x'}) == nil)
	testing.expect(t, zip_file_close(&z) == nil)

	raw, rerr := os.read_entire_file(path, context.allocator)
	testing.expectf(t, rerr == nil, "read back: %v", rerr)
	defer delete(raw)

	// General-purpose bit 11 is the UTF-8 flag; it lives in the local header.
	testing.expect_value(t, zt_u32(raw, 0), u32(0x04034b50))
	testing.expectf(t, zt_u16(raw, 6) & 0x0800 != 0, "the UTF-8 flag must be set")

	entries, ok := zip_test_read(raw)
	testing.expectf(t, ok, "the archive must parse")
	if !ok do return
	defer {
		for e in entries do delete(e.data)
		delete(entries)
	}
	testing.expect_value(t, entries[0].name, name)
}

@(test)
zip_empty_archive_is_valid :: proc(t: ^testing.T) {
	// A study whose every download failed still has to produce a readable
	// archive with studyIndex.json in it, not a truncated file.
	path := "zip_test_empty.zip"
	defer os.remove(path)

	z, err := zip_file_create(path)
	testing.expectf(t, err == nil, "create: %v", err)
	if err != nil do return
	empty_json := []u8{'{', '}'}
	testing.expect(t, zip_file_add(&z, "studyIndex.json", empty_json) == nil)
	testing.expect(t, zip_file_close(&z) == nil)

	raw, rerr := os.read_entire_file(path, context.allocator)
	testing.expectf(t, rerr == nil, "read back: %v", rerr)
	defer delete(raw)

	entries, ok := zip_test_read(raw)
	testing.expectf(t, ok, "the archive must parse")
	if !ok do return
	defer {
		for e in entries do delete(e.data)
		delete(entries)
	}
	testing.expect_value(t, len(entries), 1)
	testing.expect_value(t, string(entries[0].data), "{}")
}
