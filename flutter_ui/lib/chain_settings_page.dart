import 'package:flutter/material.dart';

import '_rule_chain_controls.dart';
import 'backend.dart';

class ChainSettingsPage extends StatefulWidget {
  const ChainSettingsPage({
    super.key,
    required this.settings,
    required this.request,
  });

  final Map<String, Object?> settings;
  final RouteSettingsRequest request;

  @override
  State<ChainSettingsPage> createState() => _ChainSettingsPageState();
}

class _ChainSettingsPageState extends State<ChainSettingsPage> {
  List<RouteJson> _pools = [];
  List<RouteJson> _chains = [];
  List<RouteJson> _nodes = [];
  RouteJson _usage = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final data = responseObject(await widget.request('chain_list', {}));
      if (!mounted) return;
      final pools = routeRows(data['pools']);
      final chains = routeRows(data['chains']);
      final usage = responseObject(data['usage']);
      final nodes = routeRows(await widget.request('nodes', {}));
      if (!mounted) return;
      setState(() {
        _pools = pools;
        _chains = chains;
        _usage = usage;
        _nodes = nodes;
      });
    } catch (error) {
      if (mounted) setState(() => _error = routeOperationError(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _editPool([RouteJson? pool]) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) =>
          _PoolEditor(pool: pool, nodes: _nodes, request: widget.request),
    );
    if (mounted && saved == true) await _reload();
  }

  Future<void> _editChain([RouteJson? chain]) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _ChainEditor(
        chain: chain,
        nodes: _nodes,
        pools: _pools,
        request: widget.request,
      ),
    );
    if (mounted && saved == true) await _reload();
  }

  Future<void> _delete(RouteJson item, {required bool pool}) async {
    final label = pool ? '节点池' : '链路';
    final id = routeText(item['id']);
    if (!await confirmRouteChange(
      context,
      '删除$label',
      '确定删除$label「${item['name']}」？',
    ) || !mounted) {
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await widget.request(pool ? 'chain_delete_pool' : 'chain_delete_chain', {
        'id': id,
      });
      if (mounted) await _reload();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = routeOperationError(error);
      });
    }
  }

  String _describePool(RouteJson pool) {
    final mode = responseObject(pool['mode']);
    final members = _poolMembers(mode, _nodes);
    final label = mode['mode'] == 'explicit' ? '指定节点' : '关键字筛选';
    final inUse = _chains.where((chain) => routeRows(chain['hops']).any(
      (hop) => hop['kind'] == 'pool' && hop['pool_id'] == pool['id'],
    )).length;
    final names = members.take(3).map((row) => routeText(row['name'])).join('、');
    return '$label · ${members.length} 个可用节点'
        '${names.isEmpty ? '' : ' · $names'}'
        '${inUse == 0 ? '' : ' · $inUse 条链路引用'}';
  }

  void _diagnose(RouteJson chain) {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _ChainDiagnosis(
        chain: chain,
        request: widget.request,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final singBox = routeText(widget.settings['core_type'], 'singbox') == 'singbox';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (!singBox)
          const ListTile(
            leading: Icon(Icons.info_outline),
            title: Text('代理链由 sing-box 内核提供'),
            subtitle: Text('可管理已保存的配置，启动 sing-box 后可应用和诊断。'),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_error case final error?) RouteSettingsError(error),
        _SectionHeading(
          title: '节点池',
          action: '新建节点池',
          onAdd: _loading ? null : () => _editPool(),
          onRefresh: _loading ? null : _reload,
        ),
        if (!_loading && _pools.isEmpty)
          const ListTile(title: Text('还没有节点池')),
        for (final pool in _pools)
          Card(
            child: ListTile(
              leading: const Icon(Icons.layers_outlined),
              title: Text(routeText(pool['name'])),
              subtitle: Text(_describePool(pool)),
              trailing: PopupMenuButton<String>(
                enabled: !_loading,
                tooltip: '节点池操作',
                itemBuilder: (context) => [
                  const PopupMenuItem(value: 'edit', child: Text('编辑')),
                  PopupMenuItem(
                    value: 'delete',
                    enabled: !_chains.any((chain) => routeRows(chain['hops']).any(
                      (hop) => hop['kind'] == 'pool' && hop['pool_id'] == pool['id'],
                    )),
                    child: const Text('删除'),
                  ),
                ],
                onSelected: (action) async {
                  if (action == 'edit') {
                    await _editPool(pool);
                  } else {
                    await _delete(pool, pool: true);
                  }
                },
              ),
            ),
          ),
        const SizedBox(height: 16),
        _SectionHeading(
          title: '代理链路',
          action: '新建链路',
          onAdd: _loading ? null : () => _editChain(),
        ),
        if (!_loading && _chains.isEmpty)
          const ListTile(title: Text('还没有代理链路')),
        for (final chain in _chains)
          _chainCard(chain, singBox),
      ],
    );
  }

  Widget _chainCard(RouteJson chain, bool singBox) {
    final hops = routeRows(chain['hops']);
    final labels = hops.map((hop) => _hopLabel(hop, _nodes, _pools)).join(' → ');
    final usedBy = routeStrings(_usage[chain['id']]);
    return Card(
      child: ListTile(
        leading: const Icon(Icons.route_outlined),
        title: Text(routeText(chain['name'])),
        subtitle: Text([
          '客户端 → $labels → 互联网',
          if (usedBy.isNotEmpty) '规则集引用　${usedBy.join('、')}',
        ].join('\n')),
        trailing: PopupMenuButton<String>(
          enabled: !_loading,
          tooltip: '链路操作',
          itemBuilder: (context) => [
            const PopupMenuItem(value: 'edit', child: Text('编辑')),
            PopupMenuItem(
              value: 'diagnose',
              enabled: singBox,
              child: const Text('诊断'),
            ),
            PopupMenuItem(
              value: 'delete',
              enabled: usedBy.isEmpty,
              child: const Text('删除'),
            ),
          ],
          onSelected: (action) async {
            switch (action) {
              case 'edit':
                await _editChain(chain);
              case 'diagnose':
                _diagnose(chain);
              case 'delete':
                await _delete(chain, pool: false);
            }
          },
        ),
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({
    required this.title,
    required this.action,
    this.onAdd,
    this.onRefresh,
  });

  final String title;
  final String action;
  final VoidCallback? onAdd;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      children: [
        Expanded(child: Text(title, style: Theme.of(context).textTheme.titleLarge)),
        if (onRefresh != null)
          IconButton(
            onPressed: onRefresh,
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
          ),
        FilledButton.tonalIcon(
          onPressed: onAdd,
          icon: const Icon(Icons.add),
          label: Text(action),
        ),
      ],
    ),
  );
}

