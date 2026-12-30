import 'package:flutter/gestures.dart'
    show ScaleGestureRecognizer, PointerDownEvent, GestureRecognizer;

mixin PlayerGestureMixin on GestureRecognizer {
  bool isPosAllowed = true;

  @override
  void addPointer(PointerDownEvent event) {
    // Reject only this finger, never the end of a drag already in progress.
    if (isPosAllowed) super.addPointer(event);
  }
}

class PlayerScaleGestureRecognizer extends ScaleGestureRecognizer
    with PlayerGestureMixin {
  PlayerScaleGestureRecognizer({
    super.debugOwner,
    super.supportedDevices,
    super.allowedButtonsFilter,
    super.dragStartBehavior,
    super.trackpadScrollCausesScale,
    super.trackpadScrollToScaleFactor,
  });
}
