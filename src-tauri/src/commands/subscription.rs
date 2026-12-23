use crate::domain::{
    ManualNodeDraft, ProxyNode, SubscriptionDetail, SubscriptionSource, SubscriptionView,
};
use crate::services::import::{
    canonical_subscription_url, import_from_custom, import_from_file, import_from_file_with_id,
    import_from_node, import_from_text, import_from_url_with_id, SubscriptionProxy,
};
use crate::state::AppState;
use crate::subscription::node_to_draft;
use serde::Serialize;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use tauri::State;
use tokio::sync::watch;

pub(crate) type RequestRebuild<'a> = &'a (dyn Fn() + Sync);

#[derive(Debug, Clone, Serialize)]
pub struct ImportResult {
    pub subscription: SubscriptionView,
    pub node_count: u32,
    pub skipped_count: u32,
    /// Skipped-node details (name + reason) for the UI report dialog.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub skipped: Vec<crate::domain::SkippedProxy>,
}

#[derive(Debug, Serialize)]
pub struct SubscriptionUrlEntry {
    pub id: String,
    pub url: String,
}

type SharedRefreshResult = Result<ImportResult, String>;
type RefreshSender = watch::Sender<Option<SharedRefreshResult>>;

static REFRESH_FLIGHTS: OnceLock<Mutex<HashMap<String, RefreshSender>>> = OnceLock::new();

fn active_subscription_proxy(state: &AppState) -> Result<Option<SubscriptionProxy>, String> {
    #[cfg(all(windows, feature = "flutter-preview"))]
    if crate::flutter_backend::active() {
        return Ok(state.preview_subscription_proxy());
    }
    if !state.is_core_running() {
        return Ok(None);
    }
    state
        .with_store(|store| {
            if store.settings.runtime_source().is_custom() {
                return Ok(None);
            }
            let Some(password) = store
                .settings
                .clash_api_secret
                .clone()
                .filter(|secret| !secret.trim().is_empty())
            else {
                return Ok(None);
            };
            Ok(Some(SubscriptionProxy {
                port: crate::config::subscription_proxy_port(
                    store.settings.mixed_port,
                    store.settings.api_port,
                    &store.settings.extra_inbounds,
                ),
                username: crate::config::SUBSCRIPTION_PROXY_USERNAME.into(),
                password,
            }))
        })
        .map_err(|error| error.to_string())
}

enum RefreshFlight {
    Leader(RefreshLeader),
    Follower(watch::Receiver<Option<SharedRefreshResult>>),
}

struct RefreshLeader {
    id: String,
    sender: RefreshSender,
    finished: bool,
}

impl RefreshLeader {
    fn finish(mut self, result: SharedRefreshResult) -> SharedRefreshResult {
        self.sender.send_replace(Some(result.clone()));
        remove_refresh_flight(&self.id, &self.sender);
        self.finished = true;
        result
    }
}

impl Drop for RefreshLeader {
    fn drop(&mut self) {
        if self.finished {
            return;
        }
        self.sender
            .send_replace(Some(Err("订阅更新任务已取消".into())));
        remove_refresh_flight(&self.id, &self.sender);
    }
}

fn refresh_flights() -> &'static Mutex<HashMap<String, RefreshSender>> {
    REFRESH_FLIGHTS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn begin_refresh_flight(id: &str) -> Result<RefreshFlight, String> {
    let mut flights = refresh_flights()
        .lock()
        .map_err(|_| "subscription refresh lock poisoned".to_string())?;
    if let Some(sender) = flights.get(id) {
        return Ok(RefreshFlight::Follower(sender.subscribe()));
    }
    let (sender, _) = watch::channel(None);
    flights.insert(id.to_string(), sender.clone());
    Ok(RefreshFlight::Leader(RefreshLeader {
        id: id.to_string(),
        sender,
        finished: false,
    }))
}

fn remove_refresh_flight(id: &str, sender: &RefreshSender) {
    let Ok(mut flights) = refresh_flights().lock() else {
        return;
    };
    if flights
        .get(id)
        .is_some_and(|current| current.same_channel(sender))
    {
        flights.remove(id);
    }
}

async fn wait_for_refresh(
    mut receiver: watch::Receiver<Option<SharedRefreshResult>>,
) -> SharedRefreshResult {
    loop {
        if let Some(result) = receiver.borrow().clone() {
            return result;
        }
        receiver
            .changed()
            .await
            .map_err(|_| "订阅更新任务已取消".to_string())?;
    }
}

#[tauri::command(async)]
pub fn list_subscriptions(state: State<'_, AppState>) -> Result<Vec<SubscriptionView>, String> {
    state
        .with_store(|store| Ok(store.subscriptions.iter().map(|s| s.to_view()).collect()))
        .map_err(|e| e.to_string())
}

#[tauri::command(async)]
pub fn list_subscription_urls(
    state: State<'_, AppState>,
) -> Result<Vec<SubscriptionUrlEntry>, String> {
    state
        .with_store(|store| {
            Ok(store
                .subscriptions
                .iter()
                .filter_map(|subscription| match &subscription.source {
                    SubscriptionSource::Url { url } => Some(SubscriptionUrlEntry {
                        id: subscription.id.clone(),
                        url: url.clone(),
                    }),
                    _ => None,
                })
                .collect())
        })
        .map_err(|error| error.to_string())
}

