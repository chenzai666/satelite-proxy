part of 'profiles_page.dart';

enum _ImportKind {
  url('链接订阅', ProfilesMethod.importUrl),
  text('本地配置', ProfilesMethod.importText),
  custom('自写配置', ProfilesMethod.importCustom);

  const _ImportKind(this.label, this.method);
  final String label;
  final ProfilesMethod method;
}

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({
    required this.request,
    this.onPickFile,
    this.profileId,
    this.initial,
  });

  final ProfilesRequest request;
  final ProfileFilePicker? onPickFile;
  final String? profileId;
  final Map<String, Object?>? initial;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _userAgent = TextEditingController();
  final _customInterval = TextEditingController();
  final _content = TextEditingController();
  _ImportKind _kind = _ImportKind.url;
  int _interval = 1440;
  bool _viaProxy = false;
  bool _saving = false;
  bool _reading = false;
  String? _error;

  bool get _busy => _saving || _reading;
  bool get _editing => widget.profileId != null;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial == null) return;
    _kind = switch (initial['source_kind']) {
      'url' => _ImportKind.url,
      'custom' => _ImportKind.custom,
      _ => _ImportKind.text,
    };
    _name.text = initial['name'] as String? ?? '';
    _url.text = initial['url'] as String? ?? '';
    _content.text = initial['content'] as String? ?? '';
    _userAgent.text = initial['user_agent'] as String? ?? '';
    _viaProxy = initial['via_proxy'] == true;
    if (initial['auto_update'] != true) {
      _interval = 0;
    } else {
      final minutes = initial['auto_update_interval_min'] as int? ?? 1440;
      if (minutes == 60 || minutes == 720 || minutes == 1440) {
        _interval = minutes;
      } else {
        _interval = -1;
        _customInterval.text = '$minutes';
      }
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _userAgent.dispose();
    _customInterval.dispose();
    _content.dispose();
    super.dispose();
  }

  String? _optional(TextEditingController controller) {
    final value = controller.text.trim();
    return value.isEmpty ? null : value;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final params = <String, Object?>{'name': _optional(_name)};
    final profileId = widget.profileId;
    if (profileId != null) {
      params.addAll({'id': profileId, 'kind': _kind.name});
    }
    if (_kind == _ImportKind.url) {
      final url = _url.text.trim();
      if (url.isEmpty) {
        setState(() => _error = '请输入订阅链接。');
        return;
      }
      final rawInterval = _customInterval.text.trim();
      final interval = _interval == -1
          ? (RegExp(r'^[0-9]+$').hasMatch(rawInterval)
              ? int.tryParse(rawInterval)
              : null)
          : _interval;
      if (interval == null ||
          (_interval == -1 && interval == 0) ||
          interval > 0xffffffff) {
        setState(() => _error = '请输入有效的自动更新分钟数。');
        return;
      }
      params.addAll({
        'url': url,
        'via_proxy': _viaProxy,
        'auto_update': interval > 0,
        'auto_update_interval_min': interval == 0 ? 1440 : interval,
        'user_agent': _optional(_userAgent),
      });
    } else {
      final content = _content.text.trim();
      if (content.isEmpty) {
        setState(() => _error = '请输入配置正文，或选择本地文件。');
        return;
      }
      params['content'] = content;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final method = _editing ? ProfilesMethod.update : _kind.method;
      final report = _ImportReport(await widget.request(method, params));
      if (mounted) Navigator.of(context).pop(report);
    } on Object {
      if (mounted) {
        final action = _editing ? '保存' : '导入';
        setState(() => _error = _kind == _ImportKind.url
            ? '${action}失败，请检查订阅链接及更新选项。'
            : '${action}失败，请检查配置格式及大小。');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _readContent(
    Future<String?> Function() read,
    String failure,
  ) async {
    if (_busy) return;
    setState(() {
      _reading = true;
      _error = null;
    });
    try {
      final content = await read();
      if (mounted && content != null) _content.text = content;
    } on Object {
      if (mounted) setState(() => _error = failure);
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  Future<void> _pickFile(ProfileFilePicker pick) => _readContent(() async {
        final path = await pick();
        if (!mounted || path == null) return null;
        return (await widget.request(
          ProfilesMethod.readImportFile,
          {'path': path},
        )) as String;
      }, '无法读取文件，请检查权限、编码和文件大小。');

  Future<void> _paste() => _readContent(() async {
        final content = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        if (content == null || content.trim().isEmpty) {
          throw StateError('剪贴板无文本');
        }
        return content;
      }, '剪贴板里没有可导入的文本。');

  @override
  Widget build(BuildContext context) {
    final error = _error;
    final pickFile = widget.onPickFile;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(_editing ? '编辑配置' : '添加配置'),
        scrollable: true,
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SegmentedButton<_ImportKind>(
                segments: [
                  for (final kind in _ImportKind.values)
                    ButtonSegment<_ImportKind>(
                      value: kind,
                      label: Text(kind.label),
                    ),
                ],
                selected: {_kind},
                onSelectionChanged: _busy ? null : (selection) {
                  setState(() {
                    if ((_kind == _ImportKind.custom) !=
                        (selection.single == _ImportKind.custom)) {
                      _content.clear();
                    }
                    _kind = selection.single;
                    _error = null;
                  });
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: '名称（可选）'),
              ),
              if (_kind == _ImportKind.url) ...[
                TextField(
                  controller: _url,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(labelText: '订阅链接'),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('通过代理更新'),
                  value: _viaProxy,
                  onChanged: _busy ? null : (value) => setState(() => _viaProxy = value),
                ),
                InputDecorator(
                  decoration: const InputDecoration(labelText: '自动更新'),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      isExpanded: true,
                      value: _interval,
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('关闭')),
                        DropdownMenuItem(value: 60, child: Text('每小时')),
                        DropdownMenuItem(value: 720, child: Text('每 12 小时')),
                        DropdownMenuItem(value: 1440, child: Text('每 24 小时')),
                        DropdownMenuItem(value: -1, child: Text('自定义')),
                      ],
                      onChanged: _busy ? null : (value) {
                        if (value != null) setState(() => _interval = value);
                      },
                    ),
                  ),
                ),
                if (_interval == -1)
                  TextField(
                    controller: _customInterval,
                    enabled: !_busy,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '更新间隔（分钟）'),
                  ),
                TextField(
                  controller: _userAgent,
                  enabled: !_busy,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(labelText: 'User-Agent（可选）'),
                ),
              ] else ...[
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  children: [
                    if (pickFile != null)
                      OutlinedButton(
                        onPressed: _busy ? null : () => _pickFile(pickFile),
                        child: const Text('选择文件'),
                      ),
                    OutlinedButton(
                      onPressed: _busy ? null : _paste,
                      child: const Text('从剪贴板粘贴'),
                    ),
                  ],
                ),
                TextField(
                  controller: _content,
                  enabled: !_busy,
                  minLines: 4,
                  maxLines: 8,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: const InputDecoration(labelText: '配置正文'),
                ),
              ],
              if (_busy)
                const LinearProgressIndicator(semanticsLabel: '正在处理配置'),
              if (error != null)
                Semantics(
                  liveRegion: true,
                  child: Text(error, style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                  )),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: Text(_editing ? '保存' : '导入'),
          ),
        ],
      ),
    );
  }
}
