import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart' show responseObject;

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
  readImportFile('profiles_read_import_file'),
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

class ProfilesPage extends StatefulWidget {
  const ProfilesPage({
    super.key,
    required this.request,
    this.available = true,
    this.allowChanges = true,
    this.onPickFile,
    this.configApplyStatus,
  });

  final ProfilesRequest request;

  /// Whether the preview IPC connection can read profiles.
  final bool available;

  /// The shell may disable writes during another operation or a transition.
  final bool allowChanges;

  /// Selects one local file. Cancellation returns null.
  final ProfileFilePicker? onPickFile;

  /// The formal rebuild worker's last reported phase.
  final String? configApplyStatus;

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
        interval = row['auto_update_interval_min'] as int;

  final String id, name, source, sourceLabel;
  final String? core, format;
  final bool active, autoUpdate;
  final int nodes, skipped, updated, interval;

  bool get isCustom => source == 'custom';
  String get title => name.trim().isEmpty ? '未命名配置' : name;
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
  bool _reloadAfterApply = false;
  String? _error;

  int get _offset => _snapshot?.offset ?? 0;
  bool get _canRead => widget.available && !_busy;
  bool get _isApplying => widget.configApplyStatus == 'restarting';
  bool get _canWrite =>
      _canRead && widget.allowChanges && !_isApplying && _snapshot != null;

  @override
  void initState() {
    super.initState();
    if (widget.available) unawaited(_load(0));
  }

  @override
  void didUpdateWidget(covariant ProfilesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final connected = widget.available && !oldWidget.available;
    final applied = oldWidget.configApplyStatus != widget.configApplyStatus &&
        (widget.configApplyStatus == 'ready' ||
            widget.configApplyStatus == 'error');
    if (widget.available && (connected || applied)) {
      if (_busy) {
        _reloadAfterApply = true;
      } else {
        unawaited(_load(_offset, preserveError: !connected));
      }
    }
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
        if (_reloadAfterApply) {
          _reloadAfterApply = false;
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
        // The shared activation can save successfully before a restart fails.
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
            if (!mounted || !widget.available || !widget.allowChanges ||
                _isApplying) {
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
          title: const Text('删除配置'),
          content: Text('删除「${profile.title}」及其关联节点？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('删除'),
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
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (snapshot != null) ...[
              Tag('启用 ${snapshot.activeCount} / ${snapshot.total}'),
              FilterChip(
                label: const Text('混合启用'),
                selected: snapshot.mix,
                onSelected: _canWrite ? _setMix : null,
              ),
            ],
            OutlinedButton.icon(
              onPressed: _canRead ? () => _load(_offset) : null,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('刷新列表'),
            ),
            if ((snapshot?.remoteCount ?? 0) > 0)
              OutlinedButton(
                onPressed: _canWrite ? _refreshAll : null,
                child: const Text('刷新全部订阅'),
              ),
            FilledButton.icon(
              onPressed: _canWrite ? _openEditor : null,
              icon: const Icon(Icons.add_rounded),
              label: const Text('添加配置'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_busy && (ModalRoute.of(context)?.isCurrent ?? true))
          const LinearProgressIndicator(semanticsLabel: '正在处理配置'),
        if (_isApplying)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('正在应用配置到内核…'),
          ),
        if (widget.configApplyStatus == 'error')
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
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
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(error, style: TextStyle(color: colors.error)),
            ),
          ),
        if (!widget.available)
          const Panel(child: Text('等待后端连接。'))
        else if (snapshot != null) ...[
          if (snapshot.profiles.isEmpty)
            const Panel(child: Text('还没有已安装的配置。')),
          for (final profile in snapshot.profiles)
            Padding(
              key: ValueKey(profile.id),
              padding: const EdgeInsets.only(bottom: 8),
              child: _ProfileCard(
                profile: profile,
                onDetails: _canRead ? () => _showDetails(profile) : null,
                onSelect: _canWrite ? () => _activate(profile) : null,
                canDeselect: !profile.isCustom &&
                    snapshot.mix && snapshot.activeCount > 1,
                onRefresh: _canWrite && profile.source == 'url'
                    ? () => _refresh(profile) : null,
                onRaw: _canRead && profile.source != 'node'
                    ? () => _raw(profile) : null,
                onEdit: _canWrite && profile.source != 'node'
                    ? () => _openEditor(profile) : null,
                onRemove: _canWrite ? () => _remove(profile) : null,
              ),
            ),
          if (snapshot.previous != null || snapshot.next != null)
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: _canRead && snapshot.previous != null
                      ? () => _load(snapshot.previous!)
                      : null,
                  child: const Text('上一页'),
                ),
                Text('${snapshot.offset + 1}–'
                    '${snapshot.offset + snapshot.profiles.length} / ${snapshot.total}'),
                OutlinedButton(
                  onPressed: _canRead && snapshot.next != null
                      ? () => _load(snapshot.next!)
                      : null,
                  child: const Text('下一页'),
                ),
              ],
            ),
        ],
      ],
    );
  }
}

class _ProfileCard extends StatelessWidget {
  const _ProfileCard({
    required this.profile,
    required this.onDetails,
    required this.onSelect,
    required this.canDeselect,
    required this.onRefresh,
    required this.onRaw,
    required this.onEdit,
    required this.onRemove,
  });

  final _Profile profile;
  final VoidCallback? onDetails, onSelect, onRefresh, onRaw, onEdit, onRemove;
  final bool canDeselect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(profile.title, style: theme.textTheme.titleMedium),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Tag(profile.sourceLabel),
              if (profile.core case final core?) Tag(core),
              if (!profile.isCustom)
                Tag('${profile.nodes} 个节点'),
              if (profile.active)
                Tag(
                  '已启用',
                  color: theme.colorScheme.primary,
                  icon: Icons.check_rounded,
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              OutlinedButton(onPressed: onDetails, child: const Text('详情')),
              FilledButton.tonal(
                onPressed: onSelect,
                child: Text(profile.active && canDeselect ? '停用' : '选用'),
              ),
              if (profile.source == 'url')
                OutlinedButton(onPressed: onRefresh, child: const Text('刷新订阅')),
              if (profile.source != 'node') ...[
                OutlinedButton(onPressed: onRaw, child: const Text('原始配置')),
                OutlinedButton(onPressed: onEdit, child: const Text('编辑')),
              ],
              TextButton(onPressed: onRemove, child: const Text('删除')),
            ],
          ),
        ],
      ),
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
