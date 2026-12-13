//! The store itself: an SQLite index (WAL) of (namespace, key) -> value, small values inline and
//! large ones in `blobs/<id>`, each with its CRC-32. Reads come from a small pool of connections on
//! the calling thread; writes, last-use updates and eviction go to one writer thread in batched
//! transactions, so an engine's compile thread never waits for the disk.
//!
//! Crash safety: a large value is written to `tmp/` and renamed into `blobs/` before the
//! transaction that adds its row commits; at open, files without a row and rows without a file
//! are removed (files only once ORPHAN_AGE old: another process sharing the store may be between
//! its rename and its commit). A value whose CRC does not match is a miss and its entry is
//! deleted. Only a corrupt database or an incompatible schema warrants discarding the cache.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, ErrorCode, OpenFlags, OptionalExtension, TransactionBehavior};

/// Values up to this size live in the database row, larger ones in `blobs/<id>`
pub const INLINE_MAX: usize = 256 * 1024;
pub const KEY_MAX: usize = 4096;
pub const NAMESPACE_MAX: usize = 64;
pub const VALUE_MAX: usize = 512 * 1024 * 1024;
const SCHEMA_VERSION: i32 = 1;
const READERS: usize = 4;
/// Eviction takes the store down to this share of the budget, so it does not run on every put
const EVICT_TARGET_PERCENT: u64 = 90;
/// Last-use updates and queued writes are committed at least this often
const FLUSH_INTERVAL: Duration = Duration::from_millis(1000);
const BATCH_MAX: usize = 512;
// Limit the normal backlog independently of the on-disk budget. A larger put may use the
// otherwise empty backlog, preserving the full VALUE_MAX range.
const PUT_LIMITS: PutLimits = PutLimits { bytes: 64 * 1024 * 1024, ops: BATCH_MAX };
/// Files no entry refers to are removed at open once this old (a younger one may be another
/// process's write that is about to commit)
pub const ORPHAN_AGE: Duration = Duration::from_secs(600);

#[derive(Clone, Copy, Debug)]
pub struct Options {
    pub budget: u64,
    pub orphan_age: Duration,
}

impl Options {
    pub fn new(budget: u64) -> Options {
        Options { budget, orphan_age: ORPHAN_AGE }
    }
}

#[derive(Debug)]
pub enum Error {
    Sql(rusqlite::Error),
    Io(io::Error),
    Invalid(&'static str),
    Busy,
    Closed,
}

impl From<rusqlite::Error> for Error {
    fn from(e: rusqlite::Error) -> Self {
        Error::Sql(e)
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Sql(e) => write!(f, "sqlite: {e}"),
            Error::Io(e) => write!(f, "io: {e}"),
            Error::Invalid(what) => write!(f, "invalid {what}"),
            Error::Busy => write!(f, "shader write backlog full"),
            Error::Closed => write!(f, "store closed"),
        }
    }
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Entries and their bytes of one game or namespace (Store::usage_by_app / usage_by_namespace)
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Usage {
    pub entries: u64,
    pub bytes: u64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(C)]
pub struct Stats {
    pub entries: u64,
    pub bytes: u64,
    pub budget: u64,
    pub hits: u64,
    pub misses: u64,
    pub puts: u64,
    pub evicted: u64,
    pub corrupt: u64,
}

#[derive(Default)]
struct Counters {
    hits: AtomicU64,
    misses: AtomicU64,
    puts: AtomicU64,
    evicted: AtomicU64,
    corrupt: AtomicU64,
}

/// Milliseconds since the epoch; a clock before 1970 counts as 0
pub fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

enum Op {
    Put {
        ns: String,
        key: Vec<u8>,
        value: Vec<u8>,
        at: i64,
        app: u32,
        // Fields drop in order: release admission only after freeing the payload.
        _permit: PutPermit,
    },
    Delete { id: i64 },
    Clear,
    ClearApp(u32),
    Evict,
    Flush(Sender<()>),
}

struct PutLimits {
    bytes: usize,
    ops: usize,
}

struct WriteQueue {
    limits: PutLimits,
    state: Mutex<QueueState>,
}

struct QueueState {
    tx: Option<Sender<Op>>,
    put_bytes: usize,
    puts: usize,
}

impl WriteQueue {
    fn reserve(self: &Arc<Self>, bytes: usize) -> Result<PutPermit> {
        let mut state = self.state.lock().unwrap();
        if state.tx.is_none() {
            return Err(Error::Closed);
        }
        if state.puts == self.limits.ops || (state.puts != 0 && state.put_bytes + bytes > self.limits.bytes) {
            return Err(Error::Busy);
        }
        state.put_bytes += bytes;
        state.puts += 1;
        Ok(PutPermit { queue: self.clone(), bytes })
    }

