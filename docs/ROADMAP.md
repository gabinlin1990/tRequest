# tRequest 路线图与待办总表

> 更新：2026-12-31（Asia/Shanghai）· 基线：`main`（安全加固 + 质量修复批次 + SSE 请求 + 代码生成 / Postman 导入 + OAuth2 + 网络设置 + 多级变量继承 + Runner Core / App 批量运行窗口合入后）· 单测：`scripts/test.sh` 1310 项全绿（Core 1083 + App 227）
> 用途：一眼看清「做了什么 / 还差什么 / 下一步做什么」。需求出处见 `docs/PRD.md`，设计见 `docs/ARCHITECTURE.md`，发版见 `docs/RELEASE.md`。
> 优先级：**P0** = 当前主线 / 发版前必须；**P1** = 核心价值，主线之后立刻排；**P2** = 可后置或看情况再定。
> 来源缩写：PRD / 架构§n / 竞品调研（`~/alma/scratch/feature-survey/REPORT.md`）/ HIG 调研（`~/alma/scratch/mac-interaction-style/REPORT.md`）/ 用户。

---

## 1. 已完成（截至 2026-12-31）

代码约 35,950 行（`Sources/` 110 个 Swift 文件），1310 个 XCTest（Core 1083 + App 227）。

| 块 | 内容 | 提交 |
|---|---|---|
| M0 工程与核心 | SwiftPM 包（`TRequestCore` 纯逻辑 + `TRequestApp` 壳）；`ProjectStore` 原子写 + 自动 `.gitignore` + `project.json`；`{{var}}` 插值；`URLSession` HTTP 发送、body 编码（raw / form / multipart / binary）、重定向策略模型 | `2b1ae31` |
| Xcode 直跑 | `-sectcreate __TEXT __info_plist` 内嵌 Info.plist，⌘R 直接出正常 app 窗口 | `96d91a7` |
| mac 原生 UI 重排 | unified toolbar + 分段 tab + 侧栏搜索/右键/拖拽 + 设置窗（⌘,）+ 帮助/快捷键表 | `3c1519e` |
| 侧栏交互 | 多选（⌘/⇧ 点）、右键分组、行内改名（Return/双击）、集合级撤销（⌘Z） | `59fd3fa` |
| `--self-test` | 无界面自检模式（内置 127.0.0.1 测试服务，不弹窗，退出码 0/1） | `fc1d93b` |
| 发版管线 | 签名 / 打包 / appcast / 一键发版（照 tShot：Apple Development + Hardened Runtime + 断言无 `get-task-allow` + appcast Ed25519 验签） | `0bec9c1` |
| 更新器 | 独立包 AppUpdater 接入：菜单「检查更新…」、启动延迟自动检查、设置「更新」区开关 | `1b9c12e` |
| URL 依赖 | AppUpdater 改 GitHub 版本化依赖 `0.1.0` + 入库 `Package.resolved`（零第三方运行时依赖不变） | `5aa5e1e` |
| 公开仓库 | GitHub 公开仓库 `gabinlin1990/tRequest` 与 `gabinlin1990/AppUpdater`（Apache-2.0，README/LICENSE 已入库） | 仓库层面 |
| M1 环境与变量 | 环境切换（按项目持久化）+ `RequestPreparer`（URL/头/体统一解析 + 未解析诊断）+ 环境管理窗（增删改名、防抖落盘）+ 未定义变量小字提示 | `e130d31` |
| M1 JSON 编辑器与响应查看器 | `CodeTextEditor`（等宽 / 行号 / 查找条 ⌘F / JSON 高亮 / 自带撤销）；JSON 工具（保序格式化、压缩、校验报行列，不走 `JSONSerialization`）；响应体 Pretty/Raw/Text、200,000 字符截断提示、复制、另存为原始字节 | `b5ccb83` |
| M1 cURL | `CurlParser` 导入窗口（⇧⌘I）、`CurlGenerator` 复制为 cURL（⇧⌘C / 侧栏右键 / 编辑区按钮）、环境解析与警告 | `804b883` |
| M1 请求历史 | `.trequest/history/history.json`（不入 Git，最多 200 条，只存请求快照 + ≤4096 字预览）；历史窗口（⇧⌘H）搜索 / 重放 / 载入到编辑器 / 删除 / 清空 | `9b4f87f` |
| M2 第一版 凭证 | Keychain 主密钥 + AES-256-GCM vault（AAD 绑定凭证 id、0600/0700、原子写）；Basic / Bearer / API Key 注入（显式头优先）；`{{cred:id}}`；凭证管理窗（⇧⌘K）+ 认证 tab 下拉 | `94af314` |
| M3 第一版 脚本 / 断言内核 | `ScriptEngine`（JavaScriptCore 沙箱：request / response / env / context / assert / console / credential，超时 / 日志 / 响应体前缀上限）、`AssertionEngine`（声明式断言 + 脚本断言共用求值）、`JSONPath`（纯 Core，未接 UI） | `0629606` |
| M3 接线 脚本 / 断言 UI | 发送流程编排 `RequestExecution`（前置 → 变量解析 → 发送 → 声明式断言 + 后置；context > 环境变量；前置出错中止发送）；`APIRequest` 脚本 / 断言字段 + `ProjectLocalState.contextVariables`（`.trequest/state.json`）；请求编辑区「脚本」「断言」tab，响应区「测试」tab（断言结果 / 脚本错误 / 日志 / 状态行摘要），环境菜单「清空变量上下文」 | `468e926` |
| M4 OpenAPI Core（导入 / 导出） | `TRequestCore/OpenAPI/`：自写 YAML 子集解析器 `MiniYAML`、`OpenAPIImporter`（3.0 / 3.1 + Swagger 2.0 尽力而为；按 tags 分组、`{id}`→`{{id}}`、`$ref` 环 / 深度保护、`x-` 扩展汇总 warning、security 只提示不写凭证）、`OpenAPIExporter`（3.0.3 子集、敏感头 / 值不导出、可回读往返）；**未接 App** | `feat/openapi` |
| M4 迁移 / 代码生成 App 接线 | 文件菜单「导入 OpenAPI…」⇧⌘O（JSON/YAML ≤10 MB，预览 sheet 确认后按 tag 建集合，可撤销）/「导入 Postman…」⇧⌘P（自动识别 Collection v2.1 或 Environment，secret 留空）/「导出 OpenAPI…」⇧⌘E（范围选当前项目或某集合，NSSavePanel 写 JSON，warnings 展示）；请求编辑区 / 侧栏右键 / 编辑菜单「复制为代码」四语言（cURL / Swift / Python / JavaScript，按当前环境解析）；后台线程解析与写盘 | `feat/core-ui-wiring` |
| M1 SSE 请求（第一版） | `APIRequest.requestMode`（`.http` / `.sse`，`.http` 不写键、旧 JSON 字节不变）；`TRequestCore/SSE/`：`SSEParser`（WHATWG 增量解析，CRLF/CR/LF、跨 chunk UTF-8、1 MB 事件 / 256 KB 行上限）、`SSEEventBuffer`（界面留最近 500 条 / 2 MB）、`SSEClient`（`URLSessionDataDelegate` 流式，`AsyncThrowingStream`，非 2xx 读 4 KB 错误体、取消断开、空闲超时、不落盘）；`AppModel` `sseStream` 状态机（连接中 / 在线 / 已结束 / 出错 / 已停止、停止 / 清空、切走取消、历史记一条无预览、重放走 SSE）；`RequestEditorView` HTTP / SSE 分段 + 隐藏请求体 tab；`ResponsePanelView` 换成 `SSEStreamView`（事件列表 / 详情 / 停止 / 清空）；工具条与菜单「连接 / 停止」（⌘↩ / ⌘.） | `feat/sse`（见 CHANGELOG） |
| M5 Runner 核心（仅 Core 纯逻辑） | `TRequestCore/Runner/`：`Runner.execute`（`TaskGroup` + 共享游标 worker 限并发，默认 4 上限 32；每项走 `RequestExecution.prepare` → `HTTPClient.send` → `RequestExecution.complete`；SSE 跳过；响应体不入结果、临时文件随项释放；每项独立 context 快照不共享；数据驱动 CSV/JSON N×M；取消 / stopOnFirstFailure / 进度回调）、`RunnerStats`（nearest-rank p70/p95、状态码分布、成功率、错误分类、最慢榜）、`RunnerThresholds` 阈值配色、`JUnitReportExporter` + `RunnerJSONExporter`（往返） | `feat/runner`（见 CHANGELOG） |
| M5 Runner App 接线（批量运行窗口 / 结果表格 / 报告导出） | `RunnerView.swift`（独立窗口：配置区 集合 / 环境 / 并发 1–32 / 首错即停 / CSV·JSON 数据源、请求勾选清单 + 全选 / 全不选、运行进度与取消、统计条 + 阈值配色 `Table` + 行详情、清空结果、导出 JUnit XML / JSON）、`AppModel+Runner.swift`（`runnerState` idle / running / finished / cancelled / failed + `runnerProgress` / `runnerReport` / 配置草稿 / 数据源；`Task.detached` 跑 `Runner.execute`、可取消、运行中禁止重复启动；报告只存会话内存、不写项目文件）、`RunnerSupport.swift`（纯逻辑）；入口「运行 → 运行集合…」⇧⌘R 与侧栏集合右键「运行集合…」 | `feat/runner-ui`（见 CHANGELOG） |

