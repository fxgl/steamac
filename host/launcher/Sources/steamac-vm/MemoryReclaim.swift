import Darwin
import Foundation
import QuartzCore

/// VM process: ask SteamOS to drop its clean page cache and compact memory (`reclaim-memory <id>`
/// → `reclaim-memory-ok|failed <id> …`; guest/progress-agent/src/compact.rs), so free page
/// reporting gives whole 2 MiB blocks back to macOS instead of the Mac compressing and swapping
/// RAM that only holds cached files. Asked only while macOS reports memory pressure (warning or
/// critical) and no game runs: when the level is reported, and `afterGame` seconds after the last
/// game quits (its assets stay cached otherwise) if the Mac is still under pressure then. At normal
/// pressure the cache costs the Mac nothing and dropping it only costs the next read. At most one
/// request per `cooldown`; one that falls inside it is retried when the cooldown ends, if the
/// conditions still hold. A level reported before SteamOS's agent could answer is read again when
/// its first heartbeat arrives (the Mac may already be short of memory at launch). Main thread only.
final class MemoryReclaim {
    static let afterGame: TimeInterval = 15
    static let cooldown: TimeInterval = 120
    static let timeout: TimeInterval = 150

    private let send: (String) -> Bool
    private let currentPressure: () -> String
    /// --no-memory-reclaim: only the control FIFO asks (no game-exit or pressure reclaims).
    private let automatic: Bool
    private var lastAlive: CFTimeInterval = -.infinity
    private var lastProbe: CFTimeInterval = -.infinity
    private var lastPolicy: CFTimeInterval = -.infinity
    private var pressure = "normal"
    private var lastRequest: CFTimeInterval = -.infinity
    private var pending: (id: String, reason: String, footprint: UInt64?)?
    /// Games with a live scope (`game-start` … `game-exit`).
    private var games = Set<Int>()
    private var afterGameWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var source: DispatchSourceMemoryPressure?
    /// Delays (seconds, work) instead of the main queue; the self-check runs them by hand.
    private let schedule: (TimeInterval, DispatchWorkItem) -> Void
    private let now: () -> CFTimeInterval

    convenience init(port: ProgressPort, automatic: Bool) {
        self.init(send: { port.send($0) }, currentPressure: { CrashReporting.HostMemory.pressureLevel() },
                  automatic: automatic)
    }

