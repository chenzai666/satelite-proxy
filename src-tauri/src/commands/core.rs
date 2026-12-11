use crate::core::{
    active_core_version, bundled_core_version, detect_platform, download_latest_core_with_progress,
    fetch_latest_app_tag, fetch_latest_app_tag_via_redirect, fetch_latest_flutter_preview_tag,
    fetch_latest_prerelease_with_proxy, fetch_latest_release_with_proxy, inspect_core_bin,
    CoreDownloadProgress, CoreDownloadResult, CoreKind, CoreSource,
};
use crate::error::AppError;
use crate::state::AppState;
use serde::Serialize;
use std::path::Path;
use tauri::{AppHandle, Emitter, Manager, State};

const CORE_DOWNLOAD_EVENT: &str = "core-download-progress";

fn parse_kind(raw: Option<String>) -> CoreKind {
    CoreKind::parse(raw.as_deref().unwrap_or("singbox"))
}

#[derive(Debug, Serialize)]
pub struct CoreInfo {
    /// `singbox` | `xray`
    pub kind: String,
    pub name: String,
    pub installed: bool,
    pub version: Option<String>,
    pub path: Option<String>,
    pub platform: String,
    /// Filled only when check_update=true (network). Otherwise null for instant UI.
    pub latest_version: Option<String>,
    /// Newest opt-in pre-release, currently surfaced only for Xray.
    pub latest_prerelease_version: Option<String>,
    pub update_available: bool,
    pub prerelease_update_available: bool,
    /// `bundled` | `downloaded` | `missing`
    pub source: String,
    pub bundled_version: Option<String>,
    /// 固定的出厂版本；未内置的核心恢复出厂时按此版本重新下载。
    pub factory_version: Option<String>,
    /// Unix seconds, from the installed binary's mtime — "last installed"
    /// on the core card. `None` when nothing is installed or mtime is
    /// unreadable.
    pub installed_at: Option<i64>,
}

/// Local core status only (no network). Prefer this for page load.
#[tauri::command(async)]
pub fn get_core_info(
    app: AppHandle,
    state: State<'_, AppState>,
    kind: Option<String>,
) -> Result<CoreInfo, String> {
    let resource_dir = app.path().resource_dir().ok();
    get_core_info_for_state(&state, resource_dir.as_deref(), parse_kind(kind))
}

pub(crate) fn get_core_info_for_state(
    state: &AppState,
    res: Option<&Path>,
    kind: CoreKind,
) -> Result<CoreInfo, String> {
    let platform = detect_platform().map_err(|e| e.to_string())?;
    let (path, source) = inspect_core_bin(&state.app_data_dir, res, kind);
    // Metadata-only inspection: do not stage/copy the bundled core during page load.
    let version = active_core_version(&state.app_data_dir, res, kind);
    let bundled_version = bundled_core_version(res, kind);
    // "Last installed" = the binary's mtime — set whenever it's written
    // (download, factory reset, or first-run staging of the bundled copy).
    // No separate persisted timestamp needed.
    let installed_at = path.as_deref().and_then(core_bin_mtime);

    Ok(CoreInfo {
        kind: kind.as_str().into(),
        name: kind.display_name().into(),
        installed: path.is_some(),
        version,
        path: path.map(|p| p.display().to_string()),
        platform: platform.asset_suffix_for(kind).to_string(),
        latest_version: None,
        latest_prerelease_version: None,
        update_available: false,
        prerelease_update_available: false,
        source: match source {
            CoreSource::Bundled => "bundled".into(),
            CoreSource::Downloaded => "downloaded".into(),
            CoreSource::Missing => "missing".into(),
        },
        bundled_version,
        factory_version: Some(kind.fallback_version().into()),
        installed_at,
    })
}

/// Binary mtime as unix seconds — best-effort, `None` on any metadata error.
fn core_bin_mtime(path: &std::path::Path) -> Option<i64> {
    let modified = std::fs::metadata(path).ok()?.modified().ok()?;
    let secs = modified
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    i64::try_from(secs).ok()
}

