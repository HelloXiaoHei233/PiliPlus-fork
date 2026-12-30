import 'dart:io' show Platform;

import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class SbDownloadIndicator extends StatelessWidget {
  const SbDownloadIndicator({super.key, this.includeModelUpdate = false});

  final bool includeModelUpdate;

  @override
  Widget build(BuildContext context) => Obx(() {
    final manager = SbModelManager.instance;
    final progress =
        manager.download.value ??
        (includeModelUpdate ? manager.modelUpdateDownload.value : null);
    if (progress == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  progress.title,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (progress.canCancel)
                TextButton(
                  onPressed: manager.cancelDownload,
                  child: const Text('取消'),
                ),
            ],
          ),
          if (progress.stats case final stats?)
            Text(stats, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 6),
          LinearProgressIndicator(value: progress.fraction),
        ],
      ),
    );
  });
}

class SbScanProgress extends StatelessWidget {
  final SbEngineStatus status;
  const SbScanProgress(this.status, {super.key});

  static String _time(double seconds) {
    final s = seconds.round();
    return '${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final st = status;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final loading = st.phase == SbEnginePhase.loadingModel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                st.phase == SbEnginePhase.databaseOnly &&
                        SbDevice.instance.mixed
                    ? 'AI 识别已关闭'
                    : st.phase.label,
                style: theme.textTheme.titleSmall,
              ),
            ),
            if (st.speedMultiplier > 0)
              Text(
                '${st.speedMultiplier.toStringAsFixed(1)}x',
                style: theme.textTheme.labelLarge?.copyWith(color: cs.primary),
              ),
          ],
        ),
        if (st.totalSec > 0) ...[
          const SizedBox(height: 10),
          TweenAnimationBuilder<double>(
            tween: Tween(end: st.progress),
            duration: const Duration(milliseconds: 220),
            builder: (_, value, _) => LinearProgressIndicator(
              value: loading ? null : value,
              minHeight: 5,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          if (!loading) ...[
            const SizedBox(height: 8),
            Text(
              '累计扫描 ${_time(st.scannedSec)} / ${_time(st.totalSec)} · ${(st.progress * 100).toStringAsFixed(1)}%',
              style: theme.textTheme.bodySmall,
            ),
          ],
        ],
        if (st.detail.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            st.detail,
            style: theme.textTheme.bodySmall?.copyWith(
              color: st.phase == SbEnginePhase.error
                  ? cs.error
                  : cs.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}

class SbStatusCard extends StatelessWidget {
  final SbEngineStatus status;
  final String source;
  const SbStatusCard({super.key, required this.status, required this.source});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Material(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (Platform.isAndroid &&
                status.phase != SbEnginePhase.databaseOnly) ...[
              Obx(() {
                final engine = SbAiEngine.instance;
                final resident = engine.loadedInfo;
                final current = status.running ? engine.currentInfo : null;
                final minutes = status.forceRescan
                    ? 0
                    : Pref.sbLookaheadMinutes;
                Widget modelName(SbModelInfo? info) => Text(
                  info == null
                      ? SbModelTier.fromCode(Pref.sbModelTier).title
                      : info.version == '版本未知'
                      ? info.title
                      : '${info.title} · ${info.version}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                );
                Widget modelLine(SbModelInfo? info) {
                  final loaded = info != null && identical(resident, info);
                  return Row(
                    children: [
                      Flexible(child: modelName(info)),
                      const SizedBox(width: 8),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: loaded
                              ? cs.secondaryContainer
                              : cs.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          child: Text(
                            loaded ? '已加载' : '未加载',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: loaded
                                  ? cs.onSecondaryContainer
                                  : cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                }

                final mode = status.throttleTitle(
                  SbThrottleMode.fromCode(Pref.sbThrottleMode),
                );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (current != null)
                      modelLine(current)
                    else
                      FutureBuilder<SbModelInfo>(
                        future: SbModelManager.instance.selectedInfo(),
                        builder: (_, snapshot) => modelLine(snapshot.data),
                      ),
                    if (SbDevice.dev &&
                        engine.acceleration.value.isNotEmpty &&
                        resident != null)
                      Text(
                        engine.acceleration.value,
                        style: theme.textTheme.bodySmall,
                      ),
                    const SizedBox(height: 5),
                    Text(
                      '$mode · ${minutes <= 0 ? '完整视频' : '超前 $minutes 分钟'}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                );
              }),
              const SbDownloadIndicator(),
              const Divider(height: 26),
            ],
            SbScanProgress(status),
            if (source.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '来源 · $source',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.primary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
