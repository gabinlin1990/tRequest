#!/usr/bin/env swift
// 生成 tRequest 的 App 图标（Config/AppIcon.icns）。
//
// 纯 CoreGraphics 离屏绘制（不引第三方库、不联网）。
// 构图（与 tShot 同一作者、同一家族）：
//   · 底：铺满画布、圆角半径 225（/1024）的深板岩圆角方形，上浅下深的板岩渐变
//     （#444953 → #1F2229 → #15171C）+ 顶部柔光 + 底部压暗，四角透明。不再画 tShot 的四角取景角标。
//   · 主体：tShot App 图标同款手写小篆「汀」字形（《说文》Shuowen Seal 字库，OFL-1.1 轮廓矢量，
//     与 tShot/Domain/StatusBarIcon.swift 内嵌的是同一套轮廓）：左「水」暖橙 #FF5A3C、右「丁」纯白，
//     放在图标左中偏上做主体。
//   · 外围：「一只手抓住互联网」——一只暖橙色的手（手腕 + 圆角掌心 + 三根带指节的圆润手指 + 对握的拇指）
//     从右上角伸下来，手指贴着球面扣住一颗白色实心地球的上半部、拇指绕过球右沿扣在右下，
//     地球（赤道 + 一条竖向经线圈，经纬线用底色「挖空」露出底板渐变）放在字形右侧偏下，和字形并排不压字。
// 配色只用板岩底 + 纯白 + 暖橙（tShot 的橙 #FF5A3C）。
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

// MARK: - 小篆「汀」字形（《说文》Shuowen Seal，OFL-1.1；与 tShot 图标 / 状态栏图标同源轮廓）

/// 字形原始包围盒（字库坐标，y 轴向下）
let glyphBoxX0 = 289.0, glyphBoxY0 = -771.0, glyphBoxX1 = 898.0, glyphBoxY1 = 133.0

