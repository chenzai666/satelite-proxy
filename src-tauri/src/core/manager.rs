//! Core process lifecycle (sing-box / Xray).

use crate::core::kind::CoreKind;
use crate::error::{AppError, AppResult};
use serde::Serialize;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

#[cfg(all(windows, feature = "flutter-preview"))]
#[path = "preview_tun.rs"]
mod preview_tun;

/// Windows process creation flag: do not allocate a console window for the child.
/// sing-box.exe is a console subsystem program, so without this a black cmd window
/// flashes on screen every time we spawn it.
#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CoreState {
    Stopped,
    Starting,
    Running,
    Stopping,
    Error,
}

/// How the core process is owned.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
enum RunMode {
    #[default]
    None,
    /// Direct child of the GUI process (macOS TUN: setuid binary, still our Child).
    Sidecar,
    /// Windows TUN: elevated helper process.
    #[allow(dead_code)] // constructed only on Windows
    ElevatedPid,
}

#[derive(Debug)]
pub struct CoreManager {
    child: Option<Child>,
    /// Windows TUN elevated process, or legacy macOS elevated (should be unused).
    elevated_pid: Option<u32>,
    #[cfg(all(windows, feature = "flutter-preview"))]
    preview_elevation: Option<preview_tun::Elevation>,
    run_mode: RunMode,
    state: CoreState,
    last_error: Option<String>,
    config_path: Option<PathBuf>,
    binary_path: Option<PathBuf>,
    log_path: Option<PathBuf>,
    log_dir: Option<PathBuf>,
    /// Which core the current/last session runs (log prefix, CLI args).
    kind: CoreKind,
    /// Ports the current/last session bound (mixed + api + extras). `stop()`
    /// waits for these to actually release before returning, so a restart
    /// immediately after never races the outgoing process for the socket.
    owned_ports: Vec<u16>,
}

impl Default for CoreManager {
    fn default() -> Self {
        Self {
            child: None,
            elevated_pid: None,
            #[cfg(all(windows, feature = "flutter-preview"))]
            preview_elevation: None,
            run_mode: RunMode::None,
            state: CoreState::Stopped,
            last_error: None,
            config_path: None,
            binary_path: None,
            log_path: None,
            log_dir: None,
            kind: CoreKind::SingBox,
            owned_ports: Vec::new(),
        }
    }
}

impl CoreManager {
    pub fn state(&self) -> CoreState {
        self.state
    }

    /// True only for a core process launched by this session through the
    /// Windows UAC path. The status card uses this to distinguish a normal
    /// process from a TUN core that is currently elevated.
    #[allow(dead_code)]
    pub fn is_windows_elevated(&self) -> bool {
        matches!(self.run_mode, RunMode::ElevatedPid) && self.is_running()
    }

    pub fn last_error(&self) -> Option<&str> {
        self.last_error.as_deref()
    }

    pub fn log_path(&self) -> Option<&Path> {
        self.log_path.as_deref()
    }

    pub fn latest_log_path(&self) -> Option<PathBuf> {
        self.log_dir
            .as_ref()
            .map(|dir| crate::log_retention::hourly_path(dir, self.kind.log_prefix()))
            .filter(|path| path.exists())
            .or_else(|| self.log_path.clone())
    }

    /// Tail the newest available hourly log for this kind, even before it starts.
    pub(crate) fn core_log_tail(
        dir: &Path,
        kind: CoreKind,
        limit: usize,
    ) -> Option<(PathBuf, Vec<String>)> {
        core_log_tail_at(dir, kind, crate::log_retention::current_hour(), limit)
    }

    /// Truncate the current hour and hide rotated history from the log view.
    pub(crate) fn clear_log(dir: &Path, kind: CoreKind) -> AppResult<()> {
        clear_core_log_at(dir, kind, crate::log_retention::current_hour())
    }

    pub fn is_running(&self) -> bool {
        matches!(self.state, CoreState::Running)
    }

    /// Test-only state injection for liveness-dependent AppState paths. A
    /// manager without a child keeps the forced state across poll() calls.
    #[cfg(test)]
    pub(crate) fn force_state_for_tests(&mut self, state: CoreState) {
        self.state = state;
    }

    /// Kind of the current/last session — set by `start_with_ports`. Callers
    /// wanting the *actual* running core (e.g. custom sing-box profiles keep
    /// running sing-box even when `settings.core_type` is xray) read this.
    pub fn kind(&self) -> CoreKind {
        self.kind
    }

    /// PID of the running core process, however it's owned (sidecar child or elevated).
    pub fn pid(&self) -> Option<u32> {
        match self.run_mode {
            RunMode::Sidecar => self.child.as_ref().map(|c| c.id()),
            RunMode::ElevatedPid => self.elevated_pid,
            RunMode::None => None,
        }
    }

    /// Reap child if it exited; update state with log tail when possible.
    pub fn poll(&mut self) {
        if let Some(pid) = self.elevated_pid {
            #[cfg(not(all(windows, feature = "flutter-preview")))]
            let exited = !pid_alive(pid);
            #[cfg(all(windows, feature = "flutter-preview"))]
            let (exited, exit_code) = {
                let Some(elevation) = self.preview_elevation.as_ref() else {
                    self.preview_elevation_error(format!("缺少预览 TUN 助手 (PID {pid}) 的句柄"));
                    return;
                };
                match elevation.exited() {
                    Ok(false) => (false, None),
                    Ok(true) => (true, elevation.exit_code()),
                    Err(error) => {
                        let signal_error = elevation.signal_stop().err();
                        let mut message = format!("检查预览 TUN 助手 (PID {pid}) 失败：{error}");
                        if let Some(error) = signal_error {
                            message.push_str(&format!("。发送停止事件失败：{error}"));
                        }
                        self.preview_elevation_error(message);
                        return;
                    }
                }
            };
            if exited {
                #[cfg(all(windows, feature = "flutter-preview"))]
                {
                    self.preview_elevation = None;
                }
                self.elevated_pid = None;
                self.run_mode = RunMode::None;
                if self.state == CoreState::Stopping {
                    self.state = CoreState::Stopped;
                } else if self.state != CoreState::Stopped {
                    self.state = CoreState::Error;
                    let detail = self
                        .latest_log_path()
                        .as_ref()
                        .and_then(|p| read_log_tail(p, 4000))
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or_else(|| {
                            format!("elevated {} (pid {pid}) exited", self.kind.display_name())
                        });
                    crate::app_log::warn(
                        "core",
                        format!(
                            "{} exited unexpectedly (elevated pid {pid})",
                            self.kind.display_name()
                        ),
                    );
                    #[cfg(all(windows, feature = "flutter-preview"))]
                    let detail = match exit_code {
                        Some(code) => format!("预览 TUN 助手已退出（退出码 {code}）\n{detail}"),
                        None => detail,
                    };
                    self.last_error = Some(map_core_startup_hint(&strip_ansi(&detail)));
                }
            }
            return;
        }

        if let Some(child) = self.child.as_mut() {
            match child.try_wait() {
                Ok(Some(status)) => {
                    self.child = None;
                    self.run_mode = RunMode::None;
                    if self.state == CoreState::Stopping {
                        self.state = CoreState::Stopped;
                    } else {
                        self.state = CoreState::Error;
                        crate::app_log::warn(
                            "core",
                            format!(
                                "{} exited unexpectedly ({status})",
                                self.kind.display_name()
                            ),
                        );
                        let detail = self
                            .latest_log_path()
                            .as_ref()
                            .and_then(|p| read_log_tail(p, 4000))
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or_else(|| {
                                format!("{} exited: {status}", self.kind.display_name())
                            });
                        self.last_error = Some(map_core_startup_hint(&strip_ansi(&detail)));
                    }
                }
                Ok(None) => {}
                Err(e) => {
                    self.child = None;
                    self.run_mode = RunMode::None;
                    self.state = CoreState::Error;
                    self.last_error = Some(e.to_string());
                }
            }
        }
    }

    pub fn check_config(kind: CoreKind, binary: &Path, config: &Path) -> AppResult<()> {
        let mut cmd = Command::new(binary);
        cmd.args(kind.check_command_args(config));
        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);
        let out = cmd
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .map_err(|e| AppError::Core(format!("check spawn failed: {e}")))?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            let out_s = String::from_utf8_lossy(&out.stdout);
            let mut detail = String::new();
            let e = strip_ansi(err.trim());
            let o = strip_ansi(out_s.trim());
            if !e.is_empty() {
                detail.push_str(&e);
            }
            if !o.is_empty() {
                if !detail.is_empty() {
                    detail.push('\n');
                }
                detail.push_str(&o);
            }

