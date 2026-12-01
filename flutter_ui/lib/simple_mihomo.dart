import 'dart:async';

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'preview_controller.dart';
import 'simple_support.dart';
import 'ui_motion.dart';

class SimpleMihomo extends StatefulWidget {
  const SimpleMihomo({super.key, required this.controller, required this.status, required this.request});

  final PreviewController controller;
  final ProxyStatus? status;
  final SimpleRequest request;

  @override
  State<SimpleMihomo> createState() => _SimpleMihomoState();
}

class _SimpleMihomoState extends State<SimpleMihomo> {
  List<SimpleMihomoGroup> _groups = const [];
  _Template? _template;
  Timer? _timer;
  Object? _route, _error;
  String _query = '';
  bool _visible = false, _reading = false, _busy = false, _loaded = false;

  bool get _running => widget.status?.running == true && widget.status?.coreType == 'mihomo';
  bool get _allowed => widget.controller.canAct && !_busy && !_reading;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.of(context);
    _schedule(Duration.zero);
  }

  @override
  void didUpdateWidget(covariant SimpleMihomo oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRoute();
    if (_timer == null && !_reading && !_busy) _schedule(Duration.zero);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _syncRoute() {
    final route = widget.status?.routeKey;
    if (route == _route) return;
    _route = route;
    _groups = const [];
    _loaded = false;
    _schedule(Duration.zero);
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    _timer = _visible && !_busy ? Timer(delay, _read) : null;
  }

  Future<void> _read() async {
    _timer = null;
    if (!_visible || _busy || _reading) return;
    if (!widget.controller.canAct) {
      _schedule(const Duration(seconds: 1));
      return;
    }
    _syncRoute();
    final route = _route;
    _reading = true;
    try {
      if (_template == null) {
        final template = _Template.fromWire(await widget.request('get_mihomo_template', const {}));
        if (!mounted || !_visible) return;
        setState(() => _template = template);
      }
      final groups = _running
          ? decodeSimpleGroups(await widget.request('list_mihomo_proxy_groups', const {}))
          : const <SimpleMihomoGroup>[];
      if (!mounted || !_visible || route != _route) return;
      setState(() {
        _groups = groups;
        _error = null;
        _loaded = true;
      });
    } on Object catch (error) {
      if (mounted && _visible && route == _route) setState(() {
        _error = error;
        _loaded = true;
      });
    } finally {
      _reading = false;
      if (mounted) _schedule(Duration(seconds: route != _route ? 0 : _running ? 5 : 1));
    }
  }

  Future<void> _run(Future<void> Function() action, {bool reload = false}) async {
    if (!_allowed) return;
    _timer?.cancel();
    _timer = null;
    setState(() { _busy = true; _error = null; });
    try {
      await action();
    } on Object catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _schedule(reload ? Duration.zero : const Duration(seconds: 5));
      }
    }
  }

  Future<void> _select(SimpleMihomoGroup group, String selected) async {
    if (group.current == selected || !_running || !group.selector) return;
    final route = _route;
    await _run(() async {
      final groups = decodeSimpleGroups(await widget.request('select_mihomo_proxy_group', {
        'group': group.name, 'member': selected,
      }));
      if (mounted && route == _route) setState(() => _groups = groups);
    });
  }

  Future<void> _switch(OutboundMode mode) async {
    await _run(() async {
      if (!await widget.controller.setOutboundMode(mode) || !mounted) return;
      setState(() {
        _groups = const [];
        _loaded = false;
      });
    }, reload: true);
  }

  Future<void> _closeConnections() async {
    if (!_running) return;
    await _run(() async {
      final reply = responseObject(await widget.request('traffic_close_all', const {}));
      if (textField(reply['error']) case final error?) throw error;
      if (!reply.containsKey('data')) throw BackendFailure.reply;
    });
  }

  Future<void> _reorder(int oldIndex, int newIndex, List<SimpleMihomoGroup> all, List<SimpleMihomoGroup> visible) async {
    if (!_allowed || visible.length < 2) return;
    final insertion = newIndex > oldIndex ? newIndex - 1 : newIndex;
    if (oldIndex == insertion) return;
    final moved = visible[oldIndex].name;
    final target = visible[insertion].name;
    final ids = all.map((group) => group.name).toList()..remove(moved);
    ids.insert(ids.indexOf(target) + (insertion > oldIndex ? 1 : 0), moved);
    await _run(() async {
      final order = (await widget.request('reorder_mihomo_groups', {'ids': ids}) as List).cast<String>();
      final template = _template;
      if (mounted && template != null) {
        setState(() => _template = _Template(template.fields, template.useForActive, order));
      }
    });
  }

  Future<void> _editTemplate(_Template template) async {
    await _run(() async {
      final english = context.simpleEnglish;
      final saved = await showDialog<_Template>(
        context: context,
        barrierDismissible: false,
        animationStyle: PreviewMotion.dialogStyle(context),
        builder: (dialog) => SimpleLanguage(
          english: english,
          child: _MihomoTemplateEditor(template: template, request: widget.request),
        ),
      );
      if (mounted && saved != null) setState(() {
        _template = saved;
        _groups = const [];
        _loaded = false;
      });
    }, reload: true);
  }

  @override
  Widget build(BuildContext context) {
    final ranks = {
      for (final (index, id) in (_template?.groupOrder ?? const <String>[]).indexed) id: index,
    };
    final sorted = _groups.indexed.toList()..sort((a, b) {
      final rank = (ranks[a.$2.name] ?? ranks.length).compareTo(ranks[b.$2.name] ?? ranks.length);
      return rank == 0 ? a.$1.compareTo(b.$1) : rank;
    });
    final all = sorted.map((entry) => entry.$2).toList(growable: false);
    final query = _query.trim().toLowerCase();
    final filtered = all.where((group) => query.isEmpty || group.matches(query)).toList(growable: false);
    final outbound = OutboundMode.values.where((mode) => mode.name == widget.status?.outboundMode).firstOrNull;
    final modeLabel = context.simpleText('路由模式', 'Routing mode');
    final template = _template;
    return ReorderableListView.builder(
      padding: simplePadding,
      buildDefaultDragHandles: false,
      itemCount: filtered.length,
      onReorder: (oldIndex, newIndex) => unawaited(_reorder(oldIndex, newIndex, all, filtered)),
      header: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SimpleHeader(context.simpleText('策略组', 'Policy groups'),
            context.simpleText('查看和管理 Mihomo 策略组。', 'View and manage Mihomo policy groups.')),
          const SizedBox(height: 7),
          SimpleSegments<OutboundMode>(
            value: outbound, label: modeLabel, onChanged: _allowed ? _switch : null,
            options: {
              OutboundMode.rule: context.simpleText('规则', 'Rule'),
              OutboundMode.global: context.simpleText('全局', 'Global'),
              OutboundMode.direct: context.simpleText('直连', 'Direct'),
            },
          ),
          const SizedBox(height: 7),
          SimpleMessage(context.simpleText('Mihomo 由策略组选择节点，可在节点管理里查看选中状态。',
            'Mihomo policy groups select servers. Manage nodes shows each selection.')),
          const SizedBox(height: 7),
          TextField(
            autocorrect: false, enableSuggestions: false,
            decoration: InputDecoration(
              isDense: true, prefixIcon: const Icon(Icons.search_rounded),
              hintText: context.simpleText('搜索策略组或成员', 'Search groups or members'),
            ),
            onChanged: (value) => setState(() => _query = value),
          ),
          const SizedBox(height: 6),
          Wrap(spacing: 5, runSpacing: 3, children: [
            OutlinedButton(onPressed: _allowed && template != null ? () => unawaited(_editTemplate(template)) : null,
              child: Text(context.simpleText('覆写模板', 'Template'))),
            TextButton(onPressed: _allowed ? () => _schedule(Duration.zero) : null,
              child: Text(context.simpleText('刷新', 'Refresh'))),
            TextButton(onPressed: _allowed && _running ? () => unawaited(_closeConnections()) : null,
              child: Text(context.simpleText('关闭连接', 'Close connections'))),
          ]),
          if (_error case final error?) ...[
            const SizedBox(height: 7),
            SimpleMessage(simpleError(context, error)),
          ],
          if (filtered.isEmpty) ...[
            const SizedBox(height: 7),
            SimpleMessage(!_running ? context.simpleText('启动 Mihomo 后可查看策略组。', 'Start Mihomo to see policy groups.')
                : !_loaded ? context.simpleText('正在读取策略组…', 'Loading policy groups…')
                : context.simpleText('没有匹配的策略组。', 'No matching policy groups.')),
          ],
          const SizedBox(height: 7),
        ],
      ),
      itemBuilder: (context, index) => _groupRow(filtered[index], index, filtered.length),
    );
  }

  Widget _groupRow(SimpleMihomoGroup group, int index, int count) => Padding(
    key: ValueKey(group.name),
    padding: const EdgeInsets.only(bottom: 6),
    child: SimpleSurface(child: Row(children: [
      if (count > 1)
        Padding(
          padding: const EdgeInsets.only(right: 7),
          child: ReorderableDragStartListener(
            index: index,
            enabled: _allowed,
            child: Tooltip(message: context.simpleText('拖动排序', 'Drag to reorder'), child: const Icon(Icons.drag_handle, size: 16)),
          ),
        ),
      Expanded(child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(group.label(group.name), maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600)),
          Text('${group.type} · ${group.current.isEmpty ? '—' : group.label(group.current)}',
            maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: context.colors.onSurfaceVariant)),
        ],
      )),
      const SizedBox(width: 8),
      if (group.selector && group.members.isNotEmpty)
        Flexible(child: DropdownButton<String>(
          isExpanded: true,
          value: group.members.contains(group.current) ? group.current : null,
          hint: Text(context.simpleText('切换成员', 'Select member')),
          items: [
            for (final member in group.members)
              DropdownMenuItem(value: member, child: Text(group.label(member), overflow: TextOverflow.ellipsis)),
          ],
          onChanged: !_allowed ? null : (member) {
            if (member != null) unawaited(_select(group, member));
          },
        ))
      else
        Text(context.simpleText('自动', 'Automatic'), style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 11)),
    ])),
  );
}

