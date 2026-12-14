import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

import '_rule_chain_controls.dart';
import 'backend.dart';

const _ruleTypes = <String, String>{
  'domain_suffix': '域名后缀',
  'domain': '完整域名',
  'domain_keyword': '域名关键词',
  'ip_cidr': 'IP-CIDR',
  'process': '进程名',
};

const _targets = <String, String>{
  'proxy': '代理',
  'direct': '直连',
  'block': '拦截',
  'node': '指定节点',
  'smart': '关键字筛选',
  'subscription': '订阅',
  'chain': '代理链路',
};

const _dnsStrategies = <String, String>{
  'local': '本地 DNS',
  'domestic': '国内 DNS',
  'remote': '远程 DNS',
};

const _intervals = <String, String>{
  'disabled': '不自动更新',
  '1h': '每小时',
  '12h': '每 12 小时',
  '24h': '每天',
};

String ruleTypeLabel(String type) => _ruleTypes[type] ?? type;
String ruleDnsLabel(String strategy) => _dnsStrategies[strategy] ?? strategy;
String ruleTargetLabel(String target, {bool wholeSet = false}) => switch (target) {
  'smart' when wholeSet => '混合策略',
  'filter' => '关键字筛选',
  _ => _targets[target] ?? target,
};

String? _uniformTarget(RouteJson set) => switch (set['strategy']) {
  'smart' => null,
  'filter' => 'smart',
  _ => routeText(set['strategy'], 'proxy'),
};

bool _hasKeywordOverlap(String include, String exclude) =>
    routeKeywords(include.toLowerCase()).toSet()
        .intersection(routeKeywords(exclude.toLowerCase()).toSet())
        .isNotEmpty;

class _TargetInput {
  _TargetInput({
    required this.target,
    this.nodeIds = const [],
    this.chainId = '',
    this.subscriptionId = '',
    this.include = '',
    this.exclude = '',
  });

  String target;
  List<String> nodeIds;
  String chainId;
  String subscriptionId;
  String include;
  String exclude;

  void validate() {
    if (target == 'node' && nodeIds.isEmpty) {
      throw const FormatException('请选择出口节点。');
    }
    if (target == 'chain' && chainId.isEmpty) {
      throw const FormatException('请选择代理链路。');
    }
    if (target == 'subscription' && subscriptionId.isEmpty) {
      throw const FormatException('请选择订阅。');
    }
    if ((target == 'smart' || target == 'subscription') &&
        _hasKeywordOverlap(include, exclude)) {
      throw const FormatException('白名单与黑名单不能含有相同关键字。');
    }
  }

  RouteJson get params => {
    'target': target,
    if (target == 'node' && nodeIds.isNotEmpty) 'node_id': nodeIds.first,
    if (target == 'chain') 'chain_id': chainId,
    if (target == 'subscription') 'subscription_id': subscriptionId,
    if (target == 'smart' || target == 'subscription')
      'smart_include': routeKeywords(include),
    if (target == 'smart' || target == 'subscription')
      'smart_exclude': routeKeywords(exclude),
  };

  RouteJson get setParams => {
    ...params,
    if (target == 'node') 'node_ids': nodeIds,
  };
}

class _TargetFields extends StatelessWidget {
  const _TargetFields({
    required this.input,
    required this.options,
    required this.nodes,
    required this.chains,
    this.subscriptions = const [],
    required this.onChanged,
    this.multipleNodes = false,
  });

  final _TargetInput input;
  final Map<String, String> options;
  final List<RouteJson> nodes;
  final List<RouteJson> chains;
  final List<RouteJson> subscriptions;
  final VoidCallback onChanged;
  final bool multipleNodes;

  Future<void> _pickNode(BuildContext context) async {
    final candidates = multipleNodes
        ? nodes.where((item) => !input.nodeIds.contains(item['id'])).toList()
        : nodes;
    final row = await pickRouteRow(context, '选择出口节点', candidates);
    if (!context.mounted || row == null) return;
    final id = routeText(row['id']);
    input.nodeIds = multipleNodes ? [...input.nodeIds, id] : [id];
    onChanged();
  }

