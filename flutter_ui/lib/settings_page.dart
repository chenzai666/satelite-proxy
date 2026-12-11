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
import 'ui_motion.dart';

enum _Section {
  app('应用', 'App', Icons.settings_outlined, Icons.settings_rounded),
  ports('端口', 'Ports', Icons.settings_ethernet_outlined, Icons.settings_ethernet_rounded),
  rules('规则', 'Rules', Icons.rule_outlined, Icons.rule_rounded),
  chain('链式代理', 'Chains', Icons.link_outlined, Icons.link_rounded),
  multiCore('多内核', 'Multi-core', Icons.hub_outlined, Icons.hub_rounded),
  dns('DNS', 'DNS', Icons.dns_outlined, Icons.dns_rounded),
  hosts('Hosts', 'Hosts', Icons.list_alt_outlined, Icons.list_alt_rounded),
  core('内核', 'Core', Icons.memory_outlined, Icons.memory_rounded);

  const _Section(this.zh, this.en, this.outline, this.filled);
  final String zh, en;
  final IconData outline, filled;
  bool get generatedOnly => this != app && this != ports && this != core;
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.controller,
    this.initialSection,
    this.onExitForUpdate,
  });

  final PreviewController controller;
  final String? initialSection;
  final Future<void> Function()? onExitForUpdate;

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
  _Section? _requestedSection;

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
        pureBlack: controller.pureBlack,
        onPureBlack: (value) => controller.updateUiPreferences({'pure_black': value}),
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
          downloadProgress: controller.coreDownloadProgress,
          onApplyAppUpdateExit: widget.onExitForUpdate,
        ),
      ),
    };
    final animate = _requestedSection == selected;
    _requestedSection = null;
    final motion = PreviewMotion.popupStyle(context);
    final chipMotion = ChipAnimationStyle(selectAnimation: motion, enableAnimation: motion);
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
                  avatar: Icon(selected == section ? section.filled : section.outline, size: 15),
                  label: Text(english ? section.en : section.zh),
                  selected: selected == section,
                  showCheckmark: false,
                  chipAnimationStyle: chipMotion,
                  onSelected: custom && section.generatedOnly ? null : (value) {
                    if (value) setState(() {
                      _selection = section;
                      _requestedSection = section;
                    });
                  },
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: PreviewPageTransition(
            key: ValueKey(selected),
            animate: animate,
            child: content,
          ),
        ),
      ],
    );
  }
}
