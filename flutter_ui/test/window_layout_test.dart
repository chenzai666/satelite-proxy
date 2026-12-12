import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/window_layout.dart';

void main() {
  test('savedBounds parses legacy size-only and full position prefs cleanly', () {
    final legacy = DesktopMode.pro.savedBounds({
      'pro_window': {'width': 1168.4, 'height': 787.6},
    });
    expect(legacy, const SavedWindowBounds(size: Size(1168, 788)));
    expect(legacy?.toJson(), {'width': 1168.0, 'height': 788.0});

    final full = DesktopMode.simple.savedBounds({
      'simple_window': {'width': 200, 'height': 900, 'x': -319.6, 'y': 42.2},
    });
    expect(
      full,
      const SavedWindowBounds(size: Size(320, 900), position: Offset(-320, 42)),
    );
    expect(full?.toJson(), {
      'width': 320.0,
      'height': 900.0,
      'x': -320.0,
      'y': 42.0,
    });

    final partialPos = DesktopMode.pro.savedBounds({
      'pro_window': {'width': 1000, 'height': 750, 'x': 120},
    });
    expect(partialPos, const SavedWindowBounds(size: Size(1000, 750)));

    expect(
      DesktopMode.pro.savedBounds({
        'pro_window': {'width': 0, 'height': 720},
      }),
      isNull,
    );
  });

  test('titlebarReachable checks multi-monitor work areas against title strip', () {
    const primary = Rect.fromLTWH(0, 0, 1920, 1040);
    const secondaryLeft = Rect.fromLTWH(-1920, 0, 1920, 1080);
    const areas = [primary, secondaryLeft];

    expect(titlebarReachable(const Offset(480, 160), const Size(960, 720), areas), isTrue);
    expect(titlebarReachable(const Offset(-1400, 100), const Size(960, 720), areas), isTrue);

    // Unplugged secondary monitor -> stranded off-screen.
    expect(titlebarReachable(const Offset(-1400, 100), const Size(960, 720), [primary]), isFalse);

    // Only bottom content overlaps primary, titlebar strip is off the top edge.
    expect(titlebarReachable(const Offset(200, -500), const Size(960, 720), [primary]), isFalse);

    // Overlap narrower than 80 logical px is rejected.
    expect(titlebarReachable(const Offset(1870, 100), const Size(960, 720), [primary]), isFalse);
  });

  test('fitSavedSize shrinks oversized window to target display work area without violating minimumSize', () {
    const large = Rect.fromLTWH(0, 0, 2560, 1400);
    const small = Rect.fromLTWH(2560, 0, 1280, 760);

    expect(
      fitSavedSize(DesktopMode.pro, const Size(1400, 900), [large, small], const Offset(100, 80)),
      const Size(1400, 900),
    );
    expect(
      fitSavedSize(DesktopMode.pro, const Size(1400, 900), [large, small], const Offset(2600, 20)),
      const Size(1280, 760),
    );
    expect(
      fitSavedSize(DesktopMode.pro, const Size(1400, 900), [const Rect.fromLTWH(0, 0, 800, 600)], null),
      DesktopMode.pro.initialSize,
    );
  });
}
