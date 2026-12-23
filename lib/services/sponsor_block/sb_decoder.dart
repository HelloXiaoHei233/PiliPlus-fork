import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';

/// 1:1 纯 Dart 移植版 SponsorSkipperNet 4Hz 特征池化、双门限后处理解码与流式防抖稳定器
/// 对标 `sponsor-decoder.ts` & `scan-window.ts`
const double senseVoiceChunkSec = 30.0;
const double senseVoiceOverlapSec = 2.0;
const double senseVoiceMinTailSec = 6.0;
const double senseVoiceLfrFrameSec = 0.06;
const int senseVoiceMaxFrames = 620;
const int senseVoiceHiddenDim = 512;
const int posFeatDim = 3;
const int sponsorV2Hz = 4;
const double sponsorV2StepSec = 0.25;

const double _sponsorPlatVideoGate = 0.96;
const double _sponsorPlatFrameRatio = 0.82;
const double _sponsorPlatMeanRatio = 0.96;
const double _sponsorPlatMinDurSec = 20.0;
const double _sponsorShortStrictMaxDurSec = 15.0;
const double _sponsorShortStrictVideoGate = 0.97;

const List<SegmentType> modelCategories = [
  SegmentType.sponsor,
  SegmentType.selfpromo,
  SegmentType.interaction,
  SegmentType.intro,
  SegmentType.outro,
];

const Map<SegmentType, double> defaultMinDurationSec = {
  SegmentType.sponsor: 6.0,
  SegmentType.selfpromo: 5.0,
  SegmentType.interaction: 3.0,
  SegmentType.intro: 3.0,
  SegmentType.outro: 3.0,
};

class AudioSubChunkPlan {
  final int padStartSample;
  final int padEndSample;
  final double padStartSec;
  final double keepStartSec;
  final double keepEndSec;

  const AudioSubChunkPlan({
    required this.padStartSample,
    required this.padEndSample,
    required this.padStartSec,
    required this.keepStartSec,
    required this.keepEndSec,
  });
}

List<AudioSubChunkPlan> buildOverlappingSubChunkPlan({
  required int totalSamples,
  required int sampleRate,
  required double decodeStartSec,
  required double keepStartSec,
  required double keepEndSec,
  double chunkSec = senseVoiceChunkSec,
  double overlapSec = senseVoiceOverlapSec,
  double minTailSec = senseVoiceMinTailSec,
}) {
  final batchDurSec = totalSamples / sampleRate;
  if (totalSamples < 400 || batchDurSec <= 0) return const [];

  final decodeEndSec = decodeStartSec + batchDurSec;
  final effKeepStart = math.max(decodeStartSec, keepStartSec);
  final effKeepEnd = math.min(decodeEndSec, keepEndSec);
  if (effKeepEnd <= effKeepStart + 1e-4) return const [];

  final coreEdges = <(double, double)>[];
  double cur = effKeepStart;
  while (cur < effKeepEnd - 1e-4) {
    double nxt = math.min(effKeepEnd, cur + chunkSec);
    final rem = effKeepEnd - nxt;
    if (rem > 1e-4 && rem < minTailSec) {
      // Only merge when the actual padded input fits the encoder.
      // Otherwise split evenly rather than creating a tiny second chunk.
      final padded = math.min(decodeEndSec, effKeepEnd + overlapSec) -
          math.max(decodeStartSec, cur - overlapSec);
      nxt = padded <= senseVoiceMaxFrames * senseVoiceLfrFrameSec
          ? effKeepEnd
          : (cur + effKeepEnd) / 2;
    }
    coreEdges.add((cur, nxt));
    cur = nxt;
  }

  final plan = <AudioSubChunkPlan>[];
  for (final (ks, ke) in coreEdges) {
    final padS = math.max(decodeStartSec, ks - overlapSec);
    final padE = math.min(decodeEndSec, ke + overlapSec);
    final s0 = math.max(0, ((padS - decodeStartSec) * sampleRate).round());
    final s1 = math.min(
      totalSamples,
      ((padE - decodeStartSec) * sampleRate).round(),
    );
    if (s1 - s0 < 400) continue;
    plan.add(
      AudioSubChunkPlan(
        padStartSample: s0,
        padEndSample: s1,
        padStartSec: decodeStartSec + s0 / sampleRate,
        keepStartSec: ks,
        keepEndSec: ke,
      ),
    );
  }
  return plan;
}

