import AppKit
import SwiftUI

/// SteamOS setup assistant. First run: Welcome (install SteamOS or use an existing disk) → Set Up
/// → License → Install → ready; Settings > Advanced "Create New Disk…" starts at Set Up. Set Up
/// keeps the essentials in view (location with the space it needs, Steam client, crash reports)
/// and folds the branch, home size and password under Advanced. License has Valve's agreements
/// (SteamOSLicense: Install stays disabled until they are accepted). Install runs DiskCreator
/// with its phase, progress, time left, stop and resume (a stopped or failed run keeps the
/// downloaded chunks; Resume continues from there).
final class CreateDiskModel: ObservableObject {
    enum Step: Int, CaseIterable {
        case welcome, setup, license, install

        var title: String {
            switch self {
            case .welcome: String(localized: "Welcome")
            case .setup: String(localized: "Set Up")
            case .license: String(localized: "License")
            case .install: String(localized: "Installation")
            }
        }
    }

    /// Install's phases, from DiskCreator's stages.
    enum Phase: Int, CaseIterable {
        case prepare, download, write, finish

        /// DiskCreator's stages that make up the phase.
        var stages: [String] {
            switch self {
            case .prepare: ["meta", "download", "verify"]
            case .download: ["reconstruct"]
            case .write: ["write"]
            case .finish: ["payload"]
            }
        }

        init(stage: String) {
            switch stage {
            case "reconstruct": self = .download
            case "write": self = .write
            case "payload": self = .finish
            default: self = .prepare
            }
        }

        var title: String {
            switch self {
            case .prepare: String(localized: "Preparing")
            case .download: String(localized: "Downloading")
            case .write: String(localized: "Writing")
            case .finish: String(localized: "Finishing")
            }
        }
    }

    @Published var step: Step
    @Published var path: String
    @Published var branch: String
    @Published var homeGiB = DiskLayout.defaultHomeGiB
    /// Empty = no password (release default; Settings > Advanced "Enable SSH" sets one later).
    @Published var password = AppBundle.releaseDefaults ? "" : "steamos"
    @Published private(set) var running = false
    @Published private(set) var status: DiskCreator.Status?
    @Published private(set) var error: String?
    @Published private(set) var interrupted = false
    @Published private(set) var result: DiskCreator.Result?
    /// The disk is written (or, for --selftest-settings captures, shown as written).
    @Published private(set) var done = false
    /// Estimated seconds left, once the progress rate is known.
    @Published private(set) var remaining: TimeInterval?
    /// The checkbox; starts checked once the current agreement was accepted (SteamOSLicense).
    @Published var licenseAccepted: Bool
    let settings: LauncherSettings
    /// First run: the Welcome step comes first and the window ends by starting SteamOS.
    let firstRun: Bool
    var onFinish: ((DiskCreator.Result) -> Void)?
    private var creator: DiskCreator?
    /// (time, fraction) of the last 30 s, for `remaining`.
    private var samples: [(Date, Double)] = []

    init(settings: LauncherSettings, firstRun: Bool = false) {
        self.settings = settings
        self.firstRun = firstRun
        step = firstRun ? .welcome : .setup
        branch = settings.steamosBranch
        licenseAccepted = SteamOSLicense.acceptedAt(settings) != nil
        path = CreateDiskModel.freePath(DiskCreator.defaultPath)
    }

    var steps: [Step] { firstRun ? Step.allCases : [.setup, .license, .install] }

