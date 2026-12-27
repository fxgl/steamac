import CKrun
import Darwin
import Foundation
import Metal

struct KrunCallError: Error, CustomStringConvertible {
    let call: String
    let message: String

    var description: String { "\(call) failed: \(message)" }
}

@discardableResult
func krun<T>(_ name: String, _ call: (UnsafeMutablePointer<KrunError?>) -> T) throws -> T {
    var error: KrunError?
    let value = call(&error)
    if let error {
        defer { krun_error_destroy(error) }
        var message = ""
        var vtable = KrunPushStrVtable(_num_slots: 1, _reserved1: 0, _reserved2: 0, drop: nil) { data, string in
            guard let data else { return false }
            data.assumingMemoryBound(to: String.self).pointee += String(
                decoding: UnsafeRawBufferPointer(start: string.data, count: string.len), as: UTF8.self)
            return true
        }
        withUnsafeMutablePointer(to: &message) { data in
            withUnsafePointer(to: &vtable) { table in
                var writer = KrunVtableHandle(type_tag: UInt32(KRUN_PUSH_STR_TYPE_TAG), metadata: 0,
                                              vtable_ptr: table, user_data: data)
                krun_error_message(error, &writer)
            }
        }
        throw KrunCallError(call: name, message: message)
    }
    return value
}

func krunHandle(_ name: String, _ call: (UnsafeMutablePointer<KrunError?>) -> UnsafeMutableRawPointer?) throws
    -> UnsafeMutableRawPointer {
    guard let handle = try krun(name, call) else {
        throw KrunCallError(call: name, message: "missing handle")
    }
    return handle
}

func withKrunString<T>(_ string: String, _ body: (KrunStr) throws -> T) rethrows -> T {
    try string.withCString { try body(KrunStr(data: $0, len: string.utf8.count)) }
}

func withKrunPath<T>(_ path: String?, _ body: (KrunPath) throws -> T) rethrows -> T {
    guard let path else { return try body(KrunPath(data: nil, len: 0)) }
    return try path.withCString { pointer in
        try pointer.withMemoryRebound(to: UInt8.self, capacity: path.utf8.count + 1) {
            try body(KrunPath(data: $0, len: path.utf8.count))
        }
    }
}

/// Input devices handed to the window (nil in headless mode). The gamepads are not among them: the
/// guest creates them over fx.pad, fx.pad2, … (PadPort, GamepadBridge).
struct VMInputs {
    let keyboard: InputDevice
    let tablet: InputDevice
    let mouse: InputDevice
}

/// libkrun device configuration and the VMM thread.
final class VM {
    private var builder: KrunVmmBuilder?
    private let handleLock = NSLock()
    private var handle: KrunVmmHandle?
    private var shutdownPending = false
    private(set) var running = false
    private(set) var soundControl: KrunSndControl?
    private var destroySoundControl: krun_snd_control_destroy_fn?
    private let display: DisplayBackend
    private let consolePorts: [AnyObject]
    /// Boot EDID; its mm-per-pixel is reused for every resize (constant DPI).
    let edid: EdidSize.Result
    private var displaySize: (Int, Int, Int, Int)   // px w, h, mm w, h
    private var pendingDisplaySize: (width: Int, height: Int)?
    /// Largest guest display side: Linux virtio-gpu's mode limit. libkrun advertises sides
    /// above 4095 (the EDID detailed timing limit) with a DisplayID extension.
    static let maxDisplaySide = 8192

    /// A macOS guest can expose a paravirtual Metal GPU but no usable nested Hypervisor API
    /// (STEAMAC-15: IpaGetMaximum failed before the first guest instruction).
    struct HostEnvironment {
        var vmmPresent: Int?
        var hypervisorSupported: Int?
        var model: String?
        var gpu: String?

        static var current: HostEnvironment {
            HostEnvironment(vmmPresent: integer("kern.hv_vmm_present"),
                            hypervisorSupported: integer("kern.hv_support"),
                            model: ReportBundle.sysctl("hw.model"),
                            gpu: MTLCreateSystemDefaultDevice()?.name)
        }

        private static func integer(_ name: String) -> Int? {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
            return Int(value)
        }

