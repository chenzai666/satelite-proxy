//! Parse proxy share URIs: ss://, vmess://, vless://, trojan://, hysteria2://, tuic://, anytls://, snell://

use crate::domain::{
    ParseResult, Protocol, ProtocolConfig, ProxyNode, SkippedProxy, SubscriptionFormat, TlsConfig,
    Transport,
};
use crate::error::{AppError, AppResult};
use base64::{engine::general_purpose, Engine as _};
use serde_json::json;
use std::collections::BTreeMap;
use url::Url;

pub fn parse_uri_list(content: &str, format: SubscriptionFormat) -> AppResult<ParseResult> {
    let content = content.trim();
    if content.is_empty() {
        return Err(AppError::EmptySubscription);
    }

    let mut nodes = Vec::new();
    let mut skipped = Vec::new();
    let mut entries = 0;

    for (idx, line) in content.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        entries += 1;
        crate::subscription::ensure_entry_limit(entries)?;
        match parse_uri_line(line) {
            Ok(node) => nodes.push(node.with_computed_id()),
            Err(reason) => skipped.push(SkippedProxy {
                name: Some(format!("line-{}", idx + 1)),
                reason,
            }),
        }
    }

    if nodes.is_empty() {
        return Err(AppError::NoProxies);
    }

    Ok(ParseResult {
        nodes,
        skipped,
        format,
        clash_config: None,
    })
}

pub fn parse_uri_line(line: &str) -> Result<ProxyNode, String> {
    let line = line.trim();
    let scheme = line.split(':').next().unwrap_or("").to_ascii_lowercase();

    match scheme.as_str() {
        "ss" => parse_ss_uri(line),
        "vmess" => parse_vmess_uri(line),
        "vless" => parse_vless_uri(line),
        "trojan" => parse_trojan_uri(line),
        "hysteria2" | "hy2" => parse_hysteria2_uri(line),
        "tuic" => parse_tuic_uri(line),
        "socks" | "socks5" => parse_socks_uri(line),
        "http" | "https" => parse_http_uri(line),
        "hysteria" | "hy" => parse_hysteria_uri(line),
        "shadowtls" => parse_shadowtls_uri(line),
        "ssh" => parse_ssh_uri(line),
        "naive" | "naive+https" | "naive+quic" => parse_naive_uri(line),
        "tor" => parse_tor_uri(line),
        "anytls" => parse_anytls_uri(line),
        "snell" => parse_snell_uri(line),
        "sudoku" => super::sudoku::parse_uri(line),
        _ => Err(format!("unsupported uri scheme: {scheme}")),
    }
}

