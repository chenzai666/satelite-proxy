use crate::domain::{RuntimeSource, Subscription, SubscriptionSource, SubscriptionView};
use crate::error::AppError;
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::Value;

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
    active: bool,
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

/// Live generated-pool changes need the shared rebuild scheduler.
pub(crate) fn activate(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = ActivateParams::deserialize(params).map_err(|_| "配置选择参数无效")?;
    let id = checked_id(&params.id)?;
    // Follow AppState's runtime → store-persistence lock order. Holding the
    // runtime through the write makes a concurrent start see the new pool.
    let mut runtime = state
        .runtime
        .try_lock()
        .map_err(|_| "代理正忙，请稍后重试")?;
    if state.is_core_transitioning() {
        return Err("代理正忙，请稍后重试".into());
    }
    runtime.core.poll();
    if runtime.core.is_running() {
        return Err("请先停止代理，再更改启用配置".into());
    }
    let result = state.with_store_mut(|store| {
        let profile = store
            .get_subscription(id)
            .ok_or_else(|| AppError::NotFound("配置不存在".into()))?;
        if !profile.source.contributes_nodes() {
            return Err(AppError::Config("自写配置当前仅支持查看".into()));
        }
        let source = store.settings.runtime_source();
        if is_active(profile, &source) == params.active {
            return Ok(());
        }
        if params.active && profile.node_count == 0 {
            return Err(AppError::Config("该配置没有节点".into()));
        }
        if !params.active
            && (!store.settings.mix_mode
                || !store
                    .subscriptions
                    .iter()
                    .any(|other| other.id != id && is_active(other, &source)))
        {
            return Err(AppError::Config("请保留至少一项启用配置".into()));
        }
        store
            .activate_subscription(id)
            .map_err(|_| AppError::Config("无法选用该配置".into()))?;
        // The shared selection policy can also enforce a template's node pool.
        let source = store.settings.runtime_source();
        let active = store
            .get_subscription(id)
            .is_some_and(|profile| is_active(profile, &source));
        if active != params.active || store.settings.current_node_id.is_none() {
            return Err(AppError::Config("该操作不符合当前配置的节点池设置".into()));
        }
        Ok(())
    });
    drop(runtime);
    match result {
        Ok(()) => snapshot(state, params.offset),
        Err(AppError::Config(message) | AppError::NotFound(message)) => Err(message),
        Err(_) => Err("保存配置选择失败".into()),
    }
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
    fn selection_requires_explicit_state_and_disallows_extra_inputs() {
        assert!(ActivateParams::deserialize(&json!({"id": "installed"})).is_err());
        assert!(GetParams::deserialize(&json!({"id": "installed", "path": "unrelated"})).is_err());
        assert!(ActivateParams::deserialize(&json!({"id": "installed", "active": true})).is_ok());
        assert!(checked_id(" ").is_err());
    }
}
