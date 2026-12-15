// Renders the DMG installer window background: usage `swift scripts/make-dmg-background.swift <out-dir>`
// Writes background.png (600 x 400 px @1x) and background@2x.png (1200 x 800 px) into <out-dir>.
// A flat neutral grey canvas with one centred arrow between the two icons that
// Packaging/dmg/settings.py places at (160, 190) and (440, 190) (Finder points, top-left origin),
// and one centred install hint line below the icon labels (PingFang TC, drawn with CoreText).
// Finder draws the "Taipo" and "Applications" labels itself. Deterministic output.
import AppKit
import CoreText

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let size = CGSize(width: 600, height: 400)
let iconY: CGFloat = 190  // icon centre, from the top
let background = CGColor(srgbRed: 236 / 255, green: 236 / 255, blue: 238 / 255, alpha: 1)
let arrow = CGColor(srgbRed: 142 / 255, green: 144 / 255, blue: 150 / 255, alpha: 1)
// MB36: close the old settings app first, so Finder can replace /Applications/Taipo.app.
let hint = "更新前請先 ⌘Q 結束 Taipo 設定視窗，再拖入 Applications 覆蓋；打開即自動更新輸入法"
let hintColor = CGColor(srgbRed: 104 / 255, green: 106 / 255, blue: 112 / 255, alpha: 1)
let hintBaseline: CGFloat = 338  // from the top; the icon labels end near y 270
let hintMargin: CGFloat = 40  // minimum left and right margin of the hint line
let hintMaxPointSize: CGFloat = 13
let hintMinPointSize: CGFloat = 10

func render(scale: CGFloat, to url: URL) throws {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    ctx.scaleBy(x: scale, y: scale)
    ctx.setFillColor(background)
    ctx.fill(CGRect(origin: .zero, size: size))

    // Arrow: a shaft from x 262 to 338 with an open chevron head, centred on the icon row.
    let y = size.height - iconY
    ctx.setStrokeColor(arrow)
    ctx.setLineWidth(4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.move(to: CGPoint(x: 262, y: y))
    ctx.addLine(to: CGPoint(x: 336, y: y))
    ctx.strokePath()
    ctx.move(to: CGPoint(x: 322, y: y + 14))
    ctx.addLine(to: CGPoint(x: 338, y: y))
    ctx.addLine(to: CGPoint(x: 322, y: y - 14))
    ctx.strokePath()

    // Hint: one line, centred, PingFang TC (Traditional Chinese glyphs, not the SC fallback).
    // The largest size from 13 pt down to 10 pt that keeps `hintMargin` free on both sides.
    var chosen: (line: CTLine, width: Double)?
    var pointSize = hintMaxPointSize
    while pointSize >= hintMinPointSize {
        guard let font = CTFontCreateWithNameAndOptions("PingFangTC-Regular" as CFString, pointSize, nil, []) as CTFont?,
              (CTFontCopyPostScriptName(font) as String) == "PingFangTC-Regular" else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "PingFang TC is not installed"])
        }
        let attributed = NSAttributedString(string: hint, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): hintColor,
        ])
        let candidate = CTLineCreateWithAttributedString(attributed)
        let candidateWidth = CTLineGetTypographicBounds(candidate, nil, nil, nil)
        if CGFloat(candidateWidth) <= size.width - 2 * hintMargin {
            chosen = (candidate, candidateWidth)
            break
        }
        pointSize -= 0.5
    }
    guard let (line, width) = chosen else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "hint does not fit in \(size.width - 2 * hintMargin) pt"])
    }
    if scale == 1 {
        FileHandle.standardError.write(Data("hint: \(pointSize) pt, \(Int(width.rounded())) of \(Int(size.width)) pt wide\n".utf8))
    }
    ctx.textMatrix = .identity
    ctx.textPosition = CGPoint(x: ((size.width - CGFloat(width)) / 2).rounded(), y: size.height - hintBaseline)
    CTLineDraw(line, ctx)

    guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = size  // 72 dpi @1x, 144 dpi @2x
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: url)
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try render(scale: 1, to: outDir.appendingPathComponent("background.png"))
try render(scale: 2, to: outDir.appendingPathComponent("background@2x.png"))
