import 'dart:io';

import 'package:pantrace/main.dart';
import 'package:pantrace/src/dbc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app is a desktop window the user can shrink; nothing may overflow and
/// every control must stay hittable. 640x480 is the floor the native runners
/// enforce as the minimum window size.
void main() {
  for (final size in const [Size(640, 480), Size(800, 600), Size(1024, 768), Size(1440, 900)]) {
    testWidgets('lays out and stays operable at ${size.width}x${size.height}',
        (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const PantraceApp());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      // The trace is what the window is for: most of it stays visible.
      final tools = tester.getRect(find.text('Log files')).bottom;
      expect(tools, lessThan(size.height * 0.4), reason: 'toolbar too tall at $size');

      expect(tester.getTopLeft(find.text('CAN1')).dx, 12); // in line with the table

      // Each bus keeps its own rows; none of CAN2 shares a line with CAN1.
      await tester.tap(find.text('Add CAN2'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final can1 = tester.getRect(find.byKey(const ValueKey('advanced0')));
      final can2 = tester.getRect(find.text('CAN2'));
      expect(can2.top, greaterThan(can1.bottom), reason: 'channels mixed at $size');

      // Controls that must remain reachable without a maximised window.
      for (final label in ['Connect', 'Load DBC', 'Record', 'Log files']) {
        final finder = find.text(label);
        expect(finder, findsWidgets, reason: '$label missing at $size');
        for (final e in finder.evaluate()) {
          // find.byWidget would be ambiguous here: identical const Text
          // widgets (one per channel) canonicalize to the same instance.
          final box = e.renderObject as RenderBox;
          final rect = box.localToGlobal(Offset.zero) & box.size;
          expect(rect.right, lessThanOrEqualTo(size.width),
              reason: '$label clipped at $size');
        }
      }

      // Connecting swaps labels and icons; none of that may move the toolbar,
      // or controls get pushed onto another run and out of the window.
      Map<String, Rect> geometry() => {
            for (final l in ['Load DBC', 'Log files', 'Send'])
              l: tester.getRect(find.text(l).first),
          };
      final layout = geometry();

      // The trace table degrades to a sideways scroll rather than crushed columns.
      await tester.tap(find.text('Connect').first);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(geometry(), layout, reason: 'toolbar shifted on connect at $size');

      final state = tester.state(find.byType(TracerPage)) as dynamic;
      state.model.loadDbc(
          0, parseDbc(File('example/demo.dbc').readAsStringSync()), 'demo.dbc');
      await tester.pumpAndSettle();
      expect(geometry(), layout, reason: 'toolbar shifted on DBC load at $size');
    });
  }
}
