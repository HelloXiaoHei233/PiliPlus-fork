import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';

/// 纯端侧空降助手存储与操作门面（原在线服务器逻辑已彻底移除，保留同名接口兼容下载与打点模块）
abstract final class SponsorBlock {
  static Future<LoadingState<List<SegmentItemModel>>> getSkipSegments({
    required String bvid,
    required int cid,
    bool singlePart = false,
  }) async {
    try {
      final list = await SbDatabase.instance.querySegments(
        singlePart: singlePart,
        bvid: bvid,
        cid: cid,
      );
      if (list.isEmpty) {
        return const Error('未命中本地库', code: 404);
      }
      return Success(list);
    } catch (e) {
      return Error(e.toString(), code: 500);
    }
  }

  static Future<LoadingState<List<SegmentItemModel>>> postSkipSegments({
    required String bvid,
    required int cid,
    required double videoDuration,
    required List<PostSegmentModel> segments,
  }) async {
    try {
      final saved = await SbDatabase.instance.saveManualSegments(
        bvid: bvid,
        cid: cid,
        videoDurationSec: videoDuration,
        segments: segments,
      );
      return Success(saved);
    } catch (e) {
      return Error(e.toString(), code: 500);
    }
  }

  static Future<LoadingState<void>> deleteSegment(String uuid) async {
    try {
      await SbDatabase.instance.deleteSegment(uuid);
      return const Success(null);
    } catch (e) {
      return Error(e.toString(), code: 500);
    }
  }

  static Future<LoadingState<void>> updateCategory({
    required String uuid,
    required SegmentType category,
  }) async {
    try {
      await SbDatabase.instance.updateSegmentCategory(uuid, category);
      return const Success(null);
    } catch (e) {
      return Error(e.toString(), code: 500);
    }
  }
}
