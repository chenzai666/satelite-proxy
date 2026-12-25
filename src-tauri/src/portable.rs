//! Storage paths for portable and installed clients.
//!
//! When the marker file `portable.flag` sits next to the running exe, the exe
//! directory becomes the data root: `data/store.json`, `config/`, `bin/`
//! (staged cores), `logs/`, `mihomo/`, `remote-rule-sets/` and the WebView2
//! profile (`webview/`) all live next to the exe instead of the OS app-data
//! dir — extract-and-run, nothing is written to `%APPDATA%`.
//!
//! Windows installers use their mounted `profile/` as the application data
//! root. The initial window and tray recreation both use its `webview/`.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use tauri::{utils::config::WindowConfig, AppHandle, Manager, Runtime};

/// Marker file that enables portable mode when present next to the exe.
pub const MARKER_FILE: &str = "portable.flag";

static PORTABLE_ROOT: OnceLock<Option<PathBuf>> = OnceLock::new();

/// Pure marker check: `Some(exe_dir)` when `exe_dir/portable.flag` exists.
fn detect_in(exe_dir: &Path) -> Option<PathBuf> {
    if exe_dir.join(MARKER_FILE).is_file() {
        Some(exe_dir.to_path_buf())
    } else {
        None
    }
}

fn detect() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(Path::to_path_buf))
        .and_then(|dir| detect_in(&dir))
}

/// Portable root (the exe directory) when the marker is present.
pub fn root() -> Option<&'static Path> {
    PORTABLE_ROOT.get_or_init(detect).as_deref()
}

pub fn is_portable() -> bool {
    root().is_some()
}

/// Portable data root: the exe directory itself (no extra nesting — keeps the
/// `<app_data>/data/…` sub-layout, `config/`, `bin/`, `logs/`, `mihomo/` and
/// the config-relative mihomo home derivation in `core/kind.rs` intact).
#[cfg(windows)]
pub fn app_data_dir() -> Option<PathBuf> {
    root().map(Path::to_path_buf)
}

fn active_root() -> Option<&'static Path> {
    let root = root();
    #[cfg(windows)]
    let root = root.or_else(crate::install_storage::mounted_profile);
    root
}

/// Application data root after startup has mounted any installed profile.
pub fn resolve_app_data_dir<R: Runtime>(app: &AppHandle<R>) -> tauri::Result<PathBuf> {
    match active_root() {
        Some(dir) => Ok(dir.to_path_buf()),
        None => app.path().app_data_dir(),
    }
}

fn webview_data_dir_in(root: &Path) -> PathBuf {
    root.join("webview")
}

/// WebView user-data folder when storage is redirected beside the executable.
pub fn webview_data_dir() -> Option<PathBuf> {
    active_root().map(webview_data_dir_in)
}

/// Tauri creates config windows before setup. Defer them on Windows so the
/// installed profile can be mounted first, and in portable mode so both
/// window creation paths use the same data directory.
pub fn defer_config_windows<R: Runtime>(context: &mut tauri::Context<R>) -> Vec<WindowConfig> {
    if !cfg!(windows) && !is_portable() {
        return Vec::new();
    }
    context
        .config_mut()
        .app
        .windows
        .iter_mut()
        .filter(|window| window.create)
        .map(|window| {
            let deferred = window.clone();
            window.create = false;
            deferred
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_root(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "satelite-portable-{tag}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ))
    }

    #[test]
    fn detects_marker_next_to_exe_dir() {
        let root = temp_root("marker");
        std::fs::create_dir_all(&root).expect("create temp dir");
        assert_eq!(detect_in(&root), None, "no marker -> not portable");

        std::fs::write(root.join(MARKER_FILE), b"").expect("write marker");
        assert_eq!(detect_in(&root), Some(root.clone()));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn marker_must_be_a_file_not_a_directory() {
        let root = temp_root("dir-marker");
        std::fs::create_dir_all(root.join(MARKER_FILE)).expect("create marker dir");
        assert_eq!(detect_in(&root), None);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn webview_data_dir_sits_next_to_exe() {
        let root = Path::new("X:/Satelite-Portable");
        assert_eq!(webview_data_dir_in(root), root.join("webview"));
    }
}
