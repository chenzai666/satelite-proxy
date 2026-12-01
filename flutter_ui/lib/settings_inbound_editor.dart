part of 'network_settings_page.dart';

class _InboundEditor extends StatefulWidget {
  const _InboundEditor({
    required this.row,
    required this.english,
    required this.portInUse,
  });

  final Map<String, Object?>? row;
  final bool english;
  final bool Function(int) portInUse;

  @override
  State<_InboundEditor> createState() => _InboundEditorState();
}

class _InboundEditorState extends State<_InboundEditor> {
  final _form = GlobalKey<FormState>();
  late String _port = widget.row?['port']?.toString() ?? '';
  late String _kind = widget.row?['kind'] == 'http' ? 'http' : 'mixed';
  late bool _lan = widget.row?['allow_lan'] == true;

  String _tr(String zh, String en) => widget.english ? en : zh;

  String? _validate(String? value) {
    final port = _parsePort(value ?? '');
    if (port == null) {
      return _tr('端口应为 1–65535', 'Port must be 1–65535');
    }
    if (widget.portInUse(port)) {
      return _tr('端口 $port 与其他监听端口冲突', 'Port $port conflicts with another listener');
    }
    return null;
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    Navigator.pop(context, <String, Object?>{
      'kind': _kind,
      'port': _parsePort(_port)!,
      'allow_lan': _lan,
    });
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.row == null ? _tr('新增端口', 'Add listener') : _tr('编辑端口', 'Edit listener')),
    scrollable: true,
    content: SizedBox(
      width: 360,
      child: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              value: _kind,
              decoration: InputDecoration(labelText: _tr('入站类型', 'Inbound type')),
              items: const [
                DropdownMenuItem(value: 'mixed', child: Text('mixed')),
                DropdownMenuItem(value: 'http', child: Text('http')),
              ],
              onChanged: (value) {
                if (value != null) setState(() => _kind = value);
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              autofocus: true,
              initialValue: _port,
              decoration: InputDecoration(labelText: _tr('端口', 'Port'), hintText: '8080'),
              keyboardType: TextInputType.number,
              validator: _validate,
              onChanged: (value) => _port = value,
              onFieldSubmitted: (_) => _save(),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(_tr('允许局域网连接', 'Allow LAN connections')),
              value: _lan,
              onChanged: (value) => setState(() => _lan = value),
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(_tr('取消', 'Cancel'))),
      FilledButton(onPressed: _save, child: Text(_tr('保存', 'Save'))),
    ],
  );
}
