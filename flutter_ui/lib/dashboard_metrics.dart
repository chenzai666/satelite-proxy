import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_data.dart';

const dashboardGap = 12.0;

double _minimumRatePairWidth(BuildContext context) =>
    284 * MediaQuery.textScalerOf(context).scale(1) + dashboardGap;

bool dashboardUsesTwoColumns(BuildContext context, double contentWidth) =>
    MediaQuery.sizeOf(context).width > 800 &&
    (contentWidth - dashboardGap) / 2 >= _minimumRatePairWidth(context);

class DashboardPanel extends StatelessWidget {
  const DashboardPanel({
    super.key,
    required this.child,
    this.onTap,
    this.padding = const EdgeInsets.fromLTRB(16, 14, 16, 14),
    this.minHeight = 0,
  });

  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsets padding;
  final double minHeight;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).cardColor,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(22),
      side: context.isDark ? BorderSide.none : BorderSide(color: context.hairline),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(22),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Padding(padding: padding, child: child),
      ),
    ),
  );
}

TextStyle dashboardMuted(BuildContext context) =>
    TextStyle(fontSize: 12, color: context.colors.onSurfaceVariant, fontFeatures: numeric);

class DashboardCardHeading extends StatelessWidget {
  const DashboardCardHeading(this.label, this.icon, {super.key, this.color});

  final String label;
  final IconData icon;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final tone = color ?? context.colors.primary;
    return Row(
      children: [
        Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            color: tone.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(7),
          ),
          child: Icon(icon, size: 14, color: tone),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: dashboardMuted(context).copyWith(
              fontWeight: FontWeight.w600,
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

class DashboardRates extends StatelessWidget {
  const DashboardRates({
    super.key,
    required this.status,
    required this.samples,
    this.openTraffic,
    this.maxWidth,
  });

  final ProxyStatus? status;
  final List<({int up, int down})> samples;
  final VoidCallback? openTraffic;
  final double? maxWidth;

  Widget _layout(BuildContext context, double availableWidth) {
    final upload = _RateCard(
      uploading: true,
      rate: status?.uploadSpeed,
      total: status?.uploadTotal,
      running: status?.running,
      samples: [for (final sample in samples) sample.up],
      openTraffic: openTraffic,
    );
    final download = _RateCard(
      uploading: false,
      rate: status?.downloadSpeed,
      total: status?.downloadTotal,
      running: status?.running,
      samples: [for (final sample in samples) sample.down],
      openTraffic: openTraffic,
    );
    return availableWidth >= _minimumRatePairWidth(context)
        ? IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: upload),
                const SizedBox(width: dashboardGap),
                Expanded(child: download),
              ],
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [upload, const SizedBox(height: dashboardGap), download],
          );
  }

  @override
  Widget build(BuildContext context) => maxWidth != null
      ? _layout(context, maxWidth!)
      : LayoutBuilder(
          builder: (context, constraints) => _layout(context, constraints.maxWidth),
        );
}

class _RateCard extends StatelessWidget {
  const _RateCard({
    required this.uploading,
    required this.rate,
    required this.total,
    required this.running,
    required this.samples,
    required this.openTraffic,
  });

  final bool uploading;
  final int? rate, total;
  final bool? running;
  final List<int> samples;
  final VoidCallback? openTraffic;

