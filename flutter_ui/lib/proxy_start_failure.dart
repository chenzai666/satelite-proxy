enum ProxyStartReason { portInUse, invalidConfig, missingBinary, permission }

/// A rejected proxy start. Only [reason] and [port] are safe for notices.
final class ProxyStartFailure implements Exception {
  ProxyStartFailure._(this.reason, this.port, this.localDetail);

  factory ProxyStartFailure.fromReply(String reply) {
    final prefix = String.fromCharCodes(reply.runes.take(_detailLimit - 2));
    final truncated = prefix.length < reply.length;
    final text = prefix.replaceAll('\r\n', '\n').replaceAll(_controls, '');
    final lower = text.toLowerCase();
    final localizedPort = _occupiedPort.firstMatch(text);
    final bindError = _bindConflict.firstMatch(lower);
    final listenPort = _listenPort.firstMatch(bindError?.group(0) ?? '');
    final port = int.tryParse(localizedPort?.group(1) ?? listenPort?.group(1) ?? '');
    final reason = switch (lower) {
      _ when localizedPort != null || bindError != null => ProxyStartReason.portInUse,
      _ when _missingBinary.hasMatch(lower) => ProxyStartReason.missingBinary,
      _ when _permissionDenied.hasMatch(lower) => ProxyStartReason.permission,
      _ when _invalidConfig.hasMatch(lower) => ProxyStartReason.invalidConfig,
      _ => null,
    };

    final lines = text.split('\n');
    if (truncated) lines.removeLast();
    final detail = lines
        .map((line) => _sensitive.hasMatch(line) ? '…' : line)
        .join('\n')
        .trim();
    return ProxyStartFailure._(
      reason,
      port != null && port > 0 && port <= 65535 ? port : null,
      truncated ? (detail.isEmpty ? '…' : '$detail\n…') : detail,
    );
  }

  static const _detailLimit = 4096;
  static final _occupiedPort = RegExp(
    r'端口[ \t]+(?:\S+:)?(\d{1,5})[ \t]*(?:已被(?:其他程序)?|仍被)占用',
  );
  static final _bindConflict = RegExp(
    r'^.*(?:address already in use|only one usage of each socket address|'
    r'每个套接字地址|wsaeaddrinuse|os error 10048)',
    multiLine: true,
  );
  static final _listenPort = RegExp(r'\blisten (?:tcp|udp)[46]? \S*:(\d{1,5})\b');
  static final _missingBinary = RegExp(
    r'binary not found|副进程已启用但未找到|'
    r'(?:check spawn|spawn (?:sing-box|xray|mihomo)) failed: [^\n]*\bos error 2\b',
  );
  static final _permissionDenied = RegExp(
    r'permission denied|access is denied|operation not permitted|'
    r'requires elevation|0x00000005|os error (?:5|740|1223)\b|拒绝访问|需要管理员权限',
  );
  static final _invalidConfig = RegExp(
    r'\bconfig error:|\b(?:sing-box|mihomo|xray) check failed \(|'
    r'\b(?:parse|load|decode|validate) config\b|selected custom config profile was not found|'
    r'配置校验失败|配置验证失败|配置无效',
  );
  static final _controls = RegExp(
    r'\x1b\[[0-?]*[ -/]*[@-~]|[\x00-\x08\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
  );
  static final _sensitive = RegExp(
    r'://|\bbearer[ \t]+\S+|\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b|'
    r'\b(?:[\w-]+[-_])?(?:pass(?:word|wd|phrase)?|secret|token|credentials?|user(?:name)?|'
    r'''auth(?:orization)?|(?:api|private|pre[-_ ]?shared)[-_ ]?key|psk|uuid)["']?\s*[:=]''',
    caseSensitive: false,
  );

  final ProxyStartReason? reason;
  final int? port;
  final String localDetail;

  @override
  String toString() => 'Proxy start rejected';
}
