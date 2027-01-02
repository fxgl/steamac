import SwiftUI

private typealias Tab = SettingsWindowController.Tab

private extension Tab {
    var category: Tab {
        switch self {
        case .graphics, .shaders: return .display
        case .controller: return .mouse
        default: return self
        }
    }

    var heading: String {
        switch category {
        case .display: return String(localized: "Display and Graphics")
        case .mouse: return String(localized: "Controls")
        default: return title
        }
    }

    private var iconColor: Color {
        switch self {
        case .games: return .indigo
        case .display, .graphics, .shaders: return .blue
        case .mouse, .controller: return .green
        case .sound: return .pink
        case .advanced: return .gray
        case .streaming: return .teal
        case .general: return .purple
        case .help: return .orange
        }
    }

    var badge: some View {
        Image(systemName: self == .mouse ? "gamecontroller.fill" : symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(iconColor.gradient, in: RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
    }

    var pages: [Tab] {
        switch category {
        case .display: return [.display, .graphics, .shaders]
        case .mouse: return [.mouse, .controller]
        default: return []
        }
    }
}

/// Scroll targets for search results.
enum SettingsGroup: Hashable {
    case screen, players, controller, audio, shaderDetails, resources, client, portForwards, ssh, integration, indicators, diagnostics, sharing, gpuClaims
}

struct SettingsGlyph: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 18)
            .accessibilityHidden(true)
    }
}

/// Index labels in both the current locale and English, including controls that are not mounted.
struct SettingsSearchResult: Identifiable {
    let title: String
    let tab: SettingsWindowController.Tab
    let group: SettingsGroup?
    let engine: EngineChoice?
    private let terms: String
    var id: String { tab.name + ":" + title }

    private init(_ tab: Tab, _ label: LocalizedStringResource, _ group: SettingsGroup? = nil,
                 engine: EngineChoice? = nil, aliases: String = "") {
        self.tab = tab
        self.group = group
        self.engine = engine
        title = String(localized: label)
        terms = " " + [title, label.key, tab.title, tab.heading, aliases].joined(separator: " ") + " "
    }

