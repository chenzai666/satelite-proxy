import 'dart:async';
import 'dart:io' show Platform, Process, pid;
import 'dart:ui' show FontFeature;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '_settings_page_support.dart';
import 'appearance.dart' show Spinner;
import 'backend.dart' show CoreDownloadProgress, displayWindowsPath, responseObject;

const kPreviewAppVersion = '0.3.11';
const kPreviewReleasesUrl = 'https://github.com/chenzai666/satelite-proxy/releases';

class CoreSettingsPage extends StatefulWidget {
  const CoreSettingsPage({
    super.key,
    required this.request,
    required this.settings,
    this.available = true,
    this.allowChanges = true,
    this.multiCore = false,
    this.sidecarRunning = false,
    this.configApplyStatus,
    this.downloadProgress,
    this.onOpenReleaseUrl,
    this.onApplyAppUpdateExit,
  });

  final SettingsRequest request;
  final Map<String, Object?>? settings;
  final bool available;
  final bool allowChanges;
  final bool multiCore;
  final bool sidecarRunning;
  final String? configApplyStatus;
  final ValueListenable<CoreDownloadProgress?>? downloadProgress;
  final Future<void> Function(String url)? onOpenReleaseUrl;
  final Future<void> Function()? onApplyAppUpdateExit;

  @override
  State<CoreSettingsPage> createState() => _CoreSettingsPageState();
}

