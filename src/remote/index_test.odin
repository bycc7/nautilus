package remote

import "core:testing"

// The real index shape (spec §2.3): `sers` and `imgs` are objects keyed by
// UID, so their JSON order carries no meaning — the parser must re-sort by
// the numeric seriesNumber / imageNumber.

INDEX_JSON :: `{
  "code": "200",
  "message": "ok",
  "data": [{
    "pat": {"patientName": "阅片-CR", "patientID": "ABCD261102054", "patientSex": "M", "patientAge": "22Y"},
    "std": {"studyUID": "B20C", "studyDateTime": "2026-09-28 16:58:11",
            "studyDescription": "DR Long Spine Peds", "accessionNumber": "test261102003AA"},
    "sers": {
      "1.3.46.670589.30.1.6.1.1625706048.1790585963737.10": {
        "seriesUID": "1.3.46.670589.30.1.6.1.1625706048.1790585963737.10",
        "modality": "CR", "seriesNumber": "10", "seriesDescription": "LAT",
        "bodyPart": "TSPINE",
        "imgs": {
          "1.2.3.10.2": {"imageUID": "1.2.3.10.2", "imageNumber": "2", "width": "100", "height": "200",
                          "pixelSpacing_X": "0.2", "pixelSpacing_Y": "0.2", "photometric": "MONOCHROME2"},
          "1.2.3.10.1": {"imageUID": "1.2.3.10.1", "imageNumber": "1", "width": "100", "height": "200",
                          "pixelSpacing_X": "0.2", "pixelSpacing_Y": "0.2", "photometric": "MONOCHROME2"}
        }
      },
      "1.3.46.670589.30.1.6.1.1625706048.1790585963737.2": {
        "seriesUID": "1.3.46.670589.30.1.6.1.1625706048.1790585963737.2",
        "modality": "CR", "seriesNumber": "2", "seriesDescription": "AP AEC",
        "bodyPart": "TSPINE",
        "imgs": {
          "1.2.826.0.1.3680043.2.461.16333767.3287125747": {
            "imageUID": "1.2.826.0.1.3680043.2.461.16333767.3287125747",
            "imageNumber": "1", "imageUrl": null,
            "width": "2855", "height": "5697",
            "pixelSpacing_X": "0.1407345454545", "pixelSpacing_Y": "0.1407345454545",
            "photometric": "MONOCHROME2"
          }
        }
      }
    }
  }]
}`

// Odin needs a typed string value before it can be viewed as bytes.
index_bytes :: proc() -> []u8 {
	s := INDEX_JSON
	return transmute([]u8)s
}

garbage_bytes :: proc() -> []u8 {
	s := "not json"
	return transmute([]u8)s
}

raw_bytes :: proc(s: string) -> []u8 {
	return transmute([]u8)s
}

@(test)
index_parses_the_real_shape :: proc(t: ^testing.T) {
	idx, err := parse_index(index_bytes(), context.temp_allocator)
	testing.expect_value(t, err, Index_Error.None)
	testing.expect_value(t, idx.patient_name, "阅片-CR")
	testing.expect_value(t, idx.study_uid, "B20C")
	testing.expect_value(t, idx.study_desc, "DR Long Spine Peds")
	testing.expect_value(t, len(idx.series), 2)
}

@(test)
series_and_images_sort_numerically :: proc(t: ^testing.T) {
	idx, err := parse_index(index_bytes(), context.temp_allocator)
	testing.expect_value(t, err, Index_Error.None)

	// JSON listed series 10 before 2; numeric order puts 2 first.
	testing.expect_value(t, idx.series[0].number, 2)
	testing.expect_value(t, idx.series[0].description, "AP AEC")
	testing.expect_value(t, idx.series[1].number, 10)

	// Same for images inside series 10 (2 before 1 in the JSON).
	testing.expect_value(t, idx.series[1].images[0].number, 1)
	testing.expect_value(t, idx.series[1].images[1].number, 2)
}

@(test)
string_numbers_and_spacing_parse :: proc(t: ^testing.T) {
	idx, _ := parse_index(index_bytes(), context.temp_allocator)
	img := idx.series[0].images[0]
	testing.expect_value(t, img.width, 2855)
	testing.expect_value(t, img.height, 5697)
	testing.expect(t, img.has_spacing)
	testing.expect(t, abs(img.spacing_x - 0.1407345454545) < 1e-9)
	testing.expect_value(t, img.photometric, "MONOCHROME2")
}

@(test)
missing_optional_fields_are_tolerated :: proc(t: ^testing.T) {
	// pixelSpacing absent -> has_spacing false, so the scale bar says px.
	raw := raw_bytes(`{"code":"200","data":[{"pat":{"patientName":"X"},"std":{"studyUID":"S"},
		"sers":{"a":{"seriesUID":"a","seriesNumber":"1","imgs":{"i":{"imageUID":"i","imageNumber":"1"}}}}}]}`)
	idx, err := parse_index(raw, context.temp_allocator)
	testing.expect_value(t, err, Index_Error.None)
	testing.expect_value(t, len(idx.series), 1)
	img := idx.series[0].images[0]
	testing.expect(t, !img.has_spacing)
	testing.expect_value(t, img.width, 0)
}

@(test)
non_200_code_is_reported_with_the_server_message :: proc(t: ^testing.T) {
	raw := raw_bytes(`{"code":"401","message":"token expired","data":[]}`)
	_, err := parse_index(raw, context.temp_allocator)
	testing.expect_value(t, err, Index_Error.Server_Error)

	_, err = parse_index(garbage_bytes(), context.temp_allocator)
	testing.expect_value(t, err, Index_Error.Malformed)
}

// The export writes the index response to studyIndex.json verbatim: the
// server's own JSON, not a re-serialisation of the fields this parser keeps
// (which drops everything it has no use for — pat/pid, printState, and the
// rest of the hospital's payload).
@(test)
index_keeps_the_response_bytes :: proc(t: ^testing.T) {
	tmp := INDEX_JSON
	raw: []u8 = transmute([]u8)tmp
	idx, err := parse_index(raw)
	defer free_study(&idx)

	testing.expect_value(t, err, Index_Error.None)
	testing.expectf(t, idx.raw != nil, "the parsed index must keep the response body")
	testing.expect_value(t, string(idx.raw), INDEX_JSON)

	// Owned, not an alias of the caller's buffer: the session frees its
	// connection buffer the moment the index is routed.
	testing.expectf(t, raw_data(idx.raw) != raw_data(raw),
		"the body must be copied out of the caller's buffer")
}
