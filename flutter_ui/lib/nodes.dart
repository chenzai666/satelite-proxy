import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr/qr.dart';

import 'appearance.dart';
import 'backend.dart';
import 'l10n.dart';
import 'node_editor.dart';
import 'node_editor_draft.dart';
import 'node_groups.dart';
import 'node_reorder.dart';
import 'preview_controller.dart';
import 'simple_mihomo.dart';
import 'simple_support.dart';
import 'ui_motion.dart';

enum NodeSort {
  original('默认顺序', 'Original'),
  name('节点名称', 'Name'),
  latency('延迟', 'Latency');

  const NodeSort(this.label, this.en);
  final String label;
  final String en;
  String localized(BuildContext context) => context.tr(label, en);
}

class NodesPage extends StatefulWidget {
  const NodesPage({
    super.key,
    required this.controller,
    required this.search,
    required this.searchFocus,
    required this.favoritesOnly,
    required this.onFavoritesChanged,
    required this.sort,
    required this.onSort,
    required this.grid,
    required this.onGrid,
    this.readOnly = false,
    this.groupBy = NodeGroupBy.defaultOrder,
    this.onGroupBy,
    this.collapsedGroups = const {},
    this.onCollapsedGroups,
    this.onTestNodes,
    this.onPingNodes,
    this.onCopyNodes,
    this.onDeleteNodes,
    this.onReorderNodes,
    this.onAppendClipboard,
    this.onNodeEditorRequest,
    this.onMihomoRequest,
  });

  final PreviewController controller;
  final TextEditingController search;
  final FocusNode searchFocus;
  final bool favoritesOnly;
  final ValueChanged<bool> onFavoritesChanged;
  final NodeSort sort;
  final ValueChanged<NodeSort> onSort;
  final bool grid;
  final ValueChanged<bool> onGrid;
  final bool readOnly;
  final NodeGroupBy groupBy;
  final ValueChanged<NodeGroupBy>? onGroupBy;
  final Set<String> collapsedGroups;
  final ValueChanged<Set<String>>? onCollapsedGroups;
  final Future<Map<String, LatencyReading>> Function(List<String>)? onTestNodes;
  final Future<Map<String, LatencyReading>> Function(List<String>)? onPingNodes;
  final Future<bool> Function(List<String>)? onCopyNodes;
  final Future<bool> Function(List<String>)? onDeleteNodes;
  final Future<bool> Function(List<String>)? onReorderNodes;
  final Future<int?> Function(String content, {String? subscriptionId})? onAppendClipboard;
  final NodeEditorRequest? onNodeEditorRequest;
  final SimpleRequest? onMihomoRequest;

  @override
  State<NodesPage> createState() => _NodesPageState();
}

class _NodesPageState extends State<NodesPage> {
  final _pageFocus = FocusNode(debugLabel: '节点页');
  final _scrollController = ScrollController();
  GlobalKey? _locateKey;
  String? _pendingLocateId;
  String? _flashNodeId;
  Timer? _locateFlashTimer;
  final _selected = <String>{};
  final _readings = <String, LatencyReading>{};
  Set<String> _testing = const {};
  bool _batchMode = false;
  bool _mihomoManageNodes = false;
  bool _mutating = false;
  bool _copying = false;
  bool _confirming = false;
  bool _editing = false;
  late int _generation;
  List<ProxyNode>? _nodesSnapshot;
  late String _searchText;
  List<ProxyNode> _latestVisible = const [];
  List<String> _latestSelected = const [];

  PreviewController get controller => widget.controller;

  bool get _readOnly {
    final source = controller.settings['runtime_source'];
    return widget.readOnly ||
        controller.status.value?.runtimeProfileId != null ||
        (source is String &&
            source.trim().startsWith('singbox:') &&
            source.trim().substring('singbox:'.length).trim().isNotEmpty);
  }

  bool get _isMihomo =>
      !_readOnly &&
      (controller.status.value?.coreType ?? controller.settings['core_type']) == 'mihomo' &&
      widget.onMihomoRequest != null;

  bool get _changing => _mutating || _confirming || _editing;
  bool get _canBatch => !_readOnly && controller.canAct && !_changing;
  bool get _isProbing => _testing.isNotEmpty || controller.probingBatch;
  int get _probingCount =>
      _testing.isNotEmpty ? _testing.length : controller.probingNodeIds.length;
  bool _isNodeTesting(String id) =>
      _testing.contains(id) ||
      controller.probingNodeIds.contains(id) ||
      controller.testingNode == id;
  bool get _canDrag =>
      _canBatch &&
      !_copying &&
      !_isProbing &&
      widget.onReorderNodes != null &&
      widget.groupBy == NodeGroupBy.defaultOrder;

