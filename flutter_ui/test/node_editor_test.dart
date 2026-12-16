import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/node_editor.dart';
import 'package:satelite_flutter/node_editor_draft.dart';
import 'package:satelite_flutter/nodes.dart';
import 'package:satelite_flutter/preview_controller.dart';

const _existing = <String, Object?>{
  'name': '原节点',
  'protocol': 'vless',
  'server': 'example.test',
  'port': 443,
  'uuid': '00000000-0000-4000-8000-000000000000',
  'preferredCore': 'auto',
  'tls': true,
  'alpn': 'h2,http/1.1',
  'network': 'xhttp',
  'path': '/fixture',
  'xhttpMode': 'stream-one',
  'xhttpExtra': '{"xPaddingBytes":"1-2"}',
  'packetEncoding': 'xudp',
  'udp': false,
};

Finder _field(String protocol, String field) =>
    find.byKey(ValueKey('node-editor-$protocol-$field'));

Future<void> _enter(
  WidgetTester tester,
  String protocol,
  String field,
  String text,
) async {
  final input = _field(protocol, field);
  await tester.ensureVisible(input);
  await tester.enterText(input, text);
  await tester.pump();
}

Future<void> _open(
  WidgetTester tester,
  NodeEditorRequest request, {
  Map<String, Object?> settings = const {},
  String? id,
  bool Function()? canWrite,
  Future<bool> Function()? onDelete,
  ValueChanged<NodeEditorResult?>? onClose,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(builder: (context) => TextButton(
        onPressed: () async {
          final result = await showNodeEditor(
            context,
            request: request,
            canWrite: canWrite ?? () => true,
            settings: settings,
            nodeId: id,
            subscription: id == null ? null : '测试订阅',
            onDelete: onDelete,
          );
          onClose?.call(result);
        },
        child: const Text('打开'),
      )),
    ),
  ));
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  test('formal protocol matrix accepts the required credential alternatives', () {
    const credentials = <String, Map<String, Object?>>{
      'vless': {'uuid': 'fixture'},
      'vmess': {'uuid': 'fixture'},
      'trojan': {'password': 'fixture'},
      'shadowsocks': {'password': 'fixture'},
      'hysteria2': {'password': 'fixture'},
      'tuic': {'uuid': 'fixture'},
      'socks5': {},
      'http': {},
      'anytls': {'password': 'fixture'},
      'snell': {'psk': 'fixture'},
      'masque': {'privateKey': 'fixture', 'publicKey': 'fixture'},
      'sudoku': {'password': 'fixture', 'sudokuOptionsJson': '{}'},
      'hysteria': {'password': 'fixture'},
      'ssh': {'privateKey': 'fixture'},
      'wireguard': {
        'privateKey': 'fixture',
        'peerPublicKey': 'fixture',
        'localAddress': '10.0.0.2/32',
      },
      'shadowtls': {},
      'naive': {'username': 'fixture', 'password': 'fixture'},
      'tor': {'executablePath': 'tor'},
    };
    expect(nodeProtocols.keys, unorderedEquals(credentials.keys));
    for (final entry in credentials.entries) {
      final base = {
        'name': ' fixture ',
        'protocol': entry.key,
        if (entry.key != 'tor') ...{'server': 'example.test', 'port': 443},
      };
      final draft = NodeEditorDraft.fromWire({...base, ...entry.value});
      expect(draft.validate(), isEmpty, reason: entry.key);
      expect(draft.toWire()['name'], 'fixture');
      if (entry.value.isNotEmpty) {
        expect(NodeEditorDraft.fromWire(base).validate(), isNotEmpty, reason: entry.key);
      }
    }
    final ssh = NodeEditorDraft.fromWire({
      'name': 'SSH',
      'protocol': 'ssh',
      'server': 'example.test',
      'port': 22,
      'password': 'fixture',
    });
    expect(ssh.validate(), isEmpty);
  });

  test('wire keeps hidden fields and validates unsigned numeric boundaries', () {
    final draft = NodeEditorDraft.fromWire(_existing);
    expect(draft.toWire(), _existing);
    for (final invalid in ['0', '65536', '2.5', '0x17', '']) {
      draft.set('port', invalid);
      expect(draft.validate(), contains('port'));
    }
    draft.set('port', '65535');
    expect(draft.toWire()['port'], 65535);
    expect(draft.validate(), isEmpty);
    draft.setProtocol('masque');
    expect(draft.toWire()['network'], 'quic');
    draft.set('mtu', '4294967296');
    expect(draft.validate(), contains('mtu'));
    draft.setProtocol('shadowtls');
    expect(draft.toWire()['version'], 3);
    expect(draft.validate(), isEmpty);
    expect(draft.toWire()['xhttpExtra'], _existing['xhttpExtra']);
  });

  testWidgets('add validates locally and submits one typed draft exactly once', (tester) async {
    final write = Completer<Object?>();
    final calls = <Map<String, Object?>>[];
    NodeEditorResult? closed;
    await _open(tester, (method, params) {
      expect(method, NodeEditorMethod.add);
      calls.add(params);
      return write.future;
    }, onClose: (result) => closed = result);
    await tester.tap(find.text('添加'));
    await tester.pump();
    expect(find.text('请填写当前协议所需的节点信息。'), findsOneWidget);
    expect(calls, isEmpty);
    await _enter(tester, 'vless', 'name', ' 测试节点 ');
    await _enter(tester, 'vless', 'server', 'example.test');
    final generate = find.text('生成 UUID');
    await tester.ensureVisible(generate);
    await tester.tap(generate);
    await tester.pump();
    await tester.tap(find.text('添加'));
    await tester.pump();
    expect(tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '正在处理…'),
    ).onPressed, isNull);
    final payload = calls.single['draft']! as Map<String, Object?>;
    expect(payload['name'], '测试节点');
    expect(payload['port'], 443);
    expect(payload['uuid'], matches(r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$'));
    write.complete({'ok': true, 'value': {'profile_id': 'added', 'enabled': false}});
    await tester.pumpAndSettle();
    expect(closed, NodeEditorResult.addedDisabled);
  });

  testWidgets('edit keeps hidden XHTTP fields, reports rejection and retries', (tester) async {
    final writes = <Map<String, Object?>>[];
    await _open(tester, (method, params) async {
      expect(params['id'], 'node-id');
      if (method == NodeEditorMethod.load) {
        return {'ok': true, 'value': _existing};
      }
      expect(method, NodeEditorMethod.update);
      writes.add(params['draft']! as Map<String, Object?>);
      return writes.length == 1
          ? {'ok': false, 'code': 'incompatible_core'}
          : {'ok': true, 'value': {'id': 'node-id', 'changed': true}};
    }, id: 'node-id');
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存')).onPressed, isNull);
    await _enter(tester, 'vless', 'name', ' 已改名 ');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前内核与节点的协议或参数不兼容'), findsOneWidget);
    expect(writes.single, {..._existing, 'name': '已改名'});
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('节点已保存。'), findsOneWidget);
    expect(writes, hasLength(2));
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('编辑节点'), findsNothing);
  });

  testWidgets('dirty close prompts and writable gate is rechecked at submit', (tester) async {
    var writable = true;
    await _open(tester, (method, params) async {
      expect(method, NodeEditorMethod.load);
      return {'ok': true, 'value': _existing};
    }, id: 'node-id', canWrite: () => writable);
    await _enter(tester, 'vless', 'name', '修改');
    writable = false;
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('当前无法修改节点'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('放弃修改'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('编辑节点'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('放弃'));
    await tester.pumpAndSettle();
    expect(find.text('编辑节点'), findsNothing);
  });

  testWidgets('editor delete uses the existing confirmed single-node action', (tester) async {
    var deleted = 0;
    NodeEditorResult? closed;
    await _open(tester, (method, params) async {
      expect(method, NodeEditorMethod.load);
      return {'ok': true, 'value': _existing};
    }, id: 'node-id', onDelete: () async {
      deleted++;
      return true;
    }, onClose: (result) => closed = result);
    await tester.tap(find.widgetWithText(TextButton, '删除节点'));
    await tester.pumpAndSettle();
    expect(deleted, 0);
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(deleted, 1);
    expect(closed, NodeEditorResult.deleted);
  });

  testWidgets('configured custom source suppresses node write entries when stopped', (tester) async {
    final preview = PreviewController((_) {})
      ..settings = {'runtime_source': 'singbox:custom-profile'}
      ..nodes = [ProxyNode.fromJson({'id': 'existing', 'protocol': 'vless'})];
    final search = TextEditingController();
    final focus = FocusNode();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: NodesPage(
        controller: preview,
        search: search,
        searchFocus: focus,
        favoritesOnly: false,
        onFavoritesChanged: (_) {},
        sort: NodeSort.original,
        onSort: (_) {},
        grid: false,
        onGrid: (_) {},
        onNodeEditorRequest: (_, __) => throw StateError('read-only'),
      )),
    ));
    expect(find.text('自写配置节点为只读'), findsOneWidget);
    expect(find.text('添加单节点'), findsNothing);
    expect(tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    ).enabled, isFalse);
    await tester.pumpWidget(const SizedBox());
    preview.dispose();
    search.dispose();
    focus.dispose();
  });

  test('resolves effective node core across sidecar, protocol default, override and xray fallback', () {
    const baseSettings = <String, Object?>{
      'core_type': 'singbox',
      'preferred_core_type': 'singbox',
      'multi_core_enabled': true,
      'protocol_cores': [
        {'protocol': 'vless', 'core': 'mihomo'},
      ],
      'protocol_core_defaults': [
        {'protocol': 'vless', 'core': 'xray'},
        {'protocol': 'trojan', 'core': 'xray'},
      ],
      'node_core_overrides': {
        'node-1': 'singbox',
      },
    };

    final sidecar = resolveProtocolDefaultCore('vless', baseSettings);
    expect(sidecar, const ResolvedNodeCore('mihomo', EffectiveCoreSource.sidecarDelegation));
    expect(formatFollowProtocolCoreLabel(sidecar), '跟随协议默认（副内核委托：Mihomo）');

    final protoDefault = resolveProtocolDefaultCore('trojan', baseSettings);
    expect(protoDefault, const ResolvedNodeCore('xray', EffectiveCoreSource.protocolDefault));
    expect(formatFollowProtocolCoreLabel(protoDefault), '跟随协议默认（协议指定：Xray）');

    final disabledMulti = resolveProtocolDefaultCore('vless', {
      ...baseSettings,
      'multi_core_enabled': false,
    });
    expect(disabledMulti, const ResolvedNodeCore('xray', EffectiveCoreSource.protocolDefault));

    final nodeOverride = resolveEffectiveNodeCore(
      nodeId: 'node-1',
      protocol: 'vless',
      settings: baseSettings,
    );
    expect(nodeOverride, const ResolvedNodeCore('singbox', EffectiveCoreSource.nodeOverride));

    final xrayFallback = resolveProtocolDefaultCore('hysteria2', const {
      'core_type': 'xray',
      'preferred_core_type': 'xray',
    });
    expect(xrayFallback, const ResolvedNodeCore('singbox', EffectiveCoreSource.mainCore));
    expect(formatFollowProtocolCoreLabel(xrayFallback), '跟随协议默认（主内核：sing-box）');
  });

  testWidgets('editor follow-protocol label updates live when switching protocol', (tester) async {
    await _open(
      tester,
      (_, __) async => {'ok': true},
      settings: const {
        'core_type': 'xray',
        'preferred_core_type': 'xray',
        'protocol_core_defaults': [
          {'protocol': 'vless', 'core': 'xray'},
        ],
      },
    );
    expect(find.text('跟随协议默认（协议指定：Xray）'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('node-editor-select-protocol')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hysteria2').last);
    await tester.pumpAndSettle();

    expect(find.text('跟随协议默认（主内核：sing-box）'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('password field shows plaintext by default and toggles obscureText via eye icon', (tester) async {
    await _open(
      tester,
      (method, params) async {
        expect(method, NodeEditorMethod.load);
        return {
          'ok': true,
          'value': {
            'protocol': 'hysteria2',
            'name': 'HY2 Test',
            'server': 'example.test',
            'port': 443,
            'password': 'my-secret-password',
            'tls': true,
          },
        };
      },
      id: 'hy2-id',
    );

    final fieldFinder = find.byKey(const ValueKey('node-editor-hysteria2-password'));
    final editableFinder = find.descendant(
      of: fieldFinder,
      matching: find.byType(EditableText),
    );
    expect(find.text('my-secret-password'), findsOneWidget);
    expect(tester.widget<EditableText>(editableFinder).obscureText, isFalse);

    final toggle = find.byKey(const ValueKey('node-editor-toggle-password'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(editableFinder).obscureText, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(editableFinder).obscureText, isFalse);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('nodes page renders delegated and protocol core badges in grid and list without overflow', (tester) async {
    final preview = PreviewController((_) {})
      ..settings = {
        'core_type': 'singbox',
        'multi_core_enabled': true,
        'protocol_cores': [
          {'protocol': 'vless', 'core': 'xray'},
        ],
        'protocol_core_defaults': [
          {'protocol': 'trojan', 'core': 'mihomo'},
        ],
      }
      ..nodes = [
        ProxyNode.fromJson({
          'id': 'n1',
          'name': 'HK VLESS Node With Long Title',
          'protocol': 'vless',
          'subscription_name': 'Long Subscription Name',
        }),
        ProxyNode.fromJson({
          'id': 'n2',
          'name': 'JP Trojan Node',
          'protocol': 'trojan',
          'subscription_name': 'Sub B',
        }),
      ];
    final search = TextEditingController();
    final focus = FocusNode();

    for (final useGrid in [true, false]) {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: NodesPage(
            controller: preview,
            search: search,
            searchFocus: focus,
            favoritesOnly: false,
            onFavoritesChanged: (_) {},
            sort: NodeSort.original,
            onSort: (_) {},
            grid: useGrid,
            onGrid: (_) {},
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('Xray'), findsOneWidget);
      expect(find.text('Mihomo'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    await tester.pumpWidget(const SizedBox());
    preview.dispose();
    search.dispose();
    focus.dispose();
  });
}