#[tauri::command(async)]
pub fn get_subscription(
    state: State<'_, AppState>,
    id: String,
) -> Result<SubscriptionDetail, String> {
    get_subscription_for_state(&state, &id)
}

pub(crate) fn get_subscription_for_state(
    state: &AppState,
    id: &str,
) -> Result<SubscriptionDetail, String> {
    state
        .with_store(|store| {
            let mut detail = store
                .get_subscription(id)
                .map(|s| s.to_detail())
                .ok_or_else(|| crate::error::AppError::NotFound(id.to_owned()))?;
            if detail.source_kind == "node" {
                detail.node = store
                    .nodes
                    .iter()
                    .find(|n| n.subscription_id == id)
                    .map(|n| node_to_draft(&n.node));
            }
            Ok(detail)
        })
        .map_err(|e| e.to_string())
}

#[tauri::command]
pub async fn add_subscription_url(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    name: Option<String>,
    url: String,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
) -> Result<ImportResult, String> {
    add_subscription_url_for_state(
        &state,
        &|| request_rebuild(&app),
        name,
        url,
        via_proxy,
        auto_update,
        auto_update_interval_min,
        user_agent,
    )
    .await
}

pub(crate) async fn add_subscription_url_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    name: Option<String>,
    url: String,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
) -> Result<ImportResult, String> {
    let via = via_proxy.unwrap_or(false);
    let canonical = canonical_subscription_url(&url);
    let existing_id = state
        .with_store(|store| {
            Ok(store
                .subscriptions
                .iter()
                .find_map(|subscription| match &subscription.source {
                    SubscriptionSource::Url { url: existing_url }
                        if canonical.is_some()
                            && canonical_subscription_url(existing_url) == canonical =>
                    {
                        Some(subscription.id.clone())
                    }
                    _ => None,
                }))
        })
        .map_err(|e| e.to_string())?;
    let subscription_proxy = active_subscription_proxy(state)?;
    let mut outcome =
        import_from_url_with_id(name, url, existing_id, via, subscription_proxy, user_agent)
            .await
            .map_err(|e| e.to_string())?;
    apply_auto_update_prefs(
        &mut outcome.subscription,
        auto_update.unwrap_or(false),
        auto_update_interval_min.unwrap_or(1440),
    );
    persist_import(state, rebuild, outcome)
}

#[tauri::command]
pub async fn add_subscription_file(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    name: Option<String>,
    path: String,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
) -> Result<ImportResult, String> {
    let _ = (auto_update, auto_update_interval_min);
    add_subscription_file_for_state(&state, &|| request_rebuild(&app), name, path).await
}

pub(crate) async fn add_subscription_file_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    name: Option<String>,
    path: String,
) -> Result<ImportResult, String> {
    let outcome = import_file_blocking(name, PathBuf::from(path), None).await?;
    persist_import(state, rebuild, outcome)
}

#[tauri::command]
pub async fn add_subscription_text(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    name: Option<String>,
    content: String,
) -> Result<ImportResult, String> {
    add_subscription_text_for_state(&state, &|| request_rebuild(&app), name, content).await
}

pub(crate) async fn add_subscription_text_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    name: Option<String>,
    content: String,
) -> Result<ImportResult, String> {
    let outcome = import_text_blocking(name, content, None).await?;
    persist_import(state, rebuild, outcome)
}

/// Clipboard imports append to an existing profile; never create/activate one.
#[tauri::command(async)]
pub fn append_clipboard_nodes(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    content: String,
    subscription_id: Option<String>,
) -> Result<ImportResult, String> {
    append_clipboard_nodes_for_state(&state, &|| request_rebuild(&app), content, subscription_id)
}

pub(crate) fn append_clipboard_nodes_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    content: String,
    subscription_id: Option<String>,
) -> Result<ImportResult, String> {
    if content.len() > 8 * 1024 * 1024 {
        return Err("粘贴内容超过 8 MB 限制".into());
    }
    let parsed = crate::subscription::parse_subscription(&content)
        .map_err(|_| "无法解析节点分享链接，请检查格式".to_string())?;
    if !matches!(
        parsed.format,
        crate::domain::SubscriptionFormat::UriList
            | crate::domain::SubscriptionFormat::Base64UriList
    ) {
        return Err("请粘贴节点分享链接，而不是完整配置".into());
    }
    let node_count = parsed.nodes.len() as u32;
    let skipped_count = parsed.skipped.len() as u32;
    let view = state
        .with_store_mut(|store| {
            let id = store.append_nodes_to_profile(subscription_id.as_deref(), parsed.nodes)?;
            Ok(store
                .get_subscription(&id)
                .expect("validated profile")
                .to_view())
        })
        .map_err(|e| e.to_string())?;
    if view.enabled && state.is_core_running() {
        rebuild();
    }
    Ok(ImportResult {
        subscription: view,
        node_count,
        skipped_count,
        skipped: Vec::new(),
    })
}

