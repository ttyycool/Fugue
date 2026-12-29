import AppKit
import CoreGraphics
import CoreText
import FugueFoundation
import Metal
import os
import QuartzCore
import simd

/// GPU-instanced solid rectangle (backgrounds, selection, search highlights, underlines, cursor).
struct TerminalMetalSolidQuad {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var color: SIMD4<Float>
    /// x = cornerRadiusPx, y = strokeWidthPx (0 => filled),
    /// z = cornerMask (0 => all 4 corners; non-zero bitmask: 1=TL, 2=TR, 4=BL, 8=BR), w reserved
    var params: SIMD4<Float>
}

/// GPU-instanced textured glyph quad sampling either the R8Unorm monochrome mask atlas or BGRA8Unorm color atlas.
struct TerminalMetalGlyphQuad {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvOrigin: SIMD2<Float>
    var uvSize: SIMD2<Float>
    var color: SIMD4<Float>
    var atlasKind: UInt32
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

/// One Kitty graphics image rectangle: `texture` holds premultiplied RGBA8 pixels and the UV
/// rectangle selects the part to draw. `layer` is 0 below cell backgrounds, 1 below text,
/// 2 above text; quads are already in draw order.
struct TerminalMetalImageQuad {
    var texture: MTLTexture
    var layer: UInt8
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvOrigin: SIMD2<Float>
    var uvSize: SIMD2<Float>
    /// Image pixels are sRGB; convert them when the layer is tagged Display P3.
    var displayP3 = false
}

/// Matches `ImageQuad` in the shader source.
private struct TerminalMetalImageShaderQuad {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvOrigin: SIMD2<Float>
    var uvSize: SIMD2<Float>
    var params: SIMD4<Float>
}

private struct TerminalMetalUniforms {
    var viewportSize: SIMD2<Float>
    var _pad: SIMD2<Float> = .zero
}

enum TerminalMetalShaderLibrary {
    static let metalSource = """
#include <metal_stdlib>
using namespace metal;
struct Uniforms { float2 viewportSize; float2 _pad; };
struct SolidQuad { float2 origin; float2 size; float4 color; float4 params; };
struct GlyphQuad { float2 origin; float2 size; float2 uvOrigin; float2 uvSize; float4 color; uint atlasKind; uint _pad0; uint _pad1; uint _pad2; };
struct SolidOut { float4 position [[position]]; float4 color; float2 localPos; float2 quadSize [[flat]]; float4 params [[flat]]; };
struct GlyphOut { float4 position [[position]]; float2 uv; float4 color; uint atlasKind [[flat]]; };
constant float2 kUnitQuad[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };
static inline float2 pixelToNDC(float2 px, float2 vs) {
float2 n = px / max(vs, float2(1.0, 1.0));
return float2(n.x * 2.0 - 1.0, 1.0 - n.y * 2.0);
}
vertex SolidOut terminalSolidVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms &u [[buffer(0)]], const device SolidQuad *qs [[buffer(1)]]) {
SolidQuad q = qs[iid]; float2 unit = kUnitQuad[vid];
return SolidOut{float4(pixelToNDC(q.origin + unit * q.size, u.viewportSize), 0.0, 1.0), q.color, unit * q.size, q.size, q.params};
}
fragment float4 terminalSolidFragment(SolidOut in [[stage_in]]) {
float r0 = in.params.x, s = in.params.y, a = 1.0;
if (r0 > 0.0 || s > 0.0) {
float2 hs = in.quadSize * 0.5;
uint mask = uint(in.params.z + 0.5);
uint qBit = (in.localPos.x >= hs.x ? 2u : 1u) * (in.localPos.y >= hs.y ? 4u : 1u);
float rEff = (mask == 0u || (mask & qBit) != 0u) ? r0 : 0.0;
float r = min(rEff, min(hs.x, hs.y));
float2 d = abs(in.localPos - hs) - (hs - float2(r));
float dist = length(max(d, float2(0.0))) + min(max(d.x, d.y), 0.0) - r;
a = s > 0.0 ? max(0.0, clamp(0.5 - dist, 0.0, 1.0) - clamp(0.5 - (dist + s), 0.0, 1.0)) : clamp(0.5 - dist, 0.0, 1.0);
}
return in.color * a;
}
vertex GlyphOut terminalGlyphVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms &u [[buffer(0)]], const device GlyphQuad *qs [[buffer(1)]]) {
GlyphQuad q = qs[iid]; float2 unit = kUnitQuad[vid];
return GlyphOut{float4(pixelToNDC(q.origin + unit * q.size, u.viewportSize), 0.0, 1.0), q.uvOrigin + unit * q.uvSize, q.color, q.atlasKind};
}
fragment float4 terminalGlyphFragment(GlyphOut in [[stage_in]], texture2d<float> monoAtlas [[texture(0)]], texture2d<float> colorAtlas [[texture(1)]], sampler linearSampler [[sampler(0)]]) {
if (in.atlasKind == 0u) {
float a = in.color.a * monoAtlas.sample(linearSampler, in.uv).r;
return float4(in.color.rgb * a, a);
}
return colorAtlas.sample(linearSampler, in.uv) * in.color.a;
}
struct ImageQuad { float2 origin; float2 size; float2 uvOrigin; float2 uvSize; float4 params; };
struct ImageOut { float4 position [[position]]; float2 uv; float p3 [[flat]]; };
vertex ImageOut terminalImageVertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]], constant ImageQuad &q [[buffer(1)]]) {
float2 unit = kUnitQuad[vid];
return ImageOut{float4(pixelToNDC(q.origin + unit * q.size, u.viewportSize), 0.0, 1.0), q.uvOrigin + unit * q.uvSize, q.params.x};
}
static inline float3 srgbToLinear(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }
static inline float3 linearToSrgb(float3 c) { return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308); }
fragment float4 terminalImageFragment(ImageOut in [[stage_in]], texture2d<float> image [[texture(0)]], sampler imageSampler [[sampler(0)]]) {
float4 c = image.sample(imageSampler, in.uv);
if (in.p3 < 0.5 || c.a <= 0.0) return c;
// sRGB pixels into a Display P3 layer: same transfer curve, different primaries.
float3 l = srgbToLinear(clamp(c.rgb / c.a, 0.0, 1.0));
l = float3(dot(l, float3(0.8224621, 0.1775380, 0.0)), dot(l, float3(0.0331941, 0.9668058, 0.0)), dot(l, float3(0.0170827, 0.0723974, 0.9105199)));
return float4(linearToSrgb(clamp(l, 0.0, 1.0)) * c.a, c.a);
}
"""
}

/// Shared lazy Metal device, command queue, sampler, device-scoped glyph atlas, and compiled render pipelines.
final class TerminalMetalPipelineCache: @unchecked Sendable {
    static let shared = TerminalMetalPipelineCache()

    struct Pipelines {
        let solid: MTLRenderPipelineState
        let glyph: MTLRenderPipelineState
        let image: MTLRenderPipelineState
    }

    private struct State {
        var library: MTLLibrary?
        var pipelinesByFormat: [MTLPixelFormat: Pipelines] = [:]
        var compilingFormats: Set<MTLPixelFormat> = []
        var waiters: [MTLPixelFormat: [@Sendable () -> Void]] = [:]
        var compileFailed = false
        var sharedAtlas: TerminalMetalGlyphAtlas?
    }

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let sampler: MTLSamplerState?
    /// Linear filtering for Kitty images, which are usually drawn scaled.
    let imageSampler: MTLSamplerState?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let compileQueue = DispatchQueue(label: "local.fugue.terminal-metal-compile", qos: .userInitiated)

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        self.commandQueue = device?.makeCommandQueue()
        if let device {
            let desc = MTLSamplerDescriptor()
            desc.minFilter = .nearest
            desc.magFilter = .nearest
            desc.sAddressMode = .clampToEdge
            desc.tAddressMode = .clampToEdge
            self.sampler = device.makeSamplerState(descriptor: desc)
            let imageDesc = MTLSamplerDescriptor()
            imageDesc.minFilter = .linear
            imageDesc.magFilter = .linear
            imageDesc.sAddressMode = .clampToEdge
            imageDesc.tAddressMode = .clampToEdge
            self.imageSampler = device.makeSamplerState(descriptor: imageDesc)
        } else {
            self.sampler = nil
            self.imageSampler = nil
        }
    }

