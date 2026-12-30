import 'dart:async';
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

  test(
    'custom downloads bound declared and chunked sizes before writing',
    () async {
      final root = await Directory.systemTemp.createTemp('sb-custom-limit-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
        await root.delete(recursive: true);
      });
      server.listen((request) async {
        final res = request.response;
        if (request.uri.path == '/redirect') {
          await res.redirect(Uri.parse('/valid'));
          return;
        }
        if (request.uri.path == '/large') res.contentLength = 5;
        res.add([1, 2, 3]);
        if (request.uri.path != '/valid') res.add([4, 5]);
        await res.close();
      });
      final cancel = Completer<void>();
      Future<void> fetch(String route, File dest) =>
          SbModelDownload.customAsset(
            Uri.http('127.0.0.1:${server.port}', route),
            dest,
            4,
            cancel.future,
            (_, _) {},
          );
      final file = File('${root.path}/model.zip');
      await expectLater(fetch('/large', file), throwsFormatException);
      expect(file.existsSync(), isFalse);
      await expectLater(fetch('/stream', file), throwsFormatException);
      expect(await file.length(), lessThanOrEqualTo(4));
      await fetch('/redirect', file);
      expect(await file.readAsBytes(), [1, 2, 3]);
      expect(
        SbModelDownload.customAllowed(
          Uri.parse('http://a.example/model'),
          requireHttps: true,
        ),
        isFalse,
      );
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
    'a bundled revision excludes obsolete installs and fallback candidates',
    () async {
      final root = await Directory.systemTemp.createTemp('sb-floor-');
      addTearDown(() => root.delete(recursive: true));
      final old = SbLiteStore(root.path);
      Future<void> publish(int n) async {
        final stage = await Directory('${root.path}/stage').create();
        for (final name in SbLiteStore.files) {
          await File('${stage.path}/$name').writeAsString('r$n');
        }
        await old.publish(stage, n, 'a' * 64);
      }

      await publish(1);
      final good = (await old.active())!;
      await old.confirm(good.key);
      final current = SbLiteStore(root.path, bundledThrough: 1);
      expect(await current.active(), isNull);
      expect(await current.newer(1), isFalse);
      expect(await current.newer(2), isTrue);
      await publish(2);
      final newer = (await current.active())!;
      expect(newer.revision, 2);
      expect(await current.reject(good.key), isFalse);
      expect(await current.reject(newer.key), isTrue);
      expect(await current.active(), isNull);
      expect(await current.newer(2), isFalse);
      expect(await current.newer(3), isTrue);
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
