import SwiftUI

private extension EngineChoice {
    // DirectX reports also carry the VM's Vulkan driver. Only use it for Vulkan.
    init?(reported gfx: String?, driver: String?) {
        guard let gfx, let path = GuestGraphicsPath(rawValue: gfx) else { return nil }
        switch path {
        case .vulkan:
            guard let driver, let vulkan = LauncherSettings.VulkanDriver(rawValue: driver) else { return nil }
            self.init(path, driver: vulkan)
        case .dxmt: self = .dxmt
        case .gptk: self = .gptk
        }
    }
}

extension GameStatsStore.Game {
    struct LocalFPS {
        private var sum = 0.0
        private(set) var samples = 0

        var average: Double { sum / Double(samples) }

        fileprivate mutating func add(_ fps: Double) {
            sum += fps
            samples += 1
        }
    }

    /// The local history is independent of sharing and of the engine selected for the next run.
    var fpsByEngine: [EngineChoice: LocalFPS] {
        var result: [EngineChoice: LocalFPS] = [:]
        for session in sessions {
            let report = session.report
            guard report.launched, let fps = report.fps,
                  let engine = EngineChoice(reported: report.gfx, driver: report.vm.driver) else { continue }
            result[engine, default: LocalFPS()].add(fps.avg)
        }
        return result
    }
}

/// Unfiltered game detail. The recommendation request excludes faster Macs and cannot
/// be used for either comparison: even the same chip can ship with more RAM or GPU cores.
struct PlayerComparison {
    private struct Response: Decodable {
        let configs: [Configuration]
    }

    fileprivate struct Configuration: Decodable {
        struct Ratings: Decodable {
            let well, issues, unplayable, noStart: Int
        }
        let chip: String
        let gfx, driver: String?
        let sessions: Int
        let launchRate: Double?
        let ratings: Ratings
        let fpsSamples: Int?
        let fpsAvgMean, fpsLow1Mean: Double?

        var engine: EngineChoice? { EngineChoice(reported: gfx, driver: driver) }
    }

    struct Summary {
        private(set) var sessions = 0
        private(set) var votes = 0
        private var stars = 0
        private var launches = 0.0
        private(set) var samples = 0
        private var fpsSum = 0.0
        private var lowSum = 0.0

        var hasData: Bool { sessions > 0 || votes > 0 }
        var fps: Double? { samples > 0 ? fpsSum / Double(samples) : nil }
        var low: Double? { samples > 0 ? lowSum / Double(samples) : nil }
        var launchRate: Double? { sessions > 0 ? launches / Double(sessions) : nil }
        var rating: Double? { votes > 0 ? Double(stars) / Double(votes) : nil }

        fileprivate mutating func add(_ row: Configuration) {
            sessions += row.sessions
            if let rate = row.launchRate { launches += (rate * Double(row.sessions)).rounded() }
            let r = row.ratings
            votes += r.well + r.issues + r.unplayable + r.noStart
            stars += 4 * r.well + 3 * r.issues + 2 * r.unplayable + r.noStart
            // Missing FPS is not zero. Per-configuration medians cannot be combined into a mean.
            if let count = row.fpsSamples, let avg = row.fpsAvgMean, let low = row.fpsLow1Mean {
                samples += count
                fpsSum += avg * Double(count)
                lowSum += low * Double(count)
            }
        }
    }

    struct EngineStats {
        var sameChip = Summary()
        var all = Summary()
    }

    private(set) var byEngine: [EngineChoice: EngineStats] = [:]
    fileprivate let metrics: [ChartMetric]

    init(data: Data, chip: String) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try decoder.decode(Response.self, from: data)
        for row in response.configs {
            let matches = chip != "unknown" && row.chip == chip
            guard let engine = row.engine else { continue }
            byEngine[engine, default: EngineStats()].all.add(row)
            if matches { byEngine[engine, default: EngineStats()].sameChip.add(row) }
        }
        let engines = byEngine.values
        metrics = ChartMetric.allCases.filter { metric in
            engines.contains { metric.value($0.all) != nil }
        }
    }
}

