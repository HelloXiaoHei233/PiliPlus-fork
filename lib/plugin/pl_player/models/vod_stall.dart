/// Independent demux timestamps, in seconds. Neither the global playback
/// clock nor an unchanged frame on screen is evidence of a broken video track.
typedef VodClocks = ({
  double audio,
  double videoReader,
  double videoEnd,
});

enum StallAction { reopen, manual }

/// Runs only on post-open position events. No timer and no native polling on
/// a healthy player. The failure may be reported well before the cache drains.
final class VodStall {
  int _source = -1;
  bool _suspect = false;
  bool _reopened = false;
  Duration? _lastRead;
  Duration? _since;
  double? _initialEnd;
  int _missing = 0;
  VodClocks? _first;
  double? _previousAudio;
  int? _delivery;

  void open(int source, {required bool automatic}) {
    _source = source;
    _suspect = false;
    if (!automatic) _reopened = false;
    interrupt();
  }

  // A pause or seek interrupts observation but doesn't repair a truncated file.
  void interrupt() {
    _since = null;
    _initialEnd = null;
    _missing = 0;
    _first = null;
    _previousAudio = null;
    _lastRead = null;
  }

  bool signal(int source, String message) {
    if (_source != source || _suspect) return false;
    if (message.startsWith('http: Stream ends prematurely') ||
        message.startsWith(
          'http: Error reading HTTP response: Connection timed out',
        ) ||
        message.startsWith('tcp: ffurl_read returned') ||
        message.startsWith('Seek failed (to ') ||
        message.contains('Invalid OBU length:') ||
        message.contains('Failed to parse temporal unit')) {
      _suspect = true;
      return true;
    }
    return false;
  }

  bool get suspect => _suspect;

  void deliveryFailed(int source) {
    if (source == _source) _suspect = true;
  }

  // The delayed read-error retry and a confirmed stall share one allowance.
  StallAction recovery() {
    _suspect = false;
    interrupt();
    if (_reopened) return StallAction.manual;
    _reopened = true;
    return StallAction.reopen;
  }

  StallAction? observe({
    required int source,
    required Duration now,
    required Duration position,
    required Duration duration,
    required bool eligible,
    required int delivered,
    required VodClocks? Function() read,
  }) {
    if (source != _source || !_suspect) return null;
    if (!eligible ||
        position <= Duration.zero ||
        duration - position <= const Duration(seconds: 5)) {
      interrupt();
      return null;
    }
    final last = _lastRead;
    if (last != null) {
      final gap = now - last;
      if (gap < const Duration(milliseconds: 750)) return null;
      if (gap > const Duration(seconds: 2)) interrupt();
    }
    _lastRead = now;
    final clocks = read();
    if (clocks == null ||
        !clocks.audio.isFinite ||
        !clocks.videoReader.isFinite ||
        !clocks.videoEnd.isFinite ||
        clocks.videoReader <= 0) {
      _first = null;
      if (++_missing >= 4) _suspect = false;
      return null;
    }
    _missing = 0;
    _initialEnd ??= clocks.videoEnd;
    // Readahead caught up without our help. Stop reading native properties.
    if (clocks.videoEnd > _initialEnd! + 1 &&
        clocks.videoEnd > clocks.audio + 2) {
      _suspect = false;
      interrupt();
      return null;
    }
    if ((clocks.audio - position.inMilliseconds / 1000).abs() > 1.5 ||
        (clocks.videoEnd - clocks.videoReader).abs() > 0.25 ||
        clocks.audio - clocks.videoEnd < 1.5) {
      _first = null;
      return null;
    }

    final first = _first;
    if (first == null ||
        delivered != _delivery ||
        clocks.audio <= _previousAudio! ||
        clocks.videoReader != first.videoReader ||
        clocks.videoEnd != first.videoEnd) {
      _first = clocks;
      _since = now;
      _delivery = delivered;
    }
    _previousAudio = clocks.audio;
    if (now - _since! < const Duration(seconds: 3) ||
        clocks.audio - _first!.audio < 1.5) {
      return null;
    }
    return recovery();
  }
}
