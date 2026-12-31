import Foundation

/// 项目目录里自动生成内容的唯一事实来源。
/// 改 `.gitignore` 规则只改这一处的 `gitignoreRules`。
public enum ProjectTemplates {
    /// 当前项目文件 schema 版本。
    public static let currentSchemaVersion = 1

    /// 项目文件名。
    public static let projectFileName = "project.json"

    /// 目录名常量。
    public enum Directory {
        public static let collections = "collections"
        public static let environments = "environments"
        public static let credentials = "credentials"
        public static let suites = "suites"
        /// 本地非提交内容根目录（已 gitignore）。
        public static let local = ".trequest"
        public static let cache = "cache"
        public static let history = "history"
        /// 大二进制请求体文件（`<sha256>.bin`；见 `BinaryBodyStorage`）。
        public static let files = "files"
        /// 本地版本历史根目录（`<sha256>` blobs + `<id>.json` 快照；见 `VersionHistoryStore`）。
        public static let versions = "versions"
        /// 版本快照清单子目录。
        public static let versionSnapshots = "snapshots"
        /// 版本内容寻址 blob 子目录。
        public static let versionBlobs = "blobs"
    }

    /// 凭证引用文件名（只有引用元数据，无明文）。
    public static let credentialRefsFileName = "refs.json"

    /// 本地状态文件名（存在 `.trequest/` 下，不进 Git；如上次选中的环境）。
    public static let localStateFileName = "state.json"

    /// Cookie Jar 文件名（存在 `.trequest/` 下，不进 Git；`CookieJar.save(to:)` 写到这个文件）。
    public static let cookieJarFileName = "cookies.json"

    /// 自动生成的 `.gitignore` 规则（顺序即文件内容顺序）。
    public static let gitignoreRules: [String] = [
        ".trequest/",
        "*.tresponse",
        ".DS_Store"
    ]

    /// `.gitignore` 的规范内容（每条规则一行，末尾换行）。
    public static var gitignoreContent: String {
        gitignoreRules.joined(separator: "\n") + "\n"
    }

    /// 项目需要的相对目录（相对项目根）。
    public static var requiredDirectories: [String] {
        [
            Directory.collections,
            Directory.environments,
            Directory.credentials,
            Directory.suites,
            "\(Directory.local)/\(Directory.cache)",
            "\(Directory.local)/\(Directory.history)",
            "\(Directory.local)/\(Directory.files)",
            "\(Directory.local)/\(Directory.versions)",
            "\(Directory.local)/\(Directory.versions)/\(Directory.versionSnapshots)",
            "\(Directory.local)/\(Directory.versions)/\(Directory.versionBlobs)"
        ]
    }

    // MARK: - .gitignore 合并

    /// 把缺的规则追加到已有 `.gitignore` 内容后面，不重复、不改动用户已有行。
    /// 返回合并后的完整内容（换行符统一为 `\n`，末尾带换行）。
    public static func mergingGitignore(existing: String?) -> String {
        let normalizedExisting = (existing ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalizedExisting
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
        // 去掉末尾空行（我们会统一补回换行）。
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        let present = Set(lines.map { $0.trimmingCharacters(in: .whitespaces) })
        let missing = gitignoreRules.filter { !present.contains($0) }

        if lines.isEmpty && missing.count == gitignoreRules.count {
            // 全新文件：直接用规范内容。
            return gitignoreContent
        }
        var merged = lines
        if !missing.isEmpty {
            if !merged.isEmpty {
                // 已有内容与追加规则之间留一个空行，便于人类阅读。
                merged.append("")
            }
            merged.append(contentsOf: missing)
        }
        return merged.joined(separator: "\n") + "\n"
    }
}
