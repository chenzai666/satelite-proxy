import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'exit_lookup.dart';

class ExitInfoPanel extends StatelessWidget {
  const ExitInfoPanel({super.key, required this.lookup});

  final ExitLookup lookup;

  @override
  Widget build(BuildContext context) {
    final data = lookup.metadata;
    final organization = data?.organization;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (data != null && data.showType)
              Tag(
                data.typeLabel,
                background: context.neutralPillBg,
                color: context.neutralPillFg,
              ),
            if (data != null && (data.showType || data.ipQuality == 'risky'))
              switch (data.ipQuality) {
                'good' => Tag(
                    '质量 ${data.qualityLabel}',
                    background: context.qualityGoodBg,
                    color: context.qualityGoodFg,
                  ),
                'risky' => Tag(
                    '质量 ${data.qualityLabel}',
                    background: context.qualityRiskBg,
                    color: context.qualityRiskFg,
                  ),
                _ => Tag(
                    '质量 ${data.qualityLabel}',
                    background: context.neutralPillBg,
                    color: context.neutralPillFg,
                  ),
              },
            Material(
              color: context.neutralPillBg,
              borderRadius: BorderRadius.circular(999),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => showDialog<void>(
                  context: context, builder: (_) => _ExitDetails(lookup: lookup),
                ),
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.north_east_rounded, size: 12.5, color: context.colors.primary),
                      const SizedBox(width: 4),
                      Text(
                        'IP 信息',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: context.colors.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (lookup.checkingMetadata)
              Text(
                '查询中…',
                style: TextStyle(fontSize: 11.5, color: context.colors.onSurfaceVariant),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Text(
              '组织',
              style: TextStyle(fontSize: 11.5, color: context.colors.onSurfaceVariant),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: SelectableText(
                organization ?? '—',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            if (organization != null)
              _CopyValue(value: organization, tooltip: '复制完整组织名称'),
          ],
        ),
      ],
    );
  }
}

class _ExitDetails extends StatelessWidget {
  const _ExitDetails({required this.lookup});

  final ExitLookup lookup;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: lookup,
    builder: (context, _) {
      final info = lookup.info;
      final data = lookup.metadata;
      final timestamp = info?.checkedAt;
      final checked = timestamp == null ? null : DateTime.fromMillisecondsSinceEpoch(timestamp);
      final localizations = MaterialLocalizations.of(context);
      final when = checked == null ? null :
          '${localizations.formatCompactDate(checked)} '
          '${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(checked), alwaysUse24HourFormat: true)}:'
          '${checked.second.toString().padLeft(2, '0')}';
      final rows = <(String, String?)>[
        ('IP', info?.ip),
        ('出口检测来源', info?.source),
        ('出口检测时间', when),
        ('组织', data?.organization),
        ('运营商', data?.isp),
        ('ASN', data?.asn),
        ('网络类型', data?.typeLabel ?? '未知'),
        ('质量', data?.qualityLabel ?? '未知'),
        ('IP 风险', data?.riskLabel ?? '未知'),
        ('风险评分', data?.riskScore == null ? null : '${data!.riskScore} / 100'),
        ('风险来源', data?.riskSource),
        ('VPN / Proxy / Tor / Abuse', data?.flags.join(' / ')),
        ('资料来源', data?.source),
      ];
      return AlertDialog(
        title: const Text('IP 信息'),
        scrollable: true,
        content: SizedBox(
          width: 510,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value) in rows)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 120, child: Text(label)),
                      const SizedBox(width: 10),
                      Expanded(child: SelectableText(value ?? '—')),
                      if (label == '出口检测来源' && value != null)
                        _CopyValue(value: value, tooltip: '复制检测 URL'),
                    ],
                  ),
                ),
              const SizedBox(height: 12),
              const Text('按批次通过 HTTPS 查询 ident.me、IPQuery、IPLocate、ipapi.is、proxycheck.io。'
                  '类型、质量和评分采用当前 IP 的资料。'),
              if (lookup.metadataFailed)
                Text('IP 信息暂不可用', style: TextStyle(color: context.colors.error)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: info == null || lookup.checkingMetadata ? null : lookup.refreshMetadata,
            child: Text(lookup.checkingMetadata ? '查询中…' : '重新查询 IP 信息'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      );
    },
  );
}

class _CopyValue extends StatelessWidget {
  const _CopyValue({required this.value, required this.tooltip});

  final String value, tooltip;

  Future<void> _copy(BuildContext context) async {
    var message = '已复制';
    try {
      await Clipboard.setData(ClipboardData(text: value));
    } on PlatformException {
      message = '复制失败，请手动选择文本';
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) => IconButton(
    onPressed: () => _copy(context),
    tooltip: tooltip,
    icon: const Icon(Icons.copy_outlined, size: 15),
    constraints: const BoxConstraints.tightFor(width: 26, height: 26),
    padding: EdgeInsets.zero,
    visualDensity: VisualDensity.compact,
  );
}
