import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/utils/storage_pref.dart';

class SegmentModel implements Comparable<SegmentModel> {
  SegmentModel({
    required this.uuid,
    required this.segmentType,
    required this.segment,
    required this.skipType,
    this.source = 0,
    this.confidence,
    this.communityHost,
  });
  final String uuid;
  final SegmentType segmentType;
  final (int, int) segment;
  SkipType skipType;
  final int source;
  final double? confidence;
  // A display-only overlay. It has no corresponding row in the local store.
  final String? communityHost;
  bool get fromCommunity => communityHost != null;
  bool get automatic =>
      skipType == SkipType.skipOnce || skipType == SkipType.alwaysSkip;
  bool hasSkipped = false;

  static const minGuardDurationMs = 30000;
  static bool needsSkipGuard(int lengthMs, int durationMs) =>
      durationMs >= minGuardDurationMs &&
      lengthMs >= (durationMs * 0.75).round();

  factory SegmentModel.fromItemModel(
    SegmentItemModel model,
    BlockConfigMixin? config, {
    int? videoDurationMs,
  }) {
    final segmentType = SegmentType.values.byName(model.category);
    final segment = (model.segment[0], model.segment[1]);
    SkipType skipType;
    if (config != null) {
      skipType = config.blockSettings[segmentType.index].second;
      if (skipType != SkipType.showOnly) {
        if (segment.isEq || segment.length < config.blockLimit) {
          skipType = SkipType.showOnly;
        } else if ((skipType == SkipType.alwaysSkip ||
                skipType == SkipType.skipOnce) &&
            (model.actionType == ActionType.mute.name ||
                (videoDurationMs != null &&
                    needsSkipGuard(segment.length, videoDurationMs)))) {
          // 仅音频需要静音的片段可能含正常画面，和超长片段一样由用户决定是否跳过。
          skipType = SkipType.skipManually;
        }
      }
    } else {
      skipType = Pref.pgcSkipType;
    }

    return SegmentModel(
      uuid: model.uuid,
      segmentType: segmentType,
      segment: segment,
      skipType: skipType,
      source: model.source ?? 0,
      confidence: model.confidence,
    );
  }

  @override
  int compareTo(SegmentModel other) => segment.$1.compareTo(other.segment.$1);
}

extension IntRecordExt on (int, int) {
  bool get isEq => $1 == $2;
  int get length => $2 - $1;
  bool contains(num other) => $1 <= other && other < $2;
}