            // SIGKILL / no message ⇒ process killed externally (not a JSON/DNS parse error).
            let status_s = out.status.to_string();
            let killed = status_s.contains("SIGKILL")
                || status_s.contains("signal: 9")
                || out.status.code().is_none() && detail.is_empty();
            if detail.is_empty() {
                detail = if killed {
                    "进程被系统强制结束 (SIGKILL)，通常不是配置/DNS 语法错误。\n\
                     常见原因：\n\
                     1) 路径未加引号：Application Support 含空格，须写成\n\
                        core check -c \"/Users/…/Application Support/…/active.json\"\n\
                     2) 从 target/debug/resources 直接跑内置内核可能被 macOS 杀掉\n\
                        （应用会复制到 Application Support/…/bin/ 再执行）\n\
                     3) 内存不足 / 安全软件拦截\n\
                     请用:  \"…/bin/core\" check -c \"…/active.json\""
                        .into()
                } else {
                    format!("exit status {status_s}")
                };
            } else if killed {
                detail = format!(
                    "{detail}\n(进程随后被 SIGKILL；若仅有此信号，优先排查路径空格/二进制路径，而非 DNS)"
                );
            }

            let message = format!(
                "{} check failed ({status_s})\nconfig: {}\nbinary: {}\n{detail}",
                kind.display_name(),
                config.display(),
                binary.display(),
            );
            crate::app_log::error("core", message.clone());
            return Err(AppError::Core(message));
        }
        Ok(())
    }

    /// True if nothing is listening on 127.0.0.1:port.
    pub fn is_port_free(port: u16) -> bool {
        TcpListener::bind(("127.0.0.1", port)).is_ok()
    }

    pub fn has_port_listener(port: u16) -> bool {
        port_has_listener(port)
    }

    /// Force-free a TCP listen port: kill listeners and wait for true
    /// bindability. A just-killed Go core can leave accepted sockets behind
    /// after netstat no longer shows a LISTEN row; those sockets can still
    /// reject a replacement bind on Windows.
    pub fn force_free_port(port: u16, residue_wait: Duration) -> AppResult<()> {
        if Self::is_port_free(port) {
            return Ok(());
        }
        #[cfg(all(windows, feature = "flutter-preview"))]
        if crate::flutter_backend::active() {
            let deadline = std::time::Instant::now() + residue_wait;
            while std::time::Instant::now() < deadline {
                match preview_tun::has_tcp_listener(port) {
                    Ok(false) => {}
                    Ok(true) => break,
                    Err(error) => {
                        crate::app_log::warn(
                            "core",
                            format!("检查 TCP 监听端口 {port} 失败：{error}"),
                        );
                        break;
                    }
                }
                std::thread::sleep(
                    Duration::from_millis(50)
                        .min(deadline.saturating_duration_since(std::time::Instant::now())),
                );
                if Self::is_port_free(port) {
                    return Ok(());
                }
            }
            return Err(AppError::Core(format!("端口 {port} 已被占用")));
        }
        let mut killed = kill_listeners_on_port(port);

        // No visible listener can still mean teardown residue. Wait a bounded
        // moment for the OS to reclaim it; if a new listener appears, fall
        // through to the kill path rather than idling out the deadline.
        if !port_has_listener(port) {
            let deadline = std::time::Instant::now() + residue_wait;
            while !Self::is_port_free(port) && std::time::Instant::now() < deadline {
                if port_has_listener(port) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            if Self::is_port_free(port) {
                return Ok(());
            }
        }

        // Real LISTEN holder: wait briefly for kill to take effect (~360ms max).
        for i in 0..12 {
            if Self::is_port_free(port) {
                return Ok(());
            }
            if !port_has_listener(port) {
                std::thread::sleep(Duration::from_millis(30));
                continue;
            }
            if i == 4 || i == 8 {
                killed = kill_listeners_on_port(port);
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        if Self::is_port_free(port) {
            return Ok(());
        }
        let manual = if cfg!(windows) {
            format!("netstat -ano | findstr :{port}")
        } else {
            format!("sudo lsof -iTCP:{port} -sTCP:LISTEN")
        };
        let snapshot = port_socket_snapshot(port);
        Err(AppError::Core(format!(
            "端口 {port} 仍被占用（已尝试结束监听进程: {killed}）。可手动: {manual}\n当前端口状态: {snapshot}"
        )))
    }

    /// Ensure mixed + API ports are free (kill leftovers from previous runs).
    pub fn ensure_ports_free(ports: &[u16], residue_wait: Duration) -> AppResult<()> {
        let list: Vec<u16> = ports.iter().copied().filter(|p| *p != 0).collect();
        if list.is_empty() {
            return Ok(());
        }
        for &p in &list {
            Self::force_free_port(p, residue_wait)?;
        }
        Ok(())
    }

    /// Start core.
    ///
    /// When `elevated` is true (TUN):
    /// - **macOS**: one-time setuid on the core binary (`chown root:admin` + `chmod +sx`),
    ///   then normal sidecar spawn (euid root, ruid user — parent can kill).
    /// - **Windows**: UAC-elevate the core directly.
    pub fn start_with_ports(
        &mut self,
        kind: CoreKind,
        binary: &Path,
        config: &Path,
        log_dir: &Path,
        mixed_port: u16,
        api_port: Option<u16>,
        extra_ports: &[u16],
        elevated: bool,
        resource_dir: Option<&Path>,
    ) -> AppResult<()> {
        match self.start_with_ports_inner(
            kind,
            binary,
            config,
            log_dir,
            mixed_port,
            api_port,
            extra_ports,
            elevated,
            resource_dir,
        ) {
            Err(error) if is_stale_cache_db_error(&error.to_string()) => {
                #[cfg(target_os = "macos")]
                if let Some(config_dir) = config.parent() {
                    let cache_path = config_dir.join("cache.db");
                    crate::app_log::warn(
                        "core",
                        format!(
                            "stale cache.db blocked core start; recreating {}",
                            cache_path.display()
                        ),
                    );
                    super::macos_auth::remove_stale_cache_db(&cache_path)?;
                    return self.start_with_ports_inner(
                        kind,
                        binary,
                        config,
                        log_dir,
                        mixed_port,
                        api_port,
                        extra_ports,
                        elevated,
                        resource_dir,
                    );
                }
                Err(error)
            }
            other => other,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn start_with_ports_inner(
        &mut self,
        kind: CoreKind,
        binary: &Path,
        config: &Path,
        log_dir: &Path,
        mixed_port: u16,
        api_port: Option<u16>,
        extra_ports: &[u16],
        elevated: bool,
        _resource_dir: Option<&Path>,
    ) -> AppResult<()> {
        self.poll();
        if matches!(self.state, CoreState::Running | CoreState::Starting) {
            return Ok(());
        }

        // Preserve the old privilege mode before stop() clears run_mode.
        #[cfg(target_os = "windows")]
        let was_elevated = matches!(self.run_mode, RunMode::ElevatedPid);
        // Drop our own child first if still tracked.
        #[cfg(all(windows, feature = "flutter-preview"))]
        self.stop()?;
        #[cfg(not(all(windows, feature = "flutter-preview")))]
        let _ = self.stop();
        #[cfg(target_os = "macos")]
        let dropping_privilege = !elevated
            && self
                .binary_path
                .as_deref()
                .is_some_and(super::macos_auth::core_has_setuid);
        #[cfg(target_os = "windows")]
        let dropping_privilege = was_elevated && !elevated;
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        let dropping_privilege = false;
        let port_residue_wait = if dropping_privilege {
            Duration::from_millis(2000)
        } else {
            Duration::from_millis(250)
        };
        let mut ports = Vec::new();
        if mixed_port != 0 {
            ports.push(mixed_port);
        }
        if let Some(api) = api_port {
            if api != 0 && api != mixed_port {
                ports.push(api);
            }
        }
        for &p in extra_ports {
            if p != 0 && !ports.contains(&p) {
                ports.push(p);
            }
        }
        if !ports.is_empty() {
            Self::ensure_ports_free(&ports, port_residue_wait)?;
        }
        self.owned_ports = ports.clone();

        #[cfg(target_os = "macos")]
        if elevated {
            if let Err(e) = super::macos_auth::ensure_core_setuid(binary) {
                self.state = CoreState::Error;
                let msg = map_core_startup_hint(&e.to_string());
                self.last_error = Some(msg.clone());
                return Err(AppError::Core(msg));
            }
        } else if let Some(prev) = self.binary_path.as_deref() {
            // Switching away from a core that was setuid-elevated for TUN (its
            // binary is still root-owned setuid): a non-elevated bind on the
            // just-vacated ports can race that root socket's teardown even
            // after the process and its listener are gone. Elevating the new
            // core too clears that race — mirrors what happens whenever the
            // new core is later toggled into TUN itself.
            if prev != binary && super::macos_auth::core_has_setuid(prev) {
                if let Err(e) = super::macos_auth::ensure_core_setuid(binary) {
                    crate::app_log::warn(
                        "core",
                        format!("setuid carry-over for {} failed: {e}", kind.display_name()),
                    );
                }
            }
        }

        // sing-box and mihomo have a useful, relatively cheap preflight check.
        // Xray's `run -test -c` reparses the complete config (including the
        // geodata/routing tables) and the real `run -c` immediately performs
        // the same work again. On a normal generated config this duplicated
        // preflight can add several seconds to every core switch, while the
        // real process still supplies the authoritative validation and its
        // log tail is already surfaced on startup failure. Skip the redundant
        // Xray pre-check for both normal and elevated sessions. Elevated Xray
        // sessions must skip it anyway because testing a TUN config can create
        // the adapter before the actual UAC start path.
        let skip_check = kind == CoreKind::Xray;
        if !skip_check {
            Self::check_config(kind, binary, config)?;
        }
        // Light re-check only (first ensure_ports_free already waited if needed).
        for &p in &ports {
            if !Self::is_port_free(p) && port_has_listener(p) {
                Self::force_free_port(p, Duration::from_millis(2000))?;
            }
        }

        fs::create_dir_all(log_dir).map_err(|e| AppError::Core(format!("create log dir: {e}")))?;
        // One file per wall-clock hour. Core restarts within that hour append,
        // preserving the sequence around TUN and capture-mode transitions.
        let log_path = crate::log_retention::hourly_path(log_dir, kind.log_prefix());
        crate::log_retention::cleanup_current_hour(log_dir)
            .map_err(|e| AppError::Core(format!("clean logs: {e}")))?;
        let _ = open_hourly_log(&log_path).map_err(|e| AppError::Core(format!("open log: {e}")))?;

        self.state = CoreState::Starting;
        self.last_error = None;
        self.log_path = Some(log_path.clone());
        self.log_dir = Some(log_dir.to_path_buf());
        self.config_path = Some(config.to_path_buf());
        self.binary_path = Some(binary.to_path_buf());
        self.kind = kind;
        self.elevated_pid = None;
        self.child = None;
        self.run_mode = RunMode::None;

        #[cfg(target_os = "windows")]
        if elevated {
            return self.start_elevated_windows(kind, binary, config, &log_path, mixed_port);
        }

        let run_args = kind.run_command_args(config);
        crate::app_log::info(
            "core",
            format!(
                "starting {}: {}",
                kind.display_name(),
                format_command_line(binary, &run_args)
            ),
        );
        let mut cmd = Command::new(binary);
        cmd.args(&run_args);
        // sing-box writes cache.db (fakeip/rule-set cache) relative to its cwd.
        // GUI apps launched from Finder/Dock inherit cwd "/" (read-only), which
        // makes cache_file init FATAL as soon as it's enabled. Anchor cwd to the
        // config's own directory (always writable — active.json lives there).
        if let Some(dir) = config.parent() {
            cmd.current_dir(dir);
        }
        if let Some(bin_dir) = binary.parent() {
            cmd.envs(kind.spawn_env(bin_dir));
        }
        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);
        let child = cmd
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                let message = format!("spawn {} failed: {e}", kind.display_name());
                crate::app_log::error("core", message.clone());
                self.state = CoreState::Error;
                self.last_error = Some(e.to_string());
                AppError::Core(message)
            })?;

        // Tie the child to the parent's lifetime via a Job Object: if this
        // process dies for any reason (crash, installer kill, Task Manager),
        // Windows reaps sing-box too — preventing orphaned ports on next launch.
        #[cfg(target_os = "windows")]
        {
            if let Err(e) = super::job::ensure_child_killed_on_parent_exit(child.id()) {
                crate::app_log::warn(
                    "core",
                    format!("job-object bind failed (orphan possible on crash): {e}"),
                );
            }
        }

        #[cfg(target_os = "macos")]
        if elevated {
            crate::app_log::info(
                "core",
                format!(
                    "started setuid sing-box as sidecar pid={} (TUN)",
                    child.id()
                ),
            );
        }

        let mut child = child;
        let writer = std::sync::Arc::new(std::sync::Mutex::new(RotatingCoreWriter::new(
            log_dir.to_path_buf(),
            kind.log_prefix(),
        )));
        if let Some(stdout) = child.stdout.take() {
            spawn_rotating_log_copy(stdout, std::sync::Arc::clone(&writer));
        }
        if let Some(stderr) = child.stderr.take() {
            spawn_rotating_log_copy(stderr, writer);
        }
        self.child = Some(child);
        self.run_mode = RunMode::Sidecar;

        self.wait_until_ready(mixed_port)
    }

    /// Start the core elevated via UAC (Windows). Needed for TUN to create the
    /// virtual adapter. stdout/stderr are appended to `log_path` directly.
    /// The kind is re-derived inside the elevated helper from the binary path,
    /// so it is not forwarded again here.
    #[cfg(target_os = "windows")]
    fn start_elevated_windows(
        &mut self,
        kind: CoreKind,
        binary: &Path,
        config: &Path,
        _log_path: &Path,
        mixed_port: u16,
    ) -> AppResult<()> {
        crate::app_log::info(
            "core",
            format!(
                "starting {} (elevated): {}",
                kind.display_name(),
                format_command_line(binary, &kind.run_command_args(config))
            ),
        );
        let helper = std::env::current_exe()
            .map_err(|e| AppError::Core(format!("resolve log helper: {e}")))?;
        let log_dir = self
            .log_dir
            .as_ref()
            .ok_or_else(|| AppError::Core("log directory missing".into()))?;
        let args = format!(
            "--satelite-core-helper \"{}\" \"{}\" \"{}\"",
            escape_windows_arg(binary),
            escape_windows_arg(config),
            escape_windows_arg(log_dir)
        );

        #[cfg(feature = "flutter-preview")]
        let (stop_event, args) = preview_tun::create_stop_event(&args).map_err(|error| {
            self.preview_elevation_error(format!("创建预览 TUN 停止事件失败：{error}"))
        })?;

        let elevated = match super::elevate::run_elevated(&helper, &args, None) {
            Ok(c) => c,
            Err(e) => {
                #[cfg(feature = "flutter-preview")]
                self.preview_elevation_error(e.to_string());
                #[cfg(not(feature = "flutter-preview"))]
                {
                    self.state = CoreState::Error;
                    self.last_error = Some(e.to_string());
                }
                return Err(e);
            }
        };
        let pid = elevated.pid;
        #[cfg(feature = "flutter-preview")]
        {
            let elevation = preview_tun::Elevation::new(stop_event, elevated);
            if pid == 0 {
                return Err(self.preview_elevation_error("无法读取预览 TUN 助手 PID".into()));
            }
            self.preview_elevation = Some(elevation);
        }

        self.elevated_pid = Some(pid);
        self.run_mode = RunMode::ElevatedPid;
        self.wait_until_ready(mixed_port)
    }

    fn start_failed_error(&mut self) -> AppError {
        let err = self
            .last_error
            .clone()
            .unwrap_or_else(|| "process exited immediately".into());
        crate::app_log::error(
            "core",
            format!("{} failed to start: {err}", self.kind.display_name()),
        );
        self.state = CoreState::Error;
        #[cfg(all(windows, feature = "flutter-preview"))]
        if self.preview_elevation.is_some() {
            return AppError::Core(map_core_startup_hint(&err));
        }
        self.run_mode = RunMode::None;
        AppError::Core(map_core_startup_hint(&err))
    }

    fn wait_until_ready(&mut self, mixed_port: u16) -> AppResult<()> {
        // wait a bit for immediate FATAL
        for _ in 0..20 {
            std::thread::sleep(Duration::from_millis(100));
            self.poll();
            if !self.process_tracked_alive() {
                return Err(self.start_failed_error());
            }
            if !Self::is_port_free(mixed_port) {
                break;
            }
        }

        self.poll();
        if !self.process_tracked_alive() {
            return Err(self.start_failed_error());
        }

        self.state = CoreState::Running;
        Ok(())
    }

    fn process_tracked_alive(&self) -> bool {
        match self.run_mode {
            #[cfg(all(windows, feature = "flutter-preview"))]
            RunMode::ElevatedPid => {
                self.preview_elevation.is_some() && self.state != CoreState::Error
            }
            #[cfg(not(all(windows, feature = "flutter-preview")))]
            RunMode::ElevatedPid => self.elevated_pid.map(pid_alive).unwrap_or(false),
            RunMode::Sidecar => self.child.is_some(),
            RunMode::None => false,
        }
    }

    #[cfg(all(windows, feature = "flutter-preview"))]
    fn preview_elevation_error(&mut self, message: String) -> AppError {
        if self.last_error.as_deref() != Some(message.as_str()) {
            crate::app_log::error("core", message.clone());
        }
        self.state = CoreState::Error;
        self.last_error = Some(message.clone());
        AppError::Core(message)
    }

    pub fn stop(&mut self) -> AppResult<()> {
        self.poll();

        #[cfg(all(windows, feature = "flutter-preview"))]
        if let Some(elevation) = self.preview_elevation.as_ref() {
            self.state = CoreState::Stopping;
            if let Err(error) = elevation.stop() {
                let pid = elevation.pid();
                return Err(self.preview_elevation_error(format!(
                    "停止预览 TUN 助手 (PID {pid}) 失败：{error}"
                )));
            }
            self.preview_elevation = None;
            self.elevated_pid = None;
            self.run_mode = RunMode::None;
            self.state = CoreState::Stopped;
            self.last_error = None;
            return Ok(());
        }

        #[cfg(not(all(windows, feature = "flutter-preview")))]
        if let Some(pid) = self.elevated_pid {
            self.state = CoreState::Stopping;
            elevated_kill(pid);
            let deadline = std::time::Instant::now() + Duration::from_secs(4);
            while pid_alive(pid) && std::time::Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(80));
            }
            if pid_alive(pid) {
                elevated_kill_force(pid);
            }
            if pid_alive(pid) {
                // Do NOT forget the PID — caller must know stop failed.
                self.state = CoreState::Error;
                self.last_error = Some(format!(
                    "无法结束 elevated sing-box (pid {pid})；可能需要管理员权限"
                ));
                return Err(AppError::Core(self.last_error.clone().unwrap_or_default()));
            }
            self.elevated_pid = None;
            self.run_mode = RunMode::None;
            self.state = CoreState::Stopped;
            self.last_error = None;
            return Ok(());
        }

        let Some(mut child) = self.child.take() else {
            self.run_mode = RunMode::None;
            self.state = CoreState::Stopped;
            return Ok(());
        };

        self.state = CoreState::Stopping;

        #[cfg(unix)]
        {
            let _ = Command::new("kill")
                .args(["-TERM", &child.id().to_string()])
                .status();
        }
        #[cfg(not(unix))]
        {
            let _ = child.kill();
        }

        let deadline = std::time::Instant::now() + Duration::from_millis(1500);
        loop {
            match child.try_wait() {
                Ok(Some(_)) => break,
                Ok(None) if std::time::Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(20));
                }
                Ok(None) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    break;
                }
                Err(_) => break,
            }
        }

        self.run_mode = RunMode::None;
        self.state = CoreState::Stopped;
        self.last_error = None;
        Ok(())
    }

    /// Wait for the ports the just-stopped session owned to actually clear
    /// (process-exited and socket-released are not the same instant — the OS
    /// can lag a moment after `wait()`/`try_wait()` returns). Bounded so a
    /// stuck/leaked port never hangs a restart; the next start's own
    /// `ensure_ports_free` sweep is the final backstop either way.
    ///
    /// The wait condition is true bindability (`is_port_free`), not just the
    /// netstat LISTEN row: a dead core's accepted sockets can linger without
    /// an owning listener. A visible foreign listener breaks early — only the
    /// later `ensure_ports_free` path is allowed to terminate it.
    ///
    /// Callers opt in explicitly (rather than this running inside `stop()`
    /// itself) because it probes each port, which `force_shutdown` must never
    /// do during app-exit shutdown (see there).
    pub fn await_owned_ports_released(&mut self) {
        let ports = std::mem::take(&mut self.owned_ports);
        let deadline = std::time::Instant::now() + Duration::from_millis(1000);
        for port in ports {
            while !Self::is_port_free(port) && std::time::Instant::now() < deadline {
                if Self::has_port_listener(port) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
        }
    }

    /// Hard-stop the managed core process during application exit.
    ///
    /// Do not run the port-orphan sweep here. On Windows, the OS rejects new
    /// process creation once shutdown is in progress, so spawning `netstat`
    /// from the exit callback produces a visible "netstat failed to start"
    /// error. The managed sidecar/elevated PID is stopped directly above; any
    /// stale listener is handled by `ensure_ports_free` on the next startup.
    pub fn force_shutdown(&mut self) {
        let _stop_result = self.stop();
        #[cfg(all(windows, feature = "flutter-preview"))]
        if _stop_result.is_err() && self.preview_elevation.is_some() {
            return;
        }
        self.state = CoreState::Stopped;
        self.child = None;
        self.elevated_pid = None;
        self.run_mode = RunMode::None;
        self.last_error = None;
    }
}

