import AppKit
import ImageIO
import UniformTypeIdentifiers

// Fills a cropped icon's transparent corners with its own top-edge colour and drops alpha, so the
// system's mask, not leftover corners, shapes the icon.
// Usage: flatten-icon-layer IN.png OUT.(jpg|png) [SIZE]
let args = CommandLine.arguments
guard args.count == 3 || args.count == 4,
      let image = NSImage(contentsOfFile: args[1]),
      let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(2) }
let size = args.count == 4 ? (Int(args[3]) ?? source.width) : source.width
guard size > 0 else { exit(2) }
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let probe = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { exit(3) }
probe.interpolationQuality = .high
probe.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
let pixels = probe.data!.assumingMemoryBound(to: UInt8.self)
let row = probe.bytesPerRow
// Top-centre, ~0.6% in from top edge (CoreGraphics rows run bottom-up).
let inset = max(3, size * 6 / 1024)
let at = (size - 1 - inset) * row + (size / 2) * 4
let alpha = max(1, CGFloat(pixels[at + 3]))
let edge = CGColor(srgbRed: CGFloat(pixels[at]) / alpha, green: CGFloat(pixels[at + 1]) / alpha, blue: CGFloat(pixels[at + 2]) / alpha, alpha: 1)
guard let out = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { exit(4) }
out.interpolationQuality = .high
out.setFillColor(edge); out.fill(CGRect(x: 0, y: 0, width: size, height: size))
out.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
guard let cgImage = out.makeImage() else { exit(5) }
let outURL = URL(fileURLWithPath: args[2])
let isJPEG = ["jpg", "jpeg"].contains(outURL.pathExtension.lowercased())
let uti = (isJPEG ? UTType.jpeg : UTType.png).identifier as CFString
guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, uti, 1, nil) else { exit(6) }
let options: [CFString: Any] = isJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.90] : [:]
CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
guard CGImageDestinationFinalize(dest) else { exit(7) }
