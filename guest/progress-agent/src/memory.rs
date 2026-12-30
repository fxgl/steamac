//! Host memory pressure is independent of the reclaim service. The shader worker
//! reads a short lease in the per-boot runtime directory, using the same Linux
//! monotonic clock as Python's time.monotonic_ns().

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

const LEASE_NS: u64 = 35_000_000_000;

pub fn runtime_dir() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR").filter(|p| !p.is_empty()).map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(format!("/run/user/{}", unsafe { libc::getuid() })))
}

pub fn pressure(arg: &str) {
    if let Err(error) = set_pressure(&runtime_dir().join("steamac-memory-pressure"), arg) {
        eprintln!("fx-progress: memory-pressure {arg:?}: {error}");
    }
}

fn monotonic_ns() -> io::Result<u64> {
    let mut now = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut now) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(now.tv_sec as u64 * 1_000_000_000 + now.tv_nsec as u64)
}

fn set_pressure(path: &Path, arg: &str) -> io::Result<()> {
    match arg {
        "warning" | "critical" => {
            let deadline = monotonic_ns()? + LEASE_NS;
            // Publish atomically: a refresh must not expose an empty lease to the reader.
            let tmp = path.with_extension("tmp");
            fs::write(&tmp, deadline.to_string())?;
            fs::rename(tmp, path)
        }
        "normal" => match fs::remove_file(path) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        },
        _ => Err(io::Error::new(io::ErrorKind::InvalidInput, "expected warning, critical or normal")),
    }
}

pub fn stats() -> Option<String> {
    let session = crate::freeze::user_manager_cgroup()?.join("session.slice/memory.pressure");
    stats_line(&fs::read_to_string("/proc/meminfo").ok()?, &fs::read_to_string(session).ok()?)
}

fn stats_line(meminfo: &str, pressure: &str) -> Option<String> {
    let mut values = [None; 6];
    for line in meminfo.lines() {
        let Some((name, fields)) = line.split_once(':') else { continue };
        let i = match name {
            "MemFree" => 0,
            "MemAvailable" => 1,
            "Cached" => 2,
            "AnonPages" => 3,
            "SwapTotal" => 4,
            "SwapFree" => 5,
            _ => continue,
        };
        values[i] = fields.split_whitespace().next()?.parse::<u64>().ok().map(|kib| kib / 1024);
    }
    let [Some(free), Some(available), Some(cached), Some(anon), Some(swap_total), Some(swap_free)] = values else {
        return None;
    };
    let stall = pressure.lines().find_map(|l| l.strip_prefix("full avg10=")?.split('.').next()?.parse::<u8>().ok())?;
    Some(format!("memory-stats free={free} available={available} cached={cached} anon={anon} \
                  swap={} swap-total={swap_total} stall={stall}", swap_total.saturating_sub(swap_free)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stats_use_the_meminfo_fields_in_mib_and_the_full_stall() {
        let meminfo = "MemTotal: 15000000 kB\nMemFree: 2047 kB\nMemAvailable: 9216 kB\n\
                       SwapCached: 4096 kB\nCached: 5130 kB\nAnonPages: 6144 kB\n\
                       SwapTotal: 10240 kB\nSwapFree: 2048 kB\n";
        let psi = "some avg10=40.12 avg60=1.00 avg300=0.10 total=9\nfull avg10=29.87 avg60=0.20 avg300=0.00 total=4\n";
        assert_eq!(stats_line(meminfo, psi).as_deref(),
            Some("memory-stats free=1 available=9 cached=5 anon=6 swap=8 swap-total=10 stall=29"));
        assert_eq!(stats_line(meminfo, ""), None);
        assert_eq!(stats_line(&meminfo.replace("AnonPages:", "AnonHugePages:"), psi), None);
        assert_eq!(stats_line(&meminfo.replace("6144", "unknown"), psi), None);
    }

    #[test]
    fn pressure_refreshes_the_deadline_and_normal_removes_it() {
        let dir = std::env::temp_dir().join(format!("fx-memory-pressure-{}-{}", std::process::id(), monotonic_ns().unwrap()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("steamac-memory-pressure");
        for level in ["warning", "critical"] {
            fs::write(&path, "1").unwrap(); // Replace an expired lease.
            let before = monotonic_ns().unwrap() + LEASE_NS;
            set_pressure(&path, level).unwrap();
            let contents = fs::read_to_string(&path).unwrap();
            let deadline: u64 = contents.parse().unwrap();
            let after = monotonic_ns().unwrap() + LEASE_NS;
            assert!((before..=after).contains(&deadline));
            assert!(set_pressure(&path, "bogus").is_err());
            assert_eq!(fs::read_to_string(&path).unwrap(), contents);
        }
        set_pressure(&path, "normal").unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap_err().kind(), io::ErrorKind::NotFound);
        set_pressure(&path, "normal").unwrap();
        fs::remove_dir(dir).unwrap();
    }
}
