import 'dart:async';

import 'package:flutter/material.dart';

import 'appearance.dart';
import 'service_status.dart';
import 'ui_motion.dart';

const _cardId = 'service-status-card';
const _dialogId = 'service-status-dialog';
const _closeId = 'service-status-close';
const _maxVisible = 4;
const _dash = '—';

enum _Copy {
  title('服务状态', 'Service status'),
  details('服务状态详情', 'Service status details'),
  open('打开服务状态详情', 'Open service status details'),
  close('关闭服务详情', 'Close service details'),
  caption('连通性与服务可用性', 'Connectivity & service availability'),
  scope(
    'Google、GitHub 检测连通性。ChatGPT 分别检测网页与合规接口，地区来自 Trace。Netflix 和哔哩哔哩的片目结果限于受测片目。请求经当前内核规则或直连。通用 HTTP 403 表示请求受限。',
    'Google and GitHub check connectivity. ChatGPT checks the website and compliance endpoint separately and reports the region from Trace. Netflix and Bilibili title results apply to the titles tested. Requests follow the current kernel rules or a direct connection. A generic HTTP 403 indicates a restricted request.',
  ),
  selection(
    '卡片展示 1–4 项服务，已选 {count}/4 项。',
    'Show 1–4 services on the card ({count}/4 selected).',
  ),
  onDemand(
    '路径变化及新增展示项时自动检测，可见且在线时每五分钟复测；切回窗口复用近期结果，暂时失败退避重试。',
    'Visible services refresh on route changes or when added, then every five minutes while visible and online. Returning to the window reuses recent results; temporary failures retry with backoff.',
  ),
  checkAll('全部检测', 'Check all'),
  allServices('全部服务', 'All services'),
  check('检测', 'Check'),
  retest('重测', 'Re-test'),
  checking('检测中…', 'Checking…'),
  checkService('检测 {name} 状态', 'Check {name} status'),
  showService('在卡片展示 {name}', 'Show {name} on the card'),
  showOnCard('卡片展示', 'Show on card'),
  latency('HTTP 响应延迟', 'HTTP response latency'),
  route('检测路径', 'Route'),
  kernelRules('当前内核规则', 'Current kernel rules'),
  direct('直连', 'Direct'),
  checked('检测时间', 'Checked'),
  checkKind('检测类型', 'Check type'),
  reachability('连通性', 'Connectivity'),
  availability('服务可用性', 'Service availability'),
  website('网页', 'Website'),
  compliance('合规接口', 'Compliance endpoint'),
  primaryTitle('主片目', 'Primary title'),
  alternateTitle('备用片目', 'Alternate title'),
  countrySelector('国家选择接口', 'Country selector endpoint'),
  regionProbe('地区探测接口', 'Region probe endpoint'),
  websiteRegionProbe('网页地区探测', 'Website region probe'),
  premium('Premium', 'Premium'),
  probeTarget('检测目标', 'Probe target'),
  region('地区', 'Region'),
  traceRegion('Trace 地区', 'Trace region'),
  regionRestricted('地区受限', 'Region restricted'),
  regionDenial('明确的地区拒绝', 'Explicit region denial'),
  notProvided('未提供', 'Not provided'),
  reason('判定原因', 'Reason'),
  regionReason('地区说明', 'Region details'),
  exitIp('出口 IP', 'Exit IP'),
  primary('主要请求', 'Primary request'),
  auxiliary('辅助请求（{count}）', 'Auxiliary requests ({count})'),
  matchedRule('匹配规则', 'Matched rule'),
  policyPath('策略路径', 'Policy path'),
  outbound('出站', 'Outbound'),
  matched('已匹配规则', 'Rule matched'),
  unconfirmed('尚未确认', 'Not yet confirmed'),
  unsupported('内核暂不支持路线证据', 'Route evidence is not supported by this kernel'),
  serviceResponse('服务回显', 'Service response'),
  pinnedProbe('按已匹配出站复测', 'Re-probed through the matched outbound'),
  sourceUnconfirmed('来源尚未确认', 'Source not yet confirmed'),
  cached('缓存结果', 'Cached'),
  failed('检测失败，可按需重试。', 'Check failed. Retry when needed.'),
  retained(
    '检测失败，已保留上次结果，可按需重试。',
    'Check failed. Previous result retained; retry when needed.',
  ),
  batchFailed(
    '部分检测失败，已有结果已保留，可重测对应服务。',
    'Some checks failed. Existing results have been retained; retry the affected services.',
  ),
  storageFailed(
    '展示选择本次有效，暂未能保存到本地。',
    'Display selection applies for now. Saving it locally failed.',
  );

