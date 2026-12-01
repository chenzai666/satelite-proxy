import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart' show BackendFailure;
import 'l10n.dart';

typedef TrafficRequest = Future<Object?> Function(
  String method,
  Map<String, Object?> params,
);

class TrafficPage extends StatefulWidget {
  const TrafficPage({
    super.key,
    required this.request,
    this.visible = true,
    this.activeCore,
    this.lastRuleSetId,
    this.onRememberRuleSet,
    this.onOpenLogs,
  });

  final TrafficRequest request;
  final bool visible;
  final String? activeCore;
  final String? lastRuleSetId;
  final ValueChanged<String>? onRememberRuleSet;
  final ValueChanged<String>? onOpenLogs;

  @override
  State<TrafficPage> createState() => _TrafficPageState();
}

enum _Tab {
  live('连接中'),
  closed('已关闭'),
  failed('失败');

  const _Tab(this.label);
  final String label;
}

enum _Scope {
  all('全部'),
  direct('直连'),
  proxy('代理');

  const _Scope(this.label);
  final String label;
}

enum _Sort {
  newest('时间从新到旧'),
  oldest('时间从旧到新'),
  target('按目标排序'),
  traffic('按流量排序');

  const _Sort(this.label);
  final String label;
}

class _TrafficPageState extends State<TrafficPage> {
  static const _liveLimit = 1000;
  static const _historyLimit = 800;
  static const _queryBytes = 512;

  _Tab _tab = _Tab.live;
  _Scope _scope = _Scope.all;
  _Sort _sort = _Sort.newest;
  String _query = '';
  final _search = TextEditingController();
  final _scroll = ScrollController();
  List<_TrafficRow> _rows = const [];
  int? _revision, _orderRevision, _cursor;
  String? _notice, _readError, _closeError;
  Timer? _timer;
  Future<void>? _readFlight;
  int _generation = 0;
  bool _visible = false;
  bool _readQueued = false;
  bool _loaded = false;
  bool _canCloseAll = false;
  bool _confirming = false;
  bool _closing = false;

