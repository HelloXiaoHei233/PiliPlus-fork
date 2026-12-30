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

  // Only a reused, paused VOD risks holding a frame at the old texture size.
  // Do not delay initial playback, live streams, audio or a retry that plays.
  void prepare({
    required Media media,
    required bool pausedVideo,
    required bool hasTexture,
  }) {
    _pending = pausedVideo && hasTexture ? media : null;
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
