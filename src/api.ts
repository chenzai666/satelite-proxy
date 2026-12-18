import { invoke, Channel } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import type {
  AppSettings,
  CoreDownloadResult,
  CoreInfo,
  CoreKind,
  GenerateConfigResult,
  ImportResult,
  LatencyBatchResult,
  LatencyResult,
  ConnectionView,
  ProxyNode,
  ProxyStatus,
  UwpLoopbackResult,
  MihomoProxyGroup,
  NodeLatencyChange,
  Rule,
  RuleSet,
  RuleSetStrategy,
  RuleSetDnsStrategy,
  RuleSetSummary,
  RuleTarget,
  RuleType,
  SubscriptionDetail,
  SubscriptionUrlEntry,
  SubscriptionView,
  DnsSettings,
  DnsTestResult,
  ExitIpInfo,
  HostsEntry,
  ChainDiagnosis,
  ChainHop,
  NodePool,
  PoolMode,
  ProxyChain,
} from "./types";
import { trackCoreBusy } from "./coreBusy";

export function listSubscriptions() {
  return invoke<SubscriptionView[]>("list_subscriptions");
}

export function listSubscriptionUrls() {
  return invoke<SubscriptionUrlEntry[]>("list_subscription_urls");
}

export function getSubscription(id: string) {
  return invoke<SubscriptionDetail>("get_subscription", { id });
}

export function addSubscriptionUrl(
  name: string | null,
  url: string,
  viaProxy = false,
  autoUpdate = false,
  autoUpdateIntervalMin = 1440,
  userAgent?: string | null,
) {
  return invoke<ImportResult>("add_subscription_url", {
    name,
    url,
    viaProxy,
    autoUpdate,
    autoUpdateIntervalMin,
    userAgent: userAgent ?? null,
  });
}

export function addSubscriptionFile(
  name: string | null,
  path: string,
  autoUpdate = false,
  autoUpdateIntervalMin = 1440,
) {
  return invoke<ImportResult>("add_subscription_file", {
    name,
    path,
    autoUpdate,
    autoUpdateIntervalMin,
  });
}

export function addSubscriptionText(name: string | null, content: string) {
  return invoke<ImportResult>("add_subscription_text", {
    name,
    content,
  });
}

export function appendClipboardNodes(content: string, subscriptionId: string | null) {
  return invoke<ImportResult>("append_clipboard_nodes", { content, subscriptionId });
}

export function captureQrScreen() {
  return invoke<string>("capture_qr_screen");
}

export function readQrImage(path: string) {
  return invoke<string>("read_qr_image", { path });
}

export function addSubscriptionNode(
  name: string | null,
  uri: string | null,
  node: import("./types").ManualNodeDraft | null,
) {
  return invoke<ImportResult>("add_subscription_node", {
    name,
    uri,
    node,
  });
}

export function addSubscriptionCustom(
  name: string | null,
  content: string | null,
  path: string | null = null,
) {
  return invoke<ImportResult>("add_subscription_custom", {
    name,
    content,
    path,
  });
}

export function getSubscriptionRawConfig(id: string) {
  return invoke<string | null>("get_subscription_raw_config", { id });
}

export function getSubscriptionCoreSupport(id: string) {
  return invoke<import("./types").CoreSupportReport | null>(
    "get_subscription_core_support",
    { id },
  );
}

export function readImportFile(path: string) {
  return invoke<string>("read_import_file", { path });
}

export function updateSubscription(input: {
  id: string;
  name: string | null;
  kind: "url" | "file" | "text" | "node" | "custom";
  url?: string | null;
  path?: string | null;
  content?: string | null;
  uri?: string | null;
  node?: import("./types").ManualNodeDraft | null;
  viaProxy?: boolean | null;
  autoUpdate?: boolean | null;
  autoUpdateIntervalMin?: number | null;
  userAgent?: string | null;
}) {
  return invoke<ImportResult>("update_subscription", {
    id: input.id,
    name: input.name,
    kind: input.kind,
    url: input.url ?? null,
    path: input.path ?? null,
    content: input.content ?? null,
    uri: input.uri ?? null,
    node: input.node ?? null,
    viaProxy: input.viaProxy ?? null,
    autoUpdate: input.autoUpdate ?? null,
    autoUpdateIntervalMin: input.autoUpdateIntervalMin ?? null,
    userAgent: input.userAgent ?? null,
  });
}

export function refreshSubscription(id: string, viaProxy?: boolean | null) {
  return invoke<ImportResult>("refresh_subscription", {
    id,
    viaProxy: viaProxy ?? null,
  });
}

