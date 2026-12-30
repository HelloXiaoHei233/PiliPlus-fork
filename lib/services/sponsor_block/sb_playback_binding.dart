import 'dart:async';

/// One media binding owns both the buffer wait and the resulting subscription.
/// Closing the buffer without a first value is an ordinary cancellation.
final class SbPlaybackBinding {
  StreamSubscription<Duration>? _listener;
  StreamSubscription<Duration>? get listener => _listener;
  StreamSubscription<bool>? _play;
  int _generation = 0;
  int get generation => _generation;

  void bind({
    required Stream<Duration> buffer,
    required Stream<Duration> position,
    required bool buffered,
    required bool Function() current,
    required void Function(Duration) onPosition,
  }) {
    _listener?.cancel();
    _listener = null;
    final generation = ++_generation;
    bool valid() => generation == _generation && current();
    void listen() {
      if (!valid()) {
        if (generation == _generation) _listener = null;
        return;
      }
      _listener = position.listen(
        (value) {
          if (valid()) onPosition(value);
        },
        onDone: () {
          if (generation == _generation) _listener = null;
        },
      );
    }

    if (buffered) {
      listen();
    } else {
      bool received = false;
      _listener = buffer
          .take(1)
          .listen(
            (_) {
              received = true;
              listen();
            },
            onDone: () {
              if (!received && generation == _generation) _listener = null;
            },
          );
    }
  }

  void whenPlaying(Stream<bool> stream, void Function() action) {
    _play?.cancel();
    _play = stream.where((value) => value).take(1).listen((_) => action());
  }

  void cancel() {
    _generation++;
    _listener?.cancel();
    _listener = null;
    _play?.cancel();
    _play = null;
  }
}
