# 架构设计（v0.1 立项稿）

## 0. 工程形态

- **SwiftPM 包**（`Package.swift`），不维护 `.xcodeproj`：`swift build` / `swift test` 即可开发；`scripts/build-app.sh` 负责本地开发打包（默认 direct：`build/tRequest.app`，ad-hoc、不开沙盒；`--variant store` → `build/tRequest-store.app`，沙盒），`scripts/make-release.sh` 负责发版打包与签名（默认 direct：Apple Development + Hardened Runtime + `Config/tRequest.direct.entitlements`，不公证；`--variant store` 只本地打包、沙盒 + network.client、编译期去掉更新器）。双变体细节见 [DISTRIBUTION.md](DISTRIBUTION.md) 与 §18；发版流程见 `docs/RELEASE.md`。
- `swift build` 用 CommandLineTools 就能跑；`swift test` 需要 XCTest，只有完整 Xcode 提供，所以 `scripts/test.sh` 在找不到 XCTest 时会自动把 `DEVELOPER_DIR` 指到 `/Applications/Xcode.app/Contents/Developer`（不必改全局 `xcode-select`）。
- `Package.swift` 的 `TRequestApp` target 用 `-sectcreate __TEXT __info_plist`（`unsafeFlags`，路径取 `Context.packageDirectory` 的绝对路径）把 `Config/Info.plist` 嵌进可执行文件：Xcode 里选 scheme `TRequestApp` 按 ⌘R 跑出来的就是正常 app 窗口（菜单栏叫 tRequest、bundle id 生效），不必先打包 `.app`。`Config/Info.plist` 是唯一一份，`scripts/build-app.sh` 打包时也复制它。因为用了 `unsafeFlags`，`TRequestApp` 这个 target 不能被别的包当依赖引用（本项目不需要）。
- 语言模式：Swift 6 工具链、`swiftLanguageModes: [.v5]`（先不啃严格并发），最低 **macOS 14**。
- 零第三方运行时依赖（和 tShot 一致的做法）。JS 用系统 `JavaScriptCore`，加密用 `CryptoKit`，网络 `URLSession`，Git 走 `/usr/bin/git`。更新机制用自研 appcast 更新器（`appcast.json` + CryptoKit Ed25519 验签 + zip SHA-256），不引入 Sparkle，零第三方依赖仍然成立。
- **外部依赖（三个同作者公共包，均 Apache-2.0、零第三方依赖、版本由 `Package.resolved` 锁定）**：
  - **AppUpdater `0.2.0`**（`exact: "0.2.0"` / `8e89002`）：自更新器；依赖 AppWatchdog `0.1.0`（更新替换前自动 `launchctl bootout` + 清旧主进程 running 标记）。
  - **AppWatchdog `0.1.0`**（`from: "0.1.0"` / `7cd2c62`）：进程守护（配置 / 判定 / 状态文件 / LaunchAgent 登记 / 同二进制 watchdog 循环 / 更新替换维护 API）。
  - **AppHelper `0.1.0`**（`from: "0.1.0"` / `11ab680`）：同二进制子进程 helper 骨架（`HelperEndpoint` / JSON Lines / `HelperHost` / `HelperProcessClient` / `IdleExitScheduler`）。
  - 全部 `#if !TREQUEST_STORE` 裁剪自有调用；SwiftPM 在 store 构建里仍链接包目标（仅包模块元数据，无宿主调用入口 / 无宿主特定字符串）。
- **AppUpdater 集成**：更新逻辑与弹窗抽成独立仓库 https://github.com/gabinlin1990/AppUpdater（SwiftPM 包，产品 `AppUpdaterCore` 纯逻辑 + `AppUpdaterUI` AppKit 面板，Apache-2.0）。`Package.swift` 的 `TRequestApp` target 用版本化 URL 依赖 `.package(url: "https://github.com/gabinlin1990/AppUpdater.git", exact: "0.2.0")`，具体版本由根目录 `Package.resolved` 锁定（当前 `0.2.0` / `8e89002`）：
  - 别人 clone 本仓库后可直接 `swift build` / `swift test`，不需要本地先有 AppUpdater；升级更新器只需 `swift package update AppUpdater` 并提交新的 `Package.resolved`（更新后跑 `scripts/test.sh` 校验配置一致性）。
  - 本地同时改 AppUpdater：`swift package edit AppUpdater --path ../AppUpdater` 切本地路径编辑，改完 `swift package unedit AppUpdater` 还原（不长期改 `Package.swift`）。
  - tRequest 侧只动 `Sources/TRequestApp`：`UpdateSupport.swift` 放配置（appName `tRequest`、bundle id、签名域标签 `tRequest-appcast-v1`、Ed25519 公钥（`scripts/appcast-public-key.txt`）、GitHub 源 `gabinlin1990/tRequest`（Gitee 暂不启用）、Team `47P7D42GZW`）、懒加载的 `UpdaterController` 单例、**默认不自动检查**（首次运行写 `autoRemindersDisabled = true`；只有用户在设置里打开「自动检查更新」后 `scheduleAutoCheckAfterLaunch` 才在启动 1.5s 后调 `autoCheckIfDue()`，避免冷启首次联网拉起 CFNetwork ~30 MB）；应用菜单加「检查更新…」（`AppUpdaterSupport.shared.checkForUpdates()`）；设置窗「更新」区用 `UpdaterSettingsModel` 的标签 / 版本 / 手动检查入口，自动检查开关绑 `AppUpdaterSupport.isAutoCheckEnabled / setAutoCheckEnabled`（读写同一份偏好 `tRequest.update.preferences.v1`，默认关；上次检查 `tRequest.update.lastCheckedAt`）；`AppDelegate` 启动时调 `scheduleAutoCheckAfterLaunch()`（默认直接返回、不排自动检查）。DEBUG 构建额外允许 ad-hoc 安装与回环 appcast 覆盖（`-TREQUESTAppcastURL` / `-TREQUESTReleasesPageURL`），Release 保持 fail-closed。
  - 更新器产物静态链接进可执行文件（`build-app.sh` / `make-release.sh` 的 app bundle 里没有额外 dylib，`otool -L` 只有系统框架）。
  - 配置与发版脚本一致性由 `Tests/TRequestAppTests/UpdaterConfigTests.swift` 校验（公钥、签名域标签、GitHub 仓库名、`isAutoCheckDue` 间隔）。
- **许可证**：Apache License 2.0（根目录 `LICENSE`，与 tShot 一致）。核心功能开源免费；增值功能（批量并发 / Runner 数据驱动 / 报告导出 / 凭证审计 / 高级 OAuth 辅助 / 批量凭证管理）的商业化边界见 PRD 第四节。现阶段不写 license 校验 / paywall，发版前再切。
- **应用配置（双变体）**：`Config/Info.plist` 固定包名 `tRequest`、bundle id `io.github.gabinlin1990.trequest`（两个变体共用、不变）、同一份版本号。`TRequestCore/App/AppVariant.swift` 用编译条件 `TREQUEST_STORE` 区分：**direct**（默认，非沙盒直发）entitlements 为 `Config/tRequest.direct.entitlements`（空 dict，无 app-sandbox），保留 AppUpdater 自更新，数据在真实用户目录（`TREQUEST_PROJECT_PATH` 可指任意目录调试）；**store**（App Store 备选，`-D TREQUEST_STORE`）entitlements 为 `tRequest.entitlements`：`com.apple.security.app-sandbox`、`com.apple.security.network.client`（发任意 HTTP(S) 请求）、`com.apple.security.files.user-selected.read-write`（用户选择文件/导出）、`com.apple.security.files.bookmarks.app-scope`（记住用户授权过的项目文件夹）；更新器入口编译期整体裁剪。网络服务端、下载目录、麦克风/摄像头等不需要的权限不开。旧沙盒版用户切到 direct 时由 `AppDataMigrator` 一次性迁移偏好与凭证 vault（§18）。
- **界面语言**：App 层界面文案已抽成 **zh-Hans + en 双语**（`Sources/TRequestApp/L10n.swift`：调用点即表的 `L10n.t("中文", "English")` + `AppModel.appLanguage` 设置；详见 §15 与 `docs/I18N.md`，术语表 / 新增文案规则都在那边）；设置窗「语言」可切「跟随系统 / 简体中文 / English」。先不做 9 语 catalog（以后照 tShot 的 `L10nCatalog` 加）。`CFBundleDevelopmentRegion` 为 `zh_CN`。
- **设置窗口独立进程（`--settings-helper`）**：全局规范「设置页面由独立进程维护、关闭后释放内存」。主设置窗口（⌘,）已从 SwiftUI `Settings` 场景搬进按需拉起的子进程（同一个二进制 + `--settings-helper` + `TREQUEST_SETTINGS_HELPER=1` + JSON Lines IPC）；主进程只留菜单入口与 IPC 转发，不创建 / 不持有设置窗；关窗 helper 退出、内存随进程归还；设置仍存 `UserDefaults`（单一事实源），helper 写完发 `settingsChanged` 让主进程应用（语言即时生效等）。细节见 §20 与 `docs/SETTINGS-HELPER.md`。
- 工程目录：

```
Sources/
  TRequestCore/          纯逻辑库，不 import AppKit/SwiftUI，全部可单测
    App/                 双变体与数据迁移：AppVariant（TREQUEST_STORE 编译条件 / entitlements 路径）、AppDataMigrator（direct 首次启动迁旧沙盒容器偏好 + vault）；进程守护纯逻辑已迁到公共包 AppWatchdog（见 Sources/TRequestApp/TRequestWatchdog*.swift）
    Models/              请求 / 集合 / 环境 / 凭证引用 / 用例 / 报告（Codable）
    Store/               ProjectStore：项目目录、project.json、.gitignore 模板、读写与迁移
    Versions/            本地版本历史：VersionHistoryStore（.trequest/versions/ 内容寻址 blob + 快照清单、合并 / GC / 恢复）、VersionLineDiff（零依赖 LCS 行级 diff）
    History/            请求历史：RequestHistoryEntry（请求快照 + 结果摘要 + 响应预览）、RequestHistoryStore（.trequest/history/history.json）
    Examples/           保存的响应示例：ResponseExample（文本快照模型）、ResponseExampleBuilder（从 HTTPResponse 构造 + 截断 / 敏感头剔除）、ResponseExampleManager（条数 / 总字节上限 + 增删改）
    HTTP/                HTTPClient（URLSession）、body 编码器（json/form/multipart/binary）、重定向/代理/证书
    SSE/                 SSE 客户端与解析器：SSEClient（URLSessionDataDelegate 流式）、SSEParser（WHATWG 增量解析 + 上限）、SSEEventBuffer（界面保留最近 N 条）
    Curl/                cURL 导入（CurlParser：shell 词法 + 选项解析 → APIRequest 草稿 + 警告/错误）与复制为 cURL（CurlGenerator：单引号转义、环境解析、multipart/form/binary）
    Variables/           {{var}} 插值、变量上下文（链式传递）
    Credentials/         凭证引用解析、内置 provider、自定义 HTTP 凭证提供者
    Scripting/           JavaScriptCore 沙箱 + 宿主桥（request/env/cred/assert）
    Runner/              批量并发执行器 + 统计（avg/p70/p95）+ 状态码分布
    OpenAPI/             OpenAPI 3.0/3.1 导入（容错 + 警告）、导出子集
    Postman/             Postman Collection v2.1 导入（文件夹→分组、请求、集合变量→环境、prerequest / test 脚本落到前置 / 后置脚本，pm.* 走兼容垫片）
    Insomnia/            Insomnia 导出（v3 / v4 / v5）导入（workspace→集合、request_group→分组、{{ _.var }}→{{var}}、environment.data→环境变量；纯 JS 与只 `require` 沙箱内置模块（白名单 6 个，`node:` 前缀剥掉再匹配）的脚本照搬 / `insomnia.*`、`module.exports`、`__dirname` / `__filename`、非白名单模块或动态 `require` 跳过（`InsomniaScriptAnalyzer` 最小 JS 词法静态扫描，注释 / 字符串 / 模板字符串 / 正则里的不算）；明文认证与疑似凭证变量值留空）
    CodeGen/             代码生成（cURL / Swift / Python / JavaScript 片段，纯逻辑）
    Git/                 GitClient：调用 /usr/bin/git，冲突只报告（Core 保留；App 面板 UI 已移除，见 §6）
    CLI/                 CLIArgumentParser / CLIRunner / CLIOutput（`trequest run` 参数解析、批量运行、汇总输出、退出码）
    Report/              表格报告模型（阈值配色）
  TRequestApp/           SwiftUI 壳（macOS 14+），必要时 NSViewRepresentable 包 AppKit
Tests/
  TRequestCoreTests/     XCTest（核心逻辑）
  TRequestAppTests/      XCTest（更新器配置与发版脚本一致性）
scripts/                 test.sh / build-app.sh / release.sh
Config/Info.plist
Config/io.github.gabinlin1990.trequest.watchdog.plist   direct 变体的进程守护 LaunchAgent（打包拷进 bundle 的 Contents/Library/LaunchAgents/）
docs/
```

UI 选 SwiftUI 的理由：表单/列表/导航这类界面用 SwiftUI 代码量最小、原生控件天然合规；性能敏感的编辑器（JSON 正文、响应体）用 `NSViewRepresentable` 包 `NSTextView`。tShot 用 AppKit 是因为满是自绘窗口，这里不是同类问题。

代码编辑器 / 只读代码查看器统一走组件 `TRequestApp/CodeTextEditor.swift`（`NSTextView` 包在 `NSScrollView` 里：等宽字体、行号尺、关智能替换、Tab 插空格、系统查找条 `usesFindBar`、系统语义色 JSON 高亮、自带撤销栈；`Components.swift` 的 `CodeEditor` 是它的 SwiftUI 便利包装，请求体与响应体共用）。JSON 的容错词法扫描、校验（行列）、保序 2 空格格式化 / 压缩在 `TRequestCore/JSON/`（自写扫描 + 递归下降，不走 `JSONSerialization`，键序 / 数字原文 / 转义逐字保留）；响应体分类（JSON / HTML / XML / 文本 / 图片 / 二进制）在 `ResponseBodyDisplay.swift`（只看 Content-Type + 前 4 KB，不解码整段、不解析 JSON）；文本显示片段在 `ResponseTextSlice.swift`（按 `limit × 4` 字节前缀解码、按 Character 截断）；Pretty 格式化只在用户切到 Pretty 时按需对该片段跑 `JSONTools.prettyJSON`（默认 Raw 不解析），显示文本同一时间只留一份（`AppModel.responseTextView`）。
  - 响应体文本区（Pretty / Raw / Text）走 `ResponseTextView.swift` 的 `RenderedResponseText`：按 `ResponseTextRenderPolicy`，**小文本（≤32,000 字符）**仍用只读 `NSTextView`（`CodeTextEditor`：字符级选中 / ⌘F / 行号尺 / 右键不变）；**大文本**不再交给 `NSTextView`，而是把显示文本（Raw/Text 前缀或 Pretty 结果，≤ `bodyPreviewLimit` 200,000 字符）UTF-8 落到响应缓存目录的显示文件（`display-<uuid>.txt`，0600），交给 `VirtualResponseTextView`（`NSTableView` 固定行高，只建可见行）按可见行从磁盘 `pread`：`VirtualTextSupport.swift` 的 `VirtualTextDocument` 只存行/列字节索引（`VirtualTextLayout`，64 KB 分块读建索引、UTF-8 按列宽把超长行折成 ≤120 列的显示行，CJK 按 2 列），`row(at:)` 每次只读那一行 ≤480 字节；**默认显示完整文本**（没有 32k 截断 /「显示全部」提示条）；行号在行 cell 内（续行留空）、JSON 高亮按可见行算；行级多选 + ⌘C / 右键「复制选中行 / 复制全部」（从显示文件读）。`AppModel.replaceResponseTextView` 是唯一改状态入口：换响应 / 清空 / 切树状时先删旧显示文件；视图不再用 `.id(...)` 重建（三种模式共用同一个 `RenderedResponseText` 身份，虚拟化 coordinator 原地换 `document` 释放旧索引 / fd），避免新旧两份视图并存（切模式峰值实测 ≈0，见 `docs/bench/REPORT-20261231-r3.md`）。

迁移与代码生成的 App 侧接线：文件菜单「导入 cURL…（⇧⌘I）/ 导入 OpenAPI…（⇧⌘O）/ 导入 Postman…（⇧⌘P）/ 导入 Insomnia…（仅菜单，无快捷键）/ 导出 OpenAPI…（⇧⌘E）」。纯规则在 `TRequestApp/ImportExportSupport.swift`（读文件 10 MB 上限、集合 / 环境重名去重、Postman 环境自动识别与 secret 留空、Insomnia 导出 → `ImportPlan`（`ImportPlanKind.insomnia`，`InsomniaImporter.parse` 的结果带 `warnings` / `errors`，复用同一个预览 sheet / 确认 / 撤销流程）、导出写盘、复制文案）；流程在 `TRequestApp/AppModel+ImportExport.swift`（NSOpenPanel / NSSavePanel、`Task.detached` 后台解析或导出、回主线程更新 `importPlan` / `exportSheet`）；`ContentView` 用 sheet 展示 `ImportPreviewSheet` / `OpenAPIExportSheet`。导入的集合走 `applyCollectionChange`（写盘 + 集合级撤销；`restore` 会删掉快照里没有的集合文件），Postman 环境 / 集合变量环境走 `store.save(environment:)`（不进撤销栈）。「复制为代码」在请求编辑区按钮菜单、侧栏右键子菜单、编辑菜单，按当前环境用 `CodeGenerator.generateDetailed(language:request:environment:)`。

欢迎页 / 首次引导 / 最近项目（全 App 层，不碰 Core）：纯逻辑在 `TRequestApp/WelcomeSupport.swift`——`RecentProject`（`path` / `name` / `lastOpenedAt`，`id = path`）+ `RecentProjectsStore`（UserDefaults 键 `recentProjects` 存 JSON；`record` 同路径去重置顶、新的在前、最多 5 条；`load` 坏数据回退空表；`isProjectDirectory(atPath:)` = 目录存在且有 `project.json`，不读内容）；`WelcomeSupport.recentsState`（可用 / 失效分组 `WelcomeRecentsState`，空 → 欢迎页不显示该节；文档链接 `https://github.com/gabinlin1990/tRequest#readme` 用户点击才 `NSWorkspace.open`）；`OnboardingPolicy`（`onboardingSeen` + `shouldPresentOnLaunch`）；`OnboardingContent.pages`（4 页文案，`L10n.t` 双语；快捷键与 `HelpView` 表一致）。`AppModel(preferences: UserDefaults = .standard)` 注入偏好：`@Published recentProjects`（init 读回）、`@Published onboardingPresented`、`presentOnboardingIfNeeded()`（启动只判断一次，未看过才弹；`--self-test` / CLI 在 `TRequestLauncher` 入口就退出、不建窗口）、`showOnboarding()`、`dismissOnboarding(markSeen:)`、`openRecentProject`（失效路径只提示、不新建项目）/ `removeRecentProject` / `clearRecentProjects`；`apply(store:)` 末尾 `recordRecentProject`。UI：`WelcomeView.swift`（无项目时的主区域：图标 / 标题 / 新建·打开项目 / 最近项目卡片 / 页脚「全部本机执行 · 无遥测 · 不上传」+ 快捷键·入门引导·打开文档）、`OnboardingView.swift`（`OnboardingSheet`，520×420，页码点 + 关闭 / 上一步 / 下一步 / 完成 + 末页新建·打开项目快捷入口）；`ContentView` 用 `.sheet(isPresented:)` 挂引导（交互关闭也走 `dismissOnboarding(markSeen: true)`）并在 `.onAppear` 调 `presentOnboardingIfNeeded()`；帮助菜单加「入门引导」与「最近项目」子菜单（`TRequestApp.swift`）。单测 `Tests/TRequestAppTests/WelcomeOnboardingTests.swift`（23 项）。

侧栏操作按钮 + 主窗口顶栏布局（`fix/ui-buttons-toolbar`，2026-12-31 用户反馈「太依赖快捷键」「缩小窗口发送按钮没了」「项目路径别挤在工具栏」）：纯逻辑在 `TRequestApp/SidebarActions.swift`（`SidebarItemKind` = project / collection / group / request；`SidebarRowAccessories`（plus：`button` / `menu` / nil，more：Bool）；`accessories(for:)` / `showsAccessories(kind:hovered:selected:)`（集合·分组标题常显、请求行 hover 或选中、项目区不放行尾按钮）/ `moreMenuActions(for:)`（四类对象各自的 ⋯ 菜单动作顺序）/ `showsDivider(before:in:)` / `title:shortcutHint:menuTitle`（双语；快捷键是菜单标题后的文字提示，真正快捷键注册在「文件」菜单）/ `SidebarActionTarget` = project / collection / group / request）和 `TRequestApp/WindowChromeSupport.swift`（`MainWindowLayout`：minWidth 900 × minHeight 560、默认 1100 × 720、侧栏列宽 220 / 260 / 360；`RequestToolbarLayout`：方法 88、URL min 96 / ideal 300 / max 560、发送·取消 84 固定、环境 150、chrome 估算 40 + 140 + 150 + 24；`budget(availableWidth:)` 把余量给 URL 并夹在 [96, 560]，发送宽恒为 84；`availableWidth(windowWidth:)` / `minimumWindowWidth` / `fitsAtMinimumWindowWidth()`（900 宽够放：可用 336 → URL 148）；`ProjectPathPresentation.abbreviated`（主目录 → `~`，`/Users/me2` 不误缩）/ `windowTitle` / `fullPath` / `representedURL`；`ProjectWindowAccessor`（NSViewRepresentable 只设 `window.representedURL`，标题栏代理图标））。界面：`SidebarProjectHeader.swift`（侧栏 `.safeAreaInset(edge: .top)`：项目名 + 路径缩略 `.truncationMode(.middle)` + `.help` 完整路径 + 可选中 + 「＋ 新建请求」borderless 按钮 + `⋯` 菜单 = 新建请求 ⌘N / 新建分组 ⌥⌘N / 新建集合 / 在 Finder 中显示项目 / 复制路径；项目区右键同一菜单；没打开项目不显示）；`SidebarView.swift`（集合标题常显 `+`（直接新建请求）+ `⋯`（`collectionHeaderMenu`，与右键同一份）；分组标题常显 `+`（菜单：新建请求 / 新建子分组）+ `⋯`（`groupHeaderMenu`，右键也复用）；请求行 hover 或选中显示 `⋯`（`@State hoveredItemID` + `.onHover`；隐藏时 opacity 0 + `allowsHitTesting(false)`），菜单 = `rowMenu`（与右键同一份、多选感知），动作顺序来自 `SidebarActions.moreMenuActions(for: .request)`；全部用 borderless Button / Menu，不用 `onTapGesture`，不抢 `List(selection:)` 原生选择；集合 / 分组标题的 `frameReader` 只包标题正文、不含右侧按钮，旁路指针不会把点按钮当成标题折叠）；`AppModel` 新增 `newRequest(inCollection:groupID:)` / `newGroup(inCollection:parentGroupID:)`（空分组 + Core `uniqueGroupName` 自动编号，建完设 `editingSidebarID` 直接行内改名）/ `newGroupFromSelectionOrFirstCollection()` / `newCollection(name:)` / `beginRenameItem(id:)` / `renameSelectedItem()` / `copyProjectPath()` / `performSidebarAction(_:target:)`（按钮、⋯、文件菜单共用；`.settings` / `.runCollection` 开窗口，`.copyAsCode` / `.moveToGroup` 由界面子菜单处理）；`SidebarView` `.onChange(of: model.editingSidebarID)` 补行内改名的初始文本；Core `CollectionGroupEditing` 新增 `appendGroup(_:toGroup:)` 并把 `uniqueGroupName(base:)` 公开。工具栏：`ContentView` 去掉 `.navigationSubtitle(projectURL.path)`，标题只留项目名 + `ProjectWindowAccessor` 代理图标，路径改在侧栏项目区；`RequestToolbar` 去掉 `.frame(minWidth: 460)`，方法 / 发送固定宽、URL `.layoutPriority(0)` 可压缩、发送 / 取消（连接 / 停止 + 进度圈）`.fixedSize()` + `.layoutPriority(1)`；`TRequestApp` 的 `WindowGroup` frame / defaultSize 引用 `MainWindowLayout`。文件菜单补「新建分组 ⌥⌘N / 新建集合 / 重命名」，`HelpView` 表同步（470 × 608）。单测 `Tests/TRequestAppTests/SidebarActionTests.swift` 30 项 + Core `CollectionGroupEditingTests` 3 项。
  - 侧栏删除集合 / 分组（`feat/graphql-tree-del`）：`SidebarAction` 加 `.deleteCollection` / `.deleteGroup`（集合、分组菜单最后一项，前有分隔线，菜单按钮 `role: .destructive`；标题「删除集合…」/「删除分组…」双语；`SidebarDeleteConfirmation` 工厂生成确认文案，写清名字 / 请求数 / 子分组数 / 可撤销 / 删除前存版本快照）。`AppModel.pendingSidebarDeletion` 状态机：`performSidebarAction(.deleteCollection / .deleteGroup)` → `requestSidebarDeletion(target)` 只挂确认不删；`SidebarView` `.alert(..., presenting: model.pendingSidebarDeletion)` 展示，取消 `cancelPendingSidebarDeletion()`、确认 `confirmPendingSidebarDeletion()` 才删。`deleteCollection(id:)`：抓「删除集合前」版本快照 → `applyCollectionChange(named: "删除集合")`（`applyCollectionChange` 现在会把被整个移除的集合文件用 `ProjectStore.delete(collectionID:)` 删掉，写盘失败不动磁盘）→ 进撤销栈（⌘Z `restore()` 按快照写回集合文件，⇧⌘Z 重做再删）→ 抓「删除集合」快照；被删集合的 `.trequest/files` blob 不立即删（`cleanupOrphanBinaryFiles` 清理），不碰 `.trequest/versions/`。`deleteGroup(id:inCollection:)`：抓「删除分组前」快照 → `applyCollectionChange(named: "删除分组")` 调 Core `CollectionGroupEditing.removeGroup(id:)`（递归摘除分组 / 嵌套子分组与其中请求，保存集合）→ 抓「删除分组」快照。`reconcileAfterRemoval` 清被删条目的 `collapsedCollectionIDs` / 失效 `editingSidebarID`，选区去掉被删请求（组外多选保留），主项被删取原位置最近幸存请求（没有 → nil + `resetDraft`）。测试：`Tests/TRequestAppTests/SidebarDeleteTests.swift` 17 项 + `CollectionGroupEditingTests` +4 + `ProjectStoreTests` +4。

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
    history/               # 请求历史（history.json，不进 Git；见 §10）
    files/                 # 大二进制请求体文件（<sha256>.bin；见下）
    versions/              # 本地版本历史（不进 Git；见 §6）
      blobs/<sha256>       #   内容寻址的原始文件字节（同一内容只存一份，0600 / 目录 0700）
      snapshots/<id>.json  #   快照清单（id = 13 位毫秒 + 8 位随机 hex；只引用 blob）
    certs/                 # 项目级客户端证书（禁止提交）
