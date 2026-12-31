# tRequest 路线图与待办总表

> 更新：2026-12-31（Asia/Shanghai）· 基线：`main`（`feat/script-stdlib` + `feat/json-tree` + `feat/local-history` 合入后：脚本沙箱内置模块 + 安全 require 白名单、响应体 JSON 树状视图、本地版本历史库 + 撤掉 Git 面板 UI 已落地）· 单测：`scripts/test.sh` 1991 项全绿（Core 1510 + App 481）
> 用途：一眼看清「做什么 / 什么时候做 / 还差什么」。需求出处见 `docs/PRD.md`，设计见 `docs/ARCHITECTURE.md`，发版见 `docs/RELEASE.md`，手动验收清单见 [MANUAL-QA.md](MANUAL-QA.md)，gRPC / 公证评估见 [GRPC.md](GRPC.md) / [NOTARIZATION.md](NOTARIZATION.md)。
> 优先级：**P0** = 当前主线 / 发版前必须；**P1** = 核心价值，主线之后立刻排；**P2** = 可后置或看情况再定。
> 来源缩写：PRD / 架构§n / 竞品调研（`~/alma/scratch/feature-survey/REPORT.md`）/ HIG 调研（`~/alma/scratch/mac-interaction-style/REPORT.md`）/ MEMORY（`docs/MEMORY.md`）/ 用户。

---

## 0. 版本计划（0.1 → 0.2 → 0.3）

> 2026-12-31 新增（用户要求「第三版本也列入计划」）。三版分工：**0.1 = 现在就能发的 REST 核心**；**0.2 = 效率与生态**（把已经进 `main` 的 Core 补齐 App 编辑 / 查看 UI 与收尾）；**0.3 = 第三版：深度与工程化**。
> **一份代码三个版本**：0.1 的 app 二进制本来就含 `main` 上已合入的 0.2 代码，但 Release Notes 与验收范围严格按版本切——0.2 的东西一律标 0.2、不阻塞 0.1；每版的项在附表里标**状态**（✅ 已在 main / 🚧 分支进行中 / ⬜ 未开始）与**优先级 / 来源**。
> 每版开工前重跑本节一遍：把 ✅ 挪进 §1，把新增需求加到对应版本。

| 版本 | 主题 | 目标 | 包含 | 不包含（留给后面 / 不做） |
|---|---|---|---|---|
| **0.1.0** | REST 核心首版 | 首个可发布版本：本机 REST 调试 + 凭证 vault + 脚本断言 + 自检 + 更新器 | M0–M3 + 0.1 发布准备：工程骨架 / 原生 UI 重排 / 侧栏交互、环境与变量（环境级）、JSON 编辑器与响应查看器、请求体类型编辑器、图片预览、cURL 导入与复制、请求历史、凭证 vault（Basic / Bearer / API Key）、脚本沙箱 + 断言、流式上传 / 下载（进度 + 取消）、`--self-test`、发版管线 + AppUpdater、图标 / README / 发版说明 | 0.2、0.3 的任何项（即使代码已在 main，Release Notes 归到 0.2，不纳入 0.1 验收）；公证 / Gitee 镜像（P2 待定） |
| **0.2.0** | 效率与生态 | 把「Core 已做完、差一层 App 皮」的全部接完，形成完整可用的效率套件 | SSE、OpenAPI / Postman / 代码生成、OAuth2 + 自定义 HTTP 凭证、网络设置、多级变量 + secret + 继承（**这五块 Core 或 Core+App 已在 main，随 0.2 发版**）+ 补 App UI：Runner UI + 报告导出（增值）、变量 / 继承 / secret 编辑 UI、请求级超时 / 重定向编辑 UI、GraphQL Core + UI、Postman `pm.*` 垫片、代码生成预览 / 另存、响应大小上限、记住上次打开的项目、变量自动补全 | WebSocket / gRPC / Git 面板 / CLI / i18n / Cookie Jar / CI / 覆盖率 / 性能收尾（→ 0.3）；付费墙代码（PRD §四：现在不写） |
| **0.3.0** | 第三版：深度与工程化 | 协议深度 + 工程化 + 质量债收尾，做到「能进 CI、能长期维护」 | WebSocket、gRPC 评估 / 实验、本地版本历史（Git 面板 UI 已撤，Core Git 保留）、CLI runner、i18n（zh-Hans + en）、Cookie Jar、保存响应示例、Insomnia 导入、CI + 覆盖率 + 静态检查、性能 / 记忆收尾（P0-E 残留、大 body 快照、辅助窗复用、AppModel 拆分）、质量审计 P2/P3、无障碍完善、Developer ID 公证评估 | 团队协作 / 云同步 / RPA / 压测 / 跨平台（PRD §三 永远不做） |

### 0.1 发布门槛 checklist（已发 0.1.0：2026-12-31）

- [x] `bash scripts/test.sh` 全绿：发版时（`release.sh` 内实跑）2372 项全绿（Core 1593 + App 779），0 warning
- [ ] §6 真机验收 checklist 全过（含 SSE 行；开发环境无 GUI，必须补）——**未全过**：`docs/QA-REPORT-20261231.md` 已做四轮走查（§1/§5/§6/§7）：窄窗 900 工具栏自适应已修并实测通过（A6）；其余每轮「未走查」清单见各节（¥Runner / SSE / WS 实连、拖拽、部分设置项与守护用例等）
- [ ] 沙盒版实机验证：Keychain 主密钥弹授权 / vault 容器路径 / `TREQUEST_PROJECT_PATH` / 文件书签 / 沙盒下 `--self-test`
- [ ] GUI 基准补齐（`docs/bench/`：锁屏态无窗口部分已测，窗口 / 交互部分待解锁后测）
- [x] `bash scripts/make-release.sh --variant direct` 产物安装验证：**公网下载的 `install.sh`** + **公网下载的 zip**（10709869 B，sha256 `d8cd…`）用 `--local-zip` 装到临时目录（`/tmp/tr-release-install`，不装 `/Applications` 避开同 bundle id 多副本冲突）→ 版本 0.1.0 / `TRequestVariant=direct` / 无 `app-sandbox` / Hardened Runtime / Team 47P7D42GZW / `codesign --verify --deep --strict` OK / quarantine 0 / 带 watchdog LaunchAgent plist；纯网络路径（`install.sh` 自己 curl GitHub）在本机限速 ~20–30 KB/s 下两次都撞上脚本的 `--max-time 300`（第一次 300 s 时 6.2 MB / 10.7 MB 超时；第二次 280 s 时 5.5 MB）→ 网络环境问题（慢链路 300 s 偏紧，遗留）；更新器对真实 GitHub Release 的 appcast：公网 appcast.json 用仓库公钥 Ed25519 验签 `true`；AppUpdaterCore 0.2.0 无界面跑通「本地回环签名 appcast（0.1.1，zip 带 quarantine）→ 验签 → 下载 → SHA-256 → 验签新包 → 替换 0.1.0 副本 → 清 quarantine → 备份 0.1.0」；**应用内 GUI 自更新（AppUpdaterUI 面板「下载并安装」+ 新版本启动后 watchdog 重新登记）未验**（发版时屏幕锁定，见发版报告）
- [x] 版本号 `Config/Info.plist`（`0.1.0` build 1）+ CHANGELOG / `docs/RELEASE_NOTES.md` 定稿 + tag / Release + appcast 上传：release 提交 `6fbbf7b`，tag `v0.1.0`，GitHub Release <https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.0>（`tRequest-0.1.0.zip` sha256 `d8cd532dc2a962797a4caed98c6133011e17b2cc6349af4ece8225ab3cdbb6e7` / `appcast.json` sha256 `f994e9907f416fd1f35f3c9834901897eb21ac477323b7aecb4bcb3a4ec22f2e` / `install.sh` sha256 `f07f4e883d0d8046aa9a8c6ffce5fb086bbf1019c46061b3f56429168368eb54`）；Gitee 未镜像（`GITEE_REPO=""`）

### 0.1.1 补丁版 checklist（已发 2027-01-01，direct 仅 GitHub）