List<RouteJson> _poolMembers(RouteJson mode, List<RouteJson> nodes) {
  if (mode['mode'] == 'explicit') {
    final ids = routeStrings(mode['node_ids']).toSet();
    return nodes.where((node) => ids.contains(node['id'])).toList();
  }
  final include = routeStrings(mode['include']).map((s) => s.toLowerCase()).toList();
  final exclude = routeStrings(mode['exclude']).map((s) => s.toLowerCase()).toList();
  return nodes.where((node) {
    final name = routeText(node['name']).toLowerCase();
    return (include.isEmpty || include.any(name.contains)) &&
        !exclude.any(name.contains);
  }).toList();
}

class _PoolEditor extends StatefulWidget {
  const _PoolEditor({this.pool, required this.nodes, required this.request});

  final RouteJson? pool;
  final List<RouteJson> nodes;
  final RouteSettingsRequest request;

  @override
  State<_PoolEditor> createState() => _PoolEditorState();
}

class _PoolEditorState extends State<_PoolEditor> {
  late final RouteJson _previous;
  late String _name;
  late String _mode;
  late Set<String> _nodeIds;
  late String _include;
  late String _exclude;
  String _search = '';

  @override
  void initState() {
    super.initState();
    _previous = widget.pool == null ? {} : responseObject(widget.pool!['mode']);
    _name = routeText(widget.pool?['name']);
    _mode = routeText(_previous['mode'], 'explicit');
    _nodeIds = routeStrings(_previous['node_ids']).toSet();
    _include = routeStrings(_previous['include']).join(' ');
    _exclude = routeStrings(_previous['exclude']).join(' ');
  }

  RouteJson get _poolMode => _mode == 'explicit'
      ? {'mode': 'explicit', 'node_ids': _nodeIds.toList()}
      : {
          'mode': 'keyword',
          'include': routeKeywords(_include),
          'exclude': routeKeywords(_exclude),
        };

  Future<void> _save() async {
    if (_name.trim().isEmpty) throw const FormatException('请输入节点池名称。');
    if (_mode == 'explicit' && _nodeIds.isEmpty) {
      throw const FormatException('请至少选择一个节点。');
    }
    if (_mode == 'keyword') {
      final include = routeKeywords(_include.toLowerCase()).toSet();
      final exclude = routeKeywords(_exclude.toLowerCase()).toSet();
      final overlap = include.intersection(exclude);
      if (overlap.isNotEmpty) {
        throw FormatException('白名单与黑名单有重复关键字　${overlap.join('、')}');
      }
    }
    await widget.request('chain_save_pool', {
      'id': widget.pool?['id'],
      'name': _name.trim(),
      'mode': _poolMode,
    });
  }

