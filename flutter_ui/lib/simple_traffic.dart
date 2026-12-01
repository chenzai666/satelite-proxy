import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'simple_support.dart';

class SimpleTraffic extends StatefulWidget {
  const SimpleTraffic({super.key, required this.status, required this.request, required this.available});

  final ValueListenable<ProxyStatus?> status;
  final SimpleRequest request;
  final bool available;

  @override
  State<SimpleTraffic> createState() => _SimpleTrafficState();
}

class _SimpleTrafficState extends State<SimpleTraffic> {
  final _live = SimpleLiveConnections();
  Timer? _timer;
  Object? _session;
  String _query = '';
  String? _notice, _error;
  bool _visible = false;
  bool _reading = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    widget.status.addListener(_statusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.of(context);
    _schedule(Duration.zero);
  }

  @override
  void didUpdateWidget(covariant SimpleTraffic oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.status, widget.status)) {
      oldWidget.status.removeListener(_statusChanged);
      widget.status.addListener(_statusChanged);
      _statusChanged();
    }
    if (oldWidget.available != widget.available) _schedule(Duration.zero);
  }

  @override
  void dispose() {
    widget.status.removeListener(_statusChanged);
    _timer?.cancel();
    super.dispose();
  }

  Object? _sessionFor(ProxyStatus? status) => status?.running == true
      ? (status!.coreType, status.coreStartedAt, status.runtimeProfileId) : null;

  void _statusChanged() {
    if (_sessionFor(widget.status.value) == _session) return;
    _schedule(Duration.zero);
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = null;
    if (!_visible || !widget.available) return;
    _timer = Timer(delay, _poll);
  }

  Future<void> _poll() async {
    _timer = null;
    if (_reading) return;
    final session = _sessionFor(widget.status.value);
    if (session != _session) {
      setState(() {
        _session = session;
        _live.clear();
        _loaded = false;
        _error = _notice = null;
      });
    }
    if (session == null) return;
    if (widget.status.value?.transitioning == true) {
      _schedule(const Duration(milliseconds: 1500));
      return;
    }
    _reading = true;
    try {
      final reply = responseObject(await widget.request('traffic_read', _live.parameters));
      if (!mounted || !_visible || session != _sessionFor(widget.status.value)) return;
      if (textField(reply['error']) case final error?) throw error;
      final data = responseObject(reply['data']);
      setState(() {
        _live.apply(data['batch']);
        _notice = textField(data['notice']);
        _error = null;
        _loaded = true;
      });
    } on BackendFailure catch (error) {
      if (!mounted || !_visible || error == BackendFailure.unavailable ||
          session != _sessionFor(widget.status.value)) return;
      setState(() => _error = simpleError(context, error));
    } on Object catch (error) {
      if (!mounted || !_visible || session != _sessionFor(widget.status.value)) return;
      setState(() => _error = simpleError(context, error));
    } finally {
      _reading = false;
      if (mounted) _schedule(session == _sessionFor(widget.status.value)
          ? const Duration(milliseconds: 1500) : Duration.zero);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.status,
    builder: (context, status, _) {
      final running = status?.running == true;
      final current = _session == _sessionFor(status);
      final query = _query.trim().toLowerCase();
      final rows = !current || !running ? const <SimpleConnection>[] :
          _live.rows.where((row) => query.isEmpty || row.searchText.contains(query)).toList(growable: false);
      final summary = running ? context.simpleText('${rows.length} 个活动连接', '${rows.length} active') :
          context.simpleText('未运行', 'Not running');
      final placeholder = !running ? context.simpleText('启动代理后可查看活动连接。', 'Start the proxy to see live connections.')
          : _notice ?? (!current || !_loaded
              ? context.simpleText('正在读取连接…', 'Reading connections…')
              : context.simpleText('没有活动连接', 'No active connections'));
      return CustomScrollView(
        slivers: [
          SliverPadding(
            padding: simplePadding.copyWith(bottom: 7),
            sliver: SliverList.list(children: [
              SimpleHeader(context.simpleText('流量', 'Traffic'),
                '${context.simpleText('实时连接', 'Live connections')} · $summary'),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('simple-traffic-filter'),
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  hintText: context.simpleText('搜索域名、节点或进程', 'Filter by host, node or process'),
                ),
                onChanged: (text) => setState(() => _query = text),
              ),
              if (running && current && _error != null) ...[
                const SizedBox(height: 7),
                SimpleMessage(_error!),
              ],
              if (rows.isEmpty) ...[
                const SizedBox(height: 7),
                SimpleMessage(placeholder),
              ],
            ]),
          ),
          SliverPadding(
            padding: simplePadding.copyWith(top: 0),
            sliver: SliverList.builder(
              itemCount: rows.length,
              itemBuilder: (context, index) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: _ConnectionRow(row: rows[index]),
              ),
            ),
          ),
        ],
      );
    },
  );
}

