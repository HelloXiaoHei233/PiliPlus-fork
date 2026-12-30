import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/services/multi_thread/cdn_resolver.dart';

const _pieceRounds = 3;
const _pieceRetryWindow = Duration(seconds: 25);
const _firstByteTimeout = Duration(milliseconds: 5500);
const _stallTimeout = Duration(seconds: 4);
const _attemptTimeout = Duration(seconds: 15);
const _hedgeDelay = Duration(milliseconds: 900);
const _startupHedgeDelay = Duration(milliseconds: 250);
const minChunkBytes = 64 * 1024;
const _totalMismatch = '不同 CDN 返回的文件总长度不一致';

class CancelledException implements Exception {
  const CancelledException();

  @override
  String toString() => 'cancelled';
}

class CancelToken {
  bool _cancelled = false;
  final _callbacks = <void Function()>[];
  final _completer = Completer<void>();

  bool get isCancelled => _cancelled;

  Future<void> get whenCancelled => _completer.future;

  void add(void Function() callback) => _callbacks.add(callback);

  void remove(void Function() callback) => _callbacks.remove(callback);

  /// 随父级一同取消，子级取消后从父级注销
  CancelToken child() {
    final token = CancelToken();
    if (_cancelled) return token..cancel();
    void relay() => token.cancel();
    add(relay);
    token.add(() => remove(relay));
    return token;
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _completer.complete();
    for (final callback in _callbacks.toList()) {
      callback();
    }
    _callbacks.clear();
  }

  void throwIfCancelled() {
    if (_cancelled) throw const CancelledException();
  }
}

class ByteRange {
  final int start;
  final int end;

  const ByteRange(this.start, this.end);

  int get length => end - start + 1;
}

class _Piece extends ByteRange {
  final int index;

  final bool allowEof;
  const _Piece(this.index, super.start, super.end, {this.allowEof = false});
}

class PieceResult {
  final Uint8List bytes;
  final int? total;
  final String url;

  const PieceResult(this.bytes, this.total, this.url);
}

class RangeResult {
  final Uint8List? bytes;
  final int? total;

  const RangeResult(this.bytes, this.total);
}

/// A queued request has not yet tested its CDN. Start the rescue clock
/// only after admission, and never race a progressing, almost complete block.
class _AttemptProgress {
  final started = Completer<void>();
  final clock = Stopwatch();
  int bytes = 0;
  int _previous = 0;

  void admit() {
    clock.start();
    started.complete();
  }

  bool needsRescue(int length, Duration interval) {
    final stalled = bytes == _previous;
    _previous = bytes;
    return stalled ||
        (length - bytes) * clock.elapsedMilliseconds >
            bytes * interval.inMilliseconds;
  }
}

class _Waiter {
  final Completer<void> completer = Completer();
  final CancelToken? cancel;
  final int priority;
  final int sequence;

  _Waiter(this.cancel, this.priority, this.sequence);
}

/// 带优先级的全局并发信号量：起播、救援等紧急请求排在前面
class PrioritySemaphore {
  int _limit;
  int _active = 0;
  int _sequence = 0;
  final _queue = <_Waiter>[];

  PrioritySemaphore(int limit) : _limit = _clamp(limit);

  static int _clamp(int limit) => max(1, min(512, limit));

  set limit(int value) {
    _limit = _clamp(value);
    _drain();
  }

  void _drain() {
    while (_active < _limit && _queue.isNotEmpty) {
      final waiter = _queue.removeAt(0);
      if (waiter.cancel?.isCancelled == true) {
        waiter.completer.completeError(const CancelledException());
        continue;
      }
      _active++;
      waiter.completer.complete();
    }
  }

