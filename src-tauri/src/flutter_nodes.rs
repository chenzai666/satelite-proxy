use crate::commands::{
    append_clipboard_nodes_for_state, delete_nodes_from_store, reorder_stored_nodes,
    run_latency_test, run_ping_test, stored_node_draft, update_stored_node,
};
use crate::domain::{ManualNodeDraft, Protocol, SubscriptionView};
use crate::error::{AppError, AppResult};
use crate::services::import::{import_from_node, ImportOutcome};
use crate::services::latency::LatencyResult;
use crate::state::AppState;
use crate::storage::AppStore;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NodeIds {
    ids: Vec<String>,
}

pub(crate) fn parse_node_ids(params: &Value) -> Result<Vec<String>, String> {
    let NodeIds { ids } = NodeIds::deserialize(params).map_err(|_| "节点批量参数无效")?;
    let mut seen = HashSet::new();
    if ids.is_empty()
        || !ids
            .iter()
            .all(|id| !id.trim().is_empty() && id.len() <= 128 && seen.insert(id))
    {
        return Err("节点标识无效或重复".into());
    }
    Ok(ids)
}

const READ_ONLY: &str = "自写配置节点为只读";
const RAW_NODE: &str = "原文透传节点暂不支持表单编辑";

fn require_writable(store: &AppStore) -> AppResult<()> {
    if store.settings.runtime_source().is_custom() {
        return Err(AppError::Config(READ_ONLY.into()));
    }
    Ok(())
}

pub(crate) fn dispatch(
    state: &AppState,
    _runtime: &tokio::runtime::Runtime,
    method: &str,
    params: &Value,
    rebuild: &(dyn Fn() + Sync),
) -> Result<Value, String> {
    if matches!(
        method,
        "node_editor_get" | "node_editor_add" | "node_editor_update"
    ) {
        return Ok(dispatch_editor(state, method, params, rebuild));
    }
    if method == "append_clipboard_nodes" {
        return append_clipboard(state, params, rebuild);
    }
    let ids = parse_node_ids(params)?;
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }
    state
        .with_store(require_writable)
        .map_err(|e| e.to_string())?;
    match method {
        "copy_nodes" => {
            let links = ids
                .iter()
                .map(|id| crate::commands::share_node_uri(state, id))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Value::String(links.join("\n")))
        }
        "delete_nodes" => delete_nodes(state, ids, rebuild),
        "reorder_nodes" => {
            reorder_stored_nodes(state, &ids)?;
            Ok(Value::Null)
        }
        _ => Err("预览版不支持此节点操作".into()),
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditorId {
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditorAdd {
    draft: ManualNodeDraft,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditorUpdate {
    id: String,
    draft: ManualNodeDraft,
}

fn valid_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= 128
}

fn require_editable_node(store: &AppStore, id: &str) -> AppResult<()> {
    require_writable(store)?;
    let entry = store
        .nodes
        .iter()
        .find(|entry| entry.node.id == id)
        .ok_or_else(|| AppError::NotFound(id.into()))?;
    let subscription = store
        .get_subscription(&entry.subscription_id)
        .ok_or_else(|| AppError::NotFound(entry.subscription_id.clone()))?;
    if !subscription.source.contributes_nodes() {
        return Err(AppError::Config(READ_ONLY.into()));
    }
    if entry.node.protocol == Protocol::Unknown {
        return Err(AppError::Config(RAW_NODE.into()));
    }
    Ok(())
}

fn editor_error(error: &AppError) -> &'static str {
    match error {
        AppError::NotFound(_) => "missing_node",
        AppError::Config(reason) if reason == READ_ONLY => "read_only",
        AppError::Config(reason) if reason == RAW_NODE => "raw_node",
        AppError::Config(reason)
            if reason == "无效的节点内核选择" || reason.contains(" 无法使用该节点：") =>
        {
            "incompatible_core"
        }
        AppError::InvalidProxy { reason, .. } if reason.starts_with("sudoku:") => "invalid_sudoku",
        AppError::InvalidProxy { reason, .. } if reason.starts_with("ss: shadow-tls") => {
            "invalid_plugin"
        }
        AppError::InvalidProxy { .. } | AppError::UnsupportedProxyType(_) => "invalid_draft",
        _ => "storage_error",
    }
}

