import Foundation
import FugueFoundation
import Metal
import os
import simd

enum CursorShaderChoice: String, CaseIterable, Codable, Equatable {
    case warp
    case sweep
    case comet
    case blaze
    case blazeTapered
    case blazeNoTrail
    case rainbow
    case gradient
    case frozen

    var label: String {
        switch self {
        case .warp: return "Warp"
        case .sweep: return "Sweep"
        case .comet: return "Comet"
        case .blaze: return "Blaze"
        case .blazeTapered: return "Blaze Tapered"
        case .blazeNoTrail: return "Blaze No Trail"
        case .rainbow: return "Rainbow"
        case .gradient: return "Gradient"
        case .frozen: return "Frozen"
        }
    }

    var duration: Double {
        switch self {
        case .warp: return 0.2
        case .sweep: return 0.2
        case .comet: return 0.32
        case .blaze: return 0.3
        case .blazeTapered: return 0.3
        case .blazeNoTrail: return 0.3
        case .rainbow: return 0.5
        case .gradient: return 0.25
        case .frozen: return 0.3
        }
    }

    var fragmentFunctionName: String {
        switch self {
        case .warp: return "cursor_effect_warp"
        case .sweep: return "cursor_effect_sweep"
        case .comet: return "cursor_effect_comet"
        case .blaze: return "cursor_effect_blaze"
        case .blazeTapered: return "cursor_effect_blaze_tapered"
        case .blazeNoTrail: return "cursor_effect_blaze_no_trail"
        case .rainbow: return "cursor_effect_rainbow"
        case .gradient: return "cursor_effect_gradient"
        case .frozen: return "cursor_effect_frozen"
        }
    }
}

struct CursorEffectUniforms {
    var resolution: SIMD4<Float>          // xyz = iResolution
    var timing: SIMD4<Float>              // iTime, iTimeDelta, iFrameRate, iFrame
    var currentCursor: SIMD4<Float>       // x = left, y = top (bottom-up px), z = width, w = height
    var previousCursor: SIMD4<Float>      // x = left, y = top (bottom-up px), z = width, w = height
    var currentCursorColor: SIMD4<Float>  // sRGB rgba
    var previousCursorColor: SIMD4<Float> // sRGB rgba
    var cursorTiming: SIMD4<Float>        // iTimeCursorChange, iTimeFocus, iFocus, duration
    var mouse: SIMD4<Float>               // iMouse
    var date: SIMD4<Float>                // iDate

    static func sRGBToLinear(_ value: Float) -> Float {
        ColorMath.sRGBToLinear(value)
    }

    static func sRGBToLinear(_ color: SIMD3<Float>) -> SIMD3<Float> {
        ColorMath.sRGBToLinear(color)
    }

    func makeGPUUniforms(
        duration: Float = 0.3,
        viewportOrigin: SIMD2<Float> = .zero
    ) -> CursorEffectGPUUniforms {
        let rgb = SIMD3<Float>(currentCursorColor.x, currentCursorColor.y, currentCursorColor.z)
        let linear = ColorMath.sRGBToLinear(rgb)
        let accent = ColorMath.sRGBToLinear(rgb * 0.6)
        let effectiveDuration = cursorTiming.w > 0 ? cursorTiming.w : duration
        return CursorEffectGPUUniforms(
            resolution: resolution,
            timing: timing,
            currentCursor: currentCursor,
            previousCursor: previousCursor,
            currentCursorColor: currentCursorColor,
            previousCursorColor: previousCursorColor,
            cursorTiming: SIMD4<Float>(cursorTiming.x, cursorTiming.y, cursorTiming.z, effectiveDuration),
            mouse: mouse,
            date: date,
            currentCursorColorLinear: SIMD4<Float>(linear.x, linear.y, linear.z, currentCursorColor.w),
            currentCursorColorAccentLinear: SIMD4<Float>(accent.x, accent.y, accent.z, 1.0),
            viewportOrigin: SIMD4<Float>(viewportOrigin.x, viewportOrigin.y, 0.0, 0.0)
        )
    }
}

struct CursorEffectGPUUniforms {
    var resolution: SIMD4<Float>
    var timing: SIMD4<Float>
    var currentCursor: SIMD4<Float>
    var previousCursor: SIMD4<Float>
    var currentCursorColor: SIMD4<Float>
    var previousCursorColor: SIMD4<Float>
    var cursorTiming: SIMD4<Float> // x = changeTime, y = focusTime, z = focus, w = duration
    var mouse: SIMD4<Float>
    var date: SIMD4<Float>
    var currentCursorColorLinear: SIMD4<Float>
    var currentCursorColorAccentLinear: SIMD4<Float>
    var viewportOrigin: SIMD4<Float> // xy = sublayer top-left origin in full-overlay pixels
}

