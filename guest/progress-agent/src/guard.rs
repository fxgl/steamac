//! `memory-guard` (root, fx-memory-guard.service): ends the game when SteamOS stands
//! still for lack of memory.
//!
//! SteamOS swaps only to zram. With zram full the kernel keeps dropping program code and
//! reading it back instead of calling its OOM killer. That code still counts as available,
//! so MemAvailable can stay at 15% while nothing on screen moves. What tells a frozen
//! SteamOS from a game that is merely short of memory is who waits: in a freeze Steam and
//! gamescope (session.slice) wait for memory too, not only the game (app.slice).
//! systemd-oomd cannot express that: it picks its victim inside the slice it watches.

use std::collections::VecDeque;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::freeze;

/// Share of WINDOW in which nothing in session.slice could run for lack of memory.
const STALL_PCT: u64 = 20;
const WINDOW: Duration = Duration::from_secs(5);
/// How long the share has to stay that high. A game that loads can stop everything for a
/// few seconds and then run well.
const LASTS: Duration = Duration::from_secs(10);
/// Ending a program that holds less than this share of the RAM would not help.
const VICTIM_DIV: u64 = 10;

/// `full` stall counter of a PSI file, microseconds.
fn stalled_us(pressure: &str) -> Option<u64> {
    pressure.lines().find(|l| l.starts_with("full "))?.rsplit_once("total=")?.1.trim().parse().ok()
}

fn field_text<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    text.lines().find_map(|l| l.strip_prefix(name)).map(str::trim)
}

/// A number from /proc/meminfo, /proc/<pid>/status or memory.stat.
fn field(text: &str, name: &str) -> Option<u64> {
    field_text(text, name)?.split_whitespace().next()?.parse().ok()
}

#[derive(Default)]
struct Stall {
    samples: VecDeque<(Instant, u64)>,
    since: Option<Instant>,
}

impl Stall {
    /// True once the stall has lasted, for as long as it does.
    fn push(&mut self, now: Instant, total_us: u64) -> bool {
        self.samples.push_back((now, total_us));
        // Keep one sample at least WINDOW old.
        while self.samples.get(1).is_some_and(|s| now - s.0 >= WINDOW) {
            self.samples.pop_front();
        }
        let first = self.samples[0];
        let elapsed = now - first.0;
        if elapsed < WINDOW || (total_us.saturating_sub(first.1) as u128) * 100 < elapsed.as_micros() * STALL_PCT as u128 {
            self.since = None;
            return false;
        }
        now - *self.since.get_or_insert(now) >= LASTS
    }
}

struct Victim {
    name: String,
    kib: u64,
    target: Target,
}

enum Target {
    Game(Vec<PathBuf>),
    Process(i32),
}

impl Victim {
    fn end(&self) -> bool {
        match &self.target {
            Target::Game(scopes) => scopes.iter().filter(|c| fs::write(c.join("cgroup.kill"), "1").is_ok()).count() > 0,
            Target::Process(pid) => unsafe { libc::kill(*pid, libc::SIGKILL) == 0 },
        }
    }
}

/// Memory that comes back when the cgroup's programs end; not its page cache.
fn held_kib(cgroup: &Path) -> u64 {
    let anon = fs::read_to_string(cgroup.join("memory.stat")).ok().and_then(|s| field(&s, "anon ")).unwrap_or(0);
    let swap = fs::read_to_string(cgroup.join("memory.swap.current")).ok()
        .and_then(|s| s.trim().parse::<u64>().ok()).unwrap_or(0);
    (anon + swap) / 1024
}

/// Ending one of these ends Desktop Mode or Steam.
const DESKTOP: [&str; 5] = ["steam", "steamwebhelper", "kwin_wayland", "plasmashell", "Xwayland"];

/// Desktop Mode runs all its programs except games in one unit: Plasma's private bus
/// has no systemd that could give each a scope.
fn desktop_processes(manager: &Path, proc: &Path) -> Vec<Victim> {
    let pids = fs::read_to_string(manager.join("session.slice/steamac-nested-desktop.service/cgroup.procs"))
        .unwrap_or_default();
    pids.lines().filter_map(|pid| {
        let status = fs::read_to_string(proc.join(pid).join("status")).ok()?;
        let name = field_text(&status, "Name:")?;
        let kib = field(&status, "RssAnon:")? + field(&status, "VmSwap:")?;
        (!DESKTOP.contains(&name)).then(|| Victim { name: name.into(), kib, target: Target::Process(pid.parse().unwrap()) })
    }).collect()
}

/// The largest game, else the largest desktop program, if ending it frees at least `min_kib`.
fn victim(manager: &Path, proc: &Path, min_kib: u64) -> Option<Victim> {
    let largest = |v: Vec<Victim>| v.into_iter().filter(|v| v.kib >= min_kib).max_by_key(|v| v.kib);
    let games = freeze::game_scopes(manager).unwrap_or_default().into_iter()
        .filter(|(id, _)| !matches!(id, 0 | 769)) // Steam's own UI
        .map(|(id, scopes)| Victim {
            name: format!("game {id}"), kib: scopes.iter().map(|c| held_kib(c)).sum(), target: Target::Game(scopes),
        });
    largest(games.collect()).or_else(|| largest(desktop_processes(manager, proc)))
}

/// The user manager that runs gamescope.
fn session_manager() -> Option<PathBuf> {
    let below = |dir: PathBuf, prefix: &'static str| {
        fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path())
            .filter(move |p| p.file_name().is_some_and(|n| n.to_string_lossy().starts_with(prefix)))
    };
    below("/sys/fs/cgroup/user.slice".into(), "user-").flat_map(|user| below(user, "user@"))
        .find(|manager| manager.join("session.slice/gamescope-session.service").exists())
}

