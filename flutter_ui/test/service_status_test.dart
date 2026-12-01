import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/service_status.dart';
import 'package:satelite_flutter/service_status_card.dart';
import 'package:satelite_flutter/ui_motion.dart';

const _titles = <String, String>{
  'google': 'Google',
  'github': 'GitHub',
  'youtube': 'YouTube',
  'chatgpt': 'ChatGPT',
  'claude': 'Claude',
  'gemini': 'Gemini',
  'netflix': 'Netflix',
  'disney': 'Disney+',
  'prime': 'Prime Video',
  'spotify': 'Spotify',
  'tiktok': 'TikTok',
  'discord': 'Discord',
  'bilibili': '哔哩哔哩 bilibili',
};

const _checkedAt = 1796086800000;
const _primaryIp = '2001:db8::8';
const _auxiliaryIp = '198.51.100.9';
const _primaryRule = 'chatgpt.fixture.test';
const _auxiliaryRule = 'trace.fixture.test';

String _fixtureHost(ServiceId id) => '${id.name}.fixture.test';
String _fixtureIp(ServiceId id) => '192.0.2.${id.index + 10}';

List<ServiceId> _ids(List<String> names) =>
    names.map(ServiceId.values.byName).toList();

const _defaults = ['google', 'github'];

Map<String, Object?> _selection(List<ServiceId> ids) => {
      'ids': [for (final id in ids) id.name],
    };

// Mirrors the result payload of check_service_status, including optional fields
// omitted for ordinary reachability probes and the two distinct ChatGPT routes.
Map<String, Object?> _batch(
  List<ServiceId> ids, {
  int latencyMs = 417,
}) {
  return {
    'checkedAt': _checkedAt,
    'viaProxy': true,
    'results': [
      for (final id in ids)
        {
          'id': id.name,
          'status': _defaults.contains(id.name) ? 'reachable' : 'available',
          'latencyMs': latencyMs,
          'httpStatus': id.name == 'chatgpt' ? 403 : 200,
          'checkedAt': _checkedAt,
          'viaProxy': true,
          'checkKind': _defaults.contains(id.name)
              ? 'reachability'
              : 'availability',
          if (id.name == 'chatgpt') ...{
            'region': 'US',
            'reason': 'expected_denial',
            'routes': [
              {
                'role': 'primary',
                'host': _primaryRule,
                'matchStatus': 'matched',
                'chains': ['US-AI', '服务分流'],
                'rule': 'Domain',
                'rulePayload': _primaryRule,
                'outboundTag': 'US-AI',
                'exitIp': _primaryIp,
                'exitSource': 'pinned_outbound_probe',
                'exitCached': false,
              },
              {
                'role': 'auxiliary',
                'host': _auxiliaryRule,
                'matchStatus': 'matched',
                'chains': ['DIRECT'],
                'rule': 'DomainSuffix',
                'rulePayload': _auxiliaryRule,
                'outboundTag': 'DIRECT',
                'exitIp': _auxiliaryIp,
                'exitSource': 'service_response',
              },
            ],
          } else
            'routes': [
              {
                'role': 'primary',
                'host': _fixtureHost(id),
                'matchStatus': 'matched',
                'chains': ['node-${id.name}', '分流'],
                'rule': 'Domain',
                'rulePayload': _fixtureHost(id),
                'outboundTag': 'node-${id.name}',
                'exitIp': _fixtureIp(id),
                'exitSource': 'pinned_outbound_probe',
              },
            ],
        },
    ],
  };
}

class _Probe {
  _Probe(List<ServiceId> ids) : ids = List.of(ids);

  final List<ServiceId> ids;
  final reply = Completer<Object?>();

  void finish({int latencyMs = 417}) {
    reply.complete(_batch(ids, latencyMs: latencyMs));
  }
}

class _ProbeHarness {
  _ProbeHarness(WidgetTester tester) {
    monitor = ServiceStatusMonitor(
      check: (ids) {
        final probe = _Probe(ids);
        probes.add(probe);
        return probe.reply.future;
      },
      saveSelection: (ids) async {
        saves.add(List.of(ids));
        return _selection(ids);
      },
      now: tester.binding.clock.now,
    );
  }

  late final ServiceStatusMonitor monitor;
  final probes = <_Probe>[];
  final saves = <List<ServiceId>>[];

  List<List<ServiceId>> get requests => [for (final probe in probes) probe.ids];
}