- [x] 发版：docs 提交 `330cb5a`（RELEASE_NOTES / CHANGELOG）→ `bash scripts/release.sh --version 0.1.1 --variant direct --yes --title "补丁版：窄窗工具栏、设置超时校验、英文文案与慢网安装加固"` → `test.sh` 2396 绿 → release 提交 `5d7a4f0` / tag `v0.1.1` → GitHub Release <https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.1>（Latest，非 draft；Gitee 未镜像）：`tRequest-0.1.1.zip` 10,758,377 B sha256 `ca2b42b9b8b2e038759b3f1d41ffcc8ecd64ffc15e3df50a68b0bafe0781f7fd` / `appcast.json` 9,413 B sha256 `d709b87e60dbb33fe2e726972a4a283f2e667992f342ee24c928fa9e8ee25d06`（version 0.1.1、minOS 14.0、history 2 条 0.1.1 + 0.1.0、无 zipMirrors）/ `install.sh` 28,903 B sha256 `1d31c33cf36b853dbdca510aaf8dbfc1e6632b5a2211718e2b89c2cf8b9821ba`（内嵌 APP_VERSION=0.1.1、ZIP_SHA256=zip sha、`--max-time 900` 加固版）；GitHub API 三项 `digest` 与本地 sha256 一致
- [x] 公网验证：`releases/latest/download/install.sh` / `appcast.json` 下载 sha256 与本地一致；appcast 用 `scripts/appcast-public-key.txt` Ed25519 验签 `true`；公网 zip 下载 10,758,377 B sha256 一致；`install.sh --local-zip <公网 zip> --install-dir /tmp/tr011-install --no-open` → 0.1.1 / build 2 / `TRequestVariant=direct` / entitlements 空（无 app-sandbox）/ Hardened Runtime（flags 0x10000）/ Team 47P7D42GZW / `codesign --verify --deep --strict` OK / quarantine 0 / `Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist` 在 / 通用二进制 / 无 staging 或备份残留；**真实网络下载路径走通**：新 `install.sh` 自行从 GitHub 下载（本机当时 ~100–140 KB/s，全程 92 s）装到 `/tmp/tr011-netinstall` → 0.1.1 build 2 / direct / quarantine 0 / staging 已清
- [x] 真机 AppUpdater 更新面板 e2e（屏幕解锁；`/Applications/tRequest.app` 0.1.0 → 0.1.1）：菜单「检查更新…」（前 3 次因本机到 github.com 时不时的超时失败 `NSURLErrorDomain -1011`，03:12:47 第 4 次成功）→ 面板「发现新版本 0.1.1 / 当前版本 0.1.0 → 0.1.1」→「下载并安装」→ 进度面板（10.8 MB，下载源 GitHub，约 63 s）→ 系统面板「选择 tRequest 所在的文件夹，授权它自动安装新版本（只需授权一次）」（应用程序已选中 → 回车「授权更新」）→ 替换并重启：主进程 pid 15446 → 18876；`/Applications/tRequest.app` 0.1.1 / build 2 / direct / codesign OK / quarantine 0；`/Applications` 无旧版备份残留；日志 `替换前停用守护：label=io.github.gabinlin1990.trequest.watchdog launchctl bootout 退出码=3 清 running 标记=1 保留=0`、`更新已安装 …（旧版备份 tRequest-update-backup-AE5A5A12-…）`、`新版本 quarantine 已清掉`、`新版本已启动，旧进程退出`；`running.json` 更新为 `pid 18876 / 0.1.1 (2)`；偏好保留（中文、recentProjects 只有 tRequestProject）
- [x] **已补验（2027-01-01 07:22，0.1.2 发版轮；resetbtm 清 BTM 后）**：更新替换 → 新版本 `Register error: 0`、watchdog agent 起（`state = running`、`parent bundle version = 3`）、`kill -9` 约 4.6 s 拉起（`--watchdog-relaunch`），详见下方 0.1.2 checklist。**原始未达记录**：替换后 0.1.1 的 `SMAppService.agent.register` 仍被 BTM 拒（`Register error: 1` / `Operation not permitted`；BTM 日志 `BTMCodeSignInfo.validateRequirement: requirement=cdhash H"d1a5c4e2…" status=-67050` → `_bundleURLForAuditToken … returning nil`）——本机 BTM 里残留的是今天早些时候 ad-hoc 开发包（同 bundle id）按路径/旧 cdhash 绑定的登记记录（`docs/WATCHDOG.md` §12 已记录此开发机限制；清除需 `sfltool resetbtm`（root、重置全部后台项，本轮未跑）或换干净机器）。同一现象的另一次观察：0.1.0 装到 `/Applications` 后首次启动同样 `Register error: 1`（`build/tRequest.app` 的开发包同路径登记正常）。机制（签名版首次登记 / 更新替换后新版本再登记）在干净环境已验证，本机补验留待清 BTM 后

### 0.1.2 补丁版 checklist（已发 2027-01-01，direct 仅 GitHub）

- [x] 发版：docs 提交 `547bc20`（`docs/RELEASE_NOTES.md` `[Unreleased]` 写成 0.1.2 说明（GET 带请求体 3 条修复）+ CHANGELOG 定稿）→ `bash scripts/release.sh --version 0.1.2 --variant direct --dry-run` 预检通过 → `bash scripts/release.sh --version 0.1.2 --variant direct --yes --title "补丁版：GET 带请求体提示与可读错误文案"`（`test.sh` 2416 绿）→ release 提交 `ece33c1` / tag `v0.1.2` → GitHub Release <https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.2>（Latest，非 draft，Gitee 未镜像）：`tRequest-0.1.2.zip` 10,775,960 B sha256 `8dfadd915aeb77508b6f22464adde4c1aed5c78e5e2d8e0c2481c324efd0d4fb` / `appcast.json` 9,774 B sha256 `ec235f43653148d84c000fa558f1fd07171bc5cea7035d3f13eda1aa9bf30760`（version 0.1.2、minOS 14.0、history 3 条 0.1.2 + 0.1.1 + 0.1.0、无 zipMirrors）/ `install.sh` 28,903 B sha256 `197a0534511bfe22a2db56a878111f6efa0dad361dbd8ba7bfb488cf1ed429ab`（内嵌 `APP_VERSION=0.1.2`、`ZIP_SHA256=8dfadd91…`、`--max-time 900`）；GitHub API 三项 `digest` 与本地 sha256 一致；`Config/Info.plist` 0.1.2 / build 3。
- [x] 公网验证：`releases/download/v0.1.2/` 三资产下载 sha256 与本地一致；appcast 公钥验签 `true`（篡改负对照 `false`）；`install.sh --local-zip <公网 zip> --install-dir /tmp/tr012-install --no-open` → 0.1.2 / build 3 / `TRequestVariant=direct` / entitlements 空（无 app-sandbox）/ Hardened Runtime flags 0x10000 / Team 47P7D42GZW / `codesign --verify --deep --strict` OK / quarantine 0 / watchdog plist 在 / 通用二进制 / 无 staging 或备份残留；`spctl -a` rejected（预期）；真实网络路径 `./install.sh --install-dir /tmp/tr012-netinstall --no-open` 3.2 s 装完 0.1.2 build 3。
- [x] 真机 AppUpdater 更新面板 e2e（屏幕解锁；`/Applications/tRequest.app` 0.1.1 build 2 → 0.1.2 build 3）：菜单「检查更新…」一次成功 `更新源成功 … → v0.1.2` → 面板「发现新版本 0.1.2 / 当前版本 0.1.1 → 0.1.2」+ 0.1.2 发版说明 →「下载并安装」→ 07:22:25 开始下载 → 07:22:27 下载并校验通过（GitHub）→ 07:22:28 `替换前停用守护 … bootout 退出码=0 清 running 标记=1`、`更新已安装 …（旧版备份 tRequest-update-backup-C1811CAA-…）`、`新版本 quarantine 已清掉` → 07:22:29 `新版本已启动，旧进程退出`（pid 99547 → 11691）；`/Applications/tRequest.app` 0.1.2 / build 3 / direct / Apple Development / codesign OK / xattr 无 quarantine / 无备份残留；`running.json` = `{"pid":11691,"version":"0.1.2 (3)"}`；偏好保留（zh-Hans、recentProjects 仅 tRequestProject）。未弹系统授权面板（沿用上次「授权一次」书签）。
- [x] **更新替换后 watchdog 重新登记**：07:22:30.373 `Register (<private>) error: 0` → 07:22:30.447 `watchdog agent 启动 pid=11707`；`launchctl print gui/501/io.github.gabinlin1990.trequest.watchdog` → `state = running`、`pid = 11707`、`parent bundle version = 3`、`job state = running`；`kill -9 11691`（07:23:17.884）→ 07:23:22.514 `主进程异常退出（pid 11691），已重新拉起（最近窗口内第 1 次）`，新 pid 12067（`--watchdog-relaunch`，约 4.6 s）、`running.json` pid 12067；正常退出 → 8 s 内无拉起、agent/job 注销、`running.json` 删；重新 `open` → `Register error: 0`、主 12452 / agent 12461、窗口 tRequestProject。
- [ ] 未验：系统授权面板勾选（沿用书签）；store 变体未发、Gitee 未镜像。

### 0.2 清单（效率与生态）

