//! Download cores from GitHub releases (SagerNet/sing-box, XTLS/Xray-core).

use super::update;
use crate::core::kind::CoreKind;
use crate::core::paths::{
    core_bin_path, core_dir, detect_platform, normalize_version, read_version_of_binary,
    write_version_file, CorePlatform,
};
use crate::error::{AppError, AppResult};
use flate2::read::GzDecoder;
use serde::Deserialize;
use std::fs::{self, File};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tar::Archive;

const APP_GITHUB_LATEST: &str =
    "https://api.github.com/repos/chenzai666/satelite-proxy/releases/latest";
const APP_GITHUB_RELEASES: &str =
    "https://api.github.com/repos/chenzai666/satelite-proxy/releases?per_page=20";
const APP_RELEASES_PAGE: &str = "https://github.com/chenzai666/satelite-proxy/releases/latest";
const FLUTTER_PREVIEW_TAG_PREFIX: &str = "flutter-preview-v";
const MAX_CORE_ARCHIVE_BYTES: usize = 256 * 1024 * 1024;

fn github_latest_url(kind: CoreKind) -> String {
    format!(
        "https://api.github.com/repos/{}/releases/latest",
        kind.repo()
    )
}

fn github_tag_url(kind: CoreKind) -> String {
    format!(
        "https://api.github.com/repos/{}/releases/tags/",
        kind.repo()
    )
}

fn github_releases_url(kind: CoreKind) -> String {
    format!(
        "https://api.github.com/repos/{}/releases?per_page=20",
        kind.repo()
    )
}

#[derive(Debug, Clone, Deserialize)]
struct GhRelease {
    tag_name: String,
    assets: Vec<GhAsset>,
    #[serde(default)]
    prerelease: bool,
    #[serde(default)]
    draft: bool,
}

