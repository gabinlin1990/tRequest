# tRequest

本地优先的 macOS 原生 API 测试客户端。请求、凭证解析、脚本、断言全部在本机完成；项目就是一个 Git 仓库。

- 需求：`docs/PRD.md`
- 架构与项目目录模型：`docs/ARCHITECTURE.md`
- 开发须知（给 AI / 协作者）：`AGENTS.md`
- 发布与更新（签名 / 打包 / appcast）：`docs/RELEASE.md`

## 在 Xcode 里运行（推荐）

需要 Xcode 16 或更新版本。仓库里没有 `.xcodeproj`，Xcode 直接认根目录的 `Package.swift`。

1. **打开工程**：在 Finder 里双击仓库根目录的 `Package.swift`；或者终端进到仓库目录后执行 `open -a Xcode .`。
2. **运行 app**：Xcode 顶部工具栏的 scheme 选 `TRequestApp`，按 **⌘R**。编译完主窗口就出来了，这就是正常的 tRequest 窗口（菜单栏叫 tRequest，bundle id 是 `io.github.gabinlin1990.trequest`）。
3. **跑测试**：scheme 选 `tRequest-Package`，按 **⌘U**。
4. **（可选）打包成可以双击的 `tRequest.app`**：终端执行 `bash scripts/build-app.sh`，产物在 `build/tRequest.app`。只有想把它拷到 `/Applications` 或发给别人时才需要，日常开发用第 2 步就够了。

如果终端里 `swift test` 报找不到 XCTest，或者 `xed` / `xcodebuild` 报 “requires Xcode”，说明系统默认用的还是 CommandLineTools，执行一次就好：

```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
```

## 命令行

```bash
swift build                 # 编译
swift test                  # 跑单测
bash scripts/test.sh        # 编译 + 全部单测（提交前必跑）
bash scripts/build-app.sh   # 组装 build/tRequest.app（本地 ad-hoc 签名、不开沙盒，开发用）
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

## 开源与许可证

tRequest 以 [Apache License 2.0](LICENSE) 开源，核心功能全部开源免费；后续增值功能（批量并发测试、Runner 数据驱动、报告导出、凭证审计等）的商业化边界见 `docs/PRD.md` 第四节。

[Apache License 2.0](LICENSE) © 2026 gabinlin1990
