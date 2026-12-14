#+build windows
package dwrite

// S4: DirectWrite script analysis and glyph placement. odui owns line breaking;
// this file never creates IDWriteTextLayout.

import "core:mem"
import "base:runtime"
import win "core:sys/windows"

// IDWriteTextAnalyzer base interface: IUnknown 0..2, AnalyzeScript 3,
// AnalyzeBidi 4, AnalyzeNumberSubstitution 5, AnalyzeLineBreakpoints 6,
// GetGlyphs 7, GetGlyphPlacements 8.
FACTORY_CREATE_TEXT_ANALYZER :: 21
ANALYZER_ANALYZE_SCRIPT :: 3
ANALYZER_GET_GLYPHS :: 7
ANALYZER_GET_GLYPH_PLACEMENTS :: 8

SCRIPT_SHAPES_DEFAULT :: u32(0)
READING_DIRECTION_LEFT_TO_RIGHT :: u32(0)
FEATURE_LIGATURES :: u32(0x6167696C) // OpenType 'liga'
FEATURE_KERNING :: u32(0x6E72656B) // 'kern'
FEATURE_TABULAR_NUMBERS :: u32(0x6D756E74) // 'tnum'
FEATURE_SLASHED_ZERO :: u32(0x6F72657A) // 'zero'

// Feature bit positions shared with odui:text/shape.
FEATURE_NO_LIGATURES :: u8(1 << 0)
FEATURE_NO_KERNING :: u8(1 << 1)
FEATURE_TABULAR_NUMBERS_BIT :: u8(1 << 2)
FEATURE_SLASHED_ZERO_BIT :: u8(1 << 3)

S_OK :: win.HRESULT(0)
S_FALSE :: win.HRESULT(1)
E_FAIL :: win.HRESULT(-2147467259)
E_INVALIDARG :: win.HRESULT(-2147024809)
E_NOINTERFACE :: win.HRESULT(-2147467262)

IID_IUNKNOWN := win.GUID{0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}

Script_Analysis :: struct {
	script: u16,
	shapes: u32,
}

Shaping_Text_Properties :: struct { bits: u16 }
Shaping_Glyph_Properties :: struct { bits: u16 }

Typographic_Feature :: struct {
	name:      u32,
	parameter: u32,
}

Typographic_Features :: struct {
	features:      ^Typographic_Feature,
	feature_count: u32,
}

Script_Run :: struct {
	start:    u32,
	length:   u32,
	analysis: Script_Analysis,
}

Shaped_Glyph :: struct {
	glyph:          u16,
	cluster:        u16, // UTF-16 source offset
	advance:        f32,
	advance_offset: f32,
	ascender_offset: f32,
}

Shape_Result :: struct {
	glyphs:      []Shaped_Glyph,
	script_runs: []Script_Run,
	width:       f32,
}

g_text_analyzer: rawptr

Analysis_Source :: struct {
	vtbl:   rawptr,
	text:   []u16,
	locale: []u16,
}

Analysis_Sink :: struct {
	vtbl:      rawptr,
	runs:      [64]Script_Run,
	run_count: int,
}

@(private)
guid_eq :: proc(a, b: ^win.GUID) -> bool {
	return a^ == b^
}

@(private)
source_query_interface :: proc "system" (this: rawptr, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || riid == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if guid_eq(riid, &IID_IUNKNOWN) {
		out^ = this
		_ = source_add_ref(this)
		return S_OK
	}
	return E_NOINTERFACE
}

@(private)
source_add_ref :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return this == nil ? 0 : 1
}

@(private)
source_release :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return this == nil ? 0 : 1
}

@(private)
source_get_text_at :: proc "system" (this: rawptr, position: u32, text: ^^u16, length: ^u32) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || text == nil || length == nil {
		return E_INVALIDARG
	}
	src := (^Analysis_Source)(this)
	text^ = nil
	length^ = 0
	if position >= u32(len(src.text)) {
		return S_OK
	}
	text^ = raw_data(src.text[position:])
	length^ = u32(len(src.text)) - position
	return S_OK
}

