import Darwin
import Foundation

/// The shader store (host/shader-store, libsteamac_shader_store.dylib in Frameworks): translated and
/// compiled shaders of every graphics path in one place, one budget (Settings > Shaders), evicted
/// by last use. Opened in the VM process before the Vulkan drivers start: they find its C functions
/// with dlsym(RTLD_DEFAULT, ...) and keep their own caches when it is missing or not open. The game
/// in focus, or else the one compiled ahead, is reported so its entries are counted to it.
///
/// STEAMAC_SHADER_STORE_DIR replaces the directory (A/B runs, tests); the default is
/// ~/Library/Caches/<defaults domain>/shader-store, so a separate STEAMAC_DEFAULTS_DOMAIN gets a
/// separate store as well as separate settings.
enum ShaderStore {
    struct Stats {
        var entries: UInt64 = 0
        var bytes: UInt64 = 0
        var budget: UInt64 = 0
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        var puts: UInt64 = 0
        var evicted: UInt64 = 0
        var corrupt: UInt64 = 0
    }

    /// Settings > Shaders "Shader cache size" choices, GB
    static let budgetChoices = [2, 4, 8, 16, 32]
    static let defaultBudgetGiB = 4

    private typealias OpenFn = @convention(c) (UnsafePointer<CChar>, UInt64) -> Int32
    private typealias FlushFn = @convention(c) () -> Void
    private typealias SetAppFn = @convention(c) (UInt32) -> Void
    private typealias SetBudgetFn = @convention(c) (UInt64) -> Void
    private typealias ClearFn = @convention(c) () -> Int32
    private typealias StatsFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ClearAppFn = @convention(c) (UInt32) -> Int32
    private typealias UsageFn = @convention(c) (UnsafeMutableRawPointer?, Int) -> Int64

    private static var library: UnsafeMutableRawPointer?
    private(set) static var isOpen = false
    /// The directory of the open store (nil before open / when it failed)
    private(set) static var directory: String?

    /// Mesa's own shader cache, written only by KosmicKrisp before the store (1.10 and older):
    /// removed once the store is open
    static let legacyMesaCache = NSHomeDirectory() + "/.cache/mesa_shader_cache"
    private static let legacyRemovedKey = "shaderStoreRemovedLegacyMesaCache"

