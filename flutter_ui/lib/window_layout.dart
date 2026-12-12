import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import 'preview_controller.dart';

@immutable
final class SavedWindowBounds {
  const SavedWindowBounds({required this.size, this.position});

  final Size size;
  final Offset? position;

  Map<String, Object?> toJson() => {
    'width': size.width,
    'height': size.height,
    if (position case final pos?) ...{
      'x': pos.dx,
      'y': pos.dy,
    },
  };

  @override
  bool operator ==(Object other) =>
      other is SavedWindowBounds &&
      other.size == size &&
      other.position == position;

  @override
  int get hashCode => Object.hash(size, position);
}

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

  SavedWindowBounds? savedBounds(Map<String, Object?> prefs) {
    final json = prefs[windowKey];
    if (json is! Map) return null;
    final width = json['width'];
    final height = json['height'];
    if (width is! num || height is! num || !width.isFinite || !height.isFinite ||
        width <= 0 || height <= 0) return null;
    final size = clamp(Size(width.roundToDouble(), height.roundToDouble()));
    final rawX = json['x'];
    final rawY = json['y'];
    Offset? position;
    if (rawX is num && rawY is num && rawX.isFinite && rawY.isFinite &&
        rawX >= -32768 && rawX <= 32768 && rawY >= -32768 && rawY <= 32768) {
      position = Offset(rawX.roundToDouble(), rawY.roundToDouble());
    }
    return SavedWindowBounds(size: size, position: position);
  }

  Size? saved(Map<String, Object?> prefs) => savedBounds(prefs)?.size;
}

/// Returns true when the top titlebar strip of a [size] window at [position]
/// overlaps at least one display work area by enough to grab cleanly.
bool titlebarReachable(Offset position, Size size, List<Rect> workAreas) {
  final x = position.dx;
  final y = position.dy;
  final w = size.width;
  final h = size.height;
  if (!x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite ||
      w <= 0 || h <= 0) {
    return false;
  }
  final stripBottom = y + math.min(h, 40.0);
  for (final area in workAreas) {
    if (!area.left.isFinite || !area.top.isFinite ||
        !area.right.isFinite || !area.bottom.isFinite) {
      continue;
    }
    final overlapW = math.min(x + w, area.right) - math.max(x, area.left);
    final overlapH = math.min(stripBottom, area.bottom) - math.max(y, area.top);
    if (overlapW >= 80.0 && overlapH >= 24.0) return true;
  }
  return false;
}

/// Clamps [saved] so it stays within the target monitor's usable work area
/// while respecting [mode]'s minimum size.
Size fitSavedSize(
  DesktopMode mode,
  Size saved,
  List<Rect> workAreas,
  Offset? position,
) {
  final clamped = mode.clamp(saved);
  if (workAreas.isEmpty) return clamped;
  Rect? target;
  if (position != null && position.dx.isFinite && position.dy.isFinite) {
    final probe = Offset(position.dx + clamped.width / 2, position.dy + 20);
    for (final area in workAreas) {
      if (area.contains(probe)) {
        target = area;
        break;
      }
    }
  }
  target ??= workAreas.first;
  final maxW = target.width;
  final maxH = target.height;
  if (!maxW.isFinite || !maxH.isFinite || maxW <= 0 || maxH <= 0) {
    return clamped;
  }
  if (maxW < mode.minimumSize.width || maxH < mode.minimumSize.height) {
    return mode.initialSize;
  }
  return Size(
    math.min(clamped.width, maxW).clamp(mode.minimumSize.width, 8192).toDouble(),
    math.min(clamped.height, maxH).clamp(mode.minimumSize.height, 8192).toDouble(),
  );
}

final class WindowLayout with WindowListener, WidgetsBindingObserver {
  WindowLayout(this._controller, this._mode) {
    if (Platform.isWindows) {
      windowManager.addListener(this);
      WidgetsBinding.instance.addObserver(this);
    }
  }

  final PreviewController _controller;
  final DesktopMode Function() _mode;
  Timer? _saveTimer;
  Future<void> _saveQueue = Future.value();
  DateTime? _suppressUntil;
  bool _applying = false;
  bool _disposed = false;

