import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import 'appearance.dart';
import 'backend.dart';
import 'preview_controller.dart';
import 'simple_import.dart';
import 'simple_mihomo.dart';
import 'simple_support.dart';
import 'ui_motion.dart';

enum SimpleNodeSort {
  latency('latency'), byName('name'), defaultOrder('default');

  const SimpleNodeSort(this.wireName);
  final String wireName;

  static SimpleNodeSort fromWire(Object? value) => switch (value) {
    'name' => SimpleNodeSort.byName,
    'default' => SimpleNodeSort.defaultOrder,
    _ => SimpleNodeSort.latency,
  };
}

class SimpleServers extends StatefulWidget {
  const SimpleServers({
    super.key, required this.controller, required this.request,
    this.importUrl, this.importName, this.importToken, this.onImportHandled,
  });

  final PreviewController controller;
  final SimpleRequest request;
  final String? importUrl, importName;
  final Object? importToken;
  final ValueChanged<Object>? onImportHandled;

  @override
  State<SimpleServers> createState() => _SimpleServersState();
}

class _SimpleServersState extends State<SimpleServers> {
  bool _manage = false;
  bool _selecting = false;
  bool _importing = false;
  Object? _openingToken;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.controller.status,
    builder: (context, status, _) {
      final controller = widget.controller;
      final mihomo = !_selecting &&
          (status?.coreType ?? controller.settings['core_type']) == 'mihomo';
      final token = widget.importToken;
      final pending = token != null;
      final visible = TickerMode.of(context);

      if (visible && controller.canAct && !_importing && token != null && _openingToken != token) {
        _openingToken = token;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (!TickerMode.of(this.context) || !identical(widget.importToken, token) ||
              ModalRoute.of(this.context)?.isCurrent == false) {
            _openingToken = null;
            return;
          }
          unawaited(_showImport(token: token));
        });
      }

      final manage = !mihomo || _manage || pending;
      return Column(
        children: [
          if (mihomo)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
              child: SimpleSegments<bool>(
                value: manage,
                options: {
                  false: context.simpleText('策略组', 'Policy groups'),
                  true: context.simpleText('节点管理', 'Manage nodes'),
                },
                label: context.simpleText('节点视图', 'Server view'),
                onChanged: (manage) { setState(() => _manage = manage); },
              ),
            ),
          Expanded(
            child: PreviewPageTransition(
              key: ValueKey(manage),
              animate: visible,
              child: manage
                  ? _SimpleNodeList(
                      controller: controller,
                      request: widget.request,
                      status: status,
                      policyManaged: mihomo,
                      importBusy: _importing,
                      onImport: _showImport,
                      onSelectionBusy: (selecting) => setState(() => _selecting = selecting),
                    )
                  : SimpleMihomo(controller: controller, status: status, request: widget.request),
            ),
          ),
        ],
      );
    },
  );

  Future<void> _showImport({Object? token}) async {
    if (_importing || !widget.controller.canAct) return;
    setState(() {
      _importing = true;
      _manage = true;
    });
    try {
      await showSimpleImport(
        context,
        request: widget.request,
        canWrite: () => widget.controller.canAct,
        settings: widget.controller.settings,
        url: token == null ? null : widget.importUrl,
        name: token == null ? null : widget.importName,
      );
    } finally {
      if (!mounted) return;
      setState(() => _importing = false);
      if (token != null) widget.onImportHandled?.call(token);
    }
  }
}

class _SimpleNodeList extends StatefulWidget {
  const _SimpleNodeList({
    required this.controller, required this.request, required this.status,
    required this.policyManaged, required this.importBusy, required this.onImport,
    required this.onSelectionBusy,
  });

  final PreviewController controller;
  final SimpleRequest request;
  final ProxyStatus? status;
  final bool policyManaged, importBusy;
  final VoidCallback onImport;
  final ValueChanged<bool> onSelectionBusy;

  @override
  State<_SimpleNodeList> createState() => _SimpleNodeListState();
}

enum _NodeAction { edit, copy, qr, delete }