export function removeSubscription(id: string) {
  return invoke<void>("remove_subscription", { id });
}

/** Select a config's runtime source; generated profiles retain exclusive/Mix policy. */
export function activateSubscription(id: string) {
  return invoke<SubscriptionView[]>("activate_subscription", { id });
}

/** Homepage launch source: `generated` or `singbox:<id>`. Restarts if running. */
export function setRuntimeSource(source: string) {
  return keepSettings(invoke<AppSettings>("set_runtime_source", { source }));
}

export function setMixMode(mix: boolean) {
  return keepSettings(invoke<AppSettings>("set_mix_mode", { mix }));
}

export function listSubscriptionNodes(id: string) {
  return invoke<ProxyNode[]>("list_subscription_nodes", { id });
}

export function listAllNodes() {
  return invoke<ProxyNode[]>("list_all_nodes");
}

export function reorderNodes(ids: string[]) {
  return invoke<void>("reorder_nodes", { ids });
}

export function listNodesPage(query: string, sortMode: string, offset = 0, limit = 200) {
  return invoke<import("./types").NodePage>("list_nodes_page", {
    query,
    sortMode,
    offset,
    limit,
  });
}

export function listNodeIds(query = "", sortMode: string | null = null) {
  return invoke<string[]>("list_node_ids", { query, sortMode });
}

/** Read-only nodes extracted from the selected custom sing-box config (custom mode). */
export function listCustomConfigNodes() {
  return invoke<ProxyNode[]>("list_custom_config_nodes");
}

export function renameNode(id: string, name: string) {
  return invoke<ProxyNode>("rename_node", { id, name });
}

export function getNodeDraft(id: string) {
  return invoke<import("./types").ManualNodeDraft>("get_node_draft", { id });
}

/** Portable protocol URI for one stored node; used only for local copy / QR. */
export function getNodeShareUri(id: string) {
  return invoke<string>("get_node_share_uri", { id });
}

export function updateNode(id: string, draft: import("./types").ManualNodeDraft) {
  return invoke<ProxyNode>("update_node", { id, draft });
}

export function deleteNode(id: string) {
  return invoke<void>("delete_node", { id });
}

/** Delete selected stored nodes in one confirmed backend operation. */
export function deleteNodes(ids: string[]) {
  return invoke<number>("delete_nodes", { ids });
}

/** Toggle a node's favorite flag. Returns the new state. */
export function toggleFavoriteNode(id: string) {
  return invoke<boolean>("toggle_favorite_node", { id });
}

/**
 * Cross-mount snapshots of the latest resolved settings / proxy status.
 * Tab switches remount pages (key={nav} page-enter animation), so control
 * state seeded from a default would visibly flip to the persisted value once
 * the mount IPC lands. Pages seed their initial state from these snapshots
 * instead and still refresh from the backend right after mount.
 */
let settingsSnapshot: AppSettings | null = null;
let proxySnapshot: ProxyStatus | null = null;

/** Latest resolved settings, or null before the first get/mutate resolves. */
export function peekSettings(): AppSettings | null {
  return settingsSnapshot;
}

/** Latest resolved proxy status, or null before the first status call. */
export function peekProxyStatus(): ProxyStatus | null {
  return proxySnapshot;
}

function keepSettings(p: Promise<AppSettings>): Promise<AppSettings> {
  return p.then((settings) => {
    settingsSnapshot = settings;
    return settings;
  });
}

function keepProxy(p: Promise<ProxyStatus>): Promise<ProxyStatus> {
  return p.then((status) => {
    proxySnapshot = status;
    notifyProxySnapshot(status);
    return status;
  });
}

/**
 * Push channel for core lifecycle edges (backend `core-status-changed`,
 * emitted by the watchdog on death/revival). Polling alone leaves pages
 * stale while hidden or while a capture switch suppresses their poll, so
 * mounted pages subscribe here and re-render from the refreshed snapshot
 * the moment the backend announces a change.
 */
type ProxySnapshotListener = (status: ProxyStatus) => void;
const proxySnapshotListeners = new Set<ProxySnapshotListener>();

function notifyProxySnapshot(status: ProxyStatus) {
  for (const listener of proxySnapshotListeners) listener(status);
}

/** Subscribe to proxy-status snapshot updates; returns an unsubscribe fn. */
export function onProxySnapshot(listener: ProxySnapshotListener): () => void {
  proxySnapshotListeners.add(listener);
  return () => {
    proxySnapshotListeners.delete(listener);
  };
}

