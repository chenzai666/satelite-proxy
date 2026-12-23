use crate::app_log;
use crate::core::manager::CoreState;
use crate::core::CoreKind;
use crate::error::{AppError, AppResult};
use crate::runtime::{ConnectionView, LiveConnectionBatch, ProxyStatus, RequestBatch, Runtime};
use crate::storage::{default_store_path, AppStore};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Mutex, MutexGuard, TryLockError};
use std::time::{Duration, Instant};

const KERNEL_SELECTION_POLL_INTERVAL: Duration = Duration::from_secs(2);
const KERNEL_SELECTION_HTTP_TIMEOUT: Duration = Duration::from_millis(800);
const MAIN_PROXY_GROUP: &str = "proxy";
const MIHOMO_GLOBAL_GROUP: &str = "GLOBAL";

/// Synchronize the generated main selector with the application's persisted
/// node choice. sing-box persists a selector's last `now` in cache.db, which
/// takes precedence over the generated selector `default` on the next start.
/// Always confirm the API result so the UI cannot claim a node is active while
/// the running core still routes through an older cached selection.
fn sync_main_selector(
    api: &crate::api::ClashApi,
    group: &str,
    node_tag: &str,
    close_connections: bool,
    context: &str,
) -> AppResult<bool> {
    let before = api.proxy_group_now_with_timeout(group, KERNEL_SELECTION_HTTP_TIMEOUT)?;
    if before.as_deref() == Some(node_tag) {
        app_log::info(
            "selector",
            format!("{context}: main selector already uses {node_tag}"),
        );
        return Ok(false);
    }

    api.select_proxy(group, node_tag)?;
    let after = api.proxy_group_now_with_timeout(group, KERNEL_SELECTION_HTTP_TIMEOUT)?;
    if after.as_deref() != Some(node_tag) {
        return Err(AppError::Core(format!(
            "{context}: main selector confirmation failed (expected {node_tag}, got {})",
            after.as_deref().unwrap_or("<empty>")
        )));
    }

    if close_connections {
        match api.close_all_connections() {
            Ok(()) => app_log::info(
                "connections",
                format!("{context}: selector changed; stale connections closed"),
            ),
            Err(error) => app_log::warn(
                "connections",
                format!("{context}: selector changed but closing connections failed: {error}"),
            ),
        }
    }
    app_log::info(
        "selector",
        format!("{context}: selector {group} synchronized to {node_tag}"),
    );
    Ok(true)
}

/// Build the one post-start selector operation required for a generated
/// sing-box profile. Kernel auto-select owns `proxy` as a urltest group, so it
/// must keep its own selection and is intentionally excluded.
fn generated_singbox_selector_sync_plan(
    store: &AppStore,
    api: Option<crate::api::ClashApi>,
) -> Option<(crate::api::ClashApi, String, bool)> {
    if crate::core::CoreKind::parse(&store.settings.core_type) != crate::core::CoreKind::SingBox
        || store.settings.runtime_source().is_custom()
        || store.settings.auto_select.is_kernel()
    {
        return None;
    }
    let api = api?;
    let node_id = store.settings.current_node_id.as_deref()?;
    let node = store.find_node(node_id)?;
    Some((
        api,
        crate::config::outbound_tag(node),
        store.settings.close_connections_on_switch,
    ))
}

fn log_proxy_status(action: &str, status: &ProxyStatus) {
    app_log::info(
        "core",
        format!(
            "{action}: running={} state={:?} capture={} outbound={} mixed_port={} auto_select={}",
            status.running,
            status.core_state,
            status.capture_mode,
            status.outbound_mode,
            status.mixed_port,
            status.auto_select
        ),
    );
}

fn should_enable_system_proxy(mode: crate::domain::CaptureMode, core_running: bool) -> bool {
    mode == crate::domain::CaptureMode::System && core_running
}

#[derive(Default)]
struct KernelSelectionPoll {
    in_flight: bool,
    last_started: Option<Instant>,
}

#[derive(Default)]
struct QueryViewCache {
    query: String,
    limit: Option<usize>,
    rows: Vec<ConnectionView>,
    cursor: u64,
}

#[derive(Default)]
struct TrafficViewCache {
    live: Vec<ConnectionView>,
    live_revision: u64,
    live_order_revision: u64,
    requests: QueryViewCache,
    failures: QueryViewCache,
}

fn apply_selected_node(
    settings: &mut crate::domain::AppSettings,
    node_id: String,
    manual: bool,
) -> bool {
    let was_kernel = settings.auto_select.is_kernel();
    settings.current_node_id = Some(node_id);
    if manual {
        settings.auto_select = crate::domain::AutoSelectMode::Off;
        settings.smart_switch = false;
    }
    was_kernel
}

impl KernelSelectionPoll {
    fn try_start(&mut self, now: Instant) -> bool {
        if self.in_flight
            || self.last_started.is_some_and(|last| {
                now.saturating_duration_since(last) < KERNEL_SELECTION_POLL_INTERVAL
            })
        {
            return false;
        }
        self.in_flight = true;
        self.last_started = Some(now);
        true
    }

    fn finish(&mut self) {
        self.in_flight = false;
    }
}

fn prepare_profile_activation(
    app_data: &Path,
    resources: Option<&Path>,
    store: &mut AppStore,
    id: &str,
    was_running: bool,
) -> AppResult<bool> {
    let source_before = store.settings.runtime_source.clone();
    store.activate_subscription(id)?;
    let changed = source_before != store.settings.runtime_source;
    if changed && was_running {
        if store.settings.runtime_source().is_custom() {
            let kind = store
                .subscriptions
                .iter()
                .find_map(|sub| match &sub.source {
                    crate::domain::SubscriptionSource::Custom { kind, .. } if sub.id == id => {
                        Some(CoreKind::parse(kind.as_str()))
                    }
                    _ => None,
                })
                .ok_or_else(|| AppError::NotFound(id.to_string()))?;
            crate::core_selection::ensure_core_present(app_data, resources, kind)?;
        } else {
            if store.enabled_nodes().is_empty() {
                return Err(AppError::Config("该配置没有节点，请先导入节点".into()));
            }
            crate::core_selection::prepare_selected_core(app_data, resources, store)?;
        }
    }
    Ok(changed)
}

#[cfg(test)]
mod core_preference_persistence_tests {
    use super::*;

    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            for relative in ["save-blocker", "data/store.json", "data/store.backup.json"] {
                let path = self.0.join(relative);
                if path.is_file() {
                    let _ = std::fs::remove_file(path);
                }
            }
            for path in [self.0.join("data"), self.0.clone()] {
                if let Err(error) = std::fs::remove_dir(&path) {
                    eprintln!("preference fixture cleanup {}: {error}", path.display());
                }
            }
        }
    }

    fn activation_fixture() -> (AppState, Cleanup) {
        use crate::domain::{CustomConfigKind, Subscription, SubscriptionSource};
        let root = std::env::temp_dir().join(format!(
            "satelite-profile-activation-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let cleanup = Cleanup(root.clone());
        let state = AppState::load(root, None).unwrap();
        state
            .with_store_mut(|store| {
                store.subscriptions.clear();
                store.nodes.clear();
                for (id, source) in [
                    (
                        "empty",
                        SubscriptionSource::Text {
                            content: String::new(),
                        },
                    ),
                    (
                        "custom",
                        SubscriptionSource::Custom {
                            content: "{}".into(),
                            kind: CustomConfigKind::Xray,
                        },
                    ),
                ] {
                    store.subscriptions.push(Subscription {
                        id: id.into(),
                        name: id.into(),
                        source,
                        last_update: 0,
                        node_count: 0,
                        enabled: id == "empty",
                        format: None,
                        skipped_count: 0,
                        via_proxy: false,
                        auto_update: false,
                        auto_update_interval_min: 1440,
                        traffic: None,
                        clash_config: None,
                        user_agent: None,
                    });
                }
                store.settings.runtime_source = "singbox:custom".into();
                Ok(())
            })
            .unwrap();
        (state, cleanup)
    }

    #[test]
    fn activation_during_a_transition_is_rejected_before_persistence() {
        let (state, _cleanup) = activation_fixture();
        let before = std::fs::read(&state.store_path).unwrap();
        let _transition = state.begin_core_transition().unwrap();
        let err = state.activate_subscription("empty", None).unwrap_err();
        assert!(err.to_string().contains("内核正在切换"));
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.runtime_source.clone()))
                .unwrap(),
            "singbox:custom"
        );
        assert_eq!(std::fs::read(&state.store_path).unwrap(), before);
    }

    #[test]
    fn running_activation_preflight_rejects_empty_pool_without_committing() {
        let (state, _cleanup) = activation_fixture();
        let before = std::fs::read(&state.store_path).unwrap();
        let err = state
            .with_store_mut(|store| {
                prepare_profile_activation(&state.app_data_dir, None, store, "empty", true)
            })
            .unwrap_err();
        assert!(err.to_string().contains("没有节点"));
        assert_eq!(std::fs::read(&state.store_path).unwrap(), before);
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.runtime_source.clone()))
                .unwrap(),
            "singbox:custom"
        );
    }

    #[test]
    fn stopped_activation_only_saves_the_source_and_does_not_start_a_core() {
        let (state, _cleanup) = activation_fixture();
        let (_, changed) = state.activate_subscription("empty", None).unwrap();
        assert!(changed);
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.runtime_source.clone()))
                .unwrap(),
            "generated"
        );
        let (_, changed) = state.activate_subscription("custom", None).unwrap();
        assert!(changed);
        assert!(!state.lock_runtime().core.is_running());
        assert!(!state.is_core_transitioning());
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.runtime_source.clone()))
                .unwrap(),
            "singbox:custom"
        );
    }

    #[test]
    fn probe_epoch_detects_completed_round_trip_transactions() {
        let (state, _cleanup) = activation_fixture();
        let (before, original) = state.probe_snapshot().unwrap();
        for _ in 0..2 {
            let transaction = state.begin_core_transition().unwrap();
            assert!(state.probe_snapshot().is_err());
            drop(transaction);
        }
        let (after, current) = state.probe_snapshot().unwrap();
        assert!(after > before);
        assert!(crate::services::network_probe::same_session(
            &original, &current
        ));
    }

    #[test]
    fn probe_snapshot_rejects_busy_runtime_instead_of_using_cache() {
        let (state, _cleanup) = activation_fixture();
        let _runtime = state.lock_runtime();
        assert!(state.probe_snapshot().is_err());
    }

    #[test]
    fn probe_snapshot_rejects_busy_store_instead_of_using_cache() {
        let (state, _cleanup) = activation_fixture();
        let _store = state.lock_store();
        assert!(state.probe_snapshot().is_err());
    }

    #[test]
    fn rejected_or_unsaved_preferences_do_not_replace_committed_memory() {
        let root = std::env::temp_dir().join(format!(
            "satelite-core-preference-save-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _cleanup = Cleanup(root.clone());
        let mut state = AppState::load(root.clone(), None).unwrap();
        let committed = state
            .with_store(|store| Ok(store.settings.clone()))
            .unwrap();
        let original_path = state.store_path.clone();
        let original_disk = std::fs::read(&original_path).ok();
        let rejected: AppResult<()> = state.with_store_mut(|store| {
            store.settings.preferred_core_type = Some("xray".into());
            Err(crate::error::AppError::Config(
                "injected validation rejection".into(),
            ))
        });
        assert!(rejected.is_err());
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.preferred_core_type.clone()))
                .unwrap(),
            committed.preferred_core_type
        );
        std::fs::create_dir_all(&root).unwrap();
        let blocker = root.join("save-blocker");
        std::fs::write(&blocker, b"this is a file, not a directory").unwrap();
        state.store_path = blocker.join("store.json");
        let failed = state.with_store_mut(|store| {
            store
                .settings
                .node_core_overrides
                .insert("fixture".into(), "xray".into());
            Ok(())
        });
        assert!(failed.is_err());
        let failed_try = state
            .try_with_store_mut(|store| {
                store
                    .settings
                    .node_core_overrides
                    .insert("fixture".into(), "mihomo".into());
                Ok(())
            })
            .expect("uncontended try writer");
        assert!(failed_try.is_err());
        let rejected_try: AppResult<()> = state
            .try_with_store_mut(|store| {
                store.settings.preferred_core_type = Some("mihomo".into());
                Err(crate::error::AppError::Config(
                    "injected try rejection".into(),
                ))
            })
            .expect("uncontended try writer");
        assert!(rejected_try.is_err());
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.node_core_overrides.clone()))
                .unwrap(),
            committed.node_core_overrides
        );
        assert!(
            std::fs::read(&original_path).ok() == original_disk,
            "committed file changed after a failed save"
        );
        state.store_path = original_path;
        state
            .with_store_mut(|store| {
                store.settings.preferred_core_type = Some("xray".into());
                Ok(())
            })
            .unwrap();
        assert_eq!(
            state
                .with_store(|s| Ok(s.settings.preferred_core_type.clone()))
                .unwrap()
                .as_deref(),
            Some("xray")
        );
        drop(state);
    }
}

