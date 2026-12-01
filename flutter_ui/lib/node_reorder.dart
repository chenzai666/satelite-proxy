import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderBox;
import 'package:flutter/services.dart';

List<String>? reorderedNodeIds(
  Iterable<String> visibleIds,
  String source,
  String target,
  bool after,
) {
  final order = visibleIds.toList();
  final from = order.indexOf(source);
  final to = order.indexOf(target);
  if (source == target || from < 0 || to < 0) return null;

  final insertion = to + (after ? 1 : 0) - (from < to ? 1 : 0);
  if (from == insertion) return null;
  return order
    ..removeAt(from)
    ..insert(insertion, source);
}

class NodeDragHandle extends StatelessWidget {
  const NodeDragHandle({
    super.key,
    required this.id,
    required this.name,
    required this.enabled,
  });

  final String id;
  final String name;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Draggable<String>(
    data: id,
    maxSimultaneousDrags: 1,
    dragAnchorStrategy: pointerDragAnchorStrategy,
    allowedButtonsFilter: (buttons) {
      final keyboard = HardwareKeyboard.instance;
      return enabled && buttons == kPrimaryButton && !keyboard.isControlPressed &&
          !keyboard.isMetaPressed && !keyboard.isShiftPressed;
    },
    feedback: Material(
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
      elevation: 4,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 280),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ),
    ),
    child: MouseRegion(
      cursor: enabled ? SystemMouseCursors.grab : MouseCursor.defer,
      child: const Tooltip(
        message: '拖动排序',
        child: SizedBox.square(dimension: 34, child: Icon(Icons.drag_indicator_rounded)),
      ),
    ),
  );
}

class NodeDropTarget extends StatefulWidget {
  const NodeDropTarget({
    super.key,
    required this.id,
    required this.axis,
    required this.enabled,
    required this.onDrop,
    required this.child,
  });

  final String id;
  final Axis axis;
  final bool enabled;
  final void Function(String id, bool after) onDrop;
  final Widget child;

  @override
  State<NodeDropTarget> createState() => _NodeDropTargetState();
}

class _NodeDropTargetState extends State<NodeDropTarget> {
  final _bounds = GlobalKey();
  bool _after = false;

  bool _isAfter(Offset pointer, TextDirection direction) {
    final box = _bounds.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    final local = box.globalToLocal(pointer);
    if (widget.axis == Axis.vertical) return local.dy >= box.size.height / 2;
    return direction == TextDirection.rtl
        ? local.dx < box.size.width / 2
        : local.dx >= box.size.width / 2;
  }

  @override
  Widget build(BuildContext context) {
    final direction = Directionality.of(context);
    final vertical = widget.axis == Axis.vertical;
    final mark = DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary,
        borderRadius: BorderRadius.circular(2),
      ),
    );
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) => widget.enabled && details.data != widget.id,
      onMove: (details) {
        final after = _isAfter(details.offset, direction);
        if (_after != after) setState(() => _after = after);
      },
      onAcceptWithDetails: (details) {
        if (widget.enabled) {
          widget.onDrop(details.data, _isAfter(details.offset, direction));
        }
      },
      builder: (context, candidates, _) => Stack(
        key: _bounds,
        fit: StackFit.passthrough,
        children: [
          widget.child,
          if (widget.enabled && candidates.isNotEmpty)
            if (vertical)
              Positioned(
                top: _after ? null : 0,
                bottom: _after ? 0 : null,
                left: 5,
                right: 5,
                height: 3,
                child: IgnorePointer(child: mark),
              )
            else
              PositionedDirectional(
                start: _after ? null : 0,
                end: _after ? 0 : null,
                top: 5,
                bottom: 5,
                width: 3,
                child: IgnorePointer(child: mark),
              ),
        ],
      ),
    );
  }
}