```

**大二进制请求体（P0-E）**：`RequestBody.binary(base64:)` 解码后 ≥ 16 KB 的请求体在 `ProjectStore.save(collection:)` 时外置到 `.trequest/files/<sha256>.bin`（0600、目录 0700、原子写、同 sha 复用），集合 JSON 只写引用 `{ "type": "binary", "binaryFile": "files/<sha256>.bin", "byteCount": N, "sha256": "…" }`（`RequestBody.binaryFile(path:byteCount:sha256:)`，`path` 相对 `.trequest/`）；< 16 KB 与旧项目内联 `base64` 继续支持。`listCollections()` 校验 sha256 后读回 `.binary(base64:)`（内存 API 不变）；文件缺失 / 路径非法 / sha256 不匹配 → 记 `store.warnings` 并保留引用，发送时 `BodyEncoder` 报 `binaryFileUnavailable` / `binaryFileCorrupted`。旧内联项目下次保存自动迁移成引用。删除 / 改小不立即删文件，`ProjectStore.cleanupOrphanBinaryFiles()` 回收未被任何集合引用的 `*.bin`。实现在 `TRequestCore/Store/BinaryBodyStorage.swift`。

自动生成的 `.gitignore`：

```
.trequest/
*.tresponse
.DS_Store
```

规则：**明文凭证永远不进项目目录**。`credentials/refs.json` 只有 ID、类型、获取规则、字段名等元数据。

## 2. 凭证仓库（不在项目里）——M2 第一版已落地

**基本模型**：凭证明文只在用户级 vault；项目 `credentials/refs.json` 只留引用元数据（`CredentialRef`：`id` / `name` / `kind` / `headerName` / `queryParamName`，**绝无明文**，随 Git 走）。两边用同一个字符串 ID 关联（`CredentialRef.id` = `StoredCredential.id` = `APIAuthRef.credentialRef(id)` = `{{cred:<id>}}`），所以同一个凭证跨项目共享，改一处（按 ID 查）所有引用自动生效。

**覆盖范围**：五种——**Basic**（用户名 + 密码）、**Bearer**（token）、**API Key**（key + 注入位置：请求头或 query 参数）、**OAuth2**（授权码 + PKCE）、**自定义 HTTP**（`127.0.0.1` 端点 + JSONPath 取 token / 过期时间）。后两种的配置与令牌整体加密存在 vault 密文载荷里（`CredentialSecret.oauth2(OAuth2StoredState)` / `.customHTTP(CustomHTTPStoredState)`），项目 `refs.json` 仍只留 id / name / kind；`save` 校验 kind 与 secret 匹配。

**OAuth2 授权码 + PKCE**（`Credentials/OAuth2Models.swift` / `OAuth2Client.swift` / `OAuth2LoopbackServer.swift` + App 侧 `OAuth2Authorizer.swift`）：
- `OAuth2Configuration`：`authorizationEndpoint` / `tokenEndpoint` / `clientID` / 可选 `clientSecret` / `redirectURI`（默认 **自定义 scheme** `trequest://oauth/callback`）/ `scopes` / `extraAuthParams` / `extraTokenParams` / `audience` / `resource` / `clientAuthentication`（`none` / `clientSecretPost` / `clientSecretBasic`；没填 secret 一律按公开客户端）；校验要求授权 / token 端点 http(s) + Client ID + redirect URI。
- PKCE（RFC 7636）：`code_verifier` 43–128 URL-safe 随机（`SecRandomCopyBytes`，32 字节 → 43 字符），`code_challenge = BASE64URL(SHA256(verifier))`，`code_challenge_method=S256`；`state` 同样随机 32 字节防 CSRF。
- **redirect 二选一**：① 默认（App 界面授权）自定义 scheme —— `ASWebAuthenticationSession`（`OAuth2Authorizer`，`prefersEphemeralWebBrowserSession=true`）打开授权 URL，`callbackURLScheme` 从 `redirectURI` 解析（默认 `trequest`），系统截获 `trequest://oauth/callback?code=&state=`；② loopback —— `OAuth2LoopbackServer` 只绑 `127.0.0.1` 随机端口，**流程：先 `start()` 拿到 `redirectURI = http://127.0.0.1:<port>/callback` → 构造授权 URL（`redirectURI:` 覆盖）→ 浏览器授权 → `waitForAuthorizationCode(timeout:)` 等一次回调**；只接受 `GET <path>`，校验 state、返回「登录完成，可关闭此窗口」HTML、state 不匹配 400 并失败、其他路径 404 继续等、超时 / 取消关闭监听。
- 换 token：POST `application/x-www-form-urlencoded`（`grant_type=authorization_code` + `code` + `redirect_uri` + `code_verifier`；`client_secret_post` 放表单 / `client_secret_basic` 用 Basic 头 / 公开客户端只带 `client_id`）；刷新 `grant_type=refresh_token`（响应没新 refresh_token 沿用旧的）。响应解析 `access_token` / `token_type`（默认 `Bearer`）/ `expires_in`（数字或数字串 → `expiresAt = now + 秒`）/ `refresh_token` / `scope`；错误只解析 `error` / `error_description`（截断 300 字），**错误文案不含 token / secret / 原始响应体**。
- **令牌刷新**：`CredentialTokenService`（actor）到期前 60 秒内（`CredentialTokenFreshness.defaultLeeway`）用 `refresh_token` 提前刷新；无 refresh_token 且过期 / 尚未授权 → 返回 nil（`CredentialCache` 记失败 → `AuthInjector` 注入时记未解析）；刷新成功写回 vault 密文。**并发 single-flight**：同一个凭证 id 的并发刷新共用一个 in-flight task，只发一次请求。
- **401 → 强制刷新 → 重放一次**（App 单发 HTTP 路径 `AppModel.startSend` 已接）：响应 401 时用 `CredentialAuthRetry.refreshCandidateIDs`（只看本次请求用到的凭证 id 里 kind 为 OAuth2 / 自定义 HTTP 的）决定是否重试 → 对候选 id `CredentialCache.forceRefresh` → 有任一刷新成功则**不重跑前置脚本**（沿用第一次 `ExecutionPreparation` 的 workingRequest / 变量表）重新 `RequestPreparer.prepare` 再发一次：最多一次（刷新后仍 401 就照常显示 401）；刷新失败 / 重新准备失败保留原 401；Basic / Bearer / API Key 不重试；历史只记最终一条。**不做**：SSE / WebSocket 与 Runner（批量）不自动重试（Runner 每项只尝试一次，保持批量结果可复现；需要的话可后续按同样决策加）。

**自定义 HTTP 凭证提供者**（`Credentials/CustomHTTPCredential.swift`）：
- `CustomHTTPCredentialConfig`：`endpoint`、`method`（GET/POST）、`headers`、`body`、`variables`（请求头 / 请求体里的 `{{变量}}`）、`tokenJSONPath`、可选 `expiresAtJSONPath` / `expiresInJSONPath`、`tokenType`（默认 `Bearer`；空 = 裸 token）、`headerName`（默认 `Authorization`）、`extraHeaderMappings`（JSONPath → 额外请求头）。
- **SSRF 限制**：`LoopbackEndpointPolicy` 只允许 `http` / `https` 且 host 恰为 `127.0.0.1` / `localhost` / `[::1]`（配置校验 + 构造请求双重校验），拒绝其他 host / IP / 非 http(s) scheme。
- `CustomHTTPCredentialFetcher`：超时 5 秒、响应体上限 1 MB、只接受 2xx、JSON 解析失败 / 缺 token / 非法过期字段都有明确错误且不泄漏响应体或 token；提取 token 与过期时间：`expiresAtJSONPath` 优先（Unix 秒，`> 1e11` 视为毫秒；字符串 ISO8601 或数字串），否则 `expiresInJSONPath`（秒数，`expiresAt = now + 秒`），都为空则永不过期；映射的额外请求头随 token 缓存。
- 缓存：`CredentialTokenService` 用缓存直到过期（提前 60 秒算过期）才重新抓取；`CredentialCache.refreshTokens(for:)` 在发送前把请求用到的凭证（`CredentialReferenceScanner`：`request.auth` + 所有 `{{cred:id}}`）刷新好 / 或标记未解析。
- 注入：OAuth2 → `Authorization: Bearer <access_token>`；自定义 HTTP → `<headerName ?? Authorization>: <tokenType> <token>` + 额外映射头（都遵守显式手写请求头优先；token 缺失 / 过期记未解析）。

**存储位置与文件格式**：`~/Library/Application Support/tRequest/vault/credentials.json`（`CredentialVault.directoryURL` 可注入，单测用临时目录）。`{ "schemaVersion": 1, "credentials": [ … ] }`，每条：

```json
{
  "id": "…", "name": "…", "kind": "basic|bearer|apiKey",
  "headerName": "X-API-Key", "queryParamName": "…", "updatedAt": "ISO8601",
  "nonce": "base64(12B)", "ciphertext": "base64", "tag": "base64(16B)"
}
```

- 元数据明文（列表不需要主密钥）；**secret 单独加密**：CryptoKit `AES.GCM`（AES-256-GCM），nonce 每次随机 12 字节，**凭证 `id` 作为附加认证数据（AAD）**（密文跨条目挪用会解密失败），密文载荷是 JSON `{ schemaVersion, kind, username?, password?, token?, key? }`。
- 明文只在内存里；不写日志、不进错误文案。原子写（同目录临时文件 + `replaceItemAt`）；目录 0700、文件 0600；文件原本损坏时先备份成 `credentials.json.bak` 再覆盖。
- 读取容错：文件缺失 → 空仓库（只读不建文件）；空 / 非 JSON → 空仓库 + 可读告警（单条读抛 `.corruptFile`）；缺字段 / 非对象条目 / 未知类型跳过并告警（未知类型条目写回时原样保留）；解密失败 → 跳过（`loadCredential` 抛 `.decryptionFailed(id)`）。

**主密钥**：`MasterKeyProviding` 接口（返回 32 字节）；真实实现 `KeychainMasterKeyProvider`——`kSecClassGenericPassword`，service `io.github.gabinlin1990.trequest.vault`、account `master-key`；`SecItemCopyMatching` 读，没有就 `SecRandomCopyBytes` 生成 32 字节 + `SecItemAdd`（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，不同步 iCloud 钥匙串）；并发首次创建撞 `errSecDuplicateItem` 时重读；读到后缓存在进程内存。`OSStatus` 映射成中文说明（授权失败 / 用户取消 / 不可访问 / 缺权限等）。**这一实现只编译验证过，真实钥匙串行为（是否弹授权框、沙箱下能否访问）待真机验证**；单测一律注入 `InMemoryMasterKeyProvider`。注意 App 开沙箱后 `Application Support` 会落到容器里（`~/Library/Containers/<bundle-id>/Data/Library/Application Support/tRequest/vault/`），发布前再确认路径。

**认证注入规则**（`TRequestCore/Credentials/AuthInjector.swift` + `RequestPreparer`）：在 URL / 请求头变量解析之后执行，比较的是解析后的最终名字。

- Basic → `Authorization: Basic base64(username:password)`（UTF-8）；
- Bearer → `Authorization: Bearer <token>`；
- API Key → `queryParamName` 非空加 query 参数 `name=<key>`，否则加请求头 `headerName ?? "X-API-Key"`: `<key>`；
- **冲突策略：显式优先**——请求里手写了同名请求头（不区分大小写）或同名 query 参数时不覆盖、不重复加，只在 `RequestPreparation.notes` 里记一句「…未注入（手写优先）」；
- 凭证不存在 / 解不开 → 记进 `unresolved.credentials`（原样不发认证头，不拦发送），界面提示「未解析凭证：id」；OAuth2 / 自定义 HTTP / kind 与 secret 错配同样记 unresolved + 提示；
- `{{cred:<id>}}` 占位符由 `CredentialPlaceholder` 解析成 `StoredCredential.secretValue`：Bearer → token；API Key → key；Basic → `base64(username:password)`（所以写 `Authorization: Basic {{cred:id}}` 正好可用）；缺失同样原样保留 + 记未解析凭证。

**App 侧**：`AppModel.saveCredential` 写 vault 后把元数据 upsert 进项目 `refs.json`；`deleteCredential` 删 vault 密文 + 移除 refs.json 引用（引用它的请求保留悬空 id，认证 tab 显示「凭证已删除」可改选）；发送（`startSend`）与草稿提示（`draftVariableHint`）都把 vault 当 `CredentialProviding` 传入。入口：菜单「环境 → 凭证管理…」⇧⌘K（独立窗口 `CredentialManagerView`，`CredentialManagerWindow`）+ 认证 tab「使用凭证」下拉 /「新建凭证…」/「管理凭证…」。

**沙箱脚本**（M3）：只能通过宿主注入的 `credential(id)` 回调拿到本机凭证仓库里该 id 的 `secretValue`（与 `{{cred:id}}` 同值；只在脚本运行期间按需读，不落盘、不进历史）；脚本日志只在界面「测试」tab 显示，同样不进历史。

## 3. 脚本沙箱（M3 已落地：沙箱 + 断言引擎 + 发送流程接线 + 编辑 UI）

- `JavaScriptCore` 的 `JSContext`，只注入白名单桥接对象：`request`（method/url/headers/query/body 读写，仅前置）、`response`（status/headers/body 前缀/durationMs，仅后置）、`env`（环境变量读写）、`context`（跨请求上下文）、`credential(id)`（宿主注入回调）、`assert.*`、`console.*`、`require`（仅内置模块白名单，见下）、`pm` / `postman`（Postman 兼容垫片，见下）。
- **内置模块与 `require` 白名单（0.4，`Sources/TRequestCore/Scripting/ScriptStdlib.swift`）**：预置 JS 里定义 `globalThis.require(name)`，只认 6 个模块（`node:` 前缀剥掉再匹配）：`crypto-js`（CryptoJS 子集：`MD5`/`SHA1`/`SHA256`/`SHA512`、`HmacMD5`/`HmacSHA1`/`HmacSHA256`/`HmacSHA512` 返回 WordArray：`.toString()` 默认 hex、`.toString(CryptoJS.enc.Base64)`；`enc.Hex/Base64/Utf8/Latin1.parse/stringify`；`lib.WordArray.create(bytes|words, sigBytes?)`/`.random(n)`；`algo.*.create()`/`algo.HMAC.create(hasher, key)`）、`crypto`（Node 子集：`createHash(alg).update(x[, enc]).digest('hex'|'base64'|无参→Uint8Array)`、`createHmac(alg, key)`、`randomUUID()`、`randomBytes(n)`）、`assert`（`assert/ok/equal/strictEqual/notEqual/notStrictEqual/deepEqual/deepStrictEqual/notDeepEqual/throws/ifError/fail`，失败抛 `AssertionError [ERR_ASSERTION]` Error——顶层算脚本错误，写在 `pm.test` 回调里则被 `pm.test` 捕获记该条测试失败）、`url`（`parse/format/resolve/new URL/URLSearchParams`，解析走 Foundation `URLComponents`/`URL`）、`jsonpath`（`query(obj, path)` 复用 `JSONPath.values`，无匹配返回 `[]`，非法路径 / 不支持语法抛错）、`querystring`（`parse/stringify/escape/unescape`，null 原型对象）。其它任何名字（`fs` / `child_process` / 包名 / 相对路径）一律抛出 `hostError`「沙箱不支持 require('x')：…只提供内置模块（crypto-js, crypto, assert, url, jsonpath, querystring）…」（带用户脚本行号，脚本中止）。模块对象全部在预置 JS 层现造（`Object.create(null)`，`assert` 本身是 JS 函数）、每个脚本执行内缓存、跨执行不共享；宿主运算只新增 9 个桥接操作：`crypto.digest` / `crypto.hmac` / `crypto.digestText` / `crypto.hmacText` / `crypto.randomBytes` / `crypto.randomUUID` / `url.parse` / `url.resolve` / `jsonpath.query`（参数 / 返回值是十六进制字符串或 JSON 文本，不暴露 Swift 对象；其中 `crypto.digestText` / `crypto.hmacText` 是 utf8 字符串直传通道：JS 侧不逐字节 `utf8Encode` + `hexEncode`，由原生侧 `ScriptStdlib.utf8Input` 转 UTF-8 字节并做同样的 4 MiB 上限检查，字节 / 其它编码输入仍走 hex 通道；`crypto-js` 与 `crypto` 共用同一套 CryptoKit / `Insecure.MD5` / `Insecure.SHA1` / `HMAC` 实现）。上限：摘要 / HMAC / 字节输入 4 MiB（`ScriptStdlib.maxCryptoInputBytes`，超了报错不截断）、`jsonpath.query` 输入 JSON 8 MiB、`randomBytes` 1 MiB；超时仍走 `JSContextGroupSetExecutionTimeLimit`（fail-closed），不新增线程 / 定时器，无文件 / 进程 / 网络 / 动态加载能力（见 `docs/SECURITY.md` 白名单表）。
- 不暴露文件系统、`fetch`、`NSFileManager`、进程 API；每次运行新建 `JSVirtualMachine` + `JSContext`（用完即弃、跨执行不共享状态），执行超时走系统 `JSContextGroupSetExecutionTimeLimit`（`dlsym` 私有符号，默认 2000 ms；`ScriptEngine.supportsExecutionTimeout` 暴露是否可用）；**fail-closed**：`ScriptLimits.requireTimeoutEnforcement`（默认 true）下符号不可用或设不上超时 → **拒绝执行脚本**（返回 runtime 错误），不再退化成无超时运行（`ScriptTimeoutEnforcer` 可注入，单测覆盖）。上限：脚本源码长度 `maxScriptCharacters`（默认 200_000）、响应体读取字节 `responseBodyByteLimit`（64 KB）、日志条数 `maxLogEntries`（200）/ 单条 `maxLogCharacters`（4000）/ 总长 `maxLogTotalCharacters`（20_000）。脚本 `request.setHeader` / `setHeaders` 与主路径共用 `HTTPHeaderValidation`（token 头名 + 无 CR/LF/控制字符）。
- 纯 Core 组件：`ScriptEngine`（运行前置 / 后置，`ScriptRequest` ↔ `APIRequest` 往返）、`AssertionModels`（`AssertionRule` / `AssertionOutcome` / `AssertionKind`）、`AssertionEngine`（`AssertionEvaluator` + `AssertionRunner`）、`JSONPath`、`RequestExecution`（发送流程编排，见下）。

**Postman `pm.*` 兼容垫片**（0.3 轮次，Core + 导入接线已落地；`Sources/TRequestCore/Scripting/PmShim.swift` 的预置 JS + `ScriptEngine` 接线；`PostmanImporter` 把 prerequest / test 脚本直接导入成 `preRequestScript` / `postResponseScript`）：在预置 JS 层定义 `pm`（`Object.create(null)`，无原型链）与 `postman`，所有读写都经现有 native 桥接操作转发，**不新增任何宿主能力**（没有文件 / 进程 / 网络 / 新宿主对象）。新增的内部桥接操作只有三个：`assert.record`（登记带自定义名字 / 原文的断言结果，名字 200 字符、消息 / 实际 / 期望 500 字符封顶，`kind` 缺省 `AssertionKind.unknown("pmTest")`）、`response.getStatusText`（标准 reason phrase 表，未知状态码返回空串）、`response.getHeaderByteCount`（`pm.response.size().header` 用）。

- 变量：`pm.environment.*` → `env.*`（环境变量，含 `envMutations`）；`pm.variables.get` → `context` 优先、找不到回退 `env`，`has` 同语义，`set` / `unset` 只写 `context`；`pm.globals.*` → `context`（与 `pm.variables` 同层）；`pm.collectionVariables.*` 读**集合级变量只读快照**（`RequestExecution` 从 `inheritance.collection.variableItems` 取启用项，经 `collection.get` / `collection.has` 桥接传入前置 + 后置脚本；没有集合上下文时 get → null、has → false）；`set` / `unset` 不支持（脚本改不了项目集合），no-op 并首次写记一条 warning 日志。
- `pm.request`（前置脚本始终有；后置脚本在拿到请求快照时有——`RequestExecution.complete` 传 `ScriptRequest(request)`，`PostResponseScriptInput.request` 默认 nil，此时没有 `pm.request`；全局 `request` 仍只在预置脚本前置阶段暴露）：`url.toString()` / `url.raw`、`method`（只读）；`headers.get/has/set/upsert/add/remove/toObject` → `request.*`（`set` / `upsert` / `add` 都走 `request.setHeader`，同名替换；非法头名 / 值报错走 `HTTPHeaderValidation`）；`body` → 可编辑（raw / 空）时返回 `{ raw, mode: "raw", toString() }`，form / multipart / binary 返回 null + warning。
- `pm.response`（仅后置脚本）：`code`、`status`（标准状态文本，如 200 → `OK`、404 → `Not Found`，未知码空串）、`responseTime`、`size().body`（总字节数）/ `.header`（响应头字节之和）/ `.total`、`headers.get/has/all`、`text()`（截断后的响应体前缀，沿用 `responseBodyByteLimit` 64 KB 上限）、`json()`（`JSON.parse(text())`；截断或非法 JSON 抛 JS 错误）；`to.have.status(code | 数字串 | 状态文本)`：满足不记任何断言，不满足记一条失败的 `status` 断言（`kind = .statusEquals`，不 throw、脚本继续；在 `pm.test` 回调里也不 throw，单独记失败）。
- 断言：`pm.test(name, fn)` 执行回调，正常返回记一条通过（`name = name`，`kind = .unknown("pmTest")`，消息「测试通过」），抛错（含 `pm.expect` 失败 / `pm.response.json()`）记一条失败（消息 = 错误文本），不中止脚本；`pm.expect(value)` 最小 Chai 子集：`equal` / `eq`、`eql`、`deep.equal`、`ok`、`true`、`false`、`include`（字符串 / 数组 / 对象子集）、`property(name[, value])`（自有属性）、`above` / `below`、`a` / `an`（`string` / `number` / `boolean` / `array` / `object` / `null` 等）、`not` 取反，链式词 `to` / `be` / `been` / `is` / `that` / `which` / `and` / `has` / `have` / `with` / `at` / `of` / `same` / `but` / `does` / `still` / `also` / `deep` 原样返回。失败语义：在 `pm.test` 回调里 throw（被 `pm.test` 捕获 → 该测试记失败，`actual` / `expected` 带过去）；在顶层不 throw，直接记一条失败的 `pm.expect` 断言（不中止脚本，对齐现有 `assert.*` 收集模型）。
- 不支持 / no-op：`postman.setNextRequest(name)` 记一条 warning 后忽略（Runner 顺序控制在宿主）；`pm.collectionVariables.set / unset` 见上（只读）；`pm.sendRequest` / `pm.cookies` / `pm.iterationData` / `pm.info` / `to.have.header` 等不在垫片内（访问为 undefined）。
- **Postman 导入**：`PostmanImporter.applyEvents` 把 `prerequest` → `request.preRequestScript`、`test` → `request.postResponseScript`（原文落地、会执行；CRLF → LF 规整），导入时给 warning 提示 pm.* 由垫片提供、未覆盖 API 见本节；集合级 / 分组级脚本仍只警告不导入。
- 安全：`pm` 及其子对象全部 `Object.create(null)`；`pm.variables.set("__proto__", …)` 之类的键只作为普通字符串进 Swift 侧变量表，JS 侧不通过 `__proto__` 赋值，不污染 `Object.prototype`；脚本仍拿不到 `__trequestNativeCall` 或任何宿主对象（`PmShimTests` 扫描 `pm` 对象图确认无 `[native code]` 函数、无 `nativeCall` 引用）。

