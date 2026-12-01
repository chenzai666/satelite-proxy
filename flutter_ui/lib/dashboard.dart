import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_cards.dart';
import 'dashboard_data.dart';
import 'dashboard_metrics.dart';
import 'dashboard_visual.dart';
import 'exit_info_panel.dart';
import 'preview_controller.dart';
import 'service_status_card.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({
    super.key,
    required this.controller,
    required this.openNodes,
    this.openProfiles,
    this.openTraffic,
    this.openCoreSettings,
    this.openPorts,
  });

  final PreviewController controller;
  final VoidCallback openNodes;
  final VoidCallback? openProfiles;
  final VoidCallback? openTraffic;
  final VoidCallback? openCoreSettings;
  final VoidCallback? openPorts;

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  final _activity = ValueNotifier<List<Map<String, Object?>>>(const []);
  final _summaryClock = Stopwatch()..start();
  DashboardSummary? _summary;
  Future<void>? _summaryFlight;
  Object? _route;
  (PreviewController, int, String?)? _summaryCore;
  Map<String, Object?>? _lastSettings;
  Duration? _summaryAttempt;
  String? _action;
  bool _visible = false;

  PreviewController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _listen(_controller, add: true);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.of(context);
    if (visible && !_visible) _summaryAttempt = null;
    _visible = visible;
    _scheduleSummary();
  }

  @override
  void didUpdateWidget(covariant DashboardPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == _controller) return;
    _listen(oldWidget.controller, add: false);
    _listen(_controller, add: true);
    _summary = null;
    _summaryCore = null;
    _action = null;
    _summaryFlight = null;
    _scheduleSummary();
  }

  void _listen(PreviewController controller, {required bool add}) {
    if (add) {
      controller.addListener(_scheduleSummary);
      controller.status.addListener(_scheduleSummary);
    } else {
      controller.removeListener(_scheduleSummary);
      controller.status.removeListener(_scheduleSummary);
    }
  }

  @override
  void dispose() {
    _listen(_controller, add: false);
    _activity.dispose();
    super.dispose();
  }

  Object _routeFor(PreviewController controller) => (
    controller, controller.backendGeneration, controller.status.value?.routeKey,
  );

  void _scheduleSummary() => scheduleMicrotask(_refreshSummary);

  void _refreshSummary() {
    if (!mounted) return;
    final controller = _controller;
    final status = controller.status.value;
    final route = _routeFor(controller);
    if (_route != route) {
      _route = route;
      _summaryAttempt = null;
      if (_activity.value.isNotEmpty) _activity.value = const [];
    }
    if (!_visible || !controller.canAct || _action != null || _summaryFlight != null) return;
    final interval = Duration(seconds: status?.running == true ? 5 : 20);
    final previous = _summaryAttempt;
    if (identical(_lastSettings, controller.settings) && previous != null &&
        _summaryClock.elapsed - previous < interval) {
      return;
    }
    _lastSettings = controller.settings;
    _summaryAttempt = _summaryClock.elapsed;
    final core = (controller, controller.backendGeneration, status?.coreType);
    final flight = _readSummary(controller, route, core);
    _summaryFlight = flight;
    unawaited(flight.whenComplete(() {
      if (identical(_summaryFlight, flight)) _summaryFlight = null;
    }));
  }

  Future<void> _readSummary(
    PreviewController controller,
    Object route,
    (PreviewController, int, String?) core,
  ) async {
    try {
      final summary = DashboardSummary.fromJson(
        await controller.requestPage('dashboard_summary', const {}),
      );
      if (!mounted || !_visible || _routeFor(_controller) != route) return;
      setState(() {
        _summary = summary;
        _summaryCore = core;
      });
      _activity.value = summary.activity ?? const [];
    } on BackendFailure {
      // The next status poll can retry after the ordinary summary interval.
    }
  }

  void _notice(String text) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _runPageAction(
    String action,
    String failure,
    Future<void> Function(PreviewController controller) run,
  ) async {
    final controller = _controller;
    if (_action != null || !controller.canAct) return;
    setState(() => _action = action);
    final generation = controller.backendGeneration;
    try {
      await _summaryFlight;
      if (!_sameBackend(controller, generation) || !controller.canAct) return;
      await run(controller);
    } on BackendFailure {
      if (_sameBackend(controller, generation)) _notice(failure);
    } finally {
      if (mounted && controller == _controller) {
        setState(() => _action = null);
        _summaryAttempt = null;
        _scheduleSummary();
      }
    }
  }

  bool _sameBackend(PreviewController controller, int generation) =>
      mounted && _controller == controller && controller.backendGeneration == generation;

  Future<void> _restart() => _runPageAction(
    'restart', '重启代理失败，请查看内核日志。', (controller) async {
      final generation = controller.backendGeneration;
      await controller.requestPage('restart_proxy', const {});
      if (_sameBackend(controller, generation)) _notice('代理已重启');
    },
  );

  Future<void> _previewConfig() => _runPageAction(
    'preview', '无法读取配置预览，请检查当前配置。', (controller) async {
      final generation = controller.backendGeneration;
      final result = responseObject(await controller.requestPage('preview_config', const {}));
      final preview = result['preview'];
      if (preview is! String) throw BackendFailure.reply;
      if (!_sameBackend(controller, generation)) return;
      unawaited(showDialog<void>(
        context: context,
        animationStyle: MediaQuery.disableAnimationsOf(context) ? AnimationStyle.noAnimation : null,
        builder: (context) => DashboardConfigPreview(
          core: dashboardCoreName(controller.status.value?.coreType),
          preview: preview,
        ),
      ));
    },
  );

  Future<void> _setAutoSelect(DashboardAutoSelect mode) => _runPageAction(
    mode == DashboardAutoSelect.smart ? 'smart' : 'auto',
    '自动选择操作失败，请核对当前模式并查看内核日志。',
    (controller) async {
      final generation = controller.backendGeneration;
      final current = DashboardAutoSelect.parse(controller.status.value?.autoSelect) ??
          DashboardSettings.fromJson(controller.settings).autoSelect;
      await controller.requestPage('settings_update', {
        'patch': {'auto_select': mode.name},
        'restart': (mode == DashboardAutoSelect.kernel) !=
            (current == DashboardAutoSelect.kernel),
      });
      if (mode == DashboardAutoSelect.smart &&
          _sameBackend(controller, generation) && controller.canAct) {
        final result = responseObject(await controller.requestPage('smart_switch_now', const {}));
        if (!_sameBackend(controller, generation)) return;
        final message = switch (result['message']) {
          'core not running' => '启动代理后会自动检测节点。',
          'no nodes' => '没有可用于智能切换的节点。',
          'all probes failed' || 'clash api unavailable' => '智能切换检测失败，请检查节点和内核。',
          'cancelled' => '智能切换检测已取消。',
          _ => null,
        };
        if (message != null) _notice(message);
      }
    },
  );

  Future<void> _copyEnv(int port) async {
    try {
      await Clipboard.setData(ClipboardData(text: '\$env:ALL_PROXY = "http://127.0.0.1:$port"'));
      if (mounted) _notice('代理环境变量命令已复制');
    } on PlatformException {
      if (mounted) _notice('无法写入剪贴板');
    }
  }

  void _probeNetwork() {
    if (_action != null || !_controller.canAct) return;
    _controller.exitLookup.refresh();
    final id = _controller.status.value?.currentNodeId;
    if (id != null && _controller.status.value?.runtimeProfileId == null) {
      unawaited(_controller.testNode(id));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_controller, _controller.status]),
    builder: (context, _) {
      final status = _controller.status.value;
      final settings = DashboardSettings.fromJson(_controller.settings);
      final summary = _summaryCore == (_controller, _controller.backendGeneration, status?.coreType)
          ? _summary : null;
      final canAct = _controller.canAct && _action == null;
      final port = status?.runtimeProfileId != null
          ? status?.customInboundPort : status?.mixedPort ?? settings.mixedPort;
      final copyEnv = port == null ? null : () => _copyEnv(port);
      final core = status?.coreType ?? settings.coreType;
      final controls = _QuickControls(
        controller: _controller,
        status: status,
        core: core,
        autoSelect: DashboardAutoSelect.parse(status?.autoSelect) ?? settings.autoSelect,
        canAct: canAct,
        action: _action,
        onAutoSelect: _setAutoSelect,
      );
      final connection = _ConnectionCard(
        controller: _controller,
        status: status,
        openNodes: widget.openNodes,
        profileName: summary?.profileName(status?.runtimeProfileId),
        action: _action,
        actions: {
          'restart': (label: '重启代理', onSelect: canAct && status?.running == true ? _restart : null),
          'preview': (label: '预览配置', onSelect: canAct ? _previewConfig : null),
          'copy-env': (label: '复制代理环境变量', onSelect: copyEnv),
        },
      );
      final rates = DashboardRates(
        status: status, samples: _controller.traffic, openTraffic: widget.openTraffic,
      );
      final services = ServiceStatusCard(monitor: _controller.serviceStatus);
      return LayoutBuilder(builder: (context, constraints) {
        final wide = dashboardUsesTwoColumns(context, constraints.maxWidth);
        return ListView(
          key: const PageStorageKey('dashboard'),
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            if (wide)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 9, child: connection),
                  const SizedBox(width: dashboardGap),
                  Expanded(flex: 10, child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [rates, const SizedBox(height: dashboardGap), services],
                  )),
                ],
              )
            else ...[
              connection,
              const SizedBox(height: dashboardGap),
              rates,
              const SizedBox(height: dashboardGap),
              services,
            ],
            const SizedBox(height: dashboardGap),
            controls,
            const SizedBox(height: dashboardGap),
            DashboardInformation(
              controller: _controller,
              status: status,
              summary: summary,
              settings: settings,
              probeNetwork: canAct ? _probeNetwork : null,
              openProfiles: widget.openProfiles,
              openCoreSettings: widget.openCoreSettings,
              openPorts: widget.openPorts,
              copyEnv: copyEnv,
            ),
            const SizedBox(height: dashboardGap),
            DashboardMetrics(
              status: status,
              samples: _controller.traffic,
              openTraffic: widget.openTraffic,
              activeConnections: _activity,
              trafficBreakdown: status?.trafficBreakdown,
            ),
            if (core == 'mihomo') ...[
              const SizedBox(height: dashboardGap),
              DashboardPanel(
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Text('mihomo 使用内核策略组管理出站节点'),
                    TextButton(onPressed: widget.openNodes, child: const Text('查看节点')),
                  ],
                ),
              ),
            ],
          ],
        );
      });
    },
  );
}

