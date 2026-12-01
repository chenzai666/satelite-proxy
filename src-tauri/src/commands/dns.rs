//! DNS settings commands (docs/dns.md).

use crate::config::{dump_dns_rules_file, lookup_hosts};
use crate::domain::{
    read_system_hosts_entries, DnsRuleSet, DnsRuleSetKind, DnsSettings, HostsEntry,
    BUILTIN_DNS_SET_ID, SYSTEM_HOSTS_SET_ID,
};
use crate::error::{AppError, AppResult};
use crate::state::AppState;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::net::ToSocketAddrs;
use std::time::Instant;
use tauri::{AppHandle, State};

/// Export the current DNS rules to `{app_data}/data/dns/user-dns-rules.list`.
fn dump_dns_rules(state: &AppState) {
    let rules = state
        .with_store(|s| Ok(s.dns.enabled_dns_rules()))
        .unwrap_or_default();
    if let Err(e) = dump_dns_rules_file(&state.app_data_dir, &rules) {
        eprintln!("[satelite] dump dns rules: {e}");
    }
}

#[tauri::command(async)]
pub fn get_dns_settings(state: State<'_, AppState>) -> Result<DnsSettings, String> {
    get_dns_settings_for_state(&state)
}

pub(crate) fn get_dns_settings_for_state(state: &AppState) -> Result<DnsSettings, String> {
    state
        .with_store(|store| Ok(store.dns.clone()))
        .map_err(|e| e.to_string())
}

/// Read the OS hosts file into a read-only entry list (for the Hosts UI).
#[tauri::command]
pub async fn read_system_hosts() -> Result<Vec<HostsEntry>, String> {
    read_system_hosts_shared().await
}

pub(crate) async fn read_system_hosts_shared() -> Result<Vec<HostsEntry>, String> {
    tokio::task::spawn_blocking(read_system_hosts_entries)
        .await
        .map_err(|error| format!("read system hosts task: {error}"))
}

