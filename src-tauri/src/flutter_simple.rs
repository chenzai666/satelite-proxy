use crate::commands::{self, RequestRebuild};
use crate::domain::{MihomoTemplate, ProxyNode};
use crate::state::AppState;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    query: Option<String>,
    sort_mode: Option<String>,
    offset: Option<usize>,
    limit: Option<usize>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Key {
    id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Link {
    name: Option<String>,
    uri: String,
    node: Option<()>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Timeout {
    timeout_ms: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GroupSelection {
    group: String,
    member: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GroupOrder {
    ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TemplateEdit {
    template: MihomoTemplate,
    use_for_active: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TemplateUrl {
    url: String,
}

pub(crate) fn parse_custom_latency_timeout(params: &Value) -> Result<Option<u64>, String> {
    let Timeout { timeout_ms } =
        Timeout::deserialize(params).map_err(|_| "简洁模式请求参数无效".to_string())?;
    Ok(timeout_ms)
}

pub(crate) fn dispatch(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    method: &str,
    params: &Value,
    rebuild: RequestRebuild<'_>,
) -> Result<Value, String> {
    fn read<T: DeserializeOwned>(params: &Value) -> Result<T, String> {
        T::deserialize(params).map_err(|_| "简洁模式请求参数无效".into())
    }
    fn serialize(value: impl Serialize) -> Result<Value, String> {
        serde_json::to_value(value).map_err(|_| "无法编码简洁模式响应".into())
    }
    fn display(node: &ProxyNode) -> Value {
        json!({
            "id": node.id,
            "name": node.name,
            "protocol": node.protocol.as_str(),
            "latency_ms": node.latency_ms,
            "latency_at": node.latency_at,
        })
    }
    fn listed(row: commands::ListedNode) -> Value {
        let mut result = display(&row.node);
        result["subscription_id"] = json!(row.subscription_id);
        result["subscription_name"] = json!(row.subscription_name);
        result["latency_method"] = json!(row.latency_method);
        result["latency_error"] = json!(row.latency_error);
        result
    }

    match method {
        "list_nodes_page" => {
            let page: Page = read(params)?;
            let page = commands::list_nodes_page_for_state(
                state,
                page.query,
                page.sort_mode,
                page.offset,
                page.limit,
            )?;
            Ok(
                json!({ "nodes": page.nodes.into_iter().map(listed).collect::<Vec<_>>(), "total": page.total, "offset": page.offset }),
            )
        }
        "list_node_ids" => {
            let page: Page = read(params)?;
            serialize(commands::list_node_ids_for_state(
                state,
                page.query,
                page.sort_mode,
            )?)
        }
        "list_subscription_nodes" => {
            let Key { id } = read(params)?;
            let nodes = commands::list_subscription_nodes_for_state(state, &id)?;
            Ok(Value::Array(nodes.iter().map(display).collect()))
        }
        "list_custom_config_nodes" => Ok(Value::Array(
            commands::custom_config_nodes(state)?
                .into_iter()
                .map(listed)
                .collect(),
        )),
        "add_subscription_node" => {
            let Link {
                name,
                uri,
                node: _node,
            } = read(params)?;
            let report = runtime.block_on(commands::add_node_subscription_for_state(
                state,
                rebuild,
                name,
                Some(uri),
                None,
            ))?;
            Ok(json!({"id": report.subscription.id, "node_count": report.node_count}))
        }
        "list_mihomo_proxy_groups" => serialize(
            state
                .list_mihomo_proxy_groups_serialized()
                .map_err(|error| error.to_string())?,
        ),
        "select_mihomo_proxy_group" => {
            let GroupSelection { group, member } = read(params)?;
            serialize(
                state
                    .select_mihomo_proxy_group_serialized(&group, &member)
                    .map_err(|error| error.to_string())?,
            )
        }
        "get_mihomo_template" => serialize(commands::mihomo_template_for_state(state)?),
        "save_mihomo_template" => {
            let TemplateEdit {
                template,
                use_for_active,
            } = read(params)?;
            let result = commands::save_template_for_state(state, template, use_for_active)?;
            rebuild();
            serialize(result)
        }
        "fetch_mihomo_template" => {
            let TemplateUrl { url } = read(params)?;
            serialize(commands::fetch_template_for_state(
                state,
                commands::parse_template_url(&url)?,
            )?)
        }
        "reorder_mihomo_groups" => {
            let GroupOrder { ids } = read(params)?;
            serialize(commands::reorder_mihomo_groups_for_state(state, ids)?)
        }
        _ => Err("预览版不支持此操作".into()),
    }
}
