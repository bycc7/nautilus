package remote

// A minimal HTTP/1.1 client over core:net: enough for the two hospital
// endpoints (a JSON index and a per-instance DICOM download). No TLS —
// this build has no TLS module, which is why the spec limits the feature
// to plain http.

import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

Http_Error :: enum u8 {
	None,
	Bad_Status_Line,
	Bad_Headers,
	Truncated,
	Connect,
	Send,
	Recv,
	Timeout,
	Bad_Url,
}

Http_Response :: struct {
	status:  int,
	headers: [][2]string, // lowercase names, as received (minus the CRLF)
	body:    []u8,
}

// header_value looks a header up case-insensitively; "" when absent.
header_value :: proc(headers: [][2]string, name: string) -> string {
	for h in headers {
		if strings.equal_fold(h[0], name) do return h[1]
	}
	return ""
}

// parse_response decodes a complete response buffer: status line, headers,
// then either a Content-Length body or a chunked one.
//
// A short Content-Length body is Truncated rather than accepted: handing a
// partial .dcm to the parser would surface as a mysterious decode error
// instead of "the download was cut".
parse_response :: proc(raw: []u8, allocator := context.allocator) -> (res: Http_Response, err: Http_Error) {
	head_end := find_double_crlf(raw)
	if head_end < 0 do return {}, .Bad_Status_Line
	head := string(raw[:head_end])
	rest := raw[head_end + 4:]

	// Status line: "HTTP/1.1 200 OK"
	line_end := strings.index_byte(head, '\r')
	status_line := head
	if line_end >= 0 do status_line = head[:line_end]
	parts := strings.fields(status_line, context.temp_allocator)
	if len(parts) < 2 || !strings.has_prefix(parts[0], "HTTP/") do return {}, .Bad_Status_Line
	code, ok := strconv.parse_int(parts[1])
	if !ok do return {}, .Bad_Status_Line
	res.status = code

	// Headers. The caller owns them on success; on failure we free them
	// here, once — the earlier `defer` plus per-branch deletes double-freed.
	headers: [dynamic][2]string
	if line_end >= 0 {
		header_block := head[line_end + 1:]
		for line in strings.split_iterator(&header_block, "\r\n") {
			if line == "" do continue
			colon := strings.index_byte(line, ':')
			if colon <= 0 {
				headers_free(headers[:])
				return {}, .Bad_Headers
			}
			name := strings.trim_space(line[:colon])
			val := strings.trim_space(line[colon + 1:])
			// Header names are freed by whoever frees the response, so they
			// must come from the same allocator as `headers` itself. Handing
			// out a temp-allocated name and deleting the slice on the heap
			// is a free of a pointer the heap never issued — on a worker
			// thread it faults immediately.
			append(&headers, [2]string{strings.to_lower(name, allocator), val})
		}
	}
	res.headers = headers[:]

	// Body: chunked wins over Content-Length when both are present.
	if strings.contains(header_value(res.headers, "transfer-encoding"), "chunked") {
		body, berr := decode_chunked(rest)
		if berr != .None {
			headers_free(headers[:])
			return {}, berr
		}
		res.body = body
		return res, .None
	}

	if cl := header_value(res.headers, "content-length"); cl != "" {
		n, ok := strconv.parse_int(cl)
		if !ok || n < 0 {
			headers_free(headers[:])
			return {}, .Bad_Headers
		}
		if len(rest) < n {
			headers_free(headers[:])
			return {}, .Truncated
		}
		res.body = rest[:n]
		return res, .None
	}

	// No length information: take what arrived.
	res.body = rest
	return res, .None
}

// decode_chunked reassembles a chunked body. The trailing CRLF after each
// chunk's data is part of the framing, not the payload.
decode_chunked :: proc(raw: []u8) -> (body: []u8, err: Http_Error) {
	out: [dynamic]u8
	i := 0
	for {
		line_end := find_crlf(raw, i)
		if line_end < 0 {
			delete(out)
			return nil, .Truncated
		}
		size_str := strings.trim_space(string(raw[i:line_end]))
		// A chunk extension (";name=value") is legal; ignore it.
		if semi := strings.index_byte(size_str, ';'); semi >= 0 do size_str = size_str[:semi]
		size, ok := strconv.parse_int(size_str, 16)
		if !ok || size < 0 {
			delete(out)
			return nil, .Bad_Headers
		}
		i = line_end + 2
		if size == 0 {
			// Trailer section, then done.
			return out[:], .None
		}
		if i + size > len(raw) {
			delete(out)
			return nil, .Truncated
		}
		append(&out, ..raw[i:i + size])
		i += size
		// Skip the CRLF that terminates the chunk data.
		if i + 1 < len(raw) && raw[i] == '\r' && raw[i + 1] == '\n' do i += 2
	}
}