fn editor_reply(result: AppResult<Value>) -> Value {
    match result {
        Ok(value) => json!({"ok": true, "value": value}),
        Err(error) => editor_rejection(editor_error(&error)),
    }
}

fn editor_rejection(code: &str) -> Value {
    // Expected rejections must travel inside result. The Flutter transport
    // intentionally drops the outer error text, which can contain secrets.
    json!({"ok": false, "code": code})
}

fn prepare_editor_draft(draft: &mut ManualNodeDraft) -> Result<(), &'static str> {
    let name = draft
        .name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty());
    draft.name = Some(name.ok_or("invalid_draft")?.to_owned());
    if let Some(core) = &draft.preferred_core {
        crate::domain::validate_preferred_core_value(core).map_err(|_| "incompatible_core")?;
    }
    Ok(())
}

fn dispatch_editor(
    state: &AppState,
    method: &str,
    params: &Value,
    rebuild: &(dyn Fn() + Sync),
) -> Value {
    if state.is_core_transitioning() {
        return editor_rejection("busy");
    }
    match method {
        "node_editor_get" => {
            let Ok(EditorId { id }) = EditorId::deserialize(params) else {
                return editor_rejection("invalid_request");
            };
            if !valid_id(&id) {
                return editor_rejection("invalid_request");
            }
            editor_reply(state.with_store(|store| {
                require_editable_node(store, &id)?;
                serde_json::to_value(stored_node_draft(store, &id)?)
                    .map_err(|_| AppError::Config("节点草稿序列化失败".into()))
            }))
        }
        "node_editor_update" => {
            let Ok(EditorUpdate { id, mut draft }) = EditorUpdate::deserialize(params) else {
                return editor_rejection("invalid_request");
            };
            if !valid_id(&id) {
                return editor_rejection("invalid_request");
            }
            if let Err(code) = prepare_editor_draft(&mut draft) {
                return editor_rejection(code);
            }
            let updated = state.with_store_mut(|store| {
                require_editable_node(store, &id)?;
                update_stored_node(store, &id, &draft)
            });
            editor_reply(updated.map(|(_, enabled, changed)| {
                if changed && enabled && state.is_core_running() {
                    rebuild();
                }
                json!({"id": id, "changed": changed})
            }))
        }
        "node_editor_add" => {
            let Ok(EditorAdd { mut draft }) = EditorAdd::deserialize(params) else {
                return editor_rejection("invalid_request");
            };
            if let Err(code) = prepare_editor_draft(&mut draft) {
                return editor_rejection(code);
            }
            editor_reply(add_editor_node(state, draft, rebuild))
        }
        _ => editor_rejection("invalid_request"),
    }
}

fn add_editor_node(
    state: &AppState,
    draft: ManualNodeDraft,
    rebuild: &(dyn Fn() + Sync),
) -> AppResult<Value> {
    state.with_store(require_writable)?;
    let preference = draft.preferred_core.clone();
    let outcome = import_from_node(draft.name.clone(), None, Some(draft), None)?;
    let node = outcome
        .nodes
        .first()
        .ok_or_else(|| AppError::Config("手动节点为空".into()))?;
    let preference = preference
        .as_deref()
        .map(|core| crate::core_selection::validate_node_override(node, core))
        .transpose()?;
    let (view, changed) =
        state.with_store_mut(|store| persist_editor_node(store, outcome, preference))?;
    if changed {
        // Same debounced queue as the formal import. The queue handles a stopped core.
        rebuild();
    }
    Ok(json!({"profile_id": view.id, "enabled": view.enabled}))
}