#[derive(Debug, Clone, Deserialize)]
struct GhAsset {
    name: String,
    browser_download_url: String,
    size: u64,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct CoreDownloadResult {
    pub kind: String,
    pub version: String,
    pub path: String,
    pub asset_name: String,
    pub platform: String,
    pub bytes: u64,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct CoreDownloadProgress {
    pub kind: String,
    pub stage: &'static str,
    pub downloaded: u64,
    pub total: Option<u64>,
    pub percent: Option<u8>,
    pub via_proxy: bool,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct LatestReleaseInfo {
    pub kind: String,
    pub version: String,
    pub asset_name: String,
    pub download_url: String,
    pub size: u64,
    pub platform: String,
}

pub async fn fetch_latest_release_with_proxy(
    kind: CoreKind,
    proxy_url: Option<&str>,
) -> AppResult<LatestReleaseInfo> {
    let platform = detect_platform()?;
    crate::app_log::info(
        "core",
        format!(
            "{}: fetching latest release (proxy={})",
            kind.display_name(),
            proxy_url.unwrap_or("none")
        ),
    );
    match fetch_release_json(&github_latest_url(kind), proxy_url).await {
        Ok(release) => pick_asset(kind, release, platform),
        Err(api_err) => {
            // API blocked/unreachable → direct asset URL with pinned fallback version
            crate::app_log::warn(
                "core",
                format!(
                    "{}: github api unreachable ({api_err}); falling back to pinned {}",
                    kind.display_name(),
                    kind.fallback_version()
                ),
            );
            Ok(synthetic_release_info(
                kind,
                kind.fallback_version(),
                platform,
            ))
        }
    }
}

/// The newest installable **pre-release** for a core. This is deliberately
/// separate from `releases/latest`: GitHub defines that endpoint as the latest
/// stable release. Xray currently publishes its newer builds as pre-releases,
/// so treating those as the default would silently move stable users onto a
/// test channel.
///
/// Only Xray exposes this channel in Satelite at present. Other cores return
/// `None` rather than accidentally making their preview builds the default.
pub async fn fetch_latest_prerelease_with_proxy(
    kind: CoreKind,
    proxy_url: Option<&str>,
) -> AppResult<Option<LatestReleaseInfo>> {
    if kind != CoreKind::Xray {
        return Ok(None);
    }
    let platform = detect_platform()?;
    let releases = fetch_release_list_json(&github_releases_url(kind), proxy_url).await?;
    let Some(release) = releases
        .into_iter()
        .find(|release| release.prerelease && !release.draft)
    else {
        return Ok(None);
    };
    pick_asset(kind, release, platform).map(Some)
}

async fn fetch_release_by_tag_with_proxy(
    kind: CoreKind,
    tag: &str,
    proxy_url: Option<&str>,
) -> AppResult<LatestReleaseInfo> {
    let platform = detect_platform()?;
    let tag = normalize_version(tag);
    let url = format!("{}{tag}", github_tag_url(kind));
    crate::app_log::info(
        "core",
        format!(
            "{}: fetching release {tag} (proxy={})",
            kind.display_name(),
            proxy_url.unwrap_or("none")
        ),
    );
    match fetch_release_json(&url, proxy_url).await {
        Ok(release) => pick_asset(kind, release, platform),
        Err(api_err) => {
            crate::app_log::warn(
                "core",
                format!(
                    "{}: github api unreachable ({api_err}); falling back to synthetic {tag}",
                    kind.display_name()
                ),
            );
            Ok(synthetic_release_info(kind, &tag, platform))
        }
    }
}

async fn fetch_release_json(url: &str, proxy_url: Option<&str>) -> AppResult<GhRelease> {
    let client = http_client(proxy_url)?;
    let resp = client
        .get(url)
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .send()
        .await
        .map_err(|e| AppError::Core(format!("github api: {e}")))?;
    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        return Err(AppError::Core(format!(
            "github api status {status} for {url}: {}",
            body.chars().take(200).collect::<String>()
        )));
    }
    resp.json::<GhRelease>()
        .await
        .map_err(|e| AppError::Core(format!("parse github release: {e}")))
}

async fn fetch_release_list_json(url: &str, proxy_url: Option<&str>) -> AppResult<Vec<GhRelease>> {
    let client = http_client(proxy_url)?;
    let resp = client
        .get(url)
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .send()
        .await
        .map_err(|e| AppError::Core(format!("github api: {e}")))?;
    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        return Err(AppError::Core(format!(
            "github api status {status} for {url}: {}",
            body.chars().take(200).collect::<String>()
        )));
    }
    resp.json::<Vec<GhRelease>>()
        .await
        .map_err(|e| AppError::Core(format!("parse github release list: {e}")))
}

/// Latest release tag of the app itself (chenzai666/satelite-proxy), used by the
/// Settings version tab to flag app updates. Tag only — no asset picking,
/// and unlike the core check there is no pinned fallback: if the API is
/// unreachable the caller surfaces the error instead of guessing.
pub async fn fetch_latest_app_tag(proxy_url: Option<&str>) -> AppResult<String> {
    #[derive(Deserialize)]
    struct TagOnly {
        tag_name: String,
    }
    let client = http_client(proxy_url)?;
    let resp = client
        .get(APP_GITHUB_LATEST)
        .header("Accept", "application/vnd.github+json")
        .header("X-GitHub-Api-Version", "2022-11-28")
        .send()
        .await
        .map_err(|e| AppError::Core(format!("github api: {e}")))?;
    if !resp.status().is_success() {
        return Err(AppError::Core(format!(
            "github api status {} for {APP_GITHUB_LATEST}",
            resp.status()
        )));
    }
    let release: TagOnly = resp
        .json()
        .await
        .map_err(|e| AppError::Core(format!("parse github release: {e}")))?;
    Ok(normalize_version(&release.tag_name))
}

/// Latest app tag via the `releases/latest` page redirect: github.com 302s
/// to `…/releases/tag/<tag>`. Preferred over the REST API because it draws
/// on the website's budget instead of api.github.com's 60 req/h per IP for
/// unauthenticated callers — an easy 403 behind shared NAT/proxy exits.
pub async fn fetch_latest_app_tag_via_redirect(proxy_url: Option<&str>) -> AppResult<String> {
    let client = http_client_with_redirect(proxy_url, reqwest::redirect::Policy::none())?;
    let resp = client
        .get(APP_RELEASES_PAGE)
        .send()
        .await
        .map_err(|e| AppError::Core(format!("github releases page: {e}")))?;
    if !resp.status().is_redirection() {
        return Err(AppError::Core(format!(
            "github releases page status {} (expected redirect)",
            resp.status()
        )));
    }
    let location = resp
        .headers()
        .get(reqwest::header::LOCATION)
        .and_then(|v| v.to_str().ok())
        .ok_or_else(|| AppError::Core("github releases redirect missing location".into()))?;
    extract_tag_from_release_url(location)
}

/// `…/releases/tag/<tag>` (absolute or relative) → normalized tag.
fn extract_tag_from_release_url(url: &str) -> AppResult<String> {
    let path = url.split('?').next().unwrap_or(url);
    let tag = path
        .split("/releases/tag/")
        .last()
        .unwrap_or("")
        .trim_end_matches('/');
    if tag.is_empty() || tag == path {
        return Err(AppError::Core(format!("unexpected release url: {url}")));
    }
    Ok(normalize_version(tag))
}

fn parse_preview_version_parts(version: &str) -> Option<Vec<u32>> {
    let trimmed = version.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut parts = Vec::new();
    for segment in trimmed.split('.') {
        if segment.is_empty() || !segment.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        parts.push(segment.parse::<u32>().ok()?);
    }
    Some(parts)
}

fn pick_latest_flutter_preview_tag(releases: &[GhRelease]) -> Option<String> {
    releases
        .iter()
        .filter(|release| !release.draft)
        .filter_map(|release| {
            let version = release.tag_name.strip_prefix(FLUTTER_PREVIEW_TAG_PREFIX)?;
            let parsed = parse_preview_version_parts(version)?;
            Some((parsed, version.to_string()))
        })
        .max_by(|a, b| a.0.cmp(&b.0))
        .map(|(_, version)| version)
}

/// Latest Flutter desktop preview version (`flutter-preview-vX.Y.Z`) from GitHub releases.
pub async fn fetch_latest_flutter_preview_tag(proxy_url: Option<&str>) -> AppResult<String> {
    let releases = fetch_release_list_json(APP_GITHUB_RELEASES, proxy_url).await?;
    pick_latest_flutter_preview_tag(&releases)
        .ok_or_else(|| AppError::Core("未找到 Flutter 预览版发布标签".into()))
}

/// Fallback when GitHub API is blocked: build asset URL from known version tag.
fn synthetic_release_info(kind: CoreKind, tag: &str, platform: CorePlatform) -> LatestReleaseInfo {
    let version = normalize_version(tag);
    let suffix = platform.asset_suffix_for(kind);
    let asset_name = kind.asset_name(&version, suffix, platform.is_windows);
    let download_url = format!(
        "https://github.com/{}/releases/download/{version}/{asset_name}",
        kind.repo()
    );
    LatestReleaseInfo {
        kind: kind.as_str().into(),
        version,
        asset_name,
        download_url,
        size: 0,
        platform: suffix.to_string(),
    }
}

fn pick_asset(
    kind: CoreKind,
    release: GhRelease,
    platform: CorePlatform,
) -> AppResult<LatestReleaseInfo> {
    let version = normalize_version(&release.tag_name);
    let suffix = platform.asset_suffix_for(kind);
    let expected = kind.asset_name(&version, suffix, platform.is_windows);
    let ext = match kind {
        CoreKind::Xray => "zip",
        CoreKind::Mihomo if !platform.is_windows => "gz",
        _ if platform.is_windows => "zip",
        _ => "tar.gz",
    };
    // sing-box assets embed the version (`sing-box-1.13.15-darwin-arm64.tar.gz`);
    // Xray assets don't (`Xray-macos-arm64-v8a.zip`); mihomo embeds it too
    // (`mihomo-darwin-arm64-v1.19.30.gz`).
    let prefix = match kind {
        CoreKind::SingBox => format!("sing-box-{}", version.trim_start_matches('v')),
        CoreKind::Xray => "Xray-".to_string(),
        CoreKind::Mihomo => format!("mihomo-"),
    };

    let asset = release
        .assets
        .iter()
        .find(|a| a.name == expected)
        .or_else(|| {
            // fallback: kind prefix + platform suffix + correct extension
            release.assets.iter().find(|a| {
                a.name.starts_with(&prefix)
                    && a.name.contains(suffix)
                    && a.name.ends_with(ext)
                    && !a.name.contains("legacy")
                    && !a.name.contains("go1")
                    && (kind != CoreKind::Mihomo
                        || !suffix.ends_with("amd64")
                        || a.name.contains("-compatible-"))
            })
        })
        .ok_or_else(|| {
            AppError::Core(format!(
                "no asset for platform {suffix} (expected {expected})"
            ))
        })?;

    Ok(LatestReleaseInfo {
        kind: kind.as_str().into(),
        version,
        asset_name: asset.name.clone(),
        download_url: asset.browser_download_url.clone(),
        size: asset.size,
        platform: suffix.to_string(),
    })
}

/// Download executable cores from the official release endpoint.
async fn fetch_official_asset(
    download_url: &str,
    proxy_url: Option<&str>,
) -> AppResult<reqwest::Response> {
    let response = http_client(proxy_url)?
        .get(download_url)
        .send()
        .await
        .map_err(|error| AppError::Core(format!("download: {error}")))?;
    if !response.status().is_success() {
        return Err(AppError::Core(format!(
            "download status {}",
            response.status()
        )));
    }
    Ok(response)
}

fn http_client(proxy_url: Option<&str>) -> AppResult<reqwest::Client> {
    http_client_with_redirect(proxy_url, reqwest::redirect::Policy::default())
}

#[cfg(all(windows, feature = "flutter-preview"))]
pub(crate) fn preview_download_http_client(proxy_url: Option<&str>) -> AppResult<reqwest::Client> {
    let mut builder = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(10))
        .timeout(std::time::Duration::from_secs(300))
        .user_agent("SateliteProxy/0.1 (app-updater)");
    if let Some(proxy_url) = proxy_url {
        builder = builder.proxy(
            reqwest::Proxy::all(proxy_url)
                .map_err(|error| AppError::Core(format!("download proxy: {error}")))?,
        );
    }
    builder.build().map_err(|e| AppError::Core(e.to_string()))
}