  @override
  Widget build(BuildContext context) {
    final tone = uploading ? context.uploadColor : context.downloadColor;
    final display = dashboardBytes(running == false ? 0 : rate, speed: true);
    final unitAt = display.indexOf(' ');
    final peak = samples.isEmpty ? null : samples.reduce(math.max);
    return DashboardPanel(
      onTap: openTraffic,
      minHeight: 158,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                uploading ? Icons.north_rounded : Icons.south_rounded,
                size: 14,
                color: tone,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${uploading ? '上传' : '下载'}${openTraffic == null ? '' : ' ↗'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: dashboardMuted(context).copyWith(
                    fontWeight: FontWeight.w600,
                    color: context.colors.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: '最近 60 个流量采样中的峰值',
                child: Text(
                  '峰值 ${dashboardBytes(peak, speed: true)}',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: context.colors.onSurfaceVariant,
                    fontFeatures: numeric,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 5,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                unitAt < 0 ? display : display.substring(0, unitAt),
                style: TextStyle(
                  fontSize: 30, height: 1.05, fontWeight: FontWeight.w800,
                  color: context.colors.onSurface, fontFeatures: numeric,
                ),
              ),
              if (unitAt >= 0)
                Text(
                  display.substring(unitAt + 1),
                  style: dashboardMuted(context).copyWith(fontSize: 13),
                ),
            ],
          ),
          const SizedBox(height: 6),
          _RateFact('累计', dashboardBytes(total)),
          const SizedBox(height: 8),
          Semantics(
            image: true,
            label: uploading ? '上传速率历史' : '下载速率历史',
            child: RepaintBoundary(
              child: CustomPaint(
                size: const Size.fromHeight(38),
                painter: _TrafficPlot(
                  samples,
                  tone,
                  grid: context.hairline.withValues(alpha: 0.25),
                  latest: true,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RateFact extends StatelessWidget {
  const _RateFact(this.label, this.value);

  final String label, value;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 4,
    children: [
      Text(label, style: dashboardMuted(context)),
      Text(value, style: const TextStyle(fontSize: 12, fontFeatures: numeric)),
    ],
  );
}

class DashboardMetrics extends StatelessWidget {
  const DashboardMetrics({
    super.key,
    required this.status,
    required this.samples,
    this.openTraffic,
    this.activeConnections,
    this.trafficBreakdown,
  });

  final ProxyStatus? status;
  final List<({int up, int down})> samples;
  final VoidCallback? openTraffic;
  final ValueListenable<List<Map<String, Object?>>>? activeConnections;
  final Map<String, Object?>? trafficBreakdown;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final stats = _TrafficStats(
        status: status, openTraffic: openTraffic, breakdown: trafficBreakdown,
      );
      final trend = _TrafficTrend(
        status: status, samples: samples, openTraffic: openTraffic,
        activeConnections: activeConnections,
      );
      return dashboardUsesTwoColumns(context, constraints.maxWidth)
          ? IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: stats),
                  const SizedBox(width: dashboardGap),
                  Expanded(child: trend),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [stats, const SizedBox(height: dashboardGap), trend],
            );
    },
  );
}

class DashboardTrafficBucket {
  const DashboardTrafficBucket({
    this.uploadSpeed, this.downloadSpeed, this.uploadTotal, this.downloadTotal,
  });

  DashboardTrafficBucket.fromJson(Map<String, Object?>? json)
    : uploadSpeed = integerField(json?['upload_speed']),
      downloadSpeed = integerField(json?['download_speed']),
      uploadTotal = integerField(json?['upload_total']),
      downloadTotal = integerField(json?['download_total']);

  final int? uploadSpeed, downloadSpeed, uploadTotal, downloadTotal;

  bool get hasTraffic =>
      [uploadSpeed, downloadSpeed, uploadTotal, downloadTotal].any((value) => (value ?? 0) > 0);
}

class _TrafficStats extends StatelessWidget {
  const _TrafficStats({required this.status, required this.openTraffic, required this.breakdown});
  final ProxyStatus? status;
  final VoidCallback? openTraffic;
  final Map<String, Object?>? breakdown;

  @override
  Widget build(BuildContext context) {
    final source = breakdown?['source'];
    final available = source == 'outbound' || source == 'connections';
    DashboardTrafficBucket bucket(String key) => DashboardTrafficBucket.fromJson(
      available ? dashboardObject(breakdown?[key]) : null,
    );
    final unclassified = bucket('unclassified');
    final rows = [
      ('代理', bucket('proxy')),
      ('直连', bucket('direct')),
      if (unclassified.hasTraffic) ('未分类', unclassified),
      ('合计', DashboardTrafficBucket(
        uploadSpeed: status?.uploadSpeed, downloadSpeed: status?.downloadSpeed,
        uploadTotal: status?.uploadTotal, downloadTotal: status?.downloadTotal,
      )),
    ];
    final (label, hint) = switch (source) {
      'outbound' => ('出站统计', '流量由内核按出站分类统计。'),
      'connections' => ('连接统计', '按内核连接快照分类，无法归类的流量归入未分类。'),
      _ => ('分类不可用', '当前内核未提供可用的分类计数，合计使用快照总量。'),
    };
    int? live(int? value) => value == null || status?.running == true ? value : 0;

    return DashboardPanel(
      minHeight: 210,
      onTap: openTraffic,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 12,
            runSpacing: 5,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('流量统计${openTraffic == null ? '' : ' ↗'}',
                style: dashboardMuted(context).copyWith(fontWeight: FontWeight.w600)),
              Tooltip(message: hint, child: Tag(label)),
            ],
          ),
          const SizedBox(height: 8),
          Table(
            columnWidths: const {0: FlexColumnWidth(.8), 1: FlexColumnWidth(1), 2: FlexColumnWidth(1.2)},
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            border: TableBorder(
              horizontalInside: BorderSide(color: context.hairline.withValues(alpha: 0.35)),
            ),
            children: [
              TableRow(
                decoration: BoxDecoration(
                  color: context.isDark
                      ? context.colors.surface
                      : context.colors.surfaceContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                children: [
                  for (final heading in const ['分类', '实时速率', '会话用量'])
                    Padding(
                      padding: const EdgeInsets.all(6),
                      child: Text(heading, style: dashboardMuted(context)),
                    ),
                ],
              ),
              for (final (name, value) in rows)
                TableRow(children: [
                  Padding(
                    padding: const EdgeInsets.all(6),
                    child: Text(name, style: dashboardMuted(context)),
                  ),
                  _TrafficCell(live(value.downloadSpeed), live(value.uploadSpeed), speed: true),
                  _TrafficCell(value.downloadTotal, value.uploadTotal),
                ]),
            ],
          ),
        ],
      ),
    );
  }
}

