# tRequest

本地优先的 macOS 原生 API 测试客户端。请求、凭证解析、脚本、断言全部在本机完成；项目就是一个 Git 仓库。

- 需求：`docs/PRD.md`
- 架构与项目目录模型：`docs/ARCHITECTURE.md`
- 开发须知（给 AI / 协作者）：`AGENTS.md`

## 命令

```bash
swift build                 # 编译
swift test                  # 跑单测
bash scripts/test.sh        # 类型检查 + 编译 + 单测（提交前必跑）
bash scripts/build-app.sh   # 组装 build/tRequest.app（本地 ad-hoc 签名）
```

`swift test` 需要 XCTest（只在完整 Xcode 里）；`scripts/test.sh` 会自动把 `DEVELOPER_DIR` 指到 Xcode，不用改全局 `xcode-select`。

## 在 Xcode 里开发

仓库没有 `.xcodeproj`，用 Xcode 直接打开 `Package.swift` 即可（Finder 双击 `Package.swift`，或 `open -a Xcode .`）：

- scheme 选 `TRequestApp` 点 Run 跑的是未打包的可执行文件（没有 Info.plist / 图标，属正常）；要完整 `.app` 用 `bash scripts/build-app.sh` 后打开 `build/tRequest.app`。
- 单测用 scheme `tRequest-Package`（⌘U）。
- `xed` / `xcodebuild` 报 “requires Xcode” 是因为 `xcode-select` 还指着 CommandLineTools：改 `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`，或命令前加 `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。
