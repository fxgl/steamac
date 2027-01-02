//! FEX keeps the ARM code it makes of an x86 game (shadercache/<appid>/fex-emu/DiskCache): a data file
//! of records and an index of where each one is, both only ever appended to and without checksums. A game
//! that is killed or loses its VM while a record is written leaves it torn. The next runs append after it,
//! FEX reads the index only up to the tear, or runs what it finds behind it: the game compiles the same
//! code again in every run, or stops seconds after each start ("Unknown packed relocation type").
//!
//! Cut such a cache back to its last whole record. That needs FEX to be gone: after the game's exit, and
//! before Steam starts for whatever ended without one.
//!
//! Both files: a 16-byte magic, then records of a 40-byte key, a header (u32 payload size, 3 more) and
//! the payload. An index payload has the offset of the record's payload in the data file at byte 20.

use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

const MAGIC: &[u8; 16] = b"\x81FOSSILIZEDB\0\0\0\x06";
const KEY: usize = 40;
const HEAD: usize = KEY + 16;
const OFFSET_AT: usize = 20;
/// Far above any index record (some hundred bytes): a size behind a tear.
const MAX_INDEX_PAYLOAD: u32 = 1 << 20;

struct Extent {
    index: u64,
    data: u64,
    records: usize,
    torn: bool,
}

/// How much of the two files is whole; None if they are not of the known format.
fn whole(index: &File, data: &File, data_len: u64) -> io::Result<Option<Extent>> {
    let index_len = index.metadata()?.len();
    let mut reader = BufReader::with_capacity(1 << 20, index);
    reader.seek(SeekFrom::Start(0))?;
    let mut magic = [0; 16];
    for (file, len) in [(index, index_len), (data, data_len)] {
        if len < 16 { return Ok(None); }
        file.read_exact_at(&mut magic, 0)?;
        if &magic != MAGIC {
            return Ok(None);
        }
    }
    reader.seek(SeekFrom::Start(16))?;
    let mut extent = Extent { index: 16, data: 16, records: 0, torn: false };
    let mut head = [0; HEAD];
    let mut payload = Vec::new();
    let size_of = |head: &[u8; HEAD]| u32::from_le_bytes(head[KEY..KEY + 4].try_into().unwrap());
    while extent.index < index_len {
        extent.torn = true;
        if extent.index + HEAD as u64 > index_len {
            break;
        }
        reader.read_exact(&mut head)?;
        let size = size_of(&head);
        let end = extent.index + HEAD as u64 + u64::from(size);
        if size > MAX_INDEX_PAYLOAD || end > index_len {
            break;
        }
        payload.resize(size as usize, 0);
        reader.read_exact(&mut payload)?;
        // The first record describes FEX's settings, with the same key in both files.
        let at = if extent.records == 0 {
            16 + HEAD as u64
        } else {
            match payload.get(OFFSET_AT..OFFSET_AT + 8) {
                Some(bytes) => u64::from_le_bytes(bytes.try_into().unwrap()),
                None => break,
            }
        };
        let mut record = [0; HEAD];
        if at < 16 + HEAD as u64 || at > data_len { break; }
        // A failed read within the measured length is not evidence of a torn record.
        data.read_exact_at(&mut record, at - HEAD as u64)?;
        if record[..KEY] != head[..KEY] {
            break;
        }
        let data_end = at + u64::from(size_of(&record));
        if data_end > data_len {
            break;
        }
        extent = Extent { index: end, data: extent.data.max(data_end), records: extent.records + 1, torn: false };
    }
    // Not one record in place: another layout, not a tear.
    Ok((extent.records > 1 || !extent.torn).then_some(extent))
}

fn repair(index_path: &Path, data_path: &Path) -> io::Result<bool> {
    let open = |path| OpenOptions::new().read(true).write(true).open(path);
    let (index, data) = (open(index_path)?, open(data_path)?);
    repair_open(index_path, &index, &data, data.metadata()?.len())
}

