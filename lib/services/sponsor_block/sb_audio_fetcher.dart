// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show ByteRange, CancelToken;
import 'package:PiliPlus/services/multi_thread/sidx.dart';
import 'package:PiliPlus/services/multi_thread_proxy.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:media_kit/ffi/src/allocation.dart';
import 'package:media_kit/ffi/src/utf8.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as generated;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/src/player/native/core/initializer.dart';
import 'package:path/path.dart' as path;

class SbAudioSlicePlan {
  final int index;
  final int byteStart;
  final int byteEnd;
  final double decodeStartSec;
  final double keepStartSec;
  final double keepEndSec;

  const SbAudioSlicePlan({
    required this.index,
    required this.byteStart,
    required this.byteEnd,
    required this.decodeStartSec,
    required this.keepStartSec,
    required this.keepEndSec,
  });
}

/// 音轨分片零浪费获取与 16kHz 单声道 PCM 解码器
/// - 开启多线程加速时：直接通过 [MultiThreadProxy.openAudioTap] 零拷贝复用播放器当前无损/高码率音轨的 MediaBuffer；
/// - 未开启多线程加速时：复用当前音轨 URL 的 `sidx` 索引按 60 秒窗口流式拉取字节范围；
/// - Android 优先走系统硬件 `MediaExtractor + MediaCodec` 通道，其他平台自动降级到 `libmpv` PCM 输出。
class SbAudioStreamFetcher {
  final AudioItem audioItem;
  final String resolvedAudioUrl;
  final CancelToken cancelToken;

  AudioSidecarTap? _tap;
  Uint8List? _initSegmentBytes;
  List<SidxSegment>? _sidxSegments;
  HttpClient? _directClient;

  SbAudioStreamFetcher({
    required this.audioItem,
    required this.resolvedAudioUrl,
    required this.cancelToken,
  });

  static const _androidChannel = MethodChannel(
    'com.example.piliplus/sb_audio_decoder',
  );

  Future<List<SbAudioSlicePlan>> preparePlans({
    double batchDurationSec = 60.0,
    int overlapFragments = 1,
  }) async {
    _tap = MultiThreadProxy.openAudioTap(resolvedAudioUrl);
    if (_tap != null && !_tap!.isDisposed) {
      await _tap!.ensureLoaded();
      _initSegmentBytes = _tap!.initSegmentBytes;
      _sidxSegments = _tap!.sidxSegments;
    }

    if (_initSegmentBytes == null || _sidxSegments == null) {
      await _probeDirectSidx();
    }

    final initBytes = _initSegmentBytes;
    final segments = _sidxSegments;
    if (initBytes == null || segments == null || segments.isEmpty) {
      return const [];
    }

    // 剥离 initBytes 中可能混入的 sidx，保留纯净的 ftyp + moov
    _initSegmentBytes = _extractCleanFtypMoov(initBytes) ?? initBytes;

    final plans = <SbAudioSlicePlan>[];
    int cursor = 0;
    int planIdx = 0;
    while (cursor < segments.length) {
      final coreStartIdx = cursor;
      final coreStartSec = segments[coreStartIdx].startTime;
      int coreEndIdx = coreStartIdx;
      while (coreEndIdx + 1 < segments.length &&
          segments[coreEndIdx].endTime - coreStartSec < batchDurationSec) {
        coreEndIdx++;
      }

      final padStartIdx = math.max(0, coreStartIdx - overlapFragments);
      final padEndIdx = math.min(
        segments.length - 1,
        coreEndIdx + overlapFragments,
      );

      final isLast = coreEndIdx == segments.length - 1;
      plans.add(
        SbAudioSlicePlan(
          index: planIdx++,
          byteStart: segments[padStartIdx].start,
          byteEnd: segments[padEndIdx].end,
          decodeStartSec: segments[padStartIdx].startTime,
          keepStartSec: coreStartIdx == 0 ? 0.0 : coreStartSec,
          keepEndSec: isLast
              ? segments[coreEndIdx].endTime + 5.0
              : segments[coreEndIdx].endTime,
        ),
      );
      cursor = coreEndIdx + 1;
    }
    return plans;
  }

