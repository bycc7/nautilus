// Package remote talks to the hospital PACS viewer: link parsing, the
// index API, the per-instance DICOM GET, and a bounded fetch pool.
//
// It knows nothing about the viewer's UI or state types — the application
// reaches it through src/remote_bridge.odin only, so the transport can be
// swapped without touching display code.
package remote

// Endpoint is everything one hospital link carries that we need.
// All strings are owned by the caller's allocator.
Endpoint :: struct {
	host:        string, // "192.168.171.114" or "host:port"
	study_uid:   string,
	org_code:    string,
	system_code: string,
	pacs_type:   string,
	token:       string,
	user_id:     string, // optional; empty when the link omits it
}

// Link_Error names exactly which part of a pasted link is wrong, so the
// dialog can say so instead of "invalid link".
Link_Error :: enum u8 {
	None,
	Empty,
	Bad_Scheme,
	Tls_Unsupported, // https: this build has no TLS
	Missing_Host,
	Missing_Study,
	Missing_Org,
	Missing_System,
	Missing_Pacs,
	Missing_Token,
}

// link_error_text is the dialog-facing wording.
link_error_text :: proc(e: Link_Error) -> string {
	switch e {
	case .None:            return ""
	case .Empty:           return "链接为空"
	case .Bad_Scheme:      return "无法识别的链接格式"
	case .Tls_Unsupported: return "不支持 https（当前版本只能明文 http）"
	case .Missing_Host:    return "链接里没有服务器地址"
	case .Missing_Study:   return "链接缺少 studyUid"
	case .Missing_Org:     return "链接缺少 orgCode"
	case .Missing_System:  return "链接缺少 systemCode"
	case .Missing_Pacs:    return "链接缺少 pacsType"
	case .Missing_Token:   return "链接缺少 token"
	}
	return "链接无法解析"
}

// Study_Index is the parsed index response (filled in index.odin).
Study_Index :: struct {
	patient_name: string,
	patient_id:   string,
	patient_sex:  string,
	patient_age:  string,
	study_uid:    string,
	study_desc:   string,
	study_date:   string,
	accession:    string,
	series:       []Remote_Series,
	// raw is the index response exactly as the server sent it. The export
	// writes it to studyIndex.json verbatim: re-serialising the parsed
	// fields would drop every key this parser does not use, and the
	// hospital's payload is what a support engineer needs to see.
	raw:          []u8,
}

Remote_Series :: struct {
	uid:         string,
	modality:    string,
	number:      int,
	description: string,
	body_part:   string,
	images:      []Remote_Image,
}

Remote_Image :: struct {
	uid:          string,
	number:       int,
	width:        int,
	height:       int,
	spacing_x:    f64,
	spacing_y:    f64,
	has_spacing:  bool,
	photometric:  string,
}

// Event is what the session hands back to the main thread.
Event_Kind :: enum u8 {
	None, // nothing pending (poll returned empty)
	Index_Ready,
	Frame_Ready,
	Failed,
}

Event :: struct {
	kind:       Event_Kind,
	study:      ^Study_Index, // Index_Ready (owned by the session)
	series_uid: string,
	image_uid:  string,
	bytes:      []u8, // Frame_Ready (caller takes ownership)
	err:        string,
}