    /// Returns a single device-scoped glyph atlas shared across all panes using this pipeline cache.
    func glyphAtlas() -> TerminalMetalGlyphAtlas? {
        if let existing = state.withLock({ $0.sharedAtlas }) {
            return existing
        }
        guard let device, let created = TerminalMetalGlyphAtlas(device: device) else {
            return nil
        }
        return state.withLock { s in
            if let existing = s.sharedAtlas { return existing }
            s.sharedAtlas = created
            return created
        }
    }

    /// Non-blocking pipeline lookup for live UI frames. Triggers asynchronous off-MainActor
    /// Metal library + pipeline compilation on cache miss and invokes `onReady` on main once compiled.
    func pipelinesIfReady(
        for pixelFormat: MTLPixelFormat,
        onReady: (@Sendable () -> Void)? = nil
    ) -> Pipelines? {
        let (existing, shouldStart): (Pipelines?, Bool) = state.withLock { s in
            if let ready = s.pipelinesByFormat[pixelFormat] { return (ready, false) }
            guard !s.compileFailed, device != nil else { return (nil, false) }
            if let onReady {
                var list = s.waiters[pixelFormat, default: []]
                if list.count < 64 { list.append(onReady) }
                s.waiters[pixelFormat] = list
            }
            if !s.compilingFormats.contains(pixelFormat) {
                s.compilingFormats.insert(pixelFormat)
                return (nil, true)
            }
            return (nil, false)
        }
        if let existing { return existing }
        if shouldStart {
            Self.compileQueue.async { [weak self] in
                guard let self else { return }
                let built = try? self.pipelines(for: pixelFormat)
                let callbacks: [@Sendable () -> Void] = self.state.withLock { s in
                    s.compilingFormats.remove(pixelFormat)
                    if built == nil && s.library == nil {
                        s.compileFailed = true
                    }
                    return s.waiters.removeValue(forKey: pixelFormat) ?? []
                }
                if built != nil, !callbacks.isEmpty {
                    DispatchQueue.main.async {
                        for cb in callbacks { cb() }
                    }
                }
            }
        }
        return nil
    }

    func pipelines(for pixelFormat: MTLPixelFormat) throws -> Pipelines {
        if let existing = state.withLock({ $0.pipelinesByFormat[pixelFormat] }) {
            return existing
        }
        guard let device else {
            throw NSError(domain: "Fugue.TerminalMetal", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Metal device available"])
        }
        let lib: MTLLibrary
        if let cached = state.withLock({ $0.library }) {
            lib = cached
        } else {
            let compiled = try device.makeLibrary(source: TerminalMetalShaderLibrary.metalSource, options: nil)
            lib = state.withLock { s in
                if let existing = s.library { return existing }
                s.library = compiled
                return compiled
            }
        }

        func makePipeline(vertex: String, fragment: String) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: vertex)
            desc.fragmentFunction = lib.makeFunction(name: fragment)
            guard let att = desc.colorAttachments[0] else {
                throw NSError(domain: "Fugue.TerminalMetal", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing Metal color attachment 0"])
            }
            att.pixelFormat = pixelFormat
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        let built = Pipelines(
            solid: try makePipeline(vertex: "terminalSolidVertex", fragment: "terminalSolidFragment"),
            glyph: try makePipeline(vertex: "terminalGlyphVertex", fragment: "terminalGlyphFragment"),
            image: try makePipeline(vertex: "terminalImageVertex", fragment: "terminalImageFragment")
        )
        return state.withLock { s in
            if let existing = s.pipelinesByFormat[pixelFormat] { return existing }
            s.pipelinesByFormat[pixelFormat] = built
            return built
        }
    }
}

/// Shelf-packing GPU glyph atlas holding both R8Unorm monochrome CoreText masks and BGRA8Unorm color glyphs.
/// Mono and color atlases reset independently by swapping in a fresh `MTLTexture` so in-flight GPU frames
/// and the sibling atlas remain uncorrupted. All mutable state is lock-protected via `OSAllocatedUnfairLock`.
final class TerminalMetalGlyphAtlas: @unchecked Sendable {
    struct GlyphKey: Hashable {
        let fontName: String
        let sizeBits: UInt64
        let glyph: CGGlyph
        let scaleBits: UInt64
        let fakeBold: Bool
        let fakeItalic: Bool
        let smoothing: Bool
    }

    struct SpriteKey: Hashable {
        let scalar: UInt32
        let widthPx: Int
        let heightPx: Int
        let strokeBits: UInt64
    }

    struct Entry {
        let uvOrigin: SIMD2<Float>
        let uvSize: SIMD2<Float>
        /// Offset from glyph baseline origin `(penX, baselineY)` in backing pixels.
        let bearingX: Float
        let bearingY: Float
        let pixelWidth: Float
        let pixelHeight: Float
        let isColor: Bool
        let isEmpty: Bool
        let generation: UInt64
    }

    fileprivate struct ShelfPacker {
        let width: Int
        let height: Int
        let padding: Int = 1
        var cursorX: Int = 1
        var cursorY: Int = 1
        var shelfHeight: Int = 0

        mutating func allocate(width w: Int, height h: Int) -> (x: Int, y: Int)? {
            guard w > 0, h > 0, w + padding * 2 <= width, h + padding * 2 <= height else { return nil }
            if cursorX + w + padding > width {
                cursorX = padding
                cursorY += shelfHeight + padding
                shelfHeight = 0
            }
            if cursorY + h + padding > height {
                return nil
            }
            let pos = (cursorX, cursorY)
            cursorX += w + padding
            shelfHeight = max(shelfHeight, h)
            return pos
        }

        mutating func reset() {
            cursorX = padding
            cursorY = padding
            shelfHeight = 0
        }
    }

    fileprivate struct FontTableKey: Hashable {
        let fontPtr: UInt
        let scaleBits: UInt64
        let fakeBold: Bool
        let fakeItalic: Bool
        let smoothing: Bool
    }

    fileprivate final class FontGlyphTable {
        /// Direct O(1) lookup limit for low glyph IDs (`< 256`: ASCII, Latin, punctuation in monospace fonts).
        /// Lazily allocated so CJK/symbol fallback fonts whose glyphs exceed 255 pay 0 bytes.
        static let fastLimit = 256
        /// Strong reference guarantees `fontPtr` cannot be reused for a different CTFont while cached.
        let font: CTFont
        var fast: [Entry?]? = nil
        var overflow: [CGGlyph: Entry] = [:]

        init(font: CTFont) {
            self.font = font
        }

        @inline(__always)
        func lookup(_ glyph: CGGlyph) -> Entry? {
            let index = Int(glyph)
            if index < Self.fastLimit {
                return fast?[index]
            }
            return overflow[glyph]
        }

        @inline(__always)
        func store(_ entry: Entry, for glyph: CGGlyph) {
            let index = Int(glyph)
            if index < Self.fastLimit {
                if fast == nil {
                    fast = Array(repeating: nil, count: Self.fastLimit)
                }
                fast?[index] = entry
            } else {
                overflow[glyph] = entry
            }
        }
    }

    fileprivate struct State {
        var monoTexture: MTLTexture
        var colorTexture: MTLTexture
        var monoSize: Int
        var colorSize: Int
        var colorTextureAllocated: Bool = false
        var monoPacker: ShelfPacker
        var colorPacker: ShelfPacker
        var monoGlyphEntries: [GlyphKey: Entry] = [:]
        var colorGlyphEntries: [GlyphKey: Entry] = [:]
        var emptyGlyphEntries: [GlyphKey: Entry] = [:]
        var fontTables: [FontTableKey: FontGlyphTable] = [:]
        var lastFontKey: FontTableKey?
        var lastFontTable: FontGlyphTable?
        var spriteEntries: [SpriteKey: Entry] = [:]
        var scratchMono: [UInt8] = []
        var scratchColor: [UInt8] = []
        var monoGeneration: UInt64 = 0
        var colorGeneration: UInt64 = 0
        var cacheHits: Int = 0
        var cacheMisses: Int = 0
        var monoResetCount: Int = 0
        var colorResetCount: Int = 0
    }

