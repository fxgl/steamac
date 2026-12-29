import Combine
import Darwin
import Foundation
import kcdata
import MachO
import Metal
import QuartzCore
import Sentry
import Security
import SystemConfiguration

/// Crash and error reporting through Sentry (self-hosted, sentry.fxgam.es). Opt-out: Settings >
/// General "Send crash reports and diagnostics" (`sendCrashReports`, on by default, also shown
/// in the setup assistant's Set Up step); `--no-crash-reports` or
/// `STEAMAC_SENTRY=0` turn it off for one run. Off = the SDK is never started (no network).
///
/// Both processes report: the supervisor (launcher role) and every VM process (vm role; native
/// crashes there come from Metal/MoltenVK asserts, libkrun/virglrenderer aborts and panics that
/// cross libkrun's C API). Each role has its own SDK cache, so a VM-process crash is uploaded
/// when the next VM process starts. The supervisor routes stderr through a pipe (StderrTap): every
/// line of both processes (launcher log, MoltenVK, libkrun/virglrenderer) reaches the terminal or
/// log file unchanged and also becomes a scrubbed breadcrumb, and the few error patterns worth a
/// report (guest GPU context fatal, pipeline compile failures, Rust panics) are recognised there.
/// Volume is kept low: one event per fingerprint per process, a small per-kind and total budget,
/// and a persistent "already reported" list per fingerprint.
enum CrashReporting {
    static let dsn = "https://2af7807225b4fc150d9436d1f16165b8@sentry.fxgam.es/39"
    static let disableEnv = "STEAMAC_SENTRY"
    static let debugEnv = "STEAMAC_SENTRY_DEBUG"
    static let runIdEnv = "STEAMAC_RUN_ID"
    static let noFlag = "--no-crash-reports"

    /// Settings / first-run explanation (one line) and the "What is sent" list.
    static let summary = String(localized: "Crash reports and rare errors go to the FX Steam Launcher developers (Sentry). No personal data.")
    static let whatIsSent = [
        String(localized: "Crash reports of the launcher and the VM process: crash reason, stack traces, loaded libraries."),
        String(localized: "A few errors: guest GPU context lost, shader pipeline compile failures (with failing Metal shader source: up to two scrubbed attachments of 256 KiB per process), libkrun panics, failed disk creation or first-start setup, VM stopped unexpectedly or killed (with the Mac's memory use), SteamOS not responding."),
        String(localized: "The launcher's last ~200 log lines (launcher, MoltenVK, libkrun and virglrenderer messages; home folder paths shortened to ~) and the boot stages."),
        String(localized: "Versions and setup: app, macOS, libkrun/virglrenderer/MoltenVK builds, kernel, SteamOS build, Mac model, GPU, VM CPUs/RAM/display mode, game App IDs."),
        String(localized: "A random install ID (not linked to you) to count affected Macs."),
        String(localized: "Never: your name, user or computer name, IP address, Steam account, game titles, files, or the SteamOS console."),
    ]

    enum Role: String { case launcher, vm }

    enum Kind: String {
        case gpuContextFatal = "gpu-context-fatal"
        case pipelineCompile = "pipeline-compile-failed"
        case rustPanic = "rust-panic"
        case provisionFailed = "provision-failed"
        case diskCreationFailed = "disk-creation-failed"
        case installationIncomplete = "installation-incomplete"
        case vmExited = "vm-exited-unexpectedly"
        case vmKilled = "vm-killed"
        case notResponding = "steamos-not-responding"
        case test = "test-event"

        var title: String {
            switch self {
            case .gpuContextFatal: return "Guest GPU context fatal"
            case .pipelineCompile: return "Pipeline compile failed"
            case .rustPanic: return "Rust panic"
            case .provisionFailed: return "SteamOS first-start setup failed"
            case .diskCreationFailed: return "Disk creation failed"
            case .installationIncomplete: return "App installation is incomplete"
            case .vmExited: return "VM exited unexpectedly"
            case .vmKilled: return "VM process killed"
            case .notResponding: return "SteamOS not responding"
            case .test: return "Sentry test event"
            }
        }

        /// The same fingerprint is reported again only after this long (persistent list).
        var quietPeriod: TimeInterval {
            switch self {
            case .pipelineCompile: return 30 * 86400   // first occurrence per shader message
            case .installationIncomplete: return .infinity   // once per installation, not daily
            case .test: return 0
            default: return 86400
            }
        }

        /// Reports of this kind per process.
        var budget: Int {
            switch self {
            case .gpuContextFatal, .vmExited, .vmKilled, .notResponding, .provisionFailed, .diskCreationFailed: return 2
            case .installationIncomplete: return 1
            default: return 5
            }
        }
    }

    // MARK: state

    private static let lock = NSLock()
    /// Serialize VM scope changes and their file publication (focus, kernel scan, memory timer).
    private static let vmContextLock = NSLock()
    nonisolated(unsafe) private static var role = Role.launcher
    nonisolated(unsafe) private static var configured = false
    nonisolated(unsafe) private(set) static var running = false
    /// Why this run is off regardless of the setting (`--no-crash-reports`, STEAMAC_SENTRY=0).
    nonisolated(unsafe) private static var runOverride: String?
    nonisolated(unsafe) private static var test = false
    nonisolated(unsafe) private static var tags: [String: String] = [:]
    nonisolated(unsafe) private static var reportedThisProcess: [String: Bool] = [:]
    nonisolated(unsafe) private static var kindCounts: [Kind: Int] = [:]
    nonisolated(unsafe) private static var settingsSubscription: AnyCancellable?
    nonisolated(unsafe) private static var tap: StderrTap?
    /// Supervisor: run dir of the current boot (VM-process tags, user-exit marker).
    nonisolated(unsafe) private static var runDir: String?
    nonisolated(unsafe) private static var lineScanner = LineScanner()
    nonisolated(unsafe) private static var failedShaderAttachments = FailedShaderAttachments()
    /// The open multi-line message a delayed report was scheduled for (LineScanner.pendingSerial).
    nonisolated(unsafe) private static var scheduledSerial: Int?
    /// Most recent event this process sent (Report a Problem associates its feedback with it).
    nonisolated(unsafe) private static var lastEvent: String?
    /// Supervisor: host memory pressure while the VM runs.
    private static let memoryWatch = MemoryWatch()
    /// KosmicKrisp's line about its largest recording, usually long before the kernel kills the VM
    /// for it: by then the breadcrumbs no longer hold it (STEAMAC-P4).
    nonisolated(unsafe) private static var commandStorage: String?