    /// `steamos.img`, else `steamos-2.img`, … (an existing disk is never overwritten).
    static func freePath(_ p: String) -> String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: p) else { return p }
        let base = (p as NSString).deletingPathExtension, ext = (p as NSString).pathExtension
        for i in 2... where !fm.fileExists(atPath: "\(base)-\(i).\(ext)") { return "\(base)-\(i).\(ext)" }
        return p
    }

    var pathExists: Bool { FileManager.default.fileExists(atPath: path) }

    /// Peak use while the disk is created: the rootfs, its download cache and the sparse disk.
    /// DiskCreator's preflight asks for about this much (README, manual/building.md), so the
    /// warning shows before an install that would fail.
    static let neededBytes: Int64 = 27_000_000_000

    /// Free and total bytes of the volume the disk would be written to.
    var volumeSpace: (free: Int64, total: Int64)? {
        var dir = (path as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: dir) && dir != "/" { dir = (dir as NSString).deletingLastPathComponent }
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: dir),
              let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value,
              let total = (attrs[.systemSize] as? NSNumber)?.int64Value, total > 0 else { return nil }
        return (free, total)
    }

    var freeSpace: String {
        guard let free = volumeSpace?.free else { return "" }
        let gigabytes = String(format: "%.0f", Double(free) / 1e9)
        return String(localized: "\(gigabytes) GB free there; about 27 GB are needed while the disk is created. The disk is sparse and grows as you install games.")
    }

    var phase: Phase { done ? .finish : Phase(stage: status?.stage ?? "") }

    /// Progress within the current phase, 0...1. Preparing spans DiskCreator's meta, download and
    /// verify stages, so its bar runs once across all three instead of restarting at each.
    var phaseFraction: Double {
        if done { return 1 }
        guard let status else { return 0 }
        return Self.phaseFraction(phase, overall: status.fraction)
    }

    static func phaseFraction(_ phase: Phase, overall: Double) -> Double {
        let r = DiskCreator.overallRange(stages: phase.stages)
        return r.upperBound > r.lowerBound ? max(0, min(1, (overall - r.lowerBound) / (r.upperBound - r.lowerBound))) : 0
    }

    /// --selftest-settings: Preparing's bar never goes back while meta, download and verify run.
    static func phaseSelfCheck() -> [String] {
        let creatorStages: [(String, Double)] = [("meta", 0), ("meta", 1), ("download", 0), ("download", 0.5),
                                                 ("download", 1), ("verify", 0), ("verify", 1)]
        var last = -1.0
        for (stage, f) in creatorStages {
            let v = phaseFraction(Phase(stage: stage), overall: DiskCreator.overallFraction(stage: stage, f))
            if v < last { return ["setup assistant: Preparing bar went back at \(stage) \(f): \(last) -> \(v)"] }
            last = v
        }
        return last == 1 ? [] : ["setup assistant: Preparing bar ends at \(last), not 1"]
    }

    func start() {
        guard !running, licenseAccepted else { return }
        SteamOSLicense.accept(settings, via: "SteamOS setup assistant")
        settings.steamosBranch = branch
        error = nil
        interrupted = false
        running = true
        step = .install
        samples = []
        remaining = nil
        let c = DiskCreator()
        creator = c
        c.onStatus = { [weak self] s in DispatchQueue.main.async { self?.record(s) } }
        let request = DiskCreator.Request(path: path, branch: branch, homeGiB: homeGiB,
                                          password: password.isEmpty ? nil : password)
        log("create-disk (UI): \(request.path) branch \(request.branch) home \(request.homeGiB) GiB")
        Thread {
            let outcome: Swift.Result<DiskCreator.Result, Error>
            do { outcome = .success(try c.run(request)) } catch { outcome = .failure(error) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.running = false
                self.creator = nil
                self.remaining = nil
                switch outcome {
                case .success(let r):
                    log("create-disk (UI): done: \(r.path) = SteamOS \(r.buildID)")
                    self.result = r
                    self.done = true
                    self.onFinish?(r)
                case .failure(let e as DiskCreator.Cancelled):
                    log("create-disk (UI): \(e)")
                    self.interrupted = true
                case .failure(let e):
                    log("create-disk (UI): error: \(e)")
                    CrashReporting.diskCreationFailed(e, branch: request.branch)
                    self.error = NetworkFailure.localizedMessage(e, server: .valve)
                    self.interrupted = true
                }
            }
        }.start()
    }

    func cancel() { creator?.cancel() }

    private func record(_ s: DiskCreator.Status) {
        status = s
        let now = Date()
        samples.append((now, s.fraction))
        samples.removeAll { now.timeIntervalSince($0.0) > 30 }
        guard let first = samples.first, now.timeIntervalSince(first.0) >= 8, s.fraction > first.1, s.fraction > 0.02 else {
            if samples.count < 2 { remaining = nil }
            return
        }
        remaining = (1 - s.fraction) / ((s.fraction - first.1) / now.timeIntervalSince(first.0))
    }

    /// --selftest-settings: show a step with a made-up status, no download.
    func preview(step: Step, status: DiskCreator.Status? = nil, remaining: TimeInterval? = nil, running: Bool = false,
                 done: Bool = false) {
        self.step = step
        self.running = running
        self.status = status
        self.remaining = remaining
        self.done = done
    }
}