#[tauri::command]
pub async fn add_subscription_node(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    name: Option<String>,
    uri: Option<String>,
    node: Option<ManualNodeDraft>,
) -> Result<ImportResult, String> {
    add_node_subscription_for_state(&state, &|| request_rebuild(&app), name, uri, node).await
}

pub(crate) async fn add_node_subscription_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    name: Option<String>,
    uri: Option<String>,
    node: Option<ManualNodeDraft>,
) -> Result<ImportResult, String> {
    let preference = node.as_ref().and_then(|draft| draft.preferred_core.clone());
    if let Some(raw) = preference.as_deref() {
        crate::domain::validate_preferred_core_value(raw).map_err(|e| e.to_string())?;
    }
    let outcome = import_node_blocking(name, uri, node, None).await?;
    let preference = match preference {
        Some(raw) => {
            let node = outcome
                .nodes
                .first()
                .ok_or_else(|| "手动节点为空".to_string())?;
            Some(
                crate::core_selection::validate_node_override(node, &raw)
                    .map_err(|e| e.to_string())?,
            )
        }
        None => None,
    };
    persist_import_replacing(state, rebuild, outcome, None, preference)
}

/// Add a complete custom config ("自定义配置"). The kernel type (sing-box /
/// mihomo / Xray) is detected from the body itself.
#[tauri::command]
pub async fn add_subscription_custom(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    name: Option<String>,
    content: Option<String>,
    path: Option<String>,
) -> Result<ImportResult, String> {
    add_subscription_custom_for_state(&state, &|| request_rebuild(&app), name, content, path).await
}

pub(crate) async fn add_subscription_custom_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    name: Option<String>,
    content: Option<String>,
    path: Option<String>,
) -> Result<ImportResult, String> {
    let body = load_inline_body(content, path).await?;
    let outcome = import_custom_blocking(name, body, None).await?;
    persist_import(state, rebuild, outcome)
}

#[tauri::command(async)]
pub fn read_import_file(path: String) -> Result<String, String> {
    read_import_file_for_path(&path)
}

pub(crate) fn read_import_file_for_path(path: &str) -> Result<String, String> {
    let path = PathBuf::from(path.trim());
    if !path.exists() {
        return Err(format!("file not found: {}", path.display()));
    }
    let meta = std::fs::metadata(&path).map_err(|e| e.to_string())?;
    if meta.len() as usize > 8 * 1024 * 1024 {
        return Err("file too large (max 8 MB)".into());
    }
    std::fs::read_to_string(&path).map_err(|e| e.to_string())
}

/// Update existing subscription. Keeps stable id. Re-imports nodes.
#[tauri::command]
pub async fn update_subscription(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: String,
    name: Option<String>,
    kind: String,
    url: Option<String>,
    path: Option<String>,
    content: Option<String>,
    uri: Option<String>,
    node: Option<ManualNodeDraft>,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
) -> Result<ImportResult, String> {
    update_subscription_for_state(
        &state,
        &|| request_rebuild(&app),
        id,
        name,
        kind,
        url,
        path,
        content,
        uri,
        node,
        via_proxy,
        auto_update,
        auto_update_interval_min,
        user_agent,
    )
    .await
}

