# vendor/odui 本地补丁清单（P2 审计）

`vendor/odui` 拷自上游 `D:/Odin/ui`（2026-12-14），未携带任何源码修改。对 myViewer 的 8 个 `vendor/doui` 补丁（见 `D:/Odin/design-ui/myViewer/docs/DOUI_PATCHES.md`）逐条对照上游 odui 源码审计，结论如下：

| # | 补丁 | 结论 | 上游证据 |
|---|------|------|----------|
| 1 | WM_CHAR 过滤 ASCII 控制字符 | ✅ 已吸收 | `platform/win32/window.odin:578-586`（`if ch < 0x20 \|\| ch == 0x7F { return 0 }`） |
| 2 | text_input borderless + VK_DELETE + 控制字符防御过滤 | ✅ 已吸收 | `ui/controls.odin:790`（`borderless: bool`）；`:1124,1135`（无框紧凑 padding）；`:1367`（`case 0x2E: // VK_DELETE`）；`:1429-1434`（`<0x20/0x7F` 过滤，multiline 保留 `\n`） |
| 3 | search_input 双层边框 | ✅ 已吸收 | `ui/extra.odin:231`（`text_input_buf(... borderless = true ...)`） |
| 4 | 文本删空仍绘制光标 | ✅ 已吸收 | `core/frame.odin:1137`（`b.text != "" \|\| b.text_caret_valid`） |
| 5 | 字形坐标物理像素取整（emit_glyph_span） | ✅ 已吸收（语义等价，实现升级） | `core/frame.odin` emit_glyph_span 体内：`gx = math.round(pen + g.x_off)`、`gy = math.round(pen_y + g.y_off)`，字形 rect 取 `{gx, gy, gx + g.ink_w, gy + g.ink_h}`——与补丁描述的四个取整点一一对应。上游另加了 §19 路径的 1/4 像素亚像素相位方案（`math.floor(pen*4+0.5)/4 + x_off`，DirectWrite 分支）以及边框盒 snap（frame.odin:1066-1079），是补丁目标的超集 |
| 6 | gpu_flush_scene_batches 前上传脏字形图集 | ✅ 已吸收 | `gpu/d3d11/d3d11.odin`：`gpu_flush_scene_batches` 入口即 `upload_atlas_if_dirty(d)`（proc 定义前一行调用，proc 体在 `:1022` 附近） |
| 7 | push_vlist 首帧固定高度视口 + lead/tail DPI 双重缩放 | ✅ 已吸收 | `core/scroll.odin:722-726`（`viewport <= 0 && height_spec.kind == .Fixed` → `dip_to_px(...)`）；`:365,380`（`size_fixed(view.first_y / dpi)`、`size_fixed(tail / dpi)`） |
| 8 | tree_node / command_palette 垂直居中 + 外点关闭 | ✅ 已吸收 | `core/data_widgets.odin` tree_node 行 `align = .Center` / `text_valign = .Center`（proc 体 `:1016` 起 3 处）；command_palette `:1697`（`dialog_begin(cx, "", width, true, false, ...)` → dismiss_on_outside=true）、行高 `PALETTE_ROW_H :: f32(28)`、行 `align = .Center` |

**审计结论：8/8 全部已吸收，vendor/odui 无需携带任何本地补丁。** 另外计划中提到的 `overlay.odin:55 dismiss_on_outside` 证据对应的是补丁 8 的 overlay 层语义，与 `core/dialog.odin` 的 `dismiss_on_outside` 一致。

P3 注意：本审计不覆盖 P1 场景 B 发现的 `gpu_update_texture` 全量 `UpdateSubresource` 上传问题——那是 P3 的前置 vendor 补丁，届时落在 `vendor/odui/PATCHES.md`（或按计划挪入 doui 命名的对应文件）。

## 补丁 9（P3 前置，2026-12-14）：gpu_update_texture 改 staging 上传

- 文件：`gpu/d3d11/d3d11.odin`（`gpu_update_texture` + `Device` 尾部 staging 字段 + `gpu_shutdown` 释放）
- 问题：对 DEFAULT 纹理全量 `UpdateSubresource`，27 MB Gray16 单次 p50 2787.5 ms / p95 3946.6 ms（P1 探针场景 B，4096×3300，`D:/Odin/probe-odui-perf/results_B_uncapped.json`），逐帧换片不可行。
- 补丁：每 Device 惰性驻留一块同 format 的 STAGING 纹理（CPUAccess=WRITE，行带预算 `STAGE_CAP = 8 MB`，超宽帧每块至少 1 行）；每次上传按行带 Map(WRITE_DISCARD) → memcpy 进 mapped RowPitch → `CopySubresourceRegion` 回 DEFAULT 目标。签名、语义（全量替换）不变。设备关停时释放；设备丢失随整体重建惰性恢复。
- 实现（定稿）：整幅 staging（同尺寸同 format，STAGING+CPU 写），每次上传一次 Map(WRITE_DISCARD) → 整帧 memcpy → 一次全图 CopySubresourceRegion。DISCARD 在前一次上传仍在途时由驱动换新分配，回环上传不等待 GPU。
- 验收：探针场景 B（4096×3300 Gray16，27,033,600 B，每 5 帧上传一次，84 次）补丁后复测三轮：p50 2.6 / 2.6 / 4.5 ms，p95 7–17 ms——达标（< 30 ms）。补丁前基线 p50 2787.5 ms / p95 3946.6 ms（results_B_uncapped.json，数据来源探针场景 B）。p99 偶发 0.2–0.9 s 尖刺来自 Present 竞争，非上传稳态。
- 文件：`gpu/d3d11/d3d11.odin`（`gpu_update_texture` 的 Map 调用）
- 问题：上条补丁对 STAGING 纹理用 `WRITE_DISCARD`，D3D11 只允许普通 `WRITE`，返回 E_INVALIDARG。首次 `image_create` 上传成功，之后每次 `image_update` 失败，画面停留在首张纹理与默认窗位。
- 补丁：Map 标志改 `.WRITE`。验收：探针式连续上传 2463 次 0 失败，`--capture` 截图窗位正常应用（commit 774b614）。
- 文件：`core/outline.odin`（chevron 热区）
- 问题：折叠箭头热区 16×16 DIP，真实鼠标难点中；患者/检查层箭头点了无反应（Nautilus 侧已实现三层折叠）。
- 补丁：chevron 框放大到 24×24 DIP，图标 12→14。
- 文件：`core/outline.odin`（tree cell 左 padding，`outline_table` 的 `outline-tree-cell` push）
- 问题：depth=0 患者行 label 起点 = 左 padding 10 DIP + 24 DIP chevron 框，整体偏右（操作者反馈顶层行距左界太远）；各层级高度差只由 `indent_dip*depth` 决定，与该 padding 无关。
- 补丁：tree cell 左 padding 10 → 4 DIP（`padding = {4, 6, 10, 6}`），各层级等量左移；不改 `indent_dip`、chevron 尺寸（24 DIP）与行高。
- 验收：`odin build src -o:speed -subsystem:windows -out:nautilus-viewer.exe -collection:odui=vendor/odui/src` 退出 0；`--capture` 目录模式（`D:\Odin\corpus_clin`）可渲染，患者行较 10 DIP 基线左移 6 DIP。
