import XCTest
import AppKit
import TRequestCore
@testable import TRequestApp

/// 响应体图片预览的 App 侧纯逻辑：`ResponseImageView` 的解码 / 像素尺寸 / 信息行文案，
/// `AppModel.responseDisplay` 对图片响应的分类，以及图片类型「另存为…」默认扩展名。
@MainActor
final class ResponseImageViewTests: XCTestCase {

    /// 2×3 的合法 PNG（RGBA 红色）。
    private static let png2x3 = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAYAAAC56t6BAAAAEUlEQVR4nGP4z8DwH4QZMBgAoXkL9U3EmgcAAAAASUVORK5CYII=")!

    private func imageDisplay(_ contentType: String? = "image/png") -> ResponseBodyDisplay {
        ResponseBodyDisplay.make(contentType: contentType, body: Self.png2x3)
    }

    func testValidPNGDecodesAndReportsPixelSize() {
        let display = imageDisplay()
        XCTAssertEqual(display.kind, .image)
        let image = ResponseImageView.decodedImage(from: Self.png2x3, display: display)
        XCTAssertNotNil(image, "合法 PNG 应能被 NSImage 解码")
        guard let image else { return }
        XCTAssertEqual(ResponseImageView.pixelSize(of: image), CGSize(width: 2, height: 3))
    }

    func testInvalidImageBytesReturnNilFromDecoder() {
        let garbage = Data("not an image at all".utf8)
        let display = ResponseBodyDisplay.make(contentType: "image/png", body: garbage)
        XCTAssertEqual(display.kind, .image)
        XCTAssertTrue(display.isImagePreviewable)
        // 声明了 image/png 但内容不是合法图片 → 解码失败，界面走「无法解码」占位
        XCTAssertNil(ResponseImageView.decodedImage(from: garbage, display: display))
    }

    func testUnknownImageSubtypeIsNotDecodedEvenWithValidPNGBytes() {
        let display = ResponseBodyDisplay.make(contentType: "image/x-foo", body: Self.png2x3)
        XCTAssertEqual(display.kind, .image)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(ResponseImageView.decodedImage(from: Self.png2x3, display: display))
    }

    func testOversizedImageIsNotDecoded() {
        let display = imageDisplay()
        let big = Data(repeating: 0, count: ResponseImageView.previewByteLimit + 1)
        XCTAssertNil(ResponseImageView.decodedImage(from: big, display: display), "超过预览上限不解码，只提示可另存")
        XCTAssertEqual(ResponseImageView.previewByteLimit, 32 * 1024 * 1024)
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

    func testAppModelResponseDisplayClassifiesImageResponse() {
        let model = AppModel()
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "image/png"],
            body: Self.png2x3,
            durationMs: 4,
            byteCount: Self.png2x3.count,
            finalURL: nil
        )
        model.response = response
        XCTAssertEqual(model.responseDisplay?.kind, .image)
        XCTAssertEqual(model.responseDisplay?.imageFormat, .png)
        XCTAssertNil(model.responseDisplay?.text)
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
