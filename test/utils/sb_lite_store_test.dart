import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/services/sponsor_block/sb_lite_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_download.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'model manifest distinguishes gzip, bad JSON and a missing source',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        final response = request.response;
        if (request.uri.path == '/missing') {
          response.statusCode = 404;
        } else {
          final text = switch (request.uri.path) {
            '/bad' => '<html>not json</html>',
            '/large' => ' ' * 66000 + '{"schema":1,"revision":0}',
            _ => '{"schema":1,"revision":0}',
          };
          response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
          response.add(gzip.encode(utf8.encode(text)));
        }
        await response.close();
      });
      Future<Map<String, dynamic>> read(String route) =>
          SbModelDownload.readManifest(
            Uri.http('127.0.0.1:${server.port}', route),
          );
      expect((await read('/stable.json'))['revision'], 0);
      for (final route in ['/bad', '/large', '/missing']) {
        await expectLater(
          read(route),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              route == '/missing' ? '暂时无法检查更新' : '模型更新清单格式无效',
            ),
          ),
        );
      }
    },
  );

  test('only approved HTTPS hops are followed', () {
    for (final url in [
      'http://github.com/file',
      'https://github.com.example.org',
      'https://github.com:444/file',
    ]) {
      expect(SbModelDownload.allowed(Uri.parse(url)), isFalse);
    }
    expect(
      SbModelDownload.allowed(
        Uri.parse('https://release-assets.githubusercontent.com/file'),
      ),
      isTrue,
    );
  });
  test(
    'actual output is bounded even if the advertised file size was smaller',
    () async {
      final root = await Directory.systemTemp.createTemp('lite-limit-');
      addTearDown(() => root.delete(recursive: true));
      final output = SbLimitedOutput('${root.path}/test', 4);
      try {
        output.writeBytes([1, 2, 3]);
        expect(() => output.writeBytes([4, 5]), throwsFormatException);
        expect(output.length, 3);
      } finally {
        await output.close();
      }
    },
  );
  test(
    'corrupt, missing and failing releases fall back persistently to last good',
    () async {
      final root = await Directory.systemTemp.createTemp('lite-rollback-');
      addTearDown(() => root.delete(recursive: true));
      final store = SbLiteStore(root.path);
      Future<SbLiteRelease> publish(int n) async {
        final stage = await Directory('${root.path}/stage').create();
        for (final name in SbLiteStore.files) {
          await File('${stage.path}/$name').writeAsString('model-$n');
        }
        await store.publish(stage, n, 'a' * 64);
        return (await store.active())!;
      }

      final good = await publish(1);
      await store.confirm(good.key);
      await File('${root.path}/lite.json').writeAsString('{');
      expect((await SbLiteStore(root.path).active())?.key, good.key);
      final b = await publish(2);
      final stale = 'lite:r2:${"b" * 64}';
      await store.confirm(stale);
      expect(await store.reject(stale), isFalse);
      expect((await store.active())!.key, b.key);
      await File('${b.directory}/release.json').writeAsString('{');
      expect((await store.active())!.key, good.key);
      final c = await publish(3);
      await File('${c.directory}/sensevoice_cmvn.json').delete();
      expect((await store.active())!.key, good.key);
      await publish(4);
      final e = await publish(5);
      expect(await store.reject(e.key), isTrue);
      expect((await SbLiteStore(root.path).active())!.key, good.key);
      expect(await store.newer(5), isFalse);
      await store.reset();
      expect(await store.active(), isNull);
    },
  );
}
