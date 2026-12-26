import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'backend.dart';
import 'dashboard_appearance.dart';
import 'dashboard_visual.dart';
import 'exit_lookup.dart';
import 'proxy_start_failure.dart';
import 'service_status.dart';

final class PreviewController extends ChangeNotifier {
  PreviewController(
    this._notice, {
    this.onProxyStartFailure,
    DashboardAppearance initialAppearance = const DashboardAppearance(),
    bool initialPureBlack = false,
  })  : appearance = initialAppearance,
        _initialPureBlack = initialPureBlack;

  final void Function(String) _notice;
  final void Function(ProxyStartFailure failure, String fallback)? onProxyStartFailure;
  final bool _initialPureBlack;
  final status = ValueNotifier<ProxyStatus?>(null);
  final coreDownloadProgress = ValueNotifier<CoreDownloadProgress?>(null);
  final customLatencyResults = ValueNotifier<Map<String, LatencyReading>>(const {});
  final _readings = <String, LatencyReading>{};
  final _probingBatchIds = <String>{};
  bool _probingBatchPing = false;
  bool _latencyNotifyScheduled = false;
  int _readingEpoch = 0;
  late final serviceStatus = ServiceStatusMonitor(
    check: _checkServices,
    saveSelection: _saveServiceSelection,
  );
  late final exitLookup = ExitLookup(
    readExit: () async => ExitInfo.fromJson(responseObject(await _readIp('exit_ip'))),
    readMetadata: (ip) async => IpMetadata.fromJson(
      responseObject(await _readIp('ip_metadata', {'ip': ip})),
    ),
  );

  PreviewBackend? _backend;
  Future<void>? _opening;
  Future<void>? _statusFlight;
  Future<Object?>? _pageFlight;
  Future<void>? _operationFlight;
  Future<bool>? _shutdownFlight;
  Timer? _nextPoll;
  bool _visible = false;
  bool _dashboardVisible = true;
  bool _closed = false;
  int _backendGeneration = 0;
  int? _serviceRouteEpoch;
  int? _backgroundSubscriptionRevision;

  String? operation;
  String? testingNode;
  String? connectionError;
  String? nodesError;
  String? configApplyStatus;
  List<ProxyNode>? nodes;
  List<({int up, int down})> traffic = const [];
  DashboardAppearance appearance = const DashboardAppearance();
  Map<String, Object?> settings = const {};
  Map<String, Object?> uiPreferences = const {};
  @visibleForTesting
  bool forceCanAct = false;

  bool get connecting => _opening != null;
  bool get exiting => _shutdownFlight != null;
  bool get connected => _backend?.connected == true && connectionError == null;
  int get backendGeneration => _backendGeneration;
  int? get backgroundSubscriptionRevision => _backgroundSubscriptionRevision;
  bool get ready => connected && status.value != null;
  bool get english => settings['locale'] == 'en';
  bool get pureBlack =>
      uiPreferences.containsKey('pure_black')
          ? uiPreferences['pure_black'] == true
          : _initialPureBlack;
  bool get canConnect =>
      !_closed && !exiting && !connecting && !connected && operation == null;
  bool get canRequest =>
      forceCanAct || (!_closed && !exiting && !connecting && ready && operation == null);
  bool get canAct => forceCanAct || (canRequest && !status.value!.transitioning);
  bool get canImport => canAct && !status.value!.running;
  Set<String> get probingNodeIds => Set.unmodifiable(_probingBatchIds);
  bool get probingBatch => _probingBatchIds.isNotEmpty;
  bool get probingBatchPing => _probingBatchPing;

  LatencyReading? readingFor(String id) {
    final live = _readings[id];
    if (live != null) return live;
    final list = nodes;
    if (list != null) {
      for (final node in list) {
        if (node.id == id) return readingFromProxyNode(node);
      }
    }
    return null;
  }

  void _applyReadings(Map<String, LatencyReading> updates) {
    if (updates.isEmpty) return;
    _readingEpoch++;
    final merged = <String, LatencyReading>{};
    for (final entry in updates.entries) {
      final resolved = mergeLatencyReading(readingFor(entry.key), entry.value);
      _readings[entry.key] = resolved;
      merged[entry.key] = resolved;
    }
    final currentNodes = nodes;
    if (currentNodes != null) {
      var changed = false;
      final nextNodes = <ProxyNode>[
        for (final node in currentNodes)
          if (merged[node.id] case final reading?)
            () {
              changed = true;
              return node.withReading(reading);
            }()
          else
            node,
      ];
      if (changed) {
        nodes = List.unmodifiable(nextNodes);
      }
    }
  }

