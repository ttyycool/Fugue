#!/usr/bin/env swift
// Render Fugue's DMG installer background — a 720x480 pt @2x (1440x960 @ 144 DPI)
// light-mode editorial paper canvas pairing `apps/macos/Resources/dmg/background-art.jpg`
// (cold-press cotton paper + opposing-corner vellum ribbons in Fugue's Bright
// palette: Indigo #343A78, Teal #00A59B, Marigold #EAA024) with crisp Retina
// vector chrome:
//   - Top centered "Fugue" wordmark + "Terminal & Agent Workspace" subtitle
//   - Center three-voice graduated chevrons (`> > >`) in Indigo -> Teal -> Marigold
//   - Right rounded dashed drop-zone frame around the Applications target
//   - Single calm editorial footer line ("Drag Fugue into Applications")
//   - Native dark Finder icon labels read cleanly on the bright paper (no pills)
//
// Coordinates match `scripts/make-dmg-dsstore.py`:
//   - Window size: 720x480 pt
//   - Fugue.app icon center:    (185, 244) in Finder coords; (150, 244) with --with-deck
//   - Fugue Agents.app (launcher): (310, 244) with --with-deck, framed with Fugue.app as one pair
//   - Applications icon center: (535, 244) in Finder coords; (560, 244) with --with-deck
//
// Usage: swift scripts/dmg-background.swift <out.jpg> [--with-deck]
import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    FileHandle.standardError.write("usage: \(CommandLine.arguments[0]) <out.jpg>\n".data(using: .utf8)!)
    exit(2)
}
let outPath = CommandLine.arguments[1]
let withDeck = CommandLine.arguments.dropFirst(2).contains("--with-deck")
let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let artURL = repoRoot.appendingPathComponent("apps/macos/Resources/dmg/background-art.jpg")

let width = 720
let height = 480
let outputScale = 2
let pixelWidth = width * outputScale
let pixelHeight = height * outputScale
let bytesPerRow = pixelWidth * 4
let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
let bmpInfo = CGImageAlphaInfo.premultipliedLast.rawValue
guard let ctx = CGContext(
    data: nil,
    width: pixelWidth, height: pixelHeight,
    bitsPerComponent: 8, bytesPerRow: bytesPerRow,
    space: cs, bitmapInfo: bmpInfo)
else { fputs("CGContext init failed\n", stderr); exit(1) }

ctx.interpolationQuality = .high
ctx.scaleBy(x: CGFloat(outputScale), y: CGFloat(outputScale))

let fullRect = CGRect(x: 0, y: 0, width: width, height: height)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a]) ?? CGColor(red: r, green: g, blue: b, alpha: a)
}

func hex(_ value: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return color(r, g, b, alpha)
}

func nsHex(_ value: UInt32, alpha: CGFloat = 1.0) -> NSColor {
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
}

// 1. Base warm alabaster cotton paper + apps/macos/Resources/dmg/background-art.jpg.
ctx.setFillColor(hex(0xF5F2F6))
ctx.fill(fullRect)

var drewArtwork = false
if FileManager.default.fileExists(atPath: artURL.path),
   let src = CGImageSourceCreateWithURL(artURL as CFURL, nil),
   let art = CGImageSourceCreateImageAtIndex(src, 0, nil) {
    let sw = CGFloat(art.width)
    let sh = CGFloat(art.height)
    let scale = max(CGFloat(width) / sw, CGFloat(height) / sh)
    let dw = sw * scale
    let dh = sh * scale
    let drawRect = CGRect(x: (CGFloat(width) - dw) / 2, y: (CGFloat(height) - dh) / 2, width: dw, height: dh)
    ctx.draw(art, in: drawRect)
    drewArtwork = true
}

if drewArtwork {
    // Subtle warm-ivory center lift harmonizing the paper field with Bright.png (#EFE9E9)
    // while leaving the corner vellum ribbons crisp and vibrant.
    let warmLiftColors = [
        hex(0xFBF8F5, alpha: 0.16),
        hex(0xFBF8F5, alpha: 0.08),
        hex(0xFBF8F5, alpha: 0.00),
    ]
    if let grad = CGGradient(colorsSpace: cs, colors: warmLiftColors as CFArray, locations: [0, 0.55, 1]) {
        let center = CGPoint(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        ctx.drawRadialGradient(
            grad,
            startCenter: center, startRadius: 0,
            endCenter: center, endRadius: 340,
            options: [])
    }
} else {
    // Procedural warm-paper fallback if background-art.jpg is absent.
    let glows: [(CGPoint, CGFloat, UInt32, CGFloat)] = [
        (CGPoint(x: 640, y: 420), 260, 0x343A78, 0.12),
        (CGPoint(x: 590, y: 390), 220, 0x00A59B, 0.10),
        (CGPoint(x: 90, y: 65), 240, 0xEAA024, 0.12),
    ]
    for (c, r, rgb, a) in glows {
        if let g = CGGradient(colorsSpace: cs, colors: [hex(rgb, alpha: a), hex(rgb, alpha: 0)] as CFArray, locations: [0, 1]) {
            ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
        }
    }
}

func drawText(_ s: String,
              centerX: CGFloat, baselineY: CGFloat,
              size: CGFloat, weight: NSFont.Weight,
              color: NSColor, tracking: CGFloat = 0) {
    let font = NSFont.systemFont(ofSize: size, weight: weight)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: color,
        .kern: tracking,
    ]
    let attr = NSAttributedString(string: s, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attr)
    var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
    let w = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
    ctx.textPosition = CGPoint(x: centerX - w / 2, y: baselineY)
    CTLineDraw(line, ctx)
}

