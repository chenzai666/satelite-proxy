import 'dart:async';

import 'package:flutter/foundation.dart';

import 'backend.dart';

final class PreviewController extends ChangeNotifier {
  PreviewController(this._notice);

  final void Function(String) _notice;
  final status = ValueNotifier<ProxyStatus?>(null);
  final _readings = <String, LatencyReading>{};

  PreviewBackend? _backend;
  Future<void>? _opening;
  Future<void>? _statusFlight;
  Timer? _nextPoll;
  bool _visible = false;
  bool _closed = false;

  String? operation;
  String? testingNode;
  String? connectionError;
  String? nodesError;
  ExitInfo? exitInfo;
  List<ProxyNode>? nodes;
  List<({int up, int down})> traffic = const [];

  bool get connecting => _opening != null;
  bool get connected => _backend?.connected == true && connectionError == null;
  bool get ready => connected && status.value != null;
  bool get canAct => ready && operation == null && !status.value!.transitioning;
  bool get canImport => canAct && !status.value!.running;
  LatencyReading? readingFor(String id) => _readings[id];

  ProxyNode? get currentNode {
    final id = status.value?.currentNodeId;
    if (id == null) return null;
    for (final node in nodes ?? const <ProxyNode>[]) {
      if (node.id == id) return node;
    }
    return null;
  }

  Future<void> connect() async {
    if (_closed || connecting || connected) return;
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
      if (_closed) {
        unawaited(backend.close());
        return;
      }

      connectionError = null;
      nodes = null;
      nodesError = null;
      _readings.clear();
      unawaited(backend.disconnected.then((failure) {
        if (_closed || !identical(_backend, backend)) return;
        _forgetStatus(failure);
        unawaited(backend.close());
      }));
      // A desktop engine can report no lifecycle state before its window gets
      // focus. The first snapshot must work independently of the poll timer.
      await _readStatus(backend);
      if (!_closed && ready && identical(backend, _backend)) {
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
    if (visible) {
      _schedule(immediate: true);
    } else {
      _nextPoll?.cancel();
    }
  }

  void _schedule({bool immediate = false}) {
    _nextPoll?.cancel();
    if (_closed || !_visible || !connected || connecting ||
        operation != null || _statusFlight != null) {
      return;
    }
    _nextPoll = Timer(
      immediate ? Duration.zero : const Duration(seconds: 1),
      _poll,
    );
  }

  void _poll() {
    final backend = _backend;
    if (_closed || !_visible || !connected || backend == null ||
        operation != null || _statusFlight != null) {
      return;
    }
    final flight = _readStatus(backend);
    _statusFlight = flight;
    unawaited(flight.whenComplete(() {
      _statusFlight = null;
      _schedule();
    }));
  }

  Future<void> _readStatus(PreviewBackend backend) async {
    try {
      final result = await backend.request(
        'status',
        timeout: const Duration(seconds: 6),
      );
      if (!_closed && connected && identical(backend, _backend)) {
        final snapshot = ProxyStatus.fromJson(responseObject(result));
        _setStatus(snapshot, sample: _visible);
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
    if (changedRoute) {
      exitInfo = null;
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
    if (changedRoute || previous?.transitioning != next.transitioning) {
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
    exitInfo = null;
    traffic = const [];
    status.value = null;
    _notify();
  }

  Future<bool> _run(
    String method,
    String failureMessage,
    Future<void> Function(PreviewBackend) action, {
    String? nodeId,
  }) async {
    final backend = _backend;
    if (!ready || operation != null || backend == null) return false;
    operation = method;
    testingNode = nodeId;
    _nextPoll?.cancel();
    _notify();
    try {
      // Let the current status read complete before sending user commands.
      // This bounds the queue and prevents old snapshots overwriting updates.
      await _statusFlight;
      if (_closed || !connected) return false;
      await action(backend);
      return !_closed;
    } on BackendFailure catch (failure) {
      if (!_closed) {
        _notice(failure == BackendFailure.requestTooLarge
            ? '导入请求超过 1 MiB，请分批导入。'
            : failureMessage);
      }
      return false;
    } finally {
      operation = null;
      testingNode = null;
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

  Future<void> _loadNodes(PreviewBackend backend) async {
    final result = await backend.request('nodes');
    if (result is! List) throw BackendFailure.reply;
    final loaded = result.map((node) {
      return ProxyNode.fromJson(responseObject(node));
    }).toList(growable: false);
    if (_closed) return;
    nodes = List.unmodifiable(loaded);
    nodesError = null;
  }

  Future<void> toggleProxy() async {
    final before = status.value;
    if (!canAct || before == null) return;
    final method = before.running ? 'stop' : 'start';
    await _run(method, '代理操作失败，请检查内核及预览配置。', (backend) async {
      final fresh = status.value;
      if (fresh == null || fresh.transitioning || fresh.running != before.running) {
        return;
      }
      final result = await backend.request(
        method,
        timeout: const Duration(seconds: 75),
      );
      if (!_closed) _setStatus(ProxyStatus.fromJson(responseObject(result)));
    });
  }

  Future<void> selectNode(String id) async {
    if (!canAct || id == status.value?.currentNodeId) return;
    await _run('select_node', '切换节点失败，请检查节点及当前内核。', (backend) async {
      if (status.value?.transitioning == true) return;
      final result = await backend.request(
        'select_node',
        params: {'id': id},
        timeout: const Duration(seconds: 75),
      );
      if (!_closed) _setStatus(ProxyStatus.fromJson(responseObject(result)));
    });
  }

  Future<void> testNode(String id) async {
    if (!canAct) return;
    await _run('test_node', '节点检测失败，请稍后重试。', (backend) async {
      if (status.value?.transitioning == true) return;
      final result = await backend.request(
        'test_node',
        params: {'id': id},
        timeout: const Duration(seconds: 45),
      );
      if (!_closed) _readings[id] = LatencyReading.fromJson(responseObject(result));
    }, nodeId: id);
  }

  Future<void> refreshExit() async {
    if (!canAct || status.value?.running != true) return;
    await _run('exit_ip', '无法获取出口 IP，请检查当前代理。', (backend) async {
      if (status.value?.running != true || status.value?.transitioning == true) return;
      final result = await backend.request(
        'exit_ip',
        timeout: const Duration(seconds: 15),
      );
      if (!_closed) exitInfo = ExitInfo.fromJson(responseObject(result));
    });
  }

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
    if (!_closed) notifyListeners();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _nextPoll?.cancel();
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
    status.dispose();
    super.dispose();
  }
}
