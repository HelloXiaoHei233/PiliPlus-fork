import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:flutter/services.dart' show PlatformException;
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken, CancelledException;
import 'package:PiliPlus/services/sponsor_block/sb_audio_fetcher.dart';
import 'package:PiliPlus/services/sponsor_block/sb_audio_timeline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_features.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver;
import 'package:get/get.dart';

part 'sb_scan_job.dart';

class _ModelFault implements Exception {
  final String message;
  const _ModelFault(this.message);
  @override
  String toString() => message;
}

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

/// 在独立后台 Isolate 中处理内存 PCM 字节并提取 Kaldi 80-Mel Fbank + LFR(7,6) + CMVN + 8 维声学特征
Future<_DspBatchOutput> _runDspBatchInIsolate(
  TransferableTypedData pcmTransferable,
  CmvnStats cmvn,
  double decodeStartSec,
  double keepStartSec,
  double keepEndSec,
  CancelToken cancel,
) async {
  cancel.throwIfCancelled();
  final port = ReceivePort();
  Isolate? worker;
  void abort() => worker?.kill(priority: Isolate.immediate);
  try {
    worker = await Isolate.spawn(
      _computeDsp,
      (
        port.sendPort,
        pcmTransferable,
        cmvn,
        decodeStartSec,
        keepStartSec,
        keepEndSec,
      ),
      onExit: port.sendPort,
      onError: port.sendPort,
    );
    cancel.add(abort);
    if (cancel.isCancelled) abort();
    final result = await port.first;
    cancel.throwIfCancelled();
    if (result is _DspBatchOutput) return result;
    throw StateError('音频特征提取失败: $result');
  } finally {
    cancel.remove(abort);
    port.close();
  }
}

// 入口不能捕获主 isolate 的取消回调、端口或模型会话。
void _computeDsp(
  (SendPort, TransferableTypedData, CmvnStats, double, double, double) input,
) {
  final (
    port,
    pcmTransferable,
    cmvn,
    decodeStartSec,
    keepStartSec,
    keepEndSec,
  ) = input;
  final rawBytes = pcmTransferable.materialize().asUint8List();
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

  Isolate.exit(
    port,
    _DspBatchOutput(
      keepStartBin: keepStartBin,
      keepEndBin: keepEndBin,
      localAcoustic: localAcoustic,
      localAcCounts: localAcCounts,
      chunks: chunks,
    ),
  );
}

/// 端侧音频片段识别引擎（对齐 SponsorSkipperNet 流式扫描管线）
/// - 播放头优先 30s 增量扫描（拖动进度条自动优先扫描落点区间）
/// - 带滞回的超前缓冲休眠与唤醒
/// - 同视频切换音质/画质无缝复用已提取的 4Hz 特征表
/// - 空闲 3 分钟或收到内存压力时自动释放模型内存
class SbAiEngine with WidgetsBindingObserver {
  SbAiEngine._() {
    WidgetsBinding.instance.addObserver(this);
  }
  static final SbAiEngine instance = SbAiEngine._();

  static const Duration _idleUnloadTtl = Duration(minutes: 3);
  static const double _maxWindowSec = 1200.0;
  static const double _minUnfinishedIslandSec = 120.0;
  static const minDurationMs = 8000;
  static const _batteryThreshold = 20;
  static const _maxAudioAttempts = 3;

  final Rx<SbEngineStatus> status = const SbEngineStatus().obs;
  final RxBool modelLoadedRx = false.obs;
  final acceleration = ''.obs;
  bool _triedNnapi = false;

  final SbOrtClient _ort = const SbOrtClient();
  final Battery _battery = Battery();

  SbOrtSession? _encoderSession;
  SbOrtSession? _headSession;
  CmvnStats? _cmvn;
  SbModelTier? _loadedTier;
  SbModelInfo? _loadedInfo;
  SbModelInfo? get loadedInfo => modelLoadedRx.value ? _loadedInfo : null;
  int? _loadedThreads;
  String? _loadedModelKey;
  String? _confirmedKey;
  int? _confirmedRevision;
  bool _headHasAcoustic = true;
  SbModelInfo? _boundInfo;
  SbModelInfo? get currentInfo => status.value.running ? _boundInfo : null;
  bool owns(Object owner) => identical(owner, _owner);
  Timer? _idleTimer;

