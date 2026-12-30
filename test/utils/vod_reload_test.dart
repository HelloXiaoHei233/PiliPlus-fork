import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/pages/video/controller.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/services/multi_thread_proxy.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:dio/dio.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show RxBool, RxInt;
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, Scaffold;

import 'accounts/stub_device.dart';

// Keep the real request, cover/return and playerInit paths, not the decoder.
class _Player extends Fake implements PlPlayerController {
  final failures = <void Function(Duration)>[];
  @override
  int pauseRevision = 0;
  final autoplay = <bool>[];
  final opened = Completer<void>();
  Future<void> Function(Duration?, bool?)? renew;
  @override
  final isFullScreen = RxBool(false);
  int? loadedSource = 1;
  int resumed = 0;
  @override
  PlayerStatus playerStatus = .playing;
  @override
  bool get pendingAutoPlay => false;
  @override
  Duration? pendingPositionFor(String tag) => null;
  @override
  int? loadedSourceFor(String tag) => loadedSource;
  @override
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    resumed++;
  }
  @override
  Duration get resumePosition => const Duration(seconds: 999);
  @override
  bool get enableBlock => false;
  @override
  bool get enableSponsorBlock => false;
  @override
  bool get tryLook => false;
  @override
  bool get enableAudioNormalization => false;
  @override
  bool get showDmChart => false;
  @override
  int? cacheVideoQa = 80;
  @override
  bool get showViewPoints => false;
  @override
  final isBuffering = RxBool(false);
  @override
  final buffered = RxInt(0);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #setDataSource) {
      renew = invocation.namedArguments[#onExpired] as Future<void> Function(Duration?, bool?)?;
      autoplay.add(invocation.namedArguments[#autoplay] as bool);
      failures.add(
        invocation.namedArguments[#onStartupFailure] as void Function(Duration),
      );
      if (!opened.isCompleted) opened.complete();
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

class _Page extends VideoDetailController {
  final _player = _Player();
  @override
  _Player get plPlayerController => _player;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Page page;

  setUpAll(() async {
    GStorage.setting = await Hive.openBox<dynamic>(
      'setting',
      bytes: Uint8List(0),
    );
    GStorage.video = await Hive.openBox<dynamic>('video', bytes: Uint8List(0));
    GStorage.localCache = await Hive.openBox<dynamic>(
      'localCache',
      bytes: Uint8List(0),
    );
    stubAccountNetwork();
    Request.dio.interceptors.insert(
      0,
      InterceptorsWrapper(
        onRequest: (options, handler) => handler.resolve(
          Response(
            requestOptions: options,
            statusCode: 200,
            data: {
              'code': 0,
              'data': {
                'quality': 80,
                'durl': [
                  {'url': 'https://example.invalid/video'},
                ],
              },
            },
          ),
        ),
      ),
    );
  });
  tearDownAll(() async {
    PlPlayerController.setPlayCallBack(null);
    await Hive.close();
  });

  setUp(() {
    page = _Page()
      ..heroTag = 'A'
      ..autoPlay = true
      ..isFileSource = false
      ..videoUrl = 'https://example.invalid/previous'
      ..videoType = .ugc
      ..bvid = 'BVtest'
      ..aid = 1
      ..cid = RxInt(10)
      ..isVertical = RxBool(false)
      ..vttSubtitlesIndex.value = 0;
    PlPlayerController.setPlayCallBack(
      null,
      playOwner: (tag: 'A', type: null),
      onExternalPause: page.onExternalPause,
    );
  });

  test('early return uses explicit resume including zero, never the child position', () async {
    const start = Duration(seconds: 120);
    const end = Duration(seconds: 300);
    for (final (requested, saved, expected) in [
      (start, null, start),
      (Duration.zero, end, Duration.zero),
      (null, end, end),
    ]) {
      page
        ..defaultST = requested
        ..playedTime = saved;
      final pending = page.reloadPlayback(requested, true);
      page
        ..coverPage(null)
        ..resumePage();
      await pending;
      expect(page.playedTime, expected);
      expect(page.plPlayerController.autoplay.last, isTrue);
    }
    expect(page.plPlayerController.failures, hasLength(3));
  });

  test('a late quality choice cannot attach the previous part to a new CID', () async {
    page
      ..args = <String, dynamic>{}
      ..currentDecodeFormats = .AVC
      ..data = PlayUrlModel.fromJson({
        'dash': {
          'video': [
            {'id': 64, 'baseUrl': 'https://example.invalid/old', 'codecs': 'avc1'},
          ],
        },
      })
      ..onReset()
      ..cid.value = 11
      ..vttSubtitlesIndex.value = 0;
    final oldManifest = page.data;
    final request = page.queryVideoUrl();
    expect(page.canSelectTrack(oldManifest), isFalse);
    final generation = page.sources.generation;
    // Delivery of a tap from the previous part's quality sheet.
    page.currentVideoQa.value = VideoQuality.high720;
    await page.updatePlayer();
    await request;
    expect(page.videoUrl, 'https://example.invalid/video');
    expect(page.canSelectTrack(oldManifest), isFalse);
    expect(page.canSelectTrack(page.data), isTrue);
    expect(page.sources.generation, generation);
    expect(page.plPlayerController.autoplay, hasLength(1));
  });

  test('only a foreground renewal can inherit the shared player state', () async {
    await page.reloadPlayback();
    expect(page.playedTime, const Duration(seconds: 999));
    expect(page.plPlayerController.autoplay.single, isTrue);

    // No saved point on this page. Returning must not borrow the child track.
    page.playedTime = null;
    final pending = page.reloadPlayback();
    page
      ..coverPage(null)
      ..resumePage();
    await pending;
    expect(page.playedTime, isNull);
    expect(page.plPlayerController.autoplay, [true, false]);
  });

  test('a newer explicit pause supersedes a reload at the same position', () async {
    const start = Duration(seconds: 42);
    final first = page.reloadPlayback(start, true);
    final last = page.reloadPlayback(start, false);
    await Future.wait([first, last]);
    expect(page.playedTime, start);
    expect(page.plPlayerController.autoplay, [false]);
    expect(page.isQuerying, isFalse);
    expect(page.sources.deferred, isFalse);
  });

  test(
    'route pause is distinct from an explicit pause before or after cover',
    () async {
      final player = page.plPlayerController;
      for (final pause in ['before', 'covered', 'after', 'neither']) {
        final pending = page.reloadPlayback(Duration.zero, true);
        if (pause == 'before') player.pauseRevision++;
        page.coverPage(null);
        player.pauseRevision++; // didPushNext
        if (pause == 'covered') await PlPlayerController.pauseIfExists();
        page.resumePage();
        if (pause == 'after') player.pauseRevision++;
        await pending;
        expect(player.autoplay.last, pause == 'neither');
      }
    },
  );

  test(
    'a background media key is newer than the paused route snapshot',
    () async {
      page
        ..coverPage(null)
        ..playerStatus = .paused;
      final pending = page.reloadPlayback(null, true);
      page.resumePage();
      await pending;
      expect(page.plPlayerController.autoplay.single, isTrue);
    },
  );

  test('a discarded reload still keeps the explicit replay point', () async {
    page.playedTime = const Duration(seconds: 300);
    final pending = page.reloadPlayback(Duration.zero, true);
    page.coverPage(null);
    await pending;
    expect(page.sources.deferred, isTrue);
    expect(page.plPlayerController.failures, isEmpty);
    expect(page.playedTime, Duration.zero);
    expect(page.playerStatus, PlayerStatus.playing);
    await PlPlayerController.pauseIfExists();
    page.resumePage();
    expect(page.isQuerying, isTrue);
    await page.plPlayerController.opened.future;
    expect(page.plPlayerController.autoplay.single, isFalse);
    expect(page.playedTime, Duration.zero);
  });

  for (final mode in [
    'playing',
    'paused',
    'media pause',
    'other video',
    'audio handoff',
    'source unavailable',
  ]) {
    test('return from a covered player: $mode', () async {
      final player = page.plPlayerController;
      const start = Duration(seconds: 85);
      await page.reloadPlayback(start, true);
      page.videoState.value = true;
      if (mode == 'paused') player.playerStatus = .paused;
      page.coverPage(player);
      player.playerStatus = .paused; // The route pause, not a user gesture.
      if (mode == 'media pause') await PlPlayerController.pauseIfExists();
      if (mode == 'other video') player.loadedSource = 2;
      if (mode == 'source unavailable') player.loadedSource = null;
      if (mode == 'audio handoff') page.playedTime = const Duration(seconds: 120);
      page.resumePage();
      await Future<void>.delayed(Duration.zero);
      if (mode == 'other video' || mode == 'audio handoff' || mode == 'source unavailable') {
        expect(player.autoplay, [true, true]);
        expect(player.resumed, 0);
      } else {
        expect(player.autoplay, [true], reason: 'settings must not reopen media');
        expect(player.resumed, mode == 'playing' ? 1 : 0);
        expect(page.videoState.value, isTrue);
        expect(page.playedTime, start);
      }
    });
  }

  testWidgets('a failed expiry renewal is retryable from the media key', (tester) async {
    await tester.pumpWidget(MaterialApp(builder: FlutterSmartDialog.init(), home: const Scaffold()));
    final player = page.plPlayerController;
    const start = Duration(seconds: 92);
    await tester.runAsync(() => page.reloadPlayback(start, true));
    final expired = player.renew!;
    page.videoUrl = 'https://example.invalid/previous?deadline=1';
    final outage = InterceptorsWrapper(onRequest: (options, handler) {
      handler.resolve(Response(
        requestOptions: options,
        statusCode: 200,
        data: {'code': -500, 'message': 'offline'},
      ));
    });
    Request.dio.interceptors.insert(0, outage);
    try {
      await tester.runAsync(() => expired(null, true));
    } finally {
      Request.dio.interceptors.remove(outage);
    }
    await tester.pumpAndSettle();
    PlPlayerController.setPlayCallBack(
      () => page.sources.failedStart.value != null ? page.retryStartup() : expired(null, true),
      playOwner: (tag: 'A', type: null),
    );
    await tester.runAsync(() async => await PlPlayerController.playIfExists());
    expect(player.autoplay, [true, true]);
    expect(page.playedTime, start);
    expect(page.sources.failedStart.value, isNull);
    await expired(Duration.zero, true);
    expect(player.autoplay, hasLength(2));
  });

  test('terminal failure releases only its own tracks, not a newer open', () async {
    const target = Duration(seconds: 74);
    await page.reloadPlayback(target, true);
    final stale = page.plPlayerController.failures.single;
    await GStorage.setting.put(SettingBoxKey.enableMultiThread, true);
    addTearDown(() => GStorage.setting.delete(SettingBoxKey.enableMultiThread));
    await MultiThreadProxy.start();
    addTearDown(MultiThreadProxy.stop);
    const url = 'http://127.0.0.1:1/media';
    AudioItem item() => AudioItem.fromJson({'id': 30280, 'baseUrl': url});
    final video = MultiThreadProxy.wrap(url, item());
    final audio = MultiThreadProxy.wrap(url, item(), isAudio: true);
    final other = MultiThreadProxy.wrap(url, item(), isAudio: true);
    page
      ..videoUrl = video
      ..audioUrl = audio;
    await page.attachSbAudioStream(
      bvid: page.bvid,
      cid: page.cid.value,
      audioItem: item(),
      resolvedAudioUrl: audio,
    );
    page.sources.replace();
    await page.playerInit(autoplay: true);
    stale(Duration.zero);
    expect(page.sbHasAudioStream.value, isTrue);
    expect(MultiThreadProxy.status(video), isNotNull);
    expect(MultiThreadProxy.usableAudio(audio), isTrue);
    page.plPlayerController.failures.last(target);
    expect(page.sources.failedStart.value, target);
    expect(page.sbHasAudioStream.value, isFalse);
    expect(MultiThreadProxy.invalidated(video), isTrue);
    expect(MultiThreadProxy.usableAudio(audio), isFalse);
    expect(MultiThreadProxy.usableAudio(other), isTrue);
    const custom = 'https://example.invalid/manual';
    await page.playEditedUrl(custom, audio);
    expect(page.videoUrl, custom);
    expect(page.audioUrl, isNot(audio));
    expect(MultiThreadProxy.usableAudio(page.audioUrl), isTrue);
    expect(MultiThreadProxy.usableAudio(other), isTrue);
    expect(page.playedTime, target);
    page.plPlayerController.failures.last(target);
    await page.retryStartup();
    expect(page.sources.failedStart.value, isNull);
    expect(page.playedTime, target);
  });

  test(
    'only a current background renewal may fail behind another route',
    () async {
      const target = Duration(seconds: 146);
      final failures = page.plPlayerController.failures;
      await page.reloadPlayback(target, true);
      page.coverPage(null);
      failures.single(Duration.zero);
      expect(page.sources.failedStart.value, isNull);
      await page.reloadPlayback(target, true);
      await page.reloadPlayback(target, true);
      failures[1](Duration.zero);
      expect(page.sources.failedStart.value, isNull);
      page.playerStatus = .playing;
      failures.last(target);
      expect(page.playerStatus, PlayerStatus.paused);
      expect(page.sources.failedStart.value, target);
      expect(page.sources.canRetry, isFalse);
      page.resumePage();
      expect(page.sources.canRetry, isTrue);
      expect(page.playedTime, target);
      expect(failures, hasLength(3));
    },
  );
}
