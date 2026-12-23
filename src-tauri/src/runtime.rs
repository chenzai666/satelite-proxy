//! Orchestrates core + system proxy.

use crate::api::{
    ClashApi, ConnectionInfo, RequestRecord, TrafficTotals, UnifiedDelay, UnifiedLane, XrayMetrics,
};
use crate::config::{
    apply_udp_node_compatibility, build_mihomo_config, build_mihomo_sidecar_config,
    build_singbox_config_with_chain_context, build_xray_config, build_xray_sidecar_config,
    generate_api_secret, inspect_singbox_config, outbound_tag, service_diag_port,
    subscription_proxy_port, write_active_config, write_active_yaml_config, write_custom_config,
    write_mihomo_sidecar_config, write_xray_sidecar_config, BuildOptions, ProbeLane, SidecarPlan,
    DIAG_INBOUND_PORT, PROBE_FALLBACK_PORT,
};
use crate::config::{inspect_mihomo_config, inspect_xray_config};
use crate::core::manager::{CoreManager, CoreState};
use crate::core::read_process_rss_bytes;
use crate::core::resolve_core_bin;
use crate::core::CoreKind;
use crate::domain::{
    ChainHop, CustomConfigKind, Protocol, ProxyNode, RuntimeSource, SubscriptionSource,
};
use crate::error::{AppError, AppResult};
use crate::proxy::{create_system_proxy, SystemProxy, SystemProxySnapshot};
use crate::storage::AppStore;
use crate::traffic_stats::{ClassifiedTotals, TrafficAccounting, TrafficBreakdown};
use serde::Serialize;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize)]
pub struct ProxyStatus {
    pub running: bool,
    pub core_state: CoreState,
    pub system_proxy: bool,
    /// Whether TUN is enabled in settings (applied on next start / restart).
    pub tun_enabled: bool,
    /// Persisted desired capture mode: off | system | tun.
    pub capture_mode: String,
    /// rule | global | direct
    pub outbound_mode: String,
    pub mixed_port: u16,
    pub api_port: u16,
    pub current_node_id: Option<String>,
    pub error: Option<String>,
    pub core_path: Option<String>,
    pub config_path: Option<String>,
    /// bytes/s uplink (approx)
    pub upload_speed: u64,
    /// bytes/s downlink (approx)
    pub download_speed: u64,
    pub upload_total: u64,
    pub download_total: u64,
    /// Per-session proxy/direct split; unknown or missed connection bytes stay separate.
    pub traffic_breakdown: TrafficBreakdown,
    pub connections: u32,
    /// Smart auto node switch enabled (derived from auto_select == smart).
    #[serde(default)]
    pub smart_switch: bool,
    /// off | smart | kernel
    #[serde(default)]
    pub auto_select: String,
    /// Unix seconds when the core last entered running state (for uptime UI).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub core_started_at: Option<i64>,
    /// `generated` or `singbox`.
    #[serde(default)]
    pub runtime_source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_profile_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_profile_name: Option<String>,
    #[serde(default)]
    pub custom_has_clash_api: bool,
    #[serde(default)]
    pub custom_has_tun: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub custom_inbound_port: Option<u16>,
    /// Resident memory (bytes) of the core process, when known.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub core_memory_bytes: Option<u64>,
    /// Which core is active: `singbox` (default) | `xray`.
    #[serde(default)]
    pub core_type: String,
    /// True when the running core has elevated privileges (macOS:
    /// setuid-root; Windows: UAC). Surfaced so the UI can flag it — an
    /// elevated core outlives a normal user-privilege boundary, so it's
    /// worth calling out rather than leaving silent.
    #[serde(default)]
    pub core_elevated: bool,
    /// Companion sidecar process is running (sing-box main mode,
    /// `settings.multi_core_*` delegation). Never true under other cores.
    #[serde(default)]
    pub sidecar_running: bool,
    /// Which sidecar cores are currently alive (e.g. `["xray"]`,
    /// `["xray","mihomo"]`); empty when no sidecar runs. Frontend uses this
    /// for per-core log-tab dots and status pills.
    #[serde(default)]
    pub sidecar_kinds: Vec<String>,
}

impl ProxyStatus {
    pub(crate) fn clear_traffic_rates(&mut self) {
        self.upload_speed = 0;
        self.download_speed = 0;
        for bucket in [
            &mut self.traffic_breakdown.proxy,
            &mut self.traffic_breakdown.direct,
            &mut self.traffic_breakdown.unclassified,
        ] {
            bucket.upload_speed = 0;
            bucket.download_speed = 0;
        }
    }

    pub(crate) fn clear_traffic_session(&mut self) {
        self.clear_traffic_rates();
        self.upload_total = 0;
        self.download_total = 0;
        self.connections = 0;
        self.traffic_breakdown = TrafficBreakdown::default();
    }
}

/// Cap history to limit RAM (UI only needs recent activity).
const MAX_REQUEST_HISTORY: usize = 3_000;
const MAX_LIVE_REMOVAL_HISTORY: usize = 10_000;
/// Cap the live-connection batch served to the UI. Under TUN the core's
/// live set is every active connection on the machine (easily thousands ≈
/// several MB of JSON per poll); `live_connection_batch` serves only the
/// newest window, aligned with the frontend's MAX_LIVE_ROWS (1000) — its
/// trim runs after the WebView has already parsed whatever we sent, so the
/// bound must live here, at the payload source.
const MAX_LIVE_BATCH_ROWS: usize = 1000;
/// Base startup wait for elevated TUN sessions. It must exceed sing-tun's
/// own slow-interface warning threshold so the warning can be observed.
const STARTUP_WAIT_TUN_BASE: Duration = Duration::from_secs(12);
/// Do not keep a wedged Wintun adapter alive indefinitely. Once this evidence
/// window expires, return a useful startup error instead of hanging the UI.
const TUN_STARTUP_STALL_CAP: Duration = Duration::from_secs(45);

/// Passive connection-journal stats for one outbound tag (smart switch Level 0).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PassiveNodeStats {
    /// Closed connections in the lookback window on this node.
    pub total: u32,
    /// Short-lived low-byte closes (proxy path often died early).
    pub suspicious: u32,
    /// Distinct destinations among all samples.
    pub dests: u32,
    /// Distinct destinations among suspicious samples.
    pub sus_dests: u32,
    /// Trailing consecutive suspicious closes (most recent first).
    pub consecutive_recent_sus: u32,
}

/// One kernel-log dial failure attributed to an outbound tag (Mihomo mode).
/// Mihomo creates its connection tracker only after a dial succeeds, so a
/// failed dial never reaches the normal connection journal.
#[derive(Debug, Clone)]
pub struct DialFailureEvent {
    pub at_ms: i64,
    pub tag: String,
    pub dest: String,
}

impl PassiveNodeStats {
    pub fn fail_rate(&self) -> f64 {
        if self.total == 0 {
            0.0
        } else {
            self.suspicious as f64 / self.total as f64
        }
    }

    /// Soft degrade: enough samples, high fail rate, ≥2 bad destinations.
    pub fn soft_degraded(&self, min_samples: u32, fail_rate: f64) -> bool {
        self.total >= min_samples && self.fail_rate() >= fail_rate && self.sus_dests >= 2
    }

    /// Stronger passive signal: consecutive bad closes (multi-dest or long streak).
    pub fn hard_degraded(&self) -> bool {
        (self.consecutive_recent_sus >= 3 && self.sus_dests >= 2)
            || self.consecutive_recent_sus >= 5
    }
}

/// One companion sidecar process (multi-core delegation under the sing-box
/// main core): Xray and/or mihomo, each in its own `CoreManager`. The
/// manager struct has no static state, so multiple sidecars coexist
/// cleanly — each owns a child process, a config file and its loopback
/// ports.
struct SidecarProc {
    kind: CoreKind,
    manager: CoreManager,
    /// Loopback ports this sidecar currently owns (per-node inbounds).
    ports: Vec<u16>,
}

impl SidecarProc {
    fn new(kind: CoreKind) -> Self {
        Self {
            kind,
            manager: CoreManager::default(),
            ports: Vec::new(),
        }
    }
}
pub struct Runtime {
    pub core: CoreManager,
    /// Companion sidecar processes (sing-box main mode + delegation
    /// settings), one per delegated core kind in plan order.
    sidecars: Vec<SidecarProc>,
    pub system_proxy_on: bool,
    pub proxy_snapshot: Option<SystemProxySnapshot>,
    pub api: Option<ClashApi>,
    /// Xray metrics client (no Clash API exists under Xray).
    pub xray_metrics: Option<XrayMetrics>,
    pub last_config_path: Option<PathBuf>,
    pub last_binary_path: Option<PathBuf>,
    system_proxy: Box<dyn SystemProxy>,
    traffic_prev: Option<(Instant, TrafficTotals)>,
    traffic_speed: (u64, u64),
    traffic_accounting: TrafficAccounting,
    /// Only app-generated configurations have a trusted outbound tag contract.
    traffic_generated: bool,
    /// Live connections (last poll)
    live_connections: Vec<ConnectionInfo>,
    /// History keys for `live_connections`, in the same order. Keeping them
    /// avoids rebuilding every key repeatedly for large TUN snapshots.
    live_connection_keys: Vec<String>,
    live_revision: u64,
    /// Bumped only when the live id SET changes (adds/removes), not on plain
    /// traffic-counter updates — lets `live_connection_batch` skip the O(N)
    /// `order_ids` payload for pure-update deltas.
    live_order_revision: u64,
    live_item_revisions: HashMap<String, u64>,
    live_removals: VecDeque<(u64, String)>,
    live_diff_floor: u64,
    /// History of requests keyed by connection id (or synthetic key).
    request_by_id: HashMap<String, RequestRecord>,
    /// Newest ids at the front.
    request_order: VecDeque<String>,
    /// Bounded Mihomo log failures used by passive smart switching.
    proxy_dial_failures: VecDeque<DialFailureEvent>,
    /// When journal / sample last applied a snapshot.
    last_sample_at: Option<Instant>,
    /// Monotonic journal sequence (opens).
    journal_seq: u64,
    /// Wall-clock start of current core session (unix secs).
    core_started_at: Option<i64>,
    #[cfg(all(windows, feature = "flutter-preview"))]
    preview_subscription_proxy: Option<crate::services::import::SubscriptionProxy>,
    /// Listen port taken from a user sing-box file (never from settings).
    custom_inbound_port: Option<u16>,
    custom_has_clash_api: bool,
    custom_has_tun: bool,
    /// Cached (pid, value, fetched-at) from the last successful `ps`/`tasklist`
    /// memory read — throttled since it shells out to a subprocess.
    core_memory_cache: Option<(u32, u64, Instant)>,
}

/// Resolve the Clash API secret for the next generated configuration.
/// Existing installations keep their secret; older stores receive one on
/// demand. This project does not expose the newer upstream opt-out flag, so
/// never clear an existing secret implicitly.
fn resolve_clash_api_secret(store: &mut AppStore) -> String {
    let secret = store
        .settings
        .clash_api_secret
        .clone()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(generate_api_secret);
    store.settings.clash_api_secret = Some(secret.clone());
    secret
}

impl Runtime {
    pub fn new() -> Self {
        Self {
            core: CoreManager::default(),
            sidecars: Vec::new(),
            system_proxy_on: false,
            proxy_snapshot: None,
            api: None,
            xray_metrics: None,
            last_config_path: None,
            last_binary_path: None,
            system_proxy: create_system_proxy(),
            traffic_prev: None,
            traffic_speed: (0, 0),
            traffic_accounting: TrafficAccounting::default(),
            traffic_generated: false,
            live_connections: Vec::new(),
            live_connection_keys: Vec::new(),
            live_revision: 0,
            live_order_revision: 0,
            live_item_revisions: HashMap::new(),
            live_removals: VecDeque::new(),
            live_diff_floor: 0,
            request_by_id: HashMap::new(),
            request_order: VecDeque::new(),
            proxy_dial_failures: VecDeque::new(),
            last_sample_at: None,
            journal_seq: 0,
            core_started_at: None,
            #[cfg(all(windows, feature = "flutter-preview"))]
            preview_subscription_proxy: None,
            custom_inbound_port: None,
            custom_has_clash_api: false,
            custom_has_tun: false,
            core_memory_cache: None,
        }
    }

    /// Clone of current Clash API client (for journal I/O outside the lock).
    pub fn api_clone(&self) -> Option<ClashApi> {
        self.api.clone()
    }

    /// Clone of the Xray metrics client for the journal poller.
    pub fn xray_metrics_clone(&self) -> Option<XrayMetrics> {
        self.xray_metrics.clone()
    }

    /// PIDs owned by Satelite's main and companion core processes.
    ///
    /// The Windows proxy-bypass detector excludes these processes because
    /// their public TCP connections are the expected outbound leg of the
    /// proxy, not an application bypass.
    pub fn managed_process_ids(&self) -> Vec<u32> {
        self.core
            .pid()
            .into_iter()
            .chain(self.sidecars.iter().filter_map(|sc| sc.manager.pid()))
            .collect()
    }

    /// Each core kind owns a distinct log prefix, including when it runs as a sidecar.
    pub fn core_log_tail_for(
        &self,
        app_data_dir: &Path,
        kind: Option<CoreKind>,
        limit: usize,
    ) -> Option<(PathBuf, Vec<String>)> {
        CoreManager::core_log_tail(
            &app_data_dir.join("logs"),
            kind.unwrap_or_else(|| self.core.kind()),
            limit,
        )
    }

    /// Clear the requested prefix even when its core has not started in this session.
    pub fn core_log_clear_for(&self, app_data_dir: &Path, kind: CoreKind) -> AppResult<()> {
        CoreManager::clear_log(&app_data_dir.join("logs"), kind)
    }

    /// Poll every sidecar manager (reap dead children) and return one
    /// liveness snapshot per tracked kind — the watchdog's sidecar input.
    pub fn poll_sidecars(&mut self) -> Vec<(CoreKind, bool, CoreState)> {
        let mut out = Vec::new();
        for sc in &mut self.sidecars {
            sc.manager.poll();
            out.push((sc.kind, sc.manager.is_running(), sc.manager.state()));
        }
        out
    }

    pub fn status(&mut self, store: &AppStore) -> ProxyStatus {
        self.core.poll();
        for sc in &mut self.sidecars {
            sc.manager.poll();
        }
        // Core may have exited outside stop_proxy — keep uptime field consistent.
        if !self.core.is_running() {
            self.core_started_at = None;
        } else if self.core_started_at.is_none() {
            // Recover if we missed setting it (e.g. process still up after soft restart path).
            self.core_started_at = Some(now_unix_secs());
        }
        let core_memory_bytes = self.core_memory_bytes();
        // On Windows, CoreManager records the UAC-owned core process. This is
        // intentionally derived from the live manager state so a stale PID
        // cannot leave the UI claiming that a stopped core is elevated.
        let core_elevated = self.core.is_windows_elevated();
        ProxyStatus {
            running: self.core.is_running(),
            core_state: self.core.state(),
            system_proxy: self.system_proxy_on,
            tun_enabled: store.settings.tun_enabled,
            capture_mode: store.settings.capture_mode.as_str().to_string(),
            outbound_mode: store.settings.outbound_mode.as_str().to_string(),
            mixed_port: self
                .custom_inbound_port
                .unwrap_or(store.settings.mixed_port),
            api_port: store.settings.api_port,
            current_node_id: store.settings.current_node_id.clone(),
            error: self.core.last_error().map(|s| s.to_string()),
            core_path: self
                .last_binary_path
                .as_ref()
                .map(|p| p.display().to_string()),
            config_path: self
                .last_config_path
                .as_ref()
                .map(|p| p.display().to_string()),
            upload_speed: if self.core.is_running() {
                self.traffic_speed.0
            } else {
                0
            },
            download_speed: if self.core.is_running() {
                self.traffic_speed.1
            } else {
                0
            },
            upload_total: self
                .traffic_prev
                .as_ref()
                .map(|(_, t)| t.upload_total)
                .unwrap_or(0),
            download_total: self
                .traffic_prev
                .as_ref()
                .map(|(_, t)| t.download_total)
                .unwrap_or(0),
            traffic_breakdown: self.traffic_accounting.snapshot(self.core.is_running()),
            connections: self
                .traffic_prev
                .as_ref()
                .map(|(_, t)| t.connections)
                .unwrap_or(0),
            smart_switch: store.settings.auto_select.is_smart(),
            auto_select: store.settings.auto_select.as_str().to_string(),
            core_started_at: self.core_started_at,
            runtime_source: match store.settings.runtime_source() {
                crate::domain::RuntimeSource::Generated => "generated".into(),
                crate::domain::RuntimeSource::Singbox { .. } => "singbox".into(),
            },
            runtime_profile_id: store
                .settings
                .runtime_source()
                .singbox_id()
                .map(ToString::to_string),
            runtime_profile_name: store.settings.runtime_source().singbox_id().and_then(|id| {
                store
                    .subscriptions
                    .iter()
                    .find(|s| s.id == id)
                    .map(|s| s.name.clone())
            }),
            custom_has_clash_api: self.custom_has_clash_api,
            custom_has_tun: self.custom_has_tun,
            custom_inbound_port: self.custom_inbound_port,
            core_memory_bytes,
            // Report the ACTUAL running kind: custom profiles run whichever
            // kernel their config targets, even when settings.core_type
            // names another core.
            core_type: if self.core.is_running() {
                self.core.kind().as_str().to_string()
            } else {
                store.settings.core_type.clone()
            },
            core_elevated,
            // Sidecars are only meaningful while the main core runs; a
            // stopped main core always reports them down regardless of a
            // lingering process (stop paths tear them down first anyway).
            sidecar_running: self.core.is_running()
                && self.sidecars.iter().any(|sc| sc.manager.is_running()),
            sidecar_kinds: if self.core.is_running() {
                self.sidecars
                    .iter()
                    .filter(|sc| sc.manager.is_running())
                    .map(|sc| sc.kind.as_str().to_string())
                    .collect()
            } else {
                Vec::new()
            },
        }
    }

