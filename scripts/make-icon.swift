// Renders the menu-bar input source icon: usage `swift scripts/make-icon.swift <out.tiff>`
// A 22 x 16 pt brand badge: rounded rectangle (radius 3.5 pt) filled #141518 with a 1 pt hairline
// border RGB(120,130,150) at alpha 0.63, so it stays distinct on light, dark blue and black menu
// bars, and the tPO| mark centred inside (about 2.5 pt horizontal / 3.5 pt vertical padding).
// The mark is cropped from the iOS 1024 pt app icon (its non-background bounding box); outside
// the repository a vector tPO| is drawn instead. Representations: 22 x 16 px @1x, 44 x 32 px @2x.
import AppKit

let out = CommandLine.arguments[1]
let logical = NSSize(width: 22, height: 16)
let radius: CGFloat = 3.5
let fill = NSColor(srgbRed: 20 / 255, green: 21 / 255, blue: 24 / 255, alpha: 1)
let border = NSColor(srgbRed: 120 / 255, green: 130 / 255, blue: 150 / 255, alpha: 0.63)
let blue = NSColor(srgbRed: 106 / 255, green: 152 / 255, blue: 255 / 255, alpha: 1)
let white = NSColor(srgbRed: 248 / 255, green: 247 / 255, blue: 243 / 255, alpha: 1)

/// The tPO| mark cropped from the app icon: pixels that differ from the corner (background) colour.
func croppedMark() -> CGImage? {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let src = repo.appendingPathComponent("iOS/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png")
    guard let image = NSImage(contentsOf: src),
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = cg.width, h = cg.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    let bg = Array(pixels[0..<3])
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            let diff = abs(Int(pixels[i]) - Int(bg[0])) + abs(Int(pixels[i + 1]) - Int(bg[1])) + abs(Int(pixels[i + 2]) - Int(bg[2]))
            if diff > 60 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
    }
    guard maxX > minX, maxY > minY else { return nil }
    // Rows in `pixels` run top-down, matching CGImage.cropping coordinates.
    return cg.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
}

/// Vector fallback: blue t, white PO, blue caret bar.
func drawVectorMark(in box: NSRect) {
    let font = NSFont.systemFont(ofSize: box.height * 1.25, weight: .heavy)
    let text = NSMutableAttributedString(string: "t", attributes: [.font: font.withSize(font.pointSize * 0.78), .foregroundColor: blue])
    text.append(NSAttributedString(string: "PO", attributes: [.font: font, .foregroundColor: white]))
    let size = text.size()
    let bar = max(1, box.height * 0.14)
    let total = size.width + bar * 2.2
    let scale = min(1, box.width / total)
    NSGraphicsContext.saveGraphicsState()
    let transform = NSAffineTransform()
    transform.translateX(by: box.midX - total * scale / 2, yBy: box.midY - size.height * scale / 2)
    transform.scale(by: scale)
    transform.concat()
    text.draw(at: .zero)
    blue.setFill()
    NSBezierPath(roundedRect: NSRect(x: size.width + bar * 1.2, y: size.height * 0.12, width: bar, height: size.height * 0.8),
                 xRadius: bar / 2, yRadius: bar / 2).fill()
    NSGraphicsContext.restoreGraphicsState()
}

let mark = croppedMark()
let reps = [1, 2].map { scale -> NSBitmapImageRep in
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(logical.width) * scale,
                               pixelsHigh: Int(logical.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = logical
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    // Inset by half the hairline so the 1 pt border is fully inside the canvas.
    let badge = NSRect(origin: .zero, size: logical).insetBy(dx: 0.5, dy: 0.5)
    let shape = NSBezierPath(roundedRect: badge, xRadius: radius, yRadius: radius)
    fill.setFill()
    shape.fill()
    border.setStroke()
    shape.lineWidth = 1
    shape.stroke()
    let box = NSRect(origin: .zero, size: logical).insetBy(dx: 2.5, dy: 3.5)
    if let mark {
        let aspect = CGFloat(mark.width) / CGFloat(mark.height)
        var target = box
        if aspect > box.width / box.height {
            target.size.height = box.width / aspect
        } else {
            target.size.width = box.height * aspect
        }
        target.origin = NSPoint(x: box.midX - target.width / 2, y: box.midY - target.height / 2)
        NSGraphicsContext.current?.cgContext.interpolationQuality = .high
        NSGraphicsContext.current?.cgContext.draw(mark, in: target)
    } else {
        drawVectorMark(in: box)
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep
}
let data = NSBitmapImageRep.tiffRepresentationOfImageReps(in: reps, using: .lzw, factor: 0)!
try! data.write(to: URL(fileURLWithPath: out))
