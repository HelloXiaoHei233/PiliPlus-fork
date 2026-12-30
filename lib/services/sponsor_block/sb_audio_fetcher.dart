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
    show
        ByteRange,
        CancelToken,
        CancelledException,
        RangeDownloader,
        minChunkBytes;
import 'package:PiliPlus/services/multi_thread/sidx.dart';
import 'package:PiliPlus/services/multi_thread_proxy.dart';
import 'package:PiliPlus/services/sponsor_block/sb_audio_timeline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_native_deadline.dart';
import 'package:PiliPlus/services/sponsor_block/sb_scan_scheduler.dart';
import 'package:PiliPlus/services/sponsor_block/sb_cleanup.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:media_kit/ffi/src/allocation.dart';
import 'package:media_kit/ffi/src/utf8.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as generated;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/src/player/native/core/initializer.dart';
import 'package:path/path.dart' as path;

class SbAudioSlicePlan extends SbScanWindow {
  final int index;
  final int byteStart;
  final int byteEnd;
  final int coreByteOffsetInSlice;
  final int? nextCoreByteOffsetInSlice;
  final double decodeStartSec;
  // A later core may decode fragment zero again as left context.
  final bool startsAtTrackHead;
  final bool isFirst;
  final bool isLast;

  const SbAudioSlicePlan({
    required this.index,
    required this.byteStart,
    required this.byteEnd,
    required this.coreByteOffsetInSlice,
    required this.nextCoreByteOffsetInSlice,
    required this.decodeStartSec,
    required super.keepStartSec,
    required super.keepEndSec,
    required this.startsAtTrackHead,
    required this.isFirst,
    required this.isLast,
  });
}

class SbDecodedAudioSlice {
  final Uint8List pcmBytes;
  final int numSamples;
  final double decodeStartSec;
  final double keepStartSec;
  final double keepEndSec;

  const SbDecodedAudioSlice({
    required this.pcmBytes,
    required this.numSamples,
    required this.decodeStartSec,
    required this.keepStartSec,
    required this.keepEndSec,
  });
}

