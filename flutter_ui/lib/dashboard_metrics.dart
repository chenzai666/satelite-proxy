import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';

class DashboardMetrics extends StatelessWidget {
  const DashboardMetrics({
    super.key,
    required this.status,
    required this.samples,
  });

  final ProxyStatus? status;
  final List<({int up, int down})> samples;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final traffic = _TrafficCard(status: status, samples: samples);
      final runtime = _RuntimeCard(status: status);
      final sideBySide =
          constraints.maxWidth >= 640 &&
          MediaQuery.textScalerOf(context).scale(14) <= 17.5;

      if (sideBySide) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 3, child: traffic),
            const SizedBox(width: 12),
            Expanded(flex: 2, child: runtime),
          ],
        );
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [traffic, const SizedBox(height: 12), runtime],
      );
    },
  );
}

class _TrafficCard extends StatelessWidget {
  const _TrafficCard({required this.status, required this.samples});

  final ProxyStatus? status;
  final List<({int up, int down})> samples;

  @override
  Widget build(BuildContext context) => Panel(
    padding: const EdgeInsets.all(16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const PanelLabel('实时流量', Icons.monitor_heart_outlined),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final download = _TrafficDirection(
              label: '下载',
              icon: Icons.south_rounded,
              color: context.colors.tertiary,
              rate: status?.downloadSpeed,
              total: status?.downloadTotal,
            );
            final upload = _TrafficDirection(
              label: '上传',
              icon: Icons.north_rounded,
              color: context.uploadColor,
              rate: status?.uploadSpeed,
              total: status?.uploadTotal,
            );
            final sideBySide =
                constraints.maxWidth >= 268 &&
                MediaQuery.textScalerOf(context).scale(20) <= 27;
            if (sideBySide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: download),
                  const SizedBox(width: 8),
                  Expanded(child: upload),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [download, const SizedBox(height: 8), upload],
            );
          },
        ),
        const SizedBox(height: 10),
        DecoratedBox(
          decoration: BoxDecoration(
            color: context.backdrop,
            border: Border.all(color: context.colors.outline),
            borderRadius: BorderRadius.circular(10),
          ),
          child: samples.length >= 2
              ? RepaintBoundary(
                  child: CustomPaint(
                    size: const Size.fromHeight(58),
                    painter: _TrafficGraph(
                      samples, context.colors.outline, context.colors.tertiary, context.uploadColor,
                    ),
                  ),
                )
              : ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 58),
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Center(
                      child: Text(
                        status?.running == true ? '正在采集流量' : '暂无流量样本',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12),
                      ),
                    ),
                  ),
                ),
        ),
      ],
    ),
  );
}

class _TrafficDirection extends StatelessWidget {
  const _TrafficDirection({
    required this.label,
    required this.icon,
    required this.color,
    required this.rate,
    required this.total,
  });

  final String label;
  final IconData icon;
  final Color color;
  final int? rate;
  final int? total;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: context.colors.surfaceContainer,
      borderRadius: BorderRadius.circular(10),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 14),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            byteRate(rate),
            style: TextStyle(
              color: color,
              fontSize: 20,
              fontWeight: FontWeight.w700,
              fontFeatures: numeric,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '累计 ${byteSize(total)}',
            style: TextStyle(
              color: context.colors.onSurfaceVariant,
              fontSize: 12,
              fontFeatures: numeric,
            ),
          ),
        ],
      ),
    ),
  );
}

class _RuntimeCard extends StatelessWidget {
  const _RuntimeCard({required this.status});

  final ProxyStatus? status;

  @override
  Widget build(BuildContext context) {
    final core = switch (status?.coreType) {
      'singbox' || 'sing-box' => 'sing-box',
      'xray' => 'Xray',
      'mihomo' => 'Mihomo',
      final value => value ?? '—',
    };
    final fields = [
      ('代理内核', core),
      ('混合端口', status?.mixedPort?.toString() ?? '—'),
      ('活跃连接', status?.connections?.toString() ?? '—'),
      ('内核内存', byteSize(status?.memoryBytes)),
    ];

    return Panel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PanelLabel('运行信息', Icons.memory_outlined),
          const SizedBox(height: 8),
          for (var index = 0; index < fields.length; index++) ...[
            if (index > 0) Divider(height: 1, color: context.colors.outline),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 9),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      fields[index].$1,
                      style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 13),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      fields[index].$2,
                      textAlign: TextAlign.end,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        fontFeatures: numeric,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TrafficGraph extends CustomPainter {
  const _TrafficGraph(this.samples, this.gridColor, this.downloadColor, this.uploadColor);

  final List<({int up, int down})> samples;
  final Color gridColor;
  final Color downloadColor;
  final Color uploadColor;

  @override
  void paint(Canvas canvas, Size size) {
    const inset = 8.0;
    if (size.width <= inset * 2 || size.height <= inset * 2) return;
    final plot = Rect.fromLTRB(
      inset,
      inset,
      size.width - inset,
      size.height - inset,
    );
    final grid = Paint()..color = gridColor;
    for (var row = 0; row <= 2; row++) {
      final y = plot.top + plot.height * row / 2;
      canvas.drawLine(Offset(plot.left, y), Offset(plot.right, y), grid);
    }

    var peak = 1;
    for (final sample in samples) {
      if (sample.up > peak) peak = sample.up;
      if (sample.down > peak) peak = sample.down;
    }

    for (final download in [true, false]) {
      final trace = Path();
      for (var index = 0; index < samples.length; index++) {
        final sample = samples[index];
        final value = download ? sample.down : sample.up;
        final x = plot.left + plot.width * index / (samples.length - 1);
        final y = plot.bottom - plot.height * value.clamp(0, peak) / peak;
        if (index == 0) {
          trace.moveTo(x, y);
        } else {
          trace.lineTo(x, y);
        }
      }

      if (download) {
        final fill = Path.from(trace)
          ..lineTo(plot.right, plot.bottom)
          ..lineTo(plot.left, plot.bottom)
          ..close();
        canvas.drawPath(fill, Paint()..color = downloadColor.withValues(alpha: 0.10));
      }
      canvas.drawPath(
        trace,
        Paint()
          ..color = download ? downloadColor : uploadColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = download ? 2 : 1.5
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(_TrafficGraph oldDelegate) =>
      oldDelegate.gridColor != gridColor || oldDelegate.downloadColor != downloadColor ||
      oldDelegate.uploadColor != uploadColor || !listEquals(oldDelegate.samples, samples);
}
