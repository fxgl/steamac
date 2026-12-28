import CoreHaptics
import Foundation
import GameController

/// The guest pad's rumble (`rumble <strong> <weak>` on fx.pad: what SDL and Steam asked the
/// guest's FF_RUMBLE device for) on the driving controller's actuators through GameController's
/// haptics (Core Haptics): the strong (low-frequency) motor on the left handle and the weak
/// (high-frequency) one on the right, as an Xbox pad's motors sit; a controller without separate
/// handles gets the stronger of the two everywhere. Where macOS offers controllers no looping
/// players (macOS 27, #216), one engine plays both motors in pulses. Silent while the VM is
/// paused. Main thread.
final class Rumble {
    private var controller: GCController?
    /// [left, right], [all] or [] (nothing created yet / no haptics / pulses).
    private var motors: [Motor] = []
    /// Replaces motors once the controller refused them a looping player.
    private var pulses: PulseMotor?
    /// The guest's last rumble (strong, weak), 0…65535.
    private(set) var level: (strong: UInt16, weak: UInt16) = (0, 0)
    private var reportedNoHaptics = false
    var paused = false {
        didSet { if paused != oldValue { play() } }
    }

    /// The controller that gets the rumble from now on (nil: none).
    func attach(_ c: GCController?) {
        guard c !== controller else { return }
        for m in motors { m.stop() }
        motors = []
        pulses?.stop()
        pulses = nil
        reportedNoHaptics = false
        controller = c
        play()
    }

    /// The guest's combined rumble, 0…65535 per motor.
    func set(strong: UInt16, weak: UInt16) {
        guard strong != level.strong || weak != level.weak else { return }
        level = (strong, weak)
        play()
    }

    private func play() {
        let strong = paused ? 0 : Float(level.strong) / 65535
        let weak = paused ? 0 : Float(level.weak) / 65535
        if let pulses { return pulses.play(strong: strong, weak: weak) }
        if motors.isEmpty && (strong > 0 || weak > 0) { makeMotors() }
        do {
            switch motors.count {
            case 2: try motors[0].play(strong); try motors[1].play(weak)
            case 1: try motors[0].play(max(strong, weak))
            default: break
            }
        } catch {
            usePulses(after: error)
            pulses?.play(strong: strong, weak: weak)
        }
    }

    /// The left and right handle engines override each other there: one engine for both.
    private func usePulses(after error: Error) {
        for m in motors { m.stop() }
        motors = []
        guard let c = controller, let haptics = c.haptics else { return }
        let locality: GCHapticsLocality = haptics.supportedLocalities.contains(.handles) ? .handles : .default
        log("gamepad: rumble on \(GamepadBridge.logDisplayName(of: c)) in pulses (\(locality.rawValue)): no looping player: \(error.localizedDescription)")
        pulses = PulseMotor { haptics.createEngine(withLocality: locality) }
    }

    private func makeMotors() {
        guard let c = controller else { return }
        guard let haptics = c.haptics else {
            if !reportedNoHaptics {
                log("gamepad: \(GamepadBridge.logDisplayName(of: c)) has no haptics: rumble is not played")
                reportedNoHaptics = true
            }
            return
        }
        let localities = haptics.supportedLocalities
        // Low sharpness for the strong motor, high for the weak one.
        let plan: [(GCHapticsLocality, Float)] = localities.contains(.leftHandle) && localities.contains(.rightHandle)
            ? [(.leftHandle, 0.2), (.rightHandle, 0.8)] : [(.default, 0.5)]
        motors = plan.compactMap { locality, sharpness in
            haptics.createEngine(withLocality: locality).map { Motor(engine: $0, sharpness: sharpness, name: locality.rawValue) }
        }
        log("gamepad: rumble on \(GamepadBridge.logDisplayName(of: c)) (\(plan.map(\.0.rawValue).joined(separator: ", ")))"
            + (motors.count == plan.count ? "" : ": no haptic engine"))
    }
}

/// One actuator group: a looping continuous event whose intensity follows the guest.
private final class Motor {
    private let engine: CHHapticEngine
    private let sharpness: Float
    private let name: String
    private var player: CHHapticAdvancedPatternPlayer?
    private var engineRunning = false
    private var playing = false
    private var reportedError = false

    init(engine: CHHapticEngine, sharpness: Float, name: String) {
        self.engine = engine
        self.sharpness = sharpness
        self.name = name
        // The engine stops on its own (app in the background, idle, controller gone): start over.
        let reset: () -> Void = { [weak self] in
            DispatchQueue.main.async {
                self?.player = nil
                self?.engineRunning = false
                self?.playing = false
            }
        }
        engine.stoppedHandler = { _ in reset() }
        engine.resetHandler = reset
    }

    /// The controller's haptics refused a looping player. The engine is unusable from then on.
    struct NoLoopingPlayer: LocalizedError {
        let reason: Error
        var errorDescription: String? { reason.localizedDescription }
    }

