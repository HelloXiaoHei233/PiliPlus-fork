import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';

typedef SbHeadOutput = ({
  Float32List frameProbs,
  Float32List? boundaryProbs,
  Float32List? offsetPreds,
  Float32List? videoProbs,
});

const sbWindowBins = 1200 * sponsorV2Hz;
const sbStrideBins = sbWindowBins * 3 ~/ 4;

(int, int) sbHeadWindow(int left, int right, int seed) {
  final start = math.max(
    left,
    math.min(seed - sbWindowBins ~/ 2, right - sbWindowBins),
  );
  return (start, math.min(right, start + sbWindowBins));
}

/// 当前正在识别的视频 4Hz 特征表缓存（支持同视频切换音质/画质时无缝复用续扫）
class SbFeatureCache {
  // 30-second pages at the model's 4 Hz feature rate.
  static const int _pageBins = 30 * sponsorV2Hz;
  final String bvid;
  final int cid;
  final String modelKey;
  final int totalBins;
  final double totalDurationSec;
  final Uint8List filledMask4Hz;
  // At a fractional 250ms boundary two plans can write one bin. Restore
  // the original writer, independent of the order used to refill a cold page.
  late final _writer = Int32List(totalBins);
  List<(double, double)> layout = const [];
  final Map<int, _MediaFeaturePage> _pages = {};
  static const maxPages = 60;
  int get residentPages => _pages.length;
  // Coverage drives scheduling. Residency is separate; a cache miss must
  // read audio, not silently replace an evicted vector with zeros.
  final Map<int, SbHeadOutput> fixedHeads = {};
  int? refillGeneration;
  Future<void> Function(int, int)? refill;
  int filledBinsCount = 0;
  // Only actual PCM contributes to the mask. Keep the absolute bin origin
  // at video zero even when the validated track starts later or ends earlier.
  double audioStartSec = 0;
  late double audioEndSec = totalDurationSec;
  bool _needFirst = false, _needLast = false;

  void setTrack(double start, double end) {
    audioStartSec = start;
    audioEndSec = math.min(totalDurationSec, end);
    _needFirst = true;
    _needLast = true;
  }

  void acceptBounds({double? first, double? last}) {
    if (first != null) {
      audioStartSec = math.max(audioStartSec, first);
      _needFirst = false;
    }
    if (last != null) {
      audioEndSec = math.min(audioEndSec, last);
      _needLast = false;
    }
  }

  double audioPosition(double seconds) => seconds.clamp(
    audioStartSec,
    math.max(audioStartSec, audioEndSec - 1 / 16000),
  );

  bool needsEdge(bool first, bool last) =>
      (first && _needFirst) || (last && _needLast);

  int get firstBin => (audioStartSec * sponsorV2Hz).floor();
  int get endBin => math.min(totalBins, (audioEndSec * sponsorV2Hz).ceil());
  void remember(int start, int end) {
    for (var i = math.max(firstBin, start); i < math.min(endBin, end); i++) {
      if (filledMask4Hz[i] == 0) {
        filledMask4Hz[i] = 1;
        filledBinsCount++;
      }
    }
  }

  bool resident(int start, int end) {
    for (var i = start; i < end; i++) {
      if (filledMask4Hz[i] != 0 &&
          _pages[i ~/ _pageBins]?.valid[i % _pageBins] != 1)
        return false;
    }
    return true;
  }

  Future<void> prepare(int start, int end) async {
    // Touch the entire window before loading adjacent pages, including
    // partially populated edge pages.
    for (
      int i = start ~/ _pageBins;
      i < (end + _pageBins - 1) ~/ _pageBins;
      i++
    ) {
      final page = _pages.remove(i);
      if (page != null) _pages[i] = page;
    }
    if (!resident(start, end)) await refill?.call(start, end);
    if (!resident(start, end)) throw StateError('音频窗口不完整，未保存识别结果');
  }

  bool get complete =>
      !_needFirst &&
      !_needLast &&
      audioEndSec > audioStartSec &&
      isRangeCovered(audioStartSec, audioEndSec);

  // A seek can preempt Head after a window has already committed features.
  final pendingPredictions = <int>{};
  List<SbPredictedSegment> stabilizedSegments = const [];

  SbFeatureCache({
    required this.bvid,
    required this.cid,
    required this.modelKey,
    required this.totalBins,
    required this.totalDurationSec,
  }) : filledMask4Hz = Uint8List(totalBins);

