import 'package:flutter/material.dart';

import '_rule_chain_controls.dart';
import '_rule_settings_editors.dart';
import 'backend.dart';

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
  List<RouteJson> _sets = [];
  List<RouteJson> _items = [];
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
    if (!_mihomo) _run(_reloadSets);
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
      if (!_mihomo && !_busy) _run(_reloadSets);
    }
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
    _offset = 0;
  }

  Future<void> _reloadSets({String? selectId, bool reloadDetails = true}) async {
    final data = routeRows(await widget.request('rules_list', {}));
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
    _run(_loadDetails);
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
    _run(() async {
      final ids = _sets.map((set) => routeText(set['id'])).toList();
      ids.insert(next, ids.removeAt(index));
      final result = routeRows(await widget.request('rules_reorder', {'ids': ids}));
      if (mounted) setState(() => _sets = result);
    });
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

  @override
  Widget build(BuildContext context) {
    if (_mihomo) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: ListTile(
          leading: Icon(Icons.info_outline),
          title: Text('Mihomo 策略组'),
          subtitle: Text('Mihomo 的规则由配置管理，运行后可在概览的策略组选择出口。'),
        ),
      );
    }
    final selected = _selected;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_error case final error?) RouteSettingsError(error),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('规则集', style: Theme.of(context).textTheme.titleLarge),
            FilledButton.tonalIcon(
              onPressed: _busy ? null : () => _editSet(),
              icon: const Icon(Icons.add),
              label: const Text('新建规则集'),
            ),
            IconButton(
              tooltip: '刷新规则集',
              onPressed: _busy ? null : () => _run(_reloadSets),
              icon: const Icon(Icons.refresh),
            ),
            TextButton(
              onPressed: _busy ? null : () => _deleteOrReset(null, reset: true),
              child: const Text('恢复全部内置规则集'),
            ),
            SizedBox(
              width: 154,
              child: DropdownButtonFormField<String>(
                key: ValueKey(_routeFinal),
                initialValue: _routeFinal,
                decoration: const InputDecoration(labelText: '未匹配流量'),
                items: const [
                  DropdownMenuItem(value: 'proxy', child: Text('代理')),
                  DropdownMenuItem(value: 'direct', child: Text('直连')),
                  DropdownMenuItem(value: 'block', child: Text('拦截')),
                ],
                onChanged: _busy ? null : _changeFinal,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (!_busy && _sets.isEmpty)
          const ListTile(title: Text('还没有规则集')),
        for (final (index, set) in _sets.indexed) _setTile(set, index),
        if (selected != null) ...[
          const Divider(height: 28),
          _detailHeader(selected),
          if (_detailsBusy) const LinearProgressIndicator(),
          if (_geoSet(selected) case (final matcher, final key))
            _geodataPanel(matcher, key)
          else if (selected['remote'] case final RouteJson remote)
            ..._remoteDetails(selected, remote)
          else
            ..._localDetails(selected),
        ],
      ],
    );
  }

  Widget _setTile(RouteJson set, int index) => Card(
    child: ListTile(
      selected: set['id'] == _selectedId,
      leading: Icon(set['remote'] == null ? Icons.rule : Icons.cloud_outlined),
      title: Text(routeText(set['name'])),
      subtitle: Text([
        set['remote'] == null ? '本地' : '远程',
        ruleTargetLabel(routeText(set['strategy']), wholeSet: true),
        if (set['strategy'] == 'subscription')
          [
            textField(set['subscription_name']) ?? '已删除订阅',
            ...[
              ...routeStrings(set['smart_include']).map((k) => '+$k'),
              ...routeStrings(set['smart_exclude']).map((k) => '-$k'),
            ],
          ].join(' '),
        if (set['strategy'] != 'block') ruleDnsLabel(routeText(set['dns_strategy'])),
        if (set['rule_count'] case final int count) '$count 条',
      ].join(' · ')),
      onTap: _busy ? null : () => _choose(routeText(set['id'])),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: '启用规则集',
            child: Switch(
              value: set['enabled'] == true,
              onChanged: _busy ? null : (enabled) => _run(() async {
                await widget.request('rules_set_enabled', {
                  'id': set['id'],
                  'enabled': enabled,
                });
                if (mounted) await _reloadSets(reloadDetails: false);
              }),
            ),
          ),
          PopupMenuButton<String>(
            enabled: !_busy,
            tooltip: '规则集操作',
            itemBuilder: (context) => [
              const PopupMenuItem(value: 'edit', child: Text('编辑规则集')),
              PopupMenuItem(value: 'up', enabled: index > 0, child: const Text('提高优先级')),
              PopupMenuItem(value: 'down', enabled: index + 1 < _sets.length, child: const Text('降低优先级')),
              if (set['remote'] != null)
                const PopupMenuItem(value: 'refresh', child: Text('更新远程规则')),
              if (set['strategy'] != 'block')
                for (final dns in const ['local', 'domestic', 'remote'])
                  PopupMenuItem(
                    value: 'dns:$dns',
                    enabled: dns != set['dns_strategy'],
                    child: Text(ruleDnsLabel(dns)),
                  ),
              if (set['resettable'] == true)
                const PopupMenuItem(value: 'reset', child: Text('恢复出厂')),
              if (set['ownership'] == 'user')
                const PopupMenuItem(value: 'delete', child: Text('删除规则集')),
            ],
            onSelected: (action) {
              switch (action) {
                case 'edit':
                  _editSet(set);
                case 'up':
                  _moveSet(index, index - 1);
                case 'down':
                  _moveSet(index, index + 1);
                case 'refresh':
                  _run(() => _geoSet(set) == null
                      ? _refreshRemote(routeText(set['id']))
                      : _loadGeodata(true));
                case 'reset':
                  _deleteOrReset(set, reset: true);
                case 'delete':
                  _deleteOrReset(set);
                default:
                  if (action.startsWith('dns:')) {
                    _setDns(set, action.substring(4));
                  }
              }
            },
          ),
        ],
      ),
    ),
  );

  Widget _detailHeader(RouteJson set) => Row(
    children: [
      Expanded(
        child: Text(routeText(set['name']), style: Theme.of(context).textTheme.titleLarge),
      ),
      if (set['remote'] == null)
        FilledButton.tonalIcon(
          onPressed: _busy ? null : () => _editRule(set),
          icon: const Icon(Icons.add),
          label: const Text('添加规则'),
        ),
    ],
  );

  Widget _geodataPanel(String matcher, String key) {
    final file = _geodata[key];
    final info = file is RouteJson ? file : const <String, Object?>{};
    final status = info.isEmpty ? '读取中' : info['present'] == true
        ? '已安装 · ${info['bytes']} 字节'
        : '地理数据库未安装';
    final modified = info['modified_at'];
    return ListTile(
      title: Text(matcher),
      subtitle: Text([
        status,
        if (modified is int)
          DateTime.fromMillisecondsSinceEpoch(modified * 1000).toLocal().toString(),
      ].join('\n')),
      trailing: OutlinedButton(
        onPressed: _busy ? null : () => _run(() => _loadGeodata(true)),
        child: const Text('更新数据库'),
      ),
    );
  }

  List<Widget> _localDetails(RouteJson set) {
    final query = _query.trim().toLowerCase();
    final filtered = _items.where((rule) =>
      routeText(rule['payload']).toLowerCase().contains(query)
    ).toList(growable: false);
    return [
      TextField(
        key: ValueKey('local-$_selectedId'),
        decoration: const InputDecoration(
          prefixIcon: Icon(Icons.search),
          labelText: '搜索规则匹配内容',
        ),
        onChanged: (query) => setState(() => _query = query),
      ),
      if (!_detailsBusy && filtered.isEmpty)
        ListTile(title: Text(query.isEmpty ? '还没有规则' : '没有结果')),
      for (final rule in filtered.skip(_offset).take(_pageSize))
        ListTile(
          dense: true,
          title: Text(routeText(rule['payload'])),
          subtitle: Text([
            ruleTypeLabel(routeText(rule['type'])),
            ruleTargetLabel(routeText(rule['target'])),
            if (textField(rule['node_name'] ?? rule['chain_name'] ?? rule['subscription_name'])
                case final name?)
              name,
            if (rule['target'] == 'subscription' &&
                (routeStrings(rule['smart_include']).isNotEmpty ||
                    routeStrings(rule['smart_exclude']).isNotEmpty))
              [
                ...routeStrings(rule['smart_include']).map((k) => '+$k'),
                ...routeStrings(rule['smart_exclude']).map((k) => '-$k'),
              ].join(' '),
          ].join(' · ')),
          onTap: _busy ? null : () => _editRule(set, rule),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: '启用规则',
                child: Switch(
                  value: rule['enabled'] == true,
                  onChanged: _busy ? null : (enabled) => _run(() async {
                    await widget.request('rules_set_item_enabled', {
                      'id': rule['id'],
                      'set_id': set['id'],
                      'enabled': enabled,
                    });
                    if (mounted) await _reloadSets();
                  }),
                ),
              ),
              IconButton(
                tooltip: '删除规则',
                onPressed: _busy ? null : () => _deleteRule(set, rule),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
        ),
      if (filtered.length > _pageSize || _offset > 0)
        _pager(filtered.length, (offset) => setState(() => _offset = offset)),
    ];
  }

  List<Widget> _remoteDetails(RouteJson set, RouteJson remote) {
    final canRead = textField(remote['local_path']) != null;
    final status = switch (remote['download_status']) {
      'ready' => '缓存已就绪',
      'downloading' => '正在下载',
      'error' => '上次下载失败',
      _ => '等待下载',
    };
    final updated = remote['last_update'];
    final page = _remotePage;
    final items = page == null ? const <RouteJson>[] : routeRows(page['items']);
    final total = page?['total'] as int? ?? 0;
    return [
      ListTile(
        title: Text(status),
        subtitle: updated is int ? Text(
          '更新时间　${DateTime.fromMillisecondsSinceEpoch(updated * 1000).toLocal()}',
        ) : null,
        trailing: OutlinedButton(
          onPressed: _busy ? null : () => _run(() => _refreshRemote(routeText(set['id']))),
          child: const Text('立即更新'),
        ),
      ),
      if (canRead && !_remoteParsed)
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            onPressed: _busy ? null : () {
              setState(() => _remoteParsed = true);
              _run(_loadDetails);
            },
            child: const Text('查看缓存中的规则'),
          ),
        ),
      if (canRead && _remoteParsed) ...[
        TextField(
          key: ValueKey('remote-$_selectedId'),
          decoration: const InputDecoration(
            prefixIcon: Icon(Icons.search),
            labelText: '搜索远程规则，按 Enter 查看',
          ),
          onSubmitted: (query) {
            setState(() {
              _query = query;
              _offset = 0;
            });
            _run(_loadDetails);
          },
        ),
        if (page != null && items.isEmpty && !_detailsBusy)
          const ListTile(title: Text('没有结果')),
        for (final item in items)
          ListTile(
            dense: true,
            title: Text(routeText(item['summary'])),
            subtitle: Text(routeText(item['kind'])),
            trailing: const Icon(Icons.code),
            onTap: () => _showRemoteItem(item),
          ),
        if (page != null && (total > _pageSize || _offset > 0))
          _pager(total, (offset) {
            setState(() => _offset = offset);
            _run(_loadDetails);
          }),
      ],
    ];
  }

  Widget _pager(int total, ValueChanged<int> onPage) => Row(
    mainAxisAlignment: MainAxisAlignment.end,
    children: [
      IconButton(
        tooltip: '上一页',
        onPressed: _busy || _detailsBusy || _offset == 0
            ? null : () => onPage(_offset - _pageSize),
        icon: const Icon(Icons.chevron_left),
      ),
      Text('第 ${_offset ~/ _pageSize + 1} 页 · $total 条'),
      IconButton(
        tooltip: '下一页',
        onPressed: _busy || _detailsBusy || _offset + _pageSize >= total
            ? null : () => onPage(_offset + _pageSize),
        icon: const Icon(Icons.chevron_right),
      ),
    ],
  );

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
