import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/_rule_settings_editors.dart';
import 'package:satelite_flutter/appearance.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/dashboard.dart';
import 'package:satelite_flutter/node_groups.dart';
import 'package:satelite_flutter/nodes.dart';
import 'package:satelite_flutter/preview_controller.dart';
import 'package:satelite_flutter/simple_connect.dart';

ProxyNode _makeNode(
  String id,
  String name, {
  String protocol = 'vless',
  String? subscriptionId = 'sub-abcdef12',
  String? subscriptionName = '主力订阅',
  bool favorite = false,
}) =>
    ProxyNode.fromJson({
      'id': id,
      'name': name,
      'protocol': protocol,
      'subscription_id': subscriptionId,
      'subscription_name': subscriptionName,
      'latency_ms': 48,
      'favorite': favorite,
    });

void main() {
  test('formatSubscriptionLabel formats name(id:last4) matching desktop UI', () {
    expect(
      formatSubscriptionLabel('主订阅', '12345678-ABCD'),
      '主订阅(id:abcd)',
    );
    expect(formatSubscriptionLabel('主订阅', 'xy'), '主订阅(id:xy)');
    expect(formatSubscriptionLabel('主订阅', null), '主订阅');
    expect(formatSubscriptionLabel(null, 'only-id'), 'only-id');
    expect(formatSubscriptionLabel('', ''), isNull);

    final node = _makeNode('n1', 'HK 01');
    expect(node.subscriptionDisplay, '主力订阅(id:ef12)');
  });

  testWidgets('DashboardPage and SimpleConnect show current node subscription', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 1040);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = PreviewController((_) {})
      ..forceCanAct = true
      ..nodes = [_makeNode('n1', 'HK Edge 01')]
      ..status.value = ProxyStatus.fromJson({
        'running': true,
        'core_type': 'singbox',
        'mixed_port': 42080,
        'capture_mode': 'system',
        'outbound_mode': 'rule',
        'auto_select': 'off',
        'current_node_id': 'n1',
      });
    addTearDown(controller.dispose);

    await tester.pumpWidget(MaterialApp(
      theme: previewTheme(dark: true),
      home: Scaffold(
        body: SizedBox(
          width: 691,
          child: DashboardPage(controller: controller, openNodes: () {}),
        ),
      ),
    ));
    await tester.pump();
    expect(find.textContaining('主力订阅(id:ef12)'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(MaterialApp(
      theme: previewTheme(dark: true),
      home: Scaffold(
        body: SimpleConnect(
          controller: controller,
          request: (_, __) async => <String, Object?>{'profiles': <Object?>[]},
          onServers: () {},
          onTraffic: () {},
        ),
      ),
    ));
    await tester.pump();
    expect(find.textContaining('主力订阅(id:ef12)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RuleSetEditor supports subscription pool routing with keyword narrowing', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final calls = <(String, Map<String, Object?>)>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () {
              showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (_) => RuleSetEditor(
                  set: null,
                  nodes: const [
                    {'id': 'n1', 'name': 'HK 01', 'subscription_id': 'sub-a'},
                    {'id': 'n2', 'name': 'HK 02', 'subscription_id': 'sub-a'},
                    {'id': 'n3', 'name': 'JP 01', 'subscription_id': 'sub-a'},
                    {'id': 'n4', 'name': 'US 01', 'subscription_id': 'sub-b'},
                  ],
                  chains: const [],
                  subscriptions: const [
                    {'id': 'sub-a', 'name': '机场 A', 'enabled': true, 'source_kind': 'url'},
                    {'id': 'sub-b', 'name': '备用 B', 'enabled': false, 'source_kind': 'text'},
                    {'id': 'sub-c', 'name': '自定义', 'enabled': false, 'source_kind': 'custom'},
                  ],
                  request: (method, params) async {
                    calls.add((method, params));
                    return {'id': 'set-new'};
                  },
                  onSaved: (_, __) {},
                ),
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextFormField).first, '流媒体订阅池');
    await tester.tap(find.text('代理').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('订阅').last);
    await tester.pumpAndSettle();

    expect(find.text('请选择订阅'), findsOneWidget);
    await tester.tap(find.text('请选择订阅').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('备用 B'), findsOneWidget);
    expect(find.textContaining('自定义'), findsNothing);
    await tester.tap(find.textContaining('机场 A').last);
    await tester.pumpAndSettle();

    expect(find.text('订阅内可用节点：3 个'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('rule-include')), 'HK');
    await tester.enterText(find.byKey(const ValueKey('rule-exclude')), '02');
    await tester.pumpAndSettle();
    expect(find.text('关键字收窄后匹配：1 个节点'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(calls, hasLength(1));
    expect(calls.single.$1, 'rules_create');
    expect(calls.single.$2['target'], 'subscription');
    expect(calls.single.$2['subscription_id'], 'sub-a');
    expect(calls.single.$2['smart_include'], ['HK']);
    expect(calls.single.$2['smart_exclude'], ['02']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NodesPage locate button clears filters and opens collapsed group', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = PreviewController((_) {})
      ..forceCanAct = true
      ..nodes = [
        _makeNode('n1', 'Node Alpha', subscriptionId: 'sub-1', subscriptionName: 'One', favorite: true),
        _makeNode('n2', 'Current Target', subscriptionId: 'sub-2', subscriptionName: 'Two', favorite: false),
      ]
      ..status.value = ProxyStatus.fromJson({
        'running': true,
        'core_type': 'singbox',
        'mixed_port': 42080,
        'capture_mode': 'system',
        'outbound_mode': 'rule',
        'auto_select': 'off',
        'current_node_id': 'n2',
      });
    final search = TextEditingController(text: 'Alpha');
    final focus = FocusNode();
    addTearDown(() {
      controller.dispose();
      search.dispose();
      focus.dispose();
    });

    var favoritesOnly = true;
    var collapsed = <String>{'sub:sub-2'};

    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) => Scaffold(
          body: NodesPage(
            controller: controller,
            search: search,
            searchFocus: focus,
            favoritesOnly: favoritesOnly,
            onFavoritesChanged: (v) => setState(() => favoritesOnly = v),
            sort: NodeSort.original,
            onSort: (_) {},
            grid: false,
            onGrid: (_) {},
            groupBy: NodeGroupBy.sub,
            collapsedGroups: collapsed,
            onCollapsedGroups: (next) => setState(() => collapsed = next),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Current Target'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('locate-current-node')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 1700));
    await tester.pumpAndSettle();

    expect(search.text, isEmpty);
    expect(favoritesOnly, isFalse);
    expect(collapsed.contains('sub:sub-2'), isFalse);
    expect(find.text('Current Target'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