| 项 | 状态 | 优先级 | 来源 |
|---|---|---|---|
| **批量 Runner UI + 报告导出**：运行面板 / 表格视图 + 阈值配色 / JUnit + JSON 导出 / 进度与取消已落地（Core `f0f49cf` + App 窗口 `feat/runner-ui`，菜单「运行 → 运行集合…」⇧⌘R / 集合右键）；配置草稿持久化 ✅（`.trequest/state.json` 的 `runnerDraft`：集合 / 勾选请求 / 环境 / 并发 / 首错即停，重开恢复；请求级超时 / 重定向覆盖在 Runner 生效；`chore/audit-quality-p2`） | ✅ | P0（0.2 主线） | PRD §6 · 架构§5 |
| **多级变量 / secret / 继承的 App 编辑 UI**：集合 / 分组 / 请求级变量编辑、secret 打码显示（SecureField + 私密列）、继承预览（认证 tab 继承来源小字 / 发送与 Runner / SSE 都带 inheritance）、环境 / 集合 / 分组 / 请求级 secret 存本机 `.trequest/secrets.json` 并回填（`feat/vars-ui` 已落地） | ✅ | P0（0.2 主线） | PRD §8 · 架构§9 |
| **GraphQL Core + UI**：query / mutation 编辑 + variables + operationName（请求编辑区三选模式 HTTP / SSE / GraphQL、Query 编辑器、Variables JSON 校验 / 格式化、Operation Name、未定义变量提示）、响应体上方 `data` / `errors` 结果条（按需解析 + 缓存）已落地（Core `b8984e2` + App `feat/graphql-ui`）；仍缺 schema 内省 / 字段补全、subscription（待 WebSocket）；结果条接 JSON 树（`feat/graphql-tree-del`：树状模式下结果条 `Data | 完整` 分段，Data 以 data 为根（路径 `$…`）、完整仍 `$.data…`，data null / 缺失回退整包，换响应重置 Data，2 MB / 200,000 字符上限照旧） | ✅ / ⬜ | P0（0.2 主线） | PRD §1.1 · 架构§7 |
| **SSE 收尾**：自动重连（`retry` / `Last-Event-ID`）、后置脚本 / 断言求值、事件搜索 / 过滤 / 另存、响应头 tab（第一版已在 main `ef5ede0`） | ⬜ | P1 | PRD §1 · 架构§13 |
| **OpenAPI 导入 / 导出 UI 完整化**：覆盖策略、大文件进度、往返提示（Core + App 已在 main `6528f01`） | ⬜ | P1 | PRD §2 · 架构§7 |
| **Postman 导入完整化 + `pm.*` 垫片**：`pm.environment` / `pm.variables` / `pm.test` 映射到脚本沙箱桥接（导入已在 main `6528f01`）✅ 垫片已落地（`feat/pm-shim`）；Postman 导入的 prerequest / test 脚本现在直接落到前置 / 后置脚本执行（不再注释保留）、`pm.collectionVariables` 读集合级变量只读快照（`chore/audit-quality-p2`）。仍余：集合级 / 分组级脚本不导入、`pm.sendRequest` / `pm.cookies` / `pm.iterationData` 等不在垫片内 | ✅ / ⬜ | P1（垫片 P2） | PRD §8 · 竞品调研 |
| **OAuth2 + 自定义 HTTP 凭证**：已进 main `eb57b2c`，随 0.2 发版；401 后强制刷新 + 重放一次已接（单发 HTTP；`chore/audit-quality-p2`：仅 OAuth2 / 自定义 HTTP 凭证、最多一次、不重跑前置脚本；Runner / SSE / WS 不重试） | ✅ | P1 | PRD §4 · 架构§2 |
| **网络设置**：已在 main `43e9eb7`，随 0.2 发版；请求级超时 / 重定向编辑 UI 已落地（请求编辑区「变量」tab 的请求级覆盖，`feat/vars-ui`）；仍缺 SOCKS 用户名密码认证 | ✅ / ⬜ | P1（SOCKS P2） | PRD §1 · 架构§4 |
| 代码生成：只读预览面板 / 另存为文件（四语言生成已在 main `6528f01`） | ⬜ | P2 | PRD §8 · 竞品调研 |
| 响应大小上限（安全审计 L5，可配置） | ⬜ | P1 | 审计 |
| 记住上次打开的项目（重启后要重新选） | ⬜ | P1 | 早期记录 |
| 变量自动补全（编辑器 `{{` 弹候选）+ 未定义变量内联定位 / 一键新建 | ⬜ | P1 | PRD §8 · 竞品调研 |
| 0.2 验收：§6 checklist 增补本轮所有新 UI（Runner 面板 / 变量编辑 / GraphQL / 请求级覆盖） | ⬜ | P0（发布门槛） | 用户 |

### 0.3 清单（第三版：深度与工程化）

