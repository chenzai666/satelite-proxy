import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse, PlatformDispatcher;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:window_manager/window_manager.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard.dart';
import 'dashboard_appearance.dart';
import 'deep_link.dart';
import 'desktop_quick_menu.dart';
import 'l10n.dart';
import 'legacy_migration.dart';
import 'logs.dart';
import 'node_groups.dart';
import 'nodes.dart';
import 'preview_controller.dart';
import 'profiles_page.dart';
import 'proxy_start_failure.dart';
import 'settings_page.dart';
import 'simple_shell.dart';
import 'single_instance.dart';
import 'startup_theme.dart';
import 'traffic_page.dart';
import 'ui_motion.dart';
import 'window_layout.dart';
import 'windows_tray.dart';

const windowTitle = 'Satelite';
const ciWindowTitle = 'Satelite · Flutter';

String formatNativeWindowTitle({
  required bool ciMode,
  required bool ready,
  required String pageLabel,
  required bool simpleMode,
  int? nodeCount,
}) {
  if (!ciMode) return windowTitle;
  return ready && nodeCount != null
      ? '$ciWindowTitle · ${simpleMode ? '简洁模式' : pageLabel} · $nodeCount'
      : ciWindowTitle;
}

final _frontendErrorSink = <void Function(String)>[];

void _forwardFrontendError(String summary) {
  for (final sink in List.of(_frontendErrorSink)) {
    sink(summary);
  }
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Archive uncaught Flutter framework/render errors into Rust app logs.
  final previousFlutterError = FlutterError.onError;
  FlutterError.onError = (details) {
    _forwardFrontendError(
      'FlutterError: ${details.exceptionAsString()}\n${details.stack ?? ''}',
    );
    if (previousFlutterError != null) {
      previousFlutterError(details);
    } else {
      FlutterError.presentError(details);
    }
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    _forwardFrontendError('UncaughtError: $error\n$stack');
    return false;
  };

  var startupHint = const StartupThemeHint();
  if (Platform.isWindows) {
    final isCi = Platform.environment['GITHUB_ACTIONS'] == 'true';
    if (!isCi) {
      if (await SingleInstanceBridge.tryNotifyExisting(args)) {
        exit(0);
      }
    }
    startupHint = StartupThemeHint.load(
      envDataDir: Platform.environment['SATELITE_PREVIEW_DATA_DIR'],
      executablePath: Platform.resolvedExecutable,
    );
    await windowManager.ensureInitialized();
    await windowManager.setTitle(isCi ? ciWindowTitle : windowTitle);
    await windowManager.setPreventClose(true);
    try {
      await windowManager.setBrightness(
        startupHint.appearance.dark ? Brightness.dark : Brightness.light,
      );
      await windowManager.setBackgroundColor(startupHint.backdropColor);
    } on Exception {
      // Older Windows builds or headless runners keep default window styling.
    }
  }

  runApp(SateliteApp(
    initialDeepLink: parseImportDeepLinks(args),
    startupHint: startupHint,
  ));
}

class SateliteApp extends StatefulWidget {
  const SateliteApp({
    super.key,
    this.initialDeepLink,
    this.startupHint = const StartupThemeHint(),
  });

  final ImportPrefill? initialDeepLink;
  final StartupThemeHint startupHint;

  @override
  State<SateliteApp> createState() => _SateliteAppState();
}

class _SateliteAppState extends State<SateliteApp> {
  late UiMotion _motion = widget.startupHint.appearance.motion;
  late bool _english = widget.startupHint.english;

  void _setMotion(UiMotion motion) {
    if (_motion != motion) setState(() => _motion = motion);
  }

  void _setEnglish(bool english) {
    if (_english != english) setState(() => _english = english);
  }

