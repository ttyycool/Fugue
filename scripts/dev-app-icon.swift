// Draws an orange band with a label (scripts/build.sh --dev passes "DEV") across the app icon, so
// Fugue Dev never looks like an installed Fugue in the Dock, the app switcher or Finder.
//
//   dev-app-icon <input.icns> <output.icns> <label>
//
// Uses only macOS 14 / Swift 6.0 APIs. A failure leaves the standard icon in place.
import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: dev-app-icon <input.icns> <output.icns> <label>\n".utf8))
    exit(64)
}
let input = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments[2])
let label = arguments[3]
guard let source = NSImage(contentsOf: input) else {
    FileHandle.standardError.write(Data("cannot read \(input.path)\n".utf8))
    exit(65)
}

let fileManager = FileManager.default
let iconset = output.deletingLastPathComponent().appendingPathComponent("dev-app-icon-\(getpid()).iconset")
try? fileManager.removeItem(at: iconset)
try fileManager.createDirectory(at: iconset, withIntermediateDirectories: true)

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, pixels) in sizes {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)
    else { exit(70) }
    bitmap.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let side = CGFloat(pixels)
    source.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
    // Stay inside the rounded-square artwork, which leaves roughly a 10% margin on every side.
    let band = NSRect(x: side * 0.16, y: side * 0.14, width: side * 0.68, height: side * 0.22)
    NSColor(calibratedRed: 1.0, green: 0.42, blue: 0.0, alpha: 0.97).setFill()
    NSBezierPath(roundedRect: band, xRadius: side * 0.05, yRadius: side * 0.05).fill()
    let text = NSAttributedString(string: label, attributes: [
        .font: NSFont.systemFont(ofSize: side * 0.155, weight: .heavy),
        .foregroundColor: NSColor.white,
    ])
    let size = text.size()
    text.draw(at: NSPoint(x: band.midX - size.width / 2, y: band.midY - size.height / 2))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using: .png, properties: [:]) else { exit(70) }
    try png.write(to: iconset.appendingPathComponent(name + ".png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
try? fileManager.removeItem(at: iconset)  // exit() skips defer blocks
exit(iconutil.terminationStatus)