    static func matches(_ query: String) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        // Prefer whole labels and aliases (RAM) over matches inside words (frame).
        let phrase = " " + words.joined(separator: " ") + " "
        var exact: [Self] = [], partial: [Self] = []
        for entry in index {
            if entry.terms.localizedStandardContains(phrase) {
                exact.append(entry)
            } else if words.allSatisfy({ entry.terms.localizedStandardContains($0) }) {
                partial.append(entry)
            }
        }
        exact.append(contentsOf: partial)
        return exact
    }

    func open(in context: SettingsContext) {
        context.enginePage = engine
        if tab == .games {
            context.expandedGame = nil
            context.gameSearch = ""
            context.showGameSharing = group == .sharing
        }
        context.tab = tab
        context.searchTarget = group
    }

    private static let index: [Self] = [
        .init(.games, "My Games", aliases: "Steam App ID"),
        .init(.games, "Game profiles", aliases: String(localized: "Launch options") + " " + String(localized: "Mouse capture")),
        .init(.games, "Get Recommendation"), .init(.games, "Rating"),
        .init(.games, "Share game statistics", .sharing),
        .init(.display, "Default window size", aliases: String(localized: "Resolution")),
        .init(.display, "Open in full screen"), .init(.display, "Guest display follows the window size"),
        .init(.display, "Refresh rate", aliases: "Hz"), .init(.display, "MetalFX super resolution"),
        .init(.display, "Frame generation", aliases: "MetalFX 2× 2x"),
        .init(.display, "Retina resolution", .screen), .init(.display, "Interface scale", .screen, aliases: "DPI mm"),
        .init(.display, "Use the area behind the notch in full screen", .screen),
        .init(.graphics, "Default 3D engine", aliases: "Vulkan DirectX Proton"),
        .init(.graphics, "MoltenVK", engine: .moltenvk, aliases: "Vulkan Metal"),
        .init(.graphics, "KosmicKrisp", engine: .kosmickrisp, aliases: "Vulkan Metal"),
        .init(.graphics, "DXMT", engine: .dxmt, aliases: "D3D11 DirectX wmtr"),
        .init(.graphics, "GPTK", engine: .gptk, aliases: "D3DMetal DirectX D3D12 Rosetta"),
        .init(.graphics, "Report Shader Model 6.6", .gpuClaims, aliases: "DirectX 12 D3D12 SM6"),
        .init(.graphics, "Report Feature Level 12_1", .gpuClaims, aliases: "DirectX 12 D3D12"),
        .init(.graphics, "Report a discrete GPU", .gpuClaims, aliases: "Vulkan integrated"),
        .init(.shaders, "Shader cache size", aliases: String(localized: "Clear Shader Cache…")),
        .init(.shaders, "Show indicator while shaders compile"), .init(.shaders, "Include background pre-compilation"),
        .init(.shaders, "Compile shaders without stopping the game"),
        .init(.shaders, "By graphics path", .shaderDetails),
        .init(.mouse, "Capture the mouse in games"), .init(.mouse, "Release the mouse"), .init(.mouse, "SteamOS cursor size"),
        .init(.controller, "Virtual controller"), .init(.controller, "Connected controllers — live input test", .players),
        .init(.controller, "Appears in SteamOS as", aliases: "Xbox DualSense DualShock Steam Controller HID"),
        .init(.controller, "Pass a DualSense through", .players), .init(.controller, "Primary controller", .controller),
        .init(.controller, "Additional controllers", .players), .init(.controller, "Swap A/B and X/Y", .controller),
        .init(.controller, "Stick deadzone", .controller),
        .init(.sound, "Output device"), .init(.sound, "Volume"), .init(.sound, "Mute"),
        .init(.sound, "Buffer", .audio, aliases: "latency"), .init(.sound, "SteamOS audio device", .audio),
        .init(.advanced, "Disk image", aliases: String(localized: "Create New Disk…") + " " + String(localized: "Use Existing Disk…")),
        .init(.advanced, "Grow Disk…"), .init(.advanced, "Shrink Disk…"), .init(.advanced, "Reclaim Disk Space…"),
        .init(.advanced, "Shared folder"), .init(.advanced, "Use as a Steam library"), .init(.advanced, "Mount point in SteamOS"),
        .init(.advanced, "Virtual CPUs", .resources, aliases: "CPU vCPU"), .init(.advanced, "Memory", .resources, aliases: "GPU RAM"),
        .init(.advanced, "Steam client", .client), .init(.advanced, "Reset All Settings…", .client),
        .init(.streaming, "Network"), .init(.streaming, "Enable Moonlight streaming"), .init(.streaming, "Pair a device"),
        .init(.streaming, "Paired Moonlight clients"), .init(.streaming, "LAN Remote Play", aliases: "Steam Link"),
        .init(.streaming, "Port forwarding", .portForwards, aliases: "TCP UDP gvproxy LAN"),
        .init(.streaming, "Enable SSH", .ssh), .init(.streaming, "SSH port", .ssh), .init(.streaming, "Password", .ssh, aliases: "SSH"),
        .init(.general, "When closing the window"), .init(.general, "Pause the game"), .init(.general, "Mute sound"),
        .init(.general, "Check for updates at startup"), .init(.general, "Share clipboard with SteamOS", .integration),
        .init(.general, "Include concealed (password manager) items", .integration),
        .init(.general, "Use the Mac's time zone and clock format", .integration),
        .init(.general, "Use the Mac's keyboard layouts in Desktop Mode", .integration),
        .init(.general, "Show boot and shutdown overlay", .indicators), .init(.general, "Show indicator when the GPU goes idle", .indicators),
        .init(.help, "Report a Problem"), .init(.help, "Send crash reports and diagnostics", .diagnostics),
        .init(.help, "Metal Performance HUD", .diagnostics, aliases: "FPS"),
        .init(.help, "Log frame-pacing statistics", .diagnostics, aliases: "FPS log"),
    ]
}

