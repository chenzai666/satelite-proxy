import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
  final _pending = <int, Completer<Object?>>{};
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
    _pending[id] = reply;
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
      final reply = _pending.remove(id);
      if (reply == null) return;
      if (message['error'] is String) {
        // Backend error strings may contain user input or filesystem paths.
        reply.completeError(BackendFailure.reply);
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
    for (final reply in _pending.values) {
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
  ProxyNode.fromJson(Map<String, Object?> json)
    : id = textField(json['id']) ?? (throw BackendFailure.reply),
      name = textField(json['name']) ?? '未命名节点',
      protocol = textField(json['protocol']),
      subscriptionId = textField(json['subscription_id']),
      subscription = textField(json['subscription_name']),
      latency = integerField(json['latency_ms']),
      latencyMethod = textField(json['latency_method']),
      latencyError = textField(json['latency_error']),
      favorite = json['favorite'] == true;

  final String id;
  final String name;
  final String? protocol;
  final String? subscriptionId;
  final String? subscription;
  final int? latency;
  final String? latencyMethod;
  final String? latencyError;
  final bool favorite;
}

final class LatencyReading {
  LatencyReading.fromJson(Map<String, Object?> json)
    : milliseconds = integerField(json['latency_ms']),
      isTcp = textField(json['method'])?.toLowerCase() == 'tcp',
      hasError = textField(json['error']) != null,
      errorCode = textField(json['error']);

  final int? milliseconds;
  final bool isTcp;
  final bool hasError;
  final String? errorCode;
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