  @override
  Widget build(BuildContext context) => RouteActionDialog(
    title: widget.pool == null ? '新建节点池' : '编辑节点池',
    onSave: _save,
    content: (context) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          initialValue: _name,
          autofocus: true,
          maxLength: 64,
          decoration: const InputDecoration(labelText: '节点池名称'),
          onChanged: (value) => _name = value,
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'explicit', label: Text('指定节点')),
              ButtonSegment(value: 'keyword', label: Text('关键字筛选')),
            ],
            selected: {_mode},
            onSelectionChanged: (next) => setState(() => _mode = next.single),
          ),
        ),
        if (_mode == 'explicit') ...[
          TextFormField(
            initialValue: _search,
            decoration: const InputDecoration(labelText: '搜索节点'),
            onChanged: (value) => setState(() => _search = value.toLowerCase()),
          ),
          if (_nodeIds.any((id) => !widget.nodes.any((row) => row['id'] == id)))
            Wrap(
              spacing: 6,
              children: [
                for (final id in _nodeIds)
                  if (!widget.nodes.any((row) => row['id'] == id))
                    InputChip(
                      label: Text('$id（不可用）'),
                      onDeleted: () => setState(() => _nodeIds.remove(id)),
                    ),
              ],
            ),
          SizedBox(height: 220, child: _nodeList()),
          Text('已选 ${_nodeIds.length} 个节点'),
        ] else ...[
          TextFormField(
            initialValue: _include,
            decoration: const InputDecoration(labelText: '白名单关键字（空白分隔）'),
            onChanged: (value) => setState(() => _include = value),
          ),
          TextFormField(
            initialValue: _exclude,
            decoration: const InputDecoration(labelText: '黑名单关键字（空白分隔）'),
            onChanged: (value) => setState(() => _exclude = value),
          ),
          const SizedBox(height: 12),
          _poolPreview(_poolMembers(_poolMode, widget.nodes)),
        ],
      ],
    ),
  );

  Widget _nodeList() {
    final filtered = widget.nodes.where((row) =>
      '${row['name']} ${row['subscription_name']}'.toLowerCase().contains(_search)
    ).toList();
    if (filtered.isEmpty) return const Center(child: Text('没有匹配节点'));
    return ListView.builder(
      itemCount: filtered.length,
      itemBuilder: (context, index) {
        final row = filtered[index];
        final id = routeText(row['id']);
        return CheckboxListTile(
          dense: true,
          value: _nodeIds.contains(id),
          title: Text(routeText(row['name'])),
          subtitle: Text(routeText(row['subscription_name'])),
          onChanged: (checked) => setState(() {
            if (checked == true) {
              _nodeIds.add(id);
            } else {
              _nodeIds.remove(id);
            }
          }),
        );
      },
    );
  }

  Widget _poolPreview(List<RouteJson> members) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('匹配 ${members.length} 个节点'),
      if (members.isNotEmpty)
        Text(members.take(8).map((row) => routeText(row['name'])).join('、')),
    ],
  );
}

String _hopId(RouteJson hop) =>
    routeText(hop[hop['kind'] == 'pool' ? 'pool_id' : 'node_id']);

String _hopLabel(RouteJson hop, List<RouteJson> nodes, List<RouteJson> pools) =>
    routeRowName(hop['kind'] == 'pool' ? pools : nodes, _hopId(hop));

class _ChainEditor extends StatefulWidget {
  const _ChainEditor({
    this.chain,
    required this.nodes,
    required this.pools,
    required this.request,
  });

  final RouteJson? chain;
  final List<RouteJson> nodes;
  final List<RouteJson> pools;
  final RouteSettingsRequest request;

  @override
  State<_ChainEditor> createState() => _ChainEditorState();
}

class _ChainEditorState extends State<_ChainEditor> {
  late String _name;
  late final List<RouteJson> _hops;

  @override
  void initState() {
    super.initState();
    _name = routeText(widget.chain?['name']);
    _hops = widget.chain == null ? [] : routeRows(widget.chain!['hops']).toList();
  }

  Future<void> _addHop({required bool pool}) async {
    final kind = pool ? 'pool' : 'node';
    final used = _hops.where((hop) => hop['kind'] == kind).map(_hopId).toSet();
    final candidates = (pool ? widget.pools : widget.nodes)
        .where((item) => !used.contains(item['id']))
        .toList();
    final chosen = await pickRouteRow(
      context, pool ? '选择节点池' : '选择节点', candidates,
    );
    if (!mounted || chosen == null) return;
    setState(() => _hops.add({
      'kind': kind,
      pool ? 'pool_id' : 'node_id': chosen['id'],
    }));
  }

  void _move(int index, int next) {
    setState(() {
      final hop = _hops.removeAt(index);
      _hops.insert(next, hop);
    });
  }

