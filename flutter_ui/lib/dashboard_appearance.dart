import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'dashboard_visual.dart';

enum UiMotion {
  standard('标准'),
  system('跟随系统'),
  reduced('减少');

  const UiMotion(this.label);
  final String label;

  bool reduce(bool systemPreference) =>
      this == reduced || (this == system && systemPreference);
}

class DashboardAppearance {
  const DashboardAppearance({
    this.heroStyle = DashboardVisualStyle.particle,
    this.motion = UiMotion.standard,
  });

  factory DashboardAppearance.fromJson(Object? data) {
    final json = responseObject(data);
    return DashboardAppearance(
      heroStyle: switch (json['hero_style']) {
        'classic' => DashboardVisualStyle.classic,
        'smiley' => DashboardVisualStyle.smiley,
        _ => DashboardVisualStyle.particle,
      },
      motion: switch (json['ui_motion']) {
        'system' => UiMotion.system,
        'reduced' => UiMotion.reduced,
        _ => UiMotion.standard,
      },
    );
  }

  final DashboardVisualStyle heroStyle;
  final UiMotion motion;
}

class DashboardAppearancePage extends StatelessWidget {
  const DashboardAppearancePage({
    super.key,
    required this.appearance,
    required this.enabled,
    required this.onStyle,
    required this.onMotion,
  });

  final DashboardAppearance appearance;
  final bool enabled;
  final ValueChanged<DashboardVisualStyle> onStyle;
  final ValueChanged<UiMotion> onMotion;

  @override
  Widget build(BuildContext context) => ListView(
    children: [
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelLabel('界面动效', Icons.animation_rounded),
            const SizedBox(height: 18),
            const Text('首页动效'),
            const SizedBox(height: 7),
            _options(
              values: DashboardVisualStyle.values,
              selection: appearance.heroStyle,
              label: (style) => switch (style) {
                DashboardVisualStyle.particle => '粒子',
                DashboardVisualStyle.classic => '经典',
                DashboardVisualStyle.smiley => '笑脸',
              },
              onChanged: onStyle,
            ),
            const SizedBox(height: 18),
            const Text('界面过渡'),
            const SizedBox(height: 7),
            _options(
              values: UiMotion.values,
              selection: appearance.motion,
              label: (mode) => mode.label,
              onChanged: onMotion,
            ),
          ],
        ),
      ),
    ],
  );

  Widget _options<T extends Enum>({
    required List<T> values,
    required T selection,
    required String Function(T) label,
    required ValueChanged<T> onChanged,
  }) => Wrap(
    spacing: 6,
    runSpacing: 4,
    children: [
      for (final value in values)
        ChoiceChip(
          label: Text(label(value)),
          selected: value == selection,
          onSelected: enabled ? (selected) {
            if (selected) onChanged(value);
          } : null,
        ),
    ],
  );
}
