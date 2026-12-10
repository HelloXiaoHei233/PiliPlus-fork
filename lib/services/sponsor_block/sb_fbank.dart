import 'dart:math' as math;
import 'dart:typed_data';

/// 1:1 纯 Dart 移植版 FunASR SenseVoice `WavFrontend` 与 8 维局部声学边界特征提取器
/// 对标 `SponsorSkipperNet/extension/src/core/fbank.ts`
const int fbankSampleRate = 16000;
const int fbankNumMels = 80;
const int fbankFrameLengthSamples = 400; // 25 ms @ 16 kHz
const int fbankFrameShiftSamples = 160; // 10 ms @ 16 kHz
const int fbankFftSize = 512; // next power of 2 >= 400
const int fbankLfrM = 7;
const int fbankLfrN = 6;
const int fbankLfrFeatDim = fbankNumMels * fbankLfrM; // 560
const int acousticFeatDim = 8;

const double _fbankShiftSec = 0.01;
const double _fbankCenterOffsetSec = 0.0125;
const double _upscaleFactor = 32768.0;
const double _preemphCoeff = 0.97;
const double _lowFreqHz = 20.0;
const double _highFreqHz = 8000.0;
const double _float32Epsilon = 1.1920928955078125e-7;
const double _ln10 = 2.302585092994046;

class CmvnStats {
  final Float32List means;
  final Float32List vars;

  const CmvnStats({required this.means, required this.vars});

  factory CmvnStats.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('Invalid CMVN JSON: expected an object');
    }
    List<dynamic>? rawMeans;
    List<dynamic>? rawVars;
    final cmvn = raw['cmvn'];
    if (cmvn is List && cmvn.length >= 2) {
      rawMeans = cmvn[0] as List?;
      rawVars = cmvn[1] as List?;
    } else if (raw['means'] is List && raw['vars'] is List) {
      rawMeans = raw['means'] as List?;
      rawVars = raw['vars'] as List?;
    }
    if (rawMeans == null ||
        rawVars == null ||
        rawMeans.isEmpty ||
        rawMeans.length != rawVars.length) {
      throw const FormatException('Invalid CMVN JSON arrays');
    }
    final dim = rawMeans.length;
    final means = Float32List(dim);
    final vars = Float32List(dim);
    for (int i = 0; i < dim; i++) {
      final m = (rawMeans[i] as num).toDouble();
      final v = (rawVars[i] as num).toDouble();
      if (!m.isFinite || !v.isFinite) {
        throw FormatException('Invalid CMVN value at index $i');
      }
      means[i] = m;
      vars[i] = v;
    }
    return CmvnStats(means: means, vars: vars);
  }
}

class SenseVoiceFrontendOutput {
  final Float32List feats;
  final int numFrames;
  final int featDim;
  final Float32List fbankData;
  final int numFbankFrames;

  const SenseVoiceFrontendOutput({
    required this.feats,
    required this.numFrames,
    required this.featDim,
    required this.fbankData,
    required this.numFbankFrames,
  });
}

class _SparseMelFilter {
  final int startBin;
  final int endBin;
  final Float64List weights;
  const _SparseMelFilter(this.startBin, this.endBin, this.weights);
}

class _FbankDspTables {
  final Float64List hammingWindow;
  final Uint16List bitReverse;
  final List<Float64List> stageCos;
  final List<Float64List> stageSin;
  final List<_SparseMelFilter> melFilters;

  _FbankDspTables._({
    required this.hammingWindow,
    required this.bitReverse,
    required this.stageCos,
    required this.stageSin,
    required this.melFilters,
  });

  static _FbankDspTables? _cached;

  static double _melScale(double freqHz) =>
      1127.0 * math.log(1.0 + freqHz / 700.0);

