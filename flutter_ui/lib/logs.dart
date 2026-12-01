import 'dart:async';
import 'dart:convert';
import 'dart:ui' show FontFeature;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';

typedef LogsRequest = Future<Object?> Function(
  String method,
  Map<String, Object?> params,
);

class LogsPage extends StatefulWidget {
  const LogsPage({
    super.key,
    required this.request,
    this.visible = true,
    this.initialSource,
  });

  final LogsRequest request;
  final bool visible;
  final String? initialSource;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

enum _Source {
  app('应用日志'),
  singbox('sing-box'),
  xray('Xray'),
  mihomo('Mihomo');

  const _Source(this.label);
  final String label;
}

enum _Level { trace, debug, info, warn, error }

class _LogRow {
  const _LogRow({
    this.id,
    required this.time,
    required this.level,
    this.target = '',
    required this.message,
    required this.text,
  });

  factory _LogRow.app(Object? value) {
    final row = _as<Map<String, Object?>>(value);
    final id = _as<int>(row['id']);
    final date = DateTime.fromMillisecondsSinceEpoch(_as<int>(row['ts_ms']));
    final time = '${_two(date.hour)}:${_two(date.minute)}:${_two(date.second)}.'
        '${date.millisecond.toString().padLeft(3, '0')}';
    final level = _Level.values.byName(_as<String>(row['level']));
    final target = _as<String>(row['target']);
    final message = _as<String>(row['message']);
    return _LogRow(
      id: id,
      time: time,
      level: level,
      target: target,
      message: message,
      text: '$time [${level.name}] $target $message',
    );
  }

  factory _LogRow.core(String raw, String today) {
    final line = raw.replaceAll(_ansi, '');
    final stamp = _timestamp.firstMatch(line);
    final message = stamp == null ? line : line.substring(stamp.end);
    var time = '';
    if (stamp != null) {
      final date = stamp[1]!.replaceAll('/', '-');
      final clock = stamp[2]!;
      time = date == today
          ? (clock.length > 12 ? clock.substring(0, 12) : clock)
          : '${date.substring(5)} ${clock.substring(0, 8)}';
    }
    final level = switch (message.toLowerCase()) {
      final value when _error.hasMatch(value) => _Level.error,
      final value when _warn.hasMatch(value) => _Level.warn,
      final value when _debug.hasMatch(value) => _Level.debug,
      _ => _Level.info,
    };
    return _LogRow(time: time, level: level, message: message, text: line);
  }

  final int? id;
  final String time;
  final _Level level;
  final String target;
  final String message;
  final String text;

  static final _ansi = RegExp(r'\x1b\[[0-9;?]*[A-Za-z]');
  static final _timestamp = RegExp(
    r'^(?:[+-]\d{2}:?\d{2}\s+)?(\d{4}[-/]\d{2}[-/]\d{2})[T ]'
    r'(\d{2}:\d{2}:\d{2}(?:\.\d+)?)(?:\s*[+-]\d{2}:?\d{2})?\s*',
  );
  static final _error = RegExp(r'\b(?:fatal|error)\b');
  static final _warn = RegExp(r'\bwarn(?:ing)?\b');
  static final _debug = RegExp(r'\b(?:debug|trace)\b');
}

String _two(int number) => number.toString().padLeft(2, '0');

T _as<T>(Object? value) {
  if (value is T) return value;
  throw const FormatException('日志响应格式无效');
}

List<Object?> _batch(Object? value, int limit) {
  final rows = _as<List<Object?>>(value);
  if (rows.length > limit) throw const FormatException('日志响应超过行数上限');
  return rows;
}

class _LogsPageState extends State<LogsPage> {
  static const _pollInterval = Duration(milliseconds: 1200);
  static const _filterDelay = Duration(milliseconds: 250);
  static const _appLimit = 800;
  static const _coreLimit = 400;
  static const _queryBytes = 4096;

  final _filter = TextEditingController();
  final _scroll = ScrollController();
  _Source _source = _Source.app;
  _Level _appLevel = _Level.info;
  _Level _coreLevel = _Level.info;
  List<_LogRow> _rows = const [];
  List<_LogRow> _coreRows = const [];
  Set<String> _running = const {};
  int? _cursor, _session;
  String? _revision, _file, _error;
  Timer? _timer;
  int _generation = 0;
  bool _tickerEnabled = true;
  bool _visible = false;
  bool _paused = false;
  bool _autoScroll = true;
  bool _reading = false;
  bool _requested = false;
  bool _confirming = false;
  bool _clearing = false;
  bool _loaded = false;

