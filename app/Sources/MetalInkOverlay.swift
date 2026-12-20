import AppKit
import CoreGraphics
import Foundation
import Metal
import simd

/// Vertex layout shared with BlueSki's clean-room runtime-compiled Metal ink shader.
struct InkVertex: Equatable, Sendable {
    var position: SIMD2<Float>
    var uv: SIMD2<Float>
    var color: SIMD4<Float>
}

/// Pure, GPU-independent geometry builder for translucent SDF ink strokes & ripple quads.
enum InkStrokeGeometry {
    /// Convert normalized 0..1000 screen points into NDC (`[-1, 1]`, y-up).
    static func toNDC(normX: Float, normY: Float) -> SIMD2<Float> {
        SIMD2<Float>(
            (normX / 500.0) - 1.0,
            1.0 - (normY / 500.0)
        )
    }

    /// Build a ribbon quad-strip (6 triangle vertices per segment) with smooth edge UVs.
    static func buildStrokeVertices(
        points: [SIMD2<Float>],
        halfWidthNDC: Float,
        color: SIMD4<Float>
    ) -> [InkVertex] {
        guard points.count >= 2, halfWidthNDC > 0 else { return [] }
        var out: [InkVertex] = []
        out.reserveCapacity((points.count - 1) * 6)
        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let delta = b - a
            let len = simd_length(delta)
            guard len > 1e-5 else { continue }
            let normal = SIMD2<Float>(-delta.y / len, delta.x / len) * halfWidthNDC
            let v0 = InkVertex(position: a + normal, uv: SIMD2(0, 1), color: color)
            let v1 = InkVertex(position: a - normal, uv: SIMD2(0, -1), color: color)
            let v2 = InkVertex(position: b + normal, uv: SIMD2(1, 1), color: color)
            let v3 = InkVertex(position: b - normal, uv: SIMD2(1, -1), color: color)
            out.append(contentsOf: [v0, v1, v2, v2, v1, v3])
        }
        return out
    }

    /// Build a fullscreen quad for radial SDF glow rendering (`uv` spans `[-1, 1]`).
    static func radialGlowQuad(color: SIMD4<Float>) -> [InkVertex] {
        [
            InkVertex(position: SIMD2(-1, 1), uv: SIMD2(-1, 1), color: color),
            InkVertex(position: SIMD2(-1, -1), uv: SIMD2(-1, -1), color: color),
            InkVertex(position: SIMD2(1, 1), uv: SIMD2(1, 1), color: color),
            InkVertex(position: SIMD2(1, 1), uv: SIMD2(1, 1), color: color),
            InkVertex(position: SIMD2(-1, -1), uv: SIMD2(-1, -1), color: color),
            InkVertex(position: SIMD2(1, -1), uv: SIMD2(1, -1), color: color)
        ]
    }
}

/// Clean-room Apple Metal renderer compiling original lightweight SDF shaders at runtime
/// (zero bundled proprietary `.metallib` or copied shader assets). Gracefully falls back if
/// Metal is unavailable (e.g. headless CI/VM).
final class MetalInkSurface: @unchecked Sendable {
    static let shared = MetalInkSurface()

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct InkVertex {
        float2 position;
        float2 uv;
        float4 color;
    };

    struct RasterOut {
        float4 position [[position]];
        float2 uv;
        float4 color;
    };

    vertex RasterOut blueski_ink_vertex(uint vid [[vertex_id]], const device InkVertex *verts [[buffer(0)]]) {
        RasterOut out;
        out.position = float4(verts[vid].position, 0.0, 1.0);
        out.uv = verts[vid].uv;
        out.color = verts[vid].color;
        return out;
    }

    fragment float4 blueski_stroke_fragment(RasterOut in [[stage_in]]) {
        float edge = clamp(1.0 - abs(in.uv.y), 0.0, 1.0);
        float alpha = smoothstep(0.0, 0.45, edge) * in.color.a;
        return float4(in.color.rgb * alpha, alpha);
    }

    fragment float4 blueski_glow_fragment(RasterOut in [[stage_in]]) {
        float r = length(in.uv);
        float ring = exp(-pow((r - 0.56) * 6.5, 2.0));
        float halo = clamp(1.0 - r, 0.0, 1.0) * 0.22;
        float alpha = clamp((ring * 0.85 + halo), 0.0, 1.0) * in.color.a;
        return float4(in.color.rgb * alpha, alpha);
    }
    """

    private let lock = NSLock()
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let strokePipeline: MTLRenderPipelineState?
    private let glowPipeline: MTLRenderPipelineState?
    private var cachedGlowImage: CGImage?

    var isAvailable: Bool {
        device != nil && queue != nil && strokePipeline != nil && glowPipeline != nil
    }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        self.device = device
        self.queue = device?.makeCommandQueue()
        guard let device, let lib = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vFn = lib.makeFunction(name: "blueski_ink_vertex"),
              let sFn = lib.makeFunction(name: "blueski_stroke_fragment"),
              let gFn = lib.makeFunction(name: "blueski_glow_fragment") else {
            self.strokePipeline = nil
            self.glowPipeline = nil
            return
        }
        func makePipeline(fragment: MTLFunction) -> MTLRenderPipelineState? {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vFn
            desc.fragmentFunction = fragment
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].rgbBlendOperation = .add
            desc.colorAttachments[0].alphaBlendOperation = .add
            desc.colorAttachments[0].sourceRGBBlendFactor = .one
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: desc)
        }
        self.strokePipeline = makePipeline(fragment: sFn)
        self.glowPipeline = makePipeline(fragment: gFn)
    }

    /// Render a reusable GPU-shaded SDF glow ring sprite for click/action ripples.
    func renderGlowImage(size: Int = 96, color: SIMD4<Float> = SIMD4(0.32, 0.85, 1.0, 0.92)) -> CGImage? {
        if size == 96, let cached = lock.withLock({ cachedGlowImage }) {
            return cached
        }
        let img = renderVertices(
            InkStrokeGeometry.radialGlowQuad(color: color),
            width: size,
            height: size,
            useGlowShader: true
        )
        if size == 96, let img {
            lock.withLock { cachedGlowImage = img }
        }
        return img
    }

    func renderStrokeImage(pointsNorm: [SIMD2<Float>], width: Int, height: Int, halfWidthNDC: Float = 0.035, color: SIMD4<Float> = SIMD4(0.32, 0.85, 1.0, 0.90)) -> CGImage? {
        let ndc = pointsNorm.map { InkStrokeGeometry.toNDC(normX: $0.x, normY: $0.y) }
        let verts = InkStrokeGeometry.buildStrokeVertices(points: ndc, halfWidthNDC: halfWidthNDC, color: color)
        return renderVertices(verts, width: width, height: height, useGlowShader: false)
    }

    private func renderVertices(_ verts: [InkVertex], width: Int, height: Int, useGlowShader: Bool) -> CGImage? {
        guard !verts.isEmpty, width >= 8, height >= 8,
              let device, let queue,
              let pipeline = useGlowShader ? glowPipeline : strokePipeline else {
            return nil
        }
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        guard let tex = device.makeTexture(descriptor: texDesc),
              let cmd = queue.makeCommandBuffer() else {
            return nil
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setRenderPipelineState(pipeline)
        verts.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                enc.setVertexBytes(base, length: raw.count, index: 0)
            }
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: verts.count)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                tex.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        let cfData = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
