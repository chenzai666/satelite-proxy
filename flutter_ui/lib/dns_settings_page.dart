import 'dart:async';
import 'dart:io';
import 'dart:ui' show FontFeature;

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
      title: '远程 DNS 服务器',
      fieldLabel: '远程加密 DNS',
      initialValue: servers.join('\n'),
      placeholder: 'https://9.9.9.9/dns-query\nhttps://94.140.14.14/dns-query',
      hint: '每行一个 https:// (DoH) 地址，最多 8 条。推荐 IP 直连形式（如 https://94.140.14.14/dns-query）以免引导解析；域名形式会先经国内 DNS 解析。查询始终经代理出站。留空使用内置池。',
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
      placeholder: 'local\nlan\ninternal',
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

  static bool _isEdnsPseudoRecord(Map<String, Object?> answer) {
    final name = '${answer['name'] ?? ''}'.trim();
    final data = '${answer['data'] ?? ''}'.trim();
    return name == '.' || data.startsWith('; EDNS');
  }

  Widget _diagResultCard(
    BuildContext context,
    Map<String, Object?> lookup,
    Map<String, Object?>? report,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final ok = lookup['ok'] == true;
    final background = ok
        ? (dark ? const Color(0xFF102A22) : const Color(0xFFECFDF5))
        : (dark ? const Color(0xFF2B1418) : const Color(0xFFFEF2F2));
    final border = ok
        ? (dark
            ? const Color(0xFF34D399).withValues(alpha: 0.65)
            : const Color(0xFF10B981).withValues(alpha: 0.55))
        : (dark
            ? const Color(0xFFF87171).withValues(alpha: 0.65)
            : const Color(0xFFEF4444).withValues(alpha: 0.55));
    final badgeBackground = ok
        ? (dark ? const Color(0xFF0A5420) : const Color(0xFFDCFCE7))
        : (dark ? const Color(0xFF63171F) : const Color(0xFFFEE2E2));
    final badgeForeground = ok
        ? (dark ? const Color(0xFF78F096) : const Color(0xFF15803D))
        : (dark ? const Color(0xFFFCA5A5) : const Color(0xFFB91C1C));
    final addrs = (lookup['addrs'] as List<Object?>? ?? const []).map((e) => '$e').toList();
    final results = report == null || report['results'] == null
        ? const <Map<String, Object?>>[]
        : settingsRows(report['results']);
    final notes = (report?['notes'] as List<Object?>? ?? const []).map((e) => '$e').toList();

    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: border, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SelectableText(
                '${lookup['domain'] ?? ''}',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
                decoration: BoxDecoration(
                  color: badgeBackground,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  ok ? '成功' : '失败',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: badgeForeground,
                  ),
                ),
              ),
              if (lookup['elapsed_ms'] != null)
                Text(
                  '${lookup['elapsed_ms']} ms',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
          if (addrs.isNotEmpty) ...[
            const SizedBox(height: 8),
            SelectableText(
              addrs.join('\n'),
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: scheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
          if (lookup['error'] case final String message when message.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              message,
              style: TextStyle(fontSize: 12.5, color: scheme.error, fontWeight: FontWeight.w600),
            ),
          ],
          if (lookup['note'] case final String note when note.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              note,
              style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
            ),
          ],
          for (final result in results) ...[
            if (result['path'] case final Map<String, Object?> path) ...[
              const SizedBox(height: 8),
              Builder(builder: (context) {
                final servers = (path['servers'] as List<Object?>? ?? const [])
                    .map((e) => '$e')
                    .toList();
                final matchedBy = '${path['matched_by'] ?? ''}'
                    '${path['approx'] == true ? '（按本地缓存推算）' : ''}';
                final serverText = servers.isEmpty ? '—' : servers.join(' / ');
                final proxySuffix = path['via_proxy'] == true ? ' · 经代理' : '';
                return Text.rich(
                  TextSpan(
                    style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant, height: 1.4),
                    children: [
                      TextSpan(
                        text: '内核 DNS 路径：',
                        style: TextStyle(fontWeight: FontWeight.w700, color: scheme.onSurface),
                      ),
                      TextSpan(text: '$matchedBy · $serverText$proxySuffix'),
                    ],
                  ),
                );
              }),
              if (path['note'] case final String note when note.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(note, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
              ],
            ],
            if (result['query'] case final Map<String, Object?> query) ...[
              const SizedBox(height: 6),
              Builder(builder: (context) {
                final answers = query['answers'] == null
                    ? const <Map<String, Object?>>[]
                    : settingsRows(query['answers'])
                        .where((answer) => !_isEdnsPseudoRecord(answer))
                        .toList();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '内核实时查询 · ${query['status_text']} · ${query['elapsed_ms']} ms',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: scheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    for (final answer in answers)
                      SelectableText(
                        '${answer['name']} → ${answer['data']}',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    if (query['error'] case final String error when error.isNotEmpty)
                      Text(error, style: TextStyle(fontSize: 12, color: scheme.error)),
                  ],
                );
              }),
            ],
            if (result['query_note'] case final String note when note.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(note, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
            ],
          ],
          for (final note in notes)
            if (note.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(note, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
            ],
        ],
      ),
    );
  }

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
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: TextField(
                    controller: _domain,
                    enabled: available && !busy,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: '域名',
                      hintText: 'www.baidu.com',
                      isDense: true,
                    ),
                    onSubmitted: (_) => unawaited(_test()),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  onPressed: available && !busy ? _test : null,
                  icon: const Icon(Icons.search_rounded, size: 17),
                  label: Text(busy ? '测试中…' : '测试'),
                ),
              ],
            ),
            if (_lookup case final lookup?)
              _diagResultCard(context, lookup, _report)
            else
              Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Text(
                  '输入域名并点击测试，查看系统解析结果与内核 DNS 路径。',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ]),
        ],
      ],
    );
  }
}
