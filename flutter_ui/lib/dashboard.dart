import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_metrics.dart';
import 'preview_controller.dart';

class DashboardPage extends StatelessWidget {
  const DashboardPage({
    super.key,
    required this.controller,
    required this.openNodes,
  });

  final PreviewController controller;
  final VoidCallback openNodes;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ProxyStatus?>(
    valueListenable: controller.status,
    builder: (context, status, _) => ListView(
      key: const PageStorageKey('dashboard'),
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        _ConnectionCard(controller: controller, status: status, openNodes: openNodes),
        const SizedBox(height: 14),
        DashboardMetrics(status: status, samples: controller.traffic),
      ],
    ),
  );
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    required this.controller,
    required this.status,
    required this.openNodes,
  });

  final PreviewController controller;
  final ProxyStatus? status;
  final VoidCallback openNodes;

  @override
  Widget build(BuildContext context) {
    final running = status?.running == true;
    final transitioning = status?.transitioning == true ||
        controller.operation == 'start' || controller.operation == 'stop';
    final (label, tone, symbol) = switch ((controller.operation, status?.coreState)) {
      ('start', _) || (_, 'starting') => ('正在启动', amber, Icons.hourglass_top_rounded),
      ('stop', _) || (_, 'stopping') => ('正在停止', amber, Icons.hourglass_bottom_rounded),
      _ when status?.hasError == true || status?.coreState == 'error' =>
        ('代理异常', rose, Icons.error_outline_rounded),
      _ when running => ('运行中', mint, Icons.circle),
      _ when status != null => ('已停止', muted, Icons.circle_outlined),
      _ when controller.connectionError != null => ('后端未连接', rose, Icons.error_outline_rounded),
      _ => ('正在连接后端', muted, Icons.more_horiz_rounded),
    };
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero : const Duration(milliseconds: 240);
    final node = controller.currentNode;
    final power = _PowerControl(
      running: running,
      busy: transitioning,
      tone: tone,
      onPressed: controller.canAct ? controller.toggleProxy : null,
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: AnimatedContainer(
        duration: motion,
        padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: Color.lerp(border, tone, running ? 0.21 : 0.1)!),
          gradient: RadialGradient(
            center: const Alignment(0.83, -0.85),
            radius: 1.3,
            colors: [
              Color.alphaBlend(tone.withValues(alpha: 0.13), const Color(0xFF202A39)),
              const Color(0xFF181F2C),
              const Color(0xFF161C28),
            ],
          ),
        ),
        child: LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 345 ||
              MediaQuery.textScalerOf(context).scale(1) > 1.22;
          final exit = _ExitSummary(controller: controller, running: running);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (compact)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _StateBadge(label: label, color: tone, icon: symbol),
                    const SizedBox(height: 15),
                    exit,
                    Align(alignment: Alignment.center, child: power),
                  ],
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _StateBadge(label: label, color: tone, icon: symbol),
                          const SizedBox(height: 15),
                          exit,
                        ],
                      ),
                    ),
                    const SizedBox(width: 18),
                    power,
                  ],
                ),
              const SizedBox(height: 14),
              const Divider(color: border, height: 1),
              const SizedBox(height: 13),
              const Text('当前节点', style: _detail),
              const SizedBox(height: 4),
              SelectableText(
                node?.name ?? (status?.currentNodeId == null ? '未选择节点' : '正在读取节点'),
                style: const TextStyle(fontSize: 18, height: 1.3, fontWeight: FontWeight.w700),
              ),
              Wrap(
                spacing: 12,
                runSpacing: 3,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (node?.protocol case final protocol?)
                    Text(protocol.toUpperCase(), style: _detail),
                  if (node?.latency case final latency?)
                    Text('$latency ms', style: _detail),
                  if (node?.subscription case final subscription?)
                    Text(subscription, style: _detail),
                  TextButton.icon(
                    onPressed: openNodes,
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: const Text('切换节点'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Divider(color: border, height: 1),
              const SizedBox(height: 12),
              _CaptureControl(controller: controller, status: status),
            ],
          );
        }),
      ),
    );
  }
}

const _detail = TextStyle(fontSize: 12, color: muted, fontFeatures: numeric);

class _StateBadge extends StatelessWidget {
  const _StateBadge({required this.label, required this.color, required this.icon});

  final String label;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 9,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      const Text('代理状态', style: _detail),
      Tag(label, color: color, icon: icon),
    ],
  );
}

class _ExitSummary extends StatelessWidget {
  const _ExitSummary({required this.controller, required this.running});

