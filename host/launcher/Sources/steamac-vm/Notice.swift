import AppKit
import QuartzCore

/// A short notice over the picture, near the bottom (FX overlay colors, like the GPU-idle card):
/// a symbol, a title, a line of detail and an optional link, for `duration` seconds. Used after a
/// game closes ("Closed unexpectedly? Report…", main.swift) and when a game starts while the Mac
/// is low on memory. Never takes mouse events except on its link; when hidden it is `isHidden`
/// with every animation removed.
final class NoticeCardView: NSView {
    private let card = CALayer()
    private let symbol = CALayer()
    private let titleLayer = CATextLayer()
    private let detailLayer = CATextLayer()
    private let linkLayer = CATextLayer()
    private var title = ""
    private var detail = ""
    private var linkTitle: String?
    private var symbolName = "info.circle.fill"
    private var tint: UInt32 = 0x66c0f4
    private var onLink: (() -> Void)?
    private var hideWork: DispatchWorkItem?
    private(set) var shown = false
    private var fading = false
    /// Shown or hidden: the window re-decides the Mac cursor over the link.
    var onVisibilityChange: (() -> Void)?

    var currentTitle: String { title }
    /// The link, in view coordinates; empty when there is none.
    var linkFrame: CGRect {
        linkTitle != nil && onLink != nil && shown ? linkLayer.frame.offsetBy(dx: card.frame.minX, dy: card.frame.minY) : .zero
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        autoresizingMask = [.width, .height]
        card.backgroundColor = OverlayView.color(0x171a21, 0.9)
        card.borderWidth = 1
        card.shadowColor = OverlayView.color(0x000000)
        card.shadowOpacity = 0.5
        card.shadowOffset = CGSize(width: 0, height: -2)
        symbol.contentsGravity = .resizeAspect
        for t in [titleLayer, detailLayer, linkLayer] {
            t.alignmentMode = .left
            t.truncationMode = .end
            t.isWrapped = false
            card.addSublayer(t)
        }
        card.addSublayer(symbol)
        layer!.addSublayer(card)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, let superview else { return nil }
        return linkFrame.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard linkFrame.contains(convert(event.locationInWindow, from: nil)) else { return }
        log("notice: \"\(linkTitle ?? "")\" clicked (\(title))")
        let action = onLink
        hide()
        action?()
    }

    override func resetCursorRects() {
        if !linkFrame.isEmpty { addCursorRect(linkFrame, cursor: .pointingHand) }
    }

    override var isOpaque: Bool { false }

    // MARK: showing

    /// Show (or replace) the notice for `duration` seconds; `link` with `action` adds a link.
    func show(symbol name: String, tint: UInt32, title: String, detail: String, link: String? = nil,
              duration: TimeInterval, action: (() -> Void)? = nil) {
        symbolName = name
        self.tint = tint
        self.title = title
        self.detail = detail
        linkTitle = link
        onLink = action
        log("notice: \(title) — \(detail)")
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        needsLayout = true
        guard !shown || fading else {
            layoutSubtreeIfNeeded()
            onVisibilityChange?()
            return
        }
        shown = true
        fading = false
        isHidden = false
        layoutSubtreeIfNeeded()
        let rise = CABasicAnimation(keyPath: "position.y")
        rise.fromValue = card.position.y - 12
        rise.toValue = card.position.y
        rise.duration = 0.3
        rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
        card.add(rise, forKey: "rise")
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            animator().alphaValue = 1
        }
        onVisibilityChange?()
    }

    /// Fade out (0.25 s), then hide and drop every animation.
    func hide() {
        hideWork?.cancel()
        hideWork = nil
        guard shown, !fading else { return }
        shown = false
        fading = true
        window?.invalidateCursorRects(for: self)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.fading = false
            guard !self.shown else { return }
            self.isHidden = true
            self.onLink = nil
            for l in [self.layer!, self.card, self.symbol, self.titleLayer, self.detailLayer, self.linkLayer] { l.removeAllAnimations() }
            self.onVisibilityChange?()
        })
    }

    /// True when hidden and idle (no layer animations running).
    var isIdle: Bool {
        isHidden && [layer!, card, symbol, titleLayer, detailLayer, linkLayer].allSatisfy { ($0.animationKeys() ?? []).isEmpty }
    }

    // MARK: layout

    private var scaleFactor: CGFloat { max(0.85, min(1.6, min(bounds.width / 1280, bounds.height / 800))) }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        let k = scaleFactor
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let t = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14 * k, weight: .semibold), .foregroundColor: OverlayView.color(0xeef3f7)])
        let d = NSAttributedString(string: detail, attributes: [
            .font: NSFont.systemFont(ofSize: 12 * k, weight: .regular), .foregroundColor: OverlayView.color(0x9aa6b2)])
        let link = (linkTitle != nil && onLink != nil) ? NSAttributedString(string: linkTitle!, attributes: [
            .font: NSFont.systemFont(ofSize: 13 * k, weight: .semibold), .foregroundColor: OverlayView.color(0x66c0f4),
            .underlineStyle: NSUnderlineStyle.single.rawValue]) : nil
        let pad = 16 * k, icon = 22 * k, gap = 12 * k
        let textWidth = ceil(max(t.size().width, d.size().width)) + 2
        let linkWidth = link.map { ceil($0.size().width) + 2 } ?? 0
        let linkSpace = link == nil ? 0 : gap + 6 * k + linkWidth
        let width = min(b.width - 32, pad + icon + gap + textWidth + linkSpace + pad)
        let height = 56 * k
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [layer!, card, symbol, titleLayer, detailLayer, linkLayer] { l.contentsScale = scale }
        card.frame = CGRect(x: (b.width - width) / 2, y: (b.height * 0.1).rounded(), width: width, height: height).integral
        card.cornerRadius = 14 * k
        card.shadowRadius = 18 * k
        card.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: card.cornerRadius, cornerHeight: card.cornerRadius, transform: nil)
        card.borderColor = OverlayView.color(tint, 0.3)
        symbol.frame = CGRect(x: pad, y: (height - icon) / 2, width: icon, height: icon)
        symbol.contents = NoticeCardView.symbolImage(symbolName, tint: tint, points: icon, scale: scale)
        let textX = pad + icon + gap
        let textW = max(0, width - textX - pad - linkSpace)
        titleLayer.frame = CGRect(x: textX, y: height / 2 + 1 * k, width: textW, height: 19 * k)
        detailLayer.frame = CGRect(x: textX, y: height / 2 - 17 * k, width: textW, height: 16 * k)
        linkLayer.frame = link == nil ? .zero : CGRect(x: width - pad - linkWidth, y: (height - 18 * k) / 2, width: linkWidth, height: 18 * k)
        titleLayer.string = t
        detailLayer.string = d
        linkLayer.string = link
        linkLayer.isHidden = link == nil
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    private static func symbolImage(_ name: String, tint: UInt32, points: CGFloat, scale: CGFloat) -> CGImage? {
        let config = NSImage.SymbolConfiguration(pointSize: points * 0.82, weight: .semibold)
            .applying(.init(paletteColors: [NSColor(cgColor: OverlayView.color(tint)) ?? .white]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
        var rect = CGRect(x: 0, y: 0, width: points * scale, height: points * scale)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: NSAffineTransform(transform: AffineTransform(scale: scale))])
    }
}
