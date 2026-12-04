import Metal
import QuartzCore

/// Animated light behind the boot overlay (OverlayView), drawn by a Metal fragment shader: a
/// star field that streaks outward while the intro warps, ribbons of light flowing under the
/// logo, a core glow behind it that brightens with progress, and the intro's flash and
/// shockwave. Rendered at reduced resolution (it is soft) and only while OverlayView's display
/// link runs; `snapshot` draws the same picture offscreen for captures.
final class BootBackdrop {
    /// Matches `U` in the shader (12 floats).
    struct Uniforms {
        var res = SIMD2<Float>(1, 1)
        /// The logo, in shader units: origin at the middle, y up, height 1.
        var center = SIMD2<Float>(0, 0)
        var time: Float = 0
        /// Distance the star field has travelled (integrated from `warp`).
        var travel: Float = 0
        /// 0 drift … 1 full streaks.
        var warp: Float = 0
        var flash: Float = 0
        /// Shockwave radius 0 → 1; 0 = none.
        var ring: Float = 0
        var core: Float = 1
        var progress: Float = 0
        /// Ribbons of light, 0 → 1.
        var reveal: Float = 1
    }

    let layer = CAMetalLayer()
    /// Drawable pixels per layer pixel.
    static let resolution: CGFloat = 0.6
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLRenderPipelineState?
    private var hudSuppressed = false

