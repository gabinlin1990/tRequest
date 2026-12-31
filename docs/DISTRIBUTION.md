# 分发与双变体（direct / store）

> 返回 [README](../README.md) · 相关：[发布与更新](RELEASE.md) · [架构](ARCHITECTURE.md) · [公证评估](NOTARIZATION.md) · [CI](CI.md)

tRequest 用**一份代码、一个可执行目标**产出两个分发变体（照 tShot 的双变体做法）：靠 Swift 编译条件
`TREQUEST_STORE` + 两套 entitlements 区分，**共用同一个 bundle id**（`io.github.gabinlin1990.trequest`）
与 `Config/Info.plist` 里的同一份版本号。

| | **direct**（默认，非沙盒直发） | **store**（App Store 沙盒备选） |
|---|---|---|
| 编译条件 | 无（默认） | `-DTREQUEST_STORE`（`-Xswiftc -DTREQUEST_STORE`） |
| entitlements | `Config/tRequest.direct.entitlements`（空 dict，**无** `app-sandbox`） | `tRequest.entitlements`：`app-sandbox` + `network.client` + `files.user-selected.read-write` + `files.bookmarks.app-scope` |
| 自更新（AppUpdater） | 保留：菜单「tRequest → 检查更新…」、启动自动检查（默认关）、设置 →「更新」区 | **编译期整体裁剪**：`UpdateSupport.swift` 整文件在 `#if !TREQUEST_STORE` 里；菜单 / 启动自动检查 / 设置更新区 = `#if !TREQUEST_STORE`；store 二进制没有自有更新器符号与签名域 / 更新源字符串 |
| 进程守护（异常退出后自动恢复） | 保留：主进程崩溃 / `kill -9` 后由 `launchd`（`SMAppService.agent` + 同二进制 watchdog 模式）自动冷启动；bundle 内含 `Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist`；设置 →「进程守护」开关（默认开）。核心判定 / 登记 / 循环由公共包 [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0` 提供，tRequest 只留配置值与接线（`TRequestWatchdog.swift` / `TRequestWatchdogController.swift` / `TRequestWatchdogProbe.swift`）。详见 [`docs/WATCHDOG.md`](WATCHDOG.md) | **编译期整体裁剪**：`TRequestWatchdog*.swift` 三个文件都在 `#if !TREQUEST_STORE` 里（包 AppWatchdog 的模块元数据仍会被 SwiftPM 链接，与 AppUpdaterCore 同等待遇；包内无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字面量）；无 LaunchAgent plist、无 `TRequestWatchdog*` 符号 / 无守护字符串、设置里没有「进程守护」分区 |
| 网络 | 非沙盒不限制（请求照常） | 保留 `network.client`（API 客户端核心功能）+ 用户选择文件 / 书签权限 |
| 数据 / 偏好位置 | 真实用户目录：`~/Library/Preferences/io.github.gabinlin1990.trequest.plist`、`~/Library/Application Support/tRequest/vault/` | App Sandbox 容器：`~/Library/Containers/io.github.gabinlin1990.trequest/Data/...` |
| 本地开发构建 | `bash scripts/build-app.sh --variant direct`（默认）→ `build/tRequest.app` | `bash scripts/build-app.sh --variant store` → `build/tRequest-store.app` |
| 发布打包 | `bash scripts/make-release.sh --variant direct`（默认）→ `build/release/tRequest-<版本>.zip` + `appcast.json` | `bash scripts/make-release.sh --variant store` → 只本地 `build/store-release/tRequest-<版本>-store.zip`（**不生成 appcast**） |
| 一键发版 | `bash scripts/release.sh`（GitHub / 可选 Gitee） | `bash scripts/release.sh --variant store`：强制跳过发布（`SKIP_PUBLISH=1`），只本地打包 / 提交 / 打 tag |
| 签名（release） | 自动挑本机 Apple Development + Hardened Runtime + 无 `get-task-allow`（可 `TREQUEST_SIGN_IDENTITY` / `TREQUEST_ADHOC=1`） | 同样自动挑 Apple Development（可 `TREQUEST_STORE_SIGN_IDENTITY` 覆盖成 Apple Distribution；`TREQUEST_ADHOC=1` 可本机调试） |

## 为什么共用同一个 bundle id

与 tShot 一致：两个变体只是同一款 App 的不同分发通道，共用 bundle id + 同一份 `Config/Info.plist` 版本号，
不维护第二套标识 / 偏好键。代价是**同机不能同时安装**两个变体（偏好 / 容器 / LaunchServices 会互相覆盖）。
偏好位置天然按沙盒分开：direct 写 `~/Library/Preferences/io.github.gabinlin1990.trequest.plist`，
store（以及以前的沙盒发布包）写容器里的 `Data/Library/Preferences/io.github.gabinlin1990.trequest.plist`。

## 变体判定机制（编译期，可靠方案）

- 源码里唯一判断点：`Sources/TRequestCore/App/AppVariant.swift` 的 `AppVariant.current` ——
  `#if TREQUEST_STORE` → `.store`，否则 `.direct`；`updaterEnabled(for:)` 仅 direct 为 true，
  `entitlementsPath` 给出对应 entitlements 文件。纯逻辑，Core 可单测。
- **SwiftPM 没有 Xcode 的 per-configuration `SWIFT_ACTIVE_COMPILATION_CONDITIONS`**，所以由打包脚本在命令行传
  `swift build -c release -Xswiftc -DTREQUEST_STORE`（`scripts/build-app.sh --variant store` /
  `scripts/make-release.sh --variant store`）；`swift build` / `swift test` / Xcode ⌘R 不带该条件 = direct（默认）。
- 打包脚本组装 `.app` 时另外把 `TRequestVariant` = `direct` / `store` 写进**产物**的 `Info.plist`（仅诊断 / 断言用，
  共享的 `Config/Info.plist` 不写死；内嵌进可执行文件的 `__info_plist` 仍是仓库那份，运行时判断不依赖它）。
- 包依赖仍留在 `Package.swift`（`AppUpdater 0.2.0`（依赖 `AppWatchdog 0.1.0`）/ `AppWatchdog 0.1.0` / `AppHelper 0.1.0`；
  store 构建时包目标仍会被 SwiftPM 链接、模块元数据留在二进制里，但 tRequest 自有代码不带调用入口；
  `make-release.sh --variant store` 断言二进制无 `AppUpdaterSupport` 符号、无 `tRequest-appcast-v1` /
  `gabinlin1990/tRequest/releases` 字符串、无 `TRequestWatchdog*` 符号、无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串。
  包自己的本地化文案 / 元数据符号可能仍在二进制里，属正常）。
  以后要从 store 包里彻底去掉包代码需要拆第二个 target（未做）。

## 构建 / 打包命令

```bash
# 本地开发（ad-hoc，单架构）
bash scripts/build-app.sh --variant direct      # → build/tRequest.app（无沙盒，更新器可用）
bash scripts/build-app.sh --variant store       # → build/tRequest-store.app（沙盒 + network.client，无更新器）

# 发布包（通用二进制 arm64 + x86_64，Apple Development 签名 + Hardened Runtime）
bash scripts/make-release.sh --variant direct --notes-file docs/RELEASE_NOTES.md
#   → build/release/tRequest.app、tRequest-<版本>.zip、appcast.json、install.sh（一行安装脚本，内嵌版本号与 zip sha256）
bash scripts/make-release.sh --variant store --notes-file docs/RELEASE_NOTES.md
#   → build/store-release/tRequest.app、tRequest-<版本>-store.zip（不生成 appcast / install.sh、不发布）
#   只本地调试签名可用 TREQUEST_ADHOC=1

# 一键发版（store 变体强制跳过发布）
bash scripts/release.sh --variant direct --dry-run
bash scripts/release.sh --variant store --dry-run
```

打包脚本里的变体断言（任何一条不满足即非 0 退出）：

- 两个变体共同：无 `com.apple.security.get-task-allow`、Hardened Runtime（flags 带 `runtime`）、
  `codesign --verify --deep --strict` 通过；非 ad-hoc 时校验 `TeamIdentifier=47P7D42GZW` + `Authority=Apple Development`。
- direct：entitlements **不得**含 `com.apple.security.app-sandbox`，也不得含沙盒专属的 `network.client`。
- direct：额外断言 `Config/io.github.gabinlin1990.trequest.watchdog.plist` 与 AppWatchdog 包 `render-watchdog-plist.sh`
  的渲染结果逐字节一致（防手改漂移）、bundle 内有 `Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist`
  （`Label` = `io.github.gabinlin1990.trequest.watchdog`、`BundleProgram` = `Contents/MacOS/tRequest`、`EnvironmentVariables`
  只有 `TREQUEST_WATCHDOG_AGENT = 1`、`RunAtLoad` / `KeepAlive` true、`ThrottleInterval` 10、`LimitLoadToSessionType` Aqua、
  `ProcessType` Background、无 `ProgramArguments`、`plutil -lint` 通过）、二进制里有 `TRequestWatchdog*` 符号与
  `Contents/Library/LaunchAgents/` 路径字面量（plist 在**签名之前**放进 bundle，否则封存后验签失败）。
- store：entitlements 必须含 `app-sandbox`、`network.client`、`files.user-selected.read-write`、
  `files.bookmarks.app-scope`；二进制无 `AppUpdaterSupport` 符号、无 `tRequest-appcast-v1` /
  `gabinlin1990/tRequest/releases` / `gitee.com/api/v5` 字符串；且**没有** `Contents/Library/LaunchAgents` 目录、
  二进制无 `TRequestWatchdog*` 符号（tRequest 自己的守护类型；包 AppWatchdog 的模块元数据会被链接但无字面量）、
  无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串（进程守护 direct-only，见 [`docs/WATCHDOG.md`](WATCHDOG.md)）。

## 用户安装（direct：一行脚本）

- direct 版的推荐安装方式是 Release 里的 `install.sh`（`make-release.sh --variant direct` 生成、随 zip / appcast 一起上传）：

  ```bash
  curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
  ```

  它下载 direct zip → 校验内嵌 sha256 → 校验 `TRequestVariant=direct` 与版本号 → 装到 `/Applications/tRequest.app`（无写权限回退 `~/Applications`）→ `xattr -dr com.apple.quarantine` → 打开。GitHub 下载失败且 `release.conf` 配了 `GITEE_REPO` 时回退 Gitee。详见 [INSTALL.md](INSTALL.md)。
- **store 变体不产 install.sh**（`make-release.sh --variant store` 不生成、`release.conf` 的 store `RELEASE_ASSETS` 不含它、`release.sh` 断言 store 不得上传它）；install.sh 也会拒装 `TRequestVariant != direct` 的包。store 分发走 App Store / Xcode，不经过这个脚本。
- 两个变体共用 bundle id，`install.sh` 装 direct 会替换 `/Applications/tRequest.app` 上的旧版（含旧沙盒包）；旧沙盒包第一次换 direct 可能仍要放行一次，之后不再被 quarantine 拦。覆盖顺序：先 `launchctl bootout` 卸载进程守护 agent（Label `io.github.gabinlin1990.trequest.watchdog`，失败/未登记不中断）→ 只对从该路径启动的旧进程发 `SIGTERM` → 清残留的守护 `running.json` 标记（兜底：只删 pid 匹配或 pid 已死的）→ 目标同卷暂存 + `mv` 原子替换（失败回滚）→ 清 quarantine → `open`（新 app 自己重新登记守护）。应用内自更新的「替换前停守护」由 AppUpdater（经独立包 AppWatchdog）负责，tRequest 不自己补丁、待 AppUpdater 新版本发布后升级依赖（见 `docs/WATCHDOG.md` §6.1）。

## 旧沙盒容器数据迁移（direct 首次启动）

老用户以前装的是沙盒发布包（数据在容器里），换到 direct 非沙盒版后偏好与凭证仓库位置都变了。
`TRequestLauncher.main()` 在 GUI 启动前（`#if !TREQUEST_STORE`）调用 `AppDataMigration.runIfNeeded()`，
纯逻辑在 `Sources/TRequestCore/App/AppDataMigrator.swift`：

- **偏好**：读 `~/Library/Containers/io.github.gabinlin1990.trequest/Data/Library/Preferences/io.github.gabinlin1990.trequest.plist`，
  把当前 `UserDefaults` 里**还不存在**的键原样搬进来（`appLanguage`、`recentProjects`、`onboardingSeen`、
  `cookieJarEnabled`、`editorFontSize`、`showLineNumbers`、`requestTimeoutSeconds`、`networkSettings.v1`、
  `tRequest.update.*` 等一视同仁）。已有新值**不覆盖**。
- **凭证仓库**：容器里的 `Data/Library/Application Support/tRequest/vault/` 目录树 → 真实
  `~/Library/Application Support/tRequest/vault/`；只补目标不存在的文件，不覆盖；不搬缓存 / 浏览器数据 / 其它目录。
  旧容器原样保留（只读迁移，不删用户旧数据）。
- **幂等**：完成后在当前偏好写 `appDataMigration.directFromSandbox.v1 = true`，之后启动直接跳过；
  旧容器不存在时也写标记并返回「无可迁移」。读旧偏好 / 复制失败时**只记日志不崩**，不写标记，下次启动重试
  （已经搬过去的部分不会重复）。
- **store 变体同样有设置窗 helper**：`--settings-helper` 子进程编在同一二进制里（不包 `#if !TREQUEST_STORE`），沙盒下 `Process` 拉自己允许、偏好写容器内同一域；设置窗里的「进程守护」「更新」两区在 store 编译期整块不在（`SettingsView.swift` / `SettingsWindowModel.swift`），`WatchdogEnvironment.agentKeyName` 在 store 为空串（`TREQUEST_WATCHDOG_AGENT` 字符串不进 store 二进制）。详见 `docs/SETTINGS-HELPER.md` §8。
- **测试**：`Tests/TRequestCoreTests/AppDataMigratorTests.swift`（临时目录模拟容器 + 注入 `UserDefaults` suite：
  偏好 / vault 迁移、已有值不覆盖、幂等、容器缺失、损坏 plist 失败重试、只搬 vault、嵌套目录）；
  `Tests/TRequestAppTests/AppVariantSupportTests.swift` 覆盖 `AppDataMigration` 接线与脚本 / entitlements / 源码裁剪一致性。

## store 变体（App Store）还没做的

- 没有真正上架：需要 App Store Connect 物料、Apple Distribution 签名 + provisioning profile、
  上传走 Xcode Organizer 或 Transporter（`make-release.sh --variant store` 只产本地 zip 供验证 / 手动上传）。
- 没有 App Store 收据 / 内购 / 付费墙（PRD 的商业化边界本来就放在发版稳定之后）。
- 没有把 AppUpdater 依赖从 store 构建里物理移除（仍链接，无调用入口）。
- store 变体未在真实沙盒账号环境里做完整手工验收（本地验证：`bash scripts/build-app.sh --variant store` 的包
  有 `app-sandbox` + `network.client`，数据用同一 bundle id 的容器；完整上架验收待 App Store Connect 就绪后做）。

## 校验清单（提交前）

- `bash scripts/test.sh`：`AppVariantSupportTests` 13 项 + `AppDataMigratorTests` 10 项 + `WatchdogSupportTests` 37 项 + `SettingsHelperTests` 63 项 + `UpdaterConfigTests` 9 项（加既有测试共 2303 项：Core 1563 + App 740，迁到 AppUpdater 0.2.0 / AppWatchdog 0.1.0 / AppHelper 0.1.0 后；原 Core `ProcessWatchdogTests` 19 项随内嵌实现删除）。
- `bash scripts/lint.sh` 0 失败 0 告警。
- CI `app-build` job 两个变体都构建：direct → `build/tRequest.app`（断言 `TRequestVariant=direct`、无 app-sandbox）；
  store → `build/tRequest-store.app`（断言 `TRequestVariant=store`、有 app-sandbox + network.client、无 `AppUpdaterSupport` 符号）。
- 本地想手工核对：

```bash
codesign -d --entitlements - build/tRequest-store.app 2>&1 | grep -E 'app-sandbox|network.client'
codesign -d --entitlements - build/tRequest.app 2>&1 | grep app-sandbox   # 应无命中
ls build/tRequest.app/Contents/Library/LaunchAgents   # direct 应有 watchdog plist；store 没有该目录
/usr/libexec/PlistBuddy -c 'Print :TRequestVariant' build/tRequest.app/Contents/Info.plist
```