#[cfg(test)]
mod kernel_selection_poll_tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream};
    use std::sync::mpsc;
    use std::sync::Arc;

    fn read_complete_request(socket: &mut TcpStream) -> String {
        let mut request = Vec::new();
        let mut chunk = [0u8; 1024];
        loop {
            let read = socket.read(&mut chunk).expect("read request");
            assert!(read > 0, "request closed before its body completed");
            request.extend_from_slice(&chunk[..read]);

            let Some(header_end) = request.windows(4).position(|w| w == b"\r\n\r\n") else {
                continue;
            };
            let body_start = header_end + 4;
            let headers = String::from_utf8_lossy(&request[..header_end]);
            let content_length = headers
                .lines()
                .filter_map(|line| line.split_once(':'))
                .find(|(name, _)| name.trim().eq_ignore_ascii_case("content-length"))
                .and_then(|(_, value)| value.trim().parse::<usize>().ok())
                .unwrap_or(0);
            if request.len() >= body_start + content_length {
                return String::from_utf8(request).expect("request must be utf-8");
            }
        }
    }

    #[test]
    fn suppresses_concurrent_and_recent_status_polls() {
        let mut poll = KernelSelectionPoll::default();
        let start = Instant::now();
        assert!(poll.try_start(start));
        assert!(!poll.try_start(start + Duration::from_secs(10)));

        poll.finish();
        assert!(!poll.try_start(start + Duration::from_millis(500)));
        assert!(poll.try_start(start + KERNEL_SELECTION_POLL_INTERVAL));
    }

    #[test]
    fn manual_node_selection_disables_every_auto_select_mode() {
        for mode in [
            crate::domain::AutoSelectMode::Smart,
            crate::domain::AutoSelectMode::Kernel,
        ] {
            let mut settings = crate::domain::AppSettings {
                auto_select: mode,
                smart_switch: true,
                ..crate::domain::AppSettings::default()
            };
            let was_kernel = apply_selected_node(&mut settings, "manual-node".into(), true);
            assert_eq!(settings.auto_select, crate::domain::AutoSelectMode::Off);
            assert!(!settings.smart_switch);
            assert_eq!(settings.current_node_id.as_deref(), Some("manual-node"));
            assert_eq!(was_kernel, mode.is_kernel());
        }
    }

    #[test]
    fn xray_manual_selection_of_a_running_core_requests_restart() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-xray-selection-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = AppState::load(test_dir.clone(), None).expect("load test state");
        state
            .with_store_mut(|store| {
                store.upsert_subscription(
                    crate::domain::Subscription {
                        id: "sub".into(),
                        name: "sub".into(),
                        source: crate::domain::SubscriptionSource::Url {
                            url: "https://example.com/sub".into(),
                        },
                        last_update: 1,
                        node_count: 0,
                        enabled: true,
                        format: None,
                        skipped_count: 0,
                        via_proxy: false,
                        auto_update: false,
                        auto_update_interval_min: 1440,
                        traffic: None,
                        clash_config: None,
                        user_agent: None,
                    },
                    vec![crate::domain::ProxyNode {
                        id: "node-a".into(),
                        name: "node-a".into(),
                        protocol: crate::domain::Protocol::Trojan,
                        server: "example.com".into(),
                        port: 443,
                        tls: None,
                        transport: None,
                        udp: None,
                        config: crate::domain::ProtocolConfig::Trojan {
                            password: "x".into(),
                        },
                        source: None,
                        raw: None,
                        latency_ms: None,
                        latency_at: None,
                        server_dns: None,
                    }],
                )?;
                store.settings.core_type = "xray".into();
                Ok(())
            })
            .expect("seed Xray state");
        state
            .lock_runtime()
            .core
            .force_state_for_tests(CoreState::Running);

        let (_, restart_needed, selected_live) = state
            .select_current_node_serialized("node-a", true, true)
            .expect("manual Xray selection must persist");
        assert!(!selected_live);
        assert!(restart_needed);

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn bind_race_detection_retries_only_transient_port_failures() {
        assert!(startup_error_is_bind_race(&AppError::Core(
            "listen tcp 127.0.0.1:2080: bind: Only one usage of each socket address is normally permitted".into()
        )));
        assert!(startup_error_is_bind_race(&AppError::Core(
            "listen tcp 0.0.0.0:7890: bind: address already in use".into()
        )));
        assert!(!startup_error_is_bind_race(&AppError::Core(
            "failed to parse config: unknown field".into()
        )));
        assert!(!startup_error_is_bind_race(&AppError::Core(
            "端口 2080 仍被占用（已尝试结束监听进程）".into()
        )));
    }

    #[test]
    fn system_capture_waits_until_core_is_running() {
        assert!(!should_enable_system_proxy(
            crate::domain::CaptureMode::System,
            false,
        ));
        assert!(should_enable_system_proxy(
            crate::domain::CaptureMode::System,
            true,
        ));
        assert!(!should_enable_system_proxy(
            crate::domain::CaptureMode::Off,
            true,
        ));
        assert!(!should_enable_system_proxy(
            crate::domain::CaptureMode::Tun,
            true,
        ));
    }

    #[test]
    fn selector_sync_overrides_cached_outbound_and_closes_stale_connections() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake selector api");
        let port = listener.local_addr().expect("fake api address").port();
        let server = std::thread::spawn(move || {
            let requests = [
                (
                    "GET /proxies/proxy HTTP/1.1",
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 18\r\nConnection: close\r\n\r\n{\"now\":\"node-old\"}",
                ),
                (
                    "PUT /proxies/proxy HTTP/1.1",
                    "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                ),
                (
                    "GET /proxies/proxy HTTP/1.1",
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 18\r\nConnection: close\r\n\r\n{\"now\":\"node-new\"}",
                ),
                (
                    "DELETE /connections HTTP/1.1",
                    "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                ),
            ];
            for (index, (expected, response)) in requests.into_iter().enumerate() {
                let (mut socket, _) = listener.accept().expect("accept selector request");
                let request = read_complete_request(&mut socket);
                assert!(
                    request.starts_with(expected),
                    "unexpected request: {request}"
                );
                if index == 1 {
                    assert!(request.contains("\"name\":\"node-new\""));
                }
                socket
                    .write_all(response.as_bytes())
                    .expect("write response");
                socket.flush().expect("flush response");
            }
        });

        let api = crate::api::ClashApi::new("127.0.0.1", port, "test");
        assert!(
            sync_main_selector(&api, MAIN_PROXY_GROUP, "node-new", true, "test sync")
                .expect("sync selector")
        );
        server.join().expect("fake api server");
    }

    #[test]
    fn kernel_auto_manual_select_skips_live_put_and_flips_mode() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-kernel-manual-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = AppState::load(test_dir.clone(), None).expect("load test state");
        state
            .with_store_mut(|store| {
                store.upsert_subscription(
                    crate::domain::Subscription {
                        id: "sub".into(),
                        name: "sub".into(),
                        source: crate::domain::SubscriptionSource::Url {
                            url: "https://example.com/sub".into(),
                        },
                        last_update: 1,
                        node_count: 0,
                        enabled: true,
                        format: None,
                        skipped_count: 0,
                        via_proxy: false,
                        auto_update: false,
                        auto_update_interval_min: 1440,
                        traffic: None,
                        clash_config: None,
                        user_agent: None,
                    },
                    vec![crate::domain::ProxyNode {
                        id: "node-a".into(),
                        name: "node-a".into(),
                        protocol: crate::domain::Protocol::Trojan,
                        server: "example.com".into(),
                        port: 443,
                        tls: None,
                        transport: None,
                        udp: None,
                        config: crate::domain::ProtocolConfig::Trojan {
                            password: "x".into(),
                        },
                        source: None,
                        raw: None,
                        latency_ms: None,
                        latency_at: None,
                        server_dns: None,
                    }],
                )?;
                store.settings.auto_select = crate::domain::AutoSelectMode::Kernel;
                Ok(())
            })
            .expect("seed kernel mode");

        // Nothing listens here: any live PUT would fail, proving it is skipped.
        state.lock_runtime().api = Some(crate::api::ClashApi::new("127.0.0.1", 1, "test"));

        let (settings, was_kernel, selected_live) = state
            .select_current_node_serialized("node-a", true, true)
            .expect("kernel-mode manual select must not touch the urltest group");
        assert!(!selected_live);
        assert!(was_kernel);
        assert_eq!(settings.auto_select, crate::domain::AutoSelectMode::Off);
        assert_eq!(settings.current_node_id.as_deref(), Some("node-a"));

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn selection_connection_cleanup_respects_reason_and_user_setting() {
        // Exercise the real state/API path, not just the boolean expression.
        for core in ["singbox", "mihomo"] {
            for (manual, close_if_enabled, enabled, background_group) in [
                (true, true, true, false),
                (true, true, false, false),
                (false, false, true, false),
                (false, true, true, false),
                (false, true, false, false),
                (false, false, true, true),
            ] {
                let test_dir = std::env::temp_dir().join(format!(
                    "satelite-switch-policy-{}-{}",
                    std::process::id(),
                    std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .expect("clock")
                        .as_nanos()
                ));
                let state = AppState::load(test_dir.clone(), None).expect("load state");
                state.with_store_mut(|store| {
                    store.settings.core_type = core.into();
                    store.settings.auto_select = crate::domain::AutoSelectMode::Smart;
                    store.settings.close_connections_on_switch = enabled;
                    store.upsert_subscription(
                        serde_json::from_value(serde_json::json!({
                            "id": "sub", "name": "test", "source": {"kind": "url", "url": "https://example.com/sub"},
                            "last_update": 1, "node_count": 0, "enabled": true
                        })).expect("subscription fixture"),
                        vec![crate::domain::ProxyNode {
                            id: "node-a".into(), name: "test".into(),
                            protocol: crate::domain::Protocol::Trojan,
                            server: "example.com".into(), port: 443,
                            tls: None, transport: None, udp: None,
                            config: crate::domain::ProtocolConfig::Trojan { password: "test".into() },
                            source: None, raw: None, latency_ms: None, latency_at: None, server_dns: None,
                        }],
                    )?;
                    // This regression deliberately exercises the legacy
                    // application-side smart selector, not a user-template group.
                    store.mihomo_template_subscriptions.clear();
                    store.settings.auto_select = crate::domain::AutoSelectMode::Smart;
                    Ok(())
                }).expect("seed state");
                let listener = TcpListener::bind("127.0.0.1:0").expect("fake api");
                let port = listener.local_addr().unwrap().port();
                listener.set_nonblocking(true).unwrap();
                let (stop_tx, stop_rx) = mpsc::channel();
                let server = std::thread::spawn(move || {
                    let mut paths = Vec::new();
                    let mut selected = "old-node".to_string();
                    let deadline = Instant::now() + Duration::from_secs(10);
                    while stop_rx.try_recv().is_err() && Instant::now() < deadline {
                        let (mut socket, _) = match listener.accept() {
                            Ok(socket) => socket,
                            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                                std::thread::sleep(Duration::from_millis(2));
                                continue;
                            }
                            Err(e) => panic!("accept: {e}"),
                        };
                        socket
                            .set_read_timeout(Some(Duration::from_secs(2)))
                            .unwrap();
                        let request = read_complete_request(&mut socket);
                        let first = request.lines().next().unwrap().to_string();
                        let body = if first.starts_with("GET ") {
                            serde_json::json!({"now": selected}).to_string()
                        } else {
                            if first.starts_with("PUT ") {
                                let value: serde_json::Value =
                                    serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1)
                                        .unwrap();
                                selected = value["name"].as_str().unwrap().to_string();
                            }
                            String::new()
                        };
                        paths.push(first);
                        let response = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                        socket.write_all(response.as_bytes()).unwrap();
                    }
                    paths
                });
                state.lock_runtime().api =
                    Some(crate::api::ClashApi::new("127.0.0.1", port, "test"));
                let selected = if background_group {
                    state.select_group_live_serialized("rule-test", "node-a")
                } else {
                    state
                        .select_current_node_serialized("node-a", manual, close_if_enabled)
                        .map(|(_, _, live)| live)
                };
                stop_tx.send(()).unwrap();
                let paths = server.join().unwrap();
                assert!(selected.expect("select must succeed"));
                assert!(paths.iter().any(|p| p.starts_with("PUT /proxies/")));
                assert_eq!(
                    paths.iter().filter(|p| p.starts_with("DELETE /connections ")).count(),
                    usize::from(!background_group && close_if_enabled && enabled),
                    "core={core} manual={manual} close={close_if_enabled} enabled={enabled} group={background_group}: {paths:?}"
                );
                let _ = std::fs::remove_dir_all(test_dir);
            }
        }
    }

    #[test]
    fn xray_manual_select_with_running_core_requests_restart() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-xray-restart-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = AppState::load(test_dir.clone(), None).expect("load test state");
        state
            .with_store_mut(|store| {
                store.upsert_subscription(
                    crate::domain::Subscription {
                        id: "sub".into(),
                        name: "sub".into(),
                        source: crate::domain::SubscriptionSource::Url {
                            url: "https://example.com/sub".into(),
                        },
                        last_update: 1,
                        node_count: 0,
                        enabled: true,
                        format: None,
                        skipped_count: 0,
                        via_proxy: false,
                        auto_update: false,
                        auto_update_interval_min: 1440,
                        traffic: None,
                        clash_config: None,
                        user_agent: None,
                    },
                    vec![crate::domain::ProxyNode {
                        id: "node-a".into(),
                        name: "node-a".into(),
                        protocol: crate::domain::Protocol::Trojan,
                        server: "example.com".into(),
                        port: 443,
                        tls: None,
                        transport: None,
                        udp: None,
                        config: crate::domain::ProtocolConfig::Trojan {
                            password: "x".into(),
                        },
                        source: None,
                        raw: None,
                        latency_ms: None,
                        latency_at: None,
                        server_dns: None,
                    }],
                )?;
                store.settings.core_type = "xray".into();
                Ok(())
            })
            .expect("seed xray mode");
        // Simulate a live core: the liveness probe reads the session state,
        // and poll() cannot contradict it without a child process.
        state
            .lock_runtime()
            .core
            .force_state_for_tests(CoreState::Running);

        // Regression: the liveness probe runs before the transition guard —
        // inside it, is_core_running() always reports false and the Xray
        // restart flag was silently dropped.
        let (_, restart_needed, selected_live) = state
            .select_current_node_serialized("node-a", true, true)
            .expect("manual pick under running xray must queue a restart");
        assert!(!selected_live);
        assert!(restart_needed);

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn status_uses_cache_instead_of_waiting_for_runtime_during_transition() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-status-cache-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = Arc::new(AppState::load(test_dir.clone(), None).expect("load test state"));
        state.core_transitioning.store(true, Ordering::Release);
        state.mark_cached_core_state(CoreState::Starting);

        let runtime = state.lock_runtime();
        let (tx, rx) = mpsc::channel();
        let query_state = Arc::clone(&state);
        let query = std::thread::spawn(move || {
            tx.send(query_state.proxy_status()).expect("send status");
        });

        let result = rx.recv_timeout(Duration::from_millis(200));
        drop(runtime);
        query.join().expect("status query thread");
        let status = result
            .expect("status query must not wait for the runtime lock")
            .expect("status query");
        assert_eq!(status.core_state, CoreState::Starting);

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn cached_stopped_rates_and_failed_start_counters_are_consistent() {
        let temp_root = std::env::temp_dir();
        let test_dir = temp_root.join(format!(
            "satelite-classified-cache-{}",
            crate::config::generate_api_secret()
        ));
        let state = AppState::load(test_dir.clone(), None).expect("load isolated state");
        {
            let mut cached = recover_lock(&state.status_cache, "status_cache");
            cached.running = false;
            cached.upload_speed = 30;
            cached.download_speed = 60;
            cached.upload_total = 900;
            cached.download_total = 1800;
            cached.traffic_breakdown.source = "outbound";
            let split = &mut cached.traffic_breakdown;
            for bucket in [&mut split.proxy, &mut split.direct, &mut split.unclassified] {
                bucket.upload_speed = 30;
                bucket.download_speed = 60;
                bucket.upload_total = 300;
                bucket.download_total = 600;
            }
        }
        // Holding runtime forces the same memory-only fallback used during
        // lock contention; it must not preserve stale stopped rates.
        let runtime = state.lock_runtime();
        let stopped = state.proxy_status().unwrap();
        assert_eq!(stopped.download_speed, 0);
        assert_eq!(stopped.traffic_breakdown.proxy.download_speed, 0);
        assert_eq!(stopped.traffic_breakdown.direct.download_speed, 0);
        assert_eq!(stopped.traffic_breakdown.unclassified.download_speed, 0);
        assert_eq!(stopped.download_total, 1800);
        state.mark_cached_core_error("isolated start failure");
        let failed = state.proxy_status().unwrap();
        assert!(!failed.running);
        assert_eq!(failed.download_total, 0);
        assert_eq!(failed.traffic_breakdown.proxy.download_total, 0);
        assert_eq!(failed.traffic_breakdown.direct.download_total, 0);
        assert_eq!(failed.traffic_breakdown.unclassified.download_total, 0);
        assert_eq!(failed.traffic_breakdown.source, "unavailable");
        drop(runtime);
        drop(state);
        if test_dir.exists() {
            let resolved = test_dir.canonicalize().unwrap();
            let resolved_temp = temp_root.canonicalize().unwrap();
            assert_eq!(resolved.parent(), Some(resolved_temp.as_path()));
            std::fs::remove_dir_all(resolved).unwrap();
        }
    }

    #[test]
    fn traffic_views_use_cache_instead_of_waiting_during_transition() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-traffic-cache-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = Arc::new(AppState::load(test_dir.clone(), None).expect("load test state"));
        state.core_transitioning.store(true, Ordering::Release);

        let runtime = state.lock_runtime();
        let (tx, rx) = mpsc::channel();
        let query_state = Arc::clone(&state);
        let query = std::thread::spawn(move || {
            let live = query_state.live_connection_views();
            let requests = query_state.request_views(None, Some(800), false, None);
            let failures = query_state.request_views(None, Some(800), true, None);
            tx.send((live, requests, failures))
                .expect("send traffic views");
        });

        let result = rx.recv_timeout(Duration::from_millis(200));
        drop(runtime);
        query.join().expect("traffic query thread");
        let (live, requests, failures) =
            result.expect("traffic queries must not wait for the runtime lock");
        assert!(live.is_empty());
        assert!(requests.entries.is_empty());
        assert!(failures.entries.is_empty());

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn journal_never_waits_for_runtime_and_rejects_stale_sessions() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-journal-session-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = Arc::new(AppState::load(test_dir.clone(), None).expect("load test state"));
        let current = crate::api::ClashApi::new("127.0.0.1", 19090, "current");
        state.lock_runtime().api = Some(current.clone());

        let runtime = state.lock_runtime();
        let (tx, rx) = mpsc::channel();
        let journal_state = Arc::clone(&state);
        let query = std::thread::spawn(move || {
            tx.send(journal_state.try_clash_api_clone())
                .expect("send journal API");
        });
        let busy_result = rx.recv_timeout(Duration::from_millis(200));
        drop(runtime);
        query.join().expect("journal query thread");
        assert!(busy_result.expect("journal query must not wait").is_none());

        let stale = crate::api::ClashApi::new("127.0.0.1", 19090, "stale");
        let snapshot = |upload_total| crate::api::ConnectionsSnapshot {
            upload_total,
            download_total: 0,
            connections: Vec::new(),
        };
        assert!(!state.try_apply_connection_snapshot(&stale, snapshot(3)));
        assert!(state.try_apply_connection_snapshot(&current, snapshot(7)));
        assert_eq!(state.proxy_status().expect("status").upload_total, 7);

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn live_selection_does_not_hold_runtime_lock_during_http() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-live-select-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = Arc::new(AppState::load(test_dir.clone(), None).expect("load test state"));
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind fake clash api");
        let port = listener.local_addr().expect("fake api address").port();
        state.lock_runtime().api = Some(crate::api::ClashApi::new("127.0.0.1", port, "test"));

        let (seen_tx, seen_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let server = std::thread::spawn(move || {
            let (mut socket, _) = listener.accept().expect("accept selector request");
            let _request = read_complete_request(&mut socket);
            seen_tx.send(()).expect("signal request received");
            release_rx.recv().expect("release fake response");
            socket
                .write_all(
                    b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                )
                .expect("write selector response");
            socket.flush().expect("flush selector response");
        });

        let operation_state = Arc::clone(&state);
        let operation = std::thread::spawn(move || {
            operation_state.select_group_live_serialized("proxy", "node-a")
        });
        seen_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("selector request must reach fake api");
        let runtime_was_available = state.runtime.try_lock().is_ok();
        release_tx.send(()).expect("release selector response");
        server.join().expect("fake api server");
        assert!(operation
            .join()
            .expect("selector thread")
            .expect("selection"));
        assert!(
            runtime_was_available,
            "runtime lock must be released before selector HTTP waits"
        );

        let _ = std::fs::remove_dir_all(test_dir);
    }

    #[test]
    fn core_running_check_never_waits_for_runtime_lock() {
        let test_dir = std::env::temp_dir().join(format!(
            "satelite-running-cache-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("system clock")
                .as_nanos()
        ));
        let state = Arc::new(AppState::load(test_dir.clone(), None).expect("load test state"));
        {
            let mut cached = recover_lock(&state.status_cache, "status_cache");
            cached.running = true;
            cached.core_state = CoreState::Running;
        }

        let runtime = state.lock_runtime();
        let (tx, rx) = mpsc::channel();
        let query_state = Arc::clone(&state);
        let cached_query = std::thread::spawn(move || {
            tx.send(query_state.is_core_running())
                .expect("send cached running state");
        });
        let cached_running = rx.recv_timeout(Duration::from_millis(200));
        drop(runtime);
        cached_query.join().expect("cached running query");

        state.core_transitioning.store(true, Ordering::Release);
        let runtime = state.lock_runtime();
        let (tx, rx) = mpsc::channel();
        let query_state = Arc::clone(&state);
        let transition_query = std::thread::spawn(move || {
            tx.send(query_state.is_core_running())
                .expect("send transition running state");
        });
        let transition_running = rx.recv_timeout(Duration::from_millis(200));
        drop(runtime);
        transition_query.join().expect("transition running query");

        assert!(cached_running.expect("lock contention must use cached state"));
        assert!(!transition_running.expect("transition check must not wait"));
        let _ = std::fs::remove_dir_all(test_dir);
    }
}