  Future<void> _pickChain(BuildContext context) async {
    final row = await pickRouteRow(context, '选择代理链路', chains);
    if (!context.mounted || row == null) return;
    input.chainId = routeText(row['id']);
    onChanged();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _RuleSelect(
        label: '分流目标',
        value: input.target,
        options: options,
        onChanged: (next) {
          input.target = next;
          onChanged();
        },
      ),
      if (input.target == 'node') ...[
        if (input.nodeIds.isNotEmpty)
          Wrap(
            spacing: 8,
            children: [
              for (final id in input.nodeIds)
                InputChip(
                  label: Text(routeRowName(nodes, id)),
                  onDeleted: () {
                    input.nodeIds = input.nodeIds.where((value) => value != id).toList();
                    onChanged();
                  },
                ),
            ],
          ),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            onPressed: () => _pickNode(context),
            child: Text(multipleNodes ? '添加出口节点' : '选择出口节点'),
          ),
        ),
      ],
      if (input.target == 'chain')
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton(
            onPressed: () => _pickChain(context),
            child: Text(input.chainId.isEmpty
                ? '选择代理链路'
                : routeRowName(chains, input.chainId)),
          ),
        ),
      if (input.target == 'subscription') _buildSubscriptionSection(context),
      if (input.target == 'smart' ||
          (input.target == 'subscription' && input.subscriptionId.isNotEmpty)) ...[
        if (input.target == 'subscription')
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 2),
            child: Text(
              '可选：用关键字继续收窄所选订阅内的节点（留空则使用整条订阅）',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        TextFormField(
          key: const ValueKey('rule-include'),
          initialValue: input.include,
          decoration: const InputDecoration(labelText: '白名单关键字（空白分隔）'),
          onChanged: (value) {
            input.include = value;
            onChanged();
          },
        ),
        TextFormField(
          key: const ValueKey('rule-exclude'),
          initialValue: input.exclude,
          decoration: const InputDecoration(labelText: '黑名单关键字（空白分隔）'),
          onChanged: (value) {
            input.exclude = value;
            onChanged();
          },
        ),
        if (input.target == 'subscription' &&
            (_hasKeywordOverlap(input.include, input.exclude) ||
                routeKeywords(input.include).isNotEmpty ||
                routeKeywords(input.exclude).isNotEmpty))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _hasKeywordOverlap(input.include, input.exclude)
                ? Text(
                    '白名单与黑名单不能含有相同关键字。',
                    style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
                  )
                : Builder(builder: (context) {
                    final filtered = _countSubscriptionMatches(
                      nodes,
                      input.subscriptionId,
                      input.include,
                      input.exclude,
                    );
                    return Text(
                      '关键字收窄后匹配：$filtered 个节点',
                      style: TextStyle(
                        fontSize: 12,
                        color: filtered == 0 ? Theme.of(context).colorScheme.error : null,
                      ),
                    );
                  }),
          ),
      ],
    ],
  );

  static int _countSubscriptionMatches(
    List<RouteJson> nodes,
    String subscriptionId,
    String include,
    String exclude,
  ) {
    final inc = routeKeywords(include.toLowerCase());
    final exc = routeKeywords(exclude.toLowerCase());
    return nodes.where((node) {
      if (routeText(node['subscription_id']) != subscriptionId) return false;
      final name = routeText(node['name']).toLowerCase();
      final okInc = inc.isEmpty || inc.any(name.contains);
      final okExc = exc.every((word) => !name.contains(word));
      return okInc && okExc;
    }).length;
  }

  Widget _buildSubscriptionSection(BuildContext context) {
    final nodeSubs = subscriptions
        .where((sub) => routeText(sub['source_kind']) != 'custom')
        .toList(growable: false);
    final selectedId = input.subscriptionId;
    RouteJson? picked;
    for (final sub in nodeSubs) {
      if (routeText(sub['id']) == selectedId) {
        picked = sub;
        break;
      }
    }
    final stale = selectedId.isNotEmpty && picked == null;
    final subCount = selectedId.isEmpty
        ? 0
        : nodes.where((node) => routeText(node['subscription_id']) == selectedId).length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        DropdownButtonFormField<String>(
          key: ValueKey(('sub', selectedId)),
          initialValue: selectedId,
          decoration: const InputDecoration(labelText: '选择订阅'),
          items: [
            const DropdownMenuItem(value: '', child: Text('请选择订阅')),
            if (stale)
              DropdownMenuItem(
                value: selectedId,
                child: Text('已删除订阅 ($selectedId)'),
              ),
            for (final sub in nodeSubs)
              DropdownMenuItem(
                value: routeText(sub['id']),
                child: Text(
                  (formatSubscriptionLabel(routeText(sub['name']), textField(sub['id'])) ??
                          routeText(sub['id'])) +
                      (sub['enabled'] == true ? '' : '（已禁用）'),
                ),
              ),
          ],
          onChanged: (next) {
            if (next == null) return;
            input.subscriptionId = next;
            onChanged();
          },
        ),
        if (stale)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '原订阅已不存在，请重新选择或改用其他目标；未修改前将回退到默认代理。',
              style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12),
            ),
          )
        else if (picked != null && picked['enabled'] != true)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              '该订阅当前已禁用，节点池为空时会回退到默认代理。',
              style: TextStyle(fontSize: 12),
            ),
          )
        else if (picked != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '订阅内可用节点：$subCount 个',
              style: TextStyle(
                fontSize: 12,
                color: subCount == 0 ? Theme.of(context).colorScheme.error : null,
              ),
            ),
          ),
      ],
    );
  }
}

