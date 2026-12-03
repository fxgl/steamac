import AppKit
import Metal
import QuartzCore

/// Boot / shutdown overlay: Core Animation layers over the Metal view, on an animated backdrop
/// (BootBackdrop). The app icon and name, the stage title, a bar with the stage detail and
/// percent under it, and (booting) where the start is: Virtual Machine → SteamOS → Steam.
/// A boot opens with an intro: a core of light, the star field warping into streaks, then at
/// `introHit` a flash, a shockwave and a jolt as the logo lands, a glint across it, and the text
/// and bar in turn. When Steam is ready the logo rushes forward as the overlay fades. Reduce
/// Motion keeps a still backdrop and no intro. Never takes mouse events (hitTest → nil); when
/// hidden it is `isHidden` with every animation removed and no display link, so it costs
/// nothing per frame.
final class OverlayView: NSView {
    private let background = CAGradientLayer()
    private let backdrop = BootBackdrop()
    private let icon = CALayer()
    private let iconMask = CALayer()
    private let iconGlint = CAGradientLayer()
    private let wordmark = CATextLayer()
    private let wordmarkMask = CATextLayer()
    private let wordmarkGlint = CAGradientLayer()
    private let titleLayer = CATextLayer()
    private let percentLayer = CATextLayer()
    private let detailLayer = CATextLayer()
    private let footer = CATextLayer()
    private let track = CALayer()
    /// Clips the fill to the track; the track itself does not clip, so its glow shows.
    private let trackClip = CALayer()
    private let fill = CAGradientLayer()
    /// The failure layout (detail centred under the title) is in place.
    private var laidOutFailed = false
    /// Boot steps: a dot, a halo around the current one and a label each, lines between them.
    private let stepDots = (0..<3).map { _ in CALayer() }
    private let stepHalo = CALayer()
    private let stepLabels = (0..<3).map { _ in CATextLayer() }
    private let stepLines = (0..<2).map { _ in CALayer() }
    private var state = ProgressState()
    /// The intro ran for this boot (reset when the boot ends, so a reboot plays it again).
    private var introPlayed = false
    private var introStart: CFTimeInterval?
    private var exitStart: CFTimeInterval?
    private var displayLink: CADisplayLink?
    private var clockStart = CACurrentMediaTime()
    private var lastTick: CFTimeInterval?
    private var travel: Float = 0
    private(set) var shown = false
    private var fading = false
    /// Called with the new `shown` value when the overlay starts showing / starts fading out.
    var onVisibilityChange: ((Bool) -> Void)?
    /// Progress bar track, in view coordinates (self-test pixel checks).
    var barFrame: CGRect { track.frame }
    /// --selftest-overlay: the fill (moving from -0.28 w to w while indeterminate) is clipped to the track.
    var fillClippedToTrack: Bool { fill.superlayer === trackClip && trackClip.masksToBounds && trackClip.frame == track.bounds }
    var currentTitle: String { state.title }

    /// Seconds from the start of the intro to the flash the logo lands in.
    static let introHit: CFTimeInterval = 1.4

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

    /// The app icon, when running from the .app (a bare dev binary would show a generic icon).
    static var appIcon: NSImage? { Bundle.main.bundlePath.hasSuffix(".app") ? NSApp.applicationIconImage : nil }

    /// Boot step of a stage: 0 the VM, 1 SteamOS (kernel to services), 2 Steam; nil when not booting.
    static func bootStep(_ s: ProgressState) -> Int? {
        guard s.phase == .boot, s.stageId != "boot-failed" else { return nil }
        switch s.stageId {
        case "vm": return 0
        case "kernel", "provision", "init", "systemd", "shrink": return 1
        default: return 2
        }
    }

    private static let stepTitles = [String(localized: "Virtual Machine"), String(localized: "SteamOS"), String(localized: "Steam")]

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
        icon.contentsGravity = .resizeAspect
        icon.mask = iconMask
        iconMask.contentsGravity = .resizeAspect
        icon.addSublayer(iconGlint)
        wordmark.mask = wordmarkMask
        wordmark.addSublayer(wordmarkGlint)
        for glint in [iconGlint, wordmarkGlint] {
            glint.colors = [OverlayView.color(0xffffff, 0), OverlayView.color(0xffffff, 0.75), OverlayView.color(0xffffff, 0)]
            glint.startPoint = CGPoint(x: 0, y: 0.5)
            glint.endPoint = CGPoint(x: 1, y: 0.5)
            glint.transform = CATransform3DMakeRotation(-.pi / 8, 0, 0, 1)
            glint.opacity = 0
        }