  bool get _isLive => _tab == _Tab.live;
  Duration get _interval => Duration(milliseconds: _isLive ? 1500 : 2500);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncVisibility();
  }

  @override
  void didUpdateWidget(covariant TrafficPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncVisibility();
  }

  void _syncVisibility() {
    final visible = widget.visible && TickerMode.of(context);
    if (visible == _visible) return;
    _visible = visible;
    _generation++;
    if (visible) _cursor = null;
    _schedule(Duration.zero);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = null;
    _readQueued = false;
    if (!_visible || _closing) return;
    _timer = Timer(delay, () {
      _timer = null;
      if (_readFlight == null) {
        unawaited(_poll());
      } else {
        _readQueued = true;
      }
    });
  }

  Future<void> _poll() async {
    final flight = _read();
    _readFlight = flight;
    await flight;
    _readFlight = null;
    if (!mounted || !_visible || _closing || _timer != null) return;
    _schedule(_readQueued ? Duration.zero : _interval);
  }

  Future<void> _read() async {
    final generation = _generation;
    final live = _isLive;
    if (!live && utf8.encode(_query).length > _queryBytes) {
      setState(() => _readError = '流量过滤词超过 512 字节');
      return;
    }
    try {
      final data = _as<Map<String, Object?>>(
        await _request('traffic_read', {
          'tab': _tab.name,
          if (live && _revision != null) ...{
            'since_revision': _revision,
            'last_order_revision': _orderRevision,
          },
          if (!live && _query.isNotEmpty) 'query': _query,
          if (!live && _cursor != null) 'after_seq': _cursor,
        }),
      );
      if (!mounted || generation != _generation) return;
      final notice = _optional<String>(data['notice']);
      final canCloseAll = _as<bool>(data['can_close_all']);
      final batch = _optional<Map<String, Object?>>(data['batch']);
      final rows = live ? _applyLive(batch) : _applyHistory(_as(batch));
      if (_loaded &&
          _readError == null &&
          notice == _notice &&
          canCloseAll == _canCloseAll &&
          identical(rows, _rows)) {
        return;
      }
      setState(() {
        _rows = rows;
        _notice = notice;
        _canCloseAll = canCloseAll;
        _readError = null;
        _loaded = true;
      });
    } on Object catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() => _readError = _errorMessage(error));
    }
  }

  Future<Object?> _request(String method, Map<String, Object?> params) async {
    final reply = _as<Map<String, Object?>>(await widget.request(method, params));
    final error = _optional<String>(reply['error']);
    if (error != null) throw error;
    if (!reply.containsKey('data')) throw const FormatException('缺少流量数据');
    return reply['data'];
  }

  List<_TrafficRow> _applyLive(Map<String, Object?>? batch) {
    if (batch == null) {
      _revision = _orderRevision = null;
      return _rows.isEmpty ? _rows : const [];
    }
    final revision = _as<int>(batch['revision']);
    final orderRevision = _as<int>(batch['order_revision']);
    if (_as<bool>(batch['unchanged'])) return _rows;
    final full = _as<bool>(batch['full']);
    final updates = _list(batch['rows'], _liveLimit).map(_TrafficRow.new).toList();
    final byId = {if (!full) for (final row in _rows) row.id: row};
    for (final row in updates) {
      byId[row.id] = row;
    }
    final order = batch['order_ids'];
    final ids = order == null
        ? _rows.map((row) => row.id)
        : _list(order, _liveLimit).map(_as<String>);
    final rows = <_TrafficRow>[];
    final seen = <String>{};
    for (final id in ids) {
      final row = byId[id];
      if (row == null) {
        // A previously clipped row can re-enter the server's newest window
        // without a row delta. Request one full snapshot on the next tick.
        if (full) throw const FormatException('实时连接快照缺少排序条目');
        _revision = _orderRevision = null;
        return _rows;
      }
      if (seen.add(id)) rows.add(row);
    }
    if (order == null && (full || rows.length != byId.length)) {
      if (full) throw const FormatException('实时连接快照缺少排序');
      _revision = _orderRevision = null;
      return _rows;
    }
    _revision = revision;
    _orderRevision = orderRevision;
    return rows;
  }

  List<_TrafficRow> _applyHistory(Map<String, Object?> batch) {
    final replace = _as<bool>(batch['replace']);
    final cursor = _as<int>(batch['cursor']);
    final entries = _list(batch['entries'], _historyLimit).map(_TrafficRow.new);
    if (!replace && entries.isEmpty) {
      _cursor = cursor;
      return _rows;
    }
    final seen = <(String, int?)>{};
    final incoming = replace ? entries : entries.toList().reversed;
    final result = [...incoming, if (!replace) ..._rows]
        .where((row) => seen.add((row.id, row.closedAt)))
        .take(_historyLimit)
        .toList();
    _cursor = cursor;
    return result;
  }

  void _setTab(_Tab tab) {
    if (_tab == tab) return;
    _generation++;
    _search.clear();
    setState(() {
      _tab = tab;
      _query = '';
      _rows = const [];
      _revision = _orderRevision = _cursor = null;
      _notice = _readError = _closeError = null;
      _loaded = _canCloseAll = false;
    });
    _scrollToTop();
    _schedule(Duration.zero);
  }

  void _setQuery(String value) {
    final query = value.trim();
    if (query == _query) return;
    setState(() {
      _query = query;
      if (!_isLive) {
        _generation++;
        _cursor = null;
        _rows = const [];
        _readError = null;
        _loaded = false;
      }
    });
    _scrollToTop();
    if (!_isLive) _schedule(const Duration(milliseconds: 250));
  }

  void _refresh() {
    _generation++;
    _revision = _orderRevision = _cursor = null;
    _schedule(Duration.zero);
  }

  void _scrollToTop() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _closeAll() async {
    if (!_visible || !_isLive || !_canCloseAll || _confirming || _closing) return;
    final generation = _generation;
    setState(() => _confirming = true);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('关闭全部连接？'),
        content: const Text('当前内核中的所有活跃连接都会断开，包括过滤后未显示的连接。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('关闭全部'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (confirmed != true ||
        !_visible ||
        generation != _generation ||
        !_canCloseAll ||
        _readError != null) {
      return;
    }
    setState(() {
      _closing = true;
      _closeError = null;
    });
    final operation = ++_generation;
    _schedule(Duration.zero);
    try {
      await _readFlight;
      if (!mounted || !_visible || operation != _generation) return;
      await _request('traffic_close_all', const {});
      _revision = _orderRevision = null;
    } on Object catch (error) {
      if (mounted && operation == _generation) {
        setState(() => _closeError = _errorMessage(error));
      }
    } finally {
      if (mounted) {
        setState(() => _closing = false);
        _schedule(const Duration(milliseconds: 400));
      }
    }
  }

  Future<void> _clearHistory() async {
    if (!_visible || _isLive || _closing) return;
    setState(() {
      _closing = true;
      _closeError = null;
    });
    final operation = ++_generation;
    _schedule(Duration.zero);
    try {
      await _readFlight;
      if (!mounted || !_visible || operation != _generation) return;
      await _request('traffic_clear_history', const {});
      if (mounted && operation == _generation) {
        setState(() {
          _rows = const [];
          _cursor = null;
        });
      }
    } on Object catch (error) {
      if (mounted && operation == _generation) {
        setState(() => _closeError = _errorMessage(error));
      }
    } finally {
      if (mounted) {
        setState(() => _closing = false);
        _schedule(const Duration(milliseconds: 400));
      }
    }
  }

  Future<void> _addRuleForRow(_TrafficRow row) async {
    List<Map<String, Object?>> sets;
    try {
      final raw = await widget.request('rules_list', const {});
      if (raw is! List) throw const FormatException('无法读取规则集列表');
      sets = raw
          .whereType<Map<String, Object?>>()
          .where((set) => set['remote_url'] == null || '${set['remote_url']}'.trim().isEmpty)
          .toList(growable: false);
    } on Object catch (error) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(_errorMessage(error))),
        );
      }
      return;
    }
    if (!mounted) return;
    if (sets.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(context.tr('暂无可写入的本地规则集，请先在设置→规则中创建。',
            'No local rule sets available. Create one in Settings -> Rules first.'))),
      );
      return;
    }
    final savedSetId = await showDialog<String>(
      context: context,
      builder: (dialog) => _AddTrafficRuleDialog(
        row: row,
        ruleSets: sets,
        initialSetId: widget.lastRuleSetId,
        request: widget.request,
      ),
    );
    if (savedSetId != null && mounted) {
      widget.onRememberRuleSet?.call(savedSetId);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(context.tr('已添加到规则集并排队生效。', 'Rule added and queued to apply.'))),
      );
    }
  }

  List<_TrafficRow> _visibleRows() {
    final search = _isLive ? _query.toLowerCase() : '';
    final result = _rows.where((row) {
      if (_scope == _Scope.direct && !row.direct) return false;
      if (_scope == _Scope.proxy && row.direct) return false;
      return search.isEmpty || row.searchText.contains(search);
    }).toList();
    int newest(_TrafficRow a, _TrafficRow b) {
      final time = b.timestamp.compareTo(a.timestamp);
      return time == 0 ? a.id.compareTo(b.id) : time;
    }

    result.sort((a, b) {
      final order = switch (_sort) {
        _Sort.newest => b.timestamp.compareTo(a.timestamp),
        _Sort.oldest => a.timestamp.compareTo(b.timestamp),
        _Sort.target => a.sortTarget.compareTo(b.sortTarget),
        _Sort.traffic => b.total.compareTo(a.total),
      };
      return order == 0 ? newest(a, b) : order;
    });
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rows = _visibleRows();
    final coreLogTarget = switch (widget.activeCore) {
      'xray' => 'xray',
      'mihomo' => 'mihomo',
      'singbox' => 'singbox',
      _ => 'singbox',
    };
    return LayoutBuilder(builder: (context, constraints) {
      final compact = constraints.maxWidth < 680;
      final searchWidth = constraints.maxWidth.clamp(0.0, 260.0).toDouble();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Panel(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SegmentedButton<_Tab>(
                      segments: [
                        for (final tab in _Tab.values)
                          ButtonSegment(value: tab, label: Text(tab.label)),
                      ],
                      selected: {_tab},
                      showSelectedIcon: false,
                      onSelectionChanged: _closing ? null : (value) => _setTab(value.single),
                    ),
                    SegmentedButton<_Scope>(
                      segments: [
                        for (final scope in _Scope.values)
                          ButtonSegment(value: scope, label: Text(scope.label)),
                      ],
                      selected: {_scope},
                      showSelectedIcon: false,
                      onSelectionChanged: (value) {
                        setState(() => _scope = value.single);
                        _scrollToTop();
                      },
                    ),
                    if (widget.onOpenLogs != null)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 36)),
                        onPressed: () => widget.onOpenLogs!(coreLogTarget),
                        icon: const Icon(Icons.article_outlined, size: 16),
                        label: Text(context.tr('内核日志', 'Core log')),
                      ),
                    if (_isLive)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 36),
                          foregroundColor: theme.colorScheme.error,
                        ),
                        onPressed: _canCloseAll &&
                                !_confirming &&
                                !_closing &&
                                _readError == null
                            ? _closeAll
                            : null,
                        icon: const Icon(Icons.link_off_rounded, size: 16),
                        label: Text(_closing ? '正在关闭…' : '关闭全部连接'),
                      )
                    else
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(minimumSize: const Size(0, 36)),
                        onPressed: _closing || _rows.isEmpty ? null : _clearHistory,
                        icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                        label: Text(context.tr('清空记录', 'Clear history')),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: searchWidth,
                      child: TextField(
                        controller: _search,
                        inputFormatters: [LengthLimitingTextInputFormatter(128)],
                        onChanged: _setQuery,
                        decoration: const InputDecoration(
                          prefixIcon: Icon(Icons.search_rounded, size: 18),
                          hintText: '过滤目标、节点或进程',
                          isDense: true,
                        ),
                      ),
                    ),
                    DropdownButton<_Sort>(
                      value: _sort,
                      underline: const SizedBox.shrink(),
                      items: [
                        for (final sort in _Sort.values)
                          DropdownMenuItem(value: sort, child: Text(sort.label)),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        setState(() => _sort = value);
                        _scrollToTop();
                      },
                    ),
                    IconButton(
                      tooltip: '刷新',
                      onPressed: _closing ? null : _refresh,
                      icon: const Icon(Icons.refresh_rounded, size: 19),
                    ),
                    Text(
                      _notice ??
                          (_tab == _Tab.failed ? '短时断开且流量很少的连接，可直接点击加规则' : '当前连接与近期连接记录'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_readError case final error?) _errorLine(error),
          if (_closeError case final error?) _errorLine(error),
          const SizedBox(height: 10),
          Expanded(child: _table(rows, compact, theme)),
          const SizedBox(height: 12),
        ],
      );
    });
  }

  Widget _errorLine(String message) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Semantics(
      liveRegion: true,
      child: SelectableText(
        message,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    ),
  );

  Widget _table(List<_TrafficRow> rows, bool compact, ThemeData theme) {
    if (rows.isEmpty) {
      return Center(
        child: !_loaded && _readError == null
            ? const CircularProgressIndicator()
            : Text(_readError != null ? '暂无可显示的数据' : '没有匹配的${_tab.label}记录'),
      );
    }
    return Card(
      clipBehavior: Clip.antiAlias,
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: _cells(
              const ['时间', '目标', '节点', '规则', '进程', '流量'],
              compact,
              theme.textTheme.labelMedium,
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: Scrollbar(
              controller: _scroll,
              child: ListView.builder(
                controller: _scroll,
                itemCount: rows.length,
                itemExtent: MediaQuery.textScalerOf(context).scale(13) + 28,
                itemBuilder: (context, index) {
                  final row = rows[index];
                  return InkWell(
                    onTap: () => _showDetails(row),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: _cells(
                        [row.timeLabel, row.target, row.displayNode, row.rule, row.process, row.volume],
                        compact,
                        theme.textTheme.bodySmall,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              '显示 ${rows.length} / ${_rows.length} 条',
              style: theme.textTheme.labelSmall,
            ),
          ),
        ],
      ),
    );
  }

  Widget _cells(List<String> values, bool compact, TextStyle? style) {
    final columns = compact ? const [0, 1, 2, 5] : const [0, 1, 2, 3, 4, 5];
    const weights = [2, 4, 3, 3, 2, 3];
    return Row(children: [
      for (final col in columns)
        Expanded(
          flex: weights[col],
          child: Padding(
            padding: EdgeInsets.only(right: col == columns.last ? 0 : 8),
            child: Text(
              _label(values[col]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ),
    ]);
  }

  void _showDetails(_TrafficRow row) {
    final coreLogTarget = switch (widget.activeCore) {
      'xray' => 'xray',
      'mihomo' => 'mihomo',
      _ => 'singbox',
    };
    unawaited(showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('连接详情'),
        content: SingleChildScrollView(child: SelectableText([
          '时间  ${row.timeLabel}',
          '目标  ${_label(row.destination)}',
          '主机  ${_label(row.host)}',
          '来源  ${_label(row.source)}',
          '节点  ${_label(row.displayNode)}',
          '订阅  ${_label(row.subscription)}',
          '策略路径  ${_label(row.route)}',
          '规则  ${_label(row.rule)}',
          '进程  ${_label(row.process)}',
          '协议  ${_label('${row.network} ${row.connType}'.trim())}',
          '流量  ${row.volume}',
        ].join('\n'))),
        actions: [
          if (widget.onOpenLogs != null)
            TextButton(
              onPressed: () {
                Navigator.pop(dialog);
                widget.onOpenLogs!(coreLogTarget);
              },
              child: Text(context.tr('查看内核日志', 'Core log')),
            ),
          FilledButton.tonal(
            onPressed: () {
              Navigator.pop(dialog);
              unawaited(_addRuleForRow(row));
            },
            child: Text(context.tr('加规则', 'Add rule')),
          ),
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('完成')),
        ],
      ),
    ));
  }
}

class _AddTrafficRuleDialog extends StatefulWidget {
  const _AddTrafficRuleDialog({
    required this.row,
    required this.ruleSets,
    required this.initialSetId,
    required this.request,
  });

  final _TrafficRow row;
  final List<Map<String, Object?>> ruleSets;
  final String? initialSetId;
  final TrafficRequest request;

  @override
  State<_AddTrafficRuleDialog> createState() => _AddTrafficRuleDialogState();
}

class _AddTrafficRuleDialogState extends State<_AddTrafficRuleDialog> {
  late String _setId;
  late String _ruleType;
  late final TextEditingController _payload;
  String _target = 'proxy';
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final ids = widget.ruleSets.map((s) => '${s['id'] ?? ''}').toList(growable: false);
    _setId = (widget.initialSetId != null && ids.contains(widget.initialSetId))
        ? widget.initialSetId!
        : ids.first;
    final rawHost = widget.row.host.trim().isNotEmpty
        ? widget.row.host.trim()
        : widget.row.destination.split(':').first.trim();
    final isIp = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(rawHost) || rawHost.contains(':');
    _ruleType = isIp ? 'ip_cidr' : 'domain_suffix';
    _payload = TextEditingController(
      text: isIp ? (rawHost.contains('/') ? rawHost : '$rawHost/${rawHost.contains(':') ? 128 : 32}') : rawHost,
    );
    _target = _defaultTargetForSet(_setId);
  }

  String _defaultTargetForSet(String setId) {
    final set = widget.ruleSets.where((s) => '${s['id']}' == setId).firstOrNull;
    final strategy = '${set?['strategy'] ?? 'proxy'}';
    return switch (strategy) {
      'direct' || 'block' || 'proxy' => strategy,
      _ => 'proxy',
    };
  }

  @override
  void dispose() {
    _payload.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final payload = _payload.text.trim();
    if (payload.isEmpty) {
      setState(() => _error = '规则匹配内容不能为空');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.request('rules_save_item', {
        'input': {
          'set_id': _setId,
          'rule_type': _ruleType,
          'payload': payload,
          'target': _target,
          'enabled': true,
        },
      });
      if (mounted) Navigator.of(context).pop(_setId);
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errorMessage(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(context.tr('从连接添加规则', 'Add rule from connection')),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _setId,
            decoration: InputDecoration(labelText: context.tr('目标规则集', 'Rule set')),
            items: [
              for (final set in widget.ruleSets)
                DropdownMenuItem(
                  value: '${set['id']}',
                  child: Text('${set['name'] ?? set['id']}', overflow: TextOverflow.ellipsis),
                ),
            ],
            onChanged: _saving
                ? null
                : (value) {
                    if (value != null) {
                      setState(() {
                        _setId = value;
                        _target = _defaultTargetForSet(value);
                      });
                    }
                  },
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _ruleType,
            decoration: InputDecoration(labelText: context.tr('匹配类型', 'Match type')),
            items: const [
              DropdownMenuItem(value: 'domain_suffix', child: Text('域名后缀 (domain_suffix)')),
              DropdownMenuItem(value: 'domain', child: Text('完整域名 (domain)')),
              DropdownMenuItem(value: 'domain_keyword', child: Text('域名关键词 (domain_keyword)')),
              DropdownMenuItem(value: 'ip_cidr', child: Text('IP-CIDR (ip_cidr)')),
              DropdownMenuItem(value: 'process', child: Text('进程名 (process)')),
            ],
            onChanged: _saving
                ? null
                : (value) {
                    if (value != null) setState(() => _ruleType = value);
                  },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _payload,
            enabled: !_saving,
            decoration: InputDecoration(labelText: context.tr('匹配值', 'Payload')),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: ValueKey(_target),
            initialValue: _target,
            decoration: InputDecoration(labelText: context.tr('规则动作', 'Action')),
            items: const [
              DropdownMenuItem(value: 'proxy', child: Text('代理 (Proxy)')),
              DropdownMenuItem(value: 'direct', child: Text('直连 (Direct)')),
              DropdownMenuItem(value: 'block', child: Text('拦截 (Block)')),
            ],
            onChanged: _saving
                ? null
                : (value) {
                    if (value != null) setState(() => _target = value);
                  },
          ),
          if (_error case final error?) ...[
            const SizedBox(height: 10),
            Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _saving ? null : () => Navigator.of(context).pop(),
        child: Text(context.tr('取消', 'Cancel')),
      ),
      FilledButton(
        onPressed: _saving ? null : _submit,
        child: Text(_saving ? context.tr('保存中…', 'Saving…') : context.tr('添加', 'Add')),
      ),
    ],
  );
}

