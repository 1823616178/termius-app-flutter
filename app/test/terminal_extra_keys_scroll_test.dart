import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/widgets/terminal_extra_keys_scroll.dart';

Future<ScrollableState> _pumpExtraKeys(
  WidgetTester tester,
  TargetPlatform platform,
) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(platform: platform),
      home: Center(
        child: SizedBox(
          width: 220,
          height: 38,
          child: TerminalExtraKeysScrollView(
            children: [
              for (var i = 0; i < 8; i++)
                SizedBox(width: 64, child: Center(child: Text('KEY $i'))),
            ],
          ),
        ),
      ),
    ),
  );
  final scrollable = find.byType(Scrollable);
  expect(scrollable, findsOneWidget);
  final state = tester.state<ScrollableState>(scrollable);
  expect(state.position.maxScrollExtent, greaterThan(0));
  return state;
}

void main() {
  group('Terminal extra keys', () {
    testWidgets('Android supports a mouse wheel, trackpad and dragging', (
      tester,
    ) async {
      final scrollable = await _pumpExtraKeys(tester, TargetPlatform.android);
      final list = find.byType(ListView);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(
        mouse.addPointer(location: tester.getCenter(list)),
      );
      addTearDown(() => tester.sendEventToBinding(mouse.removePointer()));

      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 90)));
      await tester.pump();
      expect(scrollable.position.pixels, 90);

      await tester.sendEventToBinding(mouse.scroll(const Offset(60, 0)));
      await tester.pump();
      expect(scrollable.position.pixels, 150);

      await tester.drag(
        list,
        const Offset(-80, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(scrollable.position.pixels, greaterThan(150));
    });

    testWidgets('Ubuntu supports a mouse wheel and dragging', (tester) async {
      final scrollable = await _pumpExtraKeys(tester, TargetPlatform.linux);
      final list = find.byType(ListView);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(
        mouse.addPointer(location: tester.getCenter(list)),
      );
      addTearDown(() => tester.sendEventToBinding(mouse.removePointer()));

      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 80)));
      await tester.pump();
      expect(scrollable.position.pixels, 80);

      await tester.drag(
        list,
        const Offset(-80, 0),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(scrollable.position.pixels, greaterThan(80));
    });

    testWidgets('Android preserves touch dragging', (tester) async {
      final scrollable = await _pumpExtraKeys(tester, TargetPlatform.android);
      await tester.drag(find.byType(ListView), const Offset(-100, 0));
      await tester.pump();
      expect(scrollable.position.pixels, greaterThan(0));
    });
  });
}
