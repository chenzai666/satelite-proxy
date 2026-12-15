import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/appearance.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/deep_link.dart';
import 'package:satelite_flutter/exit_info_panel.dart';
import 'package:satelite_flutter/exit_lookup.dart';
import 'package:satelite_flutter/l10n.dart';
import 'package:satelite_flutter/main.dart' show formatNativeWindowTitle;
import 'package:satelite_flutter/node_editor.dart' show NodeEditorMethod;
import 'package:satelite_flutter/node_groups.dart';
import 'package:satelite_flutter/nodes.dart';
import 'package:satelite_flutter/preview_controller.dart';
import 'package:satelite_flutter/profiles_page.dart';
import 'package:satelite_flutter/qr_scanner.dart';
import 'package:satelite_flutter/single_instance.dart';
import 'package:satelite_flutter/traffic_page.dart';

ProxyNode _node(
  String id,
  String name, {
  String protocol = 'vless',
  String? server,
  int? port,
  String subId = 'sub-1',
  String subName = 'Alpha',
}) => ProxyNode.fromJson({
  'id': id,
  'name': name,
  'protocol': protocol,
  if (server != null) 'server': server,
  if (port != null) 'port': port,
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
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('兼容报告'));
    await tester.pumpAndSettle();
    expect(find.text('4 / 5'), findsOneWidget);
    expect(find.text('5 / 5'), findsOneWidget);
    expect(find.text('3 / 5'), findsOneWidget);
  });

  testWidgets('NodesPage accepts global Ctrl+V without pre-focusing list', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') {
          return const <String, Object?>{
            'text': 'vless://00000000-0000-4000-8000-000000000000@example.test:443#Pasted',
          };
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ));

    final controller = PreviewController((_) {})
      ..forceCanAct = true
      ..nodes = [_node('n1', 'Existing Node')];
    final search = TextEditingController();
    final focus = FocusNode();
    addTearDown(() {
      controller.dispose();
      search.dispose();
      focus.dispose();
    });

    String? appended;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NodesPage(
          controller: controller,
          search: search,
          searchFocus: focus,
          favoritesOnly: false,
          onFavoritesChanged: (_) {},
          sort: NodeSort.original,
          onSort: (_) {},
          grid: true,
          onGrid: (_) {},
          onAppendClipboard: (content, {subscriptionId}) async {
            appended = content;
            return 1;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(
      appended,
      'vless://00000000-0000-4000-8000-000000000000@example.test:443#Pasted',
    );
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

  testWidgets('ExitInfoPanel uses vivid semantic quality pills independent of accent', (tester) async {
    Future<void> pumpWithQuality(String ipQuality) async {
      final lookup = ExitLookup(
        readExit: () async => ExitInfo.fromJson({
          'ip': '192.0.2.2',
          'source': 'https://example.com/ip',
          'viaProxy': true,
          'checkedAt': 1796076000000,
        }),
        readMetadata: (ip) async => IpMetadata.fromJson({
          'ip': ip,
          'organization': 'China Mobile',
          'isp': 'CMCC',
          'asn': 'AS9808',
          'networkType': 'mobile',
          'ipQuality': ipQuality,
          'riskScore': ipQuality == 'risky' ? 85 : 5,
          'quality': ipQuality == 'risky' ? 'high' : 'low',
          'source': 'Example',
        }),
      );
      addTearDown(lookup.dispose);
      lookup.update(route: 'run-$ipQuality', enabled: true);
      await tester.pumpWidget(MaterialApp(
        theme: previewTheme(dark: true, accent: 'pink'),
        home: Scaffold(
          body: ListenableBuilder(
            listenable: lookup,
            builder: (context, _) => ExitInfoPanel(lookup: lookup),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    await pumpWithQuality('good');
    final goodTag = tester.widget<Tag>(find.ancestor(
      of: find.text('质量 优'),
      matching: find.byType(Tag),
    ));
    expect(goodTag.background, const Color(0xFF0A5420));
    expect(goodTag.color, const Color(0xFF78F096));

    await pumpWithQuality('risky');
    final riskyTag = tester.widget<Tag>(find.ancestor(
      of: find.text('质量 风险'),
      matching: find.byType(Tag),
    ));
    expect(riskyTag.background, const Color(0xFF63171F));
    expect(riskyTag.color, const Color(0xFFFCA5A5));
  });

  test('formatNativeWindowTitle keeps clean title for users and debug suffix only in CI', () {
    expect(
      formatNativeWindowTitle(
        ciMode: false,
        ready: true,
        pageLabel: '概览',
        simpleMode: false,
        nodeCount: 41,
      ),
      'Satelite',
    );
    expect(
      formatNativeWindowTitle(
        ciMode: true,
        ready: true,
        pageLabel: '概览',
        simpleMode: false,
        nodeCount: 24,
      ),
      'Satelite · Flutter · 概览 · 24',
    );
  });

  testWidgets('NodesPage tap selects row without switching and secondary click opens menu', (tester) async {
    final controller = PreviewController((_) {})
      ..forceCanAct = true
      ..status.value = ProxyStatus.fromJson({
        'running': true,
        'capture_mode': 'system',
        'outbound_mode': 'rule',
        'current_node_id': 'n1',
      })
      ..nodes = [
        _node('n1', 'Node A'),
        _node('n2', 'Node B'),
      ];
    final search = TextEditingController();
    final focus = FocusNode();
    addTearDown(() {
      controller.dispose();
      search.dispose();
      focus.dispose();
    });

    final editorCalls = <(NodeEditorMethod, Map<String, Object?>)>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NodesPage(
          controller: controller,
          search: search,
          searchFocus: focus,
          favoritesOnly: false,
          onFavoritesChanged: (_) {},
          sort: NodeSort.original,
          onSort: (_) {},
          grid: false,
          onGrid: (_) {},
          onNodeEditorRequest: (method, params) async {
            editorCalls.add((method, params));
            return {'ok': false, 'message': 'stop'};
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Left-click selects row instead of switching active node.
    await tester.tap(find.text('Node B'));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(controller.status.value?.currentNodeId, 'n1');
    expect(find.byTooltip('切换到 Node B'), findsOneWidget);

    // Secondary click (right-click) anywhere on node row opens action menu.
    await tester.tap(find.text('Node B'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('选用此节点'), findsOneWidget);
    expect(find.text('编辑节点'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(PopupMenuItem<String>),
        matching: find.text('复制分享链接'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('编辑节点'));
    await tester.pumpAndSettle();
    expect(editorCalls.length, 1);
    expect(editorCalls.single.$1, NodeEditorMethod.load);
    expect(editorCalls.single.$2, {'id': 'n2'});
  });

  testWidgets(
    'NodesPage list matches official columns without drag handle, keeps position during edit, and drags row directly',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1100, 760);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final controller = PreviewController((_) {})
        ..forceCanAct = true
        ..status.value = ProxyStatus.fromJson({
          'running': false,
          'capture_mode': 'system',
          'outbound_mode': 'rule',
          'current_node_id': 'n1',
        })
        ..nodes = [
          _node('n1', 'Node A', protocol: 'vless', server: 'alpha.example.com', port: 443),
          _node('n2', 'Node B', protocol: 'trojan', server: 'beta.example.com', port: 8443),
        ];
      final search = TextEditingController();
      final focus = FocusNode();
      addTearDown(() {
        controller.dispose();
        search.dispose();
        focus.dispose();
      });

      final loadCompleter = Completer<Map<String, Object?>>();
      List<String>? reordered;

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: NodesPage(
            controller: controller,
            search: search,
            searchFocus: focus,
            favoritesOnly: false,
            onFavoritesChanged: (_) {},
            sort: NodeSort.original,
            onSort: (_) {},
            grid: false,
            onGrid: (_) {},
            onReorderNodes: (order) async {
              reordered = order;
              return true;
            },
            onNodeEditorRequest: (method, params) => loadCompleter.future,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // Official table columns + no standalone drag handle icon.
      expect(find.byIcon(Icons.drag_indicator_rounded), findsNothing);
      for (final label in ['名称', '订阅', '协议', '主机', '端口', '延迟']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('alpha.example.com'), findsOneWidget);
      expect(find.text('443'), findsOneWidget);
      expect(find.text('beta.example.com'), findsOneWidget);
      expect(find.text('8443'), findsOneWidget);
      expect(tester.takeException(), isNull);

      final dxBeforeEdit = tester.getTopLeft(find.text('Node B')).dx;

      // Direct row drag reorders nodes.
      final rowA = tester.getCenter(find.text('Node A'));
      final belowB = tester.getCenter(find.text('Node B')) + const Offset(0, 14);
      final drag = await tester.startGesture(rowA);
      await drag.moveBy(const Offset(0, 12));
      await drag.moveTo(belowB);
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(reordered, ['n2', 'n1']);

      // Opening node editor disables drag without shifting row columns horizontally.
      await tester.tap(find.text('Node B'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('编辑节点'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getTopLeft(find.text('Node B')).dx, dxBeforeEdit);

      loadCompleter.complete({'ok': false, 'message': 'stop'});
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Node B')).dx, dxBeforeEdit);
      expect(tester.takeException(), isNull);
    },
  );
}
