import 'package:flutter/material.dart';

import 'backend.dart' show BackendFailure, responseObject;

typedef SettingsRequest = Future<Object?> Function(
  String method,
  Map<String, Object?> params,
);

List<Map<String, Object?>> settingsRows(Object? value) =>
    (value as List<Object?>).map(responseObject).toList();

mixin SettingsActions<T extends StatefulWidget> on State<T> {
  bool get available;
  String? pendingAction;
  String? actionError;
  bool get busy => pendingAction != null;

  Future<bool> runAction(String label, Future<void> Function() action) async {
    if (!mounted || !available || busy) return false;
    setState(() {
      pendingAction = label;
      actionError = null;
    });
    try {
      await action();
      return mounted;
    } on Object catch (error) {
      if (mounted) {
        setState(() => actionError = switch (error) {
          BackendFailure.unavailable => '有其他请求正在进行，请重试。',
          BackendFailure.disconnected => '预览后端连接已断开。',
          BackendFailure.timeout => '请求超时，请检查连接后重试。',
          BackendFailure.requestTooLarge => '设置内容超过请求大小限制。',
          BackendFailure.reply => '$label失败，请检查配置或查看应用日志。',
          _ => error.toString(),
        });
      }
      return false;
    } finally {
      if (mounted) setState(() => pendingAction = null);
    }
  }

  List<Widget> get actionFeedback => [
    if (pendingAction case final label?) ...[
      const LinearProgressIndicator(),
      const SizedBox(height: 8),
      Text('$label中…', semanticsLabel: '$label中'),
    ],
    if (actionError case final message?)
      Text(message, style: TextStyle(color: Theme.of(context).colorScheme.error)),
  ];
}

class SettingsSection extends StatelessWidget {
  const SettingsSection(this.title, this.children, {super.key});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Card(
    margin: const EdgeInsets.only(bottom: 12),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          ...children,
        ],
      ),
    ),
  );
}

Future<bool> confirmSettingsAction(
  BuildContext context,
  String title,
  String message,
) async => await showDialog<bool>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    content: Text(message),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, true),
        child: const Text('确认'),
      ),
    ],
  ),
) ?? false;

Widget configApplyFeedback(String? status) => switch (status) {
  'restarting' => const Text('正在重建运行中的内核配置…'),
  'error' => const Text('设置已保存，运行中的内核配置应用失败。请查看日志。'),
  _ => const SizedBox.shrink(),
};

Future<String?> editSettingsText(
  BuildContext context, {
  required String title,
  required String initialValue,
  String? fieldLabel,
  String? placeholder,
  String? hint,
  int lines = 1,
  String? Function(String)? validate,
}) {
  final form = GlobalKey<FormState>();
  var draft = initialValue;
  return showDialog<String>(
    context: context,
    builder: (context) {
      void save() {
        if (form.currentState!.validate()) Navigator.pop(context, draft);
      }
      return AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 430,
          child: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (fieldLabel != null) ...[
                  Text(
                    fieldLabel,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                TextFormField(
                  autofocus: true,
                  autocorrect: false,
                  initialValue: initialValue,
                  maxLines: lines,
                  decoration: InputDecoration(
                    hintText: placeholder,
                    hintMaxLines: lines,
                    helperText: hint,
                    helperMaxLines: 5,
                  ),
                  onChanged: (value) => draft = value,
                  validator: (value) => validate?.call(value ?? ''),
                  onFieldSubmitted: lines == 1 ? (_) => save() : null,
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(onPressed: save, child: const Text('保存')),
        ],
      );
    },
  );
}
