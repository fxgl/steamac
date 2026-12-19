//! The shader store's behaviour: values, namespaces, persistence, corruption, crashes, eviction,
//! accounting by game, concurrency (threads and a second store on the same directory, as two
//! launcher processes), and the C ABI.

use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

use rusqlite::{params, Connection};
use steamac_shader_store::store::INLINE_MAX;
use steamac_shader_store::{Error, Options, Store, Usage};

const GB: u64 = 1 << 30;

fn value(len: usize, seed: u8) -> Vec<u8> {
    (0..len).map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed)).collect()
}

fn open(dir: &Path, budget: u64) -> Store {
    Store::open(dir, budget).expect("open")
}

fn put_all(s: &Store, ns: &str, key: &[u8], value: &[u8]) {
    loop {
        match s.put(ns, key, value) {
            Ok(()) => return,
            Err(Error::Busy) => s.flush(),
            Err(e) => panic!("put: {e}"),
        }
    }
}

fn blob_files(dir: &Path) -> usize {
    fs::read_dir(dir.join("blobs")).map(|d| d.count()).unwrap_or(0)
}

fn index(dir: &Path) -> Connection {
    Connection::open(dir.join("index.sqlite")).unwrap()
}

#[test]
fn roundtrip_inline_and_file_values() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    let small = value(100, 1);
    let edge = value(INLINE_MAX, 2);
    let large = value(INLINE_MAX + 1, 3);
    let huge = value(16 << 20, 4);
    s.put("kk-msl", b"small", &small).unwrap();
    s.put("kk-msl", b"edge", &edge).unwrap();
    s.put("kk-msl", b"large", &large).unwrap();
    s.put("kk-msl", b"huge", &huge).unwrap();
    s.flush();
    assert_eq!(s.get("kk-msl", b"small").unwrap(), Some(small));
    assert_eq!(s.get("kk-msl", b"edge").unwrap(), Some(edge));
    assert_eq!(s.get("kk-msl", b"large").unwrap(), Some(large));
    assert_eq!(s.get("kk-msl", b"huge").unwrap(), Some(huge.clone()));
    assert_eq!(blob_files(dir.path()), 2, "only values over INLINE_MAX go to files");
    let st = s.stats();
    assert_eq!(st.entries, 4);
    assert_eq!(st.bytes, (100 + INLINE_MAX + INLINE_MAX + 1 + huge.len()) as u64);
    assert_eq!((st.hits, st.misses, st.puts), (4, 0, 4));
}

#[test]
fn misses_namespaces_and_empty_values() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    assert_eq!(s.get("kk-msl", b"nothing").unwrap(), None);
    s.put("kk-msl", b"k", b"kk").unwrap();
    s.put("dxmt", b"k", b"dxmt").unwrap();
    s.put("kk-msl", b"empty", b"").unwrap();
    s.flush();
    assert_eq!(s.get("kk-msl", b"k").unwrap().as_deref(), Some(&b"kk"[..]));
    assert_eq!(s.get("dxmt", b"k").unwrap().as_deref(), Some(&b"dxmt"[..]));
    assert_eq!(s.get("mvk-msl", b"k").unwrap(), None);
    assert_eq!(s.get("kk-msl", b"empty").unwrap().as_deref(), Some(&b""[..]));
    // keys are bytes, not strings
    s.put("kk-msl", &[0, 255, 0], b"binary").unwrap();
    s.flush();
    assert_eq!(s.get("kk-msl", &[0, 255, 0]).unwrap().as_deref(), Some(&b"binary"[..]));
    assert_eq!(s.get("kk-msl", &[0, 255]).unwrap(), None);
    assert_eq!(s.stats().misses, 3);
}

#[test]
fn invalid_arguments_are_refused() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    assert!(s.put("", b"k", b"v").is_err());
    assert!(s.put(&"n".repeat(65), b"k", b"v").is_err());
    assert!(s.put("ns", b"", b"v").is_err());
    assert!(s.put("ns", &vec![1; 4097], b"v").is_err());
    assert!(s.get("", b"k").is_err());
    assert!(s.get("ns", b"").is_err());
    assert!(s.put(&"n".repeat(64), &vec![1; 4096], b"v").is_ok());
    assert_eq!(s.stats().puts, 1);
}

