import AppKit
import SwiftUI

/// "Steam client" choice (LauncherSettings.SteamClient) in the SteamOS setup assistant; Settings >
/// Advanced has its own row with the "applies on next start" caption.
/// Bound to `steamClient`, which every boot passes as `steamac.steam_client=`.
struct SteamClientPicker: View {
    @ObservedObject var settings: LauncherSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Steam client", selection: $settings.steamClient) {
                ForEach(LauncherSettings.SteamClient.allCases) { Text(verbatim: SteamClientPicker.itemTitle($0)).tag($0) }
            }
            Text(verbatim: settings.steamClient.detail + " " + LauncherSettings.SteamClient.switchNote)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    static func itemTitle(_ c: LauncherSettings.SteamClient) -> String {
        c == .deck ? String(localized: "\(c.title) (default)") : c.title
    }

}
