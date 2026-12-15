package nautilus

// odu top instrument bar (P6 follow-up): brand, open actions, layout switch,
// window/level + transform + preset groups, and the two panel toggles. This
// is the odui port of the skald `topbar` (deleted in P7); button ids mirror
// the old 0x7B00..0x7B0F range so the Msg set stays identical.
//
// Buttons that map to a key mirror the shortcut in the label, as before.

import "core:fmt"
import odui_core "odui:core"
import oui "odui:ui"

// TB_ID_BASE keeps the toolbar's salt range clear of the inspector (0x7A00)
// and the remote dialog (0x7C00). odui salts are per-label box ids, so the
// only requirement is that no two live surfaces share one.
TB_ID_BASE :: 0x7B00

// odu_toolbar_button is one chrome button. `active` tints the face and the
// label the way the old tbtn did (surface + primary).
odu_toolbar_button :: proc(
	cx: ^oui.Context,
	label: string,
	m: Msg,
	id: int,
	active := false,
) {
	resp := oui.button(cx, label, {
		salt       = TB_ID_BASE + uintptr(id),
		height_dip = 26,
		pad_x_dip  = Maybe(f32)(6),
		variant    = active ? .Primary : .Secondary,
	})
	if resp.clicked {
		odu_send(g_start_ptr, m)
	}
}

// odu_toolbar is the whole bar. Height and spacing match the skald topbar
// (40 DIP, 6 DIP padding, 6 DIP gaps).
odu_toolbar :: proc(cx: ^oui.Context, s: ^App_State) {
	layout_label := "1x1"
	switch s.layout {
	case .Single: layout_label = "1x1"
	case .Two:    layout_label = "1x2"
	case .Quad:   layout_label = "2x2"
	}

	if oui.row(cx, {size = {oui.fill(1), odui_core.size_fixed(40)}, gap = 6,
	                pad = {6, 6, 6, 6}, align = .Center,
	                bg = cx.theme.colors.bg}) {
		oui.text(cx, "NAUTILUS", {size = cx.theme.metrics.font_body, weight = 700})

		odu_toolbar_button(cx, "打开文件", Msg{kind = .Open_Dialog}, 0)
		odu_toolbar_button(cx, "打开目录", Msg{kind = .Open_Directory}, 1)
		odu_toolbar_button(cx, fmt.tprintf("布局 %s", layout_label), Msg{kind = .Layout_Cycle}, 3)

		vp := vp_active(s)
		odu_toolbar_button(cx, "反相", Msg{kind = .Invert}, 4, vp != nil && vp.window.invert)
		odu_toolbar_button(cx, "翻转 H", Msg{kind = .Flip_H}, 5, vp != nil && vp.flip_h)
		odu_toolbar_button(cx, "翻转 V", Msg{kind = .Flip_V}, 6, vp != nil && vp.flip_v)
		odu_toolbar_button(cx, "旋转", Msg{kind = .Rotate}, 7)
		odu_toolbar_button(cx, "重置", Msg{kind = .Reset_Window}, 8)

		// Cine: Space toggles it; the label carries the live fps so the
		// playback rate is visible without a separate control.
		cine_label := s.cine.playing ? fmt.tprintf("暂停 %d fps", s.cine.fps) : "播放"
		odu_toolbar_button(cx, cine_label, Msg{kind = .Toggle_Cine}, 10, s.cine.playing)

		// Measurement tools: click to arm, click again to disarm. Armed tools
		// take the left button, so no modifier chord is needed.
		odu_toolbar_button(cx, "长度", Msg{kind = .Set_Tool, row = int(Tool.Length)}, 11,
			s.tool == .Length)
		odu_toolbar_button(cx, "角度", Msg{kind = .Set_Tool, row = int(Tool.Angle)}, 12,
			s.tool == .Angle)
		odu_toolbar_button(cx, "删除", Msg{kind = .Set_Tool, row = int(Tool.Erase)}, 13,
			s.tool == .Erase)

		oui.flex(cx, 1)

		// Sidebar and inspector are the two panels, so their toggles sit
		// together on the right. Always visible: with a panel hidden this
		// (or its chord) is the way back.
		odu_toolbar_button(cx, "缩略图", Msg{kind = .Toggle_Sidebar}, 2, s.sidebar_open)
		odu_toolbar_button(cx, "标签面板", Msg{kind = .Toggle_Inspector}, 9, s.inspector.open)
	}
}
