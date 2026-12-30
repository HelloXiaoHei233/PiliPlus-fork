import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/sponsor_block.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/pages/mine/controller.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/pages/sponsor_block/community_settings.dart';
import 'package:PiliPlus/pages/sponsor_block/results.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_device.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show GetxController;
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart'
    show Player, PlayerState, PlayerStream;

import 'accounts/stub_device.dart';

const _bv = 'BV1CsgczHEXF';

class _Rules with BlockConfigMixin {
  final seeks = StreamController<SbSeekTarget>.broadcast(sync: true);
  @override
  Stream<SbSeekTarget> seeksFor(String bvid, int cid) => seeks.stream;
}

class _Events extends Fake implements PlayerStream {
  final events = StreamController<Duration>.broadcast(sync: true);
  @override
  Stream<Duration> get position => events.stream;
  @override
  Stream<Duration> get buffer => const Stream.empty();
}

class _Player extends Fake implements Player {
  @override
  final state = PlayerState(playing: true, buffer: const Duration(seconds: 80));
  @override
  final _Events stream = _Events();
}

class _Page extends GetxController with BlockMixin {
  _Page(this.sbDevice);
  @override
  final SbDevice sbDevice;
  @override
  final _Rules blockConfig = _Rules();
  @override
  final _Player player = _Player();
  @override
  bool get isUgc => true;
  @override
  bool get autoPlay => true;
  @override
  bool get preInitPlayer => false;
  @override
  bool get sbCanQuery => true;
  @override
  int get timeLength => 120000;
  @override
  int get currPosInMilliseconds => player.state.position.inMilliseconds;
  @override
  int? sbCreatorFor(String bv) => 88;
  final skips = <int>[];
  @override
  Future<void> onSkip(SegmentModel item, {bool isSkip = true}) async {
    skips.add(item.segment.$2);
  }

  @override
  Future<void> onSeek(Duration duration) async {}
  void tick(int seconds) {
    player.state.position = Duration(seconds: seconds);
    player.stream.events.add(player.state.position);
  }

