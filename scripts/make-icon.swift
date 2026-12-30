#!/usr/bin/env swift
// 生成 tRequest 的 App 图标（Config/AppIcon.icns）。
//
// 纯 CoreGraphics 离屏绘制（不引第三方库、不联网）。
// 设计沿 tShot 那套「同一作者」的底子：整块铺满画布的深石板色圆角方形（圆角半径 225/1024，
// 与 tShot 一致）、上浅下深的板岩渐变、四角一组圆头取景角标（tShot 的招牌），
// 配色只用板岩底 + 纯白 + 暖橙（tShot 的橙 #FF5A3C）——暖橙做主符号的钩爪，纯白做被抓住的地球。
// 主符号：一只圆润的三指小抓手（爪）从右上方伸下来，勾住一颗带经纬线的地球（白色实心球，
// 经纬线是「挖空」露出底色），呼应 tRequest = 抓接口 / 拉网络请求。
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

let canvas: CGFloat = 1024
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// 调色板：与 tShot 图标同族（深板岩底 / 浅板岩角标 / 暖橙 + 纯白符号）
let slateTop = rgb(0x444953)
let slateMid = rgb(0x1F2229)
let slateBottom = rgb(0x15171C)
let bracketColor = rgb(0x6F7986)
let accentOrange = rgb(0xFF5A3C)
let symbolWhite = rgb(0xFFFFFF)