class _TrafficRow {
  _TrafficRow(Object? value) : this._decode(_as<Map<String, Object?>>(value));

  _TrafficRow._decode(Map<String, Object?> row)
    : id = _as<String>(row['id']),
      destination = _as<String>(row['destination']),
      host = _as<String>(row['host']),
      node = _as<String>(row['node']),
      nodeTag = _as<String>(row['node_tag']),
      subscription = _as<String>(row['subscription']),
      route = _as<String>(row['route']),
      rule = _as<String>(row['rule']),
      process = _as<String>(row['process']),
      source = _as<String>(row['source']),
      network = _as<String>(row['network']),
      connType = _as<String>(row['conn_type']),
      direct = _as<bool>(row['direct']),
      upload = _as<num>(row['upload']),
      download = _as<num>(row['download']),
      closedAt = _optional<int>(row['closed_at']),
      started = DateTime.tryParse(_as<String>(row['start']))?.millisecondsSinceEpoch;

  final String id, destination, host, node, nodeTag, subscription, route, rule,
      process, source, network, connType;
  final bool direct;
  final num upload, download;
  final int? closedAt, started;

  String get target => destination.isEmpty ? host : destination;
  String get displayNode => node.isEmpty ? nodeTag : node;
  int get timestamp => closedAt ?? started ?? -1;
  double get total => upload.toDouble() + download.toDouble();
  late final sortTarget = target.toLowerCase();
  late final timeLabel = _formatTime(timestamp);
  late final volume = '↑ ${_bytes(upload)}  ↓ ${_bytes(download)}';
  late final searchText = [destination, host, node, nodeTag, subscription,
    route, rule, process, source, network, connType].join(' ').toLowerCase();
}

T _as<T>(Object? value) {
  if (value is T) return value;
  throw const FormatException('流量响应格式无效');
}

T? _optional<T>(Object? value) => value == null ? null : _as<T>(value);

List<Object?> _list(Object? value, int limit) {
  final list = _as<List<Object?>>(value);
  if (list.length > limit) throw const FormatException('流量响应超过行数上限');
  return list;
}

String _errorMessage(Object error) => switch (error) {
  BackendFailure.unavailable => '流量后端不可用',
  BackendFailure.disconnected => '流量后端连接已断开',
  BackendFailure.timeout => '流量请求超时',
  BackendFailure.reply => '流量后端返回了无效响应',
  BackendFailure.requestTooLarge => '流量请求超过大小上限',
  FormatException(:final message) => message,
  _ => error.toString(),
};

String _label(String text) => text.isEmpty ? '—' : text;

String _formatTime(int timestamp) {
  if (timestamp < 0 || timestamp > 8640000000000000) return '—';
  final date = DateTime.fromMillisecondsSinceEpoch(timestamp);
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(date.month)}-${two(date.day)} '
      '${two(date.hour)}:${two(date.minute)}:${two(date.second)}';
}

String _bytes(num bytes) {
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB', 'EiB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
}