fn http_client_with_redirect(
    proxy_url: Option<&str>,
    policy: reqwest::redirect::Policy,
) -> AppResult<reqwest::Client> {
    let mut builder = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(5))
        .timeout(std::time::Duration::from_secs(120))
        .user_agent("SateliteProxy/0.1 (core-downloader)")
        .redirect(policy);
    if let Some(proxy_url) = proxy_url {
        builder = builder.proxy(
            reqwest::Proxy::all(proxy_url)
                .map_err(|error| AppError::Core(format!("download proxy: {error}")))?,
        );
    }
    builder.build().map_err(|e| AppError::Core(e.to_string()))
}

#[cfg(test)]
mod app_update_tests {
    use super::extract_tag_from_release_url;

    #[test]
    fn extracts_tag_from_absolute_url() {
        assert_eq!(
            extract_tag_from_release_url(
                "https://github.com/chenzai666/satelite-proxy/releases/tag/1.0.15"
            )
            .unwrap(),
            "v1.0.15"
        );
    }

    #[test]
    fn extracts_tag_from_relative_url() {
        assert_eq!(
            extract_tag_from_release_url("/chenzai666/satelite-proxy/releases/tag/v1.1.0").unwrap(),
            "v1.1.0"
        );
    }

    #[test]
    fn strips_query_string() {
        assert_eq!(
            extract_tag_from_release_url(
                "https://github.com/chenzai666/satelite-proxy/releases/tag/1.2.0?foo=bar"
            )
            .unwrap(),
            "v1.2.0"
        );
    }

