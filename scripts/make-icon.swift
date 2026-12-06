// Draws the Backup Manager app icon and writes app/AppIcon.icns.
// Usage: swift scripts/make-icon.swift   (run from the repository root; needs iconutil, part of macOS)
// Design: two stacked drives (primary and copy) on a blue squircle, with a green check badge.
import AppKit

func drawIcon(size s: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    defer { img.unlockFocus() }
    let u = s / 1024                                   // design units on a 1024 grid

    // Background: macOS-style rounded square with a blue gradient and a soft shadow.
    let inset = 100 * u, side = s - 2 * inset
    let bg = NSBezierPath(roundedRect: NSRect(x: inset, y: inset, width: side, height: side), xRadius: 185 * u, yRadius: 185 * u)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow(); shadow.shadowBlurRadius = 28 * u; shadow.shadowOffset = NSSize(width: 0, height: -10 * u)
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35); shadow.set()
    NSColor(calibratedRed: 0.13, green: 0.40, blue: 0.70, alpha: 1).setFill(); bg.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(calibratedRed: 0.27, green: 0.60, blue: 0.92, alpha: 1),
               ending: NSColor(calibratedRed: 0.10, green: 0.33, blue: 0.62, alpha: 1))!.draw(in: bg, angle: -90)

    // One drive: a rounded slab with a lighter top face, a status light and grille lines.
    func drive(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, alpha: CGFloat) {
        let body = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: 34 * u, yRadius: 34 * u)
        NSGraphicsContext.saveGraphicsState()
        let sh = NSShadow(); sh.shadowBlurRadius = 18 * u; sh.shadowOffset = NSSize(width: 0, height: -8 * u)
        sh.shadowColor = NSColor.black.withAlphaComponent(0.30 * alpha); sh.set()
        NSColor(white: 0.96, alpha: alpha).setFill(); body.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(white: 1.0, alpha: alpha), ending: NSColor(white: 0.84, alpha: alpha))!.draw(in: body, angle: -90)
        // status light
        NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.45, alpha: alpha).setFill()
        NSBezierPath(ovalIn: NSRect(x: x + w - 92 * u, y: y + h / 2 - 17 * u, width: 34 * u, height: 34 * u)).fill()
        // grille
        NSColor(white: 0.62, alpha: alpha).setFill()
        for i in 0..<5 {
            NSBezierPath(roundedRect: NSRect(x: x + 60 * u + CGFloat(i) * 44 * u, y: y + h / 2 - 34 * u, width: 18 * u, height: 68 * u),
                         xRadius: 9 * u, yRadius: 9 * u).fill()
        }
    }
    // The copy (behind, slightly transparent), then the primary in front.
    drive(x: 250 * u, y: 520 * u, w: 560 * u, h: 190 * u, alpha: 0.80)
    drive(x: 214 * u, y: 300 * u, w: 560 * u, h: 190 * u, alpha: 1.0)

    // Check badge: green circle with a white tick, bottom right.
    let c = NSRect(x: 676 * u, y: 140 * u, width: 212 * u, height: 212 * u)
    NSGraphicsContext.saveGraphicsState()
    let bs = NSShadow(); bs.shadowBlurRadius = 16 * u; bs.shadowOffset = NSSize(width: 0, height: -6 * u)
    bs.shadowColor = NSColor.black.withAlphaComponent(0.35); bs.set()
    NSColor(calibratedRed: 0.20, green: 0.70, blue: 0.38, alpha: 1).setFill(); NSBezierPath(ovalIn: c).fill()
    NSGraphicsContext.restoreGraphicsState()
    NSColor.white.setStroke()
    let tick = NSBezierPath(); tick.lineWidth = 28 * u; tick.lineCapStyle = .round; tick.lineJoinStyle = .round
    tick.move(to: NSPoint(x: c.minX + 57 * u, y: c.midY + 2 * u))
    tick.line(to: NSPoint(x: c.minX + 96 * u, y: c.midY - 39 * u))
    tick.line(to: NSPoint(x: c.minX + 159 * u, y: c.midY + 44 * u))
    tick.stroke()
    return img
}

func png(_ img: NSImage, pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
        try! png(drawIcon(size: CGFloat(px)), pixels: px).write(to: iconset.appendingPathComponent(name))
    }
}
try! png(drawIcon(size: 1024), pixels: 1024).write(to: URL(fileURLWithPath: "app/AppIcon.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "app/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Wrote app/AppIcon.icns and app/AppIcon.png" : "iconutil failed")