        var isVirtualMachine: Bool {
            vmmPresent == 1 || model?.lowercased().hasPrefix("virtualmac") == true
                || gpu?.localizedCaseInsensitiveContains("paravirtual") == true
        }

        var rejection: String? {
            if isVirtualMachine {
                return String(localized: "FX Steam Launcher cannot start SteamOS inside a macOS virtual machine. Nested virtualization is not supported. Run the launcher directly on your Mac, not inside a virtual machine.")
            }
            if hypervisorSupported == 0 {
                return String(localized: "Hardware virtualization is unavailable on this system. FX Steam Launcher needs the macOS Hypervisor framework to start SteamOS. Run the launcher directly on a supported Mac.")
            }
            // Older macOS versions may omit a sysctl; absence alone is not a refusal.
            return nil
        }

        var diagnostic: String {
            "kern.hv_vmm_present=\(vmmPresent.map(String.init) ?? "?"), kern.hv_support=\(hypervisorSupported.map(String.init) ?? "?"), hw.model=\(model ?? "?"), GPU=\(gpu ?? "?")"
        }
    }

    init(options o: Options, display: DisplayBackend, console: Console, progressPort: ProgressPort?,
         clockPort: ClockPort?, sleepPort: SleepPort?, padPorts: [PadPort], clipboardPort: ClipboardPort?,
         inputs: VMInputs?, netSocket: String?) throws {
        VM.raiseFileLimit()
        self.display = display
        // libkrun borrows these descriptors through the end of the VMM run.
        let ports: [AnyObject?] = [console, progressPort, clockPort, sleepPort, clipboardPort]
        consolePorts = ports.compactMap { $0 } + padPorts
        edid = EdidSize.resolve(o)
        let (gw, gh) = o.guestSize
        displaySize = (gw, gh, edid.widthMM, edid.heightMM)

        try krun("krun_init_log") { krun_init_log(-1, o.krunLogLevel, UInt32(KRUN_LOG_STYLE_AUTO), 0, $0) }
        let builder = krun_vmm_builder_new()!
        var keepBuilder = false
        defer { if !keepBuilder { krun_vmm_builder_destroy(builder) } }
        try krun("krun_vmm_builder_vcpus") { krun_vmm_builder_vcpus(builder, UInt8(o.cpus), $0) }
        try krun("krun_vmm_builder_ram_mib") { krun_vmm_builder_ram_mib(builder, UInt32(o.memMiB), $0) }
        krun_vmm_builder_shutdown_support(builder, true)

        let payload = try withKrunPath(o.kernel) { kernel in
            try withKrunPath(o.initrd) { initrd in
                try withKrunString(o.cmdline) { cmdline in
                    try krunHandle("krun_payload_load_external") {
                        krun_payload_load_external(kernel, UInt32(KRUN_KERNEL_FORMAT_RAW), initrd, cmdline, $0)
                    }
                }
            }
        }
        krun_vmm_builder_payload(builder, payload)

        let devices = krun_mmio_device_manager_new()!
        var keepDevices = false
        defer { if !keepDevices { krun_mmio_device_manager_destroy(devices) } }

        // Keep the guest's disk order (vda, vdb, ...) and select the raw format explicitly.
        for (i, d) in o.disks.enumerated() {
            let id = "vd" + String(UnicodeScalar(UInt8(97 + i)))
            if !d.readOnly { try DiskLock.hold(d.path) }
            let disk = try withKrunString(id) { name in
                try withKrunPath(d.path) { path in
                    try krunHandle("krun_block_device_new(\(d.path))") {
                        krun_block_device_new(name, path, UInt32(KRUN_DISK_FORMAT_RAW), $0)
                    }
                }
            }
            krun_block_device_set_read_only(disk, d.readOnly)
            krun_mmio_device_manager_add(devices, disk)
            log("disk \(id): \(d.path)\(d.readOnly ? " (ro)" : "")")
        }

        let rng = try krunHandle("krun_rng_device_new", krun_rng_device_new)
        krun_mmio_device_manager_add(devices, rng)
        let balloon = try krunHandle("krun_balloon_device_new", krun_balloon_device_new)
        let freePages = o.freePageReplace ? KRUN_FREE_PAGE_REPORTING_MODE_REPLACE : KRUN_FREE_PAGE_REPORTING_MODE_DEFAULT
        krun_balloon_device_set_free_page_reporting_mode(balloon, UInt32(freePages))
        krun_mmio_device_manager_add(devices, balloon)
        log("memory: free page reporting \(o.freePageReplace ? "replaces freed guest RAM (given back to macOS)" : "madvise()s freed guest RAM (--no-free-page-replace)")")

        // hvc0 uses our PTY. Named ports are separate data channels for host/guest services.
        do {
            let con = krun_console_device_builder()!
            var consumed = false
            defer { if !consumed { krun_console_builder_destroy(con) } }
            try krun("krun_console_builder_add_tty_port") {
                krun_console_builder_add_tty_port(con, KrunStr(data: nil, len: 0), console.slaveFd, $0)
            }
            func addPort(_ portName: String, _ input: Int32, _ output: Int32) throws {
                _ = try withKrunString(portName) { name in
                    try krun("krun_console_builder_add_inout_port(\(portName))") {
                        krun_console_builder_add_inout_port(con, name, input, output, nil, $0)
                    }
                }
            }
            if let p = progressPort { try addPort(ProgressPort.name, p.guestInputFd, p.guestOutputFd) }
            if let p = clockPort { try addPort(ClockPort.name, p.guestInputFd, p.guestOutputFd) }
            if let p = sleepPort { try addPort(SleepPort.name, p.guestInputFd, p.guestOutputFd) }
            for p in padPorts { try addPort(p.name, p.guestInputFd, p.guestOutputFd) }
            if let p = clipboardPort { try addPort(ClipboardPort.name, p.guestInputFd, p.guestOutputFd) }
            consumed = true
            let device = try krunHandle("krun_console_builder_build") { krun_console_builder_build(con, $0) }
            krun_mmio_device_manager_add(devices, device)
        }

        // Simplified ownership lets the guest's steamos user read and write the share.
        if let share = o.share {
            let fs = try withKrunString(Options.shareTag) { tag in
                try withKrunPath(share) { path in
                    try krunHandle("krun_fs_device_new(\(share))") { krun_fs_device_new(tag, path, $0) }
                }
            }
            do {
                // Leave DAX unset. In v2 a size of zero requests a zero-byte mapping.
                try krun("krun_fs_device_set_permission_semantics") {
                    krun_fs_device_set_permission_semantics(fs, UInt32(KRUN_PERMISSION_SEMANTICS_LINUX_SIMPLIFIED), $0)
                }
            } catch {
                krun_fs_device_destroy(fs)
                throw error
            }
            krun_mmio_device_manager_add(devices, fs)
            log("share: \(share) → virtio-fs tag \(Options.shareTag)")
        }

        if o.sound {
            if let new = krunSoundSymbol("krun_snd_device_new", krun_snd_device_new_fn.self),
               let control = krunSoundSymbol("krun_snd_device_control", krun_snd_device_control_fn.self),
               let destroy = krunSoundSymbol("krun_snd_control_destroy", krun_snd_control_destroy_fn.self) {
                let sound = new()
                soundControl = control(sound)
                destroySoundControl = destroy
                krun_mmio_device_manager_add(devices, sound)
            } else {
                log("warning: this libkrun was built without SND=1; no guest audio")
            }
        }

        // GPU: Venus (no virgl GL), host-visible shm window for blobs. virglrenderer (in this
        // process) opens the Vulkan driver named by VKR_VULKAN_DRIVER (its patch 0013).
        setenv("VKR_VULKAN_DRIVER", "@rpath/" + o.vulkanDriver.library, 1)
        setenv("VKR_GPU_BUDGET_MIB", String(o.gpuBudgetMiB), 1)
        OverlayView.vulkanDriver = o.vulkanDriver
        log("gpu: Venus → \(o.vulkanDriver.name), \(o.gpuBudgetMiB) MiB advertised memory budget")
        // Experimental wmtr context type (libkrun 0013): libkrun reads these when it builds the GPU.
        // The setting (or --wmtr-lib / --no-wmtr) decides, not an inherited environment.
        if let lib = o.wmtrLibrary {
            setenv("STEAMAC_WMTR", "1", 1)
            setenv("STEAMAC_WMTR_LIB", lib, 1)
            setenv("WMTR_PRESENT", "overlay", 1)
            setenv("STEAMAC_FRAME_GENERATION", String(LauncherSettings.shared.frameGeneration.rawValue), 1)
            // DXMT frames bypass scanout 0; read their presents for game stats.
            if let runDir = Supervisor.runDir { WmtrFrameFeed.start(in: runDir) }
            log("gpu: wmtr context type offered (experimental), executor \(lib)")
        } else {
            unsetenv("STEAMAC_WMTR")
            unsetenv("STEAMAC_WMTR_LIB")
            unsetenv("WMTR_PRESENT")
            unsetenv("STEAMAC_FRAME_GENERATION")
        }
        GPTK.configure(o.gptk)
        if o.gptk != nil { log("gpu: GPTK enabled (Neptune → D3DMetal)") }
        let flags = o.gpuFlags ?? 0xc0 // VENUS | NO_VIRGL
        var capsets: UInt64 = flags & 0x80 == 0 ? UInt64(KRUN_GPU_CAPSET_VIRGL) : 0
        if flags & 0x40 != 0 { capsets |= UInt64(KRUN_GPU_CAPSET_VENUS) }
        if flags & 0x400 != 0 { capsets |= UInt64(KRUN_GPU_CAPSET_DRM) }
        if let override = o.gpuFlags {
            let hex = String(override, radix: 16)
            setenv("STEAMAC_VIRGL_FLAGS", hex, 1)
            log("gpu: virgl flags 0x\(hex) (command-line override)")
        } else {
            unsetenv("STEAMAC_VIRGL_FLAGS")
        }
        let gpu = try krunHandle("krun_gpu_device_new") { krun_gpu_device_new(capsets, $0) }
        do {
            krun_gpu_device_set_shm_size(gpu, UInt64(o.shmMiB) << 20)
            display.configureDisplay(width: gw, height: gh, widthMM: edid.widthMM, heightMM: edid.heightMM,
                                     refreshHz: o.refreshRate)
            krun_gpu_device_set_display_backend(gpu, try display.makeKrunBackend())
        } catch {
            krun_gpu_device_destroy(gpu)
            throw error
        }
        krun_mmio_device_manager_add(devices, gpu)
        log("display: \(gw)x\(gh) px" + (o.pixelScale > 1 ? " (window \(o.displayWidth)x\(o.displayHeight) pt, Retina \(o.pixelScale)x)" : "")
            + " → \(edid.widthMM)x\(edid.heightMM) mm (\(edid.source)); follows the window size at this DPI")

        if let inputs {
            inputs.keyboard.attach(to: devices)
            inputs.tablet.attach(to: devices)
            inputs.mouse.attach(to: devices)
        }
        if let netSocket { try Gvproxy.attach(to: devices, socket: netSocket) }

        krun_vmm_builder_devices(builder, devices)
        keepDevices = true
        self.builder = builder
        keepBuilder = true
    }