fn persist_editor_node(
    store: &mut AppStore,
    mut outcome: ImportOutcome,
    preference: Option<Option<String>>,
) -> AppResult<(SubscriptionView, bool)> {
    require_writable(store)?;
    let id = outcome.subscription.id.clone();
    let effective_preference = |node: &crate::domain::ProxyNode, core: &str, store: &AppStore| {
        let mut effective = [node.clone()];
        crate::config::apply_udp_node_compatibility(&mut effective, store.settings.udp_tls_compat);
        crate::core_selection::validate_node_override(&effective[0], core)
    };
    if let Some(Some(core)) = &preference {
        let node = outcome
            .nodes
            .first()
            .ok_or_else(|| AppError::Config("手动节点为空".into()))?;
        effective_preference(node, core, store)?;
    }
    let enabled_nodes = |store: &AppStore| {
        let mut nodes = store.enabled_nodes();
        for node in &mut nodes {
            node.latency_ms = None;
            node.latency_at = None;
        }
        nodes.sort_by(|a, b| a.id.cmp(&b.id));
        serde_json::to_value(nodes).ok()
    };
    let nodes_before = enabled_nodes(store);
    let preferences_before = store.settings.node_core_overrides.clone();
    let policy_before = store.enabled_clash_configs();
    if store.get_subscription(&id).is_none() {
        store.prepare_new_subscription_enabled(&mut outcome.subscription);
    }
    store.upsert_subscription(outcome.subscription, outcome.nodes)?;
    if let Some(preference) = preference {
        if let Some(entry) = store.nodes.iter().find(|entry| entry.subscription_id == id) {
            let node_id = entry.node.id.clone();
            if let Some(core) = preference {
                effective_preference(&entry.node, &core, store)?;
                store.settings.node_core_overrides.insert(node_id, core);
            } else {
                store.settings.node_core_overrides.remove(&node_id);
            }
        }
    }
    store.ensure_subscription_enable_policy();
    store.ensure_current_node_valid();
    let view = store
        .get_subscription(&id)
        .ok_or_else(|| AppError::NotFound(id.clone()))?
        .to_view();
    let changed = nodes_before != enabled_nodes(store)
        || preferences_before != store.settings.node_core_overrides
        || policy_before != store.enabled_clash_configs();
    Ok((view, changed))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AppendClipboardParams {
    content: String,
    subscription_id: Option<String>,
}

fn append_clipboard(
    state: &AppState,
    params: &Value,
    rebuild: &(dyn Fn() + Sync),
) -> Result<Value, String> {
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }
    state
        .with_store(require_writable)
        .map_err(|e| e.to_string())?;
    let input = AppendClipboardParams::deserialize(params).map_err(|_| "粘贴节点参数无效")?;
    if let Some(ref id) = input.subscription_id {
        if !valid_id(id) {
            return Err("目标配置标识无效".into());
        }
    }
    let report =
        append_clipboard_nodes_for_state(state, rebuild, input.content, input.subscription_id)?;
    Ok(json!({
        "id": report.subscription.id,
        "name": report.subscription.name,
        "node_count": report.node_count,
        "skipped_count": report.skipped_count,
    }))
}

struct PartialLatencyFlush {
    state: Arc<AppState>,
    collected: Arc<Mutex<Vec<LatencyResult>>>,
    completed: bool,
}

impl Drop for PartialLatencyFlush {
    fn drop(&mut self) {
        if self.completed {
            return;
        }
        let rows = {
            let mut guard = self
                .collected
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            std::mem::take(&mut *guard)
        };
        if !rows.is_empty() {
            let _ = self.state.try_apply_latency_results(&rows);
        }
    }
}

