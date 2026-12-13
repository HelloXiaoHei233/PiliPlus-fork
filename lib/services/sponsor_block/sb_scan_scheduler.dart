import 'dart:math' as math;

/// A batch owns [keepStartSec, keepEndSec). Decode padding is not coverage.
class SbScanWindow {
  final double keepStartSec;
  final double keepEndSec;

  const SbScanWindow({required this.keepStartSec, required this.keepEndSec});

  bool contains(double time) => keepStartSec <= time && time < keepEndSec;
}

/// Shared by the player and a late subscriber. Expiry is measured from the
/// original commit, never from a resubscription after switching audio.
class SbSeekTarget {
  SbSeekTarget(this.position, this.originMs);
  final Duration position;
  final int originMs;
  final age = Stopwatch()..start();
  bool invalid = false;
  bool confirmed = false;

  // Native playback can already be several seconds ahead by the next batch.
  void observe(int ms) {
    final target = position.inMilliseconds;
    // Before SIDX is available, a reverse seek cannot be confirmed merely
    // because the old position moved a little toward the target.
    if (reached(ms) && (target >= originMs || ms <= target)) confirmed = true;
  }

  bool get expired => invalid || age.elapsed >= const Duration(seconds: 12);

  bool reached(int actualMs) {
    final target = position.inMilliseconds;
    if (actualMs == target) return true;
    if (actualMs == originMs || (actualMs - target).abs() > 2000) return false;
    return target >= originMs ? actualMs >= target : actualMs < originMs;
  }
}

class SbScanCursor {
  SbScanCursor(this._positionMs, this.durationSec);

  final int Function() _positionMs;
  final double durationSec;
  List<SbScanWindow> windows = const [];
  SbSeekTarget? _target;
  bool _pending = false;
  bool get hasSeek => _pending && _target?.expired == false;

  void seek(Duration position) => commit(SbSeekTarget(position, _positionMs()));

  void commit(SbSeekTarget target) {
    _pending = true;
    _target = target;
  }

  Duration get settleDelay => !hasSeek
      ? Duration.zero
      : const Duration(milliseconds: 150) - _target!.age.elapsed;

  double takePlayhead() {
    final time = seconds;
    _pending = false;
    return time;
  }

  double get seconds {
    final ms = _positionMs();
    final actual = (ms / 1000).clamp(0.0, durationSec);
    final target = _target;
    if (target != null && !target.expired) {
      final time = (target.position.inMilliseconds / 1000).clamp(
        0.0,
        durationSec,
      );
      if (_pending || (!target.confirmed && !target.reached(ms))) return time;
      // Even a sub-second seek may cross a non-integral SIDX boundary.
      if ((actual - time).abs() <= 2 &&
          windows.any((w) => w.contains(time) && !w.contains(actual)) &&
          actual < durationSec)
        return time;
      target.confirmed = true;
    }
    _target = null;
    return actual;
  }
}

/// A landing in a narrow gap belongs to the surrounding island only when
/// the entire zero run fits. At the ends there may be just one neighbour.
int? sbLandingBin(List<int> mask, int bin) {
  if (mask.isEmpty) return null;
  final i = bin.clamp(0, mask.length - 1);
  if (mask[i] != 0) return i;
  int l = i, r = i;
  while (l > 0 && mask[l - 1] == 0 && i - l < sbGapBins) {
    l--;
  }
  while (r + 1 < mask.length && mask[r + 1] == 0 && r - l < sbGapBins) {
    r++;
  }
  if (r - l + 1 > sbGapBins) return null;
  if (l > 0) return l - 1;
  return r + 1 < mask.length ? r + 1 : null;
}

const sbGapBins = 8; // 2 seconds at 4 Hz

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
  double? islandEndSec,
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
    final end = islandEndSec ?? (playhead + leadSec);
    final start = end - contextSec;
    final canGrowRight = ahead != null && plans[ahead].keepStartSec <= end + 2;
    final canGrowLeft = behind != null && plans[behind].keepEndSec >= start - 2;
    if (leadSec < threshold && canGrowRight) return ahead;
    if (contextSec >= minContextSec) return null;
    if (canGrowLeft) return behind;
    if (canGrowRight) return ahead;
    // A discarded slice under the playhead has no neighbouring island yet.
    // Only read inside the actual budget, never chase a hole across the file.
    if (contextSec == 0 &&
        ahead != null &&
        plans[ahead].keepStartSec < playhead + threshold)
      return ahead;
    return null;
  }

  // At the tail grow the landing island backwards, not from 00:00.
  return ahead ?? behind;
}
