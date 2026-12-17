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
- 文件：`core/frame.odin`（`emit_box_primitive` 背景/边框原语发射，约 :1066）
- 问题：操作者反馈工具栏按钮边缘锯齿/粗糙。着色器本身是正确的 1px SDF coverage（`gpu/shaders/ui.hlsl` 的 `saturate(0.5 - d)`），不是硬量化；但发射侧把填充 rect 吸附到物理像素只在「边框宽度为整数物理像素」时才做（`border_width == f32(int(border_width))`）。1 DIP 边框在 125% 显示缩放下是 1.25px、不满足条件；无边框圆角按钮（primary 变体）从来不吸附。分数 DIP 位置（如 26 DIP 高按钮、文本宽累积的 x）在 125% 下落在 x.25/x.5/x.75，各按钮边缘在锐利整像素与半覆盖之间交替，SDF 边框再摊到两行部分 alpha，读作不均匀锯齿（截图缩放另有放大，但原生分辨率下不均匀真实存在）。
- 补丁：去掉整数边框宽的门控——所有非 world_transformed 的 `Draw_Bg`/`Draw_Border` 原语发射前把 rect 四边 `math.round` 吸附到物理像素（沿用既有 mygo Painter.snap 逻辑与防塌陷守卫；布局/命中/裁剪/光标仍看分数 `b.rect`，圆角半径仍保留亚像素由 SDF AA 渲染，文本位置不变）。
- 验收：`odin build src -o:speed -subsystem:windows -out:nautilus-viewer.exe -collection:odui=vendor/odui/src` 退出 0；`odin test src -collection:odui=vendor/odui/src -o:speed` 166/166。强制 125% DPI 临时捕获（`window.odin` 一次性 hack，验证后已还原、diff 为空）对比：无边框 primary 按钮左/上边缘吸附到整数像素（像素差集中在 x≥900 的 primary 按钮与分隔线，`--capture` 目录模式 `D:\Odin\corpus_clin` 1280×800）；100% DPI 下 secondary 按钮边框本就整像素，像素差仅分隔线覆盖变实。
- 文件：`core/outline.odin`（tree cell 竖直 padding 与行 label，`outline_table` 的 `outline-tree-cell` push／`label(...)` 后处理，约 :232/:267）
- 问题：操作者反馈侧栏行文字偏高。逐像素量测（强制 125% 与原生 100% 两种捕获）：行文字 ink 中点仅偏高约 1px@125%/0.5px@100%（基本居中，cell `align = .Center` 本就有效），但 chevron ink 中点偏低 +2.5px@125%/0~+1.5px@100%——文字相对 chevron 的光学线偏高。根因是上条 chevron 放大补丁的副作用：chevron 框 24 DIP 高于 cell 内容高 20 DIP（行高 32 − 上下 padding 各 6），cross_free 为负、align 不偏移，chevron 被贴在内容顶，中心低 2 DIP。
- 补丁：tree cell 竖直 padding 6 → 4 DIP（`padding = {4, 4, 10, 4}`，左 padding 4 不变），内容高恰为 24 DIP 与 chevron 框等高，两者同以行中心居中；另把行 label 改为 canonical 居中写法（`t.size_spec[1] = SIZE_GROW` + `t.text_valign = .Center`，同 `data_widgets` tree_node caption），线盒在满行高内居中、不再依赖父级 align 对 text-height leaf 的居中。
- 验收：`odin build` 退出 0、`odin test` 166/166。`--capture` 目录模式量测：125% 时 chevron ink 偏移 +2.5/+2.0px → −0.5/−1.0px，与文字 −1.0px 对齐；100% 时 chevron 0/+1.5px → −1.0/−0.5px，与文字 −0.5px 对齐。
- 文件：`gpu/shaders/ui.hlsl`（`blend_glyph_or_common` case 0，约 :526）、`gpu/shaders/ui.metal`（`quad_fs` case 0，约 :416）、重新编译的 `gpu/shaders/ui_ps.dxbc`／`ui_vs.dxbc`
- 问题：操作者反馈按钮仍有严重锯齿，且角落像素比填充色更亮。根因在预乘混合：D3D11 blend `Src=ONE / Dest=INV_SRC1_COLOR`（权重取 SV_Target1=`out_color.aaaa`）。原着色器对 `Solid_Or_Gradient` 圆角只把 `out_color.a *= cov`，`rgb` 保持满强度；硬件算成 `dst*(1-cov)+straight`（应为 `+straight*cov`），所有部分覆盖的边缘像素过亮（被 UNORM 目标钳到 1），呈现硬阶梯。`1 DIP` 边框在分数 DPI 下更明显。
- 补丁：`float cov = saturate(0.5 - d); out_color.a *= cov;`，边框 lerp 之后 `out_color.rgb *= cov;`。`.dxbc` 用 fxc 重编（`vendor/odui/tools/build_shaders.bat`，fxc 10.0.26100.0 x64）。以后改 `ui.hlsl` 必须重编字节码，或临时 `ODUI_D3D11_RUNTIME_SHADERS=1` 验证。
- 验收：`odin build` 退出 0。`--capture` 8x 裁剪按钮左上角：修复前角落像素 `2e80ff 2b7dfc 2474f1 2070ec`（比填充 `1f6feb` 更亮），修复后 `153f82 1d62ce 1f6ee8`（bg→填充的单调覆盖斜坡）。组件使用注意事项见 `vendor/odui/USAGE_NOTES.md`。
- 文件：`core/outline.odin`（`outline_table` 的列宽计算与 `push_vlist` 调用，约 :110/:188）
- 问题：overlay 滚动条（6 DIP + 两侧 2 DIP inset）直接画在列表最右 10 DIP 上，行内容（标签文字、hover/选中高亮）延伸到滚动条下方被盖住；操作者截图可见侧栏最右一列文字被滚动条遮住。
- 补丁：列表右侧预留 10 DIP（`SCROLLBAR_W + 2*SCROLLBAR_INSET`）滚动条槽：`push_vlist` 的 `padding = {0, 0, scroll_gutter, 0}`，列宽计算使用 `total_dip - scroll_gutter`，行内容停在滚动条左侧。
- 验收：`odin build` 退出 0、`odin test` 166/166；`--capture` 目录模式显示行高亮与文字在滚动条左侧收住，滚动条位于独立槽内。
- 文件：`core/outline.odin`（`outline_table` 的 `scroll_gutter`、`Outline_State` 与 `push_vlist` 调用，约 :110/:14/:197）
- 问题：① 滚动条预留槽用了 `SCROLLBAR_W + 2*SCROLLBAR_INSET`（10 DIP），而滚动条轨道实际只占 `W + INSET`（8 DIP），多出 2 DIP 死空白；② 应用层由程序改 `selected`（点击窗格同步序列/帧高亮）时，若目标行不在虚拟列表当前窗口内，列表不会滚动，用户看不到任何高亮（选中项在视口外）。
- 补丁：① `scroll_gutter` 改为 `SCROLLBAR_W + SCROLLBAR_INSET`；② `Outline_State` 增加 `revealed`/`prev_view`，在 `push_vlist` 之前发现 `selected` 变化且有上一帧 view 时调用 `vlist_scroll_to_row` 并记录 `revealed`，使新窗口当帧生效（首次帧句柄为 0 时延后一帧重试），`push_vlist` 后保存当前 view。
- 验收：`odin build` 退出 0、`odin test` 166/166；2×2 合成点击左下面板后侧栏自动滚动到并高亮对应序列（`_myct_type=PAN_`），右侧标签面板同步切换（DICOM Tags 110 → 68）。
- 文件：`core/outline.odin`（树单元 chevron 与标签间距）
- 问题：24×24 DIP 的展开箭头盒 + 4 DIP 单元 gap 让箭头图形与文字间留出约 9 DIP 空白。
- 补丁：chevron 盒 24×20 DIP（高度保留 24 的点击区），树单元 `gap` 4→0，无子级占位 16→20 保持层级对齐。
- 文件：`core/status.odin`（`toast` / `Toast_Options`）
- 需求：Nautilus 的复制提示要显示在窗口顶部并使用 success 色调。
- 补丁：`Toast_Options` 增加 `top` 与 `success` 两个可选字段（默认行为不变）。`top` 使用 `Window_Absolute` + 计算后的居中 x（枚举无 Window_Top_Centered），顶部内缩 24 DIP；`success` 把卡片背景换成 `theme.colors.success`、文字换成 `on_primary`。
- 验收：Nautilus 双击标签行后 toast 出现在窗口顶部居中、绿色 success 样式（截图确认）。
- 文件：`core/status.odin`（`toast` 的 success 配色）
- 问题：success toast 是整块不透明绿色填充加 on-primary 文字，遮挡窗格内容。
- 补丁：success 时文字改为 `#67c23a`（`rgb(0x67c23a)`），卡片底色改为 `#e1f3d8`（`rgb(0xe1f3d8)`）。非 success 路径不变。
- 文件：`core/widgets.odin`（`text_input` 新增 `trailing_dip` 参数）、`core/frame.odin`（`text_content_clip` 按内边距裁剪 `text_edit` 文本/选区/光标）、`core/color_well.odin`、`core/data_widgets.odin`（两处按位置传 `loc` 的调用补 `0`）
- 问题：输入框没有尾部内边距，且原先 `emit_glyph_span`/`emit_range_rect`/`emit_caret_rect` 仅按外框 `b.rect` 裁剪，长输入文字仍会跑到框内右端图标下面。
- 补丁：`text_input` 增加 `trailing_dip: f32 = 0`（在 `loc` 之前），右内边距加上该值；`frame.odin` 新增 `text_content_clip` 对 `b.text_edit` 框按 `padding` 内缩裁剪；`widgets.odin` 仅在收到按键/文本输入时才设置 `cx.input.consumed = true`，且鼠标按下先检查 `hit_test` 顶层命中避免抢占浮在右端的清空按钮点击；两个按位置传 `loc` 的调用补传 `0`。Nautilus 标签搜索框用它在框内放清空图标。
