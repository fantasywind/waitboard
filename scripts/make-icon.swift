// Renders Resources/AppIcon.icns: the menu bar's 4 x 3 dot grid (running solid, queued faint, free slot fainter), one colour, on a dark tile.
// Usage: swift scripts/make-icon.swift <output.icns> [preview.png]
import AppKit

/// 0 = running (solid), 1 = queued (faint), 2 = free slot (fainter); row-major, 4 columns x 3 rows.
let cells = [0, 0, 1, 2,
             0, 1, 2, 2,
             1, 2, 2, 2]
let alphas: [CGFloat] = [1, 0.42, 0.16]

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 1024
    let tile = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let path = NSBezierPath(roundedRect: tile, xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.18, blue: 0.23, alpha: 1), NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1)])!
        .draw(in: path, angle: -90)
    let dot = 112 * s, gap = 52 * s
    let x0 = tile.midX - (4 * dot + 3 * gap) / 2, y0 = tile.midY - (3 * dot + 2 * gap) / 2
    for (i, kind) in cells.enumerated() {
        let col = CGFloat(i % 4), row = CGFloat(2 - i / 4)
        NSColor(white: 1, alpha: alphas[kind]).setFill()
        NSBezierPath(ovalIn: NSRect(x: x0 + col * (dot + gap), y: y0 + row * (dot + gap), width: dot, height: dot)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let args = Array(CommandLine.arguments.dropFirst())
let out = args.first ?? "AppIcon.icns"
if args.count > 1 { try render(1024).write(to: URL(fileURLWithPath: args[1])) }
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(getpid()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out]
try p.run(); p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
exit(p.terminationStatus)
