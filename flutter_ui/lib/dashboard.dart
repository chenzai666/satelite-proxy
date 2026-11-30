import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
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
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ProxyStatus?>(
      valueListenable: controller.status,
      builder: (context, status, _) {
        return LayoutBuilder(builder: (context, constraints) {
          final power = _PowerPanel(controller: controller, status: status);
          final exit = _ExitPanel(
            controller: controller,
            status: status,
            openNodes: openNodes,
          );
          final traffic = _TrafficPanel(status: status, samples: controller.traffic);
          final runtime = _RuntimePanel(status: status);
          const gap = SizedBox(height: 16);
          final wide = constraints.maxWidth >= 680 &&
              MediaQuery.textScalerOf(context).scale(1) <= 1.25;
          return ListView(
            key: const PageStorageKey('dashboard'),
            padding: const EdgeInsets.only(bottom: 16),
            children: wide
                ? [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(flex: 5, child: Column(children: [power, gap, traffic])),
                        const SizedBox(width: 16),
                        Expanded(flex: 4, child: Column(children: [exit, gap, runtime])),
                      ],
                    ),
                  ]
                : [power, gap, exit, gap, traffic, gap, runtime],
          );
        });
      },
    );
  }
}

class _PowerPanel extends StatelessWidget {
  const _PowerPanel({required this.controller, required this.status});

  final PreviewController controller;
  final ProxyStatus? status;

  @override
  Widget build(BuildContext context) {
    final running = status?.running == true;
    final transition = status?.transitioning == true ||
        controller.operation == 'start' || controller.operation == 'stop';
    final hasError = status?.hasError == true || status?.coreState == 'error';
    final (label, tone, symbol) = switch ((
      controller.operation,
      status?.coreState,
    )) {
      ('start', _) || (_, 'starting') => ('正在启动', amber, Icons.hourglass_top),
      ('stop', _) || (_, 'stopping') => ('正在停止', amber, Icons.hourglass_bottom),
      _ when hasError => ('代理异常', rose, Icons.error_outline),
      _ when running => ('代理运行中', mint, Icons.check_circle_outline),
      _ when status != null => ('代理已停止', muted, Icons.pause_circle_outline),
      _ when controller.connectionError != null => (
        '后端未连接', rose, Icons.error_outline,
      ),
      _ => ('正在连接后端', muted, Icons.more_horiz),
    };

    return ClipRRect(
      borderRadius: BorderRadius.circular(21),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(21),
          border: Border.all(color: const Color(0xFF38505C)),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF213641), Color(0xFF19212E), Color(0xFF22273B)],
          ),
        ),
        child: LayoutBuilder(builder: (context, constraints) {
          final showOrbit = constraints.maxWidth >= 380 &&
              MediaQuery.textScalerOf(context).scale(1) <= 1.2;
          return Stack(
            children: [
              if (showOrbit)
                const Positioned(
                  right: 0,
                  top: 1,
                  child: IgnorePointer(
                    child: CustomPaint(size: Size(190, 170), painter: _OrbitPainter()),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const PanelLabel('代理状态', Icons.shield_outlined),
                    const SizedBox(height: 21),
                    Wrap(
                      spacing: 9,
                      runSpacing: 5,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(symbol, color: tone, size: 24),
                        Text(
                          label,
                          style: TextStyle(
                            color: tone,
                            fontSize: 28,
                            height: 1.15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Text('关闭接管时可使用本地混合端口', style: TextStyle(color: muted)),
                    const SizedBox(height: 19),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton.icon(
                        key: const ValueKey('proxy-power'),
                        onPressed: controller.canAct ? controller.toggleProxy : null,
                        icon: transition
                            ? const Spinner()
                            : Icon(running ? Icons.stop_rounded : Icons.power_settings_new),
                        label: Text(running ? '停止代理' : '启动代理'),
                      ),
                    ),
                    const SizedBox(height: 20),
                    const Divider(height: 1, color: Color(0xFF3B4C5C)),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 7,
                      children: [
                        Tag('出站 · ${_outbound(status?.outboundMode)}'),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _CaptureControl(controller: controller, mode: status?.captureMode),
                  ],
                ),
              ),
            ],
          );
        }),
      ),
    );
  }
}

