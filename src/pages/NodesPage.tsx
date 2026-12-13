import { confirmAction } from "../confirmAction";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
  appendClipboardNodes,
  deleteNodes,
  generateSingboxConfig,
  getNodeShareUri,
  getProxyStatus,
  getSettings,
  peekProxyStatus,
  peekSettings,
  listAllNodes,
  listCustomConfigNodes,
  listNodeIds,
  onNodeLatencyChanged,
  onProxySnapshot,
  reorderNodes,
  pingNodesLatency,
  setCurrentNode,
  testCustomNodesLatency,
  testNodesLatency,
  toggleFavoriteNode,
} from "../api";
import { EditLocalNodesModal } from "../components/EditLocalNodesModal";
import { GlassButton } from "../components/GlassButton";
import { NodeContextMenu, type NodeContextMenuState } from "../components/NodeContextMenu";
import { NodeShareModal } from "../components/NodeShareModal";
import { GlassSwitch } from "../components/GlassSwitch";
import { ErrorModal } from "../components/ErrorModal";
import { NodeDetailModal } from "../components/NodeDetailModal";
import { useI18n } from "../i18n";
import { nodeTip } from "../nodeTooltip";
import { groupNodes, type GroupBy } from "../nodeGroups";
import { GlassSeg } from "../components/GlassSeg";
import { waitForCoreRestart } from "../coreBusy";
import { useVirtualRange } from "../hooks/useVirtualRange";
import { useNodeDragSort } from "../hooks/useNodeDragSort";
import { useMihomoNodeSelection } from "../hooks/useMihomoNodeSelection";
import { useVisibleInterval } from "../hooks/useVisibleInterval";
import { MihomoGroupsPage } from "./MihomoGroupsPage";
import { filterCustomNodes, applyCustomLatency, sortNodes, type CustomLatencyMap } from "../customNodes";
import { copyNodeShareText } from "../nodeShare";
import { clipboardNodePayload } from "../nodeClipboard";
import { shouldDeleteSelectedNodes } from "../nodeShortcuts";
import { createLatencyResultBuffer } from "../latencyStream";
import { applyLatencyResult, applyNodeLatencyChange } from "../nodeLatencyState";
import { NodeLatencyDisplay } from "../components/NodeLatencyDisplay";
import type { AutoSelectMode, ProxyNode, SortMode, ViewMode } from "../types";

const VIRTUALIZE_AFTER = 200;
const LIST_ROW_HEIGHT = 64;
const GRID_ROW_HEIGHT = 94;
/** Render items kept on each side of a row the locate button scrolls to
 *  while it sits outside the virtualizer's measured window (see withLocated):
 *  enough to cover the viewport plus overscan in both views. */
const LOCATE_CONTEXT_ITEMS = 24;
/** How long the locate outline shows on the row it scrolled to. */
const LOCATE_FLASH_MS = 1600;
/** Backstop for a pending locate (see the locate effects): the virtualizer
 *  normally re-measures a frame or two after the scroll; past this the
 *  override is dropped regardless. */
const LOCATE_SETTLE_MS = 1000;

/** Slim group header band height (px). */
const NODE_GROUP_H = 30;
// Keep the identity column as the primary flexible column. The previous
// ratio gave the host column almost the same space as the node name, so long
// subscription names were truncated even when the window still had room.
// The minimums also make the list horizontally scrollable instead of
// squeezing every cell into unreadable slivers on a narrow window.
const NODE_LIST_COLS = "38px minmax(260px,3fr) minmax(160px,1.4fr) 104px minmax(140px,1fr) 82px 100px";
const GRID_GAP = 10;

function isEditingTarget(target: EventTarget | null): boolean {
  return target instanceof Element && !!target.closest(
    "input, textarea, select, [contenteditable]:not([contenteditable='false']), [role='textbox']",
  );
}

/** Flat render items for the grouped list (headers share the row height so
 *  the fixed-size virtualizer math stays exact). */
type GroupHeaderItem = {
      type: "group";
      key: string;
      label: string;
      flag?: string;
      count: number;
      nodes: ProxyNode[];
      h: number;
    };
type ListItem = GroupHeaderItem | { type: "node"; n: ProxyNode; h: number };
/** Grid items are row-granular: one item is one visual row of cards. */
type GridItem = GroupHeaderItem | { type: "row"; nodes: ProxyNode[]; h: number };

function gridColumns(width: number) {
  return Math.max(1, Math.min(4, Math.floor((width + GRID_GAP) / (240 + GRID_GAP))));
}

/** Slice of the render items that is mounted — see visibleWindow. */
interface ItemWindow {
  first: number;
  last: number;
  top: number;
  bottom: number;
  bottomPad: number;
}

/** One virtualizer's output for the current commit (useVirtualRange). */
type VirtualRange = ReturnType<typeof useVirtualRange>;

/** Index of the item holding a node: list items are one node each, grid
 *  items one row of cards. -1 when the node isn't in the rendered set. */
function locateIndex(items: ListItem[] | GridItem[], id: string): number {
  return items.findIndex((item) =>
    item.type === "node"
      ? item.n.id === id
      : item.type === "row" && item.nodes.some((n) => n.id === id),
  );
}

/** Locate override: while a locate is pending and its row sits outside the
 *  measured window, swap in a small window centred on it. scrollIntoView
 *  needs the row mounted, and a local window beats rendering everything
 *  between the viewport and a distant row. A no-op once the measured
 *  window has caught up with the scroll. */
function withLocated(
  items: ListItem[] | GridItem[],
  offsets: number[],
  win: ItemWindow,
  locateId: string | null,
): ItemWindow {
  const idx = locateId ? locateIndex(items, locateId) : -1;
  if (idx < 0 || (idx >= win.first && idx < win.last)) return win;
  const first = Math.max(0, idx - LOCATE_CONTEXT_ITEMS);
  const last = Math.min(items.length, idx + LOCATE_CONTEXT_ITEMS + 1);
  const total = offsets[items.length] ?? 0;
  const bottom = offsets[last] ?? total;
  return {
    first,
    last,
    top: offsets[first],
    bottom,
    bottomPad: Math.max(0, total - bottom),
  };
}

/** Outline pulse on the row/card the locate button scrolled to. Played on
 *  the element itself (Web Animations, not a class) so a repeated locate
 *  always replays it — a class React drops and re-adds may never be seen
 *  off by the browser. Reduced motion gets the same outline held still. */
function flashRow(el: HTMLElement) {
  const accent =
    getComputedStyle(el).getPropertyValue("--primary").trim() || "currentColor";
  const ring = `inset 0 0 0 2px ${accent}`;
  const keyframes = window.matchMedia?.(
    "(prefers-reduced-motion: reduce)",
  ).matches
    ? [{ boxShadow: ring }, { boxShadow: ring }]
    : [
        { boxShadow: "inset 0 0 0 2px transparent", offset: 0 },
        { boxShadow: ring, offset: 0.1 },
        { boxShadow: "inset 0 0 0 2px transparent", offset: 0.22 },
        { boxShadow: ring, offset: 0.34 },
        { boxShadow: "inset 0 0 0 2px transparent", offset: 1 },
      ];
  el.animate(keyframes, { duration: LOCATE_FLASH_MS, easing: "ease-out" });
}