    /// RSS of the core process, if running and a PID is known.
    ///
    /// Read through `core::memory` — the OS's own process-table surface per
    /// platform, so it works even when sing-box runs elevated for TUN and an
    /// unprivileged parent could not open a handle/task port for it.
    ///
    /// Throttled to once every 5s since a read is non-trivial work on some
    /// platforms; callers poll far more often than that, so we serve the
    /// cached value in between.
    fn core_memory_bytes(&mut self) -> Option<u64> {
        let pid = self.core.pid()?;
        if let Some((cached_pid, bytes, at)) = self.core_memory_cache {
            if cached_pid == pid && at.elapsed() < Duration::from_secs(5) {
                return Some(bytes);
            }
        }
        let bytes = read_process_rss_bytes(pid)?;
        self.core_memory_cache = Some((pid, bytes, Instant::now()));
        Some(bytes)
    }

    /// Startup diagnostics shared by the core readiness paths. Prefer the
    /// manager's captured error, otherwise return the end of its log file.
    fn core_startup_log_hint(&self) -> String {
        self.core
            .last_error()
            .map(ToString::to_string)
            .or_else(|| {
                self.core
                    .log_path()
                    .and_then(|path| std::fs::read(path).ok())
                    .and_then(|bytes| {
                        let text = String::from_utf8_lossy(&bytes);
                        let tail: String = text
                            .chars()
                            .rev()
                            .take(1200)
                            .collect::<String>()
                            .chars()
                            .rev()
                            .collect();
                        let cleaned = tail.replace('\0', "");
                        (!cleaned.trim().is_empty()).then_some(cleaned)
                    })
            })
            .unwrap_or_default()
    }

    /// Check the active core log for a warning that the TUN adapter is still
    /// opening. The warning is emitted by sing-tun and is not necessarily
    /// promoted to `last_error`.
    fn core_log_contains(&self, needle: &str) -> bool {
        self.core
            .log_path()
            .and_then(|path| std::fs::read(path).ok())
            .map(|bytes| String::from_utf8_lossy(&bytes).contains(needle))
            .unwrap_or(false)
    }

    /// Shared readiness wait for generated and custom sing-box profiles.
    /// TUN starts get a short base window, then an evidence-gated extension if
    /// the core reports a slow Wintun adapter. This avoids killing a healthy
    /// but slow boot and immediately retrying against the same half-created
    /// adapter.
    fn wait_clash_api_ready(
        &mut self,
        elevated: bool,
        api: &ClashApi,
        mixed_port: Option<u16>,
    ) -> (bool, bool) {
        let base = if elevated {
            STARTUP_WAIT_TUN_BASE
        } else {
            Duration::from_secs(6)
        };
        let started = Instant::now();
        let mut deadline = started + base;
        let mut ticks = 0u32;
        let mut api_seen_ok = false;

        while Instant::now() < deadline {
            if api.health_ok() {
                api_seen_ok = true;
                if mixed_port.map(dial_mixed_ok).unwrap_or(true) {
                    return (true, api_seen_ok);
                }
            }
            std::thread::sleep(Duration::from_millis(200));
            self.core.poll();
            if !self.core.is_running() {
                break;
            }
            ticks = ticks.saturating_add(1);
            if elevated
                && ticks % 5 == 0
                && self.core_log_contains(crate::core::manager::SLOW_TUN_WARN_NEEDLE)
            {
                deadline = started + TUN_STARTUP_STALL_CAP;
            }
        }
        (false, api_seen_ok)
    }

    /// Passive health for one outbound tag — backed by the same single-pass
    /// implementation used when smart-switch ranks many candidates.
    pub fn passive_node_stats(&self, node_tag: &str, lookback_ms: i64) -> PassiveNodeStats {
        let tag = node_tag.to_string();
        self.passive_stats_for_tags(std::slice::from_ref(&tag), lookback_ms)
            .remove(&tag)
            .unwrap_or_default()
    }

    /// Passive health for several outbound tags in one scan over the journal
    /// and Mihomo dial-failure ring. This avoids O(nodes × history) work while
    /// smart-switch candidates are being ranked.
    pub fn passive_stats_for_tags(
        &self,
        tags: &[String],
        lookback_ms: i64,
    ) -> HashMap<String, PassiveNodeStats> {
        let now = now_unix_ms();
        let mut wanted: HashSet<&str> = tags.iter().map(String::as_str).collect();
        wanted.retain(|tag| !tag.is_empty());
        let mut by_tag: HashMap<&str, Vec<(i64, bool, String)>> =
            HashMap::with_capacity(wanted.len());

        for rec in self.request_by_id.values() {
            if !rec.closed {
                continue;
            }
            let closed_at = rec.closed_at.unwrap_or(rec.last_seen);
            if now.saturating_sub(closed_at) > lookback_ms {
                continue;
            }
            let mut hits: Vec<&str> = Vec::new();
            if wanted.contains(rec.node.as_str()) {
                hits.push(rec.node.as_str());
            }
            for chain in &rec.chains {
                if wanted.contains(chain.as_str()) && !hits.contains(&chain.as_str()) {
                    hits.push(chain.as_str());
                }
            }
            if hits.is_empty() {
                continue;
            }
            let duration = closed_at.saturating_sub(rec.first_seen);
            let suspicious = request_looks_failed(duration, rec.upload, rec.download);
            let dest = if !rec.host.is_empty() {
                rec.host.clone()
            } else if !rec.destination.is_empty() && rec.destination != "—" {
                rec.destination.clone()
            } else {
                "unknown".into()
            };
            for tag in hits {
                by_tag
                    .entry(tag)
                    .or_default()
                    .push((closed_at, suspicious, dest.clone()));
            }
        }

        // Mihomo does not expose failed outbound dials in /connections, so
        // the /logs listener contributes them as explicit suspicious samples.
        for event in &self.proxy_dial_failures {
            if now.saturating_sub(event.at_ms) > lookback_ms {
                continue;
            }
            if wanted.contains(event.tag.as_str()) {
                by_tag.entry(event.tag.as_str()).or_default().push((
                    event.at_ms,
                    true,
                    event.dest.clone(),
                ));
            }
        }

        let mut result = HashMap::with_capacity(wanted.len());
        for tag in wanted {
            let Some(samples) = by_tag.get_mut(tag) else {
                result.insert(tag.to_string(), PassiveNodeStats::default());
                continue;
            };
            samples.sort_by_key(|(at, _, _)| *at);
            result.insert(tag.to_string(), passive_stats_from_samples(samples));
        }
        result
    }

    /// Record a Mihomo kernel-log dial failure. The ring is deliberately
    /// bounded by both age and count so a noisy unavailable endpoint cannot
    /// grow the app indefinitely.
    pub fn record_proxy_dial_failure(&mut self, tag: &str, dest: &str) {
        const KEEP_MS: i64 = 120_000;
        const MAX_EVENTS: usize = 512;
        let now = now_unix_ms();
        while let Some(front) = self.proxy_dial_failures.front() {
            if now.saturating_sub(front.at_ms) > KEEP_MS
                || self.proxy_dial_failures.len() >= MAX_EVENTS
            {
                self.proxy_dial_failures.pop_front();
            } else {
                break;
            }
        }
        self.proxy_dial_failures.push_back(DialFailureEvent {
            at_ms: now,
            tag: tag.to_string(),
            dest: dest.to_string(),
        });
    }

    /// Apply a pre-fetched snapshot (journal / HTTP fallback). Prefer calling I/O outside the lock.
    pub fn apply_snapshot(&mut self, snap: crate::api::ConnectionsSnapshot) {
        let now = Instant::now();
        let totals = TrafficTotals {
            upload_total: snap.upload_total,
            download_total: snap.download_total,
            connections: snap.connections.len() as u32,
        };
        self.traffic_accounting.apply_connections(
            &totals,
            &snap.connections,
            self.traffic_generated,
            now,
        );
        self.record_traffic_totals(totals, now);
        self.ingest_connections(snap.connections);
        self.last_sample_at = Some(now);
    }

    pub fn apply_metrics_snapshot(&mut self, totals: TrafficTotals, classified: ClassifiedTotals) {
        let now = Instant::now();
        if self.traffic_generated {
            self.traffic_accounting
                .apply_outbound(&totals, &classified, now);
        } else {
            self.traffic_accounting.apply_unavailable(&totals, now);
        }
        self.record_traffic_totals(totals, now);
        self.last_sample_at = Some(now);
    }

    fn record_traffic_totals(&mut self, totals: TrafficTotals, now: Instant) {
        if let Some((prev_t, prev)) = &self.traffic_prev {
            if totals.upload_total < prev.upload_total
                || totals.download_total < prev.download_total
            {
                self.traffic_speed = (0, 0);
                self.traffic_prev = Some((now, totals));
                return;
            }
            let dt = now.duration_since(*prev_t).as_secs_f64();
            if dt > 0.05 {
                let up = totals.upload_total.saturating_sub(prev.upload_total);
                let down = totals.download_total.saturating_sub(prev.download_total);
                self.traffic_speed = ((up as f64 / dt) as u64, (down as f64 / dt) as u64);
            } else {
                self.traffic_speed = (0, 0);
            }
        } else {
            self.traffic_speed = (0, 0);
        }
        self.traffic_prev = Some((now, totals));
    }

    fn reset_traffic_session(&mut self, generated: bool) {
        self.traffic_prev = None;
        self.traffic_speed = (0, 0);
        self.traffic_accounting.reset();
        self.traffic_generated = generated;
    }

    /// Diff-based journal: upsert live, mark disappeared as closed.
    ///
    /// Build each connection history key once per frame. TUN snapshots can
    /// contain thousands of rows, so reusing the previous-frame keys avoids
    /// repeated hashing/allocation in the close and diff passes.
    fn ingest_connections(&mut self, connections: Vec<ConnectionInfo>) {
        let now_ms = now_unix_ms();
        let mut seen: HashSet<String> = HashSet::with_capacity(connections.len());
        let mut incoming_keys: Vec<String> = Vec::with_capacity(connections.len());

        for c in &connections {
            let id = connection_history_key(c);
            seen.insert(id.clone());
            incoming_keys.push(id.clone());
            if let Some(rec) = self.request_by_id.get_mut(&id) {
                rec.last_seen = now_ms;
                rec.closed = false;
                rec.closed_at = None;
                rec.upload = c.upload.max(rec.upload);
                rec.download = c.download.max(rec.download);
                if !c.node.is_empty() && c.node != "—" {
                    rec.node = c.node.clone();
                }
                if !c.chains.is_empty() {
                    rec.chains = c.chains.clone();
                }
                if rec.destination == "—" && c.destination != "—" {
                    rec.destination = c.destination.clone();
                }
                if rec.host.is_empty() && !c.host.is_empty() {
                    rec.host = c.host.clone();
                }
                if rec.rule.is_empty() && !c.rule.is_empty() {
                    rec.rule = c.rule.clone();
                    rec.rule_payload = c.rule_payload.clone();
                }
                if rec.process.is_empty() && !c.process.is_empty() {
                    rec.process = c.process.clone();
                }
            } else {
                let mut rec = RequestRecord::from_connection(c, now_ms);
                rec.id = id.clone();
                self.request_by_id.insert(id.clone(), rec);
                self.request_order.push_front(id);
                while self.request_order.len() > MAX_REQUEST_HISTORY {
                    if let Some(old) = self.request_order.pop_back() {
                        self.request_by_id.remove(&old);
                    }
                }
            }
        }

        // Connections that left the live snapshot → Closed event in journal.
        for id in &self.live_connection_keys {
            if !seen.contains(id) {
                if let Some(rec) = self.request_by_id.get_mut(id) {
                    if !rec.closed {
                        self.journal_seq = self.journal_seq.saturating_add(1);
                        rec.history_seq = self.journal_seq;
                        rec.closed = true;
                        rec.closed_at = Some(now_ms);
                        rec.last_seen = now_ms;
                    }
                }
            }
        }

        if self.live_connections != connections {
            self.live_revision = self.live_revision.saturating_add(1);
            let revision = self.live_revision;
            let previous: HashMap<&str, &ConnectionInfo> = self
                .live_connections
                .iter()
                .zip(self.live_connection_keys.iter())
                .map(|(connection, id)| (id.as_str(), connection))
                .collect();
            let mut membership_changed = false;
            for (connection, id) in connections.iter().zip(&incoming_keys) {
                let is_new = !previous.contains_key(id.as_str());
                if previous
                    .get(id.as_str())
                    .is_none_or(|old| *old != connection)
                {
                    self.live_item_revisions.insert(id.clone(), revision);
                    if is_new {
                        membership_changed = true;
                    }
                }
            }
            for id in previous.keys() {
                if !seen.contains(*id) {
                    membership_changed = true;
                    self.live_item_revisions.remove(*id);
                    self.live_removals.push_back((revision, id.to_string()));
                }
            }
            if membership_changed {
                self.live_order_revision = self.live_order_revision.saturating_add(1);
            }
            while self.live_removals.len() > MAX_LIVE_REMOVAL_HISTORY {
                if let Some((removed_revision, _)) = self.live_removals.pop_front() {
                    self.live_diff_floor = removed_revision;
                }
            }
            self.live_connections = connections;
            self.live_connection_keys = incoming_keys;
        }
    }

    pub fn live_connections(&mut self, store: &AppStore) -> Vec<ConnectionView> {
        self.core.poll();
        let tag_info = node_tag_info_map(store);
        self.live_connections
            .iter()
            .map(|c| ConnectionView::from_info(c, &tag_info))
            .collect()
    }

    pub fn live_connection_batch(
        &mut self,
        store: &AppStore,
        since_revision: Option<u64>,
        last_order_revision: Option<u64>,
    ) -> LiveConnectionBatch {
        self.core.poll();
        if since_revision == Some(self.live_revision) {
            return LiveConnectionBatch {
                rows: Vec::new(),
                removed_ids: Vec::new(),
                order_ids: None,
                order_revision: self.live_order_revision,
                revision: self.live_revision,
                unchanged: true,
                full: false,
            };
        }
        let full = since_revision.is_none_or(|since| since < self.live_diff_floor);
        let since = since_revision.unwrap_or(0);
        let tag_info = node_tag_info_map(store);
        // Newest-wins tail window (see MAX_LIVE_BATCH_ROWS): under TUN the
        // core's live set is every active connection on the machine, and the
        // frontend's own trim only runs after the WebView has received and
        // JSON-parsed the whole payload.
        let skip = self
            .live_connections
            .len()
            .saturating_sub(MAX_LIVE_BATCH_ROWS);
        let tail = self.live_connections.iter().skip(skip);
        // Order payload is O(N); skip it when the client's order revision is
        // current — pure traffic-counter deltas then merge in place on the
        // client without rebuilding the whole array.
        let order_ids = if full || last_order_revision != Some(self.live_order_revision) {
            Some(tail.clone().map(connection_history_key).collect::<Vec<_>>())
        } else {
            None
        };
        LiveConnectionBatch {
            rows: tail
                .filter(|connection| {
                    full || self
                        .live_item_revisions
                        .get(&connection_history_key(connection))
                        .is_some_and(|revision| *revision > since)
                })
                .map(|connection| ConnectionView::from_info(connection, &tag_info))
                .collect(),
            removed_ids: if full {
                Vec::new()
            } else {
                self.live_removals
                    .iter()
                    .filter(|(revision, _)| *revision > since)
                    .map(|(_, id)| id.clone())
                    .collect()
            },
            order_ids,
            order_revision: self.live_order_revision,
            revision: self.live_revision,
            unchanged: false,
            full,
        }
    }

    pub fn request_history(
        &mut self,
        store: &AppStore,
        query: Option<&str>,
        limit: Option<usize>,
        after_seq: Option<u64>,
    ) -> RequestBatch {
        self.request_batch(store, query, limit, after_seq, false)
    }

    /// Closed requests that look like failures / timeouts: short-lived (≤ 3s)
    /// with almost no bytes transferred — same heuristic used by the passive
    /// smart-switch health check (see `passive_node_stats`).
    pub fn request_failures(
        &mut self,
        store: &AppStore,
        query: Option<&str>,
        limit: Option<usize>,
        after_seq: Option<u64>,
    ) -> RequestBatch {
        self.request_batch(store, query, limit, after_seq, true)
    }

