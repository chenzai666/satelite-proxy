import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'proxy_start_failure.dart';

enum BackendFailure implements Exception {
  unavailable, disconnected, timeout, reply, requestTooLarge,
}

Map<String, Object?> responseObject(Object? value) {
  if (value is Map<String, Object?>) return value;
  throw BackendFailure.reply;
}

final class PreviewBackend {
  PreviewBackend._(this._process) {
    // Drain both pipes. Stdout is exclusively JSON IPC, stderr is discarded.
    unawaited(_process.stderr.drain<void>().catchError((Object _) {}));
    _process.stdin.done.then<void>((_) {}, onError: (Object _) {
      _disconnect(BackendFailure.disconnected);
    });
    // Stdout may still hold the final reply when exitCode completes.
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _receive,
          onError: (Object _) => _disconnect(BackendFailure.disconnected),
          onDone: () => _disconnect(BackendFailure.disconnected),
        );
  }

  static Future<PreviewBackend> open({bool migration = false}) async {
    final override = Platform.environment['SATELITE_PREVIEW_BACKEND'];
    final sibling = File(Platform.resolvedExecutable).parent.uri.resolve(
      'satelite-proxy.exe',
    );
    final executable = override != null && override.isNotEmpty
        ? File(override).absolute.path
        : File.fromUri(sibling).path;
    try {
      final process = await Process.start(
        executable,
        [migration ? '--flutter-migrate' : '--flutter-backend'],
        includeParentEnvironment: true,
      );
      return PreviewBackend._(process);
    } on ProcessException {
      throw BackendFailure.unavailable;
    }
  }

  final Process _process;
  static const _maxRequestBytes = 16 * 1024 * 1024 + 8192;
  final _pending = <int, ({Completer<Object?> reply, bool includeStartFailure})>{};
  final _disconnected = Completer<BackendFailure>();
  Future<void> _pipeWrites = Future.value();
  Future<void>? _closing;
  int _nextId = 0;
  void Function(String event, Object? data)? onEvent;

  bool get connected => !_disconnected.isCompleted && _closing == null;
  Future<BackendFailure> get disconnected => _disconnected.future;

  Future<Object?> request(
    String method, {
    Map<String, Object?>? params,
    Duration? timeout = const Duration(seconds: 15),
    bool disconnectOnTimeout = true,
    bool includeStartFailure = false,
  }) async {
    if (!connected) throw BackendFailure.disconnected;
    final id = ++_nextId;
    final message = jsonEncode({
      'id': id,
      'method': method,
      if (params != null) 'params': params,
    });
    final bytes = utf8.encode('$message\n');
    if (bytes.length > _maxRequestBytes) throw BackendFailure.requestTooLarge;
    final reply = Completer<Object?>();
    _pending[id] = (
      reply: reply,
      includeStartFailure: includeStartFailure && method == 'start',
    );
    try {
      // Subscribe before writing so a synchronous pipe failure is observed.
      final result = timeout == null
          ? reply.future
          : reply.future.timeout(
              timeout,
              onTimeout: () {
                if (disconnectOnTimeout) _disconnect(BackendFailure.timeout);
                throw BackendFailure.timeout;
              },
            );
      final write = _pipeWrites.then<void>((_) async {
        if (!connected || !_pending.containsKey(id)) return;
        _process.stdin.add(bytes);
        await _process.stdin.flush();
      });
      _pipeWrites = write.then<void>((_) {}, onError: (Object _) {
        _disconnect(BackendFailure.disconnected);
      });
      return await result;
    } finally {
      _pending.remove(id);
    }
  }

  void _receive(String line) {
    if (line.isEmpty || _disconnected.isCompleted) return;
    try {
      final message = responseObject(jsonDecode(line));
      if (message['event'] case final String event when !message.containsKey('id')) {
        onEvent?.call(event, message['data']);
        return;
      }
      final id = message['id'];
      if (id is! int) throw BackendFailure.reply;
      final pending = _pending.remove(id);
      if (pending == null) return;
      final reply = pending.reply;
      if (message['error'] case final String error) {
        // Backend error strings may contain user input or filesystem paths.
        reply.completeError(pending.includeStartFailure
            ? ProxyStartFailure.fromReply(error)
            : BackendFailure.reply);
      } else if (message.containsKey('result')) {
        reply.complete(message['result']);
      } else {
        reply.completeError(BackendFailure.reply);
      }
    } on FormatException {
      _disconnect(BackendFailure.disconnected);
    } on BackendFailure {
      _disconnect(BackendFailure.disconnected);
    }
  }

  void _disconnect(BackendFailure failure) {
    if (_disconnected.isCompleted) return;
    _disconnected.complete(failure);
    for (final pending in _pending.values) {
      final reply = pending.reply;
      if (!reply.isCompleted) reply.completeError(failure);
    }
    _pending.clear();
  }

  Future<void> close() => _closing ??= _closeInput();

  Future<void> shutdown() async {
    // Wait for the cleanup result. A rejected RPC leaves the pipes open so
    // the controller can refresh status and the user can retry.
    await request('shutdown', timeout: null);
    await waitForExit();
    await close();
  }

  Future<void> _closeInput() async {
    try {
      await _pipeWrites;
      await _process.stdin.close();
    } on Object {
      // A child that already exited may have closed the input pipe.
    } finally {
      _disconnect(BackendFailure.disconnected);
    }
  }

  Future<void> waitForExit() async {
    await _process.exitCode;
  }
}

