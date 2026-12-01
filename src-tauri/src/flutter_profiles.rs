use crate::commands::subscription::{self, ImportResult, RequestRebuild};
use crate::domain::{RuntimeSource, Subscription, SubscriptionSource, SubscriptionView};
use crate::error::AppError;
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::sync::atomic::{AtomicUsize, Ordering};

const PAGE_SIZE: usize = 64;

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct ListParams {
    #[serde(default)]
    offset: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GetParams {
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ActivateParams {
    id: String,
    #[serde(default)]
    offset: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UrlParams {
    name: Option<String>,
    url: String,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FileParams {
    name: Option<String>,
    path: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadFileParams {
    path: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TextParams {
    name: Option<String>,
    content: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RefreshParams {
    id: String,
    via_proxy: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct UpdateParams {
    id: String,
    kind: String,
    name: Option<String>,
    url: Option<String>,
    content: Option<String>,
    via_proxy: Option<bool>,
    auto_update: Option<bool>,
    auto_update_interval_min: Option<u32>,
    user_agent: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct MixParams {
    mix: bool,
    #[serde(default)]
    offset: usize,
}

#[derive(Serialize)]
struct ProfileRow {
    #[serde(flatten)]
    view: SubscriptionView,
    active: bool,
}

#[derive(Serialize)]
struct ProfileDetails {
    #[serde(flatten)]
    profile: ProfileRow,
    via_proxy: bool,
    used_bytes: Option<u64>,
    remaining_bytes: Option<u64>,
}

#[derive(Serialize)]
struct ProfilesSnapshot {
    profiles: Vec<ProfileRow>,
    offset: usize,
    previous_offset: Option<usize>,
    next_offset: Option<usize>,
    total: usize,
    remote_count: usize,
    active_count: usize,
    mix_mode: bool,
    runtime_source: &'static str,
    runtime_profile_id: Option<String>,
    current_node_id: Option<String>,
    running: bool,
    transitioning: bool,
}

fn is_active(profile: &Subscription, source: &RuntimeSource) -> bool {
    match source {
        RuntimeSource::Generated => profile.source.contributes_nodes() && profile.enabled,
        RuntimeSource::Singbox { id } => !profile.source.contributes_nodes() && profile.id == *id,
    }
}

fn display_text(text: &str, limit: usize) -> String {
    text.chars()
        .take(limit)
        .filter(|c| !c.is_control())
        .collect()
}

impl ProfileRow {
    fn from_subscription(profile: &Subscription, source: &RuntimeSource) -> Self {
        // Use the shared brief DTO but construct its display fields here.
        // The regular mapper can use parts of a URL, path, or pasted body as
        // display text. This IPC only needs the source category.
        let (source_kind, source_display, custom_kind) = match &profile.source {
            SubscriptionSource::Url { .. } => ("url", "链接订阅", None),
            SubscriptionSource::File { .. } => ("file", "本地文件", None),
            SubscriptionSource::Text { .. } => ("text", "粘贴文本", None),
            SubscriptionSource::Node { .. } => ("node", "单节点", None),
            SubscriptionSource::Custom { kind, .. } => ("custom", "自写配置", Some(kind.as_str())),
        };
        let mut traffic = profile.traffic.clone();
        if let Some(traffic) = &mut traffic {
            traffic.expire_text = traffic
                .expire_text
                .as_deref()
                .map(|text| display_text(text, 96));
        }
        Self {
            view: SubscriptionView {
                id: profile.id.clone(),
                name: display_text(&profile.name, 200),
                source_kind: source_kind.into(),
                source_display: source_display.into(),
                custom_kind: custom_kind.map(str::to_owned),
                last_update: profile.last_update,
                node_count: profile.node_count,
                enabled: profile.enabled,
                format: profile.format.as_deref().map(|text| display_text(text, 64)),
                skipped_count: profile.skipped_count,
                auto_update: profile.auto_update,
                auto_update_interval_min: profile.auto_update_interval_min.max(1),
                traffic,
                node_summary: None,
            },
            active: is_active(profile, source),
        }
    }
}

fn encode(reply: impl Serialize) -> Result<Value, String> {
    serde_json::to_value(reply).map_err(|_| "无法编码配置响应".into())
}

fn checked_id(id: &str) -> Result<&str, String> {
    if id.trim().is_empty() || id.len() > 128 || id.chars().any(char::is_control) {
        return Err("配置标识无效".into());
    }
    Ok(id)
}

fn snapshot(state: &AppState, offset: usize) -> Result<Value, String> {
    let running = state
        .proxy_status()
        .map_err(|_| "无法读取代理状态")?
        .running;
    let transitioning = state.is_core_transitioning();
    let reply = state
        .with_store(|store| {
            let source = store.settings.runtime_source();
            let total = store.subscriptions.len();
            let page = (offset.min(total.saturating_sub(1)) / PAGE_SIZE) * PAGE_SIZE;
            let next = page.saturating_add(PAGE_SIZE);
            Ok(ProfilesSnapshot {
                profiles: store.subscriptions[page..]
                    .iter()
                    .take(PAGE_SIZE)
                    .map(|profile| ProfileRow::from_subscription(profile, &source))
                    .collect(),
                offset: page,
                previous_offset: page.checked_sub(PAGE_SIZE),
                next_offset: (next < total).then_some(next),
                total,
                remote_count: store
                    .subscriptions
                    .iter()
                    .filter(|profile| profile.source.is_remote())
                    .count(),
                active_count: store
                    .subscriptions
                    .iter()
                    .filter(|profile| is_active(profile, &source))
                    .count(),
                mix_mode: store.settings.mix_mode,
                runtime_source: if source.is_custom() {
                    "singbox"
                } else {
                    "generated"
                },
                runtime_profile_id: source.singbox_id().map(str::to_owned),
                current_node_id: store.settings.current_node_id.clone(),
                running,
                transitioning,
            })
        })
        .map_err(|_| "无法读取配置列表")?;
    encode(reply)
}

pub(crate) fn list(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = if params.is_null() {
        ListParams::default()
    } else {
        ListParams::deserialize(params).map_err(|_| "配置列表参数无效")?
    };
    snapshot(state, params.offset)
}

pub(crate) fn get(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = GetParams::deserialize(params).map_err(|_| "配置详情参数无效")?;
    let id = checked_id(&params.id)?;
    let reply = state
        .with_store(|store| {
            let profile = store
                .get_subscription(id)
                .ok_or_else(|| AppError::NotFound("配置不存在".into()))?;
            let traffic = profile.traffic.as_ref();
            Ok(ProfileDetails {
                profile: ProfileRow::from_subscription(profile, &store.settings.runtime_source()),
                via_proxy: profile.via_proxy,
                used_bytes: traffic
                    .filter(|value| value.upload.is_some() || value.download.is_some())
                    .map(|value| value.used()),
                remaining_bytes: traffic.and_then(|value| value.remaining()),
            })
        })
        .map_err(|_| "无法读取配置详情")?;
    encode(reply)
}

pub(crate) fn edit_get(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = GetParams::deserialize(params).map_err(|_| "编辑配置参数无效")?;
    let detail = subscription::get_subscription_for_state(state, checked_id(&params.id)?)?;
    if detail.source_kind == "node" {
        return Err("此入口用于编辑订阅和配置正文".into());
    }
    encode(detail)
}

/// Uses the same activation transaction as the WebView configuration cards.
pub(crate) fn activate(
    state: &AppState,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<Value, String> {
    let params = ActivateParams::deserialize(params).map_err(|_| "配置选择参数无效")?;
    let id = checked_id(&params.id)?;
    let before = subscription::enabled_flags(state);
    let (_, source_changed) = state
        .activate_subscription(id, state.resource_dir.as_deref())
        .map_err(|error| error.to_string())?;
    if !source_changed {
        subscription::queue_rebuild_if_enabled_set_changed(state, rebuild, &before, id);
    }
    snapshot(state, params.offset)
}

pub(crate) fn set_mix(
    state: &AppState,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<Value, String> {
    let params = MixParams::deserialize(params).map_err(|_| "混合模式参数无效")?;
    subscription::set_mix_mode_for_state(state, rebuild, params.mix)?;
    snapshot(state, params.offset)
}

pub(crate) fn remove(
    state: &AppState,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<Value, String> {
    let params = GetParams::deserialize(params).map_err(|_| "删除配置参数无效")?;
    subscription::remove_subscription_for_state(state, rebuild, checked_id(&params.id)?)?;
    Ok(Value::Null)
}

pub(crate) fn raw_config(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = GetParams::deserialize(params).map_err(|_| "原始配置参数无效")?;
    encode(subscription::raw_config_for_state(
        state,
        checked_id(&params.id)?,
    )?)
}

pub(crate) fn read_import_file(params: &Value) -> Result<Value, String> {
    let params = ReadFileParams::deserialize(params).map_err(|_| "读取配置文件参数无效")?;
    encode(subscription::read_import_file_for_path(&params.path)?)
}

pub(crate) fn core_support(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = GetParams::deserialize(params).map_err(|_| "内核兼容报告参数无效")?;
    encode(subscription::get_subscription_core_support_for_state(
        state,
        checked_id(&params.id)?,
    )?)
}

pub(crate) fn read_qr_image(params: &Value) -> Result<Value, String> {
    let params = ReadFileParams::deserialize(params).map_err(|_| "二维码图片参数无效")?;
    encode(crate::commands::read_qr_image(params.path)?)
}

pub(crate) fn capture_qr_screen(params: &Value) -> Result<Value, String> {
    if !params.is_null() && !params.as_object().is_some_and(serde_json::Map::is_empty) {
        return Err("屏幕扫描参数无效".into());
    }
    #[cfg(windows)]
    {
        encode(crate::commands::capture_qr_screen_for_preview()?)
    }
    #[cfg(not(windows))]
    {
        Err("当前平台请使用扫描图片中的二维码".into())
    }
}

#[derive(Serialize)]
struct ImportReport {
    id: String,
    name: String,
    node_count: u32,
    skipped_count: u32,
    skipped: Vec<crate::domain::SkippedProxy>,
}

impl From<ImportResult> for ImportReport {
    fn from(result: ImportResult) -> Self {
        // The formal subscription view can contain pieces of the source.
        Self {
            id: result.subscription.id,
            name: display_text(&result.subscription.name, 200),
            node_count: result.node_count,
            skipped_count: result.skipped_count,
            skipped: result.skipped,
        }
    }
}

#[derive(Serialize)]
struct RefreshOutcome {
    name: String,
    report: Option<ImportReport>,
}

async fn refresh_all(state: &AppState, rebuild: RequestRebuild<'_>) -> Result<Value, String> {
    let remotes = state
        .with_store(|store| {
            Ok(store
                .subscriptions
                .iter()
                .filter(|profile| profile.source.is_remote())
                .map(|profile| (profile.id.clone(), display_text(&profile.name, 200)))
                .collect::<Vec<_>>())
        })
        .map_err(|_| "无法读取订阅列表")?;
    let next = AtomicUsize::new(0);
    let worker = || async {
        let mut outcomes = Vec::new();
        while let Some((index, (id, name))) = {
            let index = next.fetch_add(1, Ordering::Relaxed);
            remotes.get(index).map(|remote| (index, remote))
        } {
            let report =
                subscription::refresh_subscription_for_state(state, rebuild, id.clone(), None)
                    .await
                    .ok()
                    .map(ImportReport::from);
            outcomes.push((
                index,
                RefreshOutcome {
                    name: name.clone(),
                    report,
                },
            ));
        }
        outcomes
    };
    // The formal configuration page also keeps four refreshes in flight.
    let (a, b, c, d) = tokio::join!(worker(), worker(), worker(), worker());
    let mut results: Vec<_> = [a, b, c, d].into_iter().flatten().collect();
    results.sort_unstable_by_key(|(index, _)| *index);
    encode(
        results
            .into_iter()
            .map(|(_, outcome)| outcome)
            .collect::<Vec<_>>(),
    )
}

/// Execute on the preview's Tokio runtime. The caller owns the same rebuild
/// scheduler that emits the formal configuration apply status events.
pub(crate) async fn import_or_refresh(
    state: &AppState,
    method: &str,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<Value, String> {
    if method == "profiles_refresh_all" {
        if !params.as_object().is_some_and(serde_json::Map::is_empty) {
            return Err("刷新全部参数无效".into());
        }
        return refresh_all(state, rebuild).await;
    }
    let result = match method {
        "profiles_import_url" => {
            let params = UrlParams::deserialize(params).map_err(|_| "订阅链接参数无效")?;
            subscription::add_subscription_url_for_state(
                state,
                rebuild,
                params.name,
                params.url,
                params.via_proxy,
                params.auto_update,
                params.auto_update_interval_min,
                params.user_agent,
            )
            .await
        }
        "profiles_import_file" => {
            let params = FileParams::deserialize(params).map_err(|_| "导入文件参数无效")?;
            subscription::add_subscription_file_for_state(state, rebuild, params.name, params.path)
                .await
        }
        "profiles_import_text" | "profiles_import_custom" => {
            let params = TextParams::deserialize(params).map_err(|_| "导入内容参数无效")?;
            if method == "profiles_import_text" {
                subscription::add_subscription_text_for_state(
                    state,
                    rebuild,
                    params.name,
                    params.content,
                )
                .await
            } else {
                subscription::add_subscription_custom_for_state(
                    state,
                    rebuild,
                    params.name,
                    Some(params.content),
                    None,
                )
                .await
            }
        }
        "profiles_refresh" => {
            let params = RefreshParams::deserialize(params).map_err(|_| "订阅刷新参数无效")?;
            checked_id(&params.id)?;
            subscription::refresh_subscription_for_state(
                state,
                rebuild,
                params.id,
                params.via_proxy,
            )
            .await
        }
        "profiles_update" => {
            let params = UpdateParams::deserialize(params).map_err(|_| "编辑配置参数无效")?;
            checked_id(&params.id)?;
            if !matches!(params.kind.as_str(), "url" | "text" | "custom") {
                return Err("编辑配置类型无效".into());
            }
            subscription::update_subscription_for_state(
                state,
                rebuild,
                params.id,
                params.name,
                params.kind,
                params.url,
                None,
                params.content,
                None,
                None,
                params.via_proxy,
                params.auto_update,
                params.auto_update_interval_min,
                params.user_agent,
            )
            .await
        }
        _ => return Err("未知配置导入操作".into()),
    };
    encode(ImportReport::from(result?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::CustomConfigKind;
    use serde_json::json;

    #[test]
    fn profile_rows_expose_categories_and_resolve_the_launch_source() {
        let mut subscription = Subscription {
            id: "installed".into(),
            name: "示例配置".into(),
            source: SubscriptionSource::Url {
                url: "https://example.invalid/private-marker?auth=private-marker".into(),
            },
            last_update: 0,
            node_count: 1,
            enabled: true,
            format: None,
            skipped_count: 0,
            via_proxy: false,
            auto_update: false,
            auto_update_interval_min: 1440,
            traffic: None,
            clash_config: Some("private-marker".into()),
            user_agent: Some("private-marker".into()),
        };
        let custom = RuntimeSource::Singbox {
            id: subscription.id.clone(),
        };
        let render = |subscription: &Subscription, runtime: &RuntimeSource| {
            let row = encode(ProfileRow::from_subscription(subscription, runtime)).unwrap();
            assert!(!row.to_string().contains("private-marker"));
            row
        };
        let row = render(&subscription, &RuntimeSource::Generated);
        assert_eq!(row["source_kind"], json!("url"));
        assert_eq!(row["active"], json!(true));
        assert_eq!(render(&subscription, &custom)["active"], json!(false));

        subscription.source = SubscriptionSource::Text {
            content: "private-marker".into(),
        };
        assert_eq!(
            render(&subscription, &RuntimeSource::Generated)["source_kind"],
            json!("text")
        );
        subscription.source = SubscriptionSource::Custom {
            kind: CustomConfigKind::Mihomo,
            content: "private-marker".into(),
        };
        subscription.enabled = false;
        let row = render(&subscription, &custom);
        assert_eq!(row["custom_kind"], json!("mihomo"));
        assert_eq!(row["active"], json!(true));
    }

    #[test]
    fn selection_uses_card_click_semantics_and_disallows_extra_inputs() {
        assert!(ActivateParams::deserialize(&json!({"id": "installed"})).is_ok());
        assert!(GetParams::deserialize(&json!({"id": "installed", "path": "unrelated"})).is_err());
        assert!(ActivateParams::deserialize(&json!({"id": "installed", "active": true})).is_err());
        assert!(checked_id(" ").is_err());
    }
}