#[test]
fn overwrite_replaces_value_and_its_file() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.put("ns", b"k", &value(INLINE_MAX + 10, 1)).unwrap();
    s.flush();
    assert_eq!(blob_files(dir.path()), 1);
    s.put("ns", b"k", b"small now").unwrap();
    s.flush();
    assert_eq!(blob_files(dir.path()), 0, "the old file goes with the old value");
    assert_eq!(s.get("ns", b"k").unwrap().as_deref(), Some(&b"small now"[..]));
    s.put("ns", b"k", &value(INLINE_MAX * 2, 2)).unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"k").unwrap(), Some(value(INLINE_MAX * 2, 2)));
    let st = s.stats();
    assert_eq!((st.entries, st.bytes), (1, (INLINE_MAX * 2) as u64));
    // the same key twice in one batch: the last one wins
    s.put("ns", b"twice", b"first").unwrap();
    s.put("ns", b"twice", b"second").unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"twice").unwrap().as_deref(), Some(&b"second"[..]));
}

#[test]
fn values_persist_across_reopen() {
    let dir = tempfile::tempdir().unwrap();
    {
        let s = open(dir.path(), GB);
        s.put("ns", b"a", b"inline").unwrap();
        s.put("ns", b"b", &value(INLINE_MAX + 5, 9)).unwrap();
        // no flush: close commits what is queued
    }
    let s = open(dir.path(), GB);
    assert_eq!(s.get("ns", b"a").unwrap().as_deref(), Some(&b"inline"[..]));
    assert_eq!(s.get("ns", b"b").unwrap(), Some(value(INLINE_MAX + 5, 9)));
    assert_eq!(s.stats().entries, 2);
    assert_eq!(s.stats().bytes, (6 + INLINE_MAX + 5) as u64);
}

#[test]
fn corrupt_file_is_a_miss_and_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.put("ns", b"k", &value(INLINE_MAX + 100, 7)).unwrap();
    s.flush();
    let file = fs::read_dir(dir.path().join("blobs")).unwrap().next().unwrap().unwrap().path();
    let mut bytes = fs::read(&file).unwrap();
    bytes[12345] ^= 0x40;
    fs::write(&file, &bytes).unwrap();
    assert_eq!(s.get("ns", b"k").unwrap(), None);
    s.flush();
    assert_eq!(s.stats().corrupt, 1);
    assert_eq!(s.stats().entries, 0);
    assert!(!file.exists());
    // a truncated file too
    s.put("ns", b"t", &value(INLINE_MAX + 100, 8)).unwrap();
    s.flush();
    let file = fs::read_dir(dir.path().join("blobs")).unwrap().next().unwrap().unwrap().path();
    fs::write(&file, b"short").unwrap();
    assert_eq!(s.get("ns", b"t").unwrap(), None);
    assert_eq!(s.stats().corrupt, 2);
}

#[test]
fn corrupt_inline_value_is_a_miss() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.put("ns", b"k", b"original value").unwrap();
    s.flush();
    index(dir.path()).execute("UPDATE entries SET value = ?1", params![&b"original valuf"[..]]).unwrap();
    assert_eq!(s.get("ns", b"k").unwrap(), None);
    s.flush();
    assert_eq!(s.stats().entries, 0);
}