// 2. Top brand lockup: crisp architectural wordmark + quiet subtitle.
drawText("Fugue",
         centerX: CGFloat(width) / 2,
         baselineY: CGFloat(height) - 74,
         size: 26,
         weight: .semibold,
         color: nsHex(0x17191E, alpha: 0.94),
         tracking: -0.5)

drawText("Terminal & Agent Workspace",
         centerX: CGFloat(width) / 2,
         baselineY: CGFloat(height) - 96,
         size: 11.5,
         weight: .regular,
         color: nsHex(0x63656E, alpha: 0.88),
         tracking: 0.35)

// Icon geometry in CG coordinates (Finder y=244 -> CG y = 480 - 244 = 236).
let leftIconX: CGFloat = withDeck ? 150 : 185
let deckIconX: CGFloat = 310
let rightIconX: CGFloat = withDeck ? 560 : 535
let iconCGY = CGFloat(height - 244)

// 3a. With Fugue Agents: one quiet frame around Fugue and Fugue Agents, so the pair reads as one
//     install (Fugue Agents lives inside Fugue.app; its icon here only opens it).
if withDeck {
    let boxRect = CGRect(x: leftIconX - 74, y: CGFloat(height - 238) - 66,
                         width: deckIconX - leftIconX + 148, height: 132)
    let boxPath = CGPath(roundedRect: boxRect, cornerWidth: 26, cornerHeight: 26, transform: nil)
    ctx.saveGState()
    ctx.addPath(boxPath)
    ctx.setFillColor(hex(0xFFFFFF, alpha: 0.20))
    ctx.fillPath()
    ctx.addPath(boxPath)
    ctx.setStrokeColor(hex(0x343A78, alpha: 0.12))
    ctx.setLineWidth(1)
    ctx.strokePath()
    ctx.restoreGState()
}

// 3. Right drop-zone target: architectural rounded-squircle dashed outline around Applications.
//    Slightly tighter vertically (144x132 centered at Finder y=238 -> bottom edge y=304) so Finder's
//    native "Applications" label (~y=316..328) has generous breathing room beneath the dashed border.
do {
    let boxW: CGFloat = 144
    let boxH: CGFloat = 132
    let boxCGY = CGFloat(height - 238)
    let boxRect = CGRect(
        x: rightIconX - boxW / 2,
        y: boxCGY - boxH / 2,
        width: boxW,
        height: boxH
    )
    let boxPath = CGPath(roundedRect: boxRect, cornerWidth: 26, cornerHeight: 26, transform: nil)

    ctx.saveGState()
    ctx.addPath(boxPath)
    ctx.setFillColor(hex(0xFFFFFF, alpha: 0.24))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(boxPath)
    ctx.setStrokeColor(hex(0x343A78, alpha: 0.26))
    ctx.setLineWidth(1.5)
    ctx.setLineCap(.round)
    ctx.setLineDash(phase: 0, lengths: [5.5, 5.5])
    ctx.strokePath()
    ctx.restoreGState()
}

// 4. Center three-voice counterpoint chevrons (`> > >`) in Fugue's Bright palette:
//    Deep Indigo (#343A78) -> Mineral Teal (#00A59B) -> Warm Marigold (#EAA024).
do {
    let centerX = withDeck ? (deckIconX + rightIconX) / 2 : (leftIconX + rightIconX) / 2
    let halfH: CGFloat = 11.5
    let armW: CGFloat = 10.5
    let voices: [(CGFloat, UInt32, CGFloat)] = [
        (centerX - 24, 0x343A78, 0.84), // Deep Indigo (matches Bright.png weight)
        (centerX,      0x00A59B, 0.90), // Mineral Teal
        (centerX + 24, 0xEAA024, 0.98), // Warm Marigold
    ]
    ctx.saveGState()
    ctx.setLineWidth(2.6)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    for (cx, rgb, alpha) in voices {
        ctx.setStrokeColor(hex(rgb, alpha: alpha))
        ctx.move(to: CGPoint(x: cx - armW / 2, y: iconCGY + halfH))
        ctx.addLine(to: CGPoint(x: cx + armW / 2, y: iconCGY))
        ctx.addLine(to: CGPoint(x: cx - armW / 2, y: iconCGY - halfH))
        ctx.strokePath()
    }
    ctx.restoreGState()
}

// 5. Minimal single-line editorial footer (compact width stays well clear of lower-left ribbon).
drawText(withDeck ? "Drag both into Applications" : "Drag Fugue into Applications",
         centerX: CGFloat(width) / 2,
         baselineY: 48,
         size: 13,
         weight: .medium,
         color: nsHex(0x52555F, alpha: 0.90),
         tracking: 0.15)

guard let cg = ctx.makeImage() else { fputs("makeImage failed\n", stderr); exit(1) }
let outURL = URL(fileURLWithPath: outPath)
let dpi = Double(72 * outputScale)
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
    fputs("CGImageDestinationCreateWithURL failed\n", stderr); exit(1)
}
// Quality 0.62 preserves the crisp cotton-paper grain and vector typography at ~100-115 KB.
let props: [CFString: Any] = [
    kCGImageDestinationLossyCompressionQuality: 0.62,
    kCGImagePropertyDPIWidth: dpi,
    kCGImagePropertyDPIHeight: dpi,
]
CGImageDestinationAddImage(dest, cg, props as CFDictionary)
guard CGImageDestinationFinalize(dest) else {
    fputs("JPEG encode failed\n", stderr); exit(1)
}
let sizeKB = ((try? FileManager.default.attributesOfItem(atPath: outPath)[.size] as? Int) ?? 0) / 1024
print("Wrote \(outPath) (\(pixelWidth)x\(pixelHeight) @\(outputScale)x / \(Int(dpi)) DPI, \(sizeKB) KB, art=\(drewArtwork))")
