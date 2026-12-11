import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

import 'ui_motion.dart';

const mint = Color(0xFF55C89A);

const numeric = [FontFeature.tabularFigures()];

const colorPresets = <String, (String, int, int)>{
  'green': ('薄荷', 0xFF4CC392, 0xFF1F9A72),
  'blue': ('天蓝', 0xFF66B2F0, 0xFF2B78C5),
  'purple': ('香芋', 0xFFA98EE8, 0xFF7B52B8),
  'pink': ('蜜桃', 0xFFF098B0, 0xFFCC4D75),
  'orange': ('奶橙', 0xFFF2AF68, 0xFFD07B2D),
  'cyan': ('湖蓝', 0xFF56C9CC, 0xFF1F969A),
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
  bool get isDark => colors.brightness == Brightness.dark;
  Color get hairline => colors.outlineVariant.withValues(
        alpha: isDark ? 0.42 : 0.62,
      );
  Color get success => isDark ? const Color(0xFF6BE88E) : const Color(0xFF15803D);
  Color get warning => isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
  Color get uploadColor => isDark ? const Color(0xFFE89B6C) : const Color(0xFFC0562B);
  Color get downloadColor => isDark ? const Color(0xFF6DB7F2) : const Color(0xFF2574BD);

  Color get qualityGoodBg => isDark ? const Color(0xFF0A5420) : const Color(0xFFDCFCE7);
  Color get qualityGoodFg => isDark ? const Color(0xFF78F096) : const Color(0xFF15803D);
  Color get qualityWarnBg => isDark ? const Color(0xFF54390C) : const Color(0xFFFEF3C7);
  Color get qualityWarnFg => isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
  Color get qualityRiskBg => isDark ? const Color(0xFF63171F) : const Color(0xFFFEE2E2);
  Color get qualityRiskFg => isDark ? const Color(0xFFFCA5A5) : const Color(0xFFDC2626);
  Color get neutralPillBg => isDark ? colors.surfaceContainerHigh : colors.surfaceContainer;
  Color get neutralPillFg => colors.onSurface.withValues(alpha: 0.84);
}

/// FlClash-inspired Material 3 tonal theme with dynamic seed color, refined
/// borderless dark tonal surfaces, optional OLED pure-black mode, and pill controls.
ThemeData previewTheme({
  bool dark = true,
  String accent = 'green',
  String glow = 'accent',
  bool frost = true,
  bool pureBlack = false,
}) {
  final seed = appearanceColor(accent, dark);
  final tint = appearanceColor(glow == 'accent' ? accent : glow, dark);
  final brightness = dark ? Brightness.dark : Brightness.light;
  var scheme = ColorScheme.fromSeed(
    seedColor: seed,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.tonalSpot,
  );

  Color harmonize(int baseHex, double alpha) =>
      Color.alphaBlend(seed.withValues(alpha: alpha), Color(baseHex));

  // Refine desktop neutral containers with warm/seed-harmonized obsidian surfaces.
  if (dark && pureBlack) {
    scheme = scheme.copyWith(
      surface: Colors.black,
      surfaceContainerLowest: Colors.black,
      surfaceContainerLow: const Color(0xFF0E0D0E),
      surfaceContainer: const Color(0xFF171516),
      surfaceContainerHigh: const Color(0xFF211E20),
      surfaceContainerHighest: const Color(0xFF2B2729),
      surfaceTint: tint,
      tertiary: const Color(0xFF6BE88E),
      onTertiary: const Color(0xFF062912),
      outline: const Color(0xFF332E31),
      outlineVariant: const Color(0xFF231F21),
    );
  } else if (dark) {
    scheme = scheme.copyWith(
      surface: harmonize(0xFF111011, 0.02),
      surfaceContainerLowest: const Color(0xFF0B0A0B),
      surfaceContainerLow: harmonize(0xFF1B191A, 0.035),
      surfaceContainer: harmonize(0xFF242022, 0.04),
      surfaceContainerHigh: harmonize(0xFF2D282A, 0.045),
      surfaceContainerHighest: harmonize(0xFF363033, 0.05),
      surfaceTint: tint,
      tertiary: const Color(0xFF6BE88E),
      onTertiary: const Color(0xFF062912),
      outline: const Color(0xFF3D373A),
      outlineVariant: const Color(0xFF2A2527),
    );
  } else {
    scheme = scheme.copyWith(
      surface: const Color(0xFFF4F5F7),
      surfaceContainerLowest: const Color(0xFFFFFFFF),
      surfaceContainerLow: const Color(0xFFFFFFFF),
      surfaceContainer: const Color(0xFFECEEF2),
      surfaceContainerHigh: const Color(0xFFE3E6EC),
      surfaceContainerHighest: const Color(0xFFD9DEE7),
      surfaceTint: tint,
      tertiary: const Color(0xFF15803D),
      onTertiary: Colors.white,
      outline: const Color(0xFFC5CEDB),
      outlineVariant: const Color(0xFFDCE2EC),
    );
  }

  final cardColor = frost
      ? Color.alphaBlend(
          tint.withValues(alpha: dark ? 0.025 : 0.02),
          scheme.surfaceContainerLow,
        )
      : scheme.surfaceContainerLow;
  final hairline = scheme.outlineVariant.withValues(alpha: dark ? 0.45 : 0.72);

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    cardColor: cardColor,
    fontFamilyFallback: const ['Segoe UI Variable', 'Segoe UI', 'Microsoft YaHei UI'],
    visualDensity: VisualDensity.standard,
    dividerTheme: DividerThemeData(color: hairline, thickness: 1, space: 1),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 400),
      decoration: BoxDecoration(
        color: scheme.inverseSurface,
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: TextStyle(color: scheme.onInverseSurface, fontSize: 12),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: dark ? scheme.surfaceContainer : scheme.surfaceContainerLowest,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: dark ? hairline.withValues(alpha: 0.45) : hairline,
        ),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerLowest,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: hairline),
      ),
    ),
    cardTheme: CardThemeData(
      color: cardColor,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: dark ? BorderSide.none : BorderSide(color: hairline),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: dark ? scheme.surfaceContainer : scheme.surfaceContainer.withValues(alpha: 0.7),
      hintStyle: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: dark ? BorderSide.none : BorderSide(color: hairline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: dark ? BorderSide.none : BorderSide(color: hairline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: scheme.primary, width: 1.5),
      ),
    ),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: dark ? BorderSide.none : BorderSide(color: hairline),
      selectedColor: scheme.secondaryContainer,
      backgroundColor: scheme.surfaceContainer,
      labelStyle: TextStyle(color: scheme.onSurface, fontSize: 12.5, fontWeight: FontWeight.w500),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        shape: const WidgetStatePropertyAll(StadiumBorder()),
        side: WidgetStatePropertyAll(dark ? BorderSide.none : BorderSide(color: hairline)),
        visualDensity: VisualDensity.compact,
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        shape: const StadiumBorder(),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        side: BorderSide(color: hairline),
        shape: const StadiumBorder(),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 32),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        shape: const StadiumBorder(),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      radius: const Radius.circular(8),
      thickness: const WidgetStatePropertyAll(6),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        final alpha = states.contains(WidgetState.hovered) ? 0.45 : 0.24;
        return scheme.onSurfaceVariant.withValues(alpha: alpha);
      }),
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
  filledButtonTheme: FilledButtonThemeData(
    style: theme.filledButtonTheme.style?.copyWith(
      animationDuration: reduced ? Duration.zero : PreviewMotion.surface,
    ),
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: theme.outlinedButtonTheme.style?.copyWith(
      animationDuration: reduced ? Duration.zero : PreviewMotion.surface,
    ),
  ),
);