fileprivate enum ChartMetric: CaseIterable {
    case fps, low, launches, rating, sessions

    var title: LocalizedStringResource {
        switch self {
        case .fps: return "Average FPS"
        case .low: return "1% low"
        case .launches: return "Launch success"
        case .rating: return "Rating"
        case .sessions: return "Sessions"
        }
    }

    func value(_ summary: PlayerComparison.Summary) -> Double? {
        switch self {
        case .fps: return summary.fps
        case .low: return summary.low
        case .launches: return summary.launchRate
        case .rating: return summary.rating
        case .sessions: return summary.hasData ? Double(summary.sessions) : nil
        }
    }

    func label(_ value: Double) -> String {
        switch self {
        case .launches: return value.formatted(.percent.precision(.fractionLength(0)))
        case .rating: return value.formatted(.number.precision(.fractionLength(1))) + "/4"
        case .fps, .low: return value.formatted(.number.precision(.fractionLength(0...1))) + " FPS"
        case .sessions: return value.formatted()
        }
    }

    func scale(_ comparison: PlayerComparison) -> Double {
        switch self {
        case .rating: return 4
        case .launches: return 1
        default:
            return comparison.byEngine.values.reduce(1.0) { peak, stats in
                max(peak, value(stats.sameChip) ?? 0, value(stats.all) ?? 0)
            }
        }
    }

    func sampleLabel(_ summary: PlayerComparison.Summary) -> String {
        switch self {
        case .fps, .low: return String(localized: "Measured sessions: \(summary.samples)")
        case .rating: return String(localized: "Votes: \(summary.votes)")
        default: return String(localized: "Sessions: \(summary.sessions)")
        }
    }
}

private struct EngineChart: View {
    @EnvironmentObject private var settings: LauncherSettings
    let appid: Int
    let local: [EngineChoice: GameStatsStore.Game.LocalFPS]
    let comparison: PlayerComparison?
    let metric: ChartMetric?
    let openSettings: (EngineChoice) -> Void