  bool get _isApp => _source == _Source.app;
  double get _rowExtent =>
      MediaQuery.textScalerOf(context).scale(13) + 14;

  static _Source? _parseSource(String? name) => switch (name) {
    'app' => _Source.app,
    'singbox' => _Source.singbox,
    'xray' => _Source.xray,
    'mihomo' => _Source.mihomo,
    _ => null,
  };

  @override
  void initState() {
    super.initState();
    final initial = _parseSource(widget.initialSource);
    if (initial != null) _source = initial;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerEnabled = TickerMode.of(context);
    _syncVisibility();
  }

  @override
  void didUpdateWidget(covariant LogsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialSource != widget.initialSource) {
      final next = _parseSource(widget.initialSource);
      if (next != null && next != _source) {
        _source = next;
        _reset(discardRows: true);
      }
    }
    _syncVisibility();
  }

  void _syncVisibility() {
    final visible = widget.visible && _tickerEnabled;
    if (visible == _visible) return;
    _visible = visible;
    if (visible && !_paused) {
      _schedule(Duration.zero);
    } else {
      _cancelRead();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _filter.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _cancelRead() {
    _generation++;
    _timer?.cancel();
    _timer = null;
    _requested = false;
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = null;
    if (!_visible) return;
    _timer = Timer(delay, () {
      _timer = null;
      _requested = true;
      unawaited(_read());
    });
  }

  Future<void> _read() async {
    if (!_requested || _reading || _clearing || !_visible) return;
    _requested = false;
    final app = _isApp;
    final query = _filter.text.trim();
    if (app && utf8.encode(query).length > _queryBytes) {
      setState(() => _error = '过滤词过长，请缩短后重试。');
      return;
    }
    _reading = true;
    final generation = _generation;
    final params = <String, Object?>{
      'source': _source.name,
      if (app) 'minLevel': _appLevel.name,
      if (app && query.isNotEmpty) 'query': query,
      if (app && _cursor != null) 'afterId': _cursor,
      if (app && _session != null) 'session': _session,
      if (!app && _revision != null) 'revision': _revision,
    };
    try {
      final value = await widget.request('logs_read', params);
      if (!mounted || generation != _generation) return;
      final response = _as<Map<String, Object?>>(value);
      final running = _batch(response['runningKinds'], 3).map(_as<String>).toSet();
      if (app) {
        _applyAppBatch(response, running);
      } else {
        _applyCoreTail(response, running);
      }
    } on Object {
      if (mounted && generation == _generation) {
        setState(() => _error = '日志读取失败，请刷新重试。');
      }
    } finally {
      _reading = false;
      if (mounted && _visible && !_clearing) {
        if (_requested) {
          unawaited(_read());
        } else if (!_paused && _timer == null) {
          _schedule(_pollInterval);
        }
      }
    }
  }

  void _applyAppBatch(Map<String, Object?> response, Set<String> running) {
    final batch = _as<Map<String, Object?>>(response['batch']);
    final cursor = _as<int>(batch['cursor']);
    final session = _as<int>(batch['session']);
    final entries = _batch(batch['entries'], _appLimit).reversed.map(_LogRow.app);
    final replace = _as<bool>(response['replace']) || _session != session;
    final rows = replace || entries.isNotEmpty
        ? [...entries, if (!replace) ..._rows].take(_appLimit).toList()
        : _rows;
    _cursor = cursor;
    _session = session;
    if (identical(rows, _rows) && _loaded && _error == null &&
        setEquals(_running, running)) return;
    _updateRows(rows, () {
      _running = running;
      _loaded = true;
      _error = null;
    });
  }

  void _applyCoreTail(Map<String, Object?> response, Set<String> running) {
    final revision = _as<String>(response['revision']);
    final file = response['file'] as String?;
    final lines = response['lines'];
    if (lines == null && revision == _revision && file == _file &&
        _loaded && _error == null && setEquals(_running, running)) return;
    final now = DateTime.now();
    final today = '${now.year}-${_two(now.month)}-${_two(now.day)}';
    final coreRows = lines == null
        ? _coreRows
        : _batch(lines, _coreLimit).reversed
              .map((line) => _LogRow.core(_as<String>(line), today))
              .toList();
    _updateRows(lines == null ? _rows : _filteredCore(coreRows), () {
      _revision = revision;
      _file = file;
      _coreRows = coreRows;
      _running = running;
      _loaded = true;
      _error = null;
    });
  }

  List<_LogRow> _filteredCore(List<_LogRow> rows) {
    final query = _filter.text.trim().toLowerCase();
    return rows.where((row) {
      return row.level.index >= _coreLevel.index &&
          (query.isEmpty || row.message.toLowerCase().contains(query) ||
              row.time.toLowerCase().contains(query));
    }).toList();
  }

  void _updateRows(List<_LogRow> next, VoidCallback update) {
    double? anchorOffset;
    final oldOffset = _scroll.hasClients ? _scroll.offset : 0.0;
    final extent = _rowExtent;
    if (!identical(next, _rows) && _scroll.hasClients) {
      if (_autoScroll && oldOffset < extent) {
        anchorOffset = 0;
      } else if (_rows.isNotEmpty && next.isNotEmpty) {
        final index = (oldOffset / extent).floor().clamp(0, _rows.length - 1).toInt();
        final anchor = _rows[index];
        final match = next.indexWhere((row) => anchor.id == null
            ? row.text == anchor.text
            : row.id == anchor.id);
        if (match >= 0) anchorOffset = oldOffset + (match - index) * extent;
      }
    }
    setState(() {
      update();
      _rows = next;
    });
    final target = anchorOffset;
    if (target != null && target != oldOffset) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !identical(_rows, next) || !_scroll.hasClients ||
            _scroll.offset != oldOffset) return;
        _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent).toDouble());
      });
    }
  }

  void _reset({bool discardRows = false, Duration delay = Duration.zero}) {
    _cancelRead();
    setState(() {
      _cursor = null;
      _session = null;
      _revision = null;
      _error = null;
      if (discardRows) {
        _rows = const [];
        _coreRows = const [];
        _file = null;
        _loaded = false;
      }
    });
    if (discardRows && _scroll.hasClients) _scroll.jumpTo(0);
    _schedule(delay);
  }

  void _changeFilter() {
    if (!_isApp) {
      setState(() => _rows = _filteredCore(_coreRows));
      if (_scroll.hasClients) _scroll.jumpTo(0);
      return;
    }
    _reset(discardRows: true, delay: _filterDelay);
  }

  void _togglePause() {
    setState(() => _paused = !_paused);
    if (_paused) {
      _cancelRead();
    } else {
      _schedule(Duration.zero);
    }
  }

  Future<void> _confirmClear() async {
    if (_confirming || _clearing) return;
    _confirming = true;
    final source = _source;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('清空${source.label}？'),
        content: Text(source == _Source.app
            ? '将清空当前应用日志和已保存的应用日志文件。'
            : '将清空所选内核当前可读取的日志文件，保留其他归档。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('清空')),
        ],
      ),
    );
    _confirming = false;
    if (!mounted || accepted != true || source != _source) return;
    _cancelRead();
    setState(() => _clearing = true);
    try {
      await widget.request('logs_clear', {'source': source.name});
      if (mounted) _reset(discardRows: true);
    } on Object {
      if (mounted) {
        _notify('日志清空失败，请重试。');
        _reset();
      }
    } finally {
      if (mounted) {
        setState(() => _clearing = false);
        unawaited(_read());
      }
    }
  }

  void _notify(String message) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) _notify('已复制日志');
    } on Object {
      if (mounted) _notify('复制日志失败');
    }
  }

  Future<void> _openRow(_LogRow row) async {
    await showDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('${_source.label} · ${row.level.name}'),
        content: SizedBox(
          width: 620,
          child: SingleChildScrollView(child: SelectableText(row.text)),
        ),
        actions: [
          TextButton(onPressed: () => _copy(row.text), child: const Text('复制')),
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('关闭')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final minimum = _isApp ? _appLevel : _coreLevel;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Panel(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final source in _Source.values)
                      ChoiceChip(
                        key: ValueKey('logs-source-${source.name}'),
                        label: Text(source.label),
                        avatar: source == _Source.app ? null : Icon(
                          Icons.circle,
                          size: 8,
                          color: _running.contains(source.name)
                              ? colors.tertiary : colors.outline,
                          semanticLabel: _running.contains(source.name) ? '运行中' : '未运行',
                        ),
                        showCheckmark: false,
                        selected: source == _source,
                        onSelected: _clearing || _confirming
                            ? null
                            : (_) {
                                if (source == _source) return;
                                _source = source;
                                _reset(discardRows: true);
                              },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 240,
                      child: TextField(
                        key: const ValueKey('logs-filter'),
                        controller: _filter,
                        enabled: !_clearing,
                        onChanged: (_) => _changeFilter(),
                        inputFormatters: [LengthLimitingTextInputFormatter(256)],
                        decoration: InputDecoration(
                          labelText: _isApp ? '过滤消息或模块' : '过滤消息或时间',
                          prefixIcon: const Icon(Icons.search_rounded, size: 18),
                          isDense: true,
                        ),
                      ),
                    ),
                    DropdownButton<_Level>(
                      key: const ValueKey('logs-level'),
                      value: minimum,
                      underline: const SizedBox.shrink(),
                      hint: const Text('最低级别'),
                      items: [
                        for (final level in _Level.values.reversed)
                          if (_isApp || level != _Level.trace)
                            DropdownMenuItem(value: level, child: Text(level.name.toUpperCase())),
                      ],
                      onChanged: _clearing ? null : (level) {
                        if (level == null || level == minimum) return;
                        if (_isApp) {
                          _appLevel = level;
                        } else {
                          _coreLevel = level;
                        }
                        _changeFilter();
                      },
                    ),
                    FilterChip(
                      label: const Text('自动滚动'),
                      showCheckmark: false,
                      selected: _autoScroll,
                      onSelected: (value) {
                        setState(() => _autoScroll = value);
                        if (value && _scroll.hasClients) _scroll.jumpTo(0);
                      },
                    ),
                    IconButton(
                      key: const ValueKey('logs-pause'),
                      tooltip: _paused ? '继续更新' : '暂停更新',
                      onPressed: _clearing ? null : _togglePause,
                      icon: Icon(_paused ? Icons.play_arrow_rounded : Icons.pause_rounded),
                    ),
                    IconButton(
                      key: const ValueKey('logs-refresh'),
                      tooltip: '刷新',
                      onPressed: _clearing ? null : _reset,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                    IconButton(
                      key: const ValueKey('logs-copy'),
                      tooltip: '复制当前筛选结果',
                      onPressed: _rows.isEmpty || _clearing ? null
                          : () => _copy(_rows.map((row) => row.text).join('\n')),
                      icon: const Icon(Icons.copy_all_rounded),
                    ),
                    IconButton(
                      key: const ValueKey('logs-clear'),
                      tooltip: '清空所选日志',
                      onPressed: _clearing ? null : _confirmClear,
                      color: colors.error,
                      icon: const Icon(Icons.delete_outline_rounded),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            [if (_paused) '已暂停', '${_rows.length} 条', if (_file != null) _file!].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
          ),
          if (_error case final message?)
            Semantics(liveRegion: true, child: Text(message, style: TextStyle(color: colors.error))),
          const SizedBox(height: 8),
          Expanded(
            child: Material(
              color: colors.surfaceContainerLowest,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: context.hairline),
              ),
              clipBehavior: Clip.antiAlias,
              child: _rows.isEmpty
                  ? Center(child: Text(_error != null ? '暂无可显示的日志' :
                      !_loaded && !_paused ? '正在读取日志…' : '当前筛选下没有日志'))
                  : Scrollbar(
                      controller: _scroll,
                      child: ListView.builder(
                        key: const ValueKey('logs-rows'),
                        controller: _scroll,
                        primary: false,
                        itemExtent: _rowExtent,
                        itemCount: _rows.length,
                        itemBuilder: (_, index) => _row(_rows[index], index),
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(_LogRow row, int index) {
    final colors = Theme.of(context).colorScheme;
    final levelColor = switch (row.level) {
      _Level.error => colors.error,
      _Level.warn => colors.tertiary,
      _Level.info => colors.primary,
      _ => colors.onSurfaceVariant,
    };
    final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
    const baseStyle = TextStyle(fontSize: 12, fontFeatures: [FontFeature.tabularFigures()]);
    return Ink(
      color: index.isOdd ? colors.surfaceContainer : null,
      child: InkWell(
        onTap: () => _openRow(row),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: LayoutBuilder(builder: (context, constraints) => Row(
            children: [
              if (constraints.maxWidth >= 245 * scale)
                SizedBox(
                  width: 102 * scale,
                  child: Text(row.time, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: baseStyle.copyWith(color: colors.onSurfaceVariant)),
                ),
              SizedBox(
                width: 55 * scale,
                child: Text(row.level.name.toUpperCase(), maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: baseStyle.copyWith(color: levelColor, fontWeight: FontWeight.w600)),
              ),
              if (_isApp && constraints.maxWidth >= 430 * scale)
                SizedBox(
                  width: 112 * scale,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(row.target, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: baseStyle.copyWith(color: colors.onSurfaceVariant)),
                  ),
                ),
              Expanded(child: Text(row.message, maxLines: 1,
                  overflow: TextOverflow.ellipsis, style: baseStyle)),
            ],
          )),
        ),
      ),
    );
  }
}