class _RuleSelect extends StatelessWidget {
  const _RuleSelect({
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String label;
  final String value;
  final Map<String, String> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => DropdownButtonFormField<String>(
    key: ValueKey((label, value)),
    initialValue: value,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final MapEntry(key: value, value: label) in options.entries)
        DropdownMenuItem(value: value, child: Text(label)),
    ],
    onChanged: (next) {
      if (next != null) onChanged(next);
    },
  );
}

class RuleSetEditor extends StatefulWidget {
  const RuleSetEditor({
    super.key,
    required this.set,
    required this.nodes,
    required this.chains,
    this.subscriptions = const [],
    required this.request,
    required this.onSaved,
  });

  final RouteJson? set;
  final List<RouteJson> nodes;
  final List<RouteJson> chains;
  final List<RouteJson> subscriptions;
  final RouteSettingsRequest request;
  final void Function(String id, bool refreshRemote) onSaved;

  @override
  State<RuleSetEditor> createState() => _RuleSetEditorState();
}

class _RuleSetEditorState extends State<RuleSetEditor> {
  late String _name;
  late String _url;
  late String _interval;
  late String _dns;
  late bool _remote;
  late bool _lockedUrl;
  bool _dnsTouched = false;
  late final RouteJson _previousRemote;
  late final _TargetInput _route;
  late final String _previousTarget;
  late final List<String> _previousNodes;
  String? _createdId;
  bool _refreshRemote = false;

  @override
  void initState() {
    super.initState();
    final set = widget.set;
    final remote = set?['remote'];
    _remote = remote is RouteJson;
    _previousRemote = _remote ? responseObject(remote) : {};
    _lockedUrl = _remote && set?['resettable'] == true;
    _name = routeText(set?['name']);
    _url = routeText(_previousRemote['url']);
    final interval = routeText(_previousRemote['update_interval']);
    _interval = _intervals.containsKey(interval) ? interval : 'disabled';
    _dns = routeText(set?['dns_strategy'], 'remote');
    _previousTarget = set == null ? 'proxy' : _uniformTarget(set) ?? 'mixed';
    final nodeIds = routeStrings(set?['node_ids']);
    final nodeId = textField(set?['node_id']);
    _previousNodes = nodeIds.isEmpty && nodeId != null ? [nodeId] : nodeIds;
    _route = _TargetInput(
      target: _previousTarget,
      nodeIds: _previousNodes,
      chainId: routeText(set?['chain_id']),
      subscriptionId: routeText(set?['subscription_id']),
      include: routeStrings(set?['smart_include']).join(' '),
      exclude: routeStrings(set?['smart_exclude']).join(' '),
    );
  }

