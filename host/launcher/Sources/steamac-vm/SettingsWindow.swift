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
    /// Whether the running VM has the virtual gamepad / a sound device (next-start state).
    var vmHasPad: Bool
    var vmHasSound: Bool
    /// The running VM's main disk (nil without a VM).
    let diskPath: String?
    /// Reclaim sparse steamos.img space via guest fstrim (nil without a running VM).
    let compactDisk: DiskCompact?
    /// Opens Report a Problem over the Settings window (nil without a VM; set after the window exists).
    @Published var reportProblem: (() -> Void)?
    @Published var restartRequested = false
    /// HID could not open a Steam Controller / composite device: Settings > Controller shows a warning.
    @Published var needsInputMonitoring = false
    var showsInputMonitoringWarning: Bool {
        needsInputMonitoring && settings.virtualPad && (settings.padType == .auto || settings.padType == .steamController)
    }
    /// Asks macOS for Input Monitoring again (and the HID layer starts polling for a grant).
    var requestInputMonitoring: (() -> Void)?

    init(settings: LauncherSettings, sound: SoundControl?, restart: (() -> Void)?, vmHasPad: Bool, vmHasSound: Bool,
         diskPath: String? = nil, streamHost: GameStreamHost? = nil, compactDisk: DiskCompact? = nil) {
        self.settings = settings
        self.sound = sound
        self.streamHost = streamHost
        self.restart = restart
        self.vmHasPad = vmHasPad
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

/// App menu "FX Steam Launcher → Settings…" (Cmd+,): toolbar-style tabs, one SwiftUI form each.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Tab: Int, CaseIterable {
        case general, display, mouse, controller, sound, streaming, games, shaders, advanced

        var name: String {
            switch self {
            case .general: return "general"
            case .display: return "display"
            case .mouse: return "mouse"
            case .controller: return "controller"
            case .sound: return "sound"
            case .streaming: return "streaming"
            case .games: return "games"
            case .shaders: return "shaders"
            case .advanced: return "advanced"
            }
        }

        var title: String {
            switch self {
            case .general: return String(localized: "General")
            case .display: return String(localized: "Display")
            case .mouse: return String(localized: "Mouse")
            case .controller: return String(localized: "Controller")
            case .sound: return String(localized: "Sound")
            case .streaming: return String(localized: "Streaming")
            case .games: return String(localized: "Games", comment: "Settings tab: game statistics")
            case .shaders: return String(localized: "Shaders", comment: "Settings tab: shader compilation and cache")
            case .advanced: return String(localized: "Advanced")
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .display: return "display"
            case .mouse: return "computermouse"
            case .controller: return "gamecontroller"
            case .sound: return "speaker.wave.2"
            case .streaming: return "antenna.radiowaves.left.and.right"
            case .games: return "chart.bar.xaxis"
            case .shaders: return "square.stack.3d.up"
            case .advanced: return "slider.horizontal.3"
            }
        }

        /// Fixed content height per tab (grouped forms scroll beyond it).
        var height: CGFloat {
            switch self {
            case .general: return 830
            case .display: return 600
            case .mouse: return 470
            case .controller: return 620
            case .sound: return 440
            case .streaming: return 560
            case .games: return 620
            case .shaders: return 780
            case .advanced: return 720
            }
        }
    }

    /// Nine tabs with their Russian titles ("Дополнительно") fit the toolbar without its overflow menu
    static let width: CGFloat = 690
    let window: NSWindow
    private let tabs: SettingsTabController
    let context: SettingsContext
    private var subscriptions: [AnyCancellable] = []

    init(context: SettingsContext) {
        self.context = context
        tabs = SettingsTabController()
        tabs.tabStyle = .toolbar
        for tab in Tab.allCases {
            let root = SettingsTabRoot(tab: tab).environmentObject(context).environmentObject(context.settings)
            let host = NSHostingController(rootView: AnyView(root))
            host.sizingOptions = []
            host.view.frame = NSRect(x: 0, y: 0, width: SettingsWindowController.width, height: tab.height)
            host.title = tab.title
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FXSettings")
        super.init()
        window.delegate = self
        tabs.didSelect = { [weak self] tab in self?.fit(tab) }
        for changes in [context.$needsInputMonitoring.map { _ in () }.eraseToAnyPublisher(),
                        context.settings.$virtualPad.map { _ in () }.eraseToAnyPublisher(),
                        context.settings.$padType.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(changes.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] in
                guard let self, self.tabs.selectedTabViewItemIndex == Tab.controller.rawValue else { return }
                self.fit(.controller)
            })
        }
        fit(.general)
    }

    private func fit(_ tab: Tab) {
        let height = tab == .controller && context.showsInputMonitoringWarning ? 700 : tab.height
        let size = NSSize(width: SettingsWindowController.width, height: height)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var f = window.frame
        f.origin.y += f.height - frame.height
        f.size = frame.size
        window.setFrame(f, display: true, animate: window.isVisible)
        window.title = tab.title
    }

    func show(tab: Tab? = nil) {
        if let tab { select(tab) }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func select(_ tab: Tab) {
        tabs.selectedTabViewItemIndex = tab.rawValue
        fit(tab)
    }

    /// The window as drawn (title bar + toolbar + content) at the screen's backing scale, for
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

private final class SettingsTabController: NSTabViewController {
    var didSelect: ((SettingsWindowController.Tab) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        if let item, let tab = SettingsWindowController.Tab(rawValue: tabView.indexOfTabViewItem(item)) { didSelect?(tab) }
    }
}

// MARK: - shared bits

private struct SettingsTabRoot: View {
    let tab: SettingsWindowController.Tab
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .general: GeneralTab()
                case .display: DisplayTab()
                case .mouse: MouseTab()
                case .controller: ControllerTab()
                case .sound: SoundTab()
                case .streaming: StreamingTab()
                case .games: GamesTab()
                case .shaders: ShadersTab()
                case .advanced: AdvancedTab()
                }
            }
            .formStyle(.grouped)
            RestartBar()
        }
        .frame(width: SettingsWindowController.width, height: tab.height)
    }
}