/// The system's sidebar background, for the whole column: a sidebar List draws it only behind itself.
private struct SidebarBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct SettingsNavigation: View {
    @EnvironmentObject private var context: SettingsContext
    @State private var query = ""
    @State private var expanded: Set<Tab> = [.display, .mouse]
    @FocusState private var searching: Bool

    private func show(_ result: SettingsSearchResult) {
        searching = false
        query = ""
        reveal(result.tab)
        result.open(in: context)
    }

    private func reveal(_ tab: Tab) {
        if !tab.pages.isEmpty { expanded.insert(tab.category) }
    }

    @ViewBuilder private func category(_ tab: Tab) -> some View {
        let open = expanded.contains(tab)
        Button {
            if open { expanded.remove(tab) } else { expanded.insert(tab) }
        } label: {
            HStack(spacing: 7) {
                tab.badge
                Text(verbatim: tab.heading).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        if open {
            ForEach(tab.pages, id: \.self) { page in
                HStack(spacing: 7) {
                    SettingsGlyph(name: page.symbol)
                    Text(verbatim: page.title)
                }
                .padding(.leading, 24)
                .tag(page)
            }
        }
    }

    private func link(_ tab: Tab) -> some View {
        HStack(spacing: 7) {
            tab.badge
            Text(verbatim: tab.heading).lineLimit(1).minimumScaleFactor(0.85)
        }
        .padding(.vertical, 2).tag(tab)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search settings", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit { if let first = SettingsSearchResult.matches(query).first { show(first) } }
                    .onExitCommand { query = ""; searching = false }
                if !query.isEmpty {
                    Button { query = "" } label: { Label("Clear", systemImage: "xmark.circle.fill") }
                        .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
            }
            .padding(7).background(.quaternary, in: RoundedRectangle(cornerRadius: 8)).padding(12)
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                List(selection: Binding<Tab?>(get: { context.tab }, set: { value in
                    guard let value else { return }
                    searching = false
                    context.enginePage = nil
                    context.tab = value
                })) {
                    link(.games)
                    Section("For All Games") { category(.display); category(.mouse); link(.sound) }
                    Section("System") { link(.advanced); link(.streaming); link(.general) }
                    Section { link(.help) }
                }
                .listStyle(.sidebar)
            } else {
                let results = SettingsSearchResult.matches(query)
                List(results) { result in
                    Button { show(result) } label: {
                        HStack(spacing: 8) {
                            result.tab.category.badge
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: result.title).fixedSize(horizontal: false, vertical: true)
                                Text(verbatim: result.tab.title).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .listStyle(.sidebar)
                .overlay { if results.isEmpty { Text("No settings found").foregroundStyle(.secondary) } }
            }
        }
        .scrollContentBackground(.hidden)
        .frame(width: 200)
        .background(SidebarBackground())
    }

    var body: some View {
        let tab = context.tab
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                if !(tab == .games && context.expandedGame != nil) {
                    HStack {
                        if !tab.pages.isEmpty {
                            Text(verbatim: tab.heading).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        Text(verbatim: tab.title).font(.title2.weight(.semibold))
                        Spacer()
                    }.padding(.horizontal, 20).frame(height: 52)
                    Divider()
                }
                ScrollViewReader { proxy in
                    SettingsTabRoot(tab: tab)
                        .task(id: context.searchTarget) {
                            guard let target = context.searchTarget else { return }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            proxy.scrollTo(target, anchor: .center)
                            context.searchTarget = nil
                        }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: tab) { reveal(tab) }
        .onKeyPress(.init("f"), phases: .down) { key in
            guard key.modifiers == .command else { return .ignored }
            searching = true
            return .handled
        }
    }
}