typedef _HeroAction = ({String label, VoidCallback? onSelect});

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({
    required this.controller,
    required this.status,
    required this.openNodes,
    required this.profileName,
    required this.action,
    required this.actions,
  });

  final PreviewController controller;
  final ProxyStatus? status;
  final VoidCallback openNodes;
  final String? profileName;
  final String? action;
  final Map<String, _HeroAction> actions;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final running = status?.running == true;
    final transitioning = action == 'restart' || status?.transitioning == true ||
        controller.operation == 'start' || controller.operation == 'stop';
    final (label, tone, symbol) = switch ((action ?? controller.operation, status?.coreState)) {
      ('restart', _) => ('正在重启', context.warning, Icons.restart_alt_rounded),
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
    final uptime = dashboardUptime(status);
    final custom = status?.runtimeProfileId != null;
    final canStart = custom || status?.currentNodeId != null || (controller.nodes?.isNotEmpty ?? false);
    final power = _PowerControl(
      running: running,
      busy: transitioning,
      tone: running ? colors.primary : tone,
      style: controller.appearance.heroStyle,
      onPressed: controller.canAct && action == null && (running || canStart)
          ? controller.toggleProxy : null,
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
          final scale = MediaQuery.textScalerOf(context).scale(1);
          final inlineExit = constraints.maxWidth >= 345 * scale;
          final inlinePower = constraints.maxWidth >= 220 * scale;
          final exit = _ExitSummary(controller: controller);
          final badge = _StateBadge(label: label, color: tone, icon: symbol);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (inlinePower)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          badge,
                          if (inlineExit) ...[const SizedBox(height: 15), exit],
                        ],
                      ),
                    ),
                    const SizedBox(width: 18),
                    power,
                  ],
                )
              else ...[
                badge,
                Align(alignment: AlignmentDirectional.centerEnd, child: power),
              ],
              if (!inlineExit) ...[const SizedBox(height: 12), exit],
              const SizedBox(height: 14),
              Divider(color: colors.outline, height: 1),
              const SizedBox(height: 13),
              Text(custom ? '正在使用自定义配置' : '当前节点', style: _detail(context)),
              const SizedBox(height: 4),
              SelectableText(
                custom ? profileName ?? '自定义配置'
                    : node?.name ?? (status?.currentNodeId == null ? '未选择节点' : '正在读取节点'),
                style: const TextStyle(fontSize: 18, height: 1.3, fontWeight: FontWeight.w700),
              ),
              Wrap(
                spacing: 12,
                runSpacing: 3,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!custom && node?.protocol != null)
                    Text(node!.protocol!.toUpperCase(), style: _detail(context)),
                  if (!custom && node?.latency != null)
                    Text('${node!.latency} ms', style: _detail(context)),
                  if (!custom && node?.subscription != null)
                    Text(node!.subscription!, style: _detail(context)),
                  if (uptime != '—') Text('运行 $uptime', style: _detail(context)),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton.icon(
                    onPressed: openNodes,
                    icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                    label: const Text('切换节点'),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '代理快捷操作',
                    onSelected: (id) => actions[id]?.onSelect?.call(),
                    itemBuilder: (context) => [
                      for (final entry in actions.entries)
                        PopupMenuItem(
                          value: entry.key,
                          enabled: entry.value.onSelect != null,
                          child: Text(entry.value.label),
                        ),
                    ],
                  ),
                  if (action == 'preview') const Spinner(label: '正在读取配置'),
                ],
              ),
            ],
          );
        }),
      ),
    );
  }
}