  void _controllerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _generation = controller.backendGeneration;
    _nodesSnapshot = controller.nodes;
    _searchText = widget.search.text;
    controller.addListener(_controllerChanged);
    widget.search.addListener(_searchChanged);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
  }

  @override
  void didUpdateWidget(NodesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.search != widget.search) {
      oldWidget.search.removeListener(_searchChanged);
      widget.search.addListener(_searchChanged);
      _searchText = widget.search.text;
      _selected.clear();
    }
    if (!identical(oldWidget.controller, controller)) {
      oldWidget.controller.removeListener(_controllerChanged);
      controller.addListener(_controllerChanged);
    }
    if (!identical(oldWidget.controller, controller) ||
        _generation != controller.backendGeneration) {
      _generation = controller.backendGeneration;
      _selected.clear();
      _readings.clear();
    }
    if (_readOnly || oldWidget.favoritesOnly != widget.favoritesOnly) {
      _selected.clear();
      if (_readOnly) _batchMode = false;
    }
    if (oldWidget.grid != widget.grid || oldWidget.groupBy != widget.groupBy) {
      _pendingLocateId = null;
      _locateKey = null;
    }
    if (!identical(_nodesSnapshot, controller.nodes)) {
      _nodesSnapshot = controller.nodes;
      final nodes = _nodesSnapshot ?? const <ProxyNode>[];
      final ids = _matchingNodes(nodes).map((node) => node.id).toSet();
      final allIds = nodes.map((node) => node.id).toSet();
      _selected.removeWhere((id) => !ids.contains(id));
      _readings.removeWhere((id, _) => !allIds.contains(id));
      if (_pendingLocateId != null && !allIds.contains(_pendingLocateId)) {
        _pendingLocateId = null;
        _locateKey = null;
      }
    }
  }

  @override
  void dispose() {
    _locateFlashTimer?.cancel();
    _scrollController.dispose();
    controller.removeListener(_controllerChanged);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    widget.search.removeListener(_searchChanged);
    _pageFocus.dispose();
    super.dispose();
  }

  Future<void> _locateCurrentNode() async {
    final currentId = controller.status.value?.currentNodeId;
    if (currentId == null || currentId.isEmpty) {
      _notice(context.tr('当前未选择节点。', 'No current node selected.'));
      return;
    }
    final allNodes = controller.nodes ?? const <ProxyNode>[];
    if (!allNodes.any((node) => node.id == currentId)) {
      _notice(context.tr('当前节点不在列表中。', 'Current node is not in the list.'));
      return;
    }
    if (widget.search.text.isNotEmpty) {
      widget.search.clear();
    }
    if (widget.favoritesOnly) {
      widget.onFavoritesChanged(false);
    }
    if (widget.groupBy != NodeGroupBy.defaultOrder) {
      final groups = groupNodes(allNodes, widget.groupBy, english: context.isEn);
      for (final group in groups) {
        if (group.nodes.any((node) => node.id == currentId) &&
            widget.collapsedGroups.contains(group.key)) {
          final next = Set<String>.of(widget.collapsedGroups)..remove(group.key);
          widget.onCollapsedGroups?.call(next);
          break;
        }
      }
    }
    setState(() {
      _pendingLocateId = currentId;
      _locateKey = GlobalKey();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _performLocate(currentId, attempt: 0));
  }

  double _estimateNodeScrollOffset(String id) {
    final allNodes = controller.nodes ?? const <ProxyNode>[];
    final list = _sortVisible(_matchingNodes(allNodes).toList(growable: false));
    final useGrid = widget.grid &&
        MediaQuery.sizeOf(context).width >= 680 &&
        MediaQuery.textScalerOf(context).scale(1) <= 1.25;
    final columns = useGrid
        ? ((MediaQuery.sizeOf(context).width - 240) / 248).floor().clamp(1, 5)
        : 1;
    double offset = 120.0;
    if (widget.groupBy == NodeGroupBy.defaultOrder) {
      final index = list.indexWhere((n) => n.id == id);
      if (index > 0) {
        offset += useGrid ? (index ~/ columns) * 122.0 : index * 52.0;
      }
      return offset;
    }
    final groups = groupNodes(list, widget.groupBy, english: context.isEn);
    for (final group in groups) {
      offset += 42.0;
      final index = group.nodes.indexWhere((n) => n.id == id);
      if (index >= 0) {
        if (index > 0) {
          offset += useGrid ? (index ~/ columns) * 122.0 : index * 52.0;
        }
        return offset;
      }
      if (!widget.collapsedGroups.contains(group.key)) {
        final rows = useGrid ? ((group.nodes.length + columns - 1) ~/ columns) : group.nodes.length;
        offset += (useGrid ? rows * 122.0 : rows * 52.0) + 10.0;
      }
    }
    return offset;
  }

  void _performLocate(String id, {required int attempt}) {
    if (!mounted || _pendingLocateId != id) return;
    final ctx = _locateKey?.currentContext;
    if (ctx != null) {
      _locateFlashTimer?.cancel();
      setState(() {
        _pendingLocateId = null;
        _locateKey = null;
        _flashNodeId = id;
      });
      _locateFlashTimer = Timer(const Duration(milliseconds: 1600), () {
        if (mounted && _flashNodeId == id) {
          setState(() => _flashNodeId = null);
        }
      });
      unawaited(Scrollable.ensureVisible(
        ctx,
        alignment: 0.4,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ));
      return;
    }
    if (_scrollController.hasClients && attempt < 2) {
      final target = _estimateNodeScrollOffset(id)
          .clamp(0.0, _scrollController.position.maxScrollExtent);
      _scrollController.jumpTo(target);
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _performLocate(id, attempt: attempt + 1),
      );
      return;
    }
    setState(() {
      _pendingLocateId = null;
      _locateKey = null;
    });
  }

  void _searchChanged() {
    if (_searchText == widget.search.text) return;
    setState(() {
      _searchText = widget.search.text;
      _selected.clear();
    });
  }

  String get _query => _searchText.trim().toLowerCase();

  Iterable<ProxyNode> _matchingNodes(List<ProxyNode> nodes) => nodes.where((node) {
    final query = _query;
    return (_readOnly || !widget.favoritesOnly || node.favorite) &&
        (query.isEmpty ||
            node.name.toLowerCase().contains(query) ||
            node.protocol?.toLowerCase().contains(query) == true ||
            node.server?.toLowerCase().contains(query) == true ||
            node.subscription?.toLowerCase().contains(query) == true);
  });

  LatencyReading? _readingFor(ProxyNode node) =>
      _readings[node.id] ?? controller.readingFor(node.id);

  String _nodeName(String id) {
    for (final node in controller.nodes ?? const <ProxyNode>[]) {
      if (node.id == id) return node.name;
    }
    return id;
  }

  void _handleCardTap(ProxyNode node) {
    if (_readOnly || _changing) return;
    _pageFocus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    if (_batchMode || keyboard.isControlPressed || keyboard.isMetaPressed) {
      _toggleSelection(node.id);
    } else {
      setState(() {
        _selected
          ..clear()
          ..add(node.id);
      });
    }
  }

  void _toggleSelection(String id) {
    if (_readOnly || _changing) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _selectAll(List<ProxyNode> visible) {
    if (_readOnly || _changing) return;
    setState(() {
      _batchMode = true;
      _selected
        ..clear()
        ..addAll(visible.map((node) => node.id));
    });
  }

  Set<String> _selectedSubscriptionIds(List<ProxyNode> visible) => {
    for (final node in visible)
      if (_selected.contains(node.id) && node.subscriptionId != null) node.subscriptionId!,
  };

  Future<void> _pasteNodes(List<ProxyNode> visible) async {
    final append = widget.onAppendClipboard;
    if (!_canBatch || append == null) return;
    final selectedSubs = _selectedSubscriptionIds(visible);
    if (selectedSubs.length > 1) {
      _notice(context.tr(
        '已选节点属于多个配置，请先取消跨配置选择后再粘贴。',
        'Selected nodes belong to multiple profiles.',
      ));
      return;
    }
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (text == null || text.isEmpty) {
      if (mounted) _notice(context.tr('剪贴板里没有节点分享链接。', 'Clipboard has no node links.'));
      return;
    }
    setState(() => _mutating = true);
    try {
      await append(text, subscriptionId: selectedSubs.length == 1 ? selectedSubs.single : null);
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted ||
        !TickerMode.of(context) ||
        (_isMihomo && !_mihomoManageNodes) ||
        event is! KeyDownEvent ||
        _readOnly ||
        _changing ||
        ModalRoute.of(context)?.isCurrent == false ||
        widget.searchFocus.hasFocus ||
        simpleEditingText()) {
      return false;
    }
    final keyboard = HardwareKeyboard.instance;
    final modifier = keyboard.isControlPressed || keyboard.isMetaPressed;
    if (modifier &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed &&
        event.logicalKey == LogicalKeyboardKey.keyA) {
      _selectAll(_latestVisible);
      return true;
    }
    if (modifier &&
        !keyboard.isAltPressed &&
        !keyboard.isShiftPressed &&
        event.logicalKey == LogicalKeyboardKey.keyV &&
        widget.onAppendClipboard != null &&
        _canBatch) {
      unawaited(_pasteNodes(_latestVisible));
      return true;
    }
    if (_latestSelected.isEmpty ||
        !_canBatch ||
        _copying ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return false;
    }
    if (modifier &&
        event.logicalKey == LogicalKeyboardKey.keyC &&
        widget.onCopyNodes != null) {
      unawaited(_copy(_latestSelected));
      return true;
    }
    if (!modifier &&
        event.logicalKey == LogicalKeyboardKey.delete &&
        widget.onDeleteNodes != null) {
      unawaited(_delete(_latestSelected));
      return true;
    }
    return false;
  }

  Future<void> _probe(List<String> ids, {required bool ping}) async {
    final run = ping ? widget.onPingNodes : widget.onTestNodes;
    if (!_canBatch || ids.isEmpty || _isProbing) return;
    if (run == null) {
      if (!ping && ids.length == 1) await controller.testNode(ids.single);
      return;
    }
    final usesController =
        run == controller.testNodes || run == controller.pingNodes;
    if (usesController) {
      await run(ids);
      return;
    }
    final generation = _generation;
    setState(() => _testing = ids.toSet());
    try {
      final readings = await run(ids);
      if (mounted && _generation == generation) {
        setState(() => _readings.addAll(readings));
      }
    } on BackendFailure {
      if (mounted) {
        _notice(ping
            ? context.tr('TCP Ping 检测失败，请稍后重试。', 'TCP Ping failed. Retry shortly.')
            : context.tr('节点检测失败，请稍后重试。', 'Latency test failed. Retry shortly.'));
      }
    } finally {
      if (mounted) setState(() => _testing = const {});
    }
  }

  Future<void> _copy(List<String> ids) async {
    final run = widget.onCopyNodes;
    if (!_canBatch || _copying || ids.isEmpty || run == null) return;
    setState(() => _copying = true);
    try {
      await run(ids);
    } on BackendFailure {
      if (mounted) {
        _notice(context.tr('无法复制所选节点的分享链接。', 'Failed to copy selected share links.'));
      }
    } finally {
      if (mounted) setState(() => _copying = false);
    }
  }

  Future<void> _showQr(ProxyNode node) async {
    final uri = await controller.shareNodeUri(node.id);
    if (!mounted || uri == null) return;
    await showDialog<void>(
      context: context,
      animationStyle: PreviewMotion.dialogStyle(context),
      builder: (dialog) => _NodeQrDialog(name: node.name, uri: uri),
    );
  }

  Future<void> _delete(List<String> ids) async {
    final run = widget.onDeleteNodes;
    if (!_canBatch || _copying || ids.isEmpty || run == null) return;
    final generation = _generation;
    final preview = controller;
    final previousNodes = preview.nodes;
    var submitted = false;
    var succeeded = false;
    final title = ids.length == 1
        ? context.tr('删除节点', 'Delete node')
        : context.tr('删除所选节点', 'Delete selected nodes');
    final question = ids.length == 1
        ? context.tr('确定从此订阅中删除“${_nodeName(ids.single)}”吗？',
            'Delete "${_nodeName(ids.single)}" from this profile?')
        : context.tr('确定删除已选的 ${ids.length} 个节点吗？',
            'Delete ${ids.length} selected nodes?');
    setState(() => _confirming = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(title),
          scrollable: true,
          content: Text(
            '$question ${context.tr('这是本地删除。如果订阅源仍包含该节点，刷新订阅后节点会重新出现。', 'This removes the node locally. Refreshing the remote profile may restore it.')}',
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(context.tr('取消', 'Cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: dialogContext.colors.error,
                foregroundColor: dialogContext.colors.onError,
              ),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(context.tr('删除', 'Delete')),
            ),
          ],
        ),
      );
      if (!mounted ||
          confirmed != true ||
          generation != _generation ||
          _readOnly ||
          !controller.canAct) return;
      setState(() {
        _confirming = false;
        _mutating = true;
      });
      submitted = true;
      succeeded = await run(ids);
      if (succeeded && mounted && generation == _generation) {
        setState(() => _selected.removeAll(ids));
      }
    } on BackendFailure {
      if (mounted) {
        _notice(context.tr('删除操作未完成，请刷新节点和代理状态。', 'Delete failed. Refresh nodes and retry.'));
      }
    } finally {
      if (submitted &&
          !succeeded &&
          preview.backendGeneration == generation &&
          identical(preview.nodes, previousNodes)) {
        await preview.refreshNodes();
      }
      if (mounted) {
        setState(() {
          _confirming = false;
          _mutating = false;
        });
      }
    }
  }

  Future<void> _reorder(
    List<ProxyNode> visible,
    String source,
    String target,
    bool after,
  ) async {
    final run = widget.onReorderNodes;
    if (!_canDrag || run == null) return;
    final order = reorderedNodeIds(visible.map((node) => node.id), source, target, after);
    if (order == null) return;
    final generation = _generation;
    setState(() => _mutating = true);
    try {
      if (await run(order) && mounted && generation == _generation) {
        widget.onSort(NodeSort.original);
      }
    } on BackendFailure {
      if (mounted) _notice(context.tr('节点排序失败，请刷新后重试。', 'Failed to reorder nodes.'));
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _openEditor([ProxyNode? node]) async {
    final request = widget.onNodeEditorRequest;
    if (!_canBatch ||
        request == null ||
        (node != null && !nodeProtocols.containsKey(node.protocol))) return;
    final preview = controller;
    final generation = preview.backendGeneration;
    final delete = widget.onDeleteNodes;
    bool canWrite() =>
        mounted &&
        identical(preview, controller) &&
        generation == preview.backendGeneration &&
        !_readOnly &&
        preview.canAct;

    setState(() => _editing = true);
    try {
      final result = await showNodeEditor(
        context,
        settings: controller.settings,
        nodeId: node?.id,
        nodeName: node?.name,
        subscription: node?.subscription,
        canWrite: canWrite,
        request: (method, params) async {
          if (!canWrite()) throw BackendFailure.unavailable;
          final reply = await request(method, params);
          if (mounted &&
              identical(preview, controller) &&
              generation == preview.backendGeneration &&
              method == NodeEditorMethod.update &&
              node != null &&
              reply is Map<String, Object?> &&
              reply['ok'] == true) {
            setState(() => _readings.remove(node.id));
          }
          return reply;
        },
        onDelete: node == null || delete == null
            ? null
            : () async {
                if (!canWrite()) return false;
                final deleted = await delete([node.id]);
                if (deleted &&
                    mounted &&
                    generation == preview.backendGeneration &&
                    identical(preview, controller)) {
                  setState(() {
                    _selected.remove(node.id);
                    _readings.remove(node.id);
                  });
                }
                return deleted;
              },
      );
      if (!mounted ||
          generation != preview.backendGeneration ||
          !identical(preview, controller)) return;
      if (result == NodeEditorResult.added) {
        _notice(context.tr('单节点已添加。', 'Node added.'));
      }
      if (result == NodeEditorResult.addedDisabled) {
        _notice(context.tr('单节点已添加，请在配置页启用。', 'Node added. Enable it in Profiles.'));
      }
      if (result == NodeEditorResult.deleted) {
        _notice(context.tr('节点已删除。', 'Node deleted.'));
      }
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  void _toggleGroupCollapsed(String key) {
    final next = Set<String>.of(widget.collapsedGroups);
    if (!next.remove(key)) next.add(key);
    widget.onCollapsedGroups?.call(next);
  }

  void _notice(String message) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
  }

  List<ProxyNode> _sortVisible(List<ProxyNode> list) {
    if (widget.sort != NodeSort.original) {
      list.sort((a, b) {
        if (widget.sort == NodeSort.latency) {
          final first = _readingFor(a);
          final second = _readingFor(b);
          final aMs = first?.milliseconds;
          final bMs = second?.milliseconds;
          final order = aMs == null
              ? (bMs == null ? 0 : 1)
              : (bMs == null ? -1 : aMs.compareTo(bMs));
          if (order != 0) return order;
        }
        final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return byName == 0 ? a.id.compareTo(b.id) : byName;
      });
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final isMihomo = _isMihomo;
    if (isMihomo && !_mihomoManageNodes) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _mihomoSwitcher(context),
          const SizedBox(height: 10),
          Expanded(
            child: SimpleLanguage(
              english: context.isEn,
              child: SimpleMihomo(
                controller: controller,
                status: controller.status.value,
                request: widget.onMihomoRequest!,
              ),
            ),
          ),
        ],
      );
    }

    final nodes = controller.nodes;
    final visible = _sortVisible(_matchingNodes(nodes ?? const []).toList(growable: false));
    final selected = <String>[
      for (final node in visible)
        if (_selected.contains(node.id)) node.id,
    ];
    _latestVisible = visible;
    _latestSelected = selected;
    final useGrid = widget.grid &&
        MediaQuery.sizeOf(context).width >= 680 &&
        MediaQuery.textScalerOf(context).scale(1) <= 1.25;
    final groups = groupNodes(visible, widget.groupBy, english: context.isEn);

    return Focus(
      focusNode: _pageFocus,
      child: CustomScrollView(
        key: const PageStorageKey('nodes'),
        controller: _scrollController,
        slivers: [
          if (isMihomo)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _mihomoSwitcher(context),
              ),
            ),
          SliverToBoxAdapter(child: _toolbar(context, nodes, visible, useGrid)),
          if (!_readOnly && (_batchMode || selected.isNotEmpty))
            SliverToBoxAdapter(child: _batchToolbar(context, visible, selected)),
          if (controller.nodesError case final message?)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(message, style: TextStyle(color: context.colors.error)),
              ),
            ),
          if (visible.isEmpty)
            SliverToBoxAdapter(
              child: Panel(
                padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
                child: Column(
                  children: [
                    Icon(Icons.hub_outlined, size: 32, color: context.colors.onSurfaceVariant),
                    const SizedBox(height: 10),
                    Text(
                      _emptyLabel(context, nodes, _query),
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                    ),
                    if (nodes?.isEmpty == true && !_readOnly) ...[
                      const SizedBox(height: 5),
                      Text(
                        context.tr('可在配置页添加订阅，或按 Ctrl+V 粘贴节点链接。',
                            'Add a subscription in Profiles, or paste node links with Ctrl+V.'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12.5),
                      ),
                    ],
                  ],
                ),
              ),
            )
          else ...[
            if (!useGrid)
              SliverToBoxAdapter(
                child: _NodeListHeader(
                  showCheckbox: !_readOnly && _batchMode,
                ),
              ),
            if (widget.groupBy == NodeGroupBy.defaultOrder)
              _buildNodeSliver(visible, useGrid: useGrid)
            else
              for (final group in groups) ...[
                SliverToBoxAdapter(
                  child: _GroupHeader(
                    group: group,
                    collapsed: widget.collapsedGroups.contains(group.key),
                    testing: group.nodes.any((n) => _isNodeTesting(n.id)),
                    canProbe: _canBatch && !_isProbing,
                    onToggle: () => _toggleGroupCollapsed(group.key),
                    onDelayTest: widget.onTestNodes == null
                        ? null
                        : () => _probe(group.nodes.map((n) => n.id).toList(), ping: false),
                    onPingTest: widget.onPingNodes == null
                        ? null
                        : () => _probe(group.nodes.map((n) => n.id).toList(), ping: true),
                  ),
                ),
                if (!widget.collapsedGroups.contains(group.key))
                  SliverPadding(
                    padding: const EdgeInsets.only(bottom: 10),
                    sliver: _buildNodeSliver(group.nodes, useGrid: useGrid),
                  ),
              ],
          ],
          const SliverPadding(padding: EdgeInsets.only(bottom: 20)),
        ],
      ),
    );
  }

  Widget _mihomoSwitcher(BuildContext context) => Align(
    alignment: AlignmentDirectional.centerStart,
    child: SegmentedButton<bool>(
      showSelectedIcon: false,
      segments: [
        ButtonSegment(
          value: false,
          icon: const Icon(Icons.layers_outlined, size: 16),
          label: Text(context.tr('策略组', 'Policy groups')),
        ),
        ButtonSegment(
          value: true,
          icon: const Icon(Icons.hub_outlined, size: 16),
          label: Text(context.tr('节点管理', 'Manage nodes')),
        ),
      ],
      selected: {_mihomoManageNodes},
      onSelectionChanged: (set) => setState(() => _mihomoManageNodes = set.single),
    ),
  );

  Widget _toolbar(
    BuildContext context,
    List<ProxyNode>? nodes,
    List<ProxyNode> visible,
    bool useGrid,
  ) {
    final visibleIds = visible.map((n) => n.id).toList(growable: false);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Panel(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('node-search'),
                    controller: widget.search,
                    focusNode: widget.searchFocus,
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: context.tr('搜索名称、协议或订阅…', 'Search name, protocol, or profile…'),
                      prefixIcon: const Icon(Icons.search_rounded, size: 19),
                      suffixIcon: _searchText.isEmpty
                          ? null
                          : IconButton(
                              tooltip: context.tr('清空搜索', 'Clear search'),
                              onPressed: widget.search.clear,
                              icon: const Icon(Icons.close_rounded, size: 18),
                            ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (!_readOnly) ...[
                  Tooltip(
                    message: context.tr('定位当前节点', 'Locate current node'),
                    child: OutlinedButton.icon(
                      key: const ValueKey('locate-current-node'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      onPressed: _changing ? null : () => unawaited(_locateCurrentNode()),
                      icon: const Icon(Icons.my_location_rounded, size: 16),
                      label: Text(context.tr('定位当前', 'Locate')),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (!_readOnly && visible.isNotEmpty) ...[
                  Tooltip(
                    message: context.tr('延迟测速（经内核/真实链路）', 'URL latency test'),
                    child: FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      onPressed: _canBatch && !_isProbing && widget.onTestNodes != null
                          ? () => _probe(visibleIds, ping: false)
                          : null,
                      icon: _isProbing
                          ? const Spinner()
                          : const Icon(Icons.bolt_rounded, size: 17),
                      label: Text(context.tr('测速', 'Test')),
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (widget.onPingNodes != null)
                    Tooltip(
                      message: context.tr('独立 TCP Ping（直连测通）', 'Direct TCP Ping'),
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 38),
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                        ),
                        onPressed: _canBatch && !_isProbing
                            ? () => _probe(visibleIds, ping: true)
                            : null,
                        icon: const Icon(Icons.network_ping_rounded, size: 16),
                        label: const Text('Ping'),
                      ),
                    ),
                ],
                const SizedBox(width: 4),
                IconButton(
                  tooltip: useGrid
                      ? context.tr('切换为列表', 'Switch to list')
                      : context.tr('切换为网格', 'Switch to grid'),
                  onPressed: MediaQuery.sizeOf(context).width >= 680
                      ? () => widget.onGrid(!widget.grid)
                      : null,
                  icon: Icon(useGrid ? Icons.view_list_rounded : Icons.grid_view_rounded, size: 20),
                ),
                IconButton(
                  tooltip: context.tr('刷新节点列表', 'Refresh nodes'),
                  onPressed: controller.canRequest && !_changing ? controller.refreshNodes : null,
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 7,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (widget.onGroupBy != null)
                  for (final mode in NodeGroupBy.values)
                    ChoiceChip(
                      label: Text(mode.label(english: context.isEn)),
                      selected: widget.groupBy == mode,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (selected) {
                        if (selected) widget.onGroupBy!(mode);
                      },
                    ),
                if (!_readOnly)
                  FilterChip(
                    label: Text(context.tr('仅收藏', 'Favorites')),
                    avatar: Icon(
                      widget.favoritesOnly ? Icons.star_rounded : Icons.star_border_rounded,
                      size: 16,
                      color: widget.favoritesOnly ? context.warning : null,
                    ),
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    selected: widget.favoritesOnly,
                    onSelected: widget.onFavoritesChanged,
                  ),
                PopupMenuButton<NodeSort>(
                  tooltip: context.tr('节点排序', 'Sort nodes'),
                  onSelected: (mode) {
                    if (mode != widget.sort) setState(_selected.clear);
                    widget.onSort(mode);
                  },
                  itemBuilder: (_) => [
                    for (final mode in NodeSort.values)
                      CheckedPopupMenuItem(
                        value: mode,
                        checked: widget.sort == mode,
                        child: Text(mode.localized(context)),
                      ),
                  ],
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: context.colors.surfaceContainer,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: context.hairline),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.sort_rounded, size: 15),
                        const SizedBox(width: 5),
                        Text(widget.sort.localized(context), style: const TextStyle(fontSize: 12.5)),
                      ],
                    ),
                  ),
                ),
                if (!_readOnly && widget.onNodeEditorRequest != null)
                  OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 34),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    onPressed: _canBatch ? () => _openEditor() : null,
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: Text(context.tr('添加单节点', 'Add node')),
                  ),
                if (!_readOnly && visible.isNotEmpty)
                  FilterChip(
                    label: Text(context.tr('批量选择', 'Select')),
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    selected: _batchMode,
                    onSelected: _changing
                        ? null
                        : (value) => setState(() {
                              _batchMode = value;
                              if (!value) _selected.clear();
                            }),
                  ),
                if (nodes != null)
                  Tag(
                    '${visible.length} / ${nodes.length}',
                    color: context.colors.onSurfaceVariant,
                  ),
                if (_readOnly)
                  Tag('自写配置节点为只读', color: context.warning, icon: Icons.lock_outline_rounded),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNodeSliver(List<ProxyNode> list, {required bool useGrid}) {
    if (useGrid) {
      return SliverLayoutBuilder(
        builder: (context, constraints) {
          final columns = ((constraints.crossAxisExtent + 10) ~/ 248).clamp(1, 5).toInt();
          return SliverGrid.builder(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              mainAxisExtent: 112,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
            ),
            itemCount: list.length,
            itemBuilder: (context, index) => _nodeItem(list, index, useGrid: true),
          );
        },
      );
    }
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final cols = _NodeListColumns.forWidth(
          constraints.crossAxisExtent,
          showCheckbox: !_readOnly && _batchMode,
        );
        return SliverList.builder(
          itemCount: list.length,
          itemBuilder: (context, i) => Padding(
            key: ValueKey(list[i].id),
            padding: const EdgeInsets.only(bottom: 4),
            child: _nodeItem(list, i, useGrid: false, listColumns: cols),
          ),
        );
      },
    );
  }

  Widget _batchToolbar(
    BuildContext context,
    List<ProxyNode> visible,
    List<String> selected,
  ) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Panel(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      radius: 12,
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Semantics(
            liveRegion: true,
            child: Tag(
              context.tr('已选 ${selected.length} 项', '${selected.length} selected'),
              color: context.colors.primary,
            ),
          ),
          TextButton(
            onPressed: _changing ? null : () => _selectAll(visible),
            child: Text(context.tr('全选', 'Select all')),
          ),
          if (selected.isNotEmpty) ...[
            OutlinedButton(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 34)),
              onPressed: _canBatch && !_copying && widget.onCopyNodes != null
                  ? () => _copy(selected)
                  : null,
              child: Text(_copying
                  ? context.tr('正在复制', 'Copying')
                  : context.tr('复制分享链接', 'Copy links')),
            ),
            OutlinedButton(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 34)),
              onPressed: _canBatch && !_isProbing && widget.onTestNodes != null
                  ? () => _probe(selected, ping: false)
                  : null,
              child: Text(!_isProbing
                  ? context.tr('批量测速', 'Test selected')
                  : context.tr('测速中（$_probingCount）', 'Testing ($_probingCount)')),
            ),
            if (widget.onPingNodes != null)
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 34)),
                onPressed: _canBatch && !_isProbing
                    ? () => _probe(selected, ping: true)
                    : null,
                child: const Text('Ping'),
              ),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 34),
                foregroundColor: context.colors.error,
              ),
              onPressed: _canBatch && !_copying && widget.onDeleteNodes != null
                  ? () => _delete(selected)
                  : null,
              child: Text(_mutating
                  ? context.tr('处理中', 'Working')
                  : context.tr('删除所选', 'Delete')),
            ),
          ],
          if (widget.onAppendClipboard != null)
            TextButton(
              onPressed: _canBatch ? () => _pasteNodes(visible) : null,
              child: Text(context.tr('粘贴节点 (Ctrl+V)', 'Paste (Ctrl+V)')),
            ),
          TextButton(
            onPressed: _changing
                ? null
                : () => setState(() {
                      _selected.clear();
                      _batchMode = false;
                    }),
            child: Text(context.tr('退出选择', 'Done')),
          ),
        ],
      ),
    ),
  );

  Widget _nodeItem(
    List<ProxyNode> nodes,
    int index, {
    required bool useGrid,
    _NodeListColumns? listColumns,
  }) {
    final node = nodes[index];
    return NodeDropTarget(
      key: _pendingLocateId == node.id && _locateKey != null
          ? _locateKey
          : ValueKey(node.id),
      id: node.id,
      axis: useGrid ? Axis.horizontal : Axis.vertical,
      enabled: _canDrag,
      onDrop: (id, after) => _reorder(nodes, id, node.id, after),
      child: NodeDraggable(
        id: node.id,
        name: node.name,
        enabled: _canDrag,
        child: _FlNodeCard(
          node: node,
          compact: useGrid,
          listColumns: listColumns,
          active: controller.status.value?.currentNodeId == node.id,
          locateHighlight: _flashNodeId == node.id,
          batchSelected: _selected.contains(node.id),
          showCheckbox: !_readOnly && _batchMode,
          reading: _readingFor(node),
          testing: _isNodeTesting(node.id),
          canAct: _canBatch,
          canRequest: !_readOnly && !_changing && controller.canRequest,
          onTap: !_readOnly && !_changing ? () => _handleCardTap(node) : null,
          onToggleSelection: !_readOnly && !_changing ? () => _toggleSelection(node.id) : null,
          onTest: _canBatch && !_isProbing ? () => _probe([node.id], ping: false) : null,
          onPing: _canBatch && !_isProbing && widget.onPingNodes != null
              ? () => _probe([node.id], ping: true)
              : null,
          showEdit: !_readOnly && widget.onNodeEditorRequest != null,
          onEdit: _canBatch &&
                  nodeProtocols.containsKey(node.protocol) &&
                  widget.onNodeEditorRequest != null
              ? () => _openEditor(node)
              : null,
          onShareQr: !_readOnly && !_changing && controller.canRequest
              ? () => unawaited(_showQr(node))
              : null,
          onDelete: _canBatch && widget.onDeleteNodes != null ? () => _delete([node.id]) : null,
          controller: controller,
        ),
      ),
    );
  }

  String _emptyLabel(BuildContext context, List<ProxyNode>? nodes, String query) {
    if (nodes == null) {
      if (controller.connectionError != null) return context.tr('后端未连接', 'Backend disconnected');
      if (controller.nodesError != null) return context.tr('节点列表读取失败', 'Failed to load nodes');
      return context.tr('正在读取节点…', 'Loading nodes…');
    }
    if (nodes.isEmpty) return context.tr('还没有节点', 'No nodes yet');
    if (query.isEmpty && widget.favoritesOnly && !_readOnly) {
      return context.tr('暂无收藏节点', 'No favorite nodes');
    }
    return context.tr('未找到匹配的节点', 'No matching nodes');
  }
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({
    required this.group,
    required this.collapsed,
    required this.testing,
    required this.canProbe,
    required this.onToggle,
    this.onDelayTest,
    this.onPingTest,
  });

  final NodeGroup group;
  final bool collapsed;
  final bool testing;
  final bool canProbe;
  final VoidCallback onToggle;
  final VoidCallback? onDelayTest;
  final VoidCallback? onPingTest;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, top: 2),
      child: Material(
        color: colors.surfaceContainer.withValues(alpha: 0.72),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: context.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onToggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(
              children: [
                Icon(
                  collapsed ? Icons.chevron_right_rounded : Icons.expand_more_rounded,
                  size: 19,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                if (group.flag case final flag?) ...[
                  Text(flag, style: const TextStyle(fontSize: 15)),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(
                    group.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                  ),
                ),
                Tag('${group.nodes.length}', color: colors.onSurfaceVariant),
                if (onDelayTest != null) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: context.tr('测速本组节点', 'Test group latency'),
                    visualDensity: VisualDensity.compact,
                    onPressed: canProbe ? onDelayTest : null,
                    icon: testing
                        ? const Spinner()
                        : const Icon(Icons.bolt_rounded, size: 17),
                  ),
                ],
                if (onPingTest != null)
                  IconButton(
                    tooltip: context.tr('Ping 本组节点', 'Ping group'),
                    visualDensity: VisualDensity.compact,
                    onPressed: canProbe ? onPingTest : null,
                    icon: const Icon(Icons.network_ping_rounded, size: 16),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NodeListColumns {
  const _NodeListColumns({
    required this.showCheckbox,
    required this.showSub,
    required this.showHostPort,
  });

  factory _NodeListColumns.forWidth(double width, {required bool showCheckbox}) =>
      _NodeListColumns(
        showCheckbox: showCheckbox,
        showSub: width >= 540,
        showHostPort: width >= 760,
      );

  final bool showCheckbox;
  final bool showSub;
  final bool showHostPort;
}

class _NodeListHeader extends StatelessWidget {
  const _NodeListHeader({required this.showCheckbox});

  final bool showCheckbox;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final style = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w600,
      color: colors.onSurfaceVariant,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = _NodeListColumns.forWidth(
          constraints.maxWidth,
          showCheckbox: showCheckbox,
        );
        return Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              const SizedBox(width: 6), // active bar slot
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  child: Row(
                    children: [
                      if (cols.showCheckbox) const SizedBox(width: 32),
                      const SizedBox(width: 32),
                      Expanded(flex: 30, child: Text(context.tr('名称', 'Name'), style: style)),
                      if (cols.showSub) ...[
                        const SizedBox(width: 8),
                        Expanded(flex: 15, child: Text(context.tr('订阅', 'Subscription'), style: style)),
                      ],
                      const SizedBox(width: 8),
                      SizedBox(width: 118, child: Text(context.tr('协议', 'Protocol'), style: style)),
                      if (cols.showHostPort) ...[
                        const SizedBox(width: 8),
                        Expanded(flex: 13, child: Text(context.tr('主机', 'Host'), style: style)),
                        const SizedBox(width: 8),
                        SizedBox(width: 54, child: Text(context.tr('端口', 'Port'), style: style)),
                      ],
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 98,
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: Text(context.tr('延迟', 'Latency'), style: style),
                        ),
                      ),
                      const SizedBox(width: 32), // 4px gap + 28px menu
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Official-style compact node card / table row (works in both grid and list modes).
class _FlNodeCard extends StatelessWidget {
  const _FlNodeCard({
    required this.node,
    required this.compact,
    this.listColumns,
    required this.active,
    this.locateHighlight = false,
    required this.batchSelected,
    required this.showCheckbox,
    required this.reading,
    required this.testing,
    required this.canAct,
    required this.canRequest,
    required this.onTap,
    required this.onToggleSelection,
    required this.onTest,
    required this.onPing,
    required this.showEdit,
    required this.onEdit,
    required this.onShareQr,
    required this.onDelete,
    required this.controller,
  });

  final ProxyNode node;
  final bool compact;
  final _NodeListColumns? listColumns;
  final bool active;
  final bool locateHighlight;
  final bool batchSelected;
  final bool showCheckbox;
  final LatencyReading? reading;
  final bool testing;
  final bool canAct;
  final bool canRequest;
  final VoidCallback? onTap;
  final VoidCallback? onToggleSelection;
  final VoidCallback? onTest;
  final VoidCallback? onPing;
  final bool showEdit;
  final VoidCallback? onEdit;
  final VoidCallback? onShareQr;
  final VoidCallback? onDelete;
  final PreviewController controller;

  void _handleMenuAction(String action) {
    switch (action) {
      case 'select':
        if (canAct) unawaited(controller.selectNode(node.id));
      case 'test':
        onTest?.call();
      case 'ping':
        onPing?.call();
      case 'favorite':
        unawaited(controller.toggleFavorite(node.id));
      case 'share':
        unawaited(controller.copyNodeLink(node.id));
      case 'qr':
        onShareQr?.call();
      case 'edit':
        onEdit?.call();
      case 'delete':
        onDelete?.call();
    }
  }

  List<PopupMenuEntry<String>> _menuItems(BuildContext context) {
    final colors = context.colors;
    return [
      if (!active)
        PopupMenuItem(
          value: 'select',
          enabled: canAct,
          child: Text(context.tr('选用此节点', 'Select node')),
        ),
      PopupMenuItem(
        value: 'test',
        enabled: onTest != null,
        child: Text(context.tr('延迟测速', 'Latency test')),
      ),
      if (onPing != null)
        PopupMenuItem(
          value: 'ping',
          enabled: onPing != null,
          child: const Text('TCP Ping'),
        ),
      if (showEdit)
        PopupMenuItem(
          value: 'edit',
          enabled: onEdit != null,
          child: Text(context.tr('编辑节点', 'Edit node')),
        ),
      PopupMenuItem(
        value: 'favorite',
        child: Text(node.favorite
            ? context.tr('取消收藏', 'Unfavorite')
            : context.tr('收藏节点', 'Favorite')),
      ),
      PopupMenuItem(
        value: 'qr',
        enabled: onShareQr != null,
        child: Text(context.tr('分享二维码', 'Share QR code')),
      ),
      PopupMenuItem(
        value: 'share',
        child: Text(context.tr('复制分享链接', 'Copy share link')),
      ),
      if (onDelete != null)
        PopupMenuItem(
          value: 'delete',
          child: Text(
            context.tr('删除节点', 'Delete node'),
            style: TextStyle(color: colors.error),
          ),
        ),
    ];
  }

  Future<void> _showContextMenu(BuildContext context, Offset globalPosition) async {
    final overlayBox = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlayBox == null || !overlayBox.hasSize) return;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        globalPosition & Size.zero,
        Offset.zero & overlayBox.size,
      ),
      items: _menuItems(context),
    );
    if (action != null && context.mounted) {
      _handleMenuAction(action);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final highlighted = active || batchSelected || locateHighlight;
    final fill = active
        ? Color.alphaBlend(
            colors.primary.withValues(alpha: colors.brightness == Brightness.dark ? 0.17 : 0.10),
            Theme.of(context).cardColor,
          )
        : batchSelected
            ? Color.alphaBlend(
                colors.secondary.withValues(alpha: 0.14),
                Theme.of(context).cardColor,
              )
            : Theme.of(context).cardColor;
    final border = locateHighlight
        ? colors.primary
        : batchSelected
            ? colors.secondary
            : active
                ? colors.primary.withValues(alpha: 0.65)
                : context.hairline;

    final menu = PopupMenuButton<String>(
      tooltip: context.tr('节点操作', 'Node actions'),
      enabled: canRequest,
      padding: EdgeInsets.zero,
      iconSize: 18,
      icon: Icon(Icons.more_vert_rounded, size: 17, color: colors.onSurfaceVariant),
      onSelected: _handleMenuAction,
      itemBuilder: _menuItems,
    );

    final selectButton = IconButton(
      tooltip: active
          ? context.tr('当前节点：${node.name}', 'Active node: ${node.name}')
          : context.tr('切换到 ${node.name}', 'Switch to ${node.name}'),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(),
      style: IconButton.styleFrom(
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: canAct ? () => unawaited(controller.selectNode(node.id)) : null,
      icon: Icon(
        active ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
        size: compact ? 16 : 17,
        color: active ? colors.primary : colors.onSurfaceVariant,
      ),
    );

    final latency = FlLatencyBadge(
      milliseconds: reading?.milliseconds ?? node.latency,
      isTcp: reading?.isTcp ?? false,
      hasError: reading?.hasError ?? false,
      errorHint: reading?.failureLabel(english: context.isEn),
      tooltip: reading?.errorDetail ?? reading?.failureLabel(english: context.isEn),
      testing: testing,
      onTap: onTest,
    );

    final proto = (node.protocol ?? 'node').toUpperCase();
    final customRuntime = controller.status.value?.runtimeProfileId != null;
    final resolvedCore = customRuntime
        ? null
        : resolveEffectiveNodeCore(
            nodeId: node.id,
            protocol: node.protocol,
            settings: controller.settings,
          );
    final delegatedCore = resolvedCore != null &&
            resolvedCore.source != EffectiveCoreSource.mainCore
        ? resolvedCore
        : null;
    final Widget? coreBadge;
    if (delegatedCore != null) {
      final tooltip = switch (delegatedCore.source) {
        EffectiveCoreSource.sidecarDelegation => context.tr(
            '副内核委托：${delegatedCore.displayName}',
            'Delegated core: ${delegatedCore.displayName}',
          ),
        EffectiveCoreSource.protocolDefault => context.tr(
            '协议指定内核：${delegatedCore.displayName}',
            'Protocol default core: ${delegatedCore.displayName}',
          ),
        EffectiveCoreSource.nodeOverride => context.tr(
            '节点指定内核：${delegatedCore.displayName}',
            'Node core override: ${delegatedCore.displayName}',
          ),
        EffectiveCoreSource.mainCore => delegatedCore.displayName,
      };
      coreBadge = Tooltip(
        message: tooltip,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(5),
          ),
          child: Text(
            delegatedCore.displayName,
            style: TextStyle(
              fontSize: 9.5,
              fontWeight: FontWeight.w700,
              color: colors.primary,
            ),
          ),
        ),
      );
    } else {
      coreBadge = null;
    }

    final protoPill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        proto,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
    final listCols = listColumns ??
        _NodeListColumns(
          showCheckbox: showCheckbox,
          showSub: true,
          showHostPort: false,
        );
    final radius = compact ? 14.0 : 10.0;

    return Semantics(
      container: true,
      selected: highlighted,
      child: Material(
        color: fill,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: border, width: locateHighlight ? 2 : (highlighted ? 1.35 : 1)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onSecondaryTapDown: canRequest
              ? (details) => unawaited(_showContextMenu(context, details.globalPosition))
              : null,
          borderRadius: BorderRadius.circular(radius),
          child: Row(
            crossAxisAlignment: compact ? CrossAxisAlignment.stretch : CrossAxisAlignment.center,
            children: [
              if (compact)
                AnimatedContainer(
                  duration: PreviewMotion.duration(context, PreviewMotion.surface),
                  width: active ? 4 : 0,
                  decoration: BoxDecoration(color: colors.primary),
                )
              else
                SizedBox(
                  width: 6,
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: AnimatedContainer(
                      duration: PreviewMotion.duration(context, PreviewMotion.surface),
                      width: active ? 3 : 0,
                      height: 24,
                      margin: const EdgeInsets.only(left: 2),
                      decoration: BoxDecoration(
                        color: colors.primary,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: compact ? 11 : 8,
                    vertical: compact ? 8 : 7,
                  ),
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(
                              children: [
                                if (showCheckbox)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 4),
                                    child: SizedBox(
                                      width: 22,
                                      height: 22,
                                      child: Checkbox(
                                        value: batchSelected,
                                        onChanged: onToggleSelection == null
                                            ? null
                                            : (_) => onToggleSelection!(),
                                        visualDensity: VisualDensity.compact,
                                      ),
                                    ),
                                  ),
                                Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: SizedBox(width: 22, height: 22, child: selectButton),
                                ),
                                Expanded(
                                  child: Row(
                                    children: [
                                      Flexible(child: protoPill),
                                      if (coreBadge != null) ...[
                                        const SizedBox(width: 4),
                                        coreBadge,
                                      ],
                                    ],
                                  ),
                                ),
                                SizedBox(width: 24, height: 24, child: menu),
                              ],
                            ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (node.favorite)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 4, top: 2),
                                    child: Icon(Icons.star_rounded,
                                        size: 14, color: context.warning),
                                  ),
                                Expanded(
                                  child: Text(
                                    node.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      height: 1.25,
                                      fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                                      color: active ? colors.primary : colors.onSurface,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    node.subscription ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                latency,
                              ],
                            ),
                          ],
                        )
                      : Row(
                          children: [
                            if (listCols.showCheckbox) ...[
                              SizedBox(
                                width: 28,
                                height: 28,
                                child: Checkbox(
                                  value: batchSelected,
                                  onChanged: onToggleSelection == null
                                      ? null
                                      : (_) => onToggleSelection!(),
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                            SizedBox(width: 26, height: 26, child: selectButton),
                            const SizedBox(width: 6),
                            Expanded(
                              flex: 30,
                              child: Row(
                                children: [
                                  if (node.favorite)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 4),
                                      child: Icon(Icons.star_rounded,
                                          size: 14, color: context.warning),
                                    ),
                                  Expanded(
                                    child: Text(
                                      node.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                                        color: active ? colors.primary : colors.onSurface,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (listCols.showSub) ...[
                              const SizedBox(width: 8),
                              Expanded(
                                flex: 15,
                                child: Text(
                                  node.subscription?.isNotEmpty == true ? node.subscription! : '—',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                                ),
                              ),
                            ],
                            const SizedBox(width: 8),
                            SizedBox(
                              width: 118,
                              child: Row(
                                children: [
                                  Flexible(child: protoPill),
                                  if (coreBadge != null) ...[
                                    const SizedBox(width: 4),
                                    coreBadge,
                                  ],
                                ],
                              ),
                            ),
                            if (listCols.showHostPort) ...[
                              const SizedBox(width: 8),
                              Expanded(
                                flex: 13,
                                child: Text(
                                  node.server?.isNotEmpty == true ? node.server! : '—',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colors.onSurfaceVariant,
                                    fontFeatures: numeric,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              SizedBox(
                                width: 54,
                                child: Text(
                                  node.port != null && node.port! > 0 ? '${node.port}' : '—',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colors.onSurfaceVariant,
                                    fontFeatures: numeric,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 8),
                            SizedBox(
                              width: 98,
                              child: Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: latency,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            SizedBox(width: 28, height: 28, child: menu),
                          ],
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NodeQrDialog extends StatelessWidget {
  const _NodeQrDialog({required this.name, required this.uri});

  final String name;
  final String uri;

  @override
  Widget build(BuildContext context) {
    final qr = QrCode.fromData(data: uri, errorCorrectLevel: QrErrorCorrectLevel.M);
    final image = QrImage(qr);
    return AlertDialog(
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
            ),
            child: CustomPaint(
              size: const Size.square(220),
              painter: _QrPainter(image),
            ),
          ),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320, maxHeight: 72),
            child: SingleChildScrollView(
              child: SelectableText(
                uri,
                style: TextStyle(
                  fontSize: 11,
                  color: context.colors.onSurfaceVariant,
                  fontFeatures: numeric,
                ),
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: uri));
            if (context.mounted) {
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                SnackBar(content: Text(context.tr('已复制分享链接', 'Share link copied'))),
              );
            }
          },
          child: Text(context.tr('复制链接', 'Copy link')),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.tr('关闭', 'Close')),
        ),
      ],
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.image);

  final QrImage image;

  @override
  void paint(Canvas canvas, Size size) {
    final count = image.moduleCount;
    if (count <= 0) return;
    final module = math.min(size.width, size.height) / count;
    final paint = Paint()..color = Colors.black;
    for (var row = 0; row < count; row++) {
      for (var col = 0; col < count; col++) {
        if (image.isDark(row, col)) {
          canvas.drawRect(
            Rect.fromLTWH(col * module, row * module, module + 0.4, module + 0.4),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrPainter oldDelegate) => oldDelegate.image != image;
}

Future<void> showImportDialog(BuildContext context, PreviewController controller) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => _ImportDialog(controller: controller),
  );
}

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({required this.controller});

  final PreviewController controller;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final _name = TextEditingController();
  final _text = TextEditingController();
  late bool _appendToCurrent = (widget.controller.nodes?.isNotEmpty ?? false) &&
      widget.controller.status.value?.runtimeProfileId == null;
  bool _submitting = false;
  String? _error;

  bool get _hasExistingSubscription =>
      (widget.controller.nodes?.isNotEmpty ?? false) &&
      widget.controller.status.value?.runtimeProfileId == null;

  Future<void> _submit() async {
    if (_submitting) return;
    final payload = _text.text.trim();
    if (payload.isEmpty) {
      setState(() => _error = context.tr('请粘贴要导入的节点或配置文本。', 'Paste node links or config text.'));
      return;
    }
    if (!_appendToCurrent && !widget.controller.canImport) {
      setState(() => _error = context.tr(
        '新建配置需先停止代理，或切换为“追加到当前订阅”。',
        'Stop proxy to create a new profile, or choose Append to current.',
      ));
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final bool done;
    if (_appendToCurrent) {
      done = await widget.controller.appendClipboardNodes(payload) != null;
    } else {
      done = await widget.controller.importText(_text.text, name: _name.text.trim());
    }
    if (!mounted) return;
    if (done) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _submitting = false;
        _error = context.tr(
          _appendToCurrent
              ? '追加未完成，请检查节点分享链接格式和当前启用订阅。'
              : '导入未完成，请检查文本内容和代理状态。',
          _appendToCurrent
              ? 'Append failed. Check share links and active subscription.'
              : 'Import failed. Check text and proxy state.',
        );
      });
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_submitting,
    child: AlertDialog(
      title: Text(context.tr('导入节点', 'Import nodes')),
      scrollable: true,
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, minWidth: 260),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_hasExistingSubscription) ...[
              SegmentedButton<bool>(
                segments: [
                  ButtonSegment(
                    value: true,
                    icon: const Icon(Icons.playlist_add_rounded, size: 16),
                    label: Text(context.tr('追加到当前订阅', 'Append to active')),
                  ),
                  ButtonSegment(
                    value: false,
                    icon: const Icon(Icons.create_new_folder_outlined, size: 16),
                    label: Text(context.tr('新建配置', 'New profile')),
                  ),
                ],
                selected: {_appendToCurrent},
                onSelectionChanged: _submitting
                    ? null
                    : (next) => setState(() {
                          _appendToCurrent = next.single;
                          _error = null;
                        }),
              ),
              const SizedBox(height: 12),
            ],
            if (!_appendToCurrent) ...[
              TextField(
                controller: _name,
                enabled: !_submitting,
                maxLength: 96,
                decoration: InputDecoration(
                  labelText: context.tr('配置名称（可选）', 'Profile name (optional)'),
                  counterText: '',
                ),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              autofocus: true,
              enabled: !_submitting,
              controller: _text,
              autocorrect: false,
              enableSuggestions: false,
              minLines: 5,
              maxLines: 10,
              decoration: InputDecoration(
                labelText: _appendToCurrent
                    ? context.tr('节点分享链接', 'Node share links')
                    : context.tr('节点或配置文本', 'Node links or config'),
                hintText: _appendToCurrent
                    ? context.tr('每行一条分享链接（支持 vless/vmess/trojan/ss/hy2 等）',
                        'One share URI per line (vless/vmess/trojan/ss/hy2, etc.)')
                    : context.tr('粘贴节点链接、Clash YAML 或 sing-box JSON',
                        'Paste share URIs, Clash YAML, or sing-box JSON'),
                alignLabelWithHint: true,
                errorText: _error,
                errorMaxLines: 3,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: Text(context.tr('取消', 'Cancel')),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const Spinner(label: '正在导入')
              : Text(_appendToCurrent
                  ? context.tr('追加节点', 'Append')
                  : context.tr('导入', 'Import')),
        ),
      ],
    ),
  );
}
