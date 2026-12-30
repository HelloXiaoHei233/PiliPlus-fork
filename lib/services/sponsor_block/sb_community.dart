import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/services/multi_thread/range_downloader.dart'
    show CancelToken;

/// A mirror is a fallback route, not an independent vote.
class SbNode {
  static const primary = 'https://bsb.prts.cc';
  static const mirror = 'https://mirror.yqu.moe';
  static const builtins = [primary, mirror];
  final String origin;
  final bool enabled;
  const SbNode(this.origin, {required this.enabled});
  bool get trusted => builtins.contains(origin);
  String get label => Uri.parse(origin).authority;

  static String? parse(String value) {
    final text = value.trim();
    if (text.isEmpty ||
        text.length > 255 ||
        RegExp(r'[\s\\@?#%]').hasMatch(text)) {
      return null;
    }
    try {
      final uri = Uri.parse(text.contains('://') ? text : 'https://$text');
      if (uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          (uri.path.isNotEmpty && uri.path != '/') ||
          uri.port <= 0 ||
          uri.port > 65535) {
        return null;
      }
      return uri.origin;
    } on FormatException {
      return null;
    }
  }
}

// Never deserialize server data as an editable or persistent local record.
typedef SbCloudSpan = ({
  String id,
  SegmentType category,
  int start,
  int end,
  int? duration,
  bool supported,
});
typedef SbMediaKey = ({String bv, int cid});

enum SbReplyKind { hit, empty, invalid, failed, limited, slow, cancelled }

class SbReply {
  final SbReplyKind kind;
  final SbNode? node;
  final List<SbCloudSpan> items;
  final bool cached;
  const SbReply(
    this.kind, {
    this.node,
    this.items = const [],
    this.cached = false,
  });

  static SbReply parse(Object? raw, SbNode node, int cid) {
    if (raw is! List || raw.length > 256) return const SbReply(.invalid);
    if (raw.isEmpty) return SbReply(.empty, node: node);
    final spans = <SbCloudSpan>[];
    final seen = <String>{};
    for (final row in raw) {
      if (row is! Map ||
          row['cid']?.toString() != cid.toString() ||
          row['actionType'] != 'skip' ||
          _hidden(row['hidden']) ||
          _hidden(row['shadowHidden'])) {
        continue;
      }
      final category = SegmentType.values
          .where((c) => c.name == row['category'])
          .firstOrNull;
      if (category == null ||
          !category.toActionType.contains(ActionType.skip)) {
        continue;
      }
      final id = row['UUID'];
      final votes = row['votes'];
      final range = row['segment'];
      if (id is! String ||
          id.trim().isEmpty ||
          id.length > 128 ||
          (votes != null &&
              (votes is! num || !votes.isFinite || votes <= -2)) ||
          range is! List ||
          range.length != 2) {
        continue;
      }
      final start = _ms(range.first), end = _ms(range.last);
      final duration = _ms(row['videoDuration']);
      if (start == null ||
          end == null ||
          end <= start ||
          (row['videoDuration'] != null && duration == null) ||
          !seen.add(id)) {
        continue;
      }
      spans.add((
        id: id,
        category: category,
        start: start,
        end: end,
        duration: duration,
        supported: votes is num && votes >= 0,
      ));
    }
    if (spans.isEmpty) return const SbReply(.invalid);
    return SbReply(.hit, node: node, items: List.unmodifiable(spans));
  }

  static int? _ms(Object? n) => n is num && n.isFinite && n >= 0 && n <= 864000
      ? (n * 1000).round()
      : null;
  static bool _hidden(Object? flag) =>
      flag != null && flag != false && num.tryParse('$flag') != 0;
}

typedef SbFetch =
    Future<({int status, String body, String? retryAfter})> Function(
      Uri uri,
      CancelToken token,
    );
typedef _Key = (String, SbMediaKey, int);

class _Flight {
  final cancel = CancelToken();
  late final Future<SbReply> result;
  int readers = 0;
}

/// Each page can stop listening independently. No account interceptor, HTTP
/// retry middleware or redirect may forward the current BV to another domain.
class SbCommunityClient {
  SbCommunityClient({SbFetch? fetch, DateTime Function()? clock})
    : _fetch = fetch ?? _get,
      _clock = clock ?? DateTime.now;
  final SbFetch _fetch;
  final DateTime Function() _clock;
  final _cache = <_Key, (DateTime, SbReply)>{};
  final _pending = <_Key, _Flight>{};
  final _checks = <CancelToken>{};
  final _cooldowns = <String, DateTime>{};

  static Future<({int status, String body, String? retryAfter})> _get(
    Uri uri,
    CancelToken cancel,
  ) async {
    cancel.throwIfCancelled();
    final client = HttpClient()
      ..badCertificateCallback = null
      ..userAgent = 'PiliPlus';
    void abort() => client.close(force: true);
    cancel.add(abort);
    try {
      final req = await client.getUrl(uri);
      cancel.throwIfCancelled();
      req.followRedirects = false;
      final res = await req.close();
      final data = BytesBuilder(copy: false);
      if (res.statusCode == 200) {
        await for (final chunk in res) {
          cancel.throwIfCancelled();
          if (data.length + chunk.length > 256 * 1024) {
            throw const FormatException();
          }
          data.add(chunk);
        }
      }
      return (
        status: res.statusCode,
        body: utf8.decode(data.takeBytes()),
        retryAfter: res.headers['retry-after']?.singleOrNull,
      );
    } finally {
      cancel.remove(abort);
      abort();
    }
  }

