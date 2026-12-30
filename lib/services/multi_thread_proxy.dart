import 'dart:async';
import 'dart:convert' show base64Url;
import 'dart:io';
import 'dart:math' show Random, max, min;
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/multi_thread/activity.dart';
import 'package:PiliPlus/services/multi_thread/cdn_resolver.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart';
import 'package:PiliPlus/services/multi_thread/sidx.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;

/// 多线程加速
///
/// 在本地起一个 HTTP 服务，播放器请求本地地址。服务端解析 DASH 分段索引，
/// 按分段把字节范围切成子块，从多个 CDN 节点并发下载，校验后按序放入缓冲，
/// 并在播放器读取位置之前预读「缓冲时长」的内容；播放器从缓冲中读取。
abstract final class MultiThreadProxy {
  static bool get enable => Pref.enableMultiThread;
  static int get threads => Pref.multiThreadCount;

  static const _maxEntries = 16;
  static const _lingerTimeout = Duration(seconds: 30);
  static const _fallbackVideoRange = 2 * 1024 * 1024;
  static const _fallbackAudioRange = 256 * 1024;
  static const _keepBehindSeconds = 30;
  static const _maxVideoBufferBytes = 96 * 1024 * 1024;
  static const _maxAudioBufferBytes = 24 * 1024 * 1024;

  static HttpServer? _server;
  static Future<void>? _starting;
  static bool get shareAudio =>
      Platform.isAndroid && Pref.enableSponsorBlock && !Pref.sbDatabaseOnly;
  static bool get isRunning => _server != null;
  static final _entries = <String, _Track>{};
  static final _random = Random.secure();
  static final _semaphore = PrioritySemaphore(threads);
  static final _downloader = RangeDownloader(_semaphore);
  static final _bans = CdnBanList();

  static Future<void> start() => _starting ??= _bind();

  static Future<void> stop() async {
    await _starting;
    cancelAll();
    _entries.clear();
    final server = _server;
    _server = null;
    _starting = null;
    await server?.close(force: true);
  }