class _ConnectionRow extends StatelessWidget {
  const _ConnectionRow({required this.row});

  final SimpleConnection row;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return SimpleSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: row.destination.isEmpty ? row.host : row.destination,
            child: Text(row.host.isNotEmpty ? row.host : row.destination.isNotEmpty ? row.destination : '—',
              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          const SizedBox(height: 3),
          Row(children: [
            Expanded(child: Text(row.node.isNotEmpty ? row.node : row.tag.isNotEmpty ? row.tag : '—',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant))),
            const SizedBox(width: 8),
            Text('↑ ${simpleBytes(row.upload, trafficRow: true)}', style: TextStyle(fontSize: 11, fontFeatures: numeric, color: context.uploadColor)),
            const SizedBox(width: 8),
            Text('↓ ${simpleBytes(row.download, trafficRow: true)}', style: TextStyle(fontSize: 11, fontFeatures: numeric, color: colors.secondary)),
          ]),
        ],
      ),
    );
  }
}

class SimpleConnection {
  SimpleConnection(Map<String, Object?> json)
      : id = textField(json['id']) ?? (throw BackendFailure.reply),
        destination = textField(json['destination']) ?? '',
        host = textField(json['host']) ?? '',
        node = textField(json['node']) ?? '',
        tag = textField(json['node_tag']) ?? '',
        process = textField(json['process']) ?? '',
        network = textField(json['network']) ?? '',
        upload = integerField(json['upload']) ?? 0,
        download = integerField(json['download']) ?? 0;

  final String id, destination, host, node, tag, process, network;
  final int upload, download;

  String get searchText => '$destination $host $node $process $network'.toLowerCase();
}

/// The preview's existing traffic IPC sends a bounded live list with a revision
/// for row changes and a separate revision for order and removals.
class SimpleLiveConnections {
  int? _revision, _orderRevision;
  List<SimpleConnection> rows = const [];

  Map<String, Object?> get parameters => {
    'tab': 'live',
    if (_revision != null) ...{
      'since_revision': _revision,
      'last_order_revision': _orderRevision,
    },
  };

  void clear() {
    _revision = _orderRevision = null;
    rows = const [];
  }

  void apply(Object? payload) {
    if (payload == null) {
      clear();
      return;
    }
    final batch = responseObject(payload);
    if (batch['unchanged'] == true) return;
    final revision = batch['revision'] as int;
    final orderRevision = batch['order_revision'] as int;
    final full = batch['full'] == true;
    final updates = simpleRows(batch['rows']).map(SimpleConnection.new);
    final byId = {
      if (!full) for (final row in rows) row.id: row,
      for (final row in updates) row.id: row,
    };
    final order = batch['order_ids'];
    final ids = order == null ? rows.map((row) => row.id) : (order as List).cast<String>();
    final seen = <String>{};
    final next = <SimpleConnection>[];
    for (final id in ids) {
      final row = byId[id];
      if (row == null) {
        _revision = _orderRevision = null;
        if (full) throw const FormatException('实时连接快照缺少排序条目');
        return;
      }
      if (seen.add(id)) next.add(row);
    }
    if (order == null && (full || next.length != byId.length)) {
      _revision = _orderRevision = null;
      if (full) throw const FormatException('实时连接快照缺少排序');
      return;
    }
    rows = next;
    _revision = revision;
    _orderRevision = orderRevision;
  }
}