/// 小篆「汀」轮廓：6 个子路径，M/L/Q/Z 指令（Shuowen Seal 字形，OFL-1.1）。
let glyphData: String = """
M 715 126 L 715 126 Q 712 125 707 117 L 707 117 Q 706 114 703.5 111 Q 701 108 700 105 L 700 105 Q 696 102 695.5 98 Q 695 94 695 81 L 695 81 Q 694 73 693.5 56 Q 693 39 692 22 L 692 22 Q 692 -16 691 -53 Q 690 -90 691 -125 L 691 -125 Q 691 -140 691 -165.5 Q 691 -191 690 -213 L 690 -213 Q 690 -234 690 -253.5 Q 690 -273 691 -281 L 691 -281 Q 695 -313 697 -333.5 Q 699 -354 700 -378 L 700 -378 Q 700 -398 700 -405.5 Q 700 -413 698 -417 L 698 -417 Q 692 -430 704 -445 L 704 -445 Q 715 -458 721 -458.5 Q 727 -459 741 -447 L 741 -447 Q 758 -435 762.5 -426 Q 767 -417 762 -401 L 762 -401 Q 760 -393 758 -368 L 758 -368 Q 757 -357 755.5 -344 Q 754 -331 754 -322 L 754 -322 Q 753 -313 752.5 -304 Q 752 -295 752 -291 L 752 -291 Q 752 -287 751 -280 Q 750 -273 749 -267 L 749 -267 Q 748 -250 751 -235 L 751 -235 Q 752 -228 752.5 -222.5 Q 753 -217 753 -215 L 753 -215 Q 752 -213 751 -198 Q 750 -183 749.5 -165 Q 749 -147 749 -134 L 749 -134 Q 751 -98 748 -86 L 748 -86 Q 747 -79 752 -67 L 752 -67 Q 760 -49 754 -35 L 754 -35 Q 751 -29 755 -22 L 755 -22 Q 757 -16 757.5 -8.5 Q 758 -1 758 23 L 758 23 Q 757 38 756 50.5 Q 755 63 755 66 L 755 66 Q 755 68 756 72.5 Q 757 77 757 81 L 757 81 Q 758 89 757.5 92 Q 757 95 754 99 L 754 99 Q 748 105 746 116 L 746 116 Q 742 126 732.5 129.5 Q 723 133 715 126 Z
M 445 107 L 445 107 Q 428 104 425 88 L 425 88 Q 424 87 422 81.5 Q 420 76 419 72 L 419 72 Q 416 67 415 60.5 Q 414 54 414 51 L 414 51 Q 413 47 412 41.5 Q 411 36 408 32 L 408 32 Q 404 22 402 5 L 402 5 Q 402 -1 400.5 -10.5 Q 399 -20 398 -27 L 398 -27 Q 395 -63 390 -95 L 390 -95 Q 389 -104 388 -112 Q 387 -120 387 -123 L 387 -123 Q 383 -129 387 -142 L 387 -142 Q 388 -154 387 -169 L 387 -169 Q 386 -174 385 -180.5 Q 384 -187 385 -190 L 385 -190 Q 388 -215 390 -242.5 Q 392 -270 391 -278 L 391 -278 Q 391 -293 394 -299 L 394 -299 Q 395 -303 396 -310 Q 397 -317 397 -325 L 397 -325 Q 399 -341 404 -354 L 404 -354 Q 406 -359 408.5 -366.5 Q 411 -374 411 -381 L 411 -381 Q 412 -387 413 -394 Q 414 -401 416 -404 L 416 -404 Q 419 -409 421 -430 Q 423 -451 424 -477 Q 425 -503 424.5 -524 Q 424 -545 422 -552 L 422 -552 Q 421 -554 420 -564 Q 419 -574 419 -585 L 419 -585 Q 417 -612 414 -617 L 414 -617 Q 411 -621 402 -638 Q 393 -655 385 -670 L 385 -670 Q 381 -681 374 -686 L 374 -686 Q 363 -694 363 -708 L 363 -708 Q 363 -718 375 -727 Q 387 -736 400 -737 L 400 -737 Q 408 -737 411 -735.5 Q 414 -734 423 -726 L 423 -726 Q 446 -706 449 -691 L 449 -691 Q 450 -688 452 -684 Q 454 -680 457 -676 L 457 -676 Q 461 -664 461 -662 L 461 -662 Q 461 -659 466 -651 L 466 -651 Q 474 -642 478 -625 Q 482 -608 483 -574 L 483 -574 Q 483 -560 486 -553 L 486 -553 Q 488 -546 488 -530 Q 488 -514 486 -508 L 486 -508 Q 484 -503 482 -483.5 Q 480 -464 479 -447 L 479 -447 Q 479 -437 473 -431 L 473 -431 Q 467 -425 467 -417 L 467 -417 Q 467 -407 465 -402 L 465 -402 Q 463 -400 462 -392 Q 461 -384 460 -376 L 460 -376 Q 459 -368 458 -359.5 Q 457 -351 455 -348 L 455 -348 Q 454 -343 453.5 -335.5 Q 453 -328 452 -321 L 452 -321 Q 451 -313 450 -306.5 Q 449 -300 447 -297 L 447 -297 Q 446 -295 444.5 -286 Q 443 -277 442 -267 L 442 -267 Q 441 -257 440.5 -248 Q 440 -239 439 -238 L 439 -238 Q 438 -233 438 -215 Q 438 -197 439 -178.5 Q 440 -160 441 -155 L 441 -155 Q 442 -151 444 -146 Q 446 -141 448 -138 L 448 -138 Q 455 -125 449 -118 L 449 -118 Q 444 -111 449 -94 L 449 -94 Q 451 -91 452 -84 Q 453 -77 453 -72 L 453 -72 Q 453 -59 455 -49 L 455 -49 Q 459 -42 461 -24 L 461 -24 Q 462 -18 463.5 -12 Q 465 -6 465 -5 L 465 -5 Q 466 -3 467.5 2.5 Q 469 8 471 14 L 471 14 Q 472 25 475 32 L 475 32 Q 478 35 482 46.5 Q 486 58 486 64 L 486 64 Q 486 85 470 102 L 470 102 Q 462 110 458.5 110.5 Q 455 111 445 107 Z
M 318 53 L 318 53 Q 307 42 306 33 L 306 33 Q 306 29 304.5 24 Q 303 19 302 15 L 302 15 Q 295 -6 295 -37 L 295 -37 Q 295 -44 294 -53.5 Q 293 -63 292 -68 L 292 -68 Q 289 -79 291 -91 L 291 -91 Q 293 -102 293 -124 L 293 -124 Q 293 -133 293 -143 Q 293 -153 294 -158 L 294 -158 Q 296 -175 296 -203 L 296 -203 Q 296 -234 300 -241 L 300 -241 Q 301 -245 302.5 -252.5 Q 304 -260 304 -267 L 304 -267 Q 307 -311 313 -330 L 313 -330 Q 315 -342 315 -353 L 315 -353 Q 315 -363 320 -368 L 320 -368 Q 330 -376 338 -368 L 338 -368 Q 343 -361 359 -357 L 359 -357 Q 366 -356 371 -344 L 371 -344 Q 377 -335 377.5 -330.5 Q 378 -326 372 -318 L 372 -318 Q 371 -314 368.5 -309 Q 366 -304 365 -299 L 365 -299 Q 365 -296 364 -290.5 Q 363 -285 362 -281 L 362 -281 Q 359 -270 355.5 -250.5 Q 352 -231 349 -214.5 Q 346 -198 346 -195 L 346 -195 Q 346 -187 344 -179 L 344 -179 Q 342 -175 341 -154 Q 340 -133 340.5 -108.5 Q 341 -84 343 -68 L 343 -68 Q 345 -40 348.5 -21 Q 352 -2 353 4 L 353 4 Q 361 19 350 40 L 350 40 Q 339 64 331 64 L 331 64 Q 326 64 318 53 Z
M 538 0 L 538 0 Q 517 -14 513 -29 L 513 -29 Q 511 -43 502 -53 L 502 -53 Q 500 -55 498 -59.5 Q 496 -64 496 -68 L 496 -68 Q 493 -79 490 -85 L 490 -85 Q 486 -91 484 -105 L 484 -105 Q 484 -117 479 -124 L 479 -124 Q 475 -131 469.5 -153.5 Q 464 -176 462 -198 L 462 -198 Q 459 -249 468 -291 L 468 -291 Q 475 -312 472 -317 L 472 -317 Q 470 -324 471.5 -340 Q 473 -356 475 -363 L 475 -363 Q 481 -373 484.5 -376 Q 488 -379 497 -379 L 497 -379 Q 517 -379 522 -363 L 522 -363 Q 523 -361 524.5 -356 Q 526 -351 526 -348 L 526 -348 Q 528 -342 528 -337.5 Q 528 -333 524 -321 L 524 -321 Q 518 -305 518 -289 L 518 -289 Q 516 -269 517 -246 Q 518 -223 519 -217 L 519 -217 Q 520 -214 520.5 -209 Q 521 -204 521 -201 L 521 -201 Q 521 -193 523 -177 Q 525 -161 528 -150 L 528 -150 Q 529 -145 535 -130 Q 541 -115 547 -101 Q 553 -87 554 -85 L 554 -85 Q 555 -83 557 -76 L 557 -76 Q 557 -70 564 -61 L 564 -61 Q 571 -52 576.5 -32.5 Q 582 -13 580 -8 L 580 -8 Q 578 -3 569 -2 L 569 -2 Q 562 -2 558 2 L 558 2 Q 553 9 538 0 Z
M 857 -373 L 857 -373 Q 853 -375 849 -385 L 849 -385 Q 845 -393 843 -393 L 843 -393 Q 842 -393 832 -405 L 832 -405 Q 828 -410 822.5 -416.5 Q 817 -423 813 -427 L 813 -427 Q 809 -432 802.5 -439.5 Q 796 -447 791 -452 L 791 -452 Q 784 -462 780 -465 Q 776 -468 770 -470 L 770 -470 Q 761 -471 757 -479 L 757 -479 Q 749 -491 736 -485 L 736 -485 Q 725 -481 723 -481 L 723 -481 Q 719 -481 701.5 -475 Q 684 -469 681 -468 L 681 -468 Q 679 -466 672 -460.5 Q 665 -455 657 -447 L 657 -447 Q 650 -439 641.5 -432 Q 633 -425 628 -423 L 628 -423 Q 617 -415 613 -408 L 613 -408 Q 609 -402 601 -397 Q 593 -392 588 -392 L 588 -392 Q 580 -392 570.5 -403 Q 561 -414 561 -424 L 561 -424 Q 561 -439 553.5 -441 Q 546 -443 543 -428 L 543 -428 Q 540 -418 531 -417 Q 522 -416 516 -426 L 516 -426 Q 512 -431 511.5 -435.5 Q 511 -440 512 -458 L 512 -458 Q 512 -469 512.5 -477.5 Q 513 -486 513 -487 L 513 -487 Q 516 -489 516 -502 L 516 -502 Q 517 -507 517.5 -518.5 Q 518 -530 519 -541 L 519 -541 Q 520 -560 520 -566 Q 520 -572 517 -578 L 517 -578 Q 513 -585 513 -596 L 513 -596 Q 513 -604 508 -612 L 508 -612 Q 500 -624 505.5 -633.5 Q 511 -643 525 -644 L 525 -644 Q 555 -648 569 -621 L 569 -621 Q 573 -613 574 -607 Q 575 -601 576 -586 L 576 -586 Q 577 -572 577.5 -564.5 Q 578 -557 577.5 -548 Q 577 -539 576 -521 L 576 -521 Q 575 -505 573.5 -497 Q 572 -489 570 -487 L 570 -487 Q 569 -483 566 -471.5 Q 563 -460 563 -453 L 563 -453 Q 563 -450 568 -450 L 568 -450 Q 571 -450 582 -456 Q 593 -462 604 -469.5 Q 615 -477 618 -481 L 618 -481 Q 619 -483 625 -488 Q 631 -493 637 -497 L 637 -497 Q 644 -503 649.5 -507 Q 655 -511 656 -513 L 656 -513 Q 658 -514 661 -516 Q 664 -518 668 -520 L 668 -520 Q 676 -523 681.5 -530.5 Q 687 -538 687 -545 L 687 -545 Q 687 -547 687.5 -556 Q 688 -565 690 -574 L 690 -574 Q 693 -589 693 -595 Q 693 -601 691 -608 L 691 -608 Q 690 -618 691 -634 L 691 -634 Q 694 -648 691 -672 L 691 -672 Q 690 -680 689 -691 Q 688 -702 688 -708 L 688 -708 Q 687 -720 685.5 -723 Q 684 -726 677 -731 L 677 -731 Q 669 -739 669 -744 L 669 -744 Q 669 -749 672.5 -752.5 Q 676 -756 690 -763 L 690 -763 Q 705 -771 714 -771 Q 723 -771 734 -765 L 734 -765 Q 744 -760 748 -755 Q 752 -750 752.5 -729 Q 753 -708 753 -655 L 753 -655 Q 753 -617 753.5 -589 Q 754 -561 754 -559 L 754 -559 Q 754 -555 761 -552 L 761 -552 Q 771 -547 778 -540 L 778 -540 Q 787 -533 791 -533 L 791 -533 Q 795 -533 806 -521 Q 817 -509 819 -503 L 819 -503 Q 821 -497 828 -490 L 828 -490 Q 832 -485 832 -479 L 832 -479 Q 832 -463 841 -461 L 841 -461 Q 842 -461 845.5 -461 Q 849 -461 851 -461 L 851 -461 Q 856 -461 859.5 -459.5 Q 863 -458 873 -449 L 873 -449 Q 898 -425 896 -401 L 896 -401 Q 896 -392 887 -388 L 887 -388 Q 880 -385 873 -378 L 873 -378 Q 864 -369 857 -373 Z
M 328 -398 L 328 -398 Q 325 -405 324 -410 Q 323 -415 326 -437 L 326 -437 Q 329 -468 329.5 -496.5 Q 330 -525 328 -538 L 328 -538 Q 326 -551 323.5 -556 Q 321 -561 314 -567 L 314 -567 Q 295 -584 295 -609 L 295 -609 Q 295 -627 313 -637 L 313 -637 Q 321 -643 327.5 -642 Q 334 -641 346 -634 L 346 -634 Q 358 -626 366 -612 L 366 -612 Q 369 -607 373.5 -600 Q 378 -593 381 -589 L 381 -589 Q 386 -581 387.5 -576 Q 389 -571 390 -555 L 390 -555 Q 391 -546 392.5 -536.5 Q 394 -527 395 -523 L 395 -523 Q 399 -503 395 -481 L 395 -481 Q 392 -471 390 -457 L 390 -457 Q 388 -441 377 -420 L 377 -420 Q 373 -412 369 -404.5 Q 365 -397 364 -396 L 364 -396 Q 355 -389 339 -389 L 339 -389 Q 333 -389 328 -398 Z
"""

