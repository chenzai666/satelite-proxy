import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/rule_settings_page.dart';

class _MockRuleBackend {
  final List<(String, Map<String, Object?>)> calls = [];
  List<Map<String, Object?>> sets = [
    {
      'id': 'set-1',
      'name': '自定义规则集',
      'enabled': true,
      'strategy': 'smart',
      'dns_strategy': 'domestic',
      'rule_count': 2,
      'builtin': false,
      'resettable': false,
      'ownership': 'user',
    },
    {
      'id': 'set-2',
      'name': '远程规则集',
      'enabled': false,
      'strategy': 'proxy',
      'dns_strategy': 'remote',
      'rule_count': 100,
      'builtin': false,
      'resettable': false,
      'ownership': 'user',
      'remote': {
        'url': 'https://example.com/rules.srs',
        'download_status': 'ready',
        'local_path': 'C:/cache/rules.srs',
        'last_update': 1700000000,
      },
    },
  ];

  final Map<String, List<Map<String, Object?>>> itemsBySet = {
    'set-1': [
      {
        'id': 'r1',
        'ord': 1,
        'type': 'domain_suffix',
        'payload': 'openai.com',
        'target': 'subscription',
        'subscription_id': 'sub-hk',
        'subscription_name': 'HK Airport',
        'smart_include': ['专线'],
        'smart_exclude': ['倍率'],
        'enabled': true,
      },
      {
        'id': 'r2',
        'ord': 2,
        'type': 'ip_cidr',
        'payload': '10.0.0.0/8',
        'target': 'direct',
        'enabled': false,
      },
    ],
  };

  Future<Object?> call(String method, Map<String, Object?> params) async {
    calls.add((method, Map<String, Object?>.of(params)));
    switch (method) {
      case 'rules_list':
        return sets;
      case 'chain_list':
        return {
          'chains': [
            {'id': 'chain-1', 'name': 'HK Chain'},
          ],
        };
      case 'rules_subscriptions':
        return [
          {
            'id': 'sub-hk',
            'name': 'HK Airport',
            'enabled': true,
            'source_kind': 'url',
          },
        ];
      case 'rules_items':
        return itemsBySet[params['set_id']] ?? <Map<String, Object?>>[];
      case 'rules_remote_items':
        return {
          'total': 1,
          'offset': params['offset'] ?? 0,
          'items': [
            {
              'index': 1,
              'kind': 'domain_suffix',
              'summary': 'example.org',
              'raw': '{"domain_suffix":["example.org"]}',
              'raw_truncated': false,
            },
          ],
        };
      case 'rules_set_route':
        final id = params['id'];
        final target = params['target'];
        sets = [
          for (final set in sets)
            if (set['id'] == id)
              {...set, 'strategy': target}
            else
              set,
        ];
        return null;
      default:
        return <String, Object?>{};
    }
  }
}

void main() {
  testWidgets(
    'RuleSettingsPage renders official two-column split layout, rule table, and multi-field filter on desktop width',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 760);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final backend = _MockRuleBackend();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RuleSettingsPage(
            settings: const {'core_type': 'singbox', 'route_final': 'proxy'},
            request: backend.call,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byType(SegmentedButton<String>), findsOneWidget);
      for (final header in ['#', '类型', '匹配内容', '目标', '启用']) {
        expect(find.text(header), findsOneWidget);
      }
      expect(find.text('openai.com'), findsOneWidget);
      expect(find.text('10.0.0.0/8'), findsOneWidget);
      expect(find.text('订阅 · HK Airport · +专线 -倍率'), findsOneWidget);

      // Sidebar appears on the left of the detail rule table.
      expect(
        tester.getTopLeft(find.text('未匹配流量')).dx,
        lessThan(tester.getTopLeft(find.text('匹配内容')).dx),
      );

      // Search matches subscription name and rule type across fields.
      final search = find.byKey(const ValueKey('rules-search-set-1'));
      await tester.enterText(search, 'hk airport');
      await tester.pumpAndSettle();
      expect(find.text('openai.com'), findsOneWidget);
      expect(find.text('10.0.0.0/8'), findsNothing);

      await tester.enterText(search, 'ip_cidr');
      await tester.pumpAndSettle();
      expect(find.text('openai.com'), findsNothing);
      expect(find.text('10.0.0.0/8'), findsOneWidget);

      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'RuleSettingsPage switches to remote rule set, parses cached rules, and quick-routes via menu',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 760);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final backend = _MockRuleBackend();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: RuleSettingsPage(
            settings: const {'core_type': 'singbox', 'route_final': 'proxy'},
            request: backend.call,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Switch to remote rule set card.
      await tester.tap(find.text('远程规则集'));
      await tester.pumpAndSettle();
      expect(find.text('C:/cache/rules.srs'), findsOneWidget);
      expect(find.text('解析并查看规则'), findsOneWidget);

      await tester.tap(find.text('解析并查看规则'));
      await tester.pumpAndSettle();
      expect(find.text('匹配条件'), findsOneWidget);
      expect(find.text('example.org'), findsOneWidget);

      // Open the first rule-set MenuAnchor and trigger quick route -> direct.
      await tester.tap(find.byTooltip('规则集操作').first);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(SubmenuButton),
          matching: find.text('分流方式'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(MenuItemButton),
          matching: find.text('直连'),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        backend.calls.any(
          (call) =>
              call.$1 == 'rules_set_route' &&
              call.$2['id'] == 'set-1' &&
              call.$2['target'] == 'direct',
        ),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('RuleSettingsPage stacks vertically below 760px width without overflow', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(640, 760);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final backend = _MockRuleBackend();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: RuleSettingsPage(
          settings: const {'core_type': 'singbox', 'route_final': 'proxy'},
          request: backend.call,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(
      tester.getTopLeft(find.text('未匹配流量')).dy,
      lessThan(tester.getTopLeft(find.text('匹配内容')).dy),
    );
    expect(tester.takeException(), isNull);
  });
}
