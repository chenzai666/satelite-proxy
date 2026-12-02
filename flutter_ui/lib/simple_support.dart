import 'dart:async';

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'backend.dart';
import 'ui_motion.dart';

typedef SimpleRequest = Future<Object?> Function(String method, Map<String, Object?> params);

class SimpleLanguage extends InheritedWidget {
  const SimpleLanguage({super.key, required this.english, required super.child});

  final bool english;

  @override
  bool updateShouldNotify(SimpleLanguage oldWidget) => english != oldWidget.english;
}

extension SimpleContext on BuildContext {
  bool get simpleEnglish => dependOnInheritedWidgetOfExactType<SimpleLanguage>()?.english ?? false;
  String simpleText(String zh, String en) => simpleEnglish ? en : zh;
}

bool simpleEditingText() {
  final widgetContext = FocusManager.instance.primaryFocus?.context;
  return widgetContext?.widget is EditableText ||
      widgetContext?.findAncestorWidgetOfExactType<EditableText>() != null;
}

String simpleError(BuildContext context, Object error) => switch (error) {
  BackendFailure.unavailable => context.simpleText('当前操作尚未就绪，请稍后重试。', 'This action is unavailable. Try again shortly.'),
  BackendFailure.disconnected => context.simpleText('与预览后端的连接已断开。', 'The preview backend disconnected.'),
  String() => error,
  FormatException() => context.simpleText('后端返回的数据格式不正确。', 'The backend returned an invalid response.'),
  _ => context.simpleText('操作失败，请检查内核状态后重试。', 'The operation failed. Check the core status and retry.'),
};

Future<void> showSimpleError(BuildContext context, Object error) => showDialog<void>(
  context: context,
  animationStyle: PreviewMotion.dialogStyle(context),
  builder: (dialog) => AlertDialog(
    title: Text(context.simpleText('操作失败', 'Operation failed')),
    content: SelectableText(simpleError(context, error)),
    actions: [TextButton(onPressed: () => Navigator.of(dialog).pop(), child: Text(context.simpleText('关闭', 'Close')))],
  ),
);

Future<bool> simpleConfirm(BuildContext context, String message, String action) async =>
    await showDialog<bool>(
      context: context,
      animationStyle: PreviewMotion.dialogStyle(context),
      builder: (dialog) => AlertDialog(
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialog).pop(false), child: Text(context.simpleText('取消', 'Cancel'))),
          FilledButton(onPressed: () => Navigator.of(dialog).pop(true), child: Text(action)),
        ],
      ),
    ) ?? false;

String simpleBytes(int? value, {bool rate = false, bool trafficRow = false}) {
  final bytes = value ?? 0;
  final suffix = rate ? '/s' : '';
  if (bytes < 1024) return '$bytes B$suffix';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB$suffix';
  if (rate || trafficRow || bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(rate || trafficRow ? 2 : 1)} MB$suffix';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

List<Map<String, Object?>> simpleRows(Object? value) {
  if (value is! List) throw BackendFailure.reply;
  return value.map(responseObject).toList(growable: false);
}

class SimpleSurface extends StatelessWidget {
  const SimpleSurface({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    this.radius = 16,
    this.selected = false,
    this.active = false,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final bool selected;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final dark = context.isDark;
    final fill = selected
        ? Color.alphaBlend(
            colors.primary.withValues(alpha: dark ? 0.16 : 0.09),
            Theme.of(context).cardColor,
          )
        : Theme.of(context).cardColor;
    final side = active || selected
        ? BorderSide(
            color: colors.primary.withValues(alpha: active ? 0.65 : 0.45),
            width: 1.25,
          )
        : (dark ? BorderSide.none : BorderSide(color: context.hairline));
    return Material(
      color: fill,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: side,
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(padding: padding, child: child),
    );
  }
}

class SimpleHeader extends StatelessWidget {
  const SimpleHeader(this.title, this.description, {super.key, this.action});

  final String title;
  final String description;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 12,
    runSpacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleLarge?.copyWith(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 3),
          Text(description, style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 12)),
        ],
      ),
      if (action != null) action!,
    ],
  );
}

class SimpleMessage extends StatelessWidget {
  const SimpleMessage(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => SimpleSurface(
    padding: const EdgeInsets.all(16),
    child: Center(child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: context.colors.onSurfaceVariant))),
  );
}

class SimpleSegments<T> extends StatelessWidget {
  const SimpleSegments({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    required this.label,
    this.disabled = const {},
  });

  final T? value;
  final Map<T, String> options;
  final FutureOr<void> Function(T)? onChanged;
  final String label;
  final Set<T> disabled;

  @override
  Widget build(BuildContext context) => PreviewGlassSegments<T>(
    options: options.keys.toList(growable: false),
    selection: value,
    label: (option) => options[option]!,
    semanticId: (option) => '$label-$option',
    groupLabel: label,
    onSelected: onChanged == null ? null : (option) async => await onChanged!(option),
    enabled: (option) => !disabled.contains(option),
  );
}

const simplePadding = EdgeInsets.fromLTRB(4, 11, 4, 15);