  void _scheduleLatencyNotify() {
    if (_latencyNotifyScheduled || _closed) return;
    _latencyNotifyScheduled = true;
    scheduleMicrotask(() {
      _latencyNotifyScheduled = false;
      if (!_closed) _notify();
    });
  }

  @visibleForTesting
  void setProbingNodeIdsForTest(Iterable<String> ids, {bool ping = false}) {
    _probingBatchIds
      ..clear()
      ..addAll(ids);
    _probingBatchPing = ping;
    _notify();
  }

  @visibleForTesting
  void handleBackendEvent(String event, Object? data) {
    if (_closed) return;
    if (event == 'core_download_progress' && data is Map<String, Object?>) {
      try {
        coreDownloadProgress.value = CoreDownloadProgress.fromJson(data);
      } on BackendFailure {
        // 忽略格式异常的进度推送，不中断主连接。
      }
      return;
    }
    if (event == 'latency_result' && data is Map<String, Object?>) {
      final id = textField(data['id']);
      if (id == null || id.isEmpty) return;
      final reading = LatencyReading.fromJson(data);
      _probingBatchIds.remove(id);
      if (data['custom'] == true) {
        final next = Map<String, LatencyReading>.from(customLatencyResults.value);
        next[id] = mergeLatencyReading(next[id], reading);
        customLatencyResults.value = Map.unmodifiable(next);
      } else {
        _applyReadings({id: reading});
      }
      _scheduleLatencyNotify();
      return;
    }
    if (event == 'node_latency_changed' && data is List) {
      final updates = <String, LatencyReading>{};
      for (final row in data) {
        if (row is! Map<String, Object?>) continue;
        final id = textField(row['id']);
        if (id == null || id.isEmpty) continue;
        updates[id] = LatencyReading.fromJson(row);
      }
      if (updates.isNotEmpty) {
        _applyReadings(updates);
        _scheduleLatencyNotify();
      }
    }
  }

  ProxyNode? get currentNode {
    final id = status.value?.currentNodeId;
    if (id == null) return null;
    for (final node in nodes ?? const <ProxyNode>[]) {
      if (node.id == id) return node;
    }
    return null;
  }

  Future<void> connect() async {
    if (!canConnect) return;
    final attempt = _open();
    _opening = attempt;
    _notify();
    try {
      await attempt;
    } finally {
      _opening = null;
      _notify();
      _schedule(immediate: true);
    }
  }

  Future<void> _open() async {
    connectionError = null;
    final previous = _backend;
    try {
      if (previous != null) {
        await previous.close().timeout(const Duration(seconds: 3));
        await previous.waitForExit().timeout(const Duration(seconds: 3));
        _backend = null;
      }
      if (_closed) return;

      final backend = await PreviewBackend.open();
      _backend = backend;
      _backendGeneration++;
      _serviceRouteEpoch = null;
      _backgroundSubscriptionRevision = null;
      if (_closed) {
        unawaited(backend.close());
        return;
      }

      connectionError = null;
      settings = const {};
      uiPreferences = const {};
      nodes = null;
      nodesError = null;
      _readings.clear();
      _probingBatchIds.clear();
      _probingBatchPing = false;
      testingNode = null;
      coreDownloadProgress.value = null;
      customLatencyResults.value = const {};
      backend.onEvent = (event, data) {
        if (_closed || !identical(_backend, backend)) return;
        handleBackendEvent(event, data);
      };
      unawaited(backend.disconnected.then((failure) {
        if (_closed || !identical(_backend, backend)) return;
        if (!exiting) _forgetStatus(failure);
        unawaited(backend.close());
      }));
      // A desktop engine can report no lifecycle state before its window gets
      // focus. The first snapshot must work independently of the poll timer.
      await _readStatus(backend);
      if (!_closed && ready && identical(backend, _backend)) {
        try {
          _acceptSettings(await backend.request('settings_get'));
        } on BackendFailure {
          if (!_closed) _notice('无法读取首页动效设置。');
        }
        try {
          final prefs = await backend.request('ui_preferences_get');
          if (!_closed) uiPreferences = Map.unmodifiable(responseObject(prefs));
        } on BackendFailure {
          if (!_closed) _notice('无法读取已保存的界面布局。');
        }
        _publishVisibility();
        try {
          final selection = await backend.request('get_service_card_selection');
          if (!_closed) serviceStatus.restoreSelection(selection);
        } on BackendFailure {
          if (!_closed) serviceStatus.selectionUnavailable();
        }
        try {
          await _loadNodes(backend);
        } on BackendFailure {
          if (!_closed) nodesError = '无法读取节点，请重试。';
        }
      }
    } on TimeoutException {
      connectionError = '后端正在退出，请稍后重试。';
    } on BackendFailure {
      connectionError = '无法启动预览后端，请检查可执行文件和预览数据目录。';
    }
  }

