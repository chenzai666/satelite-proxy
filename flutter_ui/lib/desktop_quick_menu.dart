import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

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
    var message = '已完成';
    try {
      if (id == 'copy') {
        final status = controller.status.value;
        final port = status?.runtimeProfileId == null
            ? status?.mixedPort : status?.customInboundPort;
        if (port == null) return;
        await Clipboard.setData(ClipboardData(text: '\$env:ALL_PROXY = "http://127.0.0.1:$port"'));
        message = '已复制环境变量';
      } else if (id == 'restart') {
        await controller.requestPage('restart_proxy', const {});
        message = '已重启内核';
      } else {
        await controller.requestPage('core_switch', {'kind': id});
        message = '已保存内核选择';
      }
    } on Object {
      message = '操作未完成，请查看代理状态后重试';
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
        tooltip: '运行模式和内核',
        popUpAnimationStyle: PreviewMotion.popupStyle(context),
        enabled: controller.ready,
        icon: const Icon(Icons.more_horiz_rounded, size: 21),
        onSelected: (id) => _action(context, id),
        itemBuilder: (_) => [
          const PopupMenuItem(enabled: false, child: Text('运行模式')),
          for (final item in DesktopMode.values)
            CheckedPopupMenuItem(value: item.name, checked: mode == item, child: Text(item.label)),
          const PopupMenuDivider(),
          const PopupMenuItem(enabled: false, child: Text('切换内核')),
          for (final (id, label) in const [('singbox', 'sing-box'), ('xray', 'Xray'), ('mihomo', 'mihomo')])
            CheckedPopupMenuItem(
              value: id, checked: selectedCore == id,
              enabled: controller.canAct && selectedCore != id, child: Text(label),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(value: 'restart', enabled: controller.canAct && status?.running == true,
            child: const Text('重启内核')),
          PopupMenuItem(value: 'copy', enabled: status != null,
            child: const Text('复制环境变量')),
        ],
      );
    },
  );
}
