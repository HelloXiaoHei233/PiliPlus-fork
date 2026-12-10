import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken, CancelledException;
import 'package:PiliPlus/services/sponsor_block/sb_audio_fetcher.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/widgets.dart' show WidgetsBinding, WidgetsBindingObserver;
import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';
import 'package:get/get.dart';

class _DspChunkResult {
  final Float32List feats;
  final int numFrames;
  final double padStartSec;
  final double keepStartSec;
  final double keepEndSec;

  const _DspChunkResult({
    required this.feats,
    required this.numFrames,
    required this.padStartSec,
    required this.keepStartSec,
    required this.keepEndSec,
  });
}

class _DspBatchOutput {
  final int keepStartBin;
  final int keepEndBin;
  final Float32List localAcoustic;
  final Float32List localAcCounts;
  final List<_DspChunkResult> chunks;

  const _DspBatchOutput({
    required this.keepStartBin,
    required this.keepEndBin,
    required this.localAcoustic,
    required this.localAcCounts,
    required this.chunks,
  });
}

/// 在独立后台 Isolate 执行 PCM 读取 + Kaldi 80-Mel Fbank + LFR + CMVN + 8 维声学特征提取
Future<_DspBatchOutput> _runDspBatchInIsolate(
  String pcmPath,
  CmvnStats cmvn,
  double decodeStartSec,
  double keepStartSec,
  double keepEndSec,
) {
  return Isolate.run(() {
    final file = File(pcmPath);
    final rawBytes = file.readAsBytesSync();
    try {
      file.deleteSync();
    } catch (_) {}

    final numSamples = rawBytes.length ~/ 2;
    final bd = ByteData.sublistView(rawBytes);
    final wav = Float32List(numSamples);
    for (int i = 0; i < numSamples; i++) {
      wav[i] = bd.getInt16(i * 2, Endian.little) / 32768.0;
    }

    final decodedDurSec = numSamples / fbankSampleRate;
    final decodeEndSec = decodeStartSec + decodedDurSec;
    final effKeepStart = math.max(decodeStartSec, keepStartSec);
    final effKeepEnd = math.min(keepEndSec, decodeEndSec);

    final keepStartBin = math.max(0, (effKeepStart * sponsorV2Hz).floor());
    final keepEndBin = math.max(
      keepStartBin + 1,
      (effKeepEnd * sponsorV2Hz).ceil(),
    );
    final localLen = keepEndBin - keepStartBin;

    final localAcoustic = Float32List(localLen * acousticFeatDim);
    final localAcCounts = Float32List(localLen);

    final plans = buildOverlappingSubChunkPlan(
      totalSamples: numSamples,
      sampleRate: fbankSampleRate,
      decodeStartSec: decodeStartSec,
      keepStartSec: effKeepStart,
      keepEndSec: effKeepEnd,
    );

    final chunks = <_DspChunkResult>[];
    for (final chunk in plans) {
      final fe = extractSenseVoiceFrontendWithFbank(
        wav,
        cmvn,
        startSample: chunk.padStartSample,
        endSample: chunk.padEndSample,
      );
      if (fe.numFrames <= 0) continue;

      computeAcousticBoundaryFeaturesSlice(
        wavBuffer: wav,
        wavStartSample: chunk.padStartSample,
        wavEndSample: chunk.padEndSample,
        fbankChunk: fe.fbankData,
        numFbankFrames: fe.numFbankFrames,
        chunkStartSec: chunk.padStartSec,
        keepStartSec: chunk.keepStartSec,
        keepEndSec: chunk.keepEndSec,
        outAcoustic: localAcoustic,
        outCounts: localAcCounts,
        totalBins: localLen,
        stepSec: sponsorV2StepSec,
        binOffset: keepStartBin,
      );

      chunks.add(
        _DspChunkResult(
          feats: fe.feats,
          numFrames: fe.numFrames,
          padStartSec: chunk.padStartSec,
          keepStartSec: chunk.keepStartSec,
          keepEndSec: chunk.keepEndSec,
        ),
      );
    }

    return _DspBatchOutput(
      keepStartBin: keepStartBin,
      keepEndBin: keepEndBin,
      localAcoustic: localAcoustic,
      localAcCounts: localAcCounts,
      chunks: chunks,
    );
  });
}

class _VideoFeatureGrid {
  final int totalBins;
  final Float32List feats4Hz;
  final Float32List acoustic4Hz;
  final Uint8List filledMask4Hz;

  _VideoFeatureGrid(this.totalBins)
    : feats4Hz = Float32List(totalBins * senseVoiceHiddenDim),
      acoustic4Hz = Float32List(totalBins * acousticFeatDim),
      filledMask4Hz = Uint8List(totalBins);
}

