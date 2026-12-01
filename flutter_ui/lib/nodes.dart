import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart';
import 'node_editor.dart';
import 'node_editor_draft.dart';
import 'node_reorder.dart';
import 'preview_controller.dart';

enum NodeSort {
  original('默认顺序'), name('节点名称'), latency('延迟');

  const NodeSort(this.label);
  final String label;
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
    this.onTestNodes,
    this.onCopyNodes,
    this.onDeleteNodes,
    this.onReorderNodes,
    this.onNodeEditorRequest,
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
  final Future<Map<String, LatencyReading>> Function(List<String>)? onTestNodes;
  final Future<bool> Function(List<String>)? onCopyNodes;
  final Future<bool> Function(List<String>)? onDeleteNodes;
  final Future<bool> Function(List<String>)? onReorderNodes;
  final NodeEditorRequest? onNodeEditorRequest;

  @override
  State<NodesPage> createState() => _NodesPageState();
}

class _NodesPageState extends State<NodesPage> {
  final _pageFocus = FocusNode(debugLabel: '节点页');
  final _selected = <String>{};
  final _readings = <String, LatencyReading>{};
  Set<String> _testing = const {};
  bool _mutating = false;
  bool _copying = false;
  bool _confirming = false;
  bool _editing = false;
  late int _generation;
  List<ProxyNode>? _nodesSnapshot;
  late String _searchText;

  PreviewController get controller => widget.controller;
  bool get _readOnly {
    final source = controller.settings['runtime_source'];
    return widget.readOnly ||
        controller.status.value?.runtimeProfileId != null ||
        (source is String && source.trim().startsWith('singbox:') &&
            source.trim().substring('singbox:'.length).trim().isNotEmpty);
  }
  bool get _changing => _mutating || _confirming || _editing;
  bool get _canBatch => !_readOnly && controller.canAct && !_changing;
  bool get _canDrag => _canBatch &&
      !_copying && _testing.isEmpty && widget.onReorderNodes != null;

  @override
  void initState() {
    super.initState();
    _generation = controller.backendGeneration;
    _nodesSnapshot = controller.nodes;
    _searchText = widget.search.text;
    widget.search.addListener(_searchChanged);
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
    if (!identical(oldWidget.controller, controller) ||
        _generation != controller.backendGeneration) {
      _generation = controller.backendGeneration;
      _selected.clear();
      _readings.clear();
    }
    if (_readOnly || oldWidget.favoritesOnly != widget.favoritesOnly) {
      _selected.clear();
    }
    if (!identical(_nodesSnapshot, controller.nodes)) {
      _nodesSnapshot = controller.nodes;
      final nodes = _nodesSnapshot ?? const <ProxyNode>[];
      final ids = _matchingNodes(nodes).map((node) => node.id).toSet();
      final allIds = nodes.map((node) => node.id).toSet();
      _selected.removeWhere((id) => !ids.contains(id));
      _readings.removeWhere((id, _) => !allIds.contains(id));
    }
  }

