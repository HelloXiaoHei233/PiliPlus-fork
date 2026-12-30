import 'dart:io';

import 'package:PiliPlus/services/sponsor_block/sb_custom_store.dart';
import 'package:PiliPlus/services/sponsor_block/sb_lite_store.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory home;
  late SbCustomStore slots;
  late int tier;
  setUp(() async {
    home = await Directory.systemTemp.createTemp('sb-upgrade-');
    slots = SbCustomStore(home.path);
    tier = 1;
  });
  tearDown(() => home.delete(recursive: true));
  Future<Directory> seed(String name, {String? id}) async {
    final dir = await Directory('${home.path}/$name').create();
    for (final f in SbLiteStore.files) {
      await File('${dir.path}/$f').writeAsString(name);
    }
    if (id != null) await File('${dir.path}/custom.id').writeAsString(id);
    return dir;
  }

  Future<void> boot() => slots.recover(
    fullSelected: tier == 1,
    selectCustom: () async {
      tier = 3;
    },
  );

  for (final old in [0, 1, 2]) {
    test(
      'offline Full migration keeps selection $old and identity on restart',
      () async {
        tier = old;
        final src = await seed('v1_full');
        await File('${src.path}/custom.url')
            .writeAsString('https://example.org/wrong');
        await boot();
        final id = (await slots.readId())!;
        expect(tier, old == 1 ? 3 : old);
        expect(await slots.officialOrigin, isTrue);
        expect(await slots.readUrl(), isNull);
        expect(await slots.hasLegacy, isFalse);
        expect(await src.exists(), isFalse);
        await boot();
        expect(await slots.readId(), id);
        final zip = await slots.export(home.path, id);
        expect(
          ZipDecoder()
              .decodeBytes(await zip.readAsBytes())
              .files
              .map((f) => f.name),
          unorderedEquals(SbLiteStore.files),
        );
        await slots.delete(id);
        await boot();
        expect(await slots.readId(), isNull);
      },
    );
  }

  test(
    'legacy identity and URL survive preference failure and recovery',
    () async {
      final live = await seed('v1_full', id: 'old-id');
      await seed('v1_full_previous');
      const url = 'https://example.org/old.zip';
      await File('${live.path}/custom.url').writeAsString(url);
      await expectLater(
        slots.recover(
          fullSelected: true,
          selectCustom: () async {
            throw StateError('prefs');
          },
        ),
        throwsStateError,
      );
      await boot();
      expect(tier, 3);
      expect(await slots.readId(), 'old-id');
      expect(await slots.readUrl(), url);
      expect(await slots.officialOrigin, isFalse);
      expect(await slots.hasLegacy, isTrue);
      await slots.discardLegacy('old-id');
      await boot();
      expect(await slots.hasLegacy, isFalse);
      expect(await slots.readId(), 'old-id');
    },
  );

  test('resume a directory switch before the preference commit', () async {
    final moved = await seed('custom', id: 'stable');
    await File('${moved.path}/migrate-selection').writeAsString('1');
    await seed('custom_rollback', id: 'prior');
    await boot();
    expect(tier, 3);
    expect(await slots.readId(), 'stable');
    expect(await Directory('${home.path}/custom_rollback').exists(), isFalse);
  });

  test(
    'recovery uses complete rollback, never staging or incomplete main',
    () async {
      await seed('v1_full_staging');
      await seed('custom_staging', id: 'unverified');
      await Directory('${home.path}/v1_full').create();
      await seed('v1_full_previous');
      await boot();
      expect(tier, 3);
      expect(
        await File('${slots.directory}/sponsor_head.onnx').readAsString(),
        'v1_full_previous',
      );
      await slots.delete((await slots.readId())!);
      await seed('custom_rollback', id: 'good');
      await Directory(slots.directory).create();
      await boot();
      expect(await slots.readId(), 'good');
      expect(await slots.hasLegacy, isFalse);
    },
  );

  test(
    'orphaned previous is recoverable but does not resurrect a deletion',
    () async {
      tier = 0;
      await seed('v1_full_previous');
      await boot();
      await boot();
      expect(await slots.hasLegacy, isTrue);
      expect(await slots.readId(), isNull);
      expect(tier, 0);
      await slots.discardLegacy(null);
      await boot();
      expect(await slots.hasLegacy, isFalse);
    },
  );

  test(
    'unresolved conflict survives switch, stale approval and restart',
    () async {
      await seed('custom', id: 'existing');
      await seed('v1_full');
      await seed('v1_full_previous');
      await boot();
      expect(tier, 1);
      expect(await slots.readId(), 'existing');
      final zip = await slots.exportLegacy(home.path);
      expect(
        ZipDecoder()
            .decodeBytes(await zip.readAsBytes())
            .findFile('sponsor_head.onnx')!
            .content,
        'v1_full'.codeUnits,
      );
      tier = 2;
      await boot();
      await expectLater(slots.discardLegacy('stale'), throwsFormatException);
      await expectLater(
        slots.adoptLegacy(
          'stale',
          fullSelected: false,
          selectCustom: () async {},
        ),
        throwsFormatException,
      );
      expect(await slots.hasLegacy, isTrue);
      await slots.discardLegacy('existing');
      await boot();
      expect(await slots.hasLegacy, isFalse);
      expect(await slots.readId(), 'existing');
      expect(tier, 2);
    },
  );

  test(
    'explicit adoption: recover both copies on preference error, then retry',
    () async {
      await seed('custom', id: 'existing');
      await seed('v1_full');
      await boot();
      await expectLater(
        slots.adoptLegacy(
          'existing',
          fullSelected: true,
          selectCustom: () async {
            throw StateError('prefs');
          },
        ),
        throwsStateError,
      );
      expect(await slots.readId(), 'existing');
      expect(await slots.hasLegacy, isTrue);
      await boot();
      expect(await slots.legacyOfficial, isTrue);
      expect(await slots.legacyId, isNull);
      await slots.adoptLegacy(
        'existing',
        fullSelected: true,
        selectCustom: () async {
          tier = 3;
        },
      );
      expect(await slots.officialOrigin, isTrue);
      final id = await slots.readId();
      expect(id, isNot('existing'));
      expect(tier, 3);
      await boot();
      expect(await slots.readId(), id);
      expect(await slots.hasLegacy, isFalse);
    },
  );

  test(
    'deleting custom during conflict is not consent to adopt Full',
    () async {
      await seed('custom', id: 'existing');
      await seed('v1_full');
      await boot();
      await slots.delete('existing');
      await boot();
      expect(tier, 1);
      expect(await slots.hasLegacy, isTrue);
      expect(await slots.readId(), isNull);
      await slots.discardLegacy(null);
      await boot();
      expect(await slots.hasLegacy, isFalse);
    },
  );

  test('separate legacy custom, replace only by consent, export offline and delete', () async {
    final temp = await Directory.systemTemp.createTemp('sb-custom-');
    addTearDown(() => temp.delete(recursive: true));
    final root = temp.path;
    final store = SbCustomStore(root);
    Future<Directory> stage(String name) async {
      final dir = await Directory('$root/$name').create();
      for (final f in SbLiteStore.files) {
        await File('${dir.path}/$f').writeAsString(name);
      }
      return dir;
    }

    final old = await stage('v1_full');
    await File('${old.path}/custom.id').writeAsString('legacy');
    await stage('v1_full_previous');
    bool selected = false;
    await store.recover(
      fullSelected: true,
      selectCustom: () async {
        selected = true;
      },
    );
    expect(selected, isTrue);
    expect(await store.readId(), 'legacy');
    expect(await store.readUrl(), isNull);
    expect(
      await File('$root/v1_full/sponsor_head.onnx').readAsString(),
      'v1_full_previous',
    );
    final next = await stage('next');
    await expectLater(
      store.publish(next, activate: () async {}),
      throwsFormatException,
    );
    await expectLater(
      store.publish(
        next,
        replaceId: 'legacy',
        activate: () async {
          throw StateError('selection write');
        },
      ),
      throwsStateError,
    );
    expect(await store.readId(), 'legacy');
    const link = 'https://example.org/weights.zip?rev=7';
    await store.publish(
      next,
      url: link,
      replaceId: 'legacy',
      activate: () async {},
    );
    expect(await store.readUrl(), link);
    final id = (await store.readId())!;
    expect(id, isNot('legacy'));
    final zip = await store.export(root, id);
    final archive = ZipDecoder().decodeBytes(
      await zip.readAsBytes(),
      verify: true,
    );
    expect(
      archive.files.map((f) => f.name),
      unorderedEquals(SbLiteStore.files),
    );
    expect(archive.findFile('sponsor_head.onnx')!.content, 'next'.codeUnits);
    await expectLater(store.delete('legacy'), throwsFormatException);
    await store.delete(id);
    expect(await store.readId(), isNull);
    expect(await store.readUrl(), isNull);
    expect(await File('$root/v1_full/sponsor_head.onnx').exists(), isTrue);
    expect(await zip.exists(), isTrue);
  });
}
