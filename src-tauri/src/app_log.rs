//! In-process application log ring for the Logs UI tab.
//! Thread-safe, persisted to hourly files while retaining the in-memory UI ring.

use serde::Serialize;
use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender, TrySendError};
use std::sync::{LazyLock, Mutex, Once, OnceLock};
use std::time::{Duration, Instant};
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_ENTRIES: usize = 2_000;
const MAX_HISTORY_BYTES: u64 = 8 * 1024 * 1024;
const PERSIST_QUEUE_CAPACITY: usize = 2_048;
const PERSIST_ACK_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Trace = 0,
    Debug = 1,
    Info = 2,
    Warn = 3,
    Error = 4,
}

impl LogLevel {
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "trace" => Some(Self::Trace),
            "debug" => Some(Self::Debug),
            "info" => Some(Self::Info),
            "warn" | "warning" => Some(Self::Warn),
            "error" => Some(Self::Error),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Trace => "trace",
            Self::Debug => "debug",
            Self::Info => "info",
            Self::Warn => "warn",
            Self::Error => "error",
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct LogEntry {
    pub id: u64,
    pub ts_ms: i64,
    pub level: LogLevel,
    pub target: String,
    pub message: String,
}

#[derive(Debug, Serialize)]
pub struct LogBatch {
    pub entries: Vec<LogEntry>,
    pub cursor: u64,
    /// Changes when the log buffer is restored or explicitly cleared so the UI
    /// can discard rows and rebase its cursor.
    pub session: u64,
}

struct LogRing {
    next_id: u64,
    session: u64,
    entries: VecDeque<LogEntry>,
}

struct LogSink {
    log_dir: Option<PathBuf>,
    file_hour: Option<u64>,
    file: Option<File>,
    file_bytes: u64,
    bytes_since_cleanup: u64,
}

impl LogRing {
    fn new() -> Self {
        Self {
            next_id: 1,
            session: 1,
            entries: VecDeque::with_capacity(256),
        }
    }

    fn push(&mut self, level: LogLevel, target: String, message: String) -> LogEntry {
        let entry = LogEntry {
            id: self.next_id,
            ts_ms: now_ms(),
            level,
            target,
            message,
        };
        self.append(entry.clone());
        entry
    }

    fn append(&mut self, mut entry: LogEntry) {
        entry.id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        if self.entries.len() >= MAX_ENTRIES {
            self.entries.pop_front();
        }
        self.entries.push_back(entry);
    }

    fn restore_history(&mut self, history: Vec<LogEntry>) {
        if history.is_empty() {
            return;
        }
        let early_entries = std::mem::take(&mut self.entries);
        let skip = (history.len() + early_entries.len()).saturating_sub(MAX_ENTRIES);
        for entry in history.into_iter().chain(early_entries).skip(skip) {
            self.append(entry);
        }
        self.session = self.session.saturating_add(1);
    }

    fn list(
        &self,
        min_level: LogLevel,
        limit: usize,
        query: Option<&str>,
        after_id: Option<u64>,
    ) -> LogBatch {
        let q = query
            .map(|s| s.trim().to_ascii_lowercase())
            .filter(|s| !s.is_empty());
        let earliest =
            now_ms().saturating_sub((crate::log_retention::RETENTION_HOURS * 3600 * 1000) as i64);
        let matches = |entry: &&LogEntry| {
            entry.ts_ms >= earliest && entry.level >= min_level && {
                let Some(q) = q.as_ref() else {
                    return true;
                };
                entry.message.to_ascii_lowercase().contains(q)
                    || entry.target.to_ascii_lowercase().contains(q)
            }
        };
        let limit = limit.max(1);
        let (entries, cursor) = if let Some(after_id) = after_id {
            let mut entries = Vec::new();
            let mut cursor = after_id;
            for entry in self.entries.iter().filter(|entry| entry.id > after_id) {
                cursor = entry.id;
                if matches(&entry) {
                    entries.push(entry.clone());
                    if entries.len() >= limit {
                        break;
                    }
                }
            }
            (entries, cursor)
        } else {
            let mut entries: Vec<LogEntry> = self
                .entries
                .iter()
                .rev()
                .filter(matches)
                .take(limit)
                .cloned()
                .collect();
            entries.reverse();
            (entries, self.next_id.saturating_sub(1))
        };
        LogBatch {
            entries,
            cursor,
            session: self.session,
        }
    }

