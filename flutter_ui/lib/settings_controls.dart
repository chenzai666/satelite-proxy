import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart' show BackendFailure;

typedef SettingsSave = Future<Map<String, Object?>> Function(
  Map<String, Object?> patch, {
  required bool restart,
});

String settingsError(Object error, {required bool english}) {
  final (zh, en) = switch (error) {
    BackendFailure.unavailable => ('后端暂不可用，请稍后重试。', 'Backend unavailable. Try again shortly.'),
    BackendFailure.disconnected => ('预览后端连接已断开。', 'The preview backend disconnected.'),
    BackendFailure.timeout => ('请求超时，请检查当前状态后重试。', 'Request timed out. Check the current state and retry.'),
    BackendFailure.requestTooLarge => ('设置内容超过请求大小限制。', 'The settings exceed the request size limit.'),
    BackendFailure.reply => ('操作失败，请检查设置或应用日志。', 'The operation failed. Check the settings or application log.'),
    _ => (error.toString(), error.toString()),
  };
  return english ? en : zh;
}

class SettingsGroup extends StatelessWidget {
  const SettingsGroup(this.title, this.icon, this.children, {super.key});

  final String title;
  final IconData icon;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Panel(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PanelLabel(title, icon),
        const SizedBox(height: 12),
        ...children,
      ],
    ),
  );
}

class SettingsMessage extends StatelessWidget {
  const SettingsMessage(this.message, {super.key, this.error = false});

  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Semantics(
      liveRegion: true,
      child: Text(
        message,
        style: TextStyle(
          color: error ? context.colors.error : context.colors.onSurfaceVariant,
        ),
      ),
    ),
  );
}