pub(crate) async fn test_nodes_streaming(
    state: Arc<AppState>,
    ids: Vec<String>,
    ping_only: bool,
    on_result: impl Fn(&LatencyResult) + Send + Sync,
) -> Result<Value, String> {
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }
    state
        .with_store(require_writable)
        .map_err(|e| e.to_string())?;
    let collected = Arc::new(Mutex::new(Vec::new()));
    let mut guard = PartialLatencyFlush {
        state: Arc::clone(&state),
        collected: Arc::clone(&collected),
        completed: false,
    };
    let collect_sink = |result: &LatencyResult| {
        collected
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .push(result.clone());
        on_result(result);
    };
    let batch = if ping_only {
        run_ping_test(&state, Some(ids), Some(3000), collect_sink).await?
    } else {
        run_latency_test(&state, Some(ids), Some(3000), collect_sink).await?
    };
    guard.completed = true;
    let tested: HashSet<&str> = batch.results.iter().map(|row| row.id.as_str()).collect();
    // The store retains real latency when a later probe only measures TCP.
    let readings = state
        .with_store(|store| {
            Ok(store
                .nodes
                .iter()
                .filter(|row| tested.contains(row.node.id.as_str()))
                .map(|row| {
                    json!({
                        "id": row.node.id,
                        "latency_ms": row.node.latency_ms,
                        "latency_at": row.node.latency_at,
                        "method": row.latency_method,
                        "error": row.latency_error,
                    })
                })
                .collect::<Vec<_>>())
        })
        .map_err(|e| e.to_string())?;
    let mut reply = serde_json::to_value(&batch).map_err(|e| e.to_string())?;
    reply["readings"] = Value::Array(readings);
    Ok(reply)
}

pub(crate) async fn test_single_node_streaming(
    state: Arc<AppState>,
    id: String,
    on_result: impl Fn(&LatencyResult) + Send + Sync,
) -> Result<Value, String> {
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }
    let batch = run_latency_test(&state, Some(vec![id.clone()]), Some(3000), |result| {
        on_result(result);
    })
    .await?;
    let reading = state
        .with_store(|store| {
            Ok(store.nodes.iter().find(|row| row.node.id == id).map(|row| {
                json!({
                    "id": row.node.id,
                    "latency_ms": row.node.latency_ms,
                    "latency_at": row.node.latency_at,
                    "method": row.latency_method,
                    "error": row.latency_error,
                })
            }))
        })
        .map_err(|e| e.to_string())?;
    if let Some(reading) = reading {
        return Ok(reading);
    }
    let row = batch.results.first().ok_or("未找到节点")?;
    serde_json::to_value(row).map_err(|e| e.to_string())
}

