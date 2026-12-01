import 'dart:convert';

const nodeProtocols = {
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
  'masque': 'MASQUE（仅 Mihomo）',
  'sudoku': 'SudoKu（仅 Mihomo）',
  'hysteria': 'Hysteria',
  'ssh': 'SSH',
  'wireguard': 'WireGuard',
  'shadowtls': 'ShadowTLS',
  'naive': 'Naive',
  'tor': 'Tor',
};

const nodeTransports = {
  'tcp': 'TCP',
  'ws': 'WebSocket',
  'grpc': 'gRPC',
  'http': 'HTTP',
  'httpupgrade': 'HTTPUpgrade',
  'xhttp': 'XHTTP（仅 Xray）',
};

const masqueTransports = {
  'quic': 'QUIC (H3)',
  'h2': 'H2',
  'h3-l4proxy': 'H3 L4 Proxy',
};

const _tlsProtocols = {
  'vless', 'vmess', 'trojan', 'hysteria2', 'tuic', 'http', 'hysteria',
  'anytls', 'shadowtls', 'naive', 'socks5',
};

const _defaultTlsProtocols = {
  'vless', 'trojan', 'hysteria2', 'tuic', 'anytls', 'hysteria', 'shadowtls',
  'naive', 'masque',
};

const _transportProtocols = {'vless', 'vmess', 'trojan', 'shadowsocks'};
const _uuidProtocols = {'vless', 'vmess', 'tuic'};

// Keep the complete Rust draft. The formal editor exposes only a subset of
// it, so hidden fields such as xhttpExtra, alpn and udp must survive an edit.
final class NodeEditorDraft {
  NodeEditorDraft.fromWire(Map<String, Object?> fields)
    : _fields = Map.of(fields);

  NodeEditorDraft.empty()
    : _fields = {
        'protocol': 'vless',
        'server': '',
        'port': 443,
        'tls': true,
        'network': 'tcp',
        'packetEncoding': 'xudp',
        'method': 'aes-256-gcm',
        'security': 'auto',
        'version': 4,
      };

  final Map<String, Object?> _fields;

  String get protocol => text('protocol');
  bool get needsServer => protocol != 'tor';
  bool get hasTls => _tlsProtocols.contains(protocol);
  bool get hasTransport => _transportProtocols.contains(protocol);
  bool get hasUuid => _uuidProtocols.contains(protocol);
  bool checked(String key) => _fields[key] == true;
  String text(String key, [String fallback = '']) =>
      _fields[key]?.toString() ?? fallback;

  void set(String key, Object? value) => _fields[key] = value;

  void setProtocol(String value) {
    final previous = protocol;
    _fields['protocol'] = value;
    _fields['tls'] = _defaultTlsProtocols.contains(value);
    if ((int.tryParse(text('port')) ?? 0) == 0) {
      _fields['port'] = switch (value) {
        'shadowsocks' => 8388,
        'socks5' => 1080,
        _ => 443,
      };
    }
    if (value == 'snell' && !{'4', '6'}.contains(text('version'))) {
      _fields['version'] = 4;
    }
    if (value == 'shadowtls' && !{'1', '2', '3'}.contains(text('version'))) {
      _fields['version'] = 3;
    }
    if (value == 'masque' && !masqueTransports.containsKey(text('network'))) {
      _fields['network'] = 'quic';
    }
    if (previous == 'masque' && hasTransport &&
        !nodeTransports.containsKey(text('network'))) {
      _fields['network'] = 'tcp';
    }
  }

  // Visible controls hold unparsed numeric input until validation succeeds.
  static const _unsigned = {
    'port': 65535,
    'alterId': 65535,
    'upMbps': 4294967295,
    'downMbps': 4294967295,
    'mtu': 4294967295,
  };

  bool _showsNumber(String key) => switch (key) {
    'port' => needsServer,
    'alterId' => protocol == 'vmess',
    'upMbps' || 'downMbps' => protocol == 'hysteria2' || protocol == 'hysteria',
    'mtu' => protocol == 'masque',
    _ => false,
  };

  Map<String, Object?> toWire({bool trimName = true}) {
    final result = Map<String, Object?>.of(_fields);
    for (final entry in _unsigned.entries) {
      final key = entry.key;
      final raw = result[key];
      if (raw is String) {
        final value = int.tryParse(raw.trim(), radix: 10);
        if (value != null && value >= 0 && value <= entry.value) {
          result[key] = value;
        } else if (!_showsNumber(key) || raw.trim().isEmpty) {
          result[key] = key == 'port' ? 0 : null;
        }
      }
    }
    if (trimName) result['name'] = text('name').trim();
    return result;
  }

  Map<String, String> validate() {
    final errors = <String, String>{};
    bool filled(String key) => text(key).trim().isNotEmpty;
    void require(String key, String message) {
      if (!filled(key)) errors[key] = message;
    }

    require('name', '请输入节点名称。');
    if (!nodeProtocols.containsKey(protocol)) {
      errors['protocol'] = '此协议暂不支持表单编辑。';
    }
    if (needsServer) require('server', '请输入服务器地址。');
    for (final entry in _unsigned.entries) {
      final key = entry.key;
      if (!_showsNumber(key)) continue;
      final minimum = key == 'port' ? 1 : 0;
      final raw = text(key).trim();
      if (raw.isEmpty && minimum == 0) continue;
      final value = int.tryParse(raw, radix: 10);
      if (value == null || value < minimum || value > entry.value) {
        errors[key] = '请输入 $minimum 至 ${entry.value} 之间的整数。';
      }
    }
    if (hasUuid) require('uuid', '请输入或生成 UUID。');
    switch (protocol) {
      case 'shadowsocks' || 'trojan' || 'hysteria2' || 'anytls':
        require('password', '请输入密码。');
      case 'hysteria':
        require('password', '请输入 Auth。');
      case 'sudoku':
        require('password', '请输入 SudoKu 密钥。');
        if (filled('sudokuOptionsJson')) {
          try {
            if (jsonDecode(text('sudokuOptionsJson')) is! Map<String, dynamic>) {
              errors['sudokuOptionsJson'] = 'SudoKu 选项必须是 JSON 对象。';
            }
          } on FormatException {
            errors['sudokuOptionsJson'] = '请输入有效的 JSON 对象。';
          }
        }
      case 'naive':
        require('username', '请输入用户名。');
        require('password', '请输入密码。');
      case 'ssh':
        if (!filled('password') && !filled('privateKey')) {
          errors['privateKey'] = '请输入 SSH 密码或私钥。';
        }
      case 'tor':
        require('executablePath', '请输入 Tor 可执行文件路径。');
      case 'wireguard':
        require('localAddress', '请输入本地地址。');
        require('privateKey', '请输入私钥。');
        require('peerPublicKey', '请输入对端公钥。');
      case 'snell':
        if (text('psk', text('password')).trim().isEmpty) {
          errors['psk'] = '请输入 PSK。';
        }
      case 'masque':
        require('privateKey', '请输入私钥。');
        require('publicKey', '请输入公钥。');
    }
    return errors;
  }
}