  static Future<void> _bind() async {
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen(_onRequest);
      if (kDebugMode) {
        debugPrint('MultiThreadProxy listening on ${server.port}');
      }
    } on SocketException catch (e, stack) {
      _starting = null;
      logger.w('本地音轨代理不可用，改用直连', error: e, stackTrace: stack);
    }
  }

  /// 取消所有下载、释放缓冲并作废已发出的地址（切换/退出视频时调用）
  static void cancelAll({String? keepAudio}) {
    final retained = openAudioTap(keepAudio)?._track;
    for (final track in _entries.values) {
      if (track != retained) track.dispose();
    }
    _bans.reset();
  }

  /// 旧路由晚于新视频销毁时，只释放自己仍持有的地址。
  static void release(String? url) {
    _trackFor(url)?.dispose();
  }

  static _Track? _trackFor(String? url, {bool includeReleased = false}) {
    final server = _server;
    if (server == null || url == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host != server.address.address ||
        uri.port != server.port ||
        uri.pathSegments.length != 1) {
      return null;
    }
    final track = _entries[uri.pathSegments.single];
    return track == null || (!includeReleased && track.disposed) ? null : track;
  }

  static TrackStatus? status(String? url) => _trackFor(url)?.status;

  /// A passive counter shared with the owning player. No links or headers.
  static TrackDelivery? delivery(String? url) => _trackFor(url)?.delivery;

  static bool invalidated(String? url) {
    final server = _server;
    return server != null &&
        url != null &&
        url.startsWith('http://${server.address.address}:${server.port}/') &&
        _trackFor(url) == null;
  }

  // A loopback URL hides the original media expiry from the player.
  static bool expired(String? url) {
    if (url == null || url.isEmpty) return false;
    final original = _trackFor(url)?.selected ?? url;
    final uri = Uri.tryParse(original);
    if (uri == null || !uri.hasAuthority) return false;
    final query = uri.queryParameters;
    final deadline = int.tryParse(
      query['deadline'] ??
          RegExp(r'(?:^|~)exp=(\d+)')
              .firstMatch(query['hdnts'] ?? '')
              ?.group(1) ??
          '',
    );
    return deadline != null &&
        deadline > 0 &&
        DateTime.now().millisecondsSinceEpoch ~/ 1000 >= deadline;
  }

  static bool usableAudio(String? url) =>
      url != null &&
      url.trim().isNotEmpty &&
      !invalidated(url) &&
      !expired(url);

  /// 返回本地代理地址；未开启或服务未就绪时原样返回 [url]
  static String wrap(
    String url,
    BaseItem item, {
    bool isAudio = false,
    bool forAnalysis = false,
    String? previousAudioUrl,
  }) {
    final server = _server;
    if (server == null) return url;
    final parallel = enable;
    final originalsOnly = isAudio && VideoUtils.disableAudioCDN;
    final overseas = isOverseasService(VideoUtils.cdnService);
    final count = parallel ? threads : 1;
    if (isAudio) {
      final previous = openAudioTap(previousAudioUrl)?._track;
      final needed = parallel || (forAnalysis && shareAudio);
      if (previous != null &&
          needed &&
          previous.serial == !parallel &&
          previous.concurrency == count &&
          identical(previous.item, item) &&
          previous.resolver.originalsOnly == originalsOnly &&
          previous.resolver.overseas == overseas &&
          previous.selected == url &&
          !expired(previousAudioUrl)) {
        return previousAudioUrl!;
      }
      previous?.dispose();
      if (!needed) return url;
    } else {
      if (!parallel) return url;
      cancelAll(keepAudio: previousAudioUrl);
    }
    if (parallel) _semaphore.limit = count;
    return _register(
      server, url, item,
      isAudio: isAudio,
      concurrency: count,
      serial: !parallel,
      originalsOnly: originalsOnly,
      overseas: overseas,
    );
  }

  // An explicit single-track edit must not send the *other* track's retired
  // token back to mpv. Issue a fresh token without cancelling unrelated tracks.
  static String reissueForEdit(String url) {
    final track = _trackFor(url, includeReleased: true);
    if (track == null || !track.disposed) return url;
    return _register(
      _server!, track.selected, track.item,
      isAudio: track.isAudio,
      concurrency: track.concurrency,
      serial: track.serial,
      originalsOnly: track.resolver.originalsOnly,
      overseas: track.resolver.overseas,
    );
  }

  static String _register(
    HttpServer server, String url, BaseItem item, {
    required bool isAudio,
    required int concurrency,
    required bool serial,
    required bool originalsOnly,
    required bool overseas,
  }) {
    final resolver = CdnResolver(
      selected: url,
      originalsOnly: originalsOnly,
      playUrls: item.playUrls,
      bans: _bans,
      overseas: overseas,
    );
    final token = base64Url.encode(
      List.generate(16, (_) => _random.nextInt(256)),
    );
    _entries[token] = _Track(item, resolver, isAudio, concurrency, serial, url)
      ..preload();
    while (_entries.length > _maxEntries) {
      final key = _entries.keys.firstWhere(
        (k) => _entries[k]!.disposed,
        orElse: () => _entries.keys.first,
      );
      _entries.remove(key)?.dispose();
    }
    return 'http://${server.address.address}:${server.port}/$token';
  }

  static Future<void> _onRequest(HttpRequest request) async {
    final response = request.response;
    try {
      final track = _entries[request.uri.path.substring(1)];
      if (track == null) {
        response.statusCode = HttpStatus.notFound;
      } else if (track.disposed) {
        // 已作废地址：保持连接直到播放器关闭
        _linger(await response.detachSocket(writeHeaders: false));
        return;
      } else if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
      } else {
        await _serve(request, track);
        return;
      }
      await response.close();
    } catch (e) {
      if (kDebugMode) debugPrint('MultiThreadProxy error: $e');
      response.statusCode = HttpStatus.badGateway;
      await response.close();
    }
  }

  /// 通过当前代理地址获取同轨旁路句柄。
  static AudioSidecarTap? openAudioTap(String? maybeProxyUrl) {
    final track = _trackFor(maybeProxyUrl);
    if (track == null || !track.isAudio) return null;
    return AudioSidecarTap._(track);
  }

  static Future<void> _serve(HttpRequest request, _Track track) async {
    final response = request.response;
    final isSidecar = request.uri.queryParameters['sidecar'] == '1';
    int start = 0;
    int? reqEnd;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rangeHeader);
      if (match == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await response.close();
        return;
      }
      start = int.parse(match[1]!);
      if (match[2]!.isNotEmpty) reqEnd = int.parse(match[2]!);
    }

    final coverage = track.delivery._coverage;
    final int total;
    try {
      total = await track.load();
      if (track.disposed) throw const CancelledException();
    } on CancelledException {
      _linger(await response.detachSocket(writeHeaders: false));
      return;
    } catch (e) {
      if (kDebugMode) debugPrint('MultiThreadProxy load error: $e');
      response.statusCode = HttpStatus.badGateway;
      await response.close();
      return;
    }
    final end = reqEnd == null ? total - 1 : min(reqEnd, total - 1);
    if (start > end) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await response.close();
      return;
    }

    response
      ..statusCode = HttpStatus.partialContent
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total')
      ..headers.set(
        HttpHeaders.contentTypeHeader,
        track.item.mimeType ?? 'application/octet-stream',
      )
      ..persistentConnection = false
      ..contentLength = end - start + 1;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    // Only a valid GET may replace the current player. HEAD is observational.
    final reader = CancelToken();
    if (isSidecar) {
      track.sidecarReaders.add(reader);
    } else {
      track.reader?.cancel();
      track.reader = reader;
    }

    // 接管 socket，读端关闭即视为播放器断开
    final socket = await response.detachSocket();
    var closedByPeer = false;
    Timer? linger;
    void disconnected() {
      closedByPeer = true;
      reader.cancel();
      linger?.cancel();
      socket.destroy();
    }

    socket.listen(
      (_) {},
      onDone: disconnected,
      onError: (_) => disconnected(),
      cancelOnError: true,
    );
    Object? error;
    try {
      reader.throwIfCancelled();
      if (isSidecar) {
        final slice = await track.readSidecarBytes(start, end, reader);
        socket.add(slice);
        await Future.any<void>([socket.flush(), reader.whenCancelled]);
      } else {
        track.seek(start, end);
        var position = start;
        while (position <= end) {
          reader.throwIfCancelled();
          final data = track.buffer.read(position, end - position + 1);
          if (data == null) {
            await track.waitForData(reader);
            continue;
          }
          socket.add(data);
          await Future.any<void>([socket.flush(), reader.whenCancelled]);
          reader.throwIfCancelled();
          position += data.length;
          track.advance(position, coverage);
        }
      }
      await socket.close();
    } catch (e) {
      error = e;
      if (!isSidecar && !reader.isCancelled && e is! CancelledException) {
        track.delivery._failures++;
      }
      if (kDebugMode && e is! CancelledException) {
        debugPrint('MultiThreadProxy serve error: $e');
      }
    } finally {
      reader.cancel();
      track.sidecarReaders.remove(reader);
      if (!isSidecar && track.reader == reader) track.reader = null;
      // close() half-closes the sender. An immediate destroy() can discard
      // the tail while a slow client is still draining the response.
      if (!closedByPeer && (error == null || error is CancelledException)) {
        linger = Timer(_lingerTimeout, socket.destroy);
      } else {
        socket.destroy();
      }
    }
  }

  /// 保持连接直到播放器关闭或超时
  static void _linger(Socket socket) {
    socket.listen(
      (_) {},
      onDone: socket.destroy,
      onError: (_) => socket.destroy(),
      cancelOnError: true,
    );
    Future.delayed(_lingerTimeout, socket.destroy);
  }
}

