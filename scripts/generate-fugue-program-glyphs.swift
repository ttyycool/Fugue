// Builds the program glyphs Fugue adds beyond Build 1853's catalog (`fugue-catalog.json`).
// Usage: swift scripts/generate-fugue-program-glyphs.swift [output directory]
//
// Trae: the TRAE mark (frame with two diamonds) from the brand's 24-unit SVG, whose path data
// is reproduced below, filled even-odd and cropped to its bounds. Its tile uses the brand green.
import CoreGraphics
import Foundation

/// Parses the absolute/relative M, H, V, L, Z (and lower-case) commands the TRAE path uses.
func path(_ data: String) -> CGPath {
    let path = CGMutablePath()
    let scanner = Scanner(string: data)
    scanner.charactersToBeSkipped = CharacterSet(charactersIn: " ,")
    var point = CGPoint.zero, start = CGPoint.zero, command: Character = "M"
    func number() -> CGFloat? { scanner.scanDouble().map { CGFloat($0) } }
    while !scanner.isAtEnd {
        if let letter = scanner.scanCharacter(), letter.isLetter { command = letter } else { scanner.currentIndex = scanner.string.index(before: scanner.currentIndex) }
        let relative = command.isLowercase
        switch command.lowercased() {
        case "m":
            guard let x = number(), let y = number() else { break }
            point = relative ? CGPoint(x: point.x + x, y: point.y + y) : CGPoint(x: x, y: y)
            start = point; path.move(to: point); command = relative ? "l" : "L"
        case "l":
            guard let x = number(), let y = number() else { break }
            point = relative ? CGPoint(x: point.x + x, y: point.y + y) : CGPoint(x: x, y: y); path.addLine(to: point)
        case "h":
            guard let x = number() else { break }
            point.x = relative ? point.x + x : x; path.addLine(to: point)
        case "v":
            guard let y = number() else { break }
            point.y = relative ? point.y + y : y; path.addLine(to: point)
        case "z":
            path.closeSubpath(); point = start
        default: fatalError("unsupported command \(command)")
        }
    }
    return path
}

let trae = "M24 20.541H3.428v-3.426H0V3.4h24V20.54zM3.428 17.115h17.144V6.827H3.428v10.288zm8.573-5.196l-2.425 2.424-2.424-2.424 2.424-2.424 2.425 2.424zm6.857-.001l-2.424 2.423-2.425-2.423 2.425-2.425 2.424 2.425z"

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "shared/resources/ProgramGlyphs")
let shape = path(trae)
let bounds = shape.boundingBoxOfPath
let scale: CGFloat = 20
var media = CGRect(x: 0, y: 0, width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
let url = output.appendingPathComponent("trae.pdf") as CFURL
guard let context = CGContext(url, mediaBox: &media, [kCGPDFContextCreator: "Fugue generate-fugue-program-glyphs"] as CFDictionary) else { fatalError("cannot write \(url)") }
context.beginPDFPage(nil)
// SVG's y axis points down; PDF's points up.
context.translateBy(x: 0, y: media.height)
context.scaleBy(x: media.width / bounds.width, y: -media.height / bounds.height)
context.translateBy(x: -bounds.minX, y: -bounds.minY)
context.addPath(shape)
context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
context.fillPath(using: .evenOdd)
context.endPDFPage()
context.closePDF()
print("Wrote \(output.appendingPathComponent("trae.pdf").path) \(Int(media.width))x\(Int(media.height))")