    deinit {
        if let builder { krun_vmm_builder_destroy(builder) }
        if let handle { krun_vmm_handle_destroy(handle) }
        if let soundControl { destroySoundControl?(soundControl) }
    }

    /// A Finder launch starts with a soft RLIMIT_NOFILE of 256. virglrenderer runs in this process
    /// (render server and workers are threads) and every host-visible guest allocation is a POSIX
    /// shm: about four descriptors per mapped allocation (the memory's shm, the blob, the blob's
    /// resource, libkrun's export). A game past a few dozen of them ran out: the blob export failed
    /// ("proxy: invalid reply for blob"), then shm_open in vkAllocateMemory, and the guest's Venus
    /// context died at the memory's first use (STEAMAC-G). The soft limit goes to the most the
    /// kernel allows a process (kern.maxfilesperproc, at most the hard limit).
    static func raiseFileLimit() {
        var rl = rlimit()
        var perProc: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard getrlimit(RLIMIT_NOFILE, &rl) == 0,
              sysctlbyname("kern.maxfilesperproc", &perProc, &size, nil, 0) == 0, perProc > 0 else {
            log("warning: RLIMIT_NOFILE / kern.maxfilesperproc unreadable: \(String(cString: strerror(errno)))")
            return
        }
        let want = min(rl.rlim_max, rlim_t(perProc))
        guard rl.rlim_cur < want else { return }
        let was = rl.rlim_cur
        rl.rlim_cur = want
        if setrlimit(RLIMIT_NOFILE, &rl) == 0 {
            log("file descriptors: soft limit \(was) → \(want)")
        } else {
            log("warning: setrlimit(RLIMIT_NOFILE, \(want)): \(String(cString: strerror(errno))); soft limit stays \(was)")
        }
    }

