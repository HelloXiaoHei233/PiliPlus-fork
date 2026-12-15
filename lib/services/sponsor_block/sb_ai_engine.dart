import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:flutter/services.dart' show PlatformException;
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken, CancelledException;
import 'package:PiliPlus/services/sponsor_block/sb_audio_fetcher.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_fbank.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ort_client.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/widgets.dart'
    show WidgetsBinding, WidgetsBindingObserver;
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
      (port.sendPort, pcmTransferable, cmvn, decodeStartSec, keepStartSec, keepEndSec),
      onExit: port.sendPort, onError: port.sendPort,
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
void _computeDsp((SendPort, TransferableTypedData, CmvnStats, double, double, double) input) {
    final (port, pcmTransferable, cmvn, decodeStartSec, keepStartSec, keepEndSec) = input;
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

    Isolate.exit(port, _DspBatchOutput(
      keepStartBin: keepStartBin,
      keepEndBin: keepEndBin,
      localAcoustic: localAcoustic,
      localAcCounts: localAcCounts,
      chunks: chunks,
    ));
}

/// 当前正在识别的视频 4Hz 特征表缓存（支持同视频切换音质/画质时无缝复用续扫）
class _MediaFeatureCache {
  final String bvid;
  final int cid;
  final String modelKey;
  final int totalBins;
  final double totalDurationSec;
  final Float32List feats4Hz;
  final Float32List acoustic4Hz;
  final Uint8List filledMask4Hz;
  int filledBinsCount = 0;
  // A seek can preempt Head after a window has already committed features.
  final pendingPredictions = <int>{};
  List<SbPredictedSegment> stabilizedSegments = const [];

  _MediaFeatureCache({
    required this.bvid,
    required this.cid,
    required this.modelKey,
    required this.totalBins,
    required this.totalDurationSec,
  }) : feats4Hz = Float32List(totalBins * senseVoiceHiddenDim),
       acoustic4Hz = Float32List(totalBins * acousticFeatDim),
       filledMask4Hz = Uint8List(totalBins);

  double get scannedSec =>
      math.min(totalDurationSec, filledBinsCount * sponsorV2StepSec);

  bool isRangeCovered(double startSec, double endSec) {
    final b0 = (startSec * sponsorV2Hz).floor().clamp(0, totalBins);
    final b1 = (endSec * sponsorV2Hz).ceil().clamp(0, totalBins);
    if (b1 <= b0) return true;
    int filled = 0;
    for (int i = b0; i < b1; i++) {
      if (filledMask4Hz[i] != 0) filled++;
    }
    return filled >= ((b1 - b0) * 0.92).floor();
  }

  (int, int)? writeBins({
    required int keepStartBin,
    required int keepEndBin,
    required Float32List localFeats,
    required Float32List localAcoustic,
  }) {
    final copyStart = math.max(0, keepStartBin);
    final copyEnd = math.min(totalBins, keepEndBin);
    if (copyEnd <= copyStart) return null;
    final count = copyEnd - copyStart;
    final srcBin = copyStart - keepStartBin;

    feats4Hz.setRange(
      copyStart * senseVoiceHiddenDim,
      (copyStart + count) * senseVoiceHiddenDim,
      localFeats,
      srcBin * senseVoiceHiddenDim,
    );
    acoustic4Hz.setRange(
      copyStart * acousticFeatDim,
      (copyStart + count) * acousticFeatDim,
      localAcoustic,
      srcBin * acousticFeatDim,
    );
    for (int i = copyStart; i < copyEnd; i++) {
      if (filledMask4Hz[i] == 0) {
        filledMask4Hz[i] = 1;
        filledBinsCount++;
      }
    }
    pendingPredictions.add(copyStart);
    return (copyStart, copyEnd);
  }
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
  bool _headHasAcoustic = true;
  SbModelInfo? _boundInfo;
  SbModelInfo? get currentInfo => status.value.running ? _boundInfo : null;
  bool owns(Object owner) => identical(owner, _owner);
  Timer? _idleTimer;

  _MediaFeatureCache? _activeCache;
  CancelToken? _activeJobCancel;
  int _jobGeneration = 0;
  Object? _owner;
  bool get hasActiveScan => _activeJobCancel != null;
  SbModelTier? get loadedTier => _loadedTier;