#[test]
fn open_reconciles_files_and_rows() {
    let dir = tempfile::tempdir().unwrap();
    {
        let s = open(dir.path(), GB);
        s.put("ns", b"keep", &value(INLINE_MAX + 1, 1)).unwrap();
        s.put("ns", b"lost", &value(INLINE_MAX + 1, 2)).unwrap();
        s.flush();
    }
    let lost_id: i64 = index(dir.path())
        .query_row("SELECT id FROM entries WHERE key = ?1", params![&b"lost"[..]], |r| r.get(0))
        .unwrap();
    fs::remove_file(dir.path().join("blobs").join(lost_id.to_string())).unwrap();
    fs::write(dir.path().join("blobs/999999"), b"orphan").unwrap();
    fs::write(dir.path().join("blobs/not-a-number"), b"junk").unwrap();
    fs::write(dir.path().join("tmp/12.345"), b"half written").unwrap();

    // a young orphan may be another process's write that is about to commit: it stays
    let s = open(dir.path(), GB);
    assert!(dir.path().join("blobs/999999").exists());
    assert!(dir.path().join("tmp/12.345").exists());
    assert_eq!(s.get("ns", b"lost").unwrap(), None, "a row without its file is gone at once");
    assert_eq!(s.stats().entries, 1);
    drop(s);

    let s = Store::open_with(dir.path(), Options { budget: GB, orphan_age: Duration::ZERO }).unwrap();
    assert!(!dir.path().join("blobs/999999").exists());
    assert!(!dir.path().join("blobs/not-a-number").exists());
    assert!(!dir.path().join("tmp/12.345").exists());
    assert_eq!(s.get("ns", b"keep").unwrap(), Some(value(INLINE_MAX + 1, 1)));
}

#[test]
fn opening_during_a_write_keeps_the_shared_store() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    let blob = value(INLINE_MAX + 1, 1);
    s.put("ns", b"small", b"hot").unwrap();
    s.put("ns", b"large", &blob).unwrap();
    s.flush();

    let writer = index(dir.path());
    writer.execute_batch("BEGIN IMMEDIATE").unwrap();
    let second = open(dir.path(), GB);
    writer.execute_batch("ROLLBACK").unwrap();
    assert_eq!(second.get("ns", b"small").unwrap().as_deref(), Some(&b"hot"[..]));
    assert_eq!(second.get("ns", b"large").unwrap(), Some(blob));
}

#[test]
fn an_open_error_preserves_the_blobs() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("index.sqlite")).unwrap();
    fs::create_dir(dir.path().join("blobs")).unwrap();
    fs::write(dir.path().join("blobs/1"), b"keep").unwrap();
    assert!(Store::open(dir.path(), GB).is_err());
    assert_eq!(blob_files(dir.path()), 1);
}

#[test]
fn unreadable_or_other_version_database_is_recreated() {
    let dir = tempfile::tempdir().unwrap();
    {
        let s = open(dir.path(), GB);
        s.put("ns", b"k", &value(INLINE_MAX + 1, 1)).unwrap();
        s.flush();
    }
    index(dir.path()).pragma_update(None, "user_version", 99).unwrap();
    let s = open(dir.path(), GB);
    assert_eq!(s.stats().entries, 0);
    assert_eq!(blob_files(dir.path()), 0, "files of the old store go with it");
    s.put("ns", b"k", b"new").unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"k").unwrap().as_deref(), Some(&b"new"[..]));
    drop(s);

    for name in ["index.sqlite-wal", "index.sqlite-shm"] {
        let _ = fs::remove_file(dir.path().join(name));
    }
    fs::write(dir.path().join("index.sqlite"), vec![0x5a; 8192]).unwrap();
    let s = open(dir.path(), GB);
    assert_eq!(s.stats().entries, 0);
    s.put("ns", b"k", b"works").unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"k").unwrap().as_deref(), Some(&b"works"[..]));
}

#[test]
fn eviction_takes_least_recently_used_first() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), 1000);
    s.set_clock(1_000);
    s.put("ns", b"a", &value(300, 1)).unwrap();
    s.set_clock(2_000);
    s.put("ns", b"b", &value(300, 2)).unwrap();
    s.set_clock(3_000);
    s.put("ns", b"c", &value(300, 3)).unwrap();
    s.flush();
    assert_eq!(s.stats().evicted, 0, "900 of 1000 bytes");
    s.set_clock(4_000);
    assert!(s.get("ns", b"a").unwrap().is_some(), "a used again: now the most recent");
    s.flush();
    s.set_clock(5_000);
    s.put("ns", b"d", &value(300, 4)).unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"b").unwrap(), None, "b was used least recently");
    for k in [&b"a"[..], b"c", b"d"] {
        assert!(s.get("ns", k).unwrap().is_some());
    }
    let st = s.stats();
    assert_eq!((st.evicted, st.entries, st.bytes), (1, 3, 900));
}

