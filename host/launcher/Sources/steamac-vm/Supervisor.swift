import Darwin
import Foundation

/// The process the user starts. libkrun ends a VM by `_exit()`ing its process (power-off *and*
/// reboot), so each boot runs in a child process (`STEAMAC_VM_CHILD=1`, same argv) while this
/// supervisor stays in the foreground: it owns gvproxy (restarted per boot), restores the
/// terminal, forwards signals, cleans up, and relaunches the VM when the child left a reboot
/// marker (guest-initiated restart). Info.plist's LSUIElement keeps the supervisor out of the
/// Dock while the VM runs: it doesn't start AppKit, so its Finder launch doesn't bounce beside
/// the VM process's icon. Whoever shows UI (VM window, first run, crash offer, launch alerts)
/// switches itself to `.regular`.
enum Supervisor {
    static let childEnv = "STEAMAC_VM_CHILD"
    static let runDirEnv = "STEAMAC_RUN_DIR"
    static let netSockEnv = "STEAMAC_NET_SOCK"
    static let bootEnv = "STEAMAC_BOOT"
    static let frameEnv = "STEAMAC_WINDOW_FRAME"
    private static let shrinkEnv = "STEAMAC_SHRINK_BOOT"

    static var isChild: Bool { ProcessInfo.processInfo.environment[childEnv] == "1" }
    static var runDir: String? { ProcessInfo.processInfo.environment[runDirEnv] }
    static var netSocket: String? { ProcessInfo.processInfo.environment[netSockEnv] }
    static var bootNumber: Int { Int(ProcessInfo.processInfo.environment[bootEnv] ?? "1") ?? 1 }
    static var windowFrame: String? { ProcessInfo.processInfo.environment[frameEnv] }
    static var isShrinkBoot: Bool { isChild && ProcessInfo.processInfo.environment[shrinkEnv] == "1" }
    static func shrinkResultMarker(_ dir: String) -> String { dir + "/shrink-result" }
    static func rebootMarker(_ dir: String) -> String { dir + "/reboot" }
    /// Sparkle prepared an update (SparkleUpdates): it installs once this launcher exits, so no
    /// VM process boots from the bundle again.
    static func updateMarker(_ dir: String) -> String { dir + "/update" }
    private static let profileDriverEnv = "STEAMAC_PROFILE_DRIVER"
    private static let profileLaunchEnv = "STEAMAC_PROFILE_LAUNCH"
    static var profileDriver: LauncherSettings.VulkanDriver? {
        ProcessInfo.processInfo.environment[profileDriverEnv].flatMap(LauncherSettings.VulkanDriver.init(rawValue:))
    }
    static var profileLaunchAppID: Int? {
        ProcessInfo.processInfo.environment[profileLaunchEnv].flatMap(Int.init)
    }
    private struct ProfileBoot: Codable { let driver: String; let appid: Int }
    static func queueProfileBoot(driver: LauncherSettings.VulkanDriver, appid: Int) -> Bool {
        guard let dir = runDir else { return false }
        do {
            try JSONEncoder().encode(ProfileBoot(driver: driver.rawValue, appid: appid))
                .write(to: URL(fileURLWithPath: dir + "/profile-boot.json"), options: .atomic)
            return true
        } catch {
            log("profiles: cannot queue driver restart: \(error)")
            return false
        }
    }

    private static let signalQueue = DispatchQueue(label: "steamac.signals")
    // Accessed only on signalQueue.
    nonisolated(unsafe) private static var childPid: pid_t = 0
    nonisolated(unsafe) private static var offerCancelled = false
    /// The running VM process (0 between boots).
    static var vmPid: pid_t { signalQueue.sync { childPid } }
    nonisolated(unsafe) private static var signalSources: [DispatchSourceSignal] = []