---

## 2. 进行中

> 2026-12-30 更新：请求体类型编辑器（#27）与响应体图片预览（#28）都已合入 `main`，上一轮「进行中」表里那两行作废。安全加固 + 质量修复批次（App 侧接线 + 审计 Top 10）也已合入。

| 项 | 线程 / 分支 | 现状 | 待办 |
|---|---|---|---|
| **真机验收** | — | **所有 UI 交互从头到尾只做过编译 + 纯逻辑单测，从未启动过 GUI 点过**（开发环境无 GUI 权限） | 见 §6，发版前必须逐项走 |

---

## 3. 待做（Backlog，按模块）

### 3.1 传输与请求

| 项 | 优先级 | 来源 |
|---|---|---|
| 流式上传 / 下载 + 进度条 + 随时取消；`URLSessionDownloadTask` / `uploadTask`；大响应落 `.trequest/cache/` 拿引用 | P0 | PRD §1 · 架构§4 |
| 请求级覆盖：超时 / 重定向 / 代理 / 证书（现在超时只有全局设置，重定向只有 `HTTPRedirectPolicy` 模型） | P1 | PRD §1 · 架构§4 |
| 代理配置（`URLSessionConfiguration` 级 + 请求级覆盖） | P1 | PRD §1 |
| 客户端证书（`.trequest/certs/` 目录 + `URLSessionDelegate` 挑战处理） | P1 | PRD §1 · 架构§1 |
| Cookie Jar + 响应 Cookie 查看 | P2 | 竞品调研 |
| TLS / 自签证书选项（跳过校验、自定义 CA，默认拒绝） | P1 | PRD §1（客户端证书）· 架构§4 |
| HTTP/2 验证（为 gRPC 铺路，确认 `URLSession` 实际协商结果） | P2 | 架构§4 |

