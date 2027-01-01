//! How far shaders are compiled, for the launcher's "Compiling shaders" card. The Mac's driver only
//! sees the pipelines it was given so far; the replayers know how many there are:
//!
//! - steam-shader-precache writes `<appid> <done> <total>` to the runtime directory while it runs;
//! - Steam's own replayer logs `Still replaying <appid> (<n>%, <done>/<total>).` every 10 s.
//!
//! Ours wins: Steam's goes on beside it at the lowest priority.
//!
//! The other way go two requests of Settings > Shaders, which steam-shader-precache finds as files in
//! its state directory (they survive a restart): `shaders-ahead 1|0` turns it on or off, and
//! `shaders-cleared <appid>` says that the Mac deleted a game's shaders (0: any game's).

use std::path::{Path, PathBuf};
use std::{fs, io};
use std::time::{Duration, Instant};

use crate::{appname, port::Port, steamlog};

/// Steam does not always log the end of a replay.
const STEAM_STALE: Duration = Duration::from_secs(25);

type Progress = (u32, u64, u64);

pub struct Shaders {
    ours: PathBuf,
    log: steamlog::Tailer,
    steam: Option<(Progress, Instant)>,
    sent: Option<Progress>,
    /// The title in `sent`: its name is read once.
    name: (u32, String),
}

impl Shaders {
    pub fn new(boot_time: i64) -> Shaders {
        let log = appname::steam_root().join("logs/shader_log.txt");
        Shaders {
            ours: crate::memory::runtime_dir().join("steamac-shader-precache"),
            log: steamlog::Tailer::new(log.to_string_lossy().into_owned(), boot_time),
            steam: None,
            sent: None,
            name: (0, String::new()),
        }
    }

    /// Once a second, with the heartbeat: `shaders <appid> <done> <total> [<name>]` on change, bare
    /// `shaders` when nothing is replayed any more.
    pub fn pump(&mut self, now: Instant, port: &mut Port) {
        for line in self.log.poll() {
            if let Some(progress) = steam_progress(&line.text) {
                self.steam = Some((progress, now));
            } else if line.text.starts_with("Destroyed compile job") {
                self.steam = None;
            }
        }
        if self.steam.is_some_and(|(_, at)| now.duration_since(at) > STEAM_STALE) {
            self.steam = None;
        }
        let ours = std::fs::read_to_string(&self.ours).ok().and_then(|s| parse(s.split_whitespace()));
        let progress = ours.or(self.steam.map(|(progress, _)| progress));
        if progress != self.sent && !port.has_pending() {
            match progress {
                Some((appid, done, total)) => {
                    if self.name.0 != appid {
                        let name = appname::lookup(&appname::steam_root(), appid);
                        self.name = (appid, name.unwrap_or_default());
                    }
                    port.send_quiet(format!("shaders {appid} {done} {total} {}", self.name.1).trim_end());
                }
                None => port.send_quiet("shaders"),
            }
            self.sent = progress;
        }
    }
}

pub fn request(cmd: &str, arg: &str) {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/home/steamos".into());
    if let Err(error) = leave(&Path::new(&home).join(".local/share/steamac"), cmd, arg) {
        eprintln!("fx-progress: {cmd} {arg:?}: {error}");
    }
}

fn leave(state: &Path, cmd: &str, arg: &str) -> io::Result<()> {
    let bad = || io::Error::new(io::ErrorKind::InvalidInput, "bad argument");
    let mark = |name: String| fs::create_dir_all(state).and_then(|()| fs::write(state.join(name), ""));
    match (cmd, arg) {
        ("shaders-cleared", _) => mark(format!("shader-precache-cleared.{}", arg.parse::<u32>().map_err(|_| bad())?)),
        ("shaders-ahead", "0") => mark("shader-precache-off".into()),
        ("shaders-ahead", "1") => match fs::remove_file(state.join("shader-precache-off")) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
            result => result,
        },
        _ => Err(bad()),
    }
}

fn parse<'a>(mut fields: impl Iterator<Item = &'a str>) -> Option<Progress> {
    let progress = (fields.next()?.parse().ok()?, fields.next()?.parse().ok()?, fields.next()?.parse().ok()?);
    (progress.1 <= progress.2 && progress.2 > 0).then_some(progress)
}

/// "Still replaying 284160 (1%, 25398/1425771)."
fn steam_progress(text: &str) -> Option<Progress> {
    let (appid, rest) = text.strip_prefix("Still replaying ")?.split_once(" (")?;
    let (done, total) = rest.split_once("%, ")?.1.strip_suffix(").")?.split_once('/')?;
    parse([appid, done, total].into_iter())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn steam_logs_its_progress() {
        assert_eq!(steam_progress("Still replaying 284160 (1%, 25398/1425771)."), Some((284160, 25398, 1425771)));
        assert_eq!(steam_progress("Still replaying 730 (0%, 0/0)."), None);
        assert_eq!(steam_progress("Starting processing job for app 284160!"), None);
    }

    #[test]
    fn requests_are_left_as_files() {
        let state = std::env::temp_dir().join(format!("fx-shaders-{}", std::process::id())).join("steamac");
        let names = || {
            let mut names: Vec<_> = fs::read_dir(&state).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
            names.sort();
            names
        };
        leave(&state, "shaders-ahead", "1").unwrap(); // nothing to remove, not even the directory
        leave(&state, "shaders-ahead", "0").unwrap();
        leave(&state, "shaders-ahead", "0").unwrap();
        leave(&state, "shaders-cleared", "2005010").unwrap();
        leave(&state, "shaders-cleared", "0").unwrap();
        for bad in ["", "-1", "../x", "1 2"] {
            assert!(leave(&state, "shaders-cleared", bad).is_err(), "{bad}");
            assert!(leave(&state, "shaders-ahead", bad).is_err(), "{bad}");
        }
        assert_eq!(names(), ["shader-precache-cleared.0", "shader-precache-cleared.2005010", "shader-precache-off"]);
        leave(&state, "shaders-ahead", "1").unwrap();
        assert_eq!(names(), ["shader-precache-cleared.0", "shader-precache-cleared.2005010"]);
        fs::remove_dir_all(state.parent().unwrap()).unwrap();
    }

    #[test]
    fn our_progress_is_three_numbers() {
        assert_eq!(parse("2005010 1024 13005".split_whitespace()), Some((2005010, 1024, 13005)));
        for bad in ["", "2005010 1024", "2005010 x 13005", "2005010 14000 13005"] {
            assert_eq!(parse(bad.split_whitespace()), None, "{bad}");
        }
    }
}
