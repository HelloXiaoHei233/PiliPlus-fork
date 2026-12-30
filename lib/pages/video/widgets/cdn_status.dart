import 'dart:async';

import 'package:PiliPlus/services/multi_thread/activity.dart';
import 'package:material_ui/material_ui.dart';

typedef PlaybackTraffic = ({
  TrackStatus? video,
  TrackStatus? audio,
  bool hasVideo,
  bool hasAudio,
  bool stale,
});

/// Only observe the current source. Opening this tile never probes a CDN.
class CdnStatus extends StatefulWidget {
  const CdnStatus({super.key, required this.read});

  final PlaybackTraffic Function() read;

  @override
  State<CdnStatus> createState() => _CdnStatusState();
}

class _CdnStatusState extends State<CdnStatus> with WidgetsBindingObserver {
  Timer? _timer;
  bool _expanded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen(WidgetsBinding.instance.lifecycleState);
  }

  void _listen(AppLifecycleState? state) {
    _timer?.cancel();
    if (state == null || state == AppLifecycleState.resumed) {
      _timer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => setState(() {}),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _listen(state);
    if (state == AppLifecycleState.resumed) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  static String _rate(double speed) => speed >= 1e6
      ? '${(speed / 1e6).toStringAsFixed(1)} MB/s'
      : '${(speed / 1000).round()} KB/s';

  static String _track(TrackStatus? t) {
    if (t == null) return '直连';
    final ahead = t.aheadSeconds;
    return [
      t.serial ? '单路共享' : '${t.requests} 路',
      if (t.speed > 0) _rate(t.speed),
      if (ahead != null) '预读 ${ahead.round()} 秒',
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.read();
    final tracks = [s.video, s.audio].whereType<TrackStatus>().toList();
    const title = Text('多线程加速');
    if (s.stale || tracks.isEmpty) {
      return ListTile(
        dense: true,
        title: title,
        subtitle: Text(s.stale ? '当前源已失效' : '当前源直连'),
      );
    }
    final parallel = tracks.where((t) => !t.serial).firstOrNull;
    final active = tracks.fold<int>(0, (n, t) => n + t.requests);
    final speed = tracks.fold<double>(0, (n, t) => n + t.speed);
    final nodes = <String, NodeStatus>{};
    for (final n in tracks.expand((t) => t.nodes)) {
      final prior = nodes[n.host];
      nodes[n.host] = NodeStatus(
        n.host,
        n.requests + (prior?.requests ?? 0),
        n.bytesPerSecond + (prior?.bytesPerSecond ?? 0),
      );
    }
    final count = nodes.values.where((n) => n.requests > 0).length;
    final rescues = tracks.fold<int>(0, (n, t) => n + t.rescues);
    final wins = tracks.fold<int>(0, (n, t) => n + t.rescueWins);
    final summary = parallel == null
        ? '未启用多线程 · 音频单路共享'
        : active == 0
        ? '空闲 · 当前源 ${parallel.concurrency} 线程'
        : '${speed > 0 ? _rate(speed) : '等待数据'} · $active 个请求 · $count 个节点';
    final colors = ColorScheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          dense: true,
          title: title,
          subtitle: Text(summary),
          trailing: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
          onTap: () => setState(() => _expanded = !_expanded),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
            child: DefaultTextStyle(
              style: Theme.of(context).textTheme.bodySmall!.copyWith(
                color: colors.onSurfaceVariant,
                height: 1.55,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (parallel != null)
                    Text('当前源配置  ${parallel.concurrency} 线程'),
                  if (s.hasVideo) Text('视频  ${_track(s.video)}'),
                  if (s.hasAudio) Text('音频  ${_track(s.audio)}'),
                  const SizedBox(height: 8),
                  Text('CDN 节点', style: TextStyle(color: colors.primary)),
                  for (final n in nodes.values)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        '${n.host}\n${n.requests == 0 ? '最近' : '${n.requests} 个请求'} · ${_rate(n.bytesPerSecond)}',
                      ),
                    ),
                  if (nodes.isEmpty)
                    for (final t in tracks)
                      Text(
                        '${t == s.audio ? '音频' : '视频'}  ${t.lastWinner ?? '暂无记录'}',
                      ),
                  if (rescues > 0) Text('备用请求 $rescues 次 · 先完成 $wins 次'),
                  const SizedBox(height: 6),
                  const Text('近 3 秒接收速率，含共享音轨流量'),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
