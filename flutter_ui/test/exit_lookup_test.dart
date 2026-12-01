import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/backend.dart';
import 'package:satelite_flutter/exit_info_panel.dart';
import 'package:satelite_flutter/exit_lookup.dart';

ExitInfo _exit(String ip, {bool viaProxy = true}) => ExitInfo.fromJson({
  'ip': ip,
  'source': 'https://example.com/ip',
  'viaProxy': viaProxy,
  'checkedAt': 1796076000000,
});

IpMetadata _metadata(String ip) => IpMetadata.fromJson({
  'ip': ip,
  'organization': 'Example Media Services and Network Operations, LLC',
  'isp': 'Example Transit',
  'asn': 'AS64500',
  'networkType': 'business',
  'ipQuality': 'good',
  'riskScore': 15,
  'quality': 'low',
  'source': 'Example metadata',
  'isVpn': false,
  'isTor': true,
});

void main() {
  testWidgets('direct and proxied exits use separate sessions and reuse recent results', (tester) async {
    final replies = [Completer<ExitInfo>(), Completer<ExitInfo>()];
    var requests = 0;
    final metadataRequests = <String>[];
    final lookup = ExitLookup(
      readExit: () => replies[requests++].future,
      readMetadata: (ip) async {
        metadataRequests.add(ip);
        return _metadata(ip);
      },
    );
    addTearDown(lookup.dispose);
    lookup.update(route: 'stopped', enabled: true);
    await tester.pump();
    replies.first.complete(_exit('192.0.2.2', viaProxy: false));
    await tester.pump();
    expect(lookup.info?.direct, isTrue);
    lookup.update(route: 'running', enabled: true);
    await tester.pump();
    replies.last.complete(_exit('2001:db8::8'));
    await tester.pump();
    expect(lookup.info?.ip, '2001:db8::8');
    expect(lookup.metadata?.ip, '2001:db8::8');
    lookup.update(route: 'stopped', enabled: true);
    await tester.pump();
    expect(lookup.info?.ip, '192.0.2.2');
    expect(requests, 2);
    expect(metadataRequests, ['192.0.2.2', '2001:db8::8', '192.0.2.2']);
  });

  testWidgets('old route replies are discarded when the active route changes', (tester) async {
    final old = Completer<ExitInfo>();
    var requests = 0;
    final receivedIps = <String>[];
    final lookup = ExitLookup(
      readExit: () => requests++ == 0 ? old.future : Future.value(_exit('192.0.2.3')),
      readMetadata: (ip) async {
        receivedIps.add(ip);
        return _metadata(ip);
      },
    );
    addTearDown(lookup.dispose);
    lookup.update(route: 'before', enabled: true);
    await tester.pump();
    lookup.update(route: 'after', enabled: true);
    old.complete(_exit('192.0.2.1'));
    await tester.pump();
    expect(lookup.info?.ip, '192.0.2.3');
    expect(receivedIps, ['192.0.2.3']);
  });

  testWidgets('shows full organization and the production quality and detail fields', (tester) async {
    final lookup = ExitLookup(
      readExit: () async => _exit('192.0.2.2'),
      readMetadata: (ip) async => _metadata(ip),
    );
    addTearDown(lookup.dispose);
    lookup.update(route: 'running', enabled: true);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: ListenableBuilder(
      listenable: lookup,
      builder: (context, _) => ExitInfoPanel(lookup: lookup),
    ))));
    await tester.pumpAndSettle();
    expect(find.text('Example Media Services and Network Operations, LLC'), findsOneWidget);
    expect(find.text('商业'), findsOneWidget);
    expect(find.text('质量 优'), findsOneWidget);
    await tester.tap(find.text('IP 信息'));
    await tester.pumpAndSettle();
    expect(find.text('AS64500'), findsOneWidget);
    expect(find.text('风险低'), findsOneWidget);
    expect(find.text('https://example.com/ip'), findsOneWidget);
    expect(find.byTooltip('复制检测 URL'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