        for t in [wordmark, wordmarkMask, titleLayer, percentLayer, detailLayer, footer] + stepLabels {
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
        let layers: [CALayer] = [background, backdrop.layer, icon, wordmark, titleLayer, track, percentLayer, detailLayer, footer]
            + stepLines + [stepHalo] + stepDots + stepLabels
        for l in layers { layer!.addSublayer(l) }
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isOpaque: Bool { false }

    // MARK: visibility

    /// Fade in (0.4 s) and start the ambient animations.
    func show(animated: Bool = true) {
        guard !shown || fading else { return }
        shown = true
        onVisibilityChange?(true)
        fading = false
        exitStart = nil
        for l in layer!.sublayers! { l.removeAnimation(forKey: "launch") }
        isHidden = false
        apply(state, animated: false)
        if !introPlayed && state.phase == .boot && ["vm", "kernel", "provision"].contains(state.stageId) {
            introPlayed = true
            if !OverlayView.reduceMotion { playIntro() }
        }
        startAnimations()
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.4
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }
    }

    /// Fade out (0.6 s), then hide and drop every animation. `launch`: Steam is ready, so the
    /// fade is the exit (stars streak, the logo rushes forward, the light whites out).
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
            exitStart = CACurrentMediaTime()
            let z = CABasicAnimation(keyPath: "transform.scale")
            z.fromValue = 1
            z.toValue = 2.6
            z.duration = 0.6
            z.timingFunction = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.75, 0.6)
            z.fillMode = .forwards
            z.isRemovedOnCompletion = false
            icon.add(z, forKey: "launch")
            // Everything but the logo clears out first.
            let out = CABasicAnimation(keyPath: "opacity")
            out.fromValue = 1
            out.toValue = 0
            out.duration = 0.22
            out.fillMode = .forwards
            out.isRemovedOnCompletion = false
            for l in [wordmark, titleLayer, track, percentLayer, detailLayer, footer, stepHalo] + stepDots + stepLabels + stepLines {
                l.add(out, forKey: "launch")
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
            && ([layer!] + layer!.sublayers! + track.sublayers! + [iconGlint, wordmarkGlint])
                .allSatisfy { ($0.animationKeys() ?? []).isEmpty }
    }

    private func startAnimations() {
        let h = CABasicAnimation(keyPath: "transform.scale")
        h.fromValue = 0.7
        h.toValue = 1.25
        h.duration = 1.3
        h.autoreverses = true
        h.repeatCount = .infinity
        h.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        stepHalo.add(h, forKey: "pulse")
        updateIndeterminate()
        startBackdrop()
    }

    private func stopAnimations() {
        stopBackdrop()
        introStart = nil
        exitStart = nil
        fill.removeAllAnimations()
        iconGlint.removeAllAnimations()
        wordmarkGlint.removeAllAnimations()
        for l in [layer!] + layer!.sublayers! { l.removeAllAnimations() }
    }

    // MARK: backdrop

    private func startBackdrop() {
        guard backdrop.available else { return }
        if OverlayView.reduceMotion {
            backdrop.draw(backdropUniforms(at: CACurrentMediaTime(), settled: true))
            return
        }
        guard displayLink == nil else { return }
        lastTick = nil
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
        let u = backdropUniforms(at: now, settled: false)
        travel += Float(now - (lastTick ?? now)) * (0.025 + u.warp * 1.8)
        lastTick = now
        backdrop.draw(u)
    }

    private static func ease(_ x: Double) -> Double { let t = max(0, min(1, x)); return t * t * (3 - 2 * t) }

    /// The backdrop at `now`: the intro's warp, flash, shockwave and core, or the ambient state
    /// (`settled`: no intro or exit, for still frames and captures).
    private func backdropUniforms(at now: CFTimeInterval, settled: Bool) -> BootBackdrop.Uniforms {
        var u = BootBackdrop.Uniforms()
        let k = Float(max(1, bounds.height))
        u.center = SIMD2(Float(icon.position.x - bounds.midX) / k, Float(icon.position.y - bounds.midY) / k)
        u.time = Float(settled ? 12 : now - clockStart)
        u.travel = settled ? 0.37 : travel
        u.progress = Float(state.phase == .boot ? state.fraction : 0)
        var warp = 0.0, flash = 0.0, ring = 0.0, core = 1.0, reveal = 1.0
        if !settled, let start = introStart {
            let e = now - start, hit = OverlayView.introHit
            if e < hit {
                core = 0.1 + 1.5 * OverlayView.ease(e / hit)
                warp = pow(max(0, (e - 0.3) / (hit - 0.3)), 2.2)
            } else {
                core = 1 + 0.6 * max(0, 1 - (e - hit) / 0.9)
                warp = max(0, 1 - (e - hit) / 0.35)
                flash = 1.1 * exp(-(e - hit) * 9)
                ring = (e - hit) < 1.4 ? (e - hit) / 1.4 : 0
            }
            reveal = OverlayView.ease((e - hit + 0.4) / 1.6)
        }
        if !settled, let exit = exitStart {
            let x = min(1, (now - exit) / 0.6)
            warp = max(warp, x * x)
            flash = max(flash, x * x * x * 0.8)
        }
        u.warp = Float(warp)
        u.flash = Float(flash)
        u.ring = Float(ring)
        u.core = Float(core) + 0.5 * u.progress
        u.reveal = Float(reveal)
        return u
    }

    // MARK: intro

    /// The boot intro (about 2.6 s). Every layer ends at its model value, which captures render.
    private func playIntro() {
        let k = scaleFactor
        let t0 = CACurrentMediaTime()
        let hit = OverlayView.introHit
        introStart = t0
        travel = 0
        func anim(_ layer: CALayer, _ key: String, _ path: String, values: [Any], times: [NSNumber]? = nil,
                  at delay: CFTimeInterval, for duration: CFTimeInterval, curve: CAMediaTimingFunctionName = .easeOut) {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values
            a.keyTimes = times
            a.beginTime = t0 + delay
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: curve)
            a.fillMode = .backwards
            layer.add(a, forKey: key)
        }
        // The logo lands in the flash: in from large with an overshoot, and the frame jolts.
        anim(icon, "intro", "transform.scale", values: [1.9, 0.94, 1.02, 1], times: [0, 0.45, 0.75, 1], at: hit - 0.08, for: 0.75)
        anim(icon, "intro-fade", "opacity", values: [0, 1], at: hit - 0.08, for: 0.12, curve: .linear)
        let jolt = [CATransform3DIdentity, CATransform3DMakeScale(1.05, 1.05, 1),
                    CATransform3DConcat(CATransform3DMakeScale(1.02, 1.02, 1), CATransform3DMakeTranslation(3 * k, -2 * k, 0)),
                    CATransform3DConcat(CATransform3DMakeScale(1.01, 1.01, 1), CATransform3DMakeTranslation(-2 * k, 1 * k, 0)),
                    CATransform3DIdentity].map { NSValue(caTransform3D: $0) }
        anim(layer!, "intro-jolt", "sublayerTransform", values: jolt, times: [0, 0.12, 0.35, 0.6, 1], at: hit, for: 0.55)
        // The name tightens into place; glints sweep across the icon and the name.
        anim(wordmark, "intro", "transform.scale.x", values: [1.5, 1], at: hit + 0.12, for: 1.0, curve: .easeOut)
        anim(wordmark, "intro-fade", "opacity", values: [0, 1], at: hit + 0.12, for: 0.6)
        for (glint, host, delay) in [(iconGlint, icon, hit + 0.35), (wordmarkGlint, wordmark, hit + 0.6)] {
            let w = host.bounds.width
            anim(glint, "glint", "position.x", values: [-w * 0.4, w * 1.4], at: delay, for: 0.85, curve: .easeInEaseOut)
            anim(glint, "glint-fade", "opacity", values: [1, 1], at: delay, for: 0.85, curve: .linear)
        }
        // Then the title, the bar and the steps rise in turn.
        for (i, group) in [[titleLayer], [track, percentLayer, detailLayer], stepDots + stepLabels + stepLines + [stepHalo], [footer]]
            .enumerated() {
            let at = hit + 0.55 + Double(i) * 0.12
            for l in group {
                anim(l, "intro", "position.y", values: [l.position.y - 14 * k, l.position.y], at: at, for: 0.6)
                anim(l, "intro-fade", "opacity", values: [0, 1], at: at, for: 0.5)
            }
        }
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
        if failed != laidOutFailed { needsLayout = true }
        // A failure's detail is the reason: centred under the title, not beside a percent.
        detailLayer.alignmentMode = failed ? .center : .left
        percentLayer.string = attributed(s.indeterminate || failed ? "" : "\(Int((s.fraction * 100).rounded(.down)))%",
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
            if shown {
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
        for l in [layer!] + layer!.sublayers! + [trackClip, fill, iconGlint, wordmarkGlint, wordmarkMask] { l.contentsScale = scale }
        background.frame = b
        backdrop.layer.frame = b
        backdrop.layer.drawableSize = CGSize(width: max(1, b.width * scale * BootBackdrop.resolution),
                                             height: max(1, b.height * scale * BootBackdrop.resolution))

        // Column, top to bottom: icon, name, title, bar, detail | percent, steps. The logo sits
        // above the middle, where the backdrop's light comes from.
        let iconSize = 112 * k
        let barWidth = min(460 * k, b.width * 0.72)
        let barHeight = max(3, 4 * k)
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
        let name = attributed("FX STEAM LAUNCHER", size: 18 * k, weight: .bold, color: OverlayView.color(0xffffff), kern: 8 * k)
        wordmark.string = name
        wordmark.frame = CGRect(x: 0, y: titleLayer.frame.maxY + 34 * k, width: b.width, height: 26 * k)
        wordmarkMask.string = name
        wordmarkMask.frame = wordmark.bounds
        wordmarkGlint.bounds = CGRect(x: 0, y: 0, width: 90 * k, height: wordmark.bounds.height * 3)
        wordmarkGlint.position = CGPoint(x: -200 * k, y: wordmark.bounds.midY)
        let image = OverlayView.appIcon?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        icon.contents = image
        iconMask.contents = image
        icon.isHidden = image == nil
        icon.frame = CGRect(x: b.midX - iconSize / 2, y: wordmark.frame.maxY + 22 * k, width: iconSize, height: iconSize)
        iconMask.frame = icon.bounds
        iconGlint.bounds = CGRect(x: 0, y: 0, width: iconSize * 0.35, height: iconSize * 2)
        iconGlint.position = CGPoint(x: -iconSize, y: iconSize / 2)
        detailLayer.frame = CGRect(x: track.frame.minX, y: track.frame.minY - 24 * k, width: barWidth - 70 * k, height: 18 * k)
        percentLayer.frame = CGRect(x: track.frame.maxX - 70 * k, y: track.frame.minY - 24 * k, width: 70 * k, height: 18 * k)
        laidOutFailed = state.stageId == "boot-failed"
        if laidOutFailed {
            detailLayer.frame = CGRect(x: 40 * k, y: track.frame.minY - 6 * k, width: b.width - 80 * k, height: 18 * k)
        }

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
                                   color: OverlayView.color(0x5c6670), kern: 0.6 * k)
        footer.frame = CGRect(x: 0, y: 22 * k, width: b.width, height: 18 * k)
        CATransaction.commit()
        apply(state, animated: false)
        if shown { startAnimations() }
    }

    /// Render the overlay (model values, the settled backdrop) into a context at `scale` pixels per point.
    func renderImage(scale: CGFloat, under background: CGImage?) -> CGImage? {
        let w = Int(bounds.width * scale), h = Int(bounds.height * scale)
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background { ctx.draw(background, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        if !isHidden && alphaValue > 0 {
            ctx.saveGState()
            ctx.setAlpha(alphaValue)
            let backdropImage = backdrop.snapshot(backdropUniforms(at: CACurrentMediaTime(), settled: true),
                                                  width: max(1, w / 2), height: max(1, h / 2))
            if let backdropImage { ctx.draw(backdropImage, in: CGRect(x: 0, y: 0, width: w, height: h)) }
            ctx.scaleBy(x: scale, y: scale)
            layer!.render(in: ctx)
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}