  double get scannedSec =>
      math.min(totalDurationSec, filledBinsCount * sponsorV2StepSec);

  bool isRangeCovered(double startSec, double endSec) {
    final b0 = math.max(firstBin, (startSec * sponsorV2Hz).floor());
    final b1 = math.min(endBin, (endSec * sponsorV2Hz).ceil());
    if (b1 <= b0) return true;
    for (int i = b0; i < b1; i++) {
      if (filledMask4Hz[i] == 0) return false;
    }
    return true;
  }

  (int, int)? writeBins({
    required int keepStartBin,
    required int keepEndBin,
    required Float32List localFeats,
    required Float32List localAcoustic,
    bool restoring = false,
    int planIndex = 0,
  }) {
    final copyStart = math.max(0, keepStartBin);
    final copyEnd = math.min(totalBins, keepEndBin);
    if (copyEnd <= copyStart) return null;
    if (!restoring) {
      fixedHeads.removeWhere(
        (start, _) => start < copyEnd && start + sbWindowBins > copyStart,
      );
    }
    final srcBin = copyStart - keepStartBin;

    var bin = copyStart;
    while (bin < copyEnd) {
      final pageIndex = bin ~/ _pageBins;
      var pageEnd = math.min(copyEnd, (pageIndex + 1) * _pageBins);
      final writer = planIndex + 1;
      if (restoring) {
        bool accepts(int i) =>
            filledMask4Hz[i] != 0 && (_writer[i] == 0 || _writer[i] == writer);
        if (!accepts(bin)) {
          bin++;
          continue;
        }
        var stop = bin + 1;
        while (stop < pageEnd && accepts(stop)) {
          stop++;
        }
        pageEnd = stop;
      }
      _writer.fillRange(bin, pageEnd, writer);
      final rows = pageEnd - bin;
      final page = _pages.remove(pageIndex) ?? _MediaFeaturePage();
      _pages[pageIndex] = page;
      if (_pages.length > maxPages) _pages.remove(_pages.keys.first);
      final dstRow = bin - pageIndex * _pageBins;
      page.valid.fillRange(dstRow, dstRow + rows, 1);
      final srcRow = srcBin + bin - copyStart;
      page.features.setRange(
        dstRow * senseVoiceHiddenDim,
        (dstRow + rows) * senseVoiceHiddenDim,
        localFeats,
        srcRow * senseVoiceHiddenDim,
      );
      page.acoustic.setRange(
        dstRow * acousticFeatDim,
        (dstRow + rows) * acousticFeatDim,
        localAcoustic,
        srcRow * acousticFeatDim,
      );
      bin = pageEnd;
    }
    if (!restoring) {
      remember(copyStart, copyEnd);
      pendingPredictions.add(copyStart);
    }
    return (copyStart, copyEnd);
  }

  Float32List readFeatures(int startBin, int endBin) =>
      _readRows(startBin, endBin, senseVoiceHiddenDim, (page) => page.features);

  Float32List readAcoustic(int startBin, int endBin) =>
      _readRows(startBin, endBin, acousticFeatDim, (page) => page.acoustic);

  Float32List _readRows(
    int startBin,
    int endBin,
    int dimension,
    Float32List Function(_MediaFeaturePage) select,
  ) {
    final start = startBin.clamp(0, totalBins);
    final end = endBin.clamp(start, totalBins);
    if (!resident(start, end)) throw StateError('缺少已扫描的特征页');
    final result = Float32List((end - start) * dimension);
    var bin = start;
    while (bin < end) {
      final pageIndex = bin ~/ _pageBins;
      final pageEnd = math.min(end, (pageIndex + 1) * _pageBins);
      final page = _pages[pageIndex];
      if (page != null) {
        final rows = pageEnd - bin;
        final srcRow = bin - pageIndex * _pageBins;
        final dstRow = bin - start;
        final source = select(page);
        result.setRange(
          dstRow * dimension,
          (dstRow + rows) * dimension,
          source,
          srcRow * dimension,
        );
      }
      bin = pageEnd;
    }
    return result;
  }
}

class _MediaFeaturePage {
  final valid = Uint8List(SbFeatureCache._pageBins);
  final Float32List features = Float32List(
    SbFeatureCache._pageBins * senseVoiceHiddenDim,
  );
  final Float32List acoustic = Float32List(
    SbFeatureCache._pageBins * acousticFeatDim,
  );
}
