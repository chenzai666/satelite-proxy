import 'dart:async';

import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'backend.dart';
import 'preview_controller.dart';

const shutdownError = '退出清理未完成。请确认 Windows 授权，检查代理状态后重试退出。';

final class WindowsTray with WindowListener, TrayListener {
  WindowsTray(
    this._preview,
    this._title,
    this._onVisibility,
    this._notice, {
    Future<void> Function()? beforeHideOrExit,
  }) : _beforeHideOrExit = beforeHideOrExit;

  static const _icon = 'lib/assets/satelite-tray.ico';

  final PreviewController _preview;
  final String _title;
  final void Function(bool visible) _onVisibility;
  final void Function(String message) _notice;
  final Future<void> Function()? _beforeHideOrExit;

  Future<void>? _initializing;
  Future<void> _windowChange = Future.value();
  Future<void> _iconChange = Future.value();
  String? _appliedIcon;
  bool _hasIcon = false;
  bool _ready = false;
  bool _menuOpen = false;
  bool _exitRequested = false;
  bool _disposed = false;

  bool get _en => _preview.english;
  String _tr(String zh, String en) => _en ? en : zh;

  void start() {
    windowManager.addListener(this);
    trayManager.addListener(this);
    _preview.addListener(_updateIcon);
    _preview.status.addListener(_updateIcon);
    _initializing = _initialize();
  }

  Future<void> _initialize() async {
    try {
      await rootBundle.load(_icon);
      if (_disposed) return;
      await trayManager.setIcon(_icon);
      _hasIcon = true;
      await trayManager.setToolTip('$_title · Ctrl+Q 退出');
      _ready = !_disposed;
      _updateIcon();
    } on Object {
      await _removeIcon();
      if (!_disposed) _notice('托盘初始化失败。关闭按钮会最小化窗口，Ctrl+Q 可退出。');
    }
  }

  void _updateIcon() {
    if (!_ready || _disposed) return;
    final style = _preview.settings['tray_icon'];
    const styles = {
      'badge', 'mark', 'ghost', 'ghost2', 'buddy', 'danger',
      'danger2', 'faceid', 'saturn', 'saturn_classic',
    };
    final stem = style is String && styles.contains(style)
        ? style.replaceAll('_', '-')
        : 'badge';
    final state = _preview.status.value?.running == true ? 'on' : 'off';
    final icon = 'lib/assets/settings_tray/$stem-$state.ico';
    if (_appliedIcon == icon) return;
    _appliedIcon = icon;
    _iconChange = _iconChange.then((_) async {
      if (!_ready || _disposed || _appliedIcon != icon) return;
      try {
        await trayManager.setIcon(icon);
      } on Object {
        // Keep the installed icon when its replacement could not be loaded.
      }
    });
  }

  @override
  void onWindowClose() => unawaited(requestWindowClose());

  Future<void> requestWindowClose() async {
    await _initializing;
    if (_disposed || _exitRequested) return;
    if (_preview.settings['close_to_tray'] == false) {
      await exit();
      return;
    }
    if (_ready) {
      await _setWindowVisible(false);
      return;
    }
    try {
      await windowManager.minimize();
    } on Exception {
      _notice('无法最小化窗口，可使用 Ctrl+Q 退出。');
    }
  }

  Future<void> hideAtStartup() async {
    await _initializing;
    if (_ready && !_disposed && !_exitRequested) await _setWindowVisible(false);
  }

  Future<void> showWindow() => _setWindowVisible(true);

  @override
  void onTrayIconMouseDown() => unawaited(_setWindowVisible(true));

  @override
  void onTrayIconRightMouseDown() => unawaited(_openMenu());

  Future<void> _setWindowVisible(bool visible) {
    _windowChange = _windowChange.then((_) async {
      if (_disposed) return;
      try {
        if (visible) {
          if (await windowManager.isMinimized()) {
            await windowManager.restore();
          }
          await windowManager.show();
          _onVisibility(true);
          await windowManager.focus();
        } else {
          await _flushLayout();
          // Hide before rebuilding the UI so the window disappears without a
          // dropped frame; the visibility callback then pauses animations.
          await windowManager.hide();
          _onVisibility(false);
        }
      } on Exception {
        _notice(visible ? '无法恢复预览窗口，请重试。' : '无法隐藏预览窗口，请重试。');
      }
    });
    return _windowChange;
  }

