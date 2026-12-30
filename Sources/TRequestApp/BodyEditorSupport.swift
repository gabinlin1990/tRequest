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
        case .none: return L10n.t("无", "None")
        case .json: return "JSON"
        case .text: return L10n.t("文本", "Text")
        case .form: return L10n.t("表单", "Form")
        case .multipart: return "multipart"
        case .binary: return L10n.t("二进制", "Binary")
        }
    }

    /// 选择器下方的简短说明。
    var summary: String {
        switch self {
        case .none: return L10n.t("这个请求不带请求体。", "This request has no request body.")
        case .json: return L10n.t("JSON 文本，Content-Type 固定 application/json。", "JSON text, with Content-Type fixed to application/json.")
        case .text: return L10n.t("原始文本，Content-Type 可改（默认 text/plain）。", "Raw text, with an editable Content-Type (text/plain by default).")
        case .form: return L10n.t("表单字段（application/x-www-form-urlencoded），Content-Type 自动。", "Form fields (application/x-www-form-urlencoded), with an automatic Content-Type.")
        case .multipart: return L10n.t("multipart/form-data 分片：文本字段与文件。", "multipart/form-data parts: text fields and files.")
        case .binary: return L10n.t("二进制请求体：小文件（< 16 KB）内联 base64 存进请求 JSON，大文件存到项目 .trequest/files/ 只留引用；Content-Type 为 application/octet-stream。", "Binary request body: small files (< 16 KB) are stored as base64 in the request JSON; larger ones live under .trequest/files/ with a reference. Content-Type is application/octet-stream.")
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
        var title: String { self == .text ? L10n.t("文本", "Text") : L10n.t("文件", "File") }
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
        case .binary, .binaryFile:
            return .binary
        }
    }

    /// base64 解码后的字节数（**不真的解码**：只数有效字符，单遍扫描、零分配）。
    ///
    /// 语义与 `Data(base64Encoded:options: [.ignoreUnknownCharacters])?.count ?? 0` 一致：
    /// 非 base64 字符（空白等）忽略；`=` 是补位、到补位处就算完；有效字符数不是 4 的倍数算不出来 → 0。
    /// 旧的实现每次都 `trim` + `Data(base64Encoded:)` 把整份数据解出来只为取 `.count`
    /// （20 MB base64 → 15 MB `Data`），而且被 `BinaryBodyEditor` 在 SwiftUI body 里每次重绘都调一遍（审计 Q4）。
    static func base64DecodedByteCount(_ base64: String) -> Int {
        var sextets = 0
        var paddingRun = 0
        for byte in base64.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F: // A-Z a-z 0-9 + /
                if paddingRun > 0 {
                    // 补位后面又出现数据：`Data` 在补位处就停了（多余部分忽略）
                    return (sextets % 4 == 0 ? (sextets / 4) * 3 : decodedCount(sextets: sextets, padding: paddingRun))
                }
                sextets += 1
            case 0x3D: // =
                paddingRun += 1
                let remainder = sextets % 4
                if remainder == 0 || remainder == 1 {
                    return 0 // 没有数据就补位 / 补位位置不对：解不出来
                }
                let needed = 4 - remainder
                if paddingRun >= needed {
                    return (sextets / 4) * 3 + (remainder == 2 ? 1 : 2)
                }
            default:
                continue // 空白 / 其它字符忽略
            }
        }
        if paddingRun > 0 {
            return decodedCount(sextets: sextets, padding: paddingRun)
        }
        guard sextets > 0, sextets % 4 == 0 else { return 0 }
        return (sextets / 4) * 3
    }

    /// 结尾有 `=` 但补位个数不够（`YQ=` 这种）：按已收到的位算字节数，补不齐的组不算完整字节。
    private static func decodedCount(sextets: Int, padding: Int) -> Int {
        let remainder = sextets % 4
        let needed = remainder == 0 ? 0 : 4 - remainder
        guard padding >= needed else { return 0 }
        switch remainder {
        case 0: return (sextets / 4) * 3
        case 2: return (sextets / 4) * 3 + 1
        case 3: return (sextets / 4) * 3 + 2
        default: return 0
        }
    }

    /// 读文件 → base64（同步执行；界面放到后台线程调）。先看文件大小快速拒绝超大文件。
    static func loadBinaryFile(at url: URL, maxBytes: Int = binaryFileSizeLimit) -> BinaryFileLoadOutcome {
        let fileName = url.lastPathComponent
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .unreadable(fileName: fileName, message: L10n.t("文件不存在", "File not found"))
        }
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue,
           size > maxBytes {
            return .tooLarge(fileName: fileName, byteCount: size, limit: maxBytes)
        }
        do {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            if data.count > maxBytes {
                return .tooLarge(fileName: fileName, byteCount: data.count, limit: maxBytes)
            }
            if data.isEmpty {
                return .unreadable(fileName: fileName, message: L10n.t("文件是空的（0 字节）", "The file is empty (0 bytes)"))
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
        if name.isEmpty { return L10n.t("字段名（name）是空的", "Field name (name) is empty") }
        if part.kind == .text { return nil }
        let path = part.path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { return L10n.t("没填文件路径", "No file path") }
        if path.contains("{{") { return nil }
        if !FileManager.default.fileExists(atPath: path) { return L10n.t("文件不存在：\(path)", "File not found: \(path)") }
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