  static _FbankDspTables get instance {
    if (_cached != null) return _cached!;

    // 1. Symmetric Hamming window
    final hammingWindow = Float64List(fbankFrameLengthSamples);
    const denom = fbankFrameLengthSamples - 1;
    for (int n = 0; n < fbankFrameLengthSamples; n++) {
      hammingWindow[n] = 0.54 - 0.46 * math.cos((2.0 * math.pi * n) / denom);
    }

    // 2. Radix-2 DIT FFT tables for N = 512 (9 bits)
    const n = fbankFftSize;
    const bits = 9;
    final bitReverse = Uint16List(n);
    for (int i = 0; i < n; i++) {
      int x = i;
      int rev = 0;
      for (int b = 0; b < bits; b++) {
        rev = (rev << 1) | (x & 1);
        x >>= 1;
      }
      bitReverse[i] = rev;
    }

    final stageCos = <Float64List>[];
    final stageSin = <Float64List>[];
    for (int len = 2; len <= n; len <<= 1) {
      final half = len >> 1;
      final cosArr = Float64List(half);
      final sinArr = Float64List(half);
      final angleStep = (-2.0 * math.pi) / len;
      for (int k = 0; k < half; k++) {
        final angle = angleStep * k;
        cosArr[k] = math.cos(angle);
        sinArr[k] = math.sin(angle);
      }
      stageCos.add(cosArr);
      stageSin.add(sinArr);
    }

    // 3. Kaldi triangular Mel filterbank (bins 0..255)
    const numFftBins = fbankFftSize >> 1;
    const fftBinWidth = fbankSampleRate / fbankFftSize;
    final melLow = _melScale(_lowFreqHz);
    final melHigh = _melScale(_highFreqHz);
    final melDelta = (melHigh - melLow) / (fbankNumMels + 1);

    final fftMel = Float64List(numFftBins);
    for (int k = 0; k < numFftBins; k++) {
      fftMel[k] = _melScale(k * fftBinWidth);
    }

    final melFilters = List<_SparseMelFilter>.generate(fbankNumMels, (b) {
      final leftMel = melLow + b * melDelta;
      final centerMel = melLow + (b + 1) * melDelta;
      final rightMel = melLow + (b + 2) * melDelta;
      final upDenom = centerMel - leftMel;
      final downDenom = rightMel - centerMel;

      int startBin = numFftBins;
      int endBin = 0;
      final dense = Float64List(numFftBins);

      for (int k = 0; k < numFftBins; k++) {
        final m = fftMel[k];
        final upSlope = (m - leftMel) / upDenom;
        final downSlope = (rightMel - m) / downDenom;
        final w = math.max(0.0, math.min(upSlope, downSlope));
        if (w > 0.0) {
          dense[k] = w;
          if (k < startBin) startBin = k;
          if (k + 1 > endBin) endBin = k + 1;
        }
      }

      if (startBin >= endBin) {
        return _SparseMelFilter(0, 0, Float64List(0));
      }
      final slice = Float64List(endBin - startBin);
      for (int i = 0; i < slice.length; i++) {
        slice[i] = dense[startBin + i];
      }
      return _SparseMelFilter(startBin, endBin, slice);
    });

    return _cached = _FbankDspTables._(
      hammingWindow: hammingWindow,
      bitReverse: bitReverse,
      stageCos: stageCos,
      stageSin: stageSin,
      melFilters: melFilters,
    );
  }
}

void _fft512InPlace(
  Float64List re,
  Float64List im,
  _FbankDspTables tables,
) {
  const n = fbankFftSize;
  final bitRev = tables.bitReverse;

  for (int i = 0; i < n; i++) {
    final j = bitRev[i];
    if (i < j) {
      final tmpRe = re[i];
      re[i] = re[j];
      re[j] = tmpRe;
      final tmpIm = im[i];
      im[i] = im[j];
      im[j] = tmpIm;
    }
  }

  int stageIdx = 0;
  for (int len = 2; len <= n; len <<= 1) {
    final half = len >> 1;
    final cosArr = tables.stageCos[stageIdx];
    final sinArr = tables.stageSin[stageIdx];
    stageIdx++;

    for (int i = 0; i < n; i += len) {
      for (int j = 0; j < half; j++) {
        final idxA = i + j;
        final idxB = idxA + half;
        final wRe = cosArr[j];
        final wIm = sinArr[j];
        final bRe = re[idxB];
        final bIm = im[idxB];

        final tRe = wRe * bRe - wIm * bIm;
        final tIm = wRe * bIm + wIm * bRe;

        final aRe = re[idxA];
        final aIm = im[idxA];
        re[idxA] = aRe + tRe;
        im[idxA] = aIm + tIm;
        re[idxB] = aRe - tRe;
        im[idxB] = aIm - tIm;
      }
    }
  }
}

