//! Per-game lifetime and memory statistics on the existing heartbeat tick.
//! Steam's user scopes, not focus or windows, define a run: background games
//! and games still starting are included, and multiple scopes remain one run.

use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::io::Read;
use std::os::unix::{ffi::OsStrExt, fs::OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::{appname, focus::STEAM_UI_APPID, freeze, port::Port};

const MEMORY_INTERVAL: Duration = Duration::from_secs(5);

struct Run {
    next_memory: Instant,
    proton_sent: bool,
}

pub struct Games {
    cgroup_root: Option<PathBuf>,
    steam_root: PathBuf,
    meminfo: PathBuf,
    proc_root: PathBuf,
    running: BTreeMap<u32, Run>,
    last_started: Option<u32>,
}

impl Games {
    pub fn new() -> Games {
        Games {
            cgroup_root: freeze::user_manager_cgroup(),
            steam_root: appname::steam_root(),
            meminfo: PathBuf::from("/proc/meminfo"),
            proc_root: PathBuf::from("/proc"),
            running: BTreeMap::new(),
            last_started: None,
        }
    }

    /// Keep the last launch after its scope exits: startup failures often end before reporting.
    pub fn diagnostic_appid(&self) -> Option<u32> {
        self.last_started.filter(|id| self.running.contains_key(id))
            .or_else(|| self.running.keys().next().copied())
            .or(self.last_started)
    }

    /// Called only after a heartbeat timer expiration, in both main loops.
    /// Events use the normal queued send path; stale periodic samples never
    /// compete with queued events when the host is temporarily not reading.
    pub fn pump(&mut self, now: Instant, port: &mut Port, names: &mut appname::Names) {
        let Some(root) = &self.cgroup_root else { return };
        let Ok(mut scopes) = freeze::game_scopes(root) else { return };
        scopes.remove(&0);
        scopes.remove(&STEAM_UI_APPID);
        self.running.retain(|appid, _| {
            if scopes.contains_key(appid) {
                true
            } else {
                port.send(&format!("game-exit {appid}"));
                crate::fexcache::after_exit(&self.steam_root, *appid);
                false
            }
        });
        // Resolve libraries only if a run still needs its Proton version, and
        // only once this tick. Refreshing later notices newly added libraries.
        let mut libraries = None;
        let mut guest_used = None;
        for (appid, paths) in scopes {
            let run = self.running.entry(appid).or_insert_with(|| {
                self.last_started = Some(appid);
                port.send(&format!("game-start {appid}"));
                names.report(appid, port);
                Run { next_memory: now + MEMORY_INTERVAL, proton_sent: false }
            });
            // The scope exists before Proton has chosen and prepared the prefix.
            if !run.proton_sent {
                if let Some(wine) = wine_run(&self.proc_root, &paths, appid) {
                    let dirs = libraries.get_or_insert_with(|| appname::library_dirs(&self.steam_root));
                    if let Some((version, gfx)) = proton_info(dirs, appid, &wine) {
                        port.send(&format!("game-proton {appid} {version}"));
                        port.send(&format!("game-gfx {appid} {gfx}"));
                        run.proton_sent = true;
                    }
                }
            }
            if now >= run.next_memory {
                run.next_memory = now + MEMORY_INTERVAL;
                if !port.has_pending() {
                    let used = guest_used.get_or_insert_with(|| guest_used_kib(&self.meminfo));
                    if let (Some(anon), Some(used)) = (anon_kib(&paths), *used) {
                        port.send_quiet(&format!("game-mem {appid} {anon} {used}"));
                    }
                }
            }
        }
    }
}

/// The prefix version's first token only, stripped to printable ASCII and
/// bounded so a malformed file cannot add protocol fields or extra lines.
fn version_token(text: &str) -> Option<String> {
    let token = text.lines().next()?.split_whitespace().next()?;
    let clean: String = token.chars().filter(|c| c.is_ascii_graphic()).take(64).collect();
    if clean.is_empty() { None } else { Some(clean) }
}

struct WineRun {
    compatdata: Option<PathBuf>,
    gptk_suffix: Option<&'static str>,
}

fn prefix_file(path: &Path) -> Option<String> {
    let mut file = std::fs::OpenOptions::new().read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path).ok()?;
    if !file.metadata().ok()?.is_file() {
        return None;
    }
    let mut text = String::new();
    file.read_to_string(&mut text).ok()?;
    Some(text)
}

