import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart' show responseObject;
import 'deep_link.dart';
import 'l10n.dart';
import 'qr_scanner.dart';

part 'profiles_editor.dart';

enum ProfilesMethod {
  list('profiles_list'),
  get('profiles_get'),
  editGet('profiles_edit_get'),
  update('profiles_update'),
  activate('profiles_activate'),
  setMix('profiles_set_mix'),
  remove('profiles_remove'),
  rawConfig('profiles_raw_config'),
  coreSupport('profiles_core_support'),
  readImportFile('profiles_read_import_file'),
  readQrImage('profiles_read_qr_image'),
  captureQrScreen('profiles_capture_qr_screen'),
  importUrl('profiles_import_url'),
  importText('profiles_import_text'),
  importCustom('profiles_import_custom'),
  refresh('profiles_refresh'),
  refreshAll('profiles_refresh_all');

  const ProfilesMethod(this.wireName);
  final String wireName;
}

typedef ProfilesRequest = Future<Object?> Function(
  ProfilesMethod method,
  Map<String, Object?> params,
);
typedef ProfileFilePicker = Future<String?> Function();
typedef ScreenQrCapture = Future<String?> Function();

class ProfilesPage extends StatefulWidget {
  const ProfilesPage({
    super.key,
    required this.request,
    this.available = true,
    this.allowChanges = true,
    this.onPickFile,
    this.onPickQrImage,
    this.onCaptureQrScreen,
    this.importPrefill,
    this.onImportPrefillHandled,
    this.configApplyStatus,
    this.backgroundSubscriptionRevision,
  });

  final ProfilesRequest request;
  final bool available;
  final bool allowChanges;
  final ProfileFilePicker? onPickFile;
  final ProfileFilePicker? onPickQrImage;
  final ScreenQrCapture? onCaptureQrScreen;
  final ImportPrefill? importPrefill;
  final ValueChanged<ImportPrefill>? onImportPrefillHandled;
  final String? configApplyStatus;
  final int? backgroundSubscriptionRevision;

  @override
  State<ProfilesPage> createState() => _ProfilesPageState();
}

class _Profile {
  _Profile(Map<String, Object?> row)
      : id = row['id'] as String,
        name = row['name'] as String,
        active = row['active'] as bool,
        source = row['source_kind'] as String,
        sourceLabel = row['source_display'] as String,
        core = row['custom_kind'] as String?,
        format = row['format'] as String?,
        nodes = row['node_count'] as int,
        skipped = row['skipped_count'] as int,
        updated = row['last_update'] as int,
        autoUpdate = row['auto_update'] as bool,
        interval = row['auto_update_interval_min'] as int,
        traffic = row['traffic'] is Map<String, Object?>
            ? responseObject(row['traffic'])
            : null;

  final String id, name, source, sourceLabel;
  final String? core, format;
  final bool active, autoUpdate;
  final int nodes, skipped, updated, interval;
  final Map<String, Object?>? traffic;

  bool get isCustom => source == 'custom';
  String get title => name.trim().isEmpty ? '未命名配置' : name;

  double? get quotaRatio {
    final total = traffic?['total'];
    if (total is! num || total <= 0) return null;
    final up = (traffic?['upload'] as num?) ?? 0;
    final down = (traffic?['download'] as num?) ?? 0;
    return ((up + down) / total).clamp(0.0, 1.0).toDouble();
  }
}

class _ProfilesSnapshot {
  _ProfilesSnapshot(Object? reply) : this._(responseObject(reply));

  _ProfilesSnapshot._(Map<String, Object?> json)
      : profiles = (json['profiles'] as List<Object?>)
            .map((row) => _Profile(responseObject(row)))
            .toList(growable: false),
        offset = json['offset'] as int,
        previous = json['previous_offset'] as int?,
        next = json['next_offset'] as int?,
        total = json['total'] as int,
        remoteCount = json['remote_count'] as int,
        activeCount = json['active_count'] as int,
        mix = json['mix_mode'] as bool;

  final List<_Profile> profiles;
  final int offset, total, remoteCount, activeCount;
  final int? previous, next;
  final bool mix;
}

class _ImportReport {
  _ImportReport(Object? reply) : this._(responseObject(reply));

