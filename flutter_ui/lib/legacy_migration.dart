import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

typedef LegacyMigrationRequest = Future<Object?> Function(
  String method, {
  Map<String, Object?>? params,
  Duration? timeout,
  bool disconnectOnTimeout,
});

const _maxPreferencesBytes = 16 * 1024;
const _exportScript = r'''
(() => {
  const keys = [
    'satelite.uiMode', 'satelite.simpleWindowSize', 'satelite.proWindowSize',
    'simple.nodes.sortMode', 'nodes.sortMode', 'nodes.viewMode',
    'nodes.favoritesOnly', 'satelite.uiMotion',
    'satelite.serviceStatus.visibleIds', 'satelite.theme', 'satelite.accent',
    'satelite.glow', 'satelite.heroStyle',
  ];
  const preferences = {};
  for (const key of keys) {
    const value = localStorage.getItem(key);
    if (value !== null) preferences[key] = value;
  }
  const url = URL.createObjectURL(new Blob(
    [JSON.stringify(preferences)], {type: 'application/json'},
  ));
  const file = document.createElement('a');
  file.href = url;
  file.download = 'satelite-ui-preferences.json';
  file.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
})()
''';

/// Returns true only when `preview-data` (or `SATELITE_PREVIEW_DATA_DIR`) is missing or empty,
/// avoiding spawning the migration helper subprocess on normal warm starts.
bool shouldCheckLegacyMigration({
  String? envDataDir,
  required String executablePath,
}) {
  try {
    final trimmed = envDataDir?.trim();
    final Directory dir;
    if (trimmed != null && trimmed.isNotEmpty) {
      dir = Directory(trimmed);
    } else {
      final path = File(executablePath).parent.uri.resolve('preview-data').toFilePath();
      dir = Directory(path);
    }
    if (!dir.existsSync()) return true;
    return dir.listSync(followLinks: false).isEmpty;
  } on FileSystemException {
    return true;
  }
}

/// Run before the normal preview backend opens its application store.
class LegacyMigrationDialog extends StatefulWidget {
  const LegacyMigrationDialog({
    super.key,
    required this.request,
    required this.installedAvailable,
    this.chooseDirectory = getDirectoryPath,
    this.choosePreferences = _selectPreferences,
  });

  final LegacyMigrationRequest request;
  final bool installedAvailable;
  final Future<String?> Function() chooseDirectory;
  final Future<Map<String, Object?>?> Function() choosePreferences;

  static Future<bool> show(
    BuildContext context, {
    required LegacyMigrationRequest request,
    Future<void> Function()? onBeforeShow,
  }) async {
    final status = await request('migration_status');
    if (!context.mounted || status is! Map || status['available'] != true) {
      return false;
    }
    await onBeforeShow?.call();
    if (!context.mounted) return false;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => LegacyMigrationDialog(
            request: request,
            installedAvailable: status['installedAvailable'] == true,
          ),
        ) ??
        false;
  }

  @override
  State<LegacyMigrationDialog> createState() => _LegacyMigrationDialogState();
}

enum _Source { installed, portable }

class _LegacyMigrationDialogState extends State<LegacyMigrationDialog> {
  _Source? _source;
  String? _portablePath;
  Map<String, Object?>? _preferences;
  bool _busy = false;
  bool _imported = false;
  String? _error;
  List<String> _warnings = const [];

  bool get _canImport =>
      !_busy &&
      (_source == _Source.installed ||
          (_source == _Source.portable && _portablePath != null));

