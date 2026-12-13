import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import 'backend.dart';
import 'node_editor.dart';
import 'simple_support.dart';
import 'ui_motion.dart';

typedef SimpleCanWrite = bool Function();

Future<void> showSimpleImport(
  BuildContext context, {
  required SimpleRequest request,
  required SimpleCanWrite canWrite,
  Map<String, Object?> settings = const {},
  String? url,
  String? name,
}) async {
  final english = context.simpleEnglish;
  final handoff = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    animationStyle: PreviewMotion.dialogStyle(context),
    builder: (context) => SimpleLanguage(
      english: english,
      child: _SimpleImportDialog(request: request, canWrite: canWrite, url: url, name: name),
    ),
  );
  if (handoff != true || !context.mounted || !canWrite()) return;
  await showNodeEditor(
    context,
    settings: settings,
    canWrite: canWrite,
    request: (method, params) => request(method.wireName, params),
  );
}

enum _ImportKind { url, file, text, link, manual, custom }

class _SimpleImportDialog extends StatefulWidget {
  const _SimpleImportDialog({required this.request, required this.canWrite, this.url, this.name});

  final SimpleRequest request;
  final SimpleCanWrite canWrite;
  final String? url, name;

  @override
  State<_SimpleImportDialog> createState() => _SimpleImportDialogState();
}

class _SimpleImportDialogState extends State<_SimpleImportDialog> {
  late final _name = TextEditingController(text: widget.name);
  late final _url = TextEditingController(text: widget.url);
  final _text = TextEditingController();
  final _link = TextEditingController();
  final _custom = TextEditingController();
  final _minutes = TextEditingController(text: '1440');
  _ImportKind _kind = _ImportKind.url;
  String? _file;
  int _interval = 1440;
  bool _viaProxy = false, _busy = false, _picking = false;
  Object? _error;

