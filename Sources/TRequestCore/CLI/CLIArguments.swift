import Foundation

// MARK: - 退出码

/// CLI 退出码（与 README「命令行（CLI）」、`docs/ARCHITECTURE.md` §14 一致）。
///
/// - `0`：全部通过（没有失败 / 取消的项；只有跳过项也算通过）；
/// - `1`：运行完成，但有失败或取消的项；
/// - `2`：用法 / 环境错误（参数不对、不是 tRequest 项目、找不到集合 / 请求 / 环境、数据源无法解析）；
/// - `3`：内部错误（项目打开失败、报告写出失败等）。
public enum CLIExitCode: Int32, Equatable, Sendable {
    case success = 0
    case failures = 1
    case usage = 2
    case internalError = 3
}

/// 用法 / 环境错误：带一句中文说明（直接打到 stderr）。
public struct CLIUsageError: Error, LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: - 解析结果

/// 帮助主题：总览 / `run` 子命令。
public enum CLIHelpTopic: Equatable, Sendable {
    case general
    case run
}

/// 解析好的命令。
public enum CLIParsedCommand: Equatable, Sendable {
    case run(CLIRunOptions)
    case help(CLIHelpTopic)
    case version
}

/// `trequest run <项目目录> [选项]` 的全部选项（校验后）。
public struct CLIRunOptions: Equatable, Sendable {
    /// 项目目录（原始输入，运行前再展开 `~`）。
    public var projectPath: String = ""
    /// `--collection <名称或 id>`：只运行指定集合；nil = 全部集合。
    public var collectionFilter: String?
    /// `--request <名称或 id>`：可重复 / 逗号分隔；空数组 = 不过滤。
    public var requestFilters: [String] = []
    /// `--env <名称或 id>`：nil = 未指定（看 `.trequest/state.json` 里选中的环境）。
    public var environmentName: String?
    /// `--no-env`：强制不使用环境。
    public var noEnvironment: Bool = false
    /// `--data <csv/json 路径>`：数据驱动文件。
    public var dataPath: String?
    /// `--concurrency N`：1–32，默认 4。
    public var concurrency: Int = RunnerConfiguration.defaultConcurrency
    /// `--stop-on-first-failure`。
    public var stopOnFirstFailure: Bool = false
    /// `--timeout <秒>`：单请求超时；nil = 默认 60 秒。
    public var timeout: TimeInterval?
    /// `--junit <out.xml>`：JUnit 报告输出路径。
    public var junitPath: String?
    /// `--json <out.json>`：JSON 报告输出路径。
    public var jsonPath: String?
    /// `--quiet`：不打印逐项结果，只打印汇总。
    public var quiet: Bool = false
    /// `--verbose`：逐项结果 + 断言明细 / 错误详情。
    public var verbose: Bool = false
    /// `--no-color`：关闭颜色（非终端输出默认无颜色）。
    public var noColor: Bool = false

    public init() {}
}

// MARK: - 参数解析

/// 命令行参数解析（纯函数，不碰磁盘）。
///
/// `arguments` 是去掉可执行文件路径后的参数（`CommandLine.arguments.dropFirst()`）：
/// - `[]` → 总览帮助；
/// - `--version` / `version` → 版本；
/// - `--help` / `-h` / `help` → 总览帮助；`help run` → run 帮助；
/// - `run …` → `CLIRunOptions`（带 `--help` / `-h` 时直接返回 `.help(.run)`，不再校验其余参数）。
///
/// 选项支持 `--flag value` 与 `--flag=value` 两种写法；`--` 之后一律当作位置参数；
/// 单值选项重复出现（`--env a --env b`）算用法错误；`--request` 可以重复。
public enum CLIArgumentParser {

    /// 解析。失败抛 `CLIUsageError`（调用方按退出码 2 处理）。
    public static func parse(arguments: [String]) throws -> CLIParsedCommand {
        guard let first = arguments.first else { return .help(.general) }
        switch first {
        case "--version", "version":
            return .version
        case "--help", "-h":
            return .help(.general)
        case "help":
            guard arguments.count > 1 else { return .help(.general) }
            switch arguments[1] {
            case "run": return .help(.run)
            case "help": return .help(.general)
            default: throw CLIUsageError("未知的帮助主题：\(arguments[1])（可用：run）")
            }
        case "run":
            return try parseRun(Array(arguments.dropFirst()))
        default:
            if first.hasPrefix("-") {
                throw CLIUsageError("未知选项：\(first)（用法见 trequest --help）")
            }
            throw CLIUsageError("未知子命令：\(first)（用法见 trequest --help）")
        }
    }