/** Accepted latency writes are emitted by every backend probe path (manual
 * tests and smart-switch patrols). Attach one Tauri listener lazily and fan
 * it out to mounted views. */
type NodeLatencyListener = (change: NodeLatencyChange) => void;
const nodeLatencyListeners = new Set<NodeLatencyListener>();
let nodeLatencyListening = false;

function ensureNodeLatencyListener(): void {
  if (nodeLatencyListening) return;
  nodeLatencyListening = true;
  void listen<NodeLatencyChange[]>("node-latency-changed", (event) => {
    for (const change of event.payload ?? []) {
      for (const listener of nodeLatencyListeners) listener(change);
    }
  });
}

export function onNodeLatencyChanged(listener: NodeLatencyListener): () => void {
  ensureNodeLatencyListener();
  nodeLatencyListeners.add(listener);
  return () => {
    nodeLatencyListeners.delete(listener);
  };
}

/**
 * Re-fetch the proxy status and publish it to the snapshot + subscribers.
 * Used by the backend `core-status-changed` listener and by operation error
 * paths (a failed start must flip the UI off RUNNING right away). Errors
 * resolve to null — subscribers keep their last known state.
 */
export async function refreshProxyStatus(): Promise<ProxyStatus | null> {
  try {
    return await getProxyStatus();
  } catch {
    return null;
  }
}

/** Fire-and-forget frontend crash reporter → app log (`webview` target,
 * visible in Logs → 应用日志). Never rejects: a crashing reporter inside an
 * error path must not produce a second error. */
export function logFrontendEvent(
  message: string,
  level: "warn" | "error" = "error",
): void {
  void invoke("log_frontend_event", { level, message }).catch(() => undefined);
}

export function getSettings() {
  return keepSettings(invoke<AppSettings>("get_settings"));
}

/** Detection-only network diagnostics (e.g. system DNS bypassing TUN).
 * Never mutates system settings. */
export function diagnoseNetwork() {
  return invoke<import("./types").NetworkDiagnosticsResult>("diagnose_network");
}

/** Add installed Windows UWP/AppContainer packages to LoopbackExempt. */
export function enableUwpLoopback() {
  return invoke<UwpLoopbackResult>("enable_uwp_loopback");
}

/** Probe latency/exit-IP state through the running core when applicable. */
export function checkExitIp() {
  return invoke<ExitIpInfo>("check_exit_ip");
}

export function checkIpMetadata(ip: string) {
  return invoke<import("./types").IpMetadata>("check_ip_metadata", { ip });
}

export interface SettingsUpdatePayload {
  mixedPort?: number | null;
  /** Main mixed inbound listens on 0.0.0.0 (LAN) instead of 127.0.0.1. */
  allowLan?: boolean | null;
  apiPort?: number | null;
  /** Some(list) replaces the whole extra-inbound list. */
  extraInbounds?: import("./types").ExtraInbound[] | null;
  probeUrl?: string | null;
  tunEnabled?: boolean | null;
  tunStack?: string | null;
  tunIpv6Enabled?: boolean | null;
  blockQuic?: boolean | null;
  udpTlsCompat?: boolean | null;
  /** Bypass localhost and LAN segments with built-in direct rules. */
  bypassLan?: boolean | null;
  /** Direct-outbound IP family: prefer IPv4 | IPv4 only | system default. */
  directIpStrategy?: import("./types").DirectIpStrategy | null;
  closeToTray?: boolean | null;
  launchAtLogin?: boolean | null;
  silentStart?: boolean | null;
  autoStartProxy?: boolean | null;
  closeConnectionsOnSwitch?: boolean | null;
  locale?: string | null;
  theme?: string | null;
  accent?: string | null;
  /** Background glow: "accent" | preset id | #rrggbb */
  glowColor?: string | null;
  heroStyle?: string | null;
  glassFrost?: boolean | null;
  trayIcon?: string | null;
  unloadUiOnTray?: boolean | null;
  /** @deprecated prefer autoSelect */
  smartSwitch?: boolean | null;
  /** off | smart | kernel */
  autoSelect?: string | null;
  /** proxy | direct | block — route.final in Rule mode */
  routeFinal?: string | null;
  /** Resolve originating process per connection (find_process_mode). */
  findProcess?: boolean | null;
  /** Multi-core mode master switch (sing-box main mode). */
  multiCoreEnabled?: boolean | null;
  /** Per-protocol core routing rows (delegations only). */
  protocolCores?: import("./types").ProtocolCoreItem[] | null;
  protocolCoreDefaults?: import("./types").ProtocolCoreItem[] | null;
  /** Base loopback port for the sidecar's per-node inbounds. */
  sidecarPort?: number | null;
  tlsFragmentSingbox?: boolean | null;
  tlsFragmentXray?: boolean | null;
}

