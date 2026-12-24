import AppKit
import Darwin

/// "Compiling shaders" indicator (Settings > Shaders): a card in the upper left (the Metal HUD
/// takes the upper right) while the Vulkan driver compiles Metal programs for SteamOS: "37/203 ·
/// 18%" and a progress bar, programs compiled since the card appeared out of those plus the ones
/// still queued. The counts come from the driver this process loaded: KosmicKrisp's
/// `steamac_kk_compile_activity` (its patch 0106: programs queued or compiling and programs
/// compiled, over the devices of every Venus context), or with `includeBackground` off its
/// `steamac_kk_compile_activity_on_screen` (patch 0111: only devices that drew in the last second
/// and programs a frame waits for, not Steam's shader pre-cache). MoltenVK has no such counter,
/// so the card never shows with it.
///
/// A program found in Metal's caches compiles in well under a millisecond, so the card waits for
/// `showDelay` of continuous compiling and stays `hideDelay` after the queue empties. Never during
/// the boot/shutdown overlay or while the game is paused. Main thread only.
final class ShaderCompileMonitor {
    typealias Activity = (pending: UInt32, done: UInt64)

    static let tick: TimeInterval = 0.25
    static let showDelay: TimeInterval = 0.5
    static let hideDelay: TimeInterval = 1.0

    let view: StallIndicatorView
    private let sample: (_ includeBackground: Bool) -> Activity?
    private var timer: DispatchSourceTimer?
    /// When the queue last became non-empty / empty (nil while it is the other way).
    private var busySince: CFTimeInterval?
    private var idleSince: CFTimeInterval?
    /// The driver's compiled count when the current burst began (valid while busySince is set).
    private var burstStartDone: UInt64 = 0
    /// While shown: when its burst began, and the driver's compiled count then.
    private var shown: (at: CFTimeInterval, done: UInt64)?
    private var lastDone: UInt64 = 0

    /// Settings > Shaders "Show indicator while shaders compile".
    var enabled = true { didSet { if enabled != oldValue { gateChanged() } } }
    /// Settings > Shaders "Include background pre-compilation": off counts only what the screen
    /// waits for. A switch hides the card and starts over (the two counters differ).
    var includeBackground = true {
        didSet {
            guard includeBackground != oldValue else { return }
            gateChanged()
            hide(now: CACurrentMediaTime())
        }
    }
    /// Before `ready`, boot / shutdown overlay on screen, or the guest is shutting down.
    var suppressed = true { didSet { if suppressed != oldValue { gateChanged() } } }
    /// The focused game is frozen (GamePause): its dimmed card is up instead.
    var gamePaused = false { didSet { if gamePaused != oldValue { gateChanged() } } }
    /// The VM is suspended or asleep: its counters cannot move.
    var vmPaused = false { didSet { if vmPaused != oldValue { gateChanged() } } }

    init(view: StallIndicatorView,
         sample: @escaping (_ includeBackground: Bool) -> Activity? = ShaderCompileMonitor.driverActivity) {
        self.view = view
        self.sample = sample
    }

    /// The loaded driver's counters, nil without one that counts. virglrenderer opens the driver
    /// named by VKR_VULKAN_DRIVER (VM.start) RTLD_LOCAL with the first Venus context, after this
    /// starts, so RTLD_DEFAULT does not see it: take its handle (RTLD_NOLOAD) on every call. A
    /// driver without the on-screen counter counts everything.
    private static func withDriver<T>(_ read: (UnsafeMutableRawPointer) -> T?) -> T? {
        guard let path = getenv("VKR_VULKAN_DRIVER"),
              let handle = dlopen(path, RTLD_NOLOAD | RTLD_LAZY | RTLD_LOCAL) else { return nil }
        defer { dlclose(handle) }
        return read(handle)
    }

