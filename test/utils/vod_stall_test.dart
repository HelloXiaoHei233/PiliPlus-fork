import 'dart:ffi';

import 'package:PiliPlus/plugin/pl_player/models/vod_stall.dart';
import 'package:PiliPlus/plugin/pl_player/utils/vod_clocks.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mp;

void main() {
  late VodStall stall;
  late int reads;

  setUp(() {
    stall = VodStall()..open(1, automatic: false);
    reads = 0;
  });

  StallAction? tick(
    int sec, {
    int source = 1,
    int bytes = 8000,
    bool eligible = true,
    bool available = true,
    double? audio,
    double reader = 639.208333,
    double end = 639.208333,
    int? at,
    int remaining = 120,
  }) {
    final position = at ?? 642 + sec;
    return stall.observe(
      source: source,
      now: Duration(seconds: sec),
      position: Duration(seconds: position),
      duration: Duration(seconds: position + remaining),
      delivered: bytes,
      eligible: eligible,
      read: () {
        reads++;
        if (!available) return null;
        return (
          audio: audio ?? position.toDouble(),
          videoReader: reader,
          videoEnd: end,
        );
      },
    );
  }

  test('no native polling before evidence, no action for a single timeout', () {
    expect(stall.signal(1, 'http: Immediate exit requested'), isFalse);
    for (var i = 0; i < 8; i++) {
      expect(tick(i), isNull);
    }
    expect(reads, 0);
    expect(
      stall.signal(
        1,
        'http: Error reading HTTP response: Connection timed out',
      ),
      isTrue,
    );
    expect(tick(9), isNull);
    for (var i = 10; i < 18; i++) {
      expect(tick(i, reader: 642.0 + i, end: 720), isNull);
    }
    expect(stall.suspect, isFalse);
    expect(reads, 2);
  });

  test('a delayed network retry consumes the same recovery allowance', () {
    expect(stall.recovery(), StallAction.reopen);
    stall
      ..open(2, automatic: true)
      ..deliveryFailed(2);
    for (var i = 0; i < 3; ++i) {
      expect(tick(i, source: 2), isNull);
    }
    expect(tick(3, source: 2), StallAction.manual);
  });

  test(
    'short video with advancing audio reopens once, then requires a tap',
    () {
      expect(
        stall.signal(1, 'http: Stream ends prematurely at 1, should be 2'),
        isTrue,
      );
      expect(stall.signal(1, 'NULL: Invalid OBU length: 42'), isFalse);
      for (var i = 0; i < 3; i++) {
        expect(tick(i), isNull);
      }
      expect(tick(3), StallAction.reopen);
      expect(tick(4), isNull);
      stall.open(2, automatic: true);
      expect(stall.signal(1, 'Seek failed (to 1, size 2)'), isFalse);
      stall.deliveryFailed(2);
      expect(tick(5), isNull);
      for (var i = 6; i < 9; i++) {
        expect(tick(i, source: 2), isNull);
      }
      expect(tick(9, source: 2), StallAction.manual);
      stall.open(3, automatic: false);
      expect(stall.signal(3, 'NULL: Failed to parse temporal unit.'), isTrue);
      for (var i = 10; i < 13; i++) {
        expect(tick(i, source: 3), isNull);
      }
      expect(tick(13, source: 3), StallAction.reopen);
    },
  );

  test(
    'pause, cover, seek, or a long gap require a new continuous observation',
    () {
      stall.deliveryFailed(1);
      expect(tick(0), isNull);
      expect(tick(1), isNull);
      expect(tick(2, eligible: false), isNull);
      expect(tick(3), isNull);
      expect(tick(4), isNull);
      stall.interrupt();
      expect(tick(5), isNull);
      expect(tick(6), isNull);
      expect(tick(10), isNull);
      expect(tick(11), isNull);
      expect(tick(12), isNull);
      expect(tick(13), StallAction.reopen);
    },
  );

  test('missing clocks, natural tail and static audio are not a freeze', () {
    stall.signal(1, 'NULL: Invalid OBU length: 1');
    for (var i = 0; i < 6; i++) {
      expect(tick(i, available: false), isNull);
    }
    expect(stall.suspect, isFalse);
    expect(reads, 4);
    stall.deliveryFailed(1);
    for (var i = 0; i < 6; i++) {
      expect(tick(6 + i, audio: double.nan), isNull);
    }
    stall.deliveryFailed(1);
    for (var i = 0; i < 6; i++) {
      expect(tick(12 + i, remaining: 4), isNull);
    }
    for (var i = 0; i < 6; i++) {
      expect(tick(18 + i, at: 642), isNull);
    }
    expect(tick(27), isNull);
    expect(tick(28, available: false), isNull);
    expect(tick(29), isNull);
    expect(tick(30), isNull);
  });

  test('delivery and per-stream progress veto recovery even with a stale aggregate', () {
    stall.signal(1, 'Seek failed (to 500, size 501)');
    for (var i = 0; i < 8; i++) {
      expect(tick(i, bytes: 1000 * i), isNull);
    }
    for (var i = 8; i < 16; i++) {
      expect(tick(i, reader: 635.0 + i, end: 635.0 + i), isNull);
    }
    stall.open(2, automatic: false);
    expect(tick(16, source: 2), isNull);
    expect(stall.suspect, isFalse);
  });

  test(
    'mpv node: select video by type, reject missing or malformed clocks',
    () {
      using((arena) {
        mp.mpv_node map(List<String> keys) {
          final node = arena<mp.mpv_node>().ref
            ..format = mp.mpv_format.MPV_FORMAT_NODE_MAP
            ..u.list = arena<mp.mpv_node_list>();
          final entries = node.u.list.ref
            ..num = keys.length
            ..keys = arena<Pointer<Uint8>>(keys.length)
            ..values = arena<mp.mpv_node>(keys.length);
          for (var i = 0; i < keys.length; i++) {
            entries.keys[i] = keys[i].toNativeUtf8(allocator: arena).cast();
          }
          return node;
        }

        final state = map(['ts-per-stream']);
        expect(parseVodClocks(644, state), isNull);
        final tracks = state.u.list.ref.values[0]
          ..format = mp.mpv_format.MPV_FORMAT_NODE_ARRAY
          ..u.list = arena<mp.mpv_node_list>();
        tracks.u.list.ref
          ..num = 2
          ..values = arena<mp.mpv_node>(2);
        for (var i = 0; i < 2; i++) {
          final entry = map(['cache-end', 'type', 'reader-pts']);
          final fields = entry.u.list.ref.values;
          fields[0].format = mp.mpv_format.MPV_FORMAT_DOUBLE;
          fields[0].u.double_ = i == 0 ? 768 : 639.208333;
          fields[1].format = mp.mpv_format.MPV_FORMAT_STRING;
          fields[1].u.string = (i == 0 ? 'audio' : 'video')
              .toNativeUtf8(allocator: arena)
              .cast();
          fields[2].format = mp.mpv_format.MPV_FORMAT_INT64;
          fields[2].u.int64 = i == 0 ? 650 : 639;
          tracks.u.list.ref.values[i] = entry;
        }
        expect(parseVodClocks(644, state), (
          audio: 644.0,
          videoReader: 639.0,
          videoEnd: 639.208333,
        ));
        final video = tracks.u.list.ref.values[1].u.list.ref.values;
        video[2].format = mp.mpv_format.MPV_FORMAT_NONE;
        expect(parseVideoTimes(state), (reader: null, end: 639.208333));
        expect(parseVodClocks(644, state), isNull);
        video[2].format = mp.mpv_format.MPV_FORMAT_INT64;
        video[0].format = mp.mpv_format.MPV_FORMAT_NONE;
        expect(parseVideoTimes(state), (reader: 639.0, end: null));
        expect(parseVodClocks(644, state), isNull);
        tracks.u.list.ref.num = 1; // only an advancing audio track remains
        expect(parseVideoTimes(state), isNull);
        final first = tracks.u.list.ref.values[0].u.list.ref.values;
        first[1].u.string = 'video'.toNativeUtf8(allocator: arena).cast();
        first[2].format = mp.mpv_format.MPV_FORMAT_NONE;
        tracks.u.list.ref.num = 2;
        expect(parseVodClocks(644, state), isNull); // no cross-track pair
        video[0].format = mp.mpv_format.MPV_FORMAT_DOUBLE;
        expect(parseVodClocks(644, state), (
          audio: 644.0,
          videoReader: 639.0,
          videoEnd: 639.208333,
        ));
      });
    },
  );
}
