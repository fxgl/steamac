import SwiftUI

/// A game can have a profile, mouse override or cached shaders before its first recorded session.
struct GamesTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @ObservedObject var store = GameStatsStore.shared
    @State private var cachedApps: [Int] = []
    @State private var enginePage: EnginePage?

    private struct EnginePage: Identifiable {
        let appid: Int
        let engine: EngineChoice
        var id: Int { appid }
    }

    private var games: [GameStatsStore.Game] {
        var all = Dictionary(uniqueKeysWithValues: store.games.map { ($0.appid, $0) })
        for game in settings.games {
            if all[game.appid] == nil { all[game.appid] = .init(appid: game.appid, name: game.name) }
            else if all[game.appid]?.name == nil { all[game.appid]?.name = game.name }
        }
        for appid in settings.profiles.keys where all[appid] == nil {
            all[appid] = .init(appid: appid)
        }
        for appid in cachedApps where all[appid] == nil {
            all[appid] = .init(appid: appid)
        }
        return all.values.sorted { lhs, rhs in
            if lhs.lastPlayed != rhs.lastPlayed {
                return (lhs.lastPlayed ?? .distantPast) > (rhs.lastPlayed ?? .distantPast)
            }
            switch lhs.title.localizedStandardCompare(rhs.title) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs.appid < rhs.appid
            }
        }
    }

    private func game(for id: Int) -> GameStatsStore.Game {
        var game = store.games.first { $0.appid == id } ?? .init(appid: id)
        if game.name == nil { game.name = settings.gameName(id) }
        return game
    }

    var body: some View {
        Group {
            if let id = context.expandedGame {
                GameDetails(game: game(for: id), store: store, recommendations: settings.recommendations,
                            openEngine: { openEngine(id, $0) }) {
                    context.showGameAdvanced = false
                    context.expandedGame = nil
                }
                .id(id)
            } else {
                overview(games)
                    .task {
                        guard ShaderStore.isOpen else { return }
                        cachedApps = await Task.detached {
                            ShaderStore.usageByApp().compactMap { $0.app > 0 ? $0.app : nil }
                        }.value
                    }
            }
        }
        .sheet(item: $enginePage) { page in
            EngineSettingsPage(engine: page.engine, appid: page.appid) { enginePage = nil }
                .frame(width: 540, height: 360)
        }
    }

    private func openEngine(_ appid: Int, _ engine: EngineChoice) {
        enginePage = EnginePage(appid: appid, engine: engine)
    }

    private func overview(_ games: [GameStatsStore.Game]) -> some View {
        let query = context.gameSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? games : games.filter {
            $0.title.localizedStandardContains(query) || String($0.appid).contains(query)
        }
        return VStack(spacing: 12) {
            // A grouped surface without a Form's outer scroll view: the table handles scrolling.
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Search by game or Steam App ID", text: $context.gameSearch)
                        .textFieldStyle(.plain).labelsHidden()
                    if !context.gameSearch.isEmpty {
                        Button { context.gameSearch = "" } label: { Label("Clear", systemImage: "xmark.circle.fill") }
                            .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                    }
                    Label("Recently played first", systemImage: "arrow.down")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 8)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                Divider()
                GamesTable(games: filtered, hasGames: !games.isEmpty, store: store, settings: settings,
                           edit: { context.expandedGame = $0 }, openEngine: openEngine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .gameGroup()
            GameSharingSettings(store: store)
                .padding(12)
                .gameGroup()
        }
        .padding(.horizontal, 20).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension View {
    func gameGroup() -> some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        return self
            .background(Color.primary.opacity(0.035), in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false) }
    }
}

private struct GamesTable: View {
    let games: [GameStatsStore.Game]
    let hasGames: Bool
    let store: GameStatsStore
    @ObservedObject var settings: LauncherSettings
    let edit: (Int) -> Void
    let openEngine: (Int, EngineChoice) -> Void

