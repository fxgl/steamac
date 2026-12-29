import SwiftUI

/// Only the open game card needs artwork. Steam's library cache stays inside SteamOS.
final class GameIcons {
    private var request: (id: Int, receive: (Data) -> Void)?
    private let port: ProgressPort

    init(port: ProgressPort) { self.port = port }

    func load(_ id: Int, receive: @escaping (Data) -> Void) {
        request = (id, receive)
        port.send("game-icon \(id)")
    }

    func handle(_ line: String) -> Bool {
        guard line.hasPrefix("game-icon ") else { return false }
        let fields = line.split(separator: " ", maxSplits: 2)
        guard let request, fields.count == 3, Int(fields[1]) == request.id,
              fields[2].utf8.count <= 349528, let data = Data(base64Encoded: String(fields[2])) else { return true }
        self.request = nil
        request.receive(data)
        return true
    }
}

struct GameShortcutIcon: NSViewRepresentable {
    let appid: Int
    let title: String
    let icons: GameIcons?

    func makeNSView(context: Context) -> IconView { IconView() }

    func updateNSView(_ view: IconView, context: Context) {
        guard view.shortcut?.appid != appid || view.shortcut?.title != title else { return }
        view.shortcut = GameShortcut(appid: appid, title: title, data: nil)
        icons?.load(appid) { [weak view] data in
            view?.shortcut = GameShortcut(appid: appid, title: title, data: data)
        }
        view.setAccessibilityLabel(title)
    }

    final class IconView: NSView, NSDraggingSource {
        var shortcut: GameShortcut? { didSet { needsDisplay = true } }

        override func draw(_ dirtyRect: NSRect) { shortcut?.image.draw(in: bounds) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        private var pendingDrag: NSEvent?
        override func mouseDown(with event: NSEvent) { pendingDrag = nil }
        override func mouseUp(with event: NSEvent) { pendingDrag = nil }

        override func mouseDragged(with event: NSEvent) {
            guard let shortcut, pendingDrag == nil else { return }
            pendingDrag = event
            shortcut.prepare { [weak self] result in
                guard let self, self.pendingDrag === event, let window = self.window else { return }
                switch result {
                case .success(let url):
                    let item = NSDraggingItem(pasteboardWriter: url as NSURL)
                    item.setDraggingFrame(self.bounds, contents: shortcut.image)
                    self.beginDraggingSession(with: [item], event: event, source: self)
                case .failure(let error):
                    NSAlert(error: error).beginSheetModal(for: window)
                }
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            // Dock keeps the URL. Offering .link makes Finder create an alias instead of a copy.
            context == .outsideApplication ? .copy : []
        }
    }
}

/// Dock needs an existing application URL before it will accept the drag, and keeps that
/// reference after the launcher quits. Keep the originals in Application Support, not /tmp.
final class GameShortcut {
    let appid: Int
    let title: String
    let image: NSImage
    private let raster: CGImage
    private let hasArtwork: Bool
    // Serialize Finder resource-fork writes and keep ICNS encoding off the event thread.
    private static let writer = DispatchQueue(label: "steamac.game-shortcuts", qos: .userInitiated)

    @MainActor init(appid: Int, title: String, data: Data?) {
        self.appid = appid
        self.title = title
        hasArtwork = data != nil
        raster = GameArtwork.image(appid: appid, title: title, data: data)
        image = NSImage(cgImage: raster, size: NSSize(width: 128, height: 128))
    }

    func prepare(_ completion: @escaping @MainActor (Result<URL, Error>) -> Void) {
        Self.writer.async {
            let root = URL(fileURLWithPath: AppBundle.appSupportDir, isDirectory: true).appendingPathComponent("Shortcuts")
            let result = Result { try self.application(in: root) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private var fileName: String {
        let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let clean = title.components(separatedBy: unsafe).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var name = ""
        for c in clean {
            guard name.utf8.count + c.utf8.count <= 240 else { break }
            name.append(c)
        }
        return (name.isEmpty ? "Steam \(appid)" : name) + ".app"
    }

    func application(in root: URL) throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(String(appid), isDirectory: true)
        let url = folder.appendingPathComponent(fileName, isDirectory: true)
        let identifier = "es.fxgam.steamac.game.\(appid)"
        let contents = url.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("MacOS/launch")
        let existing = fm.fileExists(atPath: url.path)
        if existing {
            guard let bundle = Bundle(url: url), bundle.bundleIdentifier == identifier,
                  fm.isExecutableFile(atPath: executable.path) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            // Upgrade the original in place: Dock bookmarks the bundle and it may already
            // have better artwork than this card (the guest can still be loading).
            if !hasArtwork || bundle.object(forInfoDictionaryKey: "SteamacArtwork") as? Bool == true {
                if var info = bundle.infoDictionary, info["LSUIElement"] as? Bool != true {
                    info["LSUIElement"] = true
                    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
                    try plist.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
                    LSRegisterURL(url as CFURL, true)
                }
                return url
            }
        }
        let launcher = AppBundle.resources != nil ? Bundle.main.bundleURL :
            Bundle.main.bundleURL.appendingPathComponent("FX Steam Launcher.app")
        // Never put guest text in the executable. Prefer the originating launcher; resolve by
        // bundle ID if the user later moves it. -n delivers arguments even with a running VM.
        let path = launcher.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        launcher='\(path)'
        if [ -d "$launcher" ]; then
            exec /usr/bin/open -n -a "$launcher" --args --launch-game \(appid)
        fi
        exec /usr/bin/open -n -b es.fxgam.steamac --args --launch-game \(appid)

        """
        // The helper exits as soon as `open` returns. If it's a foreground app, loginwindow
        // can terminate its still-windowless subordinate launcher before the VM shows up.
        let info: [String: Any] = ["CFBundleIdentifier": identifier,
            "CFBundleName": title, "CFBundlePackageType": "APPL", "CFBundleExecutable": "launch",
            "CFBundleIconFile": "Game.icns", "CFBundleVersion": "1", "LSUIElement": true, "SteamacArtwork": hasArtwork]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let icon = try GameArtwork.icns(raster)
        if !existing {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        }
        do {
            if !existing {
                try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: false)
                try Data(script.utf8).write(to: executable)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            }
            try icon.write(to: contents.appendingPathComponent("Resources/Game.icns"), options: .atomic)
            try plist.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
            // macOS 26 otherwise shrinks the artwork onto a second, gray tile. Keep the
            // bundle icon too: copies to volumes without resource forks lose Finder icons.
            if #available(macOS 26, *), let finderIcon = NSImage(data: icon) {
                NSWorkspace.shared.setIcon(finderIcon, forFile: url.path, options: [])
            }
        } catch {
            if !existing { try? fm.removeItem(at: url) }
            throw error
        }
        return url
    }
}