pub struct AppState {
    pub app_data_dir: PathBuf,
    /// Tauri resource dir (bundled assets); used to scan `resources/rules/`.
    pub resource_dir: Option<PathBuf>,
    pub store_path: PathBuf,
    pub store: Mutex<AppStore>,
    /// Serializes store mutations through their durable write. The store mutex
    /// itself can be released before disk I/O so read-only UI calls stay responsive.
    store_persistence: Mutex<()>,
    pub runtime: Mutex<Runtime>,
    /// Last complete status snapshot. Status IPC reads this while a long core
    /// transition owns `runtime`, so the WebView never queues behind startup.
    status_cache: Mutex<ProxyStatus>,
    /// Last rendered traffic rows. Traffic pages keep showing these while a
    /// core transition owns `runtime` instead of queuing another IPC request.
    traffic_view_cache: Mutex<TrafficViewCache>,
    /// Main WebView is visible (affects journal sampling rate).
    pub ui_visible: AtomicBool,
    /// Recent connection-data IPC demand. The journal can sample slowly when
    /// no traffic/requests page is reading the connection stream.
    last_conn_query: Mutex<Option<Instant>>,
    /// Number of connections in the latest Clash snapshot. TUN may expose
    /// thousands of rows, so the journal backs off for very large frames.
    last_snapshot_connections: AtomicUsize,
    /// Only true when user explicitly quits (tray Quit / close without tray).
    /// Destroying the last WebView would otherwise kill tray + sing-box.
    pub exit_allowed: AtomicBool,
    /// True while the managed core is being started, stopped, or replaced.
    /// Background samplers must not contend for Runtime during this window.
    core_transitioning: AtomicBool,
    /// Monotonic transaction version, including route/selector changes. A→B→A
    /// must invalidate network diagnostics even if final fields match.
    probe_route_epoch: AtomicU64,
    /// One-click subscribe deep links waiting for the add-subscription UI.
    /// Cleared when the user closes the modal (not sticky across intentional dismiss).
    pending_import_urls: Mutex<Option<Vec<String>>>,
    /// One global debounced apply queue for toggles and remote-rule updates.
    rule_apply_queue: Mutex<crate::rule_apply::RuleApplyQueue>,
    kernel_selection_poll: Mutex<KernelSelectionPoll>,
}

struct CoreTransitionGuard<'a> {
    flag: &'a AtomicBool,
    epoch: &'a AtomicU64,
}

impl Drop for CoreTransitionGuard<'_> {
    fn drop(&mut self) {
        self.epoch.fetch_add(1, Ordering::AcqRel);
        self.flag.store(false, Ordering::Release);
        app_log::debug("core", "core transition end");
    }
}

/// Recover from a poisoned mutex so one panic cannot brick the whole app.
fn recover_lock<'a, T>(mutex: &'a Mutex<T>, name: &str) -> MutexGuard<'a, T> {
    match mutex.lock() {
        Ok(g) => g,
        Err(poisoned) => {
            app_log::error(
                "lock",
                format!(
                    "{name} lock was poisoned — recovering (previous panic left the mutex tainted)"
                ),
            );
            poisoned.into_inner()
        }
    }
}

/// True only for the transient replacement-core bind race: a just-killed Go
/// core can leave accepted sockets behind after its LISTEN row disappears.
/// A single retry is useful here; config failures and a foreign live listener
/// must surface directly instead of being hidden behind retries.
fn startup_error_is_bind_race(err: &AppError) -> bool {
    let message = err.to_string().to_ascii_lowercase();
    message.contains("only one usage of each socket address")
        || message.contains("address already in use")
        || (message.contains("failed to listen")
            && (message.contains("bind") || message.contains("tcp") || message.contains("address")))
}

/// Run the v12 store migration (`AppStore::migrate_subscription_server_dns`)
/// against each subscription's stored raw document, then persist the result.
/// It re-reads the snapshots a v11 store already has on disk, so nodes of a
/// private-domain airport start resolving on the first launch after the
/// upgrade instead of at the next subscription refresh.
fn backfill_subscription_server_dns(store: &mut AppStore, app_data_dir: &Path, store_path: &Path) {
    let bodies: std::collections::HashMap<String, String> = store
        .subscriptions
        .iter()
        .filter_map(|sub| {
            crate::config::read_raw_subscription(app_data_dir, &sub.id)
                .or_else(|| {
                    match &sub.source {
                        // Text/custom profiles may predate the snapshot file.
                        crate::domain::SubscriptionSource::Text { content }
                        | crate::domain::SubscriptionSource::Custom { content, .. } => {
                            Some(content.clone())
                        }
                        _ => None,
                    }
                })
                .map(|body| (sub.id.clone(), body))
        })
        .collect();
    if store.migrate_subscription_server_dns(|id| bodies.get(id).cloned()) {
        if let Err(error) = store.save(store_path) {
            crate::app_log::warn("storage", format!("v12 迁移结果写入失败: {error}"));
        }
    }
}

impl AppState {
    pub fn load(app_data_dir: PathBuf, resource_dir: Option<PathBuf>) -> AppResult<Self> {
        let store_path = default_store_path(&app_data_dir);
        let mut store = AppStore::load(&store_path, resource_dir.as_deref())?;
        backfill_subscription_server_dns(&mut store, &app_data_dir, &store_path);
        let mut runtime = Runtime::new();
        let status_cache = runtime.status(&store);
        Ok(Self {
            app_data_dir,
            resource_dir,
            store_path,
            store: Mutex::new(store),
            store_persistence: Mutex::new(()),
            runtime: Mutex::new(runtime),
            status_cache: Mutex::new(status_cache),
            traffic_view_cache: Mutex::new(TrafficViewCache::default()),
            ui_visible: AtomicBool::new(true),
            last_conn_query: Mutex::new(None),
            last_snapshot_connections: AtomicUsize::new(0),
            exit_allowed: AtomicBool::new(false),
            core_transitioning: AtomicBool::new(false),
            probe_route_epoch: AtomicU64::new(0),
            pending_import_urls: Mutex::new(None),
            rule_apply_queue: Mutex::new(crate::rule_apply::RuleApplyQueue::default()),
            kernel_selection_poll: Mutex::new(KernelSelectionPoll::default()),
        })
    }

    /// Queue deep-link URLs for the frontend add-subscription form.
    pub fn set_pending_import_urls(&self, urls: Vec<String>) {
        *recover_lock(&self.pending_import_urls, "pending_import") = Some(urls);
    }

    /// Read pending import URLs without clearing (UI may remount before user closes).
    pub fn peek_pending_import_urls(&self) -> Option<Vec<String>> {
        recover_lock(&self.pending_import_urls, "pending_import").clone()
    }

    /// Drop pending import after user closes / finishes the add form.
    pub fn clear_pending_import_urls(&self) {
        *recover_lock(&self.pending_import_urls, "pending_import") = None;
    }

