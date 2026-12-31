[English](README.en.md) | 简体中文

# tRequest

本地优先的 macOS 原生 API 测试客户端。请求、凭证解析、脚本、断言全部在本机完成；项目就是一个 Git 仓库。

界面支持 **简体中文 / English**（设置 → 语言：跟随系统 / 简体中文 / English）；本轮只做这两语，规则与英文术语表见 `docs/I18N.md`；英文版 README 见 [README.en.md](README.en.md)。

## 安装与首次打开

一行命令安装 **direct 版**（非沙盒、带应用内更新；自动校验 sha256、装完清掉隔离属性，不再弹「仍要打开」）：

```bash
curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
```

想先看一眼脚本再跑：

```bash
curl -fsSL -o install.sh https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh
less install.sh && bash install.sh
```

- 默认装到 `/Applications/tRequest.app`（当前用户没有写权限时自动回退 `~/Applications/tRequest.app`）；下载优先 GitHub Releases，失败且配置了 Gitee 镜像时回退 Gitee。`--install-dir` / `--local-zip` / `--source` / `--dry-run` 等参数、校验方式、覆盖安装与回滚说明见 [docs/INSTALL.md](docs/INSTALL.md)。
- **慢链路**：v0.1.1 起 Release 里的 `install.sh` 已加固（下载最长等 15 分钟 + 低速判定 + 退避重试 + 断线续传），20–30 KB/s 的慢链路也能装完；只有 v0.1.0 那份旧资产还是 `--max-time 300`，请始终用 `releases/latest/download/install.sh`。
- 系统要求：macOS 14 或更新版本（发布包同时支持 Apple 芯片与 Intel）。
- 手动安装（不跑脚本）：从 [GitHub Releases](https://github.com/gabinlin1990/tRequest/releases) 下载 `tRequest-<版本>.zip`，解压后把 `tRequest.app` 拖进「应用程序」；发布包用 **Apple Development 证书**签名并启用 Hardened Runtime、**未做 Apple 公证**，首次打开请在「应用程序」里对 `tRequest.app` **右键 → 打开**（或到「系统设置 → 隐私与安全性」点「仍要打开」），之后正常双击即可。也可以用安装脚本装本地 zip：`bash install.sh --local-zip ~/Downloads/tRequest-<版本>.zip`。
- 从旧沙盒版切换：先退出旧版再跑一行安装；旧包第一次换成 direct 版时可能仍要放行一次（右键 → 打开），之后不再出现；direct 首次启动会把旧沙盒容器里的偏好与 `vault/` 自动迁移过来（见 [docs/DISTRIBUTION.md](docs/DISTRIBUTION.md)）。
- 另有 **store 变体**（App Store 沙盒备选：沙盒 + 网络权限、更新器入口编译期去掉）只本地打包、不发布到 GitHub（也不产一行安装脚本）；两个变体同一个 bundle id，同机不要同时安装。构建 / 打包 / 迁移说明见 [docs/DISTRIBUTION.md](docs/DISTRIBUTION.md)。
- 除了你主动发送的请求和检查更新，应用不访问网络；没有账号、没有遥测。

也可以从源码运行（需要 Xcode 16 或更新版本）：

```bash
swift build                      # 编译
bash scripts/build-app.sh        # 组装 build/tRequest.app（direct，本地调试用，ad-hoc 签名、不开沙盒）
bash scripts/build-app.sh --variant store   # 组装 build/tRequest-store.app（store 沙盒变体，无更新器）
open Package.swift               # 或在 Xcode 里打开 Package.swift → scheme 选 TRequestApp → ⌘R
```

## 功能总览

- **本地项目**：一个项目就是一个本地文件夹，集合、环境、凭证引用都是 JSON，随 Git 版本管理；响应缓存和历史只存在项目 `.trequest/`（已默认 gitignore，不进 Git）。
- **欢迎页与首次引导**：没有打开项目时的主区域是欢迎页（应用图标 + 一句定位 + 「新建项目…」「打开项目…」+ 最近项目（最多 5 个，点一下直达；路径失效的灰显可移除；首次为空不显示）+ 页脚「全部本机执行 · 无遥测 · 不上传」与「快捷键 / 入门引导 / 打开文档」链接）。首次启动自动弹出 4 页入门引导（本地优先 / 项目就是一个文件夹 / 30 秒上手（常用快捷键）/ 还能做什么），关掉后不再自动弹，可从「帮助 → 入门引导」或欢迎页再打开；帮助菜单还有「最近项目」子菜单。最近项目只记在本机偏好里，不写项目目录。
- **请求工作台**：选方法、填地址，编辑查询参数、请求头、请求体；请求体支持 无 / JSON / 文本 / 表单 / multipart / 二进制，改动自动保存，集合级操作可 ⌘Z 撤销。
- **GraphQL**：请求模式分段切到 GraphQL（与 HTTP / SSE 互斥），Query、Variables（JSON 校验 + 格式化）、Operation Name 独立编辑，发送时自动编码成 GraphQL over HTTP 的 JSON 请求体（Content-Type `application/json`，手写了就不覆盖）；响应体上方显示 GraphQL 结果条——`data` 正常绿色提示，`errors` 逐条列出（message + 行列 / path），原始 JSON 照常 Pretty / Raw / Text；树状模式下结果条多一个 `Data | 完整` 分段：`Data` 以 `data` 为树根（路径 `$…`），`完整` 看整包响应（`$.data…`），`data` 为 null / 缺失时自动回退整包。
- **Cookie 自动管理**：设置里「自动管理 Cookie」（默认开）——响应里的 `Set-Cookie` 存进当前项目的 `.trequest/cookies.json`（不进 Git，会话 cookie 只在内存），之后对同域名请求自动带 `Cookie`（手写的 `Cookie` 头仍优先）；HTTP、SSE、批量运行、历史重放共用同一个项目 jar。响应头 tab 顶部有「Set-Cookie（N 条）」小节看每条 cookie 的属性；设置里可一键清空（带确认）。
- **WebSocket**：请求模式分段切到 WebSocket（与 HTTP / SSE / GraphQL 互斥，地址填 `ws://` 或 `wss://`，`http` / `https` 自动按 `ws` / `wss` 处理）；握手带上参数 / 请求头 / 认证 / Cookie 与前置脚本结果，连接后响应区变成消息时间线——`↑` 发送 / `↓` 接收、时间、文本预览或二进制摘要（只留前 64 字节预览），点一条看详情 / 复制，底部发送框 Enter 发文本、旁边「二进制」按钮选文件发送（单条文本 / 二进制都 256 KB 上限，超了内联提示、不断连接；二进制消息只留前 64 字节预览 + 总大小）；顶栏有「断开 / 连接」「Ping（延迟）」「清空」、收发 / 丢弃计数与断言徽标（有失败红 `✗ N`、全通过绿 `✓ N`）。**后置脚本与声明式断言对每条收到的文本消息各跑一次**：这条消息就是 `pm.response`（状态码取握手码 101、`pm.response.text()` / `.json()` 是消息文本、`pm.response.responseTime` 是连上后到消息到达的毫秒数），`pm.request` 是连接请求；脚本里 `pm.test` / `assert.*` 的断言结果与脚本日志显示在该消息详情里（时间线行给 ✓ / ✗ / ! 标记），`pm.environment` / `pm.globals` 变更跨消息累积；二进制消息不跑（记跳过）；脚本出错 / 断言失败不影响连接；结果只留最近 50 条消息、每条最多 50 条断言 / 50 条日志。消息不落盘、不进历史，时间线只留最近 500 条 / 文本 2 MB；批量运行会跳过 WebSocket 请求。
- **响应查看**：状态码、耗时、大小、响应头；JSON 响应体可在 **树状 / Pretty / Raw** 间切换（树状：可展开折叠、搜索、复制路径与值；默认仍 Raw，不解析），非 JSON 在 Text / Raw 间切换，支持 ⌘F 查找、复制、另存为，`image/*` 可直接预览图片；大响应流式落盘、按需读取，下载有进度、可随时取消。
- **保存响应示例**：响应区顶部「保存为示例」把当前 HTTP 响应存成示例（正文最多存 16 KB 前缀，`Set-Cookie` / `Authorization` 等敏感响应头不保存，二进制 / 图片只存元信息），写在请求的 `collections/<id>.json` 里随项目进 Git；响应区「示例」tab 左侧列表示例（状态码 / 大小 / 时间），右侧等宽只读正文 + 复制正文 / 重命名 / 删除；单请求最多 20 条 / 100 KB，超了自动淘汰最旧的（新增的那条保留）；SSE / WebSocket 响应不能保存为示例。
- **环境与变量**：多环境管理、随时切换；`{{变量}}` 在地址、参数、请求头和请求体里自动替换，发送前提示未定义变量。多级作用域（请求级 > 上下文 > 集合 > 分组 > 环境）+ 继承（集合 / 分组的默认请求头与默认认证，请求级可覆盖；在集合 / 分组设置窗里编辑）；secret 变量真值只存本机 `.trequest/secrets.json`（不进 Git），界面打码显示。
- **凭证仓库**：Basic / Bearer / API Key / OAuth2（授权码 + PKCE）/ 自定义 HTTP 凭证加密保存在本机（Keychain 主密钥），项目文件只记凭证引用，不含明文；发送时按认证配置自动注入，请求里手写的同名请求头优先。OAuth2 / 自定义 HTTP 凭证收到 401 时自动刷新令牌并重放一次（只对单发 HTTP，最多一次）。
- **网络设置**：设置 → 网络里配置代理（跟随系统 / 直连 / 手动 HTTP·HTTPS 或 SOCKS）、客户端证书（p12，密码存钥匙串）、TLS 选项（允许不安全 TLS，仅调试用；或叶子证书 SHA-256 指纹白名单）；代理密码同样存钥匙串，不写项目文件。
- **脚本与断言**：请求可带前置 / 后置 JavaScript（隔离沙箱，不能访问文件、进程和网络）和声明式断言，结果显示在响应区「测试」页；后置脚本写入的上下文变量可以传给下一个请求。
- **批量运行（Collection Runner）**：菜单「运行 → 运行集合…」（⇧⌘R）或集合标题右键「运行集合…」打开独立窗口——勾选集合 / 请求子集、选环境与并发（1–32）、可选 CSV / JSON 数据源（≤4 MB，列名即 `{{变量}}`）、首错即停；运行中可停止，结果用带阈值配色的表格 + 统计条（总数 / 通过 / 失败 / 跳过 / 取消、成功率、平均 / p70 / p95、状态码分布）展示，可导出 JUnit XML / JSON 报告。定位是集成测试，不是压测；报告只含摘要（不含响应体）且只在会话内存里，不写项目文件。
- **命令行（`tRequest run`）**：复用批量运行同一套内核，在终端 / CI 里无界面跑集合（`--collection` / `--request` / `--env` / `--data` / `--concurrency` / `--junit` / `--json` 等），退出码 0 / 1 / 2 / 3；另有 `--self-test` 无界面自检。详见下面「命令行」。
- **cURL 互转**：粘贴 `curl` 命令一键导入为请求；也能把当前请求按当前环境解析变量后复制成 `curl` 命令。
- **导入 OpenAPI**：菜单「文件 → 导入 OpenAPI…」（⇧⌘O）读 OpenAPI 3.0 / 3.1（JSON 或 YAML，≤10 MB），按 tag 分组新建集合，先给预览（集合 / 请求数 / warnings）再确认写入，可 ⌘Z 撤销。
- **导入 Postman**：菜单「文件 → 导入 Postman…」（⇧⌘P）自动识别 Postman Collection v2.1（文件夹 → 分组、集合变量 → 环境、脚本注释保留）或 Postman Environment（secret 值留空不落明文）；同样先预览再导入。
- **导入 Insomnia**：菜单「文件 → 导入 Insomnia…」（仅菜单，无快捷键）读 Kong / Insomnia 导出 JSON（`_type: "export"`，格式 v3 / v4 / v5，≤10 MB）：每个 workspace → 一个集合、`request_group` → 分组、`request` → 请求（`{{ _.var }}` 转成 `{{var}}`，`{% … %}` 模板标签原文保留 + 提示）、`environment` → 环境（疑似凭证的变量值留空）；明文认证不写进项目文件，cookie_jar / api_spec 等未知资源跳过并提示；脚本：纯 JS 和只 `require` 沙箱内置模块（`crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`，带 `node:` 前缀同样认）的原样导入，`insomnia.*` / `module.exports` / `__dirname` / `__filename` / 非白名单模块 / 动态 `require` 整段跳过并在提示里写明原因；先预览再导入，可 ⌘Z 撤销集合。
- **复制为代码**：请求编辑区「复制为代码 ▾」、侧栏右键「复制为代码」、编辑菜单，可把当前请求按当前环境解析变量后复制成 cURL / Swift / Python / JavaScript 代码。
- **请求历史**：每次发送自动记录（最近 200 条），历史窗口支持搜索、重新发送、载入到编辑器、删除与清空；敏感值自动打码。
- **本地版本历史**：项目改动自动记成内容寻址快照（存在 `.trequest/versions/`，不进 Git）：只跟踪集合 / 环境 / 项目文件等文本 JSON，单文件 ≤ 1 MB，同一内容只存一份；自动保存 2 分钟内合并成一条，保留最多 200 条 / 30 天 / 100 MB（最近 10 条不清），超限自动清理并回收未引用数据。菜单「文件 → 版本历史…」（⇧⌘G）或侧栏底部「版本历史」条打开独立窗口：按今天 / 昨天 / 日期分组的快照时间线（时间、动作、变更摘要）、变更文件列表（新增 / 修改 / 删除徽标）、行级 diff（加绿减红），可一键恢复整个快照或单个文件（恢复前自动再记一条，可反悔）。**不带 Git 面板**：项目仍默认 `git init`，需要推送 / 云同步 / 冲突处理时请自己在终端用 git。
- **原生 macOS 体验**：侧栏顶部项目区（项目名 + 路径缩略 + 「新建请求」按钮 + ⋯ 菜单：新建分组 / 新建集合 / 在 Finder 中显示项目 / 复制路径），集合 / 分组标题常显 `+` 与 `⋯` 按钮、请求行悬停或选中显示 `⋯`（不再只靠快捷键和右键菜单），集合 / 分组菜单里有「删除集合…」「删除分组…」（先确认弹窗，写清会删多少请求 / 子分组；删除可 ⌘Z 撤销并自动存版本快照），侧栏搜索 / 折叠 / 拖拽排序，工具条缩窄时先压 URL 输入框、发送按钮始终可见，独立历史窗、凭证窗、环境管理窗，设置（请求超时、正文字号、响应体行号、更新开关），应用内检查更新，无界面自检 `--self-test`。

不做 / 暂不做：RPA、压测、云同步、在线协作、跨平台、自动合并 Git 冲突。更完整的现状与后续计划见 [docs/ROADMAP.md](docs/ROADMAP.md)，产品定位与边界见 [docs/PRD.md](docs/PRD.md)。

## 使用速览

1. **新建或打开项目**：欢迎页直接点「新建项目…」/「打开项目…」（或菜单「文件 → 新建项目…」⇧⌘N /「打开项目…」⌘O；打开过的项目会出现在欢迎页的「最近项目」里）。项目目录可以是一个新的空文件夹，也可以放在已有 Git 仓库里。第一次启动会先弹出 4 页入门引导，看过后可在「帮助 → 入门引导」再看。
2. **发第一个请求**：⇧⌘N 建好项目后按 ⌘N 新建请求，填地址、选方法，按需在「参数 / 请求头 / 请求体 / 认证 / 脚本 / 断言」里补充内容，⌘↩ 发送，⌘. 取消正在进行的请求。
3. **配置环境与凭证**：菜单「环境 → 管理环境…」新建环境并切到它；在 URL、参数、请求头或请求体里写 `{{变量名}}`。凭证走菜单「环境 → 凭证管理…」（⇧⌘K）新建，再在请求的「认证」页选用；也可以用 `{{cred:凭证ID}}`。
4. **搬进已有接口**：菜单「文件 → 导入 cURL…」（⇧⌘I）粘贴 `curl` 命令；「文件 → 导入 OpenAPI…」（⇧⌘O）/「导入 Postman…」（⇧⌘P）/「导入 Insomnia…」选 JSON / YAML 文件，预览后写入项目；「文件 → 导出 OpenAPI…」（⇧⌘E）把项目或单个集合导出成 OpenAPI JSON。反过来用「编辑 → 复制为 cURL」（⇧⌘C）或「复制为代码」导出当前请求（cURL / Swift / Python / JavaScript）。
5. **回看发过的请求**：菜单「显示 → 显示历史…」（⇧⌘H），可搜索、重新发送、载入到编辑器。
6. **加脚本与断言**：请求编辑区「脚本」页写前置 / 后置 JavaScript，「断言」页添加声明式规则，发送后在响应区「测试」页看逐项结果。

## 快捷键

| 操作 | 快捷键 |
|---|---|
| 新建项目 | ⇧⌘N |
| 打开项目 | ⌘O |
| 新建请求 | ⌘N |
| 新建分组 | ⌥⌘N |
| 新建集合 | 仅菜单（侧栏顶部 ⋯） |
| 重命名（选中的请求） | Return（侧栏选中后）/ 文件 → 重命名 |
| 导入 cURL… | ⇧⌘I |
| 导入 OpenAPI… | ⇧⌘O |
| 导入 Postman… | ⇧⌘P |
| 导入 Insomnia… | 仅菜单（无快捷键） |
| 导出 OpenAPI… | ⇧⌘E |
| 运行集合… | ⇧⌘R |
| 版本历史… | ⇧⌘G |
| 复制为 cURL | ⇧⌘C |
| 复制为代码（cURL / Swift / Python / JavaScript） | 编辑区「复制为代码 ▾」/ 编辑菜单 |
| 显示历史… | ⇧⌘H |
| 凭证管理… | ⇧⌘K |
| 复制请求 | ⌘D |
| 删除请求 | ⌘⌫ |
| 保存请求 | ⌘S |
| 发送请求 | ⌘↩ |
| 取消请求 | ⌘. |
| 撤销 / 重做 | ⌘Z / ⇧⌘Z |
| 格式化 JSON 请求体 | ⇧⌘F |
| 编辑器内查找 | ⌘F |
| 设置 | ⌘, |
| 搜索请求 | 侧栏顶部搜索框 |
| 快捷键帮助 | 菜单「帮助 → 键盘快捷键…」 |

## 文档入口

- 需求：`docs/PRD.md`
- 架构与项目目录模型：`docs/ARCHITECTURE.md`
- 界面文案本地化（i18n 机制 / 英文术语表 / 新增文案规则）：`docs/I18N.md`
- 安全基线（会拒绝什么 / 会脱敏什么 / 已知接受）：`docs/SECURITY.md`
- 路线与待办：`docs/ROADMAP.md`
- 发版说明（面向用户）：`docs/RELEASE_NOTES.md`
- 发布与更新（签名 / 打包 / appcast）：`docs/RELEASE.md`
- 双变体分发（direct 非沙盒 / store 沙盒、旧沙盒数据迁移）：`docs/DISTRIBUTION.md`
- 进程守护（direct 变体，主进程异常退出后自动恢复）：`docs/WATCHDOG.md`
- 安装（一行 install.sh / 手动安装 / 参数与校验 / Gitee 回退）：`docs/INSTALL.md`
- 公证评估（Developer ID / 待定）：`docs/NOTARIZATION.md`
- gRPC 评估（结论：暂不做）：`docs/GRPC.md`
- CI 与静态检查：`docs/CI.md`
- 手动 UI 验收清单（解锁屏幕后照着点）：`docs/MANUAL-QA.md`
- 开发须知（给 AI / 协作者）：`AGENTS.md`
- English README：[README.en.md](README.en.md)

## 功能细节

### JSON 编辑器与响应体查看器

请求体选「JSON」时是带行号的等宽编辑器：JSON 语法高亮、⌘⇧F 格式化 / 一键压缩、行内校验提示（`✓ JSON 有效` / `⚠ 第 n 行：错误信息`；含 `{{变量}}` 占位符时只提示「含变量占位符，暂不校验」）；请求体与响应体都用系统原生选中 / ⌘F 查找条 / ⌘Z 撤销。响应体 tab 的工具条在 JSON 响应上可在 **树状 / Pretty / Raw** 间切换（非 JSON 是 Text / Raw）：**默认不解析**——JSON 响应默认选 **Raw**（等宽、可滚动、不解析不高亮），用户点 **Pretty** 才按需解析这一屏片段（2 空格缩进、保持键顺序与数字原文、高亮、行号），点 **树状** 才在后台解析成可展开的 JSON 树（见下）；右侧「复制」复制当前显示文本、「另存为…」直接把落盘的响应原文件拷成文件；响应体超过 200,000 字符时只显示前一段并提示，完整内容走另存为。

**响应体 JSON 树（树状）**：点「树状」后按 RFC 8259 严格解析成可展开的树（自写解析器，保键序、数字原文不丢精度、重复键都列出、`\uXXXX` 与代理对正确解码；嵌套上限 512 层）；严格解析失败时给宽松回退（忽略 `//`、`/* */` 注释与尾随逗号，单引号 / 无引号键不支持），成功后树顶部显示「非标准 JSON（已按宽松模式解析）」提示条，仍失败给出错误行列并建议切 Raw。行显示 `▸ key: {…} 3 keys` / `▾ key: […] 12 items` / `key: "value"`（字符串预览截断 200 字符），每层缩进 16px，配色与 JSON 高亮一致。点击行 / 三角展开折叠，大数组默认先显示 50 项（点「…还有 N 项」看全部）；工具条有「全部展开 / 全部折叠」和搜索框（匹配键名或值、只留命中路径、最多 2,000 个）；右键复制路径（`$.data.items[0].name`）/ 复制值（字符串原样、对象紧凑 JSON），双击叶子复制值；页脚显示「N 个节点 · 已展开 M」。响应原始字节超过 2 MB 或超过 200,000 字符时不做树解析并提示改用 Pretty / Raw；节点超过 50,000 截断并提示。

响应体**流式落盘、按需读取**：下载时逐块写进项目的 `.trequest/cache/`（没打开项目时用系统临时目录），界面只持「文件 + 大小」；分类只看响应头 + 前 4 KB，文本只读需要的前缀（不超过 `字符上限 × 4` 字节），历史预览只读前 4 KB，图片预览用 ImageIO 直接从文件下采样；换响应 / 关响应时旧缓存文件自动删除（另有 24 小时过期清理）。发请求过程中响应区显示「下载中 x / y」进度，取消 / 超时立刻删掉写了一半的临时文件。

### 保存响应示例

响应区状态行右侧的「**保存为示例**」把当前这一次 HTTP 响应（含 GraphQL：它就是 HTTP + JSON）存成一条示例，纯离线可看：示例写在请求的 `collections/<id>.json` 的 `examples` 里，跟着项目走 Git。状态行 / 响应区「**示例**」tab 能离线翻看：左侧列表（状态码、名称、大小 · 保存时间，右键复制正文 / 重命名 / 删除），右侧详情（名称、状态码、Content-Type、大小、时间、请求行 + 等宽只读正文 + 可展开响应头），选中某条请求时如果它已经存了示例，直接落在「示例」tab（新响应到达切回「响应体」）。

保存规则（写死在一处，见 `docs/ARCHITECTURE.md` §16）：正文只存**前 16 KB 的 UTF-8 前缀**（不劈中文；超了标「已截断」，并记原始大小）；**二进制 / 图片响应只存元信息**（大小、Content-Type），不存字节；**敏感响应头整条不存**（`Set-Cookie` / `Authorization` / `X-Api-Key` / `X-Auth-Token` 等，只记省略了几条）；请求 URL 快照里敏感 query 值与 userinfo 密码打码成 `••••`。单请求最多 **20 条示例 / 共 100 KB**，超了自动淘汰最旧的（刚存的那条保留），并提示淘汰条数。保存 / 删除 / 重命名都走集合改动流程，可 ⌘Z 撤销；示例还会被导出进 OpenAPI 文档（取第一条完整的 2xx JSON / 文本示例写成 response example）。SSE 事件流、WebSocket 消息、失败请求不能保存为示例；历史记录里不带示例。

## 请求体类型

请求编辑区「请求体」tab 顶部的分段选择器可选 **无 / JSON / 文本 / 表单 / multipart / 二进制**，各类型已经填好的内容各自保留（切走再切回还在，没填内容的新类型按「无请求体」发送）。表单复用参数 / 请求头那套键值对行（启用、字段名、值，Content-Type 自动 `application/x-www-form-urlencoded`）；multipart 按行编辑文本字段或文件分片（字段名、值或文件路径 +「选择文件…」、可选 Content-Type，路径可以写 `{{变量}}`，没填完的行有内联提示，文件发送时才读盘、不进项目 JSON）；二进制选一个本地文件读成 base64 存进请求 JSON（上限 20 MB，显示文件名 + 大小，发送时还原原始字节）；文本类型可改 Content-Type（默认 `text/plain`），JSON 固定 `application/json`。

## cURL 导入与复制为 cURL

菜单「**文件 → 导入 cURL…**」（⇧⌘I）打开导入窗口：粘贴一条 `curl …` 命令，解析成请求加进当前选中请求所在的集合（没有选中就放第一个集合，没有集合会新建「默认集合」），然后自动选中它。支持多行续行、单/双引号与 `'\''` / `$'…'` 转义，以及 `-X`、`-H`、`-d/--data/--data-raw/--data-binary/--data-urlencode`、`-F`（文本与 `@文件`）、`-G`、`--json`、`-u`、`-A`、`-e`、`-I` 等选项；不支持的选项（`-o`、`--proxy`、`--cookie`、`--cert` 等）不会报错，会在窗口里列成提示。`-u user:pass` 会转成 `Authorization: Basic` 请求头并提醒：明文（base64）会存进项目文件，建议改成 `{{变量}}` 引用。反过来，请求编辑区右上角 / 侧栏单选右键 / 菜单「编辑 → 复制为 cURL」（⇧⌘C）会把当前请求按**当前环境**解析变量后生成可粘贴到 shell 的 `curl` 命令（单引号转义，多行用 ` \` + 换行；含 Authorization 头会提醒脱敏；二进制请求体用占位文本并提示）。

## GET 带请求体的限制

macOS 的系统网络栈（URLSession / CFNetwork）会在发出前直接拒绝**带请求体的 GET**（`NSURLErrorDomain -1103`，系统文案「资源大小超过了最大值」）；POST / PUT / PATCH / DELETE / OPTIONS / HEAD 带请求体不受影响。tRequest **不拦发送**，也不引额外网络库绕过去（网络层始终是 URLSession），只做两件事：

- 草稿是 GET 且有非空请求体时，请求编辑区顶部显示一条橙色提示（中英文跟随界面语言），带两个按钮：**改为 POST 并发送**（把方法切成 POST 并立刻重发，方法改动照常自动保存）和 **复制为 cURL**（把当前请求按当前环境解析后生成 `curl -X GET … -d '…'` 复制到剪贴板，可在终端里发 GET 带请求体）。
- 发送失败时，响应区和请求历史里的错误是说明这条限制、并给出同样两条出路的人话（`GETBodyLimit`，Runner / CLI 批量运行共用同一段文案）；其它网络错误照旧显示系统文案。

## 请求历史

每次发送（成功、HTTP 4xx/5xx、网络失败、请求准备失败）都会在项目的 `.trequest/history/history.json` 里记一条（取消不记；`.trequest/` 已 gitignore，不进 Git）。每条只存**发送那一刻的请求快照**（URL / 参数 / 请求头 / 请求体 / 认证引用）+ 结果摘要（状态码、耗时、大小、环境、错误信息）和最多 4,096 个字符的**响应文本预览**——不存完整响应体，历史文件不会随响应大小膨胀；最多保留最近 200 条，超出丢最旧。

菜单「**显示 → 显示历史…**」（⇧⌘H）打开独立的历史窗口：左侧按时间倒序列出 方法 / URL / 状态码 / 耗时 / 时间，顶部搜索框（⌘F）按方法、URL、状态码、环境过滤；右侧看请求快照和响应摘要。右键或按钮可以「**重新发送**」（用**当前环境**重新发一次快照，不改当前草稿，结果照常记一条新历史并显示在主窗口响应区）、「**载入到编辑器**」（把快照作为一个新请求加进当前集合，重名自动加编号，⌘Z 可撤销）、「删除此条」、「清空历史…」（先确认）。

## 环境与变量

请求里的 `{{变量名}}` 用当前环境的启用变量替换（URL / 参数 / 请求头 / 请求体）。环境在菜单「**环境 → 管理环境…**」里编辑，存项目的 `environments/<id>.json`（随 Git 走）；当前选哪个环境按项目记在 `.trequest/state.json`（不进 Git）。没定义的变量会在请求区顶部用一行小字提示、发送时原样保留；`{{cred:id}}` 由凭证仓库解析（见下）。

## 脚本与断言（M3）

请求编辑区新增「**脚本**」「**断言**」两个分段：脚本里写 JavaScript（前置 / 后置各一份），断言是声明式规则。两者和请求一起存进 `collections/<id>.json`（随 Git 走）；编辑和请求体一样 0.6 秒自动保存。发送时流程是：**前置脚本 → 解析 `{{变量}}` → 发请求 → 声明式断言 → 后置脚本**，结果显示在响应区的「**测试**」tab（断言 ✓/✗、实际 / 期望、脚本错误、脚本日志），状态行旁也会显示「断言 2/3 通过」或「脚本出错」。

**脚本可用 API**（每次执行新建隔离沙箱，没有文件 / 网络 / 进程；默认单脚本 2 秒超时）：

| 对象 | 可用接口 | 在哪用 |
|---|---|---|
| `request` | `method` / `url` / `headers` / `query` / `body` / `bodyEditable` 读写；`getHeader` / `setHeader` / `removeHeader` / `hasHeader`、`getQuery` / `setQuery` / `removeQuery` / `hasQuery` | 前置脚本 |
| `response` | `status` / `headers` / `getHeader(name)` / `body`（只读前 64 KB 前缀）/ `bodyTruncated` / `bodyByteCount` / `durationMs` | 后置脚本 |
| `env` | `get` / `set` / `unset` / `has` / `all` / `keys`（环境变量；`set` 只在本次请求生效，不写回环境文件） | 两者 |
| `context` | `get` / `set` / `unset` / `has` / `all` / `keys`（运行时上下文变量，`set` 的值会保留给下一个请求） | 两者 |
| `assert` | `status(code?)` / `isOk()` / `jsonPath(path, expected?)` / `responseTime(maxMs)` / `header(name, expected?)` / `bodyContains(text)` / `fail(msg)` | 后置脚本 |
| `console` | `log` / `info` / `warn` / `error`（进「测试」tab 的脚本日志） | 两者 |
| `credential` | `credential(id)` 按凭证 ID 取本机凭证仓库里的值（与 `{{cred:id}}` 同值） | 两者 |
| `require` | 只能加载内置模块：`crypto-js`（CryptoJS 子集：`SHA256` / `SHA1` / `SHA512` / `MD5`、`HmacSHA256` / `HmacSHA1` / `HmacSHA512`、`enc.Hex/Base64/Utf8`、`WordArray`）、`crypto`（Node 子集：`createHash` / `createHmac` / `randomUUID` / `randomBytes`）、`assert`、`url`（`parse` / `format` / `resolve` / `URL`）、`jsonpath`（`query`）、`querystring`（`parse` / `stringify`）；其它名字（`fs` / `child_process` / npm 包…）直接报错并列出可用模块 | 两者 |

- **内置模块**：`const CryptoJS = require('crypto-js'); CryptoJS.HmacSHA256(text, key).toString(CryptoJS.enc.Base64)`。沙箱仍没有文件 / 进程 / 网络能力；`require('fs')` 之类会抛错（消息里给出可用模块列表）。摘要 / HMAC 输入上限 4 MiB（超了报错，不截断）。`require('assert')` 抛出的断言失败在顶层算脚本错误，写在 `pm.test` 回调里则是该条测试失败。
- **变量优先级**：`{{变量}}` 解析时 **运行时上下文（context）> 环境变量**；`{{cred:<id>}}` 仍只走凭证仓库。
- **前置脚本出错**（语法 / 运行期 / 超时）→ **中止发送**，结果与「测试」tab 显示脚本错误与出错前的日志 / context；**后置脚本出错**不影响已拿到的响应，断言结果照样保留。
- **上下文变量（链式传递）**：后置脚本 `context.set("token", ...)` 的值会写进项目 `.trequest/state.json`（不进 Git，重启恢复），下一个请求的 `{{token}}` 和前置脚本 `context.get("token")` 都能用；环境菜单「**清空变量上下文**」或脚本 tab 底部的「清除上下文变量」可一键清空。

例子：

```js
// 前置脚本：按环境动态加请求头（env.set 的值本次请求里的 {{...}} 也能用）
env.set("traceId", "req-" + Math.random().toString(36).slice(2));
request.setHeader("X-Trace-Id", "{{traceId}}");
request.setHeader("Authorization", "Bearer " + context.get("token"));
```

```js
// 后置脚本：提取 token 存进上下文给下一个请求，并顺手断言
var data = JSON.parse(response.body);
context.set("token", data.token);
assert.status(200);
assert.jsonPath("$.data.user.id");
assert.responseTime(2000);
```

声明式断言的「断言」tab 里点「+ 添加断言」：可选 状态码等于 / 状态码在范围内 / 状态码为 2xx / JSONPath 存在 / JSONPath 等于 / 响应头存在 / 响应头等于 / 响应耗时小于阈值(ms) / 响应体包含文本，按行填参数、勾选启用；发送后按顺序执行并与脚本里的 `assert.*` 合并显示（声明式在前、脚本在后）。

## 凭证仓库

凭证真值只存在用户级加密仓库 `~/Library/Application Support/tRequest/vault/credentials.json`：Basic / Bearer / API Key（以及 OAuth2 的令牌与配置、自定义 HTTP 凭证）的 secret 用 AES-256-GCM 单独加密（nonce 每次随机，凭证 ID 作附加认证数据），主密钥 32 字节存系统钥匙串（service `io.github.gabinlin1990.trequest.vault`、account `master-key`）；项目 `credentials/refs.json` 只记 ID、名称、类型、注入位置这些元数据，**绝不含明文**，随 Git 走。

菜单「**环境 → 凭证管理…**」（⇧⌘K）打开凭证窗口新建 / 编辑 / 删除凭证（默认遮罩，可切「显示明文」）；请求编辑区「**认证**」tab 用「使用凭证」下拉引用本项目里的凭证（或「新建凭证…」「管理凭证…」）。发送时自动注入：Basic → `Authorization: Basic base64(用户名:密码)`、Bearer → `Authorization: Bearer <token>`、API Key → 自定义请求头（默认 `X-API-Key`）或 query 参数；**请求里手写了同名请求头 / 参数时以手写的为准**（不覆盖，准备结果里记一条提示）。凭证被删或本机没有时，请求照常发（不带认证头），请求区顶部提示「未解析凭证：id」。`{{cred:<id>}}` 也能用：Bearer → token、API Key → key、Basic → `base64(用户名:密码)`。同一凭证按 ID 查，改一处（改名 / 换 token）所有引用它的请求下次发送就生效。

另外两类凭证也在凭证窗口里：**OAuth2**（授权码 + PKCE，授权端点 / Token 端点 / Client ID / 可选 Client Secret / Scopes / Redirect URI，用系统 `ASWebAuthenticationSession` 走授权登录，令牌存在 vault 密文里，到期前 60 秒自动刷新，窗口里可「刷新 / 清除 / 测试获取」）和**自定义 HTTP**（向本机回环地址上的 token 端点发请求，超时 5 秒、响应上限 1 MB，按模板取 token 和过期时间）。单发 HTTP 请求收到 401 时，如果这次用到了 OAuth2 / 自定义 HTTP 凭证，会自动强制刷新令牌并重放一次（最多一次，不重跑前置脚本；批量运行 / SSE / WebSocket 不自动重试）。

## 在 Xcode 里运行（推荐）

需要 Xcode 16 或更新版本。仓库里没有 `.xcodeproj`，Xcode 直接认根目录的 `Package.swift`。

1. **打开工程**：在 Finder 里双击仓库根目录的 `Package.swift`；或者终端进到仓库目录后执行 `open -a Xcode .`。
2. **运行 app**：Xcode 顶部工具栏的 scheme 选 `TRequestApp`，按 **⌘R**。编译完主窗口就出来了，这就是正常的 tRequest 窗口（菜单栏叫 tRequest，bundle id 是 `io.github.gabinlin1990.trequest`）。
3. **跑测试**：scheme 选 `tRequest-Package`，按 **⌘U**。
4. **（可选）打包成可以双击的 `tRequest.app`**：终端执行 `bash scripts/build-app.sh`，产物在 `build/tRequest.app`（direct 变体）；要打 store 沙盒变体加 `--variant store`（产物 `build/tRequest-store.app`）。只有想把它拷到 `/Applications` 或发给别人时才需要，日常开发用第 2 步就够了。

如果终端里 `swift test` 报找不到 XCTest，或者 `xed` / `xcodebuild` 报 “requires Xcode”，说明系统默认用的还是 CommandLineTools，执行一次就好：

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

## 命令行

```bash
swift build                 # 编译
swift test                  # 跑单测
bash scripts/test.sh        # 编译 + 全部单测（提交前必跑）
bash scripts/lint.sh        # 静态检查（密钥 / 禁用写法 / 脚本语法 / workflow YAML）
bash scripts/build-app.sh   # 组装 build/tRequest.app（direct，本地 ad-hoc 签名、不开沙盒，开发用）
bash scripts/build-app.sh --variant store   # 组装 build/tRequest-store.app（store 沙盒变体，无更新器）
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md   # direct 发版打包：build/release/tRequest-<版本>.zip + appcast.json + install.sh（见 docs/RELEASE.md）
bash scripts/make-release.sh --variant store --notes-file docs/RELEASE_NOTES.md   # store 只本地打包：build/store-release/tRequest-<版本>-store.zip（不生成 appcast / 不发布）
bash scripts/bench.sh       # 性能基准：内存 / CPU / 响应时间（--headless 只跑无窗口部分）
bash scripts/release.sh --dry-run   # 一键发版预览（改版本号 / 归档说明 / 打包 / 推送，见 docs/RELEASE.md）
```

### 无界面自检（`--self-test`）

```bash
.build/debug/TRequestApp --self-test                  # 用临时目录，跑完自动清理
.build/debug/TRequestApp --self-test /path/to/dir     # 指定工作目录（保留产物）
build/tRequest.app/Contents/MacOS/tRequest --self-test
```

不弹窗、不激活 App、不联网（只连 127.0.0.1 的进程内本地 HTTP 服务）：建项目 → 检查 `project.json` / `.gitignore` / 目录结构 → 存集合与请求 → GET 200 / GET 404 / POST 带 body 各跑一遍，逐行打印 `PASS/FAIL` 和 `self-test: N/N passed`，全通过退出码 0，否则 1。

`scripts/test.sh` 会自动把 `DEVELOPER_DIR` 指到 `/Applications/Xcode.app/Contents/Developer`，所以上面的 `xcode-select` 不切也能跑；`swift build` 只要 CommandLineTools 就够。

### 批量运行（CLI：`tRequest run`）

给 CI / 脚本用的无界面批量运行器：直接复用批量运行窗口同一套 Core（`Runner.execute`、断言 / 脚本沙箱、`RunnerDataSource`、JUnit / JSON 报告），不进窗口、不建 `NSApplication`，除了目标请求（与凭证端点）不发起任何网络访问。

```bash
# 开发构建的二进制（打包后在 build/tRequest.app/Contents/MacOS/tRequest，可软链成 trequest）
.build/debug/TRequestApp run /path/to/project
.build/debug/TRequestApp run /path/to/project --env 预发 --concurrency 8
.build/debug/TRequestApp run /path/to/project --collection 冒烟 --request 登录,下单
.build/debug/TRequestApp run /path/to/project --data rows.csv --junit out/junit.xml --json out/report.json
.build/debug/TRequestApp run /path/to/project --timeout 5 --stop-on-first-failure --quiet
.build/debug/TRequestApp --version
.build/debug/TRequestApp run --help
```

| 选项 | 说明 |
|---|---|
| `--collection <名称或 id>` | 只运行指定集合（缺省：全部集合；集合树顺序） |
| `--request <名称或 id>` | 只运行指定请求；可重复，或用逗号分隔（缺省：不过滤） |
| `--env <名称或 id>` | 运行环境；缺省用 `.trequest/state.json` 里上次选中的环境，没有则无环境 |
| `--no-env` | 强制不使用环境（与 `--env` 互斥） |
| `--data <csv/json 路径>` | 数据驱动：CSV（首行表头）或 JSON 对象数组，每行跑一遍全部请求（上限 4 MB / 2000 行 / 64 列） |
| `--concurrency <N>` | 并发数，1–32，默认 4 |
| `--stop-on-first-failure` | 某一项失败后不再开始新的项（未开始的记为跳过） |
| `--timeout <秒>` | 单请求超时，默认 60 |
| `--junit <out.xml>` | 写出 JUnit XML 报告（父目录自动创建） |
| `--json <out.json>` | 写出 JSON 报告（`RunnerReport`，可 `RunnerJSONExporter.importReport` 读回） |
| `--quiet` | 不打印逐项结果，只打印最终汇总 |
| `--verbose` | 逐项结果 + 断言明细 / 错误详情 |
| `--no-color` | 关闭 ANSI 颜色（输出不是终端时默认无颜色） |
| `--help` / `-h` | 显示帮助（`tRequest --version` 显示版本） |

选项支持 `--flag value` 与 `--flag=value`；`--` 之后一律当作位置参数。结果与汇总打 stdout，错误打 stderr：

```
✓ 登录 (42 ms) [200]
✗ 下单 (18 ms) [500] — 状态码 500 不在成功范围 200–399
汇总
  总数 2 · 通过 1 · 失败 1 · 跳过 0 · 取消 0
  成功率 50.0%（通过 1 / 执行 2）
  耗时 平均 30 ms · p70 42 ms · p95 42 ms
  状态码分布 200×1 · 500×1
  错误分类 status×1
  最慢 2 项
    #1  登录    42 ms  [200]  ✓
    #2  下单    18 ms  [500]  ✗
```

| 退出码 | 含义 |
|---|---|
| `0` | 全部通过（没有失败 / 取消的项；只有跳过项也算通过） |
| `1` | 运行完成，但有失败或取消的项（含被 Ctrl-C / SIGTERM 取消） |
| `2` | 用法 / 环境错误：参数不对、不是 tRequest 项目、找不到集合 / 请求 / 环境、数据源无法解析 |
| `3` | 内部错误：项目打开失败（如 `project.json` 损坏）、报告写出失败 |

行为约定：

- **无状态**：命令行默认**不带 Cookie Jar**——不读也不写项目的 `.trequest/cookies.json`（想复用登录态请在请求里手写 `Cookie` 头或凭证）；除 `--junit` / `--json` 指定的文件外不写任何文件（响应临时文件放临时目录，结束即删）。
- **环境与上下文**：不传 `--env` 时按 `.trequest/state.json` 里上次选中的环境；初始上下文变量取同一份 state 里的运行时上下文（与图形界面恢复的一致）。
- **继承**：集合 / 分组级变量、默认请求头、默认认证按继承规则生效（与批量运行窗口一致）。
- **凭证**：从用户级凭证仓库读取（与图形界面同一份，`~/Library/Application Support/tRequest/vault/`，主密钥仍在钥匙串）；OAuth2 / 自定义 HTTP 凭证运行前先刷新令牌。
- **入口拦截**：进程启动时第一个参数是 `run` / `--version` / `--help` / `-h` / `help` / `version` 才走命令行；无参数（Finder / Xcode ⌘R）、Finder 的 `-psn_…`、`--self-test` 一律照旧（GUI / 无界面自检）。
- **沙盒**：direct 开发 / 发布包（`scripts/build-app.sh`、`make-release.sh --variant direct`，非沙盒）与 `.build/debug/TRequestApp` 可直接跑 CLI；store 变体（`--variant store`）是 App Sandbox 构建，命令行读写用户目录会受沙盒限制（CLI 随非沙盒的 direct 构建使用）。

## 更新器（AppUpdater）

应用内更新走自研更新器包 [AppUpdater](https://github.com/gabinlin1990/AppUpdater)（独立仓库，`AppUpdaterCore` 纯逻辑 + `AppUpdaterUI` AppKit 面板，Apache-2.0），不引入 Sparkle。

- **依赖方式**：`Package.swift` 用版本化 URL 依赖 `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", exact: "0.2.0")`，解析到哪个提交由根目录 `Package.resolved` 锁定（当前 `0.2.0` / `8e89002`，已入库）。clone 本仓库后直接 `swift build` / `swift test` 即可，不需要本地先放一份 AppUpdater。
- **同仓库其它依赖（都是同一作者、零第三方依赖、`Package.resolved` 锁定）**：
  - [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0`（`7cd2c62`）：进程守护（配置 / 判定 / 状态文件 / LaunchAgent 登记 / 同二进制 watchdog 循环）；AppUpdater `0.2.0` 也依赖它（更新替换前停守护）。
  - [AppHelper](https://github.com/gabinlin1990/AppHelper) `0.1.0`（`11ab680`）：`--settings-helper` 子进程的入口 / JSON Lines / 生命周期骨架。
- **本地同时改 AppUpdater**：不用改 `Package.swift`，在仓库根执行 `swift package edit AppUpdater --path ../AppUpdater` 切成本地路径编辑模式，改完 `swift package unedit AppUpdater` 还原；或临时把依赖改回 `.package(path: "../AppUpdater")`（提交前改回来）。
- **配置位置**：`Sources/TRequestApp/UpdateSupport.swift`。值必须和发版脚本一致：签名域标签 `tRequest-appcast-v1`（`scripts/make-release.sh` 的 `APPCAST_SIGNING_TAG`）、Ed25519 公钥（`scripts/appcast-public-key.txt`）、GitHub 源 `gabinlin1990/tRequest`（`scripts/release.conf` 的 `REPO`；Gitee 暂时留空不启用）、签名 Team `47P7D42GZW`。`Tests/TRequestAppTests/UpdaterConfigTests.swift` 会对照这些脚本文件校验。
- **入口**：
  - 菜单「tRequest → 检查更新…」（应用菜单里「关于 tRequest」下面）：调 `AppUpdaterSupport.shared.checkForUpdates()`；检查中 HUD、发现新版本 / 更新说明面板、下载进度面板、安装与重启都由 AppUpdaterUI 提供，tRequest 自己不画更新窗口。
  - **启动时默认不自动检查**（启动路径不联网：拉取会让进程首次初始化 CFNetwork，实测冷启多 ~30 MB，见 `docs/MEMORY.md` §5.3）；用户在设置里打开「自动检查更新」后才会在启动 1.5 秒后调 `autoCheckIfDue()`（24 小时内最多自动检查一次；没新版 / 失败静默）。首次运行会把「不自动检查」写进偏好快照（`tRequest.update.preferences.v1` 的 `autoRemindersDisabled`）。
  - 设置（⌘,）→「更新」：「自动检查更新」开关（**默认关**；打开后下次启动生效，关掉后不再自动检查、手动检查始终可用）、当前版本、检查更新按钮。偏好存在 `UserDefaults` 的 `tRequest.update.preferences.v1`，上次检查时间 `tRequest.update.lastCheckedAt`（都由 AppUpdater 的 `UpdatePreferencesStore` / 配置前缀 `tRequest.update` 管理）。
- **依赖调试（仅 DEBUG 构建）**：`-TREQUESTAppcastURL http://127.0.0.1:.../appcast.json` 指到本机假更新源（只认回环地址）；本地 ad-hoc 构建（`build-app.sh`）在 DEBUG 下允许安装同样 ad-hoc 的新包。Release 构建保持 fail-closed。
- **仅 direct 变体**：store 变体（`-D TREQUEST_STORE`）把 `UpdateSupport.swift` 与菜单 / 设置 / 启动自动检查都编译期裁掉，不带更新入口、不检查更新（见 `docs/DISTRIBUTION.md`）。
- `Config/Info.plist` 不需要 `SUFeedURL`（更新参数都在代码里）。发版签名 / appcast / 上传见 `docs/RELEASE.md`。

## 进程守护（direct 变体）

**设置窗口跑在独立进程**（菜单「设置… ⌘,」按需拉起 `--settings-helper` 子进程，关闭即退出）：主进程不持有设置窗口，关窗后内存随进程归还；设置仍存在本机偏好里，改语言等即时生效（`docs/SETTINGS-HELPER.md`）。

direct 版**默认开启**「主进程异常退出后自动重新打开」（设置 →「进程守护」可关）：崩溃或被强制退出（含 `kill -9`）后，由系统 `launchd`（`SMAppService.agent`）登记的轻量守护（同二进制 watchdog 模式，不初始化界面）自动冷启动主进程；**正常退出（⌘Q）、更新替换、关机 / 注销不会拉起**。60 秒内异常退出 3 次会暂停自动恢复（下次手动启动清零）；**重新打开只是普通冷启动**，不恢复未完成的请求 / 草稿 / 连接。store 变体不含守护、没有这个设置项。机制、文件位置、关闭与卸载见 [`docs/WATCHDOG.md`](docs/WATCHDOG.md)。

## 开源与许可证

tRequest 以 [Apache License 2.0](LICENSE) 开源，核心功能全部开源免费；后续增值功能（批量并发测试、Runner 数据驱动、报告导出、凭证审计等）的商业化边界见 `docs/PRD.md` 第四节。

### 致谢

- 应用内更新、进程守护、设置 helper 分别使用独立开源项目 [AppUpdater](https://github.com/gabinlin1990/AppUpdater)、[AppWatchdog](https://github.com/gabinlin1990/AppWatchdog)、[AppHelper](https://github.com/gabinlin1990/AppHelper)（均 Apache-2.0，同一作者）；除此之外不依赖任何第三方运行时库，网络、脚本、加密、Git 都走系统自带框架与 `/usr/bin/git`。
- App 图标由仓库里的 `scripts/make-icon.swift` 用 CoreGraphics 离屏绘制生成（`swift scripts/make-icon.swift` 可重新生成 `Config/AppIcon.icns`）。

[Apache License 2.0](LICENSE) © 2026 gabinlin1990
