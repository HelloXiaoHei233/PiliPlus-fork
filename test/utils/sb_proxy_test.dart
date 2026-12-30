import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/grpc/bilibili/app/listener/v1.pb.dart' as listen;
import 'package:PiliPlus/grpc/grpc_req.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/pages/audio/offline_controller.dart';
import 'package:PiliPlus/pages/audio/online_controller.dart'
    show OnlineAudioController;
import 'package:PiliPlus/pages/video/controller.dart' show VideoSourceRequests;
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/services/multi_thread/cdn_resolver.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart';
import 'package:PiliPlus/services/multi_thread_proxy.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:dio/dio.dart' show Headers, InterceptorsWrapper, Response;
import 'package:fixnum/fixnum.dart' show Int64;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:media_kit/media_kit.dart'
    show Media, Playable, Player, PlayerState, PlayerStream;

class _TrackStream extends Fake implements PlayerStream {
  final positions = StreamController<Duration>.broadcast(sync: true);
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<Duration> get buffer => const Stream.empty();
}

class _DelayedPlayer extends Fake implements Player {
  final opens = <Completer<void>>[];
  final offsets = <Duration?>[];
  final urls = <String>[];

  @override
  void setMediaHeader({
    String? userAgent,
    String? referer,
    Map<String, String>? headers,
  }) {}

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) {
    expect(play, isFalse);
    offsets.add((playable as Media).start);
    urls.add(playable.uri);
    final result = Completer<void>();
    opens.add(result);
    return result.future;
  }
}

class _OfflineProbe extends OfflineAudioController {
  final resets = <String>[];

  @override
  bool get enableBlock => enabled;
  bool enabled = true;

  @override
  void resetBlock() => resets.add(audioItem.value!.title);

  @override
  void updateCurrItem(BiliDownloadEntryInfo item) => audioItem.value = item;

  @override
  Future<void> onPlay() => Future.value();
}

class _TrackPlayer extends _DelayedPlayer {
  final _events = _TrackStream();
  final _state = PlayerState(buffer: const Duration(seconds: 50));
  @override
  _TrackStream get stream => _events;
  @override
  PlayerState get state => _state;

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) async {}
}

class _TrackProbe extends OnlineAudioController {
  final playing = Completer<void>();
  final skips = <String>[];

  @override
  void updateCurrItem(listen.DetailItem item) => audioItem.value = item;

  @override
  Future<void> onPlay() async => playing.complete();

  @override
  Future<void> onSkip(SegmentModel item, {bool isSkip = true}) async {
    skips.add(item.uuid);
  }
}

class _AudioProbe extends OnlineAudioController {
  int plays = 0;
  @override
  Future<void> onPlay() async {
    plays++;
  }
}