  _ImportReport._(Map<String, Object?> json)
      : name = json['name'] as String,
        skipped = (json['skipped'] as List<Object?>)
            .map(responseObject)
            .toList(growable: false);

  final String name;
  final List<Map<String, Object?>> skipped;
}

class _ProfilesPageState extends State<ProfilesPage> {
  final _scroll = ScrollController();
  _ProfilesSnapshot? _snapshot;
  bool _busy = false;
  bool _reloadPending = false;
  String? _error;
  ImportPrefill? _handledPrefill;

  int get _offset => _snapshot?.offset ?? 0;
  bool get _canRead => widget.available && !_busy;
  bool get _isApplying => widget.configApplyStatus == 'restarting';
  bool get _canWrite =>
      _canRead && widget.allowChanges && !_isApplying && _snapshot != null;

  @override
  void initState() {
    super.initState();
    if (widget.available) unawaited(_load(0));
    _schedulePrefill();
  }

  @override
  void didUpdateWidget(covariant ProfilesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final connected = widget.available && !oldWidget.available;
    final applied = oldWidget.configApplyStatus != widget.configApplyStatus &&
        (widget.configApplyStatus == 'ready' ||
            widget.configApplyStatus == 'error');
    final backgroundRefreshed =
        oldWidget.backgroundSubscriptionRevision != widget.backgroundSubscriptionRevision;
    if (widget.available && (connected || applied || backgroundRefreshed)) {
      if (_busy) {
        _reloadPending = true;
      } else {
        unawaited(_load(_offset, preserveError: !connected));
      }
    }
    if (!identical(oldWidget.importPrefill, widget.importPrefill)) {
      _schedulePrefill();
    }
  }