class _TrafficCell extends StatelessWidget {
  const _TrafficCell(this.down, this.up, {this.speed = false});
  final int? down, up;
  final bool speed;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 4),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('↓ ${dashboardBytes(down, speed: speed)}',
          style: dashboardMuted(context).copyWith(color: context.colors.secondary)),
        Text('↑ ${dashboardBytes(up, speed: speed)}',
          style: dashboardMuted(context).copyWith(color: context.uploadColor)),
      ],
    ),
  );
}

class _TrafficTrend extends StatelessWidget {
  const _TrafficTrend({
    required this.status,
    required this.samples,
    required this.openTraffic,
    required this.activeConnections,
    this.expanded = false,
  });

  final ProxyStatus? status;
  final List<({int up, int down})> samples;
  final VoidCallback? openTraffic;
  final ValueListenable<List<Map<String, Object?>>>? activeConnections;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final running = status?.running == true;
    final count = status?.connections;
    final hasTraffic = (status?.uploadSpeed ?? 0) > 0 || (status?.downloadSpeed ?? 0) > 0 ||
        samples.any((sample) => sample.up > 0 || sample.down > 0);
    final idle = !running || (!hasTraffic && (count ?? 0) == 0);
    Widget plot(List<Map<String, Object?>> connections) => _FlowPlot(
      links: running ? DashboardFlowLink.fromConnections(connections) : const [],
      samples: samples,
      idle: idle,
      minimumHeight: expanded ? 300 : 152,
    );

    return DashboardPanel(
      minHeight: 210,
      onTap: openTraffic,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Wrap(
                  spacing: 12,
                  runSpacing: 5,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    Text('流量趋势', style: dashboardMuted(context).copyWith(fontWeight: FontWeight.w600)),
                    Text(
                      running && !hasTraffic && (count ?? 0) > 0
                          ? '$count 个连接 · 暂无流量' : '连接数 ${count ?? '—'}',
                      style: dashboardMuted(context),
                    ),
                    Text('↓ ${dashboardBytes(status?.downloadSpeed, speed: true)}',
                      style: dashboardMuted(context).copyWith(color: context.colors.secondary)),
                    Text('↑ ${dashboardBytes(status?.uploadSpeed, speed: true)}',
                      style: dashboardMuted(context).copyWith(color: context.uploadColor)),
                  ],
                ),
              ),
              IconButton(
                tooltip: expanded ? '退出全屏' : '全屏查看流量趋势',
                onPressed: expanded ? () => Navigator.of(context).pop() : () => _expand(context),
                icon: Icon(expanded ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded),
                iconSize: 18,
                constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                padding: EdgeInsets.zero,
              ),
            ],
          ),
          const SizedBox(height: 5),
          if (activeConnections case final connections?)
            ValueListenableBuilder(
              valueListenable: connections,
              builder: (context, value, _) => plot(value),
            )
          else
            plot(const []),
        ],
      ),
    );
  }

  void _expand(BuildContext context) {
    final trend = _TrafficTrend(
      status: status, samples: samples, openTraffic: null,
      activeConnections: activeConnections, expanded: true,
    );
    showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        insetPadding: const EdgeInsets.all(18),
        child: SizedBox(
          width: 1140,
          child: SingleChildScrollView(child: trend),
        ),
      ),
    );
  }
}