// MARK: - 绘制（设计坐标 1024×1024，y 轴向上）

func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255
    let g = CGFloat((hex >> 8) & 0xFF) / 255
    let b = CGFloat(hex & 0xFF) / 255
    return CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, alpha])!
}

let canvas: CGFloat = 1024
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

// 调色板：与 tShot 图标同族（深板岩底 + 暖橙 + 纯白）
let slateTop = rgb(0x444953)
let slateMid = rgb(0x1F2229)
let slateBottom = rgb(0x15171C)
let accentOrange = rgb(0xFF5A3C)
let symbolWhite = rgb(0xFFFFFF)

/// 整块底板：从顶到底的板岩渐变 + 顶部柔光 + 底部压暗。
/// 也用来「挖空」白色球体上的经纬线——同一套渐变重画一遍，挖出来的地方和底下的背景严丝合缝。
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

// 小篆「汀」字形：主体，放在图标左中（水平居中偏左，让右侧给爪 + 球）
let glyphCenter = CGPoint(x: 342, y: 512)
let glyphHeight: CGFloat = 640

/// 解析内嵌字形轮廓，按子路径分类成「水」（暖橙）与「丁」（纯白），并映射进图标坐标。
/// 分类依据：字形里 x 越界到右侧（最大 x ≥ 650）的两个子路径是「丁」的横、竖，其余 4 个是「水」。
func makeGlyphPaths() -> (water: CGPath, ding: CGPath) {
    let scale = glyphHeight / CGFloat(glyphBoxY1 - glyphBoxY0)
    let cx = CGFloat(glyphBoxX0 + glyphBoxX1) / 2
    let cy = CGFloat(glyphBoxY0 + glyphBoxY1) / 2
    func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        // 字库 y 轴向下，CoreGraphics y 轴向上
        CGPoint(x: glyphCenter.x + (x - cx) * scale, y: glyphCenter.y - (y - cy) * scale)
    }

    let water = CGMutablePath()
    let ding = CGMutablePath()
    // 先按 "M" 把整段数据切成一条条子路径
    let subpaths = glyphData.components(separatedBy: "M ").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    for raw in subpaths {
        let tokens = ("M " + raw).split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
        var i = 0
        func nextNumber() -> CGFloat {
            defer { i += 1 }
            return i < tokens.count ? (CGFloat(Double(tokens[i]) ?? 0)) : 0
        }
        let path = CGMutablePath()
        var maxX: CGFloat = -.greatestFiniteMagnitude
        while i < tokens.count {
            switch tokens[i] {
            case "M":
                i += 1
                let gx = nextNumber(), gy = nextNumber()
                maxX = max(maxX, gx)
                path.move(to: map(gx, gy))
            case "L":
                i += 1
                let gx = nextNumber(), gy = nextNumber()
                maxX = max(maxX, gx)
                path.addLine(to: map(gx, gy))
            case "Q":
                i += 1
                let gcx = nextNumber(), gcy = nextNumber()
                let gx = nextNumber(), gy = nextNumber()
                maxX = max(maxX, gcx, gx)
                path.addQuadCurve(to: map(gx, gy), control: map(gcx, gcy))
            case "C":
                i += 1
                let g1x = nextNumber(), g1y = nextNumber()
                let g2x = nextNumber(), g2y = nextNumber()
                let gx = nextNumber(), gy = nextNumber()
                maxX = max(maxX, g1x, g2x, gx)
                path.addCurve(to: map(gx, gy), control1: map(g1x, g1y), control2: map(g2x, g2y))
            case "Z":
                i += 1
                path.closeSubpath()
            default:
                i += 1
            }
        }
        if maxX >= 650 {
            ding.addPath(path)
        } else {
            water.addPath(path)
        }
    }
    return (water, ding)
}