fn repair_open(index_path: &Path, index: &File, data: &File, data_len: u64) -> io::Result<bool> {
    let Some(extent) = whole(index, data, data_len)?.filter(|extent| extent.torn) else { return Ok(false) };
    eprintln!("fx-progress: {}: torn after {} records, {} of {} bytes of the index left",
              index_path.display(), extent.records, extent.index, index.metadata()?.len());
    // Never an index that points past the data.
    index.set_len(extent.index)?;
    index.sync_all()?;
    data.set_len(extent.data)?;
    Ok(true)
}

/// Every cache below `dir` that changed after `since`; how many were cut.
fn repair_below(dir: &Path, since: Option<SystemTime>) -> usize {
    let mut repaired = 0;
    for entry in fs::read_dir(dir).into_iter().flatten().flatten() {
        let path = entry.path();
        let Ok(meta) = entry.metadata() else { continue };
        if meta.is_dir() {
            repaired += repair_below(&path, since);
            continue;
        }
        let name = entry.file_name();
        let Some(stem) = name.to_str().and_then(|name| name.strip_suffix("_idx.foz")) else { continue };
        if since.is_some_and(|since| meta.modified().is_ok_and(|changed| changed <= since)) {
            continue;
        }
        match repair(&path, &path.with_file_name(format!("{stem}.foz"))) {
            Ok(cut) => repaired += usize::from(cut),
            Err(e) => eprintln!("fx-progress: {}: {e}", path.display()),
        }
    }
    repaired
}

fn caches(steam_root: &PathBuf, appid: Option<u32>) -> Vec<PathBuf> {
    crate::appname::library_dirs(steam_root).into_iter().flat_map(|library| {
        let shaders = library.join("steamapps/shadercache");
        match appid {
            Some(appid) => vec![shaders.join(appid.to_string())],
            None => fs::read_dir(&shaders).into_iter().flatten().flatten().map(|entry| entry.path()).collect(),
        }
    }).map(|title| title.join("fex-emu/DiskCache")).collect()
}

/// The game is gone; off the caller's thread, a large cache takes a second.
pub fn after_exit(steam_root: &PathBuf, appid: u32) {
    let steam_root = steam_root.clone();
    std::thread::spawn(move || {
        for dir in caches(&steam_root, Some(appid)) {
            repair_below(&dir, None);
        }
    });
}

