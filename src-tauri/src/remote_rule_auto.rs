//! Download remote rule sets in the app, so sing-box only loads local files.

use crate::commands::RequestRuleRebuild;
use crate::domain::{RemoteRuleSetConfig, RuleSet};
use crate::error::{AppError, AppResult};
use crate::state::AppState;
use serde::Serialize;
use std::collections::HashSet;
use std::future::Future;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter, Manager};

const EVENT: &str = "remote-rule-set-status";
const MAX_BYTES: usize = 32 * 1024 * 1024;
const TICK_SECS: u64 = 60;
const AUTO_UPDATE_CONCURRENCY: usize = 3;

static ACTIVE: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();

type RefreshResult = Result<(RuleSet, Vec<PathBuf>), String>;
type ReportStatus<'a> = &'a (dyn Fn(&str, &str, Option<String>) + Sync);

struct ActiveDownload {
    id: String,
}

impl ActiveDownload {
    fn acquire(id: &str) -> Result<Self, String> {
        let mut active = ACTIVE
            .get_or_init(|| Mutex::new(HashSet::new()))
            .lock()
            .map_err(|_| "remote rule download lock poisoned".to_string())?;
        if !active.insert(id.to_string()) {
            return Err("该远程规则集正在下载".into());
        }
        Ok(Self { id: id.into() })
    }
}

impl Drop for ActiveDownload {
    fn drop(&mut self) {
        if let Ok(mut active) = ACTIVE.get_or_init(|| Mutex::new(HashSet::new())).lock() {
            active.remove(&self.id);
        }
    }
}

#[derive(Clone, Copy)]
enum RuleSetFileFormat {
    Source,
    Binary,
}

impl RuleSetFileFormat {
    fn as_str(self) -> &'static str {
        match self {
            Self::Source => "source",
            Self::Binary => "binary",
        }
    }

    fn extension(self) -> &'static str {
        match self {
            Self::Source => "json",
            Self::Binary => "srs",
        }
    }
}

#[derive(Clone, Serialize)]
struct StatusEvent {
    id: String,
    status: String,
    error: Option<String>,
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}

fn emit(app: &AppHandle, id: &str, status: &str, error: Option<String>) {
    let _ = app.emit(
        EVENT,
        StatusEvent {
            id: id.to_string(),
            status: status.to_string(),
            error,
        },
    );
}

pub fn spawn(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        let Some(state) = app.try_state::<AppState>() else {
            return;
        };
        run_auto_updates(
            &state,
            |id| {
                let app = app.clone();
                async move { refresh_with_status(&app, id).await }
            },
            &|paths| crate::rule_apply::request_restart(app.clone(), paths),
        )
        .await;
    });
}

/// Run on the host's Tokio runtime. The host supplies a refresh future that
/// owns its state handle and queues a single rebuild for each successful batch.
pub(crate) async fn run_auto_updates<F, Fut>(
    state: &AppState,
    refresh: F,
    rebuild: RequestRuleRebuild<'_>,
) where
    F: Fn(String) -> Fut,
    Fut: Future<Output = RefreshResult> + Send + 'static,
{
    tokio::time::sleep(Duration::from_secs(2)).await;
    match cleanup_orphaned_cache(state).await {
        Ok(removed) if removed > 0 => crate::app_log::info(
            "remote_rules",
            format!("removed {removed} orphaned cache file(s)"),
        ),
        Err(error) => crate::app_log::warn(
            "remote_rules",
            format!("orphaned cache cleanup failed: {error}"),
        ),
        _ => {}
    }
    loop {
        let mut changed = false;
        let mut cleanup_after_apply = Vec::new();
        let mut pending = due_ids(state).into_iter();
        let mut downloads = tokio::task::JoinSet::new();
        for id in pending.by_ref().take(AUTO_UPDATE_CONCURRENCY) {
            spawn_auto_download(&mut downloads, refresh(id.clone()), id);
        }
        while let Some(joined) = downloads.join_next().await {
            match joined {
                Ok((_, Ok((_, old_paths)))) => {
                    changed = true;
                    cleanup_after_apply.extend(old_paths);
                }
                Ok((id, Err(error))) => {
                    crate::app_log::warn("remote_rules", format!("refresh {id} failed: {error}"))
                }
                Err(error) => {
                    crate::app_log::warn("remote_rules", format!("refresh task failed: {error}"))
                }
            }
            if let Some(id) = pending.next() {
                spawn_auto_download(&mut downloads, refresh(id.clone()), id);
            }
        }
        if changed {
            rebuild(cleanup_after_apply);
        }
        tokio::time::sleep(Duration::from_secs(TICK_SECS)).await;
    }
}