  Future<void> _choosePortable() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final path = await widget.chooseDirectory();
      if (mounted && path != null && path.isNotEmpty) {
        setState(() {
          if (_portablePath != path) _preferences = null;
          _portablePath = path;
        });
      }
    } on Object {
      if (mounted) setState(() => _error = '无法打开文件夹选择窗口。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _choosePreferences() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.choosePreferences();
      if (mounted && result != null) setState(() => _preferences = result);
    } on Object {
      if (mounted) setState(() => _error = '请选用 16 KiB 以内的界面偏好 JSON 对象。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final source = _source;
    if (!_canImport || source == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.request(
        'migration_import',
        params: {
          'source': source.name,
          if (source == _Source.portable) 'portablePath': _portablePath,
          if (_preferences != null) 'uiPreferences': _preferences,
        },
        timeout: null,
      );
      if (!mounted) return;
      if (result is Map && result['imported'] == true) {
        final warnings = result['warnings'];
        setState(() {
          _imported = true;
          _warnings = warnings is List ? warnings.whereType<String>().toList() : [];
          if (result['requiresRestart'] == true) {
            _warnings.add('请重启预览以读取迁移后的资料。');
          }
        });
      } else {
        final message = result is Map ? result['message'] : null;
        setState(() => _error = message is String ? message : '迁移失败，请重试。');
      }
    } on Object {
      if (mounted) {
        setState(() => _error = '迁移连接已中断。请关闭此窗口后重新打开预览并检查资料。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _selectSource(_Source source) => setState(() {
    if (_source != source) _preferences = null;
    _source = source;
    _error = null;
  });

  Future<void> _showExportHelp() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('WebView2 界面偏好导出'),
      content: const SizedBox(
        width: 380,
        child: Text(
          '如果正式版提供开发者控制台，可在正式版打开控制台，粘贴并执行导出命令。'
          '命令仅读取界面选项，并下载 satelite-ui-preferences.json。'
          '导出后完全退出正式版，再选用该文件。发行版没有控制台时，可直接迁移原生界面设置。',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: () async {
            await Clipboard.setData(const ClipboardData(text: _exportScript));
            if (context.mounted) Navigator.of(context).pop();
          },
          child: const Text('复制导出命令'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_busy && !_imported,
      child: AlertDialog(
        title: Text(_imported ? '正式版资料已迁移' : '迁移 Satelite 正式版资料'),
        scrollable: true,
        content: SizedBox(
          width: 440,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_imported)
                for (final warning in _warnings)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(warning),
                  )
              else ...[
                const Text('请先完全退出正式版，再选择要复制到空预览目录的资料来源。'),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ChoiceChip(
                      label: const Text('已安装正式版'),
                      selected: _source == _Source.installed,
                      onSelected: !_busy && widget.installedAvailable
                          ? (_) => _selectSource(_Source.installed)
                          : null,
                    ),
                    ChoiceChip(
                      label: const Text('正式版便携目录'),
                      selected: _source == _Source.portable,
                      onSelected: _busy ? null : (_) => _selectSource(_Source.portable),
                    ),
                  ],
                ),
                if (_source == _Source.portable) ...[
                  TextButton(
                    onPressed: _busy ? null : _choosePortable,
                    child: const Text('选择包含 portable.flag 的文件夹'),
                  ),
                  if (_portablePath != null)
                    Text(_portablePath!, maxLines: 2, overflow: TextOverflow.ellipsis),
                ],
                if (_source != null) ...[
                  TextButton(
                    onPressed: _busy ? null : _choosePreferences,
                    child: Text(_preferences == null
                        ? '选用 WebView2 界面偏好 JSON（可选）'
                        : '已选择界面偏好 JSON，重新选择'),
                  ),
                  TextButton(
                    onPressed: _busy ? null : _showExportHelp,
                    child: const Text('查看 JSON 导出方法'),
                  ),
                  if (_preferences != null)
                    TextButton(
                      onPressed: _busy ? null : () => setState(() => _preferences = null),
                      child: const Text('移除本次界面偏好 JSON'),
                    ),
                ],
              ],
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ),
        ),
        actions: [
          if (_imported)
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('进入预览'),
            )
          else ...[
            TextButton(
              onPressed: _busy ? null : () => Navigator.of(context).pop(false),
              child: const Text('跳过迁移'),
            ),
            FilledButton(
              onPressed: _canImport ? _import : null,
              child: const Text('复制并迁移'),
            ),
          ],
        ],
      ),
    );
  }
}

Future<Map<String, Object?>?> _selectPreferences() async {
  final file = await openFile(
    acceptedTypeGroups: const [XTypeGroup(label: 'JSON', extensions: ['json'])],
  );
  if (file == null) return null;
  final bytes = <int>[];
  await for (final chunk in File(file.path).openRead(0, _maxPreferencesBytes + 1)) {
    bytes.addAll(chunk);
  }
  if (bytes.length > _maxPreferencesBytes) throw const FormatException();
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map<String, Object?>) throw const FormatException();
  return decoded;
}
