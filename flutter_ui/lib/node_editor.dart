import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'backend.dart';
import 'node_editor_draft.dart';

enum NodeEditorMethod {
  load('node_editor_get'),
  add('node_editor_add'),
  update('node_editor_update');

  const NodeEditorMethod(this.wireName);
  final String wireName;
}

typedef NodeEditorRequest = Future<Object?> Function(
  NodeEditorMethod method,
  Map<String, Object?> params,
);

enum NodeEditorResult { added, addedDisabled, deleted }

Future<NodeEditorResult?> showNodeEditor(
  BuildContext context, {
  required NodeEditorRequest request,
  required bool Function() canWrite,
  Map<String, Object?> settings = const {},
  String? nodeId,
  String? nodeName,
  String? subscription,
  Future<bool> Function()? onDelete,
}) => showDialog<NodeEditorResult>(
  context: context,
  barrierDismissible: false,
  builder: (context) => _NodeEditor(
    request: request,
    canWrite: canWrite,
    settings: settings,
    nodeId: nodeId,
    nodeName: nodeName,
    subscription: subscription,
    onDelete: onDelete,
  ),
);

enum EffectiveCoreSource { nodeOverride, sidecarDelegation, protocolDefault, mainCore }

@immutable
final class ResolvedNodeCore {
  const ResolvedNodeCore(this.coreKey, this.source);

  final String coreKey;
  final EffectiveCoreSource source;

  String get displayName => coreDisplayName(coreKey);

  @override
  bool operator ==(Object other) =>
      other is ResolvedNodeCore && other.coreKey == coreKey && other.source == source;

  @override
  int get hashCode => Object.hash(coreKey, source);
}

String coreDisplayName(String key) => switch (key) {
  'xray' => 'Xray',
  'singbox' => 'sing-box',
  'mihomo' => 'Mihomo',
  _ => key,
};

String? _normalizeCoreKey(Object? raw) => switch (raw) {
  'singbox' || 'xray' || 'mihomo' => raw as String,
  _ => null,
};

String? _matchProtocolCore(Object? rows, String? protocol) {
  if (rows is! List || protocol == null || protocol.isEmpty) return null;
  for (final row in rows) {
    if (row is! Map) continue;
    final rowProto = row['protocol'];
    final core = _normalizeCoreKey(row['core']);
    if (rowProto is String &&
        rowProto.trim().toLowerCase() == protocol &&
        core != null) {
      return core;
    }
  }
  return null;
}

/// Resolves the effective core for a protocol when the node uses `auto`,
/// matching Rust `core_selection.rs` precedence.
ResolvedNodeCore? resolveProtocolDefaultCore(
  String? protocol,
  Map<String, Object?> settings,
) {
  if (settings.isEmpty) return null;
  final proto = protocol?.trim().toLowerCase();
  final mainCore = _normalizeCoreKey(settings['core_type']);
  if (settings['multi_core_enabled'] == true &&
      (mainCore == null || mainCore == 'singbox')) {
    final delegated = _matchProtocolCore(settings['protocol_cores'], proto);
    if (delegated != null) {
      return ResolvedNodeCore(delegated, EffectiveCoreSource.sidecarDelegation);
    }
  }
  final protocolDefault = _matchProtocolCore(settings['protocol_core_defaults'], proto);
  if (protocolDefault != null) {
    return ResolvedNodeCore(protocolDefault, EffectiveCoreSource.protocolDefault);
  }
  final fallback = _normalizeCoreKey(settings['preferred_core_type']) ?? mainCore;
  if (fallback == null) return null;
  if (fallback == 'xray' &&
      const {'hysteria2', 'tuic', 'anytls'}.contains(proto)) {
    return const ResolvedNodeCore('singbox', EffectiveCoreSource.mainCore);
  }
  return ResolvedNodeCore(fallback, EffectiveCoreSource.mainCore);
}

/// Resolves the effective core for a specific node, checking `node_core_overrides`
/// before falling back to protocol defaults and main core.
ResolvedNodeCore? resolveEffectiveNodeCore({
  required String nodeId,
  required String? protocol,
  required Map<String, Object?> settings,
}) {
  final overrides = settings['node_core_overrides'];
  if (overrides is Map) {
    final pinned = _normalizeCoreKey(overrides[nodeId]);
    if (pinned != null) {
      return ResolvedNodeCore(pinned, EffectiveCoreSource.nodeOverride);
    }
  }
  return resolveProtocolDefaultCore(protocol, settings);
}