pub(crate) async fn update_subscription_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    id: String,
    name: Option<String>,
    kind: String,
    url: Option<String>,
    path: Option<String>,
    content: Option<String>,
    uri: Option<String>,
    node: Option<ManualNodeDraft>,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
) -> Result<ImportResult, String> {
    let existing = state
        .with_store(|store| {
            store
                .get_subscription(&id)
                .cloned()
                .ok_or_else(|| crate::error::AppError::NotFound(id.clone()))
        })
        .map_err(|e| e.to_string())?;

    let display_name = name
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|| existing.name.clone());

    let via = via_proxy.unwrap_or(existing.via_proxy);
    let subscription_proxy = active_subscription_proxy(state)?;

    let kind = kind.to_ascii_lowercase();
    let preference = if kind == "node" {
        node.as_ref().and_then(|draft| draft.preferred_core.clone())
    } else {
        None
    };
    if let Some(raw) = preference.as_deref() {
        crate::domain::validate_preferred_core_value(raw).map_err(|e| e.to_string())?;
    }
    let (outcome, replaced_id, replaced_enabled) = match kind.as_str() {
        "url" => {
            let url = url
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().to_string())
                .ok_or_else(|| "url is required".to_string())?;
            let duplicate = state
                .with_store(|store| {
                    Ok(store.subscriptions.iter().find_map(|subscription| {
                        if subscription.id == id {
                            return None;
                        }
                        match &subscription.source {
                            SubscriptionSource::Url { url: existing_url }
                                if canonical_subscription_url(existing_url)
                                    == canonical_subscription_url(&url) =>
                            {
                                Some((subscription.id.clone(), subscription.enabled))
                            }
                            _ => None,
                        }
                    }))
                })
                .map_err(|e| e.to_string())?;
            let target_id = duplicate
                .as_ref()
                .map(|(duplicate_id, _)| duplicate_id.clone())
                .unwrap_or_else(|| id.clone());
            let outcome = import_from_url_with_id(
                Some(display_name),
                url,
                Some(target_id),
                via,
                subscription_proxy,
                user_agent,
            )
            .await
            .map_err(|e| e.to_string())?;
            let replaced_enabled = duplicate.as_ref().is_some_and(|(_, enabled)| *enabled);
            (outcome, duplicate.map(|_| id.clone()), replaced_enabled)
        }
        "file" => {
            let path = path
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().to_string())
                .ok_or_else(|| "path is required".to_string())?;
            let mut o =
                import_file_blocking(Some(display_name), PathBuf::from(path), Some(id.clone()))
                    .await?;
            o.subscription.via_proxy = false;
            (o, None, false)
        }
        "text" => {
            let content = content
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().to_string())
                .ok_or_else(|| "content is required".to_string())?;
            let mut o = import_text_blocking(Some(display_name), content, Some(id.clone())).await?;
            o.subscription.via_proxy = false;
            (o, None, false)
        }
        "node" => {
            let metadata_node = if uri.as_deref().map_or(true, |value| value.trim().is_empty()) {
                if let Some(draft) = node.as_ref() {
                    state
                        .with_store(|store| {
                            Ok(store
                                .nodes
                                .iter()
                                .find(|entry| entry.subscription_id == id)
                                .and_then(|entry| {
                                    let mut incoming = draft.clone();
                                    incoming.preferred_core = None;
                                    (incoming == node_to_draft(&entry.node)
                                        && existing.name == display_name)
                                        .then(|| entry.node.clone())
                                }))
                        })
                        .map_err(|e| e.to_string())?
                } else {
                    None
                }
            } else {
                None
            };
            let mut o =
                import_node_blocking(Some(display_name), uri, node, Some(id.clone())).await?;
            if let Some(original) = metadata_node {
                o.nodes = vec![original];
                o.subscription.source = existing.source.clone();
            }
            o.subscription.via_proxy = false;
            (o, None, false)
        }
        "custom" | "singbox" => {
            let body = load_inline_body(content, path).await?;
            let mut o = import_custom_blocking(Some(display_name), body, Some(id.clone())).await?;
            o.subscription.via_proxy = false;
            (o, None, false)
        }
        _ => return Err("kind must be url, file, text, node, or singbox".into()),
    };

    let mut outcome = outcome;
    outcome.subscription.enabled = existing.enabled || replaced_enabled;
    if outcome.subscription.source.is_remote() {
        apply_auto_update_prefs(
            &mut outcome.subscription,
            auto_update.unwrap_or(existing.auto_update),
            auto_update_interval_min.unwrap_or(existing.auto_update_interval_min),
        );
    } else {
        outcome.subscription.auto_update = false;
    }

    let preference = match preference {
        Some(raw) => {
            let node = outcome
                .nodes
                .first()
                .ok_or_else(|| "手动节点为空".to_string())?;
            Some(
                crate::core_selection::validate_node_override(node, &raw)
                    .map_err(|e| e.to_string())?,
            )
        }
        None => None,
    };
    persist_import_replacing(state, rebuild, outcome, replaced_id.as_deref(), preference)
}

#[tauri::command]
pub async fn refresh_subscription(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: String,
    via_proxy: Option<bool>,
) -> Result<ImportResult, String> {
    refresh_subscription_for_state(&state, &|| request_rebuild(&app), id, via_proxy).await
}

fn apply_auto_update_prefs(
    sub: &mut crate::domain::Subscription,
    auto_update: bool,
    interval_min: u32,
) {
    sub.auto_update = auto_update;
    sub.auto_update_interval_min = interval_min.max(1);
}

/// Internal refresh used by the auto-update scheduler (no Tauri State).
pub async fn refresh_subscription_by_id(
    app: &tauri::AppHandle,
    state: &AppState,
    id: &str,
) -> Result<ImportResult, String> {
    refresh_subscription_for_state(state, &|| request_rebuild(app), id.to_string(), None).await
}

pub(crate) async fn refresh_subscription_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    id: String,
    via_proxy: Option<bool>,
) -> Result<ImportResult, String> {
    match begin_refresh_flight(&id)? {
        RefreshFlight::Follower(receiver) => wait_for_refresh(receiver).await,
        RefreshFlight::Leader(leader) => {
            let result = refresh_subscription_once(state, rebuild, id, via_proxy).await;
            leader.finish(result)
        }
    }
}