    private static func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static var releaseName: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let commit = info["SteamacGitCommit"] as? String ?? "unknown"
        return "\(LauncherSettings.defaultDomain)@\(version)+\(commit)"
    }

    /// What kind of build this is (tag `build_kind`; the environment unless this is a test run).
    enum BuildKind: String {
        /// dist.sh: Developer ID signed by the team it recorded (SteamacDistTeamID) and notarized.
        case release
        /// Any other .app (bundle.sh, ad-hoc or re-signed copies, third-party builds).
        case sourceBuild = "source-build"
        /// The dev launcher work/out/steamac-vm (not a bundle).
        case development
    }

    static let buildKind: BuildKind = {
        guard AppBundle.releaseDefaults else { return .development }
        guard let team = Bundle.main.object(forInfoDictionaryKey: "SteamacDistTeamID") as? String,
              signedByDeveloperID(team: team) else { return .sourceBuild }
        return .release
    }()

    static var environment: String {
        test ? "development" : buildKind.rawValue
    }

    /// The running code's signature is valid and a Developer ID Application certificate of `team`
    /// signed it (Apple's Developer ID requirement). Ad-hoc re-signing drops the team; Info.plist
    /// is sealed by the signature, so the key cannot be added to a signed copy either.
    private static func signedByDeveloperID(team: String) -> Bool {
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return false }
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static var cacheDir: String {
        NSHomeDirectory() + "/Library/Caches/" + LauncherSettings.defaultDomain + "/sentry/" + role.rawValue
    }

    /// Random install ID shared by both processes (the SDK's own one is per cache directory):
    /// counts affected Macs, nothing else.
    static let installID: String = {
        let path = AppBundle.appSupportDir + "/crash-reports-install-id"
        if let s = try? String(contentsOfFile: path, encoding: .utf8), UUID(uuidString: s) != nil { return s }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(atPath: AppBundle.appSupportDir, withIntermediateDirectories: true)
        try? id.write(toFile: path, atomically: true, encoding: .utf8)
        return id
    }()

    /// The saved setting, read from the defaults store (the supervisor also sees changes the VM
    /// process's Settings window made).
    private static var settingAllows: Bool {
        LauncherSettings.shared.defaults.object(forKey: LauncherSettings.Key.sendCrashReports.rawValue) as? Bool ?? true
    }

    static var collectSignalSender: Bool {
        locked { running } && settingAllows
    }

    // MARK: setup

    /// Once per process, after the options are resolved. Self-tests never report (except the
    /// Sentry tests); `--create-disk` does.
    static func setUp(options: Options, settings: LauncherSettings) {
        let isTest = options.sentryTestEvent || options.sentryTestCrash != nil
        if options.isSelftest && options.createDisk == nil && !isTest { return }
        role = Supervisor.isChild ? .vm : .launcher
        test = isTest
        runOverride = options.noCrashReports
            ? (options.explicit.contains(noFlag) ? noFlag : "\(disableEnv)=0") : nil
        configured = true
        // Supervisor: tap stderr of both processes: the session log Report a Problem attaches
        // (always) and, while reporting is on, breadcrumbs and error patterns. Memory pressure
        // changes go to that log too (and into "VM process killed" reports).
        if role == .launcher && !options.isSelftest {
            tap = StderrTap.install { line in
                RollingLog.launcher.append(line)
                if line.hasPrefix("error: unable to open output file '") {
                    MetalCompilerCache.noteDenial(line, defaults: settings.defaults)
                }
                observe(line: line)
            }
            memoryWatch.start()
        }
        if let reason = runOverride {
            // The local problem-report bundle still uses the VM's snapshots when sending is off.
            if role == .vm { vmContext(bootTags(cmdline: options.cmdline, boot: Supervisor.bootNumber)) }
            log("crash reporting: off for this run (\(reason))")
            return
        }
        if options.sentryTestCrash == "metal" { setenv("MTL_DEBUG_LAYER", "1", 1) }   // before Metal starts
        hostTags(options: options)
        if role == .vm {
            vmTags(options: options)
            // Settings window / first-run checkbox: apply right away in this process.
            settingsSubscription = settings.$sendCrashReports.dropFirst().removeDuplicates().sink { on in
                DispatchQueue.main.async { on ? start() : stop(reason: "turned off in Settings") }
            }
        }
        guard settings.sendCrashReports else {
            log("crash reporting: off (Settings > Help and Diagnostics)")
            return
        }
        start()
    }

    private static func start() {
        guard configured, runOverride == nil, !locked({ running }) else { return }
        prepareScrubber()
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        let currentTags = locked { tags }
        SentrySDK.start { o in
            o.dsn = dsn
            o.releaseName = releaseName
            o.environment = environment
            o.debug = ProcessInfo.processInfo.environment[debugEnv] == "1"
            o.cacheDirectoryPath = cacheDir
            o.sendDefaultPii = false
            o.maxBreadcrumbs = 200
            o.attachStacktrace = false
            o.enableCrashHandler = true
            o.enableUncaughtNSExceptionReporting = true
            o.enableAutoSessionTracking = false
            o.enableAppHangTracking = false
            o.enableWatchdogTerminationTracking = false
            o.enableAutoBreadcrumbTracking = false
            o.enableNetworkBreadcrumbs = false
            o.enableNetworkTracking = false
            o.enableCaptureFailedRequests = false
            o.enableSwizzling = false
            o.enableAutoPerformanceTracing = false
            o.enableFileIOTracing = false
            o.enableCoreDataTracing = false
            o.enableMetricKit = false
            o.sendClientReports = false
            // A SIGPIPE kill is a lost output pipe, not a crash (reports saved by builds that did
            // not ignore SIGPIPE yet are sent at the next start: STEAMAC-10).
            o.beforeSend = { event in isSIGPIPE(event) ? nil : scrub(event: event) }
            o.beforeBreadcrumb = { crumb in
                crumb.message = crumb.message.map(scrub)
                return crumb
            }
            o.initialScope = { scope in
                scope.setTags(currentTags)
                scope.setUser(User(userId: installID))
                return scope
            }
        }
        locked { running = true }
        log("crash reporting: on (\(environment), build \(buildKind.rawValue), \(releaseName))")
    }

    private static func stop(reason: String) {
        guard locked({ running }) else { return }
        SentrySDK.close()
        locked {
            running = false
            lineScanner.discardMetalLoss()
        }
        log("crash reporting: off (\(reason))")
    }

    /// For reports: on / off and why.
    static var statusSummary: String {
        if let r = runOverride { return "off for this run (\(r))" }
        return locked({ running }) ? "on" : "off (Settings > Help and Diagnostics)"
    }

    /// Tags of this process plus, in the supervisor, the VM process's (run dir file); scrubbed
    /// (only reports call this).
    static func tagSnapshot(runDir dir: String?) -> [String: String] {
        var t = locked { tags }
        if role == .launcher, let boot = t["boot"] { mergeVMContext(into: &t, from: dir, boot: boot) }
        return scrubTags(t)
    }

    /// The last event either process of this session sent (run dir file), else this process's.
    static func lastEventId(runDir dir: String?) -> String? {
        if let dir, let s = try? String(contentsOfFile: dir + "/last-event-id", encoding: .utf8) {
            let id = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.count == 32 { return id }
        }
        return locked { lastEvent }
    }

    /// The setting decides whether the SDK runs (supervisor, main thread only: before each boot
    /// and after the VM process ended). SentrySDK.start/close need the main thread, which waits
    /// in waitpid while a VM runs, so reports from the tap thread only check the setting.
    private static func followSetting() {
        guard configured, runOverride == nil, Thread.isMainThread else { return }
        if settingAllows { start() } else { stop(reason: "Settings > Help and Diagnostics") }
    }

    // MARK: tags

    /// Tags are kept as given (none carries user data by construction) and scrubbed where they
    /// leave the process: beforeSend (scope tags included), report() and tagSnapshot. Scrubbing
    /// here would build the identity patterns on every boot, reporting off included.
    private static func setTags(_ new: [String: String], removing: [String] = []) {
        let clean = new.filter { !$0.value.isEmpty }.mapValues { String($0.prefix(200)) }
        let (removed, running) = locked {
            let removed = removing.filter { tags.removeValue(forKey: $0) != nil }
            tags.merge(clean) { $1 }
            return (removed, self.running)
        }
        if running, !removed.isEmpty || !clean.isEmpty {
            SentrySDK.configureScope { scope in
                for key in removed { scope.removeTag(key: key) }
                if !clean.isEmpty { scope.setTags(clean) }
            }
        }
    }

    private enum GPTKPermission: String {
        case allowed, off

        init(cmdline: String) {
            // The guest stages its GPTK tool only when opted in on this boot. The resolved
            // command line excludes unavailable runtimes and respects an explicit =0.
            self = cmdline.split(whereSeparator: \.isWhitespace).contains("steamac.gptk=1") ? .allowed : .off
        }
    }

    private static func bootTags(cmdline: String, boot: Int) -> [String: String] {
        ["boot": String(boot), "gptk": GPTKPermission(cmdline: cmdline).rawValue]
    }

    private static func hostTags(options: Options) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var t = [
            "process": role.rawValue,
            "macos": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "mac_model": sysctlString("hw.model") ?? "?",
            "host_cpus": String(ProcessInfo.processInfo.activeProcessorCount),
            "host_mem_gb": String(ProcessInfo.processInfo.physicalMemory >> 30),
            "gpu": MTLCreateSystemDefaultDevice()?.name ?? "none",
            "vm_cpus": String(options.cpus),
            "vm_mem_mib": String(options.memMiB),
            "vm_cpus_auto": String(options.cpusSource == .auto),
            "vm_mem_auto": String(options.memSource == .auto),
            "build_kind": buildKind.rawValue,
        ]
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacMVKPatchRevision") as? String { t["mvk_patch"] = rev }
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacKosmicKrispRevision") as? String { t["kk_patch"] = rev }
        t["vulkan_driver"] = options.vulkanDriver.rawValue
        t["wmtr"] = options.wmtrLibrary == nil ? "off" : "on"
        for (tag, lib) in [("libkrun", "libkrun.2.dylib"), ("virglrenderer", "libvirglrenderer.1.dylib"),
                           ("moltenvk", "libMoltenVK.dylib"), ("kosmickrisp", "libvulkan_kosmickrisp.dylib")] {
            if let uuid = loadedImageUUID(suffix: "/" + lib) { t[tag] = uuid }
        }
        if let run = ProcessInfo.processInfo.environment[runIdEnv] { t["run"] = run }
        if test { t["test"] = "true" }
        locked { tags.merge(t) { $1 } }
    }

    /// VM process: boot settings, kernel version (scanned from the Image in the background).
    private static func vmTags(options: Options) {
        var context = [
            "display_mode": options.headless ? "headless"
                : "\(options.guestSize.0)x\(options.guestSize.1)@\(options.refreshRate) \(options.fullscreen ? "fullscreen" : "windowed")"
                    + (options.pixelScale > 1 ? " retina \(options.pixelScale)x" : ""),
            "mouse": options.mouseMode.rawValue,
            "network": options.network ? "on" : "off",
            "sound": options.sound ? "on" : "off",
            "metal_cache": MetalCompilerCache.outcome,
        ]
        context.merge(bootTags(cmdline: options.cmdline, boot: Supervisor.bootNumber)) { _, new in new }
        context.merge(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD)) { _, new in new }
        context["metal_instrumentation"] = MetalInstrumentation.current().tag
        vmContext(context)
        let kernel = options.kernel
        guard !kernel.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            if let k = kernelVersion(image: kernel) { vmContext(["kernel": k]) }
        }
    }

    private static let vmTagsFile = "/sentry-tags.json"
    private static let vmTagKeys: Set<String> = [
        "boot", "display_mode", "kernel", "steamos_build", "layer", "network", "sound", "mouse", "appid",
        "game_gfx", "gptk", "metal_cache", "metal_hud", "metal_hud_injected", "metal_hud_requested",
        "metal_hud_driver", "metal_instrumentation",
    ]

    /// VM-process tags the supervisor's reports carry too (run dir file, read at report time).
    private static func vmContext(_ new: [String: String], removing: [String] = []) {
        vmContextLock.lock()
        defer { vmContextLock.unlock() }
        setTags(new, removing: removing)
        guard role == .vm, let dir = Supervisor.runDir else { return }
        let snapshot = locked { tags }
        writeVMContext(snapshot, to: dir)
    }

    private static func writeVMContext(_ snapshot: [String: String], to dir: String) {
        do {
            let data = try JSONSerialization.data(withJSONObject: snapshot.filter { vmTagKeys.contains($0.key) })
            try data.write(to: URL(fileURLWithPath: dir + vmTagsFile), options: .atomic)
        } catch {
            // Prefer no child context to stale focus tags if the run dir can no longer be written.
            discardVMContext(in: dir)
        }
    }

    private static func discardVMContext(in dir: String) {
        try? FileManager.default.removeItem(atPath: dir + vmTagsFile)
    }

    private static func mergeVMContext(into tags: inout [String: String], from dir: String?, boot: String) {
        guard let dir, let data = FileManager.default.contents(atPath: dir + vmTagsFile),
              var vm = (try? JSONSerialization.jsonObject(with: data)) as? [String: String], vm["boot"] == boot
        else { return }
        // The child's resolved boot options supersede the supervisor's pre-spawn options.
        if let permission = vm.removeValue(forKey: "gptk") { tags["gptk"] = permission }
        tags.merge(vm) { old, _ in old }
    }

    /// Persist independently of the breadcrumb ring: shader/encoder logs can evict the HUD
    /// toggle long before a crash (STEAMAC-3). The supervisor copies these tags at report time.
    static func metalHUDChanged() {
        guard configured, role == .vm else { return }
        vmContext(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD))
    }

    /// The serial VM memory timer observes dyld changes even when the HUD setting did not change.
    static func metalInstrumentationChanged(_ summary: String) {
        guard configured, role == .vm else { return }
        vmContext(["metal_instrumentation": summary])
    }

    /// VM process: focus selects a running game's actual path, never its configured preference.
    static func trackGameContext(_ progress: BootProgress) {
        guard configured, role == .vm else { return }
        observeGameContext(progress) { vmContext($0, removing: $1) }
    }

    private struct FocusedGame {
        struct Run { var path: GuestGraphicsPath? }
        var appid: Int?
        var runs: [Int: Run] = [:]
        var path: GuestGraphicsPath? { appid.flatMap { runs[$0]?.path } }

        mutating func focus(_ focus: GuestFocus) {
            if case .game(let id) = focus, id > 0 {
                appid = id
            } else {
                appid = nil
                if focus == .sessionEnded { runs.removeAll() }
            }
        }

        mutating func receive(_ event: GuestGameEvent) {
            switch event {
            case .start(let id): runs[id] = Run(path: nil)
            case .gfx(let id, let path): runs[id]?.path = path
            case .exit(let id): runs.removeValue(forKey: id)
            case .memory, .proton: break
            }
        }
    }

    private static func observeGameContext(_ progress: BootProgress, publish: @escaping ([String: String], [String]) -> Void) {
        var game = FocusedGame()
        func update(_ change: (inout FocusedGame) -> Void) {
            let (oldID, oldPath) = (game.appid, game.path)
            change(&game)
            let (id, path) = (game.appid, game.path)
            guard oldID != id || oldPath != path else { return }
            var new: [String: String] = [:]
            var removing: [String] = []
            if oldPath != path {
                if let path { new["game_gfx"] = path.rawValue } else { removing.append("game_gfx") }
            }
            if oldID != id {
                if let id { new["appid"] = String(id) } else { removing.append("appid") }
            }
            publish(new, removing)
        }

        let previousFocus = progress.onFocus
        progress.onFocus = { focus in update { $0.focus(focus) }; previousFocus?(focus) }
        let previousGameEvent = progress.onGameEvent
        progress.onGameEvent = { event in
            switch event {
            case .start, .gfx, .exit: update { $0.receive(event) }
            case .memory, .proton: break
            }
            previousGameEvent?(event)
        }
    }

    /// hvc0 lines of interest (the console itself is never reported): the initramfs names the
    /// SteamOS build it boots and the steamac layer release.
    static func consoleLine(_ raw: String) {
        guard configured, raw.contains("steamac-init: ") else { return }
        if let r = raw.range(of: "steamac-init: rootfs-"), let b = raw.range(of: "BUILD_ID=", range: r.upperBound..<raw.endIndex) {
            let id = raw[b.upperBound...].prefix { !$0.isWhitespace }
            if !id.isEmpty { vmContext(["steamos_build": String(id)]) }
        } else if let r = raw.range(of: "steamac-init: steamac layer "), let c = raw.range(of: ": ", range: r.upperBound..<raw.endIndex) {
            let release = raw[c.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !release.isEmpty { vmContext(["layer": release]) }
        }
    }

    // MARK: supervisor hooks

    /// Drop the previous boot's diagnostics before resolving options or launching helpers for
    /// the next one. First-run handoff can also start a new child without incrementing `boot`.
    static func supervisorClearBoot(runDir dir: String) {
        guard configured, role == .launcher else { return }
        discardVMContext(in: dir)
        setTags([:], removing: ["gptk", "boot"])
    }

    /// Before each boot: follow the setting, remember the run dir, give the VM process the run id.
    static func supervisorBoot(_ o: Options, boot: Int, runDir dir: String, env: inout [String: String]) {
        guard configured, role == .launcher else { return }
        try? FileManager.default.removeItem(atPath: dir + "/user-exit")
        try? FileManager.default.removeItem(atPath: dir + "/gpu-history.txt")
        locked {
            runDir = dir
            lineScanner.resetExitDiagnostics()
            commandStorage = nil
        }
        let run = locked { tags["run"] } ?? String(format: "%08x", arc4random())
        env[runIdEnv] = run
        var current = bootTags(cmdline: o.cmdline, boot: boot)
        current.merge(["run": run, "vm_cpus": String(o.cpus), "vm_mem_mib": String(o.memMiB),
                       "vm_cpus_auto": String(o.cpusSource == .auto), "vm_mem_auto": String(o.memSource == .auto),
                       "vulkan_driver": o.vulkanDriver.rawValue, "wmtr": o.wmtrLibrary == nil ? "off" : "on"]) { _, new in new }
        setTags(current)
        memoryWatch.reset()
        followSetting()
    }

    /// VM process: the user asked the VM to stop (window close, menu, signal, restart).
    static func noteUserExit() {
        guard let dir = Supervisor.runDir else { return }
        FileManager.default.createFile(atPath: dir + "/user-exit", contents: nil)
    }

    /// Exit status of a force quit (a second shutdown request, the app menu's Force Quit). It tells
    /// the supervisor the user asked for it without the user-exit marker, which is a file: with the
    /// Mac's disk full it was never written, and a force quit during the guest's shutdown was
    /// reported as "VM process exited with status 1" with the crash window (STEAMAC-15: libkrun
    /// logged "No space left on device" flushing the guest disk just before).
    static let forceQuitStatus: Int32 = 3

    /// An expected startup refusal already explained by the VM process (e.g. a disk lock race).
    static let startupRejectedStatus: Int32 = 4

    /// Ways to ask a process to end (logout, `kill`, ^C, the terminal closing). The VM process
    /// handles them (guest power key); one that kills it came before its handlers were installed
    /// (first-run sheet, startup) and is no crash.
    static let terminationSignals: Set<Int32> = [SIGTERM, SIGINT, SIGHUP]

    /// The VM process ended in a way the user did not ask for: a crash signal, SIGKILL, or a
    /// non-zero exit without a user request (window close, menu, signal, restart; a force quit exits
    /// with forceQuitStatus). SIGPIPE (its output pipe closed; ignored since STEAMAC-10, see
    /// main.swift) is no crash either.
    static func unexpectedExit(status: Int32, runDir dir: String) -> Bool {
        guard status != 0, status != forceQuitStatus, status != startupRejectedStatus else { return false }
        let signal = status > 128 ? status - 128 : 0
        if terminationSignals.contains(signal) || signal == SIGPIPE { return false }
        let userExit = FileManager.default.fileExists(atPath: dir + "/user-exit")
        return !(userExit && (signal == 0 || signal == SIGKILL))
    }

    private static func isSIGPIPE(_ event: Event) -> Bool {
        event.exceptions?.contains { ($0.mechanism?.meta?.signal?["number"] as? NSNumber)?.int32Value == SIGPIPE } ?? false
    }

    static let killedSummary = "VM process killed (SIGKILL — memory pressure or force quit)"

    /// "VM process crashed (SIGABRT)" / "VM process killed (SIGKILL …)" / "VM process exited with status 1".
    static func exitSummary(status: Int32) -> String {
        guard status > 128 else { return "VM process exited with status \(status)" }
        let signal = status - 128
        return signal == SIGKILL ? killedSummary : "VM process crashed (\(signalName(signal)))"
    }

    /// UI counterpart; exitSummary stays English in reports and logs.
    static func localizedExitSummary(status: Int32) -> String {
        guard status > 128 else { return String(localized: "VM process exited with status \(status)") }
        let signal = status - 128
        return signal == SIGKILL
            ? String(localized: "VM process killed (SIGKILL — memory pressure or force quit)")
            : String(localized: "VM process crashed (\(signalName(signal)))")
    }

    /// Supervisor: the VM process ended. A multi-line message still collecting lines is reported
    /// whatever the exit; besides, non-zero exits the user did not ask for and every crash
    /// (signal) are. Flushes before the supervisor exits.
    static func vmExited(_ exit: VMExit) {
        guard configured, role == .launcher, let dir = runDir else { return }
        let unexpected = unexpectedExit(status: exit.status, runDir: dir)
        let userExit = FileManager.default.fileExists(atPath: dir + "/user-exit")
        let signal = exit.signal
        followSetting()
        tap?.waitIdle()   // the VM process's last lines are breadcrumbs of this report
        let (pending, last, nativeException) = locked {
            (lineScanner.flushPending(), lineScanner.lastError, lineScanner.nativeException.joined(separator: "\n"))
        }
        for f in pending { report(f.kind, key: f.key, message: f.message, extra: f.extra) }
        guard unexpected else {
            if !pending.isEmpty { flush() }
            return
        }
        var exitTags = ["exit_status": String(exit.status), "signal": signal != 0 ? signalName(signal) : "none",
                        "user_exit": userExit ? "yes" : "no"]
        if signal == SIGKILL {
            // jetsam (the kernel's memory kill) or someone's SIGKILL: Force Quit in the Dock or
            // the Force Quit window, Activity Monitor, kill -9.
            let host = HostMemory.current()
            let pressure = memoryWatch.summary(including: host.pressure)
            let reason = exit.detail == nil ? "unknown" : exit.memoryFlag ? "jetsam" : "not-jetsam"
            let detail = exit.detail.map { " (exit detail 0x\(String($0, radix: 16)))" } ?? ""
            var lines = [
                killedSummary,
                "kernel memory-kill flag (NOTE_EXIT_MEMORY): \(reason == "jetsam" ? "set" : reason == "unknown" ? "unavailable" : "not set")\(detail)",
                exit.footprintSummary(vmMemoryMiB: locked { tags["vm_mem_mib"] }),
                "host memory after exit (may already be reclaimed): " + host.summary,
                "memory pressure since the VM started: " + pressure.text,
            ]
            if let kernel = exit.reason {
                lines.insert("kernel exit reason: namespace=\(kernel.namespace) code=\(kernel.code) (\(exit.killReason))", at: 2)
                exitTags["exit_namespace"] = String(kernel.namespace)
                exitTags["exit_code"] = String(kernel.code)
            }
            if exit.killReason == "signal" || exit.killReason == "unknown" {
                let sender = exit.reason?.sender ?? "unknown"
                exitTags["signal_sender"] = sender
                lines.append("SIGKILL sender: \(sender). A signal alone proves neither Force Quit nor memory pressure.")
            }
            log("VM killed: " + lines[1...2].joined(separator: "; "))
            exitTags["kill_reason"] = exit.killReason
            exitTags["memory_kill_flag"] = reason == "jetsam" ? "set" : reason == "unknown" ? "unavailable" : "not-set"
            exitTags["memory_pressure"] = host.pressure
            exitTags["memory_pressure_max"] = pressure.maxLevel
            if let pct = host.availablePercent { exitTags["host_mem_available_pct"] = String(pct) }
            var extra = ["memory_history": memoryWatch.recentSamples()]
            extra["command_storage"] = locked { commandStorage }
            report(.vmKilled, key: exit.killReason, message: lines.joined(separator: "\n"), level: .warning, tags: exitTags,
                   extra: extra)
        } else {
            let lastError = last.map { ": \($0)" } ?? ""
            var key = signal != 0 ? signalName(signal) : "status \(exit.status)"
            var lines = [exitSummary(status: exit.status) + lastError]
            var extra: [String: String] = [:]
            if signal != 0 && !nativeException.isEmpty {
                lines.append(nativeException.components(separatedBy: "\n")[0])
                extra["native_exception_stderr"] = nativeException
                // CPPExceptionTerminate is Sentry's catch-all terminate hook, not the throw site.
                // Distinct ObjC exceptions must not all group as a single SIGABRT in that hook.
                key += " " + normalize(nativeException.components(separatedBy: "\n")[0])
            }
            // macOS's report names the crash site, so crashes group by it instead of by signal, and
            // carries what Sentry's report of the VM process leaves out: libmalloc's message on a
            // heap corruption trap (STEAMAC-31/13: SIGTRAP in libsystem_malloc under
            // mtl_new_compute_pipeline_state, no message).
            var capture = ""
            let crash = signal != 0 ? SystemCrashReport.find(pid: exit.pid, timeout: 8, diagnostics: &capture) : nil
            if let crash {
                if let site = crash.site {
                    lines[0] = exitSummary(status: exit.status) + " in " + site + lastError
                    key += " " + site
                    exitTags["crash_site"] = String(site.prefix(200))
                }
                lines += crash.messages
                extra["macos_crash_report"] = crash.summary
                if !test && MetalHUD.disableAfterCrash(frames: crash.frames, settings: LauncherSettings.shared) {
                    log("Metal HUD disabled for subsequent boots: libMTLHud was on the crashing thread")
                }
            }
            if signal != 0 {
                extra["macos_crash_report_capture"] = capture
                log("crash report capture: \(capture)")
                // Report a Problem attaches this log: with crash reporting off it is the only way the
                // crash site reaches us (STEAMAC-BC: a SIGSEGV report logged frames=7 but carried none).
                for line in crash?.summary.components(separatedBy: "\n") ?? [] { log("crash report: \(line)") }
            }
            report(.vmExited, key: key, message: lines.joined(separator: "\n"), tags: exitTags, extra: extra)
        }
        flush()
    }

    /// Before a deliberate exit right after a report.
    static func flush(timeout: TimeInterval = 5) {
        if locked({ running }) { SentrySDK.flush(timeout: timeout) }
    }

    /// Supervisor exit: the pipe's remaining lines go out before the process ends.
    static func finish() {
        tap?.drain(timeout: 2)
    }

    // MARK: VM-process hooks

    static func stallNotResponding(_ diagnostic: StallMonitor.Diagnostic) {
        report(.notResponding, key: "not-responding", message: "SteamOS not responding (no GPU work for \(Int(diagnostic.idle)) s)",
               tags: ["stall_seconds": String(Int(diagnostic.idle)),
                      "heartbeat_age_seconds": String(Int(diagnostic.heartbeatAge))],
               extra: ["stall_history": diagnostic.history, "memory_history": diagnostic.memoryHistory, "thread_snapshot": diagnostic.threadSnapshot])
    }

    static func provisionFailed(reason: String) {
        report(.provisionFailed, key: normalize(reason), message: "Provisioning failed: \(reason.isEmpty ? "(no reason given)" : reason)")
    }

    /// Build the same report for capture and the provisioning self-test (which never sends).
    /// Foundation errors group by domain/code, not NSError's pointers, task UUIDs or URLs.
    /// OptionError has no meaningful numeric code: retain its normalised diagnostic so bugs
    /// such as failed publication and bundle verification do not collapse into one issue.
    static func diskCreationReport(_ error: Error) -> (kind: Kind, key: String, message: String, level: SentryLevel, extra: [String: String])? {
        if let failure = error as? AppBundle.InstallationFailure {
            return (.installationIncomplete, "desync", failure.description, .warning, failure.diagnostics)
        }
        guard DiskCreationFilesystem.rejection(error) == nil, !NetworkFailure.isExpected(error),
              !(error is DiskCreator.Cancelled), !(error is RaucBundle.DevelopmentSignature) else { return nil }
        let e = error as NSError
        let diagnostic = error is OptionError ? normalize("\(error)") : "\(e.domain) \(e.code)"
        return (.diskCreationFailed, diagnostic, "Disk creation failed: \(diagnostic)", .error, ["error_detail": "\(error)"])
    }

    static func diskCreationFailed(_ error: Error, branch: String) {
        guard let failure = diskCreationReport(error) else { return }
        report(failure.kind, key: failure.key, message: failure.message, level: failure.level,
               tags: ["steamos_branch": branch], extra: failure.extra)
    }

    // MARK: log lines

    /// Every `log()` line of this process. In the supervisor the tap sees them (and the VM
    /// process's lines and stderr of the libraries) instead.
    static func logged(_ message: String) {
        guard locked({ running && tap == nil }) else { return }
        SentrySDK.addBreadcrumb(breadcrumb(for: "[steamac-vm] " + message))
    }

    private static func breadcrumb(for line: String) -> Breadcrumb {
        var level = SentryLevel.info
        var category = "stderr"
        if line.hasPrefix("[steamac-vm] ") {
            category = line.hasPrefix("[steamac-vm] progress: ") ? "boot" : "launcher"
            if line.contains("error") || line.contains("fail") { level = .warning }
        } else if line.hasPrefix("[mvk-") {
            category = "moltenvk"
            level = line.hasPrefix("[mvk-error]") ? .error : .warning
        } else if line.contains("virglrenderer") || line.contains("vkr:") {
            category = "virglrenderer"
            level = .warning
        } else if line.contains(" krun") || line.contains("WARN ") || line.contains("ERROR ") {
            category = "libkrun"
            level = line.contains("ERROR ") ? .error : .warning
        }
        let crumb = Breadcrumb(level: level, category: category)
        crumb.message = String(scrub(line).prefix(600))
        return crumb
    }

    /// Supervisor tap: one stderr line of either process. MSL source lines MoltenVK logs after a
    /// failed shader compile go into that report, not the breadcrumbs.
    private static func observe(line: String) {
        guard locked({ running }) else { return }
        if !line.hasPrefix(LineScanner.mslPrefix) { SentrySDK.addBreadcrumb(breadcrumb(for: line)) }
        let (found, serial, newLoss) = locked {
            if line.contains("kk: command storage ") { commandStorage = line }
            let previous = lineScanner.metalSerial
            let findings = lineScanner.feed(line)
            return (findings, lineScanner.pendingSerial, previous == nil ? lineScanner.metalSerial : nil)
        }
        // KK's first failing queue collects concurrent feedback for up to 300 ms.
        // Another queue can report a victim first. Keep reading stderr, without
        // blocking the tap or restarting the deadline for each subsequent loss.
        if let newLoss {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(500)) {
                if let f = locked({ lineScanner.flushMetalLoss(serial: newLoss) }) {
                    report(f.kind, key: f.key, message: f.message, extra: f.extra)
                }
            }
        }
        for f in found { report(f.kind, key: f.key, message: f.message, extra: f.extra) }
        // A multi-line message nothing followed yet: report it after a pause.
        guard let serial, locked({ scheduledSerial != serial }) else { return }
        locked { scheduledSerial = serial }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            for f in locked({ lineScanner.flushPending(serial: serial) }) {
                report(f.kind, key: f.key, message: f.message, extra: f.extra)
            }
        }
    }

    // MARK: reports

    /// VM process: publish a bounded snapshot for the supervisor's fatal-line reports.
    /// StallMonitor calls this once per second; no history is persisted when reporting is off.
    static func updateGPUHistory(at poll: TimeInterval, _ history: @autoclosure () -> String) {
        guard locked({ running }), let dir = Supervisor.runDir else { return }
        // The main queue can stall while the VM and supervisor keep sampling memory.
        // Store the poll time atomically with the snapshot, not the file's wall-clock mtime.
        let snapshot = "\(poll)\n" + boundedHistory(scrub(history()))
        try? snapshot.write(toFile: dir + "/gpu-history.txt", atomically: true, encoding: .utf8)
    }

    private static func gpuHistory(_ snapshot: String, now: TimeInterval) -> (text: Substring, age: Double)? {
        guard let end = snapshot.firstIndex(of: "\n"), let poll = Double(snapshot[..<end]),
              poll >= 0, poll <= now else { return nil }
        return (snapshot[snapshot.index(after: end)...], now - poll)
    }

    private static func boundedHistory(_ history: String) -> String {
        guard let end = history.index(history.startIndex, offsetBy: 8000, limitedBy: history.endIndex),
              end < history.endIndex else { return history }
        return String(history[..<(history[...end].lastIndex(of: "\n") ?? end)])
    }

    /// Rate-limited, deduplicated report (no-op when reporting is off). `extra`: long scrubbed
    /// details (event extra data), `tags`: short searchable values.
    static func report(_ kind: Kind, key: String, message: String, level: SentryLevel = .error,
                       tags extraTags: [String: String] = [:], extra: [String: String] = [:]) {
        guard configured else { return }
        guard locked({ running }) else { return }
        // Supervisor: the VM process's Settings window may have turned reporting off meanwhile.
        if role == .launcher { guard settingAllows else { return } }
        // Excerpt-only reports from older releases must not suppress the new
        // attachment-capable diagnostic for another 30 days; event grouping stays stable.
        let fingerprint = kind.rawValue + "|" + key + (kind == .pipelineCompile ? "|shader-attachments" : "")
        let hasSource = kind == .pipelineCompile && LineScanner.hasShaderSource(extra)
        let allowed: Bool = locked {
            guard kindCounts[kind, default: 0] < kind.budget, reportedThisProcess.count < 12,
                  ReportedStore.claimInProcess(fingerprint, hasSource: hasSource, seen: &reportedThisProcess) else { return false }
            kindCounts[kind, default: 0] += 1
            return true
        }
        guard allowed, test || ReportedStore.claim(fingerprint, quietPeriod: kind.quietPeriod, hasSource: hasSource) else { return }
        let event = Event(level: kind == .test ? .info : level)
        event.message = SentryMessage(formatted: String(scrub(message).prefix(2000)))
        event.fingerprint = [kind.rawValue, String(key.prefix(200))]
        if !extra.isEmpty {
            let limit = kind == .pipelineCompile ? FailedShaderAttachments.extraLimit : 8000
            event.extra = extra.mapValues { String(scrub($0).prefix(limit)) }
        }
        let (dir, boot) = role == .launcher ? locked { (runDir, tags["boot"]) } : (Supervisor.runDir, nil)
        if kind == .gpuContextFatal || kind == .vmKilled, let dir,
           let snapshot = try? String(contentsOfFile: dir + "/gpu-history.txt", encoding: .utf8),
           let history = gpuHistory(snapshot, now: CACurrentMediaTime()) {
            var diagnostics = event.extra ?? [:]
            diagnostics["gpu_history"] = String(scrub(String(history.text)).prefix(8000))
            diagnostics["gpu_history_age_seconds"] = String(format: "%.2f", history.age)
            event.extra = diagnostics
        }
        var t = extraTags
        t["kind"] = kind.rawValue
        if kind == .gpuContextFatal, let outcome = LineScanner.metalOutcome(message) {
            t["metal_outcome"] = outcome
        }
        if let boot {
            mergeVMContext(into: &t, from: dir, boot: boot)
        }
        let scoped = scrubTags(t, limit: 200)
        let attachments = kind == .pipelineCompile ? locked { failedShaderAttachments.claim(extra: extra, scrub: scrub) } : []
        let id = SentrySDK.capture(event: event) { scope in
            scope.setTags(scoped)
            for attachment in attachments { scope.addAttachment(attachment) }
            if kind == .installationIncomplete { scope.clearBreadcrumbs() }
        }.sentryIdString
        locked { lastEvent = id }
        if let dir {
            try? id.write(toFile: dir + "/last-event-id", atomically: true, encoding: .utf8)
        }
        log("crash reporting: sent \(kind.rawValue) report (\(id.prefix(8)))")
    }

    // MARK: test flags

    /// `--sentry-test-event`: a test event from this process (VM process: then exit, after the
    /// SDK sent it and any crash report left by an earlier VM process). `--sentry-test-crash
    /// MODE`: the VM process crashes right away (abort | segv | metal), dies by SIGKILL (kill: a
    /// "VM process killed" report) or SIGTERM (term: none), logs a sample shader compile failure
    /// (shader) or a guest GPU teardown then one real device loss (gpu-teardown: one report, the
    /// device loss), or (panic) boots with a kernel command line longer than libkrun's 2048-byte
    /// limit: `Cmdline::insert_str().unwrap()` panics inside krun_vmm_builder_build, and a panic cannot
    /// unwind out of the extern "C" function, so Rust aborts the process.
    static func runTests(_ options: inout Options) {
        guard configured, options.sentryTestEvent || options.sentryTestCrash != nil else { return }
        if options.sentryTestEvent {
            guard locked({ running }) else {
                log("sentry test: crash reporting is off; nothing sent")
                if role == .vm { exit(0) }
                return
            }
            report(.test, key: role.rawValue, message: "Sentry test event (\(role.rawValue) process)")
            if role == .vm {
                // Crash reports of earlier VM processes are converted and queued after start.
                Thread.sleep(forTimeInterval: 3)
                SentrySDK.flush(timeout: 15)
                log("sentry test: flushed; exiting")
                exit(0)
            }
            SentrySDK.flush(timeout: 15)
        }
        guard role == .vm, let mode = options.sentryTestCrash else { return }
        if mode == "panic" {
            log("sentry test: booting with a 2100-byte kernel command line (libkrun panics in krun_vmm_builder_build)")
            options.cmdline += " steamac.sentrytest=" + String(repeating: "x", count: 2100)
            return
        }
        log("sentry test: crashing the VM process (\(mode))")
        Thread.sleep(forTimeInterval: 0.5)   // the log line reaches the supervisor's tap
        TestCrash.run(mode)
    }

    // MARK: scrubbing

    private static let homeRegex = try! NSRegularExpression(pattern: "/Users/[^/\\s\"':,;)]+")
    /// Not systemd instance units (getty@tty1.service) in the guest console.
    private static let emailRegex = try! NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.(?!(?:service|socket|target|mount|automount|timer|path|slice|scope|device|swap)\\b)[A-Za-z]{2,}")
    private static let ipv4Regex = try! NSRegularExpression(pattern: "(?<![\\w.~-])(?:\\d{1,3}\\.){3}\\d{1,3}(?![\\w.~-])")
    /// The Mac's time zone on the kernel cmdline (MacTime; the `booting …` log line): like the
    /// culture context, never sent.
    private static let timeZoneRegex = try! NSRegularExpression(pattern: "steamac\\.tz=[^\\s\"']*")
    /// Names that identify the user or the Mac (whole words, 4+ characters). Built once, on first
    /// use: a breadcrumb or report while reporting is on (start() builds them in the background)
    /// or a Report a Problem bundle (built off the main thread). Never touched otherwise.
    private static let identityRegexes: [NSRegularExpression] = identityNames.compactMap {
        try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: .caseInsensitive)
    }

    /// User name, full name, host name (gethostname), computer name and Bonjour name (configd's
    /// dynamic store). Local sources only: ProcessInfo.hostName and Host.current() resolve the
    /// name through DNS and block for over a minute when the network's DNS server does not answer.
    static var identitySources: [(source: String, name: String)] {
        var sources = [("user", NSUserName()), ("full name", NSFullUserName())]
        var buf = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        if gethostname(&buf, buf.count - 1) == 0 { sources.append(("host", String(cString: buf))) }
        if let computer = SCDynamicStoreCopyComputerName(nil, nil) { sources.append(("computer", computer as String)) }
        if let bonjour = SCDynamicStoreCopyLocalHostName(nil) { sources.append(("Bonjour", bonjour as String)) }
        return sources
    }

    /// The identity sources, each also without ".local".
    private static var identityNames: Set<String> {
        var names = identitySources.map(\.name)
        names += names.map { $0.replacingOccurrences(of: ".local", with: "") }
        return Set(names.filter { $0.count >= 4 })
    }

    /// Build the identity patterns on a background queue (reporting turned on).
    private static func prepareScrubber() {
        DispatchQueue.global(qos: .utility).async { _ = identityRegexes }
    }

    /// Settings self-test: the host, computer and Bonjour names are found and every identity name
    /// is redacted (alone, as `NAME.local`, upper case). Logs the sources, never the names.
    static func scrubSelfCheck() -> [String] {
        var failures: [String] = []
        let sources = identitySources
        for required in ["host", "computer", "Bonjour"] where !sources.contains(where: { $0.source == required && !$0.name.isEmpty }) {
            failures.append("scrub: no \(required) name")
        }
        var checked: [String] = []
        for (source, name) in sources {
            let bare = name.replacingOccurrences(of: ".local", with: "")
            guard bare.count >= 4 else { continue }   // too short to redact (whole words, 4+ characters)
            for text in ["host \(name) said", "smb://\(bare).local/share", "\"\(name.uppercased())\""]
                where scrub(text).range(of: bare, options: .caseInsensitive) != nil {
                failures.append("scrub: \(source) name (\(name.count) chars) not redacted")
            }
            checked.append(source)
        }
        if scrub("cmdline=\"rootwait steamac.tz=America/Argentina/Buenos_Aires steamac.ssh=0\"").contains("Buenos_Aires") {
            failures.append("scrub: steamac.tz not redacted")
        }
        log("selftest-settings: scrub check: \(checked.joined(separator: ", ")) names, steamac.tz: "
            + (failures.isEmpty ? "all redacted" : failures.joined(separator: "; ")))
        return failures
    }

    /// Settings self-test: a force quit is a requested exit without the user-exit marker (STEAMAC-15,
    /// the Mac's disk full), a status-1 exit without it is not; a macOS crash report names the
    /// crash site and libmalloc's message (STEAMAC-31); an app bundle is no disk image (STEAMAC-15).
    static func exitSelfCheck() -> [String] {
        var failures: [String] = []
        failures += MemoryWatch.selfCheck()
        let memoryExit = VMExit(status: 128 + SIGKILL, detail: 0, peakFootprint: 6910 << 20)
        let memoryText = memoryExit.footprintSummary(vmMemoryMiB: "4096", physicalMemory: 8 << 30)
        if memoryExit.killReason != "unknown" || !memoryText.contains("peak/guest-RAM=1.69x")
            || !memoryText.contains("peak/host-RAM=0.84x") || !memoryText.contains("not a process limit") {
            failures.append("kill: peak footprint must include memory beyond configured guest RAM without asserting jetsam")
        }
        let recent = String(repeating: "gpu row\n", count: 700) + "VM memory snapshots\nlatest host-pressure=warning"
        let bounded = boundedHistory(recent + "\n" + String(repeating: "old memory row\n", count: 250))
        if !bounded.hasPrefix(recent) || !bounded.hasSuffix("old memory row") || bounded.count > 8000 {
            failures.append("kill: partial memory record or lost latest sample in a full GPU history")
        }
        let stale = gpuHistory("100.25\nago=0.00 hb=0.24", now: 155.75)
        if stale?.age != 55.5 || stale?.text != "ago=0.00 hb=0.24"
            || gpuHistory("156\nago=0.00", now: 155.75) != nil {
            failures.append("kill: stale GPU heartbeat must be dated relative to its last poll")
        }
        if VMExit.KernelReason.senderCategory(pid: 42, child: 42, name: "Dock") != "vm"
            || VMExit.KernelReason.senderCategory(pid: 77, child: 42, name: "Activity Monitor") != "activity-monitor"
            || VMExit.KernelReason.senderCategory(pid: 77, child: 42, name: "Dock-personal") != "other" {
            failures.append("kill: distinguish self-signals and never expose an unrecognized sender name")
        }
        var kill = memoryExit
        kill.reason = VMExit.KernelReason(namespace: 2, code: UInt64(SIGKILL))
        if kill.killReason != "signal" { failures.append("kill: a signal must not be attributed to Force Quit") }
        kill.reason = VMExit.KernelReason(namespace: 1, code: 2)
        if kill.killReason != "jetsam" || kill.memoryFlag { failures.append("kill: kernel reason and exit bit conflated") }
        kill.reason = nil
        kill.detail = UInt32(NOTE_EXIT_CSERROR)
        if kill.killReason != "codesigning" { failures.append("kill: missed code signing termination") }
        kill.detail = UInt32(NOTE_EXIT_MEMORY)
        if kill.killReason != "jetsam" { failures.append("kill: lost NOTE_EXIT_MEMORY without kernel reason") }
        if !VMExit(status: 128 + SIGKILL).footprintSummary(vmMemoryMiB: nil).contains("peak footprint ?") {
            failures.append("kill: missing memory evidence must remain unknown")
        }
        let dir = NSTemporaryDirectory() + "steamac-exit-check-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir + "/Apps.app/Contents", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        if unexpectedExit(status: forceQuitStatus, runDir: dir) { failures.append("exit: force quit without marker reported") }
        if !unexpectedExit(status: 1, runDir: dir) { failures.append("exit: status 1 without marker not reported") }
        if !unexpectedExit(status: 128 + SIGSEGV, runDir: dir) { failures.append("exit: SIGSEGV not reported") }
        for status in [startupRejectedStatus, 128 + SIGTERM, 128 + SIGINT, 128 + SIGHUP, 128 + SIGPIPE] {
            if unexpectedExit(status: status, runDir: dir) { failures.append("exit: expected status \(status) reported") }
        }
        FileManager.default.createFile(atPath: dir + "/steamos.img", contents: Data(count: 512))
        if AppBundle.isDiskImage(dir + "/Apps.app") { failures.append("disk: an app bundle is a disk image") }
        if AppBundle.isDiskImage(dir + "/steamos.img") { failures.append("disk: a file without a SteamOS GPT is a disk image") }
        let header = #"{"app_name":"steamac-vm","bug_type":"309","name":"steamac-vm"}"#
        let body = #"""
            {"pid": 4242, "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "subtype": "Trace/BPT trap: 5"},
             "asi": {"libsystem_malloc.dylib": ["BUG IN CLIENT OF LIBMALLOC: memory corruption of free block"]},
             "faultingThread": 1,
             "usedImages": [{"name": "libsystem_malloc.dylib", "path": "/usr/lib/system/libsystem_malloc.dylib"},
                            {"name": "libobjc.A.dylib", "path": "/usr/lib/libobjc.A.dylib"},
                            {"name": "libvulkan_kosmickrisp.dylib", "path": "/Applications/FX Steam Launcher.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib"}],
             "threads": [{"frames": [{"imageOffset": 16, "imageIndex": 0}]},
                         {"frames": [{"imageOffset": 290148, "symbol": "_xzm_xzone_malloc_freelist_outlined", "symbolLocation": 868, "imageIndex": 0},
                                     {"imageOffset": 58660, "symbol": "AutoreleasePoolPage::releaseUntil(objc_object**)", "symbolLocation": 196, "imageIndex": 1},
                                     {"imageOffset": 3096316, "symbol": "mtl_new_compute_pipeline_state", "symbolLocation": 160, "imageIndex": 2},
                                     {"imageOffset": 123, "imageIndex": 5}]}]}
            """#
        if SystemCrashReport.parse(header + "\n" + body, pid: 4243) != nil { failures.append("crash report: another pid's report used") }
        if SystemCrashReport.parse(header + "\n" + body.prefix(100), pid: 4242) != nil { failures.append("crash report: a partial report used") }
        let crash = SystemCrashReport.parse(header + "\n" + body, pid: 4242)
        if crash?.site != "mtl_new_compute_pipeline_state" { failures.append("crash report: site \(crash?.site ?? "nil")") }
        if crash?.messages != ["libsystem_malloc.dylib: BUG IN CLIENT OF LIBMALLOC: memory corruption of free block"] {
            failures.append("crash report: messages \(crash?.messages ?? [])")
        }
        if crash?.exception != "EXC_BREAKPOINT SIGTRAP: Trace/BPT trap: 5" || crash?.frames.count != 4
            || crash?.frames.last != "??? + 0x7b" {
            failures.append("crash report: \(crash?.summary ?? "nil")")
        }
        var capture = ""
        if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir + "/missing", diagnostics: &capture) != nil
            || !capture.contains("directory error") {
            failures.append("crash capture: missing report directory is not diagnosed")
        }
        capture = ""
        if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture) != nil
            || !capture.contains("recent=0") || !capture.contains("pid=4242") {
            failures.append("crash capture: no report after timeout is not diagnosed")
        }
        do {
            let fixture = dir + "/steamac-vm-fixture.ips"
            try (header + "\n" + body).write(toFile: fixture, atomically: true, encoding: .utf8)
            capture = ""
            if SystemCrashReport.find(pid: 4243, timeout: 0, directory: dir, diagnostics: &capture) != nil
                || !capture.contains("other-pid=1") {
                failures.append("crash capture: wrong-pid report is not diagnosed")
            }
            capture = ""
            if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture)?.site != crash?.site
                || !capture.contains("found") {
                failures.append("crash capture: matching report is not captured")
            }
            try (header + "\n" + body.prefix(100)).write(toFile: fixture, atomically: true, encoding: .utf8)
            capture = ""
            if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture) != nil
                || !capture.contains("incomplete=1") {
                failures.append("crash capture: incomplete report is not diagnosed")
            }
        } catch { failures.append("crash capture fixture: \(error)") }
        let incomplete = Event(level: .fatal)
        let native = Exception(value: "Signal 10, Code 1", type: "SIGBUS")
        native.mechanism = Mechanism(type: "signal")
        incomplete.exceptions = [native]
        _ = scrub(event: incomplete)
        if incomplete.tags?["process"] != role.rawValue || incomplete.tags?["native_crash_context"] != "incomplete" {
            failures.append("native crash: tagless cached signal lost its cache-process identity")
        }
        if incomplete.tags?["device"] != nil || incomplete.tags?["macos"] != nil {
            failures.append("native crash: current host mislabeled as historical crash host")
        }
        let complete = Event(level: .fatal)
        complete.exceptions = [native]
        complete.tags = ["process": "vm", "device": "old-device"]
        _ = scrub(event: complete)
        if complete.tags?["process"] != "vm" || complete.tags?["native_crash_context"] != nil {
            failures.append("native crash: existing crash process identity overwritten")
        }
        log("selftest-settings: exit check: force quit, crash report, disk image: "
            + (failures.isEmpty ? "ok" : failures.joined(separator: "; ")))
        return failures
    }

    /// Settings self-test: drive the real progress parser and the supervisor's boot-file handoff,
    /// without starting the SDK or a VM.
    static func graphicsSelfCheck() -> [String] {
        let dir = NSTemporaryDirectory() + "steamac-graphics-check-\(UUID().uuidString)"
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch { return ["graphics tags: cannot make fixture directory: \(error)"] }
        defer { try? FileManager.default.removeItem(atPath: dir) }

        var failures: [String] = []
        let progress = BootProgress()
        var vm = bootTags(cmdline: "rootwait steamac.gptk=1", boot: 1)
        writeVMContext(vm, to: dir)
        observeGameContext(progress) { new, removing in
            for key in removing { vm.removeValue(forKey: key) }
            vm.merge(new) { $1 }
            writeVMContext(vm, to: dir)
        }
        func step(_ label: String, _ lines: [String], appid: String?, gfx: String?) {
            for line in lines { progress.guestLine(line) }
            var launcher = ["boot": "1", "gptk": "off"]
            mergeVMContext(into: &launcher, from: dir, boot: "1")
            if vm["gptk"] != "allowed" || vm["appid"] != appid || vm["game_gfx"] != gfx || vm != launcher {
                failures.append("graphics tags: \(label)")
            }
        }
        step("focus alone does not select a path", ["focus game 101"], appid: "101", gfx: nil)
        step("late GPTK report", ["game-start 101", "game-gfx 101 gptk"], appid: "101", gfx: "gptk")
        step("background game does not replace focused path", ["game-start 202", "game-gfx 202 vulkan"], appid: "101", gfx: "gptk")
        step("allowed GPTK can fall back to Vulkan", ["focus game 202"], appid: "202", gfx: "vulkan")
        step("last game's path does not follow focus", ["focus game 303", "game-start 303"], appid: "303", gfx: nil)
        step("DXMT report", ["game-gfx 303 dxmt"], appid: "303", gfx: "dxmt")
        step("Steam clears both tags", ["focus steam"], appid: nil, gfx: nil)
        step("returning focus restores a running game's path", ["focus game 303"], appid: "303", gfx: "dxmt")
        step("unknown path clears the known value", ["game-gfx 303 /Users/private/path"], appid: "303", gfx: nil)
        step("exit drops path even before focus catches up", ["game-gfx 303 dxmt", "game-exit 303", "game-gfx 303 gptk"],
             appid: "303", gfx: nil)
        step("new run of the same app has no inherited path", ["game-start 303"], appid: "303", gfx: nil)
        step("desktop clears focus", ["focus desktop 1280x720"], appid: nil, gfx: nil)
        step("unknown app id clears focus", ["focus game 101", "focus game 0"], appid: nil, gfx: nil)
        step("session end invalidates cached runs", ["focus desktop", "focus game 101"], appid: "101", gfx: nil)

        // Leave the previous boot's file in place: even if unlinking failed, its tags must
        // not be used by a later boot, including before the new child publishes anything.
        step("new session reports its own path", ["game-start 101", "game-gfx 101 gptk"], appid: "101", gfx: "gptk")
        var restart = bootTags(cmdline: "rootwait steamac.gptk=0", boot: 2)
        mergeVMContext(into: &restart, from: dir, boot: "2")
        if restart != ["boot": "2", "gptk": "off"] || GPTKPermission(cmdline: "rootwait") != .off {
            failures.append("graphics tags: restart inherited old permission or game")
        }
        discardVMContext(in: dir)
        var sameNumber = bootTags(cmdline: "rootwait", boot: 1)
        mergeVMContext(into: &sameNumber, from: dir, boot: "1")
        if sameNumber != ["boot": "1", "gptk": "off"] {
            failures.append("graphics tags: missing child snapshot resurrected the previous boot")
        }
        let unsafe = ["gptk": "/Users/private/framework", "game_gfx": "A Private Game"]
        if !scrubTags(unsafe).isEmpty {
            failures.append("graphics tags: private strings accepted as graphics diagnostics")
        }
        return failures
    }

    /// Settings self-test: a guest process's GPU teardown (STEAMAC-G) and the bystander lines after
    /// it produce no finding, also after a pause or the VM process's end; each real fatal line one.
    static func scannerSelfCheck() -> [String] {
        var failures: [String] = []
        var scanner = LineScanner()
        var found = LineScanner.teardownSample.flatMap { scanner.feed($0) }
        found += scanner.flushPending()
        if !found.isEmpty { failures.append("scanner: teardown reported: \(found.map(\.message))") }
        for line in LineScanner.fatalSample {
            var s = LineScanner()
            let f = (LineScanner.teardownSample + [line]).flatMap { s.feed($0) } + s.flushPending()
            if f.count != 1 || f.first?.kind != .gpuContextFatal || f.first?.message.hasSuffix(line) != true {
                failures.append("scanner: \(f.count) findings for \(line)")
            }
        }
        let timeout = "MESA: error: VK_ERROR_DEVICE_LOST: Command queue error 1 (MTL_COMMAND_QUEUE_ERROR_TIMEOUT), "
        func loss(_ outcome: String) -> String { timeout + "outcome=\(outcome), with message \"timeout\"" }
        for outcome in ["Hang", "InnocentVictim", "PageFault", "OutOfMemory"] {
            let findings = scanner.feed(loss(outcome)) + scanner.flushPending()
            if findings.count != 1 || LineScanner.metalOutcome(findings[0].message) != outcome {
                failures.append("scanner: lost Metal outcome \(outcome) on VM exit")
            }
        }
        for pair in [["InnocentVictim", "Hang"], ["Hang", "InnocentVictim"], ["InnocentVictim", "PageFault"]] {
            let early = scanner.feed(loss(pair[0]))
            let deadline = scanner.metalSerial
            let follow = scanner.feed(LineScanner.virglLine("vkr: fatal decoder state")) + scanner.feed(loss(pair[1]))
            let result = deadline.flatMap { scanner.flushMetalLoss(serial: $0) }
            if !early.isEmpty || !follow.isEmpty || result?.message.hasSuffix(loss(pair.contains("Hang") ? "Hang" : "PageFault")) != true
                || !scanner.flushPending().isEmpty {
                failures.append("scanner: Metal recovery lost the failing queue or reported twice: \(pair)")
            }
        }
        _ = scanner.feed("[mvk-error] Render pipeline compile failed (Error code 3):")
        let mixed = scanner.feed(loss("Hang"))
        let oldTimer = scanner.metalSerial
        if mixed.map(\.kind) != [.pipelineCompile] || scanner.flushPending().map(\.kind) != [.gpuContextFatal] {
            failures.append("scanner: compiler continuation swallowed Metal device loss")
        }
        _ = scanner.feed(loss("OutOfMemory"))
        if let oldTimer, scanner.flushMetalLoss(serial: oldTimer) != nil {
            failures.append("scanner: previous boot's timer consumed a new loss")
        }
        scanner.resetExitDiagnostics()
        if !scanner.flushPending().isEmpty { failures.append("scanner: Metal loss leaked across boots") }
        if LineScanner.metalOutcome(timeout + "with message \"Hang\"") != nil
            || LineScanner.metalOutcome(timeout + "outcome=HangExtra, with message \"\"") != nil {
            failures.append("scanner: inferred Metal cause without matching queue feedback")
        }
        let exception = "*** Terminating app due to uncaught exception 'NSInvalidArgumentException', reason: 'object cannot be nil'"
        _ = scanner.feed(exception)
        _ = scanner.feed("*** First throw call stack:")
        _ = scanner.feed("(")
        _ = scanner.feed("\t3 libwmtr_host.dylib _NSString_getCString + 32")
        _ = scanner.feed(")")
        for _ in 0..<250 { _ = scanner.feed("[steamac-vm] unrelated breadcrumb") }
        if scanner.nativeException.first != exception || scanner.nativeException.last?.contains("_NSString_getCString") != true {
            failures.append("scanner: native exception reason or first-throw stack lost")
        }
        var pipeline = LineScanner()
        let pipelineLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Render pipeline compile failed (Error code 3):",
                             "Compiler encountered an internal error.",
                             "[mvk-msl] // Metal pipeline descriptor: alphaToCoverage=0",
                             "[mvk-msl] // Pipeline failure MSL stage=0 entry=main bytes=4000 lines=140 capture=full"]
            + (1...140).map { "[mvk-msl] \($0): vertex line \($0)" }
            + ["[mvk-msl] // Pipeline failure MSL stage=4 entry=main bytes=20 lines=1 capture=full",
               "[mvk-msl] 1: fragment float4 main() {}",
               "[mvk-msl] // Vulkan static blend attachment=0 enabled=1",
               "[mvk-msl] // Failed graphics pipeline stage interfaces",
               "[mvk-msl] // fragment entry=main",
               "[mvk-msl] // in location=0",
               "[mvk-msl] // color-attachment 0 format=80"]
        let pipelines = pipelineLines.flatMap { pipeline.feed($0) } + pipeline.flushPending()
        if pipelines.count != 1 || pipelines.first?.extra["msl_stage_0"]?.contains("140: vertex line 140") != true
            || pipelines.first?.extra["msl_stage_4"]?.contains("fragment float4 main") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("color-attachment") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("Vulkan static blend") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("Metal pipeline descriptor") != true {
            failures.append("scanner: later shader stages or pipeline interfaces lost after vertex source")
        }
        var capped = LineScanner()
        let large = Array(pipelineLines.prefix(3))
            + Array(repeating: "[mvk-msl] // Metal pipeline descriptor: Vertex Buffer: mutability = MTLMutabilityDefault", count: 300)
            + ["[mvk-msl] // Pipeline failure MSL stage=0 entry=main"]
            + (1...6000).map { "[mvk-msl] \($0): " + String(repeating: "v", count: 80) }
            + Array(pipelineLines.suffix(7))
        let bounded = large.flatMap { capped.feed($0) } + capped.flushPending()
        if bounded.first?.extra.values.contains(where: { $0.count > LineScanner.mslLimit }) != false
            || bounded.first?.extra["msl_stage_0"]?.contains("1400: ") != true
            || bounded.first?.extra["msl_stage_4"]?.contains("fragment float4 main") != true
            || bounded.first?.extra["msl_interfaces"]?.prefix(FailedShaderAttachments.extraLimit).contains("in location=0") != true {
            failures.append("scanner: replayable shader source cap lost or crowded out fragment source")
        }
        var library = LineScanner()
        let libraryLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
                            "program_source:299:11: error: cannot initialize float from float4",
                            "[mvk-msl] // Library failure MSL bytes=40000 lines=1107 capture=full"]
            + (1...1107).map { "[mvk-msl] \($0): shader line \($0)" }
        let libraries = libraryLines.flatMap { library.feed($0) } + library.flushPending()
        if libraries.count != 1 || libraries.first?.extra["msl_error_context"]?.contains("1107: shader line 1107") != true {
            failures.append("scanner: full library source lost after 120 lines")
        }
        var compute = LineScanner()
        let computeLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Compute pipeline compile failed (Error code 3):",
                            "Compiler encountered an internal error.",
                            "[mvk-msl] // Compute pipeline diagnostics: entry=main hash=1 workgroup=64x1x1",
                            "[mvk-msl] // Metal pipeline descriptor: maxTotalThreadsPerThreadgroup=64",
                            "[mvk-msl] // Pipeline failure MSL stage=5 entry=main capture=full",
                            "[mvk-msl] 1: kernel void main0() {}"]
        let computes = computeLines.flatMap { compute.feed($0) } + compute.flushPending()
        if computes.count != 1 || computes.first?.extra["msl_stage_5"]?.contains("kernel void") != true {
            failures.append("scanner: compute diagnostic preamble split the shader report")
        }
        var cache = LineScanner()
        let cacheLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
                          "error: unable to open output file '/var/folders/steamac-selftest/com.apple.metalfe/306AKY0LJMPLL/monolithic_metal.pcm': 'Operation not permitted'",
                          "program_source:1:10: fatal error: could not build module 'monolithic_metal'"]
        let caches = cacheLines.flatMap { cache.feed($0) } + cache.flushPending()
        if caches.count != 1 || caches.first?.extra["metal_cache_probe"]?.contains("306AKY0LJMPLL") != true {
            failures.append("scanner: runtime Metal module-cache diagnostics lost")
        }
        var interrupted = LineScanner()
        let interruptedLines = [
            "[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
            "Compilation failed due to an interrupted connection: XPC_ERROR_CONNECTION_INTERRUPTED. This error occurred after multiple retries.",
            "[mvk-msl] // Library failure MSL bytes=32 lines=1 capture=full",
            "[mvk-msl] 1: vertex float4 MainVs() { return 0; }",
        ]
        let interruptions = interruptedLines.flatMap { interrupted.feed($0) } + interrupted.flushPending()
        if interruptions.count != 1
            || interruptions.first?.extra["host_memory"]?.contains("pressure") != true
            || interruptions.first?.extra["msl_error_context"]?.contains("MainVs") != true {
            failures.append("scanner: interrupted Metal compiler lost memory pressure or shader context")
        }
        var interleaved = LineScanner()
        let interleavedLines = [
            "[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Render pipeline compile failed (Error code 2):",
            "Undefined symbols:", "  llvm.agx2.sample.itrproj.1xf, referenced from: VkMain", ".",
            "[steamac-vm] no-picture: shown after 5.0 s (black picture 100.0%)",
            "[mvk-msl] // Metal pipeline descriptor: sampleCount=1",
            "[steamac-vm] memory: unrelated thread",
            "[mvk-msl] // Pipeline failure MSL stage=4 entry=VkMain capture=full",
            "[mvk-msl] 1: fragment float4 VkMain() { return 0.0; }",
            LineScanner.virglLine("vkr: pipeline 2207 creation failed on host; draws using it will be skipped"),
        ]
        let interleavedReports = interleavedLines.flatMap { interleaved.feed($0) } + interleaved.flushPending()
        if interleavedReports.count != 1
            || interleavedReports.first?.extra["msl_stage_4"]?.contains("VkMain()") != true
            || interleavedReports.first?.extra["msl_interfaces"]?.contains("sampleCount=1") != true {
            failures.append("scanner: interleaved launcher lines closed the Metal report before source")
        }
        let source = ["msl_stage_4": "// Pipeline failure MSL stage=4\n1: fragment float4 VkMain() {}"]
        if LineScanner.hasShaderSource(["msl_stage_4": "// Pipeline failure MSL stage=4"])
            || !LineScanner.hasShaderSource(source) {
            failures.append("scanner: source enrichment confused a stage header with shader source")
        }
        // STEAMAC-AD: fields are truncated by Sentry at 16 KiB. Reconstruct exact
        // scrubbed source into bounded, event-scoped attachments without networking.
        func shaderFixture(bytes: Int) -> String {
            var lines = Array(repeating: "// shader attachment padding", count: 1137)
            lines[568] = "kernel void sentryAttachmentMiddle() {}"
            lines[0] = "// /Users/steamac-attachment-test/private/shader.metal"
            let padding = bytes - lines.reduce(0) { $0 + $1.utf8.count + 1 }
            let each = padding / lines.count, extra = padding % lines.count
            for index in lines.indices { lines[index] += String(repeating: "x", count: each + (index < extra ? 1 : 0)) }
            return lines.joined(separator: "\n") + "\n"
        }
        func shaderExtra(_ source: String, library: Bool = false, full: Bool = true) -> [String: String] {
            let lines = source.split(separator: "\n", omittingEmptySubsequences: false).dropLast(source.hasSuffix("\n") ? 1 : 0)
            let header = "// \(library ? "Library failure MSL" : "Pipeline failure MSL stage=5 entry=main0")"
                + " bytes=\(source.utf8.count) lines=\(lines.count) capture=\(full ? "full" : "excerpt")"
            var scanner = LineScanner()
            let log = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: \(library ? "Shader library" : "Compute pipeline") compile failed (Error code 2):",
                       "[mvk-msl] " + header]
                + lines.enumerated().map { "[mvk-msl] \($0.offset + 1): \($0.element)" }
            return (log.flatMap { scanner.feed($0) } + scanner.flushPending()).first?.extra ?? [:]
        }
        let adSource = shaderFixture(bytes: 112824)
        var attachments = FailedShaderAttachments()
        let attached = attachments.claim(extra: shaderExtra(adSource), scrub: scrub)
        if attached.count != 1 || attached.first?.data != Data(scrub(adSource).utf8)
            || attached.first?.filename.hasPrefix("shader-") != true
            || attached.first?.filename.hasSuffix(".metal") != true {
            failures.append("scanner: AD-sized source did not become a complete scrubbed shader attachment")
        }
        if !attachments.claim(extra: shaderExtra(adSource, library: true), scrub: scrub).isEmpty {
            failures.append("scanner: the same library/pipeline shader attachment was not deduplicated")
        }
        let maximum = shaderFixture(bytes: FailedShaderAttachments.sourceLimit)
        let maxAttachments = attachments.claim(extra: shaderExtra(maximum), scrub: scrub)
        if maxAttachments.count != 1 || maxAttachments.first?.data != Data(scrub(maximum).utf8)
            || !attachments.claim(extra: shaderExtra("kernel void thirdShader() {}\n"), scrub: scrub).isEmpty {
            failures.append("scanner: shader attachment byte limit or two-per-process budget failed")
        }
        for invalid in [shaderExtra(adSource, full: false), shaderExtra(shaderFixture(bytes: FailedShaderAttachments.sourceLimit + 1)),
                        shaderExtra(String(repeating: "\n", count: 8193))] {
            var rejected = FailedShaderAttachments()
            if !rejected.claim(extra: invalid, scrub: scrub).isEmpty {
                failures.append("scanner: excerpt or over-limit shader became a complete-source attachment")
            }
        }
        var malformed = shaderExtra(adSource)
        malformed["msl_stage_5"] = malformed["msl_stage_5"]?.replacingOccurrences(of: "\n2: ", with: "\n3: ")
        var incomplete = FailedShaderAttachments()
        if !incomplete.claim(extra: malformed, scrub: scrub).isEmpty {
            failures.append("scanner: numbered source with a gap became an attachment")
        }
        let noNewline = "kernel void sentryNoFinalNewline() {}"
        var finalLine = FailedShaderAttachments()
        if finalLine.claim(extra: shaderExtra(noNewline, library: true), scrub: scrub).first?.data != Data(noNewline.utf8) {
            failures.append("scanner: library shader without a final newline changed in its attachment")
        }
        var processClaims: [String: Bool] = [:]
        let claimed = [
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: true, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: true, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
        ]
        if claimed != [true, false, true, false, false] {
            failures.append("scanner: in-process source enrichment was not limited to once")
        }
        let storeRoot = NSTemporaryDirectory() + "steamac-report-store-" + UUID().uuidString
        let store = storeRoot + "/reported.json"
        defer { try? FileManager.default.removeItem(atPath: storeRoot) }
        let claims = [
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 100),
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 101),
            ReportedStore.claim("shader", quietPeriod: 1000, hasSource: true, at: store, now: 102),
            ReportedStore.claim("shader", quietPeriod: 1000, hasSource: true, at: store, now: 103),
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 104),
        ]
        if claims != [true, false, true, false, false] {
            failures.append("scanner: persistent source enrichment was not limited to once")
        }
        do {
            guard ReportedStore.claim("installation", quietPeriod: .infinity, at: store, now: 100) else {
                throw OptionError("first permanent report was suppressed")
            }
            guard var entries = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: store))) as? [String: Double] else {
                throw OptionError("report store is not a timestamp dictionary")
            }
            for i in 0..<2100 { entries["prune-\(i)"] = 10_000_000 + Double(i) }
            try JSONSerialization.data(withJSONObject: entries).write(to: URL(fileURLWithPath: store))
            guard ReportedStore.claim("prune", quietPeriod: 1000, at: store, now: 10_003_000),
                  !ReportedStore.claim("installation", quietPeriod: .infinity, at: store, now: 100_000_000) else {
                throw OptionError("permanent report was lost to age/count pruning")
            }
        } catch { failures.append("scanner: permanent report store: \(error)") }
        log("selftest-settings: scanner check: \(LineScanner.teardownSample.count) teardown lines → no report, "
            + "\(LineScanner.fatalSample.count) fatal lines → one report each: "
            + (failures.isEmpty ? "ok" : failures.joined(separator: "; ")))
        return failures
    }

    static func scrub(_ s: String) -> String {
        var out = s
        func replace(_ re: NSRegularExpression, _ with: (String) -> String) {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return }
            let result = NSMutableString(string: out)
            for m in matches.reversed() { result.replaceCharacters(in: m.range, with: with(ns.substring(with: m.range))) }
            out = result as String
        }
        if out.contains("/Users/") { replace(homeRegex) { _ in "~" } }
        if out.contains("@") { replace(emailRegex) { m in m.hasPrefix(LauncherSettings.defaultDomain) ? m : "<email>" } }
        replace(ipv4Regex) { ip in ip.hasPrefix("127.") || ip.hasPrefix("192.168.127.") || ip == "0.0.0.0" ? ip : "<ip>" }
        if out.contains("steamac.tz=") { replace(timeZoneRegex) { _ in "steamac.tz=<redacted>" } }
        for re in identityRegexes { replace(re) { _ in "<redacted>" } }
        return out
    }

    private static func scrubTags(_ source: [String: String], limit: Int? = nil) -> [String: String] {
        var clean: [String: String] = [:]
        clean.reserveCapacity(source.count)
        for (key, value) in source {
            // Fixed vocabularies need no text scrubbing; never pass through an unknown value.
            switch key {
            case "gptk": clean[key] = GPTKPermission(rawValue: value)?.rawValue
            case "game_gfx": clean[key] = GuestGraphicsPath(rawValue: value)?.rawValue
            default:
                let value = scrub(value)
                clean[key] = limit.map { String(value.prefix($0)) } ?? value
            }
        }
        return clean
    }

    private static func scrubAny(_ v: Any) -> Any {
        switch v {
        case let s as String: return scrub(s)
        case let d as [String: Any]: return d.mapValues(scrubAny)
        case let a as [Any]: return a.map(scrubAny)
        default: return v
        }
    }

    private static func scrub(frames: SentryStacktrace?) {
        for f in frames?.frames ?? [] {
            f.package = f.package.map(scrub)
            f.fileName = f.fileName.map(scrub)
        }
    }

    /// Last line of defence for every event (crash reports from earlier runs included).
    static func scrub(event e: Event) -> Event {
        // STEAMAC-4: a minimal native signal report can lack the crash-time scope entirely.
        // Caches are process-role-specific: this identity is safe even when uploading an old
        // crash. Never backfill host/driver/boot tags from the current run.
        if e.tags?["process"] == nil, e.threads?.isEmpty != false,
           e.exceptions?.contains(where: { $0.mechanism?.type == "signal" && $0.stacktrace == nil }) == true {
            var nativeTags = e.tags ?? [:]
            nativeTags["process"] = role.rawValue
            nativeTags["native_crash_context"] = "incomplete"
            e.tags = nativeTags
        }
        e.serverName = nil
        if let m = e.message { e.message = SentryMessage(formatted: scrub(m.formatted)) }
        if let u = e.user {
            u.ipAddress = nil
            u.username = nil
            u.email = nil
            u.name = nil
        }
        for x in e.exceptions ?? [] {
            x.value = x.value.map(scrub)
            scrub(frames: x.stacktrace)
        }
        for t in e.threads ?? [] {
            t.name = t.name.map(scrub)
            scrub(frames: t.stacktrace)
        }
        scrub(frames: e.stacktrace)
        for d in e.debugMeta ?? [] { d.codeFile = d.codeFile.map(scrub) }
        for b in e.breadcrumbs ?? [] { b.message = b.message.map(scrub) }
        e.context = e.context.map { $0.mapValues { $0.mapValues(scrubAny) } }
        if var device = e.context?["device"] { device.removeValue(forKey: "name"); e.context?["device"] = device }
        e.context?.removeValue(forKey: "culture")   // locale and time zone
        e.extra = e.extra.map { $0.mapValues(scrubAny) }
        e.tags = e.tags.map { scrubTags($0) }
        return e
    }

    /// Normalised fingerprint text: digits and hex addresses removed, length capped.
    static func normalize(_ s: String) -> String {
        var out = ""
        var lastWasDigit = false
        for ch in scrub(s) {
            if ch.isNumber {
                if !lastWasDigit { out.append("#") }
                lastWasDigit = true
            } else {
                lastWasDigit = false
                out.append(ch)
            }
        }
        return String(out.replacingOccurrences(of: "0x#", with: "#").prefix(300))
    }

    // MARK: helpers

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    /// LC_UUID of a loaded image (matches its dSYM / the debug files dist.sh uploads).
    static func loadedImageUUID(suffix: String) -> String? {
        for i in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(i), String(cString: name).hasSuffix(suffix),
                  let header = _dyld_get_image_header(i) else { continue }
            var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0..<header.pointee.ncmds {
                let cmd = p.load(as: load_command.self)
                if cmd.cmd == LC_UUID {
                    let u = p.load(as: uuid_command.self).uuid
                    return UUID(uuid: u).uuidString.lowercased()
                }
                p = p.advanced(by: Int(cmd.cmdsize))
            }
        }
        return nil
    }

    /// "7.2.9-steamac #1 SMP PREEMPT Sun Oct 4 11:27:59 UTC 2026" from a raw arm64 Image.
    static func kernelVersion(image path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        let needle = Data("Linux version ".utf8)
        var from = data.startIndex
        while let r = data.range(of: needle, in: from..<data.endIndex) {
            let end = data[r.upperBound...].prefix(400).firstIndex { $0 == 0 || $0 == 10 } ?? min(data.endIndex, r.upperBound + 400)
            let text = String(decoding: data[r.upperBound..<end], as: UTF8.self)
            if let hash = text.range(of: " #"), text[hash.upperBound...].first?.isNumber == true {
                let release = text.prefix { $0 != " " }
                return (release + text[hash.lowerBound...]).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            from = r.upperBound
        }
        return nil
    }

    static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGTRAP: return "SIGTRAP"
        case SIGFPE: return "SIGFPE"
        case SIGKILL: return "SIGKILL"
        case SIGTERM: return "SIGTERM"
        case SIGINT: return "SIGINT"
        case SIGHUP: return "SIGHUP"
        case SIGPIPE: return "SIGPIPE"
        case SIGSYS: return "SIGSYS"
        default: return "signal \(sig)"
        }
    }
}

/// Error patterns in the supervisor's stderr stream (both processes). Multi-line messages
/// (MoltenVK compile errors, Rust panics) collect their continuation lines first. virglrenderer's
/// "pipeline N creation failed on host" is no report of its own (a breadcrumb only): the
/// MoltenVK error before it carries the details. Neither are a guest process's teardown
/// (`isTeardown`) and the lines of other threads that stop after it (`isBystander`).
private struct LineScanner {
    struct Finding {
        let kind: CrashReporting.Kind
        let key: String
        let message: String
        var extra: [String: String] = [:]
    }

    /// MoltenVK logs complete bounded small shaders, or excerpts of larger sources,
    /// after compilation fails. Keep each stage separate from descriptors and interfaces.
    static let mslPrefix = "[mvk-msl] "
    static let mslLimit = FailedShaderAttachments.recordLimit  // Bounded source + prefixes, at most eight stages.

    private final class Pending {
        let kind: CrashReporting.Kind
        let header: String
        var lines: [String] = []
        var msl: [String] = []
        var mslCount = 0
        var stage: String?
        var stages: [String: String] = [:]
        var interfaces = ""
        var descriptor = ""
        var stageCounts: [String: Int] = [:]
        var interfaceCount = 0

        init(kind: CrashReporting.Kind, header: String) { self.kind = kind; self.header = header }

        func appendMSL(_ text: String) {
            // A Metal descriptor alone can fill the entire Sentry extra (STEAMAC-2M).
            // Reserve the beginning for the actual locations, types and blend state.
            if text.hasPrefix("// Metal pipeline descriptor:") {
                if descriptor.utf8.count < FailedShaderAttachments.extraLimit { descriptor += text + "\n" }
                return
            }
            if text.hasPrefix("// Vulkan static blend ")
                || text.hasPrefix("// color-attachment ") {
                appendInterface(text)
                return
            }
            let prefix = "// Pipeline failure MSL stage="
            if text.hasPrefix(prefix),
               let number = Int(text.dropFirst(prefix.count).prefix(while: { $0.isNumber })),
               (0...63).contains(number), stages.count < 8 || stages[String(number)] != nil {
                stage = String(number)
            } else if text.hasPrefix("// Failed graphics pipeline stage interfaces") {
                stage = nil
            }
            // Retain complete attachment candidates independently of short extras.
            // Maintain counts while appending: rescanning each growing Swift String
            // for every shader line makes large failure records quadratic.
            if let stage {
                let count = stageCounts[stage, default: 0]
                let addition = String((text + "\n").prefix(max(0, LineScanner.mslLimit - count)))
                stages[stage, default: ""] += addition
                stageCounts[stage, default: 0] += addition.count
            } else if !stages.isEmpty {
                appendInterface(text)
            } else if mslCount < LineScanner.mslLimit {
                let line = String(text.prefix(LineScanner.mslLimit - mslCount))
                msl.append(line)
                mslCount += line.count + 1
            }
        }

        private func appendInterface(_ text: String) {
            guard interfaceCount < LineScanner.mslLimit else { return }
            let addition = String((text + "\n").prefix(LineScanner.mslLimit - interfaceCount))
            interfaces += addition
            interfaceCount += addition.count
        }

        var hasMSL: Bool { !msl.isEmpty || !stages.isEmpty || !interfaces.isEmpty || !descriptor.isEmpty }
    }
    private var pending: Pending?
    private var multiSerial: Int?
    private var metalLoss: Finding?
    private(set) var metalSerial: Int?
    /// Newest multi-line message still open; CrashReporting reports it after a pause.
    var pendingSerial: Int? { multiSerial }
    private var serial = 0
    /// Last launcher error line (`[steamac-vm] error: …`), for VM exit reports.
    private(set) var lastError: String?
    /// Keep the first-throw reason and stack even if other threads fill the breadcrumb ring.
    private(set) var nativeException: [String] = []
    private var collectingNativeException = false

    mutating func resetExitDiagnostics() {
        discardMetalLoss()
        lastError = nil
        nativeException = []
        collectingNativeException = false
    }

    mutating func feed(_ line: String) -> [Finding] {
        var out: [Finding] = []
        if line.hasPrefix("*** Terminating app due to uncaught exception ") {
            nativeException = [String(line.prefix(2000))]
            collectingNativeException = true
        } else if collectingNativeException {
            if line == ")" || nativeException.count >= 32 {
                collectingNativeException = false
            } else if line.hasPrefix("*** First throw call stack:") || line == "("
                        || line.first?.isWhitespace == true {
                nativeException.append(String(line.prefix(500)))
            }
        }
        if let p = pending {
            if p.kind == .pipelineCompile && line.hasPrefix(Self.mslPrefix) {
                p.appendMSL(String(line.dropFirst(Self.mslPrefix.count)))
                return out
            }
            let continuation = !line.hasPrefix("[") && !line.hasPrefix("thread '") && !Self.isGPUFatal(line)
            if continuation && p.lines.count >= 6 && p.kind == .pipelineCompile && !p.hasMSL {
                return out   // more compiler output than the report keeps; the source may follow
            }
            if continuation && p.lines.count < 6 && !p.hasMSL && !line.trimmingCharacters(in: .whitespaces).isEmpty {
                p.lines.append(line)
                if p.kind == .rustPanic { out.append(finish()) }
                return out
            }
            // Other stderr writers can interleave between Metal's error and its MSL.
            // Keep the report open until its renderer completion, another Metal error,
            // a real fatal event, or the existing timeout/EOF flush.
            if p.kind != .pipelineCompile || line.hasPrefix("[mvk-error]") || line.hasPrefix("[mvk-warn]")
                || line.contains("vkr: pipeline ") && line.contains("creation failed on host") || Self.isGPUFatal(line)
                || line.hasPrefix("thread '") && line.contains("panicked at") {
                out.append(finish())
            }
        }
        if line.hasPrefix("[steamac-vm] error: ") || line.hasPrefix("[steamac-vm] provision failed") {
            lastError = String(line.dropFirst("[steamac-vm] ".count).prefix(300))
        } else if line.contains("failed assertion") || line.contains("panicked at") || line.hasPrefix("Fatal error: ") {
            lastError = String(line.prefix(300))
        }
        if Self.isTeardown(line) || Self.isBystander(line) {
            // breadcrumb only
        } else if Self.isGPUFatal(line) {
            if line.hasPrefix("MESA: error: VK_ERROR_DEVICE_LOST: Command queue error ") {
                collectMetalLoss(line)
            } else if metalLoss == nil {
                out.append(gpuFatal(line))
            }
        } else if line.hasPrefix("[mvk-error]") && line.contains("compile failed") {
            begin(.pipelineCompile, line)
        } else if line.hasPrefix("thread '") && line.contains("panicked at") {
            begin(.rustPanic, line)
        }
        return out
    }

    /// The open multi-line message (the VM process ended), or only if `serial` names it (a pause
    /// after it).
    mutating func flushPending(serial only: Int? = nil) -> [Finding] {
        var findings: [Finding] = []
        if only == nil, let metalSerial, let loss = flushMetalLoss(serial: metalSerial) {
            findings.append(loss)
        }
        if pending != nil, only == nil || only == multiSerial { findings.append(finish()) }
        return findings
    }

    private mutating func collectMetalLoss(_ line: String) {
        guard let first = metalLoss else {
            serial += 1
            metalSerial = serial
            metalLoss = gpuFatal(line)
            return
        }
        // One GPU-fatal report per boot. Prefer a concrete failure over a
        // discarded buffer, but never label the victim itself as the cause.
        let prior = Self.metalOutcome(first.message)
        guard prior == nil || prior == "InnocentVictim",
              let outcome = Self.metalOutcome(line), outcome != "InnocentVictim" else { return }
        metalLoss = gpuFatal(line)
        metalLoss?.extra["metal_first_outcome"] = prior
    }

    mutating func flushMetalLoss(serial: Int) -> Finding? {
        guard metalSerial == serial else { return nil }
        defer { discardMetalLoss() }
        return metalLoss
    }

    mutating func discardMetalLoss() {
        metalLoss = nil
        metalSerial = nil
    }

    static func hasShaderSource(_ extra: [String: String]) -> Bool {
        extra.contains { key, value in
            if key == "msl_error_context" { return !value.isEmpty }
            if key == "msl_source" { return value.contains("#include") || value.contains("using namespace metal;") }
            return key.hasPrefix("msl_stage_") && value.contains("\n1: ")
        }
    }

    private static func isGPUFatal(_ line: String) -> Bool {
        line.contains("fatal decoder state") || line.contains("vn_dispatch_command failed")
            || line.contains("hit device lost") || line.contains("CS error") || line.contains("Lost VkDevice")
            || line.contains("VK_ERROR_DEVICE_LOST")
    }

    /// virglrenderer (patch 0010): "resource N destroyed while ring R uses it (CS error)" /
    /// "… destroyed while the context replies into it (CS error)". Only a guest process tearing
    /// down frees a ring's or reply buffer's resource while the context still uses it: Steam's
    /// gldriverquery / d3ddriverquery probes on every start, a game exiting, fossilize_replay
    /// killed when the user skips Steam's shader processing (STEAMAC-G, 2026-10-05 16:09:54).
    /// The context dies with its process; nothing is lost for anyone else.
    static func isTeardown(_ line: String) -> Bool {
        line.contains("CS error")
            && (line.contains(" destroyed while ring ") || line.contains(" destroyed while the context replies into it"))
    }

    /// virglrenderer (patch 0010): another thread of a context that went fatal stops
    /// ("<command> stopped: the context went fatal on another thread", "…submit_cmd: stopping,
    /// the context went fatal on another thread"); the thread that raised it logs its own line.
    /// The two "early bail" paths likewise only test an already-fatal context/decoder
    /// (vkr_context.c / vkr_ring.c), including normal probe/session teardown (STEAMAC-G).
    static func isBystander(_ line: String) -> Bool {
        line.contains("went fatal on another thread")
            || line.contains("submit_cmd: early bail due to fatal decoder state")
    }

    /// STEAMAC-G 2026-10-05 16:09:54: the user skipped Steam's shader processing (fossilize_replay
    /// killed), then a pipeline compile of the same context stopped; earlier, the driver probes
    /// exiting at Steam start. None of it is a report.
    static let teardownSample: [String] = [
        "vkr: resource 122 destroyed while ring 187651012771488 uses it (CS error)",
        "server: socket disconnected",
        "vkr: destroying context 17 (gldriverquery) with a valid instance",
        "vkr: destroying device with valid objects",
        "vkr: resource 416 destroyed while ring 187650921533472 uses it (CS error)",
        "vkr: resource 429 destroyed while ring 281472897937072 uses it (CS error)",
        "vkr: resource 77 destroyed while the context replies into it (CS error)",
        "vkr: vkCreateGraphicsPipelines stopped: the context went fatal on another thread",
        "vkr: ring_submit_cmd: stopping, the context went fatal on another thread",
        "vkr: submit_cmd: early bail due to fatal decoder state",
        "vkr: ring_submit_cmd: early bail due to fatal decoder state",
    ].map(LineScanner.virglLine)

    /// Lines that stay reports (one each).
    static let fatalSample: [String] = [
        "[mvk-error] VK_ERROR_OUT_OF_DEVICE_MEMORY: Lost VkDevice after MTLCommandBuffer \"vkQueueSubmit MTLCommandBuffer on Queue 0-0\" "
            + "execution failed (code 8): Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)",
        LineScanner.virglLine("vkr: vkFreeMemory resulted in CS error"),
        LineScanner.virglLine("vkr: ring_submit_cmd: vn_dispatch_command failed"),
        LineScanner.virglLine("vkr: fatal decoder state"),
    ]

    static func virglLine(_ text: String) -> String {
        "[2026-10-05T16:09:54.208470Z WARN  krun_rutabaga_gfx::virgl_renderer] virglrenderer: " + text
    }

    // Metal 4 can map a hang, a page fault and an innocent victim to the same timeout.
    // Read only the failing commit's own feedback, not interleaved stderr from other queues.
    static func metalOutcome(_ message: String) -> String? {
        guard let queue = message.range(of: "VK_ERROR_DEVICE_LOST: Command queue error "),
              let start = message[queue.upperBound...].range(of: "), outcome=")?.upperBound,
              let end = message[start...].firstIndex(of: ",") else { return nil }
        switch message[start..<end] {
        case "Hang", "PageFault", "OutOfMemory", "InnocentVictim", "Timeout", "ImpactingInteractivity":
            return String(message[start..<end])
        default: return nil
        }
    }

    private func gpuFatal(_ line: String) -> Finding {
        Finding(kind: .gpuContextFatal, key: "boot \(ProcessInfo.processInfo.environment[Supervisor.bootEnv] ?? "")",
                message: "Guest GPU context fatal: \(line)")
    }

    private mutating func begin(_ kind: CrashReporting.Kind, _ header: String) {
        serial += 1
        multiSerial = serial
        pending = Pending(kind: kind, header: header)
    }

    private mutating func finish() -> Finding {
        let p = pending!
        pending = nil
        multiSerial = nil
        let detail = p.lines.joined(separator: "\n")
        switch p.kind {
        case .rustPanic:
            // thread 'name' panicked at src/x.rs:12:5:\n<message>
            let at = p.header.range(of: "panicked at ").map { String(p.header[$0.upperBound...]) } ?? p.header
            return Finding(kind: .rustPanic, key: CrashReporting.normalize(at), message: "Rust panic at \(at) \(detail)")
        default:
            var f = Finding(kind: p.kind, key: CrashReporting.normalize(p.header + "\n" + detail), message: "\(p.header)\n\(detail)")
            // Head ("<text>", "... (N lines total)") and error context ("L: <text>") are separate
            // extras, so long head lines never crowd out the lines around the error.
            let isContext = { (s: String) in s.firstIndex(of: ":").map { !s[..<$0].isEmpty && s[..<$0].allSatisfy(\.isNumber) } ?? false }
            let head = p.msl.filter { !isContext($0) }, context = p.msl.filter(isContext)
            if !head.isEmpty { f.extra["msl_source"] = head.joined(separator: "\n") }
            if !context.isEmpty { f.extra["msl_error_context"] = context.joined(separator: "\n") }
            for (stage, source) in p.stages { f.extra["msl_stage_" + stage] = source }
            if !p.interfaces.isEmpty || !p.descriptor.isEmpty {
                f.extra["msl_interfaces"] = p.interfaces + p.descriptor.prefix(max(0, FailedShaderAttachments.extraLimit - p.interfaceCount))
            }
            if let cache = MetalCompilerCache.failureDiagnostics(p.header + "\n" + detail) {
                f.extra["metal_cache_probe"] = cache
            }
            if p.kind == .pipelineCompile && f.message.contains("XPC_ERROR_CONNECTION_INTERRUPTED") {
                // An interrupted compiler service may have crashed or been killed. Free RAM alone
                // cannot distinguish pressure from normal compression (STEAMAC-3X).
                f.extra["host_memory"] = CrashReporting.HostMemory.current().summary
            }
            return f
        }
    }
}

/// Fingerprints reported recently, shared by both processes
/// (~/Library/Caches/es.fxgam.steamac/sentry/reported.json).
private enum ReportedStore {
    private static let lock = NSLock()
    private static var path: String {
        NSHomeDirectory() + "/Library/Caches/" + LauncherSettings.defaultDomain + "/sentry/reported.json"
    }

    /// Source-less pipeline reports may be enriched once, without changing their Sentry fingerprint.
    static func claimInProcess(_ fingerprint: String, hasSource: Bool, seen: inout [String: Bool]) -> Bool {
        if let previous = seen[fingerprint], previous || !hasSource { return false }
        seen[fingerprint] = hasSource
        return true
    }

    /// True (and recorded) unless the fingerprint was reported within `quietPeriod`.
    static func claim(_ fingerprint: String, quietPeriod: TimeInterval, hasSource: Bool = false,
                      at storePath: String? = nil, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard quietPeriod > 0 else { return true }
        lock.lock()
        defer { lock.unlock() }
        let path = storePath ?? Self.path
        var seen = (FileManager.default.contents(atPath: path)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Double]) ?? [:]
        let sourceKey = "msl-source|" + fingerprint
        let permanentKey = "permanent|" + fingerprint
        if seen[permanentKey] != nil { return false }
        if let last = seen[hasSource ? sourceKey : fingerprint], now - last < quietPeriod { return false }
        seen = seen.filter { $0.key.hasPrefix("permanent|") || now - $0.value < 60 * 86400 }
        if seen.count > 2000 {
            let permanent = seen.filter { $0.key.hasPrefix("permanent|") }
            let recent = seen.filter { !$0.key.hasPrefix("permanent|") }
                .sorted { $0.value > $1.value }.prefix(max(0, 2000 - permanent.count))
            seen = permanent
            for (key, value) in recent { seen[key] = value }
        }
        if quietPeriod.isInfinite {
            seen[permanentKey] = now
        } else {
            seen[fingerprint] = now
            if hasSource { seen[sourceKey] = now }
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: seen) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return true
    }
}

/// Supervisor stderr: fd 2 becomes a pipe; a reader thread copies everything to the original
/// stderr (terminal or log file) and hands complete lines to `onLine`. The VM process inherits
/// the pipe, so its output survives its crash (bytes already written stay in the pipe).
final class StderrTap {
    private let original: Int32
    private let readFD: Int32
    private let onLine: (String) -> Void
    private let done = DispatchSemaphore(value: 0)
    private let idle = NSCondition()
    private var busy = false
    /// FIONREAD = _IOR('f', 127, int) (the macro is not imported into Swift).
    private static let fionread: UInt = 0x4004_667f

    private init(original: Int32, readFD: Int32, onLine: @escaping (String) -> Void) {
        self.original = original
        self.readFD = readFD
        self.onLine = onLine
    }

    static func install(onLine: @escaping (String) -> Void) -> StderrTap? {
        var fds: [Int32] = [0, 0]
        let original = dup(STDERR_FILENO)
        guard original >= 0, pipe(&fds) == 0 else { return nil }
        _ = fcntl(original, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        let tap = StderrTap(original: original, readFD: fds[0], onLine: onLine)
        guard dup2(fds[1], STDERR_FILENO) >= 0 else { return nil }
        close(fds[1])
        let t = Thread { tap.run() }
        t.name = "steamac.stderr-tap"
        t.qualityOfService = .utility
        t.start()
        atexit { CrashReporting.finish() }
        return tap
    }

    private func run() {
        var buf = [UInt8](repeating: 0, count: 65536)
        var partial = [UInt8]()
        while true {
            let n = buf.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            idle.lock(); busy = true; idle.unlock()
            buf.withUnsafeBytes { p in
                var off = 0
                while off < n {
                    let w = write(original, p.baseAddress! + off, n - off)
                    if w < 0 && errno == EINTR { continue }
                    if w <= 0 { break }
                    off += w
                }
            }
            partial.append(contentsOf: buf[0..<n])
            while let nl = partial.firstIndex(of: 10) {
                let line = String(decoding: partial[..<nl].prefix(2000), as: UTF8.self)
                partial.removeSubrange(...nl)
                onLine(line)
            }
            if partial.count > 8192 { partial.removeAll() }
            var avail: Int32 = 0
            if ioctl(readFD, StderrTap.fionread, &avail) == 0 && avail == 0 {
                idle.lock(); busy = false; idle.broadcast(); idle.unlock()
            }
        }
        idle.lock(); busy = false; idle.broadcast(); idle.unlock()
        done.signal()
    }

    /// Until everything written so far was processed (or 1 s).
    func waitIdle() {
        idle.lock()
        defer { idle.unlock() }
        var avail: Int32 = 0
        let deadline = Date().addingTimeInterval(1)
        while busy || (ioctl(readFD, StderrTap.fionread, &avail) == 0 && avail > 0) {
            if !idle.wait(until: deadline) { break }
        }
    }

    /// Restore fd 2 and let the reader finish the pipe (other holders of the write end, e.g. a
    /// helper still running, cap the wait at `timeout`).
    func drain(timeout: TimeInterval) {
        guard dup2(original, STDERR_FILENO) >= 0 else { return }
        _ = done.wait(timeout: .now() + timeout)
    }
}

/// How the VM process ended (Supervisor.spawnAndWait reads the details from the zombie before it
/// reaps it).
struct VMExit {
    /// Exit status, or 128 + the signal that killed it.
    var status: Int32
    /// The VM process (0 when it never started).
    var pid: pid_t = 0
    /// kevent NOTE_EXIT_DETAIL bits, nil when the exit was not observed.
    var detail: UInt32?
    /// Lifetime peak phys_footprint, bytes (a zombie's current footprint is already 0).
    var peakFootprint: UInt64?

    var signal: Int32 { status > 128 ? status - 128 : 0 }
    /// Keep only the basic reason and a fixed sender category, never a PID, name or raw payload.
    struct KernelReason {
        let namespace: UInt32
        let code: UInt64
        var sender: String?

        static func read(pid: pid_t, includeSender: Bool) -> Self? {
            var info = proc_exitreasonbasicinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            // XNU bsd/sys/proc_info_private.h: PROC_PIDEXITREASONBASICINFO.
            guard proc_pidinfo(pid, 25, 0, &info, size) == size, info.beri_namespace != 0 else { return nil }
            var reason = Self(namespace: info.beri_namespace, code: info.beri_code)
            if includeSender, reason.namespace == 2, reason.code == SIGKILL {
                reason.sender = signalSender(child: pid, size: info.beri_reason_buf_size)
            }
            return reason
        }

        // XNU build_signal_reason records the sender in two small kcdata items. The parent
        // can read them with PROC_PIDEXITREASONINFO only until waitpid reaps the child.
        private static func signalSender(child: pid_t, size: UInt32) -> String? {
            guard size > 0, size <= 1024 else { return nil }
            return withUnsafeTemporaryAllocation(byteCount: Int(size), alignment: 16) { buffer in
                var info = proc_exitreasoninfo()
                info.eri_reason_buf_size = size
                info.eri_kcd_buf = UInt64(UInt(bitPattern: buffer.baseAddress))
                let stride = Int32(MemoryLayout.size(ofValue: info))
                guard proc_pidinfo(child, 24, 0, &info, stride) == stride,
                      info.eri_reason_buf_size <= size else { return nil }
                let items = kcdata_iter(buffer.baseAddress, UInt(info.eri_reason_buf_size))
                let pidItem = kcdata_iter_find_type(items, KCDATA_TYPE_PID)
                guard pidItem.item != nil, kcdata_iter_size(pidItem) == MemoryLayout<pid_t>.size else { return nil }
                let pid = kcdata_iter_payload(pidItem).loadUnaligned(as: pid_t.self)
                let nameItem = kcdata_iter_find_type(items, KCDATA_TYPE_PROCNAME)
                var name = ""
                if nameItem.item != nil {
                    let bytes = UnsafeRawBufferPointer(start: kcdata_iter_payload(nameItem), count: Int(kcdata_iter_size(nameItem)))
                    name = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                return senderCategory(pid: pid, child: child, name: name)
            }
        }

        // Process names are hints, not proof of intent. Never turn a sender into an OOM verdict.
        static func senderCategory(pid: pid_t, child: pid_t, name: String) -> String {
            switch pid {
            case child: return "vm"
            case getpid(): return "supervisor"
            case 0: return "kernel"
            case 1: return "launchd"
            default: break
            }
            switch name {
            case "Activity Monitor": return "activity-monitor"
            case "Dock", "loginwindow", "WindowServer": return "system-ui"
            case "runningboardd": return "runningboard"
            case "kill", "killall", "pkill": return "kill-tool"
            default: return "other"
            }
        }
    }
    var reason: KernelReason?
    var memoryFlag: Bool { (detail ?? 0) & UInt32(NOTE_EXIT_MEMORY) != 0 }

    var killReason: String {
        if memoryFlag { return "jetsam" }
        if (detail ?? 0) & UInt32(NOTE_EXIT_CSERROR) != 0 { return "codesigning" }
        // XNU bsd/sys/reason.h. Sender evidence is separate from the termination reason.
        switch reason?.namespace {
        case 1: return "jetsam"
        case 2: return "signal"
        case 3: return "codesigning"
        case 15: return "runningboard"
        case 20: return "watchdog"
        case 21: return "metal"
        default: return "unknown"
        }
    }

    func footprintSummary(vmMemoryMiB: String?, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String {
        var text = "VM memory \(vmMemoryMiB ?? "?") MiB; VM process peak footprint "
            + (peakFootprint.map(CrashReporting.gib) ?? "?")
        if let peakFootprint {
            if let vmMemoryMiB, let mib = Double(vmMemoryMiB), mib > 0 {
                text += String(format: "; peak/guest-RAM=%.2fx", Double(peakFootprint) / (mib * 1_048_576))
            }
            if physicalMemory > 0 {
                text += String(format: "; peak/host-RAM=%.2fx", Double(peakFootprint) / Double(physicalMemory))
            }
        }
        return text + "; guest RAM is not a process limit (GPU/renderer allocations are additional)"
    }

    /// phys_footprint and its lifetime peak of a running or zombie process, bytes.
    static func footprint(pid: pid_t) -> (current: UInt64, peak: UInt64)? {
        var ri = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? (ri.ri_phys_footprint, ri.ri_lifetime_max_phys_footprint) : nil
    }
}

/// macOS's own report of a crashed VM process (ReportCrash writes
/// ~/Library/Logs/DiagnosticReports/steamac-vm-<date>.ips a moment after the process died): the
/// exception, the Application Specific Information libraries left for the crash (libmalloc's
/// "BUG IN CLIENT OF LIBMALLOC: …" on a heap corruption trap, which the VM process's own Sentry
/// report does not carry) and the crashed thread's frames, symbolicated from the binaries' symbol
/// tables.
struct SystemCrashReport {
    var exception: String
    /// "<image>: <message>" per Application Specific Information line.
    var messages: [String]
    /// The crashed thread's first frames, "<image> <symbol> + <offset>".
    var frames: [String]
    /// The first frame's symbol outside the system's libraries (/usr/lib, /System).
    var site: String?

    var summary: String { ([exception] + messages + frames).joined(separator: "\n") }

    static let directory = NSHomeDirectory() + "/Library/Logs/DiagnosticReports"

    /// The report of process `pid`, waiting up to `timeout` for ReportCrash to write it.
    static func find(pid: pid_t, timeout: TimeInterval, directory: String = directory,
                     diagnostics: inout String) -> SystemCrashReport? {
        guard pid > 0 else {
            diagnostics = "unavailable: invalid pid=\(pid)"
            return nil
        }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + timeout
        while true {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: directory) }
            catch {
                let e = error as NSError
                diagnostics = "unavailable: pid=\(pid); directory error \(e.domain) \(e.code)"
                return nil
            }
            var recent = 0, unreadable = 0, incomplete = 0, otherPid = 0
            for name in names where name.hasPrefix("steamac-vm") && name.hasSuffix(".ips") {
                let path = directory + "/" + name
                guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                      abs(Date().timeIntervalSince(modified)) < 600 else { continue }
                recent += 1
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                    unreadable += 1
                    continue
                }
                if let report = parse(text, pid: pid) {
                    diagnostics = "found: pid=\(pid); waited=\(String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started))s; frames=\(report.frames.count)"
                    return report
                }
                if let newline = text.firstIndex(of: "\n"),
                   let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
                   let reportedPid = body["pid"] as? Int, reportedPid != Int(pid) {
                    otherPid += 1
                } else {
                    incomplete += 1
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now < deadline else {
                diagnostics = "unavailable: pid=\(pid); waited=\(String(format: "%.2f", now - started))s; recent=\(recent); unreadable=\(unreadable); incomplete=\(incomplete); other-pid=\(otherPid)"
                return nil
            }
            Thread.sleep(forTimeInterval: min(0.25, deadline - now))
        }
    }

    /// An .ips file: a JSON header line, then the JSON report (nil if it is another process's or
    /// not complete yet).
    static func parse(_ text: String, pid: pid_t) -> SystemCrashReport? {
        guard let newline = text.firstIndex(of: "\n"),
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
              (body["pid"] as? Int).map({ pid_t($0) }) == pid else { return nil }
        let exc = body["exception"] as? [String: Any] ?? [:]
        var exception = [exc["type"], exc["signal"]].compactMap { $0 as? String }.joined(separator: " ")
        if let subtype = exc["subtype"] as? String { exception += ": " + subtype }
        var messages: [String] = []
        for (image, lines) in (body["asi"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            for line in lines as? [String] ?? [] {
                messages.append(image + ": " + line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        var frames: [String] = []
        var site: String?
        if let faulting = body["faultingThread"] as? Int, faulting >= 0, faulting < threads.count {
            for frame in (threads[faulting]["frames"] as? [[String: Any]] ?? []).prefix(16) {
                let image = (frame["imageIndex"] as? Int).flatMap { $0 >= 0 && $0 < images.count ? images[$0] : nil }
                let name = image?["name"] as? String ?? "???"
                if let symbol = frame["symbol"] as? String {
                    frames.append("\(name) \(symbol) + \(frame["symbolLocation"] as? Int ?? 0)")
                    let path = image?["path"] as? String ?? ""
                    if site == nil && !path.hasPrefix("/usr/lib/") && !path.hasPrefix("/System/") { site = symbol }
                } else {
                    frames.append("\(name) + 0x\(String(frame["imageOffset"] as? Int ?? 0, radix: 16))")
                }
            }
        }
        return SystemCrashReport(exception: exception, messages: messages, frames: frames, site: site)
    }
}

extension CrashReporting {
    static func gib(_ bytes: UInt64) -> String {
        bytes < 1 << 30 ? "\(bytes >> 20) MiB" : String(format: "%.1f GiB", Double(bytes) / 1_073_741_824)
    }

    /// The host's memory right now (vm_stat numbers, swap, the kernel's pressure level).
    struct HostMemory {
        /// normal / warning / critical (kern.memorystatus_vm_pressure_level).
        var pressure: String
        /// kern.memorystatus_level: memory available to apps, percent.
        var availablePercent: Int?
        var summary: String
        var swapUsed: UInt64?
        var swapTotal: UInt64?

        static func pressureRank(_ level: String) -> Int {
            switch level {
            case "normal": return 1
            case "warning": return 2
            case "critical": return 3
            default: return 0
            }
        }

        static func pressureLevel() -> String {
            switch sysctlInt("kern.memorystatus_vm_pressure_level") {
            case 1: return "normal"
            case 2: return "warning"
            case 4: return "critical"
            default: return "unknown"
            }
        }

        static func current() -> HostMemory {
            let pressure = pressureLevel()
            let available = sysctlInt("kern.memorystatus_level")
            var parts = ["host: \(gib(ProcessInfo.processInfo.physicalMemory)) RAM"]
            var vm = vm_statistics64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
            }
            if kr == KERN_SUCCESS {
                let page = UInt64(vm_kernel_page_size)
                parts.append("free \(gib(UInt64(vm.free_count) * page))")
                parts.append("active \(gib(UInt64(vm.active_count) * page))")
                parts.append("inactive \(gib(UInt64(vm.inactive_count) * page))")
                parts.append("wired \(gib(UInt64(vm.wire_count) * page))")
                parts.append("compressed \(gib(UInt64(vm.compressor_page_count) * page))")
            }
            var swap = xsw_usage()
            var size = MemoryLayout<xsw_usage>.size
            let hasSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
            if hasSwap {
                parts.append("swap used \(gib(swap.xsu_used)) of \(gib(swap.xsu_total))")
            }
            parts.append("available \(available.map { "\($0) %" } ?? "?")")
            parts.append("pressure \(pressure)")
            return HostMemory(pressure: pressure, availablePercent: available, summary: parts.joined(separator: ", "),
                              swapUsed: hasSwap ? swap.xsu_used : nil, swapTotal: hasSwap ? swap.xsu_total : nil)
        }

        private static func sysctlInt(_ name: String) -> Int? {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
        }
    }
}

/// Supervisor: the host's memory pressure changes (DispatchSource) while a VM process runs,
/// with that process's footprint at each, for "VM process killed" reports; each change is
/// also logged (launcher log, breadcrumbs).
private final class MemoryWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?
    private var timer: DispatchSourceTimer?
    private var started = Date()
    private var events: [(at: Date, level: String, footprint: UInt64?)] = []
    private var samples: [(at: Date, text: String)] = []
    private var nextSample = 0
    private var sampledPeak: (at: Date, level: String, footprint: UInt64)?

    func start() {
        guard source == nil else { return }
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        s.setEventHandler { [weak self, weak s] in
            guard let e = s?.data else { return }
            self?.record(e.contains(.critical) ? "critical" : e.contains(.warning) ? "warning" : "normal")
        }
        s.resume()
        source = s
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 10, repeating: 10, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.resume()
        self.timer = timer
    }

    /// A new VM process: the history starts with the current level.
    func reset() {
        let level = CrashReporting.HostMemory.pressureLevel()
        lock.withLock {
            started = Date()
            events = [(started, level, nil)]
            samples.removeAll(keepingCapacity: true)
            samples.reserveCapacity(12)
            nextSample = 0
            sampledPeak = nil
        }
    }

    private func record(_ level: String) {
        let pid = Supervisor.vmPid
        let footprint = pid > 0 ? VMExit.footprint(pid: pid)?.current : nil
        lock.withLock {
            events.append((Date(), level, footprint))
            if events.count > 24 { events.removeSubrange(1..<(events.count - 23)) }   // keep the start
        }
        log("memory pressure: \(level)" + (footprint.map { " (VM process footprint \(CrashReporting.gib($0)))" } ?? ""))
    }

    /// Host state must be sampled before a kill: sampling only after waitpid sees memory
    /// already reclaimed from the VM (STEAMAC-S). Keep two minutes without per-tick logging.
    private func sample() {
        let pid = Supervisor.vmPid
        guard pid > 0, let footprint = VMExit.footprint(pid: pid) else { return }
        let at = Date()
        let host = CrashReporting.HostMemory.current()
        let text = "VM footprint \(CrashReporting.gib(footprint.current)); " + host.summary
        lock.withLock {
            // A sample taken across a guest reboot must not enter the new VM's history.
            guard at >= started, Supervisor.vmPid == pid else { return }
            if samples.count < 12 { samples.append((at, text)) }
            else { samples[nextSample] = (at, text) }
            nextSample = (nextSample + 1) % 12
            if CrashReporting.HostMemory.pressureRank(host.pressure)
                > CrashReporting.HostMemory.pressureRank(sampledPeak?.level ?? "unknown") {
                sampledPeak = (at, host.pressure, footprint.current)
            }
        }
    }

    func recentSamples() -> String {
        lock.withLock {
            let now = Date()
            var lines = ["Pre-exit samples (every 10 s; values at report time may already be reclaimed):"]
            for offset in 0..<samples.count {
                let s = samples[(samples.count == 12 ? nextSample + offset : offset) % 12]
                lines.append("\(Int(now.timeIntervalSince(s.at))) s ago: \(s.text)")
            }
            if samples.isEmpty { lines.append("none (VM ran less than one sampling interval)") }
            return lines.joined(separator: "\n")
        }
    }

    static func selfCheck() -> [String] {
        let watch = MemoryWatch()
        // STEAMAC-S 30edebe2: dispatch events only say warning, but pre-exit
        // sysctl samples caught critical; post-exit warning must not erase it.
        watch.events = [(Date(), "warning", nil)]
        watch.sampledPeak = (Date(), "critical", 31 << 30)
        let summary = watch.summary(including: "normal")
        if summary.maxLevel != "critical" || !summary.text.contains("sampled critical")
            || !summary.text.contains("VM 31.0 GiB") {
            return ["kill: sampled critical pressure lost when no dispatch event arrived"]
        }
        return []
    }

    /// "normal at start; warning 5m12s ago (VM 14.2 GiB); critical 40s ago (VM 15.1 GiB)" and the
    /// highest level seen.
    func summary(including currentLevel: String) -> (text: String, maxLevel: String) {
        let rank = CrashReporting.HostMemory.pressureRank
        return lock.withLock {
            let now = Date()
            var max = currentLevel
            var parts: [String] = []
            for (i, e) in events.enumerated() {
                if rank(e.level) > rank(max) { max = e.level }
                let age = Int(now.timeIntervalSince(e.at))
                let when = i == 0 ? "at start (\(age / 60)m\(age % 60)s ago)" : "\(age / 60)m\(age % 60)s ago"
                parts.append("\(e.level) \(when)" + (e.footprint.map { " (VM \(CrashReporting.gib($0)))" } ?? ""))
            }
            if let peak = sampledPeak, rank(peak.level) > rank(max) {
                max = peak.level
                parts.append("sampled \(peak.level) \(Int(now.timeIntervalSince(peak.at))) s ago (VM \(CrashReporting.gib(peak.footprint)))")
            }
            return (parts.isEmpty ? "not watched" : parts.joined(separator: "; "), max)
        }
    }
}

/// `--sentry-test-crash MODE` (VM process): crash inside C / Metal / libkrun code, die by a signal
/// (kill: SIGKILL, term: SIGTERM, no report), (shader) log a MoltenVK shader compile failure
/// with its MSL source and vkr's pipeline line, or (gpu-teardown) log STEAMAC-G's guest process
/// teardown, wait past the supervisor's pause flush, then log an out-of-memory device loss: the
/// teardown must stay breadcrumbs, the device loss is the run's only report. Then exit normally.
private enum TestCrash {
    static func run(_ mode: String) -> Never {
        switch mode {
        case "kill":
            kill(getpid(), SIGKILL)
        case "term":
            signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
            Thread.sleep(forTimeInterval: 1)
        case "gpu-teardown":
            func emit(_ lines: [String]) {
                let text = lines.joined(separator: "\n") + "\n"
                text.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
            }
            emit(LineScanner.teardownSample)
            Thread.sleep(forTimeInterval: 4.5)   // past the 3 s pause after which open messages are reported
            emit([LineScanner.fatalSample[0] + " (sentry test)"])
            Thread.sleep(forTimeInterval: 0.5)
            exit(0)
        case "shader":
            let source = (1...60).map { "[mvk-msl] // sentry test MSL line \($0)" }
                + ["[mvk-msl] ... (60 lines total)", "[mvk-msl] 12: // sentry test MSL line 12"]
            let text = """
                [mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):
                program_source:12:66: error: member reference base type 'void' is not a structure or union (sentry test)
                                        spvDescriptorSet0.u0.atomic_store(3u, 0u).x;
                                        ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~^~
                .
                \(source.joined(separator: "\n"))
                [2026-01-01T00:00:00.000000Z WARN  krun_rutabaga_gfx::virgl_renderer] virglrenderer: vkr: pipeline 1 creation failed on host; draws using it will be skipped

                """
            text.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
            Thread.sleep(forTimeInterval: 0.5)
            exit(0)
        case "segv":
            // EXC_BAD_ACCESS inside libsystem's memset.
            memset(UnsafeMutableRawPointer(bitPattern: 16), 0, 64)
        case "metal":
            // Metal API assertion (MTL_DEBUG_LAYER set before the device was created): an encoder
            // released without endEncoding.
            if let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let cb = q.makeCommandBuffer() {
                _ = cb.makeComputeCommandEncoder()
                cb.commit()
            }
        default:
            // abort() from a callback inside a C library call (qsort).
            var values: [Int32] = [3, 1, 2]
            qsort(&values, values.count, MemoryLayout<Int32>.size) { _, _ in abort() }
        }
        abort()
    }
}
