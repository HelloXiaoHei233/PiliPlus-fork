/// Network observations belong to one track, not the shared HTTP client.
/// Only host names enter the snapshots (never signed paths or proxy tokens).
class CdnActivity {
  final _clock = Stopwatch()..start();
  final _hosts = <String, _Host>{};
  int rescues = 0;
  int rescueWins = 0;
  String? lastWinner;

  int load(String host) {
    final h = _hosts[host];
    return h == null ? 0 : h.active + h.waiting;
  }

  void enqueue(String host) => (_hosts[host] ??= _Host()).waiting++;
  void dequeue(String host) => _hosts[host]!.waiting--;

  void start(String host, {required bool rescue}) {
    (_hosts[host] ??= _Host()).active++;
    if (rescue) rescues++;
  }

  void received(String host, int bytes) {
    final h = _hosts[host]!;
    final tick = _clock.elapsedMilliseconds ~/ 250;
    h.prune(tick);
    h.samples[tick] = (h.samples[tick] ?? 0) + bytes;
  }

  void finish(String host) => _hosts[host]!.active--;

  void won(String url, {bool rescue = false}) {
    lastWinner = Uri.parse(url).host;
    if (rescue) rescueWins++;
  }

  List<NodeStatus> snapshot() {
    final now = _clock.elapsedMilliseconds;
    final tick = now ~/ 250;
    final ms = now.clamp(1, 3000);
    final result = <NodeStatus>[];
    for (final entry in _hosts.entries) {
      final h = entry.value..prune(tick);
      if (h.active == 0 && h.samples.isEmpty) continue;
      final bytes = h.samples.values.fold<int>(0, (a, b) => a + b);
      result.add(NodeStatus(entry.key, h.active, bytes * 1000 / ms));
    }
    return result;
  }
}

class _Host {
  int active = 0;
  int waiting = 0;
  final samples = <int, int>{};

  void prune(int tick) {
    while (samples.isNotEmpty && samples.keys.first <= tick - 12) {
      samples.remove(samples.keys.first);
    }
  }
}

class NodeStatus {
  final String host;
  final int requests;
  final double bytesPerSecond;

  const NodeStatus(this.host, this.requests, this.bytesPerSecond);
}

class TrackStatus {
  final bool serial;
  final int concurrency;
  final double? aheadSeconds;
  final List<NodeStatus> nodes;
  final int rescues;
  final int rescueWins;
  final String? lastWinner;

  const TrackStatus({
    required this.serial,
    required this.concurrency,
    required this.aheadSeconds,
    required this.nodes,
    required this.rescues,
    required this.rescueWins,
    required this.lastWinner,
  });

  int get requests => nodes.fold<int>(0, (n, h) => n + h.requests);
  double get speed => nodes.fold<double>(0, (n, h) => n + h.bytesPerSecond);
}
