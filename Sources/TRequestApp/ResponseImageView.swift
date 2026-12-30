import SwiftUI
import AppKit
import ImageIO
import TRequestCore

/// `ResponseImagePreview`（含 `NSImage`，非 Sendable）跨后台线程返回用的盒子。
private struct DetachedImagePreview: @unchecked Sendable {
    let preview: ResponseImagePreview?
}

/// 解码后的图片预览：下采样缩略图 + 原图像素尺寸（来自元数据，不解整图）。
struct ResponseImagePreview {
    /// 下采样后的缩略图（`NSImage` 包一层 `CGImage`）。
    let image: NSImage
    /// 原图像素宽高（`CGImageSource` 元数据；拿不到时退回缩略图尺寸）。
    let pixelSize: CGSize
}

/// 响应体是图片（`.image`）时的预览区：
/// - 直接用 ImageIO 从落盘文件（`CGImageSourceCreateWithURL`）按需下采样
///   （`CGImageSourceCreateThumbnailAtIndex`，长边最多 `maxThumbnailPixelSize`），
///   **不把响应体读成 `Data`**，也不把大图整张解码进内存；原图像素宽高只读元数据属性。
/// - 是否跳过预览按 `body.byteCount` 判断（不读文件）。
/// - 缩略图在 `.task(id: body.fileURL)` 里解一次并存在 `@State`：同一响应重建视图不重复解码，换响应才重解。
/// - 成功显示「信息行 + 棋盘格底的自适应预览」；
/// - 解码失败 / 格式不在预览支持范围 / 图片过大（不解码）时显示占位说明（仍可「另存为…」）。
///
/// 只对「已知栅格格式」（`display.isImagePreviewable`，PNG / JPEG / GIF / WebP / HEIC / HEIF / TIFF / BMP / ICO）
/// 尝试解码；`image/svg+xml` 在 Core 里归 XML 文本，不会走到这里。
struct ResponseImageView: View {
    /// 超过这个大小就不解码预览（避免一张特大图卡住界面），只给提示 + 让用户另存。
    nonisolated static let previewByteLimit = 32 * 1024 * 1024
    /// 下采样上限：缩略图长边最多这么多像素（RGBA 最坏约 2048×2048×4 ≈ 16 MB，与原图尺寸无关）。
    nonisolated static let maxThumbnailPixelSize = 2048

    let responseBody: ResponseBody
    let display: ResponseBodyDisplay
    @State private var preview: ResponseImagePreview?
    @State private var didAttempt = false

    init(body: ResponseBody, display: ResponseBodyDisplay) {
        self.responseBody = body
        self.display = display
    }

    /// ImageIO 从文件下采样解码：长边限制在 `maxPixelSize`，带 EXIF 方向校正；失败返回 nil。
    /// 只按文件 URL 打开，不读整份 `Data`。
    ///
    /// `nonisolated`：`SwiftUI.View` 是 `@MainActor`，但这个方法只读 `Sendable` 入参 + 静态常量，
    /// `.task` 里要在 `Task.detached` 后台线程调它（审计 Q14）。
    nonisolated static func makePreview(
        from body: ResponseBody,
        display: ResponseBodyDisplay,
        maxPixelSize: Int = maxThumbnailPixelSize
    ) -> ResponseImagePreview? {
        guard display.isImagePreviewable,
              body.byteCount > 0,
              body.byteCount <= previewByteLimit else { return nil }
        guard let source = CGImageSourceCreateWithURL(body.fileURL as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let originalPixelSize = sourcePixelSize(source)
        let cap = max(maxPixelSize, 1)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: cap,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        let pixelSize = originalPixelSize ?? CGSize(width: cgImage.width, height: cgImage.height)
        return ResponseImagePreview(image: image, pixelSize: pixelSize)
    }

    /// 只读元数据里的原始像素宽高（`kCGImagePropertyPixelWidth/Height`），不解码像素。
    nonisolated static func sourcePixelSize(_ source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// 缩略图 CGImage 的像素尺寸（单测用来验证下采样生效）。
    static func thumbnailPixelSize(of preview: ResponseImagePreview) -> CGSize? {
        guard let cg = preview.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return CGSize(width: cg.width, height: cg.height)
    }

    /// 信息行：`1200×800 像素 · 45.2 KB · image/png`。
    static func infoText(pixelSize: CGSize?, byteCount: Int, mime: String) -> String {
        var parts: [String] = []
        if let pixelSize {
            parts.append(L10n.t(
                "\(Int(pixelSize.width.rounded()))×\(Int(pixelSize.height.rounded())) 像素",
                "\(Int(pixelSize.width.rounded()))×\(Int(pixelSize.height.rounded())) px"
            ))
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
        display.imageMIMEType ?? L10n.t("图片", "Image")
    }

    var body: some View {
        Group {
            if didAttempt {
                if let preview {
                    VStack(alignment: .leading, spacing: 0) {
                        infoRow(preview: preview)
                        Hairline()
                        imagePreview(preview: preview)
                    }
                } else {
                    placeholder
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: responseBody.fileURL) {
            // 同一响应只解一次；换响应（fileURL 变）才重新下采样。
            // 解码（ImageIO 读文件 + 下采样，最多 2048² 像素）放后台线程，别卡主线程（审计 Q14）。
            preview = nil
            didAttempt = false
            let body = responseBody
            let displayInfo = display
            let decoded = await Task.detached(priority: .userInitiated) {
                DetachedImagePreview(preview: ResponseImageView.makePreview(from: body, display: displayInfo))
            }.value
            guard !Task.isCancelled else { return }
            preview = decoded.preview
            didAttempt = true
        }
    }

    private func infoRow(preview: ResponseImagePreview) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(Self.infoText(pixelSize: preview.pixelSize, byteCount: responseBody.byteCount, mime: mime))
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

    private func imagePreview(preview: ResponseImagePreview) -> some View {
        GeometryReader { geo in
            let inset: CGFloat = 16
            let availableWidth = max(geo.size.width - inset * 2, 1)
            let natural = preview.pixelSize
            // 小图原始尺寸居中；宽图按容器宽度等比缩小（高度可能超出 → 竖向滚动）
            let scale = natural.width > 0 ? min(1, availableWidth / natural.width) : 1
            let width = max(natural.width * scale, 1)
            let height = max(natural.height * scale, 1)
            ScrollView(.vertical) {
                Image(nsImage: preview.image)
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
        responseBody.byteCount > Self.previewByteLimit
    }

    private var placeholderTitle: String {
        if isOverPreviewLimit {
            return L10n.t("图片较大（\(Self.byteText(responseBody.byteCount))），已跳过预览", "The image is large (\(Self.byteText(responseBody.byteCount))) — preview skipped")
        }
        return L10n.t("无法解码这张图片（\(mime)，\(Self.byteText(responseBody.byteCount))）", "Could not decode this image (\(mime), \(Self.byteText(responseBody.byteCount)))")
    }

    private var placeholderHint: String {
        if isOverPreviewLimit {
            return L10n.t("可点「另存为…」保存后在预览里打开", "Use Save As… to save it and open it in Preview")
        }
        if display.imageFormat == nil {
            return L10n.t("该图片格式暂不支持预览，可点「另存为…」保存原始文件", "This image format can't be previewed yet; use Save As… to save the original file")
        }
        return L10n.t("可点「另存为…」保存原始文件", "Use Save As… to save the original file")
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