  Future<void> _save() async {
    if (_name.trim().isEmpty) throw const FormatException('请输入链路名称。');
    if (_hops.length < 2) throw const FormatException('链路至少需要两跳。');
    await widget.request('chain_save_chain', {
      'id': widget.chain?['id'],
      'name': _name.trim(),
      'hops': _hops,
    });
  }

  @override
  Widget build(BuildContext context) => RouteActionDialog(
    title: widget.chain == null ? '新建链路' : '编辑链路',
    onSave: _save,
    content: (context) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          initialValue: _name,
          maxLength: 64,
          autofocus: true,
          decoration: const InputDecoration(labelText: '链路名称'),
          onChanged: (value) => _name = value,
        ),
        const ListTile(
          leading: Icon(Icons.computer_outlined),
          title: Text('客户端'),
          subtitle: Text('流量按下方顺序经过各跳'),
          dense: true,
        ),
        for (final (index, hop) in _hops.indexed)
          ListTile(
            dense: true,
            leading: CircleAvatar(child: Text('${index + 1}')),
            title: Text(_hopLabel(hop, widget.nodes, widget.pools)),
            subtitle: Text(hop['kind'] == 'pool' ? '节点池' : '节点'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '上移',
                  onPressed: index == 0 ? null : () => _move(index, index - 1),
                  icon: const Icon(Icons.keyboard_arrow_up),
                ),
                IconButton(
                  tooltip: '下移',
                  onPressed: index + 1 == _hops.length ? null : () => _move(index, index + 1),
                  icon: const Icon(Icons.keyboard_arrow_down),
                ),
                IconButton(
                  tooltip: '移除跳点',
                  onPressed: () => setState(() => _hops.removeAt(index)),
                  icon: const Icon(Icons.remove_circle_outline),
                ),
              ],
            ),
          ),
        const ListTile(
          dense: true,
          leading: Icon(Icons.public),
          title: Text('互联网'),
          subtitle: Text('最后一跳作为出口'),
        ),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: () => _addHop(pool: false),
              icon: const Icon(Icons.add),
              label: const Text('添加节点'),
            ),
            OutlinedButton.icon(
              onPressed: () => _addHop(pool: true),
              icon: const Icon(Icons.layers_outlined),
              label: const Text('添加节点池'),
            ),
          ],
        ),
      ],
    ),
  );
}

class _ChainDiagnosis extends StatefulWidget {
  const _ChainDiagnosis({required this.chain, required this.request});

  final RouteJson chain;
  final RouteSettingsRequest request;

  @override
  State<_ChainDiagnosis> createState() => _ChainDiagnosisState();
}

class _ChainDiagnosisState extends State<_ChainDiagnosis> {
  RouteJson? _diagnosis;

  Future<void> _diagnose() async {
    final status = responseObject(await widget.request('status', {}));
    if (status['running'] != true) {
      throw const FormatException('内核尚未运行，请先启动代理。');
    }
    final result = responseObject(await widget.request(
      'chain_diagnose', {'id': widget.chain['id']},
    ));
    if (mounted) setState(() => _diagnosis = result);
  }

  @override
  Widget build(BuildContext context) => RouteActionDialog(
    title: '诊断链路「${widget.chain['name']}」',
    saveLabel: _diagnosis == null ? '开始诊断' : '重新诊断',
    closeOnSave: false,
    onSave: _diagnose,
    content: (context) {
      final result = _diagnosis;
      if (result == null) {
        return const Text('测量各跳的单跳延迟、从入口起的串联延迟，以及整条链路的实际出口。');
      }
      final hops = routeRows(result['hops']);
      final exit = responseObject(result['exit']);
      final geo = exit['geo'] is RouteJson ? exit['geo'] as RouteJson : const <String, Object?>{};
      final region = [geo['country'], geo['region'], geo['city']].whereType<String>().join(' · ');
      final network = [geo['asn'], geo['asnOrganization'] ?? geo['organization']]
          .whereType<String>().join(' · ');
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, hop) in hops.indexed)
            ListTile(
              dense: true,
              title: Text('${index + 1}. ${hop['label']}${index + 1 == hops.length ? '（出口）' : ''}'),
              subtitle: Text(hop['stale'] == true
                ? '跳点不可用'
                : '单跳　${_probe(hop['soloMs'], hop['soloError'])}\n'
                  '串联　${_probe(hop['chainedMs'], hop['chainedError'])}'),
            ),
          const Divider(),
          Text('ip.sb　${_probe(exit['ipSbMs'], exit['ipSbError'])}'),
          SelectableText('实际出口　${geo['ip'] ?? exit['ipError'] ?? '未取得'}'),
          if (region.isNotEmpty) Text(region),
          if (network.isNotEmpty) Text(network),
          if (geo['timezone'] case final String timezone) Text(timezone),
        ],
      );
    },
  );

  String _probe(Object? ms, Object? error) => ms is int ? '$ms ms' : routeText(error, '未取得');
}
