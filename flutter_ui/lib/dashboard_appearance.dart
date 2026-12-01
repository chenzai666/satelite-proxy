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
    this.dark = false,
    this.accent = 'green',
    this.glow = 'accent',
    this.frost = true,
    this.heroStyle = DashboardVisualStyle.particle,
    this.motion = UiMotion.standard,
  });

  factory DashboardAppearance.fromJson(Object? data) {
    final json = responseObject(data);
    return DashboardAppearance(
      dark: json['theme'] == 'aerospace',
      accent: textField(json['accent']) ?? 'green',
      glow: textField(json['glow_color']) ?? 'accent',
      frost: json['glass_frost'] != false,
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
  final bool dark;
  final String accent;
  final String glow;
  final bool frost;
}

class DashboardAppearancePage extends StatelessWidget {
  const DashboardAppearancePage({
    super.key,
    required this.appearance,
    required this.enabled,
    required this.onStyle,
    required this.onMotion,
    required this.onAppearance,
  });

  final DashboardAppearance appearance;
  final bool enabled;
  final ValueChanged<DashboardVisualStyle> onStyle;
  final ValueChanged<UiMotion> onMotion;
  final ValueChanged<Map<String, Object?>> onAppearance;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.only(bottom: 16),
    children: [
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const PanelLabel('界面外观', Icons.palette_outlined),
            const SizedBox(height: 15),
            _namedOptions('主题', {'day': '浅色', 'aerospace': '深色'},
              appearance.dark ? 'aerospace' : 'day', 'theme'),
            const SizedBox(height: 12),
            _colorOptions(context, '强调色', 'accent', appearance.accent),
            const SizedBox(height: 12),
            _colorOptions(context, '背景辉光', 'glow_color', appearance.glow, allowFollow: true),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('磨砂质感'),
              value: appearance.frost,
              onChanged: enabled ? (value) => onAppearance({'glass_frost': value}) : null,
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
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

  Widget _namedOptions(String title, Map<String, String> options, String value, String field) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            children: [
              for (final option in options.entries)
                ChoiceChip(
                  label: Text(option.value),
                  selected: option.key == value,
                  onSelected: enabled ? (selected) {
                    if (selected) onAppearance({field: option.key});
                  } : null,
                ),
            ],
          ),
        ],
      );

  Widget _colorOptions(
    BuildContext context, String title, String field, String value, {
    bool allowFollow = false,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title),
      const SizedBox(height: 6),
      Wrap(
        spacing: 5,
        runSpacing: 4,
        children: [
          if (allowFollow)
            ChoiceChip(
              label: const Text('跟随强调色'),
              selected: value == 'accent',
              onSelected: enabled ? (selected) {
                if (selected) onAppearance({field: 'accent'});
              } : null,
            ),
          for (final option in colorPresets.entries)
            ChoiceChip(
              avatar: CircleAvatar(backgroundColor: appearanceColor(option.key, appearance.dark)),
              label: Text(option.value.$1),
              selected: value == option.key,
              onSelected: enabled ? (selected) {
                if (selected) onAppearance({field: option.key});
              } : null,
            ),
          ActionChip(
            avatar: const Icon(Icons.colorize_rounded, size: 16),
            label: Text(value.startsWith('#') ? value : '自定义'),
            onPressed: enabled ? () => _pickHex(context, field, value) : null,
          ),
        ],
      ),
    ],
  );

  Future<void> _pickHex(BuildContext context, String field, String value) async {
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _HexDialog(value.startsWith('#') ? value : ''),
    );
    if (context.mounted && picked != null) onAppearance({field: picked});
  }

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

class _HexDialog extends StatefulWidget {
  const _HexDialog(this.initial);
  final String initial;
  @override
  State<_HexDialog> createState() => _HexDialogState();
}

class _HexDialogState extends State<_HexDialog> {
  late String value = widget.initial;
  bool get valid => RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(value);

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('自定义颜色'),
    content: TextFormField(
      autofocus: true,
      initialValue: value,
      decoration: const InputDecoration(labelText: '十六进制颜色', hintText: '#55C89A'),
      onChanged: (text) => setState(() => value = text.trim()),
      onFieldSubmitted: (_) {
        if (valid) Navigator.pop(context, value.toLowerCase());
      },
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(
        onPressed: valid ? () => Navigator.pop(context, value.toLowerCase()) : null,
        child: const Text('应用'),
      ),
    ],
  );
}
