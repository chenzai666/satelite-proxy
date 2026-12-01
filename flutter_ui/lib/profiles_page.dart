import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart' show responseObject;

enum ProfilesMethod {
  list('profiles_list'),
  get('profiles_get'),
  activate('profiles_activate');

  const ProfilesMethod(this.wireName);
  final String wireName;
}

typedef ProfilesRequest = Future<Object?> Function(
  ProfilesMethod method,
  Map<String, Object?> params,
);
typedef ProfileTextImport = Future<bool> Function(String text, {String? name});

class ProfilesPage extends StatefulWidget {
  const ProfilesPage({
    super.key,
    required this.request,
    this.available = true,
    this.allowChanges = true,
    this.onImportText,
  });

  final ProfilesRequest request;

  /// Whether the preview IPC connection can read profiles.
  final bool available;

  /// The shell may disable writes during another operation or a transition.
  final bool allowChanges;

  /// Existing text importer. The page refreshes after a successful import.
  final ProfileTextImport? onImportText;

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
        activeCount = json['active_count'] as int,
        mix = json['mix_mode'] as bool,
        running = json['running'] as bool,
        transitioning = json['transitioning'] as bool;

  final List<_Profile> profiles;
  final int offset, total, activeCount;
  final int? previous, next;
  final bool mix, running, transitioning;
}

class _ProfilesPageState extends State<ProfilesPage> {
  final _scroll = ScrollController();
  _ProfilesSnapshot? _snapshot;
  bool _busy = false;
  String? _error;

  int get _offset => _snapshot?.offset ?? 0;
  bool get _canRead => widget.available && !_busy;
  bool get _canWrite => _canRead &&
      widget.allowChanges &&
      _snapshot?.running == false &&
      _snapshot?.transitioning == false;

  @override
  void initState() {
    super.initState();
    if (widget.available) unawaited(_load(0));
  }

  @override
  void didUpdateWidget(covariant ProfilesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.available &&
        (!oldWidget.available ||
            (widget.allowChanges &&
                !oldWidget.allowChanges &&
                (_snapshot?.running == true ||
                    _snapshot?.transitioning == true)))) {
      unawaited(_load(_offset));
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _run(String failure, Future<void> Function() action) async {
    if (!_canRead) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on Object {
      if (mounted) setState(() => _error = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _read(int offset) async {
    final snapshot = _ProfilesSnapshot(await widget.request(
      ProfilesMethod.list,
      {'offset': offset},
    ));
    if (!mounted) return;
    if (snapshot.offset != _offset && _scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _snapshot = snapshot);
  }

  Future<void> _load(int offset) =>
      _run('无法读取已安装配置，请重试。', () => _read(offset));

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

  Future<void> _setActive(_Profile profile) async {
    if (!_canWrite) return;
    await _run('未能更改配置，请刷新列表并检查代理状态。', () async {
      final snapshot = _ProfilesSnapshot(await widget.request(
        ProfilesMethod.activate,
        {'id': profile.id, 'active': !profile.active, 'offset': _offset},
      ));
      if (mounted) setState(() => _snapshot = snapshot);
    });
  }

  Future<void> _importClipboard() async {
    final importText = widget.onImportText;
    if (!_canWrite || importText == null) return;
    await _run('导入未完成，请检查剪贴板内容和代理状态。', () async {
      final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!mounted || !widget.available || !widget.allowChanges) return;
      if (text == null || text.trim().isEmpty) {
        setState(() => _error = '剪贴板里没有可导入的文本。');
        return;
      }
      if (!await importText(text)) {
        if (mounted) setState(() => _error = '导入未完成，请检查文本格式。');
        return;
      }
      if (!mounted) return;
      try {
        await _read(0);
      } on Object {
        if (mounted) setState(() => _error = '已导入配置，列表刷新失败，请重试。');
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
              Tag(snapshot.mix ? '混合启用' : '单项启用'),
            ],
            OutlinedButton.icon(
              onPressed: _canRead ? () => _load(_offset) : null,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('刷新'),
            ),
            if (widget.onImportText != null)
              FilledButton.tonalIcon(
                onPressed: _canWrite ? _importClipboard : null,
                icon: const Icon(Icons.content_paste_rounded),
                label: const Text('从剪贴板导入'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (_busy)
          const LinearProgressIndicator(semanticsLabel: '正在处理配置'),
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
          if (snapshot.running || snapshot.transitioning)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('停止代理后可更改启用配置或导入。'),
            ),
          if (snapshot.profiles.isEmpty)
            const Panel(child: Text('还没有已安装的配置。')),
          for (final profile in snapshot.profiles)
            Padding(
              key: ValueKey(profile.id),
              padding: const EdgeInsets.only(bottom: 8),
              child: _ProfileCard(
                profile: profile,
                onDetails: _canRead ? () => _showDetails(profile) : null,
                onSelect: _canWrite &&
                        !profile.isCustom &&
                        (profile.active
                            ? snapshot.mix && snapshot.activeCount > 1
                            : profile.nodes > 0)
                    ? () => _setActive(profile)
                    : null,
                showSelect: !profile.isCustom &&
                    (!profile.active || (snapshot.mix && snapshot.activeCount > 1)),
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
    required this.showSelect,
  });

  final _Profile profile;
  final VoidCallback? onDetails, onSelect;
  final bool showSelect;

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
              if (profile.isCustom)
                const Tag('仅查看')
              else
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
              if (showSelect)
                FilledButton.tonal(
                  onPressed: onSelect,
                  child: Text(profile.active ? '停用' : '选用'),
                ),
            ],
          ),
        ],
      ),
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
