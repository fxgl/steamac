import AppKit
import Metal
import QuartzCore

/// Boot / shutdown overlay. The launch effect reveals the wordmark, then fades into the
/// animated backdrop beneath the progress UI. Reduce Motion goes straight to the settled
/// picture. The overlay never takes mouse events and has no display link when hidden.
final class OverlayView: NSView {
    private let background = CAGradientLayer()
    private let backdrop = BootBackdrop()
    private let wordmark = CALayer()
    private let titleLayer = CATextLayer()
    private let percentLayer = CATextLayer()
    private let detailLayer = CATextLayer()
    private let footer = CATextLayer()
    private let track = CALayer()
    /// Clips the fill to the track; the track itself does not clip, so its glow shows.
    private let trackClip = CALayer()
    private let fill = CAGradientLayer()
    /// Boot steps: a dot, a halo around the current one and a label each, lines between them.
    private let stepDots = (0..<3).map { _ in CALayer() }
    private let stepHalo = CALayer()
    private let stepLabels = (0..<3).map { _ in CATextLayer() }
    private let stepLines = (0..<2).map { _ in CALayer() }
    /// Animate containers so the progress layers' own geometry stays stable during layout and updates.
    private let introGroups = (0..<4).map { _ in CALayer() }
    private lazy var progressLayers: [[CALayer]] = [
        [titleLayer], [track, percentLayer, detailLayer], stepLines + [stepHalo] + stepDots + stepLabels, [footer]
    ]
    private lazy var overlayLayers = [layer!, background, backdrop.layer, wordmark, trackClip, fill]
        + introGroups + progressLayers.flatMap { $0 }
    private var state = ProgressState()
    /// The intro ran for this boot (reset when the boot ends, so a reboot plays it again).
    private var introPlayed = false
    private var pendingIntro: BootLaunchLogo.PendingSession?
    private var introSession: BootLaunchLogo.Session?
    private var introStart: CFTimeInterval?
    private var introAppearance: (time: Double?, merge: Float) = (nil, 1)
    private var displayLink: CADisplayLink?
    private let clockStart = CACurrentMediaTime()
    private(set) var shown = false
    private var fading = false
    /// Called with the new `shown` value when the overlay starts showing / starts fading out.
    var onVisibilityChange: ((Bool) -> Void)?
    /// Progress bar track, in view coordinates (self-test pixel checks).
    var barFrame: CGRect { track.frame }
    var wordmarkFrame: CGRect { wordmark.frame }
    /// --selftest-overlay: the fill (moving from -0.28 w to w while indeterminate) is clipped to the track.
    var fillClippedToTrack: Bool { fill.superlayer === trackClip && trackClip.masksToBounds && trackClip.frame == track.bounds }
    var currentTitle: String { state.title }