### 3.2 协议

| 项 | 优先级 | 来源 |
|---|---|---|
| ~~SSE~~ ✅ 第一版已落地（见 §1；实现见 `docs/ARCHITECTURE.md` §13）。仍待做：自动重连（`retry` / `Last-Event-ID`）、SSE 的后置脚本 / 断言求值、事件搜索 / 过滤 / 另存、响应头 tab | P1 | PRD §1 · 架构§4/§13 |
| GraphQL（M2.5）：query / mutation 编辑区 + variables + operationName，响应 `data` / `errors` 分区，schema 内省可后置 | P1 | PRD §1.1 · 架构§7 |
| WebSocket（M7）：连接管理、收发文本/二进制帧、消息时间线 | P2 | PRD §1.1 · 架构§7 |
| gRPC（M7）：`.proto` / 服务端反射一元调用，状态码 + metadata；**需先评估零依赖下自研 HTTP/2 帧的成本** | P2 | PRD §1.1 · 架构§4/§7 |

### 3.3 脚本与断言（差异化重点）——四项已在 M3 落地（见 §1；Runner 引擎与批量运行窗口已落地，批量断言套件仍待做）

| 项 | 优先级 | 来源 |
|---|---|---|
| ✅ JavaScriptCore 沙箱：白名单桥接（`request` / `env` / `context` / `cred` / `assert`），不暴露文件系统 / fetch / 进程，执行超时（`JSContextGroupSetExecutionTimeLimit`，私有符号，符号缺失时退化） | P0 | PRD §5 · 架构§3（M3） |
| ✅ 前置脚本（改参数 / 头 / 调凭证）与后置脚本（提取响应字段写 `context`） | P0 | PRD §5 · 架构§3 |
| ✅ 断言：状态码、JSONPath、响应时间阈值、字段存在性（声明式 `AssertionRule` + 脚本 `assert.*`，合并显示在响应区「测试」tab） | P0 | PRD §5 · 架构§3 |
| ✅ 上下文链式传递：上一请求输出变量给下一请求用（`context.set` → `.trequest/state.json`，重启恢复） | P0 | PRD §5 |

