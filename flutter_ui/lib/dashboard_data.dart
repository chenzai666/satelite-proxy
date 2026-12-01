import 'backend.dart';

class DashboardSummary {
  DashboardSummary.fromJson(Object? payload)
    : this._(responseObject(payload));

  DashboardSummary._(Map<String, Object?> json)
    : coreVersion = textField(json['core_version']),
      lanIp = textField(json['lan_ip']),
      allowLan = dashboardBool(json['allow_lan']),
      extraInbounds = dashboardInbounds(json['extra_inbounds']),
      activity = dashboardObjects(json['activity'])?.toList(growable: false),
      profiles = dashboardObjects(json['profiles'])
          ?.map(DashboardProfile.fromJson).toList(growable: false);

  final String? coreVersion;
  final String? lanIp;
  final bool? allowLan;
  final List<DashboardInbound>? extraInbounds;
  final List<Map<String, Object?>>? activity;
  final List<DashboardProfile>? profiles;

  String? profileName(String? id) {
    for (final profile in profiles ?? const <DashboardProfile>[]) {
      if (profile.id == id) return profile.name;
    }
    return null;
  }
}

class DashboardSettings {
  DashboardSettings.fromJson(Object? payload)
    : this._(responseObject(payload));

  DashboardSettings._(Map<String, Object?> json)
    : coreType = textField(json['core_type']),
      mixedPort = dashboardPort(json['mixed_port']),
      allowLan = dashboardBool(json['allow_lan']),
      autoSelect = DashboardAutoSelect.parse(json['auto_select']) ??
          switch (json['smart_switch']) {
            true => DashboardAutoSelect.smart,
            false => DashboardAutoSelect.off,
            _ => null,
          },
      extraInbounds = dashboardInbounds(json['extra_inbounds']) ?? const [];

  final String? coreType;
  final int? mixedPort;
  final bool? allowLan;
  final DashboardAutoSelect? autoSelect;
  final List<DashboardInbound> extraInbounds;
}

enum DashboardAutoSelect {
  off('关闭'), kernel('内核'), smart('智能');

  const DashboardAutoSelect(this.label);
  final String label;

  static DashboardAutoSelect? parse(Object? value) => switch (value) {
    'off' => off,
    'kernel' => kernel,
    'smart' => smart,
    _ => null,
  };
}

class DashboardProfile {
  DashboardProfile.fromJson(Map<String, Object?> json)
    : id = textField(json['id']) ?? (throw BackendFailure.reply),
      name = textField(json['name']) ?? (throw BackendFailure.reply),
      enabled = json['enabled'] == true,
      custom = json['source_kind'] == 'custom',
      traffic = dashboardObject(json['traffic']);

  final String id;
  final String name;
  final bool enabled;
  final bool custom;
  final Map<String, Object?>? traffic;
}

class DashboardInbound {
  DashboardInbound.fromJson(Map<String, Object?> json)
    : kind = textField(json['kind']),
      port = dashboardPort(json['port']),
      allowLan = dashboardBool(json['allow_lan']);

  final String? kind;
  final int? port;
  final bool? allowLan;

  String get address => '${kind ?? ''} ${switch (allowLan) {
    true => '0.0.0.0', false => '127.0.0.1', null => '',
  }}:$port'.trim();
}

List<DashboardInbound>? dashboardInbounds(Object? value) => dashboardObjects(value)
    ?.map(DashboardInbound.fromJson)
    .where((inbound) => inbound.port != null)
    .toList(growable: false);

List<DashboardProfile> dashboardVisibleProfiles(List<DashboardProfile> profiles) {
  final enabled = profiles.where((profile) => profile.enabled).toList(growable: false);
  return enabled.isEmpty ? profiles.take(1).toList(growable: false) : enabled;
}

class DashboardQuota {
  const DashboardQuota({this.used, this.total, this.remaining});

  factory DashboardQuota.fromProfiles(Iterable<DashboardProfile> profiles) {
    var used = 0;
    var total = 0;
    int? remaining;
    for (final profile in profiles) {
      final traffic = profile.traffic;
      final limit = integerField(traffic?['total']) ?? 0;
      final left = integerField(traffic?['quota_remaining']);
      if (limit > 0) {
        final counted = (integerField(traffic?['upload']) ?? 0) +
            (integerField(traffic?['download']) ?? 0);
        used += counted == 0 && left != null ? (limit - left).clamp(0, limit).toInt() : counted;
        total += limit;
      } else if (left != null) {
        remaining = (remaining ?? 0) + left;
      }
    }
    return total > 0 ? DashboardQuota(used: used, total: total)
        : DashboardQuota(remaining: remaining);
  }

  final int? used;
  final int? total;
  final int? remaining;

  double? get ratio => total == null ? null : (used! / total!).clamp(0.0, 1.0).toDouble();
  String get label => total != null ? '${dashboardBytes(used)} / ${dashboardBytes(total)}'
      : remaining != null ? '剩余 ${dashboardBytes(remaining)}' : '—';
}

Map<String, Object?>? dashboardObject(Object? value) =>
    value is Map<String, Object?> ? value : null;

Iterable<Map<String, Object?>>? dashboardObjects(Object? value) =>
    value is List ? value.whereType<Map<String, Object?>>() : null;

int? dashboardPort(Object? value) => value is int && value > 0 && value <= 65535 ? value : null;

bool? dashboardBool(Object? value) => value is bool ? value : null;

String dashboardBytes(int? value, {bool speed = false}) {
  if (value == null || value < 0) return '—';
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB', 'EB', 'ZB', 'YB'];
  var amount = value.toDouble();
  var unit = 0;
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit++;
  }
  final number = amount.toStringAsFixed(unit == 0 || amount >= 100 ? 0 : 1);
  return '$number ${units[unit]}${speed ? '/s' : ''}';
}

String dashboardCoreName(String? kind) => switch (kind) {
  'singbox' => 'sing-box', 'xray' => 'Xray', 'mihomo' => 'mihomo', _ => '—',
};

String dashboardUptime(ProxyStatus? status) {
  final started = status?.coreStartedAt;
  if (status?.running != true || started == null) return '—';
  final elapsed = DateTime.now().millisecondsSinceEpoch ~/ 1000 - started;
  final seconds = elapsed < 0 ? 0 : elapsed;
  return [seconds ~/ 3600, seconds ~/ 60 % 60, seconds % 60]
      .map((part) => part.toString().padLeft(2, '0')).join(':');
}
