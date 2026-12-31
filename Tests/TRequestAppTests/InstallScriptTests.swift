import XCTest
import AppWatchdog
import TRequestCore
@testable import TRequestApp

/// 一行安装脚本 `scripts/install.sh`（模板）+ 发版接入（`scripts/make-release.sh` / `scripts/release.conf` / `scripts/release.sh`）
/// 的校验，外加用临时目录 + 假 app bundle 实跑 `/bin/bash`（macOS 自带 bash 3.2）的端到端用例。
/// 不联网：下载回退用 PATH 里的假 curl 模拟，安装目标全部在临时目录（不碰 /Applications、不打开 GUI）。
final class InstallScriptTests: XCTestCase {

    /// 从测试文件位置往上找仓库根（`Tests/TRequestAppTests/InstallScriptTests.swift` → 上三级）
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let bashPath = "/bin/bash"

    // MARK: - 基础工具

    private func readRepoFile(_ relativePath: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-install-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    @discardableResult
    private func run(_ executable: String,
                     _ args: [String],
                     cwd: URL? = nil,
                     env extraEnv: [String: String] = [:]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }
        var env = ProcessInfo.processInfo.environment
        for (key, value) in extraEnv { env[key] = value }
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self))
    }

    /// 假 `launchctl`：把参数记到 `FAKE_LAUNCHCTL_LOG`（若设了 `FAKE_LAUNCHCTL_WATCH_PID` 还记下调用那一刻
    /// 那个进程是否还活着 = 判断 bootout 在不在结束旧进程之前），退出码取 `FAKE_LAUNCHCTL_EXIT`（默认 1，
    /// 模拟「job 未登记 / bootout 失败」）。所有 install.sh 用例都垫它，绝不真的 bootout 本机正在用的守护 agent。
    private lazy var fakeLaunchctlBin: URL = {
        let bin = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-fake-launchctl-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: bin) }
        let launchctl = bin.appendingPathComponent("launchctl")
        let script = """
        #!/bin/sh
        log="${FAKE_LAUNCHCTL_LOG:-/dev/null}"
        echo "call $*" >> "$log"
        if [ -n "${FAKE_LAUNCHCTL_WATCH_PID:-}" ]; then
          if /bin/ps -p "$FAKE_LAUNCHCTL_WATCH_PID" -o pid= >/dev/null 2>&1; then
            echo "watch-pid-alive=yes" >> "$log"
          else
            echo "watch-pid-alive=no" >> "$log"
          fi
        fi
        exit "${FAKE_LAUNCHCTL_EXIT:-1}"
        """
        try? script.write(to: launchctl, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launchctl.path)
        return bin
    }()

    @discardableResult
    private func runInstallScript(_ script: URL,
                                  _ args: [String],
                                  env extraEnv: [String: String] = [:]) throws -> (status: Int32, stdout: String, stderr: String) {
        var env = extraEnv
        let basePath = env["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "\(fakeLaunchctlBin.path):\(basePath)"
        return try run(Self.bashPath, [script.path] + args, env: env)
    }

    /// 造一个假 `tRequest.app`（只有 Info.plist 与一个可执行占位文件；codesign 校验会失败但脚本只警告）。
    private func makeFakeApp(in dir: URL, version: String, variant: String, marker: String? = nil) throws -> URL {
        let fm = FileManager.default
        let app = dir.appendingPathComponent("tRequest.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>CFBundleIdentifier</key>
        \t<string>io.github.gabinlin1990.trequest</string>
        \t<key>CFBundleShortVersionString</key>
        \t<string>\(version)</string>
        \t<key>TRequestVariant</key>
        \t<string>\(variant)</string>
        </dict>
        </plist>
        """
        try plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        let exe = macos.appendingPathComponent("tRequest")
        try "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        if let marker {
            try marker.write(to: app.appendingPathComponent("Contents/marker.txt"), atomically: true, encoding: .utf8)
        }
        return app
    }

    /// 用 ditto 把 `<staging>/tRequest.app` 打成 zip（与发版脚本一样的 `ditto -c -k --keepParent`）。
    private func zipApp(_ app: URL, to zip: URL) throws {
        let result = try run("/usr/bin/ditto",
                             ["-c", "-k", "--keepParent", app.lastPathComponent, zip.path],
                             cwd: app.deletingLastPathComponent())
        XCTAssertEqual(result.status, 0, "ditto 打包失败：\(result.stderr)")
    }

    private func sha256(of file: URL) throws -> String {
        let result = try run("/usr/bin/shasum", ["-a", "256", file.path])
        XCTAssertEqual(result.status, 0)
        return result.stdout.split(separator: " ").first.map(String.init) ?? ""
    }

    /// 把 `scripts/install.sh` 模板里的占位符替换成给定值，写到临时目录（发版脚本的产物等价物）。
    @discardableResult
    private func fillTemplate(in dir: URL,
                              version: String,
                              sha: String,
                              githubRepo: String = "gabinlin1990/tRequest",
                              giteeRepo: String = "") throws -> URL {
        var text = try readRepoFile("scripts/install.sh")
        let replacements = [
            ("__APP_VERSION__", version),
            ("__ZIP_SHA256__", sha),
            ("__GITHUB_REPO__", githubRepo),
            ("__GITEE_REPO__", giteeRepo),
        ]
        for (key, value) in replacements {
            XCTAssertTrue(text.contains(key), "scripts/install.sh 模板缺少占位符 \(key)")
            text = text.replacingOccurrences(of: key, with: value)
        }
        let url = dir.appendingPathComponent("install-\(UUID().uuidString.prefix(8)).sh")
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func plistValue(_ key: String, in app: URL) throws -> String {
        let result = try run("/usr/libexec/PlistBuddy",
                             ["-c", "Print :\(key)", app.appendingPathComponent("Contents/Info.plist").path])
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func quarantineAttributeLines(in path: URL) throws -> [String] {
        let result = try run("/usr/bin/xattr", ["-lr", path.path])
        return result.stdout.split(separator: "\n").map(String.init).filter { $0.contains("com.apple.quarantine") }
    }

    private func setQuarantine(on path: URL) throws {
        let result = try run("/usr/bin/xattr", ["-w", "com.apple.quarantine", "0081;00000000;Safari;", path.path])
        XCTAssertEqual(result.status, 0, "xattr -w 失败：\(result.stderr)")
    }

    /// 造一个假 `curl`（放进 PATH 最前面）：按 URL 决定失败 / 给坏包 / 拷贝本地 zip。
    /// 像真 curl 一样把 HTTP 状态码打到 stdout（对应 `-w '%{http_code}'`）：成功 200、失败 404（明确的 4xx → 不重试）。
    /// 模式由 `FAKE_CURL_MODE` 控制：`github-fail`（github 失败，gitee 给真包）、`github-bad-sha`（github 给坏字节，gitee 给真包）、
    /// `all-fail`（都失败）。真包路径在 `FAKE_CURL_ZIP`。
    private func makeFakeCurl(in dir: URL) throws -> URL {
        let bin = dir.appendingPathComponent("fakebin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let curl = bin.appendingPathComponent("curl")
        let script = """
        #!/bin/sh
        out=""
        url=""
        prev=""
        for a in "$@"; do
          if [ "$prev" = "-o" ]; then out="$a"; fi
          prev="$a"
          url="$a"
        done
        case "$url" in
          *github.com*)
            if [ "$FAKE_CURL_MODE" = "github-bad-sha" ]; then
              printf 'not the real zip' > "$out"
              echo 200
              exit 0
            fi
            echo 404
            exit 22
            ;;
          *gitee.com*)
            if [ "$FAKE_CURL_MODE" = "all-fail" ]; then echo 404; exit 22; fi
            cp "$FAKE_CURL_ZIP" "$out"
            echo 200
            exit 0
            ;;
          *)
            echo 404
            exit 22
            ;;
        esac
        """
        try script.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        return bin
    }

    /// 写一个按脚本化序列响应的假 `curl`（测重试 / 续传 / 416 用）。`body` 里可用：
    /// `$out` / `$url`（从参数解析，与 makeFakeCurl 同样的解析方式）、`$CALL`（第几次调用，从 1 开始）、
    /// `$LOG`（调用日志：每次记一行参数，含有没有 `-C -`）。
    /// 返回值 = 假 curl 所在目录（垫在 PATH 最前面）。
    private func makeScriptedCurl(in dir: URL, body: String) throws -> URL {
        let bin = dir.appendingPathComponent("fakebin-scripted")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let curl = bin.appendingPathComponent("curl")
        let script = """
        #!/bin/sh
        out=""
        url=""
        prev=""
        has_resume=no
        for a in "$@"; do
          if [ "$prev" = "-o" ]; then out="$a"; fi
          if [ "$prev" = "-C" ] || [ "$a" = "-C" ]; then has_resume=yes; fi
          prev="$a"
          url="$a"
        done
        state="${FAKE_CURL_STATE:-/dev/null}"
        CALL=0
        if [ -f "$state" ]; then CALL="$(cat "$state")"; fi
        CALL=$((CALL + 1))
        printf '%s' "$CALL" > "$state"
        LOG="${FAKE_CURL_LOG:-/dev/null}"
        if [ "$LOG" != "/dev/null" ]; then
          size=0
          if [ -f "$out" ]; then size="$(wc -c < "$out" | tr -d ' ')"; fi
          echo "call=$CALL resume=$has_resume out_size_before=$size url=$url" >> "$LOG"
        fi
        export CALL out url
        """ + "\n" + body
        try script.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        return bin
    }

    // MARK: - 模板内容与语法

    func testTemplateIsBash32SafeAndHasPlaceholders() throws {
        let template = try readRepoFile("scripts/install.sh")
        XCTAssertTrue(template.contains("set -euo pipefail"))
        XCTAssertTrue(template.contains("APP_VERSION=\"__APP_VERSION__\""))
        XCTAssertTrue(template.contains("ZIP_SHA256=\"__ZIP_SHA256__\""))
        XCTAssertTrue(template.contains("GITHUB_REPO=\"__GITHUB_REPO__\""))
        XCTAssertTrue(template.contains("GITEE_REPO=\"__GITEE_REPO__\""))
        // macOS 自带 /bin/bash 是 3.2：不能用 bash 4 才有的语法
        for bash4Only in ["declare -A", "mapfile", "readarray"] {
            XCTAssertFalse(template.contains(bash4Only), "install.sh 不能用 bash 4 才有的 \(bash4Only)")
        }
        let syntax = try run(Self.bashPath, ["-n", Self.repoRoot.appendingPathComponent("scripts/install.sh").path])
        XCTAssertEqual(syntax.status, 0, "bash -n 失败：\(syntax.stderr)")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: Self.repoRoot.appendingPathComponent("scripts/install.sh").path),
                      "scripts/install.sh 需要可执行位")
    }

    func testTemplateCoversRequiredStepsAndOptions() throws {
        let template = try readRepoFile("scripts/install.sh")
        let required = [
            // 下载：GitHub 优先、Gitee 回退；慢链路加固（连接 / 总时长 / 低速阈值、-C - 续传、脚本内重试 + 退避、
            // 用 -w '%{http_code}' 区分 4xx 与 416；URL 可被环境变量整条覆盖，本地限速服务器实测用）
            "DOWNLOAD_CONNECT_TIMEOUT=20",
            "DOWNLOAD_MAX_TIME=900",
            "DOWNLOAD_SPEED_LIMIT=1024",
            "DOWNLOAD_SPEED_TIME=60",
            "DOWNLOAD_ATTEMPTS=\"${TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS:-4}\"",
            "download_from_source()",
            "--connect-timeout \"$DOWNLOAD_CONNECT_TIMEOUT\" --max-time \"$DOWNLOAD_MAX_TIME\"",
            "--speed-limit \"$DOWNLOAD_SPEED_LIMIT\" --speed-time \"$DOWNLOAD_SPEED_TIME\"",
            "-C - -w '%{http_code}' -o \"$dest\" \"$url\"",
            "TREQUEST_INSTALL_URL_GITHUB",
            "TREQUEST_INSTALL_URL_GITEE",
            "https://github.com/%s/releases/download/v%s/%s-%s.zip",
            "https://gitee.com/%s/releases/download/v%s/%s-%s.zip",
            // 校验
            "shasum -a 256",
            "TRequestVariant",
            "CFBundleShortVersionString",
            "codesign --verify --deep --strict",
            // 解压 / 临时目录 / 清理
            "ditto -x -k",
            "mktemp -d",
            "trap cleanup EXIT",
            // 安装：正常退出旧进程（不用 kill -9）、备份与回滚、去 quarantine、打开
            "kill -TERM",
            "Backing up existing",    // 覆盖安装前先备份旧版（回滚用）
            "rollback",
            // 进程守护兼容：替换前先 launchctl bootout 卸载 agent → SIGTERM 结束旧 app → 清掉残留 running 标记（兜底）
            "launchctl bootout \"gui/${uid}/${WATCHDOG_LABEL}\"",
            "WATCHDOG_LABEL=\"io.github.gabinlin1990.trequest.watchdog\"",
            "Library/Application Support/tRequest/watchdog/running.json",
            "Cleared process-watchdog running marker",
            "Cleared stale process-watchdog running marker",
            "ps -p \"$pid\" -o comm=",
            // 原子替换：目标同卷暂存目录 + 同卷备份目录 + mv（rename）就位
            "mktemp -d \"${DEST_DIR}/.tRequest-install.XXXXXX\"",
            "mktemp -d \"${DEST_DIR}/.tRequest-backup.XXXXXX\"",
            "mv \"$STAGED_APP\" \"$TARGET\"",
            "restoring the previous version",
            "xattr -dr com.apple.quarantine",
            "open \"$TARGET\"",
            // 参数
            "--version", "--sha256", "--local-zip", "--install-dir", "--dry-run", "--no-open",
            "--source", "--from-gitee", "--help",
            // 默认 / 回退安装目录
            "/Applications", "${HOME}/Applications",
        ]
        for needle in required {
            XCTAssertTrue(template.contains(needle), "scripts/install.sh 缺少必需片段：\(needle)")
        }
        // 顺序：bootout 守护 → 结束旧进程 → 同卷暂存 → 备份旧版 → mv 就位
        let bootoutIndex = try XCTUnwrap(template.range(of: "stop_watchdog_agent\n  OLD_PIDS="))
        let termIndex = try XCTUnwrap(template.range(of: "kill -TERM $OLD_PIDS"))
        let stageIndex = try XCTUnwrap(template.range(of: "STAGING_DIR=\"$(mktemp -d \"${DEST_DIR}/.tRequest-install.XXXXXX\")\""))
        let backupIndex = try XCTUnwrap(template.range(of: "BACKUP_DIR=\"$(mktemp -d \"${DEST_DIR}/.tRequest-backup.XXXXXX\")\""))
        let swapIndex = try XCTUnwrap(template.range(of: "mv \"$STAGED_APP\" \"$TARGET\""))
        XCTAssertLessThan(bootoutIndex.lowerBound, termIndex.lowerBound, "bootout 必须在结束旧进程之前")
        XCTAssertLessThan(termIndex.lowerBound, stageIndex.lowerBound, "先结束旧进程再动文件")
        XCTAssertLessThan(stageIndex.lowerBound, backupIndex.lowerBound, "先暂存新版本再备份旧版")
        XCTAssertLessThan(backupIndex.lowerBound, swapIndex.lowerBound, "备份后才 mv 就位")
        // 不能用 kill -9 杀旧 app（只看代码行，注释里「不用 kill -9」的说明不算）
        let codeLines = template.split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        XCTAssertFalse(codeLines.contains { $0.contains("kill -9") }, "install.sh 不能用 kill -9 杀旧 app")
        // 旧的下载参数不能回来：--max-time 300 在 20–30 KB/s 慢链路上装不完 10.7 MB 包；
        // curl 内置 --retry 实测不续传（重试时从 0 重下），重试必须由脚本循环 + -C - 负责
        XCTAssertFalse(codeLines.contains { $0.contains("--max-time 300") }, "不能回到 --max-time 300（慢链路必超时）")
        XCTAssertFalse(codeLines.contains { $0.contains("--retry 2") || $0.contains("--retry-all-errors") },
                       "curl 内置 --retry 不续传（实测重试时从 0 重下），重试由脚本循环 + -C - 负责")
        for needle in ["[ \"$DL_HTTP_CODE\" = \"416\" ]", "[ \"$rc\" -eq 33 ]", "[ \"$rc\" -eq 36 ]",
                       "resume rejected", "discarding partial file"] {
            XCTAssertTrue(template.contains(needle), "install.sh 缺续传边界处理片段：\(needle)")
        }
        XCTAssertTrue(template.contains("set -euo pipefail"), "需要 set -euo pipefail")
    }

    func testUnconfiguredTemplateRefusesToRun() throws {
        let template = Self.repoRoot.appendingPathComponent("scripts/install.sh")
        let result = try runInstallScript(template, [])
        XCTAssertEqual(result.status, 2, "模板（占位符没替换）直接运行应报配置错误")
        XCTAssertTrue(result.stderr.contains("模板"), "应提示这是模板、去 Release 下生成的 install.sh：\(result.stderr)")
        XCTAssertTrue(result.stderr.contains("releases/latest"), "应给出 Release 下载地址：\(result.stderr)")
    }

    func testHelpListsOptions() throws {
        let template = Self.repoRoot.appendingPathComponent("scripts/install.sh")
        let result = try runInstallScript(template, ["--help"])
        XCTAssertEqual(result.status, 0)
        for flag in ["--version", "--sha256", "--local-zip", "--install-dir", "--dry-run", "--no-open",
                     "--source", "--from-gitee", "--help"] {
            XCTAssertTrue(result.stdout.contains(flag), "--help 应列出 \(flag)")
        }
        // 未知参数 → 退出码 2
        let unknown = try runInstallScript(template, ["--definitely-not-a-flag"])
        XCTAssertEqual(unknown.status, 2)
    }

    // MARK: - dry-run（不写盘 / URL 组装 / 源选择）

    func testDryRunPrintsPlanAndWritesNothing() throws {
        let dir = try makeTempDir()
        let sha = String(repeating: "a", count: 64)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let dest = dir.appendingPathComponent("dest")
        let result = try runInstallScript(script, ["--dry-run", "--install-dir", dest.path])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stdout.contains("1.2.3"))
        XCTAssertTrue(result.stdout.contains(sha))
        XCTAssertTrue(result.stdout.contains("https://github.com/gabinlin1990/tRequest/releases/download/v1.2.3/tRequest-1.2.3.zip"),
                      "dry-run 应打印 GitHub 下载地址：\(result.stdout)")
        XCTAssertFalse(result.stdout.contains("gitee.com"), "GITEE_REPO 为空时不应出现 Gitee 地址")
        XCTAssertTrue(result.stdout.contains(dest.appendingPathComponent("tRequest.app").path))
        XCTAssertFalse(result.stdout.contains("no-open"), "默认 open: yes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path), "dry-run 不应创建安装目录")
    }

    func testDryRunSourceSelectionAndGiteeFallbackURL() throws {
        let dir = try makeTempDir()
        let sha = String(repeating: "b", count: 64)
        let script = try fillTemplate(in: dir, version: "2.0.0", sha: sha, giteeRepo: "mirror/tRequest")
        let githubURL = "https://github.com/gabinlin1990/tRequest/releases/download/v2.0.0/tRequest-2.0.0.zip"
        let giteeURL = "https://gitee.com/mirror/tRequest/releases/download/v2.0.0/tRequest-2.0.0.zip"

        // 默认：github 先、gitee 后
        let auto = try runInstallScript(script, ["--dry-run", "--install-dir", dir.path])
        XCTAssertEqual(auto.status, 0, auto.stderr)
        let githubIndex = try XCTUnwrap(auto.stdout.range(of: githubURL)?.lowerBound)
        let giteeIndex = try XCTUnwrap(auto.stdout.range(of: giteeURL)?.lowerBound)
        XCTAssertLessThan(githubIndex, giteeIndex, "GitHub 应排在 Gitee 前面")

        // --source gitee / --from-gitee：只有 Gitee
        for args in [["--source", "gitee"], ["--from-gitee"]] {
            let giteeOnly = try runInstallScript(script, ["--dry-run", "--install-dir", dir.path] + args)
            XCTAssertEqual(giteeOnly.status, 0, "\(args)：\(giteeOnly.stderr)")
            XCTAssertTrue(giteeOnly.stdout.contains(giteeURL))
            XCTAssertFalse(giteeOnly.stdout.contains("github.com"), "强制 gitee 时不应列出 GitHub：\(args)")
        }

        // --source github：只有 GitHub
        let githubOnly = try runInstallScript(script, ["--dry-run", "--source", "github", "--install-dir", dir.path])
        XCTAssertEqual(githubOnly.status, 0, githubOnly.stderr)
        XCTAssertTrue(githubOnly.stdout.contains(githubURL))
        XCTAssertFalse(githubOnly.stdout.contains("gitee.com"))

        // 没配 Gitee 却强制 --source gitee → 配置错误退出 2
        let noGitee = try fillTemplate(in: dir, version: "2.0.0", sha: sha, giteeRepo: "")
        let forced = try runInstallScript(noGitee, ["--dry-run", "--source", "gitee", "--install-dir", dir.path])
        XCTAssertEqual(forced.status, 2, "GITEE_REPO 为空时 --source gitee 应报配置错误")
        XCTAssertTrue(forced.stderr.contains("GITEE_REPO"))
    }

    func testTemplateWorksWithLocalZipWhenGivenValues() throws {
        // 仓库里的模板本身（未注入）也能在显式 --version / --sha256 / --local-zip 下 dry-run（方便本地试）
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let template = Self.repoRoot.appendingPathComponent("scripts/install.sh")
        let result = try runInstallScript(template, ["--dry-run", "--version", "1.2.3", "--sha256", sha,
                                                     "--local-zip", zip.path, "--install-dir", dir.path])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stdout.contains("1.2.3"))
        XCTAssertTrue(result.stdout.contains(sha))
        XCTAssertTrue(result.stdout.contains("zip:"), "dry-run 应指出用本地 zip：\(result.stdout)")
    }

    // MARK: - 端到端：本地 zip 安装 / sha 校验 / 变体与版本校验

    func testLocalZipInstallVerifiesShaClearsQuarantineAndInstalls() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "fresh")
        // 模拟浏览器下载压缩包后带进来的隔离属性
        try setQuarantine(on: app.appendingPathComponent("Contents/Info.plist"))
        try setQuarantine(on: app.appendingPathComponent("Contents/MacOS/tRequest"))
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let dest = dir.appendingPathComponent("dest")

        let result = try runInstallScript(script, ["--local-zip", zip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(result.status, 0, "安装失败：\(result.stderr)\n\(result.stdout)")
        let installed = dest.appendingPathComponent("tRequest.app")
        XCTAssertEqual(try plistValue("TRequestVariant", in: installed), "direct")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: installed), "1.2.3")
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker.txt"), encoding: .utf8), "fresh")
        XCTAssertTrue(try quarantineAttributeLines(in: installed).isEmpty, "安装后不应残留 com.apple.quarantine")
        XCTAssertTrue(result.stdout.contains("sha256 verified"))
        XCTAssertTrue(result.stdout.contains("Cleared com.apple.quarantine"), "应报告清掉了 quarantine：\(result.stdout)")
        // --no-open：不应尝试打开（不会出现 open 行）
        XCTAssertFalse(result.stdout.contains("Opening "))
    }

    func testShaMismatchFailsAndInstallsNothing() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "x")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let bogusSha = String(repeating: "0", count: 64)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: bogusSha)
        let dest = dir.appendingPathComponent("dest")

        let result = try runInstallScript(script, ["--local-zip", zip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertNotEqual(result.status, 0, "sha256 不匹配必须失败")
        XCTAssertTrue(result.stderr.contains("sha256 mismatch"), "应说明 sha256 不匹配：\(result.stderr)")
        XCTAssertTrue(result.stderr.contains("Nothing was installed"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("tRequest.app").path),
                       "sha256 不匹配时不应装出 app")
    }

    func testRefusesNonDirectVariant() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "store")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let dest = dir.appendingPathComponent("dest")

        let result = try runInstallScript(script, ["--local-zip", zip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertNotEqual(result.status, 0, "store 变体必须拒装")
        XCTAssertTrue(result.stderr.contains("not the direct build"), "应说明不是 direct 变体：\(result.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("tRequest.app").path))
    }

    func testRefusesVersionMismatch() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "9.9.9", variant: "direct")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let dest = dir.appendingPathComponent("dest")

        let result = try runInstallScript(script, ["--local-zip", zip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertNotEqual(result.status, 0, "版本号不一致必须失败")
        XCTAssertTrue(result.stderr.contains("version mismatch"), "应说明版本不一致：\(result.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent("tRequest.app").path))
    }

    // MARK: - 覆盖安装 / 回滚 / --version 覆盖

    func testReinstallReplacesExistingAndFailedInstallRollsBack() throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("dest")

        // 先装旧版（marker = old）
        let stagingOld = try makeTempDir()
        let oldApp = try makeFakeApp(in: stagingOld, version: "1.0.0", variant: "direct", marker: "old")
        let oldZip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(oldApp, to: oldZip)
        let oldScript = try fillTemplate(in: dir, version: "1.0.0", sha: try sha256(of: oldZip))
        let first = try runInstallScript(oldScript, ["--local-zip", oldZip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(first.status, 0, first.stderr)

        // 再装新版（marker = new）→ 走「备份旧版 → 替换」
        let stagingNew = try makeTempDir()
        let newApp = try makeFakeApp(in: stagingNew, version: "1.1.0", variant: "direct", marker: "new")
        let newZip = dir.appendingPathComponent("tRequest-1.1.0.zip")
        try zipApp(newApp, to: newZip)
        let newScript = try fillTemplate(in: dir, version: "1.1.0", sha: try sha256(of: newZip))
        let second = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertTrue(second.stdout.contains("Backing up existing"), "覆盖安装应先备份旧版：\(second.stdout)")
        let installed = dest.appendingPathComponent("tRequest.app")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: installed), "1.1.0")
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker.txt"), encoding: .utf8), "new")

        // 模拟复制新版本失败 → 回滚：旧版（1.1.0 / marker = new）必须还在
        let failed = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"],
                                          env: ["TREQUEST_INSTALL_TEST_FAIL_INSTALL": "1"])
        XCTAssertNotEqual(failed.status, 0, "复制失败应非 0 退出")
        XCTAssertTrue(failed.stderr.contains("restoring the previous version"), "应提示正在回滚：\(failed.stderr)")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: installed), "1.1.0", "回滚后旧版必须还在")
        XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("Contents/marker.txt"), encoding: .utf8), "new",
                       "回滚应还原到上一版（不是被删空）")
    }

    func testVersionOverrideSkipsEmbeddedShaWithWarning() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "2.5.0", variant: "direct", marker: "v250")
        let zip = dir.appendingPathComponent("tRequest-2.5.0.zip")
        try zipApp(app, to: zip)
        // 脚本内嵌 1.2.3 的 sha（随便一个合法 hex）；--version 2.5.0 覆盖版本 → 内嵌 sha 不再适用，只警告
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: String(repeating: "c", count: 64))
        let dest = dir.appendingPathComponent("dest")

        let result = try runInstallScript(script, ["--version", "2.5.0", "--local-zip", zip.path,
                                                   "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(result.status, 0, "覆盖版本且无 --sha256 应警告后继续：\(result.stderr)")
        XCTAssertTrue(result.stderr.contains("skipping integrity check"), "应警告跳过校验：\(result.stderr)")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "2.5.0")

        // 给了 --sha256 就按给定值校验
        let sha250 = try sha256(of: zip)
        let strict = try runInstallScript(script, ["--version", "2.5.0", "--sha256", "\(String(repeating: "d", count: 64))",
                                                   "--local-zip", zip.path, "--install-dir", dir.appendingPathComponent("dest2").path,
                                                   "--no-open"])
        XCTAssertNotEqual(strict.status, 0)
        XCTAssertTrue(strict.stderr.contains("sha256 mismatch"))
        let strictOK = try runInstallScript(script, ["--version", "2.5.0", "--sha256", sha250,
                                                     "--local-zip", zip.path, "--install-dir", dir.appendingPathComponent("dest3").path,
                                                     "--no-open"])
        XCTAssertEqual(strictOK.status, 0, strictOK.stderr)
    }

    // MARK: - 下载回退（假 curl，不联网）

    func testDownloadFallsBackFromGithubToGitee() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "from-gitee")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha, giteeRepo: "mirror/tRequest")
        let fakeBin = try makeFakeCurl(in: dir)
        let dest = dir.appendingPathComponent("dest")
        let path = "\(fakeBin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")"

        // GitHub 失败（curl 非 0）→ 回退 Gitee，成功安装
        let result = try runInstallScript(script, ["--install-dir", dest.path, "--no-open"],
                                          env: ["PATH": path, "FAKE_CURL_MODE": "github-fail", "FAKE_CURL_ZIP": zip.path])
        XCTAssertEqual(result.status, 0, "GitHub 失败后应回退 Gitee 成功：\(result.stderr)\n\(result.stdout)")
        XCTAssertTrue(result.stdout.contains("Downloading https://github.com/gabinlin1990/tRequest/releases/download/v1.2.3/tRequest-1.2.3.zip"))
        XCTAssertTrue(result.stdout.contains("Downloading https://gitee.com/mirror/tRequest/releases/download/v1.2.3/tRequest-1.2.3.zip"))
        XCTAssertTrue(result.stdout.contains("sha256 verified"))
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "1.2.3")

        // GitHub 下到坏包（sha256 不符）→ 拒绝并回退 Gitee
        let dest2 = dir.appendingPathComponent("dest2")
        let badSha = try runInstallScript(script, ["--install-dir", dest2.path, "--no-open"],
                                          env: ["PATH": path, "FAKE_CURL_MODE": "github-bad-sha", "FAKE_CURL_ZIP": zip.path])
        XCTAssertEqual(badSha.status, 0, "GitHub 包 sha256 不符时也应回退 Gitee：\(badSha.stderr)\n\(badSha.stdout)")
        XCTAssertTrue(badSha.stderr.contains("sha256 mismatch from github"), "应报告 GitHub 包校验不符：\(badSha.stderr)")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest2.appendingPathComponent("tRequest.app")), "1.2.3")

        // 两个源都失败 → 非 0，不装
        let dest3 = dir.appendingPathComponent("dest3")
        let allFail = try runInstallScript(script, ["--install-dir", dest3.path, "--no-open"],
                                           env: ["PATH": path, "FAKE_CURL_MODE": "all-fail", "FAKE_CURL_ZIP": zip.path])
        XCTAssertNotEqual(allFail.status, 0)
        XCTAssertTrue(allFail.stderr.contains("could not download"), "应说明下载失败：\(allFail.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest3.appendingPathComponent("tRequest.app").path))

        // 只有 GitHub（GITEE_REPO 为空）且下载失败 → 不回退，非 0
        let githubOnlyScript = try fillTemplate(in: dir, version: "1.2.3", sha: sha, giteeRepo: "")
        let noFallback = try runInstallScript(githubOnlyScript, ["--install-dir", dir.appendingPathComponent("dest4").path, "--no-open"],
                                              env: ["PATH": path, "FAKE_CURL_MODE": "github-fail", "FAKE_CURL_ZIP": zip.path])
        XCTAssertNotEqual(noFallback.status, 0)
        XCTAssertFalse(noFallback.stdout.contains("gitee.com"), "未配置 Gitee 不应尝试 Gitee")
    }

    // MARK: - 慢链路加固：重试 / 断点续传 / 续传边界（假 curl 脚本化响应，不联网）

    /// 断流后按 -C - 续传：第 1 次传输中途被掐断（curl exit 18，留下 100 字节半成品）→ 脚本重试并续传剩下的字节，
    /// 下完的**整份** zip sha256 通过并装上。
    func testInterruptedDownloadResumesWithPartialFileAndVerifiesWholeSha() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "resumed")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let dest = dir.appendingPathComponent("dest")
        let log = dir.appendingPathComponent("curl.log")
        let state = dir.appendingPathComponent("curl.state")

        let fakeBin = try makeScriptedCurl(in: dir, body: """
        if [ "$CALL" = "1" ]; then
          head -c 100 "$FAKE_CURL_ZIP" > "$out"
          echo 200
          exit 18
        elif [ "$CALL" = "2" ]; then
          if [ "$has_resume" != "yes" ]; then echo "missing -C - on retry" >&2; echo 400; exit 1; fi
          if [ "$(wc -c < "$out" | tr -d ' ')" != "100" ]; then echo "partial file not kept for resume" >&2; echo 400; exit 1; fi
          tail -c +101 "$FAKE_CURL_ZIP" >> "$out"
          echo 206
          exit 0
        fi
        echo 500
        exit 1
        """)
        let result = try runInstallScript(script, ["--install-dir", dest.path, "--no-open"], env: [
            "PATH": "\(fakeBin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
            "FAKE_CURL_ZIP": zip.path,
            "FAKE_CURL_LOG": log.path,
            "FAKE_CURL_STATE": state.path,
            "TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY": "0",
        ])
        XCTAssertEqual(result.status, 0, "断流后应续传成功：\(result.stderr)\n\(result.stdout)")
        XCTAssertTrue(result.stderr.contains("retrying in 0s（100 bytes kept for resume）"),
                      "失败时应保留半成品并说明续传起点：\(result.stdout)\n\(result.stderr)")
        XCTAssertTrue(result.stdout.contains("HTTP 206，resumed from 100 bytes"),
                      "第 2 次应带 -C - 从 100 字节续传：\(result.stdout)")
        XCTAssertTrue(result.stdout.contains("sha256 verified"), "续传后仍按整文件校验 sha256：\(result.stdout)")
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(calls.split(separator: "\n").count, 2, "应恰好 2 次 curl 调用：\(calls)")
        XCTAssertTrue(calls.contains("call=2 resume=yes out_size_before=100"),
                      "第 2 次调用必须带 -C - 且看到 100 字节半成品：\(calls)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "resumed")
    }

    /// 续传被拒 → 删掉半成品从头下：
    ///  - HTTP 416：curl 8.x 实测把它当「已经下完」返回退出码 0（所以脚本必须先看状态码，不能当成功）；
    ///  - curl exit 33（服务器忽略 Range 回 200，不支持续传）。
    func testRejectedResumeDiscardsPartialAndRestartsFromScratch() throws {
        for mode in ["416", "33"] {
            let dir = try makeTempDir()
            let staging = try makeTempDir()
            let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "fresh-\(mode)")
            let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
            try zipApp(app, to: zip)
            let sha = try sha256(of: zip)
            let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
            let dest = dir.appendingPathComponent("dest")
            let log = dir.appendingPathComponent("curl.log")
            let state = dir.appendingPathComponent("curl.state")
            let fakeBin = try makeScriptedCurl(in: dir, body: """
            if [ "$CALL" = "1" ]; then
              printf 'stale partial bytes' > "$out"
              echo 200
              exit 18
            elif [ "$CALL" = "2" ]; then
              if [ "$FAKE_CURL_REJECT" = "416" ]; then echo 416; exit 0; fi
              echo 200
              exit 33
            elif [ "$CALL" = "3" ]; then
              if [ -e "$out" ]; then echo "partial file not discarded" >&2; echo 400; exit 1; fi
              cp "$FAKE_CURL_ZIP" "$out"
              echo 200
              exit 0
            fi
            echo 500
            exit 1
            """)
            let result = try runInstallScript(script, ["--install-dir", dest.path, "--no-open"], env: [
                "PATH": "\(fakeBin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
                "FAKE_CURL_ZIP": zip.path,
                "FAKE_CURL_LOG": log.path,
                "FAKE_CURL_STATE": state.path,
                "FAKE_CURL_REJECT": mode,
                "TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY": "0",
            ])
            XCTAssertEqual(result.status, 0, "[\(mode)] 续传被拒后应删半成品从头下成功：\(result.stderr)\n\(result.stdout)")
            XCTAssertTrue(result.stderr.contains("resume rejected from github"), "[\(mode)] 应报告续传被拒：\(result.stdout)\n\(result.stderr)")
            XCTAssertTrue(result.stdout.contains("sha256 verified"), "[\(mode)] 从头下完仍要校验 sha256：\(result.stdout)")
            let calls = try String(contentsOf: log, encoding: .utf8)
            XCTAssertEqual(calls.split(separator: "\n").count, 3, "[\(mode)] 应恰好 3 次 curl 调用：\(calls)")
            XCTAssertTrue(calls.contains("call=3 resume=yes out_size_before=0"),
                          "[\(mode)] 第 3 次应从头下（半成品已删、文件大小 0）：\(calls)")
            XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "1.2.3")
            XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "fresh-\(mode)")
        }
    }

    /// 明确的 4xx（404 等）不重试同一个源：立刻换下一个源（Gitee）并装成功。
    func testHttp404IsNotRetriedAndFallsBackToNextSource() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "gitee")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha, giteeRepo: "mirror/tRequest")
        let dest = dir.appendingPathComponent("dest")
        let log = dir.appendingPathComponent("curl.log")
        let state = dir.appendingPathComponent("curl.state")
        let fakeBin = try makeScriptedCurl(in: dir, body: """
        case "$url" in
          *gitee.com*)
            cp "$FAKE_CURL_ZIP" "$out"
            echo 200
            exit 0
            ;;
        esac
        echo 404
        exit 22
        """)
        let result = try runInstallScript(script, ["--install-dir", dest.path, "--no-open"], env: [
            "PATH": "\(fakeBin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
            "FAKE_CURL_ZIP": zip.path,
            "FAKE_CURL_LOG": log.path,
            "FAKE_CURL_STATE": state.path,
            "TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS": "4",
            "TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY": "0",
        ])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stderr.contains("returned HTTP 404（not retrying this source）"), "404 不该重试：\(result.stdout)\n\(result.stderr)")
        let calls = try String(contentsOf: log, encoding: .utf8)
        XCTAssertEqual(calls.split(separator: "\n").count, 2, "GitHub 只应请求 1 次（404 不重试）+ Gitee 1 次：\(calls)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "gitee")
    }

    /// 一个源重试用尽（瞬时错误，如连接失败）后换下一个源；每个源的尝试次数按 TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS。
    func testTransientFailuresRetryThenFallBackToNextSource() throws {
        let dir = try makeTempDir()
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.2.3", variant: "direct", marker: "fallback")
        let zip = dir.appendingPathComponent("tRequest-1.2.3.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha, giteeRepo: "mirror/tRequest")
        let dest = dir.appendingPathComponent("dest")
        let log = dir.appendingPathComponent("curl.log")
        let state = dir.appendingPathComponent("curl.state")
        let fakeBin = try makeScriptedCurl(in: dir, body: """
        case "$url" in
          *gitee.com*)
            cp "$FAKE_CURL_ZIP" "$out"
            echo 200
            exit 0
            ;;
        esac
        echo 000
        exit 7
        """)
        let result = try runInstallScript(script, ["--install-dir", dest.path, "--no-open"], env: [
            "PATH": "\(fakeBin.path):\(ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")",
            "FAKE_CURL_ZIP": zip.path,
            "FAKE_CURL_LOG": log.path,
            "FAKE_CURL_STATE": state.path,
            "TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS": "3",
            "TREQUEST_INSTALL_DOWNLOAD_RETRY_DELAY": "0",
        ])
        XCTAssertEqual(result.status, 0, "GitHub 重试用尽后应回退 Gitee：\(result.stderr)\n\(result.stdout)")
        XCTAssertTrue(result.stderr.contains("attempt 1/3 from github failed"), "\(result.stdout)\n\(result.stderr)")
        XCTAssertTrue(result.stderr.contains("attempt 2/3 from github failed"), "\(result.stdout)\n\(result.stderr)")
        XCTAssertTrue(result.stderr.contains("download failed from github, trying next source if any"), "\(result.stderr)")
        XCTAssertTrue(result.stdout.contains("downloaded from gitee"), "\(result.stdout)")
        let calls = try String(contentsOf: log, encoding: .utf8)
        let githubCalls = calls.split(separator: "\n").filter { $0.contains("github.com") }
        let giteeCalls = calls.split(separator: "\n").filter { $0.contains("gitee.com") }
        XCTAssertEqual(githubCalls.count, 3, "GitHub 应按 TREQUEST_INSTALL_DOWNLOAD_ATTEMPTS=3 尝试 3 次：\(calls)")
        XCTAssertEqual(giteeCalls.count, 1, "Gitee 命中一次即成功：\(calls)")
    }

    /// 下载地址可被环境变量整条覆盖（本地限速服务器实测 / 自建镜像用）；设了覆盖即视为该源可用（模板没注入仓库名也能 dry-run）。
    func testDownloadURLsCanBeOverriddenByEnvironment() throws {
        let dir = try makeTempDir()
        let sha = String(repeating: "e", count: 64)
        let override = "http://127.0.0.1:9/tRequest-1.2.3.zip"
        let script = try fillTemplate(in: dir, version: "1.2.3", sha: sha)
        let result = try runInstallScript(script, ["--dry-run", "--install-dir", dir.appendingPathComponent("dest").path],
                                          env: ["TREQUEST_INSTALL_URL_GITHUB": override])
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stdout.contains(override), "应显示覆盖后的 GitHub 地址：\(result.stdout)")
        XCTAssertFalse(result.stdout.contains("https://github.com/"), "覆盖后不应再拼 GitHub 地址")

        // 模板本身（仓库名还是占位符）+ 环境变量覆盖 → 也视为该源可用
        let template = Self.repoRoot.appendingPathComponent("scripts/install.sh")
        let templateRun = try runInstallScript(template, ["--dry-run", "--version", "1.2.3", "--sha256", sha,
                                                          "--install-dir", dir.appendingPathComponent("dest").path],
                                               env: ["TREQUEST_INSTALL_URL_GITHUB": override])
        XCTAssertEqual(templateRun.status, 0, templateRun.stderr)
        XCTAssertTrue(templateRun.stdout.contains(override), templateRun.stdout)
    }

    // MARK: - 进程守护兼容（#91：SIGTERM 结束旧 app 不会走 applicationWillTerminate → running 标记残留会被守护拉起）

    /// 用 clang 编一个只会 sleep 的假 `tRequest` 可执行文件（直接拷 /bin/sleep 会被 AMFI 杀掉，rc 137）。
    private func buildSleepingExecutable(at url: URL) throws {
        let source = url.deletingLastPathComponent().appendingPathComponent("fake-main.c")
        try "#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let result = try run("/usr/bin/xcrun", ["clang", "-o", url.path, source.path])
        XCTAssertEqual(result.status, 0, "编译假 tRequest 可执行文件失败：\(result.stderr)")
    }

    private struct RunningTarget {
        let dest: URL
        let home: URL
        let zip: URL
        let script: URL
        let process: Process
        let marker: URL
    }

    /// 装一份假 direct app（1.0.0）到 `$dir/dest`，把主可执行文件换成常驻的假 tRequest 并启动它（模拟用户正在跑的旧版），
    /// 同时准备好它对应的守护 running 标记路径（`$HOME` 指向临时目录，不碰真实用户目录）。
    private func stageRunningTarget(in dir: URL) throws -> RunningTarget {
        let staging = try makeTempDir()
        let app = try makeFakeApp(in: staging, version: "1.0.0", variant: "direct", marker: "old")
        let zip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(app, to: zip)
        let sha = try sha256(of: zip)
        let script = try fillTemplate(in: dir, version: "1.0.0", sha: sha)
        let dest = dir.appendingPathComponent("dest")
        let home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let first = try runInstallScript(script, ["--local-zip", zip.path, "--install-dir", dest.path, "--no-open"],
                                         env: ["HOME": home.path])
        XCTAssertEqual(first.status, 0, first.stderr)
        let installed = dest.appendingPathComponent("tRequest.app")
        let exe = installed.appendingPathComponent("Contents/MacOS/tRequest")
        try FileManager.default.removeItem(at: exe)
        try buildSleepingExecutable(at: exe)

        let process = Process()
        process.executableURL = exe
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        var seen = false
        for _ in 0..<60 {
            let check = try run("/bin/ps", ["-p", "\(process.processIdentifier)", "-o", "comm="])
            if check.stdout.contains("\(installed.path)/Contents/MacOS/tRequest") { seen = true; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(seen, "假 tRequest 进程应以目标路径的可执行路径出现在 ps 里")

        let markerDir = home.appendingPathComponent("Library/Application Support/tRequest/watchdog")
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let marker = markerDir.appendingPathComponent("running.json")
        return RunningTarget(dest: dest, home: home, zip: zip, script: script, process: process, marker: marker)
    }

    private func writeMarker(_ marker: URL, pid: Int32) throws {
        try "{\"schemaVersion\":1,\"pid\":\(pid),\"startedAt\":0,\"version\":\"1.0.0\"}"
            .write(to: marker, atomically: true, encoding: .utf8)
    }

    func testReplacingRunningTargetQuitsItAndClearsItsWatchdogMarker() throws {
        let dir = try makeTempDir()
        let target = try stageRunningTarget(in: dir)
        try writeMarker(target.marker, pid: target.process.processIdentifier)

        let second = try runInstallScript(target.script,
                                          ["--local-zip", target.zip.path, "--install-dir", target.dest.path, "--no-open"],
                                          env: ["HOME": target.home.path])
        XCTAssertEqual(second.status, 0, "应能结束旧进程并覆盖安装：\(second.stderr)\n\(second.stdout)")
        XCTAssertTrue(second.stdout.contains("Quitting running tRequest"), "应识别从目标路径跑的旧进程：\(second.stdout)")
        target.process.waitUntilExit()
        XCTAssertEqual(target.process.terminationReason, .uncaughtSignal, "旧进程应被 SIGTERM 结束（不是 kill -9）")
        XCTAssertEqual(target.process.terminationStatus, 15)
        XCTAssertTrue(second.stdout.contains("Cleared process-watchdog running marker"),
                      "应清掉属于旧进程的守护 running 标记：\(second.stdout)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.marker.path),
                       "running 标记不删 → 守护 3 秒后会在安装中途把 app 拉起来（并记一次异常退出）")
    }

    /// 起一个与 tRequest 无关的常驻进程（模拟「另一个路径跑的同名 app」写的 running 标记主人）。
    private func spawnForeignSleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        return process
    }

    func testQuittingTargetLeavesWatchdogMarkerOfAnotherLiveProcessAlone() throws {
        let dir = try makeTempDir()
        let target = try stageRunningTarget(in: dir)
        // 标记里的 pid 属于**另一个还活着的进程**（例如另一个路径跑的同名 app 写的）→ 不能删
        let foreign = try spawnForeignSleeper()
        let foreignPid = foreign.processIdentifier
        try writeMarker(target.marker, pid: foreignPid)

        let second = try runInstallScript(target.script,
                                          ["--local-zip", target.zip.path, "--install-dir", target.dest.path, "--no-open"],
                                          env: ["HOME": target.home.path])
        XCTAssertEqual(second.status, 0, second.stderr)
        target.process.waitUntilExit()
        XCTAssertEqual(target.process.terminationStatus, 15, "旧进程仍应被结束")
        XCTAssertFalse(second.stdout.contains("Cleared process-watchdog running marker"))
        XCTAssertFalse(second.stdout.contains("Cleared stale process-watchdog running marker"))
        let stillThere = try String(contentsOf: target.marker, encoding: .utf8)
        XCTAssertTrue(stillThere.contains("\"pid\":\(foreignPid)"), "别人的 running 标记不应被删：\(stillThere)")
    }

    /// 兜底：标记里的 pid 已经死了（陈旧残留，例如上次异常退出 / 旧版被 SIGTERM 后没清掉）→ 删掉。
    func testStaleWatchdogMarkerOfDeadPidIsRemoved() throws {
        let dir = try makeTempDir()
        let target = try stageRunningTarget(in: dir)
        let dead = Process()
        dead.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try dead.run()
        dead.waitUntilExit()
        let deadPid = dead.processIdentifier
        try writeMarker(target.marker, pid: deadPid)

        let second = try runInstallScript(target.script,
                                          ["--local-zip", target.zip.path, "--install-dir", target.dest.path, "--no-open"],
                                          env: ["HOME": target.home.path])
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertTrue(second.stdout.contains("Cleared stale process-watchdog running marker"),
                      "pid 已死的陈旧 running 标记应被清掉：\(second.stdout)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.marker.path))
    }

    /// 正常退出已经删掉标记（文件不存在）→ 静默，不打印任何 Cleared 行、不报错。
    func testNoWatchdogMarkerIsSilent() throws {
        let dir = try makeTempDir()
        let target = try stageRunningTarget(in: dir)
        // 不放 running.json

        let second = try runInstallScript(target.script,
                                          ["--local-zip", target.zip.path, "--install-dir", target.dest.path, "--no-open"],
                                          env: ["HOME": target.home.path])
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertFalse(second.stdout.contains("Cleared process-watchdog running marker"))
        XCTAssertFalse(second.stdout.contains("Cleared stale"))
        XCTAssertFalse(second.stderr.contains("watchdog"))
    }

    /// bootout 参数正确、且在结束旧进程之前先执行（假 launchctl 记录调用时旧进程还活着）、失败也不中断安装。
    func testInstallBootsOutWatchdogAgentBeforeQuittingOldApp() throws {
        let dir = try makeTempDir()
        let target = try stageRunningTarget(in: dir)
        try writeMarker(target.marker, pid: target.process.processIdentifier)
        let log = dir.appendingPathComponent("launchctl.log")
        let uid = getuid()

        let second = try runInstallScript(target.script,
                                          ["--local-zip", target.zip.path, "--install-dir", target.dest.path, "--no-open"],
                                          env: ["HOME": target.home.path,
                                                "FAKE_LAUNCHCTL_LOG": log.path,
                                                "FAKE_LAUNCHCTL_WATCH_PID": "\(target.process.processIdentifier)",
                                                "FAKE_LAUNCHCTL_EXIT": "1"])
        XCTAssertEqual(second.status, 0, "bootout 返回非 0 也不能中断安装：\(second.stderr)\n\(second.stdout)")
        let calls = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertTrue(calls.contains("call bootout gui/\(uid)/io.github.gabinlin1990.trequest.watchdog"),
                      "必须先 launchctl bootout gui/$UID/io.github.gabinlin1990.trequest.watchdog（实际调用：\(calls)）")
        XCTAssertTrue(calls.contains("watch-pid-alive=yes"),
                      "bootout 时旧进程必须还活着（= bootout 在 SIGTERM 结束旧进程之前）")
        let bootoutLine = try XCTUnwrap(second.stdout.range(of: "Stopping process-watchdog agent"))
        let quitLine = try XCTUnwrap(second.stdout.range(of: "Quitting running tRequest"))
        XCTAssertLessThan(bootoutLine.lowerBound, quitLine.lowerBound, "输出顺序：先 bootout 再结束旧进程")
        XCTAssertTrue(second.stdout.contains("Cleared process-watchdog running marker"))
        target.process.waitUntilExit()
        XCTAssertEqual(target.process.terminationStatus, 15)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.marker.path))
    }

    /// launchctl bootout 失败退出码（1 / 127 = 命令不存在）都不中断安装，新版本照常装上。
    func testBootoutFailureDoesNotAbortInstall() throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("dest")
        let stagingOld = try makeTempDir()
        let oldApp = try makeFakeApp(in: stagingOld, version: "1.0.0", variant: "direct", marker: "old")
        let oldZip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(oldApp, to: oldZip)
        let oldScript = try fillTemplate(in: dir, version: "1.0.0", sha: try sha256(of: oldZip))
        let first = try runInstallScript(oldScript, ["--local-zip", oldZip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(first.status, 0, first.stderr)

        let stagingNew = try makeTempDir()
        let newApp = try makeFakeApp(in: stagingNew, version: "1.1.0", variant: "direct", marker: "new")
        let newZip = dir.appendingPathComponent("tRequest-1.1.0.zip")
        try zipApp(newApp, to: newZip)
        let newScript = try fillTemplate(in: dir, version: "1.1.0", sha: try sha256(of: newZip))
        let log = dir.appendingPathComponent("launchctl.log")
        for exitCode in ["1", "127"] {
            let result = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"],
                                              env: ["FAKE_LAUNCHCTL_LOG": log.path, "FAKE_LAUNCHCTL_EXIT": exitCode])
            XCTAssertEqual(result.status, 0, "bootout 退出码 \(exitCode) 不应中断安装：\(result.stderr)\n\(result.stdout)")
            XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "1.1.0")
            XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "new")
            XCTAssertTrue(result.stdout.contains("Stopping process-watchdog agent"))
        }
        let calls = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        XCTAssertTrue(calls.contains("call bootout gui/\(getuid())/io.github.gabinlin1990.trequest.watchdog"))
    }

    /// 原子替换：暂存 / 备份目录都在目标同卷（${DEST_DIR} 里），成功后不留任何 .tRequest-install.* / .tRequest-backup.* 残渣；
    /// 目标目录里除了 tRequest.app 没有别的中间产物。
    func testAtomicSwapLeavesNoStagingOrBackupLeftovers() throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("dest")
        let stagingOld = try makeTempDir()
        let oldApp = try makeFakeApp(in: stagingOld, version: "1.0.0", variant: "direct", marker: "old")
        let oldZip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(oldApp, to: oldZip)
        let oldScript = try fillTemplate(in: dir, version: "1.0.0", sha: try sha256(of: oldZip))
        XCTAssertEqual(try runInstallScript(oldScript, ["--local-zip", oldZip.path, "--install-dir", dest.path, "--no-open"]).status, 0)

        let stagingNew = try makeTempDir()
        let newApp = try makeFakeApp(in: stagingNew, version: "1.1.0", variant: "direct", marker: "new")
        let newZip = dir.appendingPathComponent("tRequest-1.1.0.zip")
        try zipApp(newApp, to: newZip)
        let newScript = try fillTemplate(in: dir, version: "1.1.0", sha: try sha256(of: newZip))
        let second = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"])
        XCTAssertEqual(second.status, 0, second.stderr)
        XCTAssertTrue(second.stdout.contains("Staging new version on the target volume"))
        XCTAssertTrue(second.stdout.contains("Backing up existing"), "覆盖安装要先把旧版移到同卷备份名才能原子换入：\(second.stdout)")

        let entries = try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted()
        XCTAssertEqual(entries, ["tRequest.app"], "目标目录应只剩装好的 tRequest.app（暂存 / 备份目录都清掉了）：\(entries)")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "new")
    }

    /// 回滚后同样不留暂存 / 备份残渣，且旧版完好（marker=old，新版的 marker 文件不在）。
    func testRollbackRestoresOldVersionWithoutLeftovers() throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("dest")
        let stagingOld = try makeTempDir()
        let oldApp = try makeFakeApp(in: stagingOld, version: "1.0.0", variant: "direct", marker: "old")
        let oldZip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(oldApp, to: oldZip)
        let oldScript = try fillTemplate(in: dir, version: "1.0.0", sha: try sha256(of: oldZip))
        XCTAssertEqual(try runInstallScript(oldScript, ["--local-zip", oldZip.path, "--install-dir", dest.path, "--no-open"]).status, 0)

        let stagingNew = try makeTempDir()
        let newApp = try makeFakeApp(in: stagingNew, version: "1.1.0", variant: "direct", marker: "new")
        let newZip = dir.appendingPathComponent("tRequest-1.1.0.zip")
        try zipApp(newApp, to: newZip)
        let newScript = try fillTemplate(in: dir, version: "1.1.0", sha: try sha256(of: newZip))
        let failed = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"],
                                          env: ["TREQUEST_INSTALL_TEST_FAIL_INSTALL": "1"])
        XCTAssertNotEqual(failed.status, 0)
        XCTAssertTrue(failed.stdout.contains("Staging new version on the target volume"))
        XCTAssertTrue(failed.stderr.contains("restoring the previous version"), failed.stderr)
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "1.0.0")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("tRequest.app/Contents/marker.txt"), encoding: .utf8), "old")
        let entries = try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted()
        XCTAssertEqual(entries, ["tRequest.app"], "回滚后目标目录也不应留下暂存 / 备份目录：\(entries)")
    }

    /// 暂存阶段失败（测试注入）：现有 TARGET 完全没被动过（还是旧版），不留暂存 / 备份目录。
    func testStageFailureLeavesExistingInstallUntouched() throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("dest")
        let stagingOld = try makeTempDir()
        let oldApp = try makeFakeApp(in: stagingOld, version: "1.0.0", variant: "direct", marker: "old")
        let oldZip = dir.appendingPathComponent("tRequest-1.0.0.zip")
        try zipApp(oldApp, to: oldZip)
        let oldScript = try fillTemplate(in: dir, version: "1.0.0", sha: try sha256(of: oldZip))
        XCTAssertEqual(try runInstallScript(oldScript, ["--local-zip", oldZip.path, "--install-dir", dest.path, "--no-open"]).status, 0)

        let stagingNew = try makeTempDir()
        let newApp = try makeFakeApp(in: stagingNew, version: "1.1.0", variant: "direct", marker: "new")
        let newZip = dir.appendingPathComponent("tRequest-1.1.0.zip")
        try zipApp(newApp, to: newZip)
        let newScript = try fillTemplate(in: dir, version: "1.1.0", sha: try sha256(of: newZip))
        let failed = try runInstallScript(newScript, ["--local-zip", newZip.path, "--install-dir", dest.path, "--no-open"],
                                          env: ["TREQUEST_INSTALL_TEST_FAIL_STAGE": "1"])
        XCTAssertNotEqual(failed.status, 0)
        XCTAssertTrue(failed.stderr.contains("could not stage new version"), failed.stderr)
        XCTAssertFalse(failed.stderr.contains("restoring the previous version"), "暂存失败还没动旧版，不需要回滚")
        XCTAssertEqual(try plistValue("CFBundleShortVersionString", in: dest.appendingPathComponent("tRequest.app")), "1.0.0")
        let entries = try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted()
        XCTAssertEqual(entries, ["tRequest.app"], "暂存失败只清掉自己的暂存目录，不碰旧版：\(entries)")
    }

    #if !TREQUEST_STORE
    func testWatchdogMarkerPathMatchesAppWatchdogConfiguration() throws {
        let template = try readRepoFile("scripts/install.sh")
        // install.sh 里写死的路径必须跟 AppWatchdog 包的目录约定（tRequest 配置）一致
        let expectedSuffix = "Library/Application Support/\(AppVariant.directApplicationSupportSubdirectory)/\(WatchdogStore.directoryName)/\(WatchdogStore.runningMarkerFileName)"
        XCTAssertEqual(expectedSuffix, "Library/Application Support/tRequest/watchdog/running.json")
        XCTAssertEqual(expectedSuffix,
                       "Library/Application Support/\(TRequestWatchdog.configuration.applicationSupportSubdirectory)/watchdog/running.json")
        XCTAssertTrue(template.contains("${HOME}/\(expectedSuffix)"),
                      "install.sh 的守护 running 标记路径要与 AppWatchdog 配置目录一致：\(expectedSuffix)")
        // 只删 running 标记（= 正常退出）；不碰 state.json（崩溃计数 / 暂停状态由 App 自己管）
        XCTAssertFalse(template.contains("watchdog/state.json"))
        // bootout 用的 LaunchAgent 标签必须跟 AppWatchdog 配置派生的 label 一致
        XCTAssertEqual(TRequestWatchdog.label, "io.github.gabinlin1990.trequest.watchdog")
        XCTAssertEqual(TRequestWatchdog.label, TRequestWatchdog.configuration.label)
        XCTAssertTrue(template.contains("WATCHDOG_LABEL=\"\(TRequestWatchdog.label)\""),
                      "install.sh 的 WATCHDOG_LABEL 要与 AppWatchdog 配置 label 一致")
        XCTAssertTrue(template.contains("launchctl bootout \"gui/${uid}/${WATCHDOG_LABEL}\" >/dev/null 2>&1 || true"),
                      "bootout 失败 / 未登记不能中断安装")
    }
    #endif

    // MARK: - 发版接入（make-release.sh / release.conf / release.sh）

    func testMakeReleaseGeneratesAndVerifiesInstallScript() throws {
        let makeRelease = try readRepoFile("scripts/make-release.sh")
        let required = [
            "INSTALL_TEMPLATE=\"scripts/install.sh\"",
            "build/release/install.sh",
            "__APP_VERSION__",
            "__ZIP_SHA256__",
            "__GITHUB_REPO__",
            "__GITEE_REPO__",
            "chmod +x build/release/install.sh",
            "bash -n build/release/install.sh",
            // 断言：占位符替换干净 / 内嵌 sha、版本与 zip 实际值一致 / dry-run / 本地 zip 冒烟安装
            "还有未替换的占位符",
            "与 zip 实际 sha256",
            "与版本号",
            "build/release/install.sh --dry-run",
            "build/release/install.sh --local-zip",
            "--install-dir",
            "--no-open",
            "TRequestVariant",
            // 生成的 install.sh 必须带 bootout 守护断言（新顺序）
            "launchctl bootout",
            "WATCHDOG_LABEL",
            // 生成的 install.sh 必须带慢链路下载加固片段（-C - 续传 + 脚本内重试 + 900s 上限）
            "download_from_source()",
            "-C - -w",
            "DOWNLOAD_MAX_TIME=900",
        ]
        for needle in required {
            XCTAssertTrue(makeRelease.contains(needle), "scripts/make-release.sh 缺少 install.sh 接入片段：\(needle)")
        }
        // store 变体在生成 install.sh 之前就 exit（不产出 / 不上传 install.sh）
        let storeBranch = try XCTUnwrap(makeRelease.range(of: "# ---------- store 变体：只本地打包"))
        let installSection = try XCTUnwrap(makeRelease.range(of: "# ---------- 生成 install.sh"))
        let storeExit = try XCTUnwrap(makeRelease.range(of: "exit 0", range: storeBranch.lowerBound..<installSection.lowerBound),
                                      "store 分支必须在 install.sh 生成之前 exit 0")
        XCTAssertLessThan(storeExit.lowerBound, installSection.lowerBound)
        // store 分支里不能生成 install.sh
        let storeBlock = String(makeRelease[storeBranch.lowerBound..<storeExit.lowerBound])
        XCTAssertFalse(storeBlock.contains("INSTALL_TEMPLATE"), "store 分支不应生成 install.sh")
        XCTAssertTrue(storeBlock.contains("不生成 install.sh"), "store 分支说明里应写明不生成 install.sh")

        let syntax = try run(Self.bashPath, ["-n", Self.repoRoot.appendingPathComponent("scripts/make-release.sh").path])
        XCTAssertEqual(syntax.status, 0, "make-release.sh bash -n 失败：\(syntax.stderr)")
    }

    func testReleaseConfPutsInstallScriptOnlyInDirectAssets() throws {
        let conf = try readRepoFile("scripts/release.conf")
        let directBlock = try XCTUnwrap(conf.range(of: "  direct)"))
        let storeBlock = try XCTUnwrap(conf.range(of: "  store)"))
        let directAssets = String(conf[directBlock.lowerBound..<storeBlock.lowerBound])
        XCTAssertTrue(directAssets.contains("build/release/install.sh"),
                      "direct 变体的 RELEASE_ASSETS 必须包含 build/release/install.sh（Gitee 上传也用同一列表）")
        XCTAssertTrue(directAssets.contains("appcast.json"))
        let afterStore = String(conf[storeBlock.lowerBound...])
        XCTAssertFalse(afterStore.contains("install.sh\""), "store 变体的 RELEASE_ASSETS 不能包含 install.sh")
        XCTAssertFalse(conf.contains("RELEASE_ASSETS=( \"build/store-release/${PROJECT_NAME}-{version}-store.zip\" \"build/release/install.sh\""))
    }

    func testReleaseScriptAssertsInstallScriptAssetByVariant() throws {
        let release = try readRepoFile("scripts/release.sh")
        XCTAssertTrue(release.contains("direct 变体的 RELEASE_ASSETS 缺少 build/release/install.sh"),
                      "release.sh 应断言 direct 变体带 install.sh 资产")
        XCTAssertTrue(release.contains("store 变体不能上传 install.sh"),
                      "release.sh 应断言 store 变体不带 install.sh 资产")
        let syntax = try run(Self.bashPath, ["-n", Self.repoRoot.appendingPathComponent("scripts/release.sh").path])
        XCTAssertEqual(syntax.status, 0, "release.sh bash -n 失败：\(syntax.stderr)")
    }

    /// 用真的 source 一下 release.conf，确认 direct / store 两个变体解析出的 RELEASE_ASSETS 符合预期。
    func testReleaseConfResolvesAssetsForEachVariant() throws {
        let conf = Self.repoRoot.appendingPathComponent("scripts/release.conf").path
        let direct = try run(Self.bashPath, ["-c",
            "set -euo pipefail; . \"\(conf)\"; printf '%s\\n' \"${RELEASE_ASSETS[@]:-}\""],
            env: ["VARIANT": "direct"])
        XCTAssertEqual(direct.status, 0, direct.stderr)
        let directAssets = direct.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(directAssets.contains("build/release/tRequest-{version}.zip"))
        XCTAssertTrue(directAssets.contains("build/release/appcast.json"))
        XCTAssertTrue(directAssets.contains("build/release/install.sh"))

        let store = try run(Self.bashPath, ["-c",
            "set -euo pipefail; . \"\(conf)\"; printf '%s\\n' \"${RELEASE_ASSETS[@]:-}\""],
            env: ["VARIANT": "store"])
        XCTAssertEqual(store.status, 0, store.stderr)
        let storeAssets = store.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(storeAssets, ["build/store-release/tRequest-{version}-store.zip"])
        XCTAssertFalse(storeAssets.contains { $0.contains("install.sh") })
    }
}
