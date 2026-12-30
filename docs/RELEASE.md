# 发布与更新

> 返回 [README](../README.md) · 需求见 [PRD](PRD.md) · 架构见 [ARCHITECTURE](ARCHITECTURE.md)
> 发版说明（面向用户）见 [RELEASE_NOTES.md](RELEASE_NOTES.md)；技术明细见 [CHANGELOG.md](../CHANGELOG.md)。

发布管线照 tShot 抄：**Apple Development 证书签名 + Hardened Runtime + 去掉 `get-task-allow` + App Sandbox，不公证**；
应用内更新用**自研 appcast**（`appcast.json` + Ed25519 验签 + zip 的 SHA-256），**不引入 Sparkle**（零第三方运行时依赖仍成立）。
更新器本体是独立仓库 `~/Projects/mac/AppUpdater`（当前 `Package.swift` 用本地路径依赖 `../AppUpdater`，发版前要换 GitHub URL 依赖 / submodule，见 README「更新器」）；tRequest 侧配置与入口在 `Sources/TRequestApp/UpdateSupport.swift`（签名域标签 / 公钥 / GitHub 源 / Team 必须与下面脚本里的值一致，`Tests/TRequestAppTests` 会校验）。

## 0) 两种构建，别混

| | 本地开发构建 `scripts/build-app.sh` | 发布构建 `scripts/make-release.sh`（+ `release.sh`） |
|---|---|---|
| 用途 | 本机调试、`/Applications` 试装、给同伴临时用 | 发版资产（GitHub Release 的 zip + `appcast.json`） |
| 签名 | ad-hoc（`-`） | Apple Development（Team `47P7D42GZW`）+ `--options runtime` |
| entitlements | 无（**不开沙盒**） | `tRequest.entitlements`：App Sandbox + network.client + files.user-selected.read-write + files.bookmarks.app-scope |
| `get-task-allow` | 有（ad-hoc 调试签名） | 无（签名后断言，含即失败） |
| 架构 | 本机单架构 | 通用二进制 arm64 + x86_64（`swift build --arch arm64 --arch x86_64`） |
| 产物 | `build/tRequest.app` | `build/release/tRequest.app`、`build/release/tRequest-<版本>.zip`、`build/release/appcast.json` |
| 沙盒影响 | 能用 `TREQUEST_PROJECT_PATH=/任意目录` 打开项目 | 沙盒里只能访问**用户选择**的目录（`NSOpenPanel` / 已授权的书签）；自动化里用 `TREQUEST_PROJECT_PATH` 指沙盒外路径会被挡住 |

想验证沙盒下真实行为，用 `make-release.sh` 打的包（`build/release/tRequest.app`）；只想快速看一眼界面 / 调功能，用 `build-app.sh`。

## 1) 本地开发构建

```bash
bash scripts/build-app.sh      # → build/tRequest.app（ad-hoc，无沙盒）
build/tRequest.app/Contents/MacOS/tRequest --self-test   # 无界面自检
```

- 脚本会优先用完整 Xcode 的 Developer 目录（`/Applications/Xcode.app/Contents/Developer`）编译：
  默认 `xcode-select` 是 CommandLineTools 时，CLT 的 swift 编 `Sources/TRequestApp/SidebarView.swift` 会误报
  `cannot assign to property: 'self' is immutable` / 类型检查超时，Xcode 工具链正常（`scripts/test.sh` 同样的 fallback）。
- 签名后脚本会校验：`Signature=adhoc`、不带沙盒 / get-task-allow entitlements。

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
6. 调 `BUILD_CMD` = `bash scripts/make-release.sh --notes-file "$RELEASE_NOTES_PATH"` 打包 + 生成 appcast
7. 提交 `release: vX.Y.Z（标题）`、打 tag `vX.Y.Z`、`git push origin main` + tag、`gh release create vX.Y.Z build/release/tRequest-<版本>.zip build/release/appcast.json --title vX.Y.Z`
8. `GITEE_REPO` 非空时再镜像到 Gitee（推分支 + tag、OpenAPI v5 建 Release 并传同样资产）

常用选项：`--dry-run`、`--skip-test`、`--skip-build`、`--skip-publish`（只本地打包 / 提交 / 打 tag）、`--title`、`--config`、`--yes`。
失败善后：还没推到远端会自动撤销本地 release 提交与 tag；已推远端则打印剩余步骤，不自动回滚。

> 还没建 GitHub 仓库 / 没配 remote 时，`release.sh` 会在前置检查的 `gh repo view` 处失败（不会改任何文件）；要先建仓库、加 remote 才能真发版。

## 3) 打包脚本（`scripts/make-release.sh`）

```bash
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md   # 默认版本 = Config/Info.plist 里的版本
RELEASE_VERSION=0.2.0 bash scripts/make-release.sh --notes-file <说明文件>
```