    private let device: MTLDevice
    let monoMaxSize: Int
    let colorMaxSize: Int
    private let initialMonoSize: Int
    private let initialColorSize: Int
    private let graySpace = CGColorSpaceCreateDeviceGray()
    private let rgbSpace = CGColorSpaceCreateDeviceRGB()
    private let state: OSAllocatedUnfairLock<State>

    var monoTexture: MTLTexture { state.withLock { $0.monoTexture } }
    var colorTexture: MTLTexture { state.withLock { $0.colorTexture } }
    var isColorAtlasAllocatedForTesting: Bool { state.withLock { $0.colorTextureAllocated } }
    var fontFastTableCountForTesting: Int { state.withLock { $0.fontTables.values.reduce(0) { $0 + ($1.fast != nil ? 1 : 0) } } }
    var monoGeneration: UInt64 { state.withLock { $0.monoGeneration } }
    var colorGeneration: UInt64 { state.withLock { $0.colorGeneration } }
    var cacheHits: Int { state.withLock { $0.cacheHits } }
    var cacheMisses: Int { state.withLock { $0.cacheMisses } }
    var monoResetCount: Int { state.withLock { $0.monoResetCount } }
    var colorResetCount: Int { state.withLock { $0.colorResetCount } }

    var cachedGlyphCount: Int { state.withLock { $0.monoGlyphEntries.count + $0.colorGlyphEntries.count + $0.spriteEntries.count } }

    func currentTextures() -> (mono: MTLTexture, color: MTLTexture) {
        state.withLock { ($0.monoTexture, $0.colorTexture) }
    }

    private static func makeTexture(device: MTLDevice, pixelFormat: MTLPixelFormat, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    init?(
        device: MTLDevice,
        monoSize: Int = 2048,
        colorSize: Int = 1024,
        initialMonoSize: Int? = nil,
        initialColorSize: Int? = nil
    ) {
        self.device = device
        self.monoMaxSize = monoSize
        self.colorMaxSize = colorSize
        let startMono = max(16, min(monoSize, initialMonoSize ?? 1024))
        let startColor = max(16, min(colorSize, initialColorSize ?? 256))
        self.initialMonoSize = startMono
        self.initialColorSize = startColor

        // Mono atlas starts at 1024x1024 (1 MB) and grows to monoSize (2048x2048 = 4 MB) only if full;
        // color atlas starts as a 1x1 placeholder (4 B) and grows progressively 256 -> 512 -> 1024
        // on demand, saving ~7 MB GPU memory in typical sessions.
        guard let mono = Self.makeTexture(device: device, pixelFormat: .r8Unorm, width: startMono, height: startMono),
              let colorPlaceholder = Self.makeTexture(device: device, pixelFormat: .bgra8Unorm, width: 1, height: 1) else {
            return nil
        }
        self.state = OSAllocatedUnfairLock(initialState: State(
            monoTexture: mono,
            colorTexture: colorPlaceholder,
            monoSize: startMono,
            colorSize: startColor,
            colorTextureAllocated: false,
            monoPacker: ShelfPacker(width: startMono, height: startMono),
            colorPacker: ShelfPacker(width: startColor, height: startColor)
        ))
    }

    func recordCacheHits(_ count: Int) {
        guard count > 0 else { return }
        state.withLock { $0.cacheHits += count }
    }

    private func resetMonoLocked(_ s: inout State, allowGrow: Bool = false, resetToInitial: Bool = false) {
        if resetToInitial {
            s.monoSize = initialMonoSize
        } else if allowGrow && s.monoSize < monoMaxSize {
            s.monoSize = min(monoMaxSize, s.monoSize * 2)
        }
        if let replacement = Self.makeTexture(device: device, pixelFormat: .r8Unorm, width: s.monoSize, height: s.monoSize) {
            s.monoTexture = replacement
        }
        s.monoGlyphEntries.removeAll(keepingCapacity: true)
        s.spriteEntries.removeAll(keepingCapacity: true)
        s.monoPacker = ShelfPacker(width: s.monoSize, height: s.monoSize)
        s.monoGeneration &+= 1
        s.monoResetCount += 1
    }

    private func resetColorLocked(_ s: inout State, releaseToPlaceholder: Bool = false, allowGrow: Bool = false) {
        let targetDim: Int
        if releaseToPlaceholder {
            s.colorSize = initialColorSize
            targetDim = 1
        } else if !s.colorTextureAllocated {
            targetDim = 1
        } else {
            if allowGrow && s.colorSize < colorMaxSize {
                s.colorSize = min(colorMaxSize, s.colorSize * 2)
            }
            targetDim = s.colorSize
        }
        if let replacement = Self.makeTexture(device: device, pixelFormat: .bgra8Unorm, width: targetDim, height: targetDim) {
            s.colorTexture = replacement
            s.colorTextureAllocated = (!releaseToPlaceholder && targetDim > 1)
        }
        s.colorGlyphEntries.removeAll(keepingCapacity: true)
        s.colorPacker = ShelfPacker(width: s.colorSize, height: s.colorSize)
        s.colorGeneration &+= 1
        s.colorResetCount += 1
    }

    private func ensureColorTextureLocked(_ s: inout State) -> Bool {
        if s.colorTextureAllocated { return true }
        guard let full = Self.makeTexture(device: device, pixelFormat: .bgra8Unorm, width: s.colorSize, height: s.colorSize) else {
            return false
        }
        s.colorTexture = full
        s.colorTextureAllocated = true
        s.colorPacker = ShelfPacker(width: s.colorSize, height: s.colorSize)
        return true
    }

    /// Resets ONLY the color atlas by swapping to a fresh texture so in-flight GPU reads
    /// and the monochrome atlas remain completely intact.
    func resetColor() {
        state.withLock { resetColorLocked(&$0) }
    }

    func reset() {
        state.withLock { s in
            resetMonoLocked(&s, resetToInitial: true)
            resetColorLocked(&s, releaseToPlaceholder: true)
            s.emptyGlyphEntries.removeAll(keepingCapacity: false)
            s.fontTables.removeAll(keepingCapacity: false)
            s.scratchMono.removeAll(keepingCapacity: false)
            s.scratchColor.removeAll(keepingCapacity: false)
            s.lastFontKey = nil
            s.lastFontTable = nil
        }
    }

    /// Drops transient lookup tables and scratch buffers under macOS memory pressure without
    /// invalidating live mono/color GPU textures referenced by active frames.
    func trimForMemoryPressure() {
        state.withLock { s in
            s.fontTables.removeAll(keepingCapacity: false)
            s.lastFontKey = nil
            s.lastFontTable = nil
            s.scratchMono.removeAll(keepingCapacity: false)
            s.scratchColor.removeAll(keepingCapacity: false)
            if s.colorGlyphEntries.isEmpty && s.colorTextureAllocated {
                resetColorLocked(&s, releaseToPlaceholder: true)
            }
        }
    }

    private static func isEntryCurrentLocked(_ entry: Entry, in s: State) -> Bool {
        if entry.isEmpty { return true }
        return entry.isColor ? (entry.generation == s.colorGeneration) : (entry.generation == s.monoGeneration)
    }

    private static func resolveFontTableLocked(
        _ s: inout State,
        font: CTFont,
        scale: CGFloat,
        fakeBold: Bool,
        fakeItalic: Bool,
        fontSmoothing: Bool
    ) -> FontGlyphTable {
        let key = FontTableKey(
            fontPtr: UInt(bitPattern: Unmanaged.passUnretained(font).toOpaque()),
            scaleBits: Double(scale).bitPattern,
            fakeBold: fakeBold,
            fakeItalic: fakeItalic,
            smoothing: fontSmoothing
        )
        if key == s.lastFontKey, let table = s.lastFontTable {
            return table
        }
        if let existing = s.fontTables[key] {
            s.lastFontKey = key
            s.lastFontTable = existing
            return existing
        }
        if s.fontTables.count >= 64 {
            s.fontTables.removeAll(keepingCapacity: true)
        }
        let created = FontGlyphTable(font: font)
        s.fontTables[key] = created
        s.lastFontKey = key
        s.lastFontTable = created
        return created
    }

    /// Scoped lookup handle valid strictly for the synchronous execution of `withLockedLookup`,
    /// allowing an entire text run to resolve glyphs under a single `OSAllocatedUnfairLock` acquisition.
    struct LockedLookup {
        private let atlas: TerminalMetalGlyphAtlas
        private let statePtr: UnsafeMutablePointer<State>

        fileprivate init(atlas: TerminalMetalGlyphAtlas, statePtr: UnsafeMutablePointer<State>) {
            self.atlas = atlas
            self.statePtr = statePtr
        }

        func entry(
            for glyph: CGGlyph,
            font: CTFont,
            scale: CGFloat,
            fakeBold: Bool,
            fakeItalic: Bool,
            fontSmoothing: Bool
        ) -> Entry {
            atlas.entryLocked(
                &statePtr.pointee,
                for: glyph,
                font: font,
                scale: scale,
                fakeBold: fakeBold,
                fakeItalic: fakeItalic,
                fontSmoothing: fontSmoothing
            )
        }
    }

    func withLockedLookup<R>(_ body: (LockedLookup) -> R) -> R {
        state.withLock { s in
            withUnsafeMutablePointer(to: &s) { ptr in
                body(LockedLookup(atlas: self, statePtr: ptr))
            }
        }
    }

    func entry(
        for glyph: CGGlyph,
        font: CTFont,
        scale: CGFloat,
        fakeBold: Bool,
        fakeItalic: Bool,
        fontSmoothing: Bool
    ) -> Entry {
        state.withLock { s in
            entryLocked(
                &s,
                for: glyph,
                font: font,
                scale: scale,
                fakeBold: fakeBold,
                fakeItalic: fakeItalic,
                fontSmoothing: fontSmoothing
            )
        }
    }

    private func entryLocked(
        _ s: inout State,
        for glyph: CGGlyph,
        font: CTFont,
        scale: CGFloat,
        fakeBold: Bool,
        fakeItalic: Bool,
        fontSmoothing: Bool
    ) -> Entry {
        let table = Self.resolveFontTableLocked(
            &s,
            font: font,
            scale: scale,
            fakeBold: fakeBold,
            fakeItalic: fakeItalic,
            fontSmoothing: fontSmoothing
        )
        if let hit = table.lookup(glyph), Self.isEntryCurrentLocked(hit, in: s) {
            s.cacheHits += 1
            return hit
        }

        let postScript = CTFontCopyPostScriptName(font) as String
        let key = GlyphKey(
            fontName: postScript,
            sizeBits: Double(CTFontGetSize(font)).bitPattern,
            glyph: glyph,
            scaleBits: Double(scale).bitPattern,
            fakeBold: fakeBold,
            fakeItalic: fakeItalic,
            smoothing: fontSmoothing
        )
        if let cached = s.emptyGlyphEntries[key] ?? s.monoGlyphEntries[key] ?? s.colorGlyphEntries[key],
           Self.isEntryCurrentLocked(cached, in: s) {
            s.cacheHits += 1
            table.store(cached, for: glyph)
            return cached
        }
        s.cacheMisses += 1

        var g = glyph
        var bbox = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &bbox, 1)
        if bbox.isEmpty || bbox.width <= 0.001 || bbox.height <= 0.001 {
            let empty = Entry(uvOrigin: .zero, uvSize: .zero, bearingX: 0, bearingY: 0, pixelWidth: 0, pixelHeight: 0, isColor: false, isEmpty: true, generation: 0)
            s.emptyGlyphEntries[key] = empty
            table.store(empty, for: glyph)
            return empty
        }

        let isColor = CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs)
        let extraRight: CGFloat = fakeItalic ? max(2, bbox.height * 0.25) : 0
        let extraPad: CGFloat = (fakeBold ? 2 : 1)
        let minX = floor((bbox.minX - extraPad) * scale)
        let minY = floor((bbox.minY - extraPad) * scale)
        let maxX = ceil((bbox.maxX + extraPad + extraRight) * scale)
        let maxY = ceil((bbox.maxY + extraPad) * scale)
        let maxDim = (isColor ? colorMaxSize : monoMaxSize) - 4
        let pixelW = max(1, min(maxDim, Int(maxX - minX)))
        let pixelH = max(1, min(maxDim, Int(maxY - minY)))