    /// Lock order rule: **never** hold `store` while acquiring `runtime`.
    /// Prefer `runtime` then `store` when both are needed.
    pub fn lock_runtime(&self) -> MutexGuard<'_, Runtime> {
        recover_lock(&self.runtime, "runtime")
    }

    /// Non-blocking runtime access for background loops (see
    /// [`Self::try_lock_store`]).
    pub fn try_lock_runtime(&self) -> Option<MutexGuard<'_, Runtime>> {
        match self.runtime.try_lock() {
            Ok(guard) => Some(guard),
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                Some(poisoned.into_inner())
            }
            Err(TryLockError::WouldBlock) => None,
        }
    }

    pub fn lock_store(&self) -> MutexGuard<'_, AppStore> {
        recover_lock(&self.store, "store")
    }

    /// Non-blocking store access for background loops: a contended lock skips
    /// the round instead of parking the caller. A stuck lock holder must
    /// never silently kill a background engine (see smart_switch::spawn).
    pub fn try_lock_store(&self) -> Option<MutexGuard<'_, AppStore>> {
        match self.store.try_lock() {
            Ok(guard) => Some(guard),
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "store lock was poisoned — recovering");
                Some(poisoned.into_inner())
            }
            Err(TryLockError::WouldBlock) => None,
        }
    }

    /// Same contract as [`Self::with_store_mut`] but acquisition is
    /// non-blocking: `None` means the store (or its persistence slot) is
    /// contended and the caller should skip, not queue.
    pub fn try_with_store_mut<F, T>(&self, f: F) -> Option<AppResult<T>>
    where
        F: FnOnce(&mut AppStore) -> AppResult<T>,
    {
        let _persistence = match self.store_persistence.try_lock() {
            Ok(guard) => guard,
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(TryLockError::WouldBlock) => return None,
        };
        let mut guard = self.try_lock_store()?;
        let mut candidate = guard.clone();
        let result = match f(&mut candidate) {
            Ok(result) => result,
            Err(error) => return Some(Err(error)),
        };
        Some(match candidate.save(&self.store_path) {
            Ok(()) => {
                *guard = candidate;
                Ok(result)
            }
            Err(e) => Err(e),
        })
    }

    fn lock_store_persistence(&self) -> MutexGuard<'_, ()> {
        recover_lock(&self.store_persistence, "store_persistence")
    }

    /// Short-lived bookkeeping lock; unrelated to the runtime/store lock order.
    pub(crate) fn lock_rule_apply_queue(
        &self,
    ) -> MutexGuard<'_, crate::rule_apply::RuleApplyQueue> {
        recover_lock(&self.rule_apply_queue, "rule_apply_queue")
    }

    pub fn set_ui_visible(&self, visible: bool) {
        self.ui_visible.store(visible, Ordering::Relaxed);
    }

    pub fn is_ui_visible(&self) -> bool {
        self.ui_visible.load(Ordering::Relaxed)
    }

    /// Mark that a page has requested live or historical connection data.
    pub fn note_conn_query(&self) {
        *recover_lock(&self.last_conn_query, "last_conn_query") = Some(Instant::now());
    }

    /// Whether connection data was requested recently enough to justify the
    /// fast WebSocket sampling interval.
    pub fn conn_query_recent(&self, window: Duration) -> bool {
        recover_lock(&self.last_conn_query, "last_conn_query")
            .is_some_and(|at| at.elapsed() < window)
    }

    pub fn set_last_snapshot_connections(&self, count: usize) {
        self.last_snapshot_connections
            .store(count, Ordering::Relaxed);
    }

    pub fn snapshot_connections(&self) -> usize {
        self.last_snapshot_connections.load(Ordering::Relaxed)
    }

    pub fn allow_exit(&self) {
        self.exit_allowed.store(true, Ordering::SeqCst);
    }

    pub fn is_exit_allowed(&self) -> bool {
        self.exit_allowed.load(Ordering::SeqCst)
    }

    pub fn is_core_transitioning(&self) -> bool {
        self.core_transitioning.load(Ordering::Acquire)
    }

    /// The connection journal is best-effort and high-frequency. It must never
    /// queue behind a core transition; another snapshot will arrive shortly.
    pub fn try_clash_api_clone(&self) -> Option<crate::api::ClashApi> {
        if self.is_core_transitioning() {
            return None;
        }
        match self.runtime.try_lock() {
            Ok(runtime) => runtime.clash_api_clone(),
            Err(TryLockError::WouldBlock) => None,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner().clash_api_clone()
            }
        }
    }

    /// Xray-mode counterpart of `try_clash_api_clone` for the journal poller.
    pub fn try_xray_metrics_clone(&self) -> Option<crate::api::XrayMetrics> {
        if self.is_core_transitioning() {
            return None;
        }
        match self.runtime.try_lock() {
            Ok(runtime) => runtime.xray_metrics_clone(),
            Err(TryLockError::WouldBlock) => None,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner().xray_metrics_clone()
            }
        }
    }

    /// Apply an Xray metrics sample from the currently active core session.
    /// Traffic totals only — no per-connection data exists under Xray.
    pub fn try_apply_metrics_snapshot(
        &self,
        metrics: &crate::api::XrayMetrics,
        totals: crate::api::TrafficTotals,
        classified: crate::traffic_stats::ClassifiedTotals,
    ) -> bool {
        if self.is_core_transitioning() || !metrics.is_active() {
            return false;
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return false,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        if self.is_core_transitioning()
            || !metrics.is_active()
            || !runtime
                .xray_metrics_clone()
                .is_some_and(|current| current.same_session(metrics))
        {
            return false;
        }
        runtime.apply_metrics_snapshot(totals, classified);
        true
    }

    /// Apply only a snapshot from the currently active core session. If the
    /// runtime is busy, dropping one frame is safer than delaying a restart or
    /// applying stale data after it completes.
    pub fn try_apply_connection_snapshot(
        &self,
        api: &crate::api::ClashApi,
        mut snapshot: crate::api::ConnectionsSnapshot,
    ) -> bool {
        if self.is_core_transitioning() || !api.is_active() {
            return false;
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return false,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        if self.is_core_transitioning()
            || !api.is_active()
            || !runtime
                .clash_api_clone()
                .is_some_and(|current| current.same_session(api))
        {
            return false;
        }
        // Some Clash derivatives report only the matched target in `chains` (["proxy"], not
        // ["node-x", "proxy"] like sing-box/mihomo), so every main-group
        // connection would display as "proxy". Resolve it to the persisted
        // current node — accurate in manual mode (the select's pick) and in
        // kernel mode (the url-test `now` synced by
        // schedule_kernel_selection_sync). Custom sing-box profiles keep
        // whatever their own config reports.
        if let Some(name) = self.generated_current_node_name() {
            for conn in &mut snapshot.connections {
                if conn.node == "proxy" {
                    conn.node = name.clone();
                }
            }
        }
        self.set_last_snapshot_connections(snapshot.connections.len());
        runtime.apply_snapshot(snapshot);
        true
    }

    /// Display name (alias applied) of the persisted current node for a
    /// generated runtime; `None` for custom sing-box profiles.
    fn generated_current_node_name(&self) -> Option<String> {
        let store = match self.store.try_lock() {
            Ok(store) => store,
            Err(TryLockError::WouldBlock) => return None,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "store lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        if store.settings.runtime_source().is_custom() {
            return None;
        }
        store
            .settings
            .current_node_id
            .as_deref()
            .and_then(|id| store.find_node(id))
            .map(|n| n.name.clone())
    }

    fn begin_core_transition(&self) -> AppResult<CoreTransitionGuard<'_>> {
        self.core_transitioning
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .map_err(|_| crate::error::AppError::Core("内核正在切换，请稍候".into()))?;
        app_log::debug("core", "core transition begin");
        self.probe_route_epoch.fetch_add(1, Ordering::AcqRel);
        Ok(CoreTransitionGuard {
            flag: &self.core_transitioning,
            epoch: &self.probe_route_epoch,
        })
    }

    /// Diagnostics must read a real snapshot, never the UI's cached fallback.
    /// These short try-locks are released before any network operation.
    pub fn probe_snapshot(&self) -> AppResult<(u64, ProxyStatus)> {
        let epoch = self.probe_route_epoch.load(Ordering::Acquire);
        if self.is_core_transitioning() {
            return Err(AppError::Core("内核正在切换，请稍后检测".into()));
        }
        let mut runtime = self
            .runtime
            .try_lock()
            .map_err(|_| AppError::Core("内核正忙，请稍后检测".into()))?;
        let store = self
            .store
            .try_lock()
            .map_err(|_| AppError::Core("配置正忙，请稍后检测".into()))?;
        let status = runtime.status(&store);
        if self.is_core_transitioning() || epoch != self.probe_route_epoch.load(Ordering::Acquire) {
            return Err(AppError::Core("检测路径正在变化，请稍后重试".into()));
        }
        Ok((epoch, status))
    }

    #[cfg(all(windows, feature = "flutter-preview"))]
    pub(crate) fn preview_service_route_epoch(&self) -> u64 {
        self.probe_route_epoch.load(Ordering::Acquire)
    }

    #[cfg(all(windows, feature = "flutter-preview"))]
    pub(crate) fn preview_subscription_proxy(
        &self,
    ) -> Option<crate::services::import::SubscriptionProxy> {
        let epoch = self.preview_service_route_epoch();
        if self.is_core_transitioning() {
            return None;
        }
        let mut runtime = self.lock_runtime();
        if self.is_core_transitioning() || epoch != self.preview_service_route_epoch() {
            return None;
        }
        runtime.preview_subscription_proxy()
    }

    fn cache_status(&self, status: &ProxyStatus) {
        let mut status = status.clone();
        if !status.running {
            status.clear_traffic_rates();
        }
        *recover_lock(&self.status_cache, "status_cache") = status;
    }

    fn cached_status(&self) -> ProxyStatus {
        let mut status = recover_lock(&self.status_cache, "status_cache").clone();
        if !status.running {
            status.clear_traffic_rates();
        }
        status
    }

    fn mark_cached_core_state(&self, core_state: CoreState) {
        let mut status = recover_lock(&self.status_cache, "status_cache");
        status.core_state = core_state;
    }

    /// Record a failed start in the cache. Without this the snapshot lingers
    /// at `Starting` until the next successful status poll, and every
    /// consumer serving the cache meanwhile (the try_lock fallback, the
    /// transitioning window) reports a start that already failed.
    fn mark_cached_core_error(&self, error: &str) {
        let mut status = recover_lock(&self.status_cache, "status_cache");
        status.core_state = CoreState::Error;
        status.running = false;
        status.clear_traffic_session();
        status.error = Some(error.to_string());
    }

    pub fn unload_ui_on_tray(&self) -> bool {
        self.with_store(|s| Ok(s.settings.unload_ui_on_tray))
            .unwrap_or(false)
    }

    pub fn with_store_mut<F, T>(&self, f: F) -> AppResult<T>
    where
        F: FnOnce(&mut AppStore) -> AppResult<T>,
    {
        let _persistence = self.lock_store_persistence();
        // All writers share store_persistence. Readers continue to see the
        // committed state while validation and disk I/O prepare a candidate.
        let mut candidate = self.lock_store().clone();
        let result = f(&mut candidate)?;
        candidate.save(&self.store_path)?;
        *self.lock_store() = candidate;
        Ok(result)
    }

    pub fn with_store<F, T>(&self, f: F) -> AppResult<T>
    where
        F: FnOnce(&AppStore) -> AppResult<T>,
    {
        let guard = self.lock_store();
        f(&guard)
    }

    /// Persist probe results under the real-vs-ping priority rule and return
    /// only the accepted subset. Every caller then feeds that subset to the
    /// one backend→UI event path, keeping node rows and the dashboard card
    /// current even when a background smart-switch probe produced the value.
    pub fn apply_latency_results(
        &self,
        results: &[crate::services::latency::LatencyResult],
    ) -> AppResult<Vec<NodeLatencyChange>> {
        self.with_store_mut(|store| Ok(Self::accepted_latency_changes(store, results)))
    }

    /// Non-blocking form for background smart-switch work. A contended store
    /// remains a skipped round rather than a queued worker.
    pub fn try_apply_latency_results(
        &self,
        results: &[crate::services::latency::LatencyResult],
    ) -> Option<Vec<NodeLatencyChange>> {
        self.try_with_store_mut(|store| Ok(Self::accepted_latency_changes(store, results)))
            .map(|result| result.unwrap_or_default())
    }

    fn accepted_latency_changes(
        store: &mut AppStore,
        results: &[crate::services::latency::LatencyResult],
    ) -> Vec<NodeLatencyChange> {
        results
            .iter()
            .filter(|result| !result.id.is_empty())
            .filter_map(|result| {
                store
                    .update_node_latency_with_error(
                        &result.id,
                        result.latency_ms,
                        result.tested_at,
                        &result.method,
                        result.error.as_deref(),
                    )
                    .then(|| NodeLatencyChange {
                        id: result.id.clone(),
                        name: result.name.clone(),
                        latency_ms: result.latency_ms,
                        latency_at: Some(result.tested_at),
                        latency_error: if result.latency_ms.is_none() {
                            AppStore::safe_latency_error(result.error.as_deref())
                        } else {
                            None
                        },
                        method: result.method.clone(),
                    })
            })
            .collect()
    }

    pub fn start_proxy(
        &self,
        resource_dir: Option<&Path>,
        enable_system_proxy: bool,
    ) -> AppResult<ProxyStatus> {
        app_log::info("core", "proxy start requested");
        let _transition = self.begin_core_transition()?;
        self.mark_cached_core_state(CoreState::Starting);
        let mut runtime = self.lock_runtime();
        let _persistence = self.lock_store_persistence();
        let mut store = self.lock_store();
        let stored_capture = store.settings.capture_mode;
        let enable_system_proxy = match stored_capture {
            crate::domain::CaptureMode::System => true,
            crate::domain::CaptureMode::Tun => false,
            crate::domain::CaptureMode::Off => enable_system_proxy,
        };
        // Preserve compatibility with callers that explicitly request system
        // proxy on first start, while never overriding a saved TUN preference.
        if enable_system_proxy && stored_capture == crate::domain::CaptureMode::Off {
            store.settings.capture_mode = crate::domain::CaptureMode::System;
            store.settings.tun_enabled = false;
        }
        let mut status = match runtime.start_proxy(
            &self.app_data_dir,
            resource_dir,
            &mut store,
            enable_system_proxy,
        ) {
            Ok(status) => status,
            Err(error) => {
                // Don't leave the cached snapshot claiming a start that failed.
                self.mark_cached_core_error(&error.to_string());
                return Err(error);
            }
        };
        if runtime.system_proxy_on != enable_system_proxy {
            status = runtime.set_system_proxy(&store, enable_system_proxy)?;
        }
        if status.system_proxy {
            self.record_proxy_ownership(store.settings.mixed_port);
        } else if crate::proxy::cleanup_stale_owned_proxy(
            &self.app_data_dir,
            store.settings.mixed_port,
        )? {
            app_log::warn(
                "system_proxy",
                "cleared stale owned proxy while starting core",
            );
        }
        let selector_sync = generated_singbox_selector_sync_plan(&store, runtime.clash_api_clone());
        store.save(&self.store_path)?;
        self.cache_status(&status);
        drop(store);
        drop(runtime);
        if let Some((api, tag, close_connections)) = selector_sync {
            sync_main_selector(
                &api,
                MAIN_PROXY_GROUP,
                &tag,
                close_connections,
                "proxy start",
            )?;
        }
        log_proxy_status("proxy started", &status);
        Ok(status)
    }

    pub fn stop_proxy(&self) -> AppResult<ProxyStatus> {
        app_log::info("core", "proxy stop requested");
        let _transition = self.begin_core_transition()?;
        self.mark_cached_core_state(CoreState::Stopping);
        let mut runtime = self.lock_runtime();
        let store = self.lock_store();
        let status = runtime.stop_proxy(&store)?;
        if crate::proxy::cleanup_stale_owned_proxy(&self.app_data_dir, store.settings.mixed_port)? {
            app_log::warn(
                "system_proxy",
                "cleared stale owned proxy while stopping core",
            );
        }
        self.cache_status(&status);
        Ok(status)
    }

    pub fn restart_proxy(&self, resource_dir: Option<&Path>) -> AppResult<ProxyStatus> {
        app_log::info("core", "proxy restart requested");
        let _transition = self.begin_core_transition()?;
        self.restart_proxy_inner(resource_dir)
    }

    /// Caller owns the lifecycle transition for the entire operation.
    fn restart_proxy_inner(&self, resource_dir: Option<&Path>) -> AppResult<ProxyStatus> {
        let mut runtime = self.lock_runtime();
        let _persistence = self.lock_store_persistence();
        let mut store = self.lock_store();
        crate::core_selection::prepare_selected_core(&self.app_data_dir, resource_dir, &mut store)?;
        self.mark_cached_core_state(CoreState::Starting);
        let want_system = store.settings.capture_mode == crate::domain::CaptureMode::System;
        let mut status = match runtime.restart_core(&self.app_data_dir, resource_dir, &mut store) {
            Ok(status) => status,
            Err(first) if startup_error_is_bind_race(&first) => {
                app_log::warn(
                    "core",
                    format!("restart hit a port bind race, retrying once: {first}"),
                );
                std::thread::sleep(Duration::from_millis(2000));
                runtime.restart_core(&self.app_data_dir, resource_dir, &mut store)?
            }
            Err(error) => return Err(error),
        };
        if runtime.system_proxy_on != want_system {
            status = runtime.set_system_proxy(&store, want_system)?;
        }
        if status.system_proxy {
            self.record_proxy_ownership(store.settings.mixed_port);
        } else if crate::proxy::cleanup_stale_owned_proxy(
            &self.app_data_dir,
            store.settings.mixed_port,
        )? {
            app_log::warn(
                "system_proxy",
                "cleared stale owned proxy while restarting core",
            );
        }
        let selector_sync = generated_singbox_selector_sync_plan(&store, runtime.clash_api_clone());
        store.save(&self.store_path)?;
        self.cache_status(&status);
        drop(store);
        drop(runtime);
        if let Some((api, tag, close_connections)) = selector_sync {
            sync_main_selector(
                &api,
                MAIN_PROXY_GROUP,
                &tag,
                close_connections,
                "proxy restart",
            )?;
        }
        log_proxy_status("proxy restarted", &status);
        Ok(status)
    }

    /// Select and apply a profile under one lifecycle guard. Unlike the
    /// scheduler's is_core_running(), the guarded probe cannot mistake an
    /// in-flight transition for a stopped process.
    pub fn activate_subscription(
        &self,
        id: &str,
        resource_dir: Option<&Path>,
    ) -> AppResult<(Vec<crate::domain::SubscriptionView>, bool)> {
        let _transition = self.begin_core_transition()?;
        let was_running = {
            let mut runtime = self.lock_runtime();
            runtime.core.poll();
            runtime.core.is_running()
        };
        let source_changed = self.with_store_mut(|store| {
            prepare_profile_activation(&self.app_data_dir, resource_dir, store, id, was_running)
        })?;
        if source_changed && was_running {
            self.restart_proxy_inner(resource_dir)?;
        }
        let views = self.with_store(|store| {
            Ok(store
                .subscriptions
                .iter()
                .map(|sub| sub.to_view())
                .collect())
        })?;
        Ok((views, source_changed))
    }

    /// If core is running, regenerate config and restart so settings take effect.
    pub fn restart_if_running(
        &self,
        resource_dir: Option<&Path>,
    ) -> AppResult<Option<crate::runtime::ProxyStatus>> {
        if self.is_core_transitioning() {
            return Err(crate::error::AppError::Core("内核正在切换，请稍候".into()));
        }
        if !self.is_core_running() {
            return Ok(None);
        }
        let custom = self
            .with_store(|store| Ok(store.settings.runtime_source().is_custom()))
            .unwrap_or(false);
        if custom {
            // Never rebuild active.json or rewrite the user file: rule/DNS
            // edits don't affect a custom profile's config, so a restart
            // would only interrupt the core for nothing.
            return Ok(None);
        }
        Ok(Some(self.restart_proxy(resource_dir)?))
    }

    /// Watchdog path: revive a core that died unexpectedly. The regular
    /// `restart_if_running` is deliberately a no-op unless the core is running
    /// (rule edits on a stopped core must not start anything) — but the
    /// watchdog fires precisely because a running core just died, so without
    /// this entry point its "auto-restart" attempts were silent no-ops. Only
    /// an unexpected exit (cached state `Error`) is revived; a deliberate
    /// stop lands on `Stopped` and stays down. Custom profiles are revived
    /// too: `start_custom_proxy` re-runs the same stored content and never
    /// rebuilds generated config.
    pub fn restart_after_unexpected_exit(
        &self,
        resource_dir: Option<&Path>,
    ) -> AppResult<Option<crate::runtime::ProxyStatus>> {
        if self.is_core_transitioning() {
            return Err(crate::error::AppError::Core("内核正在切换，请稍候".into()));
        }
        // is_core_running reaps the dead child and refreshes the cache, so
        // the state read below reflects the poll it just did.
        if !should_revive_dead_core(self.is_core_running(), self.cached_core_state()) {
            return Ok(None);
        }
        Ok(Some(self.restart_proxy(resource_dir)?))
    }

    pub fn proxy_status(&self) -> AppResult<ProxyStatus> {
        if self.is_core_transitioning() {
            return Ok(self.cached_status());
        }

        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return Ok(self.cached_status()),
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        let store = match self.store.try_lock() {
            Ok(store) => store,
            Err(TryLockError::WouldBlock) => return Ok(self.cached_status()),
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "store lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        let status = runtime.status(&store);
        self.cache_status(&status);
        Ok(status)
    }

    pub fn live_connection_views(&self) -> Vec<ConnectionView> {
        self.note_conn_query();
        if self.is_core_transitioning() {
            return recover_lock(&self.traffic_view_cache, "traffic_view_cache")
                .live
                .clone();
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => {
                return recover_lock(&self.traffic_view_cache, "traffic_view_cache")
                    .live
                    .clone()
            }
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let store = match self.store.try_lock() {
            Ok(store) => store,
            Err(TryLockError::WouldBlock) => {
                return recover_lock(&self.traffic_view_cache, "traffic_view_cache")
                    .live
                    .clone()
            }
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let rows = runtime.live_connections(&store);
        recover_lock(&self.traffic_view_cache, "traffic_view_cache").live = rows.clone();
        rows
    }

    pub fn live_connection_batch(
        &self,
        since_revision: Option<u64>,
        last_order_revision: Option<u64>,
    ) -> LiveConnectionBatch {
        self.note_conn_query();
        let cached = || {
            let cache = recover_lock(&self.traffic_view_cache, "traffic_view_cache");
            if since_revision == Some(cache.live_revision) {
                LiveConnectionBatch {
                    rows: Vec::new(),
                    removed_ids: Vec::new(),
                    order_ids: None,
                    order_revision: cache.live_order_revision,
                    revision: cache.live_revision,
                    unchanged: true,
                    full: false,
                }
            } else {
                LiveConnectionBatch {
                    rows: cache.live.clone(),
                    removed_ids: Vec::new(),
                    order_ids: Some(cache.live.iter().map(|row| row.id.clone()).collect()),
                    order_revision: cache.live_order_revision,
                    revision: cache.live_revision,
                    unchanged: false,
                    full: true,
                }
            }
        };
        if self.is_core_transitioning() {
            return cached();
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return cached(),
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let store = match self.store.try_lock() {
            Ok(store) => store,
            Err(TryLockError::WouldBlock) => return cached(),
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let batch = runtime.live_connection_batch(&store, since_revision, last_order_revision);
        if !batch.unchanged {
            let mut cache = recover_lock(&self.traffic_view_cache, "traffic_view_cache");
            if batch.full {
                cache.live = batch.rows.clone();
            } else {
                let removed: std::collections::HashSet<&str> =
                    batch.removed_ids.iter().map(String::as_str).collect();
                match &batch.order_ids {
                    Some(order) => {
                        let mut by_id: std::collections::HashMap<String, ConnectionView> = cache
                            .live
                            .drain(..)
                            .filter(|row| !removed.contains(row.id.as_str()))
                            .map(|row| (row.id.clone(), row))
                            .collect();
                        for row in &batch.rows {
                            by_id.insert(row.id.clone(), row.clone());
                        }
                        cache.live = order.iter().filter_map(|id| by_id.remove(id)).collect();
                    }
                    None => {
                        // Membership unchanged — overlay updates in place.
                        let updates: std::collections::HashMap<String, &ConnectionView> =
                            batch.rows.iter().map(|row| (row.id.clone(), row)).collect();
                        cache.live = cache
                            .live
                            .drain(..)
                            .filter(|row| !removed.contains(row.id.as_str()))
                            .map(|row| match updates.get(&row.id) {
                                Some(updated) => (*updated).clone(),
                                None => row,
                            })
                            .collect();
                    }
                }
            }
            cache.live_revision = batch.revision;
            cache.live_order_revision = batch.order_revision;
        }
        batch
    }

    pub fn request_views(
        &self,
        query: Option<&str>,
        limit: Option<usize>,
        failures_only: bool,
        after_seq: Option<u64>,
    ) -> RequestBatch {
        self.note_conn_query();
        let query = query.unwrap_or("").trim().to_string();
        let cached = || {
            if let Some(cursor) = after_seq {
                return RequestBatch {
                    entries: Vec::new(),
                    cursor,
                };
            }
            let cache = recover_lock(&self.traffic_view_cache, "traffic_view_cache");
            let entry = if failures_only {
                &cache.failures
            } else {
                &cache.requests
            };
            if entry.query == query && entry.limit == limit {
                RequestBatch {
                    entries: entry.rows.clone(),
                    cursor: entry.cursor,
                }
            } else {
                RequestBatch::default()
            }
        };
        if self.is_core_transitioning() {
            return cached();
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return cached(),
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let store = match self.store.try_lock() {
            Ok(store) => store,
            Err(TryLockError::WouldBlock) => return cached(),
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        let rows = if failures_only {
            runtime.request_failures(&store, Some(&query), limit, after_seq)
        } else {
            runtime.request_history(&store, Some(&query), limit, after_seq)
        };
        if after_seq.is_some() {
            return rows;
        }
        let mut cache = recover_lock(&self.traffic_view_cache, "traffic_view_cache");
        let entry = if failures_only {
            &mut cache.failures
        } else {
            &mut cache.requests
        };
        entry.query = query;
        entry.limit = limit;
        entry.rows = rows.entries.clone();
        entry.cursor = rows.cursor;
        rows
    }

    pub fn clear_request_history_nonblocking(&self) -> AppResult<()> {
        if self.is_core_transitioning() {
            return Err(crate::error::AppError::Core("内核正在切换，请稍候".into()));
        }
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => {
                return Err(crate::error::AppError::Core("内核正忙，请稍候".into()))
            }
            Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        };
        runtime.clear_request_history();
        let mut cache = recover_lock(&self.traffic_view_cache, "traffic_view_cache");
        cache.requests.rows.clear();
        cache.failures.rows.clear();
        Ok(())
    }

    /// Close every active connection through the current Clash API session.
    /// This is intentionally serialized with core transitions so the request
    /// cannot be sent to an API endpoint that is being replaced.
    pub fn close_all_connections_serialized(&self) -> AppResult<()> {
        let _operation = self.begin_core_transition()?;
        let api = {
            let runtime = self.lock_runtime();
            runtime.clash_api_clone()
        }
        .ok_or_else(|| crate::error::AppError::Core("内核未启动，无法关闭连接".into()))?;

        api.close_all_connections()?;
        app_log::info("connections", "all active connections closed");
        Ok(())
    }

    /// Read Mihomo's live Clash policy groups. The generated YAML is not the
    /// UI source of truth: `now` can change inside the kernel at any time.
    pub fn list_mihomo_proxy_groups_serialized(
        &self,
    ) -> AppResult<Vec<crate::api::ClashProxyGroup>> {
        let _operation = self.begin_core_transition()?;
        let (is_mihomo, outbound_mode) = self.with_store(|store| {
            Ok((
                crate::core::CoreKind::parse(&store.settings.core_type)
                    == crate::core::CoreKind::Mihomo,
                store.settings.outbound_mode,
            ))
        })?;
        if !is_mihomo {
            return Err(crate::error::AppError::Core(
                "策略组仅在 Mihomo 内核下可用".into(),
            ));
        }
        let api = self
            .lock_runtime()
            .clash_api_clone()
            .ok_or_else(|| crate::error::AppError::Core("Mihomo 内核尚未启动".into()))?;
        let mut groups = api.list_proxy_groups()?;
        Self::filter_mihomo_groups(&mut groups, outbound_mode);
        self.attach_mihomo_group_labels(&mut groups)?;
        Ok(groups)
    }

    /// Switch one live Mihomo selector after validating the requested member
    /// against the kernel's own `/proxies` response.
    pub fn select_mihomo_proxy_group_serialized(
        &self,
        group: &str,
        member: &str,
    ) -> AppResult<Vec<crate::api::ClashProxyGroup>> {
        let _operation = self.begin_core_transition()?;
        let (is_mihomo, close_after_switch, outbound_mode) = self.with_store(|store| {
            Ok((
                crate::core::CoreKind::parse(&store.settings.core_type)
                    == crate::core::CoreKind::Mihomo,
                store.settings.close_connections_on_switch,
                store.settings.outbound_mode,
            ))
        })?;
        if !is_mihomo {
            return Err(crate::error::AppError::Core(
                "策略组仅在 Mihomo 内核下可用".into(),
            ));
        }
        let api = self
            .lock_runtime()
            .clash_api_clone()
            .ok_or_else(|| crate::error::AppError::Core("Mihomo 内核尚未启动".into()))?;
        let mut groups = api.list_proxy_groups()?;
        Self::filter_mihomo_groups(&mut groups, outbound_mode);
        let target = groups
            .iter()
            .find(|item| item.name == group)
            .ok_or_else(|| crate::error::AppError::NotFound(group.to_string()))?;
        if !target.group_type.eq_ignore_ascii_case("selector") {
            return Err(crate::error::AppError::Core(format!(
                "{} 是自动策略组，不能手动切换",
                target.name
            )));
        }
        if !target.all.iter().any(|candidate| candidate == member) {
            return Err(crate::error::AppError::Core(
                "目标不属于该策略组，已拒绝切换".into(),
            ));
        }
        let selected_node_id = if group == MAIN_PROXY_GROUP || group == MIHOMO_GLOBAL_GROUP {
            self.with_store(|store| {
                Ok(store
                    .nodes
                    .iter()
                    .find(|stored| crate::config::outbound_tag(&stored.node) == member)
                    .map(|stored| stored.node.id.clone()))
            })?
        } else {
            None
        };
        api.select_proxy(group, member)?;
        if let Some(node_id) = selected_node_id {
            if let Err(error) = self.with_store_mut(|store| {
                apply_selected_node(&mut store.settings, node_id, true);
                Ok(())
            }) {
                app_log::warn(
                    "connections",
                    format!(
                        "mihomo policy group {group} switched to {member}, but selected node persistence failed: {error}"
                    ),
                );
            }
        }
        if close_after_switch {
            if let Err(error) = api.close_all_connections() {
                app_log::warn(
                    "connections",
                    format!("policy group switched but closing connections failed: {error}"),
                );
            }
        }
        app_log::info(
            "connections",
            format!("mihomo policy group {group} switched to {member}"),
        );
        let mut groups = api.list_proxy_groups()?;
        Self::filter_mihomo_groups(&mut groups, outbound_mode);
        self.attach_mihomo_group_labels(&mut groups)?;
        Ok(groups)
    }

    /// Mihomo always exposes a built-in GLOBAL group through the Clash API,
    /// even when the generated config is in rule mode. It is a mode control
    /// surface, not one of the subscription's rule groups, so keep it hidden
    /// unless the application is actually in global mode.
    fn filter_mihomo_groups(
        groups: &mut Vec<crate::api::ClashProxyGroup>,
        outbound_mode: crate::domain::OutboundMode,
    ) {
        match outbound_mode {
            crate::domain::OutboundMode::Rule => groups.retain(|group| group.name != "GLOBAL"),
            crate::domain::OutboundMode::Global => groups.retain(|group| group.name == "GLOBAL"),
            crate::domain::OutboundMode::Direct => groups.clear(),
        }
    }

    fn attach_mihomo_group_labels(
        &self,
        groups: &mut [crate::api::ClashProxyGroup],
    ) -> AppResult<()> {
        let (labels, order) = self.with_store(|store| {
            let mut labels = std::collections::BTreeMap::from([
                ("GLOBAL".to_string(), "🌐 GLOBAL".to_string()),
                ("proxy".to_string(), "🚀 节点选择".to_string()),
                ("auto".to_string(), "📈 自动选择".to_string()),
                ("DIRECT".to_string(), "DIRECT · 直连".to_string()),
                ("REJECT".to_string(), "REJECT · 拦截".to_string()),
                ("Satelite-DIRECT".to_string(), "DIRECT · 直连".to_string()),
            ]);
            for stored in &store.nodes {
                labels.insert(
                    crate::config::outbound_tag(&stored.node),
                    stored.node.name.clone(),
                );
            }
            if store
                .subscriptions
                .iter()
                .any(|s| s.enabled && store.mihomo_template_subscriptions.contains(&s.id))
            {
                labels.extend(store.mihomo_template.group_labels());
            }
            Ok((labels, store.mihomo_group_order.clone()))
        })?;
        let ranks: std::collections::HashMap<&str, usize> = order
            .iter()
            .enumerate()
            .map(|(i, name)| (name.as_str(), i))
            .collect();
        groups.sort_by_key(|group| {
            ranks
                .get(group.name.as_str())
                .copied()
                .unwrap_or(usize::MAX)
        });
        for group in groups {
            group.labels = labels.clone();
        }
        Ok(())
    }

    /// Run a Clash selector update without holding `runtime` across HTTP I/O.
    /// The transition guard prevents a core restart from replacing the API
    /// endpoint between cloning the handle and applying the selection.
    /// Background per-rule optimization must not disconnect unrelated traffic.
    /// Manual group changes use select_mihomo_proxy_group_serialized instead.
    pub fn select_group_live_serialized(&self, group: &str, node_tag: &str) -> AppResult<bool> {
        let _operation = self.begin_core_transition()?;
        let api = {
            let runtime = self.lock_runtime();
            runtime.clash_api_clone()
        };
        let Some(api) = api else {
            return Ok(false);
        };

        api.select_proxy(group, node_tag)?;
        app_log::info(
            "connections",
            format!("selector {group} switched to {node_tag}"),
        );
        Ok(true)
    }

    /// Select the main proxy node and persist it under the same operation
    /// guard, so a manual click and a smart-switch apply cannot overwrite one
    /// another mid-flight.
    ///
    /// Returns `(settings, restart_needed, switched_live)`. Under Xray there
    /// is no live selection API — the pick is persisted and the caller must
    /// restart the core (`restart_needed = true`).
    /// `close_if_enabled` is true for manual changes and hard failure recovery,
    /// false for routine smart optimization; the user's setting remains final.
    pub fn select_current_node_serialized(
        &self,
        node_id: &str,
        manual: bool,
        close_if_enabled: bool,
    ) -> AppResult<(crate::domain::AppSettings, bool, bool)> {
        self.select_current_node_with_resources(
            node_id,
            manual,
            close_if_enabled,
            self.resource_dir.as_deref(),
        )
    }

    pub fn select_current_node_with_resources(
        &self,
        node_id: &str,
        manual: bool,
        close_if_enabled: bool,
        resource_dir: Option<&Path>,
    ) -> AppResult<(crate::domain::AppSettings, bool, bool)> {
        // is_core_running deliberately reports false during a transition.
        // Capture it before taking the guard so a manual Xray selection of a
        // running core reliably schedules the restart it needs.
        let core_running = self.is_core_running();
        let _operation = self.begin_core_transition()?;
        let core_kind = {
            let kind = crate::core::CoreKind::parse(
                self.with_store(|store| Ok(store.settings.core_type.clone()))?
                    .as_str(),
            );
            kind
        };
        let (tag, previous_tag, selector_group, kernel_auto, close_after_switch, fallback_core) =
            self.with_store(|store| {
                if store.settings.runtime_source().is_custom() {
                    return Err(crate::error::AppError::Core(
                        "自写配置模式下无法切换节点".into(),
                    ));
                }
                if !manual && !store.settings.auto_select.is_smart() {
                    return Err(crate::error::AppError::Core("智能切换已关闭".into()));
                }
                let node = store
                    .find_node(node_id)
                    .ok_or_else(|| crate::error::AppError::NotFound(node_id.to_string()))?;
                // v2rayN-style compatibility handoff: Xray does not serve
                // AnyTLS/TUIC (or a few incompatible transport shapes), but the
                // bundled sing-box generated-config path does. A *manual* user
                // selection may therefore switch cores; background smart
                // selection remains constrained to the currently chosen core.
                let fallback_core = if manual {
                    let chosen = crate::core_selection::main_core_for_node(store, node)?;
                    (chosen != core_kind).then_some(chosen)
                } else {
                    None
                };
                if core_kind.native_node_unsupported_reason(node).is_some()
                    && fallback_core.is_none()
                    && !crate::runtime::delegated_node_ids(
                        &store.settings,
                        &store.chains,
                        &store.enabled_nodes(),
                    )
                    .contains(&node.id)
                {
                    return Err(crate::error::AppError::Core(format!(
                        "{} 内核不支持该节点（协议/传输/REALITY 限制），请切换内核或选择其他节点",
                        core_kind.display_name()
                    )));
                }
                let selector_group = if core_kind == crate::core::CoreKind::Mihomo
                    && store.settings.outbound_mode == crate::domain::OutboundMode::Global
                {
                    MIHOMO_GLOBAL_GROUP
                } else {
                    MAIN_PROXY_GROUP
                };
                Ok((
                    crate::config::outbound_tag(node),
                    store
                        .settings
                        .current_node_id
                        .as_deref()
                        .and_then(|id| store.find_node(id))
                        .map(crate::config::outbound_tag),
                    selector_group,
                    fallback_core.is_none()
                        && manual
                        && store.settings.auto_select.is_kernel()
                        && selector_group == MAIN_PROXY_GROUP,
                    fallback_core.is_none()
                        && matches!(
                            core_kind,
                            crate::core::CoreKind::SingBox | crate::core::CoreKind::Mihomo
                        )
                        && close_if_enabled
                        && store.settings.close_connections_on_switch,
                    fallback_core,
                ))
            })?;
        if let Some(kind) = fallback_core {
            crate::core_selection::ensure_core_present(
                &self.app_data_dir,
                resource_dir.or(self.resource_dir.as_deref()),
                kind,
            )?;
        }
        if manual && fallback_core.is_none() && core_kind == crate::core::CoreKind::SingBox {
            self.with_store(|store| {
                crate::core_selection::ensure_sidecars_present(
                    &self.app_data_dir,
                    resource_dir.or(self.resource_dir.as_deref()),
                    store,
                )
            })?;
        }
        let api = {
            let mut runtime = self.lock_runtime();
            runtime.core.poll();
            runtime.clash_api_clone()
        };
        // Kernel-auto main group is urltest: PUT /proxies would 400. Persist the
        // manual pick; the caller rebuilds a selector group via core restart.
        // Xray has no selection API at all — same restart path. sing-box and
        // Mihomo both select live through the local selector control endpoint.
        let selected_live =
            if fallback_core.is_some() || core_kind == crate::core::CoreKind::Xray || kernel_auto {
                false
            } else if let Some(api) = api.as_ref() {
                sync_main_selector(
                    api,
                    selector_group,
                    &tag,
                    close_after_switch,
                    "manual node selection",
                )?;
                true
            } else {
                false
            };

        let node_id = node_id.to_string();
        let persisted = self.with_store_mut(|store| {
            if manual && store.settings.preferred_core_type.is_none() {
                store.settings.preferred_core_type = Some(store.settings.core_type.clone());
            }
            if let Some(fallback) = fallback_core {
                store.settings.core_type = fallback.as_str().to_string();
                store.settings.enforce_multi_core_scope();
            }
            let was_kernel = apply_selected_node(&mut store.settings, node_id, manual);
            store.remember_current_node();
            Ok((store.settings.clone(), was_kernel))
        });
        let (settings, was_kernel) = match persisted {
            Ok(result) => result,
            Err(error) => {
                if selected_live {
                    if let (Some(api), Some(previous)) = (api.as_ref(), previous_tag.as_deref()) {
                        if let Err(rollback) = sync_main_selector(
                            api,
                            selector_group,
                            previous,
                            false,
                            "restore selection after failed save",
                        ) {
                            return Err(crate::error::AppError::Core(format!(
                                "{error}; restore previous selection failed: {rollback}"
                            )));
                        }
                    }
                }
                return Err(error);
            }
        };
        if let Some(fallback) = fallback_core {
            app_log::info(
                "core",
                format!(
                    "selected node requires a compatible core; active core automatically switched to {}",
                    fallback.display_name()
                ),
            );
        }
        // If a core is running but the local selector endpoint was unavailable,
        // restart so the persisted node cannot leave traffic on the old one.
        // This includes Xray, which has no live selector API.
        let restart_needed =
            was_kernel || fallback_core.is_some() || (!selected_live && core_running);
        Ok((settings, restart_needed, selected_live))
    }

    /// When auto_select=kernel, read Clash API group `now` and persist as current_node_id.
    pub fn schedule_kernel_selection_sync(app: tauri::AppHandle) {
        use tauri::Manager;

        let Some(state) = app.try_state::<AppState>() else {
            return;
        };
        let kernel_mode = state
            .with_store(|store| {
                Ok(store.settings.auto_select == crate::domain::AutoSelectMode::Kernel)
            })
            .unwrap_or(false);
        if !kernel_mode
            || state.is_core_transitioning()
            || !recover_lock(&state.kernel_selection_poll, "kernel_selection_poll")
                .try_start(Instant::now())
        {
            return;
        }

        tauri::async_runtime::spawn_blocking(move || {
            if let Some(state) = app.try_state::<AppState>() {
                state.sync_kernel_selection_outside_runtime_lock();
                recover_lock(&state.kernel_selection_poll, "kernel_selection_poll").finish();
            }
        });
    }

    /// Mirror the kernel urltest selection without holding Runtime during HTTP.
    fn sync_kernel_selection_outside_runtime_lock(&self) {
        use crate::config::outbound_tag;
        use crate::domain::AutoSelectMode;

        let (auto_select, selector_group) = match self.with_store(|store| {
            let core_kind = crate::core::CoreKind::parse(&store.settings.core_type);
            let selector_group = if core_kind == crate::core::CoreKind::Mihomo
                && store.settings.outbound_mode == crate::domain::OutboundMode::Global
            {
                MIHOMO_GLOBAL_GROUP
            } else {
                MAIN_PROXY_GROUP
            };
            Ok((store.settings.auto_select, selector_group))
        }) {
            Ok(value) => value,
            Err(_) => return,
        };
        if auto_select != AutoSelectMode::Kernel {
            return;
        }

        let (api, metrics) = {
            let mut runtime = self.lock_runtime();
            runtime.core.poll();
            if !runtime.core.is_running() {
                return;
            }
            (runtime.api_clone(), runtime.xray_metrics_clone())
        };
        // sing-box / mihomo: read the urltest group's `now` directly.
        // Xray: no selection API exists — infer the balancer's live pick from
        // the per-outbound stats counters (the picked outbound is the one
        // whose counters grow between polls; idle polls keep the last pick).
        // XrayMetrics only exists in Xray mode, so its presence is the check.
        let now_tag = if let Some(api) = api {
            match api.proxy_group_now_with_timeout(selector_group, KERNEL_SELECTION_HTTP_TIMEOUT) {
                Ok(Some(group)) if group == "auto" => api
                    .proxy_group_now_with_timeout("auto", KERNEL_SELECTION_HTTP_TIMEOUT)
                    .ok()
                    .flatten(),
                Ok(tag) => tag,
                Err(_) => return,
            }
        } else if let Some(metrics) = metrics {
            metrics.dominant_outbound_tag()
        } else {
            return;
        };
        let Some(tag) = now_tag else {
            return;
        };

        let node_id = match self.with_store(|store| {
            Ok(store
                .nodes
                .iter()
                .find(|n| outbound_tag(&n.node) == tag)
                .map(|n| n.node.id.clone()))
        }) {
            Ok(id) => id,
            Err(_) => return,
        };
        let Some(node_id) = node_id else {
            return;
        };

        let changed = self
            .with_store(|s| Ok(s.settings.current_node_id.as_deref() != Some(node_id.as_str())))
            .unwrap_or(false);
        if !changed {
            return;
        }

        let persisted = self.with_store_mut(|store| {
            // An HTTP poll can finish after the user switched profiles or
            // left kernel-auto mode. Do not overwrite the restored selection.
            if store.settings.auto_select != AutoSelectMode::Kernel
                || store.settings.runtime_source().is_custom()
                || !store.enabled_nodes().iter().any(|node| node.id == node_id)
            {
                return Ok(false);
            }
            store.settings.current_node_id = Some(node_id.clone());
            store.remember_current_node();
            Ok(true)
        });
        match persisted {
            Ok(true) => {}
            Ok(false) => return,
            Err(e) => {
                app_log::warn(
                    "auto_select",
                    format!("persist kernel selection failed: {e}"),
                );
                return;
            }
        }
        app_log::info(
            "auto_select",
            format!("kernel urltest now → node {node_id} ({tag})"),
        );
    }

    pub fn shutdown_runtime(&self) {
        let mut runtime = self.lock_runtime();
        if runtime.shutdown() {
            drop(runtime);
            if let Err(error) = self.cleanup_stale_system_proxy() {
                app_log::warn(
                    "system_proxy",
                    format!("shutdown ownership cleanup failed: {error}"),
                );
            }
        }
    }

    /// The Flutter backend stays alive when its window is in the tray. Restore
    /// system proxy settings if its managed listener died while the UI was hidden.
    #[cfg(all(windows, feature = "flutter-preview"))]
    pub(crate) fn restore_preview_proxy_after_core_exit(&self) {
        if !self
            .proxy_status()
            .is_ok_and(|status| status.system_proxy && !status.running)
        {
            return;
        }
        let Ok(_transition) = self.begin_core_transition() else {
            return;
        };
        let mut runtime = self.lock_runtime();
        runtime.core.poll();
        if runtime.core.is_running() || !runtime.system_proxy_on {
            return;
        }
        let store = self.lock_store();
        match runtime.set_system_proxy(&store, false) {
            Ok(status) => {
                self.clear_proxy_ownership();
                self.cache_status(&status);
            }
            Err(error) => app_log::warn("system_proxy", format!("恢复系统代理失败：{error}")),
        }
    }

    pub fn cleanup_stale_system_proxy(&self) -> AppResult<bool> {
        let mixed_port = self.with_store(|store| Ok(store.settings.mixed_port))?;
        crate::proxy::cleanup_stale_owned_proxy(&self.app_data_dir, mixed_port)
    }

    fn record_proxy_ownership(&self, port: u16) {
        if let Err(error) = crate::proxy::record_ownership(&self.app_data_dir, "127.0.0.1", port) {
            app_log::error("system_proxy", format!("record ownership failed: {error}"));
        }
    }

    fn clear_proxy_ownership(&self) {
        if let Err(error) = crate::proxy::clear_ownership(&self.app_data_dir) {
            app_log::warn("system_proxy", format!("clear ownership failed: {error}"));
        }
    }

    pub fn is_core_running(&self) -> bool {
        // Background schedulers must skip work while the endpoint is being
        // replaced; waiting here can occupy an async worker for 6–10 seconds.
        if self.is_core_transitioning() {
            return false;
        }

        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return self.cached_status().running,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        runtime.core.poll();
        let running = runtime.core.is_running();
        let core_state = runtime.core.state();
        drop(runtime);

        let mut cached = recover_lock(&self.status_cache, "status_cache");
        cached.running = running;
        cached.core_state = core_state;
        if !running {
            cached.clear_traffic_rates();
        }
        running
    }

    pub fn set_system_proxy(
        &self,
        enabled: bool,
        resource_dir: Option<&Path>,
    ) -> AppResult<ProxyStatus> {
        self.set_capture_mode(if enabled { "system" } else { "off" }, resource_dir)
    }

    /// Toggle TUN mode. When core is running, regenerate config and restart.
    pub fn set_tun_enabled(
        &self,
        enabled: bool,
        resource_dir: Option<&Path>,
    ) -> AppResult<ProxyStatus> {
        self.set_capture_mode(if enabled { "tun" } else { "off" }, resource_dir)
    }

    /// Traffic capture mode (mutually exclusive): `off` | `system` | `tun`.
    ///
    /// - off: system proxy off, TUN off  
    /// - system: TUN off, system proxy on  
    /// - tun: system proxy off, TUN on  
    pub fn set_capture_mode(
        &self,
        mode: &str,
        resource_dir: Option<&Path>,
    ) -> AppResult<ProxyStatus> {
        let _transition = self.begin_core_transition()?;
        let mode = crate::domain::CaptureMode::parse(mode).ok_or_else(|| {
            crate::error::AppError::Core("capture mode must be off | system | tun".into())
        })?;
        let mut runtime = self.lock_runtime();
        let _persistence = self.lock_store_persistence();
        let mut store = self.lock_store();
        runtime.core.poll();

        if store.settings.runtime_source().is_custom() && mode == crate::domain::CaptureMode::Tun {
            return Err(crate::error::AppError::Core(
                "自写配置模式下无法改写 TUN，请在配置文件里自行声明".into(),
            ));
        }
        let want_tun = mode == crate::domain::CaptureMode::Tun;
        let want_sys = should_enable_system_proxy(mode, runtime.core.is_running());
        let tun_now = store.settings.tun_enabled;
        let sys_now = runtime.system_proxy_on;
        let previous_mode = store.settings.capture_mode;

        // Runtime state is process-local. After an unclean exit it may say
        // "off" while the OS still points at our dead loopback endpoint.
        if !want_sys && !sys_now {
            if crate::proxy::cleanup_stale_owned_proxy(
                &self.app_data_dir,
                store.settings.mixed_port,
            )? {
                app_log::warn(
                    "system_proxy",
                    "cleared stale owned proxy while switching off",
                );
            }
        }

        if tun_now == want_tun && sys_now == want_sys && store.settings.capture_mode == mode {
            let status = runtime.status(&store);
            self.cache_status(&status);
            return Ok(status);
        }

        store.settings.capture_mode = mode;

        // 1) TUN setting / restart first (heavier).
        if tun_now != want_tun {
            store.settings.tun_enabled = want_tun;
            store.save(&self.store_path)?;
            if runtime.core.is_running() {
                self.mark_cached_core_state(CoreState::Starting);
                runtime.restart_core(&self.app_data_dir, resource_dir, &mut store)?;
                store.save(&self.store_path)?;
            }
        }

        // 2) System proxy follows the selected mode only while the managed
        // core is actually running. Persisting "system" while stopped must
        // never replace another working proxy with our dead loopback port.
        if runtime.system_proxy_on != want_sys {
            runtime.set_system_proxy(&store, want_sys)?;
        }

        if want_sys && runtime.system_proxy_on {
            self.record_proxy_ownership(store.settings.mixed_port);
        } else if !want_sys {
            self.clear_proxy_ownership();
        }

        store.save(&self.store_path)?;

        let status = runtime.status(&store);
        self.cache_status(&status);
        app_log::info(
            "settings",
            format!(
                "capture_mode {} → {}",
                previous_mode.as_str(),
                mode.as_str()
            ),
        );
        log_proxy_status("capture mode applied", &status);
        Ok(status)
    }

    /// Clash-style rule / global / direct. Restarts core when running.
    pub fn set_outbound_mode(
        &self,
        mode: crate::domain::OutboundMode,
        resource_dir: Option<&Path>,
    ) -> AppResult<ProxyStatus> {
        let _transition = self.begin_core_transition()?;
        let mut runtime = self.lock_runtime();
        let _persistence = self.lock_store_persistence();
        let mut store = self.lock_store();

        if store.settings.runtime_source().is_custom() {
            return Err(crate::error::AppError::Core(
                "自写配置模式下无法切换规则 / 全局 / 直连".into(),
            ));
        }
        if store.settings.outbound_mode == mode {
            let status = runtime.status(&store);
            self.cache_status(&status);
            return Ok(status);
        }
        let previous_mode = store.settings.outbound_mode;
        store.settings.outbound_mode = mode;
        store.save(&self.store_path)?;

        runtime.core.poll();
        if runtime.core.is_running() {
            self.mark_cached_core_state(CoreState::Starting);
            let status = match runtime.restart_core(&self.app_data_dir, resource_dir, &mut store) {
                Ok(status) => status,
                Err(error) => {
                    // A mode change rewrites the generated config and then
                    // restarts the core. Do not leave the requested mode
                    // persisted when validation/startup fails: the UI would
                    // show the new mode while the old core is gone, and the
                    // next retry would keep using the broken config.
                    let apply_error = error.to_string();
                    store.settings.outbound_mode = previous_mode;
                    let restore_error = store.save(&self.store_path).err();

                    // Rebuild the last known-good mode so a failed switch
                    // does not strand system proxy/TUN on a stopped core.
                    match runtime.restart_core(&self.app_data_dir, resource_dir, &mut store) {
                        Ok(rollback_status) => {
                            if let Err(save_error) = store.save(&self.store_path) {
                                app_log::warn(
                                    "settings",
                                    format!("outbound mode rollback save failed: {save_error}"),
                                );
                            }
                            self.cache_status(&rollback_status);
                            let detail = restore_error
                                .map(|save_error| format!("；恢复设置也失败：{save_error}"))
                                .unwrap_or_default();
                            return Err(crate::error::AppError::Core(format!(
                                "切换出站模式失败：{apply_error}；已恢复 {} 模式{detail}",
                                previous_mode.as_str()
                            )));
                        }
                        Err(rollback_error) => {
                            self.mark_cached_core_error(&rollback_error.to_string());
                            let detail = restore_error
                                .map(|save_error| format!("；恢复设置也失败：{save_error}"))
                                .unwrap_or_default();
                            return Err(crate::error::AppError::Core(format!(
                                "切换出站模式失败：{apply_error}；恢复 {} 模式也失败：{rollback_error}{detail}",
                                previous_mode.as_str()
                            )));
                        }
                    }
                }
            };
            store.save(&self.store_path)?;
            self.cache_status(&status);
            app_log::info(
                "settings",
                format!(
                    "outbound_mode {} → {}",
                    previous_mode.as_str(),
                    mode.as_str()
                ),
            );
            log_proxy_status("outbound mode applied", &status);
            Ok(status)
        } else {
            let status = runtime.status(&store);
            self.cache_status(&status);
            app_log::info(
                "settings",
                format!(
                    "outbound_mode {} → {}",
                    previous_mode.as_str(),
                    mode.as_str()
                ),
            );
            Ok(status)
        }
    }

    /// User-triggered clash_api secret rotation. Persists a new secret and
    /// restarts a running core so the regenerated config picks it up.
    pub fn regenerate_api_secret(
        &self,
        resource_dir: Option<&Path>,
    ) -> AppResult<crate::domain::AppSettings> {
        let _transition = self.begin_core_transition()?;
        let mut runtime = self.lock_runtime();
        let _persistence = self.lock_store_persistence();
        let mut store = self.lock_store();

        if store.settings.runtime_source().is_custom() {
            return Err(crate::error::AppError::Core(
                "自写配置模式下无法重新生成密钥，请在配置文件里自行修改".into(),
            ));
        }

        store.settings.clash_api_secret = Some(crate::config::generate_api_secret());
        store.save(&self.store_path)?;

        runtime.core.poll();
        if runtime.core.is_running() {
            self.mark_cached_core_state(CoreState::Starting);
            runtime.restart_core(&self.app_data_dir, resource_dir, &mut store)?;
            store.save(&self.store_path)?;
        }
        let status = runtime.status(&store);
        self.cache_status(&status);

        Ok(store.settings.clone())
    }

    /// Last observed core state from the status cache; `is_core_running`
    /// refreshes it as a side effect (and reaps a dead child first).
    pub fn cached_core_state(&self) -> CoreState {
        self.cached_status().core_state
    }

    /// Poll the companion sidecars (reap dead children, read liveness),
    /// best-effort: `None` when the runtime lock is contended — the watchdog
    /// just skips that tick instead of blocking an async worker. Returns one
    /// snapshot per sidecar core kind the runtime currently tracks.
    pub fn poll_sidecar(&self) -> Option<Vec<(crate::core::CoreKind, bool, CoreState)>> {
        let mut runtime = match self.runtime.try_lock() {
            Ok(runtime) => runtime,
            Err(TryLockError::WouldBlock) => return None,
            Err(TryLockError::Poisoned(poisoned)) => {
                app_log::error("lock", "runtime lock was poisoned — recovering");
                poisoned.into_inner()
            }
        };
        Some(runtime.poll_sidecars())
    }
}

// —— core watchdog ——————————————————————————————————————————————

/// A core that flips running → error without a user-initiated stop is
/// auto-restarted through the regular debounced apply-and-restart path.
/// Motivated by a field incident of a core exiting silently (code 1,
/// no log line) minutes after start; generic across cores. An attempt
/// budget inside a rolling window keeps a config-error death-loop from
/// spinning forever — after the budget is spent the core stays down and
/// the error surfaces in the UI as before.
const WATCHDOG_POLL_MS: u64 = 2000;
const WATCHDOG_MAX_ATTEMPTS: usize = 3;
const WATCHDOG_WINDOW: Duration = Duration::from_secs(600);

/// Backend → frontend push for core lifecycle edges. Polling alone leaves
/// the UI stale while the window is hidden, while the runtime lock is busy
/// (get_proxy_status serves its cache), or while capture switches skip the
/// poll — an unexpected core exit must reach the UI within one watchdog
/// tick instead. The payload is a hint; the frontend re-fetches full status.
const CORE_STATUS_EVENT: &str = "core-status-changed";

#[derive(Clone, serde::Serialize)]
struct CoreStatusChangedEvent {
    running: bool,
    core_state: CoreState,
    sidecar_running: bool,
    /// Alive sidecar core kinds (e.g. `["xray","mihomo"]`); the frontend
    /// uses it for per-core indicators, `sidecar_running` for "any".
    sidecar_kinds: Vec<String>,
}

/// Accepted stored-latency changes are emitted as a small batch, allowing all
/// mounted views to reflect manual and background probes without a reload.
const NODE_LATENCY_EVENT: &str = "node-latency-changed";

#[derive(Clone, serde::Serialize)]
pub struct NodeLatencyChange {
    pub id: String,
    pub name: String,
    pub latency_ms: Option<u32>,
    pub latency_at: Option<i64>,
    pub latency_error: Option<String>,
    /// `clash_api` / isolated `*_http` (proxy path), or `tcp` (reachability).
    pub method: String,
}

/// Some latency writers run beneath smart-switch helpers and receive no Tauri
/// argument. Register one process-wide handle during setup for their
/// best-effort UI notifications; unit tests safely have no handle.
static APP_HANDLE: std::sync::OnceLock<tauri::AppHandle> = std::sync::OnceLock::new();

pub fn set_app_handle(app: tauri::AppHandle) {
    let _ = APP_HANDLE.set(app);
}

type PreviewLatencySink = std::sync::Arc<dyn Fn(&[NodeLatencyChange]) + Send + Sync>;
static PREVIEW_LATENCY_SINK: Mutex<Option<PreviewLatencySink>> = Mutex::new(None);

pub(crate) struct PreviewLatencySinkGuard;

impl Drop for PreviewLatencySinkGuard {
    fn drop(&mut self) {
        let mut slot = PREVIEW_LATENCY_SINK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *slot = None;
    }
}

pub(crate) fn install_preview_latency_sink(sink: PreviewLatencySink) -> PreviewLatencySinkGuard {
    let mut slot = PREVIEW_LATENCY_SINK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    *slot = Some(sink);
    PreviewLatencySinkGuard
}

pub fn emit_node_latency_changes(changes: &[NodeLatencyChange]) {
    if changes.is_empty() {
        return;
    }
    if let Some(app) = APP_HANDLE.get() {
        use tauri::Emitter;
        let _ = app.emit(NODE_LATENCY_EVENT, changes.to_vec());
    }
    let sink = PREVIEW_LATENCY_SINK
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clone();
    if let Some(sink) = sink {
        sink(changes);
    }
}

/// Pure decision core (unit-tested): restart only on the running→not-running
/// edge, only for the `Error` state (a deliberate stop lands on `Stopped`),
/// never during a core transition, and only within the attempt budget.
fn watchdog_should_restart(
    was_running: bool,
    now_running: bool,
    transitioning: bool,
    core_state: CoreState,
    attempts_in_window: usize,
) -> bool {
    !now_running
        && was_running
        && !transitioning
        && core_state == CoreState::Error
        && attempts_in_window < WATCHDOG_MAX_ATTEMPTS
}

/// Pure revival gate (unit-tested): only a dead core whose cached state is
/// `Error` — i.e. an unexpected exit, not a user stop — may be auto-revived.
fn should_revive_dead_core(running: bool, core_state: CoreState) -> bool {
    !running && core_state == CoreState::Error
}

/// Per-sidecar-kind watchdog state: last-seen liveness plus the restart
/// budget window. A sidecar that isn't tracked this tick reads as
/// not-running, which only ever clears its edge — no spurious restarts.
struct SidecarWatch {
    kind: CoreKind,
    was_running: bool,
    attempts: Vec<Instant>,
}

impl SidecarWatch {
    fn new(kind: CoreKind) -> Self {
        Self {
            kind,
            was_running: false,
            attempts: Vec::new(),
        }
    }
}

pub fn spawn_core_watchdog(app: tauri::AppHandle) {
    use tauri::{Emitter, Manager};
    std::thread::Builder::new()
        .name("core-watchdog".into())
        .spawn(move || {
            let mut was_running = false;
            let mut was_core_state = CoreState::Stopped;
            let mut attempts: Vec<Instant> = Vec::new();
            // Companion sidecars get their own edge/budget tracking: they
            // crash independently of the main core (which stays Running),
            // so the main-core inputs alone never see the failure. One
            // watch per sidecar core kind.
            let mut sidecar_watches: Vec<SidecarWatch> = [CoreKind::Xray, CoreKind::Mihomo]
                .into_iter()
                .map(SidecarWatch::new)
                .collect();
            loop {
                std::thread::sleep(Duration::from_millis(WATCHDOG_POLL_MS));
                let Some(state) = app.try_state::<AppState>() else {
                    continue;
                };
                // is_core_running also reaps a dead child, flipping the
                // cached state to error before we read it.
                let now_running = state.is_core_running();
                let transitioning = state.is_core_transitioning();
                let core_state = state.cached_core_state();
                let sidecars = state.poll_sidecar().unwrap_or_default();
                let now = Instant::now();
                attempts.retain(|t| now.duration_since(*t) < WATCHDOG_WINDOW);

                let sidecar_snapshot = |kind: CoreKind| {
                    sidecars
                        .iter()
                        .find(|(k, _, _)| *k == kind)
                        .map(|&(_, running, _)| running)
                        .unwrap_or(false)
                };
                let sidecar_kinds: Vec<String> = sidecars
                    .iter()
                    .filter(|(_, running, _)| *running)
                    .map(|(kind, _, _)| kind.as_str().to_string())
                    .collect();
                let sidecar_running = !sidecar_kinds.is_empty();
                let sidecar_edge = sidecar_watches.iter().any(|w| {
                    sidecar_snapshot(w.kind) != w.was_running
                });

                // Announce lifecycle edges (death, revival, restart) so the
                // frontend can resync immediately instead of waiting for its
                // next poll. Emitted before the restart request below, so the
                // event reflects the observed edge, not the post-revival state.
                if now_running != was_running
                    || core_state != was_core_state
                    || sidecar_edge
                {
                    let _ = app.emit(
                        CORE_STATUS_EVENT,
                        CoreStatusChangedEvent {
                            running: now_running,
                            core_state,
                            sidecar_running,
                            sidecar_kinds,
                        },
                    );
                }

                if watchdog_should_restart(
                    was_running,
                    now_running,
                    transitioning,
                    core_state,
                    attempts.len(),
                ) {
                    attempts.push(now);
                    app_log::warn(
                        "core",
                        format!(
                            "core died unexpectedly (state {core_state:?}) — auto-restarting (attempt {}/{WATCHDOG_MAX_ATTEMPTS} in {}s)",
                            attempts.len(),
                            WATCHDOG_WINDOW.as_secs()
                        ),
                    );
                    // Forced: the core is already dead, and the regular
                    // restart path skips dead cores by design. This flag is
                    // what makes the auto-restart actually restart.
                    crate::rule_apply::request_forced_restart(app.clone(), Vec::new());
                }
                was_running = now_running;
                was_core_state = core_state;

                // Sidecar watchdog: only meaningful while the main core is
                // up (stop paths tear the sidecars down with it, landing on
                // Stopped, which the edge check rejects).
                if !now_running {
                    for w in &mut sidecar_watches {
                        w.was_running = false;
                    }
                    continue;
                }
                for w in &mut sidecar_watches {
                    let Some(&(_, running, sidecar_state)) =
                        sidecars.iter().find(|(k, _, _)| *k == w.kind)
                    else {
                        w.was_running = false;
                        continue;
                    };
                    w.attempts.retain(|t| now.duration_since(*t) < WATCHDOG_WINDOW);
                    if watchdog_should_restart(
                        w.was_running,
                        running,
                        transitioning,
                        sidecar_state,
                        w.attempts.len(),
                    ) {
                        w.attempts.push(now);
                        app_log::warn(
                            "core",
                            format!(
                                "{} sidecar died unexpectedly (state {sidecar_state:?}) — auto-restarting (attempt {}/{WATCHDOG_MAX_ATTEMPTS} in {}s)",
                                w.kind.display_name(),
                                w.attempts.len(),
                                WATCHDOG_WINDOW.as_secs()
                            ),
                        );
                        crate::rule_apply::request_forced_restart(app.clone(), Vec::new());
                    }
                    w.was_running = running;
                }
            }
        })
        .ok();
}

#[cfg(test)]
mod latency_tests {
    use super::*;
    use crate::services::latency::LatencyResult;

    fn store_and_result(method: &str) -> (AppStore, LatencyResult) {
        let node = crate::subscription::parse_singbox_json(
            r#"{"outbounds":[{"type":"trojan","tag":"test","server":"example.com",
                "server_port":443,"password":"test"}]}"#,
        )
        .unwrap()
        .nodes
        .remove(0);
        let result = LatencyResult {
            id: node.id.clone(),
            name: node.name.clone(),
            latency_ms: None,
            error: Some("timeout: timeout".into()),
            tested_at: 100,
            method: method.into(),
        };
        let mut store = AppStore::default();
        let mut stored = serde_json::to_value(node).unwrap();
        stored["subscription_id"] = serde_json::json!("sub");
        store.nodes.push(serde_json::from_value(stored).unwrap());
        (store, result)
    }

    #[test]
    fn accepted_latency_changes_sync_errors_and_filter_tcp_for_every_real_method() {
        for method in ["clash_api", "xray_http", "singbox_http", "mihomo_http"] {
            for latency in [Some(42), None] {
                let (mut store, mut result) = store_and_result(method);
                result.latency_ms = latency;
                let changes = AppState::accepted_latency_changes(&mut store, &[result.clone()]);
                assert_eq!(changes.len(), 1);
                let change = &changes[0];
                let stored = &store.nodes[0];
                assert_eq!(change.id, stored.node.id);
                assert_eq!(change.name, stored.node.name);
                assert_eq!(change.latency_ms, stored.node.latency_ms);
                assert_eq!(change.latency_at, stored.node.latency_at);
                assert_eq!(
                    Some(change.method.as_str()),
                    stored.latency_method.as_deref()
                );
                assert_eq!(change.latency_error, stored.latency_error);
                let expected = if latency.is_none() {
                    Some("timeout: timeout")
                } else {
                    None
                };
                assert_eq!(change.latency_error.as_deref(), expected);
                let payload = serde_json::to_value(change).unwrap();
                assert_eq!(payload["latency_error"], serde_json::json!(expected));
                let before = serde_json::to_value(&store.nodes[0]).unwrap();
                result.method = "tcp".into();
                result.tested_at = 200;
                result.error = Some("tcp: timeout".into());
                for tcp_latency in [Some(1), None] {
                    result.latency_ms = tcp_latency;
                    assert!(
                        AppState::accepted_latency_changes(&mut store, &[result.clone()])
                            .is_empty()
                    );
                    assert_eq!(serde_json::to_value(&store.nodes[0]).unwrap(), before);
                }
            }
        }
    }

    #[test]
    fn accepted_latency_changes_clear_old_errors_and_ignore_invalid_results() {
        let (mut store, mut result) = store_and_result("xray_http");
        AppState::accepted_latency_changes(&mut store, &[result.clone()]);
        for error in [Some("connection: refused"), None] {
            result.error = error.map(str::to_owned);
            result.tested_at += 1;
            let changes = AppState::accepted_latency_changes(&mut store, &[result.clone()]);
            assert_eq!(changes[0].latency_error.as_deref(), error);
            assert_eq!(store.nodes[0].latency_error.as_deref(), error);
        }
        result.latency_ms = Some(12);
        result.error = Some("stale error on success".into());
        let changes = AppState::accepted_latency_changes(&mut store, &[result.clone()]);
        assert_eq!(changes[0].latency_error, None);
        assert_eq!(store.nodes[0].latency_error, None);
        assert_eq!(
            serde_json::to_value(&changes[0]).unwrap()["latency_error"],
            serde_json::Value::Null
        );
        let before = serde_json::to_value(&store.nodes).unwrap();
        result.method = "invalid_method".into();
        let mut empty = result.clone();
        empty.method = "mihomo_http".into();
        empty.id.clear();
        let mut missing = empty.clone();
        missing.id = "missing".into();
        assert!(
            AppState::accepted_latency_changes(&mut store, &[result, empty, missing]).is_empty()
        );
        assert_eq!(serde_json::to_value(&store.nodes).unwrap(), before);
    }

    #[test]
    fn accepted_unsupported_and_legacy_errors_match_safe_stored_values() {
        for (method, error, expected) in [
            ("unsupported", "unsupported: 此节点参数不受支持", Some("unsupported: 此节点参数不受支持")),
            ("unsupported", "QUIC-only protocol: no TCP port to ping — use the real-latency test with the core running", Some("unsupported: QUIC-only 协议没有可供 TCP Ping 的端口")),
            ("unsupported", "core not running: start the proxy to test this protocol", Some("unsupported: 请先启动代理以测试此协议")),
            ("tcp", "timeout", Some("timeout: 测速请求超时")),
            ("clash_api", "raw stderr SECRET", None),
            ("unsupported", "raw stderr SECRET", None),
        ] {
            let (mut store, mut result) = store_and_result(method);
            result.error = Some(error.into());
            let changes = AppState::accepted_latency_changes(&mut store, &[result]);
            assert_eq!(changes.len(), 1);
            assert_eq!(changes[0].method, method);
            assert_eq!(changes[0].latency_error.as_deref(), expected);
            assert_eq!(store.nodes[0].latency_error.as_deref(), expected);
            assert!(!serde_json::to_string(&changes).unwrap().contains("SECRET"));
        }
    }
}

#[cfg(test)]
mod watchdog_tests {
    use super::*;

    #[test]
    fn restarts_only_on_error_edge() {
        // running → error, no transition, budget left → restart.
        assert!(watchdog_should_restart(
            true,
            false,
            false,
            CoreState::Error,
            0
        ));
        // Deliberate stop lands on "stopped" → never auto-restart.
        assert!(!watchdog_should_restart(
            true,
            false,
            false,
            CoreState::Stopped,
            0
        ));
        // No edge (was already down) or mid-transition → skip.
        assert!(!watchdog_should_restart(
            false,
            false,
            false,
            CoreState::Error,
            0
        ));
        assert!(!watchdog_should_restart(
            true,
            false,
            true,
            CoreState::Error,
            0
        ));
        // Budget exhausted inside the window → skip.
        assert!(!watchdog_should_restart(
            true,
            false,
            false,
            CoreState::Error,
            WATCHDOG_MAX_ATTEMPTS
        ));
        assert!(!watchdog_should_restart(
            true,
            false,
            false,
            CoreState::Error,
            WATCHDOG_MAX_ATTEMPTS + 2
        ));
        // Still running → nothing to do.
        assert!(!watchdog_should_restart(
            true,
            true,
            false,
            CoreState::Running,
            0
        ));
    }

    #[test]
    fn revives_only_a_dead_core_in_error_state() {
        // Unexpected exit: dead + Error → the revival path may restart it.
        assert!(should_revive_dead_core(false, CoreState::Error));
        // Deliberate stop (Stopped) stays down — never auto-start.
        assert!(!should_revive_dead_core(false, CoreState::Stopped));
        // Still running, or any other state → nothing to revive.
        assert!(!should_revive_dead_core(true, CoreState::Error));
        assert!(!should_revive_dead_core(false, CoreState::Starting));
    }
}
