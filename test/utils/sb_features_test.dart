import 'dart:typed_data';

import 'package:PiliPlus/services/sponsor_block/sb_features.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'merged tail spans two pages and survives eviction and reverse seek',
    () async {
      final cache = SbFeatureCache(
        bvid: 'BVtail',
        cid: 1,
        modelKey: 'k',
        totalBins: 7342,
        totalDurationSec: 1835.5,
      );
      void write(int plan, int lo, int hi, {bool restoring = false}) {
        final data = Float32List((hi - lo) * 512);
        for (int i = lo; i < hi; i++) {
          data[(i - lo) * 512] = i.toDouble();
        }
        cache.writeBins(
          keepStartBin: lo,
          keepEndBin: hi,
          planIndex: plan,
          restoring: restoring,
          localFeats: data,
          localAcoustic: Float32List((hi - lo) * 8),
        );
      }

      write(60, 7200, 7342);
      for (int i = 59; i >= 0; i--) {
        write(i, i * 120, (i + 1) * 120);
      }
      expect(cache.complete, isTrue);
      expect(cache.resident(7200, 7342), isFalse);
      cache.refill = (a, b) async {
        write(60, 7200, 7342, restoring: true);
      };
      await cache.prepare(7200, 7342);
      final tail = cache.readFeatures(7200, 7342);
      expect(tail.first, 7200);
      expect(tail[141 * 512], 7341);
      expect(cache.residentPages, 60);
    },
  );

  test('left extension and a middle seek cover their actual seed', () {
    expect(sbHeadWindow(2280, 8400, 2280), (2280, 7080));
    expect(sbHeadWindow(0, 4920, 4800), (120, 4920));
    expect(sbHeadWindow(0, 20000, 10000), (7600, 12400));
  });

  test('refill preserves the last writer of fractional overlaps', () async {
    final cache = SbFeatureCache(
      bvid: 'BVedge',
      cid: 1,
      modelKey: 'k',
      totalBins: 8000,
      totalDurationSec: 2000,
    );
    void write(int bin, int plan, {bool restoring = false}) {
      cache.writeBins(
        keepStartBin: bin,
        keepEndBin: bin + 1,
        planIndex: plan,
        localFeats: Float32List(512)..[0] = plan.toDouble(),
        localAcoustic: Float32List(8),
        restoring: restoring,
      );
    }

    write(119, 1);
    write(119, 2);
    for (int page = 1; page <= 60; page++) {
      write(page * 120, 3);
    }
    write(119, 1, restoring: true);
    expect(cache.resident(119, 120), isFalse);
    write(119, 2, restoring: true);
    expect(cache.readFeatures(119, 120).first, 2);
  });

  test(
    'ten hours retain at most 30 minutes; cold pages must be refilled',
    () async {
      final cache = SbFeatureCache(
        bvid: 'BVlong',
        cid: 1,
        modelKey: 'model',
        totalBins: 144000,
        totalDurationSec: 36000,
      );
      final features = Float32List(120 * 512), acoustic = Float32List(120 * 8);
      void write(int page, {bool restoring = false}) {
        features[0] = page + 1.0;
        cache.writeBins(
          keepStartBin: page * 120,
          keepEndBin: page * 120 + 120,
          localFeats: features,
          localAcoustic: acoustic,
          restoring: restoring,
        );
      }

      for (int i = 0; i < 1200; i++) {
        write(i);
        expect(cache.residentPages, lessThanOrEqualTo(60));
      }
      expect(cache.complete, isTrue);
      expect(cache.isRangeCovered(0, 36000), isTrue);
      expect(() => cache.readFeatures(0, 1), throwsStateError);
      cache.refill = (a, b) async {
        for (int i = a ~/ 120; i * 120 < b; i++) write(i, restoring: true);
      };
      for (final start in [0, 85000, 1200, 139200]) {
        await cache.prepare(start, start + 4800);
        final rows = cache.readFeatures(start, start + 4800);
        for (int i = start; i < start + 4800; i++) {
          expect(rows[(i - start) * 512], i % 120 == 0 ? i ~/ 120 + 1 : 0);
        }
        expect(cache.residentPages, 60);
      }
    },
  );
}