async fn cleanup_orphaned_cache(state: &AppState) -> Result<usize, String> {
    // Snapshot cache paths only while no download is writing a candidate.
    let active = ACTIVE
        .get_or_init(|| Mutex::new(HashSet::new()))
        .lock()
        .map_err(|_| "remote rule download lock poisoned")?;
    if !active.is_empty() || crate::rule_apply::is_pending(state) {
        return Ok(0);
    }
    let cache_dir = state.app_data_dir.join("remote-rule-sets");
    let referenced = state
        .with_store(|store| {
            Ok(store
                .rule_sets
                .iter()
                .filter_map(|set| set.remote.as_ref()?.local_path.as_ref())
                .map(PathBuf::from)
                .collect::<HashSet<_>>())
        })
        .map_err(|error| error.to_string())?;

    cleanup_cache_dir(&cache_dir, &referenced)
}

fn cleanup_cache_dir(cache_dir: &Path, referenced: &HashSet<PathBuf>) -> Result<usize, String> {
    let entries = match std::fs::read_dir(cache_dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error.to_string()),
    };
    let mut removed = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        let is_rule_cache = path
            .extension()
            .and_then(|extension| extension.to_str())
            .is_some_and(|extension| matches!(extension, "json" | "srs"));
        if !is_rule_cache || referenced.contains(&path) || !path.is_file() {
            continue;
        }
        match std::fs::remove_file(&path) {
            Ok(()) => removed += 1,
            Err(error) => crate::app_log::warn(
                "remote_rules",
                format!(
                    "failed to remove orphaned cache {}: {error}",
                    path.display()
                ),
            ),
        }
    }
    Ok(removed)
}

fn spawn_auto_download<Fut>(
    downloads: &mut tokio::task::JoinSet<(String, RefreshResult)>,
    refresh: Fut,
    id: String,
) where
    Fut: Future<Output = RefreshResult> + Send + 'static,
{
    downloads.spawn(async move { (id, refresh.await) });
}

fn due_ids(state: &AppState) -> Vec<String> {
    let now = now_secs();
    state
        .with_store(|store| {
            Ok(store
                .rule_sets
                .iter()
                .filter_map(|set| {
                    let remote = set.remote.as_ref()?;
                    let interval =
                        crate::domain::remote_update_interval_secs(&remote.update_interval);
                    let due = interval.is_some_and(|seconds| {
                        remote.download_status == "downloading"
                            || remote.local_path.is_none()
                            || now.saturating_sub(remote.last_attempt.unwrap_or(0)) >= seconds
                    });
                    due.then(|| set.id.clone())
                })
                .collect())
        })
        .unwrap_or_default()
}

pub async fn refresh(app: AppHandle, id: String) -> Result<RuleSet, String> {
    let (set, old_paths) = refresh_with_status(&app, id).await?;
    crate::rule_apply::request_restart(app, old_paths);
    Ok(set)
}

pub(crate) async fn refresh_for_state(state: &AppState, id: String) -> RefreshResult {
    refresh_download(state, &id, &|_, _, _| {}).await
}

