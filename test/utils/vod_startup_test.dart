import 'dart:typed_data';

import 'package:PiliPlus/pages/video/controller.dart'
    show VideoDetailController, VideoSourceRequests;
import 'package:PiliPlus/pages/video/widgets/startup_retry.dart';
import 'package:PiliPlus/pages/video/widgets/video_header.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart'
    show PlPlayerController;
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/playback_output.dart';
import 'package:PiliPlus/plugin/pl_player/models/vod_startup.dart';
import 'package:PiliPlus/plugin/pl_player/utils/vod_trace.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show Obx;
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show Media;
import 'package:media_kit_video/media_kit_video.dart';

import 'accounts/stub_device.dart';

// Exercise the real page ownership / retry logic without fetching a manifest.
class _Page extends VideoDetailController {
  final queries = <({Duration? position, bool? playing})?>[];

  @override
  Future<void> queryVideoUrl({
    ({Duration? position, bool? playing})? resume,
    bool retry = false,
    bool fromReset = false,
    bool autoFullScreenFlag = false,
  }) async {
    expect(retry && fromReset, isTrue);
    queries.add(resume);
    sources.replace(
      fetch: true,
      retry: retry,
      resume: resume,
      pauseRevision: plPlayerController.pauseRevision,
    );
  }

  @override
  Future<void> playerInit({
    bool? autoplay,
    bool autoFullScreenFlag = false,
    bool fresh = false,
    bool background = false,
  }) async => fail('must not reopen a failed link');
}