export function NodesPage() {
  const { t } = useI18n();
  const [core, setCore] = useState<string | null>(() => peekSettings()?.core_type ?? null);
  const [tab, setTab] = useState("groups");
  const selectingNode = useRef(false);
  useEffect(() => {
    let disposed = false;
    let observed = false;
    const unsubscribe = onProxySnapshot(s => { observed = true; if (!disposed && !selectingNode.current && s.core_type) setCore(s.core_type); });
    void getProxyStatus().catch(() => getSettings()).then(s => { if (!disposed && !observed && !selectingNode.current) setCore(s.core_type ?? "singbox"); }).catch(() => { if (!disposed && !observed) setCore("singbox"); });
    return () => { disposed = true; unsubscribe(); };
  }, []);
  if (core === null) return <div className="page empty muted">{t("common.loading")}</div>;
  if (core !== "mihomo") return <NodeManagementPage onCoreRefresh={setCore} onSelectionBusy={(busy) => { selectingNode.current = busy; }} />;
  return <div className="page mihomo-nodes-page">
    <GlassSeg value={tab} options={[
      { value: "groups", label: t("mihomoGroups.title") },
      { value: "manage", label: t("mihomoGroups.manageNodes") },
    ]} onChange={setTab} />
    {tab === "groups" ? <MihomoGroupsPage embedded /> : <NodeManagementPage policyManaged onCoreRefresh={setCore} onSelectionBusy={(busy) => { selectingNode.current = busy; }} />}
  </div>;
}