class DashboardFlowLink {
  const DashboardFlowLink({
    required this.process, required this.node, required this.direct,
    required this.bytes, required this.connections, required this.processConnections,
  });

  final String process, node;
  final bool direct;
  final int bytes, connections, processConnections;

  static List<DashboardFlowLink> fromConnections(Iterable<Map<String, Object?>> connections) {
    final processCounts = <String, int>{};
    final grouped = <(String, String, bool), ({int bytes, int count})>{};
    for (final connection in connections) {
      if (connection['closed'] == true) continue;
      final basename = textField(connection['process'])
          ?.split(RegExp(r'[/\\]')).last.replaceFirst(RegExp(r'\.exe$', caseSensitive: false), '').trim();
      final process = textField(basename) ?? textField(connection['host']) ?? '—';
      final rawNode = textField(connection['node_name']) ?? textField(connection['node_tag']) ?? '—';
      final direct = rawNode == 'direct';
      final key = (process, direct ? '直连' : rawNode, direct);
      final previous = grouped[key];
      processCounts[process] = (processCounts[process] ?? 0) + 1;
      grouped[key] = (
        bytes: (previous?.bytes ?? 0) + (integerField(connection['upload']) ?? 0) +
            (integerField(connection['download']) ?? 0),
        count: (previous?.count ?? 0) + 1,
      );
    }
    final ordered = grouped.entries.toList()..sort((a, b) {
      final bytes = b.value.bytes.compareTo(a.value.bytes);
      return bytes == 0 ? b.value.count.compareTo(a.value.count) : bytes;
    });
    return [
      for (final entry in ordered.take(8))
        DashboardFlowLink(
          process: entry.key.$1, node: entry.key.$2, direct: entry.key.$3,
          bytes: entry.value.bytes, connections: entry.value.count,
          processConnections: processCounts[entry.key.$1]!,
        ),
    ];
  }
}

class _FlowPlot extends StatelessWidget {
  const _FlowPlot({
    required this.links, required this.samples, required this.idle, required this.minimumHeight,
  });

  final List<DashboardFlowLink> links;
  final List<({int up, int down})> samples;
  final bool idle;
  final double minimumHeight;

  @override
  Widget build(BuildContext context) {
    final processes = {for (final link in links) link.process: link.processConnections};
    final nodes = links.map((link) => link.node).toSet().toList(growable: false);
    final rowHeight = math.max(19.0, MediaQuery.textScalerOf(context).scale(11) * 1.6);
    final height = math.max(minimumHeight, 28 + math.max(processes.length, nodes.length) * rowHeight);
    return SizedBox(
      height: height,
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: CustomPaint(
              painter: _TrafficPlot(
                [for (final sample in samples) sample.down],
                context.colors.secondary,
                other: [for (final sample in samples) sample.up],
                otherColor: context.uploadColor,
                grid: context.colors.outline,
              ),
            ),
          ),
          if (links.isNotEmpty)
            CustomPaint(
              painter: _FlowArcs(
                links, processes.keys.toList(growable: false), nodes, rowHeight,
                context.colors.primary, context.colors.secondary,
              ),
            ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 32,
                child: _rail(context, '进程', [
                  for (final entry in processes.entries) '${entry.key}:${entry.value}',
                ], rowHeight),
              ),
              Expanded(
                flex: 36,
                child: idle
                    ? Center(child: Text('暂无流量', textAlign: TextAlign.center, style: dashboardMuted(context)))
                    : const SizedBox.shrink(),
              ),
              Expanded(flex: 32, child: _rail(context, '出站', nodes, rowHeight, right: true)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _rail(BuildContext context, String label, List<String> values, double rowHeight,
      {bool right = false}) => Column(
    crossAxisAlignment: right ? CrossAxisAlignment.end : CrossAxisAlignment.start,
    children: [
      SizedBox(height: 28, child: Text(label, maxLines: 1, style: dashboardMuted(context))),
      for (final value in values)
        SizedBox(
          height: rowHeight,
          child: Align(
            alignment: right ? Alignment.centerRight : Alignment.centerLeft,
            child: Tooltip(
              message: value,
              child: Text(value, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11)),
            ),
          ),
        ),
    ],
  );
}

class _FlowArcs extends CustomPainter {
  const _FlowArcs(this.links, this.processes, this.nodes, this.rowHeight, this.proxy, this.direct);