    fn clear(&mut self) {
        self.entries.clear();
        self.session = self.session.saturating_add(1);
    }
}

impl LogSink {
    fn new() -> Self {
        Self {
            log_dir: None,
            file_hour: None,
            file: None,
            file_bytes: 0,
            bytes_since_cleanup: 0,
        }
    }

    fn configure(&mut self, log_dir: PathBuf) {
        self.log_dir = Some(log_dir.clone());
        self.file_hour = None;
        self.file = None;
        self.file_bytes = 0;
        self.bytes_since_cleanup = 0;
        let _ = crate::log_retention::cleanup_current_hour(&log_dir);
    }

    /// Remove only Satelite's internal application logs. sing-box output and
    /// panic diagnostics are intentionally retained because they have separate
    /// lifecycle and forensic value.
    fn clear_app_files(&mut self) -> Result<(), String> {
        self.file = None;
        self.file_hour = None;
        self.file_bytes = 0;
        self.bytes_since_cleanup = 0;

        let Some(dir) = self.log_dir.as_ref() else {
            return Ok(());
        };
        let entries = match std::fs::read_dir(dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(format!("read log directory: {error}")),
        };
        for entry in entries {
            let entry = entry.map_err(|error| format!("read log entry: {error}"))?;
            let file_type = entry
                .file_type()
                .map_err(|error| format!("inspect log entry: {error}"))?;
            if !file_type.is_file() {
                continue;
            }
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if crate::log_retention::hourly_log_number(&name, "app").is_some() {
                std::fs::remove_file(entry.path())
                    .map_err(|error| format!("remove {name}: {error}"))?;
            }
        }
        Ok(())
    }

    fn persist_entry(&mut self, entry: &LogEntry) {
        let Some(dir) = self.log_dir.clone() else {
            return;
        };
        let hour = crate::log_retention::current_hour();
        if self.file_hour != Some(hour) || self.file.is_none() {
            let path = crate::log_retention::hourly_path_for(&dir, "app", hour);
            match OpenOptions::new().create(true).append(true).open(&path) {
                Ok(file) => {
                    self.file_bytes = file.metadata().map(|m| m.len()).unwrap_or(0);
                    self.file = Some(file);
                    self.file_hour = Some(hour);
                    self.bytes_since_cleanup = 0;
                }
                Err(error) => {
                    self.file = None;
                    self.file_hour = None;
                    eprintln!(
                        "[satelite][error][app_log] open {}: {error}",
                        path.display()
                    );
                    return;
                }
            }
            let _ = crate::log_retention::cleanup_current_hour(&dir);
        }
        let Some(file) = self.file.as_mut() else {
            return;
        };
        let message = entry.message.replace('\r', "").replace('\n', "\\n");
        let line = format!(
            "{} [{}] [{}] {}\n",
            entry.ts_ms,
            entry.level.as_str(),
            entry.target,
            message
        );
        let line_bytes = line.len() as u64;
        if self.file_bytes.saturating_add(line_bytes) > crate::log_retention::APP_ACTIVE_MAX_BYTES {
            return;
        }
        if let Err(error) = file.write_all(line.as_bytes()).and_then(|_| file.flush()) {
            eprintln!("[satelite][error][app_log] write: {error}");
            self.file = None;
            self.file_hour = None;
            self.file_bytes = 0;
        } else {
            self.file_bytes = self.file_bytes.saturating_add(line_bytes);
            self.bytes_since_cleanup += line_bytes;
            if self.bytes_since_cleanup >= crate::log_retention::CLEANUP_WRITE_BYTES {
                self.bytes_since_cleanup = 0;
                let _ = crate::log_retention::cleanup_current_hour(&dir);
            }
        }
    }
}

static RING: LazyLock<Mutex<LogRing>> = LazyLock::new(|| Mutex::new(LogRing::new()));
/// Serializes a ring mutation with its matching writer command. Without this,
/// an entry from the old session could be queued after the clear command.
static LOG_OPERATION: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));
static LOG_DIR: OnceLock<PathBuf> = OnceLock::new();
static PANIC_HOOK: Once = Once::new();

enum WriterMessage {
    Configure(PathBuf, mpsc::Sender<()>),
    Entry(LogEntry, Option<mpsc::Sender<()>>),
    Flush(mpsc::Sender<()>),
    Clear(mpsc::Sender<Result<(), String>>),
}