  void clear() {
    _cache.clear();
    for (final check in _checks) {
      check.cancel();
    }
    _checks.clear();
    for (final flight in _pending.values) {
      flight.cancel.cancel();
    }
    _pending.clear();
  }

  Future<bool> ready(SbNode node, CancelToken token) async {
    if (SbNode.parse(node.origin) != node.origin) return false;
    _checks.add(token);
    try {
      final result = await _fetch(
        Uri.parse('${node.origin}/api/ready'),
        token,
      ).timeout(const Duration(seconds: 5));
      return !token.isCancelled &&
          result.status == 200 &&
          !result.body.trimLeft().startsWith('<');
    } catch (_) {
      return false;
    } finally {
      _checks.remove(token);
      token.cancel();
    }
  }

  Future<SbReply> _load(
    SbNode node,
    SbMediaKey media,
    CancelToken token,
  ) async {
    try {
      final uri = Uri.parse('${node.origin}/api/skipSegments').replace(
        queryParameters: {
          'videoID': media.bv,
          'cid': '${media.cid}',
          'actionType': 'skip',
        },
      );
      final r = await _fetch(uri, token);
      if (token.isCancelled) return const SbReply(.cancelled);
      if (r.status == 429) {
        final raw = r.retryAfter ?? '';
        DateTime? until;
        if (int.tryParse(raw) case final int seconds
            when seconds >= 0 && seconds <= 31536000) {
          until = _clock().add(Duration(seconds: seconds));
        } else {
          try {
            until = HttpDate.parse(raw);
          } on Exception {
            /* Use the default delay. */
          }
        }
        _cooldowns[node.trusted ? SbNode.primary : node.origin] =
            until ?? _clock().add(const Duration(minutes: 5));
        return SbReply(.limited, node: node);
      }
      if (r.status != 200) return SbReply(.failed, node: node);
      return SbReply.parse(jsonDecode(r.body), node, media.cid);
    } catch (_) {
      return SbReply(token.isCancelled ? .cancelled : .failed, node: node);
    }
  }

  Future<SbReply> _one(
    SbNode node,
    SbMediaKey media,
    CancelToken token,
    Duration timeout,
    bool recent,
    int durationMs,
  ) async {
    final key = (node.origin, media, durationMs);
    final hit = _cache.remove(key);
    if (hit != null && _clock().isBefore(hit.$1)) {
      _cache[key] = hit;
      final r = hit.$2;
      return SbReply(r.kind, node: node, items: r.items, cached: true);
    }
    final until = _cooldowns[node.trusted ? SbNode.primary : node.origin];
    if (until != null && _clock().isBefore(until)) {
      return SbReply(.limited, node: node);
    }
    final flight = _pending.putIfAbsent(key, () {
      final f = _Flight();
      f.result = _load(node, media, f.cancel);
      return f;
    });
    flight.readers++;
    try {
      final r = await Future.any([
        flight.result,
        token.whenCancelled.then((_) => const SbReply(.cancelled)),
        flight.cancel.whenCancelled.then((_) => const SbReply(.cancelled)),
      ]).timeout(timeout, onTimeout: () => const SbReply(.failed));
      if (token.isCancelled || flight.cancel.isCancelled) {
        return const SbReply(.cancelled);
      }
      if (r.kind == .empty || r.kind == .hit) {
        final ttl = r.kind == .hit
            ? const Duration(hours: 24)
            : Duration(minutes: recent ? 5 : 30);
        _cache[key] = (_clock().add(ttl), r);
        if (_cache.length > 96) _cache.remove(_cache.keys.first);
      }
      return r;
    } finally {
      if (--flight.readers == 0 && identical(_pending[key], flight)) {
        _pending.remove(key);
        flight.cancel.cancel();
      }
    }
  }

  Future<SbReply> lookup(
    SbMediaKey media,
    List<SbNode> nodes,
    CancelToken token, {
    required bool Function() allowed,
    bool recent = false,
    int durationMs = 0,
  }) async {
    if (media.cid <= 0 || !RegExp(r'^BV[0-9A-Za-z]{10}$').hasMatch(media.bv)) {
      return const SbReply(.invalid);
    }
    final routes = nodes
        .where((n) => n.enabled && SbNode.parse(n.origin) == n.origin)
        .take(2)
        .toList();
    final end = _clock().add(const Duration(seconds: 5));
    var last = const SbReply(.failed);
    for (final node in routes) {
      if (token.isCancelled || !allowed()) return const SbReply(.cancelled);
      final remaining = end.difference(_clock());
      if (remaining <= Duration.zero) break;
      final timeout = routes.length == 2 && identical(node, routes.first)
          ? const Duration(milliseconds: 1500)
          : remaining;
      last = await _one(node, media, token, timeout, recent, durationMs);
      if (token.isCancelled || !allowed()) return const SbReply(.cancelled);
      if (last.kind == .hit ||
          last.kind == .empty ||
          last.kind == .limited ||
          last.kind == .cancelled) {
        return last;
      }
    }
    return last;
  }
}

/// The first answer owns this playback. A late, valid response may warm the
/// cache until the hard deadline, but can never interrupt an admitted scan.
class SbLookup {
  final _token = CancelToken();
  bool get cancelled => _token.isCancelled;
  void cancel() => _token.cancel();

  Future<SbReply> run(
    SbCommunityClient client,
    SbMediaKey media,
    List<SbNode> nodes, {
    required bool Function() allowed,
    bool recent = false,
    int durationMs = 0,
  }) => client
      .lookup(
        media,
        nodes,
        _token,
        allowed: allowed,
        recent: recent,
        durationMs: durationMs,
      )
      .timeout(
        const Duration(seconds: 3),
        onTimeout: () => const SbReply(.slow),
      );
}