/// 音频轨旁路只读句柄：供端侧 AI 共享音轨初始化段、sidx 索引与已缓冲字节
class AudioSidecarTap {
  final _Track _track;
  AudioSidecarTap._(this._track);

  bool get isDisposed => _track.disposed;
  bool get isSerial => _track.serial;

  Future<int> ensureLoaded() => _track.load();

  Uint8List? get initSegmentBytes => _track.initBytes;

  List<SidxSegment>? get sidxSegments => _track.sidxSegments;

  Future<Uint8List> readBytes(
    int start,
    int end,
    CancelToken cancel,
  ) => _track.readSidecarBytes(start, end, cancel);
}

class _Range extends ByteRange {
  final double startTime;
  final double endTime;

  const _Range(super.start, super.end, this.startTime, this.endTime);

  double get duration => endTime - startTime;
}

/// Counts bytes flushed to a player GET, not speculative downloads or AI reads.
final class TrackDelivery {
  int _bytes = 0;
  int _failures = 0;
  int _repairs = 0;
  final _age = Stopwatch();

  // A retry can reuse this URL. Snapshot the window when a GET arrives so
  // late flushes from an older open never count towards the new deadline.
  List<(int, int)>? _coverage;
  int _unique = 0;
  int get startupBytes => _unique;

