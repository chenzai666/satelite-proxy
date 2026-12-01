import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'backend.dart' show responseObject;
import 'settings_controls.dart';

part 'settings_inbound_editor.dart';

class NetworkSettingsPage extends StatefulWidget {
  const NetworkSettingsPage({
    super.key,
    required this.settings,
    required this.request,
    required this.onSave,
    required this.onSettingsChanged,
    required this.busy,
  });

  final Map<String, Object?> settings;
  final Future<Object?> Function(String method, Map<String, Object?> params) request;
  final SettingsSave onSave;
  final ValueChanged<Map<String, Object?>> onSettingsChanged;
  final bool busy;

  @override
  State<NetworkSettingsPage> createState() => _NetworkSettingsPageState();
}

const _networkDefaults = <String, Object>{
  'allow_lan': false,
  'tun_stack': 'mixed',
  'tun_ipv6_enabled': false,
  'block_quic': false,
  'udp_tls_compat': false,
  'bypass_lan': true,
  'direct_ip_strategy': 'prefer_ipv4',
};

const _textFields = ['mixed_port', 'api_port', 'probe_url'];
const _generatedFields = {
  'mixed_port',
  'api_port',
  'allow_lan',
  'udp_tls_compat',
  'direct_ip_strategy',
};
const _maxInbounds = 10;

int? _parsePort(String input) {
  final text = input.trim();
  if (!RegExp(r'^[0-9]+$').hasMatch(text)) return null;
  final port = int.tryParse(text);
  return port != null && port >= 1 && port <= 65535 ? port : null;
}

List<Map<String, Object?>> _rows(Object? source) => [
  if (source is List)
    for (final row in source)
      if (row is Map<String, Object?>) row,
];

class _NetworkSettingsPageState extends State<NetworkSettingsPage> {
  late Map<String, Object?> _settings = widget.settings;
  final _draft = <String, Object>{};
  late final _fields = {
    for (final key in _textFields)
      key: TextEditingController(text: _savedText(key)),
  };
  late final _focusNodes = {
    for (final key in _textFields)
      key: FocusNode()..addListener(() => _onFocusChange(key)),
  };
  Timer? _debounce;
  Timer? _copyNotice;
  bool _pending = false;
  bool _working = false;
  bool _copied = false;
  bool _uwpWorking = false;
  String? _error;
  Map<String, Object?>? _uwpResult;
  List<Map<String, Object?>> _diagnostics = [];
  int _diagnosticGeneration = 0;

  bool get _english => _settings['locale'] == 'en';
  bool get _enabled => !_working && !widget.busy;
  bool get _custom =>
      ('${_settings['runtime_source'] ?? ''}').startsWith('singbox:');
  List<Map<String, Object?>> get _inbounds =>
      _rows(_draft['extra_inbounds'] ?? _settings['extra_inbounds']);

  String _tr(String zh, String en) => _english ? en : zh;
  String _savedText(String key) => _settings[key]?.toString() ?? '';
  Object? _value(String key) =>
      _draft[key] ?? _settings[key] ?? _networkDefaults[key];