    init(send: @escaping (String) -> Bool, currentPressure: @escaping () -> String, automatic: Bool = true,
         now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() },
         schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = {
             DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
         }) {
        self.send = send
        self.currentPressure = currentPressure
        self.automatic = automatic
        self.now = now
        self.schedule = schedule
    }

    /// --no-memory-reclaim disables dropping pages, not compiler throttling.
    func start() {
        if !automatic { log("memory: SteamOS page cache reclaim off (--no-memory-reclaim)") }
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let e = s?.data else { return }
            self?.hostPressure(e.contains(.critical) ? "critical" : e.contains(.warning) ? "warning" : "normal")
        }
        s.resume()
        source = s
        hostPressure(currentPressure())
    }

    private var agentRunning: Bool { now() - lastAlive < 10 }
    private static func underPressure(_ level: String) -> Bool { level == "warning" || level == "critical" }

    /// Let BootProgress see the port-open marker and heartbeats too.
    func handle(_ line: String) -> Bool {
        if line == "cursor-ready" {
            lastAlive = -.infinity
            return false
        }
        if line.hasPrefix("alive ") {
            let reconnect = !agentRunning
            lastAlive = now()
            // Dispatch pressure notifications can lag the kernel level by minutes.
            // Reconcile on existing heartbeats, without another timer or a cache
            // drop per beat. Refresh the guest's short-lived pause while needed.
            if reconnect || lastAlive - lastProbe >= 5 {
                lastProbe = lastAlive
                let level = currentPressure()
                if reconnect || level != pressure {
                    hostPressure(level, reconnect: reconnect)
                } else if Self.underPressure(pressure), lastAlive - lastPolicy >= 10 {
                    syncCompilers()
                }
            }
            return false
        }
        if line.hasPrefix("memory-stats ") {
            VMMemoryDiagnostics.shared.guestMemory(line)
            return true
        }
        guard line.hasPrefix("reclaim-memory-") else { return false }
        let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2, let p = pending, p.id == parts[1] else { return true }
        pending = nil
        let rest = parts.count > 2 ? parts[2] : ""
        if parts[0] == "reclaim-memory-ok" {
            // Free page reporting waits for ~2 s of quiet in the guest: read the footprint after it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                log("memory: reclaim \(p.id) (\(p.reason)): SteamOS \(rest); launcher footprint "
                    + "\(Self.mib(p.footprint)) → \(Self.mib(SuspendController.footprint()))")
            }
        } else {
            log("memory: reclaim \(p.id) (\(p.reason)) failed in SteamOS: \(rest)")
        }
        return true
    }

    func gameEvent(_ e: GuestGameEvent) {
        guard automatic else { return }
        switch e {
        case .start(let id):
            games.insert(id)
            afterGameWork?.cancel()
            afterGameWork = nil
            retryWork?.cancel()
            retryWork = nil
        case .exit(let id):
            guard games.remove(id) != nil, games.isEmpty else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.games.isEmpty else { return }
                self.afterGameWork = nil
                let level = self.currentPressure()
                guard Self.underPressure(level) else { return }
                self.request("last game quit, host memory pressure \(level)")
            }
            afterGameWork = work
            schedule(Self.afterGame, work)
        default:
            break
        }
    }

    private func syncCompilers() {
        // The driver can be loaded after an initial warning, or not at all.
        ShaderCompileMonitor.setPressure(pressure)
        if agentRunning, send("memory-pressure \(pressure)") { lastPolicy = now() }
    }

    func hostPressure(_ level: String, reconnect: Bool = false) {
        guard level == "normal" || Self.underPressure(level) else { return }
        if pressure != level || reconnect {
            lastProbe = now()
            pressure = level
            syncCompilers()
            log("memory: pressure \(level), \(ShaderCompileMonitor.compileMemory() ?? "no compile pool")")
        }
        // A heartbeat or escalation during the post-game grace period must
        // throttle compilation immediately without dropping the cache early.
        guard automatic, Self.underPressure(level), games.isEmpty, afterGameWork == nil else { return }
        request("host memory pressure \(level)")
    }

    func request(_ reason: String, force: Bool = false) {
        let now = now()
        guard pending == nil, agentRunning else { return }
        guard force || now - lastRequest >= Self.cooldown else {
            // Inside the cooldown: ask once it ends if no game runs and the Mac is still short of memory.
            guard retryWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retryWork = nil
                let level = self.currentPressure()
                guard self.automatic, self.games.isEmpty, Self.underPressure(level) else { return }
                self.request("\(reason), retried after the cooldown")
            }
            retryWork = work
            schedule(lastRequest + Self.cooldown - now, work)
            return
        }
        let id = String(format: "%08x", arc4random())
        guard send("reclaim-memory \(id)") else { return }
        lastRequest = now
        let footprint = SuspendController.footprint()
        pending = (id, reason, footprint)
        log("memory: asked SteamOS to reclaim memory (request \(id), \(reason), launcher footprint \(Self.mib(footprint)))")
        schedule(Self.timeout, DispatchWorkItem { [weak self] in
            guard let self, self.pending?.id == id else { return }
            self.pending = nil
            log("memory: reclaim \(id): no answer from SteamOS")
        })
    }

    /// Control FIFO `reclaim-memory`: ask now (no cooldown).
    func control() { request("control", force: true) }

    /// A game exit at normal pressure sends nothing; under pressure it does. A request inside the
    /// cooldown is retried when it ends if the Mac is still under pressure, even if a game starts
    /// and quits in the meantime.
    private static func timingCheck() -> [String] {
        var failures: [String] = []
        var clock: CFTimeInterval = 1000
        var level = "normal"
        var sent: [String] = []
        var queued: [(at: CFTimeInterval, work: DispatchWorkItem)] = []
        let r = MemoryReclaim(send: { if $0.hasPrefix("reclaim-memory ") { sent.append($0) }; return true },
                              currentPressure: { level }, now: { clock },
                              schedule: { queued.append((clock + $0, $1)) })
        // Heartbeats every 5 s keep the agent up; due work runs in order.
        func advance(to t: CFTimeInterval) {
            while clock < t {
                clock = min(t, clock + 5)
                _ = r.handle("alive 1")
                while let i = queued.indices.filter({ queued[$0].at <= clock })
                        .min(by: { queued[$0].at < queued[$1].at }) {
                    let item = queued.remove(at: i)
                    if !item.work.isCancelled { item.work.perform() }
                }
            }
        }
        func answer() { if let id = sent.last?.split(separator: " ").last { _ = r.handle("reclaim-memory-ok \(id) test") } }
        _ = r.handle("alive 1")
        r.gameEvent(.start(appid: 570))
        r.gameEvent(.exit(appid: 570))
        advance(to: clock + afterGame + 1)
        if !sent.isEmpty { failures.append("memory reclaim: game exit at normal pressure sent \(sent)") }
        level = "warning"
        r.gameEvent(.start(appid: 570))
        advance(to: clock + 5)
        r.gameEvent(.exit(appid: 570))
        let reclaimAt = clock + afterGame
        level = "critical"
        advance(to: reclaimAt - 1)
        if !sent.isEmpty { failures.append("memory reclaim: dropped a running game's cache or skipped the exit delay") }
        advance(to: reclaimAt)
        if sent.count != 1 { failures.append("memory reclaim: game exit under pressure sent \(sent)") }
        answer()
        r.hostPressure("critical")
        // Starting a game cancels the queued retry. The next pressured game exit falls within
        // the same cooldown and must be able to schedule a new retry for its end.
        r.gameEvent(.start(appid: 570))
        advance(to: clock + 5)
        r.gameEvent(.exit(appid: 570))
        advance(to: reclaimAt + cooldown - 1)
        if sent.count != 1 { failures.append("memory reclaim: sent within the cooldown: \(sent)") }
        advance(to: reclaimAt + cooldown)
        if sent.count != 2 { failures.append("memory reclaim: request after a game canceled the first retry was not retried: \(sent)") }
        answer()
        r.hostPressure("warning")
        level = "normal"
        advance(to: clock + cooldown)
        if sent.count != 2 { failures.append("memory reclaim: retried after the pressure went back to normal: \(sent)") }
        return failures
    }

    private static func mib(_ bytes: UInt64?) -> String { bytes.map { "\($0 >> 20) MiB" } ?? "?" }

    /// No Dispatch notification: a warning discovered by a regular heartbeat
    /// must reach both consumers, and an agent restart must not lose the pause.
    private static func missedNotificationCheck() -> [String] {
        var clock: CFTimeInterval = 100
        var level = "normal"
        var commands: [String] = []
        let r = MemoryReclaim(send: { commands.append($0); return true }, currentPressure: { level },
                              now: { clock }, schedule: { _, _ in })
        func beat(_ seconds: Double) { clock += seconds; _ = r.handle("alive 1") }
        beat(0)
        level = "warning"
        beat(5)
        let reclaimed = commands.filter { $0.hasPrefix("reclaim-memory ") }
        guard reclaimed.count == 1, commands.contains("memory-pressure warning") else {
            return ["memory: missed a warning between heartbeats"]
        }
        commands.removeAll()
        beat(5)
        beat(5)
        _ = r.handle("cursor-ready")
        beat(1)
        level = "normal"
        beat(5)
        guard commands == ["memory-pressure warning", "memory-pressure warning", "memory-pressure normal"] else {
            return ["memory: pause refresh, reconnect or recovery failed: \(commands)"]
        }
        return []
    }

    /// --selftest-settings: a warning before the first heartbeat reclaims once the agent is
    /// up; none while a game runs; at most one per cooldown.
    static func selfCheck() -> [String] {
        var sent: [String] = []
        var level = "warning"
        let r = MemoryReclaim(send: { if $0.hasPrefix("reclaim-memory ") { sent.append($0) }; return true },
                              currentPressure: { level }, schedule: { _, _ in })
        var failures = missedNotificationCheck()
        r.hostPressure("warning")
        if !sent.isEmpty { failures.append("memory reclaim: sent before the agent's first heartbeat: \(sent)") }
        _ = r.handle("alive 1")
        if sent.count != 1 || !sent[0].hasPrefix("reclaim-memory ") {
            failures.append("memory reclaim: startup warning not reclaimed at the first heartbeat: \(sent)")
        }
        // Answer it, then: a running game blocks pressure reclaims; the cooldown blocks repeats.
        if let id = sent.first?.split(separator: " ").last { _ = r.handle("reclaim-memory-ok \(id) test") }
        r.gameEvent(.start(appid: 570))
        r.hostPressure("critical")
        r.gameEvent(.exit(appid: 570))
        level = "normal"
        r.hostPressure("warning")
        if sent.count != 1 { failures.append("memory reclaim: sent during a game or within the cooldown: \(sent)") }
        failures += timingCheck()
        // Disabling cache drops must not disable the pressure policy for compilers.
        var offSent: [String] = []
        let off = MemoryReclaim(send: { offSent.append($0); return true }, currentPressure: { "critical" }, automatic: false,
                                schedule: { _, _ in })
        _ = off.handle("alive 1")
        off.hostPressure("warning")
        if offSent != ["memory-pressure critical", "memory-pressure warning"] {
            failures.append("memory reclaim: unexpected commands with --no-memory-reclaim: \(offSent)")
        }
        off.control()
        if offSent.last?.hasPrefix("reclaim-memory ") != true {
            failures.append("memory reclaim: control request not sent with --no-memory-reclaim: \(offSent)")
        }
        return failures
    }
}