  const _Copy(this.zh, this.en);

  final String zh;
  final String en;

  String text(BuildContext context) => _localized(context, (zh, en));
}

const _statuses = {
  'reachable': ('可达', 'Reachable'),
  'redirect': ('可达需跳转', 'Reachable · redirect required'),
  'restricted': ('HTTP 访问受限', 'HTTP access restricted'),
  'http_error': ('HTTP 错误', 'HTTP error'),
  'timeout': ('超时', 'Timed out'),
  'network_error': ('网络错误', 'Network error'),
  'available': ('可用', 'Available'),
  'unavailable': ('不可用', 'Unavailable'),
  'blocked': ('访问被阻止', 'Access blocked'),
  'disallowed_isp': ('不支持当前 ISP', 'ISP not allowed'),
  'unsupported_region': ('地区不支持', 'Unsupported region'),
  'originals_only': ('仅限自制内容', 'Originals only'),
  'coming_soon': ('即将上线', 'Coming soon'),
  'failed': ('无法判定', 'Inconclusive'),
};

const _reasons = {
  'response_too_large': ('响应超过大小限制', 'Response exceeds the size limit'),
  'unsupported_encoding': ('不支持的响应编码', 'Unsupported response encoding'),
  'invalid_response': ('服务响应无效', 'Invalid service response'),
  'unrecognized_response': ('未识别的服务响应', 'Unrecognized service response'),
  'expected_denial': ('探测入口的预期拒绝响应', 'Expected denial response from the probe endpoint'),
  'challenge': ('需要完成验证挑战', 'Verification challenge required'),
  'availability_requires_session': (
    '已获取地区，可用性需通过会话确认',
    'Region reported; a session is required to confirm availability',
  ),
  'unsafe_redirect': ('重定向目标超出允许范围', 'Redirect target is outside the allowed scope'),
  'redirect_loop': ('检测到重定向循环', 'Redirect loop detected'),
  'redirect_limit': ('已达重定向次数上限', 'Redirect limit reached'),
};

const _regionReasons = {
  'not_provided': ('服务未提供地区', 'Service did not provide a region'),
  'lookup_timeout': ('地区查询超时', 'Region lookup timed out'),
  'invalid_response': ('地区响应无效', 'Invalid region response'),
  'conflicting_region': ('服务响应提供的地区存在冲突', 'Service responses reported conflicting regions'),
};

String _localized(BuildContext context, (String, String) pair) =>
    Localizations.localeOf(context).languageCode == 'zh' ? pair.$1 : pair.$2;

String _latency(ServiceResult? result) {
  final value = result?.latencyMs;
  return value == null ? _dash : '$value ms';
}

String _checkedTime(BuildContext context, ServiceResult? result) {
  final value = result?.checkedAt;
  if (value == null || value.abs() > 8640000000000000) return _dash;
  final date = DateTime.fromMillisecondsSinceEpoch(value);
  final localizations = MaterialLocalizations.of(context);
  final time = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(date),
    alwaysUse24HourFormat: true,
  );
  final seconds = date.second.toString().padLeft(2, '0');
  return '${localizations.formatCompactDate(date)} $time:$seconds';
}

String? _provided(String? value) => value == null || value.isEmpty ? null : value;

_Copy? _mainCheckLabel(ServiceId id) => switch (id) {
  ServiceId.chatgpt => _Copy.website,
  ServiceId.netflix || ServiceId.bilibili => _Copy.primaryTitle,
  ServiceId.spotify => _Copy.countrySelector,
  ServiceId.claude => _Copy.regionProbe,
  ServiceId.gemini => _Copy.websiteRegionProbe,
  ServiceId.youtube => _Copy.premium,
  _ => null,
};