        let slot: (x: Int, y: Int)
        if isColor {
            guard ensureColorTextureLocked(&s) else {
                return Entry(uvOrigin: .zero, uvSize: .zero, bearingX: 0, bearingY: 0, pixelWidth: 0, pixelHeight: 0, isColor: true, isEmpty: true, generation: s.colorGeneration)
            }
            while s.colorSize < colorMaxSize && max(pixelW, pixelH) > s.colorSize - 4 {
                resetColorLocked(&s, allowGrow: true)
            }
            if let allocated = s.colorPacker.allocate(width: pixelW, height: pixelH) {
                slot = allocated
            } else {
                resetColorLocked(&s, allowGrow: true)
                guard let allocated = s.colorPacker.allocate(width: pixelW, height: pixelH) else {
                    return Entry(uvOrigin: .zero, uvSize: .zero, bearingX: 0, bearingY: 0, pixelWidth: 0, pixelHeight: 0, isColor: true, isEmpty: true, generation: s.colorGeneration)
                }
                slot = allocated
            }
        } else {
            while s.monoSize < monoMaxSize && max(pixelW, pixelH) > s.monoSize - 4 {
                resetMonoLocked(&s, allowGrow: true)
            }
            if let allocated = s.monoPacker.allocate(width: pixelW, height: pixelH) {
                slot = allocated
            } else {
                resetMonoLocked(&s, allowGrow: true)
                guard let allocated = s.monoPacker.allocate(width: pixelW, height: pixelH) else {
                    return Entry(uvOrigin: .zero, uvSize: .zero, bearingX: 0, bearingY: 0, pixelWidth: 0, pixelHeight: 0, isColor: false, isEmpty: true, generation: s.monoGeneration)
                }
                slot = allocated
            }
        }

