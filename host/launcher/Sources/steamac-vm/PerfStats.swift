import AppKit
import Foundation
import QuartzCore
import Metal
import os
import Synchronization

/// `--perf-stats` / STEAMAC_PERF_STATS=1 / Settings > General: every 5 s, log how guest frames
/// travel to the screen (switchable while the VM runs, `setEnabled`).
///
///   flush   guest flushes of scanout 0 (libkrun present_frame, GPU worker thread): interval
///           distribution and libkrun's per-flush copy into our frame (alloc_frame -> present_frame)
///   shown   new frames on screen: each drawable is shown at the first display refresh after its
///           command buffer completed (displaySyncEnabled), and never at the same refresh as the
///           previous one (or, with even pacing, before its minimum on-screen time has passed).
///           The refresh grid comes from the view's CADisplayLink, so this estimate works where
///           MTLDrawable.presentedTime is 0 (macOS 15, for nearly every drawable).
///           Interval distribution, refreshes per frame (`vsyncs 2:1194 3:4` = 1194 frames held for
///           2 refreshes, 4 for 3), flush -> screen latency, flushes replaced in the mailbox before
///           the main thread took them, main-thread upload and nextDrawable waits.
///   presented  MTLDrawable.presentedTime where macOS reports it (`zero=` counts drawables without
///           one): interval between frames, wait from render completion to the screen, and phase
///           against the CADisplayLink grid (constant on a fixed refresh, spread with Adaptive-Sync).
///
/// Intervals over 25 ms (more than 1.5 frames at 60 Hz) and 50 ms are the visible stutters.
final class PerfStats {
    static let instance = PerfStats()
    private static let enabled = Atomic<Bool>(false)
    /// The collector while stats are on (hot paths: one relaxed atomic load when off).
    static var shared: PerfStats? { enabled.load(ordering: .relaxed) ? instance : nil }

    static let period: TimeInterval = 5

    private var lock = os_unfair_lock()
    private var flushTimes: [CFTimeInterval] = []
    private var copyMs: [Double] = []
    private var allocAt: CFTimeInterval = 0
    private var lastFlushAt: CFTimeInterval = 0
    private var shownTimes: [CFTimeInterval] = []
    private var refreshesPerFrame: [Int: Int] = [:]
    private var latencyMs: [Double] = []
    private var uploadMs: [Double] = []
    private var drawableWaitMs: [Double] = []
    private var taken = 0
    private var lastFlush: CFTimeInterval = 0
    private var lastShown: CFTimeInterval = 0
    private var vsyncBase: CFTimeInterval = 0
    private var vsyncPeriod: CFTimeInterval = 0
    /// Renderer.minimumFrameDuration, for the on-screen estimate.
    private var minimumFrameDuration: CFTimeInterval = 0
    /// Real presentation (MTLDrawable.presentedTime) since the last report.
    private var presentedZero = 0
    private var presentedTimes: [CFTimeInterval] = []
    private var presentedIntervalMs: [Double] = []
    private var presentWaitMs: [Double] = []
    private var presentPhaseMs: [Double] = []
    private var timer: DispatchSourceTimer?
    private var displayLink: CADisplayLink?
    private let linkTarget = LinkTarget()

    private init() { linkTarget.stats = self }
    private weak var view: NSView?

    private func locked(_ body: () -> Void) {
        os_unfair_lock_lock(&lock)
        body()
        os_unfair_lock_unlock(&lock)
    }

    /// Main thread: start / stop collecting and reporting.
    static func setEnabled(_ on: Bool) {
        guard enabled.load(ordering: .relaxed) != on else { return }
        instance.locked {
            instance.flushTimes.removeAll(); instance.copyMs.removeAll(); instance.shownTimes.removeAll()
            instance.refreshesPerFrame.removeAll(); instance.latencyMs.removeAll(); instance.uploadMs.removeAll()
            instance.drawableWaitMs.removeAll(); instance.taken = 0; instance.allocAt = 0
            instance.lastFlush = 0; instance.lastShown = 0
        }
        enabled.store(on, ordering: .relaxed)
        if on { instance.start() } else { instance.stop() }
    }

