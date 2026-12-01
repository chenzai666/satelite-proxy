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
      DashboardAppearanceSections(
        appearance: appearance,
        enabled: enabled,
        onStyle: onStyle,
        onMotion: onMotion,
        onAppearance: onAppearance,
      ),
    ],
  );
}

class DashboardAppearanceSections extends StatelessWidget {
  const DashboardAppearanceSections({
    super.key,
    required this.appearance,
    required this.enabled,
    required this.onStyle,
    required this.onMotion,
    required this.onAppearance,
    this.english = false,
    this.pureBlack = false,
    this.onPureBlack,
  });

  final DashboardAppearance appearance;
  final bool enabled;
  final bool english;
  final bool pureBlack;
  final ValueChanged<DashboardVisualStyle> onStyle;
  final ValueChanged<UiMotion> onMotion;
  final ValueChanged<Map<String, Object?>> onAppearance;
  final ValueChanged<bool>? onPureBlack;

  String _tr(String zh, String en) => english ? en : zh;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PanelLabel(_tr('界面外观', 'Appearance'), Icons.palette_outlined),
            const SizedBox(height: 15),
            _namedOptions(_tr('主题', 'Theme'),
              {'day': _tr('浅色', 'Light'), 'aerospace': _tr('深色', 'Dark')},
              appearance.dark ? 'aerospace' : 'day', 'theme'),
            if (appearance.dark && onPureBlack != null) ...[
              const SizedBox(height: 6),
              SwitchListTile(
                key: const ValueKey('pure_black'),
                contentPadding: EdgeInsets.zero,
                title: Text(_tr('纯黑深色（OLED）', 'Pure black (OLED)')),
                subtitle: Text(_tr('深色模式下使用纯黑底色，对标 FlClash 观感', 'Use true black surfaces in dark mode')),
                value: pureBlack,
                onChanged: enabled ? onPureBlack : null,
              ),
            ],
            const SizedBox(height: 12),
            _colorOptions(context, _tr('强调色', 'Accent color'), 'accent', appearance.accent),
            const SizedBox(height: 12),
            _colorOptions(context, _tr('背景辉光', 'Background glow'),
              'glow_color', appearance.glow, allowFollow: true),
            const SizedBox(height: 12),
            _choiceOptions(
              title: _tr('控件质感', 'Control finish'),
              values: {false: _tr('轻量', 'Lite'), true: _tr('磨砂', 'Frosted')},
              selection: appearance.frost,
              onChanged: (value) => onAppearance({'glass_frost': value}),
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            PanelLabel(_tr('界面动效', 'Motion'), Icons.animation_rounded),
            const SizedBox(height: 18),
            _choiceOptions(
              title: _tr('首页动效', 'Dashboard animation'),
              values: {
                DashboardVisualStyle.particle: _tr('粒子', 'Particles'),
                DashboardVisualStyle.classic: _tr('经典', 'Classic'),
                DashboardVisualStyle.smiley: _tr('笑脸', 'Smiley'),
              },
              selection: appearance.heroStyle,
              onChanged: onStyle,
            ),
            const SizedBox(height: 18),
            _choiceOptions(
              title: _tr('界面过渡', 'Interface motion'),
              values: {
                UiMotion.standard: _tr(UiMotion.standard.label, 'Standard'),
                UiMotion.system: _tr(UiMotion.system.label, 'Follow system'),
                UiMotion.reduced: _tr(UiMotion.reduced.label, 'Reduced'),
              },
              selection: appearance.motion,
              onChanged: onMotion,
            ),
          ],
        ),
      ),
    ],
  );

  Widget _namedOptions(String title, Map<String, String> options, String value, String field) =>
      _choiceOptions(
        title: title,
        values: options,
        selection: value,
        onChanged: (value) => onAppearance({field: value}),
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
              avatar: CircleAvatar(backgroundColor: appearanceColor(appearance.accent, appearance.dark)),
              label: Text(_tr('跟随强调色', 'Follow accent')),
              selected: value == 'accent',
              onSelected: enabled ? (selected) {
                if (selected) onAppearance({field: 'accent'});
              } : null,
            ),
          for (final option in colorPresets.entries)
            ChoiceChip(
              avatar: CircleAvatar(backgroundColor: appearanceColor(option.key, appearance.dark)),
              label: Text(_tr(option.value.$1, switch (option.key) {
                'green' => 'Mint',
                'blue' => 'Sky',
                'purple' => 'Lavender',
                'pink' => 'Peach',
                'orange' => 'Amber',
                _ => 'Cyan',
              })),
              selected: value == option.key,
              onSelected: enabled ? (selected) {
                if (selected) onAppearance({field: option.key});
              } : null,
            ),
          ActionChip(
            avatar: const Icon(Icons.colorize_rounded, size: 16),
            label: Text(value.startsWith('#') ? value : _tr('自定义', 'Custom')),
            onPressed: enabled ? () => _pickHex(context, field, value) : null,
          ),
        ],
      ),
    ],
  );

  Future<void> _pickHex(BuildContext context, String field, String value) async {
    final effective = value == 'accent' ? appearance.accent : value;
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _HexDialog(
        appearanceColor(effective, appearance.dark),
        english: english,
      ),
    );
    if (context.mounted && picked != null) onAppearance({field: picked});
  }

  Widget _choiceOptions<T>({
    required String title,
    required Map<T, String> values,
    required T selection,
    required ValueChanged<T> onChanged,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(title),
      const SizedBox(height: 6),
      Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          for (final value in values.entries)
            ChoiceChip(
              label: Text(value.value),
              selected: value.key == selection,
              onSelected: enabled ? (selected) {
                if (selected) onChanged(value.key);
              } : null,
            ),
        ],
      ),
    ],
  );
}

