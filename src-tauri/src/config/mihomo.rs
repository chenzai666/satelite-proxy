//! Clash YAML config generation for the mihomo core (canonical Clash Meta).
//!
//! mihomo speaks the Clash dialect natively: proxies / proxy-groups / rules are
//! plain Clash YAML, and its REST API is Clash-compatible — so the generated
//! main group keeps the sing-box contract (`proxy`, hot-switched via
//! `PUT /proxies/proxy`; a url-test group in kernel auto-select mode reports
//! its current best through `now`, which the kernel-selection sync reads).
//!
//! Mihomo intentionally uses a Clash-native policy model instead of compiling
//! Satelite's local sing-box rule editor. Every enabled remote category gets a
//! live `select` policy group, and its rule-provider / geodata matcher targets
//! that group. The three system sets map onto GEOSITE/GEOIP matchers
//! (MetaCubeX `.mrs`/mmdb geodata lives in the mihomo home dir).

use crate::config::builder::{outbound_tag, resolve_selected_tag, set_pool_tags, BuildOptions};
use crate::config::punycode::to_ascii_domain;
use crate::config::server_dns::{mihomo_resolver_url, server_hostname};
use crate::core::kind::CoreKind;
use crate::domain::{
    parse_dns_server_url, DnsAction, DomainMatcher, OutboundMode, Protocol, ProtocolConfig,
    ProxyNode, RuleSet, RuleSetDnsStrategy, RuleSetStrategy, Transport, DOMESTIC_DNS_POOL,
};
use crate::error::{AppError, AppResult};
use serde::Deserialize as _;
use serde_yaml::{Mapping, Value as Yaml};

/// Main group tag — must match the sing-box contract (`state.rs` selects
/// this group over the Clash API and the kernel-selection sync reads `now`).
const MAIN_GROUP: &str = "proxy";
/// Clash's built-in global policy group. It is emitted only when the active
/// outbound mode is Global; rule mode must not expose a fake GLOBAL selector.
const GLOBAL_GROUP: &str = "GLOBAL";
/// Dedicated kernel latency group. The main selector can point to this group
/// while still remaining manually switchable through the Clash API.
const AUTO_GROUP: &str = "auto";
/// Explicit Direct proxy so its IP family can follow the shared setting.
/// Mihomo's magic `DIRECT` target cannot carry `ip-version`.
const DIRECT_PROXY: &str = "Satelite-DIRECT";
/// mihomo url-test probe defaults.
const PROBE_INTERVAL_SECS: u64 = 60;
const PROBE_TOLERANCE_MS: u32 = 50;

#[derive(Debug)]
pub struct BuiltMihomoConfig {
    /// Serialized Clash YAML document.
    pub yaml: String,
    /// Node proxy names included in the config (`node-<id>` tags).
    pub outbound_tags: Vec<String>,
    /// Tag of the node the main group selects by default.
    pub selected_tag: String,
}

/// Convert nodes into a complete Clash YAML config document for mihomo.
pub fn build_mihomo_config(
    nodes: &[ProxyNode],
    opts: &BuildOptions,
) -> AppResult<BuiltMihomoConfig> {
    let mut skipped: Vec<String> = Vec::new();
    let mut supported: Vec<ProxyNode> = Vec::new();
    for node in nodes {
        // mihomo (canonical Clash Meta, uTLS) serves every protocol shape we
        // model except Naive/Tor/standalone-ShadowTls (protocol level) and
        // our ss+shadow-tls detour field shape — see supports_node.
        if !CoreKind::Mihomo.supports_node(node) {
            let reason = if !CoreKind::Mihomo.supports(node.protocol) {
                format!("mihomo 不支持 {} 协议", node.protocol.as_str())
            } else {
                "mihomo 暂不支持 ss+shadow-tls 组合的自动映射".to_string()
            };
            skipped.push(format!("{}: {reason}", node.name));
            continue;
        }
        supported.push(node.clone());
    }
    if supported.is_empty() {
        return Err(AppError::Config(
            "no mihomo-compatible nodes (supports ss/vmess/vless(non-reality)/trojan/hysteria2/anytls/snell/masque/socks5/http)"
                .into(),
        ));
    }

    let rewritten = ProxyNode::ensure_unique_ids(supported.iter_mut());
    if rewritten > 0 {
        crate::app_log::warn(
            "mihomo_config",
            format!("{rewritten} 个节点 id 重复，已在生成时改写名称以避免校验失败"),
        );
    }

    // —— emit proxy entries FIRST ——
    // Raw bodies can still fail here (broken YAML, a `dialer-proxy` pointing
    // at a name this config doesn't include), and a dropped node must vanish
    // from every group / tag list below, not just the proxies list.
    let mut entries: Vec<(&ProxyNode, Mapping)> = Vec::new();
    for node in &supported {
        match mihomo_proxy_mapping(node) {
            Ok(mapping) => entries.push((node, mapping)),
            Err(e) => skipped.push(format!("{}: {e}", node.name)),
        }
    }
    // Provider-authored `dialer-proxy` references another proxy BY ITS
    // ORIGINAL NAME; emission renamed every entry into the tag space, so
    // rewrite the reference to the target's tag. A reference we cannot
    // resolve would make mihomo reject the whole config — drop that node.
    let mut raw_name_to_tag = std::collections::HashMap::<String, String>::new();
    let mut ambiguous_names = std::collections::HashSet::new();
    for (node, _) in &entries {
        let original_name = node
            .raw
            .as_deref()
            .and_then(|raw| serde_yaml::from_str::<Yaml>(raw).ok())
            .and_then(|raw| raw.get("name").and_then(Yaml::as_str).map(str::to_owned))
            .unwrap_or_else(|| node.name.clone());
        let tag = outbound_tag(node);
        if raw_name_to_tag
            .insert(original_name.clone(), tag.clone())
            .is_some_and(|old| old != tag)
        {
            ambiguous_names.insert(original_name);
        }
    }
    let mut proxies: Vec<Mapping> = Vec::new();
    let mut emitted: Vec<ProxyNode> = Vec::new();
    for (node, mut mapping) in entries {
        let dialer = mapping
            .get(str_yaml("dialer-proxy"))
            .and_then(|v| v.as_str())
            .map(str::to_string);
        if let Some(target) = dialer {
            let own_tag = outbound_tag(node);
            match raw_name_to_tag.get(&target) {
                Some(tag) if tag != &own_tag && !ambiguous_names.contains(&target) => {
                    mapping.insert(str_yaml("dialer-proxy"), str_yaml(tag));
                }
                _ => {
                    skipped.push(format!(
                        "{}: dialer-proxy 引用「{target}」不在本次生成中，已跳过该节点",
                        node.name
                    ));
                    continue;
                }
            }
        }
        proxies.push(mapping);
        emitted.push(node.clone());
    }
    // Reject dangling or cyclic dependencies, including chains whose target
    // was rejected later in the list. Never silently route them directly.
    let dependencies: std::collections::HashMap<String, Option<String>> = emitted
        .iter()
        .zip(&proxies)
        .map(|(node, map)| {
            (
                outbound_tag(node),
                map.get(str_yaml("dialer-proxy"))
                    .and_then(Yaml::as_str)
                    .map(str::to_owned),
            )
        })
        .collect();
    for start in dependencies.keys() {
        let mut current = start.as_str();
        let mut visited = std::collections::HashSet::new();
        loop {
            if !visited.insert(current) {
                return Err(AppError::Config(
                    "订阅 dialer-proxy 存在循环引用，请检查原始配置".into(),
                ));
            }
            match dependencies.get(current) {
                Some(Some(next)) => current = next,
                Some(None) => break,
                None => {
                    return Err(AppError::Config(
                        "订阅 dialer-proxy 引用了不可用节点，请检查原始配置".into(),
                    ))
                }
            }
        }
    }
    for reason in &skipped {
        crate::app_log::warn("mihomo_config", format!("跳过节点 — {reason}"));
    }
    if emitted.is_empty() {
        return Err(AppError::Config(format!(
            "no mihomo-compatible nodes: {}",
            skipped.join("; ")
        )));
    }
    let supported: Vec<ProxyNode> = emitted;

    let tags: Vec<String> = supported.iter().map(outbound_tag).collect();
    let selected_tag = resolve_selected_tag(&supported, &tags, opts.current_node_id.as_deref());
    let template = super::mihomo_template::template_from_configs(&opts.mihomo_configs)
        .map_err(AppError::Config)?;
    let mut policy_opts = opts.clone();
    if let Some(template) = &template {
        policy_opts.mihomo_configs =
            vec![
                super::mihomo_template::render_template(template, &supported)
                    .map_err(AppError::Config)?,
            ];
    }
    let opts = &policy_opts;
    // A Clash subscription is the source of truth for its own policy groups
    // and routing rules. URI/base64/sing-box subscriptions have no such
    // document and continue through Satelite's generated fallback groups.
    let source_plan = if opts.outbound_mode == OutboundMode::Rule {
        load_source_policy_plan(opts, &supported, &tags, &selected_tag)
    } else {
        None
    };
    let use_source_policy = source_plan
        .as_ref()
        .is_some_and(|plan| !plan.groups.is_empty() || !plan.rules.is_empty());
    // Rule providers and policy groups belong to Rule mode. Global mode uses
    // Clash's real GLOBAL selector, while Direct mode has no proxy policy
    // group at all. Keeping the mode-specific config small also prevents a
    // stale rule group from surviving a mode restart in Mihomo's API.
    let (remote_providers, remote_provider_tags) =
        if opts.outbound_mode == OutboundMode::Rule && !use_source_policy {
            build_remote_rule_providers(&opts.rule_sets)
        } else {
            (Mapping::new(), std::collections::HashMap::new())
        };

    // —— proxy-groups ——
    let mut groups: Vec<Mapping> = Vec::new();
    let remote_policy_group_tags = match opts.outbound_mode {
        OutboundMode::Rule => {
            if let Some(plan) = source_plan.as_ref().filter(|plan| !plan.groups.is_empty()) {
                // The names/order/member relations came from this enabled
                // subscription. No screenshot-specific group names are
                // compiled into Satelite.
                groups.extend(plan.groups.clone());
                std::collections::HashMap::new()
            } else {
                // Mihomo is exposed as a Clash-native policy engine in Rule mode:
                // the main selector is manually switchable, with a separate
                // url-test member for kernel auto-selection. Category selectors
                // below are built from the enabled rule-set data.
                let probe_url = probe_url_or_default(opts);
                let mut main_members = vec![AUTO_GROUP.to_string()];
                main_members.extend(tags.clone());
                main_members.push(DIRECT_PROXY.into());
                let main_default = if opts.auto_select.is_kernel() {
                    AUTO_GROUP
                } else {
                    selected_tag.as_str()
                };
                groups.push(select_group(MAIN_GROUP, main_members, Some(main_default)));
                groups.push(url_test_group(AUTO_GROUP, tags.clone(), &probe_url));

                let (policy_groups, policy_tags) = build_remote_policy_groups_with_subs(
                    &opts.rule_sets,
                    &remote_provider_tags,
                    &supported,
                    &tags,
                    &opts.node_subscriptions,
                );
                groups.extend(policy_groups);
                policy_tags
            }
        }
        OutboundMode::Global => {
            // Global mode is the real Clash global mode. It must have exactly
            // one policy group named GLOBAL; do not expose proxy/auto or the
            // rule-set selectors here. Members come from the currently
            // supported nodes, so subscriptions with different node counts
            // and names work without hardcoded group data.
            let mut members = tags.clone();
            members.push(DIRECT_PROXY.into());
            groups.push(select_group(
                GLOBAL_GROUP,
                members,
                Some(selected_tag.as_str()),
            ));
            std::collections::HashMap::new()
        }
        OutboundMode::Direct => std::collections::HashMap::new(),
    };

    // —— rules ——
    let rules = if let Some(plan) = source_plan.as_ref().filter(|plan| use_source_policy) {
        if template.is_some() {
            let mut rules: Vec<String> = plan
                .rules
                .iter()
                .map(|rule| {
                    let mut tokens: Vec<String> = rule.split(',').map(str::to_owned).collect();
                    if let Some(target) = tokens.last_mut() {
                        if let Some(rewritten) = plan.rewrites.get(target.as_str()) {
                            *target = rewritten.clone();
                        }
                    }
                    tokens.join(",")
                })
                .collect();
            if opts.block_quic {
                rules.insert(0, "AND,((NETWORK,udp),(DST-PORT,443)),REJECT".into());
            }
            rules
        } else {
            build_source_rules(opts, &plan.rules, &plan.rewrites)
        }
    } else {
        build_rules(opts, &remote_provider_tags, &remote_policy_group_tags)
    };

    // —— document ——
    let mut root = Mapping::new();
    root.insert(str_yaml("mixed-port"), num_yaml(opts.mixed_port.into()));
    root.insert(str_yaml("allow-lan"), Yaml::Bool(opts.allow_lan));
    if opts.allow_lan {
        root.insert(str_yaml("bind-address"), str_yaml("*"));
    }
    root.insert(str_yaml("mode"), str_yaml(opts.outbound_mode.as_str()));
    root.insert(str_yaml("log-level"), str_yaml("info"));
    // Keep Clash selector choices across Mihomo restarts. The file contains
    // group names and selected members only; credentials remain in active.yaml.
    let mut profile = Mapping::new();
    profile.insert(str_yaml("store-selected"), Yaml::Bool(true));
    profile.insert(str_yaml("store-fake-ip"), Yaml::Bool(true));
    root.insert(str_yaml("profile"), Yaml::Mapping(profile));
    // Delay tests report the second of two requests over one connection
    // (what FlClash and the other Clash clients show); the first request's
    // handshakes are left out of the number.
    root.insert(str_yaml("unified-delay"), Yaml::Bool(true));
    // mihomo honors this switch (unlike some derivatives): `strict` resolves
    // the process only when a rule needs it, `off` disables PROCESS rules.
    root.insert(
        str_yaml("find-process-mode"),
        str_yaml(if opts.find_process { "strict" } else { "off" }),
    );
    root.insert(
        str_yaml("external-controller"),
        str_yaml(&format!("127.0.0.1:{}", opts.api_port)),
    );
    root.insert(str_yaml("secret"), str_yaml(&opts.api_secret));
    if opts.tun_enabled {
        // Keep Mihomo's system capture semantics aligned with sing-box:
        // explicit mixed stack for UDP-heavy applications, strict routing to
        // prevent accidental bypass, and IPv4-only when the shared TUN IPv6
        // switch is off. The top-level `ipv6` flag is required by Mihomo for
        // the TUN IPv6 setting to have an unambiguous effect.
        root.insert(str_yaml("ipv6"), Yaml::Bool(opts.tun_ipv6));
        root.insert(str_yaml("tun"), Yaml::Mapping(tun_block(opts)));
    }
    root.insert(
        str_yaml("dns"),
        Yaml::Mapping(build_dns(opts, &opts.rule_sets, &supported)),
    );
    let mut listeners = match listeners_block(opts) {
        Yaml::Sequence(items) => items,
        _ => Vec::new(),
    };
    let service_diag =
        super::service_diag_port(opts.mixed_port, opts.api_port, &opts.extra_inbounds)
            .filter(|_| !opts.api_secret.is_empty())
            .filter(|_| {
                !groups.iter().chain(proxies.iter()).any(|entry| {
                    entry.get(str_yaml("name")).and_then(Yaml::as_str)
                        == Some(super::SERVICE_DIAG_SELECTOR_TAG)
                })
            });
    if let Some(port) = service_diag {
        let mut members: Vec<Yaml> = proxies
            .iter()
            .filter_map(|entry| entry.get(str_yaml("name")).cloned())
            .collect();
        members.push(str_yaml("DIRECT"));
        members.push(str_yaml(DIRECT_PROXY));
        let mut diagnostic = Mapping::new();
        diagnostic.insert(str_yaml("name"), str_yaml(super::SERVICE_DIAG_SELECTOR_TAG));
        diagnostic.insert(str_yaml("type"), str_yaml("select"));
        diagnostic.insert(str_yaml("hidden"), Yaml::Bool(true));
        diagnostic.insert(str_yaml("proxies"), Yaml::Sequence(members));
        groups.push(diagnostic);
        let listener: Yaml = serde_yaml::to_value(serde_json::json!({
            "name":super::SERVICE_DIAG_INBOUND_TAG,"type":"mixed","listen":"127.0.0.1","port":port,
            "proxy":super::SERVICE_DIAG_SELECTOR_TAG,"users":[{"username":"service-probe","password":opts.api_secret}]
        })).map_err(|error| AppError::Config(format!("服务诊断入口生成失败: {error}")))?;
        listeners.push(listener);
    }
    if !listeners.is_empty() {
        root.insert(str_yaml("listeners"), Yaml::Sequence(listeners));
    }
    let mut proxies: Vec<Yaml> = proxies.into_iter().map(Yaml::Mapping).collect();
    proxies.push(Yaml::Mapping(direct_proxy(opts)));
    root.insert(str_yaml("proxies"), Yaml::Sequence(proxies));
    root.insert(
        str_yaml("proxy-groups"),
        Yaml::Sequence(groups.into_iter().map(Yaml::Mapping).collect()),
    );
    if let Some(plan) = source_plan.as_ref().filter(|plan| use_source_policy) {
        if !plan.providers.is_empty() {
            root.insert(
                str_yaml("rule-providers"),
                Yaml::Mapping(plan.providers.clone()),
            );
        }
    } else if !remote_providers.is_empty() {
        root.insert(str_yaml("rule-providers"), Yaml::Mapping(remote_providers));
    }
    root.insert(
        str_yaml("rules"),
        Yaml::Sequence(rules.into_iter().map(Yaml::String).collect()),
    );

    if let Some(template) = &template {
        super::mihomo_template::apply_overrides(
            &mut root,
            &template.override_yaml,
            opts.mixed_port,
            opts.api_port,
        )
        .map_err(AppError::Config)?;
        if opts.outbound_mode != OutboundMode::Rule {
            if let Some(dns) = root.get_mut(str_yaml("dns")) {
                rewrite_template_dns_proxy(dns, opts.outbound_mode);
            }
        }
    }
    let yaml = serde_yaml::to_string(&root)
        .map_err(|e| AppError::Config(format!("serialize mihomo config: {e}")))?;
    Ok(BuiltMihomoConfig {
        yaml,
        outbound_tags: tags,
        selected_tag,
    })
}

fn rewrite_template_dns_proxy(value: &mut Yaml, mode: OutboundMode) {
    match value {
        Yaml::String(url) if url.ends_with("#proxy") => {
            if mode == OutboundMode::Global {
                *url = format!("{}#GLOBAL", url.trim_end_matches("#proxy"));
            } else {
                *url = url.trim_end_matches("#proxy").to_string();
            }
        }
        Yaml::Mapping(map) => {
            for (_, child) in map {
                rewrite_template_dns_proxy(child, mode);
            }
        }
        Yaml::Sequence(items) => {
            for child in items {
                rewrite_template_dns_proxy(child, mode);
            }
        }
        _ => {}
    }
}

/// Loopback listener name prefix for the sidecar config (mirrors the Xray
/// sidecar's `in-sc` convention; local const to keep the generators
/// independent).
const SIDECAR_INBOUND_PREFIX: &str = "in-sc";

