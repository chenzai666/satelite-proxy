import 'backend.dart';

enum NodeGroupBy {
  defaultOrder('default', '平铺', 'Flat'),
  sub('sub', '按订阅', 'By profile'),
  proto('proto', '按协议', 'By protocol'),
  country('country', '按地区', 'By region');

  const NodeGroupBy(this.wire, this.zh, this.en);

  final String wire;
  final String zh;
  final String en;

  String label({required bool english}) => english ? en : zh;

  static NodeGroupBy fromWire(Object? value) => switch (value) {
    'sub' => NodeGroupBy.sub,
    'proto' => NodeGroupBy.proto,
    'country' => NodeGroupBy.country,
    _ => NodeGroupBy.defaultOrder,
  };
}

class NodeGroup {
  const NodeGroup({
    required this.key,
    required this.label,
    required this.nodes,
    this.flag,
  });

  final String key;
  final String label;
  final String? flag;
  final List<ProxyNode> nodes;
}

class _Region {
  const _Region(this.id, this.zh, this.en, this.flag, [this.aliases = const []]);

  final String id;
  final String zh;
  final String en;
  final String flag;
  final List<String> aliases;
}

const _regions = <_Region>[
  _Region('HK', '中国香港', 'Hong Kong', '🇭🇰', ['香港', 'HKG', 'hongkong']),
  _Region('TW', '中国台湾', 'Taiwan', '🇹🇼', ['台湾', '台北', '新北', '桃园', '高雄', 'TWN', 'taipei', 'taiwan']),
  _Region('JP', '日本', 'Japan', '🇯🇵', ['东京', '大阪', '埼玉', '名古屋', 'JPN', 'tokyo', 'osaka', 'japan']),
  _Region('SG', '新加坡', 'Singapore', '🇸🇬', ['狮城', 'SGP', 'singapore']),
  _Region('US', '美国', 'United States', '🇺🇸', ['洛杉矶', '圣何塞', '西雅图', '纽约', '芝加哥', '凤凰城', '达拉斯', '硅谷', '弗吉尼亚', '费利蒙', '圣克拉拉', '波特兰', 'USA', 'united states', 'america', 'los angeles', 'san jose', 'seattle', 'new york', 'dallas', 'chicago', 'phoenix']),
  _Region('KR', '韩国', 'South Korea', '🇰🇷', ['首尔', '春川', 'KOR', 'seoul', 'korea']),
  _Region('GB', '英国', 'United Kingdom', '🇬🇧', ['伦敦', '英伦', 'UK', 'GBR', 'britain', 'england', 'london', 'united kingdom']),
  _Region('DE', '德国', 'Germany', '🇩🇪', ['法兰克福', '柏林', 'DEU', 'germany', 'frankfurt', 'berlin']),
  _Region('FR', '法国', 'France', '🇫🇷', ['巴黎', 'FRA', 'france', 'paris']),
  _Region('CA', '加拿大', 'Canada', '🇨🇦', ['多伦多', '温哥华', 'CAN', 'canada', 'toronto', 'vancouver']),
  _Region('AU', '澳大利亚', 'Australia', '🇦🇺', ['悉尼', '墨尔本', 'AUS', 'australia', 'sydney', 'melbourne']),
  _Region('NZ', '新西兰', 'New Zealand', '🇳🇿', ['NZL', 'new zealand']),
  _Region('RU', '俄罗斯', 'Russia', '🇷🇺', ['莫斯科', '圣彼得堡', 'RUS', 'russia', 'moscow']),
  _Region('IN', '印度', 'India', '🇮🇳', ['孟买', 'IND', 'india', 'mumbai']),
  _Region('TR', '土耳其', 'Turkey', '🇹🇷', ['伊斯坦布尔', 'TUR', 'turkey', 'istanbul']),
  _Region('MY', '马来西亚', 'Malaysia', '🇲🇾', ['MYS', 'malaysia']),
  _Region('TH', '泰国', 'Thailand', '🇹🇭', ['曼谷', 'THA', 'thailand', 'bangkok']),
  _Region('VN', '越南', 'Vietnam', '🇻🇳', ['VNM', 'vietnam']),
  _Region('PH', '菲律宾', 'Philippines', '🇵🇭', ['PHL', 'philippines']),
  _Region('ID', '印度尼西亚', 'Indonesia', '🇮🇩', ['雅加达', 'IDN', 'indonesia', 'jakarta']),
  _Region('BR', '巴西', 'Brazil', '🇧🇷', ['BRA', 'brazil']),
  _Region('AR', '阿根廷', 'Argentina', '🇦🇷', ['ARG', 'argentina']),
  _Region('NL', '荷兰', 'Netherlands', '🇳🇱', ['阿姆斯特丹', 'NLD', 'netherlands', 'holland', 'amsterdam']),
  _Region('ES', '西班牙', 'Spain', '🇪🇸', ['ESP', 'spain']),
  _Region('IT', '意大利', 'Italy', '🇮🇹', ['米兰', 'ITA', 'italy', 'milan']),
  _Region('CH', '瑞士', 'Switzerland', '🇨🇭', ['苏黎世', 'CHE', 'switzerland', 'zurich']),
  _Region('SE', '瑞典', 'Sweden', '🇸🇪', ['SWE', 'sweden', 'stockholm']),
  _Region('NO', '挪威', 'Norway', '🇳🇴', ['NOR', 'norway']),
  _Region('FI', '芬兰', 'Finland', '🇫🇮', ['FIN', 'finland']),
  _Region('DK', '丹麦', 'Denmark', '🇩🇰', ['DNK', 'denmark']),
  _Region('PL', '波兰', 'Poland', '🇵🇱', ['华沙', 'POL', 'poland', 'warsaw']),
  _Region('UA', '乌克兰', 'Ukraine', '🇺🇦', ['UKR', 'ukraine', 'kyiv']),
  _Region('AE', '阿联酋', 'UAE', '🇦🇪', ['迪拜', 'ARE', 'uae', 'emirates', 'dubai']),
  _Region('SA', '沙特', 'Saudi Arabia', '🇸🇦', ['利雅得', 'SAU', 'saudi']),
  _Region('IL', '以色列', 'Israel', '🇮🇱', ['ISR', 'israel']),
  _Region('MX', '墨西哥', 'Mexico', '🇲🇽', ['MEX', 'mexico']),
  _Region('CL', '智利', 'Chile', '🇨🇱', ['CHL', 'chile']),
  _Region('ZA', '南非', 'South Africa', '🇿🇦', ['ZAF', 'south africa']),
  _Region('EG', '埃及', 'Egypt', '🇪🇬', ['开罗', 'EGY', 'egypt', 'cairo']),
  _Region('CN', '中国', 'China', '🇨🇳', ['上海', '北京', '广州', '深圳', 'CHN', 'china', 'shanghai', 'beijing']),
  _Region('MO', '澳门', 'Macau', '🇲🇴', ['MAC', 'macau', 'macao']),
  _Region('AT', '奥地利', 'Austria', '🇦🇹', ['维也纳', 'AUT', 'austria', 'vienna']),
  _Region('BE', '比利时', 'Belgium', '🇧🇪', ['BEL', 'belgium']),
  _Region('PT', '葡萄牙', 'Portugal', '🇵🇹', ['PRT', 'portugal']),
  _Region('CZ', '捷克', 'Czechia', '🇨🇿', ['CZE', 'czech']),
  _Region('IE', '爱尔兰', 'Ireland', '🇮🇪', ['IRL', 'ireland']),
  _Region('RO', '罗马尼亚', 'Romania', '🇷🇴', ['ROU', 'romania']),
  _Region('BG', '保加利亚', 'Bulgaria', '🇧🇬', ['BGR', 'bulgaria']),
  _Region('HU', '匈牙利', 'Hungary', '🇭🇺', ['布达佩斯', 'HUN', 'hungary', 'budapest']),
  _Region('GR', '希腊', 'Greece', '🇬🇷', ['GRC', 'greece']),
  _Region('LU', '卢森堡', 'Luxembourg', '🇱🇺', ['LUX', 'luxembourg']),
];

