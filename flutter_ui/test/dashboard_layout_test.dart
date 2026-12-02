import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/appearance.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/dashboard.dart';
import 'package:satelite_flutter/dashboard_metrics.dart';
import 'package:satelite_flutter/preview_controller.dart';
import 'package:satelite_flutter/service_status_card.dart';

void main() {
  testWidgets('desktop places service and rate cards to the right of status', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 1040);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final controller = PreviewController((_) {});
    addTearDown(controller.dispose);
    controller.status.value = ProxyStatus.fromJson({
      'running': false,
      'core_type': 'singbox',
      'mixed_port': 42080,
      'capture_mode': 'off',
      'outbound_mode': 'rule',
      'auto_select': 'off',
    });
    await tester.pumpWidget(MaterialApp(
      theme: previewTheme(dark: true),
      home: Scaffold(body: Align(
        alignment: Alignment.centerRight,
        child: SizedBox(width: 691, child: DashboardPage(
          controller: controller, openNodes: () {},
        )),
      )),
    ));
    final power = find.byKey(const ValueKey('proxy-power'));
    final rates = find.byType(DashboardRates);
    final service = find.byType(ServiceStatusCard);
    expect(tester.getTopLeft(rates).dx, greaterThan(tester.getTopRight(power).dx));
    expect(tester.getTopLeft(service).dy, greaterThan(tester.getBottomLeft(rates).dy));
    for (final key in ['core', 'network', 'profile', 'system']) {
      expect(find.byKey(ValueKey('dashboard-$key-card')), findsOneWidget);
    }
    final coreCard = find.byKey(const ValueKey('dashboard-core-card'));
    final networkCard = find.byKey(const ValueKey('dashboard-network-card'));
    final profileCard = find.byKey(const ValueKey('dashboard-profile-card'));
    final systemCard = find.byKey(const ValueKey('dashboard-system-card'));
    expect(tester.getBottomLeft(coreCard).dy, closeTo(tester.getBottomLeft(networkCard).dy, 0.5));
    expect(tester.getBottomLeft(profileCard).dy, closeTo(tester.getBottomLeft(systemCard).dy, 0.5));
    expect(tester.getTopRight(coreCard).dx, closeTo(tester.getTopRight(profileCard).dx, 0.5));
    expect(tester.getTopRight(service).dx, closeTo(tester.getTopRight(networkCard).dx, 0.5));
    expect(find.byType(DashboardMetrics), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow desktop stacks status, rates and services', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(560, 1000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = PreviewController((_) {});
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: DashboardPage(
      controller: controller, openNodes: () {},
    ))));
    final power = find.byKey(const ValueKey('proxy-power'));
    final rates = find.byType(DashboardRates);
    final service = find.byType(ServiceStatusCard);
    expect(tester.getTopLeft(rates).dy, greaterThan(tester.getBottomLeft(power).dy));
    expect(tester.getTopLeft(service).dy, greaterThan(tester.getBottomLeft(rates).dy));
    expect(tester.takeException(), isNull);
  });
}
