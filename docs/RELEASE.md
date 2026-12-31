# 发布与更新

> 返回 [README](../README.md) · 需求见 [PRD](PRD.md) · 架构见 [ARCHITECTURE](ARCHITECTURE.md) · 双变体细节见 [DISTRIBUTION.md](DISTRIBUTION.md)
> 发版说明（面向用户）见 [RELEASE_NOTES.md](RELEASE_NOTES.md)；技术明细见 [CHANGELOG.md](../CHANGELOG.md)；Developer ID 公证评估（结论：暂不公证，待用户定）见 [NOTARIZATION.md](NOTARIZATION.md)。

发布管线照 tShot 抄：**Apple Development 证书签名 + Hardened Runtime + 去掉 `get-task-allow`，不公证**；
应用内更新用**自研 appcast**（`appcast.json` + Ed25519 验签 + zip 的 SHA-256），**不引入 Sparkle**（零第三方运行时依赖仍成立）。
更新器本体是独立仓库 https://github.com/gabinlin1990/AppUpdater（`Package.swift` 用版本化 URL 依赖，当前 `from: "0.1.0"`，`Package.resolved` 锁定版本并入库，见 README「更新器」）；tRequest 侧配置与入口在 `Sources/TRequestApp/UpdateSupport.swift`（签名域标签 / 公钥 / GitHub 源 / Team 必须与下面脚本里的值一致，`Tests/TRequestAppTests` 会校验）。

## 双变体：direct vs store（先看这张表）

同一份代码、同一个 bundle id、同一份版本号，靠编译条件 `TREQUEST_STORE` + 两套 entitlements 产出两个变体
（完整说明 / 迁移规则 / 断言见 [DISTRIBUTION.md](DISTRIBUTION.md)）：

| | **direct**（默认，GitHub Releases 直发） | **store**（App Store 沙盒备选） |
|---|---|---|
| entitlements | `Config/tRequest.direct.entitlements`（空 dict，**无** app-sandbox） | `tRequest.entitlements`（app-sandbox + network.client + user-selected + bookmarks） |
| 自更新（AppUpdater） | 保留（菜单「检查更新…」/ 启动自动检查 / 设置「更新」区） | **编译期整体裁剪**（`#if !TREQUEST_STORE`，菜单 / 设置 / 自动检查都没有） |
| 数据位置 | 真实用户目录（偏好 `~/Library/Preferences/`、vault `~/Library/Application Support/tRequest/vault/`） | 沙盒容器 `~/Library/Containers/io.github.gabinlin1990.trequest/Data/...` |
| 构建命令 | `scripts/build-app.sh --variant direct` / `scripts/make-release.sh --variant direct` | `scripts/build-app.sh --variant store` / `scripts/make-release.sh --variant store` |
| 产物 | `build/tRequest.app`；`build/release/tRequest-<版本>.zip` + `appcast.json` + `install.sh` | `build/tRequest-store.app`；`build/store-release/tRequest-<版本>-store.zip`（**只本地，不生成 appcast / install.sh、不发布**） |
| 一键发版 | `scripts/release.sh`（GitHub / 可选 Gitee） | `scripts/release.sh --variant store`：强制 `SKIP_PUBLISH=1`，只本地打包 / 提交 / 打 tag |

旧沙盒版用户切到 direct：首次启动自动把容器里的偏好 plist（只补缺失键、不覆盖新值）和 `vault/`（只补缺失文件）
搬到非沙盒位置一次，写标记 `appDataMigration.directFromSandbox.v1`；失败只记日志、下次重试（详见 DISTRIBUTION.md）。

## 0) 两种构建，别混

