# 内存预算与轻量规则

> 相关：[需求](PRD.md) · [架构](ARCHITECTURE.md) · [路线图](ROADMAP.md)
> 基线：`main` `9a031ad`（2026-12-30）· 本文档只定规则与预算，不改代码；所有数字标了「实测 / 估算 / 待实测」。
> 审计期间 main 连续合入了两块：图片预览改 ImageIO 下采样（`12dce10`，原 P0-D 已整改）、请求体类型编辑器（`9a031ad`，新增二进制文件 base64 / multipart 整块读文件 → P0-E）。§6 按 `9a031ad` 的代码与行号写。
> 定位：tRequest 是要常驻的本地 API 调试工具，走**轻量极端优化**风。核心一句：**响应体不是必须整块进内存的东西——能落盘就落盘，能按需读片段就按需读，用户不看的就不算。**

本页是写死的预算 + 评审 checklist：以后每加功能按 §3 自查；超过 §2 硬线 = 回归。

---

## 1. 口径（先对齐）

- **footprint = 「活动监视器内存」**：`phys_footprint`（来自 `proc_pid_rusage` / `task_vm_info`），预算只用这个数。
- **RSS 只做参考**：`ps -o rss` 把共享框架的 clean 页也算进来，通常比 footprint 高很多，**不能拿来当预算**。
- **单位**：MB（1 MB = 1024×1024 字节），写「~」是估算。
- **场景定义**（测量时必须按这个来，否则不可比）：
  - **冷启空载**：全新进程启动 → 主窗出现 → 不打开项目 → 静置 ≥10 秒（默认不自动检查更新 → 启动不联网；用户手动打开了「自动检查更新」时才会在启动 1.5s 后联网，测量前确认该开关关闭）。
  - **打开项目**：打开演示项目（~8 个请求、无响应体），选中第一个请求。
  - **稳态基线 B**：上面这个「打开项目」静置后的 footprint。后面所有「B + x」都是相对它。
  - 每个场景换一个**全新进程**测（同进程复测的结果会偏低，因为首次缓存已经落了）。

### 1.1 命令（只读，随时可跑）

```bash
footprint -p <pid>          # 全量内存画像：看 phys_footprint 那一行（附录里有按区拆分）
vmmap -summary <pid>        # 看 Malloc / Malloc Large (empty) / dirty；判断有没有大块残留在堆上
ps -o pid,rss,vsz,comm -p <pid>   # RSS 参考值（不是预算口径）
```

- 找 pid：`pgrep -x tRequest`。
- `footprint` 输出里的 `phys_footprint`（或 `Footprint`）就是口径值；其它行（MALLOC / ABM / TXT）只用来定性。

### 1.2 已知事实（本机实测，2026-12-30，macOS 27.3.1 arm64）

- **`URLSessionConfiguration.ephemeral` 不是「零缓存」**：实测 `requestCachePolicy = useProtocolCachePolicy`、`urlCache = URLCache(memory 500 KB, disk 0)`；系统共享 `URLCache.shared` 是 500 KB 内存 + 20 MB 磁盘。→ 规则 §3.1 R1 / §3.2 N1：显式 `urlCache = nil` + `.reloadIgnoringLocalCacheData`。
- **`--self-test` 不测内存**：`SelfTestEntry.swift` / `SelfTestRunner.swift` 只跑功能自检，没有任何 `footprint`/`rusage` 采集。见 §5.5 待做 `--memory-probe`。
- **唯一一条真实内存线索**：2026-12-30 15:12 启动演示项目（~8 请求）之后，另一线程记到 **RSS ≈ 150 MB**（只采了一次 `ps`，不是 footprint）。**footprint 至今没有实测过**（本轮按用户要求不起 GUI）。
- 没有常驻 Timer / 轮询：`AppUpdater` 只有启动 +1.5s 的一次 `Task.sleep` 自动检查；其余都是 `[weak self]` 的短命 `Task`（autosave 0.6s / 环境 0.5s）与 `DispatchWorkItem`（高亮 0.12s，可 cancel）。

---

## 2. 预算表（写死的硬数字）

**基线 B** = 打开演示项目后的稳态 footprint（见 §1）。目标 = 设计追求；**硬线 = 超过就要停下来查/修**，不能默认放过。

| # | 阶段 / 场景 | 目标 footprint | 硬线 | 备注 |
|---|---|---:|---:|---|
| 1 | 冷启空载（未打开项目） | ≤ 50 MB | **70 MB** | SwiftUI 壳 + AppModel + AppUpdater（静态链接） |
| 2 | 打开项目（演示项目，~8 请求，无响应）→ 基线 B | ≤ 65 MB | **85 MB** | 含 project.json / 历史 / 环境 / 凭证元数据 |
| 3 | 发请求中峰值（响应 ≤ 1 MB） | ≤ B + 15 MB | **B + 30 MB** | 请求准备 + URLSession；不含超 1 MB 响应体 |
| 4 | 打开 200 KB JSON 响应（Pretty + 高亮 + 行号） | ≤ B + 20 MB | **B + 40 MB** | 现状预计算会接近硬线（§6 P0-A/B） |
| 5 | 同一响应切到 Raw / Text | ≤ B + 12 MB | **B + 25 MB** | 目标做法（懒解析）应更低 |
| 6 | 图片响应预览（ImageIO 下采样缩略图，长边 ≤ 2048） | ≤ B + 20 MB | **B + 35 MB** | 缩略图位图最坏 2048×2048×4 ≈ 16 MB；长边按容器算可到 +4–8 MB。`12dce10` 已改下采样 |
| 7 | 第一次开历史窗（200 条满载） | ≤ B + 15 MB | **B + 25 MB** | 关窗后应回落；不回落也要在硬线内 |
| 8 | 第一次开凭证窗（10 条凭证） | ≤ B + 15 MB | **B + 25 MB** | 同上 |
| 9 | 常驻 30 分钟静置 / 连续发 200 次小请求 | 相对 5 分钟时 ≤ +3 MB | **+8 MB** | 不允许单调上涨 |
| 10 | 长跑 8 小时（开关窗口、上千次请求） | ≤ B + 15 MB | **B + 30 MB** | 看是否线性上涨 |
| 11 | 大响应（30 MB 文本 / 大图，目标做法：落盘 + 读片段） | ≤ B + 10 MB | **B + 25 MB** | 规则 §3.1 落地后按此验；落地前单独记峰值 |

**判定口径（bench v2 起，`scripts/bench.sh` schemaVersion 2）——每行用四段里的哪一段比：**

| 预算行 | 判定用哪一段 | 说明 |
|---|---|---|
| #1 冷启空载 | **steady**（10s 稳态绝对值） | `peak`（启动瞬态）只记录不判 |
| #2 打开项目 → B | **steady**（稳态绝对值 = B） | `peak`（启动 + 加载项目过程最高点）只记录 |
| #3 发请求中峰值 | **peak**（`peak_delta_mb` = peak − baseline） | 字面就是峰值场景；`steady_delta_mb` / `residual_delta_mb` 一并记录 |
| #4 200 KB JSON Pretty | **steady**（Pretty 阶段 `stage.pretty.steady_delta_mb`） | 切换瞬时峰值 `stage.pretty.peak_delta_mb` 是观察项（不设硬线） |
| #5 同一响应 Raw / Text | **steady**（`stage.raw.steady_delta_mb`） | 同上 |
| #6 图片预览 | **steady**（`steady_delta_mb`） | |
| #7 历史窗 | **steady**（`steady_delta_mb`）+ **released**（`residual_delta_mb` / `recovered_percent`） | 「关窗回落 ≥ 2/3」= `recovered_percent ≥ 66.7` |
| #8 凭证窗（待测） | **steady** + **released** | 同 #7 |
| `settings_helper`（2026-12-31 r4 新场景） | **steady / released** + cycle 累计 | 主进程不涨：`steady_delta_mb` / `residual_delta_mb` ≈ 0（<1 MB 噪声内）、`cycles_growth_mb`（cycle3−cycle2）≈ 0、`helpers_distinct_pids=3`、`helpers_leftover_processes=0`；helper 自身 footprint ≈39 MB / RSS ≈91 MB 单列说明（关窗进程退出即归还，不算主进程预算） |
| `watchdog`（2026-12-31 r4 新场景） | **steady**（重启后 vs baseline）+ 退出/重建检查 | 主进程重启后 steady 与之前持平（≈0）；`relaunched_after_quit=0`、`marker_after_quit=0`、`label_after_quit=0`、`agent_processes_after_quit=0`；重启后 agent 重建（`agent_pid_changed=1`）；agent 自身 footprint ≈2.7 MB / RSS ≈12.2 MB / CPU ≈0 单列说明（常驻但不算主进程） |
| #3～#11 通用 | **released**（`residual_delta_mb`） | 释放口径：响应类 = 清空响应（侧栏选另一条请求）；窗口类 = 关窗。`residual ≈ 0` 才是真回落；`recovered_percent` 是回收比例 |

### 2.1 估算（未实测，只是首次校准的参照）

| 场景 | 估算 footprint | 依据 |
|---|---:|---|
| 冷启空载 | 30–50 MB | 经验：最小 SwiftUI macOS 壳 + 一个主窗（SwiftUI/AttributeGraph/CoreAnimation/字体首次缓存都算进去） |
| 打开演示项目 | 60–110 MB | 只有 RSS ≈150 MB 这条线索；footprint 通常低于 RSS（RSS 含共享框架 clean 页），粗估为 RSS 的 0.5–0.75 |
| 打开 200 KB JSON 响应 | 比 B + 8–18 MB | body Data 0.2 + 截断文本 0.2 + pretty 0.35 + NSTextView 文本存储/属性 run/布局 + tokenize 临时峰值 |
| 历史 200 条满载 | 比 B + 10–20 MB | 模型数据 2–3 MB + 每次 append 重读重编码的临时对象图 |

**结论提前说**：如果首次实测落在估算上沿（比如打开项目就 90–110 MB），说明现实比 §2 的目标高，**先按 §6 的 P0/P1 整改**，再回来把「待实测」改成实测值；硬线允许按实测放宽一次，但必须在这一页写明理由与数据。

### 2.2 校准规则

- 只能往**严**了改：实测比目标低 → 把目标/硬线下调到实测 +10% 左右。
- 要**放宽**：必须在 PR/commit message 里写「场景 + 实测数字 + 为什么不是回归 + 打算怎么补」，并把那一行的备注改成旧值；口头说「电脑忙」不算。
- 没实测就动硬线 ≈ 没改。

---

## 3. 硬规则（评审 checklist）

> 写法：**必须 / 禁止 / 不做**。违反的标 **[P0]**（本轮用户明确点名的原则）或 **[P1]**（会累计成长跑泄漏/峰值）。

### 3.1 响应体铁律（[P0]，用户 2026-12-30 明确要求）

- **R1 响应体不整块进内存（目标做法）**：下载即流式落盘到临时文件（`URLSessionDownloadTask` 写 `.trequest/cache/` 或 `FileManager.default.temporaryDirectory`），`HTTPResponse` 只持「文件 URL + 大小 + 状态 + 头」，**不要常驻完整 `Data`**。
  - 过渡期（落地前）：`dataTask` 收的 body 超过阈值（建议 **8 MB**）就落盘、内存里只留预览；阈值写在 `HTTPClient` 一处。