  Future<void> _probeDirectSidx() async {
    final base = audioItem.segmentBase;
    final initRange = _parseDashRange(
      base?['initialization'] ?? base?['Initialization'],
    );
    final indexRange = _parseDashRange(
      base?['index_range'] ?? base?['indexRange'],
    );
    final directUrl = resolvedAudioUrl.startsWith('http://127.0.0.1:')
        ? (audioItem.playUrls.firstOrNull ?? '')
        : resolvedAudioUrl;
    if (directUrl.isEmpty) return;

    if (initRange != null && indexRange != null) {
      final initBytes = await _fetchDirectRange(
        directUrl,
        initRange.start,
        initRange.end,
      );
      final idxBytes = await _fetchDirectRange(
        directUrl,
        indexRange.start,
        indexRange.end,
      );
      final parsed = parseSidx(idxBytes, indexRange.start);
      if (parsed != null && parsed.isNotEmpty) {
        _initSegmentBytes = initBytes;
        _sidxSegments = parsed;
        return;
      }
    }

    // Fallback: probe first 64KB
    final probe = await _fetchDirectRange(directUrl, 0, 65535);
    final cleanInit = _extractCleanFtypMoov(probe);
    final sidxOffset = _findBoxOffset(probe, 'sidx');
    if (cleanInit != null && sidxOffset != null) {
      final sub = Uint8List.sublistView(probe, sidxOffset);
      final parsed = parseSidx(sub, sidxOffset);
      if (parsed != null && parsed.isNotEmpty) {
        _initSegmentBytes = cleanInit;
        _sidxSegments = parsed;
      }
    }
  }

  /// 获取单个 60s 窗口的 fMP4 字节并解码为 16kHz 单声道 16-bit PCM (Int16 little-endian 文件路径)
  Future<({String pcmPath, int numSamples, double decodeStartSec})?>
  fetchAndDecodeSliceToPcmFile(SbAudioSlicePlan plan, String sessionTag) async {
    cancelToken.throwIfCancelled();
    final initBytes = _initSegmentBytes;
    if (initBytes == null) return null;

    Uint8List mediaBytes;
    final tap = _tap;
    if (tap != null && !tap.isDisposed) {
      mediaBytes = await tap.readBytes(
        plan.byteStart,
        plan.byteEnd,
        cancelToken,
      );
    } else {
      final directUrl = resolvedAudioUrl.startsWith('http://127.0.0.1:')
          ? (audioItem.playUrls.firstOrNull ?? '')
          : resolvedAudioUrl;
      mediaBytes = await _fetchDirectRange(
        directUrl,
        plan.byteStart,
        plan.byteEnd,
      );
    }
    cancelToken.throwIfCancelled();
    if (mediaBytes.isEmpty) return null;

    // 读取首个 moof 的精确 tfdt 解码起始时间戳（消除 sidx 累积舍入误差）
    final timescale = _readMoovTimescale(initBytes);
    final exactMoofSec = _readFirstMoofTfdtSec(mediaBytes, timescale);
    final actualDecodeStart = exactMoofSec ?? plan.decodeStartSec;

    final workDir = Directory(path.join(tmpDirPath, 'sb_audio_work'));
    await workDir.create(recursive: true);
    final m4sFile = File(
      path.join(workDir.path, '${sessionTag}_${plan.index}.m4a'),
    );
    final pcmFile = File(
      path.join(workDir.path, '${sessionTag}_${plan.index}.pcm'),
    );

    try {
      final sink = m4sFile.openWrite();
      sink.add(initBytes);
      sink.add(mediaBytes);
      await sink.flush();
      await sink.close();

      int samples = 0;
      if (Platform.isAndroid) {
        final res = await _androidChannel.invokeMapMethod<String, dynamic>(
          'decodeTo16kMonoPcm',
          {
            'inputPath': m4sFile.path,
            'outputPath': pcmFile.path,
          },
        );
        samples = (res?['samples'] as int?) ?? 0;
      } else {
        samples = await _decodeViaLibmpvFallback(m4sFile.path, pcmFile.path);
      }

      if (samples <= 0 || !await pcmFile.exists()) {
        try {
          if (await pcmFile.exists()) await pcmFile.delete();
        } catch (_) {}
        return null;
      }
      return (
        pcmPath: pcmFile.path,
        numSamples: samples,
        decodeStartSec: actualDecodeStart,
      );
    } finally {
      try {
        if (await m4sFile.exists()) await m4sFile.delete();
      } catch (_) {}
    }
  }