void accumulateEncoderOutputToGrid({
  required Float32List encoderOut,
  required int numLfrFrames,
  required int hiddenDim,
  required double padStartSec,
  required double keepStartSec,
  required double keepEndSec,
  required Float32List outAccum,
  required Float32List outCounts,
  required int totalBins,
  double stepSec = sponsorV2StepSec,
  int binOffset = 0,
}) {
  if (numLfrFrames <= 0 || hiddenDim <= 0 || totalBins <= 0) return;

  for (int f = 0; f < numLfrFrames; f++) {
    final frameTime = padStartSec + (f + 0.5) * senseVoiceLfrFrameSec;
    if (frameTime < keepStartSec - 1e-6 || frameTime >= keepEndSec + 1e-6) {
      continue;
    }
    final localIdx = (frameTime / stepSec).floor() - binOffset;
    if (localIdx < 0 || localIdx >= totalBins) continue;

    final srcOffset = f * hiddenDim;
    final dstOffset = localIdx * hiddenDim;
    for (int d = 0; d < hiddenDim; d++) {
      final v = encoderOut[srcOffset + d];
      if (v.isFinite) {
        outAccum[dstOffset + d] += v;
      }
    }
    outCounts[localIdx] += 1.0;
  }
}

void forwardBackwardFillRows(
  Float32List data,
  Float32List counts,
  int numRows,
  int rowDim,
) {
  for (int r = 1; r < numRows; r++) {
    if (counts[r] == 0 && counts[r - 1] > 0) {
      final prevOff = (r - 1) * rowDim;
      final curOff = r * rowDim;
      for (int d = 0; d < rowDim; d++) {
        data[curOff + d] = data[prevOff + d];
      }
      counts[r] = 1.0;
    }
  }
  for (int r = numRows - 2; r >= 0; r--) {
    if (counts[r] == 0 && counts[r + 1] > 0) {
      final nextOff = (r + 1) * rowDim;
      final curOff = r * rowDim;
      for (int d = 0; d < rowDim; d++) {
        data[curOff + d] = data[nextOff + d];
      }
      counts[r] = 1.0;
    }
  }
}

double _clamp01(double v) => v <= 0.0 ? 0.0 : (v >= 1.0 ? 1.0 : v);
double _clampRange(double v, double lo, double hi) =>
    v < lo ? lo : (v > hi ? hi : v);

Float32List buildPositionFeatures({
  required int numSteps,
  required double offsetSec,
  required double totalDuration,
  double stepSec = sponsorV2StepSec,
}) {
  if (numSteps <= 0) return Float32List(0);
  final dur = math.max(
    totalDuration,
    math.max(offsetSec + numSteps * stepSec, 1.0),
  );
  final out = Float32List(numSteps * posFeatDim);
  for (int i = 0; i < numSteps; i++) {
    final t = offsetSec + (i + 0.5) * stepSec;
    final base = i * posFeatDim;
    out[base] = _clamp01(t / dur);
    out[base + 1] = _clamp01(t / 600.0);
    out[base + 2] = _clamp01((dur - t) / 600.0);
  }
  return out;
}

double _weightedMedian(List<double> values, List<double> weights) {
  final n = values.length;
  if (n == 0) return 0.0;
  if (n == 1) return values[0];
  final indices = List<int>.generate(n, (i) => i)
    ..sort((a, b) => values[a].compareTo(values[b]));

  double totalW = 0.0;
  for (int i = 0; i < n; i++) {
    totalW += math.max(weights[i], 1e-6);
  }
  final half = 0.5 * totalW;
  double acc = 0.0;
  for (int i = 0; i < n; i++) {
    final idx = indices[i];
    acc += math.max(weights[idx], 1e-6);
    if (acc >= half) return values[idx];
  }
  return values[indices.last];
}