    fn send(&self, op: Op) -> bool {
        let mut state = self.state.lock().unwrap();
        let result = match &state.tx {
            Some(tx) => tx.send(op),
            None => Err(mpsc::SendError(op)),
        };
        // Once disconnection is observed, future puts can fail before copying.
        let disconnected = if result.is_err() { state.tx.take() } else { None };
        // A rejected put releases its permit, which takes this same lock.
        drop(state);
        drop(disconnected);
        result.is_ok()
    }

    fn close(&self) {
        let tx = self.state.lock().unwrap().tx.take();
        drop(tx);
    }
}

/// Accounts for a put from before the copy until its payload leaves the writer or is rejected.
struct PutPermit {
    queue: Arc<WriteQueue>,
    bytes: usize,
}

impl Drop for PutPermit {
    fn drop(&mut self) {
        let mut state = self.queue.state.lock().unwrap();
        state.put_bytes -= self.bytes;
        state.puts -= 1;
    }
}

struct Touch {
    at: i64,
    app: u32,
}

struct Shared {
    dir: PathBuf,
    readers: Mutex<Vec<Connection>>,
    touches: Mutex<HashMap<i64, Touch>>,
    budget: AtomicU64,
    app: AtomicU32,
    bytes: AtomicU64,
    entries: AtomicU64,
    counters: Counters,
    /// For tests: the clock the store uses (0: the real one)
    clock: AtomicU64,
}

impl Shared {
    fn now(&self) -> i64 {
        match self.clock.load(Ordering::Relaxed) {
            0 => now_ms(),
            t => t as i64,
        }
    }

    fn blob_path(&self, id: i64) -> PathBuf {
        self.dir.join("blobs").join(id.to_string())
    }
}

pub struct Store {
    shared: Arc<Shared>,
    queue: Arc<WriteQueue>,
    writer: Mutex<Option<JoinHandle<()>>>,
}

fn open_connection(path: &Path) -> rusqlite::Result<Connection> {
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_secs(10))?;
    conn.pragma_update(None, "journal_mode", "WAL")?;
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    Ok(conn)
}

/// None means the existing index uses an incompatible schema.
fn open_schema(db: &Path) -> rusqlite::Result<Option<Connection>> {
    let mut conn = open_connection(db)?;
    // Read and initialize the table and version together. Reopening a current store needs no write lock.
    let tx = conn.transaction()?;
    let has_table: bool = tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'entries')",
        [],
        |r| r.get(0),
    )?;
    if has_table {
        let version: i32 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
        if version != SCHEMA_VERSION {
            return Ok(None);
        }
    }
    tx.execute_batch(
        "CREATE TABLE IF NOT EXISTS entries (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             ns TEXT NOT NULL,
             key BLOB NOT NULL,
             size INTEGER NOT NULL,
             crc INTEGER NOT NULL,
             value BLOB,
             in_file INTEGER NOT NULL,
             created INTEGER NOT NULL,
             last_used INTEGER NOT NULL,
             app INTEGER NOT NULL,
             UNIQUE (ns, key));
         CREATE INDEX IF NOT EXISTS entries_last_used ON entries (last_used);",
    )?;
    if !has_table {
        tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    }
    tx.commit()?;
    Ok(Some(conn))
}

fn open_index(dir: &Path) -> Result<Connection> {
    let db = dir.join("index.sqlite");
    match open_schema(&db) {
        Ok(Some(conn)) => return Ok(conn),
        Ok(None) => {}
        Err(e) if matches!(e.sqlite_error_code(), Some(ErrorCode::DatabaseCorrupt | ErrorCode::NotADatabase)) => {}
        Err(e) => return Err(e.into()),
    }
    for name in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm"] {
        if let Err(e) = fs::remove_file(dir.join(name)) {
            if e.kind() != io::ErrorKind::NotFound {
                return Err(e.into());
            }
        }
    }
    fs::remove_dir_all(dir.join("blobs"))?;
    fs::create_dir_all(dir.join("blobs"))?;
    open_schema(&db)?.ok_or(Error::Invalid("shader store schema"))
}

