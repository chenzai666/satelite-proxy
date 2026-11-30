import 'dart:async';

import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'preview_controller.dart';

const shutdownError = '退出清理未完成。请确认 Windows 授权，检查代理状态后重试退出。';

final class WindowsTray with WindowListener, TrayListener {
  WindowsTray(this._preview, this._title, this._onVisibility, this._notice);

  static const _icon = 'lib/assets/satelite-tray.ico';

  final PreviewController _preview;
  final String _title;
  final void Function(bool visible) _onVisibility;
  final void Function(String message) _notice;

  Future<void>? _initializing;
  Future<void> _windowChange = Future.value();
  bool _hasIcon = false;
  bool _ready = false;
  bool _menuOpen = false;
  bool _exitRequested = false;
  bool _disposed = false;

  void start() {
    windowManager.addListener(this);
    trayManager.addListener(this);
    _initializing = _initialize();
  }

  Future<void> _initialize() async {
    try {
      // Validate the bundled asset before routing the close button to the tray.
      await rootBundle.load(_icon);
      if (_disposed) return;
      await trayManager.setIcon(_icon);
      _hasIcon = true;
      await trayManager.setToolTip('$_title · Ctrl+Q 退出');
      _ready = !_disposed;
    } on Object {
      await _removeIcon();
      if (!_disposed) _notice('托盘初始化失败。关闭按钮会最小化窗口，Ctrl+Q 可退出。');
    }
  }

  @override
  void onWindowClose() => unawaited(requestWindowClose());

  Future<void> requestWindowClose() async {
    await _initializing;
    if (_disposed || _exitRequested) return;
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

  @override
  void onTrayIconMouseDown() => unawaited(_setWindowVisible(true));

  @override
  void onTrayIconRightMouseDown() => unawaited(_openMenu());

  Future<void> _setWindowVisible(bool visible) {
    _windowChange = _windowChange.then((_) async {
      if (_disposed) return;
      if (!visible) _onVisibility(false);
      try {
        if (visible) {
          await windowManager.show();
          _onVisibility(true);
          await windowManager.focus();
        } else {
          await windowManager.hide();
        }
      } on Exception {
        if (!visible) _onVisibility(true);
        _notice(visible ? '无法恢复预览窗口，请重试。' : '无法隐藏预览窗口，请重试。');
      }
    });
    return _windowChange;
  }

  Future<void> _openMenu() async {
    if (!_ready || _disposed || _menuOpen) return;
    _menuOpen = true;
    final running = _preview.status.value?.running;
    try {
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(
          label: '显示窗口',
          onClick: (_) => unawaited(_setWindowVisible(true)),
        ),
        MenuItem(
          label: running == true ? '停止代理' : '启动代理',
          disabled: !_preview.canAct || running == null,
          onClick: (_) {
            if (running != null && _preview.canAct) {
              unawaited(_setProxyRunning(!running));
            }
          },
        ),
        MenuItem.separator(),
        MenuItem(
          label: '退出\tCtrl+Q',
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

  Future<bool> _prepareExit() async {
    if (!await _preview.shutdown()) {
      await _setWindowVisible(true);
      _notice(shutdownError);
      return false;
    }
    await _initializing;
    await _removeIcon();
    return true;
  }

  Future<void> exit() async {
    if (_disposed || _exitRequested) return;
    _exitRequested = true;
    try {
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
    unawaited(_initializing?.whenComplete(_removeIcon));
  }
}