/// 计算 Kaldi 80-Mel Fbank -> LFR(7,6) -> CMVN 归一化特征（防 NaN/Inf 安全边界夹断）
SenseVoiceFrontendOutput extractSenseVoiceFrontendWithFbank(
  Float32List waveform16k,
  CmvnStats cmvn, {
  int startSample = 0,
  int? endSample,
}) {
  final actualEnd = math.min(waveform16k.length, endSample ?? waveform16k.length);
  final numSamples = actualEnd - startSample;
  if (numSamples < fbankFrameLengthSamples) {
    return SenseVoiceFrontendOutput(
      feats: Float32List(0),
      numFrames: 0,
      featDim: fbankLfrFeatDim,
      fbankData: Float32List(0),
      numFbankFrames: 0,
    );
  }

  final tables = _FbankDspTables.instance;
  final numFbankFrames =
      1 + (numSamples - fbankFrameLengthSamples) ~/ fbankFrameShiftSamples;
  final fbankOut = Float32List(numFbankFrames * fbankNumMels);

  final frameBuf = Float64List(fbankFrameLengthSamples);
  final fftRe = Float64List(fbankFftSize);
  final fftIm = Float64List(fbankFftSize);
  final powerSpec = Float64List(fbankFftSize >> 1);
  final hamming = tables.hammingWindow;
  final melFilters = tables.melFilters;

  for (int f = 0; f < numFbankFrames; f++) {
    final sOffset = startSample + f * fbankFrameShiftSamples;

    double sum = 0.0;
    for (int i = 0; i < fbankFrameLengthSamples; i++) {
      double raw = waveform16k[sOffset + i];
      if (!raw.isFinite) raw = 0.0;
      final v = raw * _upscaleFactor;
      frameBuf[i] = v;
      sum += v;
    }
    final mean = sum / fbankFrameLengthSamples;

    for (int i = 0; i < fbankFrameLengthSamples; i++) {
      frameBuf[i] -= mean;
    }

    for (int i = fbankFrameLengthSamples - 1; i >= 1; i--) {
      frameBuf[i] -= _preemphCoeff * frameBuf[i - 1];
    }
    frameBuf[0] -= _preemphCoeff * frameBuf[0];

    for (int i = 0; i < fbankFrameLengthSamples; i++) {
      fftRe[i] = frameBuf[i] * hamming[i];
    }
    fftRe.fillRange(fbankFrameLengthSamples, fbankFftSize, 0.0);
    fftIm.fillRange(0, fbankFftSize, 0.0);

    _fft512InPlace(fftRe, fftIm, tables);
    for (int k = 0; k < 256; k++) {
      final re = fftRe[k];
      final im = fftIm[k];
      powerSpec[k] = re * re + im * im;
    }

    final rowOffset = f * fbankNumMels;
    for (int b = 0; b < fbankNumMels; b++) {
      final filter = melFilters[b];
      final weights = filter.weights;
      final startBin = filter.startBin;
      final wLen = weights.length;
      double energy = 0.0;
      for (int j = 0; j < wLen; j++) {
        energy += powerSpec[startBin + j] * weights[j];
      }
      final safeEnergy =
          (energy.isFinite && energy > _float32Epsilon) ? energy : _float32Epsilon;
      fbankOut[rowOffset + b] = math.log(safeEnergy);
    }
  }

  // LFR (m=7, n=6) + CMVN 一步融合减少内存分配
  final outLfrFrames = (numFbankFrames + fbankLfrN - 1) ~/ fbankLfrN;
  const leftPad = (fbankLfrM - 1) ~/ 2;
  final feats = Float32List(outLfrFrames * fbankLfrFeatDim);
  final means = cmvn.means;
  final vars = cmvn.vars;

  for (int t = 0; t < outLfrFrames; t++) {
    final baseSrc = t * fbankLfrN - leftPad;
    final dstFrameOffset = t * fbankLfrFeatDim;
    for (int m = 0; m < fbankLfrM; m++) {
      int srcIdx = baseSrc + m;
      if (srcIdx < 0) {
        srcIdx = 0;
      } else if (srcIdx >= numFbankFrames) {
        srcIdx = numFbankFrames - 1;
      }
      final srcOffset = srcIdx * fbankNumMels;
      final dstOffset = dstFrameOffset + m * fbankNumMels;
      for (int d = 0; d < fbankNumMels; d++) {
        final col = m * fbankNumMels + d;
        final val = (fbankOut[srcOffset + d] + means[col]) * vars[col];
        feats[dstOffset + d] = val.isFinite ? val : 0.0;
      }
    }
  }

  return SenseVoiceFrontendOutput(
    feats: feats,
    numFrames: outLfrFrames,
    featDim: fbankLfrFeatDim,
    fbankData: fbankOut,
    numFbankFrames: numFbankFrames,
  );
}

