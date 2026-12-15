import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:satelite_flutter/node_reorder.dart';

void main() {
  test('only reorders the displayed nodes and rejects stale or unchanged drops', () {
    const displayed = ['a', 'c', 'e'];
    expect(reorderedNodeIds(displayed, 'a', 'e', true), ['c', 'e', 'a']);
    expect(reorderedNodeIds(displayed, 'e', 'a', false), ['e', 'a', 'c']);
    expect(reorderedNodeIds(displayed, 'a', 'c', false), isNull);
    expect(reorderedNodeIds(displayed, 'b', 'c', true), isNull);
    expect(reorderedNodeIds(displayed, 'a', 'a', true), isNull);
  });

  for (final axis in Axis.values) {
    testWidgets('drop side follows the $axis pointer position', (tester) async {
      final drops = <(String, bool)>[];
      const handleKey = ValueKey('drag-handle');
      const targetKey = ValueKey('drop-target');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const NodeDragHandle(key: handleKey, id: 'first', name: 'First', enabled: true),
              const SizedBox(height: 60),
              NodeDropTarget(
                key: targetKey,
                id: 'second',
                axis: axis,
                enabled: true,
                onDrop: (id, after) => drops.add((id, after)),
                child: const SizedBox(width: 140, height: 80),
              ),
            ],
          ),
        ),
      ));

      final handle = tester.getCenter(find.byKey(handleKey));
      final center = tester.getCenter(find.byKey(targetKey));
      final shift = axis == Axis.vertical ? const Offset(0, 20) : const Offset(20, 0);
      for (final point in [center - shift, center + shift]) {
        final drag = await tester.startGesture(handle);
        await drag.moveBy(const Offset(0, 25));
        await drag.moveTo(point);
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();
      }
      expect(drops, [('first', false), ('first', true)]);
    });
  }

  for (final axis in Axis.values) {
    testWidgets('NodeDraggable allows child tap and reorders across $axis after slop', (tester) async {
      final drops = <(String, bool)>[];
      var taps = 0;
      const itemKey = ValueKey('drag-item');
      const targetKey = ValueKey('drop-target');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              NodeDraggable(
                key: itemKey,
                id: 'first',
                name: 'First',
                enabled: true,
                child: Material(
                  child: InkWell(
                    onTap: () => taps++,
                    child: const SizedBox(
                      width: 140,
                      height: 44,
                      child: Center(child: Text('First')),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 60),
              NodeDropTarget(
                key: targetKey,
                id: 'second',
                axis: axis,
                enabled: true,
                onDrop: (id, after) => drops.add((id, after)),
                child: const SizedBox(width: 140, height: 80),
              ),
            ],
          ),
        ),
      ));

      await tester.tap(find.text('First'));
      await tester.pumpAndSettle();
      expect(taps, 1);
      expect(drops, isEmpty);

      final source = tester.getCenter(find.byKey(itemKey));
      final center = tester.getCenter(find.byKey(targetKey));
      final shift = axis == Axis.vertical ? const Offset(0, 20) : const Offset(20, 0);
      for (final point in [center - shift, center + shift]) {
        final drag = await tester.startGesture(source);
        await drag.moveBy(const Offset(0, 12));
        await drag.moveTo(point);
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();
      }
      expect(drops, [('first', false), ('first', true)]);
      expect(taps, 1);
    });
  }

  testWidgets('NodeDraggable keeps child position stable when toggled disabled', (tester) async {
    var enabled = true;
    final drops = <(String, bool)>[];
    late StateSetter rebuild;

    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) {
          rebuild = setState;
          return Scaffold(
            body: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                NodeDraggable(
                  id: 'first',
                  name: 'First',
                  enabled: enabled,
                  child: const SizedBox(
                    width: 140,
                    height: 44,
                    child: Align(alignment: Alignment.centerLeft, child: Text('First')),
                  ),
                ),
                const SizedBox(height: 40),
                NodeDropTarget(
                  id: 'second',
                  axis: Axis.vertical,
                  enabled: enabled,
                  onDrop: (id, after) => drops.add((id, after)),
                  child: const SizedBox(width: 140, height: 60),
                ),
              ],
            ),
          );
        },
      ),
    ));

    final before = tester.getTopLeft(find.text('First'));
    rebuild(() => enabled = false);
    await tester.pump();
    final after = tester.getTopLeft(find.text('First'));
    expect(after, before);

    final drag = await tester.startGesture(tester.getCenter(find.text('First')));
    await drag.moveBy(const Offset(0, 20));
    await drag.moveTo(tester.getCenter(find.byType(NodeDropTarget)));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    expect(drops, isEmpty);
  });
}