type SettingsWaiter = {
  resolve: (settings: AppSettings) => void;
  reject: (error: unknown) => void;
};

let pendingSettings: SettingsUpdatePayload = {};
let pendingSettingsWaiters: SettingsWaiter[] = [];
let settingsTimer: number | null = null;
let settingsWriteInFlight = false;

function scheduleSettingsWrite() {
  if (settingsTimer != null || settingsWriteInFlight || pendingSettingsWaiters.length === 0) return;
  settingsTimer = window.setTimeout(() => {
    settingsTimer = null;
    const payload = pendingSettings;
    const waiters = pendingSettingsWaiters;
    pendingSettings = {};
    pendingSettingsWaiters = [];
    settingsWriteInFlight = true;
    void invoke<AppSettings>("update_settings", {
      mixedPort: payload.mixedPort ?? null,
      allowLan: payload.allowLan ?? null,
      apiPort: payload.apiPort ?? null,
      extraInbounds: payload.extraInbounds ?? null,
      probeUrl: payload.probeUrl ?? null,
      tunEnabled: payload.tunEnabled ?? null,
      tunStack: payload.tunStack ?? null,
      tunIpv6Enabled: payload.tunIpv6Enabled ?? null,
      blockQuic: payload.blockQuic ?? null,
      udpTlsCompat: payload.udpTlsCompat ?? null,
      bypassLan: payload.bypassLan ?? null,
      directIpStrategy: payload.directIpStrategy ?? null,
      closeToTray: payload.closeToTray ?? null,
      launchAtLogin: payload.launchAtLogin ?? null,
      silentStart: payload.silentStart ?? null,
      autoStartProxy: payload.autoStartProxy ?? null,
      closeConnectionsOnSwitch: payload.closeConnectionsOnSwitch ?? null,
      locale: payload.locale ?? null,
      theme: payload.theme ?? null,
      accent: payload.accent ?? null,
      glowColor: payload.glowColor ?? null,
      heroStyle: payload.heroStyle ?? null,
      glassFrost: payload.glassFrost ?? null,
      trayIcon: payload.trayIcon ?? null,
      unloadUiOnTray: payload.unloadUiOnTray ?? null,
      smartSwitch: payload.smartSwitch ?? null,
      autoSelect: payload.autoSelect ?? null,
      routeFinal: payload.routeFinal ?? null,
      findProcess: payload.findProcess ?? null,
      multiCoreEnabled: payload.multiCoreEnabled ?? null,
      protocolCores: payload.protocolCores ?? null,
      protocolCoreDefaults: payload.protocolCoreDefaults ?? null,
      sidecarPort: payload.sidecarPort ?? null,
      tlsFragmentSingbox: payload.tlsFragmentSingbox ?? null,
      tlsFragmentXray: payload.tlsFragmentXray ?? null,
    })
      .then((settings) => {
        settingsSnapshot = settings;
        waiters.forEach(({ resolve }) => resolve(settings));
      })
      .catch((error) => waiters.forEach(({ reject }) => reject(error)))
      .finally(() => {
        settingsWriteInFlight = false;
        scheduleSettingsWrite();
      });
  }, 60);
}

/** Merge settings changes made in the same interaction burst into one durable write. */
export function updateSettings(payload: SettingsUpdatePayload) {
  pendingSettings = { ...pendingSettings, ...payload };
  const result = new Promise<AppSettings>((resolve, reject) => {
    pendingSettingsWaiters.push({ resolve, reject });
  });
  scheduleSettingsWrite();
  return result;
}

/** Rotate the clash_api secret (user-triggered). Restarts a running core. */
export function regenerateApiSecret() {
  return keepSettings(invoke<AppSettings>("regenerate_api_secret"));
}

export function setCurrentNode(nodeId: string) {
  return keepSettings(invoke<AppSettings>("set_current_node", { nodeId }));
}

export interface SmartSwitchNowResult {
  switched: boolean;
  from_id?: string | null;
  to_id?: string | null;
  to_name?: string | null;
  latency_ms?: number | null;
  probed: number;
  message: string;
}

/** Probe candidates and switch to best node (used when enabling smart switch). */
export function smartSwitchNow() {
  return invoke<SmartSwitchNowResult>("smart_switch_now");
}

export type AppLogLevel = "trace" | "debug" | "info" | "warn" | "error";

export interface AppLogEntry {
  id: number;
  ts_ms: number;
  level: AppLogLevel;
  target: string;
  message: string;
}