  void beginOpen() {
    _coverage = [];
    _unique = 0;
  }

  void finishOpen() => _coverage = null;

  // Merge half-open intervals. mpv may probe the tail and return to the
  // beginning, so neither a byte sum nor the largest file offset is enough.
  void _flushed(List<(int, int)>? window, int from, int to) {
    _bytes += to - from;
    _age
      ..reset()
      ..start();
    if (window == null || !identical(window, _coverage)) return;
    for (var i = window.length - 1; i >= 0; i--) {
      final (a, b) = window[i];
      if (b < from || a > to) continue;
      if (a <= from && b >= to) return;
      window.removeAt(i);
      _unique -= b - a;
      from = min(from, a);
      to = max(to, b);
    }
    // Bound work even if a client keeps requesting disjoint probes.
    if (window.length >= 64) return;
    window.add((from, to));
    _unique += to - from;
  }

  int get bytes => _bytes;
  int get failures => _failures;
  int get repairs => _repairs;
  int? get idleMs => _age.isRunning ? _age.elapsedMilliseconds : null;
}

/// 一路媒体流：分段索引、缓冲、预读调度
class _Track {
  final BaseItem item;
  final CdnResolver resolver;
  final bool isAudio;
  final int concurrency;
  final bool serial;
  final buffer = MediaBuffer();
  final delivery = TrackDelivery();

  CancelToken? reader;
  final sidecarReaders = <CancelToken>{};
  bool disposed = false;

  Uint8List? initBytes;
  List<SidxSegment>? sidxSegments;

  final _session = CancelToken();
  Future<int>? _loading;
  int _total = 0;
  List<_Range> _ranges = const [];
  int _cursor = 0;
  int _resumeFrom = 0;

  int _generation = 0;
  CancelToken _fill = CancelToken();
  final _prefetches = <int, Future<void>>{};
  // Only the sidecar waits for playback. Playback never waits on analysis.
  final _playerGaps = <int, ({int end, Future<void> ready})>{};
  int _nextIndex = 0;
  int _startupIndex = 0;
  bool _started = false;
  bool _startupComplete = false;
  bool _filling = false;
  Object? _error;
  final _waiters = <Completer<void>>[];

  final String selected;
  int _readerEnd = 0;

  _Track(
    this.item,
    this.resolver,
    this.isAudio,
    this.concurrency,
    this.serial,
    this.selected,
  );

  TrackStatus get status {
    final activity = resolver.activity;
    final timed = _ranges.isNotEmpty && _ranges.last.endTime > 0;
    return TrackStatus(
      serial: serial,
      concurrency: concurrency,
      aheadSeconds: timed
          ? max(
              0.0,
              _secondsAt(buffer.bufferedEnd(_cursor) + 1) - _secondsAt(_cursor),
            )
          : null,
      nodes: activity.snapshot(),
      rescues: activity.rescues,
      rescueWins: activity.rescueWins,
      lastWinner: activity.lastWinner,
    );
  }

  int get _bandwidth => max(0, item.bandWidth ?? 0);

  /// 提前取回初始化段与分段索引
  void preload() => load().ignore();

  /// 下载初始化段与分段索引，返回文件总长度；失败后下次调用重试
  Future<int> load() => _loading ??= _load().then(
    (v) => v,
    onError: (Object e) {
      _loading = null;
      throw e;
    },
  );