#[test]
fn eviction_goes_down_to_ninety_percent_and_removes_files() {
    let dir = tempfile::tempdir().unwrap();
    let budget = 10 * (INLINE_MAX as u64 + 1);
    let s = open(dir.path(), budget);
    for i in 0..10u8 {
        s.set_clock(1_000 + i as u64);
        s.put("ns", &[i], &value(INLINE_MAX + 1, i)).unwrap();
    }
    s.flush();
    assert_eq!(s.stats().evicted, 0);
    s.set_clock(2_000);
    s.put("ns", &[10], &value(INLINE_MAX + 1, 10)).unwrap();
    s.flush();
    let st = s.stats();
    assert!(st.bytes <= budget * 9 / 10, "{} of {budget}", st.bytes);
    assert_eq!(st.evicted, 2, "11 over a budget of 10 down to 90%: the two oldest");
    assert_eq!(blob_files(dir.path()) as u64, st.entries);
    assert_eq!(s.get("ns", &[0]).unwrap(), None);
    assert_eq!(s.get("ns", &[1]).unwrap(), None);
    assert!(s.get("ns", &[2]).unwrap().is_some());
}

#[test]
fn lower_budget_evicts_and_a_value_over_the_budget_does_not_stay() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    for i in 0..20u8 {
        s.set_clock(1_000 + i as u64);
        s.put("ns", &[i], &value(1000, i)).unwrap();
    }
    s.flush();
    s.set_budget(5000);
    s.flush();
    let st = s.stats();
    assert!(st.bytes <= 4500, "{}", st.bytes);
    assert!(s.get("ns", &[19]).unwrap().is_some(), "the newest stays");
    assert_eq!(s.get("ns", &[0]).unwrap(), None);
    s.put("ns", b"giant", &value(6000, 1)).unwrap();
    s.flush();
    assert!(s.stats().bytes <= 5000);
    // budget 0: nothing stays
    s.set_budget(0);
    s.flush();
    assert_eq!(s.stats().entries, 0);
}

#[test]
fn last_use_survives_reopen() {
    let dir = tempfile::tempdir().unwrap();
    {
        let s = open(dir.path(), GB);
        s.set_clock(1_000);
        s.put("ns", b"old", &value(300, 1)).unwrap();
        s.put("ns", b"used", &value(300, 2)).unwrap();
        s.flush();
        s.set_clock(9_000);
        assert!(s.get("ns", b"used").unwrap().is_some());
        // closing writes pending last-use updates
    }
    let used: i64 = index(dir.path())
        .query_row("SELECT last_used FROM entries WHERE key = ?1", params![&b"used"[..]], |r| r.get(0))
        .unwrap();
    assert_eq!(used, 9_000);
    let s = open(dir.path(), 1000);
    s.put("ns", b"new", &value(500, 3)).unwrap();
    s.flush();
    assert_eq!(s.get("ns", b"old").unwrap(), None);
    assert!(s.get("ns", b"used").unwrap().is_some());
}

#[test]
fn last_use_never_moves_back() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.set_clock(5_000);
    s.put("ns", b"k", b"v").unwrap();
    s.flush();
    s.set_clock(1_000);
    s.get("ns", b"k").unwrap();
    s.flush();
    let t: i64 = index(dir.path()).query_row("SELECT last_used FROM entries", [], |r| r.get(0)).unwrap();
    assert_eq!(t, 5_000);
}

#[test]
fn clear_removes_everything() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    for i in 0..5u8 {
        s.put("ns", &[i], &value(INLINE_MAX + i as usize, i)).unwrap();
        s.put("ns", &[100 + i], b"small").unwrap();
    }
    s.flush();
    s.clear();
    let st = s.stats();
    assert_eq!((st.entries, st.bytes), (0, 0));
    assert_eq!(blob_files(dir.path()), 0);
    assert_eq!(s.get("ns", &[1]).unwrap(), None);
    s.put("ns", b"after", b"ok").unwrap();
    s.flush();
    assert!(s.get("ns", b"after").unwrap().is_some());
}