| | 本地开发构建 `scripts/build-app.sh [--variant direct|store]` | 发布构建 `scripts/make-release.sh [--variant direct|store]`（+ `release.sh`） |
|---|---|---|
| 用途 | 本机调试、`/Applications` 试装、给同伴临时用 | 发版资产（direct：GitHub Release 的 zip + `appcast.json`；store：本地 zip） |
| 签名 | ad-hoc（`-`） | Apple Development（Team `47P7D42GZW`）+ `--options runtime` |
| entitlements | direct：空 dict（不开沙盒）；store：`tRequest.entitlements`（App Sandbox + network.client + user-selected + bookmarks） | 同左，按 `--variant` 选（direct 断言无 app-sandbox；store 断言有 app-sandbox + network.client） |
| `get-task-allow` | 无（ad-hoc 签名不带；脚本断言） | 无（签名后断言，含即失败） |
| 架构 | 本机单架构 | 通用二进制 arm64 + x86_64（`swift build --arch arm64 --arch x86_64`） |
| 产物 | direct：`build/tRequest.app`；store：`build/tRequest-store.app` | direct：`build/release/tRequest.app`、`tRequest-<版本>.zip`、`appcast.json`、`install.sh`；store：`build/store-release/tRequest-<版本>-store.zip`（无 install.sh） |
| 沙盒影响 | direct 能用 `TREQUEST_PROJECT_PATH=/任意目录` 打开项目；store 只能访问用户选择的目录 | direct 非沙盒（`TREQUEST_PROJECT_PATH` 可用）；store 沙盒里只能访问**用户选择**的目录（`NSOpenPanel` / 已授权的书签） |

想验证 store 沙盒行为，用 `make-release.sh --variant store`（或 `build-app.sh --variant store`）打的包；日常发版 / 开发用 direct。

## 1) 本地开发构建

```bash
bash scripts/build-app.sh                     # direct（默认）→ build/tRequest.app（ad-hoc，无沙盒）
bash scripts/build-app.sh --variant store     # store → build/tRequest-store.app（ad-hoc，沙盒 + network.client，无更新器）
build/tRequest.app/Contents/MacOS/tRequest --self-test   # 无界面自检
```

- 脚本会优先用完整 Xcode 的 Developer 目录（`/Applications/Xcode.app/Contents/Developer`）编译：
  默认 `xcode-select` 是 CommandLineTools 时，CLT 的 swift 编 `Sources/TRequestApp/SidebarView.swift` 会误报
  `cannot assign to property: 'self' is immutable` / 类型检查超时，Xcode 工具链正常（`scripts/test.sh` 同样的 fallback）。
- 签名后脚本会校验：`Signature=adhoc`、不带 get-task-allow；direct 断言无 app-sandbox，store 断言有
  `app-sandbox` + `network.client` + `user-selected` + `bookmarks` 且二进制无 `AppUpdaterSupport` 符号 /
  `tRequest-appcast-v1` 字符串；产物 `Info.plist` 写入 `TRequestVariant`。

## 2) 一键发版（`scripts/release.sh`）

```bash
bash scripts/release.sh --dry-run     # 先预览：版本号、提交标题、发版说明、步骤（不改文件、不联网）
bash scripts/release.sh               # 默认 patch 递增；新功能可 --bump minor 或 --version x.y.z
```

流程（`scripts/release.sh` 是通用流程，项目差异全在 `scripts/release.conf`）：

1. 前置检查：工作区干净、在 `main`、tag 未占用、`CHANGELOG.md` / `docs/RELEASE_NOTES.md` 都有 `## [Unreleased]`（`GITEE_REPO` 非空时才检查 Gitee）
2. 校验发版说明结构（只允许 `### 功能 / 修复 / 优化`，每类要有条目；偏技术的措辞会给提醒）
3. 跑 `TEST_CMD`（`bash scripts/test.sh`）
4. 升版本号：`Config/Info.plist` 的 `CFBundleShortVersionString` 改成目标版本，`CFBundleVersion` +1（`VERSION_FORMAT=plist`：XML 文本级替换，只改字段值，注释 / 排版 / 字段顺序原样保留；读值用 `/usr/libexec/PlistBuddy`，二进制 plist 写走 `plistlib`）
5. 归档：`CHANGELOG.md`、`docs/RELEASE_NOTES.md` 的 `[Unreleased]` → `## [x.y.z] - 日期`（顶部保留新的空 `[Unreleased]`）
6. 调 `BUILD_CMD` = `bash scripts/make-release.sh --variant <direct|store> --notes-file "$RELEASE_NOTES_PATH"` 打包（默认 direct：zip + `appcast.json` + `install.sh`；store 只本地 zip、自动跳过后面的发布）
7. 提交 `release: vX.Y.Z（标题）`、打 tag `vX.Y.Z`、`git push origin main` + tag、`gh release create vX.Y.Z build/release/tRequest-<版本>.zip build/release/appcast.json build/release/install.sh --title vX.Y.Z`（`RELEASE_ASSETS`；`release.sh` 断言 direct 必须带 `install.sh`、store 不得带）
8. `GITEE_REPO` 非空时再镜像到 Gitee（推分支 + tag、OpenAPI v5 建 Release 并传同样资产）