  bool get _routeChanged {
    if (_route.target == 'mixed') return false;
    if (_route.target != _previousTarget) return true;
    final set = widget.set;
    return switch (_route.target) {
      'node' => !setEquals(_route.nodeIds.toSet(), _previousNodes.toSet()),
      'chain' => _route.chainId != routeText(set?['chain_id']),
      'subscription' =>
        _route.subscriptionId != routeText(set?['subscription_id']) ||
            !setEquals(routeKeywords(_route.include.toLowerCase()).toSet(),
                routeStrings(set?['smart_include']).map((word) => word.toLowerCase()).toSet()) ||
            !setEquals(routeKeywords(_route.exclude.toLowerCase()).toSet(),
                routeStrings(set?['smart_exclude']).map((word) => word.toLowerCase()).toSet()),
      'smart' =>
        !setEquals(routeKeywords(_route.include.toLowerCase()).toSet(),
            routeStrings(set?['smart_include']).map((word) => word.toLowerCase()).toSet()) ||
        !setEquals(routeKeywords(_route.exclude.toLowerCase()).toSet(),
            routeStrings(set?['smart_exclude']).map((word) => word.toLowerCase()).toSet()),
      _ => false,
    };
  }

  Future<void> _save() async {
    final name = _name.trim();
    final url = _url.trim();
    if (name.isEmpty) throw const FormatException('请输入规则集名称。');
    if (_remote && !url.startsWith('http://') && !url.startsWith('https://')) {
      throw const FormatException('远程地址必须以 http:// 或 https:// 开头。');
    }
    final set = widget.set;
    final id = textField(set?['id']) ?? _createdId;
    final routeChanged = _routeChanged;
    if (id == null || routeChanged) _route.validate();
    if (id == null) {
      final result = responseObject(await widget.request('rules_create', {
        'name': name,
        if (_remote) 'remote_url': url,
        if (_remote) 'update_interval': _interval,
        ..._route.setParams,
        if (_route.target != 'block') 'dns_strategy': _dns,
      }));
      _createdId = textField(result['id']);
      final createdId = _createdId;
      if (createdId == null) throw BackendFailure.reply;
      widget.onSaved(createdId, _remote);
      return;
    }
    final oldDns = set?['dns_strategy'];
    final dnsChanged = _route.target != 'block' && _dns != oldDns;
    final metadataChanged = name != set?['name'] ||
        (_remote && (url != _previousRemote['url'] || _interval != _previousRemote['update_interval'])) ||
        dnsChanged;
    if (metadataChanged) {
      await widget.request('rules_update', {
        'id': id,
        'name': name,
        if (_remote) 'remote_url': url,
        if (_remote) 'update_interval': _interval,
        if (dnsChanged) 'dns_strategy': _dns,
      });
      _refreshRemote = _remote && url != _previousRemote['url'];
    }
    if (routeChanged) {
      await widget.request('rules_set_route', {'id': id, ..._route.setParams});
    }
    widget.onSaved(id, _refreshRemote);
  }

  @override
  Widget build(BuildContext context) => RouteActionDialog(
    title: widget.set == null ? '新建规则集' : '编辑规则集',
    onSave: _save,
    content: (context) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          initialValue: _name,
          maxLength: 64,
          autofocus: true,
          decoration: const InputDecoration(labelText: '规则集名称'),
          onChanged: (value) => _name = value,
        ),
        if (widget.set == null)
          _RuleSelect(
            label: '规则来源',
            value: _remote ? 'remote' : 'local',
            options: const {'local': '本地', 'remote': '远程'},
            onChanged: (source) => setState(() => _remote = source == 'remote'),
          ),
        if (_remote) ...[
          TextFormField(
            key: const ValueKey('remote-url'),
            initialValue: _url,
            readOnly: _lockedUrl,
            decoration: const InputDecoration(labelText: '远程规则地址'),
            onChanged: (value) => _url = value,
          ),
          _RuleSelect(
            label: '自动更新',
            value: _interval,
            options: _intervals,
            onChanged: (value) => setState(() => _interval = value),
          ),
        ],
        _TargetFields(
          input: _route,
          options: {
            if (_previousTarget == 'mixed') 'mixed': '保留各规则的分流目标',
            ..._targets,
          },
          nodes: widget.nodes,
          chains: widget.chains,
          subscriptions: widget.subscriptions,
          multipleNodes: true,
          onChanged: () => setState(() {
            if (widget.set == null && !_dnsTouched) {
              _dns = _route.target == 'direct' ? 'local' : 'remote';
            }
          }),
        ),
        if (_route.target != 'block')
          _RuleSelect(
            label: 'DNS 策略',
            value: _dns,
            options: _dnsStrategies,
            onChanged: (value) => setState(() {
              _dns = value;
              _dnsTouched = true;
            }),
          ),
        if (widget.set != null && _routeChanged)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text('保存后将对整个规则集应用此分流目标。'),
          ),
      ],
    ),
  );
}