- **R2 只读需要的片段 / 范围**：响应查看器从文件按需读（`FileHandle.read` / `mmap`），视口要多少读多少；`Raw` / `Text` 只是按需读文本片段，**不做 JSON 解析**、不整段解码。`200,000` 字符（`ResponseBodyDisplay.defaultCharacterLimit`）只是「显示前缀」上限，不是「先解码整段再截断」的许可。
- **R3 懒解析：默认不解析 JSON**：`validateJSON` / `prettyJSON` / `tokenize` **只在用户切到 Pretty 或点「格式化」时**对该段文本做；结果只缓存在当前显示片段上，切走 / 换响应 / 关响应即丢。加载完不能「顺手先 validate 一下」。
- **R4 禁止在 `response.didSet` 里预计算 `responseDisplay` / pretty / token**：派生展示数据要**按需**（视图真的显示哪个 tab / 哪个模式才算）。`kind` 分类应只靠 Content-Type + 头几个字节嗅探，不解码整段。
- **R5 图片预览用下采样缩略图**：`CGImageSourceCreateThumbnailAtIndex` + `kCGImageSourceThumbnailMaxPixelSize`（长边 = min(2048, 视图容器最大边 × 屏 scale)，别固定拉满 2048）；尺寸用 `CGImageSourceCopyPropertiesAtIndex` 读像素宽高，**不要**为拿尺寸去 `NSImage.cgImage` / `NSImage(data:)` 整图解码。**禁止** `NSImage(data:)` 直接预览；同一张图按响应标识只解一次并复用（不要在每次 SwiftUI `body` 重建 / 每帧重新 decode）。现状：ImageIO 下采样已落地（`ResponseImageView.makePreview`，`12dce10`）；缩略图按 `body.fileURL` 在 `@State` 里只解一次（§6.1 P0-D 遗留项已补）。
- **R6 大文件上传走文件 / 流式**：`uploadTask(with:fromFile:)` 或 `InputStream`；**禁止**把选中文件整份读成 `Data` 进内存再拼 multipart（multipart 流式拼装或写临时文件）。
- **R7 大响应不 pretty、不整段高亮**（已实现，保留）：截断的 JSON 不给 Pretty；超过 `CodeTextLimits.highlightCharacterLimit`（200,000 UTF-16 码元）只显示纯文本不高亮。
- **R9 响应文本按可见行虚拟化**（`ResponseTextRenderPolicy` / `VirtualTextSupport.swift` / `VirtualResponseTextView.swift`，2026-12-31 `perf/render-virtualize`）：Raw / Pretty / Text 显示文本 > **32,000 字符**时不再交给 `NSTextView`，而是 UTF-8 落到响应缓存目录的显示文件（`display-<uuid>.txt`，0600）+ `NSTableView` 固定行高按可见行渲染，每行从磁盘 `pread`（行索引只存字节偏移，整行按 120 列折显示行，CJK 2 列）；默认显示完整文本（仍受 `bodyPreviewLimit` 200,000 字符前缀上限），没有截断 /「显示全部」；小响应（≤32k）仍用只读 `NSTextView`（字符级选中 / ⌘F 不变）。换状态 / 清空 / 清响应时 AppModel 立即删显示文件（`replaceResponseTextView`），虚拟化文档按文件/模式原地换 `document`（不 `.id` 重建）；别再把大文本整段喂给 `NSTextView`，也别整份 mmap 常驻。
- **R8 一份 body 只留一份**：同一份响应体不允许同时被 3 处引用/复制（body Data + 全文解码 String + pretty String 是现状的反例，见 §6 P0-A/B）。「完整响应用户要留」一律走「另存为…」原始字节（已有）或落盘缓存引用。

### 3.2 网络与凭证

- **N1** `URLSessionConfiguration`：`.ephemeral` + 显式 `urlCache = nil` + `requestCachePolicy = .reloadIgnoringLocalCacheData`；不用 `URLCache.shared`；每次请求的 session 用完 `finishTasksAndInvalidate()`（现状已做）。
- **N2** 不发「顺手预热/预取」请求；**启动默认不自动检查更新**（首次运行写 `autoRemindersDisabled = true`；只有用户在设置里打开「自动检查更新」后才在启动 +1.5s 调一次、24h 最多一次；手动「检查更新…」随时可用）。启动路径不联网：进程首次联网（更新检查或发请求）会初始化 CFNetwork，实测冷启驻留 +~30 MB，且不一定归还（`perf/memory-fix` 2026-12-31）。
- **N3** 凭证 vault：**只在需要时解密**（发送时按 id、编辑时单条）；元数据列表走 `snapshot()`（不碰主密钥）；主密钥只缓存在进程内 32 字节（可接受）；`{{cred:id}}` 一次发送里同一 id 只解一次，发送完即丢；**禁止**把明文 secret / 解出的 `StoredCredential` 存进 `@Published`、历史、日志、错误文案。
- **N4** 历史：单条只存「请求快照 + ≤4096 字符响应预览 + 元数据」（现状）；**最多 200 条**（`RequestHistoryStore.defaultLimit`）；不存响应头 / 完整 body；追加**不得**每次 `load()` 整文件重读（内存里已有 `historyEntries`）；写盘可合并防抖（0.5s 内连发只写一次）。**请求快照瘦身（`perf/body-storage` 已落地，`RequestHistorySlimming`）**：raw 文本 > **4 KB** 只存前 4 KB 预览（UTF-8 不劈字符）；form / multipart 字段总长 > **8 KB** 截到 8 KB 内；GraphQL `query` / `variables` 各 > **4 KB** 截断；**binary（base64）数据一律不存**（快照留 `.binary(base64: "")` 占位 + `bodyByteCount` + `binarySHA256`）；`.binaryFile` 引用保留 + 记字节数 / sha256；单条编码后 JSON 上限 **64 KB**（超了依次裁响应预览 / 脚本 / body / 头 / 错误信息）。标记在 `RequestHistoryEntry.requestBodyInfo`（`truncated` / `bodyByteCount` / `binaryStripped` / `binarySHA256` / `fieldsTrimmed`；旧条目无键 → nil、`truncated` 默认 false）；`truncated == true` 时 App 禁止直接重放（不会悄悄发截断 body），只能「载入到编辑器」补全。

### 3.3 文本 / 编辑器 / JSON

- **T1 不在 SwiftUI `body` 里做大文本计算**：`String(data:)` / `tokenize` / `validateJSON` / `prettyJSON` / `ResponseBodyDisplay.make` 一律不进 `var body`；派生值在事件回调里算一次、按 key（响应标识）缓存。
- **T2 高亮**：只在阈值内（已做 200k）、防抖（已做 0.12s）、只改 `textStorage` attributes（已做）；**不要**为高亮造一堆临时 `String`（`JSONToken.text` 高亮路径用不到，建议 `tokenize` 加 `includeText: false`）；高亮/行号在视口外不做也行，别做「整段 + 每次按键」。
- **T3 行号尺**：`refreshLineCount` 要和防抖合并（现状每键同步 O(全文)，见 §6 H3）；长文本只在滚动/停顿时刷新。
- **T4 解码只看需要的字节**：`decodeText` 不要「先整段 `String(data:)` 再 `prefix(limit)`」；先按字节上限（`limit × 4` UTF-8 上界）取前缀再解码，控制字符检查也只看前缀 + 前 4 KB 判二进制。
- **T5 格式化/压缩/校验**只在用户点了之后做（⌘⇧F / 按钮），不随输入自动跑；现状合规。

### 3.4 窗口 / 生命周期 / 任务

- **W1** 辅助窗口（历史 / 凭证 / 环境 / 导入 cURL / 帮助）**关闭要释放**：不要把 `NSWindow` 永久放在 `static var` 里（`isReleasedWhenClosed = false`）；用 `NSWindowDelegate.windowWillClose` 清引用，或 `isReleasedWhenClosed = true` + 弱引用重新创建；关窗时清掉其中的大字符串/文本存储（如 `CurlImportView.commandText`）。现状违反 → §6 H5。
- **W2** 换项目 / 换请求 / 新发送 / 清空：`response = nil`、`responseError = nil`，派生缓存一起清（现状多处已做）。
- **W3** `Task` 一律 `[weak self]`，并在 deinit / 视图消失时 `cancel()`；**禁止**常驻 `Timer.scheduledTimer` / `DispatchSourceTimer` / 轮询；`DispatchWorkItem`（如高亮）必须能在下一次触发时 cancel（现状）。
- **W4** `NotificationCenter` block-based observer 在 `deinit` 移除；观察者数不能随打开次数增长。
- **W5** 撤销栈要有上限：`UndoManager.levelsOfUndo` 设 50（现状未设 = 无限，见 §6 H6）；每次编辑的自动保存（0.6s 防抖）不进撤销栈（现状合规）；撤销/重做快照只存 collections（COW 共享未改部分）。
- **W6 本地版本历史（`.trequest/versions/`，2026-12-31 落地）**：只采集白名单文本 JSON（`project.json` / `credentials/refs.json` / `collections|environments|suites/*.json`），单文件 ≤ **1 MB**，非 UTF-8 / 符号链接 / `.trequest/` / README / 大二进制（`.trequest/files/`）一律跳过；blob 内容寻址去重（`blobs/<sha256>`，0600 / 目录 0700），快照清单只存 hash 不嵌内容；自动保存类快照 2 分钟窗口原地合并；保留 **200 条 / 30 天 / 100 MB**（底线：最近 10 条、24 小时内的不被按年龄清），超限才跑 GC + 回收孤儿 blob，坏 manifest 时保守不删 blob；恢复前自动抓「恢复前」，缺 / 坏 blob 直接报错不动项目文件。

### 3.5 通用

- **G1** 循环里逐条 `JSONSerialization` / 逐条解码 → 包 `autoreleasepool { }`（历史解码、批量执行）。
- **G2** 批量并发（待做）：默认并发 ≤ 4、上限 ≤ 8；每个结果只留摘要（状态 / 耗时 / 预览），不把 N 份完整 body 留在内存；每批结束 `autoreleasepool`。
- **G3** 不新增第三方运行时依赖；引入前说明内存代价（AppUpdater 已确认静态链接、无 dylib）。
- **G4** 不往 `@Published` 放大文本（`draftBodyText` 现状每键触发整个 view 树刷新，已知可接受；别再加第二个）。
- **G5** `Data(contentsOf:)` 读大文件一律 `.mappedIfSafe`；不用 `JSONSerialization` 处理大响应（ObjC 对象图是原文的 3–10 倍）。

---

## 4. 反模式（别这么做）