    var body: some View {
        let selection = GameEngineSelection(settings: settings, appid: appid)
        let scale = comparison.flatMap { data in metric.map { $0.scale(data) } } ?? 1
        let gptkIssue = settings.gptkSelectionIssue
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 16) {
                Toggle("Auto", isOn: Binding(get: { selection.manual == nil }, set: { automatic in
                    settings.selectEngine(automatic ? nil : selection.resolved, for: appid)
                }))
                .toggleStyle(.checkbox)
                .help("Auto marks the engine available on this boot. Select an engine to use it manually.")
                if selection.manual == nil || selection.requested != selection.resolved {
                    selection.status(openSettings: openSettings).font(.caption)
                }
            }
            HStack(spacing: 16) {
                Text("3D engine").frame(width: 166, alignment: .leading)
                Text("My FPS").frame(width: 76, alignment: .trailing)
                    .help("Average FPS from your saved sessions on each engine, excluding generated frames.")
                if metric != nil {
                    legend(GameStatsMac.current.chip == "unknown" ? Text("This chip") : Text(verbatim: GameStatsMac.current.chip), color: .blue)
                    legend(Text("All Macs"), color: .teal)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(EngineChoice.allCases) { engine in
                let stats = comparison?.byEngine[engine]
                let issue = engine == .gptk ? gptkIssue : (engine == .kosmickrisp ? GameEngineSelection.kosmicUnavailable : nil)
                let select = { settings.selectEngine(engine, for: appid) }
                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        EngineRadio(title: engine.name, selected: selection.marked == engine, enabled: issue == nil, select: select)
                            .frame(width: 18, height: 18)
                        HStack(spacing: 5) {
                            SettingsGlyph(name: engine.symbol)
                            Text(verbatim: engine.name).fontWeight(.medium)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .opacity(issue == nil ? 1 : 0.45)
                        .onTapGesture { if issue == nil { select() } else { openSettings(engine) } }
                        .accessibilityHidden(true)
                        Button { openSettings(engine) } label: { Image(systemName: "gearshape") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel(Text(verbatim: engine.name + " · " + String(localized: "Engine settings")))
                    }
                    .frame(width: 166).help(issue ?? engine.name)
                    let mine = local[engine]
                    Text(verbatim: mine.map { ChartMetric.fps.label($0.average) } ?? "—")
                        .foregroundStyle(mine == nil ? .secondary : .primary)
                        .frame(width: 76, alignment: .trailing)
                        .help(String(localized: "Measured sessions: \(mine?.samples ?? 0)"))
                    if let metric {
                        bar(stats?.sameChip, metric: metric, color: .blue, scale: scale)
                        bar(stats?.all, metric: metric, color: .teal, scale: scale)
                    } else if let issue {
                        Text(verbatim: issue).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if metric != nil, let gptkIssue {
                Button { openSettings(.gptk) } label: {
                    Label(gptkIssue, systemImage: "info.circle").font(.caption)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .font(.callout).monospacedDigit()
    }

    private func legend(_ title: Text, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            title
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bar(_ summary: PlayerComparison.Summary?, metric: ChartMetric, color: Color, scale: Double) -> some View {
        let value = summary.flatMap(metric.value)
        return HStack(spacing: 6) {
            GeometryReader { proxy in
                if let value {
                    Capsule().fill(color.opacity(0.10))
                    Capsule().fill(color.gradient)
                        .frame(width: proxy.size.width * value / scale)
                }
            }
            .frame(height: 8)
            .accessibilityHidden(true)
            Text(verbatim: value.map(metric.label) ?? "—")
                .foregroundStyle(value == nil ? .secondary : .primary)
                .frame(minWidth: metric == .fps || metric == .low ? 72 : 48, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
        .help(summary.map(metric.sampleLabel) ?? String(localized: "No player reports yet"))
    }
}

struct PlayerComparisonView: View {
    let game: GameStatsStore.Game
    let autoLoad: Bool
    let openSettings: (EngineChoice) -> Void
    @State private var requested = false
    @State private var selectedMetric: ChartMetric?
    @State private var state: State = .idle
    private enum State { case idle, loading, empty, failed, ready(PlayerComparison) }

    private var comparison: PlayerComparison? {
        if case .ready(let data) = state { return data }
        return nil
    }

    var body: some View {
        let metrics = comparison?.metrics ?? []
        let metric = selectedMetric.flatMap { metrics.contains($0) ? $0 : nil } ?? metrics.first
        VStack(alignment: .leading, spacing: 8) {
            switch state {
            case .idle:
                HStack {
                    Button("Compare with players", systemImage: "person.2", action: request)
                    Spacer()
                    Text("Only the Steam App ID is sent.").font(.caption).foregroundStyle(.secondary)
                }
            case .loading:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Player statistics").foregroundStyle(.secondary)
                }
            case .empty:
                Label("No player reports yet", systemImage: "person.2").foregroundStyle(.secondary)
            case .failed:
                HStack {
                    Label("Couldn’t load player statistics", systemImage: "person.2").foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry", action: request)
                }
            case .ready(let comparison):
                metricPicker(comparison.metrics, selected: metric)
            }
            EngineChart(appid: game.appid, local: game.fpsByEngine, comparison: comparison, metric: metric, openSettings: openSettings)
        }
        .onChange(of: autoLoad, initial: true) {
            requested = autoLoad && GameStatsStore.serviceURL != nil
            if !autoLoad { state = .idle }
        }
        .task(id: requested) {
            guard requested else { return }
            state = .loading
            let result = await load()
            guard !Task.isCancelled else { return }
            state = result
            requested = false
        }
    }

    private func request() { requested = true }

    private func load() async -> State {
        guard let base = GameStatsStore.lookupURL else { return .failed }
        let url = base.appendingPathComponent("v1/games/\(game.appid)")
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10))
            switch (response as? HTTPURLResponse)?.statusCode {
            case 404: return .empty
            case 200:
                let comparison = try PlayerComparison(data: data, chip: GameStatsMac.current.chip)
                return comparison.metrics.isEmpty ? .empty : .ready(comparison)
            default: return .failed
            }
        } catch { return .failed }
    }

    private func metricPicker(_ metrics: [ChartMetric], selected metric: ChartMetric?) -> some View {
        HStack {
            Label("Player statistics", systemImage: "person.2").font(.callout.weight(.medium)).fixedSize()
            Spacer(minLength: 4)
            HStack(spacing: 0) {
                ForEach(metrics, id: \.self) { item in
                    Button { selectedMetric = item } label: {
                        Text(item.title).font(.caption.weight(.medium))
                            .foregroundStyle(item == metric ? Color.white : Color.primary)
                            .padding(.horizontal, 8).frame(height: 22)
                            .background(item == metric ? Color.accentColor : Color.clear, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == metric ? .isSelected : [])
                }
            }
            .padding(2).background(.quaternary, in: Capsule())
            .fixedSize()
        }
    }
}
