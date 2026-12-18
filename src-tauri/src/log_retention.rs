//! Shared hourly log naming and bounded retention.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const RETENTION_DAYS: u64 = 7;
pub const RETENTION_HOURS: u64 = RETENTION_DAYS * 24;
pub const MAX_TOTAL_BYTES: u64 = 1024 * 1024 * 1024;
pub const APP_ACTIVE_MAX_BYTES: u64 = 64 * 1024 * 1024;
const CORE_LOG_PREFIXES: [&str; 3] = ["sing-box", "xray", "mihomo"];
pub const CORE_ACTIVE_MAX_BYTES: u64 =
    (MAX_TOTAL_BYTES - APP_ACTIVE_MAX_BYTES) / CORE_LOG_PREFIXES.len() as u64;
pub const CLEANUP_INTERVAL: Duration = Duration::from_secs(3600);
pub const CLEANUP_WRITE_BYTES: u64 = 1024 * 1024;
const CLEANUP_HEADROOM_BYTES: u64 = CLEANUP_WRITE_BYTES * (1 + CORE_LOG_PREFIXES.len() as u64);
static CLEANUP_LOCK: Mutex<()> = Mutex::new(());

pub fn current_hour() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs() / 3600)
        .unwrap_or(0)
}

pub fn hourly_path(dir: &Path, prefix: &str) -> PathBuf {
    hourly_path_for(dir, prefix, current_hour())
}

pub fn hourly_path_for(dir: &Path, prefix: &str, hour: u64) -> PathBuf {
    dir.join(format!("{prefix}-{hour:010}.log"))
}

pub fn hourly_log_number(name: &str, prefix: &str) -> Option<u64> {
    let digits = name
        .strip_prefix(prefix)?
        .strip_prefix('-')?
        .strip_suffix(".log")?;
    if digits.len() < 10 || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

/// Prune Satelite logs older than seven days, then the oldest files under the
/// 1 GiB budget. Leave room for concurrent writers between size checks.
pub fn cleanup_current_hour(dir: &Path) -> std::io::Result<()> {
    let _guard = CLEANUP_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let now = SystemTime::now();
    let hour = now.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() / 3600;
    let active =
        ["app", "sing-box", "xray", "mihomo"].map(|prefix| hourly_path_for(dir, prefix, hour));
    cleanup_with_limits(
        dir,
        &active.each_ref().map(PathBuf::as_path),
        now,
        Duration::from_secs(RETENTION_HOURS * 3600),
        MAX_TOTAL_BYTES - CLEANUP_HEADROOM_BYTES,
    )
}

fn cleanup_with_limits(
    dir: &Path,
    protected: &[&Path],
    now: SystemTime,
    max_age: Duration,
    max_total_bytes: u64,
) -> std::io::Result<()> {
    let mut files = Vec::new();

    for entry in match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    } {
        let Ok(entry) = entry else { continue };
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if name != "panic.log"
            && hourly_log_number(name, "app").is_none()
            && CORE_LOG_PREFIXES
                .iter()
                .all(|prefix| hourly_log_number(name, prefix).is_none())
        {
            continue;
        }
        if !entry.file_type().is_ok_and(|kind| kind.is_file()) {
            continue;
        }
        let path = entry.path();
        let Ok(metadata) = entry.metadata() else {
            continue;
        };
        if !metadata.is_file() {
            continue;
        }
        let modified = metadata.modified().unwrap_or(UNIX_EPOCH);
        let is_protected = protected.iter().any(|active| path == *active);
        if !is_protected
            && now
                .duration_since(modified)
                .map(|age| age > max_age)
                .unwrap_or(false)
            && fs::remove_file(&path).is_ok()
        {
            continue;
        }
        files.push((path, metadata.len(), modified, is_protected));
    }

    let mut total: u64 = files.iter().map(|(_, len, _, _)| *len).sum();
    if total <= max_total_bytes {
        return Ok(());
    }
    files.sort_by_key(|(_, _, modified, _)| *modified);
    for (path, len, _, is_protected) in files {
        if total <= max_total_bytes {
            break;
        }
        if is_protected {
            continue;
        }
        if fs::remove_file(path).is_ok() {
            total = total.saturating_sub(len);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::{File, FileTimes};

    #[test]
    fn hourly_names_are_stable_within_an_hour() {
        let dir = Path::new("logs");
        assert_eq!(hourly_path(dir, "app"), hourly_path(dir, "app"));
        assert!(hourly_path(dir, "app")
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("app-"));
    }

    #[test]
    fn cleanup_never_removes_active_file() {
        let dir = std::env::temp_dir().join(format!(
            "satelite-log-retention-{}-{}",
            std::process::id(),
            current_hour()
        ));
        fs::create_dir_all(&dir).unwrap();
        let active = hourly_path(&dir, "mihomo");
        File::create(&active)
            .unwrap()
            .set_len(MAX_TOTAL_BYTES + 1)
            .unwrap();

        cleanup_current_hour(&dir).unwrap();

        assert!(active.exists());
        let _ = fs::remove_file(active);
        let _ = fs::remove_dir(dir);
    }

    #[test]
    fn cleanup_removes_files_older_than_retention_window() {
        let dir = test_dir("age");
        fs::create_dir_all(&dir).unwrap();
        let old = hourly_path_for(&dir, "app", 1);
        let fresh = hourly_path_for(&dir, "xray", 2);
        let unrelated = dir.join("user-backup.log");
        let now = SystemTime::now();
        let retention = Duration::from_secs(RETENTION_HOURS * 3600);
        let expired = FileTimes::new().set_modified(now - retention - Duration::from_secs(60));
        File::create(&old).unwrap().set_times(expired).unwrap();
        File::create(&unrelated)
            .unwrap()
            .set_times(expired)
            .unwrap();
        File::create(&fresh)
            .unwrap()
            .set_times(FileTimes::new().set_modified(now - retention + Duration::from_secs(60)))
            .unwrap();
        cleanup_with_limits(&dir, &[], now, retention, u64::MAX).unwrap();
        assert!(!old.exists());
        assert!(fresh.exists());
        assert!(unrelated.exists());
        fs::remove_file(&fresh).unwrap();
        fs::remove_file(&unrelated).unwrap();
        fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn cleanup_evicts_oldest_files_until_under_size_limit() {
        let dir = test_dir("size");
        fs::create_dir_all(&dir).unwrap();
        let oldest = hourly_path_for(&dir, "app", 1);
        let middle = hourly_path_for(&dir, "sing-box", 2);
        let newest = hourly_path_for(&dir, "mihomo", 3);
        File::create(&oldest).unwrap().set_len(8).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        File::create(&middle).unwrap().set_len(8).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        File::create(&newest).unwrap().set_len(8).unwrap();
        cleanup_with_limits(&dir, &[], SystemTime::now(), Duration::from_secs(3600), 16).unwrap();
        assert!(!oldest.exists());
        assert!(middle.exists());
        assert!(newest.exists());
        let _ = fs::remove_dir_all(dir);
    }

    fn test_dir(label: &str) -> PathBuf {
        dir_for_test(label, current_hour())
    }

    fn dir_for_test(label: &str, suffix: u64) -> PathBuf {
        std::env::temp_dir().join(format!(
            "satelite-log-retention-{label}-{}-{suffix}",
            std::process::id()
        ))
    }
}
