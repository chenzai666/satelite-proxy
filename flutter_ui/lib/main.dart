import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:window_manager/window_manager.dart';

import 'appearance.dart';
import 'dashboard.dart';
import 'dashboard_appearance.dart';
import 'logs.dart';
import 'nodes.dart';
import 'preview_controller.dart';
import 'profiles_page.dart';
import 'settings_page.dart';
import 'traffic_page.dart';
import 'windows_tray.dart';

const windowTitle = 'Satelite · Flutter';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.setTitle(windowTitle);
    await windowManager.setPreventClose(true);
  }
  runApp(const SateliteApp());
}

class SateliteApp extends StatelessWidget {
  const SateliteApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: windowTitle,
    debugShowCheckedModeBanner: false,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: previewTheme(dark: false),
    home: const _Shell(),
  );
}

enum _Page {
  dashboard('概览', Icons.dashboard_outlined, Icons.dashboard_rounded, 'Ctrl+1'),
  nodes('节点', Icons.hub_outlined, Icons.hub_rounded, 'Ctrl+2'),
  profiles('配置', Icons.folder_outlined, Icons.folder_rounded, 'Ctrl+3'),
  traffic('流量', Icons.bar_chart_outlined, Icons.bar_chart_rounded, 'Ctrl+4'),
  logs('日志', Icons.article_outlined, Icons.article_rounded, 'Ctrl+5'),
  settings('设置', Icons.settings_outlined, Icons.settings_rounded, 'Ctrl+,');

  const _Page(this.label, this.outline, this.filled, this.shortcut);

  final String label;
  final IconData outline;
  final IconData filled;
  final String shortcut;
}