async fn refresh_subscription_once(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    id: String,
    via_proxy: Option<bool>,
) -> Result<ImportResult, String> {
    let existing = state
        .with_store(|store| {
            store
                .get_subscription(&id)
                .cloned()
                .ok_or_else(|| crate::error::AppError::NotFound(id.clone()))
        })
        .map_err(|e| e.to_string())?;

    let via = via_proxy.unwrap_or(existing.via_proxy);
    let subscription_proxy = active_subscription_proxy(state)?;

    let mut outcome = match &existing.source {
        crate::domain::SubscriptionSource::Url { url } => import_from_url_with_id(
            Some(existing.name.clone()),
            url.clone(),
            Some(id.clone()),
            via,
            subscription_proxy,
            existing.user_agent.clone(),
        )
        .await
        .map_err(|e| e.to_string())?,
        crate::domain::SubscriptionSource::File { path } => {
            import_file_blocking(
                Some(existing.name.clone()),
                PathBuf::from(path),
                Some(id.clone()),
            )
            .await?
        }
        crate::domain::SubscriptionSource::Text { content } => {
            import_text_blocking(
                Some(existing.name.clone()),
                content.clone(),
                Some(id.clone()),
            )
            .await?
        }
        crate::domain::SubscriptionSource::Node { uri } => {
            let draft = if uri.is_none() {
                state
                    .with_store(|store| {
                        Ok(store
                            .nodes
                            .iter()
                            .find(|n| n.subscription_id == id)
                            .map(|n| node_to_draft(&n.node)))
                    })
                    .map_err(|e| e.to_string())?
            } else {
                None
            };
            import_node_blocking(
                Some(existing.name.clone()),
                uri.clone(),
                draft,
                Some(id.clone()),
            )
            .await?
        }
        crate::domain::SubscriptionSource::Custom { content, .. } => {
            import_custom_blocking(
                Some(existing.name.clone()),
                content.clone(),
                Some(id.clone()),
            )
            .await?
        }
    };
    let latest = state
        .with_store(|store| {
            store
                .get_subscription(&id)
                .cloned()
                .ok_or_else(|| crate::error::AppError::NotFound(id.clone()))
        })
        .map_err(|error| error.to_string())?;
    if latest.source != existing.source {
        return Err("订阅地址或文件已在更新期间改变，已丢弃旧结果".into());
    }
    outcome.subscription.name = latest.name;
    outcome.subscription.enabled = latest.enabled;
    outcome.subscription.via_proxy = via_proxy.unwrap_or(latest.via_proxy);
    outcome.subscription.user_agent = latest.user_agent;
    outcome.subscription.id = id;
    apply_auto_update_prefs(
        &mut outcome.subscription,
        latest.auto_update,
        latest.auto_update_interval_min,
    );
    persist_import(state, rebuild, outcome)
}