    static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }

    /// Host Vulkan driver of this boot (VM.start).
    static var vulkanDriver = LauncherSettings.VulkanDriver.moltenvk

    static var gpuFooter: String {
        let gpu = MTLCreateSystemDefaultDevice()?.name ?? "Apple GPU"
        let short = gpu.hasPrefix("Apple ") ? String(gpu.dropFirst(6)) : gpu
        return "SteamOS · Venus → \(vulkanDriver.name) · \(short)"
    }

    /// Boot step of a stage: 0 the VM, 1 SteamOS (kernel to services), 2 Steam; nil when not booting.
    static func bootStep(_ s: ProgressState) -> Int? {
        guard s.phase == .boot, s.stageId != "boot-failed" else { return nil }
        switch s.stageId {
        case "vm": return 0
        case "kernel", "provision", "init", "systemd", "shrink": return 1
        default: return 2
        }
    }

    private static let stepTitles = [String(localized: "Virtual Machine"), "SteamOS", "Steam"]

    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer!.masksToBounds = true
        autoresizingMask = [.width, .height]

        background.colors = [OverlayView.color(0x1b2029), OverlayView.color(0x0b0d12)]
        background.startPoint = CGPoint(x: 0.5, y: 1)
        background.endPoint = CGPoint(x: 0.5, y: 0)
        // Without Metal (no device / shader) the gradient stands in for the backdrop.
        background.isHidden = backdrop.available
        wordmark.contents = BootLaunchLogo.wordmark
        wordmark.contentsGravity = .resize
        wordmark.minificationFilter = .trilinear
        for t in [titleLayer, percentLayer, detailLayer, footer] + stepLabels {
            t.alignmentMode = .center
            t.truncationMode = .end
            t.isWrapped = false
        }
        percentLayer.alignmentMode = .right
        detailLayer.alignmentMode = .left
        track.backgroundColor = OverlayView.color(0xffffff, 0.1)
        trackClip.masksToBounds = true
        fill.colors = [OverlayView.color(0x1a9fff), OverlayView.color(0x66c0f4)]
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        track.addSublayer(trackClip)
        trackClip.addSublayer(fill)
        // The bar glows like the light behind it.
        track.shadowColor = OverlayView.color(0x1a9fff)
        track.shadowOpacity = 0.6
        track.shadowOffset = .zero
        track.masksToBounds = false
        fill.masksToBounds = true
        stepHalo.backgroundColor = OverlayView.color(0x1a9fff, 0.25)
        titleLayer.shadowColor = OverlayView.color(0x000000)
        titleLayer.shadowOpacity = 0.5
        titleLayer.shadowOffset = .zero
        for (group, layers) in zip(introGroups, progressLayers) {
            for l in layers { group.addSublayer(l) }
        }
        for l in [background, backdrop.layer, wordmark] + introGroups { layer!.addSublayer(l) }
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }

    // MARK: visibility

    /// Show the overlay and start a launch intro on the first show of a boot.
    func show(animated: Bool = true) {
        guard !shown || fading else { return }
        shown = true
        onVisibilityChange?(true)
        fading = false
        for group in introGroups { group.removeAnimation(forKey: "launch") }
        isHidden = false
        layoutSubtreeIfNeeded()
        apply(state, animated: false)
        if !introPlayed && state.phase == .boot && ["vm", "kernel", "provision"].contains(state.stageId) {
            introPlayed = true
            if !OverlayView.reduceMotion && !wordmark.bounds.isEmpty,
               let pending = backdrop.prepareIntro(introGeometry) {
                pendingIntro = pending
                setIntroAppearance(at: 0, merge: 0)
                setIntroWaiting(true)
            }
        }
        startAnimations()
        if animated && pendingIntro == nil {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.4
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }
    }

    /// Fade out (0.6 s), then hide and drop every animation. `launch`: Steam is ready, so the
    /// fade is the exit (the progress text clears first).
    func hide(animated: Bool = true, launch: Bool = false, completion: (() -> Void)? = nil) {
        guard shown, !fading else { completion?(); return }
        let finish = { [weak self] in
            guard let self else { return }
            self.fading = false
            guard !self.shown else { return }
            self.isHidden = true
            self.stopAnimations()
            completion?()
        }
        shown = false
        onVisibilityChange?(false)
        if animated && launch && !OverlayView.reduceMotion {
            // Everything but the logo clears out first.
            let out = CABasicAnimation(keyPath: "opacity")
            out.toValue = 0
            out.duration = 0.3
            out.fillMode = .forwards
            out.isRemovedOnCompletion = false
            for group in introGroups {
                out.fromValue = group.presentation()?.opacity ?? group.opacity
                group.add(out, forKey: "launch")
            }
        }
        if animated {
            fading = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.6
                animator().alphaValue = 0
            }, completionHandler: finish)
        } else {
            alphaValue = 0
            finish()
        }
    }

    /// True when hidden and idle (no layer animations running, no backdrop frames).
    var isIdle: Bool {
        isHidden && displayLink == nil
            && pendingIntro == nil && introSession == nil
            && overlayLayers.allSatisfy { ($0.animationKeys() ?? []).isEmpty }
    }

    private func startAnimations() {
        if !OverlayView.reduceMotion {
            let h = CABasicAnimation(keyPath: "transform.scale")
            h.fromValue = 0.7
            h.toValue = 1.25
            h.duration = 1.3
            h.autoreverses = true
            h.repeatCount = .infinity
            h.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            stepHalo.add(h, forKey: "pulse")
        }
        updateIndeterminate()
        startBackdrop()
    }

    private func stopAnimations() {
        stopBackdrop()
        pendingIntro = nil
        introSession = nil
        introStart = nil
        setIntroAppearance(at: nil, merge: 1)
        setIntroWaiting(false)
        for l in overlayLayers { l.removeAllAnimations() }
    }

    // MARK: backdrop

    private func startBackdrop() {
        guard backdrop.available else { return }
        if OverlayView.reduceMotion {
            backdrop.draw(backdropUniforms(at: CACurrentMediaTime(), settled: true))
            return
        }
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopBackdrop() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if let pendingIntro {
            switch pendingIntro.status {
            case .preparing: return
            case .finished(let session):
                self.pendingIntro = nil
                introSession = session
                introStart = session == nil ? nil : now
                setIntroWaiting(false)
                if session == nil { setIntroAppearance(at: nil, merge: 1) }
            }
        }
        let u = backdropUniforms(at: now, settled: false)
        if let start = introStart, let introSession {
            let time = now - start
            if time < BootLaunchLogo.end {
                let frame = BootBackdrop.IntroFrame(session: introSession, geometry: introGeometry, time: time)
                if let merge = backdrop.draw(u, intro: frame) { setIntroAppearance(at: time, merge: merge) }
                return
            }
            self.introStart = nil
            self.introSession = nil
            setIntroAppearance(at: nil, merge: 1)
        }
        backdrop.draw(u)
    }

    private func backdropUniforms(at now: CFTimeInterval, settled: Bool) -> BootBackdrop.Uniforms {
        var u = BootBackdrop.Uniforms()
        let k = Float(max(1, bounds.height))
        u.center = SIMD2(Float(wordmark.position.x - bounds.midX) / k, Float(wordmark.position.y - bounds.midY) / k)
        u.time = Float(settled ? 12 : (now - clockStart) * 2.75)
        u.progress = Float(state.phase == .boot ? state.fraction : 0)
        u.core = 1 + 0.3 * u.progress
        return u
    }

    // MARK: intro

    private var introGeometry: BootLaunchLogo.Geometry {
        let frame = wordmark.frame
        return .init(size: bounds.size,
                     wordmark: CGRect(x: frame.minX - bounds.minX, y: bounds.maxY - frame.maxY,
                                      width: frame.width, height: frame.height))
    }

    private func setIntroWaiting(_ waiting: Bool) {
        guard backdrop.available else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if waiting {
            // Cover the guest while preparing the sim, without presenting the last boot's drawable.
            background.colors = nil
            background.backgroundColor = OverlayView.color(0x000000)
        }
        backdrop.layer.isHidden = waiting
        background.isHidden = !waiting
        CATransaction.commit()
    }

    private func setIntroAppearance(at time: Double?, merge: Float) {
        introAppearance = (time, merge)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if wordmark.opacity != merge { wordmark.opacity = merge }
        let rise = 8 * scaleFactor
        for (i, group) in introGroups.enumerated() {
            let delay = BootLaunchLogo.duration - 0.37 + Double(i) * 0.10
            let fraction = time.map { BootLaunchLogo.ease(($0 - delay) / 0.45) } ?? 1
            let dy = CGFloat(fraction - 1) * rise
            if group.opacity != Float(fraction) { group.opacity = Float(fraction) }
            if group.transform.m42 != dy { group.transform = CATransform3DMakeTranslation(0, dy, 0) }
        }
        CATransaction.commit()
    }

    // MARK: content

    func update(_ s: ProgressState) {
        let wasIndeterminate = state.indeterminate
        state = s
        if s.phase != .boot { introPlayed = false }
        guard shown else { return }
        apply(s, animated: true)
        if wasIndeterminate != s.indeterminate { updateIndeterminate() }
        if OverlayView.reduceMotion && backdrop.available {
            backdrop.draw(backdropUniforms(at: CACurrentMediaTime(), settled: true))
        }
    }

    private var scaleFactor: CGFloat { max(0.55, min(bounds.width / 1280, bounds.height / 800)) }

    private func attributed(_ text: String, size: CGFloat, weight: NSFont.Weight, color: CGColor, kern: CGFloat = 0,
                            monospacedDigits: Bool = false) -> NSAttributedString {
        let font = monospacedDigits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                                    : NSFont.systemFont(ofSize: size, weight: weight)
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .kern: kern])
    }

    private func apply(_ s: ProgressState, animated: Bool) {
        let k = scaleFactor
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.35)
        titleLayer.string = attributed(s.title, size: 24 * k, weight: .semibold, color: OverlayView.color(0xeef3f7))
        detailLayer.string = attributed(s.detail, size: 12.5 * k, weight: .regular, color: OverlayView.color(0x9aa6b2),
                                        monospacedDigits: true)
        let failed = s.stageId == "boot-failed"
        track.isHidden = failed
        // Without a percent, give the detail the full column so long shrink messages fit.
        let showPercent = !s.indeterminate && !failed
        let bar = track.frame
        let detailFrame = CGRect(x: showPercent ? bar.minX : 40 * k, y: bar.minY - (failed ? 6 : 24) * k,
                                 width: showPercent ? max(0, bar.width - 70 * k) : max(0, bounds.width - 80 * k),
                                 height: 18 * k)
        if detailLayer.frame != detailFrame { detailLayer.frame = detailFrame }
        detailLayer.alignmentMode = showPercent ? .left : .center
        percentLayer.string = attributed(showPercent ? "\(Int((s.fraction * 100).rounded(.down)))%" : "",
                                         size: 13 * k, weight: .semibold, color: OverlayView.color(0xc7e6ff), monospacedDigits: true)
        if !s.indeterminate {
            fill.bounds.size.width = track.bounds.width * CGFloat(max(0, min(1, s.fraction)))
        }
        let step = OverlayView.bootStep(s)
        for i in 0..<3 {
            let done = step.map { i < $0 } ?? false, current = step == i
            stepDots[i].isHidden = step == nil
            stepLabels[i].isHidden = step == nil
            stepDots[i].backgroundColor = done || current ? OverlayView.color(0x1a9fff) : OverlayView.color(0xffffff, 0.16)
            stepLabels[i].string = attributed(OverlayView.stepTitles[i], size: 12 * k, weight: current ? .semibold : .regular,
                                              color: current ? OverlayView.color(0xeef3f7) : done ? OverlayView.color(0x9aa6b2)
                                                  : OverlayView.color(0x5c6670))
        }
        for (i, line) in stepLines.enumerated() {
            line.isHidden = step == nil
            line.backgroundColor = (step ?? 0) > i ? OverlayView.color(0x1a9fff, 0.7) : OverlayView.color(0xffffff, 0.1)
        }
        stepHalo.isHidden = step == nil
        if let step { stepHalo.position = stepDots[step].position }
        CATransaction.commit()
    }

    private func updateIndeterminate() {
        fill.removeAnimation(forKey: "indeterminate")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if state.indeterminate {
            fill.bounds.size.width = track.bounds.width * 0.28
            if shown && !OverlayView.reduceMotion {
                let a = CABasicAnimation(keyPath: "position.x")
                a.fromValue = -track.bounds.width * 0.28
                a.toValue = track.bounds.width
                a.duration = 1.4
                a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                fill.add(a, forKey: "indeterminate")
            }
        } else {
            fill.position = CGPoint(x: 0, y: track.bounds.midY)
            fill.bounds.size.width = track.bounds.width * CGFloat(max(0, min(1, state.fraction)))
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let k = scaleFactor
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in overlayLayers { l.contentsScale = scale }
        for group in introGroups {
            group.bounds = b
            group.position = CGPoint(x: b.midX, y: b.midY)
        }
        background.frame = b
        backdrop.layer.frame = b
        backdrop.layer.drawableSize = CGSize(width: max(1, b.width * scale * BootBackdrop.resolution),
                                             height: max(1, b.height * scale * BootBackdrop.resolution))

        // Column, top to bottom: FX wordmark, title, bar, detail | percent, steps.
        let barWidth = min(520 * k, b.width * 0.72)
        let barHeight = max(3, 5 * k)
        let barY = b.midY - 40 * k
        track.frame = CGRect(x: b.midX - barWidth / 2, y: barY, width: barWidth, height: barHeight)
        track.cornerRadius = barHeight / 2
        track.shadowRadius = 8 * k
        trackClip.frame = track.bounds
        trackClip.cornerRadius = barHeight / 2
        fill.cornerRadius = barHeight / 2
        fill.bounds = CGRect(x: 0, y: 0, width: fill.bounds.width, height: barHeight)
        fill.position = CGPoint(x: 0, y: barHeight / 2)
        titleLayer.frame = CGRect(x: 40 * k, y: barY + 22 * k, width: b.width - 80 * k, height: 34 * k)
        titleLayer.shadowRadius = 12 * k
        let wordmarkWidth = barWidth * 1.12
        let wordmarkHeight = wordmarkWidth * CGFloat(BootLaunchLogo.wordmark.height) / CGFloat(BootLaunchLogo.wordmark.width)
        wordmark.frame = CGRect(x: b.midX - wordmarkWidth / 2, y: titleLayer.frame.maxY + 30 * k,
                                width: wordmarkWidth, height: wordmarkHeight)
        percentLayer.frame = CGRect(x: track.frame.maxX - 70 * k, y: track.frame.minY - 24 * k, width: 70 * k, height: 18 * k)

        // Boot steps, under the bar: three labelled dots joined by lines.
        let stepWidth = 150 * k, dot = 9 * k
        let stepsY = track.frame.minY - 80 * k
        for i in 0..<3 {
            let cx = b.midX + CGFloat(i - 1) * stepWidth
            stepDots[i].frame = CGRect(x: cx - dot / 2, y: stepsY, width: dot, height: dot)
            stepDots[i].cornerRadius = dot / 2
            stepLabels[i].frame = CGRect(x: cx - stepWidth / 2, y: stepsY - 24 * k, width: stepWidth, height: 18 * k)
        }
        for (i, line) in stepLines.enumerated() {
            let x0 = stepDots[i].frame.maxX + 8 * k, x1 = stepDots[i + 1].frame.minX - 8 * k
            line.frame = CGRect(x: x0, y: stepsY + dot / 2 - 0.5 * max(1, k), width: x1 - x0, height: max(1, k))
        }
        stepHalo.bounds = CGRect(x: 0, y: 0, width: dot * 2.4, height: dot * 2.4)
        stepHalo.cornerRadius = dot * 1.2

        footer.string = attributed(OverlayView.gpuFooter, size: 11.5 * k, weight: .regular,
                                   color: OverlayView.color(0x8491a4), kern: 0.6 * k)
        footer.frame = CGRect(x: 0, y: 22 * k, width: b.width, height: 18 * k)
        CATransaction.commit()
        apply(state, animated: false)
        if shown { startAnimations() }
    }

    func makeIntroCapture() -> BootBackdrop.IntroCapture? {
        layoutSubtreeIfNeeded()
        return backdrop.introCapture(introGeometry)
    }

    /// Render model values over the settled backdrop, or reproduce a deterministic intro frame.
    func renderImage(scale: CGFloat, under background: CGImage?,
                     intro: (capture: BootBackdrop.IntroCapture, time: Double)? = nil) -> CGImage? {
        let w = Int(bounds.width * scale), h = Int(bounds.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background { ctx.draw(background, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        if !isHidden && alphaValue > 0 {
            ctx.saveGState()
            ctx.setAlpha(alphaValue)
            let snapshot = backdrop.snapshot(backdropUniforms(at: CACurrentMediaTime(), settled: true),
                                             width: max(1, Int(CGFloat(w) * BootBackdrop.resolution)),
                                             height: max(1, Int(CGFloat(h) * BootBackdrop.resolution)), intro: intro)
            if intro != nil && snapshot == nil { return nil }
            if let (image, _) = snapshot { ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h)) }

            let saved = introAppearance
            let wasBackgroundHidden = self.background.isHidden
            let wasBackdropHidden = backdrop.layer.isHidden
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            setIntroAppearance(at: intro?.time, merge: snapshot?.1 ?? 1)
            self.background.isHidden = snapshot != nil
            backdrop.layer.isHidden = true
            ctx.scaleBy(x: scale, y: scale)
            layer!.render(in: ctx)
            setIntroAppearance(at: saved.time, merge: saved.merge)
            self.background.isHidden = wasBackgroundHidden
            backdrop.layer.isHidden = wasBackdropHidden
            CATransaction.commit()
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}
