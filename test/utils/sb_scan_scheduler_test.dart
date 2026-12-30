import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final plans = List.generate(
    20,
    (i) => SbScanWindow(keepStartSec: i * 30.0, keepEndSec: (i + 1) * 30.0),
  );
  int? pick(
    double time,
    Set<int> pending, {
    double lead = 0,
    double context = 0,
    double target = 0,
    bool holding = false,
  }) => nextSbWindow(
    plans: plans,
    pending: pending,
    playhead: time,
    leadSec: lead,
    contextSec: context,
    targetSec: target,
    minContextSec: 120,
    holding: holding,
  );

  test(
    'latest committed seek wins even across adjacent slice boundaries',
    () async {
      var nativeMs = 29500;
      final cursor = SbScanCursor(() => nativeMs, 600);
      cursor.seek(const Duration(minutes: 8));
      cursor.seek(const Duration(minutes: 4));
      cursor.seek(const Duration(milliseconds: 30100));
      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(cursor.hasSeek, isTrue);
      expect(pick(cursor.takePlayhead(), {0, 1, 8, 16}), 1);
      expect(cursor.hasSeek, isFalse);
      expect(cursor.seconds, 30.1);
      nativeMs = 31200;
      expect(cursor.seconds, 31.2);
    },
  );

  test(
    'a stalled player does not undo a committed seek after two seconds',
    () async {
      var ms = 10000;
      final cursor = SbScanCursor(() => ms, 600)..windows = plans;
      final target = SbSeekTarget(const Duration(minutes: 8), ms);
      cursor.commit(target);
      expect(cursor.takePlayhead(), 480);
      await Future<void>.delayed(const Duration(milliseconds: 2050));
      expect(cursor.seconds, 480);
      target.observe(480100);
      ms = 486000;
      expect(cursor.seconds, 486);
      cursor.seek(const Duration(seconds: 300));
      cursor.takePlayhead();
      cursor.commit(target..invalid = true);
      expect(cursor.seconds, 486);
    },
  );

  test('open is armed by its own source, never by polling an old position', () {
    final timeline = SbSeekTimeline();
    final first = timeline.beginOpen(Duration.zero, 0);
    var ms = 482000;
    final source = timeline.beginOpen(const Duration(seconds: 482), ms);
    expect(timeline.suppressOpenReset, isTrue);
    final target = timeline.pending!;
    final cursor = SbScanCursor(() => ms, 900)..commit(target);
    timeline.observe(first, 482050);
    timeline.observe(source, ms);
    expect(cursor.takePlayhead(), 482);
    expect(cursor.seconds, 482);
    final oldSeek = timeline.request();
    timeline.startingPlayerOpen(source);
    expect(timeline.commit(oldSeek, Duration.zero, ms), isNull);
    timeline.request(); // a failed seek while opening must not block arming
    timeline.opened(first);
    timeline.opened(source);
    timeline.observe(first, 482500);
    timeline.observe(source, ms);
    expect(timeline.pending, same(target));
    expect(timeline.resumeAt(Duration.zero), const Duration(seconds: 482));
    ms = 0;
    expect(cursor.seconds, 482);
    ms = 482100;
    timeline.observe(source, ms);
    expect(cursor.seconds, 482.1);
    expect(timeline.suppressOpenReset, isFalse);
    expect(timeline.pending, isNull);
    expect(
      timeline.resumeAt(const Duration(seconds: 488)),
      const Duration(seconds: 488),
    );
  });

  test('a deliberate zero seek supersedes a nonzero recovery target', () {
    final timeline = SbSeekTimeline();
    final source = timeline.beginOpen(const Duration(seconds: 639), 639000);
    timeline.startingPlayerOpen(source);
    expect(timeline.suppressOpenReset, isTrue);
    timeline.commit(timeline.request(), Duration.zero, 639000);
    expect(timeline.suppressOpenReset, isFalse);
    expect(timeline.resumeAt(const Duration(seconds: 639)), Duration.zero);
  });

  test(
    'a later failure does not suppress A; a later success or new source does',
    () {
      final t = SbSeekTimeline();
      t.opened(t.beginOpen(const Duration(seconds: 480), 10000));
      final a = t.request();
      t.request(); // B failed
      expect(t.commit(a, const Duration(seconds: 240), 10000), isNotNull);
      expect(t.pending!.position.inSeconds, 240);
      final c = t.request();
      final d = t.request();
      t.commit(d, const Duration(seconds: 600), 240000);
      expect(t.commit(c, Duration.zero, 240000), isNull);
      expect(t.pending!.position.inSeconds, 600);
      final late = t.request();
      t.beginOpen(Duration.zero, 600000);
      expect(t.commit(late, const Duration(seconds: 200), 600000), isNull);
      expect(t.pending!.position, Duration.zero);
      t.invalidate();
      expect(t.pending, isNull);
    },
  );

  test('a backward seek waits for the actual SIDX window', () {
    var ms = 31000;
    final cursor = SbScanCursor(() => ms, 600)..windows = plans;
    final target = SbSeekTarget(const Duration(milliseconds: 29500), ms);
    ms = 30500;
    target.observe(ms);
    expect(target.confirmed, isFalse);
    cursor.commit(target);
    expect(cursor.takePlayhead(), 29.5);
    expect(cursor.seconds, 29.5);
    ms = 29800;
    expect(cursor.seconds, 29.8);
  });

  test('only short whole gaps and media edges receive a landing seed', () {
    expect(sbLandingBin([1, ...List.filled(8, 0), 1], 8), 0);
    expect(sbLandingBin([1, ...List.filled(9, 0), 1], 9), isNull);
    expect(sbLandingBin([1, 0], 1), 0);
    expect(sbLandingBin([0, 0], 1), isNull);
    expect(sbLandingBin([0, 1], 0), 1);
  });

  test('zero lead is not a request to sweep the entire video backwards', () {
    expect(pick(600, {0, 14, 15}, context: 120, target: 60), isNull);
    expect(pick(599.9, {0, 14, 15}, context: 119.75, target: 60), 15);
    expect(pick(599.9, {0, 14}, context: 149.75, target: 60), isNull);
    expect(pick(61, {0, 1, 5, 6}, lead: 59, context: 60, target: 60), 1);
    expect(pick(61, {5, 6}, lead: 59, context: 60, target: 60), isNull);
    expect(pick(61, {5, 6}, lead: 59, context: 60), 5);
  });

  test('a seek to an exact boundary picks the new window, not its padding', () {
    expect(pick(300, {0, 9, 10, 11}), 10);
    expect(pick(299.9, {0, 9, 10, 11}), 9);
  });

  test('scrubbing leaves every uncommitted window available exactly once', () {
    final pending = {for (var i = 0; i < plans.length; i++) i};
    expect(pick(2, pending), 0); // interrupted before writing
    final visited = <int>[];
    for (final t in [421.0, 63.0, 421.0, 599.0, 599.0, 1.0]) {
      final i = pick(t, pending)!;
      visited.add(i);
      pending.remove(i);
    }
    expect(visited, [14, 2, 15, 19, 18, 0]);
    while (pending.isNotEmpty) {
      final index = pick(599, pending)!;
      expect(pending.remove(index), isTrue);
      visited.add(index);
    }
    expect(visited.toSet().length, plans.length);
    expect(visited.length, plans.length);
  });

  test(
    'a seek into a hole overrides lookahead sleep; covered targets can wait',
    () {
      const pending = {0, 1, 2, 3, 10, 11, 12};
      expect(pick(305, pending, target: 60, holding: true), 10);
      expect(pick(240, pending, lead: 60, context: 180, target: 60), isNull);
      expect(
        pick(250, pending, lead: 50, context: 180, target: 60, holding: true),
        isNull,
      );
      expect(
        pick(270, pending, lead: 30, context: 180, target: 60, holding: true),
        10,
      );
    },
  );

  test(
    'one-minute lookahead obtains enough context on either side of a seek',
    () {
      expect(pick(0, {2, 3}, lead: 60, context: 60, target: 60), 2);
      expect(pick(180, {0, 5, 8}, lead: 60, context: 60, target: 60), 5);
      expect(pick(180, {0, 8}, lead: 60, context: 60, target: 60), 8);
      expect(pick(180, {0, 3, 8}, lead: 60, context: 120, target: 60), isNull);
    },
  );

  test('a tail seek fills adjacent context before resting or backfilling', () {
    expect(pick(590, {0, 17, 18}, lead: 10, context: 30, target: 60), 18);
    expect(pick(590, {0, 15}, lead: 10, context: 120, target: 60), isNull);
    expect(pick(590, {0, 15}, lead: 10, context: 120), 15);
  });
}