// 地球：白色实心球，放在字形右侧偏下（与左边竖长的字形形成对角平衡）
let globeCenter = CGPoint(x: 738, y: 418)
let globeRadius: CGFloat = 190
let globeLineWidth: CGFloat = 24

// 抓握地球的手：一只暖橙色的左手从右上角伸下来握住地球——
//   · 手腕从右上方伸进来，连着一块圆角掌心（掌心在球顶上方偏右）；
//   · 三根手指从掌根垂下，贴着球面扣住球的上半部：每根都有明显的指节弯折
//     （掌根 → 指节 → 指尖），外侧两根沿球面轮廓向球心微卷，指尖落在球面中部一线；
//   · 拇指从掌心右下绕出来，沿着球的右沿往下、指尖扣在球的右下前方，和手指对握。
// 手指之间留出 ≥18px 的缝（小尺寸下仍能分出指缝），整只手和球只靠橙/白对比。
struct FingerPose {
    let base: CGPoint      // 掌根（藏在掌心里）
    let knuckle: CGPoint   // 指节
    let tip: CGPoint       // 指尖
}

let handFingerWidth: CGFloat = 58      // 近节（掌根 → 指节）宽度
let handFingerTipWidth: CGFloat = 48   // 远节（指节 → 指尖）宽度，指尖略收细
let handThumbWidth: CGFloat = 66
let handThumbTipWidth: CGFloat = 56
let handWristWidth: CGFloat = 108
let handPalmCenter = CGPoint(x: 800, y: 702)
let handPalmSize = CGSize(width: 236, height: 150)
let handPalmRadius: CGFloat = 75
let handPalmAngle: CGFloat = 12 * CGFloat.pi / 180

