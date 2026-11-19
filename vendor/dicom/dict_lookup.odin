package dicom

lookup_vr :: proc "contextless" (t: Tag) -> VR {
	if t.group == 0xFFFE do return .ITEM
	if t.element == 0x0000 do return .UL // Generic Group Length
	return dict_vr(t)
}

// PS3.6-only lookup: exact entries, then the repeating-group masks. No generic heuristics.
//
// PS3.5 6.2.2 lets a parser replace an Explicit-VR `UN` with the Data Dictionary VR, but only
// from the dictionary: a group-length element written as UN is NOT "UL by dictionary", and
// inventing UL there makes the VR disagree with the bytes on disk (seen in 1066 clinical
// files from one PACS, where (00E1,0000) is written UN and pydicom reports UN).
dict_vr :: proc "contextless" (t: Tag) -> VR {
	if t.group == 0xFFFE do return .ITEM
	// PS3.5 7.8.1: the Private Creator block (gggg,0010-00FF) is LO in every private group.
	if (t.group & 1) == 1 {
		if t.element >= 0x0010 && t.element <= 0x00FF do return .LO
		return .UN
	}

	target := tag_to_u32(t)

	// 1. Binary search exact PS3.6 dictionary
	low, high := 0, len(DICOM_DICT) - 1
	for low <= high {
		mid := int(uint(low + high) >> 1)
		entry := DICOM_DICT[mid]
		if entry.tag == target {
			return entry.vr
		} else if entry.tag < target {
			low = mid + 1
		} else {
			high = mid - 1
		}
	}

	// 2. Scan PS3.6 repeating group/element masks (50xx, 60xx, 0020,31xx, 0028,04x0, 1000,xxx0, 7Fxx, ...)
	for r in DICOM_REPEATERS {
		if (target & r.mask) == r.val {
			return r.vr
		}
	}

	return .UN
}

// PS3.6 keyword for a tag: the viewer-facing name ("PatientName", "Rows"). Exact entries first,
// then the repeating-group masks. Private and unknown tags return "" — the caller decides how
// to label them (Nautilus shows "(Private)").
tag_keyword :: proc "contextless" (t: Tag) -> string {
	target := tag_to_u32(t)
	lo, hi := 0, len(DICOM_KEYWORDS) - 1
	for lo <= hi {
		mid := int(uint(lo + hi) >> 1)
		e := DICOM_KEYWORDS[mid]
		if e.tag < target {
			lo = mid + 1
		} else if e.tag > target {
			hi = mid - 1
		} else {
			return e.keyword
		}
	}
	for r in DICOM_KEYWORD_REPEATERS {
		if (target & r.mask) == r.val do return r.keyword
	}
	return ""
}
