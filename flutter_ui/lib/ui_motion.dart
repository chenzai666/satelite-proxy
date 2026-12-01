import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

/// The shell resolves the persisted preference against the original MediaQuery.
/// Put this above the Navigator so its overlay uses the same result as the page.
class PreviewMotionScope extends InheritedWidget {
  const PreviewMotionScope({
    super.key,
    required this.reduced,
    required this.standard,
    required super.child,
  }) : assert(!standard || !reduced);

  final bool reduced;
  final bool standard;

  static PreviewMotionScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PreviewMotionScope>();

  @override
  bool updateShouldNotify(PreviewMotionScope oldWidget) =>
      reduced != oldWidget.reduced || standard != oldWidget.standard;
}

abstract final class PreviewMotion {
  static const curve = Cubic(0.2, 0.8, 0.2, 1);
  static const surface = Duration(milliseconds: 160);
  static const dialog = Duration(milliseconds: 180);
  static const page = Duration(milliseconds: 200);
  static const selection = Duration(milliseconds: 220);

  static bool reduced(BuildContext context) =>
      PreviewMotionScope.maybeOf(context)?.reduced ??
      MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  // 持续装饰动效在标准档主动开启，其余档遵循系统的减少动效设置。
  static bool loops(BuildContext context) =>
      !reduced(context) && TickerMode.of(context);

  static Duration duration(BuildContext context, Duration value) =>
      reduced(context) ? Duration.zero : value;

  static AnimationStyle popupStyle(BuildContext context) =>
      reduced(context) ? AnimationStyle.noAnimation : _popup;

  static AnimationStyle dialogStyle(BuildContext context) =>
      reduced(context) ? AnimationStyle.noAnimation : _dialog;

  static const _popup = AnimationStyle(
    curve: curve, duration: surface, reverseDuration: surface,
  );
  static const _dialog = AnimationStyle(
    curve: curve, duration: dialog, reverseDuration: dialog,
  );
}

/// Shell page changes and local tabs can use the same entrance without a route.
/// Use a key tied to the page identity to start a new entrance.
class PreviewPageTransition extends StatefulWidget {
  const PreviewPageTransition({
    super.key,
    required this.child,
    this.animate = true,
  });

  final Widget child;
  final bool animate;

  @override
  State<PreviewPageTransition> createState() => _PreviewPageTransitionState();
}

class _PreviewPageTransitionState extends State<PreviewPageTransition>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = PreviewMotion.reduced(context);
    if (_controller == null) {
      final play = widget.animate && !reduced;
      _controller = AnimationController(
        vsync: this,
        duration: PreviewMotion.page,
        animationBehavior: AnimationBehavior.preserve,
        value: play ? 0 : 1,
      );
      if (play) _controller!.forward();
    } else if (reduced && _controller!.isAnimating) {
      _controller!.value = 1;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _pageEntrance(_controller!, widget.child);
}

class PreviewPageTransitionsBuilder extends PageTransitionsBuilder {
  const PreviewPageTransitionsBuilder({this.reduced = false});

  final bool reduced;

  @override
  Duration get transitionDuration => reduced ? Duration.zero : PreviewMotion.page;

  @override
  Duration get reverseTransitionDuration => transitionDuration;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => _pageEntrance(
    reduced || PreviewMotion.reduced(context)
        ? const AlwaysStoppedAnimation(1.0) : animation,
    child,
  );
}

Widget _pageEntrance(Animation<double> animation, Widget child) => AnimatedBuilder(
  animation: animation,
  builder: (context, child) {
    final progress = PreviewMotion.curve.transform(animation.value);
    return Transform.translate(
      offset: Offset(0, 5 * (1 - progress)),
      transformHitTests: false,
      child: Opacity(opacity: progress, child: child),
    );
  },
  child: child,
);

/// A controlled selection that slides after a matching user request commits.
/// Initial values, external snapshots and option-list changes paint directly.
class PreviewGlassSegments<T> extends StatefulWidget {
  const PreviewGlassSegments({
    super.key,
    required this.options,
    required this.selection,
    required this.label,
    required this.semanticId,
    required this.groupLabel,
    required this.onSelected,
    this.enabled,
  }) : assert(options.length > 1);

  final List<T> options;
  final T? selection;
  final String Function(T) label;
  final String Function(T) semanticId;
  final String groupLabel;
  final Future<void> Function(T)? onSelected;
  final bool Function(T)? enabled;

  @override
  State<PreviewGlassSegments<T>> createState() => _PreviewGlassSegmentsState<T>();
}

class _PreviewGlassSegmentsState<T> extends State<PreviewGlassSegments<T>>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: PreviewMotion.selection,
    animationBehavior: AnimationBehavior.preserve,
    value: 1,
  );
  late double _start = _end;
  late double _end = _index(widget);
  (T, Object)? _pending;
  bool _reduced = false;

  double _index(PreviewGlassSegments<T> value) =>
      value.options.indexWhere((option) => option == value.selection).toDouble();

  double get _position => _start + (_end - _start) * PreviewMotion.curve.transform(_controller.value);

  Future<void> _select(T option) async {
    final request = (option, Object());
    _pending = request;
    try {
      await widget.onSelected!(option);
    } finally {
      // Give an IPC value delivered in the same turn its scheduled build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_pending == request) _pending = null;
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = PreviewMotion.reduced(context);
    if (_reduced && _controller.isAnimating) _controller.value = 1;
  }

  @override
  void didUpdateWidget(covariant PreviewGlassSegments<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sameOptions = listEquals(widget.options, oldWidget.options);
    if (sameOptions && oldWidget.selection == widget.selection) return;
    final from = _position;
    final to = _index(widget);
    final slide = sameOptions && !_reduced && !PreviewMotion.reduced(context) &&
        from >= 0 && to >= 0 && _pending?.$1 == widget.selection;
    _pending = null;
    _start = slide ? from : to;
    _end = to;
    if (slide) {
      _controller.forward(from: 0);
    } else {
      _controller.value = 1;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final radius = BorderRadius.circular(11);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: dark ? colors.surfaceContainer : colors.surfaceContainer,
        border: Border.all(
          color: colors.outlineVariant.withValues(alpha: dark ? 0.35 : 0.65),
        ),
        borderRadius: radius,
      ),
      child: Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          if (_end >= 0)
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, child) => FractionallySizedBox(
                    alignment: AlignmentDirectional(
                      2 * _position / (widget.options.length - 1) - 1, 0,
                    ),
                    widthFactor: 1 / widget.options.length,
                    child: child,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(3),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.secondaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Row(
            children: [
              for (final option in widget.options)
                Expanded(
                  child: Semantics(
                    identifier: widget.semanticId(option),
                    selected: widget.selection == option,
                    inMutuallyExclusiveGroup: true,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 34),
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                        foregroundColor: widget.selection == option
                            ? colors.onSecondaryContainer
                            : colors.onSurfaceVariant,
                        animationDuration: PreviewMotion.duration(context, PreviewMotion.surface),
                        shape: RoundedRectangleBorder(borderRadius: radius),
                      ),
                      onPressed: widget.onSelected == null || widget.enabled?.call(option) == false
                          ? null : () async {
                            if (option != widget.selection) await _select(option);
                          },
                      child: Text(
                        widget.label(option),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: widget.selection == option
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                        semanticsLabel: '${widget.groupLabel} ${widget.label(option)}',
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