double _centroidPeakTime(
  Float32List bCol,
  int peakIdx,
  double stepSec,
  double offsetSec, {
  double floor = 0.12,
}) {
  final tLen = bCol.length;
  final radius = math.max(1, (0.5 / stepSec).round());
  final lo = math.max(0, peakIdx - radius);
  final hi = math.min(tLen, peakIdx + radius + 1);

  double wSum = 0.0;
  double weightedIdx = 0.0;
  for (int k = lo; k < hi; k++) {
    final w = math.max(0.0, bCol[k] - floor);
    wSum += w;
    weightedIdx += k * w;
  }
  if (wSum <= 1e-6) {
    return offsetSec + (peakIdx + 0.5) * stepSec;
  }
  return offsetSec + (weightedIdx / wSum + 0.5) * stepSec;
}

/// 从 Head 输出概率与边界偏移量解码出时间轴片段
List<SbPredictedSegment> decodeSegmentsFromProbs({
  required Float32List frameProbs,
  required int numSteps,
  Float32List? boundaryProbs,
  Float32List? offsetPreds,
  Float32List? videoProbs,
  double offsetSec = 0.0,
  double totalDuration = 0.0,
  double stepSec = sponsorV2StepSec,
  double sponsorThreshold = 0.85,
  double otherThreshold = 0.65,
  double gapMergeSec = 2.5,
  double videoGate = 0.25,
}) {
  final tLen = numSteps;
  final numClasses = modelCategories.length;
  if (tLen <= 0) return const [];
  if (frameProbs.length != tLen * numClasses) {
    throw const FormatException('识别模型的帧概率数量不匹配');
  }

  final isHighRes = stepSec <= 0.5 + 1e-6;
  final hasBoundary =
      boundaryProbs != null && boundaryProbs.length >= tLen * numClasses * 2;
  final hasOffsets =
      offsetPreds != null && offsetPreds.length >= tLen * numClasses * 2;
  final loRatioStart = (isHighRes || hasOffsets) ? 0.8 : 0.65;
  final loRatioEnd = (isHighRes || hasOffsets) ? 0.68 : 0.65;

  final winStartSec = offsetSec;
  final winEndSec = offsetSec + tLen * stepSec;

  final probsCol = Float32List(tLen);
  final smooth = Float32List(tLen);
  final bStartCol = hasBoundary ? Float32List(tLen) : null;
  final bEndCol = hasBoundary ? Float32List(tLen) : null;

  final results = <SbPredictedSegment>[];
  final gapSteps = (gapMergeSec / stepSec).round();

  for (int cIdx = 0; cIdx < numClasses; cIdx++) {
    final cat = modelCategories[cIdx];
    final hiTh =
        cat == SegmentType.sponsor ? sponsorThreshold : otherThreshold;
    final loThStart = hiTh * loRatioStart;
    final loThEnd = hiTh * loRatioEnd;
    final minDur = defaultMinDurationSec[cat] ?? 3.0;

    final vidProb =
        (videoProbs != null && videoProbs.length > cIdx)
        ? videoProbs[cIdx]
        : null;
    if (vidProb != null && vidProb < math.min(videoGate, hiTh * 0.5)) {
      continue;
    }

    for (int t = 0; t < tLen; t++) {
      probsCol[t] = frameProbs[t * numClasses + cIdx];
      if (hasBoundary) {
        final bOff = (t * numClasses + cIdx) * 2;
        bStartCol![t] = boundaryProbs[bOff];
        bEndCol![t] = boundaryProbs[bOff + 1];
      }
    }

    if (tLen >= 3) {
      final wSide = isHighRes ? 0.2 : 0.25;
      final wMid = isHighRes ? 0.6 : 0.5;
      smooth[0] = wMid * probsCol[0] + wSide * probsCol[1];
      for (int t = 1; t < tLen - 1; t++) {
        smooth[t] =
            wSide * probsCol[t - 1] +
            wMid * probsCol[t] +
            wSide * probsCol[t + 1];
      }
      smooth[tLen - 1] = wSide * probsCol[tLen - 2] + wMid * probsCol[tLen - 1];
    } else {
      smooth.setAll(0, probsCol);
    }

    var rawSpans = <(int, int)>[];
    int i = 0;
    while (i < tLen) {
      if (smooth[i] >= hiTh) {
        int s = i;
        while (s > 0 && smooth[s - 1] >= loThStart) {
          s--;
        }
        int e = i;
        while (e + 1 < tLen && smooth[e + 1] >= loThEnd) {
          e++;
        }
        if (rawSpans.isNotEmpty && s <= rawSpans.last.$2 + 1) {
          rawSpans[rawSpans.length - 1] = (
            rawSpans.last.$1,
            math.max(rawSpans.last.$2, e),
          );
        } else {
          rawSpans.add((s, e));
        }
        i = e + 1;
      } else {
        i++;
      }
    }

    // Dual-gate O(T) moving-average plateau rescue
    final platEnabled =
        cat == SegmentType.sponsor &&
        isHighRes &&
        (vidProb == null || vidProb >= _sponsorPlatVideoGate);
    if (platEnabled) {
      final effPlatFrame = hiTh * _sponsorPlatFrameRatio;
      final effPlatMean = hiTh * _sponsorPlatMeanRatio;
      if (effPlatMean < hiTh) {
        final w = math.max(1, (_sponsorPlatMinDurSec / stepSec).round());
        final platSpans = <(int, int)>[];
        if (tLen >= w) {
          final cs = Float64List(tLen + 1);
          final bad = effPlatFrame > 0.0 ? Int32List(tLen + 1) : null;
          for (int t = 0; t < tLen; t++) {
            final v = smooth[t];
            cs[t + 1] = cs[t] + v;
            if (bad != null) {
              bad[t + 1] = bad[t] + (v < effPlatFrame ? 1 : 0);
            }
          }
          final winSpans = <(int, int)>[];
          for (int rsI = 0; rsI <= tLen - w; rsI++) {
            final winMean = (cs[rsI + w] - cs[rsI]) / w;
            if (winMean >= effPlatMean &&
                (bad == null || bad[rsI + w] - bad[rsI] == 0)) {
              final reI = rsI + w - 1;
              if (winSpans.isNotEmpty && rsI <= winSpans.last.$2 + 1) {
                winSpans[winSpans.length - 1] = (winSpans.last.$1, reI);
              } else {
                winSpans.add((rsI, reI));
              }
            }
          }
          if (winSpans.isNotEmpty) {
            final refTh = effPlatFrame > 0.0 ? effPlatFrame : effPlatMean;
            for (final (rsI, reI) in winSpans) {
              double spanMax = smooth[rsI];
              for (int k = rsI + 1; k <= reI; k++) {
                if (smooth[k] > spanMax) spanMax = smooth[k];
              }
              final isRescuedOnly = spanMax < hiTh;
              final expLoS = isRescuedOnly
                  ? refTh * loRatioStart
                  : math.min(loThStart, refTh);
              final expLoE = isRescuedOnly
                  ? refTh * loRatioEnd
                  : math.min(loThEnd, refTh);
              int s = rsI;
              while (s > 0 && smooth[s - 1] >= expLoS) {
                s--;
              }
              int e = reI;
              while (e + 1 < tLen && smooth[e + 1] >= expLoE) {
                e++;
              }
              platSpans.add((s, e));
            }
          }
        }
        if (platSpans.isNotEmpty) {
          final combined = <(int, int)>[...rawSpans, ...platSpans]
            ..sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2);
          final mergedRaw = <(int, int)>[];
          for (final (s, e) in combined) {
            if (mergedRaw.isNotEmpty && s <= mergedRaw.last.$2 + 1) {
              mergedRaw[mergedRaw.length - 1] = (
                mergedRaw.last.$1,
                math.max(mergedRaw.last.$2, e),
              );
            } else {
              mergedRaw.add((s, e));
            }
          }
          rawSpans = mergedRaw;
        }
      }
    }

    if (rawSpans.isEmpty) continue;

    final splitSpans = <(int, int)>[];
    final minSteps = math.max(2, (minDur / stepSec).round());
    final pairGapSteps = math.max(1, (3.0 / stepSec).round());

    for (final (s, e) in rawSpans) {
      if (bStartCol != null && bEndCol != null && e - s + 1 >= minSteps * 2 + 2) {
        int curS = s;
        int scan = s + minSteps;
        while (scan <= e - minSteps) {
          if (bEndCol[scan] >= 0.45) {
            final nb0 = math.max(curS + 1, scan - 2);
            final nb1 = math.min(e, scan + 3);
            double nbMax = bEndCol[nb0];
            for (int k = nb0 + 1; k < nb1; k++) {
              if (bEndCol[k] > nbMax) nbMax = bEndCol[k];
            }
            if (bEndCol[scan] >= nbMax - 1e-6) {
              final ks0 = scan + 1;
              final ks1 = math.min(e - minSteps + 1, scan + pairGapSteps + 1);
              if (ks1 > ks0) {
                int kStart = ks0;
                double bestStartVal = bStartCol[ks0];
                for (int k = ks0 + 1; k < ks1; k++) {
                  if (bStartCol[k] > bestStartVal) {
                    bestStartVal = bStartCol[k];
                    kStart = k;
                  }
                }
                if (bestStartVal >= 0.45) {
                  double valley = smooth[scan];
                  for (int k = scan + 1; k <= kStart; k++) {
                    if (smooth[k] < valley) valley = smooth[k];
                  }
                  final strongPair =
                      bEndCol[scan] >= 0.65 && bestStartVal >= 0.65;
                  if (valley < hiTh * 0.95 || strongPair) {
                    splitSpans.add((curS, scan));
                    curS = kStart;
                    scan = curS + minSteps;
                    continue;
                  }
                }
              }
            }
          }
          scan++;
        }
        splitSpans.add((curS, e));
      } else {
        splitSpans.add((s, e));
      }
    }

    final mergedSpans = <(int, int)>[];
    for (final (s, e) in splitSpans) {
      if (mergedSpans.isNotEmpty && s - mergedSpans.last.$2 - 1 <= gapSteps) {
        final prevE = mergedSpans.last.$2;
        bool blocked = false;
        if (bStartCol != null && bEndCol != null) {
          double maxEnd = 0.0;
          final e0 = math.max(0, prevE - 1);
          final e1 = math.min(tLen, s + 1);
          for (int k = e0; k < e1; k++) {
            if (bEndCol[k] > maxEnd) maxEnd = bEndCol[k];
          }
          double maxStart = 0.0;
          final s0 = math.max(0, prevE);
          final s1 = math.min(tLen, s + 2);
          for (int k = s0; k < s1; k++) {
            if (bStartCol[k] > maxStart) maxStart = bStartCol[k];
          }
          blocked = maxEnd >= 0.5 && maxStart >= 0.5;
        }
        if (!blocked) {
          mergedSpans[mergedSpans.length - 1] = (mergedSpans.last.$1, e);
          continue;
        }
      }
      mergedSpans.add((s, e));
    }

    SbPredictedSegment? prevCatResult;
    for (int spanIdx = 0; spanIdx < mergedSpans.length; spanIdx++) {
      final (s, e) = mergedSpans[spanIdx];
      final prevSpanEnd = spanIdx > 0 ? mergedSpans[spanIdx - 1].$2 : -1;
      final nextSpanStart =
          spanIdx + 1 < mergedSpans.length ? mergedSpans[spanIdx + 1].$1 : tLen;
      final rawStart = offsetSec + s * stepSec;
      final rawEnd = offsetSec + (e + 1) * stepSec;

      double? tBStart;
      double peakSVal = 0.0;
      double? tBEnd;
      double peakEVal = 0.0;

      if (bStartCol != null && bEndCol != null) {
        final sBack = (4.0 / stepSec).round();
        final sFwd = ((isHighRes ? 10.0 : 6.0) / stepSec).round();
        final minGuard = math.max(1, (2.0 / stepSec).round());
        final wS0 = math.max(prevSpanEnd + 1, math.max(0, s - sBack));
        final wS1 = math.min(tLen, math.min(e - minGuard + 1, s + sFwd + 1));
        if (wS1 > wS0) {
          int peakS = wS0;
          peakSVal = bStartCol[wS0];
          for (int t = wS0 + 1; t < wS1; t++) {
            if (bStartCol[t] > peakSVal) {
              peakSVal = bStartCol[t];
              peakS = t;
            }
          }
          if (peakSVal >= 0.25) {
            tBStart = _centroidPeakTime(bStartCol, peakS, stepSec, offsetSec);
          }
        }

        final eBack = ((isHighRes ? 8.0 : 5.0) / stepSec).round();
        final eFwd = (5.0 / stepSec).round();
        final wE0 = math.max(0, math.max(s + minGuard, e - eBack));
        final wE1 = math.min(nextSpanStart, math.min(tLen, e + eFwd + 1));
        if (wE1 > wE0) {
          int peakE = wE0;
          peakEVal = bEndCol[wE0];
          for (int t = wE0 + 1; t < wE1; t++) {
            if (bEndCol[t] > peakEVal) {
              peakEVal = bEndCol[t];
              peakE = t;
            }
          }
          if (peakEVal >= 0.25) {
            tBEnd = _centroidPeakTime(bEndCol, peakE, stepSec, offsetSec);
          }
        }
      }

      double? tOffStart;
      double? tOffEnd;
      if (hasOffsets) {
        final confTh = math.max(loThEnd, hiTh * 0.85);
        final vStarts = <double>[];
        final vEnds = <double>[];
        final vWeights = <double>[];

        for (int t = s; t <= e; t++) {
          if (probsCol[t] >= confTh) {
            final center = offsetSec + (t + 0.5) * stepSec;
            final oBase = (t * numClasses + cIdx) * 2;
            vStarts.add(center - offsetPreds[oBase]);
            vEnds.add(center + offsetPreds[oBase + 1]);
            vWeights.add(probsCol[t]);
          }
        }
        if (vStarts.isEmpty) {
          for (int t = s; t <= e; t++) {
            final center = offsetSec + (t + 0.5) * stepSec;
            final oBase = (t * numClasses + cIdx) * 2;
            vStarts.add(center - offsetPreds[oBase]);
            vEnds.add(center + offsetPreds[oBase + 1]);
            vWeights.add(probsCol[t]);
          }
        }
        if (vStarts.isNotEmpty) {
          tOffStart = _weightedMedian(vStarts, vWeights);
          tOffEnd = _weightedMedian(vEnds, vWeights);
        }
      }

      double startSec;
      if (tBStart != null) {
        if (peakSVal >= 0.45) {
          startSec =
              (tOffStart != null && (tBStart - tOffStart).abs() <= 6.0)
              ? 0.7 * tBStart + 0.3 * tOffStart
              : tBStart;
        } else {
          startSec =
              (tOffStart != null && (tBStart - tOffStart).abs() <= 10.0)
              ? 0.55 * tBStart + 0.45 * tOffStart
              : tBStart;
        }
      } else if (tOffStart != null) {
        final clampedOff = _clampRange(
          tOffStart,
          rawStart - 5.0,
          rawEnd - minDur,
        );
        startSec = 0.65 * clampedOff + 0.35 * rawStart;
      } else {
        startSec = rawStart;
      }

      double endSec;
      if (tBEnd != null) {
        if (peakEVal >= 0.45) {
          endSec =
              (tOffEnd != null && (tBEnd - tOffEnd).abs() <= 6.0)
              ? 0.7 * tBEnd + 0.3 * tOffEnd
              : tBEnd;
        } else {
          endSec =
              (tOffEnd != null && (tBEnd - tOffEnd).abs() <= 10.0)
              ? 0.55 * tBEnd + 0.45 * tOffEnd
              : tBEnd;
        }
      } else if (tOffEnd != null) {
        final clampedOff = _clampRange(
          tOffEnd,
          startSec + minDur,
          rawEnd + 5.0,
        );
        endSec = 0.65 * clampedOff + 0.35 * rawEnd;
      } else {
        endSec = rawEnd;
      }

      startSec = _clampRange(startSec, winStartSec, winEndSec);
      if (prevCatResult != null && startSec < prevCatResult.endSec) {
        startSec = prevCatResult.endSec;
      }
      endSec = _clampRange(endSec, startSec, winEndSec);
      if (totalDuration > 0 && endSec > totalDuration) {
        endSec = totalDuration;
      }

      final segDur = endSec - startSec;
      if (segDur < minDur) continue;
      if (cat == SegmentType.sponsor &&
          isHighRes &&
          segDur < _sponsorShortStrictMaxDurSec &&
          vidProb != null &&
          vidProb < _sponsorShortStrictVideoGate) {
        continue;
      }

      final sliceS = math.max(0, ((startSec - offsetSec) / stepSec).floor());
      final sliceE = math.min(
        tLen,
        math.max(sliceS + 1, ((endSec - offsetSec) / stepSec).ceil()),
      );
      double sumProb = 0.0;
      for (int t = sliceS; t < sliceE; t++) {
        sumProb += probsCol[t];
      }
      double conf = sumProb / math.max(1, sliceE - sliceS);
      if (vidProb != null) {
        conf = 0.75 * conf + 0.25 * vidProb;
      }

      final roundedStart = (startSec * 100).round() / 100.0;
      final roundedEnd = (endSec * 100).round() / 100.0;
      final roundedConf = (conf * 10000).round() / 10000.0;

      final emitted = SbPredictedSegment(
        category: cat,
        actionType: ActionType.skip,
        startSec: roundedStart,
        endSec: roundedEnd,
        confidence: roundedConf,
      );
      results.add(emitted);
      prevCatResult = emitted;
    }
  }

  results.sort(
    (a, b) => a.startSec != b.startSec
        ? a.startSec.compareTo(b.startSec)
        : a.endSec.compareTo(b.endSec),
  );
  return results;
}

