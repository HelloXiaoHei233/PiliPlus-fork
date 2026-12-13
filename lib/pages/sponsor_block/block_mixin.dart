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
import 'package:PiliPlus/pages/sponsor_block/results.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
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

mixin BlockConfigMixin {
  int? nativePositionFor(String bvid, int cid) => null;
  SbSeekTarget? initialSeekFor(String bvid, int cid) => null;
  Stream<SbSeekTarget> seeksFor(String bvid, int cid) =>
      const Stream<SbSeekTarget>.empty();

  late final pgcSkipType = Pref.pgcSkipType;
  late final enablePgcSkip = pgcSkipType != SkipType.disable;
  late final enableSponsorBlock = Pref.enableSponsorBlock;
  late final enableBlock = enableSponsorBlock || enablePgcSkip;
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
  int? _lastBlockPos;
  BlockConfigMixin get blockConfig;
  StreamSubscription<Duration>? _blockListener;
  StreamSubscription<Duration>? get blockListener => _blockListener;
  late final List<SegmentModel> _segmentList = <SegmentModel>[];
  late final List<SegmentItemModel> _rawItems = <SegmentItemModel>[];
  late final RxList<Segment> segmentProgressList = <Segment>[].obs;
  final sbSegmentListRx = <SegmentModel>[].obs;
  final _localStatus = const SbEngineStatus().obs;
  final _dismissed = <SegmentModel>[];
  final _editing = <String>{};
  SegmentModel? _preview;
  Object _sbOwner = Object();
  bool sbPageClosed = false;
  int _binding = 0;
  // Only a completed job may provide a key. Editing an item can consume
  // that fact, but cannot create one or switch it to the current preference.
  Object? _scan;
  String? _completedKey;

  Future<void> _recordIfSettled(Object? scan) async {
    final key = _completedKey;
    if (scan == null || !identical(scan, _scan) || key == null ||
        _editing.isNotEmpty ||
        _rawItems.any((e) => e.source == SbSegmentSource.aiLive.code)) return;
    _completedKey = null;
    try {
      await SbDatabase.instance.markAiScanComplete(
        bvid: _sbBvid!, cid: _sbCid!, modelKey: key,
      );
    } catch (_) {
      if (identical(scan, _scan)) _completedKey = key;
      SmartDialog.showToast('未能保存识别完成状态');
    }
  }

  bool confirmedSinglePart(String bvid, int cid) => false;

  bool _isCurrent(Object owner) =>
      !isClosed && !sbPageClosed && identical(_sbOwner, owner);

  void cancelActiveSbScanIfOwned() {
    sbPageClosed = true;
    if (_sbBvid != null) SbAiEngine.instance.cancelForVideo(_sbOwner);
  }

  SbEngineStatus get sbStatus {
    final st = SbAiEngine.instance.status.value;
    if (SbAiEngine.instance.owns(_sbOwner) && _sbBvid != null &&
        st.bvid == _sbBvid && st.cid == _sbCid) return st;
    return _localStatus.value;
  }

  bool get canRescanSbWithAi =>
      sbHasAudioStream.value &&
      Platform.isAndroid &&
      isUgc &&
      !isFileSource &&
      blockConfig.enableSponsorBlock &&
      !sbPageClosed;

  bool get hasUnsavedLiveSbSegments =>
      sbSegmentListRx.any((s) => s.source == SbSegmentSource.aiLive.code);

  // 同一段在后续窗口中可能微调边界，按实际重合范围保留用户的修改。
  static bool _overlaps(int start, int end, int a, int b) {
    final overlap = math.min(end, b) - math.max(start, a);
    return overlap > 0 && overlap * 2 >= math.min(end - start, b - a);
  }

  bool _keepPrediction(SbPredictedSegment prediction) {
    final start = (prediction.startSec * 1000).round();
    final end = (prediction.endSec * 1000).round();
    bool matches(int a, int b) => _overlaps(start, end, a, b);
    return !_dismissed.any((s) => matches(s.segment.$1, s.segment.$2)) &&
        !_rawItems.any(
          (s) =>
              s.source == SbSegmentSource.manual.code &&
              matches(s.segment[0], s.segment[1]),
        );
  }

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
    if (hasSegments) return true;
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
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (!_awaitingPartInfo || bvid == null || cid == null ||
        !confirmedSinglePart(bvid, cid)) return;
    _awaitingPartInfo = false;
    final owner = _sbOwner;
    final first = _sbQueryFuture;
    _sbQueryFuture = () async {
      await first;
      if (!_isCurrent(owner) || sbHitLocalDb.value || _rawItems.isNotEmpty ||
          _dismissed.isNotEmpty || sbStatus.forceRescan) return;
      await _lookupSegments(owner, bvid, cid, singlePart: true, retry: true);
    }();
  }

  Future<void> querySponsorBlock({required String bvid, required int cid}) {
    final future = _querySponsorBlock(bvid: bvid, cid: cid);
    _sbQueryFuture = future;
    return future;
  }

  Future<void> _querySponsorBlock({
    required String bvid,
    required int cid,
  }) async {
    if (sbPageClosed || isClosed) return;
    resetBlock();
    final owner = _sbOwner;
    _sbBvid = bvid;
    _sbCid = cid;

    blockConfig.reloadBlockRules();
    final singlePart = confirmedSinglePart(bvid, cid);
    _awaitingPartInfo = !singlePart;
    await _lookupSegments(owner, bvid, cid, singlePart: singlePart);
  }

  Future<void> _lookupSegments(
    Object owner, String bvid, int cid, {
    required bool singlePart, bool retry = false,
  }) async {
    final result = await SponsorBlock.getSkipSegments(
      bvid: bvid, cid: cid, singlePart: singlePart,
    );
    if (!_isCurrent(owner)) return;
    if (retry && (sbStatus.forceRescan || sbHitLocalDb.value ||
        _rawItems.isNotEmpty || _dismissed.isNotEmpty ||
        !confirmedSinglePart(bvid, cid))) return;
    switch (result) {
      case Success<List<SegmentItemModel>>(:final response):
        if (retry && _scan != null) {
          _scan = null;
          _completedKey = null;
          SbAiEngine.instance.cancelForVideo(owner);
        }
        sbHitLocalDb.value = true;
        final firstSrc = SbSegmentSource.fromCode(
          response.first.source ?? SbSegmentSource.legacy.code,
        );
        _localStatus.value = SbEngineStatus(
          phase: SbEnginePhase.hitLocal,
          bvid: bvid,
          cid: cid,
          detail: '已匹配${firstSrc.badge}标记，共 ${response.length} 段',
        );
        await handleSBData(response);
      case Error(:final code) when code != 404:
        if (kDebugMode) {
          result.toast();
        }
      default:
        sbHitLocalDb.value = false;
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
        !validAudio) {
      return;
    }

    final query = _sbQueryFuture;
    if (query != null) await query;
    if (stale()) return;

    final st = sbStatus;
    final wasScanningThis = st.bvid == bvid && st.cid == cid && st.running;
    if (sbHitLocalDb.value && !wasScanningThis) return;
    _triggerAiAnalysis(forceRescan: wasScanningThis && st.forceRescan);
  }

  void _triggerAiAnalysis({required bool forceRescan}) {
    final bvid = _sbBvid;
    final cid = _sbCid;
    final audioItem = _sbAudioItem;
    final audioUrl = _sbResolvedAudioUrl;
    final owner = _sbOwner;
    if (!_isCurrent(owner)) return;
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
    unawaited(
      SbAiEngine.instance.startStreamingAnalysis(
        owner: owner,
        keepPrediction: _keepPrediction,
        bvid: bvid,
        cid: cid,
        durationMs: durMs,
        audioItem: audioItem,
        resolvedAudioUrl: audioUrl,
        // A requested start (defaultST) is not native confirmation of a seek.
        getPlayheadMs: () => blockConfig.nativePositionFor(bvid, cid) ?? pendingStartMs,
        initialSeek: blockConfig.initialSeekFor(bvid, cid),
        seekEvents: blockConfig.seeksFor(bvid, cid),
        isPlayerDisposed: () => !_isCurrent(owner) || !identical(_scan, scan),
        onScanComplete: (key) async {
          if (!_isCurrent(owner) || !identical(_scan, scan)) return;
          _completedKey = key;
          await _recordIfSettled(scan);
        },
        forceRescan: forceRescan,
        onSegmentsUpdated: (items, isFinal) {
          if (!_isCurrent(owner)) return;
          if (isFinal &&
              items.any((i) => i.source == SbSegmentSource.aiCache.code)) {
            sbHitLocalDb.value = true;
          }
          // 自动保存关闭时，保留用户在扫描途中明确保存的片段。
          _mergeScanResults(items);
        },
      ),
    );
  }

  void _mergeScanResults(List<SegmentItemModel> items) {
    final saved = _rawItems
        .where(
          (e) =>
              _editing.contains(e.uuid) ||
              (e.source != SbSegmentSource.aiLive.code &&
              (!Pref.sbAutoSaveHit || e.source != SbSegmentSource.aiCache.code)),
        )
        .toList();
    _replaceActiveSegments([
      ...saved,
      for (final item in items)
        if (!saved.any(
          (s) =>
              s.uuid == item.uuid ||
              (s.source == SbSegmentSource.aiCache.code &&
                  _overlaps(
                    item.segment[0],
                    item.segment[1],
                    s.segment[0],
                    s.segment[1],
                  )),
        ))
          item,
    ]);
  }

  /// 手动重新运行本地识别
  Future<void> rescanWithAi() async {
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (!canRescanSbWithAi || bvid == null || cid == null) return;
    final owner = _sbOwner;
    final binding = ++_binding;
    _scan = null;
    _completedKey = null;
    _awaitingPartInfo = false;
    SbAiEngine.instance.cancelForVideo(owner);
    await SbDatabase.instance.deleteVideoAiSegments(bvid, cid);
    if (!_isCurrent(owner) || binding != _binding) return;
    final remaining = await SbDatabase.instance.querySegments(
      singlePart: confirmedSinglePart(bvid, cid),
      bvid: bvid,
      cid: cid,
    );
    if (!_isCurrent(owner) || binding != _binding) return;
    _dismissed.clear();
    _localStatus.value = const SbEngineStatus();
    sbHitLocalDb.value = remaining.isNotEmpty;
    _replaceActiveSegments(remaining);
    SmartDialog.showToast('开始重新识别...');
    _triggerAiAnalysis(forceRescan: true);
  }

  void refreshSbRules() {
    if (isClosed || sbPageClosed) return;
    blockConfig.reloadBlockRules();
    if (_rawItems.isEmpty) return;
    _lastBlockPos = null;
    _replaceActiveSegments(_rawItems.toList(), refreshingRules: true);
  }

  void _replaceActiveSegments(List<SegmentItemModel> list, {bool refreshingRules = false}) {
    final skippedIds = sbSegmentListRx
        .where((s) => s.hasSkipped)
        .map((s) => '${s.segmentType.index}_${s.segment.$1 ~/ 2000}')
        .toSet();
    videoLabel?.value = '';
    _segmentList.clear();
    _rawItems.clear();
    segmentProgressList.clear();
    sbSegmentListRx.clear();
    handleSBData(list, refreshingRules: refreshingRules);
    final preview = _preview;
    if (preview != null) {
      _preview = _segmentList.firstWhereOrNull(
        (s) =>
            s.uuid == preview.uuid ||
            _overlaps(
              s.segment.$1,
              s.segment.$2,
              preview.segment.$1,
              preview.segment.$2,
            ),
      );
    }
    for (final s in sbSegmentListRx) {
      final fuzzyKey = '${s.segmentType.index}_${s.segment.$1 ~/ 2000}';
      if (skippedIds.contains(fuzzyKey)) {
        s.hasSkipped = true;
      }
    }
  }

  Future<void> initSkip() async {
    if (isClosed) return;
    if (_segmentList.isNotEmpty) {
      _blockListener?.cancel();
      await player?.stream.buffer.first;
      if (isClosed) return;
      _blockListener = player?.stream.position.listen(_onPosChanged);
    }
  }

  void _onPosChanged(Duration position) {
    final currentPos = position.inSeconds;
    if (currentPos != _lastBlockPos) {
      _lastBlockPos = currentPos;
      final msPos = position.inMilliseconds;
      final preview = _preview;
      if (preview != null && msPos >= preview.segment.$2) _preview = null;
      for (final SegmentModel item in _segmentList) {
        if (_preview != null && item.segment == _preview!.segment) continue;
        if (msPos >= item.segment.$1 && msPos < item.segment.$2) {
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

  Future<void> handleSBData(List<SegmentItemModel> list, {bool refreshingRules = false}) async {
    if (isClosed) return;

    if (list.isNotEmpty) {
      try {
        _rawItems.addAll(list);
        Future<void>? future;
        final duration = list.first.videoDuration ?? timeLength ?? 0;
        final durationMs = duration.round();
        final all = list
            .where(
              (item) =>
                  item.segment[1] >= item.segment[0] &&
                  SegmentType.values.any((cat) => cat.name == item.category),
            )
            .map(
              (item) => SegmentModel.fromItemModel(
                item,
                isBlock ? blockConfig : null,
                videoDurationMs: durationMs,
              ),
            )
            .toList();

        final models = all
            .where((s) => blockConfig.blockSettings[s.segmentType.index].second != SkipType.disable)
            .toList();
        sbSegmentListRx.assignAll([...sbSegmentListRx, ...all]..sort());
        // 连续跳过跨度 >= 75% 总时长时，降级为手动跳过提示，防止直接跳至片尾
        if (isBlock && durationMs >= 30000 && models.isNotEmpty) {
          final sorted = [...models]..sort();
          int i = 0;
          while (i < sorted.length) {
            final first = sorted[i];
            if (first.segment.isEq ||
                (first.skipType != SkipType.alwaysSkip &&
                    first.skipType != SkipType.skipOnce)) {
              i++;
              continue;
            }
            final chainStart = first.segment.$1;
            int chainEnd = first.segment.$2;
            int j = i + 1;
            while (j < sorted.length) {
              final nxt = sorted[j];
              if (!nxt.segment.isEq &&
                  (nxt.skipType == SkipType.alwaysSkip ||
                      nxt.skipType == SkipType.skipOnce) &&
                  nxt.segment.$1 <= chainEnd + 2000) {
                chainEnd = math.max(chainEnd, nxt.segment.$2);
                j++;
              } else {
                break;
              }
            }
            if (chainEnd - chainStart >= (durationMs * 0.75).round()) {
              for (int k = i; k < j; k++) {
                sorted[k].skipType = SkipType.skipManually;
              }
            }
            i = j;
          }
        }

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

          if (!refreshingRules && _blockListener == null && autoPlay && player != null) {
            final currPos = currPosInMilliseconds;
            if (segmentModel.segment.contains(currPos)) {
              _lastBlockPos = currPos;
              switch (segmentModel.skipType) {
                case SkipType.alwaysSkip:
                case SkipType.skipOnce:
                  if (!isFileSource && player!.state.playing) {
                    segmentModel.hasSkipped = true;
                    future = onSkip(segmentModel);
                  } else {
                    player!.stream.playing.firstWhere((e) {
                      if (e) {
                        // Settings or a replacement scan may have retired this rule.
                        if (_segmentList.contains(segmentModel) &&
                            !segmentModel.hasSkipped &&
                            segmentModel.segment.contains(currPosInMilliseconds)) {
                          segmentModel.hasSkipped = true;
                          future = onSkip(segmentModel);
                        }
                        return true;
                      }
                      return false;
                    }, orElse: () => false);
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
            _segmentList.where((e) => !e.segment.isEq).map((e) {
              final start = (e.segment.$1 / duration).clamp(0.0, 1.0);
              final end = (e.segment.$2 / duration).clamp(0.0, 1.0);
              return Segment(
                start: start,
                end: end,
                color: blockConfig._getColor(e.segmentType),
              );
            }),
          );

        if (_blockListener == null && (autoPlay || preInitPlayer)) {
          await future;
          initSkip();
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
        try {
          listData.removeAt(index);
          if (listData.isEmpty) {
            _stopSkipTimer();
          }
          listKey.currentState?.removeItem(
            index,
            (context, animation) => buildItem(item, animation),
          );
        } catch (_) {}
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

  Future<void>? seekTo(Duration duration, {required bool isSeek});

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
    bool isSeek = true,
  }) async {
    try {
      await seekTo(Duration(milliseconds: item.segment.$2), isSeek: isSeek);
      if (isSkip) {
        _skipToast(item);
      } else {
        _showBlockToast('已跳至${item.segmentType.shortTitle}');
      }
    } catch (e) {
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
      await seekTo(Duration(milliseconds: item.segment.$1), isSeek: false);
      _showBlockToast(
        '已跳至 ${DurationUtils.formatDuration(item.segment.$1 / 1000)}',
      );
    } catch (_) {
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

  Future<void> removeSbSegment(SegmentModel segment) async {
    final owner = _sbOwner;
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (bvid == null || cid == null || !_isCurrent(owner)) return;
    final scan = _scan;
    if (!_editing.add(segment.uuid)) return;
    _dismissed.add(segment);
    final res = await SponsorBlock.deleteSegment(segment.uuid);
    if (!_isCurrent(owner)) return;
    _editing.remove(segment.uuid);
    if (!res.isSuccess) {
      _dismissed.remove(segment);
      SmartDialog.showToast('删除失败');
      return;
    }
    final kept = _rawItems.where((e) => e.uuid != segment.uuid).toList();
    _replaceActiveSegments(kept);
    if (kept.isEmpty) {
      sbHitLocalDb.value = false;
      if (_localStatus.value.phase == SbEnginePhase.hitLocal) {
        _localStatus.value = const SbEngineStatus();
      }
    }
    await _recordIfSettled(scan);
    SmartDialog.showToast('已删除标记');
  }

  Future<void> changeSbSegmentCategory(
    SegmentModel segment,
    SegmentType category,
  ) async {
    final owner = _sbOwner;
    final bvid = _sbBvid;
    final cid = _sbCid;
    final raw = _rawItems.firstWhereOrNull((e) => e.uuid == segment.uuid);
    if (raw == null || bvid == null || cid == null || !_isCurrent(owner))
      return;
    final scan = _scan;
    final updated = SegmentItemModel.fromNormalizedJson(raw.toJson())
      ..category = category.name
      ..source = SbSegmentSource.manual.code;
    if (!_editing.add(segment.uuid)) return;
    _dismissed.add(segment);
    try {
      if (segment.source == SbSegmentSource.aiLive.code) {
        await SbDatabase.instance.persistLiveSegments(
          bvid: bvid,
          cid: cid,
          durationMs: timeLength ?? 0,
          items: [updated],
        );
      } else {
        final oldCid = int.tryParse(raw.cid ?? '');
        final borrowed = oldCid != null && oldCid > 0 && oldCid != cid &&
            raw.source == SbSegmentSource.legacy.code;
        await SbDatabase.instance.updateSegmentCategory(
          segment.uuid, category, newCid: borrowed ? cid : null,
        );
        if (borrowed) updated.cid = cid.toString();
      }
    } catch (_) {
      _dismissed.remove(segment);
      SmartDialog.showToast('修改失败');
      return;
    } finally {
      if (_isCurrent(owner)) _editing.remove(segment.uuid);
    }
    if (!_isCurrent(owner)) return;
    sbHitLocalDb.value = true;
    _replaceActiveSegments([
      for (final e in _rawItems)
        if (e.uuid != segment.uuid) e,
      updated,
    ]);
    await _recordIfSettled(scan);
    SmartDialog.showToast('已修改为${category.title}');
  }

  Future<void> saveLiveSbSegments() async {
    final owner = _sbOwner;
    final bvid = _sbBvid;
    final cid = _sbCid;
    final scan = _scan;
    final live = _rawItems
        .where((e) => e.source == SbSegmentSource.aiLive.code)
        .toList();
    if (bvid == null || cid == null || live.isEmpty) return;
    try {
      await SbDatabase.instance.persistLiveSegments(
        bvid: bvid,
        cid: cid,
        durationMs: timeLength ?? 0,
        items: live,
      );
    } catch (_) {
      SmartDialog.showToast('保存失败');
      return;
    }
    if (!_isCurrent(owner)) return;
    for (final item in live) {
      item.source = SbSegmentSource.aiCache.code;
    }
    sbHitLocalDb.value = true;
    final latest = _rawItems
        .where((e) => e.source == SbSegmentSource.aiLive.code)
        .toList();
    for (final item in live) {
      if (!_rawItems.any((e) => e.uuid == item.uuid)) _rawItems.add(item);
    }
    _mergeScanResults(latest);
    await _recordIfSettled(scan);
    SmartDialog.showToast('已保存识别结果');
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
    if (_blockListener != null) {
      _blockListener!.cancel();
      _blockListener = null;
    }
  }

  void resetBlock() {
    cancelBlockListener();
    if (_sbBvid != null) SbAiEngine.instance.cancelForVideo(_sbOwner);
    _sbOwner = Object();
    _scan = null;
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
    if (blockConfig.enableBlock) {
      resetBlock();
    }
    super.onClose();
  }
}