/// Remote latest version only (network). Call after local info is shown.
#[tauri::command]
pub async fn check_core_update(
    state: State<'_, AppState>,
    kind: Option<String>,
    local_version: Option<String>,
) -> Result<CoreUpdateInfo, String> {
    check_core_update_for_state(&state, parse_kind(kind), local_version).await
}

pub(crate) async fn check_core_update_for_state(
    state: &AppState,
    kind: CoreKind,
    local_version: Option<String>,
) -> Result<CoreUpdateInfo, String> {
    let proxy_url = current_download_proxy(state)?;
    let latest = fetch_latest_release_with_proxy(kind, proxy_url.as_deref())
        .await
        .map_err(|e| e.to_string())?;
    // Xray's newer upstream builds are currently marked `prerelease` by
    // GitHub. They must remain opt-in, but the UI needs to show them instead
    // of labelling the stable endpoint as the absolute latest version.
    // A preview lookup must never hide a successful stable-channel result.
    // GitHub's release-list endpoint can be rate-limited independently from
    // `/releases/latest`; stable updates remain usable if the optional
    // preview channel is temporarily unavailable.
    let preview = match fetch_latest_prerelease_with_proxy(kind, proxy_url.as_deref()).await {
        Ok(preview) => preview,
        Err(error) => {
            crate::app_log::warn(
                "core_download",
                format!("{} preview check unavailable: {error}", kind.display_name()),
            );
            None
        }
    };
    let update_available = match &local_version {
        Some(local) => is_newer_version(&latest.version, local),
        None => true,
    };
    let prerelease_update_available =
        preview
            .as_ref()
            .is_some_and(|release| match &local_version {
                Some(local) => is_newer_version(&release.version, local),
                None => true,
            });
    Ok(CoreUpdateInfo {
        kind: kind.as_str().into(),
        latest_version: latest.version,
        latest_prerelease_version: preview.map(|release| release.version),
        update_available,
        prerelease_update_available,
        asset_name: latest.asset_name,
        size: latest.size,
    })
}

#[derive(Debug, Serialize)]
pub struct CoreUpdateInfo {
    pub kind: String,
    pub latest_version: String,
    pub latest_prerelease_version: Option<String>,
    pub update_available: bool,
    pub prerelease_update_available: bool,
    pub asset_name: String,
    pub size: u64,
}

#[derive(Debug, Serialize)]
pub struct AppUpdateInfo {
    pub current_version: String,
    pub latest_version: String,
    pub update_available: bool,
    /// True when served from the local cache without touching the network.
    pub cached: bool,
    /// Unix seconds of the underlying check (cached or fresh).
    pub checked_at: Option<u64>,
}

/// Side-car cache for app update checks. Auto checks must not hammer GitHub
/// (unauthenticated api.github.com allows 60 req/h per IP — trivially
/// exhausted behind shared NAT/proxy exits), so results are cached and
/// failures back off instead of retrying on every page open.
#[derive(Debug, Default, Clone, Serialize, serde::Deserialize)]
struct AppUpdateCache {
    /// Repository that produced this cache. Missing on pre-1.0.16 caches.
    source: Option<String>,
    latest_version: Option<String>,
    /// Unix seconds of the last successful network check.
    checked_at: Option<u64>,
    /// Earliest unix seconds the next auto check may run (failure backoff).
    next_try_at: u64,
}

const APP_UPDATE_CACHE_FILE: &str = "update_cache.json";
const APP_UPDATE_SOURCE: &str = "chenzai666/satelite-proxy";
const FLUTTER_APP_UPDATE_SOURCE: &str = "chenzai666/satelite-proxy:flutter-preview";
/// Fresh window for an auto (non-forced) check result.
const APP_UPDATE_TTL_SECS: u64 = 6 * 3600;
/// After a failed network check, auto checks back off this long.
const APP_UPDATE_FAILURE_BACKOFF_SECS: u64 = 10 * 60;

