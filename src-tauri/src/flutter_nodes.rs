use crate::commands::{delete_nodes_from_store, reorder_stored_nodes, run_latency_test};
use crate::error::AppError;
use crate::state::AppState;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashSet};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct NodeIds {
    ids: Vec<String>,
}

fn node_ids(params: &Value) -> Result<Vec<String>, String> {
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

fn require_writable(store: &crate::storage::AppStore) -> Result<(), AppError> {
    if store.settings.runtime_source().is_custom() {
        return Err(AppError::Config("自写配置节点为只读".into()));
    }
    Ok(())
}

pub(crate) fn dispatch(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    method: &str,
    params: &Value,
    rebuild: &(dyn Fn() + Sync),
) -> Result<Value, String> {
    let ids = node_ids(params)?;
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }
    state
        .with_store(require_writable)
        .map_err(|e| e.to_string())?;
    match method {
        "test_nodes" => test_nodes(state, runtime, ids),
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

fn test_nodes(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    ids: Vec<String>,
) -> Result<Value, String> {
    let batch = runtime.block_on(run_latency_test(state, Some(ids), Some(3000), |_| {}))?;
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
