# vendor/dicom 维护说明

`vendor/dicom/` 是 `D:/Odin/odin-dcm/dicom/` 的副本。本文件说明**本地改动**与**升级步骤**，避免下次同步时丢掉补丁。

## 结论：显示问题的归属

Tag 表曾把 `(0010,21C0)`、`(0028,0002)`、`(0028,0010)`、`(0028,0100)`、`(0045,0301)`、`(200B,xxxx)`、`(6000,xxxx)`、`(7FE0,0010)` 等显示成 `<N bytes>`。

**这不是解析库的缺陷。** 取证：

```
$ D:/Odin/odin-dcm/dcmvalues.exe <file> | grep 0028,0010
VAL  0  0028,0010  US  N:711
```

解析库正确解出了 `US = 711`。问题在显示层：`extract_tag_rows` 只走文本路径，数值 VR（US/UL/SS/SL/FL/FD）拿不到文本就落进 `<N bytes>` 兜底分支。

修复在**应用侧**（`src/tag_display.odin` 的 `format_element_value`），不需要改解析库。

## 本地对 vendor/dicom 的改动

用 `diff -rq vendor/dicom ../odin-dcm/dicom` 查看。当前仅两处：

| 文件 | 改动 | 原因 |
| --- | --- | --- |
| `document.odin` | 增加 `document_open_file_opts(doc, path, stop_before_tag)` 透传 | 目录扫描时提前停在 PixelData 之前，跳过 26 MB 负载的遍历 |
| `document_test.odin` | 对应新增测试 | 覆盖 stop_before_tag |

`document_open_file_opts` 是上游 `document_open_file` 的可选参数版本，行为在传 `Tag{}` 时与上游完全一致。

**除此之外，`render.odin` / `render_test.odin` 必须与上游逐字一致。**
YBR→RGB 转换与「窗只作用于亮度」曾经只存在于本副本里，属于改错了地方：
`render_rgb8` 是库的公共 API，缺陷在库里。修复已上移到 `odin-dcm`
（提交 `5a8b848`），本副本随之同步。再遇到显示层的颜色问题，先判断归属
（见文末「归属」表）；属于库的必须回上游改，不要在副本里打补丁。

## 升级步骤

```bash
# 1. 记录当前差异
cd D:/Odin/Nautilus
diff -rq vendor/dicom D:/Odin/odin-dcm/dicom > /tmp/dicom_before.txt

# 2. 备份本地改动（只有 document.odin 需要人工合并）
cp vendor/dicom/document.odin /tmp/document.odin.local

# 3. 用上游覆盖
rm -rf vendor/dicom
cp -r D:/Odin/odin-dcm/dicom vendor/dicom

# 4. 重新应用本地改动
#    document.odin 里的 document_open_file_opts 及其注释段
#    （搜索 "stop_before_tag" 定位）

# 5. 验证
odin build src -o:speed -out:nautilus.exe
odin test src -o:speed

# 6. 用真实语料核对显示层（见下）
```

## 关键字表（src/tag_keywords.odin）

由 `D:/Odin/odin-dcm/tools/gen_tag_keywords.py` 生成，**不是** `gen_dict.py**：

```bash
cd D:/Odin
python odin-dcm/tools/gen_tag_keywords.py Nautilus/src/tag_keywords.odin
```

生成两张表：

| 表 | 来源 | 查找方式 |
| --- | --- | --- |
| `TAG_KEYWORDS`（5088 条） | pydicom `DicomDictionary` 精确条目 | 按 tag 二分 |
| `TAG_KEYWORD_REPEATERS`（88 条） | pydicom `RepeatersDictionary` 掩码条目 | 精确表未命中后线性扫 `(key & mask) == val` |

**历史坑**：第一版只遍历精确字典。Overlay（60xx）、Curve（50xx）以及
`0020,31xx` / `0028,04x0` / `1010,xxxx` 这些掩码族在 pydicom 里**只存在于
RepeatersDictionary**，于是 `(6000,0010)` 等全部显示 `UnknownTag`——尽管解析库
的 `dict_table.odin` 一直能正确解出它们的 VR（那边的生成器处理了 repeaters）。

判断方法：如果 VR 列正确而 KEYWORD 列是 `UnknownTag`，先看 tag 是否落在
6000-60FF / 5000-50FF 等重复组，再检查表是否含对应掩码条目。

## 显示层自检命令

`--dump-tags` 用与 Tag 表完全相同的格式化路径打印所有根元素，可直接与 `dcmvalues` 对照：

```bash
./nautilus.exe --dump-tags "D:/Odin/odin-dcm/Dcm/<file>.dcm" | grep 0028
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
