# CI 与工程化检查

> 相关：[路线图](ROADMAP.md) · [发版流程](RELEASE.md) · [架构](ARCHITECTURE.md) · [安全基线](SECURITY.md)
> CI 只做**验证**（单测 / 静态检查 / 覆盖率 / 开发打包），不做发布。发版仍在维护者本机跑（见 §5）。

## 1. GitHub Actions（`.github/workflows/ci.yml`）

| 项 | 值 |
|---|---|
| 触发 | `push` 到 `main`、`pull_request`、`workflow_dispatch`（手动） |
| 并发 | `concurrency: ci-${{ github.workflow }}-${{ github.ref }}`，`cancel-in-progress: true`（同一 ref 只留最新一次） |
| 权限 | `permissions: contents: read`（最小权限；不写 issue / package / release） |
| runner | `macos-15`（GitHub 托管，自带完整 Xcode；不用 `macos-latest`，避免镜像升级悄悄换 Xcode 大版本） |
| 超时 | 每个 job `timeout-minutes: 45` |

两个 job（互不依赖，并行）：

| job | 做什么 | 产物 |
|---|---|---|
| `test` | 1) 打印工具链（`xcode-select -p` / `xcodebuild -version` / `swift --version`）2) `bash scripts/test.sh` 3) `bash scripts/lint.sh` 4) `bash scripts/coverage.sh --out "$RUNNER_TEMP/coverage" --lcov`（`continue-on-error: true`，非阻塞） | artifact `coverage-report`（`coverage.txt` + `summary.txt` + `lcov.info`，保留 7 天） |
| `app-build` | `bash scripts/build-app.sh` 打 `build/tRequest.app`（ad-hoc、不开沙盒，**不启动 GUI**），再校验可执行文件 / 图标 / `codesign --verify` / 版本号 | artifact `tRequest-app`（`build/tRequest.app`，保留 7 天） |

工具链：`scripts/test.sh` 的 `DEVELOPER_DIR` 探测逻辑在 GitHub runner 上直接命中——runner 的 `xcode-select -p` 指向完整 Xcode（如 `/Applications/Xcode_16.x.app/Contents/Developer`），里面有 `XCTest.framework`，所以脚本原样可用，不需要改 `test.sh`，也不需要 workflow 里设 `DEVELOPER_DIR`。本机默认 `xcode-select` 是 CommandLineTools 时，脚本照旧回退 `/Applications/Xcode.app/Contents/Developer`（`coverage.sh` / `build-app.sh` 用同一套探测）。

缓存（`actions/cache@v4`）：缓存 `~/Library/Caches/org.swift.swiftpm`（依赖仓库缓存）与 `.build`；key = `<job 前缀>-${{ runner.os }}-hashFiles('Package.resolved','Package.swift')-${{ github.sha }}`，`restore-keys` 按 `<job 前缀>-<os>-<依赖哈希>-` 前缀复用最近一次缓存。`test` 与 `app-build` 用不同前缀（`swift-test-` / `swift-app-`），互不覆盖；`Package.resolved` 或 `Package.swift` 一变 key 就变，旧缓存只作 restore 来源。

### 不做什么（有意）

- **不跑 `make-release.sh` / `release.sh`**：发布要 Apple Development 证书与 appcast Ed25519 签名私钥（`~/.config/trequest/appcast-signing-key`），只在维护者本机存在；`release.sh` 还要 push + 建 GitHub Release（需要写权限 + 凭据）。最小权限 CI 拿不到也不该拿这些，见 §5。
- **不启动任何 GUI**：`test.sh` / `lint.sh` / `coverage.sh` / `build-app.sh` 全部无窗口；`app-build` 只验证打包与签名，不运行 App。本地想额外验证无界面自检可以跑 `build/tRequest.app/Contents/MacOS/tRequest --self-test`（见 `docs/RELEASE.md`），CI 暂不跑。
- **不跑 bench**：`scripts/bench.sh` 的 GUI 部分依赖真实窗口，无窗口部分耗时也长，暂不进 CI（ROADMAP 0.3 仍留作后续）。
- 除 SwiftPM 拉取 AppUpdater（`Package.swift` 里唯一的 GitHub 依赖）外不联网；测试只连 `127.0.0.1`。

### 首次在 GitHub 上运行的注意事项（未在本机验证）

本机没有 GitHub Actions runner，workflow 只做了 YAML 解析校验（见 §3），本地用等价命令实跑过（§4）。真跑时留意：

- **仓库要先存在并推上去**：`docs/RELEASE.md` 记录 GitHub 仓库当时还没建；建好后 `push`/`pull_request` 才会触发。
- **`macos-15` 镜像的 Xcode 版本**：镜像默认 Xcode 16.x（macOS 15 SDK），本项目 `platforms: [.macOS(.v14)]`。若代码用到了更新的 SDK API（本机 macOS 27 / Xcode 27 工具链）导致 runner 编译不过，把 `runs-on` 改成更新镜像（如 `macos-26` / `macos-latest`）或补一行 `sudo xcode-select -s /Applications/Xcode_<版本>.app`。
- **`actions/*` 版本**：用 `checkout@v4` / `cache@v4` / `upload-artifact@v4`（Node 20 运行时）；node20 被 runner 弃用后需按 GitHub 提示升到对应大版本。
- **`--lcov` 产物大小**：本机实测 `lcov.info` 约 2.2 MB（含经 `-ignore-filename-regex` 过滤后的 138 个源文件），随 artifact 上传没问题。

