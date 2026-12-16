import 'dart:async';

import 'package:flutter/material.dart';

import '_rule_chain_controls.dart';
import '_rule_settings_editors.dart';
import 'appearance.dart';
import 'backend.dart';
import 'l10n.dart';

const _pageSize = 60;
const _geodataSets = <String, (String, String)>{
  'system-geosite-cn': ('geosite:cn', 'geosite'),
  'system-geoip-cn': ('geoip:cn', 'geoip'),
  'system-geolocation-not-cn': ('geosite:geolocation-!cn', 'geosite'),
};

class RuleSettingsPage extends StatefulWidget {
  const RuleSettingsPage({
    super.key,
    required this.settings,
    required this.request,
  });

  final Map<String, Object?> settings;
  final RouteSettingsRequest request;

  @override
  State<RuleSettingsPage> createState() => _RuleSettingsPageState();
}

class _RuleSettingsPageState extends State<RuleSettingsPage> {
  final _searchController = TextEditingController();
  List<RouteJson> _sets = [];
  List<RouteJson> _items = [];
  List<RouteJson> _chains = [];
  List<RouteJson> _subscriptions = [];
  RouteJson _geodata = {};
  RouteJson? _remotePage;
  String? _selectedId;
  String? _error;
  String _query = '';
  late String _routeFinal;
  bool _busy = false;
  bool _detailsBusy = false;
  bool _remoteParsed = false;
  int _offset = 0;
  int _detailRevision = 0;

  bool get _xray => widget.settings['core_type'] == 'xray';
  bool get _mihomo => widget.settings['core_type'] == 'mihomo';