#[test]
fn usage_is_counted_by_the_game_that_used_it_last() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.set_app(0);
    s.put("kk-msl", b"steam", &value(100, 1)).unwrap();
    s.set_app(881100);
    s.put("kk-msl", b"noita", &value(200, 2)).unwrap();
    s.set_app(894020);
    s.put("kk-msl", b"dd", &value(400, 3)).unwrap();
    s.put("dxmt", b"dd", &value(50, 4)).unwrap();
    let u = |entries, bytes| Usage { entries, bytes };
    assert_eq!(s.usage_by_app().unwrap(), vec![(894020, u(2, 450)), (881100, u(1, 200)), (0, u(1, 100))], "largest first");
    assert_eq!(s.usage_by_namespace().unwrap(), vec![("kk-msl".to_string(), u(3, 700)), ("dxmt".to_string(), u(1, 50))]);
    // Death's Door reads Steam's entry: it is counted to Death's Door now
    s.get("kk-msl", b"steam").unwrap();
    assert_eq!(s.usage_by_app().unwrap(), vec![(894020, u(3, 550)), (881100, u(1, 200))]);
    // an empty store
    s.clear();
    assert_eq!(s.usage_by_app().unwrap(), vec![]);
    assert_eq!(s.usage_by_namespace().unwrap(), vec![]);
}

#[test]
fn clearing_one_game_keeps_the_others() {
    let dir = tempfile::tempdir().unwrap();
    let s = open(dir.path(), GB);
    s.set_app(0);
    s.put("kk-msl", b"steam", &value(INLINE_MAX + 1, 1)).unwrap();
    s.set_app(881100);
    s.put("kk-msl", b"noita", &value(INLINE_MAX + 2, 2)).unwrap();
    s.put("kk-msl", b"noita small", b"x").unwrap();
    s.set_app(894020);
    s.put("kk-msl", b"dd", &value(300, 3)).unwrap();
    s.flush();
    s.clear_app(881100);
    assert_eq!(s.get("kk-msl", b"noita").unwrap(), None);
    assert_eq!(s.get("kk-msl", b"noita small").unwrap(), None);
    assert!(s.get("kk-msl", b"steam").unwrap().is_some());
    assert!(s.get("kk-msl", b"dd").unwrap().is_some());
    assert_eq!(blob_files(dir.path()), 1, "the cleared game's file went with it");
    assert_eq!(s.stats().bytes, (INLINE_MAX + 1 + 300) as u64);
    s.clear_app(0);
    assert_eq!(s.stats().entries, 2, "Steam's entry was counted to Death's Door by the get above: nothing is app 0");
    s.clear_app(894020);
    assert_eq!(s.stats().entries, 0);
    assert_eq!(blob_files(dir.path()), 0);
    s.clear_app(12345);
    assert_eq!(s.stats().entries, 0);
}

#[test]
fn threads_read_and_write_at_once() {
    let dir = tempfile::tempdir().unwrap();
    let s = Arc::new(open(dir.path(), GB));
    let threads: Vec<_> = (0..16u8)
        .map(|t| {
            let s = s.clone();
            std::thread::spawn(move || {
                for i in 0..200u32 {
                    let key = [t, (i % 50) as u8];
                    let len = if i % 17 == 0 { INLINE_MAX + 3 } else { 64 + i as usize };
                    put_all(&s, "ns", &key, &value(len, t ^ i as u8));
                    if let Some(v) = s.get("ns", &key).unwrap() {
                        assert!(v.len() == INLINE_MAX + 3 || v.len() >= 64, "torn value of {} bytes", v.len());
                    }
                }
            })
        })
        .collect();
    for t in threads {
        t.join().unwrap();
    }
    s.flush();
    // every key holds the last value its thread wrote
    for t in 0..16u8 {
        for k in 0..50u32 {
            let i = 150 + k;
            let len = if i % 17 == 0 { INLINE_MAX + 3 } else { 64 + i as usize };
            assert_eq!(s.get("ns", &[t, k as u8]).unwrap(), Some(value(len, t ^ i as u8)), "thread {t} key {k}");
        }
    }
    assert_eq!(s.stats().entries, 16 * 50);
    assert_eq!(s.stats().corrupt, 0);
}