/// Clean FlClash-style tonal container card.
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = 22,
    this.selected = false,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final dark = context.isDark;
    final fill = selected
        ? Color.alphaBlend(
            colors.primary.withValues(alpha: dark ? 0.14 : 0.08),
            Theme.of(context).cardColor,
          )
        : Theme.of(context).cardColor;
    final borderSide = selected
        ? BorderSide(color: colors.primary.withValues(alpha: 0.55), width: 1.3)
        : (dark ? BorderSide.none : BorderSide(color: context.hairline));
    final body = Padding(padding: padding, child: child);
    return Material(
      color: fill,
      shape: RoundedRectangleBorder(
        side: borderSide,
        borderRadius: BorderRadius.circular(radius),
      ),
      clipBehavior: Clip.antiAlias,
      child: onTap == null
          ? body
          : InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(radius),
              child: body,
            ),
    );
  }
}

class PanelLabel extends StatelessWidget {
  const PanelLabel(this.label, this.icon, {super.key, this.trailing});

  final String label;
  final IconData icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: context.colors.secondaryContainer.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon, size: 16, color: context.colors.onSecondaryContainer),
      ),
      const SizedBox(width: 10),
      Expanded(
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
        ),
      ),
      if (trailing != null) trailing!,
    ],
  );
}

class Tag extends StatelessWidget {
  const Tag(this.label, {super.key, this.color, this.background, this.icon});

  final String label;
  final Color? color;
  final Color? background;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final tone = color ?? context.colors.onSurfaceVariant;
    final fill = background ?? tone.withValues(alpha: context.isDark ? 0.16 : 0.12);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 12.5, color: tone),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tone,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                fontFeatures: numeric,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Compact FlClash-style clickable latency badge (`42 ms`, `210 ms`, `TCP 88 ms`, `超时`).
class FlLatencyBadge extends StatelessWidget {
  const FlLatencyBadge({
    super.key,
    required this.milliseconds,
    this.isTcp = false,
    this.hasError = false,
    this.testing = false,
    this.errorHint,
    this.tooltip,
    this.onTap,
  });

  final int? milliseconds;
  final bool isTcp;
  final bool hasError;
  final bool testing;
  final String? errorHint;
  final String? tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    if (testing) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Spinner(label: '正在检测'),
      );
    }
    final (String text, Color fg, Color bg) = switch ((milliseconds, hasError)) {
      (final int ms, false) when ms >= 0 => (
        '${isTcp ? 'TCP ' : ''}$ms ms',
        ms < 150
            ? context.qualityGoodFg
            : ms < 350
                ? context.qualityWarnFg
                : context.qualityRiskFg,
        ms < 150
            ? context.qualityGoodBg
            : ms < 350
                ? context.qualityWarnBg
                : context.qualityRiskBg,
      ),
      (_, true) => (
        errorHint?.isNotEmpty == true ? errorHint! : '超时',
        context.qualityRiskFg,
        context.qualityRiskBg,
      ),
      _ => ('—', colors.onSurfaceVariant, context.neutralPillBg),
    };
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          color: fg,
          fontSize: 11.5,
          fontWeight: FontWeight.w700,
          fontFeatures: numeric,
        ),
      ),
    );
    final widget = onTap == null
        ? pill
        : InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(999),
            child: pill,
          );
    if (tooltip != null && tooltip!.isNotEmpty) {
      return Tooltip(message: tooltip!, child: widget);
    }
    return widget;
  }
}

class Spinner extends StatelessWidget {
  const Spinner({super.key, this.label});

  final String? label;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 15,
    child: PreviewMotion.reduced(context)
        ? Icon(Icons.hourglass_top_rounded, size: 15, semanticLabel: label)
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
