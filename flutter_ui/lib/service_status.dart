import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

enum ServiceId {
  google('Google'),
  github('GitHub'),
  youtube('YouTube'),
  chatgpt('ChatGPT'),
  claude('Claude'),
  gemini('Gemini'),
  netflix('Netflix'),
  disney('Disney+'),
  prime('Prime Video'),
  spotify('Spotify'),
  tiktok('TikTok'),
  discord('Discord'),
  bilibili('哔哩哔哩 bilibili');

  const ServiceId(this.title);
  final String title;
}

const defaultVisibleServices = [ServiceId.google, ServiceId.github];
const maxVisibleServices = 4;
const serviceRefreshInterval = Duration(minutes: 5);

const _statuses = {
  'reachable', 'redirect', 'restricted', 'http_error', 'timeout', 'network_error',
  'available', 'unavailable', 'blocked', 'disallowed_isp', 'unsupported_region',
  'originals_only', 'coming_soon', 'failed',
};
const _reasons = {
  'response_too_large', 'unsupported_encoding', 'invalid_response',
  'unrecognized_response', 'expected_denial', 'challenge',
  'availability_requires_session', 'unsafe_redirect', 'redirect_loop',
  'redirect_limit', 'region_denial',
};
const _regionReasons = {
  'not_provided', 'lookup_timeout', 'invalid_response', 'conflicting_region',
};
final _serviceIds = {for (final id in ServiceId.values) id.name: id};

Map<String, Object?> _object(Object? value) {
  if (value is Map<String, Object?>) return value;
  throw const FormatException('服务状态响应格式无效');
}

String? _text(Map<String, Object?> data, String key, int limit) {
  if (!data.containsKey(key)) return null;
  final value = data[key];
  if (value is String && value.length <= limit) return value;
  throw const FormatException('服务状态文本无效');
}

String? _choice(Map<String, Object?> data, String key, Set<String> choices) {
  final value = _text(data, key, 64);
  if (value == null || choices.contains(value)) return value;
  throw const FormatException('服务状态字段无效');
}

int? _number(Map<String, Object?> data, String key, {int min = 0, int? max}) {
  if (!data.containsKey(key)) return null;
  final value = data[key];
  if (value is int && value >= min && (max == null || value <= max)) return value;
  throw const FormatException('服务状态数值无效');
}

T _required<T>(T? value) => value ?? (throw const FormatException('服务状态字段缺失'));

bool _isIp(String value) =>
    RegExp(r'^[0-9a-fA-F:.]+$').hasMatch(value) &&
    InternetAddress.tryParse(value) != null;

class ServiceRoute {
  ServiceRoute.fromJson(Object? value) : this._read(_object(value));

  ServiceRoute._read(Map<String, Object?> data)
    : role = _required(_choice(data, 'role', {'primary', 'auxiliary'})),
      host = _required(_text(data, 'host', 253)),
      matchStatus = _required(_choice(data, 'matchStatus', {'matched', 'not_observed', 'unsupported'})),
      chains = _readChains(data),
      rule = _text(data, 'rule', 512),
      rulePayload = _text(data, 'rulePayload', 512),
      outboundTag = _text(data, 'outboundTag', 256),
      exitIp = _text(data, 'exitIp', 45),
      exitSource = _choice(data, 'exitSource', {'service_response', 'pinned_outbound_probe'}),
      exitCached = data['exitCached'] == true {
    final ip = exitIp;
    if (host.isEmpty || (ip != null && !_isIp(ip)) ||
        (data.containsKey('exitCached') && data['exitCached'] is! bool)) {
      throw const FormatException('服务分流证据无效');
    }
  }

  final String role;
  final String host;
  final String matchStatus;
  final List<String> chains;
  final String? rule;
  final String? rulePayload;
  final String? outboundTag;
  final String? exitIp;
  final String? exitSource;
  final bool exitCached;

  static List<String> _readChains(Map<String, Object?> data) {
    if (!data.containsKey('chains')) return const [];
    final value = data['chains'];
    if (value is! List || value.length > 16 ||
        value.any((entry) => entry is! String || entry.length > 256)) {
      throw const FormatException('服务策略链无效');
    }
    return List.unmodifiable(value.cast<String>());
  }
}

enum ServiceCheckKind { compliance, alternateTitle }

class ServiceAdditionalCheck {
  ServiceAdditionalCheck.fromJson(Object? value) : this._read(_object(value));