### 3.4 变量与组织

| 项 | 优先级 | 来源 |
|---|---|---|
| 多级作用域：集合 / 项目 / 全局（`RequestPreparer.mergedContext` 预留了合并口）+ 请求级覆盖 | P1 | PRD §8 · 架构§9 |
| secret 变量：值只存本地 vault、界面打码、不写项目文件 | P1 | PRD §8 |
| 变量自动补全（编辑器里 `{{` 弹候选） | P1 | PRD §8 · 竞品调研 |
| 未定义变量提示增强（已有顶部小字 `draftVariableHint`；补内联定位 / 一键新建变量） | P1 | 竞品调研 · 用户 |
| Collection / Folder 级认证与公共请求头继承（请求可覆盖） | P1 | PRD §8 · 竞品调研 |
| ✅ Postman Collection v2.1 + Postman Environment 导入（文件 →「导入 Postman…」⇧⌘P 自动识别，先预览再写）；Insomnia 导入仍待做 | P1 | PRD §8 · 竞品调研（M4） |

### 3.5 代码生成与 OpenAPI

| 项 | 优先级 | 来源 |
|---|---|---|
| ✅ 代码生成四语言（cURL / Swift / Python / JavaScript）：请求编辑区「复制为代码 ▾」、侧栏右键子菜单、编辑菜单；按当前环境解析（仍待做：只读预览面板 / 另存为文件） | P1 | PRD §8 · 竞品调研 |
| ✅ OpenAPI 3.0 / 3.1 导入 Core + App 接线（`OpenAPIImporter` + `MiniYAML`；文件 →「导入 OpenAPI…」⇧⌘O，预览 sheet 显示集合 / 请求数 / 警告，确认后写入，可 ⌘Z 撤销） | P1 | PRD §2 · 架构§7（M4） |
| ✅ OpenAPI 导出 Core + App 接线（`OpenAPIExporter`，3.0.3 子集可被自家导入器回读；文件 →「导出 OpenAPI…」⇧⌘E 或集合标题右键「导出为 OpenAPI…」，范围可选整个项目 / 某集合，warnings 展示） | P2 | PRD §2（M4） |

### 3.6 批量与报告（付费增值项）

| 项 | 优先级 | 来源 |
|---|---|---|
| ~~批量并发运行器~~ ✅ 核心 + App UI 已落地（`TRequestCore/Runner/Runner.swift` `feat/runner`；批量运行窗口 `RunnerView.swift` + `AppModel+Runner.swift` `feat/runner-ui`，菜单「运行 → 运行集合…」⇧⌘R / 集合右键「运行集合…」）；仍待做：配置持久化（现在配置草稿只在会话内存） | P1 | PRD §6 · 架构§5（M5） |
| ~~统计：总数 / 成功数 / 成功率 / 状态码分布 / 平均 / p70 / p95~~ ✅ 已落地（`RunnerStats`；窗口统计条 + 状态码分布胶囊） | P1 | PRD §6 |
| ~~表格报告 + 阈值配色~~ ✅ 已落地（`RunnerThresholds` / `RunnerCellSeverity`；`RunnerView` 的 `Table` 阈值色点 / 胶囊 + 行详情断言 ✓/✗） | P1 | PRD §6 |
| ~~Runner 数据驱动（CSV / JSON 数据集）+ JUnit XML 报告导出~~ ✅ Core 已落地（`RunnerDataSource` / `JUnitReportExporter` / `RunnerJSONExporter`）；App 窗口可选 CSV / JSON 文件（≤4 MB）并导出 JUnit XML / JSON | P2 | PRD §8（增值） |
| license 校验 / 付费边界 | P2 | PRD §4（发版前再切，现阶段不写 paywall） |

