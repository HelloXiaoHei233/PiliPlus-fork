import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:audio_session/audio_session.dart';

class AudioSessionHandler {
  late AudioSession _session;
  Object? _pausedVideo;
  WeakReference<PlayCallback>? _pausedAudio;

  Future<bool> setActive(bool active) {
    return _session.setActive(active);
  }

  AudioSessionHandler() {
    initSession();
  }

  Future<void> initSession() async {
    _session = await AudioSession.instance;
    _session.configure(const AudioSessionConfiguration.music());

    _session.interruptionEventStream.listen(_onInterrupted);

    // 耳机拔出暂停
    _session.becomingNoisyEventStream.listen((_) {
      videoPlayerServiceHandler?.onPause?.call() ??
          PlPlayerController.pauseIfExists();
    });
  }

  void _onInterrupted(AudioInterruptionEvent event) {
    if (event.begin) {
      final player = PlPlayerController.instance;
      switch (event.type) {
        case .duck:
          if (player != null && player.playerStatus.isPlaying) {
            player.setVolume(player.volume.value * 0.5, showIndicator: false);
          }
        case .pause:
        case .unknown:
          final handler = videoPlayerServiceHandler;
          final isAudioPlaying = handler?.isPlaying;
          if (isAudioPlaying != null) {
            if (isAudioPlaying()) {
              _pausedVideo = null;
              final play = handler?.onPlay;
              _pausedAudio = play == null ? null : WeakReference(play);
              handler?.onPause?.call();
            }
          } else if (player != null &&
              (player.playerStatus.isPlaying || player.pendingAutoPlay)) {
            _pausedAudio = null;
            player.pause(isInterrupt: true);
            // pause() advances the revision before its first await.
            _pausedVideo = player.interruptionKey;
          }
      }
    } else {
      switch (event.type) {
        case .duck:
          final player = PlPlayerController.instance;
          player?.setVolume(player.volume.value * 2, showIndicator: false);
        case .pause:
        case .unknown:
          final video = _pausedVideo;
          final audio = _pausedAudio?.target;
          _pausedVideo = null;
          _pausedAudio = null;
          if (event.type != .pause) return;
          final play = videoPlayerServiceHandler?.onPlay;
          if (play != null) {
            if (identical(play, audio)) play();
          } else {
            final player = PlPlayerController.instance;
            if (player != null && player.interruptionKey == video) player.play();
          }
      }
    }
  }
}