    fn request_batch(
        &mut self,
        store: &AppStore,
        query: Option<&str>,
        limit: Option<usize>,
        after_seq: Option<u64>,
        failures_only: bool,
    ) -> RequestBatch {
        self.core.poll();
        let tag_info = node_tag_info_map(store);
        let q = query.unwrap_or("").trim();
        let limit = limit.unwrap_or(800).min(MAX_REQUEST_HISTORY);
        let is_failure = |record: &RequestRecord| {
            if !failures_only {
                return true;
            }
            let closed_at = record.closed_at.unwrap_or(record.last_seen);
            let duration = closed_at.saturating_sub(record.first_seen);
            request_looks_failed(duration, record.upload, record.download)
        };

        if let Some(after_seq) = after_seq {
            let mut records: Vec<&RequestRecord> = self
                .request_by_id
                .values()
                .filter(|record| record.closed && record.history_seq > after_seq)
                .collect();
            records.sort_unstable_by_key(|record| record.history_seq);
            let mut entries = Vec::new();
            let mut cursor = after_seq;
            let mut hit_limit = false;
            for record in records {
                cursor = record.history_seq;
                if is_failure(record) && record.matches_query(q) {
                    entries.push(ConnectionView::from_record(record, &tag_info));
                    if entries.len() >= limit {
                        hit_limit = true;
                        break;
                    }
                }
            }
            if !hit_limit {
                cursor = self.journal_seq;
            }
            return RequestBatch { entries, cursor };
        }

        let entries = self
            .request_order
            .iter()
            .filter_map(|id| self.request_by_id.get(id))
            .filter(|record| record.closed)
            .filter(|record| is_failure(record))
            .filter(|record| record.matches_query(q))
            .take(limit)
            .map(|record| ConnectionView::from_record(record, &tag_info))
            .collect();
        RequestBatch {
            entries,
            cursor: self.journal_seq,
        }
    }

    pub fn clear_request_history(&mut self) {
        // Keep active records so they can still transition into the closed
        // list when they disappear from a later connection snapshot.
        self.request_by_id.retain(|_, record| !record.closed);
        let active_ids: HashSet<String> = self.request_by_id.keys().cloned().collect();
        self.request_order.retain(|id| active_ids.contains(id));
    }

    pub fn clash_api_clone(&self) -> Option<ClashApi> {
        self.api_clone()
    }

    #[cfg(all(windows, feature = "flutter-preview"))]
    pub(crate) fn preview_subscription_proxy(
        &mut self,
    ) -> Option<crate::services::import::SubscriptionProxy> {
        self.core.poll();
        if !self.core.is_running() {
            self.preview_subscription_proxy = None;
        }
        self.preview_subscription_proxy.clone()
    }

    /// Generate config, start the active core, optionally enable system proxy.
    pub fn start_proxy(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        let total_started = Instant::now();
        self.core.poll();
        if self.core.is_running() {
            return Ok(self.status(store));
        }

        #[cfg(all(windows, feature = "flutter-preview"))]
        {
            self.preview_subscription_proxy = None;
        }

        crate::core_selection::prepare_selected_core(app_data_dir, resource_dir, store)?;

        // A new core session owns fresh cumulative counters. Never carry the
        // previous core/configuration's classified bytes across this boundary.
        self.reset_traffic_session(matches!(
            store.settings.runtime_source(),
            RuntimeSource::Generated
        ));

        match store.settings.runtime_source() {
            RuntimeSource::Singbox { id } => {
                return self.start_custom_proxy(
                    app_data_dir,
                    resource_dir,
                    store,
                    &id,
                    enable_system_proxy,
                );
            }
            RuntimeSource::Generated => {}
        }

        match CoreKind::parse(&store.settings.core_type) {
            CoreKind::Xray => {
                return self.start_xray_proxy(
                    app_data_dir,
                    resource_dir,
                    store,
                    enable_system_proxy,
                )
            }
            CoreKind::Mihomo => {
                return self.start_mihomo_proxy(
                    app_data_dir,
                    resource_dir,
                    store,
                    enable_system_proxy,
                )
            }
            CoreKind::SingBox => {}
        }

        self.custom_inbound_port = None;
        self.custom_has_clash_api = false;
        self.custom_has_tun = false;

        let mut nodes = store.enabled_nodes();
        if nodes.is_empty() {
            return Err(AppError::Core(
                "no nodes; import a subscription first".into(),
            ));
        }

        // Sidecar delegation (sing-box main mode only; Xray and/or mihomo
        // per `protocol_cores` pins). Resolved before any build work: the
        // generated sing-box config embeds socks outbounds pointing at the
        // sidecar ports, so a missing sidecar binary must fail the start up
        // front rather than half-start into references to a process that
        // will never exist.
        //
        // Port occupancy is NOT probed per port here — with hundreds of
        // delegated nodes that would spawn hundreds of lsof/netstat child
        // processes. Known ports (mixed/api/extra/diag) are already excluded
        // at plan time; anything else on a sidecar port is cleared by the
        // standard `ensure_ports_free` inside `start_with_ports`, and a real
        // bind conflict surfaces as the sidecar's own FATAL → full rollback.
        let sidecar_plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes);
        if let Some(plan) = &sidecar_plan {
            for kind in plan.used_kinds() {
                let (bin, _) = resolve_core_bin(app_data_dir, resource_dir, kind);
                if bin.is_none() {
                    return Err(AppError::Core(format!(
                        "{} 副进程已启用但未找到 {} 内核：请先在设置中下载 {}，或关闭协议委托",
                        kind.display_name(),
                        kind.display_name(),
                        kind.display_name()
                    )));
                }
            }
        }

        ensure_listen_port_available_on(
            store.settings.mixed_port,
            if store.settings.allow_lan {
                "0.0.0.0"
            } else {
                "127.0.0.1"
            },
            "Mixed",
        )?;
        ensure_listen_port_available(store.settings.api_port, "Clash API")?;
        for inb in &store.settings.extra_inbounds {
            ensure_listen_port_available_on(
                inb.port,
                if inb.allow_lan {
                    "0.0.0.0"
                } else {
                    "127.0.0.1"
                },
                "Inbound",
            )?;
        }
        let subscription_port = subscription_proxy_port(
            store.settings.mixed_port,
            store.settings.api_port,
            &store.settings.extra_inbounds,
        );
        #[cfg(all(windows, feature = "flutter-preview"))]
        let preview = crate::flutter_backend::active();
        #[cfg(not(all(windows, feature = "flutter-preview")))]
        let preview = false;
        if !preview {
            ensure_listen_port_available(subscription_port, "Subscription proxy")?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::SingBox);
        let bin = bin.ok_or_else(|| AppError::Core("sing-box binary not found".into()))?;

        #[cfg(target_os = "windows")]
        if nodes.iter().any(|node| node.protocol == Protocol::Naive) {
            // Naive is the only generated sing-box outbound with an external
            // Windows DLL dependency. Fail before replacing a running proxy
            // if the dependency cannot be repaired from bundled resources.
            crate::core::ensure_libcronet(app_data_dir, resource_dir)?;
        }

        // The toggle controls whether the Clash API is authenticated. Existing
        // persisted secrets migrate safely, while a disabled toggle clears the
        // stale value instead of leaving a hidden credential behind.
        let secret = resolve_clash_api_secret(store);
        apply_udp_node_compatibility(&mut nodes, store.settings.udp_tls_compat);
        let mut opts = build_options(store, secret.clone());
        opts.sidecar = sidecar_plan.clone();
        // Probe lane for unified-delay tests (see `config::ProbeLane`): a
        // fresh port and secret per start, so a lane of a previous run can
        // never be reached by a stale client.
        let probe = ProbeLane {
            port: pick_probe_port(&store.settings, sidecar_plan.as_ref()),
            secret: generate_api_secret(),
        };
        opts.probe = Some(probe.clone());
        let mut built = build_singbox_config_with_chain_context(
            &nodes,
            &opts,
            store.settings.close_connections_on_switch,
            &store.pools,
            &store.chains,
        )?;
        if crate::core_selection::needs_kernel_restriction(&store.settings) {
            crate::core_selection::restrict_kernel_candidates(
                &store.settings,
                &crate::core_selection::smart_nodes(store),
                &mut built.value,
                &built.outbound_tags,
            )?;
        }
        let has_chain_diag = built
            .value
            .get("inbounds")
            .and_then(serde_json::Value::as_array)
            .is_some_and(|inbounds| {
                inbounds.iter().any(|inbound| {
                    inbound.get("tag").and_then(serde_json::Value::as_str)
                        == Some(crate::config::DIAG_INBOUND_TAG)
                })
            });
        if has_chain_diag {
            let diag_port = crate::config::DIAG_INBOUND_PORT;
            let configured_collision = store.settings.mixed_port == diag_port
                || store.settings.api_port == diag_port
                || subscription_port == diag_port
                || store
                    .settings
                    .extra_inbounds
                    .iter()
                    .any(|inbound| inbound.port == diag_port);
            if configured_collision {
                return Err(AppError::Config(format!(
                    "代理链诊断保留端口 127.0.0.1:{diag_port} 与当前监听配置冲突；请修改混合/API/附加入站端口后重试"
                )));
            }
            ensure_listen_port_available(diag_port, "Chain diagnostics")?;
        }
        let service_diag_port = prepare_service_diagnostics(&mut built.value, false);
        if store.settings.current_node_id.is_none() {
            if let Some(first) = nodes.first() {
                store.settings.current_node_id = Some(first.id.clone());
            }
        }