### 3.7 Git

| 项 | 优先级 | 来源 |
|---|---|---|
| 项目内 Git 操作入口：status / diff / add / commit / pull / push / 切换分支；**冲突只提示列文件，不自动合并** | P1 | PRD §3 · 架构§6（M6） |
| `TRequestCore` 里目前只有 `ProjectStore` 的 `git init`，还没有 `Git/` 模块 | — | 现状 |

### 3.8 凭证

| 项 | 优先级 | 来源 |
|---|---|---|
| Keychain 主密钥 + 凭证窗口真机验证（首次创建是否弹授权、沙盒容器下的 vault 路径） | P0 | 架构§2（未实机） |
| OAuth2 授权码 + PKCE（`ASWebAuthenticationSession`） | P2 | PRD §4 · 架构§7（M6） |
| 自定义 HTTP 凭证提供者：本地端点 `127.0.0.1` + JSONPath 取 token / 过期时间（`CredentialKind` 已有占位） | P2 | PRD §4 · 架构§2（M6） |
| 凭证审计日志 / 批量凭证管理 | P2 | PRD §4（增值） |

### 3.9 体验

| 项 | 优先级 | 来源 |
|---|---|---|
| ✅ App 图标 `Config/AppIcon.icns`（`scripts/make-icon.swift` 生成，已入库，`Info.plist` 带 `CFBundleIconFile=AppIcon`） | P0 | 分布式一致（发版前）→ 已完成（0.1.0 发布准备） |
| 真机验收 checklist（§6） | P0 | 用户 |
| macOS 原生交互缺口（HIG 调研里未做项）：**全 App 无 `accessibilityLabel`**、响应头 `Table` 不能点表头排序、拖拽无插入指示线、多选后不能整组拖 | P1 | HIG 调研 |
| 记住上次打开的项目（重启后要重新选） | P1 | 早期记录 |
| 菜单 / 快捷键补全与检查（菜单项禁用态、帮助表同步） | P2 | 用户 · HIG 调研 |
| 设置项补全：外观（跟随系统 / 浅 / 深）、等宽字体选择（现有：超时、正文字号、响应体行号、更新） | P2 | PRD §7 · 用户 |
| 大响应性能（现 200,000 字符截断；再进一步：落盘 + 增量/虚拟化渲染） | P2 | PRD §7 |
| 首次引导 / 空状态引导（新建项目、示例请求） | P2 | 用户 |
| 撤销覆盖更多动作（现在覆盖集合操作与重命名；环境 / 凭证 / 历史未纳入） | P2 | 用户 |
| 品牌 / 关于窗口 | P2 | PRD §7 |

### 3.10 分发

| 项 | 优先级 | 来源 |
|---|---|---|
| **首版发不发 0.1.0 / 何时发**（现在 `Config/Info.plist` 是 `0.1.0` build 1，还没有任何 tag / Release） | P0（待用户定） | 用户 |
| 公证：现阶段 PRD 定「Apple Development 签名 + Hardened Runtime，不公证，有 Developer ID 再升级」 | P2（待用户定） | PRD 头部 · `docs/RELEASE.md` |
| Gitee 镜像（`scripts/release.conf` 的 `GITEE_REPO` 留空，`GITEE_TOKEN_FILE` 指向 `~/.config/trequest/gitee-token`） | P2 | 用户 |
| 沙盒版（`scripts/make-release.sh`）实机验证：凭证 vault 落容器 `~/Library/Containers/io.github.gabinlin1990.trequest/Data/…`、`TREQUEST_PROJECT_PATH` 被沙盒挡、文件授权书签 | P0（发版前） | 架构§0/§2 |