/// "applies now" / "applies on next start" + the command-line override note.
private struct Applies: View {
    let now: Bool
    var key: LauncherSettings.Key? = nil
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: now ? String(localized: "applies now") : String(localized: "applies on next start"))
                .font(.caption)
                .foregroundStyle(now ? Color.secondary : Color.orange.opacity(0.9))
            if let key, let flag = settings.overrides[key] {
                Text("overridden by command line (\(flag))")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

/// A labelled row: title, optional explanation, the "applies" tag.
private struct Label2: View {
    let title: LocalizedStringResource
    var detail: String? = nil
    var now: Bool? = nil
    var key: LauncherSettings.Key? = nil
    /// Unfinished feature: an "Experimental" badge next to the title.
    var experimental = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                if experimental { ExperimentalBadge() }
            }
            if let detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if let now { Applies(now: now, key: key) }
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

private struct StreamingTab: View {
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        if let host = context.streamHost {
            StreamingHostForm(host: host)
        } else {
            Form {
                Section {
                    Text("Moonlight streaming is available while SteamOS is running in a window. It is unavailable in headless mode or without a running VM.")
                        .foregroundStyle(.secondary)
                }
            }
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
        Form {
            Section {
                Toggle(isOn: $settings.streamingHost) {
                    Label2(title: "Enable Moonlight streaming",
                           detail: String(localized: "Stream SteamOS and its games directly from this Mac. Off by default; only enabled hosts listen on the network."),
                           now: true)
                }
                LabeledContent("Status") { Text(verbatim: status).textSelection(.enabled) }
                if case .streaming = host.status {
                    Button("End stream") { host.endSession() }
                }
            }
            Section("Pair a device") {
                Text("Open Moonlight on your device and select this Mac. Enter the four-digit PIN Moonlight shows in the pairing window on this Mac, then choose SteamOS.")
                Text("Allow Local Network access when macOS asks. Streaming stops while SteamOS is suspended or asleep and can be started again after it resumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Paired clients") {
                if host.clients.isEmpty {
                    Text("No paired clients").foregroundStyle(.secondary)
                }
                ForEach(host.clients) { client in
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
                Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange).font(.title2)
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
                .keyboardShortcut(.defaultAction)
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
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.showOverlay) {
                    Label2(title: "Show boot and shutdown overlay",
                           detail: String(localized: "Full-window FX progress while SteamOS starts, restarts and shuts down. Off, or after a click: a small progress pill."), now: true)
                }
                Toggle(isOn: $settings.showStallIndicator) {
                    Label2(title: "Show indicator when the GPU goes idle",
                           detail: String(localized: "\"Still working\" card over the picture after 2 s without GPU work from SteamOS (loading, shader compiles)."),
                           now: true)
                }
                Toggle(isOn: $settings.openFullscreen) {
                    Label2(title: "Open in full screen", now: false, key: .openFullscreen)
                }
            }
            Section {
                Picker(selection: $settings.closeAction) {
                    Text("Shut down SteamOS").tag(LauncherSettings.CloseAction.shutDown)
                    Text("Suspend (keep running in the background)").tag(LauncherSettings.CloseAction.suspend)
                } label: {
                    Label2(title: "When closing the window",
                           detail: String(localized: "Suspend freezes SteamOS and the running game at once and keeps them in memory; click the Dock icon or Resume in the menu bar to continue where you left off. Suspended state is kept while FX Steam Launcher is running: quitting the app or restarting the Mac shuts SteamOS down."),
                           now: true)
                }
            }
            Section {
                Toggle(isOn: $settings.followMacTime) {
                    Label2(title: "Use the Mac's time zone and clock format",
                           detail: String(localized: "SteamOS gets the Mac's time zone and 12/24-hour format at every start, until you change each in SteamOS or Steam."),
                           now: false, key: .followMacTime)
                }
                Toggle(isOn: $settings.followMacKeyboard) {
                    Label2(title: "Use the Mac's keyboard layouts in Desktop Mode",
                           detail: String(localized: "Desktop Mode follows the Mac's keyboard layouts (Fn/Globe, Control-Space) until you change the layouts in SteamOS. The first sync replaces existing layouts; later user edits win."),
                           now: true, key: .followMacKeyboard)
                }
            }
            Section {
                Toggle(isOn: $settings.shareClipboard) {
                    Label2(title: "Share clipboard with SteamOS",
                           detail: String(localized: "Text and images copied on the Mac can be pasted in SteamOS (Ctrl+V) and the other way round; up to 1 MB of text and 16 MB images. Desktop Mode included."),
                           now: true)
                }
                Toggle(isOn: $settings.shareConcealedClipboard) {
                    Label2(title: "Include concealed (password manager) items",
                           detail: String(localized: "Passwords that apps like 1Password, Bitwarden or KeePassXC mark as concealed or transient stay on the Mac unless this is on."),
                           now: true)
                }
                .disabled(!settings.shareClipboard)
            }
            Section {
                Toggle(isOn: $settings.muteInBackground) {
                    Label2(title: "Mute sound", detail: String(localized: "Short fade; the volume comes back when you switch back."), now: true)
                }
                Toggle(isOn: $settings.pauseInBackground) {
                    Label2(title: "Pause the game",
                           detail: String(localized: "Freezes the focused game (Steam, downloads and updates keep running). Online games may disconnect while paused."),
                           now: true)
                }
            } header: {
                Text("When FX Steam Launcher is in the background")
            }
            Section {
                CrashReportsToggle(settings: settings, showsApplies: true)
                Toggle(isOn: $settings.checkForUpdates) {
                    Label2(title: "Check for updates at startup",
                           detail: (UpdateChecker.shared.inAppFeedHost.map {
                                       String(localized: "Asks \($0) for the newest version, at most every 6 hours; only the app version is sent. Updates download and install in the app.")
                                   } ?? String(localized: "Asks GitHub (api.github.com) for the newest release, at most every 6 hours; only the app version is sent."))
                               + " " + (CrashReporting.buildKind == .development
                                   ? String(localized: "This development build never checks at startup; FX Steam Launcher > Check for Updates… does.")
                                   : String(localized: "FX Steam Launcher > Check for Updates… checks at any time.")),
                           now: true)
                }
                Toggle(isOn: $settings.perfStats) {
                    Label2(title: "Log frame-pacing statistics",
                           detail: String(localized: "Every 5 s: guest flush and on-screen frame intervals, latency, dropped frames."),
                           now: true, key: .perfStats)
                }
            } footer: {
                if AppBundle.resources != nil {
                    Text("Log: \((AppBundle.logPath as NSString).abbreviatingWithTildeInPath)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Report a Problem")
                        Text("Describe what went wrong and send it with the logs you choose to the developers (works with crash reports off, too).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Report a Problem…") { context.reportProblem?() }
                        .disabled(context.reportProblem == nil)
                }
            }
        }
    }
}

// MARK: - Display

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
            Section {
                Picker(selection: $settings.dpiSource) {
                    Text("Auto (from the screen)").tag(LauncherSettings.DPISource.auto)
                    Text("Fixed DPI").tag(LauncherSettings.DPISource.dpi)
                    Text("Fixed size (mm)").tag(LauncherSettings.DPISource.mm)
                } label: {
                    Label2(title: "Physical size source",
                           detail: String(localized: "Sets the guest's UI scale. Auto = the window's real size on this Mac's screen."),
                           now: false, key: .dpiSource)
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
                Picker(selection: $settings.refreshRate) {
                    ForEach(DisplayTab.refreshRates, id: \.self) { Text("\($0) Hz").tag($0) }
                    if !DisplayTab.refreshRates.contains(settings.refreshRate) {
                        Text("\(settings.refreshRate) Hz").tag(settings.refreshRate)
                    }
                } label: {
                    Label2(title: "Refresh rate", now: false, key: .refreshRate)
                }
            }
            Section {
                Toggle(isOn: $settings.followWindowSize) {
                    Label2(title: "Guest display follows the window size",
                           detail: String(localized: "Off: the guest keeps its resolution and the picture is scaled to the window."),
                           now: true)
                }
                Toggle(isOn: $settings.fullscreenBehindNotch) {
                    Label2(title: "Use the area behind the notch in full screen",
                           detail: String(localized: "On the built-in display of MacBooks with a notch, the notch hides part of the full-screen picture and the picture covers the menu bar while the VM window has focus. Press Ctrl+Cmd+F to leave full screen. Changes take effect the next time you enter full screen."))
                }
                Picker(selection: preset) {
                    ForEach(LauncherSettings.sizePresets) { Text(verbatim: presetTitle($0)).tag($0.id) }
                    Divider()
                    Text("Fit to screen (\(String(fit.0)) × \(String(fit.1)))").tag(LauncherSettings.fitPreset)
                    Text("Custom…").tag(LauncherSettings.customPreset)
                } label: {
                    Label2(title: "Default window size",
                           detail: String(localized: "Guest pixels = window points (twice per side with Retina resolution); at least 800 × 500."),
                           now: false, key: .windowSizePreset)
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
                Toggle(isOn: $settings.retinaResolution) {
                    Label2(title: "Retina resolution",
                           detail: settings.retinaResolution
                               ? String(localized: "The guest gets the screen's full pixel density (2 × 2 pixels per point on Retina screens), with the UI scaled to the same size: sharp text, but games draw 4× the pixels. Recommended instead: leave this off and turn on MetalFX super resolution, which upscales the guest 2× to the Retina screen at a fraction of the cost.")
                               : String(localized: "Off: one guest pixel per point, scaled up to Retina screens (MetalFX super resolution can sharpen it). On: the guest renders at the screen's full pixel density."),
                           now: false, key: .retinaResolution)
                }
            }
            Section {
                Toggle(isOn: Binding(get: { settings.metalHUD }, set: { on in
                    guard !on || settings.metalHUD || MetalHUD.confirmEnable() else { return }
                    settings.metalHUD = on
                })) {
                    Label2(title: "Metal Performance HUD",
                           detail: String(localized: "Apple's frame-rate overlay in the top-right corner of the window: FPS, frame interval, GPU time, memory (Ctrl+Cmd+P, View menu).")
                               + " " + MetalHUD.restartNote + " " + MetalHUD.crashWarning,
                           now: false, key: .metalHUD)
                }
                Toggle(isOn: $settings.superResolution) {
                    Label2(title: "MetalFX super resolution",
                           detail: !Renderer.superResolutionSupported ? String(localized: "Not supported on this Mac's GPU.")
                               : String(localized: "Apple's MetalFX upscaler sharpens the guest picture when the window has more pixels than the guest (2× on Retina screens, scaled or fullscreen windows) instead of plain scaling.")
                                   + (settings.retinaResolution ? " " + String(localized: "Little to upscale while Retina resolution is on.") : ""),
                           now: true)
                }
                .disabled(!Renderer.superResolutionSupported && !settings.superResolution)
                let modes = LauncherSettings.FrameGeneration.allCases
                VStack(alignment: .leading, spacing: 5) {
                    Label2(title: "Frame generation",
                           detail: String(localized: "SDR DXMT games on macOS 26 or later. 2× uses MetalFX. 4× and 8× use VideoToolbox and may fall back to a lower multiplier based on the screen’s refresh rate."),
                           now: false, key: .frameGeneration)
                    Slider(value: Binding(get: { Double(modes.firstIndex(of: settings.frameGeneration) ?? 0) },
                                          set: { settings.frameGeneration = modes[Int($0.rounded())] }),
                           in: 0...3, step: 1)
                        .accessibilityLabel(Text("Frame generation"))
                        .accessibilityValue(Text(verbatim: settings.frameGeneration.title))
                    HStack {
                        ForEach(modes, id: \.rawValue) { mode in
                            if mode != modes.first { Spacer() }
                            Text(verbatim: mode.title).foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    .accessibilityHidden(true)
                }
            }
        }
    }
}

// MARK: - Mouse

private struct MouseTab: View {
    @EnvironmentObject var settings: LauncherSettings

    private func choice(_ g: LauncherSettings.Game) -> Binding<Int> {
        Binding(get: { g.autoCapture.map { $0 ? 1 : 2 } ?? 0 },
                set: { settings.setAutoCapture($0 == 0 ? nil : $0 == 1, for: g.appid) })
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.autoCaptureGames) {
                    Label2(title: "Capture the mouse in games",
                           detail: String(localized: "While a game has focus, a click captures the pointer (relative motion for mouse-look)."),
                           now: true, key: .autoCaptureGames)
                }
                LabeledContent("Release the mouse") { Text("Ctrl+Option  (Ctrl+Cmd+G toggles)").foregroundStyle(.secondary) }
                Picker(selection: $settings.cursorSize) {
                    ForEach(LauncherSettings.CursorSize.allCases, id: \.self) { size in
                        Text(verbatim: size.title).tag(size)
                    }
                } label: {
                    Label2(title: "SteamOS cursor size", now: false, key: .cursorSize)
                }
                LabeledContent("Steam UI and desktop") {
                    Text("pointer follows the Mac cursor 1:1 (fixed)").foregroundStyle(.secondary)
                }
            }
            Section {
                if settings.games.isEmpty {
                    Text("Games appear here after you play them in SteamOS.")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.games) { g in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: g.name ?? String(localized: "Unknown game"))
                            Text("App ID \(String(g.appid))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: choice(g)) {
                            Text(verbatim: settings.globalAutoCapture ? String(localized: "Default (Auto)") : String(localized: "Default (Off)")).tag(0)
                            Text("Auto").tag(1)
                            Text("Off").tag(2)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button {
                            settings.removeGame(g.appid)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Forget this game")
                    }
                }
            } header: {
                HStack {
                    Text("Per game")
                    Spacer()
                    Applies(now: true)
                }
            }
        }
    }
}