        let log_dir = app_data_dir.join("logs");
        // TUN creates utun + routes → macOS setuid sing-box / Windows UAC.
        let elevated = store.settings.tun_enabled;
        let mut auxiliary_ports = vec![subscription_port, probe.port];
        auxiliary_ports.extend(service_diag_port);
        auxiliary_ports.extend(store.settings.extra_inbounds.iter().map(|inb| inb.port));
        if has_chain_diag {
            auxiliary_ports.push(crate::config::DIAG_INBOUND_PORT);
        }
        let launch = |core: &mut CoreManager, built: &crate::config::BuiltConfig, ports: &[u16]| {
            let config_path = write_active_config(app_data_dir, built)?;
            let config_ready_ms = total_started.elapsed().as_millis();
            core.start_with_ports(
                CoreKind::SingBox,
                &bin,
                &config_path,
                &log_dir,
                store.settings.mixed_port,
                Some(store.settings.api_port),
                ports,
                elevated,
                resource_dir,
            )?;
            Ok::<_, AppError>((config_path, config_ready_ms))
        };
        #[cfg(all(windows, feature = "flutter-preview"))]
        let (config_path, config_ready_ms) = if preview {
            let mut unavailable = HashSet::from([store.settings.api_port, PROBE_FALLBACK_PORT]);
            if let Some(plan) = &sidecar_plan {
                unavailable.extend(plan.ports.iter().map(|entry| entry.port));
            }
            let mut retries = 3;
            loop {
                let selected = select_preview_subscription_port(&mut built.value, &unavailable)?;
                auxiliary_ports[0] = selected;
                match launch(&mut self.core, &built, &auxiliary_ports) {
                    Err(AppError::PreviewPortBusy { port }) if port == selected && retries > 0 => {
                        unavailable.insert(selected);
                        retries -= 1;
                    }
                    result => break result?,
                }
            }
        } else {
            launch(&mut self.core, &built, &auxiliary_ports)?
        };
        #[cfg(not(all(windows, feature = "flutter-preview")))]
        let (config_path, config_ready_ms) = launch(&mut self.core, &built, &auxiliary_ports)?;
        let listener_ready_ms = total_started.elapsed().as_millis();
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());

        let api = ClashApi::new("127.0.0.1", store.settings.api_port, &secret)
            .with_service_diagnostics(service_diag_port.is_some())
            .with_unified_delay(UnifiedDelay::Lane(UnifiedLane {
                port: probe.port,
                secret: probe.secret,
            }));
        // A slow Wintun adapter needs an evidence-gated extension; otherwise
        // killing the core at the old 10s deadline makes the next attempt
        // contend with the same half-created adapter.
        let (ok, api_seen_ok) =
            self.wait_clash_api_ready(elevated, &api, Some(store.settings.mixed_port));
        if !ok {
            let log_hint = self
                .core
                .last_error()
                .map(|s| s.to_string())
                .or_else(|| {
                    self.core
                        .log_path()
                        .and_then(|log| std::fs::read(log).ok())
                        .and_then(|b| {
                            let s = String::from_utf8_lossy(&b);
                            let tail: String = s
                                .chars()
                                .rev()
                                .take(1200)
                                .collect::<String>()
                                .chars()
                                .rev()
                                .collect();
                            let cleaned = tail.replace('\0', "");
                            if cleaned.trim().is_empty() {
                                None
                            } else {
                                Some(cleaned)
                            }
                        })
                })
                .unwrap_or_default();
            let _ = self.core.stop();
            let what = crate::core::manager::map_core_startup_hint(&readiness_failure_detail(
                "sing-box",
                api_seen_ok,
                store.settings.mixed_port,
                store.settings.api_port,
            ));
            let detail = if log_hint.is_empty() {
                what
            } else {
                format!("{what}\n--- log ---\n{log_hint}")
            };
            return Err(AppError::Core(
                crate::core::manager::map_slow_tun_start_hint(&detail),
            ));
        }
        self.api = Some(api);
        self.core_started_at = Some(now_unix_secs());
        let api_ready_ms = total_started.elapsed().as_millis();

        // Main core healthy — now bring up the companion sidecars (if
        // delegated), one process per used core kind in plan order. Failure
        // fails the whole start and rolls everything back: the main core's
        // outbounds already point at the sidecar ports, so leaving it
        // running would black-hole delegated nodes.
        if let Some(plan) = &sidecar_plan {
            let tls_fragment = store.settings.tls_fragment_xray;
            for kind in plan.used_kinds() {
                if let Err(e) =
                    self.start_sidecar(kind, app_data_dir, resource_dir, &nodes, plan, tls_fragment)
                {
                    // Roll back the sidecars already started this round and
                    // the main core itself.
                    self.stop_all_sidecars();
                    let _ = self.core.stop();
                    self.core_started_at = None;
                    self.api = None;
                    return Err(e);
                }
            }
        }

        #[cfg(all(windows, feature = "flutter-preview"))]
        if preview {
            let port = auxiliary_ports[0];
            if port != subscription_port {
                crate::app_log::info(
                    "subscription",
                    format!("订阅辅助端口 {subscription_port} 不可用，已切换到 {port}"),
                );
            }
            self.preview_subscription_proxy = Some(crate::services::import::SubscriptionProxy {
                port,
                username: crate::config::SUBSCRIPTION_PROXY_USERNAME.into(),
                password: secret,
            });
        }

        // System proxy is independent — optional on start; prefer UI switch after running.
        if enable_system_proxy {
            if let Err(e) = self.set_system_proxy(store, true) {
                // Core stays up; surface error to caller as soft fail via Err still?
                // Keep core running: return Ok and leave system_proxy off.
                let _ = e;
            }
        }

        crate::app_log::info(
            "core",
            format!(
                "proxy start timing: config={config_ready_ms}ms listener={listener_ready_ms}ms api={api_ready_ms}ms total={}ms",
                total_started.elapsed().as_millis()
            ),
        );

        Ok(self.status(store))
    }

    /// Build, write and start one companion sidecar process (`kind`) for
    /// its slice of the delegation plan. Called only after the main
    /// sing-box core is healthy.
    ///
    /// `start_with_ports` itself waits until the first sidecar port is
    /// listening (and errors if the process dies), so a successful return
    /// confirms the first port is listening. The sidecar's actual
    /// process validates its config while starting; a separate `-test`
    /// preflight is intentionally avoided because it reparses the same
    /// config and needlessly doubles the switch delay.
    fn start_sidecar(
        &mut self,
        kind: CoreKind,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        nodes: &[ProxyNode],
        plan: &SidecarPlan,
        tls_fragment: bool,
    ) -> AppResult<()> {
        let entries: Vec<(ProxyNode, u16)> = plan
            .entries_for(kind)
            .into_iter()
            .filter_map(|e| {
                nodes
                    .iter()
                    .find(|n| n.id == e.node_id)
                    .map(|n| (n.clone(), e.port))
            })
            .collect();
        let ports = entries.iter().map(|(_, p)| *p).collect::<Vec<u16>>();
        let config_path = match kind {
            CoreKind::Xray => {
                let built = build_xray_sidecar_config(&entries, tls_fragment)?;
                write_xray_sidecar_config(app_data_dir, &built)?
            }
            CoreKind::Mihomo => {
                let built = build_mihomo_sidecar_config(&entries)?;
                write_mihomo_sidecar_config(app_data_dir, &built.yaml)?
            }
            CoreKind::SingBox => {
                return Err(AppError::Config(
                    "sing-box cannot run as a sidecar of itself".into(),
                ));
            }
        };
        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, kind);
        let bin = bin.ok_or_else(|| {
            AppError::Core(format!("{} sidecar binary not found", kind.display_name()))
        })?;
        let log_dir = app_data_dir.join("logs");

        // Replace any stale process of the same kind (plan changes across
        // restarts keep one sidecar per core kind).
        if let Some(existing) = self.sidecars.iter_mut().find(|sc| sc.kind == kind) {
            let _ = existing.manager.stop();
            existing.manager.await_owned_ports_released();
            existing.ports.clear();
        } else {
            self.sidecars.push(SidecarProc::new(kind));
        }
        let idx = self
            .sidecars
            .iter()
            .position(|sc| sc.kind == kind)
            .expect("just pushed");
        let sc = &mut self.sidecars[idx];

        let mut rest = ports.clone();
        let first = rest.remove(0);
        // No elevated path: sidecars only bind loopback socks ports.
        if let Err(e) = sc.manager.start_with_ports(
            kind,
            &bin,
            &config_path,
            &log_dir,
            first,
            None,
            &rest,
            false,
            resource_dir,
        ) {
            let _ = sc.manager.stop();
            let hint = sc.manager.last_error().unwrap_or_default();
            return Err(AppError::Core(format!(
                "{} 副进程启动失败：{e}{}",
                kind.display_name(),
                if hint.is_empty() {
                    String::new()
                } else {
                    format!("\n{hint}")
                }
            )));
        }
        sc.ports = ports;
        crate::app_log::info(
            "sidecar",
            format!(
                "{} 副进程已启动：{} 个委托节点，端口 {}..={}",
                kind.display_name(),
                sc.ports.len(),
                sc.ports.first().copied().unwrap_or(0),
                sc.ports.last().copied().unwrap_or(0),
            ),
        );
        Ok(())
    }

    /// Stop every sidecar process (soft-fail each — a sticky sidecar must
    /// not block its siblings or the main core) and drop the port records.
    fn stop_all_sidecars(&mut self) {
        for sc in &mut self.sidecars {
            if sc.manager.is_running() || sc.manager.state() != CoreState::Stopped {
                if let Err(e) = sc.manager.stop() {
                    crate::app_log::warn("sidecar", format!("sidecar stop: {e}"));
                }
                sc.manager.await_owned_ports_released();
            }
            sc.ports.clear();
        }
    }

    /// Generate an Xray config and start the Xray core. Mirrors the sing-box
    /// generated path; readiness is process-alive + mixed port (no Clash API
    /// to health-check), and traffic monitoring switches to `XrayMetrics`.
    fn start_xray_proxy(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        self.custom_inbound_port = None;
        self.custom_has_clash_api = false;
        self.custom_has_tun = false;

        let nodes = store.enabled_nodes();
        if nodes.is_empty() {
            return Err(AppError::Core(
                "no nodes; import a subscription first".into(),
            ));
        }
        // Xray cannot serve every protocol. Mixed subscriptions are fine —
        // build_xray_config skips incompatible nodes with a warning — but a
        // subscription with zero compatible nodes cannot run at all.
        let supported_count = nodes
            .iter()
            .filter(|n| CoreKind::Xray.supports(n.protocol))
            .count();
        if supported_count == 0 {
            return Err(AppError::Config(
                "当前启用的节点均不被 Xray 内核支持（仅支持 vmess/vless/shadowsocks/trojan/hysteria2(无 obfs)/socks5/http/wireguard）。请导入兼容订阅或切回 sing-box 内核".into(),
            ));
        }
        let unsupported: Vec<&str> = {
            let mut kinds: Vec<&str> = nodes
                .iter()
                .filter(|n| !CoreKind::Xray.supports(n.protocol))
                .map(|n| n.protocol.as_str())
                .collect();
            kinds.sort_unstable();
            kinds.dedup();
            kinds
        };
        if !unsupported.is_empty() {
            let skipped = nodes.len() - supported_count;
            crate::app_log::warn(
                "xray_config",
                format!(
                    "Xray 内核跳过 {skipped} 个不支持协议（{}）的节点",
                    unsupported.join("/")
                ),
            );
        }

        ensure_listen_port_available_on(
            store.settings.mixed_port,
            if store.settings.allow_lan {
                "0.0.0.0"
            } else {
                "127.0.0.1"
            },
            "Mixed",
        )?;
        ensure_listen_port_available(store.settings.api_port, "Metrics")?;
        for inb in &store.settings.extra_inbounds {
            ensure_listen_port_available_on(
                inb.port,
                if inb.allow_lan {
                    "0.0.0.0"
                } else {
                    "127.0.0.1"
                },
                "Inbound",
            )?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::Xray);
        let bin = bin.ok_or_else(|| {
            AppError::Core("Xray binary not found; download it on the Settings core tab".into())
        })?;

        // geosite:/geoip: matchers (and the tun adapter on Windows) resolve
        // through asset files next to the binary.
        crate::core::ensure_geodata(app_data_dir, resource_dir, None)?;
        #[cfg(target_os = "windows")]
        if store.settings.tun_enabled {
            crate::core::ensure_wintun(app_data_dir, resource_dir, None)?;
        }

        let xray_opts = build_options(store, String::new());
        #[cfg(target_os = "macos")]
        let xray_opts = {
            let mut xray_opts = xray_opts;
            if store.settings.tun_enabled {
                xray_opts.tun_interface_name = Some(pick_free_darwin_utun_name());
            }
            xray_opts
        };
        let mut built = build_xray_config(&nodes, &xray_opts)?;
        if crate::core_selection::needs_kernel_restriction(&store.settings) {
            crate::core_selection::restrict_kernel_candidates(
                &store.settings,
                &crate::core_selection::smart_nodes(store),
                &mut built.value,
                &built.outbound_tags,
            )?;
        }
        let config_path = write_active_config(app_data_dir, &built)?;
        // The generator falls back to the first supported node when the
        // persisted pick is incompatible (or absent) — mirror that here so
        // the UI's current node matches what the config actually routes
        // through, and node switching stays on a usable node.
        let needs_pick = store
            .settings
            .current_node_id
            .as_deref()
            .map(|id| {
                nodes
                    .iter()
                    .find(|n| n.id == id)
                    .is_some_and(|n| !CoreKind::Xray.supports(n.protocol))
            })
            .unwrap_or(true);
        if needs_pick {
            if let Some(first) = nodes.iter().find(|n| CoreKind::Xray.supports(n.protocol)) {
                store.settings.current_node_id = Some(first.id.clone());
            }
        }

        let log_dir = app_data_dir.join("logs");
        let elevated = store.settings.tun_enabled;
        self.core.start_with_ports(
            CoreKind::Xray,
            &bin,
            &config_path,
            &log_dir,
            store.settings.mixed_port,
            Some(store.settings.api_port),
            &store
                .settings
                .extra_inbounds
                .iter()
                .map(|inb| inb.port)
                .collect::<Vec<_>>(),
            elevated,
            resource_dir,
        )?;
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());
        self.api = None;
        let metrics = XrayMetrics::new("127.0.0.1", store.settings.api_port);
        // Readiness = the mixed inbound accepting connections (Xray has no
        // selector/hot-switch API to lean on and nothing else proves user
        // traffic has somewhere to go). The metrics module is probed on the
        // same loop but a miss only degrades traffic stats, never the start.
        // TUN start can take a few seconds — same window as the other cores.
        let max_wait = if elevated {
            Duration::from_secs(10)
        } else {
            Duration::from_secs(6)
        };
        let wait_started = Instant::now();
        let mut metrics_ok = false;
        let mut listening = false;
        let mut died_during_wait = false;
        while wait_started.elapsed() < max_wait {
            if !metrics_ok && metrics.health_ok() {
                metrics_ok = true;
            }
            if dial_mixed_ok(store.settings.mixed_port) {
                listening = true;
                break;
            }
            self.core.poll();
            if !self.core.is_running() {
                died_during_wait = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(150));
        }
        if died_during_wait {
            // Mirrors the sing-box/mihomo health-wait failure path: the core
            // died after `wait_until_ready` accepted it — surface its log tail
            // instead of reporting a successful start the watchdog must undo.
            let log_hint = self.core_startup_log_hint();
            let _ = self.core.stop();
            let detail = if log_hint.is_empty() {
                "xray exited during startup".to_string()
            } else {
                format!("xray exited during startup\n--- log ---\n{log_hint}")
            };
            return Err(AppError::Core(detail));
        }
        if !listening {
            let log_hint = self.core_startup_log_hint();
            let _ = self.core.stop();
            let what = crate::core::manager::map_core_startup_hint(&format!(
                "xray started but the mixed inbound never listened at 127.0.0.1:{}（代理端口不可用），已停止内核",
                store.settings.mixed_port
            ));
            let detail = if log_hint.is_empty() {
                what
            } else {
                format!("{what}\n--- log ---\n{log_hint}")
            };
            return Err(AppError::Core(detail));
        }
        if !metrics_ok {
            crate::app_log::warn(
                "xray_metrics",
                format!(
                    "metrics not responding at 127.0.0.1:{} (traffic stats may be blank)",
                    store.settings.api_port
                ),
            );
        }
        self.xray_metrics = Some(metrics);
        self.core_started_at = Some(now_unix_secs());

        if enable_system_proxy {
            let _ = self.set_system_proxy(store, true);
        }

        Ok(self.status(store))
    }

    /// Generate a Clash YAML config and start the mihomo core. Mirrors the
    /// sing-box generated path — mihomo serves a Clash-compatible API, so the
    /// same ClashApi health-check / hot-switch / conn-journal machinery is
    /// reused unchanged.
    fn start_mihomo_proxy(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        self.custom_inbound_port = None;
        self.custom_has_clash_api = false;
        self.custom_has_tun = false;

        let nodes = store.enabled_nodes();
        if nodes.is_empty() {
            return Err(AppError::Core(
                "no nodes; import a subscription first".into(),
            ));
        }
        // A core may not serve every protocol. Mixed subscriptions are fine —
        // build_mihomo_config skips incompatible nodes (and vmess non-tcp/ws
        // transports) with a warning — but zero compatible nodes cannot run.
        let supported_count = nodes
            .iter()
            .filter(|n| CoreKind::Mihomo.supports_node(n))
            .count();
        if supported_count == 0 {
            return Err(AppError::Config(
                "当前启用的节点均不被 mihomo 内核支持（支持 ss/vmess/vless/trojan/hysteria(2)/tuic/wireguard/anytls/snell/socks5/http/ssh）。请导入兼容订阅或切换内核".into(),
            ));
        }
        let unsupported: Vec<&str> = {
            let mut kinds: Vec<&str> = nodes
                .iter()
                .filter(|n| !CoreKind::Mihomo.supports_node(n))
                .map(|n| n.protocol.as_str())
                .collect();
            kinds.sort_unstable();
            kinds.dedup();
            kinds
        };
        if !unsupported.is_empty() {
            let skipped = nodes.len() - supported_count;
            crate::app_log::warn(
                "mihomo_config",
                format!(
                    "mihomo 内核跳过 {skipped} 个不支持协议（{}）的节点",
                    unsupported.join("/")
                ),
            );
        }

        ensure_listen_port_available_on(
            store.settings.mixed_port,
            if store.settings.allow_lan {
                "0.0.0.0"
            } else {
                "127.0.0.1"
            },
            "Mixed",
        )?;
        ensure_listen_port_available(store.settings.api_port, "Clash API")?;
        for inb in &store.settings.extra_inbounds {
            ensure_listen_port_available_on(
                inb.port,
                if inb.allow_lan {
                    "0.0.0.0"
                } else {
                    "127.0.0.1"
                },
                "Inbound",
            )?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::Mihomo);
        let bin = bin.ok_or_else(|| {
            AppError::Core("mihomo binary not found; download it on the Settings core tab".into())
        })?;

        // GEOSITE/GEOIP rules hard-fail the core when the geodata files are
        // missing (mihomo's own auto-download dials through the not-yet-started
        // proxies) — ensure them first: staged → bundled → direct download.
        crate::core::ensure_mihomo_geodata(app_data_dir, resource_dir, None)?;

        // Reuse the persisted clash_api secret (same policy as sing-box).
        let secret = store
            .settings
            .clash_api_secret
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(generate_api_secret);
        let mut built = build_mihomo_config(&nodes, &build_options(store, secret.clone()))?;
        let mut diagnostic_config: serde_json::Value = serde_yaml::from_str(&built.yaml)
            .map_err(|error| AppError::Config(format!("解析生成的 Mihomo 配置失败: {error}")))?;
        let service_diag_port = prepare_service_diagnostics(&mut diagnostic_config, true);
        if service_diag_port.is_none() {
            built.yaml = serde_yaml::to_string(&diagnostic_config).map_err(|error| {
                AppError::Config(format!("写入生成的 Mihomo 配置失败: {error}"))
            })?;
        }
        let mut service_auxiliary_ports: Vec<u16> = store
            .settings
            .extra_inbounds
            .iter()
            .map(|item| item.port)
            .collect();
        service_auxiliary_ports.extend(service_diag_port);
        let config_path = write_active_yaml_config(app_data_dir, &built.yaml)?;
        store.settings.clash_api_secret = Some(secret.clone());
        // Mirror the selected node onto the store when the persisted pick is
        // absent or incompatible (the generator falls back likewise), so the
        // UI and config agree and switching stays on a usable node.
        let needs_pick = store
            .settings
            .current_node_id
            .as_deref()
            .map(|id| {
                nodes
                    .iter()
                    .find(|n| n.id == id)
                    .is_some_and(|n| !CoreKind::Mihomo.supports_node(n))
            })
            .unwrap_or(true);
        if needs_pick {
            if let Some(first) = nodes.iter().find(|n| CoreKind::Mihomo.supports_node(n)) {
                store.settings.current_node_id = Some(first.id.clone());
            }
        }

        let log_dir = app_data_dir.join("logs");
        let elevated = store.settings.tun_enabled;
        self.core.start_with_ports(
            CoreKind::Mihomo,
            &bin,
            &config_path,
            &log_dir,
            store.settings.mixed_port,
            Some(store.settings.api_port),
            &service_auxiliary_ports,
            elevated,
            resource_dir,
        )?;
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());

        // The generated config sets `unified-delay`, so the API's answer is
        // already the warm request. Custom mihomo profiles stay unmarked:
        // whether they set it is not known.
        let api = ClashApi::new("127.0.0.1", store.settings.api_port, &secret)
            .with_service_diagnostics(service_diag_port.is_some())
            .with_unified_delay(UnifiedDelay::Core);
        let max_wait = if elevated {
            Duration::from_secs(10)
        } else {
            Duration::from_secs(6)
        };
        let wait_started = Instant::now();
        let mut ok = false;
        let mut api_seen_ok = false;
        while wait_started.elapsed() < max_wait {
            if api.health_ok() {
                api_seen_ok = true;
                // Same gate as sing-box: report running only once the mixed
                // inbound actually accepts connections.
                if dial_mixed_ok(store.settings.mixed_port) {
                    ok = true;
                    break;
                }
            }
            std::thread::sleep(std::time::Duration::from_millis(200));
            self.core.poll();
            if !self.core.is_running() {
                break;
            }
        }
        if !ok {
            let log_hint = self
                .core
                .last_error()
                .map(|s| s.to_string())
                .or_else(|| {
                    self.core
                        .log_path()
                        .and_then(|log| std::fs::read(log).ok())
                        .and_then(|b| {
                            let s = String::from_utf8_lossy(&b);
                            let tail: String = s
                                .chars()
                                .rev()
                                .take(1200)
                                .collect::<String>()
                                .chars()
                                .rev()
                                .collect();
                            let cleaned = tail.replace('\0', "");
                            if cleaned.trim().is_empty() {
                                None
                            } else {
                                Some(cleaned)
                            }
                        })
                })
                .unwrap_or_default();
            let _ = self.core.stop();
            let what = crate::core::manager::map_core_startup_hint(&readiness_failure_detail(
                "mihomo",
                api_seen_ok,
                store.settings.mixed_port,
                store.settings.api_port,
            ));
            let detail = if log_hint.is_empty() {
                what
            } else {
                format!("{what}\n--- log ---\n{log_hint}")
            };
            return Err(AppError::Core(detail));
        }
        self.api = Some(api);
        self.xray_metrics = None;
        self.core_started_at = Some(now_unix_secs());

        if enable_system_proxy {
            let _ = self.set_system_proxy(store, true);
        }

        Ok(self.status(store))
    }

    fn start_custom_proxy(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        profile_id: &str,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        let (_name, content, kind) = store
            .subscriptions
            .iter()
            .find(|s| s.id == profile_id)
            .and_then(|s| match &s.source {
                SubscriptionSource::Custom { content, kind } => {
                    Some((s.name.clone(), content.clone(), *kind))
                }
                _ => None,
            })
            .ok_or_else(|| AppError::Core("selected custom config profile was not found".into()))?;

        match kind {
            CustomConfigKind::Singbox => self.start_custom_singbox(
                app_data_dir,
                resource_dir,
                store,
                profile_id,
                &content,
                enable_system_proxy,
            ),
            CustomConfigKind::Mihomo => self.start_custom_mihomo(
                app_data_dir,
                resource_dir,
                store,
                profile_id,
                &content,
                enable_system_proxy,
            ),
            CustomConfigKind::Xray => self.start_custom_xray(
                app_data_dir,
                resource_dir,
                store,
                profile_id,
                &content,
                enable_system_proxy,
            ),
        }
    }

    /// Launch a complete sing-box JSON as-is (config re-validated here so a
    /// hand-edited store cannot inject a broken document).
    #[allow(clippy::too_many_arguments)]
    fn start_custom_singbox(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        profile_id: &str,
        content: &str,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        crate::subscription::validate_complete_singbox_config(content)?;
        let insight = inspect_singbox_config(content);
        let config_path =
            write_custom_config(app_data_dir, profile_id, content, CustomConfigKind::Singbox)?;

        if let Some(port) = insight.inbound_port {
            ensure_listen_port_available(port, "Inbound")?;
        }
        if let Some(port) = insight.clash_api_port {
            ensure_listen_port_available(port, "Clash API")?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::SingBox);
        let bin = bin.ok_or_else(|| AppError::Core("sing-box binary not found".into()))?;

        // Custom profiles may contain a Naive outbound that is not represented
        // by the generated node list. Repair the DLL opportunistically; the
        // core can still start for profiles that do not use Naive.
        #[cfg(target_os = "windows")]
        if let Err(error) = crate::core::ensure_libcronet(app_data_dir, resource_dir) {
            crate::app_log::warn("core_assets", format!("sing-box libcronet: {error}"));
        }

        let log_dir = app_data_dir.join("logs");
        let elevated = insight.has_tun;
        self.core.start_with_ports(
            CoreKind::SingBox,
            &bin,
            &config_path,
            &log_dir,
            insight.inbound_port.unwrap_or(0),
            insight.clash_api_port,
            &[],
            elevated,
            resource_dir,
        )?;
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());
        self.custom_inbound_port = insight.inbound_port;
        self.custom_has_clash_api = insight.has_clash_api();
        self.custom_has_tun = insight.has_tun;

        if insight.has_clash_api() {
            let host = insight.clash_api_host.as_deref().unwrap_or("127.0.0.1");
            let port = insight.clash_api_port.unwrap_or(9090);
            let secret = insight.clash_api_secret.clone().unwrap_or_default();
            let api = ClashApi::new(host, port, &secret);
            let (ok, _) = self.wait_clash_api_ready(elevated, &api, insight.inbound_port);
            if !ok {
                let log_hint = self.core_startup_log_hint();
                let _ = self.core.stop();
                let detail = if log_hint.trim().is_empty() {
                    format!("sing-box started but clash_api not responding at {host}:{port}")
                } else {
                    format!(
                        "sing-box started but clash_api not responding at {host}:{port}\n--- log ---\n{log_hint}"
                    )
                };
                return Err(AppError::Core(
                    crate::core::manager::map_slow_tun_start_hint(&detail),
                ));
            }
            self.api = Some(api);
            store.settings.clash_api_secret = if secret.is_empty() {
                None
            } else {
                Some(secret)
            };
        } else {
            self.api = None;
            self.wait_custom_process_alive("sing-box")?;
        }
        self.core_started_at = Some(now_unix_secs());

        if enable_system_proxy {
            if insight.inbound_port.is_some() {
                if let Err(error) = self.set_system_proxy(store, true) {
                    let _ = self.core.stop();
                    self.api = None;
                    self.core_started_at = None;
                    return Err(error);
                }
            }
        }

        Ok(self.status(store))
    }

    /// Launch a complete mihomo (Clash YAML) config as-is. External
    /// controller (Clash API) is honored when present — hot switching and
    /// connection monitoring work exactly like a generated mihomo config.
    #[allow(clippy::too_many_arguments)]
    fn start_custom_mihomo(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        profile_id: &str,
        content: &str,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        crate::subscription::validate_custom_mihomo_config(content)?;
        let insight = inspect_mihomo_config(content);
        let config_path =
            write_custom_config(app_data_dir, profile_id, content, CustomConfigKind::Mihomo)?;

        if let Some(port) = insight.inbound_port {
            ensure_listen_port_available(port, "Inbound")?;
        }
        if let Some(port) = insight.clash_api_port {
            ensure_listen_port_available(port, "Clash API")?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::Mihomo);
        let bin = bin.ok_or_else(|| {
            AppError::Core("mihomo binary not found; download it on the Settings core tab".into())
        })?;

        // GEOSITE/GEOIP rules hard-fail when geodata is missing (mihomo's own
        // download dials through the not-yet-started proxies) — same policy
        // as the generated mihomo path. The custom config sits at
        // `config/custom-<id>.yaml`, so `mihomo_home_args` derives the shared
        // `<data>/mihomo` home this geodata lands in.
        crate::core::ensure_mihomo_geodata(app_data_dir, resource_dir, None)?;

        let log_dir = app_data_dir.join("logs");
        let elevated = insight.has_tun;
        self.core.start_with_ports(
            CoreKind::Mihomo,
            &bin,
            &config_path,
            &log_dir,
            insight.inbound_port.unwrap_or(0),
            insight.clash_api_port,
            &[],
            elevated,
            resource_dir,
        )?;
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());
        self.custom_inbound_port = insight.inbound_port;
        self.custom_has_clash_api = insight.has_clash_api();
        self.custom_has_tun = insight.has_tun;

        if insight.has_clash_api() {
            let host = insight.clash_api_host.as_deref().unwrap_or("127.0.0.1");
            let port = insight.clash_api_port.unwrap_or(9090);
            let secret = insight.clash_api_secret.clone().unwrap_or_default();
            let api = ClashApi::new(host, port, &secret);
            let (ok, _) = self.wait_clash_api_ready(elevated, &api, insight.inbound_port);
            if !ok {
                let log_hint = self.core_startup_log_hint();
                let _ = self.core.stop();
                let detail = if log_hint.is_empty() {
                    format!("mihomo started but clash_api not responding at {host}:{port}")
                } else {
                    format!(
                        "mihomo started but clash_api not responding at {host}:{port}\n--- log ---\n{log_hint}"
                    )
                };
                return Err(AppError::Core(detail));
            }
            self.api = Some(api);
            store.settings.clash_api_secret = if secret.is_empty() {
                None
            } else {
                Some(secret)
            };
        } else {
            self.api = None;
            self.wait_custom_process_alive("mihomo")?;
        }
        self.core_started_at = Some(now_unix_secs());

        if enable_system_proxy {
            if insight.inbound_port.is_some() {
                if let Err(error) = self.set_system_proxy(store, true) {
                    let _ = self.core.stop();
                    self.api = None;
                    self.core_started_at = None;
                    return Err(error);
                }
            }
        }

        Ok(self.status(store))
    }

    /// Launch a complete Xray JSON as-is. Stock Xray configs carry no
    /// Clash-compatible REST API — readiness is process-alive only, and
    /// traffic/connection panels stay empty (same as generated Xray mode).
    #[allow(clippy::too_many_arguments)]
    fn start_custom_xray(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
        profile_id: &str,
        content: &str,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        crate::subscription::validate_custom_xray_config(content)?;
        let insight = inspect_xray_config(content);
        let config_path =
            write_custom_config(app_data_dir, profile_id, content, CustomConfigKind::Xray)?;

        if let Some(port) = insight.inbound_port {
            ensure_listen_port_available(port, "Inbound")?;
        }

        let (bin, _src) = resolve_core_bin(app_data_dir, resource_dir, CoreKind::Xray);
        let bin = bin.ok_or_else(|| {
            AppError::Core("Xray binary not found; download it on the Settings core tab".into())
        })?;

        // geosite:/geoip: matchers (and the tun adapter on Windows) resolve
        // through asset files next to the binary.
        crate::core::ensure_geodata(app_data_dir, resource_dir, None)?;
        #[cfg(target_os = "windows")]
        if insight.has_tun {
            crate::core::ensure_wintun(app_data_dir, resource_dir, None)?;
        }

        let log_dir = app_data_dir.join("logs");
        let elevated = insight.has_tun;
        self.core.start_with_ports(
            CoreKind::Xray,
            &bin,
            &config_path,
            &log_dir,
            insight.inbound_port.unwrap_or(0),
            None,
            &[],
            elevated,
            resource_dir,
        )?;
        self.last_config_path = Some(config_path.clone());
        self.last_binary_path = Some(bin.clone());
        self.custom_inbound_port = insight.inbound_port;
        self.custom_has_clash_api = false;
        self.custom_has_tun = insight.has_tun;

        self.api = None;
        self.xray_metrics = None;
        self.wait_custom_process_alive("Xray")?;
        self.core_started_at = Some(now_unix_secs());

        if enable_system_proxy {
            if insight.inbound_port.is_some() {
                if let Err(error) = self.set_system_proxy(store, true) {
                    let _ = self.core.stop();
                    self.api = None;
                    self.core_started_at = None;
                    return Err(error);
                }
            }
        }

        Ok(self.status(store))
    }

    /// Readiness for custom configs without a control API: the process must
    /// stay alive briefly (config errors exit within the first moments; the
    /// manager's pre-start check already rejected outright-invalid files).
    fn wait_custom_process_alive(&mut self, label: &str) -> AppResult<()> {
        let wait_started = Instant::now();
        let mut stable_since: Option<Instant> = None;
        while wait_started.elapsed() < Duration::from_secs(4) {
            self.core.poll();
            if self.core.is_running() {
                let since = stable_since.get_or_insert_with(Instant::now);
                if since.elapsed() >= Duration::from_millis(500) {
                    return Ok(());
                }
            } else {
                stable_since = None;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let log_hint = self.core_startup_log_hint();
        Err(AppError::Core(format!(
            "{label} failed to stay running{hint}",
            hint = if log_hint.is_empty() {
                String::new()
            } else {
                format!(": {log_hint}")
            }
        )))
    }

    /// Toggle system HTTP(S)/SOCKS proxy independently of core running state.
    pub fn set_system_proxy(&mut self, store: &AppStore, enabled: bool) -> AppResult<ProxyStatus> {
        self.core.poll();
        if enabled == self.system_proxy_on {
            if enabled {
                let port = if store.settings.runtime_source().is_custom() {
                    self.custom_inbound_port.ok_or_else(|| {
                        AppError::Core(
                            "当前自定义配置没有 mixed/http 入站，无法刷新系统代理".into(),
                        )
                    })?
                } else {
                    store.settings.mixed_port
                };
                self.system_proxy.refresh("127.0.0.1", port)?;
            }
            return Ok(self.status(store));
        }
        if enabled {
            let port = if store.settings.runtime_source().is_custom() {
                self.custom_inbound_port.ok_or_else(|| {
                    AppError::Core(
                        "当前自定义配置没有可用的 HTTP 代理入站（mixed/http），无法开启系统代理"
                            .into(),
                    )
                })?
            } else {
                store.settings.mixed_port
            };
            let snap = self.system_proxy.enable("127.0.0.1", port)?;
            self.proxy_snapshot = Some(snap);
            self.system_proxy_on = true;
        } else {
            // Only clear the in-memory state after the operating-system proxy
            // was actually restored. Otherwise the UI would report success
            // while the machine can still be pointing at our local port.
            self.system_proxy.disable(self.proxy_snapshot.as_ref())?;
            self.system_proxy_on = false;
            self.proxy_snapshot = None;
        }
        Ok(self.status(store))
    }

    /// Stop only the managed sing-box process.
    ///
    fn clear_live_connections(&mut self) {
        if self.live_connections.is_empty() {
            return;
        }
        self.live_revision = self.live_revision.saturating_add(1);
        let revision = self.live_revision;
        for id in self.live_connection_keys.drain(..) {
            self.live_item_revisions.remove(&id);
            self.live_removals.push_back((revision, id));
        }
        self.live_connections.clear();
        while self.live_removals.len() > MAX_LIVE_REMOVAL_HISTORY {
            if let Some((removed_revision, _)) = self.live_removals.pop_front() {
                self.live_diff_floor = removed_revision;
            }
        }
    }

    /// Internal restarts deliberately use this path so the saved/effective
    /// system-proxy state survives the short process replacement. A user
    /// initiated stop must use `stop_proxy`, which restores the OS first.
    fn stop_core(&mut self, _store: &AppStore) -> AppResult<()> {
        #[cfg(all(windows, feature = "flutter-preview"))]
        {
            self.preview_subscription_proxy = None;
        }
        if let Some(api) = self.api.take() {
            api.deactivate();
        }
        if let Some(metrics) = self.xray_metrics.take() {
            metrics.deactivate();
        }
        // Sidecars first: the main core's delegated outbounds point at their
        // ports, so tear the dependent processes down before the ingress.
        // Soft-fail — a sticky sidecar must not block stopping the proxy;
        // the next start's begin-with-stop cleans it up again.
        self.stop_all_sidecars();
        self.core.stop()?;
        // `CoreManager::stop` waits for the process we actually own. Never
        // force-kill arbitrary listeners here: an empty/test runtime has no
        // ownership proof and could otherwise terminate another running app
        // instance (or an unrelated process using the configured ports).
        //
        // Process-exited and socket-released are not the same instant, so
        // also wait for the ports it held to actually clear. Without this,
        // `restart_core` immediately re-launching the (possibly different)
        // core can lose a bind race against the outgoing process's still-
        // draining listener — the new core then fails with "address already
        // in use" even though the old one just stopped cleanly.
        self.core.await_owned_ports_released();
        self.core_started_at = None;
        self.clear_live_connections();
        Ok(())
    }

    pub fn stop_proxy(&mut self, store: &AppStore) -> AppResult<ProxyStatus> {
        // Restore the OS proxy before releasing the local listener. If this
        // fails, keep the core alive: stopping it would strand the machine on
        // a dead 127.0.0.1 proxy and appear as a system-wide network outage.
        if self.system_proxy_on {
            self.system_proxy.disable(self.proxy_snapshot.as_ref())?;
            self.system_proxy_on = false;
            self.proxy_snapshot = None;
        }
        self.stop_core(store)?;
        // keep request_history across stop so user can review
        Ok(self.status(store))
    }

    pub fn restart_core(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        store: &mut AppStore,
    ) -> AppResult<ProxyStatus> {
        // Validate the selected core before touching the old working process.
        crate::core_selection::prepare_selected_core(app_data_dir, resource_dir, store)?;
        let sys = self.system_proxy_on;
        self.stop_core(store)?;
        self.start_proxy(app_data_dir, resource_dir, store, sys)
    }

    /// Full cleanup on app exit: system proxy off and stop the managed core.
    /// Returns true when no owned OS proxy remains and the ownership marker
    /// can be cleared safely.
    pub fn shutdown(&mut self) -> bool {
        let proxy_cleared = if self.system_proxy_on {
            match self.system_proxy.disable(self.proxy_snapshot.as_ref()) {
                Ok(()) => {
                    self.system_proxy_on = false;
                    self.proxy_snapshot = None;
                    true
                }
                Err(error) => {
                    crate::app_log::error(
                        "system_proxy",
                        format!("shutdown restore failed: {error}"),
                    );
                    false
                }
            }
        } else {
            true
        };
        if let Some(api) = self.api.take() {
            api.deactivate();
        }
        if let Some(metrics) = self.xray_metrics.take() {
            metrics.deactivate();
        }
        self.core.force_shutdown();
        for sc in &mut self.sidecars {
            sc.manager.force_shutdown();
            sc.ports.clear();
        }
        self.clear_live_connections();
        self.traffic_prev = None;
        self.traffic_speed = (0, 0);
        self.traffic_accounting.reset();
        proxy_cleared
    }
}

impl Default for Runtime {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(all(windows, feature = "flutter-preview"))]
fn select_preview_subscription_port(
    config: &mut serde_json::Value,
    unavailable: &HashSet<u16>,
) -> AppResult<u16> {
    use crate::config::SUBSCRIPTION_PROXY_INBOUND_TAG;
    use serde_json::Value;
    use std::net::TcpListener;

    let inbounds = config["inbounds"]
        .as_array_mut()
        .ok_or_else(|| AppError::Config("缺少 sing-box 入站列表".into()))?;
    let index = inbounds
        .iter()
        .position(|entry| {
            entry.get("tag").and_then(Value::as_str) == Some(SUBSCRIPTION_PROXY_INBOUND_TAG)
        })
        .ok_or_else(|| AppError::Config("缺少订阅代理入站".into()))?;
    let port_of = |entry: &Value| {
        entry
            .get("listen_port")
            .and_then(Value::as_u64)
            .and_then(|port| u16::try_from(port).ok())
    };
    let mut reserved = unavailable.clone();
    reserved.extend(inbounds.iter().enumerate().filter_map(|(i, entry)| {
        if i == index {
            None
        } else {
            port_of(entry)
        }
    }));
    if let Some(port) = port_of(&inbounds[index]) {
        if port != 0 && !reserved.contains(&port) && CoreManager::is_port_free(port) {
            return Ok(port);
        }
    }

    // Ask Windows for an available TCP port. The actual listener belongs to
    // sing-box; if another process binds it first, startup can retry this lane.
    for _ in 0..16 {
        let socket = TcpListener::bind(("127.0.0.1", 0))?;
        let port = socket.local_addr()?.port();
        if !reserved.contains(&port) {
            inbounds[index]["listen_port"] = port.into();
            return Ok(port);
        }
    }
    Err(AppError::Core("无法为订阅代理分配可用的本机端口".into()))
}

#[cfg(all(test, windows, feature = "flutter-preview"))]
#[test]
fn preview_subscription_port_rewrites_only_its_listener() {
    use serde_json::json;
    use std::net::TcpListener;

    let occupied = TcpListener::bind(("127.0.0.1", 0)).unwrap();
    let preferred = occupied.local_addr().unwrap().port();
    let mut config = json!({"inbounds": [
        {"tag":"mixed-in", "listen_port":2080},
        {"tag":"subscription-in", "listen":"127.0.0.1", "listen_port":preferred},
        {"tag":"probe-in", "listen_port":26488}
    ]});
    let mut reserved = HashSet::from([2090, 26487]);
    let port = select_preview_subscription_port(&mut config, &reserved).unwrap();
    assert!(![preferred, 2080, 2090, 26487, 26488].contains(&port));
    assert_eq!(config["inbounds"][1]["listen_port"], port);
    assert_eq!(config["inbounds"][1]["listen"], "127.0.0.1");
    assert_eq!(config["inbounds"][0]["listen_port"], 2080);
    assert_eq!(config["inbounds"][2]["listen_port"], 26488);

    reserved.insert(port);
    let retry = select_preview_subscription_port(&mut config, &reserved).unwrap();
    assert_ne!(retry, port);
}

/// 仅处理应用生成的配置。诊断是可选能力，端口冲突时去掉完整诊断通道，
/// 保留业务入站、分流规则和用户选择；不让辅助检查阻止代理启动。
/// 生产调用使用回环 TCP 绑定检查，Windows 的进程枚举无法提供监听状态。
fn prepare_service_diagnostics(config: &mut serde_json::Value, mihomo: bool) -> Option<u16> {
    use crate::config::{SERVICE_DIAG_INBOUND_TAG, SERVICE_DIAG_SELECTOR_TAG};
    use serde_json::Value;
    let (inbounds, tag_key, port_key, outbounds) = if mihomo {
        ("listeners", "name", "port", "proxy-groups")
    } else {
        ("inbounds", "tag", "listen_port", "outbounds")
    };
    let port = config
        .get(inbounds)?
        .as_array()?
        .iter()
        .find(|item| item.get(tag_key).and_then(Value::as_str) == Some(SERVICE_DIAG_INBOUND_TAG))?
        .get(port_key)?
        .as_u64()
        .and_then(|port| u16::try_from(port).ok())?;
    if CoreManager::is_port_free(port) {
        return Some(port);
    }
    if let Some(items) = config.get_mut(inbounds).and_then(Value::as_array_mut) {
        items.retain(|item| {
            item.get(tag_key).and_then(Value::as_str) != Some(SERVICE_DIAG_INBOUND_TAG)
        });
    }
    if let Some(items) = config.get_mut(outbounds).and_then(Value::as_array_mut) {
        items.retain(|item| {
            item.get(tag_key).and_then(Value::as_str) != Some(SERVICE_DIAG_SELECTOR_TAG)
        });
    }
    if !mihomo {
        if let Some(rules) = config
            .pointer_mut("/route/rules")
            .and_then(Value::as_array_mut)
        {
            rules.retain(|rule| {
                rule.get("outbound").and_then(Value::as_str) != Some(SERVICE_DIAG_SELECTOR_TAG)
            });
        }
    }
    None
}

#[cfg(test)]
mod service_diagnostic_port_tests {
    use super::prepare_service_diagnostics;
    use serde_json::json;
    use std::net::TcpListener;

    #[test]
    fn optional_singbox_port_conflict_preserves_business_config() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut config = json!({"inbounds":[{"tag":"mixed-in","listen_port":2080},
            {"tag":"service-diag-in","listen_port":port}],
            "outbounds":[{"tag":"proxy"},{"tag":"service-diag"},{"tag":"direct"}],
            "route":{"rules":[{"outbound":"service-diag"},{"outbound":"proxy"}],"final":"proxy"}});
        assert_eq!(prepare_service_diagnostics(&mut config, false), None);
        assert_eq!(
            config["inbounds"],
            json!([{"tag":"mixed-in","listen_port":2080}])
        );
        assert_eq!(
            config["outbounds"],
            json!([{"tag":"proxy"},{"tag":"direct"}])
        );
        assert_eq!(
            config["route"],
            json!({"rules":[{"outbound":"proxy"}],"final":"proxy"})
        );
        assert_eq!(listener.local_addr().unwrap().port(), port);
    }

    #[test]
    fn optional_mihomo_port_conflict_preserves_business_groups_and_rules() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut config = json!({"mixed-port":2080,"listeners":[{"name":"user","port":2081},
            {"name":"service-diag-in","port":port}],
            "proxy-groups":[{"name":"proxy","proxies":["node-a"]},{"name":"service-diag"}],
            "rules":["MATCH,proxy"]});
        assert_eq!(prepare_service_diagnostics(&mut config, true), None);
        assert_eq!(config["listeners"], json!([{"name":"user","port":2081}]));
        assert_eq!(
            config["proxy-groups"],
            json!([{"name":"proxy","proxies":["node-a"]}])
        );
        assert_eq!(config["rules"], json!(["MATCH,proxy"]));
        assert_eq!(config["mixed-port"], 2080);
        assert_eq!(listener.local_addr().unwrap().port(), port);
    }
}