| 反模式 | 为什么不行 |
|---|---|
| 在 `response.didSet` 里算 `responseDisplay` / pretty / validate | 每次响应到达都整段解码 + 校验 + 格式化；违反 §3.1 R2–R4（现状反例） |
| `String(data: body)` 全文解码再 `prefix(limit)` 截断 | 大响应的临时峰值 = 2× body；截断没省到内存 |
| 在 SwiftUI `body` 里调用 `ResponseBodyDisplay.make` / `JSONTools.tokenize` | 每次重绘都重算，输入/滚动时反复分配 |
| 持有 `HTTPResponse` 在历史 / 上次响应 / 缓存里 | body 整块留在内存，且躲过大响应策略 |
| `NSImage(data:)` 预览、`cgImage(forProposedRect:)` 取尺寸 | 整图解码进 RGBA 位图（8000×8000 = 256 MB）；SwiftUI 每次重建都再解一遍 |
| `NSImage` / 大字符串 / NSTextView 放在 `static` 单例里 | 关窗也不释放，长跑越攒越多 |
| 关窗只 `orderOut`、`isReleasedWhenClosed = false` + static var | 窗口 + hosting view + 文本存储常驻 |
| `Timer.scheduledTimer` / `DispatchSourceTimer` 常驻轮询 | 后台不休眠、CPU/内存都涨 |
| 每次 append 都 `load()` 整文件 + `JSONSerialization` + 全量编码 | N 条历史 → 每次请求 O(文件)，临时对象图是文件的 3–5 倍 |
| `JSONSerialization` 解析大响应 / 大历史 | ObjC 对象图比原文大好几倍，且不在 Swift ARC 下及时放 |
| 把整份历史 / 整个集合深拷贝给视图层 | SwiftUI 每帧复制；只传 id / 引用 |
| `UndoManager` 不设 `levelsOfUndo` | 无限快照，长会话线性增长 |
| 把凭证明文塞进 `@Published` / 历史 / 日志 | 既违反安全约束也增加常驻内存 |
| 用 `Data(contentsOf:)` 读大文件（不带 `.mappedIfSafe`）或整份读进堆再上传 | 整份进内存，上传 1 GB 就要 1 GB 堆 |

---

## 5. 测量与回归

### 5.1 何时测

- 改到内存相关代码（响应查看器 / 编辑器 / 历史 / 凭证 / 图片预览 / 网络层 / 窗口生命周期）时：`scripts/test.sh` 之外，**必须**在真机按 §2 的场景表量一遍。
- 发版前：全表量一遍，更新 §5.3 记录。
- 大改动：改前一条干净基线、改后同条件 A/B（同构建方式、同项目、同场景），不跨机器比较。

### 5.2 步骤（每个场景一个全新进程）

> 现在直接跑 `bash scripts/bench.sh`（锁屏会自动只跑无窗口部分、GUI 标待解锁）。下面是手工步骤，供排障参考。
> 无窗口 / CI 路径：`bash scripts/bench.sh --headless [--skip-build] [--strict] [--out PATH]` —— 只跑 `test_suite` / `self_test` / `core_json_200kb`（GUI 8 场景在 JSON 里标 `skipped`、`mode: "headless"`、不碰 `recentProjects`）；`--strict` 下有场景 `failed` 或 headless 三场景没全 `ok` 退出码 1（CI `bench-headless` job 用，本地默认不严格）。见 `docs/CI.md` §1.1。

```bash
# 1. 构建（Release 口径；开发包 Debug 也行，但同场景要同一种构建）
bash scripts/build-app.sh
# 2. 全新启动；需要项目的场景用环境变量指到演示项目
TREQUEST_PROJECT_PATH=<演示项目目录> build/tRequest.app/Contents/MacOS/tRequest &
PID=$!
# 3. 静置 ≥10 秒（跳过 +1.5s 的自动检查更新），再量
sleep 10
footprint -p "$PID" | grep -E "phys_footprint|Footprint"   # 记 footprint
ps -o rss= -p "$PID"                                       # 记 RSS（只参考）
vmmap -summary "$PID" | head -40                           # 异常时定性
kill "$PID"
```

- 要量「打开 200 KB JSON 响应」「开历史窗」「开凭证窗」这类交互场景：真机点（或后续的测试钩子），到状态后采样；量 3 次取中位，误差 ±2–3 MB 内算一致。
- 每次测完把 `footprint` 原始那一行留档（可贴到 PR 描述）。

### 5.3 实测记录

> 工具：`scripts/bench.sh`。
> 2026-12-30 首轮（`3c027dd`）**锁屏态**只跑了无窗口部分（详见 [`bench/REPORT-20261230.md`](bench/REPORT-20261230.md)）；
> **2026-12-31 第二轮（`93a9800`，屏幕已解锁）全量 10 个场景跑通**：详见 [`bench/REPORT-20261231.md`](bench/REPORT-20261231.md) 与 [`bench/93a9800-20261231.json`](bench/93a9800-20261231.json)
> （Apple M1 Max / macOS 27.3.1 arm64 / 2 屏 / Release ad-hoc 二进制 sha `1ba639c6…` / 每场景 3 轮取中位 / `--skip-build`，构建 70.6 s）。
> 下表已用本轮实测替换首轮「待实测（待解锁）」行；**B = 打开演示项目稳态 = 66.70 MB**；判定按 §2 硬线。
>
> **四段口径（2026-12-31 bench v2 起，`scripts/bench.sh` schemaVersion 2，[`bench/REPORT-20261231-benchv2.md`](bench/REPORT-20261231-benchv2.md)）**：每个场景记四段，单位都是 phys_footprint MB——
>   - `baseline`：动作前稳态，静置 10s 的末 2s 中位（100ms 步）；
>   - `peak`：动作窗口内峰值，触发动作前起每 50ms 轮询取 max；
>   - `steady`：动作完成后再等 2s、采 2s（200ms 步）中位；
>   - `released`：**释放动作**完成后再等 2s、采 2s 中位；
>   - 派生：`peakDelta = peak − baseline`、`steadyDelta = steady − baseline`、`residualDelta = released − baseline`、`recoveredPercent = (peak − released) / (peak − baseline) × 100`（peak≈baseline 记 null）。
>   - **释放动作**：响应类场景（发请求 / 200KB JSON / 模式循环 / 图片）= 在侧栏选中另一条请求（`response = nil`，响应区回到「还没有响应」）；历史窗 = 关窗（`AXCloseButton`）；冷启 / 打开项目 / 闲时 CPU 没有释放动作（`released = null`）。
>   - **残留口径**：allocator 保留（`Malloc Large (empty)`）与 SwiftUI/AppKit 一次性视图缓存不还给 OS 的部分都算在 `residual` 里——`residual ≈ 0` 才是真回落；`leaks` 0 只说明没有泄漏，不等于已归还系统。
>   - **判定**（见 §2「判定口径」）：按 **steady** 判 #1 #2 #4 #5 #6 #7 #8；按 **peak** 判 #3「发请求中峰值」；切换瞬时峰值与 `residual` / `recoveredPercent` 先作观察项（#7 关窗回落目标 = `recoveredPercent ≥ 66.7`）。
>   - **HIToolbox 输入法菜单事件**：JSON 里 `hitoolbox_suspected_runs`（静置 / 启动轨迹相邻采样单步上涨 ≥ 20 MB 的启发式）与 `idle_jump_mb` / `idle_jump_at_ms` 记录是否触发；命中时绝对数整体 +~35 MB，跨轮比较用同一场景的 delta，别据此改硬线。

| 日期 | commit | 场景 | footprint (MB) | RSS (MB, 参考) | 环境 / 备注（判定） |
|---|---|---|---:|---:|---|
| 2026-12-31 | `93a9800` | 冷启空载（10 s 稳态，当时仍启动自动检查） | 中位 **74.77**（74.77 / 74.77 / 43.94；2 s 64.50；峰值 80.16） | 148.55 | **超硬线 70**（目标 ≤50）。补充轨迹：0–1.0 s 46–47 → ~1.5 s 跳 78–81 → 有的轮回 47–49、有的停 78。1.5 s = 启动自动检查更新（`UpdateSupport.autoCheckDelay`；2.2 s `lsof` 见 TCP→本机代理 7897）的 +~32 MB 瞬态/滞留；壳本体 46–47 达标。详见 REPORT §4.1 |
| 2026-12-31 | `93a9800` | 打开演示项目（6 请求、2 集合）→ B | **66.70**（66.70 / 64.00 / 67.78） | 149.58 | 略超目标 65（+1.7），硬线 85 内；RT 881 ms、CPU 0.025 s/10 s |
| 2026-12-31 | `93a9800` | 发请求中峰值（≤1 MB，0.5 KB 响应） | 峰值 **88.72** = B + **21.66**；发后稳态 82.91（B+15.8） | 171.31 | **超目标 B+15**，硬线 B+30 内（余量 8.3）。补充连发 3 次 64.2→80.4→82.8→83.2：一次性成本（首次响应区/首次发送），非每请求上涨；RT 587 ms |
| 2026-12-31 | `93a9800` | 200 KB JSON 响应（Pretty） | Raw 后 **109.69**（B+45.60）；Pretty **137.05**（B+70.35）；峰值 **152.56**（B+85.86） | 210.05 | **超硬线 B+40**（超 30.4）；Raw 单独已超第 5 行硬线 B+25。raw 195,894 字符 / pretty 290,914 字符；RT 614 ms；core 解析不变（prettyJSON 30.61 ms）→ 成本在文本视图/属性。详见 REPORT §4.3 |
| 2026-12-31 | `93a9800` | 开历史窗（200 条满载） | 开 **+17.13**（82.55）；关后 79.91（**+14.49**，只回落 2.64） | — | **超目标 B+15 一点**，硬线 B+25 内；关窗不回落（Q5）。补充二开二关 67.24→84.36→81.72→85.03→82.25（重开只 +0.7，不线性涨；首次 ~14.5 MB 没还给系统）。RT 428 ms |
| 2026-12-31 | `93a9800` | 闲时 CPU 10 s（打开项目静置） | 64.06 | 141.38 | **OK**：10 s CPU 增量 0.000 s，峰值 0.02% |
| 2026-12-31 | `93a9800` | 图片预览 1200×800 PNG | 基线 66.86 → 96.94（**+30.79**） | — | **超目标 B+20**，硬线 B+35 内（余量 ~4.8）；132,727 B PNG，≈与首次发请求固定成本（~+16）重叠 → 图片自身 ≈ +14.6；RT 477 ms |
| 2026-12-31 | `93a9800` | JSON 树状视图（200 KB，补充：手动 `ax-press 树状`） | Raw 146.31 → 树状 145.80（**≈+0**） | — | 非 bench 场景；0.5 s 内就绪（10,444 节点·已展开 2；AXTextArea 归 0）：切树状不再增加；树状绝对占用未从 B 单独测 |
| 2026-12-31 | `93a9800` | 开凭证窗（10 条） | 待实测 | — | bench 未含此场景 |
| 2026-12-31 | `93a9800` | 常驻 30 分钟 + 200 请求 | 待实测 | — | 本轮未做 |
| 2026-12-31 | `93a9800` | 长跑 8 小时 | 待实测 | — | 本轮未做 |
| 2026-12-31 | `93a9800` | `--self-test`（无窗口 12 项自检，**不是常驻口径**） | 峰值 **4.80**（4.88 / 4.80 / 4.59） | 18.53（峰值） | **12/12 passed**，exit 0；RT 中位 **40 ms**（首轮冷 952）；上轮 4.03 MB（+19%，绝对 +0.8） |
| 2026-12-31 | `93a9800` | `scripts/test.sh` 全量单测 | — | — | **82.5 s**，2024 tests（Core 1513 + App 511）0 失败，2 个 .xctest 汇总，exit 0（含 debug 构建；上轮 29.7 s / 772 tests，不可直接比） |
| 2026-12-31 | `93a9800` | Core JSON 微基准（200 KB，15 次中位 × 3 轮） | 进程 max RSS 19.48 | — | `prettyJSON` 30.61 ms、`validateJSON` 24.62、`tokenize` 20.39、`tokenizeRanges` 10.04、`minify` 29.85：比上轮（30.25 / 24.07 / 19.73 / 9.68 / 29.43）+1.2–3.7%，噪声内 |