class _CoreSettingsPageState extends State<CoreSettingsPage>
    with SettingsActions<CoreSettingsPage> {
  static const _coreNames = {'singbox': 'sing-box', 'xray': 'Xray', 'mihomo': 'mihomo'};
  static const _protocols = {
    'vless': 'VLESS',
    'vmess': 'VMess',
    'trojan': 'Trojan',
    'shadowsocks': 'Shadowsocks',
    'hysteria2': 'Hysteria2',
    'tuic': 'TUIC',
    'socks5': 'SOCKS5',
    'http': 'HTTP',
    'anytls': 'AnyTLS',
    'snell': 'Snell',
    'masque': 'MASQUE',
    'sudoku': 'SudoKu',
    'hysteria': 'Hysteria',
    'ssh': 'SSH',
    'wireguard': 'WireGuard',
    'shadowtls': 'ShadowTLS',
    'naive': 'Naive',
    'tor': 'Tor',
    'unknown': 'OpenVPN / SSR / Mieru',
  };
  static const _sidecarTargets = {
    'vmess': ['xray', 'mihomo'],
    'vless': ['xray', 'mihomo'],
    'shadowsocks': ['xray', 'mihomo'],
    'trojan': ['xray', 'mihomo'],
    'hysteria2': ['xray', 'mihomo'],
    'socks5': ['xray', 'mihomo'],
    'http': ['xray', 'mihomo'],
    'wireguard': ['xray'],
    'masque': ['mihomo'],
    'sudoku': ['mihomo'],
    'unknown': ['mihomo'],
  };
  static final _releaseUrlPattern = RegExp(
    r'^https://github\.com/chenzai666/satelite-proxy/releases(?:/tag/[A-Za-z0-9._-]+)?$',
  );

  final _cores = <String, Map<String, Object?>>{};
  final _updates = <String, Map<String, Object?>>{};
  Map<String, Object?>? _appUpdate;
  Map<String, Object?>? _actionSettings;
  String _appInstallMode = 'installer';
  String? _message;

  @override
  bool get available => widget.available;
  bool get _canWrite => available && widget.allowChanges && !busy;
  Map<String, Object?>? get _settings => _actionSettings ?? widget.settings;
  String? get _active => _settings?['core_type'] as String?;
  bool get _custom => (_settings?['runtime_source'] as String? ?? '').startsWith('singbox:');

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(CoreSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.settings, widget.settings)) _actionSettings = null;
    if ((!oldWidget.available && available) || (oldWidget.multiCore && !widget.multiCore)) {
      if (_cores.isEmpty) _scheduleLoad();
    }
  }

  void _scheduleLoad() {
    if (widget.multiCore) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_load()));
  }

  Future<void> _readCores() async {
    if (!mounted) return;
    final data = responseObject(await widget.request('core_list', {}));
    final rows = settingsRows(data['cores']);
    if (!mounted) return;
    setState(() {
      for (final row in rows) {
        final kind = row['kind'] as String;
        if (row['version'] != _cores[kind]?['version']) _updates.remove(kind);
        _cores[kind] = row;
      }
      if (data['app_install_mode'] case final String mode when mode.isNotEmpty) {
        _appInstallMode = mode;
      }
      if (data['app_update_cache'] case final Map<String, Object?> cached) {
        final latest = cached['latest_version'] as String?;
        if (latest != null && latest.isNotEmpty) {
          _appUpdate ??= {
            'current_version': kPreviewAppVersion,
            'latest_version': latest,
            'update_available': _isNewerVersion(latest, kPreviewAppVersion),
            'cached': true,
            'checked_at': cached['checked_at'],
            'release_url': cached['release_url'] ?? kPreviewReleasesUrl,
          };
        }
      }
    });
  }

  static List<int> _versionParts(String raw) => raw
      .trim()
      .replaceFirst(RegExp(r'^v', caseSensitive: false), '')
      .split(RegExp(r'[.+\-]'))
      .map((part) => int.tryParse(part) ?? 0)
      .toList();

  static bool _isNewerVersion(String latest, String current) {
    final a = _versionParts(latest);
    final b = _versionParts(current);
    final len = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < len; i++) {
      final left = i < a.length ? a[i] : 0;
      final right = i < b.length ? b[i] : 0;
      if (left != right) return left > right;
    }
    return false;
  }

  Future<void> _checkAppUpdate() async {
    await _coreAction('检查软件更新', () async {
      final result = responseObject(await widget.request('core_app_update', {
        'current_version': kPreviewAppVersion,
        'force': true,
      }));
      if (mounted) setState(() => _appUpdate = result);
    });
  }

  Future<void> _downloadAndApplyAppUpdate(String version) async {
    await _coreAction('下载并更新软件', () async {
      await widget.request('core_app_download', {'version': version});
      await widget.request('core_app_apply', {
        'version': version,
        'ui_pid': pid,
      });
      if (mounted) {
        setState(() => _message = '更新包校验通过，正在静默更新并重启…');
      }
      await widget.onApplyAppUpdateExit?.call();
    });
  }

  Future<void> _openReleaseUrl(String url) async {
    if (!_releaseUrlPattern.hasMatch(url)) {
      throw StateError('不支持的发布页面地址');
    }
    if (widget.onOpenReleaseUrl case final handler?) {
      await handler(url);
      return;
    }
    if (Platform.isWindows) {
      await Process.start('explorer.exe', [url]);
    }
  }

  Future<bool> _load() => runAction('读取内核信息', _readCores);

  Future<bool> _coreAction(String label, Future<void> Function() action) =>
      runAction(label, () async {
        setState(() => _message = null);
        await action();
      });

  Future<void> _check(String kind) async {
    await _coreAction('检查 ${_coreNames[kind]} 更新', () async {
      final result = responseObject(await widget.request('core_check_update', {
        'kind': kind,
        'local_version': _cores[kind]?['version'],
      }));
      if (mounted) setState(() => _updates[kind] = result);
    });
  }

  Future<void> _download(String kind, {String? tag}) async {
    if (!_canWrite) return;
    if (tag != null) {
      final confirmed = await confirmSettingsAction(
        context, '下载 Xray 预览版', '安装 Xray $tag？',
      );
      if (!mounted || !confirmed || !_canWrite) return;
    }
    await _coreAction('下载并安装 ${_coreNames[kind]}', () async {
      final result = responseObject(await widget.request('core_download', {
        'kind': kind,
        if (tag != null) 'tag': tag,
      }));
      if (!mounted) return;
      setState(() {
        _updates.remove(kind);
        _message = '${_coreNames[kind]} ${result['version']} 已安装。';
      });
      await _readCores();
    });
  }

  Future<void> _restore(String kind) async {
    final core = _cores[kind]!;
    final bundled = core['bundled_version'] as String?;
    final version = bundled ?? core['factory_version'] as String?;
    if (version == null) return;
    final confirmed = await confirmSettingsAction(
      context,
      '恢复出厂内核',
      bundled != null
          ? '将 ${_coreNames[kind]} 恢复到内置版本 $version？'
          : '从官方发布下载并安装 ${_coreNames[kind]} 的出厂版本 $version？',
    );
    if (!mounted || !confirmed || !_canWrite) return;
    await _coreAction('恢复 ${_coreNames[kind]}', () async {
      final result = responseObject(await widget.request('core_restore', {'kind': kind}));
      if (!mounted) return;
      setState(() {
        _updates.remove(kind);
        _cores[kind] = result;
        _message = '${_coreNames[kind]} 已恢复出厂版本。';
      });
    });
  }

  Future<void> _switch(String kind) async {
    if (!_canWrite || _active == kind) return;
    await _coreAction('切换到 ${_coreNames[kind]}', () async {
      final settings = responseObject(await widget.request('core_switch', {'kind': kind}));
      if (mounted) setState(() => _actionSettings = settings);
    });
  }

  Future<void> _patch(Map<String, Object?> patch) async {
    if (!_canWrite || _custom) return;
    await _coreAction('保存多内核设置', () async {
      final settings = responseObject(await widget.request('settings_update', {
        'patch': patch,
        'restart': true,
      }));
      if (mounted) setState(() => _actionSettings = settings);
    });
  }

  List<Map<String, Object?>> _protocolRows(String field) =>
      _settings?[field] == null ? [] : settingsRows(_settings![field]);

  void _setProtocol(String field, String protocol, String core) {
    unawaited(_patch({
      field: [
        ..._protocolRows(field).where((row) => row['protocol'] != protocol),
        if (core != 'auto') {'protocol': protocol, 'core': core},
      ],
    }));
  }

  Future<void> _editPort(int current) async {
    final value = await editSettingsText(
      context,
      title: '副内核起始端口',
      initialValue: '$current',
      hint: '有效范围为 1–65535。请为副内核预留连续端口。',
      validate: (value) {
        final port = int.tryParse(value.trim());
        return port == null || port < 1 || port > 65535 ? '请输入有效端口' : null;
      },
    );
    if (!mounted || value == null) return;
    final port = int.parse(value.trim());
    if (port != current) await _patch({'sidecar_port': port});
  }

  Widget _protocolRow({
    required String field,
    required String protocol,
    required List<String> choices,
    required String autoLabel,
  }) {
    final pins = {
      for (final row in _protocolRows(field)) row['protocol']: row['core'],
    };
    final pinned = pins[protocol];
    return ListTile(
      title: Text(_protocols[protocol]!),
      trailing: DropdownButton<String>(
        value: choices.contains(pinned) ? pinned as String : 'auto',
        items: [
          DropdownMenuItem(value: 'auto', child: Text(autoLabel)),
          for (final core in choices) DropdownMenuItem(value: core, child: Text(_coreNames[core]!)),
        ],
        onChanged: _canWrite && !_custom
            ? (value) => _setProtocol(field, protocol, value!)
            : null,
      ),
    );
  }

  static String _date(Object? value) => value is int
      ? DateTime.fromMillisecondsSinceEpoch(value * 1000).toLocal().toString().split('.').first
      : '未知';

  static String _stageLabel(String stage, {bool isApp = false}) => switch (stage) {
    'preparing' => isApp ? '正在准备更新…' : '正在准备下载…',
    'downloading' => isApp ? '正在下载安装包…' : '正在下载…',
    'verifying' => '正在校验 SHA-256…',
    'extracting' => '正在解压更新包…',
    'installing' => isApp ? '正在启动静默更新并重启…' : '正在安装内核…',
    'assets' => '正在获取运行时资源…',
    'done' => isApp ? '更新包已就绪，正在重启…' : '安装完成',
    _ => '正在下载…',
  };

  static String _formatCoreBytes(int bytes) => bytes < 1024 * 1024
      ? '${(bytes / 1024).toStringAsFixed(1)} KB'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  Widget _downloadProgressBanner(CoreDownloadProgress progress) {
    final scheme = Theme.of(context).colorScheme;
    final isApp = progress.kind == 'app';
    final name = isApp ? 'Satelite Flutter' : (_coreNames[progress.kind] ?? progress.kind);
    final title = '$name · ${_stageLabel(progress.stage, isApp: isApp)}';
    final value = progress.percent == null
        ? null
        : progress.percent!.clamp(0, 100) / 100.0;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      title,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (progress.viaProxy)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: scheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '经代理',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSecondaryContainer,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Text(
                progress.percent != null ? '${progress.percent}%' : '…',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: scheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(value: value, minHeight: 6),
          ),
          if (progress.downloaded > 0) ...[
            const SizedBox(height: 6),
            Text(
              progress.total != null
                  ? '${_formatCoreBytes(progress.downloaded)} / ${_formatCoreBytes(progress.total!)}'
                  : _formatCoreBytes(progress.downloaded),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _appVersionCard(CoreDownloadProgress? progress) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final update = _appUpdate;
    final latestRaw = update?['latest_version'] as String?;
    final hasNew = update?['update_available'] == true;
    final checkedAt = update?['checked_at'];
    final releaseUrl = (update?['release_url'] as String?) ?? kPreviewReleasesUrl;
    final platform = (update?['platform'] as String?) ??
        (_cores['singbox']?['platform'] as String?) ??
        (_cores['xray']?['platform'] as String?) ??
        (_cores['mihomo']?['platform'] as String?) ??
        'windows-amd64';
    final monitored = available && !busy;
    final updatingApp = progress?.kind == 'app';
    final updateButtonLabel = updatingApp
        ? switch (progress!.stage) {
            'preparing' => '准备更新…',
            'verifying' => '校验中…',
            'extracting' => '解压中…',
            'installing' || 'done' => '正在重启…',
            _ => progress.percent != null ? '下载中 ${progress.percent}%' : '下载中…',
          }
        : '一键更新';
    final installModeLabel = _appInstallMode == 'portable' ? '便携版' : '安装版';

    return SettingsSection('软件版本', [
      Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Satelite Flutter',
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 2),
                Text(
                  'Flutter · Rust 原生桌面预览 · $installModeLabel',
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                '当前版本',
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              Text(
                'v$kPreviewAppVersion',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ],
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            '最新版本 ${latestRaw != null && latestRaw.isNotEmpty ? 'v$latestRaw' : '—'}',
            style: theme.textTheme.bodyMedium?.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (update != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
              decoration: BoxDecoration(
                color: hasNew
                    ? (dark ? const Color(0xFF5A3E0A) : const Color(0xFFFEF3C7))
                    : (dark ? const Color(0xFF0A5420) : const Color(0xFFDCFCE7)),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                hasNew ? '发现新版本' : '已是最新',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: hasNew
                      ? (dark ? const Color(0xFFFCD34D) : const Color(0xFFB45309))
                      : (dark ? const Color(0xFF78F096) : const Color(0xFF15803D)),
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        '上次检查 ${checkedAt != null ? _date(checkedAt) : '尚未检查'} · 平台 $platform',
        style: theme.textTheme.bodySmall?.copyWith(
          color: scheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
      const SizedBox(height: 10),
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: [
          if (hasNew && latestRaw != null && latestRaw.isNotEmpty)
            FilledButton.icon(
              onPressed: monitored ? () => _downloadAndApplyAppUpdate(latestRaw) : null,
              icon: updatingApp
                  ? const Spinner()
                  : const Icon(Icons.system_update_alt_rounded, size: 17),
              label: Text(updateButtonLabel),
            ),
          OutlinedButton(
            onPressed: monitored ? _checkAppUpdate : null,
            child: const Text('检查更新'),
          ),
          TextButton(
            onPressed: !busy
                ? () => _coreAction('打开发布页', () => _openReleaseUrl(releaseUrl))
                : null,
            child: const Text('前往发布页'),
          ),
        ],
      ),
    ]);
  }

  Widget _coreCard(String kind, String name, CoreDownloadProgress? progress) {
    final core = _cores[kind];
    final check = _updates[kind];
    final preview = check?['latest_prerelease_version'] as String?;
    final installed = core?['installed'] == true;
    final version = core?['version'] ?? (installed ? '版本未知' : '未安装');
    final monitored = available && !busy;
    final rawPath = core?['path'] as String?;
    final path = rawPath == null ? null : displayWindowsPath(rawPath);
    final source = switch (core?['source']) {
      'bundled' => '内置',
      'downloaded' => '已下载',
      _ => null,
    };
    final downloadingThis = progress?.kind == kind;
    final downloadLabel = downloadingThis
        ? switch (progress!.stage) {
            'preparing' => '准备中…',
            'installing' => '安装中…',
            'assets' => '获取资源…',
            'done' => '已完成',
            _ => progress.percent != null ? '下载中 ${progress.percent}%' : '下载中…',
          }
        : (!installed
            ? '下载稳定版'
            : (check?['update_available'] == true ? '更新稳定版' : '重新下载稳定版'));
    return SettingsSection(name, [
      Text([
        if (_active == kind) '当前主内核',
        '$version',
        if (source != null) source,
        if (core?['platform'] case final String platform) platform,
      ].join(' · ')),
      if (core?['factory_version'] case final String factory)
        Text('出厂版本 ${core?['bundled_version'] ?? factory}'),
      if (core?['installed_at'] != null) Text('安装时间 ${_date(core?['installed_at'])}'),
      if (check != null)
        Text('稳定版 ${check['latest_version']}${check['update_available'] == true ? ' · 可更新' : ''}'),
      if (preview != null)
        Text('预览版 $preview${check?['prerelease_update_available'] == true ? ' · 可更新' : ''}'),
      if (path != null)
        Row(
          children: [
            Expanded(child: SelectableText(path)),
            IconButton(
              tooltip: '复制内核路径',
              onPressed: () => _coreAction('复制内核路径', () async {
                await Clipboard.setData(ClipboardData(text: path));
                if (mounted) setState(() => _message = '已复制内核路径。');
              }),
              icon: const Icon(Icons.copy),
            ),
          ],
        ),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          FilledButton.tonal(
            onPressed: _canWrite && _active != null && _active != kind ? () => _switch(kind) : null,
            child: const Text('设为主内核'),
          ),
          OutlinedButton(
            onPressed: monitored ? () => _check(kind) : null,
            child: const Text('检查更新'),
          ),
          FilledButton(
            onPressed: _canWrite ? () => _download(kind) : null,
            child: Text(downloadLabel),
          ),
          if (kind == 'xray' && preview != null)
            OutlinedButton(
              onPressed: _canWrite ? () => _download(kind, tag: preview) : null,
              child: const Text('下载预览版'),
            ),
          if (installed && (core?['bundled_version'] ?? core?['factory_version']) != null)
            OutlinedButton(
              onPressed: _canWrite ? () => _restore(kind) : null,
              child: const Text('恢复出厂'),
            ),
        ],
      ),
    ]);
  }

  List<Widget> _multiCoreSections(Map<String, Object?> settings) {
    final scoped = _active == 'singbox';
    final enabled = settings['multi_core_enabled'] == true;
    final port = settings['sidecar_port'] as int? ?? 20890;
    final editable = _canWrite && !_custom;
    return [
      if (_custom) const Text('当前使用自定义配置。切回应用生成配置后可以编辑以下设置。'),
      SettingsSection('协议默认内核', [
        const Text('未单独指定内核的节点使用对应协议默认值。'),
        for (final protocol in _protocols.keys)
          _protocolRow(
            field: 'protocol_core_defaults',
            protocol: protocol,
            choices: _coreNames.keys.toList(),
            autoLabel: '自动',
          ),
      ]),
      SettingsSection('TLS 分段', [
        for (final kind in ['singbox', 'xray'])
          SwitchListTile(
            title: Text(_coreNames[kind]!),
            value: settings['tls_fragment_$kind'] == true,
            onChanged: editable ? (value) => _patch({'tls_fragment_$kind': value}) : null,
          ),
      ]),
      SettingsSection('副内核委托', [
        SwitchListTile(
          title: const Text('启用多内核'),
          subtitle: Text(!scoped
              ? '多内核仅支持 sing-box 主内核。'
              : enabled ? (widget.sidecarRunning ? '副内核正在运行' : '副内核未运行') : '由 sing-box 主内核委托协议给 Xray 或 mihomo。'),
          value: enabled,
          onChanged: editable && scoped ? (value) => _patch({'multi_core_enabled': value}) : null,
        ),
        if (enabled) ...[
          for (final entry in _sidecarTargets.entries)
            _protocolRow(
              field: 'protocol_cores',
              protocol: entry.key,
              choices: entry.value,
              autoLabel: const ['masque', 'sudoku', 'unknown'].contains(entry.key) ? '未启用' : '跟随主内核',
            ),
          if (_protocolRows('protocol_cores').isEmpty) const Text('当前没有协议委托。'),
          ListTile(
            title: const Text('副内核起始端口'),
            subtitle: Text('$port'),
            trailing: TextButton(
              onPressed: editable ? () => _editPort(port) : null,
              child: const Text('编辑'),
            ),
          ),
        ],
      ]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final listenable = widget.downloadProgress;
    if (listenable == null) return _buildList(context, null);
    return ValueListenableBuilder<CoreDownloadProgress?>(
      valueListenable: listenable,
      builder: (context, progress, _) => _buildList(context, progress),
    );
  }

  Widget _buildList(BuildContext context, CoreDownloadProgress? progress) {
    final settings = _settings;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (progress != null) ...[
          _downloadProgressBanner(progress),
          const SizedBox(height: 10),
          if (actionError case final message?)
            Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ] else
          ...actionFeedback,
        configApplyFeedback(widget.configApplyStatus),
        if (_message case final message?) Text(message),
        if (!available) const Text('等待预览后端连接。'),
        if (widget.multiCore)
          if (settings == null) const Text('正在等待应用设置。') else ..._multiCoreSections(settings)
        else ...[
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: available && !busy ? _load : null,
              icon: const Icon(Icons.refresh),
              label: const Text('刷新内核信息'),
            ),
          ),
          _appVersionCard(progress),
          for (final entry in _coreNames.entries)
            if (_cores.containsKey(entry.key)) _coreCard(entry.key, entry.value, progress),
        ],
      ],
    );
  }
}
