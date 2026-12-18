import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/proxy_start_failure.dart';

void main() {
  test('reports the port from preflight and native bind errors', () {
    for (final reply in [
      'core error: 端口 26487 已被占用',
      'core error: SOCKS 端口 127.0.0.1:26487 已被其他程序占用',
      'core error: core stopped early\n'
          'FATAL listen tcp 127.0.0.1:26487: bind: '
          'Only one usage of each socket address is normally permitted.',
    ]) {
      final failure = ProxyStartFailure.fromReply(reply);
      expect(failure.reason, ProxyStartReason.portInUse);
      expect(failure.port, 26487);
    }
    final noPort = ProxyStartFailure.fromReply('core error: os error 10048');
    expect(noPort.reason, ProxyStartReason.portInUse);
    expect(noPort.port, isNull);
  });

  test('classifies known core errors and leaves unknown errors for fallback', () {
    final examples = {
      'core error: sing-box check failed (exit code: 1)': ProxyStartReason.invalidConfig,
      'config error: invalid JSON': ProxyStartReason.invalidConfig,
      'core error: Xray binary not found': ProxyStartReason.missingBinary,
      'core error: check spawn failed: file not found (os error 2)': ProxyStartReason.missingBinary,
      'core error: configure tun interface: Access is denied.': ProxyStartReason.permission,
      'core error: mixed listener did not become ready': null,
    };
    for (final entry in examples.entries) {
      expect(ProxyStartFailure.fromReply(entry.key).reason, entry.value);
    }
    expect(ProxyStartFailure.fromReply('  ').localDetail, isEmpty);
  });

  test('bounds local detail and hides common credentials and control characters', () {
    final failure = ProxyStartFailure.fromReply(
      '\x1b[31mcore error: startup failed\x1b[0m\r\n'
      'subscription: https://example.test/private-feed\n'
      'api_' 'key: ' 'example-value\n'
      'access_' 'token=' 'example-value\n'
      'node 12345678-abcd-1234-abcd-1234567890ab\n'
      '${List.filled(500, 'diagnostic line\n').join()}',
    );
    expect(failure.localDetail, startsWith('core error: startup failed\n…\n…\n…\n…'));
    expect(failure.localDetail, isNot(contains('example')));
    expect(failure.localDetail, isNot(contains('12345678')));
    expect(failure.localDetail, isNot(contains('\x1b')));
    expect(failure.localDetail.length, lessThanOrEqualTo(4096));
    expect(failure.localDetail, endsWith('\n…'));
    expect(failure.toString(), 'Proxy start rejected');
  });
}
