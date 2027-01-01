import AppKit
import CKrun
import Darwin
import Foundation

// Both processes: a write to a closed pipe or socket fails with EPIPE instead of killing the
// process (STEAMAC-10: the VM process died in log() once the supervisor's stderr tap was gone,
// in the middle of the guest's shutdown). Before CrashReporting.setUp: Sentry's crash handler
// leaves an ignored SIGPIPE alone. The VM process gets it ignored from the supervisor too.
signal(SIGPIPE, SIG_IGN)

// Finder / `open` launch of the .app: console + launcher log go to ~/Library/Logs/es.fxgam.steamac.
if !Supervisor.isChild { AppBundle.redirectOutputIfLaunchedFromFinder() }

let settings = LauncherSettings.shared
var options: Options
var settingsOverrides: [LauncherSettings.Key: String]
do {
    (options, settingsOverrides) = try Options.resolve(CommandLine.arguments, settings: settings)
} catch {
    FileHandle.standardError.write("steamac-vm: \(error)\n\n\(Options.usage)\n".data(using: .utf8)!)
    MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("FX Steam Launcher cannot start", error.localizedDescription) }
    exit(2)
}
if !Supervisor.isChild, let id = options.launchGame, let disk = options.disks.first {
    switch GameLaunchChannel.forward(id, disk: disk.path) {
    case .accepted:
        log("shortcut: running SteamOS accepted \(id)")
        exit(0)
    case .unavailable:
        MainActor.assumeIsolated { AppBundle.shortcutFailed(id) }
        exit(1)
    case .noSession:
        // An older launcher can own the disk without supporting game shortcuts.
        if DiskLock.inUse(disk.path) {
            MainActor.assumeIsolated { AppBundle.shortcutFailed(id) }
            exit(1)
        }
        log("shortcut: starting SteamOS for \(id)")
    }
}
if Supervisor.isChild, let driver = Supervisor.profileDriver { options.vulkanDriver = driver }
settings.bootedDriver = Supervisor.isChild ? options.vulkanDriver : nil
settings.bootedDXMT = Supervisor.isChild ? options.wmtrLibrary != nil : nil
settings.bootedGPTK = Supervisor.isChild ? options.gptk != nil : nil

// Decide before anything can initialise Metal: off means no Apple HUD completion handlers,
// not just a hidden overlay. Enabling the HUD later takes effect on the next VM boot.
MetalHUD.configure(isChild: Supervisor.isChild, headless: options.headless, requested: settings.metalHUD,
                   driver: options.vulkanDriver)

if options.selftestMetalCache { MetalCompilerCache.selfTest() }
// Before CrashReporting's GPU tags, the window or either Vulkan driver can initialise Metal.
MetalCompilerCache.prepare()
// The VM process: before virglrenderer loads a Vulkan driver, which looks the store up (ShaderStore)
if Supervisor.isChild { ShaderStore.open(settings: settings) }

// MoltenVK (loaded by virglrenderer in this process) logs every instance/device creation at info
// level, which buries the guest console. Errors only, unless the user asks for more.
setenv("MVK_CONFIG_LOG_LEVEL", "1", 0)
// Settings > Shaders "Compile shaders without stopping the game" off: KosmicKrisp's draws and
// dispatches wait for their program (read when a device is created, so per boot)
if Supervisor.isChild && !settings.asyncShaderCompile {
    setenv("MESA_KK_ASYNC_DRAWS", "0", 1)
    log("shaders: draws and dispatches wait for their program (asynchronous compilation off)")
}

// Crash reporting (Settings > General; both the supervisor and each VM process).
CrashReporting.setUp(options: options, settings: settings)
CrashReporting.runTests(&options)

