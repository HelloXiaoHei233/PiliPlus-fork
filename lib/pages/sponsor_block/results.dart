import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/pages/setting/widgets/select_dialog.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/pages/sponsor_block/status_card.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class SbResults extends StatelessWidget {
  final BlockMixin controller;
  const SbResults({super.key, required this.controller});

  String _source(List<SegmentModel> items, SbEngineStatus st) {
    if (items.isEmpty) {
      return st.running ? '本次音频识别' : '';
    }
    if (!controller.isBlock) return '番剧片段';
    if (items.every((item) => item.fromCommunity)) return '';
    return items
        .map(
          (item) => item.fromCommunity
              ? '社区'
              : switch (SbSegmentSource.fromCode(item.source)) {
                  SbSegmentSource.legacy => '导入标记数据',
                  SbSegmentSource.manual => '手动标记',
                  SbSegmentSource.aiLive => '本次音频识别',
                  _ => '本地已保存记录',
                },
        )
        .toSet()
        .join('、');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Obx(() {
      final st = controller.sbStatus;
      final items = controller.sbSegmentListRx.toList();
      final identity = controller.sbListIdentity;
      final resetting = controller.sbResetting;
      final scanning = st.running;
      final notice = controller.sbCommunityStatus.value;
      final creator = controller.sbCreator.value;
      final chapters = controller.sbChapterHints.toList();
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(
          16,
          4,
          16,
          16 + MediaQuery.viewPaddingOf(context).bottom,
        ),
        children: [
          SbStatusCard(status: st, source: _source(items, st)),
          if (notice.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
              child: Row(
                children: [
                  Icon(
                    Icons.public,
                    size: 17,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(notice, style: theme.textTheme.bodyMedium),
                  ),
                ],
              ),
            ),
          if (creator != null && creator > 0)
            SwitchListTile(
              dense: true,
              contentPadding: const EdgeInsets.only(left: 4),
              title: const Text('对此 UP 主仅提示'),
              value: controller.sbManualOnly.value,
              onChanged: (v) {
                if (controller.sbCreator.value != creator) return;
                final ids = {...controller.sbDevice.manualUps};
                if (v) {
                  ids.add(creator);
                } else {
                  ids.remove(creator);
                }
                controller.sbDevice.save(manualUps: ids);
              },
            ),
          if (SbDevice.dev && chapters.isNotEmpty)
            ListenableBuilder(
              listenable: controller.sbDevice,
              builder: (_, _) => !controller.sbDevice.chapterHints
                  ? const SizedBox.shrink()
                  : Column(
                      children: [
                        for (final c in chapters)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.bookmark_outline),
                            title: Text(
                              c.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '章节提示 · ${DurationUtils.formatDuration(c.start)} · 不自动跳过',
                            ),
                            onTap: () {
                              if (!controller.sbChapterHints.contains(c) ||
                                  !controller.ownsSkipPlayer) {
                                return;
                              }
                              Get.back();
                              controller.onChapterSeek(
                                Duration(seconds: c.start),
                              );
                            },
                          ),
                      ],
                    ),
            ),
          if (items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 18),
              child: Text(
                scanning
                    ? '检出后将实时显示'
                    : st.phase == SbEnginePhase.completed
                    ? '未检测到有效片段'
                    : st.phase == SbEnginePhase.databaseOnly
                    ? '暂无匹配'
                    : '暂无片段',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            )
          else ...[
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: Text(
                    '片段 · ${items.length}',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                if (controller.hasUnsavedLiveSbSegments &&
                    !(scanning && st.forceRescan) &&
                    (!Pref.sbAutoSaveHit || !scanning))
                  TextButton.icon(
                    onPressed: resetting
                        ? null
                        : () {
                            if (identical(
                              identity,
                              controller.sbListIdentity,
                            )) {
                              controller.saveLiveSbSegments();
                            }
                          },
                    icon: const Icon(Icons.save_outlined, size: 18),
                    label: const Text('保存识别结果'),
                  ),
              ],
            ),
            for (final item in items)
              _segment(
                context,
                item,
                identity,
                resetting ||
                    (scanning &&
                        st.forceRescan &&
                        item.source == SbSegmentSource.aiLive.code),
              ),
          ],
        ],
      );
    });
  }

  Widget _segment(
    BuildContext context,
    SegmentModel item,
    Object identity,
    bool resetting,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final source = item.fromCommunity
        ? null
        : SbSegmentSource.fromCode(item.source);
    final confidence = item.confidence;
    final badge = !controller.isBlock
        ? '番剧'
        : source == null
        ? '社区'
        : confidence != null &&
              (source == SbSegmentSource.aiLive ||
                  source == SbSegmentSource.aiCache ||
                  source == SbSegmentSource.aiPartial)
        ? '${source.badge} ${(confidence * 100).round()}%'
        : source.badge;
    final (start, end) = item.segment;
    final full = start == 0 && end == 0;
    String time(int ms) => DurationUtils.formatDuration((ms / 1000).round());
    final duration = (end - start) / 1000;
    final seconds = duration < 1
        ? duration.toStringAsFixed(1)
        : duration.round().toString();
    final range = full
        ? '整片标记'
        : start == end
        ? time(start)
        : '${time(start)} 至 ${time(end)} · 共 $seconds 秒';
    final rule = switch (item.skipType) {
      SkipType.alwaysSkip || SkipType.skipOnce => '自动跳过',
      _ => item.skipType.label,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 10, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Icon(
                    Icons.circle,
                    size: 10,
                    color: controller
                        .blockConfig
                        .blockColor[item.segmentType.index],
                  ),
                  Text(
                    item.segmentType.title,
                    style: theme.textTheme.titleSmall,
                  ),
                  Text(
                    badge,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.primary,
                    ),
                  ),
                  Text(
                    rule,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(range, style: theme.textTheme.bodyMedium),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!full)
                    TextButton(
                      onPressed: () {
                        Get.back();
                        controller.jumpToSegmentStart(item);
                      },
                      child: const Text('跳至起点'),
                    ),
                  if (end > start)
                    TextButton(
                      onPressed: () {
                        Get.back();
                        controller.onSkip(item, isSkip: false);
                      },
                      child: const Text('跳过此段'),
                    ),
                  if (controller.isBlock &&
                      !controller.isFileSource &&
                      item.fromCommunity)
                    TextButton(
                      onPressed: resetting
                          ? null
                          : () => controller.ignoreCommunity(item),
                      child: const Text('本次忽略'),
                    )
                  else if (controller.isBlock &&
                      !controller.isFileSource &&
                      item.uuid.isNotEmpty) ...[
                    IconButton(
                      tooltip: '改类别',
                      icon: const Icon(Icons.edit_outlined, size: 20),
                      onPressed: resetting
                          ? null
                          : () => _changeCategory(context, item, identity),
                    ),
                    IconButton(
                      tooltip: '删除',
                      icon: Icon(
                        Icons.delete_outline,
                        size: 20,
                        color: resetting ? null : cs.error,
                      ),
                      onPressed: resetting
                          ? null
                          : () {
                              if (identical(
                                identity,
                                controller.sbListIdentity,
                              )) {
                                controller.removeSbSegment(item);
                              }
                            },
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _changeCategory(
    BuildContext context,
    SegmentModel item,
    Object identity,
  ) async {
    final selected = await showDialog<SegmentType>(
      context: context,
      builder: (_) => SelectDialog<SegmentType>(
        title: '修改片段类别',
        value: item.segmentType,
        values: [
          for (final type in SegmentType.values)
            if (type.toActionType.any(
              (action) =>
                  item.segmentType.toActionType.contains(action) &&
                  (item.segment.isEq
                      ? action.name == 'full' || action.name == 'poi'
                      : action.name == 'skip' || action.name == 'mute'),
            ))
              (type, type.title),
        ],
      ),
    );
    if (selected != null &&
        selected != item.segmentType &&
        identical(identity, controller.sbListIdentity)) {
      await controller.changeSbSegmentCategory(item, selected);
    }
  }
}
