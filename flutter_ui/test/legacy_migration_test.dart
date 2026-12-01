import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/legacy_migration.dart';

void main() {
  testWidgets('a populated preview skips the migration dialog', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => LegacyMigrationDialog.show(
              context,
              request: (
                method, {
                params,
                timeout,
                disconnectOnTimeout = true,
              }) async {
                calls.add(method);
                return {'available': false, 'installedAvailable': true};
              },
            ),
            child: const Text('启动'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('启动'));
    await tester.pumpAndSettle();
    expect(calls, ['migration_status']);
    expect(find.byType(LegacyMigrationDialog), findsNothing);
  });

  testWidgets('requires an explicit source, reports failure, and allows retry', (
    tester,
  ) async {
    final calls = <Map<String, Object?>>[];
    final pending = Completer<Object?>();
    await tester.pumpWidget(
      MaterialApp(
        home: LegacyMigrationDialog(
          installedAvailable: true,
          chooseDirectory: () async => r'C:\Synthetic Portable',
          choosePreferences: () async => {'nodes.viewMode': 'grid'},
          request: (
            method, {
            params,
            timeout,
            disconnectOnTimeout = true,
          }) async {
            expect(method, 'migration_import');
            expect(timeout, isNull);
            calls.add(params!);
            if (calls.length == 1) return pending.future;
            return {'imported': true, 'warnings': ['预览资料已就绪。']};
          },
        ),
      ),
    );
    final import = find.widgetWithText(FilledButton, '复制并迁移');
    expect(tester.widget<FilledButton>(import).onPressed, isNull);
    await tester.tap(find.text('正式版便携目录'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(import).onPressed, isNull);
    await tester.tap(find.text('选择包含 portable.flag 的文件夹'));
    await tester.pumpAndSettle();
    final preferences = find.text('选用 WebView2 界面偏好 JSON（可选）');
    await tester.ensureVisible(preferences);
    await tester.tap(preferences);
    await tester.pumpAndSettle();
    await tester.tap(import);
    await tester.pump();
    expect(tester.widget<FilledButton>(import).onPressed, isNull);
    expect(tester.widget<TextButton>(
      find.widgetWithText(TextButton, '跳过迁移'),
    ).onPressed, isNull);
    expect(calls.single, {
      'source': 'portable',
      'portablePath': r'C:\Synthetic Portable',
      'uiPreferences': {'nodes.viewMode': 'grid'},
    });
    pending.complete({'imported': false, 'message': '请先退出正式版。'});
    await tester.pumpAndSettle();
    expect(find.text('请先退出正式版。'), findsOneWidget);
    await tester.tap(import);
    await tester.pumpAndSettle();
    expect(calls, hasLength(2));
    expect(find.text('预览资料已就绪。'), findsOneWidget);
    expect(find.text('进入预览'), findsOneWidget);
  });
}