  @override
  void dispose() {
    for (final field in [_name, _url, _text, _link, _custom, _minutes]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _pick() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final file = await openFile(acceptedTypeGroups: [
        XTypeGroup(label: context.simpleText('配置文件', 'Configuration files'), extensions: const ['yaml', 'yml', 'json', 'txt']),
        XTypeGroup(label: context.simpleText('所有文件', 'All files')),
      ]);
      if (mounted && file != null) setState(() => _file = file.path);
    } on Object catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  bool get _valid {
    final rawUrl = Uri.tryParse(_url.text.trim());
    final minutes = _interval < 0 ? int.tryParse(_minutes.text.trim()) : _interval;
    return switch (_kind) {
      _ImportKind.url => rawUrl != null && const {'https', 'http'}.contains(rawUrl.scheme) &&
          rawUrl.host.isNotEmpty && minutes != null && minutes >= 0 && minutes <= 4294967295 &&
          (_interval >= 0 || minutes > 0),
      _ImportKind.file => _file?.isNotEmpty == true,
      _ImportKind.text => _text.text.trim().isNotEmpty,
      _ImportKind.link => _link.text.trim().isNotEmpty,
      _ImportKind.custom => _custom.text.trim().isNotEmpty,
      _ImportKind.manual => true,
    };
  }

  Future<void> _save() async {
    if (_busy || !_valid || !widget.canWrite()) return;
    if (_kind == _ImportKind.manual) {
      Navigator.of(context).pop(true);
      return;
    }
    final name = _name.text.trim();
    final common = <String, Object?>{if (name.isNotEmpty) 'name': name};
    final interval = _interval < 0 ? int.tryParse(_minutes.text.trim()) ?? 0 : _interval;
    final (method, params) = switch (_kind) {
      _ImportKind.url => ('profiles_import_url', <String, Object?>{
        ...common, 'url': _url.text.trim(), 'via_proxy': _viaProxy,
        'auto_update': interval > 0, 'auto_update_interval_min': interval > 0 ? interval : 1440,
      }),
      _ImportKind.file => ('profiles_import_file', <String, Object?>{...common, 'path': _file}),
      _ImportKind.text => ('profiles_import_text', <String, Object?>{...common, 'content': _text.text}),
      _ImportKind.custom => ('profiles_import_custom', <String, Object?>{...common, 'content': _custom.text}),
      _ImportKind.link => ('add_subscription_node', <String, Object?>{'name': common['name'], 'uri': _link.text.trim(), 'node': null}),
      _ImportKind.manual => throw StateError('Manual node is handled by the shared editor.'),
    };
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.request(method, params);
      if (mounted) Navigator.of(context).pop(false);
    } on Object catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final language = context.simpleText;
    final kinds = <_ImportKind, String>{
      _ImportKind.url: language('订阅链接', 'Subscription URL'),
      _ImportKind.file: language('本地文件', 'Local file'),
      _ImportKind.text: language('批量粘贴', 'Paste content'),
      _ImportKind.link: language('单条节点链接', 'Single share link'),
      _ImportKind.manual: language('手动填写节点', 'Enter server details'),
      _ImportKind.custom: language('自定义配置', 'Custom config'),
    };
    return PopScope(
      canPop: !_busy && !_picking,
      child: AlertDialog(
        scrollable: true,
        title: Text(language('添加配置', 'Add profile')),
        content: SizedBox(
          width: 430,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              InputDecorator(
                decoration: InputDecoration(labelText: language('配置来源', 'Profile source'), isDense: true),
                child: DropdownButtonHideUnderline(child: DropdownButton<_ImportKind>(
                  value: _kind,
                  isExpanded: true,
                  isDense: true,
                  items: [
                    for (final entry in kinds.entries)
                      DropdownMenuItem(value: entry.key, child: Text(entry.value)),
                  ],
                  onChanged: _busy || _picking ? null : (value) {
                    if (value != null) setState(() { _kind = value; _error = null; });
                  },
                )),
              ),
              if (_kind != _ImportKind.manual) ...[
                const SizedBox(height: 10),
                _field(_name, language('名称（可选）', 'Name (optional)')),
              ],
              const SizedBox(height: 10),
              switch (_kind) {
                _ImportKind.url => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _field(_url, language('订阅链接', 'Subscription URL'), uri: true),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(language('通过代理下载', 'Download through the proxy')),
                      value: _viaProxy,
                      onChanged: _busy ? null : (value) => setState(() => _viaProxy = value),
                    ),
                    InputDecorator(
                      decoration: InputDecoration(labelText: language('自动更新', 'Automatic updates'), isDense: true),
                      child: DropdownButtonHideUnderline(child: DropdownButton<int>(
                        value: _interval,
                        isExpanded: true,
                        isDense: true,
                        items: [
                          DropdownMenuItem(value: 0, child: Text(language('关闭', 'Off'))),
                          DropdownMenuItem(value: 60, child: Text(language('每小时', 'Hourly'))),
                          DropdownMenuItem(value: 720, child: Text(language('每 12 小时', 'Every 12 hours'))),
                          DropdownMenuItem(value: 1440, child: Text(language('每天', 'Daily'))),
                          DropdownMenuItem(value: -1, child: Text(language('自定义', 'Custom'))),
                        ],
                        onChanged: _busy ? null : (value) {
                          if (value != null) setState(() => _interval = value);
                        },
                      )),
                    ),
                    if (_interval < 0) ...[
                      const SizedBox(height: 10),
                      _field(_minutes, language('更新间隔（分钟）', 'Interval in minutes'), numeric: true),
                    ],
                  ],
                ),
                _ImportKind.file => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _busy || _picking ? null : _pick,
                      icon: const Icon(Icons.folder_open_outlined, size: 17),
                      label: Text(language('选择文件', 'Choose file')),
                    ),
                    if (_file != null) SelectableText(_file!),
                  ],
                ),
                _ImportKind.text => _field(_text, language('订阅原文或多行节点链接', 'Subscription content or share links'), lines: 6),
                _ImportKind.link => _field(_link, language('节点分享链接', 'Server share link'), lines: 3),
                _ImportKind.manual => Text(language('在节点表单中选择协议并填写连接参数。', 'Choose the protocol and enter its connection details.')),
                _ImportKind.custom => _field(_custom, language('粘贴完整的内核配置', 'Paste a complete core configuration'), lines: 8),
              },
              if (_error case final error?) ...[
                const SizedBox(height: 9),
                SimpleMessage(simpleError(context, error)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy || _picking ? null : () => Navigator.of(context).pop(false),
            child: Text(language('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: _busy || _picking || !_valid ? null : _save,
            child: Text(_busy ? language('导入中…', 'Importing…')
              : _kind == _ImportKind.manual ? language('填写节点', 'Enter server details')
              : language('导入', 'Import')),
          ),
        ],
      ),
    );
  }

  Widget _field(TextEditingController controller, String label, {int lines = 1, bool uri = false, bool numeric = false}) =>
      TextField(
        controller: controller,
        enabled: !_busy,
        minLines: lines,
        maxLines: lines,
        keyboardType: numeric ? TextInputType.number : uri ? TextInputType.url : null,
        autocorrect: false,
        enableSuggestions: false,
        decoration: InputDecoration(labelText: label, alignLabelWithHint: lines > 1, isDense: true),
        onChanged: (_) => setState(() {}),
      );
}

