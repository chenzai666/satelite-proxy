import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/profiles_page.dart';

const _report = <String, Object?>{
  'name': '测试订阅',
  'skipped': <Object?>[],
};

Map<String, Object?> _snapshot({
  bool customSelected = false,
  bool running = false,
  bool withProfiles = false,
  String remoteName = '测试订阅',
}) => {
  'offset': 0,
  'total': withProfiles ? 2 : 0,
  'active_count': withProfiles ? 1 : 0,
  'remote_count': withProfiles ? 1 : 0,
  'mix_mode': false,
  'running': running,
  'profiles': [
    if (withProfiles) ...[
      {
        'id': 'remote',
        'name': remoteName,
        'active': !customSelected,
        'source_kind': 'url',
        'source_display': '链接订阅',
        'node_count': 2,
        'skipped_count': 0,
        'last_update': 0,
        'auto_update': true,
        'auto_update_interval_min': 1440,
      },
      {
        'id': 'custom',
        'name': '测试自写配置',
        'active': customSelected,
        'source_kind': 'custom',
        'source_display': '自写配置',
        'custom_kind': 'sing-box',
        'node_count': 0,
        'skipped_count': 0,
        'last_update': 0,
        'auto_update': false,
        'auto_update_interval_min': 1440,
      },
    ],
  ],
};

Widget _app(
  ProfilesRequest request, {
  ProfileFilePicker? onPickFile,
  String? applyStatus,
  int? backgroundRevision,
}) => MaterialApp(
  home: Scaffold(
    body: ProfilesPage(
      request: request,
      onPickFile: onPickFile,
      configApplyStatus: applyStatus,
      backgroundSubscriptionRevision: backgroundRevision,
    ),
  ),
);

void main() {
  testWidgets('a background refresh reloads the stopped profile page once', (tester) async {
    var reads = 0;
    var name = '旧订阅';
    Future<Object?> request(ProfilesMethod method, Map<String, Object?> params) async {
      expect(method, ProfilesMethod.list);
      reads++;
      return _snapshot(withProfiles: true, remoteName: name);
    }

    await tester.pumpWidget(_app(request, backgroundRevision: 0));
    await tester.pumpAndSettle();
    expect(reads, 1);
    expect(find.text('旧订阅'), findsOneWidget);
    name = '新订阅';
    await tester.pumpWidget(_app(request, backgroundRevision: 1));
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(find.text('新订阅'), findsOneWidget);
    await tester.pumpWidget(_app(request, backgroundRevision: 1));
    await tester.pumpAndSettle();
    expect(reads, 2);
  });

  testWidgets('URL import forwards the formal defaults', (tester) async {
    Map<String, Object?>? submitted;
    await tester.pumpWidget(_app((method, params) async {
      if (method == ProfilesMethod.importUrl) {
        submitted = params;
        return _report;
      }
      expect(method, ProfilesMethod.list);
      return _snapshot();
    }));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加配置'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, '订阅链接'),
      ' https://example.invalid/subscription ',
    );
    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();

    expect(submitted, {
      'name': null,
      'url': 'https://example.invalid/subscription',
      'via_proxy': false,
      'auto_update': true,
      'auto_update_interval_min': 1440,
      'user_agent': null,
    });
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('file selection previews the body before local import', (
    tester,
  ) async {
    const path = r'C:\fixture\nodes.yaml';
    final calls = <(ProfilesMethod, Map<String, Object?>)>[];
    await tester.pumpWidget(_app((method, params) async {
      calls.add((method, params));
      return switch (method) {
        ProfilesMethod.list => _snapshot(),
        ProfilesMethod.readImportFile => 'original contents',
        ProfilesMethod.importText => _report,
        _ => throw StateError('Unexpected method ${method.wireName}'),
      };
    }, onPickFile: () async => path));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加配置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地配置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择文件'));
    await tester.pumpAndSettle();

    final body = find.widgetWithText(TextField, '配置正文');
    expect(tester.widget<TextField>(body).controller?.text, 'original contents');
    expect(calls.last.$1, ProfilesMethod.readImportFile);
    expect(calls.last.$2, {'path': path});
    await tester.enterText(body, ' edited contents ');
    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();

    expect(calls.map((call) => call.$1), [
      ProfilesMethod.list,
      ProfilesMethod.readImportFile,
      ProfilesMethod.importText,
      ProfilesMethod.list,
    ]);
    expect(calls[2].$2, {'name': null, 'content': 'edited contents'});
  });

  testWidgets('running proxy supports refresh and custom source selection', (
    tester,
  ) async {
    var customSelected = false;
    final calls = <ProfilesMethod>[];
    Future<Object?> request(
      ProfilesMethod method,
      Map<String, Object?> params,
    ) async {
      calls.add(method);
      if (method == ProfilesMethod.refresh) {
        expect(params, {'id': 'remote'});
        return _report;
      }
      if (method == ProfilesMethod.activate) {
        expect(params, {'id': 'custom', 'offset': 0});
        customSelected = true;
      } else {
        expect(method, ProfilesMethod.list);
      }
      return _snapshot(
        running: true,
        customSelected: customSelected,
        withProfiles: true,
      );
    }

    await tester.pumpWidget(_app(request));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('刷新订阅'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('选用').last);
    await tester.tap(find.text('选用').last);
    await tester.pumpAndSettle();
    expect(customSelected, isTrue);
    expect(calls, [
      ProfilesMethod.list,
      ProfilesMethod.refresh,
      ProfilesMethod.list,
      ProfilesMethod.activate,
    ]);

    await tester.pumpWidget(_app(request, applyStatus: 'restarting'));
    await tester.pumpAndSettle();
    expect(find.text('正在应用配置到内核…'), findsOneWidget);
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '选用').last)
          .onPressed,
      isNull,
    );
    await tester.pumpWidget(_app(request, applyStatus: 'error'));
    await tester.pumpAndSettle();
    expect(find.text('配置已保存，应用到内核失败。'), findsOneWidget);
    expect(calls.last, ProfilesMethod.list);
  });

  testWidgets('editing a URL keeps stored update preferences', (tester) async {
    Map<String, Object?>? submitted;
    await tester.pumpWidget(_app((method, params) async {
      switch (method) {
        case ProfilesMethod.list:
          return _snapshot(withProfiles: true);
        case ProfilesMethod.editGet:
          expect(params, {'id': 'remote'});
          return {
            'name': '测试订阅',
            'source_kind': 'url',
            'url': 'https://example.invalid/subscription',
            'via_proxy': true,
            'auto_update': true,
            'auto_update_interval_min': 83,
            'user_agent': 'test-agent',
          };
        case ProfilesMethod.update:
          submitted = params;
          return _report;
        default:
          throw StateError('Unexpected method ${method.wireName}');
      }
    }));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(submitted, {
      'id': 'remote',
      'kind': 'url',
      'name': '测试订阅',
      'url': 'https://example.invalid/subscription',
      'via_proxy': true,
      'auto_update': true,
      'auto_update_interval_min': 83,
      'user_agent': 'test-agent',
    });
  });
}
