use crate::core::{active_core_version, CoreKind};
use crate::state::AppState;
use serde_json::{json, Value};

pub(crate) fn summary(state: &AppState) -> Result<Value, String> {
    let status = state.proxy_status().map_err(|error| error.to_string())?;
    let kind = CoreKind::parse(&status.core_type);
    let version = active_core_version(&state.app_data_dir, state.resource_dir.as_deref(), kind);
    let activity: Vec<_> = if status.running {
        state
            .live_connection_views()
            .into_iter()
            .take(100)
            .map(|row| {
                json!({
                    "process": row.process,
                    "node_name": row.node_name,
                    "node_tag": row.node_tag,
                    "chains": row.chains,
                    "destination": row.destination,
                    "upload": row.upload,
                    "download": row.download,
                })
            })
            .collect()
    } else {
        Vec::new()
    };
    state
        .with_store(|store| {
            let profiles: Vec<_> = store.subscriptions.iter().map(|profile| {
                let traffic = profile.traffic.as_ref();
                json!({
                    "id": profile.id,
                    "name": profile.name,
                    "node_count": profile.node_count,
                    "enabled": profile.enabled,
                    "source_kind": if profile.source.contributes_nodes() { "nodes" } else { "custom" },
                    "traffic": traffic,
                })
            }).collect();
            Ok(json!({
                "core_version": version,
                "lan_ip": crate::commands::get_lan_ip(),
                "extra_inbounds": store.settings.extra_inbounds,
                "allow_lan": store.settings.allow_lan,
                "profiles": profiles,
                "activity": activity,
            }))
        })
        .map_err(|error| error.to_string())
}

pub(crate) async fn preview_config(state: &AppState) -> Result<Value, String> {
    let status = state.proxy_status().map_err(|error| error.to_string())?;
    if let Some(id) = status.runtime_profile_id {
        let text = crate::commands::raw_config_for_state(state, &id)?.unwrap_or_default();
        return Ok(json!({"path": status.config_path, "preview": text}));
    }
    serde_json::to_value(crate::commands::preview_config_for_state(state).await?)
        .map_err(|_| "无法编码配置预览".into())
}
