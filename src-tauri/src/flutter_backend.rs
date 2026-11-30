//! Windows Flutter preview. Reuses Rust app state without creating a Tauri window.

use crate::domain::CaptureMode;
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

const MAX_REQUEST_BYTES: usize = 1024 * 1024;
static ACTIVE: AtomicBool = AtomicBool::new(false);

pub(crate) fn active() -> bool {
    ACTIVE.load(Ordering::Relaxed)
}

#[derive(Deserialize)]
struct Request {
    id: u64,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct NodeRow<'a> {
    id: &'a str,
    name: &'a str,
    protocol: &'static str,
    subscription_name: &'a str,
    latency_ms: Option<u32>,
    favorite: bool,
}

struct StopMonitor<'a> {
    stop: &'a AtomicBool,
    thread: std::thread::Thread,
}

impl Drop for StopMonitor<'_> {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        self.thread.unpark();
    }
}

pub(crate) fn run() -> i32 {
    ACTIVE.store(true, Ordering::Relaxed);
    match serve() {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("[satelite-preview] {error}");
            1
        }
    }
}

fn serve() -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let resources = exe.parent().ok_or("无法找到预览版资源目录")?;
    let data = preview_data_dir(resources)?;
    let _data_lock = lock_data_dir(&data)?;
    crate::app_log::init(data.join("logs"));
    let state = AppState::load(data, Some(resources.to_path_buf())).map_err(|e| e.to_string())?;
    configure_preview(&state)?;
    // A marker from this same isolated data directory is required before
    // touching Windows proxy state left by an interrupted preview.
    let port = state.proxy_status().map_err(|e| e.to_string())?.mixed_port;
    if crate::core::manager::CoreManager::is_port_free(port) {
        state
            .cleanup_stale_system_proxy()
            .map_err(|e| e.to_string())?;
    }
    let async_runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|e| e.to_string())?;
    // Keep synchronous core operations outside a Tokio worker. Only the existing
    // async diagnostics and delay probes enter its reactor.
    let stop_monitor = AtomicBool::new(false);
    let result = std::thread::scope(|scope| {
        let monitor = scope.spawn(|| {
            while !stop_monitor.load(Ordering::Acquire) {
                std::thread::park_timeout(Duration::from_secs(2));
                if !stop_monitor.load(Ordering::Acquire) {
                    state.restore_preview_proxy_after_core_exit();
                }
            }
        });
        let _monitor = StopMonitor {
            stop: &stop_monitor,
            thread: monitor.thread().clone(),
        };
        serve_requests(
            &state,
            &async_runtime,
            io::stdin().lock(),
            io::stdout().lock(),
        )
    });
    state.shutdown_runtime();
    crate::app_log::flush();
    result.map_err(|e| e.to_string())
}

fn preview_data_dir(resources: &Path) -> Result<PathBuf, String> {
    // CI owns isolated fixtures; user builds always use the unpacked preview's
    // own subdirectory. Never point the preview directly at an installed store.
    let directory = if let Some(path) = std::env::var_os("SATELITE_PREVIEW_DATA_DIR") {
        let runner_temp = std::env::var_os("RUNNER_TEMP")
            .filter(|_| std::env::var("GITHUB_ACTIONS").as_deref() == Ok("true"))
            .ok_or("仅 GitHub Actions 支持覆盖预览数据目录")?;
        let path = fs::canonicalize(path).map_err(|_| "CI 预览数据目录不存在")?;
        let runner_temp = fs::canonicalize(runner_temp).map_err(|_| "CI 临时目录不存在")?;
        if !path.starts_with(&runner_temp) || path == runner_temp {
            return Err("CI 预览数据目录必须是 runner 临时目录下的专用子目录".into());
        }
        path
    } else {
        let directory = resources.join("preview-data");
        fs::create_dir_all(&directory).map_err(|e| e.to_string())?;
        let resolved = fs::canonicalize(&directory).map_err(|e| e.to_string())?;
        let expected = fs::canonicalize(resources)
            .map_err(|e| e.to_string())?
            .join("preview-data");
        if resolved != expected {
            return Err("预览数据目录不可重定向".into());
        }
        resolved
    };
    Ok(directory)
}

fn lock_data_dir(data: &Path) -> Result<File, String> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(data.join(".preview.lock"))
        .map_err(|e| e.to_string())?;
    file.try_lock()
        .map_err(|_| "已有另一个 Satelite Flutter 窗口使用此预览目录")?;
    Ok(file)
}