  void setVisible(bool visible) {
    if (_visible == visible || _closed) return;
    _visible = visible;
    _publishVisibility();
    _syncServiceStatus();
    _syncExitLookup();
    if (visible) {
      _schedule(immediate: true);
    } else {
      _nextPoll?.cancel();
    }
  }

  void _publishVisibility() {
    final backend = _backend;
    if (backend == null || !connected || _closed || exiting) return;
    unawaited(backend.request(
      'ui_visibility', params: {'visible': _visible}, disconnectOnTimeout: false,
    ).then<void>((_) {}, onError: (Object _) {}));
  }

  void setDashboardVisible(bool visible) {
    if (_dashboardVisible == visible || _closed) return;
    _dashboardVisible = visible;
    _syncServiceStatus();
    _syncExitLookup();
    if (visible) exitLookup.revisitDashboard();
  }

  void _syncExitLookup() {
    final current = status.value;
    exitLookup.update(
      route: current == null || !connected ? null : (_backendGeneration, current.routeKey),
      enabled: _visible && _dashboardVisible && canAct,
    );
  }

  Future<Object?> _readIp(String method, [Map<String, Object?>? params]) async {
    final backend = _backend;
    if (!canAct || backend == null) throw BackendFailure.unavailable;
    return backend.request(
      method, params: params, timeout: const Duration(seconds: 40),
      disconnectOnTimeout: false,
    );
  }

  void _syncServiceStatus() {
    final current = status.value;
    final session = current == null || !connected
        ? null : (_backendGeneration, current.routeKey, _serviceRouteEpoch);
    serviceStatus.update(
      session: session,
      enabled: _visible && _dashboardVisible && canAct,
    );
  }

  Future<Object?> _checkServices(List<ServiceId> ids) async {
    final backend = _backend;
    if (!canAct || backend == null) throw BackendFailure.unavailable;
    return backend.request(
      'check_service_status',
      params: {'ids': ids.map((id) => id.name).toList(growable: false)},
      timeout: const Duration(seconds: 40),
      disconnectOnTimeout: false,
    );
  }

  Future<Object?> _saveServiceSelection(List<ServiceId> ids) async {
    final backend = _backend;
    if (!ready || _closed || exiting || backend == null) throw BackendFailure.unavailable;
    return backend.request(
      'set_service_card_selection',
      params: {'ids': ids.map((id) => id.name).toList(growable: false)},
      disconnectOnTimeout: false,
    );
  }

  void _schedule({bool immediate = false}) {
    _nextPoll?.cancel();
    if (_closed || exiting || !_visible || !connected || connecting ||
        operation != null || _statusFlight != null || _pageFlight != null) {
      return;
    }
    _nextPoll = Timer(
      immediate ? Duration.zero : const Duration(seconds: 1),
      _poll,
    );
  }

  void _poll() {
    final backend = _backend;
    if (_closed || exiting || !_visible || !connected || backend == null ||
        operation != null || _statusFlight != null || _pageFlight != null) {
      return;
    }
    final flight = _readStatus(backend);
    _statusFlight = flight;
    unawaited(flight.whenComplete(() {
      _statusFlight = null;
      _schedule();
    }));
  }

  Future<void> _readStatus(
    PreviewBackend backend, {
    bool showConfigApplyFailure = true,
  }) async {
    try {
      final result = await backend.request(
        'status',
        timeout: const Duration(seconds: 6),
      );
      if (!_closed && connected && identical(backend, _backend)) {
        final payload = responseObject(result);
        final snapshot = ProxyStatus.fromJson(payload);
        _setStatus(snapshot, sample: _visible);
        final phase = textField(payload['config_apply_status']);
        if (phase != configApplyStatus) {
          configApplyStatus = phase;
          if (phase == 'error' && showConfigApplyFailure) {
            _notice('配置已保存，但应用到内核失败。请查看内核日志。');
          }
          _notify();
        }
        final revision = integerField(payload['background_subscription_revision']);
        if (revision != null && revision != _backgroundSubscriptionRevision) {
          if (_opening != null) {
            // The initial connection already loads a full node snapshot.
            _backgroundSubscriptionRevision = revision;
          } else {
            try {
              await _loadNodes(backend, disconnectOnTimeout: false);
              if (_closed || !identical(backend, _backend)) return;
              _backgroundSubscriptionRevision = revision;
              _notify();
            } on BackendFailure {
              // Keep the existing list and retry on the next visible poll.
              if (_closed || !identical(backend, _backend)) return;
              const message = '订阅已更新，节点列表刷新失败，将自动重试。';
              if (nodesError != message) {
                nodesError = message;
                _notify();
              }
            }
          }
        }
      }
    } on BackendFailure catch (failure) {
      if (_closed || !identical(backend, _backend)) return;
      _forgetStatus(failure);
      unawaited(backend.close());
    }
  }