find_crlf :: proc(raw: []u8, from: int) -> int {
	for i in from ..< len(raw) - 1 {
		if raw[i] == '\r' && raw[i + 1] == '\n' do return i
	}
	return -1
}

find_double_crlf :: proc(raw: []u8) -> int {
	for i in 0 ..< len(raw) - 3 {
		if raw[i] == '\r' && raw[i + 1] == '\n' && raw[i + 2] == '\r' && raw[i + 3] == '\n' do return i
	}
	return -1
}

// ---------------------------------------------------------------------------
// Request construction and the socket path.

// http_get performs one GET and returns the parsed response. `timeout` is
// per-operation (connect, send, receive).
http_get :: proc(host, path: string, headers: []Header,
	timeout := 10 * time.Second, allocator := context.allocator) -> (res: Http_Response, err: Http_Error) {
	endpoint, ok := net.parse_endpoint(host)
	if !ok do return {}, .Bad_Url
	// A bare host ("192.168.171.114") parses with port 0, which dials
	// nowhere. The hospital links never carry a port, so default to 80.
	if endpoint.port == 0 do endpoint.port = 80

	sock, cerr := net.dial_tcp_from_endpoint(endpoint)
	if cerr != nil do return {}, .Connect
	defer net.close(sock)

	// Per-receive timeout: without it a stalled server parks a fetch
	// thread forever. Windows/posix both accept a Duration here.
	_ = net.set_option(sock, .Receive_Timeout, timeout)

	// Request.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "GET ")
	strings.write_string(&sb, path)
	strings.write_string(&sb, " HTTP/1.1\r\nHost: ")
	strings.write_string(&sb, host)
	strings.write_string(&sb, "\r\nConnection: close\r\n")
	for h in headers {
		strings.write_string(&sb, h.name)
		strings.write_string(&sb, ": ")
		strings.write_string(&sb, h.value)
		strings.write_string(&sb, "\r\n")
	}
	strings.write_string(&sb, "\r\n")
	req := strings.to_string(sb)

	if _, serr := net.send_tcp(sock, transmute([]u8)req); serr != nil do return {}, .Send

	// Read until the peer closes (Connection: close), bounded.
	buf: [dynamic]u8
	chunk: [64 * 1024]u8
	for {
		n, rerr := net.recv_tcp(sock, chunk[:])
		if n > 0 do append(&buf, ..chunk[:n])
		if rerr != nil {
			// Connection_Closed is the normal end for Connection: close.
			if rerr == .Connection_Closed {
				break
			}
			if rerr == .Would_Block {
				delete(buf)
				return {}, .Timeout
			}
			delete(buf)
			return {}, .Recv
		}
		if n == 0 do break
	}
	if len(buf) == 0 {
		delete(buf)
		return {}, .Recv
	}
	parsed, perr := parse_response(buf[:], allocator)
	// `res.body` slices `buf`; the caller owns the body and frees it, so it
	// must be its own allocation. Handing out a slice of the read buffer
	// made the caller free a pointer the heap never issued — an immediate
	// fault on a worker thread, and a silent heap corruption on the main
	// one.
	if parsed.body != nil {
		owned := make([]u8, len(parsed.body), allocator)
		copy(owned, parsed.body)
		parsed.body = owned
	}
	delete(buf)
	return parsed, perr
}

Header :: struct {
	name:  string,
	value: string,
}

// headers_free releases a parsed header list. The slice and each lowercased
// name are separate allocations — `delete(res.headers)` alone left one
// string per header behind on every response.
headers_free :: proc(headers: [][2]string, allocator := context.allocator) {
	if headers == nil do return
	for h in headers do delete(h[0], allocator)
	delete(headers, allocator)
}