String formatFollowProtocolCoreLabel(ResolvedNodeCore? resolved) => switch (resolved) {
  null => '跟随协议默认',
  ResolvedNodeCore(:final displayName, source: EffectiveCoreSource.sidecarDelegation) =>
    '跟随协议默认（副内核委托：$displayName）',
  ResolvedNodeCore(:final displayName, source: EffectiveCoreSource.protocolDefault) =>
    '跟随协议默认（协议指定：$displayName）',
  ResolvedNodeCore(:final displayName, source: EffectiveCoreSource.mainCore) =>
    '跟随协议默认（主内核：$displayName）',
  ResolvedNodeCore(:final displayName, source: EffectiveCoreSource.nodeOverride) =>
    '跟随协议默认（$displayName）',
};

const _ssMethods = {
  'aes-128-gcm': 'aes-128-gcm',
  'aes-256-gcm': 'aes-256-gcm',
  'chacha20-ietf-poly1305': 'chacha20-ietf-poly1305',
  '2022-blake3-aes-128-gcm': '2022-blake3-aes-128-gcm',
  '2022-blake3-aes-256-gcm': '2022-blake3-aes-256-gcm',
  '2022-blake3-chacha20-poly1305': '2022-blake3-chacha20-poly1305',
  'none': 'none',
};

const _vmessSecurity = {
  'auto': 'auto',
  'aes-128-gcm': 'aes-128-gcm',
  'chacha20-poly1305': 'chacha20-poly1305',
  'none': 'none',
};

const _fingerprints = {
  '': '默认',
  'chrome': 'chrome',
  'firefox': 'firefox',
  'safari': 'safari',
  'ios': 'ios',
  'android': 'android',
  'edge': 'edge',
  'random': 'random',
};

const _rejections = {
  'busy': '内核正在切换，请稍后重试。',
  'invalid_request': '节点请求格式无效，请检查数字范围后重试。',
  'missing_node': '节点或所属订阅已不存在，请刷新节点列表。',
  'read_only': '自写配置节点为只读。',
  'raw_node': '原文透传节点请在原始配置中编辑。',
  'incompatible_core': '当前内核与节点的协议或参数不兼容，请更换内核或选择跟随协议默认。',
  'invalid_sudoku': '请检查 SudoKu JSON 的字段、取值和类型。',
  'invalid_plugin': '请检查 ShadowTLS 插件参数、主机、密码和版本。',
  'invalid_draft': '节点参数无效，请检查当前协议所需字段。',
  'storage_error': '节点操作未完成，请检查本地存储后重试。',
};

class _NodeEditor extends StatefulWidget {
  const _NodeEditor({
    required this.request,
    required this.canWrite,
    this.settings = const {},
    this.nodeId,
    this.nodeName,
    this.subscription,
    this.onDelete,
  });

  final NodeEditorRequest request;
  final bool Function() canWrite;
  final Map<String, Object?> settings;
  final String? nodeId;
  final String? nodeName;
  final String? subscription;
  final Future<bool> Function()? onDelete;

  @override
  State<_NodeEditor> createState() => _NodeEditorState();
}

class _NodeEditorState extends State<_NodeEditor> {
  final _name = TextEditingController();
  final _uuid = TextEditingController();
  NodeEditorDraft? _draft;
  Map<String, Object?> _baseline = const {};
  Map<String, String> _errors = const {};
  final Set<String> _obscuredFields = {};
  bool _loading = false;
  bool _saving = false;
  bool _confirming = false;
  bool _submitted = false;
  bool _saved = false;
  String? _error;

  bool get _adding => widget.nodeId == null;
  bool get _busy => _loading || _saving || _confirming;
  bool get _dirty => _draft != null &&
      !mapEquals(_baseline, _draft!.toWire(trimName: false));