if options.selftestDisplay { SelfTest.run(options) }
if options.selftestOverlay { OverlaySelfTest.run(options) }
if options.overlayPreview { OverlayPreview.run(options) }
if options.selftestStall { StallSelfTest.run(options) }
if options.selftestPill { PillSelfTest.run(options) }
if options.selftestSettings { SettingsSelfTest.run(options, overrides: settingsOverrides) }
if options.selftestProvision { ProvisionSelfTest.run(options) }
if options.selftestRemotePlay { RemotePlaySelfTest.run() }
if options.selftestStream { StreamSelfTest.run() }
if options.selftestPointer { PointerSelfTest.run() }
if options.selftestGameLayers { GameLayerSelfTest.run() }
if options.createDisk != nil { CreateDiskCLI.run(options, settings: settings) }
if let disk = options.growDisk {
    do {
        guard options.explicit.contains("--home-gib") else { throw OptionError("--grow-disk requires --home-gib N") }
        try DiskGrower.grow(DiskGrower.request(path: disk, homeGiB: options.createHomeGiB))
        print("Disk enlarged. Start SteamOS to grow home to \(options.createHomeGiB) GiB.")
        exit(0)
    } catch {
        FileHandle.standardError.write("grow-disk: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
if let disk = options.shrinkDisk {
    do {
        guard options.explicit.contains("--home-gib") else { throw OptionError("--shrink-disk requires --home-gib N") }
        let request = try DiskShrinker.request(path: disk, homeGiB: options.createHomeGiB)
        _ = try DiskShrinker.apply(request, allowGuestPass: false)
        print("Disk shrunk to \(request.homeGiB) GiB home capacity.")
        exit(0)
    } catch {
        FileHandle.standardError.write("shrink-disk: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
if let disk = options.showSSHPassword {
    guard let id = GuestPassword.identity(ofDisk: disk) else { fatal("\(disk): not a GPT disk image") }
    guard let state = GuestPassword.state(disk: id), let pw = GuestPassword.password(disk: id) else {
        fatal("no generated SSH password for \(disk) (disk \(id)); enable SSH in Settings > Network and Streaming")
    }
    print("user \(GuestPassword.user)\npassword \(pw)\nstate \(state.rawValue)\ndisk \(id)")
    exit(0)
}
// Refuse before first-run disk creation, gvproxy, or libkrun startup. A VM's paravirtual GPU
// can initialise Metal successfully while the nested Hypervisor API cannot create a guest.
let hostEnvironment = VM.HostEnvironment.current
log("virtualization host: \(hostEnvironment.diagnostic)")
if let reason = hostEnvironment.rejection {
    log("SteamOS startup refused: \(reason)")
    MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS could not start", reason) }
    exit(CrashReporting.startupRejectedStatus)
}
// The process the user runs supervises one VM process per boot (see Supervisor); it re-reads
// the settings before every boot.
if !Supervisor.isChild {
    Supervisor.run(launchGame: options.launchGame) { try Options.resolve(CommandLine.arguments, settings: LauncherSettings()).0 }
}
if options.needsDisk { FirstRun.run(settings: settings) }
settings.noteBoot(overrides: settingsOverrides, autoCapture: options.autoCapture)

// After a guest reboot, keep the window's size only if the guest display follows the window;
// otherwise the configured / --display size stands (it may be larger than the window).
if settings.followWindowSize, let f = Supervisor.windowFrame, !f.isEmpty, !options.headless {
    let content = NSWindow.contentRect(forFrameRect: NSRectFromString(f), styleMask: [.titled, .closable, .miniaturizable, .resizable])
    let maxSide = VM.maxDisplaySide & ~1
    options.displayWidth = min(maxSide, max(Int(WindowController.minGuestSize.width), Int(content.width) & ~1))
    options.displayHeight = min(maxSide, max(Int(WindowController.minGuestSize.height), Int(content.height) & ~1))
}

// MARK: VM process (one boot)

let windowTitle = "FX Steam Launcher"

/// Graceful shutdown policy shared by window close, menu, signals and the console escape; window
/// close / menu Suspend / Dock click / Quit while suspended (SuspendController).
final class Lifecycle: NSObject, NSApplicationDelegate {
    /// Restored on our own exit() paths (libkrun's _exit skips atexit; the supervisor restores then).
    nonisolated(unsafe) static var console: Console?
    var vm: VM?
    var progress: BootProgress?
    weak var window: WindowController?
    var settingsWindow: SettingsWindowController?
    var settingsContext: SettingsContext?
    var suspender: SuspendController?
    var gameProfiles: GameProfileController?
    /// Opens Report a Problem over the VM window.
    var report: (() -> Void)?
    private var requestedAt: Date?
    /// SteamOS can take ~2 min to stop (systemd stop-job timeouts) before libkrun exits.
    static let gracePeriod: TimeInterval = 180

    private var shrinkingHome: Bool { progress?.isShrinking == true }

    private func requireShrinkFinished() -> Bool {
        guard shrinkingHome else { return true }
        log("shrink-disk: shutdown, restart and updates are unavailable until the disk is ready")
        window?.setStatus(String(localized: "Wait until the disk shrink is finished."))
        return false
    }

    /// Force quit: no relaunch even if a restart was pending; the status tells the supervisor the
    /// user asked for it (CrashReporting.forceQuitStatus).
    private func forceQuit() -> Never {
        log("force quit")
        if let dir = Supervisor.runDir { try? FileManager.default.removeItem(atPath: Supervisor.rebootMarker(dir)) }
        exit(CrashReporting.forceQuitStatus)
    }

    func requestShutdown(force: Bool = false) {
        guard requireShrinkFinished() else { return }
        CrashReporting.noteUserExit()
        if let at = requestedAt {
            // A terminal ^C reaches both the supervisor and us; its forwarded copy is not a second request.
            if !force && Date().timeIntervalSince(at) < 1 { return }
            forceQuit()
        }
        if force { forceQuit() }
        requestedAt = Date()
        // A paused guest cannot see the power key: let it run (window back, shutdown overlay). One
        // that slept finishes its sleep job first (logind ignores the key while that runs).
        suspender?.resume(origin: "shutdown")
        let pressPowerKey = { [weak self] in
            guard let vm = self?.vm, vm.requestShutdown() else {
                log("no guest power key available; exiting")
                exit(0)
            }
            log("power key sent to guest; repeat the request to force quit")
        }
        progress?.hostRequestedShutdown()
        window?.setStatus(String(localized: "shutting down… (close again to force quit)"))
        startGraceTimer()
        if let suspender { suspender.whenAwake(pressPowerKey) } else { pressPowerKey() }
    }

    /// The supervisor is gone (killed; gvproxy went with it): shut the guest down cleanly. Never a
    /// force quit: exiting cuts a shutdown already under way short (the guest's disk), so that one
    /// just continues.
    func supervisorExited() {
        guard requestedAt == nil else {
            log("launcher supervisor exited; the guest's shutdown continues")
            return
        }
        log("launcher supervisor exited; shutting the guest down")
        requestShutdown()
    }

    /// Sparkle's Install and Relaunch (SparkleUpdates): SteamOS powers off as with Shut Down
    /// (power key, grace period, never a force quit); Sparkle installs once the launcher is gone.
    /// A shutdown or restart already under way serves (a restart became the update's relaunch).
    func shutdownForUpdate() {
        guard requireShrinkFinished() else { return }
        if requestedAt != nil { log("update: SteamOS is already shutting down"); return }
        if let progress, case .shutdown = progress.state.phase { log("update: SteamOS is already shutting down"); return }
        requestShutdown()
    }

    /// "Restart VM" (menu / Settings): power the guest off cleanly, then the supervisor boots it
    /// again with the current settings.
    func requestRestart() {
        guard requireShrinkFinished() else { return }
        CrashReporting.noteUserExit()
        guard requestedAt == nil, let vm, let progress else { return }
        requestedAt = Date()
        suspender?.resume(origin: "restart")
        progress.hostRequestedRestart()   // onRebootIntent writes the supervisor's reboot marker
        settingsContext?.restartRequested = true
        window?.setStatus(String(localized: "restarting… (close to force quit)"))
        startGraceTimer()
        let pressPowerKey = {
            guard vm.requestShutdown() else {
                log("no guest power key available; restarting the VM process")
                exit(0)
            }
            log("restart: power key sent to guest; the VM starts again once it is off")
        }
        if let suspender { suspender.whenAwake(pressPowerKey) } else { pressPowerKey() }
    }

    private func startGraceTimer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Lifecycle.gracePeriod) {
            log("guest did not power off within \(Int(Lifecycle.gracePeriod)) s; forcing exit")
            exit(1)
        }
    }

    /// Window close button / Cmd+W: Settings > General "When closing the window" (also while
    /// SteamOS sleeps: Suspend hides the window, Shut Down wakes it to power off). Closing again
    /// while SteamOS shuts down force-quits (requestShutdown).
    func windowCloseRequested() {
        if requestedAt == nil, LauncherSettings.shared.closeAction == .suspend, suspend(origin: "window close") { return }
        requestShutdown()
    }

    /// The VM may be paused (suspend, guest sleep): not while SteamOS shuts down or restarts (it
    /// must run to finish).
    var canPause: Bool {
        !shrinkingHome && requestedAt == nil && (progress.map { if case .shutdown = $0.state.phase { return false } else { return true } } ?? true)
    }

    @discardableResult
    func suspend(origin: String) -> Bool {
        guard canPause, let suspender else { return false }
        return suspender.suspend(origin: origin)
    }

    /// Dock icon click / opening the app again: resume a suspended VM (its window comes back
    /// with it), wake a sleeping one (AppKit's default then brings a minimized window back).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let suspender, suspender.paused else { return true }
        let hidden = suspender.suspended
        suspender.resume(origin: "reopen: Dock icon or opening the app")
        return !hidden
    }

    /// Dock "Quit" / Cmd+Q / logout: shut the guest down instead of killing it. While suspended
    /// a user's Quit asks first (the suspended state is lost; SuspendController.askQuit, answered
    /// later without a modal loop); logout / restart / shutdown of the Mac does not.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard requireShrinkFinished() else { return .terminateCancel }
        // Sparkle's installer asks the app to quit once the update is handed over; SteamOS's
        // shutdown for it is under way (shutdownForUpdate): another request would force-quit.
        if Lifecycle.quitByUpdater {
            log("update: quit request from Sparkle's installer: SteamOS's shutdown for the update is under way")
            return .terminateCancel
        }
        if requestedAt == nil, let suspender, suspender.suspended, !Lifecycle.quitBySystem {
            suspender.askQuit { [weak self] in self?.requestShutdown() }
            return .terminateCancel
        }
        requestShutdown()
        return .terminateCancel
    }

    private static var quitByUpdater: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0 else { return false }
        return SparkleUpdates.isUpdater(pid: pid)
    }

    /// The quit Apple event comes from a logout, restart or shutdown of the Mac.
    private static var quitBySystem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAEShowShutdownDialog, kAERestart, kAEShutDown]
            .map { OSType($0) }.contains(reason)
    }

    @objc func menuSuspend() {
        if let suspender, suspender.suspended { suspender.resume(origin: "menu") } else { suspend(origin: "menu") }
    }
    @objc func menuShutdown() { requestShutdown() }
    @objc func menuRestart() { requestRestart() }
    @objc func menuForceQuit() { requestShutdown(force: true) }
    @objc func menuFullscreen() { window?.window.toggleFullScreen(nil) }
    @objc func menuGrab() { window?.grabPointer() }
    @objc func menuOverlay() { window?.toggleOverlay() }
    @objc func menuMetalHUD() { window?.toggleMetalHUD() }
    @objc func menuSettings() { if requireShrinkFinished() { settingsWindow?.show() } }
    @objc func menuReport() { report?() }
    @objc func menuCheckForUpdates() { if requireShrinkFinished() { UpdateChecker.shared.menuAction() } }
}

