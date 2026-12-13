import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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

  test('only a lookahead hold has a running task', () {
    const hold = SbEngineStatus(phase: SbEnginePhase.paused);
    expect(hold.running, isTrue);
    expect(hold.copyWith(lowBattery: true).running, isFalse);
    const forced = SbEngineStatus(forceRescan: true);
    expect(forced.copyWith(phase: SbEnginePhase.scanning).forceRescan, isTrue);
  });
}
