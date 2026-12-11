import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_data.dart';
import 'dashboard_metrics.dart';
import 'preview_controller.dart';

class DashboardInformation extends StatelessWidget {
  const DashboardInformation({
    super.key,
    required this.controller,
    required this.status,
    required this.summary,
    required this.settings,
    this.probeNetwork,
    this.openProfiles,
    this.openCoreSettings,
    this.openPorts,
    this.copyEnv,
  });

  final PreviewController controller;
  final ProxyStatus? status;
  final DashboardSummary? summary;
  final DashboardSettings settings;
  final VoidCallback? probeNetwork;
  final VoidCallback? openProfiles;
  final VoidCallback? openCoreSettings;
  final VoidCallback? openPorts;
  final VoidCallback? copyEnv;

  @override
  Widget build(BuildContext context) {
    final customId = status?.runtimeProfileId;
    final profiles = dashboardVisibleProfiles([
      for (final profile in summary?.profiles ?? const <DashboardProfile>[])
        if (!profile.custom) profile,
    ]);
    final quota = DashboardQuota.fromProfiles(profiles);
    final mainPort = status?.mixedPort ?? settings.mixedPort;
    final customPort = status?.customInboundPort;
    final allowLan = summary?.allowLan ?? settings.allowLan;
    final extra = customId == null ? summary?.extraInbounds ?? settings.extraInbounds : const <DashboardInbound>[];
    final ports = [
      if (customId == null && mainPort != null) ':$mainPort',
      for (final inbound in extra) ':${inbound.port}',
      if (customId != null && customPort != null) ':$customPort',
    ];
    final core = dashboardCoreName(status?.coreType ?? settings.coreType);
    final coreState = switch (status?.coreState) {
      'starting' => '正在启动',
      'stopping' => '正在停止',
      'error' => '内核异常',
      _ when status?.hasError == true => '内核异常',
      _ when status?.running == true => status?.sidecarRunning == true ? '运行中 · TUN 副核' : '运行中',
      _ => status == null ? '—' : '已停止',
    };
    final lookup = controller.exitLookup;
    final id = status?.currentNodeId;
    final reading = id == null ? null : controller.readingFor(id);
    final latency = reading?.milliseconds;
    final measuring = id != null &&
        (controller.testingNode == id || controller.probingNodeIds.contains(id));
    final cards = [
      _InformationCard(
        key: const ValueKey('dashboard-core-card'),
        title: '内核',
        icon: Icons.memory_rounded,
        value: core,
        onTap: openCoreSettings,
        details: [
          _CardFact('状态', coreState),
          _CardFact('版本', summary?.coreVersion ?? '—'),
          _CardFact('内存', dashboardBytes(status?.running == true ? status?.memoryBytes : null)),
        ],
      ),
      ListenableBuilder(
        listenable: lookup,
        builder: (context, _) {
          final exit = lookup.info;
          final delay = switch ((latency, reading?.hasError == true)) {
            (final value?, false) when value >= 0 =>
              '$value ms${reading?.isTcp == true ? ' · TCP' : ''}',
            (_, true) => reading?.failureLabel() ?? '检测失败',
            _ => '—',
          };
          return _InformationCard(
            key: const ValueKey('dashboard-network-card'),
            title: '网络探测',
            icon: Icons.monitor_heart_outlined,
            value: measuring ? '检测中…' : customId != null ? '—' : delay,
            onTap: measuring || lookup.checking ? null : probeNetwork,
            details: [
              _CardFact('出口 IP', exit == null ? (lookup.checking ? '检测中…' : '—') :
                '${exit.ip}${exit.direct ? ' · 直连' : ''}'),
              _CardFact('地区', exit?.country?.toUpperCase() ?? '—'),
            ],
          );
        },
      ),
      _InformationCard(
        key: const ValueKey('dashboard-profile-card'),
        title: customId == null ? '配置订阅' : '自定义配置',
        icon: Icons.description_outlined,
        value: customId == null
            ? profiles.isEmpty ? (summary?.profiles == null ? '—' : '未配置订阅') :
                profiles.map((profile) => profile.name).join(' · ')
            : summary?.profileName(customId) ?? '自定义配置',
        onTap: openProfiles,
        details: [
          if (customId == null) ...[
            _CardFact('节点数', controller.nodes?.length.toString() ?? '—'),
            _CardFact('流量', quota.label),
            if (quota.ratio case final ratio?)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: LinearProgressIndicator(
                  value: ratio,
                  minHeight: 4,
                  borderRadius: BorderRadius.circular(3),
                  semanticsLabel: '已用流量',
                  semanticsValue: '${(ratio * 100).round()}%',
                  color: ratio >= .9 ? context.colors.error : ratio >= .7 ? context.warning : null,
                ),
              ),
          ] else ...[
            const _CardFact('运行方式', '使用配置文件'),
            _CardFact('入站端口', status?.customInboundPort?.toString() ?? '—'),
          ],
        ],
      ),
      _InformationCard(
        key: const ValueKey('dashboard-system-card'),
        title: '系统连接',
        icon: Icons.lan_outlined,
        value: ports.isEmpty ? '—' : ports.join('  '),
        valueHint: extra.isEmpty ? null : extra.map((inbound) => inbound.address).join('\n'),
        onTap: openPorts ?? copyEnv,
        details: [
          _CardFact('局域网 IP', summary?.lanIp ?? '—'),
          if (customId == null && allowLan != null)
            _CardFact('局域网访问', allowLan ? '允许' : '关闭'),
          if (openPorts != null && copyEnv != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                ),
                onPressed: copyEnv,
                child: const Text('复制代理环境变量'),
              ),
            )
          else if (copyEnv != null)
            const _CardFact('命令', '点击卡片复制'),
        ],
      ),
    ];

    return LayoutBuilder(builder: (context, constraints) {
      final width = constraints.maxWidth;
      final scale = MediaQuery.textScalerOf(context).scale(1);
      final columns = width >= 1000 * scale ? 4 : width >= 440 * scale ? 2 : 1;
      if (columns == 1) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < cards.length; i++) ...[
              if (i > 0) const SizedBox(height: dashboardGap),
              cards[i],
            ],
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var r = 0; r < cards.length; r += columns) ...[
            if (r > 0) const SizedBox(height: dashboardGap),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var c = 0; c < columns; c++) ...[
                    if (c > 0) const SizedBox(width: dashboardGap),
                    if (r + c < cards.length)
                      Expanded(child: cards[r + c])
                    else
                      const Expanded(child: SizedBox.shrink()),
                  ],
                ],
              ),
            ),
          ],
        ],
      );
    });
  }
}

