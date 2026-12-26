//! Windows Flutter preview. Reuses Rust app state without creating a Tauri window.

use crate::app_log::{LogBatch, LogLevel};
use crate::commands::{
    clear_application_logs, clear_selected_core_log, read_application_logs, read_core_log,
    AppLogQuery,
};
use crate::core::CoreKind;
use crate::domain::{CaptureMode, OutboundMode};
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{hash_map::DefaultHasher, HashMap};
use std::fs::{self, File, OpenOptions};
use std::hash::{Hash, Hasher};
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

// A formal configuration file may contain 8 MiB of UTF-8. Leave space for
// escaped line endings/backslashes and the surrounding JSON IPC envelope.
const MAX_REQUEST_BYTES: usize = 16 * 1024 * 1024 + 8192;
const APP_LOG_ROWS: usize = 800;
const CORE_LOG_ROWS: usize = 400;
const LOG_QUERY_BYTES: usize = 4096;
const APP_LOG_TEXT_BYTES: usize = 512 * 1024;
const CORE_LOG_TEXT_BYTES: usize = 512 * 1024;
const LOG_LINE_BYTES: usize = 8 * 1024;
static ACTIVE: AtomicBool = AtomicBool::new(false);
static BACKGROUND_SUBSCRIPTION_REVISION: AtomicU64 = AtomicU64::new(0);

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

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum LogSource {
    App,
    Singbox,
    Xray,
    Mihomo,
}