        if isColor {
            let byteCount = pixelW * pixelH * 4
            if s.scratchColor.count < byteCount { s.scratchColor = [UInt8](repeating: 0, count: byteCount) }
            else { s.scratchColor.withUnsafeMutableBytes { if let base = $0.baseAddress { memset(base, 0, byteCount) } } }
            s.scratchColor.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: pixelW,
                          height: pixelH,
                          bitsPerComponent: 8,
                          bytesPerRow: pixelW * 4,
                          space: rgbSpace,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                      ) else { return }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: -minX / scale, y: -minY / scale)
                var pos = CGPoint.zero
                CTFontDrawGlyphs(font, &g, &pos, 1, ctx)
            }
            s.scratchColor.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                s.colorTexture.replace(
                    region: MTLRegionMake2D(slot.x, slot.y, pixelW, pixelH),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: pixelW * 4
                )
            }
        } else {
            let byteCount = pixelW * pixelH
            if s.scratchMono.count < byteCount { s.scratchMono = [UInt8](repeating: 0, count: byteCount) }
            else { s.scratchMono.withUnsafeMutableBytes { if let base = $0.baseAddress { memset(base, 0, byteCount) } } }
            s.scratchMono.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: pixelW,
                          height: pixelH,
                          bitsPerComponent: 8,
                          bytesPerRow: pixelW,
                          space: graySpace,
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else { return }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.setAllowsFontSmoothing(fontSmoothing)
                ctx.setShouldSmoothFonts(fontSmoothing)
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: -minX / scale, y: -minY / scale)
                ctx.textMatrix = fakeItalic ? CGAffineTransform(a: 1, b: 0, c: 0.2, d: 1, tx: 0, ty: 0) : .identity
                if fakeBold {
                    ctx.setTextDrawingMode(.fillStroke)
                    ctx.setStrokeColor(gray: 1.0, alpha: 1.0)
                    ctx.setLineWidth(max(0.5, CTFontGetSize(font) * 0.03))
                }
                var pos = CGPoint.zero
                CTFontDrawGlyphs(font, &g, &pos, 1, ctx)
            }
            s.scratchMono.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                s.monoTexture.replace(
                    region: MTLRegionMake2D(slot.x, slot.y, pixelW, pixelH),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: pixelW
                )
            }
        }

        let atlasDim = Float(isColor ? s.colorSize : s.monoSize)
        let activeGeneration = isColor ? s.colorGeneration : s.monoGeneration
        // CoreGraphics draws Y-up into the buffer (row 0 = top of glyph = maxY), matching Metal texture Y-down.
        let entry = Entry(
            uvOrigin: SIMD2<Float>(Float(slot.x) / atlasDim, Float(slot.y) / atlasDim),
            uvSize: SIMD2<Float>(Float(pixelW) / atlasDim, Float(pixelH) / atlasDim),
            bearingX: Float(minX),
            bearingY: Float(-maxY),
            pixelWidth: Float(pixelW),
            pixelHeight: Float(pixelH),
            isColor: isColor,
            isEmpty: false,
            generation: activeGeneration
        )
        if isColor {
            s.colorGlyphEntries[key] = entry
        } else {
            s.monoGlyphEntries[key] = entry
        }
        let activeTable = Self.resolveFontTableLocked(&s, font: font, scale: scale, fakeBold: fakeBold, fakeItalic: fakeItalic, fontSmoothing: fontSmoothing)
        activeTable.store(entry, for: glyph)
        return entry
    }

    func spriteEntry(
        text: String,
        cellWidthPx: Int,
        cellHeightPx: Int,
        strokeThickness: CGFloat,
        scale: CGFloat
    ) -> Entry? {
        guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first,
              TerminalCustomGlyphs.isCustomSprite(scalar) else {
            return nil
        }
        return state.withLock { s in
            let w = max(1, min(monoMaxSize - 4, cellWidthPx))
            let h = max(1, min(monoMaxSize - 4, cellHeightPx))
            let key = SpriteKey(scalar: scalar.value, widthPx: w, heightPx: h, strokeBits: Double(strokeThickness).bitPattern)
            if let cached = s.spriteEntries[key], Self.isEntryCurrentLocked(cached, in: s) {
                s.cacheHits += 1
                return cached
            }
            s.cacheMisses += 1

            while s.monoSize < monoMaxSize && max(w, h) > s.monoSize - 4 {
                resetMonoLocked(&s, allowGrow: true)
            }
            let slot: (x: Int, y: Int)
            if let allocated = s.monoPacker.allocate(width: w, height: h) {
                slot = allocated
            } else {
                resetMonoLocked(&s, allowGrow: true)
                guard let allocated = s.monoPacker.allocate(width: w, height: h) else { return nil }
                slot = allocated
            }

            let byteCount = w * h
            if s.scratchMono.count < byteCount { s.scratchMono = [UInt8](repeating: 0, count: byteCount) }
            else { s.scratchMono.withUnsafeMutableBytes { if let base = $0.baseAddress { memset(base, 0, byteCount) } } }

            var drew = false
            s.scratchMono.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: w,
                          height: h,
                          bitsPerComponent: 8,
                          bytesPerRow: w,
                          space: graySpace,
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else { return }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                // Flip into TerminalView's top-down cell coordinate space.
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: scale, y: -scale)
                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                let rect = NSRect(x: 0, y: 0, width: CGFloat(w) / scale, height: CGFloat(h) / scale)
                drew = TerminalCustomGlyphs.drawSprite(text, in: rect, color: .white, strokeThickness: strokeThickness)
                NSGraphicsContext.restoreGraphicsState()
            }
            guard drew else { return nil }

            s.scratchMono.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                s.monoTexture.replace(
                    region: MTLRegionMake2D(slot.x, slot.y, w, h),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: w
                )
            }

            let atlasDim = Float(s.monoSize)
            let entry = Entry(
                uvOrigin: SIMD2<Float>(Float(slot.x) / atlasDim, Float(slot.y) / atlasDim),
                uvSize: SIMD2<Float>(Float(w) / atlasDim, Float(h) / atlasDim),
                bearingX: 0,
                bearingY: 0,
                pixelWidth: Float(w),
                pixelHeight: Float(h),
                isColor: false,
                isEmpty: false,
                generation: s.monoGeneration
            )
            s.spriteEntries[key] = entry
            return entry
        }
    }
}

/// Per-row cached Metal quads reused across frames (2 Hz cursor blink & partial dirty updates)
/// and uploaded directly into triple-buffered `MTLBuffer`s without intermediate flat-array copies.
struct TerminalMetalRowQuads {
    var valid = false
    var cursorColumn = -1
    var monoAtlasGeneration: UInt64 = 0
    var colorAtlasGeneration: UInt64 = 0
    var solids: [TerminalMetalSolidQuad] = []
    var glyphs: [TerminalMetalGlyphQuad] = []
}

/// Chunked frame command list pointing directly at persistent per-row quad slices.
struct TerminalMetalChunkedSubmission {
    var clearColor: MTLClearColor
    var viewportWidthPx: Int
    var viewportHeightPx: Int
    var rows: [TerminalMetalRowQuads]
    var activeRowCount: Int
    var cursorQuad: TerminalMetalSolidQuad?
    var totalSolidCount: Int
    var totalGlyphCount: Int
    var images: [TerminalMetalImageQuad] = []
    /// Kitty images are reported at full size even when partly off screen; clip to the grid.
    var imageClip: MTLScissorRect?
}

enum TerminalMetalPresentResult: Equatable {
    case presented
    case busy
    case unavailable
}

/// Complete frame command list encoded by `TerminalView` and rendered in a single Metal pass.
struct TerminalMetalFrameSubmission {
    var clearColor: MTLClearColor
    var viewportWidthPx: Int
    var viewportHeightPx: Int
    var solidQuads: [TerminalMetalSolidQuad]
    var glyphQuads: [TerminalMetalGlyphQuad]
    var images: [TerminalMetalImageQuad] = []
    var imageClip: MTLScissorRect?
}

/// Reusable GPU encoder for `TerminalView` frames (live `CAMetalLayer` and offscreen texture verification/benchmarking).
/// Uses triple-buffered shared `MTLBuffer` rings gated by an in-flight `DispatchSemaphore(value: 3)`
/// so CPU writes never race with live GPU command buffers.
final class TerminalMetalRenderer {
    static let maxInFlightFrames = 3
    private static let shrinkMinCapacity = 4096
    private static let shrinkAfterLowUsageFrames = 120

    let pipelineCache: TerminalMetalPipelineCache
    let atlas: TerminalMetalGlyphAtlas
    private let inFlightSemaphore = DispatchSemaphore(value: TerminalMetalRenderer.maxInFlightFrames)
    private var solidBuffers: [MTLBuffer?] = Array(repeating: nil, count: TerminalMetalRenderer.maxInFlightFrames)
    private var glyphBuffers: [MTLBuffer?] = Array(repeating: nil, count: TerminalMetalRenderer.maxInFlightFrames)
    private var solidCapacities: [Int] = Array(repeating: 0, count: TerminalMetalRenderer.maxInFlightFrames)
    private var glyphCapacities: [Int] = Array(repeating: 0, count: TerminalMetalRenderer.maxInFlightFrames)
    private var solidLowUsageStreaks: [Int] = Array(repeating: 0, count: TerminalMetalRenderer.maxInFlightFrames)
    private var glyphLowUsageStreaks: [Int] = Array(repeating: 0, count: TerminalMetalRenderer.maxInFlightFrames)
    private var nextSlotIndex = 0
    private var offscreenTexture: MTLTexture?
    private(set) var renderedFrameCount = 0