#[derive(Debug, Serialize)]
pub(crate) struct FlutterAppUpdateInfo {
    pub current_version: String,
    pub latest_version: String,
    pub update_available: bool,
    pub cached: bool,
    pub checked_at: Option<u64>,
    pub release_url: String,
    pub platform: String,
}

fn load_update_cache_for_source(state: &AppState, expected_source: &str) -> AppUpdateCache {
    std::fs::read(state.app_data_dir.join(APP_UPDATE_CACHE_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<AppUpdateCache>(&bytes).ok())
        .filter(|cache| cache.source.as_deref() == Some(expected_source))
        .unwrap_or_default()
}

fn load_app_update_cache(state: &AppState) -> AppUpdateCache {
    load_update_cache_for_source(state, APP_UPDATE_SOURCE)
}

#[cfg(test)]
fn cache_for_current_source(cache: AppUpdateCache) -> AppUpdateCache {
    if cache.source.as_deref() == Some(APP_UPDATE_SOURCE) {
        cache
    } else {
        AppUpdateCache::default()
    }
}

fn store_app_update_cache(state: &AppState, cache: &AppUpdateCache) {
    if let Ok(json) = serde_json::to_vec(cache) {
        let _ = std::fs::write(state.app_data_dir.join(APP_UPDATE_CACHE_FILE), json);
    }
}

fn flutter_preview_release_url(version: &str) -> String {
    format!(
        "https://github.com/chenzai666/satelite-proxy/releases/tag/flutter-preview-v{}",
        version.trim().trim_start_matches('v')
    )
}

fn flutter_preview_platform() -> String {
    detect_platform()
        .map(|platform| platform.asset_suffix_for(CoreKind::SingBox).to_string())
        .unwrap_or_else(|_| std::env::consts::OS.to_string())
}

fn build_flutter_app_update_info(
    current: &str,
    latest: &str,
    checked_at: Option<u64>,
    cached: bool,
) -> FlutterAppUpdateInfo {
    let latest_clean = latest.trim().trim_start_matches('v').to_string();
    let current_clean = current.trim().trim_start_matches('v').to_string();
    FlutterAppUpdateInfo {
        update_available: is_newer_version(&latest_clean, &current_clean),
        release_url: flutter_preview_release_url(&latest_clean),
        current_version: current_clean,
        latest_version: latest_clean,
        cached,
        checked_at,
        platform: flutter_preview_platform(),
    }
}

pub(crate) fn cached_flutter_preview_update(state: &AppState) -> Option<serde_json::Value> {
    let cache = load_update_cache_for_source(state, FLUTTER_APP_UPDATE_SOURCE);
    let version = cache.latest_version?;
    let clean = version.trim().trim_start_matches('v');
    Some(serde_json::json!({
        "latest_version": clean,
        "checked_at": cache.checked_at,
        "release_url": flutter_preview_release_url(clean),
    }))
}

pub(crate) async fn check_flutter_preview_update_for_state(
    state: &AppState,
    current: &str,
    force: bool,
) -> Result<FlutterAppUpdateInfo, String> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let cache = load_update_cache_for_source(state, FLUTTER_APP_UPDATE_SOURCE);

    if !force {
        if let (Some(version), Some(checked_at)) = (&cache.latest_version, cache.checked_at) {
            let fresh = now.saturating_sub(checked_at) < APP_UPDATE_TTL_SECS;
            let backoff_hold = now < cache.next_try_at;
            if fresh || backoff_hold {
                return Ok(build_flutter_app_update_info(
                    current,
                    version,
                    Some(checked_at),
                    true,
                ));
            }
        }
    }

    let proxy_url = current_download_proxy(state)?;
    match fetch_latest_flutter_preview_tag(proxy_url.as_deref()).await {
        Ok(version) => {
            store_app_update_cache(
                state,
                &AppUpdateCache {
                    source: Some(FLUTTER_APP_UPDATE_SOURCE.into()),
                    latest_version: Some(version.clone()),
                    checked_at: Some(now),
                    next_try_at: 0,
                },
            );
            Ok(build_flutter_app_update_info(
                current,
                &version,
                Some(now),
                false,
            ))
        }
        Err(error) => {
            if let (Some(version), Some(checked_at)) = (&cache.latest_version, cache.checked_at) {
                store_app_update_cache(
                    state,
                    &AppUpdateCache {
                        source: Some(FLUTTER_APP_UPDATE_SOURCE.into()),
                        latest_version: Some(version.clone()),
                        checked_at: Some(checked_at),
                        next_try_at: now + APP_UPDATE_FAILURE_BACKOFF_SECS,
                    },
                );
                Ok(build_flutter_app_update_info(
                    current,
                    version,
                    Some(checked_at),
                    true,
                ))
            } else {
                Err(error.to_string())
            }
        }
    }
}