    private func start() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + PerfStats.period, repeating: PerfStats.period)
        t.setEventHandler { [weak self] in self?.report() }
        t.resume()
        timer = t
        if let view { attach(view: view) }
        log("perf: stats every \(Int(PerfStats.period)) s (intervals in ms; >25/>50 = intervals longer than that)")
    }

    private func stop() {
        timer?.cancel()
        timer = nil
        displayLink?.invalidate()
        displayLink = nil
        log("perf: stats off")
    }

    /// Main thread: follow the refreshes of the display showing `view` (while stats are on).
    func attach(view: NSView) {
        self.view = view
        displayLink?.invalidate()
        displayLink = nil
        guard PerfStats.shared != nil else { return }
        let link = view.displayLink(target: linkTarget, selector: #selector(LinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private final class LinkTarget: NSObject {
        weak var stats: PerfStats?
        @objc func tick(_ link: CADisplayLink) {
            guard let stats, link.duration > 0 else { return }
            let (t, d) = (link.timestamp, link.duration)
            stats.locked { stats.vsyncBase = t; stats.vsyncPeriod = d }
        }
    }

    // GPU worker thread (libkrun display callbacks).
    func frameAllocated() {
        let now = CACurrentMediaTime()
        locked { allocAt = now }
    }

    func framePresented() {
        let now = CACurrentMediaTime()
        locked {
            flushTimes.append(now)
            if allocAt > 0 { copyMs.append((now - allocAt) * 1000) }
            allocAt = 0
            lastFlushAt = now
        }
    }

    // Main thread.
    /// The flush time of the frame the presenter just took (the latest flush).
    func frameTaken() -> CFTimeInterval {
        var t: CFTimeInterval = 0
        locked { taken += 1; t = lastFlushAt }
        return t
    }

    func setMinimumFrameDuration(_ d: CFTimeInterval) { locked { minimumFrameDuration = d } }

    /// Metal presented handler: `at` = MTLDrawable.presentedTime (0 = not reported or dropped).
    func presented(at: CFTimeInterval, completedAt: CFTimeInterval) {
        locked {
            guard at > 0 else { presentedZero += 1; return }
            if completedAt > 0 { presentWaitMs.append((at - completedAt) * 1000) }
            if let last = presentedTimes.last { presentedIntervalMs.append((at - last) * 1000) }
            presentedTimes.append(at)
            if presentedTimes.count > 2 { presentedTimes.removeFirst(presentedTimes.count - 2) }
            if vsyncPeriod > 0 {
                var phase = (at - vsyncBase).truncatingRemainder(dividingBy: vsyncPeriod)
                if phase < 0 { phase += vsyncPeriod }
                presentPhaseMs.append(phase * 1000)
            }
        }
    }
    func uploaded(ms: Double) { locked { uploadMs.append(ms) } }
    func waitedForDrawable(ms: Double) { locked { drawableWaitMs.append(ms) } }

    // Metal completion thread: the drawable's command buffer completed.
    func rendered(flushedAt: CFTimeInterval) {
        let now = CACurrentMediaTime()
        locked {
            var shown = now
            if vsyncPeriod > 0 {
                shown = vsyncBase + (((now - vsyncBase) / vsyncPeriod).rounded(.up)) * vsyncPeriod
                let prev = shownTimes.last ?? lastShown
                if prev > 0 {
                    // One new drawable per refresh at most: a second one waits for the next.
                    if shown < prev + vsyncPeriod / 2 { shown = prev + vsyncPeriod }
                    // Presented with a minimum duration: not before the previous one has been on
                    // screen that long, at the first refresh after it.
                    if minimumFrameDuration > 0, shown < prev + minimumFrameDuration {
                        let steps = ((prev + minimumFrameDuration - vsyncBase) / vsyncPeriod).rounded(.up)
                        shown = vsyncBase + steps * vsyncPeriod
                    }
                    let refreshes = Int(((shown - prev) / vsyncPeriod).rounded())
                    refreshesPerFrame[refreshes, default: 0] += 1
                }
            }
            shownTimes.append(shown)
            if flushedAt > 0 { latencyMs.append((shown - flushedAt) * 1000) }
        }
    }

    private func report() {
        var flushes: [CFTimeInterval] = [], shown: [CFTimeInterval] = []
        var copy: [Double] = [], lat: [Double] = [], up: [Double] = [], wait: [Double] = []
        var hist: [Int: Int] = [:]
        var took = 0, prevFlush: CFTimeInterval = 0, prevShown: CFTimeInterval = 0, refresh: CFTimeInterval = 0
        locked {
            swap(&flushes, &flushTimes); swap(&shown, &shownTimes)
            swap(&copy, &copyMs); swap(&lat, &latencyMs); swap(&up, &uploadMs); swap(&wait, &drawableWaitMs)
            swap(&hist, &refreshesPerFrame)
            took = taken; taken = 0
            prevFlush = lastFlush; prevShown = lastShown
            if let l = flushes.last { lastFlush = l }
            if let l = shown.last { lastShown = l }
            refresh = vsyncPeriod
        }
        // Intervals continue across reports (the first one starts at the previous report's last frame).
        func intervals(_ ts: [CFTimeInterval], from prev: CFTimeInterval) -> [Double] {
            var out: [Double] = []
            var p = prev
            for t in ts {
                if p > 0 { out.append((t - p) * 1000) }
                p = t
            }
            return out
        }
        let fi = intervals(flushes, from: prevFlush), si = intervals(shown, from: prevShown)
        let vsyncs = hist.keys.sorted().map { "\($0):\(hist[$0]!)" }.joined(separator: " ")
        var line = "perf: flush n=\(flushes.count) \(PerfStats.dist(fi))"
        line += " copy avg/max=\(PerfStats.avgMax(copy))"
        line += " | shown n=\(shown.count) \(PerfStats.dist(si))"
        line += " vsyncs(\(refresh > 0 ? String(format: "%.0f Hz", 1 / refresh) : "?")) \(vsyncs.isEmpty ? "-" : vsyncs)"
        line += " lat p50/p99=\(PerfStats.f(PerfStats.pct(lat, 50)))/\(PerfStats.f(PerfStats.pct(lat, 99)))"
        line += " replaced=\(max(0, flushes.count - took))"
        line += " upload avg/max=\(PerfStats.avgMax(up)) drawable-wait max=\(PerfStats.f(wait.max() ?? 0))"
        log(line)
        // Real presentation: wait = completion -> on screen, phase = position in the CADisplayLink
        // refresh grid. A fixed refresh spreads waits over a refresh and keeps one phase; a
        // variable refresh following the frames keeps waits short and lets the phase drift.
        var pZero = 0, pInt: [Double] = [], pWait: [Double] = [], pPhase: [Double] = []
        locked {
            swap(&pZero, &presentedZero); swap(&pInt, &presentedIntervalMs)
            swap(&pWait, &presentWaitMs); swap(&pPhase, &presentPhaseMs)
        }
        if !pInt.isEmpty || pZero > 0 {
            func p3(_ v: [Double]) -> String {
                "\(PerfStats.f(PerfStats.pct(v, 5)))/\(PerfStats.f(PerfStats.pct(v, 50)))/\(PerfStats.f(PerfStats.pct(v, 95)))"
            }
            log("perf: presented n=\(pInt.count) zero=\(pZero) interval p5/p50/p95=\(p3(pInt))"
                + " wait p5/p50/p95=\(p3(pWait)) phase p5/p50/p95=\(p3(pPhase))"
                + " (refresh \(refresh > 0 ? String(format: "%.2f ms", refresh * 1000) : "?"))")
        }
    }

    private static func f(_ v: Double) -> String { String(format: "%.1f", v) }

    private static func pct(_ v: [Double], _ p: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * p / 100).rounded()))]
    }

    private static func dist(_ v: [Double]) -> String {
        // +0.5 ms: shown intervals are whole refreshes (3 x 8.33 ms must count as > 25).
        let over25 = v.filter { $0 > 24.5 }.count, over50 = v.filter { $0 > 49.5 }.count
        return "p50/p95/p99/max=\(f(pct(v, 50)))/\(f(pct(v, 95)))/\(f(pct(v, 99)))/\(f(v.max() ?? 0)) >25=\(over25) >50=\(over50)"
    }

    private static func avgMax(_ v: [Double]) -> String {
        guard !v.isEmpty else { return "0.0/0.0" }
        return "\(f(v.reduce(0, +) / Double(v.count)))/\(f(v.max()!))"
    }
}