  void _setStatus(ProxyStatus next, {bool sample = false}) {
    final previous = status.value;
    final changedRoute = previous?.routeKey != next.routeKey;
    final epoch = next.serviceRouteEpoch;
    final changedServiceEpoch = epoch != null && epoch != _serviceRouteEpoch;
    _serviceRouteEpoch = epoch ?? _serviceRouteEpoch;
    if (changedRoute) {
      traffic = const [];
    }
    final up = next.uploadSpeed;
    final down = next.downloadSpeed;
    if (sample && next.running && up != null && down != null) {
      traffic = List.unmodifiable([
        ...traffic.skip(traffic.length >= 24 ? 1 : 0),
        (up: up, down: down),
      ]);
    }
    status.value = next;
    if (changedRoute || changedServiceEpoch || previous?.transitioning != next.transitioning) {
      _notify();
    }
  }

  void _forgetStatus(BackendFailure failure) {
    connectionError ??= switch (failure) {
      BackendFailure.timeout => '预览后端响应超时。',
      BackendFailure.reply => '预览后端返回的状态无法读取。',
      _ => '预览后端已断开，请检查隔离预览目录及标记后重试。',
    };
    _nextPoll?.cancel();
    configApplyStatus = null;
    traffic = const [];
    status.value = null;
    testingNode = null;
    _probingBatchIds.clear();
    _probingBatchPing = false;
    coreDownloadProgress.value = null;
    customLatencyResults.value = const {};
    _notify();
  }

  Future<bool> _run(
    String method,
    String failureMessage,
    Future<void> Function(PreviewBackend) action, {
    String? nodeId,
    bool refreshAfterFailure = false,
    bool showFailure = true,
  }) async {
    final backend = _backend;
    if (!canRequest || backend == null) return false;
    final finished = Completer<void>();
    _operationFlight = finished.future;
    operation = method;
    testingNode = nodeId;
    _nextPoll?.cancel();
    _notify();
    try {
      // Let the current status read complete before sending user commands.
      // This bounds the queue and prevents old snapshots overwriting updates.
      await _statusFlight;
      await _pageFlight?.then<void>((_) {}, onError: (Object _) {});
      if (_closed || exiting || !connected || !identical(backend, _backend)) {
        return false;
      }
      await action(backend);
      return !_closed;
    } catch (failure) {
      if (failure is! BackendFailure && failure is! ProxyStartFailure) rethrow;
      if (!_closed && refreshAfterFailure && backend.connected) {
        await _readStatus(
          backend,
          showConfigApplyFailure: showFailure && method != 'start',
        );
      }
      if (!_closed && showFailure) {
        final onStartFailure = onProxyStartFailure;
        if (failure is ProxyStartFailure && onStartFailure != null) {
          onStartFailure(failure, failureMessage);
        } else {
          _notice(failure == BackendFailure.requestTooLarge
              ? '请求内容过大，请分批导入。'
              : failureMessage);
        }
      }
      return false;
    } finally {
      operation = null;
      testingNode = null;
      _operationFlight = null;
      finished.complete();
      _notify();
      _schedule();
    }
  }

  Future<void> refreshNodes() async {
    await _run('nodes', '获取节点列表失败。', (backend) async {
      try {
        await _loadNodes(backend);
      } on BackendFailure {
        if (!_closed) nodesError = '无法读取节点，请重试。';
        rethrow;
      }
    });
  }

  Future<void> setDashboardStyle(DashboardVisualStyle style) =>
      updateAppearance({'hero_style': style.name});

  Future<void> setUiMotion(UiMotion motion) =>
      updateAppearance({'ui_motion': motion.name});

  Future<void> updateAppearance(Map<String, Object?> patch) async {
    final saved = await _run('set_dashboard_appearance', '保存界面外观失败。', (backend) async {
      appearance = DashboardAppearance.fromJson(
        await backend.request('set_dashboard_appearance', params: patch),
      );
      settings = Map.unmodifiable({...settings, ...patch});
    });
    if (!saved) throw BackendFailure.reply;
  }

  void _acceptSettings(Object? result) {
    settings = Map.unmodifiable(responseObject(result));
    appearance = DashboardAppearance.fromJson(settings);
  }

  void setSettingsSnapshot(Map<String, Object?> value) {
    if (_closed) return;
    _acceptSettings(value);
    _notify();
  }

  Future<Map<String, Object?>> saveSettings(
    Map<String, Object?> patch, {required bool restart}
  ) async => responseObject(await requestPage('settings_update', {
    'patch': patch, 'restart': restart,
  }));