async fn refresh_with_status(app: &AppHandle, id: String) -> RefreshResult {
    let state = app.try_state::<AppState>().ok_or("app state unavailable")?;
    refresh_download(&state, &id, &|id, status, error| {
        emit(app, id, status, error)
    })
    .await
}

async fn refresh_download(state: &AppState, id: &str, report: ReportStatus<'_>) -> RefreshResult {
    let _active = ActiveDownload::acquire(id)?;
    let started = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let attempt = started.as_secs() as i64;
    let use_proxy = state.is_core_running();
    let (url, mixed_port) = state
        .with_store_mut(|store| {
            let mixed_port = store.settings.mixed_port;
            let set = store
                .rule_sets
                .iter_mut()
                .find(|set| set.id == id)
                .ok_or_else(|| crate::error::AppError::NotFound(id.to_string()))?;
            let remote = set
                .remote
                .as_mut()
                .ok_or_else(|| crate::error::AppError::Config("该规则集不是远程规则集".into()))?;
            remote.download_status = "downloading".into();
            remote.download_error = None;
            remote.last_attempt = Some(attempt);
            Ok((remote.url.clone(), mixed_port))
        })
        .map_err(|error| error.to_string())?;
    report(id, "downloading", None);
    let fail = |error| fail_download(state, report, id, &url, attempt, error);

    let bytes = match download(&url, use_proxy.then_some(mixed_port)).await {
        Ok(bytes) => Ok(bytes),
        Err(first) if use_proxy => download(&url, None)
            .await
            .map_err(|second| format!("代理下载失败: {first}; 直连下载失败: {second}")),
        Err(error) => Err(error),
    };

    let bytes = match bytes {
        Ok(bytes) => bytes,
        Err(error) => return fail(error),
    };
    let (bytes, format, source_scan, binary_scan) = match validate_source(&bytes) {
        Ok(scan) => (bytes, RuleSetFileFormat::Source, Some(scan), None),
        Err(_) if bytes.starts_with(b"SRS") => {
            // Structural parse validates the binary container without the
            // core, and is the only validation possible for AdGuard
            // rule-sets, which `sing-box rule-set decompile` refuses.
            match crate::srs::parse(&bytes) {
                Ok(parsed) => (bytes, RuleSetFileFormat::Binary, None, Some(parsed)),
                Err(error) => return fail(format!("SRS 校验失败: {error}")),
            }
        }
        Err(source_error) => match convert_clash_list_to_source(&bytes) {
            Ok((converted, count)) => {
                // Re-scan the exact converted payload so IP rules imported
                // from Clash lists are classified just like native source
                // JSON. The count returned by the converter is retained as a
                // defensive fallback for an impossible validation mismatch.
                let scan = validate_source(&converted).unwrap_or((count, false));
                (converted, RuleSetFileFormat::Source, Some(scan), None)
            }
            Err(clash_error) => {
                return fail(format!(
                    "{source_error}; Clash 规则列表转换失败: {clash_error}"
                ))
            }
        },
    };

    let cache_dir = state.app_data_dir.join("remote-rule-sets");
    let safe_id: String = id
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || ch == '-' || ch == '_' {
                ch
            } else {
                '_'
            }
        })
        .collect();
    let path = cache_dir.join(format!(
        "{safe_id}-{}-{}.{}",
        started.as_nanos(),
        std::process::id(),
        format.extension()
    ));
    let write_path = path.clone();
    let write_dir = cache_dir.clone();
    let write_result = tokio::task::spawn_blocking(move || -> Result<(), String> {
        std::fs::create_dir_all(&write_dir).map_err(|error| error.to_string())?;
        let mut file = std::fs::File::create_new(&write_path).map_err(|error| error.to_string())?;
        if let Err(error) = file.write_all(&bytes) {
            drop(file);
            let _ = std::fs::remove_file(&write_path);
            return Err(error.to_string());
        }
        Ok(())
    })
    .await
    .map_err(|error| error.to_string())
    .and_then(|result| result);
    if let Err(error) = write_result {
        return fail(error);
    }

    let (rule_count, contains_ip) = match source_scan {
        Some(scan) => scan,
        None => {
            let parsed = binary_scan.expect("binary sets are scanned before writing");
            if parsed.has_adguard {
                // AdGuard rule-sets cannot be decompiled by sing-box; the
                // structural scan above already validated the file.
                (parsed.display_count, false)
            } else {
                let (core, _) = crate::core::resolve_core_bin(
                    &state.app_data_dir,
                    state.resource_dir.as_deref(),
                    crate::core::CoreKind::SingBox,
                );
                match core {
                    // Regular binary rule-set: decompile with the core for
                    // an against-the-core check and an exact JSON count.
                    Some(core) => {
                        let input = path.clone();
                        let result = tokio::task::spawn_blocking(move || {
                            let source = decompile_srs(&core, &input)?;
                            validate_source(&source)
                        })
                        .await
                        .map_err(|error| error.to_string())
                        .and_then(|result| result);
                        match result {
                            Ok(scan) => scan,
                            Err(error) => {
                                let _ = std::fs::remove_file(&path);
                                return fail(error);
                            }
                        }
                    }
                    // No core available to decompile with: the structural
                    // scan already verified the file, accept it as-is.
                    None => (
                        parsed.display_count,
                        parsed.has_ip_cidr && !parsed.has_adguard,
                    ),
                }
            }
        }
    };

    let path_text = path.to_string_lossy().to_string();
    let updated = state
        .with_store_mut(|store| {
            let set = store
                .rule_sets
                .iter_mut()
                .find(|set| set.id == id)
                .ok_or_else(|| crate::error::AppError::NotFound(id.to_string()))?;
            let remote = set
                .remote
                .as_mut()
                .ok_or_else(|| crate::error::AppError::Config("该规则集不是远程规则集".into()))?;
            verify_attempt(remote, &url, attempt)?;
            remote.format = format.as_str().to_string();
            let old_path = remote.local_path.replace(path_text.clone());
            remote.download_status = "ready".into();
            remote.download_error = None;
            remote.last_update = Some(attempt);
            remote.rule_count = Some(rule_count);
            remote.contains_ip = Some(contains_ip);
            Ok((set.clone(), old_path))
        })
        .map_err(|error| error.to_string());
    let (set, old_path) = match updated {
        Ok(updated) => updated,
        Err(error) => {
            let _ = std::fs::remove_file(&path);
            return fail(error);
        }
    };

    // The cache is ready even if applying it to a currently running core later
    // fails. Tell the UI to stop spinning and surface restart failure separately.
    report(id, "ready", None);

    let cleanup_after_apply = old_path
        .filter(|old| old != &path_text)
        .map(PathBuf::from)
        .filter(|old| old.parent() == Some(cache_dir.as_path()))
        .into_iter()
        .collect();
    Ok((set, cleanup_after_apply))
}

