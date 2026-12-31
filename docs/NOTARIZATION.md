# Developer ID 公证评估（结论：暂不公证，决定待用户）

> 相关：[发布与更新](RELEASE.md) · [双变体与分发](DISTRIBUTION.md) · [路线图](ROADMAP.md) · [需求](PRD.md) · [安全基线](SECURITY.md)
> 性质：**评估文档**。没有申请证书、没有跑 `notarytool`、没有改 `scripts/make-release.sh`；现状描述来自 `scripts/make-release.sh`、`docs/RELEASE.md`、`Sources/TRequestApp/UpdateSupport.swift`，账号 / 证书状态一律标「待确认」。

## 1. 结论

**维持现状：direct（默认直发）用 Apple Development 证书 + Hardened Runtime（非沙盒），不公证；是否升级到 Developer ID + 公证由用户决定（见 §6）。store 变体（沙盒 + network.client、无更新器）是留给 App Store 的另一种分发通道，只本地打包、不上 GitHub / Gitee；若以后真上 App Store，签名 / 上传走 App Store Connect（Apple Distribution + Xcode Organizer / Transporter），与这里的 Developer ID 公证是两条不同的路。**

理由：

- 这是 `docs/PRD.md` 头部已经写下的路线（「Apple Development 签名 + Hardened Runtime，不公证；以后有 Developer ID 证书再升级」），照 tShot 现在的做法；`docs/RELEASE.md` 记录本机目前也没有 Developer ID Application 证书。
- 公证的前提是**付费的 Apple Developer Program 会员**——仓库里没有任何记录表明现在有没有这个会员，属于要问用户的未知项（待确认）。
- 现在唯一的差别是用户第一次打开时的 Gatekeeper 提示（§3）；不公证不影响 direct 变体的应用内更新（appcast 验签 + zip SHA-256 不依赖公证）；store 变体本来就不走 appcast / 公证，走 App Store 审核。

## 2. 现状（事实）

| 项 | 现状 | 出处 |
|---|---|---|
| 发布签名身份 | 两个变体都用 `Apple Development` 证书，Team `47P7D42GZW`（store 可用 `TREQUEST_STORE_SIGN_IDENTITY` 覆盖成 Apple Distribution） | `scripts/make-release.sh`（`SIGN_IDENTITY` / `TEAM`）；`docs/RELEASE.md` §3 |
| Hardened Runtime | 开（主可执行文件与 `.app` 各签一次，`--options runtime`，不用 `--deep`） | `scripts/make-release.sh` |
| 安全时间戳 | **无**（`--timestamp=none`） | `scripts/make-release.sh` |
| entitlements（direct，默认） | `Config/tRequest.direct.entitlements`：空 dict（**非沙盒**，无 `app-sandbox` / `network.client`）；断言不含 `get-task-allow` | `scripts/make-release.sh`、`docs/DISTRIBUTION.md` |
| entitlements（store，本地打包） | `tRequest.entitlements`：App Sandbox、`network.client`、`files.user-selected.read-write`、`files.bookmarks.app-scope`；更新器编译期裁剪；断言不含 `get-task-allow` | `scripts/make-release.sh`、`docs/DISTRIBUTION.md` |
| 公证 | **没有**；也没有 `stapler` 步骤 | `scripts/make-release.sh` 注释「不做公证」 |
| 分发 | direct：GitHub Releases：`tRequest-<版本>.zip` + `appcast.json`；store：只本地打包 `build/store-release/tRequest-<版本>-store.zip`，不上 GitHub / Gitee；两者都不走公证 | `docs/RELEASE.md` §2、`docs/DISTRIBUTION.md` |
| 应用内更新 | 自研 appcast：Ed25519 签名 + zip SHA-256；更新器配置 `expectedTeamIdentifier = 47P7D42GZW`，安装新包时校验签名 Team | `Sources/TRequestApp/UpdateSupport.swift` |
| Developer ID 证书 | 按 `docs/RELEASE.md` 的记录：**本机目前没有** | `docs/RELEASE.md` §5 |
| 付费 Apple Developer Program 会员 | **仓库里没有记录，待用户确认** | — |