export interface AppLogBatch {
  entries: AppLogEntry[];
  cursor: number;
  session: number;
}

export function listAppLogs(opts?: {
  minLevel?: AppLogLevel | null;
  limit?: number | null;
  query?: string | null;
  afterId?: number | null;
}) {
  return invoke<AppLogBatch>("list_app_logs", {
    minLevel: opts?.minLevel ?? "info",
    limit: opts?.limit ?? 500,
    query: opts?.query ?? null,
    afterId: opts?.afterId ?? null,
  });
}

export function clearAppLogs() {
  return invoke<void>("clear_app_logs");
}

/** Truncate the current-hour log file of the given core (multi-core aware). */
export function clearCoreLog(kind: string) {
  return invoke<void>("clear_core_log", { kind });
}

export interface CoreLogTail {
  /** Absolute path of the core's hourly log file, when a session exists. */
  path: string | null;
  lines: string[];
}

/** Tail of a core's log (Xray-mode traffic page stand-in; logs page core
 *  view). `kind` picks which core's file under multi-core mode — omit for
 *  the main core's log (legacy behavior). */
export function getCoreLogTail(limit?: number | null, kind?: string | null) {
  return invoke<CoreLogTail>("get_core_log_tail", {
    limit: limit ?? null,
    kind: kind ?? null,
  });
}

export function generateSingboxConfig() {
  return invoke<GenerateConfigResult>("generate_singbox_config");
}

export function previewSingboxConfig() {
  return invoke<GenerateConfigResult>("preview_singbox_config");
}

export function getActiveConfigPath() {
  return invoke<string | null>("get_active_config_path");
}

/** Local only — no network. Use for first paint. `kind` defaults to singbox. */
export function getCoreInfo(kind?: CoreKind | null) {
  return invoke<CoreInfo>("get_core_info", { kind: kind ?? null });
}

/** Machine's LAN IPv4 (default-route interface). Null when offline. */
export function getLanIp() {
  return invoke<string | null>("get_lan_ip");
}

export function checkCoreUpdate(kind: CoreKind | null, localVersion?: string | null) {
  return invoke<{
    kind: string;
    latest_version: string;
    latest_prerelease_version?: string | null;
    update_available: boolean;
    prerelease_update_available?: boolean;
    asset_name: string;
    size: number;
  }>("check_core_update", { kind, localVersion: localVersion ?? null });
}

/** Latest app release tag from GitHub; routes via the running proxy.
 * `force` bypasses the 6h local cache (manual check button); auto checks
 * on tab open reuse a fresh cached result to spare the API quota. */
export function checkAppUpdate(force = false) {
  return invoke<{
    current_version: string;
    latest_version: string;
    update_available: boolean;
    cached: boolean;
    checked_at: number | null;
  }>("check_app_update", { force });
}

/** Prepare the selected stable application update; the backend handles restart. */
export function installAppUpdate(version: string) {
  return invoke<void>("install_app_update", { version });
}

/** Absolute path of the app's own executable (install location). */
export function getAppInstallPath() {
  return invoke<string>("get_app_install_path");
}

export function downloadCore(kind?: CoreKind | null, tag?: string | null) {
  return invoke<CoreDownloadResult>("download_core", {
    kind: kind ?? null,
    tag: tag ?? null,
  });
}

/** Restore a core to the bundled factory copy. A running core of that kind
 * is restarted by the backend after the downloaded copy is retired. */
export function resetCoreToBundled(kind?: CoreKind | null) {
  return invoke<void>("reset_core_to_bundled", { kind: kind ?? null });
}

export function fetchCoreLatest(kind?: CoreKind | null) {
  return invoke<{
    version: string;
    asset_name: string;
    download_url: string;
    size: number;
    platform: string;
  }>("fetch_core_latest", { kind: kind ?? null });
}

/** Switch the active core (singbox | xray | mihomo). Restarts a running core. */
export function setCoreType(kind: CoreKind) {
  return invoke<AppSettings>("set_core_type", { kind });
}

export interface GeodataFileInfo {
  present: boolean;
  bytes: number;
  modified_at: number | null;
}

export interface GeodataInfo {
  geosite: GeodataFileInfo;
  geoip: GeodataFileInfo;
}

/** Kernel geodata state; `force` re-downloads first. `kind` selects the
 * pair: "xray" (Loyalsoldier .dat) or "mihomo" (MetaCubeX mmdb + mrs). */
export function refreshGeodata(force = false, kind: CoreKind | null = null) {
  return invoke<GeodataInfo>("refresh_geodata", { force, kind });
}

