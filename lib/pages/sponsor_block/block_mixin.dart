import 'dart:async' show StreamSubscription, Timer, unawaited;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:PiliPlus/common/widgets/progress_bar/segment_progress_bar.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/models_new/video/video_play_info/view_point.dart';
import 'package:PiliPlus/pages/sponsor_block/results.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_hybrid.dart';
import 'package:PiliPlus/services/sponsor_block/sb_playback_binding.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:collection/collection.dart';
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:synchronized/synchronized.dart';

part 'hybrid_playback.dart';
part 'scan_updates.dart';

mixin BlockConfigMixin {
  int? nativePositionFor(String bvid, int cid) => null;
  SbSeekTarget? initialSeekFor(String bvid, int cid) => null;
  Stream<SbSeekTarget> seeksFor(String bvid, int cid) =>
      const Stream<SbSeekTarget>.empty();

  late final pgcSkipType = Pref.pgcSkipType;
  late final enablePgcSkip = pgcSkipType != SkipType.disable;
  bool get enableSponsorBlock => Pref.enableSponsorBlock;
  bool get enableBlock => enableSponsorBlock || enablePgcSkip;
  late var blockColor = Pref.blockColor;
  late var blockLimit = Pref.blockLimit * 1000;
  late var blockSettings = Pref.blockSettings;

  void reloadBlockRules() {
    blockColor = Pref.blockColor;
    blockLimit = Pref.blockLimit * 1000;
    blockSettings = Pref.blockSettings;
  }

  Color _getColor(SegmentType segment) => blockColor[segment.index];
}