/// Replace full DNS settings. Optionally restart core when `apply` is true and running.
#[tauri::command(async)]
pub fn update_dns_settings(
    app: AppHandle,
    state: State<'_, AppState>,
    settings: DnsSettings,
    apply: Option<bool>,
) -> Result<DnsSettings, String> {
    update_dns_settings_for_state(&state, settings, None, apply.unwrap_or(true), || {
        crate::rule_apply::request_restart(app, Vec::new());
    })
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum DnsUpdateScope {
    General,
    Hosts,
}

fn merge_hosts_sets(
    current: &[DnsRuleSet],
    submitted: Vec<DnsRuleSet>,
) -> AppResult<Vec<DnsRuleSet>> {
    let saved_by_id: HashMap<_, _> = current.iter().map(|set| (set.id.as_str(), set)).collect();
    let mut seen = HashSet::new();
    let mut hosts = Vec::new();
    for mut set in submitted
        .into_iter()
        .filter(|set| set.kind == DnsRuleSetKind::Hosts)
    {
        if set.id == BUILTIN_DNS_SET_ID || !seen.insert(set.id.clone()) {
            return Err(AppError::Config("Hosts 规则集 ID 无效或重复".into()));
        }
        if let Some(saved) = saved_by_id.get(set.id.as_str()).copied() {
            if saved.kind != DnsRuleSetKind::Hosts {
                return Err(AppError::Config("Hosts 规则集 ID 与 DNS 规则集冲突".into()));
            }
            if saved.builtin || saved.read_only || saved.id == SYSTEM_HOSTS_SET_ID {
                let enabled = set.enabled;
                set = saved.clone();
                set.enabled = enabled;
            } else {
                set.builtin = saved.builtin;
                set.read_only = saved.read_only;
            }
        } else if set.builtin || set.read_only || set.id == SYSTEM_HOSTS_SET_ID {
            return Err(AppError::Config("不能添加系统或只读 Hosts 规则集".into()));
        }
        hosts.push(set);
    }
    hosts.extend(
        current
            .iter()
            .filter(|set| {
                set.kind == DnsRuleSetKind::Hosts
                    && (set.builtin || set.read_only || set.id == SYSTEM_HOSTS_SET_ID)
                    && !seen.contains(&set.id)
            })
            .cloned(),
    );

    let mut hosts = hosts.into_iter();
    let mut merged = Vec::new();
    for set in current {
        match set.kind {
            DnsRuleSetKind::Dns => merged.push(set.clone()),
            DnsRuleSetKind::Hosts => merged.extend(hosts.next()),
        }
    }
    merged.extend(hosts);
    Ok(merged)
}

pub(crate) fn update_dns_settings_for_state(
    state: &AppState,
    mut settings: DnsSettings,
    scope: Option<DnsUpdateScope>,
    apply: bool,
    rebuild: impl FnOnce(),
) -> Result<DnsSettings, String> {
    if !matches!(scope, Some(DnsUpdateScope::Hosts)) {
        settings.normalize_remote_dns();
        crate::domain::validate_remote_dns(&settings.remote_dns)?;
    }
    let dns = state
        .with_store_mut(|store| {
            match scope {
                None => {
                    settings.ensure_rule_sets();
                    store.dns = settings;
                }
                Some(DnsUpdateScope::General) => {
                    store.dns.hijack = settings.hijack;
                    store.dns.cache = settings.cache;
                    store.dns.dns_final = settings.dns_final;
                    store.dns.remote_dns = settings.remote_dns;
                    store.dns.fake_ip = settings.fake_ip;
                }
                Some(DnsUpdateScope::Hosts) => {
                    store.dns.rule_sets =
                        merge_hosts_sets(&store.dns.rule_sets, settings.rule_sets)?;
                }
            }
            Ok(store.dns.clone())
        })
        .map_err(|e| e.to_string())?;

    if scope.is_none() {
        dump_dns_rules(state);
    }

    if apply {
        rebuild();
    }

    Ok(dns)
}

/// Reset DNS rules to factory defaults (other fields unchanged).
/// Rules reset reloads `resources/dns/builtin-dns-rules.list`.
#[tauri::command(async)]
pub fn reset_dns_defaults(
    app: AppHandle,
    state: State<'_, AppState>,
    section: String,
    apply: Option<bool>,
) -> Result<DnsSettings, String> {
    reset_dns_defaults_for_state(&state, &section, apply.unwrap_or(true), || {
        crate::rule_apply::request_restart(app, Vec::new());
    })
}

pub(crate) fn reset_dns_defaults_for_state(
    state: &AppState,
    section: &str,
    apply: bool,
    rebuild: impl FnOnce(),
) -> Result<DnsSettings, String> {
    let section = section.trim().to_ascii_lowercase();

    let dns = state
        .with_store_mut(|store| {
            match section.as_str() {
                "rules" => {
                    store.dns.reset_builtin_dns_set();
                }
                other => {
                    return Err(crate::error::AppError::Config(format!(
                        "unknown DNS reset section: {other} (use rules)"
                    )));
                }
            }
            Ok(store.dns.clone())
        })
        .map_err(|e| e.to_string())?;

    dump_dns_rules(state);

    if apply {
        rebuild();
    }

    Ok(dns)
}

#[derive(Debug, Serialize)]
pub struct DnsTestResult {
    pub domain: String,
    pub ok: bool,
    pub addrs: Vec<String>,
    pub elapsed_ms: u64,
    pub error: Option<String>,
    /// Hint only — OS resolve does not reveal which sing-box server answered.
    pub note: String,
}

/// Resolve a domain for diagnostics. Enabled application Hosts entries are checked
/// first; unmatched names fall back to the OS resolver.
#[tauri::command]
pub async fn test_dns_lookup(
    state: State<'_, AppState>,
    domain: String,
) -> Result<DnsTestResult, String> {
    test_dns_lookup_for_state(&state, domain).await
}

pub(crate) async fn test_dns_lookup_for_state(
    state: &AppState,
    domain: String,
) -> Result<DnsTestResult, String> {
    let domain = domain.trim().to_string();
    if domain.is_empty() {
        return Err("domain is empty".into());
    }
    // strip scheme/path if pasted as URL
    let host = domain
        .trim_start_matches("https://")
        .trim_start_matches("http://")
        .split('/')
        .next()
        .unwrap_or(&domain)
        .split(':')
        .next()
        .unwrap_or(&domain)
        .to_string();

    let start = Instant::now();
    let hosts = state
        .with_store(|store| Ok(store.dns.effective_hosts()))
        .map_err(|e| e.to_string())?;
    let host_addrs = lookup_hosts(&hosts, &host);
    if !host_addrs.is_empty() {
        return Ok(DnsTestResult {
            domain: host,
            ok: true,
            addrs: host_addrs,
            elapsed_ms: start.elapsed().as_millis() as u64,
            error: None,
            note: "应用 Hosts 命中（精确域名匹配）".into(),
        });
    }

    tokio::task::spawn_blocking(move || {
        let query = format!("{host}:0");
        match query.to_socket_addrs() {
            Ok(iter) => {
                let mut addrs: Vec<String> = iter.map(|a| a.ip().to_string()).collect();
                addrs.sort();
                addrs.dedup();
                DnsTestResult {
                    domain: host,
                    ok: !addrs.is_empty(),
                    addrs,
                    elapsed_ms: start.elapsed().as_millis() as u64,
                    error: None,
                    note: "系统解析结果（非 sing-box 查询路径）".into(),
                }
            }
            Err(e) => DnsTestResult {
                domain: host,
                ok: false,
                addrs: vec![],
                elapsed_ms: start.elapsed().as_millis() as u64,
                error: Some(e.to_string()),
                note: "系统解析失败".into(),
            },
        }
    })
    .await
    .map_err(|error| format!("DNS lookup task: {error}"))
}

/// Read-only DNS-path diagnosis: replay the active generated rule chain and,
/// when a Clash-compatible core is running, query its live DNS endpoint too.
#[tauri::command]
pub async fn diagnose_dns(
    state: State<'_, AppState>,
    domains: Vec<String>,
) -> Result<crate::services::dns_diag::DnsDiagReport, String> {
    diagnose_dns_for_state(&state, domains).await
}

pub(crate) async fn diagnose_dns_for_state(
    state: &AppState,
    domains: Vec<String>,
) -> Result<crate::services::dns_diag::DnsDiagReport, String> {
    let input = state
        .with_store(|store| {
            Ok(crate::services::dns_diag::DnsDiagInput {
                core_type: store.settings.core_type.clone(),
                runtime_source: store.settings.runtime_source.clone(),
                tun_enabled: store.settings.tun_enabled,
                outbound_mode: store.settings.outbound_mode,
                rule_sets: store.rule_sets.clone(),
                dns: store.dns.clone(),
                data_dir: state.app_data_dir.clone(),
            })
        })
        .map_err(|error| error.to_string())?;
    let running = state.is_core_running();
    let api = state.lock_runtime().clash_api_clone();
    Ok(crate::services::dns_diag::run(input, domains, running, api).await)
}
