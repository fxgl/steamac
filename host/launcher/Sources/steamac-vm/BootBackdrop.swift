import Metal
import QuartzCore

/// Shared Metal layer for the launch effect and the ambient glow/ribbons. The soft backdrop
/// and the dot grid render below native resolution; AppKit draws the wordmark and text above.
final class BootBackdrop {
    /// Matches `U` in the shader (8 floats).
    struct Uniforms {
        var res = SIMD2<Float>(1, 1)
        /// The logo, in shader units: origin at the middle, y up, height 1.
        var center = SIMD2<Float>(0, 0)
        var time: Float = 0
        /// Strength of the glow behind the wordmark.
        var core: Float = 1
        var progress: Float = 0
        var padding: Float = 0
    }

    let layer = CAMetalLayer()
    /// Drawable pixels per layer pixel.
    static let resolution: CGFloat = 0.6
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLRenderPipelineState?
    private let launchLogo: BootLaunchLogo?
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
        launchLogo = pipeline != nil ? device.map { BootLaunchLogo(device: $0) } : nil
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.magnificationFilter = .linear
        layer.isHidden = pipeline == nil
    }

    var available: Bool { pipeline != nil }

    func prepareIntro(_ geometry: BootLaunchLogo.Geometry) -> BootLaunchLogo.PendingSession? {
        launchLogo?.prepare(geometry: geometry)
    }

    struct IntroFrame {
        let session: BootLaunchLogo.Session
        let geometry: BootLaunchLogo.Geometry
        let time: Double
    }

    /// Returns the wordmark opacity for the submitted frame, or nil if no drawable was available.
    @discardableResult
    func draw(_ u: Uniforms, intro: IntroFrame? = nil) -> Float? {
        guard intro?.session.ready != false, let pipeline, let queue, let drawable = layer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else { return nil }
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
        let merge = encodeFrame(cmd, pipeline, drawable.texture, u, intro)
        cmd.present(drawable)
        cmd.commit()
        return merge
    }

    final class IntroCapture {
        let session: BootLaunchLogo.Session
        let geometry: BootLaunchLogo.Geometry
        var nextFrame = 0
        var frames = 0
        var cpuTotal = 0.0, cpuPeak = 0.0, gpuTotal = 0.0, gpuPeak = 0.0

        init(session: BootLaunchLogo.Session, geometry: BootLaunchLogo.Geometry) {
            self.session = session
            self.geometry = geometry
        }

        func record(cpu: Double, gpu: Double) {
            frames += 1
            cpuTotal += cpu
            cpuPeak = max(cpuPeak, cpu)
            gpuTotal += gpu
            gpuPeak = max(gpuPeak, gpu)
        }
    }

    func introCapture(_ geometry: BootLaunchLogo.Geometry) -> IntroCapture? {
        guard let session = launchLogo?.capture(geometry: geometry) else { return nil }
        return IntroCapture(session: session, geometry: geometry)
    }

    /// Offscreen composite. Captures advance on fixed 60 Hz ticks, independent of display timing.
    func snapshot(_ u: Uniforms, width: Int, height: Int,
                  intro: (capture: IntroCapture, time: Double)? = nil) -> (CGImage, Float)? {
        guard let pipeline, let device, let queue, width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = .renderTarget
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        func render(_ time: Double?) -> Float? {
            let start = CACurrentMediaTime()
            guard let cmd = queue.makeCommandBuffer() else { return nil }
            let frame = time.flatMap { t in
                intro.map { IntroFrame(session: $0.capture.session, geometry: $0.capture.geometry, time: t) }
            }
            let merge = encodeFrame(cmd, pipeline, texture, u, frame)
            cmd.commit()
            let cpu = CACurrentMediaTime() - start
            cmd.waitUntilCompleted()
            guard cmd.status == .completed else {
                log("overlay: backdrop capture failed: \(String(describing: cmd.error))")
                return nil
            }
            if let time, time <= BootLaunchLogo.duration {
                intro?.capture.record(cpu: cpu, gpu: cmd.gpuEndTime - cmd.gpuStartTime)
            }
            return merge
        }
        if let (capture, time) = intro {
            let frame = Int((time * 60).rounded())
            let endFrame = Int((BootLaunchLogo.duration * 60).rounded())
            while capture.nextFrame < frame && capture.nextFrame <= endFrame {
                guard render(Double(capture.nextFrame) / 60) != nil else { return nil }
                capture.nextFrame += 1
            }
            capture.nextFrame = frame + 1
        }
        guard let merge = render(intro?.time) else { return nil }
        var bytes = Data(count: width * height * 4)
        bytes.withUnsafeMutableBytes { p in
            texture.getBytes(p.baseAddress!, bytesPerRow: width * 4,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return (image, merge)
    }

    private func encodeFrame(_ cmd: MTLCommandBuffer, _ pipeline: MTLRenderPipelineState, _ target: MTLTexture,
                             _ u: Uniforms, _ intro: IntroFrame?) -> Float {
        if let intro, intro.time < BootLaunchLogo.end {
            let opacity = Float(1 - BootLaunchLogo.ease((intro.time - BootLaunchLogo.duration) / BootLaunchLogo.crossfadeDuration))
            if opacity < 1 { encode(cmd, pipeline, target, u) }
            return intro.session.encode(cmd, target, geometry: intro.geometry, time: intro.time, opacity: opacity)
        }
        encode(cmd, pipeline, target, u)
        return 1
    }

    private func encode(_ cmd: MTLCommandBuffer, _ pipeline: MTLRenderPipelineState, _ texture: MTLTexture, _ u: Uniforms) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = u
        u.res = SIMD2(Float(texture.width), Float(texture.height))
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
        float core;
        float progress;
        float padding;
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

    // A low horizon of light: three soft ribbons drifting sideways, each at its own pace so they
    // slide past one another.
    constant float ribbonSpeed[3] = {0.035, 0.150, 0.080};
    constant float ribbonDrift[3] = {0.008, 0.055, 0.025};

    static float3 ribbons(float2 uv, constant U& u) {
        float3 acc = 0.0;
        for (int i = 0; i < 3; i++) {
            float fi = float(i);
            float speed = ribbonSpeed[i];
            float y = -0.50 + 0.06 * fi
                + 0.07 * sin(uv.x * (1.0 + 0.25 * fi) + u.time * speed + fi * 1.9)
                + 0.05 * (fbm(float2(uv.x * 0.8 - u.time * ribbonDrift[i], fi * 3.7)) - 0.5);
            float d = uv.y - y;
            float w = 0.04 + 0.03 * fi;
            float line = exp(-d * d / (w * w * 0.08));
            float halo = exp(-d * d / (w * w * 4.0));
            float grain = 0.75 + 0.5 * fbm(float2(uv.x * 1.6 - u.time * 0.15 * speed, d * 6.0 + fi * 5.0));
            float3 tint = mix(float3(0.10, 0.46, 0.86), float3(0.30, 0.32, 0.78), fi / 2.0);
            acc += tint * (line * 0.125 + halo * 0.033) * grain;
        }
        return acc * (0.8 + 0.3 * u.progress) * smoothstep(1.5, 0.2, abs(uv.x - u.center.x));
    }

    fragment float4 backdrop_fragment(float4 pos [[position]], constant U& u [[buffer(0)]]) {
        float2 uv = (pos.xy - 0.5 * u.res) / u.res.y;
        uv.y = -uv.y;
        float3 col = mix(float3(0.004, 0.005, 0.009), float3(0.012, 0.016, 0.026), smoothstep(-0.55, 0.55, uv.y));
        float2 q = uv - u.center;
        float r = length(q * float2(0.85, 1.0));
        // A wide, soft glow behind the logo; no hot centre.
        col += u.core * (float3(0.03, 0.12, 0.34) * exp(-r * 3.0) * 0.46
                         + float3(0.07, 0.06, 0.22) * exp(-r * 1.2) * 0.07);
        col += ribbons(uv, u);
        col *= 1.0 - 0.55 * dot(uv * float2(0.72, 1.0), uv * float2(0.72, 1.0));
        col *= 1.25;
        col = col * (2.51 * col + 0.03) / (col * (2.43 * col + 0.59) + 0.14);
        // Fine static grain, so the smooth gradients do not band.
        col += (hash21(pos.xy) - 0.5) * 0.008;
        return float4(saturate(col), 1.0);
    }
    """
}