static WRITER: LazyLock<SyncSender<WriterMessage>> = LazyLock::new(|| {
    let (tx, rx) = mpsc::sync_channel(PERSIST_QUEUE_CAPACITY);
    std::thread::Builder::new()
        .name("satelite-log-writer".into())
        .spawn(move || writer_loop(rx, crate::log_retention::CLEANUP_INTERVAL))
        .expect("spawn app log writer");
    tx
});

fn writer_loop(rx: Receiver<WriterMessage>, cleanup_interval: Duration) {
    let mut sink = LogSink::new();
    let mut next_cleanup = Instant::now() + cleanup_interval;
    loop {
        let message = match rx.recv_timeout(next_cleanup.saturating_duration_since(Instant::now()))
        {
            Ok(message) => Some(message),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        if Instant::now() >= next_cleanup {
            if let Some(dir) = sink.log_dir.as_deref() {
                let _ = crate::log_retention::cleanup_current_hour(dir);
            }
            next_cleanup = Instant::now() + cleanup_interval;
        }
        match message {
            Some(WriterMessage::Configure(dir, ack)) => {
                sink.configure(dir);
                let _ = ack.send(());
            }
            Some(WriterMessage::Entry(entry, ack)) => {
                sink.persist_entry(&entry);
                // Ack immediately so a stalled consumer can never delay the
                // logging caller beyond its own PERSIST_ACK_TIMEOUT.
                if let Some(ack) = ack {
                    let _ = ack.send(());
                }
                // NOTE: no stderr/eprintln mirror, not even here. Any
                // synchronous console write can block forever (Windows
                // ConHost QuickEdit pauses the pipe when text is selected in
                // the console) — on 2026-09-13 that froze first the engine
                // task and later the log writer itself, blinding the log
                // file exactly when it was needed for diagnosis. Dev console
                // visibility is not worth that: the Logs UI ring and the
                // hourly files are the log surfaces.
            }
            Some(WriterMessage::Flush(ack)) => {
                if let Some(file) = sink.file.as_mut() {
                    let _ = file.flush();
                }
                let _ = ack.send(());
            }
            Some(WriterMessage::Clear(ack)) => {
                let _ = ack.send(sink.clear_app_files());
            }
            None => {}
        }
    }
}

fn lock_ring() -> std::sync::MutexGuard<'static, LogRing> {
    RING.lock().unwrap_or_else(|p| p.into_inner())
}

fn parse_persisted_entry(line: &[u8]) -> Option<LogEntry> {
    let line = std::str::from_utf8(line).ok()?;
    let (timestamp, rest) = line.split_once(" [")?;
    let (level, rest) = rest.split_once("] [")?;
    let (target, message) = rest.split_once("] ")?;
    Some(LogEntry {
        id: 0,
        ts_ms: timestamp.parse().ok()?,
        level: LogLevel::parse(level)?,
        target: target.chars().take(128).collect(),
        message: message.chars().take(8192).collect(),
    })
}

fn load_recent_entries(dir: &Path) -> Vec<LogEntry> {
    let Ok(files) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let oldest_hour =
        crate::log_retention::current_hour().saturating_sub(crate::log_retention::RETENTION_HOURS);
    let mut files: Vec<_> = files
        .filter_map(|entry| {
            let entry = entry.ok()?;
            let hour = crate::log_retention::hourly_log_number(entry.file_name().to_str()?, "app")?;
            (hour >= oldest_hour && entry.file_type().ok()?.is_file()).then(|| (hour, entry.path()))
        })
        .collect();
    files.sort_unstable_by_key(|(hour, _)| std::cmp::Reverse(*hour));

    let mut history = Vec::new();
    let mut remaining_bytes = MAX_HISTORY_BYTES;
    for (_, path) in files {
        if remaining_bytes == 0 || history.len() == MAX_ENTRIES {
            break;
        }
        let Ok(mut file) = File::open(path) else {
            continue;
        };
        let Ok(metadata) = file.metadata() else {
            continue;
        };
        let len = metadata.len().min(remaining_bytes);
        let start = metadata.len() - len;
        if file.seek(SeekFrom::Start(start)).is_err() {
            continue;
        }
        let mut tail = Vec::new();
        let result = file.take(len).read_to_end(&mut tail);
        remaining_bytes -= tail.len() as u64;
        if result.is_err() {
            continue;
        }

        let mut lines = tail.split(|byte| *byte == b'\n');
        if start != 0 {
            // A byte-limited tail may begin in the middle of a record.
            lines.next();
        }
        history.extend(
            lines
                .rev()
                // Omit the empty line after the final separator or a partial
                // record left behind by an interrupted write.
                .skip(1)
                .filter_map(parse_persisted_entry)
                .take(MAX_ENTRIES - history.len()),
        );
    }
    history.reverse();
    history
}

