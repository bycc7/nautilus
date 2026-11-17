package remote

import "core:fmt"
import "core:testing"

@(test)
dbg_session_steps :: proc(t: ^testing.T) {
	rs := route_server_start(SESSION_INDEX, "DICOMBYTES", 48101)
	defer route_server_stop(rs)
	fmt.printfln("DBG server on %d", rs.port)

	h, err := session_open(Endpoint{host = fmt.aprintf("127.0.0.1:%d", rs.port),
		study_uid = "STUDY", org_code = "o", system_code = "s", pacs_type = "01", token = "tk"})
	fmt.printfln("DBG opened err=%v", err)

	ev := session_wait(h, 5000)
	fmt.printfln("DBG event kind=%v err=%s", ev.kind, ev.err)
	session_close(h)
	fmt.printfln("DBG closed")
}
