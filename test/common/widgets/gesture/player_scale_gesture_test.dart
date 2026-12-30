import 'package:PiliPlus/common/widgets/gesture/player_gesture_recognizer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a rejected edge pointer cannot strand a seek', (tester) async {
    var seeking = false;
    var ends = 0;
    final gesture = PlayerScaleGestureRecognizer()
      ..onStart = (_) {
        seeking = true;
      }
      ..onUpdate = (_) {}
      ..onEnd = (_) {
        seeking = false;
        ends++;
      };
    addTearDown(gesture.dispose);
    await tester.pumpWidget(
      Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) => gesture
          ..isPosAllowed = event.localPosition.dx >= 14
          ..addPointer(event),
        child: const SizedBox.expand(),
      ),
    );

    final drag = await tester.startGesture(const Offset(200, 60), pointer: 1);
    await drag.moveBy(const Offset(50, 0));
    expect(seeking, isTrue);
    final edge = await tester.startGesture(const Offset(5, 60), pointer: 2);
    await edge.up();
    await drag.up();
    expect(seeking, isFalse);
    expect(ends, 1);

    final ignored = await tester.startGesture(const Offset(1, 60));
    await ignored.moveBy(const Offset(60, 0));
    await ignored.up();
    expect(ends, 1);
    final next = await tester.startGesture(const Offset(200, 60));
    await next.moveBy(const Offset(60, 0));
    await next.cancel();
    expect(seeking, isFalse);
    expect(ends, 2);
  });
}
