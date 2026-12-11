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
import 'package:PiliPlus/services/sponsor_block/sb_isolated_ort.dart';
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
  int baseBin;
  final int totalBins;
  final Float32List feats4Hz;
  final Float32List acoustic4Hz;
  final Uint8List filledMask4Hz;

  _VideoFeatureGrid({required this.baseBin, required this.totalBins})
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

  SbOrtSession? _encoderSession;
  SbOrtSession? _headSession;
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

      final enc = await _ort
          .createSession(
            paths.encoderPath,
            threads: throttle.intraThreads,
            role: 'encoder',
          )
          .timeout(_ortWatchdogTimeout);
      final head = await _ort
          .createSession(
            paths.headPath,
            threads: throttle.intraThreads,
            role: 'head',
          )
          .timeout(_ortWatchdogTimeout);

      // 校验 Head 输入输出张量契约，防止损坏或错误模型导致后续原生崩溃
      if (head.inputNames.isNotEmpty &&
          (!head.inputNames.contains('feats') ||
              !head.inputNames.contains('pos_feats') ||
              !head.inputNames.contains('mask') ||
              !head.outputNames.contains('frame_probs'))) {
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
    if (!Platform.isAndroid) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.disabled,
        bvid: bvid,
        cid: cid,
        detail: '端侧 ONNX 扫描仅支持 Android',
      );
      return;
    }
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

      final requestedTotalSec = (totalDurationSec > 0
          ? totalDurationSec
          : plans.last.keepEndSec).toDouble();
      final effectiveTotalSec = math.min(
        _maxSupportedVideoSec,
        requestedTotalSec,
      ).toDouble();
      if (!effectiveTotalSec.isFinite || effectiveTotalSec <= 0) {
        throw const FormatException('视频时长无效');
      }
      final tileCoreSec = _maxWindowSec / 2.0;
      const tileContextSec = 120.0;
      final sessionTag = '${bvid}_${cid}_$gen';
      var stabilizedSegments = <SbPredictedSegment>[];
      double totalScannedSec = 0.0;
      int scannedCoreBins = 0;
      int expectedCoreBins = 0;
      final sortedPlans = [...plans]
        ..sort((a, b) => a.keepStartSec.compareTo(b.keepStartSec));

      for (double coreStartSec = 0.0;
          coreStartSec < effectiveTotalSec;
          coreStartSec += tileCoreSec) {
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
          return;
        }
        final coreEndSec = math.min(
          effectiveTotalSec,
          coreStartSec + tileCoreSec,
        ).toDouble();
        final tileStartSec = math.max(
          0.0,
          coreStartSec - tileContextSec,
        ).toDouble();
        final tileEndSec = math.min(
          effectiveTotalSec,
          coreEndSec + tileContextSec,
        ).toDouble();
        final baseBin = (tileStartSec * sponsorV2Hz).floor();
        final endBin = (tileEndSec * sponsorV2Hz).ceil();
        final grid = _VideoFeatureGrid(
          baseBin: baseBin,
          totalBins: endBin - baseBin,
        );
        final tilePlans = sortedPlans
            .where((p) => p.keepEndSec > tileStartSec && p.keepStartSec < tileEndSec)
            .toList(growable: false);

          final lookaheadMin = Pref.sbLookaheadMinutes;
        if (lookaheadMin > 0 && !forceRescan) {
          final targetLeadSec = math.max(180.0, lookaheadMin * 60.0);
          while (coreStartSec > getPlayheadMs() / 1000.0 + targetLeadSec &&
              !cancel.isCancelled &&
              gen == _jobGeneration &&
              !isPlayerDisposed()) {
            status.value = status.value.copyWith(
              phase: SbEnginePhase.paused,
              scannedSec: totalScannedSec,
              detail: '已超前分析 ${totalScannedSec.toStringAsFixed(0)} 秒，待播放推进后继续',
            );
            await _interruptibleSleep(const Duration(seconds: 3), cancel);
          }
        }
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) return;

        status.value = status.value.copyWith(
          phase: SbEnginePhase.scanning,
          scannedSec: totalScannedSec,
          detail: '正在扫描 ${_fmtTime(coreStartSec)} - ${_fmtTime(coreEndSec)}',
        );

        for (final plan in tilePlans) {
          if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
            return;
          }
          final keepStart = math.max(tileStartSec, plan.keepStartSec).toDouble();
          final keepEnd = math.min(tileEndSec, plan.keepEndSec).toDouble();
          if (keepEnd <= keepStart) continue;
          await _processAudioPlanIntoGrid(
            fetcher: fetcher,
            plan: plan,
            sessionTag: sessionTag,
            grid: grid,
            totalDurationSec: effectiveTotalSec,
            keepStartSec: keepStart,
            keepEndSec: keepEnd,
            throttle: throttle,
            getPlayheadMs: getPlayheadMs,
            cancel: cancel,
            generation: gen,
            currentGeneration: () => _jobGeneration,
          );
        }
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) return;

        final coreStartBin = (coreStartSec * sponsorV2Hz).floor();
        final coreEndBin = (coreEndSec * sponsorV2Hz).ceil();
        expectedCoreBins += coreEndBin - coreStartBin;
        for (int globalBin = coreStartBin; globalBin < coreEndBin; globalBin++) {
          final localBin = globalBin - grid.baseBin;
          if (localBin >= 0 &&
              localBin < grid.totalBins &&
              grid.filledMask4Hz[localBin] != 0) {
            scannedCoreBins++;
          }
        }
        totalScannedSec = math.min(
          effectiveTotalSec,
          scannedCoreBins * sponsorV2StepSec,
        );

        final incomingAll = <SbPredictedSegment>[];
        var cursor = 0;
        while (cursor < grid.totalBins) {
          while (cursor < grid.totalBins && grid.filledMask4Hz[cursor] == 0) {
            cursor++;
          }
          if (cursor >= grid.totalBins) break;
          final (islandStart, islandEnd) = _findContiguousIsland(
            grid.filledMask4Hz,
            cursor,
            cursor + 1,
          );
          if (islandEnd - islandStart > 4) {
            incomingAll.addAll(await _predictHeadOnIsland(
              grid: grid,
              b0: islandStart,
              b1: islandEnd,
              totalDurationSec: effectiveTotalSec,
            ));
          }
          cursor = math.max(cursor + 1, islandEnd);
        }
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) return;

        // Keep each segment on the tile containing its midpoint. The surrounding
        // context lets the model place boundaries accurately without duplicate output.
        final isFinalTile = coreEndSec >= effectiveTotalSec - 1e-3;
        final tileSegments = incomingAll.where((seg) {
          if (seg.startSec == 0 && seg.endSec == 0) return coreStartSec == 0;
          final mid = (seg.startSec + seg.endSec) * 0.5;
          return mid >= coreStartSec &&
              (mid < coreEndSec || (isFinalTile && mid <= coreEndSec));
        }).toList();

        stabilizedSegments = mergeDiscoveredSegments(
          stabilizedSegments,
          tileSegments,
        );

        final shouldAutoSave = Pref.sbAutoSaveHit && isFinalTile;
        final itemModels = await SbDatabase.instance.saveAiSegments(
          bvid: bvid,
          cid: cid,
          durationMs: durationMs,
          segments: stabilizedSegments,
          persistToDb: false,
        );
        if (!isPlayerDisposed() && gen == _jobGeneration) {
          onSegmentsUpdated(itemModels, isFinalTile);
        }
      }

      final coverage = expectedCoreBins == 0
          ? 0.0
          : scannedCoreBins / expectedCoreBins;
      final scanComplete =
          requestedTotalSec <= _maxSupportedVideoSec && coverage >= 0.98;
      if (scanComplete) {
        if (Pref.sbAutoSaveHit && stabilizedSegments.isNotEmpty) {
          await SbDatabase.instance.saveAiSegments(
            bvid: bvid,
            cid: cid,
            durationMs: durationMs,
            segments: stabilizedSegments,
            persistToDb: true,
          );
        }
        await SbDatabase.instance.recordAiScannedVideo();
        if (Pref.sbAutoSaveHit || stabilizedSegments.isEmpty) {
          final modelKey = await SbModelManager.instance.activeModelKey();
          await SbDatabase.instance.markAiScanComplete(
            bvid: bvid,
            cid: cid,
            modelKey: modelKey,
          );
        }
        _crashCountsByMedia.remove(mediaKey);
      }
      status.value = status.value.copyWith(
        phase: scanComplete ? SbEnginePhase.completed : SbEnginePhase.error,
        scannedSec: totalScannedSec,
        totalSec: effectiveTotalSec,
        detail: !scanComplete
            ? '音轨扫描不完整（覆盖 ${(coverage * 100).toStringAsFixed(1)}%），不会标记为已完成'
            : stabilizedSegments.isEmpty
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

  Future<void> _processAudioPlanIntoGrid({
    required SbAudioStreamFetcher fetcher,
    required SbAudioSlicePlan plan,
    required String sessionTag,
    required _VideoFeatureGrid grid,
    required double totalDurationSec,
    required double keepStartSec,
    required double keepEndSec,
    required SbThrottleMode throttle,
    required int Function() getPlayheadMs,
    required CancelToken cancel,
    required int generation,
    required int Function() currentGeneration,
  }) async {
    if (keepEndSec <= keepStartSec) return;
    final decoded = await fetcher.fetchAndDecodeSliceToPcmFile(plan, sessionTag);
    if (cancel.isCancelled || generation != currentGeneration()) return;
    if (decoded == null || decoded.numSamples < fbankFrameLengthSamples) return;

    final dspOut = await _runDspBatchInIsolate(
      decoded.pcmPath,
      _cmvn!,
      decoded.decodeStartSec,
      keepStartSec,
      keepEndSec,
    );
    if (cancel.isCancelled || generation != currentGeneration()) return;

    final localLen = dspOut.keepEndBin - dspOut.keepStartBin;
    if (localLen <= 0 || dspOut.chunks.isEmpty) return;
    final localFeats = Float32List(localLen * senseVoiceHiddenDim);
    final localFeatCounts = Float32List(localLen);

    for (final chunk in dspOut.chunks) {
      if (cancel.isCancelled || generation != currentGeneration()) return;
      final stopwatch = Stopwatch()..start();
      final encoder = await _runEncoderChunk(chunk.feats, chunk.numFrames);
      stopwatch.stop();
      accumulateEncoderOutputToGrid(
        encoderOut: encoder.encoderOut,
        numLfrFrames: encoder.outFrames,
        hiddenDim: encoder.hiddenDim,
        padStartSec: chunk.padStartSec,
        keepStartSec: chunk.keepStartSec,
        keepEndSec: chunk.keepEndSec,
        outAccum: localFeats,
        outCounts: localFeatCounts,
        totalBins: localLen,
        stepSec: sponsorV2StepSec,
        binOffset: dspOut.keepStartBin,
      );
      final playhead = getPlayheadMs() / 1000.0;
      final lead = playhead >= keepStartSec && playhead <= keepEndSec
          ? math.max(0.0, keepEndSec - playhead)
          : 0.0;
      final cooldown = _computeCooldownMs(
        chunkSec: chunk.keepEndSec - chunk.keepStartSec,
        elapsedMs: stopwatch.elapsedMilliseconds,
        throttle: throttle,
        isCatchUp: lead < 120.0,
      );
      if (cooldown > 0 && !cancel.isCancelled) {
        await _interruptibleSleep(Duration(milliseconds: cooldown), cancel);
      }
    }

    for (int i = 0; i < localLen; i++) {
      final count = localFeatCounts[i];
      if (count <= 0) continue;
      final inv = 1.0 / count;
      final base = i * senseVoiceHiddenDim;
      for (int d = 0; d < senseVoiceHiddenDim; d++) {
        localFeats[base + d] *= inv;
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

    final globalEndBin = grid.baseBin + grid.totalBins;
    final copyStart = math.max(dspOut.keepStartBin, grid.baseBin);
    final copyEnd = math.min(dspOut.keepEndBin, globalEndBin);
    if (copyEnd <= copyStart) return;
    final count = copyEnd - copyStart;
    final sourceBin = copyStart - dspOut.keepStartBin;
    final targetBin = copyStart - grid.baseBin;
    grid.feats4Hz.setRange(
      targetBin * senseVoiceHiddenDim,
      (targetBin + count) * senseVoiceHiddenDim,
      localFeats,
      sourceBin * senseVoiceHiddenDim,
    );
    grid.acoustic4Hz.setRange(
      targetBin * acousticFeatDim,
      (targetBin + count) * acousticFeatDim,
      dspOut.localAcoustic,
      sourceBin * acousticFeatDim,
    );
    grid.filledMask4Hz.fillRange(targetBin, targetBin + count, 1);
  }

  Future<({Float32List encoderOut, int outFrames, int hiddenDim})>
  _runEncoderChunk(Float32List feats, int numFrames) async {
    // 严格输入边界夹断（单块上限锁死在 620 LFR 帧以内，防止畸形超长输入 OOM）
    final clampedFrames = math.min(numFrames, 620);
    final speechSlice = clampedFrames == numFrames
        ? feats
        : Float32List.sublistView(feats, 0, clampedFrames * fbankLfrFeatDim);

    final speech = SbOrtTensor.float32('speech', speechSlice, [
      1,
      clampedFrames,
      fbankLfrFeatDim,
    ]);
    final lengths = SbOrtTensor.int32(
      'speech_lengths',
      Int32List.fromList([clampedFrames]),
      [1],
    );
    final outputs = await _ort
        .run(_encoderSession!, [speech, lengths])
        .timeout(_ortWatchdogTimeout);

    final encVal =
        outputs['encoder_out'] ?? outputs[_encoderSession!.outputNames.first];
    if (encVal == null) {
      throw StateError('Audio encoder returned empty output');
    }
    final shape = encVal.shape;
    final outFrames = shape.length >= 2 ? shape[1] : clampedFrames;
    final hiddenDim = shape.length >= 3 ? shape[2] : senseVoiceHiddenDim;
    return (
      encoderOut: encVal.data,
      outFrames: outFrames,
      hiddenDim: hiddenDim,
    );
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

    final offsetSec = (grid.baseBin + startBin) * sponsorV2StepSec;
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

    final feeds = <SbOrtTensor>[
      SbOrtTensor.float32('feats', feats, [1, numSteps, senseVoiceHiddenDim]),
      SbOrtTensor.float32('pos_feats', posFeats, [1, numSteps, posFeatDim]),
      SbOrtTensor.float32('mask', mask, [1, numSteps]),
    ];
    if (acoustic != null && _headHasAcoustic) {
      feeds.add(
        SbOrtTensor.float32('acoustic_feats', acoustic, [
          1,
          numSteps,
          acousticFeatDim,
        ]),
      );
    }

    final outputs = await _ort
        .run(_headSession!, feeds)
        .timeout(_ortWatchdogTimeout);
    final frameVal = outputs['frame_probs'];
    if (frameVal == null) {
      throw StateError('Head returned no frame_probs');
    }
    return (
      frameProbs: frameVal.data,
      boundaryProbs: outputs['boundary_probs']?.data,
      offsetPreds: outputs['offset_preds']?.data,
      videoProbs: outputs['video_probs']?.data,
    );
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