    /// 解析 `run` 之后的参数。
    public static func parseRun(_ args: [String]) throws -> CLIParsedCommand {
        // `--help` / `-h` 优先：`run --help` 不该被别的参数错误挡住。
        if args.contains("--help") || args.contains("-h") {
            return .help(.run)
        }

        var options = CLIRunOptions()
        var positionals: [String] = []
        var seenSingleFlags: Set<String> = []
        var index = 0
        var endOfOptions = false

        func takeValue(name: String, inline: String?) throws -> String {
            let raw: String
            if let inline {
                raw = inline
            } else if index < args.count {
                raw = args[index]
                index += 1
            } else {
                throw CLIUsageError("选项 --\(name) 缺少参数值")
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                throw CLIUsageError("选项 --\(name) 缺少参数值")
            }
            return trimmed
        }

        func markSingle(_ name: String) throws {
            if !seenSingleFlags.insert(name).inserted {
                throw CLIUsageError("选项 --\(name) 重复指定（只能出现一次）")
            }
        }

        while index < args.count {
            let raw = args[index]
            index += 1

            if endOfOptions {
                positionals.append(raw)
                continue
            }
            if raw == "--" {
                endOfOptions = true
                continue
            }
            guard raw.hasPrefix("--"), raw.count > 2 else {
                if raw.hasPrefix("-"), raw.count > 1 {
                    throw CLIUsageError("未知选项：\(raw)（用法见 trequest run --help）")
                }
                positionals.append(raw)
                continue
            }

            let body = String(raw.dropFirst(2))
            let parts = body.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            let inlineValue: String? = parts.count > 1 ? String(parts[1]) : nil

            switch name {
            case "collection":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                options.collectionFilter = value

            case "env":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                options.environmentName = value

            case "data":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                options.dataPath = value

            case "junit":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                options.junitPath = value

            case "json":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                options.jsonPath = value

            case "concurrency":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                guard let number = Int(value) else {
                    throw CLIUsageError("--concurrency 必须是整数：\(value)")
                }
                guard (1...RunnerConfiguration.maximumConcurrency).contains(number) else {
                    throw CLIUsageError("--concurrency 必须在 1–\(RunnerConfiguration.maximumConcurrency) 之间（实际 \(number)）")
                }
                options.concurrency = number

            case "timeout":
                let value = try takeValue(name: name, inline: inlineValue)
                try markSingle(name)
                guard let seconds = Double(value), seconds.isFinite, seconds > 0 else {
                    throw CLIUsageError("--timeout 必须是正数（秒）：\(value)")
                }
                options.timeout = seconds

            case "request":
                let value = try takeValue(name: name, inline: inlineValue)
                let parts = value
                    .split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if parts.isEmpty {
                    throw CLIUsageError("选项 --request 需要一个名称或 id")
                }
                options.requestFilters.append(contentsOf: parts)

            case "no-env":
                try rejectValue(name: name, inline: inlineValue)
                options.noEnvironment = true

            case "stop-on-first-failure":
                try rejectValue(name: name, inline: inlineValue)
                options.stopOnFirstFailure = true

            case "quiet":
                try rejectValue(name: name, inline: inlineValue)
                options.quiet = true

            case "verbose":
                try rejectValue(name: name, inline: inlineValue)
                options.verbose = true

            case "no-color":
                try rejectValue(name: name, inline: inlineValue)
                options.noColor = true

            default:
                throw CLIUsageError("未知选项：--\(name)（用法见 trequest run --help）")
            }
        }

        if positionals.isEmpty {
            throw CLIUsageError("缺少项目目录（用法：trequest run <项目目录> [选项]）")
        }
        if positionals.count > 1 {
            throw CLIUsageError("只能指定一个项目目录（多余的位置参数：\(positionals.dropFirst().joined(separator: "、"))）")
        }
        if options.noEnvironment && options.environmentName != nil {
            throw CLIUsageError("--env 与 --no-env 不能同时使用")
        }
        if options.quiet && options.verbose {
            throw CLIUsageError("--quiet 与 --verbose 不能同时使用")
        }
        options.projectPath = positionals[0]
        return .run(options)
    }

    private static func rejectValue(name: String, inline: String?) throws {
        if inline != nil {
            throw CLIUsageError("选项 --\(name) 不接受参数值")
        }
    }

    // MARK: - 帮助文本

    /// 帮助文本（一行一条，调用方逐行打印到 stdout）。
    public static func helpLines(_ topic: CLIHelpTopic) -> [String] {
        switch topic {
        case .general: return generalHelpLines
        case .run: return runHelpLines
        }
    }