#[test]
fn two_stores_on_one_directory() {
    // Two launcher processes (two VMs) share the user's store
    let dir = tempfile::tempdir().unwrap();
    let a = open(dir.path(), GB);
    let b = open(dir.path(), GB);
    a.put("ns", b"from a", &value(INLINE_MAX + 1, 1)).unwrap();
    b.put("ns", b"from b", b"small").unwrap();
    a.flush();
    b.flush();
    assert_eq!(b.get("ns", b"from a").unwrap(), Some(value(INLINE_MAX + 1, 1)));
    assert_eq!(a.get("ns", b"from b").unwrap().as_deref(), Some(&b"small"[..]));
    // a third one opening while both run removes nothing of theirs
    let c = open(dir.path(), GB);
    assert_eq!(c.get("ns", b"from a").unwrap(), Some(value(INLINE_MAX + 1, 1)));
    // eviction in one counts what the other wrote
    b.set_budget(1000);
    b.flush();
    assert_eq!(a.get("ns", b"from a").unwrap(), None);
}

#[test]
#[ignore = "run by killed_mid_write_recovers as its child"]
fn child_writer() {
    let Ok(dir) = std::env::var("SHADER_STORE_CHILD_DIR") else { return };
    let s = open(Path::new(&dir), GB);
    let mut i: u32 = 0;
    loop {
        let len = if i.is_multiple_of(3) { INLINE_MAX + (i as usize % 4096) } else { 100 + i as usize % 5000 };
        s.put("ns", &i.to_le_bytes(), &value(len, i as u8)).unwrap();
        if i % 64 == 63 {
            s.flush();
            println!("committed {}", i + 1);
        }
        i += 1;
    }
}

#[test]
fn killed_mid_write_recovers() {
    let dir = tempfile::tempdir().unwrap();
    for round in 0..3 {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", "child_writer", "--nocapture", "--test-threads=1"])
            .env("SHADER_STORE_CHILD_DIR", dir.path())
            .stdout(Stdio::null())
            .spawn()
            .unwrap();
        // let it write for a while, killed at a different point each round
        std::thread::sleep(Duration::from_millis(700 + round * 230));
        child.kill().unwrap();
        child.wait().unwrap();

        let s = Store::open_with(dir.path(), Options { budget: GB, orphan_age: Duration::ZERO }).unwrap();
        // The child can die between commit and eviction. Let the reopened store finish evicting before listing keys.
        s.flush();
        let keys: Vec<Vec<u8>> = {
            let conn = index(dir.path());
            let mut stmt = conn.prepare("SELECT key FROM entries").unwrap();
            let rows = stmt.query_map([], |r| r.get(0)).unwrap();
            rows.map(|r| r.unwrap()).collect()
        };
        assert!(keys.len() >= 64, "round {round}: the child committed {} entries", keys.len());
        for key in &keys {
            let i = u32::from_le_bytes(key[..4].try_into().unwrap());
            let len = if i % 3 == 0 { INLINE_MAX + (i as usize % 4096) } else { 100 + i as usize % 5000 };
            assert_eq!(s.get("ns", key).unwrap(), Some(value(len, i as u8)), "round {round}: entry {i}");
        }
        let files_in_db: i64 =
            index(dir.path()).query_row("SELECT COUNT(*) FROM entries WHERE in_file = 1", [], |r| r.get(0)).unwrap();
        assert_eq!(blob_files(dir.path()) as i64, files_in_db, "round {round}: orphan files left");
        assert_eq!(fs::read_dir(dir.path().join("tmp")).unwrap().count(), 0);
        assert_eq!(s.stats().corrupt, 0);
    }
}

