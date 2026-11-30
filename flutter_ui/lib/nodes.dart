import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'preview_controller.dart';

class NodesPage extends StatelessWidget {
  const NodesPage({
    super.key,
    required this.controller,
    required this.search,
    required this.searchFocus,
    required this.favoritesOnly,
    required this.onFavoritesChanged,
  });

  final PreviewController controller;
  final TextEditingController search;
  final FocusNode searchFocus;
  final bool favoritesOnly;
  final ValueChanged<bool> onFavoritesChanged;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: search,
      builder: (context, value, _) {
        final nodes = controller.nodes;
        final query = value.text.trim().toLowerCase();
        final visible = nodes?.where((node) {
          return (!favoritesOnly || node.favorite) &&
              (query.isEmpty ||
                  node.name.toLowerCase().contains(query) ||
                  node.protocol?.toLowerCase().contains(query) == true ||
                  node.subscription?.toLowerCase().contains(query) == true);
        }).toList(growable: false);
        return CustomScrollView(
          key: const PageStorageKey('nodes'),
          slivers: [
            SliverToBoxAdapter(
              child: TextField(
                key: const ValueKey('node-search'),
                controller: search,
                focusNode: searchFocus,
                decoration: InputDecoration(
                  labelText: '搜索节点',
                  hintText: '搜索名称、协议或订阅',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: value.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空搜索',
                          onPressed: search.clear,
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
                    FilterChip(
                      label: const Text('仅收藏'),
                      avatar: Icon(
                        favoritesOnly ? Icons.star_rounded : Icons.star_border_rounded,
                        size: 19,
                      ),
                      showCheckmark: false,
                      selected: favoritesOnly,
                      selectedColor: raised,
                      onSelected: onFavoritesChanged,
                    ),
                    if (visible != null)
                      Text(
                        '${visible.length} / ${nodes!.length} 个节点',
                        style: const TextStyle(color: muted, fontFeatures: numeric),
                      ),
                    IconButton(
                      tooltip: '刷新节点列表',
                      onPressed: controller.ready && controller.operation == null
                          ? controller.refreshNodes
                          : null,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                ),
              ),
            ),
            if (controller.nodesError case final message?)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(message, style: const TextStyle(color: rose)),
                ),
              ),
            if (visible == null || visible.isEmpty)
              SliverToBoxAdapter(
                child: Panel(
                  child: Column(
                    children: [
                      const Icon(Icons.hub_outlined, size: 29, color: muted),
                      const SizedBox(height: 10),
                      Text(
                        _emptyLabel(nodes, query),
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                      if (nodes?.isEmpty == true) ...[
                        const SizedBox(height: 5),
                        const Text(
                          '停止代理后可通过文本导入节点。',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: muted),
                        ),
                      ],
                    ],
                  ),
                ),
              )
            else
              SliverList.builder(
                itemCount: visible.length,
                itemBuilder: (context, i) {
                  final node = visible[i];
                  return Padding(
                    key: ValueKey(node.id),
                    padding: const EdgeInsets.only(bottom: 9),
                    child: _NodeRow(
                      node: node,
                      selected: controller.status.value?.currentNodeId == node.id,
                      controller: controller,
                    ),
                  );
                },
              ),
            const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
          ],
        );
      },
    );
  }

  String _emptyLabel(List<ProxyNode>? nodes, String query) {
    if (nodes == null) {
      if (controller.connectionError != null) return '后端未连接';
      if (controller.nodesError != null) return '节点列表读取失败';
      return '正在读取节点';
    }
    if (nodes.isEmpty) return '还没有节点';
    if (query.isEmpty && favoritesOnly) return '暂无收藏节点';
    return '未找到匹配的节点';
  }
}

class _NodeRow extends StatelessWidget {
  const _NodeRow({
    required this.node,
    required this.selected,
    required this.controller,
  });

  final ProxyNode node;
  final bool selected;
  final PreviewController controller;

  @override
  Widget build(BuildContext context) {
    final reading = controller.readingFor(node.id);
    final milliseconds = reading == null ? node.latency : reading.milliseconds;
    final testing = controller.testingNode == node.id;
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
      final int value when value < 150 => mint,
      final int value when value >= 300 => amber,
      _ => muted,
    };

    final identity = Row(
      children: [
        Container(
          height: 40,
          width: 40,
          decoration: BoxDecoration(
            color: selected ? mint.withValues(alpha: 0.13) : raised,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            selected ? Icons.hub_rounded : Icons.hub_outlined,
            color: selected ? mint : muted,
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
                style: const TextStyle(color: muted, fontSize: 12),
              ),
            ],
          ),
        ),
        if (node.favorite)
          const Padding(
            padding: EdgeInsets.only(left: 8),
            child: Icon(
              Icons.star_rounded,
              size: 17,
              color: amber,
              semanticLabel: '已收藏',
            ),
          ),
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
          onPressed: controller.canAct ? () => controller.testNode(node.id) : null,
          icon: testing ? const Spinner(label: '正在检测') : const Icon(Icons.speed_rounded),
        ),
        if (selected)
          const Tag('当前节点', color: mint, icon: Icons.check_rounded)
        else
          OutlinedButton(
            onPressed: controller.canAct ? () => controller.selectNode(node.id) : null,
            child: const Text('选用'),
          ),
      ],
    );

    return Semantics(
      container: true,
      selected: selected,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF1C2D34) : surface,
          border: Border.all(color: selected ? const Color(0xFF46786F) : border),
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