| 项 | 状态 | 优先级 | 来源 |
|---|---|---|---|
| **WebSocket**：连接管理、收发文本 / 二进制帧、消息时间线。Core 第一版 `feat/websocket-core` 已落地（`RequestMode.websocket` + `RequestPreparer` 接线 + `TRequestCore/WebSocket/`：`WebSocketClient` / `WebSocketSession`，事件流 / 收发文本 & 二进制 / ping / close / 1 MB 入站上限 / 256 KB 发送上限，44 项测试，见 §1 表）；**App UI 已落地**（`feat/websocket-ui`：请求编辑区 HTTP / SSE / GraphQL / WebSocket 四选模式、`AppModel+WebSocket.swift` 状态机 + 消息时间线（最近 500 条 / 文本 2 MB，二进制只留 64 字节预览）、发送框（文本，256 KB 内联错误）、Ping 延迟、连接 / 断开 / 停止 / 清空、历史记录；`WebSocketViews.swift`）。**补齐已落地**（`feat/websocket-complete`）：二进制文件发送（发送栏「二进制」按钮，≤ 256 KB，超限内联报错）；每条入站文本消息的 **后置脚本 + 声明式断言**（消息 = `pm.response` 状态码取握手码 101，结果挂消息详情 + 顶栏 ✗/✓ 徽标 + 时间线 ✓/✗/! 标记，二进制跳过，结果只留最近 50 条消息 / 每条 50 条断言；`WebSocketMessageEvaluator` + App 求值队列）。仍待：自动重连 | ✅ | P2 | PRD §1.1 · 架构§4/§7 |
| **gRPC**：评估完成，结论 **0.3 / 当前不做**（`docs/GRPC.md`）：Swift 无系统自带 gRPC 客户端；引入 `grpc-swift`（SwiftNIO 栈）违背零第三方依赖；`URLSession` 拿不到 HTTP/2 trailer（`grpc-status` 在 trailer 里）；自研 HTTP/2 + protobuf 成本不成比例。低成本替代「gRPC-Web / Connect 一元调用，复用现有 HTTP 层」记为 **0.4 可选项**；破例引入依赖（SwiftNIO + grpc-swift）需用户拍板。**未实测**：没有写代码、没做 HTTP/2 协商验证 | ✅（评估，不做） | P2 | PRD §1.1 · 架构§4 · `docs/GRPC.md` |
| **本地版本历史**（原 Git 面板 → 用户决策改本地）：`.trequest/versions/` 内容寻址 blob + 快照清单（200 条 / 30 天 / 100 MB 保留、自动保存 2 分钟合并、孤儿 blob 回收、零依赖 LCS 行级 diff、整项目 / 单文件恢复含恢复前快照）；App「文件 → 版本历史…」⇧⌘G + 侧栏「版本历史」条（时间线分组 / A·M·D 变更 / diff / 恢复 / 清理）；**Git 面板 UI 已移除**，Core `TRequestCore/Git/` + `GitClientTests` 保留（以后一键同步基础），Git 推送 / 同步由用户在终端做。见 CHANGELOG `feat/local-history` 与 `docs/ARCHITECTURE.md` §6.1 | ✅ | P1 | PRD §3 · 架构§6 · 用户 |
| **CLI runner（`trequest run`）**：复用 Runner Core 跑集合 + 数据集，输出 JUnit / JSON，供 CI 用 —— 已落地（`TRequestCore/CLI/` + `TRequestApp/CLIEntry.swift` 入口拦截，见 CHANGELOG）；仍缺「命令行带 Cookie Jar（opt-in）」与真实打包二进制实机跑一遍 | ✅ / ⬜ | P1 | 用户 · PRD §6 |
| **i18n**：App 层界面文案 zh-Hans + en 双语（`L10n.swift`：`L10n.t("中文", "English")` 调用点即表；`appLanguage` 设置 + 设置窗「语言」Picker：跟随系统 / 简体中文 / English；全 App 约 1250 处 `L10n.t`；`L10nTests` 21 项）；规则 / 英文术语表 / 未抽部分（Core 错误文案、AppUpdaterUI）见 `docs/I18N.md`、§ARCHITECTURE §15 | ✅ | P1 | 用户 · HIG |
| **Cookie Jar + 响应 Cookie 查看**：Core `feat/cookie-jar` + App 接线 `feat/cookie-ui` 已落地（项目级 `.trequest/cookies.json`、自动管理 Cookie 开关（默认开）、设置里清空（带确认）、响应头 tab 顶部「Set-Cookie（N 条）」小节、HTTP / SSE / Runner / 历史重放都带 jar；见 §1）。仍缺「管理 Cookie…」窗口（逐条查看 / 删除） | ✅ / ⬜ | P2 | 竞品调研 |
| **保存响应示例**（响应快照 / example 存取）：`APIRequest.examples`（随 `collections/<id>.json` 进 Git；旧 JSON 不写键、坏条目跳过）；`ResponseExampleBuilder`（正文 ≤ 16 KB UTF-8 前缀不劈字符、二进制 / 图片只存元信息、敏感响应头整条丢弃 + `omittedSensitiveHeaderCount`、请求 URL 脱敏）；`ResponseExampleManager`（单请求 20 条 / 100 KB，超限淘汰最旧、新增永不淘汰）；响应区「保存为示例」+「示例」tab（列表 / 等宽只读正文 / 复制 / 重命名 / 删除，撤销可回退）；OpenAPI 导出首条 2xx 文本示例 → `responses[code].content.example`；历史快照不带示例。见 `docs/ARCHITECTURE.md` §16 | ✅ | P2 | 竞品调研 · PRD §7 |
| **Insomnia 导入**（Kong / Insomnia 导出 v3 / v4 / v5）：Core `TRequestCore/Insomnia/`（`InsomniaImporter` / `InsomniaImportResult`）——workspace → 集合（重名追加「 2」，无 workspace 落默认集合「导入的 Insomnia」）、`request_group` 按 `parentId` 递归分组（孤儿 / 循环挂根 + warning、32 层上限）、`request` → `APIRequest`（`{{ _.var }}` → `{{var}}`、`{% … %}` 模板标签原文保留 + warning、query / headers 去 disabled、json / xml / text → raw、urlencoded / multipart → 对应请求体、octet-stream 跳过 + warning）、认证与 Postman 同策略（占位符 bearer / apikey 保留成头或 query；明文只 warning 不写入；basic / digest / oauth2 等只警告并摘要非敏感配置）、environment → 环境（空 base 跳过、isPrivate 跳过、疑似凭证键值留空、多 workspace 加「工作区名 · 」前缀）、纯 JS 脚本与只 `require` 沙箱内置模块（白名单 6 个，`node:` 前缀同样认）的脚本照搬 / 含 `insomnia.` / `module.exports` / `__dirname` / `__filename` / 非白名单模块 / 动态 `require` 跳过（`InsomniaScriptAnalyzer` 静态扫描）；未知 `_type`（cookie_jar / api_spec / …）汇总警告；10 MB 上限 / 非法 JSON 等错误校验；ID SHA-256 稳定。App：`ImportPlanKind.insomnia` + `makeInsomniaPlan` + 菜单「文件 → 导入 Insomnia…」（无快捷键）+ 复用 `ImportPreviewSheet` / 确认 / ⌘Z 撤销 + 帮助表补一行；Core 32 + App 9 项测试；详见 CHANGELOG | ✅ | P1 | PRD §8 · 竞品调研（M4） |
| CI：GitHub Actions（`.github/workflows/ci.yml`：`test` job = `scripts/test.sh` + `scripts/lint.sh` + 非阻塞 `scripts/coverage.sh`；`app-build` job = `scripts/build-app.sh` + artifact；`bench-headless` job = `scripts/bench.sh --headless --skip-build --strict`（self-test / Core 微基准 / test.sh 耗时，JSON artifact 14 天 + job summary）；`docs/CI.md`） | ✅（**2026-12-31 GitHub 首次真跑绿**：runner `macos-15-intel`（Xcode 16.4）；main push 自动触发的最终绿 run `52852425243`（`a1a7196`）：`test` 12m27s + `app-build` 2m41s、1799 项全绿、artifact 已上传；已修的 CI 兼容项：`onChange` 链拆分、两处环境相关测试断言、`NetworkTLSTests` 去 `waitUntilExit`（超时 + 轮询）、job timeout 45→25 分钟；**无界面基准 job `bench-headless` 已加（`ci/bench-headless`：`bench.sh` 加 `--strict`，`--headless` 只跑无窗口三场景、不启 GUI / 不碰 recentProjects；详见 `docs/CI.md` §1.1）**） | P1 | 用户 · 工程化 |
| 覆盖率统计（`scripts/coverage.sh`：`swift test --enable-code-coverage` + `llvm-cov`，基线行 57.21% / 区域 67.24% / 函数 60.02–60.06%）+ 静态检查脚本（`scripts/lint.sh`，零依赖，基线 0 失败 0 告警） | ✅ | P2 | 工程化 |
| 记忆 / 性能收尾：P0-E 残留（binary 只存文件路径，去掉 base64 内嵌 JSON）✅（`perf/body-storage`：≥16 KB 外置 `.trequest/files/<sha256>.bin` + `binaryFile` 引用，旧内联兼容 / 再保存迁移，sha256 校验，孤儿清理；`schemaVersion` 不变——纯追加字段；内存仍读回 base64）；历史大 body 快照 ✅（`RequestHistorySlimming`：raw/GraphQL 4 KB、form/multipart 8 KB、binary 不存数据、单条 64 KB；截断条目禁重放）；辅助窗复用削峰 ✅（H5）；行号尺 / tokenize 热点 ✅（H3/H1）；**2026-12-31 内存基准修复 ✅（`perf/memory-fix`）**：冷启默认不自动检查更新（启动不联网）、响应文本默认只渲染前 32,000 字符 +「显示全部」、历史窗详情去掉 NSTextView、自动保存版本快照后台化（见 `docs/bench/REPORT-20261231-r2.md`）；仍余：`AppModel` 拆分 ⬜、撤销内存快照仍带大 base64（不落盘）⬜、Pretty 文本视图按行虚拟化 ✅（`perf/render-virtualize`：`NSTableView` 按可见行虚拟化 + 显示文本落盘 `pread`，Raw B+20.96→+8.8~9.9、Pretty 再增 +21.86→+3.02、切模式峰值 +69.27→≈0，完整文本默认显示；见 `docs/bench/REPORT-20261231-r3.md`；**r4 复测（main `df0f877`）+ 新场景 `settings_helper` / `watchdog`** 见 `docs/bench/REPORT-20261231-r4.md`（clean B ≈58.6、无超硬线回归；helper 39 MB/关窗归还、agent 2.7 MB footprint/12.2 MB RSS；观察项：冷启 RT +300ms、清空后残留 +18~22）；**r5 核实 + 守护登记移出启动关键路径**（`perf/rt-fix`，main `20360e0`）：r3↔当前逐阶段打点持平（启动 / 历史窗 RT 回归不复现）、watchdog `SMAppService` 登记 21–45 ms 挪到首帧之后（关键路径只写 running 标记）、清空残留经 `vmmap`/`heap` 核实为图形层缓存 + Swift 元数据（无应用级泄漏）、r5 七场景复测见 `docs/bench/REPORT-20261231-r5.md`）、首次响应面板固定成本：已拆解为 AppKit/TextKit 映射代码页 + IOSurface + 2.6 MB 堆（大响应路径已降到 B+~9；小响应仍 ~+17，要再降需小文本也虚拟化）⬜/已拆解、历史窗关窗残留（框架映射页 + CoreSVG 符号缓存；显式摘 hosting controller 无效）⬜ | ✅ / ⬜ | P1 | `docs/MEMORY.md` §6；计时口径 ✅ 升级为 bench v2 四段（baseline / peak / steady / released + 回收率 + `mode_switch_cycle`，`docs/bench/REPORT-20261231-benchv2.md`） |

| 质量审计 P2 / P3 清理 ✅（`chore/audit-quality-p2`：审计里可修的低 / 中风险项 + 测试编译 warning 清零 + 文档计数校准，逐条结论见 `~/alma/scratch/audit-quality-0a8342e/REPORT-ROUND2.md`；剩 Q13 拆分 / Q15 复制图片整读 / Q18 列表缓存 / Cookie 管理窗为已知遗留）/ 无障碍完善（`accessibilityLabel` 全覆盖、表头排序、拖拽插入指示线、多选整组拖）⬜ | ✅ / ⬜ | P1 / P2 | 审计 · HIG 调研 |
| Developer ID 公证评估 ✅ 评估完成（`docs/NOTARIZATION.md`，`docs/RELEASE.md` §7 有链接）：现状 Apple Development + Hardened Runtime + App Sandbox、不公证；结论**维持现状**（未公证只影响首次打开的 Gatekeeper 提示；不动应用内更新）；要公证的门槛是付费 Apple Developer Program 会员 + Developer ID Application 证书（会员 / 证书状态仓库无记录，待确认） | ✅（评估）/ ⬜（决定，待用户定） | P2（待用户定） | PRD 头部 · `docs/RELEASE.md` |
| **英文 README + 文档收尾**：`README.en.md`（与 `README.md` 顶部互链、逐节对齐；中文 README 同步补 OAuth2 / 自定义 HTTP 凭证、网络设置、多级变量 + 继承、CLI 条目、`scripts/bench.sh` / `scripts/lint.sh`、⇧⌘R / ⇧⌘G 快捷键）；`docs/GRPC.md`；`docs/NOTARIZATION.md`；`docs/MANUAL-QA.md`（手动 UI 验收清单，必做 / 可选 / 🌐 三档）；本文件收尾（0.3 状态、§3.11「等你定」清单） | ✅ | P1 | 用户 |
| 体验补尾：**首次引导 / 欢迎页 / 最近项目** ✅（`feat/onboarding`：无项目时的欢迎页 + 首次启动 4 页入门引导（`onboardingSeen`，帮助菜单 / 欢迎页可再开）+ 最近项目（UserDefaults `recentProjects` 最多 5 条、失效灰显可移除）+ 帮助菜单「最近项目」子菜单，见 CHANGELOG）；外观与字体设置、撤销覆盖更多动作、菜单 / 快捷键补全 ⬜ | ✅ / ⬜ | P2 | PRD §7 · 用户 |
| **响应体 JSON 树状视图**（0.4）：`JSONTreeSupport.swift` / `JSONTreeViews.swift`——JSON 响应新增「树状」分段（JSON：树状 / Pretty / Raw，默认仍 Raw 不解析）；自写严格 RFC 8259 解析（保键序 / 数字原文 / 重复键 / 代理对 / 512 层深度上限 / BOM），严格失败 → 宽松回退（去 `//` 与 `/* */` 注释、尾随逗号，非标 JSON 顶部提示条，单引号 / 无引号键不支持）→ 仍失败给行列；节点上限 50,000 截断、数组 50 项分页、全部展开 / 折叠、搜索键 / 值（2,000 上限）、右键复制路径 / 值、双击叶子复制值、页脚统计；超 2 MB / 200,000 字符拒绝并提示；解析在 `Task.detached` + 代次防竞态；视图层 SwiftUI `LazyVStack` 扁平行（未用 NSOutlineView，无上下键导航）；GraphQL 响应在树状模式可用结果条 `Data | 完整` 切换树根（`feat/graphql-tree-del`）；见 CHANGELOG 与 `docs/ARCHITECTURE.md` §17 | ✅ | P1 | 用户（响应体展示）· 0.4 |
| **侧栏删除集合 / 删除分组**（`feat/graphql-tree-del`）：集合 / 分组 `⋯` 与右键菜单最后一项「删除集合…」/「删除分组…」（前有分隔线、destructive）；确认弹窗（`SidebarDeleteConfirmation` 写清请求 / 子分组数、可撤销、删除前存版本快照）；`deleteCollection` 删 `collections/<id>.json`（`applyCollectionChange` 负责删文件，撤销 `restore()` 写回）+ 抓「删除集合前」/「删除集合」快照；`deleteGroup` 用 Core `CollectionGroup.removeGroup(id:)` 递归摘除 + 抓「删除分组前」/「删除分组」快照；删后清折叠 / 行内改名、选区回退到幸存请求；`SidebarDeleteTests` 17 + Core 8 项 | ✅ | P1 | 用户（#84 遗留）· 0.4 |
| **双变体构建 / 分发（direct / store）**（0.4，`feat/dual-variant-ui`，照 tShot）：`TRequestCore/App/AppVariant`（编译条件 `TREQUEST_STORE`）+ `AppDataMigrator`（direct 首启迁旧沙盒容器偏好 + vault，幂等不覆盖）；`Config/tRequest.direct.entitlements`（空 dict，无 app-sandbox）+ `tRequest.entitlements`（store：app-sandbox + network.client + user-selected + bookmarks）；store 编译期裁掉更新器（`UpdateSupport.swift` / 菜单 / 设置 / 自动检查，二进制无 `AppUpdaterSupport` / 无 appcast 字符串）；`build-app.sh` / `make-release.sh` / `release.sh` / `release.conf` 全部 `--variant direct|store`（store 只本地打包、强制 skip-publish、不产 appcast）；CI `app-build` 双变体构建校验；测试 2060（Core 1523 + App 537）；详见 `docs/DISTRIBUTION.md` 与 CHANGELOG。遗留：真实自更新替换未测（无 GitHub Release）、store 上架未做、AppUpdater 依赖未物理移除 | ✅ | P1 | 用户（App Store 备选 + 非沙盒直发）· 0.4 |

