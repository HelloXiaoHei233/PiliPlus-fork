import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// SIDX and all public times are on the video presentation clock. A native
/// run carries an offset into PCM and a PTS relative to the first input.
typedef SbPcmRun = ({
  int firstSample,
  int endSample,
  double decodeStart,
  double keepStart,
  double keepEnd,
});

class SbAudioTimeline {
  static const jitter = .002;
  static const edgeTrim = .120;
  static const rate = 16000;

  static void checkTrack(double start, double end, double video) {
    final limit = math.min(2.0, video * .05);
    if (!start.isFinite ||
        !end.isFinite ||
        start < 0 ||
        end <= start ||
        start > limit ||
        (video - end).abs() > limit) {
      throw const HttpException('音轨范围与视频时长不符');
    }
  }

  /// tfdt is on the media clock. Only a negative track origin can have
  /// been clipped to zero by the unsigned SIDX presentation timestamp.
  static double align(
    double? mediaTime,
    double expected,
    double editOffset, {
    bool first = false,
  }) {
    if (mediaTime == null) return expected;
    final edited = mediaTime + editOffset;
    if ((edited - expected).abs() <= jitter) return edited;
    if (first && expected == 0 && edited < 0 && edited >= -edgeTrim)
      return edited;
    throw const HttpException('分片时间基与音轨索引不符');
  }

  static double _inputStart(int ptsUs, double origin, double edit, bool head) {
    if (ptsUs == 0) return origin; // rebased to this fragment
    final raw = ptsUs / 1000000;
    // Extractors can report movie PTS or unedited media PTS. Prefer an
    // exact alignment to either clock over guessing a skipped packet.
    for (final candidate in [raw, raw + edit]) {
      if ((candidate - origin).abs() <= jitter) return candidate;
    }
    if (head) {
      // A skipped priming packet may make both clocks plausible. Prefer
      // the smallest forward step from tfdt (least discarded audio).
      final earlier = math.min(raw, raw + edit);
      final candidate = earlier > origin ? earlier : math.max(raw, raw + edit);
      if (candidate > origin && candidate - origin <= edgeTrim)
        return candidate;
    }
    throw const HttpException('音频输入时间与分片不符');
  }

  static SbPcmRun selectRun({
    required int samples,
    required List<int> runs,
    required int firstInputUs,
    required bool startsAtTrackHead,
    required double decodeStart,
    required double editOffset,
    required double coreStart,
    required double coreEnd,
    required bool first,
    required bool last,
  }) {
    if (samples <= 0 ||
        runs.isEmpty ||
        runs.length.isOdd ||
        runs.first != 0 ||
        coreEnd <= coreStart)
      throw const HttpException('音频时间戳无效');
    final start = _inputStart(
      firstInputUs,
      decodeStart,
      editOffset,
      startsAtTrackHead,
    );
    double? previousEnd;
    for (int i = 0; i < runs.length; i += 2) {
      final offset = runs[i];
      final end = i + 2 < runs.length ? runs[i + 2] : samples;
      final a = start + runs[i + 1] / 1000000;
      if (end <= offset ||
          end > samples ||
          (previousEnd != null && a < previousEnd - jitter)) {
        throw const HttpException('音频时间戳无效或回退');
      }
      previousEnd = a + (end - offset) / rate;
    }

    // Keep a nonempty required interval even for an isolated short tail.
    // Preserve the strict interior edge rather than tightening both sides.
    final margin = math.min(jitter, (coreEnd - coreStart) / 4);
    var left = coreStart + (first ? edgeTrim : margin);
    var right = coreEnd - (last ? edgeTrim : margin);
    if (left >= right) {
      if (first && last) {
        final mid = (coreStart + coreEnd) / 2;
        left = mid - margin;
        right = mid + margin;
      } else if (last) {
        right = left + margin;
      } else {
        left = right - margin;
      }
    }
    SbPcmRun? selected;
    for (int i = 0; i < runs.length; i += 2) {
      final offset = runs[i];
      final end = i + 2 < runs.length ? runs[i + 2] : samples;
      final a = start + runs[i + 1] / 1000000;
      final b = a + (end - offset) / rate;
      if (a > left || b < right) continue;
      if (selected != null) throw const HttpException('音频核心区间重叠');
      selected = (
        firstSample: offset,
        endSample: end,
        decodeStart: a,
        keepStart: math.max(a, coreStart),
        keepEnd: math.min(b, coreEnd),
      );
    }
    if (selected == null) throw const HttpException('音频核心区间不连续');
    return selected;
  }

  // An empty edit advances the movie clock; the following non-empty edit
  // supplies the media time at which presentation begins. Only unit-rate
  // affine mappings can be represented by a single time offset.
  static double editOffset(Uint8List init, int? mediaScale) {
    if (mediaScale == null || mediaScale <= 0) return 0;
    final view = ByteData.sublistView(init);
    (int, int)? box(int lo, int hi, String type) {
      for (var p = lo; p + 8 <= hi;) {
        var size = view.getUint32(p);
        var header = 8;
        if (size == 1) {
          if (p + 16 > hi) return null;
          size = view.getUint64(p + 8);
          header = 16;
        } else if (size == 0) {
          size = hi - p;
        }
        if (size < header || size > hi - p) return null;
        if (String.fromCharCodes(init, p + 4, p + 8) == type)
          return (p + header, p + size);
        p += size;
      }
      return null;
    }

    final moov = box(0, init.length, 'moov');
    if (moov == null) return 0;
    final trak = box(moov.$1, moov.$2, 'trak');
    if (trak == null) return 0;
    final edts = box(trak.$1, trak.$2, 'edts');
    if (edts == null) return 0;
    final elst = box(edts.$1, edts.$2, 'elst');
    if (elst == null) return 0;
    const bad = HttpException('无法对齐音轨编辑列表');
    if (elst.$1 + 8 > elst.$2) throw bad;
    final version = view.getUint8(elst.$1);
    final count = view.getUint32(elst.$1 + 4);
    if (count == 0) return 0;
    final width = version == 1 ? 8 : 4;
    final stride = 2 * width + 4;
    if (version > 1 || count > 2 || elst.$1 + 8 + count * stride > elst.$2)
      throw bad;
    double delay = 0;
    for (var i = 0; i < count; i++) {
      final p = elst.$1 + 8 + i * stride;
      final t = width == 8 ? view.getInt64(p + 8) : view.getInt32(p + 4);
      if (view.getUint32(p + 2 * width) != 0x10000) throw bad;
      if (t >= 0 && i == count - 1) return delay - t / mediaScale;
      if (t != -1 || i != 0) throw bad;
      final mvhd = box(moov.$1, moov.$2, 'mvhd');
      if (mvhd == null || mvhd.$1 >= mvhd.$2) throw bad;
      final pos = mvhd.$1 + (view.getUint8(mvhd.$1) == 1 ? 20 : 12);
      if (pos + 4 > mvhd.$2 || view.getUint32(pos) == 0) throw bad;
      final duration = width == 8 ? view.getUint64(p) : view.getUint32(p);
      delay = duration / view.getUint32(pos);
    }
    throw bad;
  }
}