  @override
  void dispose() {
    widget.search.removeListener(_searchChanged);
    _pageFocus.dispose();
    super.dispose();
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
            node.subscription?.toLowerCase().contains(query) == true);
  });

  LatencyReading? _readingFor(String id) => _readings[id] ?? controller.readingFor(id);

  String _nodeName(String id) {
    for (final node in controller.nodes ?? const <ProxyNode>[]) {
      if (node.id == id) return node.name;
    }
    return id;
  }

  void _select(String id) {
    if (_readOnly || _changing) return;
    _pageFocus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    setState(() {
      if (keyboard.isControlPressed || keyboard.isMetaPressed) {
        if (!_selected.remove(id)) _selected.add(id);
      } else {
        _selected
          ..clear()
          ..add(id);
      }
    });
  }

  void _toggleSelection(String id) {
    if (_readOnly || _changing) return;
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _selectAll(List<ProxyNode> visible) {
    if (_readOnly || _changing) return;
    setState(() => _selected
      ..clear()
      ..addAll(visible.map((node) => node.id)));
  }

  KeyEventResult _onKeyEvent(
    KeyEvent event,
    List<ProxyNode> visible,
    List<String> selected,
  ) {
    if (event is! KeyDownEvent || _readOnly || _changing ||
        ModalRoute.of(context)?.isCurrent == false || widget.searchFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    final modifier = keyboard.isControlPressed || keyboard.isMetaPressed;
    if (modifier && event.logicalKey == LogicalKeyboardKey.keyA) {
      _selectAll(visible);
      return KeyEventResult.handled;
    }
    if (selected.isEmpty || !_canBatch || _copying ||
        keyboard.isAltPressed || keyboard.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (modifier && event.logicalKey == LogicalKeyboardKey.keyC &&
        widget.onCopyNodes != null) {
      unawaited(_copy(selected));
      return KeyEventResult.handled;
    }
    if (!modifier && event.logicalKey == LogicalKeyboardKey.delete &&
        widget.onDeleteNodes != null) {
      unawaited(_delete(selected));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _test(List<String> ids) async {
    final run = widget.onTestNodes;
    if (!_canBatch || ids.isEmpty || _testing.isNotEmpty) return;
    if (run == null) {
      if (ids.length == 1) await controller.testNode(ids.single);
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
      if (mounted) _notice('节点检测失败，请稍后重试。');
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
      if (mounted) _notice('无法复制所选节点的分享链接。');
    } finally {
      if (mounted) setState(() => _copying = false);
    }
  }

  Future<void> _delete(List<String> ids) async {
    final run = widget.onDeleteNodes;
    if (!_canBatch || _copying || ids.isEmpty || run == null) return;
    final generation = _generation;
    final preview = controller;
    final previousNodes = preview.nodes;
    var submitted = false;
    var succeeded = false;
    final title = ids.length == 1 ? '删除节点' : '删除所选节点';
    final question = ids.length == 1
        ? '确定从此订阅中删除“${_nodeName(ids.single)}”吗？'
        : '确定删除已选的 ${ids.length} 个节点吗？';
    setState(() => _confirming = true);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(title),
          scrollable: true,
          content: Text('$question 这是本地删除。如果订阅源仍包含该节点，刷新订阅后节点会重新出现。'),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: dialogContext.colors.error,
                  foregroundColor: dialogContext.colors.onError),
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true || generation != _generation ||
          _readOnly || !controller.canAct) return;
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
      if (mounted) _notice('删除操作未完成，请刷新节点和代理状态。');
    } finally {
      // Stopping the core can fail after the deletion was committed.
      if (submitted && !succeeded && preview.backendGeneration == generation &&
          identical(preview.nodes, previousNodes)) {
        await preview.refreshNodes();
      }
      if (mounted) setState(() {
        _confirming = false;
        _mutating = false;
      });
    }
  }

  Future<void> _reorder(
    List<ProxyNode> visible, String source, String target, bool after,
  ) async {
    final run = widget.onReorderNodes;
    if (!_canDrag || run == null) return;
    final order = reorderedNodeIds(visible.map((node) => node.id), source, target, after);
    if (order == null) return;
    final generation = _generation;
    setState(() => _mutating = true);
    try {
      if (await run(order) && mounted && generation == _generation) {
        setState(() => _selected
          ..clear()
          ..add(source));
        widget.onSort(NodeSort.original);
      }
    } on BackendFailure {
      if (mounted) _notice('节点排序失败，请刷新后重试。');
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _openEditor([ProxyNode? node]) async {
    final request = widget.onNodeEditorRequest;
    if (!_canBatch || request == null ||
        (node != null && !nodeProtocols.containsKey(node.protocol))) return;
    final preview = controller;
    final generation = preview.backendGeneration;
    final delete = widget.onDeleteNodes;
    bool canWrite() => mounted && identical(preview, controller) &&
        generation == preview.backendGeneration && !_readOnly && preview.canAct;

    setState(() => _editing = true);
    try {
      final result = await showNodeEditor(
        context,
        nodeId: node?.id,
        nodeName: node?.name,
        subscription: node?.subscription,
        canWrite: canWrite,
        request: (method, params) async {
          if (!canWrite()) throw BackendFailure.unavailable;
          final reply = await request(method, params);
          if (mounted && identical(preview, controller) &&
              generation == preview.backendGeneration &&
              method == NodeEditorMethod.update && node != null &&
              reply is Map<String, Object?> && reply['ok'] == true) {
            setState(() => _readings.remove(node.id));
          }
          return reply;
        },
        onDelete: node == null || delete == null ? null : () async {
          if (!canWrite()) return false;
          final deleted = await delete([node.id]);
          if (deleted && mounted && generation == preview.backendGeneration &&
              identical(preview, controller)) {
            setState(() {
              _selected.remove(node.id);
              _readings.remove(node.id);
            });
          }
          return deleted;
        },
      );
      if (!mounted || generation != preview.backendGeneration ||
          !identical(preview, controller)) return;
      if (result == NodeEditorResult.added) _notice('单节点已添加。');
      if (result == NodeEditorResult.addedDisabled) {
        _notice('单节点已添加，请在配置页启用。');
      }
      if (result == NodeEditorResult.deleted) _notice('节点已删除。');
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  void _notice(String message) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final nodes = controller.nodes;
    final visible = _matchingNodes(nodes ?? const []).toList(growable: false);
    if (widget.sort != NodeSort.original) {
      visible.sort((a, b) {
        if (widget.sort == NodeSort.latency) {
          final first = _readingFor(a.id);
          final second = _readingFor(b.id);
          final aMs = first == null ? a.latency : first.milliseconds;
          final bMs = second == null ? b.latency : second.milliseconds;
          final order = aMs == null
              ? (bMs == null ? 0 : 1)
              : (bMs == null ? -1 : aMs.compareTo(bMs));
          if (order != 0) return order;
        }
        final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
        return byName == 0 ? a.id.compareTo(b.id) : byName;
      });
    }
    final selected = <String>[
      for (final node in visible)
        if (_selected.contains(node.id)) node.id,
    ];
    final useGrid = widget.grid && MediaQuery.sizeOf(context).width >= 680 &&
        MediaQuery.textScalerOf(context).scale(1) <= 1.2;
    return Focus(
      focusNode: _pageFocus,
      autofocus: true,
      onKeyEvent: (_, event) => _onKeyEvent(event, visible, selected),
      child: CustomScrollView(
        key: const PageStorageKey('nodes'),
        slivers: [
          SliverToBoxAdapter(
            child: TextField(
              key: const ValueKey('node-search'),
              controller: widget.search,
              focusNode: widget.searchFocus,
              decoration: InputDecoration(
                labelText: '搜索节点',
                hintText: '搜索名称、协议或订阅',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _searchText.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空搜索',
                        onPressed: widget.search.clear,
                        icon: const Icon(Icons.close_rounded),
                      ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!_readOnly) FilterChip(
                    label: const Text('仅收藏'),
                    avatar: Icon(
                      widget.favoritesOnly ? Icons.star_rounded : Icons.star_border_rounded,
                      size: 19,
                    ),
                    showCheckmark: false,
                    selected: widget.favoritesOnly,
                    selectedColor: context.colors.surfaceContainer,
                    onSelected: widget.onFavoritesChanged,
                  ),
                  if (nodes != null)
                    Text(
                      '${visible.length} / ${nodes.length} 个节点',
                      style: TextStyle(color: context.colors.onSurfaceVariant, fontFeatures: numeric),
                    ),
                  if (_readOnly) const Text('自写配置节点为只读'),
                  PopupMenuButton<NodeSort>(
                    tooltip: '节点排序',
                    onSelected: (mode) {
                      if (mode != widget.sort) setState(_selected.clear);
                      widget.onSort(mode);
                    },
                    itemBuilder: (_) => [
                      for (final mode in NodeSort.values)
                        CheckedPopupMenuItem(value: mode, checked: widget.sort == mode, child: Text(mode.label)),
                    ],
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      child: Text(widget.sort.label),
                    ),
                  ),
                  IconButton(
                    tooltip: useGrid ? '切换为列表' : '切换为网格',
                    onPressed: MediaQuery.sizeOf(context).width >= 680 ? () => widget.onGrid(!widget.grid) : null,
                    icon: Icon(useGrid ? Icons.view_list_rounded : Icons.grid_view_rounded),
                  ),
                  IconButton(
                    tooltip: '刷新节点列表',
                    onPressed: controller.canRequest && !_changing
                        ? controller.refreshNodes
                        : null,
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  if (!_readOnly && widget.onNodeEditorRequest != null)
                    OutlinedButton.icon(
                      onPressed: _canBatch ? () => _openEditor() : null,
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('添加单节点'),
                    ),
                  if (!_readOnly && visible.isNotEmpty)
                    TextButton(
                      onPressed: _changing ? null : () => _selectAll(visible),
                      child: const Text('全选'),
                    ),
                ],
              ),
            ),
          ),
          if (!_readOnly && selected.isNotEmpty)
            SliverToBoxAdapter(child: _batchToolbar(selected)),
          if (controller.nodesError case final message?)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(message, style: TextStyle(color: context.colors.error)),
              ),
            ),
          if (visible.isEmpty)
            SliverToBoxAdapter(
              child: Panel(
                child: Column(
                  children: [
                    Icon(Icons.hub_outlined, size: 29, color: context.colors.onSurfaceVariant),
                    const SizedBox(height: 10),
                    Text(
                      _emptyLabel(nodes, _query),
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                    if (nodes?.isEmpty == true && !_readOnly) ...[
                      const SizedBox(height: 5),
                      Text(
                        '停止代理后可通过文本导入节点。',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: context.colors.onSurfaceVariant),
                      ),
                    ],
                  ],
                ),
              ),
            )
          else if (useGrid)
            SliverLayoutBuilder(
              builder: (context, constraints) {
                final columns = ((constraints.crossAxisExtent + 10) ~/ 260)
                    .clamp(1, 8).toInt();
                return SliverGrid.builder(
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    mainAxisExtent: 220,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                  ),
                  itemCount: visible.length,
                  itemBuilder: (context, index) => _nodeCard(visible, index, useGrid: true),
                );
              },
            )
          else
            SliverList.builder(
              itemCount: visible.length,
              itemBuilder: (context, i) {
                final node = visible[i];
                return Padding(
                  key: ValueKey(node.id),
                  padding: const EdgeInsets.only(bottom: 9),
                  child: _nodeCard(visible, i, useGrid: false),
                );
              },
            ),
          const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
        ],
      ),
    );
  }

  Widget _batchToolbar(List<String> selected) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Wrap(
      spacing: 8,
      runSpacing: 5,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Semantics(liveRegion: true, child: Text('已选 ${selected.length} 个节点')),
        OutlinedButton(
          onPressed: _canBatch && !_copying && widget.onCopyNodes != null
              ? () => _copy(selected) : null,
          child: Text(_copying ? '正在复制' : '复制分享链接'),
        ),
        OutlinedButton(
          onPressed: _canBatch && _testing.isEmpty && widget.onTestNodes != null
              ? () {
                  final visibleIds = selected.toSet();
                  unawaited(_test(_selected.where(visibleIds.contains).toList()));
                }
              : null,
          child: Text(_testing.isEmpty ? '批量测速' : '正在测速（${_testing.length}）'),
        ),
        OutlinedButton(
          style: OutlinedButton.styleFrom(foregroundColor: context.colors.error),
          onPressed: _canBatch && !_copying && widget.onDeleteNodes != null
              ? () => _delete(selected) : null,
          child: Text(_mutating ? '正在更新' : '删除所选'),
        ),
        TextButton(
          onPressed: _changing ? null : () => setState(_selected.clear),
          child: const Text('清除选择'),
        ),
      ],
    ),
  );

  Widget _nodeCard(List<ProxyNode> nodes, int index, {required bool useGrid}) {
    final node = nodes[index];
    return NodeDropTarget(
      key: ValueKey(node.id),
      id: node.id,
      axis: useGrid ? Axis.horizontal : Axis.vertical,
      enabled: _canDrag,
      onDrop: (id, after) => _reorder(nodes, id, node.id, after),
      child: _NodeRow(
        node: node,
        selected: controller.status.value?.currentNodeId == node.id,
        batchSelected: _selected.contains(node.id),
        showSelection: !_readOnly,
        reading: _readingFor(node.id),
        testing: _testing.contains(node.id) || controller.testingNode == node.id,
        canAct: _canBatch,
        canRequest: !_readOnly && !_changing && controller.canRequest,
        onSelect: !_readOnly && !_changing ? () => _select(node.id) : null,
        onToggleSelection: !_readOnly && !_changing ? () => _toggleSelection(node.id) : null,
        onTest: _canBatch && _testing.isEmpty ? () => _test([node.id]) : null,
        showEdit: !_readOnly && widget.onNodeEditorRequest != null,
        onEdit: _canBatch && nodeProtocols.containsKey(node.protocol) &&
                widget.onNodeEditorRequest != null
            ? () => _openEditor(node)
            : null,
        onDelete: _canBatch && widget.onDeleteNodes != null
            ? () => _delete([node.id])
            : null,
        dragHandle: _readOnly || widget.onReorderNodes == null
            ? null
            : NodeDragHandle(id: node.id, name: node.name, enabled: _canDrag),
        controller: controller,
      ),
    );
  }

  String _emptyLabel(List<ProxyNode>? nodes, String query) {
    if (nodes == null) {
      if (controller.connectionError != null) return '后端未连接';
      if (controller.nodesError != null) return '节点列表读取失败';
      return '正在读取节点';
    }
    if (nodes.isEmpty) return '还没有节点';
    if (query.isEmpty && widget.favoritesOnly && !_readOnly) return '暂无收藏节点';
    return '未找到匹配的节点';
  }
}

