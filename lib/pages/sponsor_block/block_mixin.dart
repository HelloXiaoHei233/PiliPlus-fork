import 'dart:async' show StreamSubscription, Timer, unawaited;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:PiliPlus/common/widgets/dialog/simple_dialog_option.dart';
import 'package:PiliPlus/common/widgets/progress_bar/segment_progress_bar.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_design_icons_flutter/material_design_icons_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

mixin BlockConfigMixin {
  late final pgcSkipType = Pref.pgcSkipType;
  late final enablePgcSkip = pgcSkipType != SkipType.disable;
  late final enableSponsorBlock = Pref.enableSponsorBlock;
  late final enableBlock = enableSponsorBlock || enablePgcSkip;
  late final blockColor = Pref.blockColor;
  late final blockLimit = Pref.blockLimit * 1000;
  late final blockSettings = Pref.blockSettings;
  late final enableList = blockSettings
      .where((item) => item.second != SkipType.disable)
      .map((item) => item.first.name)
      .toSet();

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
  bool get isFullScreen => false;

  bool get isUgc;
  bool get isFileSource => false;
  late final isBlock = isUgc || !blockConfig.enablePgcSkip;

  /// 是否在播放器顶栏显示空降助手按钮
  bool get showSbHeaderButton {
    final hasSegments = segmentProgressList.isNotEmpty;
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

  Future<void> querySponsorBlock({
    required String bvid,
    required int cid,
  }) {
    final future = _querySponsorBlock(bvid: bvid, cid: cid);
    _sbQueryFuture = future;
    return future;
  }

  Future<void> _querySponsorBlock({
    required String bvid,
    required int cid,
  }) async {
    resetBlock();
    _sbBvid = bvid;
    _sbCid = cid;

    final result = await SponsorBlock.getSkipSegments(bvid: bvid, cid: cid);
    switch (result) {
      case Success<List<SegmentItemModel>>(:final response):
        sbHitLocalDb.value = true;
        final firstSrc = SbSegmentSource.fromCode(
          response.first.source ?? SbSegmentSource.legacy.code,
        );
        SbAiEngine.instance.status.value = SbEngineStatus(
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
    if (isClosed || _sbBvid != bvid || _sbCid != cid) return;

    final st = SbAiEngine.instance.status.value;
    final wasScanningThis =
        st.bvid == bvid &&
        st.cid == cid &&
        (st.phase.isActive || st.phase == SbEnginePhase.paused);

    // 已命中本地导入、自动保存或手动标记时，除非当前正在重扫该视频，否则不重复推理
    if (sbHitLocalDb.value && !wasScanningThis) {
      return;
    }

    if (!wasScanningThis) {
      final modelKey = await SbModelManager.instance.activeModelKey();
      if (isClosed || _sbBvid != bvid || _sbCid != cid) return;
      final scanComplete = await SbDatabase.instance.isAiScanComplete(
        bvid: bvid,
        cid: cid,
        modelKey: modelKey,
      );
      if (scanComplete) {
        SbAiEngine.instance.status.value = SbEngineStatus(
          phase: SbEnginePhase.completed,
          bvid: bvid,
          cid: cid,
          detail: '已识别，未发现广告或片头片尾',
        );
        return;
      }
    }

    _triggerAiAnalysis(forceRescan: false);
  }

  void _triggerAiAnalysis({required bool forceRescan}) {
    final bvid = _sbBvid;
    final cid = _sbCid;
    final audioItem = _sbAudioItem;
    final audioUrl = _sbResolvedAudioUrl;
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

    unawaited(
      SbAiEngine.instance.startStreamingAnalysis(
        bvid: bvid,
        cid: cid,
        durationMs: durMs,
        audioItem: audioItem,
        resolvedAudioUrl: audioUrl,
        getPlayheadMs: () => currPosInMilliseconds,
        isPlayerDisposed: () => isClosed,
        forceRescan: forceRescan,
        onSegmentsUpdated: (items, isFinal) {
          if (isClosed || _sbBvid != bvid || _sbCid != cid) return;
          final existingKeep = _rawItems
              .where(
                (e) =>
                    e.source != SbSegmentSource.aiLive.code &&
                    e.source != SbSegmentSource.aiCache.code,
              )
              .toList();
          _replaceActiveSegments([...existingKeep, ...items]);
        },
      ),
    );
  }

  /// 手动重新运行本地识别
  Future<void> rescanWithAi() async {
    final bvid = _sbBvid;
    final cid = _sbCid;
    if (bvid == null || cid == null) return;
    await SbDatabase.instance.deleteVideoAiSegments(bvid, cid);
    final remaining = await SbDatabase.instance.querySegments(
      bvid: bvid,
      cid: cid,
    );
    sbHitLocalDb.value = remaining.isNotEmpty;
    _replaceActiveSegments(remaining);
    SmartDialog.showToast('开始重新识别...');
    _triggerAiAnalysis(forceRescan: true);
  }

  void _replaceActiveSegments(List<SegmentItemModel> list) {
    final skippedIds = _segmentList
        .where((s) => s.hasSkipped)
        .map((s) => '${s.segmentType.index}_${s.segment.$1 ~/ 2000}')
        .toSet();
    videoLabel?.value = '';
    _segmentList.clear();
    _rawItems.clear();
    segmentProgressList.clear();
    handleSBData(list);
    for (final s in _segmentList) {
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
      for (final SegmentModel item in _segmentList) {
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

  Future<void> handleSBData(List<SegmentItemModel> list) async {
    if (isClosed) return;

    if (list.isNotEmpty) {
      try {
        _rawItems.addAll(list);
        Future<void>? future;
        final duration = list.first.videoDuration ?? timeLength!;
        final durationMs = duration.round();
        final models = list
            .where(
              (item) =>
                  blockConfig.enableList.contains(item.category) &&
                  item.segment[1] >= item.segment[0],
            )
            .map(
              (item) => SegmentModel.fromItemModel(
                item,
                isBlock ? blockConfig : null,
                videoDurationMs: durationMs,
              ),
            )
            .toList();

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

          if (_blockListener == null && autoPlay && player != null) {
            final currPos = currPosInMilliseconds;
            if (segmentModel.segment.contains(currPos)) {
              _lastBlockPos = currPos;
              switch (segmentModel.skipType) {
                case SkipType.alwaysSkip:
                case SkipType.skipOnce:
                  segmentModel.hasSkipped = true;
                  if (!isFileSource && player!.state.playing) {
                    future = onSkip(segmentModel);
                  } else {
                    player!.stream.playing.firstWhere((e) {
                      if (e) {
                        future = onSkip(segmentModel);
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
      await seekTo(
        Duration(milliseconds: item.segment.$2),
        isSeek: isSeek,
      );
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
      await seekTo(
        Duration(milliseconds: item.segment.$1),
        isSeek: false,
      );
      _showBlockToast(
        '已跳至 ${DurationUtils.formatDuration(item.segment.$1 / 1000)}',
      );
    } catch (_) {
      _showBlockToast('跳转失败');
    }
  }

  void _showBlockToast(String msg) {
    SmartDialog.showToast(
      msg,
      alignment: isFullScreen ? const Alignment(0, 0.7) : null,
    );
  }

  void _showSegmentManageDialog(SegmentModel segment) {
    showDialog(
      context: Get.context!,
      builder: (context) => SimpleDialog(
        clipBehavior: .hardEdge,
        title: Text(
          segment.segmentType.title,
          style: const TextStyle(fontSize: 15),
        ),
        contentPadding: const .symmetric(vertical: 10),
        children: [
          if (!segment.segment.isEq)
            DialogOption(
              child: const Text('跳至片段起点', style: TextStyle(fontSize: 14)),
              onPressed: () {
                Get.back();
                jumpToSegmentStart(segment);
              },
            ),
          if (!segment.segment.isEq)
            DialogOption(
              child: const Text('跳过此片段', style: TextStyle(fontSize: 14)),
              onPressed: () {
                Get.back();
                onSkip(segment, isSkip: false, isSeek: false);
              },
            ),
          DialogOption(
            child: const Text('修改片段类别', style: TextStyle(fontSize: 14)),
            onPressed: () {
              Get.back();
              _showCategoryDialog(segment);
            },
          ),
          DialogOption(
            child: Text(
              '删除此标记',
              style: TextStyle(
                fontSize: 14,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
            onPressed: () async {
              Get.back();
              await SponsorBlock.deleteSegment(segment.uuid);
              final kept = _rawItems
                  .where((e) => e.uuid != segment.uuid)
                  .toList();
              _replaceActiveSegments(kept);
              SmartDialog.showToast('已删除标记');
            },
          ),
        ],
      ),
    );
  }

  void _showCategoryDialog(SegmentModel segment) {
    showDialog(
      context: Get.context!,
      builder: (context) => SimpleDialog(
        clipBehavior: .hardEdge,
        contentPadding: const .symmetric(vertical: 10),
        children: SegmentType.values
            .map(
              (item) => ListTile(
                dense: true,
                onTap: () async {
                  Get.back();
                  final res = await SponsorBlock.updateCategory(
                    uuid: segment.uuid,
                    category: item,
                  );
                  if (res.isSuccess) {
                    for (final raw in _rawItems) {
                      if (raw.uuid == segment.uuid) {
                        raw.category = item.name;
                        raw.source = SbSegmentSource.manual.code;
                      }
                    }
                    _replaceActiveSegments(List.of(_rawItems));
                    SmartDialog.showToast('已修改为${item.title}');
                  } else {
                    SmartDialog.showToast('修改失败: $res');
                  }
                },
                title: Text.rich(
                  TextSpan(
                    children: [
                      WidgetSpan(
                        alignment: PlaceholderAlignment.middle,
                        child: Container(
                          height: 10,
                          width: 10,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: blockConfig._getColor(item),
                          ),
                        ),
                        style: const TextStyle(fontSize: 14, height: 1),
                      ),
                      TextSpan(
                        text: ' ${item.title}',
                        style: const TextStyle(fontSize: 14, height: 1),
                      ),
                    ],
                  ),
                ),
              ),
            )
            .toList(),
      ),
    );
  }

  /// 视频播放页片段信息弹窗
  void showSBDetail() {
    showDialog(
      context: Get.context!,
      builder: (context) {
        final theme = Theme.of(context);
        final cs = theme.colorScheme;

        return AlertDialog(
          clipBehavior: .hardEdge,
          titlePadding: const EdgeInsets.fromLTRB(20, 16, 16, 8),
          contentPadding: const EdgeInsets.symmetric(vertical: 4),
          actionsPadding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(MdiIcons.advertisements, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '片段信息',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Obx(() {
                final st = SbAiEngine.instance.status.value;
                final isThisVideo = st.bvid == _sbBvid && st.cid == _sbCid;
                final statusText = isThisVideo && st.detail.isNotEmpty
                    ? st.detail
                    : (_segmentList.isEmpty
                          ? '暂无片段标记'
                          : '点击跳转至片段起点，长按编辑或删除');
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      statusText,
                      style: TextStyle(fontSize: 12, color: cs.outline),
                    ),
                    if (isThisVideo && st.phase.isActive) ...[
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: st.phase == SbEnginePhase.loadingModel
                            ? null
                            : st.progress,
                        minHeight: 3,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ],
                  ],
                );
              }),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 340, minWidth: 300),
            child: _segmentList.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 20,
                    ),
                    child: Text(
                      Platform.isAndroid && isUgc && _sbAudioItem != null
                          ? '当前暂无片段标记，可点击下方「重新识别」通过音频检测片段。'
                          : '当前暂无片段标记。',
                      style: TextStyle(fontSize: 13, color: cs.outline),
                    ),
                  )
                : SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: _segmentList.map((item) {
                        final src = SbSegmentSource.fromCode(item.source);
                        final showConf =
                            item.confidence != null &&
                            (src == SbSegmentSource.aiCache ||
                                src == SbSegmentSource.aiLive);
                        final confStr = showConf
                            ? ' ${(item.confidence! * 100).round()}%'
                            : '';
                        final rangeText = item.segment.isEq
                            ? '整片标记'
                            : '${DurationUtils.formatDuration(item.segment.$1 / 1000)} 至 ${DurationUtils.formatDuration(item.segment.$2 / 1000)}';
                        return ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.only(
                            left: 20,
                            right: 10,
                          ),
                          onTap: () {
                            Get.back();
                            if (item.segment.isEq) {
                              if (isBlock) _showSegmentManageDialog(item);
                            } else {
                              jumpToSegmentStart(item);
                            }
                          },
                          onLongPress: isBlock
                              ? () {
                                  Get.back();
                                  _showSegmentManageDialog(item);
                                }
                              : null,
                          title: Row(
                            children: [
                              Container(
                                height: 10,
                                width: 10,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: blockConfig._getColor(
                                    item.segmentType,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  item.segmentType.title,
                                  style: const TextStyle(fontSize: 14),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.secondaryContainer,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  '${src.badge}$confStr',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: cs.onSecondaryContainer,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          subtitle: Text(
                            '$rangeText · ${item.skipType.label}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!item.segment.isEq)
                                IconButton(
                                  tooltip: '跳过此片段',
                                  onPressed: () {
                                    Get.back();
                                    onSkip(
                                      item,
                                      isSkip:
                                          item.skipType != SkipType.showOnly,
                                      isSeek: false,
                                    );
                                  },
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    MdiIcons.debugStepOver,
                                    size: 18,
                                    color: cs.primary,
                                  ),
                                ),
                              if (isBlock)
                                IconButton(
                                  tooltip: '更多操作',
                                  onPressed: () {
                                    Get.back();
                                    _showSegmentManageDialog(item);
                                  },
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    Icons.more_vert,
                                    size: 18,
                                    color: cs.outline,
                                  ),
                                ),
                            ],
                          ),
                        );
                      }).toList(),
                    ),
                  ),
          ),
          actions: [
            if (_rawItems.any((e) => e.source == SbSegmentSource.aiLive.code) &&
                _sbBvid != null &&
                _sbCid != null)
              TextButton.icon(
                onPressed: () async {
                  Get.back();
                  await SbDatabase.instance.persistLiveSegments(
                    bvid: _sbBvid!,
                    cid: _sbCid!,
                    durationMs: timeLength ?? 0,
                    items: _rawItems,
                  );
                  for (final r in _rawItems) {
                    if (r.source == SbSegmentSource.aiLive.code) {
                      r.source = SbSegmentSource.aiCache.code;
                    }
                  }
                  _replaceActiveSegments(List.of(_rawItems));
                  SmartDialog.showToast('已保存到本地记录');
                },
                icon: const Icon(Icons.save_outlined, size: 16),
                label: const Text('保存结果'),
              ),
            if (Platform.isAndroid && isUgc && _sbAudioItem != null)
              TextButton.icon(
                onPressed: () {
                  Get.back();
                  rescanWithAi();
                },
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('重新识别'),
              ),
            TextButton(
              onPressed: Get.back,
              child: const Text('关闭'),
            ),
          ],
        );
      },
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
    if (_sbBvid != null &&
        SbAiEngine.instance.status.value.bvid == _sbBvid &&
        SbAiEngine.instance.status.value.cid == _sbCid) {
      SbAiEngine.instance.cancelActiveScan(clearCache: true);
    }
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