  Future<int> _decodeViaLibmpvFallback(
    String inputPath,
    String outputPcmPath,
  ) async {
    final wavPath = '$outputPcmPath.wav';
    final mpv = NativePlayer.mpv;
    final completer = Completer<bool>();
    late Pointer<generated.mpv_handle> ctx;
    bool loaded = false;

    ctx = await Initializer.create(
      mpv,
      (event) {
        switch (event.ref.event_id) {
          case generated.mpv_event_id.MPV_EVENT_FILE_LOADED:
            loaded = true;
          case generated.mpv_event_id.MPV_EVENT_SHUTDOWN:
            if (!completer.isCompleted) completer.complete(loaded);
        }
      },
      options: {
        'idle': 'once',
        'vid': 'no',
        'sid': 'no',
        'ao': 'pcm',
        'ao-pcm-file': wavPath,
        'ao-pcm-waveheader': 'no',
        'audio-samplerate': '16000',
        'audio-channels': 'mono',
        'audio-format': 's16',
      },
    );

    final pointers = ['loadfile', inputPath]
        .map((e) => e.toNativeUtf8())
        .toList();
    final arr = calloc<Pointer<Uint8>>(pointers.length + 1);
    for (int i = 0; i < pointers.length; i++) {
      arr[i] = pointers[i];
    }
    mpv.mpv_command(ctx, arr);
    calloc.free(arr);
    pointers.forEach(calloc.free);

    try {
      await completer.future.timeout(const Duration(seconds: 20));
    } finally {
      Initializer.dispose(ctx);
      mpv.mpv_terminate_destroy(ctx);
    }

    final wf = File(wavPath);
    if (!await wf.exists()) return 0;
    final len = await wf.length();
    await wf.rename(outputPcmPath);
    return len ~/ 2;
  }

  Future<Uint8List> _fetchDirectRange(String url, int start, int end) async {
    final client = _directClient ??= (HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 20)
      ..autoUncompress = false);

    List<String> candidates = [
      url,
      ...audioItem.playUrls.where((u) => u != url),
    ];

