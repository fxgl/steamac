import CFrameGeneration
import Foundation

/// Says whether enabled frame generation really works for the focused game, and if not, why:
/// under the setting, in the log and, for what the player can change, briefly in the window title.
final class FrameGenerationMonitor: ObservableObject {
    static let shared = FrameGenerationMonitor()

    @Published private(set) var text: String?
    var onProblem: ((String) -> Void)?
    private var candidate = FXFrameGenState.idle
    private var seen = 0
    private var reported: (state: FXFrameGenState, full: Bool) = (.idle, false)
    /// Loading screens and engine changes pass through several states.
    private static let settle = 3

    /// Main thread, once a second while a game has a generator.
    func update(_ status: FXFrameGenStatus) {
        // Paused or behind a loading screen: keep the last word.
        guard status.state != .idle else { return }
        seen = status.state == candidate ? seen + 1 : 1
        candidate = status.state
        guard seen >= Self.settle else { return }
        let text = Self.describe(status)
        if self.text != text { self.text = text }
        // "On" says little by itself: with the GPU busy most generated frames may be skipped.
        let full = status.shown > status.fps * 1.6
        guard reported != (status.state, full) else { return }
        let newState = reported.state != status.state
        reported = (status.state, full)
        log("frame generation: \(Self.name(status.state)), game \(Int(status.fps.rounded())) FPS, "
            + "screen \(Int(status.shown.rounded())) FPS, limit \(Int(status.limit)) FPS")
        guard newState else { return }
        if status.state == .tooFast || status.state == .format || status.state == .failed { onProblem?(text) }
    }

    func stopped() {
        candidate = .idle
        reported = (.idle, false)
        seen = 0
        if text != nil { text = nil }
    }

    private static func name(_ state: FXFrameGenState) -> String {
        switch state {
        case .on: return "on"
        case .tooFast: return "off, the game is too fast"
        case .tooSlow: return "off, the game is too slow"
        case .format: return "off, picture format not supported"
        case .failed: return "off, MetalFX failed"
        case .bypassed: return "off in VR"
        default: return "idle"
        }
    }

    static func describe(_ status: FXFrameGenStatus) -> String {
        let fps = Int(status.fps.rounded())
        switch status.state {
        case .on: return String(localized: "Frame generation is on: the game draws \(fps) FPS, the screen shows \(Int(status.shown.rounded())).")
        case .tooFast: return String(localized: "Frame generation is off: the game draws \(fps) FPS, this screen has room for up to \(Int(status.limit)).")
        case .tooSlow: return String(localized: "Frame generation is off: the game draws fewer than 8 FPS.")
        case .format: return String(localized: "Frame generation is off: the game's picture format is not supported.")
        case .bypassed: return String(localized: "Frame generation is off in VR.")
        default: return String(localized: "Frame generation is off: MetalFX could not start.")
        }
    }
}