fn configure_preview(state: &AppState) -> Result<(), String> {
    state
        .with_store_mut(|store| {
            let settings = &mut store.settings;
            // Keep this preview's local listeners separate from the installed app.
            if settings.mixed_port == 2080 {
                settings.mixed_port = 42080;
            }
            if settings.api_port == 19090 {
                settings.api_port = 42090;
            }
            settings.allow_lan = false;
            settings.extra_inbounds.clear();
            settings.multi_core_enabled = false;
            settings.auto_select = crate::domain::AutoSelectMode::Off;
            settings.smart_switch = false;
            settings.runtime_source = "generated".into();
            settings.mix_mode = true;
            crate::builtin_remote_rules::seed(
                &state.app_data_dir,
                state.resource_dir.as_deref(),
                store,
            );
            store.ensure_subscription_enable_policy();
            Ok(())
        })
        .map_err(|e| e.to_string())
}

fn serve_requests(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    mut input: impl BufRead,
    mut output: impl Write,
) -> io::Result<()> {
    let mut line = Vec::new();
    while read_request_line(&mut input, &mut line)? {
        let request: Request = match serde_json::from_slice(&line) {
            Ok(request) => request,
            Err(_) => {
                // The parent can retry after a malformed request. Never echo a
                // request body, since an import may contain credentials.
                writeln!(output, r#"{{"id":null,"error":"请求格式无效"}}"#)?;
                output.flush()?;
                continue;
            }
        };
        let result = handle_request(state, runtime, &request);
        let shutdown = request.method == "shutdown" && result.is_ok();
        let response = match result {
            Ok(result) => json!({"id": request.id, "result": result}),
            Err(error) => json!({"id": request.id, "error": error}),
        };
        serde_json::to_writer(&mut output, &response).map_err(io::Error::other)?;
        output.write_all(b"\n")?;
        output.flush()?;
        if shutdown {
            break;
        }
    }
    Ok(())
}

fn read_request_line(input: &mut impl BufRead, line: &mut Vec<u8>) -> io::Result<bool> {
    line.clear();
    loop {
        let next = input.fill_buf()?;
        if next.is_empty() {
            return Ok(!line.is_empty());
        }
        let end = next.iter().position(|byte| *byte == b'\n');
        let length = end.map_or(next.len(), |index| index + 1);
        if line.len() + length > MAX_REQUEST_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "预览请求超过 1 MiB",
            ));
        }
        line.extend_from_slice(&next[..length]);
        input.consume(length);
        if end.is_some() {
            return Ok(true);
        }
    }
}

fn handle_request(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    request: &Request,
) -> Result<Value, String> {
    let node_id = || {
        request.params["id"]
            .as_str()
            .filter(|id| !id.is_empty() && id.len() <= 128)
            .ok_or_else(|| "节点标识无效".to_string())
    };
    match request.method.as_str() {
        "status" => {
            sample_traffic(state);
            serialize(state.proxy_status().map_err(|e| e.to_string())?)
        }
        "nodes" => list_nodes(state),
        "select_node" => {
            let (_, restart, _) = state
                .select_current_node_serialized(node_id()?, true, true)
                .map_err(|e| e.to_string())?;
            let status = if restart {
                state.restart_proxy(state.resource_dir.as_deref())
            } else {
                state.proxy_status()
            };
            serialize(status.map_err(|e| e.to_string())?)
        }
        "start" => serialize(start_preview(state)?),
        "set_capture_mode" => {
            let mode = request.params["mode"]
                .as_str()
                .and_then(CaptureMode::parse)
                .ok_or("流量接管模式无效")?;
            serialize(change_capture(state, mode)?)
        }
        "stop" => serialize(state.stop_proxy().map_err(|e| e.to_string())?),
        "import_text" => import_text(state, &request.params),
        "exit_ip" => {
            if !state.is_core_running() {
                return Err("请先启动代理，再刷新出口 IP".into());
            }
            serialize(runtime.block_on(crate::commands::get_exit_ip(state))?)
        }
        "test_node" => {
            let id = node_id()?.to_string();
            let result = runtime.block_on(crate::commands::run_latency_test(
                state,
                Some(vec![id]),
                Some(4000),
                |_| {},
            ))?;
            let row = result.results.first().ok_or("未找到节点")?;
            serialize(row)
        }
        "shutdown" => {
            state.stop_proxy().map_err(|e| e.to_string())?;
            Ok(Value::Null)
        }
        _ => Err("预览版不支持此操作".into()),
    }
}

fn start_preview(state: &AppState) -> Result<crate::runtime::ProxyStatus, String> {
    let was_running = state.is_core_running();
    state
        .start_proxy(state.resource_dir.as_deref(), false)
        .map_err(|error| {
            if !was_running
                && state
                    .proxy_status()
                    .is_ok_and(|s| s.running || s.system_proxy)
            {
                if let Err(rollback) = state.stop_proxy() {
                    return format!("启动失败：{error}。停止与恢复失败：{rollback}");
                }
            }
            error.to_string()
        })
}

