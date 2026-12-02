import 'dart:async';

import 'package:flutter/material.dart';

import 'dashboard_appearance.dart';
import 'deep_link.dart';
import 'settings_controls.dart';

class AppSettingsPage extends StatefulWidget {
  const AppSettingsPage({
    super.key,
    required this.settings,
    required this.appearance,
    required this.onSave,
    required this.onAppearance,
    required this.busy,
    this.pureBlack = false,
    this.onPureBlack,
  });

  final Map<String, Object?> settings;
  final DashboardAppearance appearance;
  final SettingsSave onSave;
  final Future<void> Function(Map<String, Object?> patch) onAppearance;
  final bool busy;
  final bool pureBlack;
  final Future<void> Function(bool value)? onPureBlack;

  @override
  State<AppSettingsPage> createState() => _AppSettingsPageState();
}

class _AppSettingsPageState extends State<AppSettingsPage> {
  static const _trayStyles = {
    'badge': ('黑底', 'Badge'),
    'saturn': ('土星', 'Saturn'),
    'saturn_classic': ('土星（经典）', 'Classic Saturn'),
    'mark': ('透明', 'Mark'),
    'ghost': ('幽灵', 'Ghost'),
    'ghost2': ('幽灵（变色）', 'Ghost (color)'),
    'faceid': ('笑脸', 'Face ID'),
    'buddy': ('佬友', 'Buddy'),
    'danger': ('危险', 'Danger'),
    'danger2': ('危险（透明）', 'Danger (transparent)'),
  };

  bool _saving = false;
  String? _error;
  bool? _protocolRegistered;

  @override
  void initState() {
    super.initState();
    if (WindowsProtocolRegistry.supported) {
      unawaited(WindowsProtocolRegistry.isRegistered().then((value) {
        if (mounted) setState(() => _protocolRegistered = value);
      }));
    }
  }

  Future<void> _setProtocolAssociation(bool next) => _apply(() async {
    await WindowsProtocolRegistry.setRegistered(next);
    final actual = await WindowsProtocolRegistry.isRegistered();
    if (mounted) setState(() => _protocolRegistered = actual);
  });

  bool get _english => widget.settings['locale'] == 'en';
  bool get _enabled => !_saving && !widget.busy;
  bool get _custom =>
      ('${widget.settings['runtime_source'] ?? ''}').startsWith('singbox:');

  String _tr(String zh, String en) => _english ? en : zh;