@(private)
source_get_text_before :: proc "system" (this: rawptr, position: u32, text: ^^u16, length: ^u32) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || text == nil || length == nil {
		return E_INVALIDARG
	}
	src := (^Analysis_Source)(this)
	text^ = nil
	length^ = 0
	if position == 0 || position > u32(len(src.text)) {
		return S_OK
	}
	text^ = raw_data(src.text[:position])
	length^ = position
	return S_OK
}

@(private)
source_get_locale :: proc "system" (this: rawptr, position: u32, length: ^u32, locale: ^^u16) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || length == nil || locale == nil {
		return E_INVALIDARG
	}
	src := (^Analysis_Source)(this)
	length^ = 0
	locale^ = nil
	if position > u32(len(src.text)) {
		return S_OK
	}
	length^ = u32(len(src.text)) - position
	locale^ = raw_data(src.locale)
	return S_OK
}

@(private)
source_get_number_substitution :: proc "system" (this: rawptr, position: u32, length: ^u32, substitution: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || length == nil || substitution == nil {
		return E_INVALIDARG
	}
	src := (^Analysis_Source)(this)
	length^ = 0
	substitution^ = nil
	if position <= u32(len(src.text)) {
		length^ = u32(len(src.text)) - position
	}
	return S_OK
}

@(private)
source_get_reading_direction :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return READING_DIRECTION_LEFT_TO_RIGHT
}

@(private)
sink_query_interface :: proc "system" (this: rawptr, riid: ^win.GUID, out: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || riid == nil || out == nil {
		return E_INVALIDARG
	}
	out^ = nil
	if guid_eq(riid, &IID_IUNKNOWN) {
		out^ = this
		_ = sink_add_ref(this)
		return S_OK
	}
	return E_NOINTERFACE
}

@(private)
sink_add_ref :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return this == nil ? 0 : 1
}

@(private)
sink_release :: proc "system" (this: rawptr) -> u32 {
	context = runtime.default_context()
	return this == nil ? 0 : 1
}

@(private)
sink_set_script_analysis :: proc "system" (this: rawptr, position: u32, length: u32, analysis: ^Script_Analysis) -> win.HRESULT {
	context = runtime.default_context()
	if this == nil || analysis == nil {
		return E_INVALIDARG
	}
	sink := (^Analysis_Sink)(this)
	if sink.run_count >= len(sink.runs) {
		return E_FAIL
	}
	sink.runs[sink.run_count] = Script_Run{start = position, length = length, analysis = analysis^}
	sink.run_count += 1
	return S_OK
}

@(private)
sink_set_bidi_level :: proc "system" (this: rawptr, position: u32, length: u32, explicit_level: u8, resolved_level: u8) -> win.HRESULT {
	context = runtime.default_context()
	return S_OK
}

@(private)
sink_set_number_substitution :: proc "system" (this: rawptr, position: u32, length: u32, substitution: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	return S_OK
}

@(private)
sink_set_line_breakpoints :: proc "system" (this: rawptr, position: u32, length: u32, breakpoints: rawptr) -> win.HRESULT {
	context = runtime.default_context()
	return S_OK
}

// IDWriteTextAnalysisSource: IUnknown, GetTextAtPosition,
// GetTextBeforePosition, GetParagraphReadingDirection, GetLocaleName,
// GetNumberSubstitution.
@(private)
SOURCE_VTABLE := [8]rawptr{
	rawptr(source_query_interface),
	rawptr(source_add_ref),
	rawptr(source_release),
	rawptr(source_get_text_at),
	rawptr(source_get_text_before),
	rawptr(source_get_reading_direction),
	rawptr(source_get_locale),
	rawptr(source_get_number_substitution),
}

// IDWriteTextAnalysisSink: IUnknown, SetScriptAnalysis, SetLineBreakpoints,
// SetBidiLevel, SetNumberSubstitution.
@(private)
SINK_VTABLE := [7]rawptr{
	rawptr(sink_query_interface),
	rawptr(sink_add_ref),
	rawptr(sink_release),
	rawptr(sink_set_script_analysis),
	rawptr(sink_set_line_breakpoints),
	rawptr(sink_set_bidi_level),
	rawptr(sink_set_number_substitution),
}

