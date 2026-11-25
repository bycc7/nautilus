# vendor/dicom 维护说明

`vendor/dicom/` 是 `D:/Odin/odin-dcm/dicom/` 的逐字副本（2026-11-24 起 `diff -rq` 为空，
没有任何本地补丁）。本文件记录同步状态、归属判断与升级步骤。

## 结论：显示问题的归属

Tag 表曾把 `(0010,21C0)`、`(0028,0002)`、`(0028,0010)`、`(0028,0100)`、`(0045,0301)`、`(200B,xxxx)`、`(6000,xxxx)`、`(7FE0,0010)` 等显示成 `<N bytes>`。

**这不是解析库的缺陷。** 取证：

```
$ D:/Odin/odin-dcm/dcmvalues.exe <file> | grep 0028,0010
VAL  0  0028,0010  US  N:711
```

解析库正确解出了 `US = 711`。问题在显示层：`extract_tag_rows` 只走文本路径，数值 VR（US/UL/SS/SL/FL/FD）拿不到文本就落进 `<N bytes>` 兜底分支。

修复在**应用侧**（`src/tag_display.odin` 的 `format_element_value`），不需要改解析库。

## 本地改动与归属

**当前没有本地改动。** `diff -rq vendor/dicom D:/Odin/odin-dcm/dicom` 为空；历史上需要人工合并的
`document_open_file_opts`（目录扫描时提前停在 PixelData 之前）已在上游实现，应用直接调用。

归属原则：Tag 表的显示问题改应用侧 `src/tag_display.odin`；渲染管线的缺陷必须回
`odin-dcm` 修，再整目录覆盖副本，不在 `vendor/` 里打补丁。实例：`render_rgb8` 的 YBR→RGB
与「窗只作用于亮度」修复上移到上游提交 `5a8b848`，副本随之同步。

## 升级步骤

```bash
# 1. 确认上游状态与当前差异
cd D:/Odin/odin-dcm && git status --short
cd D:/Odin/Nautilus
diff -rq vendor/dicom D:/Odin/odin-dcm/dicom   # 预期为空；有输出说明副本被改过

# 2. 整目录覆盖（无本地补丁需要合并）
rm -rf vendor/dicom
cp -r D:/Odin/odin-dcm/dicom vendor/dicom

# 3. 验证
odin test vendor/dicom -o:speed
odin build src -o:speed -out:nautilus-viewer.exe
odin test src -o:speed
```

若库本身需要修：先在 `D:/Odin/odin-dcm` 改、加回归测试、跑 `python tools/verify.py`，提交后再
执行上面的覆盖。不要只在副本里改，否则下次同步必然丢补丁。

## 标签名

Tag 面板的关键词来自库 API `dicom.tag_keyword(tag)`（含 50xx/60xx 等掩码族），应用侧不再维护
关键字表：`src/tag_keywords.odin`（5,088 条精确条目 + 88 条 repeaters）已于 2026-11-20 删除
（提交 `f933500`），改用上游字典。`src/tag_display.odin` 的 `format_element_value` 只负责把值
格式化成文本；数值 VR 的覆盖范围见下节。

## 显示层自检命令

`--dump-tags` 用与 Tag 表完全相同的格式化路径打印所有根元素，可直接与 `dcmvalues` 对照：

```bash
./nautilus-viewer.exe --dump-tags "D:/Odin/odin-dcm/Dcm/<file>.dcm" | grep 0028
# (0028,0010) US Rows            711
# (0028,0011) US Columns         768
# (0028,0100) US BitsAllocated   16
```

对照上游：

```bash
D:/Odin/odin-dcm/dcmvalues.exe "<same file>" | grep 0028,0010
# VAL  0  0028,0010  US  N:711
```

两者一致即显示层正确。**若不一致**，先判断是哪一侧：

| 现象 | 归属 |
| --- | --- |
| `dcmvalues` 值对，`--dump-tags` 显示 `<N bytes>` 或错值 | 应用侧 `format_element_value` |
| `dcmvalues` 本身就错 | 解析库，需要修 `vendor/dicom` |

## 数值 VR 的覆盖范围

`format_element_value` 按顺序尝试：序列 → 封装 → 数值 → 文本 → 字节数。

数值覆盖 `US UL UV SS SL SV FL FD`。**多态 VR**（`US_SS`、`US_OW`）刻意不处理：真实类型取决于传输语法，猜错会打印垃圾值；调用方须先 `resolve_vr`。

多值元素用 `\` 分隔，超过 8 个时追加 `\…(N)`。

## 已知未覆盖

- 序列只展开**第一个 item** 的元素（足够看清结构，避免大序列撑爆列表）
- 嵌套序列（序列里的序列）不递归，子行 `is_sequence` 为真但无子行可展开
- `(7FE0,0010)` PixelData 显示为 `<N bytes, encapsulated>`，这是设计意图，不解析像素

## 2026-11-24 同步记录

上游本次带进来的提交：`4080a3b`（J2K Tier-1 强制内联）、`1cea7e8`（Item 分片的原生像素）、
`4dba247` 与 `fb40e93`（显示管线 oracle；修 J2K 彩色偏绿、1-bit 只用 1/8 数据、原生 4:2:2
忽略调窗、16 位索引与分段调色板被拒）。`render_palette8` 新增 `index_bytes` 形参，`Palette`
新增 `owned` / `order` 与 `palette_destroy`。

应用侧随之迁移（`src/loader.odin`、`frame_cache.odin`、`decode_pool.odin`、`update.odin`）：改用
上游 `palette_lut`、删掉两个本地调色板读取函数、把三条帧缓冲释放路径收拢为
`frame_release_buffers`（顺带修掉 15 条调色板泄漏），并把 1-bit 解包改为 PS3.5 8.1.1 的
LSB 先行。

上游另新增：顶层元素头被文件末尾截断时按尾部杂散字节处理并记
`Warning_Kind.Trailing_Bytes`（现场 `510.dcm`：PixelData 后多 4 字节，此前整层打不开）。
验证：`diff -rq vendor/dicom D:/Odin/odin-dcm/dicom` 为空、`odin test vendor/dicom` 83/83、
`odin test src` 207/207（空闲机器）、上游 `verify.py` 14/14、新语料结构/值对账 9,687/9,687
（0 skipped）、显示 oracle 9,686 PASS，`--dump-rgba` 对 `510.dcm` 成功输出 RGBA8。