#[test]
fn reads_do_not_wait_for_a_busy_writer() {
    let dir = tempfile::tempdir().unwrap();
    let s = Arc::new(open(dir.path(), GB));
    s.put("ns", b"hot", b"value").unwrap();
    s.flush();
    // a large backlog of writes
    for i in 0..300u32 {
        put_all(&s, "ns", &i.to_le_bytes(), &value(INLINE_MAX + 1, i as u8));
    }
    let start = Instant::now();
    for _ in 0..100 {
        assert!(s.get("ns", b"hot").unwrap().is_some());
    }
    assert!(start.elapsed() < Duration::from_secs(2), "100 reads took {:?}", start.elapsed());
    s.flush();
}

mod ffi {
    use std::ffi::{c_char, CString};
    use std::ptr;

    use steamac_shader_store::ffi::{AppUsage, NamespaceUsage};
    use steamac_shader_store::Stats;

    extern "C" {
        fn steamac_store_open(dir: *const c_char, budget: u64) -> i32;
        fn steamac_store_close();
        fn steamac_store_available() -> i32;
        fn steamac_store_set_app(app: u32);
        fn steamac_store_get(ns: *const c_char, key: *const u8, key_len: usize, value: *mut *mut u8, value_len: *mut usize) -> i32;
        fn steamac_store_free(value: *mut u8, len: usize);
        fn steamac_store_put(ns: *const c_char, key: *const u8, key_len: usize, value: *const u8, value_len: usize) -> i32;
        fn steamac_store_flush();
        fn steamac_store_clear() -> i32;
        fn steamac_store_stats(out: *mut Stats) -> i32;
        fn steamac_store_usage_by_app(out: *mut AppUsage, cap: usize) -> i64;
        fn steamac_store_usage_by_namespace(out: *mut NamespaceUsage, cap: usize) -> i64;
        fn steamac_store_clear_app(app: u32) -> i32;
    }

    unsafe fn get(ns: &CString, key: &[u8]) -> (i32, Option<Vec<u8>>) {
        let mut v = ptr::null_mut();
        let mut len = 0;
        let r = unsafe { steamac_store_get(ns.as_ptr(), key.as_ptr(), key.len(), &mut v, &mut len) };
        if r != 1 {
            assert!(v.is_null());
            return (r, None);
        }
        let out = unsafe { std::slice::from_raw_parts(v, len) }.to_vec();
        unsafe { steamac_store_free(v, len) };
        (r, Some(out))
    }

