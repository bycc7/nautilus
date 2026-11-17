package nautilus

// `--remote-self-test <link>`: the whole remote path, end to end, without a
// window (spec §6). Prints the index summary, then fetches the first frame
// and decodes it, reporting timings and any failure.

import "core:fmt"
import "core:time"
import remote "remote"

remote_self_test :: proc(link: string) -> int {
	ep, lerr := remote.parse_link(link)
	if lerr != .None {
		fmt.eprintfln("FAIL  链接解析: %s", remote.link_error_text(lerr))
		return 1
	}
	fmt.printfln("link   host=%s study=%s org=%s system=%s pacs=%s",
		ep.host, ep.study_uid, ep.org_code, ep.system_code, ep.pacs_type)

	sw := time.tick_now()
	h, serr := remote.session_open(ep)
	if serr != .None {
		fmt.eprintfln("FAIL  会话建立失败")
		return 1
	}
	defer remote.session_close(h)

	ev := remote.session_wait(h, 20000)
	if ev.kind != .Index_Ready {
		fmt.eprintfln("FAIL  索引: %s", ev.err)
		return 1
	}
	idx := ev.study
	fmt.printfln("index  %s · %s · %d 序列 · %d 帧 · %d ms",
		idx.patient_name, idx.study_desc, len(idx.series), count_images(idx),
		time.duration_milliseconds(time.tick_diff(sw, time.tick_now())))

	if len(idx.series) == 0 || len(idx.series[0].images) == 0 {
		fmt.eprintfln("FAIL  索引里没有图像")
		return 1
	}

	// Fetch every frame of the first series concurrently, as the viewer does.
	series := idx.series[0]
	sw = time.tick_now()
	for img, i in series.images {
		prio := remote.Fetch_Priority.Rest
		if i == 0 do prio = .Visible
		remote.session_request(h, series.uid, img.uid, prio)
	}

	got, failed := 0, 0
	for _ in 0 ..< len(series.images) {
		frame_ev := remote.session_wait(h, 20000)
		if frame_ev.kind != .Frame_Ready {
			failed += 1
			fmt.eprintfln("FAIL  取图: %s", frame_ev.err)
			continue
		}
		got += 1
		if got == 1 {
			frame, derr := remote_frame_from_bytes(frame_ev.bytes,
				idx.study_uid, frame_ev.series_uid, frame_ev.image_uid)
			if frame == nil {
				fmt.eprintfln("FAIL  解码: %s", derr)
				failed += 1
			} else {
				fmt.printfln("decode %dx%d %d-bit %v · %d ms",
					frame.info.cols, frame.info.rows, frame.info.bits_stored,
					frame.info.photometric,
					time.duration_milliseconds(time.tick_diff(sw, time.tick_now())))
				free_uncached_frame(frame)
			}
		}
		delete(frame_ev.bytes)
	}

	elapsed := time.duration_milliseconds(time.tick_diff(sw, time.tick_now()))
	fmt.printfln("fetch  %d/%d 帧 · %d 失败 · %d ms", got, len(series.images), failed, elapsed)

	if failed > 0 do return 1
	fmt.println("REMOTE SELF-TEST OK")
	return 0
}

count_images :: proc(idx: ^remote.Study_Index) -> int {
	n := 0
	for s in idx.series do n += len(s.images)
	return n
}