  void cancelForVideo(Object owner) {
    if (identical(_owner, owner)) cancelActiveScan(clearCache: true);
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
    modelLoadedRx.value = false;
    for (final session in [enc, head]) {
      try {
        await session?.close();
      } on PlatformException catch (error, stack) {
        logger.w('释放识别会话失败', error: error, stackTrace: stack);
      }
    }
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
    if (_encoderSession != null &&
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
    if (keepCache != null && keepCache.modelKey == modelKey) {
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
    } catch (_) {
      await enc.close();
      await head?.close();
      rethrow;
    }
    _cmvn = cmvn;
    _encoderSession = enc;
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
    required Future<void> Function(String key) onScanComplete,
    required void Function(SbEngineStatus completed) onCompleted,
    required Future<void> Function(
      List<SbPredictedSegment> predictions,
      bool Function() current,
    )
    onAutoSave,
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

    if (!Pref.sbEnableAi && !forceRescan) {
      status.value = SbEngineStatus(
        phase: SbEnginePhase.disabled,
        bvid: bvid,
        cid: cid,
        detail: '自动识别片段已关闭',
      );
      return;
    }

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
    CancelToken? step;
    SbAudioSlicePlan? activePlan;
    final seeks = seekEvents.listen((position) {
      if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
        return;
      }
      cursor.commit(position);
      final current = step;
      if (current == null || current.isCancelled) return;
      if (activePlan?.contains(cursor.seconds) == true) return;

      // Only preempt this window. The session, SIDX, completed ranges and
      // playback's own requests all outlive a seek.
      current.cancel();
      unawaited(SbAudioStreamFetcher.cancelNativeDecode());
      unawaited(_ort.cancelRun());
      status.value = status.value.copyWith(
        phase: SbEnginePhase.scanning,
        scannedSec: _activeCache?.scannedSec ?? 0,
        detail: '正在定位音频 ${_fmtTime(cursor.seconds)}',
      );
    });

    try {
      final lowBattery = !forceRescan && await _shouldPauseForLowBattery();
      if (cancel.isCancelled || isPlayerDisposed()) return;
      final modelKey = await SbModelManager.instance.withActiveModel<String?>((
        paths,
        key,
        info,
      ) async {
        cancel.throwIfCancelled();
        if (!forceRescan &&
            await SbDatabase.instance.isAiScanComplete(
              bvid: bvid,
              cid: cid,
              modelKey: key,
            )) {
          cancel.throwIfCancelled();
          status.value = status.value.copyWith(
            phase: SbEnginePhase.completed,
            detail: '',
            scannedSec: totalDurationSec,
          );
          if (!isPlayerDisposed()) onCompleted(status.value);
          return null;
        }
        cancel.throwIfCancelled();
        if (lowBattery) {
          status.value = status.value.copyWith(
            phase: SbEnginePhase.paused,
            lowBattery: true,
            detail: '电量低于 $_batteryThreshold%，已暂停自动识别',
          );
          return null;
        }
        _boundInfo = info;
        await SbModelManager.instance.openSessions(
          paths,
          cancelled: () => cancel.isCancelled || isPlayerDisposed(),
          open: () => _ensureModelsLoaded(
            paths,
            key,
            info,
            SbThrottleMode.fromCode(Pref.sbThrottleMode),
            cancel,
          ),
        );
        return key;
      });
      if (modelKey == null ||
          cancel.isCancelled ||
          gen != _jobGeneration ||
          isPlayerDisposed()) {
        return;
      }

      status.value = SbEngineStatus(
        phase: SbEnginePhase.scanning,
        forceRescan: forceRescan,
        bvid: bvid,
        cid: cid,
        scannedSec: _activeCache?.scannedSec ?? 0,
        totalSec: totalDurationSec,
        activeTier: _loadedTier ?? SbModelTier.lite,
        detail: '正在准备音频分段...',
      );

      final plans = await fetcher.preparePlans(
        batchDurationSec: 30.0,
        overlapFragments: 1,
      );
      if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
        return;
      }
      cursor.windows = plans;
      if (plans.isEmpty) {
        status.value = status.value.copyWith(
          phase: SbEnginePhase.error,
          detail: '当前音轨无法按分段读取',
        );
        return;
      }

      final effectiveTotalSec = totalDurationSec > 0
          ? totalDurationSec
          : math.max(1.0, plans.last.keepEndSec - 5.0);
      final totalBins = math.max(1, (effectiveTotalSec * sponsorV2Hz).ceil());

      final existing = _activeCache;
      final _MediaFeatureCache cache;
      if (!forceRescan &&
          existing != null &&
          existing.bvid == bvid &&
          existing.cid == cid &&
          existing.modelKey == modelKey &&
          (existing.totalBins - totalBins).abs() <= 8) {
        cache = existing;
      } else {
        cache = _MediaFeatureCache(
          bvid: bvid,
          cid: cid,
          modelKey: modelKey,
          totalBins: totalBins,
          totalDurationSec: effectiveTotalSec,
        );
        _activeCache = cache;
      }

      final remaining = <int>{};
      for (int i = 0; i < plans.length; i++) {
        final p = plans[i];
        final checkEnd = math.min(effectiveTotalSec, p.keepEndSec);
        if (!cache.isRangeCovered(p.keepStartSec, checkEnd)) {
          remaining.add(i);
        }
      }

      final sessionTag = '${bvid}_${cid}_$gen';
      final failCounts = <int, int>{};
      final initialScanned = cache.scannedSec;
      final elapsed = Stopwatch()..start();
      int batchesProcessed = 0;
      int batchesSincePredict = 0;
      (int, int)? lastWrittenRange;

      Future<void> emitCurrentSegments({required bool isFinal}) async {
        final itemModels = await SbDatabase.instance.saveAiSegments(
          bvid: bvid,
          cid: cid,
          durationMs: durationMs,
          segments: cache.stabilizedSegments.where(keepPrediction).toList(),
          persistToDb: false,
        );
        if (!isPlayerDisposed() &&
            !cancel.isCancelled &&
            gen == _jobGeneration) {
          onSegmentsUpdated(itemModels, isFinal);
        }
      }

      Future<void> runIncrementalHead({
        required bool isFinalPass,
        required CancelToken work,
        double? focus,
        bool exhausted = false,
      }) async {
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
          return;
        }
        if (isFinalPass) {
          final islands = <List<SbPredictedSegment>>[];
          int cursor = 0;
          while (cursor < cache.totalBins) {
            while (cursor < cache.totalBins &&
                cache.filledMask4Hz[cursor] == 0) {
              cursor++;
            }
            if (cursor >= cache.totalBins) break;
            final (b0, b1) = _findContiguousIsland(
              cache.filledMask4Hz,
              cursor,
              cursor + 1,
            );
            if (b1 - b0 > 4) {
              islands.add(
                await _predictHeadOnIsland(
                  cache: cache,
                  work: work,
                  b0: b0,
                  b1: b1,
                  totalDurationSec: effectiveTotalSec,
                ),
              );
              if (cancel.isCancelled || gen != _jobGeneration) return;
            }
            cursor = math.max(cursor + 1, b1);
          }
          cache.stabilizedSegments = finalizeSbIslands(islands);
          batchesSincePredict = 0;
          await emitCurrentSegments(isFinal: true);
          return;
        }

        final bin = focus == null
            ? null
            : sbLandingBin(cache.filledMask4Hz, (focus * sponsorV2Hz).floor());
        if (focus != null && bin == null) return;
        final seed = bin == null ? lastWrittenRange : (bin, bin + 1);
        if (seed == null) return;
        final (b0, b1) = _findContiguousIsland(
          cache.filledMask4Hz,
          seed.$1,
          seed.$2,
        );
        bool inIsland(int bin) => bin >= b0 && bin < b1;
        if (b1 - b0 <= 4 || !cache.pendingPredictions.any(inIsland)) return;

        final islandStart = b0 * sponsorV2StepSec;
        final islandEnd = math.min(effectiveTotalSec, b1 * sponsorV2StepSec);
        final hasUnfinishedRight = islandEnd < effectiveTotalSec - 5.0;
        final hasUnfinishedLeft = islandStart > 5.0;
        if (!exhausted &&
            (hasUnfinishedLeft || hasUnfinishedRight) &&
            (islandEnd - islandStart) < _minUnfinishedIslandSec) {
          return;
        }

        final incoming = await _predictHeadOnIsland(
          cache: cache,
          work: work,
          b0: b0,
          b1: b1,
          totalDurationSec: effectiveTotalSec,
        );
        if (work.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
          return;
        }
        cache.stabilizedSegments = stabilizeStreamingSegments(
          existing: cache.stabilizedSegments,
          incoming: incoming,
          islandStart: islandStart,
          islandEnd: islandEnd,
          totalDuration: effectiveTotalSec,
          isFinalPass: false,
          minUnfinishedIslandSec: exhausted ? 0.0 : _minUnfinishedIslandSec,
        );
        cache.pendingPredictions.removeWhere(inIsland);
        batchesSincePredict = 0;
        await emitCurrentSegments(isFinal: false);
      }

