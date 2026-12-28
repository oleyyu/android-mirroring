// Generate the application icon: swift make_icon.swift <output.png>
import AppKit

let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                           isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

func color(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: a)
}
func rounded(_ r: NSRect, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
}

// Background tile
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.3).cgColor)
color(0xE9ECEF).setFill()
rounded(tile, 185).fill()
ctx.restoreGState()
NSGradient(colors: [color(0xFFFFFF), color(0xDDE2E6)])!.draw(in: rounded(tile, 185), angle: -90)

// Phone
let phone = NSRect(x: 352, y: 190, width: 320, height: 644)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -16), blur: 40, color: color(0x102030, 0.4).cgColor)
color(0x14181C).setFill()
rounded(phone, 74).fill()
ctx.restoreGState()

let screen = phone.insetBy(dx: 16, dy: 16)
let clip = rounded(screen, 58)
ctx.saveGState()
clip.addClip()
NSGradient(colors: [color(0x0E5C46), color(0x2FA36B), color(0xC9E59A)])!.draw(in: screen, angle: 62)
// Soft folds, like the connection screen
for (i, alpha) in [0.20, 0.16, 0.14].enumerated() {
    let p = NSBezierPath()
    let y = screen.minY + CGFloat(i) * 190 + 60
    p.move(to: NSPoint(x: screen.minX, y: y))
    p.curve(to: NSPoint(x: screen.maxX, y: y + 230),
            controlPoint1: NSPoint(x: screen.midX + 60, y: y - 10),
            controlPoint2: NSPoint(x: screen.midX - 40, y: y + 210))
    p.line(to: NSPoint(x: screen.maxX, y: screen.minY))
    p.line(to: NSPoint(x: screen.minX, y: screen.minY))
    p.close()
    color(0x063B2E, alpha).setFill()
    p.fill()
}
ctx.restoreGState()
// Camera hole
color(0x14181C).setFill()
NSBezierPath(ovalIn: NSRect(x: phone.midX - 15, y: phone.maxY - 66, width: 30, height: 30)).fill()

try! rep.representation(using: .png, properties: [:])!
    .write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