/// Files of `blobs/` and `tmp/` that are not an entry's go once ORPHAN_AGE old (a crash between
/// the rename and the commit, or another process's write that never committed); rows of files
/// that are gone go at once (a file removed by hand)
fn reconcile(conn: &Connection, dir: &Path, orphan_age: Duration) -> Result<()> {
    fs::create_dir_all(dir.join("tmp"))?;
    let old = |entry: &fs::DirEntry| {
        entry
            .metadata()
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age >= orphan_age)
    };
    for entry in fs::read_dir(dir.join("tmp"))? {
        let entry = entry?;
        if old(&entry) {
            let _ = fs::remove_file(entry.path());
        }
    }
    let mut in_db = std::collections::HashSet::new();
    {
        let mut stmt = conn.prepare("SELECT id FROM entries WHERE in_file = 1")?;
        for id in stmt.query_map([], |r| r.get::<_, i64>(0))? {
            in_db.insert(id?);
        }
    }
    let mut on_disk = std::collections::HashSet::new();
    for entry in fs::read_dir(dir.join("blobs"))? {
        let entry = entry?;
        match entry.file_name().to_str().and_then(|n| n.parse::<i64>().ok()) {
            Some(id) if in_db.contains(&id) => {
                on_disk.insert(id);
            }
            _ if old(&entry) => {
                let _ = fs::remove_file(entry.path());
            }
            _ => {}
        }
    }
    for id in in_db.difference(&on_disk) {
        conn.execute("DELETE FROM entries WHERE id = ?1", params![id])?;
    }
    Ok(())
}

impl Store {
    pub fn open(dir: &Path, budget: u64) -> Result<Store> {
        Store::open_with(dir, Options::new(budget))
    }

    pub fn open_with(dir: &Path, options: Options) -> Result<Store> {
        Self::open_inner(dir, options, PUT_LIMITS, Writer::run)
    }