  SbFeatureCache? _activeCache;
  CancelToken? _activeJobCancel;
  int _jobGeneration = 0;
  Object? _owner;
  bool get hasActiveScan => _activeJobCancel != null;
  SbModelTier? get loadedTier => _loadedTier;

  void cancelForVideo(Object owner) {
    if (identical(_owner, owner)) cancelActiveScan(clearCache: true);
  }

  void pauseForVideo(Object owner) {
    if (!identical(_owner, owner)) return;
    cancelActiveScan(clearCache: false);
    // Keep ownership of paused features so clearing markers, switching P
    // and closing the page can invalidate them before an eventual resume.
    _owner = owner;
  }

  bool get isModelLoaded => _encoderSession != null && _headSession != null;

  @override
  void didHaveMemoryPressure() {
    if (_activeJobCancel == null || _activeJobCancel!.isCancelled) {
      unawaited(unloadModels());
    }
  }

  void cancelActiveScan({bool clearCache = false}) {
    _jobGeneration++;
    _owner = null;
    _boundInfo = null;
    if (_activeJobCancel != null) {
      _activeJobCancel!.cancel();
      _activeJobCancel = null;
      unawaited(SbAudioStreamFetcher.cancelNativeDecode());
      unawaited(_ort.cancelRun());
    }
    status.value = SbEngineStatus(
      activeTier: _loadedTier ?? SbModelTier.fromCode(Pref.sbModelTier),
    );
    if (clearCache) {
      _activeCache = null;
    }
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

  Future<void> selectTier(SbModelTier tier) async {
    final wasDatabaseOnly = Pref.sbDatabaseOnly;
    await SbModelManager.instance.select(tier);
    if (wasDatabaseOnly != Pref.sbDatabaseOnly) {
      await syncRecognitionMode();
    } else if (!hasActiveScan) {
      await unloadModels();
    }
  }

  // Register the settings callback without creating the engine at startup.
  static Future<void> syncRecognitionMode() async {
    final only = Pref.sbDatabaseOnly;
    if (only) instance.cancelActiveScan(clearCache: true);
    SbDatabase.instance.notifyRecognitionMode();
    if (only) await instance.unloadModels();
  }

  Future<void> unloadModels() async {
    if (hasActiveScan) cancelActiveScan(clearCache: true);
    await _releaseSessions();
  }

  Future<void> _releaseSessions() async {
    _idleTimer?.cancel();
    _idleTimer = null;
    _activeCache = null;
    final enc = _encoderSession;
    final head = _headSession;
    _encoderSession = null;
    _headSession = null;
    _cmvn = null;
    _loadedTier = null;
    _loadedInfo = null;
    _loadedThreads = null;
    _loadedModelKey = null;
    _confirmedKey = null;
    modelLoadedRx.value = false;
    await _ort.closeSessions(enc, head);
  }

  // Called under SbModelManager.withActiveModel, including both ORT opens.
  Future<void> _ensureModelsLoaded(
    SbModelPaths paths,
    String modelKey,
    SbModelInfo info,
    SbThrottleMode throttle,
    CancelToken cancel,
  ) async {
    _idleTimer?.cancel();
    cancel.throwIfCancelled();
    final nnapi = SbDevice.dev && SbDevice.instance.nnapi &&
        paths.tier == SbModelTier.lite && modelKey.startsWith('lite:') &&
        !modelKey.startsWith('lite:r');
    if (_encoderSession != null &&
        _triedNnapi == nnapi &&
        _headSession != null &&
        _cmvn != null &&
        _loadedTier == paths.tier &&
        _loadedThreads == throttle.intraThreads &&
        _loadedModelKey == modelKey) {
      return;
    }

    final keepCache = _activeCache;
    await _releaseSessions();
    cancel.throwIfCancelled();
    if (keepCache != null &&
        (keepCache.modelKey == modelKey ||
            keepCache.modelKey.startsWith('$modelKey|'))) {
      _activeCache = keepCache;
    }

    status.value = status.value.copyWith(
      phase: SbEnginePhase.loadingModel,
      activeTier: paths.tier,
      detail: '正在加载${info.title}...',
    );

    final cmvnJson = jsonDecode(await File(paths.cmvnPath).readAsString());
    final cmvn = CmvnStats.fromJson(cmvnJson);

    cancel.throwIfCancelled();
    final enc = await _ort.createSession(
      paths.encoderPath,
      threads: throttle.intraThreads,
      role: 'encoder',
      nnapi: nnapi,
      trialCancel: nnapi ? cancel : null,
    );
    SbOrtSession? head;
    try {
      cancel.throwIfCancelled();
      head = await _ort.createSession(
        paths.headPath,
        threads: throttle.intraThreads,
        role: 'head',
      );

      cancel.throwIfCancelled();
    } catch (error) {
      final cleanup = _ort.closeSessions(enc, head);
      if (error is SbNativeTimeout) {
        unawaited(cleanup);
      } else {
        await cleanup;
      }
      rethrow;
    }
    _cmvn = cmvn;
    _encoderSession = enc;
    _triedNnapi = nnapi;
    acceleration.value = nnapi ? enc.backend : '';
    _headSession = head;
    _headHasAcoustic = head.inputNames.contains('acoustic_feats');
    _loadedTier = paths.tier;
    _loadedInfo = info;
    _loadedThreads = throttle.intraThreads;
    _loadedModelKey = modelKey;
    modelLoadedRx.value = true;
  }

  static bool shouldPauseForBattery(int level, BatteryState state) =>
      level >= 0 &&
      level < _batteryThreshold &&
      state == BatteryState.discharging;

  Future<bool> _shouldPauseForLowBattery() async {
    if (!Pref.sbBatteryProtect) return false;
    try {
      final level = await _battery.batteryLevel;
      if (level < 0 || level >= _batteryThreshold) return false;
      return shouldPauseForBattery(level, await _battery.batteryState);
    } on Exception catch (error, stack) {
      logger.w('无法读取电量保护状态', error: error, stackTrace: stack);
      return false;
    }
  }

  /// 对未命中本地记录的点播视频启动流式音频片段识别
  Future<void> startStreamingAnalysis({
    required Object owner,
    required bool Function(SbPredictedSegment) keepPrediction,
    required String bvid,
    required int cid,
    required int durationMs,
    required AudioItem audioItem,
    required String resolvedAudioUrl,
    required int Function() getPlayheadMs,
    required Stream<SbSeekTarget> seekEvents,
    required SbSeekTarget? initialSeek,
    required void Function(SbEngineStatus completed) onCompleted,
    required Future<void> Function(
      List<SbPredictedSegment> predictions,
      String profile,
      SbCore? core,
      bool isFinal,
      bool Function() current,
    )
    onSegmentsUpdated,
    required bool Function() isPlayerDisposed,
    required void Function() onModelFallback,
    bool forceRescan = false,
  }) async {
    if (Pref.sbDatabaseOnly) return;
    if (!Platform.isAndroid) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.disabled,
        bvid: bvid,
        cid: cid,
        detail: '当前平台暂不支持本地音频识别',
      );
      return;
    }