// MARK: - Look

/// Steam's palette, shared with the boot overlay (OverlayView).
private enum Palette {
    static let accent = Color(rgb: 0x1a9fff)
    static let accentSoft = Color(rgb: 0x66c0f4)
    static let top = Color(rgb: 0x1b2029)
    static let bottom = Color(rgb: 0x0c0e13)
    static let card = Color.white.opacity(0.055)
    static let cardHover = Color.white.opacity(0.09)
    static let hairline = Color.white.opacity(0.09)
}

private extension Color {
    init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 0xff) / 255, green: Double((rgb >> 8) & 0xff) / 255,
                  blue: Double(rgb & 0xff) / 255)
    }
}

private struct SetupBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Palette.top, Palette.bottom], startPoint: .top, endPoint: .bottom)
            RadialGradient(colors: [Palette.accentSoft.opacity(0.16), .clear], center: UnitPoint(x: 0.5, y: -0.05),
                           startRadius: 0, endRadius: 440)
        }
        .ignoresSafeArea()
    }
}

/// Step title and one line of explanation.
private struct StepHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 6) {
            Text(verbatim: title).font(.system(size: 24, weight: .semibold))
            Text(verbatim: subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 460)
    }
}

private struct StepIndicator: View {
    let steps: [CreateDiskModel.Step]
    let current: CreateDiskModel.Step
    /// The disk is written: every step is checked.
    var finished = false

    private func isDone(_ s: CreateDiskModel.Step) -> Bool { finished || s.rawValue < current.rawValue }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.element) { i, s in
                if i > 0 { Rectangle().fill(Palette.hairline).frame(width: 20, height: 1) }
                HStack(spacing: 6) {
                    ZStack {
                        Circle().fill(s.rawValue <= current.rawValue ? Palette.accent : Color.white.opacity(0.1))
                        if isDone(s) {
                            Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy))
                        } else {
                            Text(verbatim: "\(i + 1)").font(.system(size: 10, weight: .semibold)).monospacedDigit()
                        }
                    }
                    .frame(width: 18, height: 18)
                    .foregroundStyle(s.rawValue <= current.rawValue ? Color.white : Color.secondary)
                    Text(verbatim: s.title)
                        .font(.system(size: 12, weight: s == current ? .semibold : .regular))
                        .foregroundStyle(s == current ? Color.primary : Color.secondary)
                }
            }
        }
    }
}

/// A big clickable row (Welcome's two ways to get a disk).
private struct ChoiceCard: View {
    let symbol: String
    let title: String
    let detail: String
    var badge: String?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Palette.accentSoft)
                    .frame(width: 42, height: 42)
                    .background(Palette.accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(verbatim: title).font(.system(size: 14.5, weight: .semibold))
                        if let badge {
                            Text(verbatim: badge)
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Palette.accent.opacity(0.2), in: Capsule())
                                .foregroundStyle(Palette.accentSoft)
                        }
                    }
                    Text(verbatim: detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hover ? Palette.cardHover : Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(hover ? 0.18 : 0.08)))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// The footer's main action: Steam blue whether or not the window is key.
private struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(Color.white.opacity(enabled ? 1 : 0.45))
            .padding(.horizontal, 20).frame(height: 34)
            .background(Capsule().fill(enabled ? Palette.accent : Color.white.opacity(0.1)))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Capsule())
    }
}

