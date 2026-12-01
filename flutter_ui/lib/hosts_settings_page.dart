import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';

import '_settings_page_support.dart';
import 'backend.dart' show responseObject;

class HostsSettingsPage extends StatefulWidget {
  const HostsSettingsPage({
    super.key,
    required this.request,
    this.available = true,
    this.allowChanges = true,
    this.configApplyStatus,
  });

  final SettingsRequest request;
  final bool available;
  final bool allowChanges;
  final String? configApplyStatus;

  @override
  State<HostsSettingsPage> createState() => _HostsSettingsPageState();
}

class _HostsSettingsPageState extends State<HostsSettingsPage>
    with SettingsActions<HostsSettingsPage> {
  static const _systemHostsId = 'system-hosts';
  static final _random = Random.secure();
  Map<String, Object?>? _settings;
  List<Map<String, Object?>> _systemHosts = [];
  String? _selectedId;

  @override
  bool get available => widget.available;
  bool get _canRead => available && !busy;
  bool get _canWrite => _canRead && widget.allowChanges && _settings != null;

  List<Map<String, Object?>> get _hostSets => _settings == null
      ? []
      : settingsRows(_settings!['rule_sets'])
          .where((set) => set['kind'] == 'hosts')
          .toList();

  static String _id(String prefix) {
    final suffix = List.generate(4, (_) => _random.nextInt(1 << 16)
        .toRadixString(16).padLeft(4, '0')).join();
    return '$prefix-$suffix';
  }

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(HostsSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.available && available && _settings == null) _scheduleLoad();
  }

  void _scheduleLoad() {
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_load()));
  }

  void _acceptSettings(Map<String, Object?> settings, String? selection) {
    _settings = settings;
    final sets = _hostSets;
    _selectedId = sets.any((set) => set['id'] == selection)
        ? selection
        : (sets.isEmpty ? null : sets.first['id'] as String);
  }

  Future<void> _loadSystemHosts() async {
    if (!mounted || _selectedId != _systemHostsId) return;
    final entries = settingsRows(await widget.request('hosts_read_system', {}));
    if (mounted) setState(() => _systemHosts = entries);
  }

  Future<bool> _load() => runAction('读取 Hosts', () async {
    final settings = responseObject(await widget.request('dns_get', {}));
    if (!mounted) return;
    setState(() => _acceptSettings(settings, _selectedId));
    await _loadSystemHosts();
  });

  Future<void> _select(String id) async {
    if (!_canRead || _selectedId == id) return;
    setState(() {
      _selectedId = id;
      actionError = null;
    });
    if (id == _systemHostsId) {
      await runAction('读取系统 Hosts', _loadSystemHosts);
    }
  }

  Future<bool> _save(List<Map<String, Object?>> sets, {String? selection}) async {
    if (!_canWrite) return false;
    final previousId = _selectedId;
    final saved = await runAction('保存 Hosts 设置', () async {
      final settings = responseObject(await widget.request('dns_update', {
        'settings': {'rule_sets': sets},
        'scope': 'hosts',
        'apply': true,
      }));
      if (mounted) setState(() => _acceptSettings(settings, selection ?? previousId));
    });
    if (saved && mounted && previousId != _selectedId && _selectedId == _systemHostsId) {
      await runAction('读取系统 Hosts', _loadSystemHosts);
    }
    return saved;
  }

  Future<bool> _updateSet(
    Map<String, Object?> set,
    Map<String, Object?> patch,
  ) => _save([
    for (final item in _hostSets)
      if (item['id'] == set['id']) {...item, ...patch} else item,
  ]);

  Future<void> _createSet() async {
    final value = await editSettingsText(
      context,
      title: '新建 Hosts 集',
      initialValue: '',
      hint: '例如开发环境',
      validate: (value) {
        final name = value.trim().toLowerCase();
        if (name.isEmpty) return '请输入规则集名称';
        if (_hostSets.any((set) => (set['name'] as String).toLowerCase() == name)) {
          return '此名称已存在';
        }
        return null;
      },
    );
    if (!mounted || value == null) return;
    final id = _id('hosts-set');
    await _save([
      ..._hostSets,
      {
        'id': id,
        'name': value.trim(),
        'kind': 'hosts',
        'builtin': false,
        'read_only': false,
        'enabled': true,
        'dns_rules': <Object?>[],
        'hosts': <Object?>[],
      },
    ], selection: id);
  }

  Future<void> _deleteSet(Map<String, Object?> set) async {
    if (set['builtin'] == true || set['read_only'] == true) return;
    final accepted = await confirmSettingsAction(
      context, '删除 Hosts 集', '删除「${set['name']}」及其中所有映射？',
    );
    if (!mounted || !accepted) return;
    await _save(_hostSets.where((item) => item['id'] != set['id']).toList());
  }

  Future<void> _moveSet(int index, int target) async {
    if (!_canWrite || index == target) return;
    final ordered = _hostSets;
    ordered.insert(target, ordered.removeAt(index));
    await _save(ordered);
  }

  Future<void> _editEntry(
    Map<String, Object?> set, [
    Map<String, Object?>? entry,
  ]) async {
    if (!_canWrite || set['read_only'] == true) return;
    final entries = settingsRows(set['hosts']);
    final id = entry?['id'] ?? _id('host');
    final form = GlobalKey<FormState>();
    var domain = entry?['domain'] as String? ?? '';
    var address = entry?['addr'] as String? ?? '';
    var enabled = entry == null || entry['enabled'] == true;
    String normalizedDomain(String value) =>
        value.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');

    final saved = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text(entry == null ? '添加映射' : '编辑映射'),
          content: SizedBox(
            width: 420,
            child: Form(
              key: form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    autofocus: true,
                    autocorrect: false,
                    initialValue: domain,
                    decoration: const InputDecoration(labelText: '精确域名'),
                    onChanged: (value) => domain = value,
                    validator: (value) {
                      final host = normalizedDomain(value ?? '');
                      if (host.isEmpty || host.contains(RegExp(r'[\s*:/?#@]'))) {
                        return '请输入精确域名';
                      }
                      if (entries.any((row) => row['id'] != id &&
                          normalizedDomain(row['domain'] as String) == host)) {
                        return '此规则集中已有相同域名';
                      }
                      return null;
                    },
                  ),
                  TextFormField(
                    autocorrect: false,
                    initialValue: address,
                    decoration: const InputDecoration(labelText: 'IPv4 或 IPv6'),
                    onChanged: (value) => address = value,
                    validator: (value) {
                      final ip = (value ?? '').trim();
                      if (ip.contains('%') || InternetAddress.tryParse(ip) == null) {
                        return '请输入有效的 IPv4 或 IPv6 地址';
                      }
                      return null;
                    },
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用映射'),
                    value: enabled,
                    onChanged: (value) => setDialogState(() => enabled = value),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) {
                  Navigator.pop(context, <String, Object?>{
                    'id': id, 'domain': normalizedDomain(domain),
                    'addr': address.trim(), 'enabled': enabled,
                  });
                }
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || saved == null) return;
    await _updateSet(set, {
      'hosts': [
        for (final row in entries) if (row['id'] == id) saved else row,
        if (entry == null) saved,
      ],
    });
  }

  Future<void> _deleteEntry(
    Map<String, Object?> set, Map<String, Object?> entry,
  ) async {
    final accepted = await confirmSettingsAction(
      context, '删除映射', '删除「${entry['domain']}」的 Hosts 映射？',
    );
    if (!mounted || !accepted) return;
    await _updateSet(set, {
      'hosts': settingsRows(set['hosts']).where((row) => row['id'] != entry['id']).toList(),
    });
  }

  void _toggleEntry(Map<String, Object?> set, Map<String, Object?> entry, bool enabled) {
    unawaited(_updateSet(set, {
      'hosts': [
        for (final row in settingsRows(set['hosts']))
          if (row['id'] == entry['id']) {...row, 'enabled': enabled} else row,
      ],
    }));
  }

  @override
  Widget build(BuildContext context) {
    final sets = _hostSets;
    final index = sets.indexWhere((set) => set['id'] == _selectedId);
    final selected = index < 0 ? null : sets[index];
    final system = selected?['id'] == _systemHostsId;
    final readOnly = system || selected?['read_only'] == true;
    final entries = system
        ? _systemHosts
        : selected == null ? <Map<String, Object?>>[] : settingsRows(selected['hosts']);
    final canEdit = _canWrite && !readOnly;

    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ...actionFeedback,
                configApplyFeedback(widget.configApplyStatus),
                if (!available) const Text('等待预览后端连接。'),
                SettingsSection('Hosts 规则集', [
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: _canRead ? _load : null,
                        icon: const Icon(Icons.refresh),
                        label: const Text('刷新'),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: _canWrite ? _createSet : null,
                        icon: const Icon(Icons.add),
                        label: const Text('新建 Hosts 集'),
                      ),
                    ],
                  ),
                  ReorderableListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    buildDefaultDragHandles: false,
                    itemCount: sets.length,
                    onReorder: (oldIndex, newIndex) => unawaited(
                      _moveSet(oldIndex, newIndex > oldIndex ? newIndex - 1 : newIndex),
                    ),
                    itemBuilder: (context, i) {
                      final set = sets[i];
                      return ListTile(
                        key: ValueKey(set['id']),
                        selected: i == index,
                        title: Text(set['name'] as String),
                        onTap: _canRead ? () => _select(set['id'] as String) : null,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '上移',
                              onPressed: _canWrite && i > 0 ? () => _moveSet(i, i - 1) : null,
                              icon: const Icon(Icons.arrow_upward),
                            ),
                            IconButton(
                              tooltip: '下移',
                              onPressed: _canWrite && i + 1 < sets.length ? () => _moveSet(i, i + 1) : null,
                              icon: const Icon(Icons.arrow_downward),
                            ),
                            ReorderableDragStartListener(
                              index: i, enabled: _canWrite, child: const Icon(Icons.drag_handle),
                            ),
                            Switch(
                              value: set['enabled'] == true,
                              onChanged: _canWrite ? (enabled) => _updateSet(set, {'enabled': enabled}) : null,
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ]),
                if (selected != null)
                  SettingsSection(selected['name'] as String, [
                    if (readOnly) const Text('系统 Hosts 只读。开启规则集后将参与应用解析。'),
                    if (!readOnly) Wrap(
                      spacing: 8,
                      children: [
                        FilledButton.tonal(
                          onPressed: canEdit ? () => _editEntry(selected) : null,
                          child: const Text('添加映射'),
                        ),
                        if (selected['builtin'] != true)
                          TextButton(
                            onPressed: canEdit ? () => _deleteSet(selected) : null,
                            child: const Text('删除规则集'),
                          ),
                      ],
                    ),
                    if (!busy && entries.isEmpty) const Text('暂无映射。'),
                  ]),
              ],
            ),
          ),
        ),
        if (selected != null)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
            sliver: SliverList.builder(
              itemCount: entries.length,
              itemBuilder: (context, i) {
                final entry = entries[i];
                return ListTile(
                  key: ValueKey(entry['id']),
                  title: Text(entry['domain'] as String),
                  subtitle: SelectableText(entry['addr'] as String),
                  onTap: canEdit ? () => _editEntry(selected, entry) : null,
                  trailing: readOnly ? null : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch(
                        value: entry['enabled'] == true,
                        onChanged: canEdit ? (enabled) => _toggleEntry(selected, entry, enabled) : null,
                      ),
                      IconButton(
                        tooltip: '删除映射',
                        onPressed: canEdit ? () => _deleteEntry(selected, entry) : null,
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
