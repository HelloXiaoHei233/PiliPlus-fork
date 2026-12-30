import 'package:flutter/foundation.dart' show debugPrint;

enum VodEvent {
  open,
  surface,
  output,
  progress,
  openError,
  readError,
  renew,
  retry,
  timeout,
  startupExtended,
  failed,
  pause,
  trackError,
  gapRepair,
  stallReopen,
  stallManual,
  clockUnavailable,
}

enum VodTrack { video, audio, unknown }

/// Keep this interface closed: no native messages, URLs, headers or media IDs.
abstract final class VodTrace {
  static const enabled = bool.fromEnvironment('pili.dev');

  static void log(
    int source,
    VodEvent event, {
    bool? videoProxy,
    bool? audioProxy,
    bool? deferred,
    VodTrack? track,
    int? width,
    int? height,
    int? idleMs,
    int? failures,
    int? repairs,
    int? lagMs,
  }) {
    if (!enabled) return;
    debugPrint(
      'PiliVod source=$source event=${event.name}'
      '${videoProxy == null ? '' : ' videoProxy=$videoProxy'}'
      '${audioProxy == null ? '' : ' audioProxy=$audioProxy'}'
      '${deferred == null ? '' : ' deferred=$deferred'}'
      '${track == null ? '' : ' track=${track.name}'}'
      '${width == null || height == null ? '' : ' size=${width}x$height'}'
      '${idleMs == null ? '' : ' idleMs=$idleMs'}'
      '${failures == null ? '' : ' failures=$failures'}'
      '${repairs == null ? '' : ' repairs=$repairs'}'
      '${lagMs == null ? '' : ' lagMs=$lagMs'}',
    );
  }
}