pub fn init(log_dir: PathBuf) {
    let _operation = LOG_OPERATION.lock().unwrap_or_else(|p| p.into_inner());
    let _ = std::fs::create_dir_all(&log_dir);
    if LOG_DIR.set(log_dir.clone()).is_err() {
        return;
    }
    let history = load_recent_entries(&log_dir);
    lock_ring().restore_history(history);
    let (ack_tx, ack_rx) = mpsc::channel();
    if send_writer_bounded(WriterMessage::Configure(log_dir, ack_tx)) {
        let _ = ack_rx.recv_timeout(PERSIST_ACK_TIMEOUT);
    }
}

/// Persist panic details without touching the in-memory log mutex. A panic may
/// have started while that mutex was held, so the regular logger could deadlock.
pub fn install_panic_hook() {
    PANIC_HOOK.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |panic_info| {
            if let Some(log_dir) = LOG_DIR.get() {
                let location = panic_info
                    .location()
                    .map(|location| {
                        format!(
                            "{}:{}:{}",
                            location.file(),
                            location.line(),
                            location.column()
                        )
                    })
                    .unwrap_or_else(|| "unknown".into());
                let payload = panic_info
                    .payload()
                    .downcast_ref::<&str>()
                    .copied()
                    .or_else(|| {
                        panic_info
                            .payload()
                            .downcast_ref::<String>()
                            .map(String::as_str)
                    })
                    .unwrap_or("non-string panic payload");
                if let Ok(mut file) = OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(log_dir.join("panic.log"))
                {
                    let _ = writeln!(
                        file,
                        "{} [panic] [{}] {}\n{}",
                        now_ms(),
                        location,
                        payload,
                        std::backtrace::Backtrace::force_capture()
                    );
                    let _ = file.flush();
                }
            }
            previous(panic_info);
        }));
    });
}

pub fn push(level: LogLevel, target: impl Into<String>, message: impl Into<String>) {
    let _operation = LOG_OPERATION.lock().unwrap_or_else(|p| p.into_inner());
    let target = target.into();
    let message = message.into();
    // NO synchronous stderr mirror here: eprintln! on the caller's thread
    // blocks forever when nobody drains stderr — Windows ConHost QuickEdit
    // (click/select in the console) pauses the pipe and a full pipe write
    // never returns, which froze the whole smart_switch engine mid-log-line
    // (2026-09-13). Only the UI ring and hourly files receive log entries;
    // even the writer thread must not mirror them into a blocking console.
    let entry = lock_ring().push(level, target, message);
    enqueue_persist(entry);
}

fn enqueue_persist(entry: LogEntry) {
    if entry.level >= LogLevel::Warn {
        let (ack_tx, ack_rx) = mpsc::channel();
        if send_writer_bounded(WriterMessage::Entry(entry, Some(ack_tx))) {
            let _ = ack_rx.recv_timeout(PERSIST_ACK_TIMEOUT);
        }
        return;
    }

    let message = WriterMessage::Entry(entry, None);
    match WRITER.try_send(message) {
        Ok(()) => {}
        // Persistence is intentionally lossy for non-critical logs once the
        // bounded queue is full. The in-memory UI ring still keeps the entry.
        Err(TrySendError::Full(_)) => {}
        Err(TrySendError::Disconnected(_)) => {}
    }
}

fn send_writer_bounded(mut message: WriterMessage) -> bool {
    let started = Instant::now();
    loop {
        match WRITER.try_send(message) {
            Ok(()) => return true,
            Err(TrySendError::Full(returned)) => {
                if started.elapsed() >= PERSIST_ACK_TIMEOUT {
                    return false;
                }
                message = returned;
                std::thread::sleep(Duration::from_millis(2));
            }
            Err(TrySendError::Disconnected(_)) => return false,
        }
    }
}