      if (cache.stabilizedSegments.isNotEmpty && remaining.isNotEmpty) {
        await emitCurrentSegments(isFinal: false);
      }

      bool holding = false;
      bool missedAudio = false;
      bool audioInterrupted = false;
      while (remaining.isNotEmpty) {
        if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
          return;
        }
        final delay = cursor.settleDelay;
        if (delay > Duration.zero) {
          await _interruptibleSleep(delay, cancel);
          continue;
        }

        final moved = cursor.hasSeek;
        if (moved) holding = false;
        final playhead = cursor.takePlayhead();
        final lookahead = forceRescan ? 0 : Pref.sbLookaheadMinutes;
        final (lead, context, end) = lookahead > 0
            ? _bufferAt(cache.filledMask4Hz, playhead)
            : (0.0, 0.0, playhead);
        final nextIdx = nextSbWindow(
          plans: plans,
          pending: remaining,
          playhead: playhead,
          leadSec: lead,
          contextSec: context,
          islandEndSec: end,
          targetSec: lookahead * 60.0,
          minContextSec: _minUnfinishedIslandSec,
          holding: holding,
        );

        final work = cancel.child();
        step = work;
        try {
          // Playback can enter a pending island without a seek while holding.
          if ((moved || nextIdx == null) &&
              cache.pendingPredictions.isNotEmpty) {
            await runIncrementalHead(
              isFinalPass: false,
              work: work,
              focus: playhead,
              exhausted: nextIdx == null,
            );
            work.throwIfCancelled();
          }
          if (nextIdx == null) {
            holding = true;
            elapsed.stop();
            status.value = status.value.copyWith(
              phase: SbEnginePhase.paused,
              scannedSec: cache.scannedSec,
              totalSec: effectiveTotalSec,
              detail:
                  missedAudio &&
                      lead < lookahead * 60 &&
                      context < _minUnfinishedIslandSec
                  ? '部分音频读取失败，随播放继续'
                  : lead <= 0
                  ? '已扫描到片尾，随播放继续'
                  : '已读取前方 ${(lead / 60).toStringAsFixed(1)} 分钟音频，随播放继续',
            );
            await _interruptibleSleep(const Duration(seconds: 1), work);
            continue;
          }

          holding = false;
          elapsed.start();
          final plan = plans[nextIdx];
          activePlan = plan;
          (int, int)? written;
          try {
            written = await _processAudioPlanIntoCache(
              fetcher: fetcher,
              plan: plan,
              sessionTag: sessionTag,
              cache: cache,
              effectiveTotalSec: effectiveTotalSec,
              playheadSec: () => cursor.seconds,
              cancel: work,
              generation: gen,
              onStage: (scanned, detail) {
                if (work.isCancelled) return;
                status.value = status.value.copyWith(
                  phase: SbEnginePhase.scanning,
                  scannedSec: math.min(effectiveTotalSec, scanned),
                  detail: detail,
                );
              },
            );
            work.throwIfCancelled();
            if (written == null) throw const HttpException('音频分片为空');
          } on CancelledException {
            // A seek preempts just this step. A lost serial tap with a live
            // token instead seals the remaining islands for a partial drain.
            if (work.isCancelled ||
                cancel.isCancelled ||
                gen != _jobGeneration ||
                isPlayerDisposed())
              rethrow;
            audioInterrupted = true;
            missedAudio = true;
            break;
          } on Exception catch (error, stack) {
            work.throwIfCancelled();
            if (error is! IOException && error is! TimeoutException &&
                !(error is PlatformException && error.code == 'DECODE_FAILED')) {
              rethrow;
            }
            final fails = (failCounts[nextIdx] ?? 0) + 1;
            failCounts[nextIdx] = fails;
            if (kDebugMode) {
              debugPrint(
                'SbAiEngine slice $nextIdx retry $fails error: $error',
              );
            }
            if (fails >= _maxAudioAttempts) {
              logger.w('音频分片 $nextIdx 读取失败：${error.runtimeType}', stackTrace: stack);
              remaining.remove(nextIdx);
              missedAudio = true;
            } else {
              await _interruptibleSleep(
                const Duration(milliseconds: 1200),
                work,
              );
            }
            continue;
          }

          if (isPlayerDisposed()) return;
          remaining.remove(nextIdx);
          batchesProcessed++;
          lastWrittenRange = written;
          batchesSincePredict++;
          status.value = status.value.copyWith(
            phase: SbEnginePhase.scanning,
            scannedSec: cache.scannedSec,
            speedMultiplier:
                (cache.scannedSec - initialScanned) *
                1000 /
                math.max(1, elapsed.elapsedMilliseconds),
            totalSec: effectiveTotalSec,
          );

          final now = cursor.seconds;
          final nearPlayhead =
              plan.keepStartSec <= now + 90 && plan.keepEndSec >= now - 15;
          if (remaining.isNotEmpty &&
              (batchesProcessed <= 4 ||
                  batchesSincePredict >= 4 ||
                  nearPlayhead)) {
            await runIncrementalHead(isFinalPass: false, work: work);
          }
        } catch (_) {
          // Native cancellation may return a PlatformException. A preempted
          // window stays pending and never consumes a retry.
          if (!work.isCancelled) rethrow;
        } finally {
          activePlan = null;
          step = null;
          work.cancel();
        }
      }

      if (cancel.isCancelled || gen != _jobGeneration || isPlayerDisposed()) {
        return;
      }
      final coverage = cache.totalBins > 0
          ? cache.filledBinsCount / cache.totalBins
          : 0.0;
      final complete = !missedAudio && coverage >= 0.90;
      if (complete) {
        await runIncrementalHead(isFinalPass: true, work: cancel);
      } else {
        // No more audio can extend these islands. Drain each pending island
        // once, keeping the streaming guard at either side of a failed slice.
        for (final bin in cache.pendingPredictions.toList()) {
          if (!cache.pendingPredictions.contains(bin)) continue;
          await runIncrementalHead(
            isFinalPass: false,
            work: cancel,
            focus: bin * sponsorV2StepSec,
            exhausted: true,
          );
          cancel.throwIfCancelled();
          if (isPlayerDisposed()) return;
        }
      }
      cancel.throwIfCancelled();
      if (isPlayerDisposed()) return;
      final finalSegments = cache.stabilizedSegments
          .where(keepPrediction)
          .toList();
      if (complete) {
        if (Pref.sbAutoSaveHit && finalSegments.isNotEmpty) {
          await onAutoSave(
            finalSegments,
            () =>
                !cancel.isCancelled &&
                gen == _jobGeneration &&
                !isPlayerDisposed(),
          );
        }
        cancel.throwIfCancelled();
        if (isPlayerDisposed()) return;
        await SbDatabase.instance.recordAiScannedVideo();
        cancel.throwIfCancelled();
        await onScanComplete(modelKey);
      }

      cancel.throwIfCancelled();
      final finishedScannedSec = cache.scannedSec;
      _activeCache = null;

      status.value = status.value.copyWith(
        phase: complete ? SbEnginePhase.completed : SbEnginePhase.error,
        scannedSec: complete ? effectiveTotalSec : finishedScannedSec,
        totalSec: effectiveTotalSec,
        detail: audioInterrupted
            ? '音频读取中断，请重新识别'
            : !complete
            ? '部分音频读取失败，请重新识别'
            : finalSegments.isEmpty
            ? ''
            : '发现 ${finalSegments.length} 个片段',
      );
      if (complete && !isPlayerDisposed()) onCompleted(status.value);
    } on SbWriteSuperseded {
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
    required _MediaFeatureCache cache,
    required double effectiveTotalSec,
    required double Function() playheadSec,
    required CancelToken cancel,
    required int generation,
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

      stage(0.50 + 0.42 * (++encoded / dspOut.chunks.length), '正在分析音频');
      final playhead = playheadSec();
      final (lead, _, _) = _bufferAt(cache.filledMask4Hz, playhead);
      final isCatchUp =
          lead < 120.0 ||
          (playhead >= chunk.keepStartSec - 15.0 &&
              playhead <= chunk.keepEndSec + 60.0);
      final cooldown = _computeCooldownMs(
        chunkSec: chunk.keepEndSec - chunk.keepStartSec,
        elapsedMs: stopwatch.elapsedMilliseconds,
        throttle: SbThrottleMode.fromCode(Pref.sbThrottleMode),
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

    return cache.writeBins(
      keepStartBin: dspOut.keepStartBin,
      keepEndBin: dspOut.keepEndBin,
      localFeats: localFeats,
      localAcoustic: dspOut.localAcoustic,
    );
  }

  Future<({Float32List encoderOut, int outFrames, int hiddenDim})>
  _runEncoderChunk(Float32List feats, int numFrames) async {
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
    final outputs = await _ort.run(_encoderSession!, [speech, lengths]);
    final encVal = outputs['encoder_out'];
    if (encVal == null || encVal.shape.length != 3 ||
        encVal.shape[0] != 1 || encVal.shape[1] <= 0 ||
        encVal.shape[2] != senseVoiceHiddenDim ||
        encVal.data.length != encVal.shape[1] * senseVoiceHiddenDim) {
      throw const FormatException('编码器输出维度不匹配');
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
    required _MediaFeatureCache cache,
    required CancelToken work,
    required int b0,
    required int b1,
    required double totalDurationSec,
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

    final mask = Float32List(numSteps);
    bool hasGap = false;
    for (int i = 0; i < numSteps; i++) {
      final v = cache.filledMask4Hz[startBin + i].toDouble();
      mask[i] = v;
      if (v == 0) hasGap = true;
    }

    Float32List sliceFeats;
    Float32List sliceAcoustic;
    if (hasGap) {
      sliceFeats = Float32List.fromList(
        Float32List.sublistView(
          cache.feats4Hz,
          startBin * senseVoiceHiddenDim,
          endBin * senseVoiceHiddenDim,
        ),
      );
      sliceAcoustic = Float32List.fromList(
        Float32List.sublistView(
          cache.acoustic4Hz,
          startBin * acousticFeatDim,
          endBin * acousticFeatDim,
        ),
      );
      final maskCopy = Float32List.fromList(mask);
      forwardBackwardFillRows(sliceFeats, mask, numSteps, senseVoiceHiddenDim);
      forwardBackwardFillRows(
        sliceAcoustic,
        maskCopy,
        numSteps,
        acousticFeatDim,
      );
    } else {
      sliceFeats = Float32List.sublistView(
        cache.feats4Hz,
        startBin * senseVoiceHiddenDim,
        endBin * senseVoiceHiddenDim,
      );
      sliceAcoustic = Float32List.sublistView(
        cache.acoustic4Hz,
        startBin * acousticFeatDim,
        endBin * acousticFeatDim,
      );
    }

    final offsetSec = startBin * sponsorV2StepSec;
    final headOut = await _runSlidingWindowHead(
      job: work,
      feats: sliceFeats,
      acoustic: _headHasAcoustic ? sliceAcoustic : null,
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
    required CancelToken job,
    required Float32List feats,
    required Float32List? acoustic,
    required int numSteps,
    required double offsetSec,
    required double totalDurationSec,
  }) async {
    job.throwIfCancelled();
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
      job.throwIfCancelled();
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

    final outputs = await _ort.run(_headSession!, feeds);
    final frameVal = outputs['frame_probs'];
    final classes = modelCategories.length;
    final expected = numSteps * classes;
    if (frameVal == null || frameVal.data.length != expected ||
        frameVal.data.any((v) => !v.isFinite) ||
        (outputs['boundary_probs']?.data.length ?? expected * 2) != expected * 2 ||
        (outputs['offset_preds']?.data.length ?? expected * 2) != expected * 2 ||
        (outputs['video_probs']?.data.length ?? classes) != classes) {
      throw const FormatException('识别模型输出无效');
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
