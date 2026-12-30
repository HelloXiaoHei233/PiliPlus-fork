import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:get/get.dart';

typedef PlaybackResume = ({Duration? position, bool? playing});

enum PageReturn { wait, query, reload, open, resume }

/// One video page can outlive several owners of the shared native player.
/// Keep its playback snapshot and its pending choice together, not on the player.
class VideoSourceRequests {
  int generation = 0;
  final failedStart = Rxn<Duration>();
  final _fetching = false.obs;
  bool get fetching => _fetching.value;
  bool showing = true;
  bool deferred = false;
  bool wasCovered = false;

  Duration? position;
  PlayerStatus? status;
  bool get wasPlaying => status == PlayerStatus.playing;
  ({int source, Duration? position})? _coveredMedia;

  PlaybackResume? _pendingResume;
  int? _playRevision;
  bool get hasIntent =>
      failedStart.value != null || _pendingResume?.playing != null;

  void rememberPlay(bool playing, int revision) {
    _playRevision = playing ? revision : null;
  }

  bool willPlay(int revision) => _playRevision == revision;

  PlaybackResume selection([Duration? position, bool? playing]) {
    final failed = failedStart.value;
    return (
      position: position ?? failed,
      playing: playing ?? (failed == null ? null : true),
    );
  }

  bool get canRetry => showing && !fetching && failedStart.value != null;

  int replace({
    bool fetch = false,
    bool retry = false,
    PlaybackResume? resume,
    int? pauseRevision,
  }) {
    _pendingResume = fetch ? resume : null;
    _coveredMedia = null;
    _playRevision = resume?.playing == true ? pauseRevision : null;
    if (!retry) failedStart.value = null;
    _fetching.value = fetch;
    deferred = false;
    wasCovered = false;
    return ++generation;
  }

  bool accept(
    int request, {
    required bool ownsPlayer,
    bool background = false,
  }) {
    if (generation != request) return false;
    if (ownsPlayer && (showing || background)) return true;
    deferred = true;
    return false;
  }

  void finish(int request) {
    if (generation != request) return;
    _pendingResume = null;
    _fetching.value = false;
  }

  // Capture before the route pauses playback. An explicit zero is a restart.
  void cover({
    int? loadedSource,
    Duration? pendingPosition,
    PlayerStatus? attachedStatus,
    bool autoPlay = false,
    bool opening = false,
    int? pauseRevision,
  }) {
    showing = false;
    if (fetching) wasCovered = true;
    position = _pendingResume?.position ??
        failedStart.value ??
        pendingPosition ??
        position;
    _coveredMedia = loadedSource == null
        ? null
        : (source: loadedSource, position: position);
    if (hasIntent) {
      final play = autoPlay &&
          fetching &&
          pauseRevision != null &&
          willPlay(pauseRevision);
      status = play ? .playing : .paused;
    } else {
      status = autoPlay && opening ? .playing : attachedStatus;
    }
  }

  void pauseWhileCovered() {
    if (!showing) status = .paused;
  }

  PageReturn onReturn({
    required int? Function() loadedSource,
    required bool isFile,
    required bool hasUrl,
    required bool autoPlay,
    required int pauseRevision,
  }) {
    final covered = _coveredMedia;
    _coveredMedia = null;
    if (fetching) {
      // A media-key renewal started behind the route has a newer intent.
      if (wasCovered && hasIntent) rememberPlay(wasPlaying, pauseRevision);
      return .wait;
    }
    // A failed URL never reopens itself. Only retry a discarded request.
    if (failedStart.value != null) return deferred ? .reload : .wait;
    if (!isFile && (deferred || !hasUrl)) {
      return hasUrl && autoPlay ? .reload : .query;
    }
    // Listening in the separate audio player may have advanced this page.
    if (autoPlay && covered != null && covered.position == position &&
        covered.source == loadedSource()) {
      return .resume;
    }
    return .open;
  }

  /// Resolve both a quality switch and a fresh manifest against the same rules.
  /// Live reads are lazy: after a return the player can still hold the child.
  bool prepareOpen(
    PlaybackResume choice, {
    required int pauseRevision,
    required Duration Function() livePosition,
    required bool Function() livePlaying,
  }) {
    position = choice.position ??
        (wasCovered ? failedStart.value ?? position : livePosition());
    if (choice.playing != null) return willPlay(pauseRevision);
    return wasCovered ? wasPlaying : livePlaying();
  }

  void fail(Duration start) {
    if (!showing) status = .paused;
    position = start;
    failedStart.value = start;
  }
}
