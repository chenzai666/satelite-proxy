import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/dashboard_appearance.dart';
import 'package:satelite_flutter/startup_theme.dart';
import 'package:satelite_flutter/window_layout.dart';

void main() {
  test('StartupThemeHint loads aerospace pure-black and simple mode synchronously', () {
    final root = Directory.systemTemp.createTempSync('satelite_startup_theme_');
    try {
      final sep = Platform.pathSeparator;
      final dataDir = Directory('${root.path}${sep}preview-data${sep}data')
        ..createSync(recursive: true);
      File('${dataDir.path}${sep}store.json').writeAsStringSync(jsonEncode({
        'settings': {
          'theme': 'aerospace',
          'accent': 'pink',
          'glow_color': 'cyan',
          'glass_frost': false,
          'hero_style': 'classic',
          'ui_motion': 'reduced',
          'locale': 'en',
        },
      }));
      File('${dataDir.path}${sep}flutter_ui.json').writeAsStringSync(jsonEncode({
        'mode': 'simple',
        'pure_black': true,
      }));

      final exePath = '${root.path}${sep}satelite_flutter.exe';
      final hint = StartupThemeHint.load(executablePath: exePath);
      expect(hint.appearance.dark, isTrue);
      expect(hint.appearance.accent, 'pink');
      expect(hint.appearance.glow, 'cyan');
      expect(hint.appearance.frost, isFalse);
      expect(hint.appearance.motion, UiMotion.reduced);
      expect(hint.pureBlack, isTrue);
      expect(hint.mode, DesktopMode.simple);
      expect(hint.english, isTrue);
      expect(hint.backdropColor, Colors.black);
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  test('StartupThemeHint handles dark non-pure-black, day theme, and corrupt files', () {
    final root = Directory.systemTemp.createTempSync('satelite_startup_variants_');
    try {
      final sep = Platform.pathSeparator;
      final envDir = Directory('${root.path}${sep}custom-data');
      final dataDir = Directory('${envDir.path}${sep}data')..createSync(recursive: true);
      final exePath = '${root.path}${sep}satelite_flutter.exe';

      File('${dataDir.path}${sep}store.json').writeAsStringSync(jsonEncode({
        'settings': {'theme': 'aerospace'},
      }));
      File('${dataDir.path}${sep}flutter_ui.json').writeAsStringSync(jsonEncode({
        'mode': 'pro',
        'pure_black': false,
      }));
      final dark = StartupThemeHint.load(envDataDir: envDir.path, executablePath: exePath);
      expect(dark.appearance.dark, isTrue);
      expect(dark.pureBlack, isFalse);
      expect(dark.backdropColor.computeLuminance(), lessThan(0.05));

      File('${dataDir.path}${sep}store.json').writeAsStringSync(jsonEncode({
        'settings': {'theme': 'day'},
      }));
      final day = StartupThemeHint.load(envDataDir: envDir.path, executablePath: exePath);
      expect(day.appearance.dark, isFalse);
      expect(day.backdropColor.computeLuminance(), greaterThan(0.5));

      File('${dataDir.path}${sep}store.json').writeAsStringSync('{not-valid-json');
      File('${dataDir.path}${sep}flutter_ui.json').writeAsStringSync('{bad');
      final fallback = StartupThemeHint.load(envDataDir: envDir.path, executablePath: exePath);
      expect(fallback.appearance.dark, isFalse);
      expect(fallback.pureBlack, isFalse);
      expect(fallback.mode, DesktopMode.pro);
    } finally {
      root.deleteSync(recursive: true);
    }
  });
}
