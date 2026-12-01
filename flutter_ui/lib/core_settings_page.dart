import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '_settings_page_support.dart';
import 'backend.dart' show displayWindowsPath, responseObject;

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
  });

  final SettingsRequest request;
  final Map<String, Object?>? settings;
  final bool available;
  final bool allowChanges;
  final bool multiCore;
  final bool sidecarRunning;
  final String? configApplyStatus;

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
  final _cores = <String, Map<String, Object?>>{};
  final _updates = <String, Map<String, Object?>>{};
  final _geodata = <String, Map<String, Object?>>{};
  Map<String, Object?>? _actionSettings;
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
    });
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
        _geodata.remove(kind);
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
        _geodata.remove(kind);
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

  Future<void> _fetchGeodata(String kind, {required bool force}) async {
    if (force && !_canWrite) return;
    await _coreAction(force ? '更新 GeoData' : '读取 GeoData', () async {
      final result = responseObject(await widget.request('core_geodata', {
        'kind': kind,
        'force': force,
      }));
      if (mounted) setState(() => _geodata[kind] = result);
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

  String _geodataDetails(String name, Object? raw) {
    final data = responseObject(raw);
    return data['present'] == true
        ? '$name · ${data['bytes']} 字节 · ${_date(data['modified_at'])}'
        : '$name · 缺失';
  }

  Widget _coreCard(String kind, String name) {
    final core = _cores[kind];
    final check = _updates[kind];
    final geodata = _geodata[kind];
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
            child: Text(!installed ? '下载稳定版' :
                (check?['update_available'] == true ? '更新稳定版' : '重新下载稳定版')),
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
      if (kind != 'singbox') ...[
        const Divider(),
        if (geodata != null) ...[
          Text(_geodataDetails(kind == 'xray' ? 'geosite.dat' : 'GeoSite.dat', geodata['geosite'])),
          Text(_geodataDetails(kind == 'xray' ? 'geoip.dat' : 'Country.mmdb', geodata['geoip'])),
        ],
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: monitored ? () => _fetchGeodata(kind, force: false) : null,
              child: const Text('查看 GeoData'),
            ),
            TextButton(
              onPressed: _canWrite ? () => _fetchGeodata(kind, force: true) : null,
              child: const Text('更新 GeoData'),
            ),
          ],
        ),
      ],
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
    final settings = _settings;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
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
          for (final entry in _coreNames.entries)
            if (_cores.containsKey(entry.key)) _coreCard(entry.key, entry.value),
        ],
      ],
    );
  }
}