/// Latest app release from GitHub, for the Settings version tab. Routing
/// matches the core check (running mixed-port proxy when the core is up),
/// but the tag itself is read from the `releases/latest` page redirect first
/// — website budget, no API quota — with the REST API as fallback.
///
/// `force` (manual "check for updates") bypasses the cache; auto checks on
/// tab open serve a fresh (< 6h) or backoff-held cached result instead.
#[tauri::command]
pub async fn check_app_update(
    app: AppHandle,
    state: State<'_, AppState>,
    force: Option<bool>,
) -> Result<AppUpdateInfo, String> {
    let current = app.package_info().version.to_string();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let cache = load_app_update_cache(&state);
    let force = force.unwrap_or(false);

    if !force {
        if let (Some(version), Some(checked_at)) = (&cache.latest_version, cache.checked_at) {
            let fresh = now.saturating_sub(checked_at) < APP_UPDATE_TTL_SECS;
            let backoff_hold = now < cache.next_try_at;
            if fresh || backoff_hold {
                return Ok(app_update_info(&current, version, Some(checked_at), true));
            }
        }
    }

    let proxy_url = current_download_proxy(&state)?;
    let fetched = match fetch_latest_app_tag_via_redirect(proxy_url.as_deref()).await {
        Ok(tag) => Ok(tag),
        Err(redirect_err) => fetch_latest_app_tag(proxy_url.as_deref())
            .await
            .map_err(|api_err| AppError::Core(format!("{redirect_err}; api fallback: {api_err}"))),
    };

    match fetched {
        Ok(version) => {
            store_app_update_cache(
                &state,
                &AppUpdateCache {
                    source: Some(APP_UPDATE_SOURCE.into()),
                    latest_version: Some(version.clone()),
                    checked_at: Some(now),
                    next_try_at: 0,
                },
            );
            Ok(app_update_info(&current, &version, Some(now), false))
        }
        Err(error) => {
            // Network failed: serve the stale cache when we have one and push
            // the next auto attempt out rather than retrying on every open.
            if let (Some(version), Some(checked_at)) = (&cache.latest_version, cache.checked_at) {
                store_app_update_cache(
                    &state,
                    &AppUpdateCache {
                        source: Some(APP_UPDATE_SOURCE.into()),
                        latest_version: Some(version.clone()),
                        checked_at: Some(checked_at),
                        next_try_at: now + APP_UPDATE_FAILURE_BACKOFF_SECS,
                    },
                );
                Ok(app_update_info(&current, version, Some(checked_at), true))
            } else {
                Err(error.to_string())
            }
        }
    }
}

fn app_update_info(
    current: &str,
    latest: &str,
    checked_at: Option<u64>,
    cached: bool,
) -> AppUpdateInfo {
    AppUpdateInfo {
        current_version: current.to_string(),
        // Tags are normalized with a `v` prefix internally; strip it so the
        // latest reads like the package version next to it (1.0.9, not v1.0.9).
        latest_version: latest.trim_start_matches('v').to_string(),
        update_available: is_newer_version(latest, current),
        cached,
        checked_at,
    }
}

#[tauri::command]
pub async fn download_core(
    app: AppHandle,
    state: State<'_, AppState>,
    kind: Option<String>,
    tag: Option<String>,
) -> Result<CoreDownloadResult, String> {
    let progress_app = app.clone();
    download_core_for_state(
        &state,
        app.path().resource_dir().ok().as_deref(),
        parse_kind(kind),
        tag,
        move |progress| {
            let _ = progress_app.emit(CORE_DOWNLOAD_EVENT, progress);
        },
    )
    .await
}