/// Independent of the performance-statistics setting and of the main queue.
/// Logical Vulkan/shm/Metal totals overlap; none may be added to phys_footprint.
/// Keeping the categories together distinguishes live application allocations,
/// deferred shm reclamation and driver/private growth in the next hang report.
final class VMMemoryDiagnostics: @unchecked Sendable {
    static let shared = VMMemoryDiagnostics()
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var samples: [String] = []
    private var guest: (at: TimeInterval, counters: String)?
    private let device = MTLCreateSystemDefaultDevice()
    private let regionDiagnostics = MemoryRegionDiagnostics()
    private var instrumentation = MetalInstrumentation()
    private typealias VulkanStats = @convention(c) (UnsafeMutablePointer<UInt64>) -> Void
    private let vulkanStats: VulkanStats? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "virgl_steamac_memory_stats") else { return nil }
        return unsafeBitCast(symbol, to: VulkanStats.self)
    }()

    private init() { samples.reserveCapacity(12) }

    /// Only known numeric fields from fx.progress may enter crash diagnostics.
    func guestMemory(_ line: String) {
        let fields = line.split(separator: " ")
        let keys = ["free", "available", "cached", "anon", "swap", "swap-total", "stall"]
        guard fields.count == keys.count + 1 else { return }
        var counters = ""
        for (field, key) in zip(fields.dropFirst(), keys) {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0] == key, let value = UInt64(pair[1]) else { return }
            counters += " guest-\(key)=\(value)"
        }
        lock.withLock { guest = (CACurrentMediaTime(), counters) }
    }

    static func readVMInfo(_ info: inout task_vm_info_data_t) -> kern_return_t {
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        return withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: 10)
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    func history() -> String {
        lock.lock(); defer { lock.unlock() }
        // The combined GPU report has a hard size cap. Preserve the sample
        // nearest the failure, not the one from two minutes before it.
        return "VM memory snapshots (newest first; MiB; overlapping categories, not additive):\n"
            + samples.reversed().joined(separator: "\n")
    }

    private func sample() {
        if let changed = instrumentation.sample() {
            log("Metal instrumentation loaded: \(changed.tag); dyld images: \(changed.images.isEmpty ? "none" : changed.images.joined(separator: ","))")
            CrashReporting.metalInstrumentationChanged(changed.tag)
        }
        let host = CrashReporting.HostMemory.current()
        var info = task_vm_info_data_t()
        let result = Self.readVMInfo(&info)
        var line = "t=\(Int(ProcessInfo.processInfo.systemUptime))"
        if result == KERN_SUCCESS {
            line += " footprint=\(info.phys_footprint >> 20) resident=\(info.resident_size >> 20)"
                + " internal=\(info.internal >> 20) compressed=\(info.compressed >> 20)"
                + " external=\(info.external >> 20) reusable=\(info.reusable >> 20)"
                + " device=\(info.device >> 20) graphics=\(info.ledger_tag_graphics_footprint >> 20)"
                + " graphics-compressed=\(info.ledger_tag_graphics_footprint_compressed >> 20)"
                + " vm-regions=\(info.region_count)"
            line += " footprint-peak=\(info.ledger_phys_footprint_peak >> 20)"
        } else {
            line += " task-info-error=\(result)"
        }
        var malloc = malloc_statistics_t()
        malloc_zone_statistics(nil, &malloc)
        line += " malloc-in-use=\(malloc.size_in_use >> 20) malloc-allocated=\(malloc.size_allocated >> 20)"
        if let counts = ShaderCompileMonitor.driverActivity(includeBackground: true) {
            line += " kk-pending=\(counts.pending) kk-compiled=\(counts.done)"
        }
        if let pool = ShaderCompileMonitor.compileMemory() { line += " " + pool }
        if let guest = lock.withLock({ guest }), CACurrentMediaTime() - guest.at < 20 {
            line += guest.counters
        }
        if let peak = ShaderCompileMonitor.commandStoragePeak() {
            line += " kk-command-peak=\(peak >> 20)"
        }
        if let device {
            line += " metal-allocated=\(device.currentAllocatedSize >> 20)"
                + " metal-recommended=\(device.recommendedMaxWorkingSetSize >> 20)"
        }
        if let vulkanStats {
            var values = (UInt64(0), UInt64(0), UInt64(0), UInt64(0))
            withUnsafeMutableBytes(of: &values) { vulkanStats($0.bindMemory(to: UInt64.self).baseAddress!) }
            line += " vkr-live=\(values.0 >> 20) vkr-count=\(values.1)"
                + " shm-mapped=\(values.2 >> 20) shm-deferred=\(values.3 >> 20)"
        } else {
            line += " vkr-stats=unavailable"
        }
        line += " host-pressure=\(host.pressure) host-available-pct=\(host.availablePercent.map(String.init) ?? "?")"
            + " host-swap-used=\(host.swapUsed.map { String($0 >> 20) } ?? "?")"
            + " host-swap-total=\(host.swapTotal.map { String($0 >> 20) } ?? "?")"
        // Capture the quick counters together before walking thousands of mappings.
        if result == KERN_SUCCESS,
           let regions = regionDiagnostics.sample(footprint: info.phys_footprint, hostPressure: host.pressure,
                                                   regionCount: Int(info.region_count)) {
            line += " " + regions
        }
        lock.lock()
        if samples.count == 12 { samples.removeFirst() }
        samples.append(line)
        lock.unlock()
        log("memory: " + line + " (MiB; overlapping categories)")
    }
}
