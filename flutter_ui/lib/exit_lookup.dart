import 'dart:async';

import 'package:flutter/foundation.dart';

import 'backend.dart';

typedef ReadExit = Future<ExitInfo> Function();
typedef ReadMetadata = Future<IpMetadata> Function(String ip);

final class IpMetadata {
  IpMetadata.fromJson(Map<String, Object?> json)
    : ip = textField(json['ip']) ?? (throw BackendFailure.reply),
      organization = textField(json['organization']),
      isp = textField(json['isp']),
      asn = textField(json['asn']),
      networkType = textField(json['networkType']) ?? 'unknown',
      ipQuality = textField(json['ipQuality']) ?? 'unknown',
      risk = textField(json['quality']) ?? 'unknown',
      riskScore = integerField(json['riskScore']),
      riskSource = textField(json['riskSource']),
      source = textField(json['source']),
      flags = [for (final key in ['isVpn', 'isProxy', 'isTor', 'isAbuser'])
        switch (json[key]) { true => '✓', false => '−', _ => '—' }];

  final String ip;
  final String? organization, isp, asn, riskSource, source;
  final String networkType, ipQuality, risk;
  final int? riskScore;
  final List<String> flags;

  String get typeLabel => switch (networkType) {
    'residential' => '家宽',
    'mobile' => '移动网络',
    'business' => '商业',
    'datacenter' => '机房',
    'isp' => 'ISP 网络',
    _ => '未知',
  };
  String get qualityLabel => switch (ipQuality) {
    'good' => '优', 'normal' => '普通', 'risky' => '风险', _ => '未知',
  };
  String get riskLabel => switch (risk) {
    'low' => '风险低', 'moderate' => '风险中', 'high' => '风险高', _ => '未知',
  };
  bool get showType => const {'residential', 'mobile', 'business', 'datacenter'}
      .contains(networkType);
}

final class ExitLookup extends ChangeNotifier {
  ExitLookup({required ReadExit readExit, required ReadMetadata readMetadata})
    : _readExit = readExit, _readMetadata = readMetadata;

  final ReadExit _readExit;
  final ReadMetadata _readMetadata;
  final _cache = <Object, ({ExitInfo info, DateTime time})>{};
  Object? _route;
  bool _enabled = false;
  bool _disposed = false;
  int _revision = 0;
  bool _pendingExit = false, _pendingMetadata = false;
  bool _fetchingExit = false, _fetchingMetadata = false;
  bool metadataFailed = false;
  ExitInfo? info;
  IpMetadata? metadata;

  bool get checking => _pendingExit || _fetchingExit;
  bool get checkingMetadata => _pendingMetadata || _fetchingMetadata;

  void update({required Object? route, required bool enabled}) {
    if (_disposed) return;
    final changed = _route != route;
    final resumed = enabled && !_enabled;
    _route = route;
    _enabled = enabled;
    if (changed) {
      _revision++;
      info = _recent(route);
      metadata = null;
      metadataFailed = false;
      _pendingExit = route != null && info == null;
      _pendingMetadata = info != null;
    }
    if (changed || resumed) _schedule();
  }

  ExitInfo? _recent(Object? route) {
    final cached = _cache[route];
    if (cached == null ||
        DateTime.now().difference(cached.time) >= const Duration(seconds: 30)) {
      return null;
    }
    return cached.info;
  }

  void revisitDashboard() {
    if (_route == null || checking) return;
    if (_recent(_route) == null) {
      _pendingExit = true;
    } else if (info != null && !checkingMetadata) {
      _pendingMetadata = true;
    }
    _schedule();
  }

  void refresh() {
    if (!_enabled || _route == null || checking) return;
    _pendingExit = true;
    _schedule();
  }

  void refreshMetadata() {
    if (!_enabled || info == null || checkingMetadata) return;
    _pendingMetadata = true;
    _schedule();
  }

  void _schedule() {
    // Status changes can be published during a parent rebuild. Start work
    // after synchronous listeners have finished handling the snapshot.
    scheduleMicrotask(() {
      if (_disposed) return;
      if (_enabled && _route != null) {
        if (_pendingExit && !_fetchingExit) unawaited(_fetchExit());
        if (_pendingMetadata && !_fetchingMetadata) unawaited(_fetchMetadata());
      }
      notifyListeners();
    });
  }

  Future<void> _fetchExit() async {
    final route = _route!;
    final revision = _revision;
    _pendingExit = false;
    _fetchingExit = true;
    try {
      final next = await _readExit();
      if (_disposed || _revision != revision) return;
      _cache.remove(route);
      _cache[route] = (info: next, time: DateTime.now());
      if (_cache.length > 8) _cache.remove(_cache.keys.first);
      if (info?.ip != next.ip) {
        metadata = null;
        metadataFailed = false;
        _pendingMetadata = true;
      }
      info = next;
    } on BackendFailure {
      // Keep the previous result when a refresh on the same route fails.
    } finally {
      _fetchingExit = false;
      _schedule();
    }
  }

  Future<void> _fetchMetadata() async {
    final ip = info?.ip;
    _pendingMetadata = false;
    if (ip == null) return;
    final revision = _revision;
    _fetchingMetadata = true;
    metadataFailed = false;
    try {
      final next = await _readMetadata(ip);
      if (_disposed || _revision != revision || info?.ip != ip) return;
      if (next.ip != ip) throw BackendFailure.reply;
      metadata = next;
    } on BackendFailure {
      if (!_disposed && _revision == revision && info?.ip == ip) {
        metadataFailed = true;
      }
    } finally {
      _fetchingMetadata = false;
      _schedule();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