    public static let generalHelpLines: [String] = [
        "trequest — 本地优先的 API 测试客户端（命令行）",
        "",
        "用法：",
        "  trequest run <项目目录> [选项]    无界面批量运行项目里的请求（CI / 脚本用）",
        "  trequest run --help               查看 run 子命令的全部选项",
        "  trequest --version                显示版本号",
        "  trequest --help                   显示本帮助",
        "",
        "说明：",
        "  · 不带任何参数启动时进入图形界面；带 run / --version 时只走命令行，不打开窗口。",
        "  · 请求在本机执行，除目标请求与凭证端点外不发起任何网络访问；凭证仍从用户级凭证仓库读取。",
        "  · 命令行默认不带 Cookie Jar：不读写项目的 .trequest/cookies.json（每次运行无状态）。",
        "",
        "退出码：",
        "  0  全部通过（没有失败 / 取消的项）",
        "  1  运行完成，但有失败或取消的项",
        "  2  用法或环境错误（参数不对、不是 tRequest 项目、找不到集合 / 请求 / 环境、数据源无法解析）",
        "  3  内部错误（项目打开失败、报告写出失败等）",
    ]

    public static let runHelpLines: [String] = [
        "用法：",
        "  trequest run <项目目录> [选项]",
        "",
        "选项：",
        "  --collection <名称或 id>      只运行指定集合（缺省：全部集合）",
        "  --request <名称或 id>         只运行指定请求（可重复，或用逗号分隔；按集合树顺序）",
        "  --env <名称或 id>             运行环境（缺省：.trequest/state.json 里上次选中的环境；没有则无环境）",
        "  --no-env                      强制不使用环境",
        "  --data <csv/json 路径>        数据驱动：CSV（首行表头）或 JSON 对象数组，每行跑一遍全部请求",
        "  --concurrency <N>             并发数，1–32，默认 4",
        "  --stop-on-first-failure       某一项失败后不再开始新的项（未开始的记为跳过）",
        "  --timeout <秒>                单请求超时（秒），默认 60",
        "  --junit <out.xml>             写出 JUnit XML 报告",
        "  --json <out.json>             写出 JSON 报告",
        "  --quiet                       不打印逐项结果，只打印汇总",
        "  --verbose                     逐项结果 + 断言明细 / 错误详情",
        "  --no-color                    关闭颜色（输出不是终端时默认无颜色）",
        "  --help, -h                    显示本帮助",
        "",
        "说明：",
        "  · 选项支持 --flag value 与 --flag=value；-- 之后一律当作位置参数。",
        "  · 集合 / 请求 / 环境按「名称」或「id」精确匹配；集合与请求保持集合树顺序。",
        "  · 集合 / 分组级变量、默认请求头、默认认证按继承规则生效（与批量运行窗口一致）。",
        "  · 初始上下文变量取 .trequest/state.json 里的运行时上下文（与图形界面恢复的一致）。",
        "  · 命令行默认不带 Cookie Jar：不读写项目的 .trequest/cookies.json。",
        "  · 结果与汇总打印到 stdout，错误打印到 stderr。",
        "",
        "退出码：",
        "  0  全部通过（没有失败 / 取消的项；只有跳过项也算通过）",
        "  1  运行完成，但有失败或取消的项",
        "  2  用法或环境错误（参数不对、找不到项目 / 集合 / 请求 / 环境、数据源无法解析）",
        "  3  内部错误（项目打开失败、报告写出失败等）",
    ]
}

// MARK: - 版本

/// `trequest --version` 的版本信息。
public enum CLIVersionInfo {
    /// 读当前 app 包 `Info.plist` 的 `CFBundleShortVersionString` / `CFBundleVersion`。
    ///
    /// 直接跑 `.build/debug/TRequestApp` 时没有 `Info.plist`（或读到的是别的 bundle）→ 返回 nil，
    /// 版本行回退为「开发构建」。
    public static func current() -> (version: String?, build: String?)? {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        // SwiftPM 裸二进制里 Bundle.main 会退到可执行文件所在目录，没有版本键 → 视为未知。
        guard version != nil || build != nil else { return nil }
        return (version, build)
    }

    /// 单行版本文本：`tRequest 0.1.0 (build 1)`。
    public static func text(version: String?, build: String?) -> String {
        let v = (version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let b = (build ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty && b.isEmpty { return "tRequest（开发构建，无版本信息）" }
        if v.isEmpty { return "tRequest (build \(b))" }
        if b.isEmpty { return "tRequest \(v)" }
        return "tRequest \(v) (build \(b))"
    }

    /// 当前环境的版本行。
    public static func currentText() -> String {
        if let info = current() {
            return text(version: info.version, build: info.build)
        }
        return text(version: nil, build: nil)
    }
}