- 版本号：`RELEASE_VERSION` 优先，否则读 `Config/Info.plist` 的 `CFBundleShortVersionString`；打出来的 app 的版本号与之对齐。
- 构建：`swift build -c release --arch arm64 --arch x86_64`（Xcode 工具链）→ 通用二进制；通用构建失败会退回本机单架构并警告。
- 组装 `build/release/tRequest.app`：`Contents/MacOS/tRequest`、`Contents/Info.plist`、`Contents/PkgInfo`、`Contents/Resources/AppIcon.icns`（有 `Config/AppIcon.icns` 才带）。
- 签名：自动挑本机 `Apple Development` 身份（Team `47P7D42GZW`；`TREQUEST_SIGN_IDENTITY` / `TREQUEST_DEVELOPMENT_TEAM` 可覆盖，`TREQUEST_ADHOC=1` 退回 ad-hoc 仅本机调试）。
  先签主可执行文件再签 bundle，带 `--options runtime` 与 `--entitlements tRequest.entitlements`（不用 `--deep`）。
- 发版断言（打 zip 之前，任何一条失败即非 0 退出）：
  - `codesign --verify --deep --strict` 通过
  - entitlements **不含** `com.apple.security.get-task-allow`，且含 `com.apple.security.app-sandbox`、`network.client`、`files.user-selected.read-write`
  - `codesign -dvvv` 的 flags 带 `runtime`（Hardened Runtime）
  - `TeamIdentifier=47P7D42GZW`、`Authority=Apple Development`
- 产物：`build/release/tRequest-<版本>.zip`（`ditto -c -k --keepParent`，根目录 `tRequest.app`）、`build/release/appcast.json`。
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
- 仓库名目前按 `gabinlin1990/tRequest` 写（用户 GitHub 是 `gabinlin1990`）；**GitHub 仓库还没建**，建好后核对 `scripts/release.conf` 的 `REPO` 和更新器里的源地址。

### Gitee 镜像

先留空：`scripts/release.conf` 里 `GITEE_REPO=""` → 不镜像、`appcast.json` 不带 `zipMirrors`、`release.sh` 跳过 Gitee 步骤。
之后要镜像：填 `GITEE_REPO="<owner>/<repo>"`，准备私人令牌（勾 `projects` 读写仓库）写到 `~/.config/trequest/gitee-token`（0600）或 `export GITEE_TOKEN=...`，本机 SSH 能推 `git@gitee.com:<owner>/<repo>.git`。脚本会同时把 Gitee 的 zip 地址写进 `zipMirrors`。

## 4) 手动发版（备用）

```bash
bash scripts/make-release.sh --notes-file docs/RELEASE_NOTES.md
git tag v0.1.0 && git push origin v0.1.0
gh release create v0.1.0 build/release/tRequest-0.1.0.zip build/release/appcast.json \
  --title "v0.1.0" --notes-file <只含本版说明的 md>
```
或在网页 Releases → Draft a new release → 选 tag → 上传 zip 与 `appcast.json` → Publish。手动流程要自己保证版本号、`CHANGELOG.md`、`docs/RELEASE_NOTES.md` 已一致归档。

## 5) 用户安装 / 首次打开

发布包用 **Apple Development 证书**签名（Hardened Runtime 已启用、无 `get-task-allow`、**未公证**）。用户从 Releases 下载 zip、解压后把 `tRequest.app` 拖进「应用程序」；
首次打开若被 Gatekeeper 拦下：Finder 里「右键 → 打开」，或到 系统设置 → 隐私与安全性 点「仍要打开」一次。
（不公证是照 tShot 现在的路线；本机目前也没有 Developer ID Application 证书。以后拿到 Developer ID 证书再谈公证与换签名身份。）

## 6) 首个版本发布前要做的事

- [ ] 建 GitHub 仓库 `gabinlin1990/tRequest`，`git remote add origin`，推 `main`（现在仓库没有 remote）；核对 `scripts/release.conf` 的 `REPO`
- [ ] `gh auth status` 确认 `gh` 已登录 `gabinlin1990`（对本仓库有写权限）
- [ ] 决定要不要 Gitee 镜像：要的话填 `GITEE_REPO`、放 `~/.config/trequest/gitee-token`、确认 Gitee 仓库存在与 SSH 可推
- [x] 更新器配置已写进 `Sources/TRequestApp/UpdateSupport.swift`：公钥 `/KUX5CRzkScizdF1GwI97SQ7nJrfpiuXbDhSz2CbqMQ=`、签名域标签 `tRequest-appcast-v1`、GitHub 源 `gabinlin1990/tRequest`、Team `47P7D42GZW`（`Tests/TRequestAppTests/UpdaterConfigTests.swift` 会对照本目录的脚本校验；建 GitHub 仓库后若改名要同步改 `scripts/release.conf` 和 `UpdateSupport.swift`）
- [ ] 更新器依赖目前是本地路径 `.package(path: "../AppUpdater")`；发版前把 AppUpdater 推到 GitHub 并把 `Package.swift` 换成 URL 依赖 / submodule（见 README「更新器」、`docs/ARCHITECTURE.md`「AppUpdater 集成」）
- [ ] 备份 `~/.config/trequest/appcast-signing-key`（丢了就没法再给已安装用户发可验签的更新）
- [ ] 用 `bash scripts/release.sh --dry-run` 过一遍，再 `bash scripts/release.sh --yes`
- [ ] 发版后下载 GitHub Release 的 `appcast.json` / zip 核对 sha256 与验签（更新器真机验证在更新器完成后做）
- [ ] 确认首个版本号：`Config/Info.plist` 现在是 `0.1.0`（build 1）
