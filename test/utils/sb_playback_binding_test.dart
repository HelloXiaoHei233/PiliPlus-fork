import 'dart:async';

import 'package:PiliPlus/services/sponsor_block/sb_playback_binding.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late StreamController<Duration> buffer, positions;
  late StreamController<bool> playing;
  late SbPlaybackBinding binding;
  late List<int> seen;
  late bool current;

  setUp(() {
    buffer = StreamController.broadcast(sync: true);
    positions = StreamController.broadcast(sync: true);
    playing = StreamController.broadcast(sync: true);
    binding = SbPlaybackBinding();
    current = true;
    seen = [];
  });

  tearDown(() async {
    binding.cancel();
    await buffer.close();
    await positions.close();
    await playing.close();
  });

  void bind({bool buffered = false}) => binding.bind(
    buffer: buffer.stream,
    position: positions.stream,
    buffered: buffered,
    current: () => current,
    onPosition: (p) => seen.add(p.inSeconds),
  );

  test(
    'empty buffer closing during initSkip does not throw or subscribe',
    () async {
      bind();
      await buffer.close();
      expect(binding.listener, isNull);
      expect(positions.hasListener, isFalse);
    },
  );

  test(
    'cover cancels pending buffer and play; a late event cannot revive them',
    () {
      bind();
      binding
        ..whenPlaying(playing.stream, () => fail('stale skip'))
        ..cancel();
      expect(playing.hasListener || buffer.hasListener, isFalse);
      playing.add(true);
      buffer.add(Duration.zero);
      positions.add(Duration.zero);
      expect(seen, isEmpty);
      bind(buffered: true);
      positions.add(const Duration(seconds: 5));
      expect(seen, [5]);
    },
  );

  test('reuse binds once and ignores the previous owner', () async {
    bind();
    bind();
    buffer.add(const Duration(seconds: 1));
    positions.add(const Duration(seconds: 2));
    current = false;
    positions.add(const Duration(seconds: 3));
    expect(seen, [2]);
    await positions.close();
    expect(binding.listener, isNull);
  });

  test('owner lost before first buffer does not leave a stale binding', () {
    bind();
    current = false;
    buffer.add(Duration.zero);
    expect(binding.listener, isNull);
    expect(positions.hasListener, isFalse);
    current = true;
    bind(buffered: true);
    positions.add(const Duration(seconds: 8));
    expect(seen, [8]);
  });
}