    if (isPlayerDisposed()) return;
    final existingCache = _activeCache;
    final sameVideo =
        existingCache != null &&
        existingCache.bvid == bvid &&
        existingCache.cid == cid;
    cancelActiveScan(clearCache: forceRescan || !sameVideo);
    _owner = owner;

    final totalDurationSec = durationMs / 1000.0;
    if (durationMs <= minDurationMs) return;

    final gen = ++_jobGeneration;
    final cancel = _activeJobCancel = CancelToken();
    status.value = SbEngineStatus(
      phase: SbEnginePhase.loadingModel,
      bvid: bvid,
      cid: cid,
      totalSec: totalDurationSec,
      activeTier: SbModelTier.fromCode(Pref.sbModelTier),
      detail: '正在准备识别模型',
      forceRescan: forceRescan,
    );
    final fetcher = SbAudioStreamFetcher(
      audioItem: audioItem,
      resolvedAudioUrl: resolvedAudioUrl,
      cancelToken: cancel,
    );

    final cursor = SbScanCursor(getPlayheadMs, totalDurationSec);
    if (initialSeek != null) cursor.commit(initialSeek);
    final job = _SbScanJob(
      engine: this,
      bvid: bvid,
      cid: cid,
      durationMs: durationMs,
      gen: gen,
      cancel: cancel,
      fetcher: fetcher,
      cursor: cursor,
      forceRescan: forceRescan,
      keepPrediction: keepPrediction,
      isPlayerDisposed: isPlayerDisposed,
      onCompleted: onCompleted,
      onSegmentsUpdated: onSegmentsUpdated,
    );
    final seeks = seekEvents.listen(job.seek);
    try {
      await job.run();
    } on SbNativeTimeout catch (error) {
      if (!cancel.isCancelled && gen == _jobGeneration && !isPlayerDisposed()) {
        status.value = status.value.copyWith(
          phase: SbEnginePhase.error,
          detail: error.toString(),
        );
      }
      return;
    } on SbWriteSuperseded {
      if (!cancel.isCancelled && gen == _jobGeneration && !isPlayerDisposed()) {
        status.value = status.value.copyWith(
          phase: SbEnginePhase.error,
          detail: '识别设置已变化，请重新识别',
        );
      }
      return;
    } on CancelledException {
      if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed())
        return;
      status.value = status.value.copyWith(
        phase: SbEnginePhase.error,
        detail: '音频读取中断，请重新识别',
      );
    } catch (e, st) {
      if (cancel.isCancelled || gen != _jobGeneration) return;
      if (e is _ModelFault && !isPlayerDisposed() && _loadedModelKey != null) {
        try {
          final changed = await SbModelManager.instance.rejectModel(
            _loadedModelKey!,
            cancelled: () =>
                cancel.isCancelled ||
                gen != _jobGeneration ||
                isPlayerDisposed(),
          );
          if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed())
            return;
          if (changed) {
            _activeCache = null;
            onModelFallback();
            return;
          }
        } catch (error, stack) {
          logger.w('切换备用模型失败', error: error, stackTrace: stack);
        }
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed())
          return;
      }
      if (kDebugMode) {
        debugPrint('SbAiEngine error on ${bvid}_$cid: $e\n$st');
      }
      status.value = SbEngineStatus(
        phase: SbEnginePhase.error,
        bvid: bvid,
        cid: cid,
        totalSec: totalDurationSec,
        detail: '识别出错：$e',
      );
    } finally {
      unawaited(seeks.cancel());
      fetcher.dispose();
      if (_activeJobCancel == cancel) {
        _activeJobCancel = null;
      }
      _armIdleUnloadTimer();
    }
  }

  Future<(int, int)?> _processAudioPlanIntoCache({
    required SbAudioStreamFetcher fetcher,
    required SbAudioSlicePlan plan,
    required String sessionTag,
    required SbFeatureCache cache,
    required double effectiveTotalSec,
    required double Function() playheadSec,
    required CancelToken cancel,
    required int generation,
    required SbSmartThrottle smart,
    bool restoring = false,
    required void Function(double, String) onStage,
  }) async {
    final keepStart = plan.keepStartSec;
    final keepEnd = math.min(effectiveTotalSec, plan.keepEndSec);
    if (keepEnd <= keepStart) return null;

    final base = cache.scannedSec;
    final span = keepEnd - keepStart;
    final range = '${_fmtTime(keepStart)} - ${_fmtTime(keepEnd)}';
    void stage(double fraction, String label) =>
        onStage(base + span * fraction, '$label $range');

    stage(0.12, '正在读取音频');
    final decoded = await fetcher.fetchAndDecodeSlice(
      plan,
      sessionTag,
      cancelToken: cancel,
      onDecoding: () => stage(0.30, '正在解码音频'),
    );
    if (cancel.isCancelled || generation != _jobGeneration) return null;
    if (decoded == null || decoded.numSamples < fbankFrameLengthSamples) {
      return null;
    }

    final effStart = math.max(0.0, decoded.keepStartSec);
    final effEnd = math.min(effectiveTotalSec, decoded.keepEndSec);
    if (effEnd <= effStart) return null;
    // The fetcher has already checked the unrounded core against the
    // time-stamped PCM runs. Never compare it to the container duration.
    stage(0.50, '正在提取特征');
    final dspOut = await _runDspBatchInIsolate(
      TransferableTypedData.fromList([decoded.pcmBytes]),
      _cmvn!,
      decoded.decodeStartSec,
      effStart,
      effEnd,
      cancel,
    );
    if (cancel.isCancelled || generation != _jobGeneration) return null;

    final configured = SbThrottleMode.fromCode(Pref.sbThrottleMode);
    if (_loadedThreads != configured.intraThreads) {
      // Only explicit tier changes can alter thread count. Never cross a
      // concurrent model change or reopen a session on a smart speed step.
      await SbModelManager.instance.withActiveModel<void>((
        paths,
        key,
        info,
      ) async {
        cancel.throwIfCancelled();
        if (cache.modelKey.startsWith('$key|')) {
          await _ensureModelsLoaded(paths, key, info, configured, cancel);
          cancel.throwIfCancelled();
          status.value = status.value.copyWith(phase: SbEnginePhase.scanning);
        }
      });
    }

    final localLen = dspOut.keepEndBin - dspOut.keepStartBin;
    if (localLen <= 0 || dspOut.chunks.isEmpty) return null;
    final localFeats = Float32List(localLen * senseVoiceHiddenDim);
    final localFeatCounts = Float32List(localLen);

    int encoded = 0;
    for (final chunk in dspOut.chunks) {
      if (cancel.isCancelled || generation != _jobGeneration) return null;
      final stopwatch = Stopwatch()..start();
      final encoder = await _runEncoderChunk(chunk.feats, chunk.numFrames);
      stopwatch.stop();
      if (cancel.isCancelled || generation != _jobGeneration) return null;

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

      final playhead = cache.audioPosition(playheadSec());
      final (lead, _, _) = _bufferAt(cache.filledMask4Hz, playhead);
      final configured = SbThrottleMode.fromCode(Pref.sbThrottleMode);
      final throttle = configured == SbThrottleMode.smart
          ? smart.select(lead, chunk.keepStartSec, chunk.keepEndSec)
          : configured;
      if (configured != SbThrottleMode.smart) smart.reset();
      stage(0.50 + 0.42 * (++encoded / dspOut.chunks.length), '正在分析音频');
      final isCatchUp =
          configured != SbThrottleMode.smart &&
          (lead < 120.0 ||
              (playhead >= chunk.keepStartSec - 15.0 &&
                  playhead <= chunk.keepEndSec + 60.0));
      final cooldown = _computeCooldownMs(
        chunkSec: chunk.keepEndSec - chunk.keepStartSec,
        elapsedMs: stopwatch.elapsedMilliseconds,
        throttle: throttle,
        isCatchUp: isCatchUp,
      );
      if (cooldown > 0 && !cancel.isCancelled) {
        await _interruptibleSleep(Duration(milliseconds: cooldown), cancel);
      }
    }

    cancel.throwIfCancelled();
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

    if (!restoring) {
      cache.acceptBounds(
        first: plan.isFirst ? effStart : null,
        last: plan.isLast ? effEnd : null,
      );
    }
    return cache.writeBins(
      restoring: restoring,
      planIndex: plan.index,
      keepStartBin: dspOut.keepStartBin,
      keepEndBin: dspOut.keepEndBin,
      localFeats: localFeats,
      localAcoustic: dspOut.localAcoustic,
    );
  }

  Future<Map<String, SbOrtTensorValue>> _runVerified(
    SbOrtSession session,
    List<SbOrtTensor> feeds,
  ) async {
    try {
      return await _ort.run(session, feeds);
    } on PlatformException catch (error) {
      if (error.code != 'ORT_RUN_FAILED' ||
          RegExp(
            'cancel|terminat|out of memory|allocation|bad_alloc',
            caseSensitive: false,
          ).hasMatch(error.message ?? ''))
        rethrow;
      throw const _ModelFault('识别模型运行失败');
    } on StateError {
      throw const _ModelFault('识别模型未返回结果');
    } on TypeError {
      throw const _ModelFault('识别模型输出格式错误');
    }
  }

  Future<({Float32List encoderOut, int outFrames, int hiddenDim})>
  _runEncoderChunk(Float32List feats, int numFrames) async {
    if (numFrames > senseVoiceMaxFrames) {
      throw const FormatException('音频子块超出编码器帧数上限');
    }
    final speech = SbOrtTensor.float32('speech', feats, [
      1,
      numFrames,
      fbankLfrFeatDim,
    ]);
    final lengths = SbOrtTensor.int32(
      'speech_lengths',
      Int32List.fromList([numFrames]),
      [1],
    );
    final session = _encoderSession!;
    final outputs = await _runVerified(session, [speech, lengths]);
    if (_triedNnapi && identical(session, _encoderSession)) {
      acceleration.value = session.backend;
    }
    final encVal = outputs['encoder_out'];
    if (encVal == null ||
        encVal.shape.length != 3 ||
        encVal.shape[0] != 1 ||
        encVal.shape[1] <= 0 ||
        encVal.shape[2] != senseVoiceHiddenDim ||
        encVal.data.length != encVal.shape[1] * senseVoiceHiddenDim ||
        encVal.data.any((v) => !v.isFinite)) {
      throw const _ModelFault('编码器输出维度不匹配');
    }
    final outFrames = encVal.shape[1];
    final hiddenDim = encVal.shape[2];
    return (
      encoderOut: encVal.data,
      outFrames: outFrames,
      hiddenDim: hiddenDim,
    );
  }

  Future<List<SbPredictedSegment>> _predictHeadOnIsland({
    required SbFeatureCache cache,
    required CancelToken work,
    required int b0,
    required int b1,
    required double totalDurationSec,
    required double sponsorThreshold,
    required double otherThreshold,
  }) async {
    int startBin = b0;
    int endBin = b1;
    while (startBin < endBin && cache.filledMask4Hz[startBin] == 0) {
      startBin++;
    }
    while (endBin > startBin && cache.filledMask4Hz[endBin - 1] == 0) {
      endBin--;
    }
    final numSteps = endBin - startBin;
    if (numSteps <= 4) return const [];

    final offsetSec = startBin * sponsorV2StepSec;
    final headOut = await _runPagedSlidingWindowHead(
      job: work,
      cache: cache,
      startBin: startBin,
      numSteps: numSteps,
      offsetSec: offsetSec,
      totalDurationSec: totalDurationSec,
    );

    work.throwIfCancelled();
    return decodeSegmentsFromProbs(
      frameProbs: headOut.frameProbs,
      numSteps: numSteps,
      boundaryProbs: headOut.boundaryProbs,
      offsetPreds: headOut.offsetPreds,
      videoProbs: headOut.videoProbs,
      offsetSec: offsetSec,
      totalDuration: totalDurationSec,
      stepSec: sponsorV2StepSec,
      sponsorThreshold: sponsorThreshold,
      otherThreshold: otherThreshold,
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
  _runPagedSlidingWindowHead({
    required CancelToken job,
    required SbFeatureCache cache,
    required int startBin,
    required int numSteps,
    required double offsetSec,
    required double totalDurationSec,
  }) async {
    job.throwIfCancelled();
    final maxWinSteps = (_maxWindowSec / sponsorV2StepSec).round();
    if (numSteps <= maxWinSteps) {
      final fixed =
          numSteps == sbWindowBins &&
          (startBin - cache.firstBin) % sbStrideBins == 0;
      final cached = fixed ? cache.fixedHeads[startBin] : null;
      if (cached != null) return cached;
      await cache.prepare(startBin, startBin + numSteps);
      job.throwIfCancelled();
      final feats = cache.readFeatures(startBin, startBin + numSteps);
      final acoustic = _headHasAcoustic
          ? cache.readAcoustic(startBin, startBin + numSteps)
          : null;
      final mask = Float32List(numSteps);
      var hasGap = false;
      for (int i = 0; i < numSteps; i++) {
        final filled = cache.filledMask4Hz[startBin + i].toDouble();
        mask[i] = filled;
        if (filled == 0) hasGap = true;
      }
      if (hasGap) {
        final acousticMask = Float32List.fromList(mask);
        forwardBackwardFillRows(feats, mask, numSteps, senseVoiceHiddenDim);
        if (acoustic != null) {
          forwardBackwardFillRows(
            acoustic,
            acousticMask,
            numSteps,
            acousticFeatDim,
          );
        }
      }
      final output = await _runSingleHeadWindow(
        feats: feats,
        acoustic: acoustic,
        numSteps: numSteps,
        offsetSec: offsetSec,
        totalDurationSec: totalDurationSec,
      );
      job.throwIfCancelled();
      if (fixed && !hasGap) cache.fixedHeads[startBin] = output;
      return output;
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
      job.throwIfCancelled();
      final s0 = starts[wIdx];
      final s1 = math.min(numSteps, s0 + maxWinSteps);
      final wLen = s1 - s0;

      final out = await _runPagedSlidingWindowHead(
        job: job,
        cache: cache,
        startBin: startBin + s0,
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

    final runningKey = _loadedModelKey;
    final outputs = await _runVerified(_headSession!, feeds);
    final frameVal = outputs['frame_probs'];
    final classes = modelCategories.length;
    final expected = numSteps * classes;
    if (frameVal == null ||
        frameVal.data.length != expected ||
        outputs.values.any((t) => t.data.any((v) => !v.isFinite)) ||
        (outputs['boundary_probs']?.data.length ?? expected * 2) !=
            expected * 2 ||
        (outputs['offset_preds']?.data.length ?? expected * 2) !=
            expected * 2 ||
        (outputs['video_probs']?.data.length ?? classes) != classes) {
      throw const _ModelFault('识别模型输出无效');
    }
    if (runningKey != null &&
        runningKey.startsWith('lite:r') &&
        runningKey == _loadedModelKey &&
        (runningKey != _confirmedKey ||
            _confirmedRevision !=
                SbModelManager.instance.selectionRevision.value)) {
      await SbModelManager.instance.confirmModel(runningKey);
      _confirmedKey = runningKey;
      _confirmedRevision = SbModelManager.instance.selectionRevision.value;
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
    const maxGapBins = sbGapBins;
    int b0 = math.max(0, math.min(mask.length, seedStart));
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

    int b1 = math.min(mask.length, math.max(b0, seedEnd));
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

  static (double, double, double) _bufferAt(
    Uint8List mask,
    double playheadSec,
  ) {
    final curBin = sbLandingBin(mask, (playheadSec * sponsorV2Hz).floor());
    if (curBin == null) return (0.0, 0.0, playheadSec);
    final (b0, b1) = _findContiguousIsland(
      mask,
      curBin,
      math.min(mask.length, curBin + 1),
    );
    return (
      math.max(0.0, b1 * sponsorV2StepSec - playheadSec),
      (b1 - b0) * sponsorV2StepSec,
      b1 * sponsorV2StepSec,
    );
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
    ]);
  }

  static String _fmtTime(double sec) {
    final s = sec.round();
    final m = s ~/ 60;
    final rem = s % 60;
    return '${m.toString().padLeft(2, '0')}:${rem.toString().padLeft(2, '0')}';
  }
}