  Future<void> open(int cid, {bool online = true}) async {
    await querySponsorBlock(bvid: _bv, cid: cid, onlineVideo: online);
    if (online) onSbManifest(_bv, cid, timeLength);
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  final db = SbDatabase.instance;
  late _Page page;
  late SbDevice device;
  final calls = <Uri>[];
  final tokens = <CancelToken>[];
  Completer<void>? hold;
  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('sb-hybrid-');
    appSupportDirPath = tmp.path;
    Hive.init(tmp.path);
    GStorage.regAdapter();
    GStorage.setting = await Hive.openBox<dynamic>(
      'setting',
      bytes: Uint8List(0),
    );
    GStorage.localCache = await Hive.openBox<dynamic>(
      'localCache',
      bytes: Uint8List(0),
    );
    GStorage.video = await Hive.openBox<dynamic>('video', bytes: Uint8List(0));
    Accounts.account = await Hive.openBox<LoginAccount>(
      'account',
      bytes: Uint8List(0),
    );
    stubAccountNetwork();
    await db.database;
  });
  setUp(() async {
    await GStorage.localCache.clear();
    await GStorage.setting.putAll({
      SettingBoxKey.enableSponsorBlock: true,
      SettingBoxKey.sbModelTier: 2,
    });
    MineController.anonymity.value = false;
    calls.clear();
    tokens.clear();
    hold = null;
    device = SbDevice(
      client: SbCommunityClient(
        fetch: (uri, token) async {
          calls.add(uri);
          tokens.add(token);
          await hold?.future;
          return (
            status: 200,
            body: jsonEncode([
              {
                'UUID': 'community-id',
                'category': 'sponsor',
                'actionType': 'skip',
                'cid': uri.queryParameters['cid'],
                'segment': [
                  uri.queryParameters['cid'] == '4' ? 0.0 : 10.0,
                  20.0,
                ],
                'videoDuration': 120,
                'votes': 1,
              },
            ]),
            retryAfter: null,
          );
        },
      ),
    )..bind();
    page = _Page(device);
  });
  tearDown(() async {
    page.onClose();
    device.dispose();
    await page.blockConfig.seeks.close();
    await page.player.stream.events.close();
    if (hold?.isCompleted == false) hold?.complete();
    await db.clearSegmentsBySource(null);
  });
  tearDownAll(() async {
    await (await db.database).close();
    await Hive.close();
    await tmp.delete(recursive: true);
  });
  Future<void> enable() async {
    await device.save(mixed: true);
    await Future<void>.delayed(Duration.zero);
    expect(device.mixed, isTrue);
  }

  Future<void> seed(int source, int category) async {
    await (await db.database).rawInsert(
      'INSERT INTO segments(uuid,bvid,cid,start_ms,end_ms,category,source,duration_ms) VALUES(?,?,?,?,?,?,?,?)',
      ['old', _bv, 1, 30000, 40000, category, source, 120000],
    );
  }

  test('local default, settings restore, downloads, audio and incognito never opt in', () async {
    await page.open(1);
    expect(calls, isEmpty);
    await GStorage.importAllJsonSettings({
      'setting': {
        SettingBoxKey.enableSponsorBlock: true,
        LocalCacheKey.sbDevice: {'mixed': true},
      },
      'video': {},
    });
    expect(device.mixed, isFalse);
    page.resetBlock();
    await enable();
    expect(GStorage.exportAllSettings(), isNot(contains('bsb.prts.cc')));
    await SponsorBlock.getSkipSegments(bvid: _bv, cid: 1);
    await page.open(2, online: false);
    MineController.anonymity.value = true;
    await page.open(3);
    expect(calls, isEmpty);
  });
  test(
    'a trusted local sponsor stops the request; intro only still permits it',
    () async {
      await enable();
      await seed(0, 0);
      await page.open(1);
      expect(calls, isEmpty);
      await (await db.database).rawUpdate('UPDATE segments SET category=5');
      await page.open(1);
      expect(calls, hasLength(1));
      expect(page.sbSegmentListRx, hasLength(2));
    },
  );
  test(
    'wrong part responses and disabled mode cannot refill the timeline',
    () async {
      await enable();
      hold = Completer<void>();
      await page.open(1);
      await page.open(2);
      expect(tokens.first.isCancelled, isTrue);
      await device.save(mixed: false);
      await Future<void>.delayed(Duration.zero);
      expect(tokens.last.isCancelled, isTrue);
      hold!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(page.sbSegmentListRx, isEmpty);
    },
  );
  test(
    'a clear cancels both the HTTP consumer and any cache publication',
    () async {
      await enable();
      hold = Completer<void>();
      await page.open(1);
      await db.clearSegmentsBySource(null);
      hold!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(tokens.first.isCancelled, isTrue);
      expect(page.sbSegmentListRx, isEmpty);
      await page.open(1);
      expect(calls, hasLength(2));
    },
  );
  test(
    'incognito and withdrawal revoke a visible result immediately',
    () async {
      await enable();
      await page.open(1);
      expect(page.sbSegmentListRx.single.fromCommunity, isTrue);
      MineController.anonymity.value = true;
      await Future<void>.delayed(Duration.zero);
      expect(page.sbSegmentListRx, isEmpty);
      expect(page.getFirstSegment(11 * 1000), const Duration(seconds: 11));
      expect(calls, hasLength(1));
      await device.save(mixed: false);
      MineController.anonymity.value = false;
      await Future<void>.delayed(Duration.zero);
      expect(page.sbSegmentListRx, isEmpty);
      expect(calls, hasLength(1));
    },
  );

  test('a pending community request is abandoned on cover, never replayed on return', () async {
    await enable();
    hold = Completer<void>();
    await page.open(1);
    page.suspendSbLookup();
    hold!.complete();
    await Future<void>.delayed(Duration.zero);
    page.resumeSbLookup();
    await Future<void>.delayed(Duration.zero);
    expect(page.sbSegmentListRx, isEmpty);
    expect(calls, hasLength(1));
  });

  test(
    'AI history can be displayed but not auto-skipped until community finishes',
    () async {
      await enable();
      await seed(1, 0);
      hold = Completer<void>();
      await page.open(1);
      expect(page.sbSegmentListRx.single.automatic, isFalse);
      page.tick(31);
      expect(page.skips, isEmpty);
      hold!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(page.sbSegmentListRx, hasLength(2));
      expect(page.skips, isEmpty);
      page.tick(32);
      expect(page.skips, [40000]);
      expect(await db.querySegments(bvid: _bv, cid: 1), hasLength(1));
    },
  );
  test(
    'community is visible with AI disabled; no cloud edit, save or completion',
    () async {
      await enable();
      await page.open(1);
      final item = page.sbSegmentListRx.single;
      expect(item.fromCommunity, isTrue);
      expect(page.sbHitLocalDb.value, isFalse);
      await page.changeSbSegmentCategory(item, .intro);
      await page.removeSbSegment(item);
      await page.saveLiveSbSegments();
      expect(await db.querySegments(bvid: _bv, cid: 1), isEmpty);
      expect(await (await db.database).query('scan_state'), isEmpty);
      expect(page.hasUnsavedLiveSbSegments, isFalse);
      page
        ..ignoreCommunity(item)
        ..refreshSbRules();
      expect(page.sbSegmentListRx, isEmpty);
      expect(calls, hasLength(1));
    },
  );
  test(
    'a paused quality change cannot spend a community skip at zero',
    () async {
      await enable();
      page.player.state.playing = false;
      await page.open(4);
      expect(page.getFirstSegment(), isNull);
      expect(page.sbSegmentListRx.single.hasSkipped, isFalse);
      page.tick(1);
      expect(page.skips, isEmpty);
      page.player.state.playing = true;
      page.tick(2);
      expect(page.skips, [20000]);
    },
  );

  test(
    'a successful user seek takes priority over delayed local rows',
    () async {
      await seed(0, 0);
      final pending = page.querySponsorBlock(
        bvid: _bv,
        cid: 1,
        onlineVideo: true,
      );
      page.blockConfig.seeks.add(
        SbSeekTarget(const Duration(seconds: 32), 57000, userInitiated: true),
      );
      page.tick(32);
      await pending;
      page.onSbManifest(_bv, 1, page.timeLength);
      page.tick(33);
      expect(page.skips, isEmpty);
    },
  );

  test(
    'disabling the assistant aborts a health check without a media request',
    () async {
      await enable();
      hold = Completer<void>();
      final token = CancelToken();
      final result = device.client.ready(device.nodes.first, token);
      await GStorage.setting.put(SettingBoxKey.enableSponsorBlock, false);
      await Future<void>.delayed(Duration.zero);
      expect(token.isCancelled, isTrue);
      hold!.complete();
      expect(await result, isFalse);
      expect(calls.single.path, '/api/ready');
      expect(calls.single.hasQuery, isFalse);
    },
  );

  test('manual review before response protects this visit, including repeated refresh', () async {
    await enable();
    hold = Completer<void>();
    await page.open(1);
    page.blockConfig.seeks.add(
      SbSeekTarget(const Duration(seconds: 12), 27000, userInitiated: true),
    );
    hold!.complete();
    await Future<void>.delayed(Duration.zero);
    page
      ..tick(12)
      ..tick(15);
    expect(page.skips, isEmpty);
    page.blockConfig.seeks.add(
      SbSeekTarget(const Duration(seconds: 3), 17000, userInitiated: true),
    );
    page
      ..tick(9)
      ..tick(12);
    expect(page.skips, [20000]);
    page
      ..refreshSbRules()
      ..tick(14);
    expect(page.skips, [20000]);
    await device.save(manualUps: {88});
    await Future<void>.delayed(Duration.zero);
    expect(page.sbSegmentListRx.single.automatic, isFalse);
    expect(calls, hasLength(1));
  });

  testWidgets('consent and node management never probe automatically', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CommunitySettings(device: device)),
      ),
    );
    await tester.tap(find.text('标记来源'));
    await tester.pumpAndSettle();
    expect(find.textContaining('BV 号'), findsOneWidget);
    await tester.tap(find.text('本地与社区'));
    await tester.pumpAndSettle();
    expect(device.mixed, isTrue);
    await tester.tap(find.text('社区服务器'));
    await tester.pumpAndSettle();
    expect(find.text('bsb.prts.cc'), findsOneWidget);
    expect(calls, isEmpty);
    await tester.tap(find.byTooltip('添加服务器'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'example.org');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(device.nodes.last.enabled, isFalse);
    expect(find.text('example.org'), findsOneWidget);
    expect(calls, isEmpty);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.text('example.org'), findsNothing);
    expect(calls, isEmpty);
  });

  testWidgets('a community row has ignore instead of permanent edit controls', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await enable();
      await page.open(1);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SbResults(controller: page)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('本次忽略'), findsOneWidget);
    expect(find.byTooltip('改类别'), findsNothing);
    expect(find.byTooltip('删除'), findsNothing);
    await tester.tap(find.text('本次忽略'));
    await tester.pumpAndSettle();
    expect(find.text('本次忽略'), findsNothing);
    expect(calls, hasLength(1));
  });
}