fn ensure_listen_port_available(port: u16, label: &str) -> AppResult<()> {
    ensure_listen_port_available_on(port, "127.0.0.1", label)
}

/// `allow_lan` changes the bind target for mixed and extra inbounds. Only
/// reject a visible listener; do not probe-bind here because a stale
/// root-owned TUN listener may be invisible to the current process and would
/// otherwise make the app reject a restart before the core can clean it up.
fn ensure_listen_port_available_on(port: u16, host: &str, label: &str) -> AppResult<()> {
    if CoreManager::has_port_listener(port) {
        return Err(AppError::Core(format!(
            "{label} 端口 {host}:{port} 已被其他程序占用，请关闭冲突程序或修改端口"
        )));
    }
    Ok(())
}

/// True once the local mixed inbound actually accepts TCP connections.
/// Complements the Clash-API/metrics health probes: a core that exited (or
/// never bound its inbound — e.g. TUN creation denied) fails those too, but
/// readiness claims must not rest on the control port alone. This dial is
/// what "running" ultimately promises the user: their apps can connect.
fn dial_mixed_ok(port: u16) -> bool {
    std::net::TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(350),
    )
    .is_ok()
}

/// Failure text when the post-spawn readiness window expires. Distinguishes
/// "control API never answered" (core likely dead or wedged) from "API
/// answered but the mixed inbound never listened" (alive but user traffic
/// has nowhere to go) — the exact misleading-running class this window
/// exists to catch.
fn readiness_failure_detail(
    core_label: &str,
    api_seen_ok: bool,
    mixed_port: u16,
    api_port: u16,
) -> String {
    if api_seen_ok {
        format!(
            "{core_label} 控制接口已应答，但本地代理入站始终未在 127.0.0.1:{mixed_port} 监听（代理端口不可用），已停止内核"
        )
    } else {
        format!("{core_label} started but clash_api not responding at 127.0.0.1:{api_port}")
    }
}