  bool get _suppressed {
    final until = _suppressUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  Future<List<Rect>> _workAreas() async {
    try {
      final displays = await screenRetriever.getAllDisplays();
      final areas = <Rect>[];
      for (final display in displays) {
        final pos = display.visiblePosition ?? Offset.zero;
        final sz = display.visibleSize ?? display.size;
        if (sz.width > 0 && sz.height > 0) {
          areas.add(Rect.fromLTWH(pos.dx, pos.dy, sz.width, sz.height));
        }
      }
      return areas;
    } on Exception {
      return const [];
    }
  }

  Future<void> apply(DesktopMode mode, {bool startup = false}) async {
    if (!Platform.isWindows || _disposed) return;
    _saveTimer?.cancel();
    _applying = true;
    try {
      await windowManager.setMinimumSize(mode.minimumSize);
      final saved = mode.savedBounds(_controller.uiPreferences);
      if (startup &&
          Platform.environment['GITHUB_ACTIONS'] == 'true' &&
          mode == DesktopMode.pro &&
          saved == null) {
        return;
      }
      if (await windowManager.isMaximized()) await windowManager.unmaximize();
      final areas = await _workAreas();
      final targetSize = saved != null
          ? fitSavedSize(mode, saved.size, areas, saved.position)
          : mode.initialSize;
      await windowManager.setSize(targetSize);
      final savedPos = saved?.position;
      if (savedPos != null && titlebarReachable(savedPos, targetSize, areas)) {
        await windowManager.setPosition(savedPos);
      } else {
        await windowManager.center();
      }
    } finally {
      _suppressUntil = DateTime.now().add(const Duration(milliseconds: 250));
      _applying = false;
    }
  }

  void _scheduleSave() {
    if (_disposed || _applying || _suppressed || !_controller.ready) return;
    _saveTimer?.cancel();
    final mode = _mode();
    _saveTimer = Timer(
      const Duration(milliseconds: 300),
      () => unawaited(_enqueueSave(mode)),
    );
  }

  void _commitNow() {
    if (_disposed || _applying || _suppressed || !_controller.ready) return;
    _saveTimer?.cancel();
    unawaited(_enqueueSave(_mode()));
  }

  @override
  void onWindowResize() => _scheduleSave();

  @override
  void onWindowMove() => _scheduleSave();

  @override
  void didChangeMetrics() => _scheduleSave();

  @override
  void onWindowResized() => _commitNow();

  @override
  void onWindowMoved() => _commitNow();

  @override
  void onWindowUnmaximize() => _commitNow();

  Future<void> _enqueueSave(DesktopMode mode) {
    final next = _saveQueue.then((_) => _save(mode));
    _saveQueue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Flushes any pending resize/move state before hiding, switching modes, or exiting.
  Future<void> flush() async {
    if (!Platform.isWindows || _disposed || _applying || !_controller.ready) {
      return;
    }
    _saveTimer?.cancel();
    try {
      await _enqueueSave(_mode());
    } on Exception {
      // Never block hide-to-tray, mode switch, or exit.
    }
  }

  Future<void> _save(DesktopMode mode) async {
    try {
      if (_disposed || _applying || mode != _mode() || !_controller.ready) return;
      if (!await windowManager.isVisible() ||
          await windowManager.isMaximized() ||
          await windowManager.isMinimized()) {
        return;
      }
      final bounds = await windowManager.getBounds();
      if (!bounds.width.isFinite ||
          !bounds.height.isFinite ||
          !bounds.left.isFinite ||
          !bounds.top.isFinite ||
          bounds.width < 100 ||
          bounds.height < 100) {
        return;
      }
      final next = SavedWindowBounds(
        size: mode.clamp(Size(bounds.width.roundToDouble(), bounds.height.roundToDouble())),
        position: Offset(bounds.left.roundToDouble(), bounds.top.roundToDouble()),
      );
      if (_disposed ||
          _applying ||
          mode != _mode() ||
          !_controller.ready ||
          next == mode.savedBounds(_controller.uiPreferences)) {
        return;
      }
      await _controller.updateUiPreferences({mode.windowKey: next.toJson()});
    } on Exception {
      // A resize may race shutdown or a backend reconnect.
    }
  }

  void dispose() {
    _disposed = true;
    _saveTimer?.cancel();
    if (Platform.isWindows) {
      windowManager.removeListener(this);
      WidgetsBinding.instance.removeObserver(this);
    }
  }
}