  @override
  void initState() {
    super.initState();
    if (_adding) {
      _acceptDraft(NodeEditorDraft.empty());
    } else {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _uuid.dispose();
    super.dispose();
  }

  void _acceptDraft(NodeEditorDraft draft) {
    _draft = draft;
    _baseline = draft.toWire(trimName: false);
    _name.text = draft.text('name');
    _uuid.text = draft.text('uuid');
  }

  Future<Map<String, Object?>?> _request(
    NodeEditorMethod method,
    Map<String, Object?> params,
  ) async {
    final reply = responseObject(await widget.request(method, params));
    if (reply['ok'] == true) return responseObject(reply['value']);
    if (reply['ok'] != false) throw BackendFailure.reply;
    if (mounted) {
      setState(() {
        _error = _rejections[reply['code']] ?? '节点操作未完成，请重试。';
      });
    }
    return null;
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final value = await _request(NodeEditorMethod.load, {'id': widget.nodeId});
      if (mounted && value != null) {
        if (!nodeProtocols.containsKey(value['protocol']) ||
            value['name'] is! String || value['server'] is! String ||
            value['port'] is! int) {
          throw BackendFailure.reply;
        }
        setState(() => _acceptDraft(NodeEditorDraft.fromWire(value)));
      }
    } on BackendFailure {
      if (mounted) setState(() => _error = '无法读取节点草稿，请重试。');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _change(VoidCallback change) {
    setState(() {
      change();
      _saved = false;
      _error = null;
      if (_submitted) _errors = _draft!.validate();
    });
  }

  Future<void> _save() async {
    final draft = _draft;
    if (_busy || draft == null || (!_adding && !_dirty)) return;
    if (!widget.canWrite()) {
      setState(() => _error = '当前无法修改节点，请检查配置来源和内核状态。');
      return;
    }
    setState(() {
      _submitted = true;
      _errors = draft.validate();
      _error = null;
      _saved = false;
    });
    if (_errors.isNotEmpty) {
      setState(() => _error = '请填写当前协议所需的节点信息。');
      return;
    }
    final payload = draft.toWire();
    setState(() => _saving = true);
    try {
      final result = await _request(
        _adding ? NodeEditorMethod.add : NodeEditorMethod.update,
        {if (!_adding) 'id': widget.nodeId, 'draft': payload},
      );
      if (!mounted || result == null) return;
      if (_adding) {
        final enabled = result['enabled'];
        if (enabled is! bool) throw BackendFailure.reply;
        Navigator.of(context).pop(
          enabled ? NodeEditorResult.added : NodeEditorResult.addedDisabled,
        );
      } else {
        setState(() {
          draft.set('name', payload['name']);
          if (_name.text != payload['name']) _name.text = draft.text('name');
          _baseline = draft.toWire(trimName: false);
          _saved = true;
        });
      }
    } on BackendFailure {
      if (mounted) setState(() => _error = '未收到保存结果，请刷新节点列表核对。');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<bool> _confirm(String title, String message, String action) async {
    setState(() => _confirming = true);
    try {
      return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) == true;
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _close() async {
    if (_busy) return;
    if (_dirty &&
        !await _confirm('放弃修改', '要放弃当前节点尚未保存的修改吗？', '放弃')) {
      return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _delete() async {
    final delete = widget.onDelete;
    if (_busy || delete == null) return;
    final name = _baseline['name'] ?? widget.nodeName ?? '此节点';
    final confirmed = await _confirm(
      '删除节点',
      '确定从此订阅中删除“$name”吗？这是本地删除。如果订阅源仍包含该节点，刷新订阅后节点会重新出现。',
      '删除',
    );
    if (!mounted || !confirmed) return;
    if (!widget.canWrite()) {
      setState(() => _error = '当前无法删除节点，请检查配置来源和内核状态。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (await delete()) {
        if (mounted) Navigator.of(context).pop(NodeEditorResult.deleted);
      } else if (mounted) {
        setState(() => _error = '删除操作未完成，请刷新节点列表核对。');
      }
    } on BackendFailure {
      if (mounted) setState(() => _error = '删除操作未完成，请刷新节点列表核对。');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _text(
    String key,
    String label, {
    String? hint,
    String fallback = '',
    bool numeric = false,
    bool secret = false,
    int lines = 1,
    TextEditingController? controller,
    ValueChanged<String>? onChanged,
  }) {
    final obscure = secret && _obscuredFields.contains(key);
    return TextFormField(
      key: ValueKey('node-editor-${_draft!.protocol}-$key'),
      controller: controller,
      initialValue: controller == null ? _draft!.text(key, fallback) : null,
      enabled: !_busy,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      obscureText: obscure,
      maxLines: lines,
      keyboardType: numeric ? TextInputType.number : null,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        errorText: _errors[key],
        errorMaxLines: 2,
        suffixIcon: !secret
            ? null
            : IconButton(
                key: ValueKey('node-editor-toggle-$key'),
                tooltip: obscure ? '显示$label' : '隐藏$label',
                onPressed: () => setState(() {
                  if (!_obscuredFields.remove(key)) {
                    _obscuredFields.add(key);
                  }
                }),
                icon: Icon(
                  obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                  size: 18,
                ),
              ),
      ),
      onChanged: (value) => _change(() {
        if (onChanged == null) {
          _draft!.set(key, value);
        } else {
          onChanged(value);
        }
      }),
    );
  }

  Widget _select(
    String key,
    String label,
    Map<String, String> options, {
    required String fallback,
    ValueChanged<String>? onChanged,
  }) {
    final value = _draft!.text(key, fallback);
    return InputDecorator(
      decoration: InputDecoration(labelText: label, errorText: _errors[key]),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: ValueKey('node-editor-select-$key'),
          value: value,
          isDense: true,
          isExpanded: true,
          items: [
            for (final entry in options.entries)
              DropdownMenuItem(
                value: entry.key,
                child: Text(entry.value, overflow: TextOverflow.ellipsis),
              ),
            if (!options.containsKey(value))
              DropdownMenuItem(
                value: value,
                child: Text(value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _busy ? null : (next) {
            if (next != null) {
              _change(() {
                if (onChanged == null) {
                  _draft!.set(key, next);
                } else {
                  onChanged(next);
                }
              });
            }
          },
        ),
      ),
    );
  }

  Widget _toggle(String key, String label, {String? description}) => SwitchListTile(
    key: ValueKey('node-editor-switch-$key'),
    contentPadding: EdgeInsets.zero,
    title: Text(label),
    subtitle: description == null ? null : Text(description),
    value: _draft!.checked(key),
    onChanged: _busy ? null : (value) => _change(() => _draft!.set(key, value)),
  );

  void _generateUuid() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final uuid = [
      hex.substring(0, 8),
      hex.substring(8, 12),
      hex.substring(12, 16),
      hex.substring(16, 20),
      hex.substring(20),
    ].join('-');
    _change(() {
      _uuid.text = uuid;
      _draft!.set('uuid', uuid);
    });
  }

  List<Widget> _protocolFields(NodeEditorDraft draft) => switch (draft.protocol) {
    'shadowsocks' => [
      _select('method', '加密方式', _ssMethods, fallback: 'aes-256-gcm'),
      _text('password', '密码', secret: true),
      _text('plugin', '插件'),
      _text('pluginOpts', '插件参数'),
    ],
    'vless' => [_text('flow', 'Flow', hint: 'xtls-rprx-vision')],
    'vmess' => [
      _select('security', '加密方式', _vmessSecurity, fallback: 'auto'),
      _text('alterId', 'alterId', fallback: '0', numeric: true),
    ],
    'trojan' || 'anytls' => [_text('password', '密码', secret: true)],
    'hysteria2' || 'hysteria' => [
      _text('password', draft.protocol == 'hysteria' ? 'Auth' : '密码', secret: true),
      _text('upMbps', '上传带宽（Mbps）', numeric: true),
      _text('downMbps', '下载带宽（Mbps）', numeric: true),
      if (draft.protocol == 'hysteria2') ...[
        _text('obfs', '混淆类型', hint: 'salamander'),
        _text('obfsPassword', '混淆密码', secret: true),
      ],
    ],
    'tuic' => [
      _text('password', '密码', secret: true),
      _text('congestionControl', '拥塞控制', hint: 'bbr / cubic'),
      _text('udpRelayMode', 'UDP 转发模式', hint: 'native / quic'),
    ],
    'socks5' || 'http' || 'naive' => [
      _text('username', '用户名'),
      _text('password', '密码', secret: true),
    ],
    'snell' => [
      _text('psk', 'PSK', fallback: draft.text('password'), secret: true,
        onChanged: (value) {
          draft.set('psk', value);
          draft.set('password', value);
        }),
      _select('version', '版本', const {'4': '4', '6': '6'}, fallback: '4',
        onChanged: (value) => draft.set('version', int.parse(value))),
      _text('obfs', 'Obfs', hint: 'http / none'),
    ],
    'sudoku' => [
      _text('password', 'SudoKu 密钥', secret: true),
      _text('sudokuOptionsJson', 'SudoKu 选项（JSON）', lines: 4,
        hint: '{"aead-method":"chacha20-poly1305","table-type":"prefer_ascii"}'),
    ],
    'masque' => [
      _text('privateKey', '私钥', lines: 3),
      _text('publicKey', '公钥', lines: 3),
      _text('ip', '本地 IPv4'),
      _text('ipv6', '本地 IPv6'),
      _select('network', '模式', masqueTransports, fallback: 'quic'),
      _text('mtu', 'MTU', numeric: true),
      _text('sni', 'SNI'),
      _toggle('insecure', '跳过证书验证'),
    ],
    'ssh' => [
      _text('user', 'SSH 用户', hint: 'root', fallback: draft.text('username')),
      _text('password', '密码', secret: true),
      _text('privateKey', '私钥', lines: 3),
    ],
    'wireguard' => [
      _text('localAddress', '本地地址', hint: '10.0.0.2/32'),
      _text('privateKey', '私钥', secret: true),
      _text('peerPublicKey', '对端公钥'),
    ],
    'shadowtls' => [
      _select('version', '版本', const {'1': '1', '2': '2', '3': '3'}, fallback: '3',
        onChanged: (value) => draft.set('version', int.parse(value))),
      _text('password', '密码', secret: true),
    ],
    'tor' => [_text('executablePath', 'Tor 可执行文件路径')],
    _ => [],
  };

  List<Widget> _fields(NodeEditorDraft draft) {
    final followLabel = formatFollowProtocolCoreLabel(
      resolveProtocolDefaultCore(draft.protocol, widget.settings),
    );
    final coreOptions = {
      'auto': followLabel,
      'xray': 'Xray',
      'singbox': 'sing-box',
      'mihomo': 'Mihomo',
    };
    return [
      _text('name', '节点名称', controller: _name),
      _select('protocol', '协议', nodeProtocols, fallback: 'vless',
        onChanged: draft.setProtocol),
      _select('preferredCore', '优先内核', coreOptions, fallback: 'auto'),
    if (draft.needsServer) ...[
      _text('server', '服务器地址', hint: 'example.com'),
      _text('port', '端口', numeric: true),
    ],
    if (draft.hasUuid)
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: _text('uuid', 'UUID', controller: _uuid)),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: _busy ? null : _generateUuid,
            child: const Text('生成 UUID'),
          ),
        ],
      ),
    ..._protocolFields(draft),
    if (draft.hasTls) ...[
      _toggle('tls', 'TLS', description: '使用 TLS 加密连接'),
      if (draft.checked('tls')) ...[
        _text('sni', 'SNI'),
        _select('fingerprint', '客户端指纹', _fingerprints, fallback: '',
          onChanged: (value) => draft.set('fingerprint', value.isEmpty ? null : value)),
        _toggle('insecure', '跳过证书验证'),
        if (draft.protocol == 'vless' || draft.protocol == 'vmess') ...[
          _text('realityPublicKey', 'Reality 公钥'),
          _text('realityShortId', 'Reality Short ID'),
        ],
      ],
    ],
    if (draft.hasTransport) ...[
      _select('network', '传输方式', nodeTransports, fallback: 'tcp'),
      if (const {'ws', 'http', 'httpupgrade', 'xhttp'}.contains(draft.text('network'))) ...[
        _text('path', '路径', hint: '/path'),
        _text('host', 'Host'),
      ],
      if (draft.text('network') == 'grpc') _text('serviceName', 'Service Name'),
    ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final draft = _draft;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_close());
      },
      child: AlertDialog(
        title: Text(_adding ? '添加单节点' : '编辑节点'),
        content: SizedBox(
          width: 480,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.subscription case final subscription?)
                Text(subscription, style: Theme.of(context).textTheme.titleSmall),
              if (!_adding && draft != null)
                const Text('修改保存在本地，订阅刷新后仍会应用到对应的源节点。'),
              if (_loading) const LinearProgressIndicator(),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                ),
              if (_saved)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Semantics(liveRegion: true, child: const Text('节点已保存。')),
                ),
              if (draft == null && !_loading)
                TextButton(onPressed: _load, child: const Text('重新读取')),
              if (draft != null)
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final field in _fields(draft))
                          Padding(padding: const EdgeInsets.only(top: 10), child: field),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          if (!_adding && draft != null && widget.onDelete != null)
            TextButton(
              style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
              onPressed: _busy ? null : _delete,
              child: const Text('删除节点'),
            ),
          TextButton(
            onPressed: _busy ? null : _close,
            child: Text(_adding ? '取消' : '关闭'),
          ),
          FilledButton(
            onPressed: _busy || draft == null || (!_adding && !_dirty) ? null : _save,
            child: Text(_saving ? '正在处理…' : _adding ? '添加' : '保存'),
          ),
        ],
      ),
    );
  }
}
