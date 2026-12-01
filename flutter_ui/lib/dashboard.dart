import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_metrics.dart';
import 'dashboard_visual.dart';
import 'preview_controller.dart';
import 'service_status_card.dart';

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
        ServiceStatusCard(monitor: controller.serviceStatus),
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
    final colors = context.colors;
    final running = status?.running == true;
    final transitioning = status?.transitioning == true ||
        controller.operation == 'start' || controller.operation == 'stop';
    final (label, tone, symbol) = switch ((controller.operation, status?.coreState)) {
      ('start', _) || (_, 'starting') => ('正在启动', context.warning, Icons.hourglass_top_rounded),
      ('stop', _) || (_, 'stopping') => ('正在停止', context.warning, Icons.hourglass_bottom_rounded),
      _ when status?.hasError == true || status?.coreState == 'error' =>
        ('代理异常', colors.error, Icons.error_outline_rounded),
      _ when running => ('运行中', colors.tertiary, Icons.circle),
      _ when status != null => ('已停止', colors.onSurfaceVariant, Icons.circle_outlined),
      _ when controller.connectionError != null => ('后端未连接', colors.error, Icons.error_outline_rounded),
      _ => ('正在连接后端', colors.onSurfaceVariant, Icons.more_horiz_rounded),
    };
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero : const Duration(milliseconds: 240);
    final node = controller.currentNode;
    final started = running ? status?.coreStartedAt : null;
    final elapsed = started == null ? null : DateTime.now().millisecondsSinceEpoch ~/ 1000 - started;
    final uptime = elapsed == null || elapsed < 0 ? null : _clock(elapsed);
    final power = _PowerControl(
      running: running,
      busy: transitioning,
      tone: running ? colors.primary : tone,
      style: controller.appearance.heroStyle,
      onPressed: controller.canAct ? controller.toggleProxy : null,
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(22),
      child: AnimatedContainer(
        duration: motion,
        padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: Color.lerp(colors.outline, tone, running ? 0.21 : 0.1)!),
          gradient: RadialGradient(
            center: const Alignment(0.83, -0.85),
            radius: 1.3,
            colors: [
              Color.alphaBlend(colors.surfaceTint.withValues(alpha: 0.16), colors.surfaceContainer),
              colors.surface,
              colors.surfaceContainerLow,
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
                    _StateBadge(label: label, color: tone, icon: symbol, uptime: uptime),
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
                          _StateBadge(label: label, color: tone, icon: symbol, uptime: uptime),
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
              Divider(color: colors.outline, height: 1),
              const SizedBox(height: 13),
              Text('当前节点', style: _detail(context)),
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
                    Text(protocol.toUpperCase(), style: _detail(context)),
                  if (node?.latency case final latency?)
                    Text('$latency ms', style: _detail(context)),
                  if (node?.subscription case final subscription?)
                    Text(subscription, style: _detail(context)),
                  TextButton.icon(
                    onPressed: openNodes,
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: const Text('切换节点'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Divider(color: colors.outline, height: 1),
              const SizedBox(height: 12),
              _CaptureControl(controller: controller, status: status),
            ],
          );
        }),
      ),
    );
  }
}

TextStyle _detail(BuildContext context) =>
    TextStyle(fontSize: 12, color: context.colors.onSurfaceVariant, fontFeatures: numeric);

String _clock(int seconds) => [
  seconds ~/ 3600, seconds ~/ 60 % 60, seconds % 60,
].map((part) => part.toString().padLeft(2, '0')).join(':');

class _StateBadge extends StatelessWidget {
  const _StateBadge({required this.label, required this.color, required this.icon, this.uptime});