enum CursorEffectShaderError: LocalizedError {
    case metalUnavailable
    case compilationFailed(String)

    var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return L("Metal device is unavailable.")
        case .compilationFailed(let details):
            return L(format: "The shader didn't compile: %@", details)
        }
    }
}

final class CursorEffectPipelineCache {
    static let shared = CursorEffectPipelineCache(
        device: TerminalMetalPipelineCache.shared.device,
        commandQueue: TerminalMetalPipelineCache.shared.commandQueue
    )

    private struct PipelineKey: Hashable {
        let choice: CursorShaderChoice
        let pixelFormat: MTLPixelFormat
    }

    private struct State {
        var library: MTLLibrary?
        var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]
        var inFlightKeys: Set<PipelineKey> = []
        var failed = false
        var waiters: [PipelineKey: [@Sendable () -> Void]] = [:]
    }

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let compileQueue = DispatchQueue(label: "local.fugue.cursor-shader-compile", qos: .userInitiated)

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), commandQueue: MTLCommandQueue? = nil) {
        self.device = device
        self.commandQueue = commandQueue ?? device?.makeCommandQueue()
    }

    /// Non-blocking pipeline lookup for live UI frames. Triggers asynchronous off-MainActor
    /// Metal shader compilation on miss and invokes `onReady` on the main queue once built.
    func pipelineIfReady(
        for choice: CursorShaderChoice,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        onReady: (@Sendable () -> Void)? = nil
    ) -> MTLRenderPipelineState? {
        let key = PipelineKey(choice: choice, pixelFormat: pixelFormat)
        let (existing, shouldStart): (MTLRenderPipelineState?, Bool) = state.withLock { s in
            if let ready = s.pipelines[key] { return (ready, false) }
            guard !s.failed, device != nil else { return (nil, false) }
            if let onReady {
                var list = s.waiters[key, default: []]
                if list.count < 16 { list.append(onReady) }
                s.waiters[key] = list
            }
            if !s.inFlightKeys.contains(key) {
                s.inFlightKeys.insert(key)
                return (nil, true)
            }
            return (nil, false)
        }
        if let existing { return existing }
        if shouldStart {
            Self.compileQueue.async { [weak self] in
                guard let self else { return }
                let compiled = try? self.pipeline(for: choice, pixelFormat: pixelFormat)
                let callbacks: [@Sendable () -> Void] = self.state.withLock { s in
                    s.inFlightKeys.remove(key)
                    if compiled == nil && s.library == nil {
                        s.failed = true
                    }
                    return s.waiters.removeValue(forKey: key) ?? []
                }
                if compiled != nil, !callbacks.isEmpty {
                    DispatchQueue.main.async {
                        for cb in callbacks { cb() }
                    }
                }
            }
        }
        return nil
    }

    func prewarmAsync(choice: CursorShaderChoice, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        _ = pipelineIfReady(for: choice, pixelFormat: pixelFormat)
    }

    private func compiledLibrary() throws -> MTLLibrary {
        if let cached = state.withLock({ $0.library }) {
            return cached
        }
        guard let device else { throw CursorEffectShaderError.metalUnavailable }
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: CursorEffectShaderLibrary.metalSource, options: MTLCompileOptions())
        } catch {
            throw CursorEffectShaderError.compilationFailed(error.localizedDescription)
        }
        return state.withLock { s in
            if let existing = s.library { return existing }
            s.library = library
            return library
        }
    }

    func pipeline(for choice: CursorShaderChoice, pixelFormat: MTLPixelFormat = .bgra8Unorm) throws -> MTLRenderPipelineState {
        let key = PipelineKey(choice: choice, pixelFormat: pixelFormat)
        if let existing = state.withLock({ $0.pipelines[key] }) {
            return existing
        }

        guard let device else { throw CursorEffectShaderError.metalUnavailable }
        let library = try compiledLibrary()
        guard let vertexFn = library.makeFunction(name: "cursor_effect_vertex"),
              let fragmentFn = library.makeFunction(name: choice.fragmentFunctionName) else {
            throw CursorEffectShaderError.compilationFailed("Missing entry point \(choice.fragmentFunctionName)")
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "FugueCursorEffect.\(choice.rawValue).\(pixelFormat.rawValue)"
        descriptor.vertexFunction = vertexFn
        descriptor.fragmentFunction = fragmentFn
        if let attachment = descriptor.colorAttachments[0] {
            attachment.pixelFormat = pixelFormat
            attachment.isBlendingEnabled = true
            attachment.rgbBlendOperation = .add
            attachment.alphaBlendOperation = .add
            attachment.sourceRGBBlendFactor = .one
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        let pipelineState: MTLRenderPipelineState
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            throw CursorEffectShaderError.compilationFailed(error.localizedDescription)
        }

        return state.withLock { s in
            if let existing = s.pipelines[key] { return existing }
            s.pipelines[key] = pipelineState
            return pipelineState
        }
    }

    /// Computes a tight, padded scissor rectangle around the union of the current and previous
    /// cursor boxes in Metal top-left drawable pixel coordinates.
    static func scissorRect(
        for choice: CursorShaderChoice,
        currentCursor: SIMD4<Float>,
        previousCursor: SIMD4<Float>,
        drawableWidth: Int,
        drawableHeight: Int
    ) -> MTLScissorRect {
        guard drawableWidth > 0, drawableHeight > 0,
              currentCursor.x.isFinite, currentCursor.y.isFinite,
              currentCursor.z.isFinite, currentCursor.w.isFinite,
              previousCursor.x.isFinite, previousCursor.y.isFinite,
              previousCursor.z.isFinite, previousCursor.w.isFinite else {
            return MTLScissorRect(x: 0, y: 0, width: 0, height: 0)
        }
        let fw = Float(drawableWidth)
        let fh = Float(drawableHeight)
        let minX = min(currentCursor.x, previousCursor.x)
        let maxX = max(currentCursor.x + currentCursor.z, previousCursor.x + previousCursor.z)
        // Cursor y is top edge in bottom-up pixels; convert to top-down drawable y.
        let curTop = fh - currentCursor.y
        let curBottom = curTop + currentCursor.w
        let prevTop = fh - previousCursor.y
        let prevBottom = prevTop + previousCursor.w
        let minY = min(curTop, prevTop)
        let maxY = max(curBottom, prevBottom)

        let curCenter = SIMD2<Float>(currentCursor.x + currentCursor.z * 0.5, curTop + currentCursor.w * 0.5)
        let prevCenter = SIMD2<Float>(previousCursor.x + previousCursor.z * 0.5, prevTop + previousCursor.w * 0.5)
        let travel = simd_distance(curCenter, prevCenter)
        let cursorH = max(currentCursor.w, previousCursor.w)

        let pad: Float
        switch choice {
        case .warp, .sweep, .gradient, .rainbow:
            pad = max(16.0, cursorH * 0.75)
        case .comet:
            pad = max(24.0, cursorH * 3.0)
        case .blaze, .blazeTapered, .blazeNoTrail, .frozen:
            // Scale minimum glow halo pad with drawable height so Retina outer smoothstep
            // halos decay below 1/255 before reaching the scissor boundary.
            pad = max(48.0, min(fh * 0.16, max(travel * 1.15 + 48.0, fh * 0.11)))
        }

        let x0 = Int(floor(max(0.0, min(fw, minX - pad))))
        let y0 = Int(floor(max(0.0, min(fh, minY - pad))))
        let x1 = max(x0, Int(ceil(max(0.0, min(fw, maxX + pad)))))
        let y1 = max(y0, Int(ceil(max(0.0, min(fh, maxY + pad)))))
        return MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Renders a single frame offscreen into a BGRA8 texture (or a tight `viewportRect` sub-region)
    /// and returns the raw premultiplied bytes.
    func renderOffscreen(
        choice: CursorShaderChoice,
        width: Int,
        height: Int,
        uniforms: CursorEffectUniforms,
        useScissor: Bool = true,
        viewportRect: MTLScissorRect? = nil
    ) throws -> [UInt8] {
        guard let device, let commandQueue else { throw CursorEffectShaderError.metalUnavailable }
        let fullW = max(1, width), fullH = max(1, height)
        let targetOriginX = viewportRect?.x ?? 0
        let targetOriginY = viewportRect?.y ?? 0
        let w = max(1, viewportRect?.width ?? fullW)
        let h = max(1, viewportRect?.height ?? fullH)
        let pipelineState = try pipeline(for: choice, pixelFormat: .bgra8Unorm)
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: texDesc),
              let cmd = commandQueue.makeCommandBuffer() else {
            throw CursorEffectShaderError.metalUnavailable
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) {
            let scissor = Self.scissorRect(
                for: choice,
                currentCursor: uniforms.currentCursor,
                previousCursor: uniforms.previousCursor,
                drawableWidth: fullW,
                drawableHeight: fullH
            )
            let localScissor: MTLScissorRect
            if viewportRect != nil {
                let x0 = max(0, scissor.x - targetOriginX)
                let y0 = max(0, scissor.y - targetOriginY)
                let x1 = min(w, (scissor.x + scissor.width) - targetOriginX)
                let y1 = min(h, (scissor.y + scissor.height) - targetOriginY)
                localScissor = MTLScissorRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
            } else {
                localScissor = scissor
            }
            if !useScissor || (localScissor.width > 0 && localScissor.height > 0) {
                var mutableUniforms = uniforms.makeGPUUniforms(
                    duration: Float(choice.duration),
                    viewportOrigin: SIMD2<Float>(Float(targetOriginX), Float(targetOriginY))
                )
                if useScissor {
                    encoder.setScissorRect(localScissor)
                }
                encoder.setRenderPipelineState(pipelineState)
                encoder.setFragmentBytes(&mutableUniforms, length: MemoryLayout<CursorEffectGPUUniforms>.stride, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
            encoder.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        texture.getBytes(
            &bytes,
            bytesPerRow: w * 4,
            from: MTLRegionMake2D(0, 0, w, h),
            mipmapLevel: 0
        )
        return bytes
    }
}

/// Native single-pass premultiplied Metal Shading Language library for all 9 cursor shaders.
enum CursorEffectShaderLibrary {
    static let metalSource = #"""
#include <metal_stdlib>
using namespace metal;
struct CursorEffectUniforms {
float4 resolution,timing,currentCursor,previousCursor,currentCursorColor,previousCursorColor,cursorTiming,mouse,date,currentCursorColorLinear,currentCursorColorAccentLinear,viewportOrigin;
};
struct CursorVertexOut { float4 position [[position]]; };
vertex CursorVertexOut cursor_effect_vertex(uint vid [[vertex_id]]) {
float2 p = float2((vid << 1) & 2, vid & 2);
return CursorVertexOut{float4(p * 2.0f - 1.0f, 0.0f, 1.0f)};
}
inline float4 overColor(float4 dst, float3 color, float alpha) {
float a = metal::saturate(alpha);
float3 c = metal::saturate(color);
return float4(dst.rgb * (1.0f - a) + c * a, dst.a * (1.0f - a) + a);
}
inline float4 scaleCoverage(float4 dst, float keep) { return dst * metal::saturate(keep); }
inline float safeSmoothstep0(float edge1, float x) {
if (edge1 <= 0.0f) return 0.0f;
float t = metal::clamp(x / edge1, 0.0f, 1.0f);
return t * t * (3.0f - 2.0f * t);
}
inline float3 saturateRGB(float3 color, float factor) {
float gray = dot(color, float3(0.299f, 0.587f, 0.114f));
return mix(float3(gray), color, factor);
}
inline float2 toFragCoord(float4 pos, float2 origin, float resY) { return float2(pos.x + origin.x, resY - (pos.y + origin.y)); }
inline float2 normCoord(float2 value, float isPosition, float2 res) { return (value * 2.0f - (res * isPosition)) / res.y; }
inline float2 rectCenter(float4 r) { return float2(r.x + r.z * 0.5f, r.y - r.w * 0.5f); }
inline float antialias(float dist, float blurPx, float resY) {
float edge = (blurPx * 2.0f) / resY;
if (edge <= 0.0f) return dist <= 0.0f ? 1.0f : 0.0f;
return 1.0f - metal::smoothstep(0.0f, edge, dist);
}
inline float sdfRectangle(float2 p, float2 center, float2 halfSize) {
float2 d = abs(p - center) - halfSize;
return length(max(d, 0.0f)) + min(max(d.x, d.y), 0.0f);
}
inline float sdfSegment(float2 p, float2 a, float2 b, thread float &s, float d) {
float2 e = b - a, w = p - a;
float denom = dot(e, e);
float t = denom > 1e-12f ? metal::clamp(dot(w, e) / denom, 0.0f, 1.0f) : 0.0f;
float2 proj = a + e * t;
d = min(d, dot(p - proj, p - proj));
float c0 = step(0.0f, p.y - a.y), c1 = 1.0f - step(0.0f, p.y - b.y), c2 = 1.0f - step(0.0f, e.x * w.y - e.y * w.x);
float allCond = c0 * c1 * c2, noneCond = (1.0f - c0) * (1.0f - c1) * (1.0f - c2);
s *= mix(1.0f, -1.0f, step(0.5f, allCond + noneCond));
return d;
}
inline float sdfParallelogram(float2 p, float2 v0, float2 v1, float2 v2, float2 v3) {
float s = 1.0f, d = dot(p - v0, p - v0);
d = sdfSegment(p, v0, v3, s, d); d = sdfSegment(p, v1, v0, s, d);
d = sdfSegment(p, v2, v1, s, d); d = sdfSegment(p, v3, v2, s, d);
return s * sqrt(max(d, 0.0f));
}
inline float sdfConvexQuad(float2 p, float2 v1, float2 v2, float2 v3, float2 v4) {
float s = 1.0f, d = dot(p - v1, p - v1);
d = sdfSegment(p, v1, v2, s, d); d = sdfSegment(p, v2, v3, s, d);
d = sdfSegment(p, v3, v4, s, d); d = sdfSegment(p, v4, v1, s, d);
return s * sqrt(max(d, 0.0f));
}
inline void processHexEdge(float2 p, float2 a, float2 b, thread float &minDist, thread float &inside) {
float2 edge = b - a, pa = p - a;
float lenSq = dot(edge, edge);
if (lenSq > 1e-12f) {
float t = metal::clamp(dot(pa, edge) / lenSq, 0.0f, 1.0f);
float2 diff = pa - edge * t;
minDist = min(minDist, dot(diff, diff));
}
inside = min(inside, step(0.0f, edge.x * pa.y - edge.y * pa.x));
}
inline float sdfHexagon(float2 p, float2 v0, float2 v1, float2 v2, float2 v3, float2 v4, float2 v5) {
float minDist = 1e20f, inside = 1.0f;
processHexEdge(p, v0, v1, minDist, inside); processHexEdge(p, v1, v2, minDist, inside);
processHexEdge(p, v2, v3, minDist, inside); processHexEdge(p, v3, v4, minDist, inside);
processHexEdge(p, v4, v5, minDist, inside); processHexEdge(p, v5, v0, minDist, inside);
float dist = sqrt(max(minDist, 0.0f));
return mix(dist, -dist, inside);
}
inline float startVertexFactor(float2 c, float2 p) {
return 1.0f - max(step(p.x, c.x) * step(c.y, p.y), step(c.x, p.x) * step(p.y, c.y));
}
inline float easeOutCubicDecay(float x) { float t = 1.0f - x; return t * t * t; }
inline float easeOutCubic(float x) { float t = 1.0f - x; return 1.0f - t * t * t; }
struct CursorQuad { float2 topLeft, topRight, bottomLeft, bottomRight; };
inline CursorQuad makeQuad(float2 pos, float2 size) {
return CursorQuad{pos, pos + float2(size.x, 0.0f), pos - float2(0.0f, size.y), pos + float2(size.x, -size.y)};
}
inline void selectTrailCorners(CursorQuad q, float2 sel, thread float2 &p1, thread float2 &p2, thread float2 &p3) {
p1 = mix(mix(q.topRight, q.topLeft, sel.x), mix(q.bottomRight, q.bottomLeft, sel.x), sel.y);
p2 = mix(mix(q.topLeft, q.bottomLeft, sel.x), mix(q.topRight, q.bottomRight, sel.x), sel.y);
p3 = mix(mix(q.bottomRight, q.topRight, sel.x), mix(q.bottomLeft, q.topLeft, sel.x), sel.y);
}
inline void selectAllCorners(CursorQuad q, float2 sel, thread float2 &p1, thread float2 &p2, thread float2 &p3, thread float2 &p4) {
selectTrailCorners(q, sel, p1, p2, p3);
p4 = mix(mix(q.bottomLeft, q.bottomRight, sel.x), mix(q.topLeft, q.topRight, sel.x), sel.y);
}
inline float4 evalBlazeFamily(float2 fragCoord, constant CursorEffectUniforms &u, float3 trailColor, float3 accentColor, bool hasTrail, bool tapered) {
float duration = max(u.cursorTiming.w, 1e-4f);
float progress = metal::clamp((u.timing.x - u.cursorTiming.x) / duration, 0.0f, 1.0f);
if (progress >= 1.0f) return float4(0.0f);
float2 res = u.resolution.xy, vu = normCoord(fragCoord, 1.0f, res);
float4 curr = float4(normCoord(u.currentCursor.xy, 1.0f, res), normCoord(u.currentCursor.zw, 0.0f, res));
float4 prev = float4(normCoord(u.previousCursor.xy, 1.0f, res), normCoord(u.previousCursor.zw, 0.0f, res));
float2 centerCC = rectCenter(curr), centerCP = rectCenter(prev);
float sdfCurrent = sdfRectangle(vu, centerCC, curr.zw * 0.5f);
float mask = safeSmoothstep0(sdfCurrent, easeOutCubicDecay(progress) * distance(centerCC, centerCP));
if (mask <= 0.0f) return float4(0.0f);
float4 trail = float4(0.0f);
if (hasTrail) {
float vf = startVertexFactor(curr.xy, prev.xy), ivf = 1.0f - vf;
float2 v0, v1, v2, v3;
if (tapered) {
float xFactor = 1.0f - step(prev.x, curr.x), yFactor = 1.0f - step(curr.y, prev.y);
v0 = float2(curr.x + curr.z * vf, curr.y - curr.w);
v1 = float2(curr.x + curr.z * xFactor, curr.y - curr.w * yFactor);
v2 = float2(curr.x + curr.z * ivf, curr.y);
v3 = centerCP;
} else {
v0 = float2(curr.x + curr.z * vf, curr.y - curr.w);
v1 = float2(curr.x + curr.z * ivf, curr.y);
v2 = float2(prev.x + curr.z * ivf, prev.y);
v3 = float2(prev.x + curr.z * vf, prev.y - prev.w);
}
float sdfTrail = sdfParallelogram(vu, v0, v1, v2, v3);
const float edgePad = 0.007f;
trail = overColor(trail, accentColor, safeSmoothstep0(sdfTrail + edgePad, 0.007f));
trail = overColor(trail, trailColor, safeSmoothstep0(sdfTrail + edgePad, 0.006f));
trail = overColor(trail, trailColor, step(sdfTrail + edgePad, 0.0f));
}
float curHalo = safeSmoothstep0(sdfCurrent + 0.002f, 0.004f);
trail = overColor(trail, accentColor, curHalo);
trail = overColor(trail, trailColor, curHalo);
return scaleCoverage(trail, mask);
}
inline float3 evalGradientPalette(float factor) {
const float3 colors[3] = {float3(1.0f,0.843f,0.0f), float3(0.216f,1.0f,0.58f), float3(0.0f,0.663f,1.0f)};
const float segment = 1.0f / 3.0f;
float wrapped = factor - floor(factor);
int idx = int(wrapped / segment) % 3;
return mix(colors[idx], colors[(idx + 1) % 3], fract(factor / segment));
}
inline float4 evalHexagonFamily(float2 fragCoord, constant CursorEffectUniforms &u, bool isRainbow) {
float duration = max(u.cursorTiming.w, 1e-4f);
float baseProgress = metal::clamp((u.timing.x - u.cursorTiming.x) / duration, 0.0f, 1.0f);
if (baseProgress >= 1.0f) return float4(0.0f);
float invResY = 1.0f / u.resolution.y, scale = 2.0f * invResY, aaWidth = scale;
float2 normOffset = u.resolution.xy * invResY;
float2 currentPos = u.currentCursor.xy * scale - normOffset, previousPos = u.previousCursor.xy * scale - normOffset;
float2 currentSize = u.currentCursor.zw * scale, previousSize = u.previousCursor.zw * scale;
float2 p = fragCoord * scale - normOffset, halfCurrentSize = currentSize * 0.5f;
float2 currentCenter = currentPos + float2(halfCurrentSize.x, -halfCurrentSize.y);
if (sdfRectangle(p, currentCenter, halfCurrentSize) <= 0.0f) return float4(0.0f);
CursorQuad currQuad = makeQuad(currentPos, currentSize), prevQuad = makeQuad(previousPos, previousSize);
float2 selector = step(float2(0.0f), currentPos - previousPos);
float2 c1, c2, c3, c4, p1, p2, p3;
selectAllCorners(currQuad, selector, c1, c2, c3, c4);
selectTrailCorners(prevQuad, selector, p1, p2, p3);
float eased = easeOutCubic(baseProgress), easedDouble = easeOutCubic(min(baseProgress * 2.0f, 1.0f));
float sdfHex = sdfHexagon(p, mix(p1, c1, eased), mix(p2, c2, easedDouble), c2, c4, c3, mix(p3, c3, easedDouble));
float alpha = 1.0f - smoothstep(-aaWidth, aaWidth, sdfHex);
if (alpha <= 0.0f) return float4(0.0f);
float3 baseColor;
if (isRainbow) {
float t = u.timing.x;
float plasma = (sin(p.x * 10.0f + t) + sin(p.y * 10.0f + t * 4.5f) + sin((p.x + p.y) * 10.0f + t * 0.5f) + sin(length(p) * 10.0f + t * 2.0f)) * 0.25f;
float3 rainbow = float3(0.5f + 0.5f * sin(plasma * 6.28f), 0.5f + 0.5f * sin(plasma * 6.28f + 2.09f), 0.5f + 0.5f * sin(plasma * 6.28f + 4.18f));
float2 previousCenter = previousPos + float2(previousSize.x * 0.5f, -previousSize.y * 0.5f);
baseColor = rainbow * (1.0f - safeSmoothstep0(distance(currentCenter, previousCenter), distance(p, currentCenter)));
} else {
baseColor = evalGradientPalette(((p.y + 1.0f) * 0.5f) * sin(u.timing.x));
}
return overColor(float4(0.0f), metal::clamp(saturateRGB(baseColor, 1.8f), 0.0f, 1.0f), alpha);
}
fragment float4 cursor_effect_comet(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
float2 fragCoord = toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y);
float age = (u.timing.x - u.cursorTiming.x) / max(u.cursorTiming.w, 1e-4f);
float2 head = rectCenter(u.currentCursor), from = rectCenter(u.previousCursor);
if (age < 0.0f || age >= 1.0f || distance(head, from) < u.currentCursor.z * 1.5f) return float4(0.0f);
float2 tail = mix(from, head, easeOutCubic(age)), axis = head - tail;
float along = metal::clamp(dot(fragCoord - tail, axis) / max(dot(axis, axis), 1e-4f), 0.0f, 1.0f);
float d = length(fragCoord - (tail + axis * along));
float radius = max(u.currentCursor.w * 0.42f * mix(0.2f, 1.0f, along), 1.0f);
float core = 1.0f - smoothstep(radius * 0.35f, radius, d);
float glow = exp(-(d * d) / (radius * radius * 5.0f)) * 0.55f;
float strength = metal::clamp((core + glow) * along * (1.0f - age), 0.0f, 1.0f);
return overColor(float4(0.0f), mix(u.currentCursorColor.rgb, float3(1.0f), 0.25f * core), strength);
}
fragment float4 cursor_effect_frozen(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalBlazeFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, float3(0.502f, 0.98f, 1.0f), float3(0.0f, 0.0f, 1.0f), true, false);
}
fragment float4 cursor_effect_blaze(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalBlazeFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, saturateRGB(u.currentCursorColorLinear.rgb, 1.5f), saturateRGB(u.currentCursorColorAccentLinear.rgb, 1.5f), true, false);
}
fragment float4 cursor_effect_blaze_tapered(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalBlazeFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, u.currentCursorColorLinear.rgb, u.currentCursorColorAccentLinear.rgb, true, true);
}
fragment float4 cursor_effect_blaze_no_trail(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalBlazeFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, u.currentCursorColorLinear.rgb, u.currentCursorColorAccentLinear.rgb, false, false);
}
fragment float4 cursor_effect_gradient(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalHexagonFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, false);
}
fragment float4 cursor_effect_rainbow(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
return evalHexagonFamily(toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), u, true);
}
fragment float4 cursor_effect_sweep(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
float2 fragCoord = toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), res = u.resolution.xy;
float progress = metal::clamp((u.timing.x - u.cursorTiming.x) / max(u.cursorTiming.w, 1e-4f), 0.0f, 1.0f);
if (progress >= 1.0f) return float4(0.0f);
float2 vu = normCoord(fragCoord, 1.0f, res);
float4 curr = float4(normCoord(u.currentCursor.xy, 1.0f, res), normCoord(u.currentCursor.zw, 0.0f, res));
float4 prev = float4(normCoord(u.previousCursor.xy, 1.0f, res), normCoord(u.previousCursor.zw, 0.0f, res));
float2 centerCC = rectCenter(curr), centerCP = rectCenter(prev);
if (sdfRectangle(vu, centerCC, curr.zw * 0.5f) <= 0.0f) return float4(0.0f);
if (distance(centerCC, centerCP) <= curr.w * 1.5f) return float4(0.0f);
const float trailLength = 0.5f;
float shrinkFactor = easeOutCubic(progress);
float2 delta = abs(centerCC - centerCP);
float isStraight = max(step(delta.y, 0.001f), step(delta.x, 0.001f));
float topFlag = startVertexFactor(curr.xy, prev.xy), bottomFlag = 1.0f - topFlag;
float2 v0 = float2(curr.x + curr.z * topFlag, curr.y - curr.w), v1 = float2(curr.x + curr.z * bottomFlag, curr.y);
float2 v2Full = float2(prev.x + curr.z * bottomFlag, prev.y), v3Full = float2(prev.x + curr.z * topFlag, prev.y - prev.w);
float sdfDiag = sdfParallelogram(vu, v0, v1, mix(mix(v1, v2Full, trailLength), v1, shrinkFactor), mix(mix(v0, v3Full, trailLength), v0, shrinkFactor));
float2 minCenter = min(centerCP, centerCC), maxCenter = max(centerCP, centerCC);
float2 animSize = mix(mix(curr.zw, (maxCenter - minCenter) + curr.zw, trailLength), curr.zw, shrinkFactor);
float2 animCenter = mix(mix(centerCC, (minCenter + maxCenter) * 0.5f, trailLength), centerCC, shrinkFactor);
float sdfTrail = mix(sdfDiag, sdfRectangle(vu, animCenter, animSize * 0.5f), isStraight);
return overColor(float4(0.0f), u.currentCursorColorLinear.rgb, antialias(sdfTrail, 2.0f, res.y));
}
inline float durationFromDot(float dotVal, float lead, float side, float trail) {
float isLead = step(0.5f, dotVal), isSide = step(-0.5f, dotVal) * (1.0f - isLead);
return mix(mix(trail, side, isSide), lead, isLead);
}
inline float easeOutCirc(float x) { float t = x - 1.0f; return sqrt(max(0.0f, 1.0f - t * t)); }
fragment float4 cursor_effect_warp(CursorVertexOut in [[stage_in]], constant CursorEffectUniforms &u [[buffer(0)]]) {
float2 fragCoord = toFragCoord(in.position, u.viewportOrigin.xy, u.resolution.y), res = u.resolution.xy;
float duration = max(u.cursorTiming.w, 1e-4f), baseProgress = u.timing.x - u.cursorTiming.x;
if (baseProgress < 0.0f || baseProgress >= duration - 0.001f) return float4(0.0f);
float2 vu = normCoord(fragCoord, 1.0f, res);
float4 curr = float4(normCoord(u.currentCursor.xy, 1.0f, res), normCoord(u.currentCursor.zw, 0.0f, res));
float4 prev = float4(normCoord(u.previousCursor.xy, 1.0f, res), normCoord(u.previousCursor.zw, 0.0f, res));
float2 centerCC = rectCenter(curr), centerCP = rectCenter(prev);
if (sdfRectangle(vu, centerCC, curr.zw * 0.5f) <= 0.0f) return float4(0.0f);
if (distance(centerCC, centerCP) <= curr.w * 1.5f) return float4(0.0f);
float2 ccHalf = float2(curr.z * 0.45f, curr.w * 0.5f), cpHalf = float2(prev.z * 0.45f, prev.w * 0.5f);
float2 cc_tl = centerCC + float2(-ccHalf.x, ccHalf.y), cc_tr = centerCC + float2(ccHalf.x, ccHalf.y);
float2 cc_bl = centerCC + float2(-ccHalf.x, -ccHalf.y), cc_br = centerCC + float2(ccHalf.x, -ccHalf.y);
float2 cp_tl = centerCP + float2(-cpHalf.x, cpHalf.y), cp_tr = centerCP + float2(cpHalf.x, cpHalf.y);
float2 cp_bl = centerCP + float2(-cpHalf.x, -cpHalf.y), cp_br = centerCP + float2(cpHalf.x, -cpHalf.y);
float durTrail = duration, durLead = duration * 0.2f, durSide = (durLead + durTrail) * 0.5f;
float2 s = sign(centerCC - centerCP);
float dotTL = dot(float2(-1.0f, 1.0f), s), dotTR = dot(float2(1.0f, 1.0f), s);
float dotBL = dot(float2(-1.0f, -1.0f), s), dotBR = dot(float2(1.0f, -1.0f), s);
float movingRight = step(0.5f, s.x), movingLeft = step(0.5f, -s.x);
float durRightRail = durationFromDot((dotTR + dotBR) * 0.5f, durLead, durSide, durTrail);
float durLeftRail = durationFromDot((dotTL + dotBL) * 0.5f, durLead, durSide, durTrail);
float finalDurTL = mix(durationFromDot(dotTL, durLead, durSide, durTrail), durLeftRail, movingLeft);
float finalDurBL = mix(durationFromDot(dotBL, durLead, durSide, durTrail), durLeftRail, movingLeft);
float finalDurTR = mix(durationFromDot(dotTR, durLead, durSide, durTrail), durRightRail, movingRight);
float finalDurBR = mix(durationFromDot(dotBR, durLead, durSide, durTrail), durRightRail, movingRight);
float2 v_tl = mix(cp_tl, cc_tl, easeOutCirc(metal::clamp(baseProgress / max(finalDurTL, 1e-4f), 0.0f, 1.0f)));
float2 v_tr = mix(cp_tr, cc_tr, easeOutCirc(metal::clamp(baseProgress / max(finalDurTR, 1e-4f), 0.0f, 1.0f)));
float2 v_br = mix(cp_br, cc_br, easeOutCirc(metal::clamp(baseProgress / max(finalDurBR, 1e-4f), 0.0f, 1.0f)));
float2 v_bl = mix(cp_bl, cc_bl, easeOutCirc(metal::clamp(baseProgress / max(finalDurBL, 1e-4f), 0.0f, 1.0f)));
float shapeAlpha = antialias(sdfConvexQuad(vu, v_tl, v_tr, v_br, v_bl), mix(0.0f, 1.0f, abs(s.x) * abs(s.y)), res.y);
return overColor(float4(0.0f), u.currentCursorColorLinear.rgb, u.currentCursorColorLinear.a * shapeAlpha);
}
"""#
}