| **进程守护（主进程异常退出后自动恢复，direct-only）**（0.4，`feat/resident-watchdog`，照 tShot #135 / 用户全局规范）：direct 默认开、设置可关；只恢复异常退出（崩溃 / `kill -9`；正常退出 / 更新替换 / 关机注销不拉起）；`launchd`（`SMAppService.agent`）+ 同二进制 watchdog 模式（`TREQUEST_WATCHDOG_AGENT=1`）+ running 标记 + 宽限期 3s + 60s 内 3 次暂停（下次手动启动清零）；重启只冷启动不恢复未完成操作；store 变体编译期整块裁剪；bundle 内 `Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist`；见 `docs/WATCHDOG.md` / `docs/ARCHITECTURE.md` §19。**遗留**：本机 BTM 记录被早期 ad-hoc 开发包占住（同 bundle id 多副本 + cdhash 约束，`Register rejected by BTM`），本轮未跑 `sfltool resetbtm`；换 bundle id 的签名副本已证明机制，**在干净机器 / 签名版单副本安装后补完整真机复验** | ✅ 已合 main | P0 | 用户全局规范 · `docs/WATCHDOG.md` |
| **设置窗口独立进程（`--settings-helper`）**（0.4，`feat/settings-helper`，用户全局规范「设置页面由独立进程维护、关闭后释放内存」）：主设置窗（⌘,）从 SwiftUI `Settings` 场景搬进按需拉起的子进程（同二进制 + `--settings-helper` + `TREQUEST_SETTINGS_HELPER=1` + JSON Lines IPC）；主进程只留菜单入口 + IPC 转发、不持有设置窗；`SettingsWindowModel` 去掉 `AppModel` 依赖；设置仍存 `UserDefaults`（语言 `settingsChanged` 即时生效；守护开关 / 清空 Cookie / 检查更新 / 退出走 event 回主进程）；关窗 helper 退出、内存随进程归还；watchdog 探针排除 helper；store 同样可用（无守护 / 更新区）；见 `docs/SETTINGS-HELPER.md` / `docs/ARCHITECTURE.md` §20。**遗留**：IPC / 生命周期层已换公共 SwiftPM 包 AppHelper 0.1.0（见「依赖迁移」行）；`ScopeSettingsWindow`（集合 / 分组设置）故意留主进程 | ✅ 已合 main | P0 | 用户全局规范 · `docs/SETTINGS-HELPER.md` |
### 更远 / 待定（不排进三版）

| 项 | 状态 |
|---|---|
| 团队协作 / 云同步 / RPA / 压测 / Windows·Linux·iOS | **不做**（PRD §三 边界） |
| AI 类、云端类功能（远程存储凭证 / 在线协作） | **不做**（PRD §三 边界） |
| Gitee 镜像、付费墙 / license 校验 | 待定（付费边界 PRD §四：发版稳定前不切） |

---

## 1. 已完成（截至 2026-12-31）

代码约 54,200 行（`Sources/` 158 个 Swift 文件），1991 个 XCTest（Core 1510 + App 481）。