  final String label;
  final Color color;
  final IconData icon;
  final String? uptime;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 9,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text('代理状态', style: _detail(context)),
      Tag(label, color: color, icon: icon),
      if (uptime case final value?) Text(value, style: _detail(context), semanticsLabel: '运行时长 $value'),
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
        Text('出口 IP', style: _detail(context)),
        const SizedBox(height: 5),
        Row(
          children: [
            Tooltip(
              message: '刷新出口 IP',
              child: OutlinedButton(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.all(7),
                  minimumSize: const Size(44, 44),
                  backgroundColor: context.colors.primary.withValues(alpha: 0.06),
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
          Text(host?.isNotEmpty == true ? host! : source, style: _detail(context)),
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
    required this.style,
    required this.onPressed,
  });

  final bool running;
  final bool busy;
  final Color tone;
  final DashboardVisualStyle style;
  final VoidCallback? onPressed;

  @override
  State<_PowerControl> createState() => _PowerControlState();
}

class _PowerControlState extends State<_PowerControl> with SingleTickerProviderStateMixin {
  late final _rotation = AnimationController(
    vsync: this, duration: const Duration(seconds: 9),
  );

  void _syncMotion() {
    final animate = (widget.running || widget.busy) && !MediaQuery.disableAnimationsOf(context) &&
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
    if (oldWidget.running != widget.running || oldWidget.busy != widget.busy) _syncMotion();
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
        Semantics(
          label: widget.busy ? '正在切换代理状态' : label,
          button: true,
          enabled: widget.onPressed != null,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const ValueKey('proxy-power'),
              customBorder: const CircleBorder(),
              onTap: widget.onPressed,
              child: RepaintBoundary(
                child: CustomPaint(
                  size: const Size.square(110),
                  painter: DashboardVisualPainter(
                    MediaQuery.disableAnimationsOf(context)
                        ? const AlwaysStoppedAnimation(0.0) : _rotation,
                    widget.tone,
                    widget.style,
                    running: widget.running,
                    busy: widget.busy,
                  ),
                ),
              ),
            ),
          ),
        ),
        ExcludeSemantics(
          child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}

class _CaptureControl extends StatelessWidget {
  const _CaptureControl({required this.controller, required this.status});

  final PreviewController controller;
  final ProxyStatus? status;

  @override
  Widget build(BuildContext context) {
    final operation = controller.operation;
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
        _ModeControl(
          title: '路由模式',
          id: 'outbound-mode',
          options: OutboundMode.values,
          current: status?.outboundMode,
          label: (mode) => mode.label,
          onSelect: controller.canAct ? controller.setOutboundMode : null,
        ),
        _ModeControl(
          title: '流量接管',
          id: 'capture-mode',
          options: CaptureMode.values,
          current: status?.captureMode?.name,
          label: (mode) => mode.label,
          onSelect: controller.canAct ? controller.setCaptureMode : null,
        ),
        if (operation == 'set_capture_mode' || operation == 'set_outbound_mode')
          Semantics(liveRegion: true, child: Text('正在应用模式', style: _detail(context))),
      ],
    );
  }
}

class _ModeControl<T extends Enum> extends StatelessWidget {
  const _ModeControl({
    required this.title,
    required this.id,
    required this.options,
    required this.current,
    required this.label,
    required this.onSelect,
  });

  final String title;
  final String id;
  final List<T> options;
  final String? current;
  final String Function(T) label;
  final ValueChanged<T>? onSelect;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 7,
    runSpacing: 4,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(title, style: _detail(context)),
      for (final option in options)
        MergeSemantics(
          child: Semantics(
            identifier: '$id-${option.name}',
            child: ChoiceChip(
              showCheckmark: false,
              side: BorderSide(color: current == option.name
                  ? context.colors.primary.withValues(alpha: 0.35) : context.colors.outline),
              backgroundColor: context.backdrop,
              selectedColor: Color.alphaBlend(
                context.colors.primary.withValues(alpha: 0.17), context.colors.surface,
              ),
              labelStyle: TextStyle(
                color: current == option.name ? context.colors.primary : context.colors.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
              label: Text(label(option), semanticsLabel: '$title ${label(option)}'),
              selected: current == option.name,
              onSelected: onSelect == null ? null : (selected) {
                if (selected) onSelect!(option);
              },
            ),
          ),
        ),
    ],
  );
}
