mod builder;
mod custom;
mod dns_build;
mod dns_files;
mod mihomo;
pub mod mihomo_template;
mod punycode;
mod rule_files;
mod server_dns;
mod write;
mod xray;

pub(crate) use builder::BuiltConfig;
#[cfg(all(windows, feature = "flutter-preview"))]
pub(crate) use builder::SUBSCRIPTION_PROXY_INBOUND_TAG;
pub use builder::{
    apply_udp_node_compatibility, build_singbox_config, build_singbox_config_with_chain_context,
    build_singbox_config_with_connection_policy, build_singbox_probe_config,
    chain_hop_outbound_tag, explicit_set_pool_tags, generate_api_secret, outbound_tag,
    rule_set_is_empty_for_config, service_diag_port, smart_pool_nodes, subscription_proxy_port,
    BuildOptions, ProbeLane, SidecarPlan, SidecarPort, DIAG_INBOUND_PORT, DIAG_INBOUND_TAG,
    DIAG_SELECTOR_TAG, PROBE_FALLBACK_PORT, PROBE_INBOUND_TAG, SERVICE_DIAG_INBOUND_TAG,
    SERVICE_DIAG_SELECTOR_TAG, SUBSCRIPTION_PROXY_USERNAME,
};
pub use custom::{inspect_mihomo_config, inspect_singbox_config, inspect_xray_config};
pub use dns_build::lookup_hosts;
pub use dns_files::dump_dns_rules_file;
pub use mihomo::{build_mihomo_config, build_mihomo_sidecar_config};
pub use punycode::to_ascii_domain;
pub use rule_files::{dump_rule_set_files, remove_rule_set_files};
pub use write::{
    active_config_path, active_yaml_config_path, raw_subscription_path, read_raw_subscription,
    remove_custom_config, remove_raw_subscription, write_active_config, write_active_yaml_config,
    write_custom_config, write_mihomo_sidecar_config, write_raw_subscription,
    write_xray_sidecar_config,
};
pub use xray::{build_xray_config, build_xray_sidecar_config};