| 块 | 内容 | 提交 |
|---|---|---|
| 集合树单父不变量 + 分组树状管理（0.4，2026-12-31 修复） | `TRequestCore/Models/CollectionGroupIntegrity.swift`（`TreeIntegrityIssue` / `treeIntegrityIssues()` / `treeIntegrityIssues(in:)` / `normalized()` / `dedupedCollections(_:)` / `reidentified()` / `pathOfGroup(id:)` / `treeIDs()`）；`CollectionGroupEditing.swift` 单父化（`removeRequest`/`removeGroup` 删全部，`appendRequest`/`insertRequest` 移动语义，`appendGroup` 拒绝 id 碰撞 / 自环）；`AppModel` 加载 / `applyCollectionChange` / `restore` 归一 + DEBUG 断言、导入撞 id `reidentified()`；`SidebarListRows.swift`（扁平行树：depth / 缩进 / 折叠 / 计数）+ `SidebarView` 单层 `ForEach` + 集合 / 分组展开箭头；`GroupMoveMenu.swift` 嵌套「移动到分组」子菜单（「集合顶层」+ 分组树 + 「移出分组」）；`ScopeSettingsView` 面包屑「集合 / 分组 / 子分组」；`CollectionGroupIntegrityTests` 30 + `SidebarTreeTests` 21（总 2354 = Core 1593 + App 761）；详见 `docs/ARCHITECTURE.md` §21 | `fix/group-tree` |
| 响应体 JSON 树状视图（0.4） | `TRequestApp/JSONTreeSupport.swift`（`JSONTreeParser` 严格 RFC 8259 自写解析器 + `JSONTreeLenientPreprocessor` 宽松回退（注释 / 尾随逗号）/ `JSONTreeValue` / `JSONTreeDocument` / `JSONTreeFormat`（路径 `$.data.items[0].name`、复制值、双语摘要）/ `JSONTreeViewModel`（展开折叠、全部展开折叠、数组 50 分页、节点上限 50,000 截断、搜索、按 id 复制））+ `JSONTreeViews.swift`（SwiftUI LazyVStack 扁平行：工具条 / 非标 JSON 提示条 / 行交互 / 右键菜单 / 页脚）+ `AppModel` 的 `ResponseTreeState` / `loadResponseTree()`（`Task.detached` 后台解析 + 代次防竞态，2 MB 字节上限 / 200,000 字符上限）+ `ResponsePanelView` 的「树状」分段（JSON：树状 / Pretty / Raw，默认仍 Raw）；`JSONTreeTests` 35 项；详见 `docs/ARCHITECTURE.md` §17 | `feat/json-tree` |
| 双变体构建 / 分发（0.4） | `TRequestCore/App/AppVariant.swift` + `AppDataMigrator.swift`（direct 首启迁旧沙盒容器偏好 + vault）、`TRequestApp/AppDataMigration.swift`、`Config/tRequest.direct.entitlements`（direct 无 app-sandbox）、`UpdateSupport.swift` / `TRequestApp.swift` / `AppWindows.swift` 的 `#if !TREQUEST_STORE` 更新器裁剪、`scripts/build-app.sh` / `make-release.sh` / `release.sh` / `release.conf` 的 `--variant direct|store`、`ci.yml` app-build 双变体；`AppVariantSupportTests` 13 + `AppDataMigratorTests` 10（总 2060）；详见 `docs/DISTRIBUTION.md` 与 `docs/ARCHITECTURE.md` §18 | `feat/dual-variant-ui` |
| 一行安装脚本 install.sh（0.4） | `scripts/install.sh` 模板（GitHub 主 / Gitee 回退、内嵌版本 + sha256 校验、direct 变体与版本校验、`/Applications` 无权限回退 `~/Applications`、只对同路径进程 SIGTERM 正常退出、`xattr -dr com.apple.quarantine`、`--dry-run` / `--local-zip` / `--install-dir` / `--source` / `--version` / `--sha256` / `--no-open`）；`make-release.sh` 生成 `build/release/install.sh` 并断言 + 冒烟安装；`release.conf` direct 资产加 install.sh（store 不产）；`docs/INSTALL.md` + README / README.en 一行安装；详见 CHANGELOG | `feat/install-script` 合 main 6988295 |
| 依赖迁移（AppUpdater 0.2.0 / AppWatchdog 0.1.0 / AppHelper 0.1.0，0.4） | 内嵌守护（ProcessWatchdog / WatchdogAgent / WatchdogController）→ 公共包 AppWatchdog 0.1.0（`TRequestWatchdog.configuration` 与 #91 等价：恒定 3 秒宽限、label/plist/env/偏好键不变；`TRequestWatchdogController` 薄包装 + `TRequestWatchdogProbe` 排除 `--settings-helper`；plist 由包 `render-watchdog-plist.sh` 渲染并打包前校验）；AppUpdater 0.1.0 → 0.2.0（替换前包自动停守护 + `restoreWatchdogAfterFailedReplacement` 刷新登记）；设置 helper 自写 IPC / 生命周期层（Wire / LineBuffer / WriteChannel / StdinChannel / LineReader / Process）→ 公共包 AppHelper 0.1.0（`HelperEndpoint` / `JSONLineCodec` / `JSONLineBuffer` / `HelperHost` / `HelperProcessClient`）；测试 2303（Core 1563 + App 740，WatchdogSupportTests 37 / SettingsHelperTests 63）；真机实测 `kill -9` 拉起 / 3 次暂停 / 手动清零 / 正常退出不拉起 / 开关即时生效 / helper 排除 / 设置语言即时切换 / store helper 可用；**遗留**：`SMAppService.agent` 真实登记在本机 BTM 多副本限制下未验（`Operation not permitted`；机制用手动 watchdog 模式进程完整验证），`docs/WATCHDOG.md` §12.1、CHANGELOG | `feat/app-packages-migration` |
| 进程守护 × 更新替换兼容（0.4） | install.sh 覆盖安装顺序改 `launchctl bootout gui/$(id -u)/io.github.gabinlin1990.trequest.watchdog`（失败不中断）→ SIGTERM 旧进程（只匹配目标路径）→ 清残留 running.json（pid 匹配或已死；不碰 state.json）→ 目标同卷暂存 + 备份 + `mv` 原子替换（失败回滚）→ 清 quarantine → open；应用内自更新替换前停守护 **不在 tRequest App 源码里写**：按架构约定由 tShot 抽出的 `AppWatchdog` 包 + `AppUpdater` 在替换前调用，tRequest 待 AppUpdater 新版本发布后升级依赖（当前 0.1.0 自更新路径按现状记录，见 `docs/WATCHDOG.md` §6.1）；`InstallScriptTests` 28 项；详见 `docs/WATCHDOG.md` §6、`docs/INSTALL.md`、CHANGELOG | `fix/watchdog-update-install` |
| 脚本沙箱内置模块 + 安全 require（0.4） | `TRequestCore/Scripting/ScriptStdlib.swift`：`require()` 白名单 6 个内置模块（`crypto-js` CryptoJS 子集 / `crypto` Node 子集 / `assert` / `url` / `jsonpath` / `querystring`）+ 7 个宿主运算桥接操作（CryptoKit SHA256·SHA512·HMAC + Insecure.MD5·SHA1、`SecRandomCopyBytes`、`URLComponents`、`JSONPath.values`）；未知 / 危险模块抛错并列出可用模块；4 MiB 摘要输入 / 8 MiB JSONPath / 1 MiB randomBytes 上限；`ScriptStdlibTests` 34 项（总 1991）；详见 CHANGELOG 与 `docs/SECURITY.md` 白名单表 | `feat/script-stdlib` |
| 本地版本历史 + 撤掉 Git 面板 UI（0.3） | `TRequestCore/Versions/`（`VersionHistoryStore` / `VersionLineDiff` / 模型；`.trequest/versions/` 内容寻址 blob + 快照清单、自动保存合并、保留 GC、孤儿 blob、LCS 行级 diff、预检 + 恢复前快照的恢复）+ `AppModel+VersionHistory.swift`（打开 / 自动保存 / ⌘S / 集合动作 / 删除前 / 撤销 / 环境触发）+ `VersionHistorySupport.swift` + `VersionHistoryViews.swift`（⇧⌘G 版本历史窗口 + 侧栏版本历史条）；删除 Git 面板 UI 三文件与 `GitAppModelTests`（Core Git 保留）；Core +30 / App 22 项测试（总 1922）；详见 CHANGELOG | `feat/local-history` |
| 首次引导 / 欢迎页 / 最近项目（0.3） | `TRequestApp/WelcomeSupport.swift`（`RecentProject` / `RecentProjectsStore` UserDefaults `recentProjects` 最多 5 条 / `WelcomeSupport.recentsState` / `OnboardingPolicy` `onboardingSeen` / `OnboardingContent` 4 页双语）+ `WelcomeView.swift`（欢迎页）+ `OnboardingView.swift`（`OnboardingSheet` 520×420）+ `AppModel(preferences:)`（`presentOnboardingIfNeeded` / `showOnboarding` / `dismissOnboarding(markSeen:)` / `openRecentProject` / `apply(store:)` 记最近项目）+ 帮助菜单「入门引导」「最近项目」；`WelcomeOnboardingTests` 23 项；详见 CHANGELOG 与 `docs/ARCHITECTURE.md` §0 | `feat/onboarding` |
| 保存响应示例（0.3） | `TRequestCore/Examples/`（`ResponseExample` / `ResponseExampleBuilder` / `ResponseExampleManager`）+ App「保存为示例」按钮与「示例」tab（`ResponseExampleSupport.swift`）+ OpenAPI 导出响应示例；详见 `docs/ARCHITECTURE.md` §16 | `feat/saved-examples` |
| Insomnia 导入（0.3） | `TRequestCore/Insomnia/`（`InsomniaImporter` / `InsomniaImportResult`）+ App `ImportPlanKind.insomnia` / `makeInsomniaPlan` / 文件菜单「导入 Insomnia…」；详见 CHANGELOG 与 `docs/ARCHITECTURE.md` §0 | `feat/insomnia-import` |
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
| OAuth2 + 自定义 HTTP 凭证（**归 0.2**） | `OAuth2PKCE` / `OAuth2Client` / `OAuth2LoopbackServer` / `OAuth2Authorizer`（`ASWebAuthenticationSession`）；`CustomHTTPCredentialFetcher`（只允许 loopback 端点、5 秒超时、1 MB 上限）；`CredentialTokenService`（到期前 60 秒刷新 + single-flight）；凭证窗新增 OAuth2 / 自定义 HTTP 表单与「授权登录 / 刷新 / 清除 / 测试获取」；`CredentialAuthRetry` 401 重试纯逻辑（发送路径尚未接） | `eb57b2c` + `6577ef7` |
| 多级变量 + secret + 继承（**Core 归 0.2**） | `VariableScope`（请求级 > context > 集合 > 分组（由内向外）> 环境）；`RequestInheritance`（集合 / 分组头与认证继承，请求自身覆盖）；`ProjectSecrets`（`.trequest/secrets.json` 0600，secret 变量真值不进项目 JSON）；`RequestExecution` / `RequestPreparer` 接 `inheritance:`；App 编辑 UI 待接 | `5f6d36b` + `12edc49` |
| M5 Runner App 接线（批量运行窗口 / 结果表格 / 报告导出，**归 0.2**） | `RunnerView.swift`（独立窗口：配置区 集合 / 环境 / 并发 1–32 / 首错即停 / CSV·JSON 数据源、请求勾选清单 + 全选 / 全不选、运行进度与取消、统计条 + 阈值配色 `Table` + 行详情、清空结果、导出 JUnit XML / JSON）、`AppModel+Runner.swift`（`runnerState` idle / running / finished / cancelled / failed + `runnerProgress` / `runnerReport` / 配置草稿 / 数据源；`Task.detached` 跑 `Runner.execute`、可取消、运行中禁止重复启动；报告只存会话内存、不写项目文件）、`RunnerSupport.swift`（纯逻辑）；入口「运行 → 运行集合…」⇧⌘R 与侧栏集合右键「运行集合…」 | `feat/runner-ui`（见 CHANGELOG） |
| 变量 / secret / 继承 App 接线 + 请求级覆盖 UI（**归 0.2**） | 发送路径（startSend / startSSE / 历史重放 / Runner / 变量诊断）接 `RequestInheritance`；环境变量表 + 变量 tab（请求级变量含私密）+ 集合 / 分组设置窗口（变量 / 默认请求头 / 默认认证，可撤销 + `ProjectStore` 自动拆 secret）编辑 UI；请求级超时 / 重定向覆盖控件（请求编辑区「变量」tab）；认证 tab 继承来源小字 | `feat/vars-ui`（见 CHANGELOG） |
| GraphQL Core + App 界面（**归 0.2**） | `TRequestCore/GraphQL/`（模型 / `GraphQLRequestPreparer` / `GraphQLResponseParser`）+ 请求编辑区 HTTP / SSE / GraphQL 三选模式（`GraphQLSupport.swift` / `GraphQLViews.swift`：Query / Variables JSON 校验与格式化 / Operation Name；`GraphQL` 分段替代「请求体」）、发送走普通 HTTP 路径（`RequestPreparer` 编码 JSON）、历史重放 / 载入、响应体 tab 顶部 `GraphQLResultBar`（data / errors 列表 + 懒解析缓存） | `feat/graphql-core` + `feat/graphql-ui`（见 CHANGELOG） |
| 网络设置（**归 0.2**） | `NetworkSettings` / `NetworkProxyDictionary` / `NetworkChallengeHandler`（手动 HTTP 代理 / SOCKS、p12 客户端证书、`allowInsecureTLS` + 证书指纹白名单、预置 `Proxy-Authorization`）；`NetworkSettingsStore`（非敏感进 UserDefaults、密码进 Keychain）；请求级 `timeoutOverride` / `redirectPolicyOverride`；设置窗「网络」区；`HTTPClient` + `SSEClient` 共用 | `43e9eb7` + `99a76a2` |
| 0.3 CLI 批量运行器（`tRequest run`） | `TRequestCore/CLI/`：`CLIArgumentParser`（`--collection` / `--request` / `--env` / `--no-env` / `--data` / `--concurrency` / `--stop-on-first-failure` / `--timeout` / `--junit` / `--json` / `--quiet` / `--verbose` / `--no-color` / `--help`，退出码 0/1/2/3）、`CLIRunner`（复用 `Runner.execute` + 继承 + 环境回退 state.json + 无 Cookie Jar + 临时目录隔离 + JUnit/JSON 导出）、`CLIOutput`（逐项进度 / 汇总 / CJK 对齐）；`TRequestApp/CLIEntry.swift` 在 `TRequestLauncher.main()` 最前面拦截 `run` / `--version` / `--help`（不建 `NSApplication`）；测试 53 项（Core 47 + App 6） | `feat/cli-runner`（见 CHANGELOG） |
| 0.3 CI 首次 GitHub 真跑（`chore/ci-verify`） | `ci.yml` runner 换 `macos-15-intel`（arm64 `macos-15` 排队 15 分钟拿不到机）；`RequestEditorView` 的 24 个 `.onChange` 链拆 3 段（Xcode 16.4 / Swift 6.1.2 类型检查超时）；两处环境相关测试断言钉死（base64 字节数固定表、重开集合名单用 Set）；`docs/CI.md` 记首次真跑；`NetworkTLSTests` 子进程等待去 `waitUntilExit`（CI 卡死根因）；job timeout 45→25 分钟；run `52839661759` 与 main push run `52852425243`（`a1a7196`）两个 job 全绿 | `chore/ci-verify`（见 CHANGELOG） |
| 0.3 文档收尾（`docs/closeout`） | 英文 README `README.en.md`（与 `README.md` 顶部互链；中文 README 同步补 OAuth2 / 自定义 HTTP 凭证、网络设置、多级变量 + 继承、CLI 条目、`scripts/bench.sh` / `scripts/lint.sh`、⇧⌘R / ⇧⌘G 快捷键）；`docs/GRPC.md`（评估结论：暂不做）；`docs/NOTARIZATION.md`（公证评估，`docs/RELEASE.md` §7 链接）；`docs/MANUAL-QA.md`（手动 UI 验收清单）；`docs/ROADMAP.md` 收尾（0.3 状态、§3.11 等你定清单）；见 CHANGELOG | `docs/closeout`（见 CHANGELOG） |