function NodeManagementPage({ policyManaged = false, onCoreRefresh, onSelectionBusy }: { policyManaged?: boolean; onCoreRefresh: (core: string) => void; onSelectionBusy: (busy: boolean) => void }) {
  const { t, locale } = useI18n();
  const [nodes, setNodes] = useState<ProxyNode[]>([]);
  const [currentId, setCurrentId] = useState<string | null>(null);
  const policySelections = useMihomoNodeSelection(policyManaged, nodes);
  const [query, setQuery] = useState("");
  const [loading, setLoading] = useState(true);
  const [total, setTotal] = useState(0);
  const [error, setError] = useState<string | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [autoSelect, setAutoSelect] = useState<AutoSelectMode>("off");
  // Manual click in kernel-auto mode: urltest → selector rebuild restarts the core.
  const [switching, setSwitching] = useState(false);
  const [viewMode, setViewMode] = useState<ViewMode>(() => {
    return (localStorage.getItem("nodes.viewMode") as ViewMode) || "list";
  });
  const [sortMode, setSortMode] = useState<SortMode>(() => {
    return (localStorage.getItem("nodes.sortMode") as SortMode) || "default";
  });
  // "Show favorites only" — persisted like clickTest/viewMode.
  const [showFavoritesOnly, setShowFavoritesOnly] = useState<boolean>(
    () => localStorage.getItem("nodes.favoritesOnly") === "1",
  );
  const [detailNode, setDetailNode] = useState<ProxyNode | null>(null);

  const [customRuntime, setCustomRuntime] = useState(false);
  // Xray has no Clash-compatible delay API. Keep real latency distinct from
  // direct TCP reachability instead of silently degrading one into the other.
  const [xrayCore, setXrayCore] = useState(false);
  // Session-only latency results for custom-mode nodes (not persisted backend-side).
  const [customLatency, setCustomLatency] = useState<CustomLatencyMap>(new Map());
  const [testing, setTesting] = useState(false);
  const [testingIds, setTestingIds] = useState<Set<string>>(new Set());
  const [testingGroupKey, setTestingGroupKey] = useState<string | null>(null);
  // Which probe the current/last run used — "real" rides the kernel's proxy
  // path, "ping" is direct TCP; drives button labels.
  const [testKind, setTestKind] = useState<"real" | "ping">("real");
  // Protocols delegated to a sidecar core (from settings, protocol → core) —
  // surfaced as a small badge so the egress path is visible per node.
  const [delegatedCores, setDelegatedCores] = useState<Map<string, string>>(
    new Map(),
  );
  // The measured container drives both CSS tracks and virtual row chunks.
  const [gridCols, setGridCols] = useState(1);
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set());
  const [batchBusy, setBatchBusy] = useState(false);
  const [contextMenu, setContextMenu] = useState<NodeContextMenuState | null>(null);
  const [shareNode, setShareNode] = useState<ProxyNode | null>(null);
  const [editNode, setEditNode] = useState<ProxyNode | null>(null);
  const [shareNotice, setShareNotice] = useState<string | null>(null);
  const [copyBusy, setCopyBusy] = useState(false);
  const clipboardBusyRef = useRef(false);
  const deletePendingRef = useRef(false);
  const noticeTimerRef = useRef<number | null>(null);

  useEffect(() => () => {
    if (noticeTimerRef.current != null) window.clearTimeout(noticeTimerRef.current);
  }, []);

  function showNotice(message: string | null, durationMs = 0) {
    if (noticeTimerRef.current != null) window.clearTimeout(noticeTimerRef.current);
    noticeTimerRef.current = null;
    setShareNotice(message);
    if (message && durationMs > 0) {
      noticeTimerRef.current = window.setTimeout(() => setShareNotice(null), durationMs);
    }
  }

  // "Locate current node" (toolbar): the node to scroll to, from the click
  // until the virtualizer has re-measured at the new scroll position (see
  // the locate effects below). The tick makes every click its own request,
  // even for the same node while an earlier one is still pending.
  const [locateId, setLocateId] = useState<string | null>(null);
  const [locateTick, setLocateTick] = useState(0);
  const flashedTickRef = useRef(-1);
  // Tick of the latest click (the settle timer must not end a newer locate),
  // what the last locate scroll did (see step 2), and that timer.
  const locateTickRef = useRef(0);
  const locateScrollRef = useRef<{ moved: boolean; px: VirtualRange | null }>({
    moved: false,
    px: null,
  });
  const locateTimerRef = useRef(0);
  const pageRef = useRef<HTMLDivElement | null>(null);
  useEffect(() => () => window.clearTimeout(locateTimerRef.current), []);
  // Batch-test streaming: the rAF buffer between channel messages and state
  // (see latencyStream.ts); stopped on unmount so no flush lands post-dismount.
  const latencyBufferRef = useRef<ReturnType<
    typeof createLatencyResultBuffer
  > | null>(null);
  useEffect(
    () => () => latencyBufferRef.current?.stop(),
    [],
  );

  // Core switches from the toolbar ⋯ menu don't remount this page — track
  // the live core type so the real-latency button's disabled state follows.
  // The same snapshots carry the node in use: smart switch and kernel
  // auto-select move it without this page reloading, so the row marker
  // follows the status rather than the mount-time settings read. A status
  // requested just before a click lands can still name the previous node —
  // while a pick is in flight the marker stays with the optimistic value.
  useEffect(
    () =>
      onProxySnapshot((status) => {
        setXrayCore((status.core_type ?? "singbox") === "xray");
        if (!busyId && !switching) setCurrentId(status.current_node_id ?? null);
      }),
    [busyId, switching],
  );
  // Nothing else polls the status while this page is up (the dashboard is
  // unmounted), so ask for fresh snapshots ourselves while visible.
  useVisibleInterval(
    () => getProxyStatus().catch(() => undefined),
    3000,
  );

  // Manual batch tests and background smart-switch probes update the visible
  // list without requiring a page reload. A newer streaming result always
  // wins over an older event.
  useEffect(() => {
    if (customRuntime) return;
    return onNodeLatencyChanged((change) => {
      setNodes((prev) => {
        const index = prev.findIndex((node) => node.id === change.id);
        if (index < 0) return prev;
        const node = prev[index];
        const updated = applyNodeLatencyChange(node, change);
        if (updated === node) return prev;
        const next = [...prev];
        next[index] = updated;
        return sortMode === "latency" ? sortNodes(next, sortMode) : next;
      });
    });
  }, [customRuntime, sortMode]);

  // Grouping: default (flat) / subscription / protocol / country, persisted
  // like viewMode. v2 key: the first iteration persisted "sub" as its
  // default — the feature is unreleased, so bump the key to let every
  // profile start on the new "default = flat" preference.
  const [groupBy, setGroupBy] = useState<GroupBy>(
    () =>
      (localStorage.getItem("nodes.groupBy.v2") as GroupBy | null) || "default",
  );
  useEffect(() => {
    localStorage.setItem("nodes.groupBy.v2", groupBy);
  }, [groupBy]);

  const loadGeneration = useRef(0);
  const reload = useCallback(async () => {
    const generation = ++loadGeneration.current;
    setError(null);
    try {
      const settings = await getSettings();
      const custom = (settings.runtime_source ?? "generated").startsWith("singbox:");
      setCustomRuntime(custom);
      setXrayCore((peekProxyStatus()?.core_type ?? settings.core_type ?? "singbox") === "xray");
      setCurrentId(settings.current_node_id ?? null);
      setAutoSelect((settings.auto_select as AutoSelectMode) ?? "off");
      setDelegatedCores(
        settings.multi_core_enabled
          ? new Map(
              (settings.protocol_cores ?? []).map((e) => [
                e.protocol,
                e.core,
              ]),
            )
          : new Map(),
      );
      // Always load the full node set — grouping needs to see everything to
      // classify correctly, and pagination made "load more" ambiguous once
      // grouped (unclear which group new items would land in).
      const all = custom
        ? applyCustomLatency(await listCustomConfigNodes(), customLatency)
        : await listAllNodes();
      const filtered = filterCustomNodes(all, query, sortMode, 0, Number.MAX_SAFE_INTEGER);
      if (generation !== loadGeneration.current) return;
      setNodes(filtered.nodes);
      setTotal(filtered.total);
    } catch (e) {
      setError(typeof e === "string" ? e : String(e));
    } finally {
      setLoading(false);
    }
  }, [query, sortMode, customLatency]);

  useEffect(() => {
    setLoading(true);
    setSelectedIds(new Set());
    const timer = window.setTimeout(() => void reload(), 150);
    return () => window.clearTimeout(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [query, sortMode]);

  useEffect(() => {
    localStorage.setItem("nodes.viewMode", viewMode);
  }, [viewMode]);

  useEffect(() => {
    localStorage.setItem("nodes.sortMode", sortMode);
  }, [sortMode]);


  useEffect(() => {
    localStorage.setItem("nodes.favoritesOnly", showFavoritesOnly ? "1" : "0");
    setSelectedIds(new Set());
  }, [showFavoritesOnly]);

  const displayed = useMemo(
    () => (showFavoritesOnly && !customRuntime ? nodes.filter((n) => n.favorite) : nodes),
    [nodes, showFavoritesOnly, customRuntime],
  );

  useEffect(() => {
    const visible = new Set(displayed.map((node) => node.id));
    setSelectedIds((current) => {
      const next = new Set([...current].filter((id) => visible.has(id)));
      return next.size === current.size ? current : next;
    });
  }, [displayed]);

  // Flat render items: group headers interleave with nodes at the same fixed
  // heights the virtualizer assumes (headers in the grid span the full row,
  // padded with filler cells to keep the per-cell math exact).
  const groups = useMemo(
    () =>
      groupNodes(displayed, groupBy, locale, {
        other: t("nodes.groupOther"),
        noSub: t("nodes.groupNoSub"),
      }),
    [displayed, groupBy, locale, t],
  );

  // Collapse state is kept per grouping dimension. Changing from protocol to
  // country must not reuse keys from the previous dimension, and reopening a
  // page should preserve the user's browsing choice.
  function collapsedStorageKey(by: GroupBy) {
    return `nodes.collapsedGroups.${by}`;
  }
  function loadCollapsed(by: GroupBy): Set<string> {
    if (by === "default") return new Set();
    try {
      const raw = localStorage.getItem(collapsedStorageKey(by));
      return raw ? new Set(JSON.parse(raw) as string[]) : new Set();
    } catch {
      return new Set();
    }
  }
  const [collapsedGroups, setCollapsedGroups] = useState<Set<string>>(() =>
    loadCollapsed(groupBy),
  );
  const previousGroupBy = useRef<GroupBy>(groupBy);
  useEffect(() => {
    if (previousGroupBy.current === groupBy) return;
    previousGroupBy.current = groupBy;
    setCollapsedGroups(loadCollapsed(groupBy));
  }, [groupBy]);
  useEffect(() => {
    if (groupBy === "default") return;
    localStorage.setItem(
      collapsedStorageKey(groupBy),
      JSON.stringify([...collapsedGroups]),
    );
  }, [groupBy, collapsedGroups]);
  function toggleGroup(key: string) {
    setCollapsedGroups((prev) => {
      const next = new Set(prev);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });
  }
  function collapseAll() {
    setCollapsedGroups(new Set(groups.map((group) => group.key)));
  }
  function expandAll() {
    setCollapsedGroups(new Set());
  }

  const listItems = useMemo(() => {
    const out: ListItem[] = [];
    for (const g of groups) {
      const grouped = groupBy !== "default";
      if (grouped) {
        out.push({
          type: "group",
          key: g.key,
          label: g.label,
          flag: g.flag,
          count: g.nodes.length,
          nodes: g.nodes,
          h: NODE_GROUP_H,
        });
      }
      if (!grouped || !collapsedGroups.has(g.key)) {
        for (const n of g.nodes) out.push({ type: "node", n, h: LIST_ROW_HEIGHT });
      }
    }
    return out;
  }, [groups, groupBy, collapsedGroups]);

  const gridItems = useMemo(() => {
    const out: GridItem[] = [];
    const pushRows = (list: ProxyNode[]) => {
      for (let i = 0; i < list.length; i += gridCols) {
        out.push({
          type: "row",
          nodes: list.slice(i, i + gridCols),
          h: GRID_ROW_HEIGHT,
        });
      }
    };
    for (const g of groups) {
      const grouped = groupBy !== "default";
      if (grouped) {
        out.push({
          type: "group",
          key: g.key,
          label: g.label,
          flag: g.flag,
          count: g.nodes.length,
          nodes: g.nodes,
          h: NODE_GROUP_H + GRID_GAP,
        });
      }
      if (!grouped || !collapsedGroups.has(g.key)) {
        pushRows(g.nodes);
      }
    }
    return out;
  }, [groups, groupBy, gridCols, collapsedGroups]);

  const virtualized = displayed.length > VIRTUALIZE_AFTER;
  // Pixel-space windows keep the 30px group headers and 49px node rows
  // exact. The hook's itemSize=1 turns its range into a pixel interval; the
  // prefix offsets below map that interval back to item indexes.
  function offsetsOf(items: { h: number }[]) {
    const offsets = new Array<number>(items.length + 1);
    offsets[0] = 0;
    for (let i = 0; i < items.length; i++) offsets[i + 1] = offsets[i] + items[i].h;
    return offsets;
  }
  function visibleWindow<T extends { h: number }>(
    items: T[],
    offsets: number[],
    startPx: number,
    endPx: number,
  ): ItemWindow {
    let low = 0;
    let high = items.length;
    while (low < high) {
      const mid = (low + high) >> 1;
      if (offsets[mid + 1] <= startPx) low = mid + 1;
      else high = mid;
    }
    const first = low;
    let last = first;
    while (last < items.length && offsets[last] < endPx) last++;
    const total = offsets[items.length] ?? 0;
    const bottom = offsets[last] ?? total;
    return {
      first,
      last,
      top: offsets[first] ?? 0,
      bottom,
      bottomPad: Math.max(0, total - bottom),
    };
  }
  const listOffsets = useMemo(() => offsetsOf(listItems), [listItems]);
  const gridOffsets = useMemo(() => offsetsOf(gridItems), [gridItems]);
  const listPixels = useVirtualRange({
    itemCount: Math.max(1, listOffsets[listOffsets.length - 1] ?? 0),
    itemSize: 1,
    enabled: virtualized,
    overscanRows: 400,
  });
  const gridPixels = useVirtualRange({
    itemCount: Math.max(1, gridOffsets[gridOffsets.length - 1] ?? 0),
    itemSize: 1,
    enabled: virtualized,
    overscanRows: 400,
  });
  // `…WinMeasured` is the virtualizer's window; `…Win` is what gets
  // rendered — that one, or the locate override while a pending locate
  // points outside it.
  const listWinMeasured = useMemo(
    () =>
      visibleWindow(
        listItems,
        listOffsets,
        Math.max(0, listPixels.start),
        Math.min(listPixels.end, listOffsets[listOffsets.length - 1] ?? 0),
      ),
    [listItems, listOffsets, listPixels],
  );
  const gridWinMeasured = useMemo(
    () =>
      visibleWindow(
        gridItems,
        gridOffsets,
        Math.max(0, gridPixels.start),
        Math.min(gridPixels.end, gridOffsets[gridOffsets.length - 1] ?? 0),
      ),
    [gridItems, gridOffsets, gridPixels],
  );
  const listWin = useMemo(
    () =>
      virtualized
        ? withLocated(listItems, listOffsets, listWinMeasured, locateId)
        : listWinMeasured,
    [virtualized, listItems, listOffsets, listWinMeasured, locateId],
  );
  const gridWin = useMemo(
    () =>
      virtualized
        ? withLocated(gridItems, gridOffsets, gridWinMeasured, locateId)
        : gridWinMeasured,
    [virtualized, gridItems, gridOffsets, gridWinMeasured, locateId],
  );
  // The virtualizer outputs of the current commit, for the locate effects
  // (step 1 reads them at layout-effect time, step 2 compares identities).
  const latestPxRef = useRef<{ list: VirtualRange; grid: VirtualRange } | null>(
    null,
  );
  latestPxRef.current = { list: listPixels, grid: gridPixels };

  // Locate, step 1: runs after every commit while a locate is pending, until
  // it has acted once for this click. Once the target is part of the rendered
  // set, it opens the group if it was collapsed, then scrolls the row to the
  // middle of the viewport and flashes it. The row may only be mounted a few
  // commits after the click — the filter reset re-queries the list, a
  // distant row waits for the override window — so earlier runs just return
  // and the effect comes back on the next commit.
  useLayoutEffect(() => {
    if (!locateId || loading) return;
    if (flashedTickRef.current === locateTick) return;
    const items = viewMode === "list" ? listItems : gridItems;
    const group = groups.find((g) => g.nodes.some((n) => n.id === locateId));
    if (group && collapsedGroups.has(group.key)) {
      toggleGroup(group.key);
      return;
    }
    if (locateIndex(items, locateId) < 0) {
      setLocateId(null);
      setError(t("nodes.locateNotFound"));
      return;
    }
    const row = pageRef.current?.querySelector<HTMLElement>(
      `[data-node-id="${CSS.escape(locateId)}"]`,
    );
    if (!row) return;
    flashedTickRef.current = locateTick;

    // What this scroll did, for step 2. `.main` is the scroller the
    // virtualizer listens to (useVirtualRange's default).
    const scroller = row.closest<HTMLElement>(".main");
    const before = scroller?.scrollTop ?? 0;
    row.scrollIntoView({ block: "center" });
    locateScrollRef.current = {
      moved: (scroller?.scrollTop ?? 0) !== before,
      px: latestPxRef.current?.[viewMode] ?? null,
    };
    flashRow(row);

    // Backstop: the virtualizer does not always deliver a fresh measurement
    // after a scroll (its listeners are not re-armed by a view switch, and
    // rAF is suspended while the window is hidden). A pending locate holds
    // the override, which must not outlive the scroll by much.
    const tick = locateTick;
    window.clearTimeout(locateTimerRef.current);
    locateTimerRef.current = window.setTimeout(() => {
      if (locateTickRef.current === tick) setLocateId(null);
    }, LOCATE_SETTLE_MS);
  }, [
    locateId,
    locateTick,
    loading,
    viewMode,
    listItems,
    gridItems,
    groups,
    collapsedGroups,
    t,
  ]);

  // Locate, step 2: drop the pending locate once the virtualizer's measured
  // window contains the row. Until then the override is what keeps it
  // mounted at the new scroll position. Only a measurement taken after the
  // scroll counts: the commit that scrolled may still carry the hook's
  // unmeasured placeholder (it reports the whole list until its layout
  // effect measures — right after the list turns virtualized, i.e. on every
  // locate out of a small filtered set), and dropping the override on that
  // blanked the viewport for the frame until the real measurement landed.
  useEffect(() => {
    if (!locateId) return;
    const items = viewMode === "list" ? listItems : gridItems;
    const win = viewMode === "list" ? listWinMeasured : gridWinMeasured;
    const idx = locateIndex(items, locateId);
    if (idx < 0 || idx < win.first || idx >= win.last) return;
    const scroll = locateScrollRef.current;
    if (
      virtualized &&
      scroll.moved &&
      scroll.px === latestPxRef.current?.[viewMode]
    ) {
      return;
    }
    setLocateId(null);
  }, [locateId, viewMode, virtualized, listItems, gridItems, listWinMeasured, gridWinMeasured]);

  const hasDisplayedNodes = displayed.length > 0;
  useLayoutEffect(() => {
    const container = gridPixels.containerRef.current;
    if (loading || viewMode !== "grid" || !hasDisplayedNodes || !container) return;
    // contentRect/clientWidth use layout CSS pixels, independent of root zoom.
    // Observe the actual grid area so sidebar changes also recompute columns.
    setGridCols(gridColumns(container.clientWidth));
    const observer = new ResizeObserver(([entry]) => {
      if (entry) setGridCols(gridColumns(entry.contentRect.width));
    });
    observer.observe(container);
    return () => observer.disconnect();
  }, [loading, viewMode, hasDisplayedNodes, gridPixels.containerRef]);

  async function onSelect(id: string) {
    if (policyManaged) return;
    if (busyId || switching || batchBusy) return;
    onSelectionBusy(true);
    setBusyId(id);
    setError(null);
    try {
      const leavingKernel = autoSelect === "kernel";
      const before = await getSettings();
      const status = await getProxyStatus();
      const selected = await setCurrentNode(id);
      const coreSwitched = selected.core_type !== before.core_type;
      setCurrentId(id);
      setAutoSelect("off");
      // Running: Clash API hot-switch is immediate. Leaving kernel auto or
      // selecting an Xray-incompatible node rebuilds/restarts the core; the
      // latter is automatically handed to bundled sing-box by the backend.
      // Stopped: write the config for the selected (possibly new) core.
      if (!status.running) {
        await generateSingboxConfig();
      } else if (leavingKernel || coreSwitched || before.core_type === "xray") {
        // Main group rebuilds urltest → selector: hold the busy feedback
        // or wait for the automatic Xray → sing-box handoff to finish.
        setSwitching(true);
        const result = await waitForCoreRestart();
        if (result !== "ready") throw new Error(t("settings.coreSwitchWaitFailed"));
      }
    } catch (e) {
      setError(typeof e === "string" ? e : String(e));
    } finally {
      const refreshed = await getSettings().catch(() => null);
      const status = await getProxyStatus().catch(() => null);
      if (refreshed) {
        setCurrentId(refreshed.current_node_id ?? null);
        setAutoSelect((refreshed.auto_select as AutoSelectMode) ?? "off");
      }
      const core = status?.core_type ?? refreshed?.core_type;
      if (core) onCoreRefresh(core);
      onSelectionBusy(false);
      setSwitching(false);
      setBusyId(null);
    }
  }

  /** Toolbar "locate current node": scroll the row of the node in use to
   *  the middle of the list and flash it (see the locate effects). Asks the
   *  backend which node that is right now — smart switch / kernel
   *  auto-select move it without a reload — and drops the search and
   *  favorites filters so the row is in the displayed set. */
  async function onLocateCurrent() {
    setError(null);
    let id = currentId;
    try {
      const status = await getProxyStatus();
      id = status.current_node_id ?? id;
      setCurrentId(status.current_node_id ?? null);
    } catch {
      /* status unavailable — fall back to the last known id */
    }
    if (!id) {
      setError(t("nodes.locateNone"));
      return;
    }
    // Clearing the search re-queries the backend (reload): hold the locate
    // until that has landed. The favorites filter is client-side — it lifts
    // in the same render, no guard needed.
    if (query !== "") {
      setQuery("");
      setLoading(true);
    }
    setShowFavoritesOnly(false);
    const tick = locateTick + 1;
    locateTickRef.current = tick;
    setLocateTick(tick);
    setLocateId(id);
  }

  async function onTestNodes(
    ids: string[], kind: "real" | "ping" = "real", groupKey: string | null = null,
  ) {
    if (testing || ids.length === 0) return;
    setTesting(true);
    setTestingGroupKey(groupKey);
    setTestKind(kind);
    setError(null);
    // Custom mode probes the extracted (unsaved) nodes — ids come from the
    // loaded list because they are not in the node store.
    const idSet = new Set(ids);
    setTestingIds(idSet);

    // Spinner 遮盖完整旧结果；降级/迟到回包被拒时仍显示原来的成功或失败。

    // Per-node streaming: the backend pushes each result over an IPC channel
    // the moment its probe completes; the buffer applies them per animation
    // frame (see latencyStream.ts).
    const buffer = createLatencyResultBuffer((batch) => {
      if (customRuntime) {
        // Session-only — remember results across filter / sort / page reloads.
        setCustomLatency((prev) => {
          const next = new Map(prev);
          for (const [id, r] of batch) {
            next.set(id, { ms: r.latency_ms ?? null, at: r.tested_at, error: r.error, method: r.method });
          }
          return next;
        });
      }
      // Retire the finished spinners as their results land.
      setTestingIds((prev) => {
        const next = new Set(prev);
        for (const id of batch.keys()) next.delete(id);
        return next;
      });
      setNodes((prev) => {
        const next = prev.map((n) => {
          const r = batch.get(n.id);
          if (!r) return n;
          return applyLatencyResult(n, r);
        });
        // Re-sort in place as results stream in so the latency sort mode
        // moves faster nodes to the top live, not just after reload.
        return sortMode === "latency" ? sortNodes(next, sortMode) : next;
      });
    });
    latencyBufferRef.current = buffer;

    try {
      // Custom mode can't map into the running config, so both probes are
      // the same direct-TCP path there.
      const batch = customRuntime
        ? await testCustomNodesLatency(3000, buffer.push)
        : kind === "ping"
          ? await pingNodesLatency(ids, 3000, buffer.push)
          : await testNodesLatency(ids, 3000, buffer.push);
      for (const result of batch.results) buffer.push(result);
      buffer.flushNow();
    } catch (e) {
      buffer.flushNow();
      setError(typeof e === "string" ? e : String(e));
      if (!customRuntime) await reload();
    } finally {
      setTesting(false);
      setTestingIds(new Set());
      setTestingGroupKey(null);
      // Custom results are session-only — keep the merged values instead of
      // re-reading the latency-less extracted list.
      if (!customRuntime) await reload();
    }
  }

  async function onTestLatency(kind: "real" | "ping" = "real") {
    if (showFavoritesOnly) {
      await onTestNodes(displayed.map((node) => node.id), kind);
      return;
    }
    const ids = customRuntime
      ? nodes.map((n) => n.id)
      : await listNodeIds(query, sortMode);
    await onTestNodes(ids, kind);
  }

  function toggleSelected(id: string) {
    if (customRuntime || batchBusy) return;
    setSelectedIds((current) => {
      const next = new Set(current);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  }

  const selectAllMatching = useCallback(async () => {
    if (customRuntime || batchBusy) return;
    try {
      setSelectedIds(new Set(showFavoritesOnly ? displayed.map((node) => node.id) : await listNodeIds(query)));
    } catch (e) {
      setError(typeof e === "string" ? e : String(e));
    }
  }, [batchBusy, customRuntime, query, showFavoritesOnly, displayed]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (customRuntime || shareNode || editNode || detailNode || error || contextMenu ||
          !(event.ctrlKey || event.metaKey) || event.key.toLowerCase() !== "a") return;
      if (isEditingTarget(event.target)) return;
      event.preventDefault();
      void selectAllMatching();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [customRuntime, shareNode, editNode, detailNode, error, contextMenu, selectAllMatching]);

  async function deleteSelected(ids: string[]) {
    if (customRuntime || batchBusy || deletePendingRef.current || ids.length === 0) return;
    // Guard before opening the native confirmation, not just during IPC.
    deletePendingRef.current = true;
    try {
      const confirmed = await confirmAction(
        ids.length === 1
          ? t("nodes.deleteConfirm", { name: nodes.find((node) => node.id === ids[0])?.name ?? ids[0] })
          : t("nodes.deleteSelectedConfirm", { n: ids.length }),
      );
      if (!confirmed) return;
      setBatchBusy(true);
      setError(null);
      await deleteNodes(ids);
      setSelectedIds((current) => {
        const next = new Set(current);
        ids.forEach((id) => next.delete(id));
        return next;
      });
      await reload();
    } catch (e) {
      setError(typeof e === "string" ? e : String(e));
    } finally {
      deletePendingRef.current = false;
      setBatchBusy(false);
    }
  }

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      const ids = displayed.filter((node) => selectedIds.has(node.id)).map((node) => node.id);
      if (!shouldDeleteSelectedNodes(event, {
        editing: isEditingTarget(event.target) || isEditingTarget(document.activeElement),
        dialogOpen: !!(shareNode || editNode || detailNode || error || contextMenu ||
          document.querySelector('[role="dialog"], [aria-modal="true"]')),
        readOnly: customRuntime,
        busy: batchBusy || copyBusy || deletePendingRef.current || clipboardBusyRef.current,
        selectedCount: ids.length,
      })) return;
      event.preventDefault();
      void deleteSelected(ids);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  });

  async function copyShareLink(node: ProxyNode) {
    try {
      await copyNodeShareText(await getNodeShareUri(node.id));
      showNotice(t("nodes.shareCopied"), 2200);
    } catch (e) {
      setError(typeof e === "string" ? e : String(e));
    }
  }

  async function copySelectedLinks() {
    if (clipboardBusyRef.current) return;
    const selected = displayed.filter((node) => selectedIds.has(node.id));
    if (!selected.length) return;
    clipboardBusyRef.current = true;
    setCopyBusy(true);
    setError(null);
    try {
      const links: string[] = [];
      // Bound local IPC fan-out; preserve the visible node order in the output.
      for (let i = 0; i < selected.length; i += 16) {
        links.push(...await Promise.all(selected.slice(i, i + 16).map((node) => getNodeShareUri(node.id))));
      }
      await copyNodeShareText(links.join("\n"));
      showNotice(t("nodes.shareCopiedCount", { n: links.length }), 3000);
    } catch (reason) {
      // Do not replace the user's clipboard with a partial selection.
      setError(typeof reason === "string" ? reason : String(reason));
    } finally {
      setCopyBusy(false);
      clipboardBusyRef.current = false;
    }
  }

  async function pasteNodeLinks(payload: string) {
    if (clipboardBusyRef.current) return;
    clipboardBusyRef.current = true;
    setBatchBusy(true);
    setError(null);
    try {
      const targets = new Set(nodes.filter((node) => selectedIds.has(node.id))
        .map((node) => node.subscription_id).filter((id): id is string => !!id));
      if (targets.size > 1) throw t("nodes.pasteAmbiguousTarget");
      const result = await appendClipboardNodes(payload, [...targets][0] ?? null);
      const skipped = result.skipped_count
        ? t("nodes.pasteSkipped", { n: result.skipped_count })
        : "";
      showNotice(t("nodes.pasteReady", { n: result.node_count, name: result.subscription.name }) + skipped, 5000);
      await reload();
    } catch (reason) {
      setError(typeof reason === "string" ? reason : String(reason));
    } finally {
      setBatchBusy(false);
      clipboardBusyRef.current = false;
    }
  }

  useEffect(() => {
    const dialogOpen = !!(shareNode || editNode || detailNode || error || contextMenu);
    const onKeyDown = (event: KeyboardEvent) => {
      if (dialogOpen || customRuntime || batchBusy || copyBusy || event.defaultPrevented ||
          event.altKey || event.shiftKey || !(event.ctrlKey || event.metaKey) ||
          event.key.toLowerCase() !== "c" || isEditingTarget(event.target)) return;
      if (window.getSelection()?.toString()) return;
      if (!displayed.some((node) => selectedIds.has(node.id))) return;
      event.preventDefault();
      void copySelectedLinks();
    };
    const onPaste = (event: ClipboardEvent) => {
      if (dialogOpen || batchBusy || isEditingTarget(event.target) ||
          isEditingTarget(document.activeElement)) return;
      const payload = clipboardNodePayload(event.clipboardData?.getData("text/plain") ?? "");
      if (!payload) return;
      event.preventDefault();
      if (customRuntime) {
        setError(t("nodes.pasteCustomUnsupported"));
        return;
      }
      void pasteNodeLinks(payload);
    };
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("paste", onPaste);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("paste", onPaste);
    };
  });

  function openNodeEditor(node: ProxyNode) {
    if (!node.subscription_id) {
      setError("节点来源未知，无法编辑");
      return;
    }
    setEditNode(node);
  }
  // Optimistic favorite toggle: flip local state immediately, then confirm
  // with the backend. Reverts on failure (e.g. node no longer in the store).
  async function toggleFavorite(id: string) {
    const prevValue = nodes.find((n) => n.id === id)?.favorite ?? false;
    setNodes((prev) =>
      prev.map((n) => (n.id === id ? { ...n, favorite: !prevValue } : n)),
    );
    try {
      const next = await toggleFavoriteNode(id);
      setNodes((prev) =>
        prev.map((n) => (n.id === id ? { ...n, favorite: next } : n)),
      );
    } catch (e) {
      setNodes((prev) =>
        prev.map((n) => (n.id === id ? { ...n, favorite: prevValue } : n)),
      );
      setError(typeof e === "string" ? e : String(e));
    }
  }


  function renderGroupActions(item: GroupHeaderItem) {
    if (customRuntime || item.nodes.length === 0) return null;
    const groupTesting = testing && testingGroupKey === item.key;
    return (
      <span className="node-group-actions">
        {(["real", "ping"] as const).map(kind => {
          const hint = kind === "real" ? t("nodes.groupTestRealHint") : t("nodes.groupTestPingHint");
          return (
            <button
              key={kind}
              type="button"
              className="node-group-test-btn"
              disabled={testing || batchBusy || loading}
              title={kind === "real" && xrayCore ? t("nodes.realLatencyXrayHint") : hint}
              aria-label={hint}
              onClick={event => {
                event.stopPropagation();
                void onTestNodes(item.nodes.map(node => node.id), kind, item.key);
              }}
            >
              {groupTesting && testKind === kind
                ? <span className="lat-spinner" aria-hidden />
                : kind === "real" ? "◉" : "∿"}
            </button>
          );
        })}
      </span>
    );
  }

  function renderGroupRow(item: Extract<ListItem, { type: "group" }>) {
    const open = !collapsedGroups.has(item.key);
    return (
      <div
        key={item.key}
        className="node-list-group-row"
        style={{ height: NODE_GROUP_H }}
        onClick={() => toggleGroup(item.key)}
        title={t("nodes.groupToggleHint")}
      >
        <span className={`node-group-caret${open ? "" : " closed"}`} />
        <span className="node-group-label">
          {item.flag ? <span className="node-group-flag">{item.flag}</span> : null}
          {item.label}
        </span>
        <span className="node-group-count mono">{item.count}</span>
        {renderGroupActions(item)}
      </div>
    );
  }

  /** Group header band (grid): spans all columns and toggles its node set. */
  function renderGroupHead(item: Extract<GridItem, { type: "group" }>) {
    const open = !collapsedGroups.has(item.key);
    return (
      <div
        key={item.key}
        className="node-group-head"
        style={{ height: NODE_GROUP_H }}
        onClick={() => toggleGroup(item.key)}
        title={t("nodes.groupToggleHint")}
      >
        <span className={`node-group-caret${open ? "" : " closed"}`} />
        <span className="node-group-label">
          {item.flag ? <span className="node-group-flag">{item.flag}</span> : null}
          {item.label}
        </span>
        <span className="node-group-count mono">{item.count}</span>
        {renderGroupActions(item)}
      </div>
    );
  }

  const nodeDrag = useNodeDragSort((id, target, after) => {
    void (async () => {
      if (customRuntime || batchBusy || testing || loading) return;
      const sourceGroup = groups.find(g => g.nodes.some(n => n.id === id));
      if (!sourceGroup?.nodes.some(n => n.id === target)) {
        setShareNotice(t("nodes.dragSameGroup"));
        return;
      }
      const next = [...sourceGroup.nodes];
      const index = next.findIndex(n => n.id === id);
      const targetIndex = next.findIndex(n => n.id === target);
      if (index < 0 || targetIndex < 0) return;
      const [moved] = next.splice(index, 1);
      next.splice(next.findIndex(n => n.id === target) + Number(after), 0, moved);
      setBatchBusy(true);
      try {
        await reorderNodes(next.map(n => n.id));
        ++loadGeneration.current;
        const ids = new Set(next.map(n => n.id));
        let position = 0;
        setNodes(current => current.map(n => ids.has(n.id) ? next[position++] : n));
        setSelectedIds(new Set([id]));
        setSortMode("default");
      } catch (error) {
        setError(String(error));
      } finally { setBatchBusy(false); }
    })();
  });

  function renderNodeRow(n: ProxyNode) {
    const selectedBy = policySelections.get(n.id) ?? [];
    const active = policyManaged ? selectedBy.length > 0 : n.id === currentId;
    const isTesting = testingIds.has(n.id);
    const selected = selectedIds.has(n.id);
    return (
      <div
        key={n.id}
        data-node-id={n.id}
        onPointerDown={event => nodeDrag.onPointerDown(event, n.id, !customRuntime && !batchBusy && !testing && !loading)}
        className={`node-list-row node-virtual-row ${active ? "row-active" : ""} ${selected ? "row-selected" : ""}`}
        style={{
          gridTemplateColumns: NODE_LIST_COLS,
          height: LIST_ROW_HEIGHT,
          cursor: customRuntime ? "default" : "pointer",
        }}
        onClick={(event) => {
          if (customRuntime || nodeDrag.suppressClick.current) return;
          if (event.ctrlKey || event.metaKey) {
            toggleSelected(n.id);
          } else setSelectedIds(new Set([n.id]));
        }}
        onContextMenu={(event) => {
          if (customRuntime) return;
          event.preventDefault();
          setContextMenu({ node: n, x: event.clientX, y: event.clientY });
        }}
      >
        <span>
          <button
            type="button"
            className="node-select-dot"
            aria-label={policyManaged ? t("mihomoGroups.nodeSelectedState", { name: n.name }) : `切换到 ${n.name}`}
            title={policyManaged ? t("mihomoGroups.nodeSelectionHint") : undefined}
            aria-pressed={active}
            disabled={policyManaged || customRuntime || busyId === n.id || batchBusy}
            onClick={(event) => {
              event.stopPropagation();
              void onSelect(n.id);
            }}
          >
            {active ? "●" : "○"}
          </button>
        </span>
        <span className="node-list-identity">
          <div className="node-list-name" {...nodeTip(n, t)}>{n.favorite ? "♥ " : ""}{n.name}</div>
          {policyManaged && selectedBy.length > 0 && <span className="node-policy-selection" title={selectedBy.join("、")}>{t("mihomoGroups.selectedBy", { groups: selectedBy.join("、") })}</span>}
        </span>
        <span className="node-list-sub">
          <span className="node-sub-label" title={n.subscription_name}>
            {n.subscription_name || "—"}
          </span>
        </span>
        <span className="node-proto-tags" title={n.protocol}>
          <code>{n.protocol}</code>
          {delegatedCores.has(n.protocol) ? (
            <span className="sidecar-tag">{delegatedCores.get(n.protocol) === "xray" ? "Xray" : "mihomo"}</span>
          ) : null}
        </span>
        <span title={n.server}>{n.server}</span>
        <span title={String(n.port)}>{n.port}</span>
        <span className="node-list-latency">
          <button
            type="button"
            className="node-latency-action"
            aria-label={`${t("nodes.testOneLatency")}：${n.name}`}
            disabled={testing || customRuntime || batchBusy}
            title={xrayCore ? t("nodes.realLatencyXrayHint") : t("nodes.testOneLatency")}
            onClick={(event) => {
              event.stopPropagation();
              void onTestNodes([n.id], "real");
            }}
          >
            <NodeLatencyDisplay
              node={n}
              testing={isTesting}
            />
          </button>
        </span>
      </div>
    );
  }

  function renderNodeCard(n: ProxyNode) {
    const selectedBy = policySelections.get(n.id) ?? [];
    const active = policyManaged ? selectedBy.length > 0 : n.id === currentId;
    const isTesting = testingIds.has(n.id);
    const selected = selectedIds.has(n.id);
    return (
      <div
        key={n.id}
        data-node-id={n.id}
        onPointerDown={event => nodeDrag.onPointerDown(event, n.id, !customRuntime && !batchBusy && !testing && !loading)}
        className={`node-card ${active ? "active" : ""} ${selected ? "selected" : ""}`}
        onClick={(event) => {
          if (customRuntime || nodeDrag.suppressClick.current) return;
          if (event.ctrlKey || event.metaKey) {
            toggleSelected(n.id);
          } else setSelectedIds(new Set([n.id]));
        }}
        style={{ cursor: customRuntime ? "default" : undefined }}
        onContextMenu={(event) => {
          if (customRuntime) return;
          event.preventDefault();
          setContextMenu({ node: n, x: event.clientX, y: event.clientY });
        }}
      >
        <div className="node-card-top">
          <button
            type="button"
            className="node-select-dot"
            aria-label={policyManaged ? t("mihomoGroups.nodeSelectedState", { name: n.name }) : `切换到 ${n.name}`}
            title={policyManaged ? t("mihomoGroups.nodeSelectionHint") : undefined}
            aria-pressed={active}
            disabled={policyManaged || customRuntime || busyId === n.id || batchBusy}
            onClick={(event) => {
              event.stopPropagation();
              void onSelect(n.id);
            }}
          >
            {active ? "●" : "○"}
          </button>
          <div className="node-card-meta node-proto-tags">
            <code>{n.protocol}</code>
            {delegatedCores.has(n.protocol) ? (
              <span className="sidecar-tag">{delegatedCores.get(n.protocol) === "xray" ? "Xray" : "mihomo"}</span>
            ) : null}
          </div>
          {!customRuntime && (
            <button
              type="button"
              className="icon-btn node-card-menu"
              aria-label={t("nodes.contextMenu")}
              aria-haspopup="menu"
              aria-expanded={contextMenu?.node.id === n.id}
              onClick={(event) => {
                event.stopPropagation();
                const rect = event.currentTarget.getBoundingClientRect();
                setContextMenu({ node: n, x: rect.left, y: rect.bottom });
              }}
            >
              <svg width="16" height="16" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
                <circle cx="3" cy="8" r="1.2" />
                <circle cx="8" cy="8" r="1.2" />
                <circle cx="13" cy="8" r="1.2" />
              </svg>
            </button>
          )}
        </div>
        <div className="node-card-name" {...nodeTip(n, t)}>{n.favorite ? "♥ " : ""}{n.name}</div>
        {policyManaged && selectedBy.length > 0 && <span className="node-policy-selection" title={selectedBy.join("、")}>{t("mihomoGroups.selectedBy", { groups: selectedBy.join("、") })}</span>}
        <div className="node-card-footer">
          <span className="node-sub-label" title={n.subscription_name ?? ""}>
            {n.subscription_name}
          </span>
          <button
            type="button"
            className="node-latency-action node-card-latency"
            title={t("nodes.testOneLatency")}
            aria-label={`${t("nodes.testOneLatency")}：${n.name}`}
            disabled={testing || customRuntime || batchBusy}
            onClick={(event) => {
              event.stopPropagation();
              void onTestNodes([n.id], "real");
            }}
          >
            <NodeLatencyDisplay
              node={n}
              testing={isTesting}
            />
          </button>
        </div>
      </div>
    );
  }

  return (

    <div className="page nodes-page" ref={pageRef}>
      {customRuntime && (
        <div className="banner" role="status">
          {t("nodes.customReadOnly")}
        </div>
      )}
      <header className="page-header">
        <div>
          <h1>{t("nodes.title")}</h1>
          <p className="page-desc">
            {t("nodes.desc")}
            {" · "}
            <span className="mono">
              {query.trim()
                ? t("nodes.countFiltered", {
                    shown: displayed.length,
                    total,
                  })
                : t("nodes.count", { n: total })}
            </span>
          </p>
        </div>
        <div className="header-actions nodes-toolbar">
          <input
            autoCapitalize="off"
            autoCorrect="off"
            spellCheck={false}
            className="search"
            placeholder={t("nodes.search")}
            value={query}
            onChange={(e) => setQuery(e.target.value)}
          />

          {/* Hidden in custom mode: its extracted nodes aren't the ones the
              core selects between, so there is no "current" row to find. */}
          {!customRuntime && (
            <GlassButton
              icon="⌖"
              disabled={loading || switching}
              onClick={() => void onLocateCurrent()}
              title={t("nodes.locateCurrentHint")}
            >
              {t("nodes.locateCurrent")}
            </GlassButton>
          )}

          <GlassSeg
            value={sortMode}
            ariaLabel="sort"
            onChange={(v) => setSortMode(v as SortMode)}
            options={[
              { value: "default", label: t("nodes.sortDefault") },
              { value: "name", label: t("nodes.sortName") },
              { value: "latency", label: t("nodes.sortLatency") },
            ]}
          />

          {/* Monochrome text glyphs (same family as ↻ / + elsewhere) — they
              follow the button color instead of rendering as color emoji. */}
          <GlassButton
            icon="◉"
            disabled={testing || displayed.length === 0}
            onClick={() => void onTestLatency("real")}
            title={xrayCore ? t("nodes.realLatencyXrayHint") : t("nodes.testRealLatencyHint")}
          >
            {testing && testKind === "real" ? t("nodes.testing") : t("nodes.testRealLatency")}
          </GlassButton>
          {/* Hidden in custom mode — there both probes take the same
              direct-TCP path (extracted nodes have no kernel mapping). */}
          {!customRuntime && (
            <GlassButton
              icon="∿"
              disabled={testing || displayed.length === 0}
              onClick={() => void onTestLatency("ping")}
              title={t("nodes.pingTestHint")}
            >
              {testing && testKind === "ping" ? t("nodes.pinging") : t("nodes.pingTest")}
            </GlassButton>
          )}
          <div className="nodes-view-segs">
            {!customRuntime && <GlassSwitch
              checked={showFavoritesOnly}
              onChange={setShowFavoritesOnly}
              label={`♥ ${t("nodes.favoritesOnly")}`}
              title={t("nodes.favoritesOnlyHint")}
              capsule
            />}
            <GlassSeg
              value={groupBy}
              ariaLabel={t("nodes.groupBy")}
              onChange={(v) => setGroupBy(v as GroupBy)}
              options={[
                { value: "default", label: t("nodes.groupDefault") },
                { value: "sub", label: t("nodes.groupSub") },
                { value: "proto", label: t("nodes.groupProto") },
                { value: "country", label: t("nodes.groupCountry") },
              ]}
            />
            <div className="node-group-fold" role="group" aria-label={t("nodes.groupBy")}>
              <span
                className={`node-group-fold-label minus${groupBy === "default" ? " disabled" : ""}`}
                onClick={groupBy === "default" ? undefined : collapseAll}
                title={t("nodes.collapseAll")}
              />
              <span
                className={`node-group-fold-label plus${groupBy === "default" ? " disabled" : ""}`}
                onClick={groupBy === "default" ? undefined : expandAll}
                title={t("nodes.expandAll")}
              />
            </div>
          </div>

          <GlassSeg
            value={viewMode}
            ariaLabel={t("nodes.viewAria")}
            onChange={(v) => setViewMode(v as ViewMode)}
            options={[
              { value: "list", label: t("nodes.viewList") },
              { value: "grid", label: t("nodes.viewGrid") },
            ]}
          />
        </div>
      </header>

      {!customRuntime && selectedIds.size > 0 && (
        <div className="node-batch-toolbar" role="status">
          <span>{t("nodes.selectedCount", { n: selectedIds.size })}</span>
          <GlassButton disabled={batchBusy || copyBusy} onClick={() => void copySelectedLinks()}>
            {copyBusy ? t("nodes.copyingSelected") : t("nodes.copySelected")}
          </GlassButton>
          <GlassButton
            disabled={testing || batchBusy}
            onClick={() => void onTestNodes([...selectedIds])}
          >
            {t("nodes.testSelected")}
          </GlassButton>
          <GlassButton
            variant="danger"
            disabled={batchBusy}
            onClick={() => void deleteSelected([...selectedIds])}
          >
            {t("nodes.deleteSelected")}
          </GlassButton>
          <GlassButton disabled={batchBusy} onClick={() => setSelectedIds(new Set())}>
            {t("nodes.clearSelection")}
          </GlassButton>
        </div>
      )}

      {!customRuntime && <div className="muted" role="note">{t("nodes.dragHint")}</div>}
      {shareNotice && <div className="banner ok" role="status">{shareNotice}</div>}

      {error && (
        <ErrorModal message={error} onClose={() => setError(null)} />
      )}

      {switching && (
        <div className="banner busy" role="status">
          <span className="lat-spinner" aria-hidden />
          {t("nodes.switchingManual")}
        </div>
      )}

      {loading ? (
        <div className="empty">{t("common.loading")}</div>
      ) : displayed.length === 0 ? (
        <div className="empty card muted">
          {nodes.length === 0
            ? customRuntime
              ? t("nodes.customEmpty")
              : t("nodes.empty")
            : "—"}
        </div>
      ) : viewMode === "list" ? (
        <div className="card table-wrap">
          <div className="node-list">
            <div className="node-list-head" style={{ gridTemplateColumns: NODE_LIST_COLS }}>
              <span />
              <span>{t("nodes.sortName")}</span>
              <span>{t("nodes.groupSub")}</span>
              <span>proto</span>
              <span>host</span>
              <span>port</span>
              <span>{t("nodes.sortLatency")}</span>
            </div>
            <div ref={listPixels.containerRef as React.RefObject<HTMLDivElement>}>
              {listWin.top > 0 && (
                <div
                  className="node-virtual-spacer"
                  aria-hidden="true"
                  style={{ height: listWin.top }}
                />
              )}
              {listItems
                .slice(listWin.first, listWin.last)
                .map((item) =>
                  item.type === "group" ? renderGroupRow(item) : renderNodeRow(item.n),
                )}
              {listWin.bottomPad > 0 && (
                <div
                  className="node-virtual-spacer"
                  aria-hidden="true"
                  style={{ height: listWin.bottomPad }}
                />
              )}
            </div>
          </div>
        </div>
      ) : (
        <div
          className={virtualized ? "node-grid-window" : undefined}
          ref={gridPixels.containerRef as React.RefObject<HTMLDivElement>}
        >
          {gridWin.top > 0 && (
            <div style={{ height: gridWin.top }} aria-hidden="true" />
          )}
          <div
            className={`node-grid ${virtualized ? "node-grid-virtual" : ""}`}
            style={{ gridTemplateColumns: `repeat(${gridCols}, minmax(0, 1fr))` }}
          >
            {gridItems
              .slice(gridWin.first, gridWin.last)
              .map((item) => {
                if (item.type === "group") return renderGroupHead(item);
                return item.nodes.map((node) => renderNodeCard(node));
              })}
          </div>
          {gridWin.bottomPad > 0 && (
            <div style={{ height: gridWin.bottomPad }} aria-hidden="true" />
          )}
        </div>
      )}
      <NodeContextMenu
        onDetails={setDetailNode}
        onFavorite={(node) => void toggleFavorite(node.id)}
        onTest={(node, kind) => void onTestNodes([node.id], kind)}
        state={contextMenu}
        onClose={() => setContextMenu(null)}
        onEdit={openNodeEditor}
        onCopyLink={(node) => void copyShareLink(node)}
        onShowQr={setShareNode}
        onDelete={(node) => void deleteSelected([node.id])}
      />
      <NodeShareModal node={shareNode} onClose={() => setShareNode(null)} />
      <EditLocalNodesModal
        open={!!editNode}
        profileId={editNode?.subscription_id ?? null}
        profileName={editNode?.subscription_name ?? ""}
        initialNodeId={editNode?.id ?? null}
        onClose={() => setEditNode(null)}
        onNodesChanged={() => void reload()}
      />

      {detailNode && (
        <NodeDetailModal node={detailNode} onClose={() => setDetailNode(null)} />
      )}
    </div>
  );
}