/// Minimal companion config for the mihomo sidecar process (multi-core
/// delegation under the sing-box main core). Each delegated node gets one
/// loopback mixed listener pinned to its own proxy via the listener
/// `proxy` field — the mihomo equivalent of the Xray sidecar's
/// inboundTag→outboundTag 1:1 dispatch. Deliberately no
/// external-controller / TUN / geodata: the sidecar never manages traffic
/// on its own and must validate against an empty home dir (only the
/// MATCH,DIRECT safety net rule exists, which loads no geodata). A `dns`
/// block appears only when a delegated node's server needs the resolvers
/// its subscription declares — nothing else is ever resolved here.
pub fn build_mihomo_sidecar_config(entries: &[(ProxyNode, u16)]) -> AppResult<BuiltMihomoConfig> {
    if entries.is_empty() {
        return Err(AppError::Config(
            "mihomo sidecar plan is empty; nothing to delegate".into(),
        ));
    }
    let mut proxies = Vec::new();
    let mut listeners = Vec::new();
    let mut tags = Vec::new();
    let mut skipped: Vec<String> = Vec::new();

    for (node, port) in entries {
        // The plan already checked supports_node, but a stale store or a
        // hand-edited pin could still produce an unmappable node — skip it
        // with a reason rather than poisoning the whole sidecar config.
        if !CoreKind::Mihomo.supports_node(node) {
            skipped.push(format!("{}: 协议组合 mihomo 不支持", node.name));
            continue;
        }
        let tag = outbound_tag(node);
        let mut listener = Mapping::new();
        listener.insert(
            str_yaml("name"),
            str_yaml(&format!("{SIDECAR_INBOUND_PREFIX}-{port}")),
        );
        listener.insert(str_yaml("type"), str_yaml("mixed"));
        listener.insert(str_yaml("listen"), str_yaml("127.0.0.1"));
        listener.insert(str_yaml("port"), num_yaml((*port).into()));
        listener.insert(str_yaml("udp"), Yaml::Bool(true));
        // Per-listener egress pin: everything sing-box hands to this port
        // egresses through exactly this node's proxy.
        listener.insert(str_yaml("proxy"), str_yaml(&tag));
        match mihomo_proxy_mapping(node) {
            Ok(mapping) => proxies.push(Yaml::Mapping(mapping)),
            Err(e) => {
                skipped.push(format!("{}: {e}", node.name));
                continue;
            }
        }
        listeners.push(Yaml::Mapping(listener));
        tags.push(tag);
    }
    for reason in &skipped {
        crate::app_log::warn("mihomo_sidecar", format!("skipped node: {reason}"));
    }
    if tags.is_empty() {
        return Err(AppError::Config(format!(
            "failed to map any delegated node to a mihomo proxy: {}",
            skipped.join("; ")
        )));
    }

    // Raw entries name their dialer by the subscription's original name.
    // Only successfully emitted proxies may satisfy that dependency.
    let mut names = std::collections::HashMap::new();
    let mut ambiguous = std::collections::HashSet::new();
    for (node, _) in entries {
        let tag = outbound_tag(node);
        if !tags.contains(&tag) {
            continue;
        }
        let name = node
            .raw
            .as_deref()
            .and_then(|raw| serde_yaml::from_str::<Yaml>(raw).ok())
            .and_then(|raw| raw.get("name").and_then(Yaml::as_str).map(str::to_owned))
            .unwrap_or_else(|| node.name.clone());
        if names
            .insert(name.clone(), tag.clone())
            .is_some_and(|old| old != tag)
        {
            ambiguous.insert(name);
        }
    }
    let mut dependencies = std::collections::HashMap::new();
    for proxy in &mut proxies {
        let mapping = proxy.as_mapping_mut().expect("emitted proxy is a mapping");
        let tag = mapping
            .get(str_yaml("name"))
            .and_then(Yaml::as_str)
            .expect("emitted proxy has a tag")
            .to_owned();
        let target = mapping
            .get(str_yaml("dialer-proxy"))
            .and_then(Yaml::as_str)
            .map(str::to_owned);
        let target_tag = match target {
            Some(name) => {
                let target_tag = names
                    .get(&name)
                    .filter(|_| !ambiguous.contains(&name))
                    .ok_or_else(|| {
                        AppError::Config(
                            "副内核 dialer-proxy 引用了未委托或重名节点，请检查配置".into(),
                        )
                    })?
                    .clone();
                mapping.insert(str_yaml("dialer-proxy"), str_yaml(&target_tag));
                Some(target_tag)
            }
            None => None,
        };
        dependencies.insert(tag, target_tag);
    }
    for start in dependencies.keys() {
        let mut current = start.as_str();
        let mut visited = std::collections::HashSet::new();
        loop {
            if !visited.insert(current) {
                return Err(AppError::Config("副内核 dialer-proxy 存在循环引用".into()));
            }
            match dependencies.get(current) {
                Some(Some(next)) => current = next,
                Some(None) => break,
                None => {
                    return Err(AppError::Config(
                        "副内核 dialer-proxy 引用了不可用节点".into(),
                    ))
                }
            }
        }
    }

    let mut root = Mapping::new();
    root.insert(str_yaml("mode"), str_yaml("rule"));
    root.insert(str_yaml("log-level"), str_yaml("warning"));
    root.insert(str_yaml("proxies"), Yaml::Sequence(proxies));
    root.insert(str_yaml("listeners"), Yaml::Sequence(listeners));
    // The sidecar dials the delegated nodes' servers itself, so the
    // subscription-declared resolvers for them travel along.
    let (server_hosts, server_policy) = server_dns_blocks(entries.iter().map(|(node, _)| node));
    if !server_hosts.is_empty() {
        root.insert(str_yaml("hosts"), Yaml::Mapping(server_hosts));
    }
    if !server_policy.is_empty() {
        let mut dns = Mapping::new();
        dns.insert(str_yaml("enable"), Yaml::Bool(true));
        let domestic_pool: Vec<String> =
            DOMESTIC_DNS_POOL.iter().map(|s| (*s).to_string()).collect();
        // Bootstrap for hostname-addressed resolvers (plain UDP, IP-only).
        dns.insert(str_yaml("default-nameserver"), dns_seq(&domestic_pool));
        // mihomo refuses a policy without the base list ("disallow empty
        // `proxy-server-nameserver` when `proxy-server-nameserver-policy` is
        // set"); the sidecar's own proxies are all covered by the policy.
        dns.insert(str_yaml("proxy-server-nameserver"), dns_seq(&domestic_pool));
        dns.insert(
            str_yaml("proxy-server-nameserver-policy"),
            Yaml::Mapping(server_policy),
        );
        root.insert(str_yaml("dns"), Yaml::Mapping(dns));
    }
    // Safety net for traffic that somehow misses a listener pin (listener
    // routing precedes rules, so this should never fire).
    root.insert(
        str_yaml("rules"),
        Yaml::Sequence(vec![str_yaml("MATCH,DIRECT")]),
    );

    let yaml = serde_yaml::to_string(&root)
        .map_err(|e| AppError::Config(format!("serialize mihomo sidecar config: {e}")))?;
    // No selector API on the sidecar — "selected" is informational only.
    Ok(BuiltMihomoConfig {
        yaml,
        selected_tag: tags[0].clone(),
        outbound_tags: tags,
    })
}

fn str_yaml(s: &str) -> Yaml {
    Yaml::String(s.to_string())
}

/// DNS list value (mihomo queries the entries concurrently, fastest wins).
fn dns_seq(entries: &[String]) -> Yaml {
    Yaml::Sequence(entries.iter().map(|s| Yaml::String(s.clone())).collect())
}

fn num_yaml(n: u64) -> Yaml {
    Yaml::Number(n.into())
}

fn probe_url_or_default(opts: &BuildOptions) -> String {
    let url = opts.probe_url.trim();
    if url.is_empty() {
        "https://www.gstatic.com/generate_204".to_string()
    } else {
        url.to_string()
    }
}

fn select_group(name: &str, mut members: Vec<String>, default_first: Option<&str>) -> Mapping {
    if let Some(first) = default_first {
        members.retain(|m| m != first);
        members.insert(0, first.to_string());
    }
    let mut g = Mapping::new();
    g.insert(str_yaml("name"), str_yaml(name));
    g.insert(str_yaml("type"), str_yaml("select"));
    g.insert(
        str_yaml("proxies"),
        Yaml::Sequence(members.into_iter().map(Yaml::String).collect()),
    );
    g
}

fn url_test_group(name: &str, members: Vec<String>, probe_url: &str) -> Mapping {
    let mut g = Mapping::new();
    g.insert(str_yaml("name"), str_yaml(name));
    g.insert(str_yaml("type"), str_yaml("url-test"));
    g.insert(str_yaml("url"), str_yaml(probe_url));
    g.insert(str_yaml("interval"), num_yaml(PROBE_INTERVAL_SECS));
    g.insert(str_yaml("tolerance"), num_yaml(PROBE_TOLERANCE_MS.into()));
    g.insert(
        str_yaml("proxies"),
        Yaml::Sequence(members.into_iter().map(Yaml::String).collect()),
    );
    g
}

/// mihomo tun block. mihomo works best with fake-ip DNS for tun —
/// `build_dns` forces fake-ip whenever tun is on. Mixed stack keeps UDP-heavy
/// applications such as games inside the user-space path while TCP uses the
/// system stack. Exclude loopback so Clash API, mixed listeners and other
/// local tools are not redirected into the TUN interface.
fn tun_block(opts: &BuildOptions) -> Mapping {
    let mut t = Mapping::new();
    t.insert(str_yaml("enable"), Yaml::Bool(true));
    t.insert(str_yaml("stack"), str_yaml(opts.normalized_tun_stack()));
    t.insert(str_yaml("auto-route"), Yaml::Bool(true));
    t.insert(str_yaml("auto-detect-interface"), Yaml::Bool(true));
    t.insert(str_yaml("strict-route"), Yaml::Bool(true));
    t.insert(
        str_yaml("route-exclude-address"),
        Yaml::Sequence(vec![str_yaml("127.0.0.0/8"), str_yaml("::1/128")]),
    );
    t.insert(
        str_yaml("dns-hijack"),
        Yaml::Sequence(vec![str_yaml("any:53"), str_yaml("tcp://any:53")]),
    );
    t
}

/// Additional mixed listeners (mihomo `listeners`, spike-validated).
fn listeners_block(opts: &BuildOptions) -> Yaml {
    Yaml::Sequence(
        opts.extra_inbounds
            .iter()
            .map(|inb| {
                let mut l = Mapping::new();
                l.insert(
                    str_yaml("name"),
                    str_yaml(&format!("in-mixed-{}", inb.port)),
                );
                l.insert(str_yaml("type"), str_yaml("mixed"));
                l.insert(
                    str_yaml("listen"),
                    str_yaml(if inb.allow_lan {
                        "0.0.0.0"
                    } else {
                        "127.0.0.1"
                    }),
                );
                l.insert(str_yaml("port"), num_yaml(inb.port.into()));
                Yaml::Mapping(l)
            })
            .collect(),
    )
}

#[derive(Clone)]
struct SourcePolicyPlan {
    groups: Vec<Mapping>,
    rules: Vec<String>,
    providers: Mapping,
    rewrites: std::collections::HashMap<String, String>,
}

/// Read one enabled Clash subscription as policy metadata. The normalized
/// node list remains Satelite's source for credentials and local edits; this
/// function only imports the subscription's group/rule topology.
fn load_source_policy_plan(
    opts: &BuildOptions,
    supported: &[ProxyNode],
    tags: &[String],
    selected_tag: &str,
) -> Option<SourcePolicyPlan> {
    if opts.mihomo_configs.len() != 1 {
        if opts.mihomo_configs.len() > 1 {
            crate::app_log::warn(
                "mihomo_config",
                "检测到多个 Clash 订阅，暂不合并不同订阅的策略组，回退到 Satelite 规则组",
            );
        }
        return None;
    }

    let mut raw_groups: Vec<Mapping> = Vec::new();
    let mut raw_rules: Vec<String> = Vec::new();
    let mut providers = Mapping::new();
    for document in serde_yaml::Deserializer::from_str(&opts.mihomo_configs[0]) {
        let root = match Yaml::deserialize(document) {
            Ok(root) => root,
            Err(error) => {
                crate::app_log::warn(
                    "mihomo_config",
                    format!("Clash 订阅策略解析失败，回退到 Satelite 规则组：{error}"),
                );
                return None;
            }
        };
        let Some(map) = root.as_mapping() else {
            continue;
        };
        if let Some(groups) = map
            .get(Yaml::String("proxy-groups".into()))
            .and_then(Yaml::as_sequence)
        {
            raw_groups.extend(groups.iter().filter_map(Yaml::as_mapping).cloned());
        }
        if let Some(rules) = map
            .get(Yaml::String("rules".into()))
            .and_then(Yaml::as_sequence)
        {
            raw_rules.extend(rules.iter().filter_map(Yaml::as_str).map(str::to_string));
        }
        if let Some(source) = map
            .get(Yaml::String("rule-providers".into()))
            .and_then(Yaml::as_mapping)
        {
            for (key, value) in source {
                providers.insert(key.clone(), value.clone());
            }
        }
    }

    if raw_groups.is_empty() {
        return None;
    }

    let node_tags: std::collections::HashMap<String, String> = supported
        .iter()
        .zip(tags.iter())
        .flat_map(|(node, tag)| {
            let original = node
                .raw
                .as_deref()
                .and_then(|raw| serde_yaml::from_str::<Yaml>(raw).ok())
                .and_then(|raw| raw.get("name").and_then(Yaml::as_str).map(str::to_owned));
            std::iter::once((tag.clone(), tag.clone()))
                .chain(std::iter::once((node.name.clone(), tag.clone())))
                .chain(original.map(|name| (name, tag.clone())))
        })
        .collect();
    let group_names: Vec<String> = raw_groups
        .iter()
        .filter_map(|group| yaml_string(group, "name"))
        .collect();
    if group_names.is_empty() {
        return None;
    }

    let main_index = raw_groups
        .iter()
        .position(|group| {
            let name = yaml_string(group, "name").unwrap_or_default();
            let group_type = yaml_string(group, "type").unwrap_or_default();
            group_type.eq_ignore_ascii_case("select")
                && (name.eq_ignore_ascii_case(MAIN_GROUP) || name.contains("节点选择"))
        })
        .or_else(|| {
            raw_groups.iter().position(|group| {
                yaml_string(group, "type").is_some_and(|kind| kind.eq_ignore_ascii_case("select"))
            })
        })
        .unwrap_or(0);
    let auto_index = raw_groups.iter().position(|group| {
        let name = yaml_string(group, "name").unwrap_or_default();
        let group_type = yaml_string(group, "type").unwrap_or_default();
        group_type.eq_ignore_ascii_case("url-test") || name.contains("自动")
    });

    let mut used = std::collections::HashSet::from([
        MAIN_GROUP.to_string(),
        AUTO_GROUP.to_string(),
        GLOBAL_GROUP.to_string(),
        DIRECT_PROXY.to_string(),
        "REJECT".to_string(),
    ]);
    used.extend(tags.iter().cloned());
    let mut group_rewrites = std::collections::HashMap::new();
    for (index, raw) in raw_groups.iter().enumerate() {
        let Some(name) = yaml_string(raw, "name") else {
            continue;
        };
        let emitted = if index == main_index {
            MAIN_GROUP.to_string()
        } else if Some(index) == auto_index {
            AUTO_GROUP.to_string()
        } else {
            unique_policy_group_name(&name, index, &mut used)
        };
        group_rewrites.insert(name, emitted);
    }

    let mut rewrites = group_rewrites.clone();
    for (name, tag) in &node_tags {
        // Clash shares one namespace for nodes and groups. A group name wins
        // if a provider happens to use the same display string.
        rewrites.entry(name.clone()).or_insert_with(|| tag.clone());
    }
    rewrites.insert("DIRECT".into(), DIRECT_PROXY.into());
    rewrites.insert("direct".into(), DIRECT_PROXY.into());
    rewrites.insert("REJECT".into(), "REJECT".into());

    let mut groups = Vec::new();
    for (index, raw) in raw_groups.iter().enumerate() {
        let Some(source_name) = yaml_string(raw, "name") else {
            continue;
        };
        let Some(name) = group_rewrites.get(&source_name) else {
            continue;
        };
        let members = yaml_string_list(raw, "proxies")
            .into_iter()
            .filter_map(|member| {
                group_rewrites
                    .get(&member)
                    .cloned()
                    .or_else(|| node_tags.get(&member).cloned())
                    .or_else(|| rewrites.get(&member).cloned())
                    .or_else(|| {
                        if member == DIRECT_PROXY || member == "REJECT" {
                            Some(member)
                        } else {
                            None
                        }
                    })
            })
            .collect::<Vec<_>>();
        if members.is_empty() {
            continue;
        }

        let mut group = raw.clone();
        group.insert(Yaml::String("name".into()), str_yaml(name));
        group.insert(
            Yaml::String("proxies".into()),
            Yaml::Sequence(members.iter().map(|member| str_yaml(member)).collect()),
        );
        if index == main_index && !opts.mihomo_configs[0].contains("satelite-template-policy: true")
        {
            let default = if opts.auto_select.is_kernel()
                && members.iter().any(|member| member == AUTO_GROUP)
            {
                AUTO_GROUP
            } else if members.iter().any(|member| member == selected_tag) {
                selected_tag
            } else {
                members.first().map(String::as_str).unwrap_or(DIRECT_PROXY)
            };
            group.insert(Yaml::String("default".into()), str_yaml(default));
        }
        groups.push(group);
    }

    let providers = match rewrite_yaml_names(&Yaml::Mapping(providers), &rewrites) {
        Yaml::Mapping(mapping) => mapping,
        _ => Mapping::new(),
    };
    crate::app_log::info(
        "mihomo_config",
        format!(
            "loaded Clash subscription policy: {} groups, {} rules, {} providers",
            groups.len(),
            raw_rules.len(),
            providers.len()
        ),
    );
    Some(SourcePolicyPlan {
        groups,
        rules: raw_rules,
        providers,
        rewrites,
    })
}

fn yaml_string(map: &Mapping, key: &str) -> Option<String> {
    map.get(Yaml::String(key.into()))
        .and_then(Yaml::as_str)
        .map(str::to_string)
        .filter(|value| !value.trim().is_empty())
}

