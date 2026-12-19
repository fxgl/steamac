import AppKit
import CKrun
import Foundation

/// `--overlay-preview`: the boot overlay in a real window without a VM, for design review. A
/// scripted boot (console and fx.progress lines at a realistic pace) runs from the intro to
/// "ready" and the exit, then starts again after a pause. ⌘R (Preview > Replay Boot) restarts
/// it at once.
enum OverlayPreview {
    /// (seconds after the previous line, console bytes, fx.progress lines)
    private typealias Beat = (delay: Double, console: String, guest: String)

    static func run(_ o: Options) -> Never {
        let app = SteamacApplication.shared
        app.setActivationPolicy(.regular)
        let display = DisplayBackend()
        let renderer = Renderer()
        let presenter = Presenter(display: display, renderer: renderer)
        display.sink = presenter
        let W = o.displayWidth, H = o.displayHeight
        let wc = WindowController(title: "FX Steam Launcher — boot preview", width: W, height: H, renderer: renderer,
                                  inputs: nil, mouseMode: .auto)
        presenter.view = wc.view
        wc.onCloseRequest = { exit(0) }

        let port: ProgressPort
        do { port = try ProgressPort() } catch { fatal("\(error)") }
        var progress = BootProgress()
        port.start { line in progress.guestLine(line) }
        var splitter = LineSplitter()

        // A black guest picture behind the overlay, through the real display vtable.
        let ctx = display.makeKrunContext()!
        defer { krun_display_context_destroy(ctx) }
        let fmt = UInt32(KRUN_RESOURCE_FORMAT_B_G_R_X)
        _ = krun_display_context_configure_scanout_frame(ctx, 0, UInt32(W), UInt32(H), fmt, nil)
        var id: UInt32 = 0
        _ = krun_display_context_alloc_frame(ctx, 0, &id, nil)
        var frame = KrunBytesMut()
        _ = krun_display_context_frame_buffer(ctx, id, &frame, nil)
        memset(frame.data!, 0, frame.len)
        _ = krun_display_context_present_frame(ctx, 0, id, nil, nil)

        let ok = "[\u{1b}[0;32m  OK  \u{1b}[0m] "
        var script: [Beat] = [
            (2.5, "[    0.000000] Booting Linux on physical CPU 0x0000000000 [0x610f0000]\n", ""),
            (1.5, "steamac-init: switching to rootfs-A (/dev/vda4), init /sbin/init\r\n\r\nWelcome to \u{1b}[1mSteamOS\u{1b}[0m!\r\n", ""),
        ]
        for i in 1...40 { script.append((0.08, "\(ok)Started Example Service \(i).\r\n", "")) }
        script += [
            (0.6, "\(ok)Reached target \u{1b}[0;1;39mGraphical Interface\u{1b}[0m.\r\n",
             "stage session 100 Starting Steam session\nstage steam-check 100 Checking for Steam updates\n"),
        ]
        for i in stride(from: 5, through: 100, by: 5) {
            script.append((0.12, "", "stage steam-download \(i) Downloading Steam update\nlog \(662 * i / 100) / 662 MB · 12.4 MB/s\n"))
        }
        script += [
            (0.4, "", "stage steam-install 100 Installing\nstage steam-start -1 Starting Steam\n"),
            (2.5, "", "ready\n"),
        ]

        var generation = 0
        func replay() {
            generation += 1
            let mine = generation
            progress = BootProgress()
            wc.attach(progress: progress)
            splitter = LineSplitter()
            wc.overlay.show()
            var at = 0.0
            for beat in script {
                at += beat.delay
                DispatchQueue.main.asyncAfter(deadline: .now() + at) {
                    guard mine == generation else { return }
                    if !beat.console.isEmpty {
                        var bytes = Array(beat.console.utf8)
                        bytes.withUnsafeMutableBytes { p in splitter.feed(UnsafeRawBufferPointer(p)) { progress.consoleLine($0) } }
                    }
                    if !beat.guest.isEmpty { _ = beat.guest.withCString { Darwin.write(port.guestOutputFd, $0, strlen($0)) } }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + at + 4) {
                if mine == generation { replay() }
            }
        }

        let menu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu!.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(appItem)
        let previewItem = NSMenuItem()
        previewItem.submenu = NSMenu(title: "Preview")
        let replayItem = ClosureMenuItem(title: "Replay Boot", keyEquivalent: "r") { wc.overlay.hide(animated: false); replay() }
        previewItem.submenu!.addItem(replayItem)
        previewItem.submenu!.addItem(.separator())
        let names: [BootLaunchLogo.SparkStyle: String] = [
            .lattice45: "Sparks: Lattice 45°", .lattice90: "Sparks: Lattice 90°", .smooth: "Sparks: Smooth",
            .ragged: "Sparks: Ragged", .gravity: "Sparks: Gravity",
        ]
        var styleItems: [NSMenuItem] = []
        for (i, style) in BootLaunchLogo.SparkStyle.allCases.enumerated() {
            let item = ClosureMenuItem(title: names[style]!, keyEquivalent: "\(i + 1)") {
                BootLaunchLogo.sparkStyle = style
                for (j, other) in styleItems.enumerated() { other.state = j == i ? .on : .off }
                wc.overlay.hide(animated: false)
                replay()
            }
            item.state = style == BootLaunchLogo.sparkStyle ? .on : .off
            styleItems.append(item)
            previewItem.submenu!.addItem(item)
        }
        menu.addItem(previewItem)
        app.mainMenu = menu

        wc.show()
        app.activate(ignoringOtherApps: true)
        replay()
        NSApp.run()
        exit(0)
    }
}

/// A menu item that runs a closure.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }
}
