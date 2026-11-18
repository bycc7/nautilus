package remote

// Index parsing (spec §2.3). The two map-shaped collections — `sers` keyed
// by seriesUID, `imgs` keyed by imageUID — carry no usable order, so
// everything is re-sorted numerically after parsing.

import "core:encoding/json"
import "core:sort"
import "core:strconv"
import "core:strings"

Index_Error :: enum u8 {
	None,
	Malformed,
	Server_Error, // code != 200; message carries the server's reason
	No_Study,
}

// Index_Message keeps the server's own wording for the dialog.
index_server_message: string

parse_index :: proc(raw: []u8, allocator := context.allocator) -> (idx: Study_Index, err: Index_Error) {
	value, perr := json.parse(raw, .JSON, false, context.temp_allocator)
	if perr != .None do return {}, .Malformed
	defer json.destroy_value(value, context.temp_allocator)

	root, ok := value.(json.Object)
	if !ok do return {}, .Malformed

	// `code` arrives as a STRING ("200"), not a number.
	code := json_string(root["code"])
	if code != "" && code != "200" {
		index_server_message = strings.clone(json_string(root["message"]), allocator)
		return {}, .Server_Error
	}

	data, dok := root["data"].(json.Array)
	if !dok || len(data) == 0 do return {}, .No_Study

	entry, eok := data[0].(json.Object)
	if !eok do return {}, .No_Study

	if pat, pok := entry["pat"].(json.Object); pok {
		idx.patient_name = json_string(pat["patientName"], allocator)
		idx.patient_id = json_string(pat["patientID"], allocator)
		idx.patient_sex = json_string(pat["patientSex"], allocator)
		idx.patient_age = json_string(pat["patientAge"], allocator)
	}
	if std, sok := entry["std"].(json.Object); sok {
		idx.study_uid = json_string(std["studyUID"], allocator)
		idx.study_desc = json_string(std["studyDescription"], allocator)
		idx.study_date = json_string(std["studyDateTime"], allocator)
		idx.accession = json_string(std["accessionNumber"], allocator)
	}

	sers, sers_ok := entry["sers"].(json.Object)
	if !sers_ok do return idx, .None

	series := make([dynamic]Remote_Series, 0, len(sers), allocator)
	for key, sv in sers {
		so, ok2 := sv.(json.Object)
		if !ok2 do continue

		rs := Remote_Series{
			uid = json_string(so["seriesUID"], allocator),
			modality = json_string(so["modality"], allocator),
			number = json_int(so["seriesNumber"]),
			description = json_string(so["seriesDescription"], allocator),
			body_part = json_string(so["bodyPart"], allocator),
		}
		if rs.uid == "" do rs.uid = strings.clone(key, allocator)

		if imgs, iok := so["imgs"].(json.Object); iok {
			images := make([dynamic]Remote_Image, 0, len(imgs), allocator)
			for ikey, iv in imgs {
				io, ok3 := iv.(json.Object)
				if !ok3 do continue
				ri := Remote_Image{
					uid = json_string(io["imageUID"], allocator),
					number = json_int(io["imageNumber"]),
					width = json_int(io["width"]),
					height = json_int(io["height"]),
					photometric = json_string(io["photometric"], allocator),
				}
				if ri.uid == "" do ri.uid = strings.clone(ikey, allocator)
				sx, okx := json_float(io["pixelSpacing_X"])
				sy, oky := json_float(io["pixelSpacing_Y"])
				if okx && oky && sx > 0 && sy > 0 {
					ri.spacing_x, ri.spacing_y, ri.has_spacing = sx, sy, true
				}
				append(&images, ri)
			}
			// Map order is arbitrary; numeric imageNumber is the DICOM order.
			sort.quick_sort_proc(images[:], proc(a, b: Remote_Image) -> int {
				return a.number - b.number
			})
			rs.images = images[:]
		}
		append(&series, rs)
	}

	sort.quick_sort_proc(series[:], proc(a, b: Remote_Series) -> int {
		return a.number - b.number
	})
	idx.series = series[:]
	idx.raw = make([]u8, len(raw), allocator)
	copy(idx.raw, raw)
	return idx, .None
}

// index_error_text is the dialog-facing wording.
index_error_text :: proc(e: Index_Error) -> string {
	switch e {
	case .None:         return ""
	case .Malformed:    return "索引返回不是合法 JSON"
	case .Server_Error: return index_server_message
	case .No_Study:     return "索引里没有检查数据"
	}
	return "索引读取失败"
}

// --- JSON field helpers -----------------------------------------------------
// Every numeric field in this API arrives as a string ("2855"), and the
// optional ones may be null, so each getter tolerates both.

json_string :: proc(v: json.Value, allocator := context.temp_allocator) -> string {
	#partial switch val in v {
	case string:
		if len(val) == 0 do return ""
		return allocator == context.temp_allocator ? val : strings.clone(val, allocator)
	}
	return ""
}

json_int :: proc(v: json.Value) -> int {
	#partial switch val in v {
	case string:
		n, ok := strconv.parse_int(strings.trim_space(val))
		return ok ? n : 0
	case json.Integer:
		return int(val)
	case json.Float:
		return int(val)
	}
	return 0
}

json_float :: proc(v: json.Value) -> (f: f64, ok: bool) {
	#partial switch val in v {
	case string:
		return strconv.parse_f64(strings.trim_space(val))
	case json.Float:
		return f64(val), true
	case json.Integer:
		return f64(val), true
	}
	return 0, false
}

// json_parse_message reads just the `message` field, for error bodies that
// are not shaped like a successful index.
json_parse_message :: proc(raw: []u8) -> (string, Index_Error) {
	value, perr := json.parse(raw, .JSON, false, context.temp_allocator)
	if perr != .None do return "", .Malformed
	defer json.destroy_value(value, context.temp_allocator)
	root, ok := value.(json.Object)
	if !ok do return "", .Malformed
	return json_string(root["message"]), .None
}
