# AGENTS.md

给 AI 编码助手的项目须知。先读这页再动手。

## 项目

tRequest：macOS 原生 API 测试客户端，本地优先。Swift 6 工具链（Swift 5 语言模式）、SwiftPM、SwiftUI 壳、macOS 14+。单人维护。需求见 `docs/PRD.md`，架构见 `docs/ARCHITECTURE.md`。

硬约束（不要违反）：

- **全部本地执行**：请求、凭证、脚本、断言都在本机；除用户显式发起的请求、用户配置的凭证端点、用户触发的更新检查 / 下载（自研 appcast，见 `docs/RELEASE.md`）外不发任何网络请求；不收集遥测。
- **零第三方运行时依赖**：网络 `URLSession`、脚本 `JavaScriptCore`、加密 `CryptoKit`、Git `/usr/bin/git`。更新用自研 appcast 更新器（Ed25519 验签 + zip SHA-256，无第三方框架），不引入 Sparkle。
- **凭证明文不进项目目录、不进 Git**：项目里只有凭证引用 ID 与获取规则，真值在用户级加密 vault（Keychain 主密钥）。
- **自动生成的 `.gitignore` 必须排除** `.trequest/`（响应缓存、历史、临时数据、证书）。
- **脚本沙箱**：只暴露白名单桥接对象，不给文件系统 / 进程 / 网络原语。
- 边界：不做 RPA、不做压测、不做云同步、不做跨平台、不自动合并 Git 冲突。

## 常用命令

```bash
swift build
swift test
bash scripts/test.sh            # 必跑：类型检查 + 编译 + 单测
bash scripts/build-app.sh       # 本地开发打包：build/tRequest.app（ad-hoc、不开沙盒）
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md  # 发版打包：build/release/tRequest-<版本>.zip + appcast.json（Apple Development 签名，断言无 get-task-allow + Hardened Runtime）
bash scripts/release.sh --dry-run   # 一键发版预览（不改文件不联网）；真发版 bash scripts/release.sh（会 push + 建 GitHub Release）
.build/debug/TRequestApp --self-test [目录]   # 无界面自检（不弹窗、只连 127.0.0.1，退出码 0/1）
```

Xcode 里开发：双击 `Package.swift` 打开 → scheme 选 `TRequestApp` ⌘R 直接跑出 app 窗口（Info.plist 已通过 `Package.swift` 的 linkerSettings 嵌进可执行文件，见 `docs/ARCHITECTURE.md` §0）；单测选 scheme `tRequest-Package` ⌘U。

## 目录职责

```
Sources/TRequestCore/    纯逻辑库（无 AppKit/SwiftUI 依赖）：模型、项目存储、HTTP、变量、
                         凭证、脚本沙箱、批量执行、OpenAPI、Git、报告
Sources/TRequestApp/     SwiftUI 壳 / 窗口 / 菜单；UpdateSupport.swift = AppUpdater 更新器配置 / 入口
Tests/TRequestCoreTests/ XCTest（核心逻辑）
Tests/TRequestAppTests/  XCTest（更新器配置与发版脚本一致性校验）
scripts/                 test.sh / build-app.sh / make-release.sh / release.sh / release.conf / appcast-sign.swift
Config/Info.plist        版本号（CFBundleShortVersionString / CFBundleVersion）唯一出处；发布构建由 release.sh 改
Config/AppIcon.icns      可选：存在则打进 app 的 Resources
tRequest.entitlements    发布构建的 App Sandbox 权限（开发构建 build-app.sh 不用）
docs/                    PRD.md / ARCHITECTURE.md / …
```

新代码放哪：能单测的纯逻辑一律放 `TRequestCore`；界面状态与窗口放 `TRequestApp`。

## 约定

- 配置/项目文件全部 JSON + `Codable`，带 `schemaVersion`；读取时缺字段、未知字段、未知版本一律容忍回退，不崩。
- 注释和文档中文为主。
- 项目默认文件模板在 `TRequestCore/Store/ProjectTemplates.swift`，改 `.gitignore` 规则只改那一处。
- 任何新增能力都问一句：这会不会让明文凭证或大响应体进 Git？
- **更新器是独立仓库 https://github.com/gabinlin1990/AppUpdater**：`Package.swift` 用版本化 URL 依赖 `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", from: "0.1.0")`，版本由根目录 `Package.resolved` 锁定（已入库，别 gitignore）。本地要同时改 AppUpdater 时用 `swift package edit AppUpdater --path ../AppUpdater`（改完 `unedit`），不要长期把 `Package.swift` 改回 path 依赖。更新器配置集中在 `Sources/TRequestApp/UpdateSupport.swift`（签名域标签 `tRequest-appcast-v1` / 公钥 / GitHub 源 / Team `47P7D42GZW`，必须与 `scripts/make-release.sh`、`scripts/appcast-public-key.txt`、`scripts/release.conf` 一致，`Tests/TRequestAppTests` 会校验）。更新面板 / 设置区用 AppUpdaterUI 自带的，不要在 tRequest 里另画更新窗口。

## 提交前

`bash scripts/test.sh` 必须绿。