  void _schedulePrefill() {
    final prefill = widget.importPrefill;
    if (prefill == null || identical(_handledPrefill, prefill)) return;
    _handledPrefill = prefill;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(widget.importPrefill, prefill)) return;
      unawaited(_openPrefilled(
        kind: _ImportKind.url,
        url: prefill.url,
        name: prefill.name,
        onDone: () => widget.onImportPrefillHandled?.call(prefill),
      ));
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _run(
    String failure,
    Future<void> Function() action, {
    bool preserveError = false,
  }) async {
    if (!_canRead) return;
    setState(() {
      _busy = true;
      if (!preserveError) _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted) {
        setState(() => _error = (preserveError ? _error : null) ?? failure);
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_reloadPending) {
          _reloadPending = false;
          unawaited(_load(_offset, preserveError: true));
        }
      }
    }
  }

  Future<void> _read(int offset) async {
    final snapshot = _ProfilesSnapshot(await widget.request(
      ProfilesMethod.list,
      {'offset': offset},
    ));
    _setSnapshot(snapshot);
  }

  void _setSnapshot(_ProfilesSnapshot snapshot) {
    if (!mounted) return;
    if (snapshot.offset != _offset && _scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _snapshot = snapshot);
  }

  Future<void> _load(int offset, {bool preserveError = false}) => _run(
        '无法读取已安装配置，请重试。',
        () => _read(offset),
        preserveError: preserveError,
      );

  Future<void> _showDetails(_Profile profile) =>
      _run('无法读取配置详情，请刷新列表后重试。', () async {
        final details = responseObject(await widget.request(
          ProfilesMethod.get,
          {'id': profile.id},
        ));
        final selected = _Profile(details);
        if (!mounted || !widget.available) return;
        await showDialog<void>(
          context: context,
          builder: (context) => _ProfileDetails(profile: selected, data: details),
        );
      });

  Future<void> _showCoreSupport(_Profile profile) =>
      _run('无法读取逐内核兼容报告，请稍后重试。', () async {
        final reply = await widget.request(
          ProfilesMethod.coreSupport,
          {'id': profile.id},
        );
        if (!mounted || !widget.available) return;
        final data = reply == null ? null : responseObject(reply);
        await showDialog<void>(
          context: context,
          builder: (context) => _CoreSupportDialog(title: profile.title, data: data),
        );
      });

  Future<void> _activate(_Profile profile) => _writeSnapshot(
        ProfilesMethod.activate,
        {'id': profile.id, 'offset': _offset},
        '未能完成配置切换，请检查代理状态。',
      );

  Future<void> _setMix(bool mix) => _writeSnapshot(
        ProfilesMethod.setMix,
        {'mix': mix, 'offset': _offset},
        '未能更改混合启用设置。',
      );

  Future<void> _writeSnapshot(
    ProfilesMethod method,
    Map<String, Object?> params,
    String failure,
  ) async {
    if (!_canWrite) return;
    await _run(failure, () async {
      try {
        _setSnapshot(_ProfilesSnapshot(await widget.request(method, params)));
      } on Object {
        if (mounted && widget.available) {
          try {
            await _read(_offset);
          } on Object {
            // Keep the original action failure visible.
          }
        }
        rethrow;
      }
    });
  }

  Future<void> _reloadAfterWrite(int offset) async {
    if (!mounted || !widget.available) return;
    try {
      await _read(offset);
    } on Object {
      if (mounted) setState(() => _error = '配置已保存，列表刷新失败，请重试。');
    }
  }

  Future<void> _showSkipped(List<_ImportReport> reports) async {
    final skipped = reports.where((report) => report.skipped.isNotEmpty);
    if (!mounted || skipped.isEmpty) return;
    await showDialog<void>(
      context: context,
      builder: (context) => _SkippedReport(reports: skipped),
    );
  }

  Future<void> _openPrefilled({
    required _ImportKind kind,
    String? url,
    String? content,
    String? name,
    VoidCallback? onDone,
  }) async {
    try {
      if (!widget.available || !widget.allowChanges || _isApplying) return;
      final report = await showDialog<_ImportReport>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _ImportDialog(
          initial: {
            'source_kind': kind == _ImportKind.url
                ? 'url'
                : kind == _ImportKind.custom
                    ? 'custom'
                    : 'text',
            if (name != null) 'name': name,
            if (url != null) 'url': url,
            if (content != null) 'content': content,
            'auto_update': true,
            'auto_update_interval_min': 1440,
          },
          request: (method, params) {
            if (!mounted || !widget.available || !widget.allowChanges || _isApplying) {
              throw StateError('配置操作暂不可用');
            }
            return widget.request(method, params);
          },
          onPickFile: widget.onPickFile,
        ),
      );
      if (report != null) {
        await _reloadAfterWrite(0);
        await _showSkipped([report]);
      }
    } finally {
      onDone?.call();
    }
  }

  Future<void> _scanQrFromImage() async {
    final pick = widget.onPickQrImage;
    if (!_canWrite || pick == null) return;
    await _run('读取二维码图片失败，请确认图片清晰且不超过 16 MB。', () async {
      final path = await pick();
      if (!mounted || path == null) return;
      final dataUrl = (await widget.request(
        ProfilesMethod.readQrImage,
        {'path': path},
      )) as String;
      await _finishQrDecode(dataUrl);
    });
  }

  Future<void> _scanQrFromScreen() async {
    final capture = widget.onCaptureQrScreen;
    if (!_canWrite || capture == null) return;
    await _run('屏幕二维码扫描失败，请确认二维码清晰可见或改用图片扫描。', () async {
      final dataUrl = await capture();
      if (!mounted || dataUrl == null || dataUrl.isEmpty) return;
      await _finishQrDecode(dataUrl);
    });
  }

  Future<void> _finishQrDecode(String dataUrl) async {
    final raw = await decodeQrFromDataUrl(dataUrl);
    if (!mounted) return;
    if (raw == null || raw.trim().isEmpty) {
      setState(() => _error = context.tr('未在图像中识别到二维码。', 'No QR code found in the image.'));
      return;
    }
    final target = classifyQrPayload(raw);
    if (target == null) {
      setState(() => _error = context.tr(
            '二维码内容不是支持的订阅链接或节点分享链接。',
            'QR code does not contain a supported subscription URL or node link.',
          ));
      return;
    }
    if (target.kind == QrImportKind.subscriptionUrl) {
      await _openPrefilled(
        kind: _ImportKind.url,
        url: target.value,
        name: target.name,
      );
    } else {
      await _openPrefilled(
        kind: _ImportKind.text,
        content: target.value,
        name: target.name,
      );
    }
  }

  Future<void> _openEditor([_Profile? profile]) async {
    if (!_canWrite) return;
    await _run('无法打开配置表单。', () async {
      final initial = profile == null
          ? null
          : responseObject(await widget.request(
              ProfilesMethod.editGet,
              {'id': profile.id},
            ));
      if (!mounted || !widget.available) return;
      final report = await showDialog<_ImportReport>(
        context: context,
        barrierDismissible: false,
        builder: (context) => _ImportDialog(
          profileId: profile?.id,
          initial: initial,
          request: (method, params) {
            if (!mounted || !widget.available || !widget.allowChanges || _isApplying) {
              throw StateError('配置操作暂不可用');
            }
            return widget.request(method, params);
          },
          onPickFile: widget.onPickFile,
        ),
      );
      if (report != null) {
        await _reloadAfterWrite(profile == null ? 0 : _offset);
        await _showSkipped([report]);
      }
    });
  }

  Future<void> _refresh(_Profile profile) async {
    if (!_canWrite) return;
    await _run('刷新订阅失败，请检查链接和更新选项。', () async {
      final report = _ImportReport(await widget.request(
        ProfilesMethod.refresh,
        {'id': profile.id},
      ));
      await _reloadAfterWrite(_offset);
      await _showSkipped([report]);
    });
  }

  Future<void> _refreshAll() async {
    if (!_canWrite) return;
    await _run('刷新远程订阅失败。', () async {
      final result =
          (await widget.request(ProfilesMethod.refreshAll, {})) as List<Object?>;
      final reports = <_ImportReport>[];
      final failures = <String>[];
      for (final row in result.map(responseObject)) {
        final report = row['report'];
        if (report == null) {
          final name = row['name'] as String;
          failures.add(name.isEmpty ? '未命名配置' : name);
        } else {
          reports.add(_ImportReport(report));
        }
      }
      await _reloadAfterWrite(_offset);
      if (mounted && failures.isNotEmpty) {
        final message = '${failures.length} 项订阅刷新失败'
            '（${failures.take(5).join('、')}）';
        setState(() => _error = [message, if (_error != null) _error!].join('。'));
      }
      await _showSkipped(reports);
    });
  }

  Future<void> _raw(_Profile profile) =>
      _run('无法读取原始配置。', () async {
        final body = (await widget.request(ProfilesMethod.rawConfig, {
          'id': profile.id,
        })) as String?;
        if (!mounted || !widget.available) return;
        await showDialog<void>(
          context: context,
          builder: (context) => _RawConfig(title: profile.title, body: body),
        );
      });

  Future<void> _remove(_Profile profile) async {
    if (!_canWrite) return;
    await _run('删除配置失败，请刷新列表后重试。', () async {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.tr('删除配置', 'Delete profile')),
          content: Text(context.tr('删除「${profile.title}」及其关联节点？',
              'Delete "${profile.title}" and its nodes?')),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(context.tr('取消', 'Cancel')),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: context.colors.error,
                foregroundColor: context.colors.onError,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.tr('删除', 'Delete')),
            ),
          ],
        ),
      );
      if (confirmed == true &&
          mounted &&
          widget.available &&
          widget.allowChanges &&
          !_isApplying) {
        await widget.request(ProfilesMethod.remove, {'id': profile.id});
        await _reloadAfterWrite(_offset);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    final colors = Theme.of(context).colorScheme;
    return ListView(
      controller: _scroll,
      padding: const EdgeInsets.only(bottom: 20),
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (snapshot != null) ...[
                    Tag(
                      context.tr('启用 ${snapshot.activeCount} / ${snapshot.total}',
                          'Active ${snapshot.activeCount} / ${snapshot.total}'),
                      color: colors.primary,
                    ),
                    FilterChip(
                      label: Text(context.tr('混合启用', 'Mix mode')),
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      selected: snapshot.mix,
                      onSelected: _canWrite ? _setMix : null,
                    ),
                  ],
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (widget.onPickQrImage != null)
                    _ToolbarIconAction(
                      tooltip: context.tr('图片扫码', 'Scan image QR'),
                      icon: Icons.qr_code_scanner_rounded,
                      onPressed: _canWrite ? _scanQrFromImage : null,
                    ),
                  if (widget.onCaptureQrScreen != null)
                    _ToolbarIconAction(
                      tooltip: context.tr('屏幕扫码', 'Scan screen QR'),
                      icon: Icons.screenshot_monitor_rounded,
                      onPressed: _canWrite ? _scanQrFromScreen : null,
                    ),
                  if ((snapshot?.remoteCount ?? 0) > 0)
                    _ToolbarIconAction(
                      tooltip: context.tr('刷新全部订阅', 'Refresh all'),
                      icon: Icons.sync_rounded,
                      onPressed: _canWrite ? _refreshAll : null,
                    ),
                  _ToolbarIconAction(
                    tooltip: context.tr('刷新列表', 'Reload'),
                    icon: Icons.refresh_rounded,
                    onPressed: _canRead ? () => _load(_offset) : null,
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 34),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    ),
                    onPressed: _canWrite ? _openEditor : null,
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: Text(context.tr('添加配置', 'Add profile')),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_busy && (ModalRoute.of(context)?.isCurrent ?? true))
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: LinearProgressIndicator(semanticsLabel: '正在处理配置'),
          ),
        if (_isApplying)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Panel(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.sync_rounded, size: 17, color: colors.primary),
                  const SizedBox(width: 10),
                  const Text('正在应用配置到内核…'),
                ],
              ),
            ),
          ),
        if (widget.configApplyStatus == 'error')
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(
                '配置已保存，应用到内核失败。',
                style: TextStyle(color: colors.error),
              ),
            ),
          ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(error, style: TextStyle(color: colors.error)),
            ),
          ),
        if (!widget.available)
          Panel(child: Text(context.tr('等待后端连接。', 'Waiting for backend.')))
        else if (snapshot != null) ...[
          if (snapshot.profiles.isEmpty)
            Panel(
              padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
              child: Column(
                children: [
                  Icon(Icons.folder_open_rounded, size: 32, color: colors.onSurfaceVariant),
                  const SizedBox(height: 8),
                  Text(context.tr('还没有已安装的配置。', 'No profiles installed yet.')),
                ],
              ),
            )
          else
            LayoutBuilder(builder: (context, constraints) {
              const gap = 12.0;
              final cols = constraints.maxWidth >= 880
                  ? 3
                  : constraints.maxWidth >= 520
                      ? 2
                      : 1;
              Widget cardFor(_Profile profile) => KeyedSubtree(
                key: ValueKey(profile.id),
                child: _ProfileCard(
                  profile: profile,
                  onDetails: _canRead ? () => _showDetails(profile) : null,
                  onCoreSupport: _canRead && profile.source != 'node'
                      ? () => _showCoreSupport(profile)
                      : null,
                  onSelect: _canWrite ? () => _activate(profile) : null,
                  canDeselect:
                      !profile.isCustom && snapshot.mix && snapshot.activeCount > 1,
                  onRefresh: _canWrite && profile.source == 'url'
                      ? () => _refresh(profile)
                      : null,
                  onRaw: _canRead && profile.source != 'node'
                      ? () => _raw(profile)
                      : null,
                  onEdit: _canWrite && profile.source != 'node'
                      ? () => _openEditor(profile)
                      : null,
                  onRemove: _canWrite ? () => _remove(profile) : null,
                ),
              );
              if (cols == 1) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < snapshot.profiles.length; i++) ...[
                      if (i > 0) const SizedBox(height: gap),
                      cardFor(snapshot.profiles[i]),
                    ],
                  ],
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var r = 0; r < snapshot.profiles.length; r += cols) ...[
                    if (r > 0) const SizedBox(height: gap),
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var c = 0; c < cols; c++) ...[
                            if (c > 0) const SizedBox(width: gap),
                            if (r + c < snapshot.profiles.length)
                              Expanded(child: cardFor(snapshot.profiles[r + c]))
                            else
                              const Expanded(child: SizedBox.shrink()),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],
              );
            }),
          if (snapshot.previous != null || snapshot.next != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: _canRead && snapshot.previous != null
                      ? () => _load(snapshot.previous!)
                      : null,
                  child: Text(context.tr('上一页', 'Previous')),
                ),
                Text(
                  '${snapshot.offset + 1}–${snapshot.offset + snapshot.profiles.length} / ${snapshot.total}',
                  style: const TextStyle(fontFeatures: numeric),
                ),
                OutlinedButton(
                  onPressed: _canRead && snapshot.next != null
                      ? () => _load(snapshot.next!)
                      : null,
                  child: Text(context.tr('下一页', 'Next')),
                ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}

