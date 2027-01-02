import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
import UniformTypeIdentifiers

/// What the Settings window needs from the running VM process (all optional: --selftest-settings
/// and the first-run sheet have no VM).
final class SettingsContext: ObservableObject {
    let settings: LauncherSettings
    /// Live audio controls; nil without a VM.
    let sound: SoundControl?
    /// Moonlight host; nil outside the windowed VM process.
    let streamHost: GameStreamHost?
    /// Graceful guest power-off + relaunch with the new settings; nil without a VM.
    var restart: (() -> Void)?
    weak var gamepad: GamepadBridge?
    var vmHasSound: Bool
    /// The running VM's main disk (nil without a VM).
    let diskPath: String?
    /// Reclaim sparse steamos.img space via guest fstrim (nil without a running VM).
    let compactDisk: DiskCompact?
    /// Opens Report a Problem over the Settings window (nil without a VM; set after the window exists).
    @Published var reportProblem: (() -> Void)?
    @Published var restartRequested = false
    @Published var enginePage: EngineChoice?
    @Published var expandedGame: Int?
    @Published var gameSearch = ""
    @Published var showGameSharing = false
    @Published var showGameAdvanced = false
    @Published var tab: SettingsWindowController.Tab = .games
    @Published var searchTarget: SettingsGroup?
    var showGames: ((Int?) -> Void)?
    var gameIcons: GameIcons?
    /// HID could not open a Steam Controller / composite device: Settings > Controller shows a warning.
    @Published var needsInputMonitoring = false
    var showsInputMonitoringWarning: Bool {
        needsInputMonitoring && settings.virtualPad && (settings.padType == .auto || settings.padType == .steamController)
    }
    /// Asks macOS for Input Monitoring again (and the HID layer starts polling for a grant).
    var requestInputMonitoring: (() -> Void)?

    init(settings: LauncherSettings, sound: SoundControl?, restart: (() -> Void)?, gamepad: GamepadBridge?, vmHasSound: Bool,
         diskPath: String? = nil, streamHost: GameStreamHost? = nil, compactDisk: DiskCompact? = nil) {
        self.settings = settings
        self.sound = sound
        self.streamHost = streamHost
        self.restart = restart
        self.gamepad = gamepad
        self.vmHasSound = vmHasSound
        self.diskPath = diskPath
        self.compactDisk = compactDisk
    }
}

/// Compaction runs while SteamOS is alive. Never enter an AppKit modal loop here: progress
/// heartbeats and StallMonitor polling both arrive on the main dispatch queue (STEAMAC-8).
final class DiskCompactAlert: NSObject {
    private static var standalone: [DiskCompactAlert] = []
    private let alert: NSAlert
    private let completion: (NSApplication.ModalResponse) -> Void

    private init(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        self.alert = alert
        self.completion = completion
    }

    static func present(_ alert: NSAlert, for parent: NSWindow?,
                        completion: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        let presenter = DiskCompactAlert(alert, completion: completion)
        if let parent, parent.isVisible {
            alert.beginSheetModal(for: parent) { response in
                presenter.alert.window.orderOut(nil)
                presenter.completion(response)
            }
        } else {
            // Match SuspendController's non-modal quit prompt when Settings was closed while
            // fstrim was running. Retain the presenter until its button dismisses the window.
            standalone.append(presenter)
            for button in alert.buttons {
                button.target = presenter
                button.action = #selector(buttonClicked)
            }
            alert.layout()
            (alert.window as? NSPanel)?.hidesOnDeactivate = false
            alert.window.center()
            alert.window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard let index = alert.buttons.firstIndex(of: sender) else { return }
        alert.window.orderOut(nil)
        Self.standalone.removeAll { $0 === self }
        completion(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    static func result(_ result: Result<DiskCompact.Outcome, OptionError>) -> NSAlert {
        let done = NSAlert()
        done.addButton(withTitle: String(localized: "OK"))
        switch result {
        case .success(let o):
            done.messageText = String(localized: "Disk space reclaimed")
            let reclaimed = o.reclaimed
            if reclaimed > 1 << 20 {
                done.informativeText = String(localized: "Allocated size went from \(DiskCompact.gb(o.beforeAllocated)) to \(DiskCompact.gb(o.afterAllocated)) (about \(DiskCompact.gb(UInt64(reclaimed))) less). APFS clones and snapshots may retain this space on the Mac.")
            } else {
                done.informativeText = String(localized: "SteamOS trimmed free blocks. Allocated size is still about \(DiskCompact.gb(o.afterAllocated)); little or nothing changed this time. The image may already be compact.")
            }
        case .failure(let error):
            done.messageText = String(localized: "Could not reclaim disk space")
            done.informativeText = error.localizedDescription
        }
        return done
    }
}

/// App menu "FX Steam Launcher → Settings…" (Cmd+,). The tab names also drive the control FIFO.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Tab: Int, CaseIterable {
        case games, display, graphics, shaders, mouse, controller, sound, advanced, streaming, general, help

        var name: String {
            switch self {
            case .general: return "general"
            case .display: return "display"
            case .graphics: return "graphics"
            case .mouse: return "mouse"
            case .controller: return "controller"
            case .sound: return "sound"
            case .streaming: return "streaming"
            case .games: return "games"
            case .shaders: return "shaders"
            case .advanced: return "advanced"
            case .help: return "help"
            }
        }

        var title: String {
            switch self {
            case .general: return String(localized: "Launcher")
            case .display: return String(localized: "Display")
            case .graphics: return "3D"
            case .mouse: return String(localized: "Mouse")
            case .controller: return String(localized: "Controller")
            case .sound: return String(localized: "Sound")
            case .streaming: return String(localized: "Network and Streaming")
            case .games: return String(localized: "My Games")
            case .shaders: return String(localized: "Shaders", comment: "Settings tab: shader compilation and cache")
            case .advanced: return "SteamOS"
            case .help: return String(localized: "Help and Diagnostics")
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .display: return "display"
            case .graphics: return "cube.transparent"
            case .mouse: return "computermouse"
            case .controller: return "gamecontroller"
            case .sound: return "speaker.wave.2"
            case .streaming: return "antenna.radiowaves.left.and.right"
            case .games: return "square.grid.2x2"
            case .shaders: return "square.stack.3d.up"
            case .advanced: return "externaldrive"
            case .help: return "questionmark.circle"
            }
        }
    }

    let window: NSWindow
    let context: SettingsContext

    init(context: SettingsContext) {
        self.context = context
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 650),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: true)
        window.title = String(localized: "Settings")
        window.acceptsMouseMovedEvents = true
        window.contentMinSize = NSSize(width: 940, height: 480)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FXSettingsSidebar")
        super.init()
        window.delegate = self
        context.showGames = { [weak context] appid in
            context?.expandedGame = appid
            context?.tab = .games
        }
    }

    func show(tab: Tab? = nil) {
        if let tab { context.tab = tab }
        if !window.isVisible {
            // Don't observe game sessions or poll shader storage while Settings is closed.
            let host = NSHostingView(rootView: SettingsNavigation()
                .environmentObject(context).environmentObject(context.settings))
            host.sizingOptions = []
            window.contentView = host
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        window.contentView = nil
    }

    /// The window as drawn (title bar + content) at the screen's backing scale, for
    /// --selftest-settings and the control FIFO.
    func snapshot() -> NSBitmapImageRep? { SettingsWindowController.snapshot(window) }

    static func snapshot(_ window: NSWindow) -> NSBitmapImageRep? {
        guard let frameView = window.contentView?.superview else { return nil }
        frameView.layoutSubtreeIfNeeded()
        let scale = window.backingScaleFactor
        let size = frameView.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        return rep
    }
}

// MARK: - shared bits

struct SettingsTabRoot: View {
    let tab: SettingsWindowController.Tab

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .general: GeneralTab()
                case .display: DisplayTab()
                case .graphics: GraphicsTab()
                case .mouse: MouseTab()
                case .controller: ControllerTab()
                case .sound: SoundTab()
                case .streaming: NetworkTab()
                case .games: GamesTab()
                case .shaders: ShadersTab()
                case .advanced: SteamOSSettings()
                case .help: DiagnosticsTab()
                }
            }
            .formStyle(.grouped)
            RestartBar()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Show timing only for deferred changes; keep safety notes and overrides visible.
private struct Label2: View {
    let title: LocalizedStringResource
    let systemImage: String
    var detail: String? = nil
    var key: LauncherSettings.Key? = nil
    /// Unfinished feature: an "Experimental" badge next to the title.
    var experimental = false
    var important = false
    @EnvironmentObject var settings: LauncherSettings
    @State private var showInfo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                SettingsGlyph(name: systemImage)
                Text(title)
                if experimental { ExperimentalBadge() }
                if key?.nextStart == true {
                    Image(systemName: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
                        .help("applies on next start").accessibilityLabel("applies on next start")
                }
                if let detail, !important && !experimental {
                    Button { showInfo.toggle() } label: {
                        Label("Help", systemImage: "info.circle")
                    }
                    .buttonStyle(.borderless).labelStyle(.iconOnly)
                    .help(detail)
                    .popover(isPresented: $showInfo) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(title).font(.headline)
                            Text(verbatim: detail).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        .padding().frame(width: 340, alignment: .leading)
                    }
                }
            }
            if let detail, important || experimental {
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let key, let flag = settings.overrides[key] {
                Text("overridden by command line (\(flag))").font(.caption).foregroundStyle(.red)
            }
        }
    }
}

/// Marks a setting whose feature is not finished (may not work, may stop the VM).
private struct ExperimentalBadge: View {
    var body: some View {
        Text("Experimental", comment: "Badge next to a setting whose feature is not finished")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.7)))
    }
}

private struct NetworkTab: View {
    @EnvironmentObject var context: SettingsContext
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.network) {
                    Label2(title: "Network", systemImage: "network", detail: String(localized: "Turning off the network also disables SSH and Steam Remote Play."),
                           key: .network)
                }
                Toggle(isOn: $settings.lanRemotePlay) {
                    Label2(title: "LAN Remote Play", systemImage: "play.tv",
                           detail: String(localized: "Let Steam Link discover this VM on the same subnet. Opens UDP 27031–27036 and TCP 27036–27037 on the Mac. Allow Local Network access; quit Mac Steam if it uses these ports."),
                           key: .lanRemotePlay, important: settings.lanRemotePlay)
                }
                .disabled(!settings.network)
            }
            if let host = context.streamHost {
                StreamingHostForm(host: host)
            } else {
                Section("Moonlight") {
                    Text("Start SteamOS in a window to stream games from this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            PortForwardingSettings()
            SSHSettings()
        }
    }
}

private struct StreamingHostForm: View {
    @ObservedObject var host: GameStreamHost
    @EnvironmentObject var settings: LauncherSettings
    @State private var revokeClient: StreamClient?