## 2. 静态检查 `scripts/lint.sh`

零第三方依赖（bash + 系统 grep / awk / git；有 ruby 或 python3 时顺带校验 workflow YAML）。失败（退出码 1）与告警（不影响退出码）两档；误报可对命中行加 `lint:allow-secret` / `lint:allow-print` / `lint:allow-fatal` 注释豁免。

```bash
bash scripts/lint.sh            # 跑全部检查；退出码 0 = 通过，1 = 有严重项
bash scripts/lint.sh --verbose  # 同义（保留参数）
```

| 检查项 | 档位 | 现状（基线 main `ae9b18b` / 2026-12-31） |
|---|---|---|
| 明文密钥 / 令牌（`git grep` 只扫跟踪文件）：私钥头（`PRIVATE KEY` 块）、GitHub `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`、`github_pat_`、`sk-` 长串、AWS `AKIA…`、Slack `xox…`、Google `AIza…` | ✗ 严重 | 7 类 0 命中 |
| 禁止入库的被跟踪文件：`.env*`（`.env.example`/`.sample`/`.template` 除外）、`secrets.json`、`cookies.json`、`.trequest/`、`*.p8`/`*.p12`/`*.pem`/`*.key`/`*.mobileprovision`、`*.profdata`/`*.profraw`、`appcast-signing-key`、`id_rsa` 等私钥 | ✗ 严重 | 0 个 |
| 工作区里有未跟踪的 `.trequest/` / `secrets.json` / `cookies.json` / `.env` | ! 告警 | 无（有也正常，只提醒别 `git add -f`） |
| 仓库根 `.gitignore` 含 `.trequest/`；`ProjectTemplates.swift` 的默认 `.gitignore` 含 `".trequest/"` | ✗ 严重 | 通过 |
| `Sources/` 里的 `print(`（只豁免：`--self-test` 的 `SelfTestEntry.swift` 里 `print(line)`、`SelfTestRunner.swift` 的默认 `Swift.print($0)` echo、代码生成模板里的字符串字面量） | ✗ 严重 | 0 处未豁免 |
| `Sources/` 里的 `fatalError(`（只允许出现在 `init(coder:)` / `init?(coder:)` 前 3 行内） | ✗ 严重 | 1 处（`CodeTextEditor.swift` `init(coder:)`，已豁免）；其它 0 |
| `TODO` / `FIXME` / `HACK`（`Sources/` + `Tests/`） | ! 告警 | 0 处 |
| `try!` / `as!`（`Sources/`） | ! 告警 | 0 处 |
| `scripts/*.sh` 语法（`bash -n`）与可执行位 | ✗ 严重 | 7 个脚本全部通过、均有可执行位 |
| `.github/workflows/*.yml` YAML 可解析（`ruby -ryaml`，无 ruby 时 python3+yaml）+ 有 `run:` 步骤 + 无硬编码令牌 | ✗ 严重 | `ci.yml` 通过 |

说明：当前基线里 `TODO/FIXME/HACK` 和 `try!`/`as!` 都是 0，所以「风格项只告警」在本轮不会漏报；以后新增会打印位置但不卡 CI，方便渐进清理。

## 3. 覆盖率 `scripts/coverage.sh`

```bash
bash scripts/coverage.sh                 # 跑 swift test --enable-code-coverage → 文本总览 + 最低 15 个文件
bash scripts/coverage.sh --print         # 额外打印逐文件表（138 个源文件）
bash scripts/coverage.sh --min 55        # 总行覆盖率低于 55% → 退出码 1（默认读环境变量 COVERAGE_MIN，未设 = 0 不设门槛）
bash scripts/coverage.sh --lcov          # 额外写 lcov.info（便于给外部覆盖率服务）
bash scripts/coverage.sh --skip-test     # 复用上次 --enable-code-coverage 的 profdata，不重跑测试
bash scripts/coverage.sh --out DIR       # 改输出目录（默认 .build/coverage，在 .build 下已被 .gitignore 忽略）
```