**请求模型**（`APIRequest`，随 `collections/<id>.json` 进 Git）：`preRequestScript: String` / `postResponseScript: String`（空串默认）、`assertions: [AssertionRule]`（空数组默认）。解码容忍缺字段 / 类型不对 / 未知字段，`assertions` 逐条容错（坏条目跳过、未知 type 保留 `.unknown`）；为空时不写进 JSON，旧项目文件不变；`schemaVersion` 不变。

**执行编排**（`RequestExecution`，`TRequestCore/Scripting/RequestExecution.swift`）：
1. `prepare(_:environment:context:credentials:scriptCredentialProvider:limits:bodyStorageDirectory:projectDirectory:)`（同步、纯 Core，不发网络；App 在 `Task.detached` 里调它，不占主线程）：非空 `preRequestScript` → `ScriptEngine.runPreRequest`（入参 `ScriptRequest(request)`；出参 `applying(to:)` 回写 method/url/headers/query/body）→ 合并变量表（**context > 环境变量**；前置脚本 `env.set` 只并入本次执行，不写回项目环境文件；`{{cred:}}` 仍只走凭证 provider）→ `RequestPreparer.prepare`。`credentials` 传 `CredentialCache`（一次发送一个：脚本桥接 / `{{cred:id}}` / 认证注入共用，同一个 id 只解一次，发送完丢弃，N3）；`bodyStorageDirectory` 给项目 `.trequest/cache`（请求体不落系统临时目录）；`projectDirectory` 给项目根（`externalFilePaths` 只列项目外的文件）。
2. 发送：`HTTPClient.send(_ preparation:timeout:progress:)`（流式落盘 / 上传 / 取消 / 进度都沿用原路径）。
3. `complete(_:response:limits:)`：需要时（有后置脚本或启用中的声明式规则）构造**一份** `ScriptResponseSnapshot`（`ResponseBody.readPrefix` 只读前 `limits.responseBodyByteLimit` 字节，默认 64 KB）→ 声明式断言（`AssertionRunner`，规则顺序，停用的跳过）→ 后置脚本（`ScriptEngine.runPostResponse`，同一份快照）。合并顺序：前置 assert（通常无）→ 声明式 → 后置脚本 assert。没有后置脚本也没有启用的断言时**连响应体前缀都不读**（无脚本 / 断言时行为与 M1 发送完全一致）。
4. 一站式 `run(...)` = prepare →（前置中止则 `abortedResult`）→ `client.send` → complete。

**错误策略**：
- 前置脚本出错（语法 / 运行期 / 超时）→ **中止发送**，不抛错：结果 `aborted == true`、`response == nil`、`preRequestError` 带中文原因 / 行号 / 原始错误；出错前的日志、context 变更、断言保留（App 记一条失败历史，不发请求）。
- 请求准备失败（URL 非法 / 请求体编码失败）→ `prepare` 抛错（与 `RequestPreparer.prepare` 一致）。
- 后置脚本出错 → 响应照常返回，`postResponseError` 记录，出错前收集的日志 / 断言 / context 保留。
- 网络错误 / 取消 → `HTTPClient.send` 抛错（`run` 原样抛出）；防并发 / 状态处理由 App 负责。

**上下文变量（链式传递）**：`ExecutionResult.context` 是应用完所有 `context.set / unset` 后的上下文（`contextMutations` 是有序回放记录）；App 把它写进项目 `.trequest/state.json` 的 `ProjectLocalState.contextVariables`（与 `selectedEnvironmentID` 同一个本地状态文件，**不进 Git**，重启恢复），并提供「清空变量上下文」菜单 / 脚本 tab 按钮。`{{变量}}` 解析时 context 覆盖同名环境变量，所以上一请求后置脚本 `context.set("token", …)` 的值下一个请求的 `{{token}}` 与前置脚本 `context.get("token")` 都能用。前置脚本执行完就先落 context（后续发送失败 / 取消也保留）；后置脚本执行完再落最终 context。

**App 接线**（`TRequestApp`）：
- `AppModel`：草稿 `draftPreRequestScript` / `draftPostResponseScript` / `draftAssertions`（0.6s 自动保存进集合）→ `startSend` 拿一个**发送代次**（`sendGeneration`）+ 一个 `CredentialCache`，在 `Task.detached` 里跑 `RequestExecution.prepare`（后台：前置脚本 / 变量解析 / multipart 文件分片落盘都不占主线程；前置中止 / 准备失败按失败记历史）→ 回主线程校验代次 → 项目外文件确认（`externalFilePaths` 非空才弹，默认按钮「取消」；确认闭包 `confirmExternalFileAccess` 可注入）→ `HTTPClient.send`（进度回调带代次校验）→ 后台 `Task.detached` 跑 `complete`（读前缀 + JS 不卡主线程）→ 校验代次 → 发布 `executionResult`（断言 / 脚本错误 / 日志 / 上下文）。**所有**收尾分支（成功 / 失败 / 取消 / 准备失败）都先 `finishSendAttempt(generation)` 校验代次，过期代次什么都不改（取消后立刻重发、切请求、换项目，旧任务的迟到结果一律丢弃）；`isSending` 期间 `send()` 直接忽略（禁止并发发送）；`cancel()` 同步置 `isSending = false` + `responseError = "请求已取消"` + 代次 +1。`loadDraftFromSelection` / `resetDraft` / `apply(store:)` 开头调 `abortInFlightSend()`（切选中 / 换项目取消在途请求，不写「请求已取消」，旧响应不落到新选中请求上）。`preparation.warnings` → `preparationWarnings`（请求区顶部小字条，不弹窗）；`draftBinaryByteCount` 是缓存值（`draftBinaryBase64.didSet` 时按有效字符数算，不解码）。`executionResult` 在开始新发送、切换请求、换项目时清空；前置中止保留（展示脚本错误）；取消 / 网络失败清空。`draftVariableHint` 是**缓存值**（0.3s 防抖重算，视图只读；诊断走 `presence:` = `credentialSummaries` 内存快照，只判存在性 + 类型、不解密，也把 `contextVariables` 当 overrides）；脚本 `credential(id)` 与 `{{cred:id}}` / 认证注入共用本次发送的 `CredentialCache`（按 id 取 vault `secretValue`，仅运行时，不落盘 / 不进历史）。历史条目仍只记请求快照 + 响应摘要（**不记**断言摘要 / 脚本日志）。
- `RequestEditorView`：新增「脚本」「断言」分段（标题带计数）；`ScriptEditorViews.swift`（脚本 tab：前置 / 后置分段 + `CodeEditor` + 上下文摘要 / 清除按钮；断言 tab：规则行编辑器）+ `ScriptEditorSupport.swift`（默认规则 / 切类型参数清理 / 日志与摘要格式化纯逻辑）。
- `ResponsePanelView`：新增「测试」分段（断言结果 ✓/✗ + 名称 + 消息 + 实际 / 期望、脚本错误框、脚本日志、前置中止提示、空状态）；标题带失败计数 / ⚠ / ✓，状态行旁「断言 n/m 通过」/「脚本出错」小字；`TRequestApp.swift` 环境菜单加「清空变量上下文」。
- 内存约定（见 `docs/MEMORY.md` §6.4）：响应体只给脚本 / 断言读前缀（默认 64 KB，后置与声明式共用一次读取）；日志有上限，界面再限 100 条 / 20,000 字符显示；`executionResult` 只活到下一次发送 / 切请求，不常驻历史。

## 4. HTTP 层

- `URLSession` + 自定义 `URLSessionDelegate`（证书校验、客户端证书、重定向策略），`URLSessionConfiguration` 承担超时与代理；**下载**用 `URLSessionDataDelegate` 流式把响应体写到落盘文件（`<项目>/.trequest/cache/response-<uuid>.body`，无项目时系统临时目录 `tRequest-response-cache/`），进度经节流回调（`HTTPDownloadProgress`）推到 `AppModel.downloadProgress`，取消即 `task.cancel()` 并删除写了一半的临时文件；**上传**流式：`BodyEncoder.encodeForUpload` 把小请求体留内存、大请求体 / 含文件的 multipart / 大 base64 流式写到落盘文件（`RequestBodyFile`；App 传 `bodyStorageDirectory` = 项目 `.trequest/cache/`，没有项目时系统临时目录 `tRequest-request-body-cache/`），`HTTPClient` 用 `uploadTask(with:request, fromFile:)` 发（上传进度 `uploadProgress`），成功 / 失败 / 取消都删临时文件。大二进制请求体在项目里只存 `.trequest/files/<sha256>.bin` 引用（≥ 16 KB 外置，见 §1）；发送时 `RequestPreparer` 传项目 `.trequest/` 给 `BodyEncoder.encodeForUpload`，校验 sha256 后流式复制到请求体临时文件再 `uploadTask(with:request, fromFile:)`。
- 请求体编码器各自独立可测：raw(JSON/XML/text)、`application/x-www-form-urlencoded`、`multipart/form-data`、binary（发送侧已流式落盘；项目 JSON 里小 binary 内联 base64，≥ 16 KB 外置成 `.trequest/files/<sha>.bin` 引用）。
- **发送前的安全校验**（审计 M1 / L1 / L2 / M3，见 §12）：`RequestPreparer` 解析后统一过 `HTTPHeaderValidation`（非法头跳过 + `RequestPreparation.warnings`）；URL 只允许 `http` / `https`（`HTTPURLPolicy`，其余抛 `HTTPClientError.unsupportedScheme`）；`HTTPRedirectSecurity` 在重定向时对非 http(s) 目标不跟随、跨 origin 剥离 `Authorization` / `Proxy-Authorization` / `Cookie`（同源把 URLSession 清掉的凭据头补回）；multipart 的 `Content-Type` / 字段名 / 文件名净化，文件路径为空 / 含 NUL / 是目录报 `BodyEncoderError.invalidFilePath`；`RequestPreparation.externalFilePaths` 列出项目目录外的文件片段（带规范化路径、大小与字段名，只报告不阻止）。
- **已知系统限制：GET 带请求体**（`TRequestCore/HTTP/GETBodyLimit.swift`；2027-01-01，macOS 27.3.1 实测）：URLSession / CFNetwork 在发出前直接拒绝 `GET` + 非空请求体（`NSURLErrorDomain` / `kCFErrorDomainCFNetwork` -1103 = `dataLengthExceedsMaximum`，系统文案「资源大小超过了最大值」；POST / PUT / PATCH / DELETE / OPTIONS / HEAD 带 body 正常）。**不引 libcurl 兜底、不改「网络 = URLSession」、不拦发送**：`GETBodyLimit.applies(to:)` 判「GET + 会真的带非空 body」（GraphQL GET 也算；`.websocket` / `.sse` 不算）供 `RequestEditorView` 的 `getBodyLimitBar` 显示提示条（改为 POST 并发送 / 复制为 cURL）；`GETBodyLimit.isSystemRejection` + `readableMessage(for:english:)` 把 -1103（含底层 CFNetwork、`NSUnderlyingErrorKey` 包装）翻成双语人话，`AppModel.describe` 与 `RunnerText.classifyTransportError`（Runner / CLI，分类仍 `.network`、报告 JSON 关键字不变）共用。
- 响应体不常驻内存：`HTTPResponse` 只持 `ResponseBody`（文件 URL + 字节数，`deinit` 删临时文件）；按需读 API `readPrefix` / `read(range:)` / `readRange`；分类读前 4 KB、文本片段读 `limit × 4` 字节前缀、历史预览读前 4 KB、「另存为…」直接 `copyItem` 拷文件、图片预览 `CGImageSourceCreateWithURL` 从文件下采样；新响应替换旧响应时旧文件随 `ResponseBody` 释放删除，缓存目录首次使用扫掉 24 小时以上遗留文件。
- **SSE** 归这一层顺带做：`SSEClient` 用 `URLSessionDataDelegate` 流式收字节 → `SSEParser` 增量解析 `text/event-stream`，界面增量展示事件、可停止（实现见 §13；不用 `URLSession.AsyncBytes`，避免为一只流多起一个 session / 任务）。
- **网络设置**（`TRequestCore/HTTP/NetworkSettings.swift` + `NetworkSettingsStore.swift`，只存本机、不进项目文件）：`NetworkSettings`（代理 `system` / `direct` / `manual(http|socks)`、客户端证书 `p12Path` + 内存密码、`allowInsecureTLS`、`pinnedCertificateSHA256` 白名单）。`makeSessionConfiguration(from:)` 把代理写进复制出来的 `URLSessionConfiguration.connectionProxyDictionary`（`system` 原样返回不设字典）；每次请求新建 ephemeral session、用完 `invalidateAndCancel()`，不跨请求缓存 session。认证挑战统一走 `NetworkChallengeHandler`（`HTTPClient` 与 `SSEClient` 共用，会话级 + 任务级）：`serverTrust` → 白名单优先（命中接受 / 不命中拒绝）> `allowInsecureTLS`（`URLCredential(trust:)`）> 默认系统校验；`clientCertificate` → 收到挑战时才 `SecPKCS12Import` 读 p12 取 `SecIdentity` + 证书链（`.forSession`）；代理 407 → 有用户名时用代理凭据。**明文 HTTP 经手动 HTTP 代理**预置 `Proxy-Authorization: Basic`（URLSession 不对普通 HTTP 的 407 发起认证挑战；HTTPS CONNECT 才走挑战）。代理密码 / p12 密码不在 `NetworkSettings` 的 Codable 里，单独存 Keychain（`KeychainNetworkSecretStore`：service `io.github.gabinlin1990.trequest.settings`，account `proxy-password` / `p12-password`）；非敏感字段 JSON 存 `UserDefaults` 键 `networkSettings.v1`。**请求级覆盖**：`APIRequest.timeoutOverride`（>0 优先于全局超时）与 `APIRequest.redirectPolicyOverride`（`follow` / `none`，没设时沿用默认），`HTTPClient.send(_ request:)` 与 `AppModel.startSend` / `startSSE` 都应用；nil 时不写 JSON 键。编辑 UI 在请求编辑区「变量」tab 的「请求级覆盖」（`feat/vars-ui`）。App 设置窗「网络」区（`NetworkSettingsView.swift` 的 `NetworkSettingsModel` + `NetworkSettingsSection`）读写 `NetworkSettingsStore`；`AppModel.networkSettingsProvider` 每次发送开始时取一次设置。
- **GraphQL**（M2.5 第一版，Core 已落地，`TRequestCore/GraphQL/`；复用 HTTP 层，不走新传输通道）：`APIRequest.graphQL: GraphQLRequest?`（`query` / `variables` JSON 文本 / `operationName`；nil 不写键，旧 JSON 字节不变；坏类型解码回退 nil，字段逐项容错；`schemaVersion` 不变）。`requestMode` 语义不变（仍只有 `.http` / `.sse`）；**`graphQL != nil` 时按 GraphQL over HTTP 发送**：`RequestPreparer.prepare` 忽略 `request.body`，改用 `GraphQLRequestPreparer.makeBody` 产出 `{"query":...,"variables":{...},"operationName":...}`（`query` / `variables` / `operationName` 经同一个 `VariableResolver` 做 `{{var}}` 插值，含继承 / 凭证占位符；未定义变量在 query 里原样保留并进 `unresolved`，`diagnose` 也扫这三项而不是 `request.body`），Content-Type 未显式写时补 `application/json`（显式头保留），method 按 `APIRequest.method` 原样不强制 POST。`variables` 解析后必须是 JSON 对象（空串 / 空白 / `null` → `{}`；非法 JSON 抛 `GraphQLPreparationError.invalidVariablesJSON` 带行列，非对象抛 `.variablesNotObject`）；`operationName` 去空白后为空则省略键。优先级：`graphQL != nil` > `requestMode`（`.sse`）/ `body`——App 界面应做成互斥，第 1–3 点只做 Core，App 接线待后续。**响应**仍是普通 `HTTPResponse`（流式落盘 / 预览 / 历史照旧）；`GraphQLResponseParser.parse(jsonText:)` / `parse(data:)` 容错解析 GraphQL 响应（`dataJSON`：非 null 的 `data` 紧凑 JSON 文本；`errors`：`message` / `locations` / `path`（字符串或整数下标）；`parseError`：非 JSON / 顶层非对象 / 空响应体；`hasData` / `hasErrors` / `isSuccess`），供响应区显示错误条；非 GraphQL 响应（200 + 普通 JSON 或 HTML）不崩。
- **Cookie Jar**（0.3 轮次，`TRequestCore/Cookies/`，**Core + App 已接线**）：`Cookie`（`name` / `value` / `domain` 小写无前导点 / `hostOnly` / `path` / `expiresAt: Date?`（nil = 会话 cookie）/ `secure` / `httpOnly` / `sameSite: String?` / `createdAt` / `raw`，身份 = `name + domain + path`）、`SetCookieParser`（RFC 6265 `Set-Cookie`：`Expires` 三种日期格式 + 2 位年份规则、`Max-Age` 优先且 `<=0` 立即过期、`Domain` 后缀点边界匹配且 IP 主机忽略 Domain、`Path` 否则默认 path §5.1.4、`Secure` / `HttpOnly` / `SameSite` 原样；非法头返回 nil 不崩；**不做 public suffix 检查**）、`CookieJar`（`NSLock` 线程安全、时钟可注入：`store(setCookieHeaders:for:)` 同身份覆盖 / 过期即删 / 单条 `name=value` 超 4KB 丢弃 / 最多 1000 条淘汰 `createdAt` 最早的；`cookieHeader(for:)` host-only 精确或 Domain 后缀 + path 前缀点边界 + `Secure` 仅 https + 未过期，按 path 长度降序 → `createdAt` 升序拼 `a=1; b=2`；`cookies(for:)` / `removeAll()` / `removeExpired()`；`save(to:)` / `load(from:)` 存 JSON `{schemaVersion: 1, cookies: [...]}`，目录 0700 / 文件 0600、原子写、只写持久 cookie（会话 cookie 不落盘）、坏文件回退空表）。**HTTP 接线**（可选参数，默认行为不变）：`HTTPResponse.setCookieHeaders: [String]`（`headers` 字典只能留一条，CFNetwork 会把多条 `Set-Cookie` 用 `, ` 合并成一个值，`SetCookieHeaders.collect(from: allHeaderFields)` 按大小写不敏感挑出并 `splitCombined` 拆回——只在不带引号且逗号后紧跟「合法 cookie 名 + `=`」时切，`Expires` 里 `Wed, 21 Oct …` 的逗号不切）；`HTTPClient.send(_ request:...)` / `send(_ preparation:...)` 与 `SSEClient.stream(...)` 新增 `cookieJar: CookieJar? = nil`：传了时发送前没手写 `Cookie` 头就按 jar 补（手写优先不覆盖、新 cookie 照存），`URLSession` 自己的 cookie 处理关掉（复制配置 `httpShouldSetCookies = false` / `httpCookieAcceptPolicy = .never` / `httpCookieStorage = nil`），响应（含重定向中间 3xx，`willPerformHTTPRedirection` 里存）的 `Set-Cookie` 存进 jar，跟随重定向且没手写 `Cookie` 头时按新 URL 从 jar 重算 `Cookie` 头；不传 jar 时行为与旧版完全一致（`URLSession` ephemeral 自带的会话内 cookie 照旧）。**App 接线（`feat/cookie-ui`）**：`AppModel` 持有项目级 `cookieJar`（`CookieJar`）+ `@Published cookieCount`：
- 生命周期：`apply(store:)` 换项目前先把旧项目 jar 写回旧项目的 `.trequest/cookies.json`（`ProjectStore.cookieJarFileURL`），再从新项目载入（缺文件 / 坏文件 → 空 jar）；**没打开项目时 jar 只在内存里不落盘**；`saveCookieJar()` 在发送完成 / 取消 / 失败、SSE 结束 / 出错 / 停止、Runner 收尾、换项目前、清空后调（空 jar 且还没有文件时不建文件；写失败 `message` 提示一次）。
- 开关：`cookieJarEnabled`（UserDefaults 键 `cookieJarEnabled`，默认 **true**）；`cookieJarForSending()` 开着给项目 jar、关掉给 nil（回到旧行为：`URLSession` ephemeral 会话内 cookie）。`startSend`（`HTTPClient.send(..., cookieJar:)`）、`startSSE`（`SSEClient.stream(..., cookieJar:)`）、`startRunner`（`Runner.execute(..., cookieJar:)`，**一次批量运行共用同一个 jar**）、历史重放（走 `dispatchSend`）都按此传；请求手写 `Cookie` 头仍优先。`clearCookies()` 清内存 + 写空文件 + 刷新计数。
- 响应查看：`ResponsePanelView` 响应头 tab 在 `response.setCookieHeaders` 非空时顶部显示 `ResponseCookieSection`（`CookieViews.swift`，可折叠）：行由 `ResponseCookieSupport.rows(setCookieHeaders:requestURL:now:)`（`CookieSupport.swift`，用 `response.finalURL` 调 `SetCookieParser.parse`）生成——`name = value`（值超 80 字符截断，完整值悬停看原文）+ 属性摘要（Path / Domain（host-only 标「仅主机」）/ 过期时间或「会话 Cookie」/ Secure / HttpOnly / SameSite）；解析失败 / 无 URL 的条目原样显示并标「未解析」；没有 Set-Cookie 不显示小节。
- 设置窗（`AppWindows.swift` SettingsView，`TRequestApp` 的 Settings 场景注入 `model`）：「Cookie」区 = `Toggle("自动管理 Cookie")`（`@AppStorage("cookieJarEnabled")` 同一个键）+ 当前项目条数 / 未打开项目提示 + 「清空 Cookie（N）」按钮（0 条禁用，先弹确认 alert）。未做：独立的「管理 Cookie…」窗口（逐条删除）。
- **WebSocket（第一版 Core + App 已落地：Core `TRequestCore/WebSocket/`，App `AppModel+WebSocket.swift` / `WebSocketSupport.swift` / `WebSocketViews.swift`）**：
  - 模型：`RequestMode.websocket`（`"requestMode": "websocket"`）；`RequestPreparer` 在 `.websocket` 模式下允许 `ws` / `wss`（`http` / `https` 照样接受，握手前映射成 `ws` / `wss`；其它协议抛 `WebSocketPreparationError.unsupportedScheme`），**忽略请求体**（`body` / `graphQL` 不编码、不补 `Content-Type`、不列外部文件），方法归一 `GET`；变量 / 请求头 / 凭证注入 / 继承 / `HTTPHeaderValidation` / `diagnose`（不扫 body）与 HTTP 流程一致；非 websocket 模式仍只允许 `http` / `https`（`HTTPClient` 未改，`ws://` URL 仍被它拒绝）；Runner 跳过 `.websocket`（`Runner.webSocketSkipReason`）。
  - 客户端：`WebSocketClient(configuration:limits:networkSettings:pingTimeout:)` + `connect(preparation:timeout:cookieJar:) throws -> WebSocketSession`（`URLSessionWebSocketTask`，握手固定 GET / 无 body；手动代理预置 `Proxy-Authorization`（`ws://` 也算明文）；Cookie Jar 补 `Cookie`（手写优先）、关 URLSession 自动 cookie、101 响应 `Set-Cookie` 回存 jar；TLS / 客户端证书 / 代理挑战走 `NetworkChallengeHandler`）。
  - 事件（`WebSocketSession.events: AsyncStream<WebSocketEvent>`，`.bufferingNewest(queuedEventLimit)` 默认 256）：`.connected(protocolName:)`（一定在第一条消息前）→ `.text(String)` / `.binary(byteCount:preview:)`（只留前 `binaryPreviewBytes` = 64 字节预览 + 总长）/ `.pong` → 最后一条 `.closed(WebSocketCloseInfo(code:reason:wasClean:))` 或 `.failed(WebSocketFailure(kind:message:statusCode:))`（`kind`：`handshakeStatus(Int)` / `timeout` / `messageTooLarge` / `transport`），之后流结束。`cancel()` 直接断连、流结束、不追加终态事件。
  - 发送 / 控制：`send(text:)` / `send(binary:)`（文本 / 二进制各自上限 256 KB，超限抛 `WebSocketClientError.outgoingMessageTooLarge` 不发送）、`ping(timeout:)`（成功追加 `.pong`；超时抛 `pingTimeout`）、`close(code:reason:)`（`.closed(wasClean: true)`）、`cancel()`；计数 / 元信息：`droppedMessageCount` / `deliveredMessageCount` / `bufferOverflowDropCount` / `handshakeStatusCode` / `handshakeHeaders` / `negotiatedProtocolName` / `isConnected`。**调用方要一直持有 `WebSocketSession` 到连接结束**（释放 / 流终止 → 立刻 `task.cancel()` 关连接）。
  - 实测要点（macOS 27 / Foundation）：关闭码走 `URLSessionWebSocketDelegate.didCloseWith:reason:`（`task.closeCode` 兜底）；握手失败时 error 里**没有**状态码（`NSURLErrorDomain -1011`），状态从 `webSocketTask.response`（`HTTPURLResponse`）读；客户端 `close`（`task.cancel(with:reason:)`）本地回调 1000 / reason 并关 TCP，但**服务器只看到 EOF、收不到 close 帧**；Foundation 自己限制入站消息 ≤ 1 MB——超了 `receive` 抛 `NSPOSIXErrorDomain 40 "Message too long"` 且连接断开，Core 记 `droppedMessageCount += 1` 并产 `.failed(.messageTooLarge)`；把 `limits.maxIncomingMessageBytes` 调小时由 Core 丢弃并计数、连接不断；连接超时用自有定时器（`URLRequest.timeoutInterval` 只兜底 ≥ 3600 秒）。
  - 内存：消息不缓存于 Core（逐条 yield，事件流缓冲有界 256 条，挤出计 `bufferOverflowDropCount`）；二进制不整块留存；不落盘、不进历史。App 侧下轮 UI 需自己限最近 N 条时间线。
  - **ATS**：实测 xctest 进程（无 Info.plist ATS 配置）连 `ws://127.0.0.1:<port>` 正常；App `Config/Info.plist` 已有 `NSAllowsArbitraryLoads = true`，ws / wss 不用加 `NSAllowsLocalNetworking`。
  - **App 接线（`feat/websocket-ui`）**：
    - 编辑区：`RequestEditorMode`（`GraphQLSupport.swift`）四选 HTTP / SSE / GraphQL / WebSocket（与 `graphQL` 互斥：`resolve` 先看 `graphQLEnabled`，再按 `requestMode` 给 `.websocket`；`fields(for: .websocket)` → `(.websocket, graphQLEnabled: false)`）；`RequestEditorView` WS 模式隐藏「请求体」tab + 一行模式说明；`ContentView` 工具栏 URL 占位 `ws://…`、按钮「连接 / 停止」；切模式草稿缓冲全保留（WS 自己没有草稿字段）。
    - 会话抽象：`WebSocketSessionProtocol`（`AppModel` 用；`extension WebSocketSession: WebSocketSessionProtocol`），`AppModel.webSocketConnector` 可注入工厂，默认 `WebSocketClient(configuration:limits:networkSettings:).connect(preparation:timeout:cookieJar:)`；`webSocketLimits` 默认 `WebSocketLimits.default`。
    - 状态机（`AppModel+WebSocket.swift`）：`dispatchSend` 的 `.websocket` → `startWebSocket(request:environment:persistDraftAfterSuccess:)`。`beginWebSocketSend(request:)`（在 `AppModel.swift` 末尾，同文件读私有成员）作废在途 HTTP / SSE / 旧 WS、`sendGeneration += 1`、清响应 / 告警 / `sseStream`、清时间线、`wsStream = connecting`、`isSending = true`，返回一次发送快照（`CredentialCache` + 脚本凭证 provider、context、后台准备目录、项目目录、会话配置、网络设置、继承、项目 Cookie Jar、生效超时）。之后与 `startSSE` 同构：`refreshTokens` → `Task.detached { RequestExecution.prepare(...) }`（**前置脚本照跑**；WS 模式忽略 body / 归一 GET / 无外部文件确认）→ 代次校验 → `connect(preparation:timeout:cookieJar:)` → `for await event in session.events`。准备失败 / 前置脚本中止 / `connect` 抛错 → `.failed` + `errorMessage` + 记失败历史（脚本中止另留 `executionResult`）。
    - 事件 → 状态：`.connected` → `.open`（`handshakeStatusCode` 101、`protocolName`、`saveCookieJar()`，并记下握手码 / 握手响应头给求值用）；`.text` → 追加 received 消息进 `WebSocketMessageBuffer` 并同步 `wsStream.messages` / `receivedCount` / `droppedCount`，**并入队后置脚本 / 断言求值**（见下条）；`.binary` → 追加 received 消息；配置了脚本 / 断言时挂一条 `evaluation = .skipped(.binary)`；`.pong` 不处理（延迟由 `pingWebSocket()` 计时）；`.closed(info)` → `.closed` + `closeCode` / `closeReason` / `closeWasClean` + `saveCookieJar()` + **记历史**（`requestMode = .websocket`、`statusCode` = 握手状态码、`finalURL` = 解析后地址、无 body / 响应体预览）+ 成功时 `persistDraft(announce: false)`；`.failed(failure)` → `.failed` + `errorMessage` + 握手状态码 + **记失败历史**。`finishWebSocketAttempt(generation)` 清 `isSending` / 任务 / 会话并把代次 +1。
    - 时间线 / 上限（`WebSocketSupport.swift`）：`WebSocketStreamState`（phase / url / startedAt / endedAt / durationMs / messages / sentCount / receivedCount / droppedCount / handshakeStatusCode / protocolName / errorMessage / closeCode·Reason·WasClean / lastPingMs / isPinging / pingError / sendError）；`WebSocketMessageBuffer` 保留最近 **500** 条 + **文本**总字节 ≤ **2 MB**（二进制只留 64 字节预览、不占文本预算），超了丢最旧并计 `droppedCount`；`WSDisplaySupport` 纯逻辑（预览 / 二进制摘要 / 详情截断 8192 字符 / 字节格式 / 关闭码表 / 状态·计数·Ping 文案）。
    - **后置脚本 + 声明式断言（`WebSocket/WebSocketMessageEvaluation.swift` 的 `WebSocketMessageEvaluator` + App 侧 `AppModel+WebSocket.swift` 的求值队列）**：
      - **语义**：**每条收到的文本消息各跑一次**后置脚本 + 声明式断言（不是只在整个连接关闭时跑一次）。这条消息就是 `pm.response`：`statusCode` = 握手状态码（正常 101，握手失败时没有消息）、`headers` = 握手响应头、`bodyText` / `pm.response.text()` = 消息文本（超 `ScriptLimits.responseBodyByteLimit` 默认 64 KB 只给前缀、`bodyTruncated = true`，`pm.response.json()` 会抛「已截断」——与 HTTP 同一口径）、`durationMs` / `pm.response.responseTime` = 从开始连接算起到这条消息到达的毫秒数、`bodyByteCount` = 消息完整 UTF-8 字节数；`pm.request` = 连接请求快照（前置脚本应用后的有效请求）。顺序与 HTTP 一致：声明式断言（`APIRequest.assertions` 里启用的规则；状态码类断言对握手码 101 求值——`statusIsOk` 对 101 会失败、响应头断言对握手响应头求值；JSONPath / bodyContains 针对消息文本）→ 后置脚本（`pm.test` / `assert.*` / `console.log` / `pm.environment` / `pm.globals`）。脚本超时沿用 `ScriptLimits.default`（单条消息 2 秒、fail-closed）；脚本异常 / 超时只记进该消息的 `error`，**不影响连接**、后续消息照常求值；`pm.execution.setNextRequest` 不存在（`postman.setNextRequest` 是 no-op + warning，同 HTTP）。
      - **二进制消息不跑**（只留 64 字节预览、没有可断言的正文）→ 配置了脚本 / 断言时记 `.skipped(.binary)`；没配置脚本与断言的请求整条不求值（消息不带 `evaluation`，没有空跑开销）。
      - **排队与变量**：`enqueueWebSocketEvaluation` 用 `wsEvaluationTail` 串行排队（上一条脚本跑完才跑下一条）、`Task.detached` 后台跑 JS、结果回主线程挂到对应 `WSMessageItem.evaluation`；`pm.environment` / `pm.globals` 变更跨消息累积（上一条的 `environment` / `context` 喂给下一条，`context` 同时 `applyContext` 写回模型）；等待队列上限 `maxPendingEvaluations` = **32**，超出部分的消息记 `.skipped(.backlog)`；`clearWebSocketMessages` / 清空 WS 状态 / 新连接按 `wsEvaluationEpoch` 代次丢弃迟到结果（清空后消息 id 会复用）；关闭 / 失败后已入队的结果照常落回对应消息。
      - **存储上限（内存）**：结果只保留最近 `maxRetainedEvaluations` = **50** 条消息（更早的 `evaluation` 置 nil，消息本身留在时间线里）；每条消息最多留 `maxAssertionsPerMessage` = **50** 条断言、`maxLogsPerMessage` = **50** 条日志（超出记 `omittedAssertionCount` / `omittedLogCount`）；顶栏累计 `assertionPassedCount` / `assertionFailedCount` / `scriptErrorCount` 是自连接开始（或清空）以来的总数，不受结果保留上限影响。求值结果不落盘、不进历史。
    - 操作：`sendWebSocketMessage(text:)`（非 open / 空串 → `sendError` 内联；超 256 KB 由 Core 抛 `outgoingMessageTooLarge`、App 捕获显示 `sendError`、不追加、不断连接；成功追加 sent 消息，await 后校验代次）；`sendWebSocketBinary(data:filename:)` / `sendWebSocketBinaryFile(url:)`（二进制发送：非 open / 空文件 / 正在发另一个 / 超过 `webSocketLimits.maxOutgoingBinaryBytes`（App 先按文件大小拦，不读超大文件；Core 也兜底）/ 读盘失败 / 底层错误 → `sendError` 内联、不追加、不断连接；发文件在后台线程读盘；成功追加 sent binary 消息——只留前 `binaryPreviewBytes` = 64 字节预览 + 总字节数，与收到的一样；`wsStream.isSendingBinary` 期间按钮禁用）；`pingWebSocket()`（`lastPingMs` / `pingError`）；`disconnectWebSocket()`（open → `close(.normalClosure)` 等 `.closed`；connecting → 停止）；`stopWebSocket()`（`cancel()` + `sendGeneration += 1` + `.stopped`，不记历史、消息保留；`cancel()` 在 WS 活跃时先路由到这里）；`clearWebSocketMessages()`（清时间线与收发 / 丢弃计数、不断连接）；`clearWebSocketState()`（`startSend` / `startSSE` 开头与 `abortInFlightSend` 调：取消 + 清时间线 + `wsStream = nil`）。`isSending` 期间 `send()` 忽略（不并发发 HTTP / SSE / 第二条 WS）。
    - 响应区（`WebSocketViews.swift` 的 `WebSocketStreamView`）：`ResponsePanelView` 在 `wsStream != nil` 时整个响应区换成它（先于 SSE 判断）。顶部状态条（相位徽标、握手状态码、**断言徽标**（`WSDisplaySupport.evaluationBadge`：有失败红 `✗ N`、全通过绿 `✓ N`，悬停显示 `通过/总数`；`WSEvaluationBadge`）、收发 / 丢弃计数、Ping 延迟、耗时、状态说明 + 断开 / 连接 / Ping / 清空按钮 + 内联错误条）；HSplitView 左时间线（`↑`/`↓`、`HH:mm:ss`、**求值标记**（失败红 ✗ / 脚本错橙 ! / 全通过绿 ✓，`WSRowEvaluationMarker`）、文本预览或 `[binary …] hex`、字节数，自动滚到最新）/ 右详情（等宽只读、复制按钮、截断提示；消息带 `evaluation` 时下面多一块「断言与脚本」：总结 `断言 p/n 通过`、跳过原因、逐条断言（✓/✗ + 名称 + 说明 + 实际 / 期望）、后置脚本错误、脚本日志、超出保留上限的省略条数）；底部发送栏（等宽 TextField，Enter 发送，非 open 禁用；旁边「二进制」按钮 → `NSOpenPanel` 选文件 → `sendWebSocketBinaryFile(url:)`，非 open / `isSendingBinary` 时禁用）+ 已结束时的内存说明 footer。
    - **仍待**：自动重连、消息搜索 / 过滤 / 导出、二进制消息保存到文件。Runner 跳过 `.websocket` 并显示 WS 角标。