> 版本归属：上表从「SSE」到「网络设置」这批（含 OpenAPI / Postman / 代码生成 / Runner Core / OAuth2 / 变量继承 / 网络设置）已在 `main`，但**按 §0 归到 0.2.0 发版**；0.1 只按 §0.1 清单验收。

---

## 2. 进行中

> 2026-12-30 更新：请求体类型编辑器（#27）与响应体图片预览（#28）都已合入 `main`，上一轮「进行中」表里那两行作废。安全加固 + 质量修复批次（App 侧接线 + 审计 Top 10）也已合入。

| 项 | 线程 / 分支 | 现状 | 待办 |
|---|---|---|---|
| **真机验收**（→ 0.1 门槛） | — | **所有 UI 交互从头到尾只做过编译 + 纯逻辑单测，从未启动过 GUI 点过**（开发环境无 GUI 权限） | 见 [docs/MANUAL-QA.md](MANUAL-QA.md)（逐条 checkbox + 预期）与 §6，发版前必须走完「必做」 |

---

## 3. 待做（Backlog，按模块）

### 3.1 传输与请求

| 项 | 优先级 | 来源 |
|---|---|---|
| 流式上传 / 下载 + 进度条 + 随时取消；`URLSessionDownloadTask` / `uploadTask`；大响应落 `.trequest/cache/` 拿引用 | P0 | PRD §1 · 架构§4 |
| 请求级覆盖：超时 / 重定向 / 代理 / 证书（现在超时只有全局设置，重定向只有 `HTTPRedirectPolicy` 模型） | P1 | PRD §1 · 架构§4 |
| 代理配置（`URLSessionConfiguration` 级 + 请求级覆盖） | P1 | PRD §1 |
| 客户端证书（`.trequest/certs/` 目录 + `URLSessionDelegate` 挑战处理） | P1 | PRD §1 · 架构§1 |
| ~~Cookie Jar + 响应 Cookie 查看~~ ✅ 已落地（Core + App 接线，见 §0.3 清单 / §1） | P2 | 竞品调研 |
| TLS / 自签证书选项（跳过校验、自定义 CA，默认拒绝） | P1 | PRD §1（客户端证书）· 架构§4 |
| HTTP/2 验证（为 gRPC 铺路，确认 `URLSession` 实际协商结果） | P2 | 架构§4 |
| ~~GET 带请求体：系统栈拒绝（-1103）~~ ✅ 已做提示 + 「改为 POST 并发送 / 复制为 cURL」+ 错误人话（`GETBodyLimit`，见 CHANGELOG 2027-01-01）；**libcurl 兜底评估过（SwiftPM + 系统 libcurl 可行）、暂不做**——报告在 Alma scratch，不进仓 | — | 2026-12-31 调研 |

### 3.2 协议

| 项 | 优先级 | 来源 |
|---|---|---|
| ~~SSE~~ ✅ 第一版已落地（见 §1；实现见 `docs/ARCHITECTURE.md` §13）。仍待做：自动重连（`retry` / `Last-Event-ID`）、SSE 的后置脚本 / 断言求值、事件搜索 / 过滤 / 另存、响应头 tab | P1 | PRD §1 · 架构§4/§13 |
| ~~GraphQL（M2.5）~~ ✅ 第一版已落地（Core `feat/graphql-core` + App 编辑 / 响应 UI `feat/graphql-ui`，见 §1 / §0.2 清单）。仍待：schema 内省 / 字段补全、语法高亮、subscription（待 WebSocket） | P2 | PRD §1.1 · 架构§7 |
| ~~WebSocket（M7）~~ ✅ Core + App 已落地（Core `feat/websocket-core` + App 接线 `feat/websocket-ui`、`feat/websocket-complete`：二进制发送 + 每条文本消息的后置脚本 / 断言求值，见 §0.3 清单 / `docs/ARCHITECTURE.md` §4）。仍待：自动重连 | P2 | PRD §1.1 · 架构§4/§7 |
| gRPC（M7）：`.proto` / 服务端反射一元调用，状态码 + metadata；**需先评估零依赖下自研 HTTP/2 帧的成本** | P2 | PRD §1.1 · 架构§4/§7 |

### 3.3 脚本与断言（差异化重点）——四项已在 M3 落地（见 §1；Runner 引擎与批量运行窗口已落地，批量断言套件仍待做）

| 项 | 优先级 | 来源 |
|---|---|---|
| ✅ JavaScriptCore 沙箱：白名单桥接（`request` / `env` / `context` / `cred` / `assert`），不暴露文件系统 / fetch / 进程，执行超时（`JSContextGroupSetExecutionTimeLimit`，私有符号，符号缺失时退化） | P0 | PRD §5 · 架构§3（M3） |
| ✅ 前置脚本（改参数 / 头 / 调凭证）与后置脚本（提取响应字段写 `context`） | P0 | PRD §5 · 架构§3 |
| ✅ 断言：状态码、JSONPath、响应时间阈值、字段存在性（声明式 `AssertionRule` + 脚本 `assert.*`，合并显示在响应区「测试」tab） | P0 | PRD §5 · 架构§3 |
| ✅ 上下文链式传递：上一请求输出变量给下一请求用（`context.set` → `.trequest/state.json`，重启恢复） | P0 | PRD §5 |
| ✅ 内置模块 + 安全 `require` 白名单（0.4）：`crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`，未知 / 危险模块拒绝 | P1 | 用户反馈 2026-12-31 |

### 3.4 变量与组织

