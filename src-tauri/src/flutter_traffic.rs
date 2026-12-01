use crate::runtime::ConnectionView;
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

const HISTORY_LIMIT: usize = 800;
const LIVE_LIMIT: usize = 1000;
const QUERY_BYTES: usize = 512;

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Tab {
    Live,
    Closed,
    Failed,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ReadParams {
    tab: Tab,
    query: Option<String>,
    since_revision: Option<u64>,
    last_order_revision: Option<u64>,
    after_seq: Option<u64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CloseParams {}

#[derive(Serialize)]
#[serde(rename_all = "snake_case")]
enum Reply<T> {
    Data(T),
    Error(String),
}

/// Both methods return a typed operation result inside the normal IPC result.
/// The bridge can continue treating top-level IPC errors as protocol errors.
pub(crate) fn dispatch(state: &AppState, method: &str, params: &Value) -> Result<Value, String> {
    match method {
        "traffic_read" => encode(read(state, params)),
        "traffic_close_all" => encode(close_all(state, params)),
        "traffic_clear_history" => encode(clear_history(state, params)),
        _ => Err("未知的流量操作".into()),
    }
}

fn encode<T: Serialize>(result: Result<T, String>) -> Result<Value, String> {
    let reply = match result {
        Ok(data) => Reply::Data(data),
        Err(error) => Reply::Error(bounded(error, 1024)),
    };
    serde_json::to_value(reply).map_err(|_| "无法编码流量响应".into())
}

#[derive(Serialize)]
struct ReadData {
    batch: Option<Batch>,
    notice: Option<&'static str>,
    can_close_all: bool,
}

#[derive(Serialize)]
#[serde(untagged)]
enum Batch {
    Live {
        rows: Vec<TrafficRow>,
        order_ids: Option<Vec<String>>,
        revision: u64,
        order_revision: u64,
        unchanged: bool,
        full: bool,
    },
    History {
        entries: Vec<TrafficRow>,
        cursor: u64,
        replace: bool,
    },
}

fn read(state: &AppState, params: &Value) -> Result<ReadData, String> {
    let params = ReadParams::deserialize(params).map_err(|_| "流量读取参数无效")?;
    let query = params.query.as_deref().unwrap_or_default().trim();
    if query.len() > QUERY_BYTES {
        return Err("流量过滤词超过 512 字节".into());
    }
    let live = matches!(params.tab, Tab::Live);
    if (live
        && (!query.is_empty()
            || params.after_seq.is_some()
            || params.since_revision.is_some() != params.last_order_revision.is_some()))
        || (!live && (params.since_revision.is_some() || params.last_order_revision.is_some()))
    {
        return Err("流量游标与当前标签页不匹配".into());
    }
    if state.is_core_transitioning() {
        return Err("内核正在切换，请稍候".into());
    }

    // The preview has no Tauri journal thread. Sample the active connection
    // interface once per visible-page read, then use the production journal,
    // diff and failure-classification paths. Apply rejects stale sessions.
    let status = state.proxy_status().map_err(|error| error.to_string())?;
    let notice = if status.core_type == "xray" {
        Some("Xray 不提供逐连接数据，可在日志页查看 Xray 内核日志。")
    } else if !status.running {
        Some("代理未启动。")
    } else if status.runtime_source != "generated" && !status.custom_has_clash_api {
        Some("当前自定义配置没有启用 Clash API。")
    } else {
        let api = state
            .try_clash_api_clone()
            .ok_or("当前内核的连接接口暂时不可用")?;
        let snapshot = api
            .list_connections()
            .map_err(|error| format!("读取内核连接失败：{error}"))?;
        if !state.try_apply_connection_snapshot(&api, snapshot) {
            return Err("连接快照未能应用，内核会话可能已变化".into());
        }
        None
    };
    let batch = if live {
        if notice.is_some() {
            None
        } else {
            Some(read_live(state, &params)?)
        }
    } else {
        Some(read_history(state, query, &params))
    };
    Ok(ReadData {
        batch,
        notice,
        can_close_all: notice.is_none(),
    })
}

fn read_history(state: &AppState, query: &str, params: &ReadParams) -> Batch {
    let failures = matches!(params.tab, Tab::Failed);
    let mut batch =
        state.request_views(Some(query), Some(HISTORY_LIMIT), failures, params.after_seq);
    let mut replace = params.after_seq.is_none();
    if params.after_seq.is_some_and(|seq| batch.cursor < seq) {
        batch = state.request_views(Some(query), Some(HISTORY_LIMIT), failures, None);
        replace = true;
    }
    Batch::History {
        entries: batch.entries.into_iter().map(TrafficRow::from).collect(),
        cursor: batch.cursor,
        replace,
    }
}

fn read_live(state: &AppState, params: &ReadParams) -> Result<Batch, String> {
    let mut batch = state.live_connection_batch(params.since_revision, params.last_order_revision);
    // Current order accounts for removals. If the helper supplies removals
    // alone, replace the view so the removal journal never crosses IPC.
    if (batch.order_ids.is_none() && !batch.removed_ids.is_empty())
        || params
            .since_revision
            .is_some_and(|since| batch.revision < since)
    {
        batch = state.live_connection_batch(None, None);
    }
    if batch.rows.len() > LIVE_LIMIT
        || batch
            .order_ids
            .as_ref()
            .is_some_and(|ids| ids.len() > LIVE_LIMIT)
    {
        return Err("实时连接响应超过 1,000 条".into());
    }
    Ok(Batch::Live {
        rows: batch.rows.into_iter().map(TrafficRow::from).collect(),
        order_ids: batch
            .order_ids
            .map(|ids| ids.into_iter().map(wire_id).collect()),
        revision: batch.revision,
        order_revision: batch.order_revision,
        unchanged: batch.unchanged,
        full: batch.full,
    })
}

fn close_all(state: &AppState, params: &Value) -> Result<(), String> {
    CloseParams::deserialize(params).map_err(|_| "关闭连接参数无效")?;
    state
        .close_all_connections_serialized()
        .map_err(|error| format!("关闭连接失败：{error}"))
}

fn clear_history(state: &AppState, params: &Value) -> Result<(), String> {
    CloseParams::deserialize(params).map_err(|_| "清空记录参数无效")?;
    state
        .clear_request_history_nonblocking()
        .map_err(|error| format!("清空记录失败：{error}"))
}

#[derive(Serialize)]
struct TrafficRow {
    id: String,
    destination: String,
    host: String,
    network: String,
    conn_type: String,
    node: String,
    node_tag: String,
    subscription: String,
    route: String,
    rule: String,
    process: String,
    source: String,
    direct: bool,
    upload: u64,
    download: u64,
    start: String,
    closed_at: Option<i64>,
}

impl From<ConnectionView> for TrafficRow {
    fn from(row: ConnectionView) -> Self {
        Self {
            id: wire_id(row.id),
            destination: bounded(row.destination, 256),
            host: bounded(row.host, 256),
            network: bounded(row.network, 32),
            conn_type: bounded(row.conn_type, 48),
            node: bounded(row.node_name, 256),
            node_tag: bounded(row.node_tag, 128),
            subscription: bounded(row.subscription_name, 128),
            route: bounded(row.chains_display, 512),
            rule: bounded(row.rule, 512),
            process: bounded(row.process, 512),
            source: bounded(row.source, 128),
            direct: row
                .chains
                .iter()
                .any(|item| item.eq_ignore_ascii_case("direct")),
            upload: row.upload,
            download: row.download,
            start: bounded(row.start, 64),
            closed_at: row.closed_at.or(row.last_seen),
        }
    }
}

fn wire_id(id: String) -> String {
    // An id may contain a whole process path when the core omits its id.
    // Keep row and order keys equal without truncating distinct ids together.
    if id.len() > 256 {
        format!("sha256:{:x}", Sha256::digest(id.as_bytes()))
    } else {
        format!("id:{id}")
    }
}

fn bounded(mut value: String, max_bytes: usize) -> String {
    if value.len() > max_bytes {
        let mut end = max_bytes - '…'.len_utf8();
        while !value.is_char_boundary(end) {
            end -= 1;
        }
        value.truncate(end);
        value.push('…');
    }
    value
}
