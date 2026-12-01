import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'preview_controller.dart';

enum DesktopMode {
  pro('完整模式', Size(960, 720), Size(960, 720)),
  simple('简洁模式', Size(420, 720), Size(320, 480));

  const DesktopMode(this.label, this.initialSize, this.minimumSize);

  final String label;
  final Size initialSize;
  final Size minimumSize;

  String get windowKey => '${name}_window';
  static DesktopMode read(Map<String, Object?> prefs) =>
      prefs['mode'] == 'simple' ? simple : pro;

  Size clamp(Size size) => Size(
    size.width.clamp(minimumSize.width, 8192).toDouble(),
    size.height.clamp(minimumSize.height, 8192).toDouble(),
  );

  Size? saved(Map<String, Object?> prefs) {
    final json = prefs[windowKey];
    if (json is! Map) return null;
    final width = json['width'];
    final height = json['height'];
    if (width is! num || height is! num || !width.isFinite || !height.isFinite ||
        width <= 0 || height <= 0) return null;
    return clamp(Size(width.toDouble(), height.toDouble()));
  }
}

final class WindowLayout with WindowListener {
  WindowLayout(this._controller, this._mode) {
    if (Platform.isWindows) windowManager.addListener(this);
  }

  final PreviewController _controller;
  final DesktopMode Function() _mode;
  Timer? _saveTimer;
  bool _applying = false;
  bool _disposed = false;

  Future<void> apply(DesktopMode mode, {bool startup = false}) async {
    if (!Platform.isWindows || _disposed) return;
    _saveTimer?.cancel();
    _applying = true;
    try {
      await windowManager.setMinimumSize(mode.minimumSize);
      final saved = mode.saved(_controller.uiPreferences);
      if (startup && mode == DesktopMode.pro && saved == null) return;
      if (await windowManager.isMaximized()) await windowManager.unmaximize();
      await windowManager.setSize(saved ?? mode.initialSize);
    } finally {
      _applying = false;
    }
  }

  @override
  void onWindowResize() {
    if (_disposed || _applying || !_controller.ready) return;
    _saveTimer?.cancel();
    final mode = _mode();
    _saveTimer = Timer(const Duration(milliseconds: 300), () => unawaited(_save(mode)));
  }

  Future<void> _save(DesktopMode mode) async {
    try {
      if (await windowManager.isMaximized() || await windowManager.isMinimized()) return;
      final size = mode.clamp(await windowManager.getSize());
      if (_disposed || _applying || mode != _mode() || !_controller.ready ||
          size == mode.saved(_controller.uiPreferences)) return;
      await _controller.updateUiPreferences({
        mode.windowKey: {'width': size.width, 'height': size.height},
      });
    } on Exception {
      // A resize may race shutdown or a backend reconnect.
    }
  }

  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    if (Platform.isWindows) windowManager.removeListener(this);
  }
}
