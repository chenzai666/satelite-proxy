import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';

const canvas = Color(0xFF10151E);
const sidebar = Color(0xFF151B26);
const surface = Color(0xFF191F2C);
const raised = Color(0xFF232C3C);
const border = Color(0xFF303A4B);
const ink = Color(0xFFF0F4FB);
const muted = Color(0xFFACB8CD);
const mint = Color(0xFF72E6D0);
const violet = Color(0xFFBEAEFF);
const amber = Color(0xFFFFCD8F);
const rose = Color(0xFFFFADB8);

const numeric = [FontFeature.tabularFigures()];

ThemeData previewTheme() {
  const scheme = ColorScheme.dark(
    primary: mint,
    onPrimary: Color(0xFF082A25),
    secondary: violet,
    surface: surface,
    onSurface: ink,
    onSurfaceVariant: muted,
    outline: border,
    error: rose,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: canvas,
    fontFamilyFallback: const ['Segoe UI', 'Microsoft YaHei UI'],
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 450)),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: canvas,
      hintStyle: const TextStyle(color: muted),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(13)),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(13),
        borderSide: const BorderSide(color: border),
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
        side: const BorderSide(color: border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
  );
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
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: surface,
      border: Border.all(color: border),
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
      Icon(icon, size: 19, color: mint),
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
  const Tag(this.label, {super.key, this.color = muted, this.icon});

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.09),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 13, color: color),
          const SizedBox(width: 5),
        ],
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    ),
  );
}

class Spinner extends StatelessWidget {
  const Spinner({super.key, this.label});

  final String? label;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 16,
    child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: label),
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