---

## 4. 已知未修的旧账（2026-12-30 逐条看代码确认仍在）

| 问题 | 位置 | 现状（已核实） | 影响 / 优先级 |
|---|---|---|---|
| `HTTPResponse.displayText` 注释说「按 Content-Type 猜」，实现只 UTF-8 一次 + 替换非法字节 | `Sources/TRequestCore/HTTP/HTTPClient.swift:34` | **已清（`99cdf2b` `feat/response-streaming`）**：随响应体流式落盘改造一起删掉，全仓库无引用（只剩 `bodyText`） | 已修 |
| `ProjectStore.runGit` 先 `waitUntilExit()` 再读管道，stdout+stderr 同一个 `Pipe` | `Sources/TRequestCore/Store/ProjectStore.swift:353` | **已修（`feat/upload-streaming`）**：`runProcess` stdout / stderr 分开两根 Pipe，后台队列并发读到 EOF，`waitUntilExit()` 后 `DispatchGroup.wait()`；`ProjectStoreTests.testRunProcessHandlesLargeStdoutAndStderrWithoutDeadlock`（200 KB stdout + 200 KB stderr）覆盖 | 已修 |
| `KeyValueItem.isUsable` 只看 `enabled && key 非空`，不判解析后的空名 | `Models/KeyValueItem.swift:31`；调用处 `RequestPreparer.swift:174/183/284/288` | **已修（`feat/upload-streaming`）**：`RequestPreparer` 解析后 key 为空串的 header / query 条目直接跳过（`BodyEncoder.formURLEncodedString` 同样跳过），不报错不发空名头；`isUsable` 注释同步「只看原始 key」；`RequestPreparerTests.testResolvedEmptyHeaderKeyIsSkipped` / `testResolvedEmptyQueryKeyIsSkipped` 覆盖 | 已修 |
| `initGitIfNeeded` 只查自己目录有没有 `.git` | `Sources/TRequestCore/Store/ProjectStore.swift:128` | **已修（`feat/upload-streaming`）**：`enclosingGitRepository(for:)` 向上找祖先 `.git`（目录或文件），找到就跳过 `git init` 并在 `warnings` 记说明；`ProjectStoreTests.testCreateProjectInsideExistingGitRepositoryDoesNotNestRepository` / `testCreateProjectInsideGitWorktreeFileDoesNotNestRepository` 覆盖 | 已修 |
| 重定向策略没有自动化测试 | `HTTPClient.swift` 的 `HTTPRedirectPolicy` | **已修（`feat/upload-streaming`）**：`Tests/TRequestCoreTests/HTTPRedirectTests.swift` 5 项用本地真实 socket 服务测 302 + Location：`.follow`（含默认、实例策略、绝对 Location）与 `HTTPRedirectPolicy.none` | 已修 |

---

## 5. 非 tRequest 事项

| 事项 | 状态 |
|---|---|
| 邮件菜单栏通知器 | **等用户在确认公司 IMAP 细节后再决定**；调研报告 `~/alma/scratch/mail-notifier-recon/REPORT.md` |
| 清理类 App | 已放弃 |
| 批量并发压测 | 不做（PRD 第三节边界：不做高并发压测 / 负载生成） |

---

## 6. 真机验收 checklist（发版前）

所有 UI 都只看过编译和单测，按功能走一遍：

