part of 'sb_ai_engine.dart';

typedef _UpdateSegments = Future<void> Function(
  List<SbPredictedSegment>,
  String,
  SbCore?,
  bool,
  bool Function(),
);

/// Per-run state. Sessions live on the engine; only this object owns window
/// selection, seek preemption, prediction cadence and end-of-scan decisions.
class _SbScanJob {
  _SbScanJob({
    required this.engine,
    required this.bvid,
    required this.cid,
    required this.durationMs,
    required this.cancel,
    required this.gen,
    required this.fetcher,
    required this.cursor,
    required this.forceRescan,
    required this.keepPrediction,
    required this.isPlayerDisposed,
    required this.onCompleted,
    required this.onSegmentsUpdated,
  });

  final SbAiEngine engine;
  final String bvid;
  final int cid, durationMs, gen;
  final bool forceRescan;
  final CancelToken cancel;
  final SbAudioStreamFetcher fetcher;
  final SbScanCursor cursor;
  final bool Function(SbPredictedSegment) keepPrediction;
  final bool Function() isPlayerDisposed;
  final void Function(SbEngineStatus) onCompleted;
  final _UpdateSegments onSegmentsUpdated;
  final policy = SbPolicy(Pref.sbSponsorThreshold, Pref.sbOtherThreshold);
  final smart = SbSmartThrottle();
  final remaining = <int>{};
  final failCounts = <int, int>{};
  final elapsed = Stopwatch();
  late final String modelKey;
  late final List<SbAudioSlicePlan> plans;
  late final SbFeatureCache cache;
  late final double initialScanned;
  CancelToken? step;
  SbAudioSlicePlan? activePlan;
  (int, int)? lastWrittenRange;
  int batchesProcessed = 0, batchesSincePredict = 0;
  bool holding = false, missedAudio = false, audioInterrupted = false;
  Rx<SbEngineStatus> get status => engine.status;
  double get totalDurationSec => durationMs / 1000.0;
  String get sessionTag => '${bvid}_${cid}_$gen';
  bool current() =>
      !cancel.isCancelled &&
      gen == engine._jobGeneration &&
      !isPlayerDisposed();

  void seek(SbSeekTarget position) {
    if (!current()) return;
    cursor.commit(position);
    smart.reset();
    final window = step;
    if (window == null ||
        window.isCancelled ||
        activePlan?.contains(cursor.seconds) == true) {
      if (status.value.smartSpeed != smart.speed) {
        status.value = status.value.copyWith(smartSpeed: smart.speed);
      }
      return;
    }

    // Only preempt this window. The session, SIDX, completed ranges and
    // playback's own requests all outlive a seek.
    window.cancel();
    unawaited(SbAudioStreamFetcher.cancelNativeDecode());
    unawaited(engine._ort.cancelRun());
    status.value = status.value.copyWith(
      phase: SbEnginePhase.scanning,
      scannedSec: engine._activeCache?.scannedSec ?? 0,
      smartSpeed: smart.speed,
      detail: '正在定位音频 ${SbAiEngine._fmtTime(cursor.seconds)}',
    );
  }