/// 整块底板：从顶到底的板岩渐变 + 顶部柔光 + 底部压暗。
/// 也用来「挖空」白色球体上的经纬线和钩爪周围的留白缝——同一套渐变重画一遍，
/// 挖出来的地方和底下的背景严丝合缝。
func drawBackdrop(in ctx: CGContext) {
    let area = CGRect(x: 0, y: 0, width: canvas, height: canvas)
    let base = CGGradient(colorsSpace: sRGB,
                          colors: [slateTop, slateMid, slateBottom] as CFArray,
                          locations: [0, 0.55, 1])!
    ctx.saveGState()
    ctx.clip(to: area)
    ctx.drawLinearGradient(base,
                           start: CGPoint(x: 512, y: 1024),
                           end: CGPoint(x: 512, y: 0),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let glow = CGGradient(colorsSpace: sRGB,
                          colors: [rgb(0xFFFFFF, alpha: 0.07), rgb(0xFFFFFF, alpha: 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: 512, y: 1010), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 1010), endRadius: 520,
                           options: [])
    let shade = CGGradient(colorsSpace: sRGB,
                           colors: [rgb(0x090B10, alpha: 0), rgb(0x090B10, alpha: 0.38)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(shade,
                           start: CGPoint(x: 512, y: 320),
                           end: CGPoint(x: 512, y: 0),
                           options: [])
    ctx.restoreGState()
}

/// 四个圆头取景角标（tShot 图标的招牌元素）：中心线距边 140，臂长 104，线宽 26。
func cornerBrackets() -> CGPath {
    let inset: CGFloat = 140
    let arm: CGFloat = 104
    let lo = inset
    let hi = canvas - inset
    let path = CGMutablePath()
    // 左上
    path.move(to: CGPoint(x: lo + arm, y: hi))
    path.addLine(to: CGPoint(x: lo, y: hi))
    path.addLine(to: CGPoint(x: lo, y: hi - arm))
    // 右上
    path.move(to: CGPoint(x: hi - arm, y: hi))
    path.addLine(to: CGPoint(x: hi, y: hi))
    path.addLine(to: CGPoint(x: hi, y: hi - arm))
    // 右下
    path.move(to: CGPoint(x: hi, y: lo + arm))
    path.addLine(to: CGPoint(x: hi, y: lo))
    path.addLine(to: CGPoint(x: hi - arm, y: lo))
    // 左下
    path.move(to: CGPoint(x: lo, y: lo + arm))
    path.addLine(to: CGPoint(x: lo, y: lo))
    path.addLine(to: CGPoint(x: lo + arm, y: lo))
    return path
}

// 地球：略偏左下的白色实心球
let globeCenter = CGPoint(x: 436, y: 424)
let globeRadius: CGFloat = 204
let globeLineWidth: CGFloat = 26

// 小抓手：一只圆润的三指爪从右上方伸下来，勾住地球的右上沿
let clawWidth: CGFloat = 58          // 每根手指的笔画粗细
let clawHubCenter = CGPoint(x: 716, y: 712)
let clawHubRadius: CGFloat = 76      // 手背/掌根那坨圆润的橙色

/// 三根手指（圆头粗笔画，从左到右依次勾住地球顶 / 右上 / 右沿）。
func clawFingers() -> [CGPath] {
    var fingers: [CGPath] = []

    // ① 最长的一根：越过球顶再往下勾
    let f1 = CGMutablePath()
    f1.move(to: CGPoint(x: 706, y: 738))
    f1.addCurve(to: CGPoint(x: 452, y: 606),
                control1: CGPoint(x: 612, y: 806),
                control2: CGPoint(x: 474, y: 766))
    fingers.append(f1)

    // ② 中间一根：勾在球的右上象限
    let f2 = CGMutablePath()
    f2.move(to: CGPoint(x: 724, y: 700))
    f2.addCurve(to: CGPoint(x: 560, y: 548),
                control1: CGPoint(x: 628, y: 700),
                control2: CGPoint(x: 582, y: 660))
    fingers.append(f2)

    // ③ 最短的一根：贴着球的右沿
    let f3 = CGMutablePath()
    f3.move(to: CGPoint(x: 736, y: 652))
    f3.addCurve(to: CGPoint(x: 614, y: 466),
                control1: CGPoint(x: 706, y: 580),
                control2: CGPoint(x: 678, y: 536))
    fingers.append(f3)

    return fingers
}

func stroked(_ path: CGPath, width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

/// 用底色重画一遍 = 在当前上下文里挖空给定路径（调用前已 clip 到要挖的区域）。
func carve(_ ctx: CGContext, _ region: CGPath) {
    ctx.saveGState()
    ctx.addPath(region)
    ctx.clip()
    ctx.beginPath()
    drawBackdrop(in: ctx)
    ctx.restoreGState()
}

func drawIcon(in ctx: CGContext) {
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // 1) 铺满画布的圆角方形底板（圆角半径 225，四角透明）
    let tile = CGPath(roundedRect: CGRect(x: 0, y: 0, width: canvas, height: canvas),
                      cornerWidth: 225, cornerHeight: 225, transform: nil)

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    drawBackdrop(in: ctx)
    ctx.restoreGState()

    // 2) 地球：白色实心球
    ctx.setFillColor(symbolWhite)
    ctx.fillEllipse(in: CGRect(x: globeCenter.x - globeRadius, y: globeCenter.y - globeRadius,
                               width: globeRadius * 2, height: globeRadius * 2))

    // 3) 挖出经纬线（赤道 + 一条竖向经线圈），裁剪限制在球内，球的外轮廓保持完整
    var lines = CGMutablePath()
    lines.move(to: CGPoint(x: globeCenter.x - globeRadius, y: globeCenter.y))
    lines.addLine(to: CGPoint(x: globeCenter.x + globeRadius, y: globeCenter.y))
    let meridianRect = CGRect(x: globeCenter.x - 92, y: globeCenter.y - globeRadius,
                              width: 184, height: globeRadius * 2)
    lines.addEllipse(in: meridianRect)
    let lineRegion = stroked(lines, width: globeLineWidth)
    ctx.saveGState()
    let innerDisc = CGPath(ellipseIn: CGRect(x: globeCenter.x - (globeRadius - globeLineWidth / 2),
                                             y: globeCenter.y - (globeRadius - globeLineWidth / 2),
                                             width: (globeRadius - globeLineWidth / 2) * 2,
                                             height: (globeRadius - globeLineWidth / 2) * 2),
                           transform: nil)
    ctx.addPath(innerDisc)
    ctx.clip()
    carve(ctx, lineRegion)
    ctx.restoreGState()

    // 4) 钩爪 + 手背：暖橙色圆头粗笔画，压在白色地球上（橙 / 白强对比，不用再加描边）
    let fingerPaths = clawFingers().map { stroked($0, width: clawWidth) }
    ctx.setFillColor(accentOrange)
    for p in fingerPaths { ctx.addPath(p); ctx.fillPath() }
    ctx.fillEllipse(in: CGRect(x: clawHubCenter.x - clawHubRadius, y: clawHubCenter.y - clawHubRadius,
                               width: clawHubRadius * 2, height: clawHubRadius * 2))

    // 5) 四角取景角标
    ctx.setStrokeColor(bracketColor)
    ctx.setLineWidth(26)
    ctx.addPath(cornerBrackets())
    ctx.strokePath()
}

// MARK: - 输出 PNG / iconset / icns

func writePNG(size: Int, to url: URL) {
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: sRGB,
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
