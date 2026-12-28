import Foundation
import QuartzCore

/// Warns before the Mac's disk is full. SteamOS sees a full Mac disk as a broken drive: its writes
/// fail, so saves and downloads are lost, and macOS can no longer grow its swap (two Macs in the
/// 1.12.1 reports ended that way without a warning).
final class HostDiskSpace {
    enum Level: Int { case enough, low, full }
    static let lowBytes: Int64 = 5_000_000_000
    static let fullBytes: Int64 = 1_000_000_000
    private static let period: TimeInterval = 30

    /// When to warn: at once when it gets worse, then again from time to time while it lasts.
    struct Policy {
        private(set) var level = Level.enough
        private var warnedAt: TimeInterval = 0

        static func level(free: Int64) -> Level { free < fullBytes ? .full : free < lowBytes ? .low : .enough }

        mutating func shouldWarn(free: Int64, now: TimeInterval) -> Bool {
            let new = Self.level(free: free)
            // Space that comes and goes around the limit is one shortage, not many.
            if new == .enough {
                if free >= lowBytes + 1_000_000_000 { level = .enough }
                return false
            }
            let repeatAfter: TimeInterval = new == .full ? 180 : 1800
            guard new.rawValue > level.rawValue || now - warnedAt >= repeatAfter else { return false }
            level = new
            warnedAt = now
            return true
        }
    }

    private let directory: String
    /// Main thread; false = could not be shown now (boot overlay): ask again next time.
    private let warn: (Level, Int64) -> Bool
    private let queue = DispatchQueue(label: "steamac.host-disk", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var policy = Policy()

    init(diskPath: String, warn: @escaping (Level, Int64) -> Bool) {
        // The volume of the image itself, not of a link to it.
        directory = (URL(fileURLWithPath: diskPath).resolvingSymlinksInPath().path as NSString).deletingLastPathComponent
        self.warn = warn
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: Self.period, leeway: .seconds(2))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    private func check() {
        guard let free = Self.freeBytes(at: directory) else { return }
        var next = policy
        let due = next.shouldWarn(free: free, now: CACurrentMediaTime())
        if due {
            guard DispatchQueue.main.sync(execute: { warn(next.level, free) }) else { return }
            log("disk: \(free / 1_000_000) MB left on the Mac's disk that holds SteamOS")
        }
        policy = next
    }

    /// What macOS can make available, purgeable files included; asking for that is slow, so only
    /// when the plain number is low.
    static func freeBytes(at directory: String) -> Int64? {
        var fs = statfs()
        guard statfs(directory, &fs) == 0 else { return nil }
        let free = Int64(clamping: UInt64(fs.f_bavail) * UInt64(fs.f_bsize))
        guard Policy.level(free: free) != .enough else { return free }
        let purgeable = try? URL(fileURLWithPath: directory).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        return max(free, purgeable ?? 0)   // 0 on volumes that do not support it
    }

    /// --selftest-settings
    static func selfCheck() -> [String] {
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) { if !ok { failures.append("disk space: \(name)") } }
        let gb: Int64 = 1_000_000_000
        var p = Policy()
        check(!p.shouldWarn(free: 5 * gb, now: 100), "warned with enough space")
        check(p.shouldWarn(free: 4 * gb, now: 130), "no warning when low")
        check(!p.shouldWarn(free: 4 * gb, now: 160), "repeated at once")
        check(p.shouldWarn(free: gb / 2, now: 190), "no warning when nearly full")
        check(!p.shouldWarn(free: gb / 2, now: 300) && p.shouldWarn(free: gb / 2, now: 371), "nearly full is not repeated after 3 min")
        check(!p.shouldWarn(free: 5 * gb + 1, now: 400) && !p.shouldWarn(free: 4 * gb, now: 430), "warned again around the limit")
        check(!p.shouldWarn(free: 7 * gb, now: 460) && p.shouldWarn(free: 4 * gb, now: 490), "no warning for a new shortage")
        check((freeBytes(at: NSTemporaryDirectory()) ?? 0) > 0, "free space not readable")
        return failures
    }
}
