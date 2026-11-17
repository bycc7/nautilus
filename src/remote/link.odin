package remote

import "core:mem"
import "core:strings"

// parse_link turns one of the two hospital link shapes into an Endpoint.
//
//   http://<host>/pacsviewer/study-viewer?studyUid=…&orgCode=…&…
//   lwbsviewer://?eventName=OpenImage&ip=<host>&studyUid=…&…
//
// The custom scheme has no authority, so its host comes from the `ip`
// parameter; that is the only structural difference between the two.
// Every value is percent-decoded and cloned into `allocator`.
parse_link :: proc(s: string, allocator := context.allocator) -> (ep: Endpoint, err: Link_Error) {
	if len(s) == 0 do return {}, .Empty

	// Scheme: everything before "://".
	sep := strings.index(s, "://")
	if sep <= 0 do return {}, .Bad_Scheme
	scheme := strings.to_lower(s[:sep], context.temp_allocator)
	switch scheme {
	case "http":
	case "lwbsviewer":
	case "https":
		return {}, .Tls_Unsupported
	case:
		return {}, .Bad_Scheme
	}

	rest := s[sep + 3:]
	// Authority ends at the first path/query/fragment delimiter.
	auth_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]

	// Query starts at the first '?' after the authority.
	query := ""
	if q := strings.index(rest, "?"); q >= 0 {
		query = rest[q + 1:]
		if h := strings.index(query, "#"); h >= 0 do query = query[:h]
	}

	// Scan the query once, keeping only the keys we use.
	ip := ""
	for pair in strings.split_iterator(&query, "&") {
		if pair == "" do continue
		eq := strings.index(pair, "=")
		key, raw := pair, ""
		if eq >= 0 {
			key = pair[:eq]
			raw = pair[eq + 1:]
		}
		val := percent_decode(raw, allocator)
		switch key {
		case "studyUid":   ep.study_uid = val
		case "orgCode":    ep.org_code = val
		case "systemCode": ep.system_code = val
		case "pacsType":   ep.pacs_type = val
		case "token":      ep.token = val
		case "userId":     ep.user_id = val
		case "ip":         ip = val
		case:
		}
	}

	// Host: the authority for http, the ip parameter for the custom scheme.
	switch scheme {
	case "http":
		ep.host = strings.clone(authority, allocator)
	case "lwbsviewer":
		ep.host = ip
	}
	if ep.host == "" do return {}, .Missing_Host

	if ep.study_uid == "" do return {}, .Missing_Study
	if ep.org_code == "" do return {}, .Missing_Org
	if ep.system_code == "" do return {}, .Missing_System
	if ep.pacs_type == "" do return {}, .Missing_Pacs
	if ep.token == "" do return {}, .Missing_Token
	return ep, .None
}

// percent_decode expands %XX escapes. '+' is left alone: these links carry
// JWT segments and DICOM UIDs, never form-encoded spaces.
percent_decode :: proc(s: string, allocator: mem.Allocator) -> string {
	if !strings.contains_rune(s, '%') do return strings.clone(s, allocator)

	out := strings.builder_make(allocator)
	defer strings.builder_destroy(&out)
	i := 0
	for i < len(s) {
		if s[i] == '%' && i + 2 < len(s) {
			hi, ok1 := hex_val(s[i + 1])
			lo, ok2 := hex_val(s[i + 2])
			if ok1 && ok2 {
				strings.write_byte(&out, hi << 4 | lo)
				i += 3
				continue
			}
		}
		strings.write_byte(&out, s[i])
		i += 1
	}
	return strings.to_string(out)
}

hex_val :: proc(c: u8) -> (v: u8, ok: bool) {
	switch {
	case c >= '0' && c <= '9': return c - '0', true
	case c >= 'a' && c <= 'f': return c - 'a' + 10, true
	case c >= 'A' && c <= 'F': return c - 'A' + 10, true
	}
	return 0, false
}