class SimpleMihomoGroup {
  SimpleMihomoGroup(Map<String, Object?> data)
      : name = data['name'] as String,
        type = data['group_type'] as String,
        current = data['now'] as String,
        members = (data['all'] as List).cast<String>().toSet().toList(growable: false),
        labels = data['labels'] == null ? const {} : responseObject(data['labels']).cast<String, String>();

  final String name, type, current;
  final List<String> members;
  final Map<String, String> labels;

  bool get selector => type.toLowerCase() == 'selector';

  String label(String value) => labels[value] ?? value;

  bool matches(String query) => [
    label(name), current, label(current), ...members.map(label),
  ].join(' ').toLowerCase().contains(query);
}

List<SimpleMihomoGroup> decodeSimpleGroups(Object? data) =>
    simpleRows(data).map(SimpleMihomoGroup.new).toList(growable: false);

/// The live selector can point to other groups. Follow only existing members
/// and require a unique stable outbound tag before attributing a server.
Map<String, List<String>> simpleMihomoSelections(List<SimpleMihomoGroup> groups, Iterable<String> nodeIds) {
  final byName = {for (final group in groups) group.name: group};
  final byTag = <String, String?>{};
  for (final id in nodeIds) {
    final tag = 'node-${id.length <= 16 ? id : id.substring(0, 16)}';
    byTag[tag] = byTag.containsKey(tag) ? null : id;
  }
  final selected = <String, List<String>>{};
  for (final group in groups) {
    final visited = <String>{};
    var current = group;
    while (visited.add(current.name) && current.members.contains(current.current)) {
      final child = byName[current.current];
      if (child != null) {
        current = child;
        continue;
      }
      final id = byTag[current.current];
      if (id != null) (selected[id] ??= []).add(group.label(group.name));
      break;
    }
  }
  return selected;
}

