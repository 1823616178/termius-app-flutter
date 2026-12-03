import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphite_orbit/theme/flutter_material.dart';
import 'package:graphite_orbit/theme/orbit_theme.dart';
import 'package:graphite_orbit/widgets/orbit_ui.dart';

void main() {
  testWidgets('Desktop context menu uses compact rows and plain shortcuts', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    late final Future<String?> menuFuture;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildOrbitTheme(highContrast: false),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () {
                  menuFuture = showOrbitContextMenu<String>(
                    context: context,
                    position: const Offset(100, 100),
                    items: const [
                      OrbitPopupMenuItem(
                        value: 'copy',
                        label: 'Copy',
                        shortcut: 'F2',
                      ),
                    ],
                  );
                },
                child: const Text('打开菜单'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开菜单'));
    await tester.pumpAndSettle();

    final copy = find.text('Copy');
    final row = find
        .ancestor(of: copy, matching: find.byType(AnimatedContainer))
        .first;
    expect(tester.getSize(row).height, 26);
    final menu = find.byWidgetPredicate(
      (widget) =>
          widget is ConstrainedBox && widget.constraints.maxWidth == 168,
    );
    expect(menu, findsOneWidget);
    final shortcut = find.text('F2');
    expect(tester.getSize(menu).width, 168);
    expect(
      find.ancestor(
        of: shortcut,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.padding ==
                  const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
        ),
      ),
      findsNothing,
    );

    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(copy, findsNothing);
    expect(await menuFuture, 'copy');
    expect(tester.takeException(), isNull);
  });

  test('Touch platforms keep the existing menu item and divider height', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(
      const OrbitPopupMenuItem<String>(value: 'copy', label: 'Copy').height,
      34,
    );
    expect(const OrbitPopupMenuDivider().height, 9);
  });
}