/// 端侧 AI 空降推理引擎
/// - 惰性按需加载（命中本地库时不启动模型，0 内存占用）
/// - 空闲 3 分钟 TTL 或收到系统内存压力信号时自动销毁 Session 归零内存
/// - 线程限制、占空比冷却节流、超前窗口休眠、低电量保护、看门狗超时与连续异常熔断隔离
class SbAiEngine with WidgetsBindingObserver {
  SbAiEngine._() {
    WidgetsBinding.instance.addObserver(this);
  }
  static final SbAiEngine instance = SbAiEngine._();

  static const Duration _idleUnloadTtl = Duration(minutes: 3);
  static const Duration _ortWatchdogTimeout = Duration(seconds: 20);
  static const double _maxWindowSec = 1200.0; // 单次 Head 推理最大 20 分钟窗口
  static const double _maxSupportedVideoSec = 4 * 3600.0; // >4h 超长录播保护

  final Rx<SbEngineStatus> status = const SbEngineStatus().obs;

  final OnnxRuntime _ort = OnnxRuntime();
  final Battery _battery = Battery();

  OrtSession? _encoderSession;
  OrtSession? _headSession;
  CmvnStats? _cmvn;
  SbModelTier? _loadedTier;
  int? _loadedThreads;
  bool _headHasAcoustic = true;
  Future<void>? _loadingFuture;
  Timer? _idleTimer;

  CancelToken? _activeJobCancel;
  int _jobGeneration = 0;
  final Map<String, int> _crashCountsByMedia = <String, int>{};

  bool get isModelLoaded => _encoderSession != null && _headSession != null;

  @override
  void didHaveMemoryPressure() {
    // 收到 Android 系统内存紧张回调时，若当前无活跃扫描立即卸载模型释放内存
    if (_activeJobCancel == null || _activeJobCancel!.isCancelled) {
      unawaited(unloadModels());
    }
  }

  void cancelActiveScan() {
    _jobGeneration++;
    _activeJobCancel?.cancel();
    _activeJobCancel = null;
    _armIdleUnloadTimer();
  }

  void _armIdleUnloadTimer() {
    _idleTimer?.cancel();
    if (!isModelLoaded) return;
    _idleTimer = Timer(_idleUnloadTtl, () {
      if (_activeJobCancel == null || _activeJobCancel!.isCancelled) {
        unawaited(unloadModels());
      }
    });
  }

