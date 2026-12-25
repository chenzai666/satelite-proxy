use crate::domain::{
    build_builtin_remote_set, build_user_rule_preset, builtin_remote_spec, default_rules,
    is_builtin_remote_id, is_factory_set_id, sanitize_rules, AppSettings, DnsAction,
    DnsRuleSetKind, DnsSettings, DomainMatcher, ProxyNode, Rule, RuleSet, RuleSetDnsStrategy,
    RuleSetOwnership, RuleSetStrategy, RuleSetSummary, RuleTarget, RuleType, Subscription,
    BUILTIN_REMOTE_RULE_SETS, BUILTIN_SET_ID, BUILTIN_SET_NAME, GENERAL_SET_ID, GENERAL_SET_NAME,
    LEGACY_BUILTIN_REMOTE_IDS, USER_RULE_PRESET_SPECS,
};
use crate::error::{AppError, AppResult};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const STORE_BACKUP_NAME: &str = "store.backup.json";
const MAX_CORRUPT_SNAPSHOTS: usize = 3;
const LEGACY_QUIC_PING_ERROR: &str =
    "QUIC-only protocol: no TCP port to ping — use the real-latency test with the core running";
const LEGACY_NO_CORE_ERROR: &str = "core not running: start the proxy to test this protocol";

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct AppStore {
    #[serde(default)]
    pub schema_version: u32,
    #[serde(default)]
    pub subscriptions: Vec<Subscription>,
    #[serde(default)]
    pub nodes: Vec<StoredNode>,
    #[serde(default)]
    pub settings: AppSettings,
    /// DNS module (docs/dns.md).
    #[serde(default)]
    pub dns: DnsSettings,
    /// Legacy flat rules (migrated into a user rule set once).
    #[serde(default)]
    pub rules: Vec<Rule>,
    #[serde(default)]
    pub rule_sets: Vec<RuleSet>,
    /// Reusable node pools and named multi-hop chains. They are stored
    /// separately from rule sets so a chain can be edited without touching
    /// subscription data.
    #[serde(default)]
    pub pools: Vec<crate::domain::NodePool>,
    #[serde(default)]
    pub chains: Vec<crate::domain::ProxyChain>,
    /// Legacy single-active field; migrated into `RuleSet.enabled`.
    #[serde(default)]
    pub active_rule_set_id: Option<String>,
    /// User-assigned node names, keyed by `identity|parsed-name`.
    #[serde(default)]
    pub node_aliases: std::collections::BTreeMap<String, String>,
    /// User-edited node definitions, keyed by `subscription-id|source-node-id`.
    /// The source id stays stable across ordinary subscription refreshes, so
    /// local edits can be reapplied without modifying the remote subscription.
    #[serde(default)]
    pub node_overrides: std::collections::BTreeMap<String, ProxyNode>,
    /// Source before local editing, for field-wise three-way refresh merges.
    /// Old overrides without a base remain authoritative (never guess edits).
    #[serde(default)]
    pub node_override_bases: std::collections::BTreeMap<String, ProxyNode>,
    /// Legacy deletion markers, keyed by `subscription-id|source-node-id`.
    /// Cleared for a profile when it is refreshed; new deletions only remove
    /// the current stored entry and never hide future subscription nodes.
    #[serde(default)]
    pub deleted_node_ids: std::collections::BTreeSet<String>,
    /// User-favorited node ids. Keyed by `ProxyNode.id` (a content hash of
    /// server/port/protocol/credentials — stable across renames and
    /// resubscribes, see `ProxyNode::compute_id`). Garbage-collected
    /// whenever the node set shrinks (`remove_subscription`,
    /// `upsert_subscription`) so a favorite that can no longer be matched
    /// to any node (ip/port/credential changed, or the subscription/node is
    /// gone) doesn't linger forever.
    #[serde(default)]
    pub favorite_nodes: std::collections::BTreeSet<String>,
    #[serde(default)]
    pub node_order: Vec<String>,
    #[serde(default)]
    pub mihomo_group_order: Vec<String>,
    #[serde(default)]
    pub mihomo_template: crate::domain::MihomoTemplate,
    /// Explicit opt-in: existing subscriptions keep their source policy.
    #[serde(default)]
    pub mihomo_template_subscriptions: std::collections::BTreeSet<String>,
    /// Locally appended nodes, keyed by subscription-id|node-id; kept on refresh.
    #[serde(default)]
    pub appended_node_ids: std::collections::BTreeSet<String>,
    /// Last effective selection per profile; ids remain stable across local renames.
    #[serde(default)]
    pub selected_nodes_by_subscription: std::collections::BTreeMap<String, String>,
    /// Items this build could not parse. Kept so save() writes them back
    /// instead of dropping newer-schema data.
    #[serde(skip)]
    retained_subscriptions: Vec<Value>,
    #[serde(skip)]
    retained_nodes: Vec<Value>,
    #[serde(skip)]
    retained_rules: Vec<Value>,
    #[serde(skip)]
    retained_rule_sets: Vec<Value>,
    #[serde(skip)]
    retained_pools: Vec<Value>,
    #[serde(skip)]
    retained_chains: Vec<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredNode {
    pub subscription_id: String,
    #[serde(flatten)]
    pub node: ProxyNode,
    /// `clash_api` and the isolated `*_http` probes measure the proxy path;
    /// `tcp` only measures direct reachability and cannot replace them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latency_method: Option<String>,
    /// Only the current probe's sanitized failure, never a previous result.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub latency_error: Option<String>,
}

impl AppStore {
    pub fn ordered_nodes(&self) -> Vec<&StoredNode> {
        let ranks: std::collections::HashMap<&str, usize> = self
            .node_order
            .iter()
            .enumerate()
            .map(|(i, id)| (id.as_str(), i))
            .collect();
        let mut nodes: Vec<_> = self.nodes.iter().collect();
        nodes.sort_by_key(|n| ranks.get(n.node.id.as_str()).copied().unwrap_or(usize::MAX));
        nodes
    }

    pub fn load(path: &Path, resource_dir: Option<&Path>) -> AppResult<Self> {
        let (mut store, source_raw) = Self::load_with_recovery(path, resource_dir)?;
        let schema_before = store.schema_version;
        store.settings.migrate_auto_select();
        store.settings.migrate_capture_mode();
        store.dns.ensure_rule_sets();
        store.migrate_unified_rule_sets();
        store.ensure_rule_sets();
        store.migrate_redundant_general_rule_set();
        store.migrate_remote_update_policy();
        store.migrate_plain_set_rule_targets();
        store.migrate_builtin_remote_rule_sets();
        store.migrate_remove_general_rule_set();
        store.migrate_system_rule_set_ids();
        store.migrate_user_rule_presets();
        store.migrate_file_sources_to_copied_text();
        store.ensure_subscription_enable_policy();
        if let Some(app_data) = path.parent().and_then(Path::parent) {
            crate::install_storage::rebase_rule_cache_paths(app_data, &mut store);
        }
        let rewritten =
            ProxyNode::ensure_unique_ids(store.nodes.iter_mut().map(|item| &mut item.node));
        if rewritten > 0 {
            crate::app_log::warn(
                "storage",
                format!("检测到 {rewritten} 个重复节点标识，已自动修复以避免内核 tag 冲突"),
            );
        }
        if schema_before < 5 && source_raw.is_some() {
            let backup = path.with_file_name("store.pre-v5.backup.json");
            if !backup.exists() {
                let _ = fs::write(backup, source_raw.as_deref().unwrap_or_default());
            }
        }
        if schema_before < 6 && source_raw.is_some() {
            let backup = path.with_file_name("store.pre-v6.backup.json");
            if !backup.exists() {
                let _ = fs::write(backup, source_raw.as_deref().unwrap_or_default());
            }
        }
        if schema_before < 7 && source_raw.is_some() {
            let backup = path.with_file_name("store.pre-v7.backup.json");
            if !backup.exists() {
                let _ = fs::write(backup, source_raw.as_deref().unwrap_or_default());
            }
        }
        if schema_before < 8 && source_raw.is_some() {
            let backup = path.with_file_name("store.pre-v8.backup.json");
            if !backup.exists() {
                let _ = fs::write(backup, source_raw.as_deref().unwrap_or_default());
            }
        }
        if schema_before < 9 && source_raw.is_some() {
            let backup = path.with_file_name("store.pre-v9.backup.json");
            if !backup.exists() {
                let _ = fs::write(backup, source_raw.as_deref().unwrap_or_default());
            }
        }
        // Persist migrations (new rule files) so they survive read-only sessions.
        let _ = store.save(path);
        Ok(store)
    }

    fn load_with_recovery(
        path: &Path,
        resource_dir: Option<&Path>,
    ) -> AppResult<(Self, Option<String>)> {
        match fs::read_to_string(path) {
            Ok(raw) => match parse_store(&raw) {
                Ok(store) => {
                    if store.subscriptions.is_empty() {
                        if let Some((richer, snapshot_raw, origin)) = load_richer_snapshot(path, 0)
                        {
                            crate::app_log::warn(
                                "storage",
                                format!(
                                    "store.json had no profiles; restored {} subscriptions from {}",
                                    richer.subscriptions.len(),
                                    origin.display()
                                ),
                            );
                            return Ok((richer, Some(snapshot_raw)));
                        }
                    }
                    Ok((store, Some(raw)))
                }
                Err(primary_error) => {
                    quarantine_corrupt_store(path, &raw)?;
                    if let Some((store, snapshot_raw, origin)) = load_valid_snapshot(path) {
                        crate::app_log::warn(
                            "storage",
                            format!(
                                "store.json was invalid ({primary_error}); restored {}",
                                origin.display()
                            ),
                        );
                        Ok((store, Some(snapshot_raw)))
                    } else {
                        crate::app_log::error(
                            "storage",
                            format!(
                                "store.json was invalid ({primary_error}) and no valid backup was available; starting with defaults"
                            ),
                        );
                        Ok((Self::with_builtin_sets(resource_dir), None))
                    }
                }
            },
            Err(error) if error.kind() == ErrorKind::NotFound => {
                if let Some((store, snapshot_raw, origin)) = load_valid_snapshot(path) {
                    crate::app_log::warn(
                        "storage",
                        format!("store.json was missing; restored {}", origin.display()),
                    );
                    Ok((store, Some(snapshot_raw)))
                } else {
                    Ok((Self::with_builtin_sets(resource_dir), None))
                }
            }
            Err(error) => Err(error.into()),
        }
    }

    fn with_builtin_sets(_resource_dir: Option<&Path>) -> Self {
        let mut s = Self::default();
        s.dns.ensure_rule_sets();
        s.migrate_unified_rule_sets();
        s.ensure_rule_sets();
        s.migrate_redundant_general_rule_set();
        s.migrate_remote_update_policy();
        s
    }

    /// Ensure the rule-set bookkeeping migrations (legacy renames, general
    /// dedup, flat-rule funnel, enabled fallback). Factory content is never
    /// loaded from disk here — see the comment inside.
    pub fn ensure_rule_sets(&mut self) {
        // Migrate old id `builtin-shadowrocket` → `builtin-ruleset`
        const OLD_BUILTIN_ID: &str = "builtin-shadowrocket";
        if let Some(set) = self.rule_sets.iter_mut().find(|s| s.id == OLD_BUILTIN_ID) {
            set.id = BUILTIN_SET_ID.into();
            set.name = BUILTIN_SET_NAME.into();
            set.builtin = true;
        }
        if self.active_rule_set_id.as_deref() == Some(OLD_BUILTIN_ID) {
            self.active_rule_set_id = Some(BUILTIN_SET_ID.into());
        }

        // Rename migrated-legacy / 自定义 → 通用规则 (before factory insert)
        for set in self.rule_sets.iter_mut() {
            if set.id == "migrated-legacy" || set.name == "我的规则（迁移）" || set.name == "自定义"
            {
                set.id = GENERAL_SET_ID.into();
                set.name = GENERAL_SET_NAME.into();
                set.builtin = false;
            }
        }
        let mut seen_general = false;
        self.rule_sets.retain(|s| {
            if s.id == GENERAL_SET_ID {
                if seen_general {
                    return false;
                }
                seen_general = true;
                // general is factory but not "builtin" label
            }
            true
        });
        if let Some(g) = self.rule_sets.iter_mut().find(|s| s.id == GENERAL_SET_ID) {
            g.builtin = false;
            g.name = GENERAL_SET_NAME.into();
        }

        // Factory content is no longer loaded from disk at all (stale
        // `resources/rules/*.list` copies in dev/packaged builds used to
        // resurrect deleted legacy sets on every restart). The bundled
        // `system-*` remote sets are inserted by migrations only.

        // Migrate legacy flat rules → 通用规则
        let legacy = sanitize_rules(&self.rules);
        if !legacy.is_empty() {
            if let Some(set) = self.rule_sets.iter_mut().find(|s| s.id == GENERAL_SET_ID) {
                if set.rules.is_empty() {
                    set.rules = legacy;
                } else {
                    set.rules.extend(legacy);
                }
            } else {
                self.rule_sets.push(RuleSet {
                    id: GENERAL_SET_ID.into(),
                    name: GENERAL_SET_NAME.into(),
                    builtin: false,
                    enabled: true,
                    ownership: RuleSetOwnership::User,
                    strategy: RuleSetStrategy::Smart,
                    node_id: None,
                    node_name: None,
                    node_ids: Vec::new(),
                    smart_include: Vec::new(),
                    smart_exclude: Vec::new(),
                    chain_id: None,
                    chain_name: None,
                    subscription_id: None,
                    subscription_name: None,
                    dns_strategy: RuleSetDnsStrategy::Remote,
                    remote: None,
                    dns_rules: Vec::new(),
                    rules: legacy,
                });
            }
            self.rules.clear();
        }

        // Migrate single active_rule_set_id → RuleSet.enabled (multi)
        if let Some(id) = self.active_rule_set_id.take() {
            let any_enabled = self.rule_sets.iter().any(|s| s.enabled);
            if !any_enabled {
                for s in self.rule_sets.iter_mut() {
                    s.enabled = s.id == id || is_factory_set_id(&s.id);
                }
            } else if let Some(s) = self.rule_sets.iter_mut().find(|s| s.id == id) {
                s.enabled = true;
            }
        }

        // If nothing enabled, enable all factory sets
        if !self.rule_sets.iter().any(|s| s.enabled) {
            for s in self.rule_sets.iter_mut() {
                if is_factory_set_id(&s.id) {
                    s.enabled = true;
                }
            }
        }
    }

    /// Upgrade rule sets to the unified route + DNS policy model.
    pub fn migrate_unified_rule_sets(&mut self) {
        const VERSION: u32 = 3;
        if self.schema_version >= VERSION {
            return;
        }

        if self.schema_version < 2 {
            for set in &mut self.rule_sets {
                if set.id == "builtin-shadowrocket" {
                    set.id = BUILTIN_SET_ID.into();
                    set.name = BUILTIN_SET_NAME.into();
                    set.builtin = true;
                }
                if set.id == "migrated-legacy"
                    || set.name == "我的规则（迁移）"
                    || set.name == "自定义"
                {
                    set.id = GENERAL_SET_ID.into();
                    set.name = GENERAL_SET_NAME.into();
                }
            }

            let legacy = sanitize_rules(&self.rules);
            if !legacy.is_empty() {
                if let Some(general) = self
                    .rule_sets
                    .iter_mut()
                    .find(|set| set.id == GENERAL_SET_ID)
                {
                    general.rules.extend(legacy);
                } else {
                    let mut general = RuleSet::new_user(GENERAL_SET_NAME, legacy);
                    general.id = GENERAL_SET_ID.into();
                    self.rule_sets.push(general);
                }
                self.rules.clear();
            }

            let mut migrated = Vec::new();
            for mut set in std::mem::take(&mut self.rule_sets) {
                set.ownership = if set.builtin || is_factory_set_id(&set.id) {
                    RuleSetOwnership::Builtin
                } else {
                    RuleSetOwnership::User
                };
                if set.remote.is_some() {
                    if let Some(remote) = &set.remote {
                        set.strategy = RuleSetStrategy::from_target(remote.target);
                    }
                    migrated.push(set);
                    continue;
                }

                let mut buckets: Vec<(&'static str, Vec<Rule>)> = Vec::new();
                for rule in std::mem::take(&mut set.rules) {
                    let key = match rule.target {
                        RuleTarget::Proxy => "proxy",
                        RuleTarget::Direct => "direct",
                        RuleTarget::Block => "block",
                        RuleTarget::Node
                        | RuleTarget::Smart
                        | RuleTarget::Chain
                        | RuleTarget::Subscription => "smart",
                    };
                    if let Some((_, rules)) = buckets.iter_mut().find(|(bucket, _)| *bucket == key)
                    {
                        rules.push(rule);
                    } else {
                        buckets.push((key, vec![rule]));
                    }
                }
                if buckets.is_empty() {
                    migrated.push(set);
                    continue;
                }
                let mixed = buckets.len() > 1;
                for (key, rules) in buckets {
                    let mut sibling = set.clone();
                    sibling.rules = rules;
                    sibling.strategy = match key {
                        "proxy" => RuleSetStrategy::Proxy,
                        "direct" => RuleSetStrategy::Direct,
                        "block" => RuleSetStrategy::Block,
                        _ => RuleSetStrategy::Smart,
                    };
                    if mixed && !(set.id == GENERAL_SET_ID && key == "direct") {
                        let suffix = match sibling.strategy {
                            RuleSetStrategy::Proxy => "代理",
                            RuleSetStrategy::Direct => "直连",
                            RuleSetStrategy::Block => "拦截",
                            // Legacy v2 data never carries Node/Filter; the
                            // arm only keeps the match exhaustive.
                            _ => "智能",
                        };
                        sibling.id = format!("{}-{key}", set.id);
                        sibling.name = format!("{} · {suffix}", set.name);
                    }
                    migrated.push(sibling);
                }
            }

            for dns_set in self
                .dns
                .rule_sets
                .iter()
                .filter(|set| set.kind == DnsRuleSetKind::Dns)
            {
                let mut buckets: Vec<(&'static str, Vec<_>)> = Vec::new();
                for rule in &dns_set.dns_rules {
                    let key = match rule.action {
                        DnsAction::Local => "direct",
                        DnsAction::Remote => "proxy",
                        DnsAction::Domestic => "smart",
                        DnsAction::Block => "block",
                    };
                    if let Some((_, rules)) = buckets.iter_mut().find(|(bucket, _)| *bucket == key)
                    {
                        rules.push(rule.clone());
                    } else {
                        buckets.push((key, vec![rule.clone()]));
                    }
                }
                for (key, dns_rules) in buckets {
                    let strategy = match key {
                        "direct" => RuleSetStrategy::Direct,
                        "proxy" => RuleSetStrategy::Proxy,
                        "block" => RuleSetStrategy::Block,
                        _ => RuleSetStrategy::Smart,
                    };
                    let suffix = match strategy {
                        RuleSetStrategy::Direct => "直连",
                        RuleSetStrategy::Proxy => "代理",
                        _ => "智能",
                    };
                    migrated.push(RuleSet {
                        id: format!("dns-{}-{key}", dns_set.id),
                        name: format!("{} · {suffix}", dns_set.name),
                        builtin: dns_set.builtin,
                        enabled: dns_set.enabled,
                        ownership: if dns_set.builtin {
                            RuleSetOwnership::Builtin
                        } else {
                            RuleSetOwnership::User
                        },
                        strategy,
                        node_id: None,
                        node_name: None,
                        node_ids: Vec::new(),
                        smart_include: Vec::new(),
                        smart_exclude: Vec::new(),
                        chain_id: None,
                        chain_name: None,
                        subscription_id: None,
                        subscription_name: None,
                        dns_strategy: match key {
                            "direct" => RuleSetDnsStrategy::Local,
                            "smart" => RuleSetDnsStrategy::Domestic,
                            _ => RuleSetDnsStrategy::Remote,
                        },
                        remote: None,
                        dns_rules,
                        rules: Vec::new(),
                    });
                }
            }

            self.rule_sets = migrated;
            self.dns.unified_rules = true;
            self.dns
                .rule_sets
                .retain(|set| set.kind == DnsRuleSetKind::Hosts);
            self.dns.ensure_rule_sets();
            self.schema_version = 2;
        }

        // v3: one matcher list is shared by route and DNS. v2 briefly stored
        // DNS matchers separately; fold those entries back without losing data.
        if self.schema_version < 3 {
            for set in &mut self.rule_sets {
                set.dns_strategy = set
                    .dns_rules
                    .first()
                    .map(|rule| match rule.action {
                        DnsAction::Local => RuleSetDnsStrategy::Local,
                        DnsAction::Domestic => RuleSetDnsStrategy::Domestic,
                        DnsAction::Remote | DnsAction::Block => RuleSetDnsStrategy::Remote,
                    })
                    .unwrap_or_else(|| match set.strategy {
                        RuleSetStrategy::Direct => RuleSetDnsStrategy::Local,
                        // Legacy v2 data predates Node/Filter; group them with
                        // the proxy-like strategies for DNS pairing.
                        RuleSetStrategy::Proxy
                        | RuleSetStrategy::Block
                        | RuleSetStrategy::Node
                        | RuleSetStrategy::Filter
                        | RuleSetStrategy::Chain
                        | RuleSetStrategy::Subscription
                        | RuleSetStrategy::Smart => RuleSetDnsStrategy::Remote,
                    });

                let dns_rules = std::mem::take(&mut set.dns_rules);
                let mut next_ord = set.rules.iter().map(|rule| rule.ord).max().unwrap_or(0) + 10;
                for dns_rule in dns_rules {
                    let rule_type = match dns_rule.matcher {
                        DomainMatcher::Domain => RuleType::Domain,
                        DomainMatcher::DomainSuffix => RuleType::DomainSuffix,
                        DomainMatcher::DomainKeyword => RuleType::DomainKeyword,
                    };
                    if set.rules.iter().any(|rule| {
                        rule.rule_type == rule_type
                            && rule.payload.eq_ignore_ascii_case(&dns_rule.payload)
                    }) {
                        continue;
                    }
                    set.rules.push(Rule {
                        id: dns_rule.id,
                        ord: next_ord,
                        rule_type,
                        payload: dns_rule.payload,
                        target: set.strategy.route_target().unwrap_or(RuleTarget::Direct),
                        enabled: dns_rule.enabled,
                        node_id: None,
                        node_name: None,
                        smart_include: Vec::new(),
                        smart_exclude: Vec::new(),
                        chain_id: None,
                        chain_name: None,
                        subscription_id: None,
                        subscription_name: None,
                    });
                    next_ord += 10;
                }
            }
            self.schema_version = VERSION;
        }
    }

    /// v4 removes the old factory "通用规则" because all seven entries are
    /// already present in the built-in direct set. Preserve edited copies as a
    /// normal user set; only the untouched factory payload is redundant.
    pub fn migrate_redundant_general_rule_set(&mut self) {
        const VERSION: u32 = 4;
        if self.schema_version >= VERSION {
            return;
        }

        if let Some(index) = self
            .rule_sets
            .iter()
            .position(|set| set.id == GENERAL_SET_ID)
        {
            if same_rules_ignoring_storage_fields(&self.rule_sets[index].rules, &default_rules()) {
                self.rule_sets.remove(index);
            } else {
                let set = &mut self.rule_sets[index];
                set.builtin = false;
                set.ownership = RuleSetOwnership::User;
            }
        }
        self.schema_version = VERSION;
    }

    /// v6: rule targets became per-rule under plain strategies (previously
    /// the set strategy always won). Normalize every non-smart local set to
    /// the semantics users observed so far — all rules retargeted to the set
    /// strategy — so the upgrade changes no routing. Per-rule choices made
    /// after the migration are kept (this runs once).
    pub fn migrate_plain_set_rule_targets(&mut self) {
        const VERSION: u32 = 6;
        if self.schema_version >= VERSION {
            return;
        }
        use crate::domain::{RuleSetStrategy, RuleTarget};
        for set in &mut self.rule_sets {
            if set.remote.is_some() || set.strategy == RuleSetStrategy::Smart {
                continue;
            }
            let target = match set.strategy {
                RuleSetStrategy::Direct => RuleTarget::Direct,
                RuleSetStrategy::Block => RuleTarget::Block,
                RuleSetStrategy::Chain => RuleTarget::Chain,
                _ => RuleTarget::Proxy,
            };
            for rule in &mut set.rules {
                rule.target = target.clone();
            }
        }
        self.schema_version = VERSION;
    }

    /// v5: remote updates used to run hourly without an explicit user choice.
    /// Upgrade existing remote sets to opt-in scheduling; newly created sets
    /// persist the user's selected interval and are already on schema v5.
    pub fn migrate_remote_update_policy(&mut self) {
        const VERSION: u32 = 5;
        if self.schema_version >= VERSION {
            return;
        }
        for set in &mut self.rule_sets {
            if let Some(remote) = set.remote.as_mut() {
                remote.update_interval = "disabled".into();
            }
        }
        self.schema_version = VERSION;
    }

    /// v7: the factory rule sets became the three bundled remote rule sets
    /// (geo cn / geoip cn / geolocation-!cn). Insert any missing one at the
    /// front in match-priority order. Runs once — afterwards deleting a
    /// builtin remote set sticks until Reset restores it. Legacy `builtin-*`
    /// list sets (e.g. `builtin-ruleset`) are deliberately left untouched:
    /// still recognized, deletable, never resurrected by Reset.
    pub fn migrate_builtin_remote_rule_sets(&mut self) {
        const VERSION: u32 = 7;
        if self.schema_version >= VERSION {
            return;
        }
        let mut insert_at = 0;
        for spec in BUILTIN_REMOTE_RULE_SETS.iter() {
            if self.rule_sets.iter().any(|set| set.id == spec.id) {
                continue;
            }
            self.rule_sets
                .insert(insert_at, build_builtin_remote_set(spec));
            insert_at += 1;
        }
        self.schema_version = VERSION;
    }

    /// v8: the 通用规则 set is gone — LAN/localhost bypass became a routing
    /// setting (`AppSettings::bypass_lan`) and the builtin remote rule sets
    /// cover geo routing. Remove any remaining general set (including
    /// user-edited copies preserved by v4) and legacy flat rule leftovers.
    pub fn migrate_remove_general_rule_set(&mut self) {
        const VERSION: u32 = 8;
        if self.schema_version >= VERSION {
            return;
        }
        self.rule_sets.retain(|set| set.id != GENERAL_SET_ID);
        self.rules.clear();
        self.schema_version = VERSION;
    }

    /// v9: the bundled remote rule sets moved to the `system-` id prefix so
    /// legacy `builtin-*` list sets can never be conflated with them, and
    /// those legacy sets are downgraded to plain user sets (no 内置 badge,
    /// plainly deletable). Runs once.
    pub fn migrate_system_rule_set_ids(&mut self) {
        const VERSION: u32 = 9;
        if self.schema_version >= VERSION {
            return;
        }
        for (old, new) in LEGACY_BUILTIN_REMOTE_IDS {
            let has_new = self.rule_sets.iter().any(|set| set.id == new);
            if !has_new {
                if let Some(set) = self.rule_sets.iter_mut().find(|set| set.id == old) {
                    set.id = new.to_string();
                    // The stable cache file is named after the id; drop the
                    // stale path so seeding re-copies under the new name.
                    if let Some(remote) = set.remote.as_mut() {
                        remote.local_path = None;
                    }
                }
            } else {
                // Both present (reset raced a rename): the legacy twin is a
                // duplicate and goes away.
                self.rule_sets.retain(|set| set.id != old);
            }
        }
        for set in self.rule_sets.iter_mut() {
            // After the rename above nothing owned by the app starts with
            // `builtin-` anymore; anything left is a legacy list set.
            if set.id.starts_with("builtin-") {
                set.builtin = false;
                set.ownership = RuleSetOwnership::User;
            }
        }
        self.schema_version = VERSION;
    }

    /// v10: import the enabled rules from the user's sub-converter preset as
    /// ordinary remote sets. They are placed before broad geo rules so AI,
    /// media, download and block decisions are not shadowed. This migration
    /// runs once; afterwards user edits and deletions are respected.
    pub fn migrate_user_rule_presets(&mut self) {
        const VERSION: u32 = 10;
        if self.schema_version >= VERSION {
            return;
        }
        let mut insert_at = 0;
        for spec in USER_RULE_PRESET_SPECS {
            if self.rule_sets.iter().any(|set| set.id == spec.id) {
                continue;
            }
            self.rule_sets
                .insert(insert_at, build_user_rule_preset(spec));
            insert_at += 1;
        }
        self.schema_version = VERSION;
    }

    /// v12: fold the proxy-server resolvers a Clash subscription declares
    /// (`dns.proxy-server-nameserver(-policy)` / `hosts`) into nodes stored
    /// before the parser read them (`ProxyNode::server_dns`). Every node of a
    /// private-domain airport was dead at dial time — each latency test a
    /// timeout — until a subscription refresh re-parsed it; this lands the
    /// fix on existing installs without one. `read_body` yields a
    /// subscription's stored raw document; without one the nodes wait for
    /// their next refresh. Returns whether the store changed (the schema
    /// bump alone counts, so it is persisted and never re-runs).
    pub fn migrate_subscription_server_dns(
        &mut self,
        read_body: impl Fn(&str) -> Option<String>,
    ) -> bool {
        const VERSION: u32 = 12;
        if self.schema_version >= VERSION {
            return false;
        }
        self.schema_version = VERSION;
        let targets: Vec<String> = self
            .subscriptions
            .iter()
            // Only Clash documents declare proxy-server resolvers.
            .filter(|sub| sub.format.as_deref() == Some("clash_yaml"))
            .map(|sub| sub.id.clone())
            .collect();
        let mut folded = 0;
        for id in targets {
            let Some(doc) =
                read_body(&id).and_then(|body| crate::subscription::extract_server_dns(&body))
            else {
                continue;
            };
            folded += doc.apply(
                self.nodes
                    .iter_mut()
                    .filter(|node| node.subscription_id == id)
                    .map(|node| &mut node.node),
            );
        }
        if folded > 0 {
            crate::app_log::info(
                "storage",
                format!("v12 迁移：{folded} 个节点已带上订阅声明的服务器解析器"),
            );
        }
        true
    }

    pub fn save(&self, path: &Path) -> AppResult<()> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let raw = serialize_store(self)
            .map_err(|e| AppError::Storage(format!("serialize store: {e}")))?;
        if let Ok(previous_raw) = fs::read_to_string(path) {
            if parse_store(&previous_raw).is_ok() {
                replace_file(&backup_path(path), previous_raw.as_bytes())?;
            }
        }
        replace_file(path, raw.as_bytes())?;
        Ok(())
    }

    pub fn upsert_subscription(
        &mut self,
        mut sub: Subscription,
        mut nodes: Vec<ProxyNode>,
    ) -> AppResult<()> {
        let id = sub.id.clone();
        let legacy_deletion_prefix = format!("{id}|");
        self.deleted_node_ids
            .retain(|key| !key.starts_with(&legacy_deletion_prefix));
        let old_order: Vec<_> = self
            .ordered_nodes()
            .into_iter()
            .map(|entry| (entry.subscription_id.clone(), entry.node.id.clone()))
            .collect();
        let insertion = self
            .nodes
            .iter()
            .position(|entry| entry.subscription_id == id)
            .unwrap_or(self.nodes.len());
        let mut appended: Vec<_> = self
            .ordered_nodes()
            .into_iter()
            .filter(|entry| {
                entry.subscription_id == id
                    && self
                        .appended_node_ids
                        .contains(&Self::node_override_key(&id, &entry.node.id))
            })
            .cloned()
            .collect();
        // 保留存量标识，避免升级/订阅改名使手选、规则引用和本地编辑失效。
        let mut previous: Vec<_> = self
            .nodes
            .iter()
            .filter(|entry| {
                entry.subscription_id == id
                    && !self
                        .appended_node_ids
                        .contains(&Self::node_override_key(&id, &entry.node.id))
            })
            .map(|entry| {
                let source = self
                    .node_override_bases
                    .get(&Self::node_override_key(&id, &entry.node.id))
                    .unwrap_or(&entry.node);
                PreviousSubscriptionNode {
                    id: entry.node.id.clone(),
                    instance: source.instance_key(),
                    identity: source.identity_key(),
                    name: subscription_match_key(source),
                }
            })
            .collect();
        // Name fallback is safe only when unique on BOTH sides, within this
        // profile and protocol/source. Appended clones are never candidates.
        let mut old_names = std::collections::HashMap::new();
        let mut new_names = std::collections::HashMap::new();
        let mut old_identities = std::collections::HashMap::new();
        let mut new_identities = std::collections::HashMap::new();
        for entry in &previous {
            *old_names.entry(entry.name.clone()).or_insert(0usize) += 1;
            *old_identities
                .entry(entry.identity.clone())
                .or_insert(0usize) += 1;
        }
        let source_names: Vec<_> = nodes.iter().map(subscription_match_key).collect();
        for name in &source_names {
            *new_names.entry(name.clone()).or_insert(0usize) += 1;
        }
        let source_instances: std::collections::HashSet<_> =
            nodes.iter().map(ProxyNode::instance_key).collect();
        for node in &nodes {
            *new_identities.entry(node.identity_key()).or_insert(0usize) += 1;
        }
        let reserved_ids: std::collections::HashSet<String> = previous
            .iter()
            .map(|entry| entry.id.chars().take(16).collect())
            .collect();
        let mut used: std::collections::HashSet<String> = self
            .nodes
            .iter()
            .filter(|entry| {
                entry.subscription_id != id
                    || self
                        .appended_node_ids
                        .contains(&Self::node_override_key(&id, &entry.node.id))
            })
            .map(|entry| entry.node.id.chars().take(16).collect())
            .collect();
        for (node, name) in nodes.iter_mut().zip(source_names) {
            use sha2::{Digest, Sha256};
            let instance = node.instance_key();
            let identity = node.identity_key();
            let reserved_for_other = |entry: &PreviousSubscriptionNode| {
                (entry.instance != instance && source_instances.contains(&entry.instance))
                    || (entry.name != name
                        && old_names.get(&entry.name) == Some(&1)
                        && new_names.get(&entry.name) == Some(&1))
            };
            let legacy = hex::encode(
                &Sha256::digest(
                    format!(
                        "{}|{}|{}|{}|{}",
                        id,
                        node.name,
                        node.server,
                        node.port,
                        node.protocol.as_str()
                    )
                    .as_bytes(),
                )[..16],
            );
            let found = previous
                .iter()
                .position(|entry| {
                    (entry.id == node.id || entry.id == legacy)
                        && (entry.instance == instance || !reserved_for_other(entry))
                })
                .or_else(|| previous.iter().position(|entry| entry.instance == instance))
                .or_else(|| {
                    if old_names.get(&name) != Some(&1) || new_names.get(&name) != Some(&1) {
                        return None;
                    }
                    previous.iter().position(|entry| {
                        entry.name == name && !source_instances.contains(&entry.instance)
                    })
                })
                .or_else(|| {
                    if old_identities.get(&identity) != Some(&1)
                        || new_identities.get(&identity) != Some(&1)
                    {
                        return None;
                    }
                    previous
                        .iter()
                        .position(|entry| entry.identity == identity && !reserved_for_other(entry))
                });
            let matched = found.is_some();
            if let Some(index) = found {
                node.id = previous.remove(index).id;
            }
            let base = node.id.clone();
            let mut salt = 0;
            // A restored row must not take an id owned by a surviving row
            // that appears later in the subscription.
            while (!matched && reserved_ids.contains(&node.id.chars().take(16).collect::<String>()))
                || !used.insert(node.id.chars().take(16).collect())
            {
                salt += 1;
                node.id =
                    hex::encode(&Sha256::digest(format!("{id}|{base}|{salt}").as_bytes())[..16]);
            }
        }
        // 手动加入在前、远端订阅收录在后：确认同一完整连接且匹配唯一时，
        // 转为源节点并保留手动节点ID。已存在的订阅副本引用随之迁移。
        // 仅同名不算相同节点；明确复制出的不同名称实例仍保持独立。
        let incoming = nodes.clone();
        let appended_snapshot = appended.clone();
        for node in &mut nodes {
            let exact: Vec<_> = appended_snapshot
                .iter()
                .enumerate()
                .filter(|(_, entry)| {
                    let base = self
                        .node_override_bases
                        .get(&Self::node_override_key(&id, &entry.node.id))
                        .unwrap_or(&entry.node);
                    same_adoption_backend(base, node) && base.name == node.name
                })
                .map(|(index, _)| index)
                .collect();
            let candidate = if exact.len() == 1
                && incoming
                    .iter()
                    .filter(|other| same_adoption_backend(node, other) && other.name == node.name)
                    .count()
                    == 1
            {
                exact.first().copied()
            } else if exact.is_empty() {
                let matches: Vec<_> = appended_snapshot
                    .iter()
                    .enumerate()
                    .filter(|(_, entry)| {
                        let base = self
                            .node_override_bases
                            .get(&Self::node_override_key(&id, &entry.node.id))
                            .unwrap_or(&entry.node);
                        same_adoption_backend(base, node)
                    })
                    .map(|(index, _)| index)
                    .collect();
                (matches.len() == 1
                    && incoming
                        .iter()
                        .filter(|other| same_adoption_backend(node, other))
                        .count()
                        == 1)
                    .then(|| matches[0])
            } else {
                None
            };
            let Some(candidate) = candidate else { continue };
            let candidate_id = &appended_snapshot[candidate].node.id;
            let Some(index) = appended
                .iter()
                .position(|entry| &entry.node.id == candidate_id)
            else {
                continue;
            };
            let old_key = Self::node_override_key(&id, &node.id);
            // 两份副本分别编辑过时不猜合并优先级，保留独立定义。
            if self.node_overrides.contains_key(&old_key) {
                continue;
            }
            let candidate_base = self
                .node_override_bases
                .get(&Self::node_override_key(&id, candidate_id))
                .unwrap_or(&appended[index].node);
            let clone_name =
                candidate_base
                    .name
                    .rsplit_once("-clone")
                    .is_some_and(|(_, suffix)| {
                        suffix.is_empty()
                            || suffix.strip_prefix('-').is_some_and(|digits| {
                                !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())
                            })
                    });
            if clone_name
                && self.nodes.iter().any(|entry| {
                    entry.subscription_id == id
                        && !self
                            .appended_node_ids
                            .contains(&Self::node_override_key(&id, &entry.node.id))
                        && same_adoption_backend(
                            self.node_override_bases
                                .get(&Self::node_override_key(&id, &entry.node.id))
                                .unwrap_or(&entry.node),
                            candidate_base,
                        )
                })
            {
                continue;
            }
            // 保持显式代理链的跳数语义，不把两个独立引用折成重复同节点跳。
            if self.chains.iter().any(|chain| {
                let has = |id: &str| chain.hops.iter().any(|hop| matches!(hop, crate::domain::ChainHop::Node { node_id } if node_id == id));
                has(&node.id) && has(candidate_id)
            }) { continue; }
            let manual = appended.remove(index);
            let manual_key = Self::node_override_key(&id, &manual.node.id);
            let base = self
                .node_override_bases
                .get(&manual_key)
                .unwrap_or(&manual.node)
                .clone();
            let mut local = self
                .node_overrides
                .get(&manual_key)
                .unwrap_or(&manual.node)
                .clone();
            // 未显式改过名称时，接收订阅的新名称；真实本地编辑仍走三方合并。
            local.id = manual.node.id.clone();
            let effective_name = merge_node_edit(&base, &local, node).name;
            self.node_override_bases.insert(manual_key.clone(), base);
            self.node_overrides.insert(manual_key.clone(), local);
            self.appended_node_ids.remove(&manual_key);
            self.remap_adopted_node_references(&id, &node.id, &manual.node.id, &effective_name);
            node.id = manual.node.id;
        }
        self.nodes.retain(|n| n.subscription_id != id);
        sub.node_count = (nodes.len() + appended.len()) as u32;
        if let Some(existing) = self.subscriptions.iter_mut().find(|s| s.id == id) {
            *existing = sub;
        } else {
            if sub.source.contributes_nodes() {
                self.mihomo_template_subscriptions.insert(sub.id.clone());
            }
            self.subscriptions.push(sub);
        }
        self.enforce_mihomo_template_selection();
        let mut replacement = Vec::with_capacity(nodes.len() + appended.len());
        for mut node in nodes {
            let source_id = node.id.clone();
            let source = node.clone();
            self.apply_node_alias(&mut node);
            let key = Self::node_override_key(&id, &source_id);
            if let Some(edited) = self.node_overrides.get(&key) {
                node = if let Some(base) = self.node_override_bases.get(&key) {
                    merge_node_edit(base, edited, &source)
                } else {
                    // Legacy edits have no reliable source snapshot. Preserve
                    // them rather than silently discarding credentials/fields.
                    edited.clone()
                };
                node.id = source_id;
                node.source = source.source.clone();
                node.latency_ms = None;
                node.latency_at = None;
                if self.node_override_bases.contains_key(&key) {
                    self.node_override_bases.insert(key.clone(), source);
                }
                self.node_overrides.insert(key, node.clone());
            }
            node.latency_ms = None;
            node.latency_at = None;
            replacement.push(StoredNode {
                subscription_id: id.clone(),
                node,
                latency_method: None,
                latency_error: None,
            });
        }
        replacement.extend(appended);
        let replacement_ids: Vec<_> = replacement
            .iter()
            .map(|entry| entry.node.id.clone())
            .collect();
        self.nodes.splice(insertion..insertion, replacement);
        // Reset only this profile to subscription order; preserve other
        // profiles' relative custom order and keep manual nodes at the end.
        let mut order = Vec::new();
        let mut inserted = false;
        for (profile, node_id) in old_order {
            if profile == id {
                if !inserted {
                    order.extend(replacement_ids.iter().cloned());
                    inserted = true;
                }
            } else {
                order.push(node_id);
            }
        }
        if !inserted {
            order.extend(replacement_ids);
        }
        self.node_order = order;
        self.gc_favorite_nodes();
        Ok(())
    }

    fn remap_adopted_node_references(&mut self, profile: &str, from: &str, to: &str, name: &str) {
        if from == to {
            return;
        }
        fn remap(value: &mut String, from: &str, to: &str) {
            if value == from {
                *value = to.to_owned();
            }
        }
        fn option(value: &mut Option<String>, from: &str, to: &str) {
            if let Some(value) = value {
                remap(value, from, to);
            }
        }
        fn list(values: &mut Vec<String>, from: &str, to: &str) {
            let mut seen = std::collections::HashSet::new();
            for value in values.iter_mut() {
                remap(value, from, to);
            }
            values.retain(|value| seen.insert(value.clone()));
        }
        option(&mut self.settings.current_node_id, from, to);
        for selected in self.selected_nodes_by_subscription.values_mut() {
            remap(selected, from, to);
        }
        if self.favorite_nodes.remove(from) {
            self.favorite_nodes.insert(to.to_owned());
        }
        if let Some(core) = self.settings.node_core_overrides.remove(from) {
            self.settings
                .node_core_overrides
                .entry(to.to_owned())
                .or_insert(core);
        }
        for rule in &mut self.rules {
            if rule.node_id.as_deref() == Some(from) {
                rule.node_name = Some(name.to_owned());
            }
            option(&mut rule.node_id, from, to);
        }
        for set in &mut self.rule_sets {
            let remapped_pool = set.node_ids.iter().any(|id| id == from);
            if set.node_id.as_deref() == Some(from) {
                set.node_name = Some(name.to_owned());
            }
            option(&mut set.node_id, from, to);
            list(&mut set.node_ids, from, to);
            if remapped_pool && set.node_ids.len() == 1 {
                set.node_id = set.node_ids.first().cloned();
                set.node_name = Some(name.to_owned());
            }
            for rule in &mut set.rules {
                if rule.node_id.as_deref() == Some(from) {
                    rule.node_name = Some(name.to_owned());
                }
                option(&mut rule.node_id, from, to);
            }
        }
        for pool in &mut self.pools {
            if let crate::domain::PoolMode::Explicit { node_ids } = &mut pool.mode {
                list(node_ids, from, to);
            }
        }
        for chain in &mut self.chains {
            for hop in &mut chain.hops {
                if let crate::domain::ChainHop::Node { node_id } = hop {
                    remap(node_id, from, to);
                }
            }
        }
        let key = Self::node_override_key(profile, from);
        self.node_override_bases.remove(&key);
        self.node_overrides.remove(&key);
        self.appended_node_ids.remove(&key);
        self.deleted_node_ids.remove(&key);
    }

    pub fn append_nodes_to_profile(
        &mut self,
        target: Option<&str>,
        nodes: Vec<ProxyNode>,
    ) -> AppResult<String> {
        if self.settings.runtime_source().is_custom() {
            return Err(AppError::Config("自写配置不支持粘贴节点".into()));
        }
        let target = target
            .map(str::to_owned)
            .or_else(|| {
                self.nodes
                    .iter()
                    .find(|entry| {
                        Some(&entry.node.id) == self.settings.current_node_id.as_ref()
                            && self
                                .subscriptions
                                .iter()
                                .any(|s| s.id == entry.subscription_id && s.enabled)
                    })
                    .map(|entry| entry.subscription_id.clone())
            })
            .or_else(|| {
                let mut enabled = self
                    .subscriptions
                    .iter()
                    .filter(|s| s.enabled && s.source.contributes_nodes());
                let first = enabled.next()?;
                enabled.next().is_none().then(|| first.id.clone())
            })
            .ok_or_else(|| {
                AppError::Config("请先启用一个配置，或选中目标配置中的节点再粘贴".into())
            })?;
        let sub = self
            .get_subscription(&target)
            .ok_or_else(|| AppError::NotFound(target.clone()))?;
        if !sub.source.contributes_nodes() {
            return Err(AppError::Config("自写配置不支持粘贴节点".into()));
        }
        let mut names: std::collections::HashSet<_> = self
            .nodes
            .iter()
            .filter(|n| n.subscription_id == target)
            .map(|n| n.node.name.clone())
            .collect();
        let mut identities: std::collections::HashSet<_> = self
            .nodes
            .iter()
            .filter(|n| n.subscription_id == target)
            .map(|n| n.node.identity_key())
            .collect();
        let mut used: std::collections::HashSet<String> = self
            .nodes
            .iter()
            .map(|n| n.node.id.chars().take(16).collect())
            .collect();
        let count = nodes.len() as u32;
        for mut node in nodes {
            let base = node.name.clone();
            if !identities.insert(node.identity_key()) || names.contains(&base) {
                node.name = format!("{base}-clone");
                let mut suffix = 2;
                while names.contains(&node.name) {
                    node.name = format!("{base}-clone-{suffix}");
                    suffix += 1;
                }
            }
            names.insert(node.name.clone());
            let mut salt = 0_u64;
            loop {
                use sha2::{Digest, Sha256};
                node.id = hex::encode(
                    &Sha256::digest(
                        format!(
                            "append|{target}|{}|{}|{salt}",
                            node.identity_key(),
                            node.name
                        )
                        .as_bytes(),
                    )[..16],
                );
                salt += 1;
                if !self
                    .deleted_node_ids
                    .contains(&Self::node_override_key(&target, &node.id))
                    && used.insert(node.id.chars().take(16).collect())
                {
                    break;
                }
            }
            node.latency_ms = None;
            node.latency_at = None;
            self.appended_node_ids
                .insert(Self::node_override_key(&target, &node.id));
            self.nodes.push(StoredNode {
                subscription_id: target.clone(),
                node,
                latency_method: None,
                latency_error: None,
            });
        }
        if let Some(sub) = self.subscriptions.iter_mut().find(|s| s.id == target) {
            sub.node_count += count;
        }
        Ok(target)
    }

    pub fn remove_subscription(&mut self, id: &str) -> AppResult<()> {
        let before = self.subscriptions.len();
        self.subscriptions.retain(|s| s.id != id);
        if self.subscriptions.len() == before {
            return Err(AppError::NotFound(id.to_string()));
        }
        self.nodes.retain(|n| n.subscription_id != id);
        self.clear_node_customizations_for_subscription(id);
        if self.settings.runtime_source().singbox_id() == Some(id) {
            self.settings
                .set_runtime_source(crate::domain::RuntimeSource::Generated);
        }
        // If removed was the only enabled, enable first remaining.
        if !self.subscriptions.iter().any(|s| s.enabled) {
            if let Some(first) = self.subscriptions.first_mut() {
                first.enabled = true;
            }
        }
        self.ensure_current_node_valid();
        self.gc_favorite_nodes();
        Ok(())
    }

    pub fn get_subscription(&self, id: &str) -> Option<&Subscription> {
        self.subscriptions.iter().find(|s| s.id == id)
    }

    /// Copy leftover path-based file profiles into stored text so we no longer
    /// depend on an external path.
    pub fn migrate_file_sources_to_copied_text(&mut self) {
        for sub in &mut self.subscriptions {
            let crate::domain::SubscriptionSource::File { path } = &sub.source else {
                continue;
            };
            if path.is_empty() || path.starts_with("satelite:") {
                continue;
            }
            match std::fs::read_to_string(path) {
                Ok(content) if !content.is_empty() => {
                    sub.source = crate::domain::SubscriptionSource::Text { content };
                    sub.auto_update = false;
                }
                _ => {
                    sub.auto_update = false;
                }
            }
        }
    }

    pub fn enabled_nodes(&self) -> Vec<ProxyNode> {
        let enabled: std::collections::HashSet<_> = self
            .subscriptions
            .iter()
            .filter(|s| s.enabled && s.source.contributes_nodes())
            .map(|s| s.id.as_str())
            .collect();
        self.nodes
            .iter()
            .filter(|n| enabled.contains(n.subscription_id.as_str()))
            .map(|n| n.node.clone())
            .collect()
    }

    /// Cached Clash YAML from enabled node-producing subscriptions. Mihomo
    /// can preserve a source's real policy groups/rules when exactly one such
    /// config is active; URI/base64/sing-box profiles simply return no entry.
    pub fn enabled_clash_configs(&self) -> Vec<String> {
        let enabled: Vec<&Subscription> = self
            .subscriptions
            .iter()
            .filter(|s| s.enabled && s.source.contributes_nodes())
            .collect();
        if enabled
            .iter()
            .any(|s| self.mihomo_template_subscriptions.contains(&s.id))
        {
            return vec![crate::config::mihomo_template::encode_template(
                &self.mihomo_template,
            )];
        }
        if enabled.len() != 1 {
            return Vec::new();
        }
        enabled
            .into_iter()
            .filter_map(|s| s.clash_config.clone())
            .collect()
    }

    /// Sorted ids of the nodes the generated config would include (same filter
    /// as [`Self::enabled_nodes`]). Subscription imports compare this before
    /// and after to decide whether the running core needs a rebuild — node ids
    /// are content hashes, so a renamed or rotated node silently changes the
    /// id set the running core was built from.
    pub fn enabled_node_ids_sorted(&self) -> Vec<String> {
        let enabled: std::collections::HashSet<_> = self
            .subscriptions
            .iter()
            .filter(|s| s.enabled && s.source.contributes_nodes())
            .map(|s| s.id.as_str())
            .collect();
        let mut ids: Vec<String> = self
            .nodes
            .iter()
            .filter(|n| enabled.contains(n.subscription_id.as_str()))
            .map(|n| n.node.id.clone())
            .collect();
        ids.sort();
        ids
    }

    /// Node id → owning subscription id, over the same node set as
    /// [`Self::enabled_nodes`]. The config generators only receive bare
    /// `ProxyNode`s (no subscription on them), so subscription-scoped rule
    /// pools (`RuleTarget::Subscription`) get their membership from this map.
    pub fn enabled_node_subscriptions(&self) -> std::collections::HashMap<String, String> {
        let enabled: std::collections::HashSet<_> = self
            .subscriptions
            .iter()
            .filter(|s| s.enabled && s.source.contributes_nodes())
            .map(|s| s.id.as_str())
            .collect();
        self.nodes
            .iter()
            .filter(|n| enabled.contains(n.subscription_id.as_str()))
            .map(|n| (n.node.id.clone(), n.subscription_id.clone()))
            .collect()
    }

    /// Exclusive (default): only one subscription enabled.
    /// Mix: multiple can be enabled.
    pub fn ensure_subscription_enable_policy(&mut self) {
        self.remember_current_node();
        let generated: Vec<String> = self
            .subscriptions
            .iter()
            .filter(|s| s.source.contributes_nodes())
            .map(|s| s.id.clone())
            .collect();
        if generated.is_empty() {
            return;
        }
        if !self.settings.mix_mode {
            let enabled: Vec<String> = self
                .subscriptions
                .iter()
                .filter(|s| s.enabled && s.source.contributes_nodes())
                .map(|s| s.id.clone())
                .collect();
            if enabled.len() > 1 {
                let keep = enabled[0].clone();
                for s in &mut self.subscriptions {
                    if s.source.contributes_nodes() {
                        s.enabled = s.id == keep;
                    }
                }
            } else if enabled.is_empty() {
                if let Some(first) = generated.first() {
                    for s in &mut self.subscriptions {
                        if s.source.contributes_nodes() {
                            s.enabled = s.id == *first;
                        }
                    }
                }
            }
        } else if !self
            .subscriptions
            .iter()
            .any(|s| s.enabled && s.source.contributes_nodes())
        {
            if let Some(first) = generated.first() {
                for s in &mut self.subscriptions {
                    if s.id == *first {
                        s.enabled = true;
                    }
                }
            }
        }
        self.ensure_current_node_valid();
    }

    /// Homepage ··· menu: `generated` or a stored complete custom config
    /// (sing-box JSON / mihomo YAML / Xray JSON).
    pub fn set_runtime_source(&mut self, source: crate::domain::RuntimeSource) -> AppResult<()> {
        if let crate::domain::RuntimeSource::Singbox { id } = &source {
            let ok = self.subscriptions.iter().any(|s| {
                s.id == *id && matches!(s.source, crate::domain::SubscriptionSource::Custom { .. })
            });
            if !ok {
                return Err(AppError::NotFound(id.clone()));
            }
        }
        self.settings.set_runtime_source(source);
        Ok(())
    }

    /// A config card selects its launch source. Generated cards retain their
    /// exclusive/Mix policy; custom files never participate in the mixed pool.
    pub fn activate_subscription(&mut self, id: &str) -> AppResult<()> {
        let contributes = self
            .subscriptions
            .iter()
            .find(|s| s.id == id)
            .map(|s| s.source.contributes_nodes())
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        self.remember_current_node();
        if !contributes {
            return self
                .set_runtime_source(crate::domain::RuntimeSource::Singbox { id: id.to_string() });
        }
        let leaving_custom = self.settings.runtime_source().is_custom();
        self.settings
            .set_runtime_source(crate::domain::RuntimeSource::Generated);
        if self.settings.mix_mode {
            let currently = self
                .subscriptions
                .iter()
                .find(|s| s.id == id)
                .map(|s| s.enabled)
                .unwrap_or(false);
            // Don't allow disabling the last enabled subscription.
            if currently && leaving_custom {
                // Clicking an enabled pool member returns to that pool rather
                // than unexpectedly toggling the member off.
                self.ensure_current_node_valid();
                return Ok(());
            }
            if currently {
                let enabled_count = self
                    .subscriptions
                    .iter()
                    .filter(|s| s.enabled && s.source.contributes_nodes())
                    .count();
                if enabled_count <= 1 {
                    return Ok(());
                }
                if let Some(s) = self.subscriptions.iter_mut().find(|s| s.id == id) {
                    s.enabled = false;
                }
            } else if let Some(s) = self.subscriptions.iter_mut().find(|s| s.id == id) {
                s.enabled = true;
            }
        } else {
            for s in &mut self.subscriptions {
                s.enabled = s.id == id;
            }
        }
        self.ensure_current_node_valid();
        Ok(())
    }

    pub fn set_mix_mode(&mut self, mix: bool) -> AppResult<()> {
        self.settings.mix_mode = mix;
        self.ensure_subscription_enable_policy();
        Ok(())
    }

    /// Remember only a valid selection owned by an enabled generated profile.
    pub fn remember_current_node(&mut self) {
        let Some(id) = self.settings.current_node_id.as_ref() else {
            return;
        };
        if let Some(entry) = self.nodes.iter().find(|entry| {
            &entry.node.id == id
                && self.subscriptions.iter().any(|sub| {
                    sub.id == entry.subscription_id && sub.enabled && sub.source.contributes_nodes()
                })
        }) {
            self.selected_nodes_by_subscription
                .insert(entry.subscription_id.clone(), id.clone());
        }
    }

    /// Preserve a valid live selection (including mix mode). Otherwise restore
    /// an enabled profile's remembered node, then fall back to its first node.
    pub fn ensure_current_node_valid(&mut self) {
        self.enforce_mihomo_template_selection();
        self.selected_nodes_by_subscription
            .retain(|sub_id, node_id| {
                self.subscriptions
                    .iter()
                    .any(|sub| &sub.id == sub_id && sub.source.contributes_nodes())
                    && self
                        .nodes
                        .iter()
                        .any(|entry| &entry.subscription_id == sub_id && &entry.node.id == node_id)
            });
        let enabled = self.enabled_nodes();
        let valid = self
            .settings
            .current_node_id
            .as_ref()
            .is_some_and(|id| enabled.iter().any(|node| &node.id == id));
        if !valid {
            self.settings.current_node_id = self
                .subscriptions
                .iter()
                .filter(|sub| sub.enabled && sub.source.contributes_nodes())
                .filter_map(|sub| self.selected_nodes_by_subscription.get(&sub.id))
                .find(|id| enabled.iter().any(|node| &node.id == *id))
                .cloned()
                .or_else(|| enabled.first().map(|node| node.id.clone()));
        }
        self.remember_current_node();
    }

    /// New subscription: enable only when no other is enabled (or none exist).
    pub fn prepare_new_subscription_enabled(&self, sub: &mut Subscription) {
        if !sub.source.contributes_nodes() {
            sub.enabled = false;
            return;
        }
        let any_enabled = self
            .subscriptions
            .iter()
            .any(|s| s.enabled && s.id != sub.id && s.source.contributes_nodes());
        if any_enabled {
            sub.enabled = false;
        } else {
            sub.enabled = true;
        }
    }

    fn enforce_mihomo_template_selection(&mut self) {
        if self.settings.core_type == "mihomo"
            && self
                .subscriptions
                .iter()
                .any(|s| s.enabled && self.mihomo_template_subscriptions.contains(&s.id))
        {
            self.settings.auto_select = crate::domain::AutoSelectMode::Off;
        }
    }

    pub fn find_node(&self, id: &str) -> Option<&ProxyNode> {
        self.nodes.iter().find(|n| n.node.id == id).map(|n| &n.node)
    }

    /// Toggle a node's favorite flag; returns the new state. No-op error if
    /// the node id doesn't exist (nothing to favorite).
    pub fn toggle_favorite_node(&mut self, id: &str) -> AppResult<bool> {
        if !self.nodes.iter().any(|n| n.node.id == id) {
            return Err(AppError::NotFound(id.to_string()));
        }
        let now_favorite = if self.favorite_nodes.remove(id) {
            false
        } else {
            self.favorite_nodes.insert(id.to_string());
            true
        };
        Ok(now_favorite)
    }

    /// Drop favorites whose node id no longer resolves to a stored node —
    /// called after any operation that shrinks/replaces `self.nodes`
    /// (subscription removed, or refreshed and the node's ip/port/
    /// credentials changed so it hashes to a different id). Keeps
    /// `favorite_nodes` from growing unboundedly with unreachable ids.
    fn gc_favorite_nodes(&mut self) {
        self.selected_nodes_by_subscription
            .retain(|sub_id, node_id| {
                self.nodes
                    .iter()
                    .any(|entry| &entry.subscription_id == sub_id && &entry.node.id == node_id)
            });
        let valid: std::collections::HashSet<&str> =
            self.nodes.iter().map(|n| n.node.id.as_str()).collect();
        self.node_order.retain(|id| valid.contains(id.as_str()));
        self.settings
            .node_core_overrides
            .retain(|id, _| valid.contains(id.as_str()));
        self.favorite_nodes
            .retain(|id| self.nodes.iter().any(|n| &n.node.id == id));
    }

    pub fn node_alias_key(node: &ProxyNode) -> String {
        node.instance_key()
    }

    fn node_override_key(subscription_id: &str, node_id: &str) -> String {
        format!("{subscription_id}|{node_id}")
    }

    pub fn clear_node_customizations_for_subscription(&mut self, subscription_id: &str) {
        self.selected_nodes_by_subscription.remove(subscription_id);
        self.mihomo_template_subscriptions.remove(subscription_id);
        let prefix = format!("{subscription_id}|");
        self.node_overrides
            .retain(|key, _| !key.starts_with(&prefix));
        self.node_override_bases
            .retain(|key, _| !key.starts_with(&prefix));
        self.deleted_node_ids
            .retain(|key| !key.starts_with(&prefix));
        self.appended_node_ids
            .retain(|key| !key.starts_with(&prefix));
    }

    pub fn update_node(&mut self, id: &str, mut edited: ProxyNode) -> AppResult<ProxyNode> {
        let stored = self
            .nodes
            .iter_mut()
            .find(|entry| entry.node.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        let subscription_id = stored.subscription_id.clone();
        let key = Self::node_override_key(&subscription_id, id);
        if !self.node_overrides.contains_key(&key) {
            self.node_override_bases.insert(key, stored.node.clone());
        }
        let source = stored.node.source.clone();
        edited.id = stored.node.id.clone();
        edited.source = source;
        if edited.server_dns.is_none() {
            edited.server_dns = stored.node.server_dns.clone();
        }
        edited.latency_ms = None;
        edited.latency_at = None;
        stored.node = edited.clone();
        stored.latency_method = None;
        stored.latency_error = None;
        self.node_overrides.insert(
            Self::node_override_key(&subscription_id, id),
            edited.clone(),
        );
        Ok(edited)
    }

    pub fn delete_node(&mut self, id: &str) -> AppResult<ProxyNode> {
        let index = self
            .nodes
            .iter()
            .position(|entry| entry.node.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        let stored = self.nodes.remove(index);
        let key = Self::node_override_key(&stored.subscription_id, id);
        self.appended_node_ids.remove(&key);
        self.node_overrides.remove(&key);
        self.node_override_bases.remove(&key);
        self.deleted_node_ids.remove(&key);
        self.gc_favorite_nodes();
        if let Some(subscription) = self
            .subscriptions
            .iter_mut()
            .find(|subscription| subscription.id == stored.subscription_id)
        {
            subscription.node_count = subscription.node_count.saturating_sub(1);
        }
        self.ensure_current_node_valid();
        Ok(stored.node)
    }

    fn apply_node_alias(&self, node: &mut ProxyNode) {
        if let Some(alias) = self.node_aliases.get(&Self::node_alias_key(node)) {
            let alias = alias.trim();
            if !alias.is_empty() {
                node.name = alias.to_string();
            }
        }
    }

    pub fn rename_node(&mut self, id: &str, name: String) -> AppResult<ProxyNode> {
        let name = name.trim().to_string();
        if name.is_empty() {
            return Err(AppError::InvalidProxy {
                name: id.to_string(),
                reason: "name is required".into(),
            });
        }
        let node = self
            .nodes
            .iter_mut()
            .find(|n| n.node.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        let subscription_id = node.subscription_id.clone();
        let key = Self::node_override_key(&subscription_id, id);
        if !self.node_overrides.contains_key(&key) {
            self.node_override_bases.insert(key, node.node.clone());
        }
        node.node.name = name.clone();
        let edited = node.node.clone();
        // Scope new renames to this profile and node, never to a shared backend.
        // Legacy aliases remain readable for older saved data.
        self.node_overrides.insert(
            Self::node_override_key(&subscription_id, id),
            edited.clone(),
        );
        Ok(edited)
    }

    pub fn update_node_latency(
        &mut self,
        id: &str,
        latency_ms: Option<u32>,
        latency_at: i64,
        method: &str,
    ) -> bool {
        self.update_node_latency_with_error(id, latency_ms, latency_at, method, None)
    }

    pub fn update_node_latency_with_error(
        &mut self,
        id: &str,
        latency_ms: Option<u32>,
        latency_at: i64,
        method: &str,
        error: Option<&str>,
    ) -> bool {
        if !matches!(
            method,
            "clash_api" | "tcp" | "xray_http" | "singbox_http" | "mihomo_http" | "unsupported"
        ) {
            return false;
        }
        if let Some(n) = self.nodes.iter_mut().find(|n| n.node.id == id) {
            let reachability_only = method == "tcp"
                || (method == "unsupported"
                    && matches!(error, Some(LEGACY_QUIC_PING_ERROR | LEGACY_NO_CORE_ERROR)));
            if reachability_only
                && matches!(
                    n.latency_method.as_deref(),
                    Some("clash_api" | "xray_http" | "singbox_http" | "mihomo_http")
                )
            {
                return false;
            }
            n.node.latency_ms = latency_ms;
            n.node.latency_at = Some(latency_at);
            n.latency_method = Some(method.to_string());
            // Services own detailed sanitization. Legacy raw errors must not
            // reach disk/listings or reuse any previous failure.
            n.latency_error = if latency_ms.is_none() {
                Self::safe_latency_error(error)
            } else {
                None
            };
            true
        } else {
            false
        }
    }

    pub(crate) fn safe_latency_error(error: Option<&str>) -> Option<String> {
        let error = error?;
        let safe_prefix = error.split_once(':').is_some_and(|(prefix, _)| {
            matches!(
                prefix,
                "timeout"
                    | "unsupported"
                    | "config"
                    | "tls"
                    | "connection"
                    | "http"
                    | "core"
                    | "missing_core"
            )
        });
        if safe_prefix {
            return Some(error.to_owned());
        }
        match error {
            LEGACY_QUIC_PING_ERROR => {
                Some("unsupported: QUIC-only 协议没有可供 TCP Ping 的端口".into())
            }
            LEGACY_NO_CORE_ERROR => Some("unsupported: 请先启动代理以测试此协议".into()),
            "timeout" => Some("timeout: 测速请求超时".into()),
            _ => None,
        }
    }

    /// Merge rules from all **enabled** rule sets (set order, then rule.ord).
    pub fn enabled_rules_sorted(&self) -> Vec<Rule> {
        let mut out = Vec::new();
        for set in &self.rule_sets {
            if !set.enabled {
                continue;
            }
            let mut rules: Vec<_> = set
                .rules
                .iter()
                .filter(|r| r.enabled)
                .filter(|r| !matches!(r.rule_type, crate::domain::RuleType::Geoip))
                .cloned()
                .collect();
            rules.sort_by_key(|r| r.ord);
            out.extend(rules);
        }
        // No implicit fallback list anymore: localhost/LAN bypass comes from
        // the `bypass_lan` setting (builder-level), geo defaults from the
        // builtin remote rule sets.
        out
    }

    pub fn list_rule_set_summaries(&self) -> Vec<RuleSetSummary> {
        self.rule_sets
            .iter()
            .map(|s| RuleSetSummary {
                id: s.id.clone(),
                name: s.name.clone(),
                builtin: s.builtin,
                rule_count: s
                    .remote
                    .as_ref()
                    .and_then(|remote| remote.rule_count)
                    .unwrap_or(s.rules.len() as u32),
                enabled: s.enabled,
                ownership: s.ownership,
                strategy: s.strategy,
                node_id: s.node_id.clone(),
                node_name: s.node_name.clone(),
                node_ids: s.node_ids.clone(),
                smart_include: s.smart_include.clone(),
                smart_exclude: s.smart_exclude.clone(),
                chain_id: s.chain_id.clone(),
                chain_name: s.chain_name.clone(),
                subscription_id: s.subscription_id.clone(),
                subscription_name: s.subscription_name.clone(),
                dns_strategy: s.dns_strategy,
                resettable: is_builtin_remote_id(&s.id),
                remote: s.remote.clone(),
            })
            .collect()
    }

    /// Enable/disable a rule set for routing (multiple can be enabled).
    pub fn set_rule_set_enabled(&mut self, id: &str, enabled: bool) -> AppResult<()> {
        let set = self
            .rule_sets
            .iter_mut()
            .find(|s| s.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        // Enabling an empty set would change nothing in the generated config
        // (no matchable local rules / no downloaded remote cache).
        if enabled && crate::config::rule_set_is_empty_for_config(set) {
            return Err(crate::error::AppError::Config(
                "规则集暂无可生效的规则，无法启用".into(),
            ));
        }
        set.enabled = enabled;
        Ok(())
    }

    pub fn get_rule_set(&self, id: &str) -> Option<&RuleSet> {
        self.rule_sets.iter().find(|s| s.id == id)
    }

    pub fn upsert_rule_in_set(&mut self, set_id: &str, rule: Rule) -> AppResult<Rule> {
        let set = self
            .rule_sets
            .iter_mut()
            .find(|s| s.id == set_id)
            .ok_or_else(|| AppError::NotFound(set_id.to_string()))?;
        if let Some(existing) = set.rules.iter_mut().find(|r| r.id == rule.id) {
            *existing = rule.clone();
        } else {
            set.rules.push(rule.clone());
        }
        Ok(rule)
    }

    pub fn remove_rule_from_set(&mut self, set_id: &str, rule_id: &str) -> AppResult<()> {
        let set = self
            .rule_sets
            .iter_mut()
            .find(|s| s.id == set_id)
            .ok_or_else(|| AppError::NotFound(set_id.to_string()))?;
        let before = set.rules.len();
        set.rules.retain(|r| r.id != rule_id);
        if set.rules.len() == before {
            return Err(AppError::NotFound(rule_id.to_string()));
        }
        Ok(())
    }

    /// Validate + normalize whole-set route parameters: a node pin for
    /// `node` targets (must exist), normalized keyword filters for `smart`
    /// targets (no include/exclude overlap), a chain ref for `chain`, and a
    /// subscription ref for `subscription`. Returns (pin, include, exclude,
    /// chain pin, subscription pin).
    #[allow(clippy::too_many_arguments)]
    fn resolve_set_route_params(
        &self,
        target: crate::domain::RuleTarget,
        node_id: Option<String>,
        node_ids: Vec<String>,
        smart_include: Vec<String>,
        smart_exclude: Vec<String>,
        chain_id: Option<String>,
        subscription_id: Option<String>,
    ) -> AppResult<(
        Option<(String, String)>,
        Vec<String>,
        Vec<String>,
        Vec<String>,
        Option<(String, String)>,
        Option<(String, String)>,
    )> {
        use crate::domain::{keyword_list_overlap, Rule, RuleTarget};
        // Node target: `node_ids` (multi-pick UI) wins whenever provided —
        // a single entry collapses to the legacy single-pin shape below;
        // an empty vec falls back to the single `node_id`. The single-pin
        // field always ends up holding the first member for display/legacy.
        let mut explicit_ids = Vec::new();
        let mut pin = None;
        if target == RuleTarget::Node {
            let mut picks = node_ids;
            if picks.is_empty() {
                picks = node_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                    .map(|v| vec![v.to_string()])
                    .unwrap_or_default();
            }
            if picks.is_empty() {
                return Err(crate::error::AppError::Config("请选择节点".into()));
            }
            for nid in picks {
                let name = self
                    .nodes
                    .iter()
                    .find(|stored| stored.node.id == nid)
                    .map(|stored| stored.node.name.clone())
                    .ok_or_else(|| crate::error::AppError::Config("指定的节点不存在".into()))?;
                if pin.is_none() {
                    pin = Some((nid.clone(), name));
                }
                if !explicit_ids.contains(&nid) {
                    explicit_ids.push(nid);
                }
            }
            // Single-pick stays legacy-shaped (no node_ids stored).
            if explicit_ids.len() < 2 {
                explicit_ids.clear();
            }
        }
        let include = Rule::normalize_keywords(&smart_include);
        let exclude = Rule::normalize_keywords(&smart_exclude);
        if let Some(k) = keyword_list_overlap(&include, &exclude).first() {
            return Err(crate::error::AppError::Config(format!(
                "关键词不能同时出现在白名单和黑名单中：{k}"
            )));
        }
        let chain_pin = if target == RuleTarget::Chain {
            let chain_id = chain_id
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .ok_or_else(|| AppError::Config("请选择链路".into()))?;
            let chain = self
                .chains
                .iter()
                .find(|chain| chain.id == chain_id)
                .ok_or_else(|| AppError::Config("指定的链路不存在".into()))?;
            Some((chain.id.clone(), chain.name.clone()))
        } else {
            None
        };
        // A subscription pool needs a profile that actually carries nodes.
        // Whether it is *enabled* (part of the generated config) is left to
        // the user: a disabled subscription simply yields an empty pool,
        // which the generators route through the main proxy group — same as
        // a node pin whose subscription is disabled.
        let subscription_pin = if target == RuleTarget::Subscription {
            let sid = subscription_id
                .as_deref()
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .ok_or_else(|| crate::error::AppError::Config("请选择订阅".into()))?;
            let sub = self
                .subscriptions
                .iter()
                .find(|sub| sub.id == sid)
                .ok_or_else(|| {
                    crate::error::AppError::Config("指定的订阅不存在，请重新选择".into())
                })?;
            if !sub.source.contributes_nodes() {
                return Err(crate::error::AppError::Config(
                    "自定义配置没有节点，不能作为订阅池".into(),
                ));
            }
            Some((sid.to_string(), sub.name.clone()))
        } else {
            None
        };
        Ok((
            pin,
            include,
            exclude,
            explicit_ids,
            chain_pin,
            subscription_pin,
        ))
    }

    /// Apply one whole-set route target + parameters: strategy flip, set-level
    /// pin/keyword/subscription fields, and the recommended DNS pairing.
    /// Shared by the batch path and both create paths. `node` → Node,
    /// `smart` → Filter, `chain` → Chain, `subscription` → Subscription.
    #[allow(clippy::too_many_arguments)]
    fn apply_set_route(
        set: &mut RuleSet,
        target: crate::domain::RuleTarget,
        pin: &Option<(String, String)>,
        include: &[String],
        exclude: &[String],
        explicit_ids: &[String],
        chain_pin: &Option<(String, String)>,
        subscription_pin: &Option<(String, String)>,
    ) {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        set.strategy = RuleSetStrategy::from_target(target);
        set.node_id = pin.as_ref().map(|(id, _)| id.clone());
        set.node_name = pin.as_ref().map(|(_, name)| name.clone());
        // 2+ picks = whole-set explicit pool; fewer collapse to the single pin.
        set.node_ids = if target == RuleTarget::Node && explicit_ids.len() >= 2 {
            explicit_ids.to_vec()
        } else {
            Vec::new()
        };
        // Keyword filters are the pool itself for `smart`, an optional
        // narrowing for `subscription`, and meaningless for the rest.
        let keywords_take_part = matches!(target, RuleTarget::Smart | RuleTarget::Subscription);
        set.smart_include = if keywords_take_part {
            include.to_vec()
        } else {
            Vec::new()
        };
        set.smart_exclude = if keywords_take_part {
            exclude.to_vec()
        } else {
            Vec::new()
        };
        set.chain_id = chain_pin.as_ref().map(|(id, _)| id.clone());
        set.chain_name = chain_pin.as_ref().map(|(_, name)| name.clone());
        set.subscription_id = subscription_pin.as_ref().map(|(id, _)| id.clone());
        set.subscription_name = subscription_pin.as_ref().map(|(_, name)| name.clone());
        if let Some(dns) = set.strategy.recommended_dns_strategy() {
            set.dns_strategy = dns;
        }
    }

    /// Apply one target to EVERY rule of a set (batch set-routes). Works for
    /// local sets (rewrites each rule) and remote sets (whole-set target —
    /// node pins, keyword filters and the subscription ref live on the set
    /// level there). proxy/direct/block collapse to a plain strategy;
    /// node/smart/subscription become the whole-set Node/Filter/Subscription
    /// strategies (keywords narrow a subscription pool when given). Returns
    /// (set, needs_core_restart).
    #[allow(clippy::too_many_arguments)]
    pub fn batch_set_rule_targets(
        &mut self,
        id: &str,
        target: crate::domain::RuleTarget,
        node_id: Option<String>,
        node_ids: Vec<String>,
        smart_include: Vec<String>,
        smart_exclude: Vec<String>,
        chain_id: Option<String>,
        subscription_id: Option<String>,
    ) -> AppResult<(RuleSet, bool)> {
        use crate::domain::RuleTarget;
        let (pin, include, exclude, explicit_ids, chain_pin, subscription_pin) = self
            .resolve_set_route_params(
                target,
                node_id,
                node_ids,
                smart_include,
                smart_exclude,
                chain_id,
                subscription_id,
            )?;
        let set = self
            .rule_sets
            .iter_mut()
            .find(|set| set.id == id)
            .ok_or_else(|| crate::error::AppError::NotFound(id.to_string()))?;
        Self::apply_set_route(
            set,
            target,
            &pin,
            &include,
            &exclude,
            &explicit_ids,
            &chain_pin,
            &subscription_pin,
        );
        if let Some(remote) = set.remote.as_mut() {
            remote.target = target;
        }
        let keywords_take_part = matches!(target, RuleTarget::Smart | RuleTarget::Subscription);
        for rule in &mut set.rules {
            rule.target = target;
            rule.node_id = pin.as_ref().map(|(id, _)| id.clone());
            rule.node_name = pin.as_ref().map(|(_, name)| name.clone());
            rule.smart_include = if keywords_take_part {
                include.clone()
            } else {
                Vec::new()
            };
            rule.smart_exclude = if keywords_take_part {
                exclude.clone()
            } else {
                Vec::new()
            };
            rule.chain_id = chain_pin.as_ref().map(|(id, _)| id.clone());
            rule.chain_name = chain_pin.as_ref().map(|(_, name)| name.clone());
            rule.subscription_id = subscription_pin.as_ref().map(|(id, _)| id.clone());
            rule.subscription_name = subscription_pin.as_ref().map(|(_, name)| name.clone());
        }
        let needs_restart = !crate::config::rule_set_is_empty_for_config(set);
        Ok((set.clone(), needs_restart))
    }

    /// Create a local user set with an initial whole-set route (the new-set
    /// dialog's 路由 choice, mirroring the remote flow). DNS strategy follows
    /// the recommended pairing via the same helper the flip path uses.
    /// `node`/`smart`/`chain`/`subscription` targets carry the set-level
    /// pin / keyword filters / chain ref / subscription ref.
    #[allow(clippy::too_many_arguments)]
    pub fn create_local_rule_set(
        &mut self,
        name: &str,
        target: crate::domain::RuleTarget,
        node_id: Option<String>,
        node_ids: Vec<String>,
        smart_include: Vec<String>,
        smart_exclude: Vec<String>,
        chain_id: Option<String>,
        subscription_id: Option<String>,
    ) -> AppResult<RuleSet> {
        let (pin, include, exclude, explicit_ids, chain_pin, subscription_pin) = self
            .resolve_set_route_params(
                target,
                node_id,
                node_ids,
                smart_include,
                smart_exclude,
                chain_id,
                subscription_id,
            )?;
        let mut set = RuleSet::new_user(name, vec![]);
        Self::apply_set_route(
            &mut set,
            target,
            &pin,
            &include,
            &exclude,
            &explicit_ids,
            &chain_pin,
            &subscription_pin,
        );
        // New sets start disabled — enable once they hold effective rules.
        set.enabled = false;
        self.rule_sets.insert(0, set.clone());
        Ok(set)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_remote_rule_set(
        &mut self,
        name: &str,
        url: &str,
        target: crate::domain::RuleTarget,
        update_interval: &str,
        node_id: Option<String>,
        node_ids: Vec<String>,
        smart_include: Vec<String>,
        smart_exclude: Vec<String>,
        chain_id: Option<String>,
        subscription_id: Option<String>,
    ) -> AppResult<RuleSet> {
        let (pin, include, exclude, explicit_ids, chain_pin, subscription_pin) = self
            .resolve_set_route_params(
                target,
                node_id,
                node_ids,
                smart_include,
                smart_exclude,
                chain_id,
                subscription_id,
            )?;
        let mut set = RuleSet::new_remote(name, url, target);
        if let Some(remote) = set.remote.as_mut() {
            remote.update_interval = update_interval.to_string();
        }
        Self::apply_set_route(
            &mut set,
            target,
            &pin,
            &include,
            &exclude,
            &explicit_ids,
            &chain_pin,
            &subscription_pin,
        );
        // New sets start disabled — enable after the first successful
        // download produces a cached rule file.
        set.enabled = false;
        self.rule_sets.insert(0, set.clone());
        Ok(set)
    }

    pub fn enabled_rule_sets(&self) -> Vec<RuleSet> {
        self.rule_sets
            .iter()
            .filter(|set| set.enabled)
            .cloned()
            .collect()
    }

    // ---- Proxy chain state -------------------------------------------------

    pub fn create_pool(
        &mut self,
        name: &str,
        mode: crate::domain::PoolMode,
    ) -> AppResult<crate::domain::NodePool> {
        let name = name.trim();
        if name.is_empty() {
            return Err(AppError::Config("节点池名称不能为空".into()));
        }
        if name.chars().count() > 64 {
            return Err(AppError::Config("节点池名称过长（最多 64 字）".into()));
        }
        if self
            .pools
            .iter()
            .any(|pool| pool.name.eq_ignore_ascii_case(name))
        {
            return Err(AppError::Config(format!("已存在同名节点池「{name}」")));
        }
        Self::validate_pool_mode(&mode, &self.nodes)?;
        let pool = crate::domain::NodePool::new(name, mode);
        self.pools.push(pool.clone());
        Ok(pool)
    }

    pub fn update_pool(
        &mut self,
        id: &str,
        name: &str,
        mode: crate::domain::PoolMode,
    ) -> AppResult<crate::domain::NodePool> {
        let name = name.trim();
        if name.is_empty() {
            return Err(AppError::Config("节点池名称不能为空".into()));
        }
        if name.chars().count() > 64 {
            return Err(AppError::Config("节点池名称过长（最多 64 字）".into()));
        }
        if self
            .pools
            .iter()
            .any(|pool| pool.id != id && pool.name.eq_ignore_ascii_case(name))
        {
            return Err(AppError::Config(format!("已存在同名节点池「{name}」")));
        }
        Self::validate_pool_mode(&mode, &self.nodes)?;
        let pool = self
            .pools
            .iter_mut()
            .find(|pool| pool.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        pool.name = name.to_string();
        pool.mode = mode;
        Ok(pool.clone())
    }

    pub fn delete_pool(&mut self, id: &str) -> AppResult<()> {
        let references: Vec<String> = self
            .chains
            .iter()
            .filter(|chain| {
                chain.hops.iter().any(
                    |hop| matches!(hop, crate::domain::ChainHop::Pool { pool_id } if pool_id == id),
                )
            })
            .map(|chain| chain.name.clone())
            .collect();
        if !references.is_empty() {
            return Err(AppError::Config(format!(
                "节点池被以下链路引用，无法删除：{}",
                references.join("、")
            )));
        }
        let before = self.pools.len();
        self.pools.retain(|pool| pool.id != id);
        if before == self.pools.len() {
            return Err(AppError::NotFound(id.to_string()));
        }
        Ok(())
    }

    fn validate_pool_mode(mode: &crate::domain::PoolMode, nodes: &[StoredNode]) -> AppResult<()> {
        match mode {
            crate::domain::PoolMode::Explicit { node_ids } => {
                if node_ids.is_empty() {
                    return Err(AppError::Config("显式节点池至少需要选择一个节点".into()));
                }
                if let Some(id) = node_ids
                    .iter()
                    .find(|id| !nodes.iter().any(|stored| stored.node.id == **id))
                {
                    return Err(AppError::Config(format!(
                        "节点池引用了不存在的节点 id：{id}"
                    )));
                }
            }
            crate::domain::PoolMode::Keyword { include, exclude } => {
                let include = Rule::normalize_keywords(include);
                let exclude = Rule::normalize_keywords(exclude);
                if let Some(keyword) =
                    crate::domain::keyword_list_overlap(&include, &exclude).first()
                {
                    return Err(AppError::Config(format!(
                        "关键词不能同时出现在白名单和黑名单中：{keyword}"
                    )));
                }
            }
        }
        Ok(())
    }

    pub fn create_chain(
        &mut self,
        name: &str,
        hops: Vec<crate::domain::ChainHop>,
    ) -> AppResult<crate::domain::ProxyChain> {
        let name = name.trim();
        if name.is_empty() {
            return Err(AppError::Config("链路名称不能为空".into()));
        }
        if name.chars().count() > 64 {
            return Err(AppError::Config("链路名称过长（最多 64 字）".into()));
        }
        if self
            .chains
            .iter()
            .any(|chain| chain.name.eq_ignore_ascii_case(name))
        {
            return Err(AppError::Config(format!("已存在同名链路「{name}」")));
        }
        self.validate_chain_hops(&hops)?;
        let chain = crate::domain::ProxyChain::new(name, hops);
        self.chains.push(chain.clone());
        Ok(chain)
    }

    pub fn update_chain(
        &mut self,
        id: &str,
        name: &str,
        hops: Vec<crate::domain::ChainHop>,
    ) -> AppResult<crate::domain::ProxyChain> {
        let name = name.trim();
        if name.is_empty() {
            return Err(AppError::Config("链路名称不能为空".into()));
        }
        if name.chars().count() > 64 {
            return Err(AppError::Config("链路名称过长（最多 64 字）".into()));
        }
        if self
            .chains
            .iter()
            .any(|chain| chain.id != id && chain.name.eq_ignore_ascii_case(name))
        {
            return Err(AppError::Config(format!("已存在同名链路「{name}」")));
        }
        self.validate_chain_hops(&hops)?;
        let chain = self
            .chains
            .iter_mut()
            .find(|chain| chain.id == id)
            .ok_or_else(|| AppError::NotFound(id.to_string()))?;
        chain.name = name.to_string();
        chain.hops = hops;
        Ok(chain.clone())
    }

    /// Chain ids this rule set effectively pins in the generated config —
    /// the same reference semantics the config builders use. A `chain_id`
    /// left over from an earlier strategy, or one inside a disabled/empty
    /// set or a disabled rule, produces no route and must not count as a
    /// reference. Keep in sync with `config::builder`: disabled/empty sets
    /// are skipped entirely, and only effective rules (the same shape as
    /// `inline_rule_is_effective`) emit per-rule outbounds.
    fn chain_refs_in_effective_config(set: &RuleSet) -> Vec<&str> {
        if !set.enabled || crate::config::rule_set_is_empty_for_config(set) {
            return Vec::new();
        }
        let mut refs: Vec<&str> = Vec::new();
        if set.strategy == RuleSetStrategy::Chain {
            if let Some(id) = set.chain_id.as_deref().filter(|s| !s.is_empty()) {
                refs.push(id);
            }
        }
        refs.extend(
            set.rules
                .iter()
                .filter(|r| {
                    r.enabled
                        && r.target == RuleTarget::Chain
                        && !r.payload.trim().is_empty()
                        && r.rule_type != RuleType::Geoip
                })
                .filter_map(|r| r.chain_id.as_deref().filter(|s| !s.is_empty())),
        );
        refs
    }

    /// Distinct rule-set names referencing each chain — the same reference
    /// detection `delete_chain`'s guard uses, filtered to references that
    /// actually reach the generated config (see
    /// [`Self::chain_refs_in_effective_config`]), deduped per set. Powers the
    /// chain list page's "used by N rule sets" hint so users can see deletion
    /// impact up front.
    pub fn chain_rule_usage(&self) -> std::collections::BTreeMap<String, Vec<String>> {
        let mut usage = std::collections::BTreeMap::<String, Vec<String>>::new();
        for set in &self.rule_sets {
            for id in Self::chain_refs_in_effective_config(set) {
                let names = usage.entry(id.to_string()).or_default();
                if !names.iter().any(|name| name == &set.name) {
                    names.push(set.name.clone());
                }
            }
        }
        usage
    }

    pub fn delete_chain(&mut self, id: &str) -> AppResult<()> {
        let referencing_rules: Vec<String> = self
            .rule_sets
            .iter()
            .filter(|set| Self::chain_refs_in_effective_config(set).contains(&id))
            .map(|set| set.name.clone())
            .collect();
        if !referencing_rules.is_empty() {
            let mut uniq = referencing_rules;
            uniq.sort();
            uniq.dedup();
            return Err(AppError::Config(format!(
                "链路被以下规则集引用，无法删除：{}",
                uniq.join("、")
            )));
        }
        let before = self.chains.len();
        self.chains.retain(|c| c.id != id);
        if self.chains.len() == before {
            return Err(AppError::NotFound(id.to_string()));
        }
        Ok(())
    }

    /// Structural validation: at least 2 hops (single-hop chains are just a
    /// node/pool pin — use `RuleTarget::Node`/keyword `Filter` directly), and
    /// every referenced node/pool id must exist.
    fn validate_chain_hops(&self, hops: &[crate::domain::ChainHop]) -> AppResult<()> {
        if hops.len() < 2 {
            return Err(AppError::Config(
                "链路至少需要 2 跳；单跳请直接选择节点".into(),
            ));
        }
        for hop in hops {
            match hop {
                crate::domain::ChainHop::Node { node_id } => {
                    if !self.nodes.iter().any(|stored| stored.node.id == *node_id) {
                        return Err(AppError::Config(format!(
                            "链路引用了不存在的节点 id：{node_id}"
                        )));
                    }
                }
                crate::domain::ChainHop::Pool { pool_id } => {
                    if !self.pools.iter().any(|pool| pool.id == *pool_id) {
                        return Err(AppError::Config(format!(
                            "链路引用了不存在的节点池 id：{pool_id}"
                        )));
                    }
                }
            }
        }
        Ok(())
    }

    /// Reorder rule sets by id list. Unknown ids ignored; missing ids appended at end.
    /// List order = match priority (first set matched first).
    pub fn reorder_rule_sets(&mut self, ordered_ids: &[String]) -> AppResult<()> {
        if ordered_ids.is_empty() {
            return Err(AppError::Config("ordered ids empty".into()));
        }
        let mut by_id: std::collections::HashMap<String, RuleSet> = self
            .rule_sets
            .drain(..)
            .map(|s| (s.id.clone(), s))
            .collect();
        let mut next = Vec::with_capacity(by_id.len());
        for id in ordered_ids {
            if let Some(s) = by_id.remove(id) {
                next.push(s);
            }
        }
        // Keep any sets not mentioned (shouldn't happen) at the end
        for (_, s) in by_id {
            next.push(s);
        }
        if next.is_empty() {
            return Err(AppError::Config("no rule sets after reorder".into()));
        }
        self.rule_sets = next;
        Ok(())
    }

    pub fn delete_rule_set(&mut self, id: &str) -> AppResult<()> {
        let before = self.rule_sets.len();
        self.rule_sets.retain(|set| set.id != id);
        if self.rule_sets.len() == before {
            return Err(AppError::NotFound(id.to_string()));
        }
        Ok(())
    }

    /// Restore **one** factory set to defaults. Only the bundled `system-*`
    /// remote rule sets are restorable — factory content is never loaded
    /// from disk, so legacy `builtin-*` list ids always error here.
    /// Returns the restored set plus stale cache files to delete after the
    /// core restart (the running core may still be reading them).
    pub fn reset_rule_set(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        set_id: &str,
    ) -> AppResult<(RuleSet, Vec<PathBuf>)> {
        let spec = builtin_remote_spec(set_id)
            .ok_or_else(|| AppError::Config("只能重置内置规则集".into()))?;
        self.reset_builtin_remote_set(app_data_dir, resource_dir, spec)
    }

    /// Restore one bundled remote rule set to factory defaults (name, url,
    /// target, interval) while keeping the user's `enabled` choice. The
    /// packaged `.srs` is re-copied to the stable cache path.
    fn reset_builtin_remote_set(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
        spec: &crate::domain::BuiltinRemoteRuleSpec,
    ) -> AppResult<(RuleSet, Vec<PathBuf>)> {
        let cache_dir = crate::builtin_remote_rules::cache_dir(app_data_dir);
        let mut stale = self.stale_cache_paths(spec.id, &cache_dir);
        let mut restored =
            crate::builtin_remote_rules::restore_set(app_data_dir, resource_dir, spec);
        if let Some(index) = self.rule_sets.iter().position(|x| x.id == spec.id) {
            restored.enabled = self.rule_sets[index].enabled;
            self.rule_sets[index] = restored.clone();
        } else {
            self.rule_sets.insert(0, restored.clone());
        }
        // The stable path is live again; only superseded caches are stale.
        let stable = crate::builtin_remote_rules::stable_cache_path(app_data_dir, spec);
        stale.retain(|path| *path != stable);
        Ok((restored, stale))
    }

    /// local_path of one set inside the cache dir, if it has one.
    fn stale_cache_paths(&self, set_id: &str, cache_dir: &Path) -> Vec<PathBuf> {
        self.rule_sets
            .iter()
            .find(|set| set.id == set_id)
            .and_then(|set| set.remote.as_ref())
            .and_then(|remote| remote.local_path.as_ref())
            .map(PathBuf::from)
            .filter(|path| path.parent() == Some(cache_dir))
            .into_iter()
            .collect()
    }

    /// Reset the three bundled remote rule sets to factory defaults. Legacy
    /// `builtin-*` list sets are intentionally untouched — recognized but no
    /// longer restored. Returns (restored sets, stale cache files, ids whose
    /// `.list` exports should be removed).
    pub fn reset_all_builtin_rule_sets(
        &mut self,
        app_data_dir: &Path,
        resource_dir: Option<&Path>,
    ) -> (Vec<RuleSet>, Vec<PathBuf>, Vec<String>) {
        let cache_dir = crate::builtin_remote_rules::cache_dir(app_data_dir);
        let mut stale = Vec::new();
        for spec in BUILTIN_REMOTE_RULE_SETS.iter() {
            stale.extend(self.stale_cache_paths(spec.id, &cache_dir));
        }
        let export_ids: Vec<String> = self
            .rule_sets
            .iter()
            .filter(|set| is_builtin_remote_id(&set.id))
            .map(|set| set.id.clone())
            .collect();
        self.rule_sets.retain(|set| !is_builtin_remote_id(&set.id));
        let mut restored = Vec::new();
        for (index, spec) in BUILTIN_REMOTE_RULE_SETS.iter().enumerate() {
            let set = crate::builtin_remote_rules::restore_set(app_data_dir, resource_dir, spec);
            self.rule_sets.insert(index, set.clone());
            restored.push(set);
        }
        let stable: std::collections::HashSet<PathBuf> = BUILTIN_REMOTE_RULE_SETS
            .iter()
            .map(|spec| crate::builtin_remote_rules::stable_cache_path(app_data_dir, spec))
            .collect();
        stale.retain(|path| !stable.contains(path));
        (restored, stale, export_ids)
    }
}

fn same_rules_ignoring_storage_fields(left: &[Rule], right: &[Rule]) -> bool {
    fn canonical(rules: &[Rule]) -> Vec<String> {
        let mut out: Vec<String> = rules
            .iter()
            .cloned()
            .map(|mut rule| {
                rule.id.clear();
                rule.ord = 0;
                serde_json::to_string(&rule).unwrap_or_default()
            })
            .collect();
        out.sort();
        out
    }
    canonical(left) == canonical(right)
}

struct PreviousSubscriptionNode {
    id: String,
    instance: String,
    identity: String,
    name: (String, String, String),
}

fn same_adoption_backend(left: &ProxyNode, right: &ProxyNode) -> bool {
    left.protocol != crate::domain::Protocol::Unknown
        && left.protocol == right.protocol
        && left.server == right.server
        && left.port == right.port
        && left.config == right.config
        && left.tls == right.tls
        && left.transport == right.transport
        && left.udp.unwrap_or(true) == right.udp.unwrap_or(true)
        && adoption_raw_extras(left)
            .zip(adoption_raw_extras(right))
            .is_some_and(|(left, right)| left == right)
}

/// Mihomo 原文可携带模型之外的链路/插件等参数，不能仅凭投影相同而合并。
/// 模型外字段须两边完全一致；无原文视为无额外参数，解析失败保持独立。
fn adoption_raw_extras(node: &ProxyNode) -> Option<serde_yaml::Mapping> {
    let Some(raw) = node.raw.as_deref() else {
        return Some(serde_yaml::Mapping::new());
    };
    let serde_yaml::Value::Mapping(mut fields) = serde_yaml::from_str(raw).ok()? else {
        return None;
    };
    fields.retain(|key, _| {
        !matches!(
            key.as_str(),
            Some(
                "name"
                    | "type"
                    | "server"
                    | "port"
                    | "udp"
                    | "password"
                    | "uuid"
                    | "username"
                    | "cipher"
                    | "tls"
                    | "servername"
                    | "sni"
                    | "skip-cert-verify"
                    | "alpn"
                    | "flow"
                    | "alterId"
                    | "alter-id"
                    | "security"
            )
        )
    });
    Some(fields)
}

fn subscription_match_key(node: &ProxyNode) -> (String, String, String) {
    // A legacy local rename kept its original Clash raw body. Use that source
    // name only for matching, never change the effective/display/share name.
    let name = node
        .raw
        .as_deref()
        .and_then(|raw| serde_yaml::from_str::<serde_yaml::Value>(raw).ok())
        .and_then(|value| {
            value
                .get("name")
                .and_then(serde_yaml::Value::as_str)
                .map(str::to_owned)
        })
        .unwrap_or_else(|| node.name.clone());
    (
        node.protocol.as_str().to_owned(),
        node.source.clone().unwrap_or_default(),
        name,
    )
}

fn merge_edit_value(
    base: Option<&Value>,
    local: Option<&Value>,
    latest: Option<&Value>,
) -> Option<Value> {
    if local == base {
        return latest.cloned();
    }
    if let (Some(Value::Object(base)), Some(Value::Object(local)), Some(Value::Object(latest))) =
        (base, local, latest)
    {
        // Tagged union variants must remain whole (e.g. Ws -> Grpc).
        if ["protocol", "type", "kind"]
            .iter()
            .any(|key| base.get(*key) != local.get(*key) || base.get(*key) != latest.get(*key))
        {
            return Some(Value::Object(local.clone()));
        }
        let keys: std::collections::BTreeSet<_> = base
            .keys()
            .chain(local.keys())
            .chain(latest.keys())
            .collect();
        let mut merged = Map::new();
        for key in keys {
            if let Some(value) = merge_edit_value(base.get(key), local.get(key), latest.get(key)) {
                merged.insert(key.clone(), value);
            }
        }
        return Some(Value::Object(merged));
    }
    // Arrays and explicitly added/removed fields are atomic local edits.
    local.cloned()
}

fn merge_node_edit(base: &ProxyNode, local: &ProxyNode, latest: &ProxyNode) -> ProxyNode {
    if local.protocol != base.protocol {
        return local.clone();
    }
    if latest.protocol != base.protocol {
        let mut merged = latest.clone();
        if local.name != base.name {
            merged.name = local.name.clone();
        }
        return merged;
    }
    let merged = (|| {
        let base = serde_json::to_value(base).ok()?;
        let local = serde_json::to_value(local).ok()?;
        let latest = serde_json::to_value(latest).ok()?;
        serde_json::from_value(merge_edit_value(Some(&base), Some(&local), Some(&latest))?).ok()
    })();
    // Corrupt/incompatible data must not discard an explicit local edit.
    merged.unwrap_or_else(|| local.clone())
}

fn parse_store(raw: &str) -> Result<AppStore, serde_json::Error> {
    let value: Value = serde_json::from_str(raw)?;
    Ok(store_from_json(value))
}

fn store_from_json(value: Value) -> AppStore {
    let mut store = AppStore::default();
    let Some(obj) = value.as_object() else {
        crate::app_log::warn(
            "storage",
            "store root is not an object; using defaults for missing fields",
        );
        return store;
    };

    if let Some(v) = obj.get("schema_version").and_then(Value::as_u64) {
        store.schema_version = v as u32;
    }

    let (subs, retained_subs) = split_known_items::<Subscription>(obj.get("subscriptions"));
    store.subscriptions = subs;
    store.retained_subscriptions = retained_subs;

    let (nodes, retained_nodes) = split_known_items::<StoredNode>(obj.get("nodes"));
    store.nodes = nodes;
    store.retained_nodes = retained_nodes;

    let (rules, retained_rules) = split_known_items::<Rule>(obj.get("rules"));
    store.rules = rules;
    store.retained_rules = retained_rules;

    let (rule_sets, retained_sets) = split_known_items::<RuleSet>(obj.get("rule_sets"));
    store.rule_sets = rule_sets;
    store.retained_rule_sets = retained_sets;

    let (pools, retained_pools) = split_known_items::<crate::domain::NodePool>(obj.get("pools"));
    store.pools = pools;
    store.retained_pools = retained_pools;

    let (chains, retained_chains) =
        split_known_items::<crate::domain::ProxyChain>(obj.get("chains"));
    store.chains = chains;
    store.retained_chains = retained_chains;

    if let Some(aliases) = obj.get("node_aliases") {
        match serde_json::from_value::<std::collections::BTreeMap<String, String>>(aliases.clone())
        {
            Ok(parsed) => store.node_aliases = parsed,
            Err(error) => crate::app_log::warn(
                "storage",
                format!("ignored unreadable node_aliases object ({error}); keeping defaults"),
            ),
        }
    }

    if let Some(order) = obj.get("node_order") {
        match serde_json::from_value(order.clone()) {
            Ok(order) => store.node_order = order,
            Err(error) => crate::app_log::warn(
                "storage",
                format!("ignored unreadable node_order ({error}); keeping defaults"),
            ),
        }
    }
    if let Some(value) = obj.get("appended_node_ids") {
        if let Ok(ids) = serde_json::from_value(value.clone()) {
            store.appended_node_ids = ids;
        }
    }
    if let Some(value) = obj.get("selected_nodes_by_subscription") {
        if let Ok(selected) = serde_json::from_value(value.clone()) {
            store.selected_nodes_by_subscription = selected;
        }
    }
    if let Some(value) = obj.get("mihomo_group_order") {
        if let Ok(order) = serde_json::from_value(value.clone()) {
            store.mihomo_group_order = order;
        }
    }
    if let Some(value) = obj.get("mihomo_template") {
        if let Ok(template) = serde_json::from_value(value.clone()) {
            store.mihomo_template = template;
        }
    }
    if let Some(value) = obj.get("mihomo_template_subscriptions") {
        if let Ok(ids) = serde_json::from_value(value.clone()) {
            store.mihomo_template_subscriptions = ids;
        }
    }
    if let Some(value) = obj.get("node_overrides") {
        if let Ok(overrides) = serde_json::from_value(value.clone()) {
            store.node_overrides = overrides;
        }
    }
    if let Some(value) = obj.get("node_override_bases") {
        if let Ok(bases) = serde_json::from_value(value.clone()) {
            store.node_override_bases = bases;
        }
    }
    if let Some(value) = obj.get("deleted_node_ids") {
        if let Ok(ids) = serde_json::from_value(value.clone()) {
            store.deleted_node_ids = ids;
        }
    }
    if let Some(favorites) = obj.get("favorite_nodes") {
        match serde_json::from_value::<std::collections::BTreeSet<String>>(favorites.clone()) {
            Ok(parsed) => store.favorite_nodes = parsed,
            Err(error) => crate::app_log::warn(
                "storage",
                format!("ignored unreadable favorite_nodes array ({error}); keeping defaults"),
            ),
        }
    }
    if let Some(settings) = obj.get("settings") {
        match serde_json::from_value::<AppSettings>(settings.clone()) {
            Ok(parsed) => store.settings = parsed,
            Err(error) => crate::app_log::warn(
                "storage",
                format!("ignored unreadable settings object ({error}); keeping defaults"),
            ),
        }
        // Recover each new preference independently even if a malformed or
        // incomplete legacy settings object cannot be decoded as a whole.
        if let Some(settings) = settings.as_object() {
            if let Some(value) = settings.get("preferred_core_type") {
                if let Ok(parsed) = serde_json::from_value(value.clone()) {
                    store.settings.preferred_core_type = parsed;
                }
            }
            if let Some(value) = settings.get("protocol_core_defaults") {
                if let Ok(parsed) = serde_json::from_value(value.clone()) {
                    store.settings.protocol_core_defaults = parsed;
                }
            }
            if let Some(value) = settings.get("node_core_overrides") {
                if let Ok(parsed) = serde_json::from_value(value.clone()) {
                    store.settings.node_core_overrides = parsed;
                }
            }
        }
    }
    if let Some(dns) = obj.get("dns") {
        match serde_json::from_value::<DnsSettings>(dns.clone()) {
            Ok(parsed) => store.dns = parsed,
            Err(error) => crate::app_log::warn(
                "storage",
                format!("ignored unreadable dns object ({error}); keeping defaults"),
            ),
        }
    }
    store.active_rule_set_id = obj
        .get("active_rule_set_id")
        .and_then(Value::as_str)
        .map(ToString::to_string);

    // Persisted per-node edits are authoritative, including names used for
    // listing, config generation and share URI/QR export after a reload.
    for entry in &mut store.nodes {
        if entry.node.latency_ms.is_some() || entry.node.latency_at.is_none() {
            entry.latency_error = None;
        } else {
            entry.latency_error = AppStore::safe_latency_error(entry.latency_error.as_deref());
        }
        let key = AppStore::node_override_key(&entry.subscription_id, &entry.node.id);
        if let Some(edited) = store.node_overrides.get(&key) {
            let mut effective = edited.clone();
            effective.id = entry.node.id.clone();
            effective.source = entry.node.source.clone();
            effective.latency_ms = entry.node.latency_ms;
            effective.latency_at = entry.node.latency_at;
            entry.node = effective;
        }
    }
    store
}

fn split_known_items<T: DeserializeOwned>(value: Option<&Value>) -> (Vec<T>, Vec<Value>) {
    let Some(Value::Array(items)) = value else {
        return (Vec::new(), Vec::new());
    };
    let mut known = Vec::with_capacity(items.len());
    let mut retained = Vec::new();
    for item in items {
        match serde_json::from_value::<T>(item.clone()) {
            Ok(parsed) => known.push(parsed),
            Err(error) => {
                crate::app_log::warn(
                    "storage",
                    format!("ignored unrecognized store item ({error}); keeping it on disk"),
                );
                retained.push(item.clone());
            }
        }
    }
    (known, retained)
}

fn serialize_store(store: &AppStore) -> Result<String, serde_json::Error> {
    let mut value = serde_json::to_value(store)?;
    if let Some(obj) = value.as_object_mut() {
        merge_retained(obj, "subscriptions", &store.retained_subscriptions);
        merge_retained(obj, "nodes", &store.retained_nodes);
        merge_retained(obj, "rules", &store.retained_rules);
        merge_retained(obj, "rule_sets", &store.retained_rule_sets);
        merge_retained(obj, "pools", &store.retained_pools);
        merge_retained(obj, "chains", &store.retained_chains);
    }
    serde_json::to_string_pretty(&value)
}

fn merge_retained(obj: &mut Map<String, Value>, key: &str, extra: &[Value]) {
    if extra.is_empty() {
        return;
    }
    let slot = obj.entry(key).or_insert_with(|| Value::Array(Vec::new()));
    if let Value::Array(items) = slot {
        items.extend(extra.iter().cloned());
    }
}

fn snapshot_candidates(path: &Path) -> Vec<PathBuf> {
    let mut out = vec![backup_path(path)];
    if let Some(directory) = path.parent() {
        if let Ok(entries) = fs::read_dir(directory) {
            let mut snapshots: Vec<PathBuf> = entries
                .filter_map(Result::ok)
                .map(|entry| entry.path())
                .filter(|entry| {
                    entry
                        .file_name()
                        .and_then(|name| name.to_str())
                        .is_some_and(|name| name.starts_with("store.corrupt-"))
                })
                .collect();
            snapshots.sort_by_key(|entry| {
                std::cmp::Reverse(
                    entry
                        .metadata()
                        .and_then(|metadata| metadata.modified())
                        .ok(),
                )
            });
            out.extend(snapshots);
        }
    }
    out
}

fn load_valid_snapshot(path: &Path) -> Option<(AppStore, String, PathBuf)> {
    load_richer_snapshot(path, 0).or_else(|| {
        for candidate in snapshot_candidates(path) {
            let Ok(raw) = fs::read_to_string(&candidate) else {
                continue;
            };
            if let Ok(store) = parse_store(&raw) {
                return Some((store, raw, candidate));
            }
        }
        None
    })
}

fn load_richer_snapshot(path: &Path, min_subs: usize) -> Option<(AppStore, String, PathBuf)> {
    for candidate in snapshot_candidates(path) {
        let Ok(raw) = fs::read_to_string(&candidate) else {
            continue;
        };
        let Ok(store) = parse_store(&raw) else {
            continue;
        };
        if store.subscriptions.len() > min_subs {
            return Some((store, raw, candidate));
        }
    }
    None
}

fn backup_path(path: &Path) -> PathBuf {
    path.with_file_name(STORE_BACKUP_NAME)
}

fn quarantine_corrupt_store(path: &Path, raw: &str) -> AppResult<PathBuf> {
    let timestamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let quarantine = path.with_file_name(format!(
        "store.corrupt-{}-{timestamp}.json",
        std::process::id()
    ));
    fs::write(&quarantine, raw)?;
    if let Some(directory) = path.parent() {
        let _ = prune_corrupt_snapshots(directory, MAX_CORRUPT_SNAPSHOTS);
    }
    Ok(quarantine)
}

fn prune_corrupt_snapshots(directory: &Path, keep: usize) -> std::io::Result<()> {
    let mut snapshots: Vec<_> = fs::read_dir(directory)?
        .filter_map(Result::ok)
        .filter(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with("store.corrupt-"))
        })
        .collect();
    snapshots.sort_by_key(|entry| {
        entry
            .metadata()
            .and_then(|metadata| metadata.modified())
            .ok()
    });
    let remove_count = snapshots.len().saturating_sub(keep);
    for entry in snapshots.into_iter().take(remove_count) {
        fs::remove_file(entry.path())?;
    }
    Ok(())
}

fn replace_file(path: &Path, raw: &[u8]) -> AppResult<()> {
    let extension = path
        .extension()
        .and_then(|extension| extension.to_str())
        .unwrap_or("json");
    let tmp = path.with_extension(format!("{extension}.tmp"));
    fs::write(&tmp, raw)?;
    if let Err(error) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(error.into());
    }
    Ok(())
}

pub fn default_store_path(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("data").join("store.json")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn display_order_survives_store_serialization() {
        let mut store = AppStore::default();
        store.node_order = vec!["second".into(), "first".into()];
        let restored = parse_store(&serde_json::to_string(&store).unwrap()).unwrap();
        assert_eq!(restored.node_order, store.node_order);
        assert!(parse_store("{}").unwrap().node_order.is_empty());
    }
    use crate::domain::RuleType;

    fn test_store_path(name: &str) -> PathBuf {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir()
            .join(format!(
                "satelite-store-{name}-{}-{nonce}",
                std::process::id()
            ))
            .join("store.json")
    }

    fn corrupt_snapshots(path: &Path) -> Vec<PathBuf> {
        fs::read_dir(path.parent().unwrap())
            .unwrap()
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .filter(|entry| {
                entry
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| name.starts_with("store.corrupt-"))
            })
            .collect()
    }

    #[test]
    fn load_self_heals_duplicate_node_ids() {
        use crate::domain::{Protocol, ProtocolConfig, ProxyNode};
        let mk = |id: &str, password: &str| StoredNode {
            subscription_id: "sub-1".into(),
            node: ProxyNode {
                id: id.into(),
                name: "香港 01".into(),
                protocol: Protocol::Shadowsocks,
                server: "example.com".into(),
                port: 8388,
                tls: None,
                transport: None,
                udp: None,
                config: ProtocolConfig::Shadowsocks {
                    method: "aes-128-gcm".into(),
                    password: password.into(),
                    plugin: None,
                    plugin_opts: None,
                    shadow_tls: None,
                },
                source: None,
                raw: None,
                latency_ms: None,
                latency_at: None,
                server_dns: None,
            },
            latency_method: None,
            latency_error: None,
        };
        // Legacy collision: same server/port/protocol, different creds, but
        // manually assigned the same id (simulating stale/corrupt data).
        let base = ProxyNode::compute_id(
            "example.com",
            8388,
            Protocol::Shadowsocks,
            "aes-128-gcm|pass-a",
        );
        let path = test_store_path("dup-ids");
        let mut store = AppStore::default();
        store.nodes.push(mk(&base, "pass-a"));
        store.nodes.push(mk(&base, "pass-b"));
        store.save(&path).unwrap();

        let loaded = AppStore::load(&path, None).unwrap();
        assert_eq!(loaded.nodes.len(), 2);
        assert_ne!(loaded.nodes[0].node.id, loaded.nodes[1].node.id);
        assert_ne!(loaded.nodes[0].node.id[..16], loaded.nodes[1].node.id[..16]);
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn batch_set_rule_targets_node_and_smart_set_whole_set_strategies() {
        use crate::domain::{
            Protocol, ProtocolConfig, ProxyNode, Rule, RuleSet, RuleSetStrategy, RuleTarget,
            RuleType,
        };
        let mut store = AppStore::default();
        let node = ProxyNode {
            id: "node-1".into(),
            name: "东京 01".into(),
            protocol: Protocol::Shadowsocks,
            server: "example.com".into(),
            port: 8388,
            tls: None,
            transport: None,
            udp: None,
            config: ProtocolConfig::Shadowsocks {
                method: "aes-256-gcm".into(),
                password: "x".into(),
                plugin: None,
                plugin_opts: None,
                shadow_tls: None,
            },
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        };
        store.nodes.push(StoredNode {
            subscription_id: "sub".into(),
            node,
            latency_method: None,
            latency_error: None,
        });
        let set = RuleSet::new_user(
            "批量集",
            vec![
                Rule::new(RuleType::DomainSuffix, "a.com".into(), RuleTarget::Proxy, 1),
                Rule::new(
                    RuleType::DomainSuffix,
                    "b.com".into(),
                    RuleTarget::Direct,
                    2,
                ),
            ],
        );
        store.rule_sets = vec![set];
        let id = store.rule_sets[0].id.clone();

        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Node,
                Some("node-1".into()),
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        // Batch node → whole-set Node strategy + set-level pin; every local
        // rule carries the same pin for per-row display.
        assert_eq!(updated.strategy, RuleSetStrategy::Node);
        assert_eq!(updated.node_id.as_deref(), Some("node-1"));
        assert_eq!(updated.node_name.as_deref(), Some("东京 01"));
        assert!(updated.rules.iter().all(|r| {
            r.target == RuleTarget::Node
                && r.node_id.as_deref() == Some("node-1")
                && r.node_name.as_deref() == Some("东京 01")
        }));

        // Batch keywords → whole-set Filter strategy with set-level filters.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Smart,
                None,
                vec![],
                vec!["东京".into(), "东京 ".into()],
                vec!["香港".into()],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Filter);
        assert_eq!(updated.smart_include, vec!["东京".to_string()]);
        assert_eq!(updated.smart_exclude, vec!["香港".to_string()]);
        assert!(updated.node_id.is_none());
        assert!(updated.rules.iter().all(|r| {
            r.target == RuleTarget::Smart
                && r.smart_include == vec!["东京".to_string()]
                && r.smart_exclude == vec!["香港".to_string()]
        }));

        // Include/exclude overlap is rejected.
        assert!(store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Smart,
                None,
                vec![],
                vec!["东京".into()],
                vec!["东京".into()],
                None,
                None,
            )
            .is_err());

        // Batch to direct collapses back to a plain uniform strategy and
        // clears the set-level pin / filters.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Direct,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Direct);
        assert!(updated.node_id.is_none());
        assert!(updated.smart_include.is_empty());
        assert!(updated
            .rules
            .iter()
            .all(|r| r.target == RuleTarget::Direct && r.node_id.is_none()));
    }

    #[test]
    fn batch_set_rule_targets_multi_node_pool() {
        use crate::domain::{
            Protocol, ProtocolConfig, ProxyNode, Rule, RuleSet, RuleSetStrategy, RuleTarget,
            RuleType,
        };
        let mk_node = |id: &str, name: &str, port: u16| StoredNode {
            subscription_id: "sub".into(),
            node: ProxyNode {
                id: id.into(),
                name: name.into(),
                protocol: Protocol::Shadowsocks,
                server: "example.com".into(),
                port,
                tls: None,
                transport: None,
                udp: None,
                config: ProtocolConfig::Shadowsocks {
                    method: "aes-256-gcm".into(),
                    password: "x".into(),
                    plugin: None,
                    plugin_opts: None,
                    shadow_tls: None,
                },
                source: None,
                raw: None,
                latency_ms: None,
                latency_at: None,
                server_dns: None,
            },
            latency_method: None,
            latency_error: None,
        };
        let mut store = AppStore::default();
        store.nodes.push(mk_node("node-1", "东京 01", 8388));
        store.nodes.push(mk_node("node-2", "香港 01", 8389));
        store.nodes.push(mk_node("node-3", "新加坡 01", 8390));
        let set = RuleSet::new_user(
            "多选池",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "a.com".into(),
                RuleTarget::Proxy,
                1,
            )],
        );
        store.rule_sets = vec![set];
        let id = store.rule_sets[0].id.clone();

        // 2+ picks → explicit pool: node_ids holds the members (deduped),
        // node_id keeps the first for display/legacy paths.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Node,
                None,
                vec!["node-2".into(), "node-1".into(), "node-2".into()],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Node);
        assert!(updated.is_node_pool());
        assert_eq!(
            updated.node_ids,
            vec!["node-2".to_string(), "node-1".to_string()]
        );
        assert_eq!(updated.node_id.as_deref(), Some("node-2"));
        assert_eq!(updated.node_name.as_deref(), Some("香港 01"));

        // A single pick via node_ids collapses to the legacy single-pin shape.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Node,
                None,
                vec!["node-1".into()],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert!(!updated.is_node_pool());
        assert!(updated.node_ids.is_empty());
        assert_eq!(updated.node_id.as_deref(), Some("node-1"));

        // Unknown member ids are rejected outright.
        assert!(store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Node,
                None,
                vec!["node-1".into(), "missing".into()],
                vec![],
                vec![],
                None,
                None,
            )
            .is_err());
    }

    #[test]
    fn batch_set_rule_targets_routes_remote_whole_set() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        let set = store
            .create_remote_rule_set(
                "远程集",
                "https://example.com/rules.json",
                RuleTarget::Proxy,
                "1h",
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();

        let (updated, _) = store
            .batch_set_rule_targets(
                &set.id,
                RuleTarget::Direct,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Direct);
        assert_eq!(
            updated.remote.expect("remote config").target,
            RuleTarget::Direct
        );

        // Remote sets support the whole-set node pin / keyword filters too.
        let node_pin = crate::domain::ProxyNode {
            id: "n1".into(),
            name: "东京 01".into(),
            protocol: crate::domain::Protocol::Shadowsocks,
            server: "example.com".into(),
            port: 8388,
            tls: None,
            transport: None,
            udp: None,
            config: crate::domain::ProtocolConfig::Shadowsocks {
                method: "aes-256-gcm".into(),
                password: "x".into(),
                plugin: None,
                plugin_opts: None,
                shadow_tls: None,
            },
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        };
        store.nodes.push(StoredNode {
            subscription_id: "sub".into(),
            node: node_pin,
            latency_method: None,
            latency_error: None,
        });
        let (updated, _) = store
            .batch_set_rule_targets(
                &set.id,
                RuleTarget::Node,
                Some("n1".into()),
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Node);
        assert_eq!(updated.node_id.as_deref(), Some("n1"));
        assert_eq!(
            updated.remote.expect("remote config").target,
            RuleTarget::Node
        );

        let (updated, _) = store
            .batch_set_rule_targets(
                &set.id,
                RuleTarget::Smart,
                None,
                vec![],
                vec!["东京".into()],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Filter);
        assert_eq!(updated.smart_include, vec!["东京".to_string()]);
        assert_eq!(
            updated.remote.expect("remote config").target,
            RuleTarget::Smart
        );
    }

    #[test]
    fn batch_set_rule_targets_subscription_builds_whole_set_pool() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        let sub_a = sample_url_sub("a");
        let sub_a_id = sub_a.id.clone();
        store.subscriptions.push(sub_a);
        store.subscriptions.push(sample_url_sub("b"));
        store.nodes.push(stored_node(&sub_a_id, "node-a"));
        let set = RuleSet::new_user(
            "订阅池集",
            vec![
                Rule::new(RuleType::DomainSuffix, "a.com".into(), RuleTarget::Proxy, 1),
                Rule::new(
                    RuleType::DomainSuffix,
                    "b.com".into(),
                    RuleTarget::Direct,
                    2,
                ),
            ],
        );
        store.rule_sets = vec![set];
        let id = store.rule_sets[0].id.clone();

        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some(sub_a_id.clone()),
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Subscription);
        assert!(updated.is_pool());
        assert_eq!(updated.subscription_id.as_deref(), Some(sub_a_id.as_str()));
        assert_eq!(updated.subscription_name.as_deref(), Some("a"));
        // DNS pairing follows the route like every proxied strategy.
        assert_eq!(updated.dns_strategy, RuleSetDnsStrategy::Remote);
        // Every rule follows the set-level pool and carries the ref for
        // per-row display; no other whole-set parameter lingers.
        assert!(updated.node_id.is_none());
        assert!(updated.smart_include.is_empty());
        assert!(updated.rules.iter().all(|r| {
            r.target == RuleTarget::Subscription
                && r.subscription_id.as_deref() == Some(sub_a_id.as_str())
                && r.subscription_name.as_deref() == Some("a")
                && r.node_id.is_none()
        }));

        // Flipping to a plain strategy drops the subscription ref everywhere.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Proxy,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Proxy);
        assert!(updated.subscription_id.is_none());
        assert!(updated.subscription_name.is_none());
        assert!(updated.rules.iter().all(|r| {
            r.target == RuleTarget::Proxy
                && r.subscription_id.is_none()
                && r.subscription_name.is_none()
        }));
    }

    #[test]
    fn batch_set_rule_targets_keeps_the_keyword_narrowing_of_a_subscription_pool() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        let sub_a = sample_url_sub("a");
        let sub_a_id = sub_a.id.clone();
        store.subscriptions.push(sub_a);
        store.rule_sets = vec![RuleSet::new_user(
            "订阅 + 白名单",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "a.com".into(),
                RuleTarget::Proxy,
                1,
            )],
        )];
        let id = store.rule_sets[0].id.clone();

        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec!["HK".into(), " hk ".into()],
                vec!["过期".into()],
                None,
                Some(sub_a_id.clone()),
            )
            .unwrap();
        // The compound route keeps both halves — the subscription ref and
        // the normalized keyword narrowing — on the set and on every rule.
        assert_eq!(updated.strategy, RuleSetStrategy::Subscription);
        assert!(updated.is_pool());
        assert_eq!(updated.subscription_id.as_deref(), Some(sub_a_id.as_str()));
        assert_eq!(updated.smart_include, vec!["HK".to_string()]);
        assert_eq!(updated.smart_exclude, vec!["过期".to_string()]);
        assert!(updated.rules.iter().all(|r| {
            r.target == RuleTarget::Subscription
                && r.subscription_id.as_deref() == Some(sub_a_id.as_str())
                && r.smart_include == vec!["HK".to_string()]
                && r.smart_exclude == vec!["过期".to_string()]
        }));

        // Overlapping keywords are rejected exactly like a keyword pool's.
        assert!(store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec!["HK".into()],
                vec!["hk".into()],
                None,
                Some(sub_a_id.clone()),
            )
            .is_err());

        // Re-applying the route without keywords (a caller that only switches
        // the subscription) drops the narrowing: the parameters are explicit.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some(sub_a_id.clone()),
            )
            .unwrap();
        assert!(updated.smart_include.is_empty());
        assert!(updated.smart_exclude.is_empty());

        // Flipping to a plain strategy clears both halves everywhere.
        let (updated, _) = store
            .batch_set_rule_targets(
                &id,
                RuleTarget::Proxy,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert!(updated.subscription_id.is_none());
        assert!(updated.smart_include.is_empty() && updated.smart_exclude.is_empty());
        assert!(updated.rules.iter().all(|r| {
            r.subscription_id.is_none() && r.smart_include.is_empty() && r.smart_exclude.is_empty()
        }));
    }

    #[test]
    fn remote_set_routes_whole_set_through_a_subscription_pool() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        let sub_b = sample_url_sub("b");
        let sub_b_id = sub_b.id.clone();
        store.subscriptions.push(sub_b);
        let set = store
            .create_remote_rule_set(
                "海外订阅池",
                "https://example.com/rules.json",
                RuleTarget::Proxy,
                "disabled",
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        let (updated, _) = store
            .batch_set_rule_targets(
                &set.id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some(sub_b_id.clone()),
            )
            .unwrap();
        assert_eq!(updated.strategy, RuleSetStrategy::Subscription);
        assert_eq!(updated.subscription_id.as_deref(), Some(sub_b_id.as_str()));
        // The remote config's own target mirror follows the strategy.
        assert_eq!(
            updated.remote.as_ref().map(|remote| remote.target.clone()),
            Some(RuleTarget::Subscription)
        );
    }

    #[test]
    fn subscription_route_validates_its_subscription() {
        use crate::domain::{CustomConfigKind, RuleTarget, SubscriptionSource};
        let mut store = AppStore::default();
        let set = RuleSet::new_user("订阅池集", vec![]);
        store.rule_sets = vec![set];
        let id = store.rule_sets[0].id.clone();
        let apply = |store: &mut AppStore, subscription: Option<String>| {
            store.batch_set_rule_targets(
                &id,
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                subscription,
            )
        };

        // Nothing picked.
        let error = apply(&mut store, None).unwrap_err().to_string();
        assert!(error.contains("请选择订阅"), "{error}");
        // Unknown id.
        let error = apply(&mut store, Some("no-such-sub".into()))
            .unwrap_err()
            .to_string();
        assert!(error.contains("指定的订阅不存在"), "{error}");
        // A custom config carries no nodes and cannot form a pool.
        let mut custom = sample_url_sub("custom");
        custom.source = SubscriptionSource::Custom {
            content: "{}".into(),
            kind: CustomConfigKind::Singbox,
        };
        let custom_id = custom.id.clone();
        store.subscriptions.push(custom);
        let error = apply(&mut store, Some(custom_id.clone()))
            .unwrap_err()
            .to_string();
        assert!(error.contains("自定义配置没有节点"), "{error}");
        // None of the rejected attempts touched the set.
        assert_eq!(store.rule_sets[0].strategy, RuleSetStrategy::Proxy);
        assert!(store.rule_sets[0].subscription_id.is_none());

        // A disabled subscription is accepted: enabling it later revives the
        // pool without touching the rule.
        let mut off = sample_url_sub("off");
        off.enabled = false;
        let off_id = off.id.clone();
        store.subscriptions.push(off);
        let (updated, _) = apply(&mut store, Some(off_id.clone())).unwrap();
        assert_eq!(updated.subscription_id.as_deref(), Some(off_id.as_str()));
    }

    #[test]
    fn create_rule_sets_carry_an_initial_subscription_pool() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        store.subscriptions.push(sample_url_sub("a"));
        let set = store
            .create_local_rule_set(
                "本地订阅池",
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some("id-a".into()),
            )
            .unwrap();
        assert_eq!(set.strategy, RuleSetStrategy::Subscription);
        assert_eq!(set.subscription_id.as_deref(), Some("id-a"));
        assert_eq!(set.subscription_name.as_deref(), Some("a"));
        assert!(!set.enabled, "new local sets still start disabled");

        let set = store
            .create_remote_rule_set(
                "远程订阅池",
                "https://example.com/rules.json",
                RuleTarget::Subscription,
                "disabled",
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some("id-a".into()),
            )
            .unwrap();
        assert_eq!(set.strategy, RuleSetStrategy::Subscription);
        assert_eq!(
            set.remote.as_ref().map(|remote| remote.target.clone()),
            Some(RuleTarget::Subscription)
        );

        // The same validation guards creation.
        assert!(store
            .create_local_rule_set(
                "缺订阅",
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some("id-missing".into()),
            )
            .is_err());
    }

    #[test]
    fn subscription_refs_survive_a_save_load_roundtrip() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let path = test_store_path("subscription-pool-roundtrip");
        let mut store = AppStore::default();
        store.subscriptions.push(sample_url_sub("a"));
        store
            .create_local_rule_set(
                "订阅池",
                RuleTarget::Subscription,
                None,
                vec![],
                vec![],
                vec![],
                None,
                Some("id-a".into()),
            )
            .unwrap();

        // Loading a store saved from `default()` runs the legacy migrations,
        // which insert the bundled remote sets at the front — look the set
        // up by id rather than by position.
        let id = store
            .rule_sets
            .iter()
            .find(|set| set.name == "订阅池")
            .expect("created set")
            .id
            .clone();
        store.save(&path).unwrap();
        let reloaded = AppStore::load(&path, None).unwrap();
        let set = reloaded
            .rule_sets
            .iter()
            .find(|set| set.id == id)
            .expect("subscription pool set survives the roundtrip");
        assert_eq!(set.strategy, RuleSetStrategy::Subscription);
        assert_eq!(set.subscription_id.as_deref(), Some("id-a"));
        assert_eq!(set.subscription_name.as_deref(), Some("a"));
        assert!(set.is_pool());

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn enabled_node_subscriptions_tracks_enabled_profiles() {
        let mut store = AppStore::default();
        store.subscriptions.push(sample_url_sub("a"));
        let mut off = sample_url_sub("b");
        off.enabled = false;
        store.subscriptions.push(off);
        store.nodes.push(stored_node("id-a", "node-a"));
        store.nodes.push(stored_node("id-b", "node-b"));

        let subs = store.enabled_node_subscriptions();
        assert_eq!(subs.get("node-a").map(String::as_str), Some("id-a"));
        assert!(subs.get("node-b").is_none(), "disabled subscription");
        // Exactly the membership of the node list the generators receive.
        assert_eq!(subs.len(), store.enabled_nodes().len());
    }

    #[test]
    fn create_local_rule_set_applies_initial_strategy() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        let set = store
            .create_local_rule_set(
                "本地直连集",
                RuleTarget::Direct,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(set.strategy, RuleSetStrategy::Direct);
        // DNS pairing follows the same recommendation as a strategy flip.
        assert_eq!(
            set.dns_strategy,
            RuleSetStrategy::Direct.recommended_dns_strategy().unwrap()
        );
        assert!(store.rule_sets[0].id == set.id, "new set lands on top");
    }

    #[test]
    fn create_local_rule_set_smart_pairs_remote_dns() {
        use crate::domain::{RuleSetStrategy, RuleTarget};
        let mut store = AppStore::default();
        // Keyword target creates a whole-set Filter (per-rule pools stay a
        // Mixed-only concern).
        let set = store
            .create_local_rule_set(
                "过滤集",
                RuleTarget::Smart,
                None,
                vec![],
                vec!["东京".into()],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(set.strategy, RuleSetStrategy::Filter);
        assert_eq!(set.smart_include, vec!["东京".to_string()]);
        assert_eq!(
            set.dns_strategy,
            RuleSetStrategy::Filter.recommended_dns_strategy().unwrap()
        );
    }

    #[test]
    fn new_sets_start_disabled_and_empty_sets_cannot_be_enabled() {
        use crate::domain::{Rule, RuleTarget, RuleType};
        let mut store = AppStore::default();
        let local = store
            .create_local_rule_set(
                "新本地",
                RuleTarget::Proxy,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert!(!local.enabled, "new local sets start disabled");
        assert!(
            store.set_rule_set_enabled(&local.id, true).is_err(),
            "empty local set cannot be enabled"
        );

        // One effective rule unlocks enabling.
        store
            .upsert_rule_in_set(
                &local.id,
                Rule::new(RuleType::DomainSuffix, "a.com".into(), RuleTarget::Proxy, 1),
            )
            .unwrap();
        store.set_rule_set_enabled(&local.id, true).unwrap();
        assert!(store.get_rule_set(&local.id).unwrap().enabled);
        // Disabling a populated set stays allowed.
        store.set_rule_set_enabled(&local.id, false).unwrap();

        let remote = store
            .create_remote_rule_set(
                "新远程",
                "https://example.com/r.json",
                RuleTarget::Proxy,
                "1h",
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert!(!remote.enabled, "new remote sets start disabled");
        // No downloaded cache file yet → still empty for config purposes.
        assert!(store.set_rule_set_enabled(&remote.id, true).is_err());
    }

    #[test]
    fn v6_load_writes_pre_v6_backup_and_migrates() {
        use crate::domain::{Rule, RuleSet, RuleSetStrategy, RuleTarget, RuleType};
        let path = test_store_path("pre-v6");
        let mut store = AppStore::default();
        store.schema_version = 5;
        let mut set = RuleSet::new_user(
            "v5集",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "a.com".into(),
                RuleTarget::Direct,
                1,
            )],
        );
        set.strategy = RuleSetStrategy::Proxy;
        store.rule_sets = vec![set];
        store.save(&path).unwrap();

        let loaded = AppStore::load(&path, None).unwrap();
        assert_eq!(loaded.schema_version, 10);
        let pre_v6 = path.with_file_name("store.pre-v6.backup.json");
        assert!(
            pre_v6.exists(),
            "pre-v6 snapshot must be written on upgrade"
        );
        let snap = parse_store(&fs::read_to_string(&pre_v6).unwrap()).unwrap();
        assert_eq!(snap.schema_version, 5);
        // Reloading the migrated store must not resurrect the backup logic.
        fs::remove_file(&pre_v6).unwrap();
        let again = AppStore::load(&path, None).unwrap();
        assert_eq!(again.schema_version, 10);
        assert!(!pre_v6.exists(), "v6 store skips the backup on reload");

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn save_preserves_the_previous_valid_store() {
        let path = test_store_path("backup");
        let mut store = AppStore::default();
        store.settings.mixed_port = 2101;
        store.save(&path).unwrap();
        store.settings.mixed_port = 2102;
        store.save(&path).unwrap();

        let current = parse_store(&fs::read_to_string(&path).unwrap()).unwrap();
        let backup = parse_store(&fs::read_to_string(backup_path(&path)).unwrap()).unwrap();
        assert_eq!(current.settings.mixed_port, 2102);
        assert_eq!(backup.settings.mixed_port, 2101);

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn load_recovers_a_corrupt_store_from_backup() {
        let path = test_store_path("recover");
        let mut store = AppStore::default();
        store.settings.mixed_port = 2201;
        store.save(&path).unwrap();
        store.settings.mixed_port = 2202;
        store.save(&path).unwrap();
        fs::write(&path, "{broken").unwrap();

        let recovered = AppStore::load(&path, None).unwrap();
        assert_eq!(recovered.settings.mixed_port, 2201);
        assert_eq!(corrupt_snapshots(&path).len(), 1);
        assert!(parse_store(&fs::read_to_string(&path).unwrap()).is_ok());

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    fn selection_memory_store() -> AppStore {
        let mut store = AppStore::default();
        store.subscriptions = vec![sample_url_sub("a"), sample_url_sub("b")];
        store.subscriptions[1].enabled = false;
        store.nodes = vec![
            stored_node("id-a", "a1"),
            stored_node("id-a", "a2"),
            stored_node("id-b", "b1"),
            stored_node("id-b", "b2"),
        ];
        store.settings.current_node_id = Some("a2".into());
        store
    }

    #[test]
    fn profile_switch_restores_each_profiles_last_node() {
        let mut store = selection_memory_store();
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b1"));
        store.settings.current_node_id = Some("b2".into());
        store.activate_subscription("id-a").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b2"));
    }

    #[test]
    fn profile_selection_survives_persistence_and_rename() {
        let mut store = selection_memory_store();
        store.rename_node("a2", "已改名".into()).unwrap();
        store.activate_subscription("id-b").unwrap();
        let mut restored = parse_store(&serialize_store(&store).unwrap()).unwrap();
        restored.ensure_subscription_enable_policy();
        restored.activate_subscription("id-a").unwrap();
        assert_eq!(restored.settings.current_node_id.as_deref(), Some("a2"));
        assert_eq!(restored.find_node("a2").unwrap().name, "已改名");
    }

    #[test]
    fn deleted_remembered_node_falls_back_and_empty_profile_clears_selection() {
        let mut store = selection_memory_store();
        store.activate_subscription("id-b").unwrap();
        store.delete_node("a2").unwrap();
        assert!(!store.selected_nodes_by_subscription.contains_key("id-a"));
        store.activate_subscription("id-a").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a1"));
        store.delete_node("a1").unwrap();
        assert_eq!(store.settings.current_node_id, None);
        store.remove_subscription("id-a").unwrap();
        assert!(!store.selected_nodes_by_subscription.contains_key("id-a"));
    }

    #[test]
    fn mixed_profiles_preserve_valid_current_node_and_auto_mode() {
        let mut store = selection_memory_store();
        store.settings.auto_select = crate::domain::AutoSelectMode::Kernel;
        store.set_mix_mode(true).unwrap();
        store
            .selected_nodes_by_subscription
            .insert("id-b".into(), "b2".into());
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
        store.activate_subscription("id-a").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b2"));
        assert_eq!(
            store.settings.auto_select,
            crate::domain::AutoSelectMode::Kernel
        );
    }

    #[test]
    fn selection_memory_rejects_cross_profile_ids_and_loads_legacy_data() {
        let mut store = selection_memory_store();
        store
            .selected_nodes_by_subscription
            .insert("id-b".into(), "a2".into());
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b1"));
        let mut value = serde_json::to_value(selection_memory_store()).unwrap();
        value
            .as_object_mut()
            .unwrap()
            .remove("selected_nodes_by_subscription");
        let mut legacy = store_from_json(value);
        legacy.ensure_subscription_enable_policy();
        legacy.activate_subscription("id-b").unwrap();
        legacy.activate_subscription("id-a").unwrap();
        assert_eq!(legacy.settings.current_node_id.as_deref(), Some("a2"));
    }

    #[test]
    fn refreshing_inactive_profile_retains_selection_for_stable_node_id() {
        let mut store = selection_memory_store();
        store.activate_subscription("id-b").unwrap();
        let mut profile = sample_url_sub("a");
        profile.enabled = false;
        let mut renamed = store.find_node("a2").unwrap().clone();
        renamed.name = "订阅更名".into();
        store
            .upsert_subscription(
                profile,
                vec![store.find_node("a1").unwrap().clone(), renamed],
            )
            .unwrap();
        store.activate_subscription("id-a").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
        assert_eq!(store.find_node("a2").unwrap().name, "订阅更名");
    }

    #[test]
    fn mihomo_template_is_new_profile_only_and_persists_with_group_order() {
        let mut store = AppStore::default();
        let old = sample_url_sub("existing");
        store.subscriptions.push(old.clone());
        store.upsert_subscription(old.clone(), vec![]).unwrap();
        assert!(!store.mihomo_template_subscriptions.contains(&old.id));
        let new = sample_url_sub("new");
        store.upsert_subscription(new.clone(), vec![]).unwrap();
        assert!(store.mihomo_template_subscriptions.contains(&new.id));
        store.mihomo_group_order = vec!["🤖 AI 域名".into(), "proxy".into()];
        store.mihomo_template.url = "https://example.com/my.ini".into();
        let restored = store_from_json(serde_json::to_value(&store).unwrap());
        assert_eq!(restored.mihomo_template, store.mihomo_template);
        assert_eq!(restored.mihomo_group_order, store.mihomo_group_order);
        assert_eq!(
            restored.mihomo_template_subscriptions,
            store.mihomo_template_subscriptions
        );
        let legacy = store_from_json(serde_json::json!({ "subscriptions": [old] }));
        assert!(legacy.mihomo_template_subscriptions.is_empty());
        assert_eq!(
            legacy.mihomo_template,
            crate::domain::MihomoTemplate::default()
        );
    }

    #[test]
    fn inactive_template_import_keeps_legacy_smart_mode_until_activation() {
        let mut store = AppStore::default();
        store.settings.core_type = "mihomo".into();
        store.settings.auto_select = crate::domain::AutoSelectMode::Smart;
        store.subscriptions.push(sample_url_sub("existing"));
        let mut added = sample_url_sub("new");
        added.enabled = false;
        store.upsert_subscription(added.clone(), vec![]).unwrap();
        assert_eq!(
            store.settings.auto_select,
            crate::domain::AutoSelectMode::Smart
        );
        store.activate_subscription(&added.id).unwrap();
        assert_eq!(
            store.settings.auto_select,
            crate::domain::AutoSelectMode::Off
        );
    }

    fn sample_url_sub(name: &str) -> Subscription {
        Subscription {
            id: format!("id-{name}"),
            name: name.into(),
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
        }
    }

    fn stored_node(sub_id: &str, node_id: &str) -> StoredNode {
        StoredNode {
            subscription_id: sub_id.into(),
            node: crate::domain::ProxyNode {
                id: node_id.into(),
                name: node_id.into(),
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
            },
            latency_method: None,
            latency_error: None,
        }
    }

    #[test]
    fn enabled_node_ids_sorted_tracks_node_and_enable_changes() {
        let mut store = AppStore::default();
        let sub = sample_url_sub("a");
        let sub_id = sub.id.clone();
        store.subscriptions.push(sub);
        store.nodes.push(stored_node(&sub_id, "node-a"));

        let before = store.enabled_node_ids_sorted();
        assert_eq!(before, vec!["node-a".to_string()]);

        // Identical refresh (same ids) keeps the fingerprint stable — no
        // rebuild would be queued.
        store.nodes.clear();
        store.nodes.push(stored_node(&sub_id, "node-a"));
        assert_eq!(store.enabled_node_ids_sorted(), before);

        // Renamed node → new content-hash id → fingerprint changes.
        store.nodes.clear();
        store.nodes.push(stored_node(&sub_id, "node-b"));
        assert_ne!(store.enabled_node_ids_sorted(), before);

        // Disabling the subscription removes its nodes from the projection.
        let with_node = store.enabled_node_ids_sorted();
        store.subscriptions[0].enabled = false;
        assert!(store.enabled_node_ids_sorted().is_empty());
        assert_ne!(store.enabled_node_ids_sorted(), with_node);

        // Custom (complete config) subscriptions never contribute nodes.
        store.subscriptions[0].enabled = true;
        store.subscriptions[0].source = crate::domain::SubscriptionSource::Custom {
            content: "{}".into(),
            kind: crate::domain::CustomConfigKind::Singbox,
        };
        assert!(store.enabled_node_ids_sorted().is_empty());
    }

    #[test]
    fn load_quarantines_a_corrupt_store_without_backup() {
        let path = test_store_path("defaults");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, "not-json").unwrap();

        let recovered = AppStore::load(&path, None).unwrap();
        assert_eq!(
            recovered.settings.mixed_port,
            AppStore::default().settings.mixed_port
        );
        assert_eq!(corrupt_snapshots(&path).len(), 1);
        assert!(parse_store(&fs::read_to_string(&path).unwrap()).is_ok());

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn skips_unknown_subscription_objects() {
        let raw = r#"{
          "schema_version": 5,
          "subscriptions": [
            {
              "id": "keep",
              "name": "ok",
              "source": {"kind":"url","url":"https://example.com"},
              "last_update": 1,
              "node_count": 0,
              "enabled": true,
              "skipped_count": 0
            },
            12
          ],
          "nodes": []
        }"#;
        let store = parse_store(raw).unwrap();
        assert_eq!(store.subscriptions.len(), 1);
        assert_eq!(store.subscriptions[0].id, "keep");
        assert_eq!(store.retained_subscriptions.len(), 1);
    }

    #[test]
    fn unknown_source_kind_is_ignored_and_written_back() {
        let raw = r#"{
          "schema_version": 5,
          "subscriptions": [
            {
              "id": "keep",
              "name": "ok",
              "source": {"kind":"url","url":"https://example.com"},
              "last_update": 1,
              "node_count": 0,
              "enabled": true,
              "skipped_count": 0
            },
            {
              "id": "future",
              "name": "next-gen",
              "source": {"kind":"quantum","payload":"x"},
              "last_update": 1,
              "node_count": 0,
              "enabled": true,
              "skipped_count": 0
            }
          ],
          "nodes": []
        }"#;
        let store = parse_store(raw).unwrap();
        assert_eq!(store.subscriptions.len(), 1);
        assert_eq!(store.subscriptions[0].id, "keep");
        assert_eq!(store.retained_subscriptions.len(), 1);

        let path = test_store_path("retain-unknown");
        store.save(&path).unwrap();
        let written: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        let kinds: Vec<&str> = written["subscriptions"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|item| item["source"]["kind"].as_str())
            .collect();
        assert!(kinds.contains(&"url"));
        assert!(kinds.contains(&"quantum"));

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn valid_json_with_unknown_kind_does_not_reset_or_quarantine() {
        let path = test_store_path("no-wipe");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(
            &path,
            r#"{
              "schema_version": 5,
              "settings": {"mixed_port": 2345, "api_port": 19090},
              "subscriptions": [
                {
                  "id": "keep",
                  "name": "ok",
                  "source": {"kind":"url","url":"https://example.com"},
                  "last_update": 1,
                  "node_count": 0,
                  "enabled": true,
                  "skipped_count": 0
                },
                {
                  "id": "future",
                  "name": "next-gen",
                  "source": {"kind":"quantum"},
                  "last_update": 1,
                  "node_count": 0,
                  "enabled": true,
                  "skipped_count": 0
                }
              ],
              "nodes": []
            }"#,
        )
        .unwrap();

        let loaded = AppStore::load(&path, None).unwrap();
        assert_eq!(loaded.subscriptions.len(), 1);
        assert_eq!(loaded.subscriptions[0].name, "ok");
        assert_eq!(loaded.settings.mixed_port, 2345);
        assert!(corrupt_snapshots(&path).is_empty());

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn empty_store_recovers_from_newer_corrupt_snapshot() {
        let path = test_store_path("empty-recover");
        AppStore::default().save(&path).unwrap();
        let mut rich = AppStore::default();
        rich.subscriptions.push(sample_url_sub("keep-me"));
        let snapshot = path.with_file_name("store.corrupt-999.json");
        fs::write(&snapshot, serde_json::to_string(&rich).unwrap()).unwrap();

        let recovered = AppStore::load(&path, None).unwrap();
        assert_eq!(recovered.subscriptions.len(), 1);
        assert_eq!(recovered.subscriptions[0].name, "keep-me");

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn corrupt_store_snapshots_are_bounded() {
        let path = test_store_path("prune");
        let directory = path.parent().unwrap();
        fs::create_dir_all(directory).unwrap();
        for index in 0..5 {
            fs::write(directory.join(format!("store.corrupt-{index}.json")), "bad").unwrap();
        }

        prune_corrupt_snapshots(directory, 3).unwrap();
        assert_eq!(corrupt_snapshots(&path).len(), 3);

        fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn unified_migration_splits_mixed_sets_once() {
        let mut store = AppStore::default();
        store.rule_sets.push(RuleSet::new_user(
            "混合",
            vec![
                Rule::new(
                    RuleType::DomainSuffix,
                    "a.test".into(),
                    RuleTarget::Proxy,
                    10,
                ),
                Rule::new(
                    RuleType::DomainSuffix,
                    "b.test".into(),
                    RuleTarget::Direct,
                    20,
                ),
                Rule::new(RuleType::Domain, "c.test".into(), RuleTarget::Smart, 30),
            ],
        ));
        store.migrate_unified_rule_sets();

        assert_eq!(store.schema_version, 3);
        assert!(store
            .rule_sets
            .iter()
            .any(|set| set.strategy == RuleSetStrategy::Proxy));
        assert!(store
            .rule_sets
            .iter()
            .any(|set| set.strategy == RuleSetStrategy::Direct));
        assert!(store
            .rule_sets
            .iter()
            .any(|set| set.strategy == RuleSetStrategy::Smart));
        assert_eq!(
            store
                .rule_sets
                .iter()
                .map(|set| set.rules.len())
                .sum::<usize>(),
            3
        );
        let once = serde_json::to_string(&store.rule_sets).unwrap();
        store.migrate_unified_rule_sets();
        assert_eq!(once, serde_json::to_string(&store.rule_sets).unwrap());
    }

    #[test]
    fn v6_migration_normalizes_plain_set_rule_targets_once() {
        use crate::domain::{Rule, RuleSet, RuleSetStrategy, RuleTarget, RuleType};
        let mut set = RuleSet::new_user(
            "遗留混合",
            vec![
                Rule::new(
                    RuleType::DomainSuffix,
                    "a.com".into(),
                    RuleTarget::Direct,
                    1,
                ),
                Rule::new(RuleType::DomainSuffix, "b.com".into(), RuleTarget::Block, 2),
            ],
        );
        set.strategy = RuleSetStrategy::Proxy;
        let mut smart = RuleSet::new_user(
            "智能集",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "c.com".into(),
                RuleTarget::Node,
                1,
            )],
        );
        smart.strategy = RuleSetStrategy::Smart;
        let mut store = AppStore {
            schema_version: 5,
            rule_sets: vec![set, smart],
            ..AppStore::with_builtin_sets(None)
        };
        store.migrate_plain_set_rule_targets();
        // Plain set normalized to its strategy; smart set untouched.
        assert!(store.rule_sets[0]
            .rules
            .iter()
            .all(|r| r.target == RuleTarget::Proxy));
        assert!(store.rule_sets[1].rules[0].target == RuleTarget::Node);
        assert_eq!(store.schema_version, 6);
        // Idempotent: a post-migration per-rule choice survives reload.
        store.rule_sets[0].rules[0].target = RuleTarget::Direct;
        store.migrate_plain_set_rule_targets();
        assert!(store.rule_sets[0].rules[0].target == RuleTarget::Direct);
    }

    #[test]
    fn v3_migration_folds_dns_matchers_into_shared_rules() {
        let mut store = AppStore {
            schema_version: 2,
            ..AppStore::default()
        };
        let mut set = RuleSet::new_user("国内解析", Vec::new());
        set.dns_rules.push(crate::domain::DnsRule {
            id: "dns-cn".into(),
            enabled: true,
            matcher: DomainMatcher::DomainSuffix,
            payload: "example.cn".into(),
            action: DnsAction::Domestic,
        });
        store.rule_sets.push(set);

        store.migrate_unified_rule_sets();

        assert_eq!(store.schema_version, 3);
        assert_eq!(
            store.rule_sets[0].dns_strategy,
            RuleSetDnsStrategy::Domestic
        );
        assert!(store.rule_sets[0].dns_rules.is_empty());
        assert_eq!(store.rule_sets[0].rules.len(), 1);
        assert_eq!(store.rule_sets[0].rules[0].payload, "example.cn");
    }

    #[test]
    fn v4_removes_untouched_redundant_general_set() {
        let mut store = AppStore {
            schema_version: 3,
            ..AppStore::default()
        };
        let mut general = RuleSet::new_user(GENERAL_SET_NAME, default_rules());
        general.id = GENERAL_SET_ID.into();
        general.ownership = RuleSetOwnership::Builtin;
        general.strategy = RuleSetStrategy::Direct;
        store.rule_sets.push(general);

        store.migrate_redundant_general_rule_set();

        assert_eq!(store.schema_version, 4);
        assert!(!store.rule_sets.iter().any(|set| set.id == GENERAL_SET_ID));
    }

    #[test]
    fn v4_preserves_edited_general_set_as_user_owned() {
        let mut store = AppStore {
            schema_version: 3,
            ..AppStore::default()
        };
        let mut rules = default_rules();
        rules.push(Rule::new(
            RuleType::DomainSuffix,
            "user.example".into(),
            RuleTarget::Direct,
            100,
        ));
        let mut general = RuleSet::new_user(GENERAL_SET_NAME, rules);
        general.id = GENERAL_SET_ID.into();
        general.ownership = RuleSetOwnership::Builtin;
        general.strategy = RuleSetStrategy::Direct;
        store.rule_sets.push(general);

        store.migrate_redundant_general_rule_set();

        let preserved = store
            .get_rule_set(GENERAL_SET_ID)
            .expect("preserved general");
        assert_eq!(preserved.ownership, RuleSetOwnership::User);
        assert!(!preserved.builtin);
        store.delete_rule_set(GENERAL_SET_ID).unwrap();
        assert!(store.get_rule_set(GENERAL_SET_ID).is_none());
    }

    #[test]
    fn v5_disables_implicit_remote_auto_updates_once() {
        let mut store = AppStore {
            schema_version: 4,
            ..AppStore::default()
        };
        let mut remote = RuleSet::new_remote(
            "旧远程规则",
            "https://example.com/rules.json",
            RuleTarget::Proxy,
        );
        remote.remote.as_mut().unwrap().update_interval = "1h".into();
        store.rule_sets.push(remote);

        store.migrate_remote_update_policy();
        assert_eq!(store.schema_version, 5);
        assert_eq!(
            store.rule_sets[0].remote.as_ref().unwrap().update_interval,
            "disabled"
        );

        store.rule_sets[0].remote.as_mut().unwrap().update_interval = "12h".into();
        store.migrate_remote_update_policy();
        assert_eq!(
            store.rule_sets[0].remote.as_ref().unwrap().update_interval,
            "12h"
        );
    }

    #[test]
    fn deleted_builtin_sets_are_not_resurrected() {
        let mut store = AppStore::default();
        let mut legacy = RuleSet::new_user("旧内置", Vec::new());
        legacy.id = BUILTIN_SET_ID.into();
        legacy.builtin = true;
        legacy.ownership = RuleSetOwnership::Builtin;
        store.rule_sets.push(legacy);
        store.migrate_builtin_remote_rule_sets();
        let builtin_remote_id = BUILTIN_REMOTE_RULE_SETS[0].id.to_string();
        assert!(store.get_rule_set(&builtin_remote_id).is_some());

        // Deleting either kind sticks: factory content is never loaded from
        // disk (stale `resources/rules/*.list` copies cannot resurrect it)
        // and the v7 migration never runs again (schema guard).
        store.delete_rule_set(&builtin_remote_id).unwrap();
        store.delete_rule_set(BUILTIN_SET_ID).unwrap();
        store.ensure_rule_sets();
        store.migrate_builtin_remote_rule_sets();
        assert!(store.get_rule_set(&builtin_remote_id).is_none());
        assert!(store.get_rule_set(BUILTIN_SET_ID).is_none());
    }

    #[test]
    fn stale_rule_list_resources_never_resurrect_legacy_builtins() {
        let dir = std::env::temp_dir().join(format!(
            "satelite-stale-res-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        // Simulate the stale copy shipped in older dev/packaged builds:
        // `target/{debug,release}/resources/rules/builtin-ruleset.list`.
        let stale_rules_dir = dir.join("res/resources/rules");
        fs::create_dir_all(&stale_rules_dir).unwrap();
        fs::write(
            stale_rules_dir.join("builtin-ruleset.list"),
            "# name: 内置规则集\nDOMAIN-SUFFIX,example.com,PROXY\n",
        )
        .unwrap();

        let path = dir.join("data/store.json");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut store = AppStore {
            schema_version: 8,
            ..AppStore::default()
        };
        store
            .rule_sets
            .push(build_builtin_remote_set(&BUILTIN_REMOTE_RULE_SETS[0]));
        let mut legacy = RuleSet::new_user("旧内置", Vec::new());
        legacy.id = BUILTIN_SET_ID.into();
        legacy.builtin = true;
        legacy.ownership = RuleSetOwnership::Builtin;
        store.rule_sets.push(legacy.clone());
        store.save(&path).unwrap();
        // The user deleted the legacy set before this launch.
        store.delete_rule_set(BUILTIN_SET_ID).unwrap();
        store.save(&path).unwrap();

        let loaded = AppStore::load(&path, Some(&dir.join("res"))).unwrap();
        assert!(
            !loaded.rule_sets.iter().any(|set| set.id == BUILTIN_SET_ID),
            "stale .list resources must not resurrect a deleted legacy set"
        );
        assert!(
            loaded
                .rule_sets
                .iter()
                .any(|set| set.id == BUILTIN_REMOTE_RULE_SETS[0].id),
            "system set intact"
        );
        assert_eq!(loaded.schema_version, 10);

        // Even a legacy set that still exists loses its 内置 badge.
        let mut store = AppStore {
            schema_version: 8,
            ..AppStore::default()
        };
        store.rule_sets.push(legacy.clone());
        store.save(&path).unwrap();
        let loaded = AppStore::load(&path, Some(&dir.join("res"))).unwrap();
        let set = loaded.get_rule_set(BUILTIN_SET_ID).unwrap();
        assert!(!set.builtin);
        assert_eq!(set.ownership, RuleSetOwnership::User);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v9_renames_first_iteration_ids_and_downgrades_legacy_builtins() {
        let mut store = AppStore {
            schema_version: 8,
            ..AppStore::default()
        };
        // Entry from the first (unreleased) iteration of the system sets.
        let (old, new) = LEGACY_BUILTIN_REMOTE_IDS[0];
        let mut first_gen = build_builtin_remote_set(&BUILTIN_REMOTE_RULE_SETS[0]);
        first_gen.id = old.into();
        first_gen.remote.as_mut().unwrap().local_path = Some("/tmp/old.srs".into());
        store.rule_sets.push(first_gen);
        // Legacy list sets keep existing but stop being 内置.
        let mut legacy = RuleSet::new_user("旧内置", Vec::new());
        legacy.id = BUILTIN_SET_ID.into();
        legacy.builtin = true;
        legacy.ownership = RuleSetOwnership::Builtin;
        store.rule_sets.push(legacy);

        store.migrate_system_rule_set_ids();

        assert_eq!(store.schema_version, 9);
        assert!(
            store.rule_sets.iter().any(|set| set.id == new),
            "renamed to the system id"
        );
        assert!(
            !store.rule_sets.iter().any(|set| set.id == old),
            "old id gone"
        );
        let renamed = store.rule_sets.iter().find(|set| set.id == new).unwrap();
        assert_eq!(renamed.remote.as_ref().unwrap().local_path, None);
        let legacy = store.get_rule_set(BUILTIN_SET_ID).unwrap();
        assert!(!legacy.builtin);
        assert_eq!(legacy.ownership, RuleSetOwnership::User);

        // A pre-existing system entry wins over a stale first-gen duplicate.
        let mut dup = build_builtin_remote_set(&BUILTIN_REMOTE_RULE_SETS[1]);
        let (dup_old, dup_new) = LEGACY_BUILTIN_REMOTE_IDS[1];
        dup.id = dup_old.into();
        let mut store = AppStore {
            schema_version: 8,
            ..AppStore::default()
        };
        store
            .rule_sets
            .push(build_builtin_remote_set(&BUILTIN_REMOTE_RULE_SETS[1]));
        store.rule_sets.push(dup);
        store.migrate_system_rule_set_ids();
        let count = store
            .rule_sets
            .iter()
            .filter(|set| set.id == dup_new || set.id == dup_old)
            .count();
        assert_eq!(count, 1);
    }

    #[test]
    fn v7_migration_runs_once_and_orders_specs_first() {
        let mut store = AppStore {
            schema_version: 6,
            ..AppStore::default()
        };
        store
            .rule_sets
            .push(RuleSet::new_user("已有规则", Vec::new()));

        store.migrate_builtin_remote_rule_sets();
        assert_eq!(store.schema_version, 7);
        let ids: Vec<&str> = store.rule_sets.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(
            ids[..3],
            BUILTIN_REMOTE_RULE_SETS
                .iter()
                .map(|spec| spec.id)
                .collect::<Vec<_>>()[..]
        );
        assert_eq!(store.rule_sets.len(), 4);

        // Idempotent: a user deletion after v7 is never undone by reload.
        store
            .delete_rule_set(BUILTIN_REMOTE_RULE_SETS[1].id)
            .unwrap();
        store.migrate_builtin_remote_rule_sets();
        assert_eq!(store.rule_sets.len(), 3);
    }

    #[test]
    fn v8_removes_general_rule_set_and_legacy_flat_rules() {
        let mut store = AppStore {
            schema_version: 7,
            ..AppStore::default()
        };
        let mut general = RuleSet::new_user(GENERAL_SET_NAME, default_rules());
        general.id = GENERAL_SET_ID.into();
        store.rule_sets.push(general);
        let user = RuleSet::new_user("用户集", Vec::new());
        store.rule_sets.push(user);
        // Legacy flat leftovers that ensure_rule_sets would fold into the
        // general set before v8 runs — both must disappear together.
        store.rules.push(Rule::new(
            RuleType::DomainSuffix,
            "old.com".into(),
            RuleTarget::Direct,
            10,
        ));

        store.migrate_remove_general_rule_set();

        assert_eq!(store.schema_version, 8);
        assert!(
            !store.rule_sets.iter().any(|set| set.id == GENERAL_SET_ID),
            "general set removed"
        );
        assert!(
            store.rule_sets.iter().any(|set| set.name == "用户集"),
            "user sets survive"
        );
        assert!(store.rules.is_empty(), "legacy flat rules cleared");
        // Idempotent: schema guard keeps later user choices intact.
        store.migrate_remove_general_rule_set();
        assert_eq!(store.rule_sets.len(), 1);
    }

    #[test]
    fn v7_load_writes_pre_v7_backup() {
        let path = test_store_path("pre-v7");
        let mut store = AppStore {
            schema_version: 6,
            ..AppStore::default()
        };
        store.rule_sets.push(RuleSet::new_user("v6集", Vec::new()));
        store.save(&path).unwrap();

        let loaded = AppStore::load(&path, None).unwrap();
        assert_eq!(loaded.schema_version, 10);
        let pre_v7 = path.with_file_name("store.pre-v7.backup.json");
        assert!(
            pre_v7.exists(),
            "pre-v7 snapshot must be written on upgrade"
        );
        let snap = parse_store(&fs::read_to_string(&pre_v7).unwrap()).unwrap();
        assert_eq!(snap.schema_version, 6);

        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn reset_all_builtin_restores_only_the_three_remote_sets() {
        let dir = std::env::temp_dir().join(format!(
            "satelite-reset-all-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut store = AppStore::default();
        let user = RuleSet::new_remote(
            "用户远程",
            "https://example.com/rules.json",
            RuleTarget::Proxy,
        );
        let user_id = user.id.clone();
        store.rule_sets.push(user);
        let mut legacy = RuleSet::new_user("旧内置", Vec::new());
        legacy.id = "builtin-ruleset".into();
        legacy.builtin = true;
        legacy.ownership = RuleSetOwnership::Builtin;
        store.rule_sets.push(legacy);
        store.migrate_builtin_remote_rule_sets();

        let (restored, _stale, export_ids) = store.reset_all_builtin_rule_sets(&dir, None);

        assert_eq!(restored.len(), 3);
        let ids: Vec<&str> = store.rule_sets.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(ids.len(), 5);
        assert!(ids[..3].iter().all(|id| is_builtin_remote_id(id)));
        // User set and the legacy builtin list set both survive the reset.
        assert!(store.get_rule_set(&user_id).is_some());
        assert!(store.get_rule_set("builtin-ruleset").is_some());
        assert!(!export_ids.iter().any(|id| id == "builtin-ruleset"));
        // With bundled copies available the sets reference their stable
        // cache file; without them they stay on the URL fallback.
        for set in &restored {
            let spec = crate::domain::builtin_remote_spec(&set.id).unwrap();
            match set.remote.as_ref().unwrap().local_path.as_deref() {
                Some(path) => {
                    let stable = crate::builtin_remote_rules::stable_cache_path(&dir, spec);
                    assert_eq!(path, stable.to_str().unwrap());
                    assert!(stable.is_file());
                }
                None => {}
            }
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn reset_single_builtin_remote_restores_defaults_and_keeps_enabled() {
        let dir = std::env::temp_dir().join(format!(
            "satelite-reset-one-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let mut store = AppStore::default();
        store.migrate_builtin_remote_rule_sets();
        let spec = &BUILTIN_REMOTE_RULE_SETS[2];
        {
            let set = store
                .rule_sets
                .iter_mut()
                .find(|s| s.id == spec.id)
                .unwrap();
            set.name = "改名".into();
            set.enabled = false;
            set.remote.as_mut().unwrap().update_interval = "disabled".into();
        }

        let (restored, _stale) = store
            .reset_rule_set(&dir, None, spec.id)
            .expect("reset builtin remote set");

        assert_eq!(restored.name, spec.name);
        assert!(!restored.enabled, "user's disabled state survives reset");
        assert_eq!(restored.remote.as_ref().unwrap().update_interval, "24h");
        assert_eq!(
            store
                .rule_sets
                .iter()
                .find(|s| s.id == spec.id)
                .unwrap()
                .name,
            spec.name
        );

        // Legacy builtin list ids are no longer resettable at all.
        assert!(store.reset_rule_set(&dir, None, BUILTIN_SET_ID).is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn new_local_and_remote_sets_are_inserted_at_highest_priority() {
        let mut store = AppStore::default();
        store
            .rule_sets
            .push(RuleSet::new_user("已有规则", Vec::new()));

        let local = store
            .create_local_rule_set(
                "新本地",
                RuleTarget::Proxy,
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(store.rule_sets[0].id, local.id);

        let remote = store
            .create_remote_rule_set(
                "新远程",
                "https://example.com/rules.json",
                RuleTarget::Proxy,
                "1h",
                None,
                vec![],
                vec![],
                vec![],
                None,
                None,
            )
            .unwrap();
        assert_eq!(store.rule_sets[0].id, remote.id);
        assert_eq!(store.rule_sets[1].id, local.id);
    }

    #[test]
    fn v10_user_presets_are_one_time_user_sets_before_geo_rules() {
        let mut store = AppStore {
            schema_version: 9,
            ..AppStore::default()
        };
        store
            .rule_sets
            .push(build_builtin_remote_set(&BUILTIN_REMOTE_RULE_SETS[0]));

        store.migrate_user_rule_presets();

        assert_eq!(store.schema_version, 10);
        assert_eq!(store.rule_sets[0].id, USER_RULE_PRESET_SPECS[0].id);
        assert_eq!(
            store.rule_sets[USER_RULE_PRESET_SPECS.len()].id,
            BUILTIN_REMOTE_RULE_SETS[0].id
        );
        assert!(store.rule_sets[..USER_RULE_PRESET_SPECS.len()]
            .iter()
            .all(|set| !set.builtin && set.ownership == RuleSetOwnership::User));

        let count = store.rule_sets.len();
        store.migrate_user_rule_presets();
        assert_eq!(
            store.rule_sets.len(),
            count,
            "migration must not duplicate presets"
        );
    }

    fn sample_hy2(id: &str, name: &str) -> ProxyNode {
        use crate::domain::{Protocol, ProtocolConfig};
        ProxyNode {
            id: id.into(),
            name: name.into(),
            protocol: Protocol::Hysteria2,
            server: "203.10.98.188".into(),
            port: 443,
            tls: None,
            transport: None,
            udp: None,
            config: ProtocolConfig::Hysteria2 {
                password: "same".into(),
                up_mbps: None,
                down_mbps: None,
                obfs: None,
                obfs_password: None,
            },
            source: None,
            raw: None,
            latency_ms: None,
            latency_at: None,
            server_dns: None,
        }
    }

    #[test]
    fn core_preferences_survive_reload_refresh_and_follow_node_lifetime() {
        let mut store = AppStore::default();
        let sub = sample_url_sub("core-preferences");
        let a = sample_hy2("a", "A");
        let b = sample_hy2("b", "B");
        store
            .upsert_subscription(sub.clone(), vec![a.clone(), b.clone()])
            .unwrap();
        let ids: Vec<_> = store
            .nodes
            .iter()
            .map(|entry| entry.node.id.clone())
            .collect();
        store
            .settings
            .node_core_overrides
            .insert(ids[0].clone(), "singbox".into());
        store
            .settings
            .node_core_overrides
            .insert(ids[1].clone(), "mihomo".into());
        store.settings.preferred_core_type = Some("xray".into());
        store.settings.protocol_core_defaults = vec![crate::domain::ProtocolCoreItem {
            protocol: "hysteria2".into(),
            core: "singbox".into(),
        }];
        let mut restored = store_from_json(serde_json::to_value(&store).unwrap());
        assert_eq!(
            restored.settings.node_core_overrides,
            store.settings.node_core_overrides
        );
        assert_eq!(
            restored.settings.preferred_core_type.as_deref(),
            Some("xray")
        );
        assert_eq!(
            restored.settings.protocol_core_defaults,
            store.settings.protocol_core_defaults
        );
        restored
            .upsert_subscription(sub.clone(), vec![a.clone(), b])
            .unwrap();
        assert_eq!(
            restored.settings.node_core_overrides,
            store.settings.node_core_overrides
        );
        let mut refreshed = restored.clone();
        refreshed.upsert_subscription(sub.clone(), vec![a]).unwrap();
        assert!(refreshed.settings.node_core_overrides.contains_key(&ids[0]));
        assert!(!refreshed.settings.node_core_overrides.contains_key(&ids[1]));
        restored.delete_node(&ids[0]).unwrap();
        assert!(!restored.settings.node_core_overrides.contains_key(&ids[0]));
        assert!(restored.settings.node_core_overrides.contains_key(&ids[1]));
        restored.remove_subscription(&sub.id).unwrap();
        assert!(restored.settings.node_core_overrides.is_empty());
        let legacy = store_from_json(serde_json::json!({}));
        assert!(legacy.settings.protocol_core_defaults.is_empty());
        assert!(legacy.settings.node_core_overrides.is_empty());
        assert!(legacy.settings.preferred_core_type.is_none());
    }

    #[test]
    fn preferences_recover_from_incomplete_or_partly_invalid_settings() {
        let restored = store_from_json(serde_json::json!({"settings": {
            "preferred_core_type": "xray",
            "protocol_core_defaults": [{"protocol": "vless", "core": "xray"}],
            "node_core_overrides": {"stable-id": "mihomo"},
            "mixed_port": "invalid"
        }}));
        assert_eq!(
            restored.settings.preferred_core_type.as_deref(),
            Some("xray")
        );
        assert_eq!(restored.settings.protocol_core_defaults.len(), 1);
        assert_eq!(restored.settings.node_core_overrides["stable-id"], "mihomo");
        let restored = store_from_json(serde_json::json!({"settings": {
            "preferred_core_type": "xray", "node_core_overrides": false
        }}));
        assert_eq!(
            restored.settings.preferred_core_type.as_deref(),
            Some("xray")
        );
        assert!(restored.settings.node_core_overrides.is_empty());
    }

    #[test]
    fn clipboard_clones_survive_reload_refresh_edit_and_delete() {
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let source = sample_hy2("source", "HK");
        store
            .upsert_subscription(sub.clone(), vec![source.clone()])
            .unwrap();
        store.settings.current_node_id = Some("source".into());
        let target = store
            .append_nodes_to_profile(None, vec![source.clone(), source.clone()])
            .unwrap();
        assert_eq!(target, sub.id);
        assert_eq!(store.subscriptions.len(), 1);
        assert_eq!(store.nodes[1].node.name, "HK-clone");
        assert_eq!(store.nodes[2].node.name, "HK-clone-2");
        let clone_id = store.nodes[1].node.id.clone();
        assert_ne!(clone_id, "source");
        assert_ne!(clone_id, store.nodes[2].node.id);
        let mut edited = store.nodes[1].node.clone();
        edited.port = 8443;
        store.update_node(&clone_id, edited).unwrap();
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        store
            .upsert_subscription(sub.clone(), vec![source.clone()])
            .unwrap();
        assert_eq!(store.nodes.len(), 3);
        assert_eq!(store.subscriptions[0].node_count, 3);
        assert_eq!(store.find_node(&clone_id).unwrap().port, 8443);
        assert_eq!(store.settings.current_node_id.as_deref(), Some("source"));
        store.delete_node(&clone_id).unwrap();
        store
            .upsert_subscription(sub.clone(), vec![source])
            .unwrap();
        assert_eq!(store.nodes.len(), 2);
        assert!(store.find_node(&clone_id).is_none());
        store.remove_subscription(&sub.id).unwrap();
        assert!(store.appended_node_ids.is_empty());
    }

    #[test]
    fn clipboard_target_must_be_unambiguous_and_never_creates_profile() {
        let mut store = AppStore::default();
        assert!(store.append_nodes_to_profile(None, vec![]).is_err());
        store
            .upsert_subscription(sample_url_sub("s"), vec![])
            .unwrap();
        store
            .upsert_subscription(sample_url_sub("t"), vec![])
            .unwrap();
        assert!(store
            .append_nodes_to_profile(None, vec![sample_hy2("a", "HK")])
            .is_err());
        assert!(store.nodes.is_empty());
        store
            .append_nodes_to_profile(Some("id-t"), vec![sample_hy2("a", "HK")])
            .unwrap();
        assert_eq!(store.nodes[0].subscription_id, "id-t");
        assert_eq!(store.nodes[0].node.name, "HK");
        assert_eq!(store.subscriptions.len(), 2);
        let source = store.nodes[0].node.clone();
        let original_id = source.id.clone();
        store
            .upsert_subscription(sample_url_sub("t"), vec![source])
            .unwrap();
        // 同一节点后来进入订阅后接管原手动节点，不再制造第二份副本。
        assert_eq!(store.nodes.len(), 1);
        assert_eq!(store.nodes[0].node.id, original_id);
        assert_eq!(store.nodes[0].subscription_id, "id-t");
        assert!(store.appended_node_ids.is_empty());
        assert_eq!(store.subscriptions.len(), 2);
    }

    #[test]
    fn renamed_node_and_share_name_survive_profile_switch_and_reload() {
        use crate::subscription::{parse_subscription, serialize_share_uri};
        let mut store = AppStore::default();
        let original = sample_hy2("a", "Original");
        store
            .upsert_subscription(sample_url_sub("s"), vec![original.clone()])
            .unwrap();
        store
            .upsert_subscription(sample_url_sub("t"), vec![sample_hy2("b", "Original")])
            .unwrap();
        let renamed = "香港 自定义 & #节点";
        store.rename_node("a", renamed.into()).unwrap();
        store.activate_subscription("id-t").unwrap();
        store.activate_subscription("id-s").unwrap();
        assert_eq!(store.find_node("a").unwrap().name, renamed);
        assert_eq!(store.find_node("b").unwrap().name, "Original");
        let mut saved = serde_json::from_str::<Value>(&serialize_store(&store).unwrap()).unwrap();
        // Even a stale materialized node must not override the explicit edit.
        saved["nodes"][0]["name"] = Value::String("Original".into());
        let mut store = store_from_json(saved);
        store.activate_subscription("id-t").unwrap();
        store.activate_subscription("id-s").unwrap();
        let uri = serialize_share_uri(store.find_node("a").unwrap()).unwrap();
        assert_eq!(parse_subscription(&uri).unwrap().nodes[0].name, renamed);
        store
            .upsert_subscription(sample_url_sub("s"), vec![original])
            .unwrap();
        assert_eq!(store.find_node("a").unwrap().name, renamed);
        // Refreshing a sibling profile with the same backend/name is isolated.
        store
            .upsert_subscription(sample_url_sub("t"), vec![sample_hy2("b", "Original")])
            .unwrap();
        assert_eq!(store.find_node("b").unwrap().name, "Original");
    }

    #[test]
    fn edited_vmess_share_embeds_new_ps_after_profile_switch_and_reload() {
        use crate::subscription::{parse_subscription, serialize_share_uri};
        let mut original = sample_hy2("vmess-node", "Original");
        original.protocol = crate::domain::Protocol::Vmess;
        original.config = crate::domain::ProtocolConfig::Vmess {
            uuid: "11111111-1111-4111-8111-111111111111".into(),
            alter_id: 0,
            security: "auto".into(),
        };
        let mut store = AppStore::default();
        store
            .upsert_subscription(sample_url_sub("s"), vec![original.clone()])
            .unwrap();
        store
            .upsert_subscription(sample_url_sub("t"), vec![sample_hy2("b", "Other")])
            .unwrap();
        original.name = "新名称-clone".into();
        store.update_node("vmess-node", original).unwrap();
        store.activate_subscription("id-t").unwrap();
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        store.activate_subscription("id-s").unwrap();
        let uri = serialize_share_uri(store.find_node("vmess-node").unwrap()).unwrap();
        assert!(uri.starts_with("vmess://"));
        assert_eq!(
            parse_subscription(&uri).unwrap().nodes[0].name,
            "新名称-clone"
        );
    }

    #[test]
    fn rename_does_not_alias_sibling_nodes_on_same_backend() {
        let mut store = AppStore::default();
        store
            .upsert_subscription(
                sample_url_sub("s"),
                vec![sample_hy2("a", "HK-01"), sample_hy2("b", "HK-02")],
            )
            .unwrap();
        store.rename_node("a", "Hong Kong".into()).unwrap();
        assert_eq!(store.find_node("a").unwrap().name, "Hong Kong");
        assert_eq!(store.find_node("b").unwrap().name, "HK-02");

        store
            .upsert_subscription(
                sample_url_sub("s"),
                vec![sample_hy2("a", "HK-01"), sample_hy2("b", "HK-02")],
            )
            .unwrap();
        assert_eq!(store.find_node("a").unwrap().name, "Hong Kong");
        assert_eq!(store.find_node("b").unwrap().name, "HK-02");
    }

    #[test]
    fn edited_node_survives_refresh_and_is_removed_with_subscription() {
        let mut store = AppStore::default();
        let source = sample_hy2("source-id", "HK-01");
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();

        let mut edited = source.clone();
        edited.name = "自定义香港".into();
        edited.server = "edited.example.com".into();
        store.update_node("source-id", edited).unwrap();
        assert_eq!(
            store.find_node("source-id").unwrap().server,
            "edited.example.com"
        );

        // A normal refresh produces the original source node again. The local
        // override is reapplied while the stable source id is preserved.
        store
            .upsert_subscription(sample_url_sub("s"), vec![source])
            .unwrap();
        let refreshed = store.find_node("source-id").unwrap();
        assert_eq!(refreshed.id, "source-id");
        assert_eq!(refreshed.name, "自定义香港");
        assert_eq!(refreshed.server, "edited.example.com");

        store.remove_subscription("id-s").unwrap();
        assert!(store.node_overrides.is_empty());
        assert!(store.node_override_bases.is_empty());
    }

    #[test]
    fn refresh_uses_source_order_replaces_remote_nodes_and_preserves_manual_clones() {
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let a = sample_hy2("a", "HK");
        let mut b = sample_hy2("b", "US");
        b.server = "us.example.test".into();
        let mut gone = sample_hy2("gone", "Removed");
        gone.server = "gone.example.test".into();
        store
            .upsert_subscription(sub.clone(), vec![a.clone(), b.clone(), gone])
            .unwrap();
        store
            .upsert_subscription(
                sample_url_sub("t"),
                vec![sample_hy2("t1", "Other 1"), sample_hy2("t2", "Other 2")],
            )
            .unwrap();
        store
            .append_nodes_to_profile(Some("id-s"), vec![a.clone()])
            .unwrap();
        let clone_id = store
            .nodes
            .iter()
            .find(|entry| entry.node.name == "HK-clone")
            .unwrap()
            .node
            .id
            .clone();
        let mut edited_clone = store.find_node(&clone_id).unwrap().clone();
        edited_clone.port = 8443;
        store.update_node(&clone_id, edited_clone).unwrap();
        store.node_order = vec![
            "t2".into(),
            "a".into(),
            "gone".into(),
            "t1".into(),
            clone_id.clone(),
            "b".into(),
        ];
        let mut c = sample_hy2("c", "JP");
        c.server = "jp.example.test".into();
        for _ in 0..3 {
            store
                .upsert_subscription(sub.clone(), vec![b.clone(), a.clone(), c.clone()])
                .unwrap();
            assert_eq!(
                store
                    .ordered_nodes()
                    .iter()
                    .map(|entry| entry.node.id.as_str())
                    .collect::<Vec<_>>(),
                vec!["t2", "b", "a", "c", clone_id.as_str(), "t1"]
            );
            assert_eq!(store.nodes.len(), 6);
            assert!(store.find_node("gone").is_none());
            assert_eq!(store.find_node(&clone_id).unwrap().port, 8443);
            assert_eq!(store.get_subscription("id-s").unwrap().node_count, 4);
        }
        let restored = parse_store(&serialize_store(&store).unwrap()).unwrap();
        assert_eq!(restored.node_order, store.node_order);
        assert!(restored
            .appended_node_ids
            .contains(&AppStore::node_override_key("id-s", &clone_id)));
    }

    #[test]
    fn manual_node_later_in_subscription_adopts_source_position_and_keeps_edits() {
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let a = sample_hy2("a", "First");
        let mut source = sample_hy2("future", "Later source");
        source.server = "later.example.test".into();
        store
            .upsert_subscription(sub.clone(), vec![a.clone()])
            .unwrap();
        store
            .append_nodes_to_profile(Some(&sub.id), vec![source.clone()])
            .unwrap();
        let manual_id = store.nodes.last().unwrap().node.id.clone();
        store.settings.current_node_id = Some(manual_id.clone());
        store
            .selected_nodes_by_subscription
            .insert(sub.id.clone(), manual_id.clone());
        store.favorite_nodes.insert(manual_id.clone());
        store
            .settings
            .node_core_overrides
            .insert(manual_id.clone(), "singbox".into());
        store
            .rename_node(&manual_id, "My local name".into())
            .unwrap();
        let mut local = store.find_node(&manual_id).unwrap().clone();
        local.port = 8443;
        store.update_node(&manual_id, local).unwrap();
        let mut unmatched = sample_hy2("manual-only", "Only manual");
        unmatched.server = "manual.example.test".into();
        store
            .append_nodes_to_profile(Some(&sub.id), vec![unmatched])
            .unwrap();
        let remaining_id = store.nodes.last().unwrap().node.id.clone();
        for _ in 0..3 {
            store
                .upsert_subscription(sub.clone(), vec![source.clone(), a.clone()])
                .unwrap();
            let order: Vec<_> = store
                .ordered_nodes()
                .iter()
                .map(|entry| entry.node.id.as_str())
                .collect();
            assert_eq!(order, vec![manual_id.as_str(), "a", remaining_id.as_str()]);
            assert_eq!(store.get_subscription(&sub.id).unwrap().node_count, 3);
            assert_eq!(store.find_node(&manual_id).unwrap().name, "My local name");
            assert_eq!(store.find_node(&manual_id).unwrap().port, 8443);
            assert_eq!(store.settings.current_node_id.as_ref(), Some(&manual_id));
            assert_eq!(store.selected_nodes_by_subscription[&sub.id], manual_id);
            assert!(store.favorite_nodes.contains(&manual_id));
            assert_eq!(store.settings.node_core_overrides[&manual_id], "singbox");
            assert!(!store
                .appended_node_ids
                .contains(&AppStore::node_override_key(&sub.id, &manual_id)));
            assert!(store
                .appended_node_ids
                .contains(&AppStore::node_override_key(&sub.id, &remaining_id)));
            store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        }
    }

    #[test]
    fn historical_remote_duplicate_adoption_remaps_pins_and_selection() {
        use crate::domain::{ChainHop, NodePool, PoolMode, ProxyChain, RuleTarget, RuleType};
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let a = sample_hy2("a", "First");
        let mut source = sample_hy2("remote-copy", "Late node");
        source.server = "late.example.test".into();
        store
            .upsert_subscription(sub.clone(), vec![a.clone()])
            .unwrap();
        store
            .append_nodes_to_profile(Some(&sub.id), vec![source.clone()])
            .unwrap();
        let manual_id = store.nodes.last().unwrap().node.id.clone();
        // 旧版副本出现前手动名称与机场名称不同，仍应按完整连接唯一匹配。
        store.nodes.last_mut().unwrap().node.name = "Manual late node".into();
        // 复现旧版已刷新出一份远端副本、手动副本仍留末尾的存储。
        let mut remote = stored_node(&sub.id, &source.id);
        remote.node = source.clone();
        store.nodes.push(remote);
        store.settings.current_node_id = Some(source.id.clone());
        store
            .selected_nodes_by_subscription
            .insert(sub.id.clone(), source.id.clone());
        store.favorite_nodes.insert(source.id.clone());
        store
            .settings
            .node_core_overrides
            .insert(source.id.clone(), "singbox".into());
        let mut rule = Rule::new(
            RuleType::DomainSuffix,
            "example.test".into(),
            RuleTarget::Node,
            0,
        );
        rule.node_id = Some(source.id.clone());
        store.rules = vec![rule.clone()];
        let mut set = RuleSet::new_user("Pinned", vec![rule]);
        set.node_id = Some(source.id.clone());
        set.node_ids = vec![source.id.clone(), manual_id.clone(), "a".into()];
        store.rule_sets = vec![set];
        store.pools.push(NodePool::new(
            "Pool",
            PoolMode::Explicit {
                node_ids: vec![source.id.clone(), manual_id.clone(), "a".into()],
            },
        ));
        store.chains.push(ProxyChain::new(
            "Chain",
            vec![
                ChainHop::Node {
                    node_id: source.id.clone(),
                },
                ChainHop::Node {
                    node_id: "a".into(),
                },
            ],
        ));
        store
            .upsert_subscription(sub.clone(), vec![source.clone(), a])
            .unwrap();
        assert_eq!(store.nodes.len(), 2);
        assert!(store.find_node(&source.id).is_none());
        assert_eq!(store.ordered_nodes()[0].node.id, manual_id);
        assert_eq!(store.settings.current_node_id.as_ref(), Some(&manual_id));
        assert_eq!(store.selected_nodes_by_subscription[&sub.id], manual_id);
        assert_eq!(store.rules[0].node_id.as_ref(), Some(&manual_id));
        assert_eq!(
            store.rule_sets[0].rules[0].node_id.as_ref(),
            Some(&manual_id)
        );
        assert_eq!(store.rule_sets[0].node_id.as_ref(), Some(&manual_id));
        assert_eq!(
            store.rule_sets[0].node_ids,
            vec![manual_id.clone(), "a".into()]
        );
        assert!(
            matches!(&store.pools[0].mode, PoolMode::Explicit { node_ids } if node_ids == &vec![manual_id.clone(), "a".into()])
        );
        assert!(
            matches!(&store.chains[0].hops[0], ChainHop::Node { node_id } if node_id == &manual_id)
        );
        assert!(store.favorite_nodes.contains(&manual_id));
        assert_eq!(store.settings.node_core_overrides[&manual_id], "singbox");
    }

    #[test]
    fn manual_adoption_does_not_merge_ambiguous_backends_or_same_names() {
        for different_password in [false, true] {
            let mut store = AppStore::default();
            let sub = sample_url_sub("s");
            let a = sample_hy2("a", "First");
            let mut source = sample_hy2("new", "Same name");
            source.server = "same.example.test".into();
            store
                .upsert_subscription(sub.clone(), vec![a.clone()])
                .unwrap();
            store
                .append_nodes_to_profile(Some(&sub.id), vec![source.clone()])
                .unwrap();
            let manual_id = store.nodes.last().unwrap().node.id.clone();
            let mut incoming = vec![source.clone()];
            if different_password {
                if let crate::domain::ProtocolConfig::Hysteria2 { password, .. } =
                    &mut incoming[0].config
                {
                    *password = "different".into();
                }
            } else {
                incoming.push(source);
            }
            incoming.push(a);
            store.upsert_subscription(sub.clone(), incoming).unwrap();
            assert!(store
                .appended_node_ids
                .contains(&AppStore::node_override_key(&sub.id, &manual_id)));
            assert_eq!(store.ordered_nodes().last().unwrap().node.id, manual_id);
        }
    }

    #[test]
    fn adoption_requires_full_protocol_config_and_normalizes_a_collapsed_rule_pool() {
        let source = sample_hy2("remote", "Same");
        let mut different = source.clone();
        if let crate::domain::ProtocolConfig::Hysteria2 {
            obfs,
            obfs_password,
            ..
        } = &mut different.config
        {
            *obfs = Some("salamander".into());
            *obfs_password = Some("different-obfs".into());
        }
        assert_eq!(source.identity_key(), different.identity_key());
        assert!(!same_adoption_backend(&source, &different));
        let mut raw_different = source.clone();
        raw_different.raw = Some("name: Same\ntype: hysteria2\nserver: 203.10.98.188\nport: 443\npassword: same\ndialer-proxy: another-hop\n".into());
        assert!(!same_adoption_backend(&source, &raw_different));
        raw_different.raw = Some(
            "name: Same\ntype: hysteria2\nserver: 203.10.98.188\nport: 443\npassword: same\n"
                .into(),
        );
        assert!(same_adoption_backend(&source, &raw_different));
        let mut store = AppStore::default();
        let mut set = RuleSet::new_user("Collapsed", vec![]);
        set.strategy = RuleSetStrategy::Node;
        set.node_ids = vec!["remote".into(), "manual".into()];
        set.node_id = None;
        store.rule_sets.push(set);
        let mut unrelated = RuleSet::new_user("Untouched", vec![]);
        unrelated.node_ids = vec!["other".into()];
        unrelated.node_name = Some("Other name".into());
        store.rule_sets.push(unrelated);
        store.remap_adopted_node_references("id-s", "remote", "manual", "My name");
        assert_eq!(store.rule_sets[0].node_ids, vec!["manual"]);
        assert_eq!(store.rule_sets[0].node_id.as_deref(), Some("manual"));
        assert_eq!(store.rule_sets[0].node_name.as_deref(), Some("My name"));
        assert!(!store.rule_sets[0].is_node_pool());
        assert_eq!(store.rule_sets[1].node_id, None);
        assert_eq!(store.rule_sets[1].node_name.as_deref(), Some("Other name"));
    }

    #[test]
    fn refresh_rotated_parameters_keeps_selection_and_only_actual_local_edits() {
        use crate::domain::ProtocolConfig;
        let mut store = AppStore::default();
        let source = sample_hy2("old", "HK");
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();
        store.settings.current_node_id = Some("old".into());
        store
            .selected_nodes_by_subscription
            .insert("id-s".into(), "old".into());
        store.toggle_favorite_node("old").unwrap();
        store.rename_node("old", "我的香港".into()).unwrap();
        let mut local = store.find_node("old").unwrap().clone();
        local.port = 8443; // Explicit local port pin; password/server remain remote.
        store.update_node("old", local).unwrap();
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        for generation in 1..=2 {
            let mut remote = source.clone();
            remote.server = format!("new-{generation}.example.test");
            remote.port = 9443;
            if let ProtocolConfig::Hysteria2 { password, .. } = &mut remote.config {
                *password = format!("rotated-{generation}");
            }
            remote = remote.with_computed_id();
            store
                .upsert_subscription(sample_url_sub("s"), vec![remote.clone()])
                .unwrap();
            let effective = store.find_node("old").unwrap();
            assert_eq!(effective.name, "我的香港");
            assert_eq!(effective.server, remote.server);
            assert_eq!(effective.port, 8443);
            assert_eq!(effective.config, remote.config);
            assert_eq!(store.nodes.len(), 1);
            assert_eq!(store.settings.current_node_id.as_deref(), Some("old"));
            assert_eq!(store.selected_nodes_by_subscription["id-s"], "old");
            assert!(store.favorite_nodes.contains("old"));
            store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        }
        store.delete_node("old").unwrap();
        assert!(store.node_override_bases.is_empty());
    }

    #[test]
    fn refresh_name_fallback_is_unique_and_never_crosses_profiles_or_clones() {
        let mut store = AppStore::default();
        let a = sample_hy2("a", "Same");
        let mut b = sample_hy2("b", "Same");
        b.server = "other.example.test".into();
        store
            .upsert_subscription(sample_url_sub("s"), vec![a.clone(), b])
            .unwrap();
        store
            .upsert_subscription(sample_url_sub("t"), vec![sample_hy2("t", "Same")])
            .unwrap();
        store.rename_node("a", "local".into()).unwrap();
        let mut remote = a.clone();
        remote.server = "rotated.example.test".into();
        remote = remote.with_computed_id();
        store
            .upsert_subscription(sample_url_sub("s"), vec![remote.clone()])
            .unwrap();
        assert!(
            store.find_node("a").is_none(),
            "ambiguous old source names must not be matched"
        );
        assert_eq!(store.find_node(&remote.id).unwrap().name, "Same");
        assert_eq!(store.find_node("t").unwrap().server, a.server);

        // One old name, two new names: do not arbitrarily pin either new node.
        let mut one = remote.clone();
        one.server = "one.example.test".into();
        one = one.with_computed_id();
        let mut two = remote.clone();
        two.server = "two.example.test".into();
        two = two.with_computed_id();
        store
            .upsert_subscription(sample_url_sub("s"), vec![one.clone(), two.clone()])
            .unwrap();
        assert!(store.find_node(&remote.id).is_none());
        assert!(store.find_node(&one.id).is_some());
        assert!(store.find_node(&two.id).is_some());
    }

    #[test]
    fn refresh_rename_keeps_latest_raw_but_explicit_model_edits_keep_raw_cleared() {
        let mut store = AppStore::default();
        let mut source = sample_hy2("a", "HK");
        source.raw = Some("name: HK\ntype: hysteria2\npassword: old\n".into());
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();
        store.rename_node("a", "local".into()).unwrap();
        let mut remote = source.clone();
        remote.raw = Some("name: HK\ntype: hysteria2\npassword: new\n".into());
        store
            .upsert_subscription(sample_url_sub("s"), vec![remote.clone()])
            .unwrap();
        assert_eq!(store.find_node("a").unwrap().raw, remote.raw);
        let mut local = store.find_node("a").unwrap().clone();
        local.raw = None;
        local.port = 8443;
        store.update_node("a", local).unwrap();
        store
            .upsert_subscription(sample_url_sub("s"), vec![remote])
            .unwrap();
        assert!(store.find_node("a").unwrap().raw.is_none());
        assert_eq!(store.find_node("a").unwrap().port, 8443);
    }

    #[test]
    fn legacy_overrides_without_source_baseline_are_preserved_conservatively() {
        let mut store = AppStore::default();
        let source = sample_hy2("a", "HK");
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();
        let mut local = source.clone();
        local.server = "local.example.test".into();
        store
            .node_overrides
            .insert(AppStore::node_override_key("id-s", "a"), local);
        // Simulate pre-fix persistence: there is no trustworthy editing base.
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        store
            .upsert_subscription(sample_url_sub("s"), vec![source])
            .unwrap();
        assert_eq!(store.find_node("a").unwrap().server, "local.example.test");
        assert!(store.node_override_bases.is_empty());
    }

    #[test]
    fn deleted_subscription_node_returns_only_after_refresh() {
        let mut store = AppStore::default();
        let first = sample_hy2("a", "HK-01");
        let second = sample_hy2("b", "HK-02");
        store
            .upsert_subscription(sample_url_sub("s"), vec![first.clone(), second.clone()])
            .unwrap();
        store.settings.current_node_id = Some("a".into());

        let mut edited = second.clone();
        edited.name = "My HK-02".into();
        edited.port = 8443;
        store.update_node("b", edited).unwrap();
        store.delete_node("a").unwrap();
        assert!(store.find_node("a").is_none());
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b"));
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 1);
        assert!(store.deleted_node_ids.is_empty());

        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        assert!(store.find_node("a").is_none());
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 1);

        store
            .upsert_subscription(sample_url_sub("s"), vec![first, second])
            .unwrap();
        assert!(store.find_node("a").is_some());
        assert!(store.find_node("b").is_some());
        assert_eq!(store.find_node("a").unwrap().name, "HK-01");
        assert_eq!(store.find_node("a").unwrap().port, 443);
        assert_eq!(store.find_node("b").unwrap().name, "My HK-02");
        assert_eq!(store.find_node("b").unwrap().port, 8443);
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 2);
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b"));

        store.remove_subscription("id-s").unwrap();
        assert!(store.deleted_node_ids.is_empty());
    }

    #[test]
    fn restored_same_backend_node_cannot_take_selected_siblings_canonical_id() {
        let mut store = AppStore::default();
        let first = sample_hy2("", "HK-01").with_computed_id();
        let second = sample_hy2("", "HK-02").with_computed_id();
        let mut old_nodes = vec![second.clone(), first.clone()];
        ProxyNode::ensure_unique_ids(old_nodes.iter_mut());
        store
            .upsert_subscription(sample_url_sub("s"), old_nodes)
            .unwrap();
        let selected_id = store
            .nodes
            .iter()
            .find(|entry| entry.node.name == "HK-02")
            .unwrap()
            .node
            .id
            .clone();
        let deleted_id = store
            .nodes
            .iter()
            .find(|entry| entry.node.name == "HK-01")
            .unwrap()
            .node
            .id
            .clone();
        let mut edited = store.find_node(&selected_id).unwrap().clone();
        edited.name = "My selected node".into();
        edited.port = 8443;
        store.update_node(&selected_id, edited).unwrap();
        store.settings.current_node_id = Some(selected_id.clone());
        store.delete_node(&deleted_id).unwrap();

        let mut refreshed = vec![first, second];
        ProxyNode::ensure_unique_ids(refreshed.iter_mut());
        assert_eq!(refreshed[0].id, selected_id);
        store
            .upsert_subscription(sample_url_sub("s"), refreshed)
            .unwrap();
        let selected = store.find_node(&selected_id).unwrap();
        assert_eq!(selected.name, "My selected node");
        assert_eq!(selected.port, 8443);
        assert_eq!(store.settings.current_node_id.as_ref(), Some(&selected_id));
        let restored = store
            .nodes
            .iter()
            .find(|entry| entry.node.name == "HK-01")
            .unwrap();
        assert_ne!(restored.node.id, selected_id);
        assert_eq!(restored.node.port, 443);
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 2);
    }

    #[test]
    fn restoring_same_backend_node_preserves_rotating_siblings_edits_and_selection() {
        let mut store = AppStore::default();
        let first = sample_hy2("", "HK-01").with_computed_id();
        let second = sample_hy2("", "HK-02").with_computed_id();
        let mut old_nodes = vec![second.clone(), first.clone()];
        ProxyNode::ensure_unique_ids(old_nodes.iter_mut());
        let selected_id = old_nodes[0].id.clone();
        let deleted_id = old_nodes[1].id.clone();
        store
            .upsert_subscription(sample_url_sub("s"), old_nodes)
            .unwrap();
        let mut edited = store.find_node(&selected_id).unwrap().clone();
        edited.name = "My rotating node".into();
        edited.port = 8443;
        store.update_node(&selected_id, edited).unwrap();
        store.settings.current_node_id = Some(selected_id.clone());
        store.delete_node(&deleted_id).unwrap();

        let mut rotated = second;
        rotated.server = "rotated.example.test".into();
        let mut refreshed = vec![first, rotated.with_computed_id()];
        ProxyNode::ensure_unique_ids(refreshed.iter_mut());
        assert_eq!(refreshed[0].id, selected_id);
        store
            .upsert_subscription(sample_url_sub("s"), refreshed)
            .unwrap();
        let selected = store.find_node(&selected_id).unwrap();
        assert_eq!(selected.name, "My rotating node");
        assert_eq!(selected.port, 8443);
        assert_eq!(selected.server, "rotated.example.test");
        assert_eq!(store.settings.current_node_id.as_ref(), Some(&selected_id));
        let restored = store
            .nodes
            .iter()
            .find(|entry| entry.node.name == "HK-01")
            .unwrap();
        assert_ne!(restored.node.id, selected_id);
        assert_eq!(restored.node.port, 443);
        assert_eq!(restored.node.server, "203.10.98.188");
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 2);
    }

    #[test]
    fn refresh_restores_legacy_hidden_nodes_and_keeps_manual_nodes_and_edits() {
        let mut store = AppStore::default();
        let source: Vec<_> = (0..39)
            .map(|index| {
                let mut node = sample_hy2("", &format!("Node-{index}"));
                node.server = format!("node-{index}.example.test");
                node.with_computed_id()
            })
            .collect();
        // The same backend in another profile forces two restored nodes to
        // use salted ids, as in stores created by earlier versions.
        let foreign = sample_hy2("foreign", "Foreign");
        store
            .upsert_subscription(
                sample_url_sub("t"),
                vec![source[0].clone(), source[1].clone(), foreign],
            )
            .unwrap();
        store.delete_node("foreign").unwrap();
        let foreign_marker = AppStore::node_override_key("id-t", "foreign");
        store.deleted_node_ids.insert(foreign_marker.clone());
        store
            .upsert_subscription(sample_url_sub("s"), source.clone())
            .unwrap();
        let imported: Vec<_> = store
            .ordered_nodes()
            .into_iter()
            .filter(|entry| entry.subscription_id == "id-s")
            .map(|entry| entry.node.clone())
            .collect();
        assert_ne!(imported[0].id, source[0].id);
        assert_ne!(imported[1].id, source[1].id);

        let edited_id = imported[30].id.clone();
        let mut edited = imported[30].clone();
        edited.name = "My edited name".into();
        store.update_node(&edited_id, edited).unwrap();
        store.settings.current_node_id = Some(edited_id.clone());

        let manual = sample_hy2("", "Manual");
        store
            .append_nodes_to_profile(Some("id-s"), vec![manual])
            .unwrap();
        let manual_entry = store
            .nodes
            .iter()
            .find(|entry| {
                entry.subscription_id == "id-s"
                    && store
                        .appended_node_ids
                        .contains(&AppStore::node_override_key("id-s", &entry.node.id))
            })
            .unwrap()
            .node
            .clone();
        for node in imported.iter().take(26) {
            store.delete_node(&node.id).unwrap();
            store
                .deleted_node_ids
                .insert(AppStore::node_override_key("id-s", &node.id));
        }
        // Also retain a pre-identity-hash deletion marker from older stores.
        use sha2::{Digest, Sha256};
        let legacy = hex::encode(
            &Sha256::digest(
                format!(
                    "id-s|{}|{}|{}|{}",
                    source[2].name,
                    source[2].server,
                    source[2].port,
                    source[2].protocol.as_str()
                )
                .as_bytes(),
            )[..16],
        );
        store
            .deleted_node_ids
            .insert(AppStore::node_override_key("id-s", &legacy));
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 14);
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 14);

        store
            .upsert_subscription(sample_url_sub("s"), source.clone())
            .unwrap();
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 40);
        let names: Vec<_> = store
            .ordered_nodes()
            .into_iter()
            .filter(|entry| entry.subscription_id == "id-s")
            .map(|entry| entry.node.name.clone())
            .collect();
        let mut expected_names: Vec<_> = source.iter().map(|node| node.name.clone()).collect();
        expected_names[30] = "My edited name".into();
        expected_names.push("Manual".into());
        assert_eq!(names, expected_names);
        assert_eq!(
            serde_json::to_value(store.find_node(&manual_entry.id).unwrap()).unwrap(),
            serde_json::to_value(&manual_entry).unwrap()
        );
        assert_eq!(store.settings.current_node_id.as_ref(), Some(&edited_id));
        assert!(store.deleted_node_ids.contains(&foreign_marker));
        assert_eq!(store.deleted_node_ids.len(), 1);
        assert_eq!(store.get_subscription("id-t").unwrap().node_count, 2);
        let tag_prefixes: std::collections::HashSet<_> = store
            .nodes
            .iter()
            .map(|entry| entry.node.id.chars().take(16).collect::<String>())
            .collect();
        assert_eq!(tag_prefixes.len(), store.nodes.len());

        // Removing a manual addition is permanent because it is not in the
        // source subscription; refreshing must not manufacture it again.
        store.delete_node(&manual_entry.id).unwrap();
        store
            .upsert_subscription(sample_url_sub("s"), source)
            .unwrap();
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 39);
        assert!(store.find_node(&manual_entry.id).is_none());
    }

    #[test]
    fn toggle_favorite_node_flips_state_and_rejects_unknown_id() {
        let mut store = AppStore::default();
        store
            .upsert_subscription(sample_url_sub("s"), vec![sample_hy2("a", "HK-01")])
            .unwrap();

        assert!(store.toggle_favorite_node("a").unwrap());
        assert!(store.favorite_nodes.contains("a"));
        assert!(!store.toggle_favorite_node("a").unwrap());
        assert!(!store.favorite_nodes.contains("a"));

        assert!(store.toggle_favorite_node("does-not-exist").is_err());
    }

    #[test]
    fn refresh_preserves_legacy_selection_and_favorite_after_rename() {
        let mut store = AppStore::default();
        let source = sample_hy2("legacy", "HK-01");
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();
        store.settings.current_node_id = Some("legacy".into());
        store.toggle_favorite_node("legacy").unwrap();
        let mut refreshed = source.clone().with_computed_id();
        refreshed.name = "HK-renamed".into();
        store
            .upsert_subscription(sample_url_sub("s"), vec![refreshed])
            .unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("legacy"));
        assert!(store.favorite_nodes.contains("legacy"));
        assert_eq!(store.find_node("legacy").unwrap().name, "HK-renamed");
    }

    #[test]
    fn legacy_deleted_node_returns_on_refresh_with_new_hash() {
        use sha2::{Digest, Sha256};
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let mut source = sample_hy2("unused", "HK-01");
        source.id = hex::encode(
            &Sha256::digest(
                format!(
                    "{}|{}|{}|{}|{}",
                    sub.id,
                    source.name,
                    source.server,
                    source.port,
                    source.protocol.as_str()
                )
                .as_bytes(),
            )[..16],
        );
        store
            .upsert_subscription(sub.clone(), vec![source.clone()])
            .unwrap();
        store.delete_node(&source.id).unwrap();
        store
            .deleted_node_ids
            .insert(AppStore::node_override_key(&sub.id, &source.id));
        let mut store = parse_store(&serialize_store(&store).unwrap()).unwrap();
        assert!(store.nodes.is_empty());
        store
            .upsert_subscription(sub, vec![source.with_computed_id()])
            .unwrap();
        assert_eq!(store.nodes.len(), 1);
        assert_eq!(store.nodes[0].node.name, "HK-01");
        assert_eq!(store.get_subscription("id-s").unwrap().node_count, 1);
        assert!(store.deleted_node_ids.is_empty());
    }

    #[test]
    fn legacy_override_survives_new_hash_import() {
        use sha2::{Digest, Sha256};
        let mut store = AppStore::default();
        let sub = sample_url_sub("s");
        let mut source = sample_hy2("unused", "HK-01");
        source.id = hex::encode(
            &Sha256::digest(
                format!(
                    "{}|{}|{}|{}|{}",
                    sub.id,
                    source.name,
                    source.server,
                    source.port,
                    source.protocol.as_str()
                )
                .as_bytes(),
            )[..16],
        );
        let old_id = source.id.clone();
        store
            .upsert_subscription(sub.clone(), vec![source.clone()])
            .unwrap();
        let mut edited = source.clone();
        edited.server = "edited.example.com".into();
        store.update_node(&old_id, edited).unwrap();
        store
            .upsert_subscription(sub, vec![source.with_computed_id()])
            .unwrap();
        assert_eq!(
            store.find_node(&old_id).unwrap().server,
            "edited.example.com"
        );
    }

    #[test]
    fn same_backend_across_subscriptions_keeps_unique_stable_ids() {
        let mut store = AppStore::default();
        let source = sample_hy2("shared", "HK-01").with_computed_id();
        store
            .upsert_subscription(sample_url_sub("s"), vec![source.clone()])
            .unwrap();
        store
            .upsert_subscription(sample_url_sub("t"), vec![source.clone()])
            .unwrap();
        let second_id = store.nodes[1].node.id.clone();
        assert_ne!(store.nodes[0].node.id[..16], second_id[..16]);
        store
            .upsert_subscription(sample_url_sub("t"), vec![source])
            .unwrap();
        assert_eq!(store.nodes[1].node.id, second_id);
    }

    #[test]
    fn favorite_survives_rename_and_resubscribe_but_not_a_ip_port_change() {
        // Business intent: a favorite is keyed on the node's stable content-hash
        // id (server/port/protocol/credentials), so a subscription refresh that
        // only changes display name/remark must NOT lose the favorite — but a
        // refresh where the node's underlying id truly changes (ip/port/cred
        // rotated) has nothing left to point at and must be garbage-collected,
        // otherwise `favorite_nodes` grows with ids no node will ever have again.
        let mut store = AppStore::default();
        store
            .upsert_subscription(sample_url_sub("s"), vec![sample_hy2("a", "HK-01")])
            .unwrap();
        assert!(store.toggle_favorite_node("a").unwrap());

        // Airport renamed the node under the same subscription refresh — id
        // ("a") stays the same in this test because id is caller-supplied here,
        // mirroring how `ProxyNode::compute_id` would keep it stable in
        // production since name isn't a hash input. Favorite must survive.
        store
            .upsert_subscription(sample_url_sub("s"), vec![sample_hy2("a", "HK-01-Renamed")])
            .unwrap();
        assert!(store.favorite_nodes.contains("a"));

        // 原节点被不同名称和后端的新节点替换，不能仅凭同配置迁移收藏。
        let mut moved = sample_hy2("a-new-ip", "Different node");
        moved.server = "203.0.113.20".into();
        store
            .upsert_subscription(sample_url_sub("s"), vec![moved])
            .unwrap();
        assert!(!store.favorite_nodes.contains("a"));
    }

    #[test]
    fn favorite_is_gc_ed_when_its_subscription_is_removed() {
        let mut store = AppStore::default();
        store
            .upsert_subscription(sample_url_sub("s"), vec![sample_hy2("a", "HK-01")])
            .unwrap();
        assert!(store.toggle_favorite_node("a").unwrap());

        store.remove_subscription("id-s").unwrap();
        assert!(
            store.favorite_nodes.is_empty(),
            "favorite must not linger once its only node is gone"
        );
    }

    #[test]
    fn set_runtime_source_selects_custom_and_falls_back_on_delete() {
        let mut store = AppStore::default();
        let mut sub = sample_url_sub("s");
        sub.id = "sb1".into();
        sub.source = crate::domain::SubscriptionSource::Custom {
            content:
                r#"{"inbounds":[{"type":"mixed","listen_port":1}],"outbounds":[{"type":"direct"}]}"#
                    .into(),
            kind: crate::domain::CustomConfigKind::Singbox,
        };
        store.upsert_subscription(sub, Vec::new()).unwrap();
        store
            .set_runtime_source(crate::domain::RuntimeSource::Singbox { id: "sb1".into() })
            .unwrap();
        assert_eq!(store.settings.runtime_source, "singbox:sb1");
        store.remove_subscription("sb1").unwrap();
        assert_eq!(store.settings.runtime_source, "generated");
    }

    fn add_custom_selection_profile(store: &mut AppStore, kind: crate::domain::CustomConfigKind) {
        let mut sub = sample_url_sub("custom");
        sub.enabled = false;
        sub.source = crate::domain::SubscriptionSource::Custom {
            content: "{}".into(),
            kind,
        };
        store.upsert_subscription(sub, Vec::new()).unwrap();
    }

    #[test]
    fn custom_card_selects_each_kind_without_changing_the_generated_pool() {
        use crate::domain::CustomConfigKind;
        for kind in [
            CustomConfigKind::Singbox,
            CustomConfigKind::Xray,
            CustomConfigKind::Mihomo,
        ] {
            let mut store = selection_memory_store();
            store.settings.preferred_core_type = Some("xray".into());
            add_custom_selection_profile(&mut store, kind);
            let flags: Vec<_> = store.subscriptions.iter().map(|s| s.enabled).collect();
            let nodes = serde_json::to_value(&store.nodes).unwrap();
            store.activate_subscription("id-custom").unwrap();
            assert_eq!(store.settings.runtime_source, "singbox:id-custom");
            assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
            assert_eq!(store.settings.preferred_core_type.as_deref(), Some("xray"));
            assert_eq!(
                flags,
                store
                    .subscriptions
                    .iter()
                    .map(|s| s.enabled)
                    .collect::<Vec<_>>()
            );
            assert_eq!(nodes, serde_json::to_value(&store.nodes).unwrap());
            let restored = parse_store(&serialize_store(&store).unwrap()).unwrap();
            assert_eq!(restored.settings.runtime_source, "singbox:id-custom");
            assert!(matches!(&restored.subscriptions.last().unwrap().source,
                crate::domain::SubscriptionSource::Custom { kind: actual, .. } if *actual == kind));
        }
    }

    #[test]
    fn generated_card_leaves_custom_and_restores_profile_selection() {
        let mut store = selection_memory_store();
        add_custom_selection_profile(&mut store, crate::domain::CustomConfigKind::Singbox);
        store.activate_subscription("id-custom").unwrap();
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.runtime_source, "generated");
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b1"));
        store.settings.current_node_id = Some("b2".into());
        store.activate_subscription("id-custom").unwrap();
        store.activate_subscription("id-a").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
        store.activate_subscription("id-custom").unwrap();
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.current_node_id.as_deref(), Some("b2"));
    }

    #[test]
    fn leaving_custom_in_mix_mode_does_not_toggle_off_an_enabled_member() {
        let mut store = selection_memory_store();
        store.set_mix_mode(true).unwrap();
        store.activate_subscription("id-b").unwrap();
        add_custom_selection_profile(&mut store, crate::domain::CustomConfigKind::Mihomo);
        store.activate_subscription("id-custom").unwrap();
        store.activate_subscription("id-b").unwrap();
        assert_eq!(store.settings.runtime_source, "generated");
        assert!(store
            .subscriptions
            .iter()
            .filter(|s| s.source.contributes_nodes())
            .all(|s| s.enabled));
        assert_eq!(store.settings.current_node_id.as_deref(), Some("a2"));
        store.activate_subscription("id-b").unwrap();
        assert!(
            !store
                .subscriptions
                .iter()
                .find(|s| s.id == "id-b")
                .unwrap()
                .enabled
        );
        store.activate_subscription("id-custom").unwrap();
        store.activate_subscription("id-b").unwrap();
        assert!(
            store
                .subscriptions
                .iter()
                .find(|s| s.id == "id-b")
                .unwrap()
                .enabled
        );
        assert_eq!(store.settings.runtime_source, "generated");
    }

    #[test]
    fn unknown_activation_does_not_change_the_selected_custom_source() {
        let mut store = selection_memory_store();
        add_custom_selection_profile(&mut store, crate::domain::CustomConfigKind::Xray);
        store.activate_subscription("id-custom").unwrap();
        let before = serialize_store(&store).unwrap();
        assert!(store.activate_subscription("missing").is_err());
        assert_eq!(serialize_store(&store).unwrap(), before);
    }

    // ---- Proxy Chain: pool/chain CRUD -------------------------------------

    fn mk_stored_node(id: &str, name: &str) -> StoredNode {
        use crate::domain::{Protocol, ProtocolConfig, ProxyNode};
        StoredNode {
            subscription_id: "sub-1".into(),
            node: ProxyNode {
                id: id.into(),
                name: name.into(),
                protocol: Protocol::Shadowsocks,
                server: "example.com".into(),
                port: 8388,
                tls: None,
                transport: None,
                udp: None,
                config: ProtocolConfig::Shadowsocks {
                    method: "aes-128-gcm".into(),
                    password: "secret".into(),
                    plugin: None,
                    plugin_opts: None,
                    shadow_tls: None,
                },
                source: None,
                raw: None,
                latency_ms: None,
                latency_at: None,
                server_dns: None,
            },
            latency_method: None,
            latency_error: None,
        }
    }

    #[test]
    fn create_pool_rejects_duplicate_name_case_insensitively() {
        use crate::domain::PoolMode;
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "HK-1"));
        store
            .create_pool(
                "香港",
                PoolMode::Explicit {
                    node_ids: vec!["n1".into()],
                },
            )
            .unwrap();
        let err = store
            .create_pool(
                "香港",
                PoolMode::Explicit {
                    node_ids: vec!["n1".into()],
                },
            )
            .unwrap_err();
        assert!(err.to_string().contains("已存在同名"));
    }

    #[test]
    fn update_node_latency_keeps_real_probe_over_tcp_ping() {
        for method in ["clash_api", "xray_http", "singbox_http", "mihomo_http"] {
            for latency in [Some(120), None] {
                let mut store = AppStore::default();
                store.nodes.push(mk_stored_node("n1", "HK-1"));
                assert!(store.update_node_latency("n1", Some(40), 100, "tcp"));
                assert!(store.update_node_latency_with_error(
                    "n1",
                    latency,
                    200,
                    method,
                    Some("timeout: timeout")
                ));
                let before = serde_json::to_value(&store.nodes[0]).unwrap();
                for tcp_latency in [Some(20), None] {
                    assert!(
                        !store.update_node_latency_with_error(
                            "n1",
                            tcp_latency,
                            300,
                            "tcp",
                            Some("tcp: timeout")
                        ),
                        "{method}: {latency:?} must survive TCP {tcp_latency:?}"
                    );
                    assert_eq!(serde_json::to_value(&store.nodes[0]).unwrap(), before);
                }
                assert!(!store.update_node_latency_with_error(
                    "n1",
                    None,
                    400,
                    "invalid_method",
                    Some("ignored")
                ));
                assert_eq!(serde_json::to_value(&store.nodes[0]).unwrap(), before);
                assert!(!store.update_node_latency("missing", Some(5), 500, "tcp"));
            }
        }
    }

    #[test]
    fn latency_errors_belong_only_to_the_current_failed_probe() {
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "HK-1"));
        for method in [
            "tcp",
            "clash_api",
            "xray_http",
            "singbox_http",
            "mihomo_http",
        ] {
            for error in [Some("timeout: timeout"), Some("connection: refused"), None] {
                assert!(store.update_node_latency_with_error("n1", None, 100, method, error));
                assert_eq!(store.nodes[0].latency_error.as_deref(), error);
            }
            assert!(store.update_node_latency_with_error(
                "n1",
                None,
                200,
                method,
                Some("timeout: timeout")
            ));
            // Existing callers carry no error: never reuse an older failure.
            assert!(store.update_node_latency("n1", None, 300, method));
            assert_eq!(store.nodes[0].latency_error, None);
            assert!(store.update_node_latency_with_error(
                "n1",
                Some(42),
                400,
                method,
                Some("stale error on success")
            ));
            assert_eq!(store.nodes[0].latency_error, None);
        }
    }

    #[test]
    fn latency_metadata_survives_save_reload_with_local_overrides() {
        let path = test_store_path("latency-metadata");
        let mut store = AppStore::default();
        let sub = sample_url_sub("latency");
        store.subscriptions.push(sub.clone());
        for (index, method) in ["clash_api", "xray_http", "singbox_http", "mihomo_http"]
            .iter()
            .enumerate()
        {
            for (suffix, latency) in [("ok", Some(123)), ("failed", None)] {
                let id = format!("n{index}-{suffix}");
                store.nodes.push(stored_node(&sub.id, &id));
                // The override snapshot predates the probe and must not
                // restore its empty latency fields over the current result.
                store.rename_node(&id, format!("本地名称-{id}")).unwrap();
                assert!(store.update_node_latency_with_error(
                    &id,
                    latency,
                    1234,
                    method,
                    Some("timeout: timeout")
                ));
            }
        }
        let expected = serde_json::to_value(&store.nodes).unwrap();
        store.save(&path).unwrap();
        let mut loaded = AppStore::load(&path, None).unwrap();
        assert_eq!(serde_json::to_value(&loaded.nodes).unwrap(), expected);
        let ids: Vec<_> = loaded.nodes.iter().map(|n| n.node.id.clone()).collect();
        for id in ids {
            assert!(!loaded.update_node_latency(&id, Some(1), 2345, "tcp"));
            assert!(!loaded.update_node_latency(&id, None, 2346, "tcp"));
        }
        assert_eq!(serde_json::to_value(&loaded.nodes).unwrap(), expected);
        loaded.save(&path).unwrap();
        assert_eq!(
            serde_json::to_value(&AppStore::load(&path, None).unwrap().nodes).unwrap(),
            expected
        );
        let probes: Vec<_> = loaded
            .nodes
            .iter()
            .map(|n| (n.node.id.clone(), n.latency_method.clone().unwrap()))
            .collect();
        for (id, method) in probes {
            assert!(loaded.update_node_latency_with_error(
                &id,
                Some(42),
                3456,
                &method,
                Some("discarded on success")
            ));
        }
        loaded.save(&path).unwrap();
        let recovered = AppStore::load(&path, None).unwrap();
        assert!(recovered.nodes.iter().all(|n| n.node.latency_ms == Some(42)
            && n.node.latency_at == Some(3456)
            && n.latency_error.is_none()));
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn latency_error_is_optional_and_reload_clears_inconsistent_errors() {
        let legacy = serde_json::to_value(stored_node("sub", "legacy")).unwrap();
        assert!(legacy.get("latency_error").is_none());
        let restored: StoredNode = serde_json::from_value(legacy.clone()).unwrap();
        assert_eq!(restored.latency_error, None);
        for (latency, tested_at, expected) in [
            (Some(25), Some(100), None),
            (None, None, None),
            (None, Some(100), Some("timeout: timeout")),
        ] {
            let mut node = legacy.clone();
            node["latency_ms"] = serde_json::json!(latency);
            node["latency_at"] = serde_json::json!(tested_at);
            node["latency_method"] = serde_json::json!("singbox_http");
            node["latency_error"] = serde_json::json!("timeout: timeout");
            let restored = store_from_json(serde_json::json!({"nodes": [node]}));
            assert_eq!(restored.nodes[0].latency_error.as_deref(), expected);
        }
    }

    #[test]
    fn unsupported_and_legacy_errors_persist_only_safe_messages() {
        let path = test_store_path("unsupported-safe-errors");
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "test"));
        for (error, expected) in [
            (
                Some("unsupported: 此节点参数不受支持"),
                Some("unsupported: 此节点参数不受支持"),
            ),
            (
                Some(LEGACY_QUIC_PING_ERROR),
                Some("unsupported: QUIC-only 协议没有可供 TCP Ping 的端口"),
            ),
            (
                Some(LEGACY_NO_CORE_ERROR),
                Some("unsupported: 请先启动代理以测试此协议"),
            ),
            (
                Some("request failed: https://user:SECRET@example.com/private"),
                None,
            ),
            (None, None),
        ] {
            assert!(store.update_node_latency_with_error("n1", None, 100, "unsupported", error));
            store.save(&path).unwrap();
            let restored = AppStore::load(&path, None).unwrap();
            assert_eq!(
                restored.nodes[0].latency_method.as_deref(),
                Some("unsupported")
            );
            assert_eq!(restored.nodes[0].node.latency_at, Some(100));
            assert_eq!(restored.nodes[0].latency_error.as_deref(), expected);
            assert!(!serialize_store(&store).unwrap().contains("SECRET"));
        }
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
        for prefix in [
            "timeout",
            "unsupported",
            "config",
            "tls",
            "connection",
            "http",
            "core",
            "missing_core",
        ] {
            let safe = format!("{prefix}: 服务生成的安全消息");
            assert_eq!(
                AppStore::safe_latency_error(Some(&safe)).as_deref(),
                Some(safe.as_str())
            );
        }
        for method in [
            "tcp",
            "clash_api",
            "xray_http",
            "singbox_http",
            "mihomo_http",
        ] {
            assert!(store.update_node_latency_with_error("n1", None, 200, method, Some("timeout")));
            assert_eq!(
                store.nodes[0].latency_error.as_deref(),
                Some("timeout: 测速请求超时")
            );
            assert!(store.update_node_latency_with_error(
                "n1",
                None,
                201,
                method,
                Some("raw stderr SECRET")
            ));
            assert_eq!(store.nodes[0].latency_error, None);
            let mut value = serde_json::to_value(&store).unwrap();
            value["nodes"][0]["latency_error"] = serde_json::json!("raw saved stderr SECRET");
            let restored = store_from_json(value);
            assert_eq!(restored.nodes[0].latency_error, None);
            assert!(!serialize_store(&restored).unwrap().contains("SECRET"));
        }
    }

    #[test]
    fn legacy_ping_unsupported_does_not_replace_real_probe_results() {
        for method in ["clash_api", "xray_http", "singbox_http", "mihomo_http"] {
            for latency in [Some(42), None] {
                let mut store = AppStore::default();
                store.nodes.push(mk_stored_node("n1", "test"));
                store.update_node_latency_with_error(
                    "n1",
                    latency,
                    100,
                    method,
                    Some("tls: 安全错误"),
                );
                let before = serde_json::to_value(&store.nodes[0]).unwrap();
                for error in [LEGACY_QUIC_PING_ERROR, LEGACY_NO_CORE_ERROR] {
                    assert!(!store.update_node_latency_with_error(
                        "n1",
                        None,
                        200,
                        "unsupported",
                        Some(error)
                    ));
                    assert_eq!(serde_json::to_value(&store.nodes[0]).unwrap(), before);
                }
                // A new isolated probe may legitimately report an unsupported shape.
                assert!(store.update_node_latency_with_error(
                    "n1",
                    None,
                    300,
                    "unsupported",
                    Some("unsupported: 此节点参数不受支持")
                ));
                assert_eq!(
                    store.nodes[0].latency_method.as_deref(),
                    Some("unsupported")
                );
            }
        }
    }

    #[test]
    fn refresh_and_edit_reset_latency_metadata_but_keep_appended_results() {
        for edited in [false, true] {
            let mut store = AppStore::default();
            let sub = sample_url_sub("latency");
            let mut source = stored_node(&sub.id, "remote").node;
            store
                .upsert_subscription(sub.clone(), vec![source.clone()])
                .unwrap();
            store.nodes.push(stored_node("other-sub", "other"));
            assert!(store.update_node_latency_with_error(
                "other",
                None,
                99,
                "singbox_http",
                Some("connection: refused")
            ));
            if edited {
                let mut node = source.clone();
                node.port = 8443;
                store.update_node("remote", node).unwrap();
            }
            // Imported/copied latency is not a new measurement.
            source.latency_ms = Some(999);
            source.latency_at = Some(1);
            store
                .append_nodes_to_profile(Some(&sub.id), vec![source.clone()])
                .unwrap();
            let clone = store.nodes.last().unwrap();
            let clone_id = clone.node.id.clone();
            assert_eq!(clone.node.latency_ms, None);
            assert_eq!(clone.node.latency_at, None);
            assert_eq!(clone.latency_method, None);
            assert_eq!(clone.latency_error, None);
            for id in ["remote", clone_id.as_str()] {
                assert!(store.update_node_latency_with_error(
                    id,
                    None,
                    100,
                    "mihomo_http",
                    Some("timeout: timeout")
                ));
            }
            store.upsert_subscription(sub, vec![source]).unwrap();
            let remote = store.nodes.iter().find(|n| n.node.id == "remote").unwrap();
            assert_eq!(remote.node.latency_ms, None);
            assert_eq!(remote.node.latency_at, None);
            assert_eq!(remote.latency_method, None);
            assert_eq!(remote.latency_error, None);
            let other = store.nodes.iter().find(|n| n.node.id == "other").unwrap();
            assert_eq!(other.node.latency_at, Some(99));
            assert_eq!(other.latency_method.as_deref(), Some("singbox_http"));
            assert_eq!(other.latency_error.as_deref(), Some("connection: refused"));
            let clone = store.nodes.iter().find(|n| n.node.id == clone_id).unwrap();
            assert_eq!(clone.node.latency_at, Some(100));
            assert_eq!(clone.latency_method.as_deref(), Some("mihomo_http"));
            assert_eq!(clone.latency_error.as_deref(), Some("timeout: timeout"));
            let edited_clone = clone.node.clone();
            store.update_node(&clone_id, edited_clone).unwrap();
            let reloaded = parse_store(&serialize_store(&store).unwrap()).unwrap();
            let clone = reloaded
                .nodes
                .iter()
                .find(|n| n.node.id == clone_id)
                .unwrap();
            assert_eq!(clone.node.latency_ms, None);
            assert_eq!(clone.node.latency_at, None);
            assert_eq!(clone.latency_method, None);
            assert_eq!(clone.latency_error, None);
        }
    }

    #[test]
    fn create_pool_explicit_mode_rejects_unknown_node_id() {
        // A dangling node id in an Explicit pool would silently drop that
        // member at build time (filter_pool_tags-style code only emits tags
        // present in `nodes`) — better to reject it up front than let the
        // user believe a node is in the pool when it never resolves.
        use crate::domain::PoolMode;
        let mut store = AppStore::default();
        let err = store
            .create_pool(
                "坏池",
                PoolMode::Explicit {
                    node_ids: vec!["does-not-exist".into()],
                },
            )
            .unwrap_err();
        assert!(err.to_string().contains("不存在的节点"));
    }

    #[test]
    fn create_pool_explicit_mode_requires_at_least_one_node() {
        use crate::domain::PoolMode;
        let mut store = AppStore::default();
        let err = store
            .create_pool("空池", PoolMode::Explicit { node_ids: vec![] })
            .unwrap_err();
        assert!(err.to_string().contains("至少需要选择一个节点"));
    }

    #[test]
    fn create_pool_keyword_mode_rejects_include_exclude_overlap() {
        use crate::domain::PoolMode;
        let mut store = AppStore::default();
        let err = store
            .create_pool(
                "冲突池",
                PoolMode::Keyword {
                    include: vec!["香港".into()],
                    exclude: vec!["香港".into()],
                },
            )
            .unwrap_err();
        assert!(err.to_string().contains("不能同时出现在白名单和黑名单"));
    }

    #[test]
    fn delete_pool_blocked_while_a_chain_references_it() {
        // Deleting a pool a chain depends on would leave that chain with a
        // dangling hop — the config builder degrades that to "chain absent"
        // (see build_chain_outbounds_for), silently breaking a route the
        // user thinks is still configured. Block the delete instead.
        use crate::domain::{ChainHop, PoolMode};
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "HK-1"));
        store.nodes.push(mk_stored_node("n2", "Exit"));
        let pool = store
            .create_pool(
                "落地池",
                PoolMode::Explicit {
                    node_ids: vec!["n1".into()],
                },
            )
            .unwrap();
        store
            .create_chain(
                "链A",
                vec![
                    ChainHop::Pool {
                        pool_id: pool.id.clone(),
                    },
                    ChainHop::Node {
                        node_id: "n2".into(),
                    },
                ],
            )
            .unwrap();
        let err = store.delete_pool(&pool.id).unwrap_err();
        assert!(err.to_string().contains("链路引用"));
        assert_eq!(
            store.pools.len(),
            1,
            "blocked delete must not remove the pool"
        );
    }

    #[test]
    fn create_chain_requires_at_least_two_hops() {
        // A single-hop "chain" is just a node/pool pin — RuleTarget::Node or
        // a keyword Filter pool already cover that; allowing a 1-hop chain
        // would be a redundant, confusing second way to say the same thing.
        use crate::domain::ChainHop;
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "Only"));
        let err = store
            .create_chain(
                "单跳",
                vec![ChainHop::Node {
                    node_id: "n1".into(),
                }],
            )
            .unwrap_err();
        assert!(err.to_string().contains("至少需要 2 跳"));
    }

    #[test]
    fn create_chain_rejects_unknown_node_and_pool_ids() {
        use crate::domain::ChainHop;
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "Entry"));
        let err = store
            .create_chain(
                "坏链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "does-not-exist".into(),
                    },
                ],
            )
            .unwrap_err();
        assert!(err.to_string().contains("不存在的节点"));

        let err = store
            .create_chain(
                "坏链2",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Pool {
                        pool_id: "pool-nope".into(),
                    },
                ],
            )
            .unwrap_err();
        assert!(err.to_string().contains("不存在的节点池"));
    }

    #[test]
    fn delete_chain_blocked_while_a_rule_set_references_it() {
        use crate::domain::{ChainHop, Rule, RuleSet, RuleSetStrategy, RuleTarget, RuleType};
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "A"));
        store.nodes.push(mk_stored_node("n2", "B"));
        let chain = store
            .create_chain(
                "被引用链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "n2".into(),
                    },
                ],
            )
            .unwrap();
        // The set must hold at least one effective rule: an empty set emits
        // nothing to the kernel config, so its whole-set pin is not a live
        // reference (see chain_usage_ignores_references_that_reach_no_config).
        let mut set = RuleSet::new_user(
            "规则集",
            vec![Rule::new(
                RuleType::DomainSuffix,
                "example.com".into(),
                RuleTarget::Proxy,
                0,
            )],
        );
        set.strategy = RuleSetStrategy::Chain;
        set.chain_id = Some(chain.id.clone());
        store.rule_sets.push(set);

        let err = store.delete_chain(&chain.id).unwrap_err();
        assert!(err.to_string().contains("规则集引用"));
        assert_eq!(
            store.chains.len(),
            1,
            "blocked delete must not remove the chain"
        );
    }

    #[test]
    fn chain_rule_usage_dedups_set_level_and_per_rule_references() {
        use crate::domain::{ChainHop, Rule, RuleSet, RuleSetStrategy, RuleTarget, RuleType};
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "A"));
        store.nodes.push(mk_stored_node("n2", "B"));
        let chain = store
            .create_chain(
                "被引用链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "n2".into(),
                    },
                ],
            )
            .unwrap();

        // Set A: whole-set chain pin AND a per-rule chain target — must count
        // this set exactly once.
        let mut set_a = RuleSet::new_user("集合A", vec![]);
        set_a.strategy = RuleSetStrategy::Chain;
        set_a.chain_id = Some(chain.id.clone());
        let mut rule_a = Rule::new(
            RuleType::DomainSuffix,
            "example.com".into(),
            RuleTarget::Chain,
            0,
        );
        rule_a.chain_id = Some(chain.id.clone());
        set_a.rules.push(rule_a);
        // Set B: only a per-rule reference.
        let mut set_b = RuleSet::new_user("集合B", vec![]);
        let mut rule_b = Rule::new(
            RuleType::DomainSuffix,
            "other.com".into(),
            RuleTarget::Chain,
            0,
        );
        rule_b.chain_id = Some(chain.id.clone());
        set_b.rules.push(rule_b);
        // Set C: unrelated set, must not appear.
        let set_c = RuleSet::new_user("集合C", vec![]);
        store.rule_sets.push(set_a);
        store.rule_sets.push(set_b);
        store.rule_sets.push(set_c);

        let usage = store.chain_rule_usage();
        let names = &usage[&chain.id];
        assert_eq!(
            names.len(),
            2,
            "set A counted once despite two reference levels"
        );
        assert!(names.contains(&"集合A".to_string()));
        assert!(names.contains(&"集合B".to_string()));
        assert!(!names.contains(&"集合C".to_string()));
    }

    #[test]
    fn chain_usage_ignores_references_that_reach_no_config() {
        use crate::domain::{ChainHop, Rule, RuleSet, RuleSetStrategy, RuleTarget, RuleType};
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "A"));
        store.nodes.push(mk_stored_node("n2", "B"));
        let chain = store
            .create_chain(
                "被引用链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "n2".into(),
                    },
                ],
            )
            .unwrap();
        let chain_rule = |name: &str| {
            let mut r = Rule::new(
                RuleType::DomainSuffix,
                format!("{name}.com"),
                RuleTarget::Chain,
                0,
            );
            r.chain_id = Some(chain.id.clone());
            r
        };

        // Whole-set pin but every rule deleted: the empty set reaches no
        // generated config, so the pin is not a live reference (the reported
        // bug — usage stayed after the rules were removed).
        let mut emptied = RuleSet::new_user("已清空", vec![]);
        emptied.strategy = RuleSetStrategy::Chain;
        emptied.chain_id = Some(chain.id.clone());
        // Strategy flipped away from Chain while the stale pin fields linger.
        let mut flipped = RuleSet::new_user("已改策略", vec![chain_rule("flipped")]);
        flipped.chain_id = Some(chain.id.clone());
        flipped.rules[0].target = RuleTarget::Proxy;
        // Disabled per-rule chain reference inside an otherwise live set.
        let mut has_disabled = RuleSet::new_user("含停用规则", vec![chain_rule("off")]);
        has_disabled.rules[0].enabled = false;
        has_disabled.rules.push(Rule::new(
            RuleType::DomainSuffix,
            "live.com".into(),
            RuleTarget::Proxy,
            10,
        ));
        // Disabled set entirely.
        let mut disabled_set = RuleSet::new_user("已停用", vec![chain_rule("ds")]);
        disabled_set.enabled = false;
        store.rule_sets.push(emptied);
        store.rule_sets.push(flipped);
        store.rule_sets.push(has_disabled);
        store.rule_sets.push(disabled_set);

        let usage = store.chain_rule_usage();
        assert!(
            !usage.contains_key(&chain.id),
            "no live reference remains, usage must be empty: {:?}",
            usage
        );
        // The delete guard shares the same semantics: the chain is deletable.
        store.delete_chain(&chain.id).expect(
            "stale/empty references must not block deletion — \
             usage display and the delete guard must agree",
        );
        assert!(store.chains.is_empty());
    }

    #[test]
    fn update_chain_revalidates_hops_against_current_nodes() {
        // A chain edited to reference a node that no longer exists must be
        // rejected the same way create_chain would reject it — update isn't
        // a looser code path than create.
        use crate::domain::ChainHop;
        let mut store = AppStore::default();
        store.nodes.push(mk_stored_node("n1", "A"));
        store.nodes.push(mk_stored_node("n2", "B"));
        let chain = store
            .create_chain(
                "链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "n2".into(),
                    },
                ],
            )
            .unwrap();
        let err = store
            .update_chain(
                &chain.id,
                "链",
                vec![
                    ChainHop::Node {
                        node_id: "n1".into(),
                    },
                    ChainHop::Node {
                        node_id: "gone".into(),
                    },
                ],
            )
            .unwrap_err();
        assert!(err.to_string().contains("不存在的节点"));
        // Original hops must survive a rejected update.
        assert_eq!(store.chains[0].hops.len(), 2);
    }

    // v12: nodes stored before the parser read a subscription's proxy-server
    // resolvers get them backfilled from the stored raw document. Without it
    // every node of a private-domain airport stayed dead (NXDOMAIN at dial
    // time, "timeout" on every latency test) until the next subscription
    // refresh.
    #[test]
    fn server_dns_backfill_folds_stored_documents_into_their_nodes_once() {
        let mut store = AppStore::default();
        let mut clash_sub = sample_url_sub("clash");
        clash_sub.id = "sub-clash".into();
        clash_sub.format = Some("clash_yaml".into());
        let mut uri_sub = sample_url_sub("uri");
        uri_sub.id = "sub-uri".into();
        uri_sub.format = Some("uri_list".into());
        store.subscriptions = vec![clash_sub, uri_sub];

        let mut private_node = stored_node("sub-clash", "n-private");
        private_node.node.server = "edge.node".into();
        let mut ip_node = stored_node("sub-clash", "n-ip");
        ip_node.node.server = "192.0.2.11".into();
        let mut plain_node = stored_node("sub-clash", "n-plain");
        plain_node.node.server = "public.example.com".into();
        let mut uri_node = stored_node("sub-uri", "n-uri");
        uri_node.node.server = "edge.node".into();
        store.nodes = vec![private_node, ip_node, plain_node, uri_node];
        store.schema_version = 11;

        let body = "dns:\n  proxy-server-nameserver: [tcp://1.2.3.4:53]\n  proxy-server-nameserver-policy:\n    edge.node: [tcp://192.0.2.10:39321]\nproxies:\n  - {name: A, type: anytls, server: edge.node, port: 1, password: p}\n";
        let read = |id: &str| (id == "sub-clash").then(|| body.to_string());
        assert!(
            store.migrate_subscription_server_dns(read),
            "the schema bump alone counts as a change"
        );

        let hint = |id: &str| {
            store
                .nodes
                .iter()
                .find(|node| node.node.id == id)
                .unwrap()
                .node
                .server_dns
                .clone()
        };
        assert_eq!(
            hint("n-private").unwrap().nameservers,
            vec!["tcp://192.0.2.10:39321".to_string()],
            "the policy entry for the node's server"
        );
        assert_eq!(
            hint("n-plain").unwrap().nameservers,
            vec!["tcp://1.2.3.4:53".to_string()],
            "no policy match → the document-wide list"
        );
        assert!(
            hint("n-ip").is_none(),
            "IP-literal servers have nothing to resolve"
        );
        assert!(
            hint("n-uri").is_none(),
            "only Clash documents declare proxy-server resolvers"
        );
        assert_eq!(store.schema_version, 12);

        // Already at v12: never re-read, never touched again.
        assert!(
            !store.migrate_subscription_server_dns(|_| panic!("must not re-read documents")),
            "a v12 store is left alone"
        );
    }

    #[test]
    fn server_dns_backfill_tolerates_missing_and_unrelated_documents() {
        let mut store = AppStore::default();
        let mut clash_sub = sample_url_sub("clash");
        clash_sub.id = "sub-clash".into();
        clash_sub.format = Some("clash_yaml".into());
        store.subscriptions = vec![clash_sub];
        let mut node = stored_node("sub-clash", "n1");
        node.node.server = "edge.node".into();
        store.nodes = vec![node];
        store.schema_version = 11;

        // No snapshot on disk (subscription predates them) → the node waits
        // for its next refresh; the schema marker still lands.
        assert!(store.migrate_subscription_server_dns(|_| None));
        assert!(store.nodes[0].node.server_dns.is_none());
        assert_eq!(store.schema_version, 12);

        // A body that declares nothing usable changes nothing either.
        let mut store = AppStore::default();
        let mut clash_sub = sample_url_sub("clash");
        clash_sub.id = "sub-clash".into();
        clash_sub.format = Some("clash_yaml".into());
        store.subscriptions.push(clash_sub);
        let mut node = stored_node("sub-clash", "n1");
        node.node.server = "edge.node".into();
        store.nodes = vec![node];
        store.schema_version = 11;
        let body = "dns:\n  proxy-server-nameserver: [system]\nproxies:\n  - {name: A, type: anytls, server: edge.node, port: 1, password: p}\n";
        assert!(store.migrate_subscription_server_dns(|_| Some(body.to_string())));
        assert!(store.nodes[0].node.server_dns.is_none());
    }

    // The edit form has no field for the subscription's server resolvers; an
    // edited node must keep resolving through them.
    #[test]
    fn editing_a_node_keeps_its_server_resolvers() {
        let mut store = AppStore::default();
        let mut sub = sample_url_sub("clash");
        sub.id = "sub-clash".into();
        store.subscriptions = vec![sub];
        let mut node = stored_node("sub-clash", "n1");
        node.node.server_dns =
            crate::domain::ServerDns::new(vec!["tcp://192.0.2.10:39321".into()], None);
        let expected = node.node.server_dns.clone();
        store.nodes = vec![node];
        let mut edited = store.nodes[0].node.clone();
        edited.name = "edited".into();
        edited.server_dns = None;

        let updated = store.update_node("n1", edited).unwrap();
        assert_eq!(updated.server_dns, expected);
    }
}