class RuleItemEditor extends StatefulWidget {
  const RuleItemEditor({
    super.key,
    required this.set,
    required this.rule,
    required this.nodes,
    required this.chains,
    this.subscriptions = const [],
    required this.request,
  });

  final RouteJson set;
  final RouteJson? rule;
  final List<RouteJson> nodes;
  final List<RouteJson> chains;
  final List<RouteJson> subscriptions;
  final RouteSettingsRequest request;

  @override
  State<RuleItemEditor> createState() => _RuleItemEditorState();
}

class _RuleItemEditorState extends State<RuleItemEditor> {
  late String _type;
  late final TextEditingController _payload;
  late bool _enabled;
  late final _TargetInput _route;
  late String? _uniform;
  bool _convert = false;
  final Set<String> _savedEntries = {};

  @override
  void initState() {
    super.initState();
    final rule = widget.rule;
    _uniform = _uniformTarget(widget.set);
    final savedType = routeText(rule?['type'], 'domain_suffix');
    _type = _ruleTypes.containsKey(savedType) ? savedType : 'domain_suffix';
    _payload = TextEditingController(text: routeText(rule?['payload']));
    _enabled = rule?['enabled'] != false;
    final target = routeText(rule?['target'], _uniform ?? 'proxy');
    final node = textField(rule?['node_id'] ?? (rule == null ? widget.set['node_id'] : null));
    _route = _TargetInput(
      target: _targets.containsKey(target) ? target : (_uniform ?? 'proxy'),
      nodeIds: node == null ? [] : [node],
      chainId: routeText(rule?['chain_id'] ?? (rule == null ? widget.set['chain_id'] : null)),
      subscriptionId: routeText(rule?['subscription_id'] ?? (rule == null ? widget.set['subscription_id'] : null)),
      include: routeStrings(rule?['smart_include']).join(' '),
      exclude: routeStrings(rule?['smart_exclude']).join(' '),
    );
    if (!_targetOptions.containsKey(_route.target)) {
      _route.target = _uniform ?? 'proxy';
    }
  }

  @override
  void dispose() {
    _payload.dispose();
    super.dispose();
  }

  Map<String, String> get _targetOptions => _uniform == null || _convert
      ? _targets
      : {
          'proxy': _targets['proxy']!,
          'direct': _targets['direct']!,
          'block': _targets['block']!,
          if (_uniform case 'node' || 'smart' || 'chain' || 'subscription')
            _uniform!: _targets[_uniform]!,
        };

  bool get _diverged => _uniform != null && _route.target != _uniform;

  Future<void> _save() async {
    final entries = normalizeRuleEntries(_payload.text, _type);
    if (widget.rule != null && entries.length != 1) {
      throw const FormatException('编辑现有规则时只填写一条匹配内容。');
    }
    if (_diverged && !_convert) {
      throw const FormatException('改用混合策略后，可以保存不同的分流目标。');
    }
    _route.validate();
    if (_uniform != null && _convert) {
      await widget.request('rules_set_strategy', {
        'id': widget.set['id'],
        'strategy': 'smart',
      });
      _uniform = null;
      _convert = false;
    }
    for (final entry in entries) {
      final saveKey = '$_type\n${_route.params}\n$_enabled\n$entry';
      if (widget.rule == null && _savedEntries.contains(saveKey)) continue;
      await widget.request('rules_save_item', {
        'input': {
          'set_id': widget.set['id'],
          'id': widget.rule?['id'],
          'rule_type': _type,
          'payload': entry,
          'ord': widget.rule?['ord'],
          'enabled': _enabled,
          ..._route.params,
        },
      });
      _savedEntries.add(saveKey);
    }
  }