常用选项：`--dry-run`、`--skip-test`、`--skip-build`、`--skip-publish`（只本地打包 / 提交 / 打 tag）、`--variant direct|store`、`--title`、`--config`、`--yes`。
store 变体一律强制 `--skip-publish=1`（不推 GitHub / Gitee、不建 Release）。
失败善后：还没推到远端会自动撤销本地 release 提交与 tag；已推远端则打印剩余步骤，不自动回滚。

> 还没建 GitHub 仓库 / 没配 remote 时，`release.sh` 会在前置检查的 `gh repo view` 处失败（不会改任何文件）；要先建仓库、加 remote 才能真发版。

## 3) 打包脚本（`scripts/make-release.sh`）

```bash
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md   # 默认 direct，版本 = Config/Info.plist
bash scripts/make-release.sh --variant direct --notes-file <说明文件>
bash scripts/make-release.sh --variant store --notes-file <说明文件>   # 只本地 zip，不生成 appcast、不发布
RELEASE_VERSION=0.2.0 bash scripts/make-release.sh --notes-file <说明文件>
```

- 版本号：`RELEASE_VERSION` 优先，否则读 `Config/Info.plist` 的 `CFBundleShortVersionString`；打出来的 app 的版本号与之对齐。
- 变体：`--variant direct`（默认）用 `Config/tRequest.direct.entitlements`；`--variant store` 用 `tRequest.entitlements`、
  编译注入 `-Xswiftc -DTREQUEST_STORE`（更新器入口编译期裁剪）、产物在 `build/store-release/`。
- 构建：`swift build -c release --arch arm64 --arch x86_64`（Xcode 工具链）→ 通用二进制；通用构建失败会退回本机单架构并警告。
- 组装 `build/release/tRequest.app`（store 为 `build/store-release/tRequest.app`）：`Contents/MacOS/tRequest`、`Contents/Info.plist`（写入 `TRequestVariant`）、`Contents/PkgInfo`、`Contents/Resources/AppIcon.icns`（**必需**：`Config/AppIcon.icns` 不在直接失败；会校验拷贝后的文件非空且 `Info.plist` 的 `CFBundleIconFile` 为 `AppIcon`；`build-app.sh` 同样校验）。
- 签名：自动挑本机 `Apple Development` 身份（Team `47P7D42GZW`；`TREQUEST_SIGN_IDENTITY` / `TREQUEST_DEVELOPMENT_TEAM` 可覆盖，store 可用 `TREQUEST_STORE_SIGN_IDENTITY` 单独覆盖；`TREQUEST_ADHOC=1` 退回 ad-hoc 仅本机调试）。
  先签主可执行文件再签 bundle，带 `--options runtime` 与对应变体的 `--entitlements`（不用 `--deep`）。
- 发版断言（打 zip 之前，任何一条失败即非 0 退出）：
  - `codesign --verify --deep --strict` 通过
  - entitlements **不含** `com.apple.security.get-task-allow`
  - direct：entitlements **不含** `com.apple.security.app-sandbox`（也不含沙盒专属的 `network.client`）
  - store：entitlements 含 `com.apple.security.app-sandbox`、`network.client`、`files.user-selected.read-write`、`files.bookmarks.app-scope`；二进制无 `AppUpdaterSupport` 符号、无 `tRequest-appcast-v1` / `gabinlin1990/tRequest/releases` / `gitee.com/api/v5` 字符串
  - `codesign -dvvv` 的 flags 带 `runtime`（Hardened Runtime）
  - 非 ad-hoc 时：`TeamIdentifier=47P7D42GZW`、`Authority=Apple Development`