fn change_capture(
    state: &AppState,
    target: CaptureMode,
) -> Result<crate::runtime::ProxyStatus, String> {
    let before = state.proxy_status().map_err(|e| e.to_string())?;
    let previous = CaptureMode::parse(&before.capture_mode).ok_or("无法读取当前接管模式")?;
    let resources = state.resource_dir.as_deref();
    // Restore Windows proxy settings before a TUN restart can drop the listener.
    if before.system_proxy && target == CaptureMode::Tun {
        state
            .set_capture_mode("off", resources)
            .map_err(|e| e.to_string())?;
    }
    match state.set_capture_mode(target.as_str(), resources) {
        Ok(status) => Ok(status),
        Err(error) => {
            let restored = state
                .set_capture_mode(previous.as_str(), resources)
                .map_err(|e| e.to_string())
                .and_then(|status| {
                    if before.running && !status.running {
                        start_preview(state)
                    } else {
                        Ok(status)
                    }
                });
            match restored {
                Ok(_) => Err(format!("切换接管失败：{error}。已恢复原接管模式。")),
                Err(rollback) => Err(format!(
                    "切换接管失败：{error}。恢复原接管模式失败：{rollback}"
                )),
            }
        }
    }
}

fn serialize(value: impl Serialize) -> Result<Value, String> {
    serde_json::to_value(value).map_err(|_| "无法编码预览响应".into())
}

fn sample_traffic(state: &AppState) {
    if !state.is_core_running() {
        return;
    }
    if let Some(api) = state.try_clash_api_clone() {
        if let Ok(snapshot) = api.list_connections() {
            state.try_apply_connection_snapshot(&api, snapshot);
        }
    } else if let Some(metrics) = state.try_xray_metrics_clone() {
        if let Some((totals, classified)) = metrics.traffic_snapshot() {
            state.try_apply_metrics_snapshot(&metrics, totals, classified);
        }
    }
}

fn list_nodes(state: &AppState) -> Result<Value, String> {
    state
        .with_store(|store| {
            let names: HashMap<_, _> = store
                .subscriptions
                .iter()
                .filter(|sub| sub.enabled)
                .map(|sub| (sub.id.as_str(), sub.name.as_str()))
                .collect();
            let rows: Vec<_> = store
                .ordered_nodes()
                .into_iter()
                .filter_map(|row| {
                    Some(NodeRow {
                        id: &row.node.id,
                        name: &row.node.name,
                        protocol: row.node.protocol.as_str(),
                        subscription_name: names.get(row.subscription_id.as_str())?,
                        latency_ms: row.node.latency_ms,
                        favorite: store.favorite_nodes.contains(&row.node.id),
                    })
                })
                .collect();
            serde_json::to_value(rows).map_err(|e| crate::error::AppError::Config(e.to_string()))
        })
        .map_err(|e| e.to_string())
}

fn import_text(state: &AppState, params: &Value) -> Result<Value, String> {
    if state.is_core_running() {
        return Err("请先停止预览版代理，再导入节点".into());
    }
    let content = params["text"].as_str().ok_or("缺少节点内容")?;
    let name = params["name"]
        .as_str()
        .filter(|name| name.len() <= 256)
        .map(str::to_owned);
    let outcome = crate::services::import::import_from_text(name, String::from(content), None)
        .map_err(|_| "导入失败，请检查节点链接或订阅原文格式")?;
    let count = outcome.nodes.len();
    let skipped = outcome.skipped.len();
    state
        .with_store_mut(|store| {
            store.upsert_subscription(outcome.subscription, outcome.nodes)?;
            store.ensure_subscription_enable_policy();
            store.ensure_current_node_valid();
            Ok(())
        })
        .map_err(|e| e.to_string())?;
    Ok(json!({"imported": count, "count": count, "skipped": skipped}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_buffered_frames_and_rejects_oversized_requests() {
        let mut input = io::BufReader::with_capacity(4, b"first\nsecond".as_slice());
        let mut line = Vec::new();
        assert!(read_request_line(&mut input, &mut line).unwrap());
        assert_eq!(line, b"first\n");
        assert!(read_request_line(&mut input, &mut line).unwrap());
        assert_eq!(line, b"second");
        assert!(!read_request_line(&mut input, &mut line).unwrap());
        let oversized = vec![b'a'; MAX_REQUEST_BYTES + 1];
        assert!(read_request_line(&mut oversized.as_slice(), &mut line).is_err());
        assert!(line.len() <= MAX_REQUEST_BYTES);
    }
}