  Future<void> _apply(Future<void> Function() save) async {
    if (!_enabled) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await save();
    } on Object catch (error) {
      if (mounted) setState(() => _error = settingsError(error, english: _english));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save(String field, Object value) async {
    await _apply(() async {
      await widget.onSave({field: value}, restart: false);
    });
  }

  Widget _toggle(
    String field,
    String title,
    String subtitle, {
    bool fallback = false,
    bool generatedOnly = false,
  }) {
    final value = widget.settings[field] as bool? ?? fallback;
    return SwitchListTile(
      key: ValueKey(field),
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      subtitle: Text(subtitle),
      value: value,
      onChanged: _enabled && (!generatedOnly || !_custom)
          ? (next) => _save(field, next)
          : null,
    );
  }

  Widget _appOptions() => SettingsGroup(
    _tr('应用', 'Application'),
    Icons.settings_outlined,
    [
      Text(_tr('语言', 'Language')),
      const SizedBox(height: 6),
      Wrap(
        spacing: 8,
        children: [
          ChoiceChip(
            label: const Text('简体中文'),
            selected: !_english,
            onSelected: _enabled
                ? (selected) { if (selected) _save('locale', 'zh'); }
                : null,
          ),
          ChoiceChip(
            label: const Text('English'),
            selected: _english,
            onSelected: _enabled
                ? (selected) { if (selected) _save('locale', 'en'); }
                : null,
          ),
        ],
      ),
      _toggle('launch_at_login', _tr('开机启动', 'Launch at login'),
          _tr('登录系统后自动启动本应用', 'Launch this app when you sign in')),
      _toggle('silent_start', _tr('静默启动', 'Start silently'),
          _tr('启动时隐藏主窗口，仅保留托盘', 'Start with the main window hidden')),
      _toggle('auto_start_proxy', _tr('自动运行', 'Start proxy automatically'),
          _tr('应用启动后自动启动代理核心', 'Start the proxy core when the app launches')),
      _toggle('close_to_tray', _tr('退出时最小化', 'Close to tray'),
          _tr('关闭窗口时保持托盘与内核', 'Keep the tray icon and proxy core running'),
          fallback: true),
      _toggle('unload_ui_on_tray', _tr('低内存模式', 'Low memory mode'),
          _tr('托盘时释放界面内存，重开需短暂加载', 'Free UI memory in the tray and rebuild on reopen')),
      _toggle('close_connections_on_switch',
          _tr('切换节点后迁移连接', 'Migrate connections when switching nodes'),
          _tr('中断已有代理连接，随后通过新节点重建', 'Interrupt existing proxy connections so they reconnect through the new node'),
          generatedOnly: true),
      _toggle('find_process', _tr('解析进程名', 'Resolve process names'),
          _tr('在流量页显示连接的发起程序', 'Show the originating process on the traffic page'),
          fallback: true, generatedOnly: true),
      if (WindowsProtocolRegistry.supported)
        SwitchListTile(
          key: const ValueKey('protocol_association'),
          contentPadding: EdgeInsets.zero,
          title: Text(_tr('关联 clash:// 与 sing-box:// 协议',
              'Register clash:// & sing-box:// protocols')),
          subtitle: Text(_tr('浏览器一键导入订阅时直接拉起本应用',
              'Handle browser one-click subscribe links directly')),
          value: _protocolRegistered ?? false,
          onChanged: _enabled && _protocolRegistered != null
              ? _setProtocolAssociation
              : null,
        ),
    ],
  );

  Widget _trayOptions() {
    final saved = widget.settings['tray_icon'];
    final selected = _trayStyles.containsKey(saved) ? saved : 'badge';
    return SettingsGroup(
      _tr('托盘图标', 'Tray icon'),
      Icons.apps_rounded,
      [
        Wrap(
          spacing: 7,
          runSpacing: 7,
          children: [
            for (final entry in _trayStyles.entries)
              Tooltip(
                message: _tr(entry.value.$1, entry.value.$2),
                child: ChoiceChip(
                  key: ValueKey('tray_icon_${entry.key}'),
                  avatar: Image.asset(
                    'lib/assets/settings_tray/${entry.key.replaceAll('_', '-')}-on.png',
                    width: 22,
                    height: 22,
                    excludeFromSemantics: true,
                    errorBuilder: (context, error, stackTrace) =>
                        const Icon(Icons.image_outlined, size: 18),
                  ),
                  label: Text(_tr(entry.value.$1, entry.value.$2)),
                  selected: selected == entry.key,
                  onSelected: _enabled
                      ? (checked) { if (checked) _save('tray_icon', entry.key); }
                      : null,
                ),
              ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final appearance = DashboardAppearanceSections(
      appearance: widget.appearance,
      enabled: _enabled,
      english: _english,
      pureBlack: widget.pureBlack,
      onPureBlack: widget.onPureBlack == null
          ? null
          : (value) => _apply(() => widget.onPureBlack!(value)),
      onStyle: (value) =>
          _apply(() => widget.onAppearance({'hero_style': value.name})),
      onMotion: (value) =>
          _apply(() => widget.onAppearance({'ui_motion': value.name})),
      onAppearance: (patch) => _apply(() => widget.onAppearance(patch)),
    );
    return ListView(
      padding: const EdgeInsets.only(bottom: 16),
      children: [
        if (_saving) const LinearProgressIndicator(),
        if (_error case final error?) SettingsMessage(error, error: true),
        LayoutBuilder(
          builder: (context, constraints) {
            final app = _appOptions();
            final visual = Column(
              children: [appearance, const SizedBox(height: 12), _trayOptions()],
            );
            return constraints.maxWidth >= 840
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(child: app),
                      const SizedBox(width: 12),
                      Expanded(child: visual),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [app, const SizedBox(height: 12), visual],
                  );
          },
        ),
      ],
    );
  }
}
