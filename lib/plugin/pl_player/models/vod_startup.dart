import 'dart:async';

/// One network VOD open. Native open() accepts a command, not a decoded frame.
/// A retry is a new source but shares the original attempt's retry budget.
final class VodStartup {
  static const limit = Duration(seconds: 15);
  static const retryDelay = Duration(seconds: 3);

  Timer? _deadline;
  Timer? _retry;
  int? _source;
  int? _confirmed;
  int? _spentRetry;
  Duration? _sample;
  Duration start = Duration.zero;

  bool get pending => _deadline != null;
  bool confirmed(int source) => _confirmed == source;

  void seek(int source, Duration position) {
    if (_source != source) return;
    start = position;
    _sample = null;
  }

  void begin(
    int source,
    Duration position, {
    required bool retry,
    required void Function() onTimeout,
    bool enabled = true,
  }) {
    cancel();
    if (!enabled || confirmed(source)) return;
    _source = source;
    start = position;
    if (retry) _spentRetry = source;
    _deadline = Timer(limit, () {
      cancel();
      onTimeout();
    });
  }

  // Only post-open samples count. A start offset or a seek alone isn't playback.
  bool observe(int source, Duration position, {required bool hasVideo}) {
    if (source != _source || !hasVideo) return false;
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
    _sample = null;
    _source = null;
  }
}