extension Lifecycle: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if shrinkingHome, let action = item.action,
           [#selector(menuShutdown), #selector(menuRestart), #selector(menuForceQuit),
            #selector(menuSuspend), #selector(menuSettings), #selector(menuCheckForUpdates)].contains(action) {
            return false
        }
        if item.action == #selector(menuMetalHUD) {
            item.state = LauncherSettings.shared.metalHUD ? .on : .off
            // libMTLHud's own item (MainMenu.adoptHUDMenuItems): titled and ticked like the View menu item.
            if item.tag == MainMenu.adoptedHUDItemTag { item.title = String(localized: "Show Metal Performance HUD (Ctrl+Cmd+P)") }
            item.toolTip = MetalHUD.crashWarning + " " + MetalHUD.restartNote
        }
        if item.action == #selector(menuCheckForUpdates) {
            item.title = UpdateChecker.shared.menuTitle
            item.badge = UpdateChecker.shared.available != nil ? NSMenuItemBadge(string: String(localized: "New", comment: "Badge on a menu item when an update is available")) : nil
        }
        if item.action == #selector(menuSuspend) {
            let suspended = suspender?.suspended ?? false
            item.title = suspended ? String(localized: "Resume", comment: "App menu: resume the suspended VM")
                                   : String(localized: "Suspend", comment: "App menu: freeze the VM in memory")
            return suspender != nil && requestedAt == nil
        }
        return true
    }
}