  Future<void> acquire(CancelToken? cancel, int priority) {
    cancel?.throwIfCancelled();
    if (_active < _limit && _queue.isEmpty) {
      _active++;
      return Future.value();
    }
    final waiter = _Waiter(cancel, priority, _sequence++);
    void onCancel() {
      // After a grant the caller owns the permit, even before its await resumes.
      if (_queue.remove(waiter)) {
        waiter.completer.completeError(const CancelledException());
      }
    }

    cancel?.add(onCancel);
    _queue
      ..add(waiter)
      ..sort(
        (a, b) => b.priority != a.priority
            ? b.priority - a.priority
            : a.sequence - b.sequence,
      );
    _drain();
    return waiter.completer.future.whenComplete(() => cancel?.remove(onCancel));
  }

  void release() {
    _active = max(0, _active - 1);
    _drain();
  }
}

/// 分块下载器：把一个字节范围切成子块，从多个节点并发下载并按序交付
class RangeDownloader {
  final PrioritySemaphore semaphore;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 30)
    ..autoUncompress = false;

  RangeDownloader(this.semaphore);

  /// 单次请求：校验 206 与 Content-Range，长度不符即失败
  Future<PieceResult> _attempt(
    _Piece piece,
    String url,
    CancelToken cancel,
    CdnResolver resolver,
    int priority, {
    _AttemptProgress? progress,
    bool rescue = false,
  }) async {
    final uri = Uri.parse(url);
    final host = uri.host;
    final activity = resolver.activity..enqueue(host);
    try {
      await semaphore.acquire(cancel, priority);
    } finally {
      activity.dequeue(host);
    }
    if (cancel.isCancelled) {
      semaphore.release();
      throw const CancelledException();
    }
    activity.start(host, rescue: rescue);
    var received = 0;
    final stopwatch = Stopwatch()..start();
    try {
      progress?.admit();
      final request = await _client.getUrl(uri);
      if (cancel.isCancelled) {
        request.abort();
        throw const CancelledException();
      }
      request.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=${piece.start}-${piece.end}')
        ..set(HttpHeaders.userAgentHeader, BrowserUa.pc)
        ..set(HttpHeaders.refererHeader, HttpString.baseUrl);
      void abort() => request.abort(const CancelledException());
      cancel.add(abort);
      final HttpClientResponse response;
      try {
        response = await request.close().timeout(
          _firstByteTimeout,
          onTimeout: () {
            request.abort();
            throw TimeoutException('CDN 首字节超时', _firstByteTimeout);
          },
        );
      } finally {
        cancel.remove(abort);
      }
      final contentRange = checkedRange(
        response, piece.start, piece.end, allowEof: piece.allowEof,
      );
      if (contentRange == null) {
        await response.listen(null).cancel();
        throw CdnHttpException(
          response.statusCode,
          'Range 校验失败：HTTP ${response.statusCode}',
          uri: request.uri,
        );
      }
      final bytes = await readBody(
        response,
        contentRange.$1,
        cancel,
        stopwatch,
        (n) {
          received += n;
          progress?.bytes = received;
          activity.received(host, n);
        },
      );
      final seconds = max(0.001, stopwatch.elapsedMicroseconds / 1e6);
      resolver.success(url, bytes.length / seconds);
      return PieceResult(bytes, contentRange.$2, url);
    } catch (e) {
      cancel.throwIfCancelled();
      if (e is IOException || e is TimeoutException) resolver.failure(url, e, received);
      rethrow;
    } finally {
      activity.finish(host);
      semaphore.release();
    }
  }

  static (int, int, int?)? _parseContentRange(String? value) {
    if (value == null) return null;
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$').firstMatch(value);
    if (match == null) return null;
    final start = int.parse(match[1]!);
    final end = int.parse(match[2]!);
    final total = match[3] == '*' ? null : int.parse(match[3]!);
    if (end < start || (total != null && total <= end)) return null;
    return (start, end, total);
  }

  // Only an explicit header probe may end early, and only at a proven EOF.
  static (int, int?)? checkedRange(HttpClientResponse response, int start, int end,
      {bool allowEof = false}) {
    if (response.statusCode != HttpStatus.partialContent) return null;
    final r = _parseContentRange(response.headers.value(HttpHeaders.contentRangeHeader));
    if (r == null || r.$1 != start || r.$2 > end) return null;
    if (r.$2 != end && !(allowEof && r.$3 == r.$2 + 1)) return null;
    return (r.$2 - start + 1, r.$3);
  }

  static int? checkTotal(int? known, int? incoming) {
    if (known != null && incoming != null && known != incoming) {
      throw const HttpException(_totalMismatch);
    }
    return known ?? incoming;
  }

  static Future<Uint8List> readBody(
    HttpClientResponse response,
    int expected,
    CancelToken cancel,
    Stopwatch stopwatch,
    void Function(int) onProgress,
  ) async {
    final builder = BytesBuilder(copy: false);
    final completer = Completer<void>();
    late final StreamSubscription<List<int>> subscription;
    void fail(Object error) {
      if (completer.isCompleted) return;
      completer.completeError(error);
      subscription.cancel();
    }

    subscription = response.timeout(_stallTimeout).listen(
      (chunk) {
        builder.add(chunk);
        onProgress(chunk.length);
        if (builder.length > expected) {
          fail(const HttpException('子块长度超出'));
        } else if (stopwatch.elapsed > _attemptTimeout) {
          fail(TimeoutException('子块总耗时超限', _attemptTimeout));
        }
      },
      onError: fail,
      onDone: () {
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );
    void stop() => fail(const CancelledException());
    cancel.add(stop);
    try {
      await completer.future;
    } finally {
      cancel.remove(stop);
    }
    if (builder.length != expected) {
      throw HttpException('子块长度不符：${builder.length}/$expected');
    }
    return builder.takeBytes();
  }

  static Future<void> _pause(Duration delay, CancelToken cancel) {
    return Future.any<void>([Future.delayed(delay), cancel.whenCancelled])
        .then((_) => cancel.throwIfCancelled());
  }

  /// 候选顺序：优先地址（按块轮转）与救援地址交错，再补上其余全部
  List<String> _pieceCandidates(
    _Piece piece,
    CdnResolver resolver,
    List<String> preferred,
    int round,
  ) {
    final offset = preferred.isEmpty
        ? 0
        : (piece.index + round) % preferred.length;
    final rotated = [...preferred.skip(offset), ...preferred.take(offset)];
    if (round == 0) resolver.preferAvailable(rotated);
    final rescue = resolver
        .rescueCandidates()
        .where((url) => !rotated.contains(url))
        .toList();
    final candidates = <String>[];
    final width = max(rotated.length, rescue.length);
    for (var i = 0; i < width; i++) {
      if (i < rotated.length) candidates.add(rotated[i]);
      if (i < rescue.length) candidates.add(rescue[i]);
    }
    for (final url in resolver.ordered(piece.index)) {
      if (!candidates.contains(url)) candidates.add(url);
    }
    return candidates;
  }

  /// 下载一个子块：每轮把候选按 2 路对冲逐批尝试（探测模式则全部同时发出），
  /// 第一路失败立即放出第二路；一轮全败后退避再来，最多三轮
  Future<PieceResult> _downloadPiece(
    _Piece piece,
    CdnResolver resolver,
    CancelToken cancel,
    List<String> preferred, {
    bool startup = false,
    bool probe = false,
    bool serial = false,
    bool Function()? isHead,
    int priority = 0,
  }) async {
    final stopwatch = Stopwatch()..start();
    Object? lastError;
    StackTrace? lastStack;
    for (var round = 0; round < _pieceRounds; round++) {
      if (round > 0) {
        if (stopwatch.elapsed > _pieceRetryWindow) break;
        await _pause(
          Duration(milliseconds: min(2000, 500 * (1 << (round - 1)))),
          cancel,
        );
      }
      final candidates = _pieceCandidates(piece, resolver, preferred, round);
      final limit = min(8, candidates.length);
      final batchWidth = serial ? 1 : (probe ? limit : 2);
      final tried = <String>{};
      while (tried.length < limit) {
        cancel.throwIfCancelled();
        // 跳过已封禁节点，除非只剩封禁节点
        final untried = candidates
            .where((url) => !tried.contains(url))
            .toList();
        final open = untried.where(resolver.allows).toList();
        final available = open.isEmpty ? untried : open;
        final batch = available.take(batchWidth).toList();
        if (!probe && batch.length > 1) {
          final host = Uri.parse(batch.first).host;
          batch.removeLast();
          for (final url in available.skip(1)) {
            if (Uri.parse(url).host != host) {
              batch.add(url);
              break;
            }
          }
        }
        if (batch.isEmpty) break;
        tried.addAll(batch);
        final hedgeDelay = probe
            ? Duration.zero
            : startup
            ? _startupHedgeDelay
            : _hedgeDelay;
        try {
          final first = _AttemptProgress();
          final result = await _hedged(
            batch,
            hedgeDelay,
            cancel,
            first,
            piece.length,
            isHead,
            (url, token, i, rescue) => _attempt(
              piece,
              url,
              token,
              resolver,
              priority + (rescue ? 20 : 0),
              progress: i == 0 ? first : null,
              rescue: rescue,
            ),
          );
          resolver.activity.won(result.piece.url, rescue: result.rescue);
          return result.piece;
        } on Exception catch (e, stack) {
          if (e is! IOException && e is! TimeoutException) rethrow;
          lastStack = stack;
          lastError = e;
        }
      }
    }
    if (lastError != null) Error.throwWithStackTrace(lastError, lastStack!);
    throw const HttpException('没有可用 CDN');
  }

  /// Probe races start together. For media, only the head of ordered
  /// delivery may start a speculative second request. Errors fail over now.
  Future<({PieceResult piece, bool rescue})> _hedged(
    List<String> urls,
    Duration delay,
    CancelToken cancel,
    _AttemptProgress first,
    int length,
    bool Function()? isHead,
    Future<PieceResult> Function(String, CancelToken, int, bool) run,
  ) async {
    final tokens = [for (final _ in urls) cancel.child()];
    final winner = Completer<({PieceResult piece, bool rescue})>();
    Timer? timer;
    var launched = 0, failed = 0;
    void launch({bool rescue = false}) {
      final i = launched++;
      run(urls[i], tokens[i], i, rescue).then(
        (result) {
          if (!winner.isCompleted) {
            winner.complete((piece: result, rescue: rescue));
          }
        },
        onError: (Object error, StackTrace stack) {
          if (winner.isCompleted) return;
          if (cancel.isCancelled) {
            winner.completeError(const CancelledException());
            return;
          }
          failed++;
          if (launched < urls.length) {
            timer?.cancel();
            launch();
          } else if (failed == launched) {
            winner.completeError(error, stack);
          }
        },
      );
    }

    launch();
    if (delay == Duration.zero) {
      while (launched < urls.length) {
        launch();
      }
    } else if (urls.length > 1) {
      unawaited(
        first.started.future.then((_) {
          if (launched > 1 || winner.isCompleted) return;
          timer = Timer.periodic(delay, (t) {
            if (cancel.isCancelled || winner.isCompleted || launched > 1) {
              t.cancel();
            } else if (first.needsRescue(length, delay) &&
                (isHead?.call() ?? true)) {
              t.cancel();
              launch(rescue: true);
            }
          });
        }),
      );
    }
    try {
      return await winner.future;
    } finally {
      timer?.cancel();
      for (final token in tokens) {
        token.cancel();
      }
    }
  }

  /// 音轨共享模式：整段只发一个请求，失败后才切换节点。
  Future<PieceResult> downloadSerial(
    ByteRange range, CdnResolver resolver, CancelToken cancel, {
    bool allowEof = false,
  }) => _downloadPiece(
    _Piece(0, range.start, range.end, allowEof: allowEof), resolver, cancel,
    resolver.rescueCandidates(), serial: true,
  );

  /// 元数据范围（初始化段、索引）：最多三个候选错峰抢跑，三轮重试
  Future<RangeResult> downloadStartupRange(
    ByteRange range,
    CdnResolver resolver,
    List<String> playUrls,
    CancelToken cancel, {
    bool allowEof = false,
  }) async {
    final piece = _Piece(0, range.start, range.end, allowEof: allowEof);
    final stopwatch = Stopwatch()..start();
    Object? lastError;
    StackTrace? lastStack;
    for (var round = 0; round < _pieceRounds; round++) {
      if (round > 0) {
        if (stopwatch.elapsed > _pieceRetryWindow) break;
        await _pause(
          Duration(milliseconds: min(2000, 500 * (1 << (round - 1)))),
          cancel,
        );
      }
      var candidates = resolver.startupCandidates(playUrls).take(3).toList();
      if (candidates.isEmpty) {
        candidates = resolver.ordered(round).take(3).toList();
      }
      if (candidates.isEmpty) break;
      try {
        final tokens = [for (final _ in candidates) cancel.child()];
        final completer = Completer<PieceResult>();
        var failures = 0;
        for (var i = 0; i < candidates.length; i++) {
          final token = tokens[i];
          Future(() async {
            if (i > 0) {
              await Future.any<void>([
                Future.delayed(Duration(milliseconds: i == 1 ? 120 : 300)),
                token.whenCancelled,
              ]);
            }
            token.throwIfCancelled();
            return _attempt(piece, candidates[i], token, resolver, 220);
          }).then(
            (result) {
              if (!completer.isCompleted) completer.complete(result);
            },
            onError: (Object e) {
              if (++failures == candidates.length && !completer.isCompleted) {
                completer.completeError(
                  cancel.isCancelled ? const CancelledException() : e,
                );
              }
            },
          );
        }
        final winner = await completer.future.whenComplete(() {
          for (final token in tokens) {
            token.cancel();
          }
        });
        resolver.activity.won(winner.url);
        return RangeResult(winner.bytes, winner.total);
      } on Exception catch (e, stack) {
          if (e is! IOException && e is! TimeoutException) rethrow;
          lastStack = stack;
          lastError = e;
      }
    }
    if (lastError != null) Error.throwWithStackTrace(lastError, lastStack!);
    throw const HttpException('没有可用 CDN');
  }

  List<_Piece> _split(int start, int end, int count, int minChunk) {
    final length = end - start + 1;
    final pieces = max(1, min(max(1, count), (length / minChunk).ceil()));
    final base = length ~/ pieces;
    final remainder = length % pieces;
    final result = <_Piece>[];
    var cursor = start;
    for (var i = 0; i < pieces; i++) {
      final size = base + (i < remainder ? 1 : 0);
      result.add(_Piece(i, cursor, cursor + size - 1));
      cursor += size;
    }
    return result;
  }

  /// 起播分段：先用一个小头块向全部候选同时探测，谁先回来就用谁的节点
  /// 下载其余子块，子块按序逐个交给 [onOrderedChunk]
  Future<RangeResult> _downloadStartupMediaRange(
    ByteRange range,
    CdnResolver resolver,
    CancelToken cancel,
    bool isAudio,
    int concurrency,
    int? expectedTotal,
    Future<void> Function(Uint8List bytes) onOrderedChunk,
  ) async {
    final candidateUrls = resolver.rangeCandidates();
    final headLength = min(range.length, minChunkBytes);
    final head = _Piece(0, range.start, range.start + headLength - 1);
    final headResult = await _downloadPiece(
      head,
      resolver,
      cancel,
      candidateUrls,
      probe: true,
      priority: 220,
    );
    var total = checkTotal(expectedTotal, headResult.total);
    await onOrderedChunk(headResult.bytes);
    if (head.end >= range.end) return RangeResult(null, headResult.total);
    final rescueReserve = max(1, min(16, (concurrency / 8).ceil()));
    final mediaBudget = max(1, concurrency - rescueReserve);
    final audioBudget = max(1, min(mediaBudget, (concurrency / 8).ceil()));
    final pieceBudget = isAudio
        ? audioBudget
        : max(1, mediaBudget - audioBudget);
    final pieces = _split(head.end + 1, range.end, pieceBudget, minChunkBytes)
        .map((p) => _Piece(p.index + 1, p.start, p.end))
        .toList();
    final ordered = List<PieceResult?>.filled(pieces.length, null);
    var next = 0;
    var flushing = Future<void>.value();
    Future<void> flush() => flushing = flushing.then((_) async {
      while (next < ordered.length && ordered[next] != null) {
        final item = ordered[next]!;
        ordered[next] = null;
        next++;
        total = checkTotal(total, item.total);
        await onOrderedChunk(item.bytes);
      }
    });
    final pending = <Future<PieceResult>>[
      for (var i = 0; i < pieces.length; i++)
        _downloadPiece(
          pieces[i],
          resolver,
          cancel,
          [headResult.url],
          startup: true,
          isHead: () => i == next,
          priority: 120 - min(30, pieces[i].index),
        ).then((result) async {
          ordered[i] = result;
          await flush();
          return result;
        }),
    ];
    await Future.wait(pending, eagerError: true);
    await flushing;
    return RangeResult(null, total);
  }

  /// 下载一个分段：切成（并发数 - 救援预留）个子块并发下载，按序交付
  Future<RangeResult> downloadRange(
    ByteRange range,
    CdnResolver resolver,
    CancelToken cancel, {
    required int concurrency,
    bool isAudio = false,
    bool startup = false,
    int priority = 50,
    bool background = false,
    bool Function()? isCurrentRange,
    int? expectedTotal,
    Future<void> Function(Uint8List bytes)? onOrderedChunk,
  }) async {
    if (startup && onOrderedChunk != null) {
      return _downloadStartupMediaRange(
        range,
        resolver,
        cancel,
        isAudio,
        concurrency,
        expectedTotal,
        onOrderedChunk,
      );
    }
    final preferred = resolver.rangeCandidates();
    final rescueReserve = concurrency >= 8
        ? min(8, max(1, (concurrency / 8).ceil()))
        : 0;
    final pieceConcurrency = max(1, concurrency - rescueReserve);
    final pieces = _split(
      range.start,
      range.end,
      pieceConcurrency,
      minChunkBytes,
    );
    final progressive = onOrderedChunk != null;
    var total = expectedTotal;
    final ordered = List<PieceResult?>.filled(pieces.length, null);
    var next = 0;
    var flushing = Future<void>.value();
    Future<void> flush() => flushing = flushing.then((_) async {
      while (next < ordered.length && ordered[next] != null) {
        final item = ordered[next]!;
        ordered[next] = null;
        next++;
        total = checkTotal(total, item.total);
        await onOrderedChunk!(item.bytes);
      }
    });
    final results = await Future.wait([
      for (final piece in pieces)
        _downloadPiece(
          piece,
          resolver,
          cancel,
          preferred,
          startup: startup,
          serial: background,
          isHead: () =>
              (!progressive || piece.index == next) &&
              (isCurrentRange?.call() ?? true),
          priority: priority - min(20, piece.index),
        ).then((result) async {
          if (progressive) {
            ordered[piece.index] = result;
            await flush();
          }
          return result;
        }),
    ], eagerError: true);
    if (progressive) await flushing;

    Uint8List? bytes;
    if (!progressive) {
      final builder = BytesBuilder(copy: false);
      for (final result in results) {
        total = checkTotal(total, result.total);
        builder.add(result.bytes);
      }
      bytes = builder.takeBytes();
      if (bytes.length != range.length) {
        throw HttpException(
          '分段长度不符：${bytes.length}/${range.length}',
        );
      }
    }
    return RangeResult(bytes, total);
  }
}

