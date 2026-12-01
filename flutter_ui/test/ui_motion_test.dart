import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/appearance.dart';
import 'package:satelite_flutter/dashboard_appearance.dart';
import 'package:satelite_flutter/dashboard_visual.dart';
import 'package:satelite_flutter/preview_controller.dart';
import 'package:satelite_flutter/settings_page.dart';
import 'package:satelite_flutter/ui_motion.dart';

Widget _host(
  Widget child, {
  required UiMotion mode,
  required bool systemReduced,
}) {
  final reduced = mode.reduce(systemReduced);
  return MaterialApp(
    theme: previewMotionTheme(previewTheme(), reduced: reduced),
    builder: (context, navigator) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: systemReduced),
      child: PreviewMotionScope(
        reduced: reduced,
        standard: mode == UiMotion.standard,
        child: navigator!,
      ),
    ),
    home: Scaffold(body: child),
  );
}

void main() {
  for (final (mode, systemReduced, reduced) in const [
    (UiMotion.standard, false, false),
    (UiMotion.standard, true, false),
    (UiMotion.system, false, false),
    (UiMotion.system, true, true),
    (UiMotion.reduced, false, true),
    (UiMotion.reduced, true, true),
  ]) {
    testWidgets('${mode.name} when systemReduced=$systemReduced', (tester) async {
      final dispatcher = tester.platformDispatcher;
      dispatcher.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(
        disableAnimations: systemReduced,
      );
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      const page = ValueKey('motion-page');
      late BuildContext routeContext;
      await tester.pumpWidget(_host(
        Builder(builder: (context) {
          routeContext = context;
          return const PreviewPageTransition(key: page, child: Text('page'));
        }),
        mode: mode,
        systemReduced: systemReduced,
      ));

      final opacity = find.descendant(of: find.byKey(page), matching: find.byType(Opacity));
      double progress() => tester.widget<Opacity>(opacity).opacity;
      expect(progress(), reduced ? 1 : 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(progress(), reduced ? 1 : inExclusiveRange(0, 1));
      await tester.pumpAndSettle();
      expect(progress(), 1);

      expect(PreviewMotion.popupStyle(routeContext).duration,
          reduced ? Duration.zero : PreviewMotion.surface);
      expect(PreviewMotion.dialogStyle(routeContext).duration,
          reduced ? Duration.zero : PreviewMotion.dialog);
      final route = MaterialPageRoute<void>(builder: (_) => const Text('next'));
      Navigator.of(routeContext).push(route);
      await tester.pumpAndSettle();
      expect(route.transitionDuration, reduced ? Duration.zero : PreviewMotion.page);
    });
  }

  testWidgets('settings tabs update filled icons and apply the selected motion mode', (tester) async {
    final controller = PreviewController((_) {});
    addTearDown(controller.dispose);
    controller.setSettingsSnapshot({'locale': 'en', 'mixed_port': 42080});
    final page = SettingsPage(controller: controller);
    final content = find.byType(PreviewPageTransition);
    final opacity = find.descendant(of: content, matching: find.byType(Opacity)).first;
    double progress() => tester.widget<Opacity>(opacity).opacity;

    await tester.pumpWidget(_host(page, mode: UiMotion.standard, systemReduced: true));
    expect(progress(), 1);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
    expect(find.byIcon(Icons.settings_ethernet_outlined), findsOneWidget);

    await tester.tap(find.text('Ports'));
    await tester.pump();
    expect(progress(), 0);
    expect(find.byIcon(Icons.settings_outlined), findsOneWidget);
    expect(find.byIcon(Icons.settings_ethernet_rounded), findsOneWidget);

    await tester.pumpWidget(_host(page, mode: UiMotion.system, systemReduced: true));
    expect(progress(), 1);
    await tester.tap(find.text('App'));
    await tester.pump();
    expect(progress(), 1);
  });

  testWidgets('GlassSeg slides for an acknowledged click and snaps for refreshed state', (tester) async {
    late StateSetter update;
    var selection = 'a';
    final groups = find.byType(PreviewGlassSegments<String>);
    final indicator = find.descendant(of: groups, matching: find.byType(FractionallySizedBox));
    double position() => (tester.widget<FractionallySizedBox>(indicator).alignment as AlignmentDirectional).start;
    final group = StatefulBuilder(builder: (context, setState) {
      update = setState;
      return SizedBox(
        width: 240,
        child: PreviewGlassSegments<String>(
          options: const ['a', 'b', 'c'],
          selection: selection,
          label: (value) => value,
          semanticId: (value) => value,
          groupLabel: 'mode',
          onSelected: (value) async => update(() => selection = value),
        ),
      );
    });
    await tester.pumpWidget(_host(group, mode: UiMotion.standard, systemReduced: true));
    expect(position(), -1);

    update(() => selection = 'b');
    await tester.pump();
    expect(position(), 0);
    await tester.tap(find.text('c'));
    await tester.pump();
    expect(position(), 0);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(position(), inExclusiveRange(0, 1));

    await tester.pumpWidget(_host(group, mode: UiMotion.reduced, systemReduced: false));
    expect(position(), 1);
    await tester.tap(find.text('a'));
    await tester.pump();
    expect(position(), -1);
  });

  testWidgets('ambient loop pauses when hidden and snaps to static when reduced', (tester) async {
    var visible = true;
    var mode = UiMotion.standard;
    const ambient = DashboardCardAmbient(tone: Colors.teal, running: true);
    final painted = find.descendant(
      of: find.byWidget(ambient), matching: find.byType(CustomPaint),
    );
    Widget app() => _host(
      TickerMode(enabled: visible, child: const SizedBox.square(dimension: 220, child: ambient)),
      mode: mode,
      systemReduced: true,
    );

    await tester.pumpWidget(app());
    final painter = tester.widget<CustomPaint>(painted).painter!;
    final ticks = ValueNotifier(0);
    void countTick() => ticks.value++;
    painter.addListener(countTick);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(ticks.value, greaterThan(0));

    visible = false;
    await tester.pumpWidget(app());
    final stopped = ticks.value;
    await tester.pump(const Duration(milliseconds: 40));
    expect(ticks.value, stopped);

    visible = true;
    mode = UiMotion.system;
    await tester.pumpWidget(app());
    await tester.pump(const Duration(milliseconds: 40));
    expect(ticks.value, stopped);
    painter.removeListener(countTick);
    ticks.dispose();
  });
}