    /// Runs the VMM on a dedicated thread. libkrun exit()s the process when the guest stops.
    func start() {
        guard let builder else { return }
        self.builder = nil
        running = true
        VMMemoryDiagnostics.shared.start()
        let t = Thread {
            do {
                let vmm = try krunHandle("krun_vmm_builder_build") { krun_vmm_builder_build(builder, $0) }
                let handle: KrunVmmHandle
                do {
                    handle = try krunHandle("krun_vmm_handle") { krun_vmm_handle(vmm, $0) }
                } catch {
                    krun_vmm_destroy(vmm)
                    throw error
                }
                let shutdownPending = self.handleLock.withLock {
                    self.handle = handle
                    if let size = self.pendingDisplaySize {
                        self.pendingDisplaySize = nil
                        self.applyDisplaySize(width: size.width, height: size.height)
                    }
                    return self.shutdownPending
                }
                if shutdownPending { _ = self.requestShutdown() }
                try krun("krun_vmm_run_and_exit") { krun_vmm_run_and_exit(vmm, $0) }
                fatal("libkrun returned without reporting a startup error")
            } catch {
                fatal(String(describing: error))
            }
        }
        t.name = "krun-vmm"
        t.stackSize = 16 << 20
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Ask the guest to switch to `width`x`height` px at the boot DPI, up to the EDID physical
    /// size limit (any thread; libkrun regenerates the EDID and notifies the guest).
    func resizeDisplay(width: Int, height: Int) {
        handleLock.withLock {
            guard handle != nil else {
                // The GPU accepts resizes only after the builder registers it.
                pendingDisplaySize = (width, height)
                return
            }
            applyDisplaySize(width: width, height: height)
        }
    }

    /// Called with handleLock held so newer requests cannot overtake startup replay.
    private func applyDisplaySize(width: Int, height: Int) {
        let (wmm, hmm) = edid.millimetres(width, height)
        guard (width, height, wmm, hmm) != displaySize else { return }
        let r = display.resize(width: width, height: height, widthMM: wmm, heightMM: hmm)
        if r < 0 {
            log("display: resize to \(width)x\(height) failed: \(r) (\(String(cString: strerror(-r))))")
            return
        }
        displaySize = (width, height, wmm, hmm)
        log("display: resized to \(width)x\(height) px (\(wmm)×\(hmm) mm)")
    }

    private func control(_ name: String, _ operation: (KrunVmmHandle?, UnsafeMutablePointer<KrunError?>) -> KrunResult) throws {
        guard let handle = handleLock.withLock({ handle }) else {
            throw KrunCallError(call: name, message: "VM is still starting")
        }
        try krun(name) { operation(handle, $0) }
    }

    func pause() throws { try control("krun_vmm_handle_pause", krun_vmm_handle_pause) }
    func resume() throws { try control("krun_vmm_handle_resume", krun_vmm_handle_resume) }

    /// Press the guest power key (gpio-keys); logind shuts down SteamOS.
    @discardableResult
    func requestShutdown() -> Bool {
        let queued = handleLock.withLock {
            guard handle == nil else { return false }
            shutdownPending = true
            return true
        }
        if queued { return true }
        do {
            try control("krun_vmm_handle_shutdown", krun_vmm_handle_shutdown)
            return true
        } catch {
            log("shutdown: \(error)")
            return false
        }
    }
}
