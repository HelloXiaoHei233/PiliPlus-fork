import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';

class SbWriteSuperseded implements Exception {
  const SbWriteSuperseded();
}

bool sbRangesOverlap(int start, int end, int a, int b) {
  final overlap = (end < b ? end : b) - (start > a ? start : a);
  return overlap > 0 &&
      overlap * 2 >= (end - start < b - a ? end - start : b - a);
}

/// 片段来源标识
enum SbSegmentSource {
  legacy(0, '导入', '导入的标记数据'),
  aiCache(1, '自动识别', '自动识别并保存的标记'),
  manual(2, '手动', '本地手动添加或修改的标记'),
  aiLive(3, '本次识别', '本次播放识别出的标记');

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
  lite(0, '轻量模型', '内置，体积小、速度快，适合日常使用'),
  full(1, '完整模型', '体积约 175 MB，识别精度略高，耗电与内存占用更大');

  final int code;
  final String title;
  final String subtitle;
  const SbModelTier(this.code, this.title, this.subtitle);

  static SbModelTier fromCode(int code) =>
      code == 1 ? SbModelTier.full : SbModelTier.lite;
}

/// 本地推理速度档位
enum SbThrottleMode {
  full(0, '全速', '不额外限速，尽快完成识别', 2, 1.0, 0.0),
  balanced(1, '均衡', '平衡识别速度与设备发热', 2, 0.25, 5.0),
  eco(2, '省电', '单线程低功耗运行，减少资源占用', 1, 0.15, 3.0);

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

/// 本地识别运行状态
enum SbEnginePhase {
  idle('待命'),
  hitLocal('已匹配本地标记'),
  loadingModel('正在加载模型'),
  scanning('正在识别片段'),
  paused('已暂停识别'),
  completed('识别完成'),
  disabled('未开启自动识别'),
  error('识别出错');

  final String label;
  const SbEnginePhase(this.label);

  bool get isActive =>
      this == SbEnginePhase.loadingModel || this == SbEnginePhase.scanning;
}

class SbEngineStatus {
  final SbEnginePhase phase;
  final String? bvid;
  final int? cid;
  final double scannedSec;
  final double speedMultiplier;
  final double totalSec;
  final String detail;
  final SbModelTier activeTier;
  final bool lowBattery;
  final bool forceRescan;

  bool get running =>
      phase.isActive || (phase == SbEnginePhase.paused && !lowBattery);

  const SbEngineStatus({
    this.phase = SbEnginePhase.idle,
    this.bvid,
    this.cid,
    this.scannedSec = 0,
    this.speedMultiplier = 0,
    this.totalSec = 0,
    this.detail = '',
    this.activeTier = SbModelTier.lite,
    this.lowBattery = false,
    this.forceRescan = false,
  });

  double get progress =>
      totalSec > 0 ? (scannedSec / totalSec).clamp(0.0, 1.0) : 0.0;

  SbEngineStatus copyWith({
    SbEnginePhase? phase,
    String? bvid,
    int? cid,
    double? scannedSec,
    double? speedMultiplier,
    double? totalSec,
    String? detail,
    SbModelTier? activeTier,
    bool? lowBattery,
  }) {
    return SbEngineStatus(
      phase: phase ?? this.phase,
      bvid: bvid ?? this.bvid,
      cid: cid ?? this.cid,
      scannedSec: scannedSec ?? this.scannedSec,
      speedMultiplier: speedMultiplier ?? this.speedMultiplier,
      totalSec: totalSec ?? this.totalSec,
      detail: detail ?? this.detail,
      activeTier: activeTier ?? this.activeTier,
      lowBattery: lowBattery ?? this.lowBattery,
      forceRescan: forceRescan,
    );
  }
}

/// 本地统计数据汇总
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
    if (totalSec < 60) return '$totalSec秒';
    final hours = totalSec ~/ 3600;
    final minutes = (totalSec % 3600) ~/ 60;
    if (hours <= 0) return '$minutes分钟';
    return '$hours小时$minutes分';
  }
}

/// 音频模型解码出的时间轴片段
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
