import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'appearance.dart';
import 'backend.dart';
import 'preview_controller.dart';
import 'simple_connect.dart';
import 'simple_servers.dart';
import 'simple_settings.dart';
import 'simple_support.dart';
import 'simple_traffic.dart';
import 'ui_motion.dart';

@immutable
class SimpleImportIntent {
  const SimpleImportIntent({required this.url, this.name});

  final String url;
  final String? name;
}

class SimpleShell extends StatefulWidget {
  const SimpleShell({
    super.key,
    required this.controller,
    required this.onOpenPro,
    required this.quickMenu,
    this.visible = true,
    this.importIntent,
    this.onImportHandled,
  });

  final PreviewController controller;
  final VoidCallback onOpenPro;
  final Widget quickMenu;
  final bool visible;
  final SimpleImportIntent? importIntent;
  final ValueChanged<SimpleImportIntent>? onImportHandled;

  @override
  State<SimpleShell> createState() => _SimpleShellState();
}

enum _Page {
  connect('连接', 'Connect'),
  servers('节点', 'Servers'),
  traffic('流量', 'Traffic'),
  settings('设置', 'Settings');

  const _Page(this.zh, this.en);
  final String zh;
  final String en;
}

class _SimpleShellState extends State<SimpleShell> {
  _Page _page = _Page.connect;
  SimpleImportIntent? _pendingImport;
  Future<void> _pageRequests = Future.value();

  @override
  void initState() {
    super.initState();
    _acceptImport();
  }

  @override
  void didUpdateWidget(covariant SimpleShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.importIntent, widget.importIntent)) _acceptImport();
  }

  void _acceptImport() {
    final intent = widget.importIntent;
    if (intent == null) return;
    _pendingImport = intent;
    _page = _Page.servers;
  }

  void _finishImport(SimpleImportIntent intent) {
    if (!mounted || !identical(_pendingImport, intent)) return;
    setState(() => _pendingImport = null);
    if (identical(widget.importIntent, intent)) widget.onImportHandled?.call(intent);
  }

  void _open(_Page page) {
    if (_page != page) setState(() => _page = page);
  }

  Future<Object?> _request(String method, Map<String, Object?> params) {
    final controller = widget.controller;
    final generation = controller.backendGeneration;
    final request = _pageRequests.then((_) {
      if (!mounted || !identical(widget.controller, controller) ||
          controller.backendGeneration != generation) {
        throw BackendFailure.disconnected;
      }
      return controller.requestPage(method, params);
    });
    _pageRequests = request.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return request;
  }

  Future<void> _restart() async {
    if (!widget.controller.canAct || widget.controller.status.value?.running != true) return;
    try {
      await _request('restart_proxy', const {});
    } on Object catch (error) {
      if (mounted) await showSimpleError(context, error);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent || !widget.visible || ModalRoute.of(context)?.isCurrent == false) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if ((!keyboard.isControlPressed && !keyboard.isMetaPressed) ||
        keyboard.isAltPressed || keyboard.isShiftPressed || simpleEditingText()) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.digit1: _open(_Page.connect);
      case LogicalKeyboardKey.digit2: _open(_Page.servers);
      case LogicalKeyboardKey.digit3: _open(_Page.traffic);
      case LogicalKeyboardKey.comma: _open(_Page.settings);
      case LogicalKeyboardKey.keyR: unawaited(_restart());
      default: return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final status = controller.status;
        final english = controller.settings['locale'] == 'en';
        return SimpleLanguage(
          english: english,
          child: Focus(
            autofocus: true,
            onKeyEvent: _onKey,
            child: SafeArea(
              minimum: const EdgeInsets.fromLTRB(9, 10, 9, 0),
              child: Column(
                children: [
                  Builder(builder: _navigation),
                  Expanded(
                    child: ClipRect(
                      child: PreviewPageTransition(
                        key: ValueKey((_page, controller, controller.backendGeneration)),
                        animate: widget.visible,
                        child: TickerMode(
                          enabled: widget.visible,
                          child: switch (_page) {
                            _Page.connect => SimpleConnect(
                              controller: controller, request: _request,
                              onServers: () => _open(_Page.servers),
                              onTraffic: () => _open(_Page.traffic),
                            ),
                            _Page.servers => SimpleServers(
                              controller: controller, request: _request,
                              importUrl: _pendingImport?.url,
                              importName: _pendingImport?.name,
                              importToken: _pendingImport,
                              onImportHandled: (token) => _finishImport(token as SimpleImportIntent),
                            ),
                            _Page.traffic => SimpleTraffic(
                              status: status, request: _request, available: controller.canRequest,
                            ),
                            _Page.settings => SimpleSettings(controller: controller, onOpenPro: widget.onOpenPro),
                          },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _navigation(BuildContext context) {
    final colors = context.colors;
    return SimpleSurface(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(10, 5, 4, 5),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: colors.primaryContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.satellite_alt_rounded,
              size: 16,
              color: colors.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SimpleSegments<_Page>(
              value: _page,
              options: {
                for (final page in _Page.values)
                  page: context.simpleText(page.zh, page.en),
              },
              onChanged: _open,
              label: context.simpleText('简洁模式导航', 'Simple navigation'),
            ),
          ),
          const SizedBox(width: 4),
          widget.quickMenu,
        ],
      ),
    );
  }
}
