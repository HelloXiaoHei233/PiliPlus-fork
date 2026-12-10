import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';

/// 数据段来源标识
enum SbSegmentSource {
  legacy(0, '历史库', '导入的社区历史标记库'),
  aiCache(1, 'AI 缓存', '端侧 AI 自动识别并保存的记录'),
  manual(2, '本地手动', '本地手动打点或编辑的标记'),
  aiLive(3, 'AI 实时', '本次播放端侧 AI 实时识别（尚未落库）'),
  ;

  final int code;
  final String badge;
  final String desc;
  const SbSegmentSource(this.code, this.badge, this.desc);

  static SbSegmentSource fromCode(int code) => switch (code) {
    0 => SbSegmentSource.legacy,
    1 => SbSegmentSource.aiCache,
    2 => SbSegmentSource.manual,
    _ => SbSegmentSource.aiLive,
  };
}

/// 模型档位
enum SbModelTier {
  liteV13(
    0,
    'v1.3 轻量蒸馏版（内置默认）',
    '14 层 Mixed-QAT 蒸馏权重（34.7 MiB），F1 0.9068，精确率 98.1%，低功耗高速推理',
  ),
  fullV1(
    1,
    'v1-full 高精度完整版（按需下载）',
    '70 层 SenseVoice 完整权重（175.3 MiB），峰值 F1 0.9193，适合高性能设备',
  ),
  ;

  final int code;
  final String title;
  final String subtitle;
  const SbModelTier(this.code, this.title, this.subtitle);

  static SbModelTier fromCode(int code) =>
      code == 1 ? SbModelTier.fullV1 : SbModelTier.liteV13;
}

/// 端侧推理算力限制档位
enum SbThrottleMode {
  full(0, '全速模式', '不限制占空比，最多使用 2 个推理线程尽快完成扫描', 2, 1.0, 0.0),
  balanced(1, '均衡模式（推荐）', '限制最大 25% 占空比与 5x 实时速率，兼顾发热与超前跳过', 2, 0.25, 5.0),
  eco(2, '省电静音', '单线程运行，限制 15% 占空比与 3x 实时速率，最低资源占用', 1, 0.15, 3.0),
  ;

  final int code;
  final String title;
  final String subtitle;
  final int intraThreads;
  final double maxDutyCycle;
  final double targetSpeed;

  const SbThrottleMode(
    this.code,
    this.title,
    this.subtitle,
    this.intraThreads,
    this.maxDutyCycle,
    this.targetSpeed,
  );

  static SbThrottleMode fromCode(int code) => switch (code) {
    0 => SbThrottleMode.full,
    2 => SbThrottleMode.eco,
    _ => SbThrottleMode.balanced,
  };
}

/// 端侧 AI 当前运行状态
enum SbEnginePhase {
  idle('空闲待命'),
  hitLocal('已命中本地库'),
  loadingModel('正在加载端侧模型'),
  scanning('端侧 AI 音频扫描中'),
  paused('已暂停扫描（超前缓冲充足）'),
  completed('端侧 AI 扫描完成'),
  circuitBroken('已熔断降级（仅本地库）'),
  disabled('端侧 AI 未启用'),
  error('分析异常'),
  ;

  final String label;
  const SbEnginePhase(this.label);
}

class SbEngineStatus {
  final SbEnginePhase phase;
  final String? bvid;
  final int? cid;
  final double scannedSec;
  final double totalSec;
  final String detail;
  final SbModelTier activeTier;

  const SbEngineStatus({
    this.phase = SbEnginePhase.idle,
    this.bvid,
    this.cid,
    this.scannedSec = 0,
    this.totalSec = 0,
    this.detail = '',
    this.activeTier = SbModelTier.liteV13,
  });

  double get progress =>
      totalSec > 0 ? (scannedSec / totalSec).clamp(0.0, 1.0) : 0.0;

  SbEngineStatus copyWith({
    SbEnginePhase? phase,
    String? bvid,
    int? cid,
    double? scannedSec,
    double? totalSec,
    String? detail,
    SbModelTier? activeTier,
  }) {
    return SbEngineStatus(
      phase: phase ?? this.phase,
      bvid: bvid ?? this.bvid,
      cid: cid ?? this.cid,
      scannedSec: scannedSec ?? this.scannedSec,
      totalSec: totalSec ?? this.totalSec,
      detail: detail ?? this.detail,
      activeTier: activeTier ?? this.activeTier,
    );
  }
}

/// 离线统计数据汇总
class SbLocalStats {
  final int skipCount;
  final double savedSeconds;
  final int aiScannedVideos;
  final int legacySegmentCount;
  final int aiSavedSegmentCount;
  final int manualSegmentCount;
  final int uniqueVideoCount;
  final int dbFileSizeBytes;

  const SbLocalStats({
    this.skipCount = 0,
    this.savedSeconds = 0,
    this.aiScannedVideos = 0,
    this.legacySegmentCount = 0,
    this.aiSavedSegmentCount = 0,
    this.manualSegmentCount = 0,
    this.uniqueVideoCount = 0,
    this.dbFileSizeBytes = 0,
  });

  int get totalSegments =>
      legacySegmentCount + aiSavedSegmentCount + manualSegmentCount;

  String get formattedSavedTime {
    final totalSec = savedSeconds.round();
    if (totalSec < 60) return '${totalSec}秒';
    final hours = totalSec ~/ 3600;
    final minutes = (totalSec % 3600) ~/ 60;
    if (hours <= 0) return '$minutes分钟';
    return '$hours小时$minutes分';
  }
}

/// 端侧 AI 解码出的原始片段
class SbPredictedSegment {
  final SegmentType category;
  final ActionType actionType;
  final double startSec;
  final double endSec;
  final double confidence;

  const SbPredictedSegment({
    required this.category,
    this.actionType = ActionType.skip,
    required this.startSec,
    required this.endSec,
    required this.confidence,
  });

  double get durationSec => endSec - startSec;
}