- 产物（direct）：`build/release/tRequest-<版本>.zip`（`ditto -c -k --keepParent`，根目录 `tRequest.app`）、`build/release/appcast.json`、`build/release/install.sh`。
- 产物（store）：`build/store-release/tRequest-<版本>-store.zip`；**不生成 appcast、不生成 install.sh、不上传 GitHub / Gitee**（App Store 上传用 Xcode Organizer 或 Transporter）。
- `install.sh`（一行安装脚本，见 [INSTALL.md](INSTALL.md)）：由模板 `scripts/install.sh` 注入 `APP_VERSION` / `ZIP_SHA256`（= 这一版 zip 的真实 sha256）/ `GITHUB_REPO` / `GITEE_REPO`（来自 `release.conf`，为空则不启用 Gitee 回退）生成；`chmod +x`。生成后断言（任何一条失败即非 0 退出）：占位符全部替换、`bash -n` 通过、内嵌版本号 / sha256 与 zip 实际值一致、`--dry-run` 输出含版本 / sha / `zipURL`（配了 Gitee 还含 Gitee 地址）、用 `--local-zip <zip> --install-dir <临时目录> --no-open` 冒烟安装并校验装出 `TRequestVariant=direct` / 版本号 / 无 `com.apple.quarantine`。`release.conf` 的 direct `RELEASE_ASSETS` 含 `build/release/install.sh`（GitHub 与 Gitee Release 共用），`release.sh` 会断言；store 不生成也不上传。
- `appcast.json` 字段（与 tShot 相同）：`version`、`minOS`（`14.0`）、`zipURL`（`https://github.com/<REPO>/releases/download/v<版本>/tRequest-<版本>.zip`）、`zipMirrors`（仅配了 `GITEE_REPO` 才有）、`sha256`、`notes`、`history`（从 `docs/RELEASE_NOTES.md` 所有 `## [x.y.z]` 段生成，新→旧）、`signature`（Ed25519 base64）。

### appcast 签名密钥（Ed25519，防中间人）

- 私钥：`~/.config/trequest/appcast-signing-key`（`TREQUEST_APPCAST_SIGNING_KEY` 可覆盖），**不进仓库、务必备份**。
- 公钥：`/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`，记在仓库 `scripts/appcast-public-key.txt`（打包时用它自检签名）。**tRequest 用自己的密钥，不复用 tShot 的**。
- 重新生成（已存在时脚本拒绝覆盖）：
  ```bash
  swift scripts/appcast-sign.swift generate-key "$HOME/.config/trequest/appcast-signing-key"
  # stdout 打印公钥 → 写进 scripts/appcast-public-key.txt，并同步进 App 的更新器配置
  ```
- 换了私钥 / 公钥：已安装的旧版只认旧公钥，必须先把新公钥随一次正常更新送出去，再换签名密钥。
- 签名字节（v1，与 tShot `UpdateFeed.signingPayload()` 同构，只换域分隔符）：
  ```
  "tRequest-appcast-v1\n"
  + 每个字段： UTF-8 字节数 + ":" + 值 + "\n"
  顺序：version, minOS, zipURL, sha256, notes,
        zipMirrors.count 与各 URL,
        history.count 与每条的 version + notes
  ```
  `signature` 字段本身不参与签名。
- `make-release.sh` 找不到私钥、签名失败、或自检（`swift scripts/appcast-sign.swift verify <公钥> <原文> <签名>`）不为 `true` 都会直接失败，不产出 `appcast.json`。

### appcast 托管地址（App 内更新器要查的）

