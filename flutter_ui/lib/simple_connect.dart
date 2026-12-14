import 'dart:async';

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_visual.dart';
import 'preview_controller.dart';
import 'simple_support.dart';
import 'ui_motion.dart';

class SimpleConnect extends StatefulWidget {
  const SimpleConnect({
    super.key,
    required this.controller,
    required this.request,
    required this.onServers,
    required this.onTraffic,
  });

  final PreviewController controller;
  final SimpleRequest request;
  final VoidCallback onServers;
  final VoidCallback onTraffic;

  @override
  State<SimpleConnect> createState() => _SimpleConnectState();
}

class _SimpleConnectState extends State<SimpleConnect> {
  List<Map<String, Object?>>? _profiles;
  Object? _loadedFor;
  bool _loading = false;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.controller.status,
    builder: (context, status, _) {
      final controller = widget.controller;
      final visible = TickerMode.of(context);
      final snapshot = (controller.backendGeneration, controller.nodes, status?.runtimeProfileId);
      if (visible && controller.canRequest && !_loading && _loadedFor != snapshot &&
          (status?.running != true || status?.runtimeProfileId != null)) {
        _loadedFor = snapshot;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && TickerMode.of(this.context) && controller.canRequest) {
            unawaited(_loadProfiles());
          } else {
            _loadedFor = null;
          }
        });
      }

      final running = status?.running == true;
      final action = controller.operation;
      final stopping = status?.coreState == 'stopping' || action == 'stop';
      final switching = status?.transitioning == true || action == 'start' || action == 'stop';
      final failed = status?.coreState == 'error' || (!running && status?.hasError == true);
      final colors = context.colors;
      final tone = switching ? context.warning : failed ? colors.error : running ? colors.primary : colors.onSurfaceVariant;
      final state = stopping ? 'STOPPING' : switching ? 'STARTING' : running ? 'RUNNING' : failed ? 'ERROR' : 'STOPPED';
      final profileId = status?.runtimeProfileId;
      final custom = profileId != null;
      final profiles = _profiles ?? const <Map<String, Object?>>[];
      final enabled = profiles.where((profile) => profile['enabled'] == true);
      final name = profiles.where((profile) => profile['id'] == profileId).firstOrNull?['name'];
      final customName = textField(name) ?? 'sing-box';
      final current = controller.currentNode ?? (
        status?.currentNodeId == null ? controller.nodes?.firstOrNull : null
      );
      final latency = current == null ? null : controller.readingFor(current.id);
      final milliseconds = latency?.milliseconds;
      final testingCurrent = current != null &&
          (controller.testingNode == current.id || controller.probingNodeIds.contains(current.id));
      final title = custom
          ? context.simpleText('自定义配置 · $customName', 'Custom config · $customName')
          : running && current != null
              ? current.name
              : failed
                  ? context.simpleText('运行异常', 'Core error')
                  : context.simpleText('未连接', 'Disconnected');
      final latencyText = switch ((testingCurrent, milliseconds, latency?.hasError == true)) {
        (true, _, _) => '…',
        (_, final ms?, false) when ms >= 0 => '${latency?.isTcp == true ? 'TCP ' : ''}$ms ms',
        (_, _, true) => context.simpleText(
            latency?.failureLabel(english: false) ?? '失败',
            latency?.failureLabel(english: true) ?? 'Failed',
          ),
        _ => '—',
      };
      final caption = custom
          ? context.simpleText('正在使用自定义配置，节点只读', 'Using a custom configuration. Nodes are read-only.')
          : running
              ? [
                  if (current?.protocol case final protocol?) protocol.toUpperCase(),
                  latencyText,
                ].join(' · ')
              : context.simpleText('选择节点，连接代理', 'Choose a server and connect.');
      final profileNames = enabled.map((profile) => textField(profile['name'])).whereType<String>().join(' · ');
      final nodeCount = enabled.fold<int>(0, (sum, profile) => sum + (integerField(profile['node_count']) ?? 0));
      final capture = status?.captureMode;
      final captureBusy = action == 'set_capture_mode';
      final disabledModes = <CaptureMode>{
        if (custom || ((controller.nodes?.isEmpty ?? true) && capture != CaptureMode.tun)) CaptureMode.tun,
        if (custom && (status?.customInboundPort ?? 0) <= 0) CaptureMode.system,
      };

      return LayoutBuilder(builder: (context, constraints) => SingleChildScrollView(
        padding: simplePadding,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: (constraints.maxHeight - simplePadding.vertical).clamp(0.0, double.infinity).toDouble()),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _SimplePower(
                  running: running, busy: switching, tone: tone,
                  style: controller.appearance.heroStyle,
                  reduce: PreviewMotion.reduced(context),
                  onPressed: controller.canAct ? () => unawaited(_toggle(status!, current?.id)) : null,
                ),
                const SizedBox(height: 4),
                Text(
                  running ? '$state · ${_uptime(status?.coreStartedAt)}' : state,
                  style: TextStyle(color: tone, fontFeatures: numeric, letterSpacing: 1.2, fontSize: 12, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(title, overflow: TextOverflow.ellipsis, maxLines: 1, textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
                const SizedBox(height: 3),
                Text(caption, textAlign: TextAlign.center, style: TextStyle(color: colors.onSurfaceVariant)),
                if (running && !custom && current?.subscriptionDisplay != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    context.simpleText(
                      '所属订阅：${current!.subscriptionDisplay!}',
                      'Sub: ${current!.subscriptionDisplay!}',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
                  ),
                ],
                const SizedBox(height: 11),
                if (running)
                  TextButton(
                    onPressed: widget.onTraffic,
                    child: Column(
                      children: [
                        Wrap(
                          spacing: 18,
                          alignment: WrapAlignment.center,
                          children: [
                            Text('↓ ${simpleBytes(status?.downloadSpeed, rate: true)}',
                              style: TextStyle(fontSize: 22, fontFeatures: numeric, color: colors.secondary)),
                            Text('↑ ${simpleBytes(status?.uploadSpeed, rate: true)}',
                              style: TextStyle(fontSize: 22, fontFeatures: numeric, color: context.uploadColor)),
                          ],
                        ),
                        Text('Σ ${simpleBytes((status?.uploadTotal ?? 0) + (status?.downloadTotal ?? 0))} · '
                          '${status?.connections ?? 0} ${context.simpleText('连接', 'conns')}',
                          style: TextStyle(color: colors.onSurfaceVariant, fontFeatures: numeric, fontSize: 12)),
                      ],
                    ),
                  )
                else ...[
                  TextButton(
                    onPressed: widget.onServers,
                    child: Text(
                      custom ? customName : profileNames.isNotEmpty
                          ? '$profileNames  ·  $nodeCount ${context.simpleText('节点', 'nodes')}'
                          : context.simpleText('选择订阅', 'Choose a profile'),
                      textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                    ),
                  ),
                  SizedBox(
                    width: 320,
                    child: Row(
                      children: [
                        Text(captureBusy ? context.simpleText('切换中…', 'Switching…') : context.simpleText('接管', 'Capture'),
                          style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12)),
                        const SizedBox(width: 10),
                        Expanded(
                          child: SimpleSegments<CaptureMode>(
                            value: capture, disabled: disabledModes,
                            label: context.simpleText('流量接管', 'Traffic capture'),
                            options: {
                              CaptureMode.off: context.simpleText('关闭', 'Off'),
                              CaptureMode.system: context.simpleText('系统代理', 'System'),
                              CaptureMode.tun: 'TUN',
                            },
                            onChanged: controller.canAct ? (mode) => _capture(capture, mode) : null,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (controller.connectionError case final error?)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: SimpleMessage(error),
                  ),
              ],
            ),
          ),
        ),
      ));
    },
  );

  Future<void> _loadProfiles() async {
    if (_loading) return;
    _loading = true;
    try {
      final data = responseObject(await widget.request('dashboard_summary', const {}));
      final profiles = simpleRows(data['profiles']);
      if (mounted) setState(() => _profiles = profiles);
    } on Object {
      // The connection button and live status remain usable during summary failure.
    } finally {
      _loading = false;
    }
  }

  Future<void> _toggle(ProxyStatus status, String? nodeId) async {
    final controller = widget.controller;
    if (!await controller.setProxyRunning(!status.running) || !mounted) return;
    if (status.running) {
      _loadedFor = null;
      setState(() {});
    } else if (nodeId != null && controller.status.value?.runtimeProfileId == null) {
      await controller.testNode(nodeId);
    }
  }

  Future<void> _capture(CaptureMode? previous, CaptureMode next) async {
    if (previous == next || !await widget.controller.setCaptureMode(next) || !mounted ||
        next != CaptureMode.system || !TickerMode.of(context)) return;
    final title = context.simpleText('系统代理已开启', 'System proxy enabled');
    final explanation = context.simpleText(
      '已打开的浏览器或应用可能需要重启，才能读取新的系统代理设置。',
      'Restart open browsers or apps if they have not picked up the new system proxy.',
    );
    final done = context.simpleText('知道了', 'OK');
    await showDialog<void>(
      context: context,
      animationStyle: PreviewMotion.dialogStyle(context),
      builder: (dialog) => AlertDialog(
        title: Text(title), content: Text(explanation),
        actions: [TextButton(onPressed: () => Navigator.of(dialog).pop(), child: Text(done))],
      ),
    );
  }

  String _uptime(int? started) {
    if (started == null || started <= 0) return '—';
    final elapsed = DateTime.now().millisecondsSinceEpoch ~/ 1000 - started;
    if (elapsed < 0) return '—';
    final hours = elapsed ~/ 3600;
    final minutes = (elapsed ~/ 60) % 60;
    final seconds = (elapsed % 60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:${minutes.toString().padLeft(2, '0')}:$seconds' : '$minutes:$seconds';
  }
}