String _outbound(String? mode) => switch (mode) {
  'rule' => '规则',
  'global' => '全局',
  'direct' => '直连',
  _ => '—',
};

class _CaptureControl extends StatelessWidget {
  const _CaptureControl({required this.controller, required this.mode});

  final PreviewController controller;
  final CaptureMode? mode;

  @override
  Widget build(BuildContext context) {
    final switching = controller.operation == 'set_capture_mode';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('流量接管', style: TextStyle(color: muted)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final choice in CaptureMode.values)
              MergeSemantics(
                child: Semantics(
                  identifier: 'capture-mode-${choice.name}',
                  child: ChoiceChip(
                    label: Text(choice.label, semanticsLabel: '流量接管 ${choice.label}'),
                    selected: mode == choice,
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
          Semantics(
            liveRegion: true,
            child: const Text('正在切换接管模式', style: TextStyle(color: muted)),
          ),
      ],
    );
  }
}

class _ExitPanel extends StatelessWidget {
  const _ExitPanel({
    required this.controller,
    required this.status,
    required this.openNodes,
  });

  final PreviewController controller;
  final ProxyStatus? status;
  final VoidCallback openNodes;

  @override
  Widget build(BuildContext context) {
    final exit = controller.exitInfo;
    final country = exit?.country?.toUpperCase();
    final node = controller.currentNode;
    final running = status?.running == true;
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PanelLabel('当前出口', Icons.public),
          const SizedBox(height: 17),
          const Text('出口 IP', style: TextStyle(color: muted)),
          const SizedBox(height: 6),
          if (exit != null)
            SelectableText(
              exit.ip,
              style: const TextStyle(
                fontSize: 24,
                height: 1.15,
                fontWeight: FontWeight.w700,
                fontFeatures: numeric,
              ),
            )
          else
            Text(
              running ? '等待检测' : '启动代理后可检测',
              style: const TextStyle(fontSize: 17, color: muted),
            ),
          if (exit != null) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (country != null && RegExp(r'^[A-Z]{2}$').hasMatch(country))
                  Tag(country, color: mint),
                if (exit.source != null)
                  Tag(
                    Uri.tryParse(exit.source!)?.host.isNotEmpty == true
                        ? Uri.parse(exit.source!).host
                        : exit.source!,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 11),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: running && controller.canAct ? controller.refreshExit : null,
              icon: controller.operation == 'exit_ip'
                  ? const Spinner()
                  : const Icon(Icons.refresh, size: 18),
              label: const Text('检测出口 IP'),
            ),
          ),
          const SizedBox(height: 13),
          const Divider(height: 1, color: border),
          const SizedBox(height: 15),
          const Text('当前节点', style: TextStyle(color: muted)),
          const SizedBox(height: 5),
          Text(
            node?.name ?? (status?.currentNodeId == null
                ? '未选择节点'
                : controller.nodes == null ? '正在读取节点' : '已选择节点'),
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: openNodes,
              icon: const Icon(Icons.swap_horiz_rounded, size: 20),
              label: const Text('切换节点'),
            ),
          ),
        ],
      ),
    );
  }
}

class _TrafficPanel extends StatelessWidget {
  const _TrafficPanel({required this.status, required this.samples});

  final ProxyStatus? status;
  final List<({int up, int down})> samples;

  @override
  Widget build(BuildContext context) {
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PanelLabel('实时流量', Icons.monitor_heart_outlined),
          const SizedBox(height: 17),
          Wrap(
            spacing: 28,
            runSpacing: 14,
            children: [
              _Rate(
                label: '下载',
                speed: status?.downloadSpeed,
                icon: Icons.south_rounded,
                color: mint,
              ),
              _Rate(
                label: '上传',
                speed: status?.uploadSpeed,
                icon: Icons.north_rounded,
                color: violet,
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (samples.length >= 2)
            RepaintBoundary(
              child: CustomPaint(
                size: const Size.fromHeight(72),
                painter: _TrafficPainter(samples),
              ),
            )
          else
            Container(
              decoration: BoxDecoration(
                color: canvas.withValues(alpha: 0.52),
                borderRadius: BorderRadius.circular(10),
              ),
              constraints: const BoxConstraints(minHeight: 72),
              padding: const EdgeInsets.all(12),
              alignment: Alignment.center,
              child: Text(
                status?.running == true ? '正在采集流量' : '暂无运行流量',
                style: const TextStyle(color: muted),
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 16,
            runSpacing: 6,
            children: [
              Text('累计下载  ${byteSize(status?.downloadTotal)}',
                style: const TextStyle(color: muted, fontFeatures: numeric)),
              Text('累计上传  ${byteSize(status?.uploadTotal)}',
                style: const TextStyle(color: muted, fontFeatures: numeric)),
            ],
          ),
        ],
      ),
    );
  }
}

class _Rate extends StatelessWidget {
  const _Rate({
    required this.label,
    required this.speed,
    required this.color,
    required this.icon,
  });