- GitHub：`https://github.com/gabinlin1990/tRequest/releases/latest/download/appcast.json`（所以 `appcast.json` 必须作为 Release 资产上传，`release.sh` 已经把它放进 `RELEASE_ASSETS`）
- 仓库 `gabinlin1990/tRequest` 已建（public，2026-12-31 发 v0.1.0 时核对过）：`scripts/release.conf` 的 `REPO` 与 `UpdateSupport.swift` 的源地址一致；`appcast.json` 已随 v0.1.0 上传，地址可用。

### Gitee 镜像

先留空：`scripts/release.conf` 里 `GITEE_REPO=""` → 不镜像、`appcast.json` 不带 `zipMirrors`、`release.sh` 跳过 Gitee 步骤。
之后要镜像：填 `GITEE_REPO="<owner>/<repo>"`，准备私人令牌（勾 `projects` 读写仓库）写到 `~/.config/trequest/gitee-token`（0600）或 `export GITEE_TOKEN=...`，本机 SSH 能推 `git@gitee.com:<owner>/<repo>.git`。脚本会同时把 Gitee 的 zip 地址写进 `zipMirrors`。

### App 图标（`Config/AppIcon.icns`）

- 图标已入库（`Config/AppIcon.icns`，1024 基准的完整 iconset：16/32/128/256/512 的 1x 与 2x 共 10 个尺寸）；`Config/Info.plist` 里有 `CFBundleIconFile=AppIcon`；`build-app.sh` 与 `make-release.sh` 都会把图标拷进 `Contents/Resources/AppIcon.icns` 并校验，缺图标直接失败。
- 设计（与 tShot 同一套底子，一眼能看出是同一个作者的作品）：铺满画布、圆角半径 225（/1024）的深板岩圆角方形底板，上浅下深的板岩渐变（`#444953` → `#1F2229` → `#15171C`）+ 顶部柔光 + 底部压暗，四角透明（不画取景角标）。配色只有板岩底 + 纯白 + 暖橙（`#FF5A3C`，与 tShot 的橙同色）。
- 主体：tShot App 图标同款手写小篆「汀」字形（《说文》Shuowen Seal 字库，OFL-1.1 轮廓矢量，与 `tShot/Domain/StatusBarIcon.swift` 内嵌的是同一套轮廓，6 个子路径内嵌在 `make-icon.swift` 里），左「水」暖橙、右「丁」纯白，放在图标左中偏上（高 640 / 1024），小尺寸也认得出是小篆「汀」。
- 外围：「一只手抓住互联网」——一只暖橙色的手（手腕 + 圆角掌心 + 三根带指节的手指 + 对握的拇指）从右上角伸下来握住一颗白色实心地球（球心 (738,418)、半径 190，放在字形右侧偏下，和字形并排、不压字形）：手腕从右上角伸入连着掌心，三根手指自掌根垂下、每根有明确的指节弯折（近节粗、远节略收细），贴着球面扣住球的上半部；拇指从掌心右下绕过球的右沿、指尖顶在球的右下前方；手指间留出指缝。地球的赤道 + 一条竖向经线圈用底色「挖空」露出底板渐变，球的外轮廓保持完整。16 / 32 小尺寸仍能认出「小篆字形 + 橙色手形 + 白球」。
- 重新生成（纯 CoreGraphics 离屏绘制，不联网、不依赖第三方库）：
  ```bash
  swift scripts/make-icon.swift                     # 重新生成 Config/AppIcon.icns
  swift scripts/make-icon.swift --preview icon.png  # 额外导出 1024×1024 PNG 预览
  ```
  脚本按 10 个尺寸各自以矢量重新绘制后写进临时 `.iconset`，再调 `iconutil -c icns` 生成 `.icns`。

## 4) 手动发版（备用）

```bash
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md
git tag v0.1.0 && git push origin v0.1.0
gh release create v0.1.0 build/release/tRequest-0.1.0.zip build/release/appcast.json build/release/install.sh \
  --title "v0.1.0" --notes-file <只含本版说明的 md>
```
或在网页 Releases → Draft a new release → 选 tag → 上传 zip、`appcast.json` 与 `install.sh` → Publish（少传 `install.sh` 会让 README 的一行安装 404）。手动流程要自己保证版本号、`CHANGELOG.md`、`docs/RELEASE_NOTES.md` 已一致归档。

