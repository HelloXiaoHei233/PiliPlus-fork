import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/services/sponsor_block/sb_ai_engine.dart';
import 'package:PiliPlus/utils/update.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
    final smart = SbSmartThrottle();
    smart.observe(45, true);
    expect(smart.select(80, 45, 75), full);
    smart.observe(110, false);
    expect(smart.select(110, 110, 140), balanced);
    expect(smart.select(240, 140, 170), eco);
    smart.observe(170, true);
    expect(smart.select(20, 170, 200), full);
    smart.observe(2500, true);
    expect(smart.select(90, 60, 90), balanced);
    smart.reset();
    expect(smart.select(250, 90, 120), eco);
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