  final String label;
  final int? speed;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 15),
          const SizedBox(width: 4),
          Text(label, style: const TextStyle(color: muted)),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        byteRate(speed),
        style: TextStyle(
          color: color,
          fontSize: 22,
          fontWeight: FontWeight.w600,
          fontFeatures: numeric,
        ),
      ),
    ],
  );
}

class _RuntimePanel extends StatelessWidget {
  const _RuntimePanel({required this.status});

  final ProxyStatus? status;

  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const PanelLabel('运行信息', Icons.memory_outlined),
        const SizedBox(height: 13),
        _RuntimeRow('代理内核', switch (status?.coreType) {
          'singbox' || 'sing-box' => 'sing-box',
          'xray' => 'Xray',
          'mihomo' => 'Mihomo',
          final value => value ?? '—',
        }),
        _RuntimeRow('混合端口', status?.mixedPort?.toString() ?? '—'),
        _RuntimeRow('活跃连接', status?.connections?.toString() ?? '—'),
        _RuntimeRow('内核内存', byteSize(status?.memoryBytes)),
      ],
    ),
  );
}

class _RuntimeRow extends StatelessWidget {
  const _RuntimeRow(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: Text(label, style: const TextStyle(color: muted))),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: const TextStyle(fontFeatures: numeric),
          ),
        ),
      ],
    ),
  );
}

class _TrafficPainter extends CustomPainter {
  const _TrafficPainter(this.samples);
  final List<({int up, int down})> samples;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(10));
    canvas.save();
    canvas.clipRRect(frame);
    canvas.drawRRect(frame, Paint()..color = const Color(0xFF141A25));
    final grid = Paint()..color = border;
    for (var row = 1; row < 4; row++) {
      final y = size.height * row / 4;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    var peak = 1;
    for (final sample in samples) {
      if (sample.up > peak) peak = sample.up;
      if (sample.down > peak) peak = sample.down;
    }
    for (final download in [false, true]) {
      final trace = Path();
      for (var i = 0; i < samples.length; i++) {
        final sample = samples[i];
        final x = 5 + (size.width - 10) * i / (samples.length - 1);
        final value = download ? sample.down : sample.up;
        final y = size.height - 7 - (size.height - 14) * value / peak;
        if (i == 0) {
          trace.moveTo(x, y);
        } else {
          trace.lineTo(x, y);
        }
      }
      canvas.drawPath(
        trace,
        Paint()
          ..color = download ? mint : violet
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TrafficPainter oldDelegate) => oldDelegate.samples != samples;
}

class _OrbitPainter extends CustomPainter {
  const _OrbitPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.66, size.height * 0.45);
    final trace = Paint()
      ..color = const Color(0xFF71919D).withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke;
    for (final radius in [22.0, 40.0, 58.0, 76.0]) {
      canvas.drawCircle(center, radius, trace);
    }
    canvas.drawLine(center.translate(-82, 0), center.translate(71, 0), trace);
    canvas.drawLine(center.translate(0, -70), center.translate(0, 82), trace);
    final points = [
      center,
      center.translate(-46, 35),
      center.translate(32, -24),
      center.translate(38, 66),
    ];
    final accent = Paint()..color = mint.withValues(alpha: 0.58);
    for (final point in points) {
      canvas.drawCircle(point, 3, accent);
    }
  }

  @override
  bool shouldRepaint(_OrbitPainter oldDelegate) => false;
}