fn delete_nodes(
    state: &AppState,
    ids: Vec<String>,
    rebuild: &(dyn Fn() + Sync),
) -> Result<Value, String> {
    let ids = ids.into_iter().collect::<BTreeSet<_>>();
    let (deleted, enabled, no_enabled_nodes) = state
        .with_store_mut(|store| {
            require_writable(store)?;
            delete_nodes_from_store(store, &ids)
        })
        .map_err(|e| e.to_string())?;

    if state.is_core_running() && no_enabled_nodes {
        crate::app_log::info(
            "subscription",
            "last enabled node deleted; stopping proxy core and system proxy",
        );
        state
            .stop_proxy()
            .map_err(|e| format!("已删除 {deleted} 个节点，停止代理失败：{e}"))?;
    } else if enabled && state.is_core_running() {
        crate::app_log::info(
            "subscription",
            format!("{deleted} nodes deleted; queued one core rebuild"),
        );
        rebuild();
    }
    Ok(json!(deleted))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manual_socks_profile(id: &str) -> ImportOutcome {
        let draft = ManualNodeDraft {
            name: Some(id.into()),
            protocol: "socks5".into(),
            server: "example.test".into(),
            port: 1080,
            username: Some("fixture-user".into()),
            password: Some("fixture-password".into()),
            ..ManualNodeDraft::default()
        };
        let mut outcome = import_from_node(draft.name.clone(), None, Some(draft), None).unwrap();
        outcome.subscription.id = id.into();
        outcome
    }

    #[test]
    fn manual_add_keeps_formal_enable_policy_and_stores_preference_on_assigned_id() {
        let mut store = AppStore::default();
        let (first, changed) =
            persist_editor_node(&mut store, manual_socks_profile("first"), None).unwrap();
        assert!(first.enabled && changed);
        assert!(!first.auto_update);
        let current = store.settings.current_node_id.clone().unwrap();

        let (second, changed) = persist_editor_node(
            &mut store,
            manual_socks_profile("second"),
            Some(Some("singbox".into())),
        )
        .unwrap();
        assert!(!second.enabled);
        assert!(changed); // The formal import also compares the preferences map.
        assert_eq!(
            store.settings.current_node_id.as_deref(),
            Some(current.as_str())
        );
        let assigned = &store
            .nodes
            .iter()
            .find(|row| row.subscription_id == second.id)
            .unwrap()
            .node
            .id;
        assert_ne!(assigned, &current);
        assert_eq!(store.settings.node_core_overrides[assigned], "singbox");
        let draft = stored_node_draft(&store, assigned).unwrap();
        assert_eq!(draft.preferred_core.as_deref(), Some("singbox"));
        assert_eq!(draft.password.as_deref(), Some("fixture-password"));
    }

    #[test]
    fn editor_checks_runtime_and_raw_node_access_before_loading_credentials() {
        let mut store = AppStore::default();
        persist_editor_node(&mut store, manual_socks_profile("first"), None).unwrap();
        let id = store.nodes[0].node.id.clone();
        assert!(require_editable_node(&store, &id).is_ok());
        store.nodes[0].node.protocol = Protocol::Unknown;
        assert_eq!(
            editor_error(&require_editable_node(&store, &id).unwrap_err()),
            "raw_node"
        );
        store
            .settings
            .set_runtime_source(crate::domain::RuntimeSource::Singbox {
                id: "custom".into(),
            });
        assert_eq!(
            editor_error(&require_editable_node(&store, &id).unwrap_err()),
            "read_only"
        );
        let rejected = persist_editor_node(&mut store, manual_socks_profile("other"), None);
        assert_eq!(editor_error(&rejected.unwrap_err()), "read_only");
        assert_eq!(store.nodes.len(), 1);
    }

    #[test]
    fn editor_reply_does_not_echo_names_credentials_or_paths_on_error() {
        let err = AppError::InvalidProxy {
            name: "credential-bearing-node-name".into(),
            reason: "ss: shadow-tls invalid version credential-bearing-value".into(),
        };
        assert_eq!(
            editor_reply(Err(err)),
            json!({"ok": false, "code": "invalid_plugin"})
        );
        let err = AppError::Io("fixture/local/private/store.json".into());
        assert_eq!(
            editor_reply(Err(err)),
            json!({"ok": false, "code": "storage_error"})
        );
    }

    #[test]
    fn partial_latency_flush_persists_incomplete_results_on_drop() {
        struct TempDirGuard(std::path::PathBuf);
        impl Drop for TempDirGuard {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let root = std::env::temp_dir().join(format!(
            "satelite-partial-latency-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _cleanup = TempDirGuard(root.clone());
        let state = Arc::new(AppState::load(root, None).unwrap());
        let node_id = state
            .with_store_mut(|store| {
                store.subscriptions.clear();
                store.nodes.clear();
                persist_editor_node(store, manual_socks_profile("flush"), None)?;
                Ok(store.nodes[0].node.id.clone())
            })
            .unwrap();

        {
            let collected = Arc::new(Mutex::new(vec![LatencyResult {
                id: node_id.clone(),
                name: "flush".into(),
                latency_ms: Some(42),
                error: None,
                tested_at: 100,
                method: "tcp".into(),
            }]));
            let _guard = PartialLatencyFlush {
                state: Arc::clone(&state),
                collected,
                completed: false,
            };
        }
        let latency = state
            .with_store(|store| Ok(store.nodes[0].node.latency_ms))
            .unwrap();
        assert_eq!(latency, Some(42));

        {
            let collected = Arc::new(Mutex::new(vec![LatencyResult {
                id: node_id,
                name: "flush".into(),
                latency_ms: Some(99),
                error: None,
                tested_at: 200,
                method: "tcp".into(),
            }]));
            let _guard = PartialLatencyFlush {
                state: Arc::clone(&state),
                collected,
                completed: true,
            };
        }
        let latency_after = state
            .with_store(|store| Ok(store.nodes[0].node.latency_ms))
            .unwrap();
        assert_eq!(latency_after, Some(42));
    }
}