final _regionById = <String, _Region>{
  for (final r in _regions) r.id: r,
};

final _latinTokenRe = RegExp(r'[A-Za-z]+');
final _cjkRe = RegExp(r'[\u4e00-\u9fff]');

({String id, String label, String? flag}) _detectRegion(String name, bool english) {
  // Tier 1: Regional-indicator flag emoji pair
  final runes = name.runes.toList(growable: false);
  for (var i = 0; i + 1 < runes.length; i++) {
    final a = runes[i];
    final b = runes[i + 1];
    if (a >= 0x1F1E6 && a <= 0x1F1FF && b >= 0x1F1E6 && b <= 0x1F1FF) {
      final code = String.fromCharCodes([
        65 + (a - 0x1F1E6),
        65 + (b - 0x1F1E6),
      ]);
      final flag = String.fromCharCodes([a, b]);
      final region = _regionById[code];
      return (
        id: code,
        label: region != null ? (english ? region.en : region.zh) : code,
        flag: region?.flag ?? flag,
      );
    }
  }

  // Tier 2: Chinese keyword substring
  for (final region in _regions) {
    if (name.contains(region.zh)) {
      return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
    }
    for (final alias in region.aliases) {
      if (_cjkRe.hasMatch(alias) && name.contains(alias)) {
        return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
      }
    }
  }

  // Tier 3: English word / phrase match
  final tokens = _latinTokenRe.allMatches(name).map((m) => m.group(0)!).toList(growable: false);
  final lowerJoined = ' ${tokens.map((t) => t.toLowerCase()).join(' ')} ';
  for (final region in _regions) {
    final enLower = region.en.toLowerCase();
    if (lowerJoined.contains(' $enLower ')) {
      return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
    }
    for (final alias in region.aliases) {
      if (_cjkRe.hasMatch(alias)) continue;
      if (alias.length == 2 || alias.length == 3 && alias == alias.toUpperCase()) continue;
      if (lowerJoined.contains(' ${alias.toLowerCase()} ')) {
        return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
      }
    }
  }

  // Tier 4: ISO alpha-2 (strict uppercase) or alpha-3 (case-insensitive)
  for (final token in tokens) {
    if (token.length == 2 && token == token.toUpperCase()) {
      final region = _regionById[token] ?? (token == 'UK' ? _regionById['GB'] : null);
      if (region != null) {
        return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
      }
    }
    if (token.length == 3) {
      final upper = token.toUpperCase();
      for (final region in _regions) {
        if (region.aliases.contains(upper)) {
          return (id: region.id, label: english ? region.en : region.zh, flag: region.flag);
        }
      }
    }
  }

  return (id: 'OTHER', label: english ? 'Other' : '其他地区', flag: null);
}