class _InformationCard extends StatelessWidget {
  const _InformationCard({
    super.key,
    required this.title,
    required this.icon,
    required this.value,
    required this.details,
    this.onTap,
    this.valueHint,
  });

  final String title;
  final IconData icon;
  final String value;
  final List<Widget> details;
  final VoidCallback? onTap;
  final String? valueHint;

  @override
  Widget build(BuildContext context) {
    final readout = Text(
      value,
      style: TextStyle(
        fontSize: 21,
        height: 1.2,
        color: context.colors.onSurface,
        fontWeight: FontWeight.w700,
        fontFeatures: numeric,
      ),
    );
    return DashboardPanel(
      onTap: onTap,
      minHeight: 148,
      padding: const EdgeInsets.fromLTRB(16, 15, 16, 15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(child: DashboardCardHeading(title, icon)),
            if (onTap != null)
              Icon(Icons.chevron_right_rounded, size: 17, color: context.colors.onSurfaceVariant),
          ]),
          const SizedBox(height: 10),
          if (valueHint case final hint?) Tooltip(message: hint, child: readout) else readout,
          const SizedBox(height: 10),
          ...details,
        ],
      ),
    );
  }
}

class _CardFact extends StatelessWidget {
  const _CardFact(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: dashboardMuted(context)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: const TextStyle(fontSize: 12, fontFeatures: numeric),
          ),
        ),
      ],
    ),
  );
}

class DashboardConfigPreview extends StatefulWidget {
  const DashboardConfigPreview({
    super.key,
    required this.core,
    required this.preview,
  });

  final String core;
  final String preview;

  @override
  State<DashboardConfigPreview> createState() => _DashboardConfigPreviewState();
}

class _DashboardConfigPreviewState extends State<DashboardConfigPreview> {
  late final _lines = widget.preview.split('\n');
  List<int>? _matches;
  String? _copyStatus;

  void _filter(String input) {
    final query = input.trim().toLowerCase();
    setState(() {
      _matches = query.isEmpty ? null : [
        for (var i = 0; i < _lines.length; i++)
          if (_lines[i].toLowerCase().contains(query)) i,
      ];
    });
  }

  Future<void> _copy() async {
    var status = '已复制';
    try {
      await Clipboard.setData(ClipboardData(text: widget.preview));
    } on PlatformException {
      status = '复制失败';
    }
    if (mounted) setState(() => _copyStatus = status);
  }

  @override
  Widget build(BuildContext context) {
    final matches = _matches;
    return AlertDialog(
      title: Text('配置预览 · ${widget.core}'),
      content: SizedBox(
        width: 760,
        height: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              decoration: const InputDecoration(
                labelText: '筛选配置行',
                prefixIcon: Icon(Icons.search_rounded),
              ),
              onChanged: _filter,
            ),
            const SizedBox(height: 8),
            if (matches != null)
              Text(matches.isEmpty ? '未匹配到配置行' : '匹配 ${matches.length} 行',
                style: dashboardMuted(context)),
            const SizedBox(height: 8),
            Expanded(
              child: SelectionArea(
                child: ListView.builder(
                  primary: false,
                  itemCount: matches?.length ?? _lines.length,
                  itemBuilder: (context, index) {
                    final line = matches?[index] ?? index;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '${line + 1}  ${_lines[line]}',
                        style: const TextStyle(fontFamily: 'Consolas', fontSize: 12),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        if (_copyStatus case final status?) Semantics(liveRegion: true, child: Text(status)),
        TextButton(onPressed: _copy, child: const Text('复制配置')),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('关闭')),
      ],
    );
  }
}
