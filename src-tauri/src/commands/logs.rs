use crate::app_log::{self, LogBatch, LogLevel};
use crate::core::CoreKind;
use crate::state::AppState;
use serde::Serialize;
use tauri::State;

pub(crate) struct AppLogQuery<'a> {
    pub min_level: LogLevel,
    pub limit: usize,
    pub query: Option<&'a str>,
    pub after_id: Option<u64>,
}

pub(crate) fn read_application_logs(query: AppLogQuery<'_>) -> LogBatch {
    app_log::list(
        query.min_level,
        query.limit.clamp(1, 2_000),
        query.query,
        query.after_id,
    )
}

pub(crate) fn clear_application_logs() -> Result<(), String> {
    app_log::clear()
}

pub(crate) fn log_core_kind(kind: &str) -> Option<CoreKind> {
    match kind {
        "singbox" => Some(CoreKind::SingBox),
        "xray" => Some(CoreKind::Xray),
        "mihomo" => Some(CoreKind::Mihomo),
        _ => None,
    }
}

#[tauri::command]
pub async fn list_app_logs(
    min_level: Option<String>,
    limit: Option<usize>,
    query: Option<String>,
    after_id: Option<u64>,
) -> Result<LogBatch, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let level = min_level
            .as_deref()
            .and_then(LogLevel::parse)
            .unwrap_or(LogLevel::Info);
        Ok(read_application_logs(AppLogQuery {
            min_level: level,
            limit: limit.unwrap_or(500),
            query: query.as_deref(),
            after_id,
        }))
    })
    .await
    .map_err(|e| format!("list logs task: {e}"))?
}

#[tauri::command(async)]
pub fn clear_app_logs() -> Result<(), String> {
    clear_application_logs()
}

/// Frontend crash/error sink: render exceptions (ErrorBoundary catches),
/// uncaught errors and unhandled rejections land in the app log under the
/// `webview` target, so a white-screen-class UI failure leaves a diagnosis
/// trail (Logs page → 应用日志) instead of dying silently.
#[tauri::command(async)]
pub fn log_frontend_event(level: Option<String>, message: String) -> Result<(), String> {
    let level = level
        .as_deref()
        .and_then(LogLevel::parse)
        .unwrap_or(LogLevel::Error);
    // Frontend strings can be huge (stack traces, component trees) — clamp
    // so one bad crash can't bloat the log file or the in-memory ring.
    let message = message.chars().take(4000).collect::<String>();
    app_log::push(level, "webview", message);
    Ok(())
}

#[derive(Debug, Serialize)]
pub struct CoreLogTail {
    /// Absolute path of the log file (current or last core session).
    pub path: Option<String>,
    pub lines: Vec<String>,
}

/// Tail of a core's hourly log file (Logs page kernel-log view). Xray has
/// no per-connection API, so its raw log carries accepted connections and
/// routing decisions — read at `info` level. `kind` selects which core's
/// file to read (sing-box | xray | mihomo) — under multi-core mode the
/// sidecar writes its own file separate from the main core's; `None` keeps
/// the historical behavior of tailing the main core.
#[tauri::command(async)]
pub fn get_core_log_tail(
    state: State<'_, AppState>,
    limit: Option<usize>,
    kind: Option<String>,
) -> Result<CoreLogTail, String> {
    Ok(read_core_log(
        &state,
        // Legacy / default: whatever the main manager last ran.
        kind.as_deref().and_then(log_core_kind),
        limit.unwrap_or(300),
    ))
}

pub(crate) fn read_core_log(state: &AppState, kind: Option<CoreKind>, limit: usize) -> CoreLogTail {
    let limit = limit.clamp(1, 1_000);
    let runtime = state.lock_runtime();
    let tail = match kind {
        Some(kind) => runtime.core_log_tail_for(kind, limit),
        None => runtime.core.core_log_tail(limit),
    };
    drop(runtime);
    match tail {
        Some((path, lines)) => CoreLogTail {
            path: Some(path.display().to_string()),
            lines,
        },
        None => CoreLogTail {
            path: None,
            lines: Vec::new(),
        },
    }
}

/// Truncate the current-hour log file of the given core (same manager
/// resolution as `get_core_log_tail`). Only the file this app instance
/// writes is cleared — previous hours' rotated files stay for retention.
#[tauri::command(async)]
pub fn clear_core_log(state: State<'_, AppState>, kind: String) -> Result<(), String> {
    let kind = log_core_kind(&kind).ok_or_else(|| format!("unknown core kind: {kind}"))?;
    clear_selected_core_log(&state, kind)
}

pub(crate) fn clear_selected_core_log(state: &AppState, kind: CoreKind) -> Result<(), String> {
    state
        .lock_runtime()
        .core_log_clear_for(kind)
        .map_err(|e| e.to_string())
}