#[cfg(target_os = "windows")]
fn escape_windows_arg(path: &Path) -> String {
    path.to_string_lossy().replace('"', "\\\"")
}

/// Elevated helper entry point. It owns the real core child, captures both
/// output streams through the same hourly writer, and binds the child to a Job
/// Object so killing the helper also kills the core.
#[cfg(target_os = "windows")]
pub fn try_run_elevated_log_helper() -> Option<i32> {
    let args: Vec<_> = std::env::args_os().collect();
    #[cfg(not(feature = "flutter-preview"))]
    let marker = args
        .iter()
        .position(|value| value == "--satelite-core-helper")?;
    #[cfg(feature = "flutter-preview")]
    let marker = {
        if args.get(1)? != "--satelite-core-helper" {
            return None;
        }
        if args.len() != 9 || args[5] != preview_tun::LIFETIME_MARKER {
            eprintln!("[satelite-preview] invalid TUN helper arguments");
            return Some(2);
        }
        1
    };
    #[cfg(not(feature = "flutter-preview"))]
    if args.len() <= marker + 3 {
        return Some(2);
    }
    let binary = PathBuf::from(&args[marker + 1]);
    let config = PathBuf::from(&args[marker + 2]);
    let log_dir = PathBuf::from(&args[marker + 3]);
    let kind = CoreKind::from_binary_path(&binary);
    #[cfg(feature = "flutter-preview")]
    if !preview_tun::is_core_path(&binary, &log_dir, kind) {
        eprintln!("[satelite-preview] invalid TUN core path");
        return Some(2);
    }
    #[cfg(feature = "flutter-preview")]
    let report_error = |action: &str, error: &std::io::Error| {
        let message = format!("[satelite-preview] {action}: {error}\n");
        eprint!("{message}");
        // The backend opened this hourly file before requesting elevation.
        // Leave directory creation and log recovery to the normal writer.
        let path = crate::log_retention::hourly_path(&log_dir, kind.log_prefix());
        if let Ok(mut log) = OpenOptions::new().append(true).open(path) {
            let _ = log.write_all(message.as_bytes());
        }
    };
    #[cfg(feature = "flutter-preview")]
    let owner = match preview_tun::Owner::open(&args[6], &args[7], &args[8]) {
        Ok(owner) => owner,
        Err(error) => {
            report_error("bind TUN helper to its owner", &error);
            return Some(6);
        }
    };

    if let Err(_error) = fs::create_dir_all(&log_dir) {
        #[cfg(feature = "flutter-preview")]
        report_error("create core log directory", &_error);
        return Some(3);
    }
    let mut command = Command::new(&binary);
    command
        .args(kind.run_command_args(&config))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .creation_flags(CREATE_NO_WINDOW);
    // See start_with_ports: anchor cwd to the config dir so cache.db has a
    // writable, predictable location regardless of the launcher's own cwd.
    if let Some(dir) = config.parent() {
        command.current_dir(dir);
    }
    if let Some(bin_dir) = binary.parent() {
        command.envs(kind.spawn_env(bin_dir));
    }
    #[cfg(feature = "flutter-preview")]
    if let Err(error) = owner.check_active() {
        report_error("check TUN helper owner before starting core", &error);
        return Some(6);
    }
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(_error) => {
            #[cfg(feature = "flutter-preview")]
            report_error("spawn elevated core", &_error);
            return Some(4);
        }
    };
    if let Err(_error) = super::job::ensure_child_killed_on_parent_exit(child.id()) {
        #[cfg(feature = "flutter-preview")]
        {
            report_error("bind elevated core to its job", &_error);
            if let Err(error) = preview_tun::stop_core(&mut child) {
                report_error("stop elevated core after job bind failure", &error);
            }
        }
        #[cfg(not(feature = "flutter-preview"))]
        {
            let _ = child.kill();
            let _ = child.wait();
        }
        return Some(5);
    }
    #[cfg(feature = "flutter-preview")]
    let log_dir = log_dir.clone();
    let writer = std::sync::Arc::new(std::sync::Mutex::new(RotatingCoreWriter::new(
        log_dir,
        kind.log_prefix(),
    )));
    if let Some(stdout) = child.stdout.take() {
        spawn_rotating_log_copy(stdout, std::sync::Arc::clone(&writer));
    }
    if let Some(stderr) = child.stderr.take() {
        spawn_rotating_log_copy(stderr, writer);
    }
    #[cfg(feature = "flutter-preview")]
    return Some(match owner.wait_for_core(&mut child) {
        Ok(code) => code,
        Err(error) => {
            report_error("wait for or stop elevated core", &error);
            7
        }
    });
    #[cfg(not(feature = "flutter-preview"))]
    Some(
        child
            .wait()
            .ok()
            .and_then(|status| status.code())
            .unwrap_or(1),
    )
}