  @override
  void didUpdateWidget(covariant NetworkSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.settings, widget.settings)) {
      _accept(widget.settings);
    }
    if (oldWidget.busy && !widget.busy) _schedule();
  }

  void _accept(Map<String, Object?> settings) {
    final wasTun = _settings['tun_enabled'] == true;
    final oldSecret = _settings['clash_api_secret'];
    _settings = settings;
    if (_settings['clash_api_secret'] != oldSecret) _copied = false;
    for (final key in _textFields) {
      final text = _value(key)?.toString() ?? '';
      final controller = _fields[key]!;
      if (controller.text != text) controller.text = text;
    }
    final tun = _settings['tun_enabled'] == true;
    if (tun != wasTun) {
      final generation = ++_diagnosticGeneration;
      if (tun) {
        unawaited(_readDiagnostics(generation));
      } else {
        _diagnostics = [];
      }
    }
  }

  Future<void> _readDiagnostics(int generation) async {
    List<Map<String, Object?>> issues;
    try {
      issues = _rows(responseObject(await widget.request('diagnose_network', {}))['issues']);
    } on Object {
      issues = [];
    }
    if (mounted && generation == _diagnosticGeneration) {
      setState(() => _diagnostics = issues);
    }
  }

  void _onFocusChange(String key) {
    final node = _focusNodes[key];
    if (node != null && !node.hasFocus && _pending && _enabled) {
      _debounce?.cancel();
      unawaited(_applyDraft());
    }
  }

  void _flushOnLeave() {
    if (!_pending || !_enabled || _draft.isEmpty) return;
    _pending = false;
    final submitted = Map<String, Object>.of(_draft);
    try {
      final patch = _buildPatch(submitted);
      if (patch.isNotEmpty) {
        unawaited(widget.onSave(patch, restart: true).catchError((Object _) => _settings));
      }
    } on FormatException {
      // Invalid draft on page exit is discarded rather than throwing in dispose.
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _flushOnLeave();
    _copyNotice?.cancel();
    for (final node in _focusNodes.values) {
      node.dispose();
    }
    for (final controller in _fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _edit(String key, Object value) {
    setState(() {
      _draft[key] = value;
      _pending = true;
    });
    _schedule();
  }

  void _schedule() {
    if (!_pending || !_enabled) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 600), _applyDraft);
  }

  String _duplicate(int port) =>
      _tr('端口 $port 与其他监听端口冲突', 'Port $port conflicts with another listener');

  bool _sameInbounds(Object value) {
    final saved = _rows(_settings['extra_inbounds']);
    final next = _rows(value);
    if (saved.length != next.length) return false;
    for (var i = 0; i < saved.length; i++) {
      if (!mapEquals(saved[i], next[i])) return false;
    }
    return true;
  }

  Map<String, Object?> _buildPatch(Map<String, Object> draft) {
    final patch = <String, Object?>{};
    for (final entry in draft.entries) {
      final key = entry.key;
      if (_custom && _generatedFields.contains(key)) continue;
      final value = switch (key) {
        'mixed_port' || 'api_port' => _parsePort(entry.value as String),
        'probe_url' => (entry.value as String).trim(),
        _ => entry.value,
      };
      if (value == null) {
        throw FormatException(key == 'mixed_port'
            ? _tr('Mixed 入站端口应为 1–65535', 'Mixed inbound port must be 1–65535')
            : _tr('Clash API 端口应为 1–65535', 'Clash API port must be 1–65535'));
      }
      if (key == 'probe_url' && value == '') continue;
      if (key == 'extra_inbounds' && _sameInbounds(value)) continue;
      if (value != (_settings[key] ?? _networkDefaults[key])) {
        patch[key] = value;
      }
    }
    final listenersChanged = patch.containsKey('mixed_port') ||
        patch.containsKey('api_port') || patch.containsKey('extra_inbounds');
    if (!listenersChanged) return patch;

    final mixed = (patch['mixed_port'] ?? _settings['mixed_port']) as int?;
    final api = (patch['api_port'] ?? _settings['api_port']) as int?;
    final seen = <int>{};
    final ports = [mixed, api, ..._inbounds.map((row) => row['port'] as int?)];
    for (final port in ports.whereType<int>()) {
      if (!seen.add(port)) throw FormatException(_duplicate(port));
    }
    return patch;
  }

  Future<void> _applyDraft() async {
    if (!_pending || !_enabled) return;
    _pending = false;
    final submitted = Map<String, Object>.of(_draft);
    late final Map<String, Object?> patch;
    try {
      patch = _buildPatch(submitted);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    if (patch.isEmpty) {
      setState(() {
        _draft.clear();
        _error = null;
        _accept(_settings);
      });
      return;
    }
    await _run(() async {
      final updated = await widget.onSave(patch, restart: true);
      if (!mounted) return;
      setState(() {
        _draft.removeWhere((key, value) => submitted[key] == value);
        _accept(updated);
      });
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (!_enabled) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } on Object catch (error) {
      if (mounted) setState(() => _error = settingsError(error, english: _english));
    } finally {
      if (mounted) {
        setState(() => _working = false);
        _schedule();
      }
    }
  }

  Future<void> _regenerate() {
    final publish = widget.onSettingsChanged;
    return _run(() async {
      final updated = responseObject(await widget.request('regenerate_api_secret', {}));
      publish(updated);
      if (mounted) setState(() => _accept(updated));
    });
  }

  Future<void> _copySecret(String secret) async {
    try {
      await Clipboard.setData(ClipboardData(text: secret));
      if (!mounted || _settings['clash_api_secret'] != secret) return;
      setState(() => _copied = true);
      _copyNotice?.cancel();
      _copyNotice = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copied = false);
      });
    } on Object catch (error) {
      if (mounted) setState(() => _error = settingsError(error, english: _english));
    }
  }

  Future<void> _enableUwp() async {
    if (!_enabled || _uwpWorking) return;
    setState(() {
      _uwpWorking = true;
      _uwpResult = null;
      _error = null;
    });
    try {
      final result = responseObject(await widget.request('enable_uwp_loopback', {}));
      if (mounted) setState(() => _uwpResult = result);
    } on Object catch (error) {
      if (mounted) setState(() => _error = settingsError(error, english: _english));
    } finally {
      if (mounted) setState(() => _uwpWorking = false);
    }
  }

  Future<void> _editInbound(Map<String, Object?>? row) async {
    final id = row?['id'];
    final selected = await showDialog<Map<String, Object?>>(
      context: context,
      builder: (_) => _InboundEditor(
        english: _english,
        row: row,
        portInUse: (port) => [
          _parsePort(_fields['mixed_port']!.text),
          _parsePort(_fields['api_port']!.text),
          for (final other in _inbounds)
            if (other['id'] != id) other['port'],
        ].contains(port),
      ),
    );
    if (selected == null || !mounted || !_enabled) return;
    if (row == null) {
      if (_custom || _inbounds.length >= _maxInbounds) return;
      final random = Random.secure();
      final newId = List.generate(4, (_) => random.nextInt(65536)
          .toRadixString(16).padLeft(4, '0')).join();
      _edit('extra_inbounds', [..._inbounds, {...selected, 'id': 'in-$newId'}]);
    } else {
      _edit('extra_inbounds', [
        for (final old in _inbounds)
          if (old['id'] == id) {...selected, 'id': id} else old,
      ]);
    }
  }

  Widget _field(String key, String label, {bool port = false}) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      key: ValueKey(key),
      controller: _fields[key],
      focusNode: _focusNodes[key],
      enabled: !_custom || !_generatedFields.contains(key),
      readOnly: widget.busy && !_working,
      decoration: InputDecoration(labelText: label, hintText: port ? null : 'https://…'),
      keyboardType: port ? TextInputType.number : TextInputType.url,
      autocorrect: false,
      enableSuggestions: false,
      onChanged: (value) => _edit(key, value),
      onEditingComplete: () {
        _debounce?.cancel();
        unawaited(_applyDraft());
      },
    ),
  );

  Widget _toggle(String key, String label, String hint) => SwitchListTile(
    key: ValueKey(key),
    contentPadding: EdgeInsets.zero,
    title: Text(label),
    subtitle: Text(hint),
    value: _value(key) == true,
    onChanged: _enabled && (!_custom || !_generatedFields.contains(key))
        ? (value) => _edit(key, value)
        : null,
  );

  Widget _select(String key, String label, Map<String, String> values) {
    final value = _value(key);
    return DropdownButtonFormField<String>(
      key: ValueKey((key, value)),
      value: values.containsKey(value) ? value as String : _networkDefaults[key] as String,
      decoration: InputDecoration(labelText: label),
      isExpanded: true,
      items: [
        for (final option in values.entries)
          DropdownMenuItem(value: option.key, child: Text(option.value)),
      ],
      onChanged: _enabled && (!_custom || !_generatedFields.contains(key))
          ? (next) { if (next != null) _edit(key, next); }
          : null,
    );
  }

  Widget _secret() {
    final secret = _settings['clash_api_secret'] as String? ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(_tr('Clash API 密钥', 'Clash API secret')),
        const SizedBox(height: 6),
        if (secret.isNotEmpty)
          SelectableText(secret)
        else
          Text(_tr('尚未生成', 'Not generated')),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              icon: Icon(_copied ? Icons.check : Icons.copy_outlined),
              label: Text(_copied ? _tr('已复制', 'Copied') : _tr('复制', 'Copy')),
              onPressed: secret.isEmpty ? null : () => _copySecret(secret),
            ),
            OutlinedButton.icon(
              key: const ValueKey('regenerate_api_secret'),
              icon: const Icon(Icons.refresh),
              label: Text(_tr('重新生成', 'Regenerate')),
              onPressed: _enabled && !_custom ? _regenerate : null,
            ),
          ],
        ),
        SettingsMessage(_tr(
          '外部工具连接本机管理 API 时需使用 Authorization: Bearer <密钥>。重新生成后会重启运行中的内核。',
          'Local API clients use Authorization: Bearer <secret>. Regenerating restarts the running core.',
        )),
      ],
    );
  }

  Widget _uwp() {
    final result = _uwpResult;
    final packages = result?['packages'];
    final applied = result?['applied'];
    final failed = result?['failed'];
    final detail = result?['error'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(_tr('解除 UWP 回环限制', 'UWP loopback exemption')),
        SettingsMessage(_tr(
          '为当前用户已安装的 UWP 应用添加回环豁免，让应用可以访问本机代理。完成后请重启受影响的应用。',
          'Exempt installed UWP apps for this user so they can access the local proxy. Restart affected apps after completion.',
        )),
        OutlinedButton(
          onPressed: _enabled && !_uwpWorking ? _enableUwp : null,
          child: Text(_uwpWorking ? _tr('处理中…', 'Applying…') : _tr('解除限制', 'Enable exemptions')),
        ),
        if (result != null)
          SettingsMessage(
            packages == 0
                ? _tr('未发现 UWP 应用包', 'No UWP packages found')
                : _tr('已处理 $applied/$packages 个 UWP 包，失败 $failed 个',
                    'Processed $applied/$packages UWP packages, $failed failed'),
            error: failed is int && failed > 0,
          ),
        if (detail != null && detail.isNotEmpty)
          SettingsMessage(detail, error: true),
        const SizedBox(height: 12),
      ],
    );
  }

  Widget _network() => SettingsGroup(
    _tr('端口与网络', 'Ports and network'),
    Icons.settings_ethernet,
    [
      LayoutBuilder(
        builder: (context, constraints) {
          final mixed = _field('mixed_port', _tr('Mixed 入站端口', 'Mixed inbound port'), port: true);
          final api = _field('api_port', _tr('Clash API 端口', 'Clash API port'), port: true);
          return constraints.maxWidth >= 410
              ? Row(children: [
                  Expanded(child: mixed),
                  const SizedBox(width: 12),
                  Expanded(child: api),
                ])
              : Column(children: [mixed, api]);
        },
      ),
      _secret(),
      _toggle('allow_lan', _tr('允许局域网连接', 'Allow LAN connections'),
          _tr('监听 0.0.0.0，允许局域网设备访问代理端口。', 'Listen on 0.0.0.0 so LAN devices can access the proxy port.')),
      const Divider(),
      _uwp(),
      _field('probe_url', _tr('延迟测试 URL', 'Latency test URL')),
      _select('tun_stack', _tr('TUN 协议栈', 'TUN stack'),
          const {'mixed': 'mixed', 'system': 'system', 'gvisor': 'gvisor'}),
      SettingsMessage(_settings['tun_enabled'] == true
          ? _tr('TUN 已启用，可在概览页切换。', 'TUN is enabled. Change it on the dashboard.')
          : _tr('TUN 已停用，可在概览页切换。', 'TUN is disabled. Change it on the dashboard.')),
      _toggle('tun_ipv6_enabled', _tr('TUN 启用 IPv6 地址', 'Enable IPv6 on TUN'),
          _tr('请在节点具备 IPv6 出口时开启。', 'Enable only when your proxy node has an IPv6 exit.')),
      _toggle('block_quic', _tr('拦截 QUIC', 'Block QUIC'),
          _tr('拒绝识别到的 UDP/443 QUIC 流量，使浏览器回退到 TCP。', 'Reject detected UDP/443 QUIC traffic so browsers fall back to TCP.')),
      _toggle('udp_tls_compat', _tr('UDP 节点兼容模式', 'UDP node compatibility'),
          _tr('为 TUIC 补充 h3，并跳过 Hysteria2／TUIC 的证书验证。仅用于可信节点。', 'Add h3 for TUIC and skip certificate verification for Hysteria2/TUIC. Use trusted nodes only.')),
      _toggle('bypass_lan', _tr('绕过本地和局域网', 'Bypass local and LAN addresses'),
          _tr('在规则集之后按内置规则直连本机及局域网地址。', 'Apply built-in direct rules for local and LAN addresses after rule sets.')),
      const SizedBox(height: 8),
      _select('direct_ip_strategy', _tr('直连 IP 策略', 'Direct IP strategy'), {
        'prefer_ipv4': _tr('双栈 · 优先 IPv4', 'Dual stack · prefer IPv4'),
        'ipv4_only': _tr('仅 IPv4', 'IPv4 only'),
        'system': _tr('系统默认', 'System default'),
      }),
      SettingsMessage(_tr('应用于命中直连规则的网站。', 'Applies to sites routed directly.')),
      for (final item in _diagnostics)
        SettingsMessage([item['issue'], item['suggestion']].whereType<String>().join('\n')),
    ],
  );

  Widget _extra() => SettingsGroup(
    _tr('多监听端口', 'Additional listeners'),
    Icons.lan_outlined,
    [
      SettingsMessage(_tr(
        '在生成配置中追加 mixed 或 http 入站。局域网入站监听 0.0.0.0，本机入站监听 127.0.0.1。',
        'Add mixed or HTTP inbounds to the generated configuration. LAN listeners bind to 0.0.0.0 and local listeners to 127.0.0.1.',
      )),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('add_extra_inbound'),
          icon: const Icon(Icons.add),
          label: Text(_tr('新增端口', 'Add listener')),
          onPressed: _enabled && !_custom && _inbounds.length < _maxInbounds
              ? () => _editInbound(null)
              : null,
        ),
      ),
      if (_inbounds.isEmpty)
        SettingsMessage(_tr('暂无额外监听', 'No additional listeners')),
      for (final row in _inbounds)
        ListTile(
          key: ValueKey(row['id']),
          contentPadding: EdgeInsets.zero,
          title: Text('${row['kind'] ?? 'mixed'}'),
          subtitle: Text('${row['allow_lan'] == true ? '0.0.0.0' : '127.0.0.1'}:${row['port']}'),
          trailing: PopupMenuButton<String>(
            tooltip: _tr('端口操作', 'Listener actions'),
            enabled: _enabled,
            itemBuilder: (_) => [
              PopupMenuItem(value: 'edit', child: Text(_tr('编辑', 'Edit'))),
              PopupMenuItem(value: 'delete', child: Text(_tr('删除', 'Delete'))),
            ],
            onSelected: (action) {
              if (!_enabled) return;
              if (action == 'edit') {
                _editInbound(row);
              } else {
                _edit('extra_inbounds', [
                  for (final other in _inbounds)
                    if (other['id'] != row['id']) other,
                ]);
              }
            },
          ),
        ),
    ],
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (_working) const LinearProgressIndicator(),
      if (_error case final error?) SettingsMessage(error, error: true),
      Expanded(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final network = _network();
                final listeners = _extra();
                return constraints.maxWidth >= 840
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: network),
                          const SizedBox(width: 12),
                          Expanded(child: listeners),
                        ],
                      )
                    : Column(
                        children: [
                          network,
                          const SizedBox(height: 12),
                          listeners,
                        ],
                      );
              },
            ),
          ],
        ),
      ),
    ],
  );
}
