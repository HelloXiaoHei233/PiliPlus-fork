import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';

/// A dedicated client, never the authenticated app client. Override the
/// application's optional debug certificate override for this trust boundary.
class SbModelDownload {
  static const hosts = {
    'github.com',
    'release-assets.githubusercontent.com',
    'objects.githubusercontent.com',
  };
  static bool allowed(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      hosts.contains(uri.host);

  static HttpClient _client() => HttpClient()
    ..badCertificateCallback = null
    ..connectionTimeout = const Duration(seconds: 15)
    ..autoUncompress = false;

  static Future<String> manifest(Uri uri) async {
    // GitHub serves JSON with Content-Encoding: gzip. Enforce the size
    // limit on decoded bytes, not on the much smaller wire representation.
    final client = _client()..autoUncompress = true;
    const limit = Duration(seconds: 15);
    try {
      final req = await client.getUrl(uri).timeout(limit);
      req.followRedirects = false;
      final response = await req.close().timeout(limit);
      if (response.statusCode != 200)
        throw HttpException('无法读取更新清单（${response.statusCode}）');
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(limit)) {
        if (data.length + chunk.length > 65536)
          throw const FormatException('模型清单过大');
        data.add(chunk);
      }
      return utf8.decode(data.takeBytes());
    } finally {
      client.close(force: true);
    }
  }

  static Future<Map<String, dynamic>> readManifest(Uri uri) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(await manifest(uri));
    } on FormatException {
      throw const FormatException('模型更新清单格式无效');
    } on IOException {
      throw const FormatException('暂时无法检查更新');
    } on TimeoutException {
      throw const FormatException('暂时无法检查更新');
    }
    if (decoded is! Map<String, dynamic> || decoded['schema'] != 1) {
      throw const FormatException('模型更新清单格式无效');
    }
    return decoded;
  }

  static bool customAllowed(Uri uri, {required bool requireHttps}) =>
      (uri.scheme == 'https' || (!requireHttps && uri.scheme == 'http')) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty;

  static Future<void> customAsset(
    Uri uri,
    File file,
    int limit,
    Future<void> cancelled,
    void Function(int, int) progress,
  ) => _download(uri, file, limit, cancelled, progress, custom: true);

  static Future<void> asset(
    Uri uri,
    File file,
    int size,
    Future<void> cancelled,
    void Function(int, int) progress,
  ) => _download(uri, file, size, cancelled, progress, custom: false);

  static Future<void> _download(
    Uri uri,
    File file,
    int size,
    Future<void> cancelled,
    void Function(int, int) progress, {
    required bool custom,
  }) async {
    final client = _client();
    var requireHttps = uri.isScheme('https');
    const timeout = Duration(seconds: 45);
    var done = false;
    unawaited(
      cancelled.then((_) {
        if (!done) client.close(force: true);
      }),
    );
    try {
      for (int redirects = 0; redirects <= 5; redirects++) {
        if (!(custom
            ? customAllowed(uri, requireHttps: requireHttps)
            : allowed(uri))) {
          throw const FormatException('模型下载地址无效');
        }
        if (uri.isScheme('https')) requireHttps = true;
        final request = await client.getUrl(uri).timeout(timeout);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.followRedirects = false;
        final response = await request.close().timeout(timeout);
        if (response.isRedirect) {
          final next = response.headers.value(HttpHeaders.locationHeader);
          if (next == null) throw const FormatException('模型跳转地址无效');
          await response.listen(null).cancel();
          uri = uri.resolve(next);
          continue;
        }
        if (response.statusCode != 200)
          throw HttpException('无法下载模型（${response.statusCode}）');
        final total = custom ? response.contentLength : size;
        if (custom && total > size) throw const FormatException('模型压缩包过大');
        if (!custom &&
            response.contentLength >= 0 &&
            response.contentLength != size) {
          throw const FormatException('模型包大小与清单不符');
        }
        int count = 0;
        final output = await file.open(mode: FileMode.write);
        try {
          await for (final bytes in response.timeout(timeout)) {
            count += bytes.length;
            if (count > size) {
              throw FormatException(custom ? '模型压缩包过大' : '模型包超出声明大小');
            }
            await output.writeFrom(bytes);
            progress(count, total);
          }
          if (count == 0 || (total >= 0 && count != total)) {
            throw const FormatException('模型包不完整');
          }
        } finally {
          await output.close();
        }
        return;
      }
      throw const FormatException('模型下载跳转过多');
    } finally {
      done = true;
      client.close(force: true);
    }
  }
}

/// Check actual emitted bytes before passing them to the file writer.
class SbLimitedOutput extends OutputFileStream {
  final int limit;
  SbLimitedOutput(String file, this.limit)
    : super.withFileHandle(FileHandle(file, mode: FileAccess.write));
  void _check(int count) {
    if (count > limit - length) throw ArchiveLimitException('模型解压体积超出限制');
  }

  @override
  void writeByte(int value) {
    _check(1);
    super.writeByte(value);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _check(end - start);
    super.writeRange(bytes, start, end);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _check(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }
}