class _SimplePower extends StatefulWidget {
  const _SimplePower({
    required this.running, required this.busy, required this.tone,
    required this.style, required this.reduce, required this.onPressed,
  });

  final bool running, busy, reduce;
  final Color tone;
  final DashboardVisualStyle style;
  final VoidCallback? onPressed;

  @override
  State<_SimplePower> createState() => _SimplePowerState();
}

class _SimplePowerState extends State<_SimplePower> with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(vsync: this, duration: const Duration(seconds: 9));

  void _sync() {
    final active = (widget.running || widget.busy) && !widget.reduce && TickerMode.of(context);
    if (active && !_rotation.isAnimating) _rotation.repeat();
    if (!active && _rotation.isAnimating) _rotation.stop();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _SimplePower oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.running
        ? context.simpleText('停止代理', 'Stop proxy')
        : context.simpleText('启动代理', 'Start proxy');
    return Semantics(
      button: true,
      toggled: widget.running,
      label: label,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const ValueKey('simple-proxy-power'),
            customBorder: const CircleBorder(),
            onTap: widget.onPressed,
            child: RepaintBoundary(
              child: CustomPaint(
                size: const Size.square(192),
                painter: DashboardVisualPainter(
                  widget.reduce ? const AlwaysStoppedAnimation(0.0) : _rotation,
                  widget.tone, widget.style, running: widget.running, busy: widget.busy,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