#[cfg(not(all(windows, feature = "flutter-preview")))]
fn pid_alive(pid: u32) -> bool {
    #[cfg(unix)]
    {
        Command::new("kill")
            .args(["-0", &pid.to_string()])
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
    }
    #[cfg(target_os = "windows")]
    {
        super::elevate::pid_alive(pid)
    }
    #[cfg(not(any(unix, target_os = "windows")))]
    {
        let _ = pid;
        false
    }
}

/// Terminate an elevated (non-service) sing-box process.
/// Windows: parent retains PROCESS_TERMINATE. macOS legacy path: osascript.
#[cfg(not(all(windows, feature = "flutter-preview")))]
fn elevated_kill(pid: u32) {
    #[cfg(target_os = "macos")]
    {
        let shell = format!("kill -TERM {pid} 2>/dev/null || true");
        let script = format!(
            "do shell script \"{}\" with administrator privileges",
            shell.replace('\\', "\\\\").replace('"', "\\\"")
        );
        let _ = Command::new("osascript").arg("-e").arg(&script).status();
    }
    #[cfg(target_os = "windows")]
    {
        let _ = super::elevate::terminate_pid(pid);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = Command::new("kill")
            .args(["-TERM", &pid.to_string()])
            .status();
    }
}

#[cfg(not(all(windows, feature = "flutter-preview")))]
fn elevated_kill_force(pid: u32) {
    #[cfg(target_os = "macos")]
    {
        let shell = format!("kill -KILL {pid} 2>/dev/null || true");
        let script = format!(
            "do shell script \"{}\" with administrator privileges",
            shell.replace('\\', "\\\\").replace('"', "\\\"")
        );
        let _ = Command::new("osascript").arg("-e").arg(&script).status();
    }
    #[cfg(target_os = "windows")]
    {
        let _ = super::elevate::terminate_pid(pid);
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = Command::new("kill")
            .args(["-KILL", &pid.to_string()])
            .status();
    }
}

