import Foundation

/// 生成代码用的中间模型：只描述「最终要发的请求」，与具体语言无关。
struct CodeGenRequest: Equatable, Sendable {
    var method: HTTPMethod
    var urlString: String
    var headers: [HeaderField]
    var body: CodeGenBody
    /// 未解析占位符提示（nil = 没有）。
    var unresolvedHint: String?
}

/// form-urlencoded 的一个字段（已解析变量）。
struct CodeGenFormField: Equatable, Sendable {
    var name: String
    var value: String
}

/// multipart 的一个分片（来自请求原定义，不读文件内容）。
enum CodeGenMultipartPart: Equatable, Sendable {
    case text(name: String, value: String)
    case file(name: String, path: String, contentType: String?)
}

/// 请求体的代码生成形态。
enum CodeGenBody: Equatable, Sendable {
    case none
    /// 合法 JSON 文本。
    case json(String)
    /// 其它 UTF-8 文本（含 multipart 已编码原文等）。
    case text(String)
    /// application/x-www-form-urlencoded 字段（已解码的一对一）。
    case form([CodeGenFormField])
    /// multipart/form-data 分片（只在「请求 + 环境」入口有：来自请求定义，不碰文件）。
    case multipart([CodeGenMultipartPart])
    /// 二进制请求体；`base64` 为 nil 表示超过内联上限，只给占位注释。
    case binary(byteCount: Int, base64: String?)
    /// 请求体已落盘（大请求体 / 含文件的 multipart / 大 base64）：不读回，只给占位注释 + 字节数。
    case fileBacked(byteCount: Int)
}

enum CodeGenLimits {
    /// 二进制请求体内联 base64 的上限（超过只给占位注释，避免生成几百 KB 的字面量）。
    static let maxInlineBinaryBytes = 4096
}