  Future<void> unloadModels() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    final enc = _encoderSession;
    final head = _headSession;
    _encoderSession = null;
    _headSession = null;
    _cmvn = null;
    _loadedTier = null;
    _loadedThreads = null;
    try {
      await enc?.close();
    } catch (_) {}
    try {
      await head?.close();
    } catch (_) {}
    if (status.value.phase != SbEnginePhase.scanning) {
      status.value = status.value.copyWith(
        phase: SbEnginePhase.idle,
        detail: '模型已空闲释放（0 内存占用）',
      );
    }
  }

  Future<void> _ensureModelsLoaded(SbThrottleMode throttle) async {
    _idleTimer?.cancel();
    final paths = await SbModelManager.instance.resolveActiveModelPaths();
    if (_encoderSession != null &&
        _headSession != null &&
        _cmvn != null &&
        _loadedTier == paths.tier &&
        _loadedThreads == throttle.intraThreads) {
      return;
    }

    if (_loadingFuture != null) {
      await _loadingFuture;
      if (_encoderSession != null && _headSession != null && _cmvn != null) {
        return;
      }
    }

    final completer = Completer<void>();
    _loadingFuture = completer.future;
    try {
      await unloadModels();
      status.value = status.value.copyWith(
        phase: SbEnginePhase.loadingModel,
        activeTier: paths.tier,
        detail: '正在加载 ${paths.tier.title}...',
      );

      final cmvnJson = jsonDecode(await File(paths.cmvnPath).readAsString());
      final cmvn = CmvnStats.fromJson(cmvnJson);

      final opts = OrtSessionOptions(
        intraOpNumThreads: throttle.intraThreads,
        interOpNumThreads: 1,
        useArena: true,
        providers: const [OrtProvider.CPU],
      );

      final enc = await _ort
          .createSession(paths.encoderPath, options: opts)
          .timeout(_ortWatchdogTimeout);
      final head = await _ort
          .createSession(paths.headPath, options: opts)
          .timeout(_ortWatchdogTimeout);

      // 校验 Head 输入输出张量契约，防止损坏或错误模型导致后续原生崩溃
      if (!head.inputNames.contains('feats') ||
          !head.inputNames.contains('pos_feats') ||
          !head.inputNames.contains('mask') ||
          !head.outputNames.contains('frame_probs')) {
        await enc.close();
        await head.close();
        throw const FormatException('ONNX Head 张量签名校验未通过');
      }

      _cmvn = cmvn;
      _encoderSession = enc;
      _headSession = head;
      _headHasAcoustic = head.inputNames.contains('acoustic_feats');
      _loadedTier = paths.tier;
      _loadedThreads = throttle.intraThreads;
      completer.complete();
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      _loadingFuture = null;
    }
  }

  Future<bool> _shouldPauseForLowBattery() async {
    if (!Pref.sbBatteryProtect) return false;
    try {
      final level = await _battery.batteryLevel;
      if (level >= 20) return false;
      final state = await _battery.batteryState;
      return state != BatteryState.charging && state != BatteryState.full;
    } catch (_) {
      return false;
    }
  }

  /// 对未命中本地库的 UGC 点播视频启动流式端侧 AI 分析（绝不用于直播流）
  Future<void> startStreamingAnalysis({
    required String bvid,
    required int cid,
    required int durationMs,
    required AudioItem audioItem,
    required String resolvedAudioUrl,
    required int Function() getPlayheadMs,
    required bool Function() isPlayerDisposed,
    required void Function(List<SegmentItemModel> segments, bool isFinal)
    onSegmentsUpdated,
    bool forceRescan = false,
  }) async {
    cancelActiveScan();

    if (!Pref.sbEnableAi && !forceRescan) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.disabled,
        bvid: bvid,
        cid: cid,
        detail: '端侧 AI 自动识别已关闭',
      );
      return;
    }

    final totalDurationSec = durationMs / 1000.0;
    if (totalDurationSec <= 8.0) return;

    final mediaKey = '${bvid}_$cid';
    if (!forceRescan && (_crashCountsByMedia[mediaKey] ?? 0) >= 2) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.circuitBroken,
        bvid: bvid,
        cid: cid,
        totalSec: totalDurationSec,
        detail: '该视频连续推理异常，已自动熔断降级',
      );
      return;
    }
    if (forceRescan) {
      _crashCountsByMedia.remove(mediaKey);
    }

    if (!forceRescan && await _shouldPauseForLowBattery()) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.paused,
        bvid: bvid,
        cid: cid,
        totalSec: totalDurationSec,
        detail: '电量低于 20% 且未充电，已暂停端侧 AI',
      );
      return;
    }

    final gen = ++_jobGeneration;
    final cancel = _activeJobCancel = CancelToken();
    final fetcher = SbAudioStreamFetcher(
      audioItem: audioItem,
      resolvedAudioUrl: resolvedAudioUrl,
      cancelToken: cancel,
    );

    try {
      final throttle = SbThrottleMode.fromCode(Pref.sbThrottleMode);
      await _ensureModelsLoaded(throttle);
      if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
        return;
      }

      status.value = SbEngineStatus(
        phase: SbEnginePhase.scanning,
        bvid: bvid,
        cid: cid,
        scannedSec: 0,
        totalSec: totalDurationSec,
        activeTier: _loadedTier ?? SbModelTier.liteV13,
        detail: '正在读取音轨 sidx 分片索引...',
      );

      final plans = await fetcher.preparePlans(
        batchDurationSec: 60.0,
        overlapFragments: 1,
      );
      if (plans.isEmpty || cancel.isCancelled || gen != _jobGeneration) {
        status.value = status.value.copyWith(
          phase: SbEnginePhase.error,
          detail: '音轨不含可用 DASH 分段索引',
        );
        return;
      }

      final effectiveTotalSec = math.min(
        _maxSupportedVideoSec,
        math.max(totalDurationSec, plans.last.keepEndSec),
      );
      final totalBins = math.max(
        sponsorV2Hz,
        (effectiveTotalSec * sponsorV2Hz).ceil() + 8,
      );
      final grid = _VideoFeatureGrid(totalBins);

      final completedPlanIndices = <int>{};
      var stabilizedSegments = <SbPredictedSegment>[];
      double totalScannedSec = 0.0;
      final sessionTag = '${bvid}_${cid}_$gen';

      while (completedPlanIndices.length < plans.length) {
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
          return;
        }

        final playheadSec = (getPlayheadMs() / 1000.0).clamp(
          0.0,
          effectiveTotalSec,
        );

        // 选择距离当前播放指针最近且尚未扫描的下一个 60s 窗口（支持用户中途拖动进度条优先扫新位置）
        SbAudioSlicePlan? nextPlan;
        for (final p in plans) {
          if (completedPlanIndices.contains(p.index)) continue;
          if (p.keepStartSec >= _maxSupportedVideoSec) {
            completedPlanIndices.add(p.index);
            continue;
          }
          if (p.keepEndSec >= playheadSec - 2.0) {
            nextPlan = p;
            break;
          }
        }
        nextPlan ??= plans
            .where((p) => !completedPlanIndices.contains(p.index))
            .firstOrNull;
        if (nextPlan == null) break;

        // 超前窗口休眠检查（Lookahead Hold）：已连续超前缓冲足够长时暂停推理降功耗
        final lookaheadMin = Pref.sbLookaheadMinutes;
        if (lookaheadMin > 0 && !forceRescan) {
          final targetLeadSec = math.max(180.0, lookaheadMin * 60.0);
          final leadAhead = _computeLeadAheadSec(
            grid.filledMask4Hz,
            playheadSec,
          );
          if (leadAhead >= targetLeadSec &&
              nextPlan.keepStartSec > playheadSec + targetLeadSec) {
            status.value = status.value.copyWith(
              phase: SbEnginePhase.paused,
              scannedSec: totalScannedSec,
              detail:
                  '已超前扫描 ${(leadAhead / 60).toStringAsFixed(1)} 分钟，待命省电中',
            );
            await _interruptibleSleep(const Duration(seconds: 3), cancel);
            continue;
          }
        }

        status.value = status.value.copyWith(
          phase: SbEnginePhase.scanning,
          scannedSec: totalScannedSec,
          detail:
              '正在分析 ${_fmtTime(nextPlan.keepStartSec)} - ${_fmtTime(math.min(effectiveTotalSec, nextPlan.keepEndSec))}',
        );

        final decoded = await fetcher.fetchAndDecodeSliceToPcmFile(
          nextPlan,
          sessionTag,
        );
        if (cancel.isCancelled || gen != _jobGeneration) return;

        completedPlanIndices.add(nextPlan.index);
        if (decoded == null || decoded.numSamples < fbankFrameLengthSamples) {
          continue;
        }

        // 后台 Isolate 提取 Fbank + 声学特征
        final dspOut = await _runDspBatchInIsolate(
          decoded.pcmPath,
          _cmvn!,
          decoded.decodeStartSec,
          nextPlan.keepStartSec,
          math.min(effectiveTotalSec, nextPlan.keepEndSec),
        );
        if (cancel.isCancelled || gen != _jobGeneration) return;

        final localLen = dspOut.keepEndBin - dspOut.keepStartBin;
        if (localLen <= 0 || dspOut.chunks.isEmpty) continue;

        final localFeats = Float32List(localLen * senseVoiceHiddenDim);
        final localFeatCounts = Float32List(localLen);

        // 逐个 30s 子块送入 SenseVoice Encoder ONNX + 占空比冷却节流
        for (int cIdx = 0; cIdx < dspOut.chunks.length; cIdx++) {
          if (cancel.isCancelled || gen != _jobGeneration) return;
          final chunk = dspOut.chunks[cIdx];
          final sw = Stopwatch()..start();

          final encRes = await _runEncoderChunk(chunk.feats, chunk.numFrames);
          sw.stop();

          accumulateEncoderOutputToGrid(
            encoderOut: encRes.encoderOut,
            numLfrFrames: encRes.outFrames,
            hiddenDim: encRes.hiddenDim,
            padStartSec: chunk.padStartSec,
            keepStartSec: chunk.keepStartSec,
            keepEndSec: chunk.keepEndSec,
            outAccum: localFeats,
            outCounts: localFeatCounts,
            totalBins: localLen,
            stepSec: sponsorV2StepSec,
            binOffset: dspOut.keepStartBin,
          );

          // 占空比与目标速率节流冷却
          final leadAhead = _computeLeadAheadSec(
            grid.filledMask4Hz,
            (getPlayheadMs() / 1000.0),
          );
          final cooldownMs = _computeCooldownMs(
            chunkSec: chunk.keepEndSec - chunk.keepStartSec,
            elapsedMs: sw.elapsedMilliseconds,
            throttle: throttle,
            isCatchUp: leadAhead < 120.0,
          );
          if (cooldownMs > 0 && !cancel.isCancelled) {
            await _interruptibleSleep(Duration(milliseconds: cooldownMs), cancel);
          }
        }

        for (int i = 0; i < localLen; i++) {
          final c = localFeatCounts[i];
          if (c > 0) {
            final inv = 1.0 / c;
            final base = i * senseVoiceHiddenDim;
            for (int d = 0; d < senseVoiceHiddenDim; d++) {
              localFeats[base + d] *= inv;
            }
          }
        }
        forwardBackwardFillRows(
          localFeats,
          localFeatCounts,
          localLen,
          senseVoiceHiddenDim,
        );
        forwardBackwardFillRows(
          dspOut.localAcoustic,
          dspOut.localAcCounts,
          localLen,
          acousticFeatDim,
        );

        final maxCopyBins = math.min(
          localLen,
          grid.totalBins - dspOut.keepStartBin,
        );
        if (maxCopyBins > 0) {
          grid.feats4Hz.setRange(
            dspOut.keepStartBin * senseVoiceHiddenDim,
            (dspOut.keepStartBin + maxCopyBins) * senseVoiceHiddenDim,
            localFeats,
          );
          grid.acoustic4Hz.setRange(
            dspOut.keepStartBin * acousticFeatDim,
            (dspOut.keepStartBin + maxCopyBins) * acousticFeatDim,
            dspOut.localAcoustic,
          );
          grid.filledMask4Hz.fillRange(
            dspOut.keepStartBin,
            dspOut.keepStartBin + maxCopyBins,
            1,
          );
        }

        int filledBins = 0;
        for (int b = 0; b < grid.totalBins; b++) {
          if (grid.filledMask4Hz[b] != 0) filledBins++;
        }
        totalScannedSec = math.min(
          effectiveTotalSec,
          filledBins * sponsorV2StepSec,
        );

        final isFinalPass = completedPlanIndices.length >= plans.length;
        // 找到包含刚扫完区间的连续特征孤岛，运行轻量 Head 定位头实时刷新进度条彩条
        final (islandB0, islandB1) = _findContiguousIsland(
          grid.filledMask4Hz,
          dspOut.keepStartBin,
          math.min(grid.totalBins, dspOut.keepStartBin + maxCopyBins),
        );
        final islandStartSec = islandB0 * sponsorV2StepSec;
        final islandEndSec = islandB1 * sponsorV2StepSec;

        if (isFinalPass || (islandEndSec - islandStartSec) >= 110.0) {
          final incoming = await _predictHeadOnIsland(
            grid: grid,
            b0: islandB0,
            b1: islandB1,
            totalDurationSec: effectiveTotalSec,
          );
          if (cancel.isCancelled || gen != _jobGeneration) return;

          stabilizedSegments = stabilizeStreamingSegments(
            existing: stabilizedSegments,
            incoming: incoming,
            islandStart: islandStartSec,
            islandEnd: islandEndSec,
            totalDuration: effectiveTotalSec,
            isFinalPass: isFinalPass,
          );

          final shouldAutoSave = Pref.sbAutoSaveHit && isFinalPass;
          final itemModels = await SbDatabase.instance.saveAiSegments(
            bvid: bvid,
            cid: cid,
            durationMs: durationMs,
            segments: stabilizedSegments,
            persistToDb: shouldAutoSave && stabilizedSegments.isNotEmpty,
          );
          if (!isPlayerDisposed() && gen == _jobGeneration) {
            onSegmentsUpdated(itemModels, isFinalPass);
          }
        }
      }

      await SbDatabase.instance.recordAiScannedVideo();
      _crashCountsByMedia.remove(mediaKey);
      status.value = status.value.copyWith(
        phase: SbEnginePhase.completed,
        scannedSec: effectiveTotalSec,
        totalSec: effectiveTotalSec,
        detail: stabilizedSegments.isEmpty
            ? '扫描完成：未检出恰饭广告'
            : '扫描完成：检出 ${stabilizedSegments.length} 段标记${Pref.sbAutoSaveHit ? "（已自动落库）" : ""}',
      );
    } on CancelledException {
      // 正常切视频取消
    } catch (e, st) {
      if (cancel.isCancelled || gen != _jobGeneration) return;
      final fails = (_crashCountsByMedia[mediaKey] ?? 0) + 1;
      _crashCountsByMedia[mediaKey] = fails;
      if (kDebugMode) {
        debugPrint('SbAiEngine error (attempt $fails) on $mediaKey: $e\n$st');
      }
      // 异常静默重置 Session，防止脏状态残留导致后续崩溃
      await unloadModels();
      status.value = SbEngineStatus(
        phase: fails >= 2 ? SbEnginePhase.circuitBroken : SbEnginePhase.error,
        bvid: bvid,
        cid: cid,
        totalSec: totalDurationSec,
        detail: fails >= 2 ? '模型连续异常已熔断隔离：$e' : '端侧推理异常已静默重置：$e',
      );
    } finally {
      fetcher.dispose();
      if (_activeJobCancel == cancel) {
        _activeJobCancel = null;
      }
      _armIdleUnloadTimer();
    }
  }

  Future<({Float32List encoderOut, int outFrames, int hiddenDim})>
  _runEncoderChunk(Float32List feats, int numFrames) async {
    // 严格输入边界夹断（单块上限锁死在 620 LFR 帧以内，防止畸形超长输入 OOM）
    final clampedFrames = math.min(numFrames, 620);
    final speechSlice = clampedFrames == numFrames
        ? feats
        : Float32List.sublistView(feats, 0, clampedFrames * fbankLfrFeatDim);

    OrtValue? speechTensor;
    OrtValue? lenTensor;
    Map<String, OrtValue>? outputs;
    try {
      speechTensor = await OrtValue.fromList(speechSlice, [
        1,
        clampedFrames,
        fbankLfrFeatDim,
      ]);
      lenTensor = await OrtValue.fromList(
        Int32List.fromList([clampedFrames]),
        [1],
      );
      outputs = await _encoderSession!
          .run({'speech': speechTensor, 'speech_lengths': lenTensor})
          .timeout(_ortWatchdogTimeout);

      final encVal =
          outputs['encoder_out'] ?? outputs[_encoderSession!.outputNames.first];
      if (encVal == null) {
        throw StateError('Audio encoder returned empty output');
      }
      final flat = await encVal.asFlattenedList();
      final outFloats = _toFloat32List(flat);
      final shape = encVal.shape;
      final outFrames = shape.length >= 2 ? shape[1] : clampedFrames;
      final hiddenDim = shape.length >= 3 ? shape[2] : senseVoiceHiddenDim;
      return (
        encoderOut: outFloats,
        outFrames: outFrames,
        hiddenDim: hiddenDim,
      );
    } finally {
      await _safeDispose(speechTensor);
      await _safeDispose(lenTensor);
      if (outputs != null) {
        for (final v in outputs.values) {
          await _safeDispose(v);
        }
      }
    }
  }

  Future<List<SbPredictedSegment>> _predictHeadOnIsland({
    required _VideoFeatureGrid grid,
    required int b0,
    required int b1,
    required double totalDurationSec,
  }) async {
    int startBin = b0;
    int endBin = b1;
    while (startBin < endBin && grid.filledMask4Hz[startBin] == 0) {
      startBin++;
    }
    while (endBin > startBin && grid.filledMask4Hz[endBin - 1] == 0) {
      endBin--;
    }
    final numSteps = endBin - startBin;
    if (numSteps <= 4) return const [];

    final sliceFeats = Float32List.fromList(
      Float32List.sublistView(
        grid.feats4Hz,
        startBin * senseVoiceHiddenDim,
        endBin * senseVoiceHiddenDim,
      ),
    );
    final sliceAcoustic = Float32List.fromList(
      Float32List.sublistView(
        grid.acoustic4Hz,
        startBin * acousticFeatDim,
        endBin * acousticFeatDim,
      ),
    );

    final mask = Float32List(numSteps);
    bool hasGap = false;
    for (int i = 0; i < numSteps; i++) {
      final v = grid.filledMask4Hz[startBin + i].toDouble();
      mask[i] = v;
      if (v == 0) hasGap = true;
    }
    if (hasGap) {
      final maskCopy = Float32List.fromList(mask);
      forwardBackwardFillRows(sliceFeats, mask, numSteps, senseVoiceHiddenDim);
      forwardBackwardFillRows(
        sliceAcoustic,
        maskCopy,
        numSteps,
        acousticFeatDim,
      );
    }

    final offsetSec = startBin * sponsorV2StepSec;
    final headOut = await _runSlidingWindowHead(
      feats: sliceFeats,
      acoustic: _headHasAcoustic ? sliceAcoustic : null,
      numSteps: numSteps,
      offsetSec: offsetSec,
      totalDurationSec: totalDurationSec,
    );

    return decodeSegmentsFromProbs(
      frameProbs: headOut.frameProbs,
      numSteps: numSteps,
      boundaryProbs: headOut.boundaryProbs,
      offsetPreds: headOut.offsetPreds,
      videoProbs: headOut.videoProbs,
      offsetSec: offsetSec,
      totalDuration: totalDurationSec,
      stepSec: sponsorV2StepSec,
      sponsorThreshold: Pref.sbSponsorThreshold,
      otherThreshold: Pref.sbOtherThreshold,
    );
  }

  Future<
    ({
      Float32List frameProbs,
      Float32List? boundaryProbs,
      Float32List? offsetPreds,
      Float32List? videoProbs,
    })
  >
  _runSlidingWindowHead({
    required Float32List feats,
    required Float32List? acoustic,
    required int numSteps,
    required double offsetSec,
    required double totalDurationSec,
  }) async {
    final maxWinSteps = (_maxWindowSec / sponsorV2StepSec).round();
    if (numSteps <= maxWinSteps) {
      return _runSingleHeadWindow(
        feats: feats,
        acoustic: acoustic,
        numSteps: numSteps,
        offsetSec: offsetSec,
        totalDurationSec: totalDurationSec,
      );
    }

    final strideSteps = math.max(1, (maxWinSteps * 0.75).round());
    final starts = <int>[];
    int cur = 0;
    while (cur < numSteps) {
      if (cur + maxWinSteps >= numSteps) {
        starts.add(math.max(0, numSteps - maxWinSteps));
        break;
      }
      starts.add(cur);
      cur += strideSteps;
    }

    final numClasses = modelCategories.length;
    final fpAcc = Float32List(numSteps * numClasses);
    final bpAcc = Float32List(numSteps * numClasses * 2);
    final offAcc = Float32List(numSteps * numClasses * 2);
    final wAcc = Float32List(numSteps);
    final vpMax = Float32List(numClasses);
    bool sawBoundary = false;
    bool sawOffset = false;
    bool sawVideo = false;
    final fade = math.max(1, (maxWinSteps - strideSteps) ~/ 2);

    for (int wIdx = 0; wIdx < starts.length; wIdx++) {
      final s0 = starts[wIdx];
      final s1 = math.min(numSteps, s0 + maxWinSteps);
      final wLen = s1 - s0;

      final subFeats = Float32List.sublistView(
        feats,
        s0 * senseVoiceHiddenDim,
        s1 * senseVoiceHiddenDim,
      );
      final subAc = acoustic != null
          ? Float32List.sublistView(
              acoustic,
              s0 * acousticFeatDim,
              s1 * acousticFeatDim,
            )
          : null;

      final out = await _runSingleHeadWindow(
        feats: subFeats,
        acoustic: subAc,
        numSteps: wLen,
        offsetSec: offsetSec + s0 * sponsorV2StepSec,
        totalDurationSec: totalDurationSec,
      );

      if (out.boundaryProbs != null) sawBoundary = true;
      if (out.offsetPreds != null) sawOffset = true;
      if (out.videoProbs != null) {
        sawVideo = true;
        for (int c = 0; c < numClasses; c++) {
          if (out.videoProbs![c] > vpMax[c]) vpMax[c] = out.videoProbs![c];
        }
      }

      for (int i = 0; i < wLen; i++) {
        double w = 1.0;
        if (wIdx > 0 && i < fade) {
          w = 0.05 + (0.95 * i) / math.max(1, fade - 1);
        } else if (wIdx < starts.length - 1 && i >= wLen - fade) {
          final tailPos = wLen - 1 - i;
          w = 0.05 + (0.95 * tailPos) / math.max(1, fade - 1);
        }
        final gIdx = s0 + i;
        wAcc[gIdx] += w;
        final dstC = gIdx * numClasses;
        final srcC = i * numClasses;
        for (int c = 0; c < numClasses; c++) {
          fpAcc[dstC + c] += out.frameProbs[srcC + c] * w;
        }
        if (out.boundaryProbs != null) {
          final dstB = dstC * 2;
          final srcB = srcC * 2;
          for (int k = 0; k < numClasses * 2; k++) {
            bpAcc[dstB + k] += out.boundaryProbs![srcB + k] * w;
          }
        }
        if (out.offsetPreds != null) {
          final dstO = dstC * 2;
          final srcO = srcC * 2;
          for (int k = 0; k < numClasses * 2; k++) {
            offAcc[dstO + k] += out.offsetPreds![srcO + k] * w;
          }
        }
      }
    }

    for (int i = 0; i < numSteps; i++) {
      final invW = 1.0 / math.max(wAcc[i], 1e-6);
      final baseC = i * numClasses;
      for (int c = 0; c < numClasses; c++) {
        fpAcc[baseC + c] *= invW;
      }
      if (sawBoundary) {
        final baseB = baseC * 2;
        for (int k = 0; k < numClasses * 2; k++) {
          bpAcc[baseB + k] *= invW;
        }
      }
      if (sawOffset) {
        final baseO = baseC * 2;
        for (int k = 0; k < numClasses * 2; k++) {
          offAcc[baseO + k] *= invW;
        }
      }
    }

    return (
      frameProbs: fpAcc,
      boundaryProbs: sawBoundary ? bpAcc : null,
      offsetPreds: sawOffset ? offAcc : null,
      videoProbs: sawVideo ? vpMax : null,
    );
  }

  Future<
    ({
      Float32List frameProbs,
      Float32List? boundaryProbs,
      Float32List? offsetPreds,
      Float32List? videoProbs,
    })
  >
  _runSingleHeadWindow({
    required Float32List feats,
    required Float32List? acoustic,
    required int numSteps,
    required double offsetSec,
    required double totalDurationSec,
  }) async {
    final posFeats = buildPositionFeatures(
      numSteps: numSteps,
      offsetSec: offsetSec,
      totalDuration: totalDurationSec,
      stepSec: sponsorV2StepSec,
    );
    final mask = Float32List(numSteps)..fillRange(0, numSteps, 1.0);

    OrtValue? featsTensor;
    OrtValue? posTensor;
    OrtValue? maskTensor;
    OrtValue? acTensor;
    Map<String, OrtValue>? outputs;
    try {
      featsTensor = await OrtValue.fromList(feats, [
        1,
        numSteps,
        senseVoiceHiddenDim,
      ]);
      posTensor = await OrtValue.fromList(posFeats, [1, numSteps, posFeatDim]);
      maskTensor = await OrtValue.fromList(mask, [1, numSteps]);
      final feeds = <String, OrtValue>{
        'feats': featsTensor,
        'pos_feats': posTensor,
        'mask': maskTensor,
      };
      if (acoustic != null && _headHasAcoustic) {
        acTensor = await OrtValue.fromList(acoustic, [
          1,
          numSteps,
          acousticFeatDim,
        ]);
        feeds['acoustic_feats'] = acTensor;
      }

      outputs = await _headSession!.run(feeds).timeout(_ortWatchdogTimeout);
      final frameVal = outputs['frame_probs'];
      if (frameVal == null) {
        throw StateError('Head returned no frame_probs');
      }
      final fp = _toFloat32List(await frameVal.asFlattenedList());
      final bpVal = outputs['boundary_probs'];
      final offVal = outputs['offset_preds'];
      final vpVal = outputs['video_probs'];
      return (
        frameProbs: fp,
        boundaryProbs: bpVal != null
            ? _toFloat32List(await bpVal.asFlattenedList())
            : null,
        offsetPreds: offVal != null
            ? _toFloat32List(await offVal.asFlattenedList())
            : null,
        videoProbs: vpVal != null
            ? _toFloat32List(await vpVal.asFlattenedList())
            : null,
      );
    } finally {
      await _safeDispose(featsTensor);
      await _safeDispose(posTensor);
      await _safeDispose(maskTensor);
      await _safeDispose(acTensor);
      if (outputs != null) {
        for (final v in outputs.values) {
          await _safeDispose(v);
        }
      }
    }
  }

  static Float32List _toFloat32List(List<dynamic> list) {
    if (list is Float32List) return list;
    final out = Float32List(list.length);
    for (int i = 0; i < list.length; i++) {
      final v = (list[i] as num).toDouble();
      out[i] = v.isFinite ? v : 0.0;
    }
    return out;
  }

  static Future<void> _safeDispose(OrtValue? val) async {
    if (val == null) return;
    try {
      await val.dispose();
    } catch (_) {}
  }

  static (int, int) _findContiguousIsland(
    Uint8List mask,
    int seedStart,
    int seedEnd,
  ) {
    const maxGapBins = 8; // 容忍 2 秒内微小分片缝隙
    int b0 = math.max(0, seedStart);
    while (b0 > 0) {
      int gap = 0;
      while (b0 - 1 - gap >= 0 &&
          mask[b0 - 1 - gap] == 0 &&
          gap <= maxGapBins) {
        gap++;
      }
      if (gap <= maxGapBins && b0 - 1 - gap >= 0 && mask[b0 - 1 - gap] != 0) {
        b0 = b0 - 1 - gap;
      } else {
        break;
      }
    }

    int b1 = math.min(mask.length, seedEnd);
    while (b1 < mask.length) {
      int gap = 0;
      while (b1 + gap < mask.length &&
          mask[b1 + gap] == 0 &&
          gap <= maxGapBins) {
        gap++;
      }
      if (gap <= maxGapBins && b1 + gap < mask.length && mask[b1 + gap] != 0) {
        b1 = b1 + gap + 1;
      } else {
        break;
      }
    }
    return (b0, b1);
  }

  static double _computeLeadAheadSec(Uint8List mask, double playheadSec) {
    final curBin = (playheadSec * sponsorV2Hz).floor().clamp(0, mask.length);
    if (curBin >= mask.length || mask[curBin] == 0) return 0.0;
    final (_, b1) = _findContiguousIsland(
      mask,
      curBin,
      math.min(mask.length, curBin + 1),
    );
    return math.max(0.0, b1 * sponsorV2StepSec - playheadSec);
  }

  static int _computeCooldownMs({
    required double chunkSec,
    required int elapsedMs,
    required SbThrottleMode throttle,
    required bool isCatchUp,
  }) {
    if (throttle == SbThrottleMode.full) return 0;
    final paceMs = throttle.targetSpeed > 0
        ? (chunkSec / throttle.targetSpeed) * 1000.0 - elapsedMs
        : 0.0;
    final dutyMs = throttle.maxDutyCycle < 1.0
        ? elapsedMs * (1.0 / throttle.maxDutyCycle - 1.0)
        : 0.0;
    double sleepMs = math.max(0.0, math.max(paceMs, dutyMs));
    if (isCatchUp) {
      sleepMs = math.min(sleepMs, 1000.0);
    }
    return math.min(sleepMs.round(), 12000);
  }

  static Future<void> _interruptibleSleep(
    Duration duration,
    CancelToken cancel,
  ) async {
    if (cancel.isCancelled || duration <= Duration.zero) return;
    await Future.any<void>([
      Future<void>.delayed(duration),
      cancel.whenCancelled,
    ]).catchError((_) {});
  }

  static String _fmtTime(double sec) {
    final s = sec.round();
    final m = s ~/ 60;
    final rem = s % 60;
    return '${m.toString().padLeft(2, '0')}:${rem.toString().padLeft(2, '0')}';
  }
}