fn proton_info(libraries: &[PathBuf], appid: u32, wine: &WineRun) -> Option<(String, &'static str)> {
    let suffix = wine.gptk_suffix.unwrap_or_default();
    let relative = format!("steamapps/compatdata/{appid}{suffix}");
    let mut resolved_active = None;
    for library in libraries {
        let prefix = library.join(&relative);
        if let Some(active) = &wine.compatdata {
            // Steam's environment and libraryfolders.vdf can name the same library through
            // different symlinks. Never open a version file from a path supplied by a process.
            if active != &prefix {
                let resolved = resolved_active.get_or_insert_with(|| std::fs::canonicalize(active).ok());
                if !resolved.as_ref().is_some_and(|active| {
                    std::fs::canonicalize(&prefix).as_ref().is_ok_and(|library| library == active)
                }) {
                    continue;
                }
            }
        }
        let Some(version) = prefix_file(&prefix.join("version")).and_then(|text| version_token(&text)) else { continue };
        if wine.gptk_suffix.is_some() {
            return Some((version, "gptk"));
        }
        // Proton's config_info stores fonts_dir then lib_dir after its version.
        // Use the actual run's tool, never the global DXMT boot toggle.
        let dxmt = prefix_file(&prefix.join("config_info"))
            .and_then(|info| info.lines().nth(2).map(PathBuf::from))
            .filter(|lib| lib.is_absolute())
            .is_some_and(|lib| lib.join("wine/.steamac-dxmt").is_file());
        return Some((version, if dxmt { "dxmt" } else { "vulkan" }));
    }
    None
}

fn wine_loader(name: &[u8]) -> bool {
    matches!(name, b"wine" | b"wine64" | b"wine-preloader" | b"wine64-preloader")
}

fn wine_process(process: &Path) -> Option<()> {
    // A wrapper or Proton's Python script can have the .exe in its arguments long before Wine.
    let exe = std::fs::read_link(process.join("exe")).ok()?;
    let name = exe.file_name()?.as_bytes();
    if wine_loader(name) {
        return Some(());
    }
    let emulated = matches!(name, b"FEX" | b"FEXInterpreter" | b"FEXLoader");
    if !emulated && name != b"wineserver" {
        return None;
    }
    let cmdline = std::fs::read(process.join("cmdline")).ok()?;
    let mut args = cmdline.split(|b| *b == 0);
    args.next()?;
    let name = if emulated {
        // The FEX interpreter's first operand is the emulated executable.
        Path::new(OsStr::from_bytes(args.next()?)).file_name()?.as_bytes()
    } else {
        name
    };
    (wine_loader(name) || (name == b"wineserver" && !args.any(|arg| arg == b"-w"))).then_some(())
}

fn process_wine_run(process: &Path, appid: &str) -> Option<WineRun> {
    wine_process(process)?;
    let env = std::fs::read(process.join("environ")).ok()?;
    let mut compatdata = None;
    let mut prefix = None;
    let mut gptk_run = false;
    for entry in env.split(|b| *b == 0) {
        if let Some(path) = entry.strip_prefix(b"STEAM_COMPAT_DATA_PATH=") {
            compatdata = Some(Path::new(OsStr::from_bytes(path)));
        } else if let Some(path) = entry.strip_prefix(b"WINEPREFIX=") {
            let path = Path::new(OsStr::from_bytes(path));
            if path.file_name()? != "pfx" {
                return None;
            }
            prefix = path.parent();
        } else if entry == b"STEAMAC_GPTK_RUN=1" {
            gptk_run = true;
        }
    }
    if let Some(path) = compatdata.or(prefix) {
        if !path.is_absolute() || compatdata.zip(prefix).is_some_and(|(data, pfx)| data != pfx) {
            return None;
        }
        let name = path.file_name()?.to_str()?;
        if name == appid {
            return Some(WineRun { compatdata: Some(path.to_owned()), gptk_suffix: None });
        }
        // GPTK can reuse an older prefix. Only a marked game launch counts, never setup.
        if gptk_run && compatdata.is_some() && prefix.is_some() {
            let suffix = ["-steamac-d3dmetal", "-steamac-dozen", "-steamac-dozen32"]
                .into_iter().find(|suffix| name.strip_suffix(*suffix) == Some(appid))?;
            return Some(WineRun { compatdata: Some(path.to_owned()), gptk_suffix: Some(suffix) });
        }
        return None;
    }
    Some(WineRun { compatdata: None, gptk_suffix: None })
}