async fn download(url: &str, proxy_port: Option<u16>) -> Result<Vec<u8>, String> {
    let mut builder = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(45))
        .user_agent("Satelite/1 remote-rule-set");
    if let Some(port) = proxy_port {
        builder = builder.proxy(
            reqwest::Proxy::all(format!("http://127.0.0.1:{port}")).map_err(|e| e.to_string())?,
        );
    }
    let response = builder
        .build()
        .map_err(|error| error.to_string())?
        .get(url)
        .send()
        .await
        .map_err(|error| error.to_string())?
        .error_for_status()
        .map_err(|error| error.to_string())?;
    crate::services::http_body::read_limited(response, MAX_BYTES, "远程规则集超过 32 MB".into())
        .await
}

/// Validate a sing-box source rule-set and return its display count together
/// with whether it contains destination `ip_cidr` fields. This metadata is
/// persisted so config generation does not need to parse every cache file.
fn validate_source(bytes: &[u8]) -> Result<(u32, bool), String> {
    let value: serde_json::Value = serde_json::from_slice(bytes)
        .map_err(|error| format!("远程规则集不是有效的 sing-box source JSON: {error}"))?;
    let rules = value
        .get("rules")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "远程规则集缺少 rules 数组".to_string())?;
    if rules.is_empty() {
        return Err("远程规则集 rules 为空".into());
    }
    let count = rules
        .iter()
        .try_fold(0usize, |total, rule| {
            total.checked_add(crate::domain::remote_rule_display_count(rule))
        })
        .ok_or_else(|| "远程规则集条目数量过多".to_string())?;
    let count = u32::try_from(count).map_err(|_| "远程规则集条目数量过多".to_string())?;
    Ok((count, crate::domain::rules_contain_ip_cidr(rules)))
}