pub fn flush() {
    let (ack_tx, ack_rx) = mpsc::channel();
    if send_writer_bounded(WriterMessage::Flush(ack_tx)) {
        let _ = ack_rx.recv_timeout(PERSIST_ACK_TIMEOUT);
    }
}

pub fn list(
    min_level: LogLevel,
    limit: usize,
    query: Option<&str>,
    after_id: Option<u64>,
) -> LogBatch {
    lock_ring().list(min_level, limit, query, after_id)
}

pub fn clear() -> Result<(), String> {
    let _operation = LOG_OPERATION.lock().unwrap_or_else(|p| p.into_inner());
    let (ack_tx, ack_rx) = mpsc::channel();
    if !send_writer_bounded(WriterMessage::Clear(ack_tx)) {
        return Err("log writer unavailable".into());
    }
    ack_rx
        .recv_timeout(PERSIST_ACK_TIMEOUT)
        .map_err(|_| "timed out while clearing persisted logs".to_string())??;
    lock_ring().clear();
    Ok(())
}

pub fn info(target: &str, message: impl Into<String>) {
    push(LogLevel::Info, target, message);
}

pub fn warn(target: &str, message: impl Into<String>) {
    push(LogLevel::Warn, target, message);
}

pub fn error(target: &str, message: impl Into<String>) {
    push(LogLevel::Error, target, message);
}

pub fn debug(target: &str, message: impl Into<String>) {
    push(LogLevel::Debug, target, message);
}

