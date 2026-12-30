import 'dart:ui' show Rect;

import 'package:media_kit/media_kit.dart' show Media;
import 'package:media_kit_video/media_kit_video.dart';

/// The pinned Android controller reads this getter in each on_load hook.
/// Never wait for video parameters in the hook itself: that would block mpv.
final class PlaybackOutput extends VideoControllerConfiguration {
  PlaybackOutput({required super.hwdec})
    : super(enableHardwareAcceleration: hwdec != null);

  bool _defer = false;
  Media? _pending;

  @override
  bool get androidAttachSurfaceAfterVideoParameters => _defer;

  // Android reuses the texture across opens. A new Surface can still have the
  // old buffer size until the plugin receives video-out-params for this file.
  void prepare({
    required Media media,
    required bool pausedVideo,
    required bool hasTexture,
    Rect? previous,
    int? width,
    int? height,
  }) {
    final resizing = previous != null &&
        !previous.isEmpty &&
        width != null && width > 1 &&
        height != null && height > 1 &&
        (previous.width != width || previous.height != height);
    _pending = hasTexture && (pausedVideo || resizing) ? media : null;
  }

  // Run before media_kit_video's async CreateSurface. A newer open may arrive
  // during that await; it must not change the decision for this on_load.
  void onLoad(Media? current, String Function() path) {
    final pending = _pending;
    _defer = false;
    if (pending != null &&
        identical(current, pending) &&
        path() == pending.uri) {
      _defer = true;
      _pending = null;
    }
  }
}
