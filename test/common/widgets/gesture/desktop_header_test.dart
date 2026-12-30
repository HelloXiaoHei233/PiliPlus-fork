import 'package:PiliPlus/plugin/pl_player/widgets/desktop_header.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a small mouse movement still clicks a toolbar button', (tester) async {
    var taps = 0, drags = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopHeader(
          headerHeight: kToolbarHeight,
          onPanStart: () => drags++,
          child: Material(
            child: Align(
              alignment: Alignment.topLeft,
              child: IconButton(
                icon: const Icon(Icons.search),
                onPressed: () => taps++,
              ),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.search)),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(1, 0));
    await mouse.up();
    await tester.pumpAndSettle();
    expect((taps, drags), (1, 0));
  });

  testWidgets('selecting text in the title bar does not move the window', (tester) async {
    var drags = 0;
    final text = TextEditingController(text: 'abcdefghijklm');
    addTearDown(text.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopHeader(
          headerHeight: kToolbarHeight,
          onPanStart: () => drags++,
          child: Material(
            child: Align(
              alignment: Alignment.topLeft,
              child: TextField(controller: text),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.startGesture(
      const Offset(16, 20),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(1, 0));
    await mouse.moveBy(const Offset(64, 0));
    await mouse.up();
    await tester.pump();
    expect(drags, 0);
    expect(text.selection.isCollapsed, isFalse);
  });

  testWidgets('desktop header', (tester) async {
    bool drag = false;

    Future<void> pumpWidget(double headerHeight) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: DesktopHeader(
              headerHeight: headerHeight,
              onPanStart: () {
                drag = true;
              },
              child: GestureDetector(
                behavior: .opaque,
                onTap: () {},
                onLongPress: () {},
                onDoubleTap: () {},
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> onDrag(
      Offset startLocation, {
      PointerDeviceKind kind = .mouse,
    }) async {
      drag = false;
      await tester.runAsync(() async {
        await tester.dragFrom(
          startLocation,
          const Offset(0, 5),
          touchSlopX: kDragSlopDefault,
          touchSlopY: kDragSlopDefault,
          kind: kind,
        );
      });
    }

    await pumpWidget(kToolbarHeight);

    await onDrag(const Offset(kToolbarHeight, kToolbarHeight / 2));
    expect(drag, true);

    await onDrag(const Offset(kToolbarHeight, kToolbarHeight));
    expect(drag, false);

    await onDrag(const Offset(kToolbarHeight, kToolbarHeight * 2));
    expect(drag, false);
  });
}
