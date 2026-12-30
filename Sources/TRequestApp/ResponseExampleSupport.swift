import Foundation
import TRequestCore

/// 保存的响应示例在界面上的展示模型（纯逻辑，App 侧单测覆盖；不碰 SwiftUI / AppKit 状态）。
///
/// 输入 `ResponseExample`（`APIRequest.examples` 里的一条），产出响应区「示例」tab 要显示的全部文案：
/// 状态行、大小、保存时间、请求行、正文 / 占位、截断与敏感头提示。文案全部走 `L10n.t(zh, en)` 双语。
struct ResponseExamplePresentation: Equatable {
    let id: UUID
    let name: String
    /// `200 OK`（不认识的码只有状态码）。
    let statusText: String
    let statusCode: Int
    /// 完整响应体大小（如 `1.2 KB`）。
    let sizeText: String
    /// 保存时间（相对格式，同历史列表：今天 `HH:mm:ss` / 昨天 / `M月d日 HH:mm` …）。
    let savedAtText: String
    /// 保存请求时的 `方法 URL`（可能为 nil）。
    let requestLine: String?
    /// 响应 Content-Type 原值（可能为 nil）。
    let contentTypeText: String?
    /// 示例保存的正文（二进制 / 图片占位时为空串）。
    let bodyText: String
    /// 正文占位说明（二进制 / 图片只存元信息、或响应体为空时非 nil）。
    let bodyPlaceholder: String?
    /// 正文被截断的说明（`bodyTruncated` 时非 nil）。
    let truncationNote: String?
    /// 敏感响应头未保存的说明（`omittedSensitiveHeaderCount > 0` 时非 nil）。
    let omittedHeaderNote: String?
    /// 已保存的响应头（已剔除敏感头）。
    let headers: [ResponseExampleHeader]

    /// 能不能复制正文（空正文 / 二进制占位时不能）。
    var canCopyBody: Bool { !bodyText.isEmpty }
}

/// 示例展示的纯逻辑（`ResponseExamplePresentation` 的构造 + 保存时的默认命名）。
enum ResponseExampleSupport {

    /// 新示例的默认名：最小的未被占用的 `示例 N` / `Example N`（N 从 1 起）。名字允许重复，这里只是让默认名不撞车。
    static func defaultExampleName(existing: [ResponseExample]) -> String {
        let used = Set(existing.map(\.name))
        for number in 1...(existing.count + 1) {
            let candidate = L10n.t("示例 \(number)", "Example \(number)")
            if !used.contains(candidate) { return candidate }
        }
        return L10n.t("示例", "Example")
    }

    /// 按选中 id 取展示模型：id 为 nil / 已不存在时回退到第一条；没有示例返回 nil。
    static func resolve(
        examples: [ResponseExample],
        selectedID: UUID?,
        now: Date = Date()
    ) -> ResponseExamplePresentation? {
        guard !examples.isEmpty else { return nil }
        let example = selectedID.flatMap { id in examples.first(where: { $0.id == id }) } ?? examples[0]
        return present(example, now: now)
    }

    /// 单条示例 → 展示模型。
    static func present(_ example: ResponseExample, now: Date = Date()) -> ResponseExamplePresentation {
        let statusText = example.statusText.map { "\(example.statusCode) \($0)" } ?? "\(example.statusCode)"
        let sizeText = HistoryFormatting.byteText(example.bodyByteCount)
        let savedAtText = HistoryFormatting.timeText(example.savedAt, now: now)

        var requestLine: String?
        let method = example.requestMethod?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let url = example.requestURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !method.isEmpty && !url.isEmpty {
            requestLine = "\(method) \(url)"
        } else if !method.isEmpty {
            requestLine = method
        } else if !url.isEmpty {
            requestLine = url
        }

        var bodyPlaceholder: String?
        switch example.bodyKind {
        case .image:
            bodyPlaceholder = L10n.t(
                "图片响应只保存了元信息（\(sizeText)），未保存图片内容",
                "Image responses keep metadata only (\(sizeText)); the image content was not saved"
            )
        case .binary:
            bodyPlaceholder = L10n.t(
                "二进制响应只保存了元信息（\(sizeText)），未保存内容",
                "Binary responses keep metadata only (\(sizeText)); the content was not saved"
            )
        case .text, .json, .html, .xml:
            if example.bodyText.isEmpty {
                bodyPlaceholder = L10n.t("响应体为空", "The response body is empty")
            }
        }

        var truncationNote: String?
        if example.bodyTruncated {
            let limit = HistoryFormatting.byteText(ResponseExampleLimits.default.maxBodyBytes)
            let saved = HistoryFormatting.byteText(example.bodyText.utf8.count)
            truncationNote = L10n.t(
                "响应体超过 \(limit)，只保存了前 \(saved)（原始 \(sizeText)）",
                "The response body exceeded \(limit); only the first \(saved) (of \(sizeText)) was saved"
            )
        }

        var omittedHeaderNote: String?
        if example.omittedSensitiveHeaderCount > 0 {
            let count = example.omittedSensitiveHeaderCount
            omittedHeaderNote = L10n.t(
                "未保存 \(count) 个敏感响应头（如 Set-Cookie / Authorization）",
                "\(count) sensitive response header(s) (e.g. Set-Cookie, Authorization) were not saved"
            )
        }

        return ResponseExamplePresentation(
            id: example.id,
            name: example.name,
            statusText: statusText,
            statusCode: example.statusCode,
            sizeText: sizeText,
            savedAtText: savedAtText,
            requestLine: requestLine,
            contentTypeText: example.contentType,
            bodyText: example.bodyText,
            bodyPlaceholder: bodyPlaceholder,
            truncationNote: truncationNote,
            omittedHeaderNote: omittedHeaderNote,
            headers: example.headers
        )
    }
}