class _Template {
  const _Template(this.fields, this.useForActive, this.groupOrder);

  factory _Template.fromWire(Object? raw) {
    final data = responseObject(raw);
    return _Template(responseObject(data['template']), data['use_for_active'] == true,
      (data['group_order'] as List).cast<String>());
  }

  final Map<String, Object?> fields;
  final bool useForActive;
  final List<String> groupOrder;
}

class _MihomoTemplateEditor extends StatefulWidget {
  const _MihomoTemplateEditor({required this.template, required this.request});

  final _Template template;
  final SimpleRequest request;

  @override
  State<_MihomoTemplateEditor> createState() => _MihomoTemplateEditorState();
}

class _MihomoTemplateEditorState extends State<_MihomoTemplateEditor> {
  late final _url = TextEditingController(text: textField(widget.template.fields['url']));
  late final _override = TextEditingController(text: textField(widget.template.fields['override_yaml']));
  late String _ini = textField(widget.template.fields['ini']) ?? '';
  late bool _useForActive = widget.template.useForActive;
  Object? _error;
  bool _busy = false;

  @override
  void dispose() {
    _url.dispose();
    _override.dispose();
    super.dispose();
  }

  Future<void> _apply({bool fetch = false}) async {
    if (_busy) return;
    final url = _url.text.trim();
    setState(() { _busy = true; _error = null; });
    try {
      if (fetch) {
        final value = await widget.request('fetch_mihomo_template', {'url': url}) as String;
        if (mounted) setState(() => _ini = value);
      } else {
        final saved = _Template.fromWire(await widget.request('save_mihomo_template', {
          'template': {'url': url, 'ini': _ini, 'override_yaml': _override.text},
          'use_for_active': _useForActive,
        }));
        if (mounted) Navigator.of(context).pop(saved);
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      scrollable: true,
      title: Text(context.simpleText('Mihomo 覆写模板', 'Mihomo template')),
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(context.simpleText('下载远程模板，也可补充本地 YAML 覆写。', 'Fetch a remote template and add local YAML overrides.')),
            const SizedBox(height: 9),
            TextField(controller: _url, enabled: !_busy, autocorrect: false, enableSuggestions: false,
              decoration: InputDecoration(labelText: context.simpleText('模板链接', 'Template URL'))),
            TextButton(
              onPressed: _busy ? null : () => unawaited(_apply(fetch: true)),
              child: Text(context.simpleText('下载模板', 'Fetch template')),
            ),
            if (_ini.isNotEmpty) Text(context.simpleText('已载入模板内容', 'Template content loaded')),
            TextField(controller: _override, enabled: !_busy, autocorrect: false, enableSuggestions: false,
              minLines: 6, maxLines: 9,
              decoration: InputDecoration(labelText: context.simpleText('YAML 覆写', 'YAML overrides'), alignLabelWithHint: true)),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _useForActive,
              title: Text(context.simpleText('用于当前配置', 'Apply to current profile')),
              onChanged: _busy ? null : (value) => setState(() => _useForActive = value ?? false),
            ),
            if (_error case final error?) SimpleMessage(simpleError(context, error)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(), child: Text(context.simpleText('取消', 'Cancel'))),
        FilledButton(onPressed: _busy ? null : _apply, child: Text(context.simpleText('保存', 'Save'))),
      ],
    ),
  );
}