    private var status: String {
        switch host.status {
        case .off: return String(localized: "Off")
        case .listening: return String(localized: "Listening as \(StreamPairingPrompt.hostName)")
        case .failed(let reason): return String(localized: "Failed: \(reason)")
        case .streaming(let session):
            let codec = session.codec == .h264 ? "H.264" : "HEVC"
            return String(localized: "Streaming to \(session.clientName) at \(session.width)×\(session.height)@\(session.fps) \(codec)")
        }
    }

    var body: some View {
        Group {
            Section("Moonlight") {
                Toggle(isOn: $settings.streamingHost) {
                    Label2(title: "Enable Moonlight streaming", systemImage: "moon.stars",
                           detail: String(localized: "Stream SteamOS and its games directly from this Mac. Off by default; only enabled hosts listen on the network."),
                           key: .streamingHost, important: settings.streamingHost)
                }
                LabeledContent("Status") { Text(verbatim: status).textSelection(.enabled) }
                if case .streaming = host.status {
                    Button("End stream") { host.endSession() }
                }
                if settings.streamingHost {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Pair a device").font(.headline)
                        Text("Open Moonlight on your device and select this Mac. Enter the four-digit PIN Moonlight shows in the pairing window on this Mac, then choose SteamOS.")
                        Text("Allow Local Network access when macOS asks. Streaming stops while SteamOS is suspended or asleep and can be started again after it resumes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if settings.streamingHost || !host.clients.isEmpty { clients }
            }
        }
        .confirmationDialog("Revoke this client's access?", isPresented: Binding(
            get: { revokeClient != nil }, set: { if !$0 { revokeClient = nil } }
        ), titleVisibility: .visible) {
            Button("Revoke", role: .destructive) {
                if let client = revokeClient { host.revoke(fingerprint: client.fingerprint) }
                revokeClient = nil
            }
            Button("Cancel", role: .cancel) { revokeClient = nil }
        } message: {
            Text("The device must pair again to connect. Its current stream will end.")
        }
    }

    private var clients: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Paired Moonlight clients", systemImage: "desktopcomputer").font(.headline)
            if host.clients.isEmpty {
                Text("No paired clients").foregroundStyle(.secondary)
            }
            ForEach(host.clients) { client in
                if client.id != host.clients.first?.id { Divider() }
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: client.name)
                        Text("Paired \(client.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Revoke", role: .destructive) { revokeClient = client }
                }
            }
        }
    }
}

/// Kept with the Settings views so the launcher's string extraction includes the pairing UI.
struct StreamPairingView: View {
    let request: StreamPairingRequest
    @State private var pin = ""
    @FocusState private var pinFocused: Bool

    private var validPIN: Bool { pin.utf8.count == 4 && pin.utf8.allSatisfy { (48...57).contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair Moonlight").font(.headline)
            Text("Enter the four-digit PIN shown by Moonlight on \(request.clientName).")
            TextField("PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                .focused($pinFocused)
                .onChange(of: pin) { _, value in
                    pin = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                }
                .onSubmit { if validPIN { request.submit(pin: pin) } }
            HStack {
                Spacer()
                Button("Cancel") { request.cancel() }.keyboardShortcut(.cancelAction)
                Button("Pair") { request.submit(pin: pin) }
                    .keyboardShortcut(.defaultAction).disabled(!validPIN)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { pinFocused = true }
    }
}

private struct RestartBar: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        if settings.restartPending || context.restartRequested {
            HStack(spacing: 10) {
                Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.secondary).font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: context.restartRequested ? String(localized: "Restarting the VM…") : String(localized: "Some changes apply on the next start."))
                        .font(.callout.weight(.medium))
                    Text(verbatim: context.restart == nil ? String(localized: "No VM is running in this window.")
                         : String(localized: "SteamOS shuts down cleanly and boots again with the new settings."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Restart VM to apply") {
                    context.restartRequested = true
                    context.restart?()
                }
                .disabled(context.restart == nil || context.restartRequested)
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

private func intBinding(_ b: Binding<Int>, _ range: ClosedRange<Int>) -> Binding<Int> {
    Binding(get: { b.wrappedValue }, set: { b.wrappedValue = min(range.upperBound, max(range.lowerBound, $0)) })
}

// MARK: - General

private struct GeneralTab: View {
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        Form {
            Section {
                Picker(selection: $settings.closeAction) {
                    Text("Shut down SteamOS").tag(LauncherSettings.CloseAction.shutDown)
                    Text("Suspend (keep running in the background)").tag(LauncherSettings.CloseAction.suspend)
                } label: {
                    Label2(title: "When closing the window", systemImage: "xmark.rectangle",
                           detail: String(localized: "Suspend keeps SteamOS in memory. Quitting the launcher or restarting your Mac shuts SteamOS down."),
                           key: .closeAction, important: settings.closeAction == .suspend)
                }
            }
            Section {
                Toggle(isOn: $settings.muteInBackground) {
                    Label2(title: "Mute sound", systemImage: "speaker.slash", detail: String(localized: "Short fade; the volume comes back when you switch back."))
                }
                Toggle(isOn: $settings.pauseInBackground) {
                    Label2(title: "Pause the game", systemImage: "pause.circle",
                           detail: String(localized: "Freezes the focused game (Steam, downloads and updates keep running). Online games may disconnect while paused."),
                           key: .pauseInBackground, important: settings.pauseInBackground)
                }
            } header: {
                Text("When FX Steam Launcher is in the background")
            }
            Section {
                Toggle(isOn: $settings.checkForUpdates) {
                    Label2(title: "Check for updates at startup", systemImage: "arrow.triangle.2.circlepath",
                           detail: (UpdateChecker.shared.inAppFeedHost.map {
                                       String(localized: "Asks \($0) for the newest version, at most every 6 hours; only the app version is sent. Updates download and install in the app.")
                                   } ?? String(localized: "Asks GitHub (api.github.com) for the newest release, at most every 6 hours; only the app version is sent."))
                               + " " + (CrashReporting.buildKind == .development
                                   ? String(localized: "This development build never checks at startup; FX Steam Launcher > Check for Updates… does.")
                                   : String(localized: "FX Steam Launcher > Check for Updates… checks at any time.")))
                }
            }
            Section {
                Toggle(isOn: $settings.followMacTime) {
                    Label2(title: "Use the Mac's time zone and clock format", systemImage: "clock",
                           detail: String(localized: "SteamOS gets the Mac's time zone and 12/24-hour format at every start, until you change each in SteamOS or Steam."),
                           key: .followMacTime)
                }
                Toggle(isOn: $settings.followMacKeyboard) {
                    Label2(title: "Use the Mac's keyboard layouts in Desktop Mode", systemImage: "keyboard",
                           detail: String(localized: "Desktop Mode follows the Mac's keyboard layouts (Fn/Globe, Control-Space) until you change the layouts in SteamOS. The first sync replaces existing layouts; later user edits win."),
                           key: .followMacKeyboard, important: settings.followMacKeyboard)
                }
                Toggle(isOn: $settings.shareClipboard) {
                    Label2(title: "Share clipboard with SteamOS", systemImage: "clipboard",
                           detail: String(localized: "Text and images copied on the Mac can be pasted in SteamOS (Ctrl+V) and the other way round; up to 1 MB of text and 16 MB images. Desktop Mode included."))
                }
                if settings.shareClipboard {
                    Toggle(isOn: $settings.shareConcealedClipboard) {
                        Label2(title: "Include concealed (password manager) items", systemImage: "key",
                               detail: String(localized: "Passwords that apps like 1Password, Bitwarden or KeePassXC mark as concealed or transient stay on the Mac unless this is on."),
                               important: true)
                    }
                }
            } header: {
                Text("Mac integration")
            }.id(SettingsGroup.integration)
            Section {
                Toggle(isOn: $settings.showOverlay) {
                    Label2(title: "Show boot and shutdown overlay", systemImage: "power",
                           detail: String(localized: "Full-window FX progress while SteamOS starts, restarts and shuts down. Off, or after a click: a small progress pill."))
                }
                Toggle(isOn: $settings.showStallIndicator) {
                    Label2(title: "Show indicator when the GPU goes idle", systemImage: "gauge.with.dots.needle.0percent",
                           detail: String(localized: "\"Still working\" card over the picture after 2 s without GPU work from SteamOS (loading, shader compiles)."))
                }
            } header: {
                Text("Indicators")
            }.id(SettingsGroup.indicators)
        }
    }
}

private struct DiagnosticsTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("FX Steam Launcher").font(.headline)
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        Text(verbatim: version).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Report a Problem…", systemImage: "bubble.left.and.exclamationmark.bubble.right") {
                        context.reportProblem?()
                    }.disabled(context.reportProblem == nil)
                }
                Text("Describe what went wrong and send it with the logs you choose to the developers (works with crash reports off, too).")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                CrashReportsToggle(settings: settings)
                Toggle(isOn: Binding(get: { settings.metalHUD }, set: { on in
                    guard !on || settings.metalHUD || MetalHUD.confirmEnable() else { return }
                    settings.metalHUD = on
                })) {
                    Label2(title: "Metal Performance HUD", systemImage: "speedometer",
                           detail: String(localized: "Apple's frame-rate overlay in the top-right corner of the window: FPS, frame interval, GPU time, memory (Ctrl+Cmd+P, View menu).")
                               + " " + MetalHUD.restartNote + " " + MetalHUD.crashWarning,
                           key: .metalHUD, important: settings.metalHUD)
                }
                Toggle(isOn: $settings.perfStats) {
                    Label2(title: "Log frame-pacing statistics", systemImage: "chart.xyaxis.line",
                           detail: String(localized: "Every 5 s: guest flush and on-screen frame intervals, latency, dropped frames."),
                           key: .perfStats)
                }
                if AppBundle.resources != nil {
                    Text("Log: \((AppBundle.logPath as NSString).abbreviatingWithTildeInPath)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text("Diagnostics")
            }.id(SettingsGroup.diagnostics)
        }
    }
}

// MARK: - Display

struct FrameGenerationToggle: View {
    @EnvironmentObject var settings: LauncherSettings
    @ObservedObject private var monitor = FrameGenerationMonitor.shared
    static let detail = Renderer.frameGenerationSupported
        ? String(localized: "MetalFX inserts one frame between game frames on all engines. On screens of 100 Hz and more the game is held to half the refresh rate; on slower ones it must stay below that itself. Adds input lag. Override this in each game’s settings.")
        : String(localized: "MetalFX frame generation requires macOS 26 or later and a supported GPU.")

