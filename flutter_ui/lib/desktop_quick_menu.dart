import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n.dart';
import 'preview_controller.dart';
import 'ui_motion.dart';
import 'window_layout.dart';

class DesktopQuickMenu extends StatelessWidget {
  const DesktopQuickMenu({
    super.key,
    required this.controller,
    required this.mode,
    required this.onMode,
  });

  final PreviewController controller;
  final DesktopMode mode;
  final ValueChanged<DesktopMode> onMode;

  Future<void> _action(BuildContext context, String id) async {
    if (id == 'pro' || id == 'simple') {
      onMode(id == 'simple' ? DesktopMode.simple : DesktopMode.pro);
      return;
    }
    var message = context.tr('已完成', 'Done');
    try {
      if (id == 'copy') {
        final status = controller.status.value;
        final port = status?.runtimeProfileId == null
            ? status?.mixedPort
            : status?.customInboundPort;
        if (port == null) return;
        await Clipboard.setData(
          ClipboardData(text: '\$env:ALL_PROXY = "http://127.0.0.1:$port"'),
        );
        message = context.tr('已复制环境变量', 'Proxy environment command copied');
      } else if (id == 'restart') {
        await controller.requestPage('restart_proxy', const {});
        message = context.tr('已重启内核', 'Core restarted');
      } else {
        await controller.requestPage('core_switch', {'kind': id});
        message = context.tr('已保存内核选择', 'Core selection saved');
      }
    } on Object {
      message = context.tr('操作未完成，请查看代理状态后重试', 'Action failed. Check proxy status and retry.');
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller.status,
    builder: (context, status, _) {
      final selectedCore = controller.settings['core_type'] ?? status?.coreType;
      return PopupMenuButton<String>(
        key: const ValueKey('desktop-quick-menu'),
        tooltip: context.tr('运行模式和内核', 'Mode & core'),
        popUpAnimationStyle: PreviewMotion.popupStyle(context),
        enabled: controller.ready,
        icon: const Icon(Icons.tune_rounded, size: 20),
        onSelected: (id) => _action(context, id),
        itemBuilder: (_) => [
          PopupMenuItem(
            enabled: false,
            height: 30,
            child: Text(
              context.tr('界面模式', 'Interface mode'),
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
          for (final item in DesktopMode.values)
            CheckedPopupMenuItem(
              value: item.name,
              checked: mode == item,
              child: Text(item == DesktopMode.pro
                  ? context.tr('完整模式', 'Full mode')
                  : context.tr('简洁模式', 'Simple mode')),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(
            enabled: false,
            height: 30,
            child: Text(
              context.tr('切换内核', 'Switch core'),
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ),
          for (final (id, label) in const [
            ('singbox', 'sing-box'),
            ('xray', 'Xray'),
            ('mihomo', 'mihomo'),
          ])
            CheckedPopupMenuItem(
              value: id,
              checked: selectedCore == id,
              enabled: controller.canAct && selectedCore != id,
              child: Text(label),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'restart',
            enabled: controller.canAct && status?.running == true,
            child: Text(context.tr('重启内核', 'Restart core')),
          ),
          PopupMenuItem(
            value: 'copy',
            enabled: status != null,
            child: Text(context.tr('复制环境变量', 'Copy proxy env')),
          ),
        ],
      );
    },
  );
}
