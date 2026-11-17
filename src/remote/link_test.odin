package remote

import "core:testing"

// The two link shapes the hospital hands out (spec §2.1). Values are
// owned by the Endpoint (cloned into the caller's allocator).

HTTP_LINK :: "http://192.168.171.114/pacsviewer/study-viewer?studyUid=B20C&userId=u1&userName=tcl&purview=1&orgCode=2311211&token=eyJhbGciOiJIUzI1NiJ9.sig&systemCode=holographic&pacsType=01"

VIEWER_LINK :: "lwbsviewer://?eventName=OpenImage&actionType=openStudy&ip=192.168.171.114&orgCode=2311211&pacsType=01&purview=1&studyUid=B20C&systemCode=pacs-ris-mgt&token=eyJ.sig&userId=u1&userName=tcl&studyDate=2026-05-11&locked=false"

@(test)
http_link_parses_to_endpoint :: proc(t: ^testing.T) {
	ep, err := parse_link(HTTP_LINK, context.temp_allocator)
	testing.expect_value(t, err, Link_Error.None)
	testing.expect_value(t, ep.host, "192.168.171.114")
	testing.expect_value(t, ep.study_uid, "B20C")
	testing.expect_value(t, ep.org_code, "2311211")
	testing.expect_value(t, ep.system_code, "holographic")
	testing.expect_value(t, ep.pacs_type, "01")
	testing.expect_value(t, ep.token, "eyJhbGciOiJIUzI1NiJ9.sig")
	// Unknown keys are ignored, not errors.
	testing.expect_value(t, ep.user_id, "u1")
}

@(test)
viewer_link_takes_host_from_ip :: proc(t: ^testing.T) {
	ep, err := parse_link(VIEWER_LINK, context.temp_allocator)
	testing.expect_value(t, err, Link_Error.None)
	// lwbsviewer:// has no authority; the host lives in the ip param.
	testing.expect_value(t, ep.host, "192.168.171.114")
	testing.expect_value(t, ep.study_uid, "B20C")
	testing.expect_value(t, ep.system_code, "pacs-ris-mgt")
}

@(test)
missing_required_param_is_a_named_error :: proc(t: ^testing.T) {
	_, err := parse_link("http://h/p?orgCode=1&systemCode=s&pacsType=01&token=t", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_Study)

	_, err = parse_link("http://h/p?studyUid=1&systemCode=s&pacsType=01&token=t", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_Org)

	_, err = parse_link("http://h/p?studyUid=1&orgCode=o&pacsType=01&token=t", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_System)

	_, err = parse_link("http://h/p?studyUid=1&orgCode=o&systemCode=s&token=t", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_Pacs)

	_, err = parse_link("http://h/p?studyUid=1&orgCode=o&systemCode=s&pacsType=01", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_Token)
}

@(test)
scheme_gates :: proc(t: ^testing.T) {
	_, err := parse_link("", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Empty)

	_, err = parse_link("ftp://h/p?studyUid=1", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Bad_Scheme)

	// https is recognised but unsupported: the build has no TLS.
	_, err = parse_link("https://h/p?studyUid=1", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Tls_Unsupported)

	// lwbsviewer without an ip param has no host to talk to.
	_, err = parse_link("lwbsviewer://?studyUid=1&orgCode=o&systemCode=s&pacsType=01&token=t", context.temp_allocator)
	testing.expect_value(t, err, Link_Error.Missing_Host)
}

@(test)
percent_encoded_values_decode :: proc(t: ^testing.T) {
	ep, err := parse_link(
		"http://h/p?studyUid=B%20C&orgCode=o&systemCode=s&pacsType=01&token=a%2Fb",
		context.temp_allocator)
	testing.expect_value(t, err, Link_Error.None)
	testing.expect_value(t, ep.study_uid, "B C")
	testing.expect_value(t, ep.token, "a/b")
}