/// 音轨分片拉取与 16kHz 单声道 16-bit PCM 解码器
/// - 优先复用播放器的音轨缓冲，直连音轨则自行按范围读取。
/// - Android 全程纯内存 `MediaDataSource + MediaCodec` 硬解，零临时文件落盘。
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

  static final _deadline = SbNativeDeadline();
  static const _androidChannel = MethodChannel(
    'com.example.piliplus/sb_audio_decoder',
  );

  static Future<void> cancelNativeDecode() =>
      _androidChannel.invokeMethod<void>('cancelDecode');

  Future<List<SbAudioSlicePlan>> preparePlans({
    double? videoDurationSec,
    double batchDurationSec = 30.0,
    int overlapFragments = 1,
  }) async {
    _tap = MultiThreadProxy.openAudioTap(resolvedAudioUrl);
    if (_tap == null && resolvedAudioUrl.startsWith('http://127.0.0.1:')) {
      throw const CancelledException();
    }
    if (_tap != null && !_tap!.isDisposed) {
      try {
        await _tap!.ensureLoaded();
        _initSegmentBytes = _tap!.initSegmentBytes;
        _sidxSegments = _tap!.sidxSegments;
      } on CancelledException {
        if (cancelToken.isCancelled || _tap!.isSerial) rethrow;
        _tap = null;
      }
    }

    cancelToken.throwIfCancelled();
    if (_initSegmentBytes == null || _sidxSegments == null) {
      if (_tap?.isSerial == true) return const [];
      await _probeDirectSidx();
    }

    final initBytes = _initSegmentBytes;
    final segments = _sidxSegments;
    if (initBytes == null || segments == null || segments.isEmpty) {
      return const [];
    }

    _initSegmentBytes = _extractCleanFtypMoov(initBytes) ?? initBytes;

    return buildPlans(
      segments,
      videoDurationSec: videoDurationSec,
      batchDurationSec: batchDurationSec,
      overlapFragments: overlapFragments,
    );
  }

  static List<SbAudioSlicePlan> buildPlans(
    List<SidxSegment> segments, {
    double? videoDurationSec,
    double batchDurationSec = 30.0,
    int overlapFragments = 1,
  }) {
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

      // A tiny standalone tail can consist entirely of decoder padding.
      final end = segments[coreEndIdx].endTime;
      if (segments.last.endTime - end < 5 ||
          (videoDurationSec != null && end >= videoDurationSec)) {
        coreEndIdx = segments.length - 1;
      }
      final padStartIdx = math.max(0, coreStartIdx - overlapFragments);
      final padEndIdx = math.min(
        segments.length - 1,
        coreEndIdx + overlapFragments,
      );

      final isFirst = coreStartIdx == 0;
      final isLast = coreEndIdx == segments.length - 1;
      final byteStart = segments[padStartIdx].start;
      final coreOffset = segments[coreStartIdx].start - byteStart;
      final nextCoreOffset = (!isLast && padEndIdx >= coreEndIdx + 1)
          ? segments[coreEndIdx + 1].start - byteStart
          : null;

      plans.add(
        SbAudioSlicePlan(
          index: planIdx++,
          byteStart: byteStart,
          byteEnd: segments[padEndIdx].end,
          coreByteOffsetInSlice: coreOffset,
          nextCoreByteOffsetInSlice: nextCoreOffset,
          decodeStartSec: segments[padStartIdx].startTime,
          keepStartSec: coreStartSec,
          keepEndSec: segments[coreEndIdx].endTime,
          startsAtTrackHead: padStartIdx == 0,
          isFirst: isFirst,
          isLast: isLast,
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
    final directUrl = _resolveDirectUrl();
    if (directUrl.isEmpty) return;

    if (initRange != null && indexRange != null) {
      final initBytes = await _fetchDirectRange(
        directUrl,
        initRange.start,
        initRange.end,
        cancelToken,
      );
      final idxBytes = await _fetchDirectRange(
        directUrl,
        indexRange.start,
        indexRange.end,
        cancelToken,
      );
      final parsed = parseSidx(idxBytes, indexRange.start);
      if (parsed != null && parsed.isNotEmpty) {
        _initSegmentBytes = initBytes;
        _sidxSegments = parsed;
        return;
      }
    }

    final probe = await _fetchDirectRange(
      directUrl,
      0,
      minChunkBytes - 1,
      cancelToken,
      allowEof: true,
    );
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

  String _resolveDirectUrl() {
    if (!resolvedAudioUrl.startsWith('http://127.0.0.1:')) {
      return resolvedAudioUrl;
    }
    return audioItem.playUrls.firstOrNull ?? '';
  }

  /// 拉取单个 30s 窗口的 fMP4 字节并在内存中解码为 16kHz 单声道 S16LE PCM
  Future<SbDecodedAudioSlice?> fetchAndDecodeSlice(
    SbAudioSlicePlan plan,
    String sessionTag, {
    required CancelToken cancelToken,
    required void Function() onDecoding,
  }) async {
    cancelToken.throwIfCancelled();
    final initBytes = _initSegmentBytes;
    if (initBytes == null) return null;

    Uint8List? mediaBytes;
    final tap = _tap;
    if (tap != null && !tap.isDisposed) {
      try {
        mediaBytes = await tap.readBytes(
          plan.byteStart,
          plan.byteEnd,
          cancelToken,
        );
      } on CancelledException {
        if (cancelToken.isCancelled || _tap!.isSerial) rethrow;
        _tap = null;
      }
    }
    if (mediaBytes == null || mediaBytes.isEmpty) {
      if (tap?.isSerial == true) throw const CancelledException();
      final directUrl = _resolveDirectUrl();
      if (directUrl.isEmpty) return null;
      mediaBytes = await _fetchDirectRange(
        directUrl,
        plan.byteStart,
        plan.byteEnd,
        cancelToken,
      );
    }
    cancelToken.throwIfCancelled();
    if (mediaBytes.isEmpty) return null;

    final timescale = _readMoovTimescale(initBytes);
    final editOffset = SbAudioTimeline.editOffset(initBytes, timescale);
    double presentation(int offset, double expected, {bool first = false}) =>
        SbAudioTimeline.align(
          _readMoofTfdtSecAt(mediaBytes!, offset, timescale),
          expected,
          editOffset,
          first: first,
        );
    final actualDecodeStart = presentation(
      0,
      plan.decodeStartSec,
      first: plan.startsAtTrackHead,
    );
    final actualKeepStart = plan.isFirst
        ? plan.keepStartSec
        : presentation(plan.coreByteOffsetInSlice, plan.keepStartSec);
    final actualKeepEnd = plan.nextCoreByteOffsetInSlice == null
        ? plan.keepEndSec
        : presentation(plan.nextCoreByteOffsetInSlice!, plan.keepEndSec);

    onDecoding();
    Uint8List? pcmBytes;
    if (Platform.isAndroid) {
      final Map<String, dynamic>? response;
      try {
        response = await _deadline.run(
          '音频解码',
          (id) => _androidChannel.invokeMapMethod<String, dynamic>(
            'decodeBytesTo16kMonoPcm',
            {
              'requestId': id,
              'initBytes': initBytes,
              'mediaBytes': mediaBytes,
              'includeTiming': true,
            },
          ),
          timeout: const Duration(seconds: 30),
          cancel: (id) => _androidChannel.invokeMethod<void>('cancelDecode', {
            'requestId': id,
          }),
        );
      } on PlatformException catch (e) {
        if (e.code == 'DECODE_TIMEOUT') throw const SbNativeTimeout('音频解码');
        rethrow;
      }
      cancelToken.throwIfCancelled();
      if (response case {
        'pcm': Uint8List data,
        'runs': Int64List runs,
        'firstInputUs': int input,
      }) {
        final run = SbAudioTimeline.selectRun(
          samples: data.length ~/ 2,
          runs: runs,
          startsAtTrackHead: plan.startsAtTrackHead,
          firstInputUs: input,
          decodeStart: actualDecodeStart,
          editOffset: editOffset,
          coreStart: actualKeepStart,
          coreEnd: actualKeepEnd,
          first: plan.isFirst,
          last: plan.isLast,
        );
        return SbDecodedAudioSlice(
          pcmBytes: Uint8List.sublistView(
            data,
            run.firstSample * 2,
            run.endSample * 2,
          ),
          numSamples: run.endSample - run.firstSample,
          decodeStartSec: run.decodeStart,
          keepStartSec: run.keepStart,
          keepEndSec: run.keepEnd,
        );
      }
      throw const HttpException('无法确认解码音频连续性');
    } else {
      pcmBytes = await _decodeViaLibmpvFallback(
        initBytes,
        mediaBytes,
        '${sessionTag}_${plan.index}',
      );
    }

    if (pcmBytes == null || pcmBytes.length < 4) {
      return null;
    }
    return SbDecodedAudioSlice(
      pcmBytes: pcmBytes,
      numSamples: pcmBytes.length ~/ 2,
      decodeStartSec: actualDecodeStart,
      keepStartSec: actualKeepStart,
      keepEndSec: math.max(actualKeepStart, actualKeepEnd),
    );
  }

  Future<Uint8List?> _decodeViaLibmpvFallback(
    Uint8List initBytes,
    Uint8List mediaBytes,
    String tag,
  ) async {
    final workDir = Directory(path.join(tmpDirPath, 'sb_audio_work'));
    await workDir.create(recursive: true);
    final m4sFile = File(path.join(workDir.path, '$tag.m4a'));
    final wavFile = File(path.join(workDir.path, '$tag.pcm'));

    try {
      final sink = m4sFile.openWrite();
      sink.add(initBytes);
      sink.add(mediaBytes);
      await sink.flush();
      await sink.close();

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
          'ao-pcm-file': wavFile.path,
          'ao-pcm-waveheader': 'no',
          'audio-samplerate': '16000',
          'audio-channels': 'mono',
          'audio-format': 's16',
        },
      );

      final pointers = [
        'loadfile',
        m4sFile.path,
      ].map((e) => e.toNativeUtf8()).toList();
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

      if (!await wavFile.exists()) return null;
      return await wavFile.readAsBytes();
    } finally {
      await removeSbTemporary(m4sFile);
      await removeSbTemporary(wavFile);
    }
  }

  Future<Uint8List> _fetchDirectRange(
    String url,
    int start,
    int end,
    CancelToken cancelToken, {
    bool allowEof = false,
  }) async {
    final client = _directClient ??= (HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 20)
      ..autoUncompress = false);

    final candidates = <String>[
      url,
      ...audioItem.playUrls.where((u) => u != url),
    ];

    Object? lastErr;
    StackTrace? lastStack;
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      cancelToken.throwIfCancelled();
      // This client belongs only to the serial analysis loop, not playback.
      // Abort connection setup and stalled response bodies as well as headers.
      cancelToken.add(dispose);
      try {
        final req = await client.getUrl(Uri.parse(candidate));
        cancelToken.throwIfCancelled();
        req.headers
          ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end')
          ..set(HttpHeaders.userAgentHeader, BrowserUa.pc)
          ..set(HttpHeaders.refererHeader, HttpString.baseUrl);
        final resp = await req.close().timeout(const Duration(seconds: 12));
        final range = RangeDownloader.checkedRange(
          resp,
          start,
          end,
          allowEof: allowEof,
        );
        if (range == null) {
          await resp.listen(null).cancel();
          throw HttpException('音频分片范围不匹配：HTTP ${resp.statusCode}');
        }
        return await RangeDownloader.readBody(
          resp,
          range.$1,
          cancelToken,
          Stopwatch()..start(),
          (_) {},
        );
      } on Exception catch (e, stack) {
        cancelToken.throwIfCancelled();
        if (e is! IOException && e is! TimeoutException) rethrow;
        lastErr = e;
        lastStack = stack;
        if (kDebugMode) debugPrint('SbAudioStreamFetcher direct fetch err: $e');
      } finally {
        cancelToken.remove(dispose);
      }
    }
    if (lastErr != null) Error.throwWithStackTrace(lastErr, lastStack!);
    throw const HttpException('无法拉取音轨分片');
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

  static int? _readMoovTimescale(Uint8List initBytes) {
    final view = ByteData.sublistView(initBytes);
    int offset = 0;
    while (offset + 8 <= initBytes.length) {
      final size = view.getUint32(offset);
      final type = String.fromCharCodes(initBytes, offset + 4, offset + 8);
      if (size < 8 || offset + size > initBytes.length) break;
      if (type == 'moov') {
        final ts = _searchMdhdTimescale(
          initBytes,
          view,
          offset + 8,
          offset + size,
        );
        if (ts != null && ts > 0) return ts;
      }
      offset += size;
    }
    return null; // No mdhd clock: use the SIDX times already in the plan.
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

  static double? _readMoofTfdtSecAt(
    Uint8List mediaBytes,
    int startOffset,
    int? timescale,
  ) {
    if (timescale == null ||
        timescale <= 0 ||
        startOffset < 0 ||
        startOffset + 8 > mediaBytes.length) {
      return null;
    }
    final view = ByteData.sublistView(mediaBytes);
    int off = startOffset;
    // 允许跳过分段前可能伴随的 styp / sidx / free 等短 box
    int scannedBoxes = 0;
    while (off + 8 <= mediaBytes.length && scannedBoxes < 4) {
      scannedBoxes++;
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