    fn open_inner(
        dir: &Path,
        options: Options,
        limits: PutLimits,
        run: impl FnOnce(Writer, Receiver<Op>) + Send + 'static,
    ) -> Result<Store> {
        let budget = options.budget;
        fs::create_dir_all(dir.join("blobs"))?;
        let writer_conn = open_index(dir)?;
        reconcile(&writer_conn, dir, options.orphan_age)?;
        let (entries, bytes): (i64, i64) =
            writer_conn.query_row("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        let mut readers = Vec::with_capacity(READERS);
        for _ in 0..READERS {
            readers.push(open_connection(&dir.join("index.sqlite"))?);
        }
        let shared = Arc::new(Shared {
            dir: dir.to_path_buf(),
            readers: Mutex::new(readers),
            touches: Mutex::new(HashMap::new()),
            budget: AtomicU64::new(budget),
            app: AtomicU32::new(0),
            bytes: AtomicU64::new(bytes as u64),
            entries: AtomicU64::new(entries as u64),
            counters: Counters::default(),
            clock: AtomicU64::new(0),
        });
        let (tx, rx) = mpsc::channel();
        let queue = Arc::new(WriteQueue {
            limits,
            state: Mutex::new(QueueState { tx: Some(tx), put_bytes: 0, puts: 0 }),
        });
        let writer = Writer { shared: shared.clone(), conn: writer_conn };
        let writer = std::thread::Builder::new().name("shader-store writer".into()).spawn(move || run(writer, rx))?;
        queue.send(Op::Evict);
        Ok(Store { shared, queue, writer: Mutex::new(Some(writer)) })
    }

    pub fn set_app(&self, app: u32) {
        self.shared.app.store(app, Ordering::Relaxed);
    }

    pub fn set_budget(&self, budget: u64) {
        self.shared.budget.store(budget, Ordering::Relaxed);
        self.queue.send(Op::Evict);
    }

    /// Fixes the store's clock (milliseconds since the epoch; 0: the real clock), for tests
    pub fn set_clock(&self, ms: u64) {
        self.shared.clock.store(ms, Ordering::Relaxed);
    }

    pub fn get(&self, ns: &str, key: &[u8]) -> Result<Option<Vec<u8>>> {
        check(ns, key, 0)?;
        let row = {
            let mut readers = self.shared.readers.lock().unwrap();
            let conn = readers.pop();
            drop(readers);
            let conn = match conn {
                Some(c) => c,
                None => open_connection(&self.shared.dir.join("index.sqlite"))?,
            };
            let row = conn
                .query_row(
                    "SELECT id, size, crc, value, in_file FROM entries WHERE ns = ?1 AND key = ?2",
                    params![ns, key],
                    |r| {
                        Ok((
                            r.get::<_, i64>(0)?,
                            r.get::<_, i64>(1)?,
                            r.get::<_, u32>(2)?,
                            r.get::<_, Option<Vec<u8>>>(3)?,
                            r.get::<_, bool>(4)?,
                        ))
                    },
                )
                .optional();
            let mut readers = self.shared.readers.lock().unwrap();
            if readers.len() < READERS {
                readers.push(conn);
            }
            row?
        };
        let Some((id, size, crc, inline, in_file)) = row else {
            self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
            return Ok(None);
        };
        let value = if in_file {
            match fs::read(self.shared.blob_path(id)) {
                Ok(v) => Some(v),
                // Removed after a commit this read's snapshot predates (an overwrite, eviction or
                // clear) or by hand: a miss, not damage; open removes rows whose file is gone
                Err(_) => {
                    self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                    return Ok(None);
                }
            }
        } else {
            inline
        };
        match value {
            Some(v) if v.len() as i64 == size && crc32fast::hash(&v) == crc => {
                let app = self.shared.app.load(Ordering::Relaxed);
                self.shared.touches.lock().unwrap().insert(id, Touch { at: self.shared.now(), app });
                self.shared.counters.hits.fetch_add(1, Ordering::Relaxed);
                Ok(Some(v))
            }
            _ => {
                // Ids are never reused (AUTOINCREMENT): this deletes the damaged entry only
                self.shared.counters.corrupt.fetch_add(1, Ordering::Relaxed);
                self.shared.counters.misses.fetch_add(1, Ordering::Relaxed);
                self.queue.send(Op::Delete { id });
                Ok(None)
            }
        }
    }

    /// Queues a value without waiting for the writer. `Error::Busy` means it was not copied or
    /// queued. A later get may miss until the writer commits the value.
    pub fn put(&self, ns: &str, key: &[u8], value: &[u8]) -> Result<()> {
        check(ns, key, value.len())?;
        let permit = self.queue.reserve(ns.len() + key.len() + value.len())?;
        let op = Op::Put {
            ns: ns.to_owned(),
            key: key.to_vec(),
            value: value.to_vec(),
            at: self.shared.now(),
            app: self.shared.app.load(Ordering::Relaxed),
            _permit: permit,
        };
        if self.queue.send(op) {
            self.shared.counters.puts.fetch_add(1, Ordering::Relaxed);
            Ok(())
        } else {
            Err(Error::Closed)
        }
    }

    /// Waits for queued writes and eviction. The writer logs any storage errors.
    pub fn flush(&self) {
        let (tx, rx) = mpsc::channel();
        if self.queue.send(Op::Flush(tx)) {
            let _ = rx.recv();
        } else {
            // If close disconnected the queue, the writer may still be draining it.
            drop(self.writer.lock().unwrap());
        }
    }

    pub fn clear(&self) {
        self.queue.send(Op::Clear);
        self.flush();
    }

    pub fn stats(&self) -> Stats {
        let c = &self.shared.counters;
        Stats {
            entries: self.shared.entries.load(Ordering::Relaxed),
            bytes: self.shared.bytes.load(Ordering::Relaxed),
            budget: self.shared.budget.load(Ordering::Relaxed),
            hits: c.hits.load(Ordering::Relaxed),
            misses: c.misses.load(Ordering::Relaxed),
            puts: c.puts.load(Ordering::Relaxed),
            evicted: c.evicted.load(Ordering::Relaxed),
            corrupt: c.corrupt.load(Ordering::Relaxed),
        }
    }

    fn usage(&self, column: &str) -> Result<Vec<(rusqlite::types::Value, Usage)>> {
        self.flush();
        let conn = open_connection(&self.shared.dir.join("index.sqlite"))?;
        let mut stmt = conn.prepare(&format!(
            "SELECT {column}, COUNT(*), SUM(size) FROM entries GROUP BY {column} ORDER BY 3 DESC, 1"
        ))?;
        let rows = stmt.query_map([], |r| {
            Ok((r.get(0)?, Usage { entries: r.get::<_, i64>(1)? as u64, bytes: r.get::<_, i64>(2)? as u64 }))
        })?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    /// Entries and bytes by the game that used them last (0: Steam, gamescope and other use
    /// outside a game), largest first
    pub fn usage_by_app(&self) -> Result<Vec<(u32, Usage)>> {
        Ok(self
            .usage("app")?
            .into_iter()
            .filter_map(|(v, u)| match v {
                rusqlite::types::Value::Integer(app) => Some((app as u32, u)),
                _ => None,
            })
            .collect())
    }

    /// Entries and bytes by namespace (graphics path and format), largest first
    pub fn usage_by_namespace(&self) -> Result<Vec<(String, Usage)>> {
        Ok(self
            .usage("ns")?
            .into_iter()
            .filter_map(|(v, u)| match v {
                rusqlite::types::Value::Text(ns) => Some((ns, u)),
                _ => None,
            })
            .collect())
    }

    /// Removes the entries a game used last (0: those used outside a game)
    pub fn clear_app(&self, app: u32) {
        self.queue.send(Op::ClearApp(app));
        self.flush();
    }

    pub fn close(&self) {
        // Hold this lock through the join so concurrent flush/close calls wait for the drain.
        let mut writer = self.writer.lock().unwrap();
        if let Some(writer) = writer.take() {
            self.queue.close();
            let _ = writer.join();
        }
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        self.close();
    }
}

fn check(ns: &str, key: &[u8], value_len: usize) -> Result<()> {
    if ns.is_empty() || ns.len() > NAMESPACE_MAX {
        return Err(Error::Invalid("namespace"));
    }
    if key.is_empty() || key.len() > KEY_MAX {
        return Err(Error::Invalid("key"));
    }
    if value_len > VALUE_MAX {
        return Err(Error::Invalid("value size"));
    }
    Ok(())
}

struct Writer {
    shared: Arc<Shared>,
    conn: Connection,
}

impl Writer {
    fn run(mut self, rx: Receiver<Op>) {
        let mut ops = Vec::new();
        loop {
            let closing = match rx.recv_timeout(FLUSH_INTERVAL) {
                Ok(op) => {
                    ops.push(op);
                    ops.extend(rx.try_iter().take(BATCH_MAX - 1));
                    false
                }
                Err(RecvTimeoutError::Timeout) => false,
                Err(RecvTimeoutError::Disconnected) => true,
            };
            self.process(&mut ops);
            if closing {
                break;
            }
        }
    }

    fn process(&mut self, ops: &mut Vec<Op>) {
        if let Err(e) = self.batch(ops) {
            eprintln!("shader-store: write batch failed: {e}");
        }

        // Return all put permits even after a failed transaction, before waking a flush caller.
        let mut evict = false;
        ops.retain(|op| match op {
            Op::Evict => {
                evict = true;
                false
            }
            Op::Flush(_) => true,
            _ => false,
        });
        if evict || self.shared.bytes.load(Ordering::Relaxed) > self.shared.budget.load(Ordering::Relaxed) {
            if let Err(e) = self.evict() {
                eprintln!("shader-store: eviction failed: {e}");
            }
        }
        for op in ops.drain(..) {
            if let Op::Flush(waiter) = op {
                let _ = waiter.send(());
            }
        }
    }

    fn batch(&mut self, ops: &[Op]) -> Result<()> {
        let touches: Vec<(i64, Touch)> = self.shared.touches.lock().unwrap().drain().collect();
        if touches.is_empty() && ops.iter().all(|op| matches!(op, Op::Evict | Op::Flush(_))) {
            return Ok(());
        }
        let shared = self.shared.clone();
        // IMMEDIATE: take the write lock first (waiting for another process' writer up to the busy
        // timeout); a deferred transaction that reads first fails at once when it upgrades
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut files = Files::default();
        let result = (|| -> Result<()> {
            // Reads happened before the ops queued after them: a game's clear or an eviction
            // in this batch must see who used an entry last
            {
                let mut stmt = tx
                    .prepare_cached("UPDATE entries SET last_used = MAX(last_used, ?2), app = ?3 WHERE id = ?1")?;
                for (id, touch) in &touches {
                    stmt.execute(params![id, touch.at, touch.app])?;
                }
            }
            for op in ops {
                match op {
                    Op::Put { ns, key, value, at, app, .. } => put(&tx, &shared, &mut files, ns, key, value, *at, *app)?,
                    Op::Delete { id } => delete(&tx, &shared, &mut files, *id)?,
                    Op::Clear => {
                        let ids: Vec<i64> = {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries")?;
                            let rows = stmt.query_map([], |r| r.get(0))?;
                            rows.collect::<rusqlite::Result<_>>()?
                        };
                        for id in ids {
                            delete(&tx, &shared, &mut files, id)?;
                        }
                    }
                    Op::ClearApp(app) => {
                        let ids: Vec<i64> = {
                            let mut stmt = tx.prepare_cached("SELECT id FROM entries WHERE app = ?1")?;
                            let rows = stmt.query_map(params![app], |r| r.get(0))?;
                            rows.collect::<rusqlite::Result<_>>()?
                        };
                        for id in ids {
                            delete(&tx, &shared, &mut files, id)?;
                        }
                    }
                    Op::Evict | Op::Flush(_) => {}
                }
            }
            Ok(())
        })();
        match result.and_then(|()| tx.commit().map_err(Error::from)) {
            Ok(()) => {
                files.committed();
                Ok(())
            }
            Err(e) => {
                files.rolled_back();
                self.recount()?;
                Err(e)
            }
        }
    }

    fn recount(&self) -> Result<()> {
        let (entries, bytes): (i64, i64) =
            self.conn.query_row("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM entries", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })?;
        self.shared.entries.store(entries as u64, Ordering::Relaxed);
        self.shared.bytes.store(bytes as u64, Ordering::Relaxed);
        Ok(())
    }

    /// Least recently used entries go until the store is at EVICT_TARGET_PERCENT of the budget.
    /// The total is recounted first: another process may have written to the same store.
    fn evict(&mut self) -> Result<()> {
        self.recount()?;
        let budget = self.shared.budget.load(Ordering::Relaxed);
        if self.shared.bytes.load(Ordering::Relaxed) <= budget {
            return Ok(());
        }
        let target = (budget as u128 * EVICT_TARGET_PERCENT as u128 / 100) as u64;
        let shared = self.shared.clone();
        while shared.bytes.load(Ordering::Relaxed) > target {
            let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let victims: Vec<i64> = {
                let mut stmt = tx.prepare_cached("SELECT id FROM entries ORDER BY last_used, id LIMIT 256")?;
                let rows = stmt.query_map([], |r| r.get(0))?;
                rows.collect::<rusqlite::Result<_>>()?
            };
            if victims.is_empty() {
                break;
            }
            let mut files = Files::default();
            for id in victims {
                if shared.bytes.load(Ordering::Relaxed) <= target {
                    break;
                }
                delete(&tx, &shared, &mut files, id)?;
                shared.counters.evicted.fetch_add(1, Ordering::Relaxed);
            }
            match tx.commit() {
                Ok(()) => files.committed(),
                Err(e) => {
                    files.rolled_back();
                    self.recount()?;
                    return Err(e.into());
                }
            }
        }
        Ok(())
    }
}

/// Files a transaction wrote and the files of the entries it deleted. A deleted entry's file
/// stays until the commit (a reader whose snapshot predates it still finds it, and a rollback
/// keeps the row); a written file goes again if the transaction does not commit.
#[derive(Default)]
struct Files {
    written: Vec<PathBuf>,
    removed: Vec<PathBuf>,
}

impl Files {
    fn committed(self) {
        for path in self.removed {
            let _ = fs::remove_file(path);
        }
    }