fn format_command_line(binary: &Path, args: &[String]) -> String {
    let quote = |argument: &str| {
        if argument.contains(' ') {
            format!("\"{argument}\"")
        } else {
            argument.to_string()
        }
    };
    std::iter::once(quote(&binary.display().to_string()))
        .chain(args.iter().map(|argument| quote(argument)))
        .collect::<Vec<_>>()
        .join(" ")
}

fn is_stale_cache_db_error(error: &str) -> bool {
    let lower = error.to_ascii_lowercase();
    lower.contains("cache.db") && lower.contains("permission denied")
}

/// Appends actionable guidance for known core-startup / core-death failure
/// classes. All error-surface call sites should go through this wrapper so
/// every failure class gets exactly one hint. Currently: a locked `cache.db`
/// (see below) and TUN permission failures (see [`map_tun_permission_hint`]).
pub(crate) fn map_core_startup_hint(err: &str) -> String {
    let lower = err.to_ascii_lowercase();
    if (lower.contains("cache-file") || lower.contains("cache_file")) && lower.contains("timeout") {
        // `initialize cache-file: timeout` is the signature of an orphaned
        // elevated core from a previous session: the helper/sing-box pair
        // outlives a crashed session (nothing binds the helper to the app,
        // and the unprivileged app cannot terminate a higher-integrity
        // process), so the bolt file lock stays held until the user or a
        // reboot clears it. Say so — the raw FATAL line alone reads like a
        // config bug.
        format!(
            "{err}\n\n{}",
            "sing-box 的 cache.db 被其他进程占用（初始化超时）。通常是上次会话异常退出后残留的管理员权限 sing-box 仍在运行，普通权限无法结束它。\n\
             处理：以管理员身份运行任务管理器结束 sing-box.exe，或重启电脑后重试；残留进程还持有 TUN 虚拟网卡，放着不管可能导致无法上网。"
        )
    } else {
        map_tun_permission_hint(err)
    }
}

/// Appends the platform TUN-permission guidance when `err` matches a
/// permission-denied failure. Also applied by the runtime's readiness
/// windows: their embedded log tail is exactly where a FATAL "Access is
/// denied" TUN line surfaces when a death slips past `wait_until_ready`.
fn map_tun_permission_hint(err: &str) -> String {
    let lower = err.to_ascii_lowercase();
    if lower.contains("operation not permitted")
        || lower.contains("configure tun")
        || lower.contains("permission denied")
        || lower.contains("access is denied")
        // Chinese Windows error text / wintun HRESULT, e.g. from Xray's tun
        // adapter creation ("拒绝访问。 (Code 0x00000005)").
        || err.contains("拒绝访问")
        || err.contains("0x00000005")
    {
        let platform_hint = if cfg!(target_os = "windows") {
            "TUN 模式需要管理员权限以创建虚拟网卡。开启 TUN 时应用会弹出 UAC 授权框并以管理员身份运行内核。\n\
             请在 UAC 弹窗中点「是」；若点了「否」，请关闭 TUN 开关后重试，或以管理员身份运行本程序。"
        } else {
            "TUN 需要更高权限才能创建虚拟网卡 (utun)。\n\
             macOS：首次开启 TUN 会为 sing-box 设置 setuid（一次 Touch ID / 密码），之后启停不再弹密码。\n\
             若刚更新过内核，可能需重新授权一次。"
        };
        format!("{err}\n\n{platform_hint}")
    } else {
        err.to_string()
    }
}

/// sing-tun logs this warning when the Windows Wintun adapter takes longer
/// than its normal startup window. The runtime uses it as evidence that the
/// core is still booting and should not be killed at the short base deadline.
pub(crate) const SLOW_TUN_WARN_NEEDLE: &str = "take too much time to finish";

/// Add actionable guidance when a readiness failure contains the slow-Wintun
/// warning from the core log. Keep the original diagnostic intact and make
/// the mapping idempotent so repeated status/error handling does not append
/// the same text multiple times.
pub(crate) fn map_slow_tun_start_hint(err: &str) -> String {
    const MARKER: &str = "TUN 虚拟网卡在本机创建异常缓慢";
    if !err.contains(SLOW_TUN_WARN_NEEDLE) || err.contains(MARKER) {
        return err.to_string();
    }
    format!(
        "{err}\n\n{}",
        "TUN 虚拟网卡在本机创建异常缓慢，内核一直在等待网卡就绪。\n\
         常见原因：其他 VPN/代理客户端占用 wintun 虚拟网卡、杀毒软件拦截、Windows 网络栈卡顿。\n\
         处理：退出其他正在运行的 VPN/代理软件后重试；仍失败请重启电脑后再开启 TUN。"
    )
}

fn port_has_listener(port: u16) -> bool {
    !listener_pids_on_port(port).is_empty()
}

/// Snapshot of every socket on `port` (any TCP state, any owner) for diagnostics
/// when `force_free_port` gives up. Unlike `listener_pids_on_port`, this is not
/// filtered to LISTEN, so it also surfaces TIME_WAIT/CLOSE_WAIT stragglers and
/// the owning user, to tell "not really free" apart from "kernel still cooling
/// the port down" without asking the user to re-run `lsof` by hand.
fn port_socket_snapshot(port: u16) -> String {
    #[cfg(unix)]
    {
        let out = Command::new("lsof")
            .args(["-nP", &format!("-iTCP:{port}")])
            .output();
        match out {
            Ok(out) if !out.stdout.is_empty() => {
                let text = String::from_utf8_lossy(&out.stdout);
                let lines: Vec<&str> = text.lines().collect();
                if lines.len() <= 1 {
                    "无 lsof 记录".into()
                } else {
                    lines.join(" | ")
                }
            }
            Ok(_) => "无 lsof 记录".into(),
            Err(e) => format!("lsof 不可用: {e}"),
        }
    }
    #[cfg(not(unix))]
    {
        let mut cmd = Command::new("netstat");
        cmd.args(["-ano"]);
        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);
        let needle = format!(":{port}");
        match cmd.output() {
            Ok(out) => {
                let text = String::from_utf8_lossy(&out.stdout);
                let matches: Vec<&str> = text.lines().filter(|l| l.contains(&needle)).collect();
                if matches.is_empty() {
                    "无 netstat 记录".into()
                } else {
                    matches.join(" | ")
                }
            }
            Err(e) => format!("netstat 不可用: {e}"),
        }
    }
}

fn listener_pids_on_port(port: u16) -> Vec<u32> {
    #[cfg(unix)]
    {
        let out = Command::new("lsof")
            .args(["-nP", &format!("-iTCP:{port}"), "-sTCP:LISTEN", "-t"])
            .output();
        let Ok(out) = out else {
            return Vec::new();
        };
        let text = String::from_utf8_lossy(&out.stdout);
        let mut pids: Vec<u32> = text.lines().filter_map(|l| l.trim().parse().ok()).collect();
        pids.sort_unstable();
        pids.dedup();
        let self_pid = std::process::id();
        pids.retain(|p| *p != self_pid);
        pids
    }
    #[cfg(not(unix))]
    {
        let _ = port;
        Vec::new()
    }
}

