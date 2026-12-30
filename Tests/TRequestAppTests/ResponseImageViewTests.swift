import XCTest
import AppKit
import TRequestCore
@testable import TRequestApp

/// 响应体图片预览的 App 侧纯逻辑：`ResponseImageView` 的 ImageIO 下采样解码 / 原图像素尺寸 / 信息行文案，
/// `AppModel.responseDisplay` 对图片响应的分类，以及图片类型「另存为…」默认扩展名。
@MainActor
final class ResponseImageViewTests: XCTestCase {

    /// 2×3 的合法 PNG（RGBA 红色）。
    private static let png2x3 = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAAC56t6BAAAAEUlEQVR4nGP4z8DwH4QZMBgAoXkL9U3EmgcAAAAASUVORK5CYII=")!
    /// 3000×100 的合法 PNG（纯色压缩后很小）：验证缩略图按长边下采样、原图尺寸来自元数据。
    private static let png3000x100 = Data(base64Encoded: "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")!

    private func body(_ data: Data) -> ResponseBody {
        try! ResponseBody(data: data)
    }

    private func imageDisplay(_ contentType: String? = "image/png") -> ResponseBodyDisplay {
        ResponseBodyDisplay.classify(contentType: contentType, body: body(Self.png2x3))
    }

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testValidPNGDecodesWithImageIOAndReportsOriginalPixelSize() {
        let display = imageDisplay()
        XCTAssertEqual(display.kind, .image)
        let fileBody = body(Self.png2x3)
        let preview = ResponseImageView.makePreview(from: fileBody, display: display)
        XCTAssertNotNil(preview, "合法 PNG 应能被 ImageIO 解码")
        XCTAssertEqual(fileBody.totalBytesRead, 0, "预览走 ImageIO 文件 URL，不把响应体读成 Data")
        guard let preview else { return }
        XCTAssertEqual(preview.pixelSize, CGSize(width: 2, height: 3))
        XCTAssertEqual(ResponseImageView.thumbnailPixelSize(of: preview), CGSize(width: 2, height: 3))
    }

    func testLargeImageIsDownsampledToLongestSideCapButReportsOriginalDimensions() {
        let display = ResponseBodyDisplay.classify(contentType: "image/png", body: body(Self.png3000x100))
        let preview = ResponseImageView.makePreview(from: body(Self.png3000x100), display: display)
        XCTAssertNotNil(preview)
        guard let preview else { return }
        XCTAssertEqual(preview.pixelSize, CGSize(width: 3000, height: 100), "信息行用元数据里的原图像素尺寸")
        let thumb = ResponseImageView.thumbnailPixelSize(of: preview)
        XCTAssertEqual(thumb?.width, 2048, "长边下采样到 maxThumbnailPixelSize")
        XCTAssertEqual(thumb?.height ?? 0, 68, accuracy: 1, "保持宽高比（100×2048/3000≈68.3）")

        // 更小的上限也生效
        let tiny = ResponseImageView.makePreview(from: body(Self.png3000x100), display: display, maxPixelSize: 300)
        XCTAssertEqual(tiny.flatMap(ResponseImageView.thumbnailPixelSize(of:))?.width, 300)
        XCTAssertEqual(tiny?.pixelSize, CGSize(width: 3000, height: 100))
    }

    func testInvalidImageBytesReturnNilFromDecoder() {
        let garbage = Data("not an image at all".utf8)
        let display = ResponseBodyDisplay.classify(contentType: "image/png", body: body(garbage))
        XCTAssertEqual(display.kind, .image)
        XCTAssertTrue(display.isImagePreviewable)
        // 声明了 image/png 但内容不是合法图片 → 解码失败，界面走「无法解码」占位
        XCTAssertNil(ResponseImageView.makePreview(from: body(garbage), display: display))
    }

    func testUnknownImageSubtypeIsNotDecodedEvenWithValidPNGBytes() {
        let display = ResponseBodyDisplay.classify(contentType: "image/x-foo", body: body(Self.png2x3))
        XCTAssertEqual(display.kind, .image)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(ResponseImageView.makePreview(from: body(Self.png2x3), display: display))
    }

    func testOversizedImageIsNotDecoded() throws {
        let display = imageDisplay()
        // 用「只有几个字节、但申报 byteCount 超过上限」的文件模拟大图：判断只看 byteCount，不读文件
        let smallFile = try ResponseBody(data: Data([0x89, 0x50, 0x4E, 0x47]))
        let big = ResponseBody(
            fileURL: smallFile.fileURL,
            byteCount: ResponseImageView.previewByteLimit + 1,
            ownsFile: false
        )
        XCTAssertNil(ResponseImageView.makePreview(from: big, display: display), "超过预览上限不解码，只提示可另存")
        XCTAssertEqual(big.totalBytesRead, 0)
        XCTAssertEqual(ResponseImageView.previewByteLimit, 32 * 1024 * 1024)
        XCTAssertEqual(ResponseImageView.maxThumbnailPixelSize, 2048)
    }

    func testEmptyImageDataIsNotDecoded() {
        let empty = body(Data())
        let display = ResponseBodyDisplay.classify(contentType: "image/png", body: empty)
        XCTAssertEqual(display.kind, .image)
        XCTAssertNil(ResponseImageView.makePreview(from: empty, display: display))
    }

    func testInfoTextFormat() {
        XCTAssertEqual(
            ResponseImageView.infoText(pixelSize: CGSize(width: 1200, height: 800), byteCount: 46285, mime: "image/png"),
            "1200×800 像素 · 45.2 KB · image/png"
        )
        XCTAssertEqual(
            ResponseImageView.infoText(pixelSize: nil, byteCount: 512, mime: "image/png"),
            "512 B · image/png"
        )
        XCTAssertEqual(ResponseImageView.byteText(2 * 1024 * 1024), "2.00 MB")
    }

    func testAppModelResponseDisplayClassifiesImageResponseOnDemand() {
        let model = AppModel()
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "image/png"],
            body: body(Self.png2x3),
            durationMs: 4,
            byteCount: Self.png2x3.count,
            finalURL: nil
        )
        model.response = response
        XCTAssertNil(model.responseDisplay, "响应到达不在 didSet 里预计算分类")
        XCTAssertNil(model.responseTextView)
        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.kind, .image)
        XCTAssertEqual(model.responseDisplay?.imageFormat, .png)
        XCTAssertNil(model.responseTextView, "图片响应不加载文本")
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit)
    }

    func testSuggestedSaveNameForImageContentTypes() {
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/png"), "response.png")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/jpeg"), "response.jpg")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/gif; charset=binary"), "response.gif")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/webp"), "response.webp")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/heic"), "response.heic")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/tiff"), "response.tiff")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/bmp"), "response.bmp")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/x-icon"), "response.ico")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/svg+xml"), "response.svg")
        // 没有 image Content-Type、靠魔数识别的图片：用检测到的格式兜底扩展名
        XCTAssertEqual(
            ResponsePanelView.suggestedSaveName(for: nil, detectedImageFormat: .png),
            "response.png"
        )
        XCTAssertEqual(
            ResponsePanelView.suggestedSaveName(for: "application/octet-stream", detectedImageFormat: .webp),
            "response.webp"
        )
        // 非图片不受影响
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "application/json"), "response.json")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: nil), "response.bin")
    }
}
