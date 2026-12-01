import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/app_settings_page.dart';
import 'package:satelite_flutter/dashboard_appearance.dart';
import 'package:satelite_flutter/network_settings_page.dart';

const _settings = <String, Object?>{
  'mixed_port': 42080,
  'api_port': 42090,
  'probe_url': 'https://example.test/',
  'extra_inbounds': <Map<String, Object?>>[],
};

Widget _host(Widget page) => MaterialApp(home: Scaffold(body: page));
const _settle = Duration(milliseconds: 650);
final _mixed = find.byKey(const ValueKey('mixed_port'));
final _api = find.byKey(const ValueKey('api_port'));
final _lan = find.byKey(const ValueKey('allow_lan'));

void _desktop(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 1000);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  testWidgets('port edits are validated and saved together with restart', (tester) async {
    _desktop(tester);
    final saves = <Map<String, Object?>>[];
    await tester.pumpWidget(_host(NetworkSettingsPage(
      settings: _settings,
      request: (_, params) async => throw StateError('Unexpected IPC'),
      onSettingsChanged: (_) {},
      busy: false,
      onSave: (patch, {required restart}) async {
        expect(restart, isTrue);
        saves.add(patch);
        return {..._settings, ...patch};
      },
    )));

    await tester.enterText(_mixed, '0');
    await tester.pump(_settle);
    expect(find.text('Mixed 入站端口应为 1–65535'), findsOneWidget);
    await tester.enterText(_mixed, '42090');
    await tester.pump(_settle);
    expect(find.text('端口 42090 与其他监听端口冲突'), findsOneWidget);
    expect(saves, isEmpty);

    await tester.enterText(_api, '42190');
    await tester.tap(_lan);
    await tester.pump(const Duration(milliseconds: 599));
    expect(saves, isEmpty);
    await tester.pump(const Duration(milliseconds: 2));
    expect(saves, [
      {'mixed_port': 42090, 'api_port': 42190, 'allow_lan': true},
    ]);
    await tester.pumpAndSettle();
  });

  testWidgets('a newer input survives an in-flight save and failure does not loop', (tester) async {
    _desktop(tester);
    final saves = <Map<String, Object?>>[];
    final first = Completer<Map<String, Object?>>();
    await tester.pumpWidget(_host(NetworkSettingsPage(
      settings: _settings,
      request: (_, params) async => throw StateError('Unexpected IPC'),
      onSettingsChanged: (_) {},
      busy: false,
      onSave: (patch, {required restart}) async {
        saves.add(patch);
        if (saves.length == 1) return first.future;
        throw StateError('occupied');
      },
    )));

    await tester.enterText(_mixed, '42180');
    await tester.pump(_settle);
    await tester.enterText(_mixed, '42280');
    first.complete({..._settings, 'mixed_port': 42180});
    await tester.pump();
    await tester.pump(_settle);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));

    expect(saves, [
      {'mixed_port': 42180},
      {'mixed_port': 42280},
    ]);
    expect(tester.widget<TextField>(_mixed).controller!.text, '42280');
    expect(find.textContaining('occupied'), findsOneWidget);
  });

  testWidgets('custom config gates generated options but leaves UWP usable', (tester) async {
    _desktop(tester);
    final requests = <String>[];
    await tester.pumpWidget(_host(NetworkSettingsPage(
      settings: {..._settings, 'runtime_source': 'singbox:existing'},
      request: (method, params) async {
        requests.add(method);
        expect(params, isEmpty);
        return {'packages': 4, 'applied': 3, 'failed': 1};
      },
      onSettingsChanged: (_) {},
      busy: false,
      onSave: (_, {required restart}) async => throw StateError('Unexpected save'),
    )));
    expect(tester.widget<TextField>(_mixed).enabled, isFalse);
    expect(tester.widget<SwitchListTile>(_lan).onChanged, isNull);
    expect(tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('add_extra_inbound')),
    ).onPressed, isNull);
    expect(tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('regenerate_api_secret')),
    ).onPressed, isNull);
    await tester.tap(find.text('解除限制'));
    await tester.pumpAndSettle();
    expect(requests, ['enable_uwp_loopback']);
    expect(find.text('已处理 3/4 个 UWP 包，失败 1 个'), findsOneWidget);
  });

  testWidgets('app settings use separate shared and appearance save paths', (tester) async {
    _desktop(tester);
    final saved = <Map<String, Object?>>[];
    final visual = <Map<String, Object?>>[];
    await tester.pumpWidget(_host(AppSettingsPage(
      settings: {..._settings, 'runtime_source': 'singbox:existing'},
      appearance: const DashboardAppearance(),
      onSave: (patch, {required restart}) async {
        expect(restart, isFalse);
        saved.add(patch);
        return {..._settings, ...patch};
      },
      onAppearance: (patch) async => visual.add(patch),
      busy: false,
    )));
    final process = find.byKey(const ValueKey('find_process'));
    expect(tester.widget<SwitchListTile>(process).onChanged, isNull);
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(saved, [{'locale': 'en'}]);
    expect(visual, [{'theme': 'aerospace'}]);
  });
}