  @override
  Widget build(BuildContext context) => RouteActionDialog(
    title: widget.rule == null ? '添加规则' : '编辑规则',
    onSave: _save,
    content: (context) {
      final suggestion = _suggestDomain(_payload.text, _type);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _RuleSelect(
            label: '匹配类型',
            value: _type,
            options: _ruleTypes,
            onChanged: (value) => setState(() => _type = value),
          ),
          TextField(
            controller: _payload,
            autofocus: true,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(
              labelText: '匹配内容',
              helperText: widget.rule != null
                  ? '填写一条匹配内容'
                  : _type == 'process' || _type == 'domain_keyword'
                      ? '每行一条'
                      : '可用空白分隔多条内容',
            ),
            onChanged: (_) => setState(() {}),
          ),
          if (suggestion != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(() => _payload.text = suggestion),
                child: Text('使用域名 $suggestion'),
              ),
            ),
          _TargetFields(
            input: _route,
            options: _targetOptions,
            nodes: widget.nodes,
            chains: widget.chains,
            subscriptions: widget.subscriptions,
            onChanged: () => setState(() {}),
          ),
          if (_uniform != null)
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _convert,
              title: const Text('将规则集改为混合策略'),
              subtitle: _diverged && !_convert
                  ? const Text('为这条规则选择不同目标时须启用混合策略。')
                  : null,
              onChanged: (value) => setState(() {
                _convert = value == true;
                if (!_targetOptions.containsKey(_route.target)) {
                  _route.target = _uniform!;
                }
              }),
            ),
          SwitchListTile(
            value: _enabled,
            contentPadding: EdgeInsets.zero,
            title: const Text('启用规则'),
            onChanged: (value) => setState(() => _enabled = value),
          ),
        ],
      );
    },
  );
}

final _domainLabel = RegExp(
  r'^[\p{L}\p{N}]([\p{L}\p{N}-]*[\p{L}\p{N}])?$',
  unicode: true,
);
final _ipv4Octet = RegExp(r'^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$');
final _ipv6Chars = RegExp(r'^[0-9a-f:.]+$', caseSensitive: false);
final _prefix = RegExp(r'^\d{1,3}$');
final _processPath = RegExp(r'[/\\:]');

bool _validDomain(String value) => value.length <= 253 &&
    value.split('.').every((label) => label.length <= 63 && _domainLabel.hasMatch(label));

String? _suggestDomain(String raw, String type) {
  final value = raw.trim();
  if (type != 'domain' && type != 'domain_suffix' && type != 'domain_keyword') return null;
  if (!value.contains('://') || RegExp(r'\s').hasMatch(value)) return null;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || !_validDomain(uri.host)) return null;
  return uri.host;
}

String? _normalizeCidr(String value) {
  final parts = value.split('/');
  if (parts.length > 2) return null;
  final ip = parts.first;
  final octets = ip.split('.');
  final v4 = octets.length == 4 && octets.every(_ipv4Octet.hasMatch);
  final v6 = ip.contains(':') && _ipv6Chars.hasMatch(ip) &&
      InternetAddress.tryParse(ip)?.type == InternetAddressType.IPv6;
  if (!v4 && !v6) return null;
  final maxBits = v4 ? 32 : 128;
  if (parts.length == 1) return '$ip/$maxBits';
  final bits = parts[1];
  return _prefix.hasMatch(bits) && int.parse(bits) <= maxBits ? value : null;
}

List<String> normalizeRuleEntries(String raw, String type) {
  final separator = type == 'process' || type == 'domain_keyword'
      ? RegExp(r'\r?\n')
      : RegExp(r'\s+');
  final entries = raw.split(separator).map((part) => part.trim())
      .where((part) => part.isNotEmpty);
  final values = <String>{};
  for (final entry in entries) {
    final normalized = switch (type) {
      'domain' || 'domain_suffix' => _validDomain(entry) ? entry : null,
      'ip_cidr' => _normalizeCidr(entry),
      'process' => _processPath.hasMatch(entry) ? null : entry,
      _ => entry,
    };
    if (normalized == null) throw FormatException('匹配内容格式有误　$entry');
    values.add(normalized);
  }
  if (values.isEmpty) throw const FormatException('请输入规则匹配内容。');
  return values.toList();
}