fn yaml_string_list(map: &Mapping, key: &str) -> Vec<String> {
    map.get(Yaml::String(key.into()))
        .and_then(Yaml::as_sequence)
        .map(|values| {
            values
                .iter()
                .filter_map(Yaml::as_str)
                .map(str::to_string)
                .filter(|value| !value.trim().is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn rewrite_yaml_names(value: &Yaml, rewrites: &std::collections::HashMap<String, String>) -> Yaml {
    match value {
        Yaml::String(value) => rewrites
            .get(value)
            .cloned()
            .map(Yaml::String)
            .unwrap_or_else(|| Yaml::String(value.clone())),
        Yaml::Sequence(values) => Yaml::Sequence(
            values
                .iter()
                .map(|value| rewrite_yaml_names(value, rewrites))
                .collect(),
        ),
        Yaml::Mapping(mapping) => Yaml::Mapping(
            mapping
                .iter()
                .map(|(key, value)| {
                    (
                        rewrite_yaml_names(key, rewrites),
                        rewrite_yaml_names(value, rewrites),
                    )
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

fn build_source_rules(
    opts: &BuildOptions,
    source_rules: &[String],
    rewrites: &std::collections::HashMap<String, String>,
) -> Vec<String> {
    let mut rules = source_rules
        .iter()
        .filter(|rule| !rule.trim_start().to_ascii_uppercase().starts_with("MATCH,"))
        .map(|rule| {
            rule.split(',')
                .map(|part| {
                    let token = part.trim();
                    rewrites
                        .get(token)
                        .cloned()
                        .unwrap_or_else(|| part.to_string())
                })
                .collect::<Vec<_>>()
                .join(",")
        })
        .collect::<Vec<_>>();
    if opts.bypass_lan {
        rules.extend(bypass_lan_rules());
    }
    if opts.block_quic {
        rules.push("AND,((NETWORK,udp),(DST-PORT,443)),REJECT".into());
    }
    let final_target = match opts.normalized_route_final() {
        "direct" => DIRECT_PROXY.to_string(),
        "block" => "REJECT".to_string(),
        _ => MAIN_GROUP.to_string(),
    };
    rules.push(format!("MATCH,{final_target}"));
    rules
}

// —— rules ——

/// Build one Clash selector for every enabled remote rule category that can
/// contribute a matcher. Local RuleSet rows belong to the sing-box editor and
/// are intentionally absent in mihomo mode.
#[cfg(test)]
fn build_remote_policy_groups(
    sets: &[RuleSet],
    provider_tags: &std::collections::HashMap<String, String>,
    nodes: &[ProxyNode],
    node_tags: &[String],
) -> (Vec<Mapping>, std::collections::HashMap<String, String>) {
    build_remote_policy_groups_with_subs(sets, provider_tags, nodes, node_tags, &Default::default())
}

fn build_remote_policy_groups_with_subs(
    sets: &[RuleSet],
    provider_tags: &std::collections::HashMap<String, String>,
    nodes: &[ProxyNode],
    node_tags: &[String],
    node_subscriptions: &std::collections::HashMap<String, String>,
) -> (Vec<Mapping>, std::collections::HashMap<String, String>) {
    let mut groups = Vec::new();
    let mut tags = std::collections::HashMap::new();
    let mut used = std::collections::HashSet::from([
        MAIN_GROUP.to_string(),
        AUTO_GROUP.to_string(),
        "DIRECT".to_string(),
        DIRECT_PROXY.to_string(),
        "REJECT".to_string(),
        "GLOBAL".to_string(),
    ]);
    // Clash requires proxy and group names to share one namespace.
    used.extend(node_tags.iter().cloned());
    used.extend(
        sets.iter()
            .filter(|set| set.enabled && set.remote.is_some() && set.is_pool())
            .map(RuleSet::smart_set_outbound_tag),
    );

    for (index, set) in sets
        .iter()
        .filter(|set| set.enabled && set.remote.is_some())
        .enumerate()
    {
        let builtin = matches!(
            set.id.as_str(),
            "system-geosite-cn" | "system-geoip-cn" | "system-geolocation-not-cn"
        );
        if !builtin && !provider_tags.contains_key(&set.id) {
            continue;
        }
        let name = unique_policy_group_name(&set.name, index, &mut used);
        let mut members = vec![
            MAIN_GROUP.to_string(),
            AUTO_GROUP.to_string(),
            DIRECT_PROXY.into(),
            "REJECT".into(),
        ];
        members.extend(node_tags.iter().cloned());
        let pool_members = set_pool_tags(set, nodes, node_tags, node_subscriptions);
        let default = if set.is_pool() && !pool_members.is_empty() {
            let pool_tag = set.smart_set_outbound_tag();
            groups.push(select_group(&pool_tag, pool_members, None));
            members.push(pool_tag.clone());
            pool_tag
        } else if set.is_pool() {
            MAIN_GROUP.into()
        } else {
            remote_policy_default(set, nodes, node_tags)
        };
        groups.push(select_group(&name, members, Some(&default)));
        tags.insert(set.id.clone(), name);
    }
    (groups, tags)
}

fn unique_policy_group_name(
    raw: &str,
    index: usize,
    used: &mut std::collections::HashSet<String>,
) -> String {
    let cleaned: String = raw
        .chars()
        .map(|character| {
            if character == ',' || character.is_control() {
                ' '
            } else {
                character
            }
        })
        .collect();
    let base = cleaned.trim();
    let base = if base.is_empty() {
        format!("规则组 {}", index + 1)
    } else {
        base.to_string()
    };
    let mut candidate = base.clone();
    let mut suffix = 2usize;
    while used.contains(&candidate) {
        candidate = format!("{base} ({suffix})");
        suffix += 1;
    }
    used.insert(candidate.clone());
    candidate
}

fn remote_policy_default(set: &RuleSet, nodes: &[ProxyNode], tags: &[String]) -> String {
    match set.strategy {
        RuleSetStrategy::Direct => DIRECT_PROXY.into(),
        RuleSetStrategy::Block => "REJECT".into(),
        RuleSetStrategy::Node => set
            .node_id
            .as_deref()
            .and_then(|id| nodes.iter().find(|node| node.id == id))
            .map(outbound_tag)
            .filter(|tag| tags.iter().any(|candidate| candidate == tag))
            .unwrap_or_else(|| MAIN_GROUP.into()),
        _ => MAIN_GROUP.into(),
    }
}

/// Build the ordered Clash rule list (strings "TYPE,payload,target").
fn build_rules(
    opts: &BuildOptions,
    remote_provider_tags: &std::collections::HashMap<String, String>,
    remote_policy_group_tags: &std::collections::HashMap<String, String>,
) -> Vec<String> {
    // Mihomo's native global/direct modes do not consult Clash rule lists.
    // Returning no rules makes the generated YAML agree with the mode shown
    // in the UI and avoids leaving a stale MATCH rule behind after a restart.
    if opts.outbound_mode != OutboundMode::Rule {
        return Vec::new();
    }
    let mut rules = Vec::new();
    // Mihomo rule mode is Clash-native: only remote providers/geodata enter
    // routing. Satelite's local sing-box RuleSet rows are not compiled here.
    if opts.outbound_mode == OutboundMode::Rule {
        for set in opts
            .rule_sets
            .iter()
            .filter(|set| set.enabled && set.remote.is_some())
        {
            let Some(target) = remote_policy_group_tags.get(&set.id) else {
                continue;
            };
            if let Some(rule) = builtin_remote_mihomo_rule(set, target) {
                rules.push(rule);
            } else if let Some(provider) = remote_provider_tags.get(&set.id) {
                rules.push(format!("RULE-SET,{provider},{target}"));
            }
        }
        if opts.bypass_lan {
            rules.extend(bypass_lan_rules());
        }
    }
    if opts.block_quic {
        // Logic rule (spike-validated): reject UDP/443 so browsers fall back
        // to TCP — the same QUIC-blocking effect as the other two cores.
        rules.push("AND,((NETWORK,udp),(DST-PORT,443)),REJECT".to_string());
    }
    let final_target = match opts.outbound_mode {
        OutboundMode::Rule => match opts.normalized_route_final() {
            "direct" => DIRECT_PROXY.to_string(),
            "block" => "REJECT".to_string(),
            _ => MAIN_GROUP.to_string(),
        },
        OutboundMode::Global | OutboundMode::Direct => {
            unreachable!("non-rule modes return before building Clash rules")
        }
    };
    rules.push(format!("MATCH,{final_target}"));
    rules
}

/// Build inline classical rule-providers from Satelite's validated local
/// remote-rule cache. This keeps route semantics available under mihomo
/// without asking mihomo to understand sing-box source JSON / binary SRS.
/// Provider tags are generated locally instead of embedding RuleSet ids in a
/// comma-delimited rule string, avoiding malformed YAML/rule injection from a
/// damaged or newer store.
fn build_remote_rule_providers(
    sets: &[RuleSet],
) -> (Mapping, std::collections::HashMap<String, String>) {
    let mut providers = Mapping::new();
    let mut tags = std::collections::HashMap::new();
    let mut total_rules = 0usize;

    for (index, set) in sets
        .iter()
        .filter(|set| set.enabled && set.remote.is_some())
        .enumerate()
    {
        if matches!(
            set.id.as_str(),
            "system-geosite-cn" | "system-geoip-cn" | "system-geolocation-not-cn"
        ) {
            continue;
        }
        match remote_set_classical_payload(set) {
            Ok((payload, unsupported)) if !payload.is_empty() => {
                let tag = format!("satelite-remote-{index}");
                let mut provider = Mapping::new();
                provider.insert(str_yaml("type"), str_yaml("inline"));
                provider.insert(str_yaml("behavior"), str_yaml("classical"));
                provider.insert(str_yaml("format"), str_yaml("yaml"));
                provider.insert(
                    str_yaml("payload"),
                    Yaml::Sequence(payload.iter().map(|rule| str_yaml(rule)).collect()),
                );
                total_rules += payload.len();
                providers.insert(str_yaml(&tag), Yaml::Mapping(provider));
                tags.insert(set.id.clone(), tag);
                if unsupported > 0 {
                    crate::app_log::warn(
                        "mihomo_config",
                        format!(
                            "remote rule set '{}' loaded with {unsupported} unsupported entries omitted",
                            set.name
                        ),
                    );
                }
            }
            Ok(_) => crate::app_log::warn(
                "mihomo_config",
                format!(
                    "remote rule set '{}' has no mihomo-compatible entries",
                    set.name
                ),
            ),
            Err(error) => crate::app_log::warn(
                "mihomo_config",
                format!(
                    "remote rule set '{}' unavailable under mihomo: {error}",
                    set.name
                ),
            ),
        }
    }

    if !tags.is_empty() {
        crate::app_log::info(
            "mihomo_config",
            format!(
                "loaded {} remote rule sets into mihomo ({total_rules} classical rules)",
                tags.len()
            ),
        );
    }
    (providers, tags)
}

fn remote_set_classical_payload(set: &RuleSet) -> Result<(Vec<String>, usize), String> {
    let remote = set
        .remote
        .as_ref()
        .ok_or_else(|| "missing remote definition".to_string())?;
    let path = remote
        .local_path
        .as_deref()
        .map(str::trim)
        .filter(|path| !path.is_empty())
        .ok_or_else(|| "cache is not downloaded".to_string())?;
    let bytes = std::fs::read(path).map_err(|error| format!("read cache: {error}"))?;
    let rules = if remote.format.eq_ignore_ascii_case("binary") {
        crate::srs::parse_with_rules(&bytes)?
            .rules
            .ok_or_else(|| "binary cache contains no readable rules".to_string())?
    } else {
        let source: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|error| format!("parse cache: {error}"))?;
        source
            .get("rules")
            .and_then(serde_json::Value::as_array)
            .cloned()
            .ok_or_else(|| "source cache has no rules array".to_string())?
    };
    Ok(classical_payload_from_source_rules(&rules))
}

fn classical_payload_from_source_rules(rules: &[serde_json::Value]) -> (Vec<String>, usize) {
    let mut payload = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut unsupported = 0usize;

    for rule in rules {
        let Some(object) = rule.as_object() else {
            unsupported += 1;
            continue;
        };
        if object.contains_key("type")
            || object
                .get("invert")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false)
        {
            unsupported += 1;
            continue;
        }
        let mut groups: std::collections::BTreeMap<&'static str, Vec<String>> =
            std::collections::BTreeMap::new();
        let mut valid = true;
        for (field, value) in object {
            if field == "invert" {
                continue;
            }
            let Some(group) = remote_rule_group(field) else {
                valid = false;
                break;
            };
            let values = value
                .as_array()
                .map(Vec::as_slice)
                .unwrap_or_else(|| std::slice::from_ref(value));
            if values.is_empty() {
                valid = false;
                break;
            }
            for value in values {
                let Some(rendered) = render_remote_rule_atom(field, value) else {
                    valid = false;
                    break;
                };
                groups.entry(group).or_default().push(rendered);
            }
            if !valid {
                break;
            }
        }
        if !valid || groups.is_empty() {
            unsupported += 1;
            continue;
        }

        // sing-box ORs matchers within one category (domain/IP, port, source
        // address, ...), then ANDs the non-empty categories. A classical
        // provider ORs its payload rows, so preserve that exact structure:
        // flatten a single category, or emit one explicit logical AND row.
        if groups.len() == 1 {
            for atom in groups.into_values().flatten() {
                if seen.insert(atom.clone()) {
                    payload.push(atom);
                }
            }
            continue;
        }
        let conditions = groups
            .into_values()
            .map(|mut atoms| {
                atoms.sort();
                atoms.dedup();
                if atoms.len() == 1 {
                    atoms.pop().unwrap_or_default()
                } else {
                    format!(
                        "OR,({})",
                        atoms
                            .into_iter()
                            .map(|atom| format!("({atom})"))
                            .collect::<Vec<_>>()
                            .join(",")
                    )
                }
            })
            .map(|condition| format!("({condition})"))
            .collect::<Vec<_>>()
            .join(",");
        let logical = format!("AND,({conditions})");
        if seen.insert(logical.clone()) {
            payload.push(logical);
        }
    }
    (payload, unsupported)
}

fn remote_rule_group(field: &str) -> Option<&'static str> {
    match field {
        "domain" | "domain_suffix" | "domain_keyword" | "domain_regex" | "ip_cidr" => {
            Some("destination")
        }
        "port" | "port_range" => Some("destination_port"),
        "source_ip_cidr" => Some("source_address"),
        "source_port" | "source_port_range" => Some("source_port"),
        "network" => Some("network"),
        "process_name" => Some("process_name"),
        "process_path" => Some("process_path"),
        _ => None,
    }
}

fn render_remote_rule_atom(field: &str, value: &serde_json::Value) -> Option<String> {
    match field {
        "domain" => domain_text(value, false).map(|value| format!("DOMAIN,{value}")),
        "domain_suffix" => domain_text(value, true).map(|value| format!("DOMAIN-SUFFIX,{value}")),
        "domain_keyword" => safe_rule_text(value).map(|value| format!("DOMAIN-KEYWORD,{value}")),
        "domain_regex" => safe_rule_text(value).map(|value| format!("DOMAIN-REGEX,{value}")),
        "ip_cidr" => cidr_text(value).map(|value| {
            let kind = if value.contains(':') {
                "IP-CIDR6"
            } else {
                "IP-CIDR"
            };
            format!("{kind},{value},no-resolve")
        }),
        "source_ip_cidr" => cidr_text(value).map(|value| format!("SRC-IP-CIDR,{value},no-resolve")),
        "process_name" => safe_rule_text(value).map(|value| format!("PROCESS-NAME,{value}")),
        "process_path" => safe_rule_text(value).map(|value| format!("PROCESS-PATH,{value}")),
        "network" => safe_rule_text(value)
            .map(str::to_ascii_lowercase)
            .filter(|value| matches!(value.as_str(), "tcp" | "udp"))
            .map(|value| format!("NETWORK,{value}")),
        "port" | "port_range" => port_text(value).map(|value| format!("DST-PORT,{value}")),
        "source_port" | "source_port_range" => {
            port_text(value).map(|value| format!("SRC-PORT,{value}"))
        }
        _ => None,
    }
}

/// Remote rule caches are untrusted network input. Classical provider entries
/// are comma-delimited strings, so reject separators/control characters that
/// could append an unexpected policy or inject another rule.
fn safe_rule_text(value: &serde_json::Value) -> Option<&str> {
    value
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .filter(|value| {
            !value
                .chars()
                .any(|character| character == ',' || character.is_control())
        })
}

fn domain_text(value: &serde_json::Value, suffix: bool) -> Option<String> {
    let value = safe_rule_text(value)?;
    let value = if suffix {
        value.trim_start_matches(['*', '.'])
    } else {
        value
    };
    if value.is_empty() {
        return None;
    }
    let ascii = to_ascii_domain(value);
    (!ascii.is_empty()).then_some(ascii)
}

fn cidr_text(value: &serde_json::Value) -> Option<&str> {
    let value = safe_rule_text(value)?;
    let (address, prefix) = value.split_once('/')?;
    let address = address.parse::<std::net::IpAddr>().ok()?;
    let prefix = prefix.parse::<u8>().ok()?;
    let valid = match address {
        std::net::IpAddr::V4(_) => prefix <= 32,
        std::net::IpAddr::V6(_) => prefix <= 128,
    };
    valid.then_some(value)
}

fn port_text(value: &serde_json::Value) -> Option<String> {
    let normalized = value
        .as_str()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        // sing-box uses `start:end`; Mihomo classical rules use `start-end`.
        .map(|value| value.replace(':', "-"))
        .or_else(|| value.as_u64().map(|value| value.to_string()))?;
    let ports = normalized
        .split('-')
        .map(str::parse::<u16>)
        .collect::<Result<Vec<_>, _>>()
        .ok()?;
    if ports.is_empty()
        || ports.len() > 2
        || ports.iter().any(|port| *port == 0)
        || (ports.len() == 2 && ports[0] > ports[1])
    {
        return None;
    }
    Some(normalized)
}

/// Whole-set rule for a builtin remote set expressed via geodata matchers.
fn builtin_remote_mihomo_rule(set: &RuleSet, target: &str) -> Option<String> {
    let matcher = match set.id.as_str() {
        "system-geosite-cn" => "GEOSITE,cn",
        "system-geoip-cn" => "GEOIP,cn",
        "system-geolocation-not-cn" => "GEOSITE,geolocation-!cn",
        _ => return None,
    };
    Some(format!("{matcher},{target}"))
}

/// Explicit private-range bypass (GEOIP,private is a v2ray/sing-box geodata
/// category that MaxMind mmdb — mihomo's geoip source — does not carry).
/// 198.18.0.0/15 (fake-ip) is intentionally absent: mihomo terminates fake-ip
/// internally before rule matching.
fn bypass_lan_rules() -> Vec<String> {
    const V4: [&str; 9] = [
        "0.0.0.0/8",
        "10.0.0.0/8",
        "100.64.0.0/10",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "224.0.0.0/4",
        "255.255.255.255/32",
    ];
    const V6: [&str; 4] = ["::1/128", "fc00::/7", "fe80::/10", "ff00::/8"];
    let mut rules = vec![
        format!("DOMAIN,localhost,{DIRECT_PROXY}"),
        format!("DOMAIN-SUFFIX,local,{DIRECT_PROXY}"),
    ];
    for cidr in V4 {
        rules.push(format!("IP-CIDR,{cidr},{DIRECT_PROXY},no-resolve"));
    }
    for cidr in V6 {
        rules.push(format!("IP-CIDR6,{cidr},{DIRECT_PROXY},no-resolve"));
    }
    rules
}

/// Subscription-declared resolvers for node server addresses (see
/// `domain::ServerDns`): `(hosts, proxy-server-nameserver-policy)`. A static
/// address pins its server under `hosts`; otherwise the server maps to its
/// resolver list. The first node to name a server decides it.
fn server_dns_blocks<'a>(nodes: impl Iterator<Item = &'a ProxyNode>) -> (Mapping, Mapping) {
    let mut hosts = Mapping::new();
    let mut policy = Mapping::new();
    for node in nodes {
        let Some(dns) = node.server_dns_hint() else {
            continue;
        };
        let server = str_yaml(&server_hostname(&node.server));
        if let Some(address) = &dns.host {
            if !hosts.contains_key(&server) {
                hosts.insert(server, str_yaml(address));
            }
        } else if !policy.contains_key(&server) {
            let resolvers: Vec<Yaml> = dns
                .nameservers
                .iter()
                .filter_map(|url| parse_dns_server_url(url))
                .map(|spec| str_yaml(&mihomo_resolver_url(&spec)))
                .collect();
            if !resolvers.is_empty() {
                policy.insert(server, Yaml::Sequence(resolvers));
            }
        }
    }
    (hosts, policy)
}

// —— DNS ——

/// Map the shared DnsSettings onto mihomo's dns block:
/// `nameserver` (the dns_final pool — sole fallback for unclassified
/// domains), `nameserver-policy` (per-domain classification from DNS rules
/// and rule-set dns strategies), `hosts`, and fake-ip when enabled — forced
/// when tun is on (mihomo requires it; the user's stored DNS settings are
/// not written back, so turning tun off restores them).
fn build_dns(opts: &BuildOptions, sets: &[RuleSet], nodes: &[ProxyNode]) -> Mapping {
    let mut policy_remote: Vec<String> = Vec::new();
    let mut policy_domestic: Vec<String> = Vec::new();
    let mut policy_local: Vec<String> = Vec::new();

    for rule in opts
        .dns
        .enabled_dns_rules()
        .into_iter()
        .filter(|r| r.enabled && !matches!(r.action, DnsAction::Block))
    {
        let Some(pat) = dns_pattern(rule.matcher, &rule.payload) else {
            continue;
        };
        match rule.action {
            DnsAction::Remote => policy_remote.push(pat),
            DnsAction::Domestic => policy_domestic.push(pat),
            _ => policy_local.push(pat),
        }
    }

    // Mihomo does not consume the local sing-box rule editor. Only system
    // geodata categories contribute resolver classification here.
    for set in sets
        .iter()
        .filter(|set| set.enabled && set.remote.is_some())
    {
        let mut classify = |pat: String, strategy: RuleSetDnsStrategy| match strategy {
            RuleSetDnsStrategy::Domestic => policy_domestic.push(pat),
            RuleSetDnsStrategy::Local => policy_local.push(pat),
            RuleSetDnsStrategy::Remote => policy_remote.push(pat),
        };
        let geosite = match set.id.as_str() {
            "system-geosite-cn" => Some("geosite:cn"),
            "system-geolocation-not-cn" => Some("geosite:geolocation-!cn"),
            _ => None, // ip-only / ordinary provider: no DNS classification
        };
        if let Some(geosite) = geosite {
            classify(geosite.to_string(), set.dns_strategy);
        }
    }

    // Static hosts (highest-priority answers).
    let mut hosts = Mapping::new();
    let effective_hosts = opts.dns.effective_hosts();
    if effective_hosts.enabled {
        for entry in &effective_hosts.entries {
            if entry.enabled && !entry.domain.trim().is_empty() && !entry.addr.trim().is_empty() {
                hosts.insert(
                    str_yaml(&to_ascii_domain(entry.domain.trim())),
                    str_yaml(entry.addr.trim()),
                );
            }
        }
    }
    // Node server addresses the subscription pins outright join the same
    // map; the user's own rows win on a collision.
    let (server_hosts, server_policy) = server_dns_blocks(nodes.iter());
    for (server, address) in server_hosts {
        if !hosts.contains_key(&server) {
            hosts.insert(server, address);
        }
    }

    let use_fakeip = opts.tun_enabled || opts.dns.fake_ip.enabled;
    let dns_final = opts.dns.normalize_dns_final();
    // Remote DoH egress goes through the active proxy group (mihomo's `#adapter`
    // fragment on DNS entries) — mirroring sing-box's remote-resolver detour
    // and Xray's dns-module routing. Direct egress hits the classic
    // chicken-and-egg: the DoH endpoints are unreachable without a proxy,
    // and the proxy's node hostnames resolve via proxy-server-nameserver
    // (plain UDP, always direct), which breaks the loop. Direct outbound
    // mode is the one exception — everything egresses direct there, DNS
    // included.
    let effective_remote = opts.dns.effective_remote_pool();
    let remote_pool: Vec<String> = match opts.outbound_mode {
        OutboundMode::Direct => effective_remote.clone(),
        OutboundMode::Global => effective_remote
            .iter()
            .map(|s| format!("{s}#{GLOBAL_GROUP}"))
            .collect(),
        OutboundMode::Rule => effective_remote
            .iter()
            .map(|s| format!("{s}#{MAIN_GROUP}"))
            .collect(),
    };
    let domestic_pool: Vec<String> = DOMESTIC_DNS_POOL.iter().map(|s| (*s).to_string()).collect();
    // mihomo supports the `system` resolver natively — local-classified
    // domains and dns_final=local use it; domestic stays plain-UDP.
    let system_pool: Vec<String> = vec!["system".into()];
    let default_ns: &[String] = match dns_final {
        "domestic" => &domestic_pool,
        "local" => &system_pool,
        _ => &remote_pool,
    };

    let mut dns = Mapping::new();
    dns.insert(str_yaml("enable"), Yaml::Bool(true));
    if !hosts.is_empty() {
        dns.insert(str_yaml("hosts"), Yaml::Mapping(hosts));
    }
    // Bootstrap resolver for DoH hostnames (plain UDP, always direct).
    dns.insert(str_yaml("default-nameserver"), dns_seq(&domestic_pool));
    // Node server hostnames resolve through a dedicated plain-UDP list —
    // never the DoH default or the policy classification. Without this,
    // `dns_final=remote` makes url-test health checks dial blocked DoH
    // endpoints first, which need a working proxy to reach, which needs
    // its hostname resolved first (chicken-and-egg → "mihomo-dns resolver:
    // no address for <node-host>" WARNs).
    dns.insert(str_yaml("proxy-server-nameserver"), dns_seq(&domestic_pool));
    // Nodes whose server resolves only through the resolvers their
    // subscription declares (private airport domains) are keyed here —
    // mihomo races a server's entries and every other hostname keeps
    // using the lists above.
    if !server_policy.is_empty() {
        dns.insert(
            str_yaml("proxy-server-nameserver-policy"),
            Yaml::Mapping(server_policy),
        );
    }
    dns.insert(str_yaml("nameserver"), dns_seq(default_ns));
    // 默认解析池是唯一兜底，不跨池发起明文查询。
    if !policy_remote.is_empty() || !policy_domestic.is_empty() || !policy_local.is_empty() {
        let mut policy = Mapping::new();
        for pat in policy_domestic {
            policy.insert(str_yaml(&pat), dns_seq(&domestic_pool));
        }
        // Remote-classified domains resolve via the proxy-egress DoH pool.
        for pat in policy_remote {
            policy.insert(str_yaml(&pat), dns_seq(&remote_pool));
        }
        for pat in policy_local {
            policy.insert(str_yaml(&pat), dns_seq(&system_pool));
        }
        dns.insert(str_yaml("nameserver-policy"), Yaml::Mapping(policy));
    }
    if use_fakeip {
        dns.insert(str_yaml("enhanced-mode"), str_yaml("fake-ip"));
        dns.insert(
            str_yaml("fake-ip-range"),
            str_yaml(&opts.dns.fake_ip.inet4_range),
        );
        let filter: Vec<Yaml> = opts
            .dns
            .fake_ip
            .bypass
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .map(str_yaml)
            .collect();
        if !filter.is_empty() {
            dns.insert(str_yaml("fake-ip-filter"), Yaml::Sequence(filter));
        }
    }
    dns
}

/// nameserver-policy key for one of our DNS matchers (exact / +.suffix;
/// keywords have no policy form).
fn dns_pattern(matcher: DomainMatcher, payload: &str) -> Option<String> {
    let payload = payload.trim();
    if payload.is_empty() {
        return None;
    }
    match matcher {
        DomainMatcher::Domain => Some(to_ascii_domain(payload)),
        DomainMatcher::DomainSuffix => Some(format!("+.{}", to_ascii_domain(payload))),
        DomainMatcher::DomainKeyword => None,
    }
}

// —— proxies ——

/// An explicit direct proxy has the same routing behavior as Mihomo's magic
/// `DIRECT`, but accepts `ip-version` for actual domain dialing.
fn direct_proxy(opts: &BuildOptions) -> Mapping {
    let mut proxy = Mapping::new();
    proxy.insert(str_yaml("name"), str_yaml(DIRECT_PROXY));
    proxy.insert(str_yaml("type"), str_yaml("direct"));
    let ip_version = match opts.direct_ip_strategy {
        crate::domain::DirectIpStrategy::PreferIpv4 => Some("ipv4-prefer"),
        crate::domain::DirectIpStrategy::Ipv4Only => Some("ipv4"),
        crate::domain::DirectIpStrategy::System => None,
    };
    if let Some(ip_version) = ip_version {
        proxy.insert(str_yaml("ip-version"), str_yaml(ip_version));
    }
    proxy
}

/// Map one node to a Clash proxy mapping (field names mirror what our own
/// `subscription::clash` parser reads — the authoritative inverse).
/// Proxy entry for the generated config. A verbatim raw body (clash-parsed
/// nodes carry one — see `ProxyNode::raw`) wins: mihomo parses its own
/// dialect natively, so re-emitting the original entry is lossless, while
/// rebuilding from the model is a sing-box-shaped projection that can drop
/// provider params. The `name` key is rewritten into the app tag space
/// (`node-<id16>`) — every group member, rule pin and Clash-API PUT
/// addresses nodes by that tag.
fn mihomo_proxy_mapping(node: &ProxyNode) -> AppResult<Mapping> {
    if let Some(raw) = node.raw.as_deref() {
        let value: serde_yaml::Value = serde_yaml::from_str(raw).map_err(|e| {
            AppError::Config(format!("节点 {} 的原文条目不是合法 YAML：{e}", node.name))
        })?;
        let mut map = value
            .as_mapping()
            .cloned()
            .ok_or_else(|| AppError::Config(format!("节点 {} 的原文条目不是映射", node.name)))?;
        map.insert(str_yaml("name"), str_yaml(&outbound_tag(node)));
        return Ok(map);
    }
    if matches!(node.protocol, Protocol::Unknown) {
        // supports_node admits Unknown only with a raw body; a stale store
        // without one must not hit the unreachable arm below.
        return Err(AppError::Config(format!(
            "节点 {} 为未建模类型且缺少原文，无法生成 mihomo 出站",
            node.name
        )));
    }
    Ok(node_to_mihomo_proxy(node))
}

fn node_to_mihomo_proxy(node: &ProxyNode) -> Mapping {
    let mut m = Mapping::new();
    m.insert(str_yaml("name"), str_yaml(&outbound_tag(node)));
    m.insert(
        str_yaml("type"),
        str_yaml(match node.protocol {
            Protocol::Shadowsocks => "ss",
            Protocol::Vmess => "vmess",
            Protocol::Vless => "vless",
            Protocol::Trojan => "trojan",
            Protocol::Hysteria2 => "hysteria2",
            Protocol::Socks5 => "socks5",
            Protocol::Http => "http",
            Protocol::AnyTls => "anytls",
            Protocol::Snell => "snell",
            Protocol::Tuic => "tuic",
            Protocol::WireGuard => "wireguard",
            Protocol::Hysteria => "hysteria",
            Protocol::Ssh => "ssh",
            Protocol::Masque => "masque",
            Protocol::Sudoku => "sudoku",
            _ => unreachable!("filtered by CoreKind::Mihomo::supports upstream"),
        }),
    );
    m.insert(str_yaml("server"), str_yaml(&node.server));
    m.insert(str_yaml("port"), num_yaml(node.port.into()));
    if node.udp == Some(true) {
        m.insert(str_yaml("udp"), Yaml::Bool(true));
    }

    match &node.config {
        ProtocolConfig::Shadowsocks {
            method,
            password,
            plugin,
            plugin_opts,
            ..
        } => {
            m.insert(str_yaml("cipher"), str_yaml(method));
            m.insert(str_yaml("password"), str_yaml(password));
            apply_ss_plugin(&mut m, plugin.as_deref(), plugin_opts.as_deref());
        }
        ProtocolConfig::Vmess {
            uuid,
            alter_id,
            security,
        } => {
            m.insert(str_yaml("uuid"), str_yaml(uuid));
            m.insert(str_yaml("alterId"), num_yaml((*alter_id).into()));
            m.insert(str_yaml("cipher"), str_yaml(security));
        }
        ProtocolConfig::Vless { uuid, flow, .. } => {
            m.insert(str_yaml("uuid"), str_yaml(uuid));
            if let Some(flow) = flow.as_deref().filter(|f| !f.trim().is_empty()) {
                m.insert(str_yaml("flow"), str_yaml(flow));
            }
        }
        ProtocolConfig::Trojan { password } => {
            m.insert(str_yaml("password"), str_yaml(password));
        }
        ProtocolConfig::Hysteria2 {
            password,
            obfs,
            obfs_password,
            ..
        } => {
            m.insert(str_yaml("password"), str_yaml(password));
            if let Some(obfs) = obfs.as_deref().filter(|s| !s.trim().is_empty()) {
                m.insert(str_yaml("obfs"), str_yaml(obfs));
                if let Some(pw) = obfs_password.as_deref().filter(|s| !s.trim().is_empty()) {
                    m.insert(str_yaml("obfs-password"), str_yaml(pw));
                }
            }
        }
        ProtocolConfig::Socks5 { username, password } => {
            if let Some(u) = username.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("username"), str_yaml(u));
            }
            if let Some(p) = password.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("password"), str_yaml(p));
            }
        }
        ProtocolConfig::Http {
            username, password, ..
        } => {
            if let Some(u) = username.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("username"), str_yaml(u));
            }
            if let Some(p) = password.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("password"), str_yaml(p));
            }
        }
        ProtocolConfig::AnyTls { password } => {
            m.insert(str_yaml("password"), str_yaml(password));
        }
        ProtocolConfig::Snell {
            psk,
            version,
            userkey,
            obfs_mode,
            obfs_host,
            ..
        } => {
            m.insert(str_yaml("psk"), str_yaml(psk));
            m.insert(str_yaml("version"), str_yaml(&version.to_string()));
            if let Some(key) = userkey.as_deref().filter(|s| !s.trim().is_empty()) {
                m.insert(str_yaml("userkey"), str_yaml(key));
            }
            if let Some(mode) = obfs_mode.as_deref().filter(|s| !s.trim().is_empty()) {
                let mut opts = Mapping::new();
                opts.insert(str_yaml("mode"), str_yaml(mode));
                if let Some(host) = obfs_host.as_deref().filter(|s| !s.trim().is_empty()) {
                    opts.insert(str_yaml("host"), str_yaml(host));
                }
                m.insert(str_yaml("obfs-opts"), Yaml::Mapping(opts));
            }
        }
        ProtocolConfig::Tuic {
            uuid,
            password,
            congestion_control,
            udp_relay_mode,
            zero_rtt_handshake,
        } => {
            m.insert(str_yaml("uuid"), str_yaml(uuid));
            m.insert(str_yaml("password"), str_yaml(password));
            if let Some(cc) = congestion_control.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("congestion-controller"), str_yaml(cc));
            }
            if let Some(mode) = udp_relay_mode.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("udp-relay-mode"), str_yaml(mode));
            }
            if *zero_rtt_handshake {
                m.insert(str_yaml("reduce-rtt"), Yaml::Bool(true));
            }
        }
        ProtocolConfig::WireGuard {
            local_address,
            private_key,
            peer_public_key,
            pre_shared_key,
            reserved,
            mtu,
        } => {
            m.insert(str_yaml("private-key"), str_yaml(private_key));
            m.insert(str_yaml("public-key"), str_yaml(peer_public_key));
            if let Some(psk) = pre_shared_key.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("pre-shared-key"), str_yaml(psk));
            }
            if let Some(ip) = local_address.first() {
                m.insert(str_yaml("ip"), str_yaml(ip));
            }
            if let Some(ip6) = local_address.get(1) {
                m.insert(str_yaml("ipv6"), str_yaml(ip6));
            }
            if !reserved.is_empty() {
                m.insert(
                    str_yaml("reserved"),
                    Yaml::Sequence(reserved.iter().map(|b| num_yaml((*b).into())).collect()),
                );
            }
            if let Some(mtu) = mtu {
                m.insert(str_yaml("mtu"), num_yaml((*mtu).into()));
            }
        }
        ProtocolConfig::Hysteria {
            auth,
            auth_base64: _,
            up_mbps,
            down_mbps,
            obfs,
        } => {
            m.insert(str_yaml("auth-str"), str_yaml(auth));
            if let Some(up) = up_mbps {
                m.insert(str_yaml("up"), str_yaml(&up.to_string()));
            }
            if let Some(down) = down_mbps {
                m.insert(str_yaml("down"), str_yaml(&down.to_string()));
            }
            if let Some(obfs) = obfs.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("obfs"), str_yaml(obfs));
            }
        }
        ProtocolConfig::Ssh {
            user,
            password,
            private_key,
            private_key_passphrase,
            ..
        } => {
            m.insert(str_yaml("username"), str_yaml(user));
            if let Some(p) = password.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("password"), str_yaml(p));
            }
            if let Some(pk) = private_key.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("private-key"), str_yaml(pk));
            }
            if let Some(pp) = private_key_passphrase.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("private-key-passphrase"), str_yaml(pp));
            }
        }
        // Unsupported protocols were filtered before mapping; nothing to add.
        _ => {}
    }

    if let ProtocolConfig::Sudoku { settings } = &node.config {
        if let Ok(Yaml::Mapping(options)) = serde_yaml::to_value(settings) {
            m.extend(options);
        }
        return m;
    }

    // MASQUE carries TLS inherently (HTTP/3): mihomo takes sni /
    // skip-cert-verify but no `tls` flag, so bypass `apply_tls`.
    if let ProtocolConfig::Masque {
        private_key,
        public_key,
        ip,
        ipv6,
        mtu,
        network,
        congestion_controller,
    } = &node.config
    {
        m.insert(str_yaml("private-key"), str_yaml(private_key));
        m.insert(str_yaml("public-key"), str_yaml(public_key));
        if let Some(ip) = ip.as_deref().filter(|s| !s.trim().is_empty()) {
            m.insert(str_yaml("ip"), str_yaml(ip));
        }
        if let Some(ip6) = ipv6.as_deref().filter(|s| !s.trim().is_empty()) {
            m.insert(str_yaml("ipv6"), str_yaml(ip6));
        }
        if let Some(mtu) = mtu {
            m.insert(str_yaml("mtu"), num_yaml((*mtu).into()));
        }
        if let Some(net) = network.as_deref().filter(|s| !s.trim().is_empty()) {
            m.insert(str_yaml("network"), str_yaml(net));
        }
        if let Some(cc) = congestion_controller
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            m.insert(str_yaml("congestion-controller"), str_yaml(cc));
        }
        if let Some(tls) = &node.tls {
            if let Some(sn) = tls.server_name.as_deref().filter(|s| !s.is_empty()) {
                m.insert(str_yaml("sni"), str_yaml(sn));
            }
            if tls.insecure == Some(true) {
                m.insert(str_yaml("skip-cert-verify"), Yaml::Bool(true));
            }
        }
        return m;
    }

    apply_tls(&mut m, node);
    apply_transport(&mut m, node);
    m
}

