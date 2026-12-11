use crate::commands::{
    cached_flutter_preview_update, check_core_update_for_state,
    check_flutter_preview_update_for_state, checked_core_kind, diagnose_dns_for_state,
    download_core_for_state, get_core_info_for_state, get_dns_settings_for_state,
    read_system_hosts_shared, rebuild_restored_core, refresh_geodata_for_state,
    reset_dns_defaults_for_state, restore_bundled_core, set_core_type_for_state,
    test_dns_lookup_for_state, update_dns_settings_for_state, DnsUpdateScope, RequestRebuild,
};
use crate::core::{CoreDownloadProgress, CoreKind};
use crate::domain::DnsSettings;
use crate::state::AppState;
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::sync::Arc;

pub(crate) type CoreProgressEmitter = Arc<dyn Fn(CoreDownloadProgress) + Send + Sync>;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DnsUpdate {
    settings: DnsSettings,
    apply: Option<bool>,
    scope: DnsUpdateScope,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DnsReset {
    section: String,
    apply: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Lookup {
    domain: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Diagnose {
    domains: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CoreTarget {
    kind: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CoreCheck {
    kind: String,
    local_version: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CoreDownload {
    kind: String,
    tag: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Geodata {
    kind: String,
    force: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AppUpdateCheck {
    current_version: String,
    force: Option<bool>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AppDownload {
    version: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AppApply {
    version: String,
    ui_pid: Option<u32>,
}

fn decode<T: DeserializeOwned>(value: &Value) -> Result<T, String> {
    T::deserialize(value).map_err(|_| "设置请求参数无效".into())
}

fn response(value: impl Serialize) -> Result<Value, String> {
    serde_json::to_value(value).map_err(|_| "设置响应序列化失败".into())
}

fn domain_is_bounded(domain: &str) -> bool {
    let domain = domain.trim();
    !domain.is_empty() && domain.len() <= 2048 && !domain.chars().any(char::is_control)
}

fn valid_release_tag(tag: &str) -> bool {
    !tag.is_empty()
        && tag.len() <= 128
        && tag.as_bytes()[0].is_ascii_alphanumeric()
        && tag
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-' | b'_' | b'+'))
}

pub(crate) fn dispatch(
    state: &AppState,
    runtime: &tokio::runtime::Runtime,
    method: &str,
    params: &Value,
    rebuild: RequestRebuild<'_>,
    progress: CoreProgressEmitter,
) -> Result<Value, String> {
    let resources = state.resource_dir.as_deref();
    match method {
        "dns_get" => {
            let _: Empty = decode(params)?;
            response(get_dns_settings_for_state(state)?)
        }
        "dns_update" => {
            let args: DnsUpdate = decode(params)?;
            response(update_dns_settings_for_state(
                state,
                args.settings,
                Some(args.scope),
                args.apply.unwrap_or(true),
                rebuild,
            )?)
        }
        "dns_reset" => {
            let args: DnsReset = decode(params)?;
            response(reset_dns_defaults_for_state(
                state,
                &args.section,
                args.apply.unwrap_or(true),
                rebuild,
            )?)
        }
        "hosts_read_system" => {
            let _: Empty = decode(params)?;
            response(runtime.block_on(read_system_hosts_shared())?)
        }
        "dns_test_lookup" => {
            let args: Lookup = decode(params)?;
            if !domain_is_bounded(&args.domain) {
                return Err("请输入有效的诊断域名".into());
            }
            response(runtime.block_on(test_dns_lookup_for_state(state, args.domain))?)
        }
        "dns_diagnose" => {
            let args: Diagnose = decode(params)?;
            if args.domains.is_empty()
                || args.domains.len() > 16
                || !args.domains.iter().all(|domain| domain_is_bounded(domain))
            {
                return Err("请输入 1–16 个有效的诊断域名".into());
            }
            response(runtime.block_on(diagnose_dns_for_state(state, args.domains))?)
        }
        "core_list" => {
            let _: Empty = decode(params)?;
            let cores = [CoreKind::SingBox, CoreKind::Xray, CoreKind::Mihomo]
                .map(|kind| get_core_info_for_state(state, resources, kind))
                .into_iter()
                .collect::<Result<Vec<_>, _>>()?;
            let install_mode = resources.map(crate::flutter_app_update::detect_install_mode);
            Ok(json!({
                "cores": cores,
                "proxy_available": state.is_core_running(),
                "app_update_cache": cached_flutter_preview_update(state),
                "app_install_mode": install_mode,
            }))
        }
        "core_app_update" => {
            let args: AppUpdateCheck = decode(params)?;
            let version = args.current_version.trim();
            if version.is_empty() || version.len() > 32 || !valid_release_tag(version) {
                return Err("应用版本号无效".into());
            }
            response(runtime.block_on(check_flutter_preview_update_for_state(
                state,
                version,
                args.force.unwrap_or(false),
            ))?)
        }
        "core_app_download" => {
            let args: AppDownload = decode(params)?;
            let emit = Arc::clone(&progress);
            runtime.block_on(crate::flutter_app_update::download_and_stage_update(
                state,
                &args.version,
                move |event| emit(event),
            ))
        }
        "core_app_apply" => {
            let args: AppApply = decode(params)?;
            crate::flutter_app_update::apply_staged_update(state, &args.version, args.ui_pid)
        }
        "core_check_update" => {
            let args: CoreCheck = decode(params)?;
            let kind = checked_core_kind(&args.kind)?;
            let version = get_core_info_for_state(state, resources, kind)?.version;
            // The installed metadata remains authoritative if the caller held an older snapshot.
            let _ = args.local_version;
            response(runtime.block_on(check_core_update_for_state(state, kind, version))?)
        }
        "core_download" => {
            let args: CoreDownload = decode(params)?;
            let kind = checked_core_kind(&args.kind)?;
            if args
                .tag
                .as_deref()
                .is_some_and(|tag| !valid_release_tag(tag))
            {
                return Err("内核版本标签无效".into());
            }
            progress(CoreDownloadProgress {
                kind: kind.as_str().into(),
                stage: "preparing",
                downloaded: 0,
                total: None,
                percent: None,
                via_proxy: state.is_core_running(),
            });
            let emit = Arc::clone(&progress);
            response(runtime.block_on(download_core_for_state(
                state,
                resources,
                kind,
                args.tag,
                move |event| emit(event),
            ))?)
        }
        "core_restore" => {
            let args: CoreTarget = decode(params)?;
            let kind = checked_core_kind(&args.kind)?;
            let info = get_core_info_for_state(state, resources, kind)?;
            if info.bundled_version.is_some() {
                restore_bundled_core(&state.app_data_dir, resources, kind)?;
            } else {
                progress(CoreDownloadProgress {
                    kind: kind.as_str().into(),
                    stage: "preparing",
                    downloaded: 0,
                    total: None,
                    percent: None,
                    via_proxy: state.is_core_running(),
                });
                let emit = Arc::clone(&progress);
                runtime.block_on(download_core_for_state(
                    state,
                    resources,
                    kind,
                    Some(kind.fallback_version().to_owned()),
                    move |event| emit(event),
                ))?;
            }
            rebuild_restored_core(state, kind, rebuild);
            response(get_core_info_for_state(state, resources, kind)?)
        }
        "core_switch" => {
            let args: CoreTarget = decode(params)?;
            response(set_core_type_for_state(
                state,
                resources,
                checked_core_kind(&args.kind)?,
                rebuild,
            )?)
        }
        "core_geodata" => {
            let args: Geodata = decode(params)?;
            let kind = checked_core_kind(&args.kind)?;
            if kind == CoreKind::SingBox {
                return Err("GeoData 仅支持 Xray 和 mihomo".into());
            }
            response(runtime.block_on(refresh_geodata_for_state(
                state,
                kind,
                args.force.unwrap_or(false),
            ))?)
        }
        _ => Err("未知的设置操作".into()),
    }
}
