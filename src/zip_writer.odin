package nautilus

// A minimal ZIP writer: stored and deflated entries, UTF-8 names, data
// descriptors left out (sizes are known before the header is written), one
// central directory at the end.
//
// Why hand-rolled: `core:compress` ships inflate/deflate but no archive
// layer, and the export needs exactly three things — write a local header,
// stream bytes, patch the central directory. A dependency would buy ZIP64,
// encryption and zip-slip handling the exporter has no use for.
//
// Layout per entry:
//   local header (30 + name) | payload | ...
// then one central directory record per entry (46 + name), then the EOCD.

import "core:compress/deflate"
import "core:hash"
import "core:io"
import "core:os"

ZIP_LOCAL_SIG   :: u32(0x04034b50)
ZIP_CENTRAL_SIG :: u32(0x02014b50)
ZIP_EOCD_SIG    :: u32(0x06054b50)
ZIP_VERSION     :: u16(20) // 2.0: deflate is understood by every unzipper
ZIP_UTF8_FLAG   :: u16(0x0800)
ZIP_METHOD_STORE    :: u16(0)
ZIP_METHOD_DEFLATE  :: u16(8)
// Deflate inflates input by at most ~0.03% in the worst case; below this
// threshold the compressed copy is not worth the CPU or the header bits.
ZIP_DEFLATE_MIN :: int(64)

Zip_Central :: struct {
	name:        string, // owned
	crc:         u32,
	comp_size:   u32,
	uncomp_size: u32,
	method:      u16,
	offset:      u32,
}

Zip_File :: struct {
	file:    ^os.File,
	offset:  u32,
	entries: [dynamic]Zip_Central,
	closed:  bool,
}

@(private)
zip_le16 :: proc(b: []u8, at: int, v: u16) {
	b[at] = u8(v & 0xFF)
	b[at + 1] = u8(v >> 8)
}

@(private)
zip_le32 :: proc(b: []u8, at: int, v: u32) {
	b[at] = u8(v & 0xFF)
	b[at + 1] = u8((v >> 8) & 0xFF)
	b[at + 2] = u8((v >> 16) & 0xFF)
	b[at + 3] = u8(v >> 24)
}

// zip_file_create truncates `path` and opens it for writing.
zip_file_create :: proc(path: string) -> (z: Zip_File, err: os.Error) {
	f, oerr := os.open(path, {.Write, .Create, .Trunc})
	if oerr != nil do return {}, oerr
	z.file = f
	z.entries = make([dynamic]Zip_Central, 0, 32)
	return z, nil
}

// zip_file_add appends one entry. `name` uses forward slashes; the caller
// supplies directory prefixes itself ("series-3/IM1.dcm") because an archive
// needs no explicit directory records when the reader derives them.
zip_file_add :: proc(z: ^Zip_File, name: string, data: []u8) -> os.Error {
	if z.closed do return .Invalid_File

	payload := data
	method := ZIP_METHOD_STORE
	owned: [dynamic]u8
	defer if owned != nil do delete(owned)

	if len(data) >= ZIP_DEFLATE_MIN {
		dyn := make([dynamic]u8, 0, deflate.compress_raw_bound(len(data)))
		if deflate.compress_raw(&dyn, data) == nil && len(dyn) < len(data) {
			owned = dyn
			payload = dyn[:]
			method = ZIP_METHOD_DEFLATE
		} else {
			delete(dyn)
		}
	}

	crc := hash.crc32(data)

	head := make([]u8, 30 + len(name))
	defer delete(head)
	zip_le32(head, 0, ZIP_LOCAL_SIG)
	zip_le16(head, 4, ZIP_VERSION)
	zip_le16(head, 6, ZIP_UTF8_FLAG)
	zip_le16(head, 8, method)
	// Mod time/date stay zero: the export is one operation, and a fixed
	// stamp keeps two exports of the same study byte-identical.
	zip_le32(head, 14, crc)
	zip_le32(head, 18, u32(len(payload)))
	zip_le32(head, 22, u32(len(data)))
	zip_le16(head, 26, u16(len(name)))
	copy(head[30:], name)

	if werr := zip_write(z, head); werr != nil do return werr
	if werr := zip_write(z, payload); werr != nil do return werr

	append(&z.entries, Zip_Central{
		name = name, // borrowed; the caller keeps the name alive until close
		crc = crc,
		comp_size = u32(len(payload)),
		uncomp_size = u32(len(data)),
		method = method,
		offset = z.offset - u32(len(head) + len(payload)),
	})
	return nil
}

@(private)
zip_write :: proc(z: ^Zip_File, data: []u8) -> os.Error {
	if len(data) == 0 do return nil
	n, err := os.write(z.file, data)
	if err != nil do return err
	if n != len(data) do return io.Error.Short_Write
	z.offset += u32(n)
	return nil
}

// zip_file_close writes the central directory and the end record, then
// closes the handle. Calling it twice is harmless.
zip_file_close :: proc(z: ^Zip_File) -> os.Error {
	if z.closed do return nil
	z.closed = true

	start := z.offset
	for e in z.entries {
		rec := make([]u8, 46 + len(e.name))
		defer delete(rec)
		zip_le32(rec, 0, ZIP_CENTRAL_SIG)
		zip_le16(rec, 4, ZIP_VERSION) // version made by
		zip_le16(rec, 6, ZIP_VERSION) // version needed
		zip_le16(rec, 8, ZIP_UTF8_FLAG)
		zip_le16(rec, 10, e.method)
		zip_le32(rec, 16, e.crc)
		zip_le32(rec, 20, e.comp_size)
		zip_le32(rec, 24, e.uncomp_size)
		zip_le16(rec, 28, u16(len(e.name)))
		zip_le32(rec, 42, e.offset)
		copy(rec[46:], e.name)
		if err := zip_write(z, rec); err != nil do return err
	}

	end := make([]u8, 22)
	defer delete(end)
	zip_le32(end, 0, ZIP_EOCD_SIG)
	zip_le16(end, 8, u16(len(z.entries)))
	zip_le16(end, 10, u16(len(z.entries)))
	zip_le32(end, 12, z.offset - start)
	zip_le32(end, 16, start)
	if err := zip_write(z, end); err != nil do return err

	delete(z.entries)
	z.entries = nil
	return os.close(z.file)
}