/// Backfill the IP classification for remote caches written by versions that
/// predate `contains_ip`. Unreadable or missing files stay unknown so the
/// builder keeps its conservative domain-only behavior.
pub(crate) fn heal_contains_ip(store: &mut crate::storage::AppStore) {
    for set in &mut store.rule_sets {
        let Some(remote) = set.remote.as_mut() else {
            continue;
        };
        if remote.contains_ip.is_some() {
            continue;
        }
        let Some(path) = remote
            .local_path
            .as_deref()
            .map(str::trim)
            .filter(|path| !path.is_empty())
        else {
            continue;
        };
        let path = Path::new(path);
        if !path.is_file() {
            continue;
        }
        let Ok(bytes) = std::fs::read(path) else {
            continue;
        };
        let verdict = if remote.format.eq_ignore_ascii_case("binary") {
            crate::srs::parse_with_rules(&bytes)
                .ok()
                .map(|parsed| crate::builtin_remote_rules::parsed_srs_contains_ip(&parsed))
        } else {
            serde_json::from_slice::<serde_json::Value>(&bytes)
                .ok()
                .and_then(|value| {
                    let rules = value.get("rules")?.as_array()?;
                    (!rules.is_empty()).then(|| crate::domain::rules_contain_ip_cidr(rules))
                })
        };
        if let Some(contains_ip) = verdict {
            remote.contains_ip = Some(contains_ip);
        }
    }
}

/// Convert Clash classical `.list` / `payload:` YAML into a sing-box source
/// rule-set. Policy columns are intentionally ignored: the Satelite rule-set
/// strategy (proxy/direct/block) remains the single source of routing truth.
fn convert_clash_list_to_source(bytes: &[u8]) -> Result<(Vec<u8>, u32), String> {
    use std::collections::{BTreeMap, BTreeSet};

    let text =
        std::str::from_utf8(bytes).map_err(|error| format!("文件不是 UTF-8 文本: {error}"))?;
    let mut fields: BTreeMap<&'static str, BTreeSet<String>> = BTreeMap::new();
    let mut ignored = 0u32;

    for raw in text.lines() {
        let mut line = raw.trim().trim_start_matches('\u{feff}').trim();
        if line.is_empty()
            || line.starts_with('#')
            || line.starts_with(';')
            || line.eq_ignore_ascii_case("payload:")
        {
            continue;
        }
        if let Some(rest) = line.strip_prefix('-') {
            line = rest.trim();
        }
        line = line.trim_matches(|ch| ch == '\'' || ch == '"').trim();
        let mut parts = line.split(',');
        let kind = parts.next().unwrap_or_default().trim().to_ascii_uppercase();
        let Some(raw_value) = parts.next() else {
            ignored = ignored.saturating_add(1);
            continue;
        };
        let mut value = raw_value
            .trim()
            .trim_matches(|ch| ch == '\'' || ch == '"')
            .trim()
            .to_string();
        let field = match kind.as_str() {
            "DOMAIN" => "domain",
            "DOMAIN-SUFFIX" => {
                value = value
                    .trim_start_matches("+.")
                    .trim_start_matches("*.")
                    .trim_start_matches('.')
                    .to_string();
                "domain_suffix"
            }
            "DOMAIN-KEYWORD" => "domain_keyword",
            "DOMAIN-REGEX" => "domain_regex",
            "IP-CIDR" | "IP-CIDR6" => "ip_cidr",
            "SRC-IP-CIDR" => "source_ip_cidr",
            "PROCESS-NAME" => "process_name",
            "PROCESS-PATH" => "process_path",
            _ => {
                ignored = ignored.saturating_add(1);
                continue;
            }
        };
        if value.is_empty() {
            ignored = ignored.saturating_add(1);
            continue;
        }
        fields.entry(field).or_default().insert(value);
    }

    let count: usize = fields.values().map(BTreeSet::len).sum();
    if count == 0 {
        return Err(format!(
            "没有可转换的 DOMAIN/IP/PROCESS 规则（忽略 {ignored} 行）"
        ));
    }
    let mut rule = serde_json::Map::new();
    for (field, values) in fields {
        rule.insert(
            field.into(),
            serde_json::Value::Array(values.into_iter().map(serde_json::Value::String).collect()),
        );
    }
    let source = serde_json::json!({
        "version": 3,
        "rules": [serde_json::Value::Object(rule)]
    });
    let output = serde_json::to_vec_pretty(&source)
        .map_err(|error| format!("生成 sing-box JSON 失败: {error}"))?;
    let count = u32::try_from(count).map_err(|_| "规则数量过多".to_string())?;
    Ok((output, count))
}