class _Shell extends StatefulWidget {
  const _Shell();

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: '节点搜索');
  final _storage = PageStorageBucket();
  late final PreviewController _preview;
  late final AppLifecycleListener _lifecycle;
  WindowsTray? _tray;
  bool _windowVisible = true;
  _Page _page = _Page.dashboard;
  bool _favorites = false;
  NodeSort _nodeSort = NodeSort.original;
  bool _nodeGrid = false;
  bool _sidebarCollapsed = false;
  String? _settingsSection;
  String? _nativeTitle;
  DashboardAppearance? _renderedAppearance;
  late ThemeData _appearanceTheme;

  ThemeData _themeFor(DashboardAppearance appearance) {
    if (!identical(appearance, _renderedAppearance)) {
      _appearanceTheme = previewTheme(
        dark: appearance.dark,
        accent: appearance.accent,
        glow: appearance.glow,
        frost: appearance.frost,
      );
      _renderedAppearance = appearance;
    }
    return _appearanceTheme;
  }

  @override
  void initState() {
    super.initState();
    _preview = PreviewController(_showNotice);
    _preview.addListener(_syncWindowTitle);
    _lifecycle = AppLifecycleListener(
      onStateChange: _updateVisibility,
      onExitRequested: _handleExitRequest,
    );
    if (Platform.isWindows) {
      _tray = WindowsTray(_preview, windowTitle, _onWindowVisibility, _showNotice)
        ..start();
    }
    _updateVisibility(WidgetsBinding.instance.lifecycleState);
    unawaited(_launch());
  }

  Future<void> _launch() async {
    await _preview.connect();
    if (!mounted || !_preview.ready) return;
    if (_preview.settings['silent_start'] == true) await _tray?.hideAtStartup();
    if (mounted && _preview.settings['auto_start_proxy'] == true) {
      await _preview.setProxyRunning(true);
    }
  }

  void _updateVisibility(AppLifecycleState? state) {
    _preview.setVisible(
      _windowVisible &&
          (state == null ||
              state == AppLifecycleState.detached ||
              state == AppLifecycleState.resumed ||
              state == AppLifecycleState.inactive),
    );
  }

  void _onWindowVisibility(bool visible) {
    if (!mounted || _windowVisible == visible) return;
    setState(() => _windowVisible = visible);
    _updateVisibility(WidgetsBinding.instance.lifecycleState);
  }

  Future<AppExitResponse> _handleExitRequest() async {
    final tray = _tray;
    if (tray != null) {
      await tray.requestWindowClose();
      return AppExitResponse.cancel;
    }
    if (await _preview.shutdown()) return AppExitResponse.exit;
    _showNotice(shutdownError);
    return AppExitResponse.cancel;
  }

  void _syncWindowTitle() {
    if (!Platform.isWindows) return;
    final count = _preview.nodes?.length;
    final title = _preview.ready && count != null
        ? '$windowTitle · ${_page.label} · $count'
        : windowTitle;
    if (_nativeTitle == title) return;
    _nativeTitle = title;
    unawaited(windowManager.setTitle(title));
  }

  void _showNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _navigate(_Page page, {String? settingsSection}) {
    if (_page == page) return;
    _searchFocus.unfocus();
    setState(() {
      _page = page;
      _settingsSection = settingsSection;
    });
    _preview.setDashboardVisible(page == _Page.dashboard);
    _syncWindowTitle();
  }

  void _focusSearch() {
    _navigate(_Page.nodes);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _page == _Page.nodes) _searchFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _tray?.dispose();
    _preview.removeListener(_syncWindowTitle);
    _preview.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.digit1, control: true):
            () => _navigate(_Page.dashboard),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true):
            () => _navigate(_Page.nodes),
        const SingleActivator(LogicalKeyboardKey.digit3, control: true):
            () => _navigate(_Page.profiles),
        const SingleActivator(LogicalKeyboardKey.digit4, control: true):
            () => _navigate(_Page.traffic),
        const SingleActivator(LogicalKeyboardKey.digit5, control: true):
            () => _navigate(_Page.logs),
        const SingleActivator(LogicalKeyboardKey.comma, control: true):
            () => _navigate(_Page.settings),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): _focusSearch,
        if (_tray case final tray?)
          const SingleActivator(LogicalKeyboardKey.keyQ, control: true):
              () => unawaited(tray.exit()),
      },
      child: Focus(
        autofocus: true,
        child: ListenableBuilder(
          listenable: _preview,
          builder: (context, _) {
            final appearance = _preview.appearance;
            return Theme(
              data: _themeFor(appearance),
              child: Scaffold(
                body: !_windowVisible && _preview.settings['unload_ui_on_tray'] == true
                    ? const SizedBox.shrink()
                    : LayoutBuilder(builder: _buildLayout),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLayout(BuildContext context, BoxConstraints constraints) {
    final media = MediaQuery.of(context);
    final compact = constraints.maxWidth < 860 || media.textScaler.scale(1) > 1.25;
    final reduced = _preview.appearance.motion.reduce(media.disableAnimations);
    final motion = reduced ? Duration.zero : const Duration(milliseconds: 200);
    final content = _buildContent(context, compact, motion);
    final shell = constraints.maxWidth < 560
        ? Column(children: [
            Expanded(child: content),
            _Navigation(page: _page, onSelect: _navigate, motion: motion, compact: true, horizontal: true),
          ])
        : Row(children: [
            _Sidebar(
              compact: compact || _sidebarCollapsed, page: _page, onSelect: _navigate, motion: motion,
              controller: _preview,
              toggleCollapse: compact ? null : () => setState(() => _sidebarCollapsed = !_sidebarCollapsed),
            ),
            Expanded(child: content),
          ]);
    return TickerMode(
      enabled: _windowVisible,
      child: MediaQuery(
        data: media.copyWith(disableAnimations: reduced),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(0.73, -1.1),
              radius: 1.4,
              colors: [context.colors.surfaceTint.withValues(alpha: 0.13), Colors.transparent],
            ),
          ),
          child: shell,
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext themedContext, bool compact, Duration motion) {
    final page = switch (_page) {
      _Page.dashboard => DashboardPage(
        controller: _preview,
        openNodes: () => _navigate(_Page.nodes),
        openProfiles: () => _navigate(_Page.profiles),
        openTraffic: () => _navigate(_Page.traffic),
        openCoreSettings: () => _navigate(_Page.settings, settingsSection: 'core'),
        openPorts: () => _navigate(_Page.settings, settingsSection: 'ports'),
      ),
      _Page.nodes => NodesPage(
        controller: _preview,
        search: _search,
        searchFocus: _searchFocus,
        favoritesOnly: _favorites,
        onFavoritesChanged: (value) => setState(() => _favorites = value),
        sort: _nodeSort,
        onSort: (value) => setState(() => _nodeSort = value),
        grid: _nodeGrid,
        onGrid: (value) => setState(() => _nodeGrid = value),
        onTestNodes: _preview.testNodes,
        onCopyNodes: _preview.copyNodes,
        onDeleteNodes: _preview.deleteNodes,
        onReorderNodes: _preview.reorderNodes,
      ),
      _Page.settings => SettingsPage(controller: _preview, initialSection: _settingsSection),
      _Page.logs => LogsPage(
        key: ValueKey(_preview.backendGeneration),
        request: _preview.requestPage,
        visible: _windowVisible,
      ),
      _Page.profiles => ProfilesPage(
        key: ValueKey(_preview.backendGeneration),
        request: (method, params) => _preview.requestPage(method.wireName, params),
        available: _preview.ready,
        allowChanges: _preview.canAct,
        configApplyStatus: _preview.configApplyStatus,
        onPickFile: () async => (await openFile(acceptedTypeGroups: const [
          XTypeGroup(label: '配置文件', extensions: ['yaml', 'yml', 'json', 'txt']),
          XTypeGroup(label: '所有文件'),
        ]))?.path,
      ),
      _Page.traffic => TrafficPage(
        key: ValueKey(_preview.backendGeneration),
        request: _preview.requestPage,
        visible: _windowVisible,
      ),
    };
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1440),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 16 : 28, compact ? 17 : 24, compact ? 16 : 28, 0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 8,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      _page.label,
                      style: const TextStyle(
                        fontSize: 29,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (_page == _Page.nodes)
                    Tooltip(
                      message: _preview.status.value?.running == true
                          ? '请先停止代理，再导入节点'
                          : '从文本导入节点',
                      child: FilledButton.tonalIcon(
                        onPressed: _preview.canImport
                            ? () => showImportDialog(context, _preview)
                            : null,
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('导入节点'),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              if (_preview.connectionError case final message?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Panel(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline, color: themedContext.colors.error, size: 20),
                        const SizedBox(width: 8),
                        Expanded(child: Text(message)),
                        TextButton(
                          onPressed: _preview.canConnect ? _preview.connect : null,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_preview.exiting)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Semantics(
                    liveRegion: true,
                    child: const Text('正在等待后端完成退出清理…'),
                  ),
                ),
              Expanded(
                child: PageStorage(
                  bucket: _storage,
                  child: TweenAnimationBuilder<double>(
                    key: ValueKey(_page),
                    tween: Tween(begin: motion == Duration.zero ? 1.0 : 0.0, end: 1.0),
                    duration: motion,
                    curve: Curves.easeOutCubic,
                    builder: (context, progress, child) => Transform.translate(
                      offset: Offset(0, (1 - progress) * 5),
                      child: Opacity(opacity: progress, child: child),
                    ),
                    child: page,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.compact,
    required this.page,
    required this.onSelect,
    required this.motion,
    required this.controller,
    this.toggleCollapse,
  });

  final bool compact;
  final _Page page;
  final ValueChanged<_Page> onSelect;
  final Duration motion;
  final PreviewController controller;
  final VoidCallback? toggleCollapse;

  @override
  Widget build(BuildContext context) {
    final connected = controller.ready;
    final label = connected
        ? '后端已连接'
        : controller.connectionError != null ? '后端未连接' : '正在连接后端';
    return AnimatedContainer(
      duration: motion,
      curve: Curves.easeOutCubic,
      width: compact ? 72 : 213,
      decoration: BoxDecoration(
        color: context.colors.surfaceContainerLow,
        border: Border(right: BorderSide(color: context.colors.outline)),
      ),
      padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 23),
          Padding(
            padding: EdgeInsets.only(left: compact ? 0 : 8),
            child: Row(
              mainAxisAlignment: compact ? MainAxisAlignment.center : MainAxisAlignment.start,
              children: [
                const _BrandMark(),
                if (!compact) ...[
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Satelite',
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 25),
          Expanded(
            child: ListView(
              primary: false,
              padding: EdgeInsets.zero,
              children: [
                _Navigation(page: page, onSelect: onSelect, motion: motion, compact: compact),
              ],
            ),
          ),
          if (toggleCollapse != null)
            Align(
              alignment: compact ? Alignment.center : Alignment.centerLeft,
              child: IconButton(
                onPressed: toggleCollapse,
                tooltip: compact ? '展开侧栏' : '折叠侧栏',
                icon: Icon(compact ? Icons.keyboard_double_arrow_right_rounded
                    : Icons.keyboard_double_arrow_left_rounded),
              ),
            ),
          Divider(color: context.colors.outline),
          Padding(
            padding: EdgeInsets.fromLTRB(compact ? 0 : 8, 8, 0, 14),
            child: Tooltip(
              message: label,
              child: Row(
                mainAxisAlignment: compact ? MainAxisAlignment.center : MainAxisAlignment.start,
                children: [
                  Icon(
                    connected ? Icons.link_rounded : Icons.link_off_rounded,
                    size: 18,
                    color: connected ? context.colors.tertiary : context.colors.onSurfaceVariant,
                    semanticLabel: compact ? label : null,
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 9),
                    Flexible(child: Text(label, style: TextStyle(color: context.colors.onSurfaceVariant))),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _BrandMark extends StatelessWidget {
  const _BrandMark();

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [mint, Color(0xFF8EB8FA)],
      ),
    ),
    child: SizedBox.square(
      dimension: 37,
      child: Icon(Icons.satellite_alt_rounded, color: Color(0xFF142432), size: 23),
    ),
  );
}

class _Navigation extends StatelessWidget {
  const _Navigation({
    required this.page,
    required this.onSelect,
    required this.motion,
    this.compact = false,
    this.horizontal = false,
  });

  final _Page page;
  final ValueChanged<_Page> onSelect;
  final Duration motion;
  final bool compact;
  final bool horizontal;

  @override
  Widget build(BuildContext context) {
    final entries = [
      for (final item in _Page.values)
        _NavButton(
          item: item,
          selected: page == item,
          compact: compact,
          centered: horizontal,
          onPressed: () => onSelect(item),
        ),
    ];
    final position = 2 * page.index / (entries.length - 1) - 1;
    final slider = AnimatedAlign(
      alignment: horizontal ? Alignment(position, 0) : Alignment(0, position),
      duration: motion,
      curve: Curves.easeOutCubic,
      child: FractionallySizedBox(
        widthFactor: horizontal ? 1 / entries.length : 1,
        child: Container(
          height: horizontal ? 49 : 48,
          decoration: BoxDecoration(
            color: Color.alphaBlend(
              context.colors.primary.withValues(alpha: 0.14), context.colors.surfaceContainerLow,
            ),
            border: Border.all(color: context.colors.primary.withValues(alpha: 0.34)),
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
    );
    return Container(
      color: horizontal ? context.colors.surfaceContainerLow : null,
      padding: horizontal ? const EdgeInsets.all(6) : EdgeInsets.zero,
      child: Stack(
        children: [
          Positioned.fill(child: IgnorePointer(child: slider)),
          if (horizontal)
            Row(children: [for (final button in entries) Expanded(child: button)])
          else
            Column(children: [
              for (final (index, entry) in entries.indexed) ...[
                if (index != 0) const SizedBox(height: 6),
                entry,
              ],
            ]),
        ],
      ),
    );
  }
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.item,
    required this.selected,
    required this.compact,
    required this.centered,
    required this.onPressed,
  });

  final _Page item;
  final bool selected;
  final bool compact;
  final bool centered;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final color = selected ? context.colors.primary : context.colors.onSurfaceVariant;
    return Semantics(
      button: true,
      selected: selected,
      label: item.label,
      onTap: onPressed,
      child: Tooltip(
        excludeFromSemantics: true,
        message: '${item.label} (${item.shortcut})',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onPressed,
            excludeFromSemantics: true,
            borderRadius: BorderRadius.circular(12),
            focusColor: context.colors.primary.withValues(alpha: 0.18),
            hoverColor: context.colors.onSurface.withValues(alpha: 0.055),
            child: SizedBox(
              height: centered ? 49 : 48,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 12),
                child: ExcludeSemantics(
                  child: Row(
                    mainAxisAlignment: compact || centered
                        ? MainAxisAlignment.center : MainAxisAlignment.start,
                    children: [
                      Icon(selected ? item.filled : item.outline, color: color, size: 22),
                      if (!compact) ...[
                        const SizedBox(width: 11),
                        Flexible(
                          child: Text(
                            item.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: color,
                              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