/// Kill PIDs listening on `port` (TCP LISTEN). Returns a short summary string.
fn kill_listeners_on_port(port: u16) -> String {
    #[cfg(unix)]
    {
        let pids = listener_pids_on_port(port);
        if pids.is_empty() {
            return "未找到监听进程".into();
        }
        let mut killed = Vec::new();
        for pid in pids {
            // setuid core keeps ruid=user so TERM/KILL from the app works.
            let _ = Command::new("kill")
                .args(["-TERM", &pid.to_string()])
                .status();
            std::thread::sleep(Duration::from_millis(80));
            let still = Command::new("kill")
                .args(["-0", &pid.to_string()])
                .status()
                .map(|s| s.success())
                .unwrap_or(false);
            if still {
                let _ = Command::new("kill")
                    .args(["-KILL", &pid.to_string()])
                    .status();
            }
            killed.push(pid.to_string());
        }
        format!("已结束 PID {}", killed.join(","))
    }
    #[cfg(not(unix))]
    {
        // netstat -ano lists every TCP row with the owning PID in the last column.
        // We find rows whose local address ends with ":<port>" in LISTENING state,
        // then taskkill each owning PID.
        let mut cmd = Command::new("netstat");
        cmd.args(["-ano"]);
        #[cfg(target_os = "windows")]
        cmd.creation_flags(CREATE_NO_WINDOW);
        let out = match cmd.output() {
            Ok(o) => o,
            Err(e) => return format!("netstat 不可用: {e}"),
        };
        let text = String::from_utf8_lossy(&out.stdout);
        let needle = format!(":{port}");
        let mut pids: Vec<u32> = Vec::new();
        for line in text.lines() {
            let trimmed = line.trim();
            // Row shape: "  TCP    127.0.0.1:2080     0.0.0.0:0    LISTENING    10528"
            if !trimmed.to_ascii_uppercase().contains("LISTENING") {
                continue;
            }
            if !trimmed.contains(&needle) {
                continue;
            }
            // PID is the last whitespace-delimited token.
            if let Some(pid) = trimmed
                .split_whitespace()
                .last()
                .and_then(|s| s.parse().ok())
            {
                pids.push(pid);
            }
        }
        pids.sort_unstable();
        pids.dedup();
        // Don't kill ourselves
        let self_pid = std::process::id();
        pids.retain(|p| *p != self_pid);
        if pids.is_empty() {
            return "未找到监听进程".into();
        }
        let mut killed = Vec::new();
        for pid in pids {
            // taskkill /F /T: force-kill the process tree (sing-box may have children).
            let mut k = Command::new("taskkill");
            k.args(["/F", "/T", "/PID", &pid.to_string()]);
            #[cfg(target_os = "windows")]
            k.creation_flags(CREATE_NO_WINDOW);
            match k.status() {
                Ok(s) if s.success() => killed.push(pid.to_string()),
                _ => killed.push(format!("{pid}?(失败)")),
            }
        }
        format!("已结束 PID {}", killed.join(","))
    }
}

fn core_log_tail_at(
    dir: &Path,
    kind: CoreKind,
    hour: u64,
    limit: usize,
) -> Option<(PathBuf, Vec<String>)> {
    const TAIL_BYTES: u64 = 256 * 1024;
    let prefix = kind.log_prefix();
    let active = crate::log_retention::hourly_path_for(dir, prefix, hour);
    let active_exists = fs::symlink_metadata(&active)
        .ok()
        .is_some_and(|metadata| metadata.is_file());
    let mut remaining_bytes = TAIL_BYTES;
    let mut lines = Vec::new();
    let mut newest = None;
    if active_exists {
        lines = read_file_tail_lines(&active, limit, &mut remaining_bytes);
        lines.reverse();
        if !lines.is_empty() {
            newest = Some(active.clone());
        }
    }

    if remaining_bytes > 0 && lines.len() < limit {
        for path in previous_core_logs(dir, prefix, hour).unwrap_or_default() {
            let older = read_file_tail_lines(&path, limit - lines.len(), &mut remaining_bytes);
            if !older.is_empty() {
                newest.get_or_insert(path);
                lines.extend(older.into_iter().rev());
            }
            if remaining_bytes == 0 || lines.len() == limit {
                break;
            }
        }
    }
    lines.reverse();
    newest
        .or_else(|| active_exists.then_some(active))
        .map(|path| (path, lines))
}

fn core_log_clear_marker(dir: &Path, prefix: &str) -> PathBuf {
    dir.join(format!("{prefix}.cleared"))
}

fn previous_core_logs(dir: &Path, prefix: &str, hour: u64) -> Option<Vec<PathBuf>> {
    let first_retained_hour = hour.saturating_sub(crate::log_retention::RETENTION_HOURS - 1);
    let first_visible_hour = match File::open(core_log_clear_marker(dir, prefix)) {
        Ok(file) => {
            let mut cutoff = String::new();
            file.take(21).read_to_string(&mut cutoff).ok()?;
            cutoff.parse::<u64>().ok()?.max(first_retained_hour)
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => first_retained_hour,
        Err(_) => return None,
    };

    let mut files: Vec<_> = fs::read_dir(dir)
        .ok()?
        .filter_map(|entry| {
            let entry = entry.ok()?;
            let name = entry.file_name();
            let file_hour = crate::log_retention::hourly_log_number(name.to_str()?, prefix)?;
            if !(first_visible_hour..hour).contains(&file_hour)
                || !entry.file_type().ok()?.is_file()
            {
                return None;
            }
            // Windows may cache the size returned by directory enumeration
            // while the core's append handle is still open. Read the size
            // from the file handle when tailing so new output is visible.
            Some((file_hour, entry.path()))
        })
        .collect();
    files.sort_unstable_by_key(|(file_hour, _)| std::cmp::Reverse(*file_hour));
    Some(files.into_iter().map(|(_, path)| path).collect())
}

fn clear_core_log_at(dir: &Path, kind: CoreKind, hour: u64) -> AppResult<()> {
    let prefix = kind.log_prefix();
    let active = crate::log_retention::hourly_path_for(dir, prefix, hour);
    let result = (|| {
        match fs::metadata(dir) {
            Ok(_) => (),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error),
        }
        let file = match fs::symlink_metadata(&active) {
            Ok(metadata) if metadata.is_file() => {
                Some(OpenOptions::new().write(true).open(&active)?)
            }
            Ok(_) => {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "expected a regular log file",
                ))
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
            Err(error) => return Err(error),
        };
        // Commit the cutoff first so a truncated file cannot expose older rows.
        // The cleared hour stays eligible once the append writer adds new rows.
        super::update::write_atomically(&core_log_clear_marker(dir, prefix), |marker| {
            write!(marker, "{hour}")
        })?;
        if let Some(file) = file {
            file.set_len(0)?;
        }
        Ok(())
    })();
    result.map_err(|e: std::io::Error| {
        AppError::Core(format!("clear core log {}: {e}", active.display()))
    })
}

#[cfg(test)]
mod log_history_tests {
    use super::*;
    use crate::log_retention::{current_hour, hourly_path_for};

    struct LogFixture(PathBuf);

