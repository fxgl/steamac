import AppKit
import QuartzCore

/// A transparent, window-sized overlay with one card. Subclasses lay out the card's
/// content and opt into hit testing only where the game should lose a click.
class OverlayCardView: NSView {
    let card = CALayer()
    private(set) var shown = false
    private var fadeID = 0

    /// The window rechecks whether the Mac cursor is over a link after a show or a completed fade.
    var onVisibilityChange: (() -> Void)?

    var cardFrame: CGRect { card.frame }
    var scaleFactor: CGFloat { max(0.85, min(1.6, min(bounds.width / 1280, bounds.height / 800))) }

    init(frame: NSRect, fillAlpha: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        autoresizingMask = [.width, .height]
        card.backgroundColor = OverlayView.color(0x171a21, fillAlpha)
        card.borderColor = OverlayView.color(0x66c0f4, 0.22)
        card.borderWidth = 1
        card.shadowColor = OverlayView.color(0x000000)
        card.shadowOpacity = 0.5
        card.shadowOffset = CGSize(width: 0, height: -2)
        layer!.addSublayer(card)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }

    /// Cards pass clicks through to the game except over an active link.
    var linkFrame: CGRect { .zero }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, let superview else { return nil }
        let link = linkFrame
        return !link.isEmpty && link.contains(convert(point, from: superview)) ? self : nil
    }

    override func resetCursorRects() {
        let link = linkFrame
        if !link.isEmpty { addCursorRect(link, cursor: .pointingHand) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    func placeCard(_ frame: CGRect, shadowRadius: CGFloat = 18) {
        card.frame = frame
        card.cornerRadius = 14 * scaleFactor
        card.shadowRadius = shadowRadius * scaleFactor
        card.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: card.cornerRadius,
                                 cornerHeight: card.cornerRadius, transform: nil)
    }

    func addTextLayers(_ layers: [CATextLayer], alignment: CATextLayerAlignmentMode = .left) {
        for text in layers {
            text.alignmentMode = alignment
            text.truncationMode = .end
            text.isWrapped = false
            card.addSublayer(text)
        }
    }

    func styledText(_ string: String, size: CGFloat, weight: NSFont.Weight,
                    color: UInt32, digits: Bool = false) -> NSAttributedString {
        let points = size * scaleFactor
        let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: points, weight: weight)
                          : NSFont.systemFont(ofSize: points, weight: weight)
        return NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: OverlayView.color(color)])
    }

    func linkText(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: 13 * scaleFactor, weight: .semibold),
            .foregroundColor: OverlayView.color(0x66c0f4),
            .underlineStyle: NSUnderlineStyle.single.rawValue])
    }

    // The pill's animated fill lives inside its track. Include nested layers when going idle.
    private var allLayers: [CALayer] {
        func collect(_ layer: CALayer) -> [CALayer] {
            [layer] + (layer.sublayers ?? []).flatMap(collect)
        }
        return collect(layer!)
    }

    var isIdle: Bool { isHidden && allLayers.allSatisfy { ($0.animationKeys() ?? []).isEmpty } }

    func showCard(duration: TimeInterval = 0.25, startAnimations: () -> Void = {}) {
        guard !shown else { return }
        shown = true
        isHidden = false
        needsLayout = true
        layoutSubtreeIfNeeded()
        startAnimations()
        if duration > 0 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                animator().alphaValue = 1
            }
        } else {
            alphaValue = 1
        }
        onVisibilityChange?()
    }

    func hideCard(duration: TimeInterval = 0.25, completion: (() -> Void)? = nil) {
        guard shown else { return }
        shown = false
        fadeID += 1
        // A hide interrupted by another show/hide must not finish the newer fade.
        let finish = { [weak self, fadeID] in
            guard let self, !self.shown, self.fadeID == fadeID else { return }
            self.isHidden = true
            self.allLayers.forEach { $0.removeAllAnimations() }
            completion?()
            self.onVisibilityChange?()
        }
        guard duration > 0 else {
            alphaValue = 0
            finish()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            animator().alphaValue = 0
        }, completionHandler: finish)
    }
}

/// Shared by the GPU indicators and the compact boot progress card.
final class OverlaySpinner {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()

    var frame: CGRect { arc.frame }

    func add(to card: CALayer) {
        track.fillColor = nil
        track.strokeColor = OverlayView.color(0xffffff, 0.1)
        arc.fillColor = nil
        arc.strokeColor = OverlayView.color(0x66c0f4)
        arc.lineCap = .round
        arc.strokeEnd = 0.7
        card.addSublayer(track)
        card.addSublayer(arc)
    }

    func layout(in frame: CGRect, lineWidth: CGFloat, scale: CGFloat) {
        let circle = CGPath(ellipseIn: CGRect(origin: .zero, size: frame.size).insetBy(dx: lineWidth / 2, dy: lineWidth / 2),
                            transform: nil)
        for shape in [track, arc] {
            shape.contentsScale = scale
            shape.frame = frame
            shape.path = circle
            shape.lineWidth = lineWidth
        }
    }

    func start() {
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        a.toValue = -2 * Double.pi
        a.duration = 0.9
        a.repeatCount = .infinity
        arc.add(a, forKey: "spin")
    }
}