  Future<void> _openMenu() async {
    if (!_ready || _disposed || _menuOpen) return;
    _menuOpen = true;
    final status = _preview.status.value;
    final running = status?.running;
    final canAct = _preview.canAct;
    final custom = status?.runtimeProfileId != null;
    final capture = status?.captureMode;
    final outbound = status?.outboundMode;
    final port = custom ? status?.customInboundPort : status?.mixedPort;
    final lowMemory = _preview.settings['unload_ui_on_tray'] == true;
    try {
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(
          label: _tr('显示窗口', 'Show window'),
          onClick: (_) => unawaited(_setWindowVisible(true)),
        ),
        MenuItem(
          label: running == true
              ? _tr('停止代理', 'Stop proxy')
              : _tr('启动代理', 'Start proxy'),
          disabled: !canAct || running == null,
          onClick: (_) {
            if (running != null && _preview.canAct) {
              unawaited(_setProxyRunning(!running));
            }
          },
        ),
        MenuItem(
          label: _tr('重启代理', 'Restart proxy'),
          disabled: !canAct || running != true,
          onClick: (_) => unawaited(_restartProxy()),
        ),
        MenuItem.separator(),
        MenuItem.submenu(
          label: _tr('流量接管', 'Traffic capture'),
          submenu: Menu(items: [
            MenuItem.checkbox(
              label: _tr('关闭', 'Off'),
              checked: capture == CaptureMode.off,
              disabled: !canAct,
              onClick: (_) => unawaited(_setCapture(CaptureMode.off)),
            ),
            MenuItem.checkbox(
              label: _tr('系统代理', 'System proxy'),
              checked: capture == CaptureMode.system,
              disabled: !canAct || (custom && status?.customInboundPort == null),
              onClick: (_) => unawaited(_setCapture(CaptureMode.system)),
            ),
            MenuItem.checkbox(
              label: 'TUN',
              checked: capture == CaptureMode.tun,
              disabled: !canAct || custom,
              onClick: (_) => unawaited(_setCapture(CaptureMode.tun)),
            ),
          ]),
        ),
        MenuItem.submenu(
          label: _tr('路由模式', 'Routing mode'),
          submenu: Menu(items: [
            for (final mode in OutboundMode.values)
              MenuItem.checkbox(
                label: switch (mode) {
                  OutboundMode.rule => _tr('规则', 'Rule'),
                  OutboundMode.global => _tr('全局', 'Global'),
                  OutboundMode.direct => _tr('直连', 'Direct'),
                },
                checked: outbound == mode.name,
                disabled: !canAct || custom,
                onClick: (_) => unawaited(_setOutbound(mode)),
              ),
          ]),
        ),
        MenuItem.separator(),
        MenuItem(
          label: _tr('复制环境变量', 'Copy proxy env'),
          disabled: port == null,
          onClick: (_) {
            if (port != null) unawaited(_copyEnv(port));
          },
        ),
        MenuItem.checkbox(
          label: _tr('低内存模式（托盘释放界面）', 'Low memory mode'),
          checked: lowMemory,
          disabled: !canAct,
          onClick: (_) => unawaited(_toggleLowMemory(!lowMemory)),
        ),
        MenuItem.separator(),
        MenuItem(
          label: _tr('退出\tCtrl+Q', 'Quit\tCtrl+Q'),
          disabled: _preview.exiting,
          onClick: (_) => unawaited(exit()),
        ),
      ]));
      if (_ready && !_disposed) {
        // TrackPopupMenu requires a foreground owner to dismiss on outside clicks.
        // ignore: deprecated_member_use
        await trayManager.popUpContextMenu(bringAppToFront: true);
      }
    } on Exception {
      await _setWindowVisible(true);
      _notice('无法打开托盘菜单，可在窗口中操作。');
    } finally {
      _menuOpen = false;
    }
  }

  Future<void> _setProxyRunning(bool running) async {
    if (!await _preview.setProxyRunning(running) && !_preview.exiting) {
      await _setWindowVisible(true);
    }
  }

  Future<void> _restartProxy() async {
    try {
      await _preview.requestPage('restart_proxy', const {});
    } on Object {
      if (!_preview.exiting) {
        await _setWindowVisible(true);
        _notice(_tr('重启代理失败，请查看内核日志。', 'Restart proxy failed.'));
      }
    }
  }

  Future<void> _setCapture(CaptureMode mode) async {
    if (!await _preview.setCaptureMode(mode) && !_preview.exiting) {
      await _setWindowVisible(true);
    }
  }

  Future<void> _setOutbound(OutboundMode mode) async {
    if (!await _preview.setOutboundMode(mode) && !_preview.exiting) {
      await _setWindowVisible(true);
    }
  }

  Future<void> _copyEnv(int port) async {
    try {
      await Clipboard.setData(
        ClipboardData(text: '\$env:ALL_PROXY = "http://127.0.0.1:$port"'),
      );
      _notice(_tr('代理环境变量命令已复制', 'Proxy environment command copied'));
    } on PlatformException {
      _notice(_tr('无法写入剪贴板', 'Failed to write clipboard'));
    }
  }

  Future<void> _toggleLowMemory(bool enabled) async {
    try {
      await _preview.saveSettings({'unload_ui_on_tray': enabled}, restart: false);
    } on Object {
      if (!_preview.exiting) {
        await _setWindowVisible(true);
        _notice(_tr('无法更新低内存模式设置。', 'Failed to update low memory setting.'));
      }
    }
  }

  Future<bool> _prepareExit() async {
    if (!await _preview.shutdown()) {
      await _setWindowVisible(true);
      _notice(shutdownError);
      return false;
    }
    await _initializing;
    await _iconChange;
    await _removeIcon();
    return true;
  }

  Future<void> _flushLayout() async {
    final hook = _beforeHideOrExit;
    if (hook == null) return;
    try {
      await hook().timeout(const Duration(milliseconds: 800), onTimeout: () {});
    } on Object {
      // Never block hiding to tray or exiting if flushing window bounds fails.
    }
  }

  Future<void> exit() async {
    if (_disposed || _exitRequested) return;
    _exitRequested = true;
    try {
      await _flushLayout();
      // Hide first so quitting feels instant; proxy/core cleanup finishes in
      // the background and the window reappears only if cleanup fails.
      try {
        await windowManager.hide();
      } on Exception {
        // Cleanup still proceeds with a visible window.
      }
      if (await _prepareExit()) await windowManager.destroy();
    } on Exception {
      await _setWindowVisible(true);
      _notice('无法关闭预览窗口，请重试退出。');
    } finally {
      _exitRequested = false;
    }
  }

  Future<void> _removeIcon() async {
    _ready = false;
    if (!_hasIcon) return;
    _hasIcon = false;
    try {
      await trayManager.destroy();
    } on Exception {
      // Windows removes the notification icon when the window is destroyed.
    }
  }

  void dispose() {
    _disposed = true;
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    _preview.removeListener(_updateIcon);
    _preview.status.removeListener(_updateIcon);
    unawaited(_initializing?.whenComplete(() async {
      await _iconChange;
      await _removeIcon();
    }));
  }
}
