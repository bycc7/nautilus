package odui_base

import "core:compress/deflate"
import "core:os"

// Minimal RGBA8 PNG writer shared by demo capture and the golden generator.
// No external dependency; zlib is produced by core:compress/deflate.
//
// The CRC is a running value: initialize to 0xFFFFFFFF, feed type then data,
// and apply the final xor once. Finalizing between the two feeds (an earlier
// bug) writes a CRC every external reader rejects.

write_png :: proc(path: string, rgba: []u8, width, height: int) -> os.Error {
	if width <= 0 || height <= 0 || len(rgba) < width * height * 4 {
		return os.General_Error.Invalid_File
	}

	out := make([dynamic]u8, 0, width * height)
	defer delete(out)
	append(&out, 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n')

	ihdr: [13]u8
	put_be32(ihdr[0:4], u32(width))
	put_be32(ihdr[4:8], u32(height))
	ihdr[8] = 8  // bit depth
	ihdr[9] = 6  // RGBA
	ihdr[10] = 0 // deflate
	ihdr[11] = 0 // filter
	ihdr[12] = 0 // no interlace
	write_chunk(&out, "IHDR", ihdr[:])

	// Raw scanlines with filter byte 0.
	raw := make([]u8, (width * 4 + 1) * height, context.temp_allocator)
	for y in 0 ..< height {
		row := y * (width * 4 + 1)
		raw[row] = 0
		copy(raw[row + 1:], rgba[y * width * 4:][:width * 4])
	}
	// PNG's IDAT payload is a zlib stream.
	compressed := make([dynamic]u8, 0, len(raw) / 2 + 64, context.temp_allocator)
	if zerr := deflate.compress_zlib_to_dynamic(&compressed, raw, .Default, {}, context.temp_allocator); zerr != nil {
		return os.General_Error.Invalid_File
	}
	write_chunk(&out, "IDAT", compressed[:])
	write_chunk(&out, "IEND", nil)

	return os.write_entire_file(path, out[:])
}

@(private)
write_chunk :: proc(out: ^[dynamic]u8, kind: string, data: []u8) {
	len_buf: [4]u8
	put_be32(len_buf[:], u32(len(data)))
	append(out, ..len_buf[:])
	append(out, ..transmute([]u8)kind)
	if len(data) > 0 {
		append(out, ..data)
	}
	crc := crc32_ieee_update(0xFFFF_FFFF, transmute([]u8)kind)
	if len(data) > 0 {
		crc = crc32_ieee_update(crc, data)
	}
	crc ~= 0xFFFF_FFFF
	crc_buf: [4]u8
	put_be32(crc_buf[:], crc)
	append(out, ..crc_buf[:])
}

@(private)
put_be32 :: proc(dst: []u8, v: u32) {
	dst[0] = u8(v >> 24)
	dst[1] = u8(v >> 16)
	dst[2] = u8(v >> 8)
	dst[3] = u8(v)
}

@(private)
crc_table: [256]u32
@(private)
crc_ready: bool

@(private)
crc32_ieee_update :: proc(crc: u32, data: []u8) -> u32 {
	if !crc_ready {
		for i in 0 ..< 256 {
			c: u32 = u32(i)
			for _ in 0 ..< 8 {
				c = (c & 1) != 0 ? 0xEDB88320 ~ (c >> 1) : c >> 1
			}
			crc_table[i] = c
		}
		crc_ready = true
	}
	c := crc
	for b in data {
		c = crc_table[(c ~ u32(b)) & 0xFF] ~ (c >> 8)
	}
	return c
}
