import 'package:flutter/material.dart';

import 'backend.dart';

typedef RouteSettingsRequest = Future<Object?> Function(
  String method,
  Map<String, Object?> params,
);
typedef RouteJson = Map<String, Object?>;

List<RouteJson> routeRows(Object? value) {
  if (value is! List<Object?>) throw BackendFailure.reply;
  return value.map(responseObject).toList(growable: false);
}

List<String> routeStrings(Object? value) =>
    value is List<Object?> ? value.whereType<String>().toList() : [];

List<String> routeKeywords(String input) =>
    input.split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();

String routeText(Object? value, [String fallback = '']) =>
    textField(value) ?? fallback;

Future<bool> confirmRouteChange(
  BuildContext context,
  String title,
  String message,
) async =>
    await showDialog<bool>(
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
    ) ??
    false;

String routeOperationError(Object error) => switch (error) {
  FormatException(:final message) => message,
  BackendFailure.timeout => '操作超时，请刷新后确认当前状态。',
  BackendFailure.disconnected || BackendFailure.unavailable =>
    '后端连接已断开。',
  _ => '操作未完成，请检查输入、内核状态或应用日志。',
};

class RouteSettingsError extends StatelessWidget {
  const RouteSettingsError(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      message,
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    ),
  );
}

class RouteActionDialog extends StatefulWidget {
  const RouteActionDialog({
    super.key,
    required this.title,
    required this.content,
    required this.onSave,
    this.saveLabel = '保存',
    this.closeOnSave = true,
  });

  final String title;
  final WidgetBuilder content;
  final Future<void> Function() onSave;
  final String saveLabel;
  final bool closeOnSave;

  @override
  State<RouteActionDialog> createState() => _RouteActionDialogState();
}

class _RouteActionDialogState extends State<RouteActionDialog> {
  bool _busy = false;
  String? _error;

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onSave();
      if (!mounted) return;
      setState(() => _busy = false);
      if (widget.closeOnSave) Navigator.pop(context, true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = routeOperationError(error);
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 610,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              IgnorePointer(ignoring: _busy, child: widget.content(context)),
              if (_busy) const LinearProgressIndicator(),
              if (_error case final error?) RouteSettingsError(error),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(widget.closeOnSave ? '取消' : '关闭'),
        ),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: Text(widget.saveLabel),
        ),
      ],
    ),
  );
}

Future<RouteJson?> pickRouteRow(
  BuildContext context,
  String title,
  List<RouteJson> choices,
) => showDialog<RouteJson>(
  context: context,
  builder: (context) {
    var query = '';
    return StatefulBuilder(
      builder: (context, setState) {
        final filtered = choices.where((row) {
          final text = '${row['name']} ${row['subscription_name'] ?? ''}';
          return text.toLowerCase().contains(query);
        }).toList(growable: false);
        return AlertDialog(
          title: Text(title),
          content: SizedBox(
            width: 490,
            height: 360,
            child: Column(
              children: [
                TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    labelText: '搜索',
                  ),
                  onChanged: (value) =>
                      setState(() => query = value.trim().toLowerCase()),
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: filtered.isEmpty
                      ? const Center(child: Text('没有可选项'))
                      : ListView.builder(
                          itemCount: filtered.length,
                          itemBuilder: (context, index) {
                            final row = filtered[index];
                            final description = routeText(
                              row['subscription_name'],
                              routeText(row['description']),
                            );
                            return ListTile(
                              dense: true,
                              title: Text(routeText(row['name'])),
                              subtitle: description.isEmpty ? null : Text(description),
                              onTap: () => Navigator.pop(context, row),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
          ],
        );
      },
    );
  },
);

String routeRowName(List<RouteJson> rows, String id, [String? savedName]) {
  for (final row in rows) {
    if (row['id'] == id) return routeText(row['name'], id);
  }
  return '${savedName ?? id}（不可用）';
}