class _ToolbarIconAction extends StatelessWidget {
  const _ToolbarIconAction({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: colors.surfaceContainer,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: IconButton(
          onPressed: onPressed,
          icon: Icon(icon, size: 18),
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          padding: EdgeInsets.zero,
        ),
      ),
    );
  }
}

String? _formatDisplayLabel(String? format) => switch (format) {
  'clash_yaml' => 'Clash YAML',
  'singbox_json' => 'sing-box JSON',
  'uri_list' => 'URI',
  'base64_uri_list' => 'Base64 URI',
  final other? when other.isNotEmpty => other,
  _ => null,
};

class _ProfileCard extends StatelessWidget {
  const _ProfileCard({
    required this.profile,
    required this.onDetails,
    required this.onCoreSupport,
    required this.onSelect,
    required this.canDeselect,
    required this.onRefresh,
    required this.onRaw,
    required this.onEdit,
    required this.onRemove,
  });

  final _Profile profile;
  final VoidCallback? onDetails, onCoreSupport, onSelect, onRefresh, onRaw, onEdit, onRemove;
  final bool canDeselect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final ratio = profile.quotaRatio;
    final canSwitch = !profile.active || canDeselect;
    final formatLabel = _formatDisplayLabel(profile.format);
    final metaParts = [
      if (!profile.isCustom) context.tr('${profile.nodes} 个节点', '${profile.nodes} nodes'),
      if (formatLabel != null) formatLabel,
      if (profile.core case final core?) core,
      profile.sourceLabel,
    ];