    /// One test: the C ABI works on one process-wide store
    #[test]
    fn c_abi() {
        let ns = CString::new("kk-msl").unwrap();
        unsafe {
            // no store: misses, puts dropped, stats fail
            assert_eq!(steamac_store_available(), 0);
            assert_eq!(get(&ns, b"k"), (0, None));
            assert_eq!(steamac_store_put(ns.as_ptr(), b"k".as_ptr(), 1, b"v".as_ptr(), 1), 0);
            let mut st = Stats::default();
            assert_eq!(steamac_store_stats(&mut st), -1);
            assert_eq!(steamac_store_clear(), -1);
            assert_eq!(steamac_store_clear_app(0), -1);
            steamac_store_flush();
            steamac_store_set_app(1);

            let dir = tempfile::tempdir().unwrap();
            let path = CString::new(dir.path().to_str().unwrap()).unwrap();
            assert_eq!(steamac_store_open(path.as_ptr(), 1 << 30), 0);
            assert_eq!(steamac_store_available(), 1);
            assert_eq!(steamac_store_put(ns.as_ptr(), b"k".as_ptr(), 1, b"value".as_ptr(), 5), 0);
            let big = vec![7u8; 300 * 1024];
            assert_eq!(steamac_store_put(ns.as_ptr(), b"big".as_ptr(), 3, big.as_ptr(), big.len()), 0);
            steamac_store_flush();
            assert_eq!(get(&ns, b"k"), (1, Some(b"value".to_vec())));
            assert_eq!(get(&ns, b"big"), (1, Some(big)));
            assert_eq!(get(&ns, b"nope"), (0, None));
            // invalid arguments
            assert_eq!(steamac_store_get(ptr::null(), b"k".as_ptr(), 1, &mut ptr::null_mut(), &mut 0), -1);
            assert_eq!(steamac_store_get(ns.as_ptr(), b"k".as_ptr(), 1, ptr::null_mut(), ptr::null_mut()), -1);
            assert_eq!(steamac_store_put(ns.as_ptr(), ptr::null(), 0, b"v".as_ptr(), 1), -1);
            assert_eq!(steamac_store_put(ns.as_ptr(), b"k".as_ptr(), 1, ptr::null(), 4), -1);
            let bad = CString::new(vec![b'n'; 65]).unwrap();
            assert_eq!(steamac_store_put(bad.as_ptr(), b"k".as_ptr(), 1, b"v".as_ptr(), 1), -1);
            steamac_store_free(ptr::null_mut(), 0);
            let mut st = Stats::default();
            assert_eq!(steamac_store_stats(&mut st), 0);
            assert_eq!((st.entries, st.hits, st.misses, st.budget), (2, 2, 1, 1 << 30));
            // usage: the set_app before the store opened did nothing, so everything is app 0
            let mut apps = [AppUsage::default(); 2];
            assert_eq!(steamac_store_usage_by_app(apps.as_mut_ptr(), 2), 1);
            assert_eq!(apps[0], AppUsage { app: 0, entries: 2, bytes: 5 + 300 * 1024 });
            assert_eq!(steamac_store_usage_by_app(ptr::null_mut(), 0), 1, "the count without a buffer");
            let mut names = [NamespaceUsage { ns: [0; 65], entries: 0, bytes: 0 }; 1];
            assert_eq!(steamac_store_usage_by_namespace(names.as_mut_ptr(), 1), 1);
            assert_eq!(std::ffi::CStr::from_ptr(names[0].ns.as_ptr()).to_str().unwrap(), "kk-msl");
            assert_eq!((names[0].entries, names[0].bytes), (2, 5 + 300 * 1024));

            // reopening replaces the store; the data stays
            assert_eq!(steamac_store_open(path.as_ptr(), 1 << 30), 0);
            assert_eq!(get(&ns, b"k"), (1, Some(b"value".to_vec())));
            // Abort the transaction without waiting for the SQLite lock timeout.
            let db = super::index(dir.path());
            db.execute_batch(
                "CREATE TRIGGER fail_clear BEFORE DELETE ON entries BEGIN SELECT RAISE(ABORT, 'blocked'); END;",
            )
            .unwrap();
            assert_eq!(steamac_store_clear(), -1);
            assert_eq!(steamac_store_clear_app(0), -1);
            assert_eq!(get(&ns, b"k"), (1, Some(b"value".to_vec())));
            db.execute_batch("DROP TRIGGER fail_clear").unwrap();
            assert_eq!(steamac_store_clear(), 0);
            assert_eq!(get(&ns, b"k"), (0, None));
            steamac_store_set_app(42);
            assert_eq!(steamac_store_put(ns.as_ptr(), b"g".as_ptr(), 1, b"game".as_ptr(), 4), 0);
            steamac_store_set_app(0);
            assert_eq!(steamac_store_put(ns.as_ptr(), b"s".as_ptr(), 1, b"steam".as_ptr(), 5), 0);
            assert_eq!(steamac_store_clear_app(42), 0);
            assert_eq!(get(&ns, b"g"), (0, None));
            assert_eq!(get(&ns, b"s"), (1, Some(b"steam".to_vec())));

            steamac_store_close();
            assert_eq!(steamac_store_available(), 0);
            steamac_store_close();
            // a directory that cannot be created
            let bad_dir = CString::new("/dev/null/store").unwrap();
            assert_eq!(steamac_store_open(bad_dir.as_ptr(), 1), -1);
            assert_eq!(steamac_store_available(), 0);
        }
    }
}
