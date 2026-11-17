# 远程检查加载：设计规范

状态：**已实现**（2026-11-17，9 个任务全部完成，128 项测试全绿）。交互设计原文：`document/remote-study-load`（`.ryugi/artifacts/document/remote-study-load/doc.xml`）。

## 1. 目标与边界

在 Nautilus 里直接打开**远端 PACS 检查**：`Ctrl+T` 粘贴院方链接 → 拉索引 → 左侧建出患者/检查/序列/图像树 → **后台并发取图** → 解码上屏。与本地文件共用同一套显示管线、翻页与调窗交互。

| 做 | 不做 |
| --- | --- |
| 两种链接解析；索引请求与建树；**实例 HTTP GET 取 DICOM**；有界并发拉取与优先级；与本地一致的翻页/调窗/测量；token 过期提示 | https / wss（本机 Odin 无 TLS 模块）；DIMSE C-FIND/C-MOVE；图像落盘缓存；报告回写（`printState` 等字段只读不用） |

约束：零依赖（`core:net` + `core:encoding/json`），只支持明文 `http://`。

## 2. 接口契约

### 2.1 链接解析

两种链接参数集相同，取 `?` 之后的 query：

| 参数 | 用途 |
| --- | --- |
| `studyUid` | 索引请求与实例路径 |
| `orgCode` / `systemCode` / `pacsType` / `token` | 四个请求头；org/system/pacs 还要进实例路径 |
| `ip`（仅 `lwbsviewer://`） | 主机名；`http://` 链接用自身 host |
| `userId` / `userName` / `purview` / `eventName` | 忽略 |

### 2.2 索引请求

```
GET http://<host>/api/pacs-pic-storage-mgt/api/v1/study/json/index?studyUid=<uid>&orgCode=<…>&systemCode=<…>&pacsType=<…>&_ts=<随机>
```

请求头：`OrgCode`、`SystemCode`、`Pacstype`、`Token`。

### 2.3 索引响应

`code` 是**字符串** `"200"`；数据在 `data[]`（数组）。

| 字段 | 类型 | 用法 |
| --- | --- | --- |
| `pat` | 对象 | `patientName / patientID / patientSex / patientAge` |
| `std` | 对象 | `studyUID / studyDateTime / studyDescription / accessionNumber` |
| `sers` | **以 seriesUID 为键的对象** | `modality / seriesNumber / seriesDescription / bodyPart` |
| `sers[uid].imgs` | **以 imageUID 为键的对象** | `imageNumber / width / height / pixelSpacing_X / pixelSpacing_Y / photometric` |
| `imgs[uid].imageUrl` | 恒 `null` | 无直链，只能按 §2.4 拼 |

**必须注意**：
1. `sers` / `imgs` 是 map，顺序不可依赖 —— 按 `seriesNumber`、`imageNumber` 的**数值**升序重排（它们是字符串）。
2. `width / height / pixelSpacing_*` 都是字符串，需解析；`pixelSpacing` 缺失时比例尺标 `px`。
3. 索引已带像素尺寸 → 取图前即可按真实纵横比占位。

### 2.4 单帧图像

```
GET http://<host>/api/pacs-pic-storage-mgt/api/v1/dicom/studies/<studyUid>/series/<seriesUid>/instances/<imageUid>/<orgCode>/<pacsType>/<systemCode>/
```

同样四个请求头。响应体是 `.dcm` 字节（带 Preamble 或裸数据集均可）。

### 2.5 并发与预取

**已批准：打开检查即并发拉全部**，上限 **6 条连接**，队列按优先级：当前可见帧 > 邻近 ±1 > 其余按序列/图像顺序；翻页时新可见帧提到队首，已翻过去且未发出的请求丢弃。带宽紧张时把上限常量降到 2。

内存靠现有 LRU（256 帧 / 512 MB）：690 张 CT（~0.5 MB/张）基本全驻留；16 MP CR（54 MB RGBA）约 9 张，更早的淘汰后按需重取。

## 3. 架构

### 3.1 独立包 `src/remote/`

不认识 `App_State` / `Cached_Frame` / Skald。

