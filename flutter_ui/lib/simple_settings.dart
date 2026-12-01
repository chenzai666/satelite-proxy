import 'package:flutter/material.dart';

import 'appearance.dart';
import 'dashboard_visual.dart';
import 'preview_controller.dart';
import 'simple_support.dart';

class SimpleSettings extends StatefulWidget {
  const SimpleSettings({super.key, required this.controller, required this.onOpenPro});

  final PreviewController controller;
  final VoidCallback onOpenPro;

  @override
  State<SimpleSettings> createState() => _SimpleSettingsState();
}

class _SimpleSettingsState extends State<SimpleSettings> {
  bool _saving = false;

  Future<void> _save(Future<Object?> Function() apply) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await apply();
    } on Object catch (error) {
      if (mounted && TickerMode.of(context)) await showSimpleError(context, error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _saveSetting(String key, Object value) {
    _save(() => widget.controller.saveSettings({key: value}, restart: false));
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final settings = controller.settings;
    final appearance = controller.appearance;
    final enabled = controller.canAct && settings.isNotEmpty && !_saving;
    final language = context.simpleText('语言', 'Language');
    final theme = context.simpleText('主题', 'Theme');
    final hero = context.simpleText('首页动效', 'Home visual');
    final preferences = [
      _setting(
        context, language, context.simpleText('选择应用界面语言', 'Choose the app language.'),
        SimpleSegments<String>(
          value: context.simpleEnglish ? 'en' : 'zh', label: language,
          options: const {'zh': '中文', 'en': 'English'},
          onChanged: enabled ? (value) => _saveSetting('locale', value) : null,
        ),
      ),
      _switch(context, 'launch_at_login', context.simpleText('开机自启', 'Launch at login'),
        context.simpleText('登录系统时自动启动应用', 'Launch the app when you sign in.'), settings['launch_at_login'] == true, enabled),
      _switch(context, 'auto_start_proxy', context.simpleText('启动代理', 'Auto-start proxy'),
        context.simpleText('打开应用后自动启动代理内核', 'Start the proxy core when the app opens.'), settings['auto_start_proxy'] == true, enabled),
      _switch(context, 'close_to_tray', context.simpleText('关闭到托盘', 'Close to tray'),
        context.simpleText('关闭窗口后在系统托盘继续运行', 'Keep running in the system tray when the window closes.'), settings['close_to_tray'] != false, enabled),
    ];
    final looks = [
      _setting(
        context, theme, context.simpleText('选择界面配色', 'Choose the app appearance.'),
        SimpleSegments<String>(
          value: appearance.dark ? 'aerospace' : 'day', label: theme,
          options: {'aerospace': context.simpleText('航天', 'Aerospace'), 'day': context.simpleText('浅色', 'Day')},
          onChanged: enabled ? (value) => _save(() async { await controller.updateAppearance({'theme': value}); return null; }) : null,
        ),
      ),
      _setting(
        context, hero, context.simpleText('首页图形的展示方式', 'Style of the home page graphic.'),
        SimpleSegments<DashboardVisualStyle>(
          value: appearance.heroStyle, label: hero,
          options: {
            DashboardVisualStyle.particle: context.simpleText('粒子', 'Particles'),
            DashboardVisualStyle.classic: context.simpleText('经典', 'Classic'),
            DashboardVisualStyle.smiley: context.simpleText('笑脸', 'Smiley'),
          },
          onChanged: enabled ? (value) => _save(() async { await controller.setDashboardStyle(value); return null; }) : null,
        ),
      ),
    ];
    return ListView(
      padding: simplePadding,
      children: [
        SimpleHeader(context.simpleText('设置', 'Settings'),
          context.simpleText('日常常用选项。规则、DNS 等请到专业模式。', 'Everyday options. Open full mode for rules and DNS.')),
        const SizedBox(height: 12),
        SimpleSurface(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              LayoutBuilder(builder: (context, constraints) {
                if (constraints.maxWidth < 555) return Column(children: [...preferences, ...looks]);
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: Column(children: preferences)),
                    Expanded(child: Column(children: looks)),
                  ],
                );
              }),
              ListTile(
                key: const ValueKey('simple-open-pro'),
                title: Text(context.simpleText('切换到专业模式', 'Switch to full mode')),
                subtitle: Text(context.simpleText('规则、DNS、日志等专业功能', 'Rules, DNS, logs, and other advanced tools')),
                trailing: const Icon(Icons.arrow_forward_rounded, size: 17),
                onTap: widget.onOpenPro,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _switch(BuildContext context, String field, String title, String description, bool value, bool enabled) =>
      _setting(context, title, description, Semantics(
        label: title,
        child: Switch.adaptive(value: value, onChanged: enabled ? (next) => _saveSetting(field, next) : null),
      ), compact: true);

  Widget _setting(BuildContext context, String title, String description, Widget control, {bool compact = false}) {
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        Text(description, style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12)),
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: context.colors.outline))),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        child: LayoutBuilder(builder: (context, constraints) {
          if (compact || constraints.maxWidth >= 385) {
            return Row(children: [Expanded(child: text), const SizedBox(width: 10), if (compact) control else SizedBox(width: 168, child: control)]);
          }
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            text, const SizedBox(height: 6), SizedBox(width: 200, child: control),
          ]);
        }),
      ),
    );
  }
}