    #[test]
    fn rejects_urls_without_a_tag_segment() {
        assert!(
            extract_tag_from_release_url("https://github.com/chenzai666/satelite-proxy").is_err()
        );
    }
}

/// Download latest (or given tag) and install into `{app_data}/bin/<core>`.
pub async fn download_latest_core(
    kind: CoreKind,
    app_data_dir: &Path,
    tag: Option<String>,
) -> AppResult<CoreDownloadResult> {
    download_latest_core_with_progress(kind, app_data_dir, tag, None, |_| {}).await
}

pub async fn download_latest_core_with_progress(
    kind: CoreKind,
    app_data_dir: &Path,
    tag: Option<String>,
    proxy_url: Option<String>,
    progress: impl Fn(CoreDownloadProgress) + Send + Sync + 'static,
) -> AppResult<CoreDownloadResult> {
    let info = if let Some(t) = tag {
        fetch_release_by_tag_with_proxy(kind, &t, proxy_url.as_deref()).await?
    } else {
        fetch_latest_release_with_proxy(kind, proxy_url.as_deref()).await?
    };
    download_and_install(kind, app_data_dir, &info, proxy_url.as_deref(), progress).await
}

async fn download_and_install<F>(
    kind: CoreKind,
    app_data_dir: &Path,
    info: &LatestReleaseInfo,
    proxy_url: Option<&str>,
    progress: F,
) -> AppResult<CoreDownloadResult>
where
    F: Fn(CoreDownloadProgress) + Send + Sync + 'static,
{
    validate_archive_size_hint(info.size)?;
    let via_proxy = proxy_url.is_some();
    let progress = Arc::new(progress);

    let resp = fetch_official_asset(&info.download_url, proxy_url).await?;
    let declared_total = (info.size > 0).then_some(info.size);
    let mut last_percent = None;
    let download_progress = Arc::clone(&progress);
    let bytes = crate::services::http_body::read_limited_with_progress(
        resp,
        MAX_CORE_ARCHIVE_BYTES,
        "core archive exceeds 256 MB".into(),
        move |downloaded, response_total| {
            let total = response_total.or(declared_total);
            let percent = total
                .filter(|total| *total > 0)
                .map(|total| ((downloaded.saturating_mul(100) / total).min(100)) as u8);
            if downloaded == 0 || percent != last_percent {
                last_percent = percent;
                download_progress(CoreDownloadProgress {
                    kind: kind.as_str().into(),
                    stage: "downloading",
                    downloaded,
                    total,
                    percent,
                    via_proxy,
                });
            }
        },
    )
    .await
    .map_err(|e| AppError::Core(format!("download body: {e}")))?;
    if bytes.len() < 1024 {
        return Err(AppError::Core("download too small, likely failed".into()));
    }

    let app_data_dir = app_data_dir.to_path_buf();
    let info = info.clone();
    let downloaded = bytes.len() as u64;
    progress(CoreDownloadProgress {
        kind: kind.as_str().into(),
        stage: "installing",
        downloaded,
        total: Some(downloaded),
        percent: Some(100),
        via_proxy,
    });
    let result = tokio::task::spawn_blocking(move || {
        install_downloaded_archive(kind, &app_data_dir, &info, bytes)
    })
    .await
    .map_err(|error| AppError::Core(format!("install core task: {error}")))??;
    progress(CoreDownloadProgress {
        kind: kind.as_str().into(),
        stage: "done",
        downloaded,
        total: Some(downloaded),
        percent: Some(100),
        via_proxy,
    });
    Ok(result)
}