async fn import_file_blocking(
    name: Option<String>,
    path: PathBuf,
    existing_id: Option<String>,
) -> Result<crate::services::import::ImportOutcome, String> {
    tauri::async_runtime::spawn_blocking(move || {
        if existing_id.is_some() {
            import_from_file_with_id(name, &path, existing_id)
        } else {
            import_from_file(name, &path)
        }
        .map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("subscription file task: {error}"))?
}

async fn import_text_blocking(
    name: Option<String>,
    content: String,
    existing_id: Option<String>,
) -> Result<crate::services::import::ImportOutcome, String> {
    tauri::async_runtime::spawn_blocking(move || {
        import_from_text(name, content, existing_id).map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("subscription text task: {error}"))?
}

async fn import_node_blocking(
    name: Option<String>,
    uri: Option<String>,
    node: Option<ManualNodeDraft>,
    existing_id: Option<String>,
) -> Result<crate::services::import::ImportOutcome, String> {
    tauri::async_runtime::spawn_blocking(move || {
        import_from_node(name, uri, node, existing_id).map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("subscription node task: {error}"))?
}

async fn import_custom_blocking(
    name: Option<String>,
    content: String,
    existing_id: Option<String>,
) -> Result<crate::services::import::ImportOutcome, String> {
    tauri::async_runtime::spawn_blocking(move || {
        import_from_custom(name, content, existing_id).map_err(|error| error.to_string())
    })
    .await
    .map_err(|error| format!("subscription custom-config task: {error}"))?
}

async fn load_inline_body(content: Option<String>, path: Option<String>) -> Result<String, String> {
    if let Some(content) = content.filter(|s| !s.trim().is_empty()) {
        return Ok(content);
    }
    let path = path
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| "content or path is required".to_string())?;
    tauri::async_runtime::spawn_blocking(move || {
        let path = PathBuf::from(path);
        if !path.exists() {
            return Err(format!("file not found: {}", path.display()));
        }
        std::fs::read_to_string(&path).map_err(|e| e.to_string())
    })
    .await
    .map_err(|error| format!("read file task: {error}"))?
}

#[tauri::command(async)]
pub fn remove_subscription(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: String,
) -> Result<(), String> {
    remove_subscription_for_state(&state, &|| request_rebuild(&app), &id)
}

pub(crate) fn remove_subscription_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    id: &str,
) -> Result<(), String> {
    let before = enabled_flags(state);
    state
        .with_store_mut(|store| store.remove_subscription(id))
        .map_err(|e| e.to_string())?;
    crate::config::remove_custom_config(&state.app_data_dir, id);
    crate::config::remove_raw_subscription(&state.app_data_dir, id);
    queue_rebuild_if_enabled_set_changed(state, rebuild, &before, "remove");
    Ok(())
}

/// Verbatim config body of a subscription, as last fetched / pasted — powers
/// the "view raw config" modal. Node profiles have no config body (None);
/// text / custom profiles fall back to their stored content when the raw
/// file predates this feature.
/// Resolve the stored verbatim body of a subscription: the raw snapshot
/// file when present; text/custom profiles fall back to their stored
/// content (profiles whose file predates the snapshot feature). Node
/// profiles have no config body at all.
fn stored_raw_body(state: &AppState, store: &crate::storage::AppStore, id: &str) -> Option<String> {
    let sub = store.get_subscription(id)?;
    match &sub.source {
        SubscriptionSource::Node { .. } => None,
        SubscriptionSource::Text { content } | SubscriptionSource::Custom { content, .. } => Some(
            std::fs::read_to_string(crate::config::raw_subscription_path(
                &state.app_data_dir,
                id,
            ))
            .unwrap_or_else(|_| content.clone()),
        ),
        _ => std::fs::read_to_string(crate::config::raw_subscription_path(
            &state.app_data_dir,
            id,
        ))
        .ok()
        .filter(|body| !body.trim().is_empty()),
    }
}

#[tauri::command(async)]
pub fn get_subscription_raw_config(
    state: State<'_, AppState>,
    id: String,
) -> Result<Option<String>, String> {
    raw_config_for_state(&state, &id)
}

pub(crate) fn raw_config_for_state(state: &AppState, id: &str) -> Result<Option<String>, String> {
    state
        .with_store(|store| Ok(stored_raw_body(state, store, id)))
        .map_err(|e| e.to_string())
}

/// Per-core node-support stats for a subscription's raw body — the
/// "内核支持详情" panel. Re-parses the body with the current parser and
/// evaluates each node against all three cores' support predicates.
#[tauri::command(async)]
pub fn get_subscription_core_support(
    state: State<'_, AppState>,
    id: String,
) -> Result<Option<crate::services::core_support::CoreSupportReport>, String> {
    get_subscription_core_support_for_state(&state, &id)
}

pub(crate) fn get_subscription_core_support_for_state(
    state: &AppState,
    id: &str,
) -> Result<Option<crate::services::core_support::CoreSupportReport>, String> {
    let body = state
        .with_store(|store| {
            // NotFound for a bad id; None for node profiles (no body).
            if store.get_subscription(id).is_none() {
                return Err(crate::error::AppError::NotFound(id.to_string()));
            }
            Ok(stored_raw_body(state, store, id))
        })
        .map_err(|e| e.to_string())?;
    match body {
        None => Ok(None),
        Some(body) => crate::services::core_support::core_support_report(&body)
            .map(Some)
            .map_err(|e| e.to_string()),
    }
}

#[tauri::command(async)]
pub fn list_subscription_nodes(
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<ProxyNode>, String> {
    list_subscription_nodes_for_state(&state, &id)
}

pub(crate) fn list_subscription_nodes_for_state(
    state: &AppState,
    id: &str,
) -> Result<Vec<ProxyNode>, String> {
    state
        .with_store(|store| {
            Ok(store
                .nodes
                .iter()
                .filter(|n| n.subscription_id == id)
                .map(|n| {
                    // Generation-only fields — keep the wire payload lean.
                    let mut node = n.node.clone();
                    node.raw = None;
                    node.server_dns = None;
                    node
                })
                .collect())
        })
        .map_err(|e| e.to_string())
}

fn persist_import(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    outcome: crate::services::import::ImportOutcome,
) -> Result<ImportResult, String> {
    persist_import_replacing(state, rebuild, outcome, None, None)
}

fn persist_import_replacing(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    outcome: crate::services::import::ImportOutcome,
    remove_id: Option<&str>,
    node_preference: Option<Option<String>>,
) -> Result<ImportResult, String> {
    if let crate::domain::SubscriptionSource::Custom { content, kind } =
        &outcome.subscription.source
    {
        crate::config::write_custom_config(
            &state.app_data_dir,
            &outcome.subscription.id,
            content,
            *kind,
        )
        .map_err(|e| e.to_string())?;
    }
    // Persist the verbatim body for the "view raw config" modal — URL / file
    // imports would otherwise discard it after parsing. Best-effort: a write
    // failure must not fail the import itself.
    let raw_body = outcome.raw_body.clone();
    let raw_id = outcome.subscription.id.clone();
    let sub_id = outcome.subscription.id.clone();
    let skipped_detail = outcome.skipped.clone();
    let (view, node_set_changed, policy_changed) = state
        .with_store_mut(|store| {
            let mut outcome = outcome;
            if let Some(Some(core)) = node_preference.as_ref() {
                let mut effective = outcome.nodes.clone();
                crate::config::apply_udp_node_compatibility(
                    &mut effective,
                    store.settings.udp_tls_compat,
                );
                let node = effective
                    .first()
                    .ok_or_else(|| crate::error::AppError::Config("手动节点为空".into()))?;
                crate::core_selection::validate_node_override(node, core)?;
            }
            let node_ids_before = store.enabled_node_ids_sorted();
            let preferences_before = store.settings.node_core_overrides.clone();
            let config_snapshot = |nodes: Vec<crate::domain::ProxyNode>| {
                let mut nodes = nodes;
                for node in &mut nodes {
                    node.latency_ms = None;
                    node.latency_at = None;
                }
                nodes.sort_by(|a, b| a.id.cmp(&b.id));
                serde_json::to_value(nodes).ok()
            };
            let nodes_before = config_snapshot(store.enabled_nodes());
            let policy_before = store.enabled_clash_configs();
            if let Some(remove_id) = remove_id.filter(|remove_id| *remove_id != sub_id) {
                for entry in store
                    .nodes
                    .iter()
                    .filter(|entry| entry.subscription_id == remove_id)
                {
                    store.settings.node_core_overrides.remove(&entry.node.id);
                }
                store
                    .subscriptions
                    .retain(|subscription| subscription.id != remove_id);
                store.nodes.retain(|node| node.subscription_id != remove_id);
                store.clear_node_customizations_for_subscription(remove_id);
            }
            let is_new = !store
                .subscriptions
                .iter()
                .any(|s| s.id == outcome.subscription.id);
            if is_new {
                store.prepare_new_subscription_enabled(&mut outcome.subscription);
            }
            store.upsert_subscription(outcome.subscription, outcome.nodes)?;
            if let Some(preference) = node_preference {
                if let Some(entry) = store
                    .nodes
                    .iter()
                    .find(|entry| entry.subscription_id == sub_id)
                {
                    let node_id = entry.node.id.clone();
                    if let Some(core) = preference {
                        let mut effective = vec![entry.node.clone()];
                        crate::config::apply_udp_node_compatibility(
                            &mut effective,
                            store.settings.udp_tls_compat,
                        );
                        crate::core_selection::validate_node_override(&effective[0], &core)?;
                        store.settings.node_core_overrides.insert(node_id, core);
                    } else {
                        store.settings.node_core_overrides.remove(&node_id);
                    }
                }
            }
            store.ensure_subscription_enable_policy();
            store.ensure_current_node_valid();
            let node_ids_after = store.enabled_node_ids_sorted();
            let policy_after = store.enabled_clash_configs();
            let view = store
                .get_subscription(&sub_id)
                .map(|s| s.to_view())
                .ok_or_else(|| crate::error::AppError::NotFound(sub_id.clone()))?;
            let result = (
                view,
                node_ids_before != node_ids_after
                    || nodes_before != config_snapshot(store.enabled_nodes())
                    || preferences_before != store.settings.node_core_overrides,
                policy_before != policy_after,
            );
            Ok(result)
        })
        .map_err(|e| e.to_string())?;
    if let Some(body) = raw_body {
        if let Err(error) =
            crate::config::write_raw_subscription(&state.app_data_dir, &raw_id, &body)
        {
            crate::app_log::warn(
                "subscription",
                format!("{raw_id}: 保存原始配置失败：{error}"),
            );
        }
    }
    if node_set_changed || policy_changed {
        // Node ids are content hashes, so a refreshed subscription may rename
        // or rotate nodes. The running core still holds outbounds built from
        // the old ids: without a rebuild, traffic rows lose their display
        // names (raw node-… tags) and stale outbounds can dial servers the
        // provider has already retired. A Clash policy update also requires a
        // rebuild even when the node ids stay identical; otherwise the live
        // core keeps the previous groups/rules/providers. Same debounced queue
        // rule edits use — several subscriptions updating together produce one
        // rebuild.
        crate::app_log::info(
            "subscription",
            format!(
                "{sub_id}: subscription data changed (nodes={node_set_changed}, policy={policy_changed}); queued core rebuild"
            ),
        );
        rebuild();
    }
    let node_count = view.node_count;
    let skipped_count = view.skipped_count;
    Ok(ImportResult {
        subscription: view,
        node_count,
        skipped_count,
        skipped: skipped_detail,
    })
}

/// Homepage ··· → 指定配置. `source` is `generated` or `singbox:<id>`.
/// Restarts the core when it is already running so the new file takes effect.
#[tauri::command]
pub async fn set_runtime_source(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    source: String,
) -> Result<crate::domain::AppSettings, String> {
    use crate::domain::RuntimeSource;
    use tauri::Manager;

    let parsed = RuntimeSource::parse(&source);
    state
        .with_store_mut(|store| {
            store.set_runtime_source(parsed)?;
            Ok(store.settings.clone())
        })
        .map_err(|e| e.to_string())?;

    if state.is_core_running() {
        let resource_dir = app.path().resource_dir().ok();
        let worker = app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            let state = worker
                .try_state::<AppState>()
                .ok_or_else(|| "app state unavailable".to_string())?;
            state
                .restart_proxy(resource_dir.as_deref())
                .map_err(|e| e.to_string())?;
            Ok::<(), String>(())
        })
        .await
        .map_err(|e| format!("switch config task: {e}"))??;
    }

    state
        .with_store(|store| Ok(store.settings.clone()))
        .map_err(|e| e.to_string())
}

