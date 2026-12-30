#!/usr/bin/env swift
// 生成 tRequest 的 App 图标（Config/AppIcon.icns）。
//
// 纯 CoreGraphics 离屏绘制（不引第三方库、不联网）：Big Sur 风格圆角方形（超椭圆 squircle），
// 靛蓝渐变底 + 柔和内高光 + 轻投影，中心是白色花括号 `{ }` 中间一支向右的箭头（请求 → 代码/接口）。
//
// 用法：
//   swift scripts/make-icon.swift                  # 重新生成 Config/AppIcon.icns
//   swift scripts/make-icon.swift --preview out.png # 另外保存一张 1024×1024 PNG 预览
//   swift scripts/make-icon.swift --iconset DIR     # 保留中间 .iconset 目录（便于用 sips 检查各尺寸）
//
// 流程：按 16/32/128/256/512 的 1x、2x 共 10 个尺寸直接以矢量重新绘制（不是把小图放大），
//       写进临时 .iconset 目录 → `iconutil -c icns` 生成 .icns → 清理临时目录。
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - 参数

var outputPath = "Config/AppIcon.icns"
var previewPath: String?
var keepIconset: String?
var args = Array(CommandLine.arguments.dropFirst())
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--preview":
        guard !args.isEmpty else { fatalError("--preview 需要一个输出 PNG 路径") }
        previewPath = args.removeFirst()
    case "--iconset":
        guard !args.isEmpty else { fatalError("--iconset 需要一个目录路径") }
        keepIconset = args.removeFirst()
    case "--out":
        guard !args.isEmpty else { fatalError("--out 需要一个 .icns 输出路径") }
        outputPath = args.removeFirst()
    case "-h", "--help":
        print("用法: swift scripts/make-icon.swift [--out Config/AppIcon.icns] [--preview 1024.png] [--iconset DIR]")
        exit(0)
    default:
        fatalError("不认识的参数：\(arg)")
    }
}

// MARK: - 绘制（设计坐标 1024×1024，y 轴向上）

func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255
    let g = CGFloat((hex >> 8) & 0xFF) / 255
    let b = CGFloat(hex & 0xFF) / 255
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
}