/// Decompile and validate a binary `.srs` with the active sing-box core.
/// The temporary JSON is created beside the input and always removed.
pub(crate) fn decompile_srs(core: &Path, input: &Path) -> Result<Vec<u8>, String> {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|value| value.as_nanos())
        .unwrap_or(0);
    let output = input.with_extension(format!("decompiled-{}-{stamp}.json", std::process::id()));
    let mut command = Command::new(core);
    command
        .arg("rule-set")
        .arg("decompile")
        .arg(input)
        .arg("-o")
        .arg(&output);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000);
    }
    let result = command
        .output()
        .map_err(|error| format!("无法运行 sing-box 校验 SRS: {error}"));
    let bytes = match result {
        Ok(result) if result.status.success() => {
            std::fs::read(&output).map_err(|error| format!("无法读取 SRS 反编译结果: {error}"))
        }
        Ok(result) => Err(format!(
            "SRS 校验失败: {}",
            String::from_utf8_lossy(&result.stderr).trim()
        )),
        Err(error) => Err(error),
    };
    let _ = std::fs::remove_file(output);
    bytes
}

fn verify_attempt(remote: &RemoteRuleSetConfig, url: &str, attempt: i64) -> AppResult<()> {
    if remote.url != url
        || remote.last_attempt != Some(attempt)
        || remote.download_status != "downloading"
    {
        return Err(AppError::Config(
            "下载期间远程规则集已更改，请重新刷新".into(),
        ));
    }
    Ok(())
}

