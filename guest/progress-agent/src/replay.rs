//! Steam starts its own fossilize_replay inside steam.service, not a game scope.
//! Charge its streaming reads to a separate memory cgroup before it brings a
//! multi-GiB archive into the guest page cache. Keep Steam's stop/restart semantics:
//! the worker and any children it forks stay under the same delegated unit.
//!
//! For a game that runs with Proton, Steam also replays the archive of its Linux version, whose
//! pipelines Proton never asks for, and holds the game's start back until it is done or skipped.
//! That is over a million pipelines for some games (BeamNG.drive), days of work here. Such a
//! replay is ended; Steam then goes on with the Proton archives and starts the game.
use std::ffi::CString;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::fd::FromRawFd;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

// Watch the executable, not every file opened by Steam. During installation or
// replacement wait for the missing path component in its nearest existing parent.
fn watch(exe: &Path) -> io::Result<File> {
    let fd = unsafe { libc::inotify_init1(libc::IN_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let events = unsafe { File::from_raw_fd(fd) };
    let mut path = exe;
    let mut missing: Option<&Path> = None;
    loop {
        let name = CString::new(path.as_os_str().as_bytes())?;
        let mask = if path == exe {
            libc::IN_OPEN | libc::IN_ATTRIB
        } else {
            libc::IN_CREATE | libc::IN_MOVED_TO
        } | libc::IN_MOVE_SELF | libc::IN_DELETE_SELF;
        if unsafe { libc::inotify_add_watch(fd, name.as_ptr(), mask) } >= 0 {
            // A component might have appeared between the failed watch and this one.
            if !missing.is_some_and(Path::exists) {
                return Ok(events);
            }
            path = exe;
            missing = None;
        } else {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::NotFound {
                return Err(err);
            }
            missing = Some(path);
            path = path.parent().ok_or(err)?;
        }
    }
}

/// The title whose Linux version's archive a master replayer was given:
/// ".../shadercache/<appid>/fozpipelinesv6/steam_pipeline_cache.foz", and that directory.
fn linux_archive(cmdline: &[u8]) -> Option<(u32, PathBuf)> {
    let args: Vec<&[u8]> = cmdline.split(|&b| b == 0).collect();
    let end = args.iter().position(|a| *a == b"--master-process")?;
    if end < 2 || args.contains(&b"--slave-process".as_slice())
        || args[end..].iter().any(|a| a.ends_with(b".foz")) {
        return None;
    }
    // Steam can put the local archive first. Require the Linux archive and
    // reject mixed jobs, including Proton subdirectories and unknown inputs.
    let mut root = None;
    let mut linux = false;
    for arg in &args[1..end] {
        let file = Path::new(std::str::from_utf8(arg).ok()?);
        let dir = file.parent()?;
        if !file.is_absolute() || !dir.ends_with("fozpipelinesv6")
            || !dir.parent()?.parent()?.ends_with("shadercache")
            || root.replace(dir).is_some_and(|prev| prev != dir) {
            return None;
        }
        match file.file_name()?.to_str()? {
            "steam_pipeline_cache.foz" => linux = true,
            "steamapp_pipeline_cache.foz" => (),
            _ => return None,
        }
    }
    let dir = root?;
    let appid = dir.parent()?.file_name()?.to_str()?.parse::<u32>().ok()?;
    (linux && appid != 0).then(|| (appid, dir.to_path_buf()))
}

/// Steam starts the title with Proton: it is mapped to a tool other than a Linux runtime, and the
/// archives recorded with Proton were downloaded ("steamapprun_pipeline_cache.<hash>/").
fn runs_with_proton(config: &str, appid: u32, dir: &Path) -> bool {
    let proton = crate::appname::compat_tool(config, appid)
        .is_some_and(|tool| !tool.is_empty() && !tool.to_ascii_lowercase().contains("linuxruntime"));
    proton && fs::read_dir(dir).is_ok_and(|entries| entries.flatten().any(|entry| {
        entry.file_name().to_string_lossy().starts_with("steamapprun_pipeline_cache.")
            && entry.path().join("steam_pipeline_cache.foz").exists()
    }))
}

fn useless(pid: &str) -> bool {
    let Some((appid, dir)) = fs::read(format!("/proc/{pid}/cmdline")).ok().and_then(|c| linux_archive(&c)) else {
        return false;
    };
    fs::read_to_string(crate::appname::steam_root().join("config/config.vdf"))
        .is_ok_and(|config| runs_with_proton(&config, appid, &dir))
}

fn move_replayers(unit: &Path, exe: &Path) -> io::Result<()> {
    for pid in fs::read_to_string(unit.join("client/cgroup.procs"))?.lines() {
        // Never select by comm (truncated to 15 bytes), command line or app id.
        if !fs::read_link(format!("/proc/{pid}/exe")).is_ok_and(|path| path == exe) {
            continue;
        }
        if useless(pid) {
            eprintln!("fx-progress: ending Steam's replay of a Linux version's shaders for a Proton game");
            if let Ok(pid) = pid.parse() {
                unsafe { libc::kill(pid, libc::SIGTERM) };
            }
            continue;
        }
        if let Err(e) = fs::write(unit.join("replay/cgroup.procs"), pid) {
            if e.raw_os_error() != Some(libc::ESRCH) {
                return Err(e);
            }
        }
    }
    Ok(())
}

pub fn run() -> io::Result<()> {
    let own = fs::read_to_string("/proc/self/cgroup")?;
    let relative = own.lines().find_map(|s| s.strip_prefix("0::/"))
        .ok_or_else(|| io::Error::other("no unified cgroup"))?;
    let unit = Path::new("/sys/fs/cgroup").join(relative).with_file_name("steam.service");
    fs::write(unit.join("cgroup.subtree_control"), "+memory")?;
    fs::create_dir_all(unit.join("replay"))?;
    // Like MemoryHigh=1G on our own replayer: reclaim, never an OOM limit.
    fs::write(unit.join("replay/memory.high"), (1_u64 << 30).to_string())?;
    let exe = crate::appname::steam_root().join("steamrtarm64/fossilize_replay");
    let mut events = watch(&exe)?;
    move_replayers(&unit, &exe)?;
    loop {
        // Directory notifications also carry a padded NAME_MAX filename.
        let mut buf = [0; 512];
        events.read(&mut buf)?;
        events = watch(&exe)?;
        // IN_OPEN precedes exec's switch of /proc/PID/exe. Give it a scheduling
        // turn, then cover delayed exec and workers forked during migration.
        for ms in [10, 100] {
            std::thread::sleep(Duration::from_millis(ms));
            move_replayers(&unit, &exe)?;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CONFIG: &str = r#""InstallConfigStore" { "Software" { "Valve" { "Steam" { "CompatToolMapping" {
        "284160" { "name" "proton-stable" "config" "" "priority" "250" }
        "570" { "name" "SteamLinuxRuntime_sniper" "config" "" "priority" "250" }
    } "284161" { "name" "not a mapping" } } } } }"#;

    fn cmdline(archive: &str, master: &str) -> Vec<u8> {
        ["fossilize_replay", archive, master, "--quiet-slave", ""].join("\0").into_bytes()
    }

    #[test]
    fn the_archive_of_a_linux_version_is_recognized() {
        let dir = "/home/steamos/.local/share/Steam/steamapps/shadercache/284160/fozpipelinesv6";
        let archive = format!("{dir}/steam_pipeline_cache.foz");
        assert_eq!(linux_archive(&cmdline(&archive, "--master-process")), Some((284160, PathBuf::from(dir))));
        assert_eq!(linux_archive(&cmdline(&archive, "--slave-process")), None);
        let own = format!("{dir}/steamapprun_pipeline_cache.eb3c3503f5dca012/steam_pipeline_cache.foz");
        assert_eq!(linux_archive(&cmdline(&own, "--master-process")), None);
        assert_eq!(linux_archive(b""), None);
        let local = format!("{dir}/steamapp_pipeline_cache.foz");
        for pair in [format!("{local}\0{archive}"), format!("{archive}\0{local}")] {
            assert_eq!(linux_archive(&cmdline(&pair, "--master-process")), Some((284160, PathBuf::from(dir))));
        }
        assert_eq!(linux_archive(&cmdline(&local, "--master-process")), None);
        for other in [own, archive.replace("284160", "570"), format!("{dir}/unknown.foz")] {
            assert_eq!(linux_archive(&cmdline(&format!("{archive}\0{other}"), "--master-process")), None);
        }
    }

    #[test]
    fn it_is_only_useless_to_a_game_that_runs_with_proton() {
        let dir = std::env::temp_dir().join(format!("fx-replay-{}", std::process::id()));
        let bucket = dir.join("steamapprun_pipeline_cache.eb3c3503f5dca012");
        fs::create_dir_all(&bucket).unwrap();
        assert!(!runs_with_proton(CONFIG, 284160, &dir)); // not downloaded
        fs::write(bucket.join("steam_pipeline_cache.foz"), "").unwrap();
        assert!(runs_with_proton(CONFIG, 284160, &dir));
        assert!(!runs_with_proton(CONFIG, 570, &dir)); // back to the Linux version
        assert!(!runs_with_proton(CONFIG, 730, &dir)); // never mapped
        assert!(!runs_with_proton(CONFIG, 284161, &dir));
        fs::remove_dir_all(&dir).unwrap();
    }
}