ensure_analyzer :: proc() -> (rawptr, bool) {
	if !init() {
		return nil, false
	}
	if g_text_analyzer != nil {
		return g_text_analyzer, true
	}
	create := transmute(proc "system" (rawptr, ^rawptr) -> win.HRESULT)com_method(g_factory, FACTORY_CREATE_TEXT_ANALYZER)
	if !hr_ok(create(g_factory, &g_text_analyzer)) || g_text_analyzer == nil {
		g_text_analyzer = nil
		return nil, false
	}
	return g_text_analyzer, true
}

@(private)
free_run_buffers :: proc(
	cluster_map: []u16,
	text_props: []Shaping_Text_Properties,
	glyph_indices: []u16,
	glyph_props: []Shaping_Glyph_Properties,
	advances: []f32,
	offsets: []Glyph_Offset,
	allocator: mem.Allocator,
) {
	delete(cluster_map, allocator)
	delete(text_props, allocator)
	delete(glyph_indices, allocator)
	delete(glyph_props, allocator)
	delete(advances, allocator)
	delete(offsets, allocator)
}

// shape_text shapes one already-broken UTF-16 line. `feature_bits` selects the
// OpenType features with a DirectWrite equivalent; `enable_ligatures` defaults
// to the historical off so existing direct callers keep 1:1 clusters, while the
// shape layer passes the user's font-feature request. Returned slices use the
// caller's allocator and must be released by the caller.
shape_text :: proc(
	face: ^Face,
	text: []u16,
	locale: []u16,
	allocator: mem.Allocator,
	feature_bits: u8 = 0,
	enable_ligatures: bool = false,
) -> (Shape_Result, bool) {
	out := Shape_Result{}
	if face == nil || face.ptr == nil || len(text) == 0 || len(text) > 65535 {
		return out, false
	}
	analyzer, aok := ensure_analyzer()
	if !aok {
		return out, false
	}
	default_locale := [6]u16{'e', 'n', '-', 'U', 'S', 0}
	locale_view := locale
	if len(locale_view) == 0 {
		locale_view = default_locale[:]
	}
	source := Analysis_Source{vtbl = rawptr(&SOURCE_VTABLE), text = text, locale = locale_view}
	sink := Analysis_Sink{vtbl = rawptr(&SINK_VTABLE)}
	analyze := transmute(proc "system" (rawptr, rawptr, u32, u32, rawptr) -> win.HRESULT)com_method(analyzer, ANALYZER_ANALYZE_SCRIPT)
	if !hr_ok(analyze(analyzer, rawptr(&source), 0, u32(len(text)), rawptr(&sink))) || sink.run_count == 0 {
		return out, false
	}

	max_glyphs := min(65535, len(text)*3 + 32)
	glyphs := make([]Shaped_Glyph, max_glyphs, allocator)
	glyph_count := 0
	width: f32 = 0
	ok := false
	defer if !ok {
		delete(glyphs, allocator)
	}

	feature_storage: [4]Typographic_Feature
	feature_count := 0
	ligatures_on := enable_ligatures && (feature_bits & FEATURE_NO_LIGATURES) == 0
	feature_storage[feature_count] = {name = FEATURE_LIGATURES, parameter = ligatures_on ? 1 : 0}
	feature_count += 1
	if feature_bits & FEATURE_NO_KERNING != 0 {
		feature_storage[feature_count] = {name = FEATURE_KERNING, parameter = 0}
		feature_count += 1
	}
	if feature_bits & FEATURE_TABULAR_NUMBERS_BIT != 0 {
		feature_storage[feature_count] = {name = FEATURE_TABULAR_NUMBERS, parameter = 1}
		feature_count += 1
	}
	if feature_bits & FEATURE_SLASHED_ZERO_BIT != 0 {
		feature_storage[feature_count] = {name = FEATURE_SLASHED_ZERO, parameter = 1}
		feature_count += 1
	}
	features := Typographic_Features{features = &feature_storage[0], feature_count = u32(feature_count)}
	feature_ptrs := [1]rawptr{rawptr(&features)}
	get_glyphs := transmute(proc "system" (
		rawptr, ^u16, u32, rawptr, i32, i32, ^Script_Analysis, ^u16, rawptr,
		rawptr, ^u32, u32, u32, ^u16, ^Shaping_Text_Properties,
		^u16, ^Shaping_Glyph_Properties, ^u32,
	) -> win.HRESULT)com_method(analyzer, ANALYZER_GET_GLYPHS)
	get_placements := transmute(proc "system" (
		rawptr, ^u16, ^u16, ^Shaping_Text_Properties, u32, ^u16,
		^Shaping_Glyph_Properties, u32, rawptr, f32, i32, i32,
		^Script_Analysis, ^u16, rawptr, ^u32, u32, ^f32, ^Glyph_Offset,
	) -> win.HRESULT)com_method(analyzer, ANALYZER_GET_GLYPH_PLACEMENTS)

	for ri in 0 ..< sink.run_count {
		run := &sink.runs[ri]
		if run.length == 0 {
			continue
		}
		run_text := text[run.start:run.start+run.length]
		range_lengths := [1]u32{run.length}
		capacity := int(3*run.length/2 + 16)
		cluster_map: []u16
		text_props: []Shaping_Text_Properties
		glyph_indices: []u16
		glyph_props: []Shaping_Glyph_Properties
		advances: []f32
		offsets: []Glyph_Offset
		actual: u32
		hr: win.HRESULT
		for _ in 0 ..< 3 {
			cluster_map = make([]u16, run.length, allocator)
			text_props = make([]Shaping_Text_Properties, run.length, allocator)
			glyph_indices = make([]u16, capacity, allocator)
			glyph_props = make([]Shaping_Glyph_Properties, capacity, allocator)
			advances = make([]f32, capacity, allocator)
			offsets = make([]Glyph_Offset, capacity, allocator)
			hr = get_glyphs(
				analyzer, raw_data(run_text), run.length, face.ptr, 0, 0,
				&run.analysis, raw_data(locale_view), nil,
				raw_data(feature_ptrs[:]), &range_lengths[0], 1, u32(capacity),
				raw_data(cluster_map), raw_data(text_props), raw_data(glyph_indices),
				raw_data(glyph_props), &actual,
			)
			if hr_ok(hr) && actual <= u32(capacity) {
				break
			}
			free_run_buffers(cluster_map, text_props, glyph_indices, glyph_props, advances, offsets, allocator)
			cluster_map = nil
			text_props = nil
			glyph_indices = nil
			glyph_props = nil
			advances = nil
			offsets = nil
			capacity *= 2
		}
		if !hr_ok(hr) || actual == 0 || glyph_count + int(actual) > max_glyphs {
			free_run_buffers(cluster_map, text_props, glyph_indices, glyph_props, advances, offsets, allocator)
			return out, false
		}
		defer free_run_buffers(cluster_map, text_props, glyph_indices, glyph_props, advances, offsets, allocator)

		phr := get_placements(
			analyzer, raw_data(run_text), raw_data(cluster_map), raw_data(text_props),
			run.length, raw_data(glyph_indices), raw_data(glyph_props), actual,
			face.ptr, face.size_px, 0, 0, &run.analysis, raw_data(locale_view),
			raw_data(feature_ptrs[:]), &range_lengths[0], 1,
			raw_data(advances), raw_data(offsets),
		)
		if !hr_ok(phr) {
			return out, false
		}

		glyph_clusters := make([]u16, actual, allocator)
		for i in 0 ..< len(glyph_clusters) {
			glyph_clusters[i] = 0xFFFF
		}
		for pos in 0 ..< run.length {
			gi := cluster_map[pos]
			if int(gi) < len(glyph_clusters) && glyph_clusters[gi] == 0xFFFF {
				glyph_clusters[gi] = u16(pos)
			}
		}
		for i in 0 ..< actual {
			cluster := glyph_clusters[i]
			if cluster == 0xFFFF {
				cluster = 0
			}
			glyphs[glyph_count] = Shaped_Glyph{
				glyph = glyph_indices[i],
				cluster = u16(run.start) + cluster,
				advance = advances[i],
				advance_offset = offsets[i].advance_offset,
				ascender_offset = offsets[i].ascender_offset,
			}
			glyph_count += 1
			width += advances[i]
		}
		delete(glyph_clusters, allocator)
	}

	out.glyphs = glyphs[:glyph_count]
	out.script_runs = make([]Script_Run, sink.run_count, allocator)
	copy(out.script_runs, sink.runs[:sink.run_count])
	out.width = width
	ok = true
	return out, true
}
