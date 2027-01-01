import AppKit
import QuartzCore

/// A wave of light sweeps across nine cubes. Core Animation runs each pass independently
/// of the compile counter, including while the card changes size.
final class ShaderWave {
    let layer = CALayer()
    private var cubes: [CAShapeLayer] = []
    private var running = false
    private static let palette: [(UInt32, UInt32)] = [
        (0xbafff4, 0x37cfff), (0xe2dbff, 0x967aff), (0xbbeaff, 0x589cff), (0xafffe3, 0x37e1cc)
    ]
    private var direction = Double.random(in: 0..<(2 * .pi))
    private var wavesUntilPulse = Int.random(in: 4...8)

    init() {
        layer.bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
        // Back to front. The top carries both side faces so all three move as one.
        for row in 0..<3 {
            for column in 0..<3 {
                let top = face([(0, 12), (6.5, 16), (13, 12), (6.5, 8)],
                               color: row == column ? 0x66dcff : 0x699eff)
                top.addSublayer(face([(0, 12), (6.5, 8), (6.5, 0), (0, 4)], color: 0x317ddc))
                top.addSublayer(face([(6.5, 8), (13, 12), (13, 4), (6.5, 0)], color: 0x494bb2))
                top.position = CGPoint(x: 22 + 7.5 * CGFloat(column - row),
                                       y: 26.5 - 4.5 * CGFloat(column + row))
                layer.addSublayer(top)
                cubes.append(top)
            }
        }
    }

    private func face(_ points: [(CGFloat, CGFloat)], color: UInt32) -> CAShapeLayer {
        let shape = CAShapeLayer()
        shape.frame = CGRect(x: 0, y: 0, width: 13, height: 16)
        let path = CGMutablePath()
        path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        path.closeSubpath()
        shape.path = path
        shape.fillColor = OverlayView.color(color)
        return shape
    }

    func layout(in frame: CGRect, scale: CGFloat) {
        let k = frame.width / layer.bounds.width
        layer.position = CGPoint(x: frame.midX, y: frame.midY)
        layer.setAffineTransform(CGAffineTransform(scaleX: k, y: k))
        for cube in cubes {
            cube.contentsScale = scale * k
            cube.sublayers?.forEach { $0.contentsScale = scale * k }
        }
    }

    func start(in card: OverlayCardView) {
        // A hide cancels the transaction too. Don't restart after it, or double up if
        // another show interrupted the fade and the previous wave is still in flight.
        guard card.shown, !running, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        running = true

        let pulse = wavesUntilPulse == 0
        wavesUntilPulse = pulse ? Int.random(in: 5...9) : wavesUntilPulse - 1
        direction += Double.random(in: (.pi / 3)...(5 * .pi / 3))
        let dx = cos(direction), dy = sin(direction)
        let span = abs(dx) + abs(dy)
        let sweep = pulse ? 0 : Double.random(in: 0.62...0.92)
        let duration = pulse ? 0.92 : Double.random(in: 0.94...1.25)
        let (peak, trail): (UInt32, UInt32) = pulse ? (0xffffff, 0x79faff) : Self.palette.randomElement()!
        let crest = OverlayView.color(peak), afterglow = OverlayView.color(trail)
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        let now = layer.convertTime(CACurrentMediaTime(), from: nil)

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak card] in
            self?.running = false
            if let card { self?.start(in: card) }
        }
        for (index, cube) in cubes.enumerated() {
            // Project the grid onto the wave direction and normalize the first/last
            // corners to 0 and 1, so a diagonal pass takes as long as a straight one.
            let distance = Double(index % 3 - 1) * dx + Double(index / 3 - 1) * dy
            let delay = sweep * (distance + span) / (2 * span)
            let lift = CAKeyframeAnimation(keyPath: "transform.translation.y")
            lift.values = [0, pulse ? 9 : Double.random(in: 5...8.5), 0]
            lift.keyTimes = [0, 0.44, 1]
            lift.timingFunctions = [ease, ease]
            let light = CAKeyframeAnimation(keyPath: "fillColor")
            let base = cube.fillColor!
            light.values = [base, crest, afterglow, base]
            light.keyTimes = [0, 0.44, 0.74, 1]
            for animation in [lift, light] {
                animation.beginTime = now + delay
                animation.duration = duration
            }
            cube.add(lift, forKey: "lift")
            cube.add(light, forKey: "light")
        }
        CATransaction.commit()
    }
}