/// 按起始偏移存放的媒体字节块：调度器写入，HTTP 服务端按播放器请求位置读取
class MediaBuffer {
  final _chunks = SplayTreeMap<int, Uint8List>();
  int _bytes = 0;

  int get bytes => _bytes;

  /// Add only uncovered bytes so concurrent player/sidecar requests never overwrite data.
  void add(int start, Uint8List data) {
    if (data.isEmpty) return;
    final end = start + data.length;
    var cursor = start;
    final overlaps = _chunks.keys
        .where((key) => key < end && key + _chunks[key]!.length > start)
        .toList(growable: false);
    for (final key in overlaps) {
      final chunk = _chunks[key]!;
      final chunkEnd = key + chunk.length;
      if (key > cursor) {
        final holeEnd = min(key, end);
        final hole = Uint8List.sublistView(data, cursor - start, holeEnd - start);
        _chunks[cursor] = hole;
        _bytes += hole.length;
      }
      if (chunkEnd > cursor) cursor = chunkEnd;
      if (cursor >= end) return;
    }
    if (cursor < end) {
      final tail = Uint8List.sublistView(data, cursor - start);
      _chunks[cursor] = tail;
      _bytes += tail.length;
    }
  }

  int? nextChunkStartAfter(int position) => _chunks.firstKeyAfter(position);