| 2026-12-31 | `3f9a397` | 冷启空载（10 s 稳态，默认不自动检查更新） | bench 中位 **76.09**（75.56 / 77.05 / 76.09；2 s 76.24；峰值 106.64） | 131.58 | **中位仍超硬线 70，但这轮 3/3 都撞上了 HIToolbox 输入法菜单事件（+35 MB `Malloc Large (empty)`，见下「⚠️ 输入法菜单事件」）；同一二进制手动复测 7/11 轮无该事件为 47.4–48.0 MB（达标 ≤50），有事件时 82.5–83.3。修前 74.77。启动不再联网（`lsof` 无连接；`autoRemindersDisabled=true`）。详见 REPORT-20261231-r2 §4.1 |
| 2026-12-31 | `3f9a397` | 打开演示项目 → B | bench **96.27**（96.27 / 95.53 / 100.19）；手动无该事件时冷启 47.x + 项目行为未单独量 | 154.88 | 本轮每个 GUI 进程都带 +35 MB 输入法事件 → 绝对值不可直接比 93a9800 的 66.70（差 29.6 ≈ 35）；暂不按新基线改硬线（等无事件复测） |
| 2026-12-31 | `3f9a397` | 发请求中峰值（0.5 KB 响应） | 峰值 **117.94** = baseline 95.78 + **22.17**；发后稳态 112.14（+16.36） | 178.86 | 增量与 93a9800（+21.66）持平（硬线 B+30 内）；RT 602 ms。首次响应面板固定成本仍在，未动 |
| 2026-12-31 | `3f9a397` | 200 KB JSON（Raw 默认渲染上限 32,000 字符） | baseline 99.28 → Raw **120.24**（**+20.96**，修前 +45.60）；`raw_text_len` 32,000（修前 195,894） | 190.94 | 目标 ≤B+12 / 硬线 B+25：**相对增量达标**（+20.96，含首次响应面板固定成本 ~+15–20）；绝对值带 +35 事件 |
| 2026-12-31 | `3f9a397` | 同上切 Pretty | 再增 **+21.86**（141.78）；峰值 188.0（比 Raw +69.27） | 199.30 | **超目标 B+20，硬线 B+40 内**（增量相对 Raw，不受 baseline 里的 +35 事件影响）。Pretty 的 32k 字符 ≈1,300 行仍给 NSTextView 文档层拉 ~22 MB IOSurface（`vmmap` 看到），瞬时峰值（比 Raw +69.27，修前 +42.87）反而更高 → 遗留：Pretty 要按行数 / 可视窗口虚拟化渲染。RT 676 ms |
| 2026-12-31 | `3f9a397` | 同上点「显示全部」（opt-in 完整 Pretty） | **169.27**（`expanded_text_len=290,914`） | — | 新指标：默认上限之外的展开路径（约 +49 over Raw），用户主动点；仍受「复制/另存为」完整可用 |
| 2026-12-31 | `3f9a397` | 开历史窗 / 关窗（200 条） | 开 **+17.47**（114.97）；关后 111.92（**+14.56**） | — | bench 全量流程下与 93a9800（+17.13 / +14.49）基本持平；**同一二进制单独复测**（HistoryTextBlock 之后）：开 +14.61、关后残留 +11.58；`leaks` 0 leaks、二次开窗 +0.7 MB、`malloc_zone_pressure_relief` 无效 → 残留是一次性 SwiftUI/AppKit 视图图缓存。未达「回落 ≥2/3」目标 |
| 2026-12-31 | `3f9a397` | 闲时 CPU 10 s | 95.22（= 基线 + 事件） | 153.70 | **OK**：CPU 增量 0.000 s，峰值 0.01% |
| 2026-12-31 | `3f9a397` | 图片预览 1200×800 | 基线 95.28 → 125.75（**+30.44**） | — | 与 93a9800（+30.79）持平；增量不含事件。RT 570 ms |
| 2026-12-31 | `3f9a397` | `scripts/test.sh` | — | — | **81.5 s**，**2037 tests**（Core 1513 + App 524）0 失败，exit 0 |
| 2026-12-31 | `3f9a397` | `--self-test` | 峰值 **4.69** | 18.64（峰值） | 12/12 passed；RT 中位 44 ms |
| 2026-12-31 | `3f9a397` | Core JSON 微基准（200 KB） | 进程 max RSS 24.53 | — | `prettyJSON` 32.53 ms、`validateJSON` 25.63、`tokenize` 21.16、`tokenizeRanges` 10.06、`minify` 31.70：较 93a9800 +2–6%，噪声内 |

| 2026-12-31 | `perf/render-virtualize`（构建 `4ecc4109…`，基线 `be6855b`） | 响应文本按可见行虚拟化（`NSTableView` 只建可见行 + 显示文本落盘 `pread`；≤32k 仍 NSTextView）；完整文本默认显示、去掉 32k 截断/显示全部；换模式原地换 `document` 不重建；清状态/换响应即删显示文件 | 详细见 `docs/bench/REPORT-20261231-r3.md`（12:00–12:20 解锁期间实测；绝对数普遍带 +35 MB 输入法事件，一律看同进程相对增量） | — | 200 KB JSON **Raw B+20.96 → B+8.75~9.95**（完整 195,894 字符）；**Pretty 再增 +21.86 → +3.02**（另轮 +8.95 为 allocator 释放抖动，heap 只 +0.81 MB）；**Raw→Pretty 切换峰值 +69.27 → ≈0**（100 ms 采样不高于 Raw 稳态）；「显示全部」路径删除；600 行大文本 Text 相对 Raw −0.06；树状相对 Raw +15.89（未改，Raw 变轻后显出来） |
| 2026-12-31 | 同上 | 模式来回切 Raw↔Pretty / 小响应 / 大文本 | — | — | Raw↔Pretty×3 稳态 119.2↔120.0↔120.3↔120.5（有界）；小 0.5 KB 发请求 峰值 B+22.24 / 稳态 B+16.47（与 r2 持平，小响应仍 NSTextView）；600 行 text/plain Raw B+8.30 → Text −0.06、峰值 +0.1 |
| 2026-12-31 | 同上 | 首次响应固定成本拆解（0.5 KB，vmmap+heap 组内差） | 100.30 → 117.78（**+17.48**） | — | `mapped file` +11.37 MB + `__TEXT` +7.78 MB（AppKit/TextKit/CoreText 首次代码页）、`IOSurface` +6.34 MB（window backing surface）、图形层 ~+7 MB、heap malloc 合计仅 **+2.58 MB**（最大项字形 advance 缓存 0.39）。大响应虚拟化路径首响应只 B+8.8~9.9（不初始化 TextKit）；小响应要再降需把 ≤32k 也改虚拟化（失 ⌘F/字符选中），未做 |
| 2026-12-31 | 同上 | 历史窗 开 / 关后残留（200 条） | base 102.08 → 开 **+17.58** → 关后 **+14.48**（二开 +3.74、二关残留 +14.84；另轮 +17.6 / +14.46） | — | 关窗显式摘 `contentViewController`/`contentView`/delegate 后残留不变；vmmap/heap diff：`mapped file` +8.60 + `__TEXT` +5.84 + `__LINKEDIT` +1.33 MB（框架映射代码页）+ heap +4.71 MB（non-object 2.21 + CoreSVG/SF Symbol 解析缓存 ~1.6）→ 系统框架页与进程级符号缓存，对象释放不归还；未达 B+5，评估不值得为它重写历史窗 |
| 2026-12-31 | 同上 | `scripts/test.sh` | — | — | **2050 tests**（Core 1513 + App 537）0 失败；lint 0/0；新增 `VirtualTextSupportTests` 18 项、`ResponseTextRenderPolicyTests` 改 4 项、`JSONEditorSupportTests` 两处大响应断言改 `characterCount`+虚拟化 |
| 2026-12-31 | 同上 | 冷启空载 10 s | 85.83 / 81.78（2 轮都带 +35 输入法事件；启动路径本轮未改） | — | 未改路径；绝对值随输入法事件 |

**2026-12-31 第三轮（bench v2 四段口径，脚本 `038431d`，App 源码 `be6855b`）**：全量 11 场景 `ok`（8 GUI + 3 无窗口），每场景 3 轮中位；详见 [`bench/REPORT-20261231-benchv2.md`](bench/REPORT-20261231-benchv2.md) 与 [`bench/038431d-20261231.json`](bench/038431d-20261231.json)。`recentProjectsRestored=true`。8 个 GUI 场景里 7 个 3/3 命中 HIToolbox（`hitoolbox_suspected_runs=3`）、`idle_cpu_10s` 1/3 —— 绝对数带 +~35 MB，看 delta。