    var body: some View {
        Toggle(isOn: $settings.frameGeneration) {
            Label2(title: "Frame generation", systemImage: "film.stack",
                   detail: Self.detail,
                   key: .frameGeneration, important: !Renderer.frameGenerationSupported)
        }
        .disabled(!Renderer.frameGenerationSupported && !settings.frameGeneration)
        if let text = monitor.text {
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct DisplayTab: View {
    @EnvironmentObject var settings: LauncherSettings
    static let refreshRates = [30, 48, 50, 60, 72, 75, 90, 100, 120, 144]
    /// Largest window that fits the screen the VM window opens on (when the tab appears).
    @State private var fit = LauncherSettings.fitToScreenSize()

    /// Choosing a preset writes its W/H; "Fit to screen" writes the current fit (re-evaluated at
    /// each start); "Custom…" keeps W/H and shows the fields.
    private var preset: Binding<String> {
        Binding(get: { settings.windowSizePreset }, set: { id in
            if id == LauncherSettings.fitPreset {
                (settings.windowWidth, settings.windowHeight) = fit
            } else if let p = LauncherSettings.sizePresets.first(where: { $0.id == id }) {
                (settings.windowWidth, settings.windowHeight) = (p.width, p.height)
            }
            settings.windowSizePreset = id
        })
    }

    /// Pixel sizes are interpolated as text: an Int would be grouped like a quantity ("1 920").
    private func presetTitle(_ p: LauncherSettings.SizePreset) -> String {
        p.width > fit.0 || p.height > fit.1
            ? String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label)) — larger than this screen")
            : String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label))")
    }

    var body: some View {
        Form {
            Section("Window") {
                Picker(selection: preset) {
                    ForEach(LauncherSettings.sizePresets) { Text(verbatim: presetTitle($0)).tag($0.id) }
                    Divider()
                    Text("Fit to screen (\(String(fit.0)) × \(String(fit.1)))").tag(LauncherSettings.fitPreset)
                    Text("Custom…").tag(LauncherSettings.customPreset)
                } label: {
                    Label2(title: "Default window size", systemImage: "macwindow",
                           detail: String(localized: "Guest pixels = window points (twice per side with Retina resolution); at least 800 × 500."),
                           key: .windowSizePreset)
                }
                if settings.windowSizePreset == LauncherSettings.customPreset {
                    HStack {
                        Text("Custom size")
                        Spacer()
                        TextField("W", value: intBinding($settings.windowWidth, 800...8192), format: .number.grouping(.never))
                            .frame(width: 64).multilineTextAlignment(.trailing)
                        Text(verbatim: "×")
                        TextField("H", value: intBinding($settings.windowHeight, 500...8192), format: .number.grouping(.never))
                            .frame(width: 64).multilineTextAlignment(.trailing)
                        Text("pt")
                    }
                }
                Toggle(isOn: $settings.openFullscreen) {
                    Label2(title: "Open in full screen", systemImage: "arrow.up.left.and.arrow.down.right", key: .openFullscreen)
                }
                Toggle(isOn: $settings.followWindowSize) {
                    Label2(title: "Guest display follows the window size", systemImage: "arrow.left.and.right.square",
                           detail: String(localized: "Off: the guest keeps its resolution and the picture is scaled to the window."))
                }
                Picker(selection: $settings.refreshRate) {
                    ForEach(DisplayTab.refreshRates, id: \.self) { Text("\($0) Hz").tag($0) }
                    if !DisplayTab.refreshRates.contains(settings.refreshRate) {
                        Text("\(settings.refreshRate) Hz").tag(settings.refreshRate)
                    }
                } label: {
                    Label2(title: "Refresh rate", systemImage: "waveform.path", key: .refreshRate)
                }
            }
            Section {
                Toggle(isOn: $settings.superResolution) {
                    Label2(title: "MetalFX super resolution", systemImage: "sparkles",
                           detail: !Renderer.superResolutionSupported ? String(localized: "Not supported on this Mac's GPU.")
                               : String(localized: "Apple's MetalFX upscaler sharpens the guest picture when the window has more pixels than the guest (2× on Retina screens, scaled or fullscreen windows) instead of plain scaling.")
                                   + (settings.retinaResolution ? " " + String(localized: "Little to upscale while Retina resolution is on.") : ""),
                           key: .superResolution, important: !Renderer.superResolutionSupported)
                }
                .disabled(!Renderer.superResolutionSupported && !settings.superResolution)
                FrameGenerationToggle()
            }
            Section {
                Toggle(isOn: $settings.retinaResolution) {
                    Label2(title: "Retina resolution", systemImage: "display",
                           detail: settings.retinaResolution
                               ? String(localized: "The guest gets the screen's full pixel density (2 × 2 pixels per point on Retina screens), with the UI scaled to the same size: sharp text, but games draw 4× the pixels. Recommended instead: leave this off and turn on MetalFX super resolution, which upscales the guest 2× to the Retina screen at a fraction of the cost.")
                               : String(localized: "Off: one guest pixel per point, scaled up to Retina screens (MetalFX super resolution can sharpen it). On: the guest renders at the screen's full pixel density."),
                           key: .retinaResolution)
                }
                Picker(selection: $settings.dpiSource) {
                    Text("Auto (from the screen)").tag(LauncherSettings.DPISource.auto)
                    Text("Fixed DPI").tag(LauncherSettings.DPISource.dpi)
                    Text("Fixed size (mm)").tag(LauncherSettings.DPISource.mm)
                } label: {
                    Label2(title: "Interface scale", systemImage: "textformat.size",
                           detail: String(localized: "Sets the guest's UI scale. Auto = the window's real size on this Mac's screen."),
                           key: .dpiSource)
                }
                if settings.dpiSource == .dpi {
                    Stepper(value: intBinding($settings.fixedDPI, 50...600), in: 50...600, step: 5) {
                        Text("DPI: \(settings.fixedDPI)")
                    }
                }
                if settings.dpiSource == .mm {
                    HStack {
                        Text("Size at the default window size")
                        Spacer()
                        TextField("W", value: intBinding($settings.fixedWidthMM, 10...5000), format: .number.grouping(.never))
                            .frame(width: 60).multilineTextAlignment(.trailing)
                        Text(verbatim: "×")
                        TextField("H", value: intBinding($settings.fixedHeightMM, 10...5000), format: .number.grouping(.never))
                            .frame(width: 60).multilineTextAlignment(.trailing)
                        Text("mm")
                    }
                }
                Toggle(isOn: $settings.fullscreenBehindNotch) {
                    Label2(title: "Use the area behind the notch in full screen", systemImage: "laptopcomputer",
                           detail: String(localized: "On the built-in display of MacBooks with a notch, the notch hides part of the full-screen picture and the picture covers the menu bar while the VM window has focus. Press Ctrl+Cmd+F to leave full screen. Changes take effect the next time you enter full screen."))
                }
            } header: {
                Text("Scale and Retina")
            }.id(SettingsGroup.screen)
        }
    }
}

// MARK: - Mouse

private struct MouseTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.autoCaptureGames) {
                    Label2(title: "Capture the mouse in games", systemImage: "computermouse",
                           detail: String(localized: "While a game has focus, a click captures the pointer (relative motion for mouse-look)."),
                           key: .autoCaptureGames)
                }
                LabeledContent {
                    Text("Ctrl+Option  (Ctrl+Cmd+G toggles)").foregroundStyle(.secondary)
                } label: {
                    Label { Text("Release the mouse") } icon: { SettingsGlyph(name: "keyboard") }
                }
                Picker(selection: $settings.cursorSize) {
                    ForEach(LauncherSettings.CursorSize.allCases, id: \.self) { size in
                        Text(verbatim: size.title).tag(size)
                    }
                } label: {
                    Label2(title: "SteamOS cursor size", systemImage: "cursorarrow", key: .cursorSize)
                }
            }
            Section("Per game") {
                Button("Adjust mouse capture by game…") { context.showGames?(nil) }
            }
        }
    }
}

// MARK: - Controller

/// Observe player changes as well as macOS connections: HID and Moonlight don't publish GCControllers.
final class ControllerMonitor: ObservableObject {
    @Published private(set) var controllers: [GCController] = []
    private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect, .gamepadPlayersChanged] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        }
        GCController.shouldMonitorBackgroundEvents = true
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        reload()
    }

    deinit { for observer in observers { NotificationCenter.default.removeObserver(observer) } }

    private func reload() { controllers = GamepadBridge.connected }
}

