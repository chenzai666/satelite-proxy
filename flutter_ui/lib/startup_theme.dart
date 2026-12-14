import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'dashboard_appearance.dart';
import 'window_layout.dart';

const _maxStoreBytes = 8 * 1024 * 1024;
const _maxUiPrefsBytes = 64 * 1024;

@immutable
final class StartupThemeHint {
  const StartupThemeHint({
    this.appearance = const DashboardAppearance(),
    this.pureBlack = false,
    this.mode = DesktopMode.pro,
    this.english = false,
  });

  final DashboardAppearance appearance;
  final bool pureBlack;
  final DesktopMode mode;
  final bool english;

  Color get backdropColor => previewTheme(
        dark: appearance.dark,
        accent: appearance.accent,
        glow: appearance.glow,
        frost: appearance.frost,
        pureBlack: pureBlack,
      ).scaffoldBackgroundColor;

  static StartupThemeHint load({
    String? envDataDir,
    required String executablePath,
  }) {
    try {
      final trimmed = envDataDir?.trim();
      final Directory dataRoot;
      if (trimmed != null && trimmed.isNotEmpty) {
        dataRoot = Directory(trimmed);
      } else {
        final exeDir = File(executablePath).parent.path;
        dataRoot = Directory('$exeDir${Platform.pathSeparator}preview-data');
      }
      if (!dataRoot.existsSync()) return const StartupThemeHint();
      final sep = Platform.pathSeparator;
      final storeJson = _readJsonMap(
        File('${dataRoot.path}${sep}data${sep}store.json'),
        _maxStoreBytes,
      );
      final uiPrefs = _readJsonMap(
        File('${dataRoot.path}${sep}data${sep}flutter_ui.json'),
        _maxUiPrefsBytes,
      );
      final rawSettings = storeJson?['settings'];
      final settings = rawSettings is Map<String, Object?>
          ? rawSettings
          : rawSettings is Map
              ? Map<String, Object?>.from(rawSettings)
              : null;
      final appearance = settings == null
          ? const DashboardAppearance()
          : DashboardAppearance.fromJson(settings);
      final english = settings?['locale'] == 'en';
      final pureBlack = uiPrefs?['pure_black'] == true;
      final mode = uiPrefs == null ? DesktopMode.pro : DesktopMode.read(uiPrefs);
      return StartupThemeHint(
        appearance: appearance,
        pureBlack: pureBlack,
        mode: mode,
        english: english,
      );
    } on Object {
      return const StartupThemeHint();
    }
  }

  static Map<String, Object?>? _readJsonMap(File file, int maxBytes) {
    try {
      if (!file.existsSync()) return null;
      if (file.lengthSync() > maxBytes) return null;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map<String, Object?>) return decoded;
      if (decoded is Map) return Map<String, Object?>.from(decoded);
      return null;
    } on Object {
      return null;
    }
  }
}