    return Panel(
      radius: 18,
      selected: profile.active,
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      onTap: canSwitch ? onSelect : null,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: profile.active
                          ? colors.primary.withValues(alpha: 0.16)
                          : colors.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Icon(
                      profile.isCustom
                          ? Icons.code_rounded
                          : profile.source == 'url'
                              ? Icons.cloud_outlined
                              : Icons.description_outlined,
                      size: 16,
                      color: profile.active ? colors.primary : colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      profile.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (profile.source == 'url')
                    IconButton(
                      tooltip: context.tr('刷新订阅', 'Refresh'),
                      onPressed: onRefresh,
                      icon: const Icon(Icons.sync_rounded, size: 16),
                      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
                      padding: EdgeInsets.zero,
                    ),
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: PopupMenuButton<String>(
                      tooltip: context.tr('更多操作', 'More actions'),
                      icon: const Icon(Icons.more_vert_rounded, size: 17),
                      iconSize: 17,
                      padding: EdgeInsets.zero,
                      onSelected: (action) {
                      switch (action) {
                        case 'select':
                          onSelect?.call();
                        case 'refresh':
                          onRefresh?.call();
                        case 'edit':
                          onEdit?.call();
                        case 'support':
                          onCoreSupport?.call();
                        case 'raw':
                          onRaw?.call();
                        case 'details':
                          onDetails?.call();
                        case 'remove':
                          onRemove?.call();
                      }
                    },
                      itemBuilder: (context) => [
                        PopupMenuItem(
                          value: 'select',
                          enabled: onSelect != null && canSwitch,
                          child: Text(profile.active && canDeselect
                              ? context.tr('停用', 'Disable')
                              : context.tr('选用', 'Use')),
                        ),
                        if (profile.source == 'url')
                          PopupMenuItem(
                            value: 'refresh',
                            enabled: onRefresh != null,
                            child: Text(context.tr('刷新订阅', 'Refresh')),
                          ),
                        if (profile.source != 'node') ...[
                          PopupMenuItem(
                            value: 'edit',
                            enabled: onEdit != null,
                            child: Text(context.tr('编辑', 'Edit')),
                          ),
                          PopupMenuItem(
                            value: 'support',
                            enabled: onCoreSupport != null,
                            child: Text(context.tr('兼容报告', 'Compatibility')),
                          ),
                          PopupMenuItem(
                            value: 'raw',
                            enabled: onRaw != null,
                            child: Text(context.tr('原始配置', 'Raw config')),
                          ),
                        ],
                        PopupMenuItem(
                          value: 'details',
                          enabled: onDetails != null,
                          child: Text(context.tr('详情', 'Details')),
                        ),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          value: 'remove',
                          enabled: onRemove != null,
                          child: Text(
                            context.tr('删除', 'Delete'),
                            style: TextStyle(color: colors.error),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                metaParts.join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
              ),
              if (ratio != null) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: ratio,
                  minHeight: 4,
                  borderRadius: BorderRadius.circular(999),
                  color: ratio >= 0.9
                      ? colors.error
                      : ratio >= 0.7
                          ? context.warning
                          : colors.primary,
                ),
              ],
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    profile.autoUpdate && profile.source == 'url'
                        ? context.tr('自动更新', 'Auto update')
                        : profile.isCustom
                            ? context.tr('自写配置', 'Custom profile')
                            : profile.sourceLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant),
                  ),
                ),
                const SizedBox(width: 8),
                if (profile.active && !canDeselect)
                  Tag(
                    context.tr('已启用', 'Active'),
                    background: context.qualityGoodBg,
                    color: context.qualityGoodFg,
                    icon: Icons.check_rounded,
                  )
                else
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 26),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                    onPressed: onSelect,
                    child: Text(profile.active && canDeselect
                        ? context.tr('停用', 'Disable')
                        : context.tr('选用', 'Use')),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CoreSupportDialog extends StatelessWidget {
  const _CoreSupportDialog({required this.title, required this.data});

  final String title;
  final Map<String, Object?>? data;

  @override
  Widget build(BuildContext context) {
    final report = data;
    if (report == null) {
      return AlertDialog(
        title: Text('$title · ${context.tr('逐内核兼容报告', 'Core compatibility')}'),
        content: Text(context.tr('此配置没有保存原始正文，无法生成兼容报告。',
            'No raw profile body is stored for this item.')),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(context.tr('关闭', 'Close')),
          ),
        ],
      );
    }
    final format = report['format'] as String? ?? '—';
    final total = report['total_entries'] as int? ?? 0;
    final recognized = report['recognized'] as int? ?? 0;
    final cores = responseObject(report['cores']);
    final unsupported = responseObject(report['unsupported']);
    final skipped = (report['skipped'] as List<Object?>? ?? const [])
        .map(responseObject)
        .toList(growable: false);

    List<Map<String, Object?>> listFor(String key) =>
        (unsupported[key] as List<Object?>? ?? const [])
            .map(responseObject)
            .toList(growable: false);

    final coreSpecs = [
      ('sing-box', 'singbox', cores['singbox'] as int? ?? 0, listFor('singbox')),
      ('Mihomo', 'mihomo', cores['mihomo'] as int? ?? 0, listFor('mihomo')),
      ('Xray', 'xray', cores['xray'] as int? ?? 0, listFor('xray')),
    ];

    return AlertDialog(
      title: Text('$title · ${context.tr('逐内核兼容报告', 'Core compatibility')}'),
      scrollable: true,
      content: SizedBox(
        width: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                Tag('${context.tr('格式', 'Format')}: $format'),
                Tag('${context.tr('解析节点', 'Recognized')}: $recognized / $total'),
                if (skipped.isNotEmpty)
                  Tag(
                    '${context.tr('解析跳过', 'Skipped')}: ${skipped.length}',
                    color: context.warning,
                  ),
              ],
            ),
            const SizedBox(height: 14),
            for (final (label, _, supported, dropped) in coreSpecs) ...[
              Panel(
                padding: const EdgeInsets.all(12),
                radius: 12,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(label, style: const TextStyle(fontWeight: FontWeight.w700)),
                        const Spacer(),
                        Tag(
                          '$supported / $recognized',
                          color: dropped.isEmpty ? context.success : context.warning,
                        ),
                      ],
                    ),
                    if (dropped.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      for (final item in dropped.take(12))
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            '• ${item['name'] ?? '—'} [${item['type_label'] ?? ''}]：${item['reason'] ?? ''}',
                            style: TextStyle(
                              fontSize: 12,
                              color: context.colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      if (dropped.length > 12)
                        Text(
                          context.tr('… 其余 ${dropped.length - 12} 项未展开',
                              '… ${dropped.length - 12} more items'),
                          style: TextStyle(fontSize: 11.5, color: context.colors.onSurfaceVariant),
                        ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (skipped.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                context.tr('解析阶段跳过的条目', 'Entries skipped during parsing'),
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              ),
              const SizedBox(height: 6),
              for (final item in skipped.take(12))
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text(
                    '• ${item['name'] ?? '未命名'} — ${item['reason'] ?? ''}',
                    style: TextStyle(fontSize: 12, color: context.colors.onSurfaceVariant),
                  ),
                ),
            ],
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(context.tr('关闭', 'Close')),
        ),
      ],
    );
  }
}