  /// 从 [position] 起连续可读的数据，没有则返回 null
  Uint8List? read(int position, int maxLength) {
    final key = _chunks.lastKeyBefore(position + 1);
    if (key == null) return null;
    final chunk = _chunks[key]!;
    final offset = position - key;
    if (offset >= chunk.length) return null;
    final end = min(chunk.length, offset + maxLength);
    return Uint8List.sublistView(chunk, offset, end);
  }

  /// [position] 起连续缓存到的末尾字节（含），没有则为 position - 1
  int bufferedEnd(int position) {
    var cursor = position;
    while (true) {
      final key = _chunks.lastKeyBefore(cursor + 1);
      if (key == null) return cursor - 1;
      final chunk = _chunks[key]!;
      final end = key + chunk.length;
      if (end <= cursor) return cursor - 1;
      cursor = end;
    }
  }

  bool contains(int position) => bufferedEnd(position) >= position;

  /// A completed range may have been evicted before the player consumed it.
  /// Don't keep prefetching past such a hole while the downstream is full.
  ({int gap, bool demand, bool overrun}) window(
    int cursor, {
    required int readerEnd,
    required int scheduledThrough,
  }) {
    final gap = bufferedEnd(cursor) + 1;
    return (
      gap: gap,
      demand: gap == cursor && cursor <= readerEnd,
      overrun: gap <= scheduledThrough,
    );
  }

  /// 丢弃 [before] 之前的整块数据
  void prune(int before) {
    final keys = _chunks.keys.takeWhile((key) {
      return key + _chunks[key]!.length <= before;
    }).toList();
    for (final key in keys) {
      _bytes -= _chunks.remove(key)!.length;
    }
  }

  /// 超过 [limit] 时先丢离 [position] 最远的块
  void trim(int position, int limit) {
    while (_bytes > limit && _chunks.length > 1) {
      final first = _chunks.firstKey()!;
      final last = _chunks.lastKey()!;
      final key = (position - first).abs() >= (last - position).abs()
          ? first
          : last;
      _bytes -= _chunks.remove(key)!.length;
    }
  }

  void clear() {
    _chunks.clear();
    _bytes = 0;
  }
}
