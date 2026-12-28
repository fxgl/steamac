import CStackSample
import Darwin
import Foundation
import QuartzCore

/// Logs where the main thread is stuck. Some launchers stopped answering for minutes at a time
/// until the player killed them (STEAMAC-MQ), and the log showed only that polling had paused.
///
/// A thread of its own asks the main queue for an answer once a second. None for `thresholds`
/// seconds: the main thread's stack goes to the log, and with it into the crash report of a VM
/// that is killed afterwards. The clock stops while the Mac sleeps.
final class MainThreadWatchdog {
    static let thresholds: [TimeInterval] = [10, 20, 60, 300]
    /// A crash report keeps this much of a log line (CrashReporting.breadcrumb).
    private static let lineLength = 560

    private let thresholds: [TimeInterval]
    private let period: TimeInterval
    private let report: (String) -> Void
    private let mainThread: thread_act_t
    private let stack: (low: UInt, high: UInt)
    private let lock = NSLock()
    private var answered = true
    private var stopped = false

    /// On the main thread.
    init(thresholds: [TimeInterval] = MainThreadWatchdog.thresholds, period: TimeInterval = 1,
         report: @escaping (String) -> Void = { log($0) }) {
        dispatchPrecondition(condition: .onQueue(.main))
        self.thresholds = thresholds
        self.period = period
        self.report = report
        mainThread = mach_thread_self()
        let high = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stack = (high - UInt(pthread_get_stacksize_np(pthread_self())), high)
    }

    func start() {
        let thread = Thread { self.run() }
        thread.name = "steamac.main-watchdog"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() { lock.withLock { stopped = true } }

    private func run() {
        var asked = CACurrentMediaTime(), previous = asked, level = 0
        while !lock.withLock({ stopped }) {
            let now = CACurrentMediaTime()
            // This thread did not run either: the whole process was held up, not the main thread.
            if now - previous > period + 3 { asked += now - previous }
            previous = now
            if lock.withLock({ answered }) {
                if level > 0 { report(String(format: "main thread: answers again after %.0f s", now - asked)) }
                level = 0
                asked = now
                lock.withLock { answered = false }
                DispatchQueue.main.async { self.lock.withLock { self.answered = true } }
            } else if level < thresholds.count, now - asked >= thresholds[level] {
                level += 1
                describe(blockedFor: now - asked)
            }
            Thread.sleep(forTimeInterval: period)
        }
    }

    private func describe(blockedFor seconds: TimeInterval) {
        var info = thread_basic_info()
        var words = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let known = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(words)) {
                thread_info(mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &words)
            }
        } == KERN_SUCCESS
        let state: String
        switch known ? info.run_state : 0 {
        case TH_STATE_RUNNING: state = "running"
        case TH_STATE_WAITING: state = "waiting"
        case TH_STATE_UNINTERRUPTIBLE: state = "waiting in the kernel"   // paging, disk
        case TH_STATE_STOPPED, TH_STATE_HALTED: state = "stopped"
        default: state = "unknown"
        }
        var frames = [UInt](repeating: 0, count: 48)
        let count = steamac_sample_stack(mainThread, stack.low, stack.high, &frames, frames.count)
        report(String(format: "main thread: no answer for %.0f s, %@, CPU %.1f s; stack, innermost first:", seconds, state,
                      Double(info.user_time.seconds + info.system_time.seconds)
                          + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6))
        var line = ""
        for frame in frames.prefix(count).map(Self.name) {
            if !line.isEmpty, line.utf8.count + frame.utf8.count > Self.lineLength {
                report("main thread:   \(line)")
                line = ""
            }
            line += (line.isEmpty ? "" : " < ") + frame
        }
        report("main thread:   \(line.isEmpty ? "not readable" : line)")
    }

    /// "AppKit+0x1f04 _NSEventThread+152": the offset finds the exact place with that build's
    /// symbols (the launcher's dSYM), the name is the nearest one macOS exports.
    private static func name(_ pc: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: pc), &info) != 0, let base = info.dli_fbase, let path = info.dli_fname else {
            return "0x" + String(pc, radix: 16)
        }
        let image = (String(cString: path) as NSString).lastPathComponent
        var text = image + "+0x" + String(pc - UInt(bitPattern: base), radix: 16)
        if let symbol = info.dli_sname, let address = info.dli_saddr {
            text += " " + String(cString: symbol).prefix(80) + "+\(pc - UInt(bitPattern: address))"
        }
        return text
    }

    /// --selftest-stall, on the main thread: a blocked main thread is reported with its stack.
    static func selfCheck() -> String? {
        let lock = NSLock()
        var lines: [String] = []
        let watchdog = MainThreadWatchdog(thresholds: [0.3], period: 0.05) { line in lock.withLock { lines.append(line) } }
        watchdog.start()
        defer { watchdog.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        guard lock.withLock({ lines.isEmpty }) else { return "watchdog: a running main thread reported: \(lines)" }
        Thread.sleep(forTimeInterval: 0.8)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let text = lock.withLock { lines.joined(separator: "\n") }
        guard text.contains("no answer for"), text.contains("waiting"), text.contains("steamac-vm+0x"),
              text.contains("Foundation+0x"), text.contains("answers again") else {
            return "watchdog: a blocked main thread was not described: \(text)"
        }
        return nil
    }
}