    var allocatedBufferCountForTesting: Int {
        solidBuffers.compactMap { $0 }.count + glyphBuffers.compactMap { $0 }.count
    }
    var currentBufferSlotForTesting: Int { nextSlotIndex }
    func solidBufferCapacityForTesting(slot: Int = 0) -> Int { solidCapacities[slot] }

    init?(pipelineCache: TerminalMetalPipelineCache = .shared, atlas: TerminalMetalGlyphAtlas? = nil) {
        guard pipelineCache.device != nil,
              pipelineCache.commandQueue != nil,
              pipelineCache.sampler != nil,
              let resolvedAtlas = atlas ?? pipelineCache.glyphAtlas() else {
            return nil
        }
        self.pipelineCache = pipelineCache
        self.atlas = resolvedAtlas
    }

    /// Drops all per-pane vertex/instance buffers and offscreen render target.
    /// Any already-committed GPU command buffers retain their bound `MTLBuffer`s until completion.
    func releaseBuffers() {
        for i in 0..<Self.maxInFlightFrames {
            solidBuffers[i] = nil
            glyphBuffers[i] = nil
            solidCapacities[i] = 0
            glyphCapacities[i] = 0
            solidLowUsageStreaks[i] = 0
            glyphLowUsageStreaks[i] = 0
        }
        offscreenTexture = nil
    }

    private func ensureBuffer(
        existing: inout MTLBuffer?,
        capacity: inout Int,
        lowUsageStreak: inout Int,
        requiredCount: Int,
        stride: Int,
        device: MTLDevice
    ) -> MTLBuffer? {
        guard requiredCount > 0 else { return nil }
        if requiredCount > capacity || existing == nil {
            let nextCap = max(requiredCount, max(256, capacity * 2))
            existing = device.makeBuffer(length: nextCap * stride, options: .storageModeShared)
            capacity = nextCap
            lowUsageStreak = 0
        } else if capacity > Self.shrinkMinCapacity && requiredCount * 4 < capacity {
            lowUsageStreak += 1
            if lowUsageStreak >= Self.shrinkAfterLowUsageFrames {
                let nextCap = max(1024, requiredCount * 2)
                existing = device.makeBuffer(length: nextCap * stride, options: .storageModeShared)
                capacity = nextCap
                lowUsageStreak = 0
            }
        } else {
            lowUsageStreak = 0
        }
        return existing
    }

