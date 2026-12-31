# 安装（一行命令 / 手动）

> 返回 [README](../README.md) · 相关：[发布与更新](RELEASE.md) · [分发与双变体](DISTRIBUTION.md) · [发版说明](RELEASE_NOTES.md)

tRequest 的发布包是 **direct 变体**（非沙盒，带应用内自更新），用 Apple Development 证书签名 + Hardened Runtime，**未公证**。
世面上下载的 zip 带 `com.apple.quarantine` 时，首次打开会被 Gatekeeper 拦一次（右键 → 打开 / 仍要打开）。一行安装脚本把这件事做掉：
下载 → 校验 sha256 → 解压 → 校验变体与版本 → 停守护 agent → 结束旧进程 → 同卷暂存 + 原子替换 → 清隔离属性 → 打开。

## 一行安装

```bash
curl -fsSL https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh | bash
```

想先看一眼脚本再跑：

```bash
curl -fsSL -o install.sh https://github.com/gabinlin1990/tRequest/releases/latest/download/install.sh
less install.sh    # 内嵌版本号 / zip sha256 / 仓库名，都是明文
bash install.sh
```

脚本做这些事（按顺序）：

1. 下载这一版的 `tRequest-<版本>.zip` —— **GitHub 优先**；失败（curl 非 0 / 超时 / HTTP 非 2xx）或下载完的包 sha256 不对时，**配置了 Gitee 镜像才回退 Gitee**。
2. `shasum -a 256` 比对脚本内嵌的 `ZIP_SHA256`（不符 → 尝试下一个源；全部失败 → 报错退出、不装任何东西）。
3. `ditto -x -k` 解压到临时目录（`mktemp -d`，退出时清掉）。
4. 校验产物：`Contents/Info.plist` 的 `TRequestVariant` 必须是 `direct`（store 包会被拒装）、`CFBundleShortVersionString` 必须等于版本号。
5. 装到 `/Applications/tRequest.app`；当前用户对 `/Applications` 没写权限时自动回退 `~/Applications/tRequest.app`（`--install-dir DIR` 可覆盖）。
6. 目标已存在旧版时（覆盖安装 / 重跑一行脚本），按这个顺序走：

   ```
   launchctl bootout gui/$(id -u)/io.github.gabinlin1990.trequest.watchdog >/dev/null 2>&1 || true   # 1. 停守护 agent
   kill -TERM <旧 pid（只匹配从 TARGET 启动的进程）>                                                  # 2. 结束旧进程
   清残留 running.json（只删 pid 属于旧进程 / pid 已死的；别的活 pid 与 state.json 不碰）              # 3. 兜底
   mktemp -d "${DEST_DIR}/.tRequest-install.XXXXXX" → ditto 新版本进去（同卷暂存，复制失败旧版不动）  # 4. 暂存
   mktemp -d "${DEST_DIR}/.tRequest-backup.XXXXXX" → mv 旧版进去（同卷 rename）                      # 5. 备份旧版
   mv 暂存里的 tRequest.app → "$TARGET"（同卷 rename 原子；失败 / 被中断 → mv 备份回原位，自动回滚）   # 6. 原子替换
   xattr -dr com.apple.quarantine "$TARGET" → open "$TARGET"（新 app 启动时自己重新登记守护）          # 7. 清隔离 → 打开
   ```

   - **为什么先 bootout 守护**（见 [WATCHDOG.md](WATCHDOG.md) §6）：direct 版带进程守护（`SMAppService.agent`，Label `io.github.gabinlin1990.trequest.watchdog`，异常退出后自动冷启动）。系统没有「更新中暂停 KeepAlive」的开关，标准做法是替换前先把 agent 从当前登录会话卸载（`launchctl bootout gui/<uid>/<label>`）——agent 不在了就不会拉起任何进程。未登记 / 已卸载 / `launchctl` 返回非 0 都不影响安装（`|| true`，不中断）；新 app 启动后 `WatchdogController` 会自己重新 `SMAppService.agent.register` 并加载守护（旧 job 不会残留）。
   - **结束旧进程**：只对**从同一个路径启动**的 `tRequest` 进程发 `SIGTERM`（不用 `kill -9`，也不经由 AppleScript 触发自动化授权弹框；从别的路径跑的同名 app 不受影响），最多等 10 秒；旧进程走不到 `applicationWillTerminate`，所以下面要清残留标记。
   - **running 标记兜底**：watchdog 的 `running.json`（`~/Library/Application Support/tRequest/watchdog/running.json`）如果还留着，只删「pid 属于刚结束的旧进程」或「pid 已经不存在（陈旧残留）」的那份；pid 属于别的活进程或解析不出 pid → 不动；文件本来就没有（正常退出已删）→ 静默。只删 `running.json` 本身，`state.json`（崩溃计数 / 暂停状态）不碰。
   - **同卷暂存 + 原子替换**：新版本先 `ditto` 到目标同目录的隐藏暂存目录（同卷，复制阶段失败完全不碰旧版），旧版 `mv` 到同目录隐藏备份目录（同卷 rename），最后 `mv` 暂存的新版到 `tRequest.app`（同卷 rename 原子：任何时刻目标路径要么是旧版、要么是完整的新版，不会出现半装状态）。替换失败 / 中断（包括测试注入 `TREQUEST_INSTALL_TEST_FAIL_INSTALL=1`）→ 自动回滚把备份 `mv` 回原位；回滚也失败才会保留备份并打印路径。成功后暂存 / 备份目录都清掉，目标目录不留残渣。
   - `--install-dir` 指到没有 `tRequest.app` 的新目录时不 bootout、不结束任何进程（不碰别处正在跑的 app）。