- **其他协议**（各自独立模块，不污染 REST 的 `HTTPClient`）：GraphQL 复用 HTTP 层，只是请求体/响应体结构化（`GraphQL/`）；WebSocket 走 `URLSessionWebSocketTask`（`WebSocket/`，第一版 Core 已落地，见下）；gRPC 走 HTTP/2（后期，需评估零第三方依赖下自研 HTTP/2 帧的成本，必要时发版前单独评审是否引入依赖）。

## 5. 批量运行 & 报告

- 执行器：`TaskGroup` + 信号量限并发（默认 4，可配），只做集成测试定位（不追求压测吞吐）。
- 指标：总数/成功数/成功率/状态码分布/平均/p70/p95；阈值规则（响应时间、状态码）写进报告模型，表格单元格据此着色。
- App 接线（`feat/runner-ui`）：`AppModel+Runner.swift`（`runnerState` 状态机 idle / running(进度) / finished(报告) / cancelled(报告) / failed(说明)、`runnerProgress`、`runnerReport`、配置草稿与数据源；`Task.detached` 跑 `Runner.execute`、progress 回主线程、`runnerGeneration` 防迟到、可取消、运行中禁止重复启动；报告只在会话内存、不写项目文件，导出走 NSSavePanel + 后台原子写 UTF-8）、`RunnerSupport.swift`（纯逻辑：候选清单 / 子集按树顺序展开 / 并发夹取 / 格式化 / 数据源解析 / 阈值语义色）、`RunnerView.swift`（独立 NSWindow，`AuxiliaryWindowHost` 关窗即释放；配置区 + 请求勾选清单 + 进度 / 统计条 / `Table` 结果 + 行详情 + 导出；入口「运行 → 运行集合…」⇧⌘R 与侧栏集合右键「运行集合…」）。**继承已接（`feat/vars-ui`）**：`Runner.execute` 新增 `inheritances: [UUID: RequestInheritance]`，`startRunner` 从选中集合树为每个运行项构建映射传入 → 每项 `RequestExecution.prepare(..., inheritance:)`（集合 / 分组变量、默认请求头、默认认证生效）。**请求级覆盖已接**：`Runner.execute` 每项发送时按 `request.effectiveTimeout(default: configuration.perRequestTimeout)` / `request.effectiveRedirectPolicy` 传给 `HTTPClient.send`（与单发一致；没设覆盖就是配置的 `perRequestTimeout` + 客户端默认策略）。**配置草稿持久化**：集合 / 勾选请求 / 环境 / 并发 / 首错即停写进项目 `.trequest/state.json` 的 `runnerDraft`（`RunnerDraftState`，不进 Git）；打开项目时恢复（已不存在的集合 / 请求 / 环境丢引用，越界并发回退默认），旧 state.json 没这个键 → 首次打开面板仍用当前选区 / 环境预填。**仍未接**：报告不含脚本日志（Core 结果模型只有断言 / 错误 / context 变更）；Runner 不做 401 自动刷新重试。

## 6. 本地版本历史与 Git 集成

### 6.1 本地版本历史（`feat/local-history`；App 自带，不依赖 git）

用户决策（2026-12-31）：**撤掉 Git 面板 UI**——Git 只留给用户自己在终端做主动推送 / 云同步；App 内的「版本历史」改成自带的本地快照历史。Core 的 `TRequestCore/Git/`（`GitClient` / `GitRunner` / 模型 + `GitClientTests`）**保留不删**，作为以后「一键同步」的基础；App 侧 `GitSupport.swift` / `GitPanelView.swift` / `AppModel+Git.swift` 与 `GitAppModelTests` 已删除。

**存储**：`.trequest/versions/`（已随 `.trequest/` 被 `.gitignore` 忽略；`ProjectTemplates.Directory.versions` / `versionSnapshots` / `versionBlobs` + `requiredDirectories`；老项目首次 capture 自动建目录，0700 / 文件 0600）
- `blobs/<sha256>`：内容寻址的原始文件字节（小写十六进制 sha256 文件名，无扩展名）；同 hash 只存一份（去重）；原子写。
- `snapshots/<id>.json`：`VersionSnapshot { schemaVersion, id, createdAt, updatedAt?, action, files: [{ path, sha256, byteCount }] }`——只引用 blob，不嵌内容。`id = "<13 位毫秒时间戳>-<8 位随机 hex>"`（字典序 = 时间序；同一毫秒内单调递增）。

**跟踪范围（`VersionTrackedPaths` 白名单）**：`project.json`、`credentials/refs.json`、`collections|environments|suites` 下直接 `*.json`。`.trequest/`、`README`、`.gitignore`、`.git/`、嵌套目录、超过 `maxFileBytes`（1 MB）、非 UTF-8、符号链接一律跳过。

**策略（`VersionHistoryPolicy`，可注入时钟 / 策略）**：`maxSnapshots` 200、`maxAgeDays` 30、`maxTotalBlobBytes` 100 MB、`autosaveCoalesceWindow` 120 秒、`minRetainedSnapshots` 10、`minRetainedRecentSeconds` 24 小时。
- `capture(action:coalescable:now:)`：清单与最近一条完全一致 → 返回 nil（不产生快照）；`coalescable == true` 且与最近一条 action 同名、距其 `createdAt` < 120 秒 → **原地合并**（保留 id / createdAt，更新 files + `updatedAt`，不新增条目）；否则新建。写入后轻量判断是否需要 GC（超条数 / 最旧超龄且超底线 / blob 总量超限），需要才跑 `gc(now:)`。
- `gc(now:)`：① 按年龄删最旧（超 `maxAgeDays` 且不在最近 24h 保护内、不破最近 10 条底线）；② 按条数删到 `maxSnapshots`；③ 按 blob 总体积（引用计数）删最旧，不破底线；最后 `pruneOrphanBlobs()`。**有坏 manifest 时 `pruneOrphanBlobs()` 一个 blob 都不删**（返回 `skippedCorruptSnapshots`）；`listSnapshots()` 跳过坏清单并记 `warnings`。
- 查询：`listSnapshots()`（id 降序）、`snapshot(id:)`、`changes(for:)` / `changes(from:to:)`（相对上一条的 A/M/D）、`statistics()`、`blobData(sha256:)`（sha 校验，缺失 / 不匹配抛错）、`fileContent(snapshotID:path:)`、`fileDiff(snapshotID:path:against:)`：`.previousSnapshot`（这一条改了什么）或 `.current`（快照 vs 当前磁盘）。
- **行级 diff**（`VersionLineDiff`，纯 Swift，不调系统 `diff` / `git`）：按 `
` 拆行（末尾换行不产空行）→ 去公共前后缀 → LCS（`(n+1)*(m+1)` 个 `Int32` 单元；中间段乘积 > 1,000,000 退化为全删全加）→ 默认最多输出 4000 行（`truncated`，`added / removed` 按完整结果统计）。
- **恢复** `restore(snapshotID:paths:preRestoreAction:now:)`：路径必须通过白名单 + 安全校验（拒 `../` / 绝对路径 / NUL / 反斜杠）→ **先预检全部目标 blob**（缺失 / sha 不匹配直接抛错，不动任何项目文件）→ `capture("恢复前")`（内容与最近一条一致时自动跳过）→ 原子写回（`paths == nil` 整项目恢复：额外删掉当前有、快照里没有的白名单文件；`paths` 非空只恢复这些文件，必须都在快照里）→ `VersionRestoreReport { restoredFiles, removedFiles, preRestoreSnapshotID }`。不碰 `.trequest/` 与白名单外文件。

**App 接线**：
- `AppModel.swift` 状态：`versionStore` / `versionHistoryPolicy` / `versionHistoryClock`（单测注入）/ `@Published versionSnapshotCount` / `versionLatestSnapshotAt` / `versionRevision`；`apply(store:captureVersion:)` 开头 `resetVersionHistoryForProjectChange()`、末尾 `bindVersionHistory(for:)` + 抓「打开项目」（从快照恢复触发的重载传 `captureVersion: false`，恢复完再抓「恢复」）。
- 触发点：`persistDraft(announce: false)` → 「自动保存」（`coalescable: true`）；`persistDraft(announce: true)`（⌘S）→ 「保存请求」；`applyCollectionChange(named:)` 成功后按动作名立即新建；`deleteRequests` / `deleteEnvironment` 前抓「删除前」、`deleteCollection` / `deleteGroup` 前抓「删除集合前」/「删除分组前」（与最近快照内容一致时不重复建）；`undo()` / `redo()` → 「撤销」/「重做」；环境新建 / 重命名 / 删除 / 批量保存（可合并「修改环境」）。快照采集**不进撤销栈**；恢复快照走 `apply(store:)` 重新载入 → 撤销栈清空。
- `AppModel+VersionHistory.swift`：`captureVersionSnapshot` / `refreshVersionSummary` / `versionSnapshots` / `versionChanges` / `versionStatistics` / `versionDiff` / `restoreVersionSnapshot(id:paths:)`（Core restore → 重新 `ProjectStore.loadProject` → `apply(store:captureVersion: false)` → 尽量选回原选中请求 → 抓「恢复」）/ `runVersionGarbageCollection()`。
- `VersionHistorySupport.swift`（纯显示逻辑）：`VersionHistoryFormatting`（相对时间 / `HH:mm` / 日期分组「今天 / 昨天 / yyyy-MM-dd」/ 字节数 / 文件·快照计数 / 变更摘要 / diff 摘要 `+12 −3`；`DateFormatter` 按语言缓存）、`VersionHistoryTimeline.sections`、`VersionDiffPresentation`（带行号 + `+` / `−` 前缀，增绿删红）。
- `VersionHistoryViews.swift`：`VersionHistoryWindow`（独立 NSWindow 1000×640、`AuxiliaryWindowHost` 关窗即释放，identifier `tRequest.versionHistory`）+ `VersionHistoryView`（左列：快照数 / 占用大小 +「清理旧快照…」确认 + 分组时间线；右列：变更文件列表 A/M/D + 行级 diff +「恢复此快照…」/「恢复此文件…」确认）+ `SidebarVersionHistoryBar`（侧栏底部：版本历史 + 条数 · 最近相对时间，点击开窗）。入口：菜单「文件 → 版本历史…」⇧⌘G、侧栏条、`HelpView` 表；`AppModel.auxiliaryWindowIdentifiers` 收录 `VersionHistoryWindow.windowIdentifier`。
- 窗口刷新：观察 `model.versionRevision`（只有真正写入 / 更新快照才 +1；自动保存 0.6 秒防抖后才触发一次）；刷新不重置当前选中的快照 / 文件。

### 6.2 Git 集成（Core 保留，App 面板 UI 已移除）

