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
}