/// To the console, and with it launcher.log: what was ended has to be visible in a report.
fn report(line: &str) {
    let _ = fs::write("/dev/kmsg", format!("<3>steamac: {line}\n"));
}

pub fn run() -> io::Result<()> {
    // The guard must not wait for its own code to be read back.
    if unsafe { libc::mlockall(libc::MCL_CURRENT | libc::MCL_FUTURE) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut stall = Stall::default();
    let mut manager = None;
    loop {
        std::thread::sleep(Duration::from_secs(1));
        let total = manager.as_ref().and_then(|m: &PathBuf| {
            stalled_us(&fs::read_to_string(m.join("session.slice/memory.pressure")).ok()?)
        });
        let (Some(root), Some(total)) = (&manager, total) else {
            manager = session_manager();
            stall = Stall::default();
            continue;
        };
        if !stall.push(Instant::now(), total) {
            continue;
        }
        let meminfo = fs::read_to_string("/proc/meminfo")?;
        let get = |name| field(&meminfo, name).unwrap_or(0);
        let (swap, free) = (get("SwapTotal:"), get("SwapFree:"));
        // With swap left the kernel can still make room by itself.
        if free * 10 > swap {
            continue;
        }
        let state = format!("SteamOS stands still for lack of memory ({} MiB available, swap {} of {} MiB)",
            get("MemAvailable:") / 1024, (swap - free) / 1024, swap / 1024);
        match victim(root, Path::new("/proc"), get("MemTotal:") / VICTIM_DIV) {
            Some(v) => report(&format!("{state}: {} {}, it held {} MiB",
                if v.end() { "ended" } else { "could not end" }, v.name, v.kib / 1024)),
            None => report(&format!("{state}, and no game or desktop program holds enough to help")),
        }
        // Give the freed memory time to help before deciding again.
        stall = Stall::default();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Feeds one stall share (percent) per second after a quiet minute; the seconds at which the guard acts.
    fn acts(shares: &[u64]) -> Vec<usize> {
        let (start, mut total, mut stall) = (Instant::now(), 0, Stall::default());
        (0..60 + shares.len()).filter(|&s| {
            total += if s < 60 { 0 } else { shares[s - 60] * 10_000 };
            stall.push(start + Duration::from_secs(s as u64), total)
        }).map(|s| s - 59).collect()
    }

    #[test]
    fn acts_only_on_a_stall_that_lasts() {
        assert_eq!(acts(&[40; 14]), [13, 14]);
        assert!(acts(&[14; 60]).is_empty()); // a game short of memory, SteamOS still answers
        // Everything stops for 5 s while a game loads, twice.
        let burst = [[100; 5], [0; 5]].concat();
        assert!(acts(&[burst.clone(), burst].concat()).is_empty());
        // One long wait of the guard itself is judged by its real length.
        let (start, mut stall) = (Instant::now(), Stall::default());
        stall.push(start, 0);
        assert!(!stall.push(start + Duration::from_secs(60), 5_000_000));
        assert_eq!(stall.since, None);
    }

    #[test]
    fn reads_the_full_counter() {
        let psi = "some avg10=5.00 avg60=1.00 avg300=0.10 total=99\nfull avg10=1.00 avg60=0.20 avg300=0.00 total=42\n";
        assert_eq!(stalled_us(psi), Some(42));
        assert_eq!(stalled_us("some avg10=5.00 avg60=1.00 avg300=0.10 total=99\n"), None);
    }

    #[test]
    fn prefers_the_game_and_never_steam() {
        let root = std::env::temp_dir().join(format!("fx-guard-{}", std::process::id()));
        let write = |path: &str, text: String| {
            let path = root.join(path);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, text).unwrap();
        };
        let scope = |name: &str, anon_mib: u64, swap_mib: u64| {
            write(&format!("app.slice/{name}/memory.stat"), format!("anon {}\nfile 99999999999\n", anon_mib << 20));
            write(&format!("app.slice/{name}/memory.swap.current"), format!("{}\n", swap_mib << 20));
        };
        let process = |pid: u32, name: &str, anon_mib: u64, swap_mib: u64| write(&format!("proc/{pid}/status"),
            format!("Name:\t{name}\nRssAnon:\t  {} kB\nVmSwap:\t  {} kB\n", anon_mib << 10, swap_mib << 10));
        let choose = |min_mib: u64| victim(&root, &root.join("proc"), min_mib << 10).map(|v| (v.name, v.kib >> 10));
        scope("app-steam-app769-1.scope", 9000, 0);
        assert_eq!(choose(400), None); // gaming mode, no game
        write("session.slice/steamac-nested-desktop.service/cgroup.procs", "10\n11\n12\n13\n".into());
        process(10, "steam", 5000, 0);
        process(11, "firefox", 1000, 500);
        process(12, "kate", 450, 0); // 13 ended meanwhile
        assert_eq!(choose(400), Some(("firefox".into(), 1500)));
        scope("app-steam-app12210-3.scope", 200, 100);
        assert_eq!(choose(400), Some(("firefox".into(), 1500))); // the game is too small to help
        scope("app-steam-app12210-4.scope", 100, 300);
        assert_eq!(choose(400), Some(("game 12210".into(), 700)));
        assert_eq!(choose(10_000), None);
        fs::remove_dir_all(root).unwrap();
    }
}
