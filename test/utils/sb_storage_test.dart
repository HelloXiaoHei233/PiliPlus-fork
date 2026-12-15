import 'dart:io';

import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/sponsor_block/sb_archive_codec.dart';
import 'package:PiliPlus/services/sponsor_block/sb_database.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  final store = SbDatabase.instance;
  late Directory sandbox;
  late Database db;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    sandbox = await Directory.systemTemp.createTemp('piliplus-sb-');
    appSupportDirPath = sandbox.path;
    tmpDirPath = sandbox.path;
    db = await store.database;
  });

  tearDownAll(() async {
    await db.close();
    await sandbox.delete(recursive: true);
  });

  Future<List<SegmentItemModel>> query(String bv, {bool single = true}) =>
      store.querySegments(bvid: bv, cid: 600, singlePart: single);

  test(
    'empty scans round trip in both backups, not in shared markers',
    () async {
      const bv = 'BVempty';
      const key = 'lite:10:20';
      Future<bool> done({int cid = 601, String model = key}) =>
          store.isAiScanComplete(bvid: bv, cid: cid, modelKey: model);
      expect(await db.getVersion(), 2);
      for (final full in [false, true]) {
        await store.markAiScanComplete(bvid: bv, cid: 601, modelKey: key);
        final file = await SbArchiveCodec.exportHybridZip(includeLegacy: full);
        await store.deleteVideoAiSegments(bv, 601);
        expect(await done(), isFalse);
        final restored = await SbArchiveCodec.importArchiveFile(file.path);
        expect(restored.restoredScans, 1);
        expect(await done(), isTrue);
        expect(await done(cid: 602), isFalse);
        expect(await done(model: 'full'), isFalse);
        expect(await store.querySegments(bvid: bv, cid: 601), isEmpty);
        expect(
          (await SbArchiveCodec.importArchiveFile(file.path)).restoredScans,
          0,
        );
      }
      final shared = await SbArchiveCodec.exportHybridZip(
        includeLegacy: false,
        includeScans: false,
      );
      await store.deleteVideoAiSegments(bv, 601);
      await SbArchiveCodec.importArchiveFile(shared.path);
      expect(await done(), isFalse);
    },
  );

  Future<File> archiveWith(String extraName, String extra) async {
    final file = File('${sandbox.path}/mixed.zip');
    final zip = ZipFileEncoder()..create(file.path);
    final csv = File('${sandbox.path}/first.csv');
    await csv.writeAsString(
      'videoID,startTime,endTime,UUID,category,cid\n'
      'BVmixed,1,5,mixed,sponsor,600\n'
      'BVmixed,5,2,invalid,sponsor,600\n',
    );
    final second = File('${sandbox.path}/$extraName');
    await second.writeAsString(extra);
    await zip.addFile(csv);
    await zip.addFile(second);
    await zip.close();
    return file;
  }

  test('bad scan history rejects the ZIP before any CSV commit', () async {
    final file = await archiveWith('scan_state.jsonl', '{"bvid":""}\n');
    await expectLater(
      SbArchiveCodec.importArchiveFile(file.path),
      throwsFormatException,
    );
    expect(await query('BVmixed'), isEmpty);
  });

  test(
    'later CSV failure reports the committed batch and notifies readers',
    () async {
      final events = <SbDataChange>[];
      final subscription = store.changes.listen(events.add);
      addTearDown(subscription.cancel);
      final file = await archiveWith('second.csv', 'invalidHeader\n');
      await expectLater(
        SbArchiveCodec.importArchiveFile(file.path),
        throwsA(
          isA<SbPartialImport>()
              .having((e) => e.summary.importedCount, 'merged', 1)
              .having((e) => e.summary.skippedCount, 'skipped', 1)
              .having((e) => e.cause, 'cause', isA<FormatException>()),
        ),
      );
      expect(events, [SbDataChange.imported]);
      expect((await query('BVmixed')).single.uuid, 'mixed');
      await store.clearSegmentsBySource(SbSegmentSource.aiCache.code);
      expect(events.skip(1), [SbDataChange.clearing, SbDataChange.clearedAi]);
      expect(await query('BVmixed'), hasLength(1));
    },
  );

  test(
    'a failure after a 4000-row commit reports only committed rows',
    () async {
      final csv = File('${sandbox.path}/large.csv');
      final rows = StringBuffer(
        'videoID,startTime,endTime,UUID,category,cid\n',
      );
      for (var i = 0; i < 4001; i++) {
        rows.writeln('BVbatch,1,2,row$i,sponsor,600');
      }
      await csv.writeAsString(rows.toString());
      await expectLater(
        SbArchiveCodec.importArchiveFile(
          csv.path,
          onProgress: (count, _) {
            if (count == 4000) throw const FileSystemException('interrupted');
          },
        ),
        throwsA(
          isA<SbPartialImport>().having(
            (e) => e.summary.importedCount,
            'committed',
            4000,
          ),
        ),
      );
      expect(await query('BVbatch'), hasLength(4000));
    },
  );

  test('invalid explicit values never become generic skip markers', () async {
    final csv = File('${sandbox.path}/invalid.csv');
    await csv.writeAsString(
      'videoID,startTime,endTime,UUID,category,cid,actionType\n'
      'BVbad,invalid,10,i1,sponsor,11,skip\n'
      'BVbad,0,10,i2,sponsor,broken,skip\n'
      'BVbad,10,20,i3,sponsor,11,unknown\n'
      'BVbad,10,20,i4,sponsor,,\n',
    );
    final summary = await SbArchiveCodec.importArchiveFile(csv.path);
    expect(summary.skippedCount, 3);
    expect((await query('BVbad')).single.uuid, 'i4');
  });

  test('only an edited borrowed row links the current and old CIDs', () async {
    final csv = File('${sandbox.path}/sponsorTimes.csv');
    await csv.writeAsString(
      'videoID,startTime,endTime,UUID,category,cid,source\n'
      'BVx,10,30,x1,sponsor,500,0\n'
      'BVx,300,340,x2,sponsor,500,0\n'
      'BVy,10,30,y1,selfpromo,600,2\n'
      'BVy,300,340,y2,sponsor,500,0\n',
    );
    await SbArchiveCodec.importArchiveFile(csv.path);
    final old = (await query('BVx')).firstWhere((e) => e.uuid == 'x1');
    await store.editSegment(
      bvid: 'BVx',
      cid: 600,
      durationMs: 600000,
      item: old,
      replacement: SegmentItemModel.fromNormalizedJson(old.toJson())
        ..category = SegmentType.selfpromo.name
        ..source = SbSegmentSource.manual.code,
      valid: () => true,
    );
    expect((await query('BVx')).map((e) => e.uuid), ['x1', 'x2']);
    expect((await query('BVx', single: false)).single.uuid, 'x1');
    expect((await query('BVy')).single.uuid, 'y1');

    final backup = await SbArchiveCodec.exportHybridZip(includeLegacy: false);
    await db.delete('segments', where: 'bvid = ?', whereArgs: ['BVx']);
    await SbArchiveCodec.importArchiveFile(backup.path);
    await SbArchiveCodec.importArchiveFile(csv.path);
    final restored = await query('BVx');
    expect(restored.map((e) => e.uuid), ['x1', 'x2']);
    expect(restored.first.category, 'selfpromo');
    await db.insert('segments', {
      'uuid': 'conflict',
      'bvid': 'BVx',
      'cid': 700,
      'category': 0,
      'start_ms': 7000,
      'end_ms': 11000,
      'source': 1,
    });
    expect((await query('BVx')).single.uuid, 'x1');
  });

  test(
    'manual edits survive a delayed save and superseded jobs cannot write',
    () async {
      const bv = 'BVjob';
      final live = await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        persistToDb: false,
        segments: [
          SbPredictedSegment(
            category: SegmentType.sponsor,
            startSec: 10,
            endSec: 30,
            confidence: 0.96,
          ),
        ],
      );
      final edited = SegmentItemModel.fromNormalizedJson(live.single.toJson())
        ..source = SbSegmentSource.manual.code
        ..category = SegmentType.selfpromo.name;
      await store.editSegment(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        item: live.single,
        replacement: edited,
        valid: () => true,
      );
      final saved = await store.persistLiveSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        items: live,
      );
      expect(saved, isEmpty);
      expect((await query(bv)).single.category, 'selfpromo');
      await expectLater(
        store.deleteVideoAiSegments(bv, 600, valid: () => false),
        throwsA(isA<SbWriteSuperseded>()),
      );
      expect((await query(bv)).single.source, SbSegmentSource.manual.code);
    },
  );
}
