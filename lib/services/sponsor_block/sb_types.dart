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
  aiLive(3, '本次识别', '本次播放识别出的标记'),
  aiPartial(4, '部分识别', '未完成扫描中已稳定保存的标记');

  final int code;
  final String badge;
  final String desc;
  const SbSegmentSource(this.code, this.badge, this.desc);

  static SbSegmentSource fromCode(int code) => switch (code) {
    0 => SbSegmentSource.legacy,
    1 => SbSegmentSource.aiCache,
    2 => SbSegmentSource.manual,
    4 => SbSegmentSource.aiPartial,
    _ => SbSegmentSource.aiLive,
  };
}

/// 模型档位
enum SbModelTier {
  lite(0, '内置模型', '速度快，适合日用'),
  // Compatibility only: never offered as a new selection.
  legacyFull(1, '旧完整模型', '待处理'),
  database(2, '关闭 AI 识别', '仅使用本地数据库'),
  custom(3, '自定义模型', '使用自己提供的模型');

  final int code;
  final String title;
  final String subtitle;
  const SbModelTier(this.code, this.title, this.subtitle);

  static SbModelTier fromCode(int code) => switch (code) {
    1 => legacyFull,
    2 => database,
    3 => custom,
    _ => lite,
  };
}

/// 本地推理速度档位
enum SbThrottleMode {
  full(0, '全速', '不额外限速，尽快完成识别', 2, 1.0, 0.0),
  balanced(1, '均衡', '平衡识别速度与设备发热', 2, 0.25, 5.0),
  eco(2, '省电', '单线程低功耗运行，减少资源占用', 1, 0.15, 3.0),
  smart(3, '智能', '根据扫描进度自动调节速度', 2, 0.25, 5.0);

  final int code;
  final String title;
  final String subtitle;
  final int intraThreads;
  final double maxDutyCycle;
  final double targetSpeed;

  static const _fullToBalancedLeadSec = 75.0;
  static const _balancedToFullLeadSec = 45.0;
  static const _balancedToEcoLeadSec = 210.0;
  static const _ecoToBalancedLeadSec = 150.0;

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
    3 => SbThrottleMode.smart,
    _ => SbThrottleMode.balanced,
  };

  static SbThrottleMode smartForLookahead(
    double seconds,
    SbThrottleMode current,
  ) {
    if (seconds <= _balancedToFullLeadSec) return full;
    if (seconds >= _balancedToEcoLeadSec) return eco;
    if (current == full && seconds < _fullToBalancedLeadSec) return full;
    if (current == eco && seconds > _ecoToBalancedLeadSec) return eco;
    return balanced;
  }
}

class SbPolicy {
  static const defaults = SbPolicy(0.85, 0.65);

  final double sponsor;
  final double other;
  const SbPolicy(this.sponsor, this.other);

  String get key =>
      's${sponsor.toStringAsFixed(2)}|o${other.toStringAsFixed(2)}';
  String profile(String model) => '$model|sb-decoder-v2|$key';
}

/// Only the real right frontier can defer a slowdown. A seek or a closed
/// segment ends the lock; falling behind always permits an immediate speedup.
class SbSmartThrottle {
  SbThrottleMode _speed = SbThrottleMode.full;
  SbThrottleMode get speed => _speed;
  double? _frontier;
  void reset() {
    _frontier = null;
    _speed = SbThrottleMode.full;
  }

  void observe(double end, bool open) => _frontier = open ? end : null;

  SbThrottleMode select(double lead, double start, double end) {
    final edge = _frontier;
    if (edge != null && (start > edge + 2 || end < edge - 2)) _frontier = null;
    final next = SbThrottleMode.smartForLookahead(lead, _speed);
    if (_frontier == null || next.code < _speed.code) _speed = next;
    if (_frontier != null) _frontier = end;
    return _speed;
  }
}

typedef SbCore = ({int startMs, int endMs});

bool sbInsideCore(int start, int end, SbCore core) =>
    start >= core.startMs && end <= core.endMs;

/// 本地识别运行状态
enum SbEnginePhase {
  idle('待命'),
  hitLocal('已匹配本地标记'),
  loadingModel('正在加载模型'),
  scanning('正在识别片段'),
  paused('已暂停识别'),
  manualPaused('本次播放已暂停扫描'),
  databaseOnly('仅本地数据库'),
  completed('识别完成'),
  disabled('未开启自动识别'),
  error('识别出错');

  final String label;
  const SbEnginePhase(this.label);

  bool get isActive =>
      this == SbEnginePhase.loadingModel || this == SbEnginePhase.scanning;
}

class SbEngineStatus {
  static String aheadDetail(double leadSec) {
    final seconds = leadSec.floor();
    return '已读取前方 ${seconds ~/ 60}分${seconds % 60}秒音频，随播放继续';
  }

  final SbEnginePhase phase;
  final String? bvid;
  final int? cid;
  final double scannedSec;
  final double speedMultiplier;
  final SbThrottleMode smartSpeed;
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
    this.smartSpeed = SbThrottleMode.full,
    this.totalSec = 0,
    this.detail = '',
    this.activeTier = SbModelTier.lite,
    this.lowBattery = false,
    this.forceRescan = false,
  });

  String throttleTitle(SbThrottleMode configured) {
    if (configured == SbThrottleMode.smart &&
        (phase == SbEnginePhase.scanning ||
            (phase == SbEnginePhase.paused && !lowBattery))) {
      return '${configured.title}${smartSpeed.title}';
    }
    return configured.title;
  }

  double get progress =>
      totalSec > 0 ? (scannedSec / totalSec).clamp(0.0, 1.0) : 0.0;

  SbEngineStatus copyWith({
    SbEnginePhase? phase,
    String? bvid,
    int? cid,
    double? scannedSec,
    double? speedMultiplier,
    SbThrottleMode? smartSpeed,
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
      smartSpeed: smartSpeed ?? this.smartSpeed,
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
  final int dbFileSizeBytes;

  const SbLocalStats({
    this.skipCount = 0,
    this.savedSeconds = 0,
    this.aiScannedVideos = 0,
    this.legacySegmentCount = 0,
    this.aiSavedSegmentCount = 0,
    this.manualSegmentCount = 0,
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