    impl LogFixture {
        fn new(label: &str) -> Self {
            let root = std::env::temp_dir().join(format!(
                "satelite-core-log-{label}-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            fs::create_dir(&root).unwrap();
            fs::create_dir(root.join("logs")).unwrap();
            Self(root)
        }

        fn logs(&self) -> PathBuf {
            self.0.join("logs")
        }

        fn log(&self, prefix: &str, hour: u64, text: &str) -> PathBuf {
            let path = hourly_path_for(&self.logs(), prefix, hour);
            fs::write(&path, text).unwrap();
            path
        }
    }

    impl Drop for LogFixture {
        fn drop(&mut self) {
            if let Ok(entries) = fs::read_dir(self.logs()) {
                for entry in entries.flatten() {
                    let _ = fs::remove_file(entry.path());
                }
            }
            let _ = fs::remove_dir(self.logs());
            let _ = fs::remove_dir(&self.0);
        }
    }

    #[test]
    fn fresh_runtime_reads_retained_main_and_sidecar_logs() {
        let fixture = LogFixture::new("fresh");
        let hour = current_hour() - 2;
        let singbox = fixture.log("sing-box", hour, "main\n");
        let xray = fixture.log("xray", hour, "first\nlast\n");
        let mihomo = fixture.log("mihomo", hour, "companion\n");
        fixture.log("app", hour + 1, "application\n");
        let runtime = crate::runtime::Runtime::new();

        assert_eq!(
            runtime.core_log_tail_for(&fixture.0, None, 1),
            Some((singbox, vec!["main".into()]))
        );
        assert_eq!(
            runtime.core_log_tail_for(&fixture.0, Some(CoreKind::Xray), 1),
            Some((xray, vec!["last".into()]))
        );
        assert_eq!(
            runtime.core_log_tail_for(&fixture.0, Some(CoreKind::Mihomo), 1),
            Some((mihomo, vec!["companion".into()]))
        );

        runtime
            .core_log_clear_for(&fixture.0, CoreKind::Xray)
            .unwrap();
        let fresh = crate::runtime::Runtime::new();
        assert!(fresh
            .core_log_tail_for(&fixture.0, Some(CoreKind::Xray), 1)
            .is_none());
        assert!(fresh
            .core_log_tail_for(&fixture.0, Some(CoreKind::Mihomo), 1)
            .is_some());
    }

    #[test]
    fn empty_current_hour_uses_latest_nonempty_log_for_that_kind() {
        let fixture = LogFixture::new("fallback");
        let logs = fixture.logs();
        let kind = CoreKind::Xray;
        let hour = 100;
        fixture.log("xray", hour - 3, "earlier\n");
        let history = fixture.log("xray", hour - 2, "previous\nnewest\n");
        fixture.log("xray", hour - 1, "");
        fixture.log("app", hour - 1, "application\n");
        fixture.log("mihomo", hour - 1, "different kind\n");
        let active = fixture.log("xray", hour, "");

        assert_eq!(
            core_log_tail_at(&logs, kind, hour, 1),
            Some((history, vec!["newest".into()]))
        );
        fs::write(&active, "live\n").unwrap();
        assert_eq!(
            core_log_tail_at(&logs, kind, hour, 3),
            Some((
                active.clone(),
                vec!["previous".into(), "newest".into(), "live".into()]
            ))
        );
        assert_eq!(
            core_log_tail_at(&logs, kind, hour, 1),
            Some((active, vec!["live".into()]))
        );
    }

    #[test]
    fn core_history_excludes_expired_hourly_files_without_removing_them() {
        let fixture = LogFixture::new("retention");
        let logs = fixture.logs();
        let kind = CoreKind::Xray;
        let retention_hours = crate::log_retention::RETENTION_DAYS * 24;
        let hour = retention_hours + 100;
        let expired = fixture.log("xray", hour - retention_hours, "expired\n");

        assert!(core_log_tail_at(&logs, kind, hour, 1).is_none());
        assert_eq!(fs::read_to_string(expired).unwrap(), "expired\n");

        let retained = fixture.log("xray", hour - retention_hours + 1, "retained\n");
        assert_eq!(
            core_log_tail_at(&logs, kind, hour, 1),
            Some((retained, vec!["retained".into()]))
        );
    }

    #[test]
    fn clear_keeps_rotated_files_hidden_and_allows_new_output() {
        let fixture = LogFixture::new("clear");
        let logs = fixture.logs();
        let kind = CoreKind::Xray;
        let hour = 100;
        let history = fixture.log("xray", hour - 1, "archived\n");
        let active = fixture.log("xray", hour, "before clear\n");
        let mut writer = OpenOptions::new().append(true).open(&active).unwrap();

        clear_core_log_at(&logs, kind, hour).unwrap();
        assert_eq!(fs::read_to_string(history).unwrap(), "archived\n");
        assert_eq!(
            core_log_tail_at(&logs, kind, hour, 10),
            Some((active.clone(), Vec::new()))
        );
        fixture.log("xray", hour + 1, "");
        assert!(core_log_tail_at(&logs, kind, hour + 1, 10)
            .unwrap()
            .1
            .is_empty());

        writer.write_all(b"after clear\n").unwrap();
        assert_eq!(
            core_log_tail_at(&logs, kind, hour + 1, 10),
            Some((active, vec!["after clear".into()]))
        );
    }
}

/// Last `limit` lines of a log file, read efficiently from the end (a 256 KB
/// window covers ~2000 typical core log lines). The first line is dropped
/// when the window sliced mid-line; invalid UTF-8 bytes become U+FFFD.
fn read_file_tail_lines(path: &Path, limit: usize, remaining_bytes: &mut u64) -> Vec<String> {
    let Ok(mut f) = File::open(path) else {
        return Vec::new();
    };
    let Ok(len) = f.metadata().map(|m| m.len()) else {
        return Vec::new();
    };
    let window = len.min(*remaining_bytes);
    if std::io::Seek::seek(&mut f, std::io::SeekFrom::Start(len - window)).is_err() {
        return Vec::new();
    }
    let mut bytes = Vec::with_capacity(window as usize);
    let result = f.take(window).read_to_end(&mut bytes);
    *remaining_bytes -= bytes.len() as u64;
    if result.is_err() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&bytes);
    let mut lines: Vec<String> = text.lines().map(str::to_string).collect();
    if window < len && !lines.is_empty() {
        lines.remove(0); // possibly sliced mid-line
    }
    if lines.len() > limit {
        lines.drain(..lines.len() - limit);
    }
    lines
}

fn read_log_tail(path: &Path, max_bytes: u64) -> Option<String> {
    let mut f = File::open(path).ok()?;
    let len = f.metadata().ok()?.len();
    let start = len.saturating_sub(max_bytes);
    f.seek(SeekFrom::Start(start)).ok()?;
    let mut buf = String::new();
    f.read_to_string(&mut buf).ok()?;
    // prefer last FATAL/ERROR line
    let useful: Vec<&str> = buf
        .lines()
        .filter(|l| {
            let u = l.to_ascii_uppercase();
            u.contains("FATAL") || u.contains("ERROR") || u.contains("FAILED")
        })
        .collect();
    if let Some(last) = useful.last() {
        return Some((*last).to_string());
    }
    Some(buf.trim().to_string())
}

/// A root-owned TUN session can leave the current hourly log non-writable.
/// Logs are disposable diagnostic data, so recreate exactly that file and
/// preserve the rest of the log directory.
fn open_hourly_log(path: &Path) -> std::io::Result<File> {
    let try_open = || OpenOptions::new().create(true).append(true).open(path);
    match try_open() {
        Ok(file) => Ok(file),
        Err(error) if error.kind() == std::io::ErrorKind::PermissionDenied => {
            crate::app_log::warn(
                "core",
                format!("recreating stale non-writable core log: {}", path.display()),
            );
            fs::remove_file(path)?;
            try_open()
        }
        Err(error) => Err(error),
    }
}

struct RotatingCoreWriter {
    log_dir: PathBuf,
    log_prefix: &'static str,
    file_hour: Option<u64>,
    file: Option<File>,
    file_bytes: u64,
    bytes_since_cleanup: u64,
}

impl RotatingCoreWriter {
    fn new(log_dir: PathBuf, log_prefix: &'static str) -> Self {
        Self {
            log_dir,
            log_prefix,
            file_hour: None,
            file: None,
            file_bytes: 0,
            bytes_since_cleanup: 0,
        }
    }

    fn write(&mut self, bytes: &[u8]) {
        let hour = crate::log_retention::current_hour();
        if self.file_hour != Some(hour) || self.file.is_none() {
            let path = crate::log_retention::hourly_path_for(&self.log_dir, self.log_prefix, hour);
            match open_hourly_log(&path) {
                Ok(opened) => {
                    self.file_bytes = opened.metadata().map(|m| m.len()).unwrap_or(0);
                    self.bytes_since_cleanup = 0;
                    self.file = Some(opened);
                    self.file_hour = Some(hour);
                    let _ = crate::log_retention::cleanup_current_hour(&self.log_dir);
                }
                Err(error) => {
                    crate::app_log::error("core_log", format!("open {}: {error}", path.display()));
                    self.file = None;
                    self.file_hour = None;
                    self.file_bytes = 0;
                    return;
                }
            }
        }
        if self.file_bytes >= crate::log_retention::CORE_ACTIVE_MAX_BYTES {
            // A manual clear can truncate the file while the append handle remains open.
            let Some(bytes) = self
                .file
                .as_ref()
                .and_then(|file| file.metadata().ok())
                .map(|meta| meta.len())
            else {
                return;
            };
            self.file_bytes = bytes;
            if self.file_bytes >= crate::log_retention::CORE_ACTIVE_MAX_BYTES {
                return;
            }
        }
        let allowed = crate::log_retention::CORE_ACTIVE_MAX_BYTES - self.file_bytes;
        let write_count = bytes.len().min(allowed as usize);
        let Some(active) = self.file.as_mut() else {
            return;
        };
        if let Err(error) = active
            .write_all(&bytes[..write_count])
            .and_then(|_| active.flush())
        {
            crate::app_log::error("core_log", format!("write: {error}"));
            self.file = None;
            self.file_hour = None;
            self.file_bytes = 0;
            return;
        }
        self.file_bytes = self.file_bytes.saturating_add(write_count as u64);
        self.bytes_since_cleanup = self.bytes_since_cleanup.saturating_add(write_count as u64);
        if self.bytes_since_cleanup >= crate::log_retention::CLEANUP_WRITE_BYTES {
            let _ = crate::log_retention::cleanup_current_hour(&self.log_dir);
            self.bytes_since_cleanup = 0;
        }
    }
}

/// Copy one core output stream into the active hourly file. Reading in chunks
/// avoids blocking sing-box on a full pipe; each chunk is flushed so a crash
/// still leaves a useful final log tail.
fn spawn_rotating_log_copy<R>(
    mut reader: R,
    writer: std::sync::Arc<std::sync::Mutex<RotatingCoreWriter>>,
) where
    R: Read + Send + 'static,
{
    std::thread::spawn(move || {
        let mut buffer = [0u8; 16 * 1024];
        loop {
            let count = match reader.read(&mut buffer) {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) => {
                    crate::app_log::warn("core_log", format!("read core output: {error}"));
                    break;
                }
            };
            writer
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .write(&buffer[..count]);
        }
    });
}