pub(crate) async fn download_core_for_state(
    state: &AppState,
    resource_dir: Option<&Path>,
    kind: CoreKind,
    tag: Option<String>,
    progress: impl Fn(CoreDownloadProgress) + Send + Sync + 'static,
) -> Result<CoreDownloadResult, String> {
    let proxy_url = current_download_proxy(state)?;
    let progress = std::sync::Arc::new(progress);
    let binary_progress = progress.clone();
    let result = download_latest_core_with_progress(
        kind,
        &state.app_data_dir,
        tag,
        proxy_url.clone(),
        move |event| binary_progress(event),
    )
    .await
    .map_err(|e| e.to_string())?;

    // The binary is installed — eagerly fetch its runtime assets (geodata,
    // wintun) through the same download proxy, so the first start doesn't
    // discover-and-download them while holding the store/runtime locks
    // (AGENTS.md §9.22). Failures are warnings; startup ensure_* still run
    // as the fallback.
    progress(CoreDownloadProgress {
        kind: kind.as_str().into(),
        stage: "assets",
        downloaded: 0,
        total: None,
        percent: None,
        via_proxy: proxy_url.is_some(),
    });
    let data_dir = state.app_data_dir.clone();
    let resource_dir = resource_dir.map(Path::to_path_buf);
    let warnings = tokio::task::spawn_blocking(move || {
        crate::core::prefetch_runtime_assets(
            kind,
            &data_dir,
            resource_dir.as_deref(),
            proxy_url.as_deref(),
        )
    })
    .await
    .unwrap_or_default();
    for warning in &warnings {
        crate::app_log::warn("core_assets", warning.clone());
    }

    Ok(result)
}

#[tauri::command]
pub async fn fetch_core_latest(
    state: State<'_, AppState>,
    kind: Option<String>,
) -> Result<crate::core::LatestReleaseInfo, String> {
    let kind = parse_kind(kind);
    let proxy_url = current_download_proxy(&state)?;
    fetch_latest_release_with_proxy(kind, proxy_url.as_deref())
        .await
        .map_err(|e| e.to_string())
}

/// Switch the active core (singbox | xray | mihomo). Restarts a running core so the
/// new core takes over the mixed port immediately.
#[tauri::command]
pub async fn set_core_type(
    app: AppHandle,
    kind: String,
) -> Result<crate::domain::AppSettings, String> {
    let parsed = checked_core_kind(&kind)?;
    let worker_app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let state = worker_app
            .try_state::<AppState>()
            .ok_or_else(|| "app state unavailable".to_string())?;
        let resource_dir = worker_app.path().resource_dir().ok();
        set_core_type_for_state(&state, resource_dir.as_deref(), parsed, || {
            crate::rule_apply::request_restart(worker_app.clone(), Vec::new());
        })
    })
    .await
    .map_err(|e| format!("core type switch task: {e}"))?
}

pub(crate) fn checked_core_kind(kind: &str) -> Result<CoreKind, String> {
    match kind.trim().to_ascii_lowercase().as_str() {
        "singbox" | "xray" | "mihomo" => Ok(CoreKind::parse(kind)),
        _ => Err("未知内核类型".into()),
    }
}