fn validate_archive_size_hint(size: u64) -> AppResult<()> {
    if size > MAX_CORE_ARCHIVE_BYTES as u64 {
        return Err(AppError::Core("core archive exceeds 256 MB".into()));
    }
    Ok(())
}

fn install_downloaded_archive(
    kind: CoreKind,
    app_data_dir: &Path,
    info: &LatestReleaseInfo,
    bytes: Vec<u8>,
) -> AppResult<CoreDownloadResult> {
    let _install_guard = update::lock_install(kind)?;
    let bin_dir = core_dir(app_data_dir);
    fs::create_dir_all(&bin_dir)?;
    let archive_path = bin_dir.join(&info.asset_name);

    let dest = core_bin_path(app_data_dir, kind);
    let staged = staged_core_path(kind, &dest);
    let previous = previous_core_path(kind, &dest);
    let install_result = (|| {
        require_recovered_previous(&dest, &previous)?;
        update::remove_file(&staged).map_err(|error| {
            AppError::Core(format!("prepare staged core {}: {error}", staged.display()))
        })?;
        {
            let mut f = File::create(&archive_path)
                .map_err(|e| AppError::Core(format!("write archive: {e}")))?;
            f.write_all(&bytes)
                .map_err(|e| AppError::Core(format!("write archive: {e}")))?;
        }
        if info.asset_name.ends_with(".tar.gz") || info.asset_name.ends_with(".tgz") {
            extract_binary_from_tar_gz(kind, &archive_path, &staged)?;
        } else if info.asset_name.ends_with(".gz") {
            // mihomo darwin/linux assets are a bare gzipped binary.
            let file =
                File::open(&archive_path).map_err(|e| AppError::Core(format!("open gz: {e}")))?;
            let mut dec = GzDecoder::new(file);
            let mut out =
                File::create(&staged).map_err(|e| AppError::Core(format!("create binary: {e}")))?;
            io::copy(&mut dec, &mut out)
                .map_err(|e| AppError::Core(format!("extract binary: {e}")))?;
        } else if info.asset_name.ends_with(".zip") {
            extract_from_zip(kind, &archive_path, &staged, &bin_dir)?;
        } else {
            return Err(AppError::Core(format!(
                "unsupported archive: {}",
                info.asset_name
            )));
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = fs::metadata(&staged)?.permissions();
            perms.set_mode(0o755);
            fs::set_permissions(&staged, perms)?;
        }

        let actual_version = read_version_of_binary(kind, &staged)?;
        if !versions_match(&actual_version, &info.version) {
            return Err(AppError::Core(format!(
                "downloaded core version mismatch: expected {}, got {actual_version}",
                info.version
            )));
        }

        let had_previous = replace_installed_core(kind, &staged, &dest, &previous)?;
        if let Err(error) = write_version_file(app_data_dir, kind, &actual_version) {
            return Err(rollback_installed_core(
                &dest,
                &previous,
                had_previous,
                error,
            ));
        }
        if had_previous {
            update::cleanup_file(&previous);
        }

        Ok(CoreDownloadResult {
            kind: kind.as_str().into(),
            version: actual_version,
            path: dest.display().to_string(),
            asset_name: info.asset_name.clone(),
            platform: info.platform.clone(),
            bytes: bytes.len() as u64,
        })
    })();

    update::cleanup_file(&archive_path);
    if install_result.is_err() {
        update::cleanup_file(&staged);
    }
    install_result
}

