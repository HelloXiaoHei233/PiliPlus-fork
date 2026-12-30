import 'dart:convert';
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

  test(
    'partial AI snapshots survive until a complete result replaces them',
    () async {
      const bv = 'BVpartial';
      SbPredictedSegment segment(double start, double end) =>
          SbPredictedSegment(
            category: SegmentType.sponsor,
            startSec: start,
            endSec: end,
            confidence: 0.9,
          );

      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [segment(10, 20)],
      );
      final partial = await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [segment(40, 50)],
        partial: true,
      );
      expect(partial.single.source, SbSegmentSource.aiPartial.code);
      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [segment(100, 110)],
        partial: true,
      );
      final partialRows = (await query(bv))
          .where((item) => item.source == SbSegmentSource.aiPartial.code)
          .toList();
      expect(
        partialRows.map((item) => item.segment[0]),
        containsAll([40000, 100000]),
      );
      expect(
        (await query(bv)).map((item) => item.source),
        containsAll([
          SbSegmentSource.aiCache.code,
          SbSegmentSource.aiPartial.code,
        ]),
      );
      expect(
        await store.isAiScanComplete(
          bvid: bv,
          cid: 600,
          modelKey: 'profile-v1',
        ),
        isFalse,
      );

      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: const [],
      );
      expect(await query(bv), isEmpty);
    },
  );

  const hit = SbPredictedSegment(
    category: SegmentType.sponsor,
    startSec: 10,
    endSec: 20,
    confidence: 0.9,
  );
  test(
    'older ZIP and SQLite cannot revert an edited manual category',
    () async {
      const bv = 'BVkeepManual';
      final item = (await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [hit],
      )).single;
      await store.updateSegmentCategory(item.uuid, SegmentType.sponsor);
      final old = (await query(bv)).single;
      final zip = await SbArchiveCodec.exportHybridZip(includeLegacy: false);
      final snapshot = File('${sandbox.path}/before-edit.db');
      await db.execute('VACUUM INTO ?', [snapshot.path]);
      await store.editSegment(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        item: old,
        valid: () => true,
        replacement: SegmentItemModel.fromNormalizedJson(old.toJson())
          ..category = SegmentType.outro.name,
      );
      for (final file in [zip, snapshot]) {
        final summary = await SbArchiveCodec.importArchiveFile(file.path);
        expect(summary.keptLocalCount, 1);
        expect((await query(bv)).single.category, 'outro');
      }
    },
  );

  test('manual conflicts compare six fields, not rounded metadata', () async {
    final csv = File('${sandbox.path}/manual.csv');
    const header =
        'uuid,bvid,cid,start_ms,end_ms,category,action_type,source,duration_ms,confidence,origin_cid,created_at\n';
    await csv.writeAsString(
      '${header}manual-b,bvcase,600,1000,3000,sponsor,mute,2,0,0.87966,,15\n',
    );
    await SbArchiveCodec.importArchiveFile(csv.path);
    // Simulate an older SQLite snapshot with a lower-case prefix.
    await db.update(
      'segments',
      {'bvid': 'bvcase'},
      where: 'uuid=?',
      whereArgs: ['manual-b'],
    );
    await csv.writeAsString(
      '${header}manual-b,BVcase,600,1000,3000,sponsor,mute,2,80000,0.8797,400,17\n'
      'manual-b,BVcase,600,1000,3000,sponsor,mute,2,98000,0.8,300,14\n'
      'manual-b,BVother,600,1000,3000,sponsor,mute,2,,,,\n'
      'manual-b,BVcase,601,1000,3000,sponsor,mute,2,,,,\n'
      'manual-b,BVcase,600,1001,3000,sponsor,mute,2,,,,\n'
      'manual-b,BVcase,600,1000,3001,sponsor,mute,2,,,,\n'
      'manual-b,BVcase,600,1000,3000,intro,mute,2,,,,\n'
      'manual-b,BVcase,600,1000,3000,sponsor,skip,2,,,,\n'
      'manual-b,BVcase,600,1000,3000,sponsor,mute,0,,,,\n'
      'broken,BVcase,600,1000,3000,unknown,mute,2,,,,\n',
    );
    final result = await SbArchiveCodec.importArchiveFile(csv.path);
    expect(result.importedCount, 2);
    expect(result.manualCount, 2);
    expect(result.keptLocalCount, 6);
    expect(result.skippedCount, 2);
    final row = (await db.query(
      'segments',
      where: 'uuid=?',
      whereArgs: ['manual-b'],
    )).single;
    expect(row['origin_cid'], 400);
    expect(row['duration_ms'], 80000);
    expect(row['confidence'], 0.87966);
    expect(row['created_at'], 15);
    expect(row['bvid'], 'BVcase');
  });

  for (final (name, key) in const [
    ('uuid', ', PRIMARY KEY(uuid))'),
    ('pair', ', PRIMARY KEY(uuid,source))'),
    ('legacy', ')'),
    ('compound', ', PRIMARY KEY(uuid,created_at)) WITHOUT ROWID'),
  ]) {
    test(
      'snapshot validates before selection and normalizes BV: $name',
      () async {
        final file = File('${sandbox.path}/dirty-$name.db');
        final other = await openDatabase(file.path);
        final bv = 'BV${name}AbC';
        await other.execute("""CREATE TABLE segments(
        uuid TEXT, bvid TEXT, cid INT, start_ms INT, end_ms INT,
        category INT, action_type INT, duration_ms INT, votes INT,
        source INT, confidence REAL, created_at INT$key""");
        if (name == 'legacy' || name == 'compound') {
          await other.execute("""INSERT INTO segments VALUES
          ('good-$name','$bv',600,1,2,1.5,0,0,1,0,NULL,0)""");
        }
        await other.execute("""INSERT INTO segments VALUES
        ('good-$name',char(9)||' bv${name}AbC '||char(160),600,1,2,0,0,NULL,NULL,0,NULL,1),
        ('ai-$name',' bv${name}AbC ',600,3,3,0,0,0,1,1,0.9,1),
        ('mixed-$name',' Bv${name}AbC ',600,1,2,0,0,0,1,0,NULL,1),
        ('null-$name',NULL,600,1,2,0,0,0,1,0,NULL,1),
        ('time-$name','$bv',600,3,2,0,0,0,1,1,NULL,1),
        ('cat-$name','$bv',600,1,2,1.5,0,0,1,0,NULL,1),
        ('act-$name','$bv',600,1,2,0,999,0,1,4,NULL,1),
        ('cid-$name','$bv',-1,1,2,0,0,0,1,0,NULL,1),
        ('votes-$name','$bv',600,1,2,0,0,0,'bad',2,NULL,1),
        (' ', '$bv',600,1,2,0,0,0,1,0,NULL,1)""");
        if (name == 'uuid') {
          await other.execute("""INSERT INTO segments VALUES
          (NULL,'$bv',600,1,2,0,0,0,1,0,NULL,1)""");
        }
        await other.close();
        final result = await SbArchiveCodec.importArchiveFile(file.path);
        expect(result.importedCount, 3);
        expect(result.skippedCount, name == 'pair' ? 7 : 8);
        expect(result.keptLocalCount, 0);
        expect(
          (await query(bv)).map((s) => s.uuid),
          unorderedEquals(['good-$name', 'ai-$name']),
        );
        expect((await query('Bv${name}AbC')).single.uuid, 'mixed-$name');
      },
    );
  }

  test(
    'scan aliases keep newest completion, counting each changed key once',
    () async {
      final file = File('${sandbox.path}/alias.db');
      final other = await openDatabase(file.path);
      await other.execute("""CREATE TABLE segments(
      uuid TEXT PRIMARY KEY, bvid TEXT, cid INT, start_ms INT, end_ms INT,
      category INT, action_type INT, duration_ms INT, votes INT,
      source INT, confidence REAL, created_at INT)""");
      await other.execute("""CREATE TABLE scan_state(
      bvid TEXT,cid INT,model_key TEXT,completed_at INT)""");
      await other.execute("""INSERT INTO scan_state VALUES
      (' bvaBc ',1,'k',300),('BVaBc',1,'k',200),
      ('BVaBc',2,'k',200),(' bvaBc ',2,'k',300),
      (' bvaBc ',3,'k',400),('BVaBc',2,'k','bad')""");
      await other.close();
      await db.execute("""INSERT INTO scan_state VALUES
      ('BVaBc',1,'k',150),('BVaBc',3,'k',600)""");
      expect(
        (await SbArchiveCodec.importArchiveFile(file.path)).restoredScans,
        2,
      );
      expect(
        (await SbArchiveCodec.importArchiveFile(file.path)).restoredScans,
        0,
      );
      expect(
        await store.isAiScanComplete(bvid: 'bvaBc', cid: 2, modelKey: 'k'),
        isTrue,
      );
      final rows = await db.query(
        'scan_state',
        where: 'model_key=?',
        whereArgs: ['k'],
        orderBy: 'cid',
      );
      expect(rows.map((row) => row['completed_at']), [300, 300, 600]);
    },
  );

  test('composite-key snapshots can be imported without rowid', () async {
    final source = File('${sandbox.path}/composite.db');
    final other = await openDatabase(source.path);
    await other.execute("""CREATE TABLE segments(
      uuid TEXT, bvid TEXT, cid INT, start_ms INT, end_ms INT,
      category INT, action_type INT, duration_ms INT, votes INT,
      source INT, confidence REAL, created_at INT,
      PRIMARY KEY(uuid,source)) WITHOUT ROWID""");
    await other.execute("""INSERT INTO segments VALUES
      ('direct','BVdirect',600,1000,2000,0,0,20000,1,0,NULL,1)""");
    await other.close();
    final summary = await SbArchiveCodec.importArchiveFile(source.path);
    expect(summary.importedCount, 1);
    expect((await query('BVdirect')).single.uuid, 'direct');
  });

  test('unkeyed snapshots prefer active AI in either input order', () async {
    final source = File('${sandbox.path}/duplicated.db');
    final other = await openDatabase(source.path);
    await other.execute(
      """CREATE TABLE segments AS SELECT 'dup-a' AS uuid,
      'BVdupa' AS bvid,600 AS cid,1000 AS start_ms,3000 AS end_ms,
      0 AS category,0 AS action_type,90000 AS duration_ms,1 AS votes,
      1 AS source,.89 AS confidence,1 AS created_at,'s0.85|o0.65' AS policy_key""",
    );
    await other.execute("""CREATE TABLE sb_policy_meta AS
      SELECT 1 AS id,'s0.85|o0.65' AS active_policy_key""");
    await other.execute("""INSERT INTO segments VALUES
      ('dup-a','BVdupa',600,8000,9000,0,0,90000,1,1,.8,2,'s0.72|o0.65'),
      ('dup-b','BVdupb',600,8000,9000,0,0,90000,1,1,.8,2,'s0.72|o0.65'),
      ('dup-b','BVdupb',600,1000,3000,0,0,90000,1,1,.9,3,'s0.85|o0.65'),
      ('dup-b','BVdupb',600,5000,7000,0,0,90000,1,1,.9,4,'s0.85|o0.65')""");
    await other.close();
    final result = await SbArchiveCodec.importArchiveFile(source.path);
    expect(result.importedCount, 2);
    expect(result.skippedCount, 3);
    for (final bv in ['BVdupa', 'BVdupb']) {
      expect((await query(bv)).single.segment, [1000, 3000]);
    }
  });

  test(
    'shared ZIP omits private counters and never overwrites backup',
    () async {
      await store.recordAiScannedVideo();
      final previous = (await store.getLocalStats()).aiScannedVideos;
      await store.resetStats();
      expect((await store.getLocalStats()).aiScannedVideos, previous);
      final personal = await SbArchiveCodec.exportHybridZip(
        includeLegacy: false,
      );
      final shared = await SbArchiveCodec.exportHybridZip(
        includeLegacy: false,
        share: true,
      );
      expect(shared.path, isNot(personal.path));
      for (final f in [personal, shared]) {
        final archive = ZipDecoder().decodeBytes(await f.readAsBytes());
        final meta = jsonDecode(
          utf8.decode(archive.findFile('metadata.json')!.content),
        ) as Map;
        expect(meta.containsKey('stats'), f == personal);
        if (f == shared) expect(archive.findFile('scan_state.jsonl'), isNull);
      }
      await shared.setLastModified(
        DateTime.now().subtract(const Duration(days: 2)),
      );
      await SbArchiveCodec.pruneSharedArchives();
      expect(shared.existsSync(), isFalse);
      expect(personal.existsSync(), isTrue);
    },
  );

  test(
    'stopping between CSV commits publishes exactly one partial import',
    () async {
      final csv = File('${sandbox.path}/cancel.csv');
      final rows = List.generate(4001, (i) => 'BVstop,1,3,stop-$i,sponsor,600');
      await csv.writeAsString(
        'videoID,startTime,endTime,UUID,category,cid\n${rows.join('\n')}',
      );
      var stop = false;
      final events = <SbDataChange>[];
      final subscription = store.changes.listen(events.add);
      addTearDown(subscription.cancel);
      await expectLater(
        SbArchiveCodec.importArchiveFile(
          csv.path,
          cancelled: () => stop,
          onProgress: (n, _) => stop = n == 4000,
        ),
        throwsA(
          isA<SbPartialImport>().having(
            (e) => e.cause,
            'cause',
            isA<SbImportCancelled>(),
          ),
        ),
      );
      expect(await query('BVstop'), hasLength(4000));
      expect(events, [SbDataChange.imported]);
    },
  );

  test('unkeyed snapshot: manual conflicts in and across batches keep first', () async {
    final file = File('${sandbox.path}/unkeyed.db');
    final other = await openDatabase(file.path);
    await other.execute("""CREATE TABLE segments AS SELECT 'unkeyed' AS uuid,
      'BVunkeyed' AS bvid,600 AS cid,10000 AS start_ms,40000 AS end_ms,
      0 AS category,0 AS action_type,90000 AS duration_ms,1 AS votes,
      2 AS source,.89 AS confidence,1 AS created_at""");
    final batch = other.batch();
    for (int i = 1; i <= 4000; i++) {
      batch.rawInsert('INSERT INTO segments VALUES(?,?,?,?,?,?,?,?,?,?,?,?)', [
        'unkeyed',
        'BVunkeyed',
        600,
        10000,
        40000,
        (i == 1 || i == 4000) ? 1 : 0,
        0,
        90000,
        1,
        2,
        .88,
        1,
      ]);
    }
    batch.rawInsert(
      "INSERT INTO segments SELECT 'bad','BVbad',1,3000,2000,0,0,6000,0,2,.7,0",
    );
    await batch.commit(noResult: true);
    await other.close();
    final result = await SbArchiveCodec.importArchiveFile(file.path);
    expect(result.importedCount, 3999);
    expect(result.keptLocalCount, 2);
    expect(result.skippedCount, 1);
    expect(
      (await query('BVunkeyed')).single.category,
      SegmentType.sponsor.name,
    );
  });

  test(
    'partial restore counts by rank and cannot overwrite a later manual edit',
    () async {
      const bv = 'BVroundtrip';
      final saved = await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [hit],
        partial: true,
      );
      final zip = await SbArchiveCodec.exportHybridZip(includeLegacy: false);
      final snapshot = File('${sandbox.path}/partial.db');
      await db.execute('VACUUM INTO ?', [snapshot.path]);
      await store.deleteVideoAiSegments(bv, 600);
      final imported = await SbArchiveCodec.importArchiveFile(snapshot.path);
      expect(imported.aiCount, greaterThan(0));
      expect((await query(bv)).single.source, 4);
      await store.updateSegmentCategory(saved.single.uuid, SegmentType.intro);
      await SbArchiveCodec.importArchiveFile(zip.path);
      await SbArchiveCodec.importArchiveFile(snapshot.path);
      final edited = (await query(bv)).single;
      expect(edited.source, 2);
      expect(edited.category, 'intro');
    },
  );

  test(
    'empty core retracts only its own predictions, preserving a remote island',
    () async {
      const bv = 'BVcore';
      final key = await store.activeProfile;
      const a = (startMs: 0, endMs: 50000),
          b = (startMs: 200000, endMs: 300000);
      const other = SbPredictedSegment(
        category: SegmentType.sponsor,
        startSec: 215,
        endSec: 223,
        confidence: 0.9,
      );
      for (final (core, hits) in [
        (a, [hit]),
        (b, [other]),
        (a, <SbPredictedSegment>[]),
      ]) {
        await store.saveAiSegments(
          bvid: bv,
          cid: 600,
          durationMs: 600000,
          segments: hits,
          partial: true,
          profile: key,
          core: core,
        );
      }
      expect((await query(bv)).single.segment, [215000, 223000]);
      expect(await store.evaluatedRanges(bv, 600, key), [a, b]);
      expect(await store.evaluatedRanges(bv, 600, 'other'), isEmpty);
      final share = await SbArchiveCodec.exportHybridZip(
        includeLegacy: false,
        share: true,
      );
      await store.deleteVideoAiSegments(bv, 600);
      await SbArchiveCodec.importArchiveFile(share.path);
      expect(await query(bv), isEmpty);
      expect(await store.evaluatedRanges(bv, 600, key), isEmpty);
    },
  );

  test('legacy rows survive upgrades; changing threshold is reversible; imports are trusted', () async {
    var policy = const SbPolicy(.85, .65);
    final original = store.policy;
    store.policy = () => policy;
    addTearDown(() async {
      final previous = original();
      await store.changeThresholds(previous, () async {
        policy = previous;
      });
      store.policy = original;
    });
    const bv = 'BVpolicy';
    await db.insert('segments', {
      'bvid': bv,
      'uuid': 'old5703',
      'cid': 600,
      'source': 1,
      'category': 0,
      'start_ms': 10000,
      'end_ms': 40000,
    });
    final backup = await SbArchiveCodec.exportHybridZip(includeLegacy: false);
    int writes = 0;
    Future<void> change(SbPolicy p) => store.changeThresholds(p, () async {
      writes++;
      policy = p;
    });
    await change(policy);
    expect(writes, 0);
    await change(const SbPolicy(.86, .65));
    expect(await query(bv), isEmpty);
    expect(
      (await db.query('segments', where: 'uuid=?', whereArgs: ['old5703'])),
      hasLength(1),
    );
    await change(const SbPolicy(.85, .65));
    expect((await query(bv)).single.uuid, 'old5703');
    await change(const SbPolicy(.86, .65));
    await SbArchiveCodec.importArchiveFile(backup.path);
    expect((await query(bv)).single.source, 1);
  });

  test(
    'database-only uses durable markers without resolving a model',
    () async {
      expect(SbModelTier.fromCode(0), SbModelTier.lite);
      expect(SbModelTier.fromCode(1), SbModelTier.legacyFull);
      expect(SbModelTier.fromCode(3), SbModelTier.custom);
      expect(SbModelTier.fromCode(2), SbModelTier.database);
      const bv = 'BVdatabaseOnly';
      final wasOnly = store.databaseOnly;
      final previous = store.activeModelKey;
      addTearDown(() {
        store.databaseOnly = wasOnly;
        store.activeModelKey = previous;
      });
      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 90000,
        segments: [hit],
      );
      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 90000,
        segments: [
          const SbPredictedSegment(
            category: SegmentType.sponsor,
            startSec: 50,
            endSec: 60,
            confidence: .9,
          ),
        ],
        partial: true,
      );
      store.databaseOnly = () => true;
      store.activeModelKey = () async => throw StateError('model accessed');
      final csv = File('${sandbox.path}/db-only.csv');
      await csv.writeAsString(
        'videoID,startTime,endTime,UUID,category,cid,source\n'
        '$bv,21,30,db-import,sponsor,600,0\n$bv,35,40,db-manual,intro,600,2\n',
      );
      await SbArchiveCodec.importArchiveFile(csv.path);
      expect(
        (await query(bv)).map((r) => r.source),
        unorderedEquals([0, 1, 2]),
      );
      await store.getLocalStats();
      await store.updateSegmentCategory('db-import', SegmentType.intro);
      expect((await query(bv)).where((r) => r.source == 2), hasLength(2));
      store.activeModelKey = previous;
      store.databaseOnly = wasOnly;
      expect((await query(bv)).map((r) => r.source), contains(4));
    },
  );

  test('inactive formal rows stay reversible and never replace an active UUID', () async {
    const a = SbPolicy(.85, .65), b = SbPolicy(.86, .65);
    var now = a;
    final original = store.policy;
    store.policy = () => now;
    addTearDown(() => store.policy = original);
    Future<void> change(SbPolicy next) =>
        store.changeThresholds(next, () async {
          now = next;
        });
    const bv = 'BVr3policy';
    Future<void> save(double score) async {
      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 90000,
        segments: [
          SbPredictedSegment(
            category: SegmentType.sponsor,
            startSec: 10,
            endSec: 40,
            confidence: score,
          ),
        ],
      );
    }

    Future<String> meta() async =>
        (await db.query('sb_policy_meta')).single['active_policy_key']
            as String;
    await save(.87);
    expect(await meta(), a.key);
    await expectLater(
      store.changeThresholds(b, () async {
        throw StateError('write failed');
      }),
      throwsStateError,
    );
    expect(await meta(), a.key);
    await change(b);
    expect(await meta(), b.key);
    expect(await query(bv), isEmpty);
    final dir = sandbox.path;
    final zip = await (await SbArchiveCodec.exportHybridZip(
      includeLegacy: false,
    )).copy('$dir/policy-personal.zip');
    final snapshot = File('$dir/policy.db');
    await db.execute('VACUUM INTO ?', [snapshot.path]);
    final share = await SbArchiveCodec.exportHybridZip(
      includeLegacy: false,
      share: true,
    );
    final shared = await share.copy('$dir/policy-share.zip');
    // Name generation uses a timestamp. Keep the backup independent of sharing.
    for (final file in [zip, snapshot]) {
      await store.deleteVideoAiSegments(bv, 600);
      await SbArchiveCodec.importArchiveFile(file.path);
      expect(await query(bv), isEmpty);
      await change(a);
      expect((await query(bv)).single.confidence, closeTo(.87, .0001));
      await change(b);
      await save(.99);
      final merged = await SbArchiveCodec.importArchiveFile(file.path);
      expect(merged.skippedCount, greaterThanOrEqualTo(1));
      expect((await query(bv)).single.confidence, closeTo(.99, .0001));
      await change(a);
      expect(await query(bv), isEmpty);
      await change(b);
    }
    await store.deleteVideoAiSegments(bv, 600);
    await SbArchiveCodec.importArchiveFile(shared.path);
    await change(a);
    expect(await query(bv), isEmpty);
  });

  test(
    'ordinary CSV and older snapshots do not infer inactivity from keys',
    () async {
      const bv = 'BVcompatR3';
      final csv = File('${sandbox.path}/plain.csv');
      await csv.writeAsString(
        'videoID,startTime,endTime,UUID,category,cid,source,policy_key\n'
        '$bv,10,40,r3legacy,sponsor,600,1,s0.75|o0.65\n',
      );
      await SbArchiveCodec.importArchiveFile(csv.path);
      expect((await query(bv)).single.source, 1);
      final old = File('${sandbox.path}/legacy-r3.db');
      final oldDb = await openDatabase(old.path);
      await oldDb.execute("""CREATE TABLE segments AS SELECT 'r3old' AS uuid,
      'BVoldR3' AS bvid,600 AS cid,10000 AS start_ms,40000 AS end_ms,0 AS category,
      0 AS action_type,90000 AS duration_ms,1 AS votes,1 AS source,.89 AS confidence,
      1 AS created_at,'s0.75|o0.65' AS policy_key""");
      await oldDb.close();
      await SbArchiveCodec.importArchiveFile(old.path);
      expect((await query('BVoldR3')).single.source, 1);
    },
  );

  test(
    'generic partial edit and inactive partial backup stay scoped',
    () async {
      const bv = 'BVgeneric';
      final current = store.activeModelKey;
      addTearDown(() => store.activeModelKey = current);
      store.activeModelKey = () async => 'A';
      final row = (await store.saveAiSegments(
        bvid: bv,
        cid: 0,
        durationMs: 600000,
        segments: [hit],
        partial: true,
      )).single;
      await store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [hit],
        partial: true,
      );
      await store.editSegment(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        item: row,
        replacement: null,
        valid: () => true,
      );
      expect((await query(bv)).single.cid, '600');
      store.activeModelKey = () async => 'B';
      expect(await query(bv), isEmpty);
      final backup = await SbArchiveCodec.exportHybridZip(includeLegacy: false);
      await store.deleteVideoAiSegments(bv, 600);
      await SbArchiveCodec.importArchiveFile(backup.path);
      expect(await query(bv), isEmpty);
      store.activeModelKey = () async => 'A';
      expect((await query(bv)).single.source, 4);
    },
  );

  test('legacy filenames cannot promote live and partial markers', () async {
    final zip = ZipFileEncoder();
    final out = File('${sandbox.path}/provenance.zip');
    final csv = File('${sandbox.path}/ai_segments.csv');
    await csv.writeAsString(
      'videoID,startTime,endTime,UUID,category,cid,source,policy_key\n'
      'BVfile,10,20,tmp1,sponsor,600,3,\n'
      'BVfile,40,50,tmp2,sponsor,600,4,old-model\n',
    );
    zip.create(out.path);
    await zip.addFile(csv);
    await zip.close();
    final summary = await SbArchiveCodec.importArchiveFile(out.path);
    expect(summary.importedCount, 1);
    expect(summary.skippedCount, 1);
    expect(await query('BVfile'), isEmpty);
    expect(
      (await db.query(
        'segments',
        where: 'bvid=?',
        whereArgs: ['BVfile'],
      )).single['source'],
      4,
    );
  });

  test('atomic zero replaces generic AI but not another part; failure rolls back both keys', () async {
    const bv = 'BVparts';
    final key = await store.activeProfile;
    for (final id in [601, 0]) {
      await store.saveAiSegments(
        bvid: bv,
        cid: id,
        durationMs: 600000,
        segments: [hit],
      );
    }
    await store.markAiScanComplete(bvid: bv, cid: 600, modelKey: 'prior');
    var checks = 0;
    await expectLater(
      store.saveAiSegments(
        bvid: bv,
        cid: 600,
        durationMs: 600000,
        segments: [],
        profile: key,
        valid: () => ++checks < 3,
      ),
      throwsA(isA<SbWriteSuperseded>()),
    );
    expect(
      await store.isAiScanComplete(bvid: bv, cid: 600, modelKey: 'prior'),
      isTrue,
    );
    expect(await query(bv), hasLength(1));
    await store.saveAiSegments(
      bvid: bv,
      cid: 600,
      durationMs: 600000,
      segments: [],
      profile: key,
    );
    expect(
      await store.isAiScanComplete(bvid: bv, cid: 600, modelKey: key),
      isTrue,
    );
    expect(
      await store.isAiScanComplete(bvid: bv, cid: 600, modelKey: 'prior'),
      isFalse,
    );
    expect(await query(bv), isEmpty);
    expect(await store.querySegments(bvid: bv, cid: 601), hasLength(1));
  });
}
