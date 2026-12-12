import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_info.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_manager.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

class SbDownloadIndicator extends StatelessWidget {
  const SbDownloadIndicator({super.key});

  @override
  Widget build(BuildContext context) => Obx(() {
    final manager = SbModelManager.instance;
    final progress = manager.download.value;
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
                  progress.text,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              if (progress.canCancel)
                TextButton(
                  onPressed: manager.cancelDownload,
                  child: const Text('取消'),
                ),
            ],
          ),
          const SizedBox(height: 4),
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
              child: Text(st.phase.label, style: theme.textTheme.titleSmall),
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
              '已扫描 ${_time(st.scannedSec)} / ${_time(st.totalSec)} · ${(st.progress * 100).toStringAsFixed(1)}%',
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
            Obx(() {
              final engine = SbAiEngine.instance;
              final loaded = engine.modelLoadedRx.value;
              final phase = engine.status.value.phase;
              final tier =
                  engine.loadedTier ?? SbModelTier.fromCode(Pref.sbModelTier);
              final minutes = Pref.sbLookaheadMinutes;
              final mode = SbThrottleMode.fromCode(Pref.sbThrottleMode).title;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: !loaded && tier == SbModelTier.full
                            ? FutureBuilder<SbModelInfo?>(
                                future: SbModelManager.instance.installedInfo(),
                                builder: (_, snapshot) => Text(
                                  snapshot.data?.title ??
                                      SbModelTier.lite.title,
                                  style: theme.textTheme.titleSmall,
                                ),
                              )
                            : Text(
                                engine.loadedInfo?.title ?? tier.title,
                                style: theme.textTheme.titleSmall,
                              ),
                      ),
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
                      if (loaded &&
                          !phase.isActive &&
                          !engine.hasActiveScan) ...[
                        const Spacer(),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: engine.unloadModels,
                          child: const Text('卸载模型'),
                        ),
                      ],
                    ],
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