let handFingers: [FingerPose] = [
    // 左侧一根：掌根斜往左下，过指节后向右内卷（贴球面），弯折 ~37°
    FingerPose(base: CGPoint(x: 730, y: 646), knuckle: CGPoint(x: 694, y: 578), tip: CGPoint(x: 708, y: 494)),
    // 中间一根：最长，几乎垂直垂下，指节后向左微卷，弯折 ~24°
    FingerPose(base: CGPoint(x: 794, y: 658), knuckle: CGPoint(x: 804, y: 582), tip: CGPoint(x: 776, y: 482)),
    // 右侧一根（食指侧）：斜向右下出掌，过指节后向左下扣回球面，弯折 ~50°
    FingerPose(base: CGPoint(x: 860, y: 676), knuckle: CGPoint(x: 888, y: 602), tip: CGPoint(x: 846, y: 528)),
]
let handThumbBase = CGPoint(x: 880, y: 660)
let handThumbControl = CGPoint(x: 978, y: 505)
let handThumbTip = CGPoint(x: 856, y: 372)
let handWristStart = CGPoint(x: 876, y: 736)
let handWristEnd = CGPoint(x: 962, y: 985)

/// 圆头粗笔画折线（掌根 → 指节 → 指尖），round join 在指节处折出弯角。
func roundStroke(_ points: [CGPoint], width: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: points[0])
    for pt in points.dropFirst() { p.addLine(to: pt) }
    return p.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

