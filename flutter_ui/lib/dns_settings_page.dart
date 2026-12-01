import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '_settings_page_support.dart';
import 'backend.dart' show responseObject;

class DnsSettingsPage extends StatefulWidget {
  const DnsSettingsPage({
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
  State<DnsSettingsPage> createState() => _DnsSettingsPageState();
}

class _DnsSettingsPageState extends State<DnsSettingsPage>
    with SettingsActions<DnsSettingsPage> {
  Map<String, Object?>? _settings;
  Map<String, Object?>? _lookup;
  Map<String, Object?>? _report;
  final _domain = TextEditingController(text: 'www.baidu.com');

  @override
  bool get available => widget.available;
  bool get _canWrite => available && widget.allowChanges && !busy && _settings != null;

  @override
  void initState() {
    super.initState();
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(DnsSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.available && available && _settings == null) _scheduleLoad();
  }

  void _scheduleLoad() {
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_load()));
  }

  @override
  void dispose() {
    _domain.dispose();
    super.dispose();
  }

  Future<bool> _load() => runAction('读取 DNS 设置', () async {
    final result = responseObject(await widget.request('dns_get', {}));
    if (mounted) setState(() => _settings = result);
  });

  Future<void> _save(Map<String, Object?> patch) async {
    if (!_canWrite) return;
    await runAction('保存 DNS 设置', () async {
      final result = responseObject(await widget.request('dns_update', {
        'settings': {
          for (final key in ['hijack', 'cache', 'dns_final', 'remote_dns', 'fake_ip'])
            key: _settings![key],
          ...patch,
        },
        'scope': 'general',
        'apply': true,
      }));
      if (mounted) setState(() => _settings = result);
    });
  }

  Future<void> _saveFakeIp(Map<String, Object?> patch) =>
      _save({'fake_ip': {...responseObject(_settings!['fake_ip']), ...patch}});

  static List<String> _entries(String value) => value
      .split(RegExp(r'[\r\n,]'))
      .map((item) => item.trim())
      .where((item) => item.isNotEmpty)
      .toList();

  Future<void> _editRemoteDns(List<String> servers) async {
    final value = await editSettingsText(
      context,
      title: '远程 DNS',
      initialValue: servers.join('\n'),
      hint: '每行一个 HTTPS DoH 地址，最多 8 个。留空使用内置池。',
      lines: 5,
      validate: (value) {
        final entries = _entries(value).toSet();
        if (entries.length > 8) return '最多填写 8 个地址';
        for (final entry in entries) {
          final uri = Uri.tryParse(entry);
          if (uri == null || uri.scheme != 'https' || uri.host.isEmpty ||
              uri.authority.contains('@') || uri.hasFragment) {
            return '请输入有效的 HTTPS DoH 地址';
          }
        }
        return null;
      },
    );
    if (mounted && value != null) {
      await _save({'remote_dns': _entries(value).toSet().toList()});
    }
  }

  Future<void> _editPool(String key, String current, {required bool ipv6}) async {
    final value = await editSettingsText(
      context,
      title: ipv6 ? 'FakeIP IPv6 地址池' : 'FakeIP IPv4 地址池',
      initialValue: current,
      hint: ipv6 ? '例如 fc00::/18' : '例如 198.18.0.0/15',
      validate: (value) {
        final parts = value.trim().split('/');
        final ip = InternetAddress.tryParse(parts.first);
        final prefix = parts.length == 2 ? int.tryParse(parts.last) : null;
        final type = ipv6 ? InternetAddressType.IPv6 : InternetAddressType.IPv4;
        if (ip?.type != type || prefix == null || prefix < 0 ||
            prefix > (ipv6 ? 128 : 32) || parts.first.contains('%')) {
          return '请输入有效的 ${ipv6 ? 'IPv6' : 'IPv4'} CIDR';
        }
        return null;
      },
    );
    if (mounted && value != null && value.trim() != current) {
      await _saveFakeIp({key: value.trim()});
    }
  }

  Future<void> _editBypass(List<String> bypass) async {
    final value = await editSettingsText(
      context,
      title: '绕过 FakeIP 的域名后缀',
      initialValue: bypass.join('\n'),
      hint: '每行一个后缀，例如 local、lan 或 internal。',
      lines: 5,
    );
    if (mounted && value != null) {
      final entries = _entries(value)
          .map((entry) => entry.replaceFirst(RegExp(r'^\*?\.'), ''))
          .where((entry) => entry.isNotEmpty)
          .toList();
      await _saveFakeIp({'bypass': entries});
    }
  }

  Future<void> _test() async {
    if (busy || !available) return;
    final domain = _domain.text.trim();
    setState(() {
      _lookup = null;
      _report = null;
      actionError = null;
    });
    if (domain.isEmpty) {
      setState(() => actionError = '请输入要诊断的域名。');
      return;
    }
    await runAction('诊断 DNS', () async {
      // Page RPCs are single-flight. Display the lookup even if path diagnosis fails.
      final lookup = responseObject(await widget.request('dns_test_lookup', {
        'domain': domain,
      }));
      if (!mounted) return;
      setState(() => _lookup = lookup);
      final report = responseObject(await widget.request('dns_diagnose', {
        'domains': [domain],
      }));
      if (mounted) setState(() => _report = report);
    });
  }