    static func driverActivity(includeBackground: Bool) -> Activity? {
        withDriver { handle in
            typealias Counts = @convention(c) (UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt64>) -> Void
            guard let symbol = (includeBackground ? nil : dlsym(handle, "steamac_kk_compile_activity_on_screen"))
                    ?? dlsym(handle, "steamac_kk_compile_activity") else { return nil }
            var pending: UInt32 = 0, done: UInt64 = 0
            unsafeBitCast(symbol, to: Counts.self)(&pending, &done)
            return (pending, done)
        }
    }

    static func setPressure(_ level: String) {
        _ = withDriver { handle -> Void? in
            guard let symbol = dlsym(handle, "steamac_kk_compile_pressure") else { return nil }
            let set = unsafeBitCast(symbol, to: (@convention(c) (UInt32) -> Void).self)
            set(level == "critical" ? 2 : level == "warning" ? 1 : 0)
            return ()
        }
    }

    /// The pool charges retained program inputs, not Metal's private working memory.
    static func compileMemory() -> String? {
        withDriver { handle in
            guard let symbol = dlsym(handle, "steamac_kk_compile_memory") else { return nil }
            let read = unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutablePointer<UInt64>) -> Void).self)
            var stats: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &stats) { read($0.bindMemory(to: UInt64.self).baseAddress!) }
            return "kk-queued-kib=\(stats.0 >> 10) kk-running-kib=\(stats.1 >> 10)"
                + " kk-running=\(stats.2) kk-worker-limit=\(stats.3)"
                + " kk-budget-kib=\(stats.4 >> 10) kk-peak-kib=\(stats.5 >> 10)"
        }
    }

    /// Largest sampled command allocator pair, not current device memory.
    static func commandStoragePeak() -> UInt64? {
        withDriver { handle in
            guard let symbol = dlsym(handle, "steamac_kk_command_storage_peak") else { return nil }
            return unsafeBitCast(symbol, to: (@convention(c) () -> UInt64).self)()
        }
    }

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + Self.tick, repeating: Self.tick, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel()
        timer = nil
        busySince = nil
        idleSince = nil
        hide(now: CACurrentMediaTime())
    }

    private var gateOpen: Bool { enabled && !suppressed && !gamePaused && !vmPaused }

    private func gateChanged() {
        busySince = nil
        idleSince = nil
        if !gateOpen { hide(now: CACurrentMediaTime()) }
    }

    private func poll() {
        guard let activity = sample(includeBackground) else { return }
        lastDone = activity.done
        guard gateOpen else { return }
        let now = CACurrentMediaTime()
        if activity.pending > 0 {
            idleSince = nil
            // The burst counts from the poll that first saw the queue non-empty.
            let burst = busySince.map { ($0, burstStartDone) } ?? (now, activity.done)
            busySince = burst.0
            burstStartDone = burst.1
            if shown == nil, now - burst.0 >= Self.showDelay {
                shown = burst
                log("shaders: compiling (\(activity.pending) queued), indicator shown")
                update(activity)
                view.show()
            }
        } else {
            busySince = nil
            if shown != nil {
                let since = idleSince ?? now
                idleSince = since
                if now - since >= Self.hideDelay { hide(now: now) }
            }
        }
        if shown != nil { update(activity) }
    }

    /// "37/203 · 18%": programs compiled since the card appeared out of those plus the ones
    /// still queued (the total grows while the guest creates more pipelines).
    private func update(_ activity: Activity) {
        guard let shown else { return }
        let compiled = Int(activity.done &- shown.done)
        let total = compiled + Int(activity.pending)
        let fraction = total > 0 ? Double(compiled) / Double(total) : 1
        let percent = Int((fraction * 100).rounded(.down))
        view.update(title: String(localized: "Compiling shaders…"),
                    detail: String(localized: "\(compiled)/\(total) · \(percent)%"))
        view.progress = fraction
    }

    private func hide(now: CFTimeInterval) {
        guard let s = shown else { return }
        shown = nil
        idleSince = nil
        log("shaders: \(lastDone &- s.done) programs compiled in \(String(format: "%.1f", now - s.at)) s, indicator hidden")
        view.hide()
    }
}