    /// Copies contiguous quad storage into a shared Metal buffer outside any `throws` / `swifterror`
    /// frame. Under Apple Swift 6.2 `-Osize` on arm64, a `Void`-returning `withUnsafeBytes` closure
    /// inside a throwing function lowers `memcpy(buf.contents(), ...)` to a C tail call (`b _memcpy`)
    /// that clobbers `x21` (`swifterror`) with `buf.contents()`, causing callers to retain the GPU
    /// buffer pointer as a thrown `Error` and crash in `objc_retain`.
    @inline(never)
    private static func copyQuads<T>(_ quads: [T], into buffer: MTLBuffer) {
        let destination = buffer.contents()
        quads.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            memcpy(destination, base, raw.count)
        }
    }

    /// Copies per-row solid quads + optional cursor quad directly into a shared Metal buffer
    /// (non-throwing + `@inline(never)` to preserve the Swift 6.2 `-Osize` arm64 `swifterror` guard).
    @inline(never)
    private static func copyChunkedSolids(
        rows: [TerminalMetalRowQuads],
        activeRowCount: Int,
        cursorQuad: TerminalMetalSolidQuad?,
        into buffer: MTLBuffer
    ) {
        let limit = min(activeRowCount, rows.count)
        let destination = buffer.contents()
        var byteOffset = 0
        for r in 0..<limit {
            let solids = rows[r].solids
            guard !solids.isEmpty else { continue }
            solids.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                memcpy(destination.advanced(by: byteOffset), base, raw.count)
                byteOffset += raw.count
            }
        }
        if var extra = cursorQuad {
            withUnsafeBytes(of: &extra) { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                memcpy(destination.advanced(by: byteOffset), base, raw.count)
            }
        }
    }

    /// Copies per-row glyph quads directly into a shared Metal buffer without intermediate array flattening.
    @inline(never)
    private static func copyChunkedGlyphs(
        rows: [TerminalMetalRowQuads],
        activeRowCount: Int,
        into buffer: MTLBuffer
    ) {
        let limit = min(activeRowCount, rows.count)
        let destination = buffer.contents()
        var byteOffset = 0
        for r in 0..<limit {
            let glyphs = rows[r].glyphs
            guard !glyphs.isEmpty else { continue }
            glyphs.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                memcpy(destination.advanced(by: byteOffset), base, raw.count)
                byteOffset += raw.count
            }
        }
    }

    /// Draws the images of one layer. Each image is its own texture, so one draw per quad.
    private func encodeImages(
        _ images: [TerminalMetalImageQuad],
        layer: UInt8,
        clip: MTLScissorRect?,
        viewportWidthPx: Int,
        viewportHeightPx: Int,
        encoder: MTLRenderCommandEncoder,
        pipelines: TerminalMetalPipelineCache.Pipelines,
        uniforms: inout TerminalMetalUniforms
    ) {
        guard let sampler = pipelineCache.imageSampler, images.contains(where: { $0.layer == layer }) else { return }
        var scissor: MTLScissorRect?
        if let clip {
            // Metal rejects scissor rectangles outside the render target.
            let x = min(max(0, clip.x), viewportWidthPx), y = min(max(0, clip.y), viewportHeightPx)
            let width = max(0, min(clip.x + clip.width, viewportWidthPx) - x)
            let height = max(0, min(clip.y + clip.height, viewportHeightPx) - y)
            guard width > 0, height > 0 else { return }
            scissor = MTLScissorRect(x: x, y: y, width: width, height: height)
        }
        encoder.setRenderPipelineState(pipelines.image)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalMetalUniforms>.stride, index: 0)
        encoder.setFragmentSamplerState(sampler, index: 0)
        if let scissor { encoder.setScissorRect(scissor) }
        for image in images where image.layer == layer {
            var quad = TerminalMetalImageShaderQuad(origin: image.origin, size: image.size,
                                                    uvOrigin: image.uvOrigin, uvSize: image.uvSize,
                                                    params: SIMD4<Float>(image.displayP3 ? 1 : 0, 0, 0, 0))
            encoder.setVertexBytes(&quad, length: MemoryLayout<TerminalMetalImageShaderQuad>.stride, index: 1)
            encoder.setFragmentTexture(image.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        if scissor != nil {
            encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: viewportWidthPx, height: viewportHeightPx))
        }
    }

    @discardableResult
    private func encodePass(
        submission: TerminalMetalFrameSubmission,
        targetTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        pipelines: TerminalMetalPipelineCache.Pipelines,
        bufferSlot: Int
    ) -> Bool {
        guard let device = pipelineCache.device,
              let sampler = pipelineCache.sampler,
              submission.viewportWidthPx > 0,
              submission.viewportHeightPx > 0 else {
            return false
        }
        let slot = ((bufferSlot % Self.maxInFlightFrames) + Self.maxInFlightFrames) % Self.maxInFlightFrames

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = submission.clearColor

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return false
        }
        encoder.setViewport(MTLViewport(
            originX: 0,
            originY: 0,
            width: Double(submission.viewportWidthPx),
            height: Double(submission.viewportHeightPx),
            znear: 0,
            zfar: 1
        ))

        var uniforms = TerminalMetalUniforms(
            viewportSize: SIMD2<Float>(Float(submission.viewportWidthPx), Float(submission.viewportHeightPx))
        )

        func images(_ layer: UInt8) {
            encodeImages(submission.images, layer: layer, clip: submission.imageClip,
                         viewportWidthPx: submission.viewportWidthPx, viewportHeightPx: submission.viewportHeightPx,
                         encoder: encoder, pipelines: pipelines, uniforms: &uniforms)
        }
        images(TerminalInlineImages.Layer.belowBackground)

        if !submission.solidQuads.isEmpty,
           let sBuf = ensureBuffer(
               existing: &solidBuffers[slot],
               capacity: &solidCapacities[slot],
               lowUsageStreak: &solidLowUsageStreaks[slot],
               requiredCount: submission.solidQuads.count,
               stride: MemoryLayout<TerminalMetalSolidQuad>.stride,
               device: device
           ) {
            Self.copyQuads(submission.solidQuads, into: sBuf)
            encoder.setRenderPipelineState(pipelines.solid)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalMetalUniforms>.stride, index: 0)
            encoder.setVertexBuffer(sBuf, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: submission.solidQuads.count)
        }
        images(TerminalInlineImages.Layer.belowText)

        if !submission.glyphQuads.isEmpty,
           let gBuf = ensureBuffer(
               existing: &glyphBuffers[slot],
               capacity: &glyphCapacities[slot],
               lowUsageStreak: &glyphLowUsageStreaks[slot],
               requiredCount: submission.glyphQuads.count,
               stride: MemoryLayout<TerminalMetalGlyphQuad>.stride,
               device: device
           ) {
            Self.copyQuads(submission.glyphQuads, into: gBuf)
            encoder.setRenderPipelineState(pipelines.glyph)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalMetalUniforms>.stride, index: 0)
            encoder.setVertexBuffer(gBuf, offset: 0, index: 1)
            let textures = atlas.currentTextures()
            encoder.setFragmentTexture(textures.mono, index: 0)
            encoder.setFragmentTexture(textures.color, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: submission.glyphQuads.count)
        }
        images(TerminalInlineImages.Layer.aboveText)

        encoder.endEncoding()
        renderedFrameCount += 1
        return true
    }

    @discardableResult
    private func encodeChunkedPass(
        submission: TerminalMetalChunkedSubmission,
        targetTexture: MTLTexture,
        commandBuffer: MTLCommandBuffer,
        pipelines: TerminalMetalPipelineCache.Pipelines,
        bufferSlot: Int
    ) -> Bool {
        guard let device = pipelineCache.device,
              let sampler = pipelineCache.sampler,
              submission.viewportWidthPx > 0,
              submission.viewportHeightPx > 0 else {
            return false
        }
        let slot = ((bufferSlot % Self.maxInFlightFrames) + Self.maxInFlightFrames) % Self.maxInFlightFrames

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = submission.clearColor

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return false
        }
        encoder.setViewport(MTLViewport(
            originX: 0,
            originY: 0,
            width: Double(submission.viewportWidthPx),
            height: Double(submission.viewportHeightPx),
            znear: 0,
            zfar: 1
        ))

        var uniforms = TerminalMetalUniforms(
            viewportSize: SIMD2<Float>(Float(submission.viewportWidthPx), Float(submission.viewportHeightPx))
        )

        func images(_ layer: UInt8) {
            encodeImages(submission.images, layer: layer, clip: submission.imageClip,
                         viewportWidthPx: submission.viewportWidthPx, viewportHeightPx: submission.viewportHeightPx,
                         encoder: encoder, pipelines: pipelines, uniforms: &uniforms)
        }
        images(TerminalInlineImages.Layer.belowBackground)

        if submission.totalSolidCount > 0,
           let sBuf = ensureBuffer(
               existing: &solidBuffers[slot],
               capacity: &solidCapacities[slot],
               lowUsageStreak: &solidLowUsageStreaks[slot],
               requiredCount: submission.totalSolidCount,
               stride: MemoryLayout<TerminalMetalSolidQuad>.stride,
               device: device
           ) {
            Self.copyChunkedSolids(
                rows: submission.rows,
                activeRowCount: submission.activeRowCount,
                cursorQuad: submission.cursorQuad,
                into: sBuf
            )
            encoder.setRenderPipelineState(pipelines.solid)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalMetalUniforms>.stride, index: 0)
            encoder.setVertexBuffer(sBuf, offset: 0, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: submission.totalSolidCount)
        }
        images(TerminalInlineImages.Layer.belowText)

        if submission.totalGlyphCount > 0,
           let gBuf = ensureBuffer(
               existing: &glyphBuffers[slot],
               capacity: &glyphCapacities[slot],
               lowUsageStreak: &glyphLowUsageStreaks[slot],
               requiredCount: submission.totalGlyphCount,
               stride: MemoryLayout<TerminalMetalGlyphQuad>.stride,
               device: device
           ) {
            Self.copyChunkedGlyphs(
                rows: submission.rows,
                activeRowCount: submission.activeRowCount,
                into: gBuf
            )
            encoder.setRenderPipelineState(pipelines.glyph)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<TerminalMetalUniforms>.stride, index: 0)
            encoder.setVertexBuffer(gBuf, offset: 0, index: 1)
            let textures = atlas.currentTextures()
            encoder.setFragmentTexture(textures.mono, index: 0)
            encoder.setFragmentTexture(textures.color, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: submission.totalGlyphCount)
        }
        images(TerminalInlineImages.Layer.aboveText)

        encoder.endEncoding()
        renderedFrameCount += 1
        return true
    }

    @discardableResult
    func encode(
        submission: TerminalMetalFrameSubmission,
        targetTexture: MTLTexture,
        pixelFormat: MTLPixelFormat,
        commandBuffer: MTLCommandBuffer,
        pipelines precompiledPipelines: TerminalMetalPipelineCache.Pipelines? = nil,
        bufferSlot: Int = 0
    ) throws -> Bool {
        guard pipelineCache.device != nil,
              pipelineCache.sampler != nil,
              submission.viewportWidthPx > 0,
              submission.viewportHeightPx > 0 else {
            return false
        }
        let pipelines = try precompiledPipelines ?? pipelineCache.pipelines(for: pixelFormat)
        return encodePass(
            submission: submission,
            targetTexture: targetTexture,
            commandBuffer: commandBuffer,
            pipelines: pipelines,
            bufferSlot: bufferSlot
        )
    }

    func render(
        to drawable: CAMetalDrawable,
        pixelFormat: MTLPixelFormat,
        submission: TerminalMetalFrameSubmission,
        onPipelinesReady: (@Sendable () -> Void)? = nil
    ) -> Bool {
        guard let pipelines = pipelineCache.pipelinesIfReady(for: pixelFormat, onReady: onPipelinesReady),
              let queue = pipelineCache.commandQueue else {
            return false
        }
        inFlightSemaphore.wait()
        var handedOffToGPU = false
        defer {
            if !handedOffToGPU {
                inFlightSemaphore.signal()
            }
        }
        guard let commandBuffer = queue.makeCommandBuffer() else {
            return false
        }
        let slot = nextSlotIndex
        nextSlotIndex = (nextSlotIndex + 1) % Self.maxInFlightFrames
        guard encodePass(
            submission: submission,
            targetTexture: drawable.texture,
            commandBuffer: commandBuffer,
            pipelines: pipelines,
            bufferSlot: slot
        ) else { return false }
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            semaphore.signal()
        }
        handedOffToGPU = true
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return true
    }

    /// Renders a frame offscreen into a cached shared BGRA8Unorm texture and optionally reads back pixels for tests & benchmarks.
    func renderOffscreen(submission: TerminalMetalFrameSubmission, readbackPixels: Bool = true) throws -> [UInt8] {
        guard let device = pipelineCache.device,
              let queue = pipelineCache.commandQueue else {
            throw NSError(domain: "Fugue.TerminalMetal", code: 2, userInfo: [NSLocalizedDescriptionKey: "Metal queue unavailable"])
        }
        inFlightSemaphore.wait()
        var handedOffToGPU = false
        defer {
            if !handedOffToGPU {
                inFlightSemaphore.signal()
            }
        }
        guard let commandBuffer = queue.makeCommandBuffer() else {
            throw NSError(domain: "Fugue.TerminalMetal", code: 2, userInfo: [NSLocalizedDescriptionKey: "Metal command buffer unavailable"])
        }
        let width = max(1, submission.viewportWidthPx)
        let height = max(1, submission.viewportHeightPx)
        let texture: MTLTexture
        if let cached = offscreenTexture, cached.width == width, cached.height == height {
            texture = cached
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else {
                throw NSError(domain: "Fugue.TerminalMetal", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate offscreen Metal texture"])
            }
            offscreenTexture = created
            texture = created
        }
        let slot = nextSlotIndex
        nextSlotIndex = (nextSlotIndex + 1) % Self.maxInFlightFrames
        _ = try encode(
            submission: submission,
            targetTexture: texture,
            pixelFormat: .bgra8Unorm,
            commandBuffer: commandBuffer,
            bufferSlot: slot
        )
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            semaphore.signal()
        }
        handedOffToGPU = true
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        guard readbackPixels else { return [] }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return pixels
    }

    func renderChunked(
        acquireDrawable: () -> CAMetalDrawable?,
        pixelFormat: MTLPixelFormat,
        submission: TerminalMetalChunkedSubmission,
        allowWait: Bool,
        onPipelinesReady: (@Sendable () -> Void)? = nil
    ) -> TerminalMetalPresentResult {
        guard let pipelines = pipelineCache.pipelinesIfReady(for: pixelFormat, onReady: onPipelinesReady),
              let queue = pipelineCache.commandQueue else {
            return .unavailable
        }
        // Acquire in-flight slot BEFORE `layer.nextDrawable()` so a busy GPU never stalls `@MainActor`.
        if allowWait {
            inFlightSemaphore.wait()
        } else if inFlightSemaphore.wait(timeout: .now()) != .success {
            return .busy
        }
        var handedOffToGPU = false
        defer {
            if !handedOffToGPU {
                inFlightSemaphore.signal()
            }
        }
        guard let drawable = acquireDrawable(),
              let commandBuffer = queue.makeCommandBuffer() else {
            return .unavailable
        }
        let slot = nextSlotIndex
        nextSlotIndex = (nextSlotIndex + 1) % Self.maxInFlightFrames
        guard encodeChunkedPass(
            submission: submission,
            targetTexture: drawable.texture,
            commandBuffer: commandBuffer,
            pipelines: pipelines,
            bufferSlot: slot
        ) else { return .unavailable }
        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { _ in
            semaphore.signal()
        }
        handedOffToGPU = true
        commandBuffer.present(drawable)
        commandBuffer.commit()
        return .presented
    }

    static func premultipliedRGBA(_ rgb: UInt32, alpha: Float = 1.0) -> SIMD4<Float> {
        let r = Float((rgb >> 16) & 255) / 255.0
        let g = Float((rgb >> 8) & 255) / 255.0
        let b = Float(rgb & 255) / 255.0
        return SIMD4<Float>(r * alpha, g * alpha, b * alpha, alpha)
    }

    static func straightRGBA(_ rgb: UInt32, alpha: Float = 1.0) -> SIMD4<Float> {
        SIMD4<Float>(
            Float((rgb >> 16) & 255) / 255.0,
            Float((rgb >> 8) & 255) / 255.0,
            Float(rgb & 255) / 255.0,
            alpha
        )
    }

    static func straightRGBA(_ color: NSColor, colorSpace: NSColorSpace) -> SIMD4<Float> {
        let converted = color.usingColorSpace(colorSpace) ?? color
        return SIMD4<Float>(
            Float(converted.redComponent),
            Float(converted.greenComponent),
            Float(converted.blueComponent),
            Float(converted.alphaComponent)
        )
    }
}