/// SIP003 plugin string → mihomo plugin/plugin-opts (simple-obfs /
/// v2ray-plugin; shadow-tls nodes were skipped upstream).
fn apply_ss_plugin(m: &mut Mapping, plugin: Option<&str>, opts: Option<&str>) {
    let Some(plugin) = plugin.filter(|p| !p.trim().is_empty()) else {
        return;
    };
    let plugin = plugin.trim();
    let is_v2ray = plugin.contains("v2ray-plugin");
    let name = if is_v2ray { "v2ray-plugin" } else { "obfs" };
    m.insert(str_yaml("plugin"), str_yaml(name));
    // Parse the SIP003 k=v;k=v string back into mihomo's typed opts.
    let mut mode = None;
    let mut host = None;
    let mut path = None;
    let mut tls = false;
    if let Some(opts) = opts {
        for pair in opts.split(';') {
            let mut kv = pair.splitn(2, '=');
            let key = kv.next().unwrap_or("").trim();
            let value = kv.next().unwrap_or("").trim();
            match key {
                "obfs" | "mode" => mode = Some(value.to_string()),
                "obfs-host" | "host" => host = Some(value.to_string()),
                "path" => path = Some(value.to_string()),
                "tls" => tls = value.eq_ignore_ascii_case("true") || value == "1",
                _ => {}
            }
        }
    }
    if mode.is_none() && is_v2ray {
        mode = Some("websocket".into());
    }
    if mode.is_some() || host.is_some() || path.is_some() || tls {
        let mut o = Mapping::new();
        if let Some(mode) = mode.filter(|s| !s.is_empty()) {
            o.insert(str_yaml("mode"), str_yaml(&mode));
        }
        if let Some(host) = host.filter(|s| !s.is_empty()) {
            o.insert(str_yaml("host"), str_yaml(&host));
        }
        if let Some(path) = path.filter(|s| !s.is_empty()) {
            o.insert(str_yaml("path"), str_yaml(&path));
        }
        if tls {
            o.insert(str_yaml("tls"), Yaml::Bool(true));
        }
        m.insert(str_yaml("plugin-opts"), Yaml::Mapping(o));
    }
}

/// TLS block: `tls`/`servername` for vmess/vless, `sni` for the rest, plus
/// alpn / skip-cert-verify / client-fingerprint / reality-opts.
fn apply_tls(m: &mut Mapping, node: &ProxyNode) {
    let Some(tls) = &node.tls else { return };
    let sni_field = match node.protocol {
        Protocol::Vmess | Protocol::Vless => "servername",
        _ => "sni",
    };
    let has_reality = tls.reality_public_key.is_some() || tls.reality_short_id.is_some();
    if has_reality {
        let mut reality = Mapping::new();
        if let Some(pk) = tls.reality_public_key.as_deref().filter(|s| !s.is_empty()) {
            reality.insert(str_yaml("public-key"), str_yaml(pk));
        }
        if let Some(sid) = tls.reality_short_id.as_deref().filter(|s| !s.is_empty()) {
            reality.insert(str_yaml("short-id"), str_yaml(sid));
        }
        m.insert(str_yaml("reality-opts"), Yaml::Mapping(reality));
    }
    if tls.enabled || has_reality {
        m.insert(str_yaml("tls"), Yaml::Bool(true));
        if let Some(sn) = tls.server_name.as_deref().filter(|s| !s.is_empty()) {
            m.insert(str_yaml(sni_field), str_yaml(sn));
        }
    }
    if tls.insecure == Some(true) {
        m.insert(str_yaml("skip-cert-verify"), Yaml::Bool(true));
    }
    if let Some(alpn) = tls.alpn.as_ref().filter(|a| !a.is_empty()) {
        m.insert(
            str_yaml("alpn"),
            Yaml::Sequence(alpn.iter().map(|a| str_yaml(a)).collect()),
        );
    }
    if let Some(fp) = tls.utls_fingerprint.as_deref().filter(|s| !s.is_empty()) {
        m.insert(str_yaml("client-fingerprint"), str_yaml(fp));
    }
}

