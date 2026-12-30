# Changelog

本项目遵循语义化版本（[SemVer](https://semver.org/lang/zh-CN/)）。日期为 Asia/Shanghai。
这里记开发者技术明细；面向用户的发版说明写在 `docs/RELEASE_NOTES.md`（GitHub Release 正文与 `appcast.json` 的出处）。

## [Unreleased]

### 新增（环境切换、变量解析与环境编辑器）

- **`TRequestCore/Variables/VariableResolver.swift`**：
  - 新增 `resolveDetailed(_:) -> VariableResolution`（替换文本 + `missingVariables` + `missingCredentials`，纯函数）与 `VariableDiagnostics` 收集器（`resolve` 时顺便攒未解析占位符，供 `RequestPreparer` 用）；`resolve(_:)` 行为不变（老测试全过）。
  - **`cred:` 命名的变量单独处理**：`{{cred:<id>}}` 绝不从普通变量上下文取（就算环境里手写了 key 叫 `cred:xxx` 也没用），只交给 `extraProvider`（M2 凭证仓库）；没 provider / provider 返回 nil 时原样保留并记为「未解析凭证」。
  - 边界定死：占位符两端空白裁掉（`{{ var }}`）；环境变量值为空 / 纯空白算「已定义」（替换成空串）；`enabled=false` 等于没定义；`{{}}` 仍按老规矩查 `context[""]`，查不到时不报未定义（没名字）；单遍替换（环境值里的 `{{cred:…}}` 不会被二次解析）；未定义变量原样保留。
- **`TRequestCore/Variables/RequestPreparer.swift`**（新）：`RequestPreparer.prepare` 把 `APIRequest` + 环境（+ 可选 `overrides` 覆盖变量，优先级最高；集合 / 项目 / 全局级以后从这里接）解析成 `RequestPreparation`（method / 最终 URL / 最终请求头 `[HeaderField]` / 请求体字节 / `unresolved: UnresolvedPlaceholders`）；`unresolved.hint` 给出一句话提示（如「未定义变量：userId、query；未解析凭证：sso」）。`diagnose` 只扫占位符、不编码 body、不读 multipart 文件，给界面实时提示用。未定义变量**不拦发送**，原样保留（与旧行为一致），同时上报给界面。
- **`HTTPClient`**：`buildURLRequest` 改为委托 `RequestPreparer`（行为不变）；`send(_:variables:timeout:)` 签名不变、内部走 `prepare`；新增 `send(_ preparation: RequestPreparation, timeout:)` 直接发已准备好的请求（App 用这条）。
- **环境存储**：`ProjectStore.delete(environmentID:)`（删 `environments/<id>.json`，不存在时静默）；新增本地状态 `ProjectStore.loadLocalState()/saveLocalState(_:)` 读写 `.trequest/state.json`（`ProjectLocalState.selectedEnvironmentID`，容忍缺字段 / 未知字段 / 坏值；`.trequest/` 已在 `.gitignore` 里，不进 Git）。
- **`TRequestCore/Models/EnvironmentEditing.swift`**（新）：环境列表纯逻辑——`uniqueName` / `makeEnvironment` / `addEnvironment` / `renameEnvironment`（重名自动加「 2」「 3」，空名忽略，id 与文件名不变）/ `removeEnvironment` / `sorted` / `restoredSelection`（存着的环境已被删 → 无环境，不乱选）。
- **App**：
  - `AppModel`：`selectedEnvironmentID` 切换后立即生效并写 `.trequest/state.json`；打开项目按本地状态恢复（没有记录 → 「无环境」）；新增 `addEnvironment / renameEnvironment / deleteEnvironment / setEnvironmentVariables`（结构操作立即写盘，变量表编辑 0.5s 防抖自动保存，`flushEnvironmentSaves` 在关窗 / 换项目前落盘；删掉当前环境回到「无环境」）；`send()` 用 `RequestPreparer.prepare(environment:)` + `HTTPClient.send(preparation)`；新增 `draftVariableHint`（实时诊断，给请求区提示条）。
  - `EnvironmentManagerView.swift`（新）：环境编辑窗口（菜单「环境 → 管理环境…」）——左侧环境列表（+ 新建 / 铅笔重命名（alert 输入，重名自动编号）/ 垃圾桶删除（先确认）/ 右键菜单、当前环境带 ✓、可「设为当前环境」），右侧复用 `KeyValueEditor` 编变量（key / value / 启用勾选 / 删除行 / + 添加）。⌘Z 在环境窗口里文本框优先，没有文本可撤销时不误撤主窗口集合操作。
  - `TRequestApp.swift`：菜单「环境」重做——「无环境」+ 动态环境列表（Toggle 打勾当前环境）+「管理环境…」。
  - `RequestEditorView.swift`：分段 tab 下方一行小字提示未定义变量 / 未解析凭证（不弹窗、不拦发送）。
  - `Package.swift`：`TRequestAppTests` 增加 `TRequestCore` 依赖（AppModel 环境行为测试要构造模型类型）。
- **测试**：`TRequestCoreTests` 105 → 153（变量解析诊断 13、`RequestPreparerTests` 18、`EnvironmentEditingTests` 6、`EnvironmentStoreTests` 10、HTTPClient `send(preparation)` 1）；`TRequestAppTests` 6 → 13（`EnvironmentAppModelTests` 7：选中环境持久化 / 恢复 / 已删回退、环境增删改落盘、变量 flush、草稿提示）。合计 111 → 166。
- **文档**：`docs/ARCHITECTURE.md` 新增 §9「变量与环境（M1 落地）」；README 补「环境与变量」一节。
- 验证：`bash scripts/test.sh` 166/166 绿；`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED（0 warning）。**未实机**（未启动任何 GUI）：菜单打勾外观、环境编辑窗、提示条、Picker 切换、debounce 落盘时机均只编译 + 逻辑单测通过。

### 变更（AppUpdater 改为 GitHub URL 依赖）

- **`Package.swift`**：`.package(path: "../AppUpdater")` 换成 `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", from: "0.1.0")`，product 引用不变；别人 clone 后可直接解析编译，不再要求本地同级放 AppUpdater。新增并入库 `Package.resolved`（锁定 `AppUpdater` `0.1.0` / `a6d0a66`）。
- **文档**：README / AGENTS / `docs/ARCHITECTURE.md` / `docs/RELEASE.md` / `UpdateSupport.swift` 注释改为 URL 依赖表述，补本地同时改 AppUpdater 的做法（`swift package edit AppUpdater --path ../AppUpdater` / `unedit`）；发版清单里「换 URL 依赖」一项勾掉。

### 新增（接入 AppUpdater 更新器）

- **`Package.swift`**：`TRequestApp` 增加本地路径依赖 `.package(path: "../AppUpdater")`（`AppUpdaterCore` + `AppUpdaterUI`，单独仓库）；新增 `Tests/TRequestAppTests`（依赖 `TRequestApp` + `AppUpdaterCore`）。本地开发要求 AppUpdater 与 tRequest 同级，worktree 里需在上一级放软链接；正式发布前换 GitHub URL 依赖 / submodule（见 README 与 `docs/ARCHITECTURE.md`「AppUpdater 集成」）。
- **`Sources/TRequestApp/UpdateSupport.swift`**：更新器唯一接入点。配置：`appName = tRequest`、bundle id `io.github.gabinlin1990.trequest`、签名域 `tRequest-appcast-v1`、公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`（`scripts/appcast-public-key.txt`）、GitHub 源 `gabinlin1990/tRequest`（`.github(owner:repo:)`；Gitee 暂不启用）、Team `47P7D42GZW`、默认中文文案；DEBUG 下 `allowAdHocInstall = true` + 回环 appcast 覆盖（`-TREQUESTAppcastURL` / `-TREQUESTReleasesPageURL`），Release 保持 fail-closed（`allowAdHocInstall = false`、无覆盖）。启动后延迟 1.5s 调 `autoCheckIfDue()`（24h 内最多一次，失败静默）。
- **菜单 / 设置**：应用菜单「关于 tRequest」下加「检查更新…」（`AppUpdaterSupport.shared.checkForUpdates()`）；设置窗新增「更新」区：`UpdaterSettingsModel` 的「自动检查更新」开关（默认开，对应 AppUpdater 偏好 `tRequest.update.preferences.v1` 的 `autoRemindersDisabled` 反向）、当前版本、检查更新按钮。更新面板 / HUD / 进度窗全用 AppUpdaterUI，自身不画更新窗口。
- **测试**：`Tests/TRequestAppTests/UpdaterConfigTests.swift` 6 项（配置值、GitHub 源 URL、公钥与脚本一致且是合法 Ed25519 公钥、签名域与 `make-release.sh` 一致、仓库名 / GITEE_REPO 与 `release.conf` 一致、`autoCheckIsDue` / 偏好间隔）。
- **文档**：README / AGENTS / `docs/ARCHITECTURE.md` / `docs/RELEASE.md` 补「AppUpdater 集成」说明与发版前清单更新。
- 验证：`scripts/test.sh` 111/111 绿（105 + 6）；xcodebuild `TRequestApp` BUILD SUCCEEDED；`build-app.sh` / `make-release.sh` 产物自包含（AppUpdater 静态编进可执行文件，`otool -L` 只有系统库；release 通用二进制 x86_64+arm64）；生成的 `appcast.json` 用 AppUpdaterCore 的 `AppcastVerifier` 以 App 内配置的公钥 / 签名域验签通过。

### 新增（签名 / 打包 / 发版管线，照 tShot）

- **`tRequest.entitlements`**（仓库根）：只给需要的三项 + 书签——`com.apple.security.app-sandbox`、`com.apple.security.network.client`、`com.apple.security.files.user-selected.read-write`、`com.apple.security.files.bookmarks.app-scope`（记用户授权过的项目文件夹）。不含麦克风 / 摄像头 / 下载目录等 tRequest 用不到的权限。
- **`scripts/build-app.sh`（开发用）改进**：默认工具链是 CommandLineTools 时自动优先用 `/Applications/Xcode.app/Contents/Developer`（CLT 的 swift 编 `Sources/TRequestApp/SidebarView.swift` 会误报 “cannot assign to property: 'self' is immutable” 与类型检查超时，Xcode 工具链正常）；仍产出 `build/tRequest.app`（**ad-hoc 签名、不开沙盒**，方便用 `TREQUEST_PROJECT_PATH` 指任意目录调试），并校验签名为 adhoc、不带沙盒 / get-task-allow entitlements。
- **`scripts/make-release.sh`**（SwiftPM 版，对照 tShot 的 xcodebuild 版改写）：
  - 版本号：`RELEASE_VERSION` 环境变量优先，否则读 `Config/Info.plist` 的 `CFBundleShortVersionString`；
  - 构建：Xcode 工具链 `swift build -c release --arch arm64 --arch x86_64` 出通用二进制（实测可用；失败时退回本机单架构并警告）；
  - 组装 `build/release/tRequest.app`：`Contents/MacOS/tRequest`（SwiftPM 可执行文件叫 `TRequestApp`，装进 app 改名为 `tRequest`，与 Info.plist 的 `CFBundleExecutable` 一致）、`Info.plist`、`PkgInfo`、`Resources/AppIcon.icns`（`Config/AppIcon.icns` 存在才带）；
  - 签名：自动挑本机 `Apple Development` 身份（默认 Team `47P7D42GZW`，`TREQUEST_SIGN_IDENTITY` / `TREQUEST_DEVELOPMENT_TEAM` 可覆盖；`TREQUEST_ADHOC=1` 退回 ad-hoc），`--options runtime` + `--entitlements tRequest.entitlements`，先签主可执行文件再签 bundle（不用 `--deep`）；
  - 发版断言（在打 zip 之前）：`codesign --verify --deep --strict` 通过；entitlements 不含 `com.apple.security.get-task-allow`、含 app-sandbox / network.client / files.user-selected.read-write；flags 带 `runtime`；`TeamIdentifier=47P7D42GZW`、`Authority=Apple Development`；
  - 打包：`ditto -c -k --keepParent` → `build/release/tRequest-<版本>.zip` + `sha256`；`appcast.json` 字段与 tShot 相同（`version` / `minOS` / `zipURL` / `sha256` / `notes` / `zipMirrors`（配置了 `GITEE_REPO` 才有）/ `history`（从 `docs/RELEASE_NOTES.md` 的 `## [x.y.z]` 段生成）/ `signature`）；签名原文与 tShot 的 `UpdateFeed.signingPayload()` 同构，域分隔符换成 `tRequest-appcast-v1`；
  - 签名私钥 `~/.config/trequest/appcast-signing-key`（`TREQUEST_APPCAST_SIGNING_KEY` 可覆盖），签完用仓库里的公钥 `scripts/appcast-public-key.txt` 自检（`appcast-sign.swift verify`），验不过不产出 `appcast.json`。
- **`scripts/appcast-sign.swift`**：从 tShot 拷贝，新增 `verify <公钥 base64> <原文> <签名>` 子命令（签名自检用）。
- **`scripts/release.sh` + `scripts/release.conf`**：从 tShot 拷贝并泛化——版本号文件支持 plist（`VERSION_FORMAT=plist`：XML plist 做文本级替换，只改目标字段的值，`Config/Info.plist` 的注释 / 排版 / 字段顺序原样保留；读值用 `/usr/libexec/PlistBuddy`，二进制 plist 写走 `plistlib`；`json` 模式仍走原正则）；Gitee 令牌路径改配置项 `GITEE_TOKEN_FILE`；错误提示用配置里的 `$RELEASE_NOTES_FILE`；⚠️ 提醒词表去掉 tShot 专属 token。tRequest 配置：`REPO=gabinlin1990/tRequest`（仓库未建，待核对）、`GITEE_REPO=""`（先不镜像）、`VERSION_FILE=Config/Info.plist`、`TEST_CMD='bash scripts/test.sh'`。
- **新 Ed25519 密钥对**（tRequest 专用，不复用 tShot 的）：私钥 `~/.config/trequest/appcast-signing-key`（0600，不进仓库），公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`（记在 `scripts/appcast-public-key.txt` 与 `docs/RELEASE.md`）。
- **文档**：新增 `docs/RELEASE.md`、`docs/RELEASE_NOTES.md`、`CHANGELOG.md`；`docs/PRD.md` / `docs/ARCHITECTURE.md` / `AGENTS.md` 里“Developer ID 公证 + Sparkle”改为实际路线（Apple Development 签名 + Hardened Runtime、不公证；自研 appcast 更新器，不引入 Sparkle）。

验证：见 `docs/RELEASE.md`；`bash scripts/test.sh` 全绿；`scripts/build-app.sh` 在默认 CLT 下自动切 Xcode 工具链成功；`scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md` 产出 zip + appcast 并通过签名 / 验签断言；`scripts/release.sh --dry-run` 通过（未真发版、未 push）。