## 5) 用户安装 / 首次打开

推荐用一行安装（direct 版；自动下载 → 校验 sha256 → 安装到 `/Applications` → 清掉 quarantine → 打开；GitHub 失败且配置了 Gitee 时回退 Gitee）：

```bash
curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
```

脚本用什么、怎么校验、参数与回滚见 [INSTALL.md](INSTALL.md)；`install.sh` 由 `make-release.sh` 生成并作为 Release 资产上传（见 §3）。

不跑脚本也可以手动装：发布包用 **Apple Development 证书**签名（Hardened Runtime 已启用、无 `get-task-allow`、**未公证**）。用户从 Releases 下载 zip、解压后把 `tRequest.app` 拖进「应用程序」；
首次打开若被 Gatekeeper 拦下：Finder 里「右键 → 打开」，或到 系统设置 → 隐私与安全性 点「仍要打开」一次。
（不公证是照 tShot 现在的路线；本机目前也没有 Developer ID Application 证书。以后拿到 Developer ID 证书再谈公证与换签名身份。）

## 6) 首个版本发布前要做的事

### 已完成（0.1.0 发布准备）

- [x] App 图标：`Config/AppIcon.icns` 已入库（`swift scripts/make-icon.swift` 生成），`Config/Info.plist` 有 `CFBundleIconFile=AppIcon`，`build-app.sh` / `make-release.sh` 会拷进 `Contents/Resources/AppIcon.icns` 并校验
- [x] `docs/RELEASE_NOTES.md` 的 `[Unreleased]` 已写成面向用户的 0.1.0 发版说明（功能 / 修复 / 优化）
- [x] README 面向外部用户补全：安装与首次打开（含右键 → 打开）、功能总览、使用速览、快捷键表、致谢与许可证
- [x] 更新器配置已写进 `Sources/TRequestApp/UpdateSupport.swift`：公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`、签名域标签 `tRequest-appcast-v1`、GitHub 源 `gabinlin1990/tRequest`、Team `47P7D42GZW`（`Tests/TRequestAppTests/UpdaterConfigTests.swift` 会对照本目录的脚本校验；建 GitHub 仓库后若改名要同步改 `scripts/release.conf` 和 `UpdateSupport.swift`）
- [x] 更新器依赖已换成 GitHub URL 依赖（`https://github.com/gabinlin1990/AppUpdater.git`，`from: "0.1.0"`，`Package.resolved` 已入库）
- [x] 本地打包验证通过：`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md` 产出 zip + appcast（图标进 app、`CFBundleIconFile=AppIcon`、版本 0.1.0、发布签名断言与 appcast 验签自检均通过）；`bash scripts/build-app.sh` 同样带图标；`bash scripts/test.sh` 772 项全绿

### 待用户 / 发版时做