/// 圆头粗笔画曲线（拇指：从掌心绕过球沿，一条柔和的弧）。
func curvedStroke(from: CGPoint, control: CGPoint, to: CGPoint, width: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: from)
    p.addQuadCurve(to: to, control: control)
    return p.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}

/// 旋转的圆角块（掌心）。
func roundedBlob(center: CGPoint, size: CGSize, radius: CGFloat, angle: CGFloat) -> CGPath {
    var t = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
    let rect = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: &t)
}

/// 整只手拆成一块块分别填充（重叠处并集，不靠 nonzero 绕向，避免相反方向子路径挖出空洞）：
/// 掌心 + 手腕 + 三根手指 + 拇指。手指分近节 / 远节两段、远节略细，指节处自然鼓出一点。
func handShapes() -> [CGPath] {
    var shapes: [CGPath] = [
        roundedBlob(center: handPalmCenter, size: handPalmSize,
                    radius: handPalmRadius, angle: handPalmAngle),
        roundStroke([handWristStart, handWristEnd], width: handWristWidth),
    ]
    // 拇指：二次曲线在弧顶处切成两段，近段粗、远段略细
    let p0 = handThumbBase, c = handThumbControl, p1 = handThumbTip
    let mid = CGPoint(x: 0.25 * p0.x + 0.5 * c.x + 0.25 * p1.x,
                      y: 0.25 * p0.y + 0.5 * c.y + 0.25 * p1.y)
    let c1 = CGPoint(x: 0.5 * (p0.x + c.x), y: 0.5 * (p0.y + c.y))
    let c2 = CGPoint(x: 0.5 * (c.x + p1.x), y: 0.5 * (c.y + p1.y))
    shapes.append(curvedStroke(from: p0, control: c1, to: mid, width: handThumbWidth))
    shapes.append(curvedStroke(from: mid, control: c2, to: p1, width: handThumbTipWidth))
    for finger in handFingers {
        shapes.append(roundStroke([finger.base, finger.knuckle], width: handFingerWidth))
        shapes.append(roundStroke([finger.knuckle, finger.tip], width: handFingerTipWidth))
    }
    return shapes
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

    // 2) 地球：白色实心球（画在字形下层，不与字形争夺位置）
    ctx.setFillColor(symbolWhite)
    ctx.fillEllipse(in: CGRect(x: globeCenter.x - globeRadius, y: globeCenter.y - globeRadius,
                               width: globeRadius * 2, height: globeRadius * 2))

    // 3) 挖出经纬线（赤道 + 一条竖向经线圈），裁剪限制在球内，球的外轮廓保持完整
    let lines = CGMutablePath()
    lines.move(to: CGPoint(x: globeCenter.x - globeRadius, y: globeCenter.y))
    lines.addLine(to: CGPoint(x: globeCenter.x + globeRadius, y: globeCenter.y))
    let meridianRect = CGRect(x: globeCenter.x - 86, y: globeCenter.y - globeRadius,
                              width: 172, height: globeRadius * 2)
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

    // 4) 抓握地球的手：掌心 + 手腕 + 三指 + 拇指连成一整块暖橙，叠在白色地球上（橙 / 白强对比，不用描边）
    ctx.setFillColor(accentOrange)
    for shape in handShapes() {
        ctx.addPath(shape)
        ctx.fillPath()
    }

    // 5) 小篆「汀」：左「水」暖橙、右「丁」纯白，压在构图上层的左侧主体
    let glyph = makeGlyphPaths()
    ctx.setFillColor(accentOrange)
    ctx.addPath(glyph.water)
    ctx.fillPath()
    ctx.setFillColor(symbolWhite)
    ctx.addPath(glyph.ding)
    ctx.fillPath()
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
