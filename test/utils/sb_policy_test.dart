import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/utils/update.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_test/flutter_test.dart';

class _Rules with BlockConfigMixin {}

void main() {
  test('ahead display uses complete seconds of audio, not decimal minutes', () {
    expect(SbEngineStatus.aheadDetail(5.8), '已读取前方 0分5秒音频，随播放继续');
    expect(SbEngineStatus.aheadDetail(59.99), '已读取前方 0分59秒音频，随播放继续');
    expect(SbEngineStatus.aheadDetail(60), '已读取前方 1分0秒音频，随播放继续');
    expect(SbEngineStatus.aheadDetail(210), '已读取前方 3分30秒音频，随播放继续');
  });

  test('only a valid low reading while discharging pauses automatic scans', () {
    for (final state in BatteryState.values) {
      for (final level in [-1, 0, 15, 19, 20, 100]) {
        expect(
          SbAiEngine.shouldPauseForBattery(level, state),
          state == BatteryState.discharging && [0, 15, 19].contains(level),
        );
      }
    }
  });

  test('malformed release responses cannot reach unchecked casts', () {
    for (final value in [
      null,
      'html',
      42,
      {},
      [],
      [null, 1],
      [
        {'tag_name': 3},
      ],
    ]) {
      expect(() => Update.releaseList(value), throwsFormatException);
    }
    expect(
      Update.releaseList([
        null,
        {'tag_name': 'android-5721'},
      ]),
      hasLength(1),
    );
  });

  test('fork updates select the highest stable numeric tag', () {
    Map release(String code) => {
      'draft': false,
      'prerelease': false,
      'tag_name': 'android-$code',
    };
    expect(
      Update.pickLatestForkAndroidRelease([
        release('999'),
        {...release('6000'), 'draft': true},
        {...release('5999'), 'prerelease': true},
        release('5708'),
        release('5703'),
        release('99999999999999999999999'),
        release('6001-dev'),
      ])?.$1,
      5708,
    );
    expect(
      Update.pickLatestForkAndroidRelease([null, {}, release('')]),
      isNull,
    );
  });

  test(
    'smart throttle switches with hysteresis instead of boundary flapping',
    () {
      expect(
        SbThrottleMode.smartForLookahead(74, SbThrottleMode.full),
        SbThrottleMode.full,
      );
      expect(
        SbThrottleMode.smartForLookahead(75, SbThrottleMode.full),
        SbThrottleMode.balanced,
      );
      expect(
        SbThrottleMode.smartForLookahead(44, SbThrottleMode.balanced),
        SbThrottleMode.full,
      );
      expect(
        SbThrottleMode.smartForLookahead(60, SbThrottleMode.balanced),
        SbThrottleMode.balanced,
      );
      expect(
        SbThrottleMode.smartForLookahead(210, SbThrottleMode.balanced),
        SbThrottleMode.eco,
      );
      expect(
        SbThrottleMode.smartForLookahead(150, SbThrottleMode.eco),
        SbThrottleMode.balanced,
      );
    },
  );

  test('smart lock follows the actual edge and never delays catch-up', () {
    const full = SbThrottleMode.full,
        balanced = SbThrottleMode.balanced,
        eco = SbThrottleMode.eco;
    for (final (start, boundary, expected) in [
      (full, 75, [full, balanced, balanced]),
      (balanced, 45, [full, full, balanced]),
      (balanced, 210, [balanced, eco, eco]),
      (eco, 150, [balanced, balanced, eco]),
    ]) {
      expect([
        for (final d in [-1, 0, 1])
          SbThrottleMode.smartForLookahead((boundary + d).toDouble(), start),
      ], expected);
    }
    final smart = SbSmartThrottle()..observe(45, true);
    expect(smart.select(80, 45, 75), full);
    smart.observe(110, false);
    expect(smart.select(110, 110, 140), balanced);
    expect(smart.select(240, 140, 170), eco);
    smart.observe(170, true);
    expect(smart.select(20, 170, 200), full);
    smart.observe(2500, true);
    expect(smart.select(90, 60, 90), balanced);
    smart.reset();
    expect(smart.speed, full);
    expect(smart.select(250, 90, 120), eco);
  });

  test('smart speed is shown only during scanning and lookahead holds', () {
    const smart = SbThrottleMode.smart;
    const scan = SbEngineStatus(phase: SbEnginePhase.scanning);
    expect(scan.throttleTitle(smart), '智能全速');
    final balanced = scan.copyWith(smartSpeed: SbThrottleMode.balanced);
    expect(balanced.throttleTitle(smart), '智能均衡');
    final hold = scan.copyWith(
      phase: SbEnginePhase.paused,
      smartSpeed: SbThrottleMode.eco,
    );
    expect(hold.throttleTitle(smart), '智能省电');
    expect(hold.throttleTitle(SbThrottleMode.full), '全速');
    expect(hold.copyWith(lowBattery: true).throttleTitle(smart), '智能');
    for (final phase in [SbEnginePhase.manualPaused, SbEnginePhase.completed]) {
      expect(hold.copyWith(phase: phase).throttleTitle(smart), '智能');
    }
  });

  test('mute prompts instead of auto-skipping without changing the marker', () {
    final rule = Pair(first: SegmentType.sponsor, second: SkipType.skipOnce);
    final config = _Rules()
      ..blockSettings = [rule]
      ..blockLimit = 1000;
    final item = SegmentItemModel(
      uuid: 'manual',
      category: 'sponsor',
      segment: [0, 5000],
      source: SbSegmentSource.manual.code,
    );
    SkipType resolve() => SegmentModel.fromItemModel(item, config).skipType;

    for (final type in SkipType.values) {
      rule.second = type;
      item.actionType = 'mute';
      final auto = type == SkipType.alwaysSkip || type == SkipType.skipOnce;
      expect(resolve(), auto ? SkipType.skipManually : type);
      expect(item.actionType, 'mute');
      item.actionType = 'skip';
      expect(resolve(), type);
    }
    rule.second = SkipType.skipOnce;
    item
      ..actionType = 'mute'
      ..segment = [0, 999];
    expect(resolve(), SkipType.showOnly);
  });

  test('an edited AI prediction remains manual through CSV export/import', () {
    const uuid = 'ai-BVx_123-0-90000-120000';
    expect(SbArchiveCodec.importSource('2', 'PiliPlus/manual', uuid), 2);
    expect(SbArchiveCodec.importSource('0', 'SponsorSkipperNet', uuid), 0);
    expect(SbArchiveCodec.importSource('', '', uuid), 1);
    expect(SbArchiveCodec.importSource('', 'PiliPlus/manual', uuid), 2);
  });

  test('an exhausted short island retains the failed-edge guard', () {
    SbPredictedSegment span(double a, double b) => SbPredictedSegment(
      category: SegmentType.sponsor,
      startSec: a,
      endSec: b,
      confidence: 0.9,
    );
    final old = span(70, 120);
    final safe = span(134, 139);
    final items = stabilizeStreamingSegments(
      existing: [old],
      incoming: [span(122.25, 130), safe, span(141, 150)],
      islandStart: 122.25,
      islandEnd: 152.25,
      totalDuration: 300,
      isFinalPass: false,
      minUnfinishedIslandSec: 0,
    );
    expect(items, [old, safe]);
  });

  test('final output merges within one island but not across a 9-bin hole', () {
    SbPredictedSegment span(double a, double b) => SbPredictedSegment(
      category: SegmentType.sponsor,
      startSec: a,
      endSec: b,
      confidence: 0.9,
    );
    final items = finalizeSbIslands([
      [span(122.25, 145)],
      [span(90, 99), span(100, 120)],
    ]);
    expect(items.map((s) => (s.startSec, s.endSec)), [
      (90.0, 120.0),
      (122.25, 145.0),
    ]);
  });

  test('only a lookahead hold has a running task', () {
    const hold = SbEngineStatus(phase: SbEnginePhase.paused);
    expect(hold.running, isTrue);
    expect(hold.copyWith(lowBattery: true).running, isFalse);
    const forced = SbEngineStatus(forceRescan: true);
    expect(forced.copyWith(phase: SbEnginePhase.scanning).forceRescan, isTrue);
  });
}