class _SkippedReport extends StatelessWidget {
  const _SkippedReport({required this.reports});

  final Iterable<_ImportReport> reports;

  @override
  Widget build(BuildContext context) {
    final body = reports.map((report) => [
      report.name.trim().isEmpty ? '未命名配置' : report.name,
      for (final entry in report.skipped)
        '${entry['name'] ?? '未命名节点'} — ${entry['reason']}',
    ].join('\n')).join('\n\n');
    return _RawConfig(title: '已跳过的节点', body: body);
  }
}

class _RawConfig extends StatelessWidget {
  const _RawConfig({required this.title, required this.body});

  final String title;
  final String? body;

  @override
  Widget build(BuildContext context) {
    final body = this.body;
    return AlertDialog(
      title: Text(title),
      scrollable: true,
      content: SizedBox(
        width: 560,
        child: SelectableText(body ?? '没有保存的原始配置。'),
      ),
      actions: [
        if (body != null)
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: body));
              if (context.mounted) {
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  const SnackBar(content: Text('已复制')),
                );
              }
            },
            child: const Text('复制'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _ProfileDetails extends StatelessWidget {
  const _ProfileDetails({required this.profile, required this.data});

  final _Profile profile;
  final Map<String, Object?> data;

  @override
  Widget build(BuildContext context) {
    final rawTraffic = data['traffic'];
    final traffic = rawTraffic == null ? null : responseObject(rawTraffic);
    final expire = traffic?['expire'] as int?;
    final expireText = traffic?['expire_text'] as String?;
    final used = data['used_bytes'] as num?;
    final remaining = data['remaining_bytes'] as num?;
    final total = traffic?['total'] as num?;
    final rows = <(String, String)>[
      ('来源', profile.sourceLabel),
      ('状态', profile.active ? '已启用' : '未启用'),
      if (profile.core case final core?) ('内核', core),
      if (profile.format case final format?) ('格式', format),
      if (!profile.isCustom) ('节点', '${profile.nodes}'),
      if (profile.skipped > 0) ('跳过条目', '${profile.skipped}'),
      ('最近更新', _date(context, profile.updated)),
      if (profile.source == 'url')
        ('通过代理更新', data['via_proxy'] == true ? '开启' : '关闭'),
      if (profile.source == 'url' || profile.source == 'file')
        ('自动更新设置', profile.autoUpdate ? '每 ${profile.interval} 分钟' : '关闭'),
      if (total != null && total > 0) ('总配额', _bytes(total)),
      if (used != null) ('已用流量', _bytes(used)),
      if (remaining != null) ('剩余流量', _bytes(remaining)),
      if (expire != null && expire > 0)
        ('到期时间', _date(context, expire))
      else if (expireText != null && expireText.isNotEmpty)
        ('到期时间', expireText),
    ];
    return AlertDialog(
      title: Text(profile.title),
      scrollable: true,
      content: SizedBox(
        width: 380,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: Theme.of(context).textTheme.labelMedium),
                    Text(value),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  String _date(BuildContext context, int seconds) {
    if (seconds <= 0 || seconds > 253402300799) return '未记录';
    final time = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    final locale = MaterialLocalizations.of(context);
    return '${locale.formatMediumDate(time)} '
        '${locale.formatTimeOfDay(TimeOfDay.fromDateTime(time))}';
  }

  String _bytes(num bytes) {
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
    var amount = bytes.toDouble();
    var unit = 0;
    while (amount >= 1024 && unit < units.length - 1) {
      amount /= 1024;
      unit++;
    }
    return '${amount.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
  }
}
