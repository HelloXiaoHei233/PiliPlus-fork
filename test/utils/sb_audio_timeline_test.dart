import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/services/multi_thread/sidx.dart';
import 'package:PiliPlus/services/sponsor_block/sb_audio_fetcher.dart';
import 'package:PiliPlus/services/sponsor_block/sb_decoder.dart';
import 'package:PiliPlus/services/sponsor_block/sb_audio_timeline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_features.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  SbPcmRun run(
    double seconds, {
    List<int> pts = const [0, 0],
    bool first = false,
    bool last = false,
    double start = 25,
    int? input,
    double edit = 0,
    bool head = false,
    double coreStart = 30,
    double coreEnd = 60,
  }) => SbAudioTimeline.selectRun(
    samples: (seconds * 16000).round(),
    runs: pts,
    startsAtTrackHead: head || first,
    firstInputUs: input ?? (start * 1000000).round(),
    decodeStart: start,
    editOffset: edit,
    coreStart: coreStart,
    coreEnd: coreEnd,
    first: first,
    last: last,
  );

  test(
    'track-head decoding is independent of core ownership and seek order',
    () {
      final plans = SbAudioStreamFetcher.buildPlans([
        for (var i = 0; i < 4; i++)
          SidxSegment(
            start: i * 100,
            end: i * 100 + 99,
            startTime: 30.0 * i,
            endTime: i == 3 ? 90.06 : 30.0 * (i + 1),
          ),
      ]);
      expect(plans.map((p) => p.startsAtTrackHead), [true, true, false]);
      expect(plans.map((p) => p.isFirst), [true, false, false]);
      expect(plans.last.isLast, isTrue);
      expect(plans.last.keepEndSec, 90.06);
      expect(plans.last.byteEnd, 399);
      const delta = -2048 / 48000;
      for (final i in [1, 0, 1]) {
        final plan = plans[i];
        final start = SbAudioTimeline.align(
          0,
          plan.decodeStartSec,
          delta,
          first: plan.startsAtTrackHead,
        );
        expect(start, delta);
        for (final pts in [-42667, 0, -21333, 21333]) {
          final r = run(
            65,
            start: start,
            input: pts,
            edit: delta,
            first: plan.isFirst,
            head: plan.startsAtTrackHead,
            coreStart: plan.keepStartSec,
            coreEnd: plan.keepEndSec,
          );
          expect(
            r.decodeStart,
            closeTo(pts.abs() == 21333 ? -.021333 : delta, .000001),
          );
          expect(r.keepStart, plan.keepStartSec);
        }
      }
      expect(
        () => run(30, start: 0, head: true, pts: [0, 30045000]),
        throwsA(isA<HttpException>()),
      );
      expect(
        () => SbAudioTimeline.align(.045, 0, 0, first: true),
        throwsA(isA<HttpException>()),
      );
      expect(SbAudioTimeline.align(.045, .045, 0, first: true), .045);
      expect(
        () => SbAudioTimeline.align(0, 0, delta),
        throwsA(isA<HttpException>()),
      );
    },
  );

  test(
    'only an independent run may cover the core; inspect even discarded runs',
    () {
      final head = run(
        35,
        pts: [0, 0, 171, 21333],
        first: true,
        start: 0,
        coreStart: 0,
        coreEnd: 30,
      );
      expect(head.firstSample, 171);
      expect(head.keepStart, .021333);
      final tail = run(
        552160 / 16000,
        pts: [0, 0, 552000, 34520000],
        last: true,
        start: 55,
        coreStart: 60,
        coreEnd: 89.55,
      );
      expect(tail.endSample, 552000);
      expect(tail.keepEnd, 89.5);
      for (final pts in [
        [0, 0, 560000, 15000000],
        [0, 0, 0, 1000],
        [0, 0, 500000, 32000000, 490000, 36000000],
      ]) {
        expect(
          () => run(36, pts: pts, start: 0, coreStart: 0, coreEnd: 30),
          throwsA(isA<HttpException>()),
        );
      }
      expect(
        run(
          5.025,
          start: 55,
          coreStart: 60,
          coreEnd: 60.06,
          last: true,
        ).keepEnd,
        closeTo(60.025, .000001),
      );
      expect(
        () => run(5, start: 55, coreStart: 60, coreEnd: 60.06, last: true),
        throwsA(isA<HttpException>()),
      );
    },
  );

  test('fold short tails without truncating the padded encoder input', () {
    for (final end in [30.06, 33.2, 35.5, 35.99, 65.5]) {
      final chunks = buildOverlappingSubChunkPlan(
        totalSamples: ((end + 4) * 16000).round(),
        sampleRate: 16000,
        decodeStartSec: -2,
        keepStartSec: 0,
        keepEndSec: end,
      );
      var cursor = 0.0;
      for (final chunk in chunks) {
        expect(chunk.keepStartSec, cursor);
        final count = chunk.padEndSample - chunk.padStartSample;
        expect((1 + (count - 400) ~/ 160 + 5) ~/ 6, lessThanOrEqualTo(620));
        cursor = chunk.keepEndSec;
      }
      expect(cursor, end);
    }
  });

  test('absolute track edges close without filling pre-roll or padding', () {
    for (final start in [.045, .300]) {
      for (final tail in [.450, .550]) {
        final end = 90 - tail;
        SbAudioTimeline.checkTrack(start, end, 90);
        final first = run(
          35 - start,
          first: true,
          start: start,
          coreStart: start,
          coreEnd: 30,
        );
        final last = run(
          end - 55 - .035,
          last: true,
          start: 55,
          coreStart: 60,
          coreEnd: end,
        );
        final cache = SbFeatureCache(
          bvid: 'BVtrack',
          cid: 600,
          modelKey: 'A',
          totalBins: 360,
          totalDurationSec: 90,
        )..setTrack(start, end);
        cache.remember(120, 240);
        expect(cache.complete, isFalse);
        cache.acceptBounds(first: first.keepStart, last: last.keepEnd);
        cache.remember((first.keepStart * 4).floor(), 120);
        cache.remember(240, (last.keepEnd * 4).ceil());
        expect(cache.complete, isTrue);
        expect(cache.isRangeCovered(0, 90), isTrue);
        expect(cache.audioPosition(0), start);
        expect(cache.audioEndSec, closeTo(end - .035, .00001));
        if (start == .30) expect(cache.filledMask4Hz.first, 0);
        expect(cache.filledMask4Hz.last, 0);
        expect(cache.resident(cache.firstBin, cache.endBin), isFalse);
        expect(cache.totalDurationSec, 90);
      }
    }
  });

  test('the 120 ms tolerance applies only at genuine track edges', () {
    for (final shortage in [.1, .5]) {
      expect(() => run(35 - shortage), throwsA(isA<HttpException>()));
    }
    expect(() => run(34.5, last: true), throwsA(isA<HttpException>()));
    expect(run(34.9, last: true).keepEnd, closeTo(59.9, .0001));
    expect(
      () => SbAudioTimeline.checkTrack(0, 85, 90),
      throwsA(isA<HttpException>()),
    );
    expect(
      () => SbAudioTimeline.checkTrack(0, 9, 10),
      throwsA(isA<HttpException>()),
    );
    expect(
      () => SbAudioTimeline.align(.3, 0, 0, first: true),
      throwsA(isA<HttpException>()),
    );
    expect(SbAudioTimeline.align(.3, .3, 0, first: true), .3);
    expect(SbAudioTimeline.align(.3, 0, -.3, first: true), 0);
  });

  test('equal PCM length alone cannot certify internal continuity', () {
    expect(run(39).keepEnd, 60);
    expect(
      () => run(39, pts: [0, 0, 240000, 16000000]),
      throwsA(isA<HttpException>()),
    );
    expect(
      () => run(39, pts: [0, 0, 240000, 14900000]),
      throwsA(isA<HttpException>()),
    );
    final afterGap = run(39, pts: [0, 0, 32000, 3000000]);
    expect(afterGap.firstSample, 32000);
    expect(afterGap.decodeStart, 28);
    expect(run(39, pts: [0, 0, 576000, 37000000]).endSample, 576000);
  });

  test('edit list converts media time to movie time only once', () {
    Uint8List box(String type, List<int> payload) => Uint8List.fromList([
      ...(ByteData(4)..setUint32(0, 8 + payload.length)).buffer.asUint8List(),
      ...type.codeUnits,
      ...payload,
    ]);
    final movie = ByteData(16)..setUint32(12, 1000);
    for (final v in [0, 1]) {
      final width = v == 0 ? 4 : 8;
      final stride = width * 2 + 4;
      final edit = ByteData(8 + stride * 2)
        ..setUint8(0, v)
        ..setUint32(4, 2);
      void put(int offset, int value) {
        if (width == 4) {
          edit.setInt32(offset, value);
        } else {
          edit.setInt64(offset, value);
        }
      }

      put(8, 20);
      put(8 + width, -1);
      edit.setUint32(8 + width * 2, 65536);
      put(8 + stride, 90000);
      put(8 + stride + width, 2400);
      edit.setUint32(8 + stride + width * 2, 65536);
      final init = box('moov', [
        ...box('mvhd', movie.buffer.asUint8List()),
        ...box('trak', box('edts', box('elst', edit.buffer.asUint8List()))),
      ]);
      final delta = SbAudioTimeline.editOffset(init, 48000);
      expect(delta, closeTo(-.03, .000001));
      expect(SbAudioTimeline.align(30.03, 30, delta), closeTo(30, .000001));
      expect(
        () => SbAudioTimeline.align(30, 30, delta),
        throwsA(isA<HttpException>()),
      );
      for (final input in [30000000, 30030000, 0]) {
        expect(
          run(31, start: 30, input: input, edit: delta).decodeStart,
          closeTo(30, .000001),
        );
      }
    }
  });
}