// MARK: - Controller

/// Connected GameController gamepads, updated on connect/disconnect, and the player each one is
/// (GamepadBridge.players).
final class ControllerMonitor: ObservableObject {
    @Published private(set) var controllers: [GCController] = []
    @Published private(set) var players: [ObjectIdentifier: Int] = [:]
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

    private func reload() {
        controllers = GamepadBridge.connected
        players = GamepadBridge.players
    }
}

private struct ControllerTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var monitor = ControllerMonitor()

    var body: some View {
        Form {
            Section {
                if context.showsInputMonitoringWarning {
                    VStack(alignment: .leading, spacing: 8) {
                        SizeWarning(text: String(localized: "This controller needs Input Monitoring to pass through as itself. Enable FX Steam Launcher in Mac System Settings › Privacy & Security › Input Monitoring. If access is already enabled but the controller is still unavailable, restart the launcher."))
                        Button(String(localized: "Mac Input Monitoring Settings…")) {
                            context.requestInputMonitoring?()
                            openInputMonitoringSettings()
                        }
                    }
                }
                Toggle(isOn: $settings.virtualPad) {
                    Label2(title: "Virtual controller",
                           detail: String(localized: "SteamOS gets a gamepad while a controller is connected."),
                           now: true, key: .virtualPad)
                }
                Picker(selection: $settings.padType) {
                    Text("Automatic").tag(LauncherSettings.PadType.auto)
                    Text("Xbox 360 controller").tag(LauncherSettings.PadType.xbox360)
                    Text("DualSense").tag(LauncherSettings.PadType.dualSense)
                    Text("DualShock 4").tag(LauncherSettings.PadType.dualShock4)
                    Text("Steam Controller").tag(LauncherSettings.PadType.steamController)
                } label: {
                    Label2(title: "Appears in SteamOS as",
                           detail: String(localized: "Button glyphs and layout in Steam. Automatic: the same kind as the controller that drives it (DualSense, DualShock 4, else Xbox 360); a Steam Controller goes to SteamOS as itself. Steam Controller: only a Steam Controller (Bluetooth or its Puck) is passed through as itself, with trackpads, gyro and back buttons; other controllers appear as Xbox 360. Buttons, sticks, triggers and rumble (no touchpad, gyro or lightbar unless a DualSense is passed through). Automatic also passes generic HID joysticks and gamepads unsupported by macOS through as themselves, on a free HID-capable player. They yield to GameController controllers; multi-axis devices are not matched. Turn off Virtual controller to disable this; configure their layout and calibration in SteamOS."),
                           now: true, key: .padType)
                }
                .disabled(!settings.virtualPad)
                Toggle(isOn: $settings.dualSensePassthrough) {
                    Label2(title: "Pass a DualSense through",
                           detail: String(localized: "When a DualSense appears as a DualSense, SteamOS gets the controller itself: touchpad, motion sensors, lightbar, mute button and its light, rumble and adaptive triggers, as on a Steam Deck. Swap and deadzone below do not apply to it."),
                           now: true)
                }
                .disabled(!settings.virtualPad)
                Picker(selection: $settings.controllerID) {
                    Text("First connected").tag("")
                    ForEach(monitor.controllers, id: \.self) { c in
                        Text(verbatim: GamepadBridge.displayName(of: c)).tag(GamepadBridge.identifier(of: c))
                    }
                    if !settings.controllerID.isEmpty,
                       !monitor.controllers.contains(where: { GamepadBridge.identifier(of: $0) == settings.controllerID }) {
                        Text("\(settings.controllerID.replacingOccurrences(of: "|", with: " · ")) (not connected)")
                            .tag(settings.controllerID)
                    }
                } label: {
                    Label2(title: "Controller that drives it", now: true)
                }
                Toggle(isOn: $settings.additionalPads) {
                    Label2(title: "Additional controllers",
                           detail: String(localized: "Further connected controllers are players 2 to 4 in SteamOS, each with a gamepad of its own, for local co-op. A player keeps their controller until it disconnects. Off: only one controller is used."),
                           now: true)
                }
                .disabled(!settings.virtualPad)
                Toggle(isOn: $settings.swapABXY) {
                    Label2(title: "Swap A/B and X/Y", detail: String(localized: "For Nintendo-style button layouts."), now: true)
                }
                VStack(alignment: .leading) {
                    HStack {
                        Label2(title: "Stick deadzone", now: true)
                        Spacer()
                        Text(verbatim: "\(settings.stickDeadzone) %").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(get: { Double(settings.stickDeadzone) },
                                          set: { settings.stickDeadzone = Int($0.rounded()) }), in: 0...30, step: 1)
                }
            }
            Section {
                if monitor.controllers.isEmpty {
                    Text("No controller connected. Pair one in System Settings › Bluetooth or plug it in via USB.")
                        .foregroundStyle(.secondary)
                }
                ForEach(monitor.controllers, id: \.self) { c in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: GamepadBridge.displayName(of: c)).font(.headline)
                            if context.vmHasPad, let player = monitor.players[ObjectIdentifier(c)] {
                                Text("Player \(player)").font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                            Spacer()
                            if let b = c.battery {
                                Text(verbatim: "\(Int(b.batteryLevel * 100)) %").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let pad = c.extendedGamepad { PadTestView(pad: pad) }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                HStack {
                    Text("Connected controllers — live input test")
                    Spacer()
                    Applies(now: true)
                }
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
            HStack(alignment: .center, spacing: 18) {
                StickView(x: pad.leftThumbstick.xAxis.value, y: pad.leftThumbstick.yAxis.value,
                          pressed: pad.leftThumbstickButton?.isPressed ?? false, label: "L")
                VStack(spacing: 4) {
                    TriggerView(label: "LT", value: pad.leftTrigger.value)
                    TriggerView(label: "RT", value: pad.rightTrigger.value)
                }
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Dot("LB", pad.leftShoulder.isPressed); Dot("RB", pad.rightShoulder.isPressed)
                    }
                    HStack(spacing: 4) {
                        Dot("◀︎", pad.dpad.left.isPressed); Dot("▲", pad.dpad.up.isPressed)
                        Dot("▼", pad.dpad.down.isPressed); Dot("▶︎", pad.dpad.right.isPressed)
                    }
                    HStack(spacing: 4) {
                        Dot("View", pad.buttonOptions?.isPressed ?? false); Dot("Home", pad.buttonHome?.isPressed ?? false)
                        Dot("Menu", pad.buttonMenu.isPressed)
                    }
                }
                VStack(spacing: 2) {
                    Dot("Y", pad.buttonY.isPressed)
                    HStack(spacing: 2) { Dot("X", pad.buttonX.isPressed); Dot("B", pad.buttonB.isPressed) }
                    Dot("A", pad.buttonA.isPressed)
                }
                StickView(x: pad.rightThumbstick.xAxis.value, y: pad.rightThumbstick.yAxis.value,
                          pressed: pad.rightThumbstickButton?.isPressed ?? false, label: "R")
            }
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
            .font(.system(size: 9, weight: .semibold))
            .frame(minWidth: 18, minHeight: 16)
            .padding(.horizontal, 2)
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
            Section {
                Toggle(isOn: $settings.soundEnabled) {
                    Label2(title: "Sound", detail: String(localized: "Guest audio device (virtio-snd → CoreAudio)."),
                           now: false, key: .soundEnabled)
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
                    Label2(title: "Output device", detail: String(localized: "System default follows changes in macOS."), now: true)
                }
                .disabled(!probe.canSelectDevice)
                VStack(alignment: .leading) {
                    HStack {
                        Label2(title: "Volume", detail: String(localized: "On top of the guest's own volume."), now: true)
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
                Toggle(isOn: $settings.soundMute) { Label2(title: "Mute", now: true) }
                    .disabled(!probe.canSetVolume)
                Picker(selection: $settings.soundLatency) {
                    Text("Low (10 ms)").tag(LauncherSettings.Latency.low)
                    Text("Normal (20 ms)").tag(LauncherSettings.Latency.normal)
                    Text("Safe (60 ms)").tag(LauncherSettings.Latency.safe)
                } label: {
                    Label2(title: "Buffer", detail: String(localized: "Lower = less latency; Safe avoids crackling under load."), now: true)
                }
                .disabled(!probe.canSetBuffer)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let p = liveProblem {
                        Label { Text(verbatim: p) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("Microphone: the guest records from the macOS default input; macOS asks for permission the first time.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Shaders

/// Shader compilation (the card, asynchronous compiles) and the shader store: its size, what it
/// holds by game and by graphics path, clearing all of it or one game's share.
private struct ShadersTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @State private var stats = ShaderStore.Stats()
    @State private var apps: [(app: Int, usage: ShaderStore.Usage)] = []
    @State private var paths: [(namespace: String, usage: ShaderStore.Usage)] = []
    @State private var confirmClear = false
    @State private var clearApp: Int?
    @State private var clearing = false
    @State private var clearFailed = false

    private func clear(app: Int?) {
        clearing = true
        Task {
            // The writer may need to wait for another launcher's SQLite transaction.
            let ok = await Task.detached { ShaderStore.clear(app: app) }.value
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
                    Label2(title: "Show indicator while shaders compile",
                           detail: String(localized: "\"Compiling shaders…\" card in the upper left with its progress (compiled/total, %), while the KosmicKrisp driver compiles new shaders (first runs, new areas)."),
                           now: true)
                }
                Toggle(isOn: $settings.shaderCompilesBackground) {
                    Label2(title: "Include background pre-compilation",
                           detail: String(localized: "The card also counts shaders compiled ahead of time: Steam's shader pre-caching for installed games, and windows not on screen. Off: only shaders the screen is waiting for."),
                           now: true)
                }
                .disabled(!settings.showShaderCompiles)
                Toggle(isOn: $settings.asyncShaderCompile) {
                    Label2(title: "Compile shaders without stopping the game",
                           detail: String(localized: "With KosmicKrisp, a draw whose shader is still compiling is left out of that frame instead of SteamOS waiting for it: no freezes, but an object or effect can be missing for a moment. Off: every draw waits, and a game's first run freezes while it compiles."),
                           now: false, key: .asyncShaderCompile)
                }
            }
            Section {
                Picker(selection: $settings.shaderCacheGiB) {
                    ForEach(ShaderStore.budgetChoices, id: \.self) { gb in Text("\(gb) GB").tag(gb) }
                } label: {
                    Label2(title: "Shader cache size",
                           detail: String(localized: "Shaders every game and graphics path compiled, kept between starts so a game does not compile them again. When it is full, the ones used least recently go first."),
                           now: true, key: .shaderCacheGiB)
                }
                if ShaderStore.isOpen {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(min(stats.bytes, stats.budget)), total: Double(max(stats.budget, 1)))
                        Text(verbatim: String(localized: "\(ShaderStore.displaySize(stats.bytes)) of \(ShaderStore.displaySize(stats.budget)) used by \(stats.entries) shaders"))
                            .font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: String(localized: "This session: \(stats.hits) found in the cache, \(stats.misses) not, \(stats.evicted) removed to make room"))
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
                            Text(verbatim: gameTitle(row.app)).lineLimit(1).truncationMode(.tail)
                            Spacer()
                            share(row.usage)
                            Button("Clear") { clearApp = row.app }
                                .disabled(clearing)
                        }
                    }
                } header: {
                    Text("By game")
                } footer: {
                    Text("A shader belongs to the game that used it last.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !paths.isEmpty {
                Section {
                    ForEach(paths, id: \.namespace) { row in
                        HStack {
                            Text(verbatim: pathTitle(row.namespace))
                            Spacer()
                            share(row.usage)
                        }
                    }
                } header: {
                    Text("By graphics path")
                }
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
            Button("Clear", role: .destructive) { clear(app: nil) }
        } message: {
            Text("Games compile their shaders again when they need them.")
        }
        .confirmationDialog(Text(verbatim: String(localized: "Clear the shaders of \(clearApp.map(gameTitle) ?? "")?")),
                            isPresented: Binding(get: { clearApp != nil }, set: { if !$0 { clearApp = nil } })) {
            Button("Clear", role: .destructive) {
                if let app = clearApp { clear(app: app) }
                clearApp = nil
            }
        } message: {
            Text("It compiles them again when it needs them.")
        }
        .alert("Couldn't clear the shader cache. Try again.", isPresented: $clearFailed) {}
    }
}

// MARK: - Advanced

private struct AdvancedTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @State private var confirmReset = false
    @StateObject private var password = GuestPasswordModel()
    /// The mount point as typed; saved on submit or focus loss, only when valid (never a prefix of it).
    @State private var mountText = ""
    @FocusState private var mountFocused: Bool
    static let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    static let maxGiB = max(4, Int(ProcessInfo.processInfo.physicalMemory >> 30) - 4)
    static let host = VMSizing.Host.current
    static let autoCPUs = VMSizing.autoCPUs(host)
    static let autoGiB = VMSizing.autoMemMiB(host) / 1024

    /// The disk the next start boots (its generated SSH password is shown): Settings value, else
    /// the running VM's disk, else the default location.
    private var nextDisk: String? {
        settings.diskImage.isEmpty ? (context.diskPath ?? AppBundle.defaultDisk()) : settings.diskImage
    }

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

    /// The executor library the next start offers (bundled unless chosen) and whether it loads.
    private var wmtrStatus: (String, Bool) {
        let path = LauncherSettings.Wmtr.path(for: settings.wmtrLibrary)
        let shown = settings.wmtrLibrary.isEmpty
            ? String(localized: "Bundled: \(LauncherSettings.Wmtr.bundledLibrary)")
            : (settings.wmtrLibrary as NSString).abbreviatingWithTildeInPath
        guard let reason = LauncherSettings.Wmtr.localizedUnavailableReason(path) else { return (shown, true) }
        return (String(localized: "\(shown): \(reason); SteamOS gets no wmtr channel."), false)
    }

    var body: some View {
        Form {
            Section {
                Picker(selection: Binding(get: { settings.cpus == 0 },
                                          set: { settings.cpus = $0 ? 0 : min(AdvancedTab.maxCPUs, AdvancedTab.autoCPUs) })) {
                    Text("Automatic (\(AdvancedTab.autoCPUs) for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Virtual CPUs", detail: String(localized: "Automatic: one per performance core of this Mac (2 to 8)."),
                           now: false, key: .cpus)
                }
                if settings.cpus > 0 {
                    Stepper(value: intBinding($settings.cpus, 1...AdvancedTab.maxCPUs), in: 1...AdvancedTab.maxCPUs) {
                        HStack {
                            Text("Custom vCPUs")
                            Spacer()
                            Text(verbatim: "\(settings.cpus)").monospacedDigit()
                        }
                    }
                    if let warning = VMSizing.cpuWarning(cpus: settings.cpus, host: AdvancedTab.host) {
                        SizeWarning(text: warning)
                    }
                }
                Picker(selection: Binding(get: { settings.memMiB == 0 },
                                          set: { settings.memMiB = $0 ? 0 : min(AdvancedTab.maxGiB, AdvancedTab.autoGiB) * 1024 })) {
                    Text("Automatic (\(AdvancedTab.autoGiB) GB for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Memory", detail: String(localized: "Automatic: half of this Mac's RAM (4 to 16 GB). The Mac's GPU memory comes from the same RAM, so the rest stays with macOS and the games' graphics."),
                           now: false, key: .memMiB)
                }
                Text("GPU budget: \(VMSizing.gpuBudgetMiB(memMiB: settings.memMiB > 0 ? settings.memMiB : AdvancedTab.autoGiB * 1024, host: AdvancedTab.host)) MiB. macOS and driver reserve: \(VMSizing.hostReserveMiB(AdvancedTab.host)) MiB.")
                    .font(.caption).foregroundStyle(.secondary)
                if settings.memMiB > 0 {
                    Stepper(value: Binding(get: { settings.memMiB / 1024 },
                                           set: { settings.memMiB = min(AdvancedTab.maxGiB, max(2, $0)) * 1024 }),
                            in: 2...AdvancedTab.maxGiB) {
                        HStack {
                            Text("Custom memory")
                            Spacer()
                            Text("\(settings.memMiB / 1024) GB").monospacedDigit()
                        }
                    }
                    if let warning = VMSizing.memWarning(memMiB: settings.memMiB, host: AdvancedTab.host) {
                        SizeWarning(text: warning)
                    }
                }
            }
            Section {
                Toggle(isOn: Binding(get: { settings.sshEnabled }, set: { on in
                    settings.sshEnabled = on
                    if on { password.ensure() }
                })) {
                    Label2(title: "Enable SSH", detail: String(localized: "Off: no port on the Mac and sshd masked in SteamOS. Turning it on generates a password for the user steamos (kept on, but unused, when SSH is off)."),
                           now: false, key: .sshEnabled)
                }
                HStack {
                    Label2(title: "SSH port", now: false, key: .sshPort)
                    Spacer()
                    TextField("", value: Binding(get: { settings.sshPort },
                                                 set: { if (1024...65535).contains($0) { settings.sshPort = $0 } }),
                              format: .number.grouping(.never))
                        .frame(width: 70).multilineTextAlignment(.trailing)
                }
                .disabled(!settings.sshEnabled)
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
                Toggle(isOn: $settings.network) {
                    Label2(title: "Network", detail: String(localized: "Off: no virtio-net / gvproxy (offline guest, also no SSH)."),
                           now: false, key: .network)
                }
                Toggle(isOn: $settings.lanRemotePlay) {
                    Label2(title: "LAN Remote Play",
                           detail: String(localized: "Let Steam Link discover this VM on the same subnet. Opens UDP 27031–27036 and TCP 27036–27037 on the Mac. Allow Local Network access; quit Mac Steam if it uses these ports."),
                           now: false, key: .lanRemotePlay)
                }
                .disabled(!settings.network)
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Disk image", detail: String(localized: "SteamOS raw GPT disk, used in place (never copied). If Steam reports not enough space, Grow Disk… adds room for games without recreating it. Shrink Disk… lowers home capacity when used space fits (one-shot boot to shrink ext4, then GPT/truncate). After uninstalling games, Reclaim Disk Space… can reduce the image's allocated size only on APFS (capacity stays the same). Clones and snapshots may retain space on the Mac. Free space on the Mac does not automatically increase SteamOS's capacity."),
                           now: false, key: .diskImage)
                    HStack {
                        Text(verbatim: diskStatus.0)
                            .font(.callout).foregroundStyle(diskStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                    }
                    HStack {
                        Spacer()
                        Button("Create New Disk…") { CreateDiskWindowController.show(settings: settings) }
                        Button("Grow Disk…") { growDisk() }.disabled(nextDisk == nil)
                        Button("Shrink Disk…") { shrinkDisk() }.disabled(nextDisk == nil)
                        Button("Use Existing Disk…") { chooseDisk() }
                        Button("Use Default") { settings.diskImage = "" }.disabled(settings.diskImage.isEmpty)
                    }
                    HStack {
                        Spacer()
                        Button("Reclaim Disk Space…") { reclaimDiskSpace() }
                            .disabled(context.compactDisk == nil || context.diskPath == nil || context.diskPath != nextDisk)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Shared folder",
                           detail: String(localized: "A Mac folder SteamOS reads and writes in place (virtio-fs, no copy), mounted at the path below on every boot. Games stored there load at the Mac disk's speed. Security: virtio-fs does not confine SteamOS to this folder; with a share set, root in SteamOS can potentially read anything your Mac user can. Share only with a SteamOS you trust."),
                           now: false, key: .sharedFolder)
                    HStack {
                        Text(verbatim: shareStatus.0)
                            .font(.callout).foregroundStyle(shareStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button("Choose Folder…") { chooseSharedFolder() }
                        Button("None") { settings.sharedFolder = "" }.disabled(settings.sharedFolder.isEmpty)
                    }
                    Toggle(isOn: $settings.sharedLibrary) {
                        Label2(title: "Use as a Steam library",
                               detail: String(localized: "Creates SteamLibrary in the shared folder on the next start and adds it to Steam once per path, so you can remove it later in Steam. Proton requires symbolic link support: APFS is recommended; exFAT is unsupported. Shares without symbolic link support are not registered automatically."),
                               now: false, key: .sharedLibrary)
                    }
                    .disabled(settings.sharedFolder.isEmpty)
                    HStack {
                        Label2(title: "Mount point in SteamOS",
                               detail: String(localized: "A new subdirectory of /home/steamos/ (letters, digits, / _ . -). Saved when you press Return or leave the field."),
                               now: false, key: .sharedMount)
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
                    .disabled(settings.sharedFolder.isEmpty)
                }
                Picker(selection: $settings.steamClient) {
                    ForEach(LauncherSettings.SteamClient.allCases) { Text(verbatim: SteamClientPicker.itemTitle($0)).tag($0) }
                } label: {
                    Label2(title: "Steam client",
                           detail: settings.steamClient.detail + " " + LauncherSettings.SteamClient.switchNote,
                           now: false, key: .steamClient)
                }
                Picker(selection: $settings.vulkanDriver) {
                    ForEach(LauncherSettings.VulkanDriver.allCases) { d in
                        Text(verbatim: d.title).tag(d)
                            .disabled(d.unavailableReason != nil && d != settings.vulkanDriver)
                    }
                } label: {
                    Label2(title: "Vulkan driver",
                           detail: settings.vulkanDriver.detail + " " + LauncherSettings.VulkanDriver.switchNote
                               + (settings.vulkanDriver.localizedUnavailableReason.map {
                                   " " + String(localized: "Not available here: \($0); MoltenVK is used.") } ?? ""),
                           now: false, key: .vulkanDriver)
                }
            }
            Section {
                Toggle(isOn: $settings.wmtr) {
                    Label2(title: "Allow DXMT (D3D11 on the Mac's Metal)",
                           detail: GameProfile.securityText,
                           now: false, key: .wmtr, experimental: true)
                }
                if settings.wmtr {
                    VStack(alignment: .leading, spacing: 6) {
                        Label2(title: "Executor library",
                               detail: String(localized: "The bundled libwmtr_host.dylib runs DXMT's Metal calls on the Mac. Choose another executor library only if you trust it."),
                               now: false, key: .wmtrLibrary)
                        HStack {
                            Text(verbatim: wmtrStatus.0)
                                .font(.callout).foregroundStyle(wmtrStatus.1 ? Color.secondary : Color.red)
                                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                        }
                        HStack {
                            Spacer()
                            Button("Choose Library…") { chooseWmtrLibrary() }
                            Button("Use Bundled") { settings.wmtrLibrary = "" }.disabled(settings.wmtrLibrary.isEmpty)
                        }
                    }
                }
            }
            Section {
                Toggle(isOn: Binding(get: { settings.gptk }, set: { enabled in
                    if enabled && !GPTK.validFramework(settings.gptkFramework) {
                        chooseGPTK()
                    } else {
                        settings.gptk = enabled
                    }
                })) {
                    Label2(title: "Allow GPTK (D3D11 and D3D12)",
                           detail: String(localized: "Requires Rosetta and your own D3DMetal.framework from Apple. After restarting the VM, select SteamMac D3DMetal in the game’s Steam compatibility settings. Only enable this for a trusted VM: games send graphics commands to a process on your Mac."),
                           now: false, key: .gptk, experimental: true)
                }
                if settings.gptk {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: (settings.gptkFramework as NSString).abbreviatingWithTildeInPath)
                                .font(.callout).foregroundStyle(.secondary)
                                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                            Button("Choose Framework…") { chooseGPTK() }
                        }
                        if let reason = GPTK(framework: settings.gptkFramework).unavailableReason {
                            Text("GPTK will stay off. \(reason)").font(.caption).foregroundStyle(.red)
                        } else {
                            Text("Requires Proton 11.0 (ARM64). GPTK uses a separate prefix. Back up local saves before switching.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Reset All Settings…", role: .destructive) { confirmReset = true }
                }
            }
        }
        .onAppear { password.load(disk: nextDisk) }
        .onChange(of: settings.diskImage) { password.load(disk: nextDisk) }
        .confirmationDialog("Reset all FX Steam Launcher settings to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { settings.resetAll() }
        } message: {
            Text("Per-game mouse settings and the chosen disk image are forgotten too.")
        }
    }

    private func growDisk() {
        guard let path = nextDisk else { return }
        do {
            let table = try GPT.read(path: path)
            guard let home = table.entries.last, home.name == "home" else { throw OptionError("not a SteamOS disk", localized: String(localized: "not a SteamOS disk")) }
            let current = Double(home.sectors * 512) / Double(1 << 30)
            let alert = NSAlert()
            alert.messageText = String(localized: "Grow SteamOS Disk")
            let running = context.diskPath == path && context.restart != nil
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
                context.restart?()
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