Future<void> showSimpleLocalEditor(
  BuildContext context, {
  required SimpleRequest request,
  required SimpleCanWrite canWrite,
  required Future<bool> Function(String id) onDelete,
  required String id,
  required String? subscriptionId,
  required String? subscriptionName,
  required String name,
  Map<String, Object?> settings = const {},
}) async {
  if (subscriptionId == null) {
    await showNodeEditor(context, request: (method, params) => request(method.wireName, params),
      settings: settings,
      canWrite: canWrite, nodeId: id, nodeName: name, subscription: subscriptionName,
      onDelete: () => onDelete(id));
    return;
  }
  final english = context.simpleEnglish;
  await showDialog<void>(
    context: context,
    animationStyle: PreviewMotion.dialogStyle(context),
    builder: (dialog) => SimpleLanguage(
      english: english,
      child: _SimpleLocalEditor(
        request: request, canWrite: canWrite, onDelete: onDelete,
        id: id, subscriptionId: subscriptionId, subscriptionName: subscriptionName,
        settings: settings,
      ),
    ),
  );
}

class _SimpleLocalEditor extends StatefulWidget {
  const _SimpleLocalEditor({
    required this.request, required this.canWrite, required this.onDelete,
    required this.id, required this.subscriptionId, required this.subscriptionName,
    this.settings = const {},
  });

  final SimpleRequest request;
  final SimpleCanWrite canWrite;
  final Future<bool> Function(String id) onDelete;
  final String id, subscriptionId;
  final String? subscriptionName;
  final Map<String, Object?> settings;

  @override
  State<_SimpleLocalEditor> createState() => _SimpleLocalEditorState();
}

class _SimpleLocalEditorState extends State<_SimpleLocalEditor> {
  late String _selected = widget.id;
  List<Map<String, Object?>>? _rows;
  Object? _error;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final rows = simpleRows(await widget.request('list_subscription_nodes', {'id': widget.subscriptionId}));
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _error = null;
        if (!rows.any((node) => node['id'] == _selected)) {
          _selected = textField(rows.firstOrNull?['id']) ?? '';
        }
      });
    } on Object catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _edit() async {
    if (_editing || !widget.canWrite() || _selected.isEmpty) return;
    final row = _rows?.where((node) => node['id'] == _selected).firstOrNull;
    final id = _selected;
    setState(() => _editing = true);
    try {
      await showNodeEditor(context, request: (method, params) => widget.request(method.wireName, params),
        settings: widget.settings,
        canWrite: widget.canWrite, nodeId: id, nodeName: textField(row?['name']),
        subscription: widget.subscriptionName, onDelete: () => widget.onDelete(id));
      if (mounted) await _load();
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    final title = context.simpleText('编辑本地节点', 'Edit local servers');
    return AlertDialog(
      scrollable: true,
      title: Text(widget.subscriptionName == null ? title : '$title · ${widget.subscriptionName}'),
      content: SizedBox(
        width: 355,
        child: _error != null
            ? SimpleMessage(simpleError(context, _error!))
            : rows == null
              ? Text(context.simpleText('正在读取节点…', 'Loading servers…'))
              : rows.isEmpty
                ? Text(context.simpleText('此订阅没有节点。', 'This profile has no servers.'))
                : DropdownButtonFormField<String>(
                    key: ValueKey((_selected, rows.length)),
                    initialValue: _selected,
                    isExpanded: true,
                    decoration: InputDecoration(labelText: context.simpleText('所属订阅的节点', 'Servers in this profile')),
                    items: [
                      for (final row in rows)
                        DropdownMenuItem(value: row['id'] as String,
                          child: Text(textField(row['name']) ?? '—', overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: _editing ? null : (value) {
                      if (value != null) setState(() => _selected = value);
                    },
                  ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(context.simpleText('关闭', 'Close'))),
        if (_error != null)
          TextButton(onPressed: _load, child: Text(context.simpleText('重试', 'Retry'))),
        FilledButton(onPressed: _selected.isEmpty || _editing || rows == null ? null : _edit,
          child: Text(context.simpleText('编辑', 'Edit'))),
      ],
    );
  }
}