    /// 0…1; 0 stops. Throws only NoLoopingPlayer.
    func play(_ intensity: Float) throws {
        do {
            guard intensity > 0 else {
                if playing { try player?.stop(atTime: CHHapticTimeImmediate) }
                playing = false
                return
            }
            if !engineRunning {
                try engine.start()
                engineRunning = true
            }
            if player == nil {
                let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                ], relativeTime: 0, duration: 30)
                let pattern = try CHHapticPattern(events: [event], parameters: [])
                let p: CHHapticAdvancedPatternPlayer
                do { p = try engine.makeAdvancedPlayer(with: pattern) } catch { throw NoLoopingPlayer(reason: error) }
                p.loopEnabled = true
                p.loopEnd = 30
                player = p
            }
            let control = [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0)]
            try player?.sendParameters(control, atTime: CHHapticTimeImmediate)
            if !playing {
                try player?.start(atTime: CHHapticTimeImmediate)
                try player?.sendParameters(control, atTime: CHHapticTimeImmediate)
                playing = true
            }
        } catch let error as NoLoopingPlayer {
            throw error
        } catch {
            if !reportedError {
                log("gamepad: rumble (\(name)): \(error.localizedDescription)")
                reportedError = true
            }
            player = nil
            engineRunning = false
            playing = false
        }
    }

    func stop() {
        if playing { try? player?.stop(atTime: CHHapticTimeImmediate) }
        engine.stop(completionHandler: nil)
    }
}

/// Both motors on one engine through plain players, which cannot loop: pulses that end on their
/// own, each next one scheduled where the last ends while the level is above 0. A pulse is never
/// cut: stopping one in the middle left an Xbox controller's motors running until it was turned
/// off. Silence is level 0, then the pulse runs out.
private final class PulseMotor {
    private static let length: TimeInterval = 0.5
    /// The next pulse is made this long before the last one ends.
    private static let lead: TimeInterval = 0.15

    private let makeEngine: () -> CHHapticEngine?
    private var engine: CHHapticEngine?
    /// The last pulse made and the one before it, which may still play.
    private var players: [CHHapticPatternPlayer] = []
    /// Engine time the last pulse ends at.
    private var end: TimeInterval = 0
    private var renewal: DispatchWorkItem?
    private var intensity: Float = 0
    private var sharpness: Float = 0
    private var retryAt = DispatchTime(uptimeNanoseconds: 0)
    private var reportedError = false

    init(makeEngine: @escaping () -> CHHapticEngine?) {
        self.makeEngine = makeEngine
    }

    /// 0…1 each; 0 and 0 is silence.
    func play(strong: Float, weak: Float) {
        let level = max(strong, weak)
        // The motors do not turn at low intensities: start above that, up to the same full level.
        intensity = level > 0 ? min(1, 0.15 + 0.85 * level.squareRoot()) : 0
        // Around the pulse's 0.5: 0.2 for the strong motor alone, 0.8 for the weak one, as Motor has them.
        sharpness = level > 0 ? 0.6 * weak / (strong + weak) - 0.3 : 0
        do {
            for p in players { try p.sendParameters(controls, atTime: CHHapticTimeImmediate) }
            if intensity > 0 && renewal == nil { try pulse() }
        } catch { failed(error) }
    }

    private var controls: [CHHapticDynamicParameter] {
        [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0),
         CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: sharpness, relativeTime: 0)]
    }

    private func pulse() throws {
        guard let engine = try runningEngine() else { return }
        let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
        ], relativeTime: 0, duration: Self.length)
        let player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: controls))
        let start = max(engine.currentTime, end)
        try player.start(atTime: start)
        players = players.suffix(1) + [player]
        end = start + Self.length
        let next = DispatchWorkItem { [weak self] in
            guard let self else { return }
            renewal = nil
            guard intensity > 0 else { return }
            do { try pulse() } catch { failed(error) }
        }
        renewal = next
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end - Self.lead - engine.currentTime), execute: next)
    }

    private func runningEngine() throws -> CHHapticEngine? {
        if let engine { return engine }
        guard DispatchTime.now() >= retryAt, let e = makeEngine() else { return nil }
        e.playsHapticsOnly = true
        // The engine stops on its own (app in the background, idle, controller gone): start over.
        let reset: () -> Void = { [weak self, weak e] in
            DispatchQueue.main.async {
                guard let self, let e, self.engine === e else { return }
                self.drop()
            }
        }
        e.stoppedHandler = { _ in reset() }
        e.resetHandler = reset
        try e.start()
        engine = e
        return e
    }

    private func drop() {
        renewal?.cancel()
        renewal = nil
        players = []
        end = 0
        engine = nil
    }

    private func failed(_ error: Error) {
        if !reportedError {
            log("gamepad: rumble in pulses: \(error.localizedDescription)")
            reportedError = true
        }
        drop()
        retryAt = .now() + 1
    }

    func stop() {
        intensity = 0
        for p in players { try? p.sendParameters(controls, atTime: CHHapticTimeImmediate) }
        guard let engine else { return }
        let left = max(0, end - engine.currentTime)
        let playing = players
        drop()
        DispatchQueue.main.asyncAfter(deadline: .now() + left + 0.05) {
            withExtendedLifetime(playing) { engine.stop(completionHandler: nil) }
        }
    }
}
