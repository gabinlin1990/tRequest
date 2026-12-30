# 架构设计（v0.1 立项稿）

## 0. 工程形态

- **SwiftPM 包**（`Package.swift`），不维护 `.xcodeproj`：`swift build` / `swift test` 即可开发，`scripts/build-app.sh` 负责组装 `.app`、签名、公证。
- `swift build` 用 CommandLineTools 就能跑；`swift test` 需要 XCTest，只有完整 Xcode 提供，所以 `scripts/test.sh` 在找不到 XCTest 时会自动把 `DEVELOPER_DIR` 指到 `/Applications/Xcode.app/Contents/Developer`（不必改全局 `xcode-select`）。
- `Package.swift` 的 `TRequestApp` target 用 `-sectcreate __TEXT __info_plist`（`unsafeFlags`，路径取 `Context.packageDirectory` 的绝对路径）把 `Config/Info.plist` 嵌进可执行文件：Xcode 里选 scheme `TRequestApp` 按 ⌘R 跑出来的就是正常 app 窗口（菜单栏叫 tRequest、bundle id 生效），不必先打包 `.app`。`Config/Info.plist` 是唯一一份，`scripts/build-app.sh` 打包时也复制它。因为用了 `unsafeFlags`，`TRequestApp` 这个 target 不能被别的包当依赖引用（本项目不需要）。
- 语言模式：Swift 6 工具链、`swiftLanguageModes: [.v5]`（先不啃严格并发），最低 **macOS 14**。
- 零第三方运行时依赖（和 tShot 一致的做法）。JS 用系统 `JavaScriptCore`，加密用 `CryptoKit`，网络 `URLSession`，Git 走 `/usr/bin/git`。唯一例外是发版阶段引入 Sparkle（`binaryTarget`，只在 App 目标里）。
- 工程目录：

```
Sources/
  TRequestCore/          纯逻辑库，不 import AppKit/SwiftUI，全部可单测
    Models/              请求 / 集合 / 环境 / 凭证引用 / 用例 / 报告（Codable）
    Store/               ProjectStore：项目目录、project.json、.gitignore 模板、读写与迁移
    HTTP/                HTTPClient（URLSession）、body 编码器（json/form/multipart/binary）、重定向/代理/证书
    Variables/           {{var}} 插值、变量上下文（链式传递）
    Credentials/         凭证引用解析、内置 provider、自定义 HTTP 凭证提供者
    Scripting/           JavaScriptCore 沙箱 + 宿主桥（request/env/cred/assert）
    Runner/              批量并发执行器 + 统计（avg/p70/p95）+ 状态码分布
    OpenAPI/             OpenAPI 3.0/3.1 导入（容错 + 警告）、导出子集
    Git/                 GitClient：调用 /usr/bin/git，冲突只报告
    Report/              表格报告模型（阈值配色）
  TRequestApp/           SwiftUI 壳（macOS 14+），必要时 NSViewRepresentable 包 AppKit
Tests/
  TRequestCoreTests/     XCTest
scripts/                 test.sh / build-app.sh / release.sh
Config/Info.plist
docs/
```

UI 选 SwiftUI 的理由：表单/列表/导航这类界面用 SwiftUI 代码量最小、原生控件天然合规；性能敏感的编辑器（JSON 正文、响应体）用 `NSViewRepresentable` 包 `NSTextView`。tShot 用 AppKit 是因为满是自绘窗口，这里不是同类问题。

## 1. 项目目录模型（Git 为单元）

一个项目 = 一个本地文件夹，默认就是 git 仓库根：

```
my-project/
  project.json             # { schemaVersion, id, name }
  collections/             # 集合（树形 Request/Group），一个集合一个 JSON 文件 —— 可合并友好
    <collection-id>.json
  environments/            # 环境定义（变量可写 {{cred:xxx}} 引用）
    <env-id>.json
  credentials/
    refs.json              # 凭证引用 ID → 获取规则（basic/apiKey/bearer/oauth2/customHTTP），无明文
  suites/                  # 断言套件 / 批量用例配置
    <suite-id>.json
  .gitignore               # 自动生成，随项目提交
  .trequest/               # 本地非提交内容（已 gitignore）
    cache/                 # 响应缓存、大返回体
    history/               # 请求历史
    certs/                 # 项目级客户端证书（禁止提交）
```