/// Export one normalized node as a portable share URI. This deliberately
/// produces standard URI schemes rather than exposing any application config
/// or local file paths. Nodes that have no interoperable URI representation
/// (WireGuard / Tor) are rejected instead of generating a misleading link.
pub fn serialize_share_uri(node: &ProxyNode) -> Result<String, String> {
    let endpoint = share_endpoint(&node.server, node.port);
    let fragment = share_component(&node.name);

    match &node.config {
        ProtocolConfig::Unknown => {
            Err("该原文透传节点暂不支持生成分享链接，请使用原始配置导入".into())
        }
        ProtocolConfig::Shadowsocks {
            method,
            password,
            plugin,
            plugin_opts,
            ..
        } => {
            // The whole legacy payload is base64 encoded so it remains
            // compatible with both v2rayN and the app's own URI importer.
            let payload = general_purpose::URL_SAFE_NO_PAD.encode(format!(
                "{}:{}@{}",
                share_component(method),
                share_component(password),
                endpoint
            ));
            let mut query = Vec::new();
            if let Some(plugin) = plugin.as_deref().filter(|value| !value.is_empty()) {
                let value = match plugin_opts.as_deref().filter(|value| !value.is_empty()) {
                    Some(options) => format!("{plugin};{options}"),
                    None => plugin.to_string(),
                };
                query.push(("plugin", value));
            }
            Ok(share_uri("ss", &payload, None, query, &fragment))
        }
        ProtocolConfig::Vmess {
            uuid,
            alter_id,
            security,
        } => {
            let (network, path, host, mode) = vmess_transport(node.transport.as_ref());
            let tls = node.tls.as_ref().filter(|tls| tls.enabled);
            let payload = json!({
                "v": "2",
                "ps": node.name.clone(),
                "add": node.server.clone(),
                "port": node.port.to_string(),
                "id": uuid,
                "aid": alter_id.to_string(),
                "scy": security,
                "net": network,
                "type": "none",
                "host": host.unwrap_or_default(),
                "path": path.unwrap_or_default(),
                "mode": mode.unwrap_or_default(),
                "extra": match node.transport.as_ref() {
                    Some(Transport::Xhttp { extra, .. }) => extra.clone(),
                    _ => None,
                },
                "tls": if tls.is_some() { "tls" } else { "none" },
                "sni": tls.and_then(|value| value.server_name.as_deref()).unwrap_or_default(),
                "alpn": tls.and_then(|value| value.alpn.as_ref()).map(|items| items.join(",")).unwrap_or_default(),
                "fp": tls.and_then(|value| value.utls_fingerprint.as_deref()).unwrap_or_default(),
            });
            let encoded = general_purpose::STANDARD_NO_PAD.encode(payload.to_string());
            Ok(format!("vmess://{encoded}"))
        }
        ProtocolConfig::Vless { uuid, flow, .. } => {
            let mut query = transport_query(node.transport.as_ref());
            query.push(("encryption", "none".into()));
            push_vless_tls_query(&mut query, node.tls.as_ref());
            if let Some(flow) = flow.as_deref().filter(|value| !value.is_empty()) {
                query.push(("flow", flow.to_string()));
            }
            Ok(share_uri("vless", uuid, Some(&endpoint), query, &fragment))
        }
        ProtocolConfig::Trojan { password } => {
            let mut query = transport_query(node.transport.as_ref());
            push_tls_query(&mut query, node.tls.as_ref());
            Ok(share_uri(
                "trojan",
                password,
                Some(&endpoint),
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Hysteria2 {
            password,
            up_mbps,
            down_mbps,
            obfs,
            obfs_password,
        } => {
            let mut query = Vec::new();
            push_tls_query(&mut query, node.tls.as_ref());
            push_optional_query(&mut query, "upmbps", up_mbps.map(|value| value.to_string()));
            push_optional_query(
                &mut query,
                "downmbps",
                down_mbps.map(|value| value.to_string()),
            );
            push_optional_query(&mut query, "obfs", obfs.clone());
            push_optional_query(&mut query, "obfs-password", obfs_password.clone());
            Ok(share_uri(
                "hysteria2",
                password,
                Some(&endpoint),
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Tuic {
            uuid,
            password,
            congestion_control,
            udp_relay_mode,
            zero_rtt_handshake,
        } => {
            let mut query = Vec::new();
            push_tls_query(&mut query, node.tls.as_ref());
            push_optional_query(&mut query, "congestion_control", congestion_control.clone());
            push_optional_query(&mut query, "udp_relay_mode", udp_relay_mode.clone());
            if *zero_rtt_handshake {
                query.push(("reduce_rtt", "1".into()));
            }
            Ok(share_user_password_uri(
                "tuic",
                Some(uuid),
                Some(password),
                &endpoint,
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Socks5 { username, password } => Ok(share_user_password_uri(
            "socks5",
            username.as_deref(),
            password.as_deref(),
            &endpoint,
            Vec::new(),
            &fragment,
        )),
        ProtocolConfig::Http {
            username,
            password,
            path,
        } => {
            let mut query = Vec::new();
            push_optional_query(&mut query, "path", path.clone());
            let scheme = if node.tls.as_ref().is_some_and(|tls| tls.enabled) {
                "https"
            } else {
                "http"
            };
            Ok(share_user_password_uri(
                scheme,
                username.as_deref(),
                password.as_deref(),
                &endpoint,
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Hysteria {
            auth,
            auth_base64,
            up_mbps,
            down_mbps,
            obfs,
        } => {
            let mut query = Vec::new();
            let encoded_auth = if *auth_base64 {
                general_purpose::URL_SAFE_NO_PAD.encode(auth)
            } else {
                auth.clone()
            };
            query.push(("auth", encoded_auth));
            if *auth_base64 {
                query.push(("auth_base64", "1".into()));
            }
            push_tls_query(&mut query, node.tls.as_ref());
            push_optional_query(&mut query, "upmbps", up_mbps.map(|value| value.to_string()));
            push_optional_query(
                &mut query,
                "downmbps",
                down_mbps.map(|value| value.to_string()),
            );
            push_optional_query(&mut query, "obfs", obfs.clone());
            Ok(share_uri("hysteria", "", Some(&endpoint), query, &fragment))
        }
        ProtocolConfig::ShadowTls { version, password } => {
            let mut query = vec![("version", version.to_string())];
            push_tls_query(&mut query, node.tls.as_ref());
            Ok(share_uri(
                "shadowtls",
                password.as_deref().unwrap_or_default(),
                Some(&endpoint),
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Ssh {
            user,
            password,
            private_key,
            ..
        } => {
            if private_key
                .as_deref()
                .is_some_and(|value| !value.trim().is_empty())
            {
                return Err("SSH 私钥节点没有可安全互通的分享链接，请使用导出配置".into());
            }
            Ok(share_user_password_uri(
                "ssh",
                Some(user),
                password.as_deref(),
                &endpoint,
                Vec::new(),
                &fragment,
            ))
        }
        ProtocolConfig::Naive {
            username,
            password,
            quic,
        } => Ok(share_user_password_uri(
            if *quic { "naive+quic" } else { "naive+https" },
            Some(username),
            Some(password),
            &endpoint,
            Vec::new(),
            &fragment,
        )),
        ProtocolConfig::AnyTls { password } => {
            let mut query = Vec::new();
            push_tls_query(&mut query, node.tls.as_ref());
            Ok(share_uri(
                "anytls",
                password,
                Some(&endpoint),
                query,
                &fragment,
            ))
        }
        ProtocolConfig::Snell {
            psk,
            version,
            userkey,
            reuse,
            obfs_mode,
            obfs_host,
            mode,
        } => {
            let mut query = vec![("version", version.to_string())];
            push_optional_query(&mut query, "userkey", userkey.clone());
            if let Some(reuse) = reuse {
                query.push(("reuse", if *reuse { "1" } else { "0" }.into()));
            }
            push_optional_query(&mut query, "obfs", obfs_mode.clone());
            push_optional_query(&mut query, "obfs-host", obfs_host.clone());
            push_optional_query(&mut query, "mode", mode.clone());
            Ok(share_uri("snell", psk, Some(&endpoint), query, &fragment))
        }
        ProtocolConfig::Sudoku { settings } => super::sudoku::share(node, settings),
        ProtocolConfig::WireGuard { .. } => {
            Err("WireGuard 节点没有统一的分享链接格式，请使用导出配置".into())
        }
        ProtocolConfig::Masque { .. } => {
            Err("MASQUE 暂不支持分享链接/二维码，请使用 Clash YAML 配置传递节点".into())
        }
        ProtocolConfig::Tor { .. } => {
            Err("Tor 节点依赖本机程序路径，不能安全地生成分享链接".into())
        }
    }
}

type ShareQuery = Vec<(&'static str, String)>;

fn share_component(value: &str) -> String {
    // Userinfo and fragments are URI components, not form fields. A literal
    // '+' must stay distinct from a space (which is encoded as %20).
    let encoded: String = url::form_urlencoded::byte_serialize(value.as_bytes()).collect();
    encoded.replace('+', "%20")
}

fn share_endpoint(server: &str, port: u16) -> String {
    if server.contains(':') && !server.starts_with('[') {
        format!("[{server}]:{port}")
    } else {
        format!("{server}:{port}")
    }
}

fn share_query(query: ShareQuery) -> String {
    let mut serializer = url::form_urlencoded::Serializer::new(String::new());
    for (key, value) in query {
        serializer.append_pair(key, &value);
    }
    serializer.finish()
}

fn share_uri(
    scheme: &str,
    user: &str,
    endpoint: Option<&str>,
    query: ShareQuery,
    fragment: &str,
) -> String {
    let authority = match endpoint {
        Some(endpoint) if user.is_empty() => endpoint.to_string(),
        Some(endpoint) => format!("{}@{endpoint}", share_component(user)),
        None => user.to_string(),
    };
    let query = share_query(query);
    if query.is_empty() {
        format!("{scheme}://{authority}#{fragment}")
    } else {
        format!("{scheme}://{authority}?{query}#{fragment}")
    }
}

fn share_user_password_uri(
    scheme: &str,
    username: Option<&str>,
    password: Option<&str>,
    endpoint: &str,
    query: ShareQuery,
    fragment: &str,
) -> String {
    let userinfo = match (username.filter(|value| !value.is_empty()), password) {
        (Some(username), Some(password)) => {
            format!(
                "{}:{}@",
                share_component(username),
                share_component(password)
            )
        }
        (Some(username), None) => format!("{}@", share_component(username)),
        (None, Some(password)) => format!(":{}@", share_component(password)),
        (None, None) => String::new(),
    };
    let query = share_query(query);
    if query.is_empty() {
        format!("{scheme}://{userinfo}{endpoint}#{fragment}")
    } else {
        format!("{scheme}://{userinfo}{endpoint}?{query}#{fragment}")
    }
}

fn push_optional_query(query: &mut ShareQuery, key: &'static str, value: Option<String>) {
    if let Some(value) = value.filter(|value| !value.is_empty()) {
        query.push((key, value));
    }
}

fn push_tls_query(query: &mut ShareQuery, tls: Option<&TlsConfig>) {
    let Some(tls) = tls.filter(|tls| tls.enabled) else {
        return;
    };
    push_optional_query(query, "sni", tls.server_name.clone());
    if tls.insecure == Some(true) {
        query.push(("insecure", "1".into()));
    }
    if let Some(alpn) = tls.alpn.as_ref().filter(|items| !items.is_empty()) {
        query.push(("alpn", alpn.join(",")));
    }
    push_optional_query(query, "fp", tls.utls_fingerprint.clone());
}

fn push_vless_tls_query(query: &mut ShareQuery, tls: Option<&TlsConfig>) {
    match tls.filter(|tls| tls.enabled) {
        Some(tls) if tls.reality_public_key.is_some() => {
            query.push(("security", "reality".into()));
            push_tls_query(query, Some(tls));
            push_optional_query(query, "pbk", tls.reality_public_key.clone());
            push_optional_query(query, "sid", tls.reality_short_id.clone());
        }
        Some(tls) => {
            query.push(("security", "tls".into()));
            push_tls_query(query, Some(tls));
        }
        None => query.push(("security", "none".into())),
    }
}

fn transport_query(transport: Option<&Transport>) -> ShareQuery {
    let mut query = Vec::new();
    match transport {
        Some(Transport::Ws { path, headers, .. }) => {
            query.push(("type", "ws".into()));
            push_optional_query(&mut query, "path", path.clone());
            let host = headers.as_ref().and_then(|headers| {
                headers
                    .iter()
                    .find(|(key, _)| key.eq_ignore_ascii_case("host"))
                    .map(|(_, value)| value.clone())
            });
            push_optional_query(&mut query, "host", host);
        }
        Some(Transport::Grpc { service_name }) => {
            query.push(("type", "grpc".into()));
            push_optional_query(&mut query, "serviceName", service_name.clone());
        }
        Some(Transport::Http { path, host }) => {
            query.push(("type", "http".into()));
            push_optional_query(&mut query, "path", path.clone());
            push_optional_query(
                &mut query,
                "host",
                host.as_ref().map(|items| items.join(",")),
            );
        }
        Some(Transport::HttpUpgrade { path, host }) => {
            query.push(("type", "httpupgrade".into()));
            push_optional_query(&mut query, "path", path.clone());
            push_optional_query(&mut query, "host", host.clone());
        }
        Some(Transport::Xhttp {
            path,
            host,
            mode,
            extra,
        }) => {
            query.push(("type", "xhttp".into()));
            push_optional_query(&mut query, "path", path.clone());
            push_optional_query(&mut query, "host", host.clone());
            push_optional_query(&mut query, "mode", mode.clone());
            push_optional_query(
                &mut query,
                "extra",
                extra
                    .as_ref()
                    .map(|value| general_purpose::URL_SAFE_NO_PAD.encode(value)),
            );
        }
        Some(Transport::Tcp) | None => {}
    }
    query
}

fn vmess_transport(
    transport: Option<&Transport>,
) -> (&'static str, Option<String>, Option<String>, Option<String>) {
    match transport {
        Some(Transport::Ws { path, headers, .. }) => (
            "ws",
            path.clone(),
            headers.as_ref().and_then(|headers| {
                headers
                    .iter()
                    .find(|(key, _)| key.eq_ignore_ascii_case("host"))
                    .map(|(_, value)| value.clone())
            }),
            None,
        ),
        Some(Transport::Grpc { service_name }) => ("grpc", service_name.clone(), None, None),
        Some(Transport::Http { path, host }) => (
            "h2",
            path.clone(),
            host.as_ref().map(|items| items.join(",")),
            None,
        ),
        Some(Transport::HttpUpgrade { path, host }) => {
            ("httpupgrade", path.clone(), host.clone(), None)
        }
        Some(Transport::Xhttp {
            path, host, mode, ..
        }) => ("xhttp", path.clone(), host.clone(), mode.clone()),
        Some(Transport::Tcp) | None => ("tcp", None, None, None),
    }
}

fn basic_url_parts(
    line: &str,
    label: &str,
    default_port: Option<u16>,
) -> Result<(Url, String, u16, String, BTreeMap<String, String>), String> {
    let url = Url::parse(line).map_err(|e| format!("{label} url: {e}"))?;
    let server = url
        .host_str()
        .ok_or_else(|| format!("{label}: missing host"))?
        .to_string();
    let port = url
        .port()
        .or(default_port)
        .ok_or_else(|| format!("{label}: missing port"))?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("{label}-{server}-{port}"));
    let query = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    Ok((url, server, port, name, query))
}

fn tls_from_query(query: &BTreeMap<String, String>, default_enabled: bool) -> Option<TlsConfig> {
    let enabled = query
        .get("tls")
        .map(|v| matches!(v.as_str(), "1" | "true"))
        .unwrap_or(default_enabled);
    if !enabled {
        return None;
    }
    Some(TlsConfig {
        enabled: true,
        server_name: query.get("sni").or_else(|| query.get("peer")).cloned(),
        insecure: query
            .get("insecure")
            .or_else(|| query.get("allowInsecure"))
            .map(|v| matches!(v.as_str(), "1" | "true")),
        alpn: None,
        utls_fingerprint: None,
        reality_public_key: None,
        reality_short_id: None,
    })
}

fn parse_http_uri(line: &str) -> Result<ProxyNode, String> {
    // url::Url removes explicit default ports (:80/:443) during normalization.
    let default_port = if line
        .split(':')
        .next()
        .is_some_and(|s| s.eq_ignore_ascii_case("https"))
    {
        443
    } else {
        80
    };
    let (url, server, port, name, query) = basic_url_parts(line, "http", Some(default_port))?;
    let username = (!url.username().is_empty()).then(|| percent_decode(url.username()));
    let password = url.password().map(percent_decode);
    let tls = tls_from_query(&query, url.scheme().eq_ignore_ascii_case("https"));
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Http,
        server,
        port,
        tls,
        transport: None,
        udp: Some(false),
        config: ProtocolConfig::Http {
            username,
            password,
            path: query.get("path").cloned(),
        },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_hysteria_uri(line: &str) -> Result<ProxyNode, String> {
    let (url, server, port, name, query) = basic_url_parts(line, "hysteria", Some(443))?;
    let auth = if !url.username().is_empty() {
        percent_decode(url.username())
    } else {
        query
            .get("auth")
            .or_else(|| query.get("auth_str"))
            .cloned()
            .unwrap_or_default()
    };
    if auth.is_empty() {
        return Err("hysteria: missing auth".into());
    }
    let num = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| query.get(*k))
            .and_then(|v| v.split_whitespace().next())
            .and_then(|v| v.parse().ok())
    };
    let tls = tls_from_query(&query, true);
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Hysteria,
        server,
        port,
        tls,
        transport: None,
        udp: Some(true),
        config: ProtocolConfig::Hysteria {
            auth,
            auth_base64: false,
            up_mbps: num(&["upmbps", "up_mbps", "up"]),
            down_mbps: num(&["downmbps", "down_mbps", "down"]),
            obfs: query.get("obfs").cloned(),
        },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_shadowtls_uri(line: &str) -> Result<ProxyNode, String> {
    let (url, server, port, name, query) = basic_url_parts(line, "shadowtls", Some(443))?;
    let password = (!url.username().is_empty())
        .then(|| percent_decode(url.username()))
        .or_else(|| query.get("password").cloned());
    let version = query
        .get("version")
        .and_then(|v| v.parse().ok())
        .unwrap_or(3);
    if !(1..=3).contains(&version) {
        return Err("shadowtls: version must be 1, 2, or 3".into());
    }
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::ShadowTls,
        server,
        port,
        tls: tls_from_query(&query, true),
        transport: None,
        udp: Some(false),
        config: ProtocolConfig::ShadowTls { version, password },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_ssh_uri(line: &str) -> Result<ProxyNode, String> {
    let (url, server, port, name, query) = basic_url_parts(line, "ssh", Some(22))?;
    let user = if url.username().is_empty() {
        "root".into()
    } else {
        percent_decode(url.username())
    };
    let password = url
        .password()
        .map(percent_decode)
        .or_else(|| query.get("password").cloned());
    let private_key = query
        .get("private_key")
        .or_else(|| query.get("private-key"))
        .cloned();
    if password.is_none() && private_key.is_none() {
        return Err("ssh: missing password or private key".into());
    }
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Ssh,
        server,
        port,
        tls: None,
        transport: None,
        udp: Some(false),
        config: ProtocolConfig::Ssh {
            user,
            password,
            private_key,
            private_key_passphrase: query.get("private_key_passphrase").cloned(),
            host_key: Vec::new(),
        },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_naive_uri(line: &str) -> Result<ProxyNode, String> {
    let normalized = if line.starts_with("naive+https://") || line.starts_with("naive+quic://") {
        line.replacen(line.split(':').next().unwrap_or("naive"), "naive", 1)
    } else {
        line.to_string()
    };
    let (url, server, port, name, query) = basic_url_parts(&normalized, "naive", Some(443))?;
    let username = percent_decode(url.username());
    let password = url.password().map(percent_decode).unwrap_or_default();
    if username.is_empty() || password.is_empty() {
        return Err("naive: missing username/password".into());
    }
    let quic = line.starts_with("naive+quic://")
        || query
            .get("quic")
            .map(|v| matches!(v.as_str(), "1" | "true"))
            .unwrap_or(false);
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Naive,
        server,
        port,
        tls: tls_from_query(&query, true),
        transport: None,
        udp: Some(true),
        config: ProtocolConfig::Naive {
            username,
            password,
            quic,
        },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_tor_uri(line: &str) -> Result<ProxyNode, String> {
    let (url, _host, _port, name, query) = basic_url_parts(line, "tor", Some(1))?;
    let executable_path = query
        .get("executable_path")
        .or_else(|| query.get("executable-path"))
        .cloned()
        .ok_or_else(|| "tor: external executable_path is required by bundled core".to_string())?;
    let extra_args = query
        .get("extra_args")
        .map(|v| {
            v.split(',')
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Tor,
        server: "localhost".into(),
        port: 0,
        tls: None,
        transport: None,
        udp: Some(false),
        config: ProtocolConfig::Tor {
            executable_path,
            extra_args,
            data_directory: query.get("data_directory").cloned(),
        },
        source: Some(url.scheme().into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn decode_base64_flexible(input: &str) -> Result<Vec<u8>, String> {
    let cleaned: String = input.chars().filter(|c| !c.is_whitespace()).collect();
    // URL_SAFE and STANDARD, with/without padding
    general_purpose::STANDARD
        .decode(&cleaned)
        .or_else(|_| general_purpose::STANDARD_NO_PAD.decode(&cleaned))
        .or_else(|_| general_purpose::URL_SAFE.decode(&cleaned))
        .or_else(|_| general_purpose::URL_SAFE_NO_PAD.decode(&cleaned))
        .map_err(|e| format!("base64 decode failed: {e}"))
}

fn percent_decode(s: &str) -> String {
    urlencoding::decode(s)
        .map(|c| c.into_owned())
        .unwrap_or_else(|_| s.to_string())
}

fn fragment_name(url: &Url) -> Option<String> {
    url.fragment().map(percent_decode).filter(|s| !s.is_empty())
}

/// ss://method:password@host:port#name
/// ss://base64(method:password@host:port)#name
fn parse_ss_uri(line: &str) -> Result<ProxyNode, String> {
    let rest = line
        .strip_prefix("ss://")
        .or_else(|| line.strip_prefix("SS://"))
        .ok_or_else(|| "not ss uri".to_string())?;

    let (body, name_from_frag) = split_fragment(rest);
    let body = body.split('?').next().unwrap_or(body);

    // method:password@host:port
    let (method, password, server, port) = if let Some((userinfo, hostport)) = body.rsplit_once('@')
    {
        // SIP002: ss://base64(method:password)@host:port, or legacy plaintext userinfo.
        let userinfo_plain = if userinfo.contains(':') {
            userinfo.to_string()
        } else {
            let bytes = decode_base64_flexible(userinfo)?;
            String::from_utf8(bytes).map_err(|e| e.to_string())?
        };
        let (method, password) = userinfo_plain
            .split_once(':')
            .ok_or_else(|| "ss: missing method:password".to_string())?;
        let (server, port) = split_host_port(hostport)?;
        (method.to_string(), password.to_string(), server, port)
    } else {
        // Legacy: ss://base64(method:password@host:port)
        let bytes = decode_base64_flexible(body)?;
        let decoded = String::from_utf8(bytes).map_err(|e| e.to_string())?;
        let (userinfo, hostport) = decoded
            .rsplit_once('@')
            .ok_or_else(|| "ss: missing @".to_string())?;
        let (method, password) = userinfo
            .split_once(':')
            .ok_or_else(|| "ss: missing method:password".to_string())?;
        let (server, port) = split_host_port(hostport)?;
        (method.to_string(), password.to_string(), server, port)
    };

    let name = name_from_frag.unwrap_or_else(|| format!("ss-{server}-{port}"));

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Shadowsocks,
        server,
        port,
        tls: None,
        transport: None,
        udp: Some(true),
        config: ProtocolConfig::Shadowsocks {
            method: percent_decode(&method),
            password: percent_decode(&password),
            plugin: None,
            plugin_opts: None,
            shadow_tls: None,
        },
        source: Some("ss".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

/// vmess://base64(json)
fn parse_vmess_uri(line: &str) -> Result<ProxyNode, String> {
    let rest = line
        .strip_prefix("vmess://")
        .or_else(|| line.strip_prefix("VMESS://"))
        .ok_or_else(|| "not vmess uri".to_string())?;

    let bytes = decode_base64_flexible(rest.trim())?;
    let json: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|e| format!("vmess json: {e}"))?;

    let name = json
        .get("ps")
        .or_else(|| json.get("name"))
        .and_then(|v| v.as_str())
        .unwrap_or("vmess")
        .to_string();
    let server = json
        .get("add")
        .or_else(|| json.get("host"))
        .and_then(|v| v.as_str())
        .ok_or_else(|| "vmess: missing add".to_string())?
        .to_string();
    let port = json
        .get("port")
        .map(|v| match v {
            serde_json::Value::Number(n) => n.as_u64().map(|u| u as u16),
            serde_json::Value::String(s) => s.parse().ok(),
            _ => None,
        })
        .flatten()
        .ok_or_else(|| "vmess: missing port".to_string())?;
    let uuid = json
        .get("id")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "vmess: missing id".to_string())?
        .to_string();
    let alter_id = json
        .get("aid")
        .map(|v| match v {
            serde_json::Value::Number(n) => n.as_u64().unwrap_or(0) as u16,
            serde_json::Value::String(s) => s.parse().unwrap_or(0),
            _ => 0,
        })
        .unwrap_or(0);
    let security = json
        .get("scy")
        .or_else(|| json.get("security"))
        .and_then(|v| v.as_str())
        .unwrap_or("auto")
        .to_string();

    let tls_enabled = json
        .get("tls")
        .and_then(|v| v.as_str())
        .map(|s| !s.is_empty() && s != "none")
        .unwrap_or(false);
    let sni = json
        .get("sni")
        .or_else(|| json.get("host"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let network = json
        .get("net")
        .and_then(|v| v.as_str())
        .unwrap_or("tcp")
        .to_ascii_lowercase();
    let path = json
        .get("path")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let host_header = json
        .get("host")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let transport_mode = json
        .get("mode")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    let transport = match network.as_str() {
        "ws" => {
            let mut headers = BTreeMap::new();
            if let Some(h) = host_header.clone() {
                headers.insert("Host".into(), h);
            }
            Some(Transport::Ws {
                path,
                headers: if headers.is_empty() {
                    None
                } else {
                    Some(headers)
                },
                max_early_data: None,
            })
        }
        "grpc" => Some(Transport::Grpc { service_name: path }),
        "h2" | "http" => Some(Transport::Http {
            path,
            host: host_header.map(|h| vec![h]),
        }),
        "httpupgrade" => Some(Transport::HttpUpgrade {
            path,
            host: host_header,
        }),
        "xhttp" | "splithttp" => Some(Transport::Xhttp {
            path,
            host: host_header,
            mode: transport_mode,
            extra: json
                .get("extra")
                .and_then(|value| value.as_str())
                .and_then(decode_xhttp_extra),
        }),
        "tcp" | "" => Some(Transport::Tcp),
        other => return Err(format!("unsupported transport: {other}")),
    };

    let tls = if tls_enabled {
        Some(TlsConfig {
            enabled: true,
            server_name: sni,
            insecure: None,
            alpn: None,
            utls_fingerprint: None,
            reality_public_key: None,
            reality_short_id: None,
        })
    } else {
        None
    };

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Vmess,
        server,
        port,
        tls,
        transport,
        udp: None,
        config: ProtocolConfig::Vmess {
            uuid,
            alter_id,
            security,
        },
        source: Some("vmess".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_vless_uri(line: &str) -> Result<ProxyNode, String> {
    let url = Url::parse(line).map_err(|e| format!("vless url: {e}"))?;
    let uuid = percent_decode(url.username());
    if uuid.is_empty() {
        return Err("vless: missing uuid".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "vless: missing host".to_string())?
        .to_string();
    let port = url
        .port()
        .ok_or_else(|| "vless: missing port".to_string())?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("vless-{server}-{port}"));

    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let security = query.get("security").map(|s| s.as_str()).unwrap_or("none");
    let mut tls = if security == "tls" || security == "reality" {
        Some(TlsConfig {
            enabled: true,
            server_name: query
                .get("sni")
                .cloned()
                .or_else(|| query.get("host").cloned()),
            insecure: query
                .get("allowInsecure")
                .or_else(|| query.get("insecure"))
                .map(|v| v == "1" || v == "true"),
            alpn: query.get("alpn").map(|s| {
                s.split(',')
                    .map(|p| p.trim().to_string())
                    .filter(|p| !p.is_empty())
                    .collect()
            }),
            utls_fingerprint: query.get("fp").cloned().and_then(|s| normalize_utls_fp(&s)),
            reality_public_key: query.get("pbk").cloned(),
            reality_short_id: query.get("sid").cloned(),
        })
    } else {
        None
    };
    if security == "reality" {
        if let Some(ref mut t) = tls {
            t.enabled = true;
        }
    }

    let network = query
        .get("type")
        .map(|s| s.as_str())
        .unwrap_or("tcp")
        .to_ascii_lowercase();
    let transport = match network.as_str() {
        "ws" => {
            let mut headers = BTreeMap::new();
            if let Some(h) = query.get("host") {
                headers.insert("Host".into(), h.clone());
            }
            Some(Transport::Ws {
                path: query.get("path").cloned(),
                headers: if headers.is_empty() {
                    None
                } else {
                    Some(headers)
                },
                max_early_data: None,
            })
        }
        "grpc" => Some(Transport::Grpc {
            service_name: query
                .get("serviceName")
                .cloned()
                .or_else(|| query.get("service_name").cloned()),
        }),
        "http" | "h2" => Some(Transport::Http {
            path: query.get("path").cloned(),
            host: query.get("host").map(|h| vec![h.clone()]),
        }),
        "httpupgrade" => Some(Transport::HttpUpgrade {
            path: query.get("path").cloned(),
            host: query.get("host").cloned(),
        }),
        "xhttp" | "splithttp" => Some(Transport::Xhttp {
            path: query.get("path").cloned(),
            host: query.get("host").cloned(),
            mode: query.get("mode").cloned(),
            extra: query.get("extra").and_then(|s| decode_xhttp_extra(s)),
        }),
        "tcp" | "" => Some(Transport::Tcp),
        other => return Err(format!("unsupported transport: {other}")),
    };

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Vless,
        server,
        port,
        tls,
        transport,
        udp: None,
        config: ProtocolConfig::Vless {
            uuid,
            flow: query.get("flow").cloned().filter(|s| !s.is_empty()),
            packet_encoding: "xudp".into(),
        },
        source: Some("vless".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_trojan_uri(line: &str) -> Result<ProxyNode, String> {
    let url = Url::parse(line).map_err(|e| format!("trojan url: {e}"))?;
    let password = percent_decode(url.username());
    if password.is_empty() {
        return Err("trojan: missing password".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "trojan: missing host".to_string())?
        .to_string();
    let port = url
        .port()
        .ok_or_else(|| "trojan: missing port".to_string())?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("trojan-{server}-{port}"));
    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let tls = Some(TlsConfig {
        enabled: true,
        server_name: query
            .get("sni")
            .cloned()
            .or_else(|| query.get("peer").cloned()),
        insecure: query.get("allowInsecure").map(|v| v == "1" || v == "true"),
        alpn: query.get("alpn").map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        }),
        utls_fingerprint: query.get("fp").cloned().and_then(|s| normalize_utls_fp(&s)),
        reality_public_key: None,
        reality_short_id: None,
    });

    let network = query
        .get("type")
        .map(|s| s.as_str())
        .unwrap_or("tcp")
        .to_ascii_lowercase();
    let transport = match network.as_str() {
        "ws" => {
            let mut headers = BTreeMap::new();
            if let Some(h) = query.get("host") {
                headers.insert("Host".into(), h.clone());
            }
            Some(Transport::Ws {
                path: query.get("path").cloned(),
                headers: if headers.is_empty() {
                    None
                } else {
                    Some(headers)
                },
                max_early_data: None,
            })
        }
        "grpc" => Some(Transport::Grpc {
            service_name: query
                .get("serviceName")
                .cloned()
                .or_else(|| query.get("service_name").cloned()),
        }),
        "http" | "h2" => Some(Transport::Http {
            path: query.get("path").cloned(),
            host: query.get("host").map(|h| vec![h.clone()]),
        }),
        "httpupgrade" => Some(Transport::HttpUpgrade {
            path: query.get("path").cloned(),
            host: query.get("host").cloned(),
        }),
        "xhttp" | "splithttp" => Some(Transport::Xhttp {
            path: query.get("path").cloned(),
            host: query.get("host").cloned(),
            mode: query.get("mode").cloned(),
            extra: query.get("extra").and_then(|s| decode_xhttp_extra(s)),
        }),
        "tcp" | "" => Some(Transport::Tcp),
        other => return Err(format!("unsupported transport: {other}")),
    };

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Trojan,
        server,
        port,
        tls,
        transport,
        udp: None,
        config: ProtocolConfig::Trojan { password },
        source: Some("trojan".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

/// snell://psk@host:port?version=4&obfs=http&obfs-host=bing.com#name
fn parse_snell_uri(line: &str) -> Result<ProxyNode, String> {
    let url = Url::parse(line).map_err(|e| format!("snell url: {e}"))?;
    let psk = percent_decode(url.username());
    if psk.is_empty() {
        return Err("snell: missing psk".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "snell: missing host".to_string())?
        .to_string();
    let port = url
        .port()
        .ok_or_else(|| "snell: missing port".to_string())?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("snell-{server}-{port}"));
    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let version = query
        .get("version")
        .and_then(|v| v.parse::<u8>().ok())
        .unwrap_or(4);

    let userkey = query
        .get("userkey")
        .or_else(|| query.get("user-key"))
        .cloned()
        .filter(|s| !s.is_empty());

    let reuse = query
        .get("reuse")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"));

    let obfs_mode = query
        .get("obfs")
        .or_else(|| query.get("obfs-mode"))
        .or_else(|| query.get("obfs_mode"))
        .cloned();
    let obfs_host = query
        .get("obfs-host")
        .or_else(|| query.get("obfs_host"))
        .or_else(|| query.get("host"))
        .cloned();

    let mode = query.get("mode").cloned().filter(|m| {
        matches!(
            m.to_ascii_lowercase().as_str(),
            "default" | "unshaped" | "unsafe-raw" | "unsafe_raw"
        )
    });

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Snell,
        server,
        port,
        tls: None,
        transport: None,
        udp: None,
        config: ProtocolConfig::Snell {
            psk,
            version,
            userkey,
            reuse,
            obfs_mode,
            obfs_host,
            mode,
        },
        source: Some("snell".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

/// anytls://password@host:port?insecure=1&sni=example.com#name
fn parse_anytls_uri(line: &str) -> Result<ProxyNode, String> {
    let url = Url::parse(line).map_err(|e| format!("anytls url: {e}"))?;
    let password = percent_decode(url.username());
    if password.is_empty() {
        return Err("anytls: missing password".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "anytls: missing host".to_string())?
        .to_string();
    let port = url
        .port()
        .ok_or_else(|| "anytls: missing port".to_string())?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("anytls-{server}-{port}"));
    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let insecure = query
        .get("insecure")
        .or_else(|| query.get("allowInsecure"))
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"));

    let tls = Some(TlsConfig {
        enabled: true,
        server_name: query
            .get("sni")
            .cloned()
            .or_else(|| query.get("peer").cloned())
            .or_else(|| query.get("servername").cloned()),
        insecure,
        alpn: query.get("alpn").map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        }),
        utls_fingerprint: query.get("fp").cloned().and_then(|s| normalize_utls_fp(&s)),
        reality_public_key: None,
        reality_short_id: None,
    });

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::AnyTls,
        server,
        port,
        tls,
        transport: None,
        udp: None,
        config: ProtocolConfig::AnyTls { password },
        source: Some("anytls".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_hysteria2_uri(line: &str) -> Result<ProxyNode, String> {
    // normalize hy2:// -> hysteria2:// for Url parser
    let normalized = if line.to_ascii_lowercase().starts_with("hy2://") {
        format!("hysteria2://{}", &line[6..])
    } else {
        line.to_string()
    };
    let url = Url::parse(&normalized).map_err(|e| format!("hysteria2 url: {e}"))?;
    let password = percent_decode(url.username());
    if password.is_empty() {
        return Err("hysteria2: missing password".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "hysteria2: missing host".to_string())?
        .to_string();
    let port = url.port().unwrap_or(443);
    let name = fragment_name(&url).unwrap_or_else(|| format!("hy2-{server}-{port}"));
    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let tls = Some(TlsConfig {
        enabled: true,
        server_name: query.get("sni").cloned(),
        insecure: query.get("insecure").map(|v| v == "1" || v == "true"),
        alpn: query.get("alpn").map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        }),
        utls_fingerprint: None,
        reality_public_key: None,
        reality_short_id: None,
    });

    let num = |keys: &[&str]| {
        keys.iter()
            .find_map(|k| query.get(*k))
            .and_then(|v| v.split_whitespace().next())
            .and_then(|v| v.parse().ok())
    };

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Hysteria2,
        server,
        port,
        tls,
        transport: None,
        udp: Some(true),
        config: ProtocolConfig::Hysteria2 {
            password,
            up_mbps: num(&["up", "upmbps", "up_mbps"]),
            down_mbps: num(&["down", "downmbps", "down_mbps"]),
            obfs: query.get("obfs").cloned(),
            obfs_password: query
                .get("obfs-password")
                .or_else(|| query.get("obfs_password"))
                .cloned(),
        },
        source: Some("hysteria2".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_tuic_uri(line: &str) -> Result<ProxyNode, String> {
    let url = Url::parse(line).map_err(|e| format!("tuic url: {e}"))?;
    let uuid = percent_decode(url.username());
    let password = url.password().map(percent_decode).unwrap_or_default();
    if uuid.is_empty() {
        return Err("tuic: missing uuid".into());
    }
    let server = url
        .host_str()
        .ok_or_else(|| "tuic: missing host".to_string())?
        .to_string();
    let port = url.port().unwrap_or(443);
    let name = fragment_name(&url).unwrap_or_else(|| format!("tuic-{server}-{port}"));
    let query: BTreeMap<String, String> = url
        .query_pairs()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();

    let tls = Some(TlsConfig {
        enabled: true,
        server_name: query
            .get("sni")
            .cloned()
            .or_else(|| query.get("peer").cloned()),
        insecure: query
            .get("allow_insecure")
            .or_else(|| query.get("insecure"))
            .map(|v| v == "1" || v == "true"),
        alpn: query.get("alpn").map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        }),
        utls_fingerprint: None,
        reality_public_key: None,
        reality_short_id: None,
    });

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Tuic,
        server,
        port,
        tls,
        transport: None,
        udp: Some(true),
        config: ProtocolConfig::Tuic {
            uuid,
            password,
            congestion_control: query
                .get("congestion_control")
                .cloned()
                .or_else(|| query.get("congestion-controller").cloned()),
            udp_relay_mode: query.get("udp_relay_mode").cloned(),
            zero_rtt_handshake: query
                .get("reduce_rtt")
                .map(|v| v == "1" || v == "true")
                .unwrap_or(false),
        },
        source: Some("tuic".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn parse_socks_uri(line: &str) -> Result<ProxyNode, String> {
    let (scheme, rest) = line
        .split_once("://")
        .ok_or_else(|| "socks: invalid uri".to_string())?;
    let end = rest.find(['?', '#']).unwrap_or(rest.len());
    // 分享链接的 Base64 userinfo 可能含 /，须先取出凭据再解析 URL。
    // 仅在没有显式冒号时识别 Base64 凭据对，避免误解码普通用户名。
    let (userinfo, endpoint) = match rest[..end].rsplit_once('@') {
        Some((userinfo, endpoint)) => (Some(userinfo), endpoint),
        None => (None, &rest[..end]),
    };
    let url = Url::parse(&format!("{scheme}://{endpoint}{}", &rest[end..]))
        .map_err(|e| format!("socks url: {e}"))?;
    let server = url
        .host_str()
        .ok_or_else(|| "socks: missing host".to_string())?
        .to_string();
    let port = url
        .port()
        .ok_or_else(|| "socks: missing port".to_string())?;
    let name = fragment_name(&url).unwrap_or_else(|| format!("socks-{server}-{port}"));
    let (username, pass) = socks_credentials(userinfo);

    Ok(ProxyNode {
        id: String::new(),
        name,
        protocol: Protocol::Socks5,
        server,
        port,
        tls: None,
        transport: None,
        udp: None,
        config: ProtocolConfig::Socks5 {
            username,
            password: pass,
        },
        source: Some("socks5".into()),
        raw: None,
        latency_ms: None,
        latency_at: None,
        server_dns: None,
    })
}

fn socks_credentials(userinfo: Option<&str>) -> (Option<String>, Option<String>) {
    let Some(userinfo) = userinfo.filter(|value| !value.is_empty()) else {
        return (None, None);
    };
    if let Some((username, pass)) = userinfo.split_once(':') {
        return (
            (!username.is_empty()).then(|| percent_decode(username)),
            Some(percent_decode(pass)),
        );
    }
    let username = percent_decode(userinfo);
    if let Some(decoded) = decode_base64_flexible(&username)
        .ok()
        .and_then(|bytes| String::from_utf8(bytes).ok())
    {
        if let Some((user, pass)) = decoded.split_once(':') {
            // Base64 内是原始凭据，百分号与加号均按字面保留，不再 URL 解码。
            return (
                (!user.is_empty()).then(|| user.to_string()),
                Some(pass.to_string()),
            );
        }
    }
    (Some(username), None)
}

fn normalize_utls_fp(raw: &str) -> Option<String> {
    let s = raw.trim().to_ascii_lowercase();
    if s.is_empty() {
        return None;
    }
    const VALID: &[&str] = &[
        "chrome",
        "firefox",
        "safari",
        "ios",
        "android",
        "edge",
        "360",
        "qq",
        "random",
        "chrome_psk",
        "chrome_psk_shuffle",
        "chrome_padding_psk_shuffle",
        "chrome_pq",
        "chrome_pq_psk",
    ];
    if VALID.contains(&s.as_str()) {
        Some(s)
    } else {
        None
    }
}

/// Decode the XHTTP `extra=` share-link parameter into the JSON object string
/// stored on `Transport::Xhttp`. v2rayN/XHTTP convention is base64url-encoded
/// JSON; a raw `{...}` payload is accepted too. Anything that doesn't decode
/// to a non-empty JSON object yields `None` (Xray refuses the whole config
/// over a bad `extra`, so garbage must never reach the generator).
pub(super) fn decode_xhttp_extra(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let candidates: Vec<String> = if trimmed.starts_with('{') {
        vec![trimmed.to_string()]
    } else {
        match decode_base64_flexible(trimmed)
            .ok()
            .and_then(|bytes| String::from_utf8(bytes).ok())
        {
            Some(decoded) => vec![decoded, trimmed.to_string()],
            None => vec![trimmed.to_string()],
        }
    };
    for candidate in candidates {
        if let Ok(serde_json::Value::Object(map)) =
            serde_json::from_str::<serde_json::Value>(&candidate)
        {
            if !map.is_empty() {
                return Some(serde_json::Value::Object(map).to_string());
            }
        }
    }
    None
}

fn split_fragment(s: &str) -> (&str, Option<String>) {
    if let Some((body, frag)) = s.split_once('#') {
        (body, Some(percent_decode(frag)))
    } else {
        (s, None)
    }
}

fn split_host_port(hostport: &str) -> Result<(String, u16), String> {
    // [ipv6]:port or host:port
    if let Some(rest) = hostport.strip_prefix('[') {
        let (host, port_part) = rest
            .split_once("]:")
            .ok_or_else(|| "ss: invalid ipv6 hostport".to_string())?;
        let port: u16 = port_part
            .parse()
            .map_err(|_| "ss: invalid port".to_string())?;
        return Ok((host.to_string(), port));
    }
    let (host, port_s) = hostport
        .rsplit_once(':')
        .ok_or_else(|| "ss: missing port".to_string())?;
    let port: u16 = port_s.parse().map_err(|_| "ss: invalid port".to_string())?;
    Ok((host.to_string(), port))
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;

    #[test]
    fn share_components_preserve_spaces_and_literal_plus() {
        let text = "香港 A+B & # % / @";
        let encoded = share_component(text);
        assert!(encoded.contains("%20"));
        assert!(encoded.contains("%2B"));
        assert!(!encoded.contains('+'));
        assert_eq!(percent_decode(&encoded), text);
    }

    #[test]
    fn share_names_and_credentials_with_spaces_roundtrip() {
        for original in [
            "ss://aes-256-gcm:p%20a%2Bb@ss.example.com:8388#old",
            "trojan://p%20a%2Bb@tj.example.com:443#old",
            "https://user%20a%2Bb:p%20a%2Bb@proxy.example.com:8443#old",
        ] {
            let mut node = parse_uri_line(original).unwrap();
            node.name = "香港 A+B & #节点".into();
            let exported = serialize_share_uri(&node).unwrap();
            let restored = parse_uri_line(&exported).unwrap();
            assert_eq!(restored.name, node.name);
            assert_eq!(restored.identity_key(), node.identity_key());
        }
    }

    #[test]
    fn masque_share_does_not_emit_keys_or_misleading_uri() {
        let mut node = parse_uri_line("https://proxy.example:443#test").unwrap();
        node.protocol = Protocol::Masque;
        node.config = ProtocolConfig::Masque {
            private_key: "private-test-secret".into(),
            public_key: "public-test-key".into(),
            ip: None,
            ipv6: None,
            mtu: None,
            network: None,
            congestion_controller: None,
        };
        let error = serialize_share_uri(&node).unwrap_err();
        assert!(error.contains("MASQUE"));
        assert!(!error.contains("private-test-secret"));
        assert!(!error.contains("public-test-key"));
    }

    #[test]
    fn share_uri_round_trips_common_node_protocols() {
        let originals = [
            "ss://aes-256-gcm:p%40ss@ss.example.com:8388#SS",
            "vless://11111111-1111-1111-1111-111111111111@vl.example.com:443?encryption=none&security=reality&sni=www.example.com&fp=chrome&pbk=public-key&sid=abcd&type=ws&path=%2Fray&host=cdn.example.com&flow=xtls-rprx-vision#VLESS",
            "trojan://secret@tj.example.com:443?sni=tj.example.com&type=grpc&serviceName=grpc#Trojan",
            "hysteria2://password@hy2.example.com:443?sni=hy2.example.com&insecure=1&obfs=salamander&obfs-password=obfs#HY2",
            "tuic://22222222-2222-2222-2222-222222222222:password@tuic.example.com:443?sni=tuic.example.com&congestion_control=bbr&udp_relay_mode=native&reduce_rtt=1#TUIC",
            "anytls://password@anytls.example.com:443?sni=anytls.example.com&insecure=1#AnyTLS",
            "snell://psk@snell.example.com:443?version=4&obfs=http&obfs-host=www.example.com#Snell",
        ];
        for original in originals {
            let node = parse_uri_line(original).expect("parse source share uri");
            let exported = serialize_share_uri(&node).expect("export share uri");
            let restored = parse_uri_line(&exported).expect("parse exported share uri");
            assert_eq!(restored.protocol, node.protocol, "{exported}");
            assert_eq!(restored.server, node.server, "{exported}");
            assert_eq!(restored.port, node.port, "{exported}");
            assert_eq!(restored.name, node.name, "{exported}");
        }
    }

    #[test]
    fn socks_base64_userinfo_imports_through_subscription_and_share_roundtrip() {
        let username = "~~~";
        let pass = "ÿÿ:+/%2B@= ";
        let credentials = format!("{username}:{pass}");
        let standard = general_purpose::STANDARD.encode(&credentials);
        assert!(standard.contains('+') && standard.contains('/') && standard.contains('='));
        let expected = ProtocolConfig::Socks5 {
            username: Some(username.into()),
            password: Some(pass.into()),
        };
        for engine in [
            &general_purpose::STANDARD,
            &general_purpose::STANDARD_NO_PAD,
            &general_purpose::URL_SAFE,
            &general_purpose::URL_SAFE_NO_PAD,
        ] {
            let encoded = engine.encode(&credentials);
            for userinfo in [encoded.clone(), share_component(&encoded)] {
                for scheme in ["socks", "socks5"] {
                    for endpoint in ["proxy.example.test:1080", "[2001:db8::1]:1080"] {
                        let uri = format!("{scheme}://{userinfo}@{endpoint}#测试%20A%2BB");
                        for body in [uri.clone(), general_purpose::STANDARD.encode(&uri)] {
                            let parsed = crate::subscription::parse_subscription(&body).unwrap();
                            let node = &parsed.nodes[0];
                            assert_eq!(node.config, expected);
                            assert_eq!(node.port, 1080);
                            assert_eq!(node.name, "测试 A+B");
                            let exported = serialize_share_uri(node).unwrap();
                            let restored = parse_uri_line(&exported).unwrap();
                            assert_eq!(restored.config, expected);
                            assert_eq!(restored.server, node.server);
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn socks_plain_credentials_decode_components_once() {
        let user = "user:+/=";
        let pass = "test+:/=%2B";
        let node = parse_uri_line(&format!(
            "socks5://{}:{}@proxy.example.test:1080",
            share_component(user),
            share_component(pass)
        ))
        .unwrap();
        assert_eq!(
            node.config,
            ProtocolConfig::Socks5 {
                username: Some(user.into()),
                password: Some(pass.into()),
            }
        );
        let raw_pass = "a+b:c";
        let literal = parse_uri_line(&format!(
            "socks://dXNlcg==:{raw_pass}@proxy.example.test:1080"
        ))
        .unwrap();
        assert_eq!(
            literal.config,
            ProtocolConfig::Socks5 {
                username: Some("dXNlcg==".into()),
                password: Some(raw_pass.into()),
            }
        );
    }

    #[test]
    fn socks_no_auth_and_username_only_keep_existing_meaning() {
        for (userinfo, username, pass) in [
            ("", None, None),
            ("dXNlcg==@", Some("dXNlcg=="), None),
            ("user%2Bname@", Some("user+name"), None),
            (":secret@", None, Some("secret")),
            ("user:@", Some("user"), Some("")),
        ] {
            let node =
                parse_uri_line(&format!("socks://{userinfo}proxy.example.test:1080")).unwrap();
            assert_eq!(
                node.config,
                ProtocolConfig::Socks5 {
                    username: username.map(str::to_string),
                    password: pass.map(str::to_string),
                }
            );
        }
    }

    #[test]
    fn parse_ss_plain() {
        let node =
            parse_uri_line("ss://aes-256-gcm:p%40ss@example.com:8388#%E9%A6%99%E6%B8%AF").unwrap();
        assert_eq!(node.protocol, Protocol::Shadowsocks);
        assert_eq!(node.server, "example.com");
        assert_eq!(node.port, 8388);
        assert_eq!(node.name, "香港");
        match node.config {
            ProtocolConfig::Shadowsocks {
                method, password, ..
            } => {
                assert_eq!(method, "aes-256-gcm");
                assert_eq!(password, "p@ss");
            }
            _ => panic!(),
        }
    }

    #[test]
    fn parse_ss_base64() {
        let inner = "chacha20-ietf-poly1305:pwd@1.2.3.4:1234";
        let b64 = general_purpose::STANDARD.encode(inner);
        let node = parse_uri_line(&format!("ss://{b64}#node1")).unwrap();
        assert_eq!(node.server, "1.2.3.4");
        assert_eq!(node.port, 1234);
    }

    #[test]
    fn parse_ss_sip002() {
        // SIP002: ss://base64(method:password)@host:port#name — the format
        // produced by Shadowrocket/v2rayN/Clash share links.
        let userinfo = general_purpose::STANDARD.encode("aes-256-gcm:p@ssw0rd");
        let node = parse_uri_line(&format!("ss://{userinfo}@example.com:8388#SIP002")).unwrap();
        assert_eq!(node.protocol, Protocol::Shadowsocks);
        assert_eq!(node.server, "example.com");
        assert_eq!(node.port, 8388);
        assert_eq!(node.name, "SIP002");
        match node.config {
            ProtocolConfig::Shadowsocks {
                method, password, ..
            } => {
                assert_eq!(method, "aes-256-gcm");
                assert_eq!(password, "p@ssw0rd");
            }
            _ => panic!(),
        }
    }

    #[test]
    fn parse_vmess_json() {
        let json = r#"{"v":"2","ps":"VM-1","add":"vm.example.com","port":"443","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"ws","type":"none","host":"cdn.example.com","path":"/ray","tls":"tls","sni":"cdn.example.com"}"#;
        let b64 = general_purpose::STANDARD.encode(json);
        let node = parse_uri_line(&format!("vmess://{b64}")).unwrap();
        assert_eq!(node.name, "VM-1");
        assert_eq!(node.protocol, Protocol::Vmess);
        assert!(node.tls.as_ref().unwrap().enabled);
        assert!(matches!(node.transport, Some(Transport::Ws { .. })));
    }

    #[test]
    fn parse_vless_reality() {
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.microsoft.com&fp=chrome&pbk=pubkey&sid=abcd&type=tcp#VL-Reality";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(node.name, "VL-Reality");
        assert_eq!(
            node.tls.as_ref().unwrap().reality_public_key.as_deref(),
            Some("pubkey")
        );
        match node.config {
            ProtocolConfig::Vless { flow, .. } => {
                assert_eq!(flow.as_deref(), Some("xtls-rprx-vision"));
            }
            _ => panic!(),
        }
    }

    #[test]
    fn parse_trojan() {
        let uri = "trojan://secret@tj.example.com:443?sni=tj.example.com#TJ";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(node.protocol, Protocol::Trojan);
        assert_eq!(node.name, "TJ");
    }

    #[test]
    fn parse_trojan_grpc_service_name_snake_case() {
        // Some generators emit service_name instead of serviceName; both
        // must resolve to a non-empty grpc service name.
        let uri =
            "trojan://secret@tj.example.com:443?type=grpc&service_name=my-service&sni=tj.example.com#TJ-GRPC";
        let node = parse_uri_line(uri).unwrap();
        match node.transport {
            Some(Transport::Grpc { service_name }) => {
                assert_eq!(service_name.as_deref(), Some("my-service"));
            }
            other => panic!("expected grpc transport, got {other:?}"),
        }
    }

    #[test]
    fn vless_xhttp_link_parses_and_unknown_type_rejected() {
        // type=xhttp used to silently become Transport::Tcp — the node parsed
        // fine and then could never connect. It is representable now (Xray
        // serves it via multi-core delegation).
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&sni=cdn.example.com&type=xhttp&path=%2Fupload&mode=stream-up#VL-XHTTP";
        let node = parse_uri_line(uri).unwrap();
        match node.transport {
            Some(Transport::Xhttp {
                path,
                host,
                mode,
                extra,
            }) => {
                assert_eq!(path.as_deref(), Some("/upload"));
                // No host param in this link (sni ≠ transport host).
                assert_eq!(host, None);
                assert_eq!(mode.as_deref(), Some("stream-up"));
                assert_eq!(extra, None);
            }
            other => panic!("expected xhttp transport, got {other:?}"),
        }

        // Unknown transports must be an explicit error, never a Tcp downgrade.
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?type=kcp#VL-KCP";
        let err = parse_uri_line(uri).unwrap_err();
        assert!(err.contains("unsupported transport: kcp"), "got: {err}");

        // httpupgrade is representable — must parse, not degrade.
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&type=httpupgrade&path=%2Fup&host=cdn.example.com#VL-UP";
        let node = parse_uri_line(uri).unwrap();
        assert!(matches!(
            node.transport,
            Some(Transport::HttpUpgrade { .. })
        ));
    }

    #[test]
    fn xhttp_share_export_preserves_transport_mode() {
        let vless = parse_uri_line(
            "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&type=xhttp&path=%2Fupload&host=cdn.example.com&mode=stream-up#VL-XHTTP",
        )
        .unwrap();
        let vless_exported = serialize_share_uri(&vless).unwrap();
        let vless_restored = parse_uri_line(&vless_exported).unwrap();
        assert_eq!(
            vless_restored.transport, vless.transport,
            "{vless_exported}"
        );

        let vmess_json = r#"{"v":"2","ps":"VM-XHTTP","add":"vm.example.com","port":"443","id":"11111111-1111-1111-1111-111111111111","aid":"0","net":"xhttp","type":"none","host":"cdn.example.com","path":"/upload","mode":"stream-up","tls":"tls"}"#;
        let vmess = parse_uri_line(&format!(
            "vmess://{}",
            general_purpose::STANDARD.encode(vmess_json),
        ))
        .unwrap();
        let vmess_exported = serialize_share_uri(&vmess).unwrap();
        let vmess_restored = parse_uri_line(&vmess_exported).unwrap();
        assert_eq!(
            vmess_restored.transport, vmess.transport,
            "{vmess_exported}"
        );
    }

    #[test]
    fn vless_xhttp_extra_decodes_from_share_link() {
        // v2rayN/XHTTP convention: `extra=` carries base64url-encoded JSON
        // tunables (xhttpSettings.extra). It must decode into the model;
        // raw JSON and garbage must never poison the stored node.
        let b64 = general_purpose::URL_SAFE_NO_PAD
            .encode(r#"{"xPaddingBytes":"100-1000","noGRPCHeader":true}"#);
        let uri = format!("vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&type=xhttp&path=%2Fup&extra={b64}#VL-EXTRA");
        let node = parse_uri_line(&uri).unwrap();
        let shared = serialize_share_uri(&node).unwrap();
        assert_eq!(parse_uri_line(&shared).unwrap().transport, node.transport);
        let draft = crate::subscription::node_to_draft(&node);
        assert_eq!(
            crate::subscription::draft_to_node(&draft, None)
                .unwrap()
                .transport,
            node.transport
        );
        match node.transport {
            Some(Transport::Xhttp { extra, .. }) => {
                let v: serde_json::Value = serde_json::from_str(extra.as_deref().unwrap()).unwrap();
                assert_eq!(v["xPaddingBytes"], "100-1000");
                assert_eq!(v["noGRPCHeader"], true);
            }
            other => panic!("expected xhttp transport, got {other:?}"),
        }

        // Raw JSON object is accepted too (some panels don't base64 it).
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&type=xhttp&path=%2Fup&extra=%7B%22scMaxBufferedPosts%22%3A16%7D#VL-EXTRA2";
        let node = parse_uri_line(uri).unwrap();
        match node.transport {
            Some(Transport::Xhttp { extra, .. }) => {
                assert!(extra.as_deref().unwrap().contains("scMaxBufferedPosts"));
            }
            other => panic!("expected xhttp transport, got {other:?}"),
        }

        // Garbage never becomes extra — Xray refuses the whole config over a
        // bad `extra`, so it must be dropped at parse time.
        let uri = "vless://22222222-2222-2222-2222-222222222222@vl.example.com:443?encryption=none&security=tls&type=xhttp&path=%2Fup&extra=not-json-at-all#VL-BAD";
        let node = parse_uri_line(uri).unwrap();
        match node.transport {
            Some(Transport::Xhttp { extra, .. }) => assert_eq!(extra, None),
            other => panic!("expected xhttp transport, got {other:?}"),
        }
    }

    #[test]
    fn parse_hy2() {
        let uri = "hysteria2://pwd@hy2.example.com:443?sni=hy2.example.com&insecure=1#HY2";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(node.protocol, Protocol::Hysteria2);
        assert_eq!(node.name, "HY2");
    }

    #[test]
    fn parse_hy2_bandwidth_and_alpn() {
        // up/down/alpn used to be silently dropped even though they were
        // present in the query string and the domain types support them.
        let uri = "hysteria2://pass@hy2.example.com:443?up=100&down=500&alpn=h3&sni=hy2.example.com#HY2-BW";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(
            node.tls.as_ref().and_then(|t| t.alpn.clone()),
            Some(vec!["h3".to_string()])
        );
        match node.config {
            ProtocolConfig::Hysteria2 {
                up_mbps, down_mbps, ..
            } => {
                assert_eq!(up_mbps, Some(100));
                assert_eq!(down_mbps, Some(500));
            }
            _ => panic!("expected Hysteria2 config"),
        }
    }

    #[test]
    fn parse_anytls() {
        let uri = "anytls://E98E62DE-B54D-04BA-4ADE-913F610F8EE6@sdfaxxfw.s4b4.com:40001?insecure=1&sni=ac9b90d0.sdsarsdg.xin#CN|香港|负载均衡";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(node.protocol, Protocol::AnyTls);
        assert_eq!(node.server, "sdfaxxfw.s4b4.com");
        assert_eq!(node.port, 40001);
        assert_eq!(node.name, "CN|香港|负载均衡");
        let tls = node.tls.as_ref().unwrap();
        assert!(tls.enabled);
        assert_eq!(tls.insecure, Some(true));
        assert_eq!(tls.server_name.as_deref(), Some("ac9b90d0.sdsarsdg.xin"));
        match node.config {
            ProtocolConfig::AnyTls { password } => {
                assert_eq!(password, "E98E62DE-B54D-04BA-4ADE-913F610F8EE6");
            }
            _ => panic!("expected AnyTls config"),
        }
    }

    #[test]
    fn parse_snell() {
        let uri = "snell://mypsk@sn.example.com:44046?version=4&obfs=http&obfs-host=bing.com#SN-HK";
        let node = parse_uri_line(uri).unwrap();
        assert_eq!(node.protocol, Protocol::Snell);
        assert_eq!(node.server, "sn.example.com");
        assert_eq!(node.port, 44046);
        assert_eq!(node.name, "SN-HK");
        match node.config {
            ProtocolConfig::Snell {
                psk,
                version,
                obfs_mode,
                obfs_host,
                ..
            } => {
                assert_eq!(psk, "mypsk");
                assert_eq!(version, 4);
                assert_eq!(obfs_mode.as_deref(), Some("http"));
                assert_eq!(obfs_host.as_deref(), Some("bing.com"));
            }
            _ => panic!("expected Snell config"),
        }
    }

    #[test]
    fn http_default_ports_survive_url_normalization_and_share_roundtrip() {
        for (uri, expected) in [
            ("http://proxy.example", 80),
            ("http://proxy.example:80", 80),
            ("https://proxy.example", 443),
            ("https://proxy.example:443", 443),
            ("https://proxy.example:8443", 8443),
        ] {
            let node = parse_uri_line(uri).unwrap();
            assert_eq!(node.port, expected);
            let shared = serialize_share_uri(&node).unwrap();
            let restored = parse_uri_line(&shared).unwrap();
            assert_eq!(restored.port, expected);
            assert_eq!(restored.tls, node.tls);
        }
    }

    #[test]
    fn parse_http_proxy() {
        let node = parse_uri_line("https://user:pass@proxy.example:8443#HTTPS").unwrap();
        assert_eq!(node.protocol, Protocol::Http);
        assert!(node.tls.as_ref().is_some_and(|t| t.enabled));
        assert!(matches!(
            node.config,
            ProtocolConfig::Http {
                username: Some(_),
                password: Some(_),
                ..
            }
        ));
    }

    #[test]
    fn parse_hysteria_v1() {
        let node = parse_uri_line(
            "hysteria://secret@hy.example:443?upmbps=20&downmbps=100&sni=hy.example#HY",
        )
        .unwrap();
        assert_eq!(node.protocol, Protocol::Hysteria);
        assert!(matches!(
            node.config,
            ProtocolConfig::Hysteria {
                up_mbps: Some(20),
                down_mbps: Some(100),
                ..
            }
        ));
    }

    #[test]
    fn parse_naive_proxy() {
        let node = parse_uri_line("naive+https://user:pass@naive.example:443#Naive").unwrap();
        assert_eq!(node.protocol, Protocol::Naive);
    }
}