class _SimpleNodeListState extends State<_SimpleNodeList> {
  static const _pageSize = 200;
  List<_SimpleNode> _rows = const [];
  List<_SimpleNode> _customRows = const [];
  final _selected = <String>{};
  final _customReadings = <String, LatencyReading>{};
  final _scroll = ScrollController();
  Set<String> _testing = const {};
  Timer? _policyTimer;
  Map<String, List<String>> _selectedBy = const {};
  Object? _pageKey, _selectionSession;
  bool _busy = false, _loading = false, _loaded = false, _sortSaving = false;
  bool _visible = false, _policyReading = false, _probing = false, _confirming = false;
  int _total = 0;
  Object? _loadError;

  PreviewController get _controller => widget.controller;
  SimpleNodeSort get _sort => SimpleNodeSort.fromWire(_controller.uiPreferences['simple_server_sort']);
  String? get _customId => widget.status?.runtimeProfileId;
  bool get _custom => _customId != null;
  bool get _isProbing => _probing || _controller.probingBatch;
  bool get _canEdit => _controller.canAct && !_busy && !_loading && !_confirming && !widget.importBusy;
  Object get _source => (_controller.backendGeneration, _customId, widget.status?.coreType,
    _custom ? null : _controller.nodes, _sort);
  Object? get _policySession => widget.policyManaged && widget.status?.running == true &&
      widget.status?.outboundMode != 'direct' ? widget.status?.routeKey : null;

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() {});
    _scheduleLoad();
  }

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
    _controller.customLatencyResults.addListener(_onControllerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.of(context);
    _syncPolicy();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(covariant _SimpleNodeList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, _controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      oldWidget.controller.customLatencyResults.removeListener(_onControllerChanged);
      _controller.addListener(_onControllerChanged);
      _controller.customLatencyResults.addListener(_onControllerChanged);
    }
    if (oldWidget.status?.runtimeProfileId != _customId) {
      _customRows = const [];
      _customReadings.clear();
      _selected.clear();
      _rows = const [];
      _total = 0;
      _loaded = false;
    }
    _syncPolicy();
    _scheduleLoad();
  }

  void _scheduleLoad() {
    if (!_visible || !_controller.canRequest || _loading || _busy || _isProbing ||
        widget.importBusy || _pageKey == _source) return;
    final expected = _source;
    _pageKey = expected;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pageKey != expected) return;
      if (!_visible || !_controller.canRequest) {
        _pageKey = null;
        return;
      }
      unawaited(_load(expected: expected));
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _load({bool append = false, Object? expected}) async {
    if (_loading) return;
    final source = expected ?? _source;
    final sort = _sort;
    final customId = _customId;
    final offset = append ? _rows.length : 0;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      List<_SimpleNode> rows;
      int total;
      if (customId != null) {
        final extracted = _customRows.isNotEmpty ? _customRows :
            simpleRows(await widget.request('list_custom_config_nodes', const {})).map(_SimpleNode.new).toList();
        if (!mounted || !_visible || source != _source) return;
        _customRows = extracted;
        final sorted = _sortCustom(extracted, sort);
        total = sorted.length;
        rows = sorted.skip(offset).take(_pageSize).toList();
      } else {
        final page = responseObject(await widget.request('list_nodes_page', {
          'query': '', 'sort_mode': sort.wireName, 'offset': offset, 'limit': _pageSize,
        }));
        if (!mounted || !_visible || source != _source) return;
        total = page['total'] as int;
        if (page['offset'] != offset) throw BackendFailure.reply;
        rows = simpleRows(page['nodes']).map(_SimpleNode.new).toList();
      }
      setState(() {
        _pageKey = source;
        _total = total;
        _rows = append ? [..._rows, ...rows] : rows;
        _loaded = true;
      });
      if (!append && _scroll.hasClients) _scroll.jumpTo(0);
    } on Object catch (error) {
      if (mounted && _visible && source == _source) {
        setState(() => _loadError = error);
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (!_visible) _pageKey = null;
        _scheduleLoad();
      }
    }
  }

  List<_SimpleNode> _sortCustom(List<_SimpleNode> rows, SimpleNodeSort sort) {
    if (sort == SimpleNodeSort.defaultOrder) return rows;
    final sorted = rows.indexed.toList();
    int latencyRank(_SimpleNode row) {
      final reading = _controller.customLatencyResults.value[row.id] ?? _customReadings[row.id];
      if (reading == null) return 2;
      return reading.milliseconds == null ? 1 : 0;
    }
    sorted.sort((a, b) {
      if (sort == SimpleNodeSort.latency) {
        final rank = latencyRank(a.$2).compareTo(latencyRank(b.$2));
        if (rank != 0) return rank;
        final aMs = (_controller.customLatencyResults.value[a.$2.id] ?? _customReadings[a.$2.id])?.milliseconds ?? 0;
        final bMs = (_controller.customLatencyResults.value[b.$2.id] ?? _customReadings[b.$2.id])?.milliseconds ?? 0;
        final latency = aMs.compareTo(bMs);
        if (latency != 0) return latency;
      }
      final name = a.$2.name.toLowerCase().compareTo(b.$2.name.toLowerCase());
      return name == 0 ? a.$1.compareTo(b.$1) : name;
    });
    return sorted.map((entry) => entry.$2).toList(growable: false);
  }

  void _syncPolicy() {
    final session = _policySession;
    if (_selectionSession != session) {
      _selectionSession = session;
      _selectedBy = const {};
      _policyTimer?.cancel();
      _policyTimer = null;
    }
    if (!_visible || session == null) {
      _policyTimer?.cancel();
      _policyTimer = null;
      return;
    }
    _policyTimer ??= Timer(Duration.zero, _readPolicy);
  }

  Future<void> _readPolicy() async {
    _policyTimer = null;
    if (_policyReading || !_visible || _policySession == null) return;
    final session = _policySession;
    _policyReading = true;
    try {
      if (!_controller.canRequest || _busy || _loading || _probing || widget.importBusy) return;
      final groups = decodeSimpleGroups(await widget.request('list_mihomo_proxy_groups', const {}));
      if (!mounted || !_visible || session != _policySession) return;
      final ids = (_controller.nodes ?? const <ProxyNode>[]).map((node) => node.id);
      setState(() => _selectedBy = simpleMihomoSelections(groups, ids));
    } on Object {
      if (mounted && _visible && session == _policySession) setState(() => _selectedBy = const {});
    } finally {
      _policyReading = false;
      if (mounted && _visible && _policySession != null) {
        _policyTimer?.cancel();
        _policyTimer = Timer(Duration(milliseconds: session == _policySession ? 2000 : 0), _readPolicy);
      }
    }
  }

  Future<void> _changeSort(SimpleNodeSort sort) async {
    if (sort == _sort || _sortSaving) return;
    setState(() => _sortSaving = true);
    try {
      await _controller.updateUiPreferences({'simple_server_sort': sort.wireName});
      if (!mounted) return;
      setState(_selected.clear);
      _scheduleLoad();
    } on Object catch (error) {
      if (mounted && _visible) await showSimpleError(context, error);
    } finally {
      if (mounted) setState(() => _sortSaving = false);
    }
  }

  Future<List<String>> _ids({bool sorted = false}) async =>
      (await widget.request('list_node_ids', {
        'query': '', if (sorted) 'sort_mode': _sort.wireName,
      }) as List).cast<String>();

  Future<void> _test({List<String>? ids}) async {
    if (!_canEdit || _isProbing) return;
    final customId = _customId;
    setState(() {
      _probing = true;
      _testing = ids?.toSet() ?? _rows.map((node) => node.id).toSet();
    });
    try {
      if (customId != null) {
        final customIds = _customRows.isNotEmpty
            ? _customRows.map((node) => node.id)
            : _rows.map((node) => node.id);
        final results = await _controller.testCustomNodes(ids: customIds, timeoutMs: 3000);
        if (!mounted || customId != _customId) return;
        _customReadings.addAll(results);
      } else {
        final targets = ids ?? await _ids(sorted: true);
        if (!mounted || !_visible || _custom) return;
        setState(() => _testing = const {});
        await _controller.testNodes(targets);
      }
    } on Object catch (error) {
      if (mounted && _visible) await showSimpleError(context, error);
    } finally {
      if (mounted) {
        setState(() {
          _probing = false;
          _testing = const {};
          _pageKey = null;
        });
        _scheduleLoad();
      }
    }
  }

  Future<void> _select(_SimpleNode node) async {
    if (!_canEdit || _custom || widget.policyManaged || node.id == widget.status?.currentNodeId) return;
    widget.onSelectionBusy(true);
    setState(() => _busy = true);
    try {
      await _controller.selectNode(node.id);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        widget.onSelectionBusy(false);
        _scheduleLoad();
      }
    }
  }

  Future<void> _chooseAll() async {
    if (!_canEdit || _custom) return;
    setState(() => _busy = true);
    try {
      final ids = await _ids();
      if (mounted) setState(() => _selected..clear()..addAll(ids));
    } on Object catch (error) {
      if (mounted && _visible) await showSimpleError(context, error);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _scheduleLoad();
      }
    }
  }

  Future<void> _delete(List<String> ids) async {
    if (!_canEdit || _custom || ids.isEmpty) return;
    setState(() => _confirming = true);
    final count = ids.length;
    final name = _rows.where((node) => node.id == ids.first).firstOrNull?.name ?? ids.first;
    final confirmed = await simpleConfirm(context,
      count == 1 ? context.simpleText('删除节点「$name」？', 'Delete “$name”?')
          : context.simpleText('删除所选的 $count 个节点？', 'Delete $count selected servers?'),
      context.simpleText('删除', 'Delete'));
    if (!mounted) return;
    setState(() => _confirming = false);
    if (!confirmed || !_canEdit || _custom) return;
    setState(() => _busy = true);
    try {
      if (await _controller.deleteNodes(ids) && mounted) setState(() => _selected.removeAll(ids));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _scheduleLoad();
      }
    }
  }

  Future<void> _menu(_SimpleNode node, Offset? point, BuildContext anchor) async {
    if (!_canEdit || _custom) return;
    final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final box = anchor.findRenderObject()! as RenderBox;
    final local = overlay.globalToLocal(point ?? box.localToGlobal(box.size.bottomRight(Offset.zero)));
    final action = await showMenu<_NodeAction>(
      context: context,
      position: RelativeRect.fromSize(local & Size.zero, overlay.size),
      popUpAnimationStyle: PreviewMotion.popupStyle(context),
      items: [
        PopupMenuItem(value: _NodeAction.edit, enabled: node.protocol != 'unknown',
          child: Text(context.simpleText('编辑本地节点', 'Edit local node'))),
        PopupMenuItem(value: _NodeAction.copy, child: Text(context.simpleText('复制分享链接', 'Copy share link'))),
        PopupMenuItem(value: _NodeAction.qr, child: Text(context.simpleText('显示二维码', 'Show QR code'))),
        PopupMenuItem(value: _NodeAction.delete, child: Text(context.simpleText('删除节点', 'Delete server'),
          style: TextStyle(color: context.colors.error))),
      ],
    );
    if (!mounted || !_visible || !_canEdit || action == null) return;
    switch (action) {
      case _NodeAction.copy:
        await _controller.copyNodeLink(node.id);
      case _NodeAction.delete:
        await _delete([node.id]);
      case _NodeAction.edit:
        try {
          await showSimpleLocalEditor(context, request: widget.request,
            settings: _controller.settings,
            canWrite: () => _controller.canAct && !_custom,
            onDelete: (id) => _controller.deleteNodes([id]),
            id: node.id, subscriptionId: node.subscriptionId,
            subscriptionName: node.subscriptionName, name: node.name);
        } on Object catch (error) {
          if (mounted && _visible) await showSimpleError(context, error);
        } finally {
          if (mounted) {
            _pageKey = null;
            _scheduleLoad();
          }
        }
      case _NodeAction.qr:
        await _showQr(node);
    }
  }

  Future<void> _showQr(_SimpleNode node) async {
    try {
      final uri = textField(await widget.request('share_node', {'id': node.id}));
      if (uri == null) throw BackendFailure.reply;
      final image = QrImage(QrCode.fromData(data: uri, errorCorrectLevel: QrErrorCorrectLevel.M));
      if (!mounted || !_visible) return;
      final close = context.simpleText('关闭', 'Close');
      final copy = context.simpleText('复制链接', 'Copy link');
      await showDialog<void>(
        context: context,
        animationStyle: PreviewMotion.dialogStyle(context),
        builder: (dialog) => AlertDialog(
          title: Text(node.name),
          content: Center(widthFactor: 1, heightFactor: 1,
            child: Semantics(
              image: true, label: context.simpleText('节点分享二维码', 'Server share QR code'),
              child: CustomPaint(size: const Size.square(244), painter: _QrPainter(image)),
            )),
          actions: [
            TextButton(onPressed: () => _controller.copyNodeLink(node.id), child: Text(copy)),
            TextButton(onPressed: () => Navigator.of(dialog).pop(), child: Text(close)),
          ],
        ),
      );
    } on Object catch (error) {
      if (mounted && _visible) await showSimpleError(context, error);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _controller.customLatencyResults.removeListener(_onControllerChanged);
    _policyTimer?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final currentId = widget.status?.currentNodeId;
    final count = _selected.length;
    final subtitle = context.simpleText('选择代理节点 · $_total 个节点', 'Select a proxy server · $_total servers');
    final coreLabel = widget.status?.coreType == 'xray'
        ? context.simpleText('Xray 使用内核真实延迟测速。', 'Xray measures latency through its core.')
        : context.simpleText('测试真实延迟', 'Test real latency');
    final sortLabel = context.simpleText('节点排序', 'Server sort');
    return Focus(
      onKeyEvent: (_, event) {
        final keyboard = HardwareKeyboard.instance;
        if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.keyA ||
            (!keyboard.isControlPressed && !keyboard.isMetaPressed) || keyboard.isAltPressed ||
            keyboard.isShiftPressed || simpleEditingText() || !_canEdit || _custom ||
            ModalRoute.of(context)?.isCurrent == false) return KeyEventResult.ignored;
        unawaited(_chooseAll());
        return KeyEventResult.handled;
      },
      child: CustomScrollView(
        controller: _scroll,
        slivers: [
          SliverPadding(
            padding: simplePadding.copyWith(bottom: 6),
            sliver: SliverList.list(children: [
              if (_custom) ...[
                SimpleMessage(context.simpleText('自定义配置的节点为只读。', 'Custom configuration servers are read-only.')),
                const SizedBox(height: 9),
              ],
              SimpleHeader(context.simpleText('节点', 'Servers'), subtitle,
                action: Wrap(spacing: 6, runSpacing: 6, children: [
                  Tooltip(
                    message: coreLabel,
                    child: FilledButton.icon(
                      onPressed: _canEdit && !_isProbing && _total > 0 ? () => unawaited(_test()) : null,
                      icon: const Icon(Icons.bolt_rounded, size: 17),
                      label: Text(_isProbing ? context.simpleText('测速中…', 'Testing…') : context.simpleText('真实延迟', 'Real latency')),
                    ),
                  ),
                  OutlinedButton(
                    onPressed: _canEdit ? widget.onImport : null,
                    child: Text(context.simpleText('添加配置', 'Add profile')),
                  ),
                ])),
              if (count > 0 && !_custom) ...[
                const SizedBox(height: 8),
                SimpleSurface(child: Wrap(
                  spacing: 5, runSpacing: 3, crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(context.simpleText('已选 $count 项', '$count selected')),
                    TextButton(onPressed: _canEdit && !_isProbing ? () => unawaited(_test(ids: _selected.toList())) : null,
                      child: Text(context.simpleText('测速', 'Test'))),
                    TextButton(onPressed: _canEdit ? () => unawaited(_delete(_selected.toList())) : null,
                      child: Text(context.simpleText('删除', 'Delete'), style: TextStyle(color: colors.error))),
                    TextButton(onPressed: _busy ? null : () => setState(_selected.clear),
                      child: Text(context.simpleText('清空选择', 'Clear'))),
                  ],
                )),
              ],
              if (widget.status?.transitioning == true && _busy) ...[
                const SizedBox(height: 7),
                SimpleMessage(context.simpleText('正在切换节点…', 'Switching servers…')),
              ],
              const SizedBox(height: 8),
              Row(children: [
                Text(sortLabel, style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant)),
                const SizedBox(width: 8),
                Expanded(child: SimpleSegments<SimpleNodeSort>(
                  value: _sort, label: sortLabel, onChanged: _sortSaving || _loading || _isProbing || _busy ? null : _changeSort,
                  options: {
                    SimpleNodeSort.latency: context.simpleText('延迟', 'Latency'),
                    SimpleNodeSort.byName: context.simpleText('名称', 'Name'),
                    SimpleNodeSort.defaultOrder: context.simpleText('默认', 'Default'),
                  },
                )),
              ]),
              if (_loadError case final error?) ...[
                const SizedBox(height: 7),
                SimpleMessage(simpleError(context, error)),
                TextButton(onPressed: _loading ? null : () => unawaited(_load()),
                  child: Text(context.simpleText('重试', 'Retry'))),
              ] else if (_rows.isEmpty) ...[
                const SizedBox(height: 7),
                SimpleMessage(!_loaded || _loading ? context.simpleText('正在读取节点…', 'Loading servers…')
                    : _custom ? context.simpleText('自定义配置没有可列出的节点。', 'No servers found in the custom configuration.')
                    : context.simpleText('暂无节点，请先添加配置。', 'Add a profile to load servers.')),
              ],
            ]),
          ),
          SliverPadding(
            padding: simplePadding.copyWith(top: 0, bottom: 0),
            sliver: SliverList.builder(
              itemCount: _rows.length,
              itemBuilder: (context, index) {
                final node = _rows[index];
                final groups = _selectedBy[node.id] ?? const [];
                return Padding(
                  key: ValueKey(node.id),
                  padding: const EdgeInsets.only(bottom: 5),
                  child: _row(node, widget.policyManaged ? groups.isNotEmpty : node.id == currentId, groups),
                );
              },
            ),
          ),
          SliverPadding(
            padding: simplePadding.copyWith(top: 0),
            sliver: SliverToBoxAdapter(
              child: _rows.length < _total
                  ? Center(
                    child: TextButton(
                      onPressed: _canEdit && _pageKey == _source ? () => unawaited(_load(append: true)) : null,
                      child: Text(_loading ? context.simpleText('加载中…', 'Loading…') :
                        context.simpleText('加载更多（${_rows.length}/$_total）', 'Load more (${_rows.length}/$_total)')),
                    ),
                  ) : null,
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(_SimpleNode node, bool active, List<String> groups) {
    final colors = context.colors;
    final selected = _selected.contains(node.id);
    final reading = _custom
        ? (_controller.customLatencyResults.value[node.id] ?? _customReadings[node.id])
        : (_controller.readingFor(node.id) ?? node.toReading());
    final latency = reading?.milliseconds;
    final failed = reading?.hasError ?? false;
    final testing = _testing.contains(node.id) ||
        _controller.probingNodeIds.contains(node.id) ||
        _controller.testingNode == node.id;
    final latencyLabel = failed
        ? (reading?.failureLabel(english: context.simpleText('0', '1') == '1') ??
            context.simpleText('超时', 'Timeout'))
        : latency == null
            ? '—'
            : '${reading?.isTcp == true ? 'TCP ' : ''}$latency ms';
    final testLabel = context.simpleText('测试 ${node.name} 延迟', 'Test ${node.name} latency');
    final selectLabel = context.simpleText('切换到 ${node.name}', 'Switch to ${node.name}');
    final policyLabel = context.simpleText('由策略组选中', 'Selected by policy');
    return SimpleSurface(
      active: active,
      selected: selected,
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      child: Builder(builder: (rowContext) => InkWell(
        onTap: _custom || !_canEdit ? null : () {
          final keyboard = HardwareKeyboard.instance;
          if (!keyboard.isControlPressed && !keyboard.isMetaPressed) return;
          setState(() { if (!_selected.add(node.id)) _selected.remove(node.id); });
        },
        onSecondaryTapDown: _custom || !_canEdit ? null : (event) {
          unawaited(_menu(node, event.globalPosition, rowContext));
        },
        child: Row(children: [
          Semantics(
            selected: active,
            child: IconButton(
              tooltip: widget.policyManaged ? policyLabel : selectLabel,
              onPressed: !_canEdit || _custom || widget.policyManaged ? null : () => unawaited(_select(node)),
              icon: Icon(active ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 16,
                color: active ? colors.primary : colors.onSurfaceVariant),
              visualDensity: VisualDensity.compact,
            ),
          ),
          Text(node.protocol.toUpperCase(),
            style: TextStyle(fontSize: 10, color: colors.onSurfaceVariant, fontFeatures: numeric, fontWeight: FontWeight.w700)),
          const SizedBox(width: 7),
          Expanded(
            child: Tooltip(
              message: groups.isEmpty ? node.name : '${node.name} · ${groups.join('、')}',
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(node.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                if (groups.isNotEmpty) Text('$policyLabel · ${groups.join('、')}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 10, color: colors.primary)),
              ]),
            ),
          ),
          Semantics(
            label: testLabel,
            child: TextButton(
              onPressed: _canEdit && !_custom && !_isProbing ? () => unawaited(_test(ids: [node.id])) : null,
              style: TextButton.styleFrom(minimumSize: const Size(58, 36),
                padding: const EdgeInsets.symmetric(horizontal: 3), visualDensity: VisualDensity.compact),
              child: testing
                  ? const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.5))
                  : Text(latencyLabel, style: TextStyle(
                    fontSize: 11, fontFeatures: numeric,
                    color: failed ? colors.error : latency == null ? colors.onSurfaceVariant : colors.primary,
                  )),
            ),
          ),
          if (!_custom)
            Builder(builder: (buttonContext) => IconButton(
              tooltip: context.simpleText('节点操作', 'Server actions'),
              onPressed: _canEdit ? () => unawaited(_menu(node, null, buttonContext)) : null,
              icon: const Icon(Icons.more_horiz, size: 16),
              visualDensity: VisualDensity.compact,
            )),
        ]),
      )),
    );
  }
}

final class _SimpleNode {
  _SimpleNode(Map<String, Object?> raw)
      : id = textField(raw['id']) ?? (throw BackendFailure.reply),
        name = textField(raw['name']) ?? '—',
        protocol = textField(raw['protocol']) ?? 'unknown',
        subscriptionId = textField(raw['subscription_id']),
        subscriptionName = textField(raw['subscription_name']),
        latencyError = textField(raw['latency_error']),
        latencyMethod = textField(raw['latency_method']),
        latencyAt = integerField(raw['latency_at']),
        latency = integerField(raw['latency_ms']);

  final String id, name, protocol;
  final String? subscriptionId, subscriptionName, latencyError, latencyMethod;
  final int? latencyAt, latency;

  LatencyReading? toReading() {
    if (latency == null &&
        latencyError == null &&
        latencyMethod != 'unsupported' &&
        latencyAt == null) {
      return null;
    }
    return LatencyReading(
      milliseconds: latency,
      testedAt: latencyAt,
      method: latencyMethod,
      errorCode: latencyError,
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.image);

  final QrImage image;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.white);
    final side = math.min(size.width, size.height);
    final scale = side / (image.moduleCount + 8);
    final left = (size.width - side) / 2 + 4 * scale;
    final top = (size.height - side) / 2 + 4 * scale;
    final blocks = Path();
    for (var y = 0; y < image.moduleCount; y++) {
      for (var x = 0; x < image.moduleCount; x++) {
        if (image.isDark(y, x)) blocks.addRect(Rect.fromLTWH(left + x * scale, top + y * scale, scale, scale));
      }
    }
    canvas.drawPath(blocks, Paint()..color = Colors.black..isAntiAlias = false);
  }

  @override
  bool shouldRepaint(covariant _QrPainter oldDelegate) => !identical(image, oldDelegate.image);
}