| 文件 | 职责 |
| --- | --- |
| `types.odin` | `Endpoint / Study_Index / Remote_Series / Remote_Image / Event / Error`；数据自有内存 |
| `link.odin` | 两种链接 → `Endpoint`；缺参、非法 scheme → 明确错误 |
| `http.odin` | HTTP/1.1 GET：请求构造、状态行/头解析、`Content-Length` 与 `chunked`、连接/读超时 |
| `index.odin` | 索引 JSON → `Study_Index`；map 按数值重排；字段缺失容错 |
| `fetch.odin` | 取图池：6 工作线程、优先级队列、过期丢弃、错误回投 |
| `api.odin` | 对外入口 |

### 3.2 对外接口（稳定契约）

| 函数 | 作用 |
| --- | --- |
| `open(link) -> (Handle, Error)` | 解析链接并启动会话（索引后台拉） |
| `poll(h) -> (Event, bool)` | 主线程每帧一次：索引就绪 / 帧到达 / 错误；非阻塞 |
| `request(h, series, image, priority)` | 请求一帧；已在队列或已缓存则忽略 |
| `prefetch(h, series, around)` | 整段入队，可见帧优先 |
| `close(h)` | 取消在途、回收线程与缓冲 |

### 3.3 最小入侵：只动四个既有文件

| 文件 | 改动 | 规模 |
| --- | --- | --- |
| `src/update.odin` | 三个 Msg（`Remote_Open`/`Remote_Poll`/`Remote_Request`）+ drain 里调一次 `poll` | ~40 行 |
| `src/main.odin` | `Ctrl+T` 键位 + 弹窗挂载 | ~15 行 |
| `src/loader.odin` | 抽出 `load_frame_bytes`（复用 `load_frame_cpu` 后半段） | ~30 行 |
| `src/remote_bridge.odin`（新） | 唯一适配层：`Study_Index` → `Sidebar_Row`；字节 → `Cached_Frame` → `frame_cache_put` | 新文件 |

**不改**：`ui_sidebar.odin`、`frame_cache.odin`、`display_pipeline.odin`、`ui_viewport.odin`、`ui_inspector.odin`、`decode_pool.odin`。

### 3.4 数据流

```
Ctrl+T → open(link) → 索引 GET → index_ready
                                   ↓
                       prefetch(全检查, 可见帧优先)
                                   ↓
       6 线程并发 GET /instances/{imageUid}/... → .dcm 字节
                                   ↓
       Event.frame_ready → parse_buffer → 解码 → 64K LUT → 纹理
```

主线程保持零网络 I/O、零解码；远端帧与本地帧在 `Cached_Frame` 层面无差别。

### 3.5 缓存键

`Frame_Key.file` = `remote://<studyUid>/<seriesUid>/<imageUid>`，`frame` 恒 0。复用现有 LRU 与预取，不与本地路径冲突。

## 4. 弹窗交互

| 操作 | 行为 |
| --- | --- |
| `Ctrl+T` | 打开居中模态，焦点在输入框；已打开时关闭 |
| `Enter` | 等同「加载」；空输入不请求 |
| `Esc` | 关闭，不动已加载数据 |
| 清空 | 只清输入框与错误文案 |
| 加载中 | 按钮变「加载中…」并禁用；下方「正在读取索引」→「已载入 N 个序列」后关闭 |
| 失败 | 就地红字：链接格式错 / 索引 code≠200（附 message）/ 网络错误 / token 过期 |
| 成功 | 关闭模态，左侧树替换为远端检查，右侧显示首序列首帧（其余后台继续拉） |

视觉沿用 `th.color.*` / `th.spacing.*` / `th.radius.*`，与标签面板同一套边距与字号。

## 5. 风险

| 风险 | 应对 |
| --- | --- |
| 并发 6 条可能被服务端限流 | 上限写成常量；遇 429/超时降到 2 并重试一次，错误进状态栏 |
| 16 MP 大图拖拽调窗掉帧 | proxy 双纹理仍未实现（R-2′）；本功能不引入新问题，但远程大图同样受限，显式记录 |
| token 8 小时失效 | 未授权 → 弹窗提示重贴链接 |
| 整检查并发占带宽 | 6 并发 + 过期丢弃；现场紧张时调低上限 |

## 6. 验证判据

- 单元测试全绿（链接解析、HTTP 响应解析、索引排序、取图池并发与过期丢弃、字节解码与文件解码逐字节一致）
- `--remote-self-test <link>` 能取到 2855×5697 首帧，打印尺寸、并发耗时与失败数
- 界面手验：粘链接 → 左侧出现 CR / TSPINE / 1 张 → 首帧自动上屏（无需点击）→ 调窗与翻页与本地一致