/// Non-interactive Metal layer host embedded behind `TerminalView`'s overlay subviews.
/// Lazily initializes Metal only when enabled and releases drawables and per-pane buffers when hidden or disabled.
final class TerminalMetalHostView: NSView {
    private var metalLayer: CAMetalLayer?
    private(set) var renderer: TerminalMetalRenderer?
    var isMetalInitialized: Bool { metalLayer != nil }
    var currentDrawableSize: CGSize { metalLayer?.drawableSize ?? .zero }
    var maximumDrawableCountForTesting: Int { metalLayer?.maximumDrawableCount ?? 0 }
    var renderedFrameCount: Int { renderer?.renderedFrameCount ?? 0 }

    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityHidden() -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    func ensureReady(useDisplayP3: Bool, opaque: Bool, backingScale: CGFloat) -> TerminalMetalRenderer? {
        if renderer == nil {
            renderer = TerminalMetalRenderer()
        }
        guard let renderer else { return nil }
        let layer: CAMetalLayer
        if let existing = metalLayer {
            layer = existing
        } else {
            let fresh = CAMetalLayer()
            fresh.device = renderer.pipelineCache.device
            fresh.pixelFormat = .bgra8Unorm
            fresh.framebufferOnly = true
            fresh.maximumDrawableCount = 2
            fresh.presentsWithTransaction = false
            fresh.backgroundColor = CGColor.clear
            wantsLayer = true
            self.layer = fresh
            metalLayer = fresh
            layer = fresh
        }
        layer.isOpaque = opaque
        let desiredSpace = CGColorSpace(name: useDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
        if layer.colorspace != desiredSpace {
            layer.colorspace = desiredSpace
        }
        let scale = max(1, backingScale)
        if layer.contentsScale != scale {
            layer.contentsScale = scale
        }
        let targetSize = CGSize(
            width: max(1, (bounds.width * scale).rounded()),
            height: max(1, (bounds.height * scale).rounded())
        )
        if layer.drawableSize != targetSize {
            layer.drawableSize = targetSize
        }
        return renderer
    }

    /// Checks whether the shared Metal pipeline for this host's pixel format is compiled without stalling MainActor.
    func isPipelineReady(onReady: (@Sendable () -> Void)? = nil) -> Bool {
        if renderer == nil {
            renderer = TerminalMetalRenderer()
        }
        guard let renderer else { return false }
        let format = metalLayer?.pixelFormat ?? .bgra8Unorm
        return renderer.pipelineCache.pipelinesIfReady(for: format, onReady: onReady) != nil
    }

    func presentChunked(
        submission: TerminalMetalChunkedSubmission,
        allowWait: Bool,
        onPipelinesReady: (@Sendable () -> Void)? = nil
    ) -> TerminalMetalPresentResult {
        guard let layer = metalLayer,
              let renderer else {
            return .unavailable
        }
        let result = renderer.renderChunked(
            acquireDrawable: { layer.nextDrawable() },
            pixelFormat: layer.pixelFormat,
            submission: submission,
            allowWait: allowWait,
            onPipelinesReady: onPipelinesReady
        )
        if result == .presented && isHidden {
            isHidden = false
        }
        return result
    }

    func present(submission: TerminalMetalFrameSubmission, onPipelinesReady: (@Sendable () -> Void)? = nil) -> Bool {
        guard let layer = metalLayer,
              let renderer,
              renderer.pipelineCache.pipelinesIfReady(for: layer.pixelFormat, onReady: onPipelinesReady) != nil,
              let drawable = layer.nextDrawable() else {
            return false
        }
        let presented = renderer.render(
            to: drawable,
            pixelFormat: layer.pixelFormat,
            submission: submission,
            onPipelinesReady: onPipelinesReady
        )
        if presented && isHidden {
            isHidden = false
        }
        return presented
    }

    func releaseDrawables() {
        isHidden = true
        renderer?.releaseBuffers()
        if let existing = metalLayer {
            existing.contents = nil
            if existing.drawableSize != .zero {
                existing.drawableSize = CGSize(width: 1, height: 1)
            }
            metalLayer = nil
            layer = nil
            wantsLayer = false
        }
    }
}
