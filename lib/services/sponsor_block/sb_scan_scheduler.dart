import 'dart:math' as math;

/// A batch owns [keepStartSec, keepEndSec). Decode padding is not coverage.
class SbScanWindow {
  final double keepStartSec;
  final double keepEndSec;

  const SbScanWindow({required this.keepStartSec, required this.keepEndSec});

  bool contains(double time) => keepStartSec <= time && time < keepEndSec;
}

/// Only committed seeks move the scan. Native position can trail seek() briefly.
class SbScanCursor {
  SbScanCursor(this._positionMs, this.durationSec);

  final int Function() _positionMs;
  final double durationSec;
  final Stopwatch _sinceSeek = Stopwatch();
  double? _target;
  bool _pending = false;
  bool get hasSeek => _pending;

  void seek(Duration position) {
    _pending = true;
    _target = (position.inMilliseconds / 1000).clamp(0.0, durationSec);
    _sinceSeek
      ..reset()
      ..start();
  }

  Duration get settleDelay => _target == null
      ? Duration.zero
      : const Duration(milliseconds: 150) - _sinceSeek.elapsed;

  double takePlayhead() {
    final time = seconds;
    _pending = false;
    return time;
  }

  double get seconds {
    final actual = (_positionMs() / 1000).clamp(0.0, durationSec);
    final target = _target;
    if (target == null) return actual;
    if (_pending ||
        (_sinceSeek.elapsedMilliseconds < 2000 &&
            (actual - target).abs() > 2)) {
      return target;
    }
    _target = null;
    return actual;
  }
}

/// Plans and pending indices are ordered by media time, not request order.
/// Null means the configured lead is already buffered.
int? nextSbWindow({
  required List<SbScanWindow> plans,
  required Set<int> pending,
  required double playhead,
  required double leadSec,
  required double contextSec,
  required double targetSec,
  required double minContextSec,
  required bool holding,
}) {
  int? behind;
  int? ahead;
  for (final i in pending) {
    final window = plans[i];
    if (window.contains(playhead)) return i;
    if (window.keepStartSec > playhead) {
      ahead = i;
      break;
    }
    behind = i;
  }

  if (targetSec > 0) {
    final margin = math.min(60.0, targetSec * 0.35);
    final threshold = holding ? math.max(15.0, targetSec - margin) : targetSec;
    if (leadSec >= threshold || (ahead == null && leadSec > 0)) {
      if (contextSec >= minContextSec) return null;
      // Grow this island, not another one across a failed slice. Prefer
      // earlier context; only extend lookahead at the start of the video.
      final end = playhead + leadSec;
      if (behind != null && plans[behind].keepEndSec >= end - contextSec - 2) {
        return behind;
      }
      if (ahead != null && plans[ahead].keepStartSec <= end + 2) {
        return ahead;
      }
      return null;
    }
  }

  // At the tail grow the landing island backwards, not from 00:00.
  return ahead ?? behind;
}