pub(crate) fn set_runtime_source_for_state(
    state: &AppState,
    source: &str,
) -> Result<crate::domain::AppSettings, String> {
    use crate::domain::RuntimeSource;

    let parsed = RuntimeSource::parse(source);
    state
        .with_store_mut(|store| {
            store.set_runtime_source(parsed)?;
            Ok(store.settings.clone())
        })
        .map_err(|e| e.to_string())?;

    if state.is_core_running() {
        state
            .restart_proxy(state.resource_dir.as_deref())
            .map_err(|e| e.to_string())?;
    }

    state
        .with_store(|store| Ok(store.settings.clone()))
        .map_err(|e| e.to_string())
}

fn request_rebuild(app: &tauri::AppHandle) {
    crate::rule_apply::request_restart(app.clone(), Vec::new());
}

/// Queue a debounced core rebuild when a mutation changed the enabled
/// subscription set and the core is running. Without this, switching
/// subscriptions keeps the OLD node set live in the kernel while the UI
/// shows the new one — and through-kernel latency probes then fail
/// instantly for every node missing from the stale config.
pub(crate) fn queue_rebuild_if_enabled_set_changed(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    before: &[bool],
    reason: &str,
) {
    let changed = state
        .with_store(|store| {
            Ok(store
                .subscriptions
                .iter()
                .map(|s| s.enabled)
                .zip(before.iter().copied())
                .any(|(now, was)| now != was))
        })
        .unwrap_or(true);
    if changed && state.is_core_running() {
        crate::app_log::info(
            "subscription",
            format!("{reason}: enabled node set changed; queued core rebuild"),
        );
        rebuild();
    }
}