  final PreviewController controller;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final info = controller.exitInfo;
    final country = info?.country?.toUpperCase();
    final countryCode = country != null && RegExp(r'^[A-Z]{2}$').hasMatch(country)
        ? country : null;
    final checking = controller.operation == 'exit_ip';
    final source = info?.source;
    final host = source == null ? null : Uri.tryParse(source)?.host;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('出口 IP', style: _detail),
        const SizedBox(height: 5),
        Row(
          children: [
            Tooltip(
              message: '刷新出口 IP',
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.all(7),
                  minimumSize: const Size(44, 44),
                  backgroundColor: mint.withValues(alpha: 0.06),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: running && controller.canAct ? controller.refreshExit : null,
                child: checking
                    ? const Spinner(label: '正在检测出口 IP')
                    : countryCode != null
                        ? Text(countryCode, style: const TextStyle(fontWeight: FontWeight.w700))
                        : const Icon(Icons.public_rounded, size: 20),
              ),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: info == null
                  ? Text(
                      checking ? '正在检测…' : running ? '等待检测' : '代理尚未启动',
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                    )
                  : SelectableText(
                      info.ip,
                      style: const TextStyle(
                        fontSize: 28, height: 1.13, fontWeight: FontWeight.w800, fontFeatures: numeric,
                      ),
                    ),
            ),
          ],
        ),
        if (source != null) ...[
          const SizedBox(height: 5),
          Text(host?.isNotEmpty == true ? host! : source, style: _detail),
        ],
      ],
    );
  }
}

class _PowerControl extends StatefulWidget {
  const _PowerControl({
    required this.running,
    required this.busy,
    required this.tone,
    required this.onPressed,
  });

  final bool running;
  final bool busy;
  final Color tone;
  final VoidCallback? onPressed;

  @override
  State<_PowerControl> createState() => _PowerControlState();
}

class _PowerControlState extends State<_PowerControl> with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(
    vsync: this, duration: const Duration(seconds: 9),
  );

  void _syncMotion() {
    final animate = widget.running && !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.of(context);
    if (animate && !_rotation.isAnimating) {
      _rotation.repeat();
    } else if (!animate && _rotation.isAnimating) {
      _rotation.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant _PowerControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) _syncMotion();
  }

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.running ? '停止代理' : '启动代理';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox.square(
          dimension: 110,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  child: RepaintBoundary(
                    child: CustomPaint(painter: _OrbitPainter(_rotation, widget.tone)),
                  ),
                ),
              ),
              FilledButton(
                key: const ValueKey('proxy-power'),
                onPressed: widget.onPressed,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.square(60),
                  padding: EdgeInsets.zero,
                  shape: const CircleBorder(),
                  backgroundColor: widget.running ? mint : raised,
                  foregroundColor: widget.running ? const Color(0xFF082A25) : ink,
                ),
                child: widget.busy
                    ? const Spinner(label: '正在切换代理状态')
                    : Icon(
                        widget.running ? Icons.stop_rounded : Icons.power_settings_new_rounded,
                        size: 26,
                        semanticLabel: label,
                      ),
              ),
            ],
          ),
        ),
        ExcludeSemantics(
          child: Text(label, style: const TextStyle(color: ink, fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}

class _OrbitPainter extends CustomPainter {
  _OrbitPainter(this.rotation, this.tone) : super(repaint: rotation);

  final Animation<double> rotation;
  final Color tone;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final angle = rotation.value * math.pi * 2;
    final stroke = Paint()..style = PaintingStyle.stroke;
    canvas.drawCircle(center, 42, stroke..color = tone.withValues(alpha: 0.25));
    canvas.drawCircle(center, 52, stroke..color = tone.withValues(alpha: 0.12));
    for (final (radius, offset, sweep) in [(42.0, 0.0, 1.4), (52.0, 2.8, 0.7)]) {
      final start = angle + offset;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        start, sweep, false, stroke..color = tone.withValues(alpha: 0.68),
      );
      final point = center + Offset(math.cos(start + sweep), math.sin(start + sweep)) * radius;
      canvas.drawCircle(point, 2, Paint()..color = tone);
    }
  }

  @override
  bool shouldRepaint(_OrbitPainter oldDelegate) =>
      oldDelegate.tone != tone || oldDelegate.rotation != rotation;
}

class _CaptureControl extends StatelessWidget {
  const _CaptureControl({required this.controller, required this.status});

  final PreviewController controller;
  final ProxyStatus? status;

  @override
  Widget build(BuildContext context) {
    final switching = controller.operation == 'set_capture_mode';
    final outbound = switch (status?.outboundMode) {
      'rule' => '规则',
      'global' => '全局',
      'direct' => '直连',
      _ => '—',
    };
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        const Text('流量接管', style: _detail),
        Wrap(
          spacing: 5,
          runSpacing: 2,
          children: [
            for (final choice in CaptureMode.values)
              MergeSemantics(
                child: Semantics(
                  identifier: 'capture-mode-${choice.name}',
                  child: ChoiceChip(
                    showCheckmark: false,
                    side: BorderSide(color: status?.captureMode == choice ? mint.withValues(alpha: 0.3) : border),
                    backgroundColor: canvas,
                    selectedColor: const Color(0xFF244841),
                    labelStyle: TextStyle(
                      color: status?.captureMode == choice ? mint : muted, fontWeight: FontWeight.w600,
                    ),
                    label: Text(choice.label, semanticsLabel: '流量接管 ${choice.label}'),
                    selected: status?.captureMode == choice,
                    onSelected: controller.canAct
                        ? (selected) {
                            if (selected) controller.setCaptureMode(choice);
                          }
                        : null,
                  ),
                ),
              ),
          ],
        ),
        if (switching)
          Semantics(liveRegion: true, child: const Text('正在切换接管模式', style: _detail))
        else
          Text('出站 · $outbound', style: _detail),
      ],
    );
  }
}