  final List<DashboardFlowLink> links;
  final List<String> processes, nodes;
  final double rowHeight;
  final Color proxy, direct;

  @override
  void paint(Canvas canvas, Size size) {
    final left = size.width * .32;
    final right = size.width * .68;
    for (final link in links) {
      final from = 28 + (processes.indexOf(link.process) + .5) * rowHeight;
      final to = 28 + (nodes.indexOf(link.node) + .5) * rowHeight;
      final path = Path()
        ..moveTo(left, from)
        ..cubicTo(size.width * .48, from, size.width * .52, to, right, to);
      canvas.drawPath(path, Paint()
        ..color = (link.direct ? direct : proxy).withValues(alpha: link.bytes > 0 ? .75 : .32)
        ..style = PaintingStyle.stroke
        ..strokeWidth = link.bytes > 0 ? 1.5 : 1);
    }
  }

  @override
  bool shouldRepaint(_FlowArcs oldDelegate) =>
      !listEquals(links, oldDelegate.links) || rowHeight != oldDelegate.rowHeight ||
      proxy != oldDelegate.proxy || direct != oldDelegate.direct;
}

class _TrafficPlot extends CustomPainter {
  const _TrafficPlot(this.values, this.color, {
    required this.grid, this.other = const [], this.otherColor, this.latest = false,
  });

  final List<int> values, other;
  final Color color, grid;
  final Color? otherColor;
  final bool latest;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width < 10 || size.height < 10) return;
    final plot = Rect.fromLTRB(4, 5, size.width - 4, size.height - 5);
    canvas.drawLine(plot.bottomLeft, plot.bottomRight, Paint()..color = grid);
    var max = 1;
    for (final value in values) {
      max = math.max(max, value);
    }
    for (final value in other) {
      max = math.max(max, value);
    }
    _trace(canvas, plot, values, max, color);
    if (otherColor case final tone?) _trace(canvas, plot, other, max, tone);
  }

  void _trace(Canvas canvas, Rect plot, List<int> series, int max, Color tone) {
    if (series.isEmpty) return;
    Offset point(int index) => Offset(
      series.length < 2 ? plot.right : plot.left + plot.width * index / (series.length - 1),
      plot.bottom - plot.height * series[index].clamp(0, max) / max,
    );
    final first = point(0);
    final last = point(series.length - 1);
    if (series.length > 1) {
      final line = Path()..moveTo(first.dx, first.dy);
      for (var i = 1; i < series.length; i++) {
        final current = point(i);
        if (latest) {
          line.lineTo(current.dx, current.dy);
        } else {
          final previous = point(i - 1);
          final middle = (previous.dx + current.dx) / 2;
          line.cubicTo(middle, previous.dy, middle, current.dy, current.dx, current.dy);
        }
      }
      final area = Path.from(line)
        ..lineTo(last.dx, plot.bottom)
        ..lineTo(first.dx, plot.bottom)
        ..close();
      canvas.drawPath(area, Paint()..color = tone.withValues(alpha: .09));
      canvas.drawPath(line, Paint()
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 1.5
        ..color = tone);
    }
    if (latest) canvas.drawCircle(last, 2.5, Paint()..color = tone);
  }

  @override
  bool shouldRepaint(_TrafficPlot oldDelegate) =>
      !listEquals(values, oldDelegate.values) || !listEquals(other, oldDelegate.other) ||
      grid != oldDelegate.grid || color != oldDelegate.color ||
      otherColor != oldDelegate.otherColor || latest != oldDelegate.latest;
}
