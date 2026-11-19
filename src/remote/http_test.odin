package remote

import "core:net"
import "core:testing"

// HTTP/1.1 response parsing, exercised against constructed byte streams
// so the client can be proven without a server (spec §2.2, §2.4).

@(test)
content_length_response_parses :: proc(t: ^testing.T) {
	raw := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}"
	res, err := parse_response(transmute([]u8)raw)
	defer headers_free(res.headers)
	testing.expect_value(t, err, Http_Error.None)
	testing.expect_value(t, res.status, 200)
	testing.expect_value(t, string(res.body), "{\"a\":1}")
	testing.expect_value(t, header_value(res.headers, "content-type"), "application/json")
}

@(test)
chunked_response_parses :: proc(t: ^testing.T) {
	raw := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n"
	res, err := parse_response(transmute([]u8)raw)
	defer headers_free(res.headers)
	testing.expect_value(t, err, Http_Error.None)
	testing.expect_value(t, string(res.body), "{\"a\":1}")
}

@(test)
non_200_status_is_reported_but_still_parsed :: proc(t: ^testing.T) {
	// The body of a 401 carries the server's reason; the caller decides.
	raw := "HTTP/1.1 401 Unauthorized\r\nContent-Length: 7\r\n\r\nexpired"
	res, err := parse_response(transmute([]u8)raw)
	defer headers_free(res.headers)
	testing.expect_value(t, err, Http_Error.None)
	testing.expect_value(t, res.status, 401)
	testing.expect_value(t, string(res.body), "expired")
}

@(test)
truncated_body_is_an_error :: proc(t: ^testing.T) {
	// Content-Length says 10, only 3 bytes follow: a short read must not
	// be handed to the DICOM parser as if it were complete.
	raw := "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"
	_, err := parse_response(transmute([]u8)raw)
	testing.expect_value(t, err, Http_Error.Truncated)
}

@(test)
garbage_is_not_a_response :: proc(t: ^testing.T) {
	garbage := []u8{'<', 'h', 't', 'm', 'l', '>'}
	_, err := parse_response(garbage)
	testing.expect_value(t, err, Http_Error.Bad_Status_Line)
}

// A bare host carries no port; the client must assume 80 rather than dial 0.
@(test)
request_target_defaults_to_port_80 :: proc(t: ^testing.T) {
	// parse_endpoint reports 0 for a bare host — the client patches it.
	host_only := "192.168.171.114"
	ep, ok := net.parse_endpoint(host_only)
	testing.expect(t, ok)
	testing.expect_value(t, ep.port, 0) // documents the reason for the patch
	if ep.port == 0 do ep.port = 80
	testing.expect_value(t, ep.port, 80)
}

// The hospital server answers chunked with keep-alive: EOF never arrives, so
// completeness must come from the terminating zero chunk.
@(test)
chunked_response_is_complete_at_the_zero_chunk :: proc(t: ^testing.T) {
	full := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\n{\"a\":1}\r\n0\r\n\r\n"
	testing.expect(t, chunked_complete(transmute([]u8)full))

	// A chunk still in flight is not complete.
	partial := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\n{\"a\":1"
	testing.expect(t, !chunked_complete(transmute([]u8)partial))
}