private struct ControllerTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var monitor = ControllerMonitor()

    private func player(_ route: GamepadBridge.Route, bridge: GamepadBridge, pads: [GCController]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Player \(route.id)", systemImage: route.guest == nil ? "gamecontroller" : "gamecontroller.fill")
                    .font(.headline).foregroundStyle(route.guest == nil ? Color.secondary : Color.accentColor)
                Spacer()
                if let battery = route.controller?.battery, battery.batteryLevel >= 0 {
                    Text(Double(battery.batteryLevel), format: .percent.precision(.fractionLength(0)))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if route.selectable && !pads.isEmpty {
                Menu {
                    ForEach(pads, id: \.self) { pad in
                        Button { bridge.assign(pad, to: route.id) } label: {
                            if route.controller === pad {
                                Label(padName(pad, in: pads), systemImage: "checkmark")
                            } else { Text(verbatim: padName(pad, in: pads)) }
                        }
                    }
                } label: {
                    Text(verbatim: route.controller.map { padName($0, in: pads) } ?? String(localized: "Choose controller…"))
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text("Player \(route.id)"))
            } else if let source = route.source {
                Text(verbatim: source).lineLimit(1).truncationMode(.middle).help(source)
            } else if let c = route.controller {
                Text(verbatim: padName(c, in: pads)).lineLimit(1)
            } else {
                if route.selectable { Text("Free").foregroundStyle(.secondary) }
                else { Text("Waiting for SteamOS").foregroundStyle(.secondary) }
            }
            if let controller = route.controller {
                HStack(spacing: 8) {
                    Label { Text(verbatim: "SteamOS") } icon: { Image(systemName: "arrow.turn.down.right") }
                        .foregroundStyle(.secondary)
                    if route.selectable && bridge.canChangeType {
                        Menu {
                            Picker("Appears in SteamOS as", selection: Binding(
                                get: { route.localType }, set: { bridge.setType($0, for: controller) }
                            )) {
                                Text("Default").tag(LauncherSettings.PadType?.none)
                                Text("Automatic").tag(LauncherSettings.PadType.auto)
                                Text("Xbox 360 controller").tag(LauncherSettings.PadType.xbox360)
                                Text("DualSense").tag(LauncherSettings.PadType.dualSense)
                                Text("DualShock 4").tag(LauncherSettings.PadType.dualShock4)
                            }.pickerStyle(.inline).labelsHidden()
                        } label: {
                            Text(verbatim: route.guest ?? "—").lineLimit(1).truncationMode(.middle)
                        }
                        .help("Choose how this controller appears in SteamOS until it disconnects.")
                    } else {
                        Text(verbatim: route.guest ?? "—").lineLimit(1)
                    }
                }
                if route.passthrough != .hidden {
                    Toggle("Pass a DualSense through", isOn: Binding(
                        get: { route.passthrough == .available && settings.dualSensePassthrough },
                        set: { settings.dualSensePassthrough = $0 }
                    ))
                    .toggleStyle(.checkbox).disabled(route.passthrough != .available)
                    .help("When a DualSense appears as a DualSense, SteamOS gets the controller itself: touchpad, motion sensors, lightbar, mute button and its light, rumble and adaptive triggers, as on a Steam Deck. Swap and deadzone below do not apply to it.")
                    if case .blocked(let issue) = route.passthrough {
                        Text(verbatim: issue).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let pad = controller.extendedGamepad { PadTestView(pad: pad) }
            } else if let guest = route.guest {
                Label(guest, systemImage: "arrow.turn.down.right").lineLimit(2).help(guest)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }

    private func padName(_ pad: GCController, in pads: [GCController]) -> String {
        let model = pad.vendorName ?? pad.productCategory
        guard pads.contains(where: { $0 !== pad && ($0.vendorName ?? $0.productCategory) == model }),
              let index = pads.firstIndex(where: { $0 === pad }) else { return model }
        return "\(model) · \(index + 1)"
    }

    var body: some View {
        let bridge = context.gamepad
        let pads = bridge?.localControllers ?? monitor.controllers
        let routes = bridge?.routes ?? []
        let unassigned = pads.filter { pad in
            !settings.virtualPad || !routes.contains { $0.controller === pad }
        }
        var seen = Set<String>()
        let primaryModels = pads.filter { seen.insert(GamepadBridge.identifier(of: $0)).inserted }
        Form {
            if context.showsInputMonitoringWarning {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        SizeWarning(text: String(localized: "This controller needs Input Monitoring to pass through as itself. Enable FX Steam Launcher in Mac System Settings › Privacy & Security › Input Monitoring. If access is already enabled but the controller is still unavailable, restart the launcher."))
                        Button(String(localized: "Mac Input Monitoring Settings…")) {
                            context.requestInputMonitoring?()
                            openInputMonitoringSettings()
                        }
                    }
                }
            }
            Section {
                Toggle(isOn: $settings.virtualPad) {
                    Label2(title: "Virtual controller", systemImage: "gamecontroller",
                           detail: String(localized: "SteamOS gets a gamepad while a controller is connected."),
                           key: .virtualPad)
                }
                if settings.virtualPad {
                    Toggle(isOn: $settings.additionalPads) {
                        Label2(title: "Additional controllers", systemImage: "person.2",
                               detail: String(localized: "Further connected controllers are players 2 to 4 in SteamOS, each with a gamepad of its own, for local co-op. A player keeps their controller until it disconnects. Off: only one controller is used."))
                    }
                }
                if settings.virtualPad && bridge == nil {
                    Text("No controller connection to SteamOS on this boot.").font(.caption).foregroundStyle(.secondary)
                }
                if settings.virtualPad, let bridge {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Mac → SteamOS").font(.headline)
                            Spacer()
                            if bridge.hasAssignments {
                                Button("Restore automatic assignment") { bridge.resetAssignments() }.controlSize(.small)
                            }
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 2), spacing: 12) {
                            ForEach(routes) { route in
                                if settings.additionalPads || route.id == 1 { player(route, bridge: bridge, pads: pads) }
                            }
                        }
                        if !pads.isEmpty && routes.contains(where: \.selectable) {
                            Text("Choose a controller under a player to move it. Assignments last until disconnect.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4).id(SettingsGroup.players)
                }
                if pads.isEmpty && !routes.contains(where: { $0.source != nil }) {
                    Text("No controller connected. Pair one in System Settings › Bluetooth or plug it in via USB.")
                        .foregroundStyle(.secondary)
                }
            }
            if !unassigned.isEmpty {
                Section {
                    ForEach(unassigned, id: \.self) { c in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(verbatim: padName(c, in: pads)).font(.headline)
                                Spacer()
                                if let b = c.battery, b.batteryLevel >= 0 {
                                    Text(verbatim: "\(Int(b.batteryLevel * 100)) %").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let pad = c.extendedGamepad { PadTestView(pad: pad) }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("Connected controllers — live input test")
                }
            }
            if settings.virtualPad {
                Section {
                    Picker(selection: $settings.padType) {
                        Text("Automatic").tag(LauncherSettings.PadType.auto)
                        Text("Xbox 360 controller").tag(LauncherSettings.PadType.xbox360)
                        Text("DualSense").tag(LauncherSettings.PadType.dualSense)
                        Text("DualShock 4").tag(LauncherSettings.PadType.dualShock4)
                        Text("Steam Controller").tag(LauncherSettings.PadType.steamController)
                    } label: {
                        Label2(title: "Appears in SteamOS as", systemImage: "rectangle.on.rectangle",
                               detail: String(localized: "Button glyphs and layout in Steam. Automatic: the same kind as the controller that drives it (DualSense, DualShock 4, else Xbox 360); a Steam Controller goes to SteamOS as itself. Steam Controller: only a Steam Controller (Bluetooth or its Puck) is passed through as itself, with trackpads, gyro and back buttons; other controllers appear as Xbox 360. Buttons, sticks, triggers and rumble (no touchpad, gyro or lightbar unless a DualSense is passed through). Automatic also passes generic HID joysticks and gamepads unsupported by macOS through as themselves, on a free HID-capable player. They yield to GameController controllers; multi-axis devices are not matched. Turn off Virtual controller to disable this; configure their layout and calibration in SteamOS."),
                               key: .padType)
                    }
                    Picker(selection: $settings.controllerID) {
                        Text("First connected").tag("")
                        ForEach(primaryModels, id: \.self) { c in
                            Text(verbatim: GamepadBridge.displayName(of: c)).tag(GamepadBridge.identifier(of: c))
                        }
                        if !settings.controllerID.isEmpty,
                           !primaryModels.contains(where: { GamepadBridge.identifier(of: $0) == settings.controllerID }) {
                            Text("\(settings.controllerID.replacingOccurrences(of: "|", with: " · ")) (not connected)")
                                .tag(settings.controllerID)
                        }
                    } label: {
                        Label2(title: "Primary controller", systemImage: "person")
                    }
                    Toggle(isOn: $settings.swapABXY) {
                        Label2(title: "Swap A/B and X/Y", systemImage: "arrow.left.arrow.right", detail: String(localized: "For Nintendo-style button layouts."))
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Label2(title: "Stick deadzone", systemImage: "scope")
                            Spacer()
                            Text(verbatim: "\(settings.stickDeadzone) %").monospacedDigit().foregroundStyle(.secondary)
                        }
                        Slider(value: Binding(get: { Double(settings.stickDeadzone) },
                                              set: { settings.stickDeadzone = Int($0.rounded()) }), in: 0...30, step: 1)
                    }
                } header: {
                    Text("Controller settings")
                }.id(SettingsGroup.controller)
            }
        }
    }
}

/// Live sticks / triggers / buttons of one controller (polled at display rate; does not take
/// the controller's value handler, which feeds the guest).
private struct PadTestView: View {
    let pad: GCExtendedGamepad

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let sony = pad is GCDualSenseGamepad || pad is GCDualShockGamepad
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    TriggerView(label: sony ? "L2" : "LT", value: pad.leftTrigger.value)
                    Dot(sony ? "L1" : "LB", pad.leftShoulder.isPressed)
                    Spacer(minLength: 4)
                    Dot(sony ? "R1" : "RB", pad.rightShoulder.isPressed)
                    TriggerView(label: sony ? "R2" : "RT", value: pad.rightTrigger.value)
                }
                HStack(spacing: 10) {
                    VStack(spacing: 1) {
                        Dot("▲", pad.dpad.up.isPressed)
                        HStack(spacing: 14) {
                            Dot("◀︎", pad.dpad.left.isPressed)
                            Dot("▶︎", pad.dpad.right.isPressed)
                        }
                        Dot("▼", pad.dpad.down.isPressed)
                    }
                    Spacer(minLength: 0)
                    StickView(x: pad.leftThumbstick.xAxis.value, y: pad.leftThumbstick.yAxis.value,
                              pressed: pad.leftThumbstickButton?.isPressed ?? false, label: "L")
                    StickView(x: pad.rightThumbstick.xAxis.value, y: pad.rightThumbstick.yAxis.value,
                              pressed: pad.rightThumbstickButton?.isPressed ?? false, label: "R")
                    Spacer(minLength: 0)
                    VStack(spacing: 1) {
                        Dot(sony ? "△" : "Y", pad.buttonY.isPressed)
                        HStack(spacing: 14) {
                            Dot(sony ? "□" : "X", pad.buttonX.isPressed)
                            Dot(sony ? "○" : "B", pad.buttonB.isPressed)
                        }
                        Dot(sony ? "×" : "A", pad.buttonA.isPressed)
                    }
                }
                HStack(spacing: 8) {
                    Dot(sony ? "Share" : "View", pad.buttonOptions?.isPressed ?? false)
                    Dot(sony ? "PS" : "Home", pad.buttonHome?.isPressed ?? false)
                    Dot(sony ? "Options" : "Menu", pad.buttonMenu.isPressed)
                }
            }
            .frame(maxWidth: 320)
            .frame(maxWidth: .infinity)
        }
    }
}

/// Controller test labels are the controls' printed names/glyphs (LT, A, ▲, Menu): not translated.
private struct StickView: View {
    let x: Float, y: Float, pressed: Bool, label: String
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.5), lineWidth: 1)
            Circle().fill(pressed ? Color.accentColor : Color.primary.opacity(0.75))
                .frame(width: 12, height: 12)
                .offset(x: CGFloat(x) * 20, y: CGFloat(-y) * 20)
            Text(verbatim: label).font(.system(size: 8)).foregroundStyle(.secondary).offset(y: 22)
        }
        .frame(width: 52, height: 52)
    }
}

private struct TriggerView: View {
    let label: String, value: Float
    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: label).font(.caption2).frame(width: 18)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(Color.accentColor).frame(width: 46 * CGFloat(max(0, min(1, value))))
            }
            .frame(width: 46, height: 6)
        }
    }
}

private struct Dot: View {
    let label: String, on: Bool
    init(_ label: String, _ on: Bool) { self.label = label; self.on = on }
    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 11, weight: .semibold))
            .frame(minWidth: 16, minHeight: 19)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(on ? Color.accentColor : Color.secondary.opacity(0.18)))
            .foregroundStyle(on ? Color.white : Color.primary)
    }
}

// MARK: - Sound

/// CoreAudio output devices, refreshed when devices or the default output change.
final class AudioDeviceMonitor: ObservableObject {
    @Published private(set) var devices: [AudioDevices.Device] = []
    @Published private(set) var defaultName: String?
    private var listener: AudioObjectPropertyListenerBlock?

    init() {
        reload()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.reload() }
        listener = block
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }

    deinit {
        guard let listener else { return }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, listener)
        }
    }

    private func reload() {
        devices = AudioDevices.outputs()
        defaultName = AudioDevices.defaultOutputName()
    }
}

