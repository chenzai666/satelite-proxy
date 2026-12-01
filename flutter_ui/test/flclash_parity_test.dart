import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/appearance.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/deep_link.dart';
import 'package:satelite_flutter/l10n.dart';
import 'package:satelite_flutter/node_groups.dart';
import 'package:satelite_flutter/profiles_page.dart';
import 'package:satelite_flutter/qr_scanner.dart';
import 'package:satelite_flutter/single_instance.dart';
import 'package:satelite_flutter/traffic_page.dart';

ProxyNode _node(
  String id,
  String name, {
  String protocol = 'vless',
  String subId = 'sub-1',
  String subName = 'Alpha',
}) => ProxyNode.fromJson({
  'id': id,
  'name': name,
  'protocol': protocol,
  'subscription_id': subId,
  'subscription_name': subName,
  'favorite': false,
});

void main() {
  test('node grouping classifies by subscription, protocol, and region', () {
    final nodes = [
      _node('1', '🇭🇰 香港 01', protocol: 'vless', subId: 's1', subName: 'One'),
      _node('2', 'JP-Tokyo 02', protocol: 'hysteria2', subId: 's2', subName: 'Two'),
      _node('3', 'US Los Angeles 03', protocol: 'vless', subId: 's1', subName: 'One'),
      _node('4', 'Unmatched Relay', protocol: 'trojan', subId: 's2', subName: 'Two'),
    ];

    final bySub = groupNodes(nodes, NodeGroupBy.sub, english: false);
    expect(bySub.map((g) => g.label), ['One', 'Two']);
    expect(bySub.first.nodes.length, 2);

    final byProto = groupNodes(nodes, NodeGroupBy.proto, english: false);
    expect(byProto.map((g) => g.label), ['VLESS', 'HYSTERIA2', 'TROJAN']);

    final byCountry = groupNodes(nodes, NodeGroupBy.country, english: false);
    expect(byCountry.any((g) => g.key == 'country:HK' && g.flag == '🇭🇰'), isTrue);
    expect(byCountry.any((g) => g.key == 'country:JP' && g.flag == '🇯🇵'), isTrue);
    expect(byCountry.any((g) => g.key == 'country:US' && g.flag == '🇺🇸'), isTrue);
    expect(byCountry.last.key, 'country:OTHER');
  });

  test('deep link parser handles clash and sing-box schemes safely', () {
    final clash = parseImportDeepLink(
      'clash://install-config?url=https%3A%2F%2Fexample.test%2Fsub&name=MySub',
    );
    expect(clash, const ImportPrefill(url: 'https://example.test/sub', name: 'MySub'));

    final singbox = parseImportDeepLink(
      'sing-box://import-remote-profile?url=https%3A%2F%2Fexample.test%2Fsb#Tokyo',
    );
    expect(singbox, const ImportPrefill(url: 'https://example.test/sb', name: 'Tokyo'));

    expect(parseImportDeepLink('javascript:alert(1)'), isNull);
    expect(parseImportDeepLink('https://example.test/not-a-deep-link'), isNull);
  });

  test('QR payload classifier accepts subscriptions, deep links, and proxy URIs only', () {
    final sub = classifyQrPayload('https://example.test/sub.yaml');
    expect(sub?.kind, QrImportKind.subscriptionUrl);

    final deep = classifyQrPayload(
      'clash://install-config?url=https%3A%2F%2Fexample.test%2Fa&name=Demo',
    );
    expect(deep?.kind, QrImportKind.subscriptionUrl);
    expect(deep?.value, 'https://example.test/a');
    expect(deep?.name, 'Demo');

    final uri = classifyQrPayload('vless://00000000-0000-4000-8000-000000000000@example.test:443#HK');
    expect(uri?.kind, QrImportKind.nodeUri);

    expect(classifyQrPayload('file:///C:/Windows/win.ini'), isNull);
    expect(classifyQrPayload('javascript:alert(1)'), isNull);
  });

  test('single-instance bridge wakes existing instance and forwards deep links', () async {
    final tempDir = await Directory.systemTemp.createTemp('satelite-instance-test-');
    addTearDown(() => tempDir.delete(recursive: true));
    final recordFile = File('${tempDir.path}${Platform.pathSeparator}.instance.json');

    final received = Completer<ImportPrefill?>();
    final bridge = await SingleInstanceBridge.start(
      recordFile: recordFile,
      onWakeup: (deepLink) {
        if (!received.isCompleted) received.complete(deepLink);
      },
    );
    expect(bridge, isNotNull);
    addTearDown(() => bridge!.dispose());

    final accepted = await SingleInstanceBridge.tryNotifyExisting(
      ['clash://install-config?url=https%3A%2F%2Fexample.test%2Fwake&name=Wake'],
      recordFile: recordFile,
    );
    expect(accepted, isTrue);
    final link = await received.future.timeout(const Duration(seconds: 2));
    expect(link, const ImportPrefill(url: 'https://example.test/wake', name: 'Wake'));
  });

  testWidgets('FlClash pure-black theme and global AppLocale work', (tester) async {
    final theme = previewTheme(dark: true, pureBlack: true);
    expect(theme.scaffoldBackgroundColor, Colors.black);
    expect(theme.colorScheme.surface, Colors.black);

    await tester.pumpWidget(AppLocale(
      english: true,
      child: MaterialApp(
        theme: theme,
        home: Builder(
          builder: (context) => Scaffold(
            body: Column(
              children: [
                Text(context.tr('中文', 'EnglishLabel')),
                const FlLatencyBadge(milliseconds: 42),
              ],
            ),
          ),
        ),
      ),
    ));
    expect(find.text('EnglishLabel'), findsOneWidget);
    expect(find.text('42 ms'), findsOneWidget);
  });

  testWidgets('ProfilesPage opens per-core compatibility report', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ProfilesPage(
          request: (method, params) async {
            if (method == ProfilesMethod.list) {
              return {
                'offset': 0,
                'total': 1,
                'active_count': 1,
                'remote_count': 1,
                'mix_mode': false,
                'running': false,
                'profiles': [
                  {
                    'id': 'p1',
                    'name': '主订阅',
                    'active': true,
                    'source_kind': 'url',
                    'source_display': '链接订阅',
                    'node_count': 5,
                    'skipped_count': 0,
                    'last_update': 0,
                    'auto_update': true,
                    'auto_update_interval_min': 1440,
                  },
                ],
              };
            }
            if (method == ProfilesMethod.coreSupport) {
              return {
                'format': 'clash_yaml',
                'total_entries': 5,
                'recognized': 5,
                'cores': {'singbox': 4, 'mihomo': 5, 'xray': 3},
                'unsupported': {
                  'singbox': [
                    {'name': 'SudoKu-1', 'type_label': 'sudoku', 'reason': '仅 Mihomo 原生支持'},
                  ],
                  'mihomo': <Object?>[],
                  'xray': [
                    {'name': 'HY2-1', 'type_label': 'hysteria2', 'reason': 'Xray 不支持'},
                  ],
                },
                'skipped': <Object?>[],
              };
            }
            return null;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('兼容报告'));
    await tester.pumpAndSettle();
    expect(find.text('4 / 5'), findsOneWidget);
    expect(find.text('5 / 5'), findsOneWidget);
    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('TrafficPage jumps to active core log', (tester) async {
    String? openedSource;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TrafficPage(
          activeCore: 'mihomo',
          onOpenLogs: (source) => openedSource = source,
          request: (method, params) async => {
            'data': {'batch': null, 'notice': '代理未启动。', 'can_close_all': false},
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('内核日志'));
    expect(openedSource, 'mihomo');
  });
}