  RouteJson? get _selected {
    for (final set in _sets) {
      if (set['id'] == _selectedId) return set;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _routeFinal = _routeValue(widget.settings['route_final']);
    if (!_mihomo) unawaited(_run(_reloadSets));
  }

  @override
  void didUpdateWidget(RuleSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.settings['route_final'] != widget.settings['route_final']) {
      _routeFinal = _routeValue(widget.settings['route_final']);
    }
    if (oldWidget.settings['core_type'] != widget.settings['core_type']) {
      _geodata = {};
      _clearDetails();
      if (!_mihomo && !_busy) unawaited(_run(_reloadSets));
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _routeValue(Object? value) =>
      const ['proxy', 'direct', 'block'].contains(value) ? value! as String : 'proxy';

  Future<void> _run(Future<void> Function() operation) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await operation();
    } catch (error) {
      if (mounted) setState(() => _error = routeOperationError(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _clearDetails() {
    _detailRevision++;
    _detailsBusy = false;
    _remotePage = null;
    _remoteParsed = false;
    _items = [];
    _query = '';
    _searchController.clear();
    _offset = 0;
  }

  Future<void> _loadAuxChoices() async {
    try {
      final chainResult = responseObject(await widget.request('chain_list', {}));
      if (!mounted) return;
      _chains = routeRows(chainResult['chains']);
    } catch (_) {
      // Optional auxiliary choices for quick menus; mock callers may omit them.
    }
    try {
      final subsResult = routeRows(await widget.request('rules_subscriptions', {}));
      if (!mounted) return;
      _subscriptions = subsResult;
    } catch (_) {
      // Optional auxiliary choices for quick menus.
    }
  }

  Future<void> _reloadSets({String? selectId, bool reloadDetails = true}) async {
    final data = routeRows(await widget.request('rules_list', {}));
    if (!mounted) return;
    await _loadAuxChoices();
    if (!mounted) return;
    final previous = _selectedId;
    final requested = selectId ?? previous;
    final preferred = data.where((set) => set['enabled'] == true);
    final fallback = preferred.firstOrNull ?? data.firstOrNull;
    setState(() {
      _sets = data;
      _selectedId = data.any((set) => set['id'] == requested)
          ? requested
          : textField(fallback?['id']);
      if (previous != _selectedId) _clearDetails();
    });
    if (reloadDetails) await _loadDetails();
  }

  (String, String)? _geoSet(RouteJson set) =>
      _xray && set['builtin'] == true ? _geodataSets[set['id']] : null;

  bool _isXraySrsInert(RouteJson set) =>
      _xray && set['remote'] != null && set['builtin'] != true;

  Future<void> _loadGeodata(bool force) async {
    final result = responseObject(await widget.request('rules_geodata', {
      'force': force,
    }));
    if (mounted && _xray) setState(() => _geodata = result);
  }

  Future<void> _loadDetails() async {
    final set = _selected;
    if (set == null) return;
    final id = routeText(set['id']);
    final revision = ++_detailRevision;
    if (_geoSet(set) != null) {
      if (_geodata.isEmpty) await _loadGeodata(false);
      return;
    }
    final remote = set['remote'];
    if (remote is RouteJson &&
        (!_remoteParsed || textField(remote['local_path']) == null)) {
      return;
    }
    setState(() => _detailsBusy = true);
    try {
      final value = await (remote == null
          ? widget.request('rules_items', {'set_id': id})
          : widget.request('rules_remote_items', {
              'id': id,
              'offset': _offset,
              'limit': _pageSize,
              'query': _query,
            }));
      if (!mounted || revision != _detailRevision) return;
      setState(() {
        if (remote == null) {
          _items = routeRows(value);
        } else {
          _remotePage = responseObject(value);
        }
      });
    } catch (error) {
      if (mounted && revision == _detailRevision) {
        setState(() => _error = routeOperationError(error));
      }
    } finally {
      if (mounted && revision == _detailRevision) {
        setState(() => _detailsBusy = false);
      }
    }
  }

  void _choose(String id) {
    if (id == _selectedId || _busy) return;
    setState(() {
      _selectedId = id;
      _error = null;
      _clearDetails();
    });
    unawaited(_run(_loadDetails));
  }

  Future<(List<RouteJson>, List<RouteJson>, List<RouteJson>)> _choices() async {
    final nodes = routeRows(await widget.request('nodes', {}));
    if (!mounted) return (nodes, const <RouteJson>[], const <RouteJson>[]);
    final chains = responseObject(await widget.request('chain_list', {}));
    if (!mounted) return (nodes, routeRows(chains['chains']), const <RouteJson>[]);
    List<RouteJson> subs = const [];
    try {
      subs = routeRows(await widget.request('rules_subscriptions', {}));
    } catch (_) {
      subs = const [];
    }
    return (nodes, routeRows(chains['chains']), subs);
  }

  Future<void> _editSet([RouteJson? set]) async {
    await _run(() async {
      final (nodes, chains, subs) = await _choices();
      if (!mounted) return;
      String? editedId;
      var refreshRemote = false;
      final saved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => RuleSetEditor(
          set: set,
          nodes: nodes,
          chains: chains,
          subscriptions: subs,
          request: widget.request,
          onSaved: (id, refresh) {
            editedId = id;
            refreshRemote = refresh && !(set != null && _geoSet(set) != null);
          },
        ),
      );
      if (!mounted) return;
      if (saved == true) {
        await _reloadSets(selectId: editedId);
        if (refreshRemote && mounted && editedId != null) {
          await _refreshRemote(editedId!);
        }
      } else {
        await _reloadSets();
      }
    });
  }

  Future<void> _editRule(RouteJson set, [RouteJson? rule]) async {
    await _run(() async {
      final (nodes, chains, subs) = await _choices();
      if (!mounted) return;
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => RuleItemEditor(
          set: set,
          rule: rule,
          nodes: nodes,
          chains: chains,
          subscriptions: subs,
          request: widget.request,
        ),
      );
      if (mounted) await _reloadSets();
    });
  }

  Future<void> _refreshRemote(String id) async {
    try {
      await widget.request('rules_refresh_remote', {'id': id});
    } finally {
      if (mounted) await _reloadSets();
    }
  }

  Future<void> _changeFinal(String? value) async {
    if (value == null || value == _routeFinal) return;
    await _run(() async {
      final result = responseObject(await widget.request('settings_update', {
        'patch': {'route_final': value},
        'restart': true,
      }));
      if (mounted) setState(() => _routeFinal = _routeValue(result['route_final']));
    });
  }

  Future<void> _deleteRule(RouteJson set, RouteJson rule) async {
    if (!await confirmRouteChange(
      context, '删除规则', '确定删除「${rule['payload']}」？',
    ) || !mounted) {
      return;
    }
    await _run(() async {
      await widget.request('rules_delete_item', {
        'id': rule['id'],
        'set_id': set['id'],
      });
      if (mounted) await _reloadSets();
    });
  }

  Future<void> _deleteOrReset(RouteJson? set, {bool reset = false}) async {
    final all = set == null;
    final title = all ? '恢复全部内置规则集' : reset ? '恢复出厂规则集' : '删除规则集';
    final message = all
        ? '确定恢复全部内置规则集？'
        : '确定${reset ? '恢复' : '删除'}「${set['name']}」？';
    if (!await confirmRouteChange(context, title, message) || !mounted) return;
    await _run(() async {
      await widget.request(
        all ? 'rules_reset_builtin' : reset ? 'rules_reset' : 'rules_delete',
        all ? {} : {'id': set['id']},
      );
      if (mounted) await _reloadSets();
    });
  }

  void _moveSet(int index, int next) {
    if (next < 0 || next >= _sets.length || next == index) return;
    unawaited(_run(() async {
      final ids = _sets.map((set) => routeText(set['id'])).toList();
      ids.insert(next, ids.removeAt(index));
      final result = routeRows(await widget.request('rules_reorder', {'ids': ids}));
      if (mounted) setState(() => _sets = result);
    }));
  }

  void _onReorderSets(int oldIndex, int newIndex) {
    if (_busy) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    if (target == oldIndex) return;
    final previous = List<RouteJson>.of(_sets);
    final reordered = List<RouteJson>.of(_sets);
    final moved = reordered.removeAt(oldIndex);
    reordered.insert(target, moved);
    setState(() => _sets = reordered);
    unawaited(_run(() async {
      try {
        final ids = reordered.map((set) => routeText(set['id'])).toList();
        final result = routeRows(await widget.request('rules_reorder', {'ids': ids}));
        if (mounted) setState(() => _sets = result);
      } catch (error) {
        if (mounted) setState(() => _sets = previous);
        rethrow;
      }
    }));
  }

  Future<void> _setDns(RouteJson set, String strategy) async {
    if (strategy == set['dns_strategy']) return;
    await _run(() async {
      await widget.request('rules_set_dns', {
        'id': set['id'],
        'strategy': strategy,
      });
      if (mounted) await _reloadSets(reloadDetails: false);
    });
  }

  Future<void> _quickRoute(
    RouteJson set,
    String target, {
    String? chainId,
    String? subscriptionId,
  }) async {
    if (target == 'chain') {
      if (chainId == null || (set['strategy'] == 'chain' && set['chain_id'] == chainId)) return;
    } else if (target == 'subscription') {
      if (subscriptionId == null ||
          (set['strategy'] == 'subscription' && set['subscription_id'] == subscriptionId)) {
        return;
      }
    } else if (set['strategy'] == target) {
      return;
    }
    await _run(() async {
      final keepKeywords = target == 'subscription' && set['strategy'] == 'subscription';
      await widget.request('rules_set_route', {
        'id': set['id'],
        'target': target,
        if (target == 'chain' && chainId != null) 'chain_id': chainId,
        if (target == 'subscription' && subscriptionId != null) 'subscription_id': subscriptionId,
        if (keepKeywords) 'smart_include': routeStrings(set['smart_include']),
        if (keepKeywords) 'smart_exclude': routeStrings(set['smart_exclude']),
      });
      if (mounted) await _reloadSets(reloadDetails: _selectedId == set['id']);
    });
  }

  (Color fg, Color bg) _strategyColors(BuildContext context, String literal) {
    final colors = context.colors;
    return switch (literal) {
      'direct' => (context.qualityGoodFg, context.qualityGoodBg),
      'block' => (context.qualityRiskFg, context.qualityRiskBg),
      'node' || 'smart' || 'filter' || 'chain' || 'subscription' => (
        context.qualityWarnFg,
        context.qualityWarnBg,
      ),
      _ => (colors.primary, colors.primary.withValues(alpha: 0.14)),
    };
  }

  Widget _pill(
    BuildContext context,
    String text, {
    required Color fg,
    required Color bg,
    String? tooltip,
    VoidCallback? onTap,
  }) {
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
    final widget = onTap == null
        ? badge
        : InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: onTap,
            child: badge,
          );
    if (tooltip != null && tooltip.isNotEmpty) {
      return Tooltip(message: tooltip, child: widget);
    }
    return widget;
  }

  String _keywordSummary(Object? include, Object? exclude) {
    final parts = [
      ...routeStrings(include).map((k) => '+$k'),
      ...routeStrings(exclude).map((k) => '-$k'),
    ];
    return parts.join(' ');
  }

  @override
  Widget build(BuildContext context) {
    if (_mihomo) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Panel(
          child: ListTile(
            leading: const Icon(Icons.info_outline),
            title: Text(context.tr('Mihomo 策略组', 'Mihomo policy groups')),
            subtitle: Text(context.tr(
              'Mihomo 的规则由配置管理，运行后可在概览的策略组选择出口。',
              'Mihomo manages rules from its config. Choose groups from Dashboard once running.',
            )),
          ),
        ),
      );
    }
    final selected = _selected;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error case final error?) RouteSettingsError(error),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxWidth >= 760) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(width: 300, child: _buildSidebar(context)),
                      const SizedBox(width: 12),
                      Expanded(child: _buildDetailPane(context, selected)),
                    ],
                  );
                }
                final sidebarHeight = (constraints.maxHeight * 0.38).clamp(170.0, 250.0);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: sidebarHeight, child: _buildSidebar(context)),
                    const SizedBox(height: 10),
                    Expanded(child: _buildDetailPane(context, selected)),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebar(BuildContext context) {
    final colors = context.colors;
    return Panel(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  onPressed: _busy ? null : () => _editSet(),
                  icon: const Icon(Icons.add_rounded, size: 16),
                  label: Text(
                    context.tr('新建规则集', 'New set'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Tooltip(
                  message: context.tr('恢复全部内置规则集', 'Reset all built-in rule sets'),
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 34),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: _busy ? null : () => _deleteOrReset(null, reset: true),
                    icon: const Icon(Icons.restore_rounded, size: 16),
                    label: Text(
                      context.tr('恢复内置', 'Reset'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Tooltip(
            message: context.tr('未命中任何启用规则集时的默认出口', 'Default outbound when no rule set matches'),
            child: Row(
              children: [
                Text(
                  context.tr('未匹配流量', 'Unmatched'),
                  style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SegmentedButton<String>(
                    showSelectedIcon: false,
                    style: SegmentedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                    segments: [
                      ButtonSegment(value: 'proxy', label: Text(context.tr('代理', 'Proxy'))),
                      ButtonSegment(value: 'direct', label: Text(context.tr('直连', 'Direct'))),
                      ButtonSegment(value: 'block', label: Text(context.tr('拦截', 'Block'))),
                    ],
                    selected: {_routeFinal},
                    onSelectionChanged: _busy ? null : (next) => _changeFinal(next.single),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text(
                context.tr('规则集', 'Rule sets'),
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Text(
                context.tr('拖动调整优先级', 'Drag to reorder'),
                style: TextStyle(fontSize: 11, color: colors.onSurfaceVariant),
              ),
              const SizedBox(width: 2),
              IconButton(
                tooltip: context.tr('刷新规则集', 'Refresh rule sets'),
                visualDensity: VisualDensity.compact,
                iconSize: 17,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                onPressed: _busy ? null : () => _run(_reloadSets),
                icon: const Icon(Icons.refresh_rounded),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: _sets.isEmpty
                ? Center(
                    child: Text(
                      _busy ? context.tr('正在读取…', 'Loading…') : context.tr('还没有规则集', 'No rule sets'),
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  )
                : ReorderableListView.builder(
                    buildDefaultDragHandles: false,
                    itemCount: _sets.length,
                    onReorder: _onReorderSets,
                    itemBuilder: (context, index) =>
                        _buildSetCard(context, _sets[index], index),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSetCard(BuildContext context, RouteJson set, int index) {
    final colors = context.colors;
    final id = routeText(set['id']);
    final selected = id == _selectedId;
    final remote = set['remote'];
    final srsInert = _isXraySrsInert(set);
    final strategy = routeText(set['strategy'], 'proxy');
    final (stratFg, stratBg) = _strategyColors(context, strategy);
    final nodeIds = routeStrings(set['node_ids']);
    final ruleCount = set['rule_count'] as int? ?? 0;
    final enabled = set['enabled'] == true;
    final downloading = remote is RouteJson && remote['download_status'] == 'downloading';
    final nodeSubs = _subscriptions
        .where((sub) => routeText(sub['source_kind']) != 'custom')
        .toList(growable: false);
    final keywords = strategy == 'subscription'
        ? _keywordSummary(set['smart_include'], set['smart_exclude'])
        : '';

    final fill = selected
        ? Color.alphaBlend(
            colors.primary.withValues(alpha: context.isDark ? 0.16 : 0.09),
            colors.surfaceContainer,
          )
        : colors.surfaceContainerLow;
    final border = selected
        ? colors.primary.withValues(alpha: 0.7)
        : context.hairline;

    final card = Padding(
      key: srsInert ? null : ValueKey(id),
      padding: const EdgeInsets.only(bottom: 6),
      child: Opacity(
        opacity: srsInert ? 0.55 : 1.0,
        child: Material(
          color: fill,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
            side: BorderSide(color: border, width: selected ? 1.3 : 1),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _busy ? null : () => _choose(id),
            borderRadius: BorderRadius.circular(11),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(6, 7, 6, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      ReorderableDragStartListener(
                        index: index,
                        enabled: !_busy,
                        child: MouseRegion(
                          cursor: _busy ? MouseCursor.defer : SystemMouseCursors.grab,
                          child: Tooltip(
                            message: context.tr('拖动调整优先级', 'Drag to reorder'),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.drag_indicator_rounded,
                                    size: 15,
                                    color: colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    '${index + 1}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: colors.onSurfaceVariant,
                                      fontFeatures: numeric,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          routeText(set['name']),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                            color: selected ? colors.primary : colors.onSurface,
                          ),
                        ),
                      ),
                      if (downloading)
                        const Padding(
                          padding: EdgeInsets.only(right: 4),
                          child: Spinner(),
                        ),
                      SizedBox(
                        width: 38,
                        height: 24,
                        child: Transform.scale(
                          scale: 0.72,
                          child: Tooltip(
                            message: srsInert
                                ? context.tr('Xray 不支持自定义远程 .srs 规则集', 'Custom remote .srs sets are unsupported in Xray')
                                : (!enabled && ruleCount == 0)
                                    ? context.tr('空规则集不能启用', 'Empty rule set cannot be enabled')
                                    : context.tr('启用规则集', 'Enable rule set'),
                            child: Switch(
                              value: enabled,
                              onChanged: (_busy || srsInert || (!enabled && ruleCount == 0))
                                  ? null
                                  : (value) => _run(() async {
                                        await widget.request('rules_set_enabled', {
                                          'id': set['id'],
                                          'enabled': value,
                                        });
                                        if (mounted) await _reloadSets(reloadDetails: false);
                                      }),
                            ),
                          ),
                        ),
                      ),
                      MenuAnchor(
                        builder: (context, menuController, _) => IconButton(
                          tooltip: context.tr('规则集操作', 'Rule set actions'),
                          iconSize: 17,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                          onPressed: _busy
                              ? null
                              : () {
                                  if (menuController.isOpen) {
                                    menuController.close();
                                  } else {
                                    menuController.open();
                                  }
                                },
                          icon: Icon(Icons.more_vert_rounded, color: colors.onSurfaceVariant),
                        ),
                        menuChildren: [
                          if (strategy != 'block')
                            SubmenuButton(
                              menuChildren: [
                                for (final dns in const ['local', 'domestic', 'remote'])
                                  MenuItemButton(
                                    leadingIcon: Icon(
                                      set['dns_strategy'] == dns
                                          ? Icons.check_rounded
                                          : Icons.circle_outlined,
                                      size: 16,
                                    ),
                                    onPressed: () => _setDns(set, dns),
                                    child: Text(ruleDnsLabel(dns)),
                                  ),
                              ],
                              child: Text(context.tr('DNS 策略', 'DNS policy')),
                            ),
                          SubmenuButton(
                            menuChildren: [
                              for (final target in const ['proxy', 'direct', 'block'])
                                MenuItemButton(
                                  leadingIcon: Icon(
                                    strategy == target
                                        ? Icons.check_rounded
                                        : Icons.circle_outlined,
                                    size: 16,
                                  ),
                                  onPressed: () => _quickRoute(set, target),
                                  child: Text(ruleTargetLabel(target, wholeSet: true)),
                                ),
                              SubmenuButton(
                                leadingIcon: Icon(
                                  strategy == 'chain'
                                      ? Icons.check_rounded
                                      : Icons.circle_outlined,
                                  size: 16,
                                ),
                                menuChildren: _chains.isEmpty
                                    ? [
                                        MenuItemButton(
                                          onPressed: null,
                                          child: Text(context.tr('暂无代理链路', 'No proxy chains')),
                                        ),
                                      ]
                                    : [
                                        for (final chain in _chains)
                                          MenuItemButton(
                                            leadingIcon: Icon(
                                              strategy == 'chain' &&
                                                      set['chain_id'] == chain['id']
                                                  ? Icons.check_rounded
                                                  : Icons.circle_outlined,
                                              size: 16,
                                            ),
                                            onPressed: () => _quickRoute(
                                              set,
                                              'chain',
                                              chainId: routeText(chain['id']),
                                            ),
                                            child: Text(routeText(chain['name'])),
                                          ),
                                      ],
                                child: Text(context.tr('代理链路', 'Proxy chain')),
                              ),
                              SubmenuButton(
                                leadingIcon: Icon(
                                  strategy == 'subscription'
                                      ? Icons.check_rounded
                                      : Icons.circle_outlined,
                                  size: 16,
                                ),
                                menuChildren: nodeSubs.isEmpty
                                    ? [
                                        MenuItemButton(
                                          onPressed: null,
                                          child: Text(context.tr('暂无可用订阅', 'No subscriptions')),
                                        ),
                                      ]
                                    : [
                                        for (final sub in nodeSubs)
                                          MenuItemButton(
                                            leadingIcon: Icon(
                                              strategy == 'subscription' &&
                                                      set['subscription_id'] == sub['id']
                                                  ? Icons.check_rounded
                                                  : Icons.circle_outlined,
                                              size: 16,
                                            ),
                                            onPressed: () => _quickRoute(
                                              set,
                                              'subscription',
                                              subscriptionId: routeText(sub['id']),
                                            ),
                                            child: Text(
                                              routeText(sub['name']) +
                                                  (sub['enabled'] == true ? '' : ' · 已禁用'),
                                            ),
                                          ),
                                      ],
                                child: Text(context.tr('订阅', 'Subscription')),
                              ),
                              MenuItemButton(
                                onPressed: () => _editSet(set),
                                child: Text(context.tr('更多设置…', 'More options…')),
                              ),
                            ],
                            child: Text(context.tr('分流方式', 'Route strategy')),
                          ),
                          MenuItemButton(
                            onPressed: () => _editSet(set),
                            child: Text(context.tr('编辑规则集', 'Edit rule set')),
                          ),
                          MenuItemButton(
                            onPressed: index > 0 ? () => _moveSet(index, index - 1) : null,
                            child: Text(context.tr('提高优先级', 'Move up')),
                          ),
                          MenuItemButton(
                            onPressed:
                                index + 1 < _sets.length ? () => _moveSet(index, index + 1) : null,
                            child: Text(context.tr('降低优先级', 'Move down')),
                          ),
                          if (set['resettable'] == true)
                            MenuItemButton(
                              onPressed: () => _deleteOrReset(set, reset: true),
                              child: Text(context.tr('恢复出厂', 'Reset to factory')),
                            ),
                          if (remote != null)
                            MenuItemButton(
                              onPressed: () => _run(() => _geoSet(set) == null
                                  ? _refreshRemote(id)
                                  : _loadGeodata(true)),
                              child: Text(context.tr('更新远程规则', 'Update remote')),
                            ),
                          MenuItemButton(
                            style: MenuItemButton.styleFrom(foregroundColor: colors.error),
                            onPressed: downloading ? null : () => _deleteOrReset(set),
                            child: Text(context.tr('删除规则集', 'Delete rule set')),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Wrap(
                      spacing: 5,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _pill(
                          context,
                          ruleTargetLabel(strategy, wholeSet: true),
                          fg: stratFg,
                          bg: stratBg,
                        ),
                        if (nodeIds.length >= 2)
                          _pill(
                            context,
                            '${nodeIds.length} 个节点',
                            fg: colors.onSurfaceVariant,
                            bg: context.neutralPillBg,
                          ),
                        if (strategy == 'subscription')
                          _pill(
                            context,
                            [
                              textField(set['subscription_name']) ?? '已删除订阅',
                              if (keywords.isNotEmpty) keywords,
                            ].join(' '),
                            fg: textField(set['subscription_name']) == null
                                ? context.qualityRiskFg
                                : context.neutralPillFg,
                            bg: textField(set['subscription_name']) == null
                                ? context.qualityRiskBg
                                : context.neutralPillBg,
                          ),
                        if (set['builtin'] == true)
                          _pill(
                            context,
                            context.tr('内置', 'Built-in'),
                            fg: colors.onSurfaceVariant,
                            bg: context.neutralPillBg,
                          ),
                        Text(
                          '$ruleCount 条',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: colors.onSurfaceVariant,
                            fontFeatures: numeric,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (srsInert) {
      return Tooltip(
        key: ValueKey(id),
        message: context.tr('Xray 不支持自定义远程 .srs 规则集', 'Custom remote .srs sets are unsupported in Xray'),
        child: card,
      );
    }
    return card;
  }

  Widget _buildDetailPane(BuildContext context, RouteJson? selected) {
    final colors = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildDetailToolbar(context, selected),
        SizedBox(
          height: 2,
          child: (_busy || _detailsBusy) ? const LinearProgressIndicator() : null,
        ),
        const SizedBox(height: 8),
        Expanded(
          child: selected == null
              ? Panel(
                  child: Center(
                    child: Text(
                      context.tr('请先在左侧选择或新建规则集', 'Select or create a rule set on the left'),
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ),
                )
              : _geoSet(selected) case (final matcher, final key)
                  ? _geodataPanel(context, matcher, key)
                  : selected['remote'] case final RouteJson remote
                      ? _remotePane(context, selected, remote)
                      : _localPane(context, selected),
        ),
      ],
    );
  }

  Widget _buildDetailToolbar(BuildContext context, RouteJson? selected) {
    final colors = context.colors;
    final strategy = selected == null ? 'proxy' : routeText(selected['strategy'], 'proxy');
    final (stratFg, stratBg) = _strategyColors(context, strategy);
    final nodeIds = selected == null ? const <String>[] : routeStrings(selected['node_ids']);
    final keywords = selected != null && strategy == 'subscription'
        ? _keywordSummary(selected['smart_include'], selected['smart_exclude'])
        : '';
    final strategySummary = [
      ruleTargetLabel(strategy, wholeSet: true),
      if (nodeIds.length >= 2) '${nodeIds.length} 个节点',
      if (selected != null && strategy == 'subscription')
        textField(selected['subscription_name']) ?? '已删除订阅',
      if (keywords.isNotEmpty) keywords,
    ].join(' · ');
    final dns = selected == null ? null : textField(selected['dns_strategy']);
    final isRemote = selected?['remote'] != null;

    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  context.tr('分流方式', 'Route'),
                  style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant),
                ),
                _pill(
                  context,
                  strategySummary,
                  fg: stratFg,
                  bg: stratBg,
                  tooltip: selected == null
                      ? null
                      : context.tr('点击编辑规则集分流目标', 'Click to edit rule set route'),
                  onTap: _busy || selected == null ? null : () => _editSet(selected),
                ),
                if (selected != null && strategy != 'block' && dns != null)
                  _pill(
                    context,
                    ruleDnsLabel(dns),
                    fg: colors.onSurfaceVariant,
                    bg: context.neutralPillBg,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            child: TextField(
              key: ValueKey('rules-search-$_selectedId'),
              controller: _searchController,
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                hintText: isRemote
                    ? context.tr('搜索远程规则，按 Enter', 'Search remote rules, press Enter')
                    : context.tr('过滤规则…', 'Filter rules…'),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: context.tr('清空搜索', 'Clear'),
                        iconSize: 16,
                        onPressed: () {
                          _searchController.clear();
                          setState(() {
                            _query = '';
                            _offset = 0;
                          });
                          if (isRemote && _remoteParsed) unawaited(_run(_loadDetails));
                        },
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
              onChanged: (value) {
                if (isRemote) {
                  setState(() => _query = value);
                } else {
                  setState(() {
                    _query = value;
                    _offset = 0;
                  });
                }
              },
              onSubmitted: isRemote
                  ? (value) {
                      setState(() {
                        _query = value;
                        _offset = 0;
                      });
                      if (_remoteParsed) unawaited(_run(_loadDetails));
                    }
                  : null,
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
            onPressed: _busy || selected == null || isRemote
                ? null
                : () => _editRule(selected),
            icon: const Icon(Icons.add_rounded, size: 17),
            label: Text(context.tr('添加', 'Add')),
          ),
        ],
      ),
    );
  }

  Widget _geodataPanel(BuildContext context, String matcher, String key) {
    final file = _geodata[key];
    final info = file is RouteJson ? file : const <String, Object?>{};
    final present = info['present'] == true;
    final bytes = info['bytes'] as int?;
    final modified = info['modified_at'];
    final status = info.isEmpty
        ? context.tr('正在读取地理数据库状态…', 'Loading geodata status…')
        : present
            ? '已安装${bytes == null ? '' : ' · ${_fmtBytes(bytes)}'}'
            : context.tr('地理数据库未安装', 'Geodata file missing');
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(matcher, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text(
                      context.tr(
                        'Xray 模式下此内置规则集由本地 $key.dat 地理数据库匹配，无需下载 .srs。',
                        'In Xray mode this built-in set uses local $key.dat geodata.',
                      ),
                      style: TextStyle(fontSize: 12.5, color: context.colors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _run(() => _loadGeodata(true)),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(context.tr('更新数据库', 'Update database')),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(status, style: const TextStyle(fontSize: 12.5)),
          if (modified is int) ...[
            const SizedBox(height: 2),
            Text(
              '更新时间：${DateTime.fromMillisecondsSinceEpoch(modified * 1000).toLocal()}',
              style: TextStyle(fontSize: 12, color: context.colors.onSurfaceVariant),
            ),
          ],
        ],
      ),
    );
  }

  Widget _localPane(BuildContext context, RouteJson set) {
    final colors = context.colors;
    final query = _query.trim().toLowerCase();
    final filtered = query.isEmpty
        ? _items
        : _items.where((rule) {
            final type = routeText(rule['type']);
            final target = routeText(rule['target']);
            return routeText(rule['payload']).toLowerCase().contains(query) ||
                type.toLowerCase().contains(query) ||
                ruleTypeLabel(type).toLowerCase().contains(query) ||
                target.toLowerCase().contains(query) ||
                ruleTargetLabel(target).toLowerCase().contains(query) ||
                routeText(rule['node_name']).toLowerCase().contains(query) ||
                routeText(rule['chain_name']).toLowerCase().contains(query) ||
                routeText(rule['subscription_name']).toLowerCase().contains(query) ||
                routeStrings(rule['smart_include']).any((k) => k.toLowerCase().contains(query)) ||
                routeStrings(rule['smart_exclude']).any((k) => k.toLowerCase().contains(query));
          }).toList(growable: false);

    final total = filtered.length;
    final safeOffset = total == 0
        ? 0
        : (_offset >= total ? ((total - 1) ~/ _pageSize) * _pageSize : _offset);
    final pageItems = filtered.skip(safeOffset).take(_pageSize).toList(growable: false);
    final headerStyle = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      color: colors.onSurfaceVariant,
    );

    return Panel(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: colors.surfaceContainer.withValues(alpha: 0.65),
              border: Border(bottom: BorderSide(color: context.hairline)),
            ),
            child: Row(
              children: [
                SizedBox(width: 40, child: Text('#', style: headerStyle)),
                SizedBox(width: 108, child: Text(context.tr('类型', 'Type'), style: headerStyle)),
                Expanded(flex: 3, child: Text(context.tr('匹配内容', 'Payload'), style: headerStyle)),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: Text(context.tr('目标', 'Target'), style: headerStyle)),
                const SizedBox(width: 8),
                SizedBox(
                  width: 54,
                  child: Center(child: Text(context.tr('启用', 'Enabled'), style: headerStyle)),
                ),
                const SizedBox(width: 32),
              ],
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Text(
                      _detailsBusy
                          ? context.tr('正在加载规则…', 'Loading rules…')
                          : query.isEmpty
                              ? context.tr('还没有规则', 'No rules yet')
                              : context.tr('没有匹配的规则', 'No matching rules'),
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  )
                : ListView.separated(
                    itemCount: pageItems.length,
                    separatorBuilder: (_, __) => Divider(height: 1, color: context.hairline),
                    itemBuilder: (context, index) => _localRuleRow(context, set, pageItems[index]),
                  ),
          ),
          if (total > _pageSize || safeOffset > 0)
            _pager(
              context,
              total: total,
              offset: safeOffset,
              count: pageItems.length,
              onPage: (next) => setState(() => _offset = next),
            ),
        ],
      ),
    );
  }

  Widget _localRuleRow(BuildContext context, RouteJson set, RouteJson rule) {
    final colors = context.colors;
    final enabled = rule['enabled'] == true;
    final type = routeText(rule['type']);
    final target = routeText(rule['target'], 'proxy');
    final subMissing = target == 'subscription' && textField(rule['subscription_name']) == null;
    final (targetFg, targetBg) = subMissing
        ? (context.qualityRiskFg, context.qualityRiskBg)
        : _strategyColors(context, target);
    final extraName = textField(
      rule['node_name'] ??
          rule['chain_name'] ??
          rule['subscription_name'] ??
          (subMissing ? '已删除订阅' : null),
    );
    final keywords = target == 'subscription'
        ? _keywordSummary(rule['smart_include'], rule['smart_exclude'])
        : '';
    final targetText = [
      ruleTargetLabel(target),
      if (extraName != null) extraName,
      if (keywords.isNotEmpty) keywords,
    ].join(' · ');

    Future<void> showContext(Offset pos) async {
      final overlayBox = Overlay.of(context).context.findRenderObject() as RenderBox?;
      if (overlayBox == null || !overlayBox.hasSize) return;
      final action = await showMenu<String>(
        context: context,
        position: RelativeRect.fromRect(pos & Size.zero, Offset.zero & overlayBox.size),
        items: [
          PopupMenuItem(value: 'edit', child: Text(context.tr('编辑', 'Edit'))),
          PopupMenuItem(
            value: 'delete',
            child: Text(context.tr('删除', 'Delete'), style: TextStyle(color: colors.error)),
          ),
        ],
      );
      if (!context.mounted || action == null) return;
      if (action == 'edit') {
        unawaited(_editRule(set, rule));
      } else if (action == 'delete') {
        unawaited(_deleteRule(set, rule));
      }
    }

    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: InkWell(
        onTap: _busy ? null : () => _editRule(set, rule),
        onSecondaryTapDown: _busy ? null : (details) => unawaited(showContext(details.globalPosition)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          child: Row(
            children: [
              SizedBox(
                width: 40,
                child: Text(
                  '${rule['ord'] ?? ''}',
                  style: TextStyle(
                    fontSize: 12,
                    color: colors.onSurfaceVariant,
                    fontFeatures: numeric,
                  ),
                ),
              ),
              SizedBox(
                width: 108,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      ruleTypeLabel(type),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
              Expanded(
                flex: 3,
                child: Text(
                  routeText(rule['payload']),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: _pill(
                    context,
                    targetText,
                    fg: targetFg,
                    bg: targetBg,
                    tooltip: subMissing
                        ? context.tr('原订阅已删除，将回退默认代理', 'Source subscription deleted')
                        : targetText,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 54,
                height: 26,
                child: Center(
                  child: Transform.scale(
                    scale: 0.76,
                    child: Switch(
                      value: enabled,
                      onChanged: _busy
                          ? null
                          : (value) => _run(() async {
                                await widget.request('rules_set_item_enabled', {
                                  'id': rule['id'],
                                  'set_id': set['id'],
                                  'enabled': value,
                                });
                                if (mounted) await _reloadSets();
                              }),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 32,
                height: 28,
                child: PopupMenuButton<String>(
                  enabled: !_busy,
                  tooltip: context.tr('规则操作', 'Rule actions'),
                  padding: EdgeInsets.zero,
                  iconSize: 17,
                  icon: Icon(Icons.more_vert_rounded, color: colors.onSurfaceVariant),
                  onSelected: (action) {
                    if (action == 'edit') {
                      unawaited(_editRule(set, rule));
                    } else if (action == 'delete') {
                      unawaited(_deleteRule(set, rule));
                    }
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem(value: 'edit', child: Text(context.tr('编辑', 'Edit'))),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(context.tr('删除', 'Delete'), style: TextStyle(color: colors.error)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _remotePane(BuildContext context, RouteJson set, RouteJson remote) {
    final colors = context.colors;
    final localPath = textField(remote['local_path']);
    final canRead = localPath != null;
    final statusCode = routeText(remote['download_status']);
    final statusLabel = switch (statusCode) {
      'ready' => context.tr('缓存已就绪', 'Cache ready'),
      'downloading' => context.tr('正在下载…', 'Downloading…'),
      'error' => context.tr('上次下载失败', 'Download failed'),
      _ => context.tr('等待下载', 'Pending download'),
    };
    final downloadError = textField(remote['download_error']);
    final updated = remote['last_update'];
    final page = _remotePage;
    final items = page == null ? const <RouteJson>[] : routeRows(page['items']);
    final total = page?['total'] as int? ?? 0;
    final remoteCount = set['rule_count'] as int? ?? remote['rule_count'] as int? ?? 0;
    final headerStyle = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      color: colors.onSurfaceVariant,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Panel(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _pill(
                    context,
                    statusLabel,
                    fg: statusCode == 'ready'
                        ? context.qualityGoodFg
                        : statusCode == 'error'
                            ? context.qualityRiskFg
                            : context.qualityWarnFg,
                    bg: statusCode == 'ready'
                        ? context.qualityGoodBg
                        : statusCode == 'error'
                            ? context.qualityRiskBg
                            : context.qualityWarnBg,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '$remoteCount 条规则',
                    style: TextStyle(
                      fontSize: 12.5,
                      color: colors.onSurfaceVariant,
                      fontFeatures: numeric,
                    ),
                  ),
                  if (updated is int) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '更新于 ${DateTime.fromMillisecondsSinceEpoch(updated * 1000).toLocal()}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                      ),
                    ),
                  ] else
                    const Spacer(),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : () => _run(() => _refreshRemote(routeText(set['id']))),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(context.tr('立即更新', 'Update now')),
                  ),
                ],
              ),
              if (downloadError != null && statusCode == 'error') ...[
                const SizedBox(height: 6),
                Text(downloadError, style: TextStyle(fontSize: 12, color: colors.error)),
              ],
              if (localPath != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      context.tr('缓存文件：', 'Cache file: '),
                      style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                    ),
                    Expanded(
                      child: Text(
                        localPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                    ),
                    if (!_remoteParsed) ...[
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        onPressed: _busy
                            ? null
                            : () {
                                setState(() => _remoteParsed = true);
                                unawaited(_run(_loadDetails));
                              },
                        child: Text(context.tr('解析并查看规则', 'Parse & view')),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        ),
        if (canRead && _remoteParsed) ...[
          const SizedBox(height: 10),
          Expanded(
            child: Panel(
              padding: EdgeInsets.zero,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer.withValues(alpha: 0.65),
                      border: Border(bottom: BorderSide(color: context.hairline)),
                    ),
                    child: Row(
                      children: [
                        SizedBox(width: 48, child: Text('#', style: headerStyle)),
                        SizedBox(width: 112, child: Text(context.tr('类型', 'Type'), style: headerStyle)),
                        Expanded(child: Text(context.tr('匹配条件', 'Condition'), style: headerStyle)),
                        const SizedBox(width: 28),
                      ],
                    ),
                  ),
                  Expanded(
                    child: items.isEmpty
                        ? Center(
                            child: Text(
                              _detailsBusy
                                  ? context.tr('正在解析规则…', 'Parsing rules…')
                                  : context.tr('没有匹配的规则', 'No matching rules'),
                              style: TextStyle(color: colors.onSurfaceVariant),
                            ),
                          )
                        : ListView.separated(
                            itemCount: items.length,
                            separatorBuilder: (_, __) => Divider(height: 1, color: context.hairline),
                            itemBuilder: (context, index) {
                              final item = items[index];
                              return InkWell(
                                onTap: () => _showRemoteItem(item),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  child: Row(
                                    children: [
                                      SizedBox(
                                        width: 48,
                                        child: Text(
                                          '${item['index'] ?? (_offset + index + 1)}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: colors.onSurfaceVariant,
                                            fontFeatures: numeric,
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        width: 112,
                                        child: Align(
                                          alignment: AlignmentDirectional.centerStart,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: colors.surfaceContainerHigh,
                                              borderRadius: BorderRadius.circular(5),
                                            ),
                                            child: Text(
                                              ruleTypeLabel(routeText(item['kind'])),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: colors.onSurfaceVariant,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        child: Text(
                                          routeText(item['summary']),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 12.5),
                                        ),
                                      ),
                                      Icon(
                                        Icons.code_rounded,
                                        size: 16,
                                        color: colors.onSurfaceVariant,
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                  if (page != null && (total > _pageSize || _offset > 0))
                    _pager(
                      context,
                      total: total,
                      offset: _offset,
                      count: items.length,
                      onPage: (next) {
                        setState(() => _offset = next);
                        unawaited(_run(_loadDetails));
                      },
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _pager(
    BuildContext context, {
    required int total,
    required int offset,
    required int count,
    required ValueChanged<int> onPage,
  }) {
    final start = count == 0 ? 0 : offset + 1;
    final end = offset + count;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.hairline)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Text(
            '$start–$end / $total',
            style: TextStyle(
              fontSize: 12,
              color: context.colors.onSurfaceVariant,
              fontFeatures: numeric,
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: context.tr('上一页', 'Previous page'),
            onPressed: _busy || _detailsBusy || offset == 0
                ? null
                : () => onPage((offset - _pageSize).clamp(0, total)),
            icon: const Icon(Icons.chevron_left_rounded),
          ),
          IconButton(
            tooltip: context.tr('下一页', 'Next page'),
            onPressed: _busy || _detailsBusy || offset + _pageSize >= total
                ? null
                : () => onPage(offset + _pageSize),
            icon: const Icon(Icons.chevron_right_rounded),
          ),
        ],
      ),
    );
  }

  String _fmtBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).round().clamp(1, 1 << 30)} KB';
  }

  void _showRemoteItem(RouteJson item) {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(routeText(item['kind'], '规则详情')),
        content: SizedBox(
          width: 580,
          child: SingleChildScrollView(
            child: SelectableText([
              routeText(item['raw']),
              if (item['raw_truncated'] == true) '显示内容已截断',
            ].join('\n')),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}