  // Mode switches, drag-resize and node display controls share the same
  // presentation file. Serialize writes to apply each patch to the latest one.
  Future<void> _preferenceWrites = Future.value();

  Future<void> updateUiPreferences(Map<String, Object?> patch) {
    final backend = _backend;
    if (_closed || exiting || backend == null || !connected) {
      return Future.error(BackendFailure.unavailable);
    }
    final write = _preferenceWrites.then((_) async {
      if (_closed || exiting || !identical(backend, _backend)) {
        throw BackendFailure.disconnected;
      }
      final reply = await backend.request(
        'ui_preferences_update', params: patch, disconnectOnTimeout: false,
      );
      if (_closed || !identical(backend, _backend)) return;
      uiPreferences = Map.unmodifiable(responseObject(reply));
      _notify();
    });
    _preferenceWrites = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  Future<Object?> requestPage(String method, Map<String, Object?> params) async {
    final backend = _backend;
    if (!canRequest || backend == null || _pageFlight != null) {
      throw BackendFailure.unavailable;
    }
    final flight = () async {
      await _statusFlight;
      if (_closed || exiting || !identical(backend, _backend)) {
        throw BackendFailure.disconnected;
      }
      final mutatesProfiles = const {
        'profiles_activate', 'profiles_set_mix', 'profiles_remove',
        'profiles_import_url', 'profiles_import_file', 'profiles_import_text',
        'profiles_import_custom', 'profiles_refresh', 'profiles_refresh_all', 'profiles_update',
        'add_subscription_node', 'set_runtime_source',
      }.contains(method);
      final settingsSnapshot = const {'settings_get', 'settings_update', 'regenerate_api_secret'}
          .contains(method);
      final coreChanged = const {'core_switch', 'core_restore', 'core_download'}.contains(method);
      final editsNode = const {'node_editor_add', 'node_editor_update'}.contains(method);
      final longAction = const {
        'settings_update', 'regenerate_api_secret', 'enable_uwp_loopback', 'restart_proxy', 'smart_switch_now',
        'core_list', 'core_switch', 'core_download', 'core_restore', 'core_check_update',
        'core_app_update', 'core_app_download', 'core_app_apply', 'core_geodata',
        'dns_diagnose', 'dns_test_lookup', 'rules_refresh_remote',
        'rules_remote_items', 'rules_create', 'rules_update', 'rules_geodata', 'chain_diagnose',
        'node_editor_add', 'node_editor_update', 'test_custom_nodes_latency',
        'fetch_mihomo_template', 'save_mihomo_template', 'profiles_core_support',
        'profiles_read_qr_image', 'profiles_capture_qr_screen', 'set_runtime_source',
      }.contains(method);
      Object? result;
      try {
        result = await backend.request(method, params: params,
          timeout: mutatesProfiles || longAction ? null : const Duration(seconds: 15));
      } on BackendFailure {
        if (method == 'settings_update' && !_closed && backend.connected) {
          // Production saves the settings before it attempts the kernel restart.
          _acceptSettings(await backend.request('settings_get'));
          await _readStatus(backend);
          _notify();
        }
        rethrow;
      }
      final nodeSaved = editsNode && responseObject(result)['ok'] == true;
      if (!_closed && identical(backend, _backend) && (mutatesProfiles || coreChanged || nodeSaved)) {
        try {
          await _loadNodes(backend);
        } on BackendFailure {
          if (!_closed) nodesError = '配置已保存，节点列表刷新失败。';
        }
        await _readStatus(backend);
        if (mutatesProfiles || nodeSaved) {
          _acceptSettings(await backend.request('settings_get'));
        }
        _notify();
      }
      if (!_closed && identical(backend, _backend) && (settingsSnapshot || coreChanged)) {
        _acceptSettings(coreChanged ? await backend.request('settings_get') : result);
        if (method != 'settings_get' && !coreChanged) await _readStatus(backend);
        _notify();
      }
      if (!_closed && identical(backend, _backend) && method == 'restart_proxy') {
        _setStatus(ProxyStatus.fromJson(responseObject(result)));
      }
      if (!_closed && identical(backend, _backend) && method == 'save_mihomo_template') {
        _acceptSettings(await backend.request('settings_get'));
        await _readStatus(backend);
        _notify();
      }
      return result;
    }();
    if (method == 'core_download') {
      final kind = params['kind'];
      if (kind is String && kind.isNotEmpty) {
        coreDownloadProgress.value = CoreDownloadProgress(
          kind: kind,
          stage: 'preparing',
          downloaded: 0,
          viaProxy: status.value?.running == true,
        );
      }
    } else if (method == 'core_app_download') {
      coreDownloadProgress.value = CoreDownloadProgress(
        kind: 'app',
        stage: 'preparing',
        downloaded: 0,
        viaProxy: status.value?.running == true,
      );
    }
    _pageFlight = flight;
    try {
      return await flight;
    } finally {
      if (method == 'core_download' ||
          method == 'core_restore' ||
          method == 'core_app_download') {
        coreDownloadProgress.value = null;
      }
      _pageFlight = null;
      _schedule();
    }
  }

  Future<void> _loadNodes(
    PreviewBackend backend, {bool disconnectOnTimeout = true}
  ) async {
    final epochBefore = _readingEpoch;
    final result = await backend.request('nodes', disconnectOnTimeout: disconnectOnTimeout);
    if (result is! List) throw BackendFailure.reply;
    final loaded = result.map((node) {
      return ProxyNode.fromJson(responseObject(node));
    }).toList(growable: false);
    if (_closed || !identical(backend, _backend)) return;
    if (_readingEpoch == epochBefore) {
      _readings.clear();
    } else {
      final validIds = {for (final node in loaded) node.id};
      _readings.removeWhere((id, _) => !validIds.contains(id));
    }
    nodes = List.unmodifiable([
      for (final node in loaded)
        if (_readings[node.id] case final reading?) node.withReading(reading) else node,
    ]);
    nodesError = null;
  }

  Future<void> toggleProxy() async {
    final running = status.value?.running;
    if (!canAct || running == null) return;
    await setProxyRunning(!running);
  }

  Future<bool> setProxyRunning(bool running, {bool showFailure = true}) =>
      _changeStatus(
        running ? 'start' : 'stop',
        '代理操作未完成。请确认 Windows 授权并检查内核和预览配置后重试。',
        shouldChange: (fresh) => fresh.running != running,
        showFailure: showFailure,
      );

  Future<bool> setCaptureMode(CaptureMode mode) =>
      _changeStatus(
        'set_capture_mode',
        '切换接管模式未完成。请核对当前模式，确认 Windows 授权后重试。',
        params: {'mode': mode.name},
        shouldChange: (fresh) => fresh.captureMode != mode,
      );

  Future<bool> setOutboundMode(OutboundMode mode) =>
      _changeStatus(
        'set_outbound_mode',
        '无法应用出站模式，请查看内核状态后重试。',
        params: {'mode': mode.name},
        shouldChange: (fresh) => fresh.outboundMode != mode.name,
      );

  Future<void> selectNode(String id) async {
    if (!canAct || id == status.value?.currentNodeId) return;
    await _changeStatus(
      'select_node',
      '切换节点失败，请检查节点及当前内核。',
      params: {'id': id},
      shouldChange: (fresh) => fresh.currentNodeId != id,
    );
  }

  Future<bool> _changeStatus(
    String method,
    String failureMessage, {
    required bool Function(ProxyStatus) shouldChange,
    Map<String, Object?>? params,
    bool showFailure = true,
  }) => _run(method, failureMessage, (backend) async {
    final fresh = status.value;
    if (fresh == null || fresh.transitioning || !shouldChange(fresh)) return;
    final result = await backend.request(
      method,
      params: params,
      timeout: const Duration(seconds: 150),
      includeStartFailure: method == 'start' && showFailure,
    );
    if (!_closed) _setStatus(ProxyStatus.fromJson(responseObject(result)));
  }, refreshAfterFailure: true, showFailure: showFailure);

  Future<void> testNode(String id, {bool silent = false}) async {
    final backend = _backend;
    if (_closed ||
        exiting ||
        !connected ||
        backend == null ||
        status.value?.transitioning == true ||
        testingNode == id) {
      return;
    }
    testingNode = id;
    _notify();
    try {
      final result = await backend.request(
        'test_node',
        params: {'id': id},
        timeout: const Duration(seconds: 35),
        disconnectOnTimeout: false,
      );
      if (!_closed && identical(backend, _backend)) {
        _applyReadings({id: LatencyReading.fromJson(responseObject(result))});
      }
    } on BackendFailure {
      if (!silent && !_closed && identical(backend, _backend)) {
        _notice('节点检测失败，请稍后重试。');
      }
    } finally {
      if (testingNode == id) {
        testingNode = null;
        _notify();
      }
    }
  }

  Future<void> toggleFavorite(String id) async {
    await _run('favorite_node', '无法更新节点收藏。', (backend) async {
      await backend.request('favorite_node', params: {'id': id});
      await _loadNodes(backend);
    });
  }

  Future<void> copyNodeLink(String id) async {
    await _run('share_node', '无法复制节点分享链接。', (backend) async {
      final result = await backend.request('share_node', params: {'id': id});
      await _writeNodeLinks(result);
    });
  }

  Future<String?> shareNodeUri(String id) async {
    String? uri;
    await _run('share_node', '无法获取节点分享链接。', (backend) async {
      final result = await backend.request('share_node', params: {'id': id});
      if (result is! String || result.isEmpty) throw BackendFailure.reply;
      uri = result;
    });
    return uri;
  }

  Future<Map<String, LatencyReading>> testNodes(List<String> ids) =>
      _probeNodes('test_nodes', ids, '批量检测失败，请稍后重试。');

  Future<Map<String, LatencyReading>> pingNodes(List<String> ids) =>
      _probeNodes('ping_nodes', ids, 'TCP Ping 失败，请稍后重试。');

  Future<Map<String, LatencyReading>> _probeNodes(
    String method,
    List<String> ids,
    String failureMessage,
  ) async {
    final backend = _backend;
    if (_closed ||
        exiting ||
        !connected ||
        backend == null ||
        status.value?.transitioning == true ||
        ids.isEmpty ||
        probingBatch) {
      return const {};
    }
    final readings = <String, LatencyReading>{};
    _probingBatchIds
      ..clear()
      ..addAll(ids);
    _probingBatchPing = method == 'ping_nodes';
    _notify();
    try {
      final result = responseObject(await backend.request(
        method,
        params: {'ids': ids},
        timeout: null,
        disconnectOnTimeout: false,
      ));
      if (_closed || !identical(backend, _backend)) return const {};
      final rows = result['readings'];
      if (rows is! List) throw BackendFailure.reply;
      for (final row in rows) {
        final json = responseObject(row);
        final id = textField(json['id']);
        if (id != null) readings[id] = LatencyReading.fromJson(json);
      }
      _applyReadings(readings);
      return readings;
    } on BackendFailure {
      if (!_closed && identical(backend, _backend)) {
        _notice(failureMessage);
      }
      return const {};
    } finally {
      _probingBatchIds.clear();
      _probingBatchPing = false;
      _notify();
    }
  }

  Future<Map<String, LatencyReading>> testCustomNodes({
    Iterable<String> ids = const [],
    int timeoutMs = 3000,
  }) async {
    final backend = _backend;
    if (_closed ||
        exiting ||
        !connected ||
        backend == null ||
        status.value?.transitioning == true ||
        probingBatch) {
      return const {};
    }
    _probingBatchIds
      ..clear()
      ..addAll(ids);
    _probingBatchPing = false;
    _notify();
    try {
      final result = responseObject(await backend.request(
        'test_custom_nodes_latency',
        params: {'timeout_ms': timeoutMs},
        timeout: null,
        disconnectOnTimeout: false,
      ));
      if (_closed || !identical(backend, _backend)) return const {};
      final rows = result['results'];
      if (rows is! List) throw BackendFailure.reply;
      final readings = <String, LatencyReading>{};
      final merged = Map<String, LatencyReading>.from(customLatencyResults.value);
      for (final row in rows) {
        final json = responseObject(row);
        final id = textField(json['id']);
        if (id != null) {
          final resolved = mergeLatencyReading(merged[id], LatencyReading.fromJson(json));
          readings[id] = resolved;
          merged[id] = resolved;
        }
      }
      customLatencyResults.value = Map.unmodifiable(merged);
      return readings;
    } finally {
      _probingBatchIds.clear();
      _probingBatchPing = false;
      _notify();
    }
  }

  Future<Map<String, Object?>> triggerSmartSwitch() async {
    final backend = _backend;
    if (_closed || exiting || !connected || backend == null) {
      throw BackendFailure.unavailable;
    }
    return responseObject(await backend.request(
      'smart_switch_now',
      params: const {},
      timeout: const Duration(seconds: 50),
      disconnectOnTimeout: false,
    ));
  }

  Future<int?> appendClipboardNodes(String content, {String? subscriptionId}) async {
    if (!canAct || content.trim().isEmpty) return null;
    int? count;
    await _run('append_clipboard_nodes', '粘贴节点失败，请检查分享链接格式及目标订阅。', (backend) async {
      final result = responseObject(await backend.request(
        'append_clipboard_nodes',
        params: {
          'content': content,
          if (subscriptionId != null && subscriptionId.isNotEmpty)
            'subscription_id': subscriptionId,
        },
        timeout: const Duration(seconds: 30),
      ));
      count = integerField(result['node_count']);
      await _loadNodes(backend);
      await _readStatus(backend);
      if (!_closed && count != null) {
        final name = textField(result['name']);
        _notice(name == null ? '已追加 $count 个节点。' : '已向「$name」追加 $count 个节点。');
      }
    });
    return count;
  }

  Future<bool> setRuntimeSource(String source) => _run(
    'set_runtime_source',
    '切换运行配置失败，请检查配置及内核状态。',
    (backend) async {
      final updated = await backend.request(
        'set_runtime_source',
        params: {'source': source},
        timeout: const Duration(seconds: 150),
      );
      if (_closed) return;
      _acceptSettings(updated);
      await _loadNodes(backend);
      await _readStatus(backend);
    },
    refreshAfterFailure: true,
  );

  void logFrontendError(String message, {String level = 'error'}) {
    final backend = _backend;
    if (backend == null || !connected || _closed || exiting) return;
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;
    unawaited(backend.request(
      'log_frontend_event',
      params: {'level': level, 'message': trimmed.length > 4000 ? trimmed.substring(0, 4000) : trimmed},
      disconnectOnTimeout: false,
    ).then<void>((_) {}, onError: (Object _) {}));
  }

  Future<void> _writeNodeLinks(Object? result) async {
    if (result is! String || result.isEmpty) throw BackendFailure.reply;
    if (_closed) return;
    try {
      await Clipboard.setData(ClipboardData(text: result));
    } on PlatformException {
      throw BackendFailure.reply;
    }
    if (!_closed) _notice('已复制分享链接。');
  }

  Future<bool> copyNodes(List<String> ids) => _run(
    'copy_nodes', '无法复制节点分享链接。', (backend) async {
      await _writeNodeLinks(await backend.request('copy_nodes', params: {'ids': ids}));
    },
  );

  Future<bool> deleteNodes(List<String> ids) => _changeNodeList(
    'delete_nodes', ids, '无法删除所选节点。',
  );

  Future<bool> reorderNodes(List<String> ids) => _changeNodeList(
    'reorder_nodes', ids, '无法保存节点顺序。',
  );

  Future<bool> _changeNodeList(String method, List<String> ids, String message) =>
      _run(method, message, (backend) async {
        await backend.request(method, params: {'ids': ids}, timeout: null);
        await _loadNodes(backend);
        await _readStatus(backend);
      }, refreshAfterFailure: true);

  Future<bool> importText(String text, {String? name}) async {
    if (!canImport || text.trim().isEmpty) return false;
    var imported = false;
    final completed = await _run('import_text', '导入失败，请检查文本格式。', (backend) async {
      if (status.value?.running != false || status.value?.transitioning == true) {
        _notice('请先停止代理，再导入节点。');
        return;
      }
      final result = responseObject(await backend.request(
        'import_text',
        params: {'text': text, if (name != null && name.isNotEmpty) 'name': name},
        timeout: const Duration(seconds: 30),
      ));
      if (_closed) return;
      final count = integerField(result['count']) ?? integerField(result['imported']);
      imported = result['imported'] == true || (count != null && count > 0);
      if (!imported) {
        _notice('没有导入节点，请检查文本内容。');
        return;
      }
      try {
        await _loadNodes(backend);
      } on BackendFailure {
        if (!_closed) nodesError = '导入已完成，节点列表刷新失败，请重试。';
      }
      if (!_closed) _notice(count == null ? '导入完成。' : '已导入 $count 个节点。');
    });
    return completed && imported;
  }

  void _notify() {
    if (_closed) return;
    _syncServiceStatus();
    _syncExitLookup();
    notifyListeners();
  }

  Future<bool> shutdown() {
    if (_closed) return Future.value(true);
    final pending = _shutdownFlight;
    if (pending != null) return pending;
    _nextPoll?.cancel();
    final attempt = _shutdown();
    _shutdownFlight = attempt;
    _notify();
    return attempt;
  }

  Future<bool> _shutdown() async {
    try {
      await _opening;
      await _operationFlight;
      await _preferenceWrites;
      await _statusFlight;
      await _pageFlight?.then<void>((_) {}, onError: (Object _) {});
      final backend = _backend;
      if (backend != null) {
        await backend.shutdown();
      }
      _closed = true;
      return true;
    } on BackendFailure catch (failure) {
      if (!_closed && _backend?.connected != true) {
        _forgetStatus(failure);
      }
      return false;
    } finally {
      _shutdownFlight = null;
      _notify();
      _schedule(immediate: true);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _nextPoll?.cancel();
    _syncServiceStatus();
    _syncExitLookup();
    try {
      await _opening?.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      // A late process start will be closed by _open.
    }
    final backend = _backend;
    if (backend == null) return;
    try {
      await backend.close().timeout(const Duration(seconds: 3));
      await backend.waitForExit().timeout(const Duration(seconds: 3));
    } on TimeoutException {
      // EOF remains queued even if a backend operation is still finishing.
    }
  }

  @override
  void dispose() {
    unawaited(close());
    serviceStatus.dispose();
    exitLookup.dispose();
    status.dispose();
    coreDownloadProgress.dispose();
    customLatencyResults.dispose();
    super.dispose();
  }
}
