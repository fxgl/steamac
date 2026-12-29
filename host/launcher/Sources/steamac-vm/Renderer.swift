import CKrun
import CFrameGeneration
import Foundation
import Metal
import MetalFX
import QuartzCore

/// Uploads guest frames into an MTLTexture (swizzled per virtio-gpu format) and draws them
/// aspect-fit into a CAMetalLayer, optionally upscaled by MetalFX (`superResolution`).
/// When a drawable's command buffer completed, read by its presented handler (perf stats).
private final class CompletionTime: @unchecked Sendable {
    var at: CFTimeInterval = 0
}

final class Renderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let linear: MTLSamplerState
    private let nearest: MTLSamplerState
    private(set) var texture: MTLTexture?
    /// Self-test hook: copy the next presented drawable (requires layer.framebufferOnly = false)
    /// and hand back BGRA bytes + size on a Metal completion thread.
    var captureNextDraw: (([UInt8], Int, Int) -> Void)?
    /// Called once, on the main queue, after a drawable has actually reached the screen.
    var onFirstOnScreen: (() -> Void)?
    private var textureGeneration = -1
    private var lastCommandBuffer: MTLCommandBuffer?
    var generationGame: Int? {
        didSet {
            if oldValue != generationGame { deferredDraw = nil }
        }
    }
    var generatingFrames: Bool { generationGame != nil }
    /// Minimum time each new drawable stays on screen (`present(_:afterMinimumDuration:)`), set by
    /// VMView from the guest refresh rate and its screen (`minimumFrameDuration(...)`); 0 = the
    /// next refresh. The guest clock is not phase-locked to the Mac's, so a frame flushed near a
    /// refresh boundary was shown one refresh early or late: a 60 Hz guest on a 120 Hz display
    /// held frames for one, two or three refreshes. Now it holds every frame for two.
    var minimumFrameDuration: CFTimeInterval = 0 {
        didSet { PerfStats.instance.setMinimumFrameDuration(minimumFrameDuration) }
    }
    /// Main thread: drawables presented with a minimum duration and not yet on screen. While one
    /// waits, a new frame is drawn once it is shown instead of blocking the main thread (input)
    /// in nextDrawable: the drawable on screen, the one the compositor is still releasing and a
    /// waiting one already take the layer's three. The texture then holds the newest frame.
    private var queuedPresents = 0
    private var lastQueuedPresent: CFTimeInterval = 0
    private var deferredDraw: (layer: CAMetalLayer, flushedAt: CFTimeInterval?)?
    /// A presented handler can be missed (a window going off screen): after this long the count
    /// is ignored, and a timer draws a deferred frame even if the guest sends no new one.
    private static let presentedHandlerTimeout: CFTimeInterval = 0.1
    private var deferredDrawTimerArmed = false

    /// The whole display refreshes that fit in one guest frame (`refreshInterval`: the screen's
    /// shortest, `NSScreen.minimumRefreshInterval`), less 0.5 ms so a display a little slower
    /// than its nominal rate still shows the frame at that refresh, not the next. Never longer
    /// than a guest frame, so it cannot slow the guest down: 60 Hz on 120 or 240 Hz holds every
    /// frame for 2 or 4 refreshes, on 144 Hz for 2 or 3 as the ratio requires (never 1); 0 when
    /// not even two refreshes fit (60 Hz on a 60 or 100 Hz display: nothing to even out).
    /// `STEAMAC_EVEN_PACING=0` restores presenting at the next refresh.
    static func minimumFrameDuration(guestRefresh: Int, refreshInterval: CFTimeInterval,
                                     environment: [String: String]) -> CFTimeInterval {
        let slack: CFTimeInterval = 0.0005
        guard environment["STEAMAC_EVEN_PACING"] != "0", guestRefresh > 0, refreshInterval > slack else { return 0 }
        let refreshes = ((1 / CFTimeInterval(guestRefresh) + slack) / refreshInterval).rounded(.down)
        return refreshes >= 2 ? refreshes * refreshInterval - slack : 0
    }
    static let layerFormat: MTLPixelFormat = .bgra8Unorm

    /// MetalFX spatial upscaling of the guest frame to its on-screen pixel size whenever that is
    /// larger (Settings > Display, "MetalFX super resolution"); otherwise the plain linear/nearest draw.
    var superResolution = false {
        didSet { if !superResolution { releaseScaler() } }
    }
    /// The MetalFX spatial scaler runs on this Mac's GPU (every Apple silicon Mac).
    static let superResolutionSupported: Bool =
        MTLCreateSystemDefaultDevice().map { MTLFXSpatialScalerDescriptor.supportsDevice($0) } ?? false
    static let frameGenerationSupported: Bool = {
        guard #available(macOS 26, *), let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXFrameInterpolatorDescriptor.supportsDevice(device)
    }()
    /// Scaler + its output texture for the current input format/size -> output size.
    private var scaler: MTLFXSpatialScaler?
    private var upscaled: MTLTexture?
    /// Set after a scaler could not be made (logged once); super resolution then stays off.
    private var scalerFailed = false

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 pos [[position]]; float2 uv; };
    vertex VOut vmain(uint vid [[vertex_id]]) {
        const float2 p[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        const float2 t[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
        VOut o;
        o.pos = float4(p[vid], 0, 1);
        o.uv = t[vid];
        return o;
    }
    fragment float4 fmain(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return float4(tex.sample(s, in.uv).rgb, 1.0);
    }
    """

    init() {
        guard let device = MTLCreateSystemDefaultDevice() else { fatal("no Metal device") }
        self.device = device
        queue = device.makeCommandQueue()!
        do {
            let lib = try device.makeLibrary(source: Renderer.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "vmain")
            desc.fragmentFunction = lib.makeFunction(name: "fmain")
            desc.colorAttachments[0].pixelFormat = Renderer.layerFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatal("Metal pipeline: \(error)")
        }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        linear = device.makeSamplerState(descriptor: sd)!
        sd.minFilter = .nearest; sd.magFilter = .nearest
        nearest = device.makeSamplerState(descriptor: sd)!
    }

    /// Texture pixel format + swizzle presenting the frame bytes as RGB.
    static func textureLayout(for format: UInt32) -> (MTLPixelFormat, MTLTextureSwizzleChannels) {
        switch Int32(format) {
        case KRUN_RESOURCE_FORMAT_B_G_R_A, KRUN_RESOURCE_FORMAT_B_G_R_X:
            return (.bgra8Unorm, MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one))
        case KRUN_RESOURCE_FORMAT_A_R_G_B, KRUN_RESOURCE_FORMAT_X_R_G_B:
            // bytes A R G B -> rgba8 channels r=A g=R b=G a=B
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .green, green: .blue, blue: .alpha, alpha: .one))
        case KRUN_RESOURCE_FORMAT_X_B_G_R, KRUN_RESOURCE_FORMAT_A_B_G_R:
            // bytes X B G R -> r=X g=B b=G a=R
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .alpha, green: .blue, blue: .green, alpha: .one))
        default: // R8G8B8A8 / R8G8B8X8
            return (.rgba8Unorm, MTLTextureSwizzleChannels(red: .red, green: .green, blue: .blue, alpha: .one))
        }
    }

    /// Upload the damaged part of `frame` (everything if the texture is new).
    func upload(_ frame: TakenFrame) {
        let b = frame.buffer
        var full = frame.damage == nil
        if texture == nil || textureGeneration != frame.generation
            || texture!.width != b.width || texture!.height != b.height {
            let (pf, swizzle) = Renderer.textureLayout(for: b.format)
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf, width: b.width, height: b.height, mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = .shared
            td.swizzle = swizzle
            texture = device.makeTexture(descriptor: td)
            textureGeneration = frame.generation
            full = true
        }
        guard let texture else { return }
        let rect: DamageRect
        if full {
            rect = DamageRect(x0: 0, y0: 0, x1: b.width, y1: b.height)
        } else if let r = frame.damage!.clamped(width: b.width, height: b.height) {
            rect = r
        } else {
            return
        }
        // Don't overwrite texels a previous command buffer may still be sampling.
        lastCommandBuffer?.waitUntilCompleted()
        let src = b.ptr.advanced(by: rect.y0 * b.stride + rect.x0 * 4)
        texture.replace(region: MTLRegionMake2D(rect.x0, rect.y0, rect.x1 - rect.x0, rect.y1 - rect.y0),
                        mipmapLevel: 0, withBytes: src, bytesPerRow: b.stride)
    }

    /// Use the window queue so the next upload waits for every reader of the shared scanout.
    func submitCapture(_ encode: (MTLCommandBuffer) -> Void) {
        guard let cb = queue.makeCommandBuffer() else { return }
        encode(cb)
        cb.commit()
        lastCommandBuffer = cb
    }

    func dropTexture() {
        texture = nil
        textureGeneration = -1
        releaseScaler()
    }

    /// Aspect-fit rect of the texture inside a target of `size` (pixels).
    func fitRect(in size: CGSize) -> CGRect {
        guard let t = texture, size.width > 0, size.height > 0 else { return .zero }
        return Renderer.fit(content: CGSize(width: t.width, height: t.height), in: CGRect(origin: .zero, size: size))
    }

    static func fit(content: CGSize, in bounds: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0 else { return bounds }
        let s = min(bounds.width / content.width, bounds.height / content.height)
        let w = content.width * s, h = content.height * s
        return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY + (bounds.height - h) / 2, width: w, height: h)
    }

    private func releaseScaler() {
        scaler = nil
        upscaled = nil
    }

    /// A scaler (and output texture) from `texture` to `width` x `height`, reused while those match.
    private func scaler(for texture: MTLTexture, width: Int, height: Int) -> (MTLFXSpatialScaler, MTLTexture)? {
        if let s = scaler, let out = upscaled, s.inputWidth == texture.width, s.inputHeight == texture.height,
           s.colorTextureFormat == texture.pixelFormat, s.outputWidth == width, s.outputHeight == height {
            return (s, out)
        }
        releaseScaler()
        guard !scalerFailed else { return nil }
        let sd = MTLFXSpatialScalerDescriptor()
        sd.inputWidth = texture.width
        sd.inputHeight = texture.height
        sd.outputWidth = width
        sd.outputHeight = height
        sd.colorTextureFormat = texture.pixelFormat
        sd.outputTextureFormat = Renderer.layerFormat
        sd.colorProcessingMode = .perceptual   // guest scanouts hold sRGB-encoded 8-bit values
        guard Renderer.superResolutionSupported, let s = sd.makeSpatialScaler(device: device) else {
            log("display: MetalFX spatial scaler unavailable on \(device.name); drawing without super resolution")
            scalerFailed = true
            return nil
        }
        guard texture.usage.contains(s.colorTextureUsage) else {
            log("display: MetalFX needs input usage \(s.colorTextureUsage.rawValue), the frame texture has "
                + "\(texture.usage.rawValue); drawing without super resolution")
            scalerFailed = true
            return nil
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.layerFormat, width: width, height: height, mipmapped: false)
        td.usage = s.outputTextureUsage.union(.shaderRead)
        td.storageMode = .private
        guard let out = device.makeTexture(descriptor: td) else { return nil }
        s.outputTexture = out
        s.inputContentWidth = texture.width
        s.inputContentHeight = texture.height
        scaler = s
        upscaled = out
        log("display: MetalFX super resolution \(texture.width)x\(texture.height) -> \(width)x\(height)")
        return (s, out)
    }

    private func encode(into target: MTLTexture, commandBuffer cb: MTLCommandBuffer) {
        // Snap to whole pixels; nearest sampling for exact integer scale factors and for the
        // MetalFX output (already at the viewport's size).
        var source = texture, vp = MTLViewport(), nearestSampling = false
        if let texture {
            let fit = fitRect(in: CGSize(width: target.width, height: target.height))
            vp = MTLViewport(originX: Double(fit.minX.rounded()), originY: Double(fit.minY.rounded()),
                             width: Double(fit.width.rounded()), height: Double(fit.height.rounded()), znear: 0, zfar: 1)
            let sx = vp.width / Double(texture.width), sy = vp.height / Double(texture.height)
            nearestSampling = sx >= 1 && abs(sx - sx.rounded()) < 0.001 && abs(sy - sx) < 0.001
            if superResolution, sx > 1, sy > 1,
               case let (s, out)? = scaler(for: texture, width: Int(vp.width), height: Int(vp.height)) {
                s.colorTexture = texture   // a new frame texture of the same size reuses the scaler
                s.encode(commandBuffer: cb)
                source = out
                nearestSampling = true
            }
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        if let source {
            enc.setViewport(vp)
            enc.setRenderPipelineState(pipeline)
            enc.setFragmentTexture(source, index: 0)
            enc.setFragmentSamplerState(nearestSampling ? nearest : linear, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
    }

    private func deferDraw(to layer: CAMetalLayer, flushedAt timestamp: CFTimeInterval?, by delay: CFTimeInterval) {
        deferredDraw = (layer, timestamp ?? deferredDraw?.flushedAt)
        guard !deferredDrawTimerArmed else { return }
        deferredDrawTimerArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.deferredDrawTimerArmed = false
            if let d = self.deferredDraw { self.draw(to: d.layer, flushedAt: d.flushedAt, again: true) }
        }
    }

    /// Only guest frames have a timestamp (zero if perf stats are off).
    func draw(to layer: CAMetalLayer, flushedAt timestamp: CFTimeInterval? = nil, again: Bool = false) {
        if generatingFrames, timestamp != nil, !again { fx_framegen_scanout_arrived(layer) }
        let paced = minimumFrameDuration > 0
        if paced, queuedPresents >= 1 {
            let waited = CACurrentMediaTime() - lastQueuedPresent
            if waited < Self.presentedHandlerTimeout {
                deferDraw(to: layer, flushedAt: timestamp, by: Self.presentedHandlerTimeout - waited)
                return
            }
            queuedPresents = 0
        }
        if generatingFrames, timestamp != nil {
            // gamescope also repaints for the pointer and overlays: keep to the rate that leaves room for
            // generated frames, always with the newest picture.
            let delay = fx_framegen_scanout_delay(layer)
            if delay > 0 { return deferDraw(to: layer, flushedAt: timestamp, by: delay) }
        }
        deferredDraw = nil
        let flushedAt = timestamp ?? 0
        let perf = flushedAt > 0 ? PerfStats.shared : nil
        let t0 = perf != nil ? CACurrentMediaTime() : 0
        guard layer.drawableSize.width >= 1, layer.drawableSize.height >= 1,
              let cb = queue.makeCommandBuffer() else { return }
        if generatingFrames {
            // Resizes, screenshots and the initial HUD attachment need a native present.
            if timestamp != nil, texture != nil, captureNextDraw == nil, onFirstOnScreen == nil {
                let completed = perf.map { _ in CompletionTime() }
                let presented: ((Double) -> Void)? = completed.map { timing in
                    { at in perf?.presented(at: at, completedAt: timing.at) }
                }
                switch fx_framegen_scanout(layer, cb, minimumFrameDuration, { target in
                    self.encode(into: target, commandBuffer: cb)
                    if let perf, let completed {
                        cb.addCompletedHandler { _ in
                            completed.at = CACurrentMediaTime()
                            perf.rendered(flushedAt: flushedAt)
                        }
                    }
                }, presented) {
                case .taken:
                    cb.commit()
                    lastCommandBuffer = cb
                    return
                case .busy: return deferDraw(to: layer, flushedAt: timestamp, by: 0.004)
                default: break
                }
            } else {
                fx_framegen_invalidate(layer)
            }
        }
        guard let drawable = layer.nextDrawable() else { return }
        if onFirstOnScreen != nil {
            drawable.addPresentedHandler { [weak self] d in
                guard d.presentedTime > 0 else { return }   // dropped, or the window is not on screen yet
                DispatchQueue.main.async {
                    guard let self, let f = self.onFirstOnScreen else { return }
                    self.onFirstOnScreen = nil
                    f()
                }
            }
        }
        if let perf {
            perf.waitedForDrawable(ms: (CACurrentMediaTime() - t0) * 1000)
            // The drawable's real on-screen time against when its rendering completed: a fixed
            // refresh shows it at the next grid refresh, a variable one when it arrives.
            let completed = CompletionTime()
            cb.addCompletedHandler { _ in
                completed.at = CACurrentMediaTime()
                perf.rendered(flushedAt: flushedAt)
            }
            drawable.addPresentedHandler { d in perf.presented(at: d.presentedTime, completedAt: completed.at) }
        }
        encode(into: drawable.texture, commandBuffer: cb)
        if let capture = captureNextDraw, !layer.framebufferOnly {
            captureNextDraw = nil
            let t = drawable.texture
            let w = t.width, h = t.height
            if let buf = device.makeBuffer(length: w * h * 4, options: .storageModeShared),
               let blit = cb.makeBlitCommandEncoder() {
                blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: w, height: h, depth: 1), to: buf, destinationOffset: 0,
                          destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
                blit.endEncoding()
                cb.addCompletedHandler { _ in
                    capture(Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: UInt8.self), count: w * h * 4)), w, h)
                }
            }
        }
        if paced {
            queuedPresents += 1
            lastQueuedPresent = CACurrentMediaTime()
            drawable.addPresentedHandler { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.queuedPresents = max(0, self.queuedPresents - 1)
                    if let d = self.deferredDraw { self.draw(to: d.layer, flushedAt: d.flushedAt) }
                }
            }
            cb.present(drawable, afterMinimumDuration: minimumFrameDuration)
        } else {
            cb.present(drawable)
        }
        cb.commit()
        lastCommandBuffer = cb
    }

    /// Render exactly like `draw(to:)` into an offscreen BGRA texture and read it back
    /// (used by the display self-test to verify swizzles/scaling without screen capture).
    func renderOffscreen(width: Int, height: Int) -> [UInt8] {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Renderer.layerFormat, width: width, height: height, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        let target = device.makeTexture(descriptor: td)!
        let cb = queue.makeCommandBuffer()!
        encode(into: target, commandBuffer: cb)
        cb.commit()
        cb.waitUntilCompleted()
        var out = [UInt8](repeating: 0, count: width * height * 4)
        out.withUnsafeMutableBytes { p in
            target.getBytes(p.baseAddress!, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return out
    }
}
