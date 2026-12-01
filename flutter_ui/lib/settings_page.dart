import 'package:flutter/material.dart';

import 'app_settings_page.dart';
import 'appearance.dart';
import 'chain_settings_page.dart';
import 'core_settings_page.dart';
import 'dns_settings_page.dart';
import 'hosts_settings_page.dart';
import 'network_settings_page.dart';
import 'preview_controller.dart';
import 'rule_settings_page.dart';

enum _Section {
  app('应用', 'App', Icons.tune_rounded),
  ports('端口', 'Ports', Icons.settings_ethernet_rounded),
  rules('规则', 'Rules', Icons.alt_route_rounded),
  chain('链式代理', 'Chains', Icons.link_rounded),
  multiCore('多内核', 'Multi-core', Icons.hub_outlined),
  dns('DNS', 'DNS', Icons.dns_outlined),
  hosts('Hosts', 'Hosts', Icons.list_alt_rounded),
  core('内核', 'Core', Icons.memory_rounded);

  const _Section(this.zh, this.en, this.icon);
  final String zh, en;
  final IconData icon;
  bool get generatedOnly => this != app && this != ports && this != core;
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.controller, this.initialSection});

  final PreviewController controller;
  final String? initialSection;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late _Section _selection = _Section.values.firstWhere(
    (section) => section.name == widget.initialSection,
    orElse: () => _Section.app,
  );
  bool _retrying = false;
  bool _readError = false;

  Future<void> _retry() async {
    setState(() {
      _retrying = true;
      _readError = false;
    });
    try {
      await widget.controller.requestPage('settings_get', {});
    } on Object {
      if (mounted) setState(() => _readError = true);
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final settings = controller.settings;
    if (settings.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_retrying || controller.connecting)
              const Spinner(label: '读取设置'),
            if (!_retrying && !controller.connecting && controller.ready)
              TextButton(onPressed: _retry,
                child: Text(_readError ? '读取失败，重试' : '读取设置')),
          ],
        ),
      );
    }
    final english = settings['locale'] == 'en';
    final custom = controller.status.value?.runtimeProfileId != null ||
        settings['runtime_source']?.toString().startsWith('singbox:') == true;
    final selected = custom && _selection.generatedOnly ? _Section.app : _selection;
    final busy = !controller.canAct;
    final request = controller.requestPage;
    final content = switch (selected) {
      _Section.app => AppSettingsPage(
        settings: settings, appearance: controller.appearance, busy: busy,
        onSave: controller.saveSettings, onAppearance: controller.updateAppearance,
      ),
      _Section.ports => NetworkSettingsPage(
        settings: settings, request: request, busy: busy,
        onSave: controller.saveSettings, onSettingsChanged: controller.setSettingsSnapshot,
      ),
      _Section.rules => RuleSettingsPage(settings: settings, request: request),
      _Section.chain => ChainSettingsPage(settings: settings, request: request),
      _Section.dns => DnsSettingsPage(
        request: request, available: controller.ready, allowChanges: !busy,
        configApplyStatus: controller.configApplyStatus,
      ),
      _Section.hosts => HostsSettingsPage(
        request: request, available: controller.ready, allowChanges: !busy,
        configApplyStatus: controller.configApplyStatus,
      ),
      _Section.core || _Section.multiCore => ValueListenableBuilder(
        valueListenable: controller.status,
        builder: (context, status, _) => CoreSettingsPage(
          settings: settings, request: request, available: controller.ready,
          allowChanges: !busy, multiCore: selected == _Section.multiCore,
          sidecarRunning: status?.sidecarRunning ?? false,
          configApplyStatus: controller.configApplyStatus,
        ),
      ),
    };
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero : const Duration(milliseconds: 190);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Panel(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Wrap(
            spacing: 6,
            runSpacing: 5,
            children: [
              for (final section in _Section.values)
                ChoiceChip(
                  key: ValueKey(section),
                  avatar: Icon(section.icon, size: 15),
                  label: Text(english ? section.en : section.zh),
                  selected: selected == section,
                  onSelected: custom && section.generatedOnly ? null : (value) {
                    if (value) setState(() => _selection = section);
                  },
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: TweenAnimationBuilder<double>(
            key: ValueKey(selected),
            duration: motion,
            tween: Tween(begin: motion == Duration.zero ? 1.0 : 0.0, end: 1.0),
            curve: Curves.easeOutCubic,
            builder: (context, progress, child) => Opacity(
              opacity: progress,
              child: Transform.translate(offset: Offset(0, (1 - progress) * 4), child: child),
            ),
            child: content,
          ),
        ),
      ],
    );
  }
}