fn fail_download(
    state: &AppState,
    report: ReportStatus<'_>,
    id: &str,
    url: &str,
    attempt: i64,
    error: String,
) -> RefreshResult {
    let _ = state.with_store_mut(|store| {
        let remote = store
            .rule_sets
            .iter_mut()
            .find(|set| set.id == id)
            .and_then(|set| set.remote.as_mut())
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        verify_attempt(remote, url, attempt)?;
        remote.download_status = "error".into();
        remote.download_error = Some(error.clone());
        Ok(())
    });
    report(id, "error", Some(error.clone()));
    Err(error)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn removes_only_unreferenced_rule_cache_files() {
        let cache_dir = std::env::temp_dir().join(format!(
            "satelite-rule-cache-test-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&cache_dir).unwrap();
        let referenced_path = cache_dir.join("referenced.json");
        let orphaned_path = cache_dir.join("orphaned.srs");
        let unrelated_path = cache_dir.join("keep.txt");
        std::fs::write(&referenced_path, b"{}").unwrap();
        std::fs::write(&orphaned_path, b"SRS").unwrap();
        std::fs::write(&unrelated_path, b"keep").unwrap();

        let referenced = HashSet::from([referenced_path.clone()]);
        assert_eq!(cleanup_cache_dir(&cache_dir, &referenced), Ok(1));
        assert!(referenced_path.exists());
        assert!(!orphaned_path.exists());
        assert!(unrelated_path.exists());

        std::fs::remove_dir_all(cache_dir).unwrap();
    }

    #[test]
    fn active_download_guard_releases_id_when_dropped() {
        let id = format!(
            "remote-download-guard-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        let guard = ActiveDownload::acquire(&id).expect("first download acquires id");
        assert!(ActiveDownload::acquire(&id).is_err());
        drop(guard);
        assert!(ActiveDownload::acquire(&id).is_ok());
    }

    #[test]
    fn accepts_sing_box_source_json() {
        assert_eq!(
            validate_source(br#"{"version":3,"rules":[{"domain_suffix":["example.com"]}]}"#),
            Ok((1, false))
        );
    }

    #[test]
    fn counts_expanded_matcher_values() {
        assert_eq!(
            validate_source(
                br#"{"version":3,"rules":[{"domain_suffix":["a.com","b.com"],"ip_cidr":["10.0.0.0/8"]}]}"#
            ),
            Ok((3, true))
        );
    }

    #[test]
    fn rejects_html_and_empty_rules() {
        assert!(validate_source(b"<html>not a rule set</html>").is_err());
        assert!(validate_source(br#"{"version":3,"rules":[]}"#).is_err());
    }

    #[test]
    fn converts_clash_list_and_payload_yaml_to_singbox_source() {
        let input = br#"
# classical list
DOMAIN,api.openai.com,PROXY
DOMAIN-SUFFIX,.chatgpt.com
IP-CIDR,10.0.0.0/8,no-resolve
payload:
  - 'DOMAIN-KEYWORD,openai'
  - PROCESS-NAME,ChatGPT.exe
"#;
        let (source, count) = convert_clash_list_to_source(input).unwrap();
        assert_eq!(count, 5);
        assert_eq!(validate_source(&source), Ok((5, true)));
        let value: serde_json::Value = serde_json::from_slice(&source).unwrap();
        assert_eq!(value["rules"][0]["domain_suffix"][0], "chatgpt.com");
        assert_eq!(value["rules"][0]["process_name"][0], "ChatGPT.exe");
    }

    #[test]
    fn clash_list_conversion_rejects_only_meta_rules() {
        assert!(convert_clash_list_to_source(b"GEOIP,CN\nMATCH,DIRECT\n").is_err());
    }

    #[test]
    fn decompiles_binary_srs_with_bundled_core_when_available() {
        let Some(core) = crate::core::find_bundled_core(None, crate::core::CoreKind::SingBox)
        else {
            return;
        };
        const SRS: &[u8] = &[
            0x53, 0x52, 0x53, 0x02, 0x78, 0xda, 0x62, 0x64, 0x60, 0x62, 0x60, 0x64, 0x00, 0x03,
            0x01, 0x08, 0x83, 0x71, 0xd5, 0xaa, 0x55, 0x3c, 0xb9, 0xf9, 0xc9, 0x7a, 0xa9, 0x39,
            0x05, 0xb9, 0x89, 0x15, 0xa9, 0x5c, 0xff, 0x19, 0x00, 0x01, 0x00, 0x00, 0xff, 0xff,
            0x4d, 0xcc, 0x07, 0x83,
        ];
        let path = std::env::temp_dir().join(format!(
            "satelite-test-{}-{}.srs",
            std::process::id(),
            now_secs()
        ));
        std::fs::write(&path, SRS).unwrap();
        let result = decompile_srs(&core, &path).and_then(|bytes| validate_source(&bytes));
        let _ = std::fs::remove_file(path);
        assert_eq!(result, Ok((1, false)));
    }
}