/// `fx-progress-agent fex-caches`, before Steam starts: what changed since the last time here.
pub fn before_steam() {
    let home = std::env::var("HOME").unwrap_or_else(|_| "/home/steamos".into());
    let marker = PathBuf::from(home).join(".local/share/steamac/fex-caches-checked");
    let since = fs::metadata(&marker).and_then(|meta| meta.modified()).ok();
    let now = SystemTime::now();
    for dir in caches(&crate::appname::steam_root(), None) {
        repair_below(&dir, since);
    }
    let touched = marker.parent().map_or(Ok(()), fs::create_dir_all)
        .and_then(|()| File::create(&marker)).and_then(|file| file.set_modified(now));
    if let Err(e) = touched {
        eprintln!("fx-progress: {}: {e}", marker.display());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(key: &str, payload: &[u8]) -> Vec<u8> {
        let mut out = key.as_bytes().to_vec();
        out.resize(KEY, 0);
        for n in [payload.len() as u32, 1, 0, payload.len() as u32] {
            out.extend(n.to_le_bytes());
        }
        out.extend(payload);
        out
    }

    struct Cache {
        dir: PathBuf,
        index: Vec<u8>,
        data: Vec<u8>,
    }

    impl Cache {
        fn new(name: &str) -> Cache {
            let dir = std::env::temp_dir().join(format!("fx-fexcache-{}-{name}", std::process::id()));
            fs::create_dir_all(dir.join("a/b")).unwrap();
            let mut cache = Cache { dir, index: MAGIC.to_vec(), data: MAGIC.to_vec() };
            cache.data.extend(record("settings", b"Multiblock"));
            cache.index.extend(record("settings", &[0; 28]));
            cache
        }

        fn add(&mut self, key: &str, code: &[u8]) {
            let mut entry = vec![7; 32];
            entry[OFFSET_AT..OFFSET_AT + 8].copy_from_slice(&((self.data.len() + HEAD) as u64).to_le_bytes());
            self.data.extend(record(key, code));
            self.index.extend(record(key, &entry));
        }

        fn write(&self) -> (PathBuf, PathBuf) {
            let index = self.dir.join("a/b/RWCacheDB_1_idx.foz");
            let data = self.dir.join("a/b/RWCacheDB_1.foz");
            fs::write(&index, &self.index).unwrap();
            fs::write(&data, &self.data).unwrap();
            (index, data)
        }

        /// Writes the files, repairs, and returns what is left of them.
        fn repaired(&self) -> (usize, Vec<u8>, Vec<u8>) {
            let (index, data) = self.write();
            let cut = repair_below(&self.dir, None);
            (cut, fs::read(index).unwrap(), fs::read(data).unwrap())
        }
    }

    impl Drop for Cache {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn a_whole_cache_stays() {
        let mut cache = Cache::new("whole");
        assert_eq!(cache.repaired(), (0, cache.index.clone(), cache.data.clone()));
        cache.add("aa", b"code");
        cache.data.extend(b"a torn record nothing points to");
        cache.add("bb", b"more code");
        assert_eq!(cache.repaired(), (0, cache.index.clone(), cache.data.clone()));
    }

    #[test]
    fn a_torn_cache_is_cut_back_to_its_last_whole_record() {
        for (n, tear) in [vec![0; 300], record("cc", &[7; 32]), b"cc".to_vec(), vec![0xff; 56]].into_iter().enumerate() {
            let mut cache = Cache::new(&format!("torn{n}"));
            cache.add("aa", b"code");
            cache.add("bb", b"more code");
            let good = (cache.index.clone(), cache.data.clone());
            cache.index.extend(&tear);
            cache.data.extend(b"half a rec");
            cache.add("dd", b"written after the tear");
            assert_eq!(cache.repaired(), (1, good.0, good.1), "{n}");
            assert_eq!(repair_below(&cache.dir, None), 0);
        }
    }

    #[test]
    fn a_failed_record_read_leaves_both_files_untouched() {
        let mut cache = Cache::new("read-error");
        cache.add("aa", b"code");
        let last_header = cache.data.len() as u64;
        cache.add("bb", b"more code");
        let (index_path, data_path) = cache.write();
        let open = |path| OpenOptions::new().read(true).write(true).open(path).unwrap();
        let (index, data) = (open(&index_path), open(&data_path));
        let len = data.metadata().unwrap().len();
        // The last header becomes unreadable after the length check.
        data.set_len(last_header + 1).unwrap();
        let before = fs::read(&data_path).unwrap();

        let result = repair_open(&index_path, &index, &data, len);
        assert_eq!(fs::read(index_path).unwrap(), cache.index);
        assert_eq!(fs::read(data_path).unwrap(), before);
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn an_index_never_points_past_the_data() {
        let mut cache = Cache::new("short");
        cache.add("aa", b"code");
        let good = (cache.index.clone(), cache.data.clone());
        cache.add("bb", b"more code");
        cache.data.truncate(cache.data.len() - 1);
        assert_eq!(cache.repaired(), (1, good.0, good.1));
    }

    #[test]
    fn another_format_is_left_alone() {
        let mut cache = Cache::new("format");
        cache.index.extend(record("aa", &[7; 32])); // no offset where it should be
        cache.data.extend(record("aa", b"code"));
        assert_eq!(cache.repaired().0, 0);
        cache.index[15] = 9;
        assert_eq!(cache.repaired().0, 0);
    }

    #[test]
    fn only_changed_caches_are_read_again() {
        let mut cache = Cache::new("since");
        cache.add("aa", b"code");
        cache.index.push(0);
        let (index, _) = cache.write();
        let changed = fs::metadata(&index).unwrap().modified().unwrap();
        assert_eq!(repair_below(&cache.dir, Some(changed)), 0);
        assert_eq!(repair_below(&cache.dir, Some(SystemTime::UNIX_EPOCH)), 1);
    }
}
