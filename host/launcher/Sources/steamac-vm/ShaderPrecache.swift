import Combine
import Foundation

/// Tells SteamOS's shader pre-compilation (steam-shader-precache, through the progress agent) whether it
/// may run (Settings > Shaders) and which shaders were cleared here: it remembers what it has compiled
/// and would not do that again. What is sent before the agent opens its port is lost, so clears wait
/// for it. Main thread only.
final class ShaderPrecache {
    private let send: (String) -> Void
    private var enabled: Bool
    private var connected = false
    private var pending: Set<Int> = []
    private var subscription: AnyCancellable?

    init(settings: LauncherSettings, send: @escaping (String) -> Void) {
        self.send = send
        enabled = settings.compileShadersAhead
        subscription = settings.$compileShadersAhead.dropFirst().removeDuplicates().sink { [weak self] on in
            log("shaders: pre-compilation \(on ? "on" : "off")")
            self?.enabled = on
            self?.sync()
        }
    }

    /// The agent opened its port: at every start of SteamOS, and when the agent restarts.
    func agentConnected() {
        connected = true
        sync()
    }

    /// nil: everything. What is kept for Steam (0) can be any game's, SteamOS starts over with all.
    func cleared(_ app: Int?) {
        pending.insert(app ?? 0)
        sync()
    }

    private func sync() {
        guard connected else { return }
        send("shaders-ahead \(enabled ? 1 : 0)")
        for app in pending.sorted() { send("shaders-cleared \(app)") }
        pending = []
    }
}