pub(crate) fn enabled_flags(state: &AppState) -> Vec<bool> {
    state
        .with_store(|store| Ok(store.subscriptions.iter().map(|s| s.enabled).collect()))
        .unwrap_or_default()
}

/// Click a config card: select a complete file, or select the generated pool.
/// A launch-source switch must restart even when enabled flags are unchanged;
/// the ordinary rule rebuild deliberately skips complete custom configs.
#[tauri::command]
pub async fn activate_subscription(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    id: String,
) -> Result<Vec<SubscriptionView>, String> {
    use tauri::Manager;

    let before = enabled_flags(&state);
    let resource_dir = app.path().resource_dir().ok();
    let worker = app.clone();
    let selected_id = id.clone();
    let (views, source_changed) = tauri::async_runtime::spawn_blocking(move || {
        let state = worker
            .try_state::<AppState>()
            .ok_or_else(|| "app state unavailable".to_string())?;
        state
            .activate_subscription(&selected_id, resource_dir.as_deref())
            .map_err(|e| e.to_string())
    })
    .await
    .map_err(|e| format!("activate config task: {e}"))??;
    if !source_changed {
        queue_rebuild_if_enabled_set_changed(&state, &|| request_rebuild(&app), &before, &id);
    }
    Ok(views)
}

/// Toggle Mix mode (multi-subscription enable). Turning off keeps first enabled only.
#[tauri::command(async)]
pub fn set_mix_mode(
    app: tauri::AppHandle,
    state: State<'_, AppState>,
    mix: bool,
) -> Result<crate::domain::AppSettings, String> {
    set_mix_mode_for_state(&state, &|| request_rebuild(&app), mix)
}

pub(crate) fn set_mix_mode_for_state(
    state: &AppState,
    rebuild: RequestRebuild<'_>,
    mix: bool,
) -> Result<crate::domain::AppSettings, String> {
    let before = enabled_flags(state);
    let settings = state
        .with_store_mut(|store| {
            store.set_mix_mode(mix)?;
            Ok(store.settings.clone())
        })
        .map_err(|e| e.to_string())?;
    queue_rebuild_if_enabled_set_changed(state, rebuild, &before, "mix-mode");
    Ok(settings)
}

#[cfg(test)]
mod refresh_flight_tests {
    use super::*;

    fn unique_id(name: &str) -> String {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        format!(
            "subscription-flight-{name}-{}-{}",
            std::process::id(),
            nonce
        )
    }

    #[tokio::test]
    async fn duplicate_refreshes_share_the_leader_result() {
        let id = unique_id("shared");
        let leader = match begin_refresh_flight(&id).unwrap() {
            RefreshFlight::Leader(leader) => leader,
            RefreshFlight::Follower(_) => panic!("first refresh must lead"),
        };
        let follower = match begin_refresh_flight(&id).unwrap() {
            RefreshFlight::Follower(receiver) => receiver,
            RefreshFlight::Leader(_) => panic!("duplicate refresh must follow"),
        };

        let result = leader.finish(Err("shared result".into()));
        assert_eq!(result.unwrap_err(), "shared result");
        assert_eq!(
            wait_for_refresh(follower).await.unwrap_err(),
            "shared result"
        );
        assert!(matches!(
            begin_refresh_flight(&id).unwrap(),
            RefreshFlight::Leader(_)
        ));
    }

    #[tokio::test]
    async fn cancelled_leader_releases_waiters_and_registry() {
        let id = unique_id("cancelled");
        let leader = match begin_refresh_flight(&id).unwrap() {
            RefreshFlight::Leader(leader) => leader,
            RefreshFlight::Follower(_) => panic!("first refresh must lead"),
        };
        let follower = match begin_refresh_flight(&id).unwrap() {
            RefreshFlight::Follower(receiver) => receiver,
            RefreshFlight::Leader(_) => panic!("duplicate refresh must follow"),
        };

        drop(leader);
        assert!(wait_for_refresh(follower)
            .await
            .unwrap_err()
            .contains("取消"));
        assert!(matches!(
            begin_refresh_flight(&id).unwrap(),
            RefreshFlight::Leader(_)
        ));
    }
}