fn staged_core_path(kind: CoreKind, dest: &Path) -> PathBuf {
    let stem = kind.binary_name().trim_end_matches(".exe");
    #[cfg(target_os = "windows")]
    return dest.with_file_name(format!("{stem}.new.exe"));
    #[cfg(not(target_os = "windows"))]
    return dest.with_file_name(format!("{stem}.new"));
}

pub(crate) fn previous_core_path(kind: CoreKind, dest: &Path) -> PathBuf {
    let stem = kind.binary_name().trim_end_matches(".exe");
    #[cfg(target_os = "windows")]
    return dest.with_file_name(format!("{stem}.previous.exe"));
    #[cfg(not(target_os = "windows"))]
    return dest.with_file_name(format!("{stem}.previous"));
}

fn versions_match(actual: &str, expected: &str) -> bool {
    normalize_version(actual) == normalize_version(expected)
}

fn replace_installed_core(
    kind: CoreKind,
    staged: &Path,
    dest: &Path,
    previous: &Path,
) -> AppResult<bool> {
    require_recovered_previous(dest, previous)?;
    update::preserve_previous(previous)?;

    // A currently-setuid core (TUN elevation) can only be replaced with
    // authorization; reuse that single authorization to also carry the
    // setuid bit over to the new binary, so an in-place upgrade doesn't
    // silently drop back to non-root (see macos_auth::replace_setuid_core).
    #[cfg(target_os = "macos")]
    if dest.exists() && crate::core::macos_auth::core_has_setuid(dest) {
        crate::app_log::info(
            "core",
            format!(
                "{}: previous binary is setuid — authorizing in-place upgrade",
                kind.display_name()
            ),
        );
        crate::core::macos_auth::replace_setuid_core(staged, dest, previous)?;
        let _ = kind;
        return Ok(true);
    }

    let _ = kind;
    let had_previous = dest.exists();
    if had_previous {
        update::rename_file(dest, previous)
            .map_err(|error| AppError::Core(format!("stage previous core: {error}")))?;
    }
    if let Err(error) = update::rename_file(staged, dest) {
        if had_previous {
            if let Err(rollback) = update::rename_file(previous, dest) {
                return Err(AppError::Core(format!(
                    "activate downloaded core: {error}; rollback failed: {rollback}; recover {} -> {}",
                    previous.display(), dest.display()
                )));
            }
        }
        return Err(AppError::Core(format!(
            "activate downloaded core: {error}; 目标文件持续被占用时请稍后重试"
        )));
    }
    Ok(had_previous)
}

fn require_recovered_previous(dest: &Path, previous: &Path) -> AppResult<()> {
    // Do not overwrite dependencies or discard the only old core after a
    // failed rollback. Require recovery before beginning another transaction.
    if !dest.exists() && previous.exists() {
        return Err(AppError::Core(format!(
            "previous core requires recovery: {} -> {}",
            previous.display(),
            dest.display()
        )));
    }
    Ok(())
}

fn rollback_installed_core(
    dest: &Path,
    previous: &Path,
    had_previous: bool,
    error: AppError,
) -> AppError {
    #[cfg(target_os = "macos")]
    if had_previous && crate::core::macos_auth::core_has_setuid(dest) {
        return match crate::core::macos_auth::restore_previous_setuid_core(dest, previous) {
            Ok(()) => error,
            Err(rollback) => AppError::Core(format!("{error}; rollback failed: {rollback}")),
        };
    }
    let rollback = update::remove_file(dest).and_then(|()| {
        if had_previous {
            update::rename_file(previous, dest)
        } else {
            Ok(())
        }
    });
    match rollback {
        Ok(()) => error,
        Err(rollback) => AppError::Core(format!(
            "{error}; rollback failed: {rollback}; installed {}; previous core preserved at {} (present: {had_previous})",
            dest.display(), previous.display()
        )),
    }
}

/// Binary file names accepted inside a sing-box tar.gz (historical layouts).
fn tar_binary_matches(kind: CoreKind, name: &str) -> bool {
    let bin = kind.binary_name();
    let base = bin.trim_end_matches(".exe");
    name == bin || name == base
}

/// Binary file names accepted inside release zips. sing-box and Xray use
/// their canonical binary names, while Mihomo's official Windows archive
/// currently contains `mihomo-windows-<arch>.exe` rather than `mihomo.exe`.
fn zip_binary_matches(kind: CoreKind, name: &str) -> bool {
    if name.eq_ignore_ascii_case(kind.binary_name()) {
        return true;
    }
    if kind != CoreKind::Mihomo {
        return false;
    }
    let lower = name.to_ascii_lowercase();
    lower.starts_with("mihomo-windows-") && lower.ends_with(".exe")
}

