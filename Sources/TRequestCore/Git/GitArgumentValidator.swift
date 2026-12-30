import Foundation

/// git 参数校验（internal）：**在调用 git 之前**拒绝可疑参数，防止被当成选项 / pathspec 魔法注入。
///
/// 规则对齐 `git check-ref-format --branch`（分支名）与仓库内相对路径（pathspec），但更严格：
/// - 分支名不能以 `-` 开头（防 `--force` / `-x` 这类选项注入）、不能含空白 / 控制字符 / `..` / `@{` / `~^:?*[\` 等；
/// - 路径必须是仓库内相对路径（不能是绝对路径、不能含 `..` 组件、不能含控制字符 / NUL）；以 `-` 开头**允许**，
///   因为 git 调用一律带 `--` 分隔符与 `--literal-pathspecs`（见 `GitClient`），会被当普通文件名处理。
enum GitArgumentValidator {

    // MARK: - 分支名

    static func validateBranchName(_ name: String) throws -> String {
        if name.isEmpty {
            throw GitError.invalidArgument("分支名不能为空")
        }
        if name.hasPrefix("-") {
            throw GitError.invalidArgument("分支名不能以 - 开头：\(sanitized(name))")
        }
        if name == "HEAD" || name == "@" {
            throw GitError.invalidArgument("分支名不合法：\(sanitized(name))")
        }
        if name.count > 255 {
            throw GitError.invalidArgument("分支名过长（最多 255 字符）")
        }
        if name.hasSuffix("/") || name.hasPrefix("/") || name.contains("//") {
            throw GitError.invalidArgument("分支名不能以 / 开头或结尾，也不能包含 //：\(sanitized(name))")
        }
        if name.hasSuffix(".") {
            throw GitError.invalidArgument("分支名不能以 . 结尾：\(sanitized(name))")
        }
        if name.contains("..") {
            throw GitError.invalidArgument("分支名不能包含 ..：\(sanitized(name))")
        }
        if name.contains("@{") {
            throw GitError.invalidArgument("分支名不能包含 @{：\(sanitized(name))")
        }
        for scalar in name.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F {
                throw GitError.invalidArgument("分支名不能包含控制字符（换行 / NUL 等）")
            }
            if scalar == " " || scalar == "\t" || scalar == "~" || scalar == "^" || scalar == ":"
                || scalar == "?" || scalar == "*" || scalar == "[" || scalar == "\\" {
                throw GitError.invalidArgument("分支名不能包含空白或 ~ ^ : ? * [ \\ 字符：\(sanitized(name))")
            }
        }
        let components = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for component in components {
            if component.isEmpty {
                throw GitError.invalidArgument("分支名包含空路径段：\(sanitized(name))")
            }
            if component.hasPrefix(".") {
                throw GitError.invalidArgument("分支名的路径段不能以 . 开头：\(sanitized(name))")
            }
            if component.hasSuffix(".lock") {
                throw GitError.invalidArgument("分支名的路径段不能以 .lock 结尾：\(sanitized(name))")
            }
        }
        return name
    }

    // MARK: - 仓库内相对路径

    static func validateRelativePath(_ path: String) throws -> String {
        if path.isEmpty {
            throw GitError.invalidArgument("路径不能为空")
        }
        if path.hasPrefix("/") {
            throw GitError.invalidArgument("路径必须是仓库内相对路径：\(sanitized(path))")
        }
        for scalar in path.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F {
                throw GitError.invalidArgument("路径不能包含控制字符（换行 / NUL 等）")
            }
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for component in components {
            if component == ".." {
                throw GitError.invalidArgument("路径不能包含 ..：\(sanitized(path))")
            }
        }
        return path
    }

    static func validatePaths(_ paths: [String]) throws -> [String] {
        if paths.isEmpty {
            throw GitError.invalidArgument("paths 不能为空")
        }
        return try paths.map { try validateRelativePath($0) }
    }

    // MARK: - 提交信息

    static func validateCommitMessage(_ message: String) throws -> String {
        if message.contains("\0") {
            throw GitError.invalidArgument("提交信息不能包含 NUL 字符")
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw GitError.invalidArgument("提交信息不能为空")
        }
        return trimmed
    }

    // MARK: - 数量上限

    static let maxCommitLimit = 500

    static func validateLimit(_ limit: Int) throws -> Int {
        if limit < 0 || limit > maxCommitLimit {
            throw GitError.invalidArgument("limit 超出范围（0–\(maxCommitLimit)）：\(limit)")
        }
        return limit
    }

    /// 把带控制字符的参数换成可读的转义文本（错误文案里不回显裸换行）。
    private static func sanitized(_ text: String) -> String {
        let clipped = text.count > 80 ? String(text.prefix(80)) + "…" : text
        return clipped
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}
