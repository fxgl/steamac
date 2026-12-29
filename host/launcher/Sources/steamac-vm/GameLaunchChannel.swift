import Foundation

/// Finder passes arguments only to a new process. Before starting another VM, hand the App ID
/// to the windowed guest using this disk. A renamed disk or a symlink still has the same key.
final class GameLaunchChannel {
    private static func name(_ disk: String) -> CFString? {
        var st = stat()
        guard stat(disk, &st) == 0 else { return nil }
        return "es.fxgam.steamac.launch.\(getuid()).\(st.st_dev).\(st.st_ino)" as CFString
    }

    enum Delivery { case noSession, accepted, unavailable }

    static func forward(_ appid: Int, disk: String) -> Delivery {
        guard let name = name(disk), let port = CFMessagePortCreateRemote(nil, name) else { return .noSession }
        // A successful send alone doesn't mean the VM can accept a game during shutdown.
        // Never start a second VM or resend a request whose reply timed out.
        var reply: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(port, Int32(appid), nil, 1, 3, CFRunLoopMode.defaultMode.rawValue, &reply)
        // A nil callback result can arrive as an empty CFData, not a nil pointer.
        let data = reply?.takeRetainedValue()
        guard status == kCFMessagePortSuccess, let data, CFDataGetLength(data) == 1,
              CFDataGetBytePtr(data)[0] == 1 else { return .unavailable }
        return .accepted
    }

    private let launch: (Int) -> Bool
    private var port: CFMessagePort?

    init?(disk: String, launch: @escaping (Int) -> Bool) {
        guard let name = Self.name(disk) else { return nil }
        self.launch = launch
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        guard let port = CFMessagePortCreateLocal(nil, name, { _, id, _, info in
            guard let info, id > 0,
                  Unmanaged<GameLaunchChannel>.fromOpaque(info).takeUnretainedValue().launch(Int(id)) else { return nil }
            return Unmanaged.passRetained(Data([1]) as CFData)
        }, &context, nil) else { return nil }
        self.port = port
        CFMessagePortSetDispatchQueue(port, .main)
    }

    deinit { if let port { CFMessagePortInvalidate(port) } }
}