pub fn trace(target: &str, message: impl Into<String>) {
    push(LogLevel::Trace, target, message);
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_log_dir(name: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "satelite-app-log-{name}-{}-{}",
            std::process::id(),
            now_ms()
        ))
    }

    #[test]
    fn incremental_list_advances_cursor_past_filtered_entries() {
        let mut ring = LogRing::new();
        ring.push(LogLevel::Info, "core".into(), "ready".into());
        ring.push(LogLevel::Debug, "probe".into(), "hidden".into());
        let initial = ring.list(LogLevel::Info, 10, None, None);
        assert_eq!(initial.entries.len(), 1);
        assert_eq!(initial.cursor, 2);

        ring.push(LogLevel::Warn, "core".into(), "retry".into());
        let incremental = ring.list(LogLevel::Info, 10, None, Some(initial.cursor));
        assert_eq!(incremental.entries.len(), 1);
        assert_eq!(incremental.entries[0].message, "retry");
        assert_eq!(incremental.cursor, 3);
    }

    #[test]
    fn restored_history_precedes_new_entries_and_manual_clear_removes_it() {
        let dir = test_log_dir("restore");
        std::fs::create_dir(&dir).unwrap();
        let hour = crate::log_retention::current_hour();
        let older = crate::log_retention::hourly_path_for(&dir, "app", hour - 1);
        let latest = crate::log_retention::hourly_path_for(&dir, "app", hour);
        let core = crate::log_retention::hourly_path_for(&dir, "mihomo", hour);
        let timestamp = now_ms() - 1000;
        std::fs::write(&older, format!("{timestamp} [info] [core] earlier\n")).unwrap();
        std::fs::write(
            &latest,
            format!("broken\n{timestamp} [error] [core] startup failed\n{timestamp} [warn] [core] interrupted"),
        )
        .unwrap();
        std::fs::write(&core, "3000 [info] [core] separate core log\n").unwrap();

        let mut ring = LogRing::new();
        ring.push(LogLevel::Info, "test".into(), "early startup".into());
        ring.restore_history(load_recent_entries(&dir));
        let restored = ring.list(LogLevel::Info, 10, None, None);
        assert_eq!(
            restored
                .entries
                .iter()
                .map(|entry| entry.message.as_str())
                .collect::<Vec<_>>(),
            ["earlier", "startup failed", "early startup"]
        );
        let error = ring.list(LogLevel::Error, 10, Some("startup failed"), None);
        assert_eq!(error.entries[0].ts_ms, timestamp);
        ring.push(LogLevel::Info, "core".into(), "new run".into());
        let next = ring.list(LogLevel::Info, 10, None, Some(restored.cursor));
        assert_eq!(next.entries.len(), 1);
        assert_eq!(next.entries[0].message, "new run");

        let mut sink = LogSink::new();
        sink.configure(dir.clone());
        sink.clear_app_files().unwrap();
        ring.clear();
        assert!(load_recent_entries(&dir).is_empty());
        assert!(ring.list(LogLevel::Info, 10, None, None).entries.is_empty());
        assert!(!older.exists());
        assert!(!latest.exists());
        assert!(core.is_file());
        std::fs::remove_file(core).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn persisted_log_is_immediately_visible_on_disk() {
        let dir = test_log_dir("sink");
        std::fs::create_dir_all(&dir).unwrap();
        let mut sink = LogSink::new();
        sink.configure(dir.clone());
        sink.persist_entry(&LogEntry {
            id: 1,
            ts_ms: now_ms(),
            level: LogLevel::Info,
            target: "test".into(),
            message: "persist-now".into(),
        });
        let path = crate::log_retention::hourly_path(&dir, "app");
        let content = std::fs::read_to_string(path).unwrap();
        assert!(content.contains("[info] [test] persist-now"));
        drop(sink);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn writer_ack_means_error_is_persisted() {
        let dir = test_log_dir("writer");
        std::fs::create_dir_all(&dir).unwrap();
        let (tx, rx) = mpsc::sync_channel(8);
        let writer =
            std::thread::spawn(move || writer_loop(rx, crate::log_retention::CLEANUP_INTERVAL));

        let (configure_tx, configure_rx) = mpsc::channel();
        tx.send(WriterMessage::Configure(dir.clone(), configure_tx))
            .unwrap();
        configure_rx.recv_timeout(PERSIST_ACK_TIMEOUT).unwrap();

        let (entry_tx, entry_rx) = mpsc::channel();
        tx.send(WriterMessage::Entry(
            LogEntry {
                id: 1,
                ts_ms: now_ms(),
                level: LogLevel::Error,
                target: "test".into(),
                message: "persist-before-ack".into(),
            },
            Some(entry_tx),
        ))
        .unwrap();
        entry_rx.recv_timeout(PERSIST_ACK_TIMEOUT).unwrap();

        let path = crate::log_retention::hourly_path(&dir, "app");
        let content = std::fs::read_to_string(path).unwrap();
        assert!(content.contains("[error] [test] persist-before-ack"));
        drop(tx);
        writer.join().unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn idle_writer_prunes_expired_logs_without_a_new_entry() {
        let dir = test_log_dir("idle-pruning");
        std::fs::create_dir(&dir).unwrap();
        let path = crate::log_retention::hourly_path_for(&dir, "app", 1);
        let (tx, rx) = mpsc::sync_channel(1);
        let writer = std::thread::spawn(move || writer_loop(rx, Duration::from_millis(20)));
        let (ack_tx, ack_rx) = mpsc::channel();
        tx.send(WriterMessage::Configure(dir.clone(), ack_tx))
            .unwrap();
        ack_rx.recv_timeout(PERSIST_ACK_TIMEOUT).unwrap();

        File::create(&path)
            .unwrap()
            .set_times(std::fs::FileTimes::new().set_modified(
                SystemTime::now()
                    - Duration::from_secs((crate::log_retention::RETENTION_HOURS + 1) * 3600),
            ))
            .unwrap();
        let deadline = Instant::now() + PERSIST_ACK_TIMEOUT;
        while path.exists() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        drop(tx);
        writer.join().unwrap();
        assert!(!path.exists());
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn clear_files_removes_only_internal_app_logs() {
        let dir = test_log_dir("clear");
        std::fs::create_dir_all(&dir).unwrap();
        let mut sink = LogSink::new();
        sink.configure(dir.clone());
        sink.persist_entry(&LogEntry {
            id: 1,
            ts_ms: now_ms(),
            level: LogLevel::Info,
            target: "test".into(),
            message: "before-clear".into(),
        });
        let app_path = crate::log_retention::hourly_path(&dir, "app");
        let core_path = crate::log_retention::hourly_path(&dir, "sing-box");
        let panic_path = dir.join("panic.log");
        File::create(&core_path).unwrap();
        File::create(&panic_path).unwrap();

        sink.clear_app_files().unwrap();

        assert!(!app_path.exists());
        assert!(core_path.exists());
        assert!(panic_path.exists());
        let _ = std::fs::remove_dir_all(dir);
    }
}