pub(crate) fn set_core_type_for_state(
    state: &AppState,
    resource_dir: Option<&Path>,
    parsed: CoreKind,
    rebuild: impl FnOnce(),
) -> Result<crate::domain::AppSettings, String> {
    let running = state.is_core_running();
    if running {
        crate::core_selection::ensure_core_present(&state.app_data_dir, resource_dir, parsed)
            .map_err(|e| e.to_string())?;
    }
    if parsed == CoreKind::Mihomo
        && !crate::core::mihomo_geodata_state(&state.app_data_dir)
            .iter()
            .all(|(_, file)| file.present)
    {
        let proxy_url = current_download_proxy(state)?;
        crate::app_log::info("geodata", "preparing mihomo geodata before core switch");
        crate::core::ensure_mihomo_geodata(&state.app_data_dir, resource_dir, proxy_url.as_deref())
            .map_err(|error| error.to_string())?;
    }
    let settings = state
        .with_store_mut(|store| {
            store.settings.core_type = parsed.as_str().to_string();
            store.settings.preferred_core_type = Some(parsed.as_str().to_string());
            // Multi-core mode hangs off the sing-box config: switching to
            // another core auto-disables it (the running sidecar stops
            // with the restart below). Protocol pins are kept, so
            // switching back only needs the switch re-flipped.
            store.settings.enforce_multi_core_scope();
            if parsed == crate::core::CoreKind::Mihomo
                && store
                    .subscriptions
                    .iter()
                    .any(|s| s.enabled && store.mihomo_template_subscriptions.contains(&s.id))
            {
                store.settings.auto_select = crate::domain::AutoSelectMode::Off;
            }
            Ok(store.settings.clone())
        })
        .map_err(|e| e.to_string())?;
    if running {
        rebuild();
    }
    Ok(settings)
}

/// Restore a downloaded core to the copy bundled with the installer. Only a
/// running core of the same kind is restarted; restoring an inactive core
/// must not interrupt the currently active proxy.
#[tauri::command(async)]
pub async fn reset_core_to_bundled(
    app: AppHandle,
    state: State<'_, AppState>,
    kind: Option<String>,
) -> Result<(), String> {
    let kind = parse_kind(kind);
    let app_data_dir = state.app_data_dir.clone();
    let resource_dir = app.path().resource_dir().ok();
    let worker_app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        restore_bundled_core(&app_data_dir, resource_dir.as_deref(), kind)?;
        let state = worker_app
            .try_state::<AppState>()
            .ok_or_else(|| "app state unavailable".to_string())?;
        rebuild_restored_core(&state, kind, || {
            crate::rule_apply::request_restart(worker_app.clone(), Vec::new());
        });
        Ok(())
    })
    .await
    .map_err(|error| format!("core reset task: {error}"))?
}

pub(crate) fn restore_bundled_core(
    data_dir: &Path,
    resource_dir: Option<&Path>,
    kind: CoreKind,
) -> Result<(), String> {
    crate::core::reset_core_to_bundled(data_dir, resource_dir, kind)
        .map_err(|error| error.to_string())
}

pub(crate) fn rebuild_restored_core(state: &AppState, kind: CoreKind, rebuild: impl FnOnce()) {
    let active_kind = state
        .with_store(|store| Ok(store.settings.core_type.clone()))
        .unwrap_or_else(|_| "singbox".into());
    if active_kind == kind.as_str() && state.is_core_running() {
        rebuild();
    }
}

#[derive(Debug, Serialize)]
pub struct GeodataFileInfo {
    pub present: bool,
    pub bytes: u64,
    pub modified_at: Option<u64>,
}

#[derive(Debug, Serialize)]
pub struct GeodataInfo {
    pub geosite: GeodataFileInfo,
    pub geoip: GeodataFileInfo,
}

/// Geodata state for the kernel-mode Rules card. `kind` selects the pair:
/// `xray` (default — Loyalsoldier .dat in `bin/`) or `mihomo` (MetaCubeX
/// Country.mmdb + mrs geosite.dat in the mihomo home dir). `force` re-downloads
/// first (routed via the running proxy when the core is up — same policy as
/// core downloads).
#[tauri::command]
pub async fn refresh_geodata(
    state: State<'_, AppState>,
    force: Option<bool>,
    kind: Option<String>,
) -> Result<GeodataInfo, String> {
    let kind = crate::core::CoreKind::parse(kind.as_deref().unwrap_or("xray"));
    refresh_geodata_for_state(&state, kind, force.unwrap_or(false)).await
}