double _clipRange(double v, double lo, double hi) {
  if (!v.isFinite) return 0.0;
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

double _log10(double x) => math.log(x) / _ln10;

/// 计算 4.0 Hz (stepSec = 0.25s) 的 8 维局部声学边界特征
void computeAcousticBoundaryFeaturesSlice({
  required Float32List wavBuffer,
  required int wavStartSample,
  required int wavEndSample,
  required Float32List fbankChunk,
  required int numFbankFrames,
  required double chunkStartSec,
  required double keepStartSec,
  required double keepEndSec,
  required Float32List outAcoustic,
  required Float32List outCounts,
  required int totalBins,
  double stepSec = 0.25,
  int binOffset = 0,
}) {
  final nSamples = wavEndSample - wavStartSample;
  if (totalBins <= 0 || nSamples <= 0) return;

  final bStart = math.max(binOffset, (keepStartSec / stepSec).floor());
  final bEnd = math.min(binOffset + totalBins, (keepEndSec / stepSec).ceil());
  final subLog = Float64List(10);
  final melMean = Float64List(fbankNumMels);

  for (int b = bStart; b < bEnd; b++) {
    final localIdx = b - binOffset;
    if (localIdx < 0 || localIdx >= totalBins) continue;
    final binT0 = b * stepSec;
    final binT1 = (b + 1) * stepSec;
    final binMid = 0.5 * (binT0 + binT1);
    if (binMid < keepStartSec - 1e-6 || binMid >= keepEndSec + 1e-6) {
      continue;
    }

    final s0 = math.max(0, ((binT0 - chunkStartSec) * fbankSampleRate).round());
    final s1 = math.min(
      nSamples,
      ((binT1 - chunkStartSec) * fbankSampleRate).round(),
    );
    final winLen = s1 - s0;
    if (winLen <= 0) continue;

    // 1. RMS energy & ZCR
    double sumSqAll = 0.0;
    int zcCount = 0;
    bool prevNonNeg = wavBuffer[wavStartSample + s0] >= 0.0;
    for (int i = s0; i < s1; i++) {
      final sample = wavBuffer[wavStartSample + i];
      sumSqAll += sample * sample;
      if (i > s0) {
        final curNonNeg = sample >= 0.0;
        if (curNonNeg != prevNonNeg) {
          zcCount++;
        }
        prevNonNeg = curNonNeg;
      }
    }
    final rmsAll = math.sqrt(sumSqAll / winLen);
    final ch0 = _clipRange((_log10(rmsAll + 1e-5) + 2.5) / 2.0, -2.0, 2.0);

    // 2. 10 sub-frames for silence fraction & syllabic log-RMS std
    const subN = 10;
    final subLen = math.max(1, winLen ~/ subN);
    int actualSubs = 0;
    int silentSubs = 0;
    double sumSubLog = 0.0;
    for (int k = 0; k < subN; k++) {
      final a = k * subLen;
      if (a >= winLen) break;
      final bIdx = k == subN - 1 ? winLen : math.min(winLen, a + subLen);
      double sSq = 0.0;
      for (int i = s0 + a; i < s0 + bIdx; i++) {
        final v = wavBuffer[wavStartSample + i];
        sSq += v * v;
      }
      final r = math.sqrt(sSq / math.max(1, bIdx - a));
      final lr = _log10(r + 1e-5);
      subLog[actualSubs] = lr;
      if (r < 0.008) silentSubs++;
      sumSubLog += lr;
      actualSubs++;
    }
    final ch1 = actualSubs > 0 ? silentSubs / actualSubs : 1.0;
    double ch2 = 0.0;
    if (actualSubs > 1) {
      final meanLog = sumSubLog / actualSubs;
      double varLog = 0.0;
      for (int k = 0; k < actualSubs; k++) {
        final d = subLog[k] - meanLog;
        varLog += d * d;
      }
      ch2 = _clipRange(math.sqrt(varLog / actualSubs), 0.0, 2.0);
    }
    final zcr = winLen >= 2 ? zcCount / (winLen - 1) : 0.0;
    final ch3 = _clipRange(zcr * 4.0, 0.0, 2.0);

    // 3. Raw 80-mel Kaldi Fbank cues inside [binT0, binT1)
    double ch4 = 0.0;
    double ch5 = 0.0;
    double ch6 = 0.0;
    double ch7 = 0.0;
    if (numFbankFrames > 0) {
      final relT0 = binT0 - chunkStartSec;
      final relT1 = binT1 - chunkStartSec;
      final f0 = math.max(
        0,
        ((relT0 - _fbankCenterOffsetSec - 1e-9) / _fbankShiftSec).ceil(),
      );
      final f1 = math.min(
        numFbankFrames,
        ((relT1 - _fbankCenterOffsetSec - 1e-9) / _fbankShiftSec).ceil(),
      );
      final nf = f1 - f0;
      if (nf > 0) {
        melMean.fillRange(0, fbankNumMels, 0.0);
        for (int f = f0; f < f1; f++) {
          final off = f * fbankNumMels;
          for (int m = 0; m < fbankNumMels; m++) {
            melMean[m] += fbankChunk[off + m];
          }
        }
        final invNf = 1.0 / nf;
        double overall = 0.0;
        double lowSum = 0.0;
        double highSum = 0.0;
        for (int m = 0; m < fbankNumMels; m++) {
          final v = melMean[m] * invNf;
          melMean[m] = v;
          overall += v;
          if (m < 20) lowSum += v;
          if (m >= 55) highSum += v;
        }
        overall /= fbankNumMels;
        ch4 = _clipRange((lowSum / 20.0 - overall) / 10.0, -2.0, 2.0);
        ch5 = _clipRange((highSum / 25.0 - overall) / 10.0, -2.0, 2.0);

        if (nf >= 2) {
          double fluxSum = 0.0;
          for (int f = f0 + 1; f < f1; f++) {
            final curOff = f * fbankNumMels;
            final prevOff = (f - 1) * fbankNumMels;
            double dSq = 0.0;
            for (int m = 0; m < fbankNumMels; m++) {
              final d = fbankChunk[curOff + m] - fbankChunk[prevOff + m];
              dSq += d * d;
            }
            fluxSum += math.sqrt(dSq);
          }
          ch6 = _clipRange(fluxSum / (nf - 1) / 30.0, 0.0, 2.5);
        }

        double melVar = 0.0;
        for (int m = 0; m < fbankNumMels; m++) {
          final d = melMean[m] - overall;
          melVar += d * d;
        }
        ch7 = _clipRange(math.sqrt(melVar / fbankNumMels) / 5.0, 0.0, 2.5);
      }
    }

    final dst = localIdx * acousticFeatDim;
    outAcoustic[dst] = ch0;
    outAcoustic[dst + 1] = ch1;
    outAcoustic[dst + 2] = ch2;
    outAcoustic[dst + 3] = ch3;
    outAcoustic[dst + 4] = ch4;
    outAcoustic[dst + 5] = ch5;
    outAcoustic[dst + 6] = ch6;
    outAcoustic[dst + 7] = ch7;
    outCounts[localIdx] = 1.0;
  }
}