    var body: some View {
        let gptkIssue = settings.gptkSelectionIssue
        Table(games) {
            TableColumn("Game") { game in
                Button { edit(game.appid) } label: {
                    let session = GameLastSession(game: game)
                    let average = session.averageFPS
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if game.ratingRejected == true {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel("Couldn’t update your rating.")
                            }
                            Text(verbatim: game.title).fontWeight(.medium).lineLimit(1)
                        }
                        if session.lastPlayed != nil || average != nil {
                            HStack(spacing: 5) {
                                if let date = session.lastPlayed {
                                    Text(date, format: .dateTime.year().month(.abbreviated).day())
                                }
                                if let average {
                                    if session.lastPlayed != nil { Text(verbatim: "·").accessibilityHidden(true) }
                                    Text("\(average) FPS").fixedSize()
                                }
                            }
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(game.title)
                .accessibilityHint("Open game details")
            }
            .width(min: 142, ideal: 158)
            TableColumn("3D engine") { game in
                GameEngineControl(settings: settings, appid: game.appid, gptkIssue: gptkIssue) { openEngine(game.appid, $0) }
            }
            .width(314)
            TableColumn("Rating") { game in
                RatingStars(game: game, store: store)
            }
            .width(134)
            TableColumn("") { game in
                Button { edit(game.appid) } label: {
                    Label("Open game details", systemImage: "chevron.right")
                        .labelStyle(.iconOnly)
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Open game details")
            }
            .width(22)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.defaultMinListRowHeight, 52)
        .overlay {
            if games.isEmpty {
                if hasGames {
                    Text("No games found").foregroundStyle(.secondary).allowsHitTesting(false)
                } else {
                    Text("Games appear here after you play them in SteamOS.")
                        .foregroundStyle(.secondary).allowsHitTesting(false)
                }
            }
        }
    }
}

private struct GameSharingSettings: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    let store: GameStatsStore
    @State private var showPrivacy = false

    var body: some View {
        DisclosureGroup(isExpanded: $context.showGameSharing) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Share game statistics", isOn: $settings.shareGameStats)
                Text(verbatim: GameStatsText.summary)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Turning on sharing also sends sessions already recorded for games you share. Ratings are optional.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("What Is Sent…") { showPrivacy = true }
                        .popover(isPresented: $showPrivacy, arrowEdge: .bottom) { GameStatsWhatIsSent() }
                    Spacer()
                    Link("Open Statistics Page", destination: GameStatsStore.pageURL)
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 8) {
                SettingsGlyph(name: "chart.bar.fill")
                Text("Statistics sharing").fontWeight(.medium)
                if !store.status.isEmpty {
                    Text(verbatim: store.status)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                Text(settings.shareGameStats ? LocalizedStringKey("On") : "Off")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct GameDetails: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    let game: GameStatsStore.Game
    let store: GameStatsStore
    @ObservedObject var recommendations: GameRecommendations
    let openEngine: (EngineChoice) -> Void
    let back: () -> Void
    @State private var invalidLaunchOptions: String?
    @State private var showRecommendationPrivacy = false
    @State private var confirmManualRequest = false
    @State private var confirmReset = false
    @State private var clearing = false
    @State private var shaderBytes: UInt64?

    var body: some View {
        let recommendedOptions = recommendedLaunchOptions
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: back) { Label("My Games", systemImage: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                if GameSessionTracker.isSteamApp(game.appid) {
                    GameShortcutIcon(appid: game.appid, title: game.title, icons: context.gameIcons)
                        .frame(width: 42, height: 42)
                        .help("Drag this icon to the Dock, the desktop or a Finder folder to create a game shortcut.")
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: game.title).font(.title2.weight(.semibold)).lineLimit(1).help(game.title)
                    if GameSessionTracker.isSteamApp(game.appid) {
                        Text("Drag the icon to create a shortcut").font(.caption).foregroundStyle(.secondary)
                    }
                }
                MacCompatibilityBadge(compatibility: MacCompatibility(
                    local: game.rating, sessions: game.totalSessions, community: recommendations.community[game.appid]))
                Spacer()
                RatingStars(game: game, store: store, showsValue: true)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            ScrollViewReader { scroll in
                gameForm(recommendedOptions: recommendedOptions) {
                    context.showGameAdvanced = true
                    scroll.scrollTo(Anchor.advanced, anchor: .center)
                }
            }
        }
        .confirmationDialog("Get Recommendation", isPresented: $confirmManualRequest, titleVisibility: .visible) {
            Button("Get Recommendation") { recommendations.fetch(game.appid, settings: settings) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Manual requests send the Steam App ID, RAM, GPU cores and performance cores even with sharing off.")
        }
        .task(id: clearing) {
            guard ShaderStore.isOpen, !clearing else { return }
            let appid = game.appid
            while !Task.isCancelled {
                let bytes = await Task.detached {
                    ShaderStore.usageByApp().first { $0.app == appid }?.usage.bytes ?? 0
                }.value
                guard !Task.isCancelled else { return }
                shaderBytes = bytes
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private enum Anchor: Hashable { case advanced }

    private func gameForm(recommendedOptions: String?, reviewOptions: @escaping () -> Void) -> some View {
        Form {
            Section {
                GameSessionSummary(session: GameLastSession(game: game))
                PlayerComparisonView(game: game, autoLoad: settings.shareGameStats && game.sharing,
                                     openSettings: openEngine)
                recommendationRow(includesOptions: recommendedOptions != nil, reviewOptions: reviewOptions)
                if game.ratingRejected == true {
                    HStack {
                        if game.wantedRating == nil { Text("Couldn’t withdraw your rating.") }
                        else { Text("Couldn’t share your rating.") }
                        Spacer()
                        Button("Retry Rating Change") { store.retryRating(for: game.appid) }
                            .disabled(!settings.shareGameStats || GameStatsStore.serviceURL == nil)
                    }
                    .foregroundStyle(.orange)
                }
            }
            Section {
                gameControls
            }
            Section {
                advancedOptions(recommendedOptions: recommendedOptions)
                    .id(Anchor.advanced)
                if invalidLaunchOptions != nil || !GameProfile.validEnv(settings.profile(for: game.appid).env) {
                    Text("Use NAME=value words (up to 256 characters). Names must start with VKD3D_, DXVK_, PROTON_, WINE_, MESA_, RADV_, VK_, DXMT_, MTL_ or STEAMAC_; values may contain letters, digits and _.,:;+- only.")
                        .font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Section {
                Button("Reset game settings…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmReset = true }
                    .confirmationDialog("Reset game settings?", isPresented: $confirmReset) {
                        Button("Reset", role: .destructive) {
                            settings.removeGame(game.appid)
                            back()
                        }
                    } message: {
                        Text("Resets the name, engine, recommendation, launch options, frame generation and mouse capture. Sessions, rating, sharing and shaders are kept.")
                    }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var gameControls: some View {
        Picker(selection: Binding(
            get: { settings.profile(for: game.appid).frameGeneration },
            set: { value in
                var profile = settings.profile(for: game.appid)
                profile.frameGeneration = value
                settings.setProfile(profile, for: game.appid)
            })) {
            Text(settings.frameGeneration ? LocalizedStringKey("Default (On)") : "Default (Off)").tag(nil as Bool?)
            Text("On").tag(true as Bool?).disabled(!Renderer.frameGenerationSupported)
            Text("Off").tag(false as Bool?)
        } label: {
            Label { Text("Frame generation") } icon: { SettingsGlyph(name: "film.stack") }
        }
        .disabled(!Renderer.frameGenerationSupported && settings.profile(for: game.appid).frameGeneration == nil)
        .help(FrameGenerationToggle.detail)
        Picker(selection: Binding(
            get: { settings.override(for: game.appid) },
            set: { settings.setAutoCapture($0, for: game.appid) })) {
            Text(settings.globalAutoCapture ? LocalizedStringKey("Default (Auto)") : "Default (Off)").tag(nil as Bool?)
            Text("Auto").tag(true as Bool?)
            Text("Off").tag(false as Bool?)
        } label: {
            Label { Text("Mouse capture") } icon: { SettingsGlyph(name: "computermouse") }
        }
        LabeledContent {
            if let bytes = shaderBytes {
                if bytes > 0 {
                    Text(verbatim: ShaderStore.displaySize(bytes)).foregroundStyle(.secondary)
                } else {
                    Text("No cached shaders").foregroundStyle(.secondary)
                }
                ClearGameShaders(appid: game.appid, title: game.title, clearing: $clearing) { shaderBytes = 0 }
                    .disabled(bytes == 0)
            } else if ShaderStore.isOpen {
                ProgressView().controlSize(.mini)
            } else {
                Text("Unavailable").foregroundStyle(.secondary)
            }
        } label: {
            Label { Text("Shader cache") } icon: { SettingsGlyph(name: "square.stack.3d.up") }
        }
        let sharing = Binding(get: { game.sharing }, set: { store.setSharing($0, for: game.appid) })
        if settings.shareGameStats {
            Toggle(isOn: sharing) {
                Label { Text("Share this game") } icon: { SettingsGlyph(name: "chart.bar.fill") }
            }
            .help("Send this game's sessions and rating")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Label { Text("Statistics sharing is off for all games.") } icon: { SettingsGlyph(name: "chart.bar.fill") }
                    .foregroundStyle(.secondary)
                Toggle("Include this game if I turn on sharing", isOn: sharing).toggleStyle(.checkbox)
            }
        }
    }

    private func advancedOptions(recommendedOptions: String?) -> some View {
        DisclosureGroup(isExpanded: $context.showGameAdvanced) {
            VStack(alignment: .leading, spacing: 9) {
                TextField("Launch options", text: launchOptions).textFieldStyle(.roundedBorder)
                if let recommendedOptions {
                    LabeledContent("Recommended launch options") {
                        Text(verbatim: recommendedOptions).textSelection(.enabled)
                        Button("Apply") { launchOptions.wrappedValue = recommendedOptions }
                            .disabled(launchOptions.wrappedValue == recommendedOptions)
                    }
                }
                LabeledContent("Steam App ID") {
                    Text(verbatim: String(game.appid)).textSelection(.enabled)
                }
                HStack {
                    Text("Sessions: \(game.totalSessions)")
                    if game.totalPlayS >= 60 {
                        Text(verbatim: "·").accessibilityHidden(true)
                        Text(verbatim: Duration.seconds(game.totalPlayS).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 8)
        } label: {
            Label { Text("Advanced") } icon: { SettingsGlyph(name: "slider.horizontal.3") }
        }
    }

    private var launchOptions: Binding<String> {
        Binding(get: { invalidLaunchOptions ?? settings.profile(for: game.appid).env }, set: { value in
            guard GameProfile.validEnv(value) else { invalidLaunchOptions = value; return }
            invalidLaunchOptions = nil
            var profile = settings.profile(for: game.appid)
            guard profile.env != value else { return }
            profile.env = value
            settings.setProfile(profile, for: game.appid)
        })
    }

    private var recommendedLaunchOptions: String? {
        guard case .found(let result) = recommendations.rows[game.appid], let words = result.env, !words.isEmpty else { return nil }
        let options = GameProfile.sanitizedEnv(words)
        return options.isEmpty ? nil : options
    }

    private func recommendationRow(includesOptions: Bool, reviewOptions: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            switch recommendations.rows[game.appid] {
            case .loading:
                ProgressView().controlSize(.mini)
                Text("Recommended: loading…").font(.caption).foregroundStyle(.secondary)
            case .unavailable, .noMatch:
                Text("Recommended: unavailable").font(.caption).foregroundStyle(.secondary)
                Button("Retry", action: fetchRecommendation)
            case .found(let result):
                let graphics = result.graphics
                if let graphics {
                    let name = EngineChoice(graphics.engine, driver: graphics.driver).name
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Recommended: \(name)").font(.callout)
                        if includesOptions {
                            Button("Review launch options", action: reviewOptions)
                                .buttonStyle(.link).font(.caption)
                        }
                    }
                    Button("Apply") {
                        settings.selectEngine(EngineChoice(graphics.engine, driver: graphics.driver), for: game.appid)
                    }
                    .disabled(graphics.engine == .gptk && settings.gptkSelectionIssue != nil)
                } else {
                    Text("Recommended: unavailable").font(.caption).foregroundStyle(.secondary)
                }
                refreshRecommendation
            case nil:
                if let saved = settings.profile(for: game.appid).recommended {
                    Label("Recommended: \(EngineChoice(saved.engine, driver: saved.driver).name)", systemImage: "star.fill")
                        .font(.callout).foregroundStyle(.secondary)
                    refreshRecommendation
                } else {
                    Button("Get Recommendation", systemImage: "wand.and.stars", action: fetchRecommendation)
                }
            }
            Spacer(minLength: 0)
            Button("What Is Sent…", systemImage: "hand.raised") { showRecommendationPrivacy = true }
                .popover(isPresented: $showRecommendationPrivacy, arrowEdge: .bottom) {
                    Text("Manual requests send the Steam App ID, RAM, GPU cores and performance cores even with sharing off.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                        .padding(14).frame(width: 340, alignment: .leading)
                }
        }
    }

    private var refreshRecommendation: some View {
        Button(action: fetchRecommendation) {
            Label("Refresh Recommendation", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
        }
        .help("Refresh Recommendation")
    }

    private func fetchRecommendation() {
        if settings.shareGameStats && game.sharing {
            recommendations.fetch(game.appid, settings: settings)
        } else {
            confirmManualRequest = true
        }
    }
}

/// Manual choices survive a temporary fallback. Auto shows the engine usable on this boot.
struct GameEngineSelection {
    static let kosmicUnavailable = LauncherSettings.VulkanDriver.kosmickrisp.localizedUnavailableReason
    let manual: EngineChoice?
    let requested: EngineChoice
    let resolved: EngineChoice
    let usesRecommendation: Bool
    var marked: EngineChoice { manual ?? resolved }

    init(settings: LauncherSettings, appid: Int) {
        let profile = settings.profile(for: appid)
        let graphics = settings.graphics(for: profile)
        manual = settings.engineChoice(for: appid)
        requested = EngineChoice(graphics.engine, driver: graphics.driver)
        let driver = settings.bootedDriver ?? (Self.kosmicUnavailable == nil ? graphics.driver : .moltenvk)
        resolved = EngineChoice(settings.bootEngine(graphics.engine), driver: driver)
        usesRecommendation = profile.selectedEngine == nil && settings.gameEngine == nil && profile.recommended != nil
    }

    @ViewBuilder func status(openSettings: @escaping (EngineChoice) -> Void) -> some View {
        let unavailable = requested == .kosmickrisp ? Self.kosmicUnavailable : nil
        if requested.engine != resolved.engine || unavailable != nil {
            Button { openSettings(requested) } label: {
                HStack(spacing: 5) {
                    Label("Using \(resolved.name) instead of \(requested.name)", systemImage: "exclamationmark.triangle.fill")
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.orange)
            .accessibilityHint("Engine settings")
            .help(unavailable ?? String(localized: "\(requested.engine.name) is unavailable on this boot. Using Vulkan. Check engine settings and restart the VM."))
        } else if resolved != requested {
            Label("\(resolved.name) now · \(requested.name) after restart", systemImage: "arrow.clockwise")
                .foregroundStyle(.secondary)
                .help("Vulkan driver applies on the next start of this game (VM restart required).")
        } else {
            Label {
                if usesRecommendation {
                    Text("\(resolved.name) · by recommendation")
                } else if manual == nil {
                    Text("\(resolved.name) · by default")
                } else {
                    Text(verbatim: resolved.name)
                }
            } icon: { Image(systemName: resolved.symbol) }
            .foregroundStyle(.secondary)
        }
    }
}

private struct GameEngineControl: View {
    // AppKit hosts reused table cells separately from the settings view hierarchy.
    @ObservedObject var settings: LauncherSettings
    let appid: Int
    let gptkIssue: String?
    let openSettings: (EngineChoice) -> Void

    var body: some View {
        let engine = GameEngineSelection(settings: settings, appid: appid)
        let selection = engine.manual
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 0) {
                option(nil, selected: selection == nil)
                ForEach(EngineChoice.allCases) { choice in
                    option(choice, selected: selection == choice)
                }
            }
            .padding(2)
            .background(.quaternary, in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("3D engine")
            engine.status(openSettings: openSettings)
                .font(.caption).padding(.leading, 7).lineLimit(1)
        }
    }

    private func option(_ choice: EngineChoice?, selected: Bool) -> some View {
        let name = choice?.name ?? String(localized: "Auto")
        let reason = choice == .kosmickrisp ? GameEngineSelection.kosmicUnavailable : (choice == .gptk ? gptkIssue : nil)
        return Button {
            if choice == .gptk && reason != nil { openSettings(.gptk) }
            else { settings.selectEngine(choice, for: appid) }
        } label: {
            Text(verbatim: name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(reason != nil ? Color.secondary : (selected ? Color.white : Color.primary))
                .opacity(reason == nil ? 1 : 0.65)
                .padding(.horizontal, 8).frame(height: 22)
                .background(selected ? (reason == nil ? Color.accentColor : Color.secondary.opacity(0.15)) : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil && choice != .gptk)
        .accessibilityHint(Text(verbatim: reason ?? ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(reason ?? name)
    }
}

private struct RatingStars: View {
    let game: GameStatsStore.Game
    let store: GameStatsStore
    var showsValue = false
    @State private var hovered: GameRating?
    private static let scale: [GameRating] = [.noStart, .unplayable, .issues, .well]
    private static let starWidth: CGFloat = 21

    var body: some View {
        let value = hovered ?? game.rating
        let filled = value.flatMap { Self.scale.firstIndex(of: $0) } ?? -1
        let layout = showsValue ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            HStack(spacing: 0) {
                ForEach(Self.scale.indices, id: \.self) { index in
                    let rating = Self.scale[index]
                    Button {
                        store.setRating(game.rating == rating ? nil : rating, for: game.appid)
                    } label: {
                        Image(systemName: index <= filled ? "star.fill" : "star")
                            .foregroundStyle(index <= filled ? (hovered == nil ? Color.orange : Color.accentColor) : Color.secondary)
                            .frame(width: Self.starWidth, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: rating.title))
                    .accessibilityAddTraits(game.rating == rating ? .isSelected : [])
                    .help(rating.title)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    let index = min(Self.scale.count - 1, max(0, Int(point.x / Self.starWidth)))
                    let rating = Self.scale[index]
                    if hovered != rating { hovered = rating }
                case .ended:
                    hovered = nil
                }
            }
            .onDisappear { hovered = nil }
            Text(verbatim: value?.title ?? (showsValue ? String(localized: "Not rated") : " "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: showsValue ? 118 : 132, alignment: showsValue ? .leading : .center)
        }
    }
}

private struct GameStatsWhatIsSent: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(GameStatsText.whatIsSent, id: \.self) { line in
                Text(verbatim: "• " + line).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 380, alignment: .leading)
    }
}

private struct GameLastSession {
    let game: GameStatsStore.Game
    var lastPlayed: Date? { game.lastPlayed }
    private var report: GameSessionReport? { game.sessions.first?.report }
    private var fps: GameSessionReport.FPS? { report?.launched == true ? report?.fps : nil }
    var averageFPS: Int? { fps.map { Int($0.avg.rounded()) } }
    var lowFPS: Int? { fps.map { Int($0.low1.rounded()) } }
    var failedToLaunch: Bool { report?.launched == false }

    var memory: String? {
        guard let mib = report?.mem?.gameMiB else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(mib) << 20, countStyle: .memory)
    }

    var engine: String? {
        guard let report, let path = report.gfx.flatMap(GuestGraphicsPath.init(rawValue:)) else { return nil }
        if path == .vulkan, let driver = LauncherSettings.VulkanDriver(rawValue: report.vm.driver) {
            return path.displayName(driver: driver)
        }
        return path.name
    }
}

private struct GameSessionSummary: View {
    let session: GameLastSession

    var body: some View {
        let average = session.averageFPS
        let low = session.lowFPS
        let memory = session.memory
        let engine = session.engine
        VStack(alignment: .leading, spacing: 8) {
            if let date = session.lastPlayed {
                Text("Last played: \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("No recorded launches").font(.callout).foregroundStyle(.secondary)
            }
            if session.failedToLaunch {
                Label("Last session: no window appeared", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            if average != nil || low != nil || memory != nil || engine != nil {
                HStack(alignment: .top, spacing: 12) {
                    if let average { metric("Average FPS", "speedometer", average.formatted()) }
                    if let low { metric("1% low", "chart.line.downtrend.xyaxis", low.formatted()) }
                    if let memory { metric("Game memory", "memorychip", memory) }
                    if let engine { metric("Engine used", "cube", engine) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metric(_ title: LocalizedStringKey, _ symbol: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.callout.weight(.medium)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