/** Wrap a per-result callback in a Tauri IPC channel so streaming commands
 * can push each node's probe result the moment it completes. The Rust side
 * declares the channel as a required arg, so callers without a callback get
 * a silent one. */
function latencyResultChannel(onResult?: (r: LatencyResult) => void) {
  const channel = new Channel<LatencyResult>();
  channel.onmessage = onResult ?? (() => {});
  return channel;
}

export function testNodesLatency(
  ids?: string[] | null,
  timeoutMs?: number | null,
  onResult?: (r: LatencyResult) => void,
) {
  // Tauri 2 accepts camelCase; include snake_case for compatibility.
  const args: Record<string, unknown> = {
    ids: ids ?? null,
    timeoutMs: timeoutMs ?? null,
    timeout_ms: timeoutMs ?? null,
    onResult: latencyResultChannel(onResult),
  };
  return invoke<LatencyBatchResult>("test_nodes_latency", args);
}

/** Fast "Ping 测试": direct TCP connect (30 concurrent), never through the
 * kernel even while the core is running — raw reachability, not real proxy
 * latency. Same result shape as testNodesLatency. */
export function pingNodesLatency(
  ids?: string[] | null,
  timeoutMs?: number | null,
  onResult?: (r: LatencyResult) => void,
) {
  const args: Record<string, unknown> = {
    ids: ids ?? null,
    timeoutMs: timeoutMs ?? null,
    timeout_ms: timeoutMs ?? null,
    onResult: latencyResultChannel(onResult),
  };
  return invoke<LatencyBatchResult>("ping_nodes_latency", args);
}

/** Same TCP probe, for nodes extracted from the selected custom sing-box config (results not persisted). */
export function testCustomNodesLatency(
  timeoutMs?: number | null,
  onResult?: (r: LatencyResult) => void,
) {
  const args: Record<string, unknown> = {
    timeoutMs: timeoutMs ?? null,
    timeout_ms: timeoutMs ?? null,
    onResult: latencyResultChannel(onResult),
  };
  return invoke<LatencyBatchResult>("test_custom_nodes_latency", args);
}

export function getProxyStatus() {
  return keepProxy(invoke<ProxyStatus>("get_proxy_status"));
}



export function startProxy(enableSystemProxy = false) {
  return keepProxy(
    trackCoreBusy(
      invoke<ProxyStatus>("start_proxy", {
        enableSystemProxy,
      }),
      // A real start already takes long enough to paint the busy state. Do not
      // add the generic 550 ms minimum after the backend has become ready.
      0,
    ),
  );
}

export function stopProxy() {
  return keepProxy(trackCoreBusy(invoke<ProxyStatus>("stop_proxy")));
}

export function restartProxy() {
  // Slightly longer min hold so ⋯ / Overview restart never flash-clears.
  return keepProxy(trackCoreBusy(invoke<ProxyStatus>("restart_proxy"), 700));
}

export function setSystemProxy(enabled: boolean) {
  return keepProxy(invoke<ProxyStatus>("set_system_proxy", { enabled }));
}

/** Toggle TUN; restarts core when running so config applies. */
export function setTunEnabled(enabled: boolean) {
  return keepProxy(
    trackCoreBusy(invoke<ProxyStatus>("set_tun_enabled", { enabled })),
  );
}

/** Traffic capture mode: off | system | tun (mutually exclusive). */
export function setCaptureMode(mode: "off" | "system" | "tun") {
  return keepProxy(
    trackCoreBusy(invoke<ProxyStatus>("set_capture_mode", { mode })),
  );
}

/** rule | global | direct — restarts core when running. */
export function setOutboundMode(mode: "rule" | "global" | "direct") {
  return keepProxy(
    trackCoreBusy(invoke<ProxyStatus>("set_outbound_mode", { mode })),
  );
}

export function getDnsSettings() {
  return invoke<DnsSettings>("get_dns_settings");
}

export function updateDnsSettings(settings: DnsSettings, apply = true) {
  return invoke<DnsSettings>("update_dns_settings", { settings, apply });
}

/** Reset DNS servers or rules to factory defaults (`"servers"` | `"rules"`). */
export function resetDnsDefaults(section: "servers" | "rules", apply = true) {
  return invoke<DnsSettings>("reset_dns_defaults", { section, apply });
}

export function testDnsLookup(domain: string) {
  return invoke<DnsTestResult>("test_dns_lookup", { domain });
}

/** Read-only: show the generated DNS decision path and, when available, the
 * live answer returned by the currently running core. */