    init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        queue = device?.makeCommandQueue()
        var pipeline: MTLRenderPipelineState?
        if let device {
            do {
                let library = try device.makeLibrary(source: BootBackdrop.shader, options: nil)
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = library.makeFunction(name: "backdrop_vertex")
                desc.fragmentFunction = library.makeFunction(name: "backdrop_fragment")
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                pipeline = try device.makeRenderPipelineState(descriptor: desc)
            } catch {
                log("overlay: boot backdrop shader unavailable: \(error)")
            }
        }
        self.pipeline = pipeline
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.magnificationFilter = .linear
        layer.isHidden = pipeline == nil
    }

    var available: Bool { pipeline != nil }

    func draw(_ u: Uniforms) {
        guard let pipeline, let queue, let drawable = layer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else { return }
        if MetalHUD.loaded && !hudSuppressed {
            drawable.addPresentedHandler { [weak self] drawable in
                guard drawable.presentedTime > 0 else { return }
                DispatchQueue.main.async {
                    guard let self, !self.hudSuppressed else { return }
                    self.hudSuppressed = true
                    // Like the guest layer, wait for libMTLHud to attach and make "off" a change.
                    self.layer.developerHUDProperties = ["mode": "default"]
                    self.layer.developerHUDProperties = ["mode": "off"]
                }
            }
        }
        var u = u
        u.res = SIMD2(Float(layer.drawableSize.width), Float(layer.drawableSize.height))
        encode(cmd, pipeline, drawable.texture, u)
        cmd.present(drawable)
        cmd.commit()
    }

    /// The picture for `u` at `width` x `height` pixels.
    func snapshot(_ u: Uniforms, width: Int, height: Int) -> CGImage? {
        guard let pipeline, let device, let queue, width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc), let cmd = queue.makeCommandBuffer() else { return nil }
        var u = u
        u.res = SIMD2(Float(width), Float(height))
        encode(cmd, pipeline, texture, u)
        cmd.commit()
        cmd.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private func encode(_ cmd: MTLCommandBuffer, _ pipeline: MTLRenderPipelineState, _ texture: MTLTexture, _ u: Uniforms) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = u
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct U {
        float2 res;
        float2 center;
        float time;
        float travel;
        float warp;
        float flash;
        float ring;
        float core;
        float progress;
        float reveal;
    };

    vertex float4 backdrop_vertex(uint vid [[vertex_id]]) {
        float2 p = float2(float((vid << 1) & 2), float(vid & 2));
        return float4(p * 2.0 - 1.0, 0.0, 1.0);
    }

    static float hash21(float2 p) {
        p = fract(p * float2(123.34, 456.21));
        p += dot(p, p + 45.32);
        return fract(p.x * p.y);
    }

    static float vnoise(float2 p) {
        float2 i = floor(p), f = fract(p);
        float a = hash21(i), b = hash21(i + float2(1, 0)), c = hash21(i + float2(0, 1)), d = hash21(i + float2(1, 1));
        float2 w = f * f * (3.0 - 2.0 * f);
        return mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
    }

    static float fbm(float2 p) {
        float v = 0.0, a = 0.5;
        for (int i = 0; i < 4; i++) { v += a * vnoise(p); p = p * 2.03 + float2(1.7, 9.2); a *= 0.5; }
        return v;
    }

    // Stars on four depth layers flying out of the logo; while warping each one stretches into a
    // streak that trails back toward the centre.
    static float3 stars(float2 uv, constant U& u) {
        float2 q = uv - u.center;
        float r = length(q);
        float2 dir = r > 1e-4 ? q / r : float2(0.0, 1.0);
        float2 side = float2(-dir.y, dir.x);
        float3 acc = 0.0;
        for (int l = 0; l < 4; l++) {
            float fl = float(l);
            float depth = fract(u.travel + fl * 0.25);
            float scale = mix(30.0, 1.4, depth);
            float fade = smoothstep(0.0, 0.3, depth) * smoothstep(1.0, 0.82, depth);
            float2 p = q * scale + float2(fl * 37.0, fl * 11.0);
            float2 cell = floor(p);
            float h = hash21(cell + fl * 17.3);
            if (h < 0.9) continue;
            float2 off = float2(hash21(cell + 3.1), hash21(cell + 7.7)) * 0.7 + 0.15;
            float2 f = p - cell - off;
            float along = dot(f, dir), across = dot(f, side);
            float stretch = 1.0 + u.warp * 30.0 * depth;
            along = along < 0.0 ? along / stretch : along * (1.0 + u.warp);
            float d = length(float2(along, across));
            float size = mix(0.02, 0.06, (h - 0.9) / 0.1) * (0.5 + depth);
            float b = smoothstep(size, 0.0, d) * fade;
            float3 tint = mix(float3(0.55, 0.78, 1.0), float3(1.0), (h - 0.9) / 0.1);
            acc += tint * b * (0.2 + 0.9 * depth) * (1.0 + u.warp * 2.5);
        }
        return acc;
    }

    // A horizon of light under the logo: four ribbons, cyan to violet, flowing sideways.
    static float3 ribbons(float2 uv, constant U& u) {
        float3 acc = 0.0;
        for (int i = 0; i < 4; i++) {
            float fi = float(i);
            float speed = 0.16 + 0.06 * fi;
            float y = -0.47 + 0.05 * fi
                + 0.10 * sin(uv.x * (1.2 + 0.3 * fi) + u.time * speed + fi * 1.9)
                + 0.08 * (fbm(float2(uv.x * 0.9 - u.time * 0.05 * (fi + 1.0), fi * 3.7)) - 0.5);
            float d = uv.y - y;
            float w = 0.03 + 0.022 * fi;
            float line = exp(-d * d / (w * w * 0.06));
            float halo = exp(-d * d / (w * w * 3.0));
            float grain = 0.45 + 1.0 * fbm(float2(uv.x * 2.4 - u.time * 0.4 * speed, d * 10.0 + fi * 5.0));
            float3 tint = mix(float3(0.08, 0.62, 1.0), float3(0.36, 0.40, 1.0), fi / 3.0);
            acc += tint * (line * 0.32 + halo * 0.045) * grain;
        }
        return acc * u.reveal * (0.7 + 0.6 * u.progress) * smoothstep(1.4, 0.1, abs(uv.x - u.center.x));
    }

    fragment float4 backdrop_fragment(float4 pos [[position]], constant U& u [[buffer(0)]]) {
        float2 uv = (pos.xy - 0.5 * u.res) / u.res.y;
        uv.y = -uv.y;
        float3 col = mix(float3(0.003, 0.004, 0.008), float3(0.010, 0.015, 0.026), smoothstep(-0.55, 0.55, uv.y));
        float2 q = uv - u.center;
        float r = length(q);
        // Core: a hot centre and a wide bloom behind the logo.
        col += u.core * (float3(0.60, 0.82, 1.0) * 0.0007 / (r * r + 0.003)
                         + float3(0.03, 0.17, 0.48) * exp(-r * 4.5) * 0.55
                         + float3(0.10, 0.08, 0.32) * exp(-r * 1.6) * 0.035);
        col += ribbons(uv, u);
        col += stars(uv, u);
        if (u.ring > 0.0 && u.ring < 1.0) {
            float rr = u.ring * 1.6;
            float fade = pow(1.0 - u.ring, 1.5);
            float ring = exp(-pow((r - rr) * 55.0, 2.0)) * fade;
            float inner = exp(-pow((r - rr * 0.9) * 14.0, 2.0)) * fade * 0.12;
            col += float3(0.50, 0.78, 1.0) * (ring * 1.6 + inner);
        }
        col += u.flash * float3(0.85, 0.93, 1.0) * (1.0 + 2.0 * exp(-r * 3.0));
        col *= 1.0 - 0.62 * dot(uv * float2(0.72, 1.0), uv * float2(0.72, 1.0));
        col *= 1.7;
        col = col * (2.51 * col + 0.03) / (col * (2.43 * col + 0.59) + 0.14);
        // Grain, stronger in the flash, so smooth light does not band.
        col += (hash21(pos.xy + fract(u.time * 7.0) * 91.0) - 0.5) * (0.012 + 0.03 * u.flash);
        return float4(saturate(col), 1.0);
    }
    """
}