String? textField(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

/// Show regular Explorer paths while leaving handles and IPC values unchanged.
String displayWindowsPath(String path) {
  const extended = '\\\\?\\';
  if (!path.startsWith(extended)) return path;
  final tail = path.substring(extended.length);
  if (tail.toUpperCase().startsWith('UNC\\')) return '\\\\${tail.substring(4)}';
  if (RegExp(r'^[A-Za-z]:\\').hasMatch(tail)) return tail;
  // Volume GUIDs and device namespaces have no equivalent drive-letter path.
  return path;
}

int? integerField(Object? value) => value is int && value >= 0 ? value : null;

enum CaptureMode {
  off('关闭'),
  system('系统代理'),
  tun('TUN');

  const CaptureMode(this.label);
  final String label;

  static CaptureMode? fromJson(Object? value) => switch (value) {
    'off' => off,
    'system' => system,
    'tun' => tun,
    _ => null,
  };
}

enum OutboundMode {
  rule('规则'), global('全局'), direct('直连');

  const OutboundMode(this.label);
  final String label;
}

final class ProxyStatus {
  ProxyStatus.fromJson(Map<String, Object?> json)
    : running = json['running'] == true,
      coreState = textField(json['core_state']),
      coreType = textField(json['core_type']),
      uploadSpeed = integerField(json['upload_speed']),
      downloadSpeed = integerField(json['download_speed']),
      uploadTotal = integerField(json['upload_total']),
      downloadTotal = integerField(json['download_total']),
      connections = integerField(json['connections']),
      mixedPort = integerField(json['mixed_port']),
      currentNodeId = textField(json['current_node_id']),
      outboundMode = textField(json['outbound_mode']),
      autoSelect = textField(json['auto_select']),
      captureMode = CaptureMode.fromJson(json['capture_mode']),
      coreStartedAt = integerField(json['core_started_at']),
      runtimeProfileId = textField(json['runtime_profile_id']),
      customInboundPort = integerField(json['custom_inbound_port']),
      serviceRouteEpoch = integerField(json['service_route_epoch']),
      memoryBytes = integerField(json['core_memory_bytes']),
      sidecarRunning = json['sidecar_running'] == true,
      trafficBreakdown = json['traffic_breakdown'] is Map<String, Object?>
          ? responseObject(json['traffic_breakdown']) : null,
      hasError = textField(json['error']) != null {
    if (json['running'] is! bool) throw BackendFailure.reply;
  }

  final bool running;
  final String? coreState;
  final String? coreType;
  final int? uploadSpeed;
  final int? downloadSpeed;
  final int? uploadTotal;
  final int? downloadTotal;
  final int? connections;
  final int? mixedPort;
  final String? currentNodeId;
  final String? outboundMode;
  final String? autoSelect;
  final CaptureMode? captureMode;
  final int? coreStartedAt;
  final String? runtimeProfileId;
  final int? customInboundPort;
  final int? serviceRouteEpoch;
  final int? memoryBytes;
  final bool sidecarRunning;
  final Map<String, Object?>? trafficBreakdown;
  final bool hasError;

  bool get transitioning => coreState == 'starting' || coreState == 'stopping';
  Object get routeKey => (
    running, coreType, coreStartedAt, runtimeProfileId, outboundMode,
    currentNodeId, mixedPort, captureMode, customInboundPort,
  );
}

final class ProxyNode {
  const ProxyNode._({
    required this.id,
    required this.name,
    required this.protocol,
    this.server,
    this.port,
    required this.subscriptionId,
    required this.subscription,
    required this.latency,
    required this.latencyAt,
    required this.latencyMethod,
    required this.latencyError,
    required this.favorite,
  });

  ProxyNode.fromJson(Map<String, Object?> json)
    : id = textField(json['id']) ?? (throw BackendFailure.reply),
      name = textField(json['name']) ?? '未命名节点',
      protocol = textField(json['protocol']),
      server = textField(json['server']),
      port = integerField(json['port']),
      subscriptionId = textField(json['subscription_id']),
      subscription = textField(json['subscription_name']),
      latency = integerField(json['latency_ms']),
      latencyAt = integerField(json['latency_at']),
      latencyMethod = textField(json['latency_method']),
      latencyError = textField(json['latency_error']),
      favorite = json['favorite'] == true;

  final String id;
  final String name;
  final String? protocol;
  final String? server;
  final int? port;
  final String? subscriptionId;
  final String? subscription;
  final int? latency;
  final int? latencyAt;
  final String? latencyMethod;
  final String? latencyError;
  final bool favorite;

  String? get subscriptionDisplay =>
      formatSubscriptionLabel(subscription, subscriptionId);

  ProxyNode withReading(LatencyReading reading) {
    final ok = reading.milliseconds != null && reading.milliseconds! >= 0;
    return ProxyNode._(
      id: id,
      name: name,
      protocol: protocol,
      server: server,
      port: port,
      subscriptionId: subscriptionId,
      subscription: subscription,
      latency: reading.milliseconds,
      latencyAt: reading.testedAt ?? latencyAt,
      latencyMethod: reading.method ?? latencyMethod,
      latencyError: ok ? null : reading.errorCode,
      favorite: favorite,
    );
  }
}

String? formatSubscriptionLabel(String? name, String? id) {
  final cleanName = textField(name);
  final cleanId = textField(id);
  if (cleanName == null && cleanId == null) return null;
  if (cleanName == null) return cleanId;
  final tail = cleanId != null
      ? (cleanId.length > 4
          ? cleanId.substring(cleanId.length - 4)
          : cleanId).toLowerCase()
      : '';
  return tail.isNotEmpty ? '$cleanName(id:$tail)' : cleanName;
}

final class LatencyReading {
  const LatencyReading({
    this.milliseconds,
    this.testedAt,
    this.method,
    this.errorCode,
  });

  LatencyReading.fromJson(Map<String, Object?> json)
    : milliseconds = integerField(json['latency_ms']),
      testedAt = integerField(json['tested_at']) ?? integerField(json['latency_at']),
      method = textField(json['method']) ?? textField(json['latency_method']),
      errorCode = textField(json['error']) ?? textField(json['latency_error']);

  static final _safeErrorPrefix =
      RegExp(r'^(timeout|unsupported|config|tls|connection|http|core|missing_core):');
  static const _legacyQuicPingError =
      'QUIC-only protocol: no TCP port to ping — use the real-latency test with the core running';
  static const _legacyNoCoreError =
      'core not running: start the proxy to test this protocol';

  final int? milliseconds;
  final int? testedAt;
  final String? method;
  final String? errorCode;

  bool get isTcp => method?.toLowerCase() == 'tcp';
  bool get isRealMethod => method == 'clash_api' || (method?.endsWith('_http') ?? false);
  bool get isReachabilityOnly =>
      method == 'tcp' ||
      (method == 'unsupported' &&
          (errorCode == _legacyQuicPingError || errorCode == _legacyNoCoreError));

  String? get failureKind {
    final ms = milliseconds;
    if (ms != null && ms >= 0) return null;
    final error = errorCode;
    if (error != null) {
      final match = _safeErrorPrefix.firstMatch(error);
      if (match != null) return match.group(1);
      if (error == 'timeout') return 'timeout';
    }
    if (method == 'unsupported' && isReachabilityOnly) return 'unsupported';
    if (error != null) return 'failed';
    if (method == 'unsupported') return 'unsupported';
    if (testedAt != null) return 'failed';
    return null;
  }

  bool get hasError => failureKind != null;

  String? get errorDetail {
    final error = errorCode;
    if (!hasError || error == null) return null;
    return _safeErrorPrefix.hasMatch(error) ? error : null;
  }

  String? failureLabel({bool english = false}) => switch (failureKind) {
    'timeout' => english ? 'Timeout' : '超时',
    'unsupported' => english ? 'Unsupported' : '不支持',
    'config' => english ? 'Config error' : '配置错误',
    'tls' => english ? 'TLS error' : 'TLS 错误',
    'connection' => english ? 'Connection failed' : '连接失败',
    'http' => english ? 'HTTP error' : 'HTTP 异常',
    'core' => english ? 'Core error' : '内核异常',
    'missing_core' => english ? 'Missing core' : '缺少内核',
    'failed' => english ? 'Failed' : '失败',
    _ => null,
  };
}

LatencyReading? readingFromProxyNode(ProxyNode node) {
  if (node.latency == null &&
      node.latencyError == null &&
      node.latencyMethod != 'unsupported' &&
      node.latencyAt == null) {
    return null;
  }
  return LatencyReading(
    milliseconds: node.latency,
    testedAt: node.latencyAt,
    method: node.latencyMethod,
    errorCode: node.latencyError,
  );
}

LatencyReading mergeLatencyReading(LatencyReading? current, LatencyReading incoming) {
  if (current != null) {
    if (incoming.isReachabilityOnly && current.isRealMethod) return current;
    if (incoming.testedAt != null &&
        current.testedAt != null &&
        incoming.testedAt! < current.testedAt!) {
      return current;
    }
  }
  final ok = incoming.milliseconds != null && incoming.milliseconds! >= 0;
  return LatencyReading(
    milliseconds: incoming.milliseconds,
    testedAt: incoming.testedAt ?? current?.testedAt,
    method: incoming.method ?? current?.method,
    errorCode: ok ? null : incoming.errorCode,
  );
}

final class ExitInfo {
  ExitInfo.fromJson(Map<String, Object?> json)
    : ip = textField(json['ip']) ?? (throw BackendFailure.reply),
      source = textField(json['source']),
      country = textField(json['countryCode']),
      direct = json['viaProxy'] == false,
      checkedAt = integerField(json['checkedAt']);

  final String ip;
  final String? source;
  final String? country;
  final bool direct;
  final int? checkedAt;
}

final class CoreDownloadProgress {
  const CoreDownloadProgress({
    required this.kind,
    required this.stage,
    required this.downloaded,
    this.total,
    this.percent,
    this.viaProxy = false,
  });

  CoreDownloadProgress.fromJson(Map<String, Object?> json)
    : kind = textField(json['kind']) ?? (throw BackendFailure.reply),
      stage = textField(json['stage']) ?? 'downloading',
      downloaded = integerField(json['downloaded']) ?? 0,
      total = integerField(json['total']),
      percent = integerField(json['percent']),
      viaProxy = json['via_proxy'] == true;

  final String kind;
  final String stage;
  final int downloaded;
  final int? total;
  final int? percent;
  final bool viaProxy;
}
