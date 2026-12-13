import type { MessageKey } from "./i18n";
import type { ProxyNode } from "./types";

/**
 * Inline subscription label `名字(id:末4位)` — the one inline id format,
 * shared by the node hover card, the detail modal's 订阅 row, subscription
 * group headers and the simple-mode stopped-list tooltip. Matches the old
 * backend `display_name()` suffix (`末4位` chars, lowercased).
 */
export function subLabel(
  name: string | undefined,
  id: string | undefined,
): string | undefined {
  if (!name && !id) return undefined;
  if (!name) return id;
  const tail = (id ?? "").slice(-4).toLowerCase();
  return tail ? `${name}(id:${tail})` : name;
}

/**
 * Hover tooltip for a node row — one fact per line: name, endpoint,
 * transport & TLS markers (own line, only when present), UDP support.
 * Shared by the 节点 tab rows/cards and the rule-set modal's node picker.
 */
export function nodeHoverTitle(
  n: ProxyNode,
  t: (key: MessageKey) => string,
): string {
  const markers: string[] = [];
  if (n.transport && n.transport.type !== "tcp") {
    markers.push(n.transport.type);
  }
  if (n.tls?.enabled) {
    markers.push("TLS");
    if (n.tls.reality_public_key) markers.push("REALITY");
    if (n.tls.server_name) markers.push(`SNI ${n.tls.server_name}`);
    if (n.tls.insecure) markers.push(t("rules.nodeTipInsecure"));
  }
  const endpoint = `${n.protocol} · ${n.server}:${n.port}`;
  return [
    n.name,
    endpoint,
    ...(markers.length ? [markers.join(" · ")] : []),
    n.udp === false ? t("rules.nodeTipUdpNo") : t("rules.nodeTipUdp"),
  ].join("\n");
}

/** Spread onto an element to give it the node hover card with the fast
 *  trigger tier: `{...nodeTip(n, t)}` — title plus the kind marker the
 *  global tooltip installer reads for its delay. */
export function nodeTip(
  n: ProxyNode,
  t: (key: MessageKey) => string,
): { title: string; "data-tip-kind": string } {
  return { title: nodeHoverTitle(n, t), "data-tip-kind": "node" };
}
