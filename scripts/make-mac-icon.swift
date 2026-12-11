// Spec 050 Behavior 6: the macOS app icon base image. Places the full-bleed iOS 1024 pt artwork in
// a macOS rounded square (824 x 824, corner radius 185) centred on a transparent 1024 x 1024 canvas,
// with a soft drop shadow, so the icon sits on the same grid as the system apps.
//   swift scripts/make-mac-icon.swift <in.png> <out.png>
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let art = NSImage(contentsOfFile: args[1]) else {
    FileHandle.standardError.write("usage: make-mac-icon.swift <in.png> <out.png>\n".data(using: .utf8)!)
    exit(2)
}
let canvas: CGFloat = 1024, side: CGFloat = 824, radius: CGFloat = 185
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas), pixelsHigh: Int(canvas),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: canvas, height: canvas)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high
NSColor.clear.set()
NSRect(x: 0, y: 0, width: canvas, height: canvas).fill()
// Body sits slightly above centre so the shadow below stays inside the canvas.
let body = NSRect(x: (canvas - side) / 2, y: (canvas - side) / 2 + 6, width: side, height: side)
let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
shadow.shadowBlurRadius = 20
shadow.shadowOffset = NSSize(width: 0, height: -10)
shadow.set()
NSColor.white.setFill()
shape.fill()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
shape.addClip()
art.draw(in: body, from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
