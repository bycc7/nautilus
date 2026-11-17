package nautilus

// Top instrument bar (design g1-a): brand, open actions, layout switch,
// window/level + transform + preset groups, and the inspector toggle.
// Buttons that map to a key mirror the shortcut in the label.

import "core:fmt"
import rl "../vendor/skald"

// Toolbar button ids are explicit: auto-derived ids depend on builder
// call order and can collide with other widgets (the canvas resolves one
// per panel), and a collision makes the z-aware hit test drop the click.
//
// This range (0x7B00..0x7B0F) belongs to the toolbar alone. Another surface
// reusing it doesn't just lose clicks — Skald resets the state of whichever
// widget's kind no longer matches, so a colliding text field had its caret
// zeroed every frame.
TB_ID_BASE :: 0x7B00

@(private)
tbtn :: proc(ctx: ^rl.Ctx(Msg), label: string, m: Msg, id: int, active: bool = false) -> rl.View {
	th := ctx.theme
	bg := active ? th.color.surface : rl.rgb(0x131822)
	fg := active ? th.color.primary : th.color.fg
	body := rl.row(
		rl.text(label, fg, th.font.size_xs),
		height = scl(26),
		padding = th.spacing.sm,
		bg = bg,
		radius = th.radius.sm,
		cross_align = .Center,
	)
	return rl.clickable(ctx, body, m, id = rl.Widget_ID(TB_ID_BASE + id))
}

topbar :: proc(ctx: ^rl.Ctx(Msg), s: ^App_State) -> rl.View {
	th := ctx.theme
	layout_label := "1x1"
	switch s.layout {
	case .Single: layout_label = "1x1"
	case .Two:    layout_label = "1x2"
	case .Quad:   layout_label = "2x2"
	}

	return rl.row(
		rl.text("NAUTILUS", th.color.fg, th.font.size_sm),
		tbtn(ctx, "打开文件", Msg{kind = .Open_Dialog}, 0),
		tbtn(ctx, "打开目录", Msg{kind = .Open_Directory}, 1),
		tbtn(ctx, fmt.tprintf("布局 %s", layout_label), Msg{kind = .Layout_Cycle}, 3),
		tbtn(ctx, "反相", Msg{kind = .Invert}, 4, vp_active(s).window.invert),
		tbtn(ctx, "翻转 H", Msg{kind = .Flip_H}, 5, vp_active(s).flip_h),
		tbtn(ctx, "翻转 V", Msg{kind = .Flip_V}, 6, vp_active(s).flip_v),
		tbtn(ctx, "旋转", Msg{kind = .Rotate}, 7),
		tbtn(ctx, "重置", Msg{kind = .Reset_Window}, 8),
		// Cine: Space toggles it; the label carries the live fps so the
		// playback rate is visible without a separate control.
		tbtn(ctx, s.cine.playing ? fmt.tprintf("暂停 %d fps", s.cine.fps) : "播放",
			Msg{kind = .Toggle_Cine}, 10, s.cine.playing),
		// Measurement tools: click to arm, click again to disarm. Armed
		// tools take the left button, so no modifier chord is needed.
		tbtn(ctx, "长度", Msg{kind = .Set_Tool, row = int(Tool.Length)}, 11,
			s.tool == .Length),
		tbtn(ctx, "角度", Msg{kind = .Set_Tool, row = int(Tool.Angle)}, 12,
			s.tool == .Angle),
		tbtn(ctx, "删除", Msg{kind = .Set_Tool, row = int(Tool.Erase)}, 13,
			s.tool == .Erase),
		rl.flex(1, rl.spacer(0)),
		// Sidebar and inspector are the two panels, so their toggles sit
		// together on the right. Always visible: with the tree hidden this
		// (or Ctrl+S) is the way back, since the tree's own collapse button
		// goes with it.
		tbtn(ctx, "缩略图", Msg{kind = .Toggle_Sidebar}, 2, s.sidebar_open),
		tbtn(ctx, "标签面板", Msg{kind = .Toggle_Inspector}, 9, s.inspector.open),
		width = 0,
		height = scl(40),
		padding = th.spacing.sm,
		spacing = th.spacing.xs,
		cross_align = .Center,
	)
}
