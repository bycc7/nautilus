package odui_base

import "core:strings"

// §7: self-written PE import-table reader (core:debug/pe does not expose
// DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT]). No dumpbin.exe dependency.

PE_WHITELIST :: []string{
	"kernel32.dll",
	"user32.dll",
	"d3d11.dll",
	"dxgi.dll",
	"dwmapi.dll",
	"imm32.dll",
	"advapi32.dll",
	// Ruling (Task 1): the Odin runtime itself links bcrypt.dll and ntdll.dll;
	// both are OS-shipped system DLLs, not third-party, and ntdll is mapped into
	// every Windows process regardless. §7's intent (no gdi32, no third-party,
	// no d3dcompiler_47) is preserved.
	"bcrypt.dll",
	"ntdll.dll",
	// Ruling (M14): the optional Windows native-text backend rasterizes glyphs
	// with DirectWrite (src/text/dwrite), the same system component Direct2D
	// draws text with. Only an artifact that imports that package links it, so
	// the default build's import set is unchanged.
	"dwrite.dll",
	// Ruling (merge 2026-12-07): the odui:app package links SHELL32 for the
	// OS bridges it now carries — tray notifications (Shell_NotifyIconW),
	// OS drag-out (shell data objects) and the file-dialog shell interfaces.
	// System-shipped, same class as dwrite.dll; every odui:app artifact
	// therefore imports it.
	"shell32.dll",
}

// pe_dll_whitelisted is case-insensitive and additionally accepts the
// api-ms-win-* API-set forwarders, which resolve to whitelisted DLLs.
pe_dll_whitelisted :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	lower := name
	buf: [64]u8
	if len(name) <= len(buf) {
		for i in 0 ..< len(name) {
			c := name[i]
			if c >= 'A' && c <= 'Z' {
				c += 'a' - 'A'
			}
			buf[i] = c
		}
		lower = string(buf[:len(name)])
	} else {
		// Fall back to a heap copy for absurdly long names; still bounded.
		s := strings.to_lower(name, context.temp_allocator)
		lower = s
	}
	if strings.has_prefix(lower, "api-ms-win-") {
		return true
	}
	for w in PE_WHITELIST {
		if lower == w {
			return true
		}
	}
	return false
}

// pe_imports_destroy frees the owned name copies.
pe_imports_destroy :: proc(names: []string) {
	for n in names {
		delete(n)
	}
	delete(names)
}

// pe_imports parses the static import directory and returns the imported DLL
// names. ok == false on any malformed input (never reads out of bounds).
pe_imports :: proc(data: []byte) -> (names: []string, ok: bool) {
	n := len(data)
	if n < 0x40 {
		return nil, false
	}
	rd_u16 :: proc(d: []byte, off: int) -> (u16, bool) {
		if off < 0 || off + 2 > len(d) {
			return 0, false
		}
		return u16(d[off]) | u16(d[off + 1]) << 8, true
	}
	rd_u32 :: proc(d: []byte, off: int) -> (u32, bool) {
		if off < 0 || off + 4 > len(d) {
			return 0, false
		}
		return u32(d[off]) | u32(d[off + 1]) << 8 | u32(d[off + 2]) << 16 | u32(d[off + 3]) << 24, true
	}

	magic, mok := rd_u16(data, 0)
	if !mok || magic != 0x5A4D { // "MZ"
		return nil, false
	}
	pe_off_v, pok := rd_u32(data, 0x3C)
	if !pok {
		return nil, false
	}
	pe_off := int(pe_off_v)
	sig, sok := rd_u32(data, pe_off)
	if !sok || sig != 0x0000_4550 { // "PE\0\0"
		return nil, false
	}

	coff := pe_off + 4
	_, cok := rd_u16(data, coff) // Machine
	if !cok {
		return nil, false
	}
	num_sections_v, nsok := rd_u16(data, coff + 2)
	if !nsok {
		return nil, false
	}
	num_sections := int(num_sections_v)
	opt_size_v, osok := rd_u16(data, coff + 16)
	if !osok {
		return nil, false
	}
	opt_size := int(opt_size_v)

	opt := coff + 20
	opt_magic, omok := rd_u16(data, opt)
	if !omok {
		return nil, false
	}
	// 0x10B = PE32, 0x20B = PE32+
	dir_off: int
	if opt_magic == 0x20B {
		dir_off = opt + 112
	} else if opt_magic == 0x10B {
		dir_off = opt + 96
	} else {
		return nil, false
	}

	// IMAGE_DIRECTORY_ENTRY_IMPORT == 1, 8 bytes per entry.
	imp_rva_v, irok := rd_u32(data, dir_off + 8)
	if !irok {
		return nil, false
	}
	imp_rva := u32(imp_rva_v)
	if imp_rva == 0 {
		// No imports at all: an empty, valid result.
		return make([]string, 0), true
	}

	sections := make([][3]u32, num_sections, context.temp_allocator)
	sec_base := opt + opt_size
	for i in 0 ..< num_sections {
		s := sec_base + i * 40
		vsize, vok := rd_u32(data, s + 8)
		vaddr, aok := rd_u32(data, s + 12)
		rsize, rok := rd_u32(data, s + 16)
		rptr, rpok := rd_u32(data, s + 20)
		if !vok || !aok || !rok || !rpok {
			return nil, false
		}
		_ = rsize
		// Virtual size bounds RVA->offset translation; raw size can be smaller
		// for .bss-style sections, so use max(vsize, rsize) as the span.
		sections[i] = {u32(vaddr), u32(rptr), max(u32(vsize), u32(rsize))}
	}

	rva_to_off :: proc(sections: [][3]u32, rva: u32) -> (int, bool) {
		for s in sections {
			vaddr := s[0]
			rptr := s[1]
			vsize := s[2]
			if rva >= vaddr && rva - vaddr < vsize {
				off := u64(rptr) + u64(rva - vaddr)
				if off <= u64(max(int)) {
					return int(off), true
				}
			}
		}
		return 0, false
	}

	out := make([dynamic]string)
	desc_off, dok := rva_to_off(sections, imp_rva)
	if !dok {
		delete(out)
		return nil, false
	}
	for i := 0; ; i += 1 {
		base := desc_off + i * 20
		// IMAGE_IMPORT_DESCRIPTOR: OriginalFirstThunk, TimeDateStamp, ForwarderChain, Name, FirstThunk
		name_rva_v, nok := rd_u32(data, base + 12)
		if !nok {
			delete(out)
			return nil, false
		}
		name_rva := u32(name_rva_v)
		// All-zero descriptor terminates the array.
		oft, ook := rd_u32(data, base)
		if !ook {
			delete(out)
			return nil, false
		}
		if u32(oft) == 0 && name_rva == 0 {
			break
		}
		if i > 4096 { // hard bound against malformed/looping tables
			delete(out)
			return nil, false
		}
		name_off, nrok := rva_to_off(sections, name_rva)
		if !nrok {
			delete(out)
			return nil, false
		}
		// ASCII name, NUL terminated, bounded.
		end := name_off
		for end < len(data) && data[end] != 0 && end - name_off < 256 {
			end += 1
		}
		if end >= len(data) || data[end] != 0 {
			delete(out)
			return nil, false
		}
		append(&out, strings.clone(string(data[name_off:end])))
	}
	return out[:], true
}