| 日期 | commit | 场景 | 四段（MB）：baseline → peak / steady / released | RSS (MB, 参考) | 判定与备注 |
|---|---|---|---:|---:|---|
| 2026-12-31 | `038431d` | 冷启空载（10 s 稳态） | n/a → peak 80.70 / steady **80.44** / n/a（轨迹 1 s 80.59 · 3 s 80.59 · 10 s 80.44） | 136.33 | **超硬线 70**：3/3 HIToolbox（+35.14 台阶 @303 ms）→ 扣事件 ≈ 45.3。baseline / released 不适用 |
| 2026-12-31 | `038431d` | 打开演示项目 → B | n/a → peak 100.17 / steady **99.56**（2 s 点 99.80）/ n/a | 158.14 | **超硬线 85**：3/3 HIToolbox（+35.12，窗口出现后 ~0.3 s）→ 扣事件 ≈ 64.4（≈ 93a9800 的 66.70） |
| 2026-12-31 | `038431d` | 发请求 0.5 KB | 99.25 → **123.14（Δ+23.61）** / 117.33（+17.84）/ 113.28（+13.81，回收 **41.5%**） | 182.09 | #3 按 peak 判：**超目标 15、硬线 30 内**（余量 6.39）；RT 574 ms |
| 2026-12-31 | `038431d` | 200 KB JSON · Raw（stage raw） | 99.38 → peak 129.39（+30.08）/ steady **123.67（+24.36）** | 193.20 | #5 按 steady 判：**硬线 25 内擦线**（余量 0.64），超目标 12.4（含首次响应面板固定成本） |
| 2026-12-31 | `038431d` | 200 KB JSON · Pretty（stage pretty） | → peak 177.78（+78.47）/ steady **144.88（+45.57）** | — | #4 按 steady 判：**超硬线 40（+5.57）**；相对 Raw 再增 +21.21（r2 +21.86，持平）；切换瞬时峰值 +78.47 观察项 |
| 2026-12-31 | `038431d` | 200 KB JSON · 显示全部（show_all） | → peak 175.95（+76.64）/ steady 147.95（+48.64） | — | opt-in 290,914 字符；清空后 released 127.59（residual +28.28，回收 **64.0%**；3 轮 residual `[+28.28, −7.63, +31.58]`） |
| 2026-12-31 | `038431d` | 模式切换循环（Raw→Pretty→树状→Raw→清空） | 100.11 → 初始 Raw 稳态 124.74；Pretty +82.02/+48.88；树状 +56.24/+37.39；回 Raw +46.22/+40.58；released +35.38（回收 56.9%） | — | 峰值**不叠加**（最高 = 切 Pretty +82.02，后续更低）；稳态一次切换后回不到初始 Raw（+37～+41 vs +24.6） |
| 2026-12-31 | `038431d` | 历史窗开 / 关（200 条） | 102.27 → peak 120.02（+17.60）/ steady **119.81（+17.48）** / released 116.88（+14.45，回收 **17.9%**） | — | #7：超目标 15（+2.48）、硬线 25 内；关窗回落未达 ≥2/3（一次性视图缓存，0 leaks） |
| 2026-12-31 | `038431d` | 闲时 CPU 10 s | 100.27 → peak 100.27 / steady 100.20（Δ−0.07） | 161.17 | **OK**：CPU 10 s 增量 0.000 s，峰值 0.00% |
| 2026-12-31 | `038431d` | 图片预览 1200×800 | 100.50 → peak 139.03（+38.89）/ steady **132.27（+32.03）** / released 122.95（+22.66，回收 41.7%） | — | #6 按 steady 判：超目标 20、**硬线 35 内**（余量 2.97）；第 3 轮波动见报告 §7 |
| 2026-12-31 | `038431d` | `scripts/test.sh` | — | — | **103.8 s**，**2037 tests**（Core 1513 + App 524）0 失败，exit 0 |
| 2026-12-31 | `038431d` | `--self-test` | 峰值 **4.64** | 18.31（峰值） | 12/12 passed；RT 中位 43 ms |
| 2026-12-31 | `038431d` | Core JSON 微基准（200 KB） | 进程 max RSS 24.31 | — | `prettyJSON` 31.81 ms、`validateJSON` 25.33、`tokenize` 20.91、`tokenizeRanges` 10.16、`minify` 31.21：与 r2 同量级 |

**2026-12-31 第四轮（bench v2 四段口径，脚本 + App `perf/render-virtualize`，commit `b322820` / 二进制 `ab0f007a…`，已并 main）**：全量 11 场景 `ok`（8 GUI + 3 无窗口），每场景 3 轮中位；详见 [`bench/REPORT-20261231-r3.md`](bench/REPORT-20261231-r3.md) §7 与 [`bench/b322820-20261231.json`](bench/b322820-20261231.json)。`recentProjectsRestored=true`。脚本适配：`VirtualTextTableView` 暴露 AX 签名（`virtual-response-text` / `rows=…;lines=…;hash=…`），`bench_helper` 新增 `ax-virtual-text*` 四个命令；200KB 场景改 raw（等行数≥100）/ pretty（等签名哈希变化）两段（无「显示全部」），模式循环的 AXTextArea 0/1 改虚拟化表格 count 0/1。⚠️ 全量首跑 `json_200kb_pretty` 第 2 轮 AX 等待偶发超时（failed）；同 commit/同二进制 `--only json_200kb_pretty --runs 3` 重跑 3/3 ok，JSON 用重跑结果替换并注明。本轮 1/3~2/3 命中 HIToolbox（`json_200kb_pretty` 3/3），且该项在切 Pretty 时 35.1 MB `Malloc Large (empty)` 被 allocator 归还（Pretty steady 绝对值 80.64 < baseline 100.36，Δ−19.86 是无事件口径的假象；换算无事件 baseline₀≈65.1 → Raw ≈+9.5、Pretty ≈+15.5，相对 Raw +6.1）。对比 #88 基线（`038431d`）：Raw steadyΔ **+24.36 → +9.42**（rows 1651，完整 195,894 字）、Pretty steady 换算 **+45.57 → ≈+15.5**（rows 12534，完整 290,914 字）、Pretty 切换峰值 **+78.47 → +9.44**（无叠加）、「显示全部」删除；模式循环 Pretty peakΔ/steadyΔ **+82.02/+48.88 → +18.46/+18.43**、树状 **+56.24/+37.39 → +28.02/+27.91**、回 Raw **+46.22/+40.58 → +28.26/+27.37**、released residual **+35.38 → +26.06**；发小请求 **+23.76/+18.01(+14.04，41.4%)** 持平；历史窗 **+17.14/+14.14（18.2%）** 持平；冷启 steady 81.33（1/3 命中）、B 98.11；闲时 CPU 0.000 s；图片 steady +36.53（未改，噪声内）；`test.sh` **2073 tests**（Core 1523 + App 550）/99.2 s / 0 fail；`--self-test` 12/12 · 4.67 MB；Core pretty 30.64 ms。GUI 交互复测（解锁后）：行点击/⇧↓ 范围/⌘C = 选中 3 行文本、PageDown 截图行号 28–55、右键「复制选中行」27 字符 /「复制全部」295,090 B、`leaks` 0 leaks、切请求后 `display-*.txt` 1→0。

**2026-12-31 第五轮（bench v2 四段口径 + 新场景 `settings_helper` / `watchdog`，main `df0f877` / 二进制 `340b9990…`）**：全量 12 场景 `ok`（9 GUI + 3 无窗口，`settings_helper` 为同二进制 `--only settings_helper --runs 3` 重跑 3/3 替换、JSON note 注明）；详见 [`bench/REPORT-20261231-r4.md`](bench/REPORT-20261231-r4.md) 与 [`bench/df0f877-20261231.json`](bench/df0f877-20261231.json)。脚本：`stop_app`/`cleanup` 改 `bench_helper quit`（NSRunningApplication.terminate，⌘Q 路径）——direct 变体开着进程守护，SIGTERM 会留 running 标记被 3 秒后重新拉起；新增 `settings_helper`（菜单「设置…」→ helper 进程/窗口 → 主进程 peak/steady + helper 自身 footprint/RSS/CPU → 关窗 helper 退出 → released；再开/关 2 轮看累计）与 `watchdog`（launchd agent 10s footprint/RSS/CPU、正常退出 6s 不拉起、重启后 peak/steady 与 agent 重建）。**本轮首次直接测到无 HIToolbox 事件的 clean 基线 B ≈ 58.5–58.7 MB**（`idle` run2 58.66 / `image` run3 58.52 / `watchdog` run1 58.25；r3 的「无事件 65.1」是换算值）→ 扣事件后打开项目稳态 ≈58.6 ≤ 目标 65。HIToolbox 命中：cold 3/3（~203ms 18–31MB 台阶，2/3 过 20 阈值）、open_demo 3/3、send 2/3、pretty 2/3、mode 2/3、history 2/3、idle 2/3、image 1/3、settings 2/3、watchdog 1/3（note：带事件基线 ≈94.2–95.4，事件 ≈+35.6–36）。对照 r3：发请求 **+22.75/+16.75（residual +13.93，38.2%，RT 615ms）** 持平；Raw steadyΔ **9.42→10.11**（目标 12 内）；Pretty steadyΔ median −13.78（2/3 轮事件归还，绝对值 81.0 ≈ cleanB+22.4；run1 未归还 +19.03）——**可比口径 mode_cycle Pretty steadyΔ 18.43→18.46 持平**，判不回归、换算超目标 2.4 记观察；Pretty 切换 peakΔ +10.14（不叠加）；mode 循环 raw0 +10.06 / tree 27.41 / raw 26.67 / residual 23.14（r3 26.06）；历史窗 **+17.97 / residual +14.96 / 回落 17.5%**（r3 +17.14/+14.14/18.2%，RT 407→805ms）；图片 **peak +37.46 / steady +30.85**（r3 40.47/36.53，硬线 35 内）、无事件轮 residual +23.56；闲时 CPU 0.000–0.001s；**settings_helper：主进程 peakΔ +0.58 / steadyΔ +0.59 / residualΔ +0.69，cycle1/2/3 released 94.94/94.64/92.39（growth median 0.00；事件归还轮回到 60.61 ≈ cleanB+2），helper footprint 39.19 / RSS 91.33 / CPU ~0 / 关窗退出 102ms / 3 轮 3 个不同 pid 无残留**；**watchdog：agent footprint 2.73 / RSS 12.22 / CPU 0，正常退出 agent 消失 116ms、6s 不拉起、标记/label 清零 3/3，重启 steadyΔ −0.35（run2 无事件轮 restart peakΔ +0.10）、agent 重建 1296ms 新 pid、重启后 agent 2.70/12.22**；`test.sh` **2303 tests / 106.2s / 0 fail**；`--self-test` 12/12 · 4.80MB · RT 54ms；Core pretty 32.01ms（+4.5%）。最新 main `9c0ec56`（含 `c82f3b7` 分组树）重建 sha `86bde909…` 抽查：cold 77.44（事件 +36.97）/ B 93.83（事件 26.25，clean≈58.3）/ settings_helper 三轮无增长（60.36/60.33）。**没有超硬线项**；需修/观察项：启动到窗口 RT 冷启 592→891ms（+299ms，未采样栈，候选 watchdog 登记/AppHelper 初始化/二进制 +1.03MB）、清空响应后残留 +18~22（r3 换算 +14.31，需干净窗口 A/B）、Pretty 换算 +22.4 超目标 2.4（不回归）、历史窗 RT 407→805ms、冷启 3/3 撞事件无干净样本。