private struct SoundTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var monitor = AudioDeviceMonitor()

    private var probe: SoundControl { context.sound ?? SoundControl() }

    /// Why the live controls cannot act on this VM (nil = they do).
    private var liveProblem: String? {
        if let r = probe.missingAPIReason { return r }
        if context.sound == nil { return String(localized: "No VM is running in this window.") }
        if !context.vmHasSound { return context.sound?.noDeviceReason ?? String(localized: "This boot has no sound device.") }
        return nil
    }

    var body: some View {
        Form {
            if let p = liveProblem {
                Section {
                    Label { Text(verbatim: p) } icon: { Image(systemName: "info.circle") }
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Picker(selection: $settings.soundOutputUID) {
                    if let name = monitor.defaultName {
                        Text("System default (\(name))").tag("")
                    } else {
                        Text("System default").tag("")
                    }
                    ForEach(monitor.devices) { Text(verbatim: $0.name).tag($0.uid) }
                    if !settings.soundOutputUID.isEmpty, !monitor.devices.contains(where: { $0.uid == settings.soundOutputUID }) {
                        Text("\(settings.soundOutputUID) (not connected)").tag(settings.soundOutputUID)
                    }
                } label: {
                    Label2(title: "Output device", systemImage: "hifispeaker", detail: String(localized: "System default follows changes in macOS."))
                }
                .disabled(!probe.canSelectDevice)
                VStack(alignment: .leading) {
                    HStack {
                        Label2(title: "Volume", systemImage: "speaker.wave.2", detail: String(localized: "On top of the guest's own volume."))
                        Spacer()
                        Text(verbatim: settings.soundMute ? String(localized: "muted") : "\(Int((settings.soundVolume * 100).rounded())) %")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $settings.soundVolume, in: 0...1)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                }
                .disabled(!probe.canSetVolume)
                Toggle(isOn: $settings.soundMute) { Label2(title: "Mute", systemImage: "speaker.slash") }
                    .disabled(!probe.canSetVolume)
            }
            Section {
                Toggle(isOn: $settings.soundEnabled) {
                    Label2(title: "SteamOS audio device", systemImage: "headphones",
                           key: .soundEnabled)
                }
                if settings.soundEnabled {
                    Picker(selection: $settings.soundLatency) {
                        Text("Low (10 ms)").tag(LauncherSettings.Latency.low)
                        Text("Normal (20 ms)").tag(LauncherSettings.Latency.normal)
                        Text("Safe (60 ms)").tag(LauncherSettings.Latency.safe)
                    } label: {
                        Label2(title: "Buffer", systemImage: "waveform", detail: String(localized: "Lower = less latency; Safe avoids crackling under load."))
                    }
                    .disabled(!probe.canSetBuffer)
                }
            } header: {
                Text("Audio settings")
            } footer: {
                Text("Microphone: the guest records from the macOS default input; macOS asks for permission the first time.")
                    .font(.caption).foregroundStyle(.secondary)
            }.id(SettingsGroup.audio)
        }
    }
}

// MARK: - Shaders