/// Shared BuildOptions for both generators (sing-box and Xray). The api
/// secret is only consumed by the sing-box clash_api; Xray ignores it.
pub(crate) fn build_options(store: &AppStore, api_secret: String) -> BuildOptions {
    BuildOptions {
        mixed_port: store.settings.mixed_port,
        allow_lan: store.settings.allow_lan,
        api_port: store.settings.api_port,
        extra_inbounds: store.settings.extra_inbounds.clone(),
        api_secret,
        current_node_id: store.settings.current_node_id.clone(),
        log_level: "info".into(),
        rules: store.enabled_rules_sorted(),
        rule_sets: store.enabled_rule_sets(),
        mihomo_configs: store.enabled_clash_configs(),
        node_subscriptions: store.enabled_node_subscriptions(),
        tun_enabled: store.settings.tun_enabled,
        tun_stack: store.settings.tun_stack.clone(),
        dns: store.dns.clone(),
        outbound_mode: store.settings.outbound_mode,
        route_final: store.settings.route_final.clone(),
        auto_select: store.settings.auto_select,
        probe_url: store.settings.probe_url.clone(),
        find_process: store.settings.find_process,
        tun_ipv6: store.settings.tun_ipv6_enabled,
        block_quic: store.settings.block_quic,
        bypass_lan: store.settings.bypass_lan,
        direct_ip_strategy: store.settings.direct_ip_strategy,
        tun_interface_name: None,
        sidecar: None,
        probe: None,
        tls_fragment_singbox: store.settings.tls_fragment_singbox,
        tls_fragment_xray: store.settings.tls_fragment_xray,
    }
}

/// Port for this start's probe lane (`config::ProbeLane`): one the OS hands
/// out as free right now, as long as this start configures no other listener
/// on it. Those are free at this moment too — the previous core has been
/// stopped — so without the exclusion the OS could well pick the mixed port.
fn pick_probe_port(settings: &crate::domain::AppSettings, sidecar: Option<&SidecarPlan>) -> u16 {
    let mut taken = vec![
        settings.mixed_port,
        settings.api_port,
        DIAG_INBOUND_PORT,
        subscription_proxy_port(
            settings.mixed_port,
            settings.api_port,
            &settings.extra_inbounds,
        ),
    ];
    if let Some(diag) = service_diag_port(
        settings.mixed_port,
        settings.api_port,
        &settings.extra_inbounds,
    ) {
        taken.push(diag);
    }
    taken.extend(settings.extra_inbounds.iter().map(|inbound| inbound.port));
    if let Some(plan) = sidecar {
        taken.extend(plan.ports.iter().map(|entry| entry.port));
    }
    for _ in 0..8 {
        let Ok(probe) = std::net::TcpListener::bind("127.0.0.1:0") else {
            break;
        };
        let Ok(address) = probe.local_addr() else {
            continue;
        };
        let port = address.port();
        drop(probe);
        if !taken.contains(&port) {
            return port;
        }
    }
    if !taken.contains(&PROBE_FALLBACK_PORT) {
        return PROBE_FALLBACK_PORT;
    }
    (PROBE_FALLBACK_PORT..=u16::MAX)
        .find(|port| !taken.contains(port))
        .unwrap_or(PROBE_FALLBACK_PORT)
}

/// Delegated nodes per sidecar plan cap this high; the rest stay native.
/// Not a functional limit — each delegated node costs one sing-box socks
/// outbound, one Xray inbound/outbound pair and one loopback port, all cheap
/// — it only guards against pathological stores (five-figure subscriptions)
/// where config size and startup time would degrade for everyone.
const SIDECAR_MAX_NODES: usize = 1024;

/// Compute which enabled nodes delegate to a companion sidecar process
/// (Xray or mihomo, per `settings.protocol_cores` pinning) and which
/// loopback port each one gets. `None` = no sidecar (fully native sing-box
/// config):
/// - sidecar disabled in settings, or core_type/runtime_source is not the
///   generated sing-box path (mihomo/Xray main modes never delegate);
/// - no enabled node qualifies (protocol not pinned to a sidecar core, the
///   target sidecar can't speak the exact protocol/transport combination,
///   pinned by a chain hop, WireGuard endpoint, or above
///   [`SIDECAR_MAX_NODES`]).
///
/// Nodes dropped from the plan silently fall back to their native sing-box
/// outbound (they keep the same tag either way), with a warn log each.
/// Ports share one continuous index space (`sidecar_port + i` over all
/// candidates regardless of target core), so the two sidecar processes can
/// never claim the same port.
pub(crate) fn compute_sidecar_plan(
    settings: &crate::domain::AppSettings,
    chains: &[crate::domain::ProxyChain],
    nodes: &[ProxyNode],
) -> Option<SidecarPlan> {
    compute_sidecar_plan_impl(settings, chains, nodes, true)
}

fn compute_sidecar_plan_impl(
    settings: &crate::domain::AppSettings,
    chains: &[crate::domain::ProxyChain],
    nodes: &[ProxyNode],
    log_skips: bool,
) -> Option<SidecarPlan> {
    if !settings.multi_core_enabled {
        return None;
    }
    if CoreKind::parse(&settings.core_type) != CoreKind::SingBox
        || settings.runtime_source().is_custom()
    {
        return None;
    }
    // Only entries pinned to a sidecar core delegate — one companion
    // process per target kind (Xray, mihomo). Unknown core values parse
    // back to SingBox and are skipped.
    let mut wanted: std::collections::HashMap<&str, CoreKind> = std::collections::HashMap::new();
    for e in &settings.protocol_cores {
        let kind = CoreKind::parse(&e.core);
        if kind == CoreKind::SingBox {
            continue;
        }
        wanted.entry(e.protocol.as_str()).or_insert(kind);
    }
    if wanted.is_empty() && settings.node_core_overrides.is_empty() {
        return None;
    }
    // Chain hop pins keep native semantics (v1): a detour chain that routed
    // through a loopback socks hop would technically work, but the hop dial
    // direction gets confusing to reason about and to diagnose.
    let chain_node_ids: std::collections::HashSet<&str> = chains
        .iter()
        .flat_map(|c| c.hops.iter())
        .filter_map(|h| match h {
            ChainHop::Node { node_id } => Some(node_id.as_str()),
            ChainHop::Pool { .. } => None,
        })
        .collect();

    let base = settings.sidecar_port;
    // Ports the main config (or the app) already owns — claiming one would
    // only surface as a sidecar bind FATAL after the main core is up, so
    // such nodes stay native instead.
    let mut reserved: std::collections::HashSet<u16> = std::collections::HashSet::new();
    reserved.insert(settings.mixed_port);
    reserved.insert(settings.api_port);
    reserved.insert(crate::config::DIAG_INBOUND_PORT);
    reserved.extend(crate::config::service_diag_port(
        settings.mixed_port,
        settings.api_port,
        &settings.extra_inbounds,
    ));
    for inb in &settings.extra_inbounds {
        reserved.insert(inb.port);
    }

    let mut ports: Vec<crate::config::SidecarPort> = Vec::new();
    // Sidecar ports are base + i over *candidate* nodes, not delegated ones:
    // skipping a reserved port must not stall (or shift) the range.
    let mut next_index: u32 = 0;
    for node in nodes {
        // Delegation follows ONLY the user's per-protocol pinning — no
        // per-transport special cases. Nodes the main core can't serve
        // natively (xhttp / masque under sing-box) are filtered at config
        // generation with a logged reason unless their protocol is pinned
        // to a sidecar here.
        let target = settings
            .node_core_overrides
            .get(&node.id)
            .and_then(|raw| crate::core_selection::strict_core(raw))
            .or_else(|| wanted.get(node.protocol.as_str()).copied());
        let Some(target) = target else {
            continue;
        };
        if target == CoreKind::SingBox {
            continue;
        }
        if node.protocol == Protocol::WireGuard {
            continue;
        }
        if chain_node_ids.contains(node.id.as_str()) {
            continue;
        }
        let mut effective = if matches!(node.protocol, Protocol::Hysteria2 | Protocol::Tuic) {
            vec![node.clone()]
        } else {
            Vec::new()
        };
        if !effective.is_empty() {
            apply_udp_node_compatibility(&mut effective, settings.udp_tls_compat);
        }
        if target
            .native_node_unsupported_reason(effective.first().unwrap_or(node))
            .is_some()
        {
            if log_skips {
                crate::app_log::warn(
                    "sidecar",
                    format!(
                        "节点「{}」的协议组合 {} 不支持，保持原生出站",
                        node.name,
                        target.as_str()
                    ),
                );
            }
            continue;
        }
        let Some(delta) = u16::try_from(next_index).ok() else {
            if log_skips {
                crate::app_log::warn("sidecar", "委托端口超出 u16 范围，提前截断委托计划");
            }
            break;
        };
        let Some(port) = base.checked_add(delta) else {
            if log_skips {
                crate::app_log::warn("sidecar", "委托端口超出 u16 范围，提前截断委托计划");
            }
            break;
        };
        next_index += 1;
        if reserved.contains(&port) {
            if log_skips {
                crate::app_log::warn(
                    "sidecar",
                    format!("候选端口 {port} 与主配置监听端口冲突，该节点保持原生出站"),
                );
            }
            continue;
        }
        ports.push(crate::config::SidecarPort {
            node_id: node.id.clone(),
            port,
            kind: target,
        });
        if ports.len() >= SIDECAR_MAX_NODES {
            if log_skips {
                crate::app_log::warn(
                    "sidecar",
                    format!("委托节点超过 {SIDECAR_MAX_NODES} 个上限，其余保持 sing-box 原生出站"),
                );
            }
            break;
        }
    }
    if ports.is_empty() {
        None
    } else {
        Some(SidecarPlan { ports })
    }
}

/// Actual delegated membership, not merely protocol candidacy. Use the same
/// port reservations, chain exclusions and limits as configuration generation.
pub(crate) fn delegated_node_ids(
    settings: &crate::domain::AppSettings,
    chains: &[crate::domain::ProxyChain],
    nodes: &[ProxyNode],
) -> std::collections::HashSet<String> {
    compute_sidecar_plan_impl(settings, chains, nodes, false)
        .map(|plan| plan.ports.into_iter().map(|entry| entry.node_id).collect())
        .unwrap_or_default()
}

/// macOS-only: find a `utunN` index with no existing interface, for Xray's
/// TUN inbound (see `BuildOptions::tun_interface_name`). Falls back to
/// `utun9` (matching the error message's own example) if `ifconfig` itself
/// is unavailable — Xray still fails clearly if that happens to collide.
#[cfg(target_os = "macos")]
fn pick_free_darwin_utun_name() -> String {
    let existing: std::collections::HashSet<u32> = std::process::Command::new("ifconfig")
        .arg("-l")
        .output()
        .map(|out| String::from_utf8_lossy(&out.stdout).into_owned())
        .unwrap_or_default()
        .split_whitespace()
        .filter_map(|name| name.strip_prefix("utun"))
        .filter_map(|n| n.parse().ok())
        .collect();
    (0..1000)
        .find(|n| !existing.contains(n))
        .map(|n| format!("utun{n}"))
        .unwrap_or_else(|| "utun9".into())
}

fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Identify both quick proxy-path deaths and zero-byte dial timeouts. The
/// latter often live around five seconds, so the historical three-second-only
/// heuristic could never feed them into smart switching.
fn request_looks_failed(duration_ms: i64, upload: u64, download: u64) -> bool {
    if upload >= 1024 || download >= 1024 {
        return false;
    }
    duration_ms <= 3_000 || (upload == 0 && download == 0 && duration_ms <= 15_000)
}