let lifecycle = Lifecycle()
let display = DisplayBackend()
var signalSources: [DispatchSourceSignal] = []

func onSignal(_ sig: Int32, _ handler: @escaping () -> Void) {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler(handler: handler)
    s.resume()
    signalSources.append(s)
}

do {
    let console = try Console(logPath: options.logFile)
    console.onEscape = { force in DispatchQueue.main.async { lifecycle.requestShutdown(force: force) } }
    atexit { Lifecycle.console?.restoreTerminal() }
    Lifecycle.console = console

    let shrinkBoot = Supervisor.isShrinkBoot || options.cmdline.split(separator: " ").prefix(while: { $0 != "--" })
        .contains { $0.hasPrefix(DiskShrinker.cmdlineFlagPrefix) }
    let progress = BootProgress(restarting: Supervisor.bootNumber > 1, shrinking: shrinkBoot)
    lifecycle.progress = progress
    progress.onBootFailure = { detail in
        guard !options.headless, let window = lifecycle.window?.window else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "SteamOS could not start")
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }
    // Session console log for Report a Problem (run dir, removed when the launcher exits).
    if let dir = Supervisor.runDir { RollingLog.console.open(dir: dir) }
    console.onLine = { line in
        RollingLog.console.append(BootProgress.stripANSI(line))
        progress.consoleLine(line)
        CrashReporting.consoleLine(line)
        GameSessionTracker.consoleLine(line)
    }
    let progressPort = try ProgressPort()
    progress.onShrink = { ok, reason in
        if !ok { log("shrink-disk: guest reported failure: \(DiskShrinker.displayFailure(reason))") }
        if let dir = Supervisor.runDir {
            do {
                let result = ok ? "done" : "failed \(reason)"
                try Data(result.utf8).write(to: URL(fileURLWithPath: Supervisor.shrinkResultMarker(dir)), options: .atomic)
            } catch {
                log("shrink-disk: cannot record the guest result: \(error)")
                return
            }
        }
        progressPort.send("shrink-ack")
    }
    // Log bundles and compact-disk replies share fx.progress with BootProgress.
    let guestLogs = GuestLogs(port: progressPort)
    let gameIcons = GameIcons(port: progressPort)
    let diskCompact = DiskCompact(port: progressPort)
    let memoryReclaim = MemoryReclaim(port: progressPort, automatic: options.memoryReclaim)
    var shaderProgress: (String) -> Bool = { _ in false }
    progressPort.start { line in
        if guestLogs.handle(line) { return }
        if gameIcons.handle(line) { return }
        if diskCompact.handle(line) { return }
        if memoryReclaim.handle(line) { return }
        if shaderProgress(line) { return }
        progress.guestLine(line)
    }
    progress.onRebootIntent = {
        // A prepared update installs instead and Sparkle opens the new launcher (SparkleUpdates).
        if UpdateChecker.shared.takeOverReboot() { return }
        // Tell the supervisor to boot again once libkrun exits; remember where the window was
        // (unless Settings changed the default window size: then the next boot opens at that).
        guard let dir = Supervisor.runDir else { return }
        let frame = settings.windowSizeChanged ? "" : (lifecycle.window.map { NSStringFromRect($0.window.frame) } ?? "")
        FileManager.default.createFile(atPath: Supervisor.rebootMarker(dir), contents: Data(frame.utf8))
        log("guest is rebooting: the VM will be restarted")
    }
    progress.onGameName = { id, name in settings.setGameName(name, for: id) }
    progress.onFocus = { focus in
        if case .game(let appid) = focus { ShaderStore.focusedApp = appid } else { ShaderStore.focusedApp = nil }
    }
    CrashReporting.trackGameContext(progress)
    lifecycle.gameProfiles = GameProfileController(settings: settings, progress: progress, port: progressPort,
        options: options, window: { lifecycle.window?.window }, restart: { lifecycle.requestRestart() })
    progress.onProvision = { ok, reason in Provision.finished(ok: ok, reason: reason, payload: options.provisionPayload) }
    if let p = options.provisionPayload { log("provision: first boot of this disk: payload \(p) attached read-only, \(Provision.cmdlineFlag)") }
    progress.onConfig = { ok, reason in Provision.configFinished(ok: ok, reason: reason, payload: options.configPayload) }
    if let c = options.configPayload { log("config: new SteamOS password pending: \(c.path) attached read-only, \(Provision.configFlag)") }

    var inputs: VMInputs?
    if !options.headless {
        inputs = VMInputs(keyboard: InputDevices.keyboard(), tablet: InputDevices.tablet(), mouse: InputDevices.mouse())
    }

    let clockPort = try ClockPort()
    // Guest sleep needs the window (overlay, wake input): headless, the guest's sleep fails instead.
    let sleepPort = options.headless ? nil : try SleepPort()
    // The guest's gamepads follow the Mac's controllers (GamepadBridge): need the window too.
    let padPorts = options.headless || !options.gamepad ? [] : try (0..<GamepadBridge.maxPads).map { try PadPort(player: $0) }
    // Clipboard sharing follows the app's activation (ClipboardSync): window only.
    let clipboardPort = options.headless ? nil : try ClipboardPort()
    let vm = try VM(options: options, display: display, console: console, progressPort: progressPort,
                    clockPort: clockPort, sleepPort: sleepPort, padPorts: padPorts, clipboardPort: clipboardPort,
                    inputs: inputs, netSocket: Supervisor.netSocket)
    lifecycle.vm = vm
    // SteamOS drops its page cache while macOS is short of memory and no game runs.
    let previousGameEvent = progress.onGameEvent
    progress.onGameEvent = { e in previousGameEvent?(e); memoryReclaim.gameEvent(e) }
    memoryReclaim.start()
    DebugControl.memoryReclaim = memoryReclaim
    let gamepad = padPorts.isEmpty ? nil : GamepadBridge(ports: padPorts, settings: settings, typeOverride: options.padType)
    // The store commits within a second anyway; libkrun ends this process with _exit (no atexit)
    progress.onShutdown = { [weak gamepad] _ in gamepad?.guestStopping(); ShaderStore.flush() }
    let sound = SoundControl()
    if let control = vm.soundControl {
        sound.attach(control: control, settings: settings)
        if let missing = sound.missingAPILogReason { log("sound: live controls unavailable: \(missing)") }
    } else {
        if options.sound {
            sound.detach(reason: "This libkrun has no sound support (SND=1).")
        } else {
            sound.detach(reason: "Sound was off when this VM started.")
        }
    }

    for sig in [SIGINT, SIGTERM, SIGHUP] {
        onSignal(sig) { lifecycle.requestShutdown() }
    }
    // SIGUSR1: dump the guest's last frame (and, with a window, what the window shows:
    // <name>-window.png = Metal drawable, <name>-overlay.png = drawable + overlay at 2x,
    // <name>-screen.png = the window as composited on screen, Metal Performance HUD included).
    var windowController: WindowController?
    func dumpFrames(to path: String, done: (() -> Void)? = nil) {
        do {
            try display.dumpPNG(to: path)
            log("frame dumped to \(path)")
        } catch {
            log("frame dump failed: \(error)")
        }
        guard let wc = windowController else { done?(); return }
        let base = (path as NSString).deletingPathExtension
        if let screen = wc.windowServerImage() {
            do { try PNG.write(screen, to: base + "-screen.png") } catch { log("window screen dump failed: \(error)") }
        }
        wc.captureWindow { drawable, composite in
            do {
                if let drawable { try PNG.write(drawable, to: base + "-window.png") }
                if let composite { try PNG.write(composite, to: base + "-overlay.png") }
                log("window dumped to \(base)-window.png, \(base)-overlay.png, \(base)-screen.png"
                    + " (overlay \(wc.overlay.shown ? "shown" : "hidden"), pill "
                    + (wc.pill.shown ? "\"\(wc.pill.content.title)\" / \"\(wc.pill.content.detail)\" \(wc.pill.content.percentText)" : "hidden")
                    + ", title \"\(wc.window.title)\", Metal HUD \(settings.metalHUD ? "on" : "off")"
                    + ", MetalFX super resolution \(settings.superResolution ? "on" : "off"))")
            } catch {
                log("window dump failed: \(error)")
            }
            done?()
        }
    }
    onSignal(SIGUSR1) { dumpFrames(to: options.frameDumpPath) }
    // If the supervisor dies (e.g. SIGKILL), gvproxy goes with it: shut the guest down cleanly
    // instead of leaving an orphaned VM without networking.
    let supervisorWatch = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .main)
    supervisorWatch.setEventHandler { lifecycle.supervisorExited() }
    supervisorWatch.resume()

    log("booting \(options.kernel) cpus=\(options.cpus) mem=\(options.memMiB)MiB display=\(options.guestSize.0)x\(options.guestSize.1)"
        + " cmdline=\"\(options.cmdline)\"" + (Supervisor.bootNumber > 1 ? " (boot #\(Supervisor.bootNumber))" : ""))
    log("vm size: " + VMSizing.describe(cpus: options.cpus, cpusSource: options.cpusSource,
                                        memMiB: options.memMiB, memSource: options.memSource,
                                        gpuMiB: options.gpuBudgetMiB))
    PerfStats.setEnabled(options.perfStats)
    // Settings > General toggles the stats live unless --perf-stats / STEAMAC_PERF_STATS fixed them.
    let perfSubscription = settings.$perfStats.dropFirst().sink { on in
        if settingsOverrides[.perfStats] == nil { DispatchQueue.main.async { PerfStats.setEnabled(on) } }
    }

    if options.headless {
        console.start()
        vm.start()
        dispatchMain()
    }

    let app = SteamacApplication.shared as! SteamacApplication
    app.setActivationPolicy(.regular)
    // Keeps the Mac awake while the VM runs (not while it is suspended: SuspendController).
    func beginVMActivity() -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled], reason: "virtual machine running")
    }
    var activity: NSObjectProtocol? = beginVMActivity()
    app.delegate = lifecycle
    let renderer = Renderer()
    let presenter = Presenter(display: display, renderer: renderer)
    let wc = WindowController(title: windowTitle, width: options.displayWidth, height: options.displayHeight,
                              pixelScale: options.pixelScale, renderer: renderer, inputs: inputs, mouseMode: options.mouseMode)
    if let f = Supervisor.windowFrame, !f.isEmpty { wc.window.setFrame(NSRectFromString(f), display: false) }
    presenter.view = wc.view
    wc.view.guestRefreshRate = options.refreshRate
    wc.view.cursorSize = options.cursorSize
    PerfStats.instance.attach(view: wc.view)
    wc.view.metalLayer.framebufferOnly = false   // SIGUSR1 can read back the presented drawable
    windowController = wc
    presenter.onScanoutResize = { [weak wc] w, h in wc?.scanoutResized(width: w, height: h) }
    display.sink = presenter
    app.router = wc
    lifecycle.window = wc
    wc.onCloseRequest = { lifecycle.windowCloseRequested() }
    wc.onSuspendRequest = { lifecycle.menuSuspend() }
    wc.attach(progress: progress)
    func sendCursorTracking(_ tracking: Bool) {
        _ = progressPort.send("cursor-track \(tracking ? 1 : 0)")
    }
    wc.view.onCursorTrackingChange = { sendCursorTracking($0) }
    wc.view.onGuestFrameLimit = { _ = progressPort.send("fps-limit \($0)") }
    let shaderPrecache = ShaderPrecache(settings: settings) { progressPort.send($0) }
    ShaderStore.onCleared = { shaderPrecache.cleared($0) }
    progress.onCursorReady = { [weak wc] in
        shaderPrecache.agentConnected()
        wc?.view.guestCursorVisibility(false)
        sendCursorTracking(wc?.view.cursorTracking ?? false)
    }
    sendCursorTracking(wc.view.cursorTracking)
    let gpuCounters: () -> StallMonitor.Counters? = {
        var ctrl: UInt64 = 0, ring: UInt64 = 0
        let r = krun_gpu_get_activity(&ctrl, &ring)
        return r == 0 || r == -ENOTSUP ? (ctrl, ring) : nil
    }
    let stall = StallMonitor(view: wc.stallView, sample: gpuCounters)
    stall.onNotResponding = { CrashReporting.stallNotResponding($0) }
    wc.attach(stall: stall)
    // "Compiling shaders…" while the Vulkan driver compiles Metal programs (KosmicKrisp).
    let compiles = ShaderCompileMonitor(view: wc.compileView)
    wc.attach(compiles: compiles)
    shaderProgress = { [weak compiles] in compiles?.handle($0) ?? false }
    // After `ready`: "Waiting for SteamOS to draw…" when the window shows no / a black picture.
    let noPicture = NoPictureGuard { presenter.scanout.probe(sampleIfNewerThan: $0) }
    wc.attach(noPicture: noPicture)
    // Settings > General "Pause the game" in the background; no GPU-idle card while frozen.
    let gamePause = GamePause(settings: settings, progress: progress) { progressPort.send($0) }
    gamePause.onChange = { stall.paused = $0; compiles.gamePaused = $0 }
    // Game statistics (Settings > Games): one report per game run, frames counted while it has focus.
    let gameStats = GameSessionTracker(options: options, progress: progress) { [weak wc] in wc?.window }
    DebugControl.gameStats = gameStats
    gamePause.onConfirmedChange = { [weak wc] in wc?.gamePaused($0); gameStats.gamePaused($0) }
    // Settings > General "Share clipboard with SteamOS" (fx.clipboard).
    let clipboard = clipboardPort.map { ClipboardSync(port: $0, settings: settings) }
    // Settings > General "Use the Mac's keyboard layouts in Desktop Mode" (fx.progress).
    let keyboardLayouts = KeyboardLayoutSync(settings: settings) { progressPort.send($0) }
    let focusBeforeKeyboard = progress.onFocus
    progress.onFocus = { f in
        focusBeforeKeyboard?(f)
        keyboardLayouts.focused(f)
        gamepad?.setGuestFocus(f)
    }
    keyboardLayouts.start()
    let streamCapture = StreamCapture(presenter: presenter, renderer: renderer, view: wc.view)
    let streamInput = StreamInput(inputs: inputs!, gamepads: gamepad)
    let streamDisplay = StreamDisplayControl(begin: { [weak wc] width, height in
        let maxSide = VM.maxDisplaySide & ~1
        wc?.beginStreamDisplay(width: min(maxSide, max(2, width & ~1)),
                               height: min(maxSide, max(2, height & ~1)))
    }, end: { [weak wc] in wc?.endStreamDisplay() })
    let streamEnvironment = StreamEnvironment(capture: streamCapture, input: streamInput,
                                              sound: sound, display: streamDisplay)
    let streamHost = GameStreamHost(environment: streamEnvironment, hostName: StreamPairingPrompt.hostName)
    let streamPrompt = StreamPairingPrompt(host: streamHost)
    let streamStatusSubscription = streamHost.$status.sink { status in
        if case .streaming = status { gamePause.streaming = true } else { gamePause.streaming = false }
    }
    let suspender = SuspendController(vm: vm, clock: clockPort, sleepPort: sleepPort, window: wc, presenter: presenter,
                                      stall: stall, gamePause: gamePause, gpuCounters: gpuCounters)
    suspender.onShutdown = { lifecycle.requestShutdown() }
    // Suspended or asleep: the Mac may sleep.
    suspender.onPausedChange = { paused in
        noPicture.vmPaused = paused
        compiles.vmPaused = paused
        gamepad?.vmPaused(paused)
        clipboard?.vmPaused = paused
        gameStats.vmPaused = paused
        if paused {
            // Do not accept launches against a frozen guest; resume restores the opt-in listener.
            streamHost.setEnabled(false)
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
        } else if activity == nil {
            activity = beginVMActivity()
            streamHost.setEnabled(settings.streamingHost)
        }
    }
    lifecycle.suspender = suspender
    lifecycle.gameProfiles?.sessions = gameStats
    lifecycle.gameProfiles?.onLaunch = { [weak wc, weak gameStats] id, running in
        guard let wc, let gameStats, wc.noticeView.isHidden else { return }
        let detail = running ? String(localized: "This game is already running in Steam.")
                             : String(localized: "Asking Steam to start the game…")
        wc.noticeView.show(symbol: "play.fill", tint: 0x66c0f4, title: gameStats.title(of: id),
                           detail: detail, duration: 3)
    }
    let gameLaunchChannel = options.disks.first.flatMap { disk in
        GameLaunchChannel(disk: disk.path) { id in
            guard lifecycle.canPause, let profiles = lifecycle.gameProfiles else { return false }
            suspender.resume(origin: "game shortcut")
            if wc.window.isMiniaturized { wc.window.deminiaturize(nil) }
            wc.show()
            suspender.whenAwake { profiles.launch(id) }
            return true
        }
    }
    let streamSubscription = settings.$streamingHost.receive(on: DispatchQueue.main).sink { on in
        streamHost.setEnabled(on && !suspender.paused)
    }
    sleepPort?.start { line in suspender.sleepPortLine(line, allowed: lifecycle.canPause) }
    wc.onWakeRequest = { what in suspender.resume(origin: what) }
    wc.onGuestSizeRequest = { w, h in vm.resizeDisplay(width: w, height: h) }
    let settingsContext = SettingsContext(settings: settings, sound: sound, restart: { lifecycle.requestRestart() },
                                          gamepad: gamepad, vmHasSound: vm.soundControl != nil,
                                          diskPath: options.disks.first?.path, streamHost: streamHost,
                                          compactDisk: diskCompact)
    settingsContext.gameIcons = gameIcons
    gamepad?.onInputMonitoringNeeded = { needed in
        settingsContext.needsInputMonitoring = needed
    }
    settingsContext.requestInputMonitoring = {
        gamepad?.requestInputMonitoring()
    }
    let settingsWindow = SettingsWindowController(context: settingsContext)
    lifecycle.settingsContext = settingsContext
    lifecycle.settingsWindow = settingsWindow
    wc.onOpenSettings = { lifecycle.menuSettings() }
    /// `text`: a description to start from (the notice after a game closed).
    func openReport(_ origin: String, on parent: NSWindow, text: String? = nil) {
        wc.releasePointer()
        let context = ReportContext(origin: origin, options: options, runDir: Supervisor.runDir, guest: guestLogs,
                                    captureScreenshot: { done in wc.captureWindow { drawable, _ in done(drawable) } },
                                    controllerDiagnostics: { gamepad?.diagnosticLines().joined(separator: "\n") ?? "No gamepad bridge" })
        MainActor.assumeIsolated {
            let model = ReportSheet.present(on: parent, context: context)
            if let text, model.text.isEmpty { model.text = text }
        }
    }
    lifecycle.report = { openReport("menu", on: wc.window) }
    settingsContext.reportProblem = { openReport("settings", on: settingsWindow.window) }
    wc.stallView.onReport = { openReport("stall", on: wc.window) }
    // From the Mac a game that crashed and one that was quit look the same (its process and GPU
    // contexts go away; LineScanner.isTeardown), so nothing is reported by itself: after a game
    // the player saw closes after a short session or under memory pressure
    // (GameSessionTracker.offersReportAfterExit), a notice offers Report… with this session's logs.
    gameStats.onGameEnd = { id, title, report, how in
        settings.recommendations.gameEnded(id, settings: settings)
        wc.noticeView.hideGameEngine(appid: id)
        guard how == .exit, report.launched,
              GameSessionTracker.offersReportAfterExit(playS: report.playS,
                                                       hostPressure: CrashReporting.HostMemory.current().pressure)
        else { return }
        let minutes = max(1, (report.playS + 30) / 60)
        wc.noticeView.show(symbol: "questionmark.circle.fill", tint: 0x66c0f4,
                           title: String(localized: "\(title) closed"),
                           detail: String(localized: "Did it close by itself? Report it with the logs of this session."),
                           link: String(localized: "Report…"), duration: 12) {
            openReport("game", on: wc.window,
                       text: String(localized: "\(title) (Steam app \(String(id))) closed by itself after \(minutes) min of play."))
        }
    }
    // A game starting while macOS is under memory pressure: the VM's RAM gets compressed and
    // swapped, and games stutter or close (a 24 GB Mac with 28 GB of swap in use, STEAMAC report).
    gameStats.onGameStart = { [weak gameStats] id in
        settings.recommendations.gameStarted(id, settings: settings, store: .shared)
        let memory = CrashReporting.HostMemory.current()
        guard let gameStats, memory.pressure == "warning" || memory.pressure == "critical" else { return }
        log("memory: \(id) started under host memory pressure (\(memory.summary))")
        wc.noticeView.show(symbol: "memorychip.fill", tint: 0xf0a030,
                           title: String(localized: "Your Mac is low on memory"),
                           detail: String(localized: "\(gameStats.title(of: id)) may stutter or close. Quit other apps to free memory."),
                           duration: 10)
    }
    // `game-gfx` is what the running game chose; the Vulkan driver is fixed for this VM boot.
    let bootedDriver = options.vulkanDriver
    gameStats.onGameGraphics = { id, title, path in
        guard progress.state.phase == .running, !wc.overlay.shown, !wc.pill.shown else { return }
        wc.noticeView.showGameEngine(appid: id, title: title, path: path, driver: bootedDriver)
    }
    progress.onHomeFull = {
        guard !options.headless, let disk = settingsContext.diskPath else { return }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "The SteamOS disk is full")
        alert.informativeText = String(localized: "Steam cannot start without free space. Grow the disk to make room; your games and saves stay.")
        alert.addButton(withTitle: String(localized: "Grow Disk…"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        alert.beginSheetModal(for: wc.window) { response in
            guard response == .alertFirstButtonReturn else { return }
            alert.window.orderOut(nil)
            settingsContext.growDisk(disk)
        }
    }
    // The Mac's disk filling up: SteamOS then gets write errors (HostDiskSpace).
    let hostDisk = options.disks.first { !$0.readOnly }.map { disk in
        HostDiskSpace(diskPath: disk.path) { level, free in
            // While SteamOS starts only a full disk matters: it may be why Steam never appears.
            let booting = progress.state.phase == .boot
            guard !wc.overlay.shown || (booting && level == .full) else { return false }
            let left = String(format: "%.1f", Double(free) / 1e9)
            wc.noticeView.show(symbol: "externaldrive.fill.badge.exclamationmark", tint: 0xf0a030,
                               title: level == .full ? String(localized: "Your Mac's disk is almost full")
                                   : String(localized: "Your Mac is running out of disk space"),
                               detail: booting ? String(localized: "\(left) GB left. SteamOS may not start. Free up space on the Mac, then restart SteamOS.")
                                   : String(localized: "\(left) GB left. When it is full, SteamOS cannot save games. Free up space on the Mac."),
                               duration: level == .full ? 60 : 20)
            return true
        }
    }
    hostDisk?.start()
    MainActor.assumeIsolated { ReportControl.open = { openReport("control", on: wc.window) } }
    MainMenu.install(target: lifecycle, settings: #selector(Lifecycle.menuSettings), report: #selector(Lifecycle.menuReport),
                     checkForUpdates: #selector(Lifecycle.menuCheckForUpdates),
                     restart: #selector(Lifecycle.menuRestart), suspend: #selector(Lifecycle.menuSuspend),
                     shutdown: #selector(Lifecycle.menuShutdown), forceQuit: #selector(Lifecycle.menuForceQuit),
                     fullscreen: #selector(Lifecycle.menuFullscreen), grab: #selector(Lifecycle.menuGrab),
                     overlay: #selector(Lifecycle.menuOverlay), metalHUD: #selector(Lifecycle.menuMetalHUD))
    wc.installMouseMenu()
    log("input: mouse \(options.mouseMode.rawValue), \(settings.mouseSummary)")
    // Nothing reaches a paused VM; while SteamOS sleeps (window up) a button press wakes it.
    gamepad?.intercept = { pressed in
        guard suspender.paused else { return false }
        if pressed && suspender.asleep && !suspender.suspended { suspender.resume(origin: "controller button") }
        return true
    }
    wc.show()
    // Not active after all (launched in the background): start muted / paused; the activation
    // notifications take over from here.
    DispatchQueue.main.async {
        sound.setAppActive(NSApp.isActive)
        gamePause.setAppActive(NSApp.isActive)
        clipboard?.setAppActive(NSApp.isActive)
    }
    if shrinkBoot || settings.showOverlay { wc.overlay.show() }
    if options.fullscreen && !wc.window.styleMask.contains(.fullScreen) { wc.window.toggleFullScreen(nil) }
    gamepad?.start()
    // New-version check (first boot of this launch; Settings > General), after the window is up.
    if !shrinkBoot {
        UpdateChecker.shared.start(vmWindow: { [weak wc] in wc?.window }, shutdownForUpdate: { lifecycle.shutdownForUpdate() })
    }
    if let d = options.inputSelftestDelay { InputSelfTest.schedule(after: d, window: wc, gamepad: gamepad) }
    if let d = options.resizeSelftestDelay {
        ResizeSelfTest.start(after: d, window: wc, display: display, progress: progress,
                             base: (options.frameDumpPath as NSString).deletingPathExtension, dump: dumpFrames)
    }
    if let path = options.controlFifo {
        DebugControl.start(path: path, window: wc, progress: progress, settingsWindow: settingsWindow, gamepad: gamepad) { dumpFrames(to: $0) }
    }
    console.start()
    vm.start()
    let mainWatchdog = MainThreadWatchdog()
    mainWatchdog.start()
    withExtendedLifetime((presenter, gamepad, progressPort, keyboardLayouts, supervisorWatch, perfSubscription, gamePause, suspender, clipboard,
                          gameStats, gameLaunchChannel, hostDisk, streamCapture, streamInput, streamHost, streamPrompt, streamSubscription, streamStatusSubscription)) {
        app.run()
    }
} catch let error as DiskLock.InUse {
    log("error: \(error)")
    MainActor.assumeIsolated { AppBundle.diskInUse(error, game: Supervisor.profileLaunchAppID) }
    exit(CrashReporting.startupRejectedStatus)
} catch let error as DiskLock.AccessDenied {
    log("error: \(error)")
    MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS could not start", error.localizedDescription) }
    exit(CrashReporting.startupRejectedStatus)
} catch let error as DiskLock.Unavailable {
    log("error: \(error)")
    MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS could not start", error.localizedDescription) }
    exit(CrashReporting.startupRejectedStatus)
} catch let error as Gvproxy.NoSpace {
    log("error: \(error)")
    MainActor.assumeIsolated { AppBundle.alertIfLaunchedFromFinder("SteamOS could not start", error.localizedDescription) }
    exit(CrashReporting.startupRejectedStatus)
} catch {
    fatal("\(error)")
}