  ServiceAdditionalCheck._read(Map<String, Object?> data)
    : kind = _required(const {
        'compliance': ServiceCheckKind.compliance,
        'alternate_title': ServiceCheckKind.alternateTitle,
      }[data['kind']]),
      status = _required(_choice(data, 'status', _statuses)),
      httpStatus = _number(data, 'httpStatus', min: 100, max: 599),
      reason = _choice(data, 'reason', {'region_denial'}) {
    if (kind != ServiceCheckKind.compliance) return;
    final code = httpStatus;
    final expected = switch (code) {
      403 => 'restricted',
      int value when value >= 200 && value < 300 => 'reachable',
      _ => null,
    };
    if ((expected != null && status != expected) ||
        (reason != null && (status != 'restricted' || (code != null && code != 403)))) {
      throw const FormatException('合规接口状态、HTTP 或原因不一致');
    }
  }

  final ServiceCheckKind kind;
  final String status;
  final int? httpStatus;
  final String? reason;
}

class ServiceResult {
  ServiceResult.fromJson(Object? value) : this._read(_object(value));

  ServiceResult._read(Map<String, Object?> data)
    : id = _required(_serviceIds[data['id']]),
      status = _required(_choice(data, 'status', _statuses)),
      latencyMs = _number(data, 'latencyMs'),
      httpStatus = _number(data, 'httpStatus', min: 100, max: 599),
      checkedAt = _required(_number(data, 'checkedAt', max: 8640000000000000)),
      viaProxy = data['viaProxy'] == true,
      region = _text(data, 'region', 2),
      checkKind = _choice(data, 'checkKind', {'reachability', 'availability'}) ?? '',
      reason = _choice(data, 'reason', _reasons),
      regionReason = _choice(data, 'regionReason', _regionReasons),
      additionalChecks = _readAdditionalChecks(data),
      routes = _readRoutes(data) {
    final value = region;
    if (data['viaProxy'] is! bool || (value != null && !RegExp(r'^[A-Z]{2}$').hasMatch(value))) {
      throw const FormatException('服务状态地区或路由字段无效');
    }
  }

  final ServiceId id;
  final String status;
  final int? latencyMs;
  final int? httpStatus;
  final int checkedAt;
  final bool viaProxy;
  final String? region;
  final String checkKind;
  final String? reason;
  final String? regionReason;
  final List<ServiceAdditionalCheck> additionalChecks;
  final List<ServiceRoute> routes;

  ServiceRoute? get primary {
    for (final route in routes) {
      if (route.role == 'primary') return route;
    }
    return null;
  }

  Iterable<ServiceRoute> get auxiliary => routes.where((route) => route.role == 'auxiliary');

  static List<ServiceAdditionalCheck> _readAdditionalChecks(
    Map<String, Object?> data,
  ) {
    if (!data.containsKey('additionalChecks')) return const [];
    final value = data['additionalChecks'];
    if (value is! List || value.length > 8) {
      throw const FormatException('服务附加检测列表无效');
    }
    return List.unmodifiable(value.map(ServiceAdditionalCheck.fromJson));
  }

  static List<ServiceRoute> _readRoutes(Map<String, Object?> data) {
    if (!data.containsKey('routes')) return const [];
    final value = data['routes'];
    if (value is! List || value.length > 8) {
      throw const FormatException('服务分流证据条数无效');
    }
    return List.unmodifiable(value.map(ServiceRoute.fromJson));
  }
}

class ServiceStatusMonitor extends ChangeNotifier {
  ServiceStatusMonitor({
    required Future<Object?> Function(List<ServiceId>) check,
    required Future<Object?> Function(List<ServiceId>) saveSelection,
    DateTime Function()? now,
  }) : _check = check, _saveSelection = saveSelection, _now = now ?? DateTime.now;

  final Future<Object?> Function(List<ServiceId>) _check;
  final Future<Object?> Function(List<ServiceId>) _saveSelection;
  final DateTime Function() _now;
  final _queued = <ServiceId>{};
  List<ServiceId> _visibleIds = defaultVisibleServices;
  Map<ServiceId, ServiceResult> _results = const {};
  Set<ServiceId> _errors = const {};
  Set<ServiceId> _pending = const {};
  Timer? _timer;
  Object? _session;
  DateTime? _due;
  int _epoch = 0;
  int _selectionRevision = 0;
  int _retry = 0;
  bool _fastRetryUsed = false;
  bool _enabled = false;
  bool _inFlight = false;
  bool _disposed = false;
  bool _storageFailed = false;

  List<ServiceId> get visibleIds => _visibleIds;
  Map<ServiceId, ServiceResult> get results => _results;
  Set<ServiceId> get errors => _errors;
  Set<ServiceId> get pending => _pending;
  bool get storageFailed => _storageFailed;
  bool get enabled => _enabled;

  static List<ServiceId> _selection(Object? value) {
    final ids = _object(value)['ids'];
    if (ids is! List || ids.isEmpty || ids.length > maxVisibleServices) {
      throw const FormatException('服务卡片选择无效');
    }
    final selection = ids.map((entry) => _required(_serviceIds[entry])).toList();
    if (selection.toSet().length != selection.length) {
      throw const FormatException('服务卡片选择重复');
    }
    return List.unmodifiable(selection);
  }