fn passive_stats_from_samples(samples: &[(i64, bool, String)]) -> PassiveNodeStats {
    let mut all_dests = HashSet::new();
    let mut suspicious_dests = HashSet::new();
    let mut suspicious = 0u32;
    for (_, is_suspicious, dest) in samples {
        all_dests.insert(dest.as_str());
        if *is_suspicious {
            suspicious = suspicious.saturating_add(1);
            suspicious_dests.insert(dest.as_str());
        }
    }

    let mut consecutive_recent_sus = 0u32;
    for (_, is_suspicious, _) in samples.iter().rev() {
        if *is_suspicious {
            consecutive_recent_sus = consecutive_recent_sus.saturating_add(1);
        } else {
            break;
        }
    }

    PassiveNodeStats {
        total: samples.len() as u32,
        suspicious,
        dests: all_dests.len() as u32,
        sus_dests: suspicious_dests.len() as u32,
        consecutive_recent_sus,
    }
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Stable history key: prefer clash id; fall back so empty ids still accumulate.
fn connection_history_key(c: &ConnectionInfo) -> String {
    if !c.id.trim().is_empty() {
        return c.id.clone();
    }
    format!(
        "{}|{}|{}|{}|{}",
        c.network, c.destination, c.source, c.process, c.start
    )
}

/// Resolved node display info for a connection: human node name + owning
/// subscription name (e.g. "新加坡01" / "机场A").
struct NodeInfo {
    name: String,
    subscription: String,
}

/// Map outbound tag → resolved display info, using only enabled subscriptions.
fn node_tag_info_map(store: &AppStore) -> HashMap<String, NodeInfo> {
    let enabled: std::collections::HashSet<_> = store
        .subscriptions
        .iter()
        .filter(|s| s.enabled)
        .map(|s| s.id.as_str())
        .collect();
    // subscription id → name
    let sub_name: HashMap<&str, &str> = store
        .subscriptions
        .iter()
        .map(|s| (s.id.as_str(), s.name.as_str()))
        .collect();
    store
        .nodes
        .iter()
        .filter(|n| enabled.contains(n.subscription_id.as_str()))
        .map(|n| {
            let info = NodeInfo {
                name: n.node.name.clone(),
                subscription: sub_name
                    .get(n.subscription_id.as_str())
                    .map(|s| s.to_string())
                    .unwrap_or_default(),
            };
            (outbound_tag(&n.node), info)
        })
        .collect()
}

/// UI-facing connection / request row.
#[derive(Debug, Clone, Serialize)]
pub struct ConnectionView {
    pub id: String,
    pub destination: String,
    pub host: String,
    pub network: String,
    pub conn_type: String,
    /// Raw tag or chain leaf
    pub node_tag: String,
    /// Human node name when known
    pub node_name: String,
    /// Owning subscription name (for tooltip: 订阅配置名 + 节点名称)
    #[serde(default)]
    pub subscription_name: String,
    pub chains: Vec<String>,
    pub chains_display: String,
    pub rule: String,
    pub rule_payload: String,
    pub process: String,
    pub source: String,
    pub upload: u64,
    pub download: u64,
    pub start: String,
    pub first_seen: Option<i64>,
    pub last_seen: Option<i64>,
    pub closed: bool,
    pub closed_at: Option<i64>,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct LiveConnectionBatch {
    pub rows: Vec<ConnectionView>,
    pub removed_ids: Vec<String>,
    /// Full id order. Omitted (`None`) when the id set is unchanged since the
    /// client's `order_revision` — clients then merge `rows` in place.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub order_ids: Option<Vec<String>>,
    /// Bumps only on membership changes; pass it back on the next poll.
    pub order_revision: u64,
    pub revision: u64,
    pub unchanged: bool,
    pub full: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct RequestBatch {
    pub entries: Vec<ConnectionView>,
    pub cursor: u64,
}

impl ConnectionView {
    fn from_info(c: &ConnectionInfo, tag_info: &HashMap<String, NodeInfo>) -> Self {
        let info = tag_info.get(&c.node);
        let node_name = info
            .map(|i| i.name.clone())
            .unwrap_or_else(|| c.node.clone());
        let subscription_name = info.map(|i| i.subscription.clone()).unwrap_or_default();
        let chains_display = c.chains.join(" → ");
        Self {
            id: connection_history_key(c),
            destination: c.destination.clone(),
            host: c.host.clone(),
            network: c.network.clone(),
            conn_type: c.conn_type.clone(),
            node_tag: c.node.clone(),
            node_name,
            subscription_name,
            chains: c.chains.clone(),
            chains_display,
            rule: format_rule(&c.rule, &c.rule_payload),
            rule_payload: c.rule_payload.clone(),
            process: c.process.clone(),
            source: c.source.clone(),
            upload: c.upload,
            download: c.download,
            start: c.start.clone(),
            first_seen: None,
            last_seen: None,
            closed: false,
            closed_at: None,
        }
    }

    fn from_record(r: &RequestRecord, tag_info: &HashMap<String, NodeInfo>) -> Self {
        let info = tag_info.get(&r.node);
        let node_name = info
            .map(|i| i.name.clone())
            .unwrap_or_else(|| r.node.clone());
        let subscription_name = info.map(|i| i.subscription.clone()).unwrap_or_default();
        Self {
            id: r.id.clone(),
            destination: r.destination.clone(),
            host: r.host.clone(),
            network: r.network.clone(),
            conn_type: r.conn_type.clone(),
            node_tag: r.node.clone(),
            node_name,
            subscription_name,
            chains: r.chains.clone(),
            chains_display: r.chains.join(" → "),
            rule: format_rule(&r.rule, &r.rule_payload),
            rule_payload: r.rule_payload.clone(),
            process: r.process.clone(),
            source: r.source.clone(),
            upload: r.upload,
            download: r.download,
            start: String::new(),
            first_seen: Some(r.first_seen),
            last_seen: Some(r.last_seen),
            closed: r.closed,
            closed_at: r.closed_at,
        }
    }
}

fn format_rule(rule: &str, payload: &str) -> String {
    if rule.is_empty() && payload.is_empty() {
        return "—".into();
    }
    if payload.is_empty() {
        return rule.to_string();
    }
    if rule.is_empty() {
        return payload.to_string();
    }
    format!("{rule}({payload})")
}

#[cfg(test)]
mod traffic_status_tests {
    use super::*;
    use crate::traffic_stats::TrafficBytes;

    fn totals(up: u64, down: u64) -> TrafficTotals {
        TrafficTotals {
            upload_total: up,
            download_total: down,
            connections: 0,
        }
    }

    #[test]
    fn classified_metrics_reach_status_without_changing_proxy_settings() {
        let store = AppStore::default();
        let mut runtime = Runtime::new();
        runtime.reset_traffic_session(true);
        runtime.apply_metrics_snapshot(
            totals(60, 600),
            ClassifiedTotals {
                proxy: TrafficBytes {
                    upload: 30,
                    download: 300,
                },
                direct: TrafficBytes {
                    upload: 20,
                    download: 200,
                },
                unclassified: TrafficBytes {
                    upload: 10,
                    download: 100,
                },
            },
        );
        let status = runtime.status(&store);
        assert_eq!(status.traffic_breakdown.source, "outbound");
        assert_eq!(status.traffic_breakdown.proxy.download_total, 300);
        assert_eq!(status.traffic_breakdown.direct.download_total, 200);
        assert_eq!(status.traffic_breakdown.unclassified.download_total, 100);
        assert_eq!(status.download_total, 600);
        assert!(!status.running);
        assert!(!runtime.system_proxy_on);
        assert!(runtime.proxy_snapshot.is_none());
        assert_eq!(status.download_speed, 0);
        assert_eq!(status.traffic_breakdown.proxy.download_speed, 0);
    }

    #[test]
    fn session_reset_clears_all_counters_and_custom_source_stays_unknown() {
        let store = AppStore::default();
        let mut runtime = Runtime::new();
        runtime.reset_traffic_session(true);
        runtime.apply_metrics_snapshot(
            totals(10, 100),
            ClassifiedTotals {
                proxy: TrafficBytes {
                    upload: 10,
                    download: 100,
                },
                ..Default::default()
            },
        );
        runtime.reset_traffic_session(false);
        let status = runtime.status(&store);
        assert_eq!(status.download_total, 0);
        assert_eq!(status.traffic_breakdown.proxy.download_total, 0);
        assert_eq!(status.traffic_breakdown.source, "unavailable");
        runtime.apply_metrics_snapshot(
            totals(20, 200),
            ClassifiedTotals {
                proxy: TrafficBytes {
                    upload: 20,
                    download: 200,
                },
                ..Default::default()
            },
        );
        let status = runtime.status(&store);
        assert_eq!(status.traffic_breakdown.unclassified.download_total, 200);
        assert_eq!(status.traffic_breakdown.proxy.download_total, 0);
    }

    #[test]
    fn closed_connections_and_trimmed_history_keep_classified_cumulative_bytes() {
        let store = AppStore::default();
        let mut runtime = Runtime::new();
        runtime.reset_traffic_session(true);
        let snap = crate::api::parse_connections_json(r#"{"uploadTotal":10,"downloadTotal":100,"connections":[{"id":"sample","upload":10,"download":100,"chains":["node-fixture","proxy"],"metadata":{"network":"tcp","host":"example.test","destinationPort":"443"}}]}"#).unwrap();
        runtime.apply_snapshot(snap);
        runtime.apply_snapshot(crate::api::ConnectionsSnapshot {
            upload_total: 12,
            download_total: 120,
            connections: Vec::new(),
        });
        runtime.request_by_id.clear();
        runtime.request_order.clear();
        let status = runtime.status(&store);
        assert_eq!(status.traffic_breakdown.source, "connections");
        assert_eq!(status.traffic_breakdown.proxy.download_total, 100);
        assert_eq!(status.traffic_breakdown.unclassified.download_total, 20);
        assert_eq!(status.download_total, 120);
    }

    #[test]
    fn backwards_global_counters_reset_both_aggregate_rates() {
        let mut runtime = Runtime::new();
        let at = Instant::now();
        runtime.record_traffic_totals(totals(100, 100), at);
        runtime.record_traffic_totals(totals(110, 120), at + Duration::from_secs(1));
        assert_eq!(runtime.traffic_speed, (10, 20));
        runtime.record_traffic_totals(totals(5, 130), at + Duration::from_secs(2));
        assert_eq!(runtime.traffic_speed, (0, 0));
    }
}

#[cfg(test)]
mod clash_api_secret_tests {
    use super::*;

    #[test]
    fn missing_secret_is_generated_and_persisted() {
        let mut store = AppStore::default();
        store.settings.clash_api_secret = None;
        let secret = resolve_clash_api_secret(&mut store);
        assert!(!secret.is_empty());
        assert_eq!(store.settings.clash_api_secret, Some(secret));
    }

    #[test]
    fn stored_secret_is_reused_across_restarts() {
        // Regenerating on every restart would silently break any external
        // tool that saved the previous secret.
        let mut store = AppStore::default();
        store.settings.clash_api_secret = Some("kept-secret".into());
        let secret = resolve_clash_api_secret(&mut store);
        assert_eq!(secret, "kept-secret");
    }
}

#[cfg(test)]
mod probe_port_tests {
    use super::*;

    // The lane's port must not be one this start configures elsewhere. The
    // mixed port in particular is free at pick time — the previous core is
    // stopped — so the OS can hand it out, and it has to be skipped.
    #[test]
    fn probe_port_skips_every_listener_of_the_start() {
        let mut store = AppStore::default();
        store.settings.mixed_port = 2080;
        store.settings.api_port = 19090;
        store
            .settings
            .extra_inbounds
            .push(crate::domain::ExtraInbound {
                id: "extra-1".into(),
                kind: "mixed".into(),
                port: 2081,
                allow_lan: false,
            });
        let plan = SidecarPlan {
            ports: vec![crate::config::SidecarPort {
                node_id: "n1".into(),
                port: 20890,
                kind: CoreKind::Xray,
            }],
        };
        let taken = [2080, 19090, 2081, 20890, DIAG_INBOUND_PORT];

        let port = pick_probe_port(&store.settings, Some(&plan));
        assert!(
            !taken.contains(&port),
            "lane port {port} collides with a listener"
        );
        assert_ne!(port, 0);
        assert!(
            std::net::TcpListener::bind(("127.0.0.1", port)).is_ok(),
            "the core has to be able to bind the lane port"
        );

        let bare = pick_probe_port(&store.settings, None);
        assert!(
            !taken[..3].contains(&bare),
            "lane port {bare} collides with a listener"
        );
    }
}

#[cfg(test)]
mod sidecar_plan_tests {
    use super::*;
    use crate::domain::{ProtocolConfig, ProxyChain, TlsConfig, Transport};

    fn node(id: &str, protocol: Protocol) -> ProxyNode {
        let config = match protocol {
            Protocol::Vless => ProtocolConfig::Vless {
                uuid: "uuid-1".into(),
                flow: None,
                packet_encoding: "xudp".into(),
            },
            Protocol::Masque => ProtocolConfig::Masque {
                private_key: "priv".into(),
                public_key: "pub".into(),
                ip: None,
                ipv6: None,
                mtu: None,
                network: None,
                congestion_controller: None,
            },
            _ => ProtocolConfig::Shadowsocks {
                method: "aes-256-gcm".into(),
                password: "pw".into(),
                plugin: None,
                plugin_opts: None,
                shadow_tls: None,
            },
        };
        ProxyNode {
            id: id.into(),
            name: format!("n-{id}"),
            protocol,
            server: "example.com".into(),
            port: 443,
            tls: None,
            transport: None,
            udp: Some(true),
            config,
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        }
    }

    fn sidecar_store() -> AppStore {
        let mut store = AppStore::default();
        store.settings.multi_core_enabled = true;
        store.settings.protocol_cores = vec![crate::domain::ProtocolCoreItem {
            protocol: "vless".into(),
            core: "xray".into(),
        }];
        store.settings.sidecar_port = 20890;
        store
    }

    fn sp(node_id: &str, port: u16, kind: CoreKind) -> crate::config::SidecarPort {
        crate::config::SidecarPort {
            node_id: node_id.into(),
            port,
            kind,
        }
    }

    fn unknown_node(id: &str) -> ProxyNode {
        let mut n = node(id, Protocol::Unknown);
        n.config = ProtocolConfig::Unknown;
        n.raw = Some("type: openvpn\nserver: o.example.com\nport: 1194\nca: xxx".into());
        n
    }

    #[test]
    fn unknown_raw_nodes_delegate_only_when_enabled_and_pinned() {
        let mut store = sidecar_store();
        let nodes = vec![unknown_node("ov1")];
        assert!(delegated_node_ids(&store.settings, &store.chains, &nodes).is_empty());
        store
            .settings
            .protocol_cores
            .push(crate::domain::ProtocolCoreItem {
                protocol: "unknown".into(),
                core: "mihomo".into(),
            });
        assert!(delegated_node_ids(&store.settings, &store.chains, &nodes).contains("ov1"));
        let mut rawless = nodes[0].clone();
        rawless.raw = None;
        assert!(delegated_node_ids(&store.settings, &[], &[rawless]).is_empty());
        store.settings.multi_core_enabled = false;
        assert!(delegated_node_ids(&store.settings, &[], &nodes).is_empty());
        store.settings.multi_core_enabled = true;
        store.settings.core_type = "xray".into();
        assert!(delegated_node_ids(&store.settings, &[], &nodes).is_empty());
        store.settings.core_type = "singbox".into();
        store
            .settings
            .set_runtime_source(crate::domain::RuntimeSource::Singbox {
                id: "custom".into(),
            });
        assert!(delegated_node_ids(&store.settings, &[], &nodes).is_empty());
    }

    #[test]
    fn delegated_membership_respects_ports_chains_and_capacity() {
        let mut store = sidecar_store();
        store.settings.protocol_cores = vec![crate::domain::ProtocolCoreItem {
            protocol: "unknown".into(),
            core: "mihomo".into(),
        }];
        let nodes: Vec<_> = (0..(SIDECAR_MAX_NODES + 5))
            .map(|i| unknown_node(&format!("ov{i}")))
            .collect();
        store.settings.api_port = store.settings.sidecar_port;
        let ids = delegated_node_ids(&store.settings, &[], &nodes);
        assert!(!ids.contains("ov0"), "reserved port must not be admitted");
        assert_eq!(ids.len(), SIDECAR_MAX_NODES);
        assert!(
            !ids.contains(&nodes.last().unwrap().id),
            "capacity overflow must not be admitted"
        );
        store.settings.api_port = 19090;
        let chains = vec![ProxyChain::new(
            "chain",
            vec![
                ChainHop::Node {
                    node_id: "ov0".into(),
                },
                ChainHop::Node {
                    node_id: "ov1".into(),
                },
            ],
        )];
        let ids = delegated_node_ids(&store.settings, &chains, &nodes);
        assert!(!ids.contains("ov0"));
        assert!(!ids.contains("ov1"));
        assert!(ids.contains("ov2"));
    }

    #[test]
    fn disabled_or_non_singbox_core_yields_no_plan() {
        let mut store = sidecar_store();
        let nodes = vec![node("n1", Protocol::Vless)];
        store.settings.multi_core_enabled = false;
        assert!(compute_sidecar_plan(&store.settings, &store.chains, &nodes).is_none());

        store.settings.multi_core_enabled = true;
        store.settings.core_type = "xray".into();
        assert!(compute_sidecar_plan(&store.settings, &store.chains, &nodes).is_none());
    }

    #[test]
    fn only_delegated_protocols_get_ports_in_input_order() {
        let store = sidecar_store();
        let nodes = vec![
            node("ss1", Protocol::Shadowsocks),
            node("vl1", Protocol::Vless),
            node("vl2", Protocol::Vless),
        ];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(
            plan.ports,
            vec![
                sp("vl1", 20890, CoreKind::Xray),
                sp("vl2", 20891, CoreKind::Xray)
            ]
        );
    }

    #[test]
    fn masque_pins_to_mihomo_sidecar_with_shared_port_space() {
        // Tri-core: vless→Xray + masque→mihomo. One continuous port index
        // over all candidates regardless of target sidecar, so the two
        // processes can never claim the same port.
        let mut store = sidecar_store();
        store
            .settings
            .protocol_cores
            .push(crate::domain::ProtocolCoreItem {
                protocol: "masque".into(),
                core: "mihomo".into(),
            });
        let nodes = vec![
            node("vl1", Protocol::Vless),
            node("mq1", Protocol::Masque),
            node("vl2", Protocol::Vless),
        ];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(
            plan.ports,
            vec![
                sp("vl1", 20890, CoreKind::Xray),
                sp("mq1", 20891, CoreKind::Mihomo),
                sp("vl2", 20892, CoreKind::Xray),
            ]
        );
        assert_eq!(plan.used_kinds(), vec![CoreKind::Xray, CoreKind::Mihomo]);
        assert_eq!(plan.entries_for(CoreKind::Mihomo).len(), 1);
    }

    #[test]
    fn hysteria2_pins_to_mihomo_sidecar() {
        // Delegation targets follow the per-protocol pin, not protocol
        // seniority: hy2 (natively sing-box-capable) routes through the
        // mihomo sidecar exactly like masque when pinned there.
        let mut store = sidecar_store();
        store
            .settings
            .protocol_cores
            .push(crate::domain::ProtocolCoreItem {
                protocol: "hysteria2".into(),
                core: "mihomo".into(),
            });
        let nodes = vec![
            node("vl1", Protocol::Vless),
            node("hy1", Protocol::Hysteria2),
        ];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(
            plan.ports,
            vec![
                sp("vl1", 20890, CoreKind::Xray),
                sp("hy1", 20891, CoreKind::Mihomo),
            ]
        );
    }

    #[test]
    fn xray_unsupported_combo_falls_back_to_native() {
        // REALITY over ws is exactly the combination CoreKind::Xray rejects —
        // the plan must drop it (native sing-box outbound) rather than emit a
        // sidecar inbound the Xray config can't map.
        let store = sidecar_store();
        let mut n = node("vl", Protocol::Vless);
        n.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("sni.example.com".into()),
            insecure: None,
            alpn: None,
            utls_fingerprint: None,
            reality_public_key: Some("pbk".into()),
            reality_short_id: Some("abcd".into()),
        });
        n.transport = Some(Transport::Ws {
            path: None,
            headers: None,
            max_early_data: None,
        });
        assert!(compute_sidecar_plan(&store.settings, &store.chains, &[n]).is_none());
    }

    #[test]
    fn chain_pinned_nodes_stay_native() {
        let mut store = sidecar_store();
        store.chains = vec![ProxyChain::new(
            "链",
            vec![
                ChainHop::Node {
                    node_id: "vl1".into(),
                },
                ChainHop::Node {
                    node_id: "ss1".into(),
                },
            ],
        )];
        let nodes = vec![
            node("ss1", Protocol::Shadowsocks),
            node("vl1", Protocol::Vless),
            node("vl2", Protocol::Vless),
        ];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(plan.ports, vec![sp("vl2", 20890, CoreKind::Xray)]);
    }

    #[test]
    fn plan_caps_at_max_nodes() {
        let store = sidecar_store();
        let nodes: Vec<ProxyNode> = (0..(SIDECAR_MAX_NODES + 5))
            .map(|i| node(&format!("n{i}"), Protocol::Vless))
            .collect();
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(plan.ports.len(), SIDECAR_MAX_NODES);
    }

    #[test]
    fn xhttp_nodes_follow_the_protocol_pin_only() {
        // No per-transport special cases: an xhttp node delegates exactly
        // when its PROTOCOL is pinned to Xray. vless is pinned here (goes to
        // the sidecar); shadowsocks is not (stays native — and since
        // sing-box can't speak xhttp, generation filters that node out).
        let store = sidecar_store();
        let mut vl_xhttp = node("vl1", Protocol::Vless);
        vl_xhttp.transport = Some(crate::domain::Transport::Xhttp {
            path: None,
            host: None,
            mode: None,
            extra: None,
        });
        let mut ss_xhttp = node("ss1", Protocol::Shadowsocks);
        ss_xhttp.transport = Some(crate::domain::Transport::Xhttp {
            path: None,
            host: None,
            mode: None,
            extra: None,
        });
        let nodes = vec![vl_xhttp, ss_xhttp];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(plan.ports, vec![sp("vl1", 20890, CoreKind::Xray)]);
    }

    #[test]
    fn reserved_ports_are_skipped_without_stalling_the_range() {
        // The second candidate port (base+1) collides with the Clash API
        // port: that node stays native, later nodes keep their own indexes —
        // the range must not shift, stall, or reuse the reserved port.
        let mut store = sidecar_store(); // base 20890
        store.settings.api_port = 20891;
        store.settings.extra_inbounds = vec![crate::domain::ExtraInbound {
            id: "x".into(),
            kind: "mixed".into(),
            port: 20894,
            allow_lan: false,
        }];
        let nodes = vec![
            node("vl1", Protocol::Vless),
            node("vl2", Protocol::Vless),
            node("vl3", Protocol::Vless),
            node("vl4", Protocol::Vless),
            node("vl5", Protocol::Vless),
        ];
        let plan = compute_sidecar_plan(&store.settings, &store.chains, &nodes).expect("plan");
        assert_eq!(
            plan.ports,
            vec![
                sp("vl1", 20890, CoreKind::Xray),
                // 20891 = api port → vl2 native
                sp("vl3", 20892, CoreKind::Xray),
                sp("vl4", 20893, CoreKind::Xray),
                // 20894 = extra inbound → vl5 native
            ]
        );
    }
}

#[cfg(test)]
mod stop_behavior_tests {
    use super::*;
    use crate::proxy::{SystemProxy, SystemProxySnapshot};
    use std::sync::{Arc, Mutex};

    struct RecordingSystemProxy {
        disabled: Arc<Mutex<usize>>,
        fail_disable: bool,
    }

    impl SystemProxy for RecordingSystemProxy {
        fn enable(&self, _host: &str, _port: u16) -> AppResult<SystemProxySnapshot> {
            Ok(SystemProxySnapshot {
                detail: "test".into(),
            })
        }

        fn disable(&self, _snapshot: Option<&SystemProxySnapshot>) -> AppResult<()> {
            *self.disabled.lock().expect("disabled counter") += 1;
            if self.fail_disable {
                Err(AppError::Core("restore failed".into()))
            } else {
                Ok(())
            }
        }

        fn detect_owned(&self, _host: &str, _port: u16) -> AppResult<Option<SystemProxySnapshot>> {
            Ok(None)
        }
    }

    fn runtime_with_system_proxy(fail_disable: bool) -> (Runtime, Arc<Mutex<usize>>) {
        let disabled = Arc::new(Mutex::new(0));
        let mut runtime = Runtime::new();
        runtime.system_proxy = Box::new(RecordingSystemProxy {
            disabled: Arc::clone(&disabled),
            fail_disable,
        });
        runtime.system_proxy_on = true;
        runtime.proxy_snapshot = Some(SystemProxySnapshot {
            detail: "previous system proxy".into(),
        });
        (runtime, disabled)
    }

    fn closed_record(id: &str, history_seq: u64, host: &str) -> RequestRecord {
        RequestRecord {
            id: id.into(),
            history_seq,
            destination: format!("{host}:443"),
            host: host.into(),
            network: "tcp".into(),
            conn_type: "http".into(),
            node: "proxy".into(),
            chains: Vec::new(),
            rule: String::new(),
            rule_payload: String::new(),
            process: String::new(),
            source: String::new(),
            upload: 10,
            download: 10,
            first_seen: 1_000,
            last_seen: 1_100,
            closed: true,
            closed_at: Some(1_100),
        }
    }

    #[test]
    fn request_incremental_cursor_pages_without_skipping() {
        let store = AppStore::default();
        let mut runtime = Runtime::new();
        runtime.journal_seq = 3;
        for (id, seq, host) in [
            ("one", 1, "match.example"),
            ("two", 2, "other.example"),
            ("three", 3, "match.example"),
        ] {
            runtime
                .request_by_id
                .insert(id.into(), closed_record(id, seq, host));
        }

        let first = runtime.request_history(&store, None, Some(1), Some(0));
        assert_eq!(first.entries.len(), 1);
        assert_eq!(first.cursor, 1);
        let second = runtime.request_history(&store, None, Some(1), Some(first.cursor));
        assert_eq!(second.entries.len(), 1);
        assert_eq!(second.cursor, 2);

        let filtered = runtime.request_history(&store, Some("match"), Some(10), Some(1));
        assert_eq!(filtered.entries.len(), 1);
        assert_eq!(filtered.entries[0].id, "three");
        assert_eq!(filtered.cursor, 3);
    }

    #[test]
    fn user_stop_restores_system_proxy_before_reporting_stopped() {
        let store = AppStore::default();
        let (mut runtime, disabled) = runtime_with_system_proxy(false);

        let status = runtime.stop_proxy(&store).expect("stop proxy");

        assert_eq!(*disabled.lock().expect("disabled counter"), 1);
        assert!(!runtime.system_proxy_on);
        assert!(runtime.proxy_snapshot.is_none());
        assert!(!status.system_proxy);
        assert!(!status.running);
    }

    #[test]
    fn user_stop_does_not_clear_state_when_system_proxy_restore_fails() {
        let store = AppStore::default();
        let (mut runtime, disabled) = runtime_with_system_proxy(true);

        let error = runtime.stop_proxy(&store).expect_err("restore must fail");

        assert!(error.to_string().contains("restore failed"));
        assert_eq!(*disabled.lock().expect("disabled counter"), 1);
        assert!(runtime.system_proxy_on);
        assert!(runtime.proxy_snapshot.is_some());
    }

    #[test]
    fn shutdown_reports_whether_system_proxy_was_cleared() {
        let (mut successful, _) = runtime_with_system_proxy(false);
        assert!(successful.shutdown());
        assert!(!successful.system_proxy_on);

        let (mut failed, _) = runtime_with_system_proxy(true);
        assert!(!failed.shutdown());
        assert!(failed.system_proxy_on);
        assert!(failed.proxy_snapshot.is_some());
    }

    #[test]
    fn status_never_waits_for_clash_api_network_io() {
        let store = AppStore::default();
        let mut runtime = Runtime::new();
        runtime.api = Some(ClashApi::new("192.0.2.1", 9, "unreachable"));

        let started = Instant::now();
        let _ = runtime.status(&store);

        assert!(
            started.elapsed() < Duration::from_millis(100),
            "status must remain a memory-only operation"
        );
    }

    #[test]
    fn dial_mixed_ok_reflects_whatever_listens_on_loopback() {
        // A live listener must dial OK...
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        assert!(dial_mixed_ok(port));

        // ...and a free port must not. Reserve one then release it so we
        // don't race into a port some other process happens to occupy.
        let probe = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let free = probe.local_addr().unwrap().port();
        drop(probe);
        assert!(!dial_mixed_ok(free));
    }

    #[test]
    fn readiness_failure_detail_distinguishes_api_vs_inbound() {
        // API never answered → control-plane wording.
        assert!(readiness_failure_detail("sing-box", false, 2080, 19090)
            .contains("clash_api not responding at 127.0.0.1:19090"));
        // API answered but the inbound never listened → the misleading-running
        // class: the message must name the dead proxy port.
        let msg = readiness_failure_detail("sing-box", true, 2080, 19090);
        assert!(msg.contains("127.0.0.1:2080"));
        assert!(!msg.contains("not responding"));
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn stop_then_start_accepts_the_same_ports() {
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let mut holder = std::process::Command::new("/usr/bin/nc")
            .args(["-l", "127.0.0.1", &port.to_string()])
            .spawn()
            .unwrap();
        for _ in 0..20 {
            if CoreManager::has_port_listener(port) {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(ensure_listen_port_available(port, "test").is_err());

        let mut store = AppStore::default();
        store.settings.mixed_port = port;
        store.settings.api_port = 0;
        let mut runtime = Runtime::new();
        let api = ClashApi::new("127.0.0.1", port, "test");
        runtime.api = Some(api.clone());
        runtime.stop_proxy(&store).unwrap();
        let restart_allowed = ensure_listen_port_available(port, "test").is_ok();
        let _ = holder.kill();
        let _ = holder.wait();

        assert!(restart_allowed, "stop must allow an immediate restart");
        assert!(!api.is_active(), "stop must cancel Clash API clients");
    }
}

/// Cross-platform protocol tests (the `tests` module above is macOS-only
/// because of the /usr/bin/nc listener).
#[cfg(test)]
mod live_batch_tests {
    use super::*;

    #[test]
    fn live_batch_skips_order_ids_until_membership_changes() {
        let conn = |id: &str, up: u64| ConnectionInfo {
            id: id.into(),
            destination: format!("{id}.example:443"),
            host: format!("{id}.example"),
            destination_ip: "1.2.3.4".into(),
            destination_port: "443".into(),
            network: "tcp".into(),
            conn_type: String::new(),
            source: "127.0.0.1:1".into(),
            process: String::new(),
            chains: vec![],
            node: String::new(),
            rule: String::new(),
            rule_payload: String::new(),
            upload: up,
            download: 0,
            start: String::new(),
        };

        let mut runtime = Runtime::new();
        let store = AppStore::default();
        runtime.ingest_connections(vec![conn("a", 1), conn("b", 1)]);

        let first = runtime.live_connection_batch(&store, None, None);
        assert!(first.full && first.order_ids.is_some());
        assert_eq!(first.order_ids.as_ref().map(Vec::len), Some(2));

        // Pure counter update — membership unchanged: order_ids omitted.
        runtime.ingest_connections(vec![conn("a", 5), conn("b", 5)]);
        let delta =
            runtime.live_connection_batch(&store, Some(first.revision), Some(first.order_revision));
        assert!(!delta.unchanged && !delta.full);
        assert!(
            delta.order_ids.is_none(),
            "no membership change → skip order_ids"
        );
        assert_eq!(delta.rows.len(), 2);

        // New id → membership changed → order_ids return and revision bumps.
        runtime.ingest_connections(vec![conn("a", 5), conn("b", 5), conn("c", 1)]);
        let delta2 =
            runtime.live_connection_batch(&store, Some(delta.revision), Some(delta.order_revision));
        assert!(delta2.order_ids.is_some());
        assert_eq!(delta2.order_ids.as_ref().map(Vec::len), Some(3));
        assert!(delta2.order_revision > delta.order_revision);

        // Removal also counts as a membership change.
        runtime.ingest_connections(vec![conn("a", 5), conn("b", 5)]);
        let delta3 = runtime.live_connection_batch(
            &store,
            Some(delta2.revision),
            Some(delta2.order_revision),
        );
        assert!(delta3.order_ids.is_some());
        assert_eq!(delta3.order_ids.as_ref().map(Vec::len), Some(2));
        assert!(!delta3.removed_ids.is_empty());
    }

    #[test]
    fn live_batch_serves_only_the_newest_window_at_tun_scale() {
        // Under TUN the live set is every machine connection (thousands).
        // The served batch must be the newest MAX_LIVE_BATCH_ROWS window —
        // the WebView must never receive an unbounded payload.
        let conn = |id: &str, up: u64| ConnectionInfo {
            id: id.into(),
            destination: format!("{id}.example:443"),
            host: format!("{id}.example"),
            destination_ip: "1.2.3.4".into(),
            destination_port: "443".into(),
            network: "tcp".into(),
            conn_type: String::new(),
            source: "127.0.0.1:1".into(),
            process: String::new(),
            chains: vec![],
            node: String::new(),
            rule: String::new(),
            rule_payload: String::new(),
            upload: up,
            download: 0,
            start: String::new(),
        };

        let mut runtime = Runtime::new();
        let store = AppStore::default();
        let total = MAX_LIVE_BATCH_ROWS + 500;
        runtime.ingest_connections(
            (0..total)
                .map(|i| conn(&format!("c{i:05}"), 0))
                .collect::<Vec<_>>(),
        );

        let batch = runtime.live_connection_batch(&store, None, None);
        assert!(batch.full);
        assert_eq!(batch.rows.len(), MAX_LIVE_BATCH_ROWS);
        let ids = batch.order_ids.expect("full batch carries order_ids");
        assert_eq!(ids.len(), MAX_LIVE_BATCH_ROWS);

        // Newest-wins: the head (oldest) is trimmed off, the tail is intact.
        let oldest = connection_history_key(&conn("c00000", 0));
        let newest = connection_history_key(&conn(&format!("c{:05}", total - 1), 0));
        assert!(!ids.contains(&oldest));
        assert!(ids.contains(&newest));

        // Row/order consistency: every served row is inside the order window
        // (the client merges by id against it).
        for row in &batch.rows {
            assert!(
                ids.contains(&row.id),
                "row {} missing from order_ids",
                row.id
            );
        }
    }
}