**2026-12-31 第六轮（r4 需修项核实 + 守护登记移出启动关键路径，main `20360e0` / 二进制 `ae1fa0e8…` / 17,859,104 B；产品 commit `a383f16`）**：详见 [`bench/REPORT-20261231-r5.md`](bench/REPORT-20261231-r5.md) 与 [`bench/20360e0-20261231.json`](bench/20360e0-20261231.json)（7 场景 × 3 轮：cold_idle / open_demo_project / history_window / json_200kb_pretty / image_preview_1200x800 / settings_helper / watchdog，19:32–19:52，屏幕解锁，`recentProjectsRestored=true`；测时机器高负载 load 5.8–10、Qoder Helper 200% CPU → RT 噪声 ±200–500 ms）。**启动 / 历史窗 RT「回归」不复现**（冷启打点 r3 `b322820` vs 当前 `7c3c62a` 逐阶段持平：main 进入 10.5/11.5、App.main→AppModel.init 131.5/132.2、willFinish 195.1/194.5、body1 278.4/279.0、body2 374.0/378.8、onAppear 476.3/477.8、didFinish 进入 482.6/483.9、窗口上屏 686.2/673.4 ms，差 ≤4 ms；交替 A/B 5+5 冷启中位 r3 812 vs 当前 807、main 路径构建 854 vs 856；历史窗 show→NSWindow(contentViewController:) r3 210.6 vs 当前 206.2 ms、总 RT 458 vs 484；r4 的 891 / 805 是 #102 bench 并发时测的）。**真正的关键路径同步段 = watchdog `SMAppService.agent` 登记 / 状态刷新 21–45 ms**（打点：worktree 22.3/26.2/32.7、main 路径 alreadyRegistered 21.4、重建后首次登记 43.4）→ `a383f16` 拆两段：`writeRunningMarkerBeforeFirstFrame()`（didFinish 同步只写 running 标记 ~1 ms）+ `finishLaunchingRegistration()`（首帧之后：主窗口 `didBecomeKeyNotification` 或 0.5 s 保底、`WatchdogRegistrationDeferral` 只触发一次，再跑包 `WatchdogController.applicationDidFinishLaunching` 清崩溃状态 + 登记 / 刷新 agent）；正常退出 / 提前退出照常删标记。测试 +11（`WatchdogSupportTests`，总 **2365** = Core 1593 + App 772）；lint 0/0；xcodebuild BUILD SUCCEEDED 0 compile warning；main 上 test.sh 2365 绿。**守护 e2e（main 路径）**：spawn → 窗口 698 ms，此刻 running.json 已写；窗口后 agent 在、label 已登记、marker 在；`kill -9` → 4.15 s 后新主进程（带 `--watchdog-relaunch`、窗口 519 ms）拉起；正常退出 → agent 消失 / label 注销 / marker 删、6 s 无拉起。**r5 bench（20360e0）**：cold RT 866（713/866/1239）、steady 76.47（2/3 事件）；open_demo RT 997、B 94.36（3/3 事件）；history RT 579、steadyΔ +18.38 / residual +15.23（改前基线今天 519 / +18.46 / +15.58；r4 805）；json raw steadyΔ +10.05、pretty steadyΔ −14.90（2/3 轮事件在 Pretty 归还，绝对值 79.13 ≈ cleanB+20.6）、residualΔ **+15.13**（改前基线今天 +18.55 / +17.86；r4 +18~22）、pretty_rt 274；image peakΔ 36.56 / steadyΔ 29.88 / residualΔ +16.98（改前基线 37.15 / 30.53 / 22.84；r4 37.46 / 30.85 / 23.56）、RT 650；settings_helper 主进程 peakΔ +0.64 / steadyΔ +0.66 / residualΔ +0.61、`cycles_growth 0`、helper 39.13 footprint / 91.55 RSS / 关窗退出 89 ms、3 个新 pid 0 残留；watchdog agent 2.77 footprint / 12.25 RSS / CPU 0、正常退出 agent 消失 118 ms、`relaunched_after_quit=0` / `label_after_quit=0` / `marker_after_quit=0`、重启 `agent_recreate_ms=1053`、pid 换新、`agent_present=1`、`marker_while_running=1`、重启后主进程 steady −0.13。**内存残留核实（`vmmap -summary` + `heap`，main 构建 7c3c62a）**：image 场景 baseline 94.5（含事件）→ response 127.3 → released 119.6（+25.1）；增量主要是 **CG Raster Data +3.76、CoreAnimation +3.63、CoreUI Image Data +0.69、IOAccelerator (graphics) +0.99、owned unmapped (graphics) +2.42 MB** 与 `heap` 的 **Swift Metadata +4.06 MB**、methodCache +1.44、SwiftUI `PlatformItemList.Item` +1.17、`AnyTrackedValue` 字典 +1.10 —— 图形层缓存 + Swift 运行时元数据 + SwiftUI 缓存，无应用级大对象常驻（同 r3 §4.1/§4.2 结论）；json 场景 pretty 78.5 → released 77.8，`heap` 减少的正是 `_ContiguousArrayStorage<VirtualTextRow>` −786,432 B 与 SwiftUI item / 字典 / CFString / closure（响应数据确实释放），残留 ≈ cleanB+19 属首次响应面板框架成本。**结论：清空残留不是 r3→r4 的新增长，也没有可低成本回收的应用对象**；Pretty 稳态可比口径（mode_switch_cycle r4 18.46，本轮没重跑该场景）不回归。清理：r5 只重跑 7 个相关 GUI 场景（send_local_request / mode_switch_cycle / idle_cpu_10s 未重跑——改动不碰那几条路径）；worktree / 分支 / 临时脚本已清；未改 `scripts/bench.sh`。

**2027-01-01 第七轮（v0.1.1 发版前验证 · 模块定向 5 场景，main `61399b3` / 二进制 `f4a5a53e…` / 18,019,600 B）**：详见 [`bench/REPORT-20270101-r6.md`](bench/REPORT-20270101-r6.md) 与 [`bench/61399b3-20270101.json`](bench/61399b3-20270101.json)（`--only settings_helper,history_window,cold_idle,open_demo_project,send_local_request`，5 场景 × 3 轮，02:36–02:43，屏幕解锁，`recentProjectsRestored=true`，`axTrusted=true`，`hitoolbox_suspected_runs=0`，load 3.6–5.5）。**按全局规则只跑本轮改动到的模块**：设置窗/helper（超时输入修复）→ settings_helper；版本历史显示层 → history_window；响应面板按钮 / 工具栏 A6 / 告警条 → send_local_request、open_demo_project、cold_idle；Core `RequestTimeoutLimit` 纯逻辑不跑。**数字（3 轮中位）**：`cold_idle` RT 561 / peak 59.94 / steady 59.59；`open_demo_project` RT 783 / steady 77.34；`send_local_request` base 77.33 → peak 96.14 / steady 90.91 / released 91.31（Δ 18.84 / 13.67 / 13.93，回收 24.6%）RT 513；`history_window`（200 条）Δpeak 18.42 / Δsteady 18.23 / Δresid 15.22（r5 18.66 / 18.38 / 15.23）、RT 404（r5 579）；`settings_helper` 主进程 Δpeak +0.46 / Δsteady +0.45 / Δresid +0.45、`cycles_growth 0`、helper footprint 38.56 / 关窗退出 100 ms / 残留 0（r5 +0.64 / +0.66 / +0.61、39.13、89 ms）。**无回归**；绝对值比 r5 好是空载（r5 高负载 + HIToolbox 台阶）。未跑 json_200kb_pretty / image_preview / mode_switch / idle_cpu_10s / watchdog（沿用 r5）。**同轮还发现并修了真 bug**（见 QA-REPORT §8.2）：设置「超时（秒）」用 `TextField(value:format:.number)` 键入时千分位重排吃掉位数（`30303030` → `3,030` 被当 3030 存进偏好）→ 改字符串输入 + `commitTimeoutText` 校验（`611c3ef`）；main test.sh Core 1598 + App 798 = 2396、lint 0/0、xcodebuild 0 warning；CI `2296e9c` success。

> **⚠️ 输入法菜单事件（2026-12-31 r2 bench 的解释变量）**：某些进程启动后 ~1.5 s 内，HIToolbox 会为当前输入法往菜单栏装菜单（采样栈：`ActivateTSMDocument_GetMenu_TimerHandler → utTryToSetupInputMethodMenu → IMKClient_Modern menuWithCompletionHandler → CreateMenuData`），一次分配 ~70 MB 后释放，留下 **35.1 MB `Malloc Large (empty)`** 不归还（`vmmap` 可见）。实测：旧 main 构建（`93a9800`，把自动检查偏好关掉）同样 50.8 → 86.5；新构建手动 11 轮里 4 轮触发；本次全量 bench 12+ 个进程全部触发 → **所有绝对数字整体 +~35 MB**。它与 tRequest 代码无关（输入法/AppKit 行为），测量口径上要么等一个没触发的窗口，要么把「基线 / 增量」当同比口径；不要在它面前改预算硬线。

### 5.4 PR 前自查（5 步）

1. 这次改动碰没碰 §3 里的任何一条规则？碰了就在 PR 里写「按 R?/T?/W? 实现」。
2. 有没有在 SwiftUI `body`、`didSet`、或每次按键里新增「整段文本 / JSON / 图片」的计算？（grep：`tokenize`、`validateJSON`、`prettyJSON`、`ResponseBodyDisplay.make`、`NSImage(data:`、`String(data:`）
3. 新增的窗口 / 任务 / 定时器 / 观察者，关闭/结束时释放了吗？（`static var`、`isReleasedWhenClosed`、`Timer`、`asyncAfter`、`addObserver`）
4. 跑 §5.2 里涉及的场景，没有超 §2 的硬线；超了就修或按 §2.2 写理由。
5. 结果填进 §5.3 表格（没实测就留「待实测」，不要编数字）。

### 5.5 待做：`--memory-probe`

- 目前 `--self-test` 完全不量内存（`SelfTestEntry.swift`）。建议加一个 `--memory-probe`（或 `--self-test --memory-probe`）：
  - 无窗口模式：在每个自检步骤打 `proc_pid_rusage(RUSAGE_INFO_V4).ri_phys_footprint` + `ri_resident_size`，输出 `MEM <step> footprint=… rss=…`，便于 CI 抓回归；
  - GUI 模式（可选，需用户同意）：启动后按定时打点、退出前 dump。
  - 不实现，只登记为待做。

---

## 6. 现有实现审计（只读代码，`main` `9a031ad`；未起 GUI、未改代码）

> 行号只对基线 `9a031ad` 有效；2026-12-30 质量修复批次已把 §6.2 的 H1–H7 全部整改（下表「状态」列），当前实现见 CHANGELOG「质量审计」一节。

### 6.1 [P0] 违反 §3.1 响应体铁律的几处（本轮用户点名）