String _statusText(BuildContext context, ServiceId id, ServiceResult? result, bool pending) {
  if (pending) return _Copy.checking.text(context);
  final status = result?.status;
  final label = _statuses[status];
  if (label == null) return _dash;
  final restrictedByRegion = result?.reason == 'region_denial';
  if (id == ServiceId.chatgpt && !restrictedByRegion) {
    switch (status) {
      case 'reachable':
        return _localized(context, ('网页可达', 'Website reachable'));
      case 'redirect':
        return _localized(context, ('网页需跳转', 'Website redirect required'));
      case 'restricted':
        return _localized(context, ('网页访问受限', 'Website access restricted'));
    }
  }
  final scope = (_mainCheckLabel(id) ?? (restrictedByRegion ? _Copy.probeTarget : null))?.text(context);
  final state = restrictedByRegion ? _Copy.regionRestricted.text(context) : _localized(context, label);
  return scope == null ? state : '$scope: $state';
}

String? _visibleStatus(ServiceResult? result, bool pending) {
  if (pending) return null;
  return result?.reason == 'region_denial' ? 'restricted' : result?.status;
}

_Copy _checkLabel(ServiceCheckKind kind) => switch (kind) {
  ServiceCheckKind.compliance => _Copy.compliance,
  ServiceCheckKind.alternateTitle => _Copy.alternateTitle,
};

String _additionalCheckText(BuildContext context, ServiceAdditionalCheck check) {
  if (check.kind == ServiceCheckKind.compliance) {
    switch (check.status) {
      case 'restricted':
        return _localized(context, ('合规接口拒绝', 'Compliance endpoint denied'));
      case 'reachable':
        return _localized(context, ('合规接口可达', 'Compliance endpoint reachable'));
    }
  }
  final label = _statuses[check.status];
  final status = check.reason == 'region_denial'
      ? _Copy.regionRestricted.text(context)
      : label == null ? _dash : _localized(context, label);
  return '${_checkLabel(check.kind).text(context)}: $status';
}

Color _statusColor(BuildContext context, String? status) => switch (status) {
  'reachable' || 'available' => context.qualityGoodFg,
  'redirect' => context.colors.primary,
  'restricted' || 'http_error' || 'unavailable' || 'blocked' ||
  'disallowed_isp' || 'unsupported_region' || 'originals_only' ||
  'coming_soon' => context.qualityWarnFg,
  'timeout' || 'network_error' => context.qualityRiskFg,
  _ => context.colors.onSurfaceVariant,
};

class ServiceStatusCard extends StatelessWidget {
  const ServiceStatusCard({super.key, required this.monitor, this.maxWidth});

  final ServiceStatusMonitor monitor;
  final double? maxWidth;

