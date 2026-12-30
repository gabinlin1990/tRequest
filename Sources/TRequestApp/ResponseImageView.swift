import SwiftUI
import AppKit
import TRequestCore

/// 响应体是图片（`.image`）时的预览区：
/// - 用 `NSImage(data:)` 解码 `response.body`，成功显示「信息行 + 棋盘格底的自适应预览」；
/// - 解码失败 / 格式不在预览支持范围 / 图片过大（不解码）时显示占位说明（仍可「另存为…」）。
///
/// 只对「已知栅格格式」（`display.isImagePreviewable`，PNG / JPEG / GIF / WebP / HEIC / HEIF / TIFF / BMP / ICO）
/// 尝试解码；`image/svg+xml` 在 Core 里归 XML 文本，不会走到这里。
struct ResponseImageView: View {
    /// 超过这个大小就不解码预览（避免一张特大图卡住界面），只给提示 + 让用户另存。
    static let previewByteLimit = 32 * 1024 * 1024

    let data: Data
    let display: ResponseBodyDisplay
    private let image: NSImage?

    init(data: Data, display: ResponseBodyDisplay) {
        self.data = data
        self.display = display
        self.image = Self.decodedImage(from: data, display: display)
    }

    /// 按展示信息 + 大小上限解码；不满足条件或解码失败返回 nil。
    static func decodedImage(from data: Data, display: ResponseBodyDisplay) -> NSImage? {
        guard display.isImagePreviewable, data.count <= previewByteLimit else { return nil }
        return NSImage(data: data)
    }

    /// 像素尺寸：优先取 `CGImage` 的像素宽高，拿不到再退回 `NSImage.size`（点）。
    static func pixelSize(of image: NSImage) -> CGSize? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0, cg.height > 0 {
            return CGSize(width: cg.width, height: cg.height)
        }
        let size = image.size
        return size.width > 0 && size.height > 0 ? size : nil
    }

    /// 信息行：`1200×800 像素 · 45.2 KB · image/png`。
    static func infoText(pixelSize: CGSize?, byteCount: Int, mime: String) -> String {
        var parts: [String] = []
        if let pixelSize {
            parts.append("\(Int(pixelSize.width.rounded()))×\(Int(pixelSize.height.rounded())) 像素")
        }
        parts.append(byteText(byteCount))
        parts.append(mime)
        return parts.joined(separator: " · ")
    }

    static func byteText(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private var mime: String {
        display.imageMIMEType ?? "图片"
    }

    var body: some View {
        if let image {
            VStack(alignment: .leading, spacing: 0) {
                infoRow(image: image)
                Hairline()
                preview(image: image)
            }
        } else {
            placeholder
        }
    }

    private func infoRow(image: NSImage) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.infoText(pixelSize: Self.pixelSize(of: image), byteCount: data.count, mime: mime))
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func preview(image: NSImage) -> some View {
        GeometryReader { geo in
            let inset: CGFloat = 16
            let availableWidth = max(geo.size.width - inset * 2, 1)
            let natural = Self.pointSize(of: image)
            // 小图原始尺寸居中；宽图按容器宽度等比缩小（高度可能超出 → 竖向滚动）
            let scale = natural.width > 0 ? min(1, availableWidth / natural.width) : 1
            let width = max(natural.width * scale, 1)
            let height = max(natural.height * scale, 1)
            ScrollView(.vertical) {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: width, height: height)
                    .frame(maxWidth: .infinity, minHeight: max(geo.size.height - inset * 2, height))
                    .padding(inset)
            }
            .background(CheckerboardBackground())
        }
    }

    private var placeholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 28))
                .foregroundStyle(.tertiary)
            Text(placeholderTitle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            Text(placeholderHint)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isOverPreviewLimit: Bool {
        data.count > Self.previewByteLimit
    }

    private var placeholderTitle: String {
        if isOverPreviewLimit {
            return "图片较大（\(Self.byteText(data.count))），已跳过预览"
        }
        return "无法解码这张图片（\(mime)，\(Self.byteText(data.count))）"
    }

    private var placeholderHint: String {
        if isOverPreviewLimit {
            return "可点「另存为…」保存后在预览里打开"
        }
        if display.imageFormat == nil {
            return "该图片格式暂不支持预览，可点「另存为…」保存原始文件"
        }
        return "可点「另存为…」保存原始文件"
    }

    /// 显示用的自然尺寸（点）：`NSImage.size` 有效就用它，否则退回像素尺寸。
    static func pointSize(of image: NSImage) -> CGSize {
        let size = image.size
        if size.width > 0 && size.height > 0 { return size }
        return pixelSize(of: image) ?? CGSize(width: 1, height: 1)
    }
}

/// 浅 / 深色都柔和的棋盘格底：透明 PNG 也能看清边界。
struct CheckerboardBackground: View {
    var square: CGFloat = 12
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let base = colorScheme == .dark ? Color(white: 0.16) : Color(white: 0.95)
            let alternate = colorScheme == .dark ? Color(white: 0.22) : Color(white: 0.87)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(base))
            let cols = Int(ceil(size.width / square))
            let rows = Int(ceil(size.height / square))
            for row in 0..<rows {
                for col in 0..<cols where (row + col) % 2 == 1 {
                    let rect = CGRect(x: CGFloat(col) * square, y: CGFloat(row) * square, width: square, height: square)
                    context.fill(Path(rect), with: .color(alternate))
                }
            }
        }
    }
}