| # | 位置 | 现在做了什么 | 违反 | 整改方向 |
|---|---|---|---|---|
| **P0-A**（已整改 · `feat/response-streaming`） | `Sources/TRequestApp/AppModel.swift:142-154`（`response.didSet`，第 147 行调 `ResponseBodyDisplay.make`） | 每次响应到达就整段分类 + 截断解码 + `validateJSON` + `prettyJSON`，把 `text` 和 `prettyText` 两份都算出来放 `@Published responseDisplay` | R2 / R3 / R4 | `response` 只存 body 引用（或落盘路径）；`responseDisplay` 改成按需：切到 Pretty 才解析该段；分类只看 Content-Type + 头 4 KB |
| **P0-B**（已整改 · `feat/response-streaming`） | `Sources/TRequestCore/JSON/ResponseBodyDisplay.swift:115-190`，`decodeText` 在 `:209-218` | `decodeText` 先全量 `String(data: body)` 再 `prefix(limit)`；`make` 里同时跑 `validateJSON(shown)`（:168）和 `prettyJSON(shown)`（:178），并把 `text` + `prettyText` 两份都留着（:149） | R1 / R2 / R3 / R8 | 只解前 `limit` 字符对应的字节前缀；`pretty`/`validate` 从 `make` 里拿出来，改成用户切 Pretty 才做；`text` 与 `prettyText` 不要同时常驻 |
| **P0-C**（已整改 · `feat/response-streaming`） | `Sources/TRequestCore/HTTP/HTTPClient.swift:115-141, 160-180`（`session.dataTask`） | 整个响应体收进内存 `Data` → `HTTPResponse.body`，无大小上限、无落盘、无流式 | R1 | `downloadTask` 落临时文件 / 超阈值（8 MB）切落盘；`HTTPResponse` 改持文件 URL + byteCount；大文件另存直接搬文件 |
| **P0-D**（已整改 · `12dce10` + `feat/response-streaming` 补缓存与文件读取） | `Sources/TRequestApp/ResponseImageView.swift:32-63`（`init` / `makePreview`）、`ResponsePanelView.swift:293` 调用点 | **已整改（`12dce10`）**：改 `CGImageSourceCreateThumbnailAtIndex` 下采样（长边 ≤ 2048）+ 元数据读原图尺寸；`isImageCopyable`（`ResponsePanelView.swift:371`）只判格式 + 大小不再解码；`copyImage` 直接写原始字节。**遗留**：`ResponseImageView.init` 仍每次 `bodyContent` 重建都 `makePreview` 一次（无按响应/字节标识缓存）→ 面板可见期间任何刷新都会重新解一张缩略图（最坏 2048² RGBA ≈ 16 MB 临时） | R5 | 按 `response` 标识（如 body 哈希 / `byteCount + 首 64 字节`）缓存缩略图；或把预览对象挂到响应派生缓存里只在响应变化时生成；长边按容器 × scale 算（不必 2048） |
| **P0-E**（**已整改 · 发送侧 `feat/upload-streaming` + 项目 JSON 文件引用 `perf/body-storage`**） | 上传路径（`9a031ad` 请求体类型编辑器刚落地）：`Sources/TRequestApp/BodyEditorSupport.swift:110,136-156`（`loadBinaryFile`：`Data(contentsOf:)` 整份读，上限 20 MB → `base64EncodedString()`）；`Sources/TRequestCore/Models/RequestBody.swift:61`（`.binary(base64: String)`：文件以 base64 文本存在请求 JSON 里）；`Sources/TRequestCore/HTTP/BodyEncoder.swift:70-75`（发送时 `Data(base64Encoded:)` 解回整块 Data）、`:65-68, 134-141`（multipart 每个文件 `Data(contentsOf:)` 进内存，全部 part 拼成一个 `Data`） | 20 MB 文件 → 20 MB `Data` + 26.7 MB base64 字符串（还写进项目 JSON / 草稿 / 撤销快照）；multipart N 个文件 → 全部读进内存再拼成完整 body；发送时再复制一次解码后的 Data | R6 / R1 / R8 | 二进制/文件 part 只存**路径**（不 base64 内嵌）；上传走 `uploadTask(with:fromFile:)` 或把 multipart 流式写到临时文件再 `fromFile:`；发完删临时文件；`loadBinaryFile` 只读大小不再读内容 |

> **整改状态（2026-12-30，`feat/response-streaming`）**
> - **P0-A / P0-B / P0-C 已整改**：`HTTPClient` 改用 `URLSessionDataDelegate` 流式把响应体写进落盘文件（`<项目>/.trequest/cache/response-<uuid>.body`，没打开项目时用系统临时目录 `tRequest-response-cache/`），`HTTPResponse` 只持 `ResponseBody`（文件 URL + 字节数，`deinit` 删文件）；`ResponseBodyDisplay` 只剩分类（Content-Type + 前 4 KB 嗅探，不解码整段、不解析 JSON）；文本按需读 `ResponseTextSlice`（`limit × 4` 字节前缀，按 Character 截断）；`AppModel.response.didSet` 只清缓存不预计算——`ensureResponseDisplayLoaded()` / `loadResponseText(pretty:)` 由视图按需调用；默认不解析（JSON 默认 Raw，切 Pretty 或点格式化才跑 `JSONTools.prettyJSON`），同一时间只保留当前显示的一份文本；历史预览 `RequestHistoryPreview.make` 只读前 4 KB；图片预览 `CGImageSourceCreateWithURL` 从文件下采样、按 `byteCount` 判 32 MB 上限、缩略图挂在 `.task(id: body.fileURL)` 的 `@State` 上按响应缓存一次；「另存为…」直接 `FileManager.copyItem` 落盘文件；`HTTPDownloadProgress` 进度回调接到 `AppModel.downloadProgress` + 响应区「下载中 x / y」。
> - **清理策略**：每个响应独占一个文件、`ResponseBody` 释放即删（新响应替换旧响应自动删旧文件）；缓存目录首次使用时扫一遍删掉超过 24 小时的遗留文件（`ResponseBody.staleFileMaxAge`）；取消 / 超时 / 网络错误 / 写盘失败立即删掉写了一半的文件（单测覆盖）。
> - **P0-D 遗留项已补**：`ResponseImageView` 的缩略图按 `body.fileURL` 在 `@State` 里只解一次，`CGImageSource` 走文件 URL 不读 `Data`；长边仍固定 2048（按容器 × scale 自适应留待以后）。
> - **P0-E 已整改（项目 JSON 内嵌也去掉了，`perf/body-storage`）**：新 `BinaryBodyStorage`（`Sources/TRequestCore/Store/BinaryBodyStorage.swift`）+ `RequestBody.binaryFile(path:byteCount:sha256:)`——`ProjectStore.save(collection:)` 把解码后 **≥ 16 KB** 的 `.binary(base64:)` 外置到 `.trequest/files/<sha256>.bin`（0600、目录 0700、原子写、同 sha 复用），集合 JSON 只写 `{ "type": "binary", "binaryFile": "files/<sha>.bin", "byteCount": N, "sha256": "…" }`（旧内联 `base64` 仍能解码，`schemaVersion` 不变）；`listCollections()` 校验 sha256 后读回 `.binary(base64:)`（内存 API 与旧版一致），文件缺失 / 路径非法 / sha256 不匹配 → 记 `store.warnings`、保留 `.binaryFile` 引用不崩，发送时 `BodyEncoder` 抛 `binaryFileUnavailable` / `binaryFileCorrupted`（`RequestPreparer` 传 `binaryFileBaseDirectory` = 项目 `.trequest/`，校验后流式复制到请求体临时文件再 `uploadTask(fromFile:)`）；旧项目下次保存自动迁移成引用；`ProjectStore.cleanupOrphanBinaryFiles()` 回收没被任何集合引用的孤儿 `*.bin`（有集合文件解析失败时放弃清理）。**内存里仍会读回完整 base64**（App 草稿 / 发送 API 未改 lazy；撤销快照是内存对象，不落盘）——已明确接受：重点是项目 JSON / Git / 导出不再带 base64。
> - **P0-E 发送侧已整改（`feat/upload-streaming`）**：`BodyEncoder.encodeForUpload` 把大请求体流式写到临时文件（`RequestBodyFile`，默认系统临时目录 `tRequest-request-body-cache/`，复用 `ResponseBody` 目录清理；`HTTPClient` 传了 `storageDirectory` 时用项目 `.trequest/cache/`）；multipart 含文件分片始终流式落盘（256 KB 分块 `FileHandle` 拷贝，不整块 `Data(contentsOf:)`）；raw / form / 纯文本 multipart 超过 `streamingThreshold`（256 KB）落盘；大 binary base64 流式解码落盘（小内容仍走旧内存路径）；`HTTPClient` 对 `preparation.bodyFile` 走 `uploadTask(with:request, fromFile:)`，新增 `uploadProgress`（`didSendBodyData` 节流回调），成功 / 失败 / 取消都删请求体临时文件；`RequestPreparation` 新增 `bodyFile` / `bodyByteCount` / `isBodyFileBacked`。**仍残留（下一轮）**：项目 JSON 里 `.binary(base64:)` 依旧内嵌 base64（`BodyEditorSupport.loadBinaryFile` 仍整块读文件转 base64、上限 20 MB；草稿 / 撤销快照同样带着这串 base64）——要彻底解决得让 binary 只存**文件路径**（参考 `ResponseBody` 生命周期）并做项目 JSON `schemaVersion` 迁移；本轮不动项目 JSON 格式。
> - 实测口径：`feat/upload-streaming` 只跑单测（514 项）+ `xcodebuild build`，**未起 GUI、未测真机 `footprint`**；§5.3 实测表仍「待实测」。

### 6.2 其它热点（按影响排序；与 §6.1 的 P0 一起挑 top5）

