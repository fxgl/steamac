//! Steam gave up while SteamOS starts: after five failed starts SteamOS's steam-health-check unpacks
//! the client again, but systemd has reached its start limit by then and leaves steam.service
//! failed, so nothing would ever leave "Starting Steam client".
//!   - No room in /home: unpacking failed too. The launcher offers a larger disk (`home-full`).
//!   - Otherwise the unpacked client is started once more.

use std::ffi::CString;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use crate::port::Port;

/// Unpacking the client takes about this much.
const NEEDED_MIB: u64 = 2048;
const PERIOD: Duration = Duration::from_secs(3);

pub struct SteamFailure {
    home: CString,
    next: Instant,
    reported: bool,
    retried: bool,
}

impl SteamFailure {
    pub fn new(home: &str) -> SteamFailure {
        SteamFailure { home: CString::new(home).unwrap_or_default(), next: Instant::now(), reported: false, retried: false }
    }

    pub fn pump(&mut self, now: Instant, port: &mut Port) {
        if self.reported || self.retried || now < self.next {
            return;
        }
        self.next = now + PERIOD;
        // Not between its restarts: the unit is "activating" then.
        if !systemctl(&["is-failed", "steam.service"]) {
            return;
        }
        let Some((free, total)) = space_mib(&self.home) else { return };
        if free < NEEDED_MIB {
            self.reported = true;
            port.send(&format!("home-full {free} {total}"));
        } else {
            self.retried = true;
            eprintln!("fx-progress: steam.service failed for good: starting the unpacked client once more");
            systemctl(&["reset-failed", "steam.service", "steamac-replay-memory.service"]);
            systemctl(&["--no-block", "start", "steam.service"]);
        }
    }
}

/// (available to the session user, size) in MiB.
fn space_mib(path: &CString) -> Option<(u64, u64)> {
    let mut fs: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(path.as_ptr(), &mut fs) } != 0 {
        return None;
    }
    let mib = |blocks: u64| blocks * fs.f_frsize as u64 >> 20;
    Some((mib(fs.f_bavail as u64), mib(fs.f_blocks as u64)))
}

fn systemctl(args: &[&str]) -> bool {
    Command::new("systemctl")
        .args(["--user", "--quiet"])
        .args(args)
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}
