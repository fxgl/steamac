import Foundation

/// The Intel worker, not the ARM launcher, loads Apple's D3DMetal framework.
struct GPTK {
    let framework: String
    let worker: String
    let adapter: String

    init(framework: String, overrides: [String: String] = [:]) {
        self.framework = framework
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let host = exe.resolvingSymlinksInPath().deletingLastPathComponent().path + "/host"
        let helpers = AppBundle.resources ?? host + "/libexec"
        let libraries = AppBundle.resources == nil ? host + "/lib" : Bundle.main.bundlePath + "/Contents/Frameworks"
        worker = overrides["RENDER_SERVER_EXEC_PATH"] ?? helpers + "/virgl_render_server"
        adapter = overrides["NPT_D3D12_LIBRARY_PATH"] ?? libraries + "/libd3dmetal-native.dylib"
    }

    static func validFramework(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let base = path + "/Versions/A/"
        return ["D3DMetal", "Resources/libmetalirconverter.dylib", "Resources/libdxccontainer.dylib"].allSatisfy {
            let file = AppBundle.ResourceStatus(path: base + $0)
            return file.regular && file.readable
        }
    }

    // A previous Intel worker can survive a standalone Venus-only renderer rebuild.
    private static let hasNeptune: Bool = {
        guard let renderer = dlopen("@rpath/libvirglrenderer.1.dylib", RTLD_LAZY | RTLD_LOCAL) else { return false }
        defer { dlclose(renderer) }
        guard let query = dlsym(renderer, "virgl_renderer_get_cap_set") else { return false }
        typealias GetCapSet = @convention(c) (UInt32, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt32>) -> Void
        var version: UInt32 = 0, size: UInt32 = 0
        unsafeBitCast(query, to: GetCapSet.self)(7, &version, &size)
        return size != 0
    }()

    var unavailableReason: String? {
        guard Self.validFramework(framework) else {
            return String(localized: "Choose a complete D3DMetal.framework from Apple’s Game Porting Toolkit.")
        }
        guard AppBundle.ResourceStatus(path: worker).usable,
              FileManager.default.isReadableFile(atPath: adapter), Self.hasNeptune else {
            return String(localized: "This build is missing the GPTK renderer.")
        }
        guard FileManager.default.isExecutableFile(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
                || FileManager.default.isExecutableFile(atPath: "/usr/libexec/rosetta/runtime") else {
            return String(localized: "Install Rosetta to use GPTK.")
        }
        return nil
    }

    /// Configure libkrun and its worker together. Inherited environment variables must
    /// never opt a normal VM into an additional guest-to-host graphics channel.
    static func configure(_ runtime: GPTK?) {
        func set(_ name: String, _ value: String?, overwrite: Bool = true) {
            if let value { setenv(name, value, overwrite ? 1 : 0) } else { unsetenv(name) }
        }
        set("STEAMAC_NEPTUNE", runtime == nil ? nil : "1")
        set("NPT_CAPSET_D3D12", runtime == nil ? nil : "1")
        set("NPT_BACKEND", runtime == nil ? nil : "d3dmetal")
        set("D3DMETAL_FRAMEWORK_PATH", runtime?.framework)
        set("RENDER_SERVER_EXEC_PATH", runtime?.worker)
        set("NPT_D3D12_LIBRARY_PATH", runtime?.adapter)
        set("NPT_D3D11_LIBRARY_PATH", runtime?.adapter)
        set("NPT_DXGI_LIBRARY_PATH", runtime?.adapter)
        // Use per-command-buffer residency. Committing the set for each new buffer stalled Neptune under memory pressure.
        set("DMN_RESIDENCY_SET", runtime == nil ? nil : "0", overwrite: false)
    }
}