pub(crate) async fn refresh_geodata_for_state(
    state: &AppState,
    kind: CoreKind,
    force: bool,
) -> Result<GeodataInfo, String> {
    let proxy_url = if force {
        current_download_proxy(state)?
    } else {
        None
    };
    let app_data_dir = state.app_data_dir.clone();
    if force {
        match kind {
            crate::core::CoreKind::Mihomo => {
                tokio::task::spawn_blocking(move || {
                    crate::core::download_missing_mihomo_geodata(
                        &app_data_dir,
                        proxy_url.as_deref(),
                        true,
                    )
                })
                .await
                .map_err(|e| format!("geodata task: {e}"))?
                .map_err(|e| e.to_string())?;
            }
            _ => {
                tokio::task::spawn_blocking(move || {
                    crate::core::download_missing_geodata(&app_data_dir, proxy_url.as_deref(), true)
                })
                .await
                .map_err(|e| format!("geodata task: {e}"))?
                .map_err(|e| e.to_string())?;
            }
        }
    }
    Ok(match kind {
        crate::core::CoreKind::Mihomo => mihomo_geodata_info(&state.app_data_dir),
        _ => geodata_info(&state.app_data_dir),
    })
}

fn geodata_info(app_data_dir: &std::path::Path) -> GeodataInfo {
    let states = crate::core::geodata_state(app_data_dir);
    let find = |name: &str| {
        states
            .iter()
            .find(|(file, _)| *file == name)
            .map(|(_, s)| GeodataFileInfo {
                present: s.present,
                bytes: s.bytes,
                modified_at: s.modified_at,
            })
            .unwrap_or(GeodataFileInfo {
                present: false,
                bytes: 0,
                modified_at: None,
            })
    };
    GeodataInfo {
        geosite: find("geosite.dat"),
        geoip: find("geoip.dat"),
    }
}

/// Same card shape for the mihomo pair (GeoSite.dat = .mrs, geoip =
/// Country.mmdb — file states are keyed by their on-disk names).
fn mihomo_geodata_info(app_data_dir: &std::path::Path) -> GeodataInfo {
    let states = crate::core::mihomo_geodata_state(app_data_dir);
    let find = |name: &str| {
        states
            .iter()
            .find(|(file, _)| *file == name)
            .map(|(_, s)| GeodataFileInfo {
                present: s.present,
                bytes: s.bytes,
                modified_at: s.modified_at,
            })
            .unwrap_or(GeodataFileInfo {
                present: false,
                bytes: 0,
                modified_at: None,
            })
    };
    GeodataInfo {
        geosite: find("GeoSite.dat"),
        geoip: find("Country.mmdb"),
    }
}

/// Absolute path of the running executable — the app's own install location,
/// shown on the version tab next to the kernel binary path.
#[tauri::command(async)]
pub fn get_app_install_path() -> Result<String, String> {
    std::env::current_exe()
        .map(|p| p.display().to_string())
        .map_err(|e| e.to_string())
}

/// Proxy to use for the download path, in priority order:
/// 1. The core's own mixed inbound, once it's actually running.
/// 2. Standard proxy env vars (`HTTPS_PROXY` etc.) — set on terminal-launched
///    or dev builds; GUI apps started from Finder/Dock don't inherit these.
/// 3. The OS's own proxy setting (macOS System Settings / Windows Internet
///    Settings), which GUI apps do see.
///
/// This only matters before the core has ever run (first install, or after
/// a core update wipes the binary) — otherwise there's no proxy loop yet to
/// route the download through, so falling straight to "no proxy" would send
/// GitHub traffic direct even when the user has one configured.
pub(crate) fn current_download_proxy(state: &AppState) -> Result<Option<String>, String> {
    if state.is_core_running() {
        let mixed_port = state
            .with_store(|store| Ok(store.settings.mixed_port))
            .map_err(|error| error.to_string())?;
        return Ok(Some(format!("http://127.0.0.1:{mixed_port}")));
    }
    if let Some(proxy) = crate::core::system_proxy::read_env_proxy() {
        return Ok(Some(proxy));
    }
    Ok(crate::core::system_proxy::read_system_proxy())
}

fn normalize_cmp(v: &str) -> String {
    v.trim().trim_start_matches('v').to_string()
}

