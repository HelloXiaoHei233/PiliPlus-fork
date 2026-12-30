import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models_new/video/video_play_info/view_point.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;
import 'package:PiliPlus/services/sponsor_block/sb_community.dart';
import 'package:PiliPlus/services/sponsor_block/sb_hybrid.dart';
import 'package:flutter_test/flutter_test.dart';

const media = (bv: 'BV1CsgczHEXF', cid: 31099128366);
const primary = SbNode(SbNode.primary, enabled: true);
const mirror = SbNode(SbNode.mirror, enabled: true);
const row = <String, dynamic>{
  'UUID': 'abc',
  'category': 'sponsor',
  'actionType': 'skip',
  'segment': [27.033, 44.3],
  'cid': '31099128366',
  'videoDuration': 162.6,
  'votes': 1,
};

({int status, String body, String? retryAfter}) response(
  Object data, {
  int status = 200,
  String? retryAfter,
}) => (status: status, body: jsonEncode(data), retryAfter: retryAfter);

Future<SbReply> run(
  SbCommunityClient client, {
  SbMediaKey key = media,
  SbLookup? lookup,
  bool allowed = true,
  bool recent = false,
}) => (lookup ?? SbLookup()).run(
  client,
  key,
  [primary, mirror],
  allowed: () => allowed,
  recent: recent,
);