export function diagnoseDns(domains: string[]) {
  return invoke<import("./types").DnsDiagReport>("diagnose_dns", { domains });
}

/** Read the OS hosts file as a read-only entry list (for the Hosts UI). */
export function readSystemHosts() {
  return invoke<HostsEntry[]>("read_system_hosts");
}

export function listRuleSets() {
  return invoke<RuleSetSummary[]>("list_rule_sets");
}

export function getRuleSet(id: string) {
  return invoke<RuleSet>("get_rule_set", { id });
}

export function setActiveRuleSet(id: string) {
  return invoke<void>("set_active_rule_set", { id });
}

export function setRuleSetEnabled(id: string, enabled: boolean) {
  return invoke<void>("set_rule_set_enabled", { id, enabled });
}

export function setRuleSetStrategy(id: string, strategy: RuleSetStrategy) {
  return invoke<RuleSet>("set_rule_set_strategy", { id, strategy });
}

export function setRuleSetDnsStrategy(id: string, strategy: RuleSetDnsStrategy) {
  return invoke<RuleSet>("set_rule_set_dns_strategy", { id, strategy });
}

export function createRuleSet(
  name: string,
  remoteUrl?: string | null,
  target?: RuleTarget | null,
  updateInterval?: "disabled" | "1h" | "12h" | "24h" | null,
  nodeId?: string | null,
  nodeIds?: string[] | null,
  smartInclude?: string[] | null,
  smartExclude?: string[] | null,
  chainId?: string | null,
  dnsStrategy?: RuleSetDnsStrategy | null,
  subscriptionId?: string | null,
) {
  return invoke<RuleSet>("create_rule_set", {
    name,
    remoteUrl: remoteUrl ?? null,
    target: target ?? null,
    updateInterval: updateInterval ?? null,
    nodeId: nodeId ?? null,
    nodeIds: nodeIds ?? null,
    smartInclude: smartInclude ?? null,
    smartExclude: smartExclude ?? null,
    chainId: chainId ?? null,
    dnsStrategy: dnsStrategy ?? null,
    subscriptionId: subscriptionId ?? null,
  });
}

export function refreshRemoteRuleSet(id: string) {
  return invoke<RuleSet>("refresh_remote_rule_set", { id });
}

export function updateRuleSet(
  id: string,
  name: string,
  remoteUrl?: string | null,
  updateInterval?: "disabled" | "1h" | "12h" | "24h" | null,
  dnsStrategy?: RuleSetDnsStrategy | null,
) {
  return invoke<RuleSet>("update_rule_set", {
    id,
    name,
    remoteUrl: remoteUrl ?? null,
    updateInterval: updateInterval ?? null,
    dnsStrategy: dnsStrategy ?? null,
  });
}

/** Apply one target to every rule of a local set (batch set-routes).
 * `nodeIds` carries the full multi-pick selection (2+ = explicit pool). */
export function batchSetRuleTargets(
  id: string,
  target: RuleTarget,
  nodeId?: string | null,
  nodeIds?: string[] | null,
  smartInclude?: string[] | null,
  smartExclude?: string[] | null,
  chainId?: string | null,
  subscriptionId?: string | null,
) {
  return invoke<RuleSet>("batch_set_rule_targets", {
    id,
    target,
    nodeId: nodeId ?? null,
    nodeIds: nodeIds ?? null,
    smartInclude: smartInclude ?? null,
    smartExclude: smartExclude ?? null,
    chainId: chainId ?? null,
    subscriptionId: subscriptionId ?? null,
  });
}

export function listRemoteRuleItems(
  id: string,
  offset: number,
  limit: number,
  query?: string,
) {
  return invoke<import("./types").RemoteRulePage>("list_remote_rule_items", {
    id,
    offset,
    limit,
    query: query?.trim() || null,
  });
}

/** First id = highest match priority. Restarts core when running. */
export function reorderRuleSets(ids: string[]) {
  return invoke<RuleSetSummary[]>("reorder_rule_sets", { ids });
}

export function deleteRuleSet(id: string) {
  return invoke<void>("delete_rule_set", { id });
}

/** Reset one bundled remote rule set to factory settings. */
export function resetRuleSet(id: string) {
  return invoke<RuleSet>("reset_rule_set", { id });
}

/** Reset the three bundled remote rule sets (geosite-cn / geoip-cn / geolocation-!cn). */
export function resetBuiltinRuleSet() {
  return invoke<RuleSet>("reset_builtin_rule_set");
}

export function listRules(setId?: string | null) {
  return invoke<Rule[]>("list_rules", { setId: setId ?? null });
}