    private static func symbol<T>(_ name: String, _: T.Type) -> T? {
        guard let library, let p = dlsym(library, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    static func defaultDirectory(domain: String) -> String {
        if let dir = ProcessInfo.processInfo.environment["STEAMAC_SHADER_STORE_DIR"], !dir.isEmpty { return dir }
        return NSHomeDirectory() + "/Library/Caches/" + domain + "/shader-store"
    }

    /// Loads the bundled library (RTLD_GLOBAL, for the drivers' dlsym) and opens the store
    static func open(settings: LauncherSettings) {
        guard let frameworks = Bundle.main.privateFrameworksPath else { return }
        let path = frameworks + "/libsteamac_shader_store.dylib"
        guard FileManager.default.fileExists(atPath: path) else {
            log("shader store: \(path) not bundled; the Vulkan drivers keep their own caches")
            return
        }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL) else {
            log("shader store: cannot load \(path): \(String(cString: dlerror()))")
            return
        }
        library = handle
        let dir = defaultDirectory(domain: LauncherSettings.domain)
        let budget = UInt64(max(1, settings.shaderCacheGiB)) << 30
        guard let open = symbol("steamac_store_open", OpenFn.self),
              dir.withCString({ open($0, budget) }) == 0 else {
            log("shader store: cannot open \(dir); the Vulkan drivers keep their own caches")
            return
        }
        isOpen = true
        directory = dir
        let s = stats()
        log("shader store: \(dir), \(s.entries) entries, \(megabytes(s.bytes)) of \(settings.shaderCacheGiB) GB")
        removeLegacyMesaCache(settings: settings)
    }

    /// The game on screen, nil for Steam itself. Main thread only, as `compiledAhead`.
    static var focusedApp: Int? { didSet { if focusedApp != oldValue { setApp() } } }
    /// The game whose shaders SteamOS compiles ahead of it (ShaderCompileMonitor): that goes on while
    /// Steam is on screen, and the shaders are the game's. The game on screen comes first.
    static var compiledAhead: Int? { didSet { if compiledAhead != oldValue { setApp() } } }

    private static func setApp() {
        guard isOpen else { return }
        symbol("steamac_store_set_app", SetAppFn.self)?(UInt32(clamping: focusedApp ?? compiledAhead ?? 0))
    }

    static func setBudget(gib: Int) {
        guard isOpen else { return }
        symbol("steamac_store_set_budget", SetBudgetFn.self)?(UInt64(max(1, gib)) << 30)
    }

    /// After a successful `clear`, on the main queue.
    static var onCleared: ((_ app: Int?) -> Void)?

    /// nil clears everything. App 0 owns shaders last used outside a game.
    static func clear(app: Int?) -> Bool {
        guard isOpen else { return false }
        let ok: Bool
        if let app {
            ok = symbol("steamac_store_clear_app", ClearAppFn.self)?(UInt32(clamping: app)) == 0
        } else {
            ok = symbol("steamac_store_clear", ClearFn.self)?() == 0
        }
        let scope = app.map { "shaders for app \($0)" } ?? "all shaders"
        log("shader store: \(ok ? "cleared" : "failed to clear") \(scope)")
        if ok { DispatchQueue.main.async { onCleared?(app) } }
        return ok
    }

    struct Usage: Hashable {
        var entries: UInt64
        var bytes: UInt64
    }

    /// By the game that used them last (0: Steam, gamescope and other use outside a game), largest first
    static func usageByApp() -> [(app: Int, usage: Usage)] {
        guard isOpen, let fn = symbol("steamac_store_usage_by_app", UsageFn.self) else { return [] }
        // struct steamac_store_app_usage { uint32_t app; uint64_t entries, bytes; }: 24 bytes
        return rows(fn, stride: 24) { p in
            (Int(p.load(as: UInt32.self)), Usage(entries: p.load(fromByteOffset: 8, as: UInt64.self),
                                                 bytes: p.load(fromByteOffset: 16, as: UInt64.self)))
        }
    }

    /// By namespace (graphics path and format), largest first
    static func usageByNamespace() -> [(namespace: String, usage: Usage)] {
        guard isOpen, let fn = symbol("steamac_store_usage_by_namespace", UsageFn.self) else { return [] }
        // struct steamac_store_namespace_usage { char ns[65]; uint64_t entries, bytes; }: 88 bytes
        return rows(fn, stride: 88) { p in
            (String(cString: p.assumingMemoryBound(to: CChar.self)),
             Usage(entries: p.load(fromByteOffset: 72, as: UInt64.self), bytes: p.load(fromByteOffset: 80, as: UInt64.self)))
        }
    }

    private static func rows<T>(_ fn: UsageFn, stride: Int, _ decode: (UnsafeRawPointer) -> T) -> [T] {
        let count = Int(fn(nil, 0))
        guard count > 0 else { return [] }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: count * stride, alignment: 8)
        defer { buffer.deallocate() }
        let written = min(count, max(0, Int(fn(buffer, count))))
        return (0..<written).map { decode(UnsafeRawPointer(buffer + $0 * stride)) }
    }

    static func stats() -> Stats {
        var s = Stats()
        guard isOpen, let fn = symbol("steamac_store_stats", StatsFn.self) else { return s }
        _ = withUnsafeMutableBytes(of: &s) { fn($0.baseAddress!) }
        return s
    }

    /// Commits what is queued (the guest shuts down; the VM process ends with _exit, which skips
    /// atexit) and logs the session's counts
    static func flush() {
        guard isOpen else { return }
        symbol("steamac_store_flush", FlushFn.self)?()
        let s = stats()
        log("shader store: \(s.hits) hits, \(s.misses) misses, \(s.puts) written, \(s.evicted) evicted, \(s.corrupt) corrupt; \(megabytes(s.bytes)) in \(s.entries) entries")
    }

    static func megabytes(_ bytes: UInt64) -> String {
        bytes >= 1 << 30 ? String(format: "%.1f GB", Double(bytes) / Double(1 << 30))
            : String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .memory  // binary, as the budget choices (4 GB = 4 GiB)
        f.allowedUnits = [.useMB, .useGB]
        return f
    }()

    /// For Settings: in the user's language and number format ("43 МБ", "4 ГБ")
    static func displaySize(_ bytes: UInt64) -> String {
        sizeFormatter.string(fromByteCount: Int64(clamping: bytes))
    }

    private static func removeLegacyMesaCache(settings: LauncherSettings) {
        guard !settings.defaults.bool(forKey: legacyRemovedKey) else { return }
        settings.defaults.set(true, forKey: legacyRemovedKey)
        guard FileManager.default.fileExists(atPath: legacyMesaCache) else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                try FileManager.default.removeItem(atPath: legacyMesaCache)
                log("shader store: removed the old Mesa shader cache \(legacyMesaCache)")
            } catch {
                log("shader store: cannot remove the old Mesa shader cache \(legacyMesaCache): \(error)")
            }
        }
    }
}