/// Rounded bar: `fraction` filled with Steam's blue.
private struct ProgressBar: View {
    let fraction: Double
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.09))
                Capsule()
                    .fill(LinearGradient(colors: [Palette.accent, Palette.accentSoft], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, g.size.width * max(0, min(1, fraction))))
                    .opacity(fraction > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .animation(.easeOut(duration: 0.35), value: fraction)
    }
}

// MARK: - Steps

private struct WelcomeStep: View {
    @ObservedObject var model: CreateDiskModel
    let chooseExisting: () -> Void
    @State private var showLooked = false

    /// The app icon, when running from the .app (a bare dev binary would show a generic icon).
    private static var appIcon: NSImage? { Bundle.main.bundlePath.hasSuffix(".app") ? NSApp.applicationIconImage : nil }

    var body: some View {
        VStack(spacing: 18) {
            Group {
                if let icon = Self.appIcon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(Palette.accentSoft)
                        .frame(width: 84, height: 84)
                        .background(Palette.accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
            .frame(width: 84, height: 84)
            .shadow(color: Palette.accent.opacity(0.35), radius: 24, y: 6)
            StepHeader(title: String(localized: "Welcome to FX Steam Launcher"),
                       subtitle: String(localized: "Play your Steam library on Valve's SteamOS, running in a lightweight virtual machine on your Mac. First, it needs a SteamOS disk."))
            if !model.settings.diskImage.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: (model.settings.diskImage as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: AppBundle.invalidDiskMessage).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            VStack(spacing: 10) {
                ChoiceCard(symbol: "arrow.down.circle.fill", title: String(localized: "Install SteamOS"),
                           detail: String(localized: "Downloads the official image from Valve (about 4.5 GB) and checks its signature."),
                           badge: String(localized: "Recommended")) {
                    withAnimation(.easeInOut(duration: 0.25)) { model.step = .setup }
                }
                ChoiceCard(symbol: "externaldrive.fill", title: String(localized: "Use an Existing Disk"),
                           detail: String(localized: "Choose a SteamOS disk image you already have. It is used in place, never copied."),
                           action: chooseExisting)
            }
            DisclosureGroup(isExpanded: $showLooked) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(AppBundle.defaultDiskCandidates(), id: \.self) {
                        Text(verbatim: ($0 as NSString).abbreviatingWithTildeInPath).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            } label: {
                Text("Where FX Steam Launcher looked for a disk")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
        }
    }
}

private struct SetupStep: View {
    @ObservedObject var model: CreateDiskModel
    @State private var showAdvanced = false

    var body: some View {
        VStack(spacing: 14) {
            StepHeader(title: String(localized: "Set Up SteamOS"),
                       subtitle: String(localized: "The defaults suit most Macs. Everything except the location can be changed later in Settings."))
            Form {
                Section {
                    HStack {
                        Text("Location")
                        Spacer()
                        Text(verbatim: (model.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(model.pathExists ? Color.red : Color.secondary)
                        Button("Choose…") { choose() }
                    }
                    storage
                }
                Section {
                    SteamClientPicker(settings: model.settings)
                }
                Section {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        Picker("SteamOS branch", selection: $model.branch) {
                            ForEach(DiskCreator.branches, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Stepper(value: $model.homeGiB, in: 16...2048, step: 16) {
                            HStack {
                                Text("Home partition (games, sparse)")
                                Spacer()
                                Text("\(model.homeGiB) GB").monospacedDigit()
                            }
                        }
                        HStack {
                            Text("Password for user steamos (optional)")
                            Spacer()
                            SecureField("none", text: $model.password).frame(width: 160)
                        }
                    } label: {
                        Text("Advanced")
                    }
                }
                Section {
                    CrashReportsToggle(settings: model.settings, checkbox: true)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
    }

    /// Volume usage: used, then what the new disk needs (blue), then the rest that stays free.
    @ViewBuilder private var storage: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.pathExists {
                Text("A file with this name exists; it is never overwritten. Choose another name.")
                    .font(.caption).foregroundStyle(.red)
            } else if let space = model.volumeSpace {
                let used = Double(space.total - space.free) / Double(space.total)
                let need = min(Double(CreateDiskModel.neededBytes), Double(space.free)) / Double(space.total)
                GeometryReader { g in
                    HStack(spacing: 0) {
                        Rectangle().fill(Color.white.opacity(0.32)).frame(width: g.size.width * used)
                        Rectangle().fill(Palette.accent).frame(width: max(3, g.size.width * need))
                        Rectangle().fill(Color.white.opacity(0.08))
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)
                Text(verbatim: model.freeSpace)
                    .font(.caption)
                    .foregroundStyle(space.free < CreateDiskModel.neededBytes ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func choose() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Location of the new SteamOS disk")
        panel.nameFieldStringValue = (model.path as NSString).lastPathComponent
        panel.directoryURL = URL(fileURLWithPath: (model.path as NSString).deletingLastPathComponent)
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            // NSSavePanel asked about replacing; DiskCreator never replaces: pick a free name instead.
            model.path = CreateDiskModel.freePath(url.path)
        }
    }
}

private struct LicenseStep: View {
    @ObservedObject var model: CreateDiskModel

    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(Palette.accentSoft)
                .frame(width: 84, height: 84)
                .background(Palette.accent.opacity(0.13), in: Circle())
            StepHeader(title: String(localized: "Valve's License"), subtitle: SteamOSLicense.localizedSummary)
            VStack(spacing: 0) {
                agreement("SteamOS End User License Agreement", SteamOSLicense.eulaURL)
                Rectangle().fill(Palette.hairline).frame(height: 1).padding(.leading, 44)
                agreement("Steam Subscriber Agreement", SteamOSLicense.ssaURL)
            }
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
            .frame(maxWidth: 440)
            Toggle(isOn: $model.licenseAccepted) {
                Text("I accept Valve's SteamOS license and the Steam Subscriber Agreement")
            }
            .toggleStyle(.checkbox)
            .disabled(model.running || model.result != nil)
        }
    }

    private func agreement(_ title: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").frame(width: 20).foregroundStyle(.secondary)
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct InstallStep: View {
    @ObservedObject var model: CreateDiskModel

    var body: some View {
        if model.done { finished } else { progress }
    }

    private var progress: some View {
        VStack(spacing: 30) {
            PhaseTracker(current: model.phase)
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: title).font(.system(size: 19, weight: .semibold))
                    Spacer()
                    Text(verbatim: "\(Int((model.phaseFraction * 100).rounded(.down)))%")
                        .font(.system(size: 19, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(Palette.accentSoft)
                }
                ProgressBar(fraction: model.phaseFraction)
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: model.error == nil ? model.status?.localizedDetail ?? "" : "")
                        .monospacedDigit().lineLimit(1)
                    Spacer()
                    if let left = model.remaining, model.running { Text(verbatim: CreateDiskModel.timeLeft(left)) }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(20)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
            if let error = model.error {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                    Text(verbatim: error).font(.system(size: 12)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Label {
                    Text("Downloaded data is kept; creating the disk again continues from there.")
                } icon: {
                    Image(systemName: "arrow.clockwise.circle")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 480)
    }

    private var title: String {
        if model.error != nil { return String(localized: "Failed") }
        if model.interrupted { return String(localized: "Stopped") }
        return model.status?.localizedTitle ?? String(localized: "Starting…")
    }

    private var finished: some View {
        VStack(spacing: 22) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64, weight: .regular))
                .foregroundStyle(.white, Color.green)
                .shadow(color: Color.green.opacity(0.35), radius: 20)
            StepHeader(title: String(localized: "SteamOS Is Ready"),
                       subtitle: model.firstRun
                       ? String(localized: "The first start finishes the setup inside the virtual machine and signs you in to Steam. It takes a few minutes.")
                       : String(localized: "The new disk is used from the next start."))
            if let r = model.result {
                Text(verbatim: "SteamOS \(r.version) · \((r.path as NSString).abbreviatingWithTildeInPath)")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

/// Preparing · Downloading · Writing · Finishing, the current one highlighted.
private struct PhaseTracker: View {
    let current: CreateDiskModel.Phase

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(CreateDiskModel.Phase.allCases, id: \.self) { p in
                VStack(spacing: 8) {
                    ZStack {
                        Circle().fill(p.rawValue < current.rawValue ? Palette.accent
                                      : p == current ? Palette.accent.opacity(0.22) : Color.white.opacity(0.07))
                        if p == current { Circle().strokeBorder(Palette.accent, lineWidth: 2) }
                        Image(systemName: p.rawValue < current.rawValue ? "checkmark" : symbol(p))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(p.rawValue <= current.rawValue ? Color.white : Color.secondary)
                    }
                    .frame(width: 34, height: 34)
                    Text(verbatim: p.title)
                        .font(.system(size: 11.5, weight: p == current ? .semibold : .regular))
                        .foregroundStyle(p == current ? Color.primary : Color.secondary)
                }
                .frame(width: 92)
                if p != CreateDiskModel.Phase.allCases.last {
                    Rectangle()
                        .fill(p.rawValue < current.rawValue ? Palette.accent : Color.white.opacity(0.1))
                        .frame(height: 2).frame(maxWidth: .infinity)
                        .padding(.top, 16)
                }
            }
        }
        .frame(maxWidth: 480)
    }

    private func symbol(_ p: CreateDiskModel.Phase) -> String {
        switch p {
        case .prepare: "checkmark.seal"
        case .download: "arrow.down"
        case .write: "internaldrive"
        case .finish: "flag.checkered"
        }
    }
}

extension CreateDiskModel {
    static func timeLeft(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded(.up))
        return minutes <= 1 ? String(localized: "Less than a minute left") : String(localized: "About \(minutes) min left")
    }
}

// MARK: - Window

private struct CreateDiskView: View {
    @ObservedObject var model: CreateDiskModel
    let chooseExisting: () -> Void
    let close: () -> Void
    let startSteamOS: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            StepIndicator(steps: model.steps, current: model.step, finished: model.done)
                .padding(.top, 34)
                .padding(.bottom, 8)
            Group {
                switch model.step {
                case .welcome: WelcomeStep(model: model, chooseExisting: chooseExisting)
                case .setup: SetupStep(model: model)
                case .license: LicenseStep(model: model)
                case .install: InstallStep(model: model)
                }
            }
            .padding(.horizontal, 40)
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            .id(model.step)
            footer
        }
        .frame(width: 620, height: 680)
        .background(SetupBackground())
        .animation(.easeInOut(duration: 0.25), value: model.step)
        .animation(.easeInOut(duration: 0.25), value: model.done)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            secondaryButton
            Spacer()
            primaryButton
        }
        .controlSize(.large)
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 1) }
    }

    @ViewBuilder private var secondaryButton: some View {
        switch model.step {
        case .welcome:
            Button("Quit") { close() }.keyboardShortcut(.cancelAction)
        case .setup:
            if model.firstRun { Button("Back") { model.step = .welcome } }
            else { Button("Cancel") { close() }.keyboardShortcut(.cancelAction) }
        case .license:
            Button("Back") { model.step = .setup }
        case .install:
            if model.running { Button("Stop") { model.cancel() } }
            else if !model.done { Button("Back") { model.step = .setup } }
        }
    }

    @ViewBuilder private var primaryButton: some View {
        switch model.step {
        case .welcome:
            EmptyView()
        case .setup:
            Button("Continue") { model.step = .license }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.pathExists)
        case .license:
            Button(model.interrupted ? String(localized: "Resume") : String(localized: "Install")) { model.start() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!model.licenseAccepted || model.pathExists)
        case .install:
            if model.done {
                Button(model.firstRun ? String(localized: "Start SteamOS") : String(localized: "Done")) {
                    model.firstRun ? startSteamOS() : close()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(PrimaryButtonStyle())
            } else if !model.running {
                Button(model.error != nil ? String(localized: "Try Again") : String(localized: "Resume")) { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
    }
}

final class CreateDiskWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let model: CreateDiskModel
    private var modal = false
    /// First run: an existing image chosen on the Welcome step.
    private var chosenPath: String?
    private static var current: CreateDiskWindowController?
    /// The non-modal window (Settings > Advanced, --selftest-settings captures).
    static var visibleWindow: NSWindow? { current?.window }

    init(settings: LauncherSettings, firstRun: Bool = false) {
        model = CreateDiskModel(settings: settings, firstRun: firstRun)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 680),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = firstRun ? String(localized: "Welcome to FX Steam Launcher") : String(localized: "Create SteamOS Disk")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: CreateDiskView(
            model: model,
            chooseExisting: { [weak self] in self?.chooseExisting() },
            close: { [weak self] in self?.window.performClose(nil) },
            startSteamOS: { NSApp.stopModal(withCode: .OK) }))
    }

    /// First run: blocks until there is a disk (a new one, or an existing image) and returns its
    /// path and whether to start SteamOS now, or nil when the user quits before there is one. A
    /// disk written before the window was closed (on "SteamOS Is Ready") is kept, not started.
    static func runFirstRun(settings: LauncherSettings) -> (path: String, start: Bool)? {
        let c = CreateDiskWindowController(settings: settings, firstRun: true)
        c.modal = true
        c.window.center()
        let code = NSApp.runModal(for: c.window)
        c.window.orderOut(nil)
        return firstRunOutcome(code: code, written: c.model.result?.path, chosen: c.chosenPath)
    }

    static func firstRunOutcome(code: NSApplication.ModalResponse, written: String?,
                                chosen: String?) -> (path: String, start: Bool)? {
        let start = code == .OK
        if let written { return (written, start) }
        guard start, let chosen else { return nil }
        return (chosen, true)
    }

    /// --selftest-settings: closing the window after the disk was written keeps the disk.
    static func firstRunSelfCheck() -> [String] {
        var f: [String] = []
        if firstRunOutcome(code: .cancel, written: "/d.img", chosen: nil).map({ $0 == ("/d.img", false) }) != true {
            f.append("first run: a written disk is lost when the window is closed")
        }
        if firstRunOutcome(code: .OK, written: "/d.img", chosen: nil).map({ $0 == ("/d.img", true) }) != true
            || firstRunOutcome(code: .OK, written: nil, chosen: "/e.img").map({ $0 == ("/e.img", true) }) != true
            || firstRunOutcome(code: .cancel, written: nil, chosen: nil) != nil {
            f.append("first run: start / existing disk / quit outcomes")
        }
        return f
    }

    /// Settings > Advanced: the new disk becomes the configured disk image (next start).
    static func show(settings: LauncherSettings, firstRun: Bool = false) {
        if let c = current {
            c.window.makeKeyAndOrderFront(nil)
            return
        }
        let c = CreateDiskWindowController(settings: settings, firstRun: firstRun)
        c.model.onFinish = { r in settings.diskImage = r.path }
        current = c
        c.window.center()
        c.window.makeKeyAndOrderFront(nil)
    }

    /// --selftest-settings: the open window's model, to show each step.
    static var visibleModel: CreateDiskModel? { current?.model }

    private func chooseExisting() {
        let panel = NSOpenPanel()
        AppBundle.configureDiskPanel(panel)
        panel.message = String(localized: "Raw GPT disk image (e.g. steamos.img). It stays where it is.")
        guard panel.runModal() == .OK, let url = panel.url,
              MainActor.assumeIsolated({ AppBundle.acceptDiskSelection(url.path) }) else { return }
        chosenPath = url.path
        if modal { NSApp.stopModal(withCode: .OK) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard model.running else { return true }
        let alert = NSAlert()
        alert.messageText = String(localized: "Stop creating the disk?")
        alert.informativeText = String(localized: "Downloaded data is kept; creating the disk again continues from there.")
        alert.addButton(withTitle: String(localized: "Stop"))
        alert.addButton(withTitle: String(localized: "Continue"))
        if alert.runModal() == .alertFirstButtonReturn { model.cancel() }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if modal { NSApp.stopModal(withCode: .cancel) }
        if CreateDiskWindowController.current === self { CreateDiskWindowController.current = nil }
    }
}