- [x] 确认 `origin`（`https://github.com/gabinlin1990/tRequest.git`）仓库已建好且有 push 权限；核对 `scripts/release.conf` 的 `REPO`（改名要同步 `UpdateSupport.swift`）——2026-12-31 已核对：仓库 public、origin main 与 `UpdateSupport.swift` 都是 `gabinlin1990/tRequest`
- [x] `gh auth status` 确认 `gh` 已登录 `gabinlin1990`（对本仓库有写权限）
- [ ] 备份 `~/.config/trequest/appcast-signing-key`（丢了就没法再给已安装用户发可验签的更新）
- [ ] 真机验收（`docs/ROADMAP.md` §6 的 checklist；本轮发布准备全程未启动 GUI）
- [x] 用 `bash scripts/release.sh --dry-run` 过一遍，再 `bash scripts/release.sh`（会升版本 / 归档 CHANGELOG 与 RELEASE_NOTES / 提交 `release: vX.Y.Z` / 打 tag `vX.Y.Z` / push main 与 tag / `gh release create` 上传 zip 与 appcast.json）——2026-12-31 已发 `v0.1.0`（release 提交 `6fbbf7b`；此前的占位版本 0.1.0 先降到 0.0.9 再由脚本升到 0.1.0，因为脚本只允许目标版本严格大于当前版本）
- [x] 发版后下载 GitHub Release 的 `appcast.json` / zip 核对 sha256 与验签：公网 `appcast.json` 用仓库公钥 Ed25519 验签 `true`；zip（10709869 B）sha256 = `d8cd532dc2a962797a4caed98c6133011e17b2cc6349af4ece8225ab3cdbb6e7` = 内嵌在 `install.sh` / `appcast.json` 的值 = GitHub API 资产 digest；应用内更新 GUI（AppUpdaterUI）**未实测**（见下方注）
- [x] 决定要不要 Gitee 镜像：本次（v0.1.0）**不镜像**，只发 GitHub（`GITEE_REPO=""`，`appcast.json` 无 `zipMirrors`、`install.sh` 无 Gitee 回退）；以后要镜像由用户建仓后填 `GITEE_REPO`、放 `~/.config/trequest/gitee-token`、确认 SSH 可推
- [x] 确认首个版本号：用户定首次公开版本 = `0.1.0`（`Config/Info.plist` `0.1.0` build 1）

### 发布历史（Release 资产核对）

| 版本 | 日期 | release 提交 / tag | Release | `tRequest-<版本>.zip` | `appcast.json` | `install.sh` | Gitee |
|---|---|---|---|---|---|---|---|
| 0.1.0 | 2026-12-31 | `6fbbf7b` / `v0.1.0` | [v0.1.0](https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.0) | 10,709,869 B · `d8cd532dc2a9…cdbb6e7` | 12,922 B · `f994e9907f41…4ec22f2e` | 21,710 B · `f07f4e883d0d…68368eb54`（`--max-time 300`） | 未镜像 |
| 0.1.1 | 2027-01-01 | `5d7a4f0` / `v0.1.1` | [v0.1.1](https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.1) | 10,758,377 B · `ca2b42b9b8b2e038759b3f1d41ffcc8ecd64ffc15e3df50a68b0bafe0781f7fd` | 9,413 B · `d709b87e60dbb33fe2e726972a4a283f2e667992f342ee24c928fa9e8ee25d06` | 28,903 B · `1d31c33cf36b853dbdca510aaf8dbfc1e6632b5a2211718e2b89c2cf8b9821ba`（`--max-time 900` 加固版） | 未镜像 |
| 0.1.2 | 2027-01-01 | `ece33c1` / `v0.1.2` | [v0.1.2](https://github.com/gabinlin1990/tRequest/releases/tag/v0.1.2) | 10,775,960 B · `8dfadd915aeb77508b6f22464adde4c1aed5c78e5e2d8e0c2481c324efd0d4fb` | 9,774 B · `ec235f43653148d84c000fa558f1fd07171bc5cea7035d3f13eda1aa9bf30760` | 28,903 B · `197a0534511bfe22a2db56a878111f6efa0dad361dbd8ba7bfb488cf1ed429ab`（`--max-time 900`） | 未镜像 |

核对方法：`gh api repos/gabinlin1990/tRequest/releases/tags/v<版本>` 的资产 `digest` 与上表 sha256 一致；`appcast.json` 用 `scripts/appcast-public-key.txt` Ed25519 验签；细节见 `CHANGELOG.md` 对应版本段与 `~/alma/scratch/trequest-v0.1.1-release/`、`~/alma/scratch/trequest-v0.1.2-release/`。

## 7) Developer ID 公证（评估，待用户定）

现在**不公证**（见开头与 §5）。要不要做、`scripts/make-release.sh` 要改哪几处、成本与 Gatekeeper 体验对比写在 [NOTARIZATION.md](NOTARIZATION.md)——结论是维持现状，升级到 Developer ID + 公证由用户确认后再做。