void main() {
  testWidgets('a silent open or a single resume offset has a deadline', (
    tester,
  ) async {
    final startup = VodStartup();
    var failures = 0;
    const start = Duration(seconds: 146);
    startup.begin(1, start, retry: false, onTimeout: () => failures++);
    expect(startup.observe(1, start, hasVideo: true), isFalse);
    await tester.pump(VodStartup.limit - const Duration(milliseconds: 1));
    expect(failures, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(failures, 1);
    expect(startup.pending, isFalse);
    await tester.pump(VodStartup.limit);
    expect(failures, 1);
  });

  testWidgets(
    'a vetoed retry does not spend the next open or extend its deadline',
    (
      tester,
    ) async {
      final startup = VodStartup();
      var revision = 0;
      var dragging = false;
      var opens = 0;
      var failures = 0;
      void error(int source) {
        final seen = revision;
        startup.scheduleRetry(source, () {
          if (dragging || seen != revision) return;
          opens++;
          startup.begin(
            source + 1,
            startup.start,
            retry: true,
            onTimeout: () => failures++,
          );
        });
      }

      const target = Duration(seconds: 83);
      startup.begin(
        1,
        Duration.zero,
        retry: false,
        onTimeout: () => failures++,
      );
      error(1);
      await tester.pump(const Duration(seconds: 2));
      revision++;
      startup.seek(1, target);
      await tester.pump(const Duration(seconds: 1));
      expect(opens, 0);
      error(1);
      dragging = true;
      await tester.pump(VodStartup.retryDelay);
      expect(opens, 0);
      dragging = false;
      error(1);
      error(1);
      await tester.pump(VodStartup.retryDelay);
      expect((opens, startup.start), (1, target));
      error(2);
      await tester.pump(VodStartup.limit);
      expect((opens, failures), (1, 1));

      startup.begin(
        3,
        Duration.zero,
        retry: false,
        onTimeout: () => failures++,
      );
      dragging = true;
      for (var i = 0; i < 5; i++) {
        error(3);
        await tester.pump(VodStartup.retryDelay);
      }
      expect((opens, failures), (1, 2));
      expect(startup.pending, isFalse);
    },
  );

  testWidgets('a new error during the old delay belongs to the new seek', (
    tester,
  ) async {
    final startup = VodStartup();
    void stale() => fail('superseded retry or timeout');
    var opens = 0;
    startup
      ..begin(5, Duration.zero, retry: false, onTimeout: stale)
      ..scheduleRetry(5, stale);
    await tester.pump(const Duration(seconds: 2));
    startup
      ..cancelRetry()
      ..seek(5, const Duration(seconds: 42))
      ..scheduleRetry(5, () => opens++);
    await tester.pump(const Duration(seconds: 1));
    expect(opens, 0);
    await tester.pump(const Duration(seconds: 2));
    expect(opens, 1);
    startup.cancel();
  });

  testWidgets(
    'slow video input can cross 15s; only playback confirms startup',
    (tester) async {
      for (final signal in ['reader', 'cache', 'proxy']) {
        final startup = VodStartup();
        var ticks = 0, extended = 0;
        startup.begin(
          10,
          Duration.zero,
          retry: false,
          onTimeout: () => fail('video is still loading: $signal'),
          onExtended: () => extended++,
          readVideo: () {
            ticks++;
            return (
              reader: signal == 'reader' ? ticks * 0.125 : null,
              end: signal == 'cache' ? ticks * 0.125 : null,
              delivered: signal == 'proxy' ? ticks * 16384 : 0,
            );
          },
        );
        await tester.pump(const Duration(seconds: 2));
        expect(ticks, 0);
        await tester.pump(const Duration(seconds: 22));
        expect(extended, 1);
        expect(startup.pending, isTrue);
        expect(startup.confirmed(10), isFalse);
        expect(startup.observe(10, Duration.zero, hasVideo: true), isFalse);
        expect(
          startup.observe(10, const Duration(milliseconds: 40), hasVideo: true),
          isTrue,
        );
        final stopped = ticks;
        await tester.pump(VodStartup.maxWait);
        expect(ticks, stopped);
        expect(startup.pending, isFalse);
      }
    },
  );

  testWidgets(
    'no growth, audio alone, invalid samples and jitter cannot extend',
    (tester) async {
      for (final present in [false, true]) {
        var tick = 0, timedOut = 0;
        final startup = VodStartup()
          ..begin(
            1,
            const Duration(seconds: 300),
            retry: false,
            onTimeout: () => timedOut++,
            readVideo: () {
              tick++;
              if (!present) return null;
              return (
                reader: tick.isOdd ? double.nan : double.infinity,
                end: tick.isOdd ? 300.0 : 300.1,
                delivered: 500000 + tick,
              );
            },
          );
        await tester.pump(const Duration(seconds: 14));
        expect(
          startup.observe(1, const Duration(seconds: 301), hasVideo: false),
          isFalse,
        );
        expect(timedOut, 0);
        await tester.pump(const Duration(seconds: 1));
        expect(timedOut, 1);
        expect(startup.pending, isFalse);
      }
    },
  );

  testWidgets(
    'idle window is measured from last gain, not from the last poll',
    (tester) async {
      var end = 2.0, failures = 0;
      final startup = VodStartup()
        ..begin(
          2,
          Duration.zero,
          retry: false,
          readVideo: () => (reader: null, end: end, delivered: 0),
          onTimeout: () => failures++,
        );
      await tester.pump(const Duration(seconds: 9));
      end = 3;
      await tester.pump(const Duration(seconds: 1)); // last gain at 10s
      end = 1;
      await tester.pump(const Duration(seconds: 6));
      end = 3; // replaying the same data
      await tester.pump(const Duration(milliseconds: 8999));
      expect(startup.pending, isTrue);
      await tester.pump(const Duration(milliseconds: 1));
      expect(failures, 1);
      expect(startup.pending, isFalse);
    },
  );

  testWidgets(
    '60s is absolute even on an automatic reopen with a trickling stream',
    (tester) async {
      var bytes = 0, failures = 0;
      final startup = VodStartup()
        ..begin(
          2,
          Duration.zero,
          retry: true,
          readVideo: () => (reader: null, end: null, delivered: bytes += 65536),
          onTimeout: () => failures++,
        );
      await tester.pump(const Duration(seconds: 56));
      startup.scheduleRetry(2, () => fail('retry budget refreshed'));
      await tester.pump(const Duration(milliseconds: 3999));
      expect(failures, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect((failures, startup.pending), (1, false));
      await tester.pump(VodStartup.maxWait);
      expect(failures, 1);
    },
  );

  testWidgets(
    'seeks rebase measurements, never the deadline or retry allowance',
    (tester) async {
      final startup = VodStartup();
      var pos = 1.0;
      Duration? failed;
      startup.begin(
        4,
        Duration.zero,
        retry: false,
        readVideo: () =>
            (reader: pos, end: pos, delivered: pos.toInt() * 65536),
        onTimeout: () => failed = startup.start,
      );
      await tester.pump(const Duration(seconds: 8));
      pos = 402;
      startup.seek(4, const Duration(seconds: 402));
      await tester.pump(const Duration(seconds: 7));
      expect(failed, const Duration(seconds: 402));
    },
  );

  testWidgets('a delayed seek landing is not a buffer gain or a first frame', (
    tester,
  ) async {
    var landed = false, failures = 0;
    final startup = VodStartup()
      ..begin(
        1,
        Duration.zero,
        retry: false,
        readVideo: () => (
          reader: landed ? 402.0 : 2.0,
          end: landed ? 408.0 : 6.0,
          delivered: 0,
        ),
        onTimeout: () => failures++,
      );
    await tester.pump(const Duration(seconds: 12));
    const target = Duration(seconds: 402);
    startup.seek(1, target, landingPending: () => !landed);
    await tester.pump(const Duration(seconds: 1));
    expect(
      startup.observe(1, const Duration(seconds: 2), hasVideo: true),
      isFalse,
    );
    landed = true;
    await tester.pump(const Duration(seconds: 1));
    expect(startup.observe(1, target, hasVideo: true), isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(failures, 1);
  });

  testWidgets(
    'extended open loses its timer and samples on pause or replacement',
    (tester) async {
      var reads = 0, timeouts = 0;
      final startup = VodStartup();
      for (final source in [1, 2]) {
        startup.begin(
          source,
          Duration.zero,
          retry: false,
          readVideo: () =>
              (reader: null, end: (++reads).toDouble(), delivered: 0),
          onTimeout: () => fail('superseded'),
        );
        await tester.pump(const Duration(seconds: 18));
        if (source == 1) startup.cancel();
      }
      final stopped = reads;
      startup.begin(
        3,
        Duration.zero,
        retry: false,
        onTimeout: () => timeouts++,
      );
      expect(
        startup.observe(2, const Duration(seconds: 20), hasVideo: true),
        isFalse,
      );
      await tester.pump(VodStartup.limit);
      expect((reads, timeouts), (stopped, 1));
      startup.begin(
        4,
        Duration.zero,
        retry: false,
        enabled: false,
        readVideo: () => fail('disabled'),
        onTimeout: () => fail('disabled'),
      );
      await tester.pump(VodStartup.maxWait);
      expect(startup.pending, isFalse);
    },
  );

  testWidgets('coalesces errors, and failure of the retry cannot loop', (
    tester,
  ) async {
    final startup = VodStartup();
    var retries = 0;
    var failures = 0;
    void retry() {
      retries++;
      startup.begin(2, Duration.zero, retry: true, onTimeout: () => failures++);
    }

    startup
      ..begin(1, Duration.zero, retry: false, onTimeout: () => failures++)
      ..scheduleRetry(1, retry)
      ..scheduleRetry(1, retry);
    await tester.pump(VodStartup.retryDelay);
    expect(retries, 1);
    startup
      ..scheduleRetry(1, retry)
      ..scheduleRetry(2, retry);
    await tester.pump(VodStartup.limit);
    expect((retries, failures), (1, 1));
  });

  testWidgets(
    'playback progress cancels both timers, not old events or audio alone',
    (
      tester,
    ) async {
      final startup = VodStartup();
      void unexpected() => fail('obsolete callback');
      startup
        ..begin(11, Duration.zero, retry: false, onTimeout: unexpected)
        ..scheduleRetry(11, unexpected)
        ..begin(12, Duration.zero, retry: false, onTimeout: unexpected)
        ..scheduleRetry(12, unexpected);
      bool sample(int source, int ms, {bool video = true}) =>
          startup.observe(source, Duration(milliseconds: ms), hasVideo: video);
      expect(sample(11, 10), isFalse);
      expect(sample(11, 20), isFalse);
      expect(sample(12, 30, video: false), isFalse);
      expect(sample(12, 40), isFalse);
      expect(sample(12, 40), isFalse);
      expect(startup.confirmed(12), isFalse);
      expect(sample(12, 80), isTrue);
      expect(startup.confirmed(12), isTrue);
      expect(startup.confirmed(13), isFalse);
      expect(startup.pending, isFalse);
      await tester.pump(VodStartup.limit);
    },
  );

  testWidgets('pausing or leaving cancels delayed retry and timeout', (
    tester,
  ) async {
    void unexpected() => fail('cancelled callback');
    final startup = VodStartup()
      ..begin(3, Duration.zero, retry: false, onTimeout: unexpected)
      ..scheduleRetry(3, unexpected)
      ..cancel();
    expect(startup.pending, isFalse);
    await tester.pump(VodStartup.limit);
  });

  test(
    'failed point belongs to A: cover, early return, and discarded retry',
    () async {
      GStorage.setting = await Hive.openBox<dynamic>(
        'setting',
        bytes: Uint8List(0),
      );
      GStorage.video = await Hive.openBox<dynamic>(
        'video',
        bytes: Uint8List(0),
      );
      GStorage.localCache = await Hive.openBox<dynamic>(
        'localCache',
        bytes: Uint8List(0),
      );
      stubAccountNetwork();
      addTearDown(Hive.close);
      const target = Duration(seconds: 146);
      final page = _Page()
        ..heroTag = 'A'
        ..autoPlay = true
        ..isFileSource = false
        ..videoUrl = 'https://example.invalid/failed';
      final state = page.sources;
      PlPlayerController.setPlayCallBack(
        page.retryStartup,
        playOwner: (tag: 'A', type: null),
      );
      addTearDown(() => PlPlayerController.setPlayCallBack(null));
      state.failedStart.value = target;
      page.coverPage(null);
      expect(page.retryStartup(), isNull);
      page.resumePage();
      expect(page.queries, isEmpty);
      expect(page.playedTime, target);
      expect(page.playerStatus, PlayerStatus.paused);
      expect(state.selection(), (position: target, playing: true));
      expect(state.selection(Duration.zero, false), (
        position: Duration.zero,
        playing: false,
      ));
      await PlPlayerController.playIfExists();
      expect(page.queries.single, (position: target, playing: true));
      expect(page.retryStartup(), isNull);
      page
        ..coverPage(null)
        ..resumePage(); // before the response: keep the one in flight
      expect(page.playerStatus, PlayerStatus.playing);
      expect(page.playedTime, target);
      expect(page.queries, hasLength(1));
      page.coverPage(null);
      expect(state.accept(state.generation, ownsPlayer: false), isFalse);
      state.finish(state.generation);
      page.resumePage(); // after a discarded response: fetch exactly once
      expect(page.queries, hasLength(2));
      expect(page.queries.last, (position: target, playing: true));
      await PlPlayerController.pauseIfExists();
      page.coverPage(null);
      expect(page.playerStatus, PlayerStatus.paused);
      expect(state.accept(state.generation, ownsPlayer: false), isFalse);
      state.finish(state.generation);
      page.resumePage();
      expect(page.queries.last, (position: target, playing: false));
      state.replace();
      expect(state.failedStart.value, isNull);
    },
  );

  testWidgets('returning from audio at 14s gets a full video deadline', (
    tester,
  ) async {
    final startup = VodStartup();
    var timeouts = 0;
    void arm(bool video) => startup.begin(
      1,
      Duration.zero,
      enabled: video,
      retry: false,
      onTimeout: () => timeouts++,
    );
    arm(true);
    startup.scheduleRetry(1, () => fail('retry crossed audio mode'));
    await tester.pump(const Duration(seconds: 2));
    startup.cancel();
    await tester.pump(const Duration(seconds: 12));
    arm(true);
    await tester.pump(const Duration(seconds: 1));
    expect(timeouts, 0);
    await tester.pump(const Duration(seconds: 14));
    expect(timeouts, 1);
    arm(false);
    expect(startup.pending, isFalse);
  });

  testWidgets('audio toggle cannot renew a spent retry or a confirmed source', (
    tester,
  ) async {
    void unexpected() => fail('spent retry or stale timeout');
    final startup = VodStartup()
      ..begin(5, Duration.zero, retry: true, onTimeout: unexpected)
      ..cancel()
      ..begin(5, Duration.zero, retry: false, onTimeout: unexpected)
      ..scheduleRetry(5, unexpected);
    await tester.pump(VodStartup.retryDelay);
    startup
      ..observe(5, Duration.zero, hasVideo: true)
      ..observe(5, const Duration(seconds: 1), hasVideo: true)
      ..begin(5, Duration.zero, retry: false, onTimeout: unexpected);
    expect(startup.pending, isFalse);
  });

  testWidgets('a seek updates the retry offset without claiming progress', (
    tester,
  ) async {
    final startup = VodStartup();
    Duration? failure;
    const target = Duration(seconds: 30);
    startup
      ..begin(
        4,
        Duration.zero,
        retry: false,
        onTimeout: () => failure = startup.start,
      )
      ..observe(4, Duration.zero, hasVideo: true)
      ..seek(4, target)
      ..seek(3, Duration.zero);
    expect(startup.observe(4, target, hasVideo: true), isFalse);
    await tester.pump(VodStartup.limit);
    expect(failure, target);
    expect(startup.confirmed(4), isFalse);
  });

  testWidgets('a failed manifest refresh returns to retry at the same offset', (
    tester,
  ) async {
    final page = VideoSourceRequests();
    const target = Duration(seconds: 146);
    page.failedStart.value = target;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 320,
            height: 180,
            child: Obx(
              () => page.failedStart.value == null
                  ? const SizedBox.shrink()
                  : VideoStartupRetry(
                      toolbar: const Text('返回'),
                      loading: page.fetching,
                      onRetry: () => page.replace(fetch: true, retry: true),
                    ),
            ),
          ),
        ),
      ),
    );
    final button = find.text('视频加载失败，点击重试');
    expect(find.text('返回'), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(button, findsNothing);
    page.finish(page.generation);
    await tester.pump();
    expect(page.failedStart.value, target);
    expect(button, findsOneWidget);
    page.cover();
    await tester.pump();
    expect(page.failedStart.value, target);
    expect(page.canRetry, isFalse);
    page.replace();
    await tester.pump();
    expect(button, findsNothing);
  });

  testWidgets('fullscreen scroll survives the same P, not a different CID', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    Future<void> render(int cid, bool fullscreen) => tester.pumpWidget(
      MaterialApp(
        home: CustomScrollView(
          controller: scroll,
          slivers: [
            VideoHeader(
              cid: cid,
              ratio: 16 / 9,
              isVertical: false,
              isFullScreen: fullscreen,
              padding: EdgeInsets.zero,
              callback: (_, _, _) {},
              controller: scroll,
              child: const SizedBox.expand(),
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 1500)),
          ],
        ),
      ),
    );
    await render(10, false);
    scroll.jumpTo(80);
    await tester.pump();
    await render(10, true);
    scroll.jumpTo(0);
    await render(10, false);
    expect(scroll.offset, 80);
    await render(10, true);
    await render(20, true);
    await render(20, false);
    expect(scroll.offset, 0);
  });

  test(
    'surface policy changes on the same configuration, without changing hwdec',
    () {
      for (final mode in [null, 'mediacodec,auto-safe']) {
        final output = PlaybackOutput(hwdec: mode);
        final VideoControllerConfiguration plugin = output;
        const media = Media('edl://track');
        expect(plugin.hwdec, mode);
        expect(plugin.enableHardwareAcceleration, mode != null);
        for (final (paused, reuse, defer) in [
          (false, false, false), // cold start
          (true, true, true), // paused quality change or return
          (false, true, false), // no known resize
          (true, false, false), // no previous texture
        ]) {
          output
            ..prepare(media: media, pausedVideo: paused, hasTexture: reuse)
            ..onLoad(media, () => media.uri);
          expect(plugin.androidAttachSurfaceAfterVideoParameters, defer);
        }
      }
    },
  );

  test('a playing Android VOD waits for resize in both directions, including retry', () {
    final output = PlaybackOutput(hwdec: 'mediacodec,auto-safe');
    const hd = Rect.fromLTWH(0, 0, 1280, 720);
    const full = Rect.fromLTWH(0, 0, 1920, 1080);
    const portrait = Rect.fromLTWH(0, 0, 720, 1280);
    for (final (previous, width, height, defer) in [
      (full, 1280, 720, true),
      (full, 1280, 720, true), // retry before the first resize landed
      (hd, 1920, 1080, true),
      (portrait, 1080, 1920, true),
      (hd, 1280, 720, false),
      (hd, null, 720, false),
      (hd, 1, 1, false), // placeholder metadata
      (hd, 1920, 0, false),
      (Rect.zero, 1280, 720, false),
      (null, 1280, 720, false), // cold, live or audio
    ]) {
      final media = Media('edl://$width-$height');
      output
        ..prepare(
          media: media,
          pausedVideo: false,
          hasTexture: previous?.isEmpty == false,
          previous: previous,
          width: width,
          height: height,
        )
        ..onLoad(media, () => media.uri);
      expect(output.androidAttachSurfaceAfterVideoParameters, defer);
    }
  });

  test('an overlapping open cannot alter an in-flight surface decision', () {
    final output = PlaybackOutput(hwdec: null);
    const a = Media('edl://A');
    const b = Media('edl://B');
    output
      ..prepare(media: a, pausedVideo: true, hasTexture: true)
      ..onLoad(a, () => b.uri);
    expect(output.androidAttachSurfaceAfterVideoParameters, isFalse);
    output.onLoad(b, () => a.uri);
    expect(output.androidAttachSurfaceAfterVideoParameters, isFalse);
    output
      ..onLoad(a, () => a.uri)
      ..prepare(media: b, pausedVideo: false, hasTexture: true);
    expect(output.androidAttachSurfaceAfterVideoParameters, isTrue);
    output.onLoad(b, () => b.uri);
    expect(output.androidAttachSurfaceAfterVideoParameters, isFalse);
  });

  test('DEV events are opt-in and only contain diagnostic fields', () {
    final lines = <String?>[];
    final original = debugPrint;
    addTearDown(() => debugPrint = original);
    debugPrint = (message, {wrapWidth}) => lines.add(message);
    VodTrace.log(12, VodEvent.openError, track: VodTrack.audio);
    VodTrace.log(13, VodEvent.output, width: 853, height: 480);
    expect(
      lines,
      const bool.fromEnvironment('pili.dev')
          ? [
              'PiliVod source=12 event=openError track=audio',
              'PiliVod source=13 event=output size=853x480',
            ]
          : isEmpty,
    );
  });
}
