import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/services/sponsor_block/sb_types.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

/// 离线空降数据库与统计存储层（纯端侧 SQLite，兼容原生 database.zip 与混合包）
class SbDatabase {
  SbDatabase._();
  static final SbDatabase instance = SbDatabase._();

  static const _dbFileName = 'sponsor_block_local.db';
  static const _uuid = Uuid();

  Database? _db;
  Future<Database>? _opening;

  String get dbPath => path.join(appSupportDirPath, _dbFileName);

  Future<Database> get database => _db != null
      ? Future.value(_db!)
      : (_opening ??= _open().then(
          (db) {
            _db = db;
            _opening = null;
            return db;
          },
          onError: (Object e) {
            _opening = null;
            throw e;
          },
        ));

  Future<Database> _open() async {
    if (Platform.isWindows || Platform.isLinux) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    await Directory(appSupportDirPath).create(recursive: true);
    return openDatabase(
      dbPath,
      version: 2,
      onCreate: (db, version) async {
        await _createSchema(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createScanStateTable(db);
        }
      },
    );
  }

  static Future<void> _createSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS segments (
        uuid TEXT PRIMARY KEY,
        bvid TEXT NOT NULL,
        cid INTEGER NOT NULL DEFAULT 0,
        start_ms INTEGER NOT NULL,
        end_ms INTEGER NOT NULL,
        category INTEGER NOT NULL,
        action_type INTEGER NOT NULL DEFAULT 0,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        votes INTEGER NOT NULL DEFAULT 1,
        source INTEGER NOT NULL DEFAULT 0,
        confidence REAL,
        created_at INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_segments_bvid ON segments(bvid)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_segments_source ON segments(source)');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stats (
        key TEXT PRIMARY KEY,
        val REAL NOT NULL DEFAULT 0
      )
    ''');
    await db.insert('stats', {'key': 'skip_count', 'val': 0}, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.insert('stats', {'key': 'saved_seconds', 'val': 0}, conflictAlgorithm: ConflictAlgorithm.ignore);
    await db.insert('stats', {'key': 'ai_scanned_videos', 'val': 0}, conflictAlgorithm: ConflictAlgorithm.ignore);
    await _createScanStateTable(db);
  }

  static Future<void> _createScanStateTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS scan_state (
        bvid TEXT NOT NULL,
        cid INTEGER NOT NULL,
        model_key TEXT NOT NULL,
        completed_at INTEGER NOT NULL,
        PRIMARY KEY (bvid, cid, model_key)
      )
    ''');
  }

  static String normalizeBvid(String bvid) {
    final trimmed = bvid.trim();
    if (trimmed.startsWith('BV') || trimmed.startsWith('bv')) {
      return 'BV${trimmed.substring(2)}';
    }
    return trimmed;
  }

  /// 查询指定视频的本地片段：优先匹配精确 cid 或 cid == 0 的通用标记
  Future<List<SegmentItemModel>> querySegments({
    bool singlePart = false,
    required String bvid,
    required int cid,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    final rows = await db.query(
      'segments',
      where: 'bvid = ? AND (cid = ? OR cid = 0)',
      whereArgs: [normBvid, cid],
      orderBy: 'source DESC, votes DESC, start_ms ASC',
    );
    if (rows.isEmpty && singlePart && cid > 0) {
      // A re-upload may change a single-part CID. Count all sources first.
      final fallback = await db.query(
        'segments',
        where: 'bvid = ?',
        whereArgs: [normBvid],
        orderBy: 'source DESC, votes DESC, start_ms ASC',
      );
      if (fallback.isEmpty) return const [];
      final distinctCids = fallback.map((r) => r['cid'] as int).toSet();
      if (distinctCids.length != 1 || distinctCids.single <= 0) return const [];
      return _rowsToModels(fallback.where(
        (row) => row['source'] == SbSegmentSource.legacy.code,
      ).toList());
    }
    return _rowsToModels(rows);
  }

  List<SegmentItemModel> _rowsToModels(List<Map<String, Object?>> rows) {
    final result = <SegmentItemModel>[];
    for (final row in rows) {
      final catIdx = (row['category'] as int?) ?? 0;
      if (catIdx < 0 || catIdx >= SegmentType.values.length) continue;
      final actIdx = (row['action_type'] as int?) ?? 0;
      final act = (actIdx >= 0 && actIdx < ActionType.values.length)
          ? ActionType.values[actIdx]
          : ActionType.skip;
      final startMs = (row['start_ms'] as int?) ?? 0;
      final endMs = (row['end_ms'] as int?) ?? 0;
      final durMs = (row['duration_ms'] as int?) ?? 0;
      final cidVal = (row['cid'] as int?) ?? 0;
      result.add(
        SegmentItemModel(
          cid: cidVal > 0 ? cidVal.toString() : null,
          category: SegmentType.values[catIdx].name,
          actionType: act.name,
          segment: [startMs, endMs],
          uuid: (row['uuid'] as String?) ?? '',
          videoDuration: durMs > 0 ? durMs : null,
          votes: (row['votes'] as int?) ?? 1,
          source: (row['source'] as int?) ?? 0,
          confidence: (row['confidence'] as num?)?.toDouble(),
        ),
      );
    }
    return result;
  }

  /// 保存端侧 AI 识别命中的片段（source = 1）
  Future<List<SegmentItemModel>> saveAiSegments({
    required String bvid,
    required int cid,
    required int durationMs,
    required List<SbPredictedSegment> segments,
    bool persistToDb = true,
  }) async {
    final normBvid = normalizeBvid(bvid);
    final now = DateTime.now().millisecondsSinceEpoch;
    final models = <SegmentItemModel>[];

    final db = persistToDb ? await database : null;
    await db?.transaction((txn) async {
      // 仅清理该视频旧的 AI 缓存记录，绝不覆盖手动打点或原生库高赞数据
      await txn.delete(
        'segments',
        where: 'bvid = ? AND cid = ? AND source = ?',
        whereArgs: [normBvid, cid, SbSegmentSource.aiCache.code],
      );
      for (final seg in segments) {
        final startMs = (seg.startSec * 1000).round();
        final endMs = (seg.endSec * 1000).round();
        final id =
            'ai-${normBvid}_$cid-${seg.category.index}-$startMs-$endMs';
        await txn.insert(
          'segments',
          {
            'uuid': id,
            'bvid': normBvid,
            'cid': cid,
            'start_ms': startMs,
            'end_ms': endMs,
            'category': seg.category.index,
            'action_type': seg.actionType.index,
            'duration_ms': durationMs,
            'votes': 1,
            'source': SbSegmentSource.aiCache.code,
            'confidence': seg.confidence,
            'created_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });

    final srcCode = persistToDb
        ? SbSegmentSource.aiCache.code
        : SbSegmentSource.aiLive.code;
    for (final seg in segments) {
      final startMs = (seg.startSec * 1000).round();
      final endMs = (seg.endSec * 1000).round();
      final id = 'ai-${normBvid}_$cid-${seg.category.index}-$startMs-$endMs';
      models.add(
        SegmentItemModel(
          cid: cid.toString(),
          category: seg.category.name,
          actionType: seg.actionType.name,
          segment: [startMs, endMs],
          uuid: id,
          videoDuration: durationMs > 0 ? durationMs : null,
          votes: 1,
          source: srcCode,
          confidence: seg.confidence,
        ),
      );
    }
    return models;
  }

  /// 将当前内存中的 AI 实时片段手动持久化到本地库
  Future<void> persistLiveSegments({
    required String bvid,
    required int cid,
    required int durationMs,
    required List<SegmentItemModel> items,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.transaction((txn) async {
      for (final item in items) {
        final cat = SegmentType.values.firstWhere(
          (e) => e.name == item.category,
          orElse: () => SegmentType.sponsor,
        );
        final act = ActionType.values.firstWhere(
          (e) => e.name == item.actionType,
          orElse: () => ActionType.skip,
        );
        await txn.insert(
          'segments',
          {
            'uuid': item.uuid.isEmpty ? 'local-${_uuid.v4()}' : item.uuid,
            'bvid': normBvid,
            'cid': cid,
            'start_ms': item.segment[0],
            'end_ms': item.segment[1],
            'category': cat.index,
            'action_type': act.index,
            'duration_ms': durationMs,
            'votes': 1,
            'source': item.source == SbSegmentSource.aiLive.code
                ? SbSegmentSource.aiCache.code
                : (item.source ?? SbSegmentSource.manual.code),
            'confidence': item.confidence,
            'created_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
    });
  }

  /// 本地手动打点提交（替代原有的 POST /api/skipSegments）
  Future<List<SegmentItemModel>> saveManualSegments({
    required String bvid,
    required int cid,
    required double videoDurationSec,
    required List<PostSegmentModel> segments,
  }) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    final durMs = (videoDurationSec * 1000).round();
    final now = DateTime.now().millisecondsSinceEpoch;
    final models = <SegmentItemModel>[];

    await db.transaction((txn) async {
      for (final item in segments) {
        final startMs = (item.segment.first * 1000).round();
        final endMs = (item.segment.second * 1000).round();
        final id = 'manual-${_uuid.v4()}';
        await txn.insert(
          'segments',
          {
            'uuid': id,
            'bvid': normBvid,
            'cid': cid,
            'start_ms': startMs,
            'end_ms': endMs,
            'category': item.category.index,
            'action_type': item.actionType.index,
            'duration_ms': durMs,
            'votes': 10,
            'source': SbSegmentSource.manual.code,
            'confidence': 1.0,
            'created_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        models.add(
          SegmentItemModel(
            cid: cid.toString(),
            category: item.category.name,
            actionType: item.actionType.name,
            segment: [startMs, endMs],
            uuid: id,
            videoDuration: durMs > 0 ? durMs : null,
            votes: 10,
            source: SbSegmentSource.manual.code,
            confidence: 1.0,
          ),
        );
      }
    });
    return models;
  }

  /// 删除单条本地片段或更改片段分类
  Future<void> deleteSegment(String uuid) async {
    final db = await database;
    await db.delete('segments', where: 'uuid = ?', whereArgs: [uuid]);
  }

  Future<void> deleteVideoAiSegments(String bvid, int cid) async {
    final db = await database;
    final normBvid = normalizeBvid(bvid);
    await db.transaction((txn) async {
      await txn.delete(
        'segments',
        where: 'bvid = ? AND (cid = ? OR cid = 0) AND source = ?',
        whereArgs: [normBvid, cid, SbSegmentSource.aiCache.code],
      );
      await txn.delete(
        'scan_state',
        where: 'bvid = ? AND (cid = ? OR cid = 0)',
        whereArgs: [normBvid, cid],
      );
    });
  }

  Future<void> updateSegmentCategory(String uuid, SegmentType category, {int? newCid}) async {
    final db = await database;
    await db.update(
      'segments',
      {
        'category': category.index,
        if (newCid != null) 'cid': newCid,
        'source': SbSegmentSource.manual.code,
      },
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  /// 离线跳过统计累加
  Future<void> recordSkippedSegment(int skippedMs) async {
    if (skippedMs <= 0) return;
    final db = await database;
    final sec = skippedMs / 1000.0;
    await db.transaction((txn) async {
      await txn.rawUpdate(
        "INSERT INTO stats(key, val) VALUES('skip_count', 1) "
        "ON CONFLICT(key) DO UPDATE SET val = val + 1",
      );
      await txn.rawUpdate(
        "INSERT INTO stats(key, val) VALUES('saved_seconds', ?) "
        "ON CONFLICT(key) DO UPDATE SET val = val + ?",
        [sec, sec],
      );
    });
  }

  /// 查询指定视频的本地片段：优先匹配精确 cid 或 cid == 0 的通用标记
  Future<bool> isAiScanComplete({
    required String bvid,
    required int cid,
    required String modelKey,
  }) async {
    final db = await database;
    final rows = await db.query(
      'scan_state',
      columns: const ['completed_at'],
      where: 'bvid = ? AND cid = ? AND model_key = ?',
      whereArgs: [normalizeBvid(bvid), cid, modelKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> markAiScanComplete({
    required String bvid,
    required int cid,
    required String modelKey,
  }) async {
    final db = await database;
    await db.insert(
      'scan_state',
      {
        'bvid': normalizeBvid(bvid),
        'cid': cid,
        'model_key': modelKey,
        'completed_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> recordAiScannedVideo() async {
    final db = await database;
    await db.rawUpdate(
      "INSERT INTO stats(key, val) VALUES('ai_scanned_videos', 1) "
      "ON CONFLICT(key) DO UPDATE SET val = val + 1",
    );
  }

  Future<void> resetStats() async {
    final db = await database;
    await db.transaction((txn) async {
      await txn.update('stats', {'val': 0});
    });
  }

  Future<SbLocalStats> getLocalStats() async {
    final db = await database;
    final statRows = await db.query('stats');
    int skipCount = 0;
    double savedSeconds = 0;
    int aiScanned = 0;
    for (final r in statRows) {
      final k = r['key'] as String?;
      final v = (r['val'] as num?)?.toDouble() ?? 0;
      switch (k) {
        case 'skip_count':
          skipCount = v.round();
        case 'saved_seconds':
          savedSeconds = v;
        case 'ai_scanned_videos':
          aiScanned = v.round();
      }
    }

    final srcCounts = await db.rawQuery(
      'SELECT source, COUNT(*) as cnt FROM segments GROUP BY source',
    );
    int legacyCnt = 0;
    int aiCnt = 0;
    int manualCnt = 0;
    for (final r in srcCounts) {
      final src = (r['source'] as int?) ?? 0;
      final cnt = (r['cnt'] as int?) ?? 0;
      if (src == SbSegmentSource.legacy.code) {
        legacyCnt += cnt;
      } else if (src == SbSegmentSource.aiCache.code) {
        aiCnt += cnt;
      } else {
        manualCnt += cnt;
      }
    }

    final uvRows = await db.rawQuery(
      'SELECT COUNT(DISTINCT bvid) as cnt FROM segments',
    );
    final uniqueVideos = (uvRows.firstOrNull?['cnt'] as int?) ?? 0;

    int fileSize = 0;
    try {
      final f = File(dbPath);
      if (await f.exists()) {
        fileSize = await f.length();
      }
    } catch (_) {}

    return SbLocalStats(
      skipCount: skipCount,
      savedSeconds: savedSeconds,
      aiScannedVideos: aiScanned,
      legacySegmentCount: legacyCnt,
      aiSavedSegmentCount: aiCnt,
      manualSegmentCount: manualCnt,
      uniqueVideoCount: uniqueVideos,
      dbFileSizeBytes: fileSize,
    );
  }

  Future<void> clearSegmentsBySource(int? sourceCode) async {
    final db = await database;
    await db.transaction((txn) async {
      if (sourceCode == null) {
        await txn.delete('segments');
        await txn.delete('scan_state');
      } else {
        await txn.delete(
          'segments',
          where: 'source = ?',
          whereArgs: [sourceCode],
        );
        if (sourceCode == SbSegmentSource.aiCache.code) {
          await txn.delete('scan_state');
        }
      }
    });
    await db.execute('VACUUM');
  }
}
