import 'dart:ffi';

import 'package:PiliPlus/plugin/pl_player/models/vod_stall.dart';
import 'package:ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mp;
import 'package:media_kit/media_kit.dart' show NativePlayer;

// Use the structured node. The string form of demuxer-cache-time merges the
// streams, and nested "/ts-per-stream/0/..." properties need not be available.
typedef VideoTimes = ({double? reader, double? end});

// Before playback, audio-pts can be absent while the video buffer is growing.
VideoTimes? readVideoTimes(NativePlayer player) =>
    _readCache(player, parseVideoTimes);

VodClocks? readVodClocks(NativePlayer player) {
  if (player.disposed || player.ctx == nullptr) return null;
  return using((arena) {
    final audio = arena<Double>();
    if (NativePlayer.mpv.mpv_get_property(
          player.ctx,
          'audio-pts'.toNativeUtf8(allocator: arena).cast(),
          mp.mpv_format.MPV_FORMAT_DOUBLE,
          audio.cast(),
        ) <
        0) {
      return null;
    }
    return _readCache(player, (state) => parseVodClocks(audio.value, state));
  });
}

T? _readCache<T>(NativePlayer player, T? Function(mp.mpv_node) parse) {
  if (player.disposed || player.ctx == nullptr) return null;
  final api = NativePlayer.mpv;
  return using((arena) {
    final state = arena<mp.mpv_node>();
    if (api.mpv_get_property(
          player.ctx,
          'demuxer-cache-state'.toNativeUtf8(allocator: arena).cast(),
          mp.mpv_format.MPV_FORMAT_NODE,
          state.cast(),
        ) <
        0) {
      return null;
    }
    try {
      return parse(state.ref);
    } finally {
      api.mpv_free_node_contents(state);
    }
  });
}

mp.mpv_node? _field(mp.mpv_node node, String name) {
  if (node.format != mp.mpv_format.MPV_FORMAT_NODE_MAP ||
      node.u.list == nullptr) {
    return null;
  }
  final map = node.u.list.ref;
  for (var i = 0; i < map.num; i++) {
    if (map.keys[i].cast<Utf8>().toDartString() == name) return map.values[i];
  }
  return null;
}

double? _time(mp.mpv_node? node) => switch (node?.format) {
  mp.mpv_format.MPV_FORMAT_DOUBLE => node!.u.double_,
  mp.mpv_format.MPV_FORMAT_INT64 => node!.u.int64.toDouble(),
  _ => null,
};

/// Extract scalar copies while the node is owned by the caller. Absence of
/// per-stream data on older players must not trigger a speculative reopen.
VodClocks? parseVodClocks(double audio, mp.mpv_node state) {
  final times = parseVideoTimes(state);
  final reader = times?.reader;
  final end = times?.end;
  if (reader == null || end == null) return null;
  return (audio: audio, videoReader: reader, videoEnd: end);
}

VideoTimes? parseVideoTimes(mp.mpv_node state) {
  final streams = _field(state, 'ts-per-stream');
  if (streams == null ||
      streams.format != mp.mpv_format.MPV_FORMAT_NODE_ARRAY ||
      streams.u.list == nullptr) {
    return null;
  }
  final list = streams.u.list.ref;
  VideoTimes? partial;
  for (var i = 0; i < list.num; i++) {
    final entry = list.values[i];
    final type = _field(entry, 'type');
    if (type == null ||
        type.format != mp.mpv_format.MPV_FORMAT_STRING ||
        type.u.string == nullptr ||
        type.u.string.cast<Utf8>().toDartString() != 'video') {
      continue;
    }
    final reader = _time(_field(entry, 'reader-pts'));
    final end = _time(_field(entry, 'cache-end'));
    // Never mix tracks. A partial entry can help startup, but must not
    // shadow a complete pair used by mid-playback stall detection.
    if (reader != null && end != null) return (reader: reader, end: end);
    if (reader != null || end != null) partial ??= (reader: reader, end: end);
  }
  return partial;
}