| # | 位置 | 现状 | 影响（估算） | 建议 |
|---|---|---|---|---|
| **H1**（✅ 已整改：`JSONTools.tokenizeRanges` 只产出 kind + range、不造 String；`UTF16Units` 直接读 `NSString` 不复制 `[UInt16]`；高亮走 `tokenizeRanges`） | `Sources/TRequestCore/JSON/JSONScanner.swift:38-48` | `tokenize` 先 `Array(text.utf16)`（200k 文本 400 KB），每个 token 再 `ns.substring` 造一份 `String`（:48）；20 万字符 JSON 约 5–7 万 token | 一次高亮的临时峰值 ~5–7 MB（token 数组 ~2.5 MB + 短串堆分配 2–3 MB + units 0.4 MB），释放后留在 `Malloc Large (empty)` | 高亮路径用 `includeText: false` 的轻量 token（只 range + kind）；`units` 改成直接读 NSString 的 `character(at:)` 或不留整份数组 |
| **H2**（✅ 已整改：`highlightNow` 只处理「可见区 ± `visibleHighlightPadding` 4000 码元」，`setAttributes` 与上色都只在这个窗口；滚动时再补染可见区） | `Sources/TRequestApp/CodeTextEditor.swift:294-319`（`highlightNow`），阈值 `:47` | 防抖 0.12s 后**整段**（≤200k）tokenize + `setAttributes` 全 range（:309-316） | 配合 H1，每次停顿 ~5 MB 临时；只读响应体每次换模式也会再跑一次 | 先保持阈值；大文本优先只染可见区；配合 §6.1 P0-A/B 把 Pretty 变成按需 |
| **H3**（✅ 已整改：`LineStartIndex` 按编辑范围增量更新行首（`shouldChangeTextIn` 记下编辑 → `textDidChange` 里 `applyEdit`），不扫全文；`sizeToFit` 挪进 0.12s 防抖） | `Sources/TRequestApp/CodeTextEditor.swift:232, 392-400`（`refreshLineCount`） | **每次按键同步** O(全文) 扫行（`string.lineRange(for:)` 逐行），比 0.12s 高亮防抖早 | 200 KB / 5k 行文本每次按键 ~5k 次 lineRange（CPU + 临时 NSString）；未造成内存泄漏但拖输入 | 行号重算并入同一防抖（或 > 50k 文本延迟到停顿/滚动） |
| **H4**（✅ 已基本整改：`append(_:to:)` 用内存列表追加——不重读文件、单次编码写盘；App `appendHistory` 走它。仍整文件原子重写、未加 0.5s 防抖合并；`IOStats` 记录读写次数供单测断言） | `Sources/TRequestCore/History/RequestHistoryStore.swift:77-88`（`append` → `load()` :68 → `decodeEntries` :131-150） | 每发一条历史：整文件 `JSONSerialization` 成 ObjC 图 → 每条再 `data(withJSONObject:)` → `JSONDecoder` → 全量 `JSONCoding.encode`（pretty + sortedKeys）写盘；`AppModel.swift:311/519` 明明已持 `historyEntries` | 200 条 × ~4 KB 预览 ≈ 文件 ~1 MB；单次 append 的临时对象图/再编码 ~3–5 MB，且每次请求都来一遍 | append 直接用内存数组裁剪后 `save`（不重读）；写盘防抖合并；后续换 JSONL / 单条文件 |
| **H5**（✅ 已整改：5 个辅助窗口共用 `AuxiliaryWindowHost`——`NSWindowDelegate.windowWillClose` 清静态引用，关窗即释放、重开重建；`CredentialManagerView` 关窗还清空明文草稿） | `HistoryView.swift:14,28`、`CredentialManagerView.swift:15,29`、`EnvironmentManagerView.swift:14,28`、`CurlImportView.swift:10,24`、`AppWindows.swift:62,70` | 五个辅助窗口都是 `private static var window` + `isReleasedWhenClosed = false`，关闭后 window / hosting controller / SwiftUI 视图 / NSTextView 全留在内存 | 每个窗口首次打开后常驻（未实测；估各 3–10 MB + 字体/布局缓存）；违反 W1 | 关窗清 `static var`（`NSWindowDelegate.windowWillClose`）或 `isReleasedWhenClosed = true` + weak |
| **H6**（✅ 已整改：`WorkspaceUndoHistory.maxUndoLevels = 50` → `undoManager.levelsOfUndo = 50`；`CodeTextView` 自带 `UndoManager` 同样设 50） | `Sources/TRequestCore/Undo/WorkspaceUndoHistory.swift:34-42` | `UndoManager()` 没设 `levelsOfUndo`（默认 0 = 不限），每次结构变更留一份 `collections` 快照（COW 共享未改部分，改动集合整份留在栈里） | 大集合 + 长会话线性增长；违反 W5 | `undoManager.levelsOfUndo = 50` |
| **H7**（✅ 已整改：一次发送一个 `CredentialCache`（脚本桥接 / `{{cred:id}}` / 认证注入共用，同 id 只解一次，发送完丢弃）；界面提示 `diagnose(presence:)` 走 `CredentialPresenceTable` 内存快照、不解密；`RequestPreparer.prepare` 内部也会包一层缓存） | `Sources/TRequestCore/Credentials/CredentialVault.swift:285-300, 485`；`AppModel.swift:1462`；`AuthInjector.swift:51,124` | 每次 `credential(id:)` / `loadCredential` 都 `readFile()` 整文件解析；`AppModel.credentialVault` 每次 new；一次发送里每个 `{{cred:id}}` / 认证注入各解一次 | 单次 KB 级、无泄露；但高频发送/多引用是隐性重复 I/O + 临时对象 | prepare 阶段一次性取本请求用到的凭证（用完即丢，不进 `@Published`）；不长期缓存明文 |
| **H8** | `Sources/TRequestCore/HTTP/HTTPClient.swift:76, 115-116` | `.ephemeral` 默认仍带 500 KB 内存 URL cache（§1.2 实测）；每请求新建 session 并 `finishTasksAndInvalidate`（不泄漏） | ≤ 500 KB / session（随 session 释放）；`useProtocolCachePolicy` 还可能导致重复请求读到缓存 | 显式 `urlCache = nil` + `.reloadIgnoringLocalCacheData` |
| **H9** | `Sources/TRequestApp/ResponsePanelView.swift:315-343` | 只读展示也把整段 `display.text` / `prettyText` 喂给 `CodeTextEditor`（NSTextView），200k 上限内 | 文本存储 + 属性 run + 布局，属于「200 KB 响应」那一档的主要开销（在 §2 第 4 行的预算内） | 配合 P0-A/B：展示层只拿当前段；超过阈值只给可见窗口 |
| **H10** | `Sources/TRequestApp/RequestEditorView.swift:36` → `AppModel.swift:406-414`；环境保存 `:1655-1663` | 草稿 0.6s 防抖、环境 0.5s 防抖 | 合规（不构成热点），列为「已做对的样板」 | 保持；新增写盘路径照抄 |

**Top 5**（汇报口径，按影响）：P0-A（`AppModel.swift:142-154` `didSet` 预计算 display/pretty）、P0-C（`HTTPClient.swift:115-180` 整块 body 进内存、无流式落盘）、P0-B（`ResponseBodyDisplay.swift:115-190, 209` 全量解码再截断 + make 里做 validate/pretty）、P0-E（`BodyEditorSupport.swift:136-156` + `RequestBody.swift:61` + `BodyEncoder.swift:65-75,134` 二进制/multipart 文件整块进内存 + base64 进项目 JSON）、H4（`RequestHistoryStore.swift:77-88` 每次请求整文件重读重写）。第 6：H1（`JSONScanner.swift:38-48` tokenize 全量造 String）。图片整图解码原为 P0-D，审计期间已由 `12dce10` 整改成 ImageIO 缩略图（留「每次 body 重建重解」一项）。

### 6.3 已经做对、别改坏的

- 响应体显示上限 200,000 字符 + 截断提示 + 被截断不 pretty（`ResponseBodyDisplay.swift:69`, `ResponsePanelView.swift` footer）。
- 高亮 200,000 UTF-16 阈值、0.12s 防抖、只改 attributes（`CodeTextEditor.swift:47, 286-319`）。
- 响应到达时算一次而不是每个 SwiftUI body 重算（**方向对，但触发点放错了**：应改成按需而不是 `didSet`，见 P0-A）。
- 历史只存快照 + ≤4096 预览、200 条上限、不进 Git（`RequestHistoryEntry.swift:12`, `RequestHistoryStore.swift:39`）。
- 凭证元数据明文、密文分开；列表走 `snapshot()` 不解密（`CredentialVault.swift:249`）；`InMemoryMasterKeyProvider` 只给测试。
- autosave / 环境保存防抖、换项目 flush、撤销栈换项目清空。
- `--self-test` 不启动 SwiftUI（`TRequestApp.swift:5-12`）。
- 图片预览已走 ImageIO 下采样缩略图（`ResponseImageView.makePreview`，`12dce10`；原图尺寸只读元数据）；`isImageCopyable` 不解码、`copyImage` 优先写原始字节（`ResponsePanelView.swift:371-392`）。

### 6.4 未来功能落地的内存约定（还没做，先写这里）

- **流式下载 / 大响应缓存（2026-12-30 已落地）**：`HTTPClient` 流式写 `<项目>/.trequest/cache/response-<uuid>.body`（无项目时系统临时目录 `tRequest-response-cache/`），`HTTPResponse` 持 `ResponseBody`（文件 URL + 字节数，释放即删）；查看器 / 文本片段 / 历史预览都只按 range / 前缀读；缓存目录首次使用清 24 小时以上遗留文件；`.gitignore` 已有 `.trequest/`。
- **SSE**：逐事件处理，不累积整段流；只保留最近 N 条事件在视图里。
- **WebSocket**：消息时间线只留最近 N 条 + 元数据；二进制帧预览走缩略图/前 N 字节。**后置脚本 / 断言求值（2026-12-31 已落地，`feat/websocket-complete`）**：每条入站文本消息各跑一次（消息文本按 `ScriptLimits.responseBodyByteLimit` 默认 64 KB 截前缀），二进制跳过；结果只保留最近 50 条消息（更早的置 nil、消息本身保留），每条消息最多 50 条断言 / 50 条日志（超出记 omitted），等待求值队列上限 32 条（超出记 backlog 跳过）；不落盘、不进历史。
- **GraphQL**：不要为了「自动补全」把 schema 全量常驻（按需加载，限制大小）。
- **脚本沙箱（JavaScriptCore）**：每个 `JSContext` 用完即弃，不常驻多份；响应对象按引用传，不整份复制进 JS 字符串。
- **批量并发 / Runner**：并发 ≤4（上限 8），每个结果只留摘要 + 预览；结果表不嵌完整响应体（PRD 已有要求）；每批 `autoreleasepool`。
- **OpenAPI 导入**：大 spec 流式/分块解析，不 `JSONSerialization` 整份成 ObjC 图后再转模型（或至少分阶段释放）。
- **图片预览**：见 R5；缩略图 + 按需解码原图（用户点开才解）。
- **二进制请求体 / 历史快照（2026-12-31 已落地，`perf/body-storage`）**：大二进制（≥ 16 KB）存 `.trequest/files/<sha256>.bin` 只留引用（`RequestBody.binaryFile`），小文件内联 base64；历史快照按 §3.2 N4 上限瘦身（binary 不存数据、raw/GraphQL 4 KB、form/multipart 8 KB、单条 64 KB）。新增落盘大字段照这两条：大二进制进 `.trequest/files/` + 引用，历史里只留字节数 / sha256。
- **本地版本历史（2026-12-31 已落地，`feat/local-history`）**：`.trequest/versions/blobs/<sha256>`（去重、0600/0700）+ `snapshots/<id>.json`（只引用 blob，不嵌内容）；`capture` 只扫白名单文本 JSON（≤ 1 MB），跳过 `.trequest/`、README、`.git/`、二进制 / 非 UTF-8；自动保存 2 分钟窗口合并，同一内容只存一份 blob；保留上限 200 条 / 30 天 / 100 MB（最近 10 条 + 24h 保护底线），超限自动 GC + 回收无引用 blob；坏 manifest 保守不删；恢复前预检全部 blob 并抓「恢复前」；行级 diff 自写 LCS（中间段 > 1M 单元退化、最多输出 4000 行）。内存上不常驻快照内容（窗口只持有当前选中文件的 diff）。
- **进程守护（2026-12-31 已落地，`feat/resident-watchdog`，direct-only）**：不随主进程常驻内存；开启时多一个**同二进制 watchdog 模式**的轻量 LaunchAgent 进程（`SMAppService.agent`，不初始化 AppKit / SwiftUI，只 Foundation + libproc）：实测 RSS **≈ 12.3–12.9 MB**、CPU 0–0.5%（1 秒一跳；标记 pid 命中时只做 1 次 `proc_pidpath`）。主进程侧只多两个小 JSON 文件（`~/Library/Application Support/tRequest/watchdog/running.json` / `state.json`，各 ~100 B）；正常退出（⌘Q）即注销 agent，不占常驻。不写轮询 daemon。

---

## 7. 一句话总结

- 冷启空载 **≤ 50 MB（硬线 70）**；打开演示项目 **≤ 65 MB（硬线 85，记为 B）**；响应 / 发请求 / 开窗都按「**B + 硬线**」看（§2）。
- 已整改：响应 `didSet` 预计算（P0-A）、响应流式落盘 + 读片段（P0-C / P0-B）、二进制/multipart 流式上传 + 项目 JSON 文件引用（P0-E，`perf/body-storage`）、历史快照大 body 瘦身（`perf/body-storage`）、历史追加不重读（H4）、tokenize 轻量 token（H1）、辅助窗复用（H5）、撤销栈上限（H6）、凭证缓存（H7）。
- 所有数字目前除 RSS ≈150 MB 外都是**估算 / 待实测**（§5.3）——第一次真机 `footprint` 采样后回来填表并据此校准硬线。