fn extract_binary_from_tar_gz(kind: CoreKind, archive: &Path, dest: &Path) -> AppResult<()> {
    let file = File::open(archive).map_err(|e| AppError::Core(format!("open tar.gz: {e}")))?;
    let dec = GzDecoder::new(file);
    let mut tar = Archive::new(dec);
    let mut found = false;

    for entry in tar
        .entries()
        .map_err(|e| AppError::Core(format!("tar entries: {e}")))?
    {
        let mut entry = entry.map_err(|e| AppError::Core(format!("tar entry: {e}")))?;
        let path = entry
            .path()
            .map_err(|e| AppError::Core(format!("tar path: {e}")))?
            .to_path_buf();
        let name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if tar_binary_matches(kind, name) {
            if let Some(parent) = dest.parent() {
                fs::create_dir_all(parent)?;
            }
            let mut out =
                File::create(dest).map_err(|e| AppError::Core(format!("create binary: {e}")))?;
            io::copy(&mut entry, &mut out)
                .map_err(|e| AppError::Core(format!("extract binary: {e}")))?;
            found = true;
            break;
        }
    }

    if !found {
        return Err(AppError::Core(format!(
            "{} binary not found inside tar.gz",
            kind.display_name()
        )));
    }
    Ok(())
}

/// Extract the core binary from a release zip. Xray zips additionally ship
/// `geosite.dat` / `geoip.dat`, and Windows sing-box zips ship
/// `libcronet.dll`; stage these next to the installed binary so runtime
/// dependencies are available after a user-initiated download.
fn extract_from_zip(kind: CoreKind, archive: &Path, dest: &Path, bin_dir: &Path) -> AppResult<()> {
    let file = File::open(archive).map_err(|e| AppError::Core(format!("open zip: {e}")))?;
    let mut zip =
        zip::ZipArchive::new(file).map_err(|e| AppError::Core(format!("zip open: {e}")))?;
    let mut target_index = None;
    let mut dat_indexes = Vec::new();
    for i in 0..zip.len() {
        let entry = zip
            .by_index(i)
            .map_err(|e| AppError::Core(format!("zip entry: {e}")))?;
        let name = PathBuf::from(entry.name());
        let file_name = name
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if zip_binary_matches(kind, file_name) {
            target_index = Some(i);
        } else if kind == CoreKind::Xray && (file_name == "geosite.dat" || file_name == "geoip.dat")
        {
            dat_indexes.push((i, file_name.to_string()));
        } else if cfg!(target_os = "windows")
            && kind == CoreKind::SingBox
            && file_name.eq_ignore_ascii_case("libcronet.dll")
        {
            dat_indexes.push((i, "libcronet.dll".to_string()));
        }
    }
    let idx = target_index.ok_or_else(|| {
        AppError::Core(format!(
            "{} binary not found inside zip",
            kind.display_name()
        ))
    })?;
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let mut entry = zip
        .by_index(idx)
        .map_err(|e| AppError::Core(format!("zip entry: {e}")))?;
    let mut out = File::create(dest).map_err(|e| AppError::Core(format!("create binary: {e}")))?;
    io::copy(&mut entry, &mut out).map_err(|e| AppError::Core(format!("extract binary: {e}")))?;
    drop(entry);

    for (i, file_name) in dat_indexes {
        let mut entry = zip
            .by_index(i)
            .map_err(|e| AppError::Core(format!("zip entry: {e}")))?;
        let target = bin_dir.join(&file_name);
        // Only overwrite when missing or changed in size — dat files can be
        // shared between installs and are large enough that blind copies hurt.
        let needs_copy = std::fs::metadata(&target)
            .map(|m| m.len() != entry.size())
            .unwrap_or(true);
        if needs_copy {
            update::write_atomically(&target, |out| io::copy(&mut entry, out).map(|_| ()))
                .map_err(|e| AppError::Core(format!("extract {file_name}: {e}")))?;
        }
    }

    Ok(())
}

#[cfg(test)]
#[path = "update_tests.rs"]
mod update_tests;

#[cfg(test)]
mod tests {
    use super::*;