mixin BlockMixin on GetxController {
  SbDevice get sbDevice => SbDevice.instance;
  bool get sbCanQuery => false;
  int? sbCreatorFor(String bv) => null;
  bool sbIsRecent(String bv) => false;
  SbHybrid? _hybrid;
  late final VoidCallback _deviceListener = _settingsChanged;
  StreamSubscription<SbSeekTarget>? _reviewSeeks;
  final sbCommunityStatus = ''.obs;
  final sbCreator = Rxn<int>();
  final sbManualOnly = false.obs;
  final sbChapterHints = <SbChapter>[].obs;
  int? _lastBlockPos;
  BlockConfigMixin get blockConfig;
  final _playback = SbPlaybackBinding();
  StreamSubscription<Duration>? get blockListener => _playback.listener;
  bool get ownsSkipPlayer => true;
  bool get canSkipPosition => true;
  bool get _canListen => !isClosed && !sbPageClosed && ownsSkipPlayer;
  late final List<SegmentModel> _segmentList = <SegmentModel>[];
  late final List<SegmentItemModel> _rawItems = <SegmentItemModel>[];
  late final RxList<Segment> segmentProgressList = <Segment>[].obs;
  final sbSegmentListRx = <SegmentModel>[].obs;
  final _localStatus = const SbEngineStatus().obs;
  final _dismissed = <SegmentModel>[];
  final _writes = Lock();
  final _editing = <String, Object>{};
  final _resetting = false.obs;
  final RxBool _manualScanPaused = false.obs;
  final _databaseOnly = Pref.sbDatabaseOnly.obs;
  // UI capability, not a persisted change to the model selected on Android.
  bool get sbDatabaseOnly => _databaseOnly.value || !Platform.isAndroid;
  bool _pausedRescan = false;
  bool get sbScanManuallyPaused => _manualScanPaused.value;
  bool get canPauseSbScan =>
      sbScanManuallyPaused ||
      sbStatus.phase.isActive ||
      (sbStatus.phase == SbEnginePhase.paused && !sbStatus.lowBattery);
  final _clearing = false.obs;
  bool get sbResetting => _resetting.value || _clearing.value;
  StreamSubscription<SbDataChange>? _dataSubscription;
  int _dataRevision = 0;
  Object get sbListIdentity => _scan;
  SegmentModel? _preview;
  Object _sbOwner = Object();
  bool sbPageClosed = false;
  int _binding = 0;
  // Only a completed job may provide a key. Editing an item can consume
  // that fact, but cannot create one or switch it to the current preference.
  // Local-only results also have an identity; null is never a valid generation.
  Object _scan = Object();
  bool _currentScan(Object scan) =>
      identical(scan, _scan) && !isClosed && !sbPageClosed;
  String? _completedKey;

  Future<void> _recordIfSettled(Object scan) async {
    final key = _completedKey;
    bool valid() =>
        _currentScan(scan) &&
        !sbResetting &&
        _editing.isEmpty &&
        !_rawItems.any(_isLive);
    if (key == null || !valid()) return;
    try {
      final durable = await SbDatabase.instance.querySegments(
        bvid: _sbBvid!,
        cid: _sbCid!,
      );
      if (!valid() || durable.any(_isAi)) return;
      await SbDatabase.instance.markAiScanComplete(
        bvid: _sbBvid!,
        cid: _sbCid!,
        modelKey: key,
        valid: valid,
      );
      if (_currentScan(scan)) _completedKey = null;
    } on SbWriteSuperseded {
      // The edit that won the race will re-evaluate the completion key.
    } catch (_) {
      if (_currentScan(scan)) SmartDialog.showToast('未能保存识别完成状态');
    }
  }

  bool confirmedSinglePart(String bvid, int cid) => false;

  bool _isCurrent(Object owner) =>
      !isClosed && !sbPageClosed && identical(_sbOwner, owner);

  void cancelActiveSbScanIfOwned() {
    sbPageClosed = true;
    _closeHybrid();
    cancelBlockListener();
    if (_sbBvid != null) SbAiEngine.instance.cancelForVideo(_sbOwner);
  }

  SbEngineStatus get sbStatus {
    if (sbDatabaseOnly && _localStatus.value.phase != SbEnginePhase.error) {
      return SbEngineStatus(
        phase: SbEnginePhase.databaseOnly,
        bvid: _sbBvid,
        cid: _sbCid,
      );
    }
    if (sbScanManuallyPaused)
      return SbEngineStatus(
        phase: SbEnginePhase.manualPaused,
        bvid: _sbBvid,
        cid: _sbCid,
        scannedSec: _localStatus.value.scannedSec,
        totalSec: _localStatus.value.totalSec,
        detail: '退出视频页后自动恢复扫描',
      );
    final st = SbAiEngine.instance.status.value;
    if (SbAiEngine.instance.owns(_sbOwner) &&
        _sbBvid != null &&
        st.bvid == _sbBvid &&
        st.cid == _sbCid)
      return st;
    return _localStatus.value;
  }

  bool get canRescanSbWithAi =>
      !sbDatabaseOnly &&
      !sbResetting &&
      sbHasAudioStream.value &&
      Platform.isAndroid &&
      isUgc &&
      !isFileSource &&
      blockConfig.enableSponsorBlock &&
      !sbPageClosed;

  bool get hasUnsavedLiveSbSegments =>
      sbSegmentListRx.any((s) => s.source == SbSegmentSource.aiLive.code);

  // 同一段在后续窗口中可能微调边界，按实际重合范围保留用户的修改。
  static bool _isLive(SegmentItemModel item) =>
      item.source == SbSegmentSource.aiLive.code;
  static bool _isAi(SegmentItemModel item) =>
      _isLive(item) ||
      item.source == SbSegmentSource.aiCache.code ||
      item.source == SbSegmentSource.aiPartial.code;

  bool get _hasBlockingLocalItems => _rawItems.any(
    (item) =>
        item.source == SbSegmentSource.legacy.code ||
        item.source == SbSegmentSource.manual.code ||
        item.source == SbSegmentSource.aiCache.code,
  );

  bool _allowedRange(int start, int end, [String? id]) {
    bool matches(int a, int b) => sbRangesOverlap(start, end, a, b);
    return !_dismissed.any(
          (s) => s.uuid == id || matches(s.segment.$1, s.segment.$2),
        ) &&
        !_rawItems.any(
          (s) =>
              s.source == SbSegmentSource.manual.code &&
              (s.uuid == id || matches(s.segment[0], s.segment[1])),
        );
  }

  bool _keepPrediction(SbPredictedSegment prediction) => _allowedRange(
    (prediction.startSec * 1000).round(),
    (prediction.endSec * 1000).round(),
  );

  bool _keepItem(SegmentItemModel item) =>
      !_editing.containsKey(item.uuid) &&
      _allowedRange(item.segment[0], item.segment[1], item.uuid);

  /// 当前视频是否命中了本地已保存记录
  final RxBool sbHitLocalDb = false.obs;
  final RxBool sbHasAudioStream = false.obs;

  String? _sbBvid;
  int? _sbCid;
  AudioItem? _sbAudioItem;
  String? _sbResolvedAudioUrl;

  Timer? _skipTimer;
  late final listKey = GlobalKey<AnimatedListState>();
  late final List<Object> listData = [];

  RxString? get videoLabel => null;
  Player? get player;
  bool get autoPlay;
  int? get timeLength;
  bool get preInitPlayer;
  int get currPosInMilliseconds;
  int get pendingStartMs => currPosInMilliseconds;
  bool get isFullScreen => false;

  bool get isUgc;
  bool get isFileSource => false;
  late final isBlock = isUgc || !blockConfig.enablePgcSkip;

  /// 是否在播放器顶栏显示空降助手按钮
  bool get showSbHeaderButton {
    final hasSegments = sbSegmentListRx.isNotEmpty;
    final hasAudio = sbHasAudioStream.value;
    final st = SbAiEngine.instance.status.value;
    if (isUgc && !blockConfig.enableSponsorBlock) return false;
    if (hasSegments || sbScanManuallyPaused) return true;
    if (st.bvid == _sbBvid &&
        st.cid == _sbCid &&
        (st.phase.isActive ||
            st.phase == SbEnginePhase.paused ||
            st.phase == SbEnginePhase.completed ||
            st.phase == SbEnginePhase.error)) {
      return true;
    }
    return Platform.isAndroid &&
        isUgc &&
        !isFileSource &&
        blockConfig.enableSponsorBlock &&
        hasAudio;
  }

  Future<void>? _sbQueryFuture;
  bool _awaitingPartInfo = false;

  // Audio playlists and UGC details can arrive after the initial exact lookup.
  // Never reset the page or interrupt a scan just to try the legacy fallback.
  void onSbPartInfoReady() {
    if (_hybrid != null) {
      final prior = sbManualOnly.value;
      _refreshCreator();
      if (prior != sbManualOnly.value) _projectAgain();
    }
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (!_awaitingPartInfo ||
        bvid == null ||
        cid == null ||
        !confirmedSinglePart(bvid, cid))
      return;
    _awaitingPartInfo = false;
    final owner = _sbOwner;
    final first = _sbQueryFuture;
    _sbQueryFuture = () async {
      await first;
      if (!_isCurrent(owner) || sbResetting || sbStatus.forceRescan) return;
      await _lookupSegments(owner, bvid, cid, singlePart: true, retry: true);
    }();
  }

  Future<void> querySponsorBlock({required String bvid, required int cid, bool onlineVideo = false}) {
    final future = _querySponsorBlock(bvid: bvid, cid: cid, onlineVideo: onlineVideo);
    _sbQueryFuture = future;
    return future;
  }

  Future<void> _querySponsorBlock({
    required String bvid,
    required int cid,
    required bool onlineVideo,
  }) async {
    if (sbPageClosed || isClosed) return;
    resetBlock();
    final owner = _sbOwner;
    _sbBvid = bvid;
    _sbCid = cid;

    _dataSubscription = SbDatabase.instance.changes.listen(_onDataChange);
    blockConfig.reloadBlockRules();
    if (onlineVideo && isUgc && !isFileSource) _bindHybrid(bvid,cid);
    final singlePart = confirmedSinglePart(bvid, cid);
    _awaitingPartInfo = !singlePart;
    await _lookupSegments(owner, bvid, cid, singlePart: singlePart);
    if (_isCurrent(owner) && _hybrid != null) {
      _hybrid!.localReady=true;
      _tryLookup();
    }
  }

  Future<void> _lookupSegments(
    Object owner,
    String bvid,
    int cid, {
    required bool singlePart,
    bool retry = false,
  }) async {
    final revision = _dataRevision;
    final result = await SponsorBlock.getSkipSegments(
      bvid: bvid,
      cid: cid,
      singlePart: singlePart,
    );
    if (!_isCurrent(owner) || revision != _dataRevision) return;
    if (retry &&
        (sbResetting ||
            sbStatus.forceRescan ||
            !confirmedSinglePart(bvid, cid)))
      return;
    switch (result) {
      case Success<List<SegmentItemModel>>(:final response):
        if (retry) {
          final additions = response
              .where(
                (row) =>
                    row.source == SbSegmentSource.legacy.code &&
                    row.cid != null &&
                    row.cid != cid.toString() &&
                    !_rawItems.any((e) => e.uuid == row.uuid) &&
                    _keepItem(row),
              )
              .toList();
          if (additions.isEmpty) return;
          if (_mixed || _hasBlockingLocalItems || _dismissed.isNotEmpty) {
            sbHitLocalDb.value = true;
            _replaceActiveSegments([..._rawItems, ...additions]);
            if (_localStatus.value.phase == SbEnginePhase.hitLocal) {
              _localStatus.value = _localStatus.value.copyWith(
                detail: '已匹配本地标记，共 ${_rawItems.length} 段',
              );
            }
            return;
          }
          _scan = Object();
          _completedKey = null;
          SbAiEngine.instance.cancelForVideo(owner);
          _rawItems.clear();
          _segmentList.clear();
          sbSegmentListRx.clear();
          segmentProgressList.clear();
        }
        final hasBlockingRows = response.any(
          (row) => row.source != SbSegmentSource.aiPartial.code,
        );
        sbHitLocalDb.value = hasBlockingRows;
        if (hasBlockingRows) {
          final firstSrc = SbSegmentSource.fromCode(
            response
                    .firstWhere(
                      (row) => row.source != SbSegmentSource.aiPartial.code,
                    )
                    .source ??
                SbSegmentSource.legacy.code,
          );
          _localStatus.value = SbEngineStatus(
            phase: SbEnginePhase.hitLocal,
            bvid: bvid,
            cid: cid,
            detail: '已匹配${firstSrc.badge}标记，共 ${response.length} 段',
          );
        }
        await handleSBData(response);
      case Error(:final code) when code != 404:
        _localStatus.value = SbEngineStatus(
          bvid: bvid,
          cid: cid,
          phase: SbEnginePhase.error,
          detail: '本地标记读取失败，请重试',
        );
        result.toast();
      default:
        if (!retry) sbHitLocalDb.value = false;
    }
  }

  /// 音轨解析完毕后绑定音频流；若本地无标记记录，自动启动本地流式识别
  Future<void> attachSbAudioStream({
    required String bvid,
    required int cid,
    required AudioItem? audioItem,
    required String? resolvedAudioUrl,
  }) async {
    if (isClosed || sbPageClosed) return;
    final owner = _sbOwner;
    final binding = ++_binding;
    bool stale() => !_isCurrent(owner) || binding != _binding;
    _sbBvid = bvid;
    _sbCid = cid;
    _sbAudioItem = audioItem;
    _sbResolvedAudioUrl = resolvedAudioUrl;
    final validAudio =
        audioItem != null &&
        resolvedAudioUrl != null &&
        resolvedAudioUrl.isNotEmpty;
    sbHasAudioStream.value = validAudio;

    if (!Platform.isAndroid ||
        !isUgc ||
        isFileSource ||
        !blockConfig.enableSponsorBlock ||
        !validAudio ||
        Pref.sbDatabaseOnly ||
        sbScanManuallyPaused) {
      return;
    }

    final query = _sbQueryFuture;
    if (query != null) await query;
    if (stale() || sbResetting) return;
    await _writes.synchronized(() {
      if (stale() || sbResetting) return;
      final st = sbStatus;
      final wasScanningThis = st.bvid == bvid && st.cid == cid && st.running;
      if (!wasScanningThis &&
          (_automaticCovered ||
              _localStatus.value.phase == SbEnginePhase.error))
        return;
      _triggerAiAnalysis(forceRescan: wasScanningThis && st.forceRescan);
    });
  }

  void _triggerAiAnalysis({required bool forceRescan}) {
    final bvid = _sbBvid;
    final cid = _sbCid;
    final audioItem = _sbAudioItem;
    final audioUrl = _sbResolvedAudioUrl;
    final owner = _sbOwner;
    if (!_isCurrent(owner) ||
        Pref.sbDatabaseOnly ||
        sbScanManuallyPaused ||
        !blockConfig.enableSponsorBlock)
      return;
    if (!forceRescan && _mixed) {
      final h = _hybrid!;
      if (!h.settled) {
        h.waitingBinding = _binding;
        _tryLookup();
        return;
      }
      if (_automaticCovered && !SbAiEngine.instance.owns(owner)) return;
    }
    final durMs = timeLength ?? 0;
    if (bvid == null ||
        cid == null ||
        audioItem == null ||
        audioUrl == null ||
        audioUrl.isEmpty ||
        durMs <= 0) {
      if (forceRescan) {
        SmartDialog.showToast('当前视频暂无可用音频分段');
      }
      return;
    }

    final scan = _scan = Object();
    _completedKey = null;
    _localStatus.value = const SbEngineStatus();
    unawaited(
      SbAiEngine.instance
          .startStreamingAnalysis(
            owner: owner,
            keepPrediction: _keepPrediction,
            bvid: bvid,
            cid: cid,
            durationMs: durMs,
            audioItem: audioItem,
            resolvedAudioUrl: audioUrl,
            // A requested start (defaultST) is not native confirmation of a seek.
            getPlayheadMs: () =>
                blockConfig.nativePositionFor(bvid, cid) ?? pendingStartMs,
            initialSeek: blockConfig.initialSeekFor(bvid, cid),
            seekEvents: blockConfig.seeksFor(bvid, cid),
            isPlayerDisposed: () =>
                !_isCurrent(owner) ||
                !_currentScan(scan) ||
                sbResetting ||
                Pref.sbDatabaseOnly ||
                !blockConfig.enableSponsorBlock,
            onCompleted: (state) {
              if (_currentScan(scan) && !sbResetting)
                _localStatus.value = state;
            },
            forceRescan: forceRescan,
            onModelFallback: () {
              if (!_currentScan(scan)) return;
              unawaited(
                _writes.synchronized(() async {
                  await _restoreStored(scan, bvid, cid);
                  if (_currentScan(scan) && !sbResetting)
                    _triggerAiAnalysis(forceRescan: forceRescan);
                }),
              );
            },
            onSegmentsUpdated:
                (predictions, profile, core, finalPass, current) =>
                    _receiveScan(
                      scan: scan,
                      bvid: bvid,
                      cid: cid,
                      durMs: durMs,
                      forceRescan: forceRescan,
                      predictions: predictions,
                      profile: profile,
                      core: core,
                      finalPass: finalPass,
                      current: current,
                    ),
          )
          .whenComplete(() async {
            if (forceRescan &&
                _currentScan(scan) &&
                !sbResetting &&
                sbStatus.phase != SbEnginePhase.completed) {
              await _writes.synchronized(() => _restoreStored(scan, bvid, cid));
            }
          }),
    );
  }

  /// Settle already accepted edits before admitting a new preview.
  Future<void> rescanWithAi() async {
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (!canRescanSbWithAi ||
        sbScanManuallyPaused ||
        bvid == null ||
        cid == null)
      return;
    if ((timeLength ?? 0) <= SbAiEngine.minDurationMs ||
        _sbAudioItem == null ||
        (_sbResolvedAudioUrl?.isEmpty ?? true)) {
      SmartDialog.showToast('音轨不可用或视频过短，未清除原有记录');
      return;
    }
    final owner = _sbOwner;
    final priorScan = _scan;
    _resetting.value = true;
    _binding++;
    _awaitingPartInfo = false;
    if (_hybrid case final h?) {
      h
        ..cancel()
        ..manualScan = true
        ..reply = null;
      h.ignored.clear();
      sbCommunityStatus.value = '';
      _projectAgain();
    }
    SbAiEngine.instance.cancelForVideo(owner);
    try {
      await _writes.synchronized(() async {
        if (!_isCurrent(owner) || !_currentScan(priorScan) || _clearing.value)
          return;
        _scan = Object();
        _dismissed.clear();
        _completedKey = null;
        _localStatus.value = const SbEngineStatus();
        // Re-open scan admission only after queued edits have settled.
        _resetting.value = false;
        SmartDialog.showToast('开始重新识别...');
        _triggerAiAnalysis(forceRescan: true);
      });
    } on SbWriteSuperseded {
      return;
    } catch (_) {
      if (_isCurrent(owner)) SmartDialog.showToast('无法重新识别，请重试');
    } finally {
      if (_isCurrent(owner)) _resetting.value = false;
    }
  }

  Future<void> toggleManualSbScanPause() async {
    if (!_manualScanPaused.value) {
      if (!canPauseSbScan || _sbBvid == null || _sbCid == null) return;
      final owner = _sbOwner;
      final current = sbStatus;
      _pausedRescan = current.forceRescan;
      _manualScanPaused.value = true;
      _binding++;
      _scan = Object();
      _completedKey = null;
      SbAiEngine.instance.pauseForVideo(owner);
      _localStatus.value = current.copyWith(phase: SbEnginePhase.manualPaused);
      if (_pausedRescan) {
        final scan = _scan, bvid = _sbBvid!, cid = _sbCid!;
        await _writes.synchronized(() => _restoreStored(scan, bvid, cid));
      }
      return;
    }

    final owner = _sbOwner, binding = _binding;
    final force = _pausedRescan;
    _pausedRescan = false;
    _manualScanPaused.value = false;
    if (_localStatus.value.phase == SbEnginePhase.manualPaused) {
      _localStatus.value = const SbEngineStatus();
    }
    await _sbQueryFuture;
    await _writes.synchronized(() {
      if (!_isCurrent(owner) ||
          binding != _binding ||
          sbScanManuallyPaused ||
          !canRescanSbWithAi ||
          _sbAudioItem == null ||
          (_sbResolvedAudioUrl?.isEmpty ?? true))
        return;
      if (!force &&
          (_automaticCovered ||
              _localStatus.value.phase == SbEnginePhase.error))
        return;
      _triggerAiAnalysis(forceRescan: force);
    });
  }

  void _onDataChange(SbDataChange change) {
    final owner = _sbOwner;
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (!_isCurrent(owner) || bvid == null || cid == null) return;
    final revision = ++_dataRevision;
    if (_hybrid case final h?) {
      final waiting=h.waitingBinding;
      h.reconfigure(sbDevice.networkRevision);
      if (change == SbDataChange.imported) h.waitingBinding = waiting;
      if (change == SbDataChange.clearing || change == SbDataChange.clearedAll || change == SbDataChange.clearedAi) {
        h.settled=true;
      }
      sbCommunityStatus.value='';
    }
    final modeChanged = change == SbDataChange.recognitionModeChanged;
    if (modeChanged) {
      _databaseOnly.value = Pref.sbDatabaseOnly;
      _pausedRescan = false;
      _scan = Object();
      _completedKey = null;
      _replaceActiveSegments(
        _rawItems
            .where(
              (item) =>
                  !_isLive(item) &&
                  item.source != SbSegmentSource.aiPartial.code,
            )
            .toList(),
        refreshingRules: true,
      );
      _removeStalePrompts(_segmentList);
    }
    if (change == SbDataChange.clearing) {
      _clearing.value = true;
      _binding++;
      _scan = Object();
      if (_hybrid != null) _projectAgain();
      _completedKey = null;
      SbAiEngine.instance.cancelForVideo(owner);
      return;
    }
    final cleared =
        change == SbDataChange.clearedAll ||
        change == SbDataChange.clearedAi ||
        change == SbDataChange.thresholdsChanged;
    if (change != SbDataChange.imported) {
      _clearing.value = false;
      _binding++;
      _localStatus.value = const SbEngineStatus();
    }
    if (cleared) {
      _dismissed.clear();
      final kept = change == SbDataChange.clearedAll
          ? <SegmentItemModel>[]
          : _rawItems.whereNot(_isAi).toList();
      sbHitLocalDb.value = kept.isNotEmpty;
      _replaceActiveSegments(kept, refreshingRules: true);
      _removeStalePrompts(_segmentList);
    }
    bool current() =>
        _isCurrent(owner) &&
        _sbBvid == bvid &&
        _sbCid == cid &&
        revision == _dataRevision;
    _sbQueryFuture = _writes.synchronized(() async {
      if (!current()) return;
      final result = await SponsorBlock.getSkipSegments(
        bvid: bvid,
        cid: cid,
        singlePart: confirmedSinglePart(bvid, cid),
      );
      if (!current()) return;
      if (result case Error(:final code) when code != 404) {
        _localStatus.value = SbEngineStatus(
          bvid: bvid,
          cid: cid,
          phase: SbEnginePhase.error,
          detail: '本地标记读取失败，请重试',
        );
        result.toast();
        return;
      }
      final rows = result is Success<List<SegmentItemModel>>
          ? result.response
          : <SegmentItemModel>[];
      final hasBlockingRows = rows.any(
        (item) => item.source != SbSegmentSource.aiPartial.code,
      );
      final newHit = hasBlockingRows && (_mixed
          ? !_hybrid!.localHit && _satisfiesLocal(rows)
          : !sbHitLocalDb.value);
      final stopAuto =
          newHit &&
          !sbStatus.forceRescan &&
          (sbStatus.running ||
              SbAiEngine.instance.owns(owner) &&
                  SbAiEngine.instance.hasActiveScan);
      if (stopAuto) {
        _scan = Object();
        _completedKey = null;
        SbAiEngine.instance.cancelForVideo(owner);
      }
      final live = stopAuto
          ? <SegmentItemModel>[]
          : _rawItems.where(_isLive).toList();
      sbHitLocalDb.value = hasBlockingRows;
      if (hasBlockingRows) {
        _localStatus.value = SbEngineStatus(
          phase: SbEnginePhase.hitLocal,
          bvid: bvid,
          cid: cid,
          detail: '已匹配本地标记，共 ${rows.length} 段',
        );
      } else if (_localStatus.value.phase == SbEnginePhase.hitLocal) {
        _localStatus.value = const SbEngineStatus();
      }
      _rawItems
        ..clear()
        ..addAll(rows);
      _lastBlockPos = null;
      _mergeScanResults(live, refreshingRules: true);
      _removeStalePrompts(_segmentList);
      if (_hybrid != null) {
        _hybrid!.localReady = true;
        _tryLookup();
      }
      if ((change == SbDataChange.thresholdsChanged || modeChanged) &&
          current() &&
          !_automaticCovered &&
          !sbScanManuallyPaused &&
          canRescanSbWithAi) {
        _triggerAiAnalysis(forceRescan: false);
      }
    });
  }

  void _removeStalePrompts(List<SegmentModel> current) {
    for (var i = listData.length - 1; i >= 0; i--) {
      final old = listData[i];
      if (old is! SegmentModel ||
          current.any(
            (s) =>
                s.uuid == old.uuid &&
                s.segment == old.segment &&
                s.segmentType == old.segmentType &&
                s.skipType == old.skipType,
          ))
        continue;
      listData.removeAt(i);
      listKey.currentState?.removeItem(
        i,
        (_, _) => const SizedBox.shrink(),
        duration: Duration.zero,
      );
    }
    if (listData.isEmpty) _stopSkipTimer();
  }

  void refreshSbRules() {
    if (isClosed || sbPageClosed) return;
    if (isUgc && !blockConfig.enableSponsorBlock) {
      resetBlock();
      return;
    }
    blockConfig.reloadBlockRules();
    if (_hybrid != null) {
      _settingsChanged();
    } else if (_rawItems.isNotEmpty) {
      _projectAgain();
    }
  }

  void _replaceActiveSegments(
    List<SegmentItemModel> list, {
    bool refreshingRules = false,
  }) {
    final skipped = sbSegmentListRx.where((s) => s.hasSkipped).toList();
    videoLabel?.value = '';
    _segmentList.clear();
    _rawItems.clear();
    segmentProgressList.clear();
    sbSegmentListRx.clear();
    handleSBData(list, refreshingRules: refreshingRules || _hybrid != null);
    final preview = _preview;
    if (preview != null) {
      _preview = _segmentList.firstWhereOrNull(
        (s) =>
            s.uuid == preview.uuid ||
            sbRangesOverlap(
              s.segment.$1,
              s.segment.$2,
              preview.segment.$1,
              preview.segment.$2,
            ),
      );
    }
    for (final s in sbSegmentListRx) {
      s.hasSkipped =
          s.hasSkipped ||
          skipped.any(
            (old) =>
                (old.uuid.isNotEmpty && old.uuid == s.uuid) ||
                ((_hybrid != null || old.source == SbSegmentSource.aiLive.code ||
                        old.source == SbSegmentSource.aiPartial.code) &&
                    old.segmentType == s.segmentType &&
                    sbRangesOverlap(
                      old.segment.$1,
                      old.segment.$2,
                      s.segment.$1,
                      s.segment.$2,
                    )),
          );
    }
  }

  void initSkip() {
    if (!_canListen || _segmentList.isEmpty) return;
    final bound = player;
    if (bound == null) return;
    _playback.bind(
      buffer: bound.stream.buffer,
      position: bound.stream.position,
      buffered: bound.state.buffer > Duration.zero,
      current: () => _canListen && identical(bound, player),
      onPosition: _onPosChanged,
    );
  }

  void _onPosChanged(Duration position) {
    if (!canSkipPosition) return;
    if (isUgc && !blockConfig.enableSponsorBlock) return;
    if (_hybrid != null) {
      final state=player?.state;
      if (state == null || !state.playing || state.buffering || _hybrid!.suspended) return;
    }
    final currentPos = position.inSeconds;
    if (currentPos != _lastBlockPos) {
      _lastBlockPos = currentPos;
      final msPos = position.inMilliseconds;
      final preview = _preview;
      if (preview != null && msPos >= preview.segment.$2) _preview = null;
      for (final SegmentModel item in _segmentList) {
        if (_preview != null && item.segment == _preview!.segment) continue;
        if (msPos >= item.segment.$1 && msPos < item.segment.$2) {
          if (item.automatic && _hybrid?.reviewing(item, msPos) == true) continue;
          if (item.fromCommunity && (!_mixed || _hybrid?.reply == null)) continue;
          switch (item.skipType) {
            case SkipType.alwaysSkip:
              onSkip(item);
              break;
            case SkipType.skipOnce:
              if (!item.hasSkipped) {
                item.hasSkipped = true;
                onSkip(item);
              }
              break;
            case SkipType.skipManually:
              if (!item.hasSkipped) {
                item.hasSkipped = true;
                onAddItem(item);
              }
              break;
            default:
              break;
          }
          break;
        } else {
          switch (item.skipType) {
            case .skipManually:
              item.hasSkipped = false;
            default:
          }
        }
      }
    }
  }

  Future<void> handleSBData(
    List<SegmentItemModel> list, {
    bool refreshingRules = false,
  }) async {
    if (isClosed || sbPageClosed) return;

    if (list.isNotEmpty || _hybrid != null) {
      try {
        _rawItems.addAll(list);
        final generation = _playback.generation;
        final bound = player;
        Future<void>? future;
        final h = _hybrid;
        final duration = h == null ? list.first.videoDuration ?? timeLength ?? 0 :
            h.duration > 0 ? h.duration : list.firstOrNull?.videoDuration ?? 0;
        final all = _playbackModels(list,duration.round());
        final models = all.where((s)=>blockConfig.blockSettings[s.segmentType.index].second != SkipType.disable).toList();
        sbSegmentListRx.assignAll([...sbSegmentListRx, ...all]..sort());

        for (final segmentModel in models) {
          _segmentList.add(segmentModel);
          if (segmentModel.segment == const (0, 0)) {
            final title = segmentModel.segmentType.title;
            final current = videoLabel?.value ?? '';
            if (!current.split('/').contains(title)) {
              videoLabel?.value =
                  '$current${current.isNotEmpty ? '/' : ''}$title';
            }
          }

          if (!refreshingRules &&
              !segmentModel.fromCommunity &&
              _canListen &&
              canSkipPosition &&
              blockListener == null &&
              autoPlay &&
              bound != null) {
            final currPos = currPosInMilliseconds;
            if (segmentModel.segment.contains(currPos) &&
                _hybrid?.reviewing(segmentModel, currPos) != true) {
              _lastBlockPos = currPos;
              switch (segmentModel.skipType) {
                case SkipType.alwaysSkip:
                case SkipType.skipOnce:
                  if (!isFileSource && bound.state.playing) {
                    segmentModel.hasSkipped = true;
                    future = onSkip(segmentModel);
                  } else {
                    _playback.whenPlaying(bound.stream.playing, () {
                      if (_canListen &&
                          canSkipPosition &&
                          identical(bound, player) &&
                          _segmentList.contains(segmentModel) &&
                          !segmentModel.hasSkipped &&
                          _hybrid?.reviewing(segmentModel, currPosInMilliseconds) != true &&
                          segmentModel.segment.contains(currPosInMilliseconds)) {
                        segmentModel.hasSkipped = true;
                        unawaited(onSkip(segmentModel));
                      }
                    });
                  }
                  break;
                case SkipType.skipManually:
                  onAddItem(segmentModel);
                  break;
                default:
                  break;
              }
            }
          }
        }

        segmentProgressList
          ..clear()
          ..addAll(
            _segmentList.where((e) => duration>0 && !e.segment.isEq).map((e) {
              final start = (e.segment.$1 / duration).clamp(0.0, 1.0);
              final end = (e.segment.$2 / duration).clamp(0.0, 1.0);
              return Segment(
                start: start,
                end: end,
                color: blockConfig._getColor(e.segmentType),
              );
            }),
          );

        if (blockListener == null && (autoPlay || preInitPlayer)) {
          await future;
          if (_playback.generation == generation && identical(bound, player)) {
            initSkip();
          }
        }
      } catch (e) {
        if (kDebugMode) debugPrint('failed to parse sponsorblock: $e');
      }
    }
  }

  void onAddItem(Object item) {
    if (listData.contains(item)) return;
    listData.insert(0, item);
    listKey.currentState?.insertItem(0);
    _skipTimer ??= Timer.periodic(const Duration(seconds: 4), (_) {
      if (listData.isNotEmpty) {
        onRemoveItem(listData.length - 1, listData.last);
      }
    });
  }

  void onRemoveItem(int index, Object item) {
    EasyThrottle.throttle(
      'onRemoveItem',
      const Duration(milliseconds: 500),
      () {
        if (index < 0 ||
            index >= listData.length ||
            !identical(listData[index], item))
          return;
        listData.removeAt(index);
        if (listData.isEmpty) _stopSkipTimer();
        listKey.currentState?.removeItem(
          index,
          (context, animation) => buildItem(item, animation),
        );
      },
    );
  }

  Widget buildItem(Object item, Animation<double> animation) =>
      throw UnimplementedError();

  void _stopSkipTimer() {
    if (_skipTimer != null) {
      _skipTimer!.cancel();
      _skipTimer = null;
    }
  }

  Future<void>? onSeek(Duration duration);

  Future<void>? onChapterSeek(Duration duration) => onSeek(duration);

  void _skipToast(SegmentModel item) {
    if (autoPlay && Pref.blockToast) {
      _showBlockToast('已跳过${item.segmentType.shortTitle}片段');
    }
    if (isBlock) {
      final skippedMs = math.max(0, item.segment.$2 - item.segment.$1);
      unawaited(SbDatabase.instance.recordSkippedSegment(skippedMs));
    }
  }

  Future<void> onSkip(
    SegmentModel item, {
    bool isSkip = true,
  }) async {
    try {
      final seek = onSeek(Duration(milliseconds: item.segment.$2));
      if (seek == null) throw StateError('播放器尚未就绪');
      await seek;
      if (isSkip) {
        _skipToast(item);
      } else {
        _showBlockToast('已跳至${item.segmentType.shortTitle}');
      }
    } catch (e) {
      item.hasSkipped = false;
      if (kDebugMode) debugPrint('failed to skip: $e');
      if (isSkip) {
        _showBlockToast('${item.segmentType.shortTitle}片段跳过失败');
      } else {
        _showBlockToast('跳转失败');
      }
    }
  }

  Future<void> jumpToSegmentStart(SegmentModel item) async {
    try {
      item.hasSkipped = true;
      _preview = item;
      final seek = onSeek(Duration(milliseconds: item.segment.$1));
      if (seek == null) throw StateError('播放器尚未就绪');
      await seek;
      _showBlockToast(
        '已跳至 ${DurationUtils.formatDuration(item.segment.$1 / 1000)}',
      );
    } catch (_) {
      item.hasSkipped = false;
      _preview = null;
      _showBlockToast('跳转失败');
    }
  }

  void _showBlockToast(String msg) {
    SmartDialog.showToast(
      msg,
      alignment: isFullScreen ? const Alignment(0, 0.7) : null,
    );
  }

  Future<void> removeSbSegment(SegmentModel segment) =>
      _editSegment(segment, null);

  Future<void> changeSbSegmentCategory(
    SegmentModel segment,
    SegmentType category,
  ) => _editSegment(segment, category);

  SegmentItemModel? _findAi(
    String id,
    String category,
    String? action,
    int start,
    int end,
  ) {
    SegmentItemModel? best;
    int? distance;
    for (final item in _rawItems.where(_isAi)) {
      if (item.uuid == id) return item;
      if (item.category != category ||
          (action != null && item.actionType != action))
        continue;
      final a = item.segment[0], b = item.segment[1];
      if (!sbRangesOverlap(start, end, a, b)) continue;
      final delta = (a - start).abs() + (b - end).abs();
      if (distance == null || delta < distance) {
        distance = delta;
        best = item;
      }
    }
    return best;
  }

  Future<void> _editSegment(SegmentModel segment, SegmentType? category) async {
    if (segment.fromCommunity) return;
    final bvid = _sbBvid;
    final cid = _sbCid;
    final scan = _scan;
    if (bvid == null || cid == null || !_currentScan(scan) || sbResetting)
      return;
    final raw =
        segment.source == SbSegmentSource.aiLive.code ||
            segment.source == SbSegmentSource.aiPartial.code
        ? _findAi(
            segment.uuid,
            segment.segmentType.name,
            null,
            segment.segment.$1,
            segment.segment.$2,
          )
        : _rawItems.firstWhereOrNull((e) => e.uuid == segment.uuid);
    if (raw == null || _editing.containsKey(raw.uuid)) return;
    if (_isLive(raw) && sbStatus.running && sbStatus.forceRescan) return;
    final token = _editing[raw.uuid] = Object();
    _dismissed.add(segment);
    bool valid() => _currentScan(scan) && identical(_editing[raw.uuid], token);
    await _writes.synchronized(() async {
      try {
        if (!valid()) return;
        final updated = category == null
            ? null
            : (SegmentItemModel.fromNormalizedJson(raw.toJson())
                ..category = category.name
                ..source = SbSegmentSource.manual.code);
        await SbDatabase.instance.editSegment(
          bvid: bvid,
          cid: cid,
          durationMs: timeLength ?? 0,
          item: raw,
          replacement: updated,
          valid: valid,
        );
        if (!valid()) return;
        final kept = [
          for (final e in _rawItems)
            if (e.uuid != raw.uuid) e,
          if (updated != null) updated,
        ];
        _replaceActiveSegments(kept);
        sbHitLocalDb.value = _hasBlockingLocalItems;
        if (kept.isEmpty &&
            _localStatus.value.phase == SbEnginePhase.hitLocal) {
          _localStatus.value = const SbEngineStatus();
        }
        SmartDialog.showToast(
          category == null ? '已删除标记' : '已修改为${category.title}',
        );
      } on SbWriteSuperseded {
        return;
      } catch (_) {
        if (valid()) {
          _dismissed.remove(segment);
          SmartDialog.showToast(category == null ? '删除失败' : '修改失败');
        }
        return;
      } finally {
        if (identical(_editing[raw.uuid], token)) _editing.remove(raw.uuid);
      }
      await _recordIfSettled(scan);
    });
  }

  Future<void> saveLiveSbSegments() async {
    final bvid = _sbBvid;
    final cid = _sbCid;
    final scan = _scan;
    if (bvid == null || cid == null || sbResetting || !_currentScan(scan))
      return;
    if (sbStatus.forceRescan && sbStatus.running) return;
    final live = _rawItems.where(_isLive).where(_keepItem).toList();
    if (live.isEmpty) return;
    await _writes.synchronized(() async {
      bool valid() => _currentScan(scan);
      if (!valid()) return;
      try {
        final finalKey = _completedKey;
        final snapshot = finalKey == null
            ? live
            : _rawItems.where(_isLive).where(_keepItem).toList();
        if (snapshot.isEmpty) return;
        final saved = await SbDatabase.instance.persistLiveSegments(
          bvid: bvid,
          cid: cid,
          durationMs: timeLength ?? 0,
          items: snapshot,
          replaceCache: finalKey != null,
          profile: finalKey,
          valid: valid,
          resolve: (item) => _findAi(
            item.uuid,
            item.category,
            item.actionType,
            item.segment[0],
            item.segment[1],
          ),
          keep: (item) => _isLive(item) && _keepItem(item),
        );
        if (!valid() || saved.isEmpty) return;
        final replaced = finalKey != null;
        if (replaced) _completedKey = null;
        _applySaved(saved, replace: replaced);
        await _recordIfSettled(scan);
        SmartDialog.showToast('已保存识别结果');
      } on SbWriteSuperseded {
        return;
      } catch (_) {
        if (valid()) SmartDialog.showToast('保存失败');
      }
    });
  }

  void showSBDetail() {
    showDialog(
      context: Get.context!,
      builder: (context) => AlertDialog(
        title: const Text('空降助手'),
        contentPadding: const EdgeInsets.only(top: 12),
        content: SizedBox(
          width: 360,
          height: 410,
          child: SbResults(controller: this),
        ),
        actions: [TextButton(onPressed: Get.back, child: const Text('关闭'))],
      ),
    );
  }

  void cancelBlockListener() {
    _playback.cancel();
  }

  // A failed open is not a page reset. Keep markers, edits and the user's
  // manual pause; a later manifest will attach a fresh audio binding.
  void detachFailedPlayback() {
    suspendSbLookup();
    cancelBlockListener();
    _binding++;
    _sbResolvedAudioUrl = null;
    _sbAudioItem = null;
    sbHasAudioStream.value = false;
    if (_sbBvid != null) SbAiEngine.instance.pauseForVideo(_sbOwner);
  }

  void _closeHybrid() {
    if (_hybrid == null) return;
    sbDevice.removeListener(_deviceListener);
    _reviewSeeks?.cancel();
    _reviewSeeks = null;
    _hybrid?.cancel();
    _hybrid = null;
    sbCommunityStatus.value = '';
    sbCreator.value = null;
    sbManualOnly.value = false;
    sbChapterHints.clear();
  }

  void resetBlock() {
    _closeHybrid();
    _databaseOnly.value = Pref.sbDatabaseOnly;
    _dataSubscription?.cancel();
    _dataSubscription = null;
    _clearing.value = false;
    _removeStalePrompts(const []);
    cancelBlockListener();
    if (_sbBvid != null) SbAiEngine.instance.cancelForVideo(_sbOwner);
    _sbOwner = Object();
    _pausedRescan = false;
    _scan = Object();
    _resetting.value = false;
    _completedKey = null;
    _sbQueryFuture = null;
    _awaitingPartInfo = false;
    _editing.clear();
    _sbBvid = null;
    _sbCid = null;
    _sbResolvedAudioUrl = null;
    _sbAudioItem = null;
    _preview = null;
    _dismissed.clear();
    _localStatus.value = const SbEngineStatus();
    sbSegmentListRx.clear();
    _lastBlockPos = null;
    sbHitLocalDb.value = false;
    sbHasAudioStream.value = false;
    videoLabel?.value = '';
    _segmentList.clear();
    _rawItems.clear();
    segmentProgressList.clear();
  }

  Duration? getFirstSegment([int pos = 0]) {
    for (final i in _segmentList..sort()) {
      // Cloud markers must wait for real playback, even when reopening at 0.
      if (i.fromCommunity || _hybrid?.reviewing(i, pos) == true) continue;
      final (start, end) = i.segment;
      if (start == end) {
        continue;
      } else if (start - pos < 100) {
        if (switch (i.skipType) {
          .alwaysSkip => true,
          .skipOnce => !i.hasSkipped,
          _ => false,
        }) {
          _skipToast(i);
          i.hasSkipped = true;
          pos = math.max(pos, i.segment.$2);
        }
      } else {
        break;
      }
    }
    if (pos != 0) {
      return Duration(milliseconds: pos);
    }
    return null;
  }

  @override
  void onClose() {
    _stopSkipTimer();
    cancelBlockListener();
    if (blockConfig.enableBlock || _dataSubscription != null) {
      resetBlock();
    }
    super.onClose();
  }
}