export function saveRule(input: {
  setId?: string | null;
  id?: string | null;
  ruleType: RuleType;
  payload: string;
  target: RuleTarget;
  ord?: number | null;
  enabled?: boolean | null;
  nodeId?: string | null;
  smartInclude?: string[] | null;
  smartExclude?: string[] | null;
  chainId?: string | null;
  subscriptionId?: string | null;
}) {
  return invoke<Rule>("save_rule", {
    input: {
      set_id: input.setId ?? null,
      id: input.id ?? null,
      rule_type: input.ruleType,
      payload: input.payload,
      target: input.target,
      ord: input.ord ?? null,
      enabled: input.enabled ?? null,
      node_id: input.nodeId ?? null,
      smart_include: input.smartInclude ?? null,
      smart_exclude: input.smartExclude ?? null,
      chain_id: input.chainId ?? null,
      subscription_id: input.subscriptionId ?? null,
    },
  });
}

export function removeRule(id: string, setId?: string | null) {
  return invoke<void>("remove_rule", { id, setId: setId ?? null });
}

export function setRuleEnabled(id: string, enabled: boolean, setId?: string | null) {
  return invoke<Rule>("set_rule_enabled", {
    id,
    enabled,
    setId: setId ?? null,
  });
}

// ---- 代理链：节点池与多跳链路 -------------------------------------------

export function listPools() {
  return invoke<NodePool[]>("list_pools");
}

export function createPool(name: string, mode: PoolMode) {
  return invoke<NodePool>("create_pool", { name, mode });
}

export function updatePool(id: string, name: string, mode: PoolMode) {
  return invoke<NodePool>("update_pool", { id, name, mode });
}

export function deletePool(id: string) {
  return invoke<void>("delete_pool", { id });
}

export function listChains() {
  return invoke<ProxyChain[]>("list_chains");
}

export function listChainUsage() {
  return invoke<Record<string, string[]>>("list_chain_usage");
}

export function createChain(name: string, hops: ChainHop[]) {
  return invoke<ProxyChain>("create_chain", { name, hops });
}

export function updateChain(id: string, name: string, hops: ChainHop[]) {
  return invoke<ProxyChain>("update_chain", { id, name, hops });
}

export function deleteChain(id: string) {
  return invoke<void>("delete_chain", { id });
}

export function diagnoseChain(chainId: string) {
  return invoke<ChainDiagnosis>("diagnose_chain", { chainId });
}

export function listConnections() {
  return invoke<ConnectionView[]>("list_connections");
}

export function listConnectionChanges(
  sinceRevision?: number | null,
  lastOrderRevision?: number | null,
) {
  return invoke<import("./types").LiveConnectionBatch>("list_connection_changes", {
    sinceRevision: sinceRevision ?? null,
    lastOrderRevision: lastOrderRevision ?? null,
  });
}

export function closeAllConnections() {
  return invoke<void>("close_all_connections");
}

export function listMihomoProxyGroups() {
  return invoke<MihomoProxyGroup[]>("list_mihomo_proxy_groups");
}

export function getMihomoTemplate() {
  return invoke<import("./types").MihomoTemplateView>("get_mihomo_template");
}
export function saveMihomoTemplate(template: import("./types").MihomoTemplate, useForActive: boolean) {
  return invoke<import("./types").MihomoTemplateView>("save_mihomo_template", { template, useForActive });
}
export function fetchMihomoTemplate(url: string) {
  return invoke<string>("fetch_mihomo_template", { url });
}
export function reorderMihomoGroups(ids: string[]) {
  return invoke<string[]>("reorder_mihomo_groups", { ids });
}

export function selectMihomoProxyGroup(group: string, member: string) {
  return invoke<MihomoProxyGroup[]>("select_mihomo_proxy_group", {
    group,
    member,
  });
}

export interface RequestBatch {
  entries: ConnectionView[];
  cursor: number;
}

export function listRequests(
  query?: string | null,
  limit?: number | null,
  afterSeq?: number | null,
) {
  return invoke<RequestBatch>("list_requests", {
    query: query ?? null,
    limit: limit ?? null,
    afterSeq: afterSeq ?? null,
  });
}

/** Suspicious closed requests: short-lived & near-zero bytes (failure/timeout). */
export function listRequestFailures(
  query?: string | null,
  limit?: number | null,
  afterSeq?: number | null,
) {
  return invoke<RequestBatch>("list_request_failures", {
    query: query ?? null,
    limit: limit ?? null,
    afterSeq: afterSeq ?? null,
  });
}

export function clearRequestHistory() {
  return invoke<void>("clear_request_history");
}
