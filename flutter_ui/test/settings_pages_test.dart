import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/app_settings_page.dart';
import 'package:satelite_flutter/backend.dart' show CoreDownloadProgress;
import 'package:satelite_flutter/core_settings_page.dart';
import 'package:satelite_flutter/dashboard_appearance.dart';
import 'package:satelite_flutter/dns_settings_page.dart';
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

  testWidgets('core settings hides GeoData actions, supports app update check, and shows determinate download progress', (tester) async {
    _desktop(tester);
    final progress = ValueNotifier<CoreDownloadProgress?>(null);
    addTearDown(progress.dispose);
    String? openedUrl;
    var exitCalled = false;
    final calls = <String>[];
    await tester.pumpWidget(_host(CoreSettingsPage(
      settings: const {'core_type': 'singbox'},
      downloadProgress: progress,
      onOpenReleaseUrl: (url) async => openedUrl = url,
      onApplyAppUpdateExit: () async => exitCalled = true,
      request: (method, params) async {
        calls.add(method);
        if (method == 'core_app_update') {
          expect(params['current_version'], kPreviewAppVersion);
          expect(params['force'], isTrue);
          return {
            'current_version': kPreviewAppVersion,
            'latest_version': '0.3.7',
            'update_available': true,
            'cached': false,
            'checked_at': 1796180000,
            'release_url': 'https://github.com/chenzai666/satelite-proxy/releases/tag/flutter-preview-v0.3.7',
            'platform': 'windows-amd64',
          };
        }
        if (method == 'core_app_download') {
          expect(params['version'], '0.3.7');
          return {'version': '0.3.7', 'mode': 'installer', 'sha256': 'a' * 64};
        }
        if (method == 'core_app_apply') {
          expect(params['version'], '0.3.7');
          expect(params['ui_pid'], isA<int>());
          return {'launched': true, 'mode': 'installer', 'version': '0.3.7'};
        }
        expect(method, 'core_list');
        return {
          'app_install_mode': 'installer',
          'cores': [
            {
              'kind': 'singbox',
              'installed': true,
              'version': 'v1.13.15',
              'source': 'bundled',
              'bundled_version': 'v1.13.15',
              'factory_version': 'v1.13.15',
              'platform': 'windows-amd64',
            },
            {
              'kind': 'xray',
              'installed': true,
              'version': 'v26.1.0',
              'source': 'downloaded',
              'factory_version': 'v26.1.0',
            },
            {
              'kind': 'mihomo',
              'installed': true,
              'version': 'v1.19.34',
              'source': 'downloaded',
              'factory_version': 'v1.19.30',
            },
          ],
        };
      },
    )));
    await tester.pumpAndSettle();

    expect(find.text('软件版本'), findsOneWidget);
    expect(find.text('v$kPreviewAppVersion'), findsOneWidget);
    expect(find.textContaining('安装版'), findsOneWidget);
    expect(find.text('sing-box'), findsOneWidget);
    expect(find.text('Xray'), findsOneWidget);
    expect(find.text('mihomo'), findsOneWidget);
    expect(find.text('查看 GeoData'), findsNothing);
    expect(find.text('更新 GeoData'), findsNothing);

    await tester.tap(find.widgetWithText(OutlinedButton, '检查更新').first);
    await tester.pumpAndSettle();

    expect(find.text('发现新版本'), findsOneWidget);
    expect(find.text('最新版本 v0.3.7'), findsOneWidget);
    await tester.tap(find.text('前往发布页'));
    await tester.pumpAndSettle();
    expect(
      openedUrl,
      'https://github.com/chenzai666/satelite-proxy/releases/tag/flutter-preview-v0.3.7',
    );

    progress.value = const CoreDownloadProgress(
      kind: 'app',
      stage: 'downloading',
      downloaded: 15728640,
      total: 31457280,
      percent: 50,
      viaProxy: true,
    );
    await tester.pump();
    expect(find.text('Satelite Flutter · 正在下载安装包…'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('15.0 MB / 30.0 MB'), findsOneWidget);
    expect(find.text('经代理'), findsOneWidget);
    expect(find.text('下载中 50%'), findsOneWidget);
    progress.value = null;
    await tester.pump();

    await tester.tap(find.text('一键更新'));
    await tester.pumpAndSettle();
    expect(calls, containsAllInOrder(['core_list', 'core_app_update', 'core_app_download', 'core_app_apply']));
    expect(exitCalled, isTrue);

    progress.value = const CoreDownloadProgress(
      kind: 'singbox',
      stage: 'downloading',
      downloaded: 12582912,
      total: 30000000,
      percent: 42,
      viaProxy: true,
    );
    await tester.pump();

    expect(find.text('sing-box · 正在下载…'), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('12.0 MB / 28.6 MB'), findsOneWidget);
    expect(find.text('经代理'), findsOneWidget);
    expect(find.text('下载中 42%'), findsOneWidget);
    expect(
      tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value,
      closeTo(0.42, 0.001),
    );

    progress.value = const CoreDownloadProgress(
      kind: 'singbox',
      stage: 'assets',
      downloaded: 0,
      viaProxy: false,
    );
    await tester.pump();

    expect(find.text('sing-box · 正在获取运行时资源…'), findsOneWidget);
    expect(find.text('获取资源…'), findsOneWidget);
    expect(
      tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value,
      isNull,
    );
  });

  testWidgets('dns diagnostic renders high-contrast status card and filters EDNS pseudo-records', (tester) async {
    _desktop(tester);
    var failLookup = false;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: DnsSettingsPage(
          request: (method, params) async {
            if (method == 'dns_get') {
              return {
                'hijack': true,
                'dns_final': 'remote',
                'remote_dns': <String>[],
                'cache': true,
                'fake_ip': {
                  'enabled': true,
                  'inet4_range': '198.18.0.0/15',
                  'inet6_enabled': false,
                  'inet6_range': 'fc00::/18',
                  'bypass': <String>[],
                },
              };
            }
            if (method == 'dns_test_lookup') {
              return failLookup
                  ? {
                      'domain': 'bad.invalid',
                      'ok': false,
                      'elapsed_ms': 12,
                      'addrs': <String>[],
                      'error': 'NXDOMAIN',
                    }
                  : {
                      'domain': 'www.baidu.com',
                      'ok': true,
                      'elapsed_ms': 7,
                      'addrs': <String>['39.156.70.239'],
                      'note': '系统解析结果（非 sing-box 查询路径）',
                    };
            }
            if (method == 'dns_diagnose') {
              return {
                'core_type': 'singbox',
                'results': [
                  {
                    'path': {
                      'matched_by': '规则集「CN 大陆域名及 IP · China」（后缀 baidu.com）',
                      'approx': false,
                      'servers': ['系统解析 (dns-local)'],
                      'via_proxy': false,
                    },
                    'query': {
                      'status_text': 'NOERROR',
                      'elapsed_ms': 7,
                      'answers': [
                        {'name': '.', 'data': '; EDNS: version 0; flags:; udp: 16384'},
                        {'name': 'www.baidu.com.', 'data': '39.156.70.239'},
                      ],
                    },
                  },
                ],
                'notes': <String>[],
              };
            }
            throw StateError('Unexpected IPC $method');
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, '测试'));
    await tester.pumpAndSettle();

    expect(find.text('成功'), findsOneWidget);
    expect(find.text('7 ms'), findsOneWidget);
    expect(find.text('39.156.70.239'), findsOneWidget);
    expect(find.textContaining('内核 DNS 路径：'), findsOneWidget);
    expect(find.textContaining('; EDNS:'), findsNothing);
    expect(find.text('www.baidu.com. → 39.156.70.239'), findsOneWidget);

    failLookup = true;
    await tester.tap(find.widgetWithText(FilledButton, '测试'));
    await tester.pumpAndSettle();

    expect(find.text('失败'), findsOneWidget);
    expect(find.text('NXDOMAIN'), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, '编辑').first);
    await tester.pumpAndSettle();

    expect(find.text('远程 DNS 服务器'), findsOneWidget);
    expect(find.text('远程加密 DNS'), findsOneWidget);
    expect(
      find.textContaining('https://9.9.9.9/dns-query'),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
  });
}