void main() {
  testWidgets('resume reuses fresh results and refreshes expired results once', (
    tester,
  ) async {
    final fixture = _ProbeHarness(tester);
    final monitor = fixture.monitor;
    try {
      monitor.update(session: 'running', enabled: true);
      await tester.pump(Duration.zero);
      expect(fixture.requests, [_ids(_defaults)]);
      fixture.probes.single.finish();
      await tester.pump();
      final beforeHide = Map.of(monitor.results);
      expect(beforeHide.keys, unorderedEquals(_ids(_defaults)));

      monitor.update(session: 'running', enabled: false);
      await tester.pump(const Duration(seconds: 15));
      monitor.update(session: 'running', enabled: true);
      await tester.pump(Duration.zero);

      expect(fixture.requests, [_ids(_defaults)]);
      expect(monitor.results, beforeHide);

      monitor.update(session: 'running', enabled: false);
      await tester.pump(const Duration(minutes: 6));
      expect(fixture.requests, [_ids(_defaults)]);
      monitor.update(session: 'running', enabled: true);
      await tester.pump(Duration.zero);
      expect(fixture.requests, [_ids(_defaults), _ids(_defaults)]);
      fixture.probes.last.finish();
      await tester.pump();
      expect(monitor.pending, isEmpty);
    } finally {
      monitor.dispose();
    }
  });

  testWidgets('route change rejects a late batch and checks all visible IDs', (
    tester,
  ) async {
    final fixture = _ProbeHarness(tester);
    final monitor = fixture.monitor;
    final visible = _ids(['google', 'github', 'youtube', 'chatgpt']);
    try {
      monitor.restoreSelection(_selection(visible));
      monitor.update(session: 'old route', enabled: true);
      await tester.pump(Duration.zero);
      expect(fixture.requests, [visible]);

      monitor.update(session: 'new route', enabled: true);
      await tester.pump();
      fixture.probes.first.finish(latencyMs: 919);
      await tester.pump();
      await tester.pump(Duration.zero);

      expect(monitor.results, isEmpty);
      expect(fixture.requests, [visible, visible]);
      expect(monitor.pending, unorderedEquals(visible));
      fixture.probes.last.finish(latencyMs: 82);
      await tester.pump();

      expect(monitor.results.keys, unorderedEquals(visible));
      expect(
        monitor.results.values.map((row) => row.latencyMs),
        everyElement(82),
      );
    } finally {
      monitor.dispose();
    }
  });

  testWidgets('new pins queue during a batch and the fifth pin is refused', (
    tester,
  ) async {
    final fixture = _ProbeHarness(tester);
    final monitor = fixture.monitor;
    final extras = _ids(['youtube', 'chatgpt', 'claude']);
    try {
      monitor.update(session: 'running', enabled: true);
      await tester.pump(Duration.zero);
      expect(fixture.requests, [_ids(_defaults)]);

      await monitor.toggleVisible(extras[0]);
      await monitor.toggleVisible(extras[1]);
      await monitor.toggleVisible(extras[2]);
      await tester.pump();

      expect(fixture.requests, [_ids(_defaults)]);
      expect(fixture.saves, [
        [..._ids(_defaults), extras[0]],
        [..._ids(_defaults), ...extras.take(2)],
      ]);
      expect(monitor.visibleIds, [..._ids(_defaults), ...extras.take(2)]);

      fixture.probes.first.finish();
      await tester.pump();
      await tester.pump(Duration.zero);
      expect(fixture.requests, [_ids(_defaults), extras.take(2).toList()]);
      fixture.probes.last.finish();
      await tester.pump();
      expect(
        monitor.results.keys,
        unorderedEquals([..._ids(_defaults), ...extras.take(2)]),
      );
    } finally {
      monitor.dispose();
    }
  });

  testWidgets('pending services stay visible without motion and open details immediately', (tester) async {
    final pending = Completer<Object?>();
    final monitor = ServiceStatusMonitor(
      check: (_) => pending.future,
      saveSelection: (ids) async => _selection(ids),
    );
    var reduced = false;
    Widget app() => MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: const [Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      builder: (context, navigator) => PreviewMotionScope(
        reduced: reduced, standard: !reduced, child: navigator!,
      ),
      home: Scaffold(body: ServiceStatusCard(monitor: monitor)),
    );

    try {
      monitor.update(session: 'running', enabled: true);
      await tester.pumpWidget(app());
      await tester.pump(Duration.zero);
      expect(monitor.pending, unorderedEquals(_ids(_defaults)));
      expect(find.byType(CircularProgressIndicator), findsNWidgets(2));

      reduced = true;
      await tester.pumpWidget(app());
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('检测中…'), findsNWidgets(2));
      await tester.tap(find.byKey(const ValueKey('service-status-card')));
      await tester.pump();
      final dialog = tester.element(find.byType(Dialog));
      expect(ModalRoute.of(dialog)?.transitionDuration, Duration.zero);
    } finally {
      pending.complete(_batch(_ids(_defaults)));
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });

  testWidgets('all 13 services can be inspected and checked together', (
    tester,
  ) async {
    final requests = <List<ServiceId>>[];
    final monitor = _cardMonitor(onCheck: requests.add);
    try {
      await _openDetails(tester, monitor);
      expect(requests, [_ids(_defaults)]);
      await tester.tap(find.byKey(const ValueKey('service-status-check-all')));
      await tester.pumpAndSettle();
      expect(requests, [_ids(_defaults), _ids(_titles.keys.toList())]);
      final list = _detailsScroll();
      expect(list, findsOneWidget);
      for (final entry in _titles.entries) {
        final title = _rowText(entry.key, entry.value);
        await tester.scrollUntilVisible(title, 160, scrollable: list);
        expect(title.hitTestable(), findsOneWidget, reason: entry.key);
        final id = ServiceId.values.byName(entry.key);
        final exit = id == ServiceId.chatgpt ? _primaryIp : _fixtureIp(id);
        final host = id == ServiceId.chatgpt ? _primaryRule : _fixtureHost(id);
        final chain = id == ServiceId.chatgpt ? 'US-AI → 服务分流' : 'node-${id.name} → 分流';
        expect(_rowText(entry.key, '出口 IP: $exit · 按已匹配出站复测'), findsOneWidget);
        expect(_rowText(entry.key, '匹配规则: Domain: $host'), findsOneWidget);
        expect(_rowText(entry.key, '策略路径: $chain'), findsOneWidget);
      }

      final recheck = find.byKey(const ValueKey('service-status-check-bilibili'));
      await tester.scrollUntilVisible(recheck, 120, scrollable: list);
      await tester.tap(recheck);
      await tester.pumpAndSettle();
      expect(requests.last, [ServiceId.bilibili]);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(find.byType(ServiceStatusCard), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });

  testWidgets('ChatGPT details keep primary and auxiliary evidence distinct', (
    tester,
  ) async {
    final monitor = _cardMonitor();
    try {
      monitor.restoreSelection({'ids': ['chatgpt']});
      await _openDetails(tester, monitor);

      final list = _detailsScroll();
      final primary = _rowText('chatgpt', '出口 IP: $_primaryIp · 按已匹配出站复测');
      await tester.scrollUntilVisible(primary, 120, scrollable: list);
      expect(primary.hitTestable(), findsOneWidget);
      for (final value in [
        '匹配规则: Domain: $_primaryRule',
        '策略路径: US-AI → 服务分流',
        '417 ms',
        'HTTP: 403',
        '地区: US',
        '可用',
        '判定原因: 探测入口的预期拒绝响应',
      ]) {
        expect(_rowText('chatgpt', value), findsOneWidget);
      }

      final auxiliary = _rowText('chatgpt', '出口 IP: $_auxiliaryIp · 服务回显');
      expect(auxiliary, findsNothing);
      final auxiliaryToggle = find.byKey(
        const ValueKey('service-status-auxiliary-chatgpt'),
      );
      await tester.scrollUntilVisible(auxiliaryToggle, 120, scrollable: list);
      await tester.tap(auxiliaryToggle);
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(auxiliary, 120, scrollable: list);
      expect(auxiliary.hitTestable(), findsOneWidget);
      expect(primary, findsOneWidget);
      expect(
        _rowText('chatgpt', '匹配规则: DomainSuffix: $_auxiliaryRule'),
        findsOneWidget,
      );
      expect(_rowText('chatgpt', '策略路径: DIRECT'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });
}

ServiceStatusMonitor _cardMonitor({
  void Function(List<ServiceId>)? onCheck,
}) => ServiceStatusMonitor(
  check: (ids) async {
    onCheck?.call(List.of(ids));
    return _batch(ids);
  },
  saveSelection: (ids) async => _selection(ids),
);

Future<void> _openDetails(
  WidgetTester tester,
  ServiceStatusMonitor monitor,
) async {
  monitor.update(session: 'running', enabled: true);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: const [Locale('zh')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(
        body: Center(child: ServiceStatusCard(monitor: monitor)),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('service-status-card')));
  await tester.pumpAndSettle();
  expect(find.byType(Dialog), findsOneWidget);
}

Finder _detailsScroll() => find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(Scrollable),
    );

Finder _rowText(String id, String value) => find.descendant(
      of: find.byKey(ValueKey('service-status-row-$id')),
      matching: find.text(value, findRichText: true),
    );
