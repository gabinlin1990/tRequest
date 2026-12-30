import Foundation
import TRequestCore

/// 请求体编辑类型（对应 `RequestBody` 的五种 case；raw 拆成 JSON / 文本两项方便编辑）。
/// 每种类型在 `AppModel` 里有自己的编辑缓冲，切换类型不清空其它类型的缓冲：切回去内容还在。
enum DraftBodyKind: String, CaseIterable, Identifiable {
    case none
    case json
    case text
    case form
    case multipart
    case binary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "无"
        case .json: return "JSON"
        case .text: return "文本"
        case .form: return "表单"
        case .multipart: return "multipart"
        case .binary: return "二进制"
        }
    }

    /// 选择器下方的简短说明。
    var summary: String {
        switch self {
        case .none: return "这个请求不带请求体。"
        case .json: return "JSON 文本，Content-Type 固定 application/json。"
        case .text: return "原始文本，Content-Type 可改（默认 text/plain）。"
        case .form: return "表单字段（application/x-www-form-urlencoded），Content-Type 自动。"
        case .multipart: return "multipart/form-data 分片：文本字段与文件。"
        case .binary: return "二进制请求体：选中的文件读成 base64 存进项目 JSON，Content-Type 为 application/octet-stream。"
        }
    }
}

/// multipart 编辑行（界面用）。每个分片在 `MultipartPart` 的 text / file 之外多一个本地行 id，
/// 也能在文本与文件之间切换。
struct DraftMultipartPart: Identifiable, Hashable {
    enum Kind: String, CaseIterable, Identifiable {
        case text
        case file

        var id: String { rawValue }
        var title: String { self == .text ? "文本" : "文件" }
    }

    var id: UUID
    var kind: Kind
    /// 表单字段名（multipart 的 name）。
    var name: String
    /// 文本分片的值。
    var value: String
    /// 文件分片的路径（发送时读盘；可以写 `{{变量}}`）。
    var path: String
    /// 文件分片的 Content-Type；空 = 发送时按扩展名猜，猜不到用 application/octet-stream。
    var contentType: String

    init(
        id: UUID = UUID(),
        kind: Kind = .text,
        name: String = "",
        value: String = "",
        path: String = "",
        contentType: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.value = value
        self.path = path
        self.contentType = contentType
    }

    /// 从已保存的 `MultipartPart` 还原编辑行。
    init(_ part: MultipartPart) {
        switch part {
        case .text(let name, let value):
            self.init(kind: .text, name: name, value: value)
        case .file(let name, let path, let contentType):
            self.init(kind: .file, name: name, path: path, contentType: contentType ?? "")
        }
    }

    /// 转回模型。文件分片 contentType 空白 → nil（交给编码器按扩展名猜）。
    var multipartPart: MultipartPart {
        switch kind {
        case .text:
            return .text(name: name, value: value)
        case .file:
            let trimmed = contentType.trimmingCharacters(in: .whitespacesAndNewlines)
            return .file(name: name, path: path, contentType: trimmed.isEmpty ? nil : trimmed)
        }
    }
}

/// 选中二进制文件的结果（读盘在后台线程做，结果回主线程应用）。
enum BinaryFileLoadOutcome: Equatable, Sendable {
    case loaded(base64: String, fileName: String, byteCount: Int)
    case tooLarge(fileName: String, byteCount: Int, limit: Int)
    case unreadable(fileName: String, message: String)
}

/// 请求体编辑器的纯逻辑辅助（类型映射 / 二进制读文件 / 文本格式化 / 片段校验）。
enum BodyEditorSupport {
    /// 二进制请求体单文件上限 20 MB：base64 后写进项目 JSON 会膨胀 ~33%，太大不适合随 Git 走。
    static let binaryFileSizeLimit = 20 * 1024 * 1024

    /// `RequestBody` → 编辑器类型（raw 按 Content-Type 是否含 json 分成 JSON / 文本）。
    static func kind(for body: RequestBody) -> DraftBodyKind {
        switch body {
        case .none:
            return .none
        case .raw(_, let contentType):
            return contentType.lowercased().contains("json") ? .json : .text
        case .formUrlEncoded:
            return .form
        case .multipart:
            return .multipart
        case .binary:
            return .binary
        }
    }

    /// base64 解出来的字节数（解不开算 0；与 `BodyEncoder` 的 `.ignoreUnknownCharacters` 一致）。
    static func base64DecodedByteCount(_ base64: String) -> Int {
        let cleaned = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return 0 }
        return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters])?.count ?? 0
    }

    /// 读文件 → base64（同步执行；界面放到后台线程调）。先看文件大小快速拒绝超大文件。
    static func loadBinaryFile(at url: URL, maxBytes: Int = binaryFileSizeLimit) -> BinaryFileLoadOutcome {
        let fileName = url.lastPathComponent
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .unreadable(fileName: fileName, message: "文件不存在")
        }
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue,
           size > maxBytes {
            return .tooLarge(fileName: fileName, byteCount: size, limit: maxBytes)
        }
        do {
            let data = try Data(contentsOf: url)
            if data.count > maxBytes {
                return .tooLarge(fileName: fileName, byteCount: data.count, limit: maxBytes)
            }
            if data.isEmpty {
                return .unreadable(fileName: fileName, message: "文件是空的（0 字节）")
            }
            return .loaded(base64: data.base64EncodedString(), fileName: fileName, byteCount: data.count)
        } catch {
            return .unreadable(fileName: fileName, message: error.localizedDescription)
        }
    }

    /// 字节数的人话格式（1.2 MB / 512 B）。
    static func formatByteCount(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        return String(format: "%.1f MB", mb)
    }

    /// multipart 一行的内联提示（nil = 没问题）。路径含 `{{变量}}` 时不在编辑期检查文件是否存在。
    /// 这些只是编辑期提示：发送时文件还是会由 `BodyEncoder` 读盘，找不到会报「multipart 文件不存在：<路径>」。
    static func multipartIssue(for part: DraftMultipartPart) -> String? {
        let name = part.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "字段名（name）是空的" }
        if part.kind == .text { return nil }
        let path = part.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { return "没填文件路径" }
        if path.contains("{{") { return nil }
        if !FileManager.default.fileExists(atPath: path) { return "文件不存在：\(path)" }
        return nil
    }
}

/// 文本类名里带 json 的 Content-Type 归到 JSON 编辑类型。
extension RequestBody {
    /// 文本类型请求体的默认 Content-Type。
    static let defaultTextContentType = "text/plain"
    /// JSON 类型请求体固定的 Content-Type。
    static let jsonContentType = "application/json"
    /// 二进制请求体的 Content-Type（编码器与界面提示共用）。
    static let binaryContentType = "application/octet-stream"
    /// 表单（form-urlencoded）的 Content-Type（编码器与界面提示共用）。
    static let formContentType = "application/x-www-form-urlencoded; charset=utf-8"
}