List<NodeGroup> groupNodes(
  List<ProxyNode> nodes,
  NodeGroupBy by, {
  required bool english,
}) {
  if (by == NodeGroupBy.defaultOrder || nodes.isEmpty) {
    return [
      NodeGroup(
        key: 'all',
        label: english ? 'All nodes' : '全部节点',
        nodes: nodes,
      ),
    ];
  }

  final groups = <String, ({String label, String? flag, List<ProxyNode> nodes})>{};
  for (final node in nodes) {
    final (String key, String label, String? flag) = switch (by) {
      NodeGroupBy.sub => (
        'sub:${node.subscriptionId ?? node.subscription ?? '_manual'}',
        node.subscription ?? (english ? 'Manual nodes' : '手动节点'),
        null,
      ),
      NodeGroupBy.proto => (
        'proto:${(node.protocol ?? 'unknown').toLowerCase()}',
        (node.protocol ?? 'unknown').toUpperCase(),
        null,
      ),
      NodeGroupBy.country => () {
        final region = _detectRegion(node.name, english);
        return ('country:${region.id}', region.label, region.flag);
      }(),
      NodeGroupBy.defaultOrder => ('all', '', null),
    };
    final entry = groups.putIfAbsent(
      key,
      () => (label: label, flag: flag, nodes: <ProxyNode>[]),
    );
    entry.nodes.add(node);
  }

  final result = [
    for (final entry in groups.entries)
      NodeGroup(
        key: entry.key,
        label: entry.value.label,
        flag: entry.value.flag,
        nodes: List.unmodifiable(entry.value.nodes),
      ),
  ];

  if (by == NodeGroupBy.country) {
    result.sort((a, b) {
      if (a.key == 'country:OTHER') return 1;
      if (b.key == 'country:OTHER') return -1;
      final byCount = b.nodes.length.compareTo(a.nodes.length);
      return byCount != 0 ? byCount : a.label.compareTo(b.label);
    });
  }
  return result;
}