  Future<int> _load() async {
    final base = item.segmentBase;
    final init = _parseRange(
      base?['initialization'] ?? base?['Initialization'],
    );
    final index = _parseRange(base?['index_range'] ?? base?['indexRange']);
    if (serial) {
      // 相邻的初始化段和索引合并读取，不参与多 CDN 起播探测。
      final end = index == null ? minChunkBytes - 1 : max(index.end, init?.end ?? 0);
      final head = await _downloader.downloadSerial(ByteRange(0, end), resolver, _session,
          allowEof: index == null);
      _session.throwIfCancelled();
      final total = head.total;
      if (total == null) throw const HttpException('CDN 未返回文件长度');
      buffer.add(0, head.bytes);
      final segments = index == null
          ? parseSidx(head.bytes, 0)
          : parseSidx(Uint8List.sublistView(head.bytes, index.start), index.start);
      if (segments != null) {
        initBytes = head.bytes;
        sidxSegments = segments;
      }
      _ranges = segments == null ? _buildFixedRanges(total) : _buildRanges(segments, total);
      _total = total;
      return total;
    }
    if (init != null && index != null) {
      final results = await Future.wait([
        _downloader.downloadStartupRange(init, resolver, _playUrls, _session),
        _downloader.downloadStartupRange(index, resolver, _playUrls, _session),
      ], eagerError: true);
      _session.throwIfCancelled();
      final segments = parseSidx(results[1].bytes!, index.start);
      final total = RangeDownloader.checkTotal(results[0].total, results[1].total);
      if (segments != null && total != null) {
        initBytes = results[0].bytes!;
        sidxSegments = segments;
        buffer
          ..add(init.start, results[0].bytes!)
          ..add(index.start, results[1].bytes!);
        _ranges = _buildRanges(segments, total);
        _total = total;
        _notify();
        return total;
      }
    }
    // 无分段索引时按固定大小分段，用码率估算时长
    final head = await _downloader.downloadStartupRange(
      ByteRange(0, minChunkBytes - 1),
      resolver,
      _playUrls,
      _session,
      allowEof: true,
    );
    final total = head.total;
    if (total == null) throw const HttpException('CDN 未返回文件长度');
    _session.throwIfCancelled();
    buffer.add(0, head.bytes!);
    _ranges = _buildFixedRanges(total);
    _total = total;
    _notify();
    return total;
  }

  List<String> get _playUrls => item.playUrls.toList();

  static RangeDownloader get _downloader => MultiThreadProxy._downloader;

  static ByteRange? _parseRange(Object? value) {
    if (value is! String) return null;
    final match = RegExp(r'^(\d+)-(\d+)$').firstMatch(value.trim());
    if (match == null) return null;
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    return end < start ? null : ByteRange(start, end);
  }

  /// 索引之前的头部与索引未覆盖的尾部也作为分段
  List<_Range> _buildRanges(List<SidxSegment> segments, int total) {
    final ranges = <_Range>[];
    final first = segments.first;
    if (first.start > 0) {
      ranges.add(_Range(0, first.start - 1, first.startTime, first.startTime));
    }
    for (final s in segments) {
      if (s.start >= total) break;
      ranges.add(
        _Range(s.start, min(s.end, total - 1), s.startTime, s.endTime),
      );
    }
    if (ranges.isEmpty) return _buildFixedRanges(total);
    final last = ranges.last;
    if (last.end < total - 1) {
      ranges.add(
        _Range(last.end + 1, total - 1, last.endTime, last.endTime),
      );
    }
    return ranges;
  }

  List<_Range> _buildFixedRanges(int total) {
    final size = isAudio
        ? MultiThreadProxy._fallbackAudioRange
        : MultiThreadProxy._fallbackVideoRange;
    final secondsPerByte = _bandwidth > 0 ? 8 / _bandwidth : 0.0;
    final ranges = <_Range>[];
    for (var start = 0; start < total; start += size) {
      final end = min(start + size - 1, total - 1);
      ranges.add(
        _Range(start, end, start * secondsPerByte, (end + 1) * secondsPerByte),
      );
    }
    return ranges;
  }

