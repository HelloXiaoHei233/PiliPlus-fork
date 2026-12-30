import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:dio/dio.dart';

class DownloadManager {
  final String url;
  final String path;
  final void Function(int, int)? onReceiveProgress;
  final void Function([Object? error]) onDone;

  DownloadStatus _status = DownloadStatus.downloading;

  DownloadStatus get status => _status;
  final _cancelToken = CancelToken();
  late Future<void> task;

  DownloadManager({
    required this.url,
    required this.path,
    required this.onReceiveProgress,
    required this.onDone,
  }) {
    task = _start();
  }

  static final _partial = RegExp(
    r'^bytes (\d+)-(\d+)/(\d+)$',
    caseSensitive: false,
  );
  static final _unsatisfied = RegExp(r'^bytes \*/(\d+)$', caseSensitive: false);

  Future<void> _start() async {
    try {
      final file = File(path);
      final offset = file.existsSync() ? await file.length() : 0;
      if (offset == 0) await file.parent.create(recursive: true);
      final response = await Request.http11Dio.get<ResponseBody>(
        url.http2https,
        options: Options(
          headers: {'range': 'bytes=$offset-'},
          responseType: ResponseType.stream,
          validateStatus: (status) =>
              status == 200 || status == 206 || status == 416,
        ),
        cancelToken: _cancelToken,
      );
      await _save(file, offset, response);
      if (_cancelToken.isCancelled) throw _cancelToken.cancelError!;
    } catch (e) {
      if (_status == DownloadStatus.downloading) {
        _status = DownloadStatus.failDownload;
      }
      onDone(e);
      return;
    }
    _status = DownloadStatus.completed;
    onDone();
  }

  Future<void> _save(
    File file,
    int offset,
    Response<ResponseBody> response,
  ) async {
    final data = response.data!;
    int received = 0;
    int total;
    // Validate before opening the file. A 200 response ignores Range and
    // replaces the prefix; a 416 response body is never media.
    if (response.statusCode == 416) {
      await data.stream.listen(null).cancel();
      final range = response.headers.value('content-range')?.trim() ?? '';
      final size = int.tryParse(_unsatisfied.firstMatch(range)?[1] ?? '');
      if (offset > 0 && size == offset) return;
      if (size != null &&
          size > 0 &&
          size < offset &&
          !_cancelToken.isCancelled) {
        await file.tryDel();
      }
      throw StateError('Unsatisfied download range');
    }

    try {
      final range = response.headers.value('content-range')?.trim() ?? '';
      total = data.contentLength;
      if (response.statusCode == 206 || range.isNotEmpty) {
        final match = _partial.firstMatch(range);
        if (match == null) throw const FormatException('Invalid Content-Range');
        final start = int.parse(match[1]!);
        final end = int.parse(match[2]!);
        final size = int.parse(match[3]!);
        // We requested the entire remaining suffix, not just any subrange.
        if ((start != 0 && (start != offset || response.statusCode != 206)) ||
            start > end ||
            end != size - 1 ||
            (total >= 0 && total != size - start)) {
          throw StateError('Unexpected download range');
        }
        received = start;
        total = size;
      }
    } catch (_) {
      await data.stream.listen(null).cancel();
      rethrow;
    }

    IOSink? sink;
    int? last;
    try {
      await for (final chunk in data.stream) {
        if (_cancelToken.isCancelled) throw _cancelToken.cancelError!;
        if (chunk.isEmpty) continue;
        if (total >= 0 && chunk.length > total - received) {
          throw StateError('Excess download data');
        }
        // Don't truncate an existing download on an empty or cancelled reply.
        if (sink == null) {
          if (received == 0) onReceiveProgress?.call(0, total < 0 ? 0 : total);
          sink = file.openWrite(
            mode: received == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
          );
        }
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (last != now) {
          last = now;
          onReceiveProgress?.call(received, total < 0 ? 0 : total);
        }
      }
    } finally {
      await sink?.close();
    }
    if (sink == null || (total >= 0 && received != total)) {
      throw StateError('Incomplete download');
    }
    if (total < 0) onReceiveProgress?.call(0, received);
  }

  Future<void> cancel({required bool isDelete}) {
    if (!isDelete && _status == DownloadStatus.downloading) {
      _status = DownloadStatus.pause;
    }
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel();
    }
    return task;
  }
}
