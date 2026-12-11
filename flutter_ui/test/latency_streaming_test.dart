import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/dashboard.dart';
import 'package:satelite_flutter/dashboard_data.dart';
import 'package:satelite_flutter/nodes.dart';
import 'package:satelite_flutter/preview_controller.dart';

ProxyNode _node(
  String id,
  String name, {
  int? latency,
  int? latencyAt,
  String? latencyMethod,
  String? latencyError,
}) => ProxyNode.fromJson({
  'id': id,
  'name': name,
  'protocol': 'vless',
  'subscription_id': 'sub-1',
  'subscription_name': 'Alpha',
  if (latency != null) 'latency_ms': latency,
  if (latencyAt != null) 'latency_at': latencyAt,
  if (latencyMethod != null) 'latency_method': latencyMethod,
  if (latencyError != null) 'latency_error': latencyError,
  'favorite': false,
});

void main() {
  test('mergeLatencyReading protects real latency from TCP/reachability and stale results', () {
    const realOk = LatencyReading(
      milliseconds: 95,
      testedAt: 200,
      method: 'clash_api',
    );
    const tcpOk = LatencyReading(
      milliseconds: 22,
      testedAt: 250,
      method: 'tcp',
    );
    const legacyUnsupported = LatencyReading(
      testedAt: 250,
      method: 'unsupported',
      errorCode: 'QUIC-only protocol: no TCP port to ping — use the real-latency test with the core running',
    );
    final keptAfterTcp = mergeLatencyReading(realOk, tcpOk);
    expect(keptAfterTcp.milliseconds, 95);
    expect(keptAfterTcp.method, 'clash_api');

    final keptAfterLegacy = mergeLatencyReading(realOk, legacyUnsupported);
    expect(keptAfterLegacy.milliseconds, 95);

    const newerFail = LatencyReading(
      testedAt: 300,
      method: 'clash_api',
      errorCode: 'timeout: deadline elapsed',
    );
    final overwrittenByNewerReal = mergeLatencyReading(realOk, newerFail);
    expect(overwrittenByNewerReal.milliseconds, isNull);
    expect(overwrittenByNewerReal.hasError, isTrue);
    expect(overwrittenByNewerReal.failureKind, 'timeout');

    const olderSuccess = LatencyReading(
      milliseconds: 50,
      testedAt: 150,
      method: 'singbox_http',
    );
    final ignoredOlder = mergeLatencyReading(overwrittenByNewerReal, olderSuccess);
    expect(ignoredOlder.testedAt, 300);
    expect(ignoredOlder.hasError, isTrue);
  });

  test('readingFromProxyNode restores persisted latency and error states across restarts', () {
    final controller = PreviewController((_) {})
      ..nodes = [
        _node('ok', 'OK', latency: 84, latencyAt: 100, latencyMethod: 'clash_api'),
        _node('fail', 'Fail', latencyAt: 101, latencyMethod: 'singbox_http', latencyError: 'tls: handshake'),
        _node('unsup', 'Unsupported', latencyAt: 102, latencyMethod: 'unsupported'),
        _node('untested', 'Untested'),
      ];
    addTearDown(controller.dispose);

    final ok = controller.readingFor('ok');
    expect(ok?.milliseconds, 84);
    expect(ok?.hasError, isFalse);

    final fail = controller.readingFor('fail');
    expect(fail?.hasError, isTrue);
    expect(fail?.failureLabel(), 'TLS 错误');
    expect(fail?.errorDetail, 'tls: handshake');

    final unsup = controller.readingFor('unsup');
    expect(unsup?.hasError, isTrue);
    expect(unsup?.failureLabel(), '不支持');

    expect(controller.readingFor('untested'), isNull);
  });

  testWidgets('streaming latency clears individual spinners without locking power button', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final controller = PreviewController((_) {})
      ..forceCanAct = true
      ..status.value = ProxyStatus.fromJson({
        'running': false,
        'core_type': 'singbox',
        'capture_mode': 'off',
        'outbound_mode': 'rule',
        'auto_select': 'off',
        'current_node_id': 'n1',
      })
      ..nodes = [
        _node('n1', 'HK 01'),
        _node('n2', 'JP 02'),
      ];
    final search = TextEditingController();
    final focus = FocusNode();
    addTearDown(() {
      controller.dispose();
      search.dispose();
      focus.dispose();
    });

    controller.setProbingNodeIdsForTest(['n1', 'n2']);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Row(
          children: [
            Expanded(
              child: DashboardPage(controller: controller, openNodes: () {}),
            ),
            Expanded(
              child: NodesPage(
                controller: controller,
                search: search,
                searchFocus: focus,
                favoritesOnly: false,
                onFavoritesChanged: (_) {},
                sort: NodeSort.original,
                onSort: (_) {},
                grid: false,
                onGrid: (_) {},
              ),
            ),
          ],
        ),
      ),
    ));
    await tester.pump();

    final nodeSpinners = find.byWidgetPredicate(
      (w) =>
          (w is CircularProgressIndicator && w.semanticsLabel == '正在检测') ||
          (w is Icon && w.semanticLabel == '正在检测'),
    );
    expect(controller.canAct, isTrue);
    expect(controller.operation, isNull);
    final powerInkWell = tester.widget<InkWell>(find.byKey(const ValueKey('proxy-power')));
    expect(powerInkWell.onTap, isNotNull);
    expect(nodeSpinners, findsNWidgets(2));
    expect(find.text('节点切换'), findsOneWidget);
    for (final mode in DashboardAutoSelect.values) {
      expect(find.text(mode.label), findsOneWidget);
    }

    // Stream n1 completion while n2 stays in progress.
    controller.handleBackendEvent('latency_result', {
      'id': 'n1',
      'name': 'HK 01',
      'latency_ms': 67,
      'tested_at': 1700000000,
      'method': 'clash_api',
      'custom': false,
    });
    await tester.pump();
    await tester.pump();

    expect(controller.probingNodeIds, {'n2'});
    expect(controller.readingFor('n1')?.milliseconds, 67);
    expect(find.text('67 ms'), findsAtLeastNWidgets(1));
    expect(nodeSpinners, findsOneWidget);

    // Background smart_switch event updates n2 live.
    controller.handleBackendEvent('node_latency_changed', [
      {
        'id': 'n2',
        'name': 'JP 02',
        'latency_ms': 142,
        'latency_at': 1700000010,
        'method': 'clash_api',
      },
    ]);
    await tester.pump();
    await tester.pump();
    expect(controller.readingFor('n2')?.milliseconds, 142);
    expect(controller.nodes?.last.latency, 142);

    // Finalize n2 stream.
    controller.handleBackendEvent('latency_result', {
      'id': 'n2',
      'name': 'JP 02',
      'latency_ms': 142,
      'tested_at': 1700000010,
      'method': 'clash_api',
      'custom': false,
    });
    await tester.pump();
    await tester.pump();
    expect(controller.probingBatch, isFalse);
    expect(nodeSpinners, findsNothing);
    expect(find.text('142 ms'), findsOneWidget);
  });
}