fn wine_run(proc_root: &Path, scopes: &[PathBuf], appid: u32) -> Option<WineRun> {
    let appid = appid.to_string();
    let mut legacy = None;
    for scope in scopes {
        let Ok(procs) = std::fs::read_to_string(scope.join("cgroup.procs")) else { continue };
        for pid in procs.lines() {
            if let Some(wine) = process_wine_run(&proc_root.join(pid), &appid) {
                if wine.compatdata.is_some() {
                    return Some(wine);
                }
                legacy = Some(wine);
            }
        }
    }
    legacy
}

/// memory.stat is in bytes. Sum before rounding to KiB; omit a sample if a
/// scope vanishes during the scan rather than publishing a partial total.
fn anon_kib(scopes: &[PathBuf]) -> Option<u64> {
    let mut total = 0u64;
    for scope in scopes {
        let stat = std::fs::read_to_string(scope.join("memory.stat")).ok()?;
        let anon: u64 = stat.lines().find_map(|line| {
            let mut fields = line.split_whitespace();
            (fields.next()? == "anon").then(|| fields.next()?.parse().ok()).flatten()
        })?;
        total = total.saturating_add(anon);
    }
    Some(total / 1024)
}

fn guest_used_kib(path: &Path) -> Option<u64> {
    let text = std::fs::read_to_string(path).ok()?;
    let mut total = None;
    let mut available = None;
    for line in text.lines() {
        let mut fields = line.split_whitespace();
        match fields.next() {
            Some("MemTotal:") => total = fields.next().and_then(|v| v.parse::<u64>().ok()),
            Some("MemAvailable:") => available = fields.next().and_then(|v| v.parse::<u64>().ok()),
            _ => {}
        }
    }
    total?.checked_sub(available?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static NEXT: AtomicUsize = AtomicUsize::new(0);

    struct Fixture {
        root: PathBuf,
        games: Games,
        names: appname::Names,
        port: Port,
        now: Instant,
    }

    impl Fixture {
        fn new() -> Fixture {
            let root = std::env::temp_dir().join(format!("fx-games-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
            let cgroup = root.join("cgroup");
            let steam = root.join("steam");
            std::fs::create_dir_all(&cgroup).unwrap();
            std::fs::create_dir_all(steam.join("steamapps")).unwrap();
            let meminfo = root.join("meminfo");
            std::fs::write(&meminfo, "MemTotal: 100000 kB\nMemFree: 1000 kB\nMemAvailable: 40000 kB\n").unwrap();
            let output = root.join("port");
            std::fs::write(&output, "").unwrap();
            let port = Port::open(output.to_str().unwrap()).unwrap();
            Fixture {
                names: appname::Names::new(steam.clone(), root.join("named")),
                games: Games { cgroup_root: Some(cgroup), steam_root: steam, meminfo, proc_root: root.join("proc"), running: BTreeMap::new(), last_started: None },
                root, port, now: Instant::now(),
            }
        }

        /// A scope whose one process already runs the game's .exe (Wine is up).
        fn scope(&self, name: &str, anon: u64) -> PathBuf {
            self.scope_running(name, anon, &["wine64", "C:\\game\\game.exe"])
        }

        fn scope_running(&self, name: &str, anon: u64, args: &[&str]) -> PathBuf {
            let path = self.games.cgroup_root.as_ref().unwrap().join("app.slice").join(name);
            std::fs::create_dir_all(&path).unwrap();
            std::fs::write(path.join("memory.stat"), format!("file 999999\nanon {anon}\nanon_thp 999999\n")).unwrap();
            self.process(&path, args[0], args, None, false);
            path
        }

        fn process(&self, scope: &Path, exe: &str, args: &[&str], compatdata: Option<&Path>, gptk: bool) {
            let pid = NEXT.fetch_add(1, Ordering::Relaxed) + 100;
            let proc = self.games.proc_root.join(pid.to_string());
            std::fs::create_dir_all(&proc).unwrap();
            std::os::unix::fs::symlink(exe, proc.join("exe")).unwrap();
            std::fs::write(proc.join("cmdline"), args.iter().map(|a| format!("{a}\0")).collect::<String>()).unwrap();
            let mut env = compatdata.map_or_else(String::new, |path| {
                let path = path.display();
                format!("STEAM_COMPAT_DATA_PATH={path}\0WINEPREFIX={path}/pfx/\0")
            });
            if gptk {
                env.push_str("STEAMAC_GPTK_RUN=1\0");
            }
            std::fs::write(proc.join("environ"), env).unwrap();
            std::fs::write(scope.join("cgroup.procs"), format!("{pid}\n")).unwrap();
        }

        fn version(&self, library: &Path, prefix: &str, version: &str) -> PathBuf {
            let prefix = library.join("steamapps/compatdata").join(prefix);
            std::fs::create_dir_all(&prefix).unwrap();
            std::fs::write(prefix.join("version"), version).unwrap();
            prefix
        }

        fn tick(&mut self, seconds: u64) {
            self.games.pump(self.now + Duration::from_secs(seconds), &mut self.port, &mut self.names);
        }

        fn lines(&self) -> Vec<String> {
            std::fs::read_to_string(self.root.join("port")).unwrap().lines().map(str::to_owned).collect()
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn scope_lifetime_and_memory_across_scopes() {
        let mut f = Fixture::new();
        f.tick(0);
        assert!(f.lines().is_empty());
        let a = f.scope("app-steam-app570-1.scope", 1536);
        let b = f.scope("app-steam-app570-2.scope", 2560);
        f.tick(1);
        f.tick(5);
        assert_eq!(f.lines(), ["game-start 570"]);
        f.tick(6);
        assert_eq!(f.lines(), ["game-start 570", "game-mem 570 4 60000"]);
        std::fs::remove_dir_all(a).unwrap();
        f.tick(7);
        assert_eq!(f.lines().len(), 2);
        std::fs::remove_dir_all(b).unwrap();
        f.tick(8);
        f.tick(9);
        assert_eq!(f.lines(), ["game-start 570", "game-mem 570 4 60000", "game-exit 570"]);
    }

    #[test]
    fn diagnostics_prefer_running_then_last_launched_game() {
        let mut f = Fixture::new();
        assert_eq!(f.games.diagnostic_appid(), None);
        let first = f.scope("app-steam-app570-1.scope", 1024);
        f.tick(0);
        assert_eq!(f.games.diagnostic_appid(), Some(570));
        let second = f.scope("app-steam-app4356430-1.scope", 1024);
        f.tick(1);
        assert_eq!(f.games.diagnostic_appid(), Some(4356430));
        std::fs::remove_dir_all(second).unwrap();
        f.tick(2);
        assert_eq!(f.games.diagnostic_appid(), Some(570));
        std::fs::remove_dir_all(first).unwrap();
        f.tick(3);
        assert_eq!(f.games.diagnostic_appid(), Some(4356430));
    }

    #[test]
    fn already_running_once_and_non_games_ignored() {
        let mut f = Fixture::new();
        f.scope("app-steam-app570-1.scope", 1024);
        for name in ["app-steam-app769-1.scope", "app-steam-app0-1.scope", "app-steam-app+1-1.scope", "app-steam-app42-.scope"] {
            f.scope(name, 1024);
        }
        f.tick(0);
        f.tick(1);
        f.tick(2);
        assert_eq!(f.lines(), ["game-start 570"]);
    }

    #[test]
    fn proton_retries_libraries_and_resets_after_exit() {
        let mut f = Fixture::new();
        let scope = f.scope("app-steam-app570-1.scope", 1024);
        f.tick(0);
        let library = f.root.join("extra-library");
        std::fs::write(f.games.steam_root.join("steamapps/libraryfolders.vdf"), format!("\"libraryfolders\" {{ \"1\" {{ \"path\" \"{}\" }} }}", library.display())).unwrap();
        let prefix = library.join("steamapps/compatdata/570");
        std::fs::create_dir_all(&prefix).unwrap();
        std::fs::write(prefix.join("version"), "\n10.0-104\n").unwrap();
        f.tick(1);
        assert_eq!(f.lines(), ["game-start 570"]);
        std::fs::write(prefix.join("version"), "  10.0-104 extra fields\nsecond-line\n").unwrap();
        f.tick(2);
        std::fs::write(prefix.join("version"), "11.0-1\n").unwrap();
        f.tick(3);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 10.0-104", "game-gfx 570 vulkan"]);
        std::fs::remove_dir_all(scope).unwrap();
        f.tick(4);
        f.scope("app-steam-app570-2.scope", 1024);
        f.tick(5);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 10.0-104", "game-gfx 570 vulkan", "game-exit 570", "game-start 570", "game-proton 570 11.0-1", "game-gfx 570 vulkan"]);
    }

    #[test]
    fn version_is_one_bounded_printable_token() {
        assert_eq!(version_token("  10.0-104\tother\nignored"), Some("10.0-104".into()));
        assert_eq!(version_token("10.\u{7}0-β104\n"), Some("10.0-104".into()));
        assert_eq!(version_token(&"x".repeat(100)), Some("x".repeat(64)));
        assert_eq!(version_token("\n10.0-104"), None);
        assert_eq!(version_token("β"), None);
    }

    #[test]
    fn gfx_uses_running_protons_marker_and_follows_version() {
        let mut f = Fixture::new();
        f.scope("app-steam-app570-1.scope", 1024);
        let prefix = f.games.steam_root.join("steamapps/compatdata/570");
        let lib = f.root.join("Proton 10.0/files/lib");
        std::fs::create_dir_all(&prefix).unwrap();
        std::fs::create_dir_all(lib.join("wine")).unwrap();
        std::fs::write(prefix.join("version"), "10.0-104\n").unwrap();
        std::fs::write(prefix.join("config_info"), format!("10.0-104\n/fonts/\n{}/\n/steam/\n", lib.display())).unwrap();
        std::fs::write(lib.join("wine/.steamac-dxmt"), "").unwrap();
        f.tick(0);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 10.0-104", "game-gfx 570 dxmt"]);
    }

    #[test]
    fn proton_waits_for_wine_so_a_switched_tool_is_reported() {
        let mut f = Fixture::new();
        // Only the reaper and Proton's setup script so far; the prefix still names the old tool.
        let scope = f.scope_running("app-steam-app570-1.scope", 1024, &["python3", "/steam/common/Proton 10.0/proton", "waitforexitandrun"]);
        let prefix = f.games.steam_root.join("steamapps/compatdata/570");
        std::fs::create_dir_all(&prefix).unwrap();
        std::fs::write(prefix.join("version"), "11.0-100\n").unwrap();
        f.tick(0);
        assert_eq!(f.lines(), ["game-start 570"]);
        // Setup rewrote the prefix, then Wine started the game (here under FEX).
        std::fs::write(prefix.join("version"), "10.1000-105\n").unwrap();
        f.process(&scope, "/usr/bin/FEX", &["FEXInterpreter", "/proton/files/bin/wine64", "C:\\Game\\GAME.EXE"], None, false);
        f.tick(1);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 10.1000-105", "game-gfx 570 vulkan"]);
    }

    #[test]
    fn gptk_requires_live_wine_after_setup() {
        let mut f = Fixture::new();
        let scope = f.scope("app-steam-app570-1.scope", 1024);
        f.version(&f.games.steam_root, "570", "10.0-104\n");
        let direct = f.version(&f.games.steam_root, "570-steamac-d3dmetal", "11.0-100\n");
        let dozen = f.version(&f.games.steam_root, "570-steamac-dozen", "11.0-100\n");
        let lib = f.root.join("stale-dxmt/files/lib");
        std::fs::create_dir_all(lib.join("wine")).unwrap();
        std::fs::write(lib.join("wine/.steamac-dxmt"), "").unwrap();
        std::fs::write(direct.join("config_info"), format!("11.0-100\n/fonts/\n{}/\n", lib.display())).unwrap();
        for (tick, (exe, args, compat, tagged)) in [
            ("python3", &["python3", "proton", "waitforexitandrun", "C:\\GAME.EXE"][..], &direct, true),
            ("wine64", &["wine64", "winepath", "-w", "/"][..], &direct, false),
            ("wineserver", &["wineserver", "-w"][..], &direct, true),
            ("wine64", &["wine64", "C:\\GAME.EXE"][..], &dozen, false),
        ].into_iter().enumerate() {
            f.process(&scope, exe, args, Some(compat), tagged);
            f.tick(tick as u64);
            assert_eq!(f.lines(), ["game-start 570"]);
        }
        f.process(&scope, "wine64", &["wine64", "C:\\GAME.EXE"], Some(&direct), true);
        f.tick(4);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 11.0-100", "game-gfx 570 gptk"]);
    }

    #[test]
    fn stock_fallback_ignores_stale_separate_prefixes() {
        let mut f = Fixture::new();
        let stock = f.version(&f.games.steam_root, "570", "10.0-104\n");
        f.version(&f.games.steam_root, "570-steamac-d3dmetal", "11.0-100\n");
        f.version(&f.games.steam_root, "570-steamac-dozen", "11.0-101\n");
        let scope = f.scope_running("app-steam-app570-1.scope", 1024, &["sh", "/steamac-d3dmetal-test/tool/run", "run", "C:\\GAME.EXE"]);
        f.tick(0);
        assert_eq!(f.lines(), ["game-start 570"]);
        f.process(&scope, "wine64", &["wine64", "C:\\GAME.EXE"], Some(&stock), false);
        f.tick(1);
        assert_eq!(f.lines(), ["game-start 570", "game-proton 570 10.0-104", "game-gfx 570 vulkan"]);
    }

    #[test]
    fn active_prefix_in_second_library_retries_without_reading_stale_first_library() {
        for (prefix, gfx) in [
            ("570", "vulkan"),
            ("570-steamac-d3dmetal", "gptk"),
            ("570-steamac-dozen", "gptk"),
            ("570-steamac-dozen32", "gptk"),
        ] {
            let mut f = Fixture::new();
            f.version(&f.games.steam_root, prefix, "10.0-104\n");
            let library = f.root.join("second library");
            let alias = f.root.join("library alias");
            let active = f.version(&library, prefix, "\n");
            let active_alias = alias.join("steamapps/compatdata").join(prefix);
            std::os::unix::fs::symlink(&library, &alias).unwrap();
            let scope = f.scope("app-steam-app570-1.scope", 1024);
            f.process(&scope, "wine64", &["wine64", "C:\\GAME.EXE"], Some(&active_alias), gfx == "gptk");
            f.tick(0);
            std::fs::write(f.games.steam_root.join("steamapps/libraryfolders.vdf"), format!("\"libraryfolders\" {{ \"1\" {{ \"path\" \"{}\" }} }}", library.display())).unwrap();
            f.tick(1);
            assert_eq!(f.lines(), ["game-start 570"]);
            std::fs::write(active.join("version"), "11.0-102\n").unwrap();
            f.tick(2);
            assert_eq!(f.lines(), ["game-start 570", "game-proton 570 11.0-102", &format!("game-gfx 570 {gfx}")]);
        }
    }

    #[test]
    fn live_gptk_does_not_read_an_unlisted_prefix_or_symlinked_version() {
        let mut f = Fixture::new();
        let name = "570-steamac-d3dmetal";
        let unlisted = f.version(&f.root.join("unlisted"), name, "not-a-steam-version\n");
        let known = f.version(&f.games.steam_root, name, "11.0-100\n");
        let scope = f.scope("app-steam-app570-1.scope", 1024);
        f.process(&scope, "wine64", &["wine64"], Some(&unlisted), true);
        f.tick(0);
        std::fs::remove_file(known.join("version")).unwrap();
        std::os::unix::fs::symlink(unlisted.join("version"), known.join("version")).unwrap();
        f.process(&scope, "wine64", &["wine64"], Some(&known), true);
        f.tick(1);
        assert_eq!(f.lines(), ["game-start 570"]);
    }

    #[test]
    fn failed_root_scan_does_not_end_running_games() {
        let mut f = Fixture::new();
        f.scope("app-steam-app570-1.scope", 1024);
        f.tick(0);
        let cgroup = f.games.cgroup_root.clone().unwrap();
        let hidden = f.root.join("unavailable");
        std::fs::rename(&cgroup, &hidden).unwrap();
        f.tick(1);
        std::fs::rename(hidden, cgroup).unwrap();
        f.tick(2);
        assert_eq!(f.lines(), ["game-start 570"]);
    }

    #[test]
    fn game_name_shared_with_focus_and_persisted_once_per_boot() {
        for focus_first in [false, true] {
            let mut f = Fixture::new();
            std::fs::write(f.games.steam_root.join("steamapps/appmanifest_570.acf"),
                "\"AppState\" { \"name\" \"Dota 2\" }").unwrap();
            if focus_first {
                // The same reporter is called by Focus when its app changes.
                f.names.report(570, &mut f.port);
            }
            let scope = f.scope("app-steam-app570-1.scope", 1024);
            f.tick(0);
            if focus_first {
                assert_eq!(f.lines(), ["game 570 Dota 2", "game-start 570"]);
            } else {
                // No X connection/window is needed to send the display name.
                assert_eq!(f.lines(), ["game-start 570", "game 570 Dota 2"]);
            }
            f.names.report(570, &mut f.port);
            f.names = appname::Names::new(f.games.steam_root.clone(), f.root.join("named"));
            f.names.report(570, &mut f.port);
            assert_eq!(f.lines().len(), 2);
            std::fs::remove_dir_all(scope).unwrap();
            f.tick(1);
            f.scope("app-steam-app570-2.scope", 1024);
            f.tick(2);
            assert_eq!(f.lines().iter().filter(|line| line.as_str() == "game 570 Dota 2").count(), 1);
        }
    }

    #[test]
    fn events_survive_backpressure_and_memory_is_skipped() {
        let mut f = Fixture::new();
        let fifo = f.root.join("fifo");
        let name = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        f.port = Port::open(fifo.to_str().unwrap()).unwrap();
        let fd = f.port.read_fd().unwrap();
        let filler = [b'x'; 4096];
        loop {
            let n = unsafe { libc::write(fd, filler.as_ptr() as *const libc::c_void, filler.len()) };
            if n < 0 {
                assert_eq!(std::io::Error::last_os_error().kind(), std::io::ErrorKind::WouldBlock);
                break;
            }
        }
        let scope = f.scope("app-steam-app570-1.scope", 1024);
        f.tick(0);
        assert!(f.port.has_pending());
        f.tick(5);
        let prefix = f.games.steam_root.join("steamapps/compatdata/570");
        std::fs::create_dir_all(&prefix).unwrap();
        std::fs::write(prefix.join("version"), "10.0-104\n").unwrap();
        f.tick(6);
        std::fs::remove_dir_all(scope).unwrap();
        f.tick(7);
        let mut buf = [0u8; 4096];
        while unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) } > 0 {}
        f.port.flush();
        assert!(!f.port.has_pending());
        let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
        assert!(n > 0);
        assert_eq!(std::str::from_utf8(&buf[..n as usize]).unwrap(),
            "game-start 570\ngame-proton 570 10.0-104\ngame-gfx 570 vulkan\ngame-exit 570\n");
    }
}