  Widget _editTile(String title, String detail, VoidCallback callback) => ListTile(
    title: Text(title),
    subtitle: Text(detail),
    trailing: TextButton(onPressed: _canWrite ? callback : null, child: const Text('编辑')),
  );

  List<Widget> _lookupDetails(Map<String, Object?> lookup) => [
    Text('${lookup['domain']} · ${lookup['ok'] == true ? '解析成功' : '解析失败'} · ${lookup['elapsed_ms']} ms'),
    for (final address in (lookup['addrs'] as List<Object?>)) SelectableText('$address'),
    if (lookup['error'] case final String message) Text(message),
    if (lookup['note'] case final String note) Text(note),
  ];

  List<Widget> _pathDetails(Map<String, Object?> report) => [
    for (final result in settingsRows(report['results'])) ...[
      if (result['path'] case final Map<String, Object?> path) ...[
        Text('内核解析路径 · ${report['core_type']}'),
        Text('${path['matched_by']}${path['approx'] == true ? '（按本地缓存推算）' : ''}'),
        for (final server in (path['servers'] as List<Object?>)) SelectableText('$server'),
        if (path['via_proxy'] == true) const Text('经代理'),
        if (path['note'] case final String note) Text(note),
      ],
      if (result['query'] case final Map<String, Object?> query) ...[
        Text('内核实时查询 · ${query['status_text']} · ${query['elapsed_ms']} ms'),
        for (final answer in settingsRows(query['answers']))
          SelectableText('${answer['name']} → ${answer['data']}'),
        if (query['error'] case final String error) Text(error),
      ],
      if (result['query_note'] case final String note) Text(note),
    ],
    for (final note in (report['notes'] as List<Object?>)) Text('$note'),
  ];

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final fake = settings == null ? null : responseObject(settings['fake_ip']);
    final servers = (settings?['remote_dns'] as List<Object?>? ?? []).cast<String>();
    final bypass = (fake?['bypass'] as List<Object?>? ?? []).cast<String>();
    final finalResolver = switch (settings?['dns_final']) {
      'local' => 'local',
      'domestic' || 'cn' => 'domestic',
      _ => 'remote',
    };
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: available && !busy ? _load : null,
            icon: const Icon(Icons.refresh),
            label: const Text('刷新'),
          ),
        ),
        ...actionFeedback,
        configApplyFeedback(widget.configApplyStatus),
        if (!available) const Text('等待预览后端连接。'),
        if (settings != null && fake != null) ...[
          SettingsSection('DNS 设置', [
            SwitchListTile(
              title: const Text('DNS 劫持'),
              subtitle: const Text('TUN 模式会启用 DNS 劫持。'),
              value: settings['hijack'] == true,
              onChanged: _canWrite ? (value) => _save({'hijack': value}) : null,
            ),
            ListTile(
              title: const Text('默认解析'),
              trailing: DropdownButton<String>(
                value: finalResolver,
                items: const [
                  DropdownMenuItem(value: 'local', child: Text('系统 DNS')),
                  DropdownMenuItem(value: 'domestic', child: Text('国内 DNS')),
                  DropdownMenuItem(value: 'remote', child: Text('远程 DNS')),
                ],
                onChanged: _canWrite ? (value) => _save({'dns_final': value!}) : null,
              ),
            ),
            _editTile('远程 DNS', servers.isEmpty ? '内置 DoH 池' : servers.join('\n'),
                () => unawaited(_editRemoteDns(servers))),
            SwitchListTile(
              title: const Text('独立 DNS 缓存'),
              value: settings['cache'] == true,
              onChanged: _canWrite ? (value) => _save({'cache': value}) : null,
            ),
          ]),
          SettingsSection('FakeIP', [
            SwitchListTile(
              title: const Text('启用 FakeIP'),
              value: fake['enabled'] == true,
              onChanged: _canWrite ? (value) => _saveFakeIp({'enabled': value}) : null,
            ),
            _editTile('IPv4 地址池', fake['inet4_range'] as String,
                () => unawaited(_editPool('inet4_range', fake['inet4_range'] as String, ipv6: false))),
            SwitchListTile(
              title: const Text('启用 IPv6 FakeIP'),
              value: fake['inet6_enabled'] == true,
              onChanged: _canWrite ? (value) => _saveFakeIp({'inet6_enabled': value}) : null,
            ),
            _editTile('IPv6 地址池', fake['inet6_range'] as String,
                () => unawaited(_editPool('inet6_range', fake['inet6_range'] as String, ipv6: true))),
            _editTile('绕过 FakeIP 的域名后缀', bypass.isEmpty ? '空' : bypass.join('、'),
                () => unawaited(_editBypass(bypass))),
          ]),
          SettingsSection('DNS 诊断', [
            TextField(
              controller: _domain,
              enabled: available && !busy,
              autocorrect: false,
              decoration: const InputDecoration(labelText: '域名'),
              onSubmitted: (_) => unawaited(_test()),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: available && !busy ? _test : null,
                child: const Text('诊断'),
              ),
            ),
            if (_lookup case final lookup?) ..._lookupDetails(lookup),
            if (_report case final report?) ..._pathDetails(report),
          ]),
        ],
      ],
    );
  }
}
