//! Steam starts its own fossilize_replay inside steam.service, not a game scope.
//! Charge its streaming reads to a separate memory cgroup before it brings a
//! multi-GiB archive into the guest page cache. Keep Steam's stop/restart semantics:
//! the worker and any children it forks stay under the same delegated unit.
use std::ffi::CString;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::fd::FromRawFd;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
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

fn move_replayers(unit: &Path, exe: &Path) -> io::Result<()> {
    for pid in fs::read_to_string(unit.join("client/cgroup.procs"))?.lines() {
        // Never select by comm (truncated to 15 bytes), command line or app id.
        if !fs::read_link(format!("/proc/{pid}/exe")).is_ok_and(|path| path == exe) {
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