  Future<void> run() async {
    if (SbDevice.dev) {
      await _yieldIfBusy();
      if (!current()) return;
    }
    final profile = await _bindModel();
    if (profile == null || !current()) return;
    modelKey = profile;
    status.value = SbEngineStatus(
      phase: SbEnginePhase.scanning,
      forceRescan: forceRescan,
      bvid: bvid,
      cid: cid,
      scannedSec: engine._activeCache?.scannedSec ?? 0,
      totalSec: totalDurationSec,
      activeTier: engine._loadedTier ?? SbModelTier.lite,
      detail: '正在准备音频分段...',
    );

    plans = await fetcher.preparePlans(
      videoDurationSec: totalDurationSec,
      batchDurationSec: 30.0,
      overlapFragments: 1,
    );
    if (cancel.isCancelled ||
        gen != engine._jobGeneration ||
        isPlayerDisposed()) {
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
    await _prepareCache();
    if (!current()) return;
    cache.refillGeneration = gen;
    cache.refill = _refill;
    try {
      if (cache.stabilizedSegments.isNotEmpty && remaining.isNotEmpty) {
        await onSegmentsUpdated(
          cache.stabilizedSegments.where(keepPrediction).toList(),
          modelKey,
          null,
          false,
          current,
        );
      }
      await _scan();
      if (current()) await _finish();
    } finally {
      if (cache.refillGeneration == gen) cache.refill = null;
    }
  }

  Future<bool> _completed(String profile) async {
    if (forceRescan ||
        !await SbDatabase.instance.isAiScanComplete(
          bvid: bvid,
          cid: cid,
          modelKey: profile,
        ))
      return false;
    if (current()) {
      status.value = status.value.copyWith(
        phase: SbEnginePhase.completed,
        detail: '',
        scannedSec: totalDurationSec,
      );
      onCompleted(status.value);
    }
    return true;
  }

  Future<String?> _bindModel() async {
    final lowBattery = !forceRescan && await engine._shouldPauseForLowBattery();
    if (cancel.isCancelled || isPlayerDisposed()) return null;
    return SbModelManager.instance.withActiveModel<String?>((
      paths,
      key,
      info,
    ) async {
      final scanProfile = policy.profile(key);
      cancel.throwIfCancelled();
      if (await _completed(scanProfile)) return null;
      cancel.throwIfCancelled();
      if (lowBattery) {
        status.value = status.value.copyWith(
          phase: SbEnginePhase.paused,
          lowBattery: true,
          detail: '电量低于 ${SbAiEngine._batteryThreshold}%，已暂停自动识别',
        );
        return null;
      }
      final active = await SbModelManager.instance.openSessions(
        paths: paths,
        key: key,
        info: info,
        cancelled: () => cancel.isCancelled || isPlayerDisposed(),
        open: (candidatePaths, candidateKey, candidateInfo) {
          engine._boundInfo = candidateInfo;
          return engine._ensureModelsLoaded(
            candidatePaths,
            candidateKey,
            candidateInfo,
            SbThrottleMode.fromCode(Pref.sbThrottleMode),
            cancel,
          );
        },
      );
      final resolved = policy.profile(active.key);
      if (resolved != scanProfile && await _completed(resolved)) return null;
      return resolved;
    });
  }

  Future<void> _prepareCache() async {
    final trackStart = plans.first.keepStartSec;
    final trackEnd = plans.last.keepEndSec;
    SbAudioTimeline.checkTrack(trackStart, trackEnd, totalDurationSec);
    final totalBins = math.max(1, (totalDurationSec * sponsorV2Hz).ceil());

    final layout = [for (final p in plans) (p.keepStartSec, p.keepEndSec)];
    final existing = engine._activeCache;
    if (!forceRescan &&
        existing != null &&
        existing.bvid == bvid &&
        existing.cid == cid &&
        existing.modelKey == modelKey &&
        existing.layout.length == layout.length &&
        layout.indexed.every((e) => existing.layout[e.$1] == e.$2) &&
        existing.totalDurationSec == totalDurationSec) {
      cache = existing;
    } else {
      cache = SbFeatureCache(
        bvid: bvid,
        cid: cid,
        modelKey: modelKey,
        totalBins: totalBins,
        totalDurationSec: totalDurationSec,
      );
      cache.layout = layout;
      cache.setTrack(trackStart, trackEnd);
      engine._activeCache = cache;
      if (!forceRescan) {
        final ranges = await SbDatabase.instance.evaluatedRanges(
          bvid,
          cid,
          modelKey,
        );
        cancel.throwIfCancelled();
        // The old core schedules playback but cannot substitute for tensors.
        // Re-read both sides of every open seam before allowing completion.
        for (final range in ranges) {
          final start = range.startMs == 0 ? 0 : range.startMs + 120000;
          final end = range.endMs >= durationMs
              ? durationMs
              : range.endMs - 120000;
          // Revalidate the two actual edges before trusting coverage on
          // a reopened track. Do not infer priming/padding from old results.
          final a = math.max(
            (start / 250).ceil(),
            (plans.first.keepEndSec * sponsorV2Hz).ceil(),
          );
          final b = math.min(
            end ~/ 250,
            (plans.last.keepStartSec * sponsorV2Hz).floor(),
          );
          if (a < b) cache.remember(a, b);
        }
      }
    }

    for (int i = 0; i < plans.length; i++) {
      final p = plans[i];
      final checkEnd = math.min(totalDurationSec, p.keepEndSec);
      if (cache.needsEdge(p.isFirst, p.isLast) ||
          !cache.isRangeCovered(p.keepStartSec, checkEnd)) {
        remaining.add(i);
      }
    }
    initialScanned = cache.scannedSec;
    elapsed.start();
  }

  Future<void> _refill(int start, int end) async {
    final work = step ?? cancel;
    for (final plan in plans) {
      work.throwIfCancelled();
      // Include a neighbouring bin for sub-bin SIDX/tfdt rounding.
      final a = math.max(
        start,
        math.max(cache.firstBin, (plan.keepStartSec * sponsorV2Hz).floor() - 1),
      );
      final b = math.min(
        end,
        math.min(cache.endBin, (plan.keepEndSec * sponsorV2Hz).ceil() + 1),
      );
      if (a >= b || cache.resident(a, b)) continue;
      final result = await engine._processAudioPlanIntoCache(
        fetcher: fetcher,
        plan: plan,
        sessionTag: sessionTag,
        cache: cache,
        effectiveTotalSec: totalDurationSec,
        playheadSec: () => cursor.seconds,
        cancel: work,
        generation: gen,
        smart: smart,
        restoring: true,
        onStage: (_, detail) {
          if (current() && !work.isCancelled)
            status.value = status.value.copyWith(
              detail: detail,
              smartSpeed: smart.speed,
            );
        },
      );
      work.throwIfCancelled();
      if (result == null) throw const HttpException('无法恢复音频特征');
    }
  }

  Future<void> _predictFinal(CancelToken work) async {
    final islands = <List<SbPredictedSegment>>[];
    int cursor = 0;
    while (cursor < cache.totalBins) {
      while (cursor < cache.totalBins && cache.filledMask4Hz[cursor] == 0) {
        cursor++;
      }
      if (cursor >= cache.totalBins) break;
      final (b0, b1) = SbAiEngine._findContiguousIsland(
        cache.filledMask4Hz,
        cursor,
        cursor + 1,
      );
      if (b1 - b0 > 4) {
        islands.add(
          await engine._predictHeadOnIsland(
            cache: cache,
            work: work,
            b0: b0,
            b1: b1,
            totalDurationSec: totalDurationSec,
            sponsorThreshold: policy.sponsor,
            otherThreshold: policy.other,
          ),
        );
        if (cancel.isCancelled || gen != engine._jobGeneration) return;
      }
      cursor = math.max(cursor + 1, b1);
    }
    cache.stabilizedSegments = finalizeSbIslands(islands);
    batchesSincePredict = 0;
  }

  Future<void> _predict({
    required CancelToken work,
    double? focus,
    bool exhausted = false,
  }) async {
    if (!current()) return;
    final bin = focus == null
        ? null
        : sbLandingBin(cache.filledMask4Hz, (focus * sponsorV2Hz).floor());
    if (focus != null && bin == null) return;
    final seed = bin == null ? lastWrittenRange : (bin, bin + 1);
    if (seed == null) return;
    final (b0, b1) = SbAiEngine._findContiguousIsland(
      cache.filledMask4Hz,
      seed.$1,
      seed.$2,
    );
    bool inIsland(int bin) => bin >= b0 && bin < b1;
    if (b1 - b0 <= 4 || !cache.pendingPredictions.any(inIsland)) return;

    final (predictStart, predictEnd) = sbHeadWindow(b0, b1, seed.$1);
    bool inPredictedRange(int bin) => bin >= predictStart && bin < predictEnd;
    if (!cache.pendingPredictions.any(inPredictedRange)) return;

    // Incremental inference only revisits the newest head window. The
    // completed pass below still covers every island with the full model
    // sliding-window path.
    final islandStart = math.max(
      cache.audioStartSec,
      predictStart * sponsorV2StepSec,
    );
    final islandEnd = math.min(
      cache.audioEndSec,
      predictEnd * sponsorV2StepSec,
    );
    final hasUnfinishedRight = islandEnd < cache.audioEndSec - 5.0;
    final hasUnfinishedLeft = islandStart > cache.audioStartSec + 5.0;
    if (!exhausted &&
        (hasUnfinishedLeft || hasUnfinishedRight) &&
        (islandEnd - islandStart) < SbAiEngine._minUnfinishedIslandSec) {
      return;
    }

    final incoming = await engine._predictHeadOnIsland(
      cache: cache,
      work: work,
      b0: predictStart,
      b1: predictEnd,
      totalDurationSec: totalDurationSec,
      sponsorThreshold: policy.sponsor,
      otherThreshold: policy.other,
    );
    if (work.isCancelled ||
        gen != engine._jobGeneration ||
        isPlayerDisposed()) {
      return;
    }
    if (b1 == predictEnd) {
      smart.observe(
        islandEnd,
        hasUnfinishedRight &&
            incoming.any((segment) => segment.endSec >= islandEnd - 10),
      );
    }
    final leftGuard = predictStart > b0
        ? 90
        : hasUnfinishedLeft
        ? 10
        : 0;
    final rightGuard = predictEnd < b1
        ? 90
        : hasUnfinishedRight
        ? 10
        : 0;
    final core = (
      startMs: ((islandStart + leftGuard) * 1000).round(),
      endMs: ((islandEnd - rightGuard) * 1000).round(),
    );
    bool inside(SbPredictedSegment s) => sbInsideCore(
      (s.startSec * 1000).round(),
      (s.endSec * 1000).round(),
      core,
    );
    final outside = cache.stabilizedSegments.where((s) => !inside(s)).toList();
    final updated =
        stabilizeStreamingSegments(
              existing: cache.stabilizedSegments.where(inside).toList(),
              incoming: incoming.where(inside).toList(),
              islandStart: b0 * sponsorV2StepSec,
              islandEnd: math.min(totalDurationSec, b1 * sponsorV2StepSec),
              totalDuration: totalDurationSec,
              isFinalPass: false,
              minUnfinishedIslandSec: exhausted
                  ? 0.0
                  : SbAiEngine._minUnfinishedIslandSec,
            )
            .where(
              (s) => !outside.any(
                (other) =>
                    other.category == s.category &&
                    other.actionType == s.actionType &&
                    other.startSec < s.endSec &&
                    other.endSec > s.startSec,
              ),
            )
            .toList();
    cache.stabilizedSegments = [...outside, ...updated]
      ..sort((a, b) => a.startSec.compareTo(b.startSec));
    if (core.startMs < core.endMs) {
      await onSegmentsUpdated(
        cache.stabilizedSegments.where(keepPrediction).toList(),
        modelKey,
        core,
        false,
        current,
      );
    }
    cache.pendingPredictions.removeWhere(inPredictedRange);
    batchesSincePredict = 0;
  }

  // Only an active automatic job samples pressure. Page exit cancels the wait;
  // a seek updates the same cursor without losing partial coverage.
  final _pressureClock = Stopwatch();
  Future<void> _yieldIfBusy() async {
    if (!SbDevice.dev || forceRescan || !SbDevice.instance.protectDevice) return;
    if (_pressureClock.isRunning && _pressureClock.elapsed < const Duration(seconds: 5)) return;
    var waiting = false;
    while (current() && SbDevice.instance.protectDevice) {
      final pressure = await engine._ort.devicePressure();
      if (!current()) return;
      if (pressure != 'thermal' && pressure != 'memory') break;
      if (pressure == 'memory' && engine._triedNnapi && engine._encoderSession != null) {
        engine._encoderSession!.backend = '内存不足，已切换到 CPU';
        engine.acceleration.value = engine._encoderSession!.backend;
      }
      waiting = true;
      elapsed.stop();
      status.value = status.value.copyWith(
        phase: SbEnginePhase.paused,
        detail: pressure == 'thermal' ? '设备温度过高，降温后继续' : '可用内存不足，稍后继续',
      );
      await SbAiEngine._interruptibleSleep(const Duration(seconds: 8), cancel);
    }
    if (waiting && current()) {
      status.value = status.value.copyWith(phase:SbEnginePhase.scanning,detail:'正在恢复识别');
    }
    _pressureClock..reset()..start();
  }

  Future<void> _scan() async {
    while (remaining.isNotEmpty) {
      if (cancel.isCancelled ||
          gen != engine._jobGeneration ||
          isPlayerDisposed()) {
        return;
      }
      if (SbDevice.dev) {
        await _yieldIfBusy();
        if (!current()) return;
      }
      final delay = cursor.settleDelay;
      if (delay > Duration.zero) {
        await SbAiEngine._interruptibleSleep(delay, cancel);
        continue;
      }

      final moved = cursor.hasSeek;
      if (moved) holding = false;
      final playhead = cache.audioPosition(cursor.takePlayhead());
      final lookahead = forceRescan ? 0 : Pref.sbLookaheadMinutes;
      final (lead, context, end) = lookahead > 0
          ? SbAiEngine._bufferAt(cache.filledMask4Hz, playhead)
          : (0.0, 0.0, playhead);
      final nextIdx = nextSbWindow(
        plans: plans,
        pending: remaining,
        playhead: playhead,
        leadSec: lead,
        contextSec: context,
        islandEndSec: end,
        targetSec: lookahead * 60.0,
        minContextSec: SbAiEngine._minUnfinishedIslandSec,
        holding: holding,
      );

      final work = cancel.child();
      step = work;
      try {
        // Playback can enter a pending island without a seek while holding.
        if ((moved || nextIdx == null) && cache.pendingPredictions.isNotEmpty) {
          await _predict(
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
            totalSec: totalDurationSec,
            detail:
                missedAudio &&
                    lead < lookahead * 60 &&
                    context < SbAiEngine._minUnfinishedIslandSec
                ? '部分音频读取失败，随播放继续'
                : lead <= 0
                ? '已扫描到片尾，随播放继续'
                : SbEngineStatus.aheadDetail(lead),
          );
          await SbAiEngine._interruptibleSleep(
            const Duration(seconds: 1),
            work,
          );
          continue;
        }

        holding = false;
        elapsed.start();
        await _readNext(nextIdx, work);
        if (audioInterrupted) return;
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
  }

  Future<void> _readNext(int nextIdx, CancelToken work) async {
    final plan = plans[nextIdx];
    activePlan = plan;
    (int, int)? written;
    try {
      written = await engine._processAudioPlanIntoCache(
        fetcher: fetcher,
        plan: plan,
        sessionTag: sessionTag,
        cache: cache,
        effectiveTotalSec: totalDurationSec,
        playheadSec: () => cursor.seconds,
        cancel: work,
        generation: gen,
        smart: smart,
        onStage: (scanned, detail) {
          if (work.isCancelled) return;
          status.value = status.value.copyWith(
            phase: SbEnginePhase.scanning,
            scannedSec: math.min(totalDurationSec, scanned),
            smartSpeed: smart.speed,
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
          gen != engine._jobGeneration ||
          isPlayerDisposed())
        rethrow;
      audioInterrupted = true;
      missedAudio = true;
      return;
    } on Exception catch (error, stack) {
      work.throwIfCancelled();
      if (error is! IOException &&
          error is! TimeoutException &&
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
      if (fails >= SbAiEngine._maxAudioAttempts) {
        logger.w(
          '音频分片 $nextIdx 读取失败：${error.runtimeType}',
          stackTrace: stack,
        );
        remaining.remove(nextIdx);
        missedAudio = true;
      } else {
        await SbAiEngine._interruptibleSleep(
          const Duration(milliseconds: 1200),
          work,
        );
      }
      return;
    }

    if (isPlayerDisposed()) return;
    remaining.remove(nextIdx);
    batchesProcessed++;
    lastWrittenRange = written;
    await _retainWindows(written, work);
    batchesSincePredict++;
    status.value = status.value.copyWith(
      phase: SbEnginePhase.scanning,
      scannedSec: cache.scannedSec,
      speedMultiplier:
          (cache.scannedSec - initialScanned) *
          1000 /
          math.max(1, elapsed.elapsedMilliseconds),
      totalSec: totalDurationSec,
    );

    final now = cursor.seconds;
    final nearPlayhead =
        plan.keepStartSec <= now + 90 && plan.keepEndSec >= now - 15;
    if (remaining.isNotEmpty &&
        (batchesProcessed <= 4 || batchesSincePredict >= 4 || nearPlayhead)) {
      await _predict(work: work);
    }
  }

  Future<void> _retainWindows((int, int) written, CancelToken work) async {
    // Cache only canonical complete windows (not a moving tail). Their
    // compact outputs survive eviction and retain the original weights.
    final first = math.max(
      0,
      ((written.$1 - cache.firstBin - sbWindowBins + 1) / sbStrideBins).ceil(),
    );
    for (
      int start = cache.firstBin + first * sbStrideBins;
      start < written.$2;
      start += sbStrideBins
    ) {
      final end = start + sbWindowBins;
      if (end > cache.endBin ||
          cache.fixedHeads.containsKey(start) ||
          !cache.isRangeCovered(start / 4, end / 4) ||
          !cache.resident(start, end))
        continue;
      await engine._runPagedSlidingWindowHead(
        job: work,
        cache: cache,
        startBin: start,
        numSteps: sbWindowBins,
        offsetSec: start / 4,
        totalDurationSec: totalDurationSec,
      );
    }
  }

  Future<void> _finish() async {
    final complete = !missedAudio && cache.complete;
    if (complete) {
      await _predictFinal(cancel);
    } else {
      // No more audio can extend these islands. Drain each pending island
      // once, keeping the streaming guard at either side of a failed slice.
      for (final bin in cache.pendingPredictions.toList()) {
        if (!cache.pendingPredictions.contains(bin)) continue;
        await _predict(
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
      await onSegmentsUpdated(finalSegments, modelKey, null, true, current);
      cancel.throwIfCancelled();
      if (isPlayerDisposed()) return;
      try {
        await SbDatabase.instance.recordAiScannedVideo();
      } catch (error, stack) {
        logger.w('无法更新扫描统计', error: error, stackTrace: stack);
      }
    }

    cancel.throwIfCancelled();
    final finishedScannedSec = cache.scannedSec;
    engine._activeCache = null;

    status.value = status.value.copyWith(
      phase: complete ? SbEnginePhase.completed : SbEnginePhase.error,
      scannedSec: complete ? totalDurationSec : finishedScannedSec,
      totalSec: totalDurationSec,
      detail: audioInterrupted
          ? '音频读取中断，请重新识别'
          : !complete
          ? '部分音频读取失败，请重新识别'
          : finalSegments.isEmpty
          ? ''
          : '发现 ${finalSegments.length} 个片段',
    );
    if (complete && !isPlayerDisposed()) onCompleted(status.value);
  }
}
