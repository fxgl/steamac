import AppKit
import QuartzCore

/// "Game paused" over the VM picture while GamePause has the focused game frozen (the launcher
/// is in the background): the last frame dimmed to 65 % plus a card in the FX overlay style with
/// a pause icon, the game's name (if known) and "Click to resume". Input passes through to the
/// window controller, which swallows the resuming click (WindowController.pointerButton).
/// Style `.sleeping`: "SteamOS is sleeping" with a moon while the guest sleeps (the VM is paused,
/// SuspendController); the controller turns the first click, key or controller button into a wake.
final class PauseOverlayView: OverlayCardView {
    enum Style { case gamePaused, sleeping }

    let style: Style
    private let dim = CALayer()
    private let barLeft = CALayer()
    private let barRight = CALayer()
    private let moon = CAShapeLayer()
    private let titleLayer = CATextLayer()
    private let nameLayer = CATextLayer()
    private let detailLayer = CATextLayer()
    private var name: String?

    static let dimAlpha: CGFloat = 0.35
    /// Steam has usually dimmed its UI already; the frame stays recognisable but clearly asleep.
    static let sleepDimAlpha: CGFloat = 0.55

    init(frame: NSRect, style: Style = .gamePaused) {
        self.style = style
        super.init(frame: frame, fillAlpha: 0.88)
        layer!.insertSublayer(dim, below: card)
        dim.backgroundColor = OverlayView.color(0x000000, style == .sleeping ? PauseOverlayView.sleepDimAlpha : PauseOverlayView.dimAlpha)
        switch style {
        case .gamePaused:
            for b in [barLeft, barRight] {
                b.backgroundColor = OverlayView.color(0x66c0f4)
                card.addSublayer(b)
            }
        case .sleeping:
            moon.fillColor = OverlayView.color(0x66c0f4)
            moon.fillRule = .evenOdd
            card.addSublayer(moon)
        }
        addTextLayers([titleLayer, nameLayer, detailLayer], alignment: .center)
    }

    required init?(coder: NSCoder) { fatalError() }

    var currentName: String? { name }

    func show(gameName: String?) {
        if gameName != name {
            name = gameName
            needsLayout = true
        }
        showCard(duration: 0.2)
    }

    func hide(animated: Bool = true) {
        hideCard(duration: animated ? 0.25 : 0)
    }

    override func layout() {
        super.layout()
        let s = scaleFactor
        let scale = window?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dim.frame = bounds
        let title, detail: NSAttributedString
        switch style {
        case .gamePaused:
            title = styledText(String(localized: "Game paused"), size: 20, weight: .semibold, color: 0xc7d5e0)
            detail = styledText(String(localized: "Click to resume"), size: 12, weight: .regular, color: 0x8f98a0)
        case .sleeping:
            title = styledText(String(localized: "SteamOS is sleeping"), size: 20, weight: .semibold, color: 0xc7d5e0)
            detail = styledText(String(localized: "Click or press a key or controller button to wake it"), size: 12, weight: .regular, color: 0x8f98a0)
        }
        let nameText = name.map { styledText($0, size: 13, weight: .regular, color: 0xc7d5e0) }
        let pad = 22 * s, iconH = 34 * s, gap = 12 * s
        let lines = [title, nameText, detail].compactMap { $0 }
        let maxTextW = min(bounds.width * 0.6, lines.map { ceil($0.size().width) }.max() ?? 0)
        let width = max(220 * s, maxTextW + 2 * pad)
        let height = pad + iconH + gap + lines.reduce(0) { $0 + ceil($1.size().height) + 4 * s } + pad - 4 * s
        card.frame = CGRect(x: (bounds.width - width) / 2, y: (bounds.height - height) / 2, width: width, height: height)
        card.cornerRadius = 12 * s
        card.shadowRadius = 16 * s
        switch style {
        case .gamePaused:
            // Pause icon: two rounded bars, centred at the top.
            let barW = 9 * s
            for (i, b) in [barLeft, barRight].enumerated() {
                b.frame = CGRect(x: width / 2 + (i == 0 ? -barW - 4 * s : 4 * s), y: height - pad - iconH, width: barW, height: iconH)
                b.cornerRadius = 3 * s
            }
        case .sleeping:
            // Crescent moon: a disc minus a smaller disc offset to the upper right.
            moon.frame = CGRect(x: (width - iconH) / 2, y: height - pad - iconH, width: iconH, height: iconH)
            let disc = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: iconH, height: iconH), transform: nil)
            let bite = CGPath(ellipseIn: CGRect(x: iconH * 0.32, y: iconH * 0.26, width: iconH * 0.84, height: iconH * 0.84), transform: nil)
            moon.path = disc.subtracting(bite)
        }
        var y = height - pad - iconH - gap
        for (layer, string) in [(titleLayer, title), (nameLayer, nameText), (detailLayer, detail)] {
            guard let string else {
                layer.string = nil
                layer.frame = .zero
                continue
            }
            let h = ceil(string.size().height)
            y -= h
            layer.string = string
            layer.contentsScale = scale
            layer.frame = CGRect(x: pad, y: y, width: width - 2 * pad, height: h)
            y -= 4 * s
        }
        CATransaction.commit()
    }
}
