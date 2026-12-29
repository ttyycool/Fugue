import AppKit

/// Headless rendering of the application's actual producer. No window or app
/// activation is required; the reference background is opaque #B3B3B3.
@main struct RenderThemeChroma {
    static func main() throws {
        guard CommandLine.arguments.count==2,
              let image=ThemeChromaRaster.image(lightness:ThemePickerColor(rgb:0x0969da).lightness),
              let space=CGColorSpace(name:CGColorSpace.sRGB),
              let context=CGContext(data:nil,width:368,height:368,bitsPerComponent:8,bytesPerRow:368*4,space:space,
                  bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)else{exit(64)}
        context.setFillColor(red:179.0/255,green:179.0/255,blue:179.0/255,alpha:1);context.fill(CGRect(x:0,y:0,width:368,height:368))
        context.interpolationQuality = .low
        context.draw(image,in:CGRect(x:0,y:0,width:368,height:368))
        guard let result=context.makeImage(),let bytes=NSBitmapImageRep(cgImage:result).representation(using:.png,properties:[:])else{exit(1)}
        try bytes.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
    }
}