TextStyle _detail(BuildContext context) =>
    TextStyle(fontSize: 12, color: context.colors.onSurfaceVariant, fontFeatures: numeric);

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
      Text('代理状态', style: _detail(context)),
      Tag(label, color: color, icon: icon),
    ],
  );
}

class _ExitSummary extends StatelessWidget {
  const _ExitSummary({required this.controller});

  final PreviewController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller.exitLookup,
    builder: (context, _) {
    final lookup = controller.exitLookup;
    final info = lookup.info;
    final country = info?.country?.toUpperCase();
    final countryCode = country != null && RegExp(r'^[A-Z]{2}$').hasMatch(country)
        ? country : null;
    final checking = lookup.checking;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(info?.direct == true ? '出口 IP · 直连' : '出口 IP', style: _detail(context)),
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
                onPressed: controller.canAct && !checking ? lookup.refresh : null,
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
                      checking ? '正在检测…' : '—',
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
        const SizedBox(height: 8),
        ExitInfoPanel(lookup: lookup),
      ],
    );
    },
  );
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

class _QuickControls extends StatelessWidget {
  const _QuickControls({
    required this.controller,
    required this.status,
    required this.core,
    required this.autoSelect,
    required this.canAct,
    required this.action,
    required this.onAutoSelect,
  });

