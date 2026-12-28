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
const _primaryRule = 'chatgpt.com';
const _auxiliaryRule = 'chat.openai.com';
const _complianceHost = 'api.openai.com';
const _regionDenial = <String, Object?>{
  'kind': 'compliance',
  'status': 'restricted',
  'httpStatus': 403,
  'reason': 'region_denial',
};
const _availableAlternate = <String, Object?>{
  'kind': 'alternate_title',
  'status': 'available',
  'httpStatus': 200,
};

String _fixtureHost(ServiceId id) => '${id.name}.fixture.test';
String _fixtureIp(ServiceId id) => '192.0.2.${id.index + 10}';

List<ServiceId> _ids(List<String> names) =>
    names.map(ServiceId.values.byName).toList();

const _defaults = ['google', 'github'];

Map<String, Object?> _selection(List<ServiceId> ids) => {
      'ids': [for (final id in ids) id.name],
    };

Map<String, Object?> _result(ServiceId id, String status) => {
  'id': id.name,
  'status': status,
  'checkedAt': _checkedAt,
  'viaProxy': true,
};

Map<String, Object?> _batch(
  List<ServiceId> ids, {
  int latencyMs = 417,
  Map<ServiceId, Map<String, Object?>> overrides = const {},
}) {
  return {
    'checkedAt': _checkedAt,
    'viaProxy': true,
    'results': [
      for (final id in ids)
        {
          ..._result(id, switch (id) {
            ServiceId.google || ServiceId.github || ServiceId.chatgpt ||
            ServiceId.claude || ServiceId.gemini => 'reachable',
            ServiceId.netflix || ServiceId.spotify || ServiceId.bilibili => 'restricted',
            _ => 'available',
          }),
          'latencyMs': latencyMs,
          'httpStatus': id == ServiceId.netflix || id == ServiceId.spotify ? 403 : 200,
          'checkKind': _defaults.contains(id.name) || id == ServiceId.chatgpt ||
                  id == ServiceId.claude || id == ServiceId.gemini
              ? 'reachability'
              : 'availability',
          if (id == ServiceId.claude || id == ServiceId.gemini) 'region': 'JP',
          if (id == ServiceId.bilibili) ...{
            'reason': 'region_denial',
            'additionalChecks': [_availableAlternate],
          },
          if (id == ServiceId.chatgpt) ...{
            'region': 'US',
            'additionalChecks': [_regionDenial],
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
              {
                'role': 'auxiliary',
                'host': _complianceHost,
                'matchStatus': 'not_observed',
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
          ...?overrides[id],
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
  test('old results can omit optional fields and the added list', () {
    final result = ServiceResult.fromJson({
      ..._result(ServiceId.chatgpt, 'available'),
      'reason': 'expected_denial',
    });
    expect(result.checkKind, isEmpty);
    expect(result.httpStatus, isNull);
    expect(result.region, isNull);
    expect(result.routes, isEmpty);
    expect(result.reason, 'expected_denial');
    expect(result.additionalChecks, isEmpty);
  });

  test('additional checks accept omitted optional fields and preserve order', () {
    final result = ServiceResult.fromJson({
      ..._result(ServiceId.chatgpt, 'reachable'),
      'httpStatus': 200,
      'region': 'US',
      'additionalChecks': [
        {..._regionDenial}..remove('reason'),
        {'kind': 'compliance', 'status': 'timeout'},
      ],
    });
    expect(result.status, 'reachable');
    expect(result.httpStatus, 200);
    expect(result.region, 'US');
    final [plainDenial, timeout] = result.additionalChecks;
    expect(plainDenial.kind, ServiceCheckKind.compliance);
    expect(plainDenial.status, 'restricted');
    expect(plainDenial.httpStatus, 403);
    expect(plainDenial.reason, isNull);
    expect(timeout.status, 'timeout');
    expect(timeout.httpStatus, isNull);
    expect(timeout.reason, isNull);
    expect(() => result.additionalChecks.clear(), throwsUnsupportedError);
  });

  test('additional checks reject malformed lists and entries', () {
    final invalid = <String, Object?>{
      'null list': null,
      'object instead of list': _regionDenial,
      'oversized list': List.filled(9, _regionDenial),
      'non-object entry': [42],
      'missing kind': [{..._regionDenial}..remove('kind')],
      'unknown kind': [{..._regionDenial, 'kind': 'trace'}],
      'missing status': [{..._regionDenial}..remove('status')],
      'unknown status': [{..._regionDenial, 'status': 'ok'}],
      'null HTTP code': [{..._regionDenial, 'httpStatus': null}],
      'string HTTP code': [{..._regionDenial, 'httpStatus': '403'}],
      'fractional HTTP code': [{..._regionDenial, 'httpStatus': 403.5}],
      'out-of-range HTTP code': [{..._regionDenial, 'httpStatus': 600}],
      'null reason': [{..._regionDenial, 'reason': null}],
      'unknown reason': [{..._regionDenial, 'reason': 'expected_denial'}],
      'compliance 403 marked reachable': [{..._regionDenial, 'status': 'reachable'}..remove('reason')],
      'compliance 2xx marked available': [
        {'kind': 'compliance', 'status': 'available', 'httpStatus': 204},
      ],
      'denial with success HTTP code': [{..._regionDenial, 'httpStatus': 200}],
    };
    for (final entry in invalid.entries) {
      expect(
        () => ServiceResult.fromJson({
          ..._result(ServiceId.chatgpt, 'reachable'),
          'additionalChecks': entry.value,
        }),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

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
      await _pumpCard(tester, monitor);
      expect(_summaryText('chatgpt', '网页可达'), findsOneWidget);
      expect(_summaryText('chatgpt', '合规接口拒绝'), findsOneWidget);
      expect(_summaryText('chatgpt', '出口 IP: $_primaryIp'), findsOneWidget);
      expect(_summaryText('chatgpt', '出口 IP: $_auxiliaryIp'), findsNothing);
      await _tapDetails(tester);

      final list = _detailsScroll();
      final primary = _rowText('chatgpt', '出口 IP: $_primaryIp · 按已匹配出站复测');
      await tester.scrollUntilVisible(primary, 120, scrollable: list);
      expect(primary.hitTestable(), findsOneWidget);
      for (final value in [
        '匹配规则: Domain: $_primaryRule',
        '策略路径: US-AI → 服务分流',
        '417 ms',
        '网页 HTTP: 200',
        'Trace 地区: US',
        '网页可达',
        '合规接口 HTTP: 403',
        '合规接口拒绝',
        '判定原因: 明确的地区拒绝',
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
      expect(_rowText('chatgpt', '$_complianceHost · 尚未确认'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });

  for (final scenario in [
    (
      mainStatus: 'redirect', mainHttp: 302, mainText: 'Website redirect required',
      checkStatus: 'restricted', checkHttp: 403, checkText: 'Compliance endpoint denied',
    ),
    (
      mainStatus: 'restricted', mainHttp: 403, mainText: 'Website access restricted',
      checkStatus: 'reachable', checkHttp: 204, checkText: 'Compliance endpoint reachable',
    ),
  ]) {
    testWidgets('ChatGPT shows ${scenario.mainHttp} and ${scenario.checkHttp} separately in English', (
      tester,
    ) async {
      final monitor = _cardMonitor(overrides: {
        ServiceId.chatgpt: {
          'status': scenario.mainStatus,
          'httpStatus': scenario.mainHttp,
          'additionalChecks': [
            {'kind': 'compliance', 'status': scenario.checkStatus, 'httpStatus': scenario.checkHttp},
          ],
        },
      });
      try {
        monitor.restoreSelection({'ids': ['chatgpt']});
        await _pumpCard(tester, monitor, locale: const Locale('en'));
        expect(_summaryText('chatgpt', scenario.mainText), findsOneWidget);
        expect(_summaryText('chatgpt', scenario.checkText), findsOneWidget);
        await _tapDetails(tester);
        expect(_rowText('chatgpt', 'Website HTTP: ${scenario.mainHttp}'), findsOneWidget);
        expect(_rowText('chatgpt', 'Compliance endpoint HTTP: ${scenario.checkHttp}'), findsOneWidget);
        expect(_rowText('chatgpt', 'Trace region: US'), findsOneWidget);
        expect(_rowText('chatgpt', 'Reason: Explicit region denial'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        monitor.dispose();
      }
    });
  }

  testWidgets('region-only and generic 403 results show the scope of the probe', (
    tester,
  ) async {
    final monitor = _cardMonitor();
    try {
      monitor.restoreSelection({'ids': ['claude', 'gemini', 'netflix', 'spotify']});
      await _pumpCard(tester, monitor);
      const statuses = {
        'claude': '地区探测接口: 可达',
        'gemini': '网页地区探测: 可达',
        'netflix': '主片目: HTTP 访问受限',
        'spotify': '国家选择接口: HTTP 访问受限',
      };
      for (final entry in statuses.entries) {
        expect(_summaryText(entry.key, entry.value), findsOneWidget);
      }
      await _tapDetails(tester);
      for (final entry in statuses.entries) {
        expect(_rowText(entry.key, entry.value), findsOneWidget);
        expect(_rowText(entry.key, '判定原因: 明确的地区拒绝'), findsNothing);
      }
      expect(_rowText('claude', '地区探测接口 HTTP: 200'), findsOneWidget);
      expect(_rowText('gemini', '地区: JP'), findsOneWidget);
      expect(_rowText('netflix', '主片目 HTTP: 403'), findsOneWidget);
      expect(_rowText('spotify', '国家选择接口 HTTP: 403'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });

  testWidgets('main and alternate titles and Premium region denials stay scoped', (
    tester,
  ) async {
    final monitor = _cardMonitor(overrides: const {
      ServiceId.netflix: {
        'status': 'http_error',
        'httpStatus': 404,
        'additionalChecks': [
          {'kind': 'alternate_title', 'status': 'unsupported_region', 'httpStatus': 403, 'reason': 'region_denial'},
        ],
      },
      ServiceId.youtube: {
        'status': 'restricted',
        'httpStatus': 403,
        'reason': 'region_denial',
      },
    });
    try {
      monitor.restoreSelection({'ids': ['netflix', 'bilibili', 'youtube']});
      await _pumpCard(tester, monitor, locale: const Locale('en'));
      expect(_summaryText('netflix', 'Primary title: HTTP error'), findsOneWidget);
      expect(_summaryText('bilibili', 'Primary title: Region restricted'), findsOneWidget);
      expect(_summaryText('youtube', 'Premium: Region restricted'), findsOneWidget);
      expect(_summaryText('netflix', 'Alternate title: Region restricted'), findsOneWidget);
      expect(_summaryText('bilibili', 'Alternate title: Available'), findsOneWidget);
      await _tapDetails(tester);
      expect(_rowText('netflix', 'Primary title HTTP: 404'), findsOneWidget);
      expect(_rowText('bilibili', 'Primary title HTTP: 200'), findsOneWidget);
      expect(_rowText('youtube', 'Premium HTTP: 403'), findsOneWidget);
      expect(_rowText('netflix', 'Alternate title HTTP: 403'), findsOneWidget);
      expect(_rowText('bilibili', 'Alternate title HTTP: 200'), findsOneWidget);
      for (final id in ['netflix', 'bilibili', 'youtube']) {
        expect(_rowText(id, 'Reason: Explicit region denial'), findsOneWidget);
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      monitor.dispose();
    }
  });
}

ServiceStatusMonitor _cardMonitor({
  void Function(List<ServiceId>)? onCheck,
  Map<ServiceId, Map<String, Object?>> overrides = const {},
}) => ServiceStatusMonitor(
  check: (ids) async {
    onCheck?.call(List.of(ids));
    return _batch(ids, overrides: overrides);
  },
  saveSelection: (ids) async => _selection(ids),
);

Future<void> _openDetails(
  WidgetTester tester,
  ServiceStatusMonitor monitor,
) async {
  await _pumpCard(tester, monitor);
  await _tapDetails(tester);
}

Future<void> _pumpCard(
  WidgetTester tester,
  ServiceStatusMonitor monitor, {
  Locale locale = const Locale('zh'),
}) async {
  monitor.update(session: 'running', enabled: true);
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      supportedLocales: const [Locale('zh'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: ServiceStatusCard(monitor: monitor),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapDetails(WidgetTester tester) async {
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

Finder _summaryText(String id, String value) => find.descendant(
      of: find.byKey(ValueKey('service-status-summary-$id')),
      matching: find.text(value),
    );
