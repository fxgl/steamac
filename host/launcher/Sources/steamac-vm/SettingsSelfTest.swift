import AppKit
import SwiftUI

/// `--selftest-settings [--selftest-out DIR]`: open the Settings window without a VM, write
/// DIR/settings-<tab>.png for every tab (command-line overrides of this run are shown as in a
/// real run), then DIR/settings-create-disk.png of the "Create New Disk…" window,
/// DIR/settings-first-run*.png of the first-run setup assistant's steps, DIR/settings-what-is-sent.png (the crash
/// reports popover), DIR/settings-display-presets.png (window size popup open; screen capture),
/// DIR/settings-display-custom.png (Custom… fields) and DIR/settings-advanced-custom.png (custom VM
/// size with its warnings), and check that each capture has content.
/// Also checks that crash-report scrubbing redacts the user, host, computer and Bonjour names,
/// that a guest process's GPU teardown is no crash report (LineScanner), and the automatic VM size
/// (VMSizing) on simulated Macs, the update check's version ordering and release selection,
/// the Mac time zone and clock format kernel parameters (MacTime), and the clipboard port's frame codec and
/// concealed-item filter (ClipboardSync), plus shared-library preferences and boot arguments.
enum SettingsSelfTest {
    private static func frameGenerationSelfCheck() -> [String] {
        let domain = "es.fxgam.steamac.selftest-frame-generation-\(UUID().uuidString)"
        let previousDomain = getenv("STEAMAC_DEFAULTS_DOMAIN").map { String(cString: $0) }
        setenv("STEAMAC_DEFAULTS_DOMAIN", domain, 1)
        let settings = LauncherSettings()
        defer {
            settings.defaults.removePersistentDomain(forName: domain)
            if let previousDomain { setenv("STEAMAC_DEFAULTS_DOMAIN", previousDomain, 1) }
            else { unsetenv("STEAMAC_DEFAULTS_DOMAIN") }
        }
        var failures: [String] = []
        if settings.frameGeneration { failures.append("frame generation: default must be off") }
        settings.noteBoot(overrides: [:], autoCapture: nil)
        settings.frameGeneration = true
        if !LauncherSettings().frameGeneration { failures.append("frame generation: not persisted") }
        if settings.restartPending { failures.append("frame generation: restart offered for a live change") }
        let payload = settings.profilePayload()
        var profile = GameProfile()
        profile.frameGeneration = false
        settings.setProfile(profile, for: 42)
        profile.frameGeneration = true
        settings.setProfile(profile, for: 43)
        let saved = LauncherSettings()
        if saved.frameGenerationEnabled(for: 42) || !saved.frameGenerationEnabled(for: 44) {
            failures.append("frame generation: failed to override On or inherit the default")
        }
        saved.frameGeneration = false
        if !saved.frameGenerationEnabled(for: 43) || saved.frameGenerationEnabled(for: 44)
            || saved.profilePayload() != payload || saved.wmtr || saved.gptk {
            failures.append("frame generation: failed to override Off independently of guest graphics")
        }
        saved.selectEngine(.moltenvk, for: 43)
        if saved.profile(for: 43).frameGeneration != true { failures.append("frame generation: engine change lost override") }
        saved.removeGame(43)
        if LauncherSettings().frameGenerationEnabled(for: 43) { failures.append("frame generation: reset lost inheritance") }
        let legacy = try? JSONDecoder().decode(GameProfile.self, from: Data(#"{"env":"DXVK_HUD=1"}"#.utf8))
        if legacy?.env != "DXVK_HUD=1" || legacy?.frameGeneration != nil { failures.append("frame generation: legacy profile") }
        return failures
    }
    /// dyld applied libsteamac_voucher_guard to this process (issue #212): without it nothing
    /// fails until macOS returns a boost twice and the VM dies.
    private static func voucherGuardSelfCheck() -> [String] {
        typealias Calls = @convention(c) () -> UInt32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "steamac_voucher_guard_calls") else {
            return ["voucher guard: library not loaded"]
        }
        let calls = unsafeBitCast(symbol, to: Calls.self), before = calls()
        var drop: UInt32 = 1, size: mach_msg_type_number_t = 0
        _ = withUnsafeMutableBytes(of: &drop) { bytes in
            mach_voucher_attr_command(mach_port_t(MACH_PORT_NULL), 2, 2,
                                      bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), 4, nil, &size)
        }
        return calls() > before ? [] : ["voucher guard: dyld did not apply it"]
    }