- 流程：`swift test --enable-code-coverage` → 从 `swift test --show-codecov-path`（兼容三种输出：`.profdata` 文件 / `codecov/` 目录 / 目录下的 json，最后兜底 `find .build -name default.profdata`）定位 profdata → 在 `swift build --show-bin-path` 下找 `*.xctest` 测试二进制（`TRequestCoreTests` + `TRequestAppTests`，每个都以 `-object` 传给 `llvm-cov`，少传会漏掉 `TRequestApp` 43 个文件）→ `xcrun llvm-cov report -ignore-filename-regex='(\.build/|/Tests/|checkouts)'`。
- 统计范围：只算 `Sources/TRequestCore`（95 文件）+ `Sources/TRequestApp`（43 文件）；`Tests/`、`AppUpdater`（`.build/checkouts`）不计。
- 产物：`<out>/coverage.txt`（llvm-cov report 全文）、`<out>/summary.txt`（`line_coverage=` / `lines_covered=` / `lines_total=` / `lines_missed=` / `region_coverage=` / `function_coverage=`，机器可读）、可选 `<out>/lcov.info`。**不往仓库目录写报告**（`docs/coverage/` 没有目录）——profdata / 报告都在 `.build/` 下，已被 `.gitignore` 忽略，不会把几十 MB 的 profdata 入库。
- 工具链：与 `test.sh` 相同的 `DEVELOPER_DIR` 探测（CommandLineTools 没有 XCTest 时切 `/Applications/Xcode.app/Contents/Developer`）；用 Xcode 自带的 `llvm-cov`（`xcrun llvm-cov`）。

### 实测基线（本机 main `ae9b18b`，2026-12-31，macOS 27.3.1 arm64 / Xcode 27.3）

| 指标 | 数值 |
|---|---:|
| **行覆盖率** | **57.21%**（26,093–26,094 / 45,613 行；未覆盖 19,519–19,520 行） |
| 区域覆盖率 | 67.24% |
| 函数覆盖率 | 60.02–60.06% |
| 测试 | `swift test --enable-code-coverage` 1717 项全绿（Core 1347 + App 370），耗时约 1 分 41 秒（干净 `.build` 含编译） |
| 统计文件 | 138 个源文件（Core 95 + App 43） |
| 复跑浮动 | 两次完整实跑行覆盖都是 57.21%（26,093 / 26,094 差 1 行）、函数 60.02% vs 60.06%：异步 / 时序相关分支略有浮动，属正常 |

为什么只有 57%：`TRequestCore` 逻辑层覆盖不错（多数文件 80–98%），但 `TRequestApp` 的 SwiftUI 视图（`ContentView.swift`、`GitPanelView.swift`、`WebSocketViews.swift`、`Components.swift` 等 15 个文件）没有任何单测实例化，行覆盖为 0%，把总行数拉低了；App 侧可测的逻辑都走 `AppModel` / `*Support.swift`（`AppModel.swift` 79.6%、`AppModel+Git.swift` 95.7%）。所以门槛建议：CI 里默认 `COVERAGE_MIN=0`（只报告）；要卡门槛从实测值下方起步（如 55），并且**只对改动涉及的模块**（Core 逻辑）单独看，别用总行数一刀切。

## 4. 本地复跑（与 CI 等价）

```bash
bash scripts/test.sh                       # 类型检查 + 编译 + 单测（CI test job 第 1 步）
bash scripts/lint.sh                       # 静态检查（CI test job 第 2 步）
bash scripts/coverage.sh                   # 覆盖率（CI test job 第 3 步，非阻塞）
bash scripts/build-app.sh                  # 开发打包（CI app-build job）
```

本机（锁屏 / 无 GUI 环境）验过：`test.sh` 1717 项全绿；`lint.sh` 严重失败 0、告警 0；`coverage.sh --skip-test --lcov` 输出 57.21%（`--min 99` 时退出码 1，门槛生效）；`ruby -ryaml -e 'YAML.load_file(...)' .github/workflows/ci.yml` 可解析。`build-app.sh` 不在本轮重跑（无签名环境、需 release 编译几分钟），CI 里作为 `app-build` job 验证。

## 5. 为什么 release 不在 CI

- `scripts/make-release.sh` 需要 **Apple Development 证书**（Team `47P7D42GZW`，本机钥匙串里的签名身份）和 **appcast Ed25519 私钥**（`~/.config/trequest/appcast-signing-key`，不进仓库）；GH runner 两者都没有，拿不到就会直接失败。
- `scripts/release.sh` 还会 `git push`、打 tag、`gh release create`、可选推 Gitee 镜像——都需要写权限与个人令牌；CI 权限固定 `contents: read`。
- 结论：**发版只在维护者本机跑**（`bash scripts/release.sh --dry-run` 预览 / `bash scripts/release.sh` 真发版，见 `docs/RELEASE.md`）；CI 只保证 `main` 上的提交单测绿、lint 通过、能打出 ad-hoc app 包。等以后要「打 tag 自动出 Release」时再单独设计受保护的发布 workflow（带 secrets、只允许 tag / 手动触发），不在本轮范围。

## 6. 约定（锁屏 / 无 GUI）

- 本仓库的自动化（`test.sh` / `lint.sh` / `coverage.sh` / `build-app.sh` / CI）**一律不启动 GUI、不抢前台、不弹窗**：单测的 HTTP / SSE / WebSocket 测试服务器都只绑 `127.0.0.1`，凭证测试注入内存 key provider（不碰真实 Keychain），`--self-test` 也是无界面模式。
- 任何需要在 CI 里跑的新脚本也要遵守：无窗口、只连回环、退出码 0/1、不写仓库目录（临时产物放 `.build/` 或 `$TMPDIR`）。
