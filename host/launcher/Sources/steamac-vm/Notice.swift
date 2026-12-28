import AppKit
import QuartzCore

/// A short notice over the picture, near the bottom (FX overlay colors, like the GPU-idle card):
/// a symbol, a title, a line of detail and an optional link, for `duration` seconds. Used after a
/// game launches or closes, or for low memory and disk space (main.swift). Never takes mouse
/// events except on its link; when hidden it is `isHidden` with every animation removed.
final class NoticeCardView: OverlayCardView {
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
    private var engineAppID: Int?

    var currentTitle: String { title }
    var currentDetail: String { detail }
    /// The link, in view coordinates; empty when there is none.
    override var linkFrame: CGRect {
        linkTitle != nil && onLink != nil && shown ? linkLayer.frame.offsetBy(dx: card.frame.minX, dy: card.frame.minY) : .zero
    }

    init(frame: NSRect) {
        super.init(frame: frame, fillAlpha: 0.9)
        symbol.contentsGravity = .resizeAspect
        addTextLayers([titleLayer, detailLayer, linkLayer])
        card.addSublayer(symbol)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        guard linkFrame.contains(convert(event.locationInWindow, from: nil)) else { return }
        log("notice: \"\(linkTitle ?? "")\" clicked (\(title))")
        let action = onLink
        hide()
        action?()
    }

    // MARK: showing

    /// Informational only: don't displace a warning or a Report… link, or queue for later.
    func showGameEngine(appid: Int, title: String, path: GuestGraphicsPath, driver: LauncherSettings.VulkanDriver) {
        guard isHidden else { return }
        let engine = path.displayName(driver: driver)
        show(symbol: path.symbol, tint: 0x66c0f4, title: title,
             detail: String(localized: "Graphics engine: \(engine)", comment: "Game launch notice; the reported graphics engine"),
             duration: 4)
        engineAppID = appid
    }

    /// The title and engine belong to the run that just ended; a warning may have replaced them.
    func hideGameEngine(appid: Int) {
        if engineAppID == appid { hide() }
    }

    /// Show (or replace) the notice for `duration` seconds; `link` with `action` adds a link.
    func show(symbol name: String, tint: UInt32, title: String, detail: String, link: String? = nil,
              duration: TimeInterval, action: (() -> Void)? = nil) {
        engineAppID = nil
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
        if shown {
            layoutSubtreeIfNeeded()
            onVisibilityChange?()
            return
        }
        showCard {
            let rise = CABasicAnimation(keyPath: "position.y")
            rise.fromValue = card.position.y - 12
            rise.toValue = card.position.y
            rise.duration = 0.3
            rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
            card.add(rise, forKey: "rise")
        }
    }

    func hide() {
        engineAppID = nil
        hideWork?.cancel()
        hideWork = nil
        guard shown else { return }
        hideCard { [weak self] in self?.onLink = nil }
        window?.invalidateCursorRects(for: self)
    }

    // MARK: layout

    override func layout() {
        super.layout()
        let b = bounds
        let k = scaleFactor
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let t = styledText(title, size: 14, weight: .semibold, color: 0xeef3f7)
        let d = styledText(detail, size: 12, weight: .regular, color: 0x9aa6b2)
        let link = onLink == nil ? nil : linkTitle.map(linkText)
        let pad = 16 * k, icon = 22 * k, gap = 12 * k
        let textWidth = ceil(max(t.size().width, d.size().width)) + 2
        let linkWidth = link.map { ceil($0.size().width) + 2 } ?? 0
        let linkSpace = link == nil ? 0 : gap + 6 * k + linkWidth
        let width = min(b.width - 32, pad + icon + gap + textWidth + linkSpace + pad)
        let height = 56 * k
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in [layer!, card, symbol, titleLayer, detailLayer, linkLayer] { l.contentsScale = scale }
        placeCard(CGRect(x: (b.width - width) / 2, y: (b.height * 0.1).rounded(), width: width, height: height).integral)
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