fn strip_ansi(s: &str) -> String {
    // remove simple ANSI color sequences
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\u{1b}' {
            if chars.peek() == Some(&'[') {
                chars.next();
                for x in chars.by_ref() {
                    if x.is_ascii_alphabetic() {
                        break;
                    }
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

#[cfg(test)]
mod cwd_tests {
    //! Regression coverage for the sing-box child process cwd (bug: GUI apps
    //! launched from Finder/Dock inherit cwd "/", which is read-only and
    //! makes `cache_file` init FATAL as soon as fakeip persistence is on).

    /// The real fix is `Command::current_dir(config.parent())` in
    /// `start_with_ports`/`try_run_elevated_log_helper`. We can't spawn the
    /// real sing-box binary here, but we can prove the child process actually
    /// inherits the directory we set — i.e. that `current_dir` on
    /// `std::process::Command` does what the fix relies on, using the same
    /// "config file lives in a directory, anchor cwd to its parent" shape.
    #[test]
    fn child_process_cwd_follows_config_parent_dir() {
        let tmp = std::env::temp_dir().join(format!(
            "satelite-cwd-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let config = tmp.join("active.json");
        std::fs::write(&config, "{}").unwrap();

        // Use the native shell on Windows. Git's MSYS `pwd` rewrites
        // C:\Users\...\Temp to /tmp/..., so comparing that output to a native
        // canonical PathBuf produces a false failure even when current_dir is
        // correct.
        #[cfg(windows)]
        let mut cmd = {
            let mut command = std::process::Command::new("cmd");
            command.args(["/D", "/C", "cd"]);
            command
        };
        #[cfg(not(windows))]
        let mut cmd = std::process::Command::new("pwd");
        if let Some(dir) = config.parent() {
            cmd.current_dir(dir);
        }
        let out = cmd.output().expect("spawn pwd");
        let printed = String::from_utf8_lossy(&out.stdout).trim().to_string();

        // Canonicalize both sides: macOS temp dirs are often symlinks
        // (/tmp -> /private/tmp) and `pwd` prints the resolved path.
        let expected = tmp.canonicalize().unwrap_or(tmp.clone());
        let actual = std::path::PathBuf::from(&printed)
            .canonicalize()
            .unwrap_or_else(|_| std::path::PathBuf::from(&printed));
        assert_eq!(actual, expected, "child cwd did not follow config parent");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// In practice `config` is always the absolute `active_config_path()`
    /// (see `config::active_config_path`), so `.parent()` is always `Some`
    /// with a real directory. This just documents that the fix's
    /// `if let Some(dir) = config.parent()` guard never panics building the
    /// command, even for a degenerate path — it stays a no-op instead.
    #[test]
    fn missing_parent_does_not_panic_building_the_command() {
        let config = std::path::PathBuf::from("active.json");
        let mut cmd = std::process::Command::new("true");
        if let Some(dir) = config.parent() {
            cmd.current_dir(dir);
        }
        // Building/inspecting the command must not panic regardless of what
        // `parent()` returned for this degenerate path.
        let _ = format!("{cmd:?}");
    }
}

#[cfg(test)]
mod stale_cache_db_tests {
    //! `is_stale_cache_db_error` must fire on the exact FATAL sing-box emits
    //! when `cache.db` is owned by a different euid (stale setuid-root
    //! leftover) — the case that needs delete-and-retry, not the TUN-setuid
    //! hint. It must NOT fire on a generic TUN "permission denied" (adapter
    //! creation denied), which needs the setuid prompt instead: routing that
    //! case here would retry a delete that can't fix a missing privilege
    //! and never show the user the hint that actually gets them unstuck.
    use super::is_stale_cache_db_error;

    #[test]
    fn matches_the_real_cache_file_fatal() {
        let err =
            "FATAL[0001] start service: initialize cache-file: open cache.db: permission denied";
        assert!(is_stale_cache_db_error(err));
    }

    #[test]
    fn does_not_match_generic_tun_permission_denied() {
        let err = "operation not permitted: configure tun";
        assert!(!is_stale_cache_db_error(err));
    }

    #[test]
    fn does_not_match_permission_denied_without_cache_db() {
        // Some other file under the config dir could also hit EACCES; only
        // cache.db has the known stale-euid failure mode and a safe fix
        // (delete — it's rebuildable cache, not user data).
        let err = "open active.json: permission denied";
        assert!(!is_stale_cache_db_error(err));
    }
}

#[cfg(test)]
mod core_startup_hint_tests {
    //! `map_core_startup_hint` routes each known failure class to its one
    //! actionable hint: the locked-cache.db timeout (orphaned elevated core
    //! from a crashed session) gets the cache hint, TUN permission failures
    //! the UAC/setuid hint, and unknown errors pass through untouched.
    use super::map_core_startup_hint;

    #[test]
    fn cache_file_timeout_gets_the_orphan_hint() {
        // The exact FATAL from the field incident: an orphaned elevated
        // sing-box (helper survived the crashed session; the app cannot
        // terminate a higher-integrity process) holds cache.db's file lock.
        let err = "FATAL[0010] start service: initialize cache-file: timeout";
        let mapped = map_core_startup_hint(err);
        assert!(mapped.contains("cache.db 被其他进程占用"));
        assert!(mapped.contains("管理员身份"));
        assert!(mapped.starts_with(err), "original FATAL text is preserved");
    }

    #[test]
    fn cache_file_word_without_timeout_is_not_the_lock_case() {
        // `is_stale_cache_db_error` owns the permission-denied variant; the
        // hint here must not fire on unrelated cache-file wording.
        let err = "FATAL start service: initialize cache-file: bad path";
        assert_eq!(map_core_startup_hint(err), err);
    }

    #[test]
    fn tun_permission_failures_still_get_the_tun_hint() {
        let err = "FATAL start inbound/tun[tun-in]: configure tun interface: Access is denied.";
        let mapped = map_core_startup_hint(err);
        assert!(mapped.contains("TUN"));
        assert!(!mapped.contains("cache.db 被其他进程占用"));
    }

    #[test]
    fn unknown_errors_pass_through_untouched() {
        let err = "FATAL something entirely unknown happened";
        assert_eq!(map_core_startup_hint(err), err);
    }
}

#[cfg(test)]
mod is_windows_elevated_tests {
    //! `is_windows_elevated()` backs the dashboard's ROOT badge on Windows.
    //! It must reflect BOTH "the tracked run mode is the elevated one" AND
    //! "the process is actually still running" — a stale `ElevatedPid` from
    //! a session that already exited should not light the badge (the
    //! sidecar `Sidecar` mode, or the default `None`, must not either).
    use super::{CoreManager, CoreState, RunMode};

    #[test]
    fn false_by_default() {
        let mgr = CoreManager::default();
        assert!(!mgr.is_windows_elevated());
    }

    #[test]
    fn false_when_elevated_pid_mode_but_not_running() {
        let mut mgr = CoreManager::default();
        mgr.run_mode = RunMode::ElevatedPid;
        mgr.elevated_pid = Some(4242);
        mgr.state = CoreState::Stopped;
        assert!(!mgr.is_windows_elevated());
    }

    #[test]
    fn false_when_running_as_plain_sidecar() {
        let mut mgr = CoreManager::default();
        mgr.run_mode = RunMode::Sidecar;
        mgr.state = CoreState::Running;
        assert!(!mgr.is_windows_elevated());
    }

    #[test]
    fn true_when_elevated_pid_mode_and_running() {
        let mut mgr = CoreManager::default();
        mgr.run_mode = RunMode::ElevatedPid;
        mgr.elevated_pid = Some(4242);
        mgr.state = CoreState::Running;
        assert!(mgr.is_windows_elevated());
    }
}