- [ ] 启动、打开 / 新建项目、侧栏多选、右键分组、行内改名、⌘Z 撤销
- [ ] 请求编辑各 tab：参数 / 头 / JSON 校验与格式化（⌘⇧F）/ 请求体类型切换与文件选择
- [ ] 发送：成功 / 失败 / 取消；未定义变量小字提示；环境切换落盘与恢复
- [ ] 响应查看：Pretty / Raw / Text、⌘F 查找、行号、复制、另存为、截断提示、图片预览
- [ ] cURL 导入窗（⇧⌘I）与复制为 cURL（⇧⌘C）
- [ ] 历史窗（⇧⌘H）：搜索、重放、载入到编辑器、删除、清空
- [ ] 凭证：首次建 Keychain 主密钥（是否弹授权）、保存 / 读取 / 删除、认证下拉、⇧⌘K 窗口、沙盒容器路径
- [ ] 环境管理窗（管理环境…）、设置窗（超时 / 字号 / 行号 / 更新开关）、帮助快捷键表
- [ ] 更新器：菜单「检查更新…」、启动延迟自动检查、真实 GitHub 源（有 Release 之后）
- [ ] 发版包：`make-release.sh` 产物装到 `/Applications` 后同样跑一遍
- [ ] 质量修复批次新增的 UI 行为（同样只看过编译）：请求区「准备告警」小字条、发送前「项目外文件」确认弹窗（默认按钮「取消」）、滚动 / 输入时的高亮与行号刷新、辅助窗口关窗即释放（重开重建）、凭证窗关闭后明文草稿清空
- [ ] SSE：请求名旁 HTTP / SSE 分段切换、SSE 模式隐藏「请求体」tab 与说明条、响应区 `SSEStreamView`（事件列表 / 自动滚动 / 点选详情 / 复制 data / 停止 / 清空 / 错误条）、工具条与菜单「连接 / 停止 SSE」、真实远端 `text/event-stream` 服务（含 gzip / HTTP/2 / 长连接空闲超时）
- [ ] 批量运行窗（菜单「运行 → 运行集合…」⇧⌘R / 侧栏集合右键「运行集合…」）：集合 / 环境 / 并发 Stepper / 首错即停 / 数据源 CSV·JSON（文件面板、文件名 + 行数、错误内联、清除）/ 请求勾选清单（全选 / 全不选）/ 运行 → 停止 / 进度条 / 统计条与状态码分布 / `Table` 阈值配色与行选中详情 / 清空结果 / 导出 JUnit XML·JSON（NSSavePanel）/ 关窗重开报告仍在

---

## 7. 建议的下 3 步（按顺序）

> 2026-12-30 更新：前一轮建议里的「合并 #27 请求体编辑器与 #28 图片预览」「HTTP 硬能力（流式上传 / 下载 + 进度 + 取消）」「M3 脚本沙箱 + 断言」**都已完成并合入**（图片预览、请求体编辑器、响应流式落盘、上传流式、M3 脚本 / 断言、安全审计加固、质量审计 Top 10）。下面是此刻的排序：

1. **走一遍 §6 真机验收 checklist（含质量修复批次新增的 UI 行为）。**
   理由：772 项单测全是纯逻辑，**唯一没验证过的是界面本身**（开发环境无 GUI 权限）；越晚实机验收，越可能一次性爆出一堆交互问题；App Sandbox / Keychain / 文件选择这些只有真机能暴露。验收发现的坑优先级高于任何新功能。
2. **补齐 PRD 的 HTTP 硬能力剩下的一半：请求级覆盖（超时 / 重定向 / 代理 / 证书）、代理配置、客户端证书、响应大小上限（审计 L5）。**
   理由：流式下载 / 上传已经落地，剩下的这几项决定工具能不能处理真实的内网接口（证书、公司代理、慢接口按请求调超时）；响应大小上限是安全审计里唯一还没修的建议项。
3. **M4 OpenAPI + Postman/Insomnia 导入 → M5 批量运行与报告；随后做沙盒版实机验证，发首版 0.1.0**（`AppIcon.icns`、README、发版说明已在 0.1.0 发布准备补齐）（GitHub Release，Gitee 镜像与是否公证由用户定）。
   理由：脚本 + 断言是 PRD 定位的**差异化重点**（「集成测试」而不是「手动点接口」），批量运行和报告依赖它完成后的评估模型；OpenAPI 导入解决「已有项目迁进来」；更新器（appcast + Ed25519）只有存在第一个 Release 之后才真正能被验证。

> 如果时间只够做一件事：**先做第 1 步**——走真机验收。功能再多，界面没点过就不能算完成。

---

## 8. 安全（审计 2026-12-30）