    private static func portForwardSelfCheck() -> [String] {
        let domain = "es.fxgam.steamac.selftest-port-forwards-\(UUID().uuidString)"
        let previousDomain = getenv("STEAMAC_DEFAULTS_DOMAIN").map { String(cString: $0) }
        setenv("STEAMAC_DEFAULTS_DOMAIN", domain, 1)
        let settings = LauncherSettings()
        defer {
            settings.defaults.removePersistentDomain(forName: domain)
            if let previousDomain { setenv("STEAMAC_DEFAULTS_DOMAIN", previousDomain, 1) }
            else { unsetenv("STEAMAC_DEFAULTS_DOMAIN") }
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) {
            if !ok { failures.append("port forwards: \(name)") }
        }
        // Parser and canonical spec round-trips.
        let valid: [(String, PortForward, String)] = [
            ("9757", PortForward(transport: .tcp, hostPort: 9757, guestPort: 9757, exposeToLAN: false), "9757/tcp"),
            ("9757/tcp", PortForward(transport: .tcp, hostPort: 9757, guestPort: 9757, exposeToLAN: false), "9757/tcp"),
            ("9757/udp", PortForward(transport: .udp, hostPort: 9757, guestPort: 9757, exposeToLAN: false), "9757/udp"),
            ("8080:80/tcp", PortForward(transport: .tcp, hostPort: 8080, guestPort: 80, exposeToLAN: false), "8080:80/tcp"),
            ("127.0.0.1:8080:80/TCP", PortForward(transport: .tcp, hostPort: 8080, guestPort: 80, exposeToLAN: false), "8080:80/tcp"),
            ("0.0.0.0:9757/udp", PortForward(transport: .udp, hostPort: 9757, guestPort: 9757, exposeToLAN: true), "0.0.0.0:9757/udp"),
            ("0.0.0.0:9757:8080/UDP", PortForward(transport: .udp, hostPort: 9757, guestPort: 8080, exposeToLAN: true), "0.0.0.0:9757:8080/udp"),
        ]
        for (raw, expected, canonical) in valid {
            let parsed = PortForward.parse(raw)
            check(parsed == expected, "parse \(raw)")
            check(parsed?.spec == canonical, "spec \(raw) -> \(canonical)")
            check(PortForward.parse(canonical) == expected, "round-trip \(canonical)")
        }
        for bad in ["", " 9757/tcp", "80/tcp", "1023/tcp", "65536/tcp", "9757:0/tcp", "9757:65536/tcp",
                    "192.168.1.2:9757/tcp", "9757/sctp", "9757/", "0.0.0.0", "1:2:3:4/tcp", "abc/tcp"] {
            check(PortForward.parse(bad) == nil, "reject invalid \(bad)")
        }
        let deduped = PortForward.deduplicated([
            PortForward(transport: .tcp, hostPort: 9757, guestPort: 9757, exposeToLAN: true),
            PortForward(transport: .tcp, hostPort: 9757, guestPort: 80, exposeToLAN: false),
            PortForward(transport: .udp, hostPort: 9757, guestPort: 9757, exposeToLAN: true),
        ])
        check(deduped.count == 2 && deduped[0].exposeToLAN && deduped[1].transport == .udp,
              "deduplicate by (transport, hostPort) keeping tcp+udp distinct")

        // Settings persistence, debug set, next-start restart tracking, and reset.
        check(settings.portForwards.isEmpty && Options().portForwards.isEmpty, "default is empty")
        check(LauncherSettings.Key.portForwards.nextStart, "key applies on next start")
        check(settings.set("portForwards", "0.0.0.0:9757/tcp,0.0.0.0:9757/udp"), "debug set tcp+udp")
        check(settings.portForwards.map(\.spec) == ["0.0.0.0:9757/tcp", "0.0.0.0:9757/udp"], "saved in memory")
        check(LauncherSettings().portForwards == settings.portForwards, "reloaded from UserDefaults")
        check(!settings.set("portForwards", "80/tcp") && settings.portForwards.count == 2, "invalid debug set rejected")
        check(!settings.set("portForwards", "9757/tcp,0.0.0.0:9757/tcp") && settings.portForwards.count == 2,
              "duplicate debug set rejected")
        settings.noteBoot(overrides: [:], autoCapture: nil)
        check(!settings.restartPending, "initial boot snapshot")
        settings.portForwards.append(PortForward(transport: .tcp, hostPort: 8080, guestPort: 80, exposeToLAN: false))
        check(settings.restartPending, "adding a forward needs a restart")
        settings.portForwards.removeLast()
        check(!settings.restartPending, "removing it clears restart")
        settings.noteBoot(overrides: [.portForwards: "--no-port-forwards"], autoCapture: nil)
        settings.portForwards = []
        check(!settings.restartPending, "CLI override is excluded from restart tracking")
        check(settings.set("portForwards", "0.0.0.0:9757/tcp"), "restore before reset")
        settings.resetAll()
        check(settings.portForwards.isEmpty && LauncherSettings().portForwards.isEmpty, "reset clears forwards")
        check(settings.defaults.object(forKey: "portForwards") == nil, "reset removes saved key")

        // CLI resolution and overrides.
        let folder = NSTemporaryDirectory() + "steamac-port-forwards-\(UUID().uuidString)"
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(atPath: folder) }
            let boot = folder + "/boot"
            try Data().write(to: URL(fileURLWithPath: boot))
            let base = ["steamac-vm", "--kernel", boot, "--disk", boot, "--no-ssh",
                        "--headless", "--frame-dump", "/dev/null", "--vulkan-driver", "moltenvk"]
            let saved = [PortForward(transport: .tcp, hostPort: 9757, guestPort: 9757, exposeToLAN: true)]
            settings.portForwards = saved
            let (fromSettings, ovNone) = try Options.resolve(base, settings: settings)
            check(fromSettings.portForwards == saved && ovNone[.portForwards] == nil, "inherits saved forwards")
            let (disabled, ovOff) = try Options.resolve(base + ["--no-port-forwards"], settings: settings)
            check(disabled.portForwards.isEmpty && ovOff[.portForwards] == "--no-port-forwards", "--no-port-forwards disables")
            let (overridden, ovCLI) = try Options.resolve(base + ["--port-forward", "8080:80/tcp", "--port-forward", "0.0.0.0:9757/udp"], settings: settings)
            check(overridden.portForwards.map(\.spec) == ["8080:80/tcp", "0.0.0.0:9757/udp"]
                  && ovCLI[.portForwards] == "--port-forward 8080:80/tcp --port-forward 0.0.0.0:9757/udp",
                  "--port-forward replaces saved list for one boot")
            check(settings.portForwards == saved && LauncherSettings().portForwards == saved,
                  "one-run CLI override does not mutate saved preference")
            let (lastWinsOff, ovLastOff) = try Options.resolve(base + ["--port-forward", "8080/tcp", "--no-port-forwards"], settings: settings)
            check(lastWinsOff.portForwards.isEmpty && ovLastOff[.portForwards] == "--no-port-forwards", "last flag --no-port-forwards wins")
            let (lastWinsOn, ovLastOn) = try Options.resolve(base + ["--no-port-forwards", "--port-forward", "8080/tcp"], settings: settings)
            check(lastWinsOn.portForwards.map(\.spec) == ["8080/tcp"] && ovLastOn[.portForwards] == "--port-forward 8080/tcp",
                  "last flag --port-forward wins")
            var badRejected = false
            do { _ = try Options.resolve(base + ["--port-forward", "80/tcp"], settings: settings) } catch { badRejected = true }
            check(badRejected, "CLI rejects privileged host port")
            var dupRejected = false
            do { _ = try Options.resolve(base + ["--port-forward", "9757/tcp", "--port-forward", "0.0.0.0:9757/tcp"], settings: settings) } catch { dupRejected = true }
            check(dupRejected, "CLI rejects duplicate (protocol, hostPort)")
        } catch {
            failures.append("port forwards: \(error)")
        }
        check(SettingsSearchResult.matches("port forwarding").contains { $0.tab == .streaming && $0.group == .portForwards },
              "Settings search indexes Port forwarding")
        return failures
    }

    /// Use a private preferences domain, like ProvisionSelfTest's disk-selection checks.
    private static func sharedLibrarySelfCheck() -> [String] {
        let domain = "es.fxgam.steamac.selftest-share-library-\(UUID().uuidString)"
        let previousDomain = getenv("STEAMAC_DEFAULTS_DOMAIN").map { String(cString: $0) }
        setenv("STEAMAC_DEFAULTS_DOMAIN", domain, 1)
        let settings = LauncherSettings()
        defer {
            settings.defaults.removePersistentDomain(forName: domain)
            if let previousDomain { setenv("STEAMAC_DEFAULTS_DOMAIN", previousDomain, 1) }
            else { unsetenv("STEAMAC_DEFAULTS_DOMAIN") }
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) {
            if !ok { failures.append("shared library: \(name)") }
        }
        settings.metalHUD = true
        if MetalHUD.disableAfterCrash(frames: ["Metal MTLDispatchListApply + 52"], settings: settings)
            || !LauncherSettings().metalHUD {
            failures.append("HUD: unrelated Metal crash changed the next boot")
        }
        for frame in ["libMTLHud.dylib + 0x134", "libMTLHud.dylib __HUDUIDrawFrames_block_invoke_2 + 92"] {
            settings.metalHUD = true
            if !MetalHUD.disableAfterCrash(frames: ["libsystem_c.dylib abort + 148", frame], settings: settings)
                || LauncherSettings().metalHUD {
                failures.append("HUD: crashing completion handler would be reinstalled")
            }
        }
        check(settings.sharedLibrary && Options().shareLibrary, "default is on")
        check(LauncherSettings.Key.sharedLibrary.nextStart, "key applies on next start")
        check(settings.set("sharedLibrary", "off") && !settings.sharedLibrary, "debug set off")
        check(settings.defaults.object(forKey: "sharedLibrary") as? Bool == false, "off is persisted")
        check(!LauncherSettings().sharedLibrary, "off is loaded")
        check(!settings.set("sharedLibrary", "invalid") && !settings.sharedLibrary, "invalid debug value rejected")
        check(settings.set("sharedLibrary", "on") && settings.sharedLibrary, "debug set on")
        check(LauncherSettings().sharedLibrary, "on is loaded")
        settings.noteBoot(overrides: [:], autoCapture: nil)
        check(!settings.restartPending, "initial boot snapshot")
        settings.sharedLibrary = false
        check(settings.restartPending, "changing the preference needs a restart")
        settings.sharedLibrary = true
        check(!settings.restartPending, "restoring the preference clears restart")
        settings.noteBoot(overrides: [.sharedLibrary: "--no-share-library"], autoCapture: nil)
        settings.sharedLibrary = false
        check(!settings.restartPending, "CLI override is excluded from restart tracking")
        settings.resetAll()
        check(settings.sharedLibrary && LauncherSettings().sharedLibrary, "reset restores default")
        check(settings.defaults.object(forKey: "sharedLibrary") == nil, "reset removes saved key")
        let folder = NSTemporaryDirectory() + "steamac-share-library-\(UUID().uuidString)"
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(atPath: folder) }
            let boot = folder + "/boot"
            try Data().write(to: URL(fileURLWithPath: boot))
            let base = ["steamac-vm", "--kernel", boot, "--disk", boot, "--no-ssh",
                        "--headless", "--frame-dump", "/dev/null", "--vulkan-driver", "moltenvk"]
            let cases: [(String, String, Bool, [String], [String], String?)] = [
                ("no folder", "", true, [], [], nil),
                ("folder enabled", folder, true, [], ["1"], nil),
                ("folder disabled", folder, false, [], [], nil),
                ("missing saved folder", folder + "/missing", true, [], [], nil),
                ("no share", folder, true, ["--no-share"], [], nil),
                ("CLI folder", "", true, ["--share", folder], ["1"], nil),
                ("CLI on", folder, false, ["--share-library"], ["1"], "--share-library"),
                ("CLI off", folder, true, ["--no-share-library"], [], "--no-share-library"),
                ("CLI on without folder", "", false, ["--share-library"], [], "--share-library"),
                ("CLI last on", folder, false, ["--no-share-library", "--share-library"], ["1"], "--share-library"),
                ("CLI last off", folder, true, ["--share-library", "--no-share-library"], [], "--no-share-library"),
                ("cmdline off", folder, true, ["--cmdline", "steamac.share_library=0"], ["0"], nil),
                ("cmdline on", folder, false, ["--cmdline", "steamac.share_library=1"], ["1"], nil),
            ]
            for (name, path, enabled, flags, expected, override) in cases {
                settings.sharedFolder = path
                settings.sharedLibrary = enabled
                let (options, overrides) = try Options.resolve(base + flags, settings: settings)
                let prefix = "steamac.share_library="
                let values = options.cmdline.split(separator: " ").filter { $0.hasPrefix(prefix) }
                    .map { String($0.dropFirst(prefix.count)) }
                check(values == expected, "\(name): boot argument \(values), expected \(expected)")
                check(overrides[.sharedLibrary] == override, "\(name): CLI override note")
                check(options.shareLibrary == (override.map { $0 == "--share-library" } ?? enabled),
                      "\(name): effective option")
                check(settings.sharedLibrary == enabled && LauncherSettings().sharedLibrary == enabled,
                      "\(name): one-run override did not change saved preference")
            }
            settings.sharedFolder = folder
            settings.sharedLibrary = true
            let mount = "/home/steamos/OtherShare"
            let (options, _) = try Options.resolve(base + ["--cmdline", "steamac.share=\(mount)"], settings: settings)
            let mounts = options.cmdline.split(separator: " ").filter { $0.hasPrefix("steamac.share=") }
            check(mounts == [Substring("steamac.share=\(mount)")], "explicit share mount is preserved")
            check(options.cmdline.split(separator: " ").contains("steamac.share_library=1"),
                  "library enabled with an explicit share mount")
        } catch {
            failures.append("shared library: \(error)")
        }
        log("selftest-settings: shared library: \(failures.isEmpty ? "ok" : "FAIL: \(failures.joined(separator: "; "))")")
        return failures
    }

    /// Full screen behind the camera housing: the frame rule (VMWindow) and the preference.
    private static func notchSelfCheck() -> [String] {
        let domain = "es.fxgam.steamac.selftest-notch-\(UUID().uuidString)"
        let previous = getenv("STEAMAC_DEFAULTS_DOMAIN").map { String(cString: $0) }
        setenv("STEAMAC_DEFAULTS_DOMAIN", domain, 1)
        let settings = LauncherSettings()
        defer {
            settings.defaults.removePersistentDomain(forName: domain)
            if let previous { setenv("STEAMAC_DEFAULTS_DOMAIN", previous, 1) }
            else { unsetenv("STEAMAC_DEFAULTS_DOMAIN") }
        }
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) { if !ok { failures.append("notch: \(name)") } }
        let builtin = NSRect(x: -1736, y: -200, width: 1736, height: 1133)
        func frame(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, inset: CGFloat = 40) -> NSRect? {
            let proposed = NSRect(x: builtin.minX + x, y: builtin.minY + y, width: w, height: h)
            return VMWindow.frameCoveringNotch(proposed, on: builtin, topInset: inset)
        }
        check(frame(0, 0, 1736, 1133) == builtin, "an already expanded frame is recognized")
        check(frame(0, 0, 1736, 1093) == builtin, "full screen excluding only the safe area expands")
        check(frame(0, 0, 1736, 1088) == builtin, "AppKit can exclude more than the safe area")
        check(frame(0, 0, 1736, 1084) == nil, "extra allowance is bounded")
        check(frame(0, 0, 1736, 950) == nil, "full-width partial-height windows do not expand")
        check(frame(0, 0, 868, 1088) == nil && frame(868, 0, 868, 1088) == nil, "neither Split View tile expands")
        check(frame(0, 1, 1736, 1088) == nil, "a frame shifted off the bottom edge does not expand")
        check(frame(0, 0, 1736, 1134) == nil, "a frame extending past the display does not expand")
        check(frame(0, 0, 1736, 1128, inset: 0) == nil, "even a nearly full frame on a display without a notch is untouched")
        let rect = NSRect(x: 0, y: 0, width: 100, height: 100)
        let vm = VMWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let update = VMCompanionPanel(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let stats = VMCompanionPanel(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        let unrelated = NSPanel(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        vm.level = .floating
        unrelated.level = .floating
        unrelated.becomesKeyOnlyIfNeeded = true
        update.followNotchLevel(of: vm)
        vm.setNotchLevel(raised: false)
        check(vm.level == .floating && update.level == .normal, "the native VM and panel keep their own levels")
        vm.setNotchLevel(raised: true)
        stats.followNotchLevel(of: vm)
        check(vm.level == VMWindow.aboveMenuBar && update.level == vm.level && stats.level == vm.level,
              "only the VM and its attached panels rise, including panels opened while raised")
        check(unrelated.level == .floating, "an unrelated non-key panel is not raised")
        stats.followNotchLevel(of: nil)
        check(stats.level == .normal, "a panel shown without the VM returns to its own level")
        vm.setNotchLevel(raised: false)
        check(vm.level == .floating && update.level == .normal && unrelated.level == .floating,
              "lowering restores the native levels rather than assuming normal")
        check(!settings.fullscreenBehindNotch, "default is off")
        check(settings.set("fullscreenBehindNotch", "on") && LauncherSettings().fullscreenBehindNotch, "on is saved and loaded")
        settings.resetAll()
        check(!settings.fullscreenBehindNotch, "reset restores default")
        log("selftest-settings: notch: \(failures.isEmpty ? "ok" : "FAIL: \(failures.joined(separator: "; "))")")
        return failures
    }

    private static func comparisonSelfCheck() -> [String] {
        var game = GameStatsStore.Game(appid: 42, sharing: false)
        func record(_ gfx: String?, _ driver: String, _ avg: Double?, launched: Bool = true) {
            let report = GameSessionReport(sid: UUID().uuidString, install: "test", launcher: "1", appid: game.appid,
                                           mac: .current, vm: GameStatsVM(driver: driver, wmtr: true), gfx: gfx,
                                           launched: launched, end: .exit, runS: 60, playS: 60,
                                           fps: avg.map { .init(avg: $0, p50: $0, low1: 0, hitchesPerMin: 0) })
            game.sessions.append(.init(report: report, ended: Date(), state: .pending))
        }
        record("vulkan", "moltenvk", 0)
        record("vulkan", "kosmickrisp", 55)
        record("dxmt", "moltenvk", 60)
        record("dxmt", "kosmickrisp", 31)
        record("dxmt", "moltenvk", nil)
        record("gptk", "moltenvk", nil)
        record("gptk", "moltenvk", 95, launched: false)
        record(nil, "moltenvk", 90)
        record("vulkan", "unknown", 80)
        let local = game.fpsByEngine
        guard local[.moltenvk]?.average == 0, local[.kosmickrisp]?.average == 55,
              local[.dxmt]?.average == 45.5, local[.dxmt]?.samples == 2, local[.gptk] == nil else {
            return ["local FPS: engine attribution, failed launches or missing samples"]
        }
        record("gptk", "moltenvk", 72)
        guard game.fpsByEngine[.gptk]?.average == 72 else { return ["local FPS: missing GPTK session"] }
        let data = Data(#"""
        {"configs":[
          {"gfx":"dxmt","driver":"moltenvk","chip":"Apple M1","sessions":4,"launch_rate":0.75,"fps_samples":3,"fps_avg_mean":60,"fps_low1_mean":40,"ratings":{"well":2,"issues":0,"unplayable":0,"no_start":0}},
          {"gfx":"dxmt","driver":"moltenvk","chip":"Apple M1","sessions":1,"launch_rate":1,"fps_samples":1,"fps_avg_mean":20,"fps_low1_mean":12,"ratings":{"well":0,"issues":0,"unplayable":1,"no_start":0}},
          {"gfx":"dxmt","driver":"moltenvk","chip":"Apple M1 Max","sessions":3,"launch_rate":0,"fps_samples":0,"fps_avg_median":90,"ratings":{"well":0,"issues":1,"unplayable":0,"no_start":0}},
          {"gfx":"dxmt","driver":"moltenvk","chip":"Apple M2","sessions":0,"launch_rate":null,"ratings":{"well":0,"issues":0,"unplayable":0,"no_start":1}}
        ]}
        """#.utf8)
        do {
            let comparison = try PlayerComparison(data: data, chip: "Apple M1")
            guard let stats = comparison.byEngine[.dxmt] else { return ["player stats: missing DXMT"] }
            let chip = stats.sameChip, all = stats.all
            guard chip.sessions == 5, chip.fps == 50, chip.low == 33, chip.launchRate == 0.8,
                  chip.rating == 10.0 / 3, all.launchRate == 0.5, all.fps == 50, all.rating == 2.8 else {
                return ["player stats: chip matching, session weights or player ratings"]
            }
            let missing = try PlayerComparison(data: data, chip: "Apple M3").byEngine[.dxmt]
            let ratings = try PlayerComparison(data: data, chip: "Apple M2").byEngine[.dxmt]?.sameChip
            let noFPS = try PlayerComparison(data: data, chip: "Apple M1 Max").byEngine[.dxmt]?.sameChip
            guard let missing, let ratings, let noFPS, !missing.sameChip.hasData, missing.all.hasData, ratings.rating == 1, ratings.launchRate == nil,
                  ratings.fps == nil, noFPS.fps == nil, noFPS.launchRate == 0 else {
                return ["player stats: missing measurements must not be reported as zero or replaced by medians"]
            }
            let byEngine = try PlayerComparison(data: Data(#"""
            {"configs":[
              {"gfx":"vulkan","driver":"moltenvk","chip":"A","sessions":2,"fps_samples":1,"fps_avg_mean":0,"fps_low1_mean":0,"ratings":{"well":0,"issues":0,"unplayable":0,"no_start":0}},
              {"gfx":"vulkan","driver":"kosmickrisp","chip":"B","sessions":3,"fps_avg_median":90,"ratings":{"well":0,"issues":1,"unplayable":0,"no_start":0}},
              {"gfx":"dxmt","driver":"moltenvk","chip":"A","sessions":4,"launch_rate":0.75,"fps_samples":3,"fps_avg_mean":60,"fps_low1_mean":40,"ratings":{"well":2,"issues":0,"unplayable":0,"no_start":0}},
              {"gfx":"dxmt","driver":"kosmickrisp","chip":"B","sessions":1,"launch_rate":1,"fps_samples":1,"fps_avg_mean":20,"fps_low1_mean":12,"ratings":{"well":0,"issues":0,"unplayable":1,"no_start":0}},
              {"gfx":"gptk","driver":"moltenvk","chip":"A","sessions":0,"ratings":{"well":0,"issues":0,"unplayable":0,"no_start":1}},
              {"gfx":null,"driver":"moltenvk","chip":"A","sessions":7,"ratings":{"well":0,"issues":0,"unplayable":0,"no_start":0}}
            ]}
            """#.utf8), chip: "A")
            let engines = byEngine.byEngine
            guard engines[.moltenvk]?.all.sessions == 2,
                  engines[.moltenvk]?.sameChip.fps == 0, engines[.kosmickrisp]?.all.fps == nil,
                  engines[.kosmickrisp]?.all.sessions == 3, engines[.kosmickrisp]?.sameChip.hasData == false,
                  let dxmt = engines[.dxmt], dxmt.sameChip.fps == 60, dxmt.all.fps == 50,
                  dxmt.all.low == 33, dxmt.all.launchRate == 0.8, dxmt.all.rating == 10.0 / 3,
                  engines[.gptk]?.all.rating == 1, engines[.gptk]?.all.launchRate == nil else {
                return ["player stats: engine split, missing samples, votes or driver weighting"]
            }
            return []
        } catch { return ["player stats: \(error)"] }
    }

    private static func gptkSelfCheck() -> [String] {
        let domain = "es.fxgam.steamac.selftest-gptk-\(UUID().uuidString)"
        let previous = getenv("STEAMAC_DEFAULTS_DOMAIN").map { String(cString: $0) }
        setenv("STEAMAC_DEFAULTS_DOMAIN", domain, 1)
        let settings = LauncherSettings()
        defer {
            settings.defaults.removePersistentDomain(forName: domain)
            if let previous { setenv("STEAMAC_DEFAULTS_DOMAIN", previous, 1) }
            else { unsetenv("STEAMAC_DEFAULTS_DOMAIN") }
        }
        let missing = NSTemporaryDirectory() + "Missing GPTK \(UUID().uuidString)/D3DMetal.framework"
        let base = ["steamac-vm", "--kernel", "/dev/null", "--disk", "/dev/null", "--no-ssh",
                    "--headless", "--frame-dump", "/dev/null", "--vulkan-driver", "moltenvk"]
        var failures: [String] = []
        func check(_ ok: Bool, _ name: String) {
            if !ok { failures.append("GPTK: \(name)") }
        }
        do {
            settings.noteBoot(overrides: [:], autoCapture: nil)
            settings.bootedGPTK = false
            settings.selectEngine(.gptk, for: nil)
            settings.selectEngine(.gptk, for: 42)
            check(settings.gptkSelectionIssue != nil && settings.gameEngine == nil && settings.profile(for: 42).isDefault,
                  "disabled GPTK was selectable")
            check(GPTK.restartReason(booted: false) != nil && GPTK.restartReason(booted: true) == nil,
                  "configured GPTK must wait for VM restart")
            settings.gptkFramework = missing
            check(!settings.restartPending, "choosing a path while disabled should not require a reboot")
            settings.gptk = true
            let saved = LauncherSettings()
            check(settings.restartPending && saved.gptk && saved.gptkFramework == missing, "opt-in survives restart")
            check(settings.gptkSelectionIssue == GPTK(framework: missing).unavailableReason, "missing framework reason")
            saved.noteBoot(overrides: [.gptk: "--no-gptk"], autoCapture: nil)
            check(saved.gptkSelectionIssue?.contains("--no-gptk") == true, "temporary opt-out reason")
            let (fallback, _) = try Options.resolve(base, settings: saved)
            check(fallback.gptk == nil && !fallback.cmdline.contains("steamac.gptk="), "missing framework activated guest")
            let (off, overrides) = try Options.resolve(base + ["--no-gptk"], settings: saved)
            check(off.gptk == nil && overrides[.gptk] == "--no-gptk" && saved.gptk, "temporary opt-out")
            do {
                _ = try Options.resolve(base + ["--gptk", missing], settings: saved)
                failures.append("GPTK: accepted an invalid explicit framework")
            } catch let error as OptionError {
                check(error.localizedDescription.contains("--gptk"), "wrong framework error")
            }
            settings.resetAll()
            let reset = LauncherSettings()
            check(!reset.gptk && reset.gptkFramework.isEmpty, "reset retained GPTK")
            check(reset.gameEngine == nil && reset.graphics(for: GameProfile()) == GameGraphics(engine: .vulkan, driver: .preferred),
                  "automatic fallback must use the preferred Vulkan driver")
            let recommendation = GameRecommendation(driver: "moltenvk", gfx: "dxmt", env: "PROTON_LOG=1")
            var automatic = GameProfile(env: "DXVK_HUD=1")
            automatic.recommended = recommendation.graphics
            reset.setProfile(automatic, for: 42)
            let reloaded = LauncherSettings()
            check(reloaded.graphics(for: reloaded.profile(for: 42)).engine == .dxmt, "lost saved recommendation")
            func payload() -> String {
                reloaded.profilePayload().map { String(decoding: $0, as: UTF8.self) } ?? ""
            }
            check(payload() == #"{"games":{"42":{"env":"DXVK_HUD=1"}},"v":1}"#, "automatic DXMT bypassed permission or changed launch options")
            reloaded.bootedDriver = .moltenvk
            let autoSelection = GameEngineSelection(settings: reloaded, appid: 42)
            check(autoSelection.manual == nil && autoSelection.marked == .moltenvk, "Auto must mark the available fallback")
            reloaded.bootedDXMT = true
            check(GameEngineSelection(settings: reloaded, appid: 42).marked == .dxmt, "Auto did not follow the recommendation")
            check(payload() == #"{"games":{"42":{"env":"DXVK_HUD=1","gfx":"dxmt"}},"v":1}"#, "automatic DXMT not selected")
            reloaded.gameEngine = .vulkan
            check(LauncherSettings().gameEngine == .vulkan && reloaded.graphics(for: automatic).engine == .vulkan, "manual default ignored")
            reloaded.bootedGPTK = true
            reloaded.gameEngine = .gptk
            reloaded.setProfile(GameProfile(gfx: .vulkan), for: 42)
            reloaded.setProfile(GameProfile(gfx: .dxmt), for: 43)
            check(payload() == #"{"games":{"42":{"gfx":"vulkan"},"43":{"gfx":"dxmt"}},"gfx":"gptk","v":1}"#, "per-game overrides lost under GPTK")
            for choice in [EngineChoice.moltenvk, .kosmickrisp] {
                reloaded.selectEngine(choice, for: nil)
                reloaded.selectEngine(choice, for: 42)
                let stored = LauncherSettings()
                check(stored.engineChoice(for: nil) == choice && stored.engineChoice(for: 42) == choice,
                      "driver selection lost after reopening: \(choice)")
                check(stored.gameEngine == .vulkan && stored.vulkanDriver.rawValue == choice.rawValue &&
                      stored.profile(for: 42).gfx == .vulkan && stored.profile(for: 42).driver == choice.rawValue,
                      "driver did not select Vulkan: \(choice)")
                check(!payload().contains(choice.rawValue), "host driver sent to SteamOS")
            }
            reloaded.selectEngine(nil, for: nil)
            reloaded.selectEngine(nil, for: 42)
            check(reloaded.profile(for: 42).isDefault && LauncherSettings().vulkanDriver == .preferred,
                  "returning to Automatic retained the previous driver")
            reloaded.setProfile(automatic, for: 44)
            for choice in EngineChoice.allCases {
                reloaded.selectEngine(choice, for: 44)
                check(reloaded.engineChoice(for: 44) == choice, "did not select \(choice.name)")
                reloaded.selectEngine(nil, for: 44)
                let stored = LauncherSettings()
                check(stored.engineChoice(for: 44) == nil && stored.profile(for: 44) == automatic &&
                      stored.graphics(for: stored.profile(for: 44)).engine == .dxmt,
                      "Auto after \(choice.name) lost the recommendation or launch options")
            }
            reloaded.resetAll()
            check(LauncherSettings().gameEngine == nil && reloaded.profiles.isEmpty, "reset retained engine selections")
            failures += GamepadBridge.assignmentSelfCheck(settings: reloaded)
        } catch { failures.append("GPTK: \(error)") }
        return failures
    }

    private static func ratingSelfCheck() -> [String] {
        let install = UUID().uuidString
        var game = GameStatsStore.Game(appid: 42, name: String(repeating: "x", count: 129), sharing: false,
                                       rating: .well, sentRating: .well)
        let session = GameSessionReport(sid: UUID().uuidString, install: install, launcher: "1", appid: 42, mac: .current,
                                        vm: GameStatsVM(driver: "moltenvk", wmtr: false), gfx: "vulkan", env: "DXVK_HUD=1",
                                        launched: true, end: .exit, runS: 60, playS: 60)
        game.sessions = [.init(report: session, ended: Date(), state: .sent)]
        guard let removal = game.ratingReport(install: install), removal.rating == "none", removal.game == nil,
              removal.gfx == nil, removal.env == nil else { return ["rating: withdrawal includes game metadata"] }
        game.finishRating(nil, accepted: false)
        guard game.sentRating == .well, game.ratingRejected == true, game.ratingReport(install: install) == nil
        else { return ["rating: refused withdrawal forgotten or retried immediately"] }
        game.ratingRejected = nil
        guard game.ratingReport(install: install)?.rating == "none" else { return ["rating: cannot retry withdrawal"] }
        game.finishRating(nil, accepted: true)
        guard game.sentRating == nil, game.ratingReport(install: install) == nil else { return ["rating: withdrawal pending"] }
        game.sharing = true
        game.finishRating(.issues, accepted: false)
        guard let next = game.ratingReport(install: install), next.rating == "well", next.gfx == session.gfx,
              next.env == session.env else { return ["rating: stale refusal blocked or changed a new rating"] }
        return []
    }

    @MainActor private static func gameShortcutSelfCheck() -> [String] {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            let title = "../A:B's \"Game\" " + String(repeating: "界", count: 100)
            let shortcut = GameShortcut(appid: 570, title: title, data: nil)
            let url = try shortcut.application(in: dir)
            let name = url.lastPathComponent
            guard !name.hasPrefix("."), !name.contains("/"), !name.contains(":"), name.utf8.count <= 255 else {
                return ["shortcut: unsafe Finder name"]
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            guard board.writeObjects([url as NSURL]), let value = board.string(forType: .fileURL),
                  let target = URL(string: value), target.path == url.path,
                  try target.resourceValues(forKeys: [.isApplicationKey]).isApplication == true else {
                return ["shortcut: Dock needs an existing application URL"]
            }
            guard let bundle = Bundle(url: url), let exe = bundle.executablePath, fm.isExecutableFile(atPath: exe),
                  bundle.object(forInfoDictionaryKey: "LSUIElement") as? Bool == true,
                  let icon = bundle.url(forResource: "Game", withExtension: "icns"), NSImage(contentsOf: icon) != nil else {
                return ["shortcut: not a launchable background helper with a readable icon"]
            }
            let copy = dir.appendingPathComponent(name)
            try fm.copyItem(at: url, to: copy)
            try fm.removeItem(at: copy)
            let repeated = try GameShortcut(appid: 570, title: title, data: nil).application(in: dir)
            let other = try GameShortcut(appid: 730, title: title, data: nil).application(in: dir)
            guard repeated == url, other != url, fm.isExecutableFile(atPath: exe) else {
                return ["shortcut: lost Dock target after copying or dragging a same-name game"]
            }

            // Use the real profiles port: no launch before Steam is ready, no replay on a
            // duplicate ready message, and the next shortcut launches immediately.
            let port = try ProgressPort()
            let progress = BootProgress()
            let controller = GameProfileController(settings: LauncherSettings.shared, progress: progress,
                port: port, options: Options(), window: { nil }, restart: {})
            let sessions = GameSessionTracker(options: Options(), progress: progress) { nil }
            controller.sessions = sessions
            var launchNotices: [Int] = []
            var alreadyRunning: Int?
            controller.onLaunch = { id, running in
                if running { alreadyRunning = id } else { launchNotices.append(id) }
            }
            controller.launch(42)
            controller.launch(570)
            guard launchNotices.isEmpty else { return ["shortcut: announced a launch before Steam was ready"] }
            progress.guestLine("ready")
            progress.guestLine("ready")
            progress.guestLine("game-start 570")
            progress.guestLine("focus steam")
            withExtendedLifetime(sessions) { controller.launch(570) }
            controller.launch(730)
            guard launchNotices == [570, 730], alreadyRunning == 570 else {
                return ["shortcut: wrong launch notice after boot or while running"]
            }
            var output = ""
            var fd = pollfd(fd: port.guestInputFd, events: Int16(POLLIN), revents: 0)
            while !output.hasSuffix("launch 730\n"), poll(&fd, 1, 1000) > 0 {
                var bytes = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(fd.fd, &bytes, bytes.count)
                guard n > 0 else { break }
                output += String(decoding: bytes[..<n], as: UTF8.self)
            }
            let lines = output.split(separator: "\n")
            guard lines.first?.hasPrefix("profiles ") == true, lines.dropFirst().elementsEqual(["launch 570", "launch 730"])
            else { return ["shortcut: wrong launch order or game"] }
            return []
        } catch { return ["shortcut: \(error)"] }
    }

    static func run(_ o: Options, overrides: [LauncherSettings.Key: String]) -> Never {
        let settings = LauncherSettings.shared
        let profileID = 2147483646
        let profileTestEnv = "STEAMAC_SELFTEST=\(profileID)"
        let savedProfile = settings.profile(for: profileID)
        let savedName = settings.gameName(profileID)
        settings.setGameName("A Profile self-test", for: profileID)
        settings.setProfile(GameProfile(gfx: .dxmt, driver: LauncherSettings.VulkanDriver.preferred.rawValue,
                                        env: profileTestEnv), for: profileID)
        settings.noteBoot(overrides: overrides, autoCapture: o.autoCapture)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let context = SettingsContext(settings: settings, sound: nil, restart: { log("selftest: Restart VM pressed") },
                                      gamepad: nil, vmHasSound: o.sound)
        let sw = SettingsWindowController(context: context)
        final class Target: NSObject { var sw: SettingsWindowController?; @objc func open() { sw?.show() } }
        let target = Target()
        target.sw = sw
        MainMenu.installMinimal(settings: (#selector(Target.open), target))
        let dir = o.selftestOut ?? "."
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Crash-report scrubbing: the user, host, computer and Bonjour names never leave the Mac.
        var failures = CrashReporting.scrubSelfCheck() + CrashReporting.scannerSelfCheck() + CrashReporting.exitSelfCheck()
            + VMSizing.selfCheck() + comparisonSelfCheck() + frameGenerationSelfCheck()
            + UpdateChecker.selfCheck() + MacTime.selfCheck() + Options.shareMountSelfCheck() + KeyboardLayoutSync.selfCheck() + ClipboardSync.selfCheck() + GameProfile.selfCheck()
            + SteamControllerRouting.selfCheck() + GenericHIDRouting.selfCheck() + PadPort.coalesceSelfCheck() + HIDPlugIn.selfCheck()
            + Ext4Probe.selfCheck() + DiskShrinker.selfCheck() + CreateDiskWindowController.firstRunSelfCheck() + CreateDiskModel.phaseSelfCheck()
            + sharedLibrarySelfCheck() + portForwardSelfCheck() + notchSelfCheck() + gptkSelfCheck()
            + GameSessionTracker.selfCheck() + ratingSelfCheck() + MacCompatibility.selfCheck()
            + MemoryReclaim.selfCheck() + HostDiskSpace.selfCheck() + voucherGuardSelfCheck()
        failures += CrashReporting.graphicsSelfCheck()
        failures += MainActor.assumeIsolated { gameShortcutSelfCheck() }
        var lowDPI = Options()
        lowDPI.dpi = 50
        lowDPI.displayWidth = 8192
        lowDPI.displayHeight = 1600
        let edid = EdidSize.resolve(lowDPI)
        if (edid.widthMM, edid.heightMM) != (4095, 813)
            || edid.millimetres(8000, 8192) != (4064, 4095) {
            failures.append("50 DPI: EDID must clamp each side to 4095 mm at boot and on resize")
        }
        let savedVirtualPad = settings.virtualPad
        let savedPadType = settings.padType
        context.needsInputMonitoring = true
        settings.virtualPad = true
        for type in [LauncherSettings.PadType.auto, .steamController, .dualSense, .dualShock4, .xbox360] {
            settings.padType = type
            let expected = type == .auto || type == .steamController
            if context.showsInputMonitoringWarning != expected {
                failures.append("Input Monitoring warning: wrong visibility for \(type)")
            }
        }
        settings.padType = .auto
        settings.virtualPad = false
        if context.showsInputMonitoringWarning { failures.append("Input Monitoring warning: passthrough disabled") }
        settings.virtualPad = true
        context.needsInputMonitoring = false
        if context.showsInputMonitoringWarning { failures.append("Input Monitoring warning: permission not needed") }
        settings.virtualPad = savedVirtualPad
        settings.padType = savedPadType
        // Search should target the matching section, not just its parent page.
        for (query, tab, group) in [("FPS", SettingsWindowController.Tab.help, SettingsGroup.diagnostics),
                                    ("SSH", .streaming, .ssh), ("RAM", .advanced, .resources),
                                    ("DPI", .display, .screen), ("12_1", .graphics, .gpuClaims)] {
            let result = SettingsSearchResult.matches(query).first
            result?.open(in: context)
            if context.tab != tab || context.searchTarget != group {
                failures.append("search: \(query) did not open the matching controls")
            }
        }
        do {
            let claimsBase = ["steamac-vm", "--kernel", "/dev/null", "--disk", "/dev/null", "--no-ssh",
                    "--headless", "--frame-dump", "/dev/null", "--vulkan-driver", "moltenvk"]
            let claims: [(ReferenceWritableKeyPath<LauncherSettings, Bool>, String)] = [
                (\.claimShaderModel66, "steamac.sm66"), (\.claimFeatureLevel121, "steamac.fl12_1"), (\.claimDiscreteGPU, "steamac.discrete_gpu")]
            for (path, word) in claims {
                let saved = settings[keyPath: path]
                for on in [true, false] {
                    settings[keyPath: path] = on
                    let words = try Options.resolve(claimsBase, settings: settings).0
                        .cmdline.split(separator: " ")
                    if words.filter({ $0.hasPrefix(word + "=") }) != [Substring(word + (on ? "=1" : "=0"))] {
                        failures.append("GPU claims: \(word) does not follow its setting")
                    }
                }
                let (explicit, _) = try Options.resolve(claimsBase + ["--cmdline", word + "=1"],
                                                        settings: settings)
                if !explicit.cmdline.contains(word + "=1") || explicit.cmdline.contains(word + "=0") {
                    failures.append("GPU claims: \(word) on the command line does not win")
                }
                settings[keyPath: path] = saved
            }
        } catch {
            failures.append("GPU claims: \(error)")
        }
        let permissions = (settings.wmtr, settings.gptk)
        for query in ["Frame generation", "MetalFX 2x"] {
            SettingsSearchResult.matches(query).first?.open(in: context)
            if context.tab != .display || context.enginePage != nil { failures.append("search: \(query) did not open Display") }
        }
        for (query, engine) in [("dxmt", EngineChoice.dxmt), ("gptk", .gptk)] {
            SettingsSearchResult.matches(query).first?.open(in: context)
            if context.tab != .graphics || context.enginePage != engine || permissions != (settings.wmtr, settings.gptk) {
                failures.append("search: \(query) did not open its page without changing access")
            }
        }
        context.enginePage = nil
        context.searchTarget = nil
        var tabs = SettingsWindowController.Tab.allCases[...]

        func capture(_ name: String, _ rep: NSBitmapImageRep?) {
            let path = "\(dir)/settings-\(name).png"
            guard let rep, let png = rep.representation(using: .png, properties: [:]) else {
                failures.append("\(name): no capture")
                return
            }
            do {
                try png.write(to: URL(fileURLWithPath: path))
                // Text and controls: a dense sample grid over the content area must find many colours.
                let n = 48
                let distinct = Set((0..<(n * n)).map { i -> UInt32 in
                    let c = rep.colorAt(x: (i % n) * rep.pixelsWide / n, y: (i / n) * rep.pixelsHigh / n)
                    return c.map { UInt32(($0.redComponent * 255).rounded()) << 16 | UInt32(($0.greenComponent * 255).rounded()) << 8
                        | UInt32(($0.blueComponent * 255).rounded()) } ?? 0
                })
                log("selftest-settings: \(path) \(rep.pixelsWide)x\(rep.pixelsHigh), \(distinct.count) distinct sample colours")
                if distinct.count < 8 { failures.append("\(name): blank capture") }
            } catch {
                failures.append("\(name): \(error)")
            }
        }

        func finish() {
            settings.removeGame(profileID)
            if settings.profile(for: profileID) != GameProfile() { failures.append("profiles: removeGame retained profile") }
            if let savedName { settings.setGameName(savedName, for: profileID) }
            settings.setProfile(savedProfile, for: profileID)
            log("selftest-settings: \(failures.isEmpty ? "PASS" : "FAIL: " + failures.joined(separator: ", "))")
            exit(failures.isEmpty ? 0 : 1)
        }

        /// SwiftUI menu pickers (SwiftUIPopupButton, an NSButton with a menu).
        func popups(in view: NSView?) -> [NSButton] {
            guard let view else { return [] }
            if let b = view as? NSButton, "\(type(of: b))".contains("Popup") { return [b] }
            return view.subviews.flatMap { popups(in: $0) }
        }

        /// The Display tab with the real window-size popup items drawn next to it (a popup menu is
        /// its own window, which cacheDisplay cannot draw and screen capture needs permission for).
        func withMenuItems(_ tab: NSBitmapImageRep, _ items: [String], selected: String) -> NSBitmapImageRep? {
            let font = NSFont.menuFont(ofSize: 13), rowH: CGFloat = 22, pad: CGFloat = 6
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            let menuW = (items.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 100) + 44
            let menuH = items.reduce(pad * 2) { $0 + ($1 == "----" ? 11 : rowH) }
            let size = NSSize(width: tab.size.width + menuW + 24, height: max(tab.size.height, menuH + 40))
            let scale = CGFloat(tab.pixelsWide) / tab.size.width
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill()
            NSRect(origin: .zero, size: size).fill()
            tab.draw(in: NSRect(x: 0, y: size.height - tab.size.height, width: tab.size.width, height: tab.size.height))
            let menuRect = NSRect(x: tab.size.width + 12, y: size.height - 30 - menuH, width: menuW, height: menuH)
            NSColor.controlBackgroundColor.setFill()
            NSColor.separatorColor.setStroke()
            let path = NSBezierPath(roundedRect: menuRect, xRadius: 6, yRadius: 6)
            path.fill()
            path.stroke()
            ("Window size popup (items read from the live menu)" as NSString)
                .draw(at: NSPoint(x: menuRect.minX, y: menuRect.maxY + 8),
                      withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
            var y = menuRect.maxY - pad
            for item in items {
                if item == "----" {
                    y -= 11
                    NSColor.separatorColor.setFill()
                    NSRect(x: menuRect.minX + 10, y: y + 5, width: menuW - 20, height: 1).fill()
                    continue
                }
                y -= rowH
                if item == selected { ("✓" as NSString).draw(at: NSPoint(x: menuRect.minX + 10, y: y + 3), withAttributes: attrs) }
                (item as NSString).draw(at: NSPoint(x: menuRect.minX + 28, y: y + 3), withAttributes: attrs)
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }

        /// Background mute: a SoundControl with a recording krun_snd_control_set_volume shim, driven by
        /// simulated NSApplication resign/become-active notifications and user mute changes.
        func backgroundMute(then done: @escaping () -> Void) {
            var calls: [(Float, Bool)] = []
            let sound = SoundControl(volumeShim: { _, g, m in calls.append((g, m)); return 0 })
            let nc = NotificationCenter.default
            var steps: [(String, () -> Void, ([(Float, Bool)]) -> Bool)] = [
                ("attach", { sound.attach(control: UnsafeMutableRawPointer(bitPattern: 7)!, volume: 0.8, mute: false, muteInBackground: true) },
                 { $0.count == 1 && $0[0] == (0.8, false) }),
                ("resign active: fade out + mute", { nc.post(name: NSApplication.didResignActiveNotification, object: nil) },
                 { c in c.last! == (0.8, true) && c.count >= 3 && c.dropLast().allSatisfy { !$0.1 }
                     && zip(c.dropLast(), c.dropLast().dropFirst()).allSatisfy { $0.0 > $1.0 } }),
                ("become active: unmute + fade in", { nc.post(name: NSApplication.didBecomeActiveNotification, object: nil) },
                 { c in c.first! == (0, false) && c.last! == (0.8, false) && c.allSatisfy { !$0.1 } }),
                ("user mute", { sound.setUser(volume: 0.8, mute: true) }, { $0.count == 1 && $0[0] == (0.8, true) }),
                ("resign while user-muted", { nc.post(name: NSApplication.didResignActiveNotification, object: nil) }, { $0.isEmpty }),
                ("become active while user-muted", { nc.post(name: NSApplication.didBecomeActiveNotification, object: nil) }, { $0.isEmpty }),
                ("user unmute", { sound.setUser(volume: 0.8, mute: false) }, { $0.count == 1 && $0[0] == (0.8, false) }),
                ("option off", { sound.setMuteInBackground(false) }, { $0.isEmpty }),
                ("resign with option off", { nc.post(name: NSApplication.didResignActiveNotification, object: nil) }, { $0.isEmpty }),
                ("option on while inactive: fade out + mute", { sound.setMuteInBackground(true) }, { $0.last.map { $0 == (0.8, true) } ?? false }),
                ("become active", { nc.post(name: NSApplication.didBecomeActiveNotification, object: nil) }, { $0.last.map { $0 == (0.8, false) } ?? false }),
            ]
            func step() {
                guard !steps.isEmpty else {
                    sound.detach(reason: "selftest done")
                    return done()
                }
                let (name, action, check) = steps.removeFirst()
                calls.removeAll()
                action()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let text = calls.map { "(\(String(format: "%.2f", $0.0)), \($0.1 ? "mute" : "on"))" }.joined(separator: " ")
                    let ok = check(calls)
                    log("selftest-settings: background mute: \(name): \(ok ? "ok" : "FAIL") \(text)")
                    if !ok { failures.append("background mute: \(name): \(text)") }
                    step()
                }
            }
            step()
        }

        func compactAlerts(then done: @escaping () -> Void) {
            sw.show(tab: .advanced)
            let reclaimed = DiskCompact.Outcome(path: "selftest.img", beforeAllocated: 8 << 30,
                                                afterAllocated: 4 << 30, detail: "trimmed")
            let unchanged = DiskCompact.Outcome(path: "selftest.img", beforeAllocated: 4 << 30,
                                                afterAllocated: 4 << 30, detail: "already compact")
            var cases: [(String, Result<DiskCompact.Outcome, OptionError>, Bool, Int)] = [
                ("reclaimed sheet", .success(reclaimed), true, 0),
                ("unchanged sheet", .success(unchanged), true, 0),
                ("failure sheet", .failure(OptionError("selftest trim failure")), true, 0),
                ("reclaimed standalone", .success(reclaimed), false, 0),
                ("failure standalone", .failure(OptionError("selftest trim failure")), false, 0),
                ("cancel sheet", .success(reclaimed), true, 1),
                ("cancel standalone", .success(reclaimed), false, 1),
            ]
            func nextAlert() {
                guard !cases.isEmpty else { return done() }
                let (name, result, sheet, button) = cases.removeFirst()
                let alert = DiskCompactAlert.result(result)
                if button == 1 { alert.addButton(withTitle: String(localized: "Cancel")) }
                let expected = NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + button)
                var responses: [NSApplication.ModalResponse] = []
                // A regression to runModal must fail rather than leave this self-test hanging.
                let watchdog = Timer(timeInterval: 1.5, repeats: false) { _ in
                    failures.append("compaction \(name): presentation blocked the main queue")
                    NSApp.modalWindow?.orderOut(nil)
                    NSApp.abortModal()
                }
                RunLoop.main.add(watchdog, forMode: .common)
                RunLoop.main.add(watchdog, forMode: .modalPanel)
                DiskCompactAlert.present(alert, for: sheet ? sw.window : nil) { responses.append($0) }
                watchdog.invalidate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    let visible = alert.window.isVisible && NSApp.modalWindow == nil
                        && (!sheet || sw.window.attachedSheet === alert.window)
                    if !visible || !responses.isEmpty || alert.informativeText.isEmpty {
                        failures.append("compaction \(name): alert missing, modal or completed before dismissal")
                    }
                    log("selftest-settings: compaction \(name): main-queue callback ran while alert remained open: \(visible ? "ok" : "FAIL")")
                    alert.buttons[button].performClick(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if responses != [expected] || alert.window.isVisible {
                            failures.append("compaction \(name): dismissal responses=\(responses.map(\.rawValue)) visible=\(alert.window.isVisible)")
                        }
                        nextAlert()
                    }
                }
            }
            nextAlert()
        }

        /// Display tab: open the real window-size popup, check its items (every size preset, Fit to screen,
        /// Custom…) → DIR/settings-display-presets.{txt,png}, then reveal "Custom…"
        /// (settings-display-custom.png). The saved window size is restored afterwards.
        func displayPresets(then done: @escaping () -> Void) {
            let saved = (settings.windowSizePreset, settings.windowWidth, settings.windowHeight)
            let customTitle = String(localized: "Custom…")
            let fit = LauncherSettings.fitToScreenSize()
            let fitTitle = String(localized: "Fit to screen (\(String(fit.0)) × \(String(fit.1)))")
            let presetTitles = LauncherSettings.sizePresets.map { p in
                String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label))")
            }
            let largerPresetTitles = LauncherSettings.sizePresets.map { p in
                String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label)) — larger than this screen")
            }
            sw.show(tab: .display)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                guard let popup = popups(in: sw.window.contentView)
                    .first(where: { presetTitles.contains($0.title) || largerPresetTitles.contains($0.title)
                        || $0.title == fitTitle || $0.title == customTitle }) else {
                    failures.append("display-presets: no window size popup")
                    return done()
                }
                let selected = popup.title
                let tabShot = sw.snapshot()
                func itemTitles() -> [String] { popup.menu?.items.map { $0.isSeparatorItem ? "----" : $0.title } ?? [] }
                // SwiftUI fills the picker's menu only when it opens. Read the items the moment
                // tracking begins, then close it. While another app is frontmost (the Mac in use)
                // an open can fail — tracking never starts, or ends at once when the other app
                // takes activation — so re-activate and retry a few times.
                var titles: [String] = []
                var attempts = 0
                let nc = NotificationCenter.default
                let began = nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { n in
                    guard let menu = n.object as? NSMenu, menu === popup.menu else { return }
                    titles = itemTitles()
                    DispatchQueue.main.async { menu.cancelTracking() }
                }
                DispatchQueue.main.async {
                    while titles.isEmpty && attempts < 4 {
                        attempts += 1
                        NSApp.activate()
                        sw.window.makeKeyAndOrderFront(nil)
                        // Safety net: never leave the menu open if the notification was missed.
                        let timer = Timer(timeInterval: 1, repeats: false) { _ in
                            if titles.isEmpty { titles = itemTitles() }
                            popup.menu?.cancelTracking()
                        }
                        RunLoop.main.add(timer, forMode: .common)
                        popup.performClick(nil)   // returns when the menu closes (or at once if it did not open)
                        timer.invalidate()
                        if titles.isEmpty {
                            log("selftest-settings: window size popup did not open (attempt \(attempts), app active: \(NSApp.isActive))")
                            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                        }
                    }
                    nc.removeObserver(began)
                    let path = "\(dir)/settings-display-presets.txt"
                    try? (titles.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
                    let presets = titles.filter { presetTitles.contains($0) || largerPresetTitles.contains($0) }
                    log("selftest-settings: \(path): \(titles.count) items, \(presets.count) presets,"
                        + " \(titles.filter { largerPresetTitles.contains($0) }.count) larger than this screen")
                    if presets.count != LauncherSettings.sizePresets.count || !titles.contains(customTitle)
                        || !titles.contains(fitTitle) {
                        failures.append("display-presets: unexpected items \(titles)")
                    }
                    capture("display-presets", tabShot.flatMap { withMenuItems($0, titles, selected: selected) })
                    settings.windowSizePreset = LauncherSettings.customPreset
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        capture("display-custom", sw.snapshot())
                        (settings.windowSizePreset, settings.windowWidth, settings.windowHeight) = saved
                        done()
                    }
                }
            }
        }

        /// Advanced tab with a custom VM size above this Mac's limits (all cores, all the RAM the
        /// stepper allows): both orange warnings (settings-advanced-custom.png). Restored afterwards.
        func advancedCustom(then done: @escaping () -> Void) {
            let saved = (settings.cpus, settings.memMiB)
            settings.cpus = ProcessInfo.processInfo.activeProcessorCount
            settings.memMiB = max(4, Int(ProcessInfo.processInfo.physicalMemory >> 30) - 4) * 1024
            let host = VMSizing.Host.current
            log("selftest-settings: advanced custom: \(settings.cpus) vCPUs (warning: \(VMSizing.cpuWarning(cpus: settings.cpus, host: host) != nil)), "
                + "\(settings.memMiB) MiB (warning: \(VMSizing.memWarning(memMiB: settings.memMiB, host: host) != nil))")
            SettingsSearchResult.matches("RAM").first?.open(in: context)
            sw.show(tab: .advanced)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                capture("advanced-custom", sw.snapshot())
                (settings.cpus, settings.memMiB) = saved
                done()
            }
        }

        /// Exercise the real SwiftUI field, including clearing and reopening it: an example
        /// assignment in the empty-field prompt looked like a forced title default (STEAMAC-8X).
        func profileLaunchOptions(then done: @escaping () -> Void) {
            func fields(_ view: NSView) -> [NSTextField] {
                (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
            }
            // Exclude the persistent sidebar search. The form may scroll the launch field out of view.
            func launchField() -> NSTextField? {
                guard let root = sw.window.contentView else { return nil }
                root.layoutSubtreeIfNeeded()
                let inputs = fields(root).filter {
                    $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.placeholderString != String(localized: "Search settings")
                }
                guard let field = inputs.first, inputs.count == 1 else { return nil }
                field.scrollToVisible(field.bounds)
                return field
            }
            guard launchField()?.stringValue == profileTestEnv else {
                failures.append("profiles: launch options fixture field missing")
                return done()
            }
            var values = ["", "VKD3D_CONFIG=dxr", "", "PROTON_LOG=1", ""]
            func step() {
                guard let field = launchField() else {
                    failures.append("profiles: launch options field missing")
                    return done()
                }
                if field.placeholderString?.contains("VKD3D_CONFIG=dxr") == true {
                    failures.append("profiles: empty launch options look like a forced DXR assignment")
                }
                guard !values.isEmpty else {
                    sw.show(tab: .general)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        sw.show(tab: .games)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            if let reopened = launchField() {
                                if !reopened.stringValue.isEmpty || !settings.profile(for: profileID).env.isEmpty {
                                    failures.append("profiles: cleared launch options changed after reopening Games")
                                }
                            } else {
                                failures.append("profiles: launch options field missing after reopening Games")
                            }
                            done()
                        }
                    }
                    return
                }
                let value = values.removeFirst()
                field.selectText(nil)
                guard let editor = field.currentEditor() as? NSTextView else {
                    failures.append("profiles: launch options field editor missing")
                    return done()
                }
                editor.selectAll(nil)
                editor.insertText(value, replacementRange: editor.selectedRange())
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    // The normal domain is Bundle.main's identifier and uses .standard;
                    // reopening it as a suite is rejected by UserDefaults.
                    let data = settings.defaults.data(forKey: "profile.\(profileID)")
                    let stored = data.flatMap { try? JSONDecoder().decode(GameProfile.self, from: $0) }
                    if settings.profile(for: profileID).env != value || stored?.env != value {
                        failures.append("profiles: launch options edit did not persist: \(value) (model=\(settings.profile(for: profileID).env), stored=\(stored?.env ?? "<missing>"))")
                    }
                    step()
                }
            }
            step()
        }

        /// The first-run assistant: DIR/settings-first-run.png (Welcome) and one PNG per later step,
        /// Install with a made-up download status.
        func assistantSteps(then: @escaping () -> Void) {
            CreateDiskWindowController.show(settings: settings, firstRun: true)
            guard let model = CreateDiskWindowController.visibleModel else {
                failures.append("first-run: assistant did not open")
                return then()
            }
            let download = DiskCreator.Status(title: "Downloading SteamOS…", detail: "",
                                              localizedTitle: String(localized: "Downloading SteamOS…"),
                                              localizedDetail: String(localized: "\("42")% · \("1.9") of \("4.5") GB · \("38") MB/s"),
                                              fraction: 0.33, stage: "reconstruct", stageFraction: 0.42)
            var shots: ArraySlice<(String, () -> Void)> = [
                ("first-run", { model.preview(step: .welcome) }),
                ("first-run-setup", { model.preview(step: .setup) }),
                ("first-run-license", { model.preview(step: .license) }),
                ("first-run-install", { model.preview(step: .install, status: download, remaining: 7 * 60, running: true) }),
                ("first-run-ready", { model.preview(step: .install, done: true) }),
            ]
            func shot() {
                guard let (name, show) = shots.popFirst() else {
                    CreateDiskWindowController.visibleWindow?.close()
                    return then()
                }
                show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    capture(name, CreateDiskWindowController.visibleWindow.flatMap(SettingsWindowController.snapshot))
                    shot()
                }
            }
            shot()
        }

        func next() {
            guard let tab = tabs.popFirst() else {
                CreateDiskWindowController.show(settings: settings)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    capture("create-disk", CreateDiskWindowController.visibleWindow.flatMap(SettingsWindowController.snapshot))
                    CreateDiskWindowController.visibleWindow?.close()
                    assistantSteps {
                        // The "What is sent" popover content, in a plain window.
                        let host = NSHostingView(rootView: WhatIsSentView())
                        let w = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled],
                                         backing: .buffered, defer: false)
                        w.title = String(localized: "What is sent")
                        w.contentView = host
                        w.isReleasedWhenClosed = false
                        w.center()
                        w.makeKeyAndOrderFront(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            capture("what-is-sent", SettingsWindowController.snapshot(w))
                            w.orderOut(nil)
                            compactAlerts { displayPresets { advancedCustom { backgroundMute(then: finish) } } }
                        }
                    }
                }
                return
            }
            sw.show(tab: tab)
            // Let the tab switch animation and SwiftUI layout settle.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                capture(tab.name, sw.snapshot())
                if tab == .graphics {
                    var pages = EngineChoice.allCases[...]
                    func showPage() {
                        context.enginePage = pages.popFirst()
                        guard let engine = context.enginePage else { return next() }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            capture("graphics-" + engine.rawValue, sw.snapshot())
                            showPage()
                        }
                    }
                    showPage()
                } else if tab == .controller, settings.virtualPad {
                    do {
                        let preview = try GamepadBridge.previewPlayers(settings: settings)
                        context.gamepad = preview
                        NotificationCenter.default.post(name: .gamepadPlayersChanged, object: preview)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            withExtendedLifetime(preview) { capture("controller-players", sw.snapshot()) }
                            context.gamepad = nil
                            next()
                        }
                    } catch {
                        failures.append("controller capture: \(error)")
                        next()
                    }
                } else if tab == .games {
                    context.expandedGame = profileID
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        capture("games-expanded", sw.snapshot())
                        context.showGameAdvanced = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            profileLaunchOptions(then: next)
                        }
                    }
                } else { next() }
            }
        }
        DispatchQueue.main.async { app.activate(); next() }
        app.run()
        exit(0)
    }
}