/// 超椭圆（squircle）路径：|x/a|^n + |y/b|^n = 1，n 越大越方，n≈5 接近 macOS Big Sur 图标外轮廓。
func squirclePath(center: CGPoint, a: CGFloat, b: CGFloat, n: CGFloat = 5, segments: Int = 720) -> CGPath {
    let path = CGMutablePath()
    for i in 0...segments {
        let t = CGFloat(i) / CGFloat(segments) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = center.x + a * (c >= 0 ? 1 : -1) * pow(abs(c), 2 / n)
        let y = center.y + b * (s >= 0 ? 1 : -1) * pow(abs(s), 2 / n)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

/// 左花括号 `{`（右花括号按 x → 1024 - x 镜像）。
func leftBracePath() -> CGPath {
    let p = CGMutablePath()
    let armX: CGFloat = 452
    let stemX: CGFloat = 364
    let tipX: CGFloat = 288
    let top: CGFloat = 752
    let bottom: CGFloat = 272
    p.move(to: CGPoint(x: armX, y: top))
    p.addCurve(to: CGPoint(x: stemX, y: 648),
               control1: CGPoint(x: 392, y: top), control2: CGPoint(x: stemX, y: 716))
    p.addLine(to: CGPoint(x: stemX, y: 578))
    p.addCurve(to: CGPoint(x: tipX, y: 512),
               control1: CGPoint(x: stemX, y: 544), control2: CGPoint(x: 330, y: 512))
    p.addCurve(to: CGPoint(x: stemX, y: 446),
               control1: CGPoint(x: 330, y: 512), control2: CGPoint(x: stemX, y: 480))
    p.addLine(to: CGPoint(x: stemX, y: 376))
    p.addCurve(to: CGPoint(x: armX, y: bottom),
               control1: CGPoint(x: stemX, y: 308), control2: CGPoint(x: 392, y: bottom))
    return p
}

func mirrored(_ path: CGPath) -> CGPath {
    var transform = CGAffineTransform(translationX: 1024, y: 0).scaledBy(x: -1, y: 1)
    return path.copy(using: &transform) ?? path
}

func drawIcon(in ctx: CGContext) {
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let tileCenter = CGPoint(x: 512, y: 512)
    let tileHalf: CGFloat = 412  // 四周留 100 设计单位 → 约 9.8% 留白
    let tile = squirclePath(center: tileCenter, a: tileHalf, b: tileHalf, n: 5)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // 1) 柔和投影（先画一次带阴影的底板，影子落在留白里）
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 30, color: rgb(0x0B1030, alpha: 0.32))
    ctx.addPath(tile)
    ctx.setFillColor(rgb(0x3E4FE0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2) 渐变底板：左上亮靛蓝 → 右下深靛紫
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let baseColors = [rgb(0x5C7CFF), rgb(0x3F55F2), rgb(0x3326B8)] as CFArray
    let gradient = CGGradient(colorsSpace: colorSpace, colors: baseColors, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: 240, y: 850),
                           end: CGPoint(x: 830, y: 180),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    // 3) 顶部柔和内高光（径向，越往上越亮一点，避免扁平）
    let glowColors = [rgb(0xFFFFFF, alpha: 0.24), rgb(0xFFFFFF, alpha: 0)] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: 430, y: 800), startRadius: 0,
                           endCenter: CGPoint(x: 430, y: 800), endRadius: 520,
                           options: [])

    // 4) 底部压暗，给图标一点落地感
    let shadeColors = [rgb(0x14105A, alpha: 0), rgb(0x14105A, alpha: 0.28)] as CFArray
    let shade = CGGradient(colorsSpace: colorSpace, colors: shadeColors, locations: [0, 1])!
    ctx.drawLinearGradient(shade,
                           start: CGPoint(x: 512, y: 330),
                           end: CGPoint(x: 512, y: 100),
                           options: [])

    // 5) 内描边：细白线让边缘在浅色/深色桌面上都立得住
    ctx.addPath(tile)
    ctx.setStrokeColor(rgb(0xFFFFFF, alpha: 0.22))
    ctx.setLineWidth(8)
    ctx.strokePath()
    ctx.restoreGState()

    // 6) 白色符号：{ → }
    let symbolStroke: CGFloat = 56
    let arrowStroke: CGFloat = 48
    let brace = leftBracePath()
    let arrow = CGMutablePath()
    arrow.move(to: CGPoint(x: 456, y: 512))
    arrow.addLine(to: CGPoint(x: 568, y: 512))
    arrow.move(to: CGPoint(x: 568, y: 512))
    arrow.addLine(to: CGPoint(x: 522, y: 466))
    arrow.move(to: CGPoint(x: 568, y: 512))
    arrow.addLine(to: CGPoint(x: 522, y: 558))

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 16, color: rgb(0x0B1030, alpha: 0.30))
    ctx.setStrokeColor(rgb(0xFFFFFF))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setLineWidth(symbolStroke)
    ctx.addPath(brace)
    ctx.strokePath()
    ctx.addPath(mirrored(brace))
    ctx.strokePath()
    ctx.setLineWidth(arrowStroke)
    ctx.addPath(arrow)
    ctx.strokePath()
    ctx.restoreGState()
}

// MARK: - 输出 PNG / iconset / icns

func writePNG(size: Int, to url: URL) {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: colorSpace,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("无法创建 \(size)×\(size) 位图上下文")
    }
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    drawIcon(in: ctx)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("无法写出 \(url.path)")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("PNG 写入失败：\(url.path)") }
}

let fm = FileManager.default
let workDir = fm.temporaryDirectory.appendingPathComponent("trequest-make-icon-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = keepIconset.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? workDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
if keepIconset == nil {
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
}

let entries: [(name: String, size: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]
for entry in entries {
    writePNG(size: entry.size, to: iconsetDir.appendingPathComponent(entry.name))
}
print("==> 已绘制 \(entries.count) 张 PNG → \(iconsetDir.path)")

if let previewPath {
    let previewURL = URL(fileURLWithPath: previewPath)
    try fm.createDirectory(at: previewURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    writePNG(size: 1024, to: previewURL)
    print("==> 预览 → \(previewURL.path)")
}

let outURL = URL(fileURLWithPath: outputPath)
try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconsetDir.path, "-o", outURL.path]
task.standardOutput = FileHandle.standardOutput
task.standardError = FileHandle.standardError
try task.run()
task.waitUntilExit()
guard task.terminationStatus == 0 else { fatalError("iconutil 失败（退出码 \(task.terminationStatus)）") }
let size = (try fm.attributesOfItem(atPath: outURL.path)[.size] as? NSNumber)?.intValue ?? 0
print("==> 生成 \(outURL.path)（\(size) 字节）")
if keepIconset == nil { try? fm.removeItem(at: workDir) }