    fn replacement_test_dir(name: &str) -> PathBuf {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!(
            "satelite-core-replace-{name}-{}-{nonce}",
            std::process::id()
        ))
    }

    #[test]
    fn platform_suffix_known() {
        let p = detect_platform().expect("platform");
        assert!(!p.asset_suffix.is_empty());
        assert!(!p.xray_asset_suffix.is_empty());
        assert!(!p.mihomo_asset_suffix.is_empty());
    }

    /// Regression: mihomo release assets use the sing-box short suffix
    /// (`darwin-arm64`), not a Rust target triple. A prior mihomo_asset_suffix
    /// mismatch made every mihomo download 404.
    #[test]
    fn mihomo_asset_suffix_matches_singbox_short_form() {
        let p = detect_platform().expect("platform");
        assert_eq!(p.mihomo_asset_suffix, p.asset_suffix);
    }

    #[test]
    fn official_windows_zip_binary_names_are_recognized() {
        assert!(zip_binary_matches(
            CoreKind::Mihomo,
            "mihomo-windows-amd64.exe"
        ));
        assert!(zip_binary_matches(
            CoreKind::Mihomo,
            "mihomo-windows-arm64.exe"
        ));
        assert!(zip_binary_matches(CoreKind::Xray, "xray.exe"));
        assert!(zip_binary_matches(CoreKind::SingBox, "sing-box.exe"));
        assert!(!zip_binary_matches(CoreKind::Mihomo, "mihomo.exe.dgst"));
        assert!(!zip_binary_matches(
            CoreKind::Xray,
            "Xray-windows-64.zip.dgst"
        ));
    }

    #[test]
    fn core_archive_size_hint_is_bounded() {
        assert!(validate_archive_size_hint(0).is_ok());
        assert!(validate_archive_size_hint(MAX_CORE_ARCHIVE_BYTES as u64).is_ok());
        assert!(validate_archive_size_hint(MAX_CORE_ARCHIVE_BYTES as u64 + 1).is_err());
    }

    #[test]
    fn downloaded_core_version_must_match_release() {
        assert!(versions_match("1.13.15", "v1.13.15"));
        assert!(!versions_match("v1.13.14", "v1.13.15"));
    }

    #[test]
    fn failed_activation_restores_previous_core() {
        let directory = replacement_test_dir("rollback");
        fs::create_dir_all(&directory).unwrap();
        let dest = directory.join("sing-box");
        let staged = staged_core_path(CoreKind::SingBox, &dest);
        let previous = previous_core_path(CoreKind::SingBox, &dest);
        fs::write(&dest, b"old").unwrap();

        assert!(replace_installed_core(CoreKind::SingBox, &staged, &dest, &previous).is_err());
        assert_eq!(fs::read(&dest).unwrap(), b"old");
        assert!(!previous.exists());

        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn synthetic_xray_release_url_uses_xtls_repo() {
        let platform = detect_platform().unwrap();
        let info = synthetic_release_info(CoreKind::Xray, "v26.3.27", platform);
        assert_eq!(info.version, "v26.3.27");
        assert_eq!(
            info.download_url,
            format!(
                "https://github.com/XTLS/Xray-core/releases/download/v26.3.27/{}",
                info.asset_name
            )
        );
        assert!(info.asset_name.starts_with("Xray-"));
        assert!(info.asset_name.ends_with(".zip"));
    }

    #[test]
    fn newest_xray_prerelease_is_not_confused_with_stable() {
        let releases = vec![
            GhRelease {
                tag_name: "v26.3.27".into(),
                assets: Vec::new(),
                prerelease: false,
                draft: false,
            },
            GhRelease {
                tag_name: "v26.7.28".into(),
                assets: Vec::new(),
                prerelease: true,
                draft: false,
            },
        ];
        let newest = releases
            .into_iter()
            .find(|release| release.prerelease && !release.draft)
            .expect("preview release");
        assert_eq!(newest.tag_name, "v26.7.28");
    }

    #[test]
    fn picks_latest_flutter_preview_tag_ignoring_drafts_and_stable() {
        let releases = vec![
            GhRelease {
                tag_name: "v1.0.46".into(),
                assets: Vec::new(),
                prerelease: false,
                draft: false,
            },
            GhRelease {
                tag_name: "flutter-preview-v0.3.10".into(),
                assets: Vec::new(),
                prerelease: true,
                draft: true,
            },
            GhRelease {
                tag_name: "flutter-preview-v0.3.2".into(),
                assets: Vec::new(),
                prerelease: true,
                draft: false,
            },
            GhRelease {
                tag_name: "flutter-preview-v0.3.3".into(),
                assets: Vec::new(),
                prerelease: true,
                draft: false,
            },
        ];
        assert_eq!(
            pick_latest_flutter_preview_tag(&releases).as_deref(),
            Some("0.3.3")
        );
    }
}