/// Shader compilation (the card, asynchronous compiles) and the shader store: its size, what it
/// holds by game and by graphics path, clearing all of it or one game's share.
private struct ShadersTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @State private var stats = ShaderStore.Stats()
    @State private var apps: [(app: Int, usage: ShaderStore.Usage)] = []
    @State private var paths: [(namespace: String, usage: ShaderStore.Usage)] = []
    @State private var confirmClear = false
    @State private var clearing = false
    @State private var clearFailed = false

    private func clearAll() {
        clearing = true
        Task {
            // The writer may need to wait for another launcher's SQLite transaction.
            let ok = await Task.detached { ShaderStore.clear(app: nil) }.value
            clearing = false
            if ok { refresh() } else { clearFailed = true }
        }
    }

    private func refresh() {
        guard !clearing else { return } // Usage queries also wait for the writer.
        let (s, a, p) = (ShaderStore.stats(), ShaderStore.usageByApp(), ShaderStore.usageByNamespace())
        stats = s; apps = a; paths = p
    }

    private func gameTitle(_ app: Int) -> String {
        app == 0 ? String(localized: "Steam and SteamOS")
            : settings.gameName(app) ?? String(localized: "App \(app)")
    }

    private func pathTitle(_ namespace: String) -> String {
        switch namespace {
        case "kk-msl": return String(localized: "KosmicKrisp: translated shaders (MSL)")
        case "kk-mtl4": return String(localized: "KosmicKrisp: compiled Metal pipelines")
        case "dxmt": return "DXMT"
        case "mvk-msl": return "MoltenVK"
        default: return namespace
        }
    }

    private func share(_ usage: ShaderStore.Usage) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(usage.bytes), total: Double(max(stats.bytes, 1)))
                .frame(width: 90)
            Text(verbatim: ShaderStore.displaySize(usage.bytes))
                .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 64, alignment: .trailing)
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.showShaderCompiles) {
                    Label2(title: "Show indicator while shaders compile", systemImage: "progress.indicator",
                           detail: String(localized: "\"Compiling shaders…\" card in the upper left with its progress (compiled/total, %), while the KosmicKrisp driver compiles new shaders (first runs, new areas)."))
                }
                if settings.showShaderCompiles {
                    Toggle(isOn: $settings.shaderCompilesBackground) {
                        Label2(title: "Include background pre-compilation", systemImage: "square.stack.3d.up",
                               detail: String(localized: "The card also counts shaders compiled ahead of time: Steam's shader pre-caching for installed games, and windows not on screen. Off: only shaders the screen is waiting for."))
                    }
                }
                Toggle(isOn: $settings.compileShadersAhead) {
                    Label2(title: "Compile shaders ahead of time", systemImage: "clock.arrow.circlepath",
                           detail: String(localized: "SteamOS compiles the shaders of installed games in the background while no game runs, so that games stutter less. Off: a game compiles them when it first needs them."))
                }
                AsyncShaderSetting()
            }
            Section {
                ShaderCacheSizeSetting()
                if ShaderStore.isOpen {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(min(stats.bytes, stats.budget)), total: Double(max(stats.budget, 1)))
                        Text(verbatim: String(localized: "\(ShaderStore.displaySize(stats.bytes)) of \(ShaderStore.displaySize(stats.budget)) used by \(stats.entries) shaders"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text("The shader cache opens with SteamOS.").font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Cache")
            }
            if !apps.isEmpty {
                Section {
                    ForEach(apps, id: \.app) { row in
                        HStack {
                            if row.app > 0 {
                                Button(gameTitle(row.app)) { context.showGames?(row.app) }
                                    .buttonStyle(.link).lineLimit(1)
                            } else {
                                Text(verbatim: gameTitle(row.app))
                            }
                            Spacer()
                            share(row.usage)
                            ClearGameShaders(appid: row.app, title: gameTitle(row.app), clearing: $clearing, refresh: refresh)
                        }
                    }
                } header: {
                    Text("By game")
                } footer: {
                    Text("A shader belongs to the game that used it last.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if ShaderStore.isOpen {
                Section {
                    Text(verbatim: String(localized: "This session: \(stats.hits) found in the cache, \(stats.misses) not, \(stats.evicted) removed to make room"))
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(paths, id: \.namespace) { row in
                        HStack {
                            Text(verbatim: pathTitle(row.namespace))
                            Spacer()
                            share(row.usage)
                        }
                    }
                } header: {
                    Text("By graphics path")
                }.id(SettingsGroup.shaderDetails)
            }
            Section {
                HStack {
                    Spacer()
                    if clearing { ProgressView().controlSize(.small) }
                    Button("Clear Shader Cache…", role: .destructive) { confirmClear = true }
                        .disabled(clearing || !ShaderStore.isOpen || stats.entries == 0)
                }
            }
        }
        .task {
            // While the tab is open: a game compiling and the store evicting change it
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: settings.shaderCacheGiB) {
            ShaderStore.setBudget(gib: settings.shaderCacheGiB)
            refresh()
        }
        .confirmationDialog("Clear the shader cache?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { clearAll() }
        } message: {
            Text("Games compile their shaders again when they need them.")
        }
        .alert("Couldn't clear the shader cache. Try again.", isPresented: $clearFailed) {}
    }
}

struct ClearGameShaders: View {
    let appid: Int
    let title: String
    @Binding var clearing: Bool
    let refresh: () -> Void
    @State private var confirming = false
    @State private var failed = false

    var body: some View {
        Button("Clear") { confirming = true }
            .disabled(clearing)
            .confirmationDialog(Text(verbatim: String(localized: "Clear the shaders of \(title)?")),
                                isPresented: $confirming) {
                Button("Clear", role: .destructive) {
                    clearing = true
                    Task {
                        let ok = await Task.detached { [appid] in ShaderStore.clear(app: appid) }.value
                        clearing = false
                        if ok { refresh() } else { failed = true }
                    }
                }
            } message: {
                Text("It compiles them again when it needs them.")
            }
            .alert("Couldn't clear the shader cache. Try again.", isPresented: $failed) {}
    }
}

// MARK: - SteamOS and remote access

private struct PortForwardingSettings: View {
    @EnvironmentObject var settings: LauncherSettings
    @State private var transport: PortForward.Transport = .tcp
    @State private var hostPortText = ""
    @State private var guestPortText = ""
    @State private var exposeToLAN = false
    @State private var errorMessage: String?

    private var hasLANForward: Bool { settings.portForwards.contains(where: \.exposeToLAN) }

    private func addForward() {
        let hostTrim = hostPortText.trimmingCharacters(in: .whitespaces)
        guard let hostPort = Int(hostTrim), PortForward.hostPortRange.contains(hostPort) else {
            errorMessage = String(localized: "Host port must be between 1024 and 65535.")
            return
        }
        let guestTrim = guestPortText.trimmingCharacters(in: .whitespaces)
        let guestPort: Int
        if guestTrim.isEmpty {
            guestPort = hostPort
        } else if let parsed = Int(guestTrim), PortForward.guestPortRange.contains(parsed) {
            guestPort = parsed
        } else {
            errorMessage = String(localized: "Guest port must be between 1 and 65535.")
            return
        }
        let rule = PortForward(transport: transport, hostPort: hostPort, guestPort: guestPort, exposeToLAN: exposeToLAN)
        if settings.portForwards.contains(where: { $0.id == rule.id }) {
            errorMessage = String(localized: "A \(rule.transport.label) forward on host port \(String(rule.hostPort)) already exists.")
            return
        }
        settings.portForwards.append(rule)
        hostPortText = ""
        guestPortText = ""
        errorMessage = nil
    }

    var body: some View {
        Section {
            Label2(title: "Custom port forwards", systemImage: "arrow.left.arrow.right",
                   detail: String(localized: "Re-applied to gvproxy on every start. Loopback forwards (127.0.0.1) stay on this Mac; local network forwards (0.0.0.0) expose the guest port to other devices—allow Local Network access when macOS asks."),
                   key: .portForwards, important: hasLANForward)
            if settings.portForwards.isEmpty {
                Text("No custom port forwards").foregroundStyle(.secondary)
            } else {
                ForEach(settings.portForwards) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(rule.localAddress) → :\(rule.guestPort) (\(rule.transport.label))")
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                            Text(verbatim: rule.exposeToLAN ? String(localized: "Local network (0.0.0.0)") : String(localized: "This Mac only (127.0.0.1)"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) {
                            settings.portForwards.removeAll { $0.id == rule.id }
                            errorMessage = nil
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Picker("Protocol", selection: $transport) {
                        ForEach(PortForward.Transport.allCases, id: \.self) { t in
                            Text(verbatim: t.label).tag(t)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 68)
                    TextField("", text: $hostPortText, prompt: Text("Host port"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                        .onChange(of: hostPortText) { _, v in
                            hostPortText = String(v.filter { $0.isASCII && $0.isNumber }.prefix(5))
                            errorMessage = nil
                        }
                        .onSubmit(addForward)
                    Text(verbatim: "→").foregroundStyle(.secondary)
                    TextField("", text: $guestPortText, prompt: Text("Guest port"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 92)
                        .onChange(of: guestPortText) { _, v in
                            guestPortText = String(v.filter { $0.isASCII && $0.isNumber }.prefix(5))
                            errorMessage = nil
                        }
                        .onSubmit(addForward)
                    Toggle("Local network", isOn: $exposeToLAN)
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button("Add", action: addForward)
                        .disabled(hostPortText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let errorMessage {
                    Text(verbatim: errorMessage).font(.caption).foregroundStyle(.red)
                }
            }
        } header: {
            Text("Port forwarding")
        }
        .disabled(!settings.network)
        .id(SettingsGroup.portForwards)
    }
}

private struct SSHSettings: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var password = GuestPasswordModel()

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { settings.sshEnabled }, set: { on in
                settings.sshEnabled = on
                if on { password.ensure() }
            })) {
                Label2(title: "Enable SSH", systemImage: "lock.shield", detail: String(localized: "SSH opens a local port on your Mac and generates a password for steamos. Turning SSH off keeps the password."),
                       key: .sshEnabled, important: settings.sshEnabled)
            }
            .disabled(!settings.network && !settings.sshEnabled)
            if settings.sshEnabled {
                HStack {
                    Label2(title: "SSH port", systemImage: "number", key: .sshPort)
                    Spacer()
                    TextField("", value: Binding(get: { settings.sshPort },
                                                 set: { if (1024...65535).contains($0) { settings.sshPort = $0 } }),
                              format: .number.grouping(.never))
                        .frame(width: 70).multilineTextAlignment(.trailing)
                }
                if password.disk == nil {
                    LabeledContent("Login") { Text("no disk image").foregroundStyle(.secondary) }
                } else if let state = password.state {
                    LabeledContent("User") { Text(verbatim: GuestPassword.user).textSelection(.enabled) }
                    LabeledContent("Password") {
                        HStack {
                            Text(verbatim: password.shown ?? "••••••••••••••••••••").font(.body.monospaced()).textSelection(.enabled)
                            Button { password.toggleShown() } label: {
                                Text(verbatim: password.shown == nil ? String(localized: "Show", comment: "Reveal the SSH password") : String(localized: "Hide", comment: "Conceal the SSH password"))
                            }
                            Button("Copy") { password.copy(password: true, port: settings.sshPort) }
                        }
                    }
                    LabeledContent("Command") {
                        HStack {
                            Text(verbatim: "ssh -p \(settings.sshPort) \(GuestPassword.user)@127.0.0.1").font(.callout.monospaced())
                                .textSelection(.enabled)
                            Button("Copy") { password.copy(password: false, port: settings.sshPort) }
                        }
                    }
                    HStack {
                        Text(verbatim: state == .applied ? String(localized: "Password applied in SteamOS") : String(localized: "Password will apply on next start"))
                            .font(.caption).foregroundStyle(state == .applied ? Color.secondary : Color.orange)
                        Spacer()
                        Button("Regenerate Password") { password.regenerate() }
                    }
                } else {
                    HStack {
                        Text("No generated password for this disk (disks built with Docker use steamos).")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Generate Password") { password.ensure() }
                    }
                }
                if let error = password.error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
                Text("SSH: 127.0.0.1:\(String(settings.sshPort))").font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text(verbatim: "SSH")
        }.id(SettingsGroup.ssh)
        .task(id: context.nextDisk) { password.load(disk: context.nextDisk) }
    }
}

private extension SettingsContext {
    /// The disk the next start boots (its generated SSH password is shown): Settings value, else
    /// the running VM's disk, else the default location.
    var nextDisk: String? {
        settings.diskImage.isEmpty ? (diskPath ?? AppBundle.defaultDisk()) : settings.diskImage
    }
}

extension SettingsContext {
    /// Asks for the new size. The running VM's disk grows after a shutdown, then SteamOS starts again.
    func growDisk(_ path: String) {
        do {
            let table = try GPT.read(path: path)
            guard let home = table.entries.last, home.name == "home" else { throw OptionError("not a SteamOS disk", localized: String(localized: "not a SteamOS disk")) }
            let current = Double(home.sectors * 512) / Double(1 << 30)
            let alert = NSAlert()
            alert.messageText = String(localized: "Grow SteamOS Disk")
            let running = diskPath == path && restart != nil
            let capacity = String(format: "%.1f", current)
            alert.informativeText = String(localized: "Games currently have \(capacity) GiB. Enter a larger home capacity in GiB (up to 4096). This never shrinks or deletes your disk. APFS / Mac OS Extended use space only as SteamOS writes; exFAT takes the full added size immediately and needs that much free space.")
                + " " + (running ? String(localized: "SteamOS will shut down normally, the image will be enlarged while it is stopped, then restart.")
                   : String(localized: "SteamOS must be stopped. The partition and filesystem grow on its next boot."))
            let field = NSTextField(string: String(min(4096, Int(ceil(current)) + 64)))
            field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            alert.accessoryView = field
            alert.addButton(withTitle: running ? String(localized: "Grow and Restart") : String(localized: "Grow Disk"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard let size = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw OptionError("enter a whole number of GiB", localized: String(localized: "enter a whole number of GiB"))
            }
            let request = try DiskGrower.request(path: path, homeGiB: size)
            if running, let runDir = Supervisor.runDir {
                try DiskGrower.queue(request, runDir: runDir)
                restart?()
            } else {
                try DiskGrower.grow(request)
                let done = NSAlert()
                done.messageText = String(localized: "SteamOS disk enlarged")
                done.informativeText = String(localized: "Start SteamOS to finish growing the home partition and filesystem.")
                done.runModal()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "SteamOS disk could not be grown")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

private struct SteamOSSettings: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @State private var confirmReset = false
    @State private var macFreeBytes: Int64?
    /// The mount point as typed; saved on submit or focus loss, only when valid (never a prefix of it).
    @State private var mountText = ""
    @FocusState private var mountFocused: Bool
    static let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    static let maxGiB = max(4, Int(ProcessInfo.processInfo.physicalMemory >> 30) - 4)
    static let host = VMSizing.Host.current
    static let autoCPUs = VMSizing.autoCPUs(host)
    static let autoGiB = VMSizing.autoMemMiB(host) / 1024

    private var nextDisk: String? { context.nextDisk }

    private var diskStatus: (String, Bool) {
        if !settings.diskImage.isEmpty {
            let ok = AppBundle.isDiskImage(settings.diskImage)
            let path = (settings.diskImage as NSString).abbreviatingWithTildeInPath
            return (ok ? path : path + "\n" + AppBundle.invalidDiskMessage, ok)
        }
        if let d = AppBundle.defaultDisk() { return (String(localized: "Default: \((d as NSString).abbreviatingWithTildeInPath)"), true) }
        return (String(localized: "Default: none found"), false)
    }

    /// The shared folder as shown (red when it is not a readable folder, like the disk image).
    private var shareStatus: (String, Bool) {
        if settings.sharedFolder.isEmpty { return (String(localized: "None"), true) }
        let ok = Options.isReadableFolder(settings.sharedFolder)
        let path = (settings.sharedFolder as NSString).abbreviatingWithTildeInPath
        return (ok ? path : String(localized: "\(path) (not found)"), ok)
    }

    private var mountTextValid: Bool { Options.isValidShareMount(mountText) }

    private func commitMount() {
        if mountTextValid { settings.sharedMount = mountText }
    }

    var body: some View {
        Form {
            Section("Storage") {
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Disk image", systemImage: "externaldrive", detail: String(localized: "SteamOS raw GPT disk, used in place (never copied). If Steam reports not enough space, Grow Disk… adds room for games without recreating it. Shrink Disk… lowers home capacity when used space fits (one-shot boot to shrink ext4, then GPT/truncate). After uninstalling games, Reclaim Disk Space… can reduce the image's allocated size only on APFS (capacity stays the same). Clones and snapshots may retain space on the Mac. Free space on the Mac does not automatically increase SteamOS's capacity."),
                           key: .diskImage)
                    HStack {
                        Text(verbatim: diskStatus.0)
                            .font(.callout).foregroundStyle(diskStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                    }
                    if let macFreeBytes {
                        Text("Available on Mac: \(ByteCountFormatter.string(fromByteCount: macFreeBytes, countStyle: .file))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        if diskStatus.1 {
                            Button("Reclaim Disk Space…") { reclaimDiskSpace() }
                                .disabled(context.compactDisk == nil || context.diskPath == nil || context.diskPath != nextDisk)
                        } else {
                            Button("Create New Disk…") { CreateDiskWindowController.show(settings: settings) }
                        }
                        Menu("Disk actions") {
                            if diskStatus.1 {
                                Button("Create New Disk…") { CreateDiskWindowController.show(settings: settings) }
                            }
                            Button("Use Existing Disk…") { chooseDisk() }
                            Button("Use Default") { settings.diskImage = "" }.disabled(settings.diskImage.isEmpty)
                            Divider()
                            Button("Grow Disk…") { if let nextDisk { context.growDisk(nextDisk) } }.disabled(nextDisk == nil)
                            Button("Shrink Disk…") { shrinkDisk() }.disabled(nextDisk == nil)
                        }.fixedSize()
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Shared folder", systemImage: "folder",
                           detail: String(localized: "SteamOS can write here. Its root user may also access other files your Mac account can read. Only share with a trusted SteamOS installation."),
                           key: .sharedFolder, important: true)
                    HStack {
                        Text(verbatim: shareStatus.0)
                            .font(.callout).foregroundStyle(shareStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button("Choose Folder…") { chooseSharedFolder() }
                        Button("None") { settings.sharedFolder = "" }.disabled(settings.sharedFolder.isEmpty)
                    }
                    if !settings.sharedFolder.isEmpty {
                        Toggle(isOn: $settings.sharedLibrary) {
                            Label2(title: "Use as a Steam library", systemImage: "books.vertical",
                                   detail: String(localized: "Adds SteamLibrary on next start. Use APFS: Proton needs symbolic links and exFAT is unsupported."),
                                   key: .sharedLibrary, important: settings.sharedLibrary)
                        }
                        HStack {
                            Label2(title: "Mount point in SteamOS", systemImage: "folder.badge.gearshape",
                                   detail: String(localized: "A new subdirectory of /home/steamos/ (letters, digits, / _ . -). Saved when you press Return or leave the field."),
                                   key: .sharedMount)
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                TextField("", text: $mountText)
                                    .font(.body.monospaced()).frame(width: 260).multilineTextAlignment(.trailing)
                                    .focused($mountFocused)
                                    .onSubmit(commitMount)
                                    .onChange(of: mountFocused) { if !mountFocused { commitMount(); mountText = settings.sharedMount } }
                                    .onChange(of: settings.sharedMount) { if !mountFocused { mountText = settings.sharedMount } }
                                    .onAppear { mountText = settings.sharedMount }
                                if !mountTextValid {
                                    Text("Not a valid mount point; not saved").font(.caption).foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Picker(selection: Binding(get: { settings.cpus == 0 },
                                          set: { settings.cpus = $0 ? 0 : min(SteamOSSettings.maxCPUs, SteamOSSettings.autoCPUs) })) {
                    Text("Automatic (\(SteamOSSettings.autoCPUs) for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Virtual CPUs", systemImage: "cpu", detail: String(localized: "Automatic: one per performance core of this Mac (2 to 8)."),
                           key: .cpus)
                }
                if settings.cpus > 0 {
                    Stepper(value: intBinding($settings.cpus, 1...SteamOSSettings.maxCPUs), in: 1...SteamOSSettings.maxCPUs) {
                        HStack {
                            Text("Custom vCPUs")
                            Spacer()
                            Text(verbatim: "\(settings.cpus)").monospacedDigit()
                        }
                    }
                }
                Picker(selection: Binding(get: { settings.memMiB == 0 },
                                          set: { settings.memMiB = $0 ? 0 : min(SteamOSSettings.maxGiB, SteamOSSettings.autoGiB) * 1024 })) {
                    Text("Automatic (\(SteamOSSettings.autoGiB) GB for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Memory", systemImage: "memorychip", detail: String(localized: "Automatic: half of this Mac's RAM (4 to 16 GB). The Mac's GPU memory comes from the same RAM, so the rest stays with macOS and the games' graphics."),
                           key: .memMiB)
                }
                Text("GPU budget: \(VMSizing.gpuBudgetMiB(memMiB: settings.memMiB > 0 ? settings.memMiB : SteamOSSettings.autoGiB * 1024, host: SteamOSSettings.host)) MiB. macOS and driver reserve: \(VMSizing.hostReserveMiB(SteamOSSettings.host)) MiB.")
                    .font(.caption).foregroundStyle(.secondary)
                if settings.memMiB > 0 {
                    Stepper(value: Binding(get: { settings.memMiB / 1024 },
                                           set: { settings.memMiB = min(SteamOSSettings.maxGiB, max(2, $0)) * 1024 }),
                            in: 2...SteamOSSettings.maxGiB) {
                        HStack {
                            Text("Custom memory")
                            Spacer()
                            Text("\(settings.memMiB / 1024) GB").monospacedDigit()
                        }
                    }
                }
                if settings.cpus > 0, let warning = VMSizing.cpuWarning(cpus: settings.cpus, host: SteamOSSettings.host) {
                    SizeWarning(text: warning)
                }
                if settings.memMiB > 0, let warning = VMSizing.memWarning(memMiB: settings.memMiB, host: SteamOSSettings.host) {
                    SizeWarning(text: warning)
                }
            } header: {
                Text("CPU and memory")
            }.id(SettingsGroup.resources)
            Section {
                Picker(selection: $settings.steamClient) {
                    ForEach(LauncherSettings.SteamClient.allCases) { Text(verbatim: SteamClientPicker.itemTitle($0)).tag($0) }
                } label: {
                    Label2(title: "Steam client", systemImage: "shippingbox",
                           detail: settings.steamClient.detail + " " + LauncherSettings.SteamClient.switchNote,
                           key: .steamClient, important: true)
                }
                HStack {
                    Spacer()
                    Button("Reset All Settings…", role: .destructive) { confirmReset = true }
                }
            } header: {
                Text("Steam client and reset")
            }.id(SettingsGroup.client)
        }
        .task(id: nextDisk) {
            macFreeBytes = nil
            guard let disk = nextDisk else { return }
            let free = await Task.detached(priority: .utility) {
                HostDiskSpace.freeBytes(at: (disk as NSString).deletingLastPathComponent)
            }.value
            if !Task.isCancelled { macFreeBytes = free }
        }
        .confirmationDialog("Reset all FX Steam Launcher settings to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { settings.resetAll() }
        } message: {
            Text("This also resets game profiles, mouse capture and the selected disk. The disk itself is not deleted.")
        }
    }

    private func shrinkDisk() {
        guard let path = nextDisk else { return }
        do {
            let table = try GPT.read(path: path)
            guard let home = table.entries.last, home.name == "home" else { throw OptionError("not a SteamOS disk", localized: String(localized: "not a SteamOS disk")) }
            let current = Double(home.sectors * 512) / Double(1 << 30)
            let alert = NSAlert()
            alert.messageText = String(localized: "Shrink SteamOS Disk")
            let running = context.diskPath == path && context.restart != nil
            let capacity = String(format: "%.1f", current)
            alert.informativeText = String(localized: "Games currently have \(capacity) GiB of capacity. Enter a smaller home size in GiB (at least 8). Shrink refuses when the data already on /home would not fit. This rewrites the disk image; keep a backup if the games matter.")
                + " " + (running
                   ? String(localized: "SteamOS will shut down, run a one-shot boot to shrink the filesystem if needed, then truncate the image and restart.")
                   : String(localized: "SteamOS must be stopped. A one-shot boot shrinks the filesystem when needed, then the image is truncated."))
            let field = NSTextField(string: String(max(8, Int(floor(current)) - 64)))
            field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            alert.accessoryView = field
            alert.addButton(withTitle: running ? String(localized: "Shrink and Restart") : String(localized: "Shrink Disk"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard let size = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw OptionError("enter a whole number of GiB", localized: String(localized: "enter a whole number of GiB"))
            }
            let request = try DiskShrinker.request(path: path, homeGiB: size)
            if running, let runDir = Supervisor.runDir {
                // The running VM holds the disk, whether or not the ext4 already fits: only the request
                // is queued; the launcher writes the journal once the VM has stopped (as Grow does).
                try DiskShrinker.queue(request, runDir: runDir)
                context.restart?()
                return
            }
            switch try DiskShrinker.apply(request) {
            case .completed:
                let done = NSAlert()
                done.messageText = String(localized: "SteamOS disk shrunk")
                done.informativeText = String(localized: "Home capacity is now \(size) GiB.")
                done.runModal()
            case .guestPass, .idle:
                let next = NSAlert()
                next.messageText = String(localized: "Shrink boot queued")
                next.informativeText = String(localized: "Start SteamOS. It will shrink the filesystem in a one-shot boot and power off, then the launcher finishes the partition table. If anything interrupts it, the next start continues.")
                next.runModal()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "SteamOS disk could not be shrunk")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func reclaimDiskSpace() {
        guard let compact = context.compactDisk, let path = context.diskPath, path == nextDisk else { return }
        let parent = NSApp.keyWindow
        if let error = DiskCompact.filesystemError(path) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Could not reclaim disk space")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            DiskCompactAlert.present(alert, for: parent)
            return
        }
        let before = DiskCompact.allocatedBytes(path).map(DiskCompact.gb) ?? "?"
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Reclaim Disk Space")
        confirm.informativeText = String(localized: "Trim free blocks inside SteamOS to reduce the sparse disk image's allocated size. Games and saves are not deleted. Capacity stays the same. This works only when the image is on APFS; clones and snapshots may retain space on the Mac. Currently \(before) allocated. This can take several minutes.")
        confirm.addButton(withTitle: String(localized: "Reclaim"))
        confirm.addButton(withTitle: String(localized: "Cancel"))
        DiskCompactAlert.present(confirm, for: parent) { response in
            guard response == .alertFirstButtonReturn else { return }
            let waiting = NSAlert()
            waiting.messageText = String(localized: "Reclaiming disk space…")
            waiting.informativeText = String(localized: "SteamOS is trimming free blocks. Keep SteamOS running until this finishes.")
            if let parent {
                // Non-blocking: the sheet stays until the guest replies (or times out).
                waiting.beginSheetModal(for: parent) { _ in }
            }
            compact.request(path: path) { result in
                if let parent {
                    let sheet = waiting.window
                    parent.endSheet(sheet)
                    sheet.orderOut(nil)
                }
                DiskCompactAlert.present(DiskCompactAlert.result(result), for: parent)
            }
        }
    }

    private func chooseDisk() {
        let panel = NSOpenPanel()
        AppBundle.configureDiskPanel(panel)
        if !settings.diskImage.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (settings.diskImage as NSString).deletingLastPathComponent)
        }
        if panel.runModal() == .OK, let url = panel.url, AppBundle.acceptDiskSelection(url.path) {
            settings.diskImage = url.path
        }
    }

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a folder to share with SteamOS")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !settings.sharedFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.sharedFolder) }
        if panel.runModal() == .OK, let url = panel.url { settings.sharedFolder = url.path }
    }

}

// MARK: - 3D

private struct AsyncShaderSetting: View {
    @EnvironmentObject var settings: LauncherSettings
    var body: some View {
        Toggle(isOn: $settings.asyncShaderCompile) {
            Label2(title: "Compile shaders without stopping the game", systemImage: "bolt",
                   detail: String(localized: "With KosmicKrisp, objects or effects may briefly disappear while shaders compile.", comment: "Asynchronous shader compilation risk"),
                   key: .asyncShaderCompile, important: settings.asyncShaderCompile)
        }
    }
}

private struct ShaderCacheSizeSetting: View {
    @EnvironmentObject var settings: LauncherSettings
    var body: some View {
        Picker(selection: $settings.shaderCacheGiB) {
            ForEach(ShaderStore.budgetChoices, id: \.self) { gb in Text("\(gb) GB").tag(gb) }
        } label: {
            Label2(title: "Shader cache size", systemImage: "square.stack.3d.up",
                   detail: String(localized: "Shaders every game and graphics path compiled, kept between starts so a game does not compile them again. When it is full, the ones used least recently go first."),
                   key: .shaderCacheGiB)
        }
    }
}

/// A native radio control with a separate action for the gear, outside the selection target.
struct EngineRadio: NSViewRepresentable {
    let title: String
    let selected: Bool
    let enabled: Bool
    let select: () -> Void

    final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func choose() { action() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(select) }

    func makeNSView(context: Context) -> NSButton {
        NSButton(radioButtonWithTitle: "", target: context.coordinator, action: #selector(Coordinator.choose))
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = select
        button.setAccessibilityLabel(title)
        button.state = selected ? .on : .off
        button.isEnabled = enabled
    }
}

private struct EnginePicker: View {
    @EnvironmentObject var settings: LauncherSettings
    @Binding var page: EngineChoice?

    private static let kosmicUnavailable = LauncherSettings.VulkanDriver.kosmickrisp.localizedUnavailableReason

    var body: some View {
        let selection = settings.engineChoice(for: nil)
        let graphics = settings.graphics(for: GameProfile())
        VStack(alignment: .leading, spacing: 0) {
            row(nil, title: String(localized: "Auto"),
                detail: String(localized: "Recommended: use the game’s saved recommendation, otherwise Vulkan with \(LauncherSettings.VulkanDriver.preferred.name)."),
                selected: selection == nil)
            ForEach(EngineChoice.allCases) { choice in
                Divider()
                let issue = choice == .gptk ? settings.gptkSelectionIssue : nil
                row(choice, title: choice.name, detail: issue ?? detail(choice), selected: selection == choice, issue: issue)
            }
            if settings.bootEngine(graphics.engine) != graphics.engine {
                Text("\(graphics.engine.name) is unavailable on this boot. Using Vulkan. Check engine settings and restart the VM.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if graphics.engine == .vulkan, let booted = settings.bootedDriver, graphics.driver != booted {
                Text("Vulkan driver applies on the next start of this game (VM restart required).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("3D engine")
    }

    private func detail(_ choice: EngineChoice) -> String {
        switch choice {
        case .moltenvk: return "Vulkan · " + LauncherSettings.VulkanDriver.moltenvk.summary
        case .kosmickrisp: return Self.kosmicUnavailable ?? "Vulkan · " + LauncherSettings.VulkanDriver.kosmickrisp.summary
        case .dxmt: return "DirectX 10–11 · Metal · " + (settings.wmtr ? String(localized: "On") : String(localized: "Off"))
        case .gptk: return "DirectX 11–12 · D3DMetal · " + (settings.gptk ? String(localized: "On") : String(localized: "Off"))
        }
    }

    private func row(_ choice: EngineChoice?, title: String, detail: String, selected: Bool, issue: String? = nil) -> some View {
        let enabled = issue == nil && (choice != .kosmickrisp || Self.kosmicUnavailable == nil)
        let select = { settings.selectEngine(choice, for: nil) }
        return HStack(spacing: 10) {
            EngineRadio(title: title + ", " + detail, selected: selected, enabled: enabled, select: select)
                .frame(width: 18, height: 18)
            HStack(spacing: 10) {
                Image(systemName: choice?.symbol ?? "wand.and.stars")
                    .font(.title3).foregroundStyle(selected ? Color.accentColor : Color.secondary).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: title).fontWeight(selected ? .semibold : .regular)
                        if choice == .dxmt || choice == .gptk { ExperimentalBadge() }
                    }
                    .opacity(enabled ? 1 : 0.5)
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
            .onTapGesture {
                if enabled { select() }
                else if issue != nil { page = choice }
            }
            .accessibilityHidden(true)
            if let choice {
                Button { page = choice } label: {
                    Label("Engine settings", systemImage: "gearshape")
                }
                .labelStyle(.iconOnly)
                .help("Engine settings")
                .accessibilityLabel(Text(verbatim: title + " · " + String(localized: "Engine settings")))
            }
        }
    }
}

private struct GraphicsTab: View {
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        if let page = context.enginePage {
            EngineSettingsPage(engine: page) { context.enginePage = nil }
        } else {
            Form {
                Section {
                    EnginePicker(page: $context.enginePage)
                } header: {
                    Text("Default 3D engine")
                } footer: {
                    Text("Explicit compatibility choices in Steam take priority.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Choose an engine by game…") { context.showGames?(nil) }
                GPUClaimsSection().id(SettingsGroup.gpuClaims)
            }
        }
    }
}

/// Features games ask for that Metal has only in part: switches for all games, never a list of games.
private struct GPUClaimsSection: View {
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        Section {
            Toggle(isOn: $settings.claimShaderModel66) {
                Label2(title: "Report Shader Model 6.6", systemImage: "function",
                       detail: String(localized: "Some DirectX 12 games do not start without it. Works on M2 and newer with KosmicKrisp. Shaders that use 64-bit atomics Metal does not have are left out."),
                       key: .claimShaderModel66, important: true)
            }
            Toggle(isOn: $settings.claimFeatureLevel121) {
                Label2(title: "Report Feature Level 12_1", systemImage: "square.3.layers.3d",
                       detail: String(localized: "Some DirectX 12 games do not start without it. Works with KosmicKrisp. Conservative rasterization is replaced with the ordinary one."),
                       key: .claimFeatureLevel121, important: true)
            }
            Toggle(isOn: $settings.claimDiscreteGPU) {
                Label2(title: "Report a discrete GPU", systemImage: "memorychip",
                       detail: String(localized: "Some Vulkan games use features Metal does not have when they see an integrated GPU."),
                       key: .claimDiscreteGPU, important: true)
            }
        } header: {
            Text("Compatibility")
        } footer: {
            Text("If a game crashes, or objects or effects are missing, try turning these off.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct EngineSettingsPage: View {
    @EnvironmentObject var settings: LauncherSettings
    let engine: EngineChoice
    var appid: Int? = nil
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(engine.name, systemImage: engine.symbol).font(.headline)
                Spacer()
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            }
            .padding()
            Form {
                Section {
                    switch engine {
                    case .moltenvk: vulkan(.moltenvk)
                    case .kosmickrisp: vulkan(.kosmickrisp)
                    case .dxmt: dxmt
                    case .gptk: gptk
                    }
                } footer: {
                    if appid != nil && engine.driver == nil {
                        Text("Permission and library settings apply to the entire VM.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    @ViewBuilder private func vulkan(_ driver: LauncherSettings.VulkanDriver) -> some View {
        Label2(title: "Vulkan driver", systemImage: "cube",
               detail: driver.detail + " " + LauncherSettings.VulkanDriver.switchNote
                   + (driver.localizedUnavailableReason.map {
                       " " + String(localized: "Not available here: \($0); MoltenVK is used.") } ?? ""),
               key: .vulkanDriver, important: true)
    }

    /// The executor library the next start offers (bundled unless chosen) and whether it loads.
    private var wmtrStatus: (String, Bool) {
        let path = LauncherSettings.Wmtr.path(for: settings.wmtrLibrary)
        let shown = settings.wmtrLibrary.isEmpty
            ? String(localized: "Bundled: \(LauncherSettings.Wmtr.bundledLibrary)")
            : (settings.wmtrLibrary as NSString).abbreviatingWithTildeInPath
        guard let reason = LauncherSettings.Wmtr.localizedUnavailableReason(path) else { return (shown, true) }
        return (String(localized: "\(shown): \(reason); SteamOS gets no wmtr channel."), false)
    }

    @ViewBuilder private var dxmt: some View {
        Toggle(isOn: $settings.wmtr) {
            Label2(title: "Allow DXMT (D3D11 on the Mac's Metal)", systemImage: "bolt",
                   detail: GameProfile.securityText, key: .wmtr, experimental: true)
        }
        if settings.wmtr {
            let status = wmtrStatus
            VStack(alignment: .leading, spacing: 6) {
                Label2(title: "Executor library", systemImage: "shippingbox",
                       detail: String(localized: "The bundled libwmtr_host.dylib runs DXMT's Metal calls on the Mac. Choose another executor library only if you trust it."),
                       key: .wmtrLibrary, important: true)
                Text(verbatim: status.0)
                    .font(.callout).foregroundStyle(status.1 ? Color.secondary : Color.red)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("Choose Library…") { chooseWmtrLibrary() }
                    Button("Use Bundled") { settings.wmtrLibrary = "" }.disabled(settings.wmtrLibrary.isEmpty)
                }
            }
        }
    }

    @ViewBuilder private var gptk: some View {
        Toggle(isOn: Binding(get: { settings.gptk }, set: { enabled in
            if enabled && !GPTK.validFramework(settings.gptkFramework) {
                chooseGPTK()
            } else {
                settings.gptk = enabled
            }
        })) {
            Label2(title: "Allow GPTK (D3D11 and D3D12)", systemImage: "gamecontroller",
                   detail: String(localized: "Requires Rosetta and your own D3DMetal.framework from Apple. Only enable this for a trusted VM: games send graphics commands to a process on your Mac."),
                   key: .gptk, experimental: true)
        }
        Text("Requires Proton 11.0 (ARM64). GPTK uses a separate prefix. Back up local saves before switching.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if settings.gptk {
            HStack {
                Text(verbatim: (settings.gptkFramework as NSString).abbreviatingWithTildeInPath)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button("Choose Framework…") { chooseGPTK() }
            }
            if let reason = GPTK(framework: settings.gptkFramework).unavailableReason {
                Text("GPTK will stay off. \(reason)").font(.caption).foregroundStyle(.red)
            } else if let reason = settings.gptkSelectionIssue {
                Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
            }
        } else if settings.overrides[.gptk] != nil, let reason = settings.gptkSelectionIssue {
            Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseGPTK() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose D3DMetal.framework")
        panel.allowedContentTypes = [.framework]
        if !settings.gptkFramework.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: settings.gptkFramework).deletingLastPathComponent()
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard GPTK.validFramework(url.path) else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Choose a complete D3DMetal.framework from Apple’s Game Porting Toolkit.")
            alert.runModal()
            return
        }
        settings.gptkFramework = url.path
        settings.gptk = true
    }

    private func chooseWmtrLibrary() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a wmtr executor library")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !settings.wmtrLibrary.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (settings.wmtrLibrary as NSString).deletingLastPathComponent)
        }
        if panel.runModal() == .OK, let url = panel.url { settings.wmtrLibrary = url.path }
    }
}

/// Advanced tab: an inline warning under a custom VM size.
private struct SizeWarning: View {
    let text: String
    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}

/// System Settings › Privacy & Security › Input Monitoring (Sequoia URL first, older fallback).
private func openInputMonitoringSettings() {
    let candidates = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
    ]
    for s in candidates {
        if let url = URL(string: s), NSWorkspace.shared.open(url) { return }
    }
}

/// Settings > Advanced view of the next-start disk's generated SSH password (GuestPassword).
/// The plaintext is read from the Keychain only for Show/Copy.
private final class GuestPasswordModel: ObservableObject {
    @Published private(set) var disk: String?
    @Published private(set) var state: GuestPassword.State?
    @Published private(set) var shown: String?
    @Published private(set) var error: String?

    func load(disk path: String?) {
        disk = path.flatMap { GuestPassword.identity(ofDisk: $0) }
        shown = nil
        error = nil
        refresh()
    }

    private func refresh() { state = disk.flatMap { GuestPassword.state(disk: $0) } }

    /// SSH switched on: a disk without a generated password gets one.
    func ensure() {
        guard let disk, GuestPassword.state(disk: disk) == nil else { return }
        regenerate()
    }

    func regenerate() {
        guard let disk else { return }
        do {
            let pw = try GuestPassword.generate(disk: disk)
            if shown != nil { shown = pw }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }

    func toggleShown() {
        if shown != nil { shown = nil; return }
        guard let disk else { return }
        shown = GuestPassword.password(disk: disk)
        if shown == nil { error = String(localized: "The password could not be read from the Keychain.") }
    }

    func copy(password: Bool, port: Int) {
        let text: String?
        if password { text = disk.flatMap { GuestPassword.password(disk: $0) } }
        else { text = "ssh -p \(port) \(GuestPassword.user)@127.0.0.1" }
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