7. `xattr -dr com.apple.quarantine "$APP"` 清掉隔离属性（并行打印清掉了多少文件），之后双击即可打开，不再弹「仍要打开」。
8. `open` 打开 app（`--no-open` 跳过）。新 app 启动会重新登记守护 agent。以后更新走 app 内自更新（AppUpdater + 签名 appcast），也可以重跑这一行装最新版。应用内自更新的「替换前停守护」由 AppUpdater（经独立包 AppWatchdog）负责、不在 tRequest 的 App 源码里另写；当前依赖 AppUpdater 0.1.0，等新版发布后升级依赖（见 [WATCHDOG.md](WATCHDOG.md) §6.1）。

`codesign --verify --deep --strict` 会跑一遍，但只提示不拦（发布包是 Apple Development 签名、未公证）。

### 手动安装（不跑脚本）

从 [GitHub Releases](https://github.com/gabinlin1990/tRequest/releases) 下载 `tRequest-<版本>.zip`，解压后把 `tRequest.app` 拖进「应用程序」；
首次打开若被拦：右键 → 打开，或 系统设置 → 隐私与安全性 → 「仍要打开」一次。之后正常双击即可。

也可以用安装脚本装本地下载好的 zip（同样校验 sha256 / 变体 / 版本，并清隔离属性）：

```bash
bash install.sh --local-zip ~/Downloads/tRequest-<版本>.zip
```

### 从旧沙盒版切换

- direct 与 store 共用同一个 bundle id，同一台机器不能同时装；`install.sh` 装的是 direct 版，会替换 `/Applications/tRequest.app`。
- 如果原来是**沙盒**发布包（旧版或 App Store），第一次换成 direct 版可能仍要放行一次（右键 → 打开）；接受后不再出现。此后 direct 版自更新 / 重跑 install.sh 都不再被 quarantine 拦。
- direct 首次启动会自动把旧沙盒容器里的偏好（只补缺失键）与 `vault/`（只补缺失文件）迁过来，见 [DISTRIBUTION.md](DISTRIBUTION.md)。

## 参数

| 参数 | 说明 |
|---|---|
| `--version VER` | 覆盖下载的版本号（默认用内嵌的 `APP_VERSION`）。配合 `--sha256` 用；不带 `--sha256` 时内嵌 sha 不适用，会警告「skipping integrity check」后继续（不建议） |
| `--sha256 HEX` | 指定期望的 zip sha256（覆盖内嵌 `ZIP_SHA256`；测旧版本 / 校验本地包用） |
| `--local-zip PATH` | 不下载，直接用本地 zip（仍做 sha256 校验） |
| `--source github\|gitee` | 只用指定源（默认自动：GitHub 失败且配置了 Gitee 才回退）。`--from-gitee` 等价 `--source gitee` |
| `--install-dir DIR` | 装到 `DIR/tRequest.app`（默认 `/Applications`，无写权限回退 `~/Applications`） |
| `--no-open` | 装完不自动打开 app |
| `--dry-run` | 只打印计划（版本 / sha256 / 下载地址 / 安装路径），不下载、不写盘 |
| `--help` | 用法 |

退出码：`0` 成功；`1` 安装失败（下载 / 校验 / 解压 / 复制失败，已回滚）；`2` 参数或配置错误（例如没配 Gitee 却 `--source gitee`）。

## 校验与信任模型

- `install.sh` 内嵌**这一版 Release** 的 `APP_VERSION`、`ZIP_SHA256`、`GITHUB_REPO`、`GITEE_REPO`（由 `scripts/make-release.sh` 打包时注入；仓库里的 `scripts/install.sh` 只是带占位符的模板，直接运行会报错让你去 Release 下生成的版本）。
- 下载的 zip 必须与内嵌 sha256 一致，否则拒绝（换下一个源重试；全失败非 0 退出、不写系统）。
- 解压后再校验 `TRequestVariant=direct` 与版本号，防呆「拿 store 包 / 别的版本冒充」。
- 脚本自身没有签名（就是一段 bash），最坏情况下攻击者能让它下载别的安装脚本——所以建议「先下载、看一眼、再 `bash install.sh`」；不管哪种方式，装上的 zip 都必须对得上内嵌 sha256。
- `--version` 覆盖时内嵌 sha 不再适用：请总带上 `--sha256`。

## 下载源与 Gitee 回退

- GitHub（始终存在）：

  ```
  https://github.com/gabinlin1990/tRequest/releases/download/v<版本>/tRequest-<版本>.zip
  ```

- Gitee 回退（**只有 `scripts/release.conf` 的 `GITEE_REPO` 非空时才写进 install.sh**）：

  ```
  https://gitee.com/<GITEE_REPO>/releases/download/v<版本>/tRequest-<版本>.zip
  ```

- 当前 `scripts/release.conf` 的 `GITEE_REPO=""`（Gitee 镜像未建 / 待用户定）→ 生成的 `install.sh` 里 `GITEE_REPO=""`，只有 GitHub 一个源；`--source gitee` 会报配置错误（exit 2）并提示改用 `--source github`。启用 Gitee 镜像后重跑 `make-release.sh` 会自动把 Gitee 地址写进去，**无需改脚本**。
- 回退条件：`curl` 非 0（网络错误 / 超时 / HTTP 非 2xx）或下载完的包 sha256 不符（每次换源都会删掉半成品重新下）。
- curl 参数：`curl -fsSL --retry 2 --connect-timeout 15 --max-time 300 -o <文件> <URL>`。

## 发版时怎么生成 / 怎么验

`scripts/make-release.sh --variant direct` 打完 zip 与 appcast 后会：

1. 读模板 `scripts/install.sh`，把 `__APP_VERSION__` / `__ZIP_SHA256__` / `__GITHUB_REPO__` / `__GITEE_REPO__` 换成真实值，写 `build/release/install.sh`（`chmod +x`）。
2. 断言：没有占位符残留；`bash -n` 通过；内嵌 `APP_VERSION` / `ZIP_SHA256` 与 zip 实际版本号 / sha256 一致；`--dry-run` 输出含版本、sha、GitHub 地址（配了 Gitee 还含 Gitee 地址）；用 `--local-zip <zip> --install-dir <临时目录> --no-open` 冒烟装一遍，校验装出的 `TRequestVariant=direct`、版本号、无 quarantine。任何一条失败 → `make-release.sh` 非 0 退出（release.sh 会回滚版本号与文档）。
3. 资产上传：`scripts/release.conf` 的 direct `RELEASE_ASSETS` 已带 `build/release/install.sh`（GitHub Release 与 Gitee Release 用同一份列表）。`release.sh` 还会断言 direct 资产必须含 install.sh、store 资产不得含 install.sh。
4. `--variant store` 不生成、不上传 install.sh（store 包没有自更新，装它请走 App Store / Xcode）。

## 测试与本地验证

- `Tests/TRequestAppTests/InstallScriptTests.swift`（28 项，`bash scripts/test.sh` 里跑）：
  - 模板：占位符、`bash -n`、可执行位、bash 3.2 安全（无 `declare -A` / `mapfile` / `readarray`）、必需片段（下载 / 校验 / 解压 / SIGTERM / 备份回滚 / `xattr -dr com.apple.quarantine` / 全部参数）、模板直跑报错、`--help`。
  - dry-run：版本 / sha / GitHub URL / 安装路径；GitHub 先于 Gitee；`--source gitee` / `--from-gitee` 只列 Gitee；未配 Gitee 时 `--source gitee` 退出 2；不创建安装目录。
  - 端到端（临时目录 + 假 `tRequest.app` bundle + `ditto` 打 zip，用 `/bin/bash` 3.2 实跑）：本地 zip 安装成功并清掉所有 quarantine（Info.plist 里两个文件预置了 quarantine 属性）、`--no-open` 不打开；sha256 不符失败且不装任何东西；store 变体拒装；版本不符拒装；覆盖安装先备份并替换；复制失败（测试注入 `TREQUEST_INSTALL_TEST_FAIL_INSTALL=1`）回滚恢复上一版；`--version` 覆盖 + `--sha256` 语义。
  - 下载回退（PATH 里放假 `curl`，不联网）：GitHub 失败 → Gitee 成功；GitHub 下到坏包（sha256 不符）→ 换 Gitee 成功；两个源都失败 → 非 0 不装；没配 Gitee 不回退。
  - 发版接入：`make-release.sh` 生成 / 断言片段与 store 分支位置、`release.conf` 两个变体解析出的 `RELEASE_ASSETS`、`release.sh` 的资产断言。
  - 进程守护兼容（#91）：用 clang 编一个不会退出的假 `tRequest` 进程从目标路径跑起来 + 写 `running.json` → 再跑 install.sh：旧进程被 SIGTERM（signal 15）、属于它的 running 标记被删（守护不会中途拉起 / 不记异常退出）；标记的 pid 属于别的**活**进程 → 不删；标记的 pid 已死（陈旧残留）→ 删；没有标记 → 静默；install.sh 里的标记路径与 `TRequestCore` 的 `WatchdogStore` / `AppVariant` 常量一致，且不碰 `state.json`。
  - 更新替换兼容（#98，PATH 里垫假 `launchctl` 记录参数 + 调用时旧进程是否还活着，绝不真的 bootout 本机 agent）：覆盖安装先 `launchctl bootout gui/<uid>/io.github.gabinlin1990.trequest.watchdog` 且执行时旧进程还活着（= 在 SIGTERM 之前）；bootout 退出码 1 / 127 都不中断安装；模板里 bootout → SIGTERM → 暂存 → 备份 → `mv` 就位的顺序；`WATCHDOG_LABEL` 与 `TRequestWatchdog.label`（AppWatchdog 配置派生）一致；成功 / 回滚后目标目录只剩 `tRequest.app`（无 `.tRequest-install.*` / `.tRequest-backup.*` 残留）；暂存阶段失败（注入 `TREQUEST_INSTALL_TEST_FAIL_STAGE=1`）旧版完全没被动过。
- `make-release.sh` 自带断言（见上节），每次本地打 direct 包都会实跑 `--local-zip` 冒烟安装。
- 本地手工验证（2026-12-31，feat/install-script；合并 main `98c3cf5`（含 #91 进程守护）后复跑）：
  - `bash scripts/build-app.sh`（direct，ad-hoc）→ `build/tRequest.app` 打 zip（先给 5 个文件注入 `com.apple.quarantine`）→ `bash scripts/install.sh --local-zip <zip> --install-dir /tmp/tr-install-test --no-open`：装出 `/tmp/tr-install-test/tRequest.app`，`TRequestVariant=direct`、版本 `0.1.0`、quarantine 5 → 0、`codesign --verify --deep --strict` 通过；**未用默认参数打开 app**（避免抢焦点）。
  - 合并后 `bash scripts/make-release.sh --variant direct --notes-file docs/RELEASE_NOTES.md`（带 #91 的 watchdog plist 打包 / 签名 / 断言）：生成 `build/release/install.sh`（`APP_VERSION=0.1.0`、`ZIP_SHA256=a60b4f9d…`、`GITHUB_REPO=gabinlin1990/tRequest`、`GITEE_REPO=""`），断言 + 冒烟安装通过；用它装真实产物到临时目录：`Contents/Library/LaunchAgents/io.github.gabinlin1990.trequest.watchdog.plist` 在、`TRequestVariant=direct`、0.1.0、quarantine 0、`codesign --verify --deep --strict` 通过。
  - `bash scripts/make-release.sh --variant store`：只出 `build/store-release/tRequest-0.1.0-store.zip`，不产出 install.sh；用生成的 install.sh 装这个 store zip 被拒（exit 1，`not the direct build`）。
  - 合并后 `bash scripts/test.sh` 全绿 **2233 项**（Core 1581 + App 652）、`bash scripts/lint.sh` 0 失败 0 告警、`xcodebuild -scheme TRequestApp build` BUILD SUCCEEDED 0 warning。
  - 未做：真实 GitHub / Gitee 网络下载（首个 Release 还没发，Gitee 未建仓）；`open` 启动 app 的 GUI 验收；真实 `/Applications` 覆盖安装（避免动本机正在用的 app）。
- 本地手工验证（2026-12-31 #98 `fix/watchdog-update-install`，见 `CHANGELOG.md` `[Unreleased]`）：生成真 `build/release/install.sh` 后 `--local-zip` 装到 `/tmp/... --no-open` 通过（真 `launchctl bootout` 对不存在的 job 返回非 0 也不中断）；假 `launchctl` 日志确认 bootout 参数与顺序。未做：真 `/Applications` 覆盖安装、真守护 kill/拉起 的 GUI 验收（避免动本机正在跑的 app / #97 正在重建）。