/// A real feature gap can be 2.25 s, shorter than the segment merge margin.
/// Only coalesce predictions whose features came from the same island.
List<SbPredictedSegment> finalizeSbIslands(
  Iterable<List<SbPredictedSegment>> islands,
) =>
    [for (final island in islands) ...mergeDiscoveredSegments(const [], island)]
      ..sort((a, b) => a.startSec.compareTo(b.startSec));

List<SbPredictedSegment> mergeDiscoveredSegments(
  List<SbPredictedSegment> existing,
  List<SbPredictedSegment> incoming,
) {
  final all = <SbPredictedSegment>[...existing, ...incoming]
    ..sort(
      (a, b) => a.startSec != b.startSec
          ? a.startSec.compareTo(b.startSec)
          : a.endSec.compareTo(b.endSec),
    );
  if (all.isEmpty) return const [];

  final merged = <SbPredictedSegment>[];
  final lastIdxByCat = <SegmentType, int>{};

  for (final seg in all) {
    final prevIdx = lastIdxByCat[seg.category];
    if (prevIdx != null &&
        seg.actionType == merged[prevIdx].actionType &&
        seg.startSec <= merged[prevIdx].endSec + 2.5) {
      final prev = merged[prevIdx];
      merged[prevIdx] = SbPredictedSegment(
        category: prev.category,
        actionType: prev.actionType,
        startSec: prev.startSec,
        endSec: math.max(prev.endSec, seg.endSec),
        confidence: math.max(prev.confidence, seg.confidence),
      );
    } else {
      lastIdxByCat[seg.category] = merged.length;
      merged.add(seg);
    }
  }
  return merged;
}

