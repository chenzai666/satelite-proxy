use crate::commands::{self, RequestRuleRebuild, SaveRuleInput};
use crate::domain::{ChainHop, PoolMode, RuleSetDnsStrategy, RuleSetStrategy, RuleTarget};
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Id {
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Order {
    ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SetToggle {
    id: String,
    enabled: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Strategy {
    id: String,
    strategy: RuleSetStrategy,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DnsStrategy {
    id: String,
    strategy: RuleSetDnsStrategy,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SetRoute {
    id: String,
    target: RuleTarget,
    node_id: Option<String>,
    node_ids: Option<Vec<String>>,
    smart_include: Option<Vec<String>>,
    smart_exclude: Option<Vec<String>>,
    chain_id: Option<String>,
    #[serde(default)]
    subscription_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CreateSet {
    name: String,
    remote_url: Option<String>,
    target: Option<RuleTarget>,
    update_interval: Option<String>,
    node_id: Option<String>,
    node_ids: Option<Vec<String>>,
    smart_include: Option<Vec<String>>,
    smart_exclude: Option<Vec<String>>,
    chain_id: Option<String>,
    #[serde(default)]
    subscription_id: Option<String>,
    dns_strategy: Option<RuleSetDnsStrategy>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditSet {
    id: String,
    name: String,
    remote_url: Option<String>,
    update_interval: Option<String>,
    dns_strategy: Option<RuleSetDnsStrategy>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RuleSetId {
    set_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RuleId {
    set_id: String,
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RuleToggle {
    set_id: String,
    id: String,
    enabled: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SaveItem {
    input: SaveRuleInput,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RemotePage {
    id: String,
    offset: u32,
    limit: u32,
    query: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Geodata {
    force: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PoolEditor {
    id: Option<String>,
    name: String,
    mode: PoolMode,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChainEditor {
    id: Option<String>,
    name: String,
    hops: Vec<ChainHop>,
}

fn read<'a, T>(params: &'a Value) -> Result<T, String>
where
    T: Deserialize<'a>,
{
    T::deserialize(params).map_err(|_| "规则或链式代理请求参数无效".into())
}

fn reply(result: impl Serialize) -> Result<Value, String> {
    serde_json::to_value(result).map_err(|_| "无法编码规则或链式代理响应".into())
}

pub(crate) fn is_slow_method(method: &str) -> bool {
    matches!(
        method,
        "rules_remote_items" | "rules_refresh_remote" | "rules_geodata" | "chain_diagnose"
    )
}

pub(crate) async fn dispatch_slow(
    state: &AppState,
    method: &str,
    params: &Value,
    rebuild: RequestRuleRebuild<'_>,
) -> Result<Value, String> {
    match method {
        "rules_remote_items" => {
            let RemotePage {
                id,
                offset,
                limit,
                query,
            } = read(params)?;
            if limit == 0 || limit > 100 || query.as_ref().is_some_and(|q| q.len() > 512) {
                return Err("远程规则分页参数无效".into());
            }
            reply(
                commands::list_remote_rule_items_for_state(
                    state,
                    state.resource_dir.as_deref(),
                    id,
                    offset,
                    limit,
                    query,
                )
                .await?,
            )
        }
        "rules_refresh_remote" => {
            let Id { id } = read(params)?;
            let (set, old_cache) = crate::remote_rule_auto::refresh_for_state(state, id).await?;
            rebuild(old_cache);
            Ok(json!({ "id": set.id }))
        }
        "rules_geodata" => {
            let Geodata { force } = read(params)?;
            let kind = state
                .with_store(|store| Ok(crate::core::CoreKind::parse(&store.settings.core_type)))
                .map_err(|error| error.to_string())?;
            if kind != crate::core::CoreKind::Xray {
                return Err("当前内核的规则页不使用 Xray 地理数据库".into());
            }
            reply(commands::refresh_geodata_for_state(state, kind, force).await?)
        }
        "chain_diagnose" => {
            let Id { id } = read(params)?;
            reply(commands::diagnose_chain_for_state(state, id).await?)
        }
        _ => Err("未知的规则或链式代理操作".into()),
    }
}

pub(crate) fn dispatch(
    state: &Arc<AppState>,
    runtime: &tokio::runtime::Runtime,
    method: &str,
    params: &Value,
    rebuild: RequestRuleRebuild<'_>,
) -> Option<Result<Value, String>> {
    if is_slow_method(method) {
        return Some(runtime.block_on(dispatch_slow(state, method, params, rebuild)));
    }
    if !(method.starts_with("rules_") || method.starts_with("chain_")) {
        return None;
    }
    Some(dispatch_action(
        state,
        runtime.handle(),
        method,
        params,
        rebuild,
    ))
}

fn dispatch_action(
    state: &Arc<AppState>,
    runtime: &tokio::runtime::Handle,
    method: &str,
    params: &Value,
    rebuild: RequestRuleRebuild<'_>,
) -> Result<Value, String> {
    let rebuild_chain = || rebuild(Vec::new());
    match method {
        "rules_list" => {
            let Empty {} = read(params)?;
            reply(commands::list_rule_sets_for_state(state)?)
        }
        "rules_subscriptions" => {
            let Empty {} = read(params)?;
            reply(
                state
                    .with_store(|store| {
                        Ok(store
                            .subscriptions
                            .iter()
                            .map(|sub| sub.to_view())
                            .collect::<Vec<_>>())
                    })
                    .map_err(|e| e.to_string())?,
            )
        }
        "rules_items" => {
            let RuleSetId { set_id } = read(params)?;
            reply(commands::list_rules_for_state(state, Some(set_id))?)
        }
        "rules_create" => {
            let p: CreateSet = read(params)?;
            let set = commands::create_rule_set_for_state(
                state,
                p.name,
                p.remote_url,
                p.target,
                p.update_interval,
                p.node_id,
                p.node_ids,
                p.smart_include,
                p.smart_exclude,
                p.chain_id,
                p.subscription_id,
                p.dns_strategy,
            )?;
            Ok(json!({ "id": set.id }))
        }
        "rules_update" => {
            let p: EditSet = read(params)?;
            commands::update_rule_set_for_state(
                state,
                p.id,
                p.name,
                p.remote_url,
                p.update_interval,
                p.dns_strategy,
                rebuild,
            )?;
            Ok(Value::Null)
        }
        "rules_set_enabled" => {
            let SetToggle { id, enabled } = read(params)?;
            if commands::set_rule_set_enabled_for_state(state, id, enabled)? {
                rebuild(Vec::new());
            }
            Ok(Value::Null)
        }
        "rules_set_route" => {
            let p: SetRoute = read(params)?;
            commands::batch_set_rule_targets_for_state(
                state,
                p.id,
                p.target,
                p.node_id,
                p.node_ids,
                p.smart_include,
                p.smart_exclude,
                p.chain_id,
                p.subscription_id,
                rebuild,
            )?;
            Ok(Value::Null)
        }
        "rules_set_strategy" => {
            let Strategy { id, strategy } = read(params)?;
            commands::set_rule_set_strategy_for_state(state, id, strategy, rebuild)?;
            Ok(Value::Null)
        }
        "rules_set_dns" => {
            let DnsStrategy { id, strategy } = read(params)?;
            commands::set_rule_set_dns_strategy_for_state(state, id, strategy, rebuild)?;
            Ok(Value::Null)
        }
        "rules_reorder" => {
            let Order { ids } = read(params)?;
            reply(commands::reorder_rule_sets_for_state(state, ids, rebuild)?)
        }
        "rules_delete" => {
            let Id { id } = read(params)?;
            commands::delete_rule_set_for_state(state, id, rebuild)?;
            Ok(Value::Null)
        }
        "rules_reset" => {
            let Id { id } = read(params)?;
            commands::reset_rule_set_for_state(state, id, rebuild)?;
            Ok(Value::Null)
        }
        "rules_reset_builtin" => {
            let Empty {} = read(params)?;
            commands::reset_builtin_rule_set_for_state(state, rebuild)?;
            Ok(Value::Null)
        }
        "rules_save_item" => {
            let SaveItem { input } = read(params)?;
            if input.set_id.as_deref().is_none_or(str::is_empty) {
                return Err("请选择规则集".into());
            }
            let rule = commands::save_rule_for_state(state, input, rebuild)?;
            if rule.target.is_pool() && rule.enabled && commands::rule_owns_its_pool(state, &rule) {
                let state = Arc::clone(state);
                let rule = rule.clone();
                runtime.spawn(async move {
                    commands::refresh_saved_smart_rule(&state, &rule).await;
                });
            }
            reply(rule)
        }
        "rules_delete_item" => {
            let RuleId { set_id, id } = read(params)?;
            commands::remove_rule_for_state(state, id, Some(set_id), rebuild)?;
            Ok(Value::Null)
        }
        "rules_set_item_enabled" => {
            let RuleToggle {
                set_id,
                id,
                enabled,
            } = read(params)?;
            reply(commands::set_rule_enabled_for_state(
                state,
                id,
                enabled,
                Some(set_id),
                rebuild,
            )?)
        }
        "chain_list" => {
            let Empty {} = read(params)?;
            Ok(json!({
                "chains": commands::list_chains_for_state(state)?,
                "pools": commands::list_pools_for_state(state)?,
                "usage": commands::list_chain_usage_for_state(state)?,
            }))
        }
        "chain_save_pool" => {
            let PoolEditor { id, name, mode } = read(params)?;
            reply(match id {
                Some(id) => commands::update_pool_for_state(state, id, name, mode, &rebuild_chain),
                None => commands::create_pool_for_state(state, name, mode),
            }?)
        }
        "chain_save_chain" => {
            let ChainEditor { id, name, hops } = read(params)?;
            reply(match id {
                Some(id) => commands::update_chain_for_state(state, id, name, hops, &rebuild_chain),
                None => commands::create_chain_for_state(state, name, hops),
            }?)
        }
        "chain_delete_pool" => {
            let Id { id } = read(params)?;
            commands::delete_pool_for_state(state, id, &rebuild_chain)?;
            Ok(Value::Null)
        }
        "chain_delete_chain" => {
            let Id { id } = read(params)?;
            commands::delete_chain_for_state(state, id, &rebuild_chain)?;
            Ok(Value::Null)
        }
        _ => Err("未知的规则或链式代理操作".into()),
    }
}