  void _open(BuildContext context) {
    final reducedMotion = PreviewMotion.reduced(context);
    unawaited(showDialog<void>(
      context: context,
      requestFocus: true,
      animationStyle: PreviewMotion.dialogStyle(context),
      builder: (context) => PreviewMotionScope.maybeOf(context) != null
          ? _ServiceDetails(monitor: monitor)
          : MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reducedMotion),
              child: _ServiceDetails(monitor: monitor),
            ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(22);
    return Semantics(
      key: const ValueKey(_cardId),
      identifier: _cardId,
      label: _Copy.open.text(context),
      button: true,
      explicitChildNodes: true,
      onTap: () => _open(context),
      child: Material(
        color: Theme.of(context).cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: context.isDark ? BorderSide.none : BorderSide(color: context.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          excludeFromSemantics: true,
          borderRadius: radius,
          onTap: () => _open(context),
          child: ListenableBuilder(
            listenable: monitor,
            builder: (context, _) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              child: _CardContents(
                monitor: monitor,
                maxWidth: maxWidth == null ? null : maxWidth! - 32,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CardContents extends StatelessWidget {
  const _CardContents({required this.monitor, this.maxWidth});

  final ServiceStatusMonitor monitor;
  final double? maxWidth;

  Widget _grid(BuildContext context, double availableWidth) {
    const gap = 8.0;
    final wide = availableWidth >= 380 &&
        MediaQuery.textScalerOf(context).scale(13) <= 16;
    final width = wide ? (availableWidth - gap) / 2 : availableWidth;
    return Wrap(
      spacing: gap,
      runSpacing: gap,
      children: [
        for (final id in monitor.visibleIds)
          SizedBox(
            key: ValueKey('service-status-summary-${id.name}'),
            width: width,
            child: _ServiceSummary(
              id: id,
              result: monitor.results[id],
              pending: monitor.pending.contains(id),
              failed: monitor.errors.contains(id),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final muted = context.colors.onSurfaceVariant;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: PanelLabel(_Copy.title.text(context), Icons.task_alt_rounded)),
            Icon(Icons.north_east_rounded, size: 15, color: muted),
          ],
        ),
        const SizedBox(height: 8),
        if (maxWidth != null)
          _grid(context, maxWidth!)
        else
          LayoutBuilder(
            builder: (context, constraints) => _grid(context, constraints.maxWidth),
          ),
        const SizedBox(height: 8),
        Text(_Copy.caption.text(context), style: TextStyle(fontSize: 11, color: muted)),
        if (monitor.errors.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: _Feedback(_Copy.failed.text(context), error: true),
          ),
      ],
    );
  }
}

class _ServiceSummary extends StatelessWidget {
  const _ServiceSummary({required this.id, required this.result, required this.pending, required this.failed});

  final ServiceId id;
  final ServiceResult? result;
  final bool pending;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final status = _visibleStatus(result, pending);
    final text = _statusText(context, id, result, pending);
    final region = result?.region ?? _dash;
    final latency = _latency(result);
    final showStatus = _mainCheckLabel(id) != null;
    final showLatency = showStatus && result?.latencyMs != null &&
        (status == 'reachable' || status == 'redirect' || status == 'available');
    final showRegion = showStatus && id != ServiceId.chatgpt &&
        status == 'available' && result?.region != null;
    final summary = showStatus ? text : switch (status) {
      'available' => '$region · $latency',
      'reachable' || 'redirect' when result?.latencyMs != null => latency,
      _ => text,
    };
    final tone = _statusColor(context, status);
    final ip = _provided(result?.primary?.exitIp);
    final additionalChecks = result?.additionalChecks ?? const [];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.isDark
            ? context.colors.surface
            : context.colors.surfaceContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: _ServiceName(id)),
                const SizedBox(width: 6),
                Flexible(
                  child: Tooltip(
                    message: text,
                    excludeFromSemantics: true,
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 4,
                      children: [
                        if (failed)
                          Text(
                            '!',
                            semanticsLabel: _Copy.failed.text(context),
                            style: TextStyle(color: context.colors.error, fontWeight: FontWeight.bold),
                          ),
                        if (pending)
                          SizedBox.square(
                            dimension: 9,
                            child: PreviewMotion.loops(context)
                                ? CircularProgressIndicator(strokeWidth: 1.5, color: context.colors.primary)
                                : Icon(Icons.circle_outlined, size: 9, color: context.colors.primary),
                          )
                        else if (status != null)
                          Icon(Icons.circle, size: 5, color: tone),
                        Text(
                          summary,
                          textAlign: TextAlign.end,
                          semanticsLabel: !showStatus && status == 'available'
                              ? '$text, ${_Copy.region.text(context)} $region, ${_Copy.latency.text(context)} $latency'
                              : summary != text ? '$text, ${_Copy.latency.text(context)} $latency' : null,
                          style: TextStyle(color: tone, fontSize: 12, fontFeatures: numeric),
                        ),
                        if (showLatency || showRegion)
                          Text(
                            [if (showRegion) region, if (showLatency) latency].join(' · '),
                            semanticsLabel: [
                              if (showRegion) '${_Copy.region.text(context)}: $region',
                              if (showLatency) '${_Copy.latency.text(context)}: $latency',
                            ].join(', '),
                            style: TextStyle(color: tone, fontSize: 12, fontFeatures: numeric),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            if (!pending)
              for (final check in additionalChecks)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    _additionalCheckText(context, check),
                    style: TextStyle(color: _statusColor(context, check.status), fontSize: 12),
                  ),
                ),
            if (ip != null) ...[
              const SizedBox(height: 3),
              Text(
                '${_Copy.exitIp.text(context)}: $ip',
                style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 11, fontFeatures: numeric),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ServiceName extends StatelessWidget {
  const _ServiceName(this.id);

  final ServiceId id;

  @override
  Widget build(BuildContext context) {
    final icon = switch (id) {
      ServiceId.google => Icons.g_mobiledata,
      ServiceId.github => Icons.code_rounded,
      ServiceId.youtube => Icons.smart_display_outlined,
      ServiceId.chatgpt => Icons.hub_outlined,
      ServiceId.claude => Icons.auto_awesome,
      ServiceId.gemini => Icons.star_outline_rounded,
      ServiceId.netflix => Icons.movie_outlined,
      ServiceId.disney => Icons.theaters_outlined,
      ServiceId.prime => Icons.play_arrow_rounded,
      ServiceId.spotify => Icons.graphic_eq_rounded,
      ServiceId.tiktok => Icons.music_note_outlined,
      ServiceId.discord => Icons.sports_esports_outlined,
      ServiceId.bilibili => Icons.live_tv_rounded,
    };
    return Row(
      children: [
        Icon(icon, size: 17, color: context.colors.onSurfaceVariant),
        const SizedBox(width: 6),
        Flexible(child: Text(id.title, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
      ],
    );
  }
}

class _ServiceDetails extends StatelessWidget {
  const _ServiceDetails({required this.monitor});

  final ServiceStatusMonitor monitor;

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(16),
    constraints: const BoxConstraints(maxWidth: 800),
    backgroundColor: Theme.of(context).cardColor,
    surfaceTintColor: Colors.transparent,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: BorderSide(color: context.colors.outline),
    ),
    clipBehavior: Clip.antiAlias,
    child: Semantics(
      key: const ValueKey(_dialogId),
      identifier: _dialogId,
      explicitChildNodes: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    namesRoute: true,
                    child: Text(_Copy.details.text(context), style: Theme.of(context).textTheme.titleLarge),
                  ),
                ),
                Semantics(
                  identifier: _closeId,
                  child: IconButton(
                    key: const ValueKey(_closeId),
                    autofocus: true,
                    tooltip: _Copy.close.text(context),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: context.colors.outline),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: ListenableBuilder(
                listenable: monitor,
                builder: (context, _) => _DetailContents(monitor: monitor),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _DetailContents extends StatelessWidget {
  const _DetailContents({required this.monitor});

  final ServiceStatusMonitor monitor;

  @override
  Widget build(BuildContext context) {
    final busy = monitor.pending.isNotEmpty;
    final visible = monitor.visibleIds;
    final feedback = monitor.storageFailed
        ? _Copy.storageFailed
        : monitor.errors.isNotEmpty ? _Copy.batchFailed : _Copy.onDemand;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(
          _Copy.scope.text(context),
          style: TextStyle(color: context.colors.onSurfaceVariant, fontSize: 13, height: 1.5),
        ),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 4,
          children: [
            Text(_Copy.selection.text(context).replaceFirst('{count}', '${visible.length}')),
            Semantics(
              identifier: 'service-status-check-all',
              child: OutlinedButton(
                key: const ValueKey('service-status-check-all'),
                onPressed: busy || !monitor.enabled
                    ? null : () => unawaited(monitor.request(ServiceId.values)),
                child: Text((busy ? _Copy.checking : _Copy.checkAll).text(context)),
              ),
            ),
          ],
        ),
        _Feedback(feedback.text(context), error: feedback != _Copy.onDemand),
        Semantics(
          label: _Copy.allServices.text(context),
          container: true,
          explicitChildNodes: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              for (final id in ServiceId.values)
                _DetailRow(key: ValueKey('service-status-row-${id.name}'), id: id, monitor: monitor),
            ],
          ),
        ),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({super.key, required this.id, required this.monitor});

  final ServiceId id;
  final ServiceStatusMonitor monitor;

  @override
  Widget build(BuildContext context) {
    final result = monitor.results[id];
    final pending = monitor.pending.contains(id);
    final checked = monitor.visibleIds.contains(id);
    final canToggle = checked ? monitor.visibleIds.length > 1 : monitor.visibleIds.length < _maxVisible;
    final auxiliary = result?.auxiliary.toList(growable: false) ?? const <ServiceRoute>[];
    final reason = _reasons[result?.reason];
    final reasonText = result?.reason == 'region_denial'
        ? _Copy.regionDenial.text(context)
        : reason == null ? null : _localized(context, reason);
    final regionReason = _regionReasons[result?.regionReason];
    final kind = switch (result?.checkKind) {
      'reachability' => _Copy.reachability,
      'availability' => _Copy.availability,
      _ => _Copy.notProvided,
    };
    final region = _provided(result?.region) ?? _Copy.notProvided.text(context);
    final route = result == null
        ? _dash
        : (result.viaProxy ? _Copy.kernelRules : _Copy.direct).text(context);
    final http = result?.httpStatus?.toString() ?? _dash;
    final regionLabel = id == ServiceId.chatgpt ? _Copy.traceRegion : _Copy.region;
    final target = _mainCheckLabel(id)?.text(context);
    final httpLabel = target == null ? 'HTTP' : '$target HTTP';
    final additionalChecks = result?.additionalChecks ?? const [];
    final muted = context.colors.onSurfaceVariant;
    final state = Text(
      _statusText(context, id, result, pending),
      style: TextStyle(fontSize: 12, color: _statusColor(context, _visibleStatus(result, pending))),
    );
    final latency = Text(
      _latency(result),
      semanticsLabel: '${_Copy.latency.text(context)}: ${_latency(result)}',
      style: TextStyle(fontSize: 12, color: muted, fontFeatures: numeric),
    );
    final checkId = 'service-status-check-${id.name}';
    final check = Semantics(
      identifier: checkId,
      child: OutlinedButton(
        key: ValueKey(checkId),
        onPressed: monitor.pending.isNotEmpty || !monitor.enabled
            ? null : () => unawaited(monitor.request([id])),
        child: Text(
          (pending ? _Copy.checking : result == null ? _Copy.check : _Copy.retest).text(context),
          semanticsLabel: _Copy.checkService.text(context).replaceFirst('{name}', id.title),
        ),
      ),
    );

    return Semantics(
      identifier: 'service-status-row-${id.name}',
      explicitChildNodes: true,
      child: DecoratedBox(
        decoration: BoxDecoration(color: context.colors.surfaceContainer, borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 490 && MediaQuery.textScalerOf(context).scale(13) <= 16;
                  if (wide) {
                    return Row(
                      spacing: 12,
                      children: [Expanded(child: _ServiceName(id)), Expanded(child: state), latency, check],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 4,
                    children: [
                      Row(spacing: 8, children: [Expanded(child: _ServiceName(id)), Flexible(child: check)]),
                      Row(spacing: 8, children: [Expanded(child: state), Flexible(child: latency)]),
                    ],
                  );
                },
              ),
              DefaultTextStyle.merge(
                style: TextStyle(color: muted, fontSize: 12, height: 1.4),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text('${_Copy.checkKind.text(context)}: ${kind.text(context)}'),
                    Text('${regionLabel.text(context)}: $region'),
                    Text('$httpLabel: $http'),
                    Text('${_Copy.route.text(context)}: $route'),
                    Text('${_Copy.checked.text(context)}: ${_checkedTime(context, result)}'),
                    _ShowOnCard(
                      id: id,
                      value: checked,
                      onChanged: canToggle ? (_) => unawaited(monitor.toggleVisible(id)) : null,
                    ),
                  ],
                ),
              ),
              for (final additional in additionalChecks)
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    Text(
                      _additionalCheckText(context, additional),
                      style: TextStyle(fontSize: 12, color: _statusColor(context, additional.status)),
                    ),
                    Text(
                      '${_checkLabel(additional.kind).text(context)} HTTP: ${additional.httpStatus ?? _dash}',
                      style: TextStyle(fontSize: 12, color: muted, fontFeatures: numeric),
                    ),
                    if (additional.reason == 'region_denial')
                      Text(
                        '${_Copy.reason.text(context)}: ${_Copy.regionDenial.text(context)}',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                  ],
                ),
              Text(_Copy.primary.text(context), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
              _RouteEvidence(route: result?.primary),
              if (auxiliary.isNotEmpty) _AuxiliaryEvidence(id: id, routes: auxiliary),
              if (reasonText != null) Text('${_Copy.reason.text(context)}: $reasonText', style: TextStyle(color: muted, fontSize: 12)),
              if (regionReason != null) Text('${_Copy.regionReason.text(context)}: ${_localized(context, regionReason)}', style: TextStyle(color: muted, fontSize: 12)),
              if (monitor.errors.contains(id)) _Feedback((result == null ? _Copy.failed : _Copy.retained).text(context), error: true),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShowOnCard extends StatelessWidget {
  const _ShowOnCard({required this.id, required this.value, required this.onChanged});

  final ServiceId id;
  final bool value;
  final ValueChanged<bool?>? onChanged;

  @override
  Widget build(BuildContext context) {
    final controlId = 'service-status-show-${id.name}';
    return Semantics(
      identifier: controlId,
      label: _Copy.showService.text(context).replaceFirst('{name}', id.title),
      child: InkWell(
        canRequestFocus: false,
        excludeFromSemantics: true,
        borderRadius: BorderRadius.circular(8),
        onTap: onChanged == null ? null : () => onChanged!(!value),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(key: ValueKey(controlId), value: value, onChanged: onChanged),
            Flexible(child: ExcludeSemantics(child: Text(_Copy.showOnCard.text(context)))),
            const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

class _RouteEvidence extends StatelessWidget {
  const _RouteEvidence({required this.route});

  final ServiceRoute? route;

  @override
  Widget build(BuildContext context) {
    final unknown = _Copy.unconfirmed.text(context);
    final match = switch (route?.matchStatus) {
      'matched' => _Copy.matched,
      'unsupported' => _Copy.unsupported,
      _ => _Copy.unconfirmed,
    };
    final source = switch (route?.exitSource) {
      'service_response' => _Copy.serviceResponse,
      'pinned_outbound_probe' => _Copy.pinnedProbe,
      _ => _Copy.sourceUnconfirmed,
    };
    final host = _provided(route?.host);
    final ip = _provided(route?.exitIp);
    final rule = [_provided(route?.rule), _provided(route?.rulePayload)].whereType<String>().join(': ');
    final path = route?.chains.join(' → ');
    final muted = context.colors.onSurfaceVariant;
    final values = <(_Copy, String, String?)>[
      (_Copy.exitIp, ip ?? unknown, ip == null ? null : [
        source.text(context),
        if (route?.exitCached == true) _Copy.cached.text(context),
      ].join(' · ')),
      (_Copy.matchedRule, _provided(rule) ?? unknown, null),
      (_Copy.policyPath, _provided(path) ?? unknown, null),
      (_Copy.outbound, _provided(route?.outboundTag) ?? unknown, null),
    ];
    return DefaultTextStyle.merge(
      style: const TextStyle(fontSize: 12, height: 1.4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 3,
        children: [
          Text([if (host != null) host, match.text(context)].join(' · '), style: TextStyle(color: muted)),
          for (final (label, value, note) in values)
            Text.rich(
              TextSpan(children: [
                TextSpan(text: '${label.text(context)}: ', style: TextStyle(color: muted)),
                TextSpan(text: value, style: const TextStyle(fontFeatures: numeric)),
                if (note != null) TextSpan(text: ' · $note', style: TextStyle(color: muted)),
              ]),
            ),
        ],
      ),
    );
  }
}

class _AuxiliaryEvidence extends StatefulWidget {
  const _AuxiliaryEvidence({required this.id, required this.routes});

  final ServiceId id;
  final List<ServiceRoute> routes;

  @override
  State<_AuxiliaryEvidence> createState() => _AuxiliaryEvidenceState();
}

class _AuxiliaryEvidenceState extends State<_AuxiliaryEvidence> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final controlId = 'service-status-auxiliary-${widget.id.name}';
    final motion = PreviewMotion.duration(context, PreviewMotion.dialog);
    final label = _Copy.auxiliary.text(context).replaceFirst('{count}', '${widget.routes.length}');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          identifier: controlId,
          expanded: _expanded,
          child: TextButton(
            key: ValueKey(controlId),
            onPressed: () => setState(() => _expanded = !_expanded),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                AnimatedRotation(
                  turns: _expanded ? 0.25 : 0,
                  duration: motion,
                  child: const Icon(Icons.chevron_right_rounded, size: 16),
                ),
                Flexible(child: Text(label)),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: motion,
          curve: Curves.easeInOut,
          alignment: AlignmentDirectional.topStart,
          child: _expanded
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final route in widget.routes)
                      Container(
                        margin: const EdgeInsetsDirectional.only(start: 12, top: 6),
                        padding: const EdgeInsetsDirectional.only(start: 10),
                        decoration: BoxDecoration(
                          border: BorderDirectional(start: BorderSide(color: context.colors.outline, width: 2)),
                        ),
                        child: _RouteEvidence(route: route),
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

class _Feedback extends StatelessWidget {
  const _Feedback(this.message, {required this.error});

  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Text(
      message,
      style: TextStyle(
        color: error ? context.colors.error : context.colors.onSurfaceVariant,
        fontSize: 12,
        height: 1.4,
      ),
    ),
  );
}