自动生成的 `.gitignore`：

```
.trequest/
*.tresponse
.DS_Store
```

规则：**明文凭证永远不进项目目录**。`credentials/refs.json` 只有 ID、类型、获取规则、字段名等元数据。

## 2. 凭证仓库（不在项目里）

- 真值存用户级：`~/Library/Application Support/tRequest/vault/` 下存密文（AES-256-GCM），主密钥放 **Keychain**（`kSecClassGenericPassword`，service `io.trequest.vault`）。项目只引用 ID，所以同一个凭证跨项目共享，改一处全部生效。
- 覆盖：Basic / API Key / Bearer 直接存储；OAuth2 PKCE 走 `ASWebAuthenticationSession`（系统 WebView）；自定义 HTTP 提供者：向用户配置的 `127.0.0.1` 端点发请求，按 JSONPath 取 token 与过期时间，结果带回过期缓存。
- 沙箱脚本拿不到明文凭证明文：只能通过宿主的 `credential.get(id)` 拿到宿主注入过的请求头，且只能对当前请求使用。

## 3. 脚本沙箱

- `JavaScriptCore` 的 `JSContext`，只注入白名单桥接对象：`request`（method/url/headers/body 读写）、`env`（环境变量读写）、`context`（跨请求上下文）、`cred`（只给 ID 引用）、`assert.*`。
- 不暴露文件系统、`fetch`、`NSFileManager`、进程 API；每次运行新建 context，设置执行超时（JSC `terminateExecution`），单脚本限内存/步数。
- 前置脚本：改参数 / 头；后置脚本：`context.set` + `assert.*`。

## 4. HTTP 层

- `URLSession` + 自定义 `URLSessionDelegate`（证书校验、客户端证书、重定向策略），`URLSessionConfiguration` 承担超时与代理；上传/下载用 `URLSessionDownloadTask` / `uploadTask` 支持流式与进度；取消即 `task.cancel()`。
- 请求体编码器各自独立可测：raw(JSON/XML/text)、`application/x-www-form-urlencoded`、`multipart/form-data`（文件流式读）、binary。
- 响应体超过阈值不落内存大块，落 `.trequest/cache/`，界面拿引用。

## 5. 批量运行 & 报告

- 执行器：`TaskGroup` + 信号量限并发（默认 4，可配），只做集成测试定位（不追求压测吞吐）。
- 指标：总数/成功数/成功率/状态码分布/平均/p70/p95；阈值规则（响应时间、状态码）写进报告模型，表格单元格据此着色。

## 6. Git 集成

- 子进程调用 `/usr/bin/git`（`-C <project>`）。只做 status/diff/add/commit/pull/push/branch/checkout。
- 合并/拉取出现冲突：停下，列出冲突文件，交给用户处理，**不自动合并**。

## 7. 里程碑

- **M0 骨架**（已落地）：SwiftPM 工程 + 核心模型 + `ProjectStore` + `.gitignore` 模板 + GET/POST 发送 + 最小 SwiftUI 窗口，能跑能测。落地时的两点偏差：`.trequest/certs` 目录留到 M2 客户端证书一起建；M0 未注入鉴权头（`APIAuthRef` 只做存取）。
- **M1 请求工作台**：集合树、环境变量、`{{var}}` 插值、body 编码（form/multipart/binary）、取消/进度、历史。
- **M2 凭证仓库**：Keychain + 加密 vault、Basic/API Key/Bearer、凭证引用解析、鉴权头注入。
- **M3 脚本 + 断言**：JSC 沙箱、前置/后置、断言套件、上下文链式传递。
- **M4 OpenAPI**：3.0/3.1 导入（tags 分组、容错警告）、导出子集。
- **M5 批量运行 + 报告**：并发执行器、统计、表格报告（阈值配色）。
- **M6 Git 面板 + 分发**：Git 操作入口、OAuth2 PKCE、自定义 HTTP 凭证提供者、开发者 ID 公证 + Sparkle、许可门槛。

## 8. 明确不做

见 `docs/PRD.md` 第三节。
