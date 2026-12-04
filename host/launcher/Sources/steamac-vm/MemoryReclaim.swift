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
    private var lastAlive: CFTimeInterval = 0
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

    /// Follow macOS's memory pressure (--no-memory-reclaim: nothing to follow).
    func start() {
        guard automatic else {
            log("memory: SteamOS page cache reclaim off (--no-memory-reclaim)")
            return
        }
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        s.setEventHandler { [weak self, weak s] in
            guard let e = s?.data else { return }
            self?.hostPressure(e.contains(.critical) ? "critical" : e.contains(.warning) ? "warning" : "normal")
        }
        s.resume()
        source = s
    }

    private var agentRunning: Bool { lastAlive > 0 && now() - lastAlive < 10 }
    private static func underPressure(_ level: String) -> Bool { level == "warning" || level == "critical" }

    /// One fx.progress line; true if it was a reclaim reply.
    func handle(_ line: String) -> Bool {
        if line.hasPrefix("alive ") {
            let wasRunning = agentRunning
            lastAlive = now()
            // The agent can answer now: pressure reported while it could not is not lost.
            if !wasRunning { hostPressure(currentPressure()) }
            return false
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
            retryWork?.cancel()
            retryWork = nil
        case .exit(let id):
            games.remove(id)
            guard games.isEmpty else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.games.isEmpty else { return }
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

    /// macOS's memory pressure level: reclaim while no game runs, so that a running game never has
    /// to read its assets again.
    func hostPressure(_ level: String) {
        guard automatic, Self.underPressure(level), games.isEmpty else { return }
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
        let r = MemoryReclaim(send: { sent.append($0); return true }, currentPressure: { level },
                              now: { clock }, schedule: { queued.append((clock + $0, $1)) })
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
        r.gameEvent(.exit(appid: 570))
        let reclaimAt = clock + afterGame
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

    /// --selftest-settings: a warning before the first heartbeat reclaims once the agent is
    /// up; none while a game runs; at most one per cooldown.
    static func selfCheck() -> [String] {
        var sent: [String] = []
        var level = "warning"
        let r = MemoryReclaim(send: { sent.append($0); return true }, currentPressure: { level }, schedule: { _, _ in })
        var failures: [String] = []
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
        // --no-memory-reclaim: the first heartbeat under a warning sends nothing; the control FIFO still does.
        var offSent: [String] = []
        let off = MemoryReclaim(send: { offSent.append($0); return true }, currentPressure: { "critical" }, automatic: false,
                                schedule: { _, _ in })
        _ = off.handle("alive 1")
        off.hostPressure("warning")
        if !offSent.isEmpty { failures.append("memory reclaim: sent with --no-memory-reclaim: \(offSent)") }
        off.control()
        if offSent.count != 1 { failures.append("memory reclaim: control request not sent with --no-memory-reclaim: \(offSent)") }
        return failures
    }
}