- 子进程调用 `/usr/bin/git`（`-C <project>`，参数是纯 argv 数组、不经 shell）。只做 status/diff/add/commit/pull/push/branch/checkout。
- 合并/拉取出现冲突：停下，列出冲突文件，交给用户处理，**不自动合并**。
- **Core（已落地，`Sources/TRequestCore/Git/`，`feat/git-core`；纯逻辑，无 App 调用方）**：
  - `GitRunner`（internal）：`Process` 跑 `/usr/bin/git`；stdout / stderr 两根 `Pipe` 在子进程退出前各自后台读到底（大输出不死锁）；默认超时 30 秒（到点 SIGTERM，2 秒后 SIGKILL → `GitError.timeout`）；stdin 接 `/dev/null`；`stdoutLimit` 限长读取（超出丢弃但继续读空管道）；退出码非 0 不抛错，返回 `GitCommandResult(exitCode, stdout, stderr)`。环境继承用户 git 配置（`user.name` / credential helper / `GIT_SSH_COMMAND` 都不覆盖），覆盖 `GIT_TERMINAL_PROMPT=0`、`GIT_ASKPASS=/usr/bin/true`、`SSH_ASKPASS=/usr/bin/true`、`GIT_EDITOR=true`、`GIT_PAGER=cat`、`GIT_OPTIONAL_LOCKS=0`、`LC_ALL=C`，并清掉 `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` / `GIT_COMMON_DIR` 等可能把 `-C` 指歪的继承变量。
  - `GitClient`（public struct，每仓库一个实例，同步阻塞、调用方放后台线程）：
    - `isRepository`（`rev-parse --show-toplevel` 必须等于目录本身：子目录 / bare 仓库都算 false）、`status()` → `GitStatus`（branch / upstream / ahead / behind / detachedHEAD / modified / staged / untracked / conflicted，`isClean` / `hasConflicts`；解析 `status --porcelain=v2 --branch -z --untracked-files=all`）、`currentBranch()`。
    - `branches(includeRemote:)` → `[GitBranch]`（`for-each-ref`；远端跟踪分支跳过 `origin/HEAD` 符号引用；unborn 仓库把 HEAD 指向的当前分支补进本地列表）、`checkoutBranch(name:create:)`（`git switch [--create]`，不用 `checkout` 避免同名文件歧义；分支不存在 → `branchNotFound`；会被未提交改动覆盖时 git 拒绝 → `commandFailed`，不丢数据）。
    - `diff(staged:maxBytes:)` → 文本（默认上限 512 KB，超出截断并附提示行；`--no-color --no-ext-diff --no-textconv`，不执行仓库配置的外部 diff / textconv 命令）。
    - `stage(paths:)` / `stageAll()` / `unstage(paths:)` / `unstageAll()`（`--literal-pathspecs` + `--` 分隔 pathspec；`.trequest/` 靠项目 `.gitignore` 自动排除）；`commit(message:)` → 完整哈希（trim 非空校验；`identityMissing` / `nothingToCommit` 分类；不传 `--no-verify`）；`recentCommits(limit:)` → `[GitCommit]`（完整 / 短哈希、作者名 / 邮箱、ISO 时间、标题；空仓库返回 []）。
    - `remotes()`、`fetch()`、`aheadBehind()`（`rev-list --left-right --count HEAD...@{u}`）。
    - `pull(strategy:)` → `GitSyncResult(output, didUpdate)`：默认 `.ffOnly`（`git pull --ff-only --no-rebase --no-edit`；本地与远端分叉 → `fastForwardNotPossible`，**不进入 merge 状态**、HEAD / 工作区不动）；`.merge`（`git pull --ff --no-rebase --no-edit`；冲突 → git 停在冲突状态、工作区文件带冲突标记、`status().conflicted` 非空，抛 `conflict(files:)`，**不自动解决**）；`abortMerge()`（`git merge --abort` 恢复合并前；无合并 → `noMergeInProgress`）。只提供 `abortMerge()`，不提供自动 `continueMerge` / 冲突解决。
    - `push(setUpstream:)` → `GitSyncResult`：有上游走 `git push`；`setUpstream: true` 走 `git push --set-upstream <remote> <branch>`（默认远端：优先 `origin`，没有 `origin` 且只有一个远端时用那个，否则 `noRemote`）；无上游 → `noUpstream(branch)`；无远端 → `noRemote`；detached → `detachedHEAD`；**不提供 `--force`**（非快进被拒 → `commandFailed`，stderr 摘要含 `non-fast-forward` / `fetch first` / `rejected`）。
    - 错误模型 `GitError`：`gitNotFound(path)` / `notARepository(path)` / `invalidArgument` / `timeout(command, seconds)` / `commandFailed(command, exitCode, stderrSummary)`（stderr 折叠空白后 ≤ 500 字符）/ `conflict(files)` / `noRemote` / `noUpstream(branch)` / `authFailed(stderrSummary)` / `identityMissing(stderrSummary)` / `nothingToCommit` / `fastForwardNotPossible` / `branchNotFound` / `detachedHEAD` / `noMergeInProgress`。
  - **凭据失败不交互**：`GIT_TERMINAL_PROMPT=0` + `GIT_ASKPASS=/usr/bin/true`，需要凭据时 git 直接失败；stderr / stdout 命中 `authentication failed`、`could not read Username` / `Password`、`terminal prompts disabled`、`Permission denied (publickey)`、`Invalid username or password`、`401` / `403` 等 → `GitError.authFailed`（界面应提示「需要 Git 凭据」，不弹终端）。
  - **参数注入防护**：分支名在调用 git 前校验（不能以 `-` 开头；不能含空白 / 控制字符 / `..` / `@{` / `~^:?*[\` / 空路径段 / `.` 开头段 / `.lock` 结尾段）；路径必须是仓库内相对路径（非绝对、无 `..` 组件、无控制字符；允许以 `-` 开头，但 git 调用带 `--` 与 `--literal-pathspecs`，`-x` / `:()` 魔法只会被当普通名字）；提交信息经 `-m` 传值（`--amend` 之类只当文本）。
  - **App 面板 UI 已移除（`feat/local-history`，2026-12-31 用户决策）**：原 `feat/git-ui` 的 `GitSupport.swift` / `GitPanelView.swift` / `AppModel+Git.swift` / `GitAppModelTests` 全部删除（菜单「文件 → Git…」⇧⌘G、侧栏 Git 条、Git 窗口都不再存在），Core `GitClient` / `GitRunner` / `GitError` / `GitModels` 与 `GitClientTests` 保留，留给以后「一键同步」；Git 的推送 / 拉取 / 冲突处理由用户自己在终端做。原 UI 能力备忘（供以后复用）：`GitServicing` 协议 + fake 注入、`GitState` / `GitDiffState` 状态机、`GitChangeList` 分区徽标、`GitBranchSupport.checkoutName`、`GitErrorText` 中文映射、`GitDiffSupport` 行分类、`GitTimeFormat`；操作覆盖 stage / unstage / commit / fetch / pull（ff-only / merge）/ push（-u）/ checkout / create branch / abortMerge。

## 7. 里程碑

- **M0 骨架**（已落地）：SwiftPM 工程 + 核心模型 + `ProjectStore` + `.gitignore` 模板 + GET/POST 发送 + 最小 SwiftUI 窗口，能跑能测。落地时的两点偏差：`.trequest/certs` 目录留到 M2 客户端证书一起建；M0 未注入鉴权头（`APIAuthRef` 只做存取）。
- **M1 请求工作台**：集合树、环境变量、`{{var}}` 插值、body 编码（form/multipart/binary）、取消/进度、历史。同期补 2026-12-30 竞品调研的核心高频项：cURL 导入 + 复制为 cURL、代码生成（cURL/Swift/Python/JS）、响应体阅读器（JSON 高亮/⌘F/JSONPath/行号/复制/另存）、多级变量作用域 + secret 变量 + 自动补全 + 未定义变量提示、Collection/Folder 级认证与请求头继承、请求历史完整 UI（列表/重放/清空）；SSE 在 HTTP 层顺带支持。（环境切换 / 变量解析 / 环境编辑器 / 未定义变量提示已落地，实现见 §9；cURL 导入 + 复制为 cURL 已落地：`TRequestCore/Curl/` 的 `CurlParser` / `CurlGenerator`，App 侧「文件 → 导入 cURL…」窗口 `CurlImportView.swift` + 侧栏右键 / 编辑区按钮 / 菜单「编辑 → 复制为 cURL」，见 CHANGELOG；集合 / 分组 / 请求级变量、secret 变量（本机 secrets）、集合 / 分组级认证与请求头继承 Core 与 App 编辑 / 发送接线均已落地（见 §9；`feat/vars-ui`）；全局变量、变量自动补全仍待做。请求历史已落地：`TRequestCore/History/` 的 `RequestHistoryEntry` / `RequestHistoryStore` + 独立窗口 `HistoryView.swift`（显示 → 显示历史…），实现见 §10。）
- **M2 凭证仓库**（第一版已落地，实现见 §2）：Keychain 主密钥 + AES-256-GCM 加密 vault、Basic/API Key/Bearer、凭证引用解析、认证注入、凭证管理窗口。OAuth2 PKCE 与自定义 HTTP 凭证提供者仍待做（M6 规划）。
- **M2.5 GraphQL**（第一版 Core + App 已落地：`GraphQLRequest` / `GraphQLRequestPreparer` / `GraphQLResponseParser` + `RequestPreparer` 接线，见 §4；App 请求编辑区 HTTP / SSE / GraphQL 三选模式 + GraphQL 编辑页（Query / Variables / Operation Name），响应体 tab 顶部 `GraphQLResultBar` 按需解析缓存（`GraphQLSupport.swift` / `GraphQLViews.swift`））：GraphQL 请求编辑（query/mutation + variables + operationName，复用 HTTP 层）、响应 `data` / `errors` 分区展示；仍可后置：schema 内省 / 字段补全、GraphQL 语法高亮、subscription（待 WebSocket）。订阅（subscription）依赖 WebSocket，随后期里程碑。
- **M3 脚本 + 断言**（已落地，实现见 §3）：JSC 沙箱（`ScriptEngine`）、前置 / 后置脚本、声明式断言 + 脚本 `assert.*`、上下文链式传递（`.trequest/state.json`）；发送流程接入 `RequestExecution`，请求编辑区「脚本」「断言」tab，响应区「测试」tab。批量断言套件 / Runner 仍属 M5。
- **M4 OpenAPI + 迁移导入**：3.0/3.1 导入（tags 分组、容错警告）、导出子集；Postman / Insomnia 导入（迁移入口，免费）。
- **M5 批量运行 + 报告**：并发执行器、统计、表格报告（阈值配色）；Runner 数据驱动（CSV/JSON 数据集）+ JUnit 报告导出（增值功能，商业边界见 PRD 第四节）。
- **M6 本地版本历史 + 分发**：本地版本历史（`.trequest/versions/`，已落地，见 §6.1）、OAuth2 PKCE、自定义 HTTP 凭证提供者、发版管线与 appcast 更新器（签名 / 不公证说明见 `docs/RELEASE.md`；打包 / appcast / 发布脚本与 AppUpdater 更新器接入已完成：URL 依赖 `AppUpdater 0.1.0`、菜单「检查更新…」、启动自动检查、设置开关）；许可校验 / 付费边界等发版前再切（现阶段不写 paywall 代码）。
- **M7 后期里程碑（M6 之后）**：WebSocket（Core + App 第一版已落地：`feat/websocket-core` 的模型 `.websocket` + `RequestPreparer` 接线 + `TRequestCore/WebSocket/` 的 `WebSocketClient` / `WebSocketSession`，`feat/websocket-ui` 的请求区 WS 模式 + 消息时间线 + 发送框 + 连接 / 断开、`feat/websocket-complete` 的二进制文件发送 + 每条入站文本消息的后置脚本 / 断言求值，见 §4；仍待：自动重连）、gRPC（proto 定义 / 反射、一元调用与状态码 / metadata）。这两个协议已在范围内，只是排在主线之后。

## 8. 明确不做的

见 `docs/PRD.md` 第三节（不做 RPA 录制、云同步/协作、压测、复杂大盘、跨平台、自动合并 Git 冲突、凭证上第三方服务器）。协议范围不在此列：HTTP/REST、GraphQL、SSE、WebSocket、gRPC 都在范围内，按 §7 里程碑分阶段落地。

## 9. 变量与环境（M1 落地）

**写法**：请求的 URL / query 的 key、value / 请求头的 key、value / 请求体里会被替换的文本（raw 正文、form-urlencoded 的 key、value、multipart 的 text 的 name、value 与 file 的 name、path；binary 的 base64 不替换、multipart 的 contentType 不替换——与 `BodyEncoder` 一致）里写 `{{变量名}}`。

**变量作用域与优先级**（多级变量，高 → 低；`Variables/VariableScope.swift` 的 `mergedContext(...)` 合并成一张变量表）：

1. **请求级** `APIRequest.variables`（`[KeyValueItem]?`；始终生效，不需要 inheritance）；
2. **context**（脚本 / 运行时上下文：`RequestExecution.prepare(context:)` → `RequestPreparer.prepare(overrides:)` 传进来；脚本 `context.set` 写的就是这一层）；
3. **集合级** `collection.variables`（`CollectionGroup.variables`，经 `inheritance:` 传入）；
4. **分组级** `group.variables`（由内向外：直接父分组 > 更外层分组，经 `inheritance:` 传入）；
5. **环境变量**（`APIEnvironment.variableContext`：启用且 key 非空的条目；同名 key 后写的覆盖先写的；脚本 `env.set` 改的也是这一层）。

每一层：`enabled == false` 忽略；key 去两端空白后为空的忽略；同层同名 key 后写覆盖先写。合并成字典后交给 `VariableResolver`，所以**被更高优先级覆盖的变量不会进 `unresolved.variables`**（只有真正没定义的才上报）。「集合级 > 分组级」与「分组由内向外」是明确规定的顺序（`VariableScopeTests` 固定）。`RequestPreparer.prepare` 的两个高层重载（`environment:` / `variables:`）与 `diagnose` 都有可选的 `inheritance: RequestInheritance? = nil`（默认 nil = 旧行为：只有 请求级 > overrides > 环境）；`variables:` 重载把传入字典当 context 层。

**secret 变量（值只在本机 `.trequest/secrets.json`，不进 Git）**：

- `KeyValueItem.isSecret: Bool`（默认 false；false 编码不写这个键，`isSecret` 缺字段 / 坏类型回退 false）。变量条目（环境 / 集合 / 分组 / 请求级）都可标 secret。
- 仓库文件（`environments/<id>.json`、`collections/<id>.json`，进 Git）里 secret 条目的 `value` 写**空串**，只留 `isSecret: true` 与条目 `id`；真值存本机 **`.trequest/secrets.json`**（`.trequest/` 已 gitignore；目录 0700、文件 0600、原子写）。结构：`{ "schemaVersion": 1, "secrets": { "<环境或集合 id>": { "<变量条目 id>": "明文值" } } }`——外层按所属环境 / 集合（一个集合文件里集合级 / 分组级 / 请求级变量都归集合 id 作用域），内层按变量条目 `id`（改 key 名不丢 secret）。空值不写。
- `ProjectStore.save(environment:)` / `save(collection:)` 自动拆分（`strippingSecrets` + 按作用域整体替换 secrets），`listEnvironments()` / `listCollections()` 按条目 id 把真值合并回内存（`fillingSecrets`；运行期 `{{key}}` 解析到明文）；`delete(environmentID:)` / `delete(collectionID:)` 连带清作用域；没有 secret 不建 secrets 文件；secrets 文件损坏 / 坏类型回退空表；旧文件里已手写的明文 secret 载入仍可用，下次保存挪进 secrets.json。导出 / 分享用 `APIEnvironment.strippingSecrets()` / `CollectionGroup.strippingSecrets()`（明文永不进导出的 JSON）。实现：`Store/ProjectSecrets.swift`。

**集合 / 分组认证与请求头继承（`Models/RequestInheritance.swift`）**：

- 模型：`CollectionGroup`（集合根和递归分组共用）新增 `variables` / `headers` / `auth: APIAuthRef?`；nil / 空数组 / `.none` 归一成 nil、编码不写键（旧项目 JSON 字节不变）；坏类型回退 nil；`schemaVersion` 不变。
- `collection.inheritance(forRequestID:)`（= `RequestInheritance.resolve(in:requestID:)`，纯函数、不碰磁盘）返回 `RequestInheritance`：`collection`（集合级快照）+ `ancestorGroups`（由近到远：直接父分组在前）。请求不在树里返回 nil。App 侧下一轮接线用。
- **请求头**（低 → 高）：集合 `headers` → 最外层分组 → … → 直接父分组 → 请求自身 `headers`；同名（原始 key 去空白、不区分大小写）后者覆盖前者，位置保持第一次出现的位置（稳定）；`enabled == false` / 空 key 跳过（不能用禁用来「取消」继承头）；`{{变量}}` 头名按原始 key 比较，解析后再由 `RequestPreparer` 合并。`RequestInheritance.applying(to:)` 返回发送用的有效请求（不改原请求、不要存回项目）。
- **认证**：请求自己的 `auth` 不是 `.none` 就用它；否则由近及远找分组 `auth`，再找集合；都没有 → `.none`。继承来的 auth 仍由 `AuthInjector` 在变量解析后注入，遵守「显式同名头优先」——请求自身或继承来的 `Authorization` 都算显式头（注入跳过 + notes）。继承 auth 的凭证缺失照常记 `unresolved.credentials`。
- **执行顺序**（`RequestExecution.prepare(..., inheritance:)`）：① 继承的请求头 / 认证先合并进请求（`inheritance.applying(to:)`）→ ② 前置脚本（看到的是合并后的请求，可改 / 删继承头、可改 auth）→ ③ 变量五层合并 → ④ `RequestPreparer` 解析 + 统一 `HTTPHeaderValidation` 校验（继承头含 CRLF / 非法头名照样跳过并记 `warnings`）。④ 不再重复套用继承，脚本删掉的继承头不会被加回来。`ExecutionPreparation.request` 是带继承字段的有效请求。不传 `inheritance` = 旧行为。

**占位符边界**（`VariableResolver`）：

- 两端空白裁掉：`{{ var }}` 等同 `{{var}}`；变量名区分大小写。
- 环境变量值为空 / 纯空白算「已定义」，替换成空串；`enabled = false` 等于没定义。
- 未定义的普通变量：原样保留 `{{xxx}}`（不删、不报错、不拦发送），并收进诊断 `missingVariables`。
- `{{cred:<id>}}`：凭证命名空间，**绝不**从普通变量上下文取（环境里手写 `cred:xxx` 也没用），只交给 `extraProvider`（M2 凭证仓库）。没 provider 或 provider 返回 nil → 原样保留，收进 `missingCredentials`（记 id）。
- 空占位符 `{{}}` 仍按老规矩查 `context[""]`，查不到就原样保留、不报未定义（没名字）。
- 没有闭口的 `{{`、嵌套 `{{a{{b}}}}` 行为同 M0（见 `VariableResolverTests`）。
- 单遍替换：环境值里再出现 `{{...}}` 不会二次解析（例如变量 `token = {{cred:x}}` 引用后得到字面量 `{{cred:x}}`，M2 定是否递归）。

**请求准备**（`RequestPreparer` → `RequestPreparation`）：

- `prepare`：解析出最终 method / URL（含合并后的 query）/ 请求头 `[HeaderField]`（同名头不区分大小写后者覆盖前者，含编码器补的 Content-Type）/ 请求体字节 / `unresolved: UnresolvedPlaceholders`（`variables` + `credentials`，按 URL → query → headers → body 出现顺序去重）。
- `unresolved.hint`：给界面的一句话提示，如「未定义变量：userId、query；未解析凭证：sso」。
- `diagnose`：只扫占位符字符串，不编码 body、不读 multipart 文件、不发请求——App 请求区顶部的小字提示条实时用它（`AppModel.draftVariableHint`）。
- `HTTPClient.buildURLRequest` 与 `send(_:variables:...)` 都走 `prepare`（行为与 M0 一致）；新增 `send(_ preparation:, timeout:)` 直接发 `RequestPreparation`，App 的 `send()` 用这条。

**环境存储**：

- `environments/<id>.json`（进 Git，可合并）：`APIEnvironment` 容忍解码；`ProjectStore.listEnvironments / save(environment:) / delete(environmentID:)`。改名不换文件（id 是文件名）。
- `EnvironmentEditing`：纯逻辑增删改——重名自动加「 2」「 3」、空名忽略、id 保留、按名称本地化排序、`restoredSelection`。
- 当前选中的环境：**按项目**存在 `.trequest/state.json`（`ProjectLocalState.selectedEnvironmentID`，`.trequest/` 已 gitignore，不进 Git）；没有记录或存着的环境已被删 → 「无环境」（不自动改选别的环境）。App 切换环境即写盘，打开项目时恢复。同文件还存 `contextVariables` 与批量运行配置草稿 `runnerDraft`（`RunnerDraftState`：集合 / 勾选请求 id / 环境 / 并发 / 首错即停；没打开过批量运行面板时 `runnerDraftInitialized == false`，改草稿字段也不写键，旧 state.json 形状不变）。
- 环境编辑器：菜单「环境 → 管理环境…」打开独立窗口（`EnvironmentManagerView`）；左侧环境列表 + 新建 / 重命名（alert 输入）/ 删除（先确认），右侧复用 `KeyValueEditor` 编辑变量表；结构操作立即写盘，变量表编辑 0.5s 防抖写盘（关窗 / 换项目时 `flushEnvironmentSaves()` 立刻落盘）。
- 菜单「环境」：`无环境` + 动态环境列表（Toggle 打勾当前环境）+「管理环境…」。

**App 接线（`feat/vars-ui` 已落地）**：`AppModel.startSend` / `startSSE` / 历史重放按请求 id 取 `collection.inheritance(forRequestID:)` 传给 `RequestExecution.prepare(inheritance:)`（找不到 = 不传）；`draftVariableHint` 的 `diagnose` 与 `preparedDraft()` 同；`startRunner` 传 `Runner.execute(inheritances:)`。编辑 UI：环境变量表与请求「变量」tab（`keyTitle` 变量、`draftVariables` 自动保存）开启 `KeyValueEditor(supportsSecret: true)`（私密列 + `SecureField`）；集合标题右键「集合设置…」/ 分组标题右键「分组设置…」打开 `ScopeSettingsView`（变量 / 默认请求头 / 默认认证三分段，保存走 `saveCollectionSettings` / `saveGroupSettings` → `applyCollectionChange` 可撤销 + `ProjectStore` 自动拆分 secret）；请求「认证」tab 在自身 `auth == .none` 时显示继承来源小字（`inheritedAuthSummary(for:)`）；请求「变量」tab 顶部「请求级覆盖」编辑 `timeoutOverride` / `redirectPolicyOverride`（非法输入不写、内联提示）。secret 真值只落本机 `.trequest/secrets.json`，重开由 `listEnvironments()` / `listCollections()` 按条目 id 回填。**留给后续**：全局变量与变量自动补全尚未做。

## 10. 请求历史（M1 落地）

**存储位置**：项目的 `.trequest/history/history.json`。`.trequest/` 一直在自动生成的 `.gitignore` 里，所以历史**不进 Git**（PRD「保存请求历史（历史缓存不走 Git）」）。

**格式**：单个 JSON 文件 `{ "schemaVersion": 1, "entries": [RequestHistoryEntry, ...] }`，条目按时间倒序（新 → 旧）；编码沿用 `JSONCoding`（格式化、键排序、ISO8601 日期、不转义斜杠）。每条 `RequestHistoryEntry`：

- `id`、`timestamp`、`method`、`url`（发送时的原 URL，可能含 `{{变量}}`）、`finalURL`（变量解析 + query 合并后实际发出的 URL；准备失败为 nil）；
- `request`：**发送那一刻的 `APIRequest` 快照**（URL / 参数 / 请求头 / 请求体 / 认证引用）——「载入到编辑器」与「重新发送」都用它，不是编辑中草稿的后续状态；**不含保存的响应示例**（`examples` 在构造 / 解码时清空，见 §16）；
- `environmentID` / `environmentName`、`statusCode`、`durationMs`、`byteCount`、`errorMessage`；
- `responsePreview`（响应文本预览，最多 **4096** 字符）+ `responseContentType`；
- `requestBodyInfo`（可选新键，旧条目没有 → nil）：请求体快照瘦身标记——`truncated`（快照不完整）、`bodyByteCount`（原始字节数）、`binaryStripped`、`binarySHA256`、`fieldsTrimmed`（64 KB 上限触发时其它字段被裁）。

**请求快照大 body 瘦身（`RequestHistorySlimming`，构造条目 / `save` 时执行，幂等）**：raw 文本 > **4 KB** 只存前 4 KB 预览（UTF-8 不劈字符）；form / multipart 字段总长 > **8 KB** 截到 8 KB 内（保留字段条数）；GraphQL `query` / `variables` 各 > **4 KB** 截断；**binary（base64）数据一律不存**——快照里留 `.binary(base64: "")` 占位 + `bodyByteCount` + `binarySHA256`；`.binaryFile` 引用保留 + 记字节数 / sha256；单条编码后 JSON 上限 **64 KB**（超了依次裁响应预览 / 脚本 / body / 头·参数值 / 错误信息 / 条数 / 名称·URL·断言，标 `fieldsTrimmed`）。小 body 原样、`requestBodyInfo` 为 nil（旧 JSON 字节不变）。`load()` 不改旧条目；旧版本留下的大 body 条目在下次 `save()` 时被瘦身。**重放语义**：`truncated == true` 时 App 禁止直接「重新发送」（`replayHistoryEntry` 返回 false + 提示，`HistoryView` 按钮禁用 + 橙色提示条），不会在用户不知情时发出被截断的 body 或空二进制；「载入到编辑器」仍可用（只载入预览 / 引用并提示补全）。

**脱敏（审计 M2，见 §12）**：请求快照里敏感请求头（`Authorization` / `Proxy-Authorization` / `Cookie` / `X-Api-Key` 等，敏感名按「非字母数字切段、任意段命中敏感词表」判定）的值、`url` / `finalURL` 里敏感 query 参数的值、URL userinfo 密码，在**构造条目时**就替换成 `••••`（`HistoryRedaction`）；`RequestHistoryStore.load()` / `save()` 也各过一遍（旧明文历史读出即脱敏、再写盘即清掉磁盘明文）。**重放语义**：`.trequest/history/history.json` 里没有凭据可带 —— `RequestHistoryEntry.replayRequest` 去掉脱敏占位符头 / query 项（重放不带旧 Authorization，由凭证引用 / 环境变量补）；`RequestPreparer` 也会跳过值为 `••••` 的敏感头并记 warning。请求体、响应预览（只是响应体文本、不含响应头）不脱敏。历史目录 0700、`history.json` 0600。

**不存完整响应体，也不存响应头**：`responsePreview` 由 `RequestHistoryPreview.make` 从落盘文件生成——只读前 4 KB（`previewByteLimit`）；空 body / 二进制（NUL / 控制字符）/ 非法 UTF-8 一律 nil，文本在 4 KB 前缀上解码再按 `Character` 截断到 4096 字符（大响应体不会被整段读进内存）。

**上限与文件大小**：`RequestHistoryStore` 默认最多保留最近 **200** 条（`defaultLimit`），`append` / `save` 超出丢最旧。因为每条只有请求快照（大 body 已按上面的规则瘦身）+ ≤ 4 KB 预览 + 元数据、单条编码后 ≤ 64 KB，文件大小有上界（一般几百 KB 量级），不会随响应体大小、请求体大小或使用时长无限增长。

**读写容错**：原子写（同目录临时文件 + `replaceItemAt`，同 `ProjectStore`）；`load()` 在文件缺失 / 损坏 / 结构不对时回退空数组，`{schemaVersion,entries}` 和裸数组都认，逐条解码（坏的 / 非对象的条目跳过，好条目保留），回读按时间倒序；条目自定义 `init(from:)` 容忍缺字段 / 坏值（缺 `request` 时用顶层 `method` / `url` 兜底合成）。

**App 行为**（`AppModel` + `HistoryView`）：

- **记录**：发送成功（任意 HTTP 状态码）/ 网络失败 / 请求准备失败都记一条，用发送那一刻的请求快照；成功记状态码 / 耗时 / 大小 / 最终 URL / 环境 / 响应预览，失败记 `errorMessage` + 墙钟耗时；**取消不记**。历史写失败只在 `message` 里提示（「历史记录写入失败：…」），不打断发送流程。
- **入口**：菜单「显示 → 显示历史…」（⇧⌘H）打开独立窗口（`HistoryWindow` + `HistoryView`，写法同 `EnvironmentManagerWindow`）——侧栏保持集合树不动，不挤占多选集合树的空间。左侧时间倒序列表（方法 / URL / 状态码胶囊 / 耗时 / 环境 / 时间）+ 搜索框（⌘F，按方法、URL、状态码、环境、错误信息过滤）；右侧请求快照 + 响应摘要。
- **重新发送**：用当前环境重新准备并发送历史里的请求快照，不改动当前草稿，结果写进主窗口响应区并照常记一条新历史（置顶）。
- **载入到编辑器**：把快照作为**新请求**（新 UUID、重名自动编号）加进当前集合（主选中所在集合 → 第一个集合 → 新建「默认集合」），写盘、可 ⌘Z 撤销，并选中它。
- **删除 / 清空**：右键或底部按钮删单条；「清空历史」先弹确认再删 `history.json`。`private(set) var historyEntries` 只在写盘成功后更新。

## 11. 请求体编辑器（M1 补齐）

草稿请求体由 `AppModel` 直接按类型持有编辑缓冲，不再有「原样保留 / 不可编辑」的特殊分支：

- `draftBodyKind`：无 / JSON / 文本 / 表单 / multipart / 二进制（`DraftBodyKind`）；`draftBody()` 把当前类型转回 `RequestBody`，空内容一律按 `.none`。
- raw 类：`draftBodyText`（JSON 与文本共用）+ `draftTextContentType`（文本类型 Content-Type，默认 `text/plain` 可改；JSON 固定 `application/json`）。
- 表单：`draftFormItems`（`[KeyValueItem]`，复用 `KeyValueEditor`；禁用 / 空字段名的行也保存，发送时由 `BodyEncoder` 只取启用且字段名非空的）。
- multipart：`draftMultipartParts`（`[DraftMultipartPart]` 编辑器行：文本 / 文件、字段名、值或文件路径、可选 Content-Type）；`DraftMultipartPart.multipartPart` 把 Content-Type 空白归 nil，交给 `BodyEncoder` 按扩展名猜。没有填完的行照常保存，发送时由编码器按实际内容处理（文件不存在报「multipart 文件不存在：<路径>」）。
- 二进制：`draftBinaryBase64` + 会话内文件名 `draftBinaryFileName`、内联错误 `draftBinaryError`、读取中 `draftBinaryLoading`、文件引用 `draftBinaryFileRef`（`.binaryFile` 引用不可用时保留原引用，保存不丢）；`loadBinaryFile(at:)` 在 `Task.detached` 后台线程读盘转 base64，单文件上限 **20 MB**（保存时 ≥ 16 KB 外置到 `.trequest/files/<sha256>.bin`、集合 JSON 只写引用；< 16 KB 内联 base64），空文件 / 读不了 / 超限只设内联错误、不动已有内容。

切换类型不清空其它类型的缓冲（切回去内容还在）；所有草稿字段改动走 `RequestEditorView` 的 `onChange` → `scheduleAutosave()`。载入已有请求时 `loadDraftFromSelection` 用 `BodyEditorSupport.kind(for:)` 判定类型（raw 按 Content-Type 是否含 `json` 分到 JSON / 文本，文本类型保留原 Content-Type）并把数据填进对应缓冲。

纯逻辑在 `TRequestApp/BodyEditorSupport.swift`（`DraftBodyKind`、`DraftMultipartPart`、`BodyEditorSupport`：类型映射 / 二进制读文件 / 字节数格式化 / multipart 行内联提示）；界面在 `TRequestApp/BodyEditorViews.swift`（`MultipartBodyEditor`：行编辑 + `NSOpenPanel` 选文件；`BinaryBodyEditor`：选文件 / 更换 / 清除 / 文件名与大小显示）与 `RequestEditorView.swift`（类型分段选择器 + JSON 工具条 / 文本 Content-Type 输入框）。单测在 `Tests/TRequestAppTests/BodyEditorAppModelTests.swift`。


## 12. 安全基线（2026-12-30 安全审计加固）

本机开发者自用 + 可能导入他人共享的项目 / cURL 的威胁模型下的加固约定（逐条实现位置与测试见 CHANGELOG「安全加固」与 `docs/SECURITY.md`）：

| 面 | 约定 | 实现 |
|---|---|---|
| 请求头 | 头名必须是 RFC 7230 token；头值禁 CR / LF / 控制字符。解析后统一校验（手写头、环境变量 / 脚本 `env.set` / `{{cred}}` 展开、认证注入、编码器 `Content-Type`），非法**跳过**并记 `RequestPreparation.warnings`；脚本 `setHeader` 直接报错；cURL `-H` 记 warning 忽略 | `HTTPHeaderValidation`、`RequestPreparer`、`ScriptEngine`、`CurlParser` |
| URL 协议 | 只允许 `http` / `https`（`HTTPURLPolicy.allowedSchemes`；以后加 ws / wss 只改这一处）。准备阶段、`HTTPClient.send`、重定向三处都校验；cURL 导入给 warning | `RequestPreparer`、`HTTPClient`、`HTTPRedirectSecurity`、`CurlParser` |
| 重定向 | 非 http(s) 目标不跟随（3xx 原样交回）；跨 origin（host / 端口 / 协议变了，含 https→http 降级）剥离 `Authorization` / `Proxy-Authorization` / `Cookie`；同源保留（URLSession 会清掉凭据头，由初始请求补回） | `HTTPRedirectSecurity` |
| 历史 | 敏感头值 / 敏感 query 值 / userinfo 密码 → `••••`（构造 + load + save 三处幂等）；请求体与响应预览不脱敏；重放 / 载入编辑器用 `replayRequest`（去掉占位符头 / query，App 已接），`RequestPreparer` 兜底跳过 `••••` 并 warning | `HistoryRedaction`、`RequestHistoryEntry`、`RequestHistoryStore` |
| 本地文件权限 | `.trequest/` 目录 0700、其下文件 0600（含 `state.json`、`history/history.json`、`cache/` 响应体与请求体）；旧权限在 `loadProject` / 历史读写时顺手修正（`hardenTree` 不跟随符号链接）；`$TMPDIR` 的响应 / 请求体缓存目录 0700、文件 0600；Git 跟踪文件保持默认 umask | `SecureFilePermissions`、`ProjectStore`、`RequestHistoryStore`、`ResponseBody`、`BodyEncoder`、`HTTPClient` |
| multipart | `Content-Type` / 字段名 / 文件名净化（截到第一个 CR/LF、去掉控制字符、引号与反斜杠转义）；路径为空 / 含 NUL / 是目录报 `invalidFilePath`；项目外文件（含 `../`、软链外指）列进 `RequestPreparation.externalFilePaths`（路径规范化 + 字节数 + 字段名），Core **只报告不阻止**；App 发送前弹确认（列出路径 / 大小 / 字段名，**默认按钮「取消」**，取消则不发送、不记历史）；cURL `-F @绝对路径/..` 给 warning | `BodyEncoder`、`RequestPreparer`、`CurlParser`、`AppModel.presentExternalFileAlert` |
| 脚本沙箱 | 超时保护不可用 / 设不上 → **拒绝执行**（fail-closed，`ScriptLimits.requireTimeoutEnforcement` 默认 true）；源码长度 200 KB 上限；日志条数 / 单条 / 总长上限；`require` 仅 6 个内置模块白名单（其它名字抛错），摘要 / HMAC 输入 4 MiB、JSONPath 输入 8 MiB、randomBytes 1 MiB 上限；无堆内存上限（JSC 无公开 API，接受；中期走 XPC / 子进程隔离） | `ScriptEngine`、`ScriptLimits`、`ScriptTimeoutEnforcer`、`ScriptStdlib` |
| 依赖 | AppUpdater 用 `exact: "0.2.0"` 钉死 + `Package.resolved`；AppWatchdog / AppHelper 用 `from: "0.1.0"` + `Package.resolved`；升级须人工改版本并 resolve（拉包走代理） | `Package.swift` |
| 仓库卫生 | 仓库根 `.gitignore` 含 `.trequest/` | `.gitignore` |

**已知接受 / 待产品决策**（审计里的 L4 / L5 / L6 与其它取舍）：
- **L4** 凭证仓库主密钥读出后常驻进程内存（`KeychainMasterKeyProvider.cachedKey`，不 zeroize）、`AfterFirstUnlockThisDeviceOnly`：本机单用户工具，接受；加固方向是锁屏 / 空闲清缓存或改 `WhenUnlockedThisDeviceOnly`。
- **L5** 响应体落盘无大小上限（磁盘 DoS）：待加可配置上限（默认如 512 MB，超限取消并报错）。
- **L6** cURL `-u user:pass` 转成明文 `Authorization: Basic` 头写进项目 JSON：模型里没有存凭证真值的位置，解析器与「复制为 cURL」都有中文警告；待产品决策（导入时提供「改为新建凭证引用」快捷动作）。
- ATS 全局放开（`NSAllowsArbitraryLoads`，API 调试工具必需）、发布签名不公证、`URLSession` 会话内自动 cookie（待确认是否期望工具语义）、`URLSession` 自身在跨域重定向时也会剥 Authorization（我们另有应用层兜底）。

## 13. SSE 请求（Server-Sent Events，第一版已落地）

**范围**：一条请求可以把模式设成 SSE（`APIRequest.requestMode = .sse`，`TRequestCore/Models/RequestMode.swift`）。除了「响应怎么收 / 怎么展示」，其它照旧：还是 HTTP 方法（约定 GET，不强制改）、照样走 URL / 请求头 / 变量解析 / 凭证注入 / 请求头校验 / 前置脚本。第一版**不发送请求体**、**不执行后置脚本与声明式断言**、**不落盘**。

**模型**：`RequestMode: String` = `http`（默认）/ `sse`。缺字段 / 类型不对 / 未知值解码回退 `.http`；`.http` 编码不写 `requestMode` 键（旧项目 JSON 字节不变），`.sse` 写 `"requestMode": "sse"`；`schemaVersion` 不变。请求体（如果原先有）原样留在模型里，SSE 发送时忽略、切回 HTTP 还在。

**解析器**（`TRequestCore/SSE/SSEParser.swift`，纯逻辑、可单测）：按 WHATWG HTML「server-sent events」规范增量解析字节流——`feed(Data) -> [SSEEvent]`、`finish()` 丢弃未完成块。字段：`event`（缺省 `"message"`；空行派发后重置）、`data`（多行用 `\n` 连接；data 缓冲为空不派发；`data:` 空值派发空 data）、`id`（含 NUL 忽略；空值重置 last event ID；跨事件保留）、`retry`（纯 ASCII 数字 → 毫秒，非法忽略；不派发事件但会更新 `retryMilliseconds`）；`:` 开头注释忽略；未知字段忽略。行尾 `\r\n` / `\n` / `\r`（`\r\n` 跨 chunk 正确算一个换行、`\r\n\r\n` 只派发一次）。UTF-8 按字节缓存整行、行尾解码，多字节字符被 chunk 边界劈开也安全。事件带 `receivedAt`（注入时钟，单测可固定）。

**防 DoS 上限**（`SSEParser.Limits`，默认 `maxEventDataBytes = 1 MB`（data 缓冲含行间换行）、`maxLineBytes = 256 KB`）：单事件超限或单行超长 → 清空缓冲、跳过这个事件块直到下一个空行，`skippedEventCount += 1`，后续事件正常；`SSEClient` 以 `.skippedEvent(totalSkipped:)` 通知界面。

**客户端**（`TRequestCore/SSE/SSEClient.swift`）：`SSEClient(configuration:redirectPolicy:limits:)` + `stream(_ preparation:, timeout:, redirectPolicy:) -> AsyncThrowingStream<SSEStreamEvent, Error>`，元素 `.opened(SSEConnectionInfo(statusCode:headers:finalURL:))`（2xx 响应头）→ `.event(SSEEvent)`…，`.skippedEvent` 按需穿插。

- 准备工作复用 `RequestPreparer` / `RequestExecution.prepare` 的 `RequestPreparation`（变量 / 认证注入 / 头校验都已完成）；`SSEClient.addingDefaultAccept` 在用户没写非空 `Accept` 时补 `Accept: text/event-stream`（手写的不覆盖）。
- `URLSessionDataDelegate`：`didReceive response` 检查状态码（2xx → 产 `.opened`；非 2xx → 最多读 `errorBodyByteLimit = 4 KB` 错误体，抛 `SSEClientError.unexpectedStatus(statusCode:contentType:bodyPreview:)`，`bodyPreview` 压空白截 300 字符）；`didReceive data` 喂 `SSEParser`；`didCompleteWithError` 正常结束（`finish()`）或抛错（取消映射 `CancellationError`）。重定向沿用 `HTTPRedirectSecurity`（`.none` 不跟；跨 origin 剥凭据头）。
- **不落盘**：事件走流式回调，不写 `ResponseBody` 文件、不进历史（无响应体预览 / 字节数）。内存上限 = 单事件 1 MB × 界面保留条数（见下）。
- **取消**：`AsyncThrowingStream.onTermination`（消费任务取消 / 流被释放）→ `URLSessionDataTask.cancel()` + `session.invalidateAndCancel()`，连接立刻断开。
- **超时**：`timeout` 映射 `URLRequest.timeoutInterval`（空闲超时：等响应头、或连接建立后多久没有收到任何字节）。
- `preparation.bodyFile != nil`（落盘的大请求体）直接抛 `SSEClientError.streamingBodyUnsupported`，不发请求。

**界面保留上限**（`TRequestCore/SSE/SSEEventBuffer.swift` + `TRequestApp/SSEPanelSupport.swift` 的 `SSEModelLimits`）：界面最多保留最近 **500** 条事件、保留事件的 `data` 总字节 ≤ **2 MB**，超出从最旧开始挤掉（至少留最新一条）；`totalEventCount` / `droppedEventCount` 另计。事件详情最多显示 8,192 个字符（超出提示截断），列表一行预览 ≤ 120 字符。清空按钮只清界面缓冲，不断连接。

**App 接线（`AppModel` + `TRequestApp`）**：
- 草稿 `draftRequestMode`（随 0.6s 自动保存进集合；载入 / 重置同步）。`send()` / `replayHistoryEntry` 按请求的 `requestMode` 分流：`.http` → `startSend`（原逻辑）；`.sse` → `startSSE`。
- `startSSE` 复用发送编排：`sendGeneration` 代次 + `finishSSEAttempt`（所有收尾分支先校验代次，迟到的流回调一律丢弃）、一次发送一个 `CredentialCache`、后台 `RequestExecution.prepare`（前置脚本照跑；前置中止 / 准备失败 → `failed` + 失败历史）、项目外文件确认（SSE 不带请求体，通常为空）。**不发送请求体**（发送前 `requestForSend.body = .none`）。
- 状态发布到 `@Published private(set) var sseStream: SSEStreamState?`：`phase`（`connecting` 连接中 / `open` 在线 / `closed` 已结束（服务器关流）/ `failed` 出错 / `stopped` 用户停止）、`statusCode` / `headers` / `finalURL`、`events`（`SSEEventBuffer`）、`totalEventCount` / `droppedEventCount` / `skippedEventCount`、`errorMessage`、`startedAt` / `endedAt`。失败文案在 `sseStream.errorMessage`（不写 `responseError`）。
- 进行中 `isSending = true`（禁止并发发送）；`cancel()` / ⌘. 在 SSE 活跃时等价 `stopSSE()`（取消任务、`stopped`、保留已收事件、不记历史）；`abortInFlightSend()`（切选中 / 换项目 / 重置草稿）取消任务并清 `sseStream`；普通 HTTP 的 `startSend` 清掉旧 SSE 状态；`clearSSEEvents()` 清事件与计数。
- **历史**：流正常结束或失败各记一条 `RequestHistoryEntry`（请求快照带 `requestMode: .sse` + 状态码 / 耗时 / 错误 / `finalURL` / `responseContentType`；`byteCount` 与 `responsePreview` 留空——事件流全文不落历史）；用户停止 / 切走取消不记（与 HTTP「取消不记」一致）；重放 SSE 历史照样走 SSE。
- **UI**：`RequestEditorView` 请求名旁 HTTP / SSE 分段；SSE 模式隐藏「请求体」tab 并显示模式说明（不发送请求体、不落盘、不跑后置脚本 / 断言）；`ResponsePanelView` 在 `sseStream != nil` 时整个响应区换成 `SSEStreamView`（状态行 + 事件列表 + 详情 + 停止 / 清空）；工具栏按钮与菜单在 SSE 模式下是「连接 / 停止」（⌘↩ / ⌘. 不变）。
- **未做 / 待后续**：自动重连（`retry` / `Last-Event-ID` 只解析不重连）、后置脚本 / 断言对 SSE 的求值、事件过滤 / 搜索、请求体、响应头 tab、事件另存。

## 14. 命令行批量运行器（CLI，`trequest run`，0.3 已落地）

**目标**：给 CI / 脚本用的无界面批量运行器；复用批量运行窗口同一套 Core（`Runner.execute`、`RequestExecution` 脚本 / 断言、`RunnerDataSource`、`JUnitReportExporter` / `RunnerJSONExporter`、`RunnerStats`），不重写执行逻辑。

**分层**：

- `TRequestCore/CLI/CLIArguments.swift`（纯逻辑，不碰磁盘）：`CLIExitCode`（0 通过 / 1 有失败或取消 / 2 用法或环境错误 / 3 内部错误）、`CLIUsageError`、`CLIRunOptions`（`run` 的全部选项）、`CLIParsedCommand`（`.run` / `.help(.general|.run)` / `.version`）、`CLIArgumentParser`（`parse(arguments:)`、`parseRun(_:)`、帮助文本 `helpLines(_:)`）与 `CLIVersionInfo`（读 `Info.plist` 的版本 / build，裸二进制回退「开发构建」）。规则：`--flag value` 与 `--flag=value` 都支持；`--` 之后一律位置参数；单值选项重复出现报错；`--request` 可重复并支持逗号分隔；`--env` 与 `--no-env`、`--quiet` 与 `--verbose` 互斥；`--concurrency` 1–32；`--timeout` 正数；`--help` / `-h` 优先于其它参数错误。
- `TRequestCore/CLI/CLIOutput.swift`：`CLIText`（CJK 宽字符宽度估算 `displayWidth` / `padRight` / 耗时与百分比格式）、`CLIProgressFormatter`（逐项一行 `✓/✗/–/! 名称 (123 ms) [状态码]`，`--verbose` 追加断言明细与错误详情；ANSI 颜色仅在 `isTTY && !--no-color` 时输出）、`CLISummary`（总数 / 通过 / 失败 / 跳过 / 取消、成功率（通过 / 执行）、平均 / p70 / p95、状态码分布、错误分类、最慢 3 项）。
- `TRequestCore/CLI/CLIRunner.swift`：`CLIContext`（stdout / stderr 输出闭包（内部锁串行化）+ `isTTY` + 可注入的凭证来源 `credentialProvider` 与 `httpClientFactory`；`standard(isTTY:installSignalHandlers:)` 写标准输出 / 错误）、`CLIRunner.run(arguments:context:)`（async，单测入口）与 `CLIRunner.runSync(arguments:context:)`（可执行入口：信号处理在 `context.installSignalHandlers` 为真时把 SIGINT / SIGTERM 转成取消承载 `Runner.execute` 的 Task，运行器把未完成项记为 `cancelled`，退出码 1）。
- `TRequestApp/CLIEntry.swift` + `TRequestApp.swift` 的 `TRequestLauncher.main()`：第一个参数是 `run` / `--version` / `--help` / `-h` / `help` / `version` 时走 `CLIRunner.runSync` 并 `exit(code)`——不建 `NSApplication`、不加载 SwiftUI 场景；其余（无参数 / Finder 的 `-psn_…` / Xcode ⌘R 的调试参数 / `--self-test`）返回 `nil` 交回原启动路径（`--self-test` → `SelfTestEntry`，否则 `TRequestApp.main()`）。

**运行流程（`CLIRunner.execute`）**：

1. 校验项目路径：必须存在、是目录、有 `project.json`（否则退出码 2）；`ProjectStore.loadProject` 失败（如 `project.json` 损坏）→ 3；`store.warnings` 打到 stderr。
2. 选集合：`--collection` 按名称或 id 精确匹配（多个同名全选；找不到 → 2）；否则全部集合。按 `RunnerRequest.flatten(collection)` 保持集合树顺序展平；`--request` 按「请求名 / 完整路径名（分组 / 请求）/ 请求 id」过滤（保持树顺序、去重）；过滤后为空 → 2。
3. 选环境：`--no-env` → 无环境；`--env` 按名称或 id 精确匹配（找不到 → 2）；都没给 → `.trequest/state.json` 的 `selectedEnvironmentID`（已不存在 → 无环境）。`initialContext` 取同一份 state 的 `contextVariables`（与图形界面恢复的一致）。
4. 数据源：`--data` 按扩展名 `.csv` / `.json` 解析，其它扩展名看首个非空白字节是不是 `[` 判别；文件缺失 / 是目录 / 读取失败 / > `RunnerDataSource.maxBytes`（4 MB）/ 解析错误 / 0 数据行 → 2。
5. `RunnerConfiguration(concurrency:perRequestTimeout:stopOnFirstFailure:)`（缺省 4 / 60 秒 / false）；`inheritances` 按每项所属集合 `collection.inheritance(forRequestID:)` 取。
6. 凭证：默认真实用户级仓库 `CredentialVault(defaultDirectoryURL, KeychainMasterKeyProvider())` + `CredentialCache(_, tokenService: CredentialTokenService(store:))`，运行前对引用到的凭证 `refreshTokens(for:)`；`scriptCredentialProvider` 走同一个 cache。单测注入内存 vault（不碰 Keychain）。
7. `HTTPClient(storageDirectory: 本轮临时目录)`；`bodyStorageDirectory` 同目录；**`cookieJar: nil`（默认无状态，不读不写 `.trequest/cookies.json`）**；进度回调按 `CLIOutput` 打 stdout（`--quiet` 时不传回调，只打汇总）。
8. 汇总打到 stdout；`--junit` / `--json` 原子写（自动建父目录），写失败 → stderr + 退出码 3。
9. 退出码：`report.cancelled || stats.failed > 0 || stats.cancelled > 0` → 1（跳过不算失败）；否则 0。临时目录在结束时删除。

**限制 / 未做**：`--verbose` 之外不提供机器可读进度流；不支持 Cookie Jar 选项（命令行固定无状态）；发版包是 App Sandbox 构建，命令行读写用户目录受沙盒限制（CLI 随 `.build/debug/TRequestApp` / `build-app.sh` 的非沙盒本地构建使用）。

## 15. 界面文案本地化（i18n：zh-Hans + en，0.3 已落地）

> 完整规则、英文术语表、覆盖范围与未抽部分在 **`docs/I18N.md`**；这里只记机制要点。

- **文件**：`Sources/TRequestApp/L10n.swift`（`AppLanguage` + `L10n`）。`AppLanguage`：`.system` / `.simplifiedChinese`（`"zh-Hans"`）/ `.english`（`"en"`），存 `UserDefaults` 键 `appLanguage`（默认 `.system`，缺省 / 未知值回退）。
- **生效语言**：测试 override（`setLanguageOverride(_:)` / `setEffectiveLanguageOverride(_:)`）> 显式设置 > `.system` 看 `Locale.preferredLanguages.first`（以 `zh` 开头 → 简体中文，其余 → 英文）；结果进程内缓存，设置 / override 变化时失效。
- **文案表**：调用点即表，不建 key 文件 / `.strings` 资源：`L10n.t("中文", "English")`；插值 `L10n.t("已清空 \(n) 条", "Cleared \(n)")`；`String(format:)` 用 `L10n.tf(zh, en, args...)` 或 `String(format: L10n.t(...), ...)`。`CommandMenu` 等只吃 `LocalizedStringKey` 的 API 用 `LocalizedStringKey(L10n.t(..))`。
- **切换刷新**：`L10n.language` setter 写 UserDefaults + 发 `tRequest.languageDidChange` 通知（值真的变了才发）；`AppModel` 有 `@Published var appLanguage` 并在 `init` 里监听该通知 → `syncLanguageState()`（同步 `appLanguage` / 未打开项目占位标题 `projectName` / 撤销重做菜单标题）。观察 AppModel 的 SwiftUI 视图（主窗、设置窗、`.environmentObject(model)` 注入的辅助窗、sheet）自动重算；`HelpView`（无 model、`items` 是 `let`）重开生效；已生成存下的 `message` / 状态消息不重写。
- **设置窗**：`SettingsView.languageSection`（AppWindows.swift）「语言」区 Picker → `model.setAppLanguage(_:)`。
- **纯逻辑 Support 也走 L10n**：`GitErrorText`、`GitTimeFormat`、`GitDiffSupport`、`ImportExportSupport`、`ImportExportError`、`RunnerSupport`、`SSEPanelSupport`、`WebSocketSupport`、`ScriptEditorSupport`、`HistoryFormatting`（英文下日期格式 locale 用 `en_US_POSIX`）。用计算属性而不是 `static let`，避免语言在首次访问时被定死。
- **约定**：新增 / 修改面向用户的文案必须 `L10n.t(zh, en)` 双参齐全（不得裸写中文）；中文参数保持原文；`request` / `collection` / `environment` / `credential` / `history` / `runner` 等术语按 `docs/I18N.md` §4 统一。
- **测试**：`Tests/TRequestAppTests/L10nTests.swift`（解析 / override / 缓存 / 通知 / 格式化 / 设置读写 / AppModel 联动）；会断言界面文案的 App 测试在 `setUp` 里 `L10n.setLanguageOverride(.simplifiedChinese)` 固定中文（不依赖宿主语言）。
- **未抽**：`TRequestCore` 的错误 / 警告 / 校验文案（App 层 `describe(error)` 落回 Core 的中文 `localizedDescription`）、`AppUpdaterUI` 的更新区文案——后续单独做。

## 16. 保存响应示例（saved examples，0.3 已落地）

类似 Postman 的 saved example：把一次真实 HTTP 响应存成**文本快照**，跟着请求写进 `collections/<id>.json`（随项目 Git 同步），用于 API 文档 / 回归对照 / 离线查看。Core 在 `Sources/TRequestCore/Examples/`，App 侧 `ResponseExampleSupport.swift` + `AppModel.swift` 的「保存的响应示例」小节 + `ResponsePanelView.swift` 的「示例」tab。

**模型**：`APIRequest.examples: [ResponseExample]`（非可选数组、默认空；空数组编码不写 `examples` 键 → 旧项目 JSON 字节不变；解码缺字段 / 类型不对 → 空数组，坏条目逐条跳过——`LossyResponseExample`：不是对象、或既没有 `name` 也没有 `savedAt` 的对象丢掉，其它缺字段回退默认值）。`ResponseExample`（`Codable` / `Equatable` / `Hashable` / `Sendable`）：`id`、`name`（可重复、不强制唯一；默认名「示例 N」/「Example N」由 App 的 `ResponseExampleSupport.defaultExampleName` 取最小未占用编号）、`savedAt`、`statusCode`、`statusText?`（常见码英文原因短语）、`headers: [ResponseExampleHeader]`（只留非敏感头，按名字不区分大小写排序）、`omittedSensitiveHeaderCount`、`contentType?`、`bodyKind: ResponseBodyKind`（`.text` / `.json` / `.html` / `.xml` / `.image` / `.binary`；`ResponseBodyKind` 为此加了容忍解码的 `Codable`）、`bodyText`、`bodyTruncated`、`bodyByteCount`、`durationMs?`、`requestMethod?`、`requestURL?`（经 `HistoryRedaction.maskURL` 脱敏）。写盘只写有意义的键（nil / 0 / 空数组 / false 不写）。

**构造**（`ResponseExampleBuilder.make(from:name:requestMethod:requestURL:savedAt:id:display:limits:)`，纯逻辑）：
- **正文只存文本前缀**：文本类（text / json / html / xml）用 `ResponseBody.readPrefix(maxBytes: maxBodyBytes)` 只读前 16 KB（不整份进内存，`totalBytesRead` 可验证），`ResponseBodyDisplay.decodeUTF8Prefix` 去掉末尾不完整 UTF-8 序列再解码（不劈中文）；`bodyByteCount` = 原始响应体总字节数，`bodyTruncated = 存的字节 < 原始字节`；前缀不是合法 UTF-8 → 按二进制占位。
- **二进制 / 图片只存元信息**：`bodyText = ""`、`bodyKind` 保留 `.image` / `.binary`、`bodyByteCount` 记原大小，不存字节。
- **敏感响应头不存**：头名命中 `HistoryRedaction.isSensitiveName`（`Set-Cookie` / `Authorization` / `X-Api-Key` / `X-Auth-Token` / `Cookie` …）**整条丢弃**（名字和值都不写），只记 `omittedSensitiveHeaderCount`；其余头保存原值。
- **请求快照**：`requestMethod` + `requestURL`（`maskURL`：敏感 query 值、userinfo 密码 → `••••`）。

**上限**（`ResponseExampleLimits`，阈值写死一处）：`maxBodyBytes` 16 KB、`maxExamplesPerRequest` 20 条、`maxTotalBytesPerRequest` 100 KB（按 `JSONCoding.encode(examples)` 的项目 JSON 字节数算，含缩进）。**超限策略：淘汰最旧的**（`ResponseExampleManager.add`：先把新示例正文按 16 KB 收口（截了标 `bodyTruncated`、`bodyByteCount` 至少记截前大小），追加到末尾，然后按 `savedAt` 升序（相同按下标靠前先淘汰）删到条数与总字节都合规；**刚新增的那条永不淘汰**，即使它自己就超 100 KB；撞 id 时给新示例换新 id）。返回 `ResponseExampleAddOutcome`（新数组 / `added` / `evictedCount` / `totalBytes`），App 据此提示「已自动淘汰最旧的 N 条」。`remove(id:)`（不存在原样返回）、`rename(id:name:)`（去空白后空名 / 不存在返回 nil，允许重名）。

**历史不带示例**：`RequestHistoryEntry` 的请求快照构造与解码都把 `examples` 清空（示例不是重放快照的一部分，也不计入历史条目 64 KB 上限）。

**App 接线**：
- `AppModel.draftExamples`（草稿副本，与 `draftRequest()` / `loadDraftFromSelection()` / `resetDraft()` 同步）、`selectedResponseExampleID`。
- `responseExampleBlockReason`：nil = 可保存；否则给原因（SSE / WebSocket 模式、请求进行中、失败无响应、还没响应、草稿未保存）。`saveDraftResponseExample(name:)` 只在普通 HTTP 响应（含 GraphQL：HTTP + JSON）时可用：用 `response.body` 按需读前缀（不依赖界面已加载的响应文本），`ResponseExampleManager.add` 后经 `applyCollectionChange`（落盘 + 记撤销 + 刷新侧栏）写进请求，`message` 反馈「已保存为示例：名称」；`deleteResponseExample(id:)` / `renameResponseExample(id:name:)` / `selectResponseExample(id:)` 同样走 `applyCollectionChange`；`restore()`（撤销 / 重做）把 `draftExamples` 与集合树同步并清掉失效的选中。
- UI：`ResponsePanelView` 状态行右侧「保存为示例」按钮（`disabled(model.responseExampleBlockReason != nil)` + 悬停原因）；响应区新增「示例」tab（`ResponseTab.examples`）：左侧 `List`（状态码 + 名称 + 大小 · 时间，右键复制正文 / 重命名 / 删除），右侧详情（名称 / 状态 / Content-Type / 大小 / 时间 / 请求行 + 复制正文 / 重命名 / 删除 + 截断与敏感头提示条 + 等宽只读正文或占位 + 可展开响应头）；没响应但存了示例时切到该请求直接落在「示例」tab，新响应到达切回「响应体」；空状态提示「收到响应后可点『保存为示例』」。
- 展示模型 `ResponseExamplePresentation`（`ResponseExampleSupport.swift`，纯逻辑）：`defaultExampleName`、`resolve(examples:selectedID:now:)`（选中缺失回退第一条）、`present(_:now:)`（`statusText` / `sizeText` / `savedAtText` / `requestLine` / 占位与截断 / 敏感头提示），文案全部 `L10n.t` 双语。

**OpenAPI 导出**：`OpenAPIExporter` 的 `responses` 在请求有示例时取**第一条** 2xx、未截断、`bodyKind` 为 `.json` 或 `.text` 且正文非空的示例，写成 `responses[<状态码>] = { description: <示例名>, content: { <application/json|text/plain>: { schema, example } } }`（JSON 示例解析后连同推导出的 schema 一起写，解析失败按字符串写）；其它情况（没有可导出示例 / 被截断 / 非 2xx / 二进制图片 / 空正文）保持原来的 `{"200": {"description": "OK"}}`。OpenAPI 导入器不读响应示例（只做导出展示）。

**测试**：`Tests/TRequestCoreTests/ResponseExampleTests.swift`（20 项：构造 / 16 KB 截断不劈中文 / 只读前缀 / 二进制图片占位 / 敏感头剔除 + URL 脱敏 / 条数・总字节淘汰 / 正文收口 / 重名与撞 id / Codable 容错 / 旧 JSON 字节稳定 / ProjectStore 往返 / 历史剥离 / OpenAPI 导出）；`Tests/TRequestAppTests/ResponseExampleAppModelTests.swift`（19 项：保存成功落盘 + 重开 / 默认命名 / 无响应・发送中・失败・SSE・WebSocket・草稿不在集合 / 20 条淘汰 / 二进制占位 / GraphQL 可保存 / 删除・重命名・选中・撤销重做 / 换请求各自示例 / 展示模型与英文文案）。

## 17. 响应体 JSON 树状视图（0.4，`feat/json-tree` 已落地）

JSON 响应的响应体查看器在 Pretty / Raw 之外多一个「**树状**」显示模式（`ResponseBodyMode.tree`，`rawValue = "Tree"`，分段标题 `title` =「树状」/「Tree」）。JSON 响应的分段是 **树状 | Pretty | Raw**，非 JSON 仍是 Text | Raw；默认仍 **Raw**（不解析，见 §MEMORY 规则 R3），用户主动切「树状」才构建。实现在 App 层：纯逻辑 `Sources/TRequestApp/JSONTreeSupport.swift`、视图 `Sources/TRequestApp/JSONTreeViews.swift`、`AppModel.swift` 的「响应体 JSON 树」小节、`ResponsePanelView.swift` 的 `responseTreeContent()`；测试 `Tests/TRequestAppTests/JSONTreeTests.swift`。零第三方依赖。

**解析器（`JSONTreeParser`，自写字节级递归下降；不用 `JSONSerialization`）**
- **严格 RFC 8259**：键序保留；**重复键**保留（按出现顺序都列成兄弟行，节点 id 是下标路径所以不撞）；数字原文逐字保留（`1.0` / `1e5` / 超长整数不丢精度）；字符串解码 `\uXXXX` 与代理对（高代理后必须跟 `\u` 低代理，未配对报错）；只认 RFC 8259 的 4 种空白；忽略 UTF-8 BOM；嵌套上限 **512 层**（`JSONTreeLimits.maxDepth`，超出报「嵌套层级过深」不爆栈）；错误带 1-based 行列（UTF-16 码元）与说明。
- **非标 JSON 不静默接受**：严格解析失败 → `JSONTreeLenientPreprocessor` 预处理（去 `//` 行注释、`/* */` 块注释、对象 / 数组尾随逗号；字符串字面量内原样保留；非换行字符替换成空格 → 行列号不变）→ 再严格解析一次。成功则 `JSONTreeDocument.isLenient = true`（树顶部显示提示条「非标准 JSON（已按宽松模式解析…）」）；仍失败报宽松解析的错误位置（Position 对得上原文），界面建议切 Raw。**不支持**单引号字符串与无引号键（仍按非法 JSON 报错）。
- **节点预算**：`JSONTreeLimits.maxNodes = 50_000`（含根）。超预算后 `skipValue` 只做语法检查并把省略节点计入 `omittedNodeCount` / 容器 `omittedChildren`（树尾「…还有 N 项未显示（已到节点上限 50,000）」）。其他上限：`maxSourceBytes = 2 MB`、`maxSourceCharacters = 200_000`（沿用 `ResponseBodyDisplay.defaultCharacterLimit`）、`arrayPageSize = 50`、`stringPreviewLimit = 200`、`searchMatchLimit = 2_000`、`defaultExpandRootChildLimit = 20`。

**树模型（`JSONTreeValue` / `JSONTreeDocument`）**
- `JSONTreeValue`：`kind`（object / array / string / number / bool / null）、`scalar`（字符串解码值 / 数字原文 / true·false·null）、`members`（保键序）、`items`、`omittedChildren`。`JSONTreeDocument`：`root` / `nodeCount` / `omittedNodeCount` / `isLenient`。
- 行 id = 下标路径（根 `$`；子 `$/0`、`$/0/2`…；伪行后缀 `#more` / `#omitted`）；可复制 **key 路径**：`$.data.items[0].name`，非标识符键（非 ASCII 字母 / 下划线开头，或不只字母数字下划线）写 `$["a-b"]` / `$["中文"]`，数组 `[i]`、根 `$`。
- `JSONTreeFormat`：容器摘要 `{…} 3 keys` / `[…] 12 items`（空 `{}` / `[]` 不可展开）；叶子预览（字符串转义 + 引号 + 超 200 字符 `…`；数字 / 布尔 / null 原文）；复制值（字符串解码后原样 / 数字布尔 null 原文 / 容器 `compactJSON`：保键序、数字原文、重复键、字符串按 RFC 8259 转义）；双语文案全部 `L10n.t`。

**视图模型（`JSONTreeViewModel`，`ObservableObject`，纯逻辑可单测）**
- 状态：`expandedIDs`、`fullyRevealedArrayIDs`、`rows`（扁平化的可见行 `[JSONTreeRow]`）、`expandedNodeCount`、`searchQuery` / `searchResult`。
- 默认展开：根展开；根直接子项 ≤ 20 个时把第一层容器子项也展开（`defaultExpandedIDs`）。
- 操作：`toggle(id)`（容器行才生效）、`expandAll()`（全树 + 数组全展开，受节点上限）、`collapseAll()`（只剩根）、`revealAll(moreRowID:)`、`setSearchQuery(_:)`（去首尾空白，大小写不敏感匹配对象键名与标量值；只显示命中 + 祖先；路径上的容器强制展开；上限 2,000 命中，超了 `isTruncated`）、`value(forID:)` / `copyValue(forID:)`、`refreshLocalizedRows()`。
- 数组分页：展开的数组在未「显示全部」且超过 50 项时只列前 50 项 + 一行 `.loadMore(remaining:)`（「…还有 N 项（点击展开全部）」）；搜索模式下不分页。节点上限省略的行用 `.truncated(remaining:)`。
- 页脚：`statusText` =「N 个节点 · 已展开 M」（+ 节点上限省略 / 非标准 JSON 标记）；`searchStatusText`（「匹配 N 个」/ 上限提示）。

**AppModel（懒构建 + 代次防竞态）**
- `ResponseTreeState`（`.idle` / `.loading` / `.ready(JSONTreeDocument)` / `.tooLarge(byteCount:)` / `.invalid(line:column:message:)`）、`@Published responseTreeState`、`responseTreeForFile`、`responseTreeGeneration`、单测注入 `responseTreeBuilder`。
- `loadResponseTree()`：非 JSON / 二进制 / 图片忽略；同响应只构建一次；先清 `responseTextView`；原始字节 > 2 MB 同步 `.tooLarge`（不读文件）；否则 `.loading` → `Task.detached` 里 `AppModel.buildResponseTree(body:)`（`ResponseTextSlice.read` 前缀 ≤ 200,000 字符，截断 → `.tooLarge`；解析走 `parseResponseTree`）→ 主线程核对代次与文件后才写回状态。`loadResponseText(pretty:)` 进入时清树状态；`clearResponseDerivedState()` 一并 `clearResponseTreeState()`（换响应清空）。同一时间只留文本或树之一（R8 同 spirit）。

**UI（`JSONTreeViews.swift`）**
- 选型：SwiftUI `ScrollView([.vertical, .horizontal]) + LazyVStack` 扁平可见行（不是 `NSOutlineView` / `OutlineGroup`）：逻辑全在可单测的视图模型里、不引依赖、本轮无 GUI 可验证，AppKit 包装只靠编译推断风险更高。代价：没有 NSOutlineView 的上下键键盘导航（遗留）。
- `JSONTreeView(document:fontSize:)`：`.id(response.body.fileURL)` 重建视图模型（换响应即清空展开 / 搜索）；非标准 JSON 提示条 + 工具条（全部展开 / 全部折叠 / 搜索框 + 清空）+ 懒渲染行 + 页脚（状态 · 搜索状态 · 操作提示）。
- 行：三角（`chevron.right` 旋转 90°）/ 16px 每层缩进 / 等宽字体跟随 `editorFontSize` / 颜色用 `CodePalette` 同色系统语义色（键蓝 / 字符串红 / 数字紫 / 布尔橙 / null 青 / 标点次要色；数组下标与根用标点色）/ 搜索命中黄底 / 悬停淡底；单击容器行切换展开，双击叶子复制值，右键复制路径 / 复制值；`.help` 显示路径；剪贴板写 `NSPasteboard.general` 并 `model.message` 提示。
- `ResponsePanelView.responseTreeContent()`：`.ready` → 树；`.idle` / `.loading` → `ProgressView`；`.tooLarge` / `.invalid` → 提示占位（写上限 / 行列 + 建议 Pretty / Raw / Raw）。树状模式隐藏行号开关、禁用通用「复制」（提示用右键 / 双击）。

**GraphQL 响应的树：Data / 完整（`feat/graphql-tree-del`）**
- `GraphQLSupport.swift`：`GraphQLResultTreeMode`（`.data` / `.full`；title `Data` / `完整`·`Full`，help 双语）+ `GraphQLResultTreeSource`（纯逻辑）：`dataSubtreeDocument(from:)` 从已解析的整包 `JSONTreeDocument` 根对象取最后一个名为 `data` 的非 null 成员的值作为新树根（**不经过 `JSONSerialization`**：与普通 JSON 树同一条 `JSONTreeParser` 解析路径，键序 / 数字原文 / 宽松解析 `isLenient` 原样保留；`nodeCount` / `omittedNodeCount` 用 `subtreeStats` 按子树重新数）；`resolve(responseText:requestedMode:) -> (state, effectiveMode)`：`.data` 且响应有非 null data → data 子树（effective `.data`）；`.full` 或 data 为 null / 缺失 / 顶层非对象 → 整包文档（effective `.full`）；整包非法 JSON → `.invalid`（effective `.full`）。**路径约定**：Data 模式以 `$` 为根对应 data 内容（`$.user.name`）；完整模式仍是整包响应（`$.data.user.name`）。错误条 / 错误列表 / 「查看 data」不变。
- `AppModel`：`@Published private(set) var graphQLTreeMode: GraphQLResultTreeMode = .data`（每次新响应 `clearResponseDerivedState()` 重置为 `.data`；切请求走 `response = nil` 同样重置）；`setGraphQLTreeMode(_:)`（树激活时清旧树并重新 `loadResponseTree()`；idle 只记偏好）；`hasGraphQLResultData`（`responseIsGraphQL && graphQLResponsePresentation?.dataText != nil`）；`loadResponseTree()` 在 `responseIsGraphQL` 时先 `ensureGraphQLResponseParsed()`，只在 `hasGraphQLResultData`（有非 null data）时把 `graphQLTreeMode` 传给 `buildResponseTree(body:graphQLMode:)` → `GraphQLResultTreeSource.resolve`（没有 data 走普通整包树）；**2 MB / 200,000 字符上限照旧 `.tooLarge`（Data 模式不放宽）**。
- UI：`GraphQLResultBar` 新增可选 `treeMode: Binding<GraphQLResultTreeMode>?`（`ResponsePanelView.bodyTab` 只在 `mode == .tree && display.isJSON && graphQL.dataText != nil` 时传入）→ 结果条右侧多一个 `Data | 完整`（`Data | Full`）分段切换；懒解析 / `JSONTreeViewModel` / 复制路径 / 上限全部复用。测试 `Tests/TRequestAppTests/GraphQLResultTreeTests.swift` 17 项。

**未做 / 遗留**：GraphQL 树不再只有整包（Data / 完整 见上）；无键盘上下导航 / 折叠手势；「复制格式化 JSON」未做；搜索是每次按键同步遍历（≤ 50,000 节点内）；未做节点级懒解析（整棵树解析时一次建好，按节点上限有界，仅在展开 / 搜索时扁平化行）。

## 18. 双变体构建与数据迁移（direct / store）

单仓库、单可执行目标 `TRequestApp`，靠 Swift 编译条件 `TREQUEST_STORE` + 两套 entitlements 产出两个分发变体（照 tShot 的做法；细节与命令见 `docs/DISTRIBUTION.md`，脚本见 `scripts/build-app.sh` / `scripts/make-release.sh` / `scripts/release.sh` / `scripts/release.conf`，CI 的 `app-build` job 两个变体都构建）。

- **变体判定**（`TRequestCore/App/AppVariant.swift`，纯逻辑）：`AppVariant.current` = `#if TREQUEST_STORE` → `.store`，否则 `.direct`；`updaterEnabled(for:)` 仅 direct 为真；`entitlementsPath` 给出 `Config/tRequest.direct.entitlements`（direct）或 `tRequest.entitlements`（store）；`bundleIdentifier` = `io.github.gabinlin1990.trequest`（两变体共用）。SwiftPM 没有按目标配置传宏的机制，store 构建由脚本在命令行传 `swift build -c release -Xswiftc -DTREQUEST_STORE`；默认 `swift build` / `swift test` / Xcode ⌘R 都是 direct。打包脚本另外把 `TRequestVariant` 写进产物 Info.plist（仅诊断 / 断言，共享 `Config/Info.plist` 不写死）。
- **更新器裁剪**：`Sources/TRequestApp/UpdateSupport.swift` 整文件包在 `#if !TREQUEST_STORE` 里（不 import AppUpdaterCore / AppUpdaterUI）；`TRequestApp.swift` 的「检查更新…」`CommandGroup` 与 `AppDelegate` 的 `scheduleAutoCheckAfterLaunch()`、设置窗已迁到 `--settings-helper`（§20）：`AppWindows.swift` 不再 import AppUpdaterUI / 持有 `UpdaterSettingsModel`，`SettingsView.swift` 的更新区与 `SettingsWindowModel.swift` 的更新器开关 / 版本文案 / `checkForUpdates` 事件、`SettingsHelperBridge` 的 `checkForUpdates` 接线都在 `#if !TREQUEST_STORE` 内；`UpdaterConfigTests.swift` 整体 `#if !TREQUEST_STORE`（store 构建下测试仍可编译）。AppUpdater 依赖仍留在 `Package.swift`（store 构建时仍被链接、无调用入口；`make-release.sh --variant store` 断言二进制无 `AppUpdaterSupport` 符号、无 `tRequest-appcast-v1` / `gabinlin1990/tRequest/releases` / `gitee.com/api/v5` 字符串）。
- **脚本**：`build-app.sh [--variant direct|store]`（默认 direct → `build/tRequest.app`；store → `build/tRequest-store.app`，ad-hoc + 对应 entitlements，store 断言 app-sandbox / network.client 且在二进制里查不到更新器痕迹）；`make-release.sh [--variant direct|store]`（direct 默认走现有 Apple Development + Hardened Runtime + zip + appcast + Ed25519 流程，断言无 app-sandbox；store 注入 `-DTREQUEST_STORE`、只产 `build/store-release/tRequest-<版本>-store.zip`、不生成 appcast、断言 app-sandbox + network.client + 无更新器符号 / 字符串，签名默认同样自动挑 Apple Development、可 `TREQUEST_STORE_SIGN_IDENTITY` 覆盖）；`release.sh --variant`（store 强制 `SKIP_PUBLISH=1`；`release.conf` 按 `VARIANT` 选 `BUILD_CMD` 与 `RELEASE_ASSETS`）。
- **旧沙盒容器数据迁移**（`TRequestCore/App/AppDataMigrator.swift`，App 层 `AppDataMigration.runIfNeeded()` 在 `TRequestLauncher.main()` 进 GUI 前调用，`#if !TREQUEST_STORE`）：读 `~/Library/Containers/io.github.gabinlin1990.trequest/Data/Library/Preferences/io.github.gabinlin1990.trequest.plist` 把当前 `UserDefaults` 里还不存在的键搬进来（不覆盖新值）；把容器 `Application Support/tRequest/vault/` 目录树按「目标不存在才复制」搬到真实 `~/Library/Application Support/tRequest/vault/`（不搬缓存 / 其它目录，旧容器保留）；成功后写标记 `appDataMigration.directFromSandbox.v1 = true`（幂等），旧容器不存在也写标记；读 / 复制失败返回 `.failed` 只记日志（不写标记、下次启动重试）。所有路径与 `UserDefaults` 可注入，单测 `Tests/TRequestCoreTests/AppDataMigratorTests.swift`。
- **一致性测试**（`Tests/TRequestAppTests/AppVariantSupportTests.swift` + `AppDataMigratorTests.swift`）：变体枚举 / 更新器开关、两套 entitlements 内容、`build-app.sh` / `make-release.sh` / `release.conf` / `release.sh` / `ci.yml` 的变体开关与断言、所有引用更新器的 App 源码必须带 `#if !TREQUEST_STORE`、`AppDataMigration` 注入临时目录接线。

## 19. 进程守护（主进程异常退出后自动恢复，direct-only；核心在 AppWatchdog 包）

用户全局规范：桌面 / 常驻类 macOS app 默认开启「主进程异常退出后自动恢复」守护、设置里可关。tRequest 照 tShot #135 调研结论（方案 B）落地，
细节、文件位置、限制见 [`docs/WATCHDOG.md`](WATCHDOG.md)。**2026-12-31 起核心迁到公共包 [AppWatchdog](https://github.com/gabinlin1990/AppWatchdog) `0.1.0`**：
配置 / 判定 / 状态文件 / 探测 / 登记 / 同二进制 watchdog 循环 / 更新替换维护 API 都在包里，tRequest 只留配置值与接线（`TRequestWatchdog.swift` /
`TRequestWatchdogController.swift` / `TRequestWatchdogProbe.swift`，全部 `#if !TREQUEST_STORE`）。

- **范围**：只 direct 变体（`#if !TREQUEST_STORE` 编译期整块裁剪；store 无守护代码 / 无 LaunchAgent plist / 无设置项）；只守护**主进程**（tRequest 没有常驻 helper）；只恢复**异常退出**（崩溃 / `kill -9` 等不走清理路径的退出），正常退出（⌘Q / 菜单退出 / 更新替换）/ 关机注销不拉起；**重启只做普通冷启动**（不恢复未完成请求 / 草稿 / 连接）。
- **配置值（= #91 常量）**：`TRequestWatchdog.configuration = WatchdogConfiguration(bundleIdentifier: "io.github.gabinlin1990.trequest", executableName: "tRequest", applicationSupportSubdirectory: "tRequest", relaunchGrace: 3.0, backoffSequence: [])` → label `io.github.gabinlin1990.trequest.watchdog`、plist 名 `<label>.plist`、`BundleProgram = Contents/MacOS/tRequest`、`agentEnvironmentKey = TREQUEST_WATCHDOG_AGENT`、偏好键 `crashWatchdogEnabled` / `crashWatchdog.registeredBundleFingerprint`、tick 1s、崩溃窗口 60s / 上限 3 次；`backoffSequence: []` = 恒定 3 秒宽限期（与 #91 等价，不启用 2/5/10/30 退避）。
- **同二进制 watchdog 模式**：`Config/io.github.gabinlin1990.trequest.watchdog.plist`（由包 `Scripts/render-watchdog-plist.sh` 按 `Templates/watchdog.plist.template` 渲染；`Label = io.github.gabinlin1990.trequest.watchdog`、`BundleProgram = Contents/MacOS/tRequest`、`EnvironmentVariables = { TREQUEST_WATCHDOG_AGENT = 1 }`（只有这一项）、`RunAtLoad` + `KeepAlive` + `ThrottleInterval = 10` + `LimitLoadToSessionType = Aqua` + `ProcessType = Background`、无 `ProgramArguments`）在打包时先断言与包渲染结果一致再拷进 `Contents/Library/LaunchAgents/`（签名之前）；`TRequestLauncher.main()` 最前面 `if TRequestWatchdog.agentShouldRun() { TRequestWatchdog.runAgentAndExit() }`（早于 CLI / `--self-test` / `AppDataMigration`，在 settings-helper 判定之后），包 `WatchdogLoop` 1 秒一跳：`WatchdogPolicy.evaluate(…, configuration:)` 决定 idle / wait / relaunch / pause；拉起用 `/usr/bin/open -g <bundle> --args --watchdog-relaunch`（包 `WatchdogRelaunchRequest` 会去掉守护环境变量）。
- **正常 vs 异常**：主进程 `applicationDidFinishLaunching` 写 running 标记 `~/Library/Application Support/tRequest/watchdog/running.json`（pid / startedAt / version）；`applicationWillTerminate` + 包内 `atexit` 兜底（按 pid 只删自己的）删标记；崩溃 / `kill -9` 留标记 → 守护宽限期 3 秒后拉起。状态文件 `state.json` 记 60 秒窗口内异常退出时刻、`paused`、`relaunchCount`。
- **退避 / 上限**：60 秒内异常退出达到 3 次 → `paused = true` 暂停自动恢复（第 3 次起不拉起）；**下次手动启动**（不带 `--watchdog-relaunch`）清零状态、设置页提示上次已暂停；守护拉起的实例保留计数（崩溃循环保护）。
- **登记**：`TRequestWatchdogController.shared`（薄包装包 `WatchdogController`）用 `SMAppService.agent(plistName:)`：启动时开关开 → 写标记 + 按登记指纹 `ensureRegistered`（已登记且指纹一致跳过；**更新替换 / 重建后指纹变了 → 先 `unregister` 再 `register`**）；正常退出 → 删标记 + 注销 agent（若同可执行路径的新版已在跑 = 更新交接 → 不注销，交给新版）；设置开关（`crashWatchdogEnabled`，默认开）即时写偏好 + 登记 / 注销。`isSupported` 只在「打包 .app 且 bundle 内有 plist」为真（测试 runner / 裸可执行文件 / store 不调用 `SMAppService`，包控制器在 unsupported 时也不写标记）。
- **更新替换**：`AppUpdater 0.2.0` 在 `UpdateSession.install` / `rollback` 里自动调包 `WatchdogMaintenance.prepareForReplacement`（`launchctl bootout` + 清旧主进程 running 标记，`state.json` 不碰）；`UpdateSupport.swift` 设 `preparesWatchdogForReplacement = true` 与 `restoreWatchdogAfterFailedReplacement`（失败 / 回滚后 `refreshRegistrationStatus()`）。
- **设置项**：设置窗「进程守护」分区（`SettingsView.swift`，跑在 `--settings-helper` 子进程里，direct 才有）：Toggle「异常退出后自动重新打开」+ 说明 + 状态（运行中 / 已关闭 / 需在系统设置允许 / 不支持 / 登记失败）+「上次已暂停，本次手动启动已清零」提示，全部 `L10n.t` 双语（包 `Status` → `TRequestWatchdog.statusText` / `wireStatus`）。开关不直接写偏好：helper 发 `setWatchdog` 事件 → 主进程 `TRequestWatchdogController.setEnabled`（包登记 / 注销 agent）→ 推回新状态（§20）。`TRequestWatchdog.probe`（`TRequestWatchdogProbe.isMainProcessRunning`）用 argv（`KERN_PROCARGS2`）排除 `--settings-helper` 子进程（同二进制同路径，不算「主进程在跑」）。
- **打包断言**：`build-app.sh` / `make-release.sh` direct 断言 `Config/<label>.plist` == 包 `render-watchdog-plist.sh` 渲染结果、bundle 内有 plist（Label / BundleProgram / EnvironmentVariables 只有 `TREQUEST_WATCHDOG_AGENT=1` / RunAtLoad / KeepAlive / ThrottleInterval 10 / Aqua / Background / 无 ProgramArguments / `plutil -lint`）且二进制有 `TRequestWatchdog*` 符号 + `Contents/Library/LaunchAgents/` 路径字面量；store 断言无 `Library/LaunchAgents` 目录、无 `TRequestWatchdog*` 符号、无 `TREQUEST_WATCHDOG_AGENT` / `trequest.watchdog` 字符串；CI `app-build` 同步校验。
- **测试**：`Tests/TRequestAppTests/WatchdogSupportTests.swift`（37 项：配置值 / plist 与包渲染一致 / 包策略在配置下的语义 / 注入假服务的登记与状态映射 / 主进程生命周期 / 探测排除 helper / 源码与脚本一致性）。原 `Tests/TRequestCoreTests/ProcessWatchdogTests.swift`（19 项）随内嵌实现删除；包自身 90 项在 AppWatchdog 仓库。

## 20. 设置窗独立进程（`--settings-helper`，direct / store 都有）

全局规范：设置页面由独立进程承载、关窗释放内存。tShot 用 `--ui-helper`；tRequest 只有主设置窗（⌘,），搬进按需拉起的
`--settings-helper` 子进程。完整说明见 [`docs/SETTINGS-HELPER.md`](SETTINGS-HELPER.md)，这里只记结构。

- **入口**：`TRequestLauncher.main()` 最前面（早于 watchdog / CLI / `--self-test` / 数据迁移）`if SettingsHelper.shouldRun()`（参数 `--settings-helper` + 环境 `TREQUEST_SETTINGS_HELPER=1`）→ `SettingsHelper.runAsHelperAndExit()`：accessory `NSApplication` + `SettingsHelperServer`（`SettingsHelperWindow.swift`），不建 `AppDelegate`、不跑迁移 / 自检 / watchdog。
- **协议**（`SettingsHelperProtocol.swift`，纯逻辑）：`SettingsHelperProtocol.endpoint`（`HelperEndpoint(flag: "--settings-helper", envKey: "TREQUEST_SETTINGS_HELPER")`，包 AppHelper）、`SettingsHelperMessage`（`command`: `show` / `state` / `quit` / `response`；`event`: `ready` / `closed` / `settingsChanged` / `setWatchdog` / `clearCookies` / `checkForUpdates` / `requestQuit`）、`SettingsHelperState`（cookieCount / hasProject / 守护开关 + 状态）、`SettingsHelperKeys` / `SettingsHelperChangeEffects`（键 → 主进程动作）、`SettingsWatchdogStatus`（与变体无关的守护状态文案）。JSON Lines 编解码 / 分帧 / 写通道全部用包 AppHelper（`JSONLineCodec` / `JSONLineBuffer` / `LineSplitter`，单行上限 8 MiB）。
- **主进程侧**：`SettingsHelperController`（薄封装包 `HelperProcessClient<SettingsHelperMessage>`：`HelperLauncher.defaultConfiguration(endpoint:)` 拉起、`start()` / `send(_:)` / `stop()`、`onMessage` / `onExit(HelperExitStatus)`；`isRunning` 单实例判断）；`SettingsHelperCoordinator`（事件 → 注入闭包 + 回什么，可单测）；`SettingsHelperBridge`（唯一单例：`show(model:)` / `shutdown()` / `currentState()` / `applySettingsChange(keys:)`）。`TRequestApp.swift` 删掉 `Settings { … }` 场景，菜单「关于」同一 `CommandGroup(replacing: .appInfo)` 里放「设置… ⌘,」→ `SettingsHelperBridge.shared.show(model:)`；`AppDelegate.applicationWillTerminate` 先 `SettingsHelperBridge.shared.shutdown()` 再 watchdog 清理。
- **helper 侧**：`SettingsHelperServer`（`HelperHost<SettingsHelperMessage>` 读 stdin / 写 stdout（默认 EOF → 直接 `exit(0)`）；窗口 = `NSWindow` + `NSHostingController(SettingsView(settings: model))`，标题「设置」/ Settings、480×720、⌘W 关闭；最小主菜单：退出 ⌘Q 发 `requestQuit`、编辑菜单、关闭 ⌘W；`windowWillClose` 落盘网络设置 → `host.send(closed)` + `flush()` → `exit(0)`）；`SettingsWindowModel`（本机 `UserDefaults` + 主进程推送的 `state`，**不依赖 `AppModel`**）；`SettingsView`（从 `AppWindows.swift` 迁出来的同名视图，只绑 `SettingsWindowModel`）。
- **单一事实源**：偏好仍存 `UserDefaults.standard`（两变体同 bundle id 同域）。helper 直接读写语言 / 超时 / 字号 / 行号 / Cookie 开关 / 更新器自动检查 / 网络设置；写后发 `settingsChanged(keys:)`。主进程：语言 → `AppModel.applyExternalSettingsChange` → `L10n.externalChangeNotification()` + `syncLanguageState()`（`AppModel.appLanguage` 等立即刷新）；其余键主进程本来就用时现读（`@AppStorage` / `cookieJarEnabled` computed / `NetworkSettingsStore().load()` / `AppUpdaterSupport.isAutoCheckEnabled()`），revision 仅让视图重算。守护开关与清空 Cookie / 检查更新 / 退出都走 event 回主进程（`TRequestWatchdogController.setEnabled` / `AppModel.clearCookies()` / `AppUpdaterSupport.shared.checkForUpdates()` / `NSApp.terminate`），主进程随后推新 `state`。
- **变体**：helper 编进同一二进制，store 同样可用；guard 开关 / `checkForUpdates` / 更新区 / 守护区全在 `#if !TREQUEST_STORE` 内；`WatchdogEnvironment.agentKeyName` 在 store 为空串（store 二进制不含 `TREQUEST_WATCHDOG_AGENT` 字符串，`build-app.sh` 断言保持）。拉起 helper 时环境剔掉 `TREQUEST_WATCHDOG_AGENT`。
- **保留在主进程**：`ScopeSettingsWindow` / `ScopeSettingsView`（集合 / 分组设置：编辑项目集合数据、走 `AppModel` 撤销栈与写盘，是辅助窗口不是偏好设置窗，故意留主进程）；其它项目数据辅助窗同。详见 SETTINGS-HELPER §9。
- **测试**：`Tests/TRequestAppTests/SettingsHelperTests.swift` 63 项（协议 / 包 JSONLine 分帧 / 模型 / coordinator / controller 真进程假 helper（`HelperProcessClient`）/ AppModel 应用 / 源码接线 / AppHelper 接入）。

## 21. 集合树：单父树不变量 + 分组树状管理（2026-12-31，`fix/group-tree`）

用户反馈「分组能重复挂多个请求……树状只能单一归属，分组也要呈现树状管理」。结论：**树模型是单父的（`CollectionGroup.items` 递归），但几条 mutation 没守住它**；分组管理的界面（侧栏渲染、移动到分组菜单）也不是树状。

### 21.1 单父树不变量（Core `Models/CollectionGroupIntegrity.swift`）

不变量：**全项目范围内**，集合 id、分组 id、请求 id 各自唯一（= 一个分组 / 请求只能属于一个位置，不能多父）；分组 id 与请求 id 也不冲突（选中 / 改名 / 拖拽都按 id 定位）。

- `TreeIntegrityIssue`：`.duplicateCollectionID(UUID, count:)` / `.duplicateGroupID` / `.duplicateRequestID`（多父）/ `.groupAndRequestShareID`；`CollectionGroup.treeIntegrityIssues()`（单棵集合树；集合自身 id 也算一个分组 id）/ `CollectionGroup.treeIntegrityIssues(in:)`（全项目，含跨集合重复）。
- `treeIDs()` / `treeIDs(in:)`：集合 + 全部分组 + 全部请求的 id 集合（导入避让 / 查重）。
- 归一（保留第一处，幂等）：`normalized()`（同 id 分组整棵丢 / 同 id 请求丢）、`dedupedCollections(_:)`（同 id 集合只留第一个，跨集合全局去重）。
- `reidentified()` / `reidentified(using:)`（`TreeIDGenerator`）：集合 + 全部分组 + 全部请求换一套新 id，结构 / 名字不变 —— 导入撞 id 用。
- `pathOfGroup(id:)`：分组名字路径（顶级 → 自己，不含集合名）。

### 21.2 mutation 的保证

- `removeRequest(id:)` / `removeGroup(id:)`：移除**所有**匹配（返回深度优先第一个）—— 一旦文件里出现重复，删 / 移动就能顺手清掉幽灵副本。
- `appendRequest(_:toGroup:)` / `insertRequest(_:before:|after:)`：**移动语义**（id 已在树里先移除旧位置再插）；`insertRequest` 拒绝 `request.id == targetID` 且目标不存在时不改树；`appendRequest` 目标分组不存在时不改树（先校验再移除）。
- `appendGroup(_:toGroup:)`：先 `normalized()` 归一进来的分组；任何 id 与现有树（含集合自身 id、子树 id、自环）碰撞一律拒绝（返回 false、树不变）；目标分组不存在时不改树。
- `move(requests:intoGroup:)` / `groupRequests(ids:)` / `ungroup(ids:)` 内部都走 `removeRequest`（全删）+ 再插，重复调用幂等（同目标同位置时 `applyCollectionChange` 判「内容没变」= 不算改动）。

### 21.3 App 层闸门（`AppModel`）

- 加载（`apply(store:)`）：`collections = CollectionGroup.dedupedCollections(working.listCollections())`；有修复 → 追加 `warnings` 提示（「发现重复的集合 / 分组 / 请求条目……」）。
- `applyCollectionChange`：body 结果再 `dedupedCollections`（有修复 → `warnings`）+ DEBUG `assert(CollectionGroup.treeIntegrityIssues(in:).isEmpty)`。
- `restore(_ snapshot:)`（撤销 / 重做）：快照先 `dedupedCollections` 再写盘 / 恢复。
- 导入（`confirmImportPreview`）：`CollectionGroup.treeIDs(in: collections)` 比对 —— 计划集合的 id / 子树 id 撞了就 `reidentified()`，再 `normalized()`，并把新 id 收进 `takenIDs`（同一批多个集合互相也不撞）。原因：`PostmanImporter` / `InsomniaImporter` 用稳定派生 UUID（同名同路径同索引 → 同 id），同一份文件导入第二次会拿到一模一样的集合 / 分组 / 请求 id。
- `model.treeIntegrityIssues()` / `model.scopeBreadcrumb(collectionID:groupID:)`（「集合 / 分组 / 子分组」）。

### 21.4 分组树状管理（App）

- **侧栏**（`SidebarListRows.swift` + `SidebarView.swift`）：不再用嵌套 `Section(isExpanded:)`。`SidebarListRowBuilder.rows(sections:collapsed:isSearching:)` 把树拍平成有序行：集合标题（depth 0）、分组（depth n；`requestCount` = 子树请求总数、`subgroupCount` = 直属子分组数、`isExpanded`）、请求（depth n）；`indent(forDepth:)`：depth 0 / 1 不缩进、每深一层 +14pt；集合 / 分组折叠时跳过其后代，搜索时一律展开。`List` 只有一层 `ForEach(listRows)`；分组行 = 展开箭头（旋转的 `chevron.right`，点按 `toggleSidebarCollapsed`）+ `folder` / `folder.fill` + 名字（可改名）+ 请求计数；选择 `.tag(request.id)`、拖拽 `/ dropDestination`（行前插入 / 分组头移入 / 集合头移到集合顶层）、右键菜单、旁路指针点击折叠 / 双击改名、行框偏好（`SidebarItemFramePreferenceKey`）全部沿用。
- **「移动到分组 ▸」菜单**（`GroupMoveMenu.swift`）：`GroupMoveMenuItem`（id / name / children）由 `GroupMoveMenu.items(in: collection)` 从集合树构建（顺序同树、不含请求）。菜单第一项「集合顶层」；有子分组的分组渲染成 `Menu(name) { 「移入「name」」 + 分隔线 + 子分组子菜单 }`（递归 `moveToGroupItems`，`AnyView`），叶子分组直接 `Button(name)`；末尾「移出分组」（`hasGroupedSelection` 置灰）。
- **分组设置**（`ScopeSettingsView.swift`）：标题上方加面包屑 `集合 / 分组 / 子分组`（`AppModel.scopeBreadcrumb`）。
- Runner 的请求勾选清单核实：`RunnerSupport.candidates` 已按树顺序展平、名字带分组路径，无需改动。

### 21.5 测试

`Tests/TRequestCoreTests/CollectionGroupIntegrityTests.swift` 30 项 + `Tests/TRequestAppTests/SidebarTreeTests.swift` 21 项（见 CHANGELOG）。旧 `CollectionGroupEditingTests.testAppendRequestToGroupAndRoot` 的 `["A","A"]` 断言改为单父期望 `["A"]`。