class _HexDialog extends StatefulWidget {
  const _HexDialog(this.initial, {required this.english});
  final Color initial;
  final bool english;
  @override
  State<_HexDialog> createState() => _HexDialogState();
}

class _HexDialogState extends State<_HexDialog> {
  late HSVColor _color = HSVColor.fromColor(widget.initial);
  late final TextEditingController _hex = TextEditingController(text: _format(_color));

  String _format(HSVColor value) =>
      '#${(value.toColor().toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
  bool get valid => RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(_hex.text.trim());
  String _tr(String zh, String en) => widget.english ? en : zh;

  void _pick(HSVColor value) => setState(() {
    _color = value;
    _hex.text = _format(value);
  });

  void _submit() {
    if (valid) Navigator.pop(context, _hex.text.trim().toLowerCase());
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(_tr('自定义颜色', 'Custom color')),
    scrollable: true,
    content: SizedBox(
      width: 380,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 30,
            decoration: BoxDecoration(
              color: _color.toColor(),
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          _slider(_tr('色相', 'Hue'), _color.hue, 360, (value) => _pick(_color.withHue(value))),
          _slider(_tr('饱和度', 'Saturation'), _color.saturation, 1, (value) => _pick(_color.withSaturation(value))),
          _slider(_tr('明度', 'Value'), _color.value, 1, (value) => _pick(_color.withValue(value))),
          TextField(
            controller: _hex,
            decoration: InputDecoration(labelText: _tr('十六进制颜色', 'Hex color')),
            onChanged: (text) => setState(() {
              if (valid) _color = HSVColor.fromColor(appearanceColor(text.trim(), false));
            }),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(_tr('取消', 'Cancel'))),
      FilledButton(
        onPressed: valid ? _submit : null,
        child: Text(_tr('应用', 'Apply')),
      ),
    ],
  );

  Widget _slider(String title, double value, double max, ValueChanged<double> onChanged) =>
      Semantics(
        label: title,
        child: Row(
          children: [
            SizedBox(width: 76, child: Text(title)),
            Expanded(child: Slider(value: value, max: max, onChanged: onChanged)),
          ],
        ),
      );
}
