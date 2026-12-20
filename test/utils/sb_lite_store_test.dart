import 'dart:io';

import 'package:PiliPlus/services/sponsor_block/sb_lite_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_model_download.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