void main() {
  late HttpServer origin;
  late String url;
  final requests = <(int, int)>[];
  final paths = <String>[];
  const block = 65536;
  final media = Uint8List.fromList(List.generate(12 * block, (i) => i % 251));
  Completer<void>? hold;
  Completer<void>? reading;

  setUpAll(() async {
    final box = GStorage.setting = await Hive.openBox<dynamic>(
      'setting',
      bytes: Uint8List(0),
    );
    await box.putAll({
      SettingBoxKey.enableMultiThread: true,
      SettingBoxKey.multiThreadCount: 4,
      SettingBoxKey.bufferSec: 0.0,
    });
    VideoUtils.cdnService = CDNService.baseUrl;
    VideoUtils.disableAudioCDN = true;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://127.0.0.1:${origin.port}/media?private=example';
    origin.listen((req) async {
      final bounds = req.headers.value('range')!.substring(6).split('-');
      final start = int.parse(bounds.first);
      final end = int.parse(bounds.last);
      requests.add((start, end));
      paths.add(req.uri.path);
      if (req.uri.path == '/slow' || (reading != null && start >= block)) {
        if (reading?.isCompleted == false) reading!.complete();
        await hold?.future;
      }
      try {
        req.response
          ..statusCode = 206
          ..contentLength = end - start + 1
          ..headers.set('Content-Range', 'bytes $start-$end/${media.length}')
          ..add(Uint8List.sublistView(media, start, end + 1));
        await req.response.close();
      } on SocketException {
        // A losing rescue can disconnect before the held response is written.
      }
    });
    await MultiThreadProxy.start();
  });

  tearDown(() {
    hold?.complete();
    hold = null;
    reading = null;
    MultiThreadProxy.cancelAll();
    requests.clear();
    paths.clear();
  });

  tearDownAll(() async {
    await MultiThreadProxy.stop();
    await origin.close(force: true);
    await Hive.close();
  });

  AudioItem audio() => AudioItem.fromJson({'id': 30280, 'baseUrl': url});

  Future<void> read(String local, int start, int end) async {
    final client = HttpClient();
    try {
      final req = await client.getUrl(Uri.parse(local));
      req.headers.set('Range', 'bytes=$start-$end');
      final res = await req.close().timeout(const Duration(seconds: 3));
      final data = await res
          .fold(BytesBuilder(), (b, chunk) => b..add(chunk))
          .timeout(const Duration(seconds: 3));
      expect(data.takeBytes(), orderedEquals(media.sublist(start, end + 1)));
    } finally {
      client.close(force: true);
    }
  }

  test(
    '96 MiB: pause beyond an evicted hole, refill on demand even at EOF',
    () {
      const mib = 1024 * 1024;
      const limit = 96 * mib;
      const end = 180 * mib - 1;
      final cache = MediaBuffer();
      // Share a payload: exercise the actual byte limit without a 180 MiB fixture.
      final chunk = Uint8List(mib);
      for (var i = 0; i < 100; i++) {
        cache
          ..add(i * mib, chunk)
          ..trim(32 * mib, limit);
      }
      expect(cache.bytes, limit);
      final held = cache.window(32 * mib, readerEnd: end, scheduledThrough: 100 * mib - 1);
      expect(held, (gap: limit, demand: false, overrun: true));
      cache.prune(66 * mib);
      final missing = cache.window(limit, readerEnd: end, scheduledThrough: end);
      expect(missing, (gap: limit, demand: true, overrun: true));
      expect(cache.window(limit, readerEnd: -1, scheduledThrough: end).demand, isFalse);
      cache.add(missing.gap, chunk);
      expect(cache.read(limit, 1), [0]);
      expect(cache.window(limit, readerEnd: end, scheduledThrough: limit + mib - 1).overrun, isFalse);
    },
  );

  test(
    'zero prefetch still serves the requested gap and no next range',
    () async {
      final local = MultiThreadProxy.wrap(url, audio(), isAudio: true);
      await MultiThreadProxy.openAudioTap(local)!.ensureLoaded();
      requests.clear();
      await read(local, block, block + 999);
      expect(requests, [(block, block + 999)]);
      await read(local, block + 1000, block + 1999);
      expect(requests.last, (block + 1000, block + 1999));
      expect(MultiThreadProxy.status(local)!.lastWinner, '127.0.0.1');
    },
  );

  test('playback fills only holes around sidecar bytes', () async {
    final local = MultiThreadProxy.wrap(url, audio(), isAudio: true);
    final tap = MultiThreadProxy.openAudioTap(local)!;
    final delivery = MultiThreadProxy.delivery(local)!..beginOpen();
    await tap.readBytes(block + 1000, block + 1999, CancelToken());
    expect(delivery.bytes, 0);
    expect(delivery.startupBytes, 0);
    requests.clear();
    await read(local, block, block + 2999);
    expect(requests, [(block, block + 999), (block + 2000, block + 2999)]);
    requests.clear();
    await read(local, block, block + 2999);
    expect(requests, isEmpty);
    expect(delivery.bytes, 6000);
    expect(delivery.startupBytes, 3000);
    expect(delivery.failures, 0);
  });

  test(
    'startup counts unique video bytes even after an mpv tail probe',
    () async {
      final local = MultiThreadProxy.wrap(url, audio());
      final delivery = MultiThreadProxy.delivery(local)!..beginOpen();
      await read(local, 0, 999);
      await read(local, media.length - 4, media.length - 1);
      await read(local, 0, 999);
      expect(delivery.startupBytes, 1004);
      await read(local, 500, 1999);
      await read(local, 3000, 3999);
      expect(delivery.startupBytes, 3004);
      await read(local, 1500, 3499); // bridge two ranges, count only the gap
      expect(delivery.startupBytes, 4004);
      expect(delivery.bytes, 6504);
      delivery.finishOpen();
      await read(local, 4000, 4999);
      expect(delivery.startupBytes, 4004);
      expect(delivery.bytes, 7504);
    },
  );

  test('a late GET from the previous open cannot extend the retry', () async {
    final local = MultiThreadProxy.wrap(url, audio());
    final delivery = MultiThreadProxy.delivery(local)!..beginOpen();
    hold = Completer<void>();
    reading = Completer<void>();
    final old = read(local, block, block + 999);
    await reading!.future.timeout(const Duration(seconds: 2));
    delivery.beginOpen();
    hold!.complete();
    hold = null;
    await old;
    expect(delivery.bytes, 1000);
    expect(delivery.startupBytes, 0);
    await read(local, block, block + 999);
    expect(delivery.startupBytes, 1000);
  });

  test('the sliding window skips a whole sidecar-filled audio range', () async {
    await GStorage.setting.put(SettingBoxKey.bufferSec, 16.0);
    addTearDown(() => GStorage.setting.put(SettingBoxKey.bufferSec, 0.0));
    final local = MultiThreadProxy.wrap(url, audio(), isAudio: true);
    final tap = MultiThreadProxy.openAudioTap(local)!;
    await tap.readBytes(4 * block, 8 * block - 1, CancelToken());
    await read(local, 0, media.length - 1);
    final total = requests.fold<int>(0, (sum, r) => sum + r.$2 - r.$1 + 1);
    expect(total, media.length);
  });

  test(
    'HEAD and cancelled sidecars leave a pending playback GET intact',
    () async {
      final local = MultiThreadProxy.wrap(url, audio(), isAudio: true);
      final tap = MultiThreadProxy.openAudioTap(local)!;
      await tap.ensureLoaded();
      requests.clear();
      hold = Completer<void>();
      reading = Completer<void>();
      final play = read(local, block, block + 999);
      await reading!.future.timeout(const Duration(seconds: 2));
      final client = HttpClient();
      try {
        final head = await (await client.headUrl(Uri.parse(local))).close();
        expect(head.statusCode, 206);
        await head.drain<void>();
      } finally {
        client.close(force: true);
      }
      final cancel = CancelToken();
      final abort = tap.readBytes(block, block + 999, cancel);
      final shared = tap.readBytes(block, block + 999, CancelToken());
      await Future<void>.delayed(const Duration(milliseconds: 30));
      cancel.cancel();
      await expectLater(abort, throwsA(isA<CancelledException>()));
      expect(MultiThreadProxy.status(local)!.requests, 1);
      hold!.complete();
      hold = null;
      await play;
      expect(await shared, orderedEquals(media.sublist(block, block + 1000)));
      expect(requests, [(block, block + 999)]);
    },
  );

  test(
    'cooling the only original host does not strand a header read',
    () async {
      final resolver = CdnResolver(
        selected: url,
        playUrls: [url],
        bans: CdnBanList(),
        originalsOnly: true,
        overseas: false,
      )..failure(url, TimeoutException('previous load'), 0);
      final data = await RangeDownloader(PrioritySemaphore(1))
          .downloadStartupRange(
            const ByteRange(0, 31),
            resolver,
            [url],
            CancelToken(),
          );
      expect(data.bytes, orderedEquals(media.sublist(0, 32)));
    },
  );

  test(
    'changing only video keeps the same audio; a new item does not',
    () async {
      final item = audio();
      final old = MultiThreadProxy.wrap(url, item, isAudio: true);
      final tap = MultiThreadProxy.openAudioTap(old)!;
      await tap.ensureLoaded();
      final video = MultiThreadProxy.wrap(url, item, previousAudioUrl: old);
      final same = MultiThreadProxy.wrap(
        url,
        item,
        isAudio: true,
        previousAudioUrl: old,
      );
      expect(same, old);
      expect(tap.isDisposed, isFalse);
      final other = MultiThreadProxy.wrap(
        url,
        audio(),
        isAudio: true,
        previousAudioUrl: old,
      );
      await MultiThreadProxy.openAudioTap(other)!.ensureLoaded();
      expect(tap.isDisposed, isTrue);
      expect(MultiThreadProxy.invalidated(old), isTrue);
      expect(MultiThreadProxy.invalidated(video), isFalse);
      expect(MultiThreadProxy.status(old), isNull);
      expect(MultiThreadProxy.invalidated(url), isFalse);
    },
  );

  test('an old selection cannot unlock or commit over a newer request', () {
    final state = VideoSourceRequests();
    final previous = state.replace(fetch: true);
    final latest = state.replace(fetch: true);
    state.finish(previous);
    expect(state.fetching, isTrue);
    expect(state.accept(previous, ownsPlayer: true), isFalse);
    expect(state.accept(latest, ownsPlayer: true), isTrue);
    state.replace(); // Explicit quality switch or a manually entered URL.
    expect(state.accept(latest, ownsPlayer: true), isFalse);
    expect(state.fetching, isFalse);
    expect(state.deferred, isFalse);
  });

  test('covered responses defer, returning before a response reuses it', () {
    final state = VideoSourceRequests();
    final first = state.replace(fetch: true);
    state.cover();
    expect(state.accept(first, ownsPlayer: true), isFalse);
    state.finish(first);
    expect(state.deferred, isTrue);
    state.showing = true;
    final next = state.replace(fetch: true);
    state
      ..cover()
      ..showing = true;
    expect(state.accept(next, ownsPlayer: true), isTrue);
    expect(state.wasCovered, isTrue);
    expect(state.deferred, isFalse);
    state.cover();
    expect(state.accept(next, ownsPlayer: false, background: true), isFalse);
    final external = state.replace(fetch: true);
    expect(state.accept(external, ownsPlayer: true, background: true), isTrue);
  });

  test('audio handoff rejects stale or empty streams and respects audio CDN policy', () async {
    final wrapped = MultiThreadProxy.wrap(url, audio(), isAudio: true);
    await MultiThreadProxy.openAudioTap(wrapped)!.ensureLoaded();
    expect(MultiThreadProxy.usableAudio(wrapped), isTrue);
    MultiThreadProxy.release(wrapped);
    for (final value in [null, '', '  ', wrapped, '$url&deadline=1']) {
      expect(MultiThreadProxy.usableAudio(value), isFalse);
    }
    String? select(listen.PlayInfo info) => OnlineAudioController.selectPlayUrl(
      listen.PlayURLResp(playerInfo: [MapEntry(Int64.ONE, info)]),
      30280,
    );
    expect(
      OnlineAudioController.selectPlayUrl(listen.PlayURLResp(), 30280),
      isNull,
    );
    expect(select(listen.PlayInfo(playDash: listen.PlayDASH())), isNull);
    expect(select(listen.PlayInfo(playUrl: listen.PlayURL())), isNull);
    expect(
      select(
        listen.PlayInfo(
          playUrl: listen.PlayURL(
            durl: [
              listen.ResponseUrl(url: '', backupUrl: [url]),
            ],
          ),
        ),
      ),
      url,
    );
    VideoUtils.cdnService = CDNService.cos;
    addTearDown(() => VideoUtils.cdnService = CDNService.baseUrl);
    const original = 'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/audio';
    final durl = listen.PlayInfo(
      playUrl: listen.PlayURL(
        durl: [listen.ResponseUrl(url: original, backupUrl: [url])],
      ),
    );
    final dash = listen.PlayInfo(
      playDash: listen.PlayDASH(
        audio: [listen.DashItem(id: 30280, baseUrl: original, backupUrl: [url])],
      ),
    );
    addTearDown(() => VideoUtils.disableAudioCDN = true);
    for (final disabled in [false, true]) {
      VideoUtils.disableAudioCDN = disabled;
      final expected = disabled
          ? original
          : Uri.parse(original).replace(host: CDNService.cos.host).toString();
      expect(select(durl), expected);
      expect(select(dash), expected);
    }
    expect(
      select(
        listen.PlayInfo(
          playDash: listen.PlayDASH(
            audio: [
              listen.DashItem(id: 30280, baseUrl: wrapped),
              listen.DashItem(id: 30232, baseUrl: original),
            ],
          ),
        ),
      ),
      original,
    );
  });

  test(
    'switching to AU, missing CID or disabled skip drops the old UGC binding',
    () async {
      final reply = listen.PlayURLResp(
        playerInfo: [
          MapEntry(
            Int64.ONE,
            listen.PlayInfo(
              playUrl: listen.PlayURL(
                durl: [listen.ResponseUrl(url: url)],
              ),
            ),
          ),
        ],
      );
      Request();
      final mock = InterceptorsWrapper(
        onRequest: (options, handler) {
          handler.resolve(
            Response<Uint8List>(
              requestOptions: options,
              statusCode: 200,
              data: GrpcReq.compressProtobuf(reply.writeToBuffer()),
              headers: Headers.fromMap({
                'Grpc-Status': ['0'],
              }),
            ),
          );
        },
      );
      Request.dio.interceptors.insert(0, mock);
      addTearDown(() => Request.dio.interceptors.remove(mock));
      addTearDown(
        () => GStorage.setting.delete(SettingBoxKey.enableSponsorBlock),
      );

      for (final (type, enabled, missing) in [
        (2, true, false),
        (1, true, true),
        (1, false, false),
      ]) {
        await GStorage.setting.put(SettingBoxKey.enableSponsorBlock, true);
        final player = _TrackPlayer();
        final positions = player.stream.positions;
        addTearDown(positions.close);
        final audio = _TrackProbe()
          ..player = player
          ..itemType = 1
          ..index = 0
          ..playlist = [
            listen.DetailItem(),
            listen.DetailItem(
              item: listen.PlayItem(
                itemType: type,
                oid: Int64(2),
                subId: [Int64(3)],
              ),
            ),
          ];
        await audio.handleSBData([
          SegmentItemModel(
            category: 'sponsor',
            segment: [15000, 45000],
            uuid: 'first',
            videoDuration: 120000,
          ),
        ]);
        expect(audio.blockListener, isNotNull);
        expect(audio.segmentProgressList, hasLength(1));
        expect(audio.sbSegmentListRx.single.uuid, 'first');
        await GStorage.setting.put(SettingBoxKey.enableSponsorBlock, enabled);
        audio.playIndex(1, subId: missing ? [] : null);
        await audio.playing.future;
        await Future<void>.delayed(Duration.zero);
        expect(audio.index, 1);
        positions.add(const Duration(seconds: 16));
        expect(audio.skips, isEmpty);
        expect(audio.blockListener, isNull);
        expect(audio.segmentProgressList, isEmpty);
        expect(audio.sbSegmentListRx, isEmpty);
      }
    },
  );

  test('a late, failed or closed audio open cannot commit a new selection', () async {
    final player = _DelayedPlayer();
    final audio = _AudioProbe()
      ..player = player
      ..start = const Duration(seconds: 12);
    final committed = <int>[];
    Future<void> select(int i) => audio.onOpenMedia(
      '$url&item=$i',
      commitSelection: () {
        committed.add(i);
        return true;
      },
    );

    await audio.onOpenMedia(url, current: () => false);
    expect(player.opens, isEmpty);
    final first = audio.onOpenMedia(url);
    final second = select(2);
    expect(player.offsets, [const Duration(seconds: 12), null]);
    player.opens[1].complete();
    await second;
    player.opens[0].complete();
    await first;
    expect(committed, [2]);
    expect(audio.plays, 1);

    final failed = expectLater(select(3), throwsStateError);
    player.opens[2].completeError(StateError('open failed'));
    await failed;
    final closing = select(4);
    audio.sbPageClosed = true;
    player.opens[3].complete();
    await closing;
    expect(committed, [2]);
    expect(audio.plays, 1);
  });

  test('offline audio-only and DASH opens commit only the latest segments', () async {
    BiliDownloadEntryInfo entry(String title, bool only) => BiliDownloadEntryInfo(
      mediaType: 2,
      hasDashAudio: true,
      audioOnly: only,
      isCompleted: true,
      totalBytes: 128,
      downloadedBytes: 128,
      title: title,
      typeTag: '80',
      cover: '',
      preferedVideoQuality: 80,
      guessedTotalBytes: 128,
      totalTimeMilli: 60000,
      danmakuCount: 0,
      avid: 1,
      bvid: 'BVtest',
      pageData: PageInfo(
        cid: only ? 101 : 102,
        page: only ? 1 : 2,
        hasAlias: false,
        tid: 0,
      ),
    )..entryDirPath = title;
    expect(FileSource.fromEntry(entry('only', true)).audioOnly, isTrue);
    expect(FileSource.fromEntry(entry('both', false)).audioOnly, isFalse);
    final player = _DelayedPlayer();
    final probe = _OfflineProbe()
      ..player = player
      ..start = const Duration(seconds: 7)
      ..playlist = [entry('only', true), entry('both', false)]
      ..playIndex(0)
      ..playIndex(1);
    expect(player.urls.first, endsWith('video.m4s'));
    expect(player.urls.last, endsWith('audio.m4s'));
    expect(player.offsets, [const Duration(seconds: 7), null]);
    player.opens.last.complete();
    await Future<void>.delayed(Duration.zero);
    player.opens.first.complete();
    await Future<void>.delayed(Duration.zero);
    expect(probe.resets, ['both']);
    probe
      ..enabled = false
      ..playIndex(0);
    player.opens.last.complete();
    await Future<void>.delayed(Duration.zero);
    expect(probe.resets, ['both', 'only']);
  });

  test('expired URLs and mirror ports are handled independently', () {
    expect(MultiThreadProxy.expired('$url&deadline=1'), isTrue);
    expect(MultiThreadProxy.expired('$url&hdnts=exp%3D1~acl%3D%2F'), isTrue);
    expect(MultiThreadProxy.expired(url), isFalse);
    const source =
        'https://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/test?x=1';
    final changed = VideoUtils.getCdnUrl([
      source,
    ], defaultCDNService: CDNService.cos);
    expect(Uri.parse(changed).port, 443);
    expect(
      VideoUtils.getCdnUrl(
        [source],
        defaultCDNService: CDNService.cos,
        isAudio: true,
      ),
      source,
    );
    final resolver = CdnResolver(
      selected: changed,
      playUrls: [source],
      bans: CdnBanList(),
      originalsOnly: true,
      overseas: false,
    );
    expect(resolver.urls(), [source]);
  });

  test(
    'selected original leads serial and parallel startup, even when fourth',
    () async {
      const selected = 'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/a';
      final raw = [
        for (var i = 1; i <= 3; i++)
          'https://n$i.mcdn.bilivideo.cn:4483/v1/resource/a',
        selected,
        selected,
      ];
      expect(
        VideoUtils.getCdnUrl(
          raw,
          defaultCDNService: CDNService.backupUrl,
          isAudio: true,
        ),
        selected,
      );
      final urls = [
        for (var i = 1; i <= 3; i++) 'http://127.0.0.1:${origin.port}/backup$i',
        url,
        url,
      ];
      final downloader = RangeDownloader(PrioritySemaphore(4));
      for (final serial in [true, false]) {
        final resolver = CdnResolver(
          selected: url,
          playUrls: urls,
          bans: CdnBanList(),
          originalsOnly: true,
          overseas: false,
        );
        expect(resolver.urls(), [url, ...urls.take(3)]);
        expect(resolver.startupCandidates(urls), resolver.urls());
        expect(resolver.rescueCandidates().first, url);
        paths.clear();
        if (serial) {
          await downloader.downloadSerial(
            const ByteRange(0, 127),
            resolver,
            CancelToken(),
          );
        } else {
          for (final start in [0, 128]) {
            await downloader.downloadStartupRange(
              ByteRange(start, start + 127),
              resolver,
              urls,
              CancelToken(),
            );
          }
        }
        expect(paths.first, '/media');
        expect(paths.where((path) => path == '/media').length, serial ? 1 : 2);
      }
    },
  );

  CdnResolver pair(String first) => CdnResolver(
    selected: first,
    playUrls: [first, 'http://localhost:${origin.port}/backup'],
    bans: CdnBanList(),
    originalsOnly: true,
    overseas: false,
  );

  test(
    'prefer a less loaded host and exclude queued requests from live counts',
    () {
      final resolver = pair(url);
      final urls = resolver.urls();
      resolver
        ..success(urls.first, 1000)
        ..success(urls.last, 800);
      resolver.activity.enqueue('127.0.0.1');
      expect(resolver.activity.snapshot(), isEmpty);
      resolver.preferAvailable(urls);
      expect(Uri.parse(urls.first).host, 'localhost');
      resolver.activity.dequeue('127.0.0.1');
      resolver.preferAvailable(urls);
      expect(urls.first, url);
    },
  );

  test('a queued primary gets the first slot even after 900 ms', () async {
    final slots = PrioritySemaphore(1);
    final resolver = pair(url);
    await slots.acquire(null, 120);
    final result = RangeDownloader(slots).downloadRange(
      const ByteRange(0, 1023),
      resolver,
      CancelToken(),
      concurrency: 4,
    );
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    expect(requests, isEmpty);
    slots.release();
    await result;
    expect(resolver.activity.lastWinner, '127.0.0.1');
    expect(resolver.activity.rescues, 0);
  });

  test('one stalled head gets a real rescue, AI never races a copy', () async {
    for (final background in [false, true]) {
      final resolver = pair('http://127.0.0.1:${origin.port}/slow');
      final cancel = CancelToken();
      hold = Completer<void>();
      final result = RangeDownloader(PrioritySemaphore(2)).downloadRange(
        const ByteRange(0, 1023),
        resolver,
        cancel,
        concurrency: 2,
        background: background,
      );
      if (background) {
        await Future<void>.delayed(const Duration(milliseconds: 1100));
        expect(resolver.activity.rescues, 0);
        hold!.complete();
        hold = null;
      }
      final data = await result.timeout(const Duration(seconds: 4));
      expect(data.bytes, orderedEquals(media.sublist(0, 1024)));
      expect(resolver.activity.rescueWins, background ? 0 : 1);
      hold?.complete();
      hold = null;
    }
  });
}