  int _rangeIndexAt(int position) {
    var low = 0;
    var high = _ranges.length - 1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final range = _ranges[mid];
      if (position < range.start) {
        high = mid - 1;
      } else if (position > range.end) {
        low = mid + 1;
      } else {
        return mid;
      }
    }
    return min(_ranges.length - 1, low);
  }

  /// 字节位置对应的媒体时间（分段内按比例插值）
  double _secondsAt(int position) {
    if (_ranges.isEmpty) return 0;
    if (position >= _total) return _ranges.last.endTime;
    final range = _ranges[_rangeIndexAt(position)];
    return range.startTime +
        range.duration * (position - range.start) / range.length;
  }

  /// 播放器开始从 [position] 读取：位置已缓冲且之后没有空洞就继续预读，
  /// 否则从缺数据的位置重新开始
  void seek(int position, int end) {
    _readerEnd = end;
    _error = null;
    _cursor = position;
    if (!buffer.contains(position)) {
      _restart(position);
      return;
    }
    final bufferedEnd = buffer.bufferedEnd(position);
    if (bufferedEnd < _total - 1) {
      final gapIndex = _rangeIndexAt(bufferedEnd + 1);
      // 空洞在当前下载位置之前，或尚未开始下载
      if (_generation == 0 || gapIndex < _nextIndex) {
        _restart(bufferedEnd + 1);
        return;
      }
    }
    _ensureBuffer();
  }

  void _restart(int from) {
    _generation++;
    _fill.cancel();
    _fill = _session.child();
    _prefetches.clear();
    _error = null;
    _resumeFrom = from;
    _startupIndex = _nextIndex = _rangeIndexAt(from);
    _started = false;
    _startupComplete = false;
    _ensureBuffer();
  }

  void advance(int position, List<(int, int)>? coverage) {
    delivery._flushed(coverage, _cursor, position);
    _cursor = position;
    _prune();
    _ensureBuffer();
  }

  Future<void> waitForData(CancelToken cancel) {
    if (_error case final error?) return Future.error(error);
    if (cancel.isCancelled) return Future.error(const CancelledException());
    final completer = Completer<void>();
    _waiters.add(completer);
    void onCancel() {
      _waiters.remove(completer);
      if (!completer.isCompleted) {
        completer.completeError(const CancelledException());
      }
    }

    cancel.add(onCancel);
    return completer.future.whenComplete(() => cancel.remove(onCancel));
  }

  void _notify() {
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.complete();
    }
  }

  void _fail(Object error) {
    _error = error;
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.completeError(error);
    }
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    delivery.finishOpen();
    _session.cancel();
    _fill.cancel();
    reader?.cancel();
    for (final r in sidecarReaders.toList()) {
      r.cancel();
    }
    sidecarReaders.clear();
    _prefetches.clear();
    initBytes = null;
    sidxSegments = null;
    _ranges = const [];
    buffer.clear();
    _fail(const CancelledException());
  }

  // 播放器和识别器共用同一把锁。等待期间另一路可能已填好部分或全部缺口。
  final _serialQueue = PrioritySemaphore(1);
  Future<Uint8List> _readSerial(int pos, int end, CancelToken token, int priority) async {
    await _serialQueue.acquire(token, priority);
    try {
      token.throwIfCancelled();
      final cached = buffer.read(pos, end - pos + 1);
      if (cached != null) return cached;
      final next = buffer.nextChunkStartAfter(pos);
      // 限制单次占用，拖动进度条后的播放请求可在下一块优先执行。
      final last = min(next == null ? end : min(end, next - 1), pos + 512 * 1024 - 1);
      final piece = await _downloader.downloadSerial(ByteRange(pos, last), resolver, token);
      token.throwIfCancelled();
      RangeDownloader.checkTotal(_total, piece.total);
      buffer.add(pos, piece.bytes);
      _trim();
      _notify();
      return piece.bytes;
    } finally {
      _serialQueue.release();
    }
  }

  /// 旁路只读读取 [start..end]（含）：优先复用 MediaBuffer，缺失段以低优先级拉取并写回共享缓冲池
  Future<Uint8List> readSidecarBytes(
    int start,
    int end,
    CancelToken cancel,
  ) async {
    await load();
    cancel.throwIfCancelled();
    final clampedEnd = min(end, _total - 1);
    if (start > clampedEnd) return Uint8List(0);
    final totalLen = clampedEnd - start + 1;
    final out = Uint8List(totalLen);
    final token = _session.child();
    cancel.add(token.cancel);

    try {
      int pos = start;
      while (pos <= clampedEnd) {
        token.throwIfCancelled();
        final cached = buffer.read(pos, clampedEnd - pos + 1);
        if (cached != null && cached.isNotEmpty) {
          out.setRange(pos - start, pos - start + cached.length, cached);
          pos += cached.length;
          continue;
        }

        if (serial) {
          final bytes = await _readSerial(pos, clampedEnd, token, 18);
          out.setRange(pos - start, pos - start + bytes.length, bytes);
          pos += bytes.length;
          continue;
        }
        final nextCachedStart = buffer.nextChunkStartAfter(pos);
        var holeEnd = nextCachedStart == null
            ? clampedEnd
            : min(clampedEnd, nextCachedStart - 1);
        Future<void>? covered;
        for (final gap in _playerGaps.entries) {
          if (gap.key <= pos && gap.value.end >= pos) {
            covered = gap.value.ready;
            break;
          }
          if (gap.key > pos) holeEnd = min(holeEnd, gap.key - 1);
        }
        if (covered != null) {
          await Future.any([covered, token.whenCancelled]);
          continue; // Completion, failure or seek: recheck cache and ownership.
        }

        var writeCursor = pos;
        await _downloader.downloadRange(
          ByteRange(pos, holeEnd),
          resolver,
          token,
          concurrency: max(1, min(4, concurrency ~/ 2)),
          isAudio: isAudio,
          startup: false,
          priority: 18,
          background: true,
          expectedTotal: _total,
          onOrderedChunk: (bytes) async {
            if (token.isCancelled) return;
            out.setRange(
              writeCursor - start,
              writeCursor - start + bytes.length,
              bytes,
            );
            // 仅当距离播放器当前游标不至于撑爆上限时顺手回填共享 MediaBuffer，让播放器后续直读省流量
            if (buffer.bytes + bytes.length <=
                MultiThreadProxy._maxAudioBufferBytes) {
              buffer.add(writeCursor, bytes);
              _notify();
            }
            writeCursor += bytes.length;
          },
        );
        pos = holeEnd + 1;
      }
      return out;
    } finally {
      cancel.remove(token.cancel);
      token.cancel();
    }
  }

  /// 预读时长：跟随缓冲时长设置，受缓冲字节上限约束
  double get _aheadSeconds {
    final limit = isAudio
        ? MultiThreadProxy._maxAudioBufferBytes
        : MultiThreadProxy._maxVideoBufferBytes;
    final ahead = Pref.bufferSec;
    return _bandwidth > 0 ? min(ahead, limit * 8 / _bandwidth * 0.8) : ahead;
  }

  /// 滑动窗口预读：依次下载读取位置之后 [_aheadSeconds] 以内的分段
  void _ensureBuffer() {
    if (disposed || _filling || _ranges.isEmpty || _error != null) return;
    _filling = true;
    final generation = _generation;
    final fill = _fill;
    unawaited(() async {
      try {
        while (!fill.isCancelled && generation == _generation) {
          final ahead = _aheadSeconds;
          final window = buffer.window(
            _cursor,
            readerEnd: reader?.isCancelled == false ? _readerEnd : -1,
            scheduledThrough: _nextIndex == 0 ? -1 : _ranges[_nextIndex - 1].end,
          );
          final demand = window.demand;
          // Check before EOF: even the very last scheduled block can be missing.
          if (window.overrun) {
            if (demand) {
              delivery._repairs++;
              _restart(_cursor);
            }
            break;
          }
          if (_nextIndex >= _ranges.length) break;
          final current = _secondsAt(_cursor);
          if (_bandwidth <= 0 && _ranges.last.endTime == 0) {
            final limit = isAudio
                ? MultiThreadProxy._maxAudioBufferBytes
                : MultiThreadProxy._maxVideoBufferBytes;
            if (_ranges[_nextIndex].start - _cursor >= limit ~/ 2) break;
          }
          var projectedEnd = _secondsAt(window.gap);
          if (!demand && projectedEnd - current >= ahead) break;
          final windowSize = _started && !serial && ahead > 0
              ? (isAudio ? 4 : 3)
              : 1;
          for (var offset = 0; offset < windowSize; offset++) {
            final index = _nextIndex + offset;
            if (index >= _ranges.length ||
                ((offset > 0 || !demand) && projectedEnd - current >= ahead)) {
              break;
            }
            final range = _ranges[index];
            projectedEnd = range.endTime;
            if (_prefetches.containsKey(index)) continue;
            final startup = !_startupComplete && index == _startupIndex;
            _prefetches[index] = _downloadRange(
              range,
              fill,
              startup: startup,
              priority: startup ? 120 : max(30, 55 - offset * 5),
              index: index,
              demandOnly: ahead <= 0,
            )..ignore();
          }
          final pending = _prefetches[_nextIndex];
          if (pending == null) break;
          await pending;
          if (fill.isCancelled || generation != _generation) break;
          _prefetches.remove(_nextIndex);
          if (!_startupComplete && _nextIndex == _startupIndex) {
            _startupComplete = true;
          }
          _nextIndex++;
          _started = true;
        }
      } catch (e) {
        if (!fill.isCancelled && generation == _generation) {
          _prefetches.clear();
          _fail(e);
        }
      } finally {
        _filling = false;
        if (!disposed && generation != _generation) _ensureBuffer();
      }
    }());
  }

  Future<void> _downloadRange(
    _Range range,
    CancelToken cancel, {
    required bool startup,
    required int priority,
    required int index,
    required bool demandOnly,
  }) async {
    final start = startup ? max(range.start, _resumeFrom) : range.start;
    var position = demandOnly ? max(_cursor, start) : start;
    final end = demandOnly ? min(_readerEnd, range.end) : range.end;
    final token = cancel.child();
    try {
      while (position <= end) {
        token.throwIfCancelled();
        // The AI tap or another reader may already have filled all or part
        // of this range. Re-check after every gap, including the startup tail.
        position = buffer.bufferedEnd(position) + 1;
        if (position > end) break;
        if (serial) {
          final bytes = await _readSerial(position, end, token, priority);
          position += bytes.length;
          continue;
        }
        final next = buffer.nextChunkStartAfter(position);
        final last = next == null ? end : min(end, next - 1);
        final from = position;
        final ready = isAudio ? Completer<void>() : null;
        if (ready != null) _playerGaps[from] = (end: last, ready: ready.future);
        try {
          await _downloader.downloadRange(
            ByteRange(position, last),
            resolver,
            token,
            concurrency: concurrency,
            expectedTotal: _total,
            isAudio: isAudio,
            startup: startup && position == start,
            priority: priority,
            isCurrentRange: () => index == _nextIndex,
            onOrderedChunk: (bytes) async {
              token.throwIfCancelled();
              buffer.add(position, bytes);
              position += bytes.length;
              _trim();
              _notify();
            },
          );
        } finally {
          if (ready != null) {
            _playerGaps.remove(from);
            ready.complete();
          }
        }
      }
    } on CancelledException {
      rethrow;
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'MultiThreadProxy ${isAudio ? 'audio' : 'video'} '
          'range ${range.start}-${range.end} failed: $e',
        );
      }
      rethrow;
    } finally {
      token.cancel();
    }
  }

  /// 丢弃读取位置之前 30 秒以外的数据
  void _prune() {
    if (serial || _ranges.isEmpty || buffer.bytes == 0) return;
    final keepFrom = _secondsAt(_cursor) - MultiThreadProxy._keepBehindSeconds;
    if (keepFrom <= 0) return;
    var index = _rangeIndexAt(_cursor);
    while (index > 0 && _ranges[index].startTime > keepFrom) {
      index--;
    }
    buffer.prune(_ranges[index].start);
  }

  /// 缓冲超过上限时先丢离读取位置最远的数据
  void _trim() {
    final limit = isAudio
        ? MultiThreadProxy._maxAudioBufferBytes
        : MultiThreadProxy._maxVideoBufferBytes;
    if (buffer.bytes > limit) buffer.trim(_cursor, limit);
  }
}
