mod assets;
mod download;
#[cfg(target_os = "windows")]
pub(crate) mod elevate;
#[cfg(target_os = "windows")]
pub(crate) mod job;
pub mod kind;
#[cfg(target_os = "macos")]
mod macos_auth;
#[cfg(target_os = "macos")]
pub mod macos_net;
pub mod manager;
mod memory;
mod paths;
mod update;
pub mod system_proxy;

pub use assets::ensure_geodata;
#[cfg(target_os = "windows")]
pub use assets::ensure_libcronet;
#[cfg(target_os = "windows")]
pub use assets::ensure_wintun;
pub use assets::prefetch_runtime_assets;
pub use assets::{download_missing_geodata, geodata_state};
pub use assets::{download_missing_mihomo_geodata, ensure_mihomo_geodata, mihomo_geodata_state};
pub use kind::CoreKind;
pub use memory::read_process_rss_bytes;

#[cfg(all(windows, feature = "flutter-preview"))]
pub(crate) use download::preview_download_http_client;
pub use download::{
    download_latest_core, download_latest_core_with_progress, fetch_latest_app_tag,
    fetch_latest_app_tag_via_redirect, fetch_latest_flutter_preview_tag,
    fetch_latest_prerelease_with_proxy, fetch_latest_release_with_proxy, CoreDownloadProgress,
    CoreDownloadResult, LatestReleaseInfo,
};
#[cfg(test)]
pub use paths::find_bundled_core;
pub use paths::{
    active_core_version, bundled_core_version, detect_platform, inspect_core_bin,
    reset_core_to_bundled, resolve_core_bin, CoreSource,
};