/// Transport: network + typed opts (ws / grpc / h2 / httpupgrade).
fn apply_transport(m: &mut Mapping, node: &ProxyNode) {
    let Some(transport) = &node.transport else {
        return;
    };
    match transport {
        Transport::Tcp => {}
        Transport::Ws {
            path,
            headers,
            max_early_data,
        } => {
            m.insert(str_yaml("network"), str_yaml("ws"));
            let mut o = Mapping::new();
            if let Some(path) = path.as_deref().filter(|s| !s.is_empty()) {
                o.insert(str_yaml("path"), str_yaml(path));
            }
            if let Some(headers) = headers {
                let mut h = Mapping::new();
                for (key, value) in headers {
                    h.insert(str_yaml(key), str_yaml(value));
                }
                if !h.is_empty() {
                    o.insert(str_yaml("headers"), Yaml::Mapping(h));
                }
            }
            if let Some(n) = max_early_data {
                o.insert(str_yaml("max-early-data"), num_yaml((*n).into()));
            }
            if !o.is_empty() {
                m.insert(str_yaml("ws-opts"), Yaml::Mapping(o));
            }
        }
        Transport::Grpc { service_name } => {
            m.insert(str_yaml("network"), str_yaml("grpc"));
            if let Some(name) = service_name.as_deref().filter(|s| !s.is_empty()) {
                let mut o = Mapping::new();
                o.insert(str_yaml("grpc-service-name"), str_yaml(name));
                m.insert(str_yaml("grpc-opts"), Yaml::Mapping(o));
            }
        }
        Transport::Http { path, host } => {
            m.insert(str_yaml("network"), str_yaml("h2"));
            let mut o = Mapping::new();
            if let Some(path) = path.as_deref().filter(|s| !s.is_empty()) {
                o.insert(str_yaml("path"), Yaml::Sequence(vec![str_yaml(path)]));
            }
            if let Some(host) = host.as_ref().filter(|h| !h.is_empty()) {
                o.insert(
                    str_yaml("host"),
                    Yaml::Sequence(host.iter().map(|s| str_yaml(s)).collect()),
                );
            }
            if !o.is_empty() {
                m.insert(str_yaml("h2-opts"), Yaml::Mapping(o));
            }
        }
        Transport::HttpUpgrade { path, host } => {
            m.insert(str_yaml("network"), str_yaml("httpupgrade"));
            let mut o = Mapping::new();
            if let Some(path) = path.as_deref().filter(|s| !s.is_empty()) {
                o.insert(str_yaml("path"), str_yaml(path));
            }
            if let Some(host) = host.as_deref().filter(|s| !s.is_empty()) {
                o.insert(str_yaml("host"), str_yaml(host));
            }
            if !o.is_empty() {
                m.insert(str_yaml("httpupgrade-opts"), Yaml::Mapping(o));
            }
        }
        // Unreachable in practice: Mihomo.supports_node rejects xhttp nodes
        // (kept Xray-only in this app), so they never reach the generator.
        Transport::Xhttp { .. } => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::{AutoSelectMode, DnsSettings, Rule, RuleTarget, RuleType, TlsConfig};

    fn vless_node(name: &str, flow: Option<&str>) -> ProxyNode {
        ProxyNode {
            id: String::new(),
            name: name.into(),
            protocol: Protocol::Vless,
            server: "example.com".into(),
            port: 443,
            tls: Some(TlsConfig {
                enabled: true,
                server_name: Some("sni.example.com".into()),
                insecure: None,
                alpn: None,
                utls_fingerprint: Some("chrome".into()),
                reality_public_key: Some("pbk".into()),
                reality_short_id: Some("abcd0123".into()),
            }),
            transport: Some(Transport::Tcp),
            udp: None,
            config: ProtocolConfig::Vless {
                uuid: "uuid-1".into(),
                flow: flow.map(str::to_string),
                packet_encoding: "xudp".into(),
            },
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        }
        .with_computed_id()
    }

    /** Non-REALITY vless node — the shape mihomo accepts (vless_node carries
     * REALITY, which mihomo filters out since the handshake incompatibility). */
    fn plain_node(name: &str) -> ProxyNode {
        let mut n = vless_node(name, None);
        n.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("sni.example.com".into()),
            ..Default::default()
        });
        n
    }

    fn ss_node(name: &str) -> ProxyNode {
        ProxyNode {
            id: String::new(),
            name: name.into(),
            protocol: Protocol::Shadowsocks,
            server: "example.com".into(),
            port: 8388,
            tls: None,
            transport: None,
            udp: Some(true),
            config: ProtocolConfig::Shadowsocks {
                method: "aes-256-gcm".into(),
                password: "pw".into(),
                plugin: None,
                plugin_opts: None,
                shadow_tls: None,
            },
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        }
        .with_computed_id()
    }

    fn default_opts() -> BuildOptions {
        BuildOptions {
            node_subscriptions: std::collections::HashMap::new(),
            mixed_port: 2080,
            allow_lan: false,
            api_port: 19090,
            extra_inbounds: Vec::new(),
            api_secret: String::new(),
            current_node_id: None,
            log_level: "info".into(),
            rules: Vec::new(),
            rule_sets: Vec::new(),
            tun_enabled: false,
            tun_stack: "mixed".into(),
            dns: DnsSettings::default(),
            outbound_mode: OutboundMode::Rule,
            route_final: "proxy".into(),
            auto_select: AutoSelectMode::Off,
            probe_url: String::new(),
            find_process: true,
            tun_ipv6: false,
            block_quic: false,
            bypass_lan: true,
            direct_ip_strategy: crate::domain::DirectIpStrategy::PreferIpv4,
            tun_interface_name: None,
            mihomo_configs: Vec::new(),
            sidecar: None,
            probe: None,
            tls_fragment_singbox: false,
            tls_fragment_xray: false,
        }
    }

    #[test]
    fn service_diagnostic_is_authenticated_loopback_and_keeps_user_groups() {
        let mut opts = default_opts();
        opts.api_secret = "diagnostic-fixture".into();
        let node = vless_node("private-test", None);
        let doc = parse(&build_mihomo_config(&[node], &opts).unwrap());
        let groups = doc["proxy-groups"].as_sequence().unwrap();
        let group = groups
            .iter()
            .find(|item| item["name"].as_str() == Some(super::super::SERVICE_DIAG_SELECTOR_TAG))
            .unwrap();
        assert_eq!(group["hidden"].as_bool(), Some(true));
        assert!(group["proxies"]
            .as_sequence()
            .unwrap()
            .contains(&str_yaml(DIRECT_PROXY)));
        let listener = doc["listeners"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|item| item["name"].as_str() == Some(super::super::SERVICE_DIAG_INBOUND_TAG))
            .unwrap();
        assert_eq!(listener["listen"].as_str(), Some("127.0.0.1"));
        assert_eq!(
            listener["proxy"].as_str(),
            Some(super::super::SERVICE_DIAG_SELECTOR_TAG)
        );
        assert_eq!(
            listener["users"][0]["username"].as_str(),
            Some("service-probe")
        );
        assert_eq!(
            listener["users"][0]["password"].as_str(),
            Some("diagnostic-fixture")
        );
        assert_eq!(doc["mode"].as_str(), Some("rule"));
    }

    fn parse(built: &BuiltMihomoConfig) -> serde_yaml::Value {
        serde_yaml::from_str(&built.yaml).expect("generated yaml parses")
    }

    /// A rescued openvpn entry: `Protocol::Unknown` + verbatim raw body
    /// (parse path: `MIHOMO_UNMODELED_TYPES`). Model fields are projections —
    /// generation must embed the raw entry with only the name rewritten.
    fn openvpn_node(name: &str) -> ProxyNode {
        let mut n = ss_node(name);
        n.protocol = Protocol::Unknown;
        n.config = ProtocolConfig::Unknown;
        n.server = "o.example.com".into();
        n.port = 1194;
        n.raw = Some(format!(
            "name: {name}\ntype: openvpn\nserver: o.example.com\nport: 1194\n\
             protocol: udp\ncipher: AES-256-GCM\nusername: u\npassword: p\n\
             ca: |\n  -----BEGIN CERTIFICATE-----\n  MIIBfake\n  -----END CERTIFICATE-----\n"
        ));
        n
    }

    #[test]
    fn openvpn_unknown_raw_passthrough_shape() {
        let node = openvpn_node("ov");
        let tag = node_tag_of(&node);
        // Main config: verbatim entry under the rewritten tag.
        let built = build_mihomo_config(&[node.clone()], &default_opts()).expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["type"].as_str(), Some("openvpn"));
        assert_eq!(proxy["name"].as_str(), Some(tag.as_str()));
        assert_eq!(proxy["server"].as_str(), Some("o.example.com"));
        assert_eq!(proxy["cipher"].as_str(), Some("AES-256-GCM"));
        assert!(
            proxy["ca"]
                .as_str()
                .is_some_and(|c| c.contains("BEGIN CERTIFICATE")),
            "ca block must ride along verbatim"
        );
        // Sidecar config: same entry + the loopback listener pinned to it.
        let side = build_mihomo_sidecar_config(&[(node, 20890u16)]).expect("sidecar build");
        let sdoc = parse(&side);
        assert_eq!(sdoc["proxies"][0]["type"].as_str(), Some("openvpn"));
        assert_eq!(sdoc["listeners"][0]["proxy"].as_str(), Some(tag.as_str()));
    }

    /// Self-signed CA for the openvpn live test — mihomo PEM-parses the
    /// inline `ca` block at config build, so it must be a real certificate.
    const OPENVPN_LIVE_CA: &str = "-----BEGIN CERTIFICATE-----