  void restoreSelection(Object? json) {
    if (_disposed) return;
    try {
      final next = _selection(json);
      _selectionRevision++;
      _storageFailed = false;
      _select(next);
    } on FormatException {
      selectionUnavailable();
    }
  }

  void selectionUnavailable() {
    if (_disposed) return;
    _storageFailed = true;
    notifyListeners();
  }

  void update({required Object? session, required bool enabled}) {
    if (_disposed) return;
    final changed = session != _session;
    final available = session != null && enabled;
    if (!changed && available == _enabled) return;
    _session = session;
    _enabled = available;
    if (changed) {
      _epoch++;
      _queued
        ..clear()
        ..addAll(_visibleIds);
      _pending = const {};
      _errors = const {};
      _results = const {};
      _due = null;
      _retry = 0;
      _fastRetryUsed = false;
    }
    notifyListeners();
    _schedule();
  }

  Future<void> toggleVisible(ServiceId id) async {
    if (_disposed || _session == null) return;
    final selected = _visibleIds.contains(id);
    if ((selected && _visibleIds.length == 1) ||
        (!selected && _visibleIds.length >= maxVisibleServices)) return;
    final next = List<ServiceId>.unmodifiable(
      selected ? _visibleIds.where((entry) => entry != id) : [..._visibleIds, id],
    );
    final revision = ++_selectionRevision;
    _select(next);
    var failed = false;
    try {
      failed = !listEquals(next, _selection(await _saveSelection(next)));
    } on Exception {
      failed = true;
    }
    if (_disposed || revision != _selectionRevision || failed == _storageFailed) return;
    _storageFailed = failed;
    notifyListeners();
  }

  void _select(List<ServiceId> next) {
    _queued.removeWhere((id) => !next.contains(id));
    _queued.addAll(next.where((id) => !_visibleIds.contains(id) && !_pending.contains(id)));
    _visibleIds = next;
    notifyListeners();
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (_disposed || !_enabled || _inFlight) return;
    final due = _due;
    final delay = due?.difference(_now());
    // A zero-duration timer lets widget and lifecycle updates settle first.
    _timer = Timer(
      _queued.isNotEmpty || delay == null || delay.isNegative ? Duration.zero : delay,
      () {
        _timer = null;
        final ids = _queued.isEmpty ? _visibleIds : _queued.toList();
        _queued.clear();
        unawaited(request(ids));
      },
    );
  }

  Future<void> request(List<ServiceId> input) async {
    if (_disposed || !_enabled) return;
    final ids = input.toSet().toList(growable: false);
    if (ids.isEmpty) return;
    if (_inFlight) {
      if (_pending.isEmpty) _queued.addAll(ids);
      return;
    }
    final epoch = _epoch;
    _timer?.cancel();
    _timer = null;
    _inFlight = true;
    _queued.removeAll(ids);
    _errors = Set.unmodifiable(_errors.difference(ids.toSet()));
    _pending = Set.unmodifiable(ids);
    notifyListeners();
    try {
      final batch = _object(await _check(ids));
      if (_disposed || epoch != _epoch) return;
      final rows = batch['results'];
      if (rows is! List || rows.length > ServiceId.values.length ||
          _number(batch, 'checkedAt') == null || batch['viaProxy'] is! bool) {
        throw const FormatException('服务检测批次无效');
      }
      final results = {..._results};
      final errors = {..._errors};
      for (final id in ids) {
        final matches = rows.where((value) => value is Map && value['id'] == id.name);
        try {
          results[id] = ServiceResult.fromJson(matches.single);
          errors.remove(id);
        } on FormatException {
          errors.add(id);
        } on StateError {
          errors.add(id);
        }
      }
      _results = Map.unmodifiable(results);
      _errors = Set.unmodifiable(errors);
    } on Exception {
      if (!_disposed && epoch == _epoch) _errors = Set.unmodifiable({..._errors, ...ids});
    } finally {
      _inFlight = false;
      if (!_disposed) {
        if (epoch == _epoch) {
          _pending = const {};
          _due = _now().add(_nextDelay());
          notifyListeners();
        }
        _schedule();
      }
    }
  }

  Duration _nextDelay() {
    final ipcFailure = _visibleIds.any(_errors.contains);
    final transportFailure = _visibleIds.any(
      (id) => {'timeout', 'network_error'}.contains(_results[id]?.status),
    );
    if (!ipcFailure && !transportFailure) {
      _retry = 0;
      _fastRetryUsed = false;
      return serviceRefreshInterval;
    }
    if (ipcFailure && !_fastRetryUsed) {
      _fastRetryUsed = true;
      return const Duration(seconds: 2);
    }
    const retry = [30, 60, 120, 300];
    final delay = retry[_retry];
    if (_retry < retry.length - 1) _retry++;
    return Duration(seconds: delay);
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
