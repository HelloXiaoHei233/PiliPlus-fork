import 'dart:async';

/// Video-only evidence. Demux times are seconds; delivered counts unique bytes.
typedef VodLoad = ({double? reader, double? end, int delivered});

/// One network VOD open. Native open() accepts a command, not a decoded frame.
/// A retry is a new source but shares the original attempt's retry budget.
final class VodStartup {
  static const limit = Duration(seconds: 15);
  static const maxWait = Duration(seconds: 60);
  static const retryDelay = Duration(seconds: 3);

  Timer? _deadline;
  Timer? _retry;
  int? _source;
  int? _confirmed;
  int? _spentRetry;
  Duration? _sample;
  bool Function()? _landingPending;
  int? _bytes;
  double? _reader;
  double? _end;
  Duration start = Duration.zero;

  bool get pending => _deadline != null;
  bool confirmed(int source) => _confirmed == source;

  void seek(int source, Duration position, {bool Function()? landingPending}) {
    if (_source != source) return;
    start = position;
    _sample = null;
    _landingPending = landingPending;
    _resetEvidence();
  }

  void _resetEvidence() {
    _bytes = null;
    _reader = _end = null;
  }

  // The first observation of each field is only a baseline. Require a new
  // high-water mark, not rounding jitter, replayed bytes or a seek offset.
  bool _advanced(VodLoad sample) {
    final (:reader, :end, :delivered) = sample;
    _bytes ??= delivered;
    var moving = false;
    if (delivered - _bytes! >= 32 * 1024) {
      _bytes = delivered;
      moving = true;
    }
    // The native seek command can return before its time change is visible.
    // Count real new bytes, but never the jump from old PTS to the target.
    if (_landingPending?.call() == true) return moving;
    if (reader != null && reader.isFinite && reader >= 0) {
      _reader ??= reader;
      if (reader - _reader! >= 0.25) {
        _reader = reader;
        moving = true;
      }
    }
    if (end != null && end.isFinite && end >= 0) {
      _end ??= end;
      if (end - _end! >= 0.25) {
        _end = end;
        moving = true;
      }
    }
    return moving;
  }

  void begin(
    int source,
    Duration position, {
    required bool retry,
    required void Function() onTimeout,
    VodLoad? Function()? readVideo,
    void Function()? onExtended,
    bool enabled = true,
  }) {
    cancel();
    if (!enabled || confirmed(source)) return;
    _source = source;
    start = position;
    if (retry) _spentRetry = source;
    var deadline = limit.inSeconds;
    var reported = false;
    _deadline = Timer.periodic(const Duration(seconds: 1), (timer) {
      // tick includes missed intervals; a busy isolate cannot buy more time.
      final elapsed = timer.tick;
      if (elapsed < maxWait.inSeconds && elapsed <= deadline) {
        // Fast opens do not need any native polling.
        final sample = elapsed >= 3 ? readVideo?.call() : null;
        if (sample != null && _advanced(sample)) {
          deadline = elapsed + limit.inSeconds;
        }
        if (elapsed < deadline) {
          if (!reported && elapsed >= limit.inSeconds) {
            reported = true;
            onExtended?.call();
          }
          return;
        }
      }
      cancel();
      onTimeout();
    });
  }

  // Only post-open samples count. A start offset or a seek alone isn't playback.
  bool observe(int source, Duration position, {required bool hasVideo}) {
    if (source != _source || !hasVideo || _landingPending?.call() == true) {
      return false;
    }
    final previous = _sample;
    _sample = position;
    if (previous == null || position <= previous) return false;
    _confirmed = source;
    cancel();
    return true;
  }

  void scheduleRetry(int source, void Function() retry) {
    if (_source != source || _spentRetry == source || _retry != null) return;
    _retry = Timer(retryDelay, () {
      _retry = null;
      // The owner can still veto this attempt (e.g. a seek). Only begin()
      // of the actual automatic reopen spends the allowance on its new source.
      retry();
    });
  }

  void cancelRetry() {
    _retry?.cancel();
    _retry = null;
  }

  void cancel() {
    _deadline?.cancel();
    _deadline = null;
    cancelRetry();
    _resetEvidence();
    _landingPending = null;
    _sample = null;
    _source = null;
  }
}