impl LogSource {
    fn core(self) -> Option<CoreKind> {
        match self {
            Self::App => None,
            Self::Singbox => Some(CoreKind::SingBox),
            Self::Xray => Some(CoreKind::Xray),
            Self::Mihomo => Some(CoreKind::Mihomo),
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct LogReadParams {
    source: LogSource,
    min_level: Option<String>,
    query: Option<String>,
    after_id: Option<u64>,
    session: Option<u64>,
    revision: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LogClearParams {
    source: LogSource,
}

#[derive(Serialize)]
struct NodeRow<'a> {
    id: &'a str,
    name: &'a str,
    protocol: &'static str,
    server: &'a str,
    port: u16,
    subscription_id: &'a str,
    subscription_name: &'a str,
    latency_ms: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    latency_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    latency_method: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    latency_error: Option<&'a str>,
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
    let _migration_lock = crate::flutter_migration::lock_destination(&data)?;
    let _data_lock = lock_data_dir(&data)?;
    let store_path = crate::storage::default_store_path(&data);
    let new_store =
        !store_path.is_file() && !store_path.with_file_name("store.backup.json").is_file();
    crate::app_log::init(data.join("logs"));
    let state =
        Arc::new(AppState::load(data, Some(resources.to_path_buf())).map_err(|e| e.to_string())?);
    configure_preview(&state, new_store)?;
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
    let apply_status = Arc::new(Mutex::new(None));
    let smart_switch =
        async_runtime.spawn(crate::smart_switch::run_for_preview(Arc::clone(&state)));
    let auto_updates = {
        let state = Arc::clone(&state);
        let apply_status = Arc::clone(&apply_status);
        let handle = async_runtime.handle().clone();
        async_runtime.spawn(async move {
            crate::subscription_auto::run_auto_updates(&state, |id| {
                let state = Arc::clone(&state);
                let apply_status = Arc::clone(&apply_status);
                let handle = handle.clone();
                async move {
                    let rebuild = || {
                        crate::rule_apply::request_preview_restart(
                            &state,
                            &handle,
                            &apply_status,
                            Vec::new(),
                        );
                    };
                    let refreshed =
                        crate::commands::refresh_subscription_for_state(&state, &rebuild, id, None)
                            .await;
                    if refreshed.is_ok() {
                        BACKGROUND_SUBSCRIPTION_REVISION.fetch_add(1, Ordering::Release);
                    }
                    refreshed
                }
            })
            .await;
        })
    };
    let remote_updates = {
        let state = Arc::clone(&state);
        let phase = Arc::clone(&apply_status);
        let handle = async_runtime.handle().clone();
        async_runtime.spawn(async move {
            crate::remote_rule_auto::run_auto_updates(
                &state,
                |id| {
                    let state = Arc::clone(&state);
                    async move { crate::remote_rule_auto::refresh_for_state(&state, id).await }
                },
                &|paths| crate::rule_apply::request_preview_restart(&state, &handle, &phase, paths),
            )
            .await;
        })
    };
    // Keep synchronous core operations outside a Tokio worker. Only the existing
    // async diagnostics and delay probes enter its reactor.
    let stop_monitor = AtomicBool::new(false);
    let result = std::thread::scope(|scope| {
        scope.spawn(|| {
            crate::conn_journal::collect_connection_history(&state, || {
                stop_monitor.load(Ordering::Acquire)
            });
        });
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
            &apply_status,
            io::stdin().lock(),
            io::stdout(),
        )
    });
    auto_updates.abort();
    remote_updates.abort();
    smart_switch.abort();
    let _ = async_runtime.block_on(auto_updates);
    let _ = async_runtime.block_on(remote_updates);
    let _ = async_runtime.block_on(smart_switch);
    state.shutdown_runtime();
    crate::app_log::flush();
    result.map_err(|e| e.to_string())
}

pub(crate) fn run_migration() -> i32 {
    let result = (|| {
        let exe = std::env::current_exe().map_err(|error| error.to_string())?;
        let resources = exe.parent().ok_or("无法找到预览版资源目录")?;
        let data = preview_data_dir(resources)?;
        crate::flutter_migration::serve(&data)
    })();
    match result {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("{error}");
            1
        }
    }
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
    // Keep canonical paths for the confinement checks above. Mihomo uses
    // slash-separated joins for geodata, which Windows rejects on verbatim paths.
    Ok(dunce::simplified(&directory).to_path_buf())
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

fn configure_preview(state: &AppState, new_store: bool) -> Result<(), String> {
    state
        .with_store_mut(|store| {
            let settings = &mut store.settings;
            // Keep this preview's local listeners separate from the installed app.
            if new_store && settings.mixed_port == 2080 {
                settings.mixed_port = 42080;
            }
            if new_store && settings.api_port == 19090 {
                settings.api_port = 42090;
            }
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
    state: &Arc<AppState>,
    runtime: &tokio::runtime::Runtime,
    apply_status: &Arc<Mutex<Option<&'static str>>>,
    mut input: impl BufRead,
    output: impl Write + Send + 'static,
) -> io::Result<()> {
    let output = Arc::new(Mutex::new(output));
    let mut service_task = BackgroundRequest::default();
    let mut ip_task = BackgroundRequest::default();
    let mut metadata_task = BackgroundRequest::default();
    let mut batch_latency_task = BackgroundRequest::default();
    let mut single_latency_task = BackgroundRequest::default();
    let mut smart_switch_task = BackgroundRequest::default();
    let rebuild_rules = |paths| {
        crate::rule_apply::request_preview_restart(state, runtime.handle(), apply_status, paths);
    };
    let rebuild = || rebuild_rules(Vec::new());
    let progress_output = Arc::clone(&output);
    let emit_core_progress: crate::flutter_core_settings::CoreProgressEmitter =
        Arc::new(move |progress| {
            if let Ok(data) = serde_json::to_value(progress) {
                let _ = write_reply(
                    &progress_output,
                    json!({"event": "core_download_progress", "data": data}),
                );
            }
        });
    let latency_output = Arc::clone(&output);
    let _latency_sink = crate::state::install_preview_latency_sink(Arc::new(move |changes| {
        if let Ok(data) = serde_json::to_value(changes) {
            let _ = write_reply(
                &latency_output,
                json!({"event": "node_latency_changed", "data": data}),
            );
        }
    }));
    let mut line = Vec::new();
    while read_request_line(&mut input, &mut line)? {
        let parsed = serde_json::from_slice(&line);
        if line.capacity() > 1024 * 1024 {
            line = Vec::new();
        }
        let request: Request = match parsed {
            Ok(request) => request,
            Err(_) => {
                // The parent can retry after a malformed request. Never echo a
                // request body, since an import may contain credentials.
                write_reply(&output, json!({"id": null, "error": "请求格式无效"}))?;
                continue;
            }
        };
        let task = match request.method.as_str() {
            "check_service_status" => Some((&mut service_task, Some(Duration::from_secs(35)))),
            "exit_ip" => Some((&mut ip_task, Some(Duration::from_secs(35)))),
            "ip_metadata" => Some((&mut metadata_task, Some(Duration::from_secs(35)))),
            "test_nodes" | "ping_nodes" | "test_custom_nodes_latency" => {
                Some((&mut batch_latency_task, None))
            }
            "test_node" => Some((&mut single_latency_task, Some(Duration::from_secs(35)))),
            "smart_switch_now" => Some((&mut smart_switch_task, Some(Duration::from_secs(45)))),
            _ => None,
        };
        if let Some((task, timeout)) = task {
            if let Err(error) = task.start(state, runtime, &output, &request, timeout) {
                write_reply(&output, json!({"id": request.id, "error": error}))?;
            }
            continue;
        }
        if request.method == "shutdown" {
            service_task.abort();
            ip_task.abort();
            metadata_task.abort();
            batch_latency_task.abort();
            single_latency_task.abort();
            smart_switch_task.abort();
        }
        let result = crate::flutter_rule_settings::dispatch(
            state,
            runtime,
            &request.method,
            &request.params,
            &rebuild_rules,
        )
        .unwrap_or_else(|| {
            handle_request(
                state,
                runtime,
                apply_status,
                &rebuild,
                &emit_core_progress,
                &request,
            )
        });
        let shutdown = request.method == "shutdown" && result.is_ok();
        let response = match result {
            Ok(result) => json!({"id": request.id, "result": result}),
            Err(error) => json!({"id": request.id, "error": error}),
        };
        write_reply(&output, response)?;
        if shutdown {
            break;
        }
    }
    Ok(())
}

fn write_reply(output: &Mutex<impl Write>, response: Value) -> io::Result<()> {
    let mut frame = serde_json::to_vec(&response).map_err(io::Error::other)?;
    frame.push(b'\n');
    let mut output = output
        .lock()
        .map_err(|_| io::Error::other("IPC output poisoned"))?;
    output.write_all(&frame)?;
    output.flush()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ServiceIds {
    ids: Vec<String>,
}

fn service_ids(params: &Value) -> Result<Vec<String>, String> {
    let selection = ServiceIds::deserialize(params).map_err(|_| "服务检测参数无效")?;
    crate::services::service_status::validate_preview_service_ids(&selection.ids)?;
    Ok(selection.ids)
}

fn service_card_ids(params: &Value) -> Result<Vec<String>, String> {
    let ids = service_ids(params)?;
    if ids.len() > 4 {
        return Err("服务卡片需选择 1–4 项服务".into());
    }
    Ok(ids)
}

#[derive(Default)]
struct BackgroundRequest(Option<tokio::task::JoinHandle<()>>);

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct MetadataRequest {
    ip: String,
}

fn emit_latency_result(
    output: &Mutex<impl Write>,
    result: &crate::services::latency::LatencyResult,
    custom: bool,
) {
    let _ = write_reply(
        output,
        json!({
            "event": "latency_result",
            "data": {
                "id": result.id,
                "name": result.name,
                "latency_ms": result.latency_ms,
                "error": result.error,
                "tested_at": result.tested_at,
                "method": result.method,
                "custom": custom,
            }
        }),
    );
}

impl BackgroundRequest {
    fn abort(&mut self) {
        if let Some(task) = self.0.take() {
            task.abort();
        }
    }

    fn start(
        &mut self,
        state: &Arc<AppState>,
        runtime: &tokio::runtime::Runtime,
        output: &Arc<Mutex<impl Write + Send + 'static>>,
        request: &Request,
        timeout: Option<Duration>,
    ) -> Result<(), String> {
        if self.0.as_ref().is_some_and(|task| !task.is_finished()) {
            return Err("检测正在进行".into());
        }
        let method = request.method.clone();
        let params = request.params.clone();
        let id = request.id;
        let state = Arc::clone(state);
        let output = Arc::clone(output);
        self.0 = Some(runtime.spawn(async move {
            let run = async {
                match method.as_str() {
                    "check_service_status" => {
                        let ids = service_ids(&params)?;
                        serialize(
                            crate::commands::check_service_status_for_state(&state, ids).await?,
                        )
                    }
                    "exit_ip"
                        if params.is_null()
                            || params.as_object().is_some_and(|object| object.is_empty()) =>
                    {
                        serialize(crate::commands::get_exit_ip(&state).await?)
                    }
                    "ip_metadata" => {
                        let input =
                            MetadataRequest::deserialize(params).map_err(|_| "IP 信息参数无效")?;
                        serialize(crate::commands::get_ip_metadata(&state, &input.ip).await?)
                    }
                    "test_nodes" => {
                        let ids = crate::flutter_nodes::parse_node_ids(&params)?;
                        crate::flutter_nodes::test_nodes_streaming(
                            Arc::clone(&state),
                            ids,
                            false,
                            |result| emit_latency_result(&output, result, false),
                        )
                        .await
                    }
                    "ping_nodes" => {
                        let ids = crate::flutter_nodes::parse_node_ids(&params)?;
                        crate::flutter_nodes::test_nodes_streaming(
                            Arc::clone(&state),
                            ids,
                            true,
                            |result| emit_latency_result(&output, result, false),
                        )
                        .await
                    }
                    "test_custom_nodes_latency" => {
                        let timeout_ms =
                            crate::flutter_simple::parse_custom_latency_timeout(&params)?;
                        serialize(
                            crate::commands::test_custom_nodes_for_state(
                                &state,
                                timeout_ms,
                                |result| emit_latency_result(&output, result, true),
                            )
                            .await?,
                        )
                    }
                    "test_node" => {
                        let node_id = params["id"]
                            .as_str()
                            .filter(|id| !id.is_empty() && id.len() <= 128)
                            .ok_or_else(|| "节点标识无效".to_string())?
                            .to_string();
                        crate::flutter_nodes::test_single_node_streaming(
                            Arc::clone(&state),
                            node_id,
                            |result| emit_latency_result(&output, result, false),
                        )
                        .await
                    }
                    "smart_switch_now" => {
                        serialize(crate::smart_switch::select_best_now(&state).await?)
                    }
                    _ => Err("检测参数无效".into()),
                }
            };
            let checked = match timeout {
                Some(limit) => tokio::time::timeout(limit, run)
                    .await
                    .unwrap_or_else(|_| Err("检测超时".into())),
                None => run.await,
            };
            let reply = match checked {
                Ok(batch) => json!({"id": id, "result": batch}),
                Err(error) => json!({"id": id, "error": error}),
            };
            let _ = write_reply(&output, reply);
        }));
        Ok(())
    }
}

impl Drop for BackgroundRequest {
    fn drop(&mut self) {
        if let Some(task) = self.0.take() {
            task.abort();
        }
    }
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
            return Err(io::Error::new(io::ErrorKind::InvalidData, "预览请求过大"));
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
    apply_status: &Mutex<Option<&'static str>>,
    rebuild: crate::commands::RequestRebuild<'_>,
    core_progress: &crate::flutter_core_settings::CoreProgressEmitter,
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
            let before = state.preview_service_route_epoch();
            let mut result = serialize(state.proxy_status().map_err(|e| e.to_string())?)?;
            // Manual profile commands already ask Flutter to reload the list.
            result["background_subscription_revision"] =
                json!(BACKGROUND_SUBSCRIPTION_REVISION.load(Ordering::Acquire));
            if before == state.preview_service_route_epoch() && !state.is_core_transitioning() {
                result["service_route_epoch"] = json!(before);
            }
            let phase = *apply_status
                .lock()
                .unwrap_or_else(|error| error.into_inner());
            result["config_apply_status"] = json!(if crate::rule_apply::is_pending(state)
                && phase != Some("restarting")
            {
                Some("queued")
            } else {
                phase
            });
            Ok(result)
        }
        "get_service_card_selection" => {
            let ids = state
                .with_store(|store| Ok(store.settings.flutter_service_card_ids.clone()))
                .map_err(|_| "无法读取服务卡片选项")?;
            let saved = json!({"ids": ids});
            if service_card_ids(&saved).is_ok() {
                Ok(saved)
            } else {
                Ok(json!({"ids": ["google", "github"]}))
            }
        }
        "set_service_card_selection" => {
            let ids = service_card_ids(&request.params)?;
            state
                .with_store_mut(|store| {
                    store.settings.flutter_service_card_ids.clone_from(&ids);
                    Ok(())
                })
                .map_err(|_| "无法保存服务卡片选项")?;
            Ok(json!({"ids": ids}))
        }
        "nodes" => list_nodes(state),
        "diagnose_network" => serialize(crate::commands::diagnose_network()),
        "ui_visibility" => {
            let visible = request
                .params
                .get("visible")
                .and_then(Value::as_bool)
                .ok_or("界面可见性参数无效")?;
            state.set_ui_visible(visible);
            Ok(Value::Null)
        }
        "ui_preferences_get" => serialize(crate::flutter_ui_preferences::Preferences::read(
            &state.app_data_dir,
        )?),
        "ui_preferences_update" => serialize(crate::flutter_ui_preferences::Preferences::update(
            &state.app_data_dir,
            &request.params,
        )?),
        "settings_get" => serialize(crate::flutter_settings::read(state)?),
        "settings_update" => serialize(crate::flutter_settings::update(
            state,
            &request.params,
            rebuild,
        )?),
        "regenerate_api_secret" => serialize(
            state
                .regenerate_api_secret(state.resource_dir.as_deref())
                .map_err(|error| error.to_string())?,
        ),
        "dashboard_summary" => crate::flutter_dashboard::summary(state),
        "get_lan_ip" => serialize(crate::commands::get_lan_ip()),
        "enable_uwp_loopback" => serialize(
            crate::uwp_loopback::enable(&state.app_data_dir).map_err(|error| error.to_string())?,
        ),
        "preview_config" => runtime.block_on(crate::flutter_dashboard::preview_config(state)),
        "restart_proxy" => serialize(
            state
                .restart_proxy(state.resource_dir.as_deref())
                .map_err(|error| error.to_string())?,
        ),
        method
            if method.starts_with("dns_")
                || method.starts_with("hosts_")
                || method.starts_with("core_") =>
        {
            crate::flutter_core_settings::dispatch(
                state,
                runtime,
                method,
                &request.params,
                rebuild,
                Arc::clone(core_progress),
            )
        }
        "favorite_node" => {
            let id = node_id()?;
            serialize(
                state
                    .with_store_mut(|store| store.toggle_favorite_node(id))
                    .map_err(|_| "更新节点收藏失败")?,
            )
        }
        "share_node" => serialize(crate::commands::share_node_uri(state, node_id()?)?),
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
        "set_outbound_mode" => {
            let mode =
                OutboundMode::deserialize(&request.params["mode"]).map_err(|_| "出站模式无效")?;
            serialize(
                state
                    .set_outbound_mode(mode, state.resource_dir.as_deref())
                    .map_err(|error| error.to_string())?,
            )
        }
        "stop" => serialize(state.stop_proxy().map_err(|e| e.to_string())?),
        "import_text" => import_text(state, &request.params),
        "get_dashboard_appearance" => {
            serialize(crate::flutter_appearance::get(state).map_err(|e| e.to_string())?)
        }
        "set_dashboard_appearance" => {
            let patch = crate::flutter_appearance::AppearancePatch::deserialize(&request.params)
                .map_err(|_| "界面动效参数无效")?;
            serialize(crate::flutter_appearance::update(state, patch).map_err(|e| e.to_string())?)
        }
        "logs_read" => read_logs(state, &request.params),
        "logs_clear" => clear_logs(state, &request.params),
        "log_frontend_event" => log_frontend_event(&request.params),
        "set_runtime_source" => {
            let source = request.params["source"]
                .as_str()
                .filter(|value| !value.trim().is_empty() && value.len() <= 256)
                .ok_or("运行配置来源无效")?;
            serialize(crate::commands::set_runtime_source_for_state(
                state, source,
            )?)
        }
        "profiles_list" => crate::flutter_profiles::list(state, &request.params),
        "profiles_get" => crate::flutter_profiles::get(state, &request.params),
        "profiles_edit_get" => crate::flutter_profiles::edit_get(state, &request.params),
        "profiles_activate" => crate::flutter_profiles::activate(state, &request.params, rebuild),
        "profiles_set_mix" => crate::flutter_profiles::set_mix(state, &request.params, rebuild),
        "profiles_remove" => crate::flutter_profiles::remove(state, &request.params, rebuild),
        "profiles_raw_config" => crate::flutter_profiles::raw_config(state, &request.params),
        "profiles_core_support" => crate::flutter_profiles::core_support(state, &request.params),
        "profiles_read_import_file" => crate::flutter_profiles::read_import_file(&request.params),
        "profiles_read_qr_image" => crate::flutter_profiles::read_qr_image(&request.params),
        "profiles_capture_qr_screen" => crate::flutter_profiles::capture_qr_screen(&request.params),
        "profiles_import_url"
        | "profiles_import_file"
        | "profiles_import_text"
        | "profiles_import_custom"
        | "profiles_refresh"
        | "profiles_refresh_all"
        | "profiles_update" => runtime.block_on(crate::flutter_profiles::import_or_refresh(
            state,
            &request.method,
            &request.params,
            rebuild,
        )),
        "append_clipboard_nodes"
        | "copy_nodes"
        | "delete_nodes"
        | "reorder_nodes"
        | "node_editor_get"
        | "node_editor_add"
        | "node_editor_update" => crate::flutter_nodes::dispatch(
            state,
            runtime,
            &request.method,
            &request.params,
            rebuild,
        ),
        "list_nodes_page"
        | "list_node_ids"
        | "list_subscription_nodes"
        | "list_custom_config_nodes"
        | "add_subscription_node"
        | "list_mihomo_proxy_groups"
        | "select_mihomo_proxy_group"
        | "get_mihomo_template"
        | "save_mihomo_template"
        | "fetch_mihomo_template"
        | "reorder_mihomo_groups" => crate::flutter_simple::dispatch(
            state,
            runtime,
            &request.method,
            &request.params,
            rebuild,
        ),
        "traffic_read" | "traffic_close_all" | "traffic_clear_history" => {
            crate::flutter_traffic::dispatch(state, &request.method, &request.params)
        }
        "shutdown" => {
            state.stop_proxy().map_err(|e| e.to_string())?;
            Ok(Value::Null)
        }
        _ => Err("预览版不支持此操作".into()),
    }
}

fn read_logs(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = LogReadParams::deserialize(params).map_err(|_| "日志读取参数无效")?;
    let status = state.proxy_status().map_err(|_| "无法读取内核运行状态")?;
    let mut running_kinds = status.sidecar_kinds;
    if status.running && !running_kinds.contains(&status.core_type) {
        running_kinds.push(status.core_type);
    }

    if let Some(kind) = params.source.core() {
        if params.min_level.is_some()
            || params.query.is_some()
            || params.after_id.is_some()
            || params.session.is_some()
            || params.revision.as_ref().is_some_and(|value| {
                value.len() != 16 || !value.bytes().all(|byte| byte.is_ascii_hexdigit())
            })
        {
            return Err("内核日志读取参数无效".into());
        }
        let mut tail = read_core_log(state, Some(kind), CORE_LOG_ROWS);
        let mut remaining = CORE_LOG_TEXT_BYTES;
        let count = tail.lines.len();
        for (index, line) in tail.lines.iter_mut().enumerate() {
            truncate_log_text(line, LOG_LINE_BYTES.min(remaining / (count - index)));
            remaining -= line.len();
        }
        let mut hasher = DefaultHasher::new();
        tail.path.hash(&mut hasher);
        tail.lines.hash(&mut hasher);
        let revision = format!("{:016x}", hasher.finish());
        let changed = params.revision.as_deref() != Some(revision.as_str());
        let file = tail
            .path
            .as_deref()
            .and_then(|path| Path::new(path).file_name())
            .and_then(|name| name.to_str());
        return Ok(json!({
            "runningKinds": running_kinds,
            "revision": revision,
            "file": file,
            "lines": changed.then_some(tail.lines),
        }));
    }

    if params.revision.is_some()
        || params.after_id.is_some() != params.session.is_some()
        || params
            .query
            .as_ref()
            .is_some_and(|query| query.len() > LOG_QUERY_BYTES)
    {
        return Err("应用日志读取参数无效".into());
    }
    let min_level = match params.min_level.as_deref() {
        Some("trace") => LogLevel::Trace,
        Some("debug") => LogLevel::Debug,
        Some("info") | None => LogLevel::Info,
        Some("warn") => LogLevel::Warn,
        Some("error") => LogLevel::Error,
        _ => return Err("日志级别无效".into()),
    };
    let read = |after_id| {
        read_application_logs(AppLogQuery {
            min_level,
            limit: APP_LOG_ROWS,
            query: params.query.as_deref(),
            after_id,
        })
    };
    let mut batch = read(params.after_id);
    let replace = params.session != Some(batch.session);
    if replace && params.after_id.is_some() {
        batch = read(None);
    }
    bound_app_log_text(&mut batch);
    Ok(json!({"runningKinds": running_kinds, "batch": batch, "replace": replace}))
}

fn bound_app_log_text(batch: &mut LogBatch) {
    let mut remaining = APP_LOG_TEXT_BYTES;
    let count = batch.entries.len();
    for (index, entry) in batch.entries.iter_mut().enumerate() {
        let share = remaining / (count - index);
        truncate_log_text(&mut entry.target, 256.min(share));
        truncate_log_text(
            &mut entry.message,
            LOG_LINE_BYTES.min(share - entry.target.len()),
        );
        remaining -= entry.target.len() + entry.message.len();
    }
}

fn truncate_log_text(text: &mut String, limit: usize) {
    if text.len() <= limit {
        return;
    }
    const MARK: &str = "…";
    let mut end = limit.saturating_sub(MARK.len());
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text.truncate(end);
    if limit >= MARK.len() {
        text.push_str(MARK);
    }
}

fn clear_logs(state: &AppState, params: &Value) -> Result<Value, String> {
    let params = LogClearParams::deserialize(params).map_err(|_| "日志清空参数无效")?;
    match params.source.core() {
        Some(kind) => clear_selected_core_log(state, kind),
        None => clear_application_logs(),
    }
    .map_err(|_| "无法清空所选日志")?;
    Ok(Value::Null)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FrontendLogParams {
    level: Option<String>,
    message: String,
}

fn log_frontend_event(params: &Value) -> Result<Value, String> {
    let input = FrontendLogParams::deserialize(params).map_err(|_| "前端日志参数无效")?;
    let level = input
        .level
        .as_deref()
        .and_then(LogLevel::parse)
        .unwrap_or(LogLevel::Error);
    let message: String = input.message.chars().take(4000).collect();
    if !message.trim().is_empty() {
        crate::app_log::push(level, "flutter", message);
    }
    Ok(Value::Null)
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
                        server: &row.node.server,
                        port: row.node.port,
                        subscription_id: &row.subscription_id,
                        subscription_name: names.get(row.subscription_id.as_str())?,
                        latency_ms: row.node.latency_ms,
                        latency_at: row.node.latency_at,
                        latency_method: row.latency_method.as_deref(),
                        latency_error: row.latency_error.as_deref(),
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
    fn log_ipc_only_accepts_known_sources_and_parameters() {
        let read = json!({"source": "xray", "revision": "0000000000000000"});
        assert_eq!(
            LogReadParams::deserialize(&read).unwrap().source.core(),
            Some(CoreKind::Xray)
        );
        for invalid in [
            json!({"source": "other"}),
            json!({"source": "app", "path": "outside.log"}),
            json!({"source": "singbox", "limit": 10_000}),
        ] {
            assert!(LogReadParams::deserialize(&invalid).is_err());
        }
        assert!(LogClearParams::deserialize(&json!({"source": "app"})).is_ok());
        assert!(
            LogClearParams::deserialize(&json!({"source": "app", "path": "outside.log"})).is_err()
        );
    }

    #[test]
    fn app_log_payload_is_bounded_without_dropping_cursor_rows() {
        let mut batch = LogBatch {
            entries: (1..=APP_LOG_ROWS as u64)
                .map(|id| crate::app_log::LogEntry {
                    id,
                    ts_ms: 0,
                    level: LogLevel::Info,
                    target: "模块".repeat(200),
                    message: "记录".repeat(2000),
                })
                .collect(),
            cursor: APP_LOG_ROWS as u64,
            session: 7,
        };
        bound_app_log_text(&mut batch);
        assert_eq!(batch.entries.len(), APP_LOG_ROWS);
        assert_eq!(batch.entries.last().unwrap().id, batch.cursor);
        assert_eq!(batch.session, 7);
        assert!(batch.entries.iter().all(|row| row.message.ends_with('…')));
        assert!(
            batch
                .entries
                .iter()
                .map(|row| row.target.len() + row.message.len())
                .sum::<usize>()
                <= APP_LOG_TEXT_BYTES
        );
    }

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

    #[test]
    fn core_download_progress_event_frame_has_no_id_and_preserves_fields() {
        let mut buffer = Vec::new();
        {
            let output = Mutex::new(&mut buffer);
            let progress = crate::core::CoreDownloadProgress {
                kind: "singbox".into(),
                stage: "downloading",
                downloaded: 12_582_912,
                total: Some(30_000_000),
                percent: Some(42),
                via_proxy: true,
            };
            let data = serde_json::to_value(progress).unwrap();
            write_reply(
                &output,
                json!({"event": "core_download_progress", "data": data}),
            )
            .unwrap();
        }
        let frame: Value = serde_json::from_slice(&buffer).unwrap();
        assert!(frame.get("id").is_none());
        assert_eq!(frame["event"], "core_download_progress");
        assert_eq!(frame["data"]["kind"], "singbox");
        assert_eq!(frame["data"]["stage"], "downloading");
        assert_eq!(frame["data"]["downloaded"], 12_582_912);
        assert_eq!(frame["data"]["total"], 30_000_000);
        assert_eq!(frame["data"]["percent"], 42);
        assert_eq!(frame["data"]["via_proxy"], true);
    }

    #[test]
    fn latency_event_frames_have_no_id_and_preserve_fields() {
        let mut buffer = Vec::new();
        {
            let output = Mutex::new(&mut buffer);
            let result = crate::services::latency::LatencyResult {
                id: "node-1".into(),
                name: "HK 01".into(),
                latency_ms: Some(88),
                error: None,
                tested_at: 1_700_000_000,
                method: "clash_api".into(),
            };
            emit_latency_result(&output, &result, false);
        }
        let frame: Value = serde_json::from_slice(&buffer).unwrap();
        assert!(frame.get("id").is_none());
        assert_eq!(frame["event"], "latency_result");
        assert_eq!(frame["data"]["id"], "node-1");
        assert_eq!(frame["data"]["latency_ms"], 88);
        assert_eq!(frame["data"]["tested_at"], 1_700_000_000);
        assert_eq!(frame["data"]["method"], "clash_api");
        assert_eq!(frame["data"]["custom"], false);

        let mut changed_buf = Vec::new();
        {
            let output = Mutex::new(&mut changed_buf);
            let changes = vec![crate::state::NodeLatencyChange {
                id: "node-2".into(),
                name: "JP 02".into(),
                latency_ms: None,
                latency_at: Some(1_700_000_010),
                latency_error: Some("timeout: timed out".into()),
                method: "singbox_http".into(),
            }];
            write_reply(
                &output,
                json!({"event": "node_latency_changed", "data": serialize(changes).unwrap()}),
            )
            .unwrap();
        }
        let changed: Value = serde_json::from_slice(&changed_buf).unwrap();
        assert!(changed.get("id").is_none());
        assert_eq!(changed["event"], "node_latency_changed");
        assert_eq!(changed["data"][0]["id"], "node-2");
        assert_eq!(changed["data"][0]["latency_at"], 1_700_000_010);
        assert_eq!(changed["data"][0]["latency_error"], "timeout: timed out");
        assert_eq!(changed["data"][0]["method"], "singbox_http");
    }
}