只读安全审计结论：0 Critical / 0 High / 4 Medium / 7 Low。加固批次（Core 侧 + 仓库配置，未改 App 层）已完成以下项，细则见 `docs/ARCHITECTURE.md` §12、`docs/SECURITY.md`、CHANGELOG「安全加固」：

| 编号 | 项 | 状态 |
|---|---|---|
| M1 | 请求头 CRLF / 非法头名校验进主路径（`RequestPreparer` 统一校验 + `warnings`；`CurlParser -H` 同源校验） | ✅ 已修（`HTTPHeaderValidation`） |
| M2 | 历史敏感信息脱敏（敏感头值 / 敏感 query 值 / userinfo 密码 → `••••`）+ `.trequest` 0700 / 文件 0600 + 旧权限修正 | ✅ 已修（`HistoryRedaction`、`SecureFilePermissions`） |
| M3 | multipart 文件路径安全（`invalidFilePath`；`externalFilePaths` 列项目外文件 + 大小；cURL `@绝对路径/..` 警告） | ✅ 已修（Core + App 侧确认弹窗：默认按钮「取消」） |
| M4 | 脚本沙箱 fail-closed（超时保护不可用拒绝执行）+ 源码 200 KB 上限 + 日志总长上限 | ✅ 已修（`ScriptTimeoutEnforcer`、`ScriptLimits`） |
| L1 | multipart `Content-Type` / 字段名 / 文件名净化（去 CR/LF 与控制字符） | ✅ 已修（`BodyEncoder`） |
| L2 | URL 协议白名单（只 http/https）+ 重定向跨 origin 剥离凭据 / 非 http 不跟随 | ✅ 已修（`HTTPURLPolicy`、`HTTPRedirectSecurity`） |
| L3 | 响应体 / 请求体临时文件 0600、缓存目录 0700 | ✅ 已修 |
| L7 | 仓库根 `.gitignore` 加 `.trequest/` | ✅ 已修 |
| L8 | AppUpdater 依赖改 `exact: "0.1.0"`（`Package.resolved` 不变） | ✅ 已修 |
| L4 | 凭证仓库主密钥常驻内存 / `AfterFirstUnlock` | 已知接受（见 `docs/SECURITY.md`） |
| L5 | 响应体落盘无大小上限（磁盘 DoS） | 待做（可配置上限） |
| L6 | cURL `-u` 明文 Authorization 写入项目 JSON | 已知取舍，待产品决策（已有警告） |

**App 侧接线（✅ 已接，质量修复批次）**：
- `AppModel.startSend` / `preparedDraft` 都给 `RequestExecution.prepare` / `RequestPreparer.prepare` 传 `projectDirectory: projectURL`（项目根）与 `bodyStorageDirectory: .trequest/cache`（请求体不再落系统临时目录）；`preparation.externalFilePaths` 非空时发送前弹 `NSAlert`（列出路径 / 大小 / 字段名，**默认按钮「取消」**，次要「仍要发送」；确认闭包 `confirmExternalFileAccess` 可注入，单测覆盖）；用户取消 → 不发送、不记历史。
- 历史重放 `replayHistoryEntry` 与「载入到编辑器」`loadHistoryEntryIntoEditor` 改用 `entry.replayRequest`（脱敏占位符头 / query 项直接去掉，既不发也不存回项目）。
- `preparation.warnings` 写到 `AppModel.preparationWarnings`，请求编辑区顶部「准备告警」小字条展示（不弹窗、不拦发送；开始新发送 / 换请求 / 取消时清空）。
- 一次发送内凭证只解一次：`CredentialCache`（每次发送建一个，脚本 `credential(id)` 桥接 / `{{cred:id}}` 占位符 / 认证注入共用，发送结束丢弃）；界面实时提示 `draftVariableHint` 改走 `CredentialPresenceProviding`（`credentialSummaries` 内存快照，只看存在性 + 类型、**不解密**）。

**审计里的未验清单**（仍需真机动态验证）：CFNetwork 对 CR/LF 头值的实际行为（现在我们在应用层就拦掉了）、沙盒下 `--self-test` 监听 127.0.0.1、沙盒下外部 multipart 路径的访问表现、更新器端到端、UI 层运行时泄漏。