| 项 | 优先级 | 来源 |
|---|---|---|
| 多级作用域：集合 / 项目 / 全局（`RequestPreparer.mergedContext` 预留了合并口）+ 请求级覆盖 | P1 | PRD §8 · 架构§9 |
| secret 变量：值只存本地 vault、界面打码、不写项目文件 | P1 | PRD §8 |
| 变量自动补全（编辑器里 `{{` 弹候选） | P1 | PRD §8 · 竞品调研 |
| 未定义变量提示增强（已有顶部小字 `draftVariableHint`；补内联定位 / 一键新建变量） | P1 | 竞品调研 · 用户 |
| Collection / Folder 级认证与公共请求头继承（请求可覆盖） | P1 | PRD §8 · 竞品调研 |
| ✅ Postman Collection v2.1 + Postman Environment 导入（文件 →「导入 Postman…」⇧⌘P 自动识别，先预览再写）；✅ Insomnia 导出导入（文件 →「导入 Insomnia…」仅菜单，v3 / v4 / v5，先预览再写，`feat/insomnia-import`） | P1 | PRD §8 · 竞品调研（M4） |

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

### 3.7 Git（Core 保留，App 面板 UI 已移除）

| 项 | 优先级 | 来源 |
|---|---|---|
| ~~项目内 Git 操作入口（status / diff / add / commit / pull / push / 切换分支，冲突只列文件不自动合并）~~ App 面板 UI 已撤（`feat/local-history`，2026-12-31 用户决策：Git 推送 / 云同步由用户在终端主动做）；Core `TRequestCore/Git/`（`GitClient` / `GitRunner` / 模型 + `GitClientTests` 50 项）保留，留给以后「一键同步」 | — | PRD §3 · 架构§6 |
| ~~本地「版本历史」（自带的快照历史，替代 Git 面板）~~ ✅ `feat/local-history`：`.trequest/versions/` 内容寻址 blob + 快照清单 + 自动保存合并 + 保留 GC + 行级 diff + 整项目 / 单文件恢复；UI「文件 → 版本历史…」⇧⌘G + 侧栏条；见 CHANGELOG 与架构 §6.1 | P1 | 用户 · 架构§6.1 |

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
| ~~首次引导 / 空状态引导（新建项目、示例请求）~~ ✅ 已落地（`feat/onboarding`：欢迎页 = 新建 / 打开项目 + 最近项目 + 快捷键·引导·文档链接；首启 4 页入门引导；示例请求未做） | P2 | 用户 |
| 撤销覆盖更多动作（现在覆盖集合操作与重命名；环境 / 凭证 / 历史未纳入） | P2 | 用户 |
| 品牌 / 关于窗口 | P2 | PRD §7 |

### 3.10 分发

| 项 | 优先级 | 来源 |
|---|---|---|
| ~~首版发不发 0.1.0 / 何时发~~ | ✅ 已定并已发（2026-12-31，GitHub Release `v0.1.0`，direct；见 §0.1 checklist） | 用户 |
| 公证：现阶段 PRD 定「Apple Development 签名 + Hardened Runtime，不公证，有 Developer ID 再升级」 | P2（待用户定） | PRD 头部 · `docs/RELEASE.md` |
| Gitee 镜像（`scripts/release.conf` 的 `GITEE_REPO` 留空，`GITEE_TOKEN_FILE` 指向 `~/.config/trequest/gitee-token`） | P2 | 用户 |
| 沙盒版（`scripts/make-release.sh`）实机验证：凭证 vault 落容器 `~/Library/Containers/io.github.gabinlin1990.trequest/Data/…`、`TREQUEST_PROJECT_PATH` 被沙盒挡、文件授权书签 | P0（发版前） | 架构§0/§2 |

### 3.11 等你定（决策清单，2026-12-31 整理）

> 只汇总上面已经出现过的待定项，不新增决定；每条的细节见「出处」。所有项都**还没有决定**。

| # | 事项 | 选项 | 影响 | 出处 |
|---|---|---|---|---|
| 1 | ~~首个版本 0.1.0 发不发、何时发~~ | ✅ 已定：用户定 0.1.0 首发，2026-12-31 已发 GitHub Release `v0.1.0`（direct） | `appcast.json` 已在 Release 资产里（`releases/latest/download/appcast.json`） | §3.10 · §0 0.1 checklist |
| 2 | Gitee 镜像 | ✅ 本次已定：只发 GitHub（`GITEE_REPO=""` 未镜像）；以后 B 建 Gitee 仓、填 `GITEE_REPO` + 放令牌 | 填了才会推 Gitee 并把镜像地址写进 `appcast.json` 的 `zipMirrors` | §3.10 · `docs/RELEASE.md` |
| 3 | Developer ID 公证 | A 维持现状（Apple Development + Hardened Runtime，不公证）；B 付费会员 + Developer ID Application 证书 + 改 `make-release.sh` 后公证 | 只影响首次打开的 Gatekeeper 提示；选 B 要先确认「有没有付费 Apple Developer Program 会员」（仓库无记录） | `docs/NOTARIZATION.md` · §3.10 |
| 4 | 付费墙 / license 校验的切点 | 现在是「发版稳定前不写 paywall」（PRD §四） | 何时开始对增值功能收费 | §3.6 · PRD §四 |
| 5 | cURL `-u user:pass` 明文 Authorization 怎么办 | A 维持现状（有警告，仍写进项目 JSON）；B 改成「新建凭证引用」 | 安全 vs 方便 | `docs/SECURITY.md` · §8 L6 |
| 6 | 要不要做 gRPC | A 不做（当前结论，`docs/GRPC.md`）；B 0.4 做 gRPC-Web / Connect 一元调用（复用 HTTP 层）；C 破例引入 SwiftNIO + grpc-swift | 只有 C 需要你先同意推翻「零第三方依赖」 | `docs/GRPC.md` §5–§6 · §0.3 清单 |
| 7 | ~~Insomnia 导入~~ | ✅ 已定并落地（`feat/insomnia-import`，0.3 收尾时补做；不需要再定） | 已实现 v3 / v4 / v5 导出导入（先预览再写、可撤销） | §1 · CHANGELOG |
| 8 | 邮件菜单栏通知器（非本仓） | 等你在确认公司 IMAP 细节后再决定 | 与 tRequest 无关 | §5 |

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

> 逐条（带预期结果、按必做 / 可选 / 需要网络·账号分组）的版本在 **[docs/MANUAL-QA.md](MANUAL-QA.md)**；下面保留原来的粗粒度清单。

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
- [ ] `chore/audit-quality-p2` 新增行为（只编译 + 单测）：OAuth2 凭证 401 自动刷新并重放一次（响应显示最终结果、历史一条）、批量运行配置草稿关窗 / 重启后恢复、Postman 导入的 prerequest / test 脚本直接执行（`pm.*` 垫片）、GraphQL variables 插值后非法 JSON 的转义提示、历史时间格式（缓存 formatter 后仍正确）、图片预览后台解码、在辅助窗口里按 ⌘Z 不撤主窗口集合操作
- [ ] 本地版本历史（⇧⌘G / 侧栏「版本历史」条）：时间线分组、变更文件 A/M/D、行级 diff、整项目 / 单文件恢复（含恢复前快照）、清理旧快照、英文界面无中文
- [ ] 批量运行窗（菜单「运行 → 运行集合…」⇧⌘R / 侧栏集合右键「运行集合…」）：集合 / 环境 / 并发 Stepper / 首错即停 / 数据源 CSV·JSON（文件面板、文件名 + 行数、错误内联、清除）/ 请求勾选清单（全选 / 全不选）/ 运行 → 停止 / 进度条 / 统计条与状态码分布 / `Table` 阈值配色与行选中详情 / 清空结果 / 导出 JUnit XML·JSON（NSSavePanel）/ 关窗重开报告仍在

---

## 7. 建议的下 3 步（按顺序）

> 2026-12-31 更新：0.2 / 0.3 的开发项（SSE、OpenAPI / Postman / 代码生成、Runner、OAuth2、变量继承、网络设置、GraphQL、WebSocket、本地版本历史（原 Git 面板）、CLI runner、i18n、CI / 覆盖率 / lint、性能收尾、质量审计）都已进 `main`。现在排序如下：

1. **走一遍真机验收：`docs/MANUAL-QA.md` 的「必做」项（再走 §6）。**
   理由：所有单测都是纯逻辑，**唯一没验证过的是界面本身**（开发环境无 GUI 权限）；越晚实机验收，越可能一次性爆出一堆交互问题；App Sandbox / Keychain / 文件选择这些只有真机能暴露。验收发现的坑优先级高于任何新功能。
2. **确认发不发 0.1.0（§0.1 发布门槛 + §3.11 决策清单：版本号、Gitee 镜像、是否公证），然后发首版。**
   理由：`AppIcon.icns`、README（中英）、发版说明、更新器配置、发布管线都已就绪；更新器（appcast + Ed25519）与真实 `make-release.sh` 产物只有存在第一个 Release 之后才真正能被验证。
3. **按需求排 0.4 候选：无障碍完善、首次引导 / 空状态、gRPC-Web / Connect 一元调用（可选，见 `docs/GRPC.md`）。**
   理由：这些是 0.3 清单里剩下的 `⬜` 项（保存响应示例、Insomnia 导入已在 0.3 落地）；其中 gRPC 路线与是否破例引入依赖要先看 §3.11 的决定。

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
