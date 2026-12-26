import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/preview_controller.dart';
import 'package:satelite_flutter/simple_mihomo.dart';
import 'package:satelite_flutter/simple_servers.dart';
import 'package:satelite_flutter/simple_shell.dart';
import 'package:satelite_flutter/simple_traffic.dart';

Map<String, Object?> _connection(String id, {int upload = 0}) => {
  'id': id,
  'host': '$id.example.test',
  'node': 'Fixture node',
  'network': 'tcp',
  'upload': upload,
};

Map<String, Object?> _group(String name, String now, List<String> members) => {
  'name': name, 'group_type': 'Selector', 'now': now, 'all': members,
};

void main() {
  testWidgets('simple node page re-reads renamed nodes with their existing ids', (tester) async {
    final controller = PreviewController((_) {})..forceCanAct = true;
    addTearDown(controller.dispose);
    Map<String, Object?> row(String name) => {
      'id': 'same-node', 'name': name, 'protocol': 'socks5',
      'server': '127.0.0.1', 'port': 43101, 'subscription_id': 'remote',
      'subscription_name': 'Fixture',
    };
    var name = 'Old name';
    controller.nodes = List.unmodifiable([ProxyNode.fromJson(row(name))]);
    var reads = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: SimpleServers(
      controller: controller,
      request: (method, params) async {
        expect(method, 'list_nodes_page');
        reads++;
        return {'nodes': [row(name)], 'total': 1, 'offset': 0};
      },
    ))));
    await tester.pumpAndSettle();
    expect(find.text('Old name'), findsOneWidget);
    name = 'New name';
    controller.nodes = List.unmodifiable([ProxyNode.fromJson(row(name))]);
    controller.setSettingsSnapshot(const {});
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.text('New name'), findsOneWidget);
    expect(find.text('Old name'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('compact navigation, keyboard shortcuts and full mode callback', (tester) async {
    await tester.binding.setSurfaceSize(const Size(370, 590));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = PreviewController((_) {});
    addTearDown(controller.dispose);
    var openedPro = 0;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SimpleShell(
          controller: controller,
          onOpenPro: () => openedPro++,
          quickMenu: const IconButton(onPressed: null, icon: Icon(Icons.more_horiz), tooltip: 'Quick menu'),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('Quick menu'), findsOneWidget);
    expect(find.byKey(const ValueKey('simple-proxy-power')), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('simple-traffic-filter')), findsOneWidget);
    expect(find.text('启动代理后可查看活动连接。'), findsOneWidget);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    final openPro = find.byKey(const ValueKey('simple-open-pro'));
    await tester.scrollUntilVisible(openPro, 160);
    await tester.pumpAndSettle();
    expect(openPro.hitTestable(), findsOneWidget);
    await tester.tap(openPro.hitTestable());
    expect(openedPro, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('simple server ordering keeps the independent preference wire values', () {
    expect(SimpleNodeSort.fromWire(null), SimpleNodeSort.latency);
    expect(SimpleNodeSort.fromWire('name').wireName, 'name');
    expect(SimpleNodeSort.fromWire('default').wireName, 'default');
  });

  test('live connection revision reuses order, drops closed rows and recovers from a clipped delta', () {
    final state = SimpleLiveConnections();
    state.apply({
      'revision': 1, 'order_revision': 1, 'full': true, 'unchanged': false,
      'rows': [_connection('a'), _connection('b')], 'order_ids': ['b', 'a'],
    });
    expect(state.rows.map((row) => row.id), ['b', 'a']);
    expect(state.rows.first.searchText, contains('b.example.test fixture node'));
    state.apply({
      'revision': 2, 'order_revision': 1, 'full': false, 'unchanged': false,
      'rows': [_connection('b', upload: 16384)], 'order_ids': null,
    });
    expect(state.rows.first.upload, 16384);
    expect(state.parameters, {'tab': 'live', 'since_revision': 2, 'last_order_revision': 1});
    state.apply({
      'revision': 3, 'order_revision': 2, 'full': false, 'unchanged': false,
      'rows': [], 'order_ids': ['a'],
    });
    expect(state.rows.single.id, 'a');
    state.apply({
      'revision': 4, 'order_revision': 3, 'full': false, 'unchanged': false,
      'rows': [], 'order_ids': ['a', 'c'],
    });
    expect(state.rows.single.id, 'a');
    expect(state.parameters, {'tab': 'live'});
    state.apply(null);
    expect(state.rows, isEmpty);
  });

  test('Mihomo attribution follows live member chains and rejects cycles and ambiguous tags', () {
    final groups = decodeSimpleGroups([
      _group('proxy', 'auto', ['auto']),
      _group('auto', 'node-0123456789abcdef', ['node-0123456789abcdef']),
      _group('loop-a', 'loop-b', ['loop-b']),
      _group('loop-b', 'loop-a', ['loop-a']),
      _group('stale', 'node-0123456789abcdef', ['node-other']),
    ]);
    const id = '0123456789abcdef-01';
    expect(simpleMihomoSelections(groups, [id]), {id: ['proxy', 'auto']});
    expect(simpleMihomoSelections(groups, [id, '0123456789abcdef-02']), isEmpty);
  });
}
