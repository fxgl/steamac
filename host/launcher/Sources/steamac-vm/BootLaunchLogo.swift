import CLaunchLogo
import Metal
import os

/// The mobile launch effect. Its dot fields render to BootBackdrop's Metal layer; AppKit
/// draws the shared wordmark raster as the cells merge and throughout the ambient animation.
final class BootLaunchLogo {
    static let wordmark = FxLauncherLogoWordmark()
    static let duration = FxLogoSimDuration
    /// How the sparks move (FxLogoSparkStyle); `--overlay-preview` switches it to compare.
    nonisolated(unsafe) static var sparkStyle = SparkStyle.lattice45

    enum SparkStyle: Int32, CaseIterable {
        case lattice45, lattice90, smooth, ragged, gravity
    }
    static let crossfadeDuration = 0.6
    static let end = duration + crossfadeDuration

    static func ease(_ x: Double) -> Double {
        let t = max(0, min(1, x))
        return t * t * (3 - 2 * t)
    }

    struct Geometry {
        var size: CGSize
        /// The wordmark rect in Metal's top-left coordinate system.
        var wordmark: CGRect
    }

    final class Session {
        let handle: OpaquePointer
        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { FxLauncherLogoDestroy(handle) }

        var ready: Bool { FxLauncherLogoReady(handle) }

        func encode(_ command: MTLCommandBuffer, _ target: MTLTexture, geometry: Geometry,
                    time: Double, opacity: Float) -> Float {
            FxLauncherLogoEncode(handle, command, target, geometry.size, geometry.wordmark,
                                 min(time, BootLaunchLogo.duration), opacity)
        }
    }

    final class PendingSession {
        enum Status { case preparing, finished(Session?) }
        private let storage = OSAllocatedUnfairLock(initialState: Status.preparing)
        var status: Status { storage.withLock { $0 } }
        fileprivate func finish(_ session: Session?) { storage.withLock { $0 = .finished(session) } }
    }

    private let worker = DispatchQueue(label: "overlay.launch-logo", qos: .userInitiated)
    /// Accessed only on `worker` after the initial compile.
    private var resources: OpaquePointer?

    init(device: MTLDevice) {
        worker.async { self.resources = FxLauncherLogoPrepare(device) }
    }

    deinit { if let resources { FxLauncherLogoReleaseResources(resources) } }

    func prepare(geometry: Geometry) -> PendingSession {
        let pending = PendingSession()
        worker.async { [weak pending] in
            guard let pending else { return }
            pending.finish(self.makeSession(geometry, seed: UInt64.random(in: UInt64.min...UInt64.max)))
        }
        return pending
    }

    /// Only the offline self-test waits for shader compilation.
    func capture(geometry: Geometry) -> Session? {
        worker.sync { makeSession(geometry, seed: 0x4658535445414D) }
    }

    private func makeSession(_ geometry: Geometry, seed: UInt64) -> Session? {
        guard let resources,
              let handle = FxLauncherLogoCreate(resources, geometry.size, geometry.wordmark, seed,
                                                BootLaunchLogo.sparkStyle.rawValue) else { return nil }
        return Session(handle)
    }
}