void main() {
  test('only HTTPS origins and no URL secrets', () {
    expect(SbNode.parse(' bsb.prts.cc/ '), SbNode.primary);
    expect(
      SbNode.parse('https://host.example:8443'),
      'https://host.example:8443',
    );
    for (final bad in [
      'http://test.org',
      'test.org?a=b',
      'https://x@y',
      'https://x/api',
      'https://x#f',
      '//x',
      'host:70000',
      'https://user:pw@host',
      'https://host%40test',
      'bad host',
    ]) {
      expect(SbNode.parse(bad), isNull, reason: bad);
    }
  });

  test('strict response validation, exact CID, millisecond conversion and visibility', () {
    final ok = SbReply.parse(
      [
        {...row, 'source': 2, 'confidence': 1},
      ],
      primary,
      media.cid,
    );
    expect(ok.items.single.start, 27033);
    expect(ok.items.single.end, 44300);
    expect(ok.items.single.duration, 162600);
    for (final patch in <Map<String, dynamic>>[
      {'cid': 1},
      {'cid': null},
      {'UUID': ''},
      {'actionType': 'full'},
      {'actionType': 'mute'},
      {'category': 'poi_highlight'},
      {'category': 'unknown'},
      {'category': 'jumpscare'},
      {'hidden': true},
      {'shadowHidden': -1},
      {'hidden': '2'},
      {'votes': -2},
      {'votes': 'bad'},
      {
        'segment': [0, 0],
      },
      {
        'segment': [-1, 2],
      },
      {
        'segment': [12, 4],
      },
      {
        'segment': [0, double.nan],
      },
      {
        'segment': [0, double.infinity],
      },
      {
        'segment': [0, 1, 2],
      },
      {'videoDuration': -1},
    ]) {
      expect(
        SbReply.parse(
          [
            {...row, ...patch},
          ],
          primary,
          media.cid,
        ).kind,
        SbReplyKind.invalid,
        reason: patch.toString(),
      );
    }
    expect(SbReply.parse([row, row], primary, media.cid).items, hasLength(1));
    expect(SbReply.parse([], primary, media.cid).kind, SbReplyKind.empty);
  });

  test('no consent, invalid BV or disabled nodes cannot dispatch; readiness sends no media', () async {
    final sent = <Uri>[];
    final c = SbCommunityClient(
      fetch: (uri, t) async {
        sent.add(uri);
        return response([]);
      },
    );
    await run(c, allowed: false);
    await run(c, key: (bv: 'not-a-video', cid: 1));
    await run(c, key: (bv: media.bv, cid: 0));
    await SbLookup().run(c, media, [], allowed: () => true);
    expect(sent, isEmpty);
    expect(await c.ready(primary, CancelToken()), isTrue);
    expect(sent.single.toString(), 'https://bsb.prts.cc/api/ready');
  });

  test(
    'one route, no user data; hits are cached per endpoint and part',
    () async {
      final sent = <Uri>[];
      final c = SbCommunityClient(
        fetch: (uri, t) async {
          sent.add(uri);
          return response([row]);
        },
      );
      expect((await run(c)).items, hasLength(1));
      expect((await run(c)).cached, isTrue);
      expect(sent.single.queryParameters, {
        'videoID': media.bv,
        'cid': media.cid.toString(),
        'actionType': 'skip',
      });
      await SbLookup().run(c, media, [mirror], allowed: () => true);
      expect(sent.last.host, 'mirror.yqu.moe');
      expect(
        (await run(c, key: (bv: media.bv, cid: 2))).kind,
        SbReplyKind.invalid,
      );
      expect(sent, hasLength(4));
      c.clear();
      expect((await run(c)).cached, isFalse);
    },
  );

  test('cache only an explicit empty array; unavailable routes do not poison a later attempt', () async {
    var now = DateTime(2026);
    int calls = 0, code = 404;
    final c = SbCommunityClient(
      clock: () => now,
      fetch: (uri, t) async {
        calls++;
        return response([], status: code);
      },
    );
    for (final status in [404, 302, 503]) {
      code = status;
      expect((await run(c)).kind, SbReplyKind.failed);
    }
    expect(calls, 6);
    code = 200;
    expect((await run(c, recent: true)).kind, SbReplyKind.empty);
    expect((await run(c)).cached, isTrue);
    expect(calls, 7);
    now = now.add(const Duration(minutes: 6));
    expect((await run(c)).cached, isFalse);
    now = now.add(const Duration(minutes: 29));
    expect((await run(c)).cached, isTrue);
    now = now.add(const Duration(minutes: 2));
    expect((await run(c)).cached, isFalse);
  });

  test('429 backs off the entire group instead of rotating mirrors', () async {
    var now = DateTime(2026);
    int count = 0;
    final c = SbCommunityClient(
      clock: () => now,
      fetch: (_, _) async {
        count++;
        return response([], status: 429, retryAfter: '60');
      },
    );
    await run(c);
    expect(
      (await SbLookup().run(c, media, [mirror], allowed: () => true)).kind,
      SbReplyKind.limited,
    );
    expect(count, 1);
    now = now.add(const Duration(seconds: 61));
    await run(c);
    expect(count, 2);
  });

  test(
    'same-key requests share one flight until the last consumer leaves',
    () async {
      final reply = Completer<void>();
      final tokens = <CancelToken>[];
      final c = SbCommunityClient(
        fetch: (_, t) async {
          tokens.add(t);
          await reply.future;
          return response([row]);
        },
      );
      final a = SbLookup();
      final b = SbLookup();
      final first = run(c, lookup: a);
      final second = run(c, lookup: b);
      a.cancel();
      expect((await first).kind, SbReplyKind.cancelled);
      expect(tokens.single.isCancelled, isFalse);
      reply.complete();
      expect((await second).kind, SbReplyKind.hit);
      expect(tokens, hasLength(1));
    },
  );

  testWidgets('3s decision and 5s cancellation are shared by both routes', (
    tester,
  ) async {
    final tokens = <CancelToken>[];
    final t0 = DateTime(2026);
    var elapsed = 0;
    final c = SbCommunityClient(
      clock: () => t0.add(Duration(milliseconds: elapsed)),
      fetch: (_, token) {
        tokens.add(token);
        return Completer<Never>().future;
      },
    );
    SbReply? result;
    unawaited(
      run(c).then((r) {
        result = r;
      }),
    );
    elapsed = 1500;
    await tester.pump(const Duration(milliseconds: 1500));
    expect(tokens, hasLength(2));
    expect(tokens.first.isCancelled, isTrue);
    elapsed = 2999;
    await tester.pump(const Duration(milliseconds: 1499));
    expect(result, isNull);
    elapsed = 3000;
    await tester.pump(const Duration(milliseconds: 1));
    expect(result?.kind, SbReplyKind.slow);
    expect(tokens.last.isCancelled, isFalse);
    elapsed = 5000;
    await tester.pump(const Duration(seconds: 2));
    expect(tokens.last.isCancelled, isTrue);
  });

  testWidgets('late answer warms cache but never replaces the 3s decision', (
    tester,
  ) async {
    int calls = 0;
    final c = SbCommunityClient(
      fetch: (_, _) async {
        calls++;
        await Future<void>.delayed(const Duration(seconds: 4));
        return response([row]);
      },
    );
    Future<SbReply> get() =>
        SbLookup().run(c, media, [primary], allowed: () => true);
    final first = get();
    await tester.pump(const Duration(seconds: 3));
    expect((await first).kind, SbReplyKind.slow);
    await tester.pump(const Duration(seconds: 1));
    expect((await get()).cached, isTrue);
    expect(calls, 1);
    expect((await first).kind, SbReplyKind.slow);
  });

  test(
    'clear cancels the in-flight request and prevents late writes',
    () async {
      final pending = Completer<void>();
      int count = 0;
      final c = SbCommunityClient(
        fetch: (_, t) async {
          count++;
          await pending.future;
          return response([row]);
        },
      );
      final first = run(c);
      c.clear();
      pending.complete();
      expect((await first).kind, SbReplyKind.cancelled);
      expect((await run(c)).cached, isFalse);
      expect(count, 2);
    },
  );

  group('mixed playback policy', () {
    late SbHybrid h;
    final targets = SbTargets(
      (type) => type == .sponsor ? SkipType.skipOnce : SkipType.skipManually,
      0,
    );
    setUp(() {
      h = SbHybrid(media, 0)..duration = 162600;
    });
    List<SegmentModel> plan({
      List<SegmentModel> local = const [],
      bool manual = false,
    }) => h.project(
      local: local,
      targets: targets,
      mixed: true,
      manualOnly: manual,
      dismissed: (_, _) => false,
    );
    SegmentModel local({int source = 0, int start = 28000, int end = 44000}) =>
        SegmentModel(
          uuid: 'local',
          segmentType: .sponsor,
          segment: (start, end),
          skipType: .skipOnce,
          source: source,
        );

    test('intro only cannot suppress sponsor inference; all relevant spans survive', () {
      h
        ..settled = true
        ..reply = SbReply.parse(
          [
            {
              ...row,
              'category': 'intro',
              'segment': [0, 4.8],
            },
          ],
          primary,
          media.cid,
        );
      expect(plan().single.automatic, isFalse);
      expect(h.enough, isFalse);
      h.reply = SbReply.parse(
        [
          row,
          {
            ...row,
            'segment': [65, 81],
            'UUID': 'next',
          },
        ],
        primary,
        media.cid,
      );
      expect(plan(), hasLength(2));
      expect(h.enough, isTrue);
      expect(plan(manual: true).every((s) => !s.automatic), isTrue);
      expect(plan(local: [local(source: 2)]).first.fromCommunity, isFalse);
    });
    test('manual decisions win, history waits, partial results never suppress a scan', () {
      expect(plan(local: [local(source: 1)]).single.automatic, isFalse);
      expect(h.localHit, isFalse);
      h.settled = true;
      expect(plan(local: [local(source: 1)]).single.automatic, isTrue);
      expect(h.enough, isTrue);
      expect(h.localHit, isFalse);
      plan(local: [local(source: 4)]);
      expect(h.enough, isFalse);
      h.reply = SbReply.parse([row], primary, media.cid);
      final hand = local(source: 2, start: 31000, end: 35000);
      expect(plan(local: [hand]).single, same(hand));
      expect(h.localHit, isTrue);
      expect(plan(local: [local(source: 1)]).single.fromCommunity, isTrue);
      expect(
        plan(local: [local(source: 1, end: 74000)]).every((s) => !s.automatic),
        isTrue,
      );
    });
    test('bad timelines, custom nodes, chain guard, review and ignore', () {
      h
        ..settled = true
        ..reply = SbReply.parse(
          [
            {...row, 'videoDuration': 80},
          ],
          primary,
          media.cid,
        );
      expect(plan(), isEmpty);
      h.reply = SbReply.parse(
        [row],
        const SbNode('https://example.org', enabled: true),
        media.cid,
      );
      expect(plan().single.automatic, isFalse);
      expect(h.enough, isFalse);
      h.reply = SbReply.parse(
        [
          {
            ...row,
            'segment': [0, 60],
          },
          {
            ...row,
            'segment': [61, 140],
            'UUID': 'b',
          },
        ],
        primary,
        media.cid,
      );
      expect(plan().every((s) => !s.automatic), isTrue);
      h.reply = SbReply.parse([row], primary, media.cid);
      final item = plan().single;
      h.seek(29000);
      expect(h.reviewing(item, 30000), isTrue);
      expect(h.reviewing(item, 47000), isFalse);
      h.ignored.add(item);
      expect(plan(local: [local(source: 3)]), isEmpty);
      final intro = SegmentModel(
        uuid: 'intro',
        segmentType: .intro,
        segment: item.segment,
        skipType: .skipManually,
        source: 1,
      );
      expect(plan(local: [intro]).single, same(intro));
    });
    test('chapter suggestions require an applicable timeline and recognizable wording', () {
      final chapters = sbAdChapters([
        ViewPoint(type: 2, from: 10, to: 45, content: '本期赞助商'),
        ViewPoint(type: 2, from: 60, to: 145, content: '正片'),
        ViewPoint(type: 1, from: 3, to: 7, content: '广告时间'),
        ViewPoint(type: 2, from: 120, to: 180, content: '广告时间'),
      ], 150000);
      expect(chapters.single.start, 10);
    });
  });
}