## 3. Gatekeeper 体验对比（用户第一次打开时）

| 情况 | 用户看到什么 | 怎么打开 |
|---|---|---|
| 现状：Apple Development 签名、未公证（发布包经浏览器下载，带 quarantine） | 首次双击被拦：提示无法验证开发者 / 无法检查是否含恶意软件，默认只有「移到废纸篓」或「完成」 | 访达「应用程序」里对 `tRequest.app` **右键 → 打开**再确认一次（macOS 14 及更早）；或「系统设置 → 隐私与安全性」点「仍要打开」并输入密码。**macOS 15 起右键菜单不再有「打开」入口**，只能走「系统设置 → 隐私与安全性 → 仍要打开」（按 Apple 公开的 Sequoia 行为记述，未在 15+ 实机验证）。之后正常双击 |
| 未公证、但用 Developer ID 签名（不推荐这种半吊子状态） | 仍然被拦（「无法验证开发者」），同样要走右键 / 系统设置 | 同上；这一格只是说明「换了 Developer ID 不等于解决体验」 |
| Developer ID 签名 + 已公证 + 已 staple | 双击直接打开，没有拦截提示 | 无需绕过 |

说明：是否带 quarantine 取决于下载方式（浏览器、部分下载器会加，某些命令行工具会剥掉），这里按常规的「浏览器下载」描述。

## 4. 若要公证：要做什么

### 4.1 前提（仓库外的事）

1. **付费的 Apple Developer Program 会员**（个人 / 公司；年费见 §5）。没有会员就没有 Developer ID 证书，这一步是硬前提。
2. 在 developer.apple.com 或 Xcode 里创建 **Developer ID Application** 证书，连同私钥导入发版机的登录钥匙串（和现在的 Apple Development 证书是两张不同的证书）。
   - 确认这张证书属于哪个 Team：如果是同一个 Team（`47P7D42GZW`），`UpdateSupport.swift` 的 `expectedTeamIdentifier`、`scripts/make-release.sh` 的默认 `TEAM` 都不用动；**如果 Team 变了**，这三处（`UpdateSupport.swift`、`make-release.sh`、`Tests/TRequestAppTests/UpdaterConfigTests`）要同步改，且已安装用户能否验证新 Team 签名的更新包要单独确认（当前 `expectedTeamIdentifier` 写死 `47P7D42GZW`）——未实测。
3. 公证凭据配置成 notarytool 的钥匙串 profile（只在本机钥匙串，**不进仓库、不进环境变量文件**）：
   - 方案一：App Store Connect **API key**（`.p8` 文件 + key id + issuer id）→ `xcrun notarytool store-credentials <profile> --key <AuthKey_XXX.p8> --key-id <id> --issuer <issuer>`
   - 方案二：Apple ID + app-specific password → `xcrun notarytool store-credentials <profile>`（交互式输入）
   - `.p8` / 密码同样不进 Git、不进 `scripts/`、不进 `docs/`。

### 4.2 `scripts/make-release.sh` 要改的点（逐条对现状）

