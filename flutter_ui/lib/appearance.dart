import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

import 'ui_motion.dart';

const mint = Color(0xFF72E6D0);

const numeric = [FontFeature.tabularFigures()];

const colorPresets = <String, (String, int, int)>{
  'green': ('薄荷', 0xFF55C89A, 0xFF1F9A72),
  'blue': ('天蓝', 0xFF6BB6E8, 0xFF2E86C8),
  'purple': ('香芋', 0xFFB19CD9, 0xFF8E5BB8),
  'pink': ('蜜桃', 0xFFF4A6B8, 0xFFD65A7E),
  'orange': ('奶橙', 0xFFF5B97A, 0xFFD88A3D),
  'cyan': ('湖蓝', 0xFF7AD7D7, 0xFF2FA9A9),
};

Color appearanceColor(String id, bool dark) {
  if (RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(id)) {
    return Color(0xFF000000 | int.parse(id.substring(1), radix: 16));
  }
  final preset = colorPresets[id] ?? colorPresets['green']!;
  return Color(dark ? preset.$2 : preset.$3);
}

extension PreviewColors on BuildContext {
  ColorScheme get colors => Theme.of(this).colorScheme;
  Color get backdrop => Theme.of(this).scaffoldBackgroundColor;
  Color get warning => colors.brightness == Brightness.dark
      ? const Color(0xFFC6A25F) : const Color(0xFF876114);
  Color get uploadColor => colors.brightness == Brightness.dark
      ? const Color(0xFFD68B58) : const Color(0xFF9C4627);
}

ThemeData previewTheme({
  bool dark = true,
  String accent = 'green',
  String glow = 'accent',
  bool frost = true,
}) {
  final rawAccent = appearanceColor(accent, dark);
  final primary = _readableAccent(rawAccent, dark);
  final tint = appearanceColor(glow == 'accent' ? accent : glow, dark);
  final scheme = (dark ? const ColorScheme.dark() : const ColorScheme.light()).copyWith(
    primary: primary,
    onPrimary: primary.computeLuminance() > 0.37 ? const Color(0xFF10141C) : Colors.white,
    secondary: dark ? const Color(0xFF6BB6E8) : const Color(0xFF346B9C),
    tertiary: dark ? const Color(0xFF55C89A) : const Color(0xFF187854),
    onTertiary: dark ? const Color(0xFF102219) : Colors.white,
    surface: dark ? const Color(0xFF1A1F2A) : const Color(0xFFF8F9FB),
    surfaceContainer: dark ? const Color(0xFF222834) : const Color(0xFFE9ECF2),
    surfaceContainerLow: dark ? const Color(0xFF141822) : const Color(0xFFF5F6F9),
    surfaceTint: tint,
    onSurface: dark ? const Color(0xFFECEDF2) : const Color(0xFF1D232E),
    onSurfaceVariant: dark ? const Color(0xFFACB8C7) : const Color(0xFF535D6D),
    outline: dark ? const Color(0xFF343C4B) : const Color(0xFFCCD3DD),
    error: dark ? const Color(0xFFF2A09B) : const Color(0xFF9A352E),
  );
  final background = dark ? const Color(0xFF11141C) : const Color(0xFFEEF0F4);
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: background,
    cardColor: frost ? Color.alphaBlend(tint.withValues(alpha: 0.045), scheme.surface) : scheme.surface,
    fontFamilyFallback: const ['Segoe UI', 'Microsoft YaHei UI'],
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 450)),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: background,
      hintStyle: TextStyle(color: scheme.onSurfaceVariant),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(13)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: BorderSide(color: scheme.outline),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(44, 44),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(44, 44),
        side: BorderSide(color: scheme.outline),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
  );
}

/// Apply to the professional Navigator theme with the mode resolved at the root.
ThemeData previewMotionTheme(ThemeData theme, {required bool reduced}) => theme.copyWith(
  pageTransitionsTheme: PageTransitionsTheme(
    builders: {
      for (final platform in TargetPlatform.values)
        platform: PreviewPageTransitionsBuilder(reduced: reduced),
    },
  ),
  splashFactory: reduced ? NoSplash.splashFactory : theme.splashFactory,
  filledButtonTheme: FilledButtonThemeData(style: theme.filledButtonTheme.style?.copyWith(
    animationDuration: reduced ? Duration.zero : PreviewMotion.surface,
  )),
  outlinedButtonTheme: OutlinedButtonThemeData(style: theme.outlinedButtonTheme.style?.copyWith(
    animationDuration: reduced ? Duration.zero : PreviewMotion.surface,
  )),
);

Color _readableAccent(Color color, bool dark) {
  final target = dark ? Colors.white : Colors.black;
  final minimum = dark ? 0.38 : 0.0;
  final maximum = dark ? 1.0 : 0.25;
  var result = color;
  for (var step = 0; step < 12; step++) {
    final luma = result.computeLuminance();
    if (luma >= minimum && luma <= maximum) break;
    result = Color.lerp(result, target, 0.10)!;
  }
  return result;
}

class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
  });

  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).cardColor,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: context.colors.outline),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Padding(padding: padding, child: child),
  );
}

class PanelLabel extends StatelessWidget {
  const PanelLabel(this.label, this.icon, {super.key});

  final String label;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Icon(icon, size: 19, color: context.colors.primary),
      const SizedBox(width: 10),
      Flexible(
        child: Text(
          label,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      ),
    ],
  );
}

class Tag extends StatelessWidget {
  const Tag(this.label, {super.key, this.color, this.icon});

  final String label;
  final Color? color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final tone = color ?? context.colors.onSurfaceVariant;
    return Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
    decoration: BoxDecoration(
      color: tone.withValues(alpha: 0.09),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 13, color: tone),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: tone, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
    );
  }
}

class Spinner extends StatelessWidget {
  const Spinner({super.key, this.label});

  final String? label;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 16,
    child: PreviewMotion.reduced(context)
        ? Icon(Icons.hourglass_top_rounded, size: 16, semanticLabel: label)
        : CircularProgressIndicator(strokeWidth: 2, semanticsLabel: label),
  );
}

String byteSize(int? bytes) {
  if (bytes == null) return '—';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = unit == 0 || value >= 100 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

String byteRate(int? bytes) => bytes == null ? '—' : '${byteSize(bytes)}/s';