double _segmentOverlap(SbPredictedSegment a, SbPredictedSegment b) =>
    math.max(0.0, math.min(a.endSec, b.endSec) - math.max(a.startSec, b.startSec));

double _segmentIou(SbPredictedSegment a, SbPredictedSegment b) {
  final inter = _segmentOverlap(a, b);
  if (inter <= 0) return 0.0;
  final union = math.max(a.endSec, b.endSec) - math.min(a.startSec, b.startSec);
  return union > 0 ? inter / union : 0.0;
}

/// 流式扫描片段稳定器：抑制未完结窗口边缘的半截假阳性与 ±0.2s 边界抖动
List<SbPredictedSegment> stabilizeStreamingSegments({
  required List<SbPredictedSegment> existing,
  required List<SbPredictedSegment> incoming,
  required double islandStart,
  required double islandEnd,
  required double totalDuration,
  required bool isFinalPass,
  double frontierGuardSec = 10.0,
  double settledMarginSec = 90.0,
  double antiJitterThresholdSec = 4.0,
  double minUnfinishedIslandSec = 120.0,
}) {
  final outside = <SbPredictedSegment>[];
  final insideOld = <SbPredictedSegment>[];
  for (final seg in existing) {
    final mid = (seg.startSec + seg.endSec) * 0.5;
    if (mid < islandStart - 0.5 || mid > islandEnd + 0.5) {
      outside.add(seg);
    } else {
      insideOld.add(seg);
    }
  }

  if (isFinalPass) {
    return mergeDiscoveredSegments(outside, incoming);
  }

  final hasUnfinishedRight =
      totalDuration > 0 && islandEnd < totalDuration - 5.0;
  final hasUnfinishedLeft = islandStart > 5.0;
  final islandSpan = math.max(0.0, islandEnd - islandStart);

  if ((hasUnfinishedRight || hasUnfinishedLeft) &&
      islandSpan < minUnfinishedIslandSec) {
    return mergeDiscoveredSegments(outside, const []);
  }

  final filteredIncoming = incoming.where((seg) {
    if (hasUnfinishedRight && seg.endSec >= islandEnd - frontierGuardSec) {
      return false;
    }
    if (hasUnfinishedLeft && seg.startSec <= islandStart + frontierGuardSec) {
      return false;
    }
    return true;
  }).toList();

  final usedIncoming = <int>{};
  final stabilizedInside = <SbPredictedSegment>[];

  for (final oldSeg in insideOld) {
    final isSettledRight =
        !hasUnfinishedRight || oldSeg.endSec <= islandEnd - settledMarginSec;
    final isSettledLeft =
        !hasUnfinishedLeft || oldSeg.startSec >= islandStart + settledMarginSec;
    final isSettled = isSettledRight && isSettledLeft;

    int bestIdx = -1;
    double bestIou = 0.0;
    for (int i = 0; i < filteredIncoming.length; i++) {
      if (usedIncoming.contains(i)) continue;
      final cand = filteredIncoming[i];
      if (cand.category != oldSeg.category) continue;
      final iou = _segmentIou(oldSeg, cand);
      final ov = _segmentOverlap(oldSeg, cand);
      final minLen = math.max(
        0.5,
        math.min(oldSeg.durationSec, cand.durationSec),
      );
      if ((iou >= 0.4 || ov / minLen >= 0.5) && iou >= bestIou) {
        bestIou = iou;
        bestIdx = i;
      }
    }

    if (bestIdx >= 0) {
      usedIncoming.add(bestIdx);
      final cand = filteredIncoming[bestIdx];
      final dStart = (cand.startSec - oldSeg.startSec).abs();
      final dEnd = (cand.endSec - oldSeg.endSec).abs();
      if (isSettled &&
          dStart <= antiJitterThresholdSec &&
          dEnd <= antiJitterThresholdSec) {
        stabilizedInside.add(
          SbPredictedSegment(
            category: oldSeg.category,
            actionType: oldSeg.actionType,
            startSec: oldSeg.startSec,
            endSec: oldSeg.endSec,
            confidence: math.max(oldSeg.confidence, cand.confidence),
          ),
        );
      } else {
        stabilizedInside.add(cand);
      }
    } else if (isSettled && oldSeg.confidence >= 0.88) {
      stabilizedInside.add(oldSeg);
    }
  }

  for (int i = 0; i < filteredIncoming.length; i++) {
    if (!usedIncoming.contains(i)) {
      stabilizedInside.add(filteredIncoming[i]);
    }
  }

  // Distinct audio islands may be only 2.25 s apart. The usual 2.5 s
  // segment merge must never bridge an unread region between them.
  return [...outside, ...mergeDiscoveredSegments(const [], stabilizedInside)]
    ..sort((a, b) => a.startSec.compareTo(b.startSec));
}