MIIC7zCCAdegAwIBAgIUYB9B48G3fOOaO6yVD+VTrk4WFO8wDQYJKoZIhvcNAQEL
BQAwIDEeMBwGA1UEAwwVc2F0ZWxpdGUtb3BlbnZwbi10ZXN0MB4XDTI2MTAwMzA2
MDIwNFoXDTM2MDkzMDA2MDIwNFowIDEeMBwGA1UEAwwVc2F0ZWxpdGUtb3BlbnZw
bi10ZXN0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAvS2Z1eVieLjP
4brEefHlcqe04At5B7CeZmrtrvZwRZ18f+g34dzBWXjxJ4oAQRGavHODdSP1cSaa
aiOuDT37wM7WwL9TtThoef2zscvk8fzONBWkemSGMJ6a+VP/ytV/zJzA/x6Q2+UH
z2IoJJ9+XcikZh+QwsTB945KPSN1Nd4BSU3a8KoYJMNX0k+tgSJpmcurzxA+GTDW
MGi1/Kk1p055rTBv5e8wlcIn4q5HIeTsFBjeDjo358s1fJht8LVSl3HtIwGlP9QK
i6IZl/fgjb5PxzEcEuzqYFZ08eGYzgvwza2JcFa4MSWdrm5TaG+HRnSPdWMNZFu0
gUhSJyR+RQIDAQABoyEwHzAdBgNVHQ4EFgQUj+/JU80URdTG7GpITSlcz9gmOrIw
DQYJKoZIhvcNAQELBQADggEBAItyx5QkJVM+RMu7c2Br98vHrMl+qhv74r7JSKGH
FM42IlOYqDhdSkjp4h8JxyNrZ2uRCNHtH8ikDoV2BElSY5fIakblpljssz2RCe4L
maTUjO61EhaFZaQOLNkgJqrp3ATW1vWmUInvM86mg72udWT6pDnVnEAU+KwYv/xM
hmGz28We73k6iersHQf5kWsaRQTpITVUgE2EHAg5kB+yNuRR6ixG+dbke7ZWmqfb
3rxAHfPYvKtB3zbtjMOfxUjfBPeZWAs793oXrxdqM+x+7aBy+byJYGyYqrgBm9eh
Dh8aZf9uMe34poL6mGQxVWTsiVWSiQbcgOzxHI8Bu6Vebx4=
-----END CERTIFICATE-----
";

    /// `cargo test --lib config::mihomo::tests::live_mihomo_openvpn_raw_validates -- --ignored`
    #[test]
    #[ignore]
    fn live_mihomo_openvpn_raw_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo)
            .expect("bundled mihomo binary — run the fetch-bundled-mihomo script");
        let mut node = openvpn_node("live");
        node.raw = Some(format!(
            "name: live\ntype: openvpn\nserver: 127.0.0.1\nport: 1194\nprotocol: udp\n\
             cipher: AES-256-GCM\nusername: u\npassword: p\nca: |\n{}\n",
            OPENVPN_LIVE_CA
                .lines()
                .map(|l| format!("  {l}"))
                .collect::<Vec<_>>()
                .join("\n")
        ));
        let main = build_mihomo_config(&[node.clone()], &default_opts()).expect("main build");
        let side = build_mihomo_sidecar_config(&[(node, 20890u16)]).expect("sidecar build");
        for (label, built) in [("main", &main), ("sidecar", &side)] {
            let tmp = std::env::temp_dir().join(format!(
                "satelite-mihomo-openvpn-live-{label}-{}-{}.yaml",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            std::fs::write(&tmp, &built.yaml).unwrap();
            let output = std::process::Command::new(&bin)
                .args(["-t", "-f"])
                .arg(&tmp)
                .output()
                .expect("spawn mihomo");
            let _ = std::fs::remove_file(&tmp);
            assert!(
                output.status.success(),
                "mihomo -t rejected the {label} openvpn config:\n{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr),
            );
        }
    }

    #[test]
    fn user_template_overrides_subscription_policy_and_uses_2080() {
        let node = ss_node("manual node");
        let template = crate::domain::MihomoTemplate::default();
        let mut opts = default_opts();
        opts.mihomo_configs = vec![super::super::mihomo_template::encode_template(&template)];
        let doc = parse(&build_mihomo_config(&[node.clone()], &opts).unwrap());
        assert_eq!(doc["mixed-port"].as_u64(), Some(2080));
        assert!(doc.get("port").is_none() && doc.get("socks-port").is_none());
        assert_eq!(
            doc["dns"]["direct-nameserver-follow-policy"].as_bool(),
            Some(true)
        );
        assert_eq!(doc["dns"]["enhanced-mode"].as_str(), Some("fake-ip"));
        assert_eq!(doc["dns"]["ipv6"].as_bool(), Some(false));
        assert_eq!(doc["proxy-groups"].as_sequence().unwrap().len(), 18);
        let groups = doc["proxy-groups"].as_sequence().unwrap();
        let manual = groups
            .iter()
            .find(|g| g["name"].as_str() == Some("🚀 手动选择"))
            .unwrap();
        assert!(manual["proxies"]
            .as_sequence()
            .unwrap()
            .contains(&str_yaml(&outbound_tag(&node))));
        assert_eq!(
            doc["rules"].as_sequence().unwrap().last().unwrap().as_str(),
            Some("MATCH,🐟 其他域名")
        );
        for mode in [OutboundMode::Global, OutboundMode::Direct] {
            opts.outbound_mode = mode;
            let next = parse(&build_mihomo_config(&[node.clone()], &opts).unwrap());
            let groups = next["proxy-groups"].as_sequence().unwrap();
            assert_eq!(
                groups.len(),
                if mode == OutboundMode::Global { 1 } else { 0 }
            );
            if mode == OutboundMode::Global {
                assert_eq!(groups[0]["name"].as_str(), Some("GLOBAL"));
            }
            let fallback = next["dns"]["fallback"][0].as_str().unwrap();
            assert!(!fallback.ends_with("#proxy"));
        }
    }

    #[test]
    #[ignore]
    fn live_mihomo_user_template_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo).expect("bundled Mihomo");
        let mut opts = default_opts();
        opts.mihomo_configs = vec![crate::config::mihomo_template::encode_template(
            &crate::domain::MihomoTemplate::default(),
        )];
        for mode in [
            OutboundMode::Rule,
            OutboundMode::Global,
            OutboundMode::Direct,
        ] {
            opts.outbound_mode = mode;
            let built = build_mihomo_config(&[ss_node("node")], &opts).unwrap();
            let mut doc: Yaml = serde_yaml::from_str(&built.yaml).unwrap();
            // Use the inline cache equivalent so validation does not depend
            // on external rule-list availability or consume subscription data.
            if let Some(providers) = doc.get_mut("rule-providers").and_then(Yaml::as_mapping_mut) {
                for (_, provider) in providers {
                    *provider = serde_yaml::from_str("type: inline\nbehavior: classical\npayload: ['DOMAIN-SUFFIX,example.test']").unwrap();
                }
            }
            let temp = std::env::temp_dir().join(format!(
                "satelite-template-{:?}-{}.yaml",
                mode,
                std::process::id()
            ));
            std::fs::write(&temp, serde_yaml::to_string(&doc).unwrap()).unwrap();
            let output = std::process::Command::new(&bin)
                .args(["-t", "-f"])
                .arg(&temp)
                .output()
                .unwrap();
            let _ = std::fs::remove_file(&temp);
            assert!(
                output.status.success(),
                "Mihomo rejected {:?}: {}{}",
                mode,
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
        }
    }

    #[test]
    fn sudoku_import_edit_main_and_sidecar_keep_options() {
        let original = crate::subscription::parse_clash_yaml("proxies:\n- {name: test, type: sudoku, server: 127.0.0.1, port: 443, key: 123e4567-e89b-12d3-a456-426614174000, aead-method: chacha20-poly1305, table-type: prefer_ascii, padding-min: 2, padding-max: 7, enable-pure-downlink: false, httpmask: {mode: ws, tls: true, host: cdn.example.com, path-root: api}}")
            .unwrap().nodes.remove(0);
        let edited = crate::subscription::draft_to_node(
            &crate::subscription::node_to_draft(&original),
            None,
        )
        .unwrap();
        for node in [original, edited] {
            let main = parse(&build_mihomo_config(&[node.clone()], &default_opts()).unwrap());
            let side = parse(&build_mihomo_sidecar_config(&[(node.clone(), 20890)]).unwrap());
            for doc in [main, side] {
                assert_eq!(doc["proxies"][0]["type"].as_str(), Some("sudoku"));
                assert_eq!(
                    doc["proxies"][0]["httpmask"]["path-root"].as_str(),
                    Some("api")
                );
                assert_eq!(doc["proxies"][0]["padding-min"].as_u64(), Some(2));
            }
        }
    }

    #[test]
    #[ignore]
    fn live_mihomo_sudoku_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo).expect("bundled Mihomo");
        let yaml = "proxies:\n- {name: sudoku, type: sudoku, server: 127.0.0.1, port: 443, key: 123e4567-e89b-12d3-a456-426614174000, aead-method: chacha20-poly1305, table-type: prefer_ascii, enable-pure-downlink: false, custom-tables: [xpxvvpvv], httpmask: {mode: ws, tls: true, host: cdn.example.com, path-root: api}, multiplex: on}";
        let original = crate::subscription::parse_clash_yaml(yaml)
            .unwrap()
            .nodes
            .remove(0);
        let edited = crate::subscription::draft_to_node(
            &crate::subscription::node_to_draft(&original),
            None,
        )
        .unwrap();
        for (index, node) in [original, edited].into_iter().enumerate() {
            let main = build_mihomo_config(&[node.clone()], &default_opts()).unwrap();
            let side = build_mihomo_sidecar_config(&[(node, 20890)]).unwrap();
            for (label, built) in [("main", main), ("side", side)] {
                let tmp = std::env::temp_dir().join(format!(
                    "satelite-sudoku-{index}-{label}-{}.yaml",
                    std::process::id()
                ));
                std::fs::write(&tmp, built.yaml).unwrap();
                let output = std::process::Command::new(&bin)
                    .args(["-t", "-f"])
                    .arg(&tmp)
                    .output()
                    .unwrap();
                let _ = std::fs::remove_file(&tmp);
                assert!(
                    output.status.success(),
                    "Mihomo rejected Sudoku {index}/{label}: {}{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                );
            }
        }
    }

    #[test]
    fn sidecar_raw_dialer_rewrites_original_name_after_rename() {
        let mut first = openvpn_node("original");
        first.name = "renamed".into();
        first.id = "first".into();
        let mut second = openvpn_node("second");
        second.id = "second".into();
        second
            .raw
            .as_mut()
            .unwrap()
            .push_str("dialer-proxy: original\n");
        let doc = parse(
            &build_mihomo_sidecar_config(&[(first.clone(), 20890), (second, 20891)]).unwrap(),
        );
        assert_eq!(
            doc["proxies"][1]["dialer-proxy"].as_str(),
            Some(outbound_tag(&first).as_str())
        );
    }

    #[test]
    fn sidecar_raw_dialer_rejects_missing_ambiguous_and_cyclic_dependencies() {
        let mut first = openvpn_node("first");
        first.id = "first".into();
        first
            .raw
            .as_mut()
            .unwrap()
            .push_str("dialer-proxy: missing\n");
        assert!(build_mihomo_sidecar_config(&[(first.clone(), 20890)]).is_err());
        first.raw = openvpn_node("first").raw;
        let mut second = openvpn_node("second");
        second.id = "second".into();
        second
            .raw
            .as_mut()
            .unwrap()
            .push_str("dialer-proxy: first\n");
        let mut duplicate = first.clone();
        duplicate.id = "duplicate".into();
        assert!(build_mihomo_sidecar_config(&[
            (first.clone(), 20890),
            (second.clone(), 20891),
            (duplicate, 20892)
        ])
        .is_err());
        first
            .raw
            .as_mut()
            .unwrap()
            .push_str("dialer-proxy: second\n");
        assert!(build_mihomo_sidecar_config(&[(first, 20890), (second, 20891)]).is_err());
    }

    fn raw_node(name: &str, protocol: Protocol, config: ProtocolConfig, raw: &str) -> ProxyNode {
        ProxyNode {
            id: String::new(),
            name: name.into(),
            protocol,
            server: "example.com".into(),
            port: 443,
            tls: None,
            transport: None,
            udp: None,
            config,
            source: None,
            raw: Some(raw.to_string()),
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        }
        .with_computed_id()
    }

    fn proxies_of(doc: &serde_yaml::Value) -> Vec<serde_yaml::Value> {
        doc["proxies"].as_sequence().expect("proxies").clone()
    }

    fn group_members(doc: &serde_yaml::Value) -> Vec<String> {
        doc["proxy-groups"][0]["proxies"]
            .as_sequence()
            .expect("main group members")
            .iter()
            .filter_map(|v| v.as_str().map(str::to_string))
            .collect()
    }

    #[test]
    fn raw_entries_emit_verbatim_with_tag_names() {
        // Provider params the model never modeled (smux / ip-version) must
        // survive generation when a raw body exists.
        let raw_body = "name: 原名
type: vmess
server: vm.example.com
port: 443
uuid: 42
cipher: auto
smux:
  enabled: true
ip-version: ipv4
";
        let nodes = vec![raw_node(
            "原名",
            Protocol::Vmess,
            ProtocolConfig::Vmess {
                uuid: "42".into(),
                alter_id: 0,
                security: "auto".into(),
            },
            raw_body,
        )];
        let built = build_mihomo_config(&nodes, &default_opts()).expect("build");
        let doc = parse(&built);
        let proxies = proxies_of(&doc);
        assert_eq!(proxies.len(), 2); // Imported node plus fork's explicit DIRECT outbound.
        let p = &proxies[0];
        // Name rewritten into the app tag space; everything else verbatim.
        assert_eq!(p["name"].as_str(), Some(built.outbound_tags[0].as_str()));
        assert!(p["name"].as_str() != Some("原名"));
        assert_eq!(p["type"].as_str(), Some("vmess"));
        assert_eq!(p["smux"]["enabled"].as_bool(), Some(true));
        assert_eq!(p["ip-version"].as_str(), Some("ipv4"));
        // Main group references the tag, not the original name.
        assert!(group_members(&doc).contains(&built.outbound_tags[0]));
    }

    #[test]
    fn unknown_raw_nodes_emit_in_mihomo_mode() {
        let raw_body = "name: SSR-A
type: ssr
server: s.example.com
port: 443
cipher: aes-256-cfb
password: x
protocol: auth_aes128_md5
";
        let nodes = vec![raw_node(
            "SSR-A",
            Protocol::Unknown,
            ProtocolConfig::Unknown,
            raw_body,
        )];
        let built = build_mihomo_config(&nodes, &default_opts()).expect("build");
        let doc = parse(&built);
        let proxies = proxies_of(&doc);
        assert_eq!(proxies.len(), 2); // Imported node plus fork's explicit DIRECT outbound.
        assert_eq!(proxies[0]["type"].as_str(), Some("ssr"));
        assert_eq!(proxies[0]["protocol"].as_str(), Some("auth_aes128_md5"));
        assert!(group_members(&doc).contains(&built.outbound_tags[0]));
    }

    #[test]
    fn dialer_proxy_references_are_rewritten_or_dropped() {
        // Front proxy dials through the entry node (by ORIGINAL name).
        let front = "name: 前置
type: ss
server: f.example.com
port: 8388
cipher: aes-256-gcm
password: x
dialer-proxy: 后置
";
        let back = "name: 后置
type: trojan
server: b.example.com
port: 443
password: t
";
        let nodes = vec![
            raw_node(
                "前置",
                Protocol::Shadowsocks,
                ProtocolConfig::Shadowsocks {
                    method: "aes-256-gcm".into(),
                    password: "x".into(),
                    plugin: None,
                    plugin_opts: None,
                    shadow_tls: None,
                },
                front,
            ),
            raw_node(
                "后置",
                Protocol::Trojan,
                ProtocolConfig::Trojan {
                    password: "t".into(),
                },
                back,
            ),
            raw_node(
                "孤儿",
                Protocol::Trojan,
                ProtocolConfig::Trojan {
                    password: "t".into(),
                },
                "name: 孤儿
type: trojan
server: o.example.com
port: 443
password: t
dialer-proxy: 不存在的节点
",
            ),
        ];
        let built = build_mihomo_config(&nodes, &default_opts()).expect("build");
        let doc = parse(&built);
        let proxies = proxies_of(&doc);
        // The orphan (unresolvable dialer-proxy) is dropped; the other two
        // survive, and the front's dialer-proxy points at the back's TAG.
        assert_eq!(
            proxies.len(),
            3,
            "orphan dropped; explicit DIRECT preserved"
        );
        assert_eq!(built.outbound_tags.len(), 2);
        let back_tag = built
            .outbound_tags
            .iter()
            .find(|t| {
                proxies.iter().any(|p| {
                    p["name"].as_str() == Some(t.as_str())
                        && p["type"].as_str() == Some("trojan")
                        && p["server"].as_str() == Some("b.example.com")
                })
            })
            .expect("back tag");
        let front_entry = proxies
            .iter()
            .find(|p| p["server"].as_str() == Some("f.example.com"))
            .expect("front entry");
        assert_eq!(
            front_entry["dialer-proxy"].as_str(),
            Some(back_tag.as_str())
        );
        assert!(!group_members(&doc).iter().any(|m| m == "孤儿"));
    }

    #[test]
    fn raw_dialer_survives_local_rename_and_rejects_cycles() {
        let mut nodes = crate::subscription::parse_clash_yaml("proxies:\n  - {name: front, type: trojan, server: a.example, port: 443, password: a, dialer-proxy: back}\n  - {name: back, type: trojan, server: b.example, port: 443, password: b}\n").unwrap().nodes;
        nodes[1].name = "本地改名".into();
        let doc = parse(&build_mihomo_config(&nodes, &default_opts()).unwrap());
        assert_eq!(
            doc["proxies"][0]["dialer-proxy"].as_str(),
            Some(outbound_tag(&nodes[1]).as_str())
        );
        nodes[1]
            .raw
            .as_mut()
            .unwrap()
            .push_str("\ndialer-proxy: front\n");
        assert!(build_mihomo_config(&nodes, &default_opts()).is_err());
    }

    #[test]
    fn manual_edit_supersedes_raw_subscription_parameters() {
        let original = crate::subscription::parse_clash_yaml("proxies:\n  - {name: original, type: trojan, server: old.example, port: 443, password: old}\n").unwrap().nodes.remove(0);
        let mut draft = crate::subscription::node_to_draft(&original);
        draft.name = Some("编辑后的节点".into());
        draft.server = "new.example".into();
        let edited = crate::subscription::draft_to_node(&draft, None).unwrap();
        assert!(edited.raw.is_none());
        let doc = parse(&build_mihomo_config(&[edited], &default_opts()).unwrap());
        assert_eq!(doc["proxies"][0]["server"].as_str(), Some("new.example"));
    }

    fn rules_of(doc: &serde_yaml::Value) -> Vec<String> {
        doc["rules"]
            .as_sequence()
            .expect("rules sequence")
            .iter()
            .filter_map(|v| v.as_str().map(str::to_string))
            .collect()
    }

    fn groups_of(doc: &serde_yaml::Value) -> Vec<serde_yaml::Value> {
        doc["proxy-groups"].as_sequence().expect("groups").clone()
    }

    fn node_tag_of(node: &ProxyNode) -> String {
        outbound_tag(node)
    }

    #[test]
    fn builds_minimal_config() {
        let nodes = vec![ss_node("n1")];
        let built = build_mihomo_config(&nodes, &default_opts()).expect("build");
        let doc = parse(&built);
        assert_eq!(doc["mixed-port"].as_u64(), Some(2080));
        assert_eq!(doc["mode"].as_str(), Some("rule"));
        assert_eq!(doc["profile"]["store-selected"].as_bool(), Some(true));
        assert_eq!(doc["external-controller"].as_str(), Some("127.0.0.1:19090"));
        // Delay tests answer with the warm request, as FlClash shows them.
        assert_eq!(doc["unified-delay"].as_bool(), Some(true));
        // Clash-native main selector keeps the selected node first and a
        // dedicated automatic url-test group as another member.
        let groups = groups_of(&doc);
        assert_eq!(groups[0]["name"].as_str(), Some("proxy"));
        assert_eq!(groups[0]["type"].as_str(), Some("select"));
        assert_eq!(
            groups[0]["proxies"][0].as_str(),
            Some(built.selected_tag.as_str())
        );
        assert_eq!(groups[1]["name"].as_str(), Some("auto"));
        assert_eq!(groups[1]["type"].as_str(), Some("url-test"));
        // Proxy shape.
        assert_eq!(doc["proxies"][0]["type"].as_str(), Some("ss"));
        assert_eq!(doc["proxies"][0]["cipher"].as_str(), Some("aes-256-gcm"));
        assert_eq!(doc["proxies"][0]["udp"].as_bool(), Some(true));
        let direct = doc["proxies"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|proxy| proxy["name"].as_str() == Some(DIRECT_PROXY))
            .expect("configured direct proxy");
        assert_eq!(direct["type"].as_str(), Some("direct"));
        assert_eq!(direct["ip-version"].as_str(), Some("ipv4-prefer"));
        // Final rule hits the main group.
        let rules = rules_of(&doc);
        assert_eq!(rules.last().unwrap(), "MATCH,proxy");
    }

    #[test]
    fn direct_proxy_honors_ip_strategy() {
        let node = ss_node("n1");

        let mut ipv4_only = default_opts();
        ipv4_only.direct_ip_strategy = crate::domain::DirectIpStrategy::Ipv4Only;
        let built = build_mihomo_config(&[node.clone()], &ipv4_only).expect("build IPv4-only");
        let doc = parse(&built);
        let direct = doc["proxies"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|proxy| proxy["name"].as_str() == Some(DIRECT_PROXY))
            .expect("configured direct proxy");
        assert_eq!(direct["ip-version"].as_str(), Some("ipv4"));

        let mut system = default_opts();
        system.direct_ip_strategy = crate::domain::DirectIpStrategy::System;
        let built = build_mihomo_config(&[node], &system).expect("build system-default");
        let doc = parse(&built);
        let direct = doc["proxies"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|proxy| proxy["name"].as_str() == Some(DIRECT_PROXY))
            .expect("configured direct proxy");
        assert!(direct["ip-version"].is_null());
    }

    #[test]
    fn vless_reality_flow_shape() {
        // Vision+REALITY is KEPT under mihomo (field-audited working; dead
        // REALITY servers surface as through-kernel probe timeouts) — the
        // node maps with its flow, reality-opts and fingerprint.
        let built = build_mihomo_config(
            &[vless_node("vision", Some("xtls-rprx-vision"))],
            &default_opts(),
        )
        .expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["type"].as_str(), Some("vless"));
        assert_eq!(proxy["uuid"].as_str(), Some("uuid-1"));
        assert_eq!(proxy["flow"].as_str(), Some("xtls-rprx-vision"));
        assert_eq!(proxy["tls"].as_bool(), Some(true));
        assert_eq!(proxy["servername"].as_str(), Some("sni.example.com"));
        assert_eq!(proxy["client-fingerprint"].as_str(), Some("chrome"));
        assert_eq!(proxy["reality-opts"]["public-key"].as_str(), Some("pbk"));
        assert_eq!(proxy["reality-opts"]["short-id"].as_str(), Some("abcd0123"));
    }

    #[test]
    fn vmess_ws_shape() {
        let mut node = vless_node("ws", None);
        node.protocol = Protocol::Vmess;
        node.config = ProtocolConfig::Vmess {
            uuid: "uuid-2".into(),
            alter_id: 0,
            security: "auto".into(),
        };
        node.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("sni.example.com".into()),
            insecure: Some(true),
            alpn: Some(vec!["h2".into(), "http/1.1".into()]),
            utls_fingerprint: None,
            reality_public_key: None,
            reality_short_id: None,
        });
        node.transport = Some(Transport::Ws {
            path: Some("/ws".into()),
            headers: Some(
                [("Host".to_string(), "cdn.example.com".to_string())]
                    .into_iter()
                    .collect(),
            ),
            max_early_data: Some(2048),
        });
        let built = build_mihomo_config(&[node], &default_opts()).expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["type"].as_str(), Some("vmess"));
        assert_eq!(proxy["alterId"].as_u64(), Some(0));
        assert_eq!(proxy["cipher"].as_str(), Some("auto"));
        assert_eq!(proxy["skip-cert-verify"].as_bool(), Some(true));
        assert_eq!(proxy["alpn"].as_sequence().map(|s| s.len()), Some(2));
        assert_eq!(proxy["network"].as_str(), Some("ws"));
        assert_eq!(proxy["ws-opts"]["path"].as_str(), Some("/ws"));
        assert_eq!(
            proxy["ws-opts"]["headers"]["Host"].as_str(),
            Some("cdn.example.com")
        );
        assert_eq!(proxy["ws-opts"]["max-early-data"].as_u64(), Some(2048));
    }

    #[test]
    fn skips_unsupported_protocols() {
        // mihomo (Clash Meta) serves Tuic; Naive has no mihomo outbound.
        let mut naive = vless_node("naive-node", None);
        naive.protocol = Protocol::Naive;
        naive.config = ProtocolConfig::Naive {
            username: "u".into(),
            password: "p".into(),
            quic: false,
        };
        // Only-unsupported → hard error.
        assert!(build_mihomo_config(&[naive.clone()], &default_opts()).is_err());
        // Mixed subscription → unsupported dropped, tuic + ss kept.
        let mut tuic = vless_node("tuic-node", None);
        tuic.protocol = Protocol::Tuic;
        tuic.config = ProtocolConfig::Tuic {
            uuid: "u".into(),
            password: "p".into(),
            congestion_control: None,
            udp_relay_mode: None,
            zero_rtt_handshake: false,
        };
        let ss = ss_node("ss-ok");
        let built =
            build_mihomo_config(&[naive, tuic, ss.clone()], &default_opts()).expect("build");
        assert_eq!(built.outbound_tags.len(), 2);
        assert_eq!(built.outbound_tags[1], node_tag_of(&ss));
    }

    #[test]
    fn vmess_non_ws_transport_is_kept() {
        // mihomo serves vmess over every transport (early Clash Meta was tcp/ws only).
        let mut node = vless_node("vmess-grpc", None);
        node.protocol = Protocol::Vmess;
        node.config = ProtocolConfig::Vmess {
            uuid: "uuid-2".into(),
            alter_id: 0,
            security: "auto".into(),
        };
        node.transport = Some(Transport::Grpc {
            service_name: Some("svc".into()),
        });
        let fallback = ss_node("fallback");
        let built = build_mihomo_config(&[node, fallback], &default_opts()).expect("build");
        assert_eq!(built.outbound_tags.len(), 2);
        let doc = parse(&built);
        let proxy = doc["proxies"]
            .as_sequence()
            .unwrap()
            .iter()
            .find(|p| p["network"].as_str() == Some("grpc"))
            .expect("vmess grpc proxy present");
        assert_eq!(proxy["type"].as_str(), Some("vmess"));
        assert_eq!(
            proxy["grpc-opts"]["grpc-service-name"].as_str(),
            Some("svc")
        );
    }

    #[test]
    fn ss_shadowtls_node_is_skipped() {
        let mut node = ss_node("ss-stls");
        node.config = ProtocolConfig::Shadowsocks {
            method: "aes-128-gcm".into(),
            password: "pw".into(),
            plugin: None,
            plugin_opts: None,
            shadow_tls: Some(crate::domain::ShadowTlsOpts {
                host: "stls.example.com".into(),
                password: "pw".into(),
                version: 3,
                fingerprint: None,
            }),
        };
        assert!(build_mihomo_config(&[node], &default_opts()).is_err());
    }

    #[test]
    fn ss_obfs_plugin_maps_to_plugin_opts() {
        let mut node = ss_node("ss-obfs");
        node.config = ProtocolConfig::Shadowsocks {
            method: "aes-128-gcm".into(),
            password: "pw".into(),
            plugin: Some("obfs-local".into()),
            plugin_opts: Some("obfs=http;obfs-host=bing.com".into()),
            shadow_tls: None,
        };
        let built = build_mihomo_config(&[node], &default_opts()).expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["plugin"].as_str(), Some("obfs"));
        assert_eq!(proxy["plugin-opts"]["mode"].as_str(), Some("http"));
        assert_eq!(proxy["plugin-opts"]["host"].as_str(), Some("bing.com"));
    }

    #[test]
    fn hysteria2_and_anytls_shapes() {
        let mut hy2 = ss_node("hy2");
        hy2.protocol = Protocol::Hysteria2;
        hy2.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("hy.example.com".into()),
            insecure: Some(true),
            alpn: None,
            utls_fingerprint: None,
            reality_public_key: None,
            reality_short_id: None,
        });
        hy2.config = ProtocolConfig::Hysteria2 {
            password: "pw".into(),
            up_mbps: None,
            down_mbps: None,
            obfs: Some("salamander".into()),
            obfs_password: Some("obfspw".into()),
        };
        let mut anytls = ss_node("at");
        anytls.protocol = Protocol::AnyTls;
        anytls.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("at.example.com".into()),
            ..Default::default()
        });
        anytls.config = ProtocolConfig::AnyTls {
            password: "pw".into(),
        };
        let built = build_mihomo_config(&[hy2, anytls], &default_opts()).expect("build");
        let doc = parse(&built);
        let hy2 = &doc["proxies"][0];
        assert_eq!(hy2["type"].as_str(), Some("hysteria2"));
        assert_eq!(hy2["obfs"].as_str(), Some("salamander"));
        assert_eq!(hy2["obfs-password"].as_str(), Some("obfspw"));
        assert_eq!(hy2["sni"].as_str(), Some("hy.example.com"));
        assert_eq!(hy2["skip-cert-verify"].as_bool(), Some(true));
        let at = &doc["proxies"][1];
        assert_eq!(at["type"].as_str(), Some("anytls"));
        assert_eq!(at["sni"].as_str(), Some("at.example.com"));
    }

    #[test]
    fn snell_shape() {
        let mut node = ss_node("snell");
        node.protocol = Protocol::Snell;
        node.config = ProtocolConfig::Snell {
            psk: "pskpw".into(),
            version: 4,
            userkey: None,
            reuse: None,
            obfs_mode: Some("http".into()),
            obfs_host: Some("bing.com".into()),
            mode: None,
        };
        let built = build_mihomo_config(&[node], &default_opts()).expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["type"].as_str(), Some("snell"));
        assert_eq!(proxy["psk"].as_str(), Some("pskpw"));
        assert_eq!(proxy["version"].as_str(), Some("4"));
        assert_eq!(proxy["obfs-opts"]["mode"].as_str(), Some("http"));
    }

    /// Valid ECDSA P-256 key pair (DER, base64) so masque configs pass the
    /// kernel's key parsing — same fixture discipline as the x25519 REALITY
    /// key in xray.rs live tests.
    const MASQUE_PRIV_KEY: &str =
        "MHcCAQEEIDQTAfjtpvaKGV4eEhzMokz30lij548LnBZ4Z/i/CvPsoAoGCCqGSM49AwEHoUQDQgAEvn2VS66KQJHqDTjgurXhGVxo1yi+lhMWddXb0d7MQuLIwkULjD7hCYsnzQ/j9198Svt9jehyxRrcFFpHUYOgGg==";
    const MASQUE_PUB_KEY: &str =
        "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEvn2VS66KQJHqDTjgurXhGVxo1yi+lhMWddXb0d7MQuLIwkULjD7hCYsnzQ/j9198Svt9jehyxRrcFFpHUYOgGg==";

    fn masque_node(name: &str) -> ProxyNode {
        let mut node = ss_node(name);
        node.protocol = Protocol::Masque;
        node.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("mq.example.com".into()),
            insecure: Some(true),
            ..Default::default()
        });
        node.config = ProtocolConfig::Masque {
            private_key: MASQUE_PRIV_KEY.into(),
            public_key: MASQUE_PUB_KEY.into(),
            ip: Some("172.16.0.2/32".into()),
            ipv6: None,
            mtu: Some(1280),
            network: Some("quic".into()),
            congestion_controller: None,
        };
        node
    }

    #[test]
    fn masque_shape() {
        let node = masque_node("mq");
        let built = build_mihomo_config(&[node], &default_opts()).expect("build");
        let doc = parse(&built);
        let proxy = &doc["proxies"][0];
        assert_eq!(proxy["type"].as_str(), Some("masque"));
        assert_eq!(proxy["private-key"].as_str(), Some(MASQUE_PRIV_KEY));
        assert_eq!(proxy["public-key"].as_str(), Some(MASQUE_PUB_KEY));
        assert_eq!(proxy["ip"].as_str(), Some("172.16.0.2/32"));
        assert_eq!(proxy["mtu"].as_i64(), Some(1280));
        assert_eq!(proxy["udp"].as_bool(), Some(true));
        // TLS is inherent — sni / skip-cert-verify present, no `tls` flag.
        assert_eq!(proxy["sni"].as_str(), Some("mq.example.com"));
        assert_eq!(proxy["skip-cert-verify"].as_bool(), Some(true));
        assert!(proxy["tls"].is_null());
    }

    #[test]
    fn masque_sidecar_config_shape() {
        let node = masque_node("mq");
        let tag = node_tag_of(&node);
        let built = build_mihomo_sidecar_config(&[(node, 20890u16)]).expect("sidecar build");
        let doc = parse(&built);
        // Lean skeleton: no api / tun / dns keys at all.
        for absent in ["external-controller", "tun", "dns", "mixed-port"] {
            assert!(doc[absent].is_null(), "sidecar must not carry {absent}");
        }
        assert_eq!(doc["mode"].as_str(), Some("rule"));
        assert_eq!(doc["proxies"][0]["name"].as_str(), Some(tag.as_str()));
        let listener = &doc["listeners"][0];
        assert_eq!(listener["listen"].as_str(), Some("127.0.0.1"));
        assert_eq!(listener["port"].as_i64(), Some(20890));
        assert_eq!(listener["udp"].as_bool(), Some(true));
        // The 1:1 dispatch: this port's traffic egresses via this node.
        assert_eq!(listener["proxy"].as_str(), Some(tag.as_str()));
        assert_eq!(
            doc["rules"].as_sequence().map(|r| r.len()),
            Some(1),
            "only the MATCH,DIRECT safety net"
        );
    }

    /// `cargo test --lib config::mihomo::tests::live_mihomo_sidecar_config_validates -- --ignored`
    #[test]
    #[ignore]
    fn live_mihomo_sidecar_config_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo)
            .expect("bundled mihomo binary — run the fetch-bundled-mihomo script");
        let node = masque_node("live");
        let built = build_mihomo_sidecar_config(&[(node, 20890u16)]).expect("sidecar build");
        let tmp = std::env::temp_dir().join(format!(
            "satelite-mihomo-sidecar-live-{}-{}.yaml",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(&tmp, &built.yaml).unwrap();
        // -t validates without creating the tun adapter; no -d home needed —
        // the sidecar config references no geodata.
        let output = std::process::Command::new(&bin)
            .args(["-t", "-f"])
            .arg(&tmp)
            .output()
            .expect("spawn mihomo");
        let _ = std::fs::remove_file(&tmp);
        assert!(
            output.status.success(),
            "mihomo -t rejected the sidecar config:\n{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
        );
    }

    #[test]
    fn kernel_autoselect_uses_dedicated_urltest_member() {
        let a = plain_node("a");
        let b = plain_node("b");
        let mut opts = default_opts();
        opts.auto_select = AutoSelectMode::Kernel;
        let built = build_mihomo_config(&[a, b], &opts).expect("build");
        let doc = parse(&built);
        let groups = groups_of(&doc);
        // Main stays a switchable selector and defaults to the dedicated
        // automatic group.
        assert_eq!(groups[0]["name"].as_str(), Some("proxy"));
        assert_eq!(groups[0]["type"].as_str(), Some("select"));
        assert_eq!(groups[0]["proxies"][0].as_str(), Some("auto"));
        assert_eq!(groups[1]["name"].as_str(), Some("auto"));
        assert_eq!(groups[1]["type"].as_str(), Some("url-test"));
        assert_eq!(groups[1]["proxies"].as_sequence().map(|p| p.len()), Some(2));
        assert!(groups[1]["url"].as_str().is_some_and(|u| !u.is_empty()));
        // Final still points at the main group.
        let rules = rules_of(&doc);
        assert_eq!(rules.last().unwrap(), "MATCH,proxy");
    }

    #[test]
    fn local_singbox_rules_are_disabled_in_mihomo() {
        let node = plain_node("n1");
        let set = RuleSet::new_user(
            "sing-box local rules",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "must-not-compile.example".into(),
                RuleTarget::Block,
                10,
            )],
        );
        let mut opts = default_opts();
        opts.rules = set.rules.clone();
        opts.rule_sets = vec![set];
        let built = build_mihomo_config(&[node], &opts).expect("build");
        assert!(!built.yaml.contains("must-not-compile.example"));
        assert_eq!(groups_of(&parse(&built)).len(), 2);
    }

    #[test]
    fn remote_explicit_pool_preserves_members_and_falls_back_when_stale() {
        let nodes: Vec<ProxyNode> = (0..3)
            .map(|i| {
                let mut node = plain_node(&format!("n{i}"));
                node.port = 443 + i;
                node.with_computed_id()
            })
            .collect();
        let tags: Vec<String> = nodes.iter().map(outbound_tag).collect();
        assert_eq!(
            tags.iter().collect::<std::collections::HashSet<_>>().len(),
            3
        );
        let spec = crate::domain::builtin_remote_spec("system-geosite-cn").unwrap();
        let mut set = crate::domain::build_builtin_remote_set(spec);
        set.strategy = RuleSetStrategy::Node;
        set.node_ids = vec![nodes[0].id.clone(), nodes[1].id.clone()];
        let pool_tag = set.smart_set_outbound_tag();
        set.name = pool_tag.clone();
        let (groups, categories) =
            build_remote_policy_groups(&[set.clone()], &Default::default(), &nodes, &tags);
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0]["name"].as_str(), Some(pool_tag.as_str()));
        let members = groups[0]["proxies"].as_sequence().unwrap();
        assert_eq!(members.len(), 2);
        assert!(!members.iter().any(|m| m.as_str() == Some(tags[2].as_str())));
        assert_eq!(groups[1]["proxies"][0].as_str(), Some(pool_tag.as_str()));
        assert_ne!(categories[&set.id], pool_tag);
        set.node_ids = vec!["gone-1".into(), "gone-2".into()];
        let (groups, _) = build_remote_policy_groups(&[set], &Default::default(), &nodes, &tags);
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0]["proxies"][0].as_str(), Some(MAIN_GROUP));
    }

    #[test]
    fn builtin_remote_sets_map_to_geodata() {
        let node = plain_node("n1");
        let mut sets = Vec::new();
        for id in [
            "system-geosite-cn",
            "system-geoip-cn",
            "system-geolocation-not-cn",
        ] {
            let spec = crate::domain::builtin_remote_spec(id).expect("builtin spec");
            let mut set = crate::domain::build_builtin_remote_set(spec);
            set.strategy = if id == "system-geosite-cn" {
                RuleSetStrategy::Direct
            } else {
                RuleSetStrategy::Proxy
            };
            sets.push(set);
        }
        let mut opts = default_opts();
        opts.rule_sets = sets;
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        let rules = rules_of(&doc);
        assert!(rules.iter().any(|rule| rule.starts_with("GEOSITE,cn,")));
        assert!(rules.iter().any(|rule| rule.starts_with("GEOIP,cn,")));
        assert!(rules
            .iter()
            .any(|rule| rule.starts_with("GEOSITE,geolocation-!cn,")));
        let groups = groups_of(&doc);
        assert_eq!(groups.len(), 5, "main + auto + three category selectors");
        for group in groups.iter().skip(2) {
            assert_eq!(group["type"].as_str(), Some("select"));
            assert!(group["proxies"].as_sequence().is_some_and(|members| members
                .iter()
                .any(|member| member.as_str() == Some(DIRECT_PROXY))));
        }
    }

    #[test]
    fn source_remote_set_becomes_inline_classical_provider() {
        let cache = std::env::temp_dir().join(format!(
            "satelite-mihomo-provider-{}-{}.json",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(
            &cache,
            br#"{"rules":[{"domain":["exact.example"],"domain_suffix":[".suffix.example"],"domain_keyword":["needle"],"ip_cidr":["10.0.0.0/8","2001:db8::/32"],"process_name":["client.exe"]}]}"#,
        )
        .unwrap();
        let mut set = RuleSet::new_remote(
            "remote",
            "https://example.com/rules.json",
            RuleTarget::Block,
        );
        // A store id is data, not trusted rule syntax. The generator must use
        // its own safe provider tag rather than interpolating this value.
        set.id = "bad,id\nMATCH,DIRECT".into();
        set.strategy = RuleSetStrategy::Block;
        let remote = set.remote.as_mut().unwrap();
        remote.local_path = Some(cache.to_string_lossy().to_string());
        remote.format = "source".into();

        let mut opts = default_opts();
        opts.rule_sets = vec![set];
        let built = build_mihomo_config(&[plain_node("n1")], &opts).expect("build");
        let _ = std::fs::remove_file(&cache);
        let doc = parse(&built);
        let provider = &doc["rule-providers"]["satelite-remote-0"];
        assert_eq!(provider["type"].as_str(), Some("inline"));
        assert_eq!(provider["behavior"].as_str(), Some("classical"));
        let payload: Vec<&str> = provider["payload"]
            .as_sequence()
            .unwrap()
            .iter()
            .filter_map(serde_yaml::Value::as_str)
            .collect();
        assert_eq!(payload.len(), 1);
        let logical = payload[0];
        assert!(logical.starts_with("AND,("));
        assert!(logical.contains("OR,((DOMAIN,exact.example)"));
        assert!(logical.contains("DOMAIN-SUFFIX,suffix.example"));
        assert!(logical.contains("DOMAIN-KEYWORD,needle"));
        assert!(logical.contains("IP-CIDR,10.0.0.0/8,no-resolve"));
        assert!(logical.contains("IP-CIDR6,2001:db8::/32,no-resolve"));
        assert!(logical.contains("(PROCESS-NAME,client.exe)"));
        let rules = rules_of(&doc);
        assert!(rules.contains(&"RULE-SET,satelite-remote-0,remote".to_string()));
        let policy = groups_of(&doc)
            .into_iter()
            .find(|group| group["name"].as_str() == Some("remote"))
            .expect("remote policy group");
        assert_eq!(policy["type"].as_str(), Some("select"));
        assert_eq!(policy["proxies"][0].as_str(), Some("REJECT"));
        assert!(!built.yaml.contains("bad,id"));
    }

    #[test]
    fn unsupported_remote_logical_rules_are_not_broadened() {
        let rules = vec![serde_json::json!({
            "type": "logical",
            "mode": "and",
            "rules": [{"domain": ["example.com"]}, {"port": [443]}]
        })];
        let (payload, unsupported) = classical_payload_from_source_rules(&rules);
        assert!(payload.is_empty());
        assert_eq!(unsupported, 1);
    }

    #[test]
    fn bypass_lan_and_block_quic_rules() {
        let node = plain_node("n1");
        let mut opts = default_opts();
        opts.bypass_lan = true;
        opts.block_quic = true;
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let rules = rules_of(&parse(&built));
        assert!(rules.contains(&format!("DOMAIN,localhost,{DIRECT_PROXY}")));
        assert!(rules.contains(&format!("IP-CIDR,192.168.0.0/16,{DIRECT_PROXY},no-resolve")));
        assert!(
            rules.contains(&format!("IP-CIDR6,fe80::/10,{DIRECT_PROXY},no-resolve")),
            "v6 private bypass missing: {rules:?}"
        );
        // fake-ip range must NOT be bypassed (mihomo terminates it internally).
        assert!(!rules.iter().any(|r| r.contains("198.18.0.0/15")));
        assert!(rules.contains(&"AND,((NETWORK,udp),(DST-PORT,443)),REJECT".to_string()));
    }

    #[test]
    fn outbound_modes_decide_final() {
        let node = plain_node("n1");
        let mut set = RuleSet::new_user(
            "s",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "a.com".into(),
                RuleTarget::Proxy,
                10,
            )],
        );
        set.strategy = RuleSetStrategy::Smart;

        let mut opts = default_opts();
        opts.rule_sets = vec![set.clone()];
        opts.outbound_mode = OutboundMode::Global;
        let built = build_mihomo_config(&[node.clone()], &opts).expect("build");
        let doc = parse(&built);
        assert_eq!(doc["mode"].as_str(), Some("global"));
        assert_eq!(groups_of(&doc).len(), 1);
        assert_eq!(groups_of(&doc)[0]["name"].as_str(), Some("GLOBAL"));
        assert!(rules_of(&doc).is_empty(), "Global ignores user rules");
        assert_eq!(
            doc["dns"]["nameserver"][0].as_str(),
            Some("https://1.1.1.1/dns-query#GLOBAL")
        );

        let mut opts = default_opts();
        opts.rule_sets = vec![set];
        opts.outbound_mode = OutboundMode::Direct;
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        assert_eq!(doc["mode"].as_str(), Some("direct"));
        assert!(groups_of(&doc).is_empty());
        assert!(rules_of(&doc).is_empty());

        let mut opts = default_opts();
        opts.route_final = "block".into();
        let built = build_mihomo_config(&[ss_node("x")], &opts).expect("build");
        assert_eq!(rules_of(&parse(&built)).last().unwrap(), "MATCH,REJECT");
    }

    #[test]
    fn clash_subscription_policy_groups_and_rules_are_preserved() {
        let node = plain_node("node-a");
        let mut opts = default_opts();
        opts.mihomo_configs = vec![r#"
proxy-groups:
  - name: 🚀 节点选择
    type: select
    proxies: [🚀 手动选择, 📈 自动选择, node-a, DIRECT]
  - name: 🚀 手动选择
    type: select
    proxies: [node-a]
  - name: 📈 自动选择
    type: url-test
    url: https://www.gstatic.com/generate_204
    interval: 60
    tolerance: 50
    proxies: [node-a]
  - name: 🔍 搜索引擎
    type: select
    proxies: [🚀 节点选择, DIRECT]
rule-providers:
  Search:
    type: http
    behavior: classical
    url: https://example.com/search.yaml
    path: ./providers/search.yaml
rules:
  - RULE-SET,Search,🔍 搜索引擎
  - MATCH,🚀 节点选择
"#
        .into()];
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        let groups = groups_of(&doc);
        let names: Vec<&str> = groups
            .iter()
            .filter_map(|group| group["name"].as_str())
            .collect();
        assert_eq!(names, vec!["proxy", "🚀 手动选择", "auto", "🔍 搜索引擎"]);
        assert!(!names.contains(&"GLOBAL"));
        assert_eq!(
            doc["rule-providers"]["Search"]["type"].as_str(),
            Some("http")
        );
        let rules = rules_of(&doc);
        assert!(rules.contains(&"RULE-SET,Search,🔍 搜索引擎".to_string()));
        assert_eq!(rules.last().map(String::as_str), Some("MATCH,proxy"));
    }

    #[test]
    fn tun_block_forces_fakeip() {
        let node = plain_node("n1");
        let mut opts = default_opts();
        opts.tun_enabled = true;
        opts.dns.fake_ip.enabled = false; // tun must force it anyway
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        assert_eq!(doc["tun"]["enable"].as_bool(), Some(true));
        assert_eq!(doc["tun"]["stack"].as_str(), Some("mixed"));
        assert_eq!(doc["tun"]["auto-route"].as_bool(), Some(true));
        assert_eq!(doc["tun"]["auto-detect-interface"].as_bool(), Some(true));
        assert_eq!(doc["tun"]["strict-route"].as_bool(), Some(true));
        assert_eq!(
            doc["tun"]["route-exclude-address"][0].as_str(),
            Some("127.0.0.0/8")
        );
        assert_eq!(
            doc["tun"]["route-exclude-address"][1].as_str(),
            Some("::1/128")
        );
        assert_eq!(doc["tun"]["dns-hijack"][0].as_str(), Some("any:53"));
        assert_eq!(doc["tun"]["dns-hijack"][1].as_str(), Some("tcp://any:53"));
        assert_eq!(doc["ipv6"].as_bool(), Some(false));
        assert_eq!(doc["dns"]["enhanced-mode"].as_str(), Some("fake-ip"));
        assert!(doc["dns"]["fake-ip-range"].as_str().is_some());
    }

    #[test]
    fn dns_final_never_emits_cross_pool_fallback() {
        for final_pool in ["local", "domestic", "remote"] {
            for mode in [
                OutboundMode::Rule,
                OutboundMode::Global,
                OutboundMode::Direct,
            ] {
                let mut opts = default_opts();
                opts.dns.dns_final = final_pool.into();
                opts.outbound_mode = mode;
                let built = build_mihomo_config(&[plain_node("n")], &opts).unwrap();
                let doc = parse(&built);
                assert!(doc["dns"]["fallback"].is_null());
                let first = doc["dns"]["nameserver"][0].as_str().unwrap();
                match final_pool {
                    "local" => assert_eq!(first, "system"),
                    "domestic" => assert_eq!(first, DOMESTIC_DNS_POOL[0]),
                    _ => assert!(first.starts_with("https://1.1.1.1/dns-query")),
                }
                assert_eq!(
                    doc["dns"]["proxy-server-nameserver"][1].as_str(),
                    Some(DOMESTIC_DNS_POOL[1])
                );
            }
        }
    }

    #[test]
    fn dns_split_policy_and_hosts() {
        let node = plain_node("n1");
        let mut opts = default_opts();
        opts.dns.dns_final = "remote".into();
        opts.dns.hosts.enabled = true;
        opts.dns.hosts.entries.push(crate::domain::HostsEntry {
            id: "h1".into(),
            enabled: true,
            domain: "example.test".into(),
            addr: "1.2.3.4".into(),
        });
        let mut set = RuleSet::new_user(
            "cnset",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "cn-site.com".into(),
                RuleTarget::Direct,
                10,
            )],
        );
        set.strategy = RuleSetStrategy::Smart;
        set.dns_strategy = RuleSetDnsStrategy::Domestic;
        opts.rule_sets = vec![set];

        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        let dns = &doc["dns"];
        // Built-in pools: remote DoH (each entry egressing through the main
        // proxy group via the `#proxy` fragment) and domestic plain-UDP.
        let nameserver = dns["nameserver"].as_sequence().unwrap();
        assert_eq!(nameserver.len(), 2);
        assert_eq!(
            nameserver[0].as_str(),
            Some("https://1.1.1.1/dns-query#proxy")
        );
        assert_eq!(
            nameserver[1].as_str(),
            Some("https://8.8.8.8/dns-query#proxy")
        );
        assert!(dns["fallback"].is_null());
        assert_eq!(
            dns["default-nameserver"][1].as_str(),
            Some(DOMESTIC_DNS_POOL[1])
        );
        assert_eq!(dns["default-nameserver"][0].as_str(), Some("223.5.5.5"));
        // Node hostnames must resolve via the dedicated plain-UDP pool —
        // not the DoH default (chicken-and-egg with unreachable proxies).
        assert_eq!(
            dns["proxy-server-nameserver"][0].as_str(),
            Some("223.5.5.5")
        );
        assert!(
            dns["nameserver-policy"]["+.cn-site.com"]
                .as_sequence()
                .is_none(),
            "local sing-box rule sets must not leak into mihomo DNS policy"
        );
        assert_eq!(dns["hosts"]["example.test"].as_str(), Some("1.2.3.4"));

        // Direct outbound mode egresses everything direct — remote DoH
        // drops the proxy-egress tag there.
        let mut opts = opts;
        opts.outbound_mode = OutboundMode::Direct;
        let built = build_mihomo_config(&[plain_node("n2")], &opts).expect("build");
        let direct = parse(&built);
        let nameserver = direct["dns"]["nameserver"].as_sequence().unwrap();
        assert_eq!(nameserver[0].as_str(), Some("https://1.1.1.1/dns-query"));
        assert_eq!(nameserver[1].as_str(), Some("https://8.8.8.8/dns-query"));
    }

    /// A user-configured remote pool replaces the built-in addresses and
    /// keeps the per-entry proxy-egress fragment (whole pool races).
    #[test]
    fn custom_remote_dns_pool_overrides_builtin() {
        let node = vless_node("n1", None);
        let mut opts = default_opts();
        opts.dns.remote_dns = vec![
            "https://9.9.9.9/dns-query".into(),
            "https://94.140.14.14/dns-query".into(),
        ];
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let dns = &parse(&built)["dns"];
        let nameserver = dns["nameserver"].as_sequence().unwrap();
        assert_eq!(nameserver.len(), 2);
        assert_eq!(
            nameserver[0].as_str(),
            Some("https://9.9.9.9/dns-query#proxy")
        );
        assert_eq!(
            nameserver[1].as_str(),
            Some("https://94.140.14.14/dns-query#proxy")
        );
    }

    /// mihomo supports the `system` resolver natively —
    /// local classification and dns_final=local emit it directly.
    #[test]
    fn dns_local_classification_uses_system_resolver() {
        let node = vless_node("n1", None);
        let mut opts = default_opts();
        opts.dns.rules_enabled = true;
        opts.dns.rules.push(crate::domain::DnsRule {
            id: "dl1".into(),
            enabled: true,
            matcher: crate::domain::DomainMatcher::DomainSuffix,
            payload: "corp.internal".into(),
            action: crate::domain::DnsAction::Local,
        });
        opts.dns.dns_final = "local".into();

        let built = build_mihomo_config(&[node], &opts).expect("build");
        let dns = &parse(&built)["dns"];
        assert_eq!(dns["nameserver"][0].as_str(), Some("system"));
        assert_eq!(
            dns["nameserver-policy"]["+.corp.internal"][0].as_str(),
            Some("system")
        );
    }

    #[test]
    fn extra_inbounds_become_listeners() {
        let node = plain_node("n1");
        let mut opts = default_opts();
        opts.extra_inbounds = vec![crate::domain::ExtraInbound {
            id: "x1".into(),
            kind: "mixed".into(),
            port: 2081,
            allow_lan: false,
        }];
        let built = build_mihomo_config(&[node], &opts).expect("build");
        let doc = parse(&built);
        let listeners = doc["listeners"].as_sequence().expect("listeners");
        assert_eq!(listeners[0]["type"].as_str(), Some("mixed"));
        assert_eq!(listeners[0]["port"].as_u64(), Some(2081));
        assert_eq!(listeners[0]["listen"].as_str(), Some("127.0.0.1"));
    }

    /// `cargo test --lib config::mihomo::tests::live_config_validates -- --ignored`
    /// Validates a generated config with the real mihomo binary (`-t`). The
    /// config deliberately avoids GEOIP/GEOSITE rules so the empty temp home
    /// dir needs no geodata.
    #[test]
    #[ignore = "needs the bundled dev mihomo binary"]
    fn live_config_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo)
            .expect("bundled mihomo binary — run the fetch-bundled-mihomo script");
        let mut node = plain_node("live");
        node.server = "127.0.0.1".into();
        node.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("sni.example.com".into()),
            insecure: Some(true),
            alpn: Some(vec!["h2".into(), "http/1.1".into()]),
            utls_fingerprint: Some("chrome".into()),
            // Valid-format x25519 key (43 chars base64url = 32 bytes) so the
            // REALITY parser accepts it.
            reality_public_key: Some("a".repeat(43)),
            reality_short_id: Some("abcd0123".into()),
        });
        let mut ws = ss_node("live-ws");
        ws.protocol = Protocol::Vmess;
        ws.config = ProtocolConfig::Vmess {
            uuid: "b831381d-6324-4d53-ad4f-8cda48b30811".into(),
            alter_id: 0,
            security: "auto".into(),
        };
        ws.tls = Some(TlsConfig {
            enabled: true,
            server_name: Some("cdn.example.com".into()),
            insecure: Some(true),
            alpn: None,
            utls_fingerprint: Some("chrome".into()),
            reality_public_key: None,
            reality_short_id: None,
        });
        ws.transport = Some(Transport::Ws {
            path: Some("/ws".into()),
            headers: Some(
                [("Host".to_string(), "cdn.example.com".to_string())]
                    .into_iter()
                    .collect(),
            ),
            max_early_data: Some(2048),
        });

        let mut opts = default_opts();
        opts.bypass_lan = true;
        opts.block_quic = true;
        opts.api_secret = "test-secret".into();
        opts.extra_inbounds = vec![crate::domain::ExtraInbound {
            id: "x1".into(),
            kind: "mixed".into(),
            port: 2081,
            allow_lan: false,
        }];
        let mut set = RuleSet::new_user(
            "live",
            vec![
                Rule::new(
                    RuleType::DomainSuffix,
                    "direct.example".into(),
                    RuleTarget::Direct,
                    10,
                ),
                Rule::new(
                    RuleType::DomainKeyword,
                    "blocked".into(),
                    RuleTarget::Block,
                    20,
                ),
                Rule::new(RuleType::IpCidr, "10.0.0.0/8".into(), RuleTarget::Proxy, 30),
                Rule::new(
                    RuleType::Process,
                    "chrome.exe".into(),
                    RuleTarget::Proxy,
                    40,
                ),
            ],
        );
        set.strategy = RuleSetStrategy::Smart;
        // Reproduce the field-reported failure shape: a builtin remote set
        // with Local DNS strategy puts a `geosite:cn` key into
        // nameserver-policy — the emitted value must be a resolver mihomo
        // actually accepts (it has no `system` scheme).
        let mut geo_set = crate::domain::build_builtin_remote_set(
            crate::domain::builtin_remote_spec("system-geosite-cn").expect("spec"),
        );
        geo_set.dns_strategy = RuleSetDnsStrategy::Local;
        opts.dns.rules_enabled = true;
        opts.dns.rules.push(crate::domain::DnsRule {
            id: "dl-live".into(),
            enabled: true,
            matcher: crate::domain::DomainMatcher::DomainSuffix,
            payload: "corp.internal".into(),
            action: crate::domain::DnsAction::Local,
        });
        opts.rule_sets = vec![set, geo_set];

        let built = build_mihomo_config(&[node, ws], &opts).expect("build");

        let tmp = std::env::temp_dir().join(format!(
            "satelite-mihomo-live-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let config_dir = tmp.join("config");
        std::fs::create_dir_all(&config_dir).unwrap();
        let config = config_dir.join("active.yaml");
        std::fs::write(&config, &built.yaml).unwrap();

        // The geo_set's GEOSITE rule needs the geodata pair in the mihomo
        // home; stage the bundled dev copy (mihomo's own auto-download dials
        // through the not-yet-started test proxies and would fail).
        let home = tmp.join("mihomo");
        let _ = std::fs::create_dir_all(&home);
        if let Some(parent) = bin.parent() {
            for file in ["Country.mmdb", "GeoSite.dat"] {
                let src = parent.join("mihomo-geodata").join(file);
                if src.is_file() {
                    let _ = std::fs::copy(&src, home.join(file));
                }
            }
        }

        crate::core::manager::CoreManager::check_config(CoreKind::Mihomo, &bin, &config)
            .expect("mihomo -t accepts the generated config");
        let _ = std::fs::remove_dir_all(tmp);
    }

    /// Subscription pools against the real core: a whole-set pool and a
    /// per-rule pool inside a Mixed set, both as `smart-*` select groups.
    /// `cargo test --lib config::mihomo::tests::live_subscription_pool_config_validates -- --ignored`
    #[test]
    #[ignore = "needs the bundled dev mihomo binary"]
    fn live_subscription_pool_config_validates() {
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo)
            .expect("bundled mihomo binary — run the fetch-bundled-mihomo script");
        // Loopback servers, one port per node so the computed ids stay apart.
        let pool_node = |name: &str, port: u16| {
            let mut node = plain_node(name);
            node.server = "127.0.0.1".into();
            node.port = port;
            node.with_computed_id()
        };
        let a = pool_node("A-1", 443);
        let b = pool_node("A-2", 8443);
        let c = pool_node("B-1", 9443);
        let sub_map =
            |entries: &[(&ProxyNode, &str)]| -> std::collections::HashMap<String, String> {
                entries
                    .iter()
                    .map(|(node, sub)| (node.id.clone(), (*sub).to_string()))
                    .collect()
            };
        let pool_group = |doc: &serde_yaml::Value, name: &str| -> serde_yaml::Value {
            doc["proxy-groups"]
                .as_sequence()
                .expect("groups")
                .iter()
                .find(|g| g["name"].as_str() == Some(name))
                .unwrap_or_else(|| panic!("pool group {name}"))
                .clone()
        };
        // A remote set with compound subscription + whitelist narrowing.
        let mut remote = RuleSet::new_remote(
            "stream",
            "https://example.com/stream.mrs",
            RuleTarget::Subscription,
        );
        remote.subscription_id = Some("sub-a".into());
        remote.smart_include = vec!["A-".into()];
        let remote_group = remote.smart_set_outbound_tag();
        // A builtin remote set (geodata matcher) rides the same path.
        let mut builtin =
            crate::domain::build_builtin_remote_set(&crate::domain::BUILTIN_REMOTE_RULE_SETS[0]);
        builtin.strategy = RuleSetStrategy::Subscription;
        builtin.subscription_id = Some("sub-b".into());
        let builtin_group = builtin.smart_set_outbound_tag();
        let mut opts = default_opts();
        opts.rule_sets = vec![remote, builtin];
        opts.node_subscriptions = sub_map(&[(&a, "sub-a"), (&b, "sub-a"), (&c, "sub-b")]);
        let built = build_mihomo_config(&[a, b, c], &opts).expect("build");
        let doc = parse(&built);
        // Both pool groups exist (pool_group panics on a missing one).
        assert_eq!(
            pool_group(&doc, &remote_group)["type"].as_str(),
            Some("select")
        );
        assert!(rules_of(&doc).contains(&format!("GEOSITE,geolocation-!cn,{builtin_group}")));
        assert_eq!(
            pool_group(&doc, &builtin_group)["type"].as_str(),
            Some("select")
        );

        let tmp = std::env::temp_dir().join(format!(
            "satelite-mihomo-subpool-live-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let config_dir = tmp.join("config");
        std::fs::create_dir_all(&config_dir).unwrap();
        let config = config_dir.join("active.yaml");
        std::fs::write(&config, &built.yaml).unwrap();
        // Stage the bundled geodata pair like the app does, so the check
        // never depends on mihomo's own auto-download.
        let home = tmp.join("mihomo");
        let _ = std::fs::create_dir_all(&home);
        if let Some(parent) = bin.parent() {
            for file in ["Country.mmdb", "GeoSite.dat"] {
                let src = parent.join("mihomo-geodata").join(file);
                if src.is_file() {
                    let _ = std::fs::copy(&src, home.join(file));
                }
            }
        }

        crate::core::manager::CoreManager::check_config(CoreKind::Mihomo, &bin, &config)
            .expect("mihomo -t accepts the subscription pools");
        let _ = std::fs::remove_dir_all(tmp);
    }

    // A private-domain airport's nodes resolve only through the resolvers its
    // document declares; mihomo has the native slot for them (`dns.proxy-
    // server-nameserver-policy`). The app's own proxy-server list keeps
    // serving every other hostname.
    #[test]
    fn subscription_server_resolvers_land_in_proxy_server_nameserver_policy() {
        use crate::domain::ServerDns;
        let mut hinted = ss_node("n1");
        hinted.server = "edge.node".into();
        hinted = hinted.with_computed_id();
        hinted.server_dns = ServerDns::new(
            vec![
                "https://pb-dns.example.com:8443/dns-query/t0ken#DIRECT".into(),
                "tcp://192.0.2.10:39321".into(),
            ],
            None,
        );
        let mut pinned = ss_node("n2");
        pinned.server = "pinned.edge.node".into();
        pinned = pinned.with_computed_id();
        pinned.server_dns = ServerDns::new(
            vec!["tcp://192.0.2.10:39321".into()],
            Some("192.0.2.11".into()),
        );
        let plain = ss_node("n3");
        let baseline =
            parse(&build_mihomo_config(std::slice::from_ref(&plain), &default_opts()).unwrap());
        let doc =
            parse(&build_mihomo_config(&[hinted, pinned.clone(), plain], &default_opts()).unwrap());

        let policy = &doc["dns"]["proxy-server-nameserver-policy"];
        // Every entry in subscription order; the `#DIRECT` adapter suffix is
        // dropped (it names an adapter of the subscription's own config).
        assert_eq!(
            policy["edge.node"],
            Yaml::from(vec![
                "https://pb-dns.example.com:8443/dns-query/t0ken",
                "tcp://192.0.2.10:39321",
            ])
        );
        assert!(
            policy.get("pinned.edge.node").is_none(),
            "a pinned address needs no resolver"
        );
        assert!(
            policy.get("example.com").is_none(),
            "a node without a hint stays on the app's list"
        );
        assert_eq!(
            doc["dns"]["hosts"]["pinned.edge.node"],
            Yaml::from("192.0.2.11")
        );
        assert_eq!(
            doc["dns"]["proxy-server-nameserver"], baseline["dns"]["proxy-server-nameserver"],
            "the app's proxy-server list is untouched"
        );

        // The user's own hosts row wins on a collision.
        let mut opts = default_opts();
        opts.dns.hosts = crate::domain::HostsConfig {
            enabled: true,
            include_system: false,
            entries: vec![crate::domain::HostsEntry {
                id: "h1".into(),
                enabled: true,
                domain: "pinned.edge.node".into(),
                addr: "10.0.0.8".into(),
            }],
        };
        let doc = parse(&build_mihomo_config(&[pinned], &opts).unwrap());
        assert_eq!(
            doc["dns"]["hosts"]["pinned.edge.node"],
            Yaml::from("10.0.0.8")
        );
    }

    #[test]
    fn sidecar_carries_server_resolvers_of_delegated_nodes() {
        use crate::domain::ServerDns;
        let plain = ss_node("n1");
        let bare = parse(&build_mihomo_sidecar_config(&[(plain, 20890u16)]).unwrap());
        assert!(bare.get("dns").is_none(), "no hint → no DNS at all");
        assert!(bare.get("hosts").is_none());

        let mut hinted = ss_node("n2");
        hinted.server = "edge.node".into();
        hinted = hinted.with_computed_id();
        hinted.server_dns = ServerDns::new(vec!["tcp://192.0.2.10:39321#DIRECT".into()], None);
        let mut pinned = ss_node("n3");
        pinned.server = "pinned.edge.node".into();
        pinned = pinned.with_computed_id();
        pinned.server_dns = ServerDns::new(Vec::new(), Some("192.0.2.11".into()));
        let doc =
            parse(&build_mihomo_sidecar_config(&[(hinted, 20890u16), (pinned, 20891u16)]).unwrap());
        assert_eq!(
            doc["dns"]["proxy-server-nameserver-policy"]["edge.node"],
            Yaml::from(vec!["tcp://192.0.2.10:39321"])
        );
        // Only what the proxy-server resolvers need — never a general resolver.
        assert!(doc["dns"].get("nameserver").is_none());
        assert_eq!(doc["dns"]["default-nameserver"][0], Yaml::from("223.5.5.5"));
        // mihomo refuses a policy without the base list.
        assert_eq!(
            doc["dns"]["proxy-server-nameserver"][0],
            Yaml::from("223.5.5.5")
        );
        assert_eq!(doc["hosts"]["pinned.edge.node"], Yaml::from("192.0.2.11"));
        assert_eq!(
            doc["rules"][0],
            Yaml::from("MATCH,DIRECT"),
            "safety net rule unchanged"
        );
    }

    /// Real mihomo must accept the emitted resolver URLs (every transport we
    /// can emit) — in the main config and in the sidecar config, which must
    /// stay loadable against an empty home dir.
    /// `cargo test --lib config::mihomo::tests::live_mihomo_server_dns_validates -- --ignored`
    #[test]
    #[ignore = "needs the bundled dev mihomo binary"]
    fn live_mihomo_server_dns_validates() {
        use crate::domain::ServerDns;
        let bin = crate::core::find_bundled_core(None, CoreKind::Mihomo)
            .expect("bundled mihomo binary — run the fetch-bundled-mihomo script");
        let mut hinted = ss_node("n1");
        hinted.server = "edge.node".into();
        hinted = hinted.with_computed_id();
        hinted.server_dns = ServerDns::new(
            vec![
                "https://pb-dns.example.com:8443/dns-query/t0ken#DIRECT".into(),
                "tcp://192.0.2.10:39321".into(),
            ],
            None,
        );
        let mut more = ss_node("n2");
        more.server = "other.edge.node".into();
        more = more.with_computed_id();
        more.server_dns = ServerDns::new(
            vec![
                "1.1.1.1:5353".into(),
                "tls://dot.example.com".into(),
                "quic://doq.example.com:853".into(),
                "udp://[2001:db8::1]:5353".into(),
            ],
            None,
        );
        let mut pinned = ss_node("n3");
        pinned.server = "pinned.edge.node".into();
        pinned = pinned.with_computed_id();
        pinned.server_dns = ServerDns::new(Vec::new(), Some("192.0.2.11".into()));
        let main = build_mihomo_config(&[hinted.clone(), more, pinned.clone()], &default_opts())
            .expect("main build");
        let side = build_mihomo_sidecar_config(&[(hinted, 20890u16), (pinned, 20891u16)])
            .expect("sidecar build");

        let dir =
            std::env::temp_dir().join(format!("satelite-mihomo-server-dns-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let main_path = dir.join("main.yaml");
        let side_path = dir.join("side.yaml");
        std::fs::write(&main_path, &main.yaml).unwrap();
        std::fs::write(&side_path, &side.yaml).unwrap();
        for (path, label) in [(&main_path, "main"), (&side_path, "sidecar")] {
            let output = std::process::Command::new(&bin)
                .args(["-t", "-f"])
                .arg(path)
                .arg("-d")
                .arg(&dir)
                .output()
                .expect("spawn mihomo");
            assert!(
                output.status.success(),
                "mihomo -t rejected the {label} config:\n{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr),
            );
        }
        let _ = std::fs::remove_dir_all(&dir);
    }
}