class _NodeRow extends StatelessWidget {
  const _NodeRow({
    required this.node,
    required this.selected,
    required this.batchSelected,
    required this.showSelection,
    required this.reading,
    required this.testing,
    required this.canAct,
    required this.canRequest,
    required this.onSelect,
    required this.onToggleSelection,
    required this.onTest,
    required this.showEdit,
    required this.onEdit,
    required this.onDelete,
    required this.dragHandle,
    required this.controller,
  });

  final ProxyNode node;
  final bool selected;
  final bool batchSelected;
  final bool showSelection;
  final LatencyReading? reading;
  final bool testing;
  final bool canAct;
  final bool canRequest;
  final VoidCallback? onSelect;
  final VoidCallback? onToggleSelection;
  final VoidCallback? onTest;
  final bool showEdit;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final Widget? dragHandle;
  final PreviewController controller;

  @override
  Widget build(BuildContext context) {
    final reading = this.reading;
    final toggleSelection = onToggleSelection;
    final milliseconds = reading == null ? node.latency : reading.milliseconds;
    final latencyLabel = switch ((reading?.isTcp, milliseconds)) {
      (true, final int value) => 'TCP 可达 · $value ms',
      (true, null) when reading!.hasError => 'TCP 检测失败',
      (true, null) => 'TCP 未连通',
      (false, final int value) => '代理延迟 · $value ms',
      (false, null) when reading!.hasError => '检测失败',
      (_, final int value) => '延迟记录 · $value ms',
      (false, null) => '未测得延迟',
      _ => '未检测',
    };
    final latencyTone = switch (milliseconds) {
      final int value when value < 150 => context.colors.tertiary,
      final int value when value >= 300 => context.warning,
      _ => context.colors.onSurfaceVariant,
    };

    final identity = Row(
      children: [
        if (showSelection)
          Tooltip(
            message: '选择 ${node.name}',
            child: Checkbox(
              value: batchSelected,
              onChanged: toggleSelection == null ? null : (_) => toggleSelection(),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        Container(
          height: 40,
          width: 40,
          decoration: BoxDecoration(
            color: selected ? context.colors.primary.withValues(alpha: 0.13) : context.colors.surfaceContainer,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            selected ? Icons.hub_rounded : Icons.hub_outlined,
            color: selected ? context.colors.primary : context.colors.onSurfaceVariant,
            size: 21,
          ),
        ),
        const SizedBox(width: 13),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                node.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                [if (node.protocol != null) node.protocol!.toUpperCase(),
                  node.subscription ?? '手动节点'].join('  ·  '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12),
              ),
            ],
          ),
        ),
        if (node.favorite)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Icon(
              Icons.star_rounded,
              size: 17,
              color: context.warning,
              semanticLabel: '已收藏',
            ),
          ),
        if (dragHandle != null) dragHandle!,
      ],
    );

    final actions = Wrap(
      spacing: 8,
      runSpacing: 5,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Tag(latencyLabel, color: latencyTone),
        IconButton(
          tooltip: '检测延迟',
          onPressed: onTest,
          icon: testing ? const Spinner(label: '正在检测') : const Icon(Icons.speed_rounded),
        ),
        PopupMenuButton<String>(
          tooltip: '节点操作',
          enabled: canRequest,
          onSelected: (action) {
            switch (action) {
              case 'favorite':
                controller.toggleFavorite(node.id);
              case 'share':
                controller.copyNodeLink(node.id);
              case 'edit':
                onEdit?.call();
              case 'delete':
                onDelete?.call();
            }
          },
          itemBuilder: (_) => [
            if (showEdit)
              PopupMenuItem(value: 'edit', enabled: onEdit != null, child: const Text('编辑节点')),
            PopupMenuItem(value: 'favorite', child: Text(node.favorite ? '取消收藏' : '收藏节点')),
            const PopupMenuItem(value: 'share', child: Text('复制分享链接')),
            if (onDelete != null)
              const PopupMenuItem(value: 'delete', child: Text('删除节点')),
          ],
        ),
        if (selected)
          Tag('当前节点', color: context.colors.primary, icon: Icons.check_rounded)
        else
          OutlinedButton(
            onPressed: canAct ? () => controller.selectNode(node.id) : null,
            child: const Text('选用'),
          ),
      ],
    );

    return Semantics(
      container: true,
      selected: batchSelected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onSelect,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: selected || batchSelected
                ? Color.alphaBlend(context.colors.primary.withValues(alpha: 0.10), context.colors.surface)
                : context.colors.surface,
            border: Border.all(color: batchSelected ? context.colors.primary : selected
                ? context.colors.primary.withValues(alpha: 0.55) : context.colors.outline,
                width: batchSelected ? 1.5 : 1),
            borderRadius: BorderRadius.circular(15),
          ),
          child: LayoutBuilder(builder: (context, constraints) {
            if (constraints.maxWidth >= 565 &&
                MediaQuery.textScalerOf(context).scale(1) <= 1.25) {
              return Row(
                children: [
                  Expanded(child: identity),
                  const SizedBox(width: 15),
                  actions,
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [identity, const SizedBox(height: 8), actions],
            );
          }),
        ),
      ),
    );
  }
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
  bool _submitting = false;
  String? _error;

  Future<void> _submit() async {
    if (_submitting) return;
    if (_text.text.trim().isEmpty) {
      setState(() => _error = '请粘贴要导入的节点或配置文本。');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final done = await widget.controller.importText(
      _text.text,
      name: _name.text.trim(),
    );
    if (!mounted) return;
    if (done) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _submitting = false;
        _error = '导入未完成，请检查文本内容和代理状态。';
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
      title: const Text('导入节点'),
      scrollable: true,
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, minWidth: 260),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              enabled: !_submitting,
              maxLength: 96,
              decoration: const InputDecoration(
                labelText: '配置名称（可选）',
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              autofocus: true,
              enabled: !_submitting,
              controller: _text,
              autocorrect: false,
              enableSuggestions: false,
              minLines: 5,
              maxLines: 10,
              decoration: InputDecoration(
                labelText: '节点或配置文本',
                hintText: '粘贴节点链接、Clash YAML 或 sing-box JSON',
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
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting ? const Spinner(label: '正在导入') : const Text('导入'),
        ),
      ],
    ),
  );
}