  @override
  Widget build(BuildContext context) {
    final system = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final reduced = _motion.reduce(system);
    return AppLocale(
      english: _english,
      child: MaterialApp(
        title: windowTitle,
        debugShowCheckedModeBanner: false,
        locale: _english ? const Locale('en') : const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: previewTheme(
          dark: widget.startupHint.appearance.dark,
          accent: widget.startupHint.appearance.accent,
          glow: widget.startupHint.appearance.glow,
          frost: widget.startupHint.appearance.frost,
          pureBlack: widget.startupHint.pureBlack,
        ).copyWith(
          pageTransitionsTheme: PageTransitionsTheme(builders: {
            TargetPlatform.windows: PreviewPageTransitionsBuilder(reduced: reduced),
          }),
        ),
        builder: (context, child) => PreviewMotionScope(
          reduced: reduced,
          standard: _motion == UiMotion.standard,
          child: child!,
        ),
        home: _Shell(
          onMotion: _setMotion,
          onEnglish: _setEnglish,
          initialDeepLink: widget.initialDeepLink,
          startupHint: widget.startupHint,
        ),
      ),
    );
  }
}

enum _Page {
  dashboard('概览', 'Overview', Icons.dashboard_outlined, Icons.dashboard_rounded, 'Ctrl+1'),
  nodes('节点', 'Proxies', Icons.hub_outlined, Icons.hub_rounded, 'Ctrl+2'),
  profiles('配置', 'Profiles', Icons.folder_outlined, Icons.folder_rounded, 'Ctrl+3'),
  traffic('流量', 'Traffic', Icons.bar_chart_outlined, Icons.bar_chart_rounded, 'Ctrl+4'),
  logs('日志', 'Logs', Icons.article_outlined, Icons.article_rounded, 'Ctrl+5'),
  settings('设置', 'Settings', Icons.settings_outlined, Icons.settings_rounded, 'Ctrl+,');

  const _Page(this.label, this.enLabel, this.outline, this.filled, this.shortcut);

  final String label;
  final String enLabel;
  final IconData outline;
  final IconData filled;
  final String shortcut;

  String localized(BuildContext context) => context.tr(label, enLabel);
}

class _Shell extends StatefulWidget {
  const _Shell({
    required this.onMotion,
    required this.onEnglish,
    required this.startupHint,
    this.initialDeepLink,
  });