    fn rolled_back(self) {
        for path in self.written {
            let _ = fs::remove_file(path);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn put(
    tx: &rusqlite::Transaction,
    shared: &Shared,
    files: &mut Files,
    ns: &str,
    key: &[u8],
    value: &[u8],
    at: i64,
    app: u32,
) -> Result<()> {
    let old: Option<i64> = tx
        .query_row("SELECT id FROM entries WHERE ns = ?1 AND key = ?2", params![ns, key], |r| r.get(0))
        .optional()?;
    if let Some(id) = old {
        delete(tx, shared, files, id)?;
    }
    let crc = crc32fast::hash(value);
    let in_file = value.len() > INLINE_MAX;
    tx.execute(
        "INSERT INTO entries (ns, key, size, crc, value, in_file, created, last_used, app)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, ?8)",
        params![ns, key, value.len() as i64, crc, if in_file { None } else { Some(value) }, in_file, at, app],
    )?;
    let id = tx.last_insert_rowid();
    shared.bytes.fetch_add(value.len() as u64, Ordering::Relaxed);
    shared.entries.fetch_add(1, Ordering::Relaxed);
    if !in_file {
        return Ok(());
    }
    let tmp = shared.dir.join("tmp").join(format!("{id}.{}", std::process::id()));
    let path = shared.blob_path(id);
    let write = || -> io::Result<()> {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(value)?;
        fs::rename(&tmp, &path)
    };
    if let Err(e) = write() {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    files.written.push(path);
    Ok(())
}

fn delete(tx: &rusqlite::Transaction, shared: &Shared, files: &mut Files, id: i64) -> Result<()> {
    let row: Option<(i64, bool)> = tx
        .query_row("SELECT size, in_file FROM entries WHERE id = ?1", params![id], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?;
    let Some((size, in_file)) = row else { return Ok(()) };
    tx.execute("DELETE FROM entries WHERE id = ?1", params![id])?;
    if in_file {
        files.removed.push(shared.blob_path(id));
    }
    shared.bytes.fetch_sub((size as u64).min(shared.bytes.load(Ordering::Relaxed)), Ordering::Relaxed);
    shared.entries.fetch_sub(1u64.min(shared.entries.load(Ordering::Relaxed)), Ordering::Relaxed);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    const WAIT: Duration = Duration::from_secs(5);
    const OPTIONS: Options = Options { budget: 1 << 30, orphan_age: ORPHAN_AGE };

    #[test]
    fn bounded_put_bytes_include_the_writer_batch_and_preserve_jumbo_values() {
        let dir = tempfile::tempdir().unwrap();
        let (held, holding) = mpsc::channel();
        let (resume, paused) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 12, ops: 4 }, move |mut writer, rx| {
            let mut ops = vec![rx.recv_timeout(WAIT).unwrap(), rx.recv_timeout(WAIT).unwrap()];
            held.send(()).unwrap();
            paused.recv_timeout(WAIT).unwrap();
            ops.extend(rx.try_iter());
            writer.process(&mut ops);
            // Hold the jumbo put after it leaves the channel, until clear_app queues its
            // clear and flush at full put capacity.
            ops.push(rx.recv_timeout(WAIT).unwrap());
            held.send(()).unwrap();
            ops.push(rx.recv_timeout(WAIT).unwrap());
            ops.push(rx.recv_timeout(WAIT).unwrap());
            writer.process(&mut ops);
            writer.run(rx);
        })
        .unwrap();

        store.put("n", b"a", b"123456").unwrap(); // 8 bytes including namespace and key
        holding.recv_timeout(WAIT).unwrap();
        store.put("n", b"b", b"12").unwrap(); // the full 12-byte budget
        assert!(matches!(store.put("n", b"c", b""), Err(Error::Busy)));
        assert!(matches!(store.put("n", b"j", b"12345678901"), Err(Error::Busy)));
        assert_eq!(store.stats().puts, 2);
        let (waiter, flushed) = mpsc::channel();
        assert!(store.queue.send(Op::Flush(waiter)), "flush bypasses the saturated put limit");
        resume.send(()).unwrap();
        flushed.recv_timeout(WAIT).unwrap();
        assert_eq!(store.get("n", b"a").unwrap().as_deref(), Some(&b"123456"[..]));
        assert_eq!(store.get("n", b"b").unwrap().as_deref(), Some(&b"12"[..]));
        assert_eq!(store.get("n", b"c").unwrap(), None);

        store.set_app(1);
        store.put("n", b"j", b"12345678901").unwrap();
        holding.recv_timeout(WAIT).unwrap();
        assert!(matches!(store.put("n", b"c", b""), Err(Error::Busy)));
        store.clear_app(0);
        assert_eq!(store.get("n", b"a").unwrap(), None);
        assert_eq!(store.get("n", b"b").unwrap(), None);
        assert_eq!(store.get("n", b"j").unwrap().as_deref(), Some(&b"12345678901"[..]));
        store.put("n", b"c", b"").unwrap();
        store.flush();
        assert_eq!(store.get("n", b"c").unwrap(), Some(Vec::new()));
    }

    #[test]
    fn bounded_put_concurrent_producers_and_close_drain() {
        let dir = tempfile::tempdir().unwrap();
        let (closed, closing) = mpsc::channel();
        let (resume, paused) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 400, ops: 3 }, move |mut writer, rx| {
            let mut ops: Vec<_> = rx.into_iter().collect();
            closed.send(()).unwrap();
            paused.recv_timeout(WAIT).unwrap();
            writer.process(&mut ops);
        })
        .unwrap();
        let start = std::sync::Barrier::new(8);
        let accepted = std::thread::scope(|scope| {
            let (store, start) = (&store, &start);
            let writers: Vec<_> = (0..8u8)
                .map(|key| {
                    scope.spawn(move || {
                        start.wait();
                        match store.put("n", &[key], b"") {
                            Ok(()) => Some(key),
                            Err(Error::Busy) => None,
                            Err(e) => panic!("unexpected put error: {e}"),
                        }
                    })
                })
                .collect();
            writers.into_iter().filter_map(|task| task.join().unwrap()).collect::<Vec<_>>()
        });
        assert_eq!(accepted.len(), 3);
        assert_eq!(store.stats().puts, 3);

        std::thread::scope(|scope| {
            let closer = scope.spawn(|| store.close());
            closing.recv_timeout(WAIT).unwrap();
            assert!(matches!(store.put("n", b"late", b""), Err(Error::Closed)));
            resume.send(()).unwrap();
            closer.join().unwrap();
        });
        let reopened = Store::open_with(dir.path(), OPTIONS).unwrap();
        for key in 0..8u8 {
            assert_eq!(reopened.get("n", &[key]).unwrap().is_some(), accepted.contains(&key));
        }
        assert_eq!(reopened.get("n", b"late").unwrap(), None);
    }

    #[test]
    fn bounded_put_recovers_after_a_failed_write_transaction() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: INLINE_MAX, ops: 1 }, Writer::run).unwrap();
        fs::remove_dir(dir.path().join("tmp")).unwrap();
        let blob = vec![0x67; INLINE_MAX + 1];
        store.put("n", b"fails", &blob).unwrap();
        store.flush();
        assert_eq!(store.get("n", b"fails").unwrap(), None);

        fs::create_dir(dir.path().join("tmp")).unwrap();
        store.put("n", b"recovers", &blob).unwrap();
        store.flush();
        assert_eq!(store.get("n", b"recovers").unwrap(), Some(blob));
    }

    #[test]
    fn bounded_put_rejects_a_disconnected_writer() {
        let dir = tempfile::tempdir().unwrap();
        let (stopped, done) = mpsc::channel();
        let (stop, running) = mpsc::channel();
        let store = Store::open_inner(dir.path(), OPTIONS, PutLimits { bytes: 2, ops: 1 }, move |_, rx| {
            running.recv_timeout(WAIT).unwrap();
            drop(rx);
            stopped.send(()).unwrap();
        })
        .unwrap();
        stop.send(()).unwrap();
        done.recv_timeout(WAIT).unwrap();

        assert!(matches!(store.put("n", b"a", b""), Err(Error::Closed)));
        assert_eq!(store.queue.state.lock().unwrap().puts, 0);
        assert!(matches!(store.put("n", b"b", b""), Err(Error::Closed)));
        assert_eq!(store.stats().puts, 0);
        store.flush();
        store.close();
    }
}