  final PreviewController controller;
  final ProxyStatus? status;
  final String? core;
  final DashboardAutoSelect? autoSelect;
  final bool canAct;
  final String? action;
  final ValueChanged<DashboardAutoSelect> onAutoSelect;

  @override
  Widget build(BuildContext context) {
    final operation = controller.operation;
    final custom = status?.runtimeProfileId != null;
    final hasNode = status?.currentNodeId != null || (controller.nodes?.isNotEmpty ?? false);
    final controls = [
      _ModeControl(
        title: '路由模式',
        id: 'outbound-mode',
        options: OutboundMode.values,
        current: status?.outboundMode,
        label: (mode) => mode.label,
        busy: operation == 'set_outbound_mode' ? '正在应用路由' : null,
        onSelect: canAct && !custom ? controller.setOutboundMode : null,
      ),
      _ModeControl(
        title: '自动选择',
        id: 'auto-select',
        options: DashboardAutoSelect.values,
        current: autoSelect?.name,
        label: (mode) => mode.label,
        busy: switch (action) {
          'smart' => '正在应用并检测节点',
          'auto' => '正在应用自动选择',
          _ => null,
        },
        optionEnabled: (mode) => switch (mode) {
          DashboardAutoSelect.off => true,
          DashboardAutoSelect.kernel => hasNode || autoSelect != DashboardAutoSelect.off,
          DashboardAutoSelect.smart => core == 'singbox' && (hasNode || autoSelect != DashboardAutoSelect.off),
        },
        onSelect: canAct && !custom && core != 'mihomo' ? onAutoSelect : null,
      ),
      _ModeControl(
        title: '流量接管',
        id: 'capture-mode',
        options: CaptureMode.values,
        current: status?.captureMode?.name,
        label: (mode) => mode.label,
        busy: operation == 'set_capture_mode' ? '正在切换接管' : null,
        optionEnabled: (mode) => switch (mode) {
          CaptureMode.off => true,
          CaptureMode.system => !custom || status?.customInboundPort != null,
          CaptureMode.tun => !custom && hasNode,
        },
        onSelect: canAct ? controller.setCaptureMode : null,
      ),
    ];
    return DashboardPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const DashboardCardHeading('快捷控制', Icons.tune_rounded),
          const SizedBox(height: 12),
          LayoutBuilder(builder: (context, constraints) {
            final wide = constraints.maxWidth >= 610 * MediaQuery.textScalerOf(context).scale(1);
            if (wide) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: controls[0]),
                  const SizedBox(width: dashboardGap),
                  Expanded(child: controls[1]),
                  const SizedBox(width: dashboardGap),
                  Expanded(child: controls[2]),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                controls[0], const SizedBox(height: 12),
                controls[1], const SizedBox(height: 12),
                controls[2],
              ],
            );
          }),
        ],
      ),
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
    this.busy,
    this.optionEnabled,
  });

  final String title;
  final String id;
  final List<T> options;
  final String? current;
  final String Function(T) label;
  final ValueChanged<T>? onSelect;
  final String? busy;
  final bool Function(T)? optionEnabled;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (busy case final message?)
        Semantics(
          liveRegion: true,
          child: Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [const Spinner(), Text(message, style: _detail(context))],
          ),
        )
      else
        Text(title, style: _detail(context)),
      const SizedBox(height: 4),
      Wrap(
        spacing: 7,
        runSpacing: 4,
        children: [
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
                  onSelected: onSelect == null || optionEnabled?.call(option) == false ? null : (selected) {
                    if (selected) onSelect!(option);
                  },
                ),
              ),
            ),
        ],
      ),
    ],
  );
}
