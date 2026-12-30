import Foundation

/// 代码生成支持的目标语言。
public enum CodeSnippetLanguage: String, Codable, CaseIterable, Hashable, Sendable {
    case curl
    case swift
    case python
    case javascript

    /// 界面 / 菜单里显示的名字。
    public var displayName: String {
        switch self {
        case .curl: return "cURL"
        case .swift: return "Swift"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        }
    }

    /// 生成片段的文件扩展名（复制 / 另存时参考）。
    public var fileExtension: String {
        switch self {
        case .curl: return "sh"
        case .swift: return "swift"
        case .python: return "py"
        case .javascript: return "mjs"
        }
    }
}

/// 一次代码生成的产物：片段 + 生成时的提醒。
///
/// 提醒包括：含未解析占位符（代码里原样保留）、Authorization 明文请求头、
/// 二进制 / 落盘请求体只给了占位注释等。片段本身永远是可直接阅读的完整代码（占位处带注释说明）。
public struct CodeGeneration: Equatable, Sendable {
    public var language: CodeSnippetLanguage
    public var snippet: String
    public var warnings: [String]

    public init(language: CodeSnippetLanguage, snippet: String, warnings: [String] = []) {
        self.language = language
        self.snippet = snippet
        self.warnings = warnings
    }
}