    /// Remove /tmp/steamac-<pid> run dirs whose launcher is gone (left behind by kill -9).
    /// Only our own directories qualify; a pid that is alive (even if reused) is left alone.
    private static func sweepStaleRunDirs() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: "/tmp") else { return }
        var removed: [String] = []
        for name in entries where name.hasPrefix("steamac-") {
            guard let pid = pid_t(name.dropFirst("steamac-".count)), pid > 0 else { continue }
            let path = "/tmp/" + name
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else { continue }
            guard kill(pid, 0) == -1 && errno == ESRCH else { continue }
            if (try? fm.removeItem(atPath: path)) != nil { removed.append(path) }
        }
        if !removed.isEmpty {
            log("removed stale run dir\(removed.count == 1 ? "" : "s") of dead launchers: \(removed.joined(separator: ", "))")
        }
    }

    /// `resolve` reads the command line + saved settings again before every boot, so next-start
    /// settings changed in the Settings window ("Restart VM to apply") take effect on relaunch.
    static func run(launchGame: Int?, resolve: () throws -> Options) -> Never {
        var pendingGame = launchGame
        sweepStaleRunDirs()
        // sun_path is 104 bytes on macOS: keep the run dir short.
        let dir = "/tmp/steamac-\(getpid())"
        try? FileManager.default.removeItem(atPath: dir)
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fatal("cannot create \(dir): \(error)")
        }
        RollingLog.launcher.open(dir: dir)

        var savedTermios: termios?
        if Console.ownsTerminal {
            var t = termios()
            if tcgetattr(STDIN_FILENO, &t) == 0 { savedTermios = t }
        }

        var gvproxy: Gvproxy?
        var remotePlay: RemotePlayRelay?

        func cleanup() {
            remotePlay?.stop()
            gvproxy?.stop()
            try? FileManager.default.removeItem(atPath: dir)
            if var t = savedTermios { tcsetattr(STDIN_FILENO, TCSANOW, &t) }
        }

        // Forward termination/dump signals to the VM process (it implements the policy:
        // first request = guest power key, a later one = force quit). Without a VM, a
        // termination signal cancels the offer, including while exit reports are flushing
        // before any AppKit run loop exists to handle the dismissal.
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGUSR1] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            s.setEventHandler {
                if childPid > 0 {
                    kill(childPid, sig)
                } else if sig != SIGUSR1 && !offerCancelled {
                    offerCancelled = true
                    DispatchQueue.main.async {
                        guard signalQueue.sync(execute: { offerCancelled }) else { return }
                        MainActor.assumeIsolated { CrashOffer.dismiss() }
                    }
                }
            }
            s.resume()
            signalSources.append(s)
        }

        let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var boot = 1
        var frame: String?
        while true {
            CrashReporting.supervisorClearBoot(runDir: dir)
            var o: Options
            do {
                o = try resolve()
            } catch {
                log("error: \(error)")
                cleanup()
                exit(2)
            }
            // Consume once: the following reboot returns to the saved global driver.
            let profilePath = dir + "/profile-boot.json"
            let profileBoot = (try? Data(contentsOf: URL(fileURLWithPath: profilePath)))
                .flatMap { try? JSONDecoder().decode(ProfileBoot.self, from: $0) }
            try? FileManager.default.removeItem(atPath: profilePath)
            if let raw = profileBoot?.driver, let driver = LauncherSettings.VulkanDriver(rawValue: raw) {
                o.vulkanDriver = driver
            }
            // Another launcher's VM writing this disk: refuse before anything starts (the VM process
            // holds the lock; see DiskLock).
            if let busy = o.disks.first(where: { !$0.readOnly && DiskLock.inUse($0.path) }) {
                let error = DiskLock.InUse(path: busy.path)
                log("error: \(error)")
                MainActor.assumeIsolated { AppBundle.diskInUse(error, game: pendingGame) }
                cleanup()
                exit(1)
            }
            do {
                try DiskGrower.applyPending(runDir: dir, disks: o.disks)
            } catch {
                log("grow-disk: \(error)")
                MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS disk could not be grown", error.localizedDescription) }
                cleanup()
                exit(1)
            }
            // A Shrink Disk on one of the disks: continue it from the journal on the disk (queued
            // by Settings, or left by a launcher that went away). An unfinished filesystem
            // phase gets one offline pass before the supervisor decides whether it can boot.
            let shrinkBoot: Bool
            do {
                shrinkBoot = try DiskShrinker.resume(runDir: dir, disks: o.disks) == .guestPass
            } catch {
                log("shrink-disk: \(error)")
                MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS disk could not be shrunk", error.localizedDescription) }
                cleanup()
                exit(1)
            }
            // No disk yet (app bundle first run): the VM process shows the first-run sheet instead.
            gvproxy = nil
            if o.network && !o.needsDisk {
                guard let bin = Gvproxy.locate(explicit: o.gvproxyPath) else {
                    log("error: gvproxy not found (run host/launcher/fetch-gvproxy.sh, pass --gvproxy PATH, or --no-net)")
                    cleanup()
                    exit(1)
                }
                let g = Gvproxy(runDir: dir)
                gvproxy = g
                do {
                    try g.start(binary: bin, sshPort: o.sshPort)
                } catch {
                    log("error: \(error)")
                    cleanup()
                    exit(1)
                }
                if o.lanRemotePlay {
                    let relay = RemotePlayRelay(proxy: g)
                    do {
                        try relay.start()
                        remotePlay = relay
                    } catch {
                        log("remote-play: disabled for this boot: \(error); port conflict or Local Network/firewall permission may block discovery")
                    }
                }
                if !o.portForwards.isEmpty {
                    g.applyPortForwards(o.portForwards)
                }
            }
            var env = ProcessInfo.processInfo.environment
            env[childEnv] = "1"
            env[runDirEnv] = dir
            env[bootEnv] = String(boot)
            env[netSockEnv] = gvproxy?.vfkitSocket
            env[frameEnv] = frame
            env[profileDriverEnv] = profileBoot?.driver
            env[profileLaunchEnv] = profileBoot.map { String($0.appid) }
            // A setup or disk maintenance pass doesn't start Steam. Consume the shortcut on
            // the first real boot only, never on a subsequent guest reboot.
            let shortcut = shrinkBoot || o.needsDisk ? nil : pendingGame
            if let id = shortcut {
                pendingGame = nil
                env[profileLaunchEnv] = String(id)
                let settings = LauncherSettings.shared
                let graphics = settings.graphics(for: settings.profile(for: id))
                if graphics.engine == .vulkan, !o.explicit.contains("--vulkan-driver"),
                   graphics.driver != o.vulkanDriver, graphics.driver.unavailableReason == nil {
                    o.vulkanDriver = graphics.driver
                    env[profileDriverEnv] = graphics.driver.rawValue
                }
            }
            env[shrinkEnv] = shrinkBoot ? "1" : nil
            let shrinkResult = shrinkResultMarker(dir)
            if shrinkBoot { try? FileManager.default.removeItem(atPath: shrinkResult) }
            CrashReporting.supervisorBoot(o, boot: boot, runDir: dir, env: &env)
            let vmExit = spawnAndWait(exe, CommandLine.arguments, env)
            let status = vmExit.status
            if var t = savedTermios { tcsetattr(STDIN_FILENO, TCSANOW, &t) }
            remotePlay?.stop()
            remotePlay = nil
            gvproxy?.stop()
            if CrashReporting.terminationSignals.contains(vmExit.signal) {
                log("VM process terminated by \(CrashReporting.signalName(vmExit.signal)) (a termination request, not a crash)")
                // After startup the VM handles these signals as a graceful shutdown. A signal
                // death here means it never got far enough to hand the shortcut to Steam.
                if let shortcut {
                    MainActor.assumeIsolated { AppBundle.shortcutFailed(shortcut, interrupted: true) }
                }
            } else if vmExit.signal == SIGPIPE {
                log("VM process ended by SIGPIPE (an output pipe closed; not a crash)")
            }
            CrashReporting.vmExited(vmExit)

            // Do not take any reboot/update marker from the one-shot VM. Complete or safely
            // cancel the operation first. Unexpected termination leaves the on-disk journal.
            if shrinkBoot && status == 0 {
                let result = try? String(contentsOfFile: shrinkResult, encoding: .utf8)
                try? FileManager.default.removeItem(atPath: shrinkResult)
                let failure = result.flatMap { $0.hasPrefix("failed ") ? String($0.dropFirst("failed ".count)) : nil }
                let reason = failure.map(DiskShrinker.displayFailure)
                do {
                    if try DiskShrinker.finishGuestPass(disks: o.disks, checkedByGuest: result == "done", failure: failure) == .idle {
                        let detail = reason.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "The shrink boot finished without fitting the filesystem to the chosen size. Check the log, free space inside SteamOS, or try again.")
                        log("shrink-disk: \(detail); starting SteamOS with the original partition table")
                        MainActor.assumeIsolated {
                            AppBundle.alertIfLaunchedFromFinder("SteamOS disk could not be shrunk", detail)
                        }
                    }
                } catch {
                    let detail = [reason, error.localizedDescription].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                    log("shrink-disk: \(detail)")
                    MainActor.assumeIsolated {
                        AppBundle.alertIfLaunchedFromFinder("SteamOS disk could not be shrunk", detail)
                    }
                    cleanup()
                    exit(1)
                }
                boot += 1
                continue
            }
            let marker = rebootMarker(dir)
            if FileManager.default.fileExists(atPath: updateMarker(dir)), FileManager.default.fileExists(atPath: marker) {
                try? FileManager.default.removeItem(atPath: marker)
                log("update: not booting again: the prepared update installs now that the launcher exits")
            }
            if !shrinkBoot, let contents = try? String(contentsOfFile: marker, encoding: .utf8) {
                try? FileManager.default.removeItem(atPath: marker)
                let text = contents.trimmingCharacters(in: .whitespacesAndNewlines)
                if text == firstRunMarker {
                    log("disk image chosen: starting the VM")
                    continue
                }
                boot += 1
                frame = text
                log("guest rebooted (VM exit status \(status)): starting boot #\(boot)")
                continue
            }
            // Unexpected exit (crash, error): offer Report a Problem before cleaning up (the
            // report reads this session's logs from the run dir).
            if CrashReporting.unexpectedExit(status: status, runDir: dir), CrashOffer.wanted(o) {
                MainActor.assumeIsolated {
                    CrashOffer.run(status: status, options: o, runDir: dir, cancelled: {
                        signalQueue.sync { offerCancelled }
                    })
                }
            }
            cleanup()
            exit(status)
        }
    }

    /// Reboot-marker contents written by the first-run sheet (not a reboot: boot number unchanged).
    static let firstRunMarker = "firstrun"

    /// posix_spawn (same process group, so the VM process can own the terminal) + waitpid. The
    /// exit details (jetsam) and final memory footprint are read from the zombie before reaping.
    private static func spawnAndWait(_ exe: String, _ argv: [String], _ env: [String: String]) -> VMExit {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Default signal dispositions in the child (we ignore the forwarded ones here). SIGPIPE
        // stays ignored, as in this process (main.swift).
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGUSR1] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var noMask = sigset_t()
        sigemptyset(&noMask)
        posix_spawnattr_setsigmask(&attr, &noMask)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, exe, nil, &attr, cArgs, cEnv)
        guard rc == 0 else {
            log("error: cannot start VM process: \(String(cString: strerror(rc)))")
            return VMExit(status: 1)
        }
        signalQueue.sync {
            childPid = pid
            offerCancelled = false
        }
        defer { signalQueue.sync { childPid = 0 } }
        var exit = VMExit(status: 1, pid: pid)
        // NOTE_EXIT fires when the process becomes a zombie; its data carries NOTE_EXIT_DETAIL
        // bits (NOTE_EXIT_MEMORY = jetsam, the kernel's jetsam cause in the high bits). Not
        // registered if it already exited (ESRCH).
        let kq = kqueue()
        if kq >= 0 {
            var change = Darwin.kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                                       fflags: UInt32(NOTE_EXIT) | UInt32(NOTE_EXIT_DETAIL), data: 0, udata: nil)
            if kevent(kq, &change, 1, nil, 0, nil) == 0 {
                var event = Darwin.kevent()
                var n: Int32
                repeat { n = kevent(kq, nil, 0, &event, 1, nil) } while n < 0 && errno == EINTR
                if n == 1 && event.fflags & UInt32(NOTE_EXIT_DETAIL) != 0 {
                    exit.detail = UInt32(truncatingIfNeeded: event.data)
                }
            }
            close(kq)
        }
        // Like footprint, this is available only until waitpid reaps our child.
        exit.reason = VMExit.KernelReason.read(pid: pid, includeSender: CrashReporting.collectSignalSender)
        exit.peakFootprint = VMExit.footprint(pid: pid)?.peak
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno != EINTR { return exit }
        }
        // WIFEXITED / WEXITSTATUS / WTERMSIG (macros are not imported into Swift).
        let low = status & 0x7f
        exit.status = low == 0 ? (status >> 8) & 0xff : 128 + low
        return exit
    }
}