  final ValueChanged<UiMotion> onMotion;
  final ValueChanged<bool> onEnglish;
  final StartupThemeHint startupHint;
  final ImportPrefill? initialDeepLink;

  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: '节点搜索');
  final _storage = PageStorageBucket();
  late final PreviewController _preview;
  late final AppLifecycleListener _lifecycle;
  late final WindowLayout _windowLayout;
  WindowsTray? _tray;
  SingleInstanceBridge? _singleInstance;
  bool _windowVisible = true;
  bool _windowRevealed = !Platform.isWindows;
  Timer? _revealFailsafe;
  late bool? _nativeDark = Platform.isWindows ? widget.startupHint.appearance.dark : null;
  late Color? _nativeBackdrop = Platform.isWindows ? widget.startupHint.backdropColor : null;
  _Page _page = _Page.dashboard;
  bool _favorites = false;
  NodeSort _nodeSort = NodeSort.original;
  bool _nodeGrid = true;
  NodeGroupBy _nodeGroupBy = NodeGroupBy.defaultOrder;
  Set<String> _collapsedGroups = const {};
  String? _lastRuleSetId;
  bool _sidebarCollapsed = false;
  late DesktopMode _mode = widget.startupHint.mode;
  bool _switchingMode = false;
  String? _settingsSection;
  String? _logsSource;
  String? _nativeTitle;
  ImportPrefill? _pendingDeepLink;
  SimpleImportIntent? _pendingSimpleImport;
  DashboardAppearance? _renderedAppearance;
  bool? _renderedPureBlack;
  late ThemeData _appearanceTheme;

  ThemeData _themeFor(DashboardAppearance appearance, bool pureBlack) {
    if (!identical(appearance, _renderedAppearance) || _renderedPureBlack != pureBlack) {
      _appearanceTheme = previewTheme(
        dark: appearance.dark,
        accent: appearance.accent,
        glow: appearance.glow,
        frost: appearance.frost,
        pureBlack: pureBlack,
      );
      _renderedAppearance = appearance;
      _renderedPureBlack = pureBlack;
    }
    return _appearanceTheme;
  }

  void _archiveError(String message) {
    _preview.logFrontendError(message);
  }

  @override
  void initState() {
    super.initState();
    _preview = PreviewController(
      _showNotice,
      onProxyStartFailure: _showProxyStartFailure,
      initialAppearance: widget.startupHint.appearance,
      initialPureBlack: widget.startupHint.pureBlack,
    );
    _frontendErrorSink.add(_archiveError);
    _windowLayout = WindowLayout(_preview, () => _mode);
    _preview.addListener(_syncWindowTitle);
    _preview.addListener(_syncRootPrefs);
    _lifecycle = AppLifecycleListener(
      onStateChange: _updateVisibility,
      onExitRequested: _handleExitRequest,
    );
    if (Platform.isWindows) {
      _tray = WindowsTray(
        _preview,
        windowTitle,
        _onWindowVisibility,
        _showNotice,
        beforeHideOrExit: _windowLayout.flush,
      )..start();
      if (Platform.environment['GITHUB_ACTIONS'] != 'true') {
        unawaited(
          SingleInstanceBridge.start(onWakeup: _handleWakeup).then((bridge) {
            if (mounted) {
              _singleInstance = bridge;
            } else {
              unawaited(bridge?.dispose());
            }
          }),
        );
      }
    }
    if (widget.initialDeepLink case final deep?) {
      _pendingDeepLink = deep;
    }
    _updateVisibility(WidgetsBinding.instance.lifecycleState);
    if (Platform.isWindows) {
      _revealFailsafe = Timer(
        const Duration(seconds: 3),
        () => unawaited(_revealWindow()),
      );
    }
    scheduleMicrotask(() {
      if (mounted) unawaited(_launch());
    });
  }

  Future<void> _revealWindow() async {
    if (_windowRevealed || !mounted) return;
    _windowRevealed = true;
    _revealFailsafe?.cancel();
    _revealFailsafe = null;
    if (!Platform.isWindows) return;
    try {
      await windowManager.show();
      _onWindowVisibility(true);
      await windowManager.focus();
    } on Exception {
      // Fall back to keeping state revealed so UI listeners remain active.
    }
  }

  Future<void> _syncWindowSurface() async {
    if (!Platform.isWindows || !_preview.ready) return;
    final appearance = _preview.appearance;
    final dark = appearance.dark;
    final backdrop = _themeFor(appearance, _preview.pureBlack).scaffoldBackgroundColor;
    if (_nativeDark != dark) {
      _nativeDark = dark;
      try {
        await windowManager.setBrightness(dark ? Brightness.dark : Brightness.light);
      } on Exception {
        // Unsupported Windows builds keep their default titlebar appearance.
      }
    }
    if (_nativeBackdrop != backdrop) {
      _nativeBackdrop = backdrop;
      try {
        await windowManager.setBackgroundColor(backdrop);
      } on Exception {
        // Unsupported platforms keep their default window brush.
      }
    }
  }

  Future<void> _waitForRenderedFrames() async {
    Future<void> waitFrame() => WidgetsBinding.instance.endOfFrame
        .timeout(const Duration(milliseconds: 100), onTimeout: () {});
    await waitFrame();
    await waitFrame();
  }

  void _handleWakeup(ImportPrefill? deepLink) {
    if (!mounted) return;
    if (!_windowRevealed) {
      unawaited(_revealWindow());
    } else if (_tray != null) {
      unawaited(_tray!.showWindow());
    }
    if (deepLink != null) {
      _acceptDeepLink(deepLink);
    }
  }

  void _acceptDeepLink(ImportPrefill link) {
    if (!mounted) return;
    if (_mode == DesktopMode.simple) {
      setState(() {
        _pendingSimpleImport = SimpleImportIntent(url: link.url, name: link.name);
      });
    } else {
      setState(() {
        _pendingDeepLink = link;
        _page = _Page.profiles;
      });
      _preview.setDashboardVisible(false);
      _syncWindowTitle();
    }
  }

  Future<void> _launch() async {
    try {
      if (Platform.isWindows &&
          Platform.environment['GITHUB_ACTIONS'] != 'true' &&
          shouldCheckLegacyMigration(
            envDataDir: Platform.environment['SATELITE_PREVIEW_DATA_DIR'],
            executablePath: Platform.resolvedExecutable,
          )) {
        await _offerMigration();
      }
      if (!mounted) return;
      await _preview.connect();
      if (!mounted || !_preview.ready) return;
      await _restoreLayout();
      if (!mounted) return;
      if (_pendingDeepLink case final pending?) {
        _acceptDeepLink(pending);
      }
      final silentStart = _preview.settings['silent_start'] == true;
      if (silentStart) {
        _windowRevealed = true;
        _revealFailsafe?.cancel();
        _revealFailsafe = null;
        await _tray?.hideAtStartup();
      } else {
        await _waitForRenderedFrames();
        await _revealWindow();
      }
      if (mounted && _preview.settings['auto_start_proxy'] == true) {
        await _preview.setProxyRunning(true, showFailure: !silentStart);
      }
    } finally {
      if (mounted && !_windowRevealed && _preview.settings['silent_start'] != true) {
        await _revealWindow();
      }
    }
  }

  Future<void> _offerMigration() async {
    PreviewBackend? helper;
    try {
      final process = helper = await PreviewBackend.open(migration: true);
      if (!mounted) return;
      await LegacyMigrationDialog.show(
        context,
        request: process.request,
        onBeforeShow: _revealWindow,
      );
    } on Object {
      if (mounted) _showNotice('无法检查旧版迁移状态，将打开当前预览资料。');
    } finally {
      if (helper != null) {
        await helper.close();
        try {
          await helper.waitForExit().timeout(const Duration(seconds: 4));
        } on TimeoutException {
          // The migration helper sees EOF and leaves its staging directory isolated.
        }
      }
    }
  }

  Future<void> _restoreLayout() async {
    final prefs = _preview.uiPreferences;
    final mode = DesktopMode.read(prefs);
    try {
      await _windowLayout.apply(mode, startup: true);
    } on Object {
      if (mounted) _showNotice('无法恢复窗口尺寸');
    }
    if (!mounted) return;
    final rawCollapsed = prefs['pro_collapsed_groups'];
    setState(() {
      _mode = mode;
      _sidebarCollapsed = prefs['pro_sidebar_collapsed'] == true;
      _favorites = prefs['pro_favorites_only'] == true;
      _nodeGrid = prefs['pro_node_grid'] != false;
      _nodeGroupBy = NodeGroupBy.fromWire(prefs['pro_node_group_by']);
      _collapsedGroups = rawCollapsed is List
          ? rawCollapsed.whereType<String>().toSet()
          : const {};
      _lastRuleSetId = textField(prefs['last_rule_set_id']);
      _nodeSort = switch (prefs['pro_node_sort']) {
        'name' => NodeSort.name,
        'latency' => NodeSort.latency,
        _ => NodeSort.original,
      };
    });
    _preview.setDashboardVisible(mode == DesktopMode.pro && _page == _Page.dashboard);
    await _syncWindowSurface();
    _syncWindowTitle();
  }

  Future<void> _saveView(Map<String, Object?> patch) async {
    try {
      await _preview.updateUiPreferences(patch);
    } on Object {
      if (mounted) _showNotice('无法保存界面偏好');
    }
  }

  Future<void> _changeMode(DesktopMode mode) async {
    if (mode == _mode || _switchingMode) return;
    _switchingMode = true;
    try {
      await _windowLayout.flush();
      await _preview.updateUiPreferences({'mode': mode.name});
      try {
        await _windowLayout.apply(mode);
      } on Object {
        if (mounted) _showNotice('无法调整窗口尺寸');
      }
      if (!mounted) return;
      setState(() {
        _mode = mode;
        _page = _Page.dashboard;
        _settingsSection = null;
      });
      _preview.setDashboardVisible(mode == DesktopMode.pro);
      _syncWindowTitle();
    } on Object {
      if (mounted) _showNotice('无法切换界面模式');
    } finally {
      _switchingMode = false;
    }
  }

  Future<String?> _captureQrScreen() async {
    if (!Platform.isWindows) return null;
    try {
      await windowManager.hide();
      await Future<void>.delayed(const Duration(milliseconds: 220));
      final result = await _preview.requestPage('profiles_capture_qr_screen', const {});
      return result as String?;
    } finally {
      await windowManager.show();
      await windowManager.focus();
    }
  }

  Widget _quickMenu() => DesktopQuickMenu(
    controller: _preview,
    mode: _mode,
    onMode: (mode) => unawaited(_changeMode(mode)),
  );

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
    await _windowLayout.flush();
    if (await _preview.shutdown()) return AppExitResponse.exit;
    _showNotice(shutdownError);
    return AppExitResponse.cancel;
  }

  Future<void> _exitForUpdate() async {
    final tray = _tray;
    if (tray != null) {
      await tray.exit();
      return;
    }
    await _windowLayout.flush();
    if (await _preview.shutdown()) {
      await windowManager.destroy();
    } else {
      _showNotice(shutdownError);
    }
  }

  void _syncWindowTitle() {
    if (!Platform.isWindows) return;
    final title = formatNativeWindowTitle(
      ciMode: Platform.environment['GITHUB_ACTIONS'] == 'true',
      ready: _preview.ready,
      pageLabel: _page.label,
      simpleMode: _mode == DesktopMode.simple,
      nodeCount: _preview.nodes?.length,
    );
    if (_nativeTitle == title) return;
    _nativeTitle = title;
    unawaited(windowManager.setTitle(title));
  }

  void _syncRootPrefs() {
    unawaited(_syncWindowSurface());
    final motion = _preview.appearance.motion;
    final english = _preview.english;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_preview.appearance.motion == motion) widget.onMotion(motion);
      if (_preview.english == english) widget.onEnglish(english);
    });
  }

  void _showNotice(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text(message),
        duration: Duration(seconds: action == null ? 4 : 12),
        action: action,
      ));
  }

  void _showProxyStartFailure(ProxyStartFailure failure, String fallback) {
    if (!mounted) return;
    final port = failure.port;
    final message = switch (failure.reason) {
      ProxyStartReason.portInUse when port != null => context.tr(
        '代理启动失败，端口 $port 已被占用。',
        'Proxy could not start. Port $port is already in use.',
      ),
      ProxyStartReason.portInUse => context.tr(
        '代理启动失败，监听端口已被占用。',
        'Proxy could not start because a listening port is already in use.',
      ),
      ProxyStartReason.invalidConfig => context.tr(
        '内核配置检查失败，请核对当前配置。',
        'Core configuration check failed. Review the current configuration.',
      ),
      ProxyStartReason.missingBinary => context.tr(
        '缺少内核可执行文件，请前往设置的「内核」页下载。',
        'Core executable missing. Download it in Settings under Core.',
      ),
      ProxyStartReason.permission => context.tr(
        '内核启动遇到权限问题。若使用 TUN，请检查系统授权。',
        'Permission denied while starting the core. If using TUN, check system authorization.',
      ),
      null => fallback,
    };
    final detail = failure.localDetail;
    _showNotice(
      message,
      action: detail.isEmpty
          ? null
          : SnackBarAction(
              label: context.tr('查看详情', 'View details'),
              onPressed: () => _showProxyStartDetail(detail),
            ),
    );
  }

  void _showProxyStartDetail(String detail) {
    if (!mounted) return;
    unawaited(showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(dialogContext.tr('本地启动详情', 'Local startup details')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(dialogContext.tr(
              '已隐藏含链接或常见凭据格式的行。其余内容可能含本机路径或敏感值，请勿直接分享。',
              'Lines with links or common credential formats are hidden. The remaining text may contain local paths or sensitive values. Review it before sharing.',
            )),
            const SizedBox(height: 12),
            Text(detail),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(dialogContext.tr('关闭', 'Close')),
          ),
        ],
      ),
    ));
  }

  void _navigate(_Page page, {String? settingsSection, String? logsSource}) {
    if (_page == page && settingsSection == null && logsSource == null) return;
    _searchFocus.unfocus();
    setState(() {
      _page = page;
      _settingsSection = settingsSection;
      if (logsSource != null) _logsSource = logsSource;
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
    _revealFailsafe?.cancel();
    _frontendErrorSink.remove(_archiveError);
    unawaited(_singleInstance?.dispose());
    _windowLayout.dispose();
    _lifecycle.dispose();
    _tray?.dispose();
    _preview.removeListener(_syncWindowTitle);
    _preview.removeListener(_syncRootPrefs);
    _preview.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        if (_mode == DesktopMode.pro) ...{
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
        },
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
              data: _themeFor(appearance, _preview.pureBlack),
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
    final reduced = PreviewMotion.reduced(context);
    final motion = PreviewMotion.duration(context, PreviewMotion.selection);
    final content = _mode == DesktopMode.pro ? _buildContent(context, compact, motion) : null;
    final shell = _mode == DesktopMode.simple
        ? SimpleShell(
            controller: _preview,
            visible: _windowVisible,
            quickMenu: _quickMenu(),
            importIntent: _pendingSimpleImport,
            onImportHandled: (intent) {
              if (identical(_pendingSimpleImport, intent)) {
                setState(() => _pendingSimpleImport = null);
              }
            },
            onOpenPro: () => unawaited(_changeMode(DesktopMode.pro)),
          )
        : constraints.maxWidth < 560
            ? Column(children: [
                Expanded(child: content!),
                _Navigation(
                  page: _page,
                  onSelect: _navigate,
                  motion: motion,
                  compact: true,
                  horizontal: true,
                ),
              ])
            : Row(children: [
                _Sidebar(
                  compact: compact || _sidebarCollapsed,
                  page: _page,
                  onSelect: _navigate,
                  motion: motion,
                  controller: _preview,
                  quickMenu: _quickMenu(),
                  toggleCollapse: compact
                      ? null
                      : () {
                          setState(() => _sidebarCollapsed = !_sidebarCollapsed);
                          unawaited(_saveView({'pro_sidebar_collapsed': _sidebarCollapsed}));
                        },
                ),
                Expanded(child: content!),
              ]);
    return TickerMode(
      enabled: _windowVisible,
      child: MediaQuery(
        data: media.copyWith(disableAnimations: reduced),
        child: shell,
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
        onNodeEditorRequest: (method, params) => _preview.requestPage(method.wireName, params),
        onMihomoRequest: _preview.requestPage,
        searchFocus: _searchFocus,
        favoritesOnly: _favorites,
        onFavoritesChanged: (value) {
          setState(() => _favorites = value);
          unawaited(_saveView({'pro_favorites_only': value}));
        },
        sort: _nodeSort,
        onSort: (value) {
          setState(() => _nodeSort = value);
          unawaited(_saveView({
            'pro_node_sort': value == NodeSort.original ? 'default' : value.name,
          }));
        },
        grid: _nodeGrid,
        onGrid: (value) {
          setState(() => _nodeGrid = value);
          unawaited(_saveView({'pro_node_grid': value}));
        },
        groupBy: _nodeGroupBy,
        onGroupBy: (value) {
          setState(() => _nodeGroupBy = value);
          unawaited(_saveView({'pro_node_group_by': value.wire}));
        },
        collapsedGroups: _collapsedGroups,
        onCollapsedGroups: (groups) {
          setState(() => _collapsedGroups = groups);
          unawaited(_saveView({'pro_collapsed_groups': groups.toList(growable: false)}));
        },
        onTestNodes: _preview.testNodes,
        onPingNodes: _preview.pingNodes,
        onCopyNodes: _preview.copyNodes,
        onDeleteNodes: _preview.deleteNodes,
        onReorderNodes: _preview.reorderNodes,
        onAppendClipboard: _preview.appendClipboardNodes,
      ),
      _Page.settings => SettingsPage(
        controller: _preview,
        initialSection: _settingsSection,
        onExitForUpdate: _exitForUpdate,
      ),
      _Page.logs => LogsPage(
        key: ValueKey(_preview.backendGeneration),
        request: _preview.requestPage,
        visible: _windowVisible,
        initialSource: _logsSource,
      ),
      _Page.profiles => ProfilesPage(
        key: ValueKey(_preview.backendGeneration),
        request: (method, params) => _preview.requestPage(method.wireName, params),
        available: _preview.ready,
        allowChanges: _preview.canAct,
        configApplyStatus: _preview.configApplyStatus,
        backgroundSubscriptionRevision: _preview.backgroundSubscriptionRevision,
        importPrefill: _pendingDeepLink,
        onImportPrefillHandled: (prefill) {
          if (identical(_pendingDeepLink, prefill)) {
            setState(() => _pendingDeepLink = null);
          }
        },
        onPickFile: () async => (await openFile(acceptedTypeGroups: const [
          XTypeGroup(label: '配置文件', extensions: ['yaml', 'yml', 'json', 'txt']),
          XTypeGroup(label: '所有文件'),
        ]))?.path,
        onPickQrImage: () async => (await openFile(acceptedTypeGroups: const [
          XTypeGroup(label: '二维码图片', extensions: ['png', 'jpg', 'jpeg', 'webp', 'bmp', 'gif']),
        ]))?.path,
        onCaptureQrScreen: Platform.isWindows ? _captureQrScreen : null,
      ),
      _Page.traffic => TrafficPage(
        key: ValueKey(_preview.backendGeneration),
        request: _preview.requestPage,
        visible: _windowVisible,
        activeCore: _preview.status.value?.coreType ?? _preview.settings['core_type']?.toString(),
        lastRuleSetId: _lastRuleSetId,
        onRememberRuleSet: (id) {
          setState(() => _lastRuleSetId = id);
          unawaited(_saveView({'last_rule_set_id': id}));
        },
        onOpenLogs: (source) => _navigate(_Page.logs, logsSource: source),
      ),
    };
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1440),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 16 : 24,
            compact ? 14 : 18,
            compact ? 16 : 24,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        _page.localized(themedContext),
                        style: const TextStyle(
                          fontSize: 24,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  if (_page == _Page.nodes &&
                      _preview.status.value?.runtimeProfileId == null &&
                      _preview.settings['runtime_source']?.toString().startsWith('singbox:') != true)
                    Tooltip(
                      message: themedContext.tr(
                        '粘贴或导入节点（也可在节点页直接按 Ctrl+V 追加到当前订阅）',
                        'Paste or import nodes (or press Ctrl+V directly to append)',
                      ),
                      child: FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 36),
                          padding: const EdgeInsets.symmetric(horizontal: 13),
                        ),
                        onPressed: _preview.canAct
                            ? () => showImportDialog(themedContext, _preview)
                            : null,
                        icon: const Icon(Icons.add_rounded, size: 17),
                        label: Text(themedContext.tr('导入节点', 'Import')),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              if (_preview.connectionError case final message?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Panel(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                    child: Row(
                      children: [
                        Icon(Icons.error_outline, color: themedContext.colors.error, size: 19),
                        const SizedBox(width: 8),
                        Expanded(child: Text(message)),
                        TextButton(
                          onPressed: _preview.canConnect ? _preview.connect : null,
                          child: Text(themedContext.tr('重试', 'Retry')),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_preview.exiting)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(themedContext.tr('正在等待后端完成退出清理…', 'Waiting for shutdown cleanup…')),
                  ),
                ),
              Expanded(
                child: PageStorage(
                  bucket: _storage,
                  child: PreviewPageTransition(
                    key: ValueKey(_page),
                    animate: motion != Duration.zero,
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
    required this.quickMenu,
    this.toggleCollapse,
  });

  final bool compact;
  final _Page page;
  final ValueChanged<_Page> onSelect;
  final Duration motion;
  final PreviewController controller;
  final Widget quickMenu;
  final VoidCallback? toggleCollapse;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final connected = controller.ready;
    final running = controller.status.value?.running == true;
    final core = controller.status.value?.coreType ?? controller.settings['core_type']?.toString();
    final statusLabel = running
        ? context.tr('代理运行中', 'Proxy running')
        : connected
            ? context.tr('已就绪', 'Ready')
            : controller.connectionError != null
                ? context.tr('后端未连接', 'Disconnected')
                : context.tr('连接中…', 'Connecting…');

    return AnimatedContainer(
      duration: motion,
      curve: Curves.easeOutCubic,
      width: compact ? 72 : 213,
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(
          right: BorderSide(
            color: context.hairline.withValues(alpha: context.isDark ? 0.25 : 0.65),
          ),
        ),
      ),
      padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 23),
          Padding(
            padding: EdgeInsets.only(left: compact ? 0 : 7),
            child: Row(
              mainAxisAlignment: compact ? MainAxisAlignment.center : MainAxisAlignment.start,
              children: [
                const _BrandMark(),
                if (!compact) ...[
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          'Satelite',
                          style: TextStyle(fontSize: 17.5, height: 1.15, fontWeight: FontWeight.w700),
                        ),
                        if (core != null)
                          Text(
                            core == 'singbox' ? 'sing-box' : core,
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.onSurfaceVariant,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                      ],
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
          Wrap(
            alignment: compact ? WrapAlignment.center : WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: controller.appearance.dark
                    ? context.tr('切换浅色主题', 'Switch to light')
                    : context.tr('切换深色主题', 'Switch to dark'),
                onPressed: controller.canAct
                    ? () => unawaited(controller.updateAppearance({
                          'theme': controller.appearance.dark ? 'day' : 'aerospace',
                        }))
                    : null,
                icon: Icon(
                  controller.appearance.dark
                      ? Icons.light_mode_outlined
                      : Icons.dark_mode_outlined,
                  size: 19,
                ),
              ),
              quickMenu,
              if (toggleCollapse != null)
                IconButton(
                  onPressed: toggleCollapse,
                  tooltip: compact
                      ? context.tr('展开侧栏', 'Expand sidebar')
                      : context.tr('折叠侧栏', 'Collapse sidebar'),
                  icon: Icon(
                    compact
                        ? Icons.keyboard_double_arrow_right_rounded
                        : Icons.keyboard_double_arrow_left_rounded,
                    size: 19,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Divider(color: context.hairline.withValues(alpha: context.isDark ? 0.28 : 0.65), height: 1),
          Padding(
            padding: EdgeInsets.fromLTRB(compact ? 0 : 7, 10, 0, 14),
            child: Tooltip(
              message: statusLabel,
              child: Row(
                mainAxisAlignment: compact ? MainAxisAlignment.center : MainAxisAlignment.start,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: running
                          ? context.success
                          : connected
                              ? colors.primary
                              : colors.onSurfaceVariant,
                    ),
                  ),
                  if (!compact) ...[
                    const SizedBox(width: 9),
                    Flexible(
                      child: Text(
                        statusLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: colors.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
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
  Widget build(BuildContext context) {
    final colors = context.colors;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(11),
        color: colors.primaryContainer,
      ),
      child: SizedBox.square(
        dimension: 37,
        child: Icon(Icons.satellite_alt_rounded, color: colors.onPrimaryContainer, size: 21),
      ),
    );
  }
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
    final colors = context.colors;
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
            color: colors.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(12),
          ),
          alignment: AlignmentDirectional.centerStart,
          child: horizontal
              ? null
              : Container(
                  width: 3,
                  height: 18,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
        ),
      ),
    );
    return Container(
      color: horizontal ? colors.surfaceContainerLow : null,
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
    final colors = context.colors;
    final color = selected ? colors.onSurface : colors.onSurfaceVariant;
    final label = item.localized(context);
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onPressed,
      child: Tooltip(
        excludeFromSemantics: true,
        message: '$label (${item.shortcut})',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onPressed,
            excludeFromSemantics: true,
            borderRadius: BorderRadius.circular(12),
            focusColor: colors.primary.withValues(alpha: 0.14),
            hoverColor: colors.onSurface.withValues(alpha: 0.045),
            child: SizedBox(
              height: centered ? 49 : 48,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 12),
                child: ExcludeSemantics(
                  child: Row(
                    mainAxisAlignment: compact || centered
                        ? MainAxisAlignment.center
                        : MainAxisAlignment.start,
                    children: [
                      Icon(selected ? item.filled : item.outline, color: color, size: 21),
                      if (!compact) ...[
                        const SizedBox(width: 11),
                        Flexible(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: color,
                              fontSize: 14,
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