| # | 现在 | 改成 | 原因 |
|---|---|---|---|
| 1 | 自动挑 `Apple Development` 身份（`security find-identity -v -p codesigning` 里找） | 挑 `Developer ID Application` 身份（已有 `TREQUEST_SIGN_IDENTITY` 可覆盖，改默认匹配字符串） | 公证只认 Developer ID 签名的包 |
| 2 | 两处 `codesign ... --options runtime --timestamp=none` | `--timestamp`（去掉 `=none`） | 公证要求 secure timestamp，需要联网访问 Apple 时间戳服务 |
| 3 | 保持 `--options runtime`、`--entitlements`、先签主可执行文件再签 `.app`、**不用 `--deep`**（现在就不用） | 不变 | 现在的做法是对的 |
| 4 | 构建 → 签名 → 断言 → 直接 `ditto` 打 zip → 算 sha256 → 写 `appcast.json` → 签名 | 中间插入：签完先打临时 zip → `xcrun notarytool submit <临时zip> --keychain-profile <profile> --wait`（失败用 `xcrun notarytool log <submission-id> --keychain-profile <profile>` 看原因）→ 成功后 `xcrun stapler staple build/release/tRequest.app` → `xcrun stapler validate` → 再打最终 zip → 算 sha256 → 写 `appcast.json` → 签名 | zip 不能被 staple，票据只能钉在 `.app` 上；`appcast.json` 的 sha256 必须是**最终** zip 的 |
| 5 | 断言里检查 `Authority=Apple Development`、无 `get-task-allow`、带 runtime、Team 正确 | 把 `Authority` 断言改成 `Developer ID Application`；保留其余；**新增** `spctl --assess --type execute --verbose=4 build/release/tRequest.app`（期望输出含 `accepted` 与 `source=Notarized Developer ID`）和 `xcrun stapler validate` | 防止签错身份或公证没通过却发了包 |
| 6 | `scripts/release.sh` 跑 `make-release.sh` 后直接 `git push` + `gh release create` | 不用改流程，但每次发版要联网等公证（通常几分钟）；失败就不产出 `appcast.json`，和现在「签名失败不产出 appcast」的行为对齐 | 公证是发版前置条件 |

`docs/RELEASE.md` 也要同步改：§0 的两种构建表、§3 的签名与断言清单、「不公证」的说明。

### 4.3 CI 里能不能做

- 当前 `.github/workflows/ci.yml` 只跑测试 / 静态检查 / 覆盖率 / 开发构建，**不做发布**，不需要改。
- 如果以后要在 CI 里发版并公证：Apple 凭据只能用仓库 / 组织的 Actions **secrets**（`.p8` 内容、key id、issuer），写在发版 job 的环境变量里、跑完即弃；**不能**写进仓库文件、本文档或 workflow 的明文里。这一条现在不需要做。

## 5. 成本

- **Apple Developer Program 年费**：公开标价 US$99 / 年（个人与公司同价，以 Apple 官网 developer.apple.com 为准；本仓库没有记录账号是不是会员——**待用户确认**）。
- **一次性改造成本**：把上面 §4.2 的 6 条改完并实测一遍，粗估**不到 1 个工作日**（拿到证书之后；未实测）。
- **每次发版**：多一次联网提交、等 Apple 返回（通常几分钟，未实测）；`make-release.sh` 从「纯本地构建」变成「需要联网等公证」。

## 6. 需要用户确认的点

1. **有没有付费的 Apple Developer Program 会员？**（仓库里没有记录）
2. **现在要不要做公证？**
   - 选项 A：**保持现状**（当前建议）：不改；等公开下载量起来、或有人反馈首次打开被拦，再做。
   - 选项 B：**现在做**：需要会员 + 一张 Developer ID Application 证书；改动范围见 §4.2（估不到 1 个工作日）；之后每次发版多几分钟联网公证。
3. 如果选 B：这张 Developer ID 证书的 Team 是否仍是 `47P7D42GZW`？（决定 `UpdateSupport.swift` / `make-release.sh` / `UpdaterConfigTests` 要不要一起改。）

## 7. 未实测 / 未做（如实记录）

- 没有创建或导入 Developer ID 证书，没有跑 `notarytool` / `stapler` / `spctl`，没有改 `scripts/make-release.sh`。
- 没有验证「Apple Development 签名的未公证包」在 macOS 14 / 15 各版本上的确切提示文案与入口（按 Apple 公开行为与 README 现有指引记述）。
- 没有验证「Developer ID 签名后同一 Team 下已安装用户的应用内更新」是否无需任何改动。
- 账号状态（会员、证书）全部待确认，未做任何猜测。