    Object? lastErr;
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      cancelToken.throwIfCancelled();
      try {
        final req = await client.getUrl(Uri.parse(candidate));
        req.headers
          ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end')
          ..set(HttpHeaders.userAgentHeader, BrowserUa.pc)
          ..set(HttpHeaders.refererHeader, HttpString.baseUrl);
        void abort() => req.abort();
        cancelToken.add(abort);
        HttpClientResponse resp;
        try {
          resp = await req.close().timeout(const Duration(seconds: 10));
        } finally {
          cancelToken.remove(abort);
        }
        if (resp.statusCode != HttpStatus.partialContent &&
            resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          throw HttpException('HTTP ${resp.statusCode}');
        }
        final builder = BytesBuilder(copy: false);
        await for (final chunk in resp) {
          cancelToken.throwIfCancelled();
          builder.add(chunk);
        }
        return builder.takeBytes();
      } catch (e) {
        lastErr = e;
        if (cancelToken.isCancelled) rethrow;
        if (kDebugMode) debugPrint('SbAudioStreamFetcher direct fetch err: $e');
      }
    }
    throw lastErr ?? const HttpException('无法拉取音轨分片');
  }

  void dispose() {
    _directClient?.close(force: true);
    _directClient = null;
  }

  static ByteRange? _parseDashRange(Object? value) {
    if (value is! String) return null;
    final m = RegExp(r'^(\d+)-(\d+)$').firstMatch(value.trim());
    if (m == null) return null;
    final s = int.parse(m[1]!);
    final e = int.parse(m[2]!);
    return e >= s ? ByteRange(s, e) : null;
  }

  static int? _findBoxOffset(Uint8List bytes, String targetType) {
    final view = ByteData.sublistView(bytes);
    int offset = 0;
    while (offset + 8 <= bytes.length) {
      int size = view.getUint32(offset);
      final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
      int header = 8;
      if (size == 1) {
        if (offset + 16 > bytes.length) break;
        size = view.getUint64(offset + 8);
        header = 16;
      } else if (size == 0) {
        size = bytes.length - offset;
      }
      if (type == targetType) return offset;
      if (size < header || offset + size > bytes.length) break;
      offset += size;
    }
    return null;
  }

  static Uint8List? _extractCleanFtypMoov(Uint8List bytes) {
    final view = ByteData.sublistView(bytes);
    int offset = 0;
    Uint8List? ftyp;
    Uint8List? moov;
    while (offset + 8 <= bytes.length) {
      int size = view.getUint32(offset);
      final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
      int header = 8;
      if (size == 1) {
        if (offset + 16 > bytes.length) break;
        size = view.getUint64(offset + 8);
        header = 16;
      } else if (size == 0) {
        size = bytes.length - offset;
      }
      if (size < header || offset + size > bytes.length) break;
      if (type == 'ftyp') {
        ftyp = Uint8List.sublistView(bytes, offset, offset + size);
      } else if (type == 'moov') {
        moov = Uint8List.sublistView(bytes, offset, offset + size);
      }
      offset += size;
    }
    if (moov == null) return null;
    if (ftyp == null) return moov;
    final out = Uint8List(ftyp.length + moov.length);
    out.setRange(0, ftyp.length, ftyp);
    out.setRange(ftyp.length, out.length, moov);
    return out;
  }

  static int _readMoovTimescale(Uint8List initBytes) {
    final view = ByteData.sublistView(initBytes);
    int offset = 0;
    while (offset + 8 <= initBytes.length) {
      int size = view.getUint32(offset);
      final type = String.fromCharCodes(initBytes, offset + 4, offset + 8);
      if (size < 8 || offset + size > initBytes.length) break;
      if (type == 'moov') {
        final ts = _searchMdhdTimescale(initBytes, view, offset + 8, offset + size);
        if (ts != null && ts > 0) return ts;
      }
      offset += size;
    }
    return 48000;
  }

  static int? _searchMdhdTimescale(
    Uint8List bytes,
    ByteData view,
    int start,
    int end,
  ) {
    int off = start;
    while (off + 8 <= end) {
      final size = view.getUint32(off);
      if (size < 8 || off + size > end) break;
      final type = String.fromCharCodes(bytes, off + 4, off + 8);
      if (type == 'trak' || type == 'mdia') {
        final res = _searchMdhdTimescale(bytes, view, off + 8, off + size);
        if (res != null) return res;
      } else if (type == 'mdhd') {
        final base = off + 8;
        final ver = view.getUint8(base);
        if (ver == 1 && base + 24 <= off + size) {
          return view.getUint32(base + 20);
        } else if (ver == 0 && base + 16 <= off + size) {
          return view.getUint32(base + 12);
        }
      }
      off += size;
    }
    return null;
  }

  static double? _readFirstMoofTfdtSec(Uint8List mediaBytes, int timescale) {
    if (timescale <= 0) return null;
    final view = ByteData.sublistView(mediaBytes);
    int off = 0;
    while (off + 8 <= mediaBytes.length) {
      final size = view.getUint32(off);
      if (size < 8 || off + size > mediaBytes.length) break;
      final type = String.fromCharCodes(mediaBytes, off + 4, off + 8);
      if (type == 'moof') {
        int mOff = off + 8;
        final mEnd = off + size;
        while (mOff + 8 <= mEnd) {
          final tSize = view.getUint32(mOff);
          if (tSize < 8 || mOff + tSize > mEnd) break;
          final tType = String.fromCharCodes(mediaBytes, mOff + 4, mOff + 8);
          if (tType == 'traf') {
            int fOff = mOff + 8;
            final fEnd = mOff + tSize;
            while (fOff + 8 <= fEnd) {
              final cSize = view.getUint32(fOff);
              if (cSize < 8 || fOff + cSize > fEnd) break;
              final cType = String.fromCharCodes(
                mediaBytes,
                fOff + 4,
                fOff + 8,
              );
              if (cType == 'tfdt') {
                final base = fOff + 8;
                final ver = view.getUint8(base);
                if (ver == 1 && base + 12 <= fOff + cSize) {
                  return view.getUint64(base + 4) / timescale;
                } else if (ver == 0 && base + 8 <= fOff + cSize) {
                  return view.getUint32(base + 4) / timescale;
                }
              }
              fOff += cSize;
            }
          }
          mOff += tSize;
        }
        return null;
      }
      off += size;
    }
    return null;
  }
}