/// Numeric semver-ish comparison: true only if `latest` is strictly newer
/// than `local` (not merely different) — e.g. a bundled core ahead of the
/// latest published release should not be flagged as "update available".
fn is_newer_version(latest: &str, local: &str) -> bool {
    parse_version(latest) > parse_version(local)
}

fn parse_version(v: &str) -> Vec<u32> {
    normalize_cmp(v)
        .split(['.', '-', '+'])
        .map(|part| part.parse::<u32>().unwrap_or(0))
        .collect()
}

/// The machine's LAN IPv4, for the dashboard's listen card.
///
/// Enumerate interfaces instead of using the UDP "connect" trick. Once TUN
/// mode owns the default route, that trick can return the TUN adapter address
/// (for example 172.19.0.1/198.18.0.1) rather than the actual LAN address.
/// Skip loopback and known TUN/TAP adapter names and return the first private
/// IPv4 address. `None` means no suitable LAN address was found.
#[tauri::command]
pub fn get_lan_ip() -> Option<String> {
    let ifaces = if_addrs::get_if_addrs().ok()?;
    ifaces.into_iter().find_map(|iface| {
        if is_virtual_interface(&iface.name) {
            return None;
        }
        match iface.ip() {
            std::net::IpAddr::V4(v4) if !v4.is_loopback() && v4.is_private() => {
                Some(v4.to_string())
            }
            _ => None,
        }
    })
}

fn is_virtual_interface(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    ["utun", "tun", "tap", "ppp", "meta", "wintun"]
        .iter()
        .any(|prefix| lower.starts_with(prefix))
}

#[cfg(test)]
mod tests {
    use super::{
        cache_for_current_source, is_newer_version, is_virtual_interface, AppUpdateCache,
        APP_UPDATE_SOURCE,
    };

    #[test]
    fn recognizes_known_tun_interface_names() {
        assert!(is_virtual_interface("utun7"));
        assert!(is_virtual_interface("tun0"));
        assert!(is_virtual_interface("Meta"));
        assert!(is_virtual_interface("wintun"));
    }

    #[test]
    fn does_not_flag_real_nics() {
        assert!(!is_virtual_interface("en0"));
        assert!(!is_virtual_interface("eth0"));
        assert!(!is_virtual_interface("Wi-Fi"));
    }

    #[test]
    fn update_cache_from_previous_repository_is_invalidated() {
        let old: AppUpdateCache = serde_json::from_str(
            r#"{"latest_version":"v1.0.9","checked_at":1787633447,"next_try_at":0}"#,
        )
        .unwrap();
        let migrated = cache_for_current_source(old);
        assert!(migrated.latest_version.is_none());
        assert!(migrated.checked_at.is_none());
    }

    #[test]
    fn update_cache_from_current_repository_is_kept() {
        let current = AppUpdateCache {
            source: Some(APP_UPDATE_SOURCE.into()),
            latest_version: Some("v1.0.16".into()),
            checked_at: Some(1),
            next_try_at: 0,
        };
        let loaded = cache_for_current_source(current);
        assert_eq!(loaded.latest_version.as_deref(), Some("v1.0.16"));
    }

    #[test]
    fn bundled_ahead_of_latest_release_is_not_an_update() {
        // Regression: a bundled core (v1.13.18) can ship ahead of the latest
        // published GitHub release (v1.13.15) if releases lag the bundle.
        // String-diff comparison used to flag this as "update available"
        // even though downgrading would be wrong.
        assert!(!is_newer_version("v1.13.15", "v1.13.18"));
    }

    #[test]
    fn strictly_newer_release_is_an_update() {
        assert!(is_newer_version("v1.14.0", "v1.13.18"));
    }

    #[test]
    fn identical_versions_are_not_an_update() {
        assert!(!is_newer_version("v1.13.18", "v1.13.18"));
    }

    #[test]
    fn differing_segment_counts_compare_numerically() {
        assert!(is_newer_version("v1.13.2", "v1.13"));
        assert!(!is_newer_version("v1.13", "v1.13.2"));
    }
}
